#!/usr/bin/env bash
# demo.sh - runs the whole demo against a GCP project, from Cloud Shell.
#
# usage: ./scripts/demo.sh <PROJECT_ID> [BRANCH] [options]
# PROJECT_ID   GCP project to build in (required)
# BRANCH       git branch the VM should run (default: main)
#
# Options:
#   skip-deploy     the infrastructure is already up; run the rest only
#   destroy-first   tear everything down before building again
#   full            also run the extra evidence stages (security, snapshot, oom, alert)
#   only a,b,c      run only these stages (names below)
#   no-pause        do not wait for Enter between stages

set -uo pipefail

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

DEFAULT_STAGES=(deploy wait rag tests autoscale ratelimit reboot results)
ALL_STAGES=(deploy wait security rag tests autoscale ratelimit snapshot oom alert reboot results)
FULL=0

SKIP_DEPLOY=0
DESTROY_FIRST=0
NO_PAUSE="${NO_PAUSE:-0}"
ONLY=""
POS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-deploy)   SKIP_DEPLOY=1 ;;
    --destroy-first) DESTROY_FIRST=1 ;;
    --full)          FULL=1 ;;
    --no-pause)      NO_PAUSE=1 ;;
    --only)          shift; ONLY="${1:-}" ;;
    -h|--help)       usage; exit 0 ;;
    -*)              echo "unknown option: $1"; usage; exit 2 ;;
    *)               POS+=("$1") ;;
  esac
  shift
done

PROJECT="${POS[0]:-}"
BRANCH="${POS[1]:-main}"
[ -n "$PROJECT" ] || { usage; exit 2; }

ZONE="${ZONE:-us-east1-b}"
REGION="${REGION:-us-east1}"
VM="${VM:-rag-vm}"
ADDR="${ADDR:-rag-lb-ip}"

# repo root = the nearest parent folder that holds deploy.sh
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
while [ ! -f "$ROOT/deploy.sh" ] && [ "$ROOT" != "/" ]; do ROOT="$(dirname "$ROOT")"; done
[ -f "$ROOT/deploy.sh" ] || { echo "could not find deploy.sh above $(dirname "${BASH_SOURCE[0]}")"; exit 1; }

export TF_CLI_ARGS_apply="${TF_CLI_ARGS_apply:--parallelism=2}"
export TF_CLI_ARGS_destroy="${TF_CLI_ARGS_destroy:--parallelism=2}"

mkdir -p "$ROOT/demo-logs"
LOG="$ROOT/demo-logs/demo-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$LOG") 2>&1

SUMMARY=()
FAILED=0
LB_IP=""

# ------------------------------------------------------------------ helpers
banner() { printf '\n==================================================\n== %s\n==================================================\n' "$*"; }

pause() {
  [ "$NO_PAUSE" = 1 ] && return 0
  [ -t 0 ] || return 0
  read -r -p "Press Enter for the next stage (Ctrl-C to stop)... " _
}

need_ip() {
  [ -n "$LB_IP" ] && return 0
  LB_IP="$(gcloud compute addresses describe "$ADDR" --region "$REGION" --project "$PROJECT" --format='value(address)' 2>/dev/null)"
  [ -n "$LB_IP" ] || { echo "could not read the address '$ADDR' (is the project deployed?)"; return 1; }
  echo "Load balancer IP: $LB_IP"
}

# run one command on the VM through the IAP tunnel
vm_cmd() {
  gcloud compute ssh "$VM" --zone "$ZONE" --project "$PROJECT" --tunnel-through-iap --quiet --command "$1"
}

# run a script (read from stdin) on the VM through the IAP tunnel
vm_run() {
  gcloud compute ssh "$VM" --zone "$ZONE" --project "$PROJECT" --tunnel-through-iap --quiet --command "bash -s"
}

# Show the VM's startup-script output live while we wait. It is read from the serial console,
# so it works before SSH is reachable. Lines look like "  [vm] Container web1 Started".
vm_log_follow() { # $1 = byte position to start from (empty = from the beginning)
  local pos="${1:-}" out err next
  err=$(mktemp)
  while true; do
    out=$(gcloud compute instances get-serial-port-output "$VM" --zone "$ZONE" --project "$PROJECT" \
            --port 1 ${pos:+--start="$pos"} 2>"$err" || true)
    next=$(grep -o 'start=[0-9]*' "$err" | tail -n 1 | cut -d= -f2)
    [ -n "$next" ] && pos="$next"
    printf '%s\n' "$out" | grep 'startup-script:' | sed 's/^.*startup-script: /  [vm] /'
    sleep 6
  done
}

