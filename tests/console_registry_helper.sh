#!/bin/sh
# Helpers for the console-managed person registries (ADR 0035).
#
# The console owns LLM providers, MCP servers, secrets, skills and the toolhost in
# `console.db`; its bearer-authenticated `/api` surface is the only way a person (or a
# test acting as one) creates or changes them. Shell suites source this file instead of
# writing operator registry/secret files and restarting the console.
#
# Every function takes the console base URL and bearer token explicitly, so one script can
# drive several consoles (edge/off/reserved/global cases). Requires curl and python3; the
# caller is responsible for checking those first and for starting/stopping the console.

# console_wait_http URL [tries] — wait until URL answers any HTTP response (healthy or not).
console_wait_http() {
  cw_url=$1
  cw_tries=${2:-200}
  cw_i=0
  while [ "$cw_i" -lt "$cw_tries" ]; do
    if curl -sS -o /dev/null --max-time 2 "$cw_url" 2>/dev/null; then return 0; fi
    cw_i=$((cw_i + 1))
    sleep 0.15
  done
  return 1
}

# console_http BASE METHOD PATH TOKEN [BODY|-] [OUTFILE] — print the HTTP status code.
# BODY "-" (or empty) sends no request body; otherwise it is sent as JSON. The response
# body is written to OUTFILE (default /dev/null). A curl failure prints "000".
console_http() {
  ch_base=$1
  ch_method=$2
  ch_path=$3
  ch_token=$4
  ch_body=${5:--}
  ch_out=${6:-/dev/null}
  ch_rc=0
  if [ "$ch_body" = "-" ] || [ -z "$ch_body" ]; then
    if [ -n "$ch_token" ]; then
      ch_code=$(curl -sS -o "$ch_out" -w '%{http_code}' -X "$ch_method" \
        -H "Authorization: Bearer $ch_token" "$ch_base$ch_path") || ch_rc=$?
    else
      ch_code=$(curl -sS -o "$ch_out" -w '%{http_code}' -X "$ch_method" \
        "$ch_base$ch_path") || ch_rc=$?
    fi
  else
    if [ -n "$ch_token" ]; then
      ch_code=$(curl -sS -o "$ch_out" -w '%{http_code}' -X "$ch_method" \
        -H "Authorization: Bearer $ch_token" -H 'content-type: application/json' \
        --data-binary "$ch_body" "$ch_base$ch_path") || ch_rc=$?
    else
      ch_code=$(curl -sS -o "$ch_out" -w '%{http_code}' -X "$ch_method" \
        -H 'content-type: application/json' --data-binary "$ch_body" \
        "$ch_base$ch_path") || ch_rc=$?
    fi
  fi
  [ "$ch_rc" -eq 0 ] || ch_code=000
  printf '%s' "$ch_code"
}

# json_field FILE DOTTED.PATH — print one field from a JSON file. Booleans print as
# true/false, objects/arrays compactly, missing/invalid as empty. Lists support numeric
# indexes (e.g. tools.0.name).
json_field() {
  python3 - "$1" "$2" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
for key in sys.argv[2].split("."):
    if isinstance(data, dict):
        data = data.get(key)
    elif isinstance(data, list) and key.isdigit() and int(key) < len(data):
        data = data[int(key)]
    else:
        data = None
        break
if data is None:
    print("")
elif isinstance(data, bool):
    print("true" if data else "false")
elif isinstance(data, (dict, list)):
    print(json.dumps(data, separators=(",", ":")))
else:
    print(data)
PY
}

# console_secret_id BASE TOKEN KIND LABEL VALUE [OUTFILE] — POST /api/secrets and print the
# new `sec_<24hex>` id. Returns non-zero on any answer other than 201.
console_secret_id() {
  cs_base=$1
  cs_token=$2
  cs_kind=$3
  cs_label=$4
  cs_value=$5
  cs_out=${6:-/dev/null}
  cs_body=$(python3 -c 'import json,sys; print(json.dumps({"kind":sys.argv[1],"label":sys.argv[2],"value":sys.argv[3]}))' \
    "$cs_kind" "$cs_label" "$cs_value")
  cs_code=$(console_http "$cs_base" POST /api/secrets "$cs_token" "$cs_body" "$cs_out")
  [ "$cs_code" = "201" ] || return 1
  json_field "$cs_out" secret.id
}

