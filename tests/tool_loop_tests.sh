#!/bin/sh
# The Wasm tools closed loop, end to end:
#   session A (shell on, forge granted) builds and tests a tool;
#   the operator registers it and serves it with toolhost + console + gateway;
#   session B (tool-first) discovers and calls it through the console lease;
#   registering another tool/session while the console runs is picked up without a restart;
#   and a direct `limes-forge` command is refused when the forge grant is off.
# No network, no provider/MCP keys, no container.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
AGENT=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
TOOLHOST=${TOOLHOST:-$ROOT/target/debug/limes-toolhost}
FORGE=${FORGE:-$ROOT/build/forge/limes-forge}
GATEWAY=${GATEWAY:-$ROOT/build/gateway/limes-llm-gateway}
MCP=${MCP:-$ROOT/target/release/limes-mcp}
CONSOLE=${CONSOLE:-$ROOT/_build/native/debug/build/limes/console/src/src.exe}
MOON=${LIMES_MOON:-$(command -v moon 2>/dev/null || true)}
MOONRUN=${LIMES_MOONRUN:-$(command -v moonrun 2>/dev/null || true)}

abs_path() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$(pwd)" "$1" ;; esac; }
LIMES_BIN=$(abs_path "$LIMES_BIN")
AGENT=$(abs_path "$AGENT")
TOOLHOST=$(abs_path "$TOOLHOST")
FORGE=$(abs_path "$FORGE")
GATEWAY=$(abs_path "$GATEWAY")
MCP=$(abs_path "$MCP")
CONSOLE=$(abs_path "$CONSOLE")

[ -x "$LIMES_BIN" ] || { echo "limes missing: $LIMES_BIN (run just host)" >&2; exit 1; }
[ -f "$AGENT" ] || { echo "agent component missing: $AGENT (run just kernel)" >&2; exit 1; }
[ -x "$TOOLHOST" ] || { echo "toolhost missing: $TOOLHOST (run just toolhost or just tool-test)" >&2; exit 1; }
[ -x "$FORGE" ] || { echo "forge missing: $FORGE (run just forge)" >&2; exit 1; }
[ -x "$GATEWAY" ] || { echo "gateway missing: $GATEWAY (run just gateway)" >&2; exit 1; }
[ -x "$MCP" ] || { echo "limes-mcp missing: $MCP (run just mcp)" >&2; exit 1; }
[ -x "$CONSOLE" ] || { echo "console missing: $CONSOLE (run just console-dev)" >&2; exit 1; }
[ -n "$MOON" ] || { echo "moontoolchain missing; skipping" >&2; exit 0; }
[ -n "$MOONRUN" ] || { echo "moonrun missing; skipping" >&2; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "python3 missing; skipping" >&2; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "curl missing; skipping" >&2; exit 0; }
REAL_BASH=$(command -v bash 2>/dev/null || true)
[ -n "$REAL_BASH" ] || { echo "bash missing; skipping" >&2; exit 0; }

TMP=$(mktemp -d)
TH_PID=
CONSOLE_PID=
GW_PID=
cleanup() {
  for pid in ${TH_PID:-} ${CONSOLE_PID:-} ${GW_PID:-}; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
  for pid in ${TH_PID:-} ${CONSOLE_PID:-} ${GW_PID:-}; do
    if [ -n "$pid" ]; then wait "$pid" 2>/dev/null || true; fi
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }
note_fail() {
  bad "$1"
  if [ -n "${2:-}" ] && [ -f "$2" ]; then
    printf '     --- %s (tail):\n' "$2" >&2
    tail -n 15 "$2" >&2 || true
  fi
}
transcript_has() { # transcript needle
  grep -qF -- "$2" "$1" 2>/dev/null
}
catalog_has() { # catalog tool-name
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(1)
for server in data.get("servers", []):
    for tool in server.get("tools", []):
        if tool.get("name") == sys.argv[2]:
            sys.exit(0)
sys.exit(1)
PY
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}
wait_for_url() {
  i=0
  while [ "$i" -lt 100 ]; do
    if curl -fsS "$1" >/dev/null 2>&1; then return 0; fi
    i=$((i + 1))
    sleep 0.1
  done
  return 1
}
require_ready() { # url label logfile
  if wait_for_url "$1"; then
    ok "$2"
    return 0
  fi
  bad "$2"
  if [ -f "$3" ]; then
    printf '     --- %s (tail):\n' "$3" >&2
    tail -n 20 "$3" >&2 || true
  fi
  return 1
}