# where in the serial log to start: the beginning if the VM was (re)started in the last 15 minutes
# (so the whole startup shows), otherwise from the current end (so old boot output is not replayed)
serial_start_pos() {
  local started age end
  started=$(gcloud compute instances describe "$VM" --zone "$ZONE" --project "$PROJECT" \
              --format='value(lastStartTimestamp)' 2>/dev/null)
  if [ -n "$started" ]; then
    age=$(( $(date +%s) - $(date -d "$started" +%s 2>/dev/null || echo 0) ))
    [ "$age" -lt 900 ] && { echo 0; return; }
  fi
  end=$(gcloud compute instances get-serial-port-output "$VM" --zone "$ZONE" --project "$PROJECT" --port 1 2>&1 >/dev/null \
          | grep -o 'start=[0-9]*' | tail -n 1 | cut -d= -f2)
  echo "${end:-0}"
}

wait_for_health() { # stop running after $1 seconds
  local limit="$1" start code waited rc=1 follower
  start=$(date +%s)
  vm_log_follow "$(serial_start_pos)" &
  follower=$!
  while true; do
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://$LB_IP/health/ai" || true)
    if [ "$code" = "200" ]; then echo "site is ready (/health/ai 200: model loaded)"; rc=0; break; fi
    waited=$(( $(date +%s) - start ))
    if [ "$waited" -ge "$limit" ]; then
      echo "gave up after ${waited}s (last status: ${code:-none})"
      break
    fi
    echo "  waiting for the site... ${waited}s (status: ${code:-none})"
    sleep 15
  done
  kill "$follower" 2>/dev/null; wait "$follower" 2>/dev/null
  return $rc
}

warm_up() {
  echo "Warming up the model with one question (the first request after a boot loads it)..."
  local out
  out=$(curl -s -o /dev/null -m 300 -w '%{http_code} %{time_total}s' -X POST "http://$LB_IP/api/ask" \
        -H 'Content-Type: application/json' \
        -d '{"question":"What is this project about?","stream":false}' || true)
  echo "  answer status and time: $out"
  case "$out" in 200*) return 0 ;; *) return 1 ;; esac
}

port_open() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# ------------------------------------------------------------------ stages
stage_deploy() {
  if [ "$SKIP_DEPLOY" = 1 ]; then echo "--skip-deploy given: not building"; return 0; fi
  if [ "$DESTROY_FIRST" = 1 ]; then
    echo "Destroying the existing deployment first (confirm?)..."
    bash "$ROOT/deploy.sh" "$PROJECT" --destroy || return 1
  fi
  echo "Building project '$PROJECT' from branch '$BRANCH'"
  bash "$ROOT/deploy.sh" "$PROJECT" "$BRANCH"
}

stage_wait() {
  need_ip || return 1
  echo "The VM is still installing Docker, staging models and starting containers..."
  echo "This can take several minutes (40 at the max, oh dear)"
  wait_for_health 2400 || return 1
  warm_up
  echo
  echo "App:      http://$LB_IP/"
  echo "Grafana:  http://$LB_IP/grafana/   (user: admin)"
  echo "Password: gcloud secrets versions access latest --secret grafana-admin-password --project $PROJECT"
}

stage_rag() {
  need_ip || return 1
  local q="${DEMO_QUESTION:-When did Project Blank release?}"
  echo "Question: $q"
  echo "(the answer must come from the team's documents, and the sources used are shown)"
  echo
  curl -sN -m 300 -X POST "http://$LB_IP/api/ask" -H 'Content-Type: application/json' \
       -d "$(python3 -c 'import json,sys; print(json.dumps({"question": sys.argv[1]}))' "$q")" |
  python3 -c '
import sys, json
event, answer, sources, ok = None, "", [], False
for line in sys.stdin:
    line = line.rstrip("\n")
    if line.startswith("event:"):
        event = line[6:].strip()
    elif line.startswith("data:"):
        d = json.loads(line[5:])
        if event == "sources":
            sources = d
        elif event == "token":
            answer += d.get("t", "")
        elif event == "done":
            ok = True
        elif event == "error":
            print("ERROR from the app:", d.get("message"))
print("Answer:", answer.strip())
print()
print("Sources used:")
for s in sources:
    print("  -", s.get("source"), "|", s.get("title"), "| score", s.get("score"))
sys.exit(0 if ok and sources and answer.strip() else 1)
'
  local rc=$?
  echo
  echo "--- the database behind it (pgvector, on its LVM volume) ---"
  vm_cmd "sudo docker exec rag-db sh -c 'psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -c \"select count(*) as chunks, count(distinct source) as documents from chunks\"'" || true
  return $rc
}