# console_provider_body NAME BASE_URL [STYLE] [API_KEY] [MAKE_DEFAULT]
# Prints the POST /api/providers JSON body. The key is passed inline as
# `credential: {label: NAME, value: KEY}`; empty API_KEY omits the credential.
console_provider_body() {
  python3 - "$@" <<'PY'
import json
import sys

name, base_url = sys.argv[1], sys.argv[2]
style = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else "openai"
api_key = sys.argv[4] if len(sys.argv) > 4 else ""
make_default = len(sys.argv) > 5 and sys.argv[5] in ("1", "true", "yes", "on")
body = {"name": name, "base_url": base_url, "style": style}
if api_key:
    body["credential"] = {"label": name, "value": api_key}
if make_default:
    body["make_default"] = True
print(json.dumps(body, separators=(",", ":")))
PY
}

# console_mcp_body NAME URL [TOOLS_JSON] [ARTIFACT_JSON] [SESSIONS_JSON] [AUTH_HEADER] [API_KEY]
# Prints the POST /api/mcp-servers JSON body. Empty TOOLS_JSON stores `tools: []`;
# "[]"/"" for ARTIFACT_JSON omits the artifact; "null" omits sessions (all sessions);
# a non-empty API_KEY is passed inline as `credential: {label: NAME, value: KEY}`.
console_mcp_body() {
  python3 - "$@" <<'PY'
import json
import sys

name, url = sys.argv[1], sys.argv[2]
tools_arg = sys.argv[3] if len(sys.argv) > 3 else ""
artifact_arg = sys.argv[4] if len(sys.argv) > 4 else ""
sessions_arg = sys.argv[5] if len(sys.argv) > 5 else ""
auth_header = sys.argv[6] if len(sys.argv) > 6 and sys.argv[6] else ""
api_key = sys.argv[7] if len(sys.argv) > 7 else ""
body = {"name": name, "url": url}
tools = json.loads(tools_arg) if tools_arg else []
body["tools"] = tools
if artifact_arg and artifact_arg != "[]":
    body["artifact"] = json.loads(artifact_arg)
if sessions_arg and sessions_arg != "null":
    body["sessions"] = json.loads(sessions_arg)
if auth_header:
    body["auth_header"] = auth_header
if api_key:
    body["credential"] = {"label": name, "value": api_key}
print(json.dumps(body, separators=(",", ":")))
PY
}

# console_skill_body URL [REF] [NAME] — prints the POST /api/skills/import JSON body.
console_skill_body() {
  python3 - "$@" <<'PY'
import json
import sys

body = {"url": sys.argv[1]}
if len(sys.argv) > 2 and sys.argv[2]:
    body["ref"] = sys.argv[2]
if len(sys.argv) > 3 and sys.argv[3]:
    body["name"] = sys.argv[3]
print(json.dumps(body, separators=(",", ":")))
PY
}

# console_seed_provider BASE TOKEN NAME BASE_URL [STYLE] [API_KEY] [MAKE_DEFAULT] [OUTFILE]
# POST /api/providers; returns 0 on 201 and leaves the response in OUTFILE.
console_seed_provider() {
  cp_base=$1
  cp_token=$2
  cp_name=$3
  cp_url=$4
  cp_style=${5:-openai}
  cp_key=${6:-}
  cp_default=${7:-1}
  cp_out=${8:-/dev/null}
  cp_body=$(console_provider_body "$cp_name" "$cp_url" "$cp_style" "$cp_key" "$cp_default")
  cp_code=$(console_http "$cp_base" POST /api/providers "$cp_token" "$cp_body" "$cp_out")
  [ "$cp_code" = "201" ]
}

# console_seed_mcp BASE TOKEN NAME URL [OUTFILE] — POST an MCP server with no tools, no
# artifact, no allowlist and no credential; returns 0 on 201.
console_seed_mcp() {
  cm_base=$1
  cm_token=$2
  cm_name=$3
  cm_url=$4
  cm_out=${5:-/dev/null}
  cm_body=$(console_mcp_body "$cm_name" "$cm_url" "[]" "" "null")
  cm_code=$(console_http "$cm_base" POST /api/mcp-servers "$cm_token" "$cm_body" "$cm_out")
  [ "$cm_code" = "201" ]
}
