#!/bin/sh
# MCP v2 + person-managed registries (ADR 0035).
#
# Offline on loopback: a console that owns its registries in console.db and its secrets in
# the console secret store (no operator registry/secret files), a mock MCP server, a gateway
# with no MCP key in its environment, and the unmodified limes-mcp client. Pins:
#   * MCP server/secret creation through the authenticated person API (write-only secret,
#     reference by id, session allowlist, catalog generation);
#   * lease acquisition, the session capability token, the standard /mcp/{server} endpoint
#     and fail-closed behaviour when the console disappears;
#   * person API CRUD for providers, MCP servers, secrets, skills (Git import) and the
#     toolhost view, including validation, reserved names and the new audit actions.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
. "$ROOT/tests/ports.sh"
. "$ROOT/tests/console_registry_helper.sh"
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
HOME=$TMP/home
mkdir -p "$HOME"

(cd "$TMP" && exec python3 "$MOCK" "$MOCK_PORT" "$TMP") > "$TMP/mock.log" 2>&1 &
track $!
wait_port "$MOCK_PORT"

# The console starts with no operator registry or secret env; the person creates the MCP
# server and its credential through the API. LIMES_TOOLHOST_URL only switches the toolhost
# API to external mode (no Docker here); it is not an MCP registry path.
TOOLHOST_OVERRIDE="http://127.0.0.1:19999"
LIMES_HOME="$HOME" \
LIMES_CONSOLE_TOKEN=person-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$CONSOLE_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_INTERNAL_TOKEN=service-token \
LIMES_LAUNCHER_MCP_INTERNAL_URL="http://127.0.0.1:$CONSOLE_PORT" \
LIMES_TOOLHOST_URL="$TOOLHOST_OVERRIDE" \
  "$CONSOLE" serve > "$TMP/console.out" 2> "$TMP/console.err" &
CONSOLE_PID=$!
track $CONSOLE_PID
CONSOLE_API="http://127.0.0.1:$CONSOLE_PORT"
if console_wait_http "$CONSOLE_API/api/health"; then
  ok "the console starts without operator registry/secret files"
else
  bad "the console did not start: $(tail -n 8 "$TMP/console.err" 2>/dev/null)"
  exit 1
fi

# --- person registries: secrets + MCP server + allowlist + catalog -----------------------
SECRET_ID=$(console_secret_id "$CONSOLE_API" person-token mcp leased ghp_console_leased_42 "$TMP/mcp-secret.json") || SECRET_ID=""
case "$SECRET_ID" in
  sec_????????????????????????) ok "POST /api/secrets creates the MCP credential and returns its id" ;;
  *) bad "POST /api/secrets failed: $(cat "$TMP/mcp-secret.json" 2>/dev/null)" ;;
esac
check "GET /api/secrets returns metadata only (no value)" "yes" \
  "$(console_http "$CONSOLE_API" GET /api/secrets person-token - "$TMP/secrets.json" >/dev/null; \
     if grep -qF 'ghp_console_leased_42' "$TMP/secrets.json" 2>/dev/null; then echo no; else echo yes; fi)"
check "the MCP secret fingerprint is the sha256 of the value" "$(python3 -c 'import hashlib; print(hashlib.sha256(b"ghp_console_leased_42").hexdigest())')" \
  "$(python3 - "$TMP/secrets.json" "$SECRET_ID" <<'PY'
import json
import sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("secrets", [])
except Exception:
    rows = []
print(next((row.get("fingerprint", "") for row in rows if row.get("id") == sys.argv[2]), ""))
PY
)"

TOOLS_JSON='[{"name":"search_code","description":"Search code","inputSchema":{"type":"object"}}]'
MCP_BODY=$(python3 - "$MOCK_URL/ok" "$TOOLS_JSON" "$SECRET_ID" <<'PY'
import json
import sys
print(json.dumps({
    "name": "leased",
    "url": sys.argv[1],
    "tools": json.loads(sys.argv[2]),
    "sessions": ["allowed"],
    "credential_ref": sys.argv[3],
}, separators=(",", ":")))
PY
)
check "POST /api/mcp-servers referencing the secret answers 201" "201" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token "$MCP_BODY" "$TMP/mcp-server.json")"
check "the MCP server reports has_credential, the allowlist and no URL secret" "true|[\"allowed\"]|0" \
  "$(json_field "$TMP/mcp-server.json" server.has_credential)|$(json_field "$TMP/mcp-server.json" server.sessions)|$(grep -c 'ghp_console_leased_42' "$TMP/mcp-server.json" || true)"
check "DELETE /api/secrets/{id} is refused while the MCP server references it" "409" \
  "$(console_http "$CONSOLE_API" DELETE "/api/secrets/$SECRET_ID" person-token - "$TMP/secret-delete.json")"

