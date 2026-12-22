#!/bin/sh
# Tool artifact plane: builder -> manifest -> digest -> toolhost -> MCP.
# No network, no provider/MCP keys, no container.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/console_registry_helper.sh"
TOOLHOST=${TOOLHOST:-$ROOT/target/debug/limes-toolhost}
FORGE=${FORGE:-$ROOT/build/forge/limes-forge}
GATEWAY=${GATEWAY:-$ROOT/build/gateway/limes-llm-gateway}
MCP=${MCP:-$ROOT/target/release/limes-mcp}
CONSOLE=${CONSOLE:-$ROOT/_build/native/debug/build/limes/console/src/src.exe}
MOON=${LIMES_MOON:-$(command -v moon 2>/dev/null || true)}
MOONRUN=${LIMES_MOONRUN:-$(command -v moonrun 2>/dev/null || true)}
[ -x "$TOOLHOST" ] || { echo "toolhost missing: $TOOLHOST" >&2; exit 1; }
[ -x "$FORGE" ] || { echo "forge missing: $FORGE" >&2; exit 1; }
[ -n "$MOON" ] || { echo "moontoolchain missing; skipping" >&2; exit 0; }
[ -n "$MOONRUN" ] || { echo "moonrun missing; skipping" >&2; exit 0; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }

export LIMES_MOON="$MOON"
export LIMES_MOONRUN="$MOONRUN"
export LIMES_TOOLHOST="$TOOLHOST"

copy_tool() {
  name=$1
  cp -R "$ROOT/tests/fixtures/$name" "$TMP/$name"
  "$FORGE" build "$TMP/$name" >/dev/null 2>&1
}

# 1. Build and run a hand-authored artifact through the same contract.
copy_tool tool-hello
copy_tool tool-world
out=$("$TOOLHOST" run "$TMP/tool-hello/dist/tool.manifest.json" <<'JSON'
{"arguments":{}}
JSON
)
check "forge builds a tool artifact" "hello from toolhost" "$out"

# 2a. Idempotency: the same key replays the stored result; a started/unknown
# record is never silently retried.
STATE="$TMP/idempotency.json"
idem=$(printf '%s\n%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hello_tool","arguments":{},"idempotency_key":"key-one"}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hello_tool","arguments":{},"idempotency_key":"key-one"}}' \
  | LIMES_TOOLHOST_STATE="$STATE" "$TOOLHOST" mcp "$TMP/tool-hello/dist/tool.manifest.json")
case "$idem" in
  *'"hello from toolhost"'*'"hello from toolhost"'*) ok "idempotency key replays the stored result" ;;
  *) bad "idempotency key did not replay both calls" ;;
esac
case "$(cat "$STATE")" in
  *'"status": "succeeded"'*|*'"status":"succeeded"'*) ok "idempotency result is persisted" ;;
  *) bad "idempotency state was not persisted" ;;
esac
printf '%s\n' '{"key-two":{"status":"started"}}' > "$STATE"
unknown=$(printf '%s\n'   '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hello_tool","arguments":{},"idempotency_key":"key-two"}}' \
  | LIMES_TOOLHOST_STATE="$STATE" "$TOOLHOST" mcp "$TMP/tool-hello/dist/tool.manifest.json")
case "$unknown" in
  *"unknown outcome"*|*"already started"*) ok "unknown idempotency outcome is not auto-retried" ;;
  *) bad "unknown idempotency outcome was retried: $unknown" ;;
esac

# 2. Toolhost MCP facade: list and call the same artifact.
mcp=$(printf '%s\n%s\n%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hello_tool","arguments":{}}}' \
  | "$TOOLHOST" mcp "$TMP/tool-hello/dist/tool.manifest.json")
case "$mcp" in
  *'"hello_tool"'*'"hello from toolhost"'*) ok "toolhost exposes tools/list and tools/call" ;;
  *) bad "toolhost MCP response missing tool or output" ;;
esac

# 2a. One toolhost process can serve several verified artifacts.
multi=$(printf '%s\n%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"world_tool","arguments":{}}}' \
  | "$TOOLHOST" mcp "$TMP/tool-hello/dist/tool.manifest.json" "$TMP/tool-world/dist/tool.manifest.json")
