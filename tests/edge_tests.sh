#!/bin/sh
# The optional limes edge: external protocols -> one limes session, no loop moved outward.
#
# Offline on loopback: a mock console records the task it was given and answers one finished
# session. No model, provider key or container is involved.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/ports.sh"
EDGE=${EDGE:-$ROOT/build/edge/limes-edge}
MOCK=$ROOT/tests/mock_edge_console.py
[ -x "$EDGE" ] || { echo "limes-edge missing: $EDGE (run just edge)" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "python3 needed; skipping"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "jq needed; skipping"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "curl needed; skipping"; exit 0; }

TMP=$(mktemp -d)
PIDS=""
track() { PIDS="$PIDS $1"; }
cleanup() {
  for pid in $PIDS; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$TMP"
  return 0
}
trap cleanup EXIT

set -- $(alloc_ports 2)
MOCK_PORT=$1
EDGE_PORT=$2

fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }
contains() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: missing [$3] in [$2]" ;; esac; }

wait_port() {
  i=0
  while [ $i -lt 200 ]; do
    if python3 - "$1" <<'PROBE' 2>/dev/null
import socket, sys
s = socket.socket(); s.settimeout(0.1)
s.connect(("127.0.0.1", int(sys.argv[1]))); s.close()
PROBE
    then return 0; fi
    i=$((i + 1)); sleep 0.15
  done
  echo "port $1 did not open" >&2
  return 1
}

mkdir -p "$TMP/skills/alpha" "$TMP/skills/bad"
cat > "$TMP/skills/alpha/SKILL.md" <<'SKILL'
---
name: alpha
description: A valid test skill.
---
# Alpha
SKILL
cat > "$TMP/skills/bad/SKILL.md" <<'SKILL'
---
name: bad
---
# Bad
SKILL

(cd "$TMP" && exec python3 "$MOCK" "$MOCK_PORT" "$TMP") > "$TMP/mock.log" 2>&1 &
track $!
wait_port "$MOCK_PORT"

LIMES_EDGE_TOKEN=test-token \
LIMES_EDGE_LISTEN="127.0.0.1:$EDGE_PORT" \
LIMES_EDGE_PUBLIC_URL="http://127.0.0.1:$EDGE_PORT" \
LIMES_CONSOLE_URL="http://127.0.0.1:$MOCK_PORT" \
LIMES_SKILLS="$TMP/skills" \
"$EDGE" > "$TMP/edge.out" 2> "$TMP/edge.err" &
track $!
wait_port "$EDGE_PORT"

BASE="http://127.0.0.1:$EDGE_PORT"
AUTH="Authorization: Bearer test-token"

code=$(curl -sS -o "$TMP/health.out" -w '%{http_code}' "$BASE/health")
check "health is public" "200" "$code"
check "health says ok" "true" "$(jq -r '.ok' "$TMP/health.out")"

code=$(curl -sS -o "$TMP/unauth.out" -w '%{http_code}' "$BASE/v1/models")
check "the edge requires the operator bearer token" "401" "$code"

code=$(curl -sS -o "$TMP/models.out" -w '%{http_code}' -H "$AUTH" "$BASE/v1/models")
check "OpenAI models endpoint answers" "200" "$code"
check "models lists limes" "limes" "$(jq -r '.data[0].id' "$TMP/models.out")"

code=$(curl -sS -o "$TMP/chat.out" -w '%{http_code}' -H "$AUTH" \
  -H 'content-type: application/json' \
  --data-binary '{"model":"limes","messages":[{"role":"user","content":"say hi"}]}' \
  "$BASE/v1/chat/completions")
check "OpenAI chat completions answers" "200" "$code"
check "chat returns the session summary" "hello from limes" \
  "$(jq -r '.choices[0].message.content' "$TMP/chat.out")"
contains "the console received the conversation as a task" \
  "$(cat "$TMP/create.json")" 'say hi'

