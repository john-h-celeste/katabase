#!/bin/bash

HOST=127.0.0.1
PORT=11434
CHAT_MODEL=${CHAT_MODEL:-llama3.2:3b}
EMBED_MODEL=${EMBED_MODEL:-nomic-embed-text}
NUM_CTX=${NUM_CTX:-4096}
MARK=/tmp/ollama-ready

http() {
	local method=$1 path=$2 body=${3:-} resp
	exec 3<>"/dev/tcp/$HOST/$PORT" || return 1
	printf '%s %s HTTP/1.0\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s' \
		"$method" "$path" "${#body}" "$body" >&3
	resp=$(cat <&3)
	exec 3<&- 3>&-
	case "$resp" in
		"HTTP/1."*" 200 "*) printf '%s' "$resp" ;;
		*) return 1 ;;
	esac
}

# both models currently loaded in memory?
models_loaded() {
	local ps
	ps=$(http GET /api/ps) || return 1
	grep -q "\"$CHAT_MODEL\"" <<< "$ps" && grep -q "\"$EMBED_MODEL" <<< "$ps"
}

# cheap path: already proven ready and still loaded
if [ -f "$MARK" ] && models_loaded; then
	exit 0
fi

# full test: the model must load and answer a real prompt
out=$(http POST /api/generate \
	"{\"model\":\"$CHAT_MODEL\",\"prompt\":\"Reply with the single word: OK\",\"stream\":false,\"options\":{\"num_predict\":8,\"num_ctx\":$NUM_CTX}}") || exit 1
grep -q '"done":true' <<< "$out" || exit 1
grep -q '"error"' <<< "$out" && exit 1

# the embedding model must load and return a vector (the app embeds every question)
out=$(http POST /api/embed "{\"model\":\"$EMBED_MODEL\",\"input\":\"search_query: readiness check\"}") || exit 1
grep -q '"embeddings":\[\[' <<< "$out" || exit 1

touch "$MARK"
exit 0