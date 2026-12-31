#!/bin/sh
# Provider-shape and reliability tests: retries, Retry-After, error classification, the
# Anthropic Messages shape, truncated replies, context overflow and model metadata.
# Everything runs against the local mock endpoint; no key, no network.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
AGENT=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
TMP=$(mktemp -d)
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
  remove_tmp "$TMP"
}
trap cleanup EXIT
fails=0

ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }

command -v python3 >/dev/null 2>&1 || { echo "python3 needed for the mock endpoint; skipping"; exit 0; }
[ -x "$LIMES_BIN" ] || { echo "limes missing: $LIMES_BIN (run just host)" >&2; exit 1; }
[ -f "$AGENT" ] || { echo "agent component missing: $AGENT (run just kernel)" >&2; exit 1; }

start_server() { # port, replies file, [usage]
  python3 "$ROOT/tests/mock_llm.py" "$1" "$2" ${3:-} &
  SERVER_PID=$!
  i=0
  while [ $i -lt 200 ]; do
    if python3 - "$1" <<'PY' 2>/dev/null
import socket, sys
s = socket.socket()
s.settimeout(0.1)
s.connect(("127.0.0.1", int(sys.argv[1])))
s.close()
PY
    then return 0; fi
    i=$((i + 1)); sleep 0.15
  done
  echo "the mock endpoint did not start within 30s" >&2; exit 1
}

stop_server() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
  SERVER_PID=""
}

run_with() { # port, workdir, task, extra env...
  port=$1; work=$2; task=$3; shift 3
  (cd "$work" && env LIMES_API_BASE="http://127.0.0.1:$port/v1" LIMES_API_KEY=test-key \
    LIMES_AGENT_COMPONENT="$AGENT" LIMES_HOME="$work/.limes" "$@" \
    "$LIMES_BIN" run --session s "$task" > "$work/out" 2> "$work/err")
}

# ---- a rate limit is retried, and the run survives -----------------------------------
port=18501
work=$TMP/retry && mkdir -p "$work"
cat > "$TMP/replies-retry.jsonl" <<'MOCK'
@status=429 retry-after=1 rate limited
{"action":"done","summary":"finished after a retry"}
MOCK
start_server "$port" "$TMP/replies-retry.jsonl" "120,30,0"
started=$(date +%s%N)
rc=0
run_with "$port" "$work" "retry me" LIMES_LLM_RETRIES=3 || rc=$?
finished=$(date +%s%N)
elapsed_ms=$(( (finished - started) / 1000000 ))
stop_server
check "a 429 is retried and the run completes" "0" "$rc"
check "the retry produced the real answer" "finished after a retry" "$(cat "$work/out")"
if [ "$elapsed_ms" -ge 1000 ]; then
  ok "Retry-After was honoured (waited ${elapsed_ms} ms)"
else
  bad "Retry-After was ignored (came back in ${elapsed_ms} ms)"
fi
check "the model was called twice" "2" "$(wc -l < "$TMP/replies-retry.jsonl.requests" | tr -d ' ')"

# ---- a bad request is not retried ----------------------------------------------------
port=18502
work=$TMP/norety && mkdir -p "$work"
cat > "$TMP/replies-400.jsonl" <<'MOCK'
@status=400 bad parameters
MOCK
start_server "$port" "$TMP/replies-400.jsonl" "120,30,0"
rc=0
run_with "$port" "$work" "break me" LIMES_LLM_RETRIES=3 || rc=$?
stop_server
check "a 400 fails the run" "1" "$rc"
check "a 400 is not retried (one request only)" "1" \
  "$(wc -l < "$TMP/replies-400.jsonl.requests" | tr -d ' ')"
case $(cat "$work/err") in
  *'bad-request:'*) ok "the 400 is reported as a bad request" ;;
  *) bad "the 400 was not classified: $(tail -2 "$work/err")" ;;
esac

