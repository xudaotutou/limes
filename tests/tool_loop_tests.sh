#!/bin/sh
# The Wasm tools closed loop, end to end:
#   session A (shell on, forge granted) builds and tests a tool;
#   the operator registers it and serves it with toolhost + console + gateway;
#   session B (tool-first) discovers and calls it through the console lease;
#   registering another tool/session while the console runs is picked up without a restart;
#   and a direct `limes-forge` command is refused when the forge grant is off.
#
# Phase 1 tool sedimentation (ADR 0033) extends the same loop:
#   * a model-proposed pure-compute tool goes `limes-mcp → gateway → limes_control/tool.propose`
#     on the console, auto-activates at session scope, materializes under
#     <home>/tools/active/<name>/, appears in that session's catalog as `limes_tool_<name>`
#     and is callable through `limes-mcp → gateway → toolhost serve --tools-dir`;
#   * a capability-requesting tool stays pending (a fact, not in catalog/lease) until the
#     operator grants capabilities; grant → active/callable, reject/revoke paths;
#   * session scope stays hidden from another session's catalog/lease; the operator policy
#     LIMES_TOOL_AUTO_GLOBAL=1 makes pure-compute tools shared;
#   * LIMES_TOOLHOST_URL unset leaves active DB tools recorded but unserved (`served:false`);
#     a reserved or unusable operator registry keeps the last good state; DB v4 rows/events,
#     artifact modes and the gateway ledger are checked. No DB in the toolhost, no secrets.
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
DIR_TH_PID=
DIR_TH_PID2=
GLOBAL_CONSOLE_PID=
GLOBAL_GW_PID=
EDGE_CONSOLE_PID=
OFF_CONSOLE_PID=
RESERVED_CONSOLE_PID=
cleanup() {
  for pid in ${TH_PID:-} ${CONSOLE_PID:-} ${GW_PID:-} ${DIR_TH_PID:-} ${DIR_TH_PID2:-} \
             ${GLOBAL_CONSOLE_PID:-} ${GLOBAL_GW_PID:-} ${EDGE_CONSOLE_PID:-} ${OFF_CONSOLE_PID:-} ${RESERVED_CONSOLE_PID:-}; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
  for pid in ${TH_PID:-} ${CONSOLE_PID:-} ${GW_PID:-} ${DIR_TH_PID:-} ${DIR_TH_PID2:-} \
             ${GLOBAL_CONSOLE_PID:-} ${GLOBAL_GW_PID:-} ${EDGE_CONSOLE_PID:-} ${OFF_CONSOLE_PID:-} ${RESERVED_CONSOLE_PID:-}; do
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

# Print one dotted field from a JSON file (booleans as true/false, objects/arrays compact).
pyfield() { # file dotted.path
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

# Does the value match the Python regex? Prints "yes" or "no".
matches() { # value regex
  python3 -c 'import re,sys; print("yes" if re.fullmatch(sys.argv[2], sys.argv[1]) else "no")' "$1" "$2"
}

# Extract the JSON text carried in an MCP tools/call result (`content[0].text`) into a file.
extract_mcp_text() { # response-json out-json
  python3 - "$1" "$2" <<'PY'
import json
import sys
try:
    env = json.load(open(sys.argv[1], encoding="utf-8"))
    text = env["result"]["content"][0]["text"]
    inner = json.loads(text)
except Exception as exc:
    print("could not parse MCP result from %s: %s" % (sys.argv[1], exc), file=sys.stderr)
    sys.exit(1)
json.dump(inner, open(sys.argv[2], "w", encoding="utf-8"))
PY
}

# Run a Python assertion helper, printing its ok/FAIL lines and counting failures.
tools_check() {
  tools_rc=0
  tools_out=$(python3 "$TMP/tools_assert.py" "$@" 2>&1) || tools_rc=$?
  printf '%s\n' "$tools_out"
  tools_n=$(printf '%s\n' "$tools_out" | grep -c '^FAIL ' || true)
  fails=$((fails + tools_n))
  if [ "$tools_rc" -ne 0 ] && [ "$tools_n" -eq 0 ]; then
    bad "tools_assert.py $1 failed ($tools_rc)"
  fi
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
GLOBAL_HOME="$TMP/global-console-home"
GLOBAL_REGISTRY="$TMP/global-registry.json"
GLOBAL_LEDGER="$TMP/global-ledger.jsonl"
EDGE_HOME="$TMP/edge-console-home"
EDGE_REGISTRY="$TMP/edge-registry.json"
RESERVED_HOME="$TMP/reserved-console-home"
RESERVED_REGISTRY="$TMP/reserved-registry.json"
mkdir -p "$SESSION_A_HOME" "$SESSION_A_WORK" "$SESSION_B_HOME" "$SESSION_B_WORK" \
  "$FORGE_DENIED_HOME" "$FORGE_DENIED_WORK" "$FORGE_LEGACY_HOME" "$FORGE_LEGACY_WORK" \
  "$TOOL_FIRST_HOME" "$TOOL_FIRST_WORK" "$CONSOLE_HOME" "$GLOBAL_HOME" "$EDGE_HOME" "$RESERVED_HOME"
printf '{"servers":[],"sessions":{}}\n' > "$GLOBAL_REGISTRY"
printf '{"servers":[],"sessions":{}}\n' > "$EDGE_REGISTRY"
printf '{"servers":[{"name":"limes_control","url":"http://127.0.0.1:1/mcp","auth_header":"","tools":[{"name":"x","description":"x","inputSchema":{"type":"object"}}]}],"sessions":{}}\n' > "$RESERVED_REGISTRY"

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
DIR_TH_PORT=$(free_port)
TOOLHOST_URL="http://127.0.0.1:$TH_PORT/mcp"
CONSOLE_API="http://127.0.0.1:$C_PORT"
CONSOLE_TOOLHOST_URL="http://127.0.0.1:$DIR_TH_PORT"
TOOLS_ACTIVE="$CONSOLE_HOME/tools/active"

# ---------------------------------------------------------------------------
# 3a. Phase 1 tool-sedimentation fixtures (ADR 0033), before the console starts.
#
# The console validates a proposal from `<home>/ephemeral/<session>/work/<manifest_path>`
# and requires `<home>/sessions/<session>` to exist. The main console's caller/proposer is
# `session-b` (the same session id the gateway leases with), so its work copy holds the
# artifacts derived from the forge-built loop_tool: pure-compute (auto-activates at session
# scope), two capability-bearing ones (pending; one granted, one rejected) and an invalid
# digest (JSON-RPC error, no DB rows). A second candidate is used for the no-toolhost-url
# console, and another for the shared auto-global console.
# ---------------------------------------------------------------------------
mkdir -p "$TOOLS_ACTIVE" "$CONSOLE_HOME/sessions/session-b" "$CONSOLE_HOME/sessions/session-c" \
  "$CONSOLE_HOME/sessions/session-other" "$CONSOLE_HOME/sessions/session-d" \
  "$CONSOLE_HOME/ephemeral/session-b/work/proposed" \
  "$CONSOLE_HOME/ephemeral/session-b/work/needs-grant" \
  "$CONSOLE_HOME/ephemeral/session-b/work/rejected" \
  "$CONSOLE_HOME/ephemeral/session-b/work/invalid" \
  "$CONSOLE_HOME/ephemeral/session-b/work/escape" \
  "$GLOBAL_HOME/sessions/session-global" "$GLOBAL_HOME/sessions/session-global-caller" \
  "$GLOBAL_HOME/ephemeral/session-global/work/shared-auto" "$GLOBAL_HOME/tools/active" \
  "$EDGE_HOME/sessions/session-edge" "$EDGE_HOME/ephemeral/session-edge/work/unserved"
python3 - "$MANIFEST" "$CONSOLE_HOME/ephemeral/session-b/work" \
  "$GLOBAL_HOME/ephemeral/session-global/work" "$EDGE_HOME/ephemeral/session-edge/work" <<'PY'
import json
import os
import shutil
import sys

manifest_path, work, global_work, edge_work = sys.argv[1:5]
base = json.load(open(manifest_path, encoding="utf-8"))
wasm = os.path.join(os.path.dirname(manifest_path), base["entry"])
assert os.path.isfile(wasm), wasm
assert base["entry"] == "tool.wasm", base["entry"]


def write_variant(root, sub, name, description, permissions=None, corrupt_sha=False):
    target = os.path.join(root, sub)
    os.makedirs(target, exist_ok=True)
    manifest = json.loads(json.dumps(base))
    manifest["name"] = name
    manifest["description"] = description
    manifest["version"] = "0.1.0"
    if permissions is not None:
        manifest["permissions"] = permissions
    if corrupt_sha:
        manifest["wasmSha256"] = "0" * 64
    with open(os.path.join(target, "tool.manifest.json"), "w", encoding="utf-8") as handle:
        json.dump(manifest, handle, indent=2)
        handle.write("\n")
    shutil.copyfile(wasm, os.path.join(target, "tool.wasm"))


# The pure-compute proposals use the permissions exactly as `limes-forge` built them (the
# full empty fs/net/env/process object); capability-bearing ones request fs.read and keep
# the rest empty. `permissions_empty` treats both the forge-shaped empties and `{}` as empty,
# while any non-empty or unknown capability stays grant-bound.
PURE = None
GRANT = {"fs": {"read": ["/etc/hosts"], "write": []}}

# Main console: pure compute.
write_variant(work, "proposed", "proposed_tool", "A pure-compute tool proposed from session-b", PURE)
# Main console: capability-bearing tools.
write_variant(work, "needs-grant", "needs_grant_tool",
              "A tool requesting fs read that needs an operator capability grant", GRANT)
write_variant(work, "rejected", "rejected_tool",
              "A capability-bearing tool the operator rejects", GRANT)
# Main console: invalid digest -> JSON-RPC error + tool_propose_denied, no rows.
write_variant(work, "invalid", "invalid_tool", "A tool whose wasm digest does not match", PURE, corrupt_sha=True)
# Main console: path traversal manifest_path must be refused (manifest lives outside work).
# (Nothing is written for escape/; the path points into the session record instead.)
# Shared auto-global console: pure compute.
write_variant(global_work, "shared-auto", "shared_auto_tool",
              "A pure-compute tool auto-activated shared under LIMES_TOOL_AUTO_GLOBAL=1", PURE)
# No-toolhost-url console: pure compute.
write_variant(edge_work, "unserved", "unserved_tool",
              "A pure-compute tool active in the DB but not served without LIMES_TOOLHOST_URL", PURE)
PY
# A manifest outside the work copy (in the session record) is used for the traversal check.
mkdir -p "$CONSOLE_HOME/ephemeral/session-b/escape-outside"
cp "$CONSOLE_HOME/ephemeral/session-b/work/invalid/tool.manifest.json" "$CONSOLE_HOME/ephemeral/session-b/escape-outside/tool.manifest.json"
cp "$CONSOLE_HOME/ephemeral/session-b/work/invalid/tool.wasm" "$CONSOLE_HOME/ephemeral/session-b/escape-outside/tool.wasm"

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
# Phase 1: a second, directory-mode toolhost serves the console-materialized active set at
# /mcp/<name> and hot-reloads the directory; the console only records/leases its URL.
LIMES_TOOLHOST_STATE="$TMP/toolhost-dir-state.json" "$TOOLHOST" serve --tools-dir "$TOOLS_ACTIVE" \
  --listen "127.0.0.1:$DIR_TH_PORT" >"$TMP/toolhost-dir.out" 2>"$TMP/toolhost-dir.err" &
DIR_TH_PID=$!

LIMES_HOME="$CONSOLE_HOME" \
LIMES_CONSOLE_TOKEN=operator-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$C_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_CONFIG_FILE="$REGISTRY" \
LIMES_MCP_SECRETS_DIR="" \
LIMES_MCP_INTERNAL_TOKEN=service-token \
LIMES_LAUNCHER_MCP_INTERNAL_URL="$CONSOLE_API" \
LIMES_TOOLHOST_URL="$CONSOLE_TOOLHOST_URL" \
  "$CONSOLE" serve >"$TMP/console.out" 2>"$TMP/console.err" &
CONSOLE_PID=$!

require_ready "http://127.0.0.1:$TH_PORT/health" "toolhost serves the artifacts" "$TMP/toolhost.err" || exit 1
require_ready "http://127.0.0.1:$DIR_TH_PORT/health" "toolhost serves the active tools directory" "$TMP/toolhost-dir.err" || exit 1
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
# Ask the console for a session's MCP policy; this also (re)writes its per-session catalog.
refresh_policy() { # session
  curl -sS -o "$TMP/policy-$1.json" -w '%{http_code}' -X POST \
    -H 'Authorization: Bearer service-token' -H 'content-type: application/json' \
    --data "{\"session_id\":\"$1\"}" "$CONSOLE_API/internal/mcp/policy" || true
}
catalog_for() { printf '%s/mcp/catalogs/%s.json' "$CONSOLE_HOME" "$1"; }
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

# ===========================================================================
# 6. Phase 1 tool sedimentation (ADR 0033): model proposes, operator grants
#    capabilities, the operator-provisioned toolhost serves the materialized
#    active directory. The console never starts the toolhost; the toolhost
#    never reads console.db.
# ===========================================================================
echo "== Phase 1: model-proposed tools, capability grants, operator toolhost =="
cat > "$TMP/tools_assert.py" <<'PYEOF'
import hashlib
import json
import os
import sqlite3
import stat
import sys

fails = 0


def ok(label):
    print("ok   " + label)


def bad(label, detail=""):
    global fails
    fails += 1
    print("FAIL " + label + (": " + str(detail) if detail else ""))


def check(label, actual, wanted):
    if actual == wanted:
        ok(label)
    else:
        bad(label, "expected [%r] got [%r]" % (wanted, actual))


def check_true(label, cond, detail=""):
    if cond:
        ok(label)
    else:
        bad(label, detail)


def file_mode(path):
    try:
        return oct(stat.S_IMODE(os.stat(path).st_mode))
    except OSError:
        return "missing"


def permissions_empty_obj(value):
    """Same shape rule as the launcher: every capability leaf is an empty array/object,
    false/None; any other value (or unknown non-empty key) is a requested capability."""
    if value is None or value is False:
        return True
    if isinstance(value, list):
        return len(value) == 0
    if isinstance(value, dict):
        return all(permissions_empty_obj(v) for v in value.values())
    return False


def is_hex(value, length):
    return isinstance(value, str) and len(value) == length and all(c in "0123456789abcdef" for c in value)


def read_json(path):
    try:
        return json.load(open(path, encoding="utf-8"))
    except Exception:
        return None


def read_bytes(path):
    try:
        return open(path, "rb").read()
    except OSError:
        return None


def db_open(path):
    conn = sqlite3.connect("file:" + path + "?mode=ro", uri=True, timeout=5.0)
    conn.execute("PRAGMA busy_timeout = 5000")
    return conn


TOOL_COLS = ("id", "name", "version", "description", "manifest_json", "manifest_sha256",
             "wasm_sha256", "entry", "requested_permissions", "status", "scope", "session_id",
             "created_by", "created_at", "activated_at", "revoked_at")


def tool_row(conn, tool_id):
    row = conn.execute("SELECT " + ",".join(TOOL_COLS) + " FROM tools WHERE id = ?", (tool_id,)).fetchone()
    return dict(zip(TOOL_COLS, row)) if row else None


def build_row(conn, tool_id):
    cols = ("artifact_dir", "session_id", "source_sha256", "wasm_sha256", "validation_status")
    row = conn.execute("SELECT " + ",".join(cols) + " FROM tool_builds WHERE tool_id = ? ORDER BY rowid", (tool_id,)).fetchone()
    return dict(zip(cols, row)) if row else None


def grant_row(conn, tool_id):
    cols = ("capabilities_json", "granted_by", "grant_kind", "scope", "revoked_at")
    row = conn.execute("SELECT " + ",".join(cols) + " FROM capability_grants WHERE tool_id = ? ORDER BY rowid", (tool_id,)).fetchone()
    return dict(zip(cols, row)) if row else None


def events_for(conn, tool_id):
    return conn.execute(
        "SELECT actor, action, session_id, detail_json FROM control_events WHERE tool_id = ? ORDER BY seq",
        (tool_id,)).fetchall()


def active_dir(home, name):
    return os.path.join(home, "tools", "active", name)


def candidate_dir(home, tool_id):
    return os.path.join(home, "tools", "candidates", tool_id)


def check_active_files(label, home, name, wasm_sha=None):
    """The materialized active directory: manifest + plain entry, 0755 dirs / 0644 files."""
    d = active_dir(home, name)
    manifest_path = os.path.join(d, "tool.manifest.json")
    wasm_path = os.path.join(d, "tool.wasm")
    manifest = read_json(manifest_path)
    check(label + ": active dir has tool.manifest.json + tool.wasm", (os.path.isfile(manifest_path), os.path.isfile(wasm_path)), (True, True))
    check(label + ": active manifest name/entry", ((manifest or {}).get("name"), (manifest or {}).get("entry")), (name, "tool.wasm"))
    check(label + ": active dir mode is 0755", file_mode(d), "0o755")
    check(label + ": active manifest and wasm are 0644", (file_mode(manifest_path), file_mode(wasm_path)), ("0o644", "0o644"))
    check_true(label + ": active manifest wasmSha256 is 64-hex", is_hex((manifest or {}).get("wasmSha256"), 64), (manifest or {}).get("wasmSha256"))
    check(label + ": active wasm bytes hash to the manifest wasmSha256",
          hashlib.sha256(read_bytes(wasm_path) or b"").hexdigest(), (manifest or {}).get("wasmSha256"))
    if wasm_sha is not None:
        check(label + ": active manifest wasmSha256 is the built artifact's", (manifest or {}).get("wasmSha256"), wasm_sha)


def mode_auto(home, db, tool_id, wasm_src):
    """Pure-compute proposal auto-activated at session scope: DB rows, events, files."""
    conn = db_open(db)
    try:
        check("auto: schema user_version is 4", conn.execute("PRAGMA user_version").fetchone()[0], 4)
        row = tool_row(conn, tool_id)
        check_true("auto: tools row exists", row is not None, "missing " + tool_id)
        if row:
            check("auto: status/scope/session", (row["status"], row["scope"], row["session_id"]), ("active", "session", "session-b"))
            check("auto: name/version/entry/created_by", (row["name"], row["version"], row["entry"], row["created_by"]),
                  ("proposed_tool", "0.1.0", "tool.wasm", "session:session-b"))
            try:
                req = json.loads(row["requested_permissions"])
            except Exception:
                req = None
            check_true("auto: requested_permissions is an empty permission object", permissions_empty_obj(req), row["requested_permissions"])
            check_true("auto: timestamps (created/activated, not revoked)",
                        isinstance(row["created_at"], int) and row["created_at"] > 0
                        and isinstance(row["activated_at"], int) and row["activated_at"] >= row["created_at"]
                        and row["revoked_at"] is None,
                        "created=%r activated=%r revoked=%r" % (row["created_at"], row["activated_at"], row["revoked_at"]))
            check_true("auto: manifest/wasm digests are 64-hex", is_hex(row["manifest_sha256"], 64) and is_hex(row["wasm_sha256"], 64),
                        (row["manifest_sha256"], row["wasm_sha256"]))
        build = build_row(conn, tool_id)
        check_true("auto: tool_builds row exists and is valid", build is not None and build["validation_status"] == "valid", build)
        if build:
            check("auto: build artifact_dir/session", (build["artifact_dir"], build["session_id"]), ("candidates/" + tool_id, "session-b"))
        grant = grant_row(conn, tool_id)
        check_true("auto: capability grant is auto, empty permissions, session scope, not revoked",
                    grant is not None and grant["grant_kind"] == "auto" and grant["granted_by"] == "auto"
                    and grant["scope"] == "session" and grant["revoked_at"] is None,
                    grant)
        events = events_for(conn, tool_id)
        check_true("auto: control_events has tool_proposed (actor session:session-b) then tool_activated (auto policy)",
                    any(e[0] == "session:session-b" and e[1] == "tool_proposed" for e in events)
                    and any(e[1] == "tool_activated" and e[0] in ("auto", "session:session-b") for e in events),
                    events)
        check("auto: no new console_audit tool_* action rows (audit actions stay separate)",
              conn.execute("SELECT COUNT(*) FROM console_audit WHERE action LIKE 'tool_%'").fetchone()[0], 0)
    finally:
        conn.close()
    cdir = candidate_dir(home, tool_id)
    check("auto: candidate dir holds manifest + wasm", (os.path.isfile(os.path.join(cdir, "tool.manifest.json")), os.path.isfile(os.path.join(cdir, "tool.wasm"))), (True, True))
    check("auto: candidate dir mode is 0755", file_mode(cdir), "0o755")
    check("auto: candidate files are 0644", (file_mode(os.path.join(cdir, "tool.manifest.json")), file_mode(os.path.join(cdir, "tool.wasm"))), ("0o644", "0o644"))
    check("auto: candidate wasm bytes match the built artifact", read_bytes(os.path.join(cdir, "tool.wasm")), read_bytes(wasm_src))
    built_sha = hashlib.sha256(read_bytes(wasm_src) or b"").hexdigest()
    check_active_files("auto", home, "proposed_tool", built_sha)


def mode_pending(home, db, tool_id):
    """Capability-bearing proposal: pending, candidate only, no active dir, no grant."""
    conn = db_open(db)
    try:
        row = tool_row(conn, tool_id)
        check_true("pending: tools row exists", row is not None, "missing " + tool_id)
        if row:
            check("pending: status/scope/session", (row["status"], row["scope"], row["session_id"]), ("pending", "session", "session-b"))
            check("pending: name", row["name"], "needs_grant_tool")
            check_true("pending: no activated/revoked timestamp", row["activated_at"] is None and row["revoked_at"] is None,
                        (row["activated_at"], row["revoked_at"]))
            check_true("pending: requested_permissions records fs.read /etc/hosts",
                        "fs" in row["requested_permissions"] and "/etc/hosts" in row["requested_permissions"],
                        row["requested_permissions"])
        check("pending: no capability grant yet", grant_row(conn, tool_id), None)
        events = events_for(conn, tool_id)
        check_true("pending: control_events has tool_proposed and no tool_activated/granted",
                    any(e[1] == "tool_proposed" and e[0] == "session:session-b" for e in events)
                    and not any(e[1] in ("tool_activated", "tool_granted") for e in events),
                    events)
    finally:
        conn.close()
    check_true("pending: candidate dir exists", os.path.isdir(candidate_dir(home, tool_id)))
    check("pending: no active directory", os.path.exists(active_dir(home, "needs_grant_tool")), False)


def mode_granted(home, db, tool_id):
    """Operator grant: active/session scope, operator grant, events, active files."""
    conn = db_open(db)
    try:
        row = tool_row(conn, tool_id)
        check_true("granted: tools row exists", row is not None, "missing " + tool_id)
        if row:
            check("granted: status/scope/session", (row["status"], row["scope"], row["session_id"]), ("active", "session", "session-b"))
            check_true("granted: activated_at set, revoked_at null", isinstance(row["activated_at"], int) and row["revoked_at"] is None,
                        (row["activated_at"], row["revoked_at"]))
        grant = grant_row(conn, tool_id)
        check_true("granted: operator grant row (granted_by operator, grant_kind operator, session, not revoked)",
                    grant is not None and grant["grant_kind"] == "operator" and grant["granted_by"] == "operator"
                    and grant["scope"] == "session" and grant["revoked_at"] is None,
                    grant)
        if grant and row:
            try:
                same = json.loads(grant["capabilities_json"]) == json.loads(row["requested_permissions"])
            except Exception:
                same = False
            check_true("granted: grant capabilities = requested permissions", same,
                       (grant["capabilities_json"], row["requested_permissions"]))
        events = events_for(conn, tool_id)
        check_true("granted: control_events has tool_granted + tool_activated (operator)",
                    any(e[1] == "tool_granted" and e[0] == "operator" for e in events)
                    and any(e[1] == "tool_activated" and e[0] == "operator" for e in events),
                    events)
    finally:
        conn.close()
    check_active_files("granted", home, "needs_grant_tool", None)


def mode_rejected(home, db, tool_id):
    conn = db_open(db)
    try:
        row = tool_row(conn, tool_id)
        check_true("rejected: tools row exists", row is not None, "missing " + tool_id)
        if row:
            check("rejected: status/scope/session", (row["status"], row["scope"], row["session_id"]), ("rejected", "session", "session-b"))
            check_true("rejected: never activated/revoked", row["activated_at"] is None and row["revoked_at"] is None,
                        (row["activated_at"], row["revoked_at"]))
        check("rejected: no capability grant", grant_row(conn, tool_id), None)
        events = events_for(conn, tool_id)
        check_true("rejected: control_events has tool_rejected (operator)",
                    any(e[1] == "tool_rejected" and e[0] == "operator" for e in events), events)
    finally:
        conn.close()
    check_true("rejected: candidate dir kept as proposal history", os.path.isdir(candidate_dir(home, tool_id)))
    check("rejected: no active directory", os.path.exists(active_dir(home, "rejected_tool")), False)


def mode_revoked(home, db, tool_id):
    conn = db_open(db)
    try:
        row = tool_row(conn, tool_id)
        check_true("revoked: tools row exists", row is not None, "missing " + tool_id)
        if row:
            check("revoked: status/scope/session", (row["status"], row["scope"], row["session_id"]), ("revoked", "session", "session-b"))
            check_true("revoked: revoked_at set", isinstance(row["revoked_at"], int), row["revoked_at"])
        grant = grant_row(conn, tool_id)
        check_true("revoked: grant row revoked", grant is not None and isinstance(grant["revoked_at"], int), grant)
        events = events_for(conn, tool_id)
        check_true("revoked: control_events has tool_revoked (operator)",
                    any(e[1] == "tool_revoked" and e[0] == "operator" for e in events), events)
    finally:
        conn.close()
    check("revoked: active directory removed", os.path.exists(active_dir(home, "needs_grant_tool")), False)
    check_true("revoked: candidate dir kept as proposal history", os.path.isdir(candidate_dir(home, tool_id)))


def mode_final(home, db):
    """Whole main-console tool record: three stored tools, transitions, denied attempts."""
    conn = db_open(db)
    try:
        check("final: schema user_version is 4", conn.execute("PRAGMA user_version").fetchone()[0], 4)
        rows = conn.execute("SELECT name, status, scope, session_id FROM tools ORDER BY name").fetchall()
        check("final: tools are proposed_tool(active/session), needs_grant_tool(revoked/session), rejected_tool(rejected/session)",
              rows, [("needs_grant_tool", "revoked", "session", "session-b"),
                     ("proposed_tool", "active", "session", "session-b"),
                     ("rejected_tool", "rejected", "session", "session-b")])
        check_true("final: invalid_tool was never stored", conn.execute("SELECT COUNT(*) FROM tools WHERE name = 'invalid_tool'").fetchone()[0] == 0)
        check("final: three builds (invalid proposal left no build row)",
              conn.execute("SELECT COUNT(*) FROM tool_builds").fetchone()[0], 3)
        check("final: two grants (auto + operator)",
              conn.execute("SELECT COUNT(*) FROM capability_grants").fetchone()[0], 2)
        events = conn.execute("SELECT actor, action, tool_id, session_id FROM control_events ORDER BY seq").fetchall()
        counts = {}
        for actor, action, tool_id, session_id in events:
            counts[action] = counts.get(action, 0) + 1
        check("final: event counts (proposed 3, activated 2, granted 1, rejected 1, revoked 1, denied 2)",
              counts, {"tool_proposed": 3, "tool_activated": 2, "tool_granted": 1,
                       "tool_rejected": 1, "tool_revoked": 1, "tool_propose_denied": 2})
        denied = [e for e in events if e[1] == "tool_propose_denied"]
        check_true("final: denied proposals have tool_id NULL and actor session:session-b",
                    len(denied) == 2 and all(e[0] == "session:session-b" and e[2] is None and e[3] == "session-b" for e in denied),
                    denied)
        proposed = [e for e in events if e[1] == "tool_proposed"]
        check_true("final: tool_proposed actors are session:session-b",
                    len(proposed) == 3 and all(e[0] == "session:session-b" for e in proposed), proposed)
        check("final: console_audit has no tool_* actions (control events are separate from the 11 audit actions)",
              conn.execute("SELECT COUNT(*) FROM console_audit WHERE action LIKE 'tool_%'").fetchone()[0], 0)
    finally:
        conn.close()
    check_true("final: active set holds only proposed_tool",
                sorted(os.listdir(os.path.join(home, "tools", "active"))) == ["proposed_tool"],
                os.listdir(os.path.join(home, "tools", "active")))
    cdirs = os.listdir(os.path.join(home, "tools", "candidates"))
    check("final: candidates hold exactly the three valid proposals", len(cdirs), 3)
    check_true("final: each candidate dir holds manifest + wasm",
                all(os.path.isfile(os.path.join(home, "tools", "candidates", d, "tool.manifest.json"))
                    and os.path.isfile(os.path.join(home, "tools", "candidates", d, "tool.wasm")) for d in cdirs),
                cdirs)


def mode_edge(home, db, tool_id):
    """No LIMES_TOOLHOST_URL: active in the DB, served:false, unserved."""
    conn = db_open(db)
    try:
        row = tool_row(conn, tool_id)
        check_true("edge: tools row exists", row is not None, "missing " + tool_id)
        if row:
            check("edge: status/scope/session", (row["status"], row["scope"], row["session_id"]), ("active", "session", "session-edge"))
            check("edge: name", row["name"], "unserved_tool")
        check("edge: auto grant", (grant_row(conn, tool_id) or {}).get("grant_kind"), "auto")
        events = events_for(conn, tool_id)
        check_true("edge: proposed + auto-activated events",
                    any(e[1] == "tool_proposed" for e in events) and any(e[1] == "tool_activated" for e in events), events)
    finally:
        conn.close()
    check_active_files("edge", home, "unserved_tool", None)


def mode_global(home, db, tool_id):
    """LIMES_TOOL_AUTO_GLOBAL=1: pure compute auto-activates shared (no session_id)."""
    conn = db_open(db)
    try:
        row = tool_row(conn, tool_id)
        check_true("global: tools row exists", row is not None, "missing " + tool_id)
        if row:
            check("global: status/scope/session", (row["status"], row["scope"], row["session_id"]), ("active", "shared", None))
            check("global: name/created_by", (row["name"], row["created_by"]), ("shared_auto_tool", "session:session-global"))
        grant = grant_row(conn, tool_id)
        check("global: auto grant is shared", (grant or {}).get("grant_kind"), "auto")
        check("global: auto grant scope is shared", (grant or {}).get("scope"), "shared")
        events = events_for(conn, tool_id)
        check_true("global: proposed by session:session-global, activated by auto policy",
                    any(e[0] == "session:session-global" and e[1] == "tool_proposed" for e in events)
                    and any(e[1] == "tool_activated" and e[0] in ("auto", "session:session-global") for e in events),
                    events)
    finally:
        conn.close()
    check_active_files("global", home, "shared_auto_tool", None)


MODE = sys.argv[1]
ARGS = sys.argv[2:]
if MODE == "auto":
    mode_auto(*ARGS)
elif MODE == "pending":
    mode_pending(*ARGS)
elif MODE == "granted":
    mode_granted(*ARGS)
elif MODE == "rejected":
    mode_rejected(*ARGS)
elif MODE == "revoked":
    mode_revoked(*ARGS)
elif MODE == "final":
    mode_final(*ARGS)
elif MODE == "edge":
    mode_edge(*ARGS)
elif MODE == "global":
    mode_global(*ARGS)
else:
    bad("unknown tools_assert mode", MODE)
sys.exit(0 if fails == 0 else 1)
PYEOF

# --- helpers for the Phase 1 section ---------------------------------------
mcp_post_at() { # url token session body outfile -> HTTP code
  mp_url=$1; mp_tok=$2; mp_sess=$3; mp_body=$4; mp_out=$5; mp_rc=0
  if [ -n "$mp_tok" ] && [ -n "$mp_sess" ]; then
    API_CODE=$(curl -sS -o "$mp_out" -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $mp_tok" -H "x-limes-session-id: $mp_sess" \
      -H 'content-type: application/json' --data "$mp_body" "$mp_url/mcp") || mp_rc=$?
  elif [ -n "$mp_tok" ]; then
    API_CODE=$(curl -sS -o "$mp_out" -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $mp_tok" -H 'content-type: application/json' \
      --data "$mp_body" "$mp_url/mcp") || mp_rc=$?
  else
    API_CODE=$(curl -sS -o "$mp_out" -w '%{http_code}' -X POST \
      -H 'content-type: application/json' --data "$mp_body" "$mp_url/mcp") || mp_rc=$?
  fi
  [ "$mp_rc" -eq 0 ] || API_CODE=000
  printf '%s' "$API_CODE"
}
op_api_at() { # url token method path body outfile -> HTTP code
  oa_url=$1; oa_tok=$2; oa_m=$3; oa_p=$4; oa_b=$5; oa_o=$6; oa_rc=0
  if [ -n "$oa_b" ]; then
    API_CODE=$(curl -sS -o "$oa_o" -w '%{http_code}' -X "$oa_m" \
      -H "Authorization: Bearer $oa_tok" -H 'content-type: application/json' \
      --data "$oa_b" "$oa_url$oa_p") || oa_rc=$?
  else
    API_CODE=$(curl -sS -o "$oa_o" -w '%{http_code}' -X "$oa_m" \
      -H "Authorization: Bearer $oa_tok" "$oa_url$oa_p") || oa_rc=$?
  fi
  [ "$oa_rc" -eq 0 ] || API_CODE=000
  printf '%s' "$API_CODE"
}
refresh_policy_at() { # url token session -> HTTP code (writes policy-<session>.json in TMP)
  curl -sS -o "$TMP/policy-$3.json" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $2" -H 'content-type: application/json' \
    --data "{\"session_id\":\"$3\"}" "$1/internal/mcp/policy" || true
}
lease_at() { # url token session server -> HTTP code ($TMP/lease.json)
  curl -sS -o "$TMP/lease.json" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $2" -H 'content-type: application/json' \
    --data "{\"session_id\":\"$3\",\"server\":\"$4\"}" "$1/internal/mcp/lease" || true
}
perm_empty() { # response-json dotted.path -> yes/no (no requested capability)
  python3 - "$1" "$2" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("no")
    sys.exit(0)
for key in sys.argv[2].split("."):
    data = data.get(key) if isinstance(data, dict) else None


def empty(value):
    if value is None or value is False:
        return True
    if isinstance(value, list):
        return len(value) == 0
    if isinstance(value, dict):
        return all(empty(v) for v in value.values())
    return False


print("yes" if isinstance(data, dict) and empty(data) else "no")
PY
}
catalog_server() { # catalog-file server -> compact JSON entry (or empty)
  python3 - "$1" "$2" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
for server in data.get("servers", []):
    if server.get("name") == sys.argv[2]:
        print(json.dumps(server, separators=(",", ":")))
        break
PY
}
propose_gw() { # catalog manifest_path outfile [gateway-port] [token]
  pg_rc=0
  pg_port=${4:-$GW_PORT}
  pg_token=${5:-loop-token}
  LIMES_MCP_CATALOG="$1" LIMES_GATEWAY_PORT="$pg_port" LIMES_MCP_SESSION_TOKEN="$pg_token" \
    "$MCP" call limes_control tool.propose "{\"manifest_path\":\"$2\"}" >"$3" 2>"$3.err" || pg_rc=$?
  return "$pg_rc"
}
gw_call_at() { # catalog gateway-port token server tool args outfile
  gc_rc=0
  LIMES_MCP_CATALOG="$1" LIMES_GATEWAY_PORT="$2" LIMES_MCP_SESSION_TOKEN="$3" \
    "$MCP" call "$4" "$5" "$6" >"$7" 2>"$7.err" || gc_rc=$?
  return "$gc_rc"
}
json_propose_body() { # manifest_path -> JSON-RPC tools/call body
  python3 - "$1" <<'PY'
import json
import sys
print(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                  "params": {"name": "tool.propose", "arguments": {"manifest_path": sys.argv[1]}}},
                 separators=(",", ":")))
PY
}

# --- 6.1 catalogs, control lease, and directory-mode toolhost ---------------
check "POST /internal/mcp/policy for session-b answers 200" "200" "$(refresh_policy session-b)"
check "POST /internal/mcp/policy for session-other answers 200" "200" "$(refresh_policy session-other)"
check "POST /internal/mcp/policy for session-c answers 200" "200" "$(refresh_policy session-c)"
check "the console wrote the per-session catalog mcp/catalogs/session-b.json" "yes" \
  "$([ -f "$(catalog_for session-b)" ] && echo yes || echo no)"
LC_B="$(catalog_server "$(catalog_for session-b)" limes_control)"
case "$LC_B" in
  *'"url":"'"$CONSOLE_API"'/mcp"'*) LC_URL_OK=1 ;;
  *) LC_URL_OK=0 ;;
esac
case "$LC_B" in
  *'"name":"tool.propose"'*) LC_TOOL_OK=1 ;;
  *) LC_TOOL_OK=0 ;;
esac
check "session-b's catalog offers limes_control at the console's own /mcp URL with tool.propose" "1|1" "$LC_URL_OK|$LC_TOOL_OK"
check "session-b's catalog keeps the operator-registry artifacts (loop_tool/world_tool)" "yes" \
  "$(catalog_has "$(catalog_for session-b)" loop_tool && catalog_has "$(catalog_for session-b)" world_tool && echo yes || echo no)"
check "session-other's catalog offers limes_control to every session" "yes" \
  "$(catalog_has "$(catalog_for session-other)" tool.propose && echo yes || echo no)"
check "session-b may lease limes_control" "200" "$(lease_at "$CONSOLE_API" service-token session-b limes_control)"
check "the limes_control lease points at the console /mcp with the internal token" \
  "$(printf '%s|%s|%s' "$(pyfield "$TMP/lease.json" url)" "$(pyfield "$TMP/lease.json" value)" "$(pyfield "$TMP/lease.json" auth_header)")" \
  "$CONSOLE_API/mcp|service-token|authorization"
check "the limes_control lease marks session_header:true (session id is added only for it)" "true" \
  "$(pyfield "$TMP/lease.json" session_header)"
check "session-b may not lease an unknown DB tool before any proposal" "403" \
  "$(lease_at "$CONSOLE_API" service-token session-b limes_tool_proposed_tool)"

# The directory-mode toolhost health and an unknown per-tool path.
check "the directory-mode toolhost answers /health" "200" \
  "$(curl -sS -o "$TMP/dir-th-health.out" -w '%{http_code}' "http://127.0.0.1:$DIR_TH_PORT/health" || true)"
check "the directory-mode toolhost returns 404 for POST /mcp/<unknown>" "404" \
  "$(curl -sS -o "$TMP/dir-th-unknown.out" -w '%{http_code}' -X POST -H 'content-type: application/json' \
     --data '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' \
     "$CONSOLE_TOOLHOST_URL/mcp/not_a_tool" || true)"

# --- 6.2 pure-compute proposal through limes-mcp -> gateway -> limes_control -
# The model (session-b) calls tool.propose explicitly. Empty permissions are
# auto-activated by operator policy at the default scope: session.
if propose_gw "$(catalog_for session-b)" "proposed/tool.manifest.json" "$TMP/propose-auto.json"; then
  ok "limes-mcp call limes_control tool.propose (pure compute) exits 0"
else
  note_fail "limes-mcp call limes_control tool.propose (pure compute) failed" "$TMP/propose-auto.json.err"
  printf '     propose response: %s\n' "$(head -c 400 "$TMP/propose-auto.json" 2>/dev/null || true)" >&2
fi
if [ -s "$TMP/propose-auto.json" ] && extract_mcp_text "$TMP/propose-auto.json" "$TMP/propose-auto-inner.json"; then
  ok "the propose result carries the JSON fact in content[0].text"
  AUTO_TOOL_ID=$(pyfield "$TMP/propose-auto-inner.json" candidate.id)
  check "auto proposal: candidate name is proposed_tool" "proposed_tool" "$(pyfield "$TMP/propose-auto-inner.json" candidate.name)"
  check "auto proposal: status is active (pure compute auto-activates)" "active" "$(pyfield "$TMP/propose-auto-inner.json" candidate.status)"
  check "auto proposal: default scope is session" "session" "$(pyfield "$TMP/propose-auto-inner.json" candidate.scope)"
  check "auto proposal: session_id is the gateway-authenticated proposer" "session-b" "$(pyfield "$TMP/propose-auto-inner.json" candidate.session_id)"
  check "auto proposal: auto_activated is true" "true" "$(pyfield "$TMP/propose-auto-inner.json" auto_activated)"
  check "auto proposal: candidate id is tl_<24 lowercase hex>" "yes" "$(matches "$AUTO_TOOL_ID" 'tl_[0-9a-f]{24}')"
  check "auto proposal: requested_permissions is an empty permission object" "yes" "$(perm_empty "$TMP/propose-auto-inner.json" candidate.requested_permissions)"
  case "$(pyfield "$TMP/propose-auto-inner.json" message)" in
    *[Aa]ctive*) ok "auto proposal: message says the tool is active" ;;
    *) bad "auto proposal: message does not say active: $(pyfield "$TMP/propose-auto-inner.json" message)" ;;
  esac
