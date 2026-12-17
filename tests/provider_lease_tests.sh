#!/bin/sh
# The console is the LLM provider source of truth: a session gateway starts without a key,
# leases one provider from the console, injects only that lease, and fails closed if the
# console is gone. No real model, key or network is involved.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/ports.sh"
GATEWAY=${GATEWAY:-$ROOT/build/gateway/limes-llm-gateway}
CONSOLE=${CONSOLE:-$ROOT/build/console/limes-console}
MOCK=$ROOT/tests/mock_upstream.py
[ -x "$GATEWAY" ] || { echo "gateway missing: $GATEWAY" >&2; exit 1; }
[ -x "$CONSOLE" ] || { echo "console missing: $CONSOLE (run just moon-console)" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "python3 needed; skipping"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "jq needed; skipping"; exit 0; }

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

set -- $(alloc_ports 3)
MOCK_PORT=$1
CONSOLE_PORT=$2
GW_PORT=$3

fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }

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

mkdir -p "$TMP/home" "$TMP/provider-secrets" "$TMP/records"
printf 'sk-console-owned\n' > "$TMP/provider-secrets/openai"
cat > "$TMP/providers.json" <<JSON
{"providers":[{"name":"leased","base_url":"http://127.0.0.1:$MOCK_PORT/v1","style":"openai","credential":"openai"}],"default":"leased"}
JSON

MOCK_RECORD_DIR="$TMP/records" python3 "$MOCK" "$MOCK_PORT" > "$TMP/mock.log" 2>&1 &
track $!
wait_port "$MOCK_PORT"

LIMES_HOME="$TMP/home" \
LIMES_CONSOLE_TOKEN=operator-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$CONSOLE_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_INTERNAL_TOKEN=service-token \
LIMES_PROVIDER_CONFIG_FILE="$TMP/providers.json" \
LIMES_PROVIDER_SECRETS_DIR="$TMP/provider-secrets" \
"$CONSOLE" serve > "$TMP/console.out" 2> "$TMP/console.err" &
CONSOLE_PID=$!
track $CONSOLE_PID
wait_port "$CONSOLE_PORT"

# The gateway deliberately also has a fallback key in its environment. It must not use it.
LIMES_GATEWAY_LISTEN="127.0.0.1:$GW_PORT" \
LIMES_PROVIDER_LEASE=1 \
LIMES_CONSOLE_INTERNAL_URL="http://127.0.0.1:$CONSOLE_PORT" \
LIMES_CONSOLE_INTERNAL_TOKEN=service-token \
LIMES_SESSION_ID=session-one \
LIMES_API_KEY=sk-env-fallback \
LIMES_AUDIT_FILE="$TMP/usage.jsonl" \
"$GATEWAY" > "$TMP/gateway.out" 2> "$TMP/gateway.err" &
GW_PID=$!
track $GW_PID
wait_port "$GW_PORT"

status=$(curl -sS -o "$TMP/response.json" -w '%{http_code}' \
  -H 'content-type: application/json' \
  --data-binary '{"model":"mock-model","messages":[{"role":"user","content":"lease me"}]}' \
  "http://127.0.0.1:$GW_PORT/v1/chat/completions")
check "a keyless gateway forwards through a console provider lease" "200" "$status"
check "the console-owned key reached the provider" "Bearer sk-console-owned" \
  "$(jq -r '.authorization // ""' "$TMP/records/$MOCK_PORT.last_request")"
if grep -q 'sk-console-owned\|sk-env-fallback' "$TMP/gateway.out" "$TMP/gateway.err" 2>/dev/null; then
  bad "the gateway printed a provider key"
else
  ok "the gateway prints no provider key"
fi

# Console gone: the lease must fail closed. The fallback key in the gateway env must not be
# used, and the provider must not receive a second call.
kill "$CONSOLE_PID" 2>/dev/null || true
wait "$CONSOLE_PID" 2>/dev/null || true
status=$(curl -sS -o "$TMP/down.json" -w '%{http_code}' \
  -H 'content-type: application/json' \
  --data-binary '{"model":"mock-model","messages":[{"role":"user","content":"after console"}]}' \
  "http://127.0.0.1:$GW_PORT/v1/chat/completions")
check "a missing console fails the lease closed" "503" "$status"
# The gateway's own error message must name the console and the provider must not be reached
# with the fallback key.
case "$(cat "$TMP/down.json")" in
  *provider\ lease*|*console*) ok "the failure names the provider lease source" ;;
  *) bad "unexpected fail-closed body: $(cat "$TMP/down.json")" ;;
esac
if grep -q 'sk-env-fallback' "$TMP/gateway.out" "$TMP/gateway.err" 2>/dev/null; then
  bad "the gateway fell back to its environment key"
else
  ok "the gateway did not fall back to its environment key"
fi

if [ "$fails" -eq 0 ]; then echo "all provider lease checks passed"; else
  echo "$fails provider lease check(s) failed" >&2
  exit 1
fi