# Binaries the model invokes by name (`limes-forge`, `limes-mcp`) come from PATH, the way
# an operator's builder image or a tool-first sandbox would expose them.
#
# The host runs model commands through `bash -lc`, and a login profile may reset PATH (this
# container's /etc/profile does), which would drop the temporary bin directory. A tiny
# `bash` shim keeps the PATH this suite exported, without reading the operator's profile;
# the real image installs limes-forge/limes-mcp in /usr/local/bin instead.
BIN="$TMP/bin"
mkdir -p "$BIN"
cat > "$BIN/bash" <<EOF
#!/bin/sh
exec "$REAL_BASH" --noprofile --norc "\$@"
EOF
chmod 755 "$BIN/bash"
ln -sf "$TOOLHOST" "$BIN/limes-toolhost"
ln -sf "$FORGE" "$BIN/limes-forge"
ln -sf "$MCP" "$BIN/limes-mcp"
PATH="$BIN:$(dirname "$MOON"):$(dirname "$MOONRUN"):$PATH"
export PATH
export LIMES_MOON="$MOON"
export LIMES_MOONRUN="$MOONRUN"
export LIMES_TOOLHOST="$TOOLHOST"

SESSION_A_HOME="$TMP/session-a-home"
SESSION_A_WORK="$TMP/session-a-work"
SESSION_B_HOME="$TMP/session-b-home"
SESSION_B_WORK="$TMP/session-b-work"
FORGE_DENIED_HOME="$TMP/forge-denied-home"
FORGE_DENIED_WORK="$TMP/forge-denied-work"
FORGE_LEGACY_HOME="$TMP/forge-legacy-home"
FORGE_LEGACY_WORK="$TMP/forge-legacy-work"
TOOL_FIRST_HOME="$TMP/tool-first-home"
TOOL_FIRST_WORK="$TMP/tool-first-work"
CONSOLE_HOME="$TMP/console-home"
REGISTRY="$TMP/mcp-registry.json"
LEDGER="$TMP/ledger.jsonl"
mkdir -p "$SESSION_A_HOME" "$SESSION_A_WORK" "$SESSION_B_HOME" "$SESSION_B_WORK" \
  "$FORGE_DENIED_HOME" "$FORGE_DENIED_WORK" "$FORGE_LEGACY_HOME" "$FORGE_LEGACY_WORK" \
  "$TOOL_FIRST_HOME" "$TOOL_FIRST_WORK" "$CONSOLE_HOME"

# ---------------------------------------------------------------------------
# 1. Session A — a shell-enabled, forge-granted session writes and builds a tool.
# ---------------------------------------------------------------------------
python3 - "$TMP/mock-a.txt" <<'PY'
import json
import sys