else
  bad "auto proposal: response is not a JSON-RPC result with content text"
  printf '     propose response: %s\n' "$(head -c 500 "$TMP/propose-auto.json" 2>/dev/null || true)" >&2
fi
tools_check auto "$CONSOLE_HOME" "$CONSOLE_HOME/console.db" "$AUTO_TOOL_ID" "$SESSION_A_WORK/my-tool/dist/tool.wasm"

# Catalog/lease/call: the active tool appears in the proposing session's catalog
# only, is leased with its per-tool toolhost URL, and is callable through the
# normal gateway -> toolhost path.
check "POST /internal/mcp/policy after auto-activation answers 200" "200" "$(refresh_policy session-b)"
check "session-b's catalog lists the active DB tool as limes_tool_proposed_tool/proposed_tool" "yes" \
  "$(catalog_has "$(catalog_for session-b)" proposed_tool && echo yes || echo no)"
AUTO_SERVER="$(catalog_server "$(catalog_for session-b)" limes_tool_proposed_tool)"
case "$AUTO_SERVER" in
  *"$CONSOLE_TOOLHOST_URL/mcp/proposed_tool"*) ok "the catalog entry's URL is <LIMES_TOOLHOST_URL>/mcp/proposed_tool" ;;
  *) bad "the catalog entry URL is not the per-tool toolhost URL: $AUTO_SERVER" ;;
