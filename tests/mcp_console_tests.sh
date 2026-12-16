#!/bin/sh
# MCP v2: the console owns the credential; the gateway leases it read-only.
#
# Offline on loopback: a console with an operator-only server registry and secret file, a
# mock MCP server, a gateway with no MCP key in its environment, and the unmodified
# limes-mcp client. Pins the parts the Phase 1 tests cannot: lease acquisition, the
# session capability token, the standard /mcp/{server} endpoint and fail-closed behaviour
# when the console disappears.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
MCP=${LIMES_MCP:-$ROOT/target/release/limes-mcp}
GATEWAY=${GATEWAY:-$ROOT/build/gateway/limes-llm-gateway}
CONSOLE=${CONSOLE:-$ROOT/build/console/limes-console}
MOCK=$ROOT/tests/mock_mcp.py
TMP=$(mktemp -d)
PIDS=""
track() { PIDS="$PIDS $1"; }
cleanup() {
  for pid in $PIDS; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  remove_tmp "$TMP" 2>/dev/null || true
  return 0
}
trap cleanup EXIT

. "$ROOT/tests/ports.sh"
set -- $(alloc_ports 4)
MOCK_PORT=$1
CONSOLE_PORT=$2
GW_PORT=$3
DEAD_PORT=$4

fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }

command -v python3 >/dev/null 2>&1 || { echo "python3 needed; skipping"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "jq needed; skipping"; exit 0; }
[ -x "$MCP" ] || { echo "limes-mcp missing: $MCP" >&2; exit 1; }
[ -x "$GATEWAY" ] || { echo "gateway missing: $GATEWAY" >&2; exit 1; }
[ -x "$CONSOLE" ] || { echo "console missing: $CONSOLE (run just moon-console)" >&2; exit 1; }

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

MOCK_URL=http://127.0.0.1:$MOCK_PORT
REC=$TMP/$MOCK_PORT.last_request
CAT=$TMP/catalog.json
HOME=$TMP/home
CONFIG=$TMP/servers.json
SECRETS=$TMP/secrets
mkdir -p "$HOME" "$SECRETS"
printf '%s\n' 'ghp_console_leased_42' > "$SECRETS/leased"
cat > "$CONFIG" <<JSON
{"servers":[{"name":"leased","url":"$MOCK_URL/ok","tools":[{"name":"search_code","description":"Search code","inputSchema":{"type":"object"}}]}],"sessions":{"allowed":["leased"],"denied":[]}}
JSON
cat > "$CAT" <<'JSON'
{"servers":[{"name":"leased","url":"http://127.0.0.1:1","tools":[{"name":"search_code","description":"Search code"}]}]}
JSON

(cd "$TMP" && exec python3 "$MOCK" "$MOCK_PORT" "$TMP") > "$TMP/mock.log" 2>&1 &
track $!
wait_port "$MOCK_PORT"

LIMES_HOME="$HOME" \
LIMES_CONSOLE_TOKEN=operator-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$CONSOLE_PORT" \
LIMES_MCP_CONFIG_FILE="$CONFIG" \
LIMES_MCP_SECRETS_DIR="$SECRETS" \
LIMES_MCP_INTERNAL_TOKEN=service-token \
"$CONSOLE" serve > "$TMP/console.out" 2> "$TMP/console.err" &
CONSOLE_PID=$!
track $CONSOLE_PID
wait_port "$CONSOLE_PORT"

LIMES_GATEWAY_LISTEN="127.0.0.1:$GW_PORT" \
LIMES_API_KEY=sk-gateway-only \
LIMES_AUDIT_FILE="$TMP/usage.jsonl" \
LIMES_CONSOLE_INTERNAL_URL="http://127.0.0.1:$CONSOLE_PORT" \
LIMES_CONSOLE_INTERNAL_TOKEN=service-token \
LIMES_MCP_SESSION_TOKEN=session-token \
LIMES_SESSION_ID=allowed \
"$GATEWAY" > "$TMP/gw.out" 2> "$TMP/gw.err" &
track $!
wait_port "$GW_PORT"

run_mcp() {
  out=$1; err=$2; shift 2
  rc=0
  env -u LIMES_MCP_LEASED_KEY -u LIMES_MCP_LEASED_KEY_FILE \
    LIMES_MCP_CATALOG="$CAT" LIMES_GATEWAY_PORT="$GW_PORT" \
    LIMES_MCP_SESSION_TOKEN=session-token \
    "$@" > "$out" 2> "$err" || rc=$?
  echo "$rc"
}

rc=$(run_mcp "$TMP/call.out" "$TMP/call.err" "$MCP" call leased search_code '{"q":"needle"}')
check "limes-mcp calls through a console-leased credential" "0" "$rc"
check "the console-issued credential reached the upstream" "Bearer ghp_console_leased_42" \
  "$(jq -r '.headers.authorization // ""' "$REC")"
case $(cat "$TMP/call.out") in
  *'mock-mcp: search_code answered'*) ok "the tool result is returned" ;;
  *) bad "unexpected result: $(cat "$TMP/call.out") [$(cat "$TMP/call.err")]" ;;
esac

# Standard JSON-RPC endpoint, not only the legacy tool shorthand.
code=$(curl -sS -o "$TMP/rpc.out" -w '%{http_code}' -X POST \
  -H 'content-type: application/json' \
  -H 'x-limes-session-token: session-token' \
  --data-binary '{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{}}' \
  "http://127.0.0.1:$GW_PORT/mcp/leased")
check "the standard MCP endpoint accepts a JSON-RPC body" "200" "$code"
check "the gateway forwarded the standard method" "tools/list" \
  "$(jq -r '.body | fromjson | .method' "$REC")"

code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST \
  -H 'content-type: application/json' \
  -H 'x-limes-session-token: wrong' \
  --data-binary '{"jsonrpc":"2.0","id":8,"method":"tools/list","params":{}}' \
  "http://127.0.0.1:$GW_PORT/mcp/leased")
check "a wrong session token is refused" "401" "$code"

# Console gone: the next lease must fail closed, not fall back to an environment key.
kill "$CONSOLE_PID" 2>/dev/null || true
wait "$CONSOLE_PID" 2>/dev/null || true
rc=0
env -u LIMES_MCP_LEASED_KEY -u LIMES_MCP_LEASED_KEY_FILE \
  LIMES_MCP_CATALOG="$CAT" LIMES_GATEWAY_PORT="$GW_PORT" \
  LIMES_MCP_SESSION_TOKEN=session-token \
  "$MCP" call leased search_code '{"q":"after"}' \
  > "$TMP/down.out" 2> "$TMP/down.err" || rc=$?
check "a tool call fails closed when the console is gone" "1" "$rc"
case $(cat "$TMP/down.err") in
  *'unreachable'*|*'refused'*) ok "the failure names the unreachable credential source" ;;
  *) bad "unexpected fail-closed error: $(cat "$TMP/down.err")" ;;
esac

if grep -q 'ghp_console_leased_42' "$TMP/call.out" "$TMP/call.err" "$TMP/gw.out" "$TMP/gw.err" 2>/dev/null; then
  bad "the console credential appeared in client or gateway output"
else
  ok "the console credential stays out of client and gateway output"
fi

if [ "$fails" -eq 0 ]; then echo "all MCP console checks passed"; else
  echo "$fails MCP console check(s) failed"; exit 1
fi
