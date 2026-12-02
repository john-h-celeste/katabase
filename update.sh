#!/usr/bin/env bash
# 
# Just made a separate script
#
# usage: ./update.sh <PROJECT_ID> [BRANCH]
#   PROJECT_ID   GCP project that is already deployed (required)
#   BRANCH       git branch the VM should run (default: the branch you have checked out)

set -euo pipefail

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; }
die()   { echo "ERROR: $*" >&2; exit 1; }
log()   { echo "[update] $*"; }

PROJECT="${1:-}"
[ -n "$PROJECT" ] && [ "$PROJECT" != "-h" ] && [ "$PROJECT" != "--help" ] || { usage; exit 1; }
BRANCH="${2:-}"

ZONE="${ZONE:-us-east1-b}"
REGION="${REGION:-us-east1}"
VM="${VM:-rag-vm}"
ADDR="${ADDR:-rag-lb-ip}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
[ -f deploy.sh ] || die "run this from the repo (deploy.sh not found next to update.sh)"

export TF_CLI_ARGS_apply="${TF_CLI_ARGS_apply:--parallelism=2}"

# ------------------------------------------------------------ 1. latest code in Cloud Shell
if [ -n "$BRANCH" ]; then
  git fetch origin "$BRANCH"
  git checkout "$BRANCH"
else
  BRANCH="$(git rev-parse --abbrev-ref HEAD)"
fi
log "pulling the latest '$BRANCH' into this clone"
git pull --ff-only origin "$BRANCH" || die "git pull failed (local changes or wrong ownership? see the README)"

gcloud config set project "$PROJECT" >/dev/null 2>&1

vm_start_time() {
  gcloud compute instances describe "$VM" --zone "$ZONE" --project "$PROJECT" \
    --format='value(lastStartTimestamp)' 2>/dev/null || true
}

vm_status() {
  gcloud compute instances describe "$VM" --zone "$ZONE" --project "$PROJECT" \
    --format='value(status)' 2>/dev/null || true
}

# ------------------------------------------------------------ 2. Terraform / startup script
BEFORE="$(vm_start_time)"
log "applying Terraform changes (nothing happens if nothing changed)"
bash ./deploy.sh "$PROJECT" "$BRANCH"
AFTER="$(vm_start_time)"
STATUS="$(vm_status)"

LB_IP="$(gcloud compute addresses describe "$ADDR" --region "$REGION" --project "$PROJECT" --format='value(address)')"
[ -n "$LB_IP" ] || die "could not read the load balancer address '$ADDR'"

# ------------------------------------------------------------ 3. update the running VM
if [ -z "$STATUS" ]; then
  die "VM '$VM' was not found in project '$PROJECT' (zone $ZONE). Check the project ID, or run: bash ./deploy.sh $PROJECT"
elif [ "$STATUS" != "RUNNING" ]; then
  log "the VM is $STATUS (stopped to save credits?); starting it. Its startup script pulls the new code and rebuilds."
  gcloud compute instances start "$VM" --zone "$ZONE" --project "$PROJECT" || die "could not start the VM"
elif [ -z "$BEFORE" ] || [ "$BEFORE" != "$AFTER" ]; then
  log "the VM was just created or restarted; its startup script is pulling the new code and rebuilding. Nothing else to do."
else
  log "updating the code on the VM and rebuilding the containers"
  gcloud compute ssh "$VM" --zone "$ZONE" --project "$PROJECT" --tunnel-through-iap --quiet --command '
set -e
cd /opt/ha-rag
sudo git fetch origin "'"$BRANCH"'"
sudo git checkout -B "'"$BRANCH"'" "origin/'"$BRANCH"'"
sudo git reset --hard "origin/'"$BRANCH"'"
cd docker
sudo docker compose --profile scale build
sudo docker compose up -d --remove-orphans --force-recreate nginx web1 web2 web3
sudo systemctl restart ha-autoscale || true
' || die "could not update the VM over SSH"
fi

# ------------------------------------------------------------ 4. wait until ready
log "waiting for the site to be ready (up to 40 minutes after a restart)..."
start=$(date +%s)
while true; do
  code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://$LB_IP/health/ai" || true)
  if [ "$code" = "200" ]; then
    log "ready: http://$LB_IP/"
    exit 0
  fi
  waited=$(( $(date +%s) - start ))
  [ "$waited" -lt 2400 ] || die "gave up after ${waited}s (last status: ${code:-none})"
  echo "  waiting... ${waited}s (status: ${code:-none})"
  sleep 15
done