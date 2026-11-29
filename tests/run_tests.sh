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

}

t_frontend_load() {

}

run_users() {

}

t_ai_load() {

}

t_failover() {

}

t_rate_limit() {

}


