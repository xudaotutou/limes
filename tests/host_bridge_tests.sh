#!/bin/sh
# Local host bridge (P2, ADR 0034) end-to-end against the built Linux `limes-console bridge`.
#
# The bridge is a person-only, loopback-only HTTP service: a host-owned scripted picker chooses
# folders (the browser cannot name a path), snapshots are walked deterministically with VCS /
# build / secret / symlink skips, and a snapshot can be exported to a folder chosen through the
# same picker with overwrite and changed-since-snapshot confirmation. This suite starts the
# built console binary directly (never through `start`, no container, no browser, no GUI) and
# drives the protocol over 127.0.0.1 with curl:
#
#   cli        missing/invalid token fails closed (exit 2, no state); invalid limit env fails
#   state      <state-file> is 0600 {pid,url,origins,started_at}, no token, pid alive; stdout
#              and /proc/<pid>/cmdline never carry the token; SIGTERM removes the state file
#   auth/CORS  /health public; missing/wrong token 401 + WWW-Authenticate; disallowed Origin
#              403 before auth with no ACAO; allowed preflight 204 CORS; allowed Origin echoes
#              ACAO; no Origin allowed; bad/Host-port 403; JSON errors; 404/405 + Allow
#   snapshot   POST /grants {purpose:"snapshot"} -> summary files/bytes/truncated/skipped;
#              .git/.hg/.svn/.jj, node_modules/target/_build/... skipped, secret files/dirs
#              (case-insensitive names, .env*, id_rsa*, *.pem/*.key/...), symlinks, FIFO and
#              (non-root) unreadable entries skipped; deterministic manifest with SHA-256;
#              no absolute path or token in any response
#   read       GET /grants/{id} manifest; GET file bytes + headers; path traversal/absolute/
#              backslash/NUL refused; same-size and size-changed mutations -> 409; a manifest
#              file replaced by a symlink is not followed and leaks nothing
#   save       POST /grants {purpose:"save"} + plan (no writes): new/overwrite/changed-since-
#              snapshot, symlink parents/targets refused, validation (empty/duplicate/traversal/
#              200-path cap); write confirm=0 conflict 409, confirm=1 overwrite, absent/raw
#              content types, JSON 415, existing directory 409, zero bytes, traversal/symlink
#              escape refused, snapshot skip rules not applied to explicit export paths;
#              same-folder plan marks overwritten and changed-since-snapshot files
#   picker     path/root/folder refused; missing/invalid purpose 400; cancel {cancelled:true};
#              missing/not-a-directory folder refused; one picker at a time 409; no picker
#              available -> 503 (skipped when zenity/kdialog exists so no GUI can open)
#   limits     LIMES_HOST_BRIDGE_MAX_FILES/BYTES/FILE_BYTES -> 413 before any grant (files,
#              total bytes, per-file) and a boundary folder that fits
#
# The suite is offline, deterministic and headless. Run it through `just bridge-test`
# (CONSOLE defaults to the debug console build; build with `just console-dev` or set
# CONSOLE=/path/to/limes-console or LIMES_CONSOLE_BIN).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"

if [ -z "${CONSOLE:-}" ]; then
  if [ -n "${LIMES_CONSOLE_BIN:-}" ]; then
    CONSOLE=$LIMES_CONSOLE_BIN
  elif [ -x "$ROOT/_build/native/debug/build/limes/console/src/src.exe" ]; then
    CONSOLE=$ROOT/_build/native/debug/build/limes/console/src/src.exe
  else
    CONSOLE=$ROOT/build/console/limes-console
  fi