esac
check "session-b may lease limes_tool_proposed_tool (session scope)" "200" "$(lease_at "$CONSOLE_API" service-token session-b limes_tool_proposed_tool)"
check "the DB-tool lease URL is the toolhost per-tool URL" "$CONSOLE_TOOLHOST_URL/mcp/proposed_tool" "$(pyfield "$TMP/lease.json" url)"
case "$(pyfield "$TMP/lease.json" session_header)" in
  ""|false) ok "the DB-tool lease does not carry session_header (only limes_control gets the session id)" ;;
  *) bad "the DB-tool lease unexpectedly carries session_header: $(pyfield "$TMP/lease.json" session_header)" ;;
esac
check "POST /internal/mcp/policy for session-other after auto-activation answers 200" "200" "$(refresh_policy session-other)"
check "session-other's catalog hides the session-scoped tool (session isolation)" "no" \
  "$(catalog_has "$(catalog_for session-other)" proposed_tool && echo yes || echo no)"
check "session-other may not lease the session-scoped tool" "403" \
  "$(lease_at "$CONSOLE_API" service-token session-other limes_tool_proposed_tool)"
if gw_call_at "$(catalog_for session-b)" "$GW_PORT" loop-token limes_tool_proposed_tool proposed_tool '{"text":"x"}' "$TMP/call-auto.out"; then
  ok "limes-mcp call limes_tool_proposed_tool proposed_tool through the gateway exits 0"