tool_json = """{
  "name": "loop_tool",
  "version": "0.1.0",
  "description": "A deterministic tool built in session A",
  "entry": "src/main.mbtx",
  "inputSchema": {
    "type": "object",
    "properties": {"text": {"type": "string"}},
    "additionalProperties": false
  },
  "permissions": {
    "fs": {"read": [], "write": []},
    "net": {"dns": [], "connect": [], "bind": []},
    "env": {"from_host": [], "required_from_host": [], "set": {}},
    "process": {"spawn": false}
  }
}"""
main_mbtx = """fn main {
  println("{\\"result\\":\\"tool-loop-ok\\"}")
}"""
write_tool = (
    "mkdir -p my-tool/src\n"
    "cat > my-tool/tool.json <<'TOOL_JSON'\n" + tool_json + "\nTOOL_JSON\n"
    "cat > my-tool/src/main.mbtx <<'MBTX'\n" + main_mbtx + "\nMBTX\n"
)
lines = [
    {"action": "exec", "shell": write_tool, "timeout_s": 15},
    {"action": "exec", "shell": "limes-forge build my-tool", "timeout_s": 60},
    {"action": "exec", "shell": "limes-forge test my-tool", "timeout_s": 60},
    {"action": "done", "summary": "built and tested loop_tool"},
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    for line in lines:
        handle.write(json.dumps(line) + "\n")
PY

if (cd "$SESSION_A_WORK" && LIMES_HOME="$SESSION_A_HOME" LIMES_MOCK="$TMP/mock-a.txt" \
  LIMES_AGENT_COMPONENT="$AGENT" LIMES_ALLOW_SHELL=1 LIMES_ALLOW_FORGE=1 \
  "$LIMES_BIN" run --session session-a "build a tool named loop_tool") \
  >"$TMP/session-a.out" 2>"$TMP/session-a.err"; then
  ok "session A (shell on, forge granted) runs"
else
  note_fail "session A did not finish" "$TMP/session-a.err"
fi
MANIFEST="$SESSION_A_WORK/my-tool/dist/tool.manifest.json"
TRANSCRIPT_A="$SESSION_A_HOME/sessions/session-a/transcript.json"
check "session A reported its summary" "built and tested loop_tool" "$(cat "$TMP/session-a.out" 2>/dev/null || true)"
if [ -f "$MANIFEST" ] && [ -f "$SESSION_A_WORK/my-tool/dist/tool.wasm" ]; then
  ok "session A produced dist/tool.manifest.json and dist/tool.wasm"
else
  bad "session A did not produce the tool artifact"
fi
if [ -f "$MANIFEST" ]; then
  check "the built manifest names the artifact" "loop_tool" \
    "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("name",""))' "$MANIFEST")"
  check "the built manifest carries a 64-hex wasmSha256" "64" \
    "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("wasmSha256","")))' "$MANIFEST")"
  check "the built manifest carries a 64-hex sourceSha256" "64" \
    "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("sourceSha256","")))' "$MANIFEST")"
  check "the manifest wasmSha256 matches dist/tool.wasm" "yes" \
    "$(python3 - "$MANIFEST" "$SESSION_A_WORK/my-tool/dist/tool.wasm" <<'PY'
import hashlib, json, sys
manifest = json.load(open(sys.argv[1], encoding="utf-8"))
digest = hashlib.sha256(open(sys.argv[2], "rb").read()).hexdigest()
print("yes" if manifest.get("wasmSha256") == digest else "no")
PY
)"
fi
if [ -f "$TRANSCRIPT_A" ]; then
  if transcript_has "$TRANSCRIPT_A" "tool artifact test passed"; then
    ok "the transcript records the forge test result"
  else
    bad "the transcript lacks the forge test result"
  fi
  if transcript_has "$TRANSCRIPT_A" "my-tool/dist/tool.manifest.json"; then
    ok "the transcript records the forge build output"
  else
    bad "the transcript lacks the forge build output"
  fi
  if transcript_has "$TRANSCRIPT_A" "forge capability"; then
    bad "a forge-granted session was refused a forge command"
  else
    ok "a forge-granted session is not refused"
  fi
else
  bad "session A transcript is missing: $TRANSCRIPT_A"
fi