fi
case $CONSOLE in
  /*) ;;
  *) CONSOLE=$ROOT/$CONSOLE ;;
esac
if [ ! -x "$CONSOLE" ]; then
  echo "host_bridge_tests: console binary missing: $CONSOLE" >&2
  echo "  build it with 'just console-dev' (or run 'just bridge-test')" >&2
  exit 1
fi
for tool in curl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "host_bridge_tests: $tool is needed" >&2; exit 1; }
done

TIMEOUT=""
if command -v timeout >/dev/null 2>&1; then TIMEOUT="timeout 10"; fi

checks=0
fails=0
ok() { checks=$((checks + 1)); printf 'ok   %s\n' "$1"; }
bad() { checks=$((checks + 1)); printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }
check_one_of() { # description "a b" actual
  case " $2 " in
    *" $3 "*) ok "$1" ;;
    *) bad "$1: expected one of [$2] got [$3]" ;;
  esac
}

TMP=$(mktemp -d)
PIDS=""
cleanup() {
  set +e
  for pid in $PIDS; do
    kill -KILL "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  chmod -R u+rwX "$TMP" 2>/dev/null || true
  remove_tmp "$TMP"
  return 0
}
trap cleanup EXIT HUP INT TERM

# ---------------------------------------------------------------- helpers -----------------
contains() { # haystack needle -> yes/no
  case "$1" in
    *"$2"*) echo yes ;;
    *) echo no ;;
  esac
}

json_get() { # file dotted-path -> scalar (true/false/null) or compact JSON
  python3 - "$1" "$2" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
for part in sys.argv[2].split("."):
    if isinstance(data, dict) and part in data:
        data = data[part]
    elif isinstance(data, list):
        try:
            data = data[int(part)]
        except Exception:
            print("")
            sys.exit(0)
    else:
        print("")
        sys.exit(0)
if data is None:
    print("null")
elif data is True:
    print("true")
elif data is False:
    print("false")
elif isinstance(data, (dict, list)):
    print(json.dumps(data, separators=(",", ":")))
else:
    print(data)
PY
}
jget() { json_get "$TMP/body" "$1"; }
state_get() { json_get "$1" "$2"; }

json_is() { # expected JSON (semantic comparison against $TMP/body)
  python3 - "$TMP/body" "$1" <<'PY'
import json
import sys
try:
    got = json.load(open(sys.argv[1], encoding="utf-8"))
    want = json.loads(sys.argv[2])
except Exception:
    print("no")
    sys.exit(0)
print("yes" if got == want else "no")
PY
}

json_keys() { # dotted path -> sorted comma-joined keys, or "" when not an object
  python3 - "$TMP/body" "$1" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
path = sys.argv[2]
if path:
    for part in path.split("."):
        if not isinstance(data, dict) or part not in data:
            print("")
            sys.exit(0)
        data = data[part]
print(",".join(sorted(data.keys())) if isinstance(data, dict) else "")
PY
}

# Header value from the last response's header block (case-insensitive name, value preserved).
hdr_get() {
  awk -v want="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" '
    {
      line = $0
      sub(/\r$/, "", line)
      pos = index(line, ":")
      if (pos == 0) next
      name = tolower(substr(line, 1, pos - 1))
      if (name == want) {
        val = substr(line, pos + 1)
        sub(/^[ \t]+/, "", val)
        print val
        exit
      }
    }' "$TMP/hdr" 2>/dev/null
}
hdr_has() { # name needle (case-insensitive)
  v=$(hdr_get "$1" | tr '[:upper:]' '[:lower:]')
  n=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
  contains "$v" "$n"
}

urlenc() {
  python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

is_hex() { # value length -> yes/no (lower-case hex)
  if [ "${#1}" -ne "$2" ]; then echo no; return; fi
  case $1 in
    *[!0-9a-f]*) echo no ;;
    *) echo yes ;;
  esac
}

is_bridge_url() {
  python3 - "$1" <<'PY'
import re
import sys
m = re.fullmatch(r"http://(127\.0\.0\.1|localhost|\[::1\]):([0-9]{1,5})", sys.argv[1])
print("yes" if m and 1 <= int(m.group(2)) <= 65535 else "no")
PY
}

# The bridge process is alive (not a zombie). Linux /proc only; this is a Linux-host suite.
pid_alive() {
  [ -r "/proc/$1/stat" ] || return 1
  st=$(sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $1}' || true)
  [ -n "$st" ] && [ "$st" != "Z" ]
}

file_mode() { stat -c %a "$1" 2>/dev/null || echo missing; }

token_absent() { # token path... -> yes when no path contains the token
  tok=$1
  shift
  if grep -r -q -F -- "$tok" "$@" 2>/dev/null; then echo no; else echo yes; fi
}

wait_for_state() { # state-file pid
  i=0
  while [ "$i" -lt 200 ]; do
    if [ -s "$1" ]; then return 0; fi
    if ! pid_alive "$2"; then return 1; fi
    i=$((i + 1))
    sleep 0.05
  done
  return 1
}

wait_health() { # base-url
  i=0
  while [ "$i" -lt 100 ]; do
    code=$(curl -sS --max-time 2 -o /dev/null -w '%{http_code}' "$1/health" 2>/dev/null || true)
    if [ "$code" = "200" ]; then return 0; fi
    i=$((i + 1))
    sleep 0.05
  done
  return 1
}

# req <method> <url> [curl args...] -> REQ_CODE, $TMP/body, $TMP/hdr
req() {
  REQ_METHOD=$1
  REQ_URL=$2
  shift 2
  REQ_CODE=$(curl -sS --max-time 20 -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' \
    -X "$REQ_METHOD" "$@" "$REQ_URL" 2>"$TMP/curl.err") || REQ_CODE=000
}

check_json_headers() { # label
  check "$1: Content-Type is application/json" "yes" "$(hdr_has content-type application/json)"
  check "$1: Cache-Control is no-store" "yes" "$(hdr_has cache-control no-store)"
  check "$1: X-Content-Type-Options is nosniff" "yes" "$(hdr_has x-content-type-options nosniff)"
}

# Verify the snapshot summary's skipped list against the expected map and check kinds/reasons.
check_snapshot_skipped() { # label body-file expected-file
  out=$(python3 - "$2" "$3" <<'PY'
import json
import sys
body = json.load(open(sys.argv[1], encoding="utf-8"))
exp = json.load(open(sys.argv[2], encoding="utf-8"))["skipped"]
errs = []
summary = body.get("summary") if isinstance(body, dict) else None
if not isinstance(summary, dict):
    print("summary is not an object")
    sys.exit(0)
skipped = summary.get("skipped")
if not isinstance(skipped, list):
    print("summary.skipped is not a list")
    sys.exit(0)
got = {}
for entry in skipped:
    if not isinstance(entry, dict):
        errs.append("skipped entry is not an object: %r" % (entry,))
        continue
    p, r, k = entry.get("path"), entry.get("reason"), entry.get("kind")
    if not isinstance(p, str) or not isinstance(r, str) or k not in ("dir", "file"):
        errs.append("malformed skipped entry: %r" % (entry,))
        continue
    if p in got:
        errs.append("duplicate skipped entry: %s" % p)
        continue
    got[p] = (k, r)
for p in sorted(exp):
    if p not in got:
        errs.append("missing skipped entry: %s (%s)" % (p, exp[p]["reason"]))
        continue
    k, r = got[p]
    if r != exp[p]["reason"]:
        errs.append("skipped %s: reason %r, expected %r" % (p, r, exp[p]["reason"]))
    if exp[p]["kind"] is not None and k != exp[p]["kind"]:
        errs.append("skipped %s: kind %r, expected %r" % (p, k, exp[p]["kind"]))
for p in sorted(got):
    if p not in exp:
        errs.append("unexpected skipped entry: %s (%r)" % (p, got[p]))
print("yes" if not errs else "no")
for e in errs[:25]:
    print("  " + e, file=sys.stderr)
PY
)
  check "$1: skipped entries match the expected VCS/build/secret/symlink/non-regular set" "yes" "$out"
}

# Compare the manifest files array (path,size,sha256) with the fixture's expected list.
manifest_matches() { # body-file expected-file
  python3 - "$1" "$2" <<'PY'
import json
import sys
body = json.load(open(sys.argv[1], encoding="utf-8"))
want = json.load(open(sys.argv[2], encoding="utf-8"))["files"]
files = body.get("files")
if not isinstance(files, list):
    print("no")
    sys.exit(0)
got = [{"path": f.get("path"), "size": f.get("size"), "sha256": f.get("sha256")}
       for f in files if isinstance(f, dict)]
print("yes" if got == want else "no")
if got != want:
    for i in range(max(len(got), len(want))):
        g = got[i] if i < len(got) else None
        w = want[i] if i < len(want) else None
        if g != w:
            print("  index %d: got %r expected %r" % (i, g, w), file=sys.stderr)
PY
}

# ---------------------------------------------------------------- fixtures -----------------
echo "== fixtures =="
PICKER=$TMP/picker.sh
PICKER_STATE=$TMP/picker-state
mkdir -p "$PICKER_STATE" "$TMP/state" "$TMP/nobin" "$TMP/folders"
cat > "$PICKER" <<'PICKER_SCRIPT'
#!/bin/sh
# Host-owned scripted picker for the tests: the target folder is chosen by the test through
# $PICKER_STATE/{snapshot,save} (never by the browser); CANCEL/non-zero/empty means cancel.
state="__PICKER_STATE__"
printf '%s' "${LIMES_HOST_BRIDGE_PURPOSE:-}" > "$state/last-purpose" 2>/dev/null || true
if [ -f "$state/slow" ]; then
  : > "$state/open"
  i=0
  while [ ! -f "$state/release" ] && [ "$i" -lt 1200 ]; do
    sleep 0.05
    i=$((i + 1))
  done
fi
case "${LIMES_HOST_BRIDGE_PURPOSE:-}" in
  snapshot) target=$(cat "$state/snapshot" 2>/dev/null || true) ;;
  save) target=$(cat "$state/save" 2>/dev/null || true) ;;
  *) target=$(cat "$state/default" 2>/dev/null || true) ;;
esac
case "$target" in
  ""|CANCEL) exit 1 ;;
esac
printf '%s\n' "$target"
PICKER_SCRIPT
sed "s|__PICKER_STATE__|$PICKER_STATE|g" "$PICKER" > "$PICKER.tmp"
mv "$PICKER.tmp" "$PICKER"
chmod +x "$PICKER"

SNAP_BASE=$TMP/folders
SNAP=$SNAP_BASE/myfolder
EXPECTED=$TMP/expected-snapshot.json
python3 - "$SNAP" "$EXPECTED" <<'PY'
import hashlib
import json
import os
import sys

root, expected_path = sys.argv[1], sys.argv[2]
os.makedirs(root, exist_ok=True)


def write(rel, data):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path) or root, exist_ok=True)
    with open(path, "wb") as fh:
        fh.write(data)


def mkdir(rel):
    os.makedirs(os.path.join(root, rel), exist_ok=True)


files = {
    "README.md": b"hello from README\n",
    "binary.bin": b"\x00\x01\x02binary\xff\xfe\n",
    "data/empty.txt": b"",
    "docs/note.txt": b"nested note\n",
    "docs/with space.txt": b"space in the name\n",
    "sub/deep/file.txt": b"deep file\n",
}
for rel, data in files.items():
    write(rel, data)
mkdir("emptydir")

vcs_dirs = [".git", ".hg", ".svn", ".jj"]
build_dirs = ["node_modules", "target", "_build", ".mooncakes", "__pycache__", ".venv", "venv", "dist"]
secret_dirs = [".ssh", ".aws", ".gnupg", ".kube"]
secret_files = [
    ".env", ".env.local", ".env.production", ".git-credentials", ".htpasswd", ".netrc",
    ".npmrc", ".pgpass", "ID_RSA", "UPPER.PEM", "cert.p12", "cert.pfx", "credentials",
    "credentials.json", "id_dsa", "id_ecdsa", "id_ed25519", "id_rsa", "secrets.json",
    "server.pem", "tls.key",
]
skipped = {}
for rel in vcs_dirs:
    write(rel + "/config", b"never snapshotted\n")
    skipped[rel] = {"kind": "dir", "reason": "skipped VCS/build directory"}
for rel in build_dirs:
    write(rel + "/output.txt", b"never snapshotted\n")
    skipped[rel] = {"kind": "dir", "reason": "skipped build directory"}
for rel in secret_dirs:
    write(rel + "/secret.txt", b"never snapshotted\n")
    skipped[rel] = {"kind": "dir", "reason": "secret pattern (never snapshotted)"}
for rel in secret_files:
    write(rel, b"never snapshotted\n")
    skipped[rel] = {"kind": "file", "reason": "secret pattern (never snapshotted)"}

os.symlink("README.md", os.path.join(root, "link.txt"))
skipped["link.txt"] = {"kind": None, "reason": "symlink"}
os.symlink("docs", os.path.join(root, "dirlink"))
skipped["dirlink"] = {"kind": None, "reason": "symlink"}
os.mkfifo(os.path.join(root, "pipe.fifo"))
skipped["pipe.fifo"] = {"kind": None, "reason": "not a regular file"}

# A non-root run can make a file and a directory unreadable; as root everything is readable,
# so the `unreadable` skip rule (contract 2.2) is only exercised where the OS enforces it.
if os.geteuid() != 0:
    write("blocked.txt", b"cannot read me\n")
    os.chmod(os.path.join(root, "blocked.txt"), 0)
    skipped["blocked.txt"] = {"kind": "file", "reason": "unreadable"}
    write("blocked-dir/inner.txt", b"cannot read me\n")
    os.chmod(os.path.join(root, "blocked-dir"), 0)
    skipped["blocked-dir"] = {"kind": "dir", "reason": "unreadable"}

entries = []
total = 0
for rel in sorted(files):
    data = files[rel]
    entries.append({"path": rel, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()})
    total += len(data)
json.dump(
    {"files": entries, "bytes": total, "count": len(entries), "skipped": skipped},
    open(expected_path, "w", encoding="utf-8"),
    indent=2,
    sort_keys=True,
)
PY
EXPECTED_FILES=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["count"])' "$EXPECTED")
EXPECTED_BYTES=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["bytes"])' "$EXPECTED")
check "the fixture has six snapshottable regular files" "6" "$EXPECTED_FILES"

# Save destination (separate folder) with a symlink parent, a symlink file and an existing dir.
SAVE_OUT=$TMP/folders/destfolder
OUTSIDE=$TMP/outside
mkdir -p "$SAVE_OUT/adir" "$OUTSIDE"
printf 'OUTSIDE-SECRET-CONTENT\n' > "$OUTSIDE/secret.txt"
ln -s "$OUTSIDE" "$SAVE_OUT/evil"
ln -s "$OUTSIDE/secret.txt" "$SAVE_OUT/link-out.txt"

# The allowed browser origins (the contract's console-origin example) and a disallowed one.
ORIGIN_MAIN="http://127.0.0.1:18991"
ORIGIN_LOCAL="http://localhost:18991"
ORIGIN_BAD="http://evil.example"

TOKEN=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
TOKEN_NP=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
TOKEN_LIM=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
TOKEN_DEF=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
check "generated bridge token is 64 lower-case hex" "yes" "$(is_hex "$TOKEN" 64)"

# ---------------------------------------------------------------- CLI fail-closed ----------
echo "== bridge CLI: token and limit env fail closed =="
ML_STATE=$TMP/state/missing-token.json
rc=0
env -u LIMES_HOST_BRIDGE_TOKEN $TIMEOUT "$CONSOLE" bridge --listen 127.0.0.1:0 \
  --picker "$PICKER" --state-file "$ML_STATE" >"$TMP/cli-missing.out" 2>"$TMP/cli-missing.err" || rc=$?
check "bridge without LIMES_HOST_BRIDGE_TOKEN exits 2" "2" "$rc"
check "bridge without a token writes no state file" "yes" "$([ ! -e "$ML_STATE" ] && echo yes || echo no)"
check "bridge without a token names LIMES_HOST_BRIDGE_TOKEN on stderr" "yes" \
  "$(contains "$(cat "$TMP/cli-missing.err" 2>/dev/null || true)" "LIMES_HOST_BRIDGE_TOKEN")"

BAD_STATE=$TMP/state/invalid-token.json
rc=0
env LIMES_HOST_BRIDGE_TOKEN=abc $TIMEOUT "$CONSOLE" bridge --listen 127.0.0.1:0 \
  --picker "$PICKER" --state-file "$BAD_STATE" >"$TMP/cli-badtoken.out" 2>"$TMP/cli-badtoken.err" || rc=$?
check "bridge with a too-short token exits 2" "2" "$rc"
check "bridge with an invalid token writes no state file" "yes" "$([ ! -e "$BAD_STATE" ] && echo yes || echo no)"
check "bridge with an invalid token does not echo the token" "yes" \
  "$(token_absent abc "$TMP/cli-badtoken.out" "$TMP/cli-badtoken.err")"

NONHEX_TOKEN=$(python3 -c 'print("z" * 64)')
rc=0
env LIMES_HOST_BRIDGE_TOKEN="$NONHEX_TOKEN" $TIMEOUT "$CONSOLE" bridge --listen 127.0.0.1:0 \
  --picker "$PICKER" --state-file "$BAD_STATE" >"$TMP/cli-nonhex.out" 2>"$TMP/cli-nonhex.err" || rc=$?
check "bridge with a 64-char non-hex token exits 2" "2" "$rc"
check "bridge with a non-hex token writes no state file" "yes" "$([ ! -e "$BAD_STATE" ] && echo yes || echo no)"
check "bridge with a non-hex token does not echo the token" "yes" \
  "$(token_absent "$NONHEX_TOKEN" "$TMP/cli-nonhex.out" "$TMP/cli-nonhex.err")"

BADLIM_STATE=$TMP/state/invalid-limit.json
rc=0
env LIMES_HOST_BRIDGE_TOKEN="$TOKEN" LIMES_HOST_BRIDGE_MAX_FILES=abc $TIMEOUT "$CONSOLE" bridge \
  --listen 127.0.0.1:0 --picker "$PICKER" --state-file "$BADLIM_STATE" \
  >"$TMP/cli-badlimit.out" 2>"$TMP/cli-badlimit.err" || rc=$?
if [ "$rc" -eq 124 ]; then
  bad "bridge with an invalid LIMES_HOST_BRIDGE_MAX_FILES starts instead of failing closed"
else
  if [ "$rc" -ne 0 ]; then ok "bridge with an invalid LIMES_HOST_BRIDGE_MAX_FILES exits non-zero"; else bad "bridge with an invalid LIMES_HOST_BRIDGE_MAX_FILES exits non-zero"; fi
fi
check "bridge with an invalid limit writes no state file" "yes" "$([ ! -e "$BADLIM_STATE" ] && echo yes || echo no)"
check "bridge with an invalid limit names the env var on stderr" "yes" \
  "$(contains "$(cat "$TMP/cli-badlimit.err" 2>/dev/null || true)" "LIMES_HOST_BRIDGE_MAX_FILES")"

BADLISTEN_STATE=$TMP/state/bad-listen.json
rc=0
env LIMES_HOST_BRIDGE_TOKEN="$TOKEN" $TIMEOUT "$CONSOLE" bridge --listen 0.0.0.0:0 \
  --picker "$PICKER" --state-file "$BADLISTEN_STATE" >"$TMP/cli-badlisten.out" 2>"$TMP/cli-badlisten.err" || rc=$?
check "bridge refuses a non-loopback --listen (exit 2)" "2" "$rc"
check "bridge refuses a non-loopback --listen without a state file" "yes" "$([ ! -e "$BADLISTEN_STATE" ] && echo yes || echo no)"
check "non-loopback --listen error mentions loopback" "yes" \
  "$(contains "$(cat "$TMP/cli-badlisten.err" 2>/dev/null || true)" "loopback")"

# ---------------------------------------------------------------- main bridge --------------
echo "== start the bridge: state file, health, token, Host and CORS =="
MAIN_STATE=$TMP/state/host-bridge.json
env LIMES_HOST_BRIDGE_TOKEN="$TOKEN" "$CONSOLE" bridge --listen 127.0.0.1:0 \
  --allow-origin "$ORIGIN_MAIN,$ORIGIN_LOCAL" --picker "$PICKER" --state-file "$MAIN_STATE" \
  >"$TMP/bridge.out" 2>"$TMP/bridge.err" &
BRIDGE_PID=$!
PIDS="$PIDS $BRIDGE_PID"
if ! wait_for_state "$MAIN_STATE" "$BRIDGE_PID"; then
  bad "bridge starts and writes its state file"
  printf -- '--- bridge stdout ---\n' >&2
  cat "$TMP/bridge.out" 2>/dev/null >&2 || true
  printf -- '--- bridge stderr ---\n' >&2
  cat "$TMP/bridge.err" 2>/dev/null >&2 || true
  exit 1
fi
ok "bridge starts and writes its state file"
BRIDGE_URL=$(state_get "$MAIN_STATE" url)
BASE_PORT=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.urlsplit(sys.argv[1]).port)' "$BRIDGE_URL")
BASE="http://127.0.0.1:$BASE_PORT"
AUTH="Authorization: Bearer $TOKEN"
check "state file url uses the bound loopback port" "yes" "$(is_bridge_url "$BRIDGE_URL")"
check "state file url equals the actual listen address" "$BASE" "$BRIDGE_URL"
if ! wait_health "$BASE"; then
  bad "bridge answers GET /health"
  printf -- '--- bridge stderr ---\n' >&2
  cat "$TMP/bridge.err" 2>/dev/null >&2 || true
  exit 1
fi
ok "bridge answers GET /health"

check "state file mode is 0600" "600" "$(file_mode "$MAIN_STATE")"
check "state file records the bridge pid" "$BRIDGE_PID" "$(state_get "$MAIN_STATE" pid)"
check "state file pid is alive" "yes" "$(pid_alive "$BRIDGE_PID" && echo yes || echo no)"
check "state file keys are exactly pid,url,origins,started_at" "origins,pid,started_at,url" \
  "$(python3 - "$MAIN_STATE" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
print(",".join(sorted(data.keys())))
PY
)"
state_origins=$(state_get "$MAIN_STATE" origins)
check "state file origins include the console origin" "yes" "$(contains "$state_origins" "$ORIGIN_MAIN")"
check "state file origins include the localhost console origin" "yes" "$(contains "$state_origins" "$ORIGIN_LOCAL")"
check "state file origins exclude the disallowed origin" "no" "$(contains "$state_origins" "evil.example")"
check "state file started_at is a recent unix second" "yes" "$(python3 - "$MAIN_STATE" <<'PY'
import json
import sys
import time
data = json.load(open(sys.argv[1], encoding="utf-8"))
v = data.get("started_at")
print("yes" if isinstance(v, int) and not isinstance(v, bool) and abs(int(time.time()) - v) <= 120 else "no")
PY
)"
check "state file contains no token" "yes" "$(token_absent "$TOKEN" "$MAIN_STATE")"
check "bridge stdout does not print the token" "yes" "$(token_absent "$TOKEN" "$TMP/bridge.out" "$TMP/bridge.err")"
check "bridge stdout reports the listening url" "yes" \
  "$(contains "$(cat "$TMP/bridge.out" 2>/dev/null || true)" "limes-host-bridge listening on $BRIDGE_URL")"
cmdline=$(tr '\0' ' ' < "/proc/$BRIDGE_PID/cmdline" 2>/dev/null || true)
check "the bridge token is not in the process command line" "yes" "$(token_absent "$TOKEN" "/proc/$BRIDGE_PID/cmdline")"
check "the bridge process command line names the bridge command" "yes" "$(contains "$cmdline" "bridge")"

# /health is public, JSON, no-store/nosniff, no CORS headers without Origin, no token.
req GET "$BASE/health"
check "GET /health answers 200 without a token" "200" "$REQ_CODE"
check "GET /health body is the health JSON" "yes" "$(json_is '{"ok":true,"service":"limes-host-bridge"}')"
check_json_headers "GET /health"
check "GET /health has no Access-Control-Allow-Origin without Origin" "" "$(hdr_get access-control-allow-origin)"
check "GET /health exposes no bridge token" "yes" "$(token_absent "$TOKEN" "$TMP/body")"

# Missing / wrong token: 401 + WWW-Authenticate: Bearer, JSON error, no token echo.
req GET "$BASE/grants/00000000000000000000000000000000"
check "GET /grants/{id} without a token answers 401" "401" "$REQ_CODE"
check "401 carries WWW-Authenticate: Bearer" "yes" "$(hdr_has www-authenticate Bearer)"
check_json_headers "401"
check "401 body is a JSON error object" "error" "$(json_keys "")"
check "401 body does not echo the token" "yes" "$(token_absent "$TOKEN" "$TMP/body")"

req GET "$BASE/grants/00000000000000000000000000000000" -H "Authorization: Bearer $(python3 -c 'print("0" * 64)')"
check "GET /grants/{id} with a wrong token answers 401" "401" "$REQ_CODE"
check "wrong-token 401 carries WWW-Authenticate: Bearer" "yes" "$(hdr_has www-authenticate Bearer)"

req GET "$BASE/grants/00000000000000000000000000000000" -H "Authorization: Bearer $TOKEN extra"
check "a malformed bearer header answers 401" "401" "$REQ_CODE"

# Auth before route: unknown route without a token is 401, with a token is 404 JSON.
req GET "$BASE/nope"
check "unknown route without a token answers 401 (auth before route)" "401" "$REQ_CODE"
req GET "$BASE/nope" -H "$AUTH"
check "unknown route with a token answers 404" "404" "$REQ_CODE"
check "unknown route error is {\"error\":\"not found\"}" "yes" "$(json_is '{"error":"not found"}')"
check_json_headers "404"

# Auth before route also means an unknown grant id is 404 only when authenticated.
req GET "$BASE/grants/00000000000000000000000000000000" -H "$AUTH"
check "unknown grant id answers 404" "404" "$REQ_CODE"
check "unknown grant error is a JSON error object" "error" "$(json_keys "")"
check_json_headers "unknown grant 404"
req GET "$BASE/grants/not-a-grant-id" -H "$AUTH"
check "malformed grant id answers 404" "404" "$REQ_CODE"

# Wrong method on a known route: 405 with Allow.
req GET "$BASE/grants" -H "$AUTH"
check "GET /grants answers 405" "405" "$REQ_CODE"
check "405 on /grants carries Allow: POST" "yes" "$(hdr_has allow POST)"
check_json_headers "405"
req DELETE "$BASE/grants/00000000000000000000000000000000" -H "$AUTH"
check "DELETE /grants/{id} answers 405" "405" "$REQ_CODE"
check "405 on /grants/{id} carries Allow: GET" "yes" "$(hdr_has allow GET)"

# CORS: disallowed Origin is 403 before auth/route and carries no ACAO.
req GET "$BASE/grants/00000000000000000000000000000000" -H "$AUTH" -H "Origin: $ORIGIN_BAD"
check "disallowed Origin with a valid token answers 403" "403" "$REQ_CODE"
check "disallowed Origin error is {\"error\":\"origin not allowed\"}" "yes" "$(json_is '{"error":"origin not allowed"}')"
check "disallowed Origin response has no ACAO" "" "$(hdr_get access-control-allow-origin)"
check_json_headers "403"
check "disallowed Origin body does not echo the token" "yes" "$(token_absent "$TOKEN" "$TMP/body")"

req GET "$BASE/grants/00000000000000000000000000000000" -H "Origin: $ORIGIN_BAD"
check "disallowed Origin without a token is still 403 (origin before auth)" "403" "$REQ_CODE"

req GET "$BASE/health" -H "Origin: $ORIGIN_BAD"
check "disallowed Origin on /health answers 403" "403" "$REQ_CODE"
check "disallowed Origin on /health has no ACAO" "" "$(hdr_get access-control-allow-origin)"

# Preflight: allowed origin -> 204 CORS, no auth; disallowed -> 403.
req OPTIONS "$BASE/grants" -H "Origin: $ORIGIN_MAIN" \
  -H 'Access-Control-Request-Method: POST' \
  -H 'Access-Control-Request-Headers: authorization, content-type'
check "allowed preflight answers 204" "204" "$REQ_CODE"
check "preflight echoes ACAO: $ORIGIN_MAIN" "$ORIGIN_MAIN" "$(hdr_get access-control-allow-origin)"
check "preflight Vary includes Origin" "yes" "$(hdr_has vary Origin)"
check "preflight allows GET, POST, OPTIONS" "yes" "$(hdr_has access-control-allow-methods "GET")"
check "preflight allows POST" "yes" "$(hdr_has access-control-allow-methods "POST")"
check "preflight allows OPTIONS" "yes" "$(hdr_has access-control-allow-methods "OPTIONS")"
check "preflight allows authorization header" "yes" "$(hdr_has access-control-allow-headers "authorization")"
check "preflight allows content-type header" "yes" "$(hdr_has access-control-allow-headers "content-type")"
check "preflight Max-Age is 600" "600" "$(hdr_get access-control-max-age)"
check "preflight sends no Allow-Credentials" "" "$(hdr_get access-control-allow-credentials)"
check "preflight body is empty" "0" "$(wc -c < "$TMP/body" | tr -d ' ')"
req OPTIONS "$BASE/grants" -H "Origin: $ORIGIN_BAD" -H 'Access-Control-Request-Method: POST'
check "disallowed preflight answers 403" "403" "$REQ_CODE"
check "disallowed preflight error is {\"error\":\"origin not allowed\"}" "yes" "$(json_is '{"error":"origin not allowed"}')"
check "disallowed preflight has no ACAO" "" "$(hdr_get access-control-allow-origin)"

# Actual request with an allowed Origin echoes CORS; without Origin no CORS header.
req GET "$BASE/grants/00000000000000000000000000000000" -H "$AUTH" -H "Origin: $ORIGIN_LOCAL"
check "request with the localhost Origin answers 404 (allowed)" "404" "$REQ_CODE"
check "allowed request echoes ACAO: $ORIGIN_LOCAL" "$ORIGIN_LOCAL" "$(hdr_get access-control-allow-origin)"
check "allowed request Vary includes Origin" "yes" "$(hdr_has vary Origin)"
check "allowed request has no Allow-Credentials" "" "$(hdr_get access-control-allow-credentials)"

# Host header: loopback names (optional port) pass; anything else is 403.
req GET "$BASE/health" -H "Host: localhost:$BASE_PORT"
check "Host localhost:<port> is accepted" "200" "$REQ_CODE"
req GET "$BASE/health" -H "Host: [::1]:$BASE_PORT"
check "Host [::1]:<port> is accepted" "200" "$REQ_CODE"
req GET "$BASE/health" -H "Host: 127.0.0.1"
check "Host 127.0.0.1 without a port is accepted" "200" "$REQ_CODE"
req GET "$BASE/health" -H "Host: evil.example"
check "Host evil.example answers 403 (DNS rebinding)" "403" "$REQ_CODE"
check "bad Host body is a JSON error object" "error" "$(json_keys "")"
check "bad Host body is not 'not found'" "no" "$(json_is '{"error":"not found"}')"
req GET "$BASE/health" -H "Host: 127.0.0.1:1"
check "Host with the wrong port answers 403" "403" "$REQ_CODE"
req GET "$BASE/grants/00000000000000000000000000000000" -H "$AUTH" -H "Host: evil.example"
check "bad Host with a valid token and path answers 403" "403" "$REQ_CODE"

# ---------------------------------------------------------------- snapshot create ----------
echo "== snapshot: picker grant, deterministic walk, skips and manifest =="
printf '%s\n' "$SNAP" > "$PICKER_STATE/snapshot"
req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
check "POST /grants {purpose:snapshot} answers 200" "200" "$REQ_CODE"
check_json_headers "snapshot create"
cp "$TMP/body" "$TMP/snapshot-create.json"
check "snapshot response keys are exactly grant_id,name,purpose,summary" "grant_id,name,purpose,summary" "$(json_keys "")"
SNAP_ID=$(jget grant_id)
check "snapshot grant_id is 32 lower-case hex" "yes" "$(is_hex "$SNAP_ID" 32)"
check "snapshot purpose is snapshot" "snapshot" "$(jget purpose)"
check "snapshot name is the chosen folder's basename (not a path)" "myfolder" "$(jget name)"
check "snapshot summary keys are exactly files,bytes,skipped,truncated" "bytes,files,skipped,truncated" "$(json_keys summary)"
check "snapshot summary.files is $EXPECTED_FILES" "$EXPECTED_FILES" "$(jget summary.files)"
check "snapshot summary.bytes is $EXPECTED_BYTES" "$EXPECTED_BYTES" "$(jget summary.bytes)"
check "snapshot summary.truncated is false" "false" "$(jget summary.truncated)"
check_snapshot_skipped "snapshot create" "$TMP/body" "$EXPECTED"
check "snapshot response never contains the absolute folder path" "no" "$(contains "$(cat "$TMP/body")" "$SNAP_BASE")"
check "snapshot response does not echo the token" "yes" "$(token_absent "$TOKEN" "$TMP/body")"
check "the picker saw LIMES_HOST_BRIDGE_PURPOSE=snapshot" "snapshot" "$(cat "$PICKER_STATE/last-purpose" 2>/dev/null || true)"
[ "$(is_hex "$SNAP_ID" 32)" = "yes" ] || { bad "cannot continue snapshot checks without a grant id"; exit 1; }

req GET "$BASE/grants/$SNAP_ID" -H "$AUTH"
check "GET /grants/{id} returns the snapshot manifest" "200" "$REQ_CODE"
check "snapshot metadata keys are exactly grant_id,name,purpose,summary,files" "files,grant_id,name,purpose,summary" "$(json_keys "")"
check "snapshot manifest matches the fixture's sorted path/size/sha256 list" "yes" \
  "$(manifest_matches "$TMP/body" "$EXPECTED")"
check "snapshot GET summary equals the create summary" "yes" "$(python3 - "$TMP/body" "$TMP/snapshot-create.json" <<'PY'
import json
import sys
got = json.load(open(sys.argv[1], encoding="utf-8")).get("summary")
want = json.load(open(sys.argv[2], encoding="utf-8")).get("summary")
print("yes" if got == want else "no")
PY
)"
check "snapshot GET never contains the absolute folder path" "no" "$(contains "$(cat "$TMP/body")" "$SNAP_BASE")"

# ---------------------------------------------------------------- snapshot read -----------
echo "== snapshot read: bytes, headers, traversal and changed-since-snapshot =="
req GET "$BASE/grants/$SNAP_ID/files?path=README.md" -H "$AUTH"
check "GET file README.md answers 200" "200" "$REQ_CODE"
check "GET file README.md returns the exact bytes" "yes" "$(cmp -s "$TMP/body" "$SNAP/README.md" && echo yes || echo no)"
check "GET file Content-Type is application/octet-stream" "application/octet-stream" "$(hdr_get content-type)"
check "GET file Content-Length is the manifest size" "$(wc -c < "$SNAP/README.md" | tr -d ' ')" "$(hdr_get content-length)"
check "GET file Content-Disposition is an attachment with the basename" "yes" \
  "$(contains "$(hdr_get content-disposition)" 'attachment; filename="README.md"')"
check "GET file Cache-Control is no-store" "yes" "$(hdr_has cache-control no-store)"
check "GET file X-Content-Type-Options is nosniff" "yes" "$(hdr_has x-content-type-options nosniff)"

req GET "$BASE/grants/$SNAP_ID/files?path=binary.bin" -H "$AUTH"
check "GET binary file answers 200" "200" "$REQ_CODE"
check "GET binary file returns the exact bytes" "yes" "$(cmp -s "$TMP/body" "$SNAP/binary.bin" && echo yes || echo no)"

req GET "$BASE/grants/$SNAP_ID/files?path=data/empty.txt" -H "$AUTH"
check "GET zero-byte file answers 200" "200" "$REQ_CODE"
check "GET zero-byte file returns zero bytes" "0" "$(wc -c < "$TMP/body" | tr -d ' ')"
check "GET zero-byte file Content-Length is 0" "0" "$(hdr_get content-length)"

req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc 'docs/with space.txt')" -H "$AUTH"
check "GET a nested file with a space in its name answers 200" "200" "$REQ_CODE"
check "GET the spaced-name file returns exact bytes" "yes" "$(cmp -s "$TMP/body" "$SNAP/docs/with space.txt" && echo yes || echo no)"
check "GET the spaced-name Content-Disposition uses the basename" "yes" \
  "$(contains "$(hdr_get content-disposition)" 'filename="with space.txt"')"

req GET "$BASE/grants/$SNAP_ID/files?path=sub/deep/file.txt" -H "$AUTH"
check "GET a nested file answers 200" "200" "$REQ_CODE"
check "GET the nested file returns exact bytes" "yes" "$(cmp -s "$TMP/body" "$SNAP/sub/deep/file.txt" && echo yes || echo no)"
check "GET the nested Content-Disposition uses the basename" "yes" \
  "$(contains "$(hdr_get content-disposition)" 'filename="file.txt"')"

# Traversal / absolute / backslash / NUL / not-in-manifest requests are refused.
req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc '../README.md')" -H "$AUTH"
check_one_of "GET file with ../ traversal is refused" "400 404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc '/etc/passwd')" -H "$AUTH"
check_one_of "GET file with an absolute path is refused" "400 404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc 'docs/../README.md')" -H "$AUTH"
check_one_of "GET file with a non-normalized .. segment is refused" "400 404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc 'docs\note.txt')" -H "$AUTH"
check_one_of "GET file with a backslash is refused" "400 404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files?path=README.md%00" -H "$AUTH"
check_one_of "GET file with a NUL byte is refused" "400 404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files?path=" -H "$AUTH"
check_one_of "GET file with an empty path is refused" "400 404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files" -H "$AUTH"
check_one_of "GET file with no path parameter is refused" "400 404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc 'not-in-manifest.txt')" -H "$AUTH"
check "GET file for a path that is not in the manifest answers 404" "404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc '.env')" -H "$AUTH"
check_one_of "GET file for a skipped secret path is refused" "400 404" "$REQ_CODE"
req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc 'link.txt')" -H "$AUTH"
check_one_of "GET file for a skipped symlink path is refused" "400 404" "$REQ_CODE"

# Same-size content change (hash differs, size identical) is a 409 fact.
python3 - "$SNAP/docs/with space.txt" <<'PY'
import sys
p = sys.argv[1]
data = open(p, "rb").read()
assert len(data) == len(b"SPACE IN THE NAME\n")
open(p, "wb").write(b"SPACE IN THE NAME\n")
PY
req GET "$BASE/grants/$SNAP_ID/files?path=$(urlenc 'docs/with space.txt')" -H "$AUTH"
check "GET file changed with the same size answers 409" "409" "$REQ_CODE"
check "same-size change error says the file changed since snapshot" "yes" \
  "$(contains "$(jget error)" "file changed since snapshot")"
check "same-size change error names the path" "yes" "$(contains "$(jget error)" "docs/with space.txt")"
check "changed-since-snapshot 409 returns JSON headers" "yes" "$(hdr_has content-type application/json)"
check "changed-since-snapshot 409 returns no file bytes" "no" "$(contains "$(cat "$TMP/body")" "SPACE IN THE NAME")"

# Size change is also a 409.
printf 'nested note changed\n' > "$SNAP/docs/note.txt"
req GET "$BASE/grants/$SNAP_ID/files?path=docs/note.txt" -H "$AUTH"
check "GET file changed in size answers 409" "409" "$REQ_CODE"
check "size change error says the file changed since snapshot" "yes" \
  "$(contains "$(jget error)" "file changed since snapshot")"
check "changed file returns no stale bytes" "no" "$(contains "$(cat "$TMP/body")" "nested note changed")"

# A manifest file replaced by a symlink after the snapshot is not followed and leaks nothing.
printf 'OUTSIDE-SECRET-CONTENT\n' > "$TMP/outside-secret.txt"
rm "$SNAP/binary.bin"
ln -s "$TMP/outside-secret.txt" "$SNAP/binary.bin"
req GET "$BASE/grants/$SNAP_ID/files?path=binary.bin" -H "$AUTH"
if [ "$REQ_CODE" = "200" ]; then
  bad "GET file replaced by a symlink is refused (got 200)"
else
  ok "GET file replaced by a symlink is refused (got $REQ_CODE)"
fi
check "a symlink-replaced manifest file leaks no outside bytes" "no" "$(contains "$(cat "$TMP/body")" "OUTSIDE-SECRET-CONTENT")"
check "a symlink-replaced manifest file returns a JSON error" "error" "$(json_keys "")"

# ---------------------------------------------------------------- save grant + plan ------
echo "== export: save grant, plan and confirmation facts =="
printf '%s\n' "$SAVE_OUT" > "$PICKER_STATE/save"
req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"save"}'
check "POST /grants {purpose:save} answers 200" "200" "$REQ_CODE"
check "save response keys are exactly grant_id,name,purpose,summary" "grant_id,name,purpose,summary" "$(json_keys "")"
SAVE_ID=$(jget grant_id)
check "save grant_id is 32 lower-case hex" "yes" "$(is_hex "$SAVE_ID" 32)"
check "save purpose is save" "save" "$(jget purpose)"
check "save name is the destination folder's basename" "destfolder" "$(jget name)"
check "save summary is the empty object" "{}" "$(jget summary)"
check "save response never contains the absolute destination path" "no" "$(contains "$(cat "$TMP/body")" "$SAVE_OUT")"
check "the picker saw LIMES_HOST_BRIDGE_PURPOSE=save" "save" "$(cat "$PICKER_STATE/last-purpose" 2>/dev/null || true)"
[ "$(is_hex "$SAVE_ID" 32)" = "yes" ] || { bad "cannot continue save checks without a grant id"; exit 1; }

req GET "$BASE/grants/$SAVE_ID" -H "$AUTH"
check "GET /grants/{id} for a save grant answers 200" "200" "$REQ_CODE"
check "save metadata keys are exactly grant_id,name,purpose,summary" "grant_id,name,purpose,summary" "$(json_keys "")"
check "save metadata purpose is save" "save" "$(jget purpose)"
check "save metadata name is the destination basename" "destfolder" "$(jget name)"
check "save metadata summary is the empty object" "{}" "$(jget summary)"

req GET "$BASE/grants/$SAVE_ID/files?path=x.txt" -H "$AUTH"
check "GET file on a save grant answers 409 (snapshot only)" "409" "$REQ_CODE"
check_json_headers "save grant GET file 409"

req POST "$BASE/grants/$SNAP_ID/plan" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"paths":["README.md"]}'
check "POST plan on a snapshot grant answers 409 (save only)" "409" "$REQ_CODE"
check_json_headers "snapshot grant plan 409"

plan_paths() { # grant-id path...
  gid=$1
  shift
  body=$(python3 -c 'import json,sys; print(json.dumps({"paths": sys.argv[1:]}))' "$@")
  req POST "$BASE/grants/$gid/plan" -H "$AUTH" -H 'Content-Type: application/json' --data-binary "$body"
}

# Plan on an empty destination: nothing exists, nothing is written, no confirmation needed.
plan_paths "$SAVE_ID" "outputs/report.md" "new.txt"
check "POST plan on a new destination answers 200" "200" "$REQ_CODE"
check "plan response keys are exactly files,overwrites,changed_since_snapshot,requires_confirmation" \
  "changed_since_snapshot,files,overwrites,requires_confirmation" "$(json_keys "")"
check "plan reports both files as new and requires no confirmation" "yes" \
  "$(json_is '{"files":[{"path":"outputs/report.md","exists":false,"changed_since_snapshot":false},{"path":"new.txt","exists":false,"changed_since_snapshot":false}],"overwrites":[],"changed_since_snapshot":[],"requires_confirmation":false}')"
check "plan writes nothing (no outputs/ dir, no new.txt)" "yes" \
  "$([ ! -e "$SAVE_OUT/outputs" ] && [ ! -e "$SAVE_OUT/new.txt" ] && echo yes || echo no)"

# Plan rejects traversal, absolute, backslash, empty, duplicate and oversize path lists.
plan_bad() { # description json-body
  req POST "$BASE/grants/$SAVE_ID/plan" -H "$AUTH" -H 'Content-Type: application/json' --data-binary "$2"
  check "$1" "400" "$REQ_CODE"
  check "$1: error is a JSON error object" "error" "$(json_keys "")"
}
plan_bad "plan rejects an empty path list" '{"paths":[]}'
plan_bad "plan rejects a missing paths field" '{}'
plan_bad "plan rejects a non-list paths field" '{"paths":"x"}'
plan_bad "plan rejects an empty path string" '{"paths":[""]}'
plan_bad "plan rejects ../ traversal" '{"paths":["../escape.txt"]}'
plan_bad "plan rejects an absolute path" '{"paths":["/tmp/escape.txt"]}'
plan_bad "plan rejects a non-normalized .. segment" '{"paths":["a/../b.txt"]}'
plan_bad "plan rejects a backslash path" '{"paths":["a\\b.txt"]}'
plan_bad "plan rejects a NUL byte in a path" '{"paths":["a\u0000b.txt"]}'
plan_bad "plan rejects duplicate paths" '{"paths":["dup.txt","dup.txt"]}'
PLAN201=$(python3 -c 'import json; print(json.dumps({"paths": ["p%03d.txt" % i for i in range(201)]}))')
plan_bad "plan rejects more than 200 paths" "$PLAN201"
PLAN200=$(python3 -c 'import json; print(json.dumps({"paths": ["p%03d.txt" % i for i in range(200)]}))')
req POST "$BASE/grants/$SAVE_ID/plan" -H "$AUTH" -H 'Content-Type: application/json' --data-binary "$PLAN200"
check "plan accepts exactly 200 paths" "200" "$REQ_CODE"
check "plan with 200 new paths needs no confirmation" "false" "$(jget requires_confirmation)"

# Symlink parents/targets are refused by plan and nothing is written outside.
plan_paths "$SAVE_ID" "evil/pwn.txt"
check "plan refuses a path through a symlinked parent directory" "400" "$REQ_CODE"
check "symlink-parent plan error names the refusal" "yes" "$(contains "$(jget error)" "refusing to write through a symlink")"
plan_paths "$SAVE_ID" "link-out.txt"
check "plan refuses a symlink target file" "400" "$REQ_CODE"
check "symlink-target plan error names the refusal" "yes" "$(contains "$(jget error)" "refusing to write through a symlink")"
check "plan through symlinks wrote nothing outside the destination" "yes" \
  "$([ ! -e "$OUTSIDE/pwn.txt" ] && [ "$(cat "$OUTSIDE/secret.txt")" = "OUTSIDE-SECRET-CONTENT" ] && echo yes || echo no)"

# ---------------------------------------------------------------- export writes -----------
echo "== export writes: conflicts, overwrite confirmation, content types and escapes =="
printf 'report v1\n' > "$TMP/write-body"
write_path() { # grant-id path confirm body-file content-type ("-" = omit header)
  gid=$1
  p=$2
  conf=$3
  bf=$4
  ct=$5
  if [ "$ct" = "-" ]; then
    REQ_CODE=$(curl -sS --max-time 20 -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' -X POST \
      -H "$AUTH" -H 'Content-Type:' --data-binary @"$bf" \
      "$BASE/grants/$gid/files?path=$(urlenc "$p")&confirm=$conf" 2>"$TMP/curl.err") || REQ_CODE=000
  else
    REQ_CODE=$(curl -sS --max-time 20 -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' -X POST \
      -H "$AUTH" -H "Content-Type: $ct" --data-binary @"$bf" \
      "$BASE/grants/$gid/files?path=$(urlenc "$p")&confirm=$conf" 2>"$TMP/curl.err") || REQ_CODE=000
  fi
}

write_path "$SAVE_ID" "outputs/report.md" 0 "$TMP/write-body" "application/octet-stream"
check "first write to a new path answers 200" "200" "$REQ_CODE"
check "first write reports path, bytes and overwritten:false" "yes" \
  "$(json_is '{"path":"outputs/report.md","bytes":10,"overwritten":false}')"
check "first write created the file with exact bytes" "yes" \
  "$(cmp -s "$SAVE_OUT/outputs/report.md" "$TMP/write-body" && echo yes || echo no)"
check_json_headers "first write"

# Plan now sees the existing target and requires confirmation.
plan_paths "$SAVE_ID" "outputs/report.md"
check "plan after a write answers 200" "200" "$REQ_CODE"
check "plan marks the written target as an overwrite needing confirmation" "yes" \
  "$(json_is '{"files":[{"path":"outputs/report.md","exists":true,"changed_since_snapshot":false}],"overwrites":["outputs/report.md"],"changed_since_snapshot":[],"requires_confirmation":true}')"

printf 'report v2\n' > "$TMP/write-body"
write_path "$SAVE_ID" "outputs/report.md" 0 "$TMP/write-body" "application/octet-stream"
check "overwriting without confirm=1 answers 409" "409" "$REQ_CODE"
check "conflict error is the exists message" "file exists: outputs/report.md; set confirm=1 to overwrite" "$(jget error)"
check "conflict body lists the conflicting path" "yes" "$(contains "$(jget conflicts)" "outputs/report.md")"
check "conflict body has an empty changed_since_snapshot list" "[]" "$(jget changed_since_snapshot)"
check "conflict left the existing bytes untouched" "yes" "$(cmp -s "$SAVE_OUT/outputs/report.md" "$TMP/write-body" && echo no || echo yes)"
check "conflict did not replace the file with v2" "no" "$(contains "$(cat "$SAVE_OUT/outputs/report.md")" "v2")"

write_path "$SAVE_ID" "outputs/report.md" 1 "$TMP/write-body" "application/octet-stream"
check "overwriting with confirm=1 answers 200" "200" "$REQ_CODE"
check "confirm=1 reports overwritten:true" "yes" \
  "$(json_is '{"path":"outputs/report.md","bytes":10,"overwritten":true}')"
check "confirm=1 replaced the file atomically with the new bytes" "yes" \
  "$(cmp -s "$SAVE_OUT/outputs/report.md" "$TMP/write-body" && echo yes || echo no)"

# Zero-byte export is allowed.
: > "$TMP/write-empty"
write_path "$SAVE_ID" "empty.txt" 0 "$TMP/write-empty" "application/octet-stream"
check "zero-byte write answers 200" "200" "$REQ_CODE"
check "zero-byte write reports bytes:0 and overwritten:false" "yes" \
  "$(json_is '{"path":"empty.txt","bytes":0,"overwritten":false}')"
check "zero-byte write created an empty file" "yes" \
  "$([ -f "$SAVE_OUT/empty.txt" ] && [ ! -s "$SAVE_OUT/empty.txt" ] && echo yes || echo no)"

# Absent Content-Type is treated as raw bytes.
printf 'raw without a content type\n' > "$TMP/write-raw"
write_path "$SAVE_ID" "raw-no-type.txt" 0 "$TMP/write-raw" "-"
check "write with no Content-Type answers 200" "200" "$REQ_CODE"
check "write with no Content-Type wrote the exact bytes" "yes" \
  "$(cmp -s "$SAVE_OUT/raw-no-type.txt" "$TMP/write-raw" && echo yes || echo no)"

# Binary bytes survive.
printf '\000\001\377\376binary\n' > "$TMP/write-bin"
write_path "$SAVE_ID" "nested/dir/raw.bin" 0 "$TMP/write-bin" "application/octet-stream"
check "binary write to a new nested path answers 200" "200" "$REQ_CODE"
check "binary write reports the byte count" "$(wc -c < "$TMP/write-bin" | tr -d ' ')" "$(jget bytes)"
check "binary write preserved every byte" "yes" \
  "$(cmp -s "$SAVE_OUT/nested/dir/raw.bin" "$TMP/write-bin" && echo yes || echo no)"

# JSON body -> 415; nothing written.
printf '{"path":"json-refused.txt"}\n' > "$TMP/write-json"
write_path "$SAVE_ID" "json-refused.txt" 0 "$TMP/write-json" "application/json"
check "a JSON body on the raw file route answers 415" "415" "$REQ_CODE"
check "415 body is a JSON error object" "error" "$(json_keys "")"
check "415 wrote no file" "yes" "$([ ! -e "$SAVE_OUT/json-refused.txt" ] && echo yes || echo no)"

# Existing directory target -> 409.
printf 'not a file\n' > "$TMP/write-body"
write_path "$SAVE_ID" "adir" 0 "$TMP/write-body" "application/octet-stream"
check "writing onto an existing directory answers 409" "409" "$REQ_CODE"
check "dir-conflict error is a JSON error object" "error" "$(json_keys "")"
check "dir-conflict left the directory in place" "yes" "$([ -d "$SAVE_OUT/adir" ] && echo yes || echo no)"

# Path escapes and symlink writes are refused; nothing appears outside the destination.
printf 'escape\n' > "$TMP/write-body"
for badpath in "../escape.txt" "/tmp/escape.txt" "a/../../escape.txt" "a\\b.txt"; do
  write_path "$SAVE_ID" "$badpath" 0 "$TMP/write-body" "application/octet-stream"
  check "write refuses path [$badpath] with 400" "400" "$REQ_CODE"
  check "write refusal for [$badpath] is a JSON error object" "error" "$(json_keys "")"
done
write_path "$SAVE_ID" "evil/pwn.txt" 0 "$TMP/write-body" "application/octet-stream"
check "write through a symlinked parent directory answers 400" "400" "$REQ_CODE"
check "symlink-parent write error names the refusal" "yes" "$(contains "$(jget error)" "refusing to write through a symlink")"
write_path "$SAVE_ID" "link-out.txt" 0 "$TMP/write-body" "application/octet-stream"
check "write to a symlink target answers 400" "400" "$REQ_CODE"
check "symlink-target write error names the refusal" "yes" "$(contains "$(jget error)" "refusing to write through a symlink")"
write_path "$SAVE_ID" "outputs/report.md/child.txt" 0 "$TMP/write-body" "application/octet-stream"
check "write whose parent is a regular file answers 400" "400" "$REQ_CODE"
check "escaped writes created nothing outside the destination" "yes" \
  "$([ ! -e "$TMP/folders/escape.txt" ] && [ ! -e "$TMP/escape.txt" ] && [ ! -e "$OUTSIDE/pwn.txt" ] && [ "$(cat "$OUTSIDE/secret.txt")" = "OUTSIDE-SECRET-CONTENT" ] && echo yes || echo no)"
write_path "$SAVE_ID" "" 0 "$TMP/write-body" "application/octet-stream"
check "write with an empty path answers 400" "400" "$REQ_CODE"
REQ_CODE=$(curl -sS --max-time 20 -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' -X POST \
  -H "$AUTH" -H 'Content-Type: application/octet-stream' --data-binary @"$TMP/write-body" \
  "$BASE/grants/$SAVE_ID/files?path=bad%00name.txt&confirm=0" 2>"$TMP/curl.err") || REQ_CODE=000
check "write with a NUL byte in the path answers 400" "400" "$REQ_CODE"

# Export does NOT apply the snapshot skip rules: the person explicitly chose these paths.
write_path "$SAVE_ID" ".env" 0 "$TMP/write-body" "application/octet-stream"
check "explicit export of .env is allowed (snapshot skip rules do not apply)" "200" "$REQ_CODE"
write_path "$SAVE_ID" "node_modules/generated/tool.js" 0 "$TMP/write-body" "application/octet-stream"
check "explicit export under node_modules is allowed" "200" "$REQ_CODE"
check "both explicitly exported files exist in the destination" "yes" \
  "$([ -f "$SAVE_OUT/.env" ] && [ -f "$SAVE_OUT/node_modules/generated/tool.js" ] && echo yes || echo no)"

# Unknown grants and wrong methods on the export routes.
req POST "$BASE/grants/00000000000000000000000000000000/plan" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"paths":["a.txt"]}'
check "plan on an unknown grant answers 404" "404" "$REQ_CODE"
write_path "00000000000000000000000000000000" "a.txt" 0 "$TMP/write-body" "application/octet-stream"
check "write on an unknown grant answers 404" "404" "$REQ_CODE"
req PUT "$BASE/grants/$SAVE_ID/files?path=a.txt&confirm=0" -H "$AUTH" -H 'Content-Type: application/octet-stream' --data-binary 'x'
check "PUT on the file write route answers 405" "405" "$REQ_CODE"
check "405 on the file route carries Allow: POST" "yes" "$(hdr_has allow POST)"
req DELETE "$BASE/grants/$SAVE_ID/plan" -H "$AUTH"
check "DELETE on the plan route answers 405" "405" "$REQ_CODE"
check "405 on the plan route carries Allow: POST" "yes" "$(hdr_has allow POST)"

# ---------------------------------------------------------------- same-folder snapshot --
echo "== export into the snapshotted folder: changed-since-snapshot confirmation =="
printf '%s\n' "$SNAP" > "$PICKER_STATE/save"
req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"save"}'
check "save grant choosing the snapshotted folder answers 200" "200" "$REQ_CODE"
SAME_ID=$(jget grant_id)
check "same-folder save grant id is 32 lower-case hex" "yes" "$(is_hex "$SAME_ID" 32)"
check "same-folder save name is the snapshotted folder's basename" "myfolder" "$(jget name)"
check "same-folder save purpose is save" "save" "$(jget purpose)"
[ "$(is_hex "$SAME_ID" 32)" = "yes" ] || { bad "cannot continue same-folder save checks without a grant id"; exit 1; }

plan_paths "$SAME_ID" "README.md" "docs/note.txt" "data/empty.txt" "docs/with space.txt" "new.txt"
check "same-folder plan answers 200" "200" "$REQ_CODE"
check "same-folder plan reports exists/changed facts for every path" "yes" \
  "$(python3 - "$TMP/body" <<'PY'
import json
import sys
body = json.load(open(sys.argv[1], encoding="utf-8"))
errs = []
files = body.get("files")
if not isinstance(files, list):
    errs.append("files is not a list")
else:
    by = {f.get("path"): f for f in files if isinstance(f, dict)}
    want = [("README.md", True, False), ("docs/note.txt", True, True), ("data/empty.txt", True, False), ("docs/with space.txt", True, True), ("new.txt", False, False)]
    for p, ex, ch in want:
        got = by.get(p)
        if got is None:
            errs.append("missing file entry %s" % p)
            continue
        if got.get("exists") is not ex:
            errs.append("%s exists %r != %r" % (p, got.get("exists"), ex))
        if got.get("changed_since_snapshot") is not ch:
            errs.append("%s changed %r != %r" % (p, got.get("changed_since_snapshot"), ch))
    if len(by) != len(want):
        errs.append("unexpected file entries: %r" % sorted(by))
over = body.get("overwrites")
if not isinstance(over, list):
    errs.append("overwrites is not a list")
else:
    for p in ("README.md", "data/empty.txt"):
        if p not in over:
            errs.append("overwrites missing %s" % p)
    if "new.txt" in over:
        errs.append("overwrites wrongly includes new.txt")
cs = body.get("changed_since_snapshot")
if not isinstance(cs, list):
    errs.append("changed_since_snapshot is not a list")
else:
    for p in ("docs/note.txt", "docs/with space.txt"):
        if p not in cs:
            errs.append("changed_since_snapshot missing %s" % p)
    for p in ("README.md", "data/empty.txt", "new.txt"):
        if p in cs:
            errs.append("changed_since_snapshot wrongly includes %s" % p)
if body.get("requires_confirmation") is not True:
    errs.append("requires_confirmation %r != True" % body.get("requires_confirmation"))
print("yes" if not errs else "no")
for e in errs:
    print("  " + e, file=sys.stderr)
PY
)"

# Unchanged existing file: confirm=0 is a 409 conflict; confirm=1 overwrites.
printf 'README export\n' > "$TMP/write-body"
write_path "$SAME_ID" "README.md" 0 "$TMP/write-body" "application/octet-stream"
check "same-folder overwrite without confirm=1 answers 409" "409" "$REQ_CODE"
check "same-folder conflict error is the exists message" "file exists: README.md; set confirm=1 to overwrite" "$(jget error)"
check "same-folder conflict lists README.md in conflicts" "yes" "$(contains "$(jget conflicts)" "README.md")"
check "same-folder conflict left the source file untouched" "yes" \
  "$([ "$(cat "$SNAP/README.md")" = "hello from README" ] && echo yes || echo no)"
write_path "$SAME_ID" "README.md" 1 "$TMP/write-body" "application/octet-stream"
check "same-folder overwrite with confirm=1 answers 200" "200" "$REQ_CODE"
check "same-folder overwrite reports overwritten:true" "true" "$(jget overwritten)"
check "same-folder overwrite replaced the file" "yes" \
  "$([ "$(cat "$SNAP/README.md")" = "README export" ] && echo yes || echo no)"

# Changed-since-snapshot file: confirm=0 is a 409 carrying changed_since_snapshot; confirm=1 writes.
printf 'note export\n' > "$TMP/write-body"
write_path "$SAME_ID" "docs/note.txt" 0 "$TMP/write-body" "application/octet-stream"
check "changed-since-snapshot write without confirm=1 answers 409" "409" "$REQ_CODE"
check "changed-since-snapshot conflict lists the path in changed_since_snapshot" "yes" \
  "$(contains "$(jget changed_since_snapshot)" "docs/note.txt")"
check "changed-since-snapshot conflict error is an error message" "yes" \
  "$(python3 - "$TMP/body" <<'PY'
import json
import sys
err = json.load(open(sys.argv[1], encoding="utf-8")).get("error", "")
print("yes" if isinstance(err, str) and ("changed since snapshot" in err or "file exists" in err) else "no")
PY
)"
check "changed-since-snapshot conflict left the source file untouched" "yes" \
  "$([ "$(cat "$SNAP/docs/note.txt")" = "nested note changed" ] && echo yes || echo no)"
write_path "$SAME_ID" "docs/note.txt" 1 "$TMP/write-body" "application/octet-stream"
check "changed-since-snapshot write with confirm=1 answers 200" "200" "$REQ_CODE"
check "changed-since-snapshot overwrite reports overwritten:true" "true" "$(jget overwritten)"
check "changed-since-snapshot write replaced the file with the exported bytes" "yes" \
  "$(cmp -s "$SNAP/docs/note.txt" "$TMP/write-body" && echo yes || echo no)"

# Another changed file (same-size hash change) behaves the same.
printf 'space export\n' > "$TMP/write-body"
write_path "$SAME_ID" "docs/with space.txt" 0 "$TMP/write-body" "application/octet-stream"
check "same-size changed file without confirm=1 answers 409" "409" "$REQ_CODE"
check "same-size changed file conflict lists it in changed_since_snapshot" "yes" \
  "$(contains "$(jget changed_since_snapshot)" "docs/with space.txt")"
write_path "$SAME_ID" "docs/with space.txt" 1 "$TMP/write-body" "application/octet-stream"
check "same-size changed file with confirm=1 answers 200" "200" "$REQ_CODE"
check "same-size changed file replaced" "yes" \
  "$(cmp -s "$SNAP/docs/with space.txt" "$TMP/write-body" && echo yes || echo no)"

# A brand-new path writes without confirmation.
printf 'new file\n' > "$TMP/write-body"
write_path "$SAME_ID" "new.txt" 0 "$TMP/write-body" "application/octet-stream"
check "same-folder new file without confirm answers 200" "200" "$REQ_CODE"
check "same-folder new file reports overwritten:false" "false" "$(jget overwritten)"
check "same-folder new file was created" "yes" "$([ -f "$SNAP/new.txt" ] && echo yes || echo no)"

# ---------------------------------------------------------------- picker rules -----------
echo "== picker: browser paths refused, cancel, bad folders and one-at-a-time =="
for field in path root folder; do
  req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' \
    --data-binary "{\"purpose\":\"snapshot\",\"$field\":\"/etc\"}"
  check "POST /grants with a browser [$field] field answers 400" "400" "$REQ_CODE"
  check "browser [$field] error is the picker-only message" "yes" \
    "$(json_is '{"error":"the bridge chooses folders only through the host picker"}')"
done
for badbody in '{}' '{"purpose":"other"}' '{"purpose":1}' '{"purpose":null}' '{' '[]'; do
  req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary "$badbody"
  check "POST /grants with invalid body [$badbody] answers 400" "400" "$REQ_CODE"
  check "invalid body [$badbody] is a JSON error object" "error" "$(json_keys "")"
done

# Cancel: picker exits non-zero / empty stdout -> {cancelled:true}, no grant.
printf 'CANCEL\n' > "$PICKER_STATE/snapshot"
req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
check "picker cancel answers 200" "200" "$REQ_CODE"
check "picker cancel body is exactly {\"cancelled\":true}" "yes" "$(json_is '{"cancelled":true}')"
printf '\n' > "$PICKER_STATE/snapshot"
req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
check "picker empty output answers 200" "200" "$REQ_CODE"
check "picker empty output is cancelled too" "yes" "$(json_is '{"cancelled":true}')"

# A missing folder or a file instead of a folder is refused, never granted.
printf '%s\n' "$TMP/folders/does-not-exist" > "$PICKER_STATE/snapshot"
req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
check_one_of "picker choosing a missing folder is refused" "400 503" "$REQ_CODE"
check "missing-folder response has no grant_id" "" "$(jget grant_id)"
check "missing-folder response is a JSON error object" "error" "$(json_keys "")"
printf '%s\n' "$SNAP/README.md" > "$PICKER_STATE/snapshot"
req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
check_one_of "picker choosing a regular file is refused" "400 503" "$REQ_CODE"
check "file-instead-of-folder response has no grant_id" "" "$(jget grant_id)"
printf '%s\n' "$SNAP" > "$PICKER_STATE/snapshot"

# One picker at a time: while a picker is open, a second POST /grants is 409.
rm -f "$PICKER_STATE/open" "$PICKER_STATE/release"
: > "$PICKER_STATE/slow"
curl -sS --max-time 20 -D "$TMP/slow.hdr" -o "$TMP/slow.body" -w '%{http_code}' -X POST \
  -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}' \
  "$BASE/grants" >"$TMP/slow.code" 2>"$TMP/slow.err" &
SLOW_PID=$!
PIDS="$PIDS $SLOW_PID"
opened=0
i=0
while [ "$i" -lt 100 ]; do
  if [ -f "$PICKER_STATE/open" ]; then opened=1; break; fi
  i=$((i + 1))
  sleep 0.05
done
if [ "$opened" != "1" ]; then
  bad "the first picker opened while the request waits (no open marker)"
else
  ok "the first picker opened while the request waits"
fi
req POST "$BASE/grants" -H "$AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}' --max-time 5
check "a second POST /grants while the picker is open answers 409" "409" "$REQ_CODE"
check "concurrent-picker error says a picker is already open" "yes" \
  "$(contains "$(jget error)" "a folder picker is already open")"
rm -f "$PICKER_STATE/slow"
: > "$PICKER_STATE/release"
wait "$SLOW_PID" 2>/dev/null || true
SLOW_CODE=$(cat "$TMP/slow.code" 2>/dev/null || true)
check "the first picker request completes with 200 after the picker closes" "200" "$SLOW_CODE"
check "the first picker request returned a 32-hex grant id" "yes" \
  "$(is_hex "$(json_get "$TMP/slow.body" grant_id)" 32)"
rm -f "$PICKER_STATE/open" "$PICKER_STATE/release" "$PICKER_STATE/slow"

# No picker available: an empty PATH and no --picker/LIMES_HOST_BRIDGE_PICKER -> 503.
picker_available=0
if command -v zenity >/dev/null 2>&1 || command -v kdialog >/dev/null 2>&1; then picker_available=1; fi
for abs in /usr/bin/zenity /usr/bin/kdialog /usr/local/bin/zenity /usr/local/bin/kdialog /snap/bin/zenity; do
  if [ -x "$abs" ]; then picker_available=1; fi
done
if [ "$picker_available" = "1" ]; then
  printf 'note: zenity/kdialog is installed on this host; skipping the no-picker 503 check so no GUI can open\n'
else
  NP_STATE=$TMP/state/nopicker.json
  env -u LIMES_HOST_BRIDGE_PICKER PATH="$TMP/nobin" LIMES_HOST_BRIDGE_TOKEN="$TOKEN_NP" \
    "$CONSOLE" bridge --listen 127.0.0.1:0 --allow-origin "$ORIGIN_MAIN" \
    --state-file "$NP_STATE" >"$TMP/nopicker.out" 2>"$TMP/nopicker.err" &
  NP_PID=$!
  PIDS="$PIDS $NP_PID"
  if wait_for_state "$NP_STATE" "$NP_PID" && wait_health "$(state_get "$NP_STATE" url)"; then
    ok "bridge starts without an available native picker"
    NP_BASE=$(state_get "$NP_STATE" url)
    NP_AUTH="Authorization: Bearer $TOKEN_NP"
    req POST "$NP_BASE/grants" -H "$NP_AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
    check "POST /grants with no picker available answers 503" "503" "$REQ_CODE"
    check "no-picker error mentions no native folder picker" "yes" \
      "$(contains "$(jget error)" "no native folder picker available")"
    check "no-picker error mentions zenity/kdialog or the picker env" "yes" \
      "$(contains "$(jget error)" "zenity")"
    check "no-picker response has no grant_id" "" "$(jget grant_id)"
    check "no-picker error does not echo the token" "yes" "$(token_absent "$TOKEN_NP" "$TMP/body")"
    kill -TERM "$NP_PID" 2>/dev/null || true
    i=0
    while [ "$i" -lt 100 ] && pid_alive "$NP_PID"; do i=$((i + 1)); sleep 0.05; done
    wait "$NP_PID" 2>/dev/null || true
    check "no-picker bridge SIGTERM removes its state file" "yes" "$([ ! -e "$NP_STATE" ] && echo yes || echo no)"
  else
    bad "bridge starts without an available native picker"
    cat "$TMP/nopicker.err" 2>/dev/null >&2 || true
  fi
fi

# Default origins (no --allow-origin) plus the LIMES_HOST_BRIDGE_PICKER env fallback.
echo "== default origins and env picker fallback =="
DEF_STATE=$TMP/state/default-origins.json
env LIMES_HOST_BRIDGE_TOKEN="$TOKEN_DEF" LIMES_HOST_BRIDGE_PICKER="$PICKER" \
  "$CONSOLE" bridge --listen 127.0.0.1:0 --state-file "$DEF_STATE" \
  >"$TMP/def.out" 2>"$TMP/def.err" &
DEF_PID=$!
PIDS="$PIDS $DEF_PID"
if wait_for_state "$DEF_STATE" "$DEF_PID" && wait_health "$(state_get "$DEF_STATE" url)"; then
  ok "bridge starts with default origins and LIMES_HOST_BRIDGE_PICKER"
  DEF_BASE=$(state_get "$DEF_STATE" url)
  DEF_PORT=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.urlsplit(sys.argv[1]).port)' "$DEF_BASE")
  DEF_ORIGIN="http://127.0.0.1:$DEF_PORT"
  DEF_LOCAL="http://localhost:$DEF_PORT"
  DEF_AUTH="Authorization: Bearer $TOKEN_DEF"
  def_origins=$(state_get "$DEF_STATE" origins)
  check "default origins include the 127.0.0.1 origin" "yes" "$(contains "$def_origins" "$DEF_ORIGIN")"
  check "default origins include the localhost origin" "yes" "$(contains "$def_origins" "$DEF_LOCAL")"
  req OPTIONS "$DEF_BASE/grants" -H "Origin: $DEF_ORIGIN" -H 'Access-Control-Request-Method: POST'
  check "default-origin preflight answers 204" "204" "$REQ_CODE"
  check "default-origin preflight echoes its own origin" "$DEF_ORIGIN" "$(hdr_get access-control-allow-origin)"
  req OPTIONS "$DEF_BASE/grants" -H "Origin: $ORIGIN_BAD" -H 'Access-Control-Request-Method: POST'
  check "default origins still refuse a foreign origin" "403" "$REQ_CODE"
  printf '%s\n' "$SNAP" > "$PICKER_STATE/snapshot"
  req POST "$DEF_BASE/grants" -H "$DEF_AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
  check "LIMES_HOST_BRIDGE_PICKER env fallback picks the folder" "200" "$REQ_CODE"
  check "env-picker snapshot lists the six files" "6" "$(jget summary.files)"
  DEF_ID=$(jget grant_id)
  check "env-picker snapshot grant id is 32 hex" "yes" "$(is_hex "$DEF_ID" 32)"
  kill -TERM "$DEF_PID" 2>/dev/null || true
  i=0
  while [ "$i" -lt 100 ] && pid_alive "$DEF_PID"; do i=$((i + 1)); sleep 0.05; done
  wait "$DEF_PID" 2>/dev/null || true
  check "default-origins bridge SIGTERM removes its state file" "yes" "$([ ! -e "$DEF_STATE" ] && echo yes || echo no)"
else
  bad "bridge starts with default origins and LIMES_HOST_BRIDGE_PICKER"
  cat "$TMP/def.err" 2>/dev/null >&2 || true
fi

# ---------------------------------------------------------------- limits ------------------
echo "== limits: snapshot 413 before any grant, boundary folder accepted =="
LIM_MANY=$TMP/folders/limit-many
LIM_TOTAL=$TMP/folders/limit-total
LIM_BIG=$TMP/folders/limit-big
LIM_OK=$TMP/folders/limit-ok
mkdir -p "$LIM_MANY" "$LIM_TOTAL" "$LIM_BIG" "$LIM_OK"
printf 'a' > "$LIM_MANY/a.txt"
printf 'b' > "$LIM_MANY/b.txt"
printf 'c' > "$LIM_MANY/c.txt"
printf 'abc' > "$LIM_TOTAL/a.txt"
printf 'def' > "$LIM_TOTAL/b.txt"
printf '0123456789' > "$LIM_BIG/big.bin"
printf 'ab' > "$LIM_OK/a.txt"
printf 'cd' > "$LIM_OK/b.txt"

LIM_STATE=$TMP/state/limits.json
env LIMES_HOST_BRIDGE_TOKEN="$TOKEN_LIM" LIMES_HOST_BRIDGE_MAX_FILES=2 \
  LIMES_HOST_BRIDGE_MAX_BYTES=5 LIMES_HOST_BRIDGE_MAX_FILE_BYTES=4 \
  "$CONSOLE" bridge --listen 127.0.0.1:0 --allow-origin "$ORIGIN_MAIN" --picker "$PICKER" \
  --state-file "$LIM_STATE" >"$TMP/limit.out" 2>"$TMP/limit.err" &
LIM_PID=$!
PIDS="$PIDS $LIM_PID"
if ! wait_for_state "$LIM_STATE" "$LIM_PID" || ! wait_health "$(state_get "$LIM_STATE" url)"; then
  bad "bridge starts with small limit env overrides"
  cat "$TMP/limit.err" 2>/dev/null >&2 || true
else
  ok "bridge starts with small limit env overrides"
  LIM_BASE=$(state_get "$LIM_STATE" url)
  LIM_AUTH="Authorization: Bearer $TOKEN_LIM"

  printf '%s\n' "$LIM_MANY" > "$PICKER_STATE/snapshot"
  req POST "$LIM_BASE/grants" -H "$LIM_AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
  check "snapshot over the file-count limit answers 413" "413" "$REQ_CODE"
  check "file-count 413 message is exact" \
    "folder snapshot is too large: 3 files / 3 bytes (bridge limit 2 files, 5 bytes; per file 4)" "$(jget error)"
  check "file-count 413 created no grant" "" "$(jget grant_id)"
  check "file-count 413 is a JSON error" "error" "$(json_keys "")"
  check_json_headers "file-count 413"

  printf '%s\n' "$LIM_TOTAL" > "$PICKER_STATE/snapshot"
  req POST "$LIM_BASE/grants" -H "$LIM_AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
  check "snapshot over the total-bytes limit answers 413" "413" "$REQ_CODE"
  check "total-bytes 413 message is exact" \
    "folder snapshot is too large: 2 files / 6 bytes (bridge limit 2 files, 5 bytes; per file 4)" "$(jget error)"
  check "total-bytes 413 created no grant" "" "$(jget grant_id)"

  printf '%s\n' "$LIM_BIG" > "$PICKER_STATE/snapshot"
  req POST "$LIM_BASE/grants" -H "$LIM_AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
  check "snapshot over the per-file limit answers 413" "413" "$REQ_CODE"
  check "per-file 413 message is exact" \
    "folder snapshot is too large: 1 files / 10 bytes (bridge limit 2 files, 5 bytes; per file 4)" "$(jget error)"
  check "per-file 413 created no grant" "" "$(jget grant_id)"

  printf '%s\n' "$LIM_OK" > "$PICKER_STATE/snapshot"
  req POST "$LIM_BASE/grants" -H "$LIM_AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"snapshot"}'
  check "a snapshot exactly at the limits answers 200" "200" "$REQ_CODE"
  check "boundary snapshot has 2 files" "2" "$(jget summary.files)"
  check "boundary snapshot has 4 bytes" "4" "$(jget summary.bytes)"
  check "boundary snapshot has no skipped entries" "[]" "$(jget summary.skipped)"

  # Export writes enforce the same per-file limit (small env override) and write nothing.
  LIM_DEST=$TMP/folders/limit-dest
  mkdir -p "$LIM_DEST"
  printf '%s\n' "$LIM_DEST" > "$PICKER_STATE/save"
  req POST "$LIM_BASE/grants" -H "$LIM_AUTH" -H 'Content-Type: application/json' --data-binary '{"purpose":"save"}'
  check "save grant on the limit bridge answers 200" "200" "$REQ_CODE"
  LIM_SAVE_ID=$(jget grant_id)
  check "limit-bridge save grant id is 32 hex" "yes" "$(is_hex "$LIM_SAVE_ID" 32)"
  printf 'abcde' > "$TMP/limit-write-big"
  LIM_BIG_CODE=$(curl -sS --max-time 20 -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' -X POST \
    -H "$LIM_AUTH" -H 'Content-Type: application/octet-stream' \
    --data-binary @"$TMP/limit-write-big" \
    "$LIM_BASE/grants/$LIM_SAVE_ID/files?path=big.txt&confirm=0" 2>"$TMP/curl.err") || LIM_BIG_CODE=000
  check "write over the per-file limit answers 413" "413" "$LIM_BIG_CODE"
  check "write 413 error is a JSON error object" "error" "$(json_keys "")"
  check "write 413 created no file" "yes" "$([ ! -e "$LIM_DEST/big.txt" ] && echo yes || echo no)"
  printf 'abcd' > "$TMP/limit-write-ok"
  LIM_OK_CODE=$(curl -sS --max-time 20 -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' -X POST \
    -H "$LIM_AUTH" -H 'Content-Type: application/octet-stream' \
    --data-binary @"$TMP/limit-write-ok" \
    "$LIM_BASE/grants/$LIM_SAVE_ID/files?path=ok.txt&confirm=0" 2>"$TMP/curl.err") || LIM_OK_CODE=000
  check "write at the per-file limit answers 200" "200" "$LIM_OK_CODE"
  check "limit-bridge write created the 4-byte file" "yes" \
    "$(cmp -s "$LIM_DEST/ok.txt" "$TMP/limit-write-ok" && echo yes || echo no)"

  kill -TERM "$LIM_PID" 2>/dev/null || true
  i=0
  while [ "$i" -lt 100 ] && pid_alive "$LIM_PID"; do i=$((i + 1)); sleep 0.05; done
  wait "$LIM_PID" 2>/dev/null || true
  check "limit bridge SIGTERM removes its state file" "yes" "$([ ! -e "$LIM_STATE" ] && echo yes || echo no)"
fi

# ---------------------------------------------------------------- SIGTERM main ------------
echo "== clean SIGTERM: bridge exits and removes its state file =="
kill -TERM "$BRIDGE_PID" 2>/dev/null || true
i=0
while [ "$i" -lt 120 ]; do
  if [ ! -e "$MAIN_STATE" ] && ! pid_alive "$BRIDGE_PID"; then break; fi
  i=$((i + 1))
  sleep 0.05
done
wait "$BRIDGE_PID" 2>/dev/null || true
check "clean SIGTERM removed the state file" "yes" "$([ ! -e "$MAIN_STATE" ] && echo yes || echo no)"
check "clean SIGTERM stopped the bridge process" "yes" "$(pid_alive "$BRIDGE_PID" && echo no || echo yes)"
HEALTH_AFTER=$(curl -sS --max-time 2 -o /dev/null -w '%{http_code}' "$BASE/health" 2>/dev/null || true)
check "the bridge is unreachable after SIGTERM" "000" "$HEALTH_AFTER"
check "the bridge token never appeared in the combined bridge output" "yes" \
  "$(token_absent "$TOKEN" "$TMP/bridge.out" "$TMP/bridge.err" "$TMP/nopicker.out" "$TMP/nopicker.err" "$TMP/limit.out" "$TMP/limit.err" "$TMP/def.out" "$TMP/def.err")"

# ---------------------------------------------------------------- summary ----------------
printf '\n----------------------------------------\n'
if [ "$fails" -eq 0 ]; then
  printf 'all host bridge checks passed (%s)\n' "$checks"
  exit 0
fi
printf '%s host bridge check(s) failed out of %s\n' "$fails" "$checks"
exit 1