else
  note_fail "the proposed tool call through the gateway failed" "$TMP/call-auto.out.err"
fi
check "the proposed tool's result reaches the caller (tool-loop-ok)" "yes" \
  "$(grep -qF 'tool-loop-ok' "$TMP/call-auto.out" && echo yes || echo no)"
check "the gateway ledger records mcp:limes_control/tool.propose" "yes" \
  "$(grep -qF 'mcp:limes_control/tool.propose' "$LEDGER" && echo yes || echo no)"
check "the gateway ledger records mcp:limes_tool_proposed_tool/proposed_tool" "yes" \
  "$(grep -qF 'mcp:limes_tool_proposed_tool/proposed_tool' "$LEDGER" && echo yes || echo no)"
# The toolhost's per-tool endpoint refuses a tools/call for another tool name.
check "toolhost /mcp/proposed_tool rejects tools/call for a different tool name (HTTP 200 JSON-RPC error)" "yes" \
  "$(curl -sS -o "$TMP/toolhost-wrong-name.json" -w '%{http_code}' -X POST -H 'content-type: application/json' \
     --data '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"needs_grant_tool","arguments":{}}}' \
     "$CONSOLE_TOOLHOST_URL/mcp/proposed_tool" | grep -qx 200 && grep -qF '"code":-32602' "$TMP/toolhost-wrong-name.json" && echo yes || echo no)"