# ---- a truncated reply becomes a correction, not a dead run --------------------------
port=18503
work=$TMP/trunc && mkdir -p "$work"
cat > "$TMP/replies-trunc.jsonl" <<'MOCK'
@finish=length {"action":"exec","shell":"echo partial
{"action":"done","summary":"recovered from truncation"}
MOCK
start_server "$port" "$TMP/replies-trunc.jsonl" "120,30,0"
rc=0
run_with "$port" "$work" "cut me off" LIMES_LLM_RETRIES=0 || rc=$?
stop_server
check "a truncated reply does not kill the run" "0" "$rc"
check "the run recovered" "recovered from truncation" "$(cat "$work/out")"
case $(jq -r '[.[] | select(.role=="user") | .content] | join("\n")' \
        "$work/.limes/sessions/s/transcript.json" 2>/dev/null) in
  *'truncated'*) ok "the model was told its reply was truncated" ;;
  *) bad "no truncation notice reached the model" ;;
esac

# ---- a context overflow keeps memory and retries with a bounded request --------------
# Five exec turns make the transcript longer than the bounded view; the provider then
# answers context-overflow once. The transcript must keep the early "kept-early" output,
# while the recovery request must omit it (system + most recent messages + the factual note).
port=18504
work=$TMP/overflow && mkdir -p "$work"
cat > "$TMP/replies-overflow.jsonl" <<'MOCK'
{"action":"exec","shell":"echo kept-early","timeout_s":5}
{"action":"exec","shell":"echo step-2","timeout_s":5}
{"action":"exec","shell":"echo step-3","timeout_s":5}
{"action":"exec","shell":"echo step-4","timeout_s":5}
{"action":"exec","shell":"echo step-5","timeout_s":5}
@status=400 overflow maximum context
{"action":"done","summary":"recovered without deleting memory"}
MOCK
start_server "$port" "$TMP/replies-overflow.jsonl" "120,30,0"
rc=0
run_with "$port" "$work" "overflow me" LIMES_LLM_RETRIES=0 || rc=$?
stop_server
check "a context overflow does not kill the run" "0" "$rc"
check "the run recovered without deleting memory" "recovered without deleting memory" "$(cat "$work/out")"
overflow_transcript=$(jq -r '[.[] | .content] | join("\n")' \
  "$work/.limes/sessions/s/transcript.json" 2>/dev/null || true)
overflow_request=$(jq -r '[.messages[].content] | join("\n")' \
  "$TMP/replies-overflow.jsonl.last_request" 2>/dev/null || true)
kept_memory=no; kept_request=no; note_memory=no; note_request=no
case $overflow_transcript in *kept-early*) kept_memory=yes ;; esac
case $overflow_request in *kept-early*) kept_request=yes ;; esac
case $overflow_transcript in *'omitted from this request only'*) note_memory=yes ;; esac
case $overflow_request in *'omitted from this request only'*) note_request=yes ;; esac
overflow_requests=$(wc -l < "$TMP/replies-overflow.jsonl.requests" | tr -d ' ')
check "context overflow keeps memory and retries with a bounded request" \
  "yes|no|yes|yes|7" \
  "$kept_memory|$kept_request|$note_memory|$note_request|$overflow_requests"

# ---- a bounded recovery request that also overflows fails honestly, keeping memory ----
# The provider answers context-overflow twice: first for the full transcript, then for the
# bounded request. The run fails with the typed error; the transcript keeps every message (and
# one note), and no third request is made.
port=18507
work=$TMP/overflow2 && mkdir -p "$work"
cat > "$TMP/replies-overflow2.jsonl" <<'MOCK'
{"action":"exec","shell":"echo kept-early","timeout_s":5}
{"action":"exec","shell":"echo step-2","timeout_s":5}
{"action":"exec","shell":"echo step-3","timeout_s":5}
{"action":"exec","shell":"echo step-4","timeout_s":5}
{"action":"exec","shell":"echo step-5","timeout_s":5}
@status=400 overflow maximum context
@status=400 overflow maximum context
MOCK
start_server "$port" "$TMP/replies-overflow2.jsonl" "120,30,0"
rc=0
run_with "$port" "$work" "overflow twice" LIMES_LLM_RETRIES=0 || rc=$?
stop_server
overflow2_typed=no
case $(cat "$work/err" 2>/dev/null || true) in
  *'the model call failed: context-overflow'*) overflow2_typed=yes ;;