stage_security() {
  need_ip || return 1
  local ok=0 p code

  echo "--- firewall rules on the project's network ---"
  gcloud compute firewall-rules list --project "$PROJECT" --filter="network~rag-vpc" \
    --format="table(name,direction,sourceRanges.list():label=SOURCES,allowed[].map().firewall_rule().list():label=ALLOWED)" || ok=1

  echo
  echo "--- port scan of $LB_IP ---"
  if command -v nmap >/dev/null 2>&1; then
    nmap -Pn -p 22,80,443,3000,5432,9090,11434 "$LB_IP"
  else
    echo "(nmap not installed; using a plain TCP connect test)"
  fi
  echo "Expected: 80 open, everything else closed or filtered."
  if port_open "$LB_IP" 80; then echo "  port 80    open      OK"; else echo "  port 80    CLOSED    FAIL"; ok=1; fi
  for p in 22 3000 5432 9090 11434; do
    if port_open "$LB_IP" "$p"; then echo "  port $p  OPEN      FAIL"; ok=1; else echo "  port $p  closed    OK"; fi
  done

  echo
  echo "--- /metrics must not be reachable from the internet ---"
  code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' "http://$LB_IP/metrics" || true)
  if [ "$code" = "404" ]; then echo "  GET /metrics -> $code   OK"; else echo "  GET /metrics -> $code   FAIL"; ok=1; fi

  echo
  echo "--- direct SSH to the public IP must fail ---"
  if timeout 10 ssh -o ConnectTimeout=6 -o BatchMode=yes -o StrictHostKeyChecking=no "$LB_IP" true >/dev/null 2>&1; then
    echo "  direct SSH worked   FAIL"; ok=1
  else
    echo "  direct SSH refused or timed out   OK"
  fi

  echo
  echo "--- SSH through IAP must work ---"
  if vm_cmd 'echo "connected to $(hostname) through IAP"'; then :; else echo "  IAP SSH failed   FAIL"; ok=1; fi

  return $ok
}

stage_tests() {
  echo "Running the test suite on the VM: smoke, frontend load (ab), AI load (1/5/10 users), AI failover"
  vm_run <<'EOF'
sudo apt-get -o DPkg::Lock::Timeout=120 install -y apache2-utils >/dev/null 2>&1 || true
cd /opt/ha-rag && sudo git log -1 --format='running tests on commit %h (%s)'
sudo bash /opt/ha-rag/tests/run_tests.sh smoke frontend_load ai_load failover
EOF
}

stage_ratelimit() {
  need_ip || return 1
  echo "Rate-limit test from outside the VM (the VM itself is exempt from the limit)."
  BASE_URL="http://$LB_IP" RESULTS_DIR="$ROOT/tests/results" bash "$ROOT/tests/run_tests.sh" rate_limit
}