# The person's allowlist is DB state: only the allowed session's catalog lists the server,
# and another session is refused a lease.
check "POST /internal/mcp/policy for the allowed session answers 200" "200" \
  "$(python3 - "$CONSOLE_API" <<'PY'
import json, subprocess, sys
out = subprocess.run(["curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}", "-X", "POST",
    "-H", "Authorization: Bearer service-token", "-H", "content-type: application/json",
    "--data", '{"session_id":"allowed"}', sys.argv[1] + "/internal/mcp/policy"], capture_output=True, text=True)
print(out.stdout.strip())
PY
)"
CAT="$HOME/mcp/catalogs/allowed.json"
if [ -f "$CAT" ] && grep -qE '"name"[[:space:]]*:[[:space:]]*"leased"' "$CAT" 2>/dev/null; then
  ok "the console generated the allowed session's catalog with the DB MCP server"
else
  bad "the console did not generate a catalog containing leased: $CAT"
fi
check "POST /internal/mcp/policy for a non-allowed session answers 200" "200" \
  "$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Authorization: Bearer service-token' \
     -H 'content-type: application/json' --data '{"session_id":"other"}' "$CONSOLE_API/internal/mcp/policy" || true)"
if [ -f "$HOME/mcp/catalogs/other.json" ] && grep -qE '"name"[[:space:]]*:[[:space:]]*"leased"' "$HOME/mcp/catalogs/other.json" 2>/dev/null; then
  bad "the non-allowed session's catalog leaked the allowlisted MCP server"
else
  ok "the non-allowed session's catalog omits the allowlisted MCP server"
fi
check "a non-allowed session may not lease the MCP server" "403" \
  "$(console_http "$CONSOLE_API" POST /internal/mcp/lease service-token \
     '{"session_id":"other","server":"leased"}' "$TMP/lease-other.json")"

