# !/usr/bin/env bash
# sudo bash tests/run_tests.sh # run everything
# sudo bash ../tests/run_tests.sh
# sudo bash tests/run_tests.sh smoke ai_load # run selected tests

set -uo pipefail

BASE_URL="${BASE_URL:-http://127.0.0.1}"
QUESTION="${QUESTION:-What is this project about?}" # the base question that's asked for the llm
ASK_TIMEOUT="${ASK_TIMEOUT:-300}"
AB_REQUESTS="${AB_REQUESTS:-30000}"
AB_CONCURRENCY="${AB_CONCURRENCY:-100}"
RATE_BURST="${RATE_BURST:-15}"
FAILOVER_CONTAINER="${FAILOVER_CONTAINER:-inference1}"

SMOKE_QUESTION="${SMOKE_QUESTION:-When did Project Blank release?}"
SMOKE_EXPECT_ANSWER="${SMOKE_EXPECT_ANSWER:-1983}"
SMOKE_EXPECT_TITLE="${SMOKE_EXPECT_TITLE:-Project Blank}"
EXPECT_WEB="${EXPECT_WEB:-4}"        
EXPECT_SERVERS="${EXPECT_SERVERS:-3}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS_DIR="${RESULTS_DIR:-$SCRIPT_DIR/results}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
WORK="$(mktemp -d)"
mkdir -p "$RESULTS_DIR"
trap 'rm -rf "$WORK"' EXIT

BODY=$(printf '{"question":"%s","stream":false}' "$QUESTION")
SUMMARY_FILE="$RESULTS_DIR/summary-$STAMP.txt"
declare -a RESULT_LINES=()

say() { echo "[test] $*"; }

# [post] a question (optional 2nd argument: a different JSON body than the default one)
ask() {
	curl -s -o "$1" -w '%{http_code} %{time_total}\n' -m "$ASK_TIMEOUT" -X POST "$BASE_URL/api/ask" -H 'Content-Type: application/json' -d "${2:-$BODY}" || true
}

t_smoke() {
	local ok=0 code out smoke_body
	code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/health")
	say "GET /health -> $code"; [ "$code" = "200" ] || ok=1

	code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$BASE_URL/health/ai")
	say "GET /health/ai (model loaded) -> $code"; [ "$code" = "200" ] || ok=1

	code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/")
	say "GET / -> $code"; [ "$code" = "200" ] || ok=1

	# ask a question with a known answer and check the whole RAG path
	smoke_body=$(python3 -I -c 'import json,sys; print(json.dumps({"question": sys.argv[1]}))' "$SMOKE_QUESTION")
	out=$(ask "$WORK/smoke.json" "$smoke_body")
	say "POST /api/ask ($SMOKE_QUESTION) -> $out"
	[ "${out%% *}" = "200" ] || ok=1

	python3 -I - "$WORK/smoke.json" "$SMOKE_EXPECT_ANSWER" "$SMOKE_EXPECT_TITLE" <<'PY' || ok=1
import sys, json
path, want_answer, want_title = sys.argv[1:4]
try:
    text = open(path, errors="replace").read()
except OSError:
    text = ""
events = []
for block in text.split("\n\n"):
    ev = data = None
    for line in block.splitlines():
        if line.startswith("event: "): ev = line[7:]
        elif line.startswith("data: "): data = line[6:]
    if ev:
        try: events.append((ev, json.loads(data)))
        except Exception: events.append((ev, None))

sources = next((d for e, d in events if e == "sources"), None) or []
answer = "".join(d.get("t", "") for e, d in events if e == "token" and isinstance(d, dict))
done = any(e == "done" for e, _ in events)
errored = any(e == "error" for e, _ in events)
titles = [s.get("title", "") for s in sources if isinstance(s, dict)]

ok = True
def check(passed, label):
    global ok
    print(f"[test] {'ok  ' if passed else 'FAIL'} {label}")
    ok = ok and passed

check(len(sources) > 0, f"answer cites sources ({len(sources)} returned)")
check(any(want_title.lower() in t.lower() for t in titles), f"retrieval found the right document ('{want_title}' in {titles})")
check(done and not errored, "answer stream finished with a done event and no error event")
check(want_answer.lower() in answer.lower(), f"answer contains '{want_answer}'")
print(f"[test] answer (first 300 chars): {answer[:300]!r}")
sys.exit(0 if ok else 1)
PY
	return $ok
}

# --- frontend load -----------------------------------------------------------
sample_stack() {
	local prefix=$1
	while :; do
		if command -v docker >/dev/null 2>&1; then
			docker ps --format '{{.Names}}' 2>/dev/null | grep -cE '^web[1-6]$' >> "$prefix.count"
		fi
		curl -s -m 3 -D - -o /dev/null "$BASE_URL/" 2>/dev/null | tr -d '\r' \
			| awk -F': ' 'tolower($1)=="x-served-by" {print $2}' >> "$prefix.served"
		sleep 1
	done
}