stage_autoscale() {
  echo "Sending heavy load on the VM and watching the web tier scale up (stops once it reaches 6)"
  vm_run <<'EOF'
sudo apt-get -o DPkg::Lock::Timeout=120 install -y apache2-utils >/dev/null 2>&1 || true
count() { sudo docker ps --format '{{.Names}}' | grep -cE '^web[0-9]+$'; }
echo "web containers before: $(count)"
(ab -n 60000 -c 150 http://127.0.0.1/ > /tmp/ab-demo.txt 2>&1 &)
reached=1
for i in $(seq 1 24); do
  sleep 10
  n=$(count)
  echo "  $(date +%T)  web containers: $n  ($(sudo docker ps --format '{{.Names}}' | grep -E '^web[0-9]+$' | sort -V | tr '\n' ' '))"
  if [ "$n" -ge 6 ]; then reached=0; break; fi
done
sudo pkill ab 2>/dev/null || true
echo "--- autoscaler log ---"
sudo journalctl -u ha-autoscale --since "8 minutes ago" --no-pager | grep -E "scaling|upstream now|reloaded|max" || true
[ "$reached" = 0 ] && echo "RESULT: scaled up to 6 web containers" || echo "RESULT: never reached 6 containers"
echo "(scale-down back to 3 follows automatically once the load stops)"
exit $reached
EOF
}

stage_snapshot() {
  echo "LVM snapshot of the database volume"
  vm_run <<'EOF'
sudo bash /opt/ha-rag/scripts/snapshot.sh create && \
sudo bash /opt/ha-rag/scripts/snapshot.sh verify && \
sudo bash /opt/ha-rag/scripts/snapshot.sh status
rc=$?
sudo bash /opt/ha-rag/scripts/snapshot.sh remove
exit $rc
EOF
}

stage_oom() {
  echo "Memory-limit demo: a throwaway container limited to 64 MB tries to use 300 MB"
  local out
  out=$(vm_run <<'EOF'
sudo docker rm -f oom-demo >/dev/null 2>&1 || true
sudo docker run -d --name oom-demo --memory 64m --memory-swap 64m python:3.12.8-slim-bookworm \
  python -c 'import time; x = bytearray(300*1024*1024); time.sleep(60)' >/dev/null
sleep 10
sudo docker inspect -f 'RESULT OOMKilled={{.State.OOMKilled}} ExitCode={{.State.ExitCode}}' oom-demo
sudo docker rm -f oom-demo >/dev/null 2>&1
echo "--- the rest of the stack is unaffected ---"
sudo docker ps --format 'table {{.Names}}\t{{.Status}}'
EOF
)
  echo "$out"
  echo "$out" | grep -q 'OOMKilled=true'
}

stage_alert() {
  echo "Stopping web1 and waiting for the CoreWebContainerDown alert"
  vm_run <<'EOF'
sudo docker stop web1 >/dev/null
fired=1
for i in $(seq 1 24); do
  sleep 10
  alerts=$(sudo docker exec prometheus wget -qO- localhost:9090/api/v1/alerts 2>/dev/null)
  if echo "$alerts" | grep -q 'CoreWebContainerDown.*"state":"firing"'; then
    echo "ALERT FIRING: CoreWebContainerDown after about $((i*10)) seconds"
    fired=0
    break
  fi
  echo "  waiting for the alert... $((i*10))s"
done
sudo docker start web1 >/dev/null
echo "web1 started again"
exit $fired
EOF
}

stage_reboot() {
  need_ip || return 1
  echo "Resetting the VM (hard reboot)"
  gcloud compute instances reset "$VM" --zone "$ZONE" --project "$PROJECT" || return 1
  sleep 30
  wait_for_health 1200 || return 1
  warm_up || return 1
  vm_run <<'EOF'
echo "uptime: $(uptime -p)"
echo "--- data volumes mounted ---"
df -h /data/db /models
echo "--- containers ---"
sudo docker ps --format 'table {{.Names}}\t{{.Status}}'
echo "--- startup script output after this boot (it should skip what already exists) ---"
sudo journalctl -u google-startup-scripts --no-pager -b | grep -iE 'startup|docker|lvm|skip|already|ingest|ready|done' | tail -n 25
echo "--- chunk count unchanged ---"
sudo docker exec rag-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "select count(*) from chunks"'
EOF
}

stage_results() {
  echo "Copying the test logs from the VM into $ROOT/tests/"
  gcloud compute scp --recurse "$VM:/opt/ha-rag/tests/results" "$ROOT/tests/" \
    --zone "$ZONE" --project "$PROJECT" --tunnel-through-iap --quiet || return 1
  ls -1 "$ROOT/tests/results" | tail -n 15
}

# ------------------------------------------------------------------ runner
# which stages run: --only wins, then --full, otherwise the default (video) set
selected() {
  if [ -n "$ONLY" ]; then
    case ",$ONLY," in *",$1,"*) return 0 ;; *) return 1 ;; esac
  fi
  if [ "$FULL" = 1 ]; then return 0; fi
  case " ${DEFAULT_STAGES[*]} " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

for s in ${ONLY//,/ }; do
  case " ${ALL_STAGES[*]} " in *" $s "*) ;; *) echo "unknown stage '$s' (choose from: ${ALL_STAGES[*]})"; exit 2 ;; esac
done

gcloud config set project "$PROJECT" >/dev/null 2>&1

echo "Demo run: project=$PROJECT branch=$BRANCH vm=$VM zone=$ZONE"
echo "Full log: $LOG"
CURRENT_BRANCH="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
if [ "$CURRENT_BRANCH" != "$BRANCH" ]; then
  echo "on '$CURRENT_BRANCH' but will run '$BRANCH'."
  echo "the test scripts used from here come from '$CURRENT_BRANCH'."
fi

for s in "${ALL_STAGES[@]}"; do
  selected "$s" || continue
  banner "$s"
  start=$(date +%s)
  "stage_$s"
  rc=$?
  elapsed=$(( $(date +%s) - start ))
  if [ $rc -eq 0 ]; then
    SUMMARY+=("PASS  $s (${elapsed}s)")
  else
    SUMMARY+=("FAIL  $s (${elapsed}s)")
    FAILED=1
  fi
  pause
done

banner "summary"
printf '%s\n' "${SUMMARY[@]}"
echo
echo "Log saved to $LOG"
exit $FAILED