# --- person registries: provider CRUD/default/session override ---------------------------
check "POST /api/providers with an inline credential answers 201" "201" \
  "$(console_http "$CONSOLE_API" POST /api/providers person-token \
     "$(console_provider_body p1 http://127.0.0.1:18080/v1 openai sk-p1 1)" "$TMP/p1.json")"
check "the first provider is the default and hides its credential" "true|true|0" \
  "$(json_field "$TMP/p1.json" provider.is_default)|$(json_field "$TMP/p1.json" provider.has_credential)|$(grep -c 'sk-p1' "$TMP/p1.json" || true)"
check "a duplicate provider name is a 409" "409" \
  "$(console_http "$CONSOLE_API" POST /api/providers person-token \
     "$(console_provider_body p1 http://127.0.0.1:18080/v1 openai sk-p1 0)" "$TMP/p1-dup.json")"
check "a provider without base_url is a 400" "400" \
  "$(console_http "$CONSOLE_API" POST /api/providers person-token \
     '{"name":"broken"}' "$TMP/p-bad.json")"
check "POST /api/providers for a second provider answers 201" "201" \
  "$(console_http "$CONSOLE_API" POST /api/providers person-token \
     "$(console_provider_body p2 http://127.0.0.1:18082/v1 openai "" 0)" "$TMP/p2.json")"
check "PUT /api/providers/p1 updates base_url/style and keeps the credential" "200|http://127.0.0.1:18081/v1|anthropic|true" \
  "$(console_http "$CONSOLE_API" PUT /api/providers/p1 person-token \
     '{"base_url":"http://127.0.0.1:18081/v1","style":"anthropic"}' "$TMP/p1-put.json")|$(json_field "$TMP/p1-put.json" provider.base_url)|$(json_field "$TMP/p1-put.json" provider.style)|$(json_field "$TMP/p1-put.json" provider.has_credential)"
check "POST /api/providers/p2/default answers 200" "200" \
  "$(console_http "$CONSOLE_API" POST /api/providers/p2/default person-token - "$TMP/p-default.json")"
check "the default provider is p2" "p2|true" \
  "$(json_field "$TMP/p-default.json" default)|$(console_http "$CONSOLE_API" GET /api/providers person-token - "$TMP/providers.json" >/dev/null; json_field "$TMP/providers.json" providers.1.is_default)"
check "PUT /api/sessions/session-one/provider selects p1" "200|session-one|p1" \
  "$(console_http "$CONSOLE_API" PUT /api/sessions/session-one/provider person-token '{"provider":"p1"}' "$TMP/session-provider.json")|$(json_field "$TMP/session-provider.json" session)|$(json_field "$TMP/session-provider.json" provider)"
check "PUT /api/sessions/session-one/provider refuses an unknown provider" "404" \
  "$(console_http "$CONSOLE_API" PUT /api/sessions/session-one/provider person-token '{"provider":"nope"}' "$TMP/session-provider-bad.json")"
# Disabling a provider is a partial update; it clears overrides naming it, rejects new
# overrides and makes GET report the effective null (the session follows the default).
check "PUT /api/providers/p1 with only enabled:false works and clears the session override" "200|false|yes" \
  "$(console_http "$CONSOLE_API" PUT /api/providers/p1 person-token '{"enabled":false}' "$TMP/p1-disabled.json")|$(json_field "$TMP/p1-disabled.json" provider.enabled)|$(console_http "$CONSOLE_API" GET /api/sessions/session-one/provider person-token - "$TMP/session-provider-after-disable.json" >/dev/null; if grep -qF '"provider":null' "$TMP/session-provider-after-disable.json"; then echo yes; else echo no; fi)"
check "PUT /api/sessions/session-one/provider refuses a disabled provider with 409" "409|disabled" \
  "$(console_http "$CONSOLE_API" PUT /api/sessions/session-one/provider person-token '{"provider":"p1"}' "$TMP/session-provider-disabled.json")|$(json_field "$TMP/session-provider-disabled.json" error | grep -o 'disabled' | head -1)"
check "PUT /api/providers/p1 re-enables it (partial update keeps base_url)" "200|true|http://127.0.0.1:18081/v1" \
  "$(console_http "$CONSOLE_API" PUT /api/providers/p1 person-token '{"enabled":true}' "$TMP/p1-enabled.json")|$(json_field "$TMP/p1-enabled.json" provider.enabled)|$(json_field "$TMP/p1-enabled.json" provider.base_url)"
check "DELETE /api/providers/p2 answers 204" "204" \
  "$(console_http "$CONSOLE_API" DELETE /api/providers/p2 person-token - "$TMP/p2-del.json")"
check "deleting the default reassigns it to the remaining provider (p1)" "p1|true" \
  "$(console_http "$CONSOLE_API" GET /api/providers person-token - "$TMP/providers-after.json" >/dev/null; json_field "$TMP/providers-after.json" default)|$(json_field "$TMP/providers-after.json" providers.0.is_default)"

# --- person registries: MCP CRUD, empty tools, reserved names, validation ----------------
check "an MCP server may be stored with tools: []" "201|[]" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "$(console_mcp_body blank "$MOCK_URL/blank" '[]' '' 'null')" "$TMP/mcp-blank.json")|$(json_field "$TMP/mcp-blank.json" server.tools)"
check "PUT /api/mcp-servers/blank fills in explicit tools" "200|echo" \
  "$(console_http "$CONSOLE_API" PUT /api/mcp-servers/blank person-token \
     '{"tools":[{"name":"echo","description":"Echo"}]}' "$TMP/mcp-blank-put.json")|$(json_field "$TMP/mcp-blank-put.json" server.tools.0.name)"
check "POST /api/mcp-servers refuses the reserved name limes_control" "400|reserved" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "$(console_mcp_body limes_control "$MOCK_URL/x" '[]' '' 'null')" "$TMP/mcp-reserved.json")|$(json_field "$TMP/mcp-reserved.json" error | grep -o 'reserved' | head -1)"
check "POST /api/mcp-servers refuses the reserved prefix limes_tool_" "400|reserved" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "$(console_mcp_body limes_tool_x "$MOCK_URL/x" '[]' '' 'null')" "$TMP/mcp-reserved2.json")|$(json_field "$TMP/mcp-reserved2.json" error | grep -o 'reserved' | head -1)"
check "POST /api/mcp-servers refuses a non-http(s) URL" "400" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "$(console_mcp_body badurl 'file:///tmp/mcp' '[]' '' 'null')" "$TMP/mcp-badurl.json")"
check "DELETE /api/mcp-servers/blank answers 204" "204" \
  "$(console_http "$CONSOLE_API" DELETE /api/mcp-servers/blank person-token - "$TMP/mcp-blank-del.json")"
# Duplicate artifact metadata across enabled servers is refused at create/update time: it
# would otherwise poison the effective MCP control and silently hide the second server.
DUP_ARTIFACT='{"name":"dup_artifact","version":"1.0.0","description":"duplicate test","runtime":"moonrun-v1","sourceSha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","wasmSha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}'
check "POST an MCP server with artifact metadata answers 201" "201|dup_artifact" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "$(console_mcp_body art-a "$MOCK_URL/art" '[]' "$DUP_ARTIFACT" 'null')" "$TMP/mcp-art-a.json")|$(json_field "$TMP/mcp-art-a.json" server.artifact.name)"
check "POST a second MCP server with the same artifact name is refused with 409" "409|already used" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "$(console_mcp_body art-b "$MOCK_URL/art" '[]' "$DUP_ARTIFACT" 'null')" "$TMP/mcp-art-b.json")|$(json_field "$TMP/mcp-art-b.json" error | grep -o 'already used' | head -1)"
check "the refused duplicate server was not stored" "no" \
  "$(console_http "$CONSOLE_API" GET /api/mcp-servers person-token - "$TMP/mcp-after-art.json" >/dev/null; grep -qF '"name":"art-b"' "$TMP/mcp-after-art.json" && echo yes || echo no)"
