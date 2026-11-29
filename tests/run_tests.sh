# !/usr/bin/env bash
# sudo bash tests/run_tests.sh # run everything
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

}

t_failover() {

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