# ---------------------------------------------------------------------------
# 2. Forge refusal:
#    - shell on + LIMES_ALLOW_FORGE=0: other shell commands run, limes-forge does not;
#    - shell on + forge unset (legacy default): limes-forge runs;
#    - tool-first (LIMES_ALLOW_SHELL=0) + LIMES_ALLOW_FORGE=1: only limes-mcp runs.
# ---------------------------------------------------------------------------
python3 - "$TMP/mock-forge-denied.txt" <<'PY'
import json, sys
lines = [
    {"action": "exec", "shell": "printf shell-ok > shell-ran.txt", "timeout_s": 10},
    {"action": "exec", "shell": "limes-forge --help > forge-ran.txt", "timeout_s": 10},
    {"action": "done", "summary": "forge denied but shell worked"},
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    for line in lines:
        handle.write(json.dumps(line) + "\n")
PY
if (cd "$FORGE_DENIED_WORK" && LIMES_HOME="$FORGE_DENIED_HOME" LIMES_MOCK="$TMP/mock-forge-denied.txt" \
  LIMES_AGENT_COMPONENT="$AGENT" LIMES_ALLOW_SHELL=1 LIMES_ALLOW_FORGE=0 \
  "$LIMES_BIN" run --session forge-denied "run a forge command without the grant") \
  >"$TMP/forge-denied.out" 2>"$TMP/forge-denied.err"; then
  ok "the forge-denied session still finishes"
else
  note_fail "the forge-denied session failed" "$TMP/forge-denied.err"
fi
check "the forge-denied session reported its summary" "forge denied but shell worked" \
  "$(cat "$TMP/forge-denied.out" 2>/dev/null || true)"
if [ -f "$FORGE_DENIED_WORK/shell-ran.txt" ]; then
  ok "shell stays available when only the forge grant is withheld"
else
  bad "a non-forge shell command was refused when LIMES_ALLOW_FORGE=0"
fi
if [ ! -e "$FORGE_DENIED_WORK/forge-ran.txt" ]; then
  ok "a direct limes-forge command does not run when LIMES_ALLOW_FORGE=0"
else
  bad "a direct limes-forge command ran with LIMES_ALLOW_FORGE=0"
fi
TRANSCRIPT_DENIED="$FORGE_DENIED_HOME/sessions/forge-denied/transcript.json"
if [ -f "$TRANSCRIPT_DENIED" ]; then
  if transcript_has "$TRANSCRIPT_DENIED" "forge capability" && \
     transcript_has "$TRANSCRIPT_DENIED" "allow_forge" && \
     transcript_has "$TRANSCRIPT_DENIED" "launch"; then
    ok "the forge refusal reaches the model and names the grant"
  else
    bad "the forge refusal did not reach the model with the grant/launch wording"
  fi
else
  bad "the forge-denied transcript is missing: $TRANSCRIPT_DENIED"
fi

python3 - "$TMP/mock-forge-legacy.txt" <<'PY'
import json, sys
lines = [
    {"action": "exec", "shell": "limes-forge --help > forge-legacy.txt", "timeout_s": 10},
    {"action": "done", "summary": "legacy forge allowed"},
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    for line in lines:
        handle.write(json.dumps(line) + "\n")
PY
if (unset LIMES_ALLOW_FORGE; cd "$FORGE_LEGACY_WORK" && \
  LIMES_HOME="$FORGE_LEGACY_HOME" LIMES_MOCK="$TMP/mock-forge-legacy.txt" \
  LIMES_AGENT_COMPONENT="$AGENT" LIMES_ALLOW_SHELL=1 \
  "$LIMES_BIN" run --session forge-legacy "legacy forge default") \
  >"$TMP/forge-legacy.out" 2>"$TMP/forge-legacy.err"; then
  ok "a bare/legacy session (LIMES_ALLOW_FORGE unset) runs"
else
  note_fail "the legacy forge session failed" "$TMP/forge-legacy.err"
fi
if [ -s "$FORGE_LEGACY_WORK/forge-legacy.txt" ] && \
   grep -qF "limes-forge" "$FORGE_LEGACY_WORK/forge-legacy.txt" 2>/dev/null; then
  ok "a bare/legacy session keeps the historical forge default (allowed)"
else
  bad "the legacy forge default did not allow limes-forge"
fi

python3 - "$TMP/mock-tool-first-forge.txt" <<'PY'
import json, sys
lines = [
    {"action": "exec", "shell": "echo should-not-run > shell-ran.txt", "timeout_s": 10},
    {"action": "exec", "shell": "limes-forge --help > forge-ran.txt", "timeout_s": 10},
    {"action": "done", "summary": "tool-first refused arbitrary commands"},
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    for line in lines:
        handle.write(json.dumps(line) + "\n")
PY
if (cd "$TOOL_FIRST_WORK" && LIMES_HOME="$TOOL_FIRST_HOME" LIMES_MOCK="$TMP/mock-tool-first-forge.txt" \
  LIMES_AGENT_COMPONENT="$AGENT" LIMES_ALLOW_SHELL=0 LIMES_ALLOW_FORGE=1 \
  "$LIMES_BIN" run --session tool-first-forge "try arbitrary commands in tool-first mode") \
  >"$TMP/tool-first-forge.out" 2>"$TMP/tool-first-forge.err"; then
  ok "a tool-first session with LIMES_ALLOW_FORGE=1 still finishes"
else
  note_fail "the tool-first forge session failed" "$TMP/tool-first-forge.err"
fi
if [ ! -e "$TOOL_FIRST_WORK/shell-ran.txt" ] && [ ! -e "$TOOL_FIRST_WORK/forge-ran.txt" ]; then
  ok "tool-first refuses arbitrary shell commands even with the forge grant on"
else
  bad "tool-first ran an arbitrary command"
fi
TRANSCRIPT_TOOL_FIRST="$TOOL_FIRST_HOME/sessions/tool-first-forge/transcript.json"
if [ -f "$TRANSCRIPT_TOOL_FIRST" ]; then
  if transcript_has "$TRANSCRIPT_TOOL_FIRST" "shell is disabled for this session"; then
    ok "the tool-first refusal reaches the model"
  else
    bad "the tool-first refusal did not reach the model"
  fi
else
  bad "the tool-first transcript is missing: $TRANSCRIPT_TOOL_FIRST"
fi

# ---------------------------------------------------------------------------
# 3. Operator: register the built artifact, serve it, start console + gateway.
#    A second artifact (`world_tool`, served by the same toolhost) is built now so the
#    hot-add check later only has to register it.
# ---------------------------------------------------------------------------
cp -R "$ROOT/tests/fixtures/tool-world" "$TMP/hot-tool"
if "$FORGE" build "$TMP/hot-tool" >"$TMP/hot-build.out" 2>"$TMP/hot-build.err"; then
  ok "the second artifact for hot-add builds"
else
  note_fail "the hot-add artifact failed to build" "$TMP/hot-build.err"
fi
HOT_MANIFEST="$TMP/hot-tool/dist/tool.manifest.json"

TH_PORT=$(free_port)
C_PORT=$(free_port)
GW_PORT=$(free_port)
TOOLHOST_URL="http://127.0.0.1:$TH_PORT/mcp"
CONSOLE_API="http://127.0.0.1:$C_PORT"

# Register before the console starts, then repeat to prove idempotency.
if "$TOOLHOST" register "$MANIFEST" --registry "$REGISTRY" --url "$TOOLHOST_URL" \
  --session session-b >"$TMP/register1.out" 2>"$TMP/register1.err"; then
  ok "limes-toolhost register creates the registry entry"
else
  note_fail "limes-toolhost register failed" "$TMP/register1.err"
fi
REGISTRY_ONCE=$(cat "$REGISTRY" 2>/dev/null || true)
if "$TOOLHOST" register "$MANIFEST" --registry "$REGISTRY" --url "$TOOLHOST_URL" \
  --session session-b >"$TMP/register2.out" 2>"$TMP/register2.err"; then
  ok "limes-toolhost register can be re-run"
else
  note_fail "the second limes-toolhost register failed" "$TMP/register2.err"
fi
REGISTRY_TWICE=$(cat "$REGISTRY" 2>/dev/null || true)
if [ -n "$REGISTRY_ONCE" ] && [ "$REGISTRY_ONCE" = "$REGISTRY_TWICE" ]; then
  ok "register is idempotent (byte-identical registry)"
else
  bad "register changed the registry on a re-run"
fi
check "the registry entry names the artifact's server" "loop_tool" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["servers"][0]["name"])' "$REGISTRY" 2>/dev/null || true)"
check "the registry entry carries the toolhost URL" "$TOOLHOST_URL" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["servers"][0]["url"])' "$REGISTRY" 2>/dev/null || true)"
check "the registry entry is public (auth_header empty)" "" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["servers"][0]["auth_header"])' "$REGISTRY" 2>/dev/null || true)"
check "the registry allowlists session-b" '["loop_tool"]' \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d["sessions"]["session-b"]))' "$REGISTRY" 2>/dev/null || true)"
PRINTED=$("$TOOLHOST" register "$MANIFEST" --print --url "$TOOLHOST_URL" 2>"$TMP/print.err" || true)
case "$PRINTED" in
  *'"name": "loop_tool"'*'"visibility": "shared"'*'"url": "'"$TOOLHOST_URL"'"'*)
    ok "register --print prints the resulting server entry" ;;
  *) bad "register --print output did not carry the entry: $(cat "$TMP/print.err" 2>/dev/null)" ;;