check "DELETE the artifact server answers 204" "204" \
  "$(console_http "$CONSOLE_API" DELETE /api/mcp-servers/art-a person-token - "$TMP/mcp-art-del.json")"

# --- MCP discovery: initialize + tools/list, auth, session header, pages, SSE, failures ---
# A saved server is probed only when the person asks; the discovered tools are saved and the
# catalog is refreshed. The mock requires the stored credential and a session id on
# tools/list, so this also proves the auth/transport headers the console sends.
check "POST an MCP server for discovery stores tools: [] and its credential" "201|true|[]" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "$(console_mcp_body discoverable "$MOCK_URL/discover" '[]' '' 'null' 'authorization' 'ghp_console_leased_42')" "$TMP/mcp-discoverable.json")|$(json_field "$TMP/mcp-discoverable.json" server.has_credential)|$(json_field "$TMP/mcp-discoverable.json" server.tools)"
check "POST /api/mcp-servers/discoverable/discover discovers and saves the live tools" "200|2|echo,search" \
  "$(console_http "$CONSOLE_API" POST "/api/mcp-servers/discoverable/discover" person-token '{}' "$TMP/mcp-discoverable-done.json")|$(json_field "$TMP/mcp-discoverable-done.json" discovered)|$(python3 - "$TMP/mcp-discoverable-done.json" <<'PY'
import json, sys
try:
    tools = json.load(open(sys.argv[1], encoding="utf-8")).get("server", {}).get("tools", [])
except Exception:
    tools = []
print(",".join(t.get("name", "") for t in tools))
PY
)"
check "discovery sends initialize -> notifications/initialized -> tools/list with auth, session and protocol headers" "yes" \
  "$(python3 - "$TMP/$MOCK_PORT.requests.jsonl" <<'PY'
import json, sys
try:
    rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
except Exception as exc:
    print("no log: %s" % exc); sys.exit(0)
rows = [r for r in rows if r.get("path") == "/discover"]
methods = [json.loads(r["body"]).get("method") for r in rows]
ok = methods == ["initialize", "notifications/initialized", "tools/list"]
if ok:
    init = json.loads(rows[0]["body"])
    lst = rows[2]
    lbody = json.loads(lst["body"])
    headers = lst["headers"]
    ok = (
        init.get("params", {}).get("protocolVersion") == "2025-06-18"
        and init.get("params", {}).get("clientInfo", {}).get("name") == "limes-console"
        and lbody.get("method") == "tools/list"
        and headers.get("authorization") == "Bearer ghp_console_leased_42"
        and headers.get("mcp-session-id") == "mock-session-1"
        and headers.get("mcp-protocol-version") == "2025-06-18"
        and "text/event-stream" in headers.get("accept", "")
        and headers.get("content-type") == "application/json"
    )
print("yes" if ok else "no: methods=%r" % (methods,))
PY
)"
check "discovery refreshes the MCP catalog with the saved tools" "yes" \
  "$([ -f "$HOME/mcp/catalog.json" ] && grep -q '"echo"' "$HOME/mcp/catalog.json" && grep -q '"search"' "$HOME/mcp/catalog.json" && echo yes || echo no)"

# Pagination (public server, blank auth_header: no Authorization header is sent).
check "POST a public MCP server for discovery" "201|0" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "{\"name\":\"discover-paged\",\"url\":\"$MOCK_URL/discover-paged\",\"auth_header\":\"\",\"tools\":[]}" "$TMP/mcp-discover-paged.json")|$(json_field "$TMP/mcp-discover-paged.json" server.tools | python3 -c 'import json,sys; print(len(json.loads(sys.stdin.read() or "[]")))')"
check "discovery follows nextCursor pages and saves both pages" "200|2|alpha,beta" \
  "$(console_http "$CONSOLE_API" POST "/api/mcp-servers/discover-paged/discover" person-token '{}' "$TMP/mcp-discover-paged-done.json")|$(json_field "$TMP/mcp-discover-paged-done.json" discovered)|$(python3 - "$TMP/mcp-discover-paged-done.json" <<'PY'
import json, sys
try:
    tools = json.load(open(sys.argv[1], encoding="utf-8")).get("server", {}).get("tools", [])
except Exception:
    tools = []
print(",".join(t.get("name", "") for t in tools))
PY
)"
check "pagination sends two tools/list requests with the second cursor and no auth for a public server" "yes" \
  "$(python3 - "$TMP/$MOCK_PORT.requests.jsonl" <<'PY'
import json, sys
try:
    rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
except Exception:
    rows = []