t_frontend_load() {
	command -v ab >/dev/null || { say "ab not installed (apt-get install -y apache2-utils)"; return 1; }
	local ok=0 sampler failed non2xx rps p50 p95 p99 maxweb servers waited=0
	: > "$WORK/fl.count"; : > "$WORK/fl.served"

	say "ab -n $AB_REQUESTS -c $AB_CONCURRENCY $BASE_URL/"
	sample_stack "$WORK/fl" &
	sampler=$!
	ab -n "$AB_REQUESTS" -c "$AB_CONCURRENCY" "$BASE_URL/" > "$WORK/ab.txt" 2>&1
	cat "$WORK/ab.txt"

	# the autoscaler may still be starting a container when the load ends; give it a moment
	while [ "$EXPECT_WEB" -gt 0 ] && [ "$(sort -n "$WORK/fl.count" | tail -1)" -lt "$EXPECT_WEB" ] 2>/dev/null && [ "$waited" -lt 45 ]; do
		sleep 5; waited=$((waited + 5))
	done
	kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null

	failed=$(awk '/^Failed requests:/ {print $3}' "$WORK/ab.txt")
	non2xx=$(awk '/^Non-2xx responses:/ {print $3}' "$WORK/ab.txt")
	rps=$(awk '/^Requests per second:/ {print $4}' "$WORK/ab.txt")
	p50=$(awk '$1=="50%" {print $2}' "$WORK/ab.txt"); p95=$(awk '$1=="95%" {print $2}' "$WORK/ab.txt"); p99=$(awk '$1=="99%" {print $2}' "$WORK/ab.txt")
	say "failed=${failed:-?} non2xx=${non2xx:-0} requests/s=${rps:-?} latency ms p50/p95/p99 = ${p50:-?} / ${p95:-?} / ${p99:-?}"
	[ "${failed:-1}" = "0" ] && [ "${non2xx:-0}" = "0" ] || ok=1

	servers=$(sort -u "$WORK/fl.served" | grep -c .)
	say "distinct web containers that answered: $servers (min expected $EXPECT_SERVERS)"
	[ "$servers" -ge "$EXPECT_SERVERS" ] || { say "FAIL: traffic was not spread over enough web containers"; ok=1; }

	if [ "$EXPECT_WEB" -gt 0 ]; then
		maxweb=$(sort -n "$WORK/fl.count" | tail -1)
		say "most web containers running during the load: ${maxweb:-unknown} (min expected $EXPECT_WEB)"
		[ "${maxweb:-0}" -ge "$EXPECT_WEB" ] || { say "FAIL: the autoscaler did not add web containers (raise AB_REQUESTS, or set EXPECT_WEB=0 to skip)"; ok=1; }
	fi
	return $ok
}

# --- AI load -----------------------------------------------------------------
run_users() {
	local n=$1 i
  	for i in $(seq 1 "$n"); do
    	( ask "$WORK/load_${n}_$i.json" > "$WORK/load_${n}_$i.res" ) &
  	done
  	wait
}

# summarises one round of run_users: a request only counts as good if it returned HTTP 200 AND its event stream ended with a "done" event and no "error" event.
summarize_users() {
	python3 -I - "$1" "$WORK" <<'PY'
import sys, glob, json, math
n, work = sys.argv[1], sys.argv[2]

def pct(values, p):
    if not values:
        return None
    values = sorted(values)
    return values[max(0, math.ceil(p / 100 * len(values)) - 1)]

def fmt(x, digits=1):
    return "n/a" if x is None else f"{x:.{digits}f}"

rows = []
for res in sorted(glob.glob(f"{work}/load_{n}_*.res")):
    try:
        code, secs = open(res).read().split()[:2]
        secs = float(secs)
    except Exception:
        code, secs = "000", 0.0
    try:
        text = open(res[:-4] + ".json", errors="replace").read()
    except OSError:
        text = ""
    done = failed = False
    ttft = tps = None
    for block in text.split("\n\n"):
        event = data = None
        for line in block.splitlines():
            if line.startswith("event: "):
                event = line[7:]
            elif line.startswith("data: "):
                data = line[6:]
        if event == "done":
            done = True
            try:
                d = json.loads(data)
                ttft, tps = d.get("ttft_s"), d.get("tokens_per_s")
            except Exception:
                pass
        elif event == "error":
            failed = True
    rows.append((code, secs, done and not failed, ttft, tps))

total = len(rows)
good = [r for r in rows if r[0] == "200" and r[2]]
c429 = sum(1 for r in rows if r[0] == "429")
bad = total - len(good) - c429
lat = [r[1] for r in good]
ttft = [r[3] for r in good if r[3] is not None]
tps = [r[4] for r in good if r[4] is not None]

print(f"[test] users={n} ok={len(good)}/{total} rate_limited={c429} failed={bad}")
print(f"[test]   total time s   p50={fmt(pct(lat,50))} p95={fmt(pct(lat,95))} max={fmt(max(lat) if lat else None)}")
print(f"[test]   first token s  p50={fmt(pct(ttft,50))} p95={fmt(pct(ttft,95))}")
print(f"[test]   tokens/s       avg={fmt(sum(tps)/len(tps) if tps else None, 2)} min={fmt(min(tps) if tps else None, 2)}")
if c429:
    print(f"[test] {c429} request(s) got 429. The Nginx limit is applying to the test client!")
    print("[test]       Exempt 127.0.0.1 from the limit in nginx.conf, or run this test from another IP")
sys.exit(0 if len(good) == total and total > 0 else 1)
PY
}

