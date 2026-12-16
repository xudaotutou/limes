#!/bin/sh
# The credential gateway: the sandbox holds no key, a sidecar does, and the agent talks to
# 127.0.0.1. These are end-to-end checks against a mock provider: what the gateway forwards
# and what it must not change (status codes, bodies), that a failed upstream is an error
# response and not a dead process, plus the agent's own keyless mode, which is what makes
# the whole arrangement possible. The pure decisions (config, auth headers, tags, routes)
# are unit-tested in gateway/src/main.mbt.
#
# Everything runs on loopback against a mock provider: no key, no network, no container.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
GATEWAY=${GATEWAY:-$ROOT/build/gateway/limes-llm-gateway}
AGENT=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
TMP=$(mktemp -d)
# The mock provider records what it received next to where it runs; keep that in TMP.
RECORDS=$TMP
UPSTREAM_PID=""
GATEWAY_PID=""
LLM_PID=""
cleanup() {
  for pid in $UPSTREAM_PID $GATEWAY_PID $LLM_PID; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  done
  remove_tmp "$TMP"
  rm -f "$ROOT"/186*.last_request 2>/dev/null || true
}
trap cleanup EXIT
fails=0
# A per-run port block: a leftover listener from an interrupted run must never be
# mistaken for this run's server.
. "$ROOT/tests/ports.sh"
# A block of thirteen free ports (BASE+1 .. BASE+12), asked of the OS: a fixed or
# PID-derived range eventually grows into another script's ports.
BASE=$(alloc_block 12)

ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }

command -v python3 >/dev/null 2>&1 || { echo "python3 needed for the mock provider; skipping"; exit 0; }
[ -x "$LIMES_BIN" ] || { echo "limes missing: $LIMES_BIN (run just host)" >&2; exit 1; }
[ -x "$GATEWAY" ] || { echo "gateway missing: $GATEWAY (run just gateway)" >&2; exit 1; }
[ -f "$AGENT" ] || { echo "agent component missing: $AGENT (run just kernel)" >&2; exit 1; }

# Wait until a port accepts a connection, so no test races a server's start.
wait_port() { # port
  i=0
  while [ $i -lt 200 ]; do
    if python3 - "$1" <<'PY' 2>/dev/null
import socket, sys
s = socket.socket(); s.settimeout(0.1)
s.connect(("127.0.0.1", int(sys.argv[1]))); s.close()
PY
    then return 0; fi
    i=$((i + 1)); sleep 0.15
  done
  echo "port $1 did not open within 30s" >&2; exit 1
}

start_upstream() { # port
  (cd "$RECORDS" && MOCK_RECORD_DIR="$RECORDS" exec python3 "$ROOT/tests/mock_upstream.py" "$1") &
  UPSTREAM_PID=$!
  wait_port "$1"
}

start_gateway() { # listen-port, upstream-base, extra env...
  listen=$1; upstream=$2; shift 2
  (cd "$RECORDS" && env LIMES_GATEWAY_LISTEN="127.0.0.1:$listen" LIMES_API_BASE="$upstream" \
    LIMES_API_KEY=sk-test-secret "$@" "$GATEWAY" > "$TMP/gw.out" 2> "$TMP/gw.err") &
  GATEWAY_PID=$!
  wait_port "$listen"
}

stop_gateway() {
  [ -n "$GATEWAY_PID" ] && kill "$GATEWAY_PID" 2>/dev/null || true
  GATEWAY_PID=""
}

# request <method> <port> <path> [body]; prints the body, and the status into $TMP/status
request() {
  python3 - "$1" "$2" "$3" "${4:-}" "$TMP/status" <<'PY'
import sys, urllib.request, urllib.error
method, port, path, body, status_file = sys.argv[1:6]
data = body.encode() if body else None
req = urllib.request.Request(
    f"http://127.0.0.1:{port}{path}", data=data,
    headers={"content-type": "application/json"}, method=method)
try:
    with urllib.request.urlopen(req, timeout=10) as r:
        status, payload = r.status, r.read().decode()
except urllib.error.HTTPError as e:
    status, payload = e.code, e.read().decode()
with open(status_file, "w") as f:
    f.write(str(status))
sys.stdout.write(payload)
PY
}

status() { cat "$TMP/status"; }

# The mock provider echoes what it received, so the assertions read its record rather than
# trusting the gateway's own account of itself.
record() { # field
  python3 - "$RECORDS/$UPSTREAM_PORT.last_request" "$1" <<'PY'
import json, sys
try:
    rec = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    rec = {}
value = rec.get(sys.argv[2])
print("" if value is None else value)
PY
}

body='{"model":"m","messages":[{"role":"user","content":"hi"}]}'

# ---- the gateway is a credential, not a policy engine --------------------------------
UPSTREAM_PORT=$(($BASE + 1))
start_upstream $UPSTREAM_PORT
start_gateway $(($BASE + 2)) "http://127.0.0.1:$(($BASE + 1))/v1"

health=$(request GET $(($BASE + 2)) /health)
case $health in
  *'"ok":true'*) ok "the gateway answers /health" ;;
  *) bad "no health answer: $health" ;;