esac
if [ "$(cat "$REGISTRY" 2>/dev/null || true)" = "$REGISTRY_TWICE" ]; then
  ok "register --print writes nothing"
else
  bad "register --print modified the registry file"
fi

LIMES_TOOLHOST_STATE="$TMP/toolhost-state.json" "$TOOLHOST" serve "$MANIFEST" "$HOT_MANIFEST" \
  --listen "127.0.0.1:$TH_PORT" >"$TMP/toolhost.out" 2>"$TMP/toolhost.err" &
TH_PID=$!

LIMES_HOME="$CONSOLE_HOME" \
LIMES_CONSOLE_TOKEN=operator-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$C_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_CONFIG_FILE="$REGISTRY" \
LIMES_MCP_SECRETS_DIR="" \
LIMES_MCP_INTERNAL_TOKEN=service-token \
  "$CONSOLE" serve >"$TMP/console.out" 2>"$TMP/console.err" &
CONSOLE_PID=$!

require_ready "http://127.0.0.1:$TH_PORT/health" "toolhost serves the artifacts" "$TMP/toolhost.err" || exit 1
require_ready "$CONSOLE_API/api/health" "console starts with the operator registry" "$TMP/console.err" || exit 1

LIMES_API_KEY=dummy \
LIMES_GATEWAY_LISTEN="127.0.0.1:$GW_PORT" \
LIMES_MCP_SESSION_TOKEN=loop-token \
LIMES_CONSOLE_INTERNAL_URL="http://127.0.0.1:$C_PORT" \
LIMES_CONSOLE_INTERNAL_TOKEN=service-token \
LIMES_SESSION_ID=session-b \
LIMES_AUDIT_FILE="$LEDGER" \
  "$GATEWAY" >"$TMP/gateway.out" 2>"$TMP/gateway.err" &