t_ai_load() {
	local ok=0 n
  	for n in 1 5 10; do
    	say "--- $n concurrent user(s) ---"
    	run_users "$n"
    	summarize_users "$n" || ok=1
  	done
  	return $ok
}

t_failover() {
	local ok=0 out i
  	docker inspect "$FAILOVER_CONTAINER" >/dev/null 2>&1 || { say "container $FAILOVER_CONTAINER not found"; return 1; }

  	# bring the container back even if it fails
  	trap 'say "restoring $FAILOVER_CONTAINER"; docker start '"$FAILOVER_CONTAINER"' >/dev/null 2>&1' RETURN

  	say "baseline question"
  	out=$(ask "$WORK/fo_base.json"); say "baseline -> $out"
  	[ "${out%% *}" = "200" ] || ok=1

  	say "starting an in-flight question, then stopping $FAILOVER_CONTAINER"
  	( ask "$WORK/fo_inflight.json" > "$WORK/fo_inflight.res" ) &
  	local bg=$!
  	sleep 3
  	docker stop "$FAILOVER_CONTAINER" >/dev/null
  	say "$FAILOVER_CONTAINER stopped"
  	wait "$bg"
  	say "in-flight request result (may fail if it was on the stopped node): $(cat "$WORK/fo_inflight.res")"

  	# sppace the questions out so the Nginx rate limit does not hide the result.
  	for i in 1 2 3; do
    	out=$(ask "$WORK/fo_after_$i.json")
    	say "request $i with $FAILOVER_CONTAINER down -> $out"
    	[ "${out%% *}" = "200" ] || ok=1
    	sleep 7
  	done

  	say "starting $FAILOVER_CONTAINER again and waiting for healthy"
  	docker start "$FAILOVER_CONTAINER" >/dev/null

  	local waited=0
  	until [ "$(docker inspect -f '{{.State.Health.Status}}' "$FAILOVER_CONTAINER" 2>/dev/null)" = "healthy" ]; do
    	sleep 5; waited=$((waited + 5))
    	[ "$waited" -ge 180 ] && { say "FAIL: $FAILOVER_CONTAINER not healthy after 180s"; ok=1; break; }
  	done

  	say "$FAILOVER_CONTAINER status: $(docker inspect -f '{{.State.Health.Status}}' "$FAILOVER_CONTAINER" 2>/dev/null)"
  	return $ok
}

t_rate_limit() {
	say "sending $RATE_BURST rapid requests to /api/ask (each cut off after 5s)"
  	seq 1 "$RATE_BURST" | xargs -P "$RATE_BURST" -I{} curl -s -o /dev/null -m 5 -w '%{http_code}\n' -X POST "$BASE_URL/api/ask" -H 'Content-Type: application/json' -d "$BODY" > "$WORK/rl.codes" 2>/dev/null
  	sort "$WORK/rl.codes" | uniq -c | sed 's/^/[test] status count: /'
  	local c429
  	c429=$(grep -c '^429$' "$WORK/rl.codes" || true)
  	say "429 responses: $c429"
  	[ "$c429" -ge 1 ]
}

ALL_TESTS=(smoke frontend_load ai_load rate_limit)
if [ "$#" -gt 0 ]; then TESTS=("$@"); else TESTS=("${ALL_TESTS[@]}"); fi

failed=0
for t in "${TESTS[@]}"; do
	if ! declare -F "t_$t" >/dev/null; then
    	echo "unknown test: $t (choose from: ${ALL_TESTS[*]})"; exit 2
  	fi
  	log="$RESULTS_DIR/$t-$STAMP.log"
  	echo "=== $t ($(date -u +%FT%TZ)) ===" | tee "$log"
  	if "t_$t" 2>&1 | tee -a "$log"; then
    	RESULT_LINES+=("PASS  $t"); echo "RESULT: PASS" | tee -a "$log"
  	else
    	RESULT_LINES+=("FAIL  $t"); echo "RESULT: FAIL" | tee -a "$log"; failed=1
  	fi
done

{
  	echo "Test run $STAMP against $BASE_URL"
  	printf '%s\n' "${RESULT_LINES[@]}"
} | tee "$SUMMARY_FILE"
echo "Logs written to $RESULTS_DIR"
exit $failed