esac

request POST $(($BASE + 2)) /v1/chat/completions "$body" > /dev/null
check "a chat completion is forwarded with 200" "200" "$(status)"
check "the key is added by the gateway" "Bearer sk-test-secret" "$(record authorization)"
check "the body arrives unchanged when no tags are configured" "$body" "$(record body)"
stop_gateway

# ---- an upstream error is the provider's, not the gateway's --------------------------
start_gateway $(($BASE + 5)) "http://127.0.0.1:$(($BASE + 1))/v1"
out=$(request POST $(($BASE + 5)) "/v1/chat/completions?status=429" "$body")
check "a 429 is passed through, not retried here" "429" "$(status)"
case $out in
  *'gateway:'*) bad "the gateway replaced the provider's own error" ;;
  *) ok "the provider's error body is passed through unchanged" ;;
esac
stop_gateway

# ---- models are discovered through the gateway ---------------------------------------
start_gateway $(($BASE + 6)) "http://127.0.0.1:$(($BASE + 1))/v1"
models=$(request GET $(($BASE + 6)) /v1/models)
case $models in
  *mock-model*) ok "GET /v1/models is forwarded" ;;
  *) bad "models were not forwarded: $models" ;;
esac
stop_gateway

# ---- request redaction: the provider never sees the secret, the caller gets it back ----
start_gateway $(($BASE + 2)) "http://127.0.0.1:$(($BASE + 1))/v1" LIMES_GATEWAY_REDACT=1
secret='sk-proj-9Xk2mPq7vL4nR8wT1zB5cY3fH6jD0sA9eU2iO4'
redact_body="{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"my key is $secret\"}]}"
out=$(request POST $(($BASE + 2)) /v1/chat/completions "$redact_body")
sent=$(record body)
case $sent in
  *"$secret"*) bad "the provider received the API key in clear" ;;
  *'{{MOONLEAK_'*) ok "the provider received a placeholder instead of the API key" ;;
  *) bad "the provider saw neither the key nor a placeholder: $sent" ;;
esac
case $out in
  *"$secret"*) ok "the caller got the API key back from the provider's reply" ;;
  *) bad "the restored reply did not carry the API key" ;;
esac
case $out in
  *'{{MOONLEAK_'*) bad "the gateway leaked its placeholder to the caller" ;;
  *) ok "the gateway restored every placeholder before answering" ;;
esac
stop_gateway

# ---- an unreachable provider is a 502 with no credential in it -----------------------
# The failure must be visible in the response *and* leave the process alive: a sidecar that
# dies on the failure path is not restarted by the deployment, and a SIGSEGV (shell status
# 139) is not a diagnostic a client can act on. The report this pins: a gateway with an
# unreachable or incorrect LIMES_API_BASE exited 139 instead of answering. These assertions
# fail if the process exits at all before the kill below.
start_gateway $(($BASE + 7)) "http://127.0.0.1:1/v1" LIMES_AUDIT_FILE=
out=$(request POST $(($BASE + 7)) /v1/chat/completions "$body")
check "an unreachable provider is a 502" "502" "$(status)"
case $out in
  *sk-test-secret*) bad "the 502 body leaked the key" ;;
  *unreachable*) ok "the 502 says the upstream is unreachable, without the key" ;;
  *) bad "unexpected 502 body: $out" ;;
esac
if kill -0 "$GATEWAY_PID" 2>/dev/null; then
  ok "the gateway survives an unreachable upstream"
else
  bad "the gateway exited on the unreachable-upstream path"
fi
health=$(request GET $(($BASE + 7)) /health)
case $health in
  *'"ok":true'*) ok "the gateway still answers /health after the failed call" ;;
  *) bad "the gateway stopped serving after the failed call: $health" ;;
esac
# Stop it ourselves and read how it ended: 143 is SIGTERM, the normal stop; 139 is the
# SIGSEGV the report describes. A crash before the kill shows up here as a non-143 status.
st=0
kill "$GATEWAY_PID" 2>/dev/null || true
wait "$GATEWAY_PID" 2>/dev/null || st=$?
GATEWAY_PID=""
check "the gateway ends on SIGTERM, not SIGSEGV" "143" "$st"
case "$(cat "$TMP/gw.err")" in
  *PanicError*|*'Segmentation fault'*|*'SIGSEGV'*)
    bad "the gateway logged a crash: $(cat "$TMP/gw.err")" ;;
  *) ok "the unreachable path logs no panic or segfault" ;;
esac

# ---- a base the HTTP client cannot even parse fails the same way ---------------------
# An "incorrect" base often means one that is not a URL at all. It must be a per-call 502,
# not a startup crash and not a dead process: the operator sees it on the first call.
start_gateway $(($BASE + 8)) "not-a-url" LIMES_AUDIT_FILE=
out=$(request POST $(($BASE + 8)) /v1/chat/completions "$body")
check "an unparseable LIMES_API_BASE is a 502" "502" "$(status)"
case $out in
  *unreachable*) ok "the 502 names the unusable upstream" ;;
  *) bad "unexpected body for an unparseable base: $out" ;;