# --- 6.3 a capability-bearing tool stays pending until the operator grants ---
if propose_gw "$(catalog_for session-b)" "needs-grant/tool.manifest.json" "$TMP/propose-grant.json"; then
  ok "limes-mcp call limes_control tool.propose (capability-bearing) exits 0"
else
  note_fail "limes-mcp call limes_control tool.propose (capability-bearing) failed" "$TMP/propose-grant.json.err"
fi
GRANT_TOOL_ID=""
if [ -s "$TMP/propose-grant.json" ] && extract_mcp_text "$TMP/propose-grant.json" "$TMP/propose-grant-inner.json"; then
  GRANT_TOOL_ID=$(pyfield "$TMP/propose-grant-inner.json" candidate.id)
  check "pending proposal: name is needs_grant_tool" "needs_grant_tool" "$(pyfield "$TMP/propose-grant-inner.json" candidate.name)"
  check "pending proposal: status is pending (capabilities are a fact for the model)" "pending" "$(pyfield "$TMP/propose-grant-inner.json" candidate.status)"
  check "pending proposal: scope is session" "session" "$(pyfield "$TMP/propose-grant-inner.json" candidate.scope)"
  check "pending proposal: auto_activated is false" "false" "$(pyfield "$TMP/propose-grant-inner.json" auto_activated)"
  check "pending proposal: requested_permissions records the requested fs.read capability" "yes" \
    "$(pyfield "$TMP/propose-grant-inner.json" candidate.requested_permissions | grep -qF '/etc/hosts' && echo yes || echo no)"
  check "pending proposal: requested_permissions is non-empty (needs a grant)" "no" \
    "$(perm_empty "$TMP/propose-grant-inner.json" candidate.requested_permissions)"
  case "$(pyfield "$TMP/propose-grant-inner.json" message)" in
    *[Gg]rant*) ok "pending proposal: message tells the model capabilities need an operator grant" ;;
    *) bad "pending proposal: message does not mention the operator grant: $(pyfield "$TMP/propose-grant-inner.json" message)" ;;
  esac
