#!/bin/sh
# Phase 0/1 smoke test for the MoonBit console (MoonBack 0.9.0 adapter).
#
# It drives a real process over loopback: fail-closed startup, port 0 discovery,
# public health, auth-before-404, 404/405 shapes, static files, traversal
# refusal, the 64 KiB bounded body, a message write and SIGTERM draining. It is
# deliberately independent of the Rust oracle; the parity harness under
# console/tests does the oracle comparison.
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BIN=${1:-"$ROOT/build/console/limes-console"}
TOKEN=0123456789abcdef0123456789abcdef
WORK=$(mktemp -d "${TMPDIR:-/tmp}/limes-console-smoke.XXXXXX")
PID=
cleanup() {
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    kill -TERM "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

fails=0
total=0
ok() { total=$((total + 1)); printf 'ok %s\n' "$1"; }
bad() { total=$((total + 1)); fails=$((fails + 1)); printf 'FAIL %s\n' "$1"; }
check() { # description expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected [$2], got [$3])"; fi
}

if [ ! -x "$BIN" ]; then
  echo "console smoke: no executable at $BIN (run: just moon-console)" >&2
  exit 2
fi

mkdir -p "$WORK/home/sessions/smoke" "$WORK/ui"
printf '<!doctype html><title>smoke</title>\n' > "$WORK/ui/index.html"
printf 'console.log("smoke")\n' > "$WORK/ui/app.js"
printf '{"session":"smoke","task":"hello","status":"done","turns":2}\n' > "$WORK/home/sessions/smoke/meta.json"

# 1. Fail closed: no LIMES_CONSOLE_TOKEN -> nonzero exit, message names the variable.
env -u LIMES_CONSOLE_TOKEN LIMES_HOME="$WORK/home" LIMES_CONSOLE_LISTEN=127.0.0.1:0 \
  LIMES_UI_DIST="$WORK/ui" "$BIN" > "$WORK/no-token.out" 2> "$WORK/no-token.err"
status=$?
if [ "$status" -ne 0 ] && grep -q LIMES_CONSOLE_TOKEN "$WORK/no-token.err"; then
  ok "startup without LIMES_CONSOLE_TOKEN fails closed"
else
  bad "startup without LIMES_CONSOLE_TOKEN fails closed (status $status)"
fi

# 2. Start on port 0 and discover the real port from stdout.
LIMES_HOME="$WORK/home" LIMES_CONSOLE_TOKEN="$TOKEN" LIMES_CONSOLE_LISTEN=127.0.0.1:0 \
  LIMES_UI_DIST="$WORK/ui" "$BIN" > "$WORK/server.log" 2> "$WORK/server.err" &
PID=$!
i=0
while [ "$i" -lt 100 ]; do
  grep -q 'listening on http://' "$WORK/server.log" 2>/dev/null && break
  if ! kill -0 "$PID" 2>/dev/null; then break; fi
  sleep 0.05
  i=$((i + 1))
done
ADDR=$(sed -n 's/.*listening on http:\/\///p' "$WORK/server.log" | head -1)
if [ -n "$ADDR" ] && [ "${ADDR##*:}" != "0" ]; then
  ok "port 0 is bound and the chosen address is printed"
else
  bad "port 0 is bound and the chosen address is printed (log: $(cat "$WORK/server.log" 2>/dev/null))"
  cat "$WORK/server.err" >&2 2>/dev/null || true
  exit 1
fi
BASE="http://$ADDR"

req() { # method path token body-file -> prints status, body in $WORK/body
  method=$1; path=$2; token=$3; body=${4:-}
  if [ -n "$token" ]; then
    if [ -n "$body" ]; then
      curl -sS -o "$WORK/body" -w '%{http_code}' -X "$method" \
        -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
        --data-binary "@$body" "$BASE$path"
    else
      curl -sS -o "$WORK/body" -w '%{http_code}' -X "$method" \
        -H "Authorization: Bearer $token" "$BASE$path"
    fi
  else
    if [ -n "$body" ]; then
      curl -sS -o "$WORK/body" -w '%{http_code}' -X "$method" \
        -H 'Content-Type: application/json' --data-binary "@$body" "$BASE$path"
    else
      curl -sS -o "$WORK/body" -w '%{http_code}' -X "$method" "$BASE$path"
    fi
  fi
}

# 3. Health is public and constant.
code=$(req GET /api/health ""); check "GET /api/health without a token is 200" 200 "$code"
check "health body is {\"ok\":true}" '{"ok":true}' "$(cat "$WORK/body")"

# 4. Auth is checked before route lookup and before 404/405.
code=$(req GET /api/definitely-not-a-route ""); check "unknown API path without a token is 401" 401 "$code"
# /api/health is the one public path, so even a wrong method reaches the route
# guard without a token (the oracle does the same: auth passes health by path).
code=$(req POST /api/health ""); check "wrong-method /api/health without a token is 405" 405 "$code"
code=$(req GET /api/definitely-not-a-route "$TOKEN"); check "unknown API path with a token is JSON 404" 404 "$code"
check "API 404 has the JSON error shape" '{"error":"no such endpoint"}' "$(cat "$WORK/body")"
code=$(req POST /api/health "$TOKEN"); check "known path with a wrong method is 405" 405 "$code"

# 5. Read surface: the fixture session is listed and its detail has capabilities.
code=$(req GET /api/sessions "$TOKEN"); check "GET /api/sessions with a token is 200" 200 "$code"
if grep -q '"session":"smoke"' "$WORK/body"; then ok "the fixture session is listed"; else bad "the fixture session is listed"; fi
code=$(req GET /api/sessions/smoke "$TOKEN"); check "GET /api/sessions/smoke is 200" 200 "$code"
if grep -q '"send_message":true' "$WORK/body"; then ok "detail carries capabilities"; else bad "detail carries capabilities"; fi

# 6. Static shell is public; the root is index.html; traversal is refused.
code=$(req GET / ""); check "GET / serves the built UI" 200 "$code"
code=$(req GET /app.js ""); check "GET /app.js serves the asset" 200 "$code"
code=$(curl -sS -o /dev/null -w '%{http_code}' --path-as-is "$BASE/../Cargo.toml")
case "$code" in 400|404) ok "dot-dot traversal is refused ($code)";; *) bad "dot-dot traversal is refused (got $code)";; esac
code=$(curl -sS -o /dev/null -w '%{http_code}' --path-as-is "$BASE/%2e%2e/Cargo.toml")
case "$code" in 400|404) ok "percent-encoded traversal is refused ($code)";; *) bad "percent-encoded traversal is refused (got $code)";; esac