rows = [r for r in rows if r.get("path") == "/discover-paged"]
list_rows = [r for r in rows if json.loads(r["body"]).get("method") == "tools/list"]
cursors = [json.loads(r["body"]).get("params", {}).get("cursor") for r in list_rows]
ok = (
    len(rows) == 4
    and cursors == [None, "page-2"]
    and all("authorization" not in r["headers"] for r in rows)
    and all(r["headers"].get("mcp-session-id") == "mock-session-1" for r in rows[1:])
)
print("yes" if ok else "no: rows=%d cursors=%r" % (len(rows), cursors))
PY
)"

# A tool repeated across tools/list pages would poison the saved tools (and hide the server
# from effective control), so discovery refuses it and saves nothing.
check "a tool repeated across tools/list pages is refused and saves nothing" "201|502|duplicate tool|[]" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "{\"name\":\"discover-dup\",\"url\":\"$MOCK_URL/discover-dup\",\"auth_header\":\"\",\"tools\":[]}" "$TMP/mcp-discover-dup.json")|$(console_http "$CONSOLE_API" POST "/api/mcp-servers/discover-dup/discover" person-token '{}' "$TMP/mcp-discover-dup-done.json")|$(json_field "$TMP/mcp-discover-dup-done.json" error | grep -o 'duplicate tool' | head -1)|$(console_http "$CONSOLE_API" GET /api/mcp-servers person-token - "$TMP/mcp-after-dup.json" >/dev/null; python3 - "$TMP/mcp-after-dup.json" <<'PY'
import json, sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("servers", [])
except Exception:
    rows = []
row = next((r for r in rows if r.get("name") == "discover-dup"), {})
print(json.dumps(row.get("tools", []), separators=(",", ":")))
PY
)"

# SSE response parsing.
check "POST a public MCP server returning SSE for discovery" "201" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "{\"name\":\"discover-sse\",\"url\":\"$MOCK_URL/discover-sse\",\"auth_header\":\"\",\"tools\":[]}" "$TMP/mcp-discover-sse.json")"
check "discovery reads an SSE tools/list response and saves its tool" "200|1|sse_tool" \
  "$(console_http "$CONSOLE_API" POST "/api/mcp-servers/discover-sse/discover" person-token '{}' "$TMP/mcp-discover-sse-done.json")|$(json_field "$TMP/mcp-discover-sse-done.json" discovered)|$(json_field "$TMP/mcp-discover-sse-done.json" server.tools.0.name)"

# Failures leave the row and its tools untouched, with a sentence in the console's words.
check "POST a public MCP server whose tools/list returns an error" "201" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "{\"name\":\"discover-error\",\"url\":\"$MOCK_URL/discover-error\",\"auth_header\":\"\",\"tools\":[{\"name\":\"kept\"}]}" "$TMP/mcp-discover-error.json")"
check "a tools/list JSON-RPC error is a 502 sentence and keeps the old tools" "502|mock tools/list failed|kept" \
  "$(console_http "$CONSOLE_API" POST "/api/mcp-servers/discover-error/discover" person-token '{}' "$TMP/mcp-discover-error-done.json")|$(json_field "$TMP/mcp-discover-error-done.json" error | grep -o 'mock tools/list failed' | head -1)|$(console_http "$CONSOLE_API" GET /api/mcp-servers person-token - "$TMP/mcp-after-error.json" >/dev/null; python3 - "$TMP/mcp-after-error.json" <<'PY'
import json, sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("servers", [])
except Exception:
    rows = []
row = next((r for r in rows if r.get("name") == "discover-error"), {})
print(",".join(t.get("name", "") for t in row.get("tools", [])))
PY
)"
check "POST an MCP server with the wrong credential for discovery" "201|true" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "$(console_mcp_body discover-badauth "$MOCK_URL/discover" '[]' '' 'null' 'authorization' 'wrong-token')" "$TMP/mcp-discover-badauth.json")|$(json_field "$TMP/mcp-discover-badauth.json" server.has_credential)"
check "an upstream 401 is a 502 naming the server's error and saves no tools" "502|missing or bad token|[]" \
  "$(console_http "$CONSOLE_API" POST "/api/mcp-servers/discover-badauth/discover" person-token '{}' "$TMP/mcp-discover-badauth-done.json")|$(json_field "$TMP/mcp-discover-badauth-done.json" error | grep -o 'missing or bad token' | head -1)|$(console_http "$CONSOLE_API" GET /api/mcp-servers person-token - "$TMP/mcp-after-badauth.json" >/dev/null; python3 - "$TMP/mcp-after-badauth.json" <<'PY'
import json, sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("servers", [])
except Exception:
    rows = []