esac
if kill -0 "$GATEWAY_PID" 2>/dev/null; then
  ok "an unparseable base does not crash the gateway"
else
  bad "the gateway exited on an unparseable base"
fi
st=0
kill "$GATEWAY_PID" 2>/dev/null || true
wait "$GATEWAY_PID" 2>/dev/null || st=$?
GATEWAY_PID=""
check "a gateway with an unparseable base still ends on SIGTERM" "143" "$st"

# ---- no key at all: the gateway refuses to start, and says nothing secret -------------
rc=0
env -u LIMES_API_KEY -u LIMES_GATEWAY_KEY_FILE LIMES_GATEWAY_LISTEN=127.0.0.1:$(($BASE + 9)) \
  "$GATEWAY" > "$TMP/nokey.out" 2> "$TMP/nokey.err" || rc=$?
check "a gateway with no credential exits non-zero" "2" "$rc"
case "$(cat "$TMP/nokey.err")" in
  *'no credential'*) ok "the refusal names the missing credential" ;;
  *) bad "unexpected refusal: $(cat "$TMP/nokey.err")" ;;
esac

# ---- a one-shot deployment must be able to finish -------------------------------------
# A sidecar that serves forever turns every Job/Pod into one that never completes. The agent
# writes a done file when the session ends; the gateway must leave when it appears.
start_gateway $(($BASE + 12)) "http://127.0.0.1:$(($BASE + 1))/v1" \
  LIMES_GATEWAY_EXIT_FILE="$TMP/session.done"
if kill -0 "$GATEWAY_PID" 2>/dev/null; then
  ok "the gateway keeps serving while the session is running"
else
  bad "the gateway exited with no done file"
fi
: > "$TMP/session.done"
i=0
while [ $i -lt 40 ]; do
  kill -0 "$GATEWAY_PID" 2>/dev/null || break
  i=$((i + 1)); sleep 0.1
done
if kill -0 "$GATEWAY_PID" 2>/dev/null; then
  bad "the gateway did not exit after the session's done file appeared"
else
  ok "the gateway exits when the session's done file appears"
fi
GATEWAY_PID=""

# ---- the agent's keyless mode ---------------------------------------------------------
# A session with neither a key nor a gateway must fail with a message that says what to do.
work=$TMP/keyless && mkdir -p "$work"
cat > "$TMP/replies.jsonl" <<'MOCK'
{"action":"done","summary":"through the gateway"}
MOCK
python3 "$ROOT/tests/mock_llm.py" $(($BASE + 10)) "$TMP/replies.jsonl" "100,10,0" &
LLM_PID=$!
wait_port $(($BASE + 10))

rc=0
(cd "$work" && env -u LIMES_API_KEY -u LIMES_LLM_PROXY LIMES_AGENT_COMPONENT="$AGENT" \
  LIMES_HOME="$work/.limes" "$LIMES_BIN" run --session nokey "no credential" \
  > "$work/out" 2> "$work/err") || rc=$?
check "a run with no credential fails" "1" "$rc"
case "$(cat "$work/err")" in
  *LIMES_LLM_PROXY*) ok "the failure names the gateway as the alternative" ;;
  *) bad "unhelpful failure: $(tail -2 "$work/err")" ;;
esac

# And with the gateway in front of the same provider, the same run goes through.
start_gateway $(($BASE + 11)) "http://127.0.0.1:$(($BASE + 10))/v1"
rc=0
(cd "$work" && env -u LIMES_API_KEY LIMES_LLM_PROXY=1 \
  LIMES_API_BASE="http://127.0.0.1:$(($BASE + 11))/v1" LIMES_MODEL=mock \
  LIMES_AGENT_COMPONENT="$AGENT" LIMES_HOME="$work/.limes" \
  "$LIMES_BIN" run --session via-gateway "use the gateway" > "$work/out2" 2> "$work/err2") || rc=$?
check "a keyless run completes through the gateway" "0" "$rc"
check "the model's answer came back" "through the gateway" "$(cat "$work/out2" 2>/dev/null || echo missing)"

# The transcript of that run is written by a process that never held the key.
case "$(cat "$work/err2" 2>/dev/null)" in
  *sk-test-secret*) bad "the agent printed the key" ;;
  *) ok "the keyless run printed no credential" ;;
esac

# doctor says where the credential lives, without printing it.
doctor=$(cd "$work" && env -u LIMES_API_KEY LIMES_LLM_PROXY=1 \
  LIMES_API_BASE="http://127.0.0.1:$(($BASE + 11))/v1" LIMES_MODEL=mock \
  LIMES_AGENT_COMPONENT="$AGENT" LIMES_HOME="$work/.limes" \
  "$LIMES_BIN" doctor 2>&1 || true)
case $doctor in
  *'credential gateway'*) ok "doctor reports that the key is not in this process" ;;
  *) bad "doctor did not report the gateway" ;;
esac
case $doctor in
  *sk-test-secret*) bad "doctor printed the key" ;;
  *) ok "doctor prints no credential" ;;
esac

stop_gateway
if [ "$fails" -eq 0 ]; then echo "all gateway checks passed"; else echo "$fails gateway check(s) failed"; exit 1; fi