GW_PID=$!
require_ready "http://127.0.0.1:$GW_PORT/health" "gateway starts for session-b" "$TMP/gateway.err" || exit 1

TOOLS_BODY="$TMP/tools-before.json"
TOOLS_CODE=$(curl -sS -o "$TOOLS_BODY" -w '%{http_code}' \
  -H 'Authorization: Bearer operator-token' "$CONSOLE_API/api/tools" || true)
check "GET /api/tools returns 200 with the operator token" "200" "$TOOLS_CODE"
check "GET /api/tools lists the artifact built in session A" "loop_tool" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d.get("tools") or [{}]; print(t[0].get("name",""))' "$TOOLS_BODY" 2>/dev/null || true)"
MANIFEST_WASM=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["wasmSha256"])' "$MANIFEST")
check "GET /api/tools carries the manifest wasmSha256" "$MANIFEST_WASM" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d.get("tools") or [{}]; print(t[0].get("wasmSha256",""))' "$TOOLS_BODY" 2>/dev/null || true)"
check "GET /api/tools reports the owning server" "loop_tool" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d.get("tools") or [{}]; print(t[0].get("server",""))' "$TOOLS_BODY" 2>/dev/null || true)"
check "GET /api/tools reports the session allowlist" '["session-b"]' \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d.get("tools") or [{}]; print(json.dumps(t[0].get("allowedSessions")))' "$TOOLS_BODY" 2>/dev/null || true)"

CATALOG="$CONSOLE_HOME/mcp/catalog.json"
if [ -f "$CATALOG" ] && catalog_has "$CATALOG" loop_tool; then
  ok "the console wrote <home>/mcp/catalog.json with the tool"