case "$multi" in
  *'"hello_tool"'*'"world_tool"'*'"world from toolhost"'*) ok "one toolhost serves multiple artifacts" ;;
  *) bad "multi-artifact toolhost response incomplete" ;;
esac
if "$TOOLHOST" mcp "$TMP/tool-hello/dist/tool.manifest.json" "$TMP/tool-hello/dist/tool.manifest.json" </dev/null >/dev/null 2>"$TMP/duplicate.err"
then
  bad "duplicate artifact names were accepted"
else
  case "$(cat "$TMP/duplicate.err")" in
    *duplicate*) ok "duplicate artifact names are refused" ;;
    *) bad "duplicate refusal did not name the duplicate" ;;
  esac
fi

# 2b. HTTP MCP facade, the shape the gateway can proxy.
if command -v python3 >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
  PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  "$TOOLHOST" serve "$TMP/tool-hello/dist/tool.manifest.json" --listen "127.0.0.1:$PORT" >"$TMP/http.out" 2>"$TMP/http.err" &
  HTTP_PID=$!
  trap 'kill ${HTTP_PID:-0} 2>/dev/null || true; rm -rf "$TMP"' EXIT
  i=0
  while [ $i -lt 50 ]; do
    if curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then break; fi
    i=$((i + 1)); sleep 0.1
  done
  http=$(curl -fsS -X POST -H 'content-type: application/json' \
    --data '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hello_tool","arguments":{}}}' \
    "http://127.0.0.1:$PORT/mcp")
  case "$http" in
    *'"hello from toolhost"'*) ok "toolhost serves MCP over HTTP" ;;
    *) bad "HTTP MCP response missing tool output" ;;
  esac
  kill "$HTTP_PID" 2>/dev/null || true
  wait "$HTTP_PID" 2>/dev/null || true
  trap 'rm -rf "$TMP"' EXIT
else
  echo "skip HTTP MCP check: python3/curl unavailable" >&2
fi

# 3. A tampered Wasm must fail closed on the manifest digest.
cp -R "$TMP/tool-hello/dist" "$TMP/tampered"
printf x >> "$TMP/tampered/tool.wasm"
if "$TOOLHOST" run "$TMP/tampered/tool.manifest.json" <<'JSON' >/dev/null 2>"$TMP/tamper.err"
{"arguments":{}}
JSON
then
  bad "tampered Wasm was accepted"
else
  case "$(cat "$TMP/tamper.err")" in
    *digest\ mismatch*) ok "tampered Wasm is refused by digest" ;;
    *) bad "tamper failure did not name the digest: $(cat "$TMP/tamper.err")" ;;
  esac
fi

# 4. Default fs policy denies a tool's file read.
copy_tool tool-fs
fs_out=$("$TOOLHOST" run "$TMP/tool-fs/dist/tool.manifest.json" <<'JSON' 2>"$TMP/fs.err"
{"arguments":{}}
JSON
)
check "default fs policy denies read" "denied" "$fs_out"
case "$(cat "$TMP/fs.err")" in
  *"blocked file read"*) ok "moonrun reports the fs denial" ;;
  *) bad "fs denial was not visible to the caller" ;;
esac

copy_tool tool-slow
copy_tool tool-chatty
copy_tool tool-env

# 5. A deadline kills a tool that never returns.
if "$TOOLHOST" run "$TMP/tool-slow/dist/tool.manifest.json" --timeout-ms 100 <<'JSON' >/dev/null 2>"$TMP/timeout.err"
{"arguments":{}}
JSON
then
  bad "runaway tool was accepted"
else
  case "$(cat "$TMP/timeout.err")" in
    *timed\ out*) ok "timeout kills a runaway tool" ;;
    *) bad "timeout failure was not reported: $(cat "$TMP/timeout.err")" ;;
  esac
fi

# 6. Output cap fails closed instead of flooding the host.
if "$TOOLHOST" run "$TMP/tool-chatty/dist/tool.manifest.json" <<'JSON' >/dev/null 2>"$TMP/chatty.err"
{"arguments":{}}
JSON
then
  bad "oversized tool output was accepted"