row = next((r for r in rows if r.get("name") == "discover-badauth"), {})
print(json.dumps(row.get("tools", []), separators=(",", ":")))
PY
)"
check "discovery refuses an auth_header server with no credential (400) before any request" "400|no credential configured" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "{\"name\":\"discover-nocred\",\"url\":\"$MOCK_URL/discover\",\"tools\":[]}" "$TMP/mcp-discover-nocred.json" >/dev/null; console_http "$CONSOLE_API" POST "/api/mcp-servers/discover-nocred/discover" person-token '{}' "$TMP/mcp-discover-nocred-done.json")|$(json_field "$TMP/mcp-discover-nocred-done.json" error | grep -o 'no credential configured' | head -1)"
check "discovery of an unknown server answers 404" "404" \
  "$(console_http "$CONSOLE_API" POST "/api/mcp-servers/nope/discover" person-token '{}' "$TMP/mcp-discover-nope.json")"
check "discovery of a disabled server still probes and saves" "200|2" \
  "$(console_http "$CONSOLE_API" PUT "/api/mcp-servers/discoverable" person-token '{"enabled":false}' "$TMP/mcp-discoverable-off.json" >/dev/null; console_http "$CONSOLE_API" POST "/api/mcp-servers/discoverable/discover" person-token '{}' "$TMP/mcp-discoverable-off-done.json")|$(json_field "$TMP/mcp-discoverable-off-done.json" discovered)"
for discovery_name in discoverable discover-paged discover-dup discover-sse discover-error discover-badauth discover-nocred; do
  console_http "$CONSOLE_API" DELETE "/api/mcp-servers/$discovery_name" person-token - /dev/null >/dev/null || true
done

# --- person registries: skills imported from Git -----------------------------------------
if command -v git >/dev/null 2>&1; then
  SKILL_REPO="$TMP/skill-repo"
  mkdir -p "$SKILL_REPO/skills/demo"
  cat > "$SKILL_REPO/skills/demo/SKILL.md" <<'MD'
---
name: demo_skill
description: A demo skill imported through the console API
---
# Demo skill

Read this file when a test needs an imported skill.
MD
  (
    cd "$SKILL_REPO" &&
      git init -q &&
      git config user.email test@example.com &&
      git config user.name test &&
      git add skills/demo/SKILL.md &&
      git commit -qm 'add demo skill'
  )
  SKILL_URL="file://$SKILL_REPO"
  check "POST /api/skills/import imports a skill from a Git repository" "201|1" \
    "$(console_http "$CONSOLE_API" POST /api/skills/import person-token \
       "$(console_skill_body "$SKILL_URL")" "$TMP/skills-import.json")|$(json_field "$TMP/skills-import.json" imported | python3 -c 'import json,sys; print(len(json.loads(sys.stdin.read() or "[]")))')"
  SKILL_NAME=$(json_field "$TMP/skills-import.json" imported.0.name)
  case "$SKILL_NAME" in
    ""|"null"|"None") bad "the import response did not name the imported skill" ;;
    *) ok "the import response names the skill: $SKILL_NAME" ;;
  esac
  if [ -n "$SKILL_NAME" ] && [ "$SKILL_NAME" != "null" ] && [ "$SKILL_NAME" != "None" ]; then
    check "the imported skill bytes live under <home>/skills/<name>/SKILL.md" "yes" \
      "$([ -f "$HOME/skills/$SKILL_NAME/SKILL.md" ] && echo yes || echo no)"
    check "the imported skill row records source git, a 40-hex commit and a 64-hex manifest sha" "git|yes|yes" \
      "$(json_field "$TMP/skills-import.json" imported.0.source)|$(python3 -c 'import re,sys; print("yes" if re.fullmatch(r"[0-9a-f]{40}", sys.argv[1] or "") else "no")' "$(json_field "$TMP/skills-import.json" imported.0.commit)")|$(python3 -c 'import re,sys; print("yes" if re.fullmatch(r"[0-9a-f]{64}", sys.argv[1] or "") else "no")' "$(json_field "$TMP/skills-import.json" imported.0.manifest_sha256)")"
    check "GET /api/skills lists the imported skill" "yes" \
      "$(console_http "$CONSOLE_API" GET /api/skills person-token - "$TMP/skills.json" >/dev/null; grep -qF "\"$SKILL_NAME\"" "$TMP/skills.json" && echo yes || echo no)"
    check "re-importing the same skill replaces it and keeps one row" "201|1" \
      "$(console_http "$CONSOLE_API" POST /api/skills/import person-token \
         "$(console_skill_body "$SKILL_URL")" "$TMP/skills-reimport.json")|$(json_field "$TMP/skills-reimport.json" skills | python3 -c 'import json,sys; print(len(json.loads(sys.stdin.read() or "[]")))')"
    check "PUT /api/skills/<name> disables the skill: row enabled=false and bytes move to .disabled-<name>" "200|no|yes|false" \
      "$(console_http "$CONSOLE_API" PUT "/api/skills/$SKILL_NAME" person-token '{"enabled":false}' "$TMP/skill-disable.json")|$([ -e "$HOME/skills/$SKILL_NAME" ] && echo yes || echo no)|$([ -e "$HOME/skills/.disabled-$SKILL_NAME/SKILL.md" ] && echo yes || echo no)|$(json_field "$TMP/skill-disable.json" skill.enabled)"
    check "PUT /api/skills/<name> re-enables the skill: row enabled=true and bytes move back" "200|yes|no|true" \
      "$(console_http "$CONSOLE_API" PUT "/api/skills/$SKILL_NAME" person-token '{"enabled":true}' "$TMP/skill-enable.json")|$([ -e "$HOME/skills/$SKILL_NAME/SKILL.md" ] && echo yes || echo no)|$([ -e "$HOME/skills/.disabled-$SKILL_NAME" ] && echo yes || echo no)|$(json_field "$TMP/skill-enable.json" skill.enabled)"
    check "PUT /api/skills/<name> disables the skill again before delete" "200" \
      "$(console_http "$CONSOLE_API" PUT "/api/skills/$SKILL_NAME" person-token '{"enabled":false}' "$TMP/skill-disable2.json")"
    check "DELETE /api/skills/<name> answers 204" "204" \
      "$(console_http "$CONSOLE_API" DELETE "/api/skills/$SKILL_NAME" person-token - "$TMP/skill-del.json")"
    check "deleting a disabled skill removes both the enabled and disabled directories" "no|no" \
      "$([ -e "$HOME/skills/$SKILL_NAME" ] && echo yes || echo no)|$([ -e "$HOME/skills/.disabled-$SKILL_NAME" ] && echo yes || echo no)"
  fi