else
  bad "the console did not write a catalog containing loop_tool: $CATALOG"
fi

# ---------------------------------------------------------------------------
# 4. Hot-add while the console runs: a second artifact and a second session.
# ---------------------------------------------------------------------------
lease_code() { # session server
  curl -sS -o "$TMP/lease.json" -w '%{http_code}' -X POST \
    -H 'Authorization: Bearer service-token' -H 'content-type: application/json' \
    --data "{\"session_id\":\"$1\",\"server\":\"$2\"}" \
    "$CONSOLE_API/internal/mcp/lease" || true
}
check "before hot-add, the console refuses a lease for the unregistered artifact" "403" \
  "$(lease_code session-b world_tool)"
check "before hot-add, the console lists exactly one tool" "1" \
  "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("tools",[])))' "$TOOLS_BODY" 2>/dev/null || true)"

if "$TOOLHOST" register "$MANIFEST" "$HOT_MANIFEST" --registry "$REGISTRY" \
  --url "$TOOLHOST_URL" --session session-b --session session-c \
  >"$TMP/hot-add.out" 2>"$TMP/hot-add.err"; then
  ok "operator registers a second artifact and session while the console runs"
else
  note_fail "the hot-add register command failed" "$TMP/hot-add.err"
fi
if kill -0 "$CONSOLE_PID" 2>/dev/null; then
  ok "the console is still the same running process"
else
  bad "the console process exited during hot-add"
fi
if [ -f "$REGISTRY" ]; then
  check "the registry now holds both artifacts" "loop_tool,world_tool" \
    "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(",".join(s.get("name","") for s in d.get("servers",[])))' "$REGISTRY" 2>/dev/null || true)"
  check "hot-add adds both servers to the new session's allowlist" '["loop_tool","world_tool"]' \
    "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d["sessions"]["session-c"], separators=(",", ":")))' "$REGISTRY" 2>/dev/null || true)"
fi

TOOLS_AFTER="$TMP/tools-after.json"
TOOLS_AFTER_CODE=$(curl -sS -o "$TOOLS_AFTER" -w '%{http_code}' \
  -H 'Authorization: Bearer operator-token' "$CONSOLE_API/api/tools" || true)
check "GET /api/tools still returns 200 after hot-add" "200" "$TOOLS_AFTER_CODE"
check "the second artifact is visible without a console restart" "loop_tool,world_tool" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(",".join(t.get("name","") for t in d.get("tools",[])))' "$TOOLS_AFTER" 2>/dev/null || true)"
check "hot-add updates the existing artifact's allowedSessions" '["session-b","session-c"]' \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); t=next((t for t in d.get("tools",[]) if t.get("name")=="loop_tool"), {}); print(json.dumps(t.get("allowedSessions"), separators=(",", ":")))' "$TOOLS_AFTER" 2>/dev/null || true)"
if [ -f "$CATALOG" ] && catalog_has "$CATALOG" world_tool; then
  ok "the catalog is rewritten with the hot-added tool"
else
  bad "the catalog was not rewritten with world_tool"
fi
check "after hot-add, the console leases the new artifact for session-b" "200" \
  "$(lease_code session-b world_tool)"
check "after hot-add, the console leases the existing artifact for the new session-c" "200" \
  "$(lease_code session-c loop_tool)"