else
  case "$(cat "$TMP/chatty.err")" in
    *exceeded*) ok "output cap fails closed" ;;
    *) bad "output cap failure was not reported: $(cat "$TMP/chatty.err")" ;;
  esac
fi

# 7. The child environment is cleared: a caller key must not appear in the guest.
key='sk-test-must-not-leak'
env_out=$(LIMES_API_KEY="$key" "$TOOLHOST" run "$TMP/tool-env/dist/tool.manifest.json" <<'JSON'
{"arguments":{}}
JSON
)
check "toolhost does not leak caller env" "absent" "$env_out"
case "$env_out" in
  *"$key"*) bad "a provider key leaked into the tool" ;;
  *) ok "provider key never reaches the tool" ;;
esac

# 8. A failed source build must not leave the previous dist publishable.
cp -R "$ROOT/tests/fixtures/tool-hello" "$TMP/broken"
"$FORGE" build "$TMP/broken" >/dev/null 2>&1 || true
printf '\nfn broken( {\n' >> "$TMP/broken/src/main.mbtx"
if "$FORGE" build "$TMP/broken" >/dev/null 2>&1; then
  bad "broken source built successfully"
else
  if [ -e "$TMP/broken/dist/tool.manifest.json" ]; then
    bad "failed build left a publishable artifact"
  else
    ok "failed build removes the publishable artifact"
  fi
fi

# 9. Full bridge: limes-mcp -> gateway -> toolhost HTTP MCP. The gateway is
# configured with the same environment fallback a console-less deployment uses;
# the console path uses the existing MCP registry/session allowlist.
if [ -x "$GATEWAY" ] && [ -x "$MCP" ] && command -v python3 >/dev/null 2>&1; then
  BRIDGE_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  BRIDGE_GW=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  LIMES_TOOLHOST_STATE="$TMP/bridge-state.json" "$TOOLHOST" serve "$TMP/tool-hello/dist/tool.manifest.json" --listen "127.0.0.1:$BRIDGE_PORT" >"$TMP/bridge-th.out" 2>"$TMP/bridge-th.err" &
  BRIDGE_TH_PID=$!
  LIMES_API_KEY=dummy \
  LIMES_GATEWAY_LISTEN="127.0.0.1:$BRIDGE_GW" \
  LIMES_MCP_SESSION_TOKEN=bridge-token \
  LIMES_MCP_LIMES_TOOLS_URL="http://127.0.0.1:$BRIDGE_PORT/mcp" \
  LIMES_AUDIT_FILE="$TMP/bridge-audit.jsonl" \
  "$GATEWAY" >"$TMP/bridge-gw.out" 2>"$TMP/bridge-gw.err" &
  BRIDGE_GW_PID=$!
  trap 'kill ${BRIDGE_TH_PID:-0} ${BRIDGE_GW_PID:-0} ${HTTP_PID:-0} 2>/dev/null || true; rm -rf "$TMP"' EXIT
  i=0
  while [ $i -lt 50 ]; do
    if curl -fsS "http://127.0.0.1:$BRIDGE_GW/" >/dev/null 2>&1; then break; fi
    i=$((i + 1)); sleep 0.1
  done
  cat > "$TMP/bridge-catalog.json" <<JSON
{"servers":[{"name":"limes_tools","url":"http://127.0.0.1:$BRIDGE_GW/mcp/limes_tools","tools":[{"name":"hello_tool","description":"hello","inputSchema":{"type":"object","properties":{}}}]}]}
JSON
  bridge=$(LIMES_MCP_CATALOG="$TMP/bridge-catalog.json" \
    LIMES_GATEWAY_PORT="$BRIDGE_GW" \
    LIMES_MCP_SESSION_TOKEN=bridge-token \
    "$MCP" call limes_tools hello_tool '{}' 2>"$TMP/bridge.err")
  case "$bridge" in
    *'"hello from toolhost"'*) ok "limes-mcp -> gateway -> toolhost bridge works" ;;
    *) bad "MCP bridge failed: $(cat "$TMP/bridge.err")" ;;
  esac
  idem=$(LIMES_MCP_CATALOG="$TMP/bridge-catalog.json" \
    LIMES_GATEWAY_PORT="$BRIDGE_GW" \
    LIMES_MCP_SESSION_TOKEN=bridge-token \
    "$MCP" call limes_tools hello_tool '{}' --idempotency-key bridge-key 2>"$TMP/idem-bridge.err")
  idem2=$(LIMES_MCP_CATALOG="$TMP/bridge-catalog.json" \
    LIMES_GATEWAY_PORT="$BRIDGE_GW" \
    LIMES_MCP_SESSION_TOKEN=bridge-token \
    "$MCP" call limes_tools hello_tool '{}' --idempotency-key bridge-key 2>>"$TMP/idem-bridge.err")
  case "$idem$idem2" in
    *'"hello from toolhost"'*'"hello from toolhost"'*) ok "idempotency key crosses the MCP bridge" ;;
    *) bad "idempotency key bridge failed: $(cat "$TMP/idem-bridge.err")" ;;
  esac
  case "$(cat "$TMP/bridge-state.json" 2>/dev/null)" in
    *'bridge-key'*) ok "bridge idempotency state is persisted" ;;
    *) bad "bridge idempotency state missing" ;;
  esac
  bad_token=$(LIMES_MCP_CATALOG="$TMP/bridge-catalog.json" \
    LIMES_GATEWAY_PORT="$BRIDGE_GW" \
    LIMES_MCP_SESSION_TOKEN=wrong-token \
    "$MCP" call limes_tools hello_tool '{}' 2>&1 || true)
  case "$bad_token" in
    *401*|*unauthorized*|*session*) ok "bridge rejects an unauthorized session token" ;;
    *) bad "bridge did not reject a wrong session token: $bad_token" ;;
  esac
  printf '{"servers":[]}' > "$TMP/empty-catalog.json"
  unlisted=$(LIMES_MCP_CATALOG="$TMP/empty-catalog.json" \
    LIMES_GATEWAY_PORT="$BRIDGE_GW" \
    LIMES_MCP_SESSION_TOKEN=bridge-token \
    "$MCP" call limes_tools hello_tool '{}' 2>&1 || true)
  case "$unlisted" in
    *"no MCP server"*|*"not in the catalog"*) ok "an unlisted server is refused locally" ;;
    *) bad "unlisted server was not refused: $unlisted" ;;
  esac
  kill "$BRIDGE_TH_PID" "$BRIDGE_GW_PID" 2>/dev/null || true
  wait "$BRIDGE_TH_PID" "$BRIDGE_GW_PID" 2>/dev/null || true
  trap 'rm -rf "$TMP"' EXIT
