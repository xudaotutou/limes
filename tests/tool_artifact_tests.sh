#!/bin/sh
# Tool artifact plane: builder -> manifest -> digest -> toolhost -> MCP.
# No network, no provider/MCP keys, no container.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TOOLHOST=${TOOLHOST:-$ROOT/target/debug/limes-toolhost}
FORGE=${FORGE:-$ROOT/target/debug/limes-forge}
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
out=$("$TOOLHOST" run "$TMP/tool-hello/dist/tool.manifest.json" <<'JSON'
{"arguments":{}}
JSON
)
check "forge builds a tool artifact" "hello from toolhost" "$out"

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

if [ "$fails" -eq 0 ]; then
  echo "all tool artifact checks passed"
else
  echo "$fails tool artifact check(s) failed" >&2
  exit 1
fi