else
  bad "pending proposal: response is not a JSON-RPC result with content text"
fi
tools_check pending "$CONSOLE_HOME" "$CONSOLE_HOME/console.db" "$GRANT_TOOL_ID"
check "POST /internal/mcp/policy after the pending proposal answers 200" "200" "$(refresh_policy session-b)"
check "a pending tool is not in the proposing session's catalog" "no" \
  "$(catalog_has "$(catalog_for session-b)" needs_grant_tool && echo yes || echo no)"
check "a pending tool is not leasable/callable" "403" \
  "$(lease_at "$CONSOLE_API" service-token session-b limes_tool_needs_grant_tool)"
check "GET /api/tool-proposals/<pending id> answers 200" "200" \
  "$(op_api_at "$CONSOLE_API" operator-token GET "/api/tool-proposals/$GRANT_TOOL_ID" "" "$TMP/op-grant-pending.json")"
check "the operator view shows pending, session scope, served:false and the requested fs.read" \
  "$(printf '%s|%s|%s|%s' "$(pyfield "$TMP/op-grant-pending.json" tool.status)" "$(pyfield "$TMP/op-grant-pending.json" tool.scope)" "$(pyfield "$TMP/op-grant-pending.json" tool.served)" "$(pyfield "$TMP/op-grant-pending.json" tool.requested_permissions | grep -qF '/etc/hosts' && echo fs-read || echo missing)")" \
  "pending|session|false|fs-read"
check "GET /api/tool-proposals lists the two proposals" "2" \
  "$(op_api_at "$CONSOLE_API" operator-token GET "/api/tool-proposals" "" "$TMP/op-list-2.json" >/dev/null; pyfield "$TMP/op-list-2.json" tools | python3 -c 'import json,sys; print(len(json.loads(sys.stdin.read() or "[]")))')"
check "an invalid grant scope is a 400 and leaves the proposal pending" "400" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$GRANT_TOOL_ID/grant" '{"scope":"global"}' "$TMP/op-grant-bad.json")"
# Operator grants the requested capabilities (default scope session).
check "POST /api/tool-proposals/<id>/grant (empty body, default session) answers 200" "200" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$GRANT_TOOL_ID/grant" "" "$TMP/op-granted.json")"
check "the granted view is active, session scope, served:true" \
  "$(printf '%s|%s|%s|%s' "$(pyfield "$TMP/op-granted.json" tool.status)" "$(pyfield "$TMP/op-granted.json" tool.scope)" "$(pyfield "$TMP/op-granted.json" tool.session_id)" "$(pyfield "$TMP/op-granted.json" tool.served)")" \
  "active|session|session-b|true"
tools_check granted "$CONSOLE_HOME" "$CONSOLE_HOME/console.db" "$GRANT_TOOL_ID"
check "POST /internal/mcp/policy after the grant answers 200" "200" "$(refresh_policy session-b)"
check "the granted tool is now in session-b's catalog" "yes" \
  "$(catalog_has "$(catalog_for session-b)" needs_grant_tool && echo yes || echo no)"
check "session-b may lease the granted tool" "200" \
  "$(lease_at "$CONSOLE_API" service-token session-b limes_tool_needs_grant_tool)"
if gw_call_at "$(catalog_for session-b)" "$GW_PORT" loop-token limes_tool_needs_grant_tool needs_grant_tool '{"text":"y"}' "$TMP/call-granted.out"; then
  ok "limes-mcp call limes_tool_needs_grant_tool through the gateway exits 0 after the grant"
else
  note_fail "the granted tool call failed" "$TMP/call-granted.out.err"
fi
check "the granted tool executes and returns tool-loop-ok" "yes" \
  "$(grep -qF 'tool-loop-ok' "$TMP/call-granted.out" && echo yes || echo no)"
check "the gateway ledger records mcp:limes_tool_needs_grant_tool/needs_grant_tool" "yes" \
  "$(grep -qF 'mcp:limes_tool_needs_grant_tool/needs_grant_tool' "$LEDGER" && echo yes || echo no)"
check "POST /internal/mcp/policy for session-other after the grant answers 200" "200" "$(refresh_policy session-other)"
check "the granted session-scoped tool stays hidden from session-other's catalog" "no" \
  "$(catalog_has "$(catalog_for session-other)" needs_grant_tool && echo yes || echo no)"
check "session-other may not lease the granted tool" "403" \
  "$(lease_at "$CONSOLE_API" service-token session-other limes_tool_needs_grant_tool)"
check "granting an already-active tool answers 409" "409" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$GRANT_TOOL_ID/grant" '{}' "$TMP/op-grant-again.json")"
check "rejecting an active tool answers 409" "409" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$GRANT_TOOL_ID/reject" '{}' "$TMP/op-reject-active.json")"

# --- 6.4 reject: a pending proposal the operator declines is a fact, not hidden ---
if propose_gw "$(catalog_for session-b)" "rejected/tool.manifest.json" "$TMP/propose-reject.json"; then
  ok "limes-mcp call limes_control tool.propose (to be rejected) exits 0"
else
  note_fail "the to-be-rejected proposal failed" "$TMP/propose-reject.json.err"
fi
REJECT_TOOL_ID=""
if [ -s "$TMP/propose-reject.json" ] && extract_mcp_text "$TMP/propose-reject.json" "$TMP/propose-reject-inner.json"; then
  REJECT_TOOL_ID=$(pyfield "$TMP/propose-reject-inner.json" candidate.id)
  check "rejected proposal: starts pending at session scope" \
    "$(printf '%s|%s' "$(pyfield "$TMP/propose-reject-inner.json" candidate.status)" "$(pyfield "$TMP/propose-reject-inner.json" candidate.scope)")" "pending|session"
fi
check "a pending proposal with a bad grant scope stays pending (400)" "400" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$REJECT_TOOL_ID/grant" '{"scope":"global"}' "$TMP/op-reject-bad.json")"
check "POST /api/tool-proposals/<id>/reject answers 200" "200" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$REJECT_TOOL_ID/reject" '{"reason":"not needed"}' "$TMP/op-rejected.json")"
check "the rejected view is rejected and not served" \
  "$(printf '%s|%s' "$(pyfield "$TMP/op-rejected.json" tool.status)" "$(pyfield "$TMP/op-rejected.json" tool.served)")" "rejected|false"
tools_check rejected "$CONSOLE_HOME" "$CONSOLE_HOME/console.db" "$REJECT_TOOL_ID"
check "POST /internal/mcp/policy after the rejection answers 200" "200" "$(refresh_policy session-b)"
check "the rejected tool is not in the catalog" "no" \
  "$(catalog_has "$(catalog_for session-b)" rejected_tool && echo yes || echo no)"
check "the rejected tool is not leasable" "403" \
  "$(lease_at "$CONSOLE_API" service-token session-b limes_tool_rejected_tool)"
check "rejecting again answers 409" "409" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$REJECT_TOOL_ID/reject" '{}' "$TMP/op-reject-again.json")"
check "granting a rejected tool answers 409" "409" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$REJECT_TOOL_ID/grant" '{}' "$TMP/op-grant-rejected.json")"

# --- 6.5 revoke: the active directory disappears; the record stays as history ---
check "POST /api/tool-proposals/<id>/revoke answers 200" "200" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$GRANT_TOOL_ID/revoke" '{}' "$TMP/op-revoked.json")"
check "the revoked view is revoked, has revoked_at and served:false" \
  "$(printf '%s|%s|%s' "$(pyfield "$TMP/op-revoked.json" tool.status)" "$(pyfield "$TMP/op-revoked.json" tool.served)" "$([ -n "$(pyfield "$TMP/op-revoked.json" tool.revoked_at)" ] && echo set || echo empty)")" \
  "revoked|false|set"
tools_check revoked "$CONSOLE_HOME" "$CONSOLE_HOME/console.db" "$GRANT_TOOL_ID"
check "the active directory is removed on revoke" "no" "$([ -e "$TOOLS_ACTIVE/needs_grant_tool" ] && echo yes || echo no)"
check "POST /internal/mcp/policy after the revoke answers 200" "200" "$(refresh_policy session-b)"
check "the revoked tool is gone from the catalog" "no" \
  "$(catalog_has "$(catalog_for session-b)" needs_grant_tool && echo yes || echo no)"
check "the revoked tool is not leasable" "403" \
  "$(lease_at "$CONSOLE_API" service-token session-b limes_tool_needs_grant_tool)"
if gw_call_at "$(catalog_for session-b)" "$GW_PORT" loop-token limes_tool_needs_grant_tool needs_grant_tool '{"text":"z"}' "$TMP/call-revoked.out"; then
  bad "calling a revoked tool through the gateway should fail (catalog/lease refusal)"
else
  ok "calling a revoked tool through the gateway fails after the catalog drops it"
fi
check "revoking a revoked tool answers 409" "409" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/$GRANT_TOOL_ID/revoke" '{}' "$TMP/op-revoke-again.json")"
check "revoking an unknown tool answers 404" "404" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals/tl_000000000000000000000000/revoke" '{}' "$TMP/op-revoke-missing.json")"

# --- 6.6 negatives: auth/header/session/tool errors and denied proposals ------
check "POST /mcp without auth answers 401" "401" \
  "$(mcp_post_at "$CONSOLE_API" "" "" "$(json_propose_body proposed/tool.manifest.json)" "$TMP/mcp-noauth.json")"