else
  echo "skip skills import check: git unavailable" >&2
fi

# --- person registries: standalone secret delete, toolhost view --------------------------
EXTRA_SECRET=$(console_secret_id "$CONSOLE_API" person-token generic extra extra-value "$TMP/extra-secret.json") || EXTRA_SECRET=""
case "$EXTRA_SECRET" in
  sec_????????????????????????) ok "POST /api/secrets creates a standalone secret" ;;
  *) bad "standalone POST /api/secrets failed: $(cat "$TMP/extra-secret.json" 2>/dev/null)" ;;
esac
check "DELETE /api/secrets/{id} removes an unreferenced secret (204)" "204" \
  "$(console_http "$CONSOLE_API" DELETE "/api/secrets/$EXTRA_SECRET" person-token - "$TMP/extra-del.json")"
check "the deleted standalone secret is gone from GET /api/secrets" "no" \
  "$(console_http "$CONSOLE_API" GET /api/secrets person-token - "$TMP/secrets-after.json" >/dev/null; grep -qF "$EXTRA_SECRET" "$TMP/secrets-after.json" && echo yes || echo no)"
# Secret-store health: a DB metadata row can outlive its value file (DB-only restore or a
# deleted file). The APIs must say the value file is missing instead of claiming "set"; the
# provider/MCP leases/discovery refuse it through the shared read validation.
HEALTH_SECRET=$(console_secret_id "$CONSOLE_API" person-token generic health-check health-value "$TMP/health-secret.json") || HEALTH_SECRET=""
check "a standalone secret is reported available while its value file exists" "200|true|" \
  "$(console_http "$CONSOLE_API" GET /api/secrets person-token - "$TMP/secrets-health-ok.json")|$(python3 - "$TMP/secrets-health-ok.json" "$HEALTH_SECRET" <<'PY2'
import json, sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("secrets", [])
except Exception:
    rows = []
row = next((r for r in rows if r.get("id") == sys.argv[2]), {})
print("true" if row.get("available") is True else "false", end="|")
print(row.get("problem", ""), end="")
PY2
)"
rm -f "$HOME.secrets/$HEALTH_SECRET"
check "a secret whose value file was removed reports available=false and problem=missing" "200|false|missing" \
  "$(console_http "$CONSOLE_API" GET /api/secrets person-token - "$TMP/secrets-health-missing.json")|$(python3 - "$TMP/secrets-health-missing.json" "$HEALTH_SECRET" <<'PY2'
import json, sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("secrets", [])
except Exception:
    rows = []
row = next((r for r in rows if r.get("id") == sys.argv[2]), {})
print("true" if row.get("available") is True else "false", end="|")
print(row.get("problem", ""), end="")
PY2
)"
check "POST a provider referencing the missing secret still stores the ref" "201" \
  "$(console_http "$CONSOLE_API" POST /api/providers person-token \
     "{\"name\":\"health-prov\",\"base_url\":\"http://127.0.0.1:18089/v1\",\"credential_ref\":\"$HEALTH_SECRET\"}" "$TMP/health-prov.json")"
console_http "$CONSOLE_API" GET /api/providers person-token - "$TMP/providers.json" >/dev/null || true
check "the provider view reports has_credential=true with credential_health=missing" "has_credential|missing" \
  "$(python3 - "$TMP/providers.json" <<'PY2'