else
  echo "skip MCP bridge check: gateway or limes-mcp unavailable" >&2
fi

# 10. Console lease path: limes-mcp -> gateway -> console lease -> toolhost.
# The console owns the MCP server and its secret in console.db / the console secret store
# (ADR 0035); the person creates both through the API, so no operator registry file exists.
# This is the control-plane path, not the gateway's environment fallback.
if [ -x "$CONSOLE" ] && [ -x "$GATEWAY" ] && [ -x "$MCP" ]; then
  C_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  C_GW=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  C_TH=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  mkdir -p "$TMP/console-home"
  "$TOOLHOST" serve "$TMP/tool-hello/dist/tool.manifest.json" --listen "127.0.0.1:$C_TH" >"$TMP/console-th.out" 2>"$TMP/console-th.err" &
  CONSOLE_TH_PID=$!
  LIMES_HOME="$TMP/console-home" \
  LIMES_CONSOLE_TOKEN=person-token \
  LIMES_CONSOLE_LISTEN="127.0.0.1:$C_PORT" \
  LIMES_LAUNCHER=none \
  LIMES_MCP_INTERNAL_TOKEN=service-token \
  LIMES_LAUNCHER_MCP_INTERNAL_URL="http://127.0.0.1:$C_PORT" \
    "$CONSOLE" serve >"$TMP/console.out" 2>"$TMP/console.err" &
  CONSOLE_PID=$!
  LIMES_API_KEY=dummy \
  LIMES_GATEWAY_LISTEN="127.0.0.1:$C_GW" \
  LIMES_MCP_SESSION_TOKEN=bridge-token \
  LIMES_CONSOLE_INTERNAL_URL="http://127.0.0.1:$C_PORT" \
  LIMES_CONSOLE_INTERNAL_TOKEN=service-token \
  LIMES_SESSION_ID=session-a \
  LIMES_AUDIT_FILE="$TMP/console-audit.jsonl" \
    "$GATEWAY" >"$TMP/console-gw.out" 2>"$TMP/console-gw.err" &
  CONSOLE_GW_PID=$!
  trap 'kill ${CONSOLE_TH_PID:-0} ${CONSOLE_PID:-0} ${CONSOLE_GW_PID:-0} ${BRIDGE_TH_PID:-0} ${BRIDGE_GW_PID:-0} ${HTTP_PID:-0} 2>/dev/null || true; rm -rf "$TMP"' EXIT
  CONSOLE_API="http://127.0.0.1:$C_PORT"
  console_wait_http "$CONSOLE_API/api/health" || true
  i=0
  while [ $i -lt 50 ]; do
    if curl -fsS "http://127.0.0.1:$C_GW/" >/dev/null 2>&1; then break; fi
    i=$((i + 1)); sleep 0.1
  done
  # The credential lives in the console secret store, created through the write-only API;
  # the MCP server references it by id. The artifact metadata comes from the built manifest
  # so the API is checked against the same digest the toolhost verifies (ADR 0017 §4).
  CONSOLE_SECRET_ID=$(console_secret_id "$CONSOLE_API" person-token mcp limes_tools_token sentinel-mcp-credential "$TMP/console-secret.json") || CONSOLE_SECRET_ID=""
  check "POST /api/secrets creates the MCP credential" "201" \
    "$([ -n "$CONSOLE_SECRET_ID" ] && echo 201 || echo 000)"
  python3 - "$TMP/tool-hello/dist/tool.manifest.json" "$C_TH" "$CONSOLE_SECRET_ID" > "$TMP/console-mcp.json" <<'PY'
