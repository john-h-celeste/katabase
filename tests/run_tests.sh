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

# [post] a question
ask() {
	curl -s -o "$1" -w '%{http_code} %{time_total}\n' -m "$ASK_TIMEOUT" -X POST "$BASE_URL/api/ask" -H 'Content-Type: application/json' -d "$BODY" || true
}

t_smoke() {
	local ok=0 code out
	code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/health")
	say "GET /health -> $code"; [ "$code" = "200" ] || ok=1

	code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$BASE_URL/health/ai")
	say "GET /health/ai (model loaded) -> $code"; [ "$code" = "200" ] || ok=1

	code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/")
	say "GET / -> $code"; [ "$code" = "200" ] || ok=1

	out=$(ask "$WORK/smoke.json")
	say "POST /api/ask -> $out"
	[ "${out%% *}" = "200" ] || ok=1
	if grep -qi 'sources' "$WORK/smoke.json"; then
    	say "answer includes sources"
	else
		say "FAIL: answer has no sources field"; ok=1
	fi
	say "answer (first 300 chars): $(head -c 300 "$WORK/smoke.json")"
	return $ok
}

t_frontend_load() {
	command -v ab >/dev/null || { say "ab not installed (apt-get install -y apache2-utils)"; return 1; }
	say "ab -n $AB_REQUESTS -c $AB_CONCURRENCY $BASE_URL/"
	ab -n "$AB_REQUESTS" -c "$AB_CONCURRENCY" "$BASE_URL/" > "$WORK/ab.txt" 2>&1
	cat "$WORK/ab.txt"
	local failed non2xx
	failed=$(awk '/^Failed requests:/ {print $3}' "$WORK/ab.txt")
	non2xx=$(awk '/^Non-2xx responses:/ {print $3}' "$WORK/ab.txt")
	say "failed=${failed:-?} non2xx=${non2xx:-0}"
	[ "${failed:-1}" = "0" ] && [ "${non2xx:-0}" = "0" ]
}

run_users() {
	local n=$1 i
  	for i in $(seq 1 "$n"); do
    	( ask "$WORK/load_${n}_$i.json" > "$WORK/load_${n}_$i.res" ) &
  	done
  	wait
}

t_ai_load() {
	local ok=0 n
  	for n in 1 5 10; do
    	say "--- $n concurrent user(s) ---"
    	run_users "$n"
    	local total=0 ok200=0 c429=0 other=0 sum=0 max=0 min=999999 code secs
    	for f in "$WORK"/load_${n}_*.res; do
      		read -r code secs < "$f" || { code=000; secs=0; }
      		total=$((total + 1))
      		case "$code" in
        		200) ok200=$((ok200 + 1)) ;;
        		429) c429=$((c429 + 1)) ;;
        		*)   other=$((other + 1)) ;;
      		esac
      		sum=$(awk -v a="$sum" -v b="$secs" 'BEGIN{print a+b}')
      		max=$(awk -v a="$max" -v b="$secs" 'BEGIN{print (b>a)?b:a}')
      		min=$(awk -v a="$min" -v b="$secs" 'BEGIN{print (b<a)?b:a}')
    	done
    	say "users=$n ok=$ok200 rate_limited=$c429 errors=$other  time min/avg/max = $min / $(awk -v s="$sum" -v t="$total" 'BEGIN{printf "%.1f", s/t}') / $max s"
    	[ "$ok200" -eq "$total" ] || ok=1
    	if [ "$c429" -gt 0 ]; then
      		say "$c429 request(s) got 429. The Nginx limit is applying to the test client!"
      		say "      Exempt 127.0.0.1 from the limit in nginx.conf, or run this test from another IP"
    	fi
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

ALL_TESTS=(smoke frontend_load ai_load failover rate_limit)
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