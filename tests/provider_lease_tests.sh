#!/bin/sh
# The console is the LLM provider source of truth (ADR 0035): it starts without a
# provider.key and manages providers and their secrets in console.db / the console secret
# store. A session gateway starts without a key, leases one provider from the console,
# injects only that lease, and fails closed before any provider exists or when the console
# is gone. No real model, key or network is involved.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/ports.sh"
. "$ROOT/tests/console_registry_helper.sh"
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

mkdir -p "$TMP/home" "$TMP/records"

MOCK_RECORD_DIR="$TMP/records" python3 "$MOCK" "$MOCK_PORT" > "$TMP/mock.log" 2>&1 &
track $!
wait_port "$MOCK_PORT"

# The console starts without provider.key and without any operator registry file/env.
# Old operator paths are deleted: pointing them at nonexistent files must not matter.
LIMES_HOME="$TMP/home" \
LIMES_CONSOLE_TOKEN=person-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$CONSOLE_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_INTERNAL_TOKEN=service-token \
LIMES_PROVIDER_CONFIG_FILE="$TMP/deleted-providers.json" \
LIMES_PROVIDER_SECRETS_DIR="$TMP/deleted-provider-secrets" \
  "$CONSOLE" serve > "$TMP/console.out" 2> "$TMP/console.err" &
CONSOLE_PID=$!
track $CONSOLE_PID
CONSOLE_API="http://127.0.0.1:$CONSOLE_PORT"
if console_wait_http "$CONSOLE_API/api/health"; then
  ok "the console starts without provider.key or an operator registry file"
else
  bad "the console did not start without provider.key: $(tail -n 5 "$TMP/console.err" 2>/dev/null)"
  exit 1
fi

# The gateway deliberately also has a fallback key in its environment. It must not use it.
LIMES_GATEWAY_LISTEN="127.0.0.1:$GW_PORT" \
LIMES_PROVIDER_LEASE=1 \
LIMES_CONSOLE_INTERNAL_URL="$CONSOLE_API" \
LIMES_CONSOLE_INTERNAL_TOKEN=service-token \
LIMES_SESSION_ID=session-one \
LIMES_API_KEY=sk-env-fallback \
LIMES_AUDIT_FILE="$TMP/usage.jsonl" \
  "$GATEWAY" > "$TMP/gateway.out" 2> "$TMP/gateway.err" &
GW_PID=$!
track $GW_PID
wait_port "$GW_PORT"

# No provider exists yet: the lease fails closed, clearly, and the fallback key is unused.
status=$(curl -sS -o "$TMP/no-provider.json" -w '%{http_code}' \
  -H 'content-type: application/json' \
  --data-binary '{"model":"mock-model","messages":[{"role":"user","content":"before provider"}]}' \
  "http://127.0.0.1:$GW_PORT/v1/chat/completions")
check "a keyless gateway fails closed before any provider is configured" "503" "$status"
case "$(cat "$TMP/no-provider.json")" in
  *provider*|*lease*|*console*) ok "the no-provider failure names the provider lease source" ;;
  *) bad "unexpected no-provider fail-closed body: $(cat "$TMP/no-provider.json")" ;;
esac

# A person creates a secret through the write-only API, then a provider referencing it.
# The value is stored by the console in its secret store, never in the DB or API response.
SECRET_STATUS=$(console_http "$CONSOLE_API" POST /api/secrets person-token \
  '{"kind":"provider","label":"leased","value":"sk-console-owned"}' "$TMP/secret.json")
check "POST /api/secrets creates a write-only secret" "201" "$SECRET_STATUS"
SECRET_ID=$(json_field "$TMP/secret.json" secret.id)
case "$SECRET_ID" in
  sec_????????????????????????) ok "the secret id has the sec_<24hex> shape" ;;
  *) bad "unexpected secret id: $SECRET_ID" ;;
esac
if grep -qF 'sk-console-owned' "$TMP/secret.json" 2>/dev/null; then
  bad "the secret API response echoed the secret value"
else
  ok "the secret API response carries metadata only"
fi
check "the secret value is stored in the console secret store, 0600" "600" \
  "$(stat -c %a "$TMP/home/secrets/$SECRET_ID" 2>/dev/null || echo missing)"

PROVIDER_STATUS=$(console_http "$CONSOLE_API" POST /api/providers person-token \
  "$(python3 - "$MOCK_PORT" "$SECRET_ID" <<'PY'
import json
import sys
print(json.dumps({
    "name": "leased",
    "base_url": "http://127.0.0.1:%s/v1" % sys.argv[1],
    "style": "openai",
    "credential_ref": sys.argv[2],
    "make_default": True,
}, separators=(",", ":")))
PY
)" "$TMP/provider.json")
check "POST /api/providers referencing an existing secret answers 201" "201" "$PROVIDER_STATUS"
check "the provider is the default and reports only a credential flag" "leased|true|true" \
  "$(json_field "$TMP/provider.json" provider.name)|$(json_field "$TMP/provider.json" provider.is_default)|$(json_field "$TMP/provider.json" provider.has_credential)"
if grep -qF 'sk-console-owned' "$TMP/provider.json" 2>/dev/null; then
  bad "the provider API response leaked the credential"
else
  ok "the provider API response never carries the credential"
fi
check "GET /api/providers hides the credential value" "yes" \
  "$(console_http "$CONSOLE_API" GET /api/providers person-token - "$TMP/providers.json" >/dev/null; \
     if grep -qF 'sk-console-owned' "$TMP/providers.json" 2>/dev/null; then echo no; else echo yes; fi)"
check "DELETE /api/secrets/{id} is refused while a provider references it" "409" \
  "$(console_http "$CONSOLE_API" DELETE "/api/secrets/$SECRET_ID" person-token - "$TMP/secret-delete.json")"
check "the referenced secret still exists after the refused delete" "1" \
  "$(console_http "$CONSOLE_API" GET /api/secrets person-token - "$TMP/secrets.json" >/dev/null; \
     python3 - "$TMP/secrets.json" "$SECRET_ID" <<'PY'
import json
import sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("secrets", [])
except Exception:
    rows = []
print(sum(1 for row in rows if row.get("id") == sys.argv[2]))
PY
)"

# Now the lease succeeds and the console-owned key reaches the provider.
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