import json
import sys

manifest_path, toolhost_port, secret_id = sys.argv[1], sys.argv[2], sys.argv[3]
with open(manifest_path, encoding="utf-8") as handle:
    manifest = json.load(handle)
artifact = {
    "name": manifest["name"],
    "version": manifest["version"],
    "description": manifest["description"],
    "runtime": manifest["runtime"],
    "inputSchema": manifest.get("inputSchema", {}),
    "permissions": manifest.get("permissions", {}),
    "sourceSha256": manifest["sourceSha256"],
    "wasmSha256": manifest["wasmSha256"],
    "visibility": "shared",
}
server = {
    "name": "limes_tools",
    "url": "http://127.0.0.1:%s/mcp" % toolhost_port,
    "auth_header": "authorization",
    "tools": [
        {
            "name": manifest["name"],
            "description": manifest["description"],
            "inputSchema": manifest.get("inputSchema", {}),
        }
    ],
    "artifact": artifact,
    "sessions": ["session-a"],
    "credential_ref": secret_id,
}
json.dump(server, sys.stdout, indent=2)
sys.stdout.write("\n")
PY
  check "POST /api/mcp-servers stores the artifact server and allowlist" "201" \
    "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token "$(cat "$TMP/console-mcp.json")" "$TMP/console-mcp-out.json")"
  check "POST /internal/mcp/policy generates the session-a catalog" "200" \
    "$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Authorization: Bearer service-token' \
       -H 'content-type: application/json' --data '{"session_id":"session-a"}' \
       "$CONSOLE_API/internal/mcp/policy" || true)"
  CAT="$TMP/console-home/mcp/catalogs/session-a.json"
  if [ -f "$CAT" ] && grep -qE '"name"[[:space:]]*:[[:space:]]*"limes_tools"' "$CAT" 2>/dev/null; then
    ok "the console wrote the session catalog with the DB MCP server"
  else
    bad "the console did not write a catalog for limes_tools: $CAT"
  fi
  leased=$(LIMES_MCP_CATALOG="$CAT" \
    LIMES_GATEWAY_PORT="$C_GW" \
    LIMES_MCP_SESSION_TOKEN=bridge-token \
    "$MCP" call limes_tools hello_tool '{}' 2>"$TMP/console-call.err")
  case "$leased" in
    *'"hello from toolhost"'*) ok "console MCP lease -> gateway -> toolhost works" ;;
    *) bad "console lease bridge failed: $(cat "$TMP/console-call.err")" ;;
  esac
  # 10a. Tool artifact metadata API: GET /api/tools is the registry's artifact view
  # (ADR 0017 §4), read-only and secret-free.
  TOOLS_BODY="$TMP/tools.json"
  TOOLS_CODE=$(curl -sS -o "$TOOLS_BODY" -D "$TMP/tools.headers" -w '%{http_code}' \
    -H 'Authorization: Bearer person-token' "$CONSOLE_API/api/tools" || true)
  check "GET /api/tools returns 200 with the person token" "200" "$TOOLS_CODE"
  tools_name=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d.get("tools") or [{}]; print(t[0].get("name",""))' "$TOOLS_BODY" 2>/dev/null || true)
  check "GET /api/tools lists hello_tool" "hello_tool" "$tools_name"
  manifest_wasm=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["wasmSha256"])' "$TMP/tool-hello/dist/tool.manifest.json")
  tools_wasm=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d.get("tools") or [{}]; print(t[0].get("wasmSha256",""))' "$TOOLS_BODY" 2>/dev/null || true)
  check "GET /api/tools carries the manifest wasmSha256" "$manifest_wasm" "$tools_wasm"
  tools_server=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d.get("tools") or [{}]; print(t[0].get("server",""))' "$TOOLS_BODY" 2>/dev/null || true)
  check "GET /api/tools names the owning registry server" "limes_tools" "$tools_server"
  tools_sessions=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d.get("tools") or [{}]; print(json.dumps(t[0].get("allowedSessions")))' "$TOOLS_BODY" 2>/dev/null || true)
  check "GET /api/tools reports the session allowlist" '["session-a"]' "$tools_sessions"
  case "$(cat "$TOOLS_BODY")" in
    *auth_header*|*credential*|*secrets_dir*|*"$TMP/console-home/secrets"*|*limes_tools_token*|*sentinel-mcp-credential*|*"$CONSOLE_SECRET_ID"*)
      bad "GET /api/tools leaked registry credentials or a secret path" ;;
    *) ok "GET /api/tools omits auth_header, credential and secret paths" ;;
  esac
  case "$(cat "$TOOLS_BODY")" in
    *'"url"'*|*"127.0.0.1:$C_TH"*|*"http://127.0.0.1"*)
      bad "GET /api/tools leaked the MCP server URL" ;;
    *) ok "GET /api/tools omits the MCP server URL and toolhost address" ;;
  esac
  tools_unauth=$(curl -sS -o /dev/null -w '%{http_code}' "$CONSOLE_API/api/tools" || true)
  check "GET /api/tools without a token is 401" "401" "$tools_unauth"
  tools_missing=$(curl -sS -o /dev/null -w '%{http_code}' \
    -H 'Authorization: Bearer person-token' "$CONSOLE_API/api/tools/nope" || true)
  check "GET /api/tools/nope is 404" "404" "$tools_missing"
  tools_post=$(curl -sS -o /dev/null -D "$TMP/tools-post.headers" -w '%{http_code}' \
    -X POST -H 'Authorization: Bearer person-token' \
    -H 'content-type: application/json' --data '{}' "$CONSOLE_API/api/tools" || true)
  check "POST /api/tools is 405" "405" "$tools_post"
  tools_allow=$(tr -d '\r' < "$TMP/tools-post.headers" | awk -F': ' 'tolower($1) == "allow" { print $2; exit }')
  check "POST /api/tools advertises Allow: GET,HEAD" "GET,HEAD" "$tools_allow"
  kill "$CONSOLE_TH_PID" "$CONSOLE_PID" "$CONSOLE_GW_PID" 2>/dev/null || true
  wait "$CONSOLE_TH_PID" "$CONSOLE_PID" "$CONSOLE_GW_PID" 2>/dev/null || true
  trap 'rm -rf "$TMP"' EXIT
else
  echo "skip console lease check: console/gateway/limes-mcp unavailable" >&2
fi

if [ "$fails" -eq 0 ]; then
  echo "all tool artifact checks passed"
else
  echo "$fails tool artifact check(s) failed" >&2
  exit 1
fi