# ---------------------------------------------------------------------------
# 5. Session B — tool-first: the catalog comes from the console home, the call goes
#    through the gateway and the console lease, and arbitrary shell is refused.
# ---------------------------------------------------------------------------
python3 - "$TMP/mock-b.txt" <<'PY'
import json, sys
lines = [
    {"action": "exec", "shell": "limes-mcp list", "timeout_s": 20},
    {"action": "exec", "shell": "limes-mcp call loop_tool loop_tool '{\"text\":\"x\"}'", "timeout_s": 30},
    {"action": "exec", "shell": "echo should-not-run > should-not-run.txt", "timeout_s": 10},
    {"action": "done", "summary": "called loop_tool through the gateway"},
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    for line in lines:
        handle.write(json.dumps(line) + "\n")
PY
if (cd "$SESSION_B_WORK" && LIMES_HOME="$SESSION_B_HOME" LIMES_MOCK="$TMP/mock-b.txt" \
  LIMES_AGENT_COMPONENT="$AGENT" LIMES_ALLOW_SHELL=0 LIMES_ALLOW_FORGE=0 \
  LIMES_MCP_CATALOG="$CATALOG" LIMES_GATEWAY_PORT="$GW_PORT" \
  LIMES_MCP_SESSION_TOKEN=loop-token \
  "$LIMES_BIN" run --session session-b "reuse loop_tool") \
  >"$TMP/session-b.out" 2>"$TMP/session-b.err"; then
  ok "session B (tool-first) runs"
else
  note_fail "session B failed" "$TMP/session-b.err"
fi
check "session B reported its summary" "called loop_tool through the gateway" \
  "$(cat "$TMP/session-b.out" 2>/dev/null || true)"

TRANSCRIPT_B="$SESSION_B_HOME/sessions/session-b/transcript.json"
if [ -f "$TRANSCRIPT_B" ]; then
  if transcript_has "$TRANSCRIPT_B" "loop_tool" && transcript_has "$TRANSCRIPT_B" "$TOOLHOST_URL"; then
    ok "limes-mcp list saw the catalog entry from the console home"
  else
    bad "the transcript does not show limes-mcp list discovering loop_tool from the catalog"
  fi
  if transcript_has "$TRANSCRIPT_B" "tool-loop-ok"; then
    ok "the tool result reaches the transcript"
  else
    bad "the tool result is missing from the transcript"
  fi
  if transcript_has "$TRANSCRIPT_B" "shell is disabled for this session"; then
    ok "the tool-first refusal reaches the model"
  else
    bad "the tool-first refusal is missing from the transcript"
  fi
else
  bad "session B transcript is missing: $TRANSCRIPT_B"
fi
if [ ! -e "$SESSION_B_WORK/should-not-run.txt" ]; then
  ok "the tool-first arbitrary command did not run"
else
  bad "the tool-first arbitrary command ran"
fi

if [ -f "$LEDGER" ] && grep -qF 'mcp:loop_tool/loop_tool' "$LEDGER"; then
  ok "the gateway ledger records the mcp:loop_tool/loop_tool line"
else
  bad "the gateway ledger has no mcp:loop_tool/loop_tool line: $(cat "$LEDGER" 2>/dev/null || true)"
fi
EXEC_B="$SESSION_B_HOME/sessions/session-b/exec.jsonl"
if [ -f "$EXEC_B" ]; then
  if grep -qF 'limes-mcp list' "$EXEC_B" && grep -qF 'limes-mcp call loop_tool loop_tool' "$EXEC_B"; then
    ok "the session B exec record has rows for the bridge commands"
  else
    bad "the session B exec record lacks the limes-mcp rows"
  fi
  if grep -qF 'should-not-run' "$EXEC_B"; then
    bad "the refused arbitrary command was recorded as executed"
  else
    ok "the refused arbitrary command has no exec row"
  fi
else
  bad "session B exec record is missing: $EXEC_B"
fi
check "session B's session record is done" "done" \
  "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "$SESSION_B_HOME/sessions/session-b/meta.json" 2>/dev/null || true)"

# A hot-added tool is callable through the same gateway lease after the reload.
hot_call=$(LIMES_MCP_CATALOG="$CATALOG" LIMES_GATEWAY_PORT="$GW_PORT" \
  LIMES_MCP_SESSION_TOKEN=loop-token "$MCP" call world_tool world_tool '{}' 2>"$TMP/hot-call.err" || true)
case "$hot_call" in
  *'world from toolhost'*) ok "the hot-added world_tool is callable through the gateway" ;;
  *) bad "the hot-added world_tool call failed: $(cat "$TMP/hot-call.err" 2>/dev/null)" ;;
esac

if [ "$fails" -eq 0 ]; then
  echo "all tool loop checks passed"
else
  echo "$fails tool loop check(s) failed" >&2
  exit 1
fi