import json, sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("providers", [])
except Exception:
    rows = []
row = next((r for r in rows if r.get("name") == "health-prov"), {})
print("has_credential" if row.get("has_credential") is True else "no_credential", end="|")
print(row.get("credential_health", ""), end="")
PY2
)"
check "an MCP server referencing the missing secret reports credential_health=missing" "201|missing" \
  "$(console_http "$CONSOLE_API" POST /api/mcp-servers person-token \
     "{\"name\":\"health-mcp\",\"url\":\"$MOCK_URL/ok\",\"credential_ref\":\"$HEALTH_SECRET\",\"tools\":[]}" "$TMP/health-mcp.json")|$(console_http "$CONSOLE_API" GET /api/mcp-servers person-token - "$TMP/mcp-health.json" >/dev/null; python3 - "$TMP/mcp-health.json" <<'PY2'
import json, sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8")).get("servers", [])
except Exception:
    rows = []
row = next((r for r in rows if r.get("name") == "health-mcp"), {})
print(row.get("credential_health", ""), end="")
PY2
)"
console_http "$CONSOLE_API" DELETE /api/mcp-servers/health-mcp person-token - /dev/null >/dev/null || true
console_http "$CONSOLE_API" DELETE /api/providers/health-prov person-token - /dev/null >/dev/null || true
console_http "$CONSOLE_API" DELETE "/api/secrets/$HEALTH_SECRET" person-token - /dev/null >/dev/null || true

check "GET /api/toolhost reports the external LIMES_TOOLHOST_URL override" "200|external|$TOOLHOST_OVERRIDE" \
  "$(console_http "$CONSOLE_API" GET /api/toolhost person-token - "$TMP/toolhost.json")|$(json_field "$TMP/toolhost.json" mode)|$(json_field "$TMP/toolhost.json" url)"
check "POST /api/toolhost/start is a soft no-op in external mode" "200|external" \
  "$(console_http "$CONSOLE_API" POST /api/toolhost/start person-token '{}' "$TMP/toolhost-start.json")|$(json_field "$TMP/toolhost-start.json" mode)"
check "POST /api/toolhost/restart is a soft no-op in external mode" "200|external" \
  "$(console_http "$CONSOLE_API" POST /api/toolhost/restart person-token '{}' "$TMP/toolhost-restart.json")|$(json_field "$TMP/toolhost-restart.json" mode)"

# --- the new person audit actions, attributed to the default person label ----------------
AUDIT_BODY=$(python3 - "$HOME/console.db" <<'PY'
import json
import sqlite3
import sys
try:
    conn = sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True, timeout=5.0)
    conn.execute("PRAGMA busy_timeout = 5000")
    rows = conn.execute("SELECT action, user, session, ok FROM console_audit ORDER BY rowid").fetchall()
    conn.close()
except Exception as exc:
    print(json.dumps({"error": str(exc)}))
    sys.exit(0)
print(json.dumps({"rows": rows}))
PY
)
check "console_audit records person registry actions with user=person" "yes" \
  "$(python3 - "$AUDIT_BODY" <<'PY'
import json
import sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    data = {"error": "bad json"}
rows = data.get("rows", [])
required = {
    "provider_create", "provider_update", "provider_delete",
    "mcp_server_create", "mcp_server_update", "mcp_server_delete",
    "secret_set", "secret_delete",
}
actions = {row[0] for row in rows}
users = {row[1] for row in rows}
print("yes" if required <= actions and users == {"person"} else "no: %r" % (data,))
PY
)"
check "the session provider override is audited as provider_update with the session id" "yes" \
  "$(python3 - "$AUDIT_BODY" <<'PY'
import json
import sys
try:
    rows = json.loads(sys.argv[1]).get("rows", [])
except Exception:
    rows = []
print("yes" if any(r[0] == "provider_update" and r[2] == "session-one" for r in rows) else "no")
PY
)"
check "MCP discovery is audited as mcp_server_update (ok and failed attempts)" "yes" \
  "$(python3 - "$AUDIT_BODY" <<'PY'
import json
import sys
try:
    rows = json.loads(sys.argv[1]).get("rows", [])
except Exception:
    rows = []
updates = [r for r in rows if r[0] == "mcp_server_update"]
print("yes" if any(r[3] == 1 for r in updates) and any(r[3] == 0 for r in updates) else "no: %r" % (updates,))
PY
)"

# --- gateway lease path: limes-mcp -> gateway -> console MCP lease ------------------------
LIMES_GATEWAY_LISTEN="127.0.0.1:$GW_PORT" \
LIMES_API_KEY=sk-gateway-only \
LIMES_AUDIT_FILE="$TMP/usage.jsonl" \
LIMES_CONSOLE_INTERNAL_URL="$CONSOLE_API" \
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