code=$(curl -sS -o "$TMP/anthropic.out" -w '%{http_code}' \
  -H 'x-api-key: test-token' -H 'anthropic-version: 2023-06-01' \
  -H 'content-type: application/json' \
  --data-binary '{"model":"limes","max_tokens":32,"messages":[{"role":"user","content":"say hi"}]}' \
  "$BASE/v1/messages")
check "Anthropic messages answers" "200" "$code"
check "anthropic returns the session summary" "hello from limes" \
  "$(jq -r '.content[0].text' "$TMP/anthropic.out")"

code=$(curl -sS -o "$TMP/skills.out" -w '%{http_code}' -H "$AUTH" "$BASE/v1/limes/skills")
check "skills index answers" "200" "$code"
check "skills index lists the valid skill" "alpha" \
  "$(jq -r '.skills[0].name' "$TMP/skills.out")"
check "skills index omits the broken skill" "1" "$(jq -r '.skills | length' "$TMP/skills.out")"

code=$(curl -sS -o "$TMP/validate.out" -w '%{http_code}' -H "$AUTH" \
  "$BASE/v1/limes/skills/validate?path=$TMP/skills/bad")
check "skill validation answers" "200" "$code"
check "skill validation reports the missing description" "true" \
  "$(jq -r '.faults | length > 0' "$TMP/validate.out")"

code=$(curl -sS -o "$TMP/acp.out" -D "$TMP/acp.headers" -w '%{http_code}' -H "$AUTH" \
  -H 'content-type: application/json' \
  --data-binary '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}' \
  "$BASE/acp")
check "ACP initialize answers" "200" "$code"
contains "ACP initialize names a connection" "$(cat "$TMP/acp.headers")" 'acp-connection-id:'
check "ACP initialize has a result" "true" "$(jq -r 'has("result")' "$TMP/acp.out")"

if python3 "$ROOT/tests/acp_drive.py" 127.0.0.1 "$EDGE_PORT" test-token > "$TMP/acp-drive.out" 2>&1; then
  ok "ACP session/new and session/prompt reach the task runner"
else
  bad "ACP session/new and session/prompt: $(cat "$TMP/acp-drive.out")"
fi

code=$(curl -sS -o "$TMP/card.out" -w '%{http_code}' -H "$AUTH" \
  "$BASE/.well-known/agent-card.json")
check "A2A agent card answers" "200" "$code"
check "A2A card names limes" "limes" "$(jq -r '.name' "$TMP/card.out")"

code=$(curl -sS -o "$TMP/a2a.out" -w '%{http_code}' -H "$AUTH" \
  -H 'content-type: application/json' -H 'a2a-version: 1.0' \
  --data-binary '{"jsonrpc":"2.0","id":1,"method":"SendMessage","params":{"message":{"messageId":"m-1","role":"ROLE_USER","parts":[{"text":"say hi"}]}}}' \
  "$BASE/a2a")
check "A2A SendMessage answers" "200" "$code"
contains "A2A task completes" "$(cat "$TMP/a2a.out")" 'TASK_STATE_COMPLETED'
contains "A2A result carries the session answer" "$(cat "$TMP/a2a.out")" 'hello from limes'

if grep -q 'test-token' "$TMP/edge.out" "$TMP/edge.err" "$TMP/chat.out" 2>/dev/null; then
  bad "the edge leaked the bearer token into output"
else
  ok "the edge does not print the bearer token"
fi

if grep -Eq 'moonbitstack|marianoguerra|moonmcp|moonmuse' "$ROOT/gateway/src/moon.pkg"; then
  bad "the credential gateway picked up an MCP/LLM SDK dependency"
else
  ok "the credential gateway stayed a lightweight raw proxy"
fi

if [ "$fails" -eq 0 ]; then echo "all edge checks passed"; else
  echo "$fails edge check(s) failed" >&2
  exit 1
fi