check "POST /mcp with a wrong bearer token answers 401" "401" \
  "$(mcp_post_at "$CONSOLE_API" wrong-token session-b "$(json_propose_body proposed/tool.manifest.json)" "$TMP/mcp-badtoken.json")"
check "GET /mcp answers 405 (POST only)" "405" \
  "$(curl -sS -o "$TMP/mcp-get.json" -w '%{http_code}' -X GET \
     -H 'Authorization: Bearer service-token' -H 'x-limes-session-id: session-b' "$CONSOLE_API/mcp" || true)"
check "POST /mcp without x-limes-session-id answers 400" "400" \
  "$(mcp_post_at "$CONSOLE_API" service-token "" "$(json_propose_body proposed/tool.manifest.json)" "$TMP/mcp-noheader.json")"
check "POST /mcp with an invalid session id answers 400" "400" \
  "$(mcp_post_at "$CONSOLE_API" service-token "../bad" "$(json_propose_body proposed/tool.manifest.json)" "$TMP/mcp-badid.json")"
check "POST /mcp for a session that does not exist answers 403" "403" \
  "$(mcp_post_at "$CONSOLE_API" service-token session-nope "$(json_propose_body proposed/tool.manifest.json)" "$TMP/mcp-nosession.json")"
check "POST /mcp with an unknown JSON-RPC method answers -32601" "yes" \
  "$(mcp_post_at "$CONSOLE_API" service-token session-b '{"jsonrpc":"2.0","id":7,"method":"initialize"}' "$TMP/mcp-badmethod.json" >/dev/null; grep -qF '"code":-32601' "$TMP/mcp-badmethod.json" && echo yes || echo no)"
check "POST /mcp without manifest_path answers -32602" "yes" \
  "$(mcp_post_at "$CONSOLE_API" service-token session-b '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"tool.propose","arguments":{}}}' "$TMP/mcp-badargs.json" >/dev/null; grep -qF '"code":-32602' "$TMP/mcp-badargs.json" && echo yes || echo no)"
# Invalid digest: a clear JSON-RPC error reaches the model; no tool/build row; denied event.
propose_gw "$(catalog_for session-b)" "invalid/tool.manifest.json" "$TMP/propose-invalid.json" || true
check "the invalid-digest proposal is reported to the model as a JSON-RPC error naming the digest" "yes" \
  "$(grep -qF 'JSON-RPC code -32000' "$TMP/propose-invalid.json.err" 2>/dev/null && grep -qiE 'sha|digest|wasm' "$TMP/propose-invalid.json.err" && echo yes || echo no)"
check "the invalid-digest proposal leaves no tool row" "no" \
  "$(op_api_at "$CONSOLE_API" operator-token GET "/api/tool-proposals" "" "$TMP/op-after-invalid.json" >/dev/null; grep -qF 'invalid_tool' "$TMP/op-after-invalid.json" && echo yes || echo no)"
# Traversal: manifest_path escaping the work copy is refused; no row; denied event.
propose_gw "$(catalog_for session-b)" "../escape-outside/tool.manifest.json" "$TMP/propose-escape.json" || true
check "the escaping manifest_path is reported to the model as a JSON-RPC error" "yes" \
  "$(grep -qF 'JSON-RPC code -32000' "$TMP/propose-escape.json.err" 2>/dev/null && grep -qiE 'path|invalid|escape|outside|range|segment' "$TMP/propose-escape.json.err" && echo yes || echo no)"
check "the escaping manifest_path leaves no tool row" "no" \
  "$(op_api_at "$CONSOLE_API" operator-token GET "/api/tool-proposals" "" "$TMP/op-after-escape.json" >/dev/null; grep -qF 'escape' "$TMP/op-after-escape.json" && echo yes || echo no)"
# Operator API auth/method/not-found negatives.
check "GET /api/tool-proposals without the operator token answers 401" "401" \
  "$(curl -sS -o "$TMP/op-noauth.json" -w '%{http_code}' "$CONSOLE_API/api/tool-proposals" || true)"
check "POST /api/tool-proposals (collection) answers 405" "405" \
  "$(op_api_at "$CONSOLE_API" operator-token POST "/api/tool-proposals" '{}' "$TMP/op-method.json")"
check "GET /api/tool-proposals/<unknown> answers 404" "404" \
  "$(op_api_at "$CONSOLE_API" operator-token GET "/api/tool-proposals/tl_000000000000000000000000" "" "$TMP/op-missing.json")"
check "GET /api/tools stays the operator-registry view (no DB tools listed)" "2" \
  "$(curl -sS -o "$TMP/tools-final.json" -H 'Authorization: Bearer operator-token' "$CONSOLE_API/api/tools" || true; python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("tools",[])))' "$TMP/tools-final.json" 2>/dev/null || echo "")"
tools_check final "$CONSOLE_HOME" "$CONSOLE_HOME/console.db"

# --- 6.7 LIMES_TOOLHOST_URL unset: active in the DB, not served (a fact) -----
echo "== Phase 1: no LIMES_TOOLHOST_URL -> active but unserved =="
EDGE_PORT=$(free_port)
EDGE_URL="http://127.0.0.1:$EDGE_PORT"
LIMES_HOME="$EDGE_HOME" \
LIMES_CONSOLE_TOKEN=edge-operator-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$EDGE_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_CONFIG_FILE="$EDGE_REGISTRY" \
LIMES_MCP_SECRETS_DIR="" \
LIMES_MCP_INTERNAL_TOKEN=edge-service-token \
LIMES_LAUNCHER_MCP_INTERNAL_URL="$EDGE_URL" \
  "$CONSOLE" serve >"$TMP/edge-console.out" 2>"$TMP/edge-console.err" &
EDGE_CONSOLE_PID=$!
require_ready "$EDGE_URL/api/health" "the console without LIMES_TOOLHOST_URL starts" "$TMP/edge-console.err" || exit 1
check "edge: refresh policy for session-edge answers 200" "200" "$(refresh_policy_at "$EDGE_URL" edge-service-token session-edge)"
check "edge: no LIMES_TOOLHOST_URL still offers limes_control in the catalog" "yes" \
  "$(catalog_has "$EDGE_HOME/mcp/catalogs/session-edge.json" tool.propose && echo yes || echo no)"
check "edge: POST /mcp tool.propose answers 200" "200" \
  "$(mcp_post_at "$EDGE_URL" edge-service-token session-edge "$(json_propose_body unserved/tool.manifest.json)" "$TMP/edge-propose.json")"
UNSERVED_TOOL_ID=""
if extract_mcp_text "$TMP/edge-propose.json" "$TMP/edge-propose-inner.json"; then
  UNSERVED_TOOL_ID=$(pyfield "$TMP/edge-propose-inner.json" candidate.id)
  check "edge: pure-compute tool is active at session scope (auto) even without a toolhost URL" \
    "$(printf '%s|%s|%s|%s' "$(pyfield "$TMP/edge-propose-inner.json" candidate.status)" "$(pyfield "$TMP/edge-propose-inner.json" candidate.scope)" "$(pyfield "$TMP/edge-propose-inner.json" auto_activated)" "$(pyfield "$TMP/edge-propose-inner.json" candidate.name)")" \
    "active|session|true|unserved_tool"
  case "$(pyfield "$TMP/edge-propose-inner.json" message)" in
    *"not served"*) ok "edge: the message tells the model the active tool is not served without LIMES_TOOLHOST_URL" ;;
    *) bad "edge: message does not mention 'not served': $(pyfield "$TMP/edge-propose-inner.json" message)" ;;
  esac
else
  bad "edge: propose response is not a JSON-RPC result with content text"
fi
check "edge: operator view reports served:false for the active tool" "false" \
  "$(op_api_at "$EDGE_URL" edge-operator-token GET "/api/tool-proposals/$UNSERVED_TOOL_ID" "" "$TMP/edge-view.json" >/dev/null; pyfield "$TMP/edge-view.json" tool.served)"
tools_check edge "$EDGE_HOME" "$EDGE_HOME/console.db" "$UNSERVED_TOOL_ID"
check "edge: refresh policy after the proposal answers 200" "200" "$(refresh_policy_at "$EDGE_URL" edge-service-token session-edge)"
check "edge: the active tool is not in the catalog while LIMES_TOOLHOST_URL is unset" "no" \
  "$(catalog_has "$EDGE_HOME/mcp/catalogs/session-edge.json" unserved_tool && echo yes || echo no)"
check "edge: the active tool is not leasable while unserved" "403" \
  "$(lease_at "$EDGE_URL" edge-service-token session-edge limes_tool_unserved_tool)"

# --- 6.8 LIMES_TOOL_PROPOSALS=0: proposals/control server disabled -----------
echo "== Phase 1: LIMES_TOOL_PROPOSALS=0 =="
OFF_HOME="$TMP/off-console-home"
OFF_PORT=$(free_port)
OFF_URL="http://127.0.0.1:$OFF_PORT"
mkdir -p "$OFF_HOME/sessions/session-off"
printf '{"servers":[],"sessions":{}}\n' > "$TMP/off-registry.json"
LIMES_HOME="$OFF_HOME" \
LIMES_CONSOLE_TOKEN=off-operator-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$OFF_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_CONFIG_FILE="$TMP/off-registry.json" \
LIMES_MCP_SECRETS_DIR="" \
LIMES_MCP_INTERNAL_TOKEN=off-service-token \
LIMES_LAUNCHER_MCP_INTERNAL_URL="$OFF_URL" \
LIMES_TOOL_PROPOSALS=0 \
  "$CONSOLE" serve >"$TMP/off-console.out" 2>"$TMP/off-console.err" &