esac
check "a second context overflow fails the run with the typed error" "1|yes" "$rc|$overflow2_typed"
overflow2_transcript=$(jq -r '[.[] | .content] | join("\n")' \
  "$work/.limes/sessions/s/transcript.json" 2>/dev/null || true)
overflow2_request=$(jq -r '[.messages[].content] | join("\n")' \
  "$TMP/replies-overflow2.jsonl.last_request" 2>/dev/null || true)
kept2_memory=no; note2_memory=no; kept2_request=no
case $overflow2_transcript in *kept-early*) kept2_memory=yes ;; esac
case $overflow2_transcript in *'omitted from this request only'*) note2_memory=yes ;; esac
case $overflow2_request in *kept-early*) kept2_request=yes ;; esac
overflow2_requests=$(wc -l < "$TMP/replies-overflow2.jsonl.requests" | tr -d ' ')
check "a second overflow keeps memory and makes no third request" \
  "yes|yes|no|7" \
  "$kept2_memory|$note2_memory|$kept2_request|$overflow2_requests"

# ---- the Anthropic Messages shape ----------------------------------------------------
port=18505
work=$TMP/anthropic && mkdir -p "$work"
cat > "$TMP/replies-anth.jsonl" <<'MOCK'
{"action":"done","summary":"finished over messages api"}
MOCK
start_server "$port" "$TMP/replies-anth.jsonl" "120,30,4"
rc=0
run_with "$port" "$work" "talk to anthropic" \
  LIMES_API_STYLE=anthropic LIMES_MAX_TOKENS=512 LIMES_LLM_RETRIES=0 || rc=$?
stop_server
check "the Anthropic shape runs a full loop" "0" "$rc"
check "the Anthropic reply was read" "finished over messages api" "$(cat "$work/out")"
check "the request put system at the top level" "string" \
  "$(jq -r '.system | type' "$TMP/replies-anth.jsonl.last_request" 2>/dev/null)"
check "the request sent max_tokens" "512" \
  "$(jq -r '.max_tokens' "$TMP/replies-anth.jsonl.last_request" 2>/dev/null)"
check "the messages carry no system role" "0" \
  "$(jq -r '[.messages[] | select(.role=="system")] | length' "$TMP/replies-anth.jsonl.last_request" 2>/dev/null)"
check "Anthropic usage was accounted" "120" \
  "$(jq -r .in_tokens "$work/.limes/sessions/s/meta.json")"

# ---- model metadata drives the context window ---------------------------------------
port=18506
work=$TMP/models && mkdir -p "$work"
cat > "$TMP/replies-models.jsonl" <<'MOCK'
{"action":"done","summary":"ran with metadata"}
MOCK
start_server "$port" "$TMP/replies-models.jsonl" "10,2,0"
listed=$(cd "$work" && LIMES_API_BASE="http://127.0.0.1:$port/v1" LIMES_API_KEY=test-key \
  LIMES_MODEL=mock-model "$LIMES_BIN" models 2>&1)
stop_server
case $listed in
  *mock-model*) ok "\`limes models\` lists the endpoint's models" ;;
  *) bad "models listing did not include the model: $listed" ;;
esac
case $listed in
  *100000*) ok "the listing shows the model's context window" ;;
  *) bad "the listing has no context window: $listed" ;;
esac

printf '\n%s\n' "----------------------------------------"
if [ "$fails" -eq 0 ]; then echo "all llm checks passed"; else echo "$fails llm check(s) failed"; exit 1; fi