# 7. Bounded body and the message write: small text passes and lands in the inbox;
#    65 KiB of text is refused with 413 before the body is buffered without bound.
printf '{"text":"hello"}' > "$WORK/small.json"
code=$(req POST /api/sessions/smoke/messages "$TOKEN" "$WORK/small.json")
check "POST message under 64 KiB is accepted" 200 "$code"
if grep -qx hello "$WORK/home/sessions/smoke/human/inbox.jsonl" 2>/dev/null; then
  ok "the message landed in human/inbox.jsonl"
else
  bad "the message landed in human/inbox.jsonl"
fi
{ printf '{"text":"'; head -c 65537 /dev/zero | tr '\0' x; printf '"}'; } > "$WORK/big.json"
code=$(req POST /api/sessions/smoke/messages "$TOKEN" "$WORK/big.json")
check "POST message over 64 KiB is 413" 413 "$code"

# 8. SIGTERM drains and exits cleanly.
kill -TERM "$PID"
i=0
while [ "$i" -lt 100 ] && kill -0 "$PID" 2>/dev/null; do sleep 0.05; i=$((i + 1)); done
if kill -0 "$PID" 2>/dev/null; then
  bad "SIGTERM stops the server"
  kill -9 "$PID" 2>/dev/null || true
  wait "$PID" 2>/dev/null || true
else
  wait "$PID"; status=$?
  PID=
  check "SIGTERM exits cleanly" 0 "$status"
  if grep -q 'limes-console: stopped' "$WORK/server.log"; then
    ok "shutdown line is printed after draining"
  else
    bad "shutdown line is printed after draining"
  fi
fi

printf '\n%d/%d console smoke checks passed\n' "$((total - fails))" "$total"
[ "$fails" -eq 0 ]