OFF_CONSOLE_PID=$!
require_ready "$OFF_URL/api/health" "the console with LIMES_TOOL_PROPOSALS=0 starts" "$TMP/off-console.err" || exit 1
check "off: refresh policy answers 200" "200" "$(refresh_policy_at "$OFF_URL" off-service-token session-off)"
check "off: limes_control is absent from the catalog" "no" \
  "$(catalog_has "$OFF_HOME/mcp/catalogs/session-off.json" tool.propose && echo yes || echo no)"
check "off: POST /mcp answers 200 with a JSON-RPC error naming the disabled capability" "yes" \
  "$(mcp_post_at "$OFF_URL" off-service-token session-off "$(json_propose_body x/tool.manifest.json)" "$TMP/off-propose.json" >/dev/null; grep -qF '"error"' "$TMP/off-propose.json" && grep -qF 'LIMES_TOOL_PROPOSALS' "$TMP/off-propose.json" && echo yes || echo no)"
check "off: the limes_control lease is refused (403)" "403" \
  "$(lease_at "$OFF_URL" off-service-token session-off limes_control)"
check "off: GET /api/tool-proposals answers 200 with an empty list" "0" \
  "$(op_api_at "$OFF_URL" off-operator-token GET "/api/tool-proposals" "" "$TMP/off-list.json" >/dev/null; pyfield "$TMP/off-list.json" tools | python3 -c 'import json,sys; print(len(json.loads(sys.stdin.read() or "[]")))' 2>/dev/null || echo "")"

# --- 6.9 reserved registry names are rejected; the console keeps last good state ---
echo "== Phase 1: reserved operator-registry names =="
RESERVED_PORT=$(free_port)
RESERVED_URL="http://127.0.0.1:$RESERVED_PORT"
LIMES_HOME="$RESERVED_HOME" \
LIMES_CONSOLE_TOKEN=reserved-operator-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$RESERVED_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_CONFIG_FILE="$RESERVED_REGISTRY" \
LIMES_MCP_SECRETS_DIR="" \
LIMES_MCP_INTERNAL_TOKEN=reserved-service-token \
LIMES_LAUNCHER_MCP_INTERNAL_URL="$RESERVED_URL" \
  "$CONSOLE" serve >"$TMP/reserved-console.out" 2>"$TMP/reserved-console.err" &
RESERVED_CONSOLE_PID=$!
require_ready "$RESERVED_URL/api/health" "the console starts with a reserved-name registry (warning, not a crash)" "$TMP/reserved-console.err" || exit 1
reserved_warn=0
reserved_i=0
while [ "$reserved_i" -lt 50 ]; do
  if grep -qF 'reserved for the console control server' "$TMP/reserved-console.err" 2>/dev/null; then
    reserved_warn=1
    break
  fi
  reserved_i=$((reserved_i + 1))
  sleep 0.1
done
check "reserved: the console warns that limes_control is reserved for the control server" "1" "$reserved_warn"
check "reserved: the unusable registry leaves /api/tools empty (disabled, not a crash)" "0" \
  "$(op_api_at "$RESERVED_URL" reserved-operator-token GET "/api/tools" "" "$TMP/reserved-tools.json" >/dev/null; python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("tools",[])))' "$TMP/reserved-tools.json" 2>/dev/null || echo "")"
check "reserved: the console is still healthy" "200" \
  "$(curl -sS -o /dev/null -w '%{http_code}' "$RESERVED_URL/api/health" || true)"

# --- 6.10 LIMES_TOOL_AUTO_GLOBAL=1: empty-permission auto-activation is shared --
echo "== Phase 1: LIMES_TOOL_AUTO_GLOBAL=1 shared auto-activation =="
GLOBAL_DIR_TH_PORT=$(free_port)
GLOBAL_C_PORT=$(free_port)
GLOBAL_GW_PORT=$(free_port)
GLOBAL_URL="http://127.0.0.1:$GLOBAL_C_PORT"
GLOBAL_TOOLHOST_URL="http://127.0.0.1:$GLOBAL_DIR_TH_PORT"
mkdir -p "$GLOBAL_HOME/tools/active"
LIMES_TOOLHOST_STATE="$TMP/toolhost-dir-global-state.json" "$TOOLHOST" serve \
  --tools-dir "$GLOBAL_HOME/tools/active" --listen "127.0.0.1:$GLOBAL_DIR_TH_PORT" \
  >"$TMP/toolhost-dir-global.out" 2>"$TMP/toolhost-dir-global.err" &
DIR_TH_PID2=$!
LIMES_HOME="$GLOBAL_HOME" \
LIMES_CONSOLE_TOKEN=global-operator-token \
LIMES_CONSOLE_LISTEN="127.0.0.1:$GLOBAL_C_PORT" \
LIMES_LAUNCHER=none \
LIMES_MCP_CONFIG_FILE="$GLOBAL_REGISTRY" \
LIMES_MCP_SECRETS_DIR="" \
LIMES_MCP_INTERNAL_TOKEN=global-service-token \
LIMES_LAUNCHER_MCP_INTERNAL_URL="$GLOBAL_URL" \
LIMES_TOOLHOST_URL="$GLOBAL_TOOLHOST_URL" \
LIMES_TOOL_AUTO_GLOBAL=1 \
  "$CONSOLE" serve >"$TMP/global-console.out" 2>"$TMP/global-console.err" &
GLOBAL_CONSOLE_PID=$!
require_ready "http://127.0.0.1:$GLOBAL_DIR_TH_PORT/health" "the shared console's toolhost serves its active dir" "$TMP/toolhost-dir-global.err" || exit 1
require_ready "$GLOBAL_URL/api/health" "the LIMES_TOOL_AUTO_GLOBAL=1 console starts" "$TMP/global-console.err" || exit 1
check "global: refresh policy for the proposer answers 200" "200" "$(refresh_policy_at "$GLOBAL_URL" global-service-token session-global)"
check "global: refresh policy for a different caller answers 200" "200" "$(refresh_policy_at "$GLOBAL_URL" global-service-token session-global-caller)"
check "global: POST /mcp tool.propose answers 200" "200" \
  "$(mcp_post_at "$GLOBAL_URL" global-service-token session-global "$(json_propose_body shared-auto/tool.manifest.json)" "$TMP/global-propose.json")"
GLOBAL_TOOL_ID=""
if extract_mcp_text "$TMP/global-propose.json" "$TMP/global-propose-inner.json"; then
  GLOBAL_TOOL_ID=$(pyfield "$TMP/global-propose-inner.json" candidate.id)
  check "global: pure compute auto-activates shared with no session_id" \
    "$(printf '%s|%s|%s|%s' "$(pyfield "$TMP/global-propose-inner.json" candidate.status)" "$(pyfield "$TMP/global-propose-inner.json" candidate.scope)" "$(pyfield "$TMP/global-propose-inner.json" candidate.session_id)" "$(pyfield "$TMP/global-propose-inner.json" auto_activated)")" \
    "active|shared||true"
else
  bad "global: propose response is not a JSON-RPC result with content text"
fi
tools_check global "$GLOBAL_HOME" "$GLOBAL_HOME/console.db" "$GLOBAL_TOOL_ID"
check "global: refresh policy for the caller after activation answers 200" "200" "$(refresh_policy_at "$GLOBAL_URL" global-service-token session-global-caller)"
check "global: the shared tool appears in another session's catalog (limes_tool_shared_auto_tool)" "yes" \
  "$(catalog_has "$GLOBAL_HOME/mcp/catalogs/session-global-caller.json" shared_auto_tool && echo yes || echo no)"
check "global: a different session may lease the shared tool" "200" \
  "$(lease_at "$GLOBAL_URL" global-service-token session-global-caller limes_tool_shared_auto_tool)"
# Second gateway bound to the caller session, calling through the shared console.
LIMES_API_KEY=dummy \
LIMES_GATEWAY_LISTEN="127.0.0.1:$GLOBAL_GW_PORT" \
LIMES_MCP_SESSION_TOKEN=global-token \
LIMES_CONSOLE_INTERNAL_URL="$GLOBAL_URL" \
LIMES_CONSOLE_INTERNAL_TOKEN=global-service-token \
LIMES_SESSION_ID=session-global-caller \
LIMES_AUDIT_FILE="$GLOBAL_LEDGER" \
  "$GATEWAY" >"$TMP/global-gateway.out" 2>"$TMP/global-gateway.err" &
GLOBAL_GW_PID=$!
require_ready "http://127.0.0.1:$GLOBAL_GW_PORT/health" "the caller's gateway starts for the shared tool" "$TMP/global-gateway.err" || exit 1
if gw_call_at "$GLOBAL_HOME/mcp/catalogs/session-global-caller.json" "$GLOBAL_GW_PORT" global-token limes_tool_shared_auto_tool shared_auto_tool '{"text":"shared"}' "$TMP/call-global.out"; then
  ok "global: the shared tool is callable by another session through gateway -> toolhost"
else
  note_fail "the shared tool call by another session failed" "$TMP/call-global.out.err"
fi
check "global: the shared tool executes and returns tool-loop-ok" "yes" \
  "$(grep -qF 'tool-loop-ok' "$TMP/call-global.out" && echo yes || echo no)"
check "global: the caller's gateway ledger records mcp:limes_tool_shared_auto_tool/shared_auto_tool" "yes" \
  "$(grep -qF 'mcp:limes_tool_shared_auto_tool/shared_auto_tool' "$GLOBAL_LEDGER" && echo yes || echo no)"

if [ "$fails" -eq 0 ]; then
  echo "all tool loop checks passed"
else
  echo "$fails tool loop check(s) failed" >&2
  exit 1
fi
