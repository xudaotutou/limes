#!/bin/sh
# Container E2E: the Linux host entry starts the console in a container, and that console
# drives sessions through the socket launcher (Docker Engine API over a Unix socket).
#
# This is the only suite that needs a real container runtime: it is CI-only (the dev
# container has no Docker), so it is not in `just check`. It proves, end to end:
#
#   bootstrap   `limes-console setup` + `start --detach --no-open` as root (the script
#               re-executes itself through sudo when invoked non-root) starts the owned
#               `limes-console` container on `limes-console-net` with alias `limes-console`,
#               the three console labels, the unified console image, the loopback port, the
#               state/config/secrets/socket mounts and the socket-launcher environment; the
#               console starts with no provider.key and manages its registries in console.db.
#               `start` also starts the local host bridge: `GET /api/host` exposes
#               `host_bridge: {url,token}` (loopback URL, 64-hex token), the bridge /health
#               answers, and `<home>/host-bridge.json` is 0600 `{pid,url,origins,started_at}`
#               with a live pid and no token; a second `start` replaces the bridge. A `serve`
#               run without bridge env is the explicit `host_bridge:null` case.
#   API         `GET /api/health` is public; `GET /api/tools` needs the printed token and
#               answers a tools array; `GET /api/toolhost` reports the managed toolhost
#               (lazy: stopped until a Wasm tool is active or POST /api/toolhost/start)
#               (running from LIMES_TOOLHOST_IMAGE when present, else a soft failed status
#               and the console stays healthy; the managed toolhost mounts `<home>/tools/state`
#               rw at `/state` with `LIMES_TOOLHOST_STATE=/state/idempotency.json`, runs as
#               `LIMES_LAUNCHER_USER`, and the root bootstrap chowns that 0700 state dir);
#               `GET /api/providers` / `/api/secrets` are empty
#               until the person seeds a provider through the API
#   session     `POST /api/sessions` launches an agent + gateway pair through the socket
#               launcher: deterministic names, session labels, shared network namespace,
#               agent env without any provider key or secret (plus the skills mount), gateway
#               lease env; `DELETE` removes both
#   soft stop   a running session driven by a mock LLM on the host: `POST /stop` answers
#               200 and the in-flight command's `exec.jsonl` row has exit 130 +
#               stopped_early (the socket launcher sends SIGUSR1 to the agent container's
#               PID 1). When the session network cannot reach the host mock, this phase is
#               reported as a skip unless CONSOLE_CONTAINER_TESTS_REQUIRE=1.
#   database    the control-plane store: a legacy `launches.jsonl` + `console-audit.jsonl`
#               seeded before the first start are imported once into `console.db` and renamed
#               `.imported`; `console.db` is mode 0600, SQLite WAL (`journal_mode=wal`;
#               `-wal`/`-shm` are transient sidecars), schema v7 (`file_sessions.mode` is
#               files|empty|repo; `sources` has Git `url`/`ref`/`commit`; `human_files`,
#               `artifacts.from` outputs|pinned|declared, `projects` and the ADR 0035
#               `providers`/`mcp_servers`/`secrets`/`skills`/`toolhost` tables exist); `launches`,
#               `console_audit`, `file_sessions`, `sources`, `artifacts`, `human_files` and
#               `projects` rows are read with Python sqlite3 (read-only while running,
#               read-write after `down`). `down` keeps `console.db`, the human file, the
#               repo seed and the artifact snapshots.
#   repo        Git repository sources, Projects, patch export and push (P1b) on the same
#               mock-LLM console: a bare repo fixture under `$STATE/git-fixtures/repo.git` is
#               seeded on `main`; a repo session (`sources:[{kind:"git",url:"file:///state/..."}]`,
#               allow_shell) clones it, the mock agent edits `README.md` and adds `new-file.txt`;
#               assertions cover the seed (incl. `.git`), `/work` read-only and agent env (no
#               git token), `GET /sources` git entry (kind/url/commit/title, no download) and
#               `GET /sources/<id>/content` 400, `user_version=7`/`projects` table/`repo` mode,
#               `GET /diff`, `GET/HEAD .../export/patch` (attachment `limes-<id>.patch`; a
#               finished no-changes session has an empty host-written diff, so both answer
#               200 with an empty body — 404 is only before the diff exists, e.g. while
#               running), `POST .../push {branch:"smoke-branch"}` (200 branch/commit,
#               idempotent re-push, 400 bad branch, 409 no-changes and non-repo), verified on
#               the host with `git -C <bare>`; Projects CRUD/validation/404 and a project
#               session that reads `/human/project.md` into `outputs/project-report.md`, pushes
#               its default `limes/<id>` branch, and survives project delete. A local
#               `git.token` sentinel exercises the token path and must never appear in
#               `$STATE`, the DB, sources, logs or the agent/gateway env; `down` keeps repo
#               seeds, the bare remote branches, project rows and `project.md`.
#   files       session file I/O (ADR 0031/0032 + P1a) on the socket launcher: `GET /api/host`
#               reports files:true and host_bridge:{url,token} (P2 local bridge; loopback URL,
#               64-hex token, bridge /health, 0600 state with a live pid and no token);
#               two-step uploads (a text file and a nested
#               `docs/note.txt`); a tool-first create with sources is refused (400, no
#               containers, staging kept); a shell session with both sources materializes
#               the seed and the host-only file-fact rows in `console.db`, launches with the
#               seed at /work and writable session/ephemeral dirs. A human file
#               (`human-note.txt`) is uploaded and attached to the *running* session
#               (`POST .../human-files`); the human channel dirs are 0755 and the file 0644
#               (agent-readable even when the agent runs as a different uid under the root
#               bootstrap; never private 0700/0600). The mock LLM waits up to 10s for
#               `/human/files/human-note.txt` (falling back to "human note missing" so the
#               report still lands inside the 25s wait), writes `outputs/report.md` including
#               the human note plus
#               `outputs/artifacts.json` declaring it with title "Smoke report"; duplicate and
#               not-running attaches are refused (409, staging kept). After the run
#               `GET /workspace` shows the tree, `GET /diff` is a non-empty diff,
#               `GET /artifacts` lazily snapshots the declared report (`from:"declared"`,
#               manifest not an artifact) and the pinned `sources/docs/note.txt`
#               (`from:"pinned"`, idempotent), and a traversal `?path=../../etc/passwd` is
#               refused. It shares the mock-LLM setup with soft stop and skips with it
#               (REQUIRE=1 fails instead of skipping).
#   down        `down` stops the host bridge it started (pid gone, `<home>/host-bridge.json`
#               removed, bridge /health unreachable) and removes only the console container;
#               state, `console.db`, artifact snapshots and the session directories remain,
#               and a second `down` is a no-op
#
# Environment:
#   CONSOLE_BIN     host static console binary (default build/console/limes-console)
#   CONSOLE_IMAGE   console image (default limes-console:dev)
#   SESSION_IMAGE   session image (default limes:dev)
#   BUILD=1         build missing images/binary with `just image` / `just console-image`
#   CONSOLE_CONTAINER_TESTS_REQUIRE=1
#                   fail instead of skipping when a precondition is missing or the mock-LLM
#                   soft-stop phase cannot run (CI sets this so the smoke cannot false-green)
#   CONTAINER_RUNTIME is not used: the bootstrap and assertions target Docker, and the
#                   console container runs with `--runtime docker` / profile `docker`.
#
# Skips with exit 0 (and a message) when there is no Docker daemon, no passwordless sudo on
# a non-root host, or the images/binary are missing and BUILD is not 1. The script is POSIX
# sh and is run from the repository root: `sh tests/console_container_tests.sh`.
#
# Everything is a throwaway: temp LIMES_HOME + config dir with its 0700 secrets store, a
# free loopback port, a mock LLM and a TCP forwarder (so the session network can reach it on
# the host bridge gateway). The mock-LLM provider and its credential are seeded through the
# authenticated API (no provider.key file); a trap removes the containers, the mock/forwarder
# and the temp dir.

set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/tests/tmp.sh"
. "$ROOT/tests/ports.sh"
. "$ROOT/tests/console_registry_helper.sh"

CONSOLE_BIN=${CONSOLE_BIN:-$ROOT/build/console/limes-console}
CONSOLE_IMAGE=${CONSOLE_IMAGE:-limes-console:dev}
SESSION_IMAGE=${SESSION_IMAGE:-limes:dev}
TOOLHOST_IMAGE=${LIMES_TOOLHOST_IMAGE:-limes-toolhost:dev}
export LIMES_TOOLHOST_IMAGE="$TOOLHOST_IMAGE"
TOOLHOST_NAME=limes-toolhost
BUILD=${BUILD:-0}
REQUIRE=${CONSOLE_CONTAINER_TESTS_REQUIRE:-0}
CONSOLE_NAME=limes-console
NETWORK=limes-console-net
DUMMY_KEY="sk-console-container-smoke-not-a-real-key"

case $CONSOLE_BIN in
  /*) ;;
  *) CONSOLE_BIN=$ROOT/$CONSOLE_BIN ;;
esac

checks=0
fails=0
TRACKED_CONTAINERS=""
MOCK_PID=""
FWD_PID=""
SERVE_PID=""
TOOLHOST_RUNNING=0
PROVIDER_SEEDED=0
BRIDGE_PID=""
BRIDGE_URL=""
BRIDGE_TOKEN=""
BRIDGE_STATE=""
TMP=""
NET_EXISTED=1
CONSOLE_TOUCHED=0

ok() { checks=$((checks + 1)); printf 'ok   %s\n' "$1"; }
bad() { checks=$((checks + 1)); printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi
}

skip() {
  if [ "$REQUIRE" = "1" ]; then
    printf 'FAIL console_container_tests: %s\n' "$1" >&2
    exit 1
  fi
  printf 'skip console_container_tests: %s\n' "$1"
  exit 0
}

finish() {
  printf '\n----------------------------------------\n'
  if [ "$fails" -eq 0 ]; then
    printf 'all console container checks passed (%s)\n' "$checks"
    exit 0
  fi
  printf '%s console container check(s) failed out of %s\n' "$fails" "$checks"
  exit 1
}

# Run one command, printing its stdout on failure. Returns the command's status.
run_logged() { # label, outfile, errfile, command...
  run_label=$1
  run_out=$2
  run_err=$3
  shift 3
  run_rc=0
  "$@" >"$run_out" 2>"$run_err" || run_rc=$?
  if [ "$run_rc" -eq 0 ]; then
    return 0
  fi
  printf -- '--- %s stdout ---\n' "$run_label"
  cat "$run_out" 2>/dev/null || true
  printf -- '--- %s stderr ---\n' "$run_label"
  cat "$run_err" 2>/dev/null || true
  return "$run_rc"
}

redact() {
  sed -e "s/$TOKEN/[redacted]/g" -e "s/$DUMMY_KEY/[redacted-key]/g"
}

# ---------------------------------------------------------------- root bootstrap ----------
# The root path is the one CI and the default Linux entry exercise: the console container
# runs as 0:0 and chowns session directories to LIMES_LAUNCHER_USER. Re-exec the whole
# script so every setup/start/down command is the root bootstrap.
if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    printf 'console_container_tests: re-executing as root via sudo to exercise the root bootstrap path\n'
    if [ -n "${DOCKER_HOST:-}" ]; then
      exec sudo -E env PATH="$PATH" \
        CONSOLE_BIN="$CONSOLE_BIN" CONSOLE_IMAGE="$CONSOLE_IMAGE" SESSION_IMAGE="$SESSION_IMAGE" \
        BUILD="$BUILD" CONSOLE_CONTAINER_TESTS_REQUIRE="$REQUIRE" DOCKER_HOST="$DOCKER_HOST" \
        sh "$ROOT/tests/console_container_tests.sh"
    fi
    exec sudo -E env PATH="$PATH" \
      CONSOLE_BIN="$CONSOLE_BIN" CONSOLE_IMAGE="$CONSOLE_IMAGE" SESSION_IMAGE="$SESSION_IMAGE" \
      BUILD="$BUILD" CONSOLE_CONTAINER_TESTS_REQUIRE="$REQUIRE" \
      sh "$ROOT/tests/console_container_tests.sh"
  fi
  skip "not root and no passwordless sudo; cannot exercise the root bootstrap path"
fi

command -v docker >/dev/null 2>&1 || skip "docker is missing (this suite needs a Docker host)"
docker info >/dev/null 2>&1 || skip "the Docker daemon is not reachable"
for tool in python3 curl; do
  command -v "$tool" >/dev/null 2>&1 || skip "$tool is missing (needed by the assertions and the mock LLM)"
done

# Images and the console binary: build them when asked, otherwise skip cleanly.
missing=""
for image in "$CONSOLE_IMAGE" "$SESSION_IMAGE"; do
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    missing="$missing $image"
  fi
done
if [ ! -x "$CONSOLE_BIN" ]; then
  missing="$missing $CONSOLE_BIN"
fi
if [ -n "$missing" ]; then
  if [ "$BUILD" = "1" ] && command -v just >/dev/null 2>&1; then
    printf 'console_container_tests: BUILD=1, building:%s\n' "$missing"
    # The assertions use Docker, so build with the Docker runtime, not the justfile default.
    PODMAN=docker just image
    PODMAN=docker just console-image
  else
    skip "missing:$missing (build with 'just image && just console-image', or rerun with BUILD=1)"
  fi
fi
missing=""
for image in "$CONSOLE_IMAGE" "$SESSION_IMAGE"; do
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    missing="$missing $image"
  fi
done
if [ ! -x "$CONSOLE_BIN" ]; then
  missing="$missing $CONSOLE_BIN"
fi
[ -z "$missing" ] || skip "still missing after BUILD=1:$missing"

# Never touch a console this run did not start: a pre-existing one (or a foreign same-named
# container) could belong to the person, and `start` replaces an owned one.
if docker container inspect "$CONSOLE_NAME" >/dev/null 2>&1; then
  skip "a container named $CONSOLE_NAME already exists; run 'limes-console down' or remove it, then rerun"
fi
if docker container inspect "$TOOLHOST_NAME" >/dev/null 2>&1; then
  skip "a container named $TOOLHOST_NAME already exists; run 'limes-console down' or remove it, then rerun"
fi
if docker network inspect "$NETWORK" >/dev/null 2>&1; then
  NET_EXISTED=1
else
  NET_EXISTED=0
fi

SOCKET_PATH=/var/run/docker.sock
case ${DOCKER_HOST:-} in
  unix://*) SOCKET_PATH=${DOCKER_HOST#unix://} ;;
esac
if [ ! -S "$SOCKET_PATH" ]; then
  skip "the Docker socket $SOCKET_PATH is not a Unix socket (this suite drives the socket launcher)"
fi
SOCKET_REAL=$(readlink -f "$SOCKET_PATH")

# ---------------------------------------------------------------- scratch + teardown ------
TMP=$(mktemp -d)
STATE=$TMP/state
CONFIG=$TMP/config
SECRETS_DIR=$CONFIG/secrets
MOCK_REPLIES=$TMP/mock-replies.jsonl
AGENT_NAME=""
GATEWAY_NAME=""
TOKEN=""
URL=""
SID_DUMMY="smoke-dummy-$$"
SID_STOP="smoke-stop-$$"
SID_FILES="smoke-files-$$"
SID_REFUSED="smoke-refused-$$"
SID_LEGACY="smoke-legacy-$$"
ART_OUTPUT_ID=""
PIN_ID=""
HUMAN_FILE_ID=""
FILES_HUMAN_NOTE=""
SID_REPO="smoke-repo-$$"
SID_REPO_NOOP="smoke-repo-noop-$$"
SID_REPO_BAD="smoke-repo-bad-$$"
SID_PROJECT="smoke-project-$$"
SOFT_STOP_SKIPPED=0
STOP_SESSION_CREATED=0
FILES_SKIPPED=0
FILES_RAN=0
FILES_CREATED=0
REPO_SKIPPED=0
REPO_RAN=0
REPO_CREATED=0
PROJECT_CREATED=0
REPO_BARE_DIR=""
REPO_URL=""
REPO_SEED_COMMIT=""
REPO_PUSH_COMMIT=""
REPO_PROJECT_PUSH_COMMIT=""
REPO_SOURCE_ID=""
PROJECT_SOURCE_ID=""
PROJECT_ID=""
PROJECT_KEEP_ID=""
PROJECT_INSTRUCTIONS=""
GIT_TOKEN_SENTINEL=""
FILES_AGENT="limes-$SID_FILES"
FILES_GATEWAY="limes-$SID_FILES-gateway"

cleanup() {
  set +e
  if [ -n "$MOCK_PID" ]; then kill "$MOCK_PID" 2>/dev/null || true; fi
  if [ -n "$FWD_PID" ]; then kill "$FWD_PID" 2>/dev/null || true; fi
  for container in $TRACKED_CONTAINERS; do
    docker rm -f "$container" >/dev/null 2>&1 || true
  done
  if [ "$CONSOLE_TOUCHED" = "1" ]; then
    docker rm -f "$CONSOLE_NAME" >/dev/null 2>&1 || true
    docker rm -f "$TOOLHOST_NAME" >/dev/null 2>&1 || true
  fi
  if [ "$NET_EXISTED" = "0" ]; then
    docker network rm "$NETWORK" >/dev/null 2>&1 || true
  fi
  # A failed run may leave the host bridge or the no-bridge `serve` process behind (the
  # normal path stops both explicitly); kill them before the state dir is removed.
  if [ -n "${SERVE_PID:-}" ]; then kill "$SERVE_PID" 2>/dev/null || true; fi
  if [ -n "${STATE:-}" ] && [ -f "$STATE/host-bridge.json" ]; then
    bridge_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("pid",""))' "$STATE/host-bridge.json" 2>/dev/null || true)
    if [ -n "$bridge_pid" ]; then kill "$bridge_pid" 2>/dev/null || true; fi
  fi
  if [ -n "$TMP" ]; then remove_tmp "$TMP"; fi
  return 0
}
trap cleanup EXIT

mkdir -p "$STATE"

# Legacy seed for the first-start importer: one old-format launch record and one console
# audit line. The console imports them into console.db on first open and renames both files
# to *.imported; console.db's legacy_imported flag means a file dropped later would NOT be
# imported, so these must exist before the first `start`.
printf '{"ts":1766270000,"session":"%s","backend":"socket","task":"legacy launch record imported once","containers":["limes-%s"],"owner":null,"model_endpoint":null,"human_claim":null,"runtime":null,"request_id":null}\n' \
  "$SID_LEGACY" "$SID_LEGACY" > "$STATE/launches.jsonl"
printf '{"ts":1766270000,"user":"legacy-person","action":"launch","session":"%s","ok":true}\n' \
  "$SID_LEGACY" > "$STATE/console-audit.jsonl"

STATE_REAL=$(readlink -f "$STATE")
read -r PORT MOCK_PORT FWD_PORT <<EOF
$(alloc_ports 3)
EOF

export LIMES_HOME="$STATE"
export LIMES_CONSOLE_CONFIG_DIR="$CONFIG"
export LIMES_NO_BROWSER=1

# Python assertions over `docker inspect` (plus the API bodies curl saved). It prints the
# same `ok   ` / `FAIL ` lines as the shell and exits non-zero when any check failed.
cat > "$TMP/assert.py" <<'PY'
import hashlib
import json
import os
import sqlite3
import stat
import subprocess
import sys

fails = 0


def E(name, default=""):
    return os.environ.get(name, default) or default


def ok(label):
    print("ok   " + label)


def bad(label, detail=""):
    global fails
    fails += 1
    print("FAIL " + label + (": " + detail if detail else ""))


def is_secret_label(label):
    upper = label.upper()
    return any(word in upper for word in ("TOKEN", "KEY", "SECRET", "PASSWORD"))


def expect(label, actual, wanted):
    if actual == wanted:
        ok(label)
    elif is_secret_label(label):
        # Never print token/key values into CI logs: the label says what mismatched.
        bad(label, "secret value mismatch (not printed)")
    else:
        bad(label, "expected %r, got %r" % (wanted, actual))


def expect_true(label, cond, detail=""):
    if cond:
        ok(label)
    else:
        bad(label, detail)


def inspect(name):
    proc = subprocess.run(["docker", "inspect", name], capture_output=True, text=True)
    if proc.returncode != 0:
        return None
    try:
        items = json.loads(proc.stdout)
        return items[0] if items else None
    except Exception:
        return None


def cfg(c):
    return c.get("Config") or {}


def host_cfg(c):
    return c.get("HostConfig") or {}


def env_of(c):
    out = {}
    for line in cfg(c).get("Env") or []:
        if "=" in line:
            key, value = line.split("=", 1)
            out[key] = value
    return out


def labels_of(c):
    return cfg(c).get("Labels") or {}


def mounts_of(c):
    return {m.get("Destination"): m for m in (c.get("Mounts") or [])}


def net_of(c, name):
    return ((c.get("NetworkSettings") or {}).get("Networks") or {}).get(name)


def check_mount(label, c, dest, source, rw):
    m = mounts_of(c).get(dest)
    if not m:
        bad(label, "no mount at " + dest)
        return
    problems = []
    if m.get("Type") != "bind":
        problems.append("type=%r" % (m.get("Type"),))
    actual_source = m.get("Source", "")
    if os.path.realpath(actual_source) != os.path.realpath(source):
        problems.append("source=%r (wanted %r)" % (actual_source, source))
    if bool(m.get("RW")) != rw:
        problems.append("RW=%r" % (m.get("RW"),))
    parts = [p.strip() for p in str(m.get("Mode") or "").split(",") if p.strip()]
    if rw and "ro" in parts:
        problems.append("mode=%r" % (m.get("Mode"),))
    if not rw and "ro" not in parts:
        problems.append("mode=%r" % (m.get("Mode"),))
    if problems:
        bad(label, dest + ": " + ", ".join(problems))
    else:
        ok(label)


def check_labels(label, c, expected):
    labels = labels_of(c)
    for key, wanted in expected.items():
        expect("%s: label %s=%s" % (label, key, wanted), labels.get(key), wanted)


def check_env(label, env, expected):
    for key, wanted in expected.items():
        expect("%s: env %s" % (label, key), env.get(key), wanted)


def console():
    c = inspect(E("CONSOLE_NAME", "limes-console"))
    if c is None:
        bad("console container %s exists" % E("CONSOLE_NAME", "limes-console"))
        return
    ok("console container %s exists" % E("CONSOLE_NAME", "limes-console"))
    state = (c.get("State") or {})
    expect("console container is running", bool(state.get("Running")), True)
    expect("console container name", c.get("Name"), "/" + E("CONSOLE_NAME", "limes-console"))
    expect("console image is the unified console image", cfg(c).get("Image"), E("CONSOLE_IMAGE"))
    expect_true("console runs as root for the root bootstrap",
                cfg(c).get("User") in ("0:0", "0"), "User=%r" % (cfg(c).get("User"),))
    check_labels("console", c, {
        "app.kubernetes.io/name": "limes",
        "limes/console-role": "console",
        "limes/console-managed-by": "limes-console",
    })

    token = E("CONSOLE_TOKEN")
    env = env_of(c)
    check_env("console", env, {
        "LIMES_HOME": "/state",
        "LIMES_UI_DIST": "/ui",
        "LIMES_CONSOLE_LISTEN": "0.0.0.0:18991",
        "LIMES_CONSOLE_TOKEN": token,
        "LIMES_LAUNCHER": "socket",
        "LIMES_LAUNCHER_PROFILE": "docker",
        "LIMES_LAUNCHER_SOCKET": "/run/runtime.sock",
        "LIMES_LAUNCHER_HOST_HOME": E("STATE_REAL"),
        "LIMES_LAUNCHER_IMAGE": E("SESSION_IMAGE"),
        "LIMES_LAUNCHER_NETWORK": "limes-console-net",
        "LIMES_LAUNCHER_MCP_INTERNAL_URL": "http://limes-console:18991",
        "LIMES_AUDIT_FILE": "/state/audit/usage.jsonl",
        "LIMES_CONSOLE_SECRETS_DIR": "/config/secrets",
        "LIMES_CONSOLE_CONFIG_DIR": "/config",
        "LIMES_LAUNCHER_PROVIDER_LEASE": "1",
        "LIMES_TOOLHOST_IMAGE": E("TOOLHOST_IMAGE"),
    })
    for forbidden in ("LIMES_PROVIDER_KEY_FILE", "LIMES_MCP_CONFIG_FILE",
                      "LIMES_MCP_SECRETS_DIR", "LIMES_CONSOLE_TOKEN_USER"):
        expect_true("console env has no removed operator-era variable " + forbidden,
                    forbidden not in env, "present (value not printed)")
    internal = env.get("LIMES_MCP_INTERNAL_TOKEN", "")
    expect_true("console env LIMES_MCP_INTERNAL_TOKEN is a fresh 64-hex token",
                len(internal) == 64 and all(ch in "0123456789abcdef" for ch in internal)
                and internal != token, "missing, malformed or equal to the console token")
    if "LIMES_LAUNCHER_USER" in env:
        expect("console env LIMES_LAUNCHER_USER (root default)", env.get("LIMES_LAUNCHER_USER"), "1000:1000")
    if "LIMES_LAUNCHER_SELINUX" in env:
        expect_true("console env LIMES_LAUNCHER_SELINUX is valid",
                    env.get("LIMES_LAUNCHER_SELINUX") in ("auto", "on", "off"),
                    "got %r" % (env.get("LIMES_LAUNCHER_SELINUX"),))
    api_base = E("EXPECTED_API_BASE")
    if api_base:
        expect("console env LIMES_LAUNCHER_API_BASE", env.get("LIMES_LAUNCHER_API_BASE"), api_base)
        expect("console env LIMES_LAUNCHER_API_STYLE", env.get("LIMES_LAUNCHER_API_STYLE"), "openai")
    else:
        expect_true("console env carries no LIMES_LAUNCHER_API_BASE unless configured",
                    "LIMES_LAUNCHER_API_BASE" not in env, "got %r" % (env.get("LIMES_LAUNCHER_API_BASE"),))
    leaked = [k for k, v in env.items() if E("DUMMY_KEY") and E("DUMMY_KEY") in v]
    expect_true("console env never carries the provider key (it is a read-only file mount)",
                not leaked, "found in " + ",".join(leaked))

    check_mount("console mount state read-write", c, "/state", E("STATE_REAL"), True)
    check_mount("console mount config read-only", c, "/config", E("CONFIG_REAL"), False)
    check_mount("console mount secrets read-write", c, "/config/secrets",
                E("SECRETS_REAL"), True)
    check_mount("console mount runtime socket read-only", c, "/run/runtime.sock", E("SOCKET_REAL"), False)
    expect_true("console has no file-registry MCP mount",
                not any((m or {}).get("Destination") == "/mcp/registry.json"
                        for m in (c.get("Mounts") or [])), "found /mcp/registry.json")

    net = net_of(c, "limes-console-net")
    expect_true("console joins limes-console-net", net is not None, "no network entry")
    if net is not None:
        expect_true("console has alias limes-console on limes-console-net",
                    "limes-console" in (net.get("Aliases") or []),
                    "aliases=%r" % (net.get("Aliases"),))
        expect_true("console network entry has a NetworkID", bool(net.get("NetworkID")),
                    "NetworkID=%r" % (net.get("NetworkID"),))
    expect("console HostConfig.NetworkMode", host_cfg(c).get("NetworkMode"), "limes-console-net")

    bindings = (host_cfg(c).get("PortBindings") or {}).get("18991/tcp") or []
    expect_true("console publishes 127.0.0.1:%s -> 18991/tcp" % E("HOST_PORT"),
                any(str(b.get("HostIp")) == "127.0.0.1" and str(b.get("HostPort")) == E("HOST_PORT")
                    for b in bindings if isinstance(b, dict)),
                "bindings=%r" % (bindings,))
    expect_true("console publishes only on loopback",
                all(str(b.get("HostIp")) == "127.0.0.1" for b in bindings if isinstance(b, dict)),
                "bindings=%r" % (bindings,))

    if fails:
        sys.exit(1)


def session():
    sid = E("SESSION_ID")
    agent_name = E("AGENT_NAME")
    gateway_name = E("GATEWAY_NAME")
    state_real = E("STATE_REAL")
    console_container = inspect(E("CONSOLE_NAME", "limes-console"))
    console_env = env_of(console_container) if console_container else {}
    internal_token = console_env.get("LIMES_MCP_INTERNAL_TOKEN", "")

    agent = inspect(agent_name)
    gateway = inspect(gateway_name)
    if agent is None:
        bad("agent container %s exists" % agent_name)
    else:
        ok("agent container %s exists" % agent_name)
    if gateway is None:
        bad("gateway container %s exists" % gateway_name)
    else:
        ok("gateway container %s exists" % gateway_name)
    if agent is None or gateway is None:
        sys.exit(1)

    expected_labels = {
        "app.kubernetes.io/name": "limes",
        "limes/session": sid,
        "limes/managed-by": "console",
    }
    check_labels("agent", agent, expected_labels)
    check_labels("gateway", gateway, expected_labels)
    expect("agent image is the session image", cfg(agent).get("Image"), E("SESSION_IMAGE"))
    expect("gateway image is the session image", cfg(gateway).get("Image"), E("SESSION_IMAGE"))

    # Network: the agent joins limes-console-net; the gateway joins the agent's netns.
    agent_net = net_of(agent, "limes-console-net")
    expect_true("agent joins limes-console-net", agent_net is not None,
                "networks=%r" % (list(((agent.get("NetworkSettings") or {}).get("Networks") or {}).keys()),))
    if agent_net is not None:
        expect_true("agent network entry has a NetworkID", bool(agent_net.get("NetworkID")),
                    "NetworkID=%r" % (agent_net.get("NetworkID"),))
    expect("agent HostConfig.NetworkMode", host_cfg(agent).get("NetworkMode"), "limes-console-net")

    gateway_mode = str(host_cfg(gateway).get("NetworkMode") or "")
    agent_id = str(agent.get("Id") or "")
    target = gateway_mode[len("container:"):] if gateway_mode.startswith("container:") else ""
    # Docker may keep the name or resolve it to the full (or a 12-char short) container ID.
    netns_ok = target in {agent_name, agent_id, agent_name.lstrip("/")} or (
        len(target) >= 12 and agent_id.startswith(target))
    expect_true("gateway shares the agent's network namespace (NetworkMode=container:<agent>)",
                netns_ok, "NetworkMode=%r, agent=%s (%s)" % (gateway_mode, agent_name, agent_id))
    agent_sandbox = str(((agent.get("NetworkSettings") or {}).get("SandboxKey") or ""))
    gateway_sandbox = str(((gateway.get("NetworkSettings") or {}).get("SandboxKey") or ""))
    if agent_sandbox and gateway_sandbox:
        expect("agent and gateway report one network sandbox", gateway_sandbox, agent_sandbox)

    # Agent environment: the key never enters it; only its loopback gateway is named.
    aenv = env_of(agent)
    check_env("agent", aenv, {
        "LIMES_LLM_PROXY": "1",
        "LIMES_API_BASE": "http://127.0.0.1:18990/v1",
        "LIMES_MCP_CATALOG": "/state/mcp/catalogs/" + sid + ".json",
        "LIMES_SKILLS": "/skills",
    })
    session_token = aenv.get("LIMES_MCP_SESSION_TOKEN", "")
    expect_true("agent env LIMES_MCP_SESSION_TOKEN is set", len(session_token) > 0, "missing")
    leaked = [k for k, v in aenv.items() if E("DUMMY_KEY") and E("DUMMY_KEY") in v]
    expect_true("agent env never contains the provider key", not leaked,
                "found in " + ",".join(leaked))
    for forbidden in ("LIMES_API_KEY", "LIMES_GATEWAY_KEY_FILE", "LIMES_PROVIDER_KEY",
                      "LIMES_PROVIDER_KEY_FILE", "LIMES_CONSOLE_SECRETS_DIR",
                      "LIMES_CONSOLE_TOKEN", "LIMES_MCP_INTERNAL_TOKEN"):
        expect_true("agent env has no " + forbidden, forbidden not in aenv,
                    "present in the agent environment (value not printed)")
    expect("agent runs as LIMES_LAUNCHER_USER (root bootstrap default)", cfg(agent).get("User"), "1000:1000")

    # Gateway environment: provider lease through the console, never a baked-in key.
    genv = env_of(gateway)
    check_env("gateway", genv, {
        "LIMES_CONSOLE_INTERNAL_URL": "http://limes-console:18991",
        "LIMES_PROVIDER_LEASE": "1",
        "LIMES_AUDIT_FILE": "/audit/usage.jsonl",
    })
    expect("gateway env LIMES_CONSOLE_INTERNAL_TOKEN matches the console's internal token",
           genv.get("LIMES_CONSOLE_INTERNAL_TOKEN"), internal_token)
    expect_true("gateway env LIMES_CONSOLE_INTERNAL_TOKEN is non-empty",
                len(genv.get("LIMES_CONSOLE_INTERNAL_TOKEN", "")) > 0, "empty")
    expect_true("gateway env carries no long-lived LIMES_API_KEY in lease mode",
                "LIMES_API_KEY" not in genv, "LIMES_API_KEY is set")
    expect("gateway env LIMES_MCP_SESSION_TOKEN matches the agent's",
           genv.get("LIMES_MCP_SESSION_TOKEN"), session_token)

    # Mounts: the host state root maps to daemon-visible bind sources.
    # The workspace seed, the state root and the human channel are read-only to the
    # agent; only its own session directory and its ephemeral copy are writable.
    check_mount("agent mount workspace seed at /work read-only", agent, "/work",
                state_real + "/workspaces/" + sid, False)
    check_mount("agent mount state root at /state read-only", agent, "/state",
                state_real, False)
    check_mount("agent mount session directory writable", agent, "/state/sessions/" + sid,
                state_real + "/sessions/" + sid, True)
    check_mount("agent mount ephemeral directory writable", agent, "/state/ephemeral/" + sid,
                state_real + "/ephemeral/" + sid, True)
    check_mount("agent mount human channel at /human read-only", agent, "/human",
                state_real + "/human/" + sid, False)
    check_mount("agent mount skills at /skills read-only", agent, "/skills",
                state_real + "/skills", False)
    check_mount("gateway mount audit ledger at /audit", gateway, "/audit",
                state_real + "/audit", True)

    if fails:
        sys.exit(1)


def read_bytes(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return None


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None


def read_headers(path):
    """Parse curl -D's response headers; the last header block wins."""
    try:
        raw = open(path, "rb").read().decode("latin-1")
    except OSError:
        return {}
    blocks = [b for b in raw.split("\r\n\r\n") if b.strip()]
    if not blocks:
        return {}
    lines = blocks[-1].splitlines()
    out = {}
    for line in lines[1:]:
        if ":" in line:
            key, value = line.split(":", 1)
            out[key.strip().lower()] = value.strip()
    return out


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def db_path():
    return os.path.join(E("STATE_REAL"), "console.db")


def db_file_mode(path):
    return oct(os.stat(path).st_mode & 0o777)


def db_open_ro():
    """Read-only connection while the console runs (WAL + -shm exist). If a read-only URI
    open fails (for example a missing -shm), fall back to a normal connection to the same
    existing file; never create the database for a negative check."""
    path = db_path()
    if not os.path.isfile(path):
        raise sqlite3.OperationalError("console.db is missing: " + path)
    try:
        conn = sqlite3.connect("file:" + path + "?mode=ro", uri=True, timeout=5.0)
        conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
        conn.execute("PRAGMA busy_timeout = 5000")
        return conn
    except sqlite3.Error:
        conn = sqlite3.connect(path, timeout=5.0)
        conn.execute("PRAGMA busy_timeout = 5000")
        return conn


def db_open_rw():
    """Read-write connection after the console stopped: a WAL database whose -shm is gone
    may refuse a mode=ro open. Call only once the file itself exists."""
    conn = sqlite3.connect(db_path(), timeout=5.0)
    conn.execute("PRAGMA busy_timeout = 5000")
    return conn


def non_empty_created(value):
    """created_at may be an ISO string or a unix-seconds integer; either is fine."""
    if isinstance(value, str):
        return len(value) > 0
    if isinstance(value, int) and not isinstance(value, bool):
        return value > 0
    return False


def id_ok(value, prefix, hex_len=24):
    if not isinstance(value, str):
        return False
    start = prefix + "_"
    if not value.startswith(start):
        return False
    rest = value[len(start):]
    return len(rest) == hex_len and all(ch in "0123456789abcdef" for ch in rest)


def headers_are(label, hdr, content_type=None, disposition=None, length=None):
    problems = []
    if content_type is not None and hdr.get("content-type") != content_type:
        problems.append("content-type=%r (wanted %r)" % (hdr.get("content-type"), content_type))
    if disposition is not None and not str(hdr.get("content-disposition", "")).startswith(disposition):
        problems.append("content-disposition=%r (wanted %s)" % (hdr.get("content-disposition"), disposition))
    if hdr.get("x-content-type-options") != "nosniff":
        problems.append("x-content-type-options=%r (wanted nosniff)" % (hdr.get("x-content-type-options"),))
    if length is not None and str(hdr.get("content-length")) != str(length):
        problems.append("content-length=%r (wanted %s)" % (hdr.get("content-length"), length))
    if problems:
        bad(label, ", ".join(problems))
    else:
        ok(label)


def files_created():
    """Host state + source API after a create-with-sources: seed, console.db file-fact rows
    (no JSON facts), staging consumed, refusal before any container/seed/DB row, GET /sources
    and source downloads."""
    sid = E("FILES_SID")
    state = E("STATE_REAL")
    refused_sid = E("REFUSED_SID")
    text = read_bytes(E("FILES_TEXT"))
    nested = read_bytes(E("FILES_NESTED"))
    if text is None or nested is None:
        bad("files-created: the expected upload fixture files are missing")
        sys.exit(1)

    seed_text = read_bytes(state + "/workspaces/" + sid + "/sources/notes.txt")
    seed_nested = read_bytes(state + "/workspaces/" + sid + "/sources/docs/note.txt")
    expect("files-created: host seed workspaces/<id>/sources/notes.txt matches the uploaded bytes", seed_text, text)
    expect("files-created: host seed workspaces/<id>/sources/docs/note.txt matches the nested upload", seed_nested, nested)

    by_path = {}
    db = db_open_ro()
    try:
        mode_rows = db.execute("SELECT mode FROM file_sessions WHERE session = ?", (sid,)).fetchall()
        expect("files-created: console.db file_sessions mode is files", mode_rows, [("files",)])
        cols = ("id", "kind", "title", "path", "bytes", "sha256", "original_name", "created_at")
        rows = db.execute(
            "SELECT id, kind, title, path, bytes, sha256, original_name, created_at "
            "FROM sources WHERE session = ? ORDER BY rowid", (sid,)).fetchall()
        expect("files-created: console.db sources lists two sources", len(rows), 2)
        by_path = {row[3]: dict(zip(cols, row)) for row in rows}
        for rel, expected_bytes in (("sources/notes.txt", text), ("sources/docs/note.txt", nested)):
            entry = by_path.get(rel)
            if not isinstance(entry, dict):
                bad("files-created: console.db sources has no row for " + rel)
                continue
            expect_true("files-created: console.db source %s has a src_<24 hex> id" % rel,
                        id_ok(entry.get("id"), "src"), "id=%r" % (entry.get("id"),))
            expect("files-created: console.db source %s kind is upload" % rel, entry.get("kind"), "upload")
            expect("files-created: console.db source %s bytes match" % rel, entry.get("bytes"), len(expected_bytes))
            expect("files-created: console.db source %s sha256 matches" % rel, entry.get("sha256"), sha256_hex(expected_bytes))
            expect("files-created: console.db source %s original_name" % rel, entry.get("original_name"), rel[len("sources/"):])
            expect_true("files-created: console.db source %s has a title and created_at" % rel,
                        isinstance(entry.get("title"), str) and len(entry["title"]) > 0
                        and non_empty_created(entry.get("created_at")),
                        "title=%r created_at=%r" % (entry.get("title"), entry.get("created_at")))
        # The files create records a launch row and ok launch/attach audit rows.
        launch_rows = db.execute(
            "SELECT ts, request_id, record_json FROM launches WHERE session = ? ORDER BY seq",
            (sid,)).fetchall()
        expect_true("files-created: console.db launches records the files session launch",
                    len(launch_rows) >= 1 and all(isinstance(r[2], str) and sid in r[2] for r in launch_rows),
                    "rows=%r" % ([(r[0], r[1]) for r in launch_rows],))
        if launch_rows:
            record = json.loads(launch_rows[-1][2])
            expect("files-created: the launch record_json names the session and task",
                   (record.get("session"), record.get("task")), (sid, E("FILES_TASK")))
            expect_true("files-created: the launch row carries a positive unix ts",
                        isinstance(launch_rows[-1][0], int) and launch_rows[-1][0] > 0,
                        "ts=%r" % (launch_rows[-1][0],))
        audit_rows = db.execute(
            "SELECT action, ok FROM console_audit WHERE session = ? ORDER BY seq", (sid,)).fetchall()
        expect_true("files-created: console_audit records ok launch and attach for the files session",
                    ("launch", 1) in audit_rows and ("attach", 1) in audit_rows,
                    "rows=%r" % (audit_rows,))
        # A refused tool-first create leaves no file-fact rows for that session.
        expect("files-created: the refused create left no file_sessions row",
               db.execute("SELECT COUNT(*) FROM file_sessions WHERE session = ?", (refused_sid,)).fetchone()[0], 0)
        expect("files-created: the refused create left no sources rows",
               db.execute("SELECT COUNT(*) FROM sources WHERE session = ?", (refused_sid,)).fetchone()[0], 0)
    finally:
        db.close()

    # Facts are host-only in console.db: no legacy JSON facts are written, and nothing lands
    # in the session directory a session Pod can write.
    facts_dir = state + "/files/" + sid
    legacy_paths = (facts_dir + "/sources.json", facts_dir + "/artifacts.json",
                    state + "/sessions/" + sid + "/sources.json",
                    state + "/sessions/" + sid + "/artifacts.json",
                    state + "/sessions/" + sid + "/artifacts")
    expect_true("files-created: no JSON file facts under files/<id>/ or sessions/<id>/ (facts are in console.db)",
                not any(os.path.exists(p) for p in legacy_paths),
                "present: %r" % ([p for p in legacy_paths if os.path.exists(p)],))

    # A successful create consumes the staging directories.
    for upload_var in ("UPLOAD_TEXT_ID", "UPLOAD_NESTED_ID"):
        uid = E(upload_var)
        if uid:
            expect_true("files-created: create consumed staging upload " + upload_var,
                        not os.path.exists(state + "/uploads/" + uid),
                        "still at " + state + "/uploads/" + uid)

    # Tool-first + sources: refused with an allow_shell explanation, before any container,
    # seed, DB row or JSON fact.
    refused = read_json(E("FILES_REFUSED_JSON"))
    msg = refused.get("error") if isinstance(refused, dict) else None
    expect_true("files-created: the refused tool-first create explains allow_shell",
                isinstance(msg, str) and "allow_shell" in msg, "error=%r" % (msg,))
    expect_true("files-created: the refused create left no workspace seed",
                not os.path.exists(state + "/workspaces/" + refused_sid),
                state + "/workspaces/" + refused_sid + " exists")
    refused_facts = (state + "/files/" + refused_sid + "/sources.json",
                     state + "/files/" + refused_sid + "/artifacts.json",
                     state + "/sessions/" + refused_sid + "/sources.json")
    expect_true("files-created: the refused create left no JSON facts under files/<id>/ or sessions/<id>/",
                not any(os.path.exists(p) for p in refused_facts),
                "present: %r" % ([p for p in refused_facts if os.path.exists(p)],))
    for name in ("limes-" + refused_sid, "limes-" + refused_sid + "-gateway"):
        expect_true("files-created: the refused create started no container " + name,
                    inspect(name) is None, "container exists")

    # GET /sources: the same set as console.db, no bytes.
    listing = read_json(E("FILES_SOURCES_JSON"))
    if not isinstance(listing, dict):
        bad("files-created: GET /sources body is missing or unreadable")
    else:
        expect("files-created: GET /sources names the session", listing.get("session"), sid)
        listed = listing.get("sources") if isinstance(listing.get("sources"), list) else []
        expect("files-created: GET /sources lists two sources", len(listed), 2)
        listed_by_path = {s.get("path"): s for s in listed if isinstance(s, dict)}
        for rel, expected_bytes in (("sources/notes.txt", text), ("sources/docs/note.txt", nested)):
            entry = listed_by_path.get(rel)
            if not isinstance(entry, dict):
                bad("files-created: GET /sources has no entry for " + rel)
                continue
            expect("files-created: GET /sources entry %s bytes match" % rel, entry.get("bytes"), len(expected_bytes))
            expect("files-created: GET /sources entry %s sha256 matches" % rel, entry.get("sha256"), sha256_hex(expected_bytes))
            expect("files-created: GET /sources entry %s original_name" % rel, entry.get("original_name"), rel[len("sources/"):])
            expect_true("files-created: GET /sources entry %s id matches console.db" % rel,
                        isinstance(entry.get("id"), str) and isinstance(by_path.get(rel), dict)
                        and entry.get("id") == by_path[rel].get("id"), "id=%r" % (entry.get("id"),))

    # Source downloads: original bytes, octet-stream attachment, nosniff, exact length.
    for name, bin_var, hdr_var, expected in (
        ("notes.txt", "FILES_SOURCE_TEXT_BIN", "FILES_SOURCE_TEXT_HDR", text),
        ("docs/note.txt", "FILES_SOURCE_NESTED_BIN", "FILES_SOURCE_NESTED_HDR", nested),
    ):
        body = read_bytes(E(bin_var))
        expect("files-created: downloaded source %s bytes match the upload" % name, body, expected)
        headers_are("files-created: downloaded source %s is an octet-stream attachment with nosniff" % name,
                    read_headers(E(hdr_var)), content_type="application/octet-stream",
                    disposition="attachment", length=len(expected))

    if fails:
        sys.exit(1)


def files_finished():
    """After the mock-LLM run: workspace tree, diff, declared outputs artifact, pinned
    artifact, human files, previews, downloads and the traversal refusal, from the saved API
    bodies, console.db and host files."""
    sid = E("FILES_SID")
    state = E("STATE_REAL")
    human_fixture = read_bytes(E("FILES_HUMAN_NOTE")) or b""
    human_path = state + "/human/" + sid + "/files/human-note.txt"
    report = read_bytes(state + "/ephemeral/" + sid + "/work/outputs/report.md")
    if not report:
        bad("files-finished: the agent's outputs/report.md is missing or empty in the working copy")
        report = b""
    else:
        expect_true("files-finished: the agent wrote outputs/report.md including the human note",
                    b"Smoke report" in report and human_fixture and human_fixture in report,
                    "content=%r" % (report[:120],))
    expect("files-finished: the host human file human/<id>/files/human-note.txt matches the person's bytes",
           read_bytes(human_path), human_fixture)
    # The agent may run as a different uid than the console (the root bootstrap hands
    # sessions to uid 1000), so the human channel must be readable/traversable across uids:
    # human/<id> and files/ are 0755-ish, the file is 0644 (like inbox.jsonl), never private
    # 0700/0600. The human dir itself may be launcher-created or pre-existing, so only require
    # other-read+exec on it; files/ and the file are exact.
    try:
        human_dir_mode = os.stat(state + "/human/" + sid).st_mode & 0o777
        files_dir_mode = oct(os.stat(state + "/human/" + sid + "/files").st_mode & 0o777)
        human_file_mode = oct(os.stat(human_path).st_mode & 0o777)
    except OSError:
        human_dir_mode = 0
        files_dir_mode = human_file_mode = "missing"
    expect_true("files-finished: the human channel dir is other-readable and traversable (not private 0700)",
                (human_dir_mode & 0o005) == 0o005, "mode=%s" % oct(human_dir_mode))
    expect("files-finished: the human files dir is 0755 (agent-traversable)", files_dir_mode, "0o755")
    expect("files-finished: the human file is 0644 (agent-readable, like inbox.jsonl)", human_file_mode, "0o644")
    nested = read_bytes(E("FILES_NESTED")) or b""
    text = read_bytes(E("FILES_TEXT")) or b""

    tree = read_json(E("FILES_TREE_JSON"))
    if not isinstance(tree, dict):
        bad("files-finished: GET /workspace body is missing or unreadable")
    else:
        expect("files-finished: GET /workspace names the session", tree.get("session"), sid)
        expect("files-finished: GET /workspace root is the working copy", tree.get("root"), "work")
        expect("files-finished: GET /workspace reports running=false after the run", tree.get("running"), False)
        expect("files-finished: GET /workspace reports diff=true", tree.get("diff"), True)
        expect("files-finished: GET /workspace reports truncated=false for this small tree", tree.get("truncated"), False)
        expect_true("files-finished: GET /workspace skipped is a list", isinstance(tree.get("skipped"), list),
                    repr(tree.get("skipped")))
        entries = tree.get("entries") if isinstance(tree.get("entries"), list) else []
        by_path = {e.get("path"): e for e in entries if isinstance(e, dict)}
        for rel, expected in (("outputs/report.md", report), ("outputs/artifacts.json", None),
                              ("sources/notes.txt", text), ("sources/docs/note.txt", nested)):
            entry = by_path.get(rel)
            if not isinstance(entry, dict):
                bad("files-finished: GET /workspace lists " + rel)
                continue
            expect("files-finished: GET /workspace entry %s is a file" % rel, entry.get("kind"), "file")
            if expected is not None:
                expect("files-finished: GET /workspace entry %s bytes match" % rel, entry.get("bytes"), len(expected))
            expect_true("files-finished: GET /workspace entry %s has an mtime" % rel,
                        isinstance(entry.get("mtime"), int), "mtime=%r" % (entry.get("mtime"),))

    # Diff: non-empty text naming the new output.
    diff = read_bytes(E("FILES_DIFF_BIN")) or b""
    expect_true("files-finished: GET /diff is a non-empty diff naming outputs/report.md",
                len(diff) > 0 and b"outputs/report.md" in diff, "diff=%r" % (diff[:120],))
    expect("files-finished: GET /diff content-type is text/plain; charset=utf-8",
           read_headers(E("FILES_DIFF_HDR")).get("content-type"), "text/plain; charset=utf-8")

    # Lazy snapshot: the declared manifest replaces the convention outputs entry and the
    # manifest itself is never an artifact.
    artifacts = read_json(E("FILES_ARTIFACTS_JSON"))
    if not isinstance(artifacts, dict):
        bad("files-finished: GET /artifacts body is missing or unreadable")
    else:
        expect("files-finished: GET /artifacts names the session", artifacts.get("session"), sid)
        items = artifacts.get("artifacts") if isinstance(artifacts.get("artifacts"), list) else []
        expect("files-finished: GET /artifacts lazily snapshots one declared artifact (manifest excluded)", len(items), 1)
        declared = [a for a in items if isinstance(a, dict) and a.get("from") == "declared"]
        convention = [a for a in items if isinstance(a, dict) and a.get("from") == "outputs"]
        expect("files-finished: the declared artifact has from=declared and no convention outputs entry",
               (len(declared), len(convention)), (1, 0))
        declared_artifact = declared[0] if declared else {}
        expect("files-finished: the declared artifact path is outputs/report.md",
               declared_artifact.get("path"), "outputs/report.md")
        expect("files-finished: the declared artifact keeps the manifest title",
               declared_artifact.get("title"), "Smoke report")
        expect("files-finished: the declared artifact bytes match the report",
               declared_artifact.get("bytes"), len(report))
        expect("files-finished: the declared artifact sha256 matches the report",
               declared_artifact.get("sha256"), sha256_hex(report))
        expect_true("files-finished: the declared artifact id is art_<24 hex>",
                    id_ok(declared_artifact.get("id"), "art"), "id=%r" % (declared_artifact.get("id"),))
        expect("files-finished: the declared artifact id is the one the shell downloaded",
               declared_artifact.get("id"), E("ART_OUTPUT_ID"))
        expect_true("files-finished: the declared artifact has a title and created_at",
                    isinstance(declared_artifact.get("title"), str) and len(declared_artifact["title"]) > 0
                    and non_empty_created(declared_artifact.get("created_at")),
                    "title=%r created_at=%r" % (declared_artifact.get("title"), declared_artifact.get("created_at")))
        expect_true("files-finished: outputs/artifacts.json is never an artifact",
                    not any(isinstance(a, dict) and str(a.get("path", "")).endswith("artifacts.json") for a in items),
                    "items=%r" % (items,))

    body = read_bytes(E("FILES_ARTIFACT_OUTPUT_BIN"))
    expect("files-finished: downloaded declared outputs/report.md artifact matches the report", body, report)
    headers_are("files-finished: declared artifact download is an octet-stream attachment with nosniff",
                read_headers(E("FILES_ARTIFACT_OUTPUT_HDR")), content_type="application/octet-stream",
                disposition="attachment", length=len(report))

    body = read_bytes(E("FILES_PREVIEW_OUTPUT_BIN"))
    expect("files-finished: the artifact preview returns the report bytes", body, report)
    headers_are("files-finished: markdown artifact preview is text/plain; charset=utf-8 inline with nosniff",
                read_headers(E("FILES_PREVIEW_OUTPUT_HDR")), content_type="text/plain; charset=utf-8",
                disposition="inline", length=len(report))

    body = read_bytes(E("FILES_WS_PREVIEW_BIN"))
    expect("files-finished: workspace preview returns the report bytes", body, report)
    headers_are("files-finished: markdown workspace preview is text/plain; charset=utf-8 inline with nosniff",
                read_headers(E("FILES_WS_PREVIEW_HDR")), content_type="text/plain; charset=utf-8",
                disposition="inline", length=len(report))

    # Pin: a workspace file outside outputs/, from:"pinned", idempotent.
    pin = read_json(E("FILES_PIN_JSON"))
    pin_artifact = pin.get("artifact") if isinstance(pin, dict) else None
    if not isinstance(pin_artifact, dict):
        bad("files-finished: POST /artifacts pin body is missing or unreadable")
    else:
        expect("files-finished: the first pin reports created=true", pin.get("created"), True)
        expect("files-finished: the pinned artifact id is the one the shell used",
               pin_artifact.get("id"), E("PIN_ID"))
        expect_true("files-finished: the pinned artifact id is art_<24 hex>",
                    id_ok(pin_artifact.get("id"), "art"), "id=%r" % (pin_artifact.get("id"),))
        expect("files-finished: the pinned artifact records from=pinned", pin_artifact.get("from"), "pinned")
        expect("files-finished: the pinned artifact keeps the workspace-relative path",
               pin_artifact.get("path"), "sources/docs/note.txt")
        expect("files-finished: the pinned artifact bytes match the nested source",
               pin_artifact.get("bytes"), len(nested))
        expect("files-finished: the pinned artifact sha256 matches the nested source",
               pin_artifact.get("sha256"), sha256_hex(nested))
        expect_true("files-finished: the pinned artifact has a title and created_at",
                    isinstance(pin_artifact.get("title"), str) and len(pin_artifact["title"]) > 0
                    and non_empty_created(pin_artifact.get("created_at")),
                    "title=%r created_at=%r" % (pin_artifact.get("title"), pin_artifact.get("created_at")))

    pin2 = read_json(E("FILES_PIN2_JSON"))
    pin2_artifact = pin2.get("artifact") if isinstance(pin2, dict) else None
    expect("files-finished: the repeated pin reports created=false",
           pin2.get("created") if isinstance(pin2, dict) else None, False)
    expect("files-finished: the repeated pin returns the same artifact id",
           pin2_artifact.get("id") if isinstance(pin2_artifact, dict) else None, E("PIN_ID"))

    artifacts2 = read_json(E("FILES_ARTIFACTS2_JSON"))
    if not isinstance(artifacts2, dict):
        bad("files-finished: GET /artifacts after the pin is missing or unreadable")
    else:
        items2 = artifacts2.get("artifacts") if isinstance(artifacts2.get("artifacts"), list) else []
        expect("files-finished: GET /artifacts after the pin lists declared and pinned", len(items2), 2)
        pinned2 = [a for a in items2 if isinstance(a, dict) and a.get("from") == "pinned"]
        expect("files-finished: the pinned artifact appears in GET /artifacts with from=pinned", len(pinned2), 1)
        expect("files-finished: the pinned entry is the same artifact id",
               pinned2[0].get("id") if pinned2 else None, E("PIN_ID"))
        expect("files-finished: the declared artifact survives the pin",
               len([a for a in items2 if isinstance(a, dict) and a.get("from") == "declared"
                    and a.get("path") == "outputs/report.md" and a.get("title") == "Smoke report"]), 1)

    # File-fact rows live in console.db; artifact snapshot bytes remain files under
    # files/<id>/artifacts/<artifact-id>/<relpath>; human files live on the human channel.
    facts_dir = state + "/files/" + sid
    out_aid = E("ART_OUTPUT_ID")
    pin_aid = E("PIN_ID")
    out_snapshot = facts_dir + "/artifacts/" + out_aid + "/outputs/report.md"
    pin_snapshot = facts_dir + "/artifacts/" + pin_aid + "/sources/docs/note.txt"
    db = db_open_ro()
    try:
        cols = ("id", "title", "path", "bytes", "sha256", "from", "created_at")
        rows = db.execute(
            'SELECT id, title, path, bytes, sha256, "from", created_at FROM artifacts '
            "WHERE session = ? ORDER BY created_at, id", (sid,)).fetchall()
        db_artifacts = [dict(zip(cols, row)) for row in rows]
        expect("files-finished: console.db artifacts lists two rows (declared + pinned)", len(db_artifacts), 2)
        by_from = {a["from"]: a for a in db_artifacts}
        expect("files-finished: console.db has no convention outputs artifact row",
               "outputs" in by_from, False)
        out_row = by_from.get("declared", {})
        expect("files-finished: console.db declared artifact is outputs/report.md 'Smoke report' with the API id",
               (out_row.get("id"), out_row.get("path"), out_row.get("title")),
               (out_aid, "outputs/report.md", "Smoke report"))
        expect("files-finished: console.db declared artifact bytes/sha256 match the report",
               (out_row.get("bytes"), out_row.get("sha256")), (len(report), sha256_hex(report)))
        pin_row = by_from.get("pinned", {})
        expect("files-finished: console.db pinned artifact is sources/docs/note.txt with the API id",
               (pin_row.get("id"), pin_row.get("path")), (pin_aid, "sources/docs/note.txt"))
        expect("files-finished: console.db pinned artifact bytes/sha256 match the nested source",
               (pin_row.get("bytes"), pin_row.get("sha256")), (len(nested), sha256_hex(nested)))

        # human_files row + human file is not a source.
        hrows = db.execute(
            "SELECT id, session, name, bytes, sha256, created_at FROM human_files "
            "WHERE session = ? ORDER BY rowid", (sid,)).fetchall()
        expect("files-finished: console.db human_files lists one row", len(hrows), 1)
        if hrows:
            hid, hsession, hname, hbytes, hsha, hcreated = hrows[0]
            expect("files-finished: human_files row name/session", (hname, hsession), ("human-note.txt", sid))
            expect_true("files-finished: human_files row id is hf_<24 hex>", id_ok(hid, "hf"), "id=%r" % (hid,))
            expect("files-finished: human_files row id is the API id", hid, E("HUMAN_FILE_ID"))
            expect("files-finished: human_files row bytes/sha256 match the person's file",
                   (hbytes, hsha), (len(human_fixture), sha256_hex(human_fixture)))
            expect_true("files-finished: human_files row created_at is positive",
                        isinstance(hcreated, int) and hcreated > 0, "created_at=%r" % (hcreated,))
        source_rows = db.execute(
            "SELECT path FROM sources WHERE session = ? ORDER BY rowid", (sid,)).fetchall()
        expect("files-finished: sources still lists only the two sources (human file is not a source)",
               [r[0] for r in source_rows], ["sources/notes.txt", "sources/docs/note.txt"])
        expect("files-finished: console.db file_sessions mode is still files",
               db.execute("SELECT mode FROM file_sessions WHERE session = ?", (sid,)).fetchall(), [("files",)])

        audit_rows = db.execute(
            "SELECT action, ok FROM console_audit WHERE session = ? ORDER BY seq", (sid,)).fetchall()
        expect_true("files-finished: console_audit records ok human_file, attach, artifact_pin and artifact_download rows",
                    ("human_file", 1) in audit_rows and ("attach", 1) in audit_rows
                    and ("artifact_pin", 1) in audit_rows
                    and sum(1 for a in audit_rows if a == ("artifact_download", 1)) >= 2,
                    "rows=%r" % (audit_rows,))
        expect_true("files-finished: console_audit records the failed human_file attempts (duplicate + not-running)",
                    sum(1 for a in audit_rows if a == ("human_file", 0)) >= 2,
                    "rows=%r" % (audit_rows,))
    finally:
        db.close()

    # Snapshots: declared report bytes include the human note; manifest is not snapshotted.
    snap = read_bytes(out_snapshot) or b""
    manifest_snapshot = facts_dir + "/artifacts/" + out_aid + "/outputs/artifacts.json"
    expect_true("files-finished: snapshots are files under files/<id>/artifacts/; declared one includes the human note; manifest excluded",
                os.path.isfile(out_snapshot) and snap == report and human_fixture and human_fixture in snap
                and not os.path.exists(manifest_snapshot)
                and os.path.isfile(pin_snapshot) and read_bytes(pin_snapshot) == nested,
                "snapshots=%r/%r manifest=%r human_note=%r" % (
                    os.path.isfile(out_snapshot), os.path.isfile(pin_snapshot),
                    os.path.exists(manifest_snapshot), human_fixture in snap))
    expect_true("files-finished: the human file is not in the seed or sources JSON; no legacy facts exist",
                not os.path.exists(state + "/workspaces/" + sid + "/sources/human-note.txt")
                and not os.path.exists(state + "/workspaces/" + sid + "/sources/human-note-late.txt")
                and not any(os.path.exists(p) for p in (
                    facts_dir + "/sources.json", facts_dir + "/artifacts.json",
                    state + "/sessions/" + sid + "/sources.json",
                    state + "/sessions/" + sid + "/artifacts.json",
                    state + "/sessions/" + sid + "/artifacts")),
                "human seed or legacy facts present")

    if fails:
        sys.exit(1)


def git_out(args, cwd=None):
    # Host-side verification only: the root smoke may read a work copy that the root
    # bootstrap chowned to uid 1000, which git refuses as "dubious ownership" unless told
    # otherwise. `-c safe.directory=*` is test-only and scoped to these verification calls.
    proc = subprocess.run(["git", "-c", "safe.directory=*"] + args, cwd=cwd, capture_output=True, text=True,
                          env={**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"})
    return proc.returncode, proc.stdout, proc.stderr


def git_show(bare, rev_path):
    code, out, _ = git_out(["-C", bare, "show", rev_path])
    return out.encode() if code == 0 else None


def repo_session():
    """The repo/project session's containers: /work read-only seed, writable work copy,
    read-only human channel, uid 1000, and no git token in the agent/gateway environment."""
    sid = E("REPO_SID")
    state_real = E("STATE_REAL")
    agent = inspect("limes-" + sid)
    gateway = inspect("limes-" + sid + "-gateway")
    expect_true("repo-session: agent and gateway containers exist for " + sid,
                agent is not None and gateway is not None,
                "agent=%r gateway=%r" % (agent is not None, gateway is not None))
    if agent is None or gateway is None:
        sys.exit(1)
    check_mount("repo-session: agent mount workspace seed at /work read-only", agent, "/work",
                state_real + "/workspaces/" + sid, False)
    check_mount("repo-session: agent mount state root at /state read-only", agent, "/state",
                state_real, False)
    check_mount("repo-session: agent mount ephemeral directory writable", agent,
                "/state/ephemeral/" + sid, state_real + "/ephemeral/" + sid, True)
    check_mount("repo-session: agent mount human channel at /human read-only", agent, "/human",
                state_real + "/human/" + sid, False)
    expect("repo-session: agent runs as LIMES_LAUNCHER_USER (root bootstrap default)",
           cfg(agent).get("User"), "1000:1000")
    sentinel = E("GIT_TOKEN_SENTINEL")
    for label, obj in (("agent", agent), ("gateway", gateway)):
        env = env_of(obj)
        forbidden = [k for k in ("LIMES_GIT_TOKEN", "LIMES_GIT_TOKEN_FILE") if k in env]
        expect_true("repo-session: %s env has no git token variables" % label,
                    not forbidden, "found " + ",".join(forbidden))
        leaks = [k for k, v in env.items() if sentinel and sentinel in v]
        expect_true("repo-session: %s env never contains the git token sentinel" % label,
                    not leaks, "found in " + ",".join(leaks))
    if fails:
        sys.exit(1)


def repo_finished():
    """After the repo session and its pushes: seed/work contents, diff, export patch, push
    result, remote branch verified with host git, no-changes/no-repo push refusals, DB v3
    git rows and audit."""
    sid = E("REPO_SID")
    noop_sid = E("REPO_NOOP_SID")
    project_sid = E("PROJECT_SID")
    state = E("STATE_REAL")
    bare = E("REPO_BARE_DIR")
    url = E("REPO_URL")
    seed_commit = E("REPO_SEED_COMMIT")
    push_commit = E("REPO_PUSH_COMMIT")
    project_push_commit = E("REPO_PROJECT_PUSH_COMMIT")
    source_id = E("REPO_SOURCE_ID")
    project_source_id = E("PROJECT_SOURCE_ID")
    project_id = E("PROJECT_ID")
    keep_id = E("PROJECT_KEEP_ID")
    sentinel = E("GIT_TOKEN_SENTINEL")

    seed = state + "/workspaces/" + sid
    work = state + "/ephemeral/" + sid + "/work"
    seed_readme = b"# Smoke repository\n"
    seed_app = b"seed app line\n"
    edit_line = b"edited by the smoke agent\n"
    added_line = b"added by the smoke agent\n"

    # Seed: the clone (with .git) is unchanged by the agent and by push.
    expect("repo-finished: the seed README.md is the original commit's content",
           read_bytes(seed + "/README.md"), seed_readme)
    expect("repo-finished: the seed app.txt is the original commit's content",
           read_bytes(seed + "/app.txt"), seed_app)
    expect_true("repo-finished: the seed contains .git (a real clone on the shared claim)",
                os.path.isdir(seed + "/.git") and os.path.isfile(seed + "/.git/HEAD"),
                "seed=" + seed)
    expect_true("repo-finished: the seed has no agent-added new-file.txt",
                not os.path.exists(seed + "/new-file.txt"), "seed contains new-file.txt")

    # Work copy: the mock agent's edits, plus the commit push created (clean afterwards).
    expect("repo-finished: the work-copy README.md has the appended edit",
           read_bytes(work + "/README.md"), seed_readme + edit_line)
    expect("repo-finished: the work-copy new-file.txt has the added content",
           read_bytes(work + "/new-file.txt"), added_line)
    expect("repo-finished: the work-copy app.txt is unchanged", read_bytes(work + "/app.txt"), seed_app)
    expect_true("repo-finished: the work copy also contains .git", os.path.isdir(work + "/.git"),
                "work=" + work)
    code, head, _ = git_out(["-C", work, "rev-parse", "HEAD"])
    expect("repo-finished: the work-copy HEAD is the pushed commit", head.strip() if code == 0 else "", push_commit)
    code, status, _ = git_out(["-C", work, "status", "--porcelain"])
    expect("repo-finished: push committed the work-copy changes (clean status)", status.strip() if code == 0 else "?", "")
    code, ident, _ = git_out(["-C", work, "log", "-1", "--format=%an|%ae|%s"])
    expect("repo-finished: push used author Limes <agent@localhost> and the session message",
           ident.strip() if code == 0 else "", "Limes|agent@localhost|limes: session " + sid)

    # Diff and export patch: the same host-written diff, served as limes-<id>.patch.
    diff = read_bytes(E("REPO_DIFF_BIN")) or b""
    host_diff = read_bytes(state + "/ephemeral/" + sid + "/workspace.diff") or b""
    expect_true("repo-finished: GET /diff is non-empty and names the edited and added files",
                len(diff) > 0 and b"README.md" in diff and edit_line in diff and added_line in diff,
                "diff=%r" % (diff[:160],))
    expect_true("repo-finished: GET /diff is the host workspace.diff", diff == host_diff, "diff differs")
    expect_true("repo-finished: workspace.diff excludes .git", b".git/" not in diff, "diff mentions .git/")
    patch = read_bytes(E("REPO_PATCH_BIN")) or b""
    expect_true("repo-finished: export/patch returns the workspace.diff bytes containing the change",
                patch == host_diff and edit_line in patch and added_line in patch,
                "patch=%r" % (patch[:160],))
    patch_hdr = read_headers(E("REPO_PATCH_HDR"))
    headers_are("repo-finished: export/patch is a text attachment with nosniff",
                patch_hdr, content_type="text/plain; charset=utf-8",
                disposition="attachment", length=len(host_diff))
    expect_true("repo-finished: export/patch's attachment names limes-<id>.patch",
                "limes-%s.patch" % sid in str(patch_hdr.get("content-disposition", "")),
                repr(patch_hdr.get("content-disposition")))
    head_hdr = read_headers(E("REPO_PATCH_HEAD_HDR"))
    expect("repo-finished: HEAD export/patch body is empty", read_bytes(E("REPO_PATCH_HEAD_BIN")), b"")
    expect("repo-finished: HEAD export/patch carries the same attachment headers",
           (head_hdr.get("content-type"), head_hdr.get("content-disposition"),
            str(head_hdr.get("content-length")), head_hdr.get("x-content-type-options")),
           ("text/plain; charset=utf-8", patch_hdr.get("content-disposition"),
            str(len(host_diff)), "nosniff"))

    # Push response and the remote branch (verified with host git).
    push = read_json(E("REPO_PUSH_JSON"))
    if not isinstance(push, dict):
        bad("repo-finished: push response is missing or unreadable")
        push = {}
    expect("repo-finished: push response names the session", push.get("session"), sid)
    expect("repo-finished: push response names the branch", push.get("branch"), "smoke-branch")
    expect("repo-finished: push response reports pushed:true", push.get("pushed"), True)
    expect_true("repo-finished: push response commit is 40-hex",
                isinstance(push.get("commit"), str) and len(push["commit"]) == 40
                and all(c in "0123456789abcdef" for c in push["commit"]),
                "commit=%r" % (push.get("commit"),))
    expect("repo-finished: push response commit is the remote branch commit", push.get("commit"), push_commit)
    push2 = read_json(E("REPO_PUSH2_JSON"))
    expect("repo-finished: the repeated push returns the same commit",
           push2.get("commit") if isinstance(push2, dict) else None, push_commit)

    code, out, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/smoke-branch"])
    expect("repo-finished: the bare remote has refs/heads/smoke-branch at the pushed commit",
           out.strip() if code == 0 else "", push_commit)
    code, out, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/smoke-branch^"])
    expect("repo-finished: the pushed commit's parent is the cloned base commit",
           out.strip() if code == 0 else "", seed_commit)
    expect("repo-finished: the remote README.md on smoke-branch has the edit",
           git_show(bare, "smoke-branch:README.md"), seed_readme + edit_line)
    expect("repo-finished: the remote new-file.txt on smoke-branch has the added content",
           git_show(bare, "smoke-branch:new-file.txt"), added_line)
    expect("repo-finished: the remote app.txt on smoke-branch is unchanged",
           git_show(bare, "smoke-branch:app.txt"), seed_app)
    code, ident, _ = git_out(["-C", bare, "log", "-1", "--format=%an|%ae|%s", "smoke-branch"])
    expect("repo-finished: the pushed commit is authored by Limes <agent@localhost>",
           ident.strip() if code == 0 else "", "Limes|agent@localhost|limes: session " + sid)
    code, tree, _ = git_out(["-C", bare, "ls-tree", "-r", "--name-only", "smoke-branch"])
    expect_true("repo-finished: the pushed branch never tracks .git",
                code == 0 and ".git" not in [p for p in tree.splitlines()],
                "tree=%r" % (tree.splitlines()[:12],))
    code, out, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/main"])
    expect("repo-finished: pushing smoke-branch did not move the remote main branch",
           out.strip() if code == 0 else "", seed_commit)

    # No-changes repo session: the host still writes an empty workspace.diff, so export/patch
    # and /diff are 200 with an empty body (404 is only before the diff is written, e.g. while
    # running — covered by the server unit tests). Push is 409 and creates no branch.
    noop_patch = read_bytes(E("REPO_NOOP_PATCH_BIN"))
    noop_patch_hdr = read_headers(E("REPO_NOOP_PATCH_HDR"))
    expect("repo-finished: export/patch on the no-changes session has an empty body",
           noop_patch, b"")
    headers_are("repo-finished: no-changes export/patch is a text attachment named limes-<id>.patch with nosniff and length 0",
                noop_patch_hdr, content_type="text/plain; charset=utf-8",
                disposition="attachment", length=0)
    expect_true("repo-finished: no-changes export/patch's attachment names limes-<id>.patch",
                "limes-%s.patch" % noop_sid in str(noop_patch_hdr.get("content-disposition", "")),
                repr(noop_patch_hdr.get("content-disposition")))
    expect("repo-finished: GET /diff on the no-changes session has an empty body",
           read_bytes(E("REPO_NOOP_DIFF_BIN")), b"")
    noop_push = read_json(E("REPO_NOOP_PUSH_JSON"))
    expect_true("repo-finished: pushing a repo session with no changes answers 409 'no changes to push'",
                isinstance(noop_push, dict)
                and "no changes to push" in (noop_push.get("error") or ""),
                repr(noop_push)[:200])
    code, _, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/limes/" + noop_sid])
    expect("repo-finished: the no-changes session created no remote branch",
           "absent" if code != 0 else "present", "absent")

    # Project session: default branch limes/<sid> and its report on the remote.
    project_push = read_json(E("PROJECT_PUSH_JSON"))
    if not isinstance(project_push, dict):
        bad("repo-finished: project push response is missing or unreadable")
        project_push = {}
    expect("repo-finished: project push names the session", project_push.get("session"), project_sid)
    expect("repo-finished: project push uses the default branch limes/<session>",
           project_push.get("branch"), "limes/" + project_sid)
    expect("repo-finished: project push returns pushed:true", project_push.get("pushed"), True)
    expect("repo-finished: project push commit is the remote branch commit",
           project_push.get("commit"), project_push_commit)
    code, out, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/limes/" + project_sid])
    expect("repo-finished: the bare remote has refs/heads/limes/<project-session>",
           out.strip() if code == 0 else "", project_push_commit)
    report = git_show(bare, "limes/" + project_sid + ":outputs/project-report.md") or b""
    expect_true("repo-finished: the pushed project branch contains the report built from project.md",
                E("PROJECT_INSTRUCTIONS").encode() in report and report.startswith(b"# Project report\n\n"),
                "report=%r" % (report[:120],))
    expect("repo-finished: the pushed project branch keeps the cloned README.md",
           git_show(bare, "limes/" + project_sid + ":README.md"), seed_readme)
    code, out, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/main"])
    expect("repo-finished: pushing the project branch did not move remote main",
           out.strip() if code == 0 else "", seed_commit)

    # DB v4: repo mode, git source rows, projects row (the kept one), launch project_id, audit.
    db = db_open_ro()
    try:
        expect("repo-finished: PRAGMA user_version is 7 (schema v7)", db.execute("PRAGMA user_version").fetchone()[0], 7)
        tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        expect_true("repo-finished: schema has a projects table", "projects" in tables, "tables=%r" % (sorted(tables),))
        modes = dict(db.execute("SELECT session, mode FROM file_sessions").fetchall())
        expect("repo-finished: the repo session is file_sessions.mode='repo'", modes.get(sid), "repo")
        expect("repo-finished: the no-changes repo session is mode='repo'", modes.get(noop_sid), "repo")
        expect("repo-finished: the project session is mode='repo'", modes.get(project_sid), "repo")
        expect("repo-finished: the files session stays mode='files'", modes.get(E("SID_FILES")), "files")

        cols = {r[1] for r in db.execute("PRAGMA table_info(sources)")}
        expect_true("repo-finished: sources has url/ref/commit columns",
                    {"url", "ref", "commit"} <= cols, "columns=%r" % (sorted(cols),))
        rows = db.execute(
            'SELECT id, kind, title, path, bytes, sha256, original_name, url, ref, "commit" '
            "FROM sources WHERE session = ? ORDER BY rowid", (sid,)).fetchall()
        expect("repo-finished: the repo session has exactly one git source row", len(rows), 1)
        if rows:
            rid, kind, title, path, nbytes, sha, original, rurl, ref, commit = rows[0]
            expect("repo-finished: the git row is kind/url/path/bytes/sha/original_name",
                   (kind, rurl, path, nbytes, sha, original),
                   ("git", url, "", 0, "", url))
            expect("repo-finished: the git row title is the repo basename", title, "repo")
            expect("repo-finished: the git row has no requested ref (NULL)", ref, None)
            expect("repo-finished: the git row commit is the cloned 40-hex commit", commit, seed_commit)
            expect("repo-finished: the git row id is the API source id", rid, source_id)

        prows = db.execute(
            "SELECT id, kind, url, ref, \"commit\" FROM sources WHERE session = ? ORDER BY rowid",
            (project_sid,)).fetchall()
        expect("repo-finished: the project session has one git source row", len(prows), 1)
        if prows:
            pid_, pkind, purl, pref, pcommit = prows[0]
            expect("repo-finished: the project git row carries url/ref/commit",
                   (pid_, pkind, purl, pref, pcommit),
                   (project_source_id, "git", url, "main", seed_commit))

        launches = {r[0]: r[1] for r in db.execute("SELECT session, record_json FROM launches").fetchall()}
        expect_true("repo-finished: the repo session has a launch record", sid in launches, "missing")
        expect_true("repo-finished: the project session has a launch record", project_sid in launches, "missing")
        try:
            repo_rec = json.loads(launches.get(sid, "{}"))
            proj_rec = json.loads(launches.get(project_sid, "{}"))
        except Exception:
            repo_rec, proj_rec = {}, {}
        expect_true("repo-finished: the repo launch record has no project_id",
                    not repo_rec.get("project_id"), "project_id=%r" % (repo_rec.get("project_id"),))
        expect("repo-finished: the project launch record carries project_id",
               proj_rec.get("project_id"), project_id)

        projects = db.execute(
            "SELECT id, name, repo_url, ref, instructions FROM projects ORDER BY created_at DESC, id ASC"
        ).fetchall()
        expect("repo-finished: the deleted project is gone and the kept project remains", len(projects), 1)
        if projects:
            kid, kname, kurl, kref, kinstr = projects[0]
            expect("repo-finished: the kept project row is intact",
                   (kid, kname, kurl, kref, kinstr),
                   (keep_id, "Smoke kept project", url, None, "Kept for the down check."))

        audit = db.execute(
            "SELECT action, session, ok FROM console_audit ORDER BY seq").fetchall()
        ok_push = [a for a in audit if a == ("git_push", sid, 1)]
        noop_push_rows = [a for a in audit if a == ("git_push", noop_sid, 0)]
        nonrepo_push_rows = [a for a in audit if a == ("git_push", E("SID_FILES"), 0)]
        expect_true("repo-finished: git_push ok rows for the repo session (first push + repeat)",
                    len(ok_push) >= 2, "rows=%r" % (ok_push,))
        expect_true("repo-finished: the project default push is audited git_push ok",
                    ("git_push", project_sid, 1) in audit, "audit=%r" % (audit,))
        expect_true("repo-finished: the no-changes push is audited git_push ok=false",
                    len(noop_push_rows) >= 1, "audit=%r" % (audit,))
        expect_true("repo-finished: the non-repo (files) push is audited git_push ok=false",
                    len(nonrepo_push_rows) >= 1, "audit=%r" % (audit,))
        expect_true("repo-finished: git_push is never audited for bad-branch body validation",
                    not any(a[0] == "git_push" and a[1] == sid and a[2] == 0 for a in audit),
                    "unexpected failed git_push for " + sid)
        expect_true("repo-finished: export/patch is unaudited (no export action rows)",
                    not any(a[0] in ("export", "export_patch", "patch") for a in audit),
                    "audit=%r" % (audit,))
        expect("repo-finished: project_create ok rows (main + kept)",
               len([a for a in audit if a[0] == "project_create" and a[2] == 1]), 2)
        expect_true("repo-finished: project_update ok row",
                    any(a[0] == "project_update" and a[2] == 1 for a in audit), "audit=%r" % (audit,))
        expect_true("repo-finished: project_delete ok and failed rows",
                    any(a[0] == "project_delete" and a[2] == 1 for a in audit)
                    and any(a[0] == "project_delete" and a[2] == 0 for a in audit),
                    "audit=%r" % (audit,))

        # The token sentinel must not be stored in the DB (or its WAL).
        raw = read_bytes(state + "/console.db") or b""
        raw += read_bytes(state + "/console.db-wal") or b""
        expect_true("repo-finished: the git token sentinel is never stored in console.db",
                    sentinel and sentinel.encode() not in raw, "sentinel found in the DB")
    finally:
        db.close()
    if fails:
        sys.exit(1)


def repo_projects():
    """Projects CRUD/validation shapes, update timestamps, the project session's project.md
    and report, and the post-delete state."""
    sid = E("PROJECT_SID")
    project_id = E("PROJECT_ID")
    keep_id = E("PROJECT_KEEP_ID")
    url = E("REPO_URL")
    instructions = E("PROJECT_INSTRUCTIONS")
    state = E("STATE_REAL")
    sentinel = E("GIT_TOKEN_SENTINEL")

    def project_of(path):
        data = read_json(path)
        return data.get("project") if isinstance(data, dict) else None

    created = project_of(E("PROJECT_CREATED_JSON")) or {}
    expect("repo-projects: created project id is prj_<24 hex>", created.get("id"), project_id)
    expect("repo-projects: created project name/repo_url/ref/instructions",
           (created.get("name"), created.get("repo_url"), created.get("ref"), created.get("instructions")),
           ("Smoke project", url, "main", instructions))
    created_at = created.get("created_at")
    expect_true("repo-projects: created_at is a positive int",
                isinstance(created_at, int) and created_at > 0, repr(created_at))

    updated = project_of(E("PROJECT_UPDATED_JSON")) or {}
    expect("repo-projects: updated project keeps the id and replaces the name",
           (updated.get("id"), updated.get("name")), (project_id, "Smoke project updated"))
    expect("repo-projects: updated project keeps repo_url/ref/instructions",
           (updated.get("repo_url"), updated.get("ref"), updated.get("instructions")),
           (url, "main", instructions))
    expect("repo-projects: update preserves created_at", updated.get("created_at"), created_at)
    expect_true("repo-projects: update sets updated_at >= created_at",
                isinstance(updated.get("updated_at"), int) and updated["updated_at"] >= created_at,
                "updated_at=%r" % (updated.get("updated_at"),))

    listing = read_json(E("PROJECT_LIST_JSON"))
    items = (listing.get("projects") if isinstance(listing, dict) else []) or []
    expect("repo-projects: GET /api/projects lists both projects", len(items), 2)
    by_id = {p.get("id"): p for p in items if isinstance(p, dict)}
    expect_true("repo-projects: the list has the updated project and the kept project",
                project_id in by_id and keep_id in by_id, "ids=%r" % (list(by_id),))
    expect("repo-projects: the kept project has ref null and its instructions",
           (by_id.get(keep_id, {}).get("ref"), by_id.get(keep_id, {}).get("instructions")),
           (None, "Kept for the down check."))

    fetched = project_of(E("PROJECT_GET_UPDATED_JSON")) or {}
    expect("repo-projects: GET /api/projects/<id> after PUT returns the updated project",
           (fetched.get("id"), fetched.get("name")), (project_id, "Smoke project updated"))

    session = read_json(E("PROJECT_SESSION_JSON"))
    if not isinstance(session, dict):
        bad("repo-projects: GET /api/sessions/<project session> is unreadable")
        session = {}
    expect("repo-projects: the project session reports its project_id", session.get("project_id"), project_id)

    sessions_list = read_json(E("SESSIONS_LIST_JSON"))
    slist = sessions_list if isinstance(sessions_list, list) else (
        sessions_list.get("sessions") if isinstance(sessions_list, dict) else [])
    slist = slist if isinstance(slist, list) else []
    sby_id = {(s.get("session") or s.get("id")): s for s in slist if isinstance(s, dict)}
    expect("repo-projects: the sessions list includes the project session with project_id",
           sby_id.get(sid, {}).get("project_id"), project_id)
    expect_true("repo-projects: the sessions list has no project_id for the repo session",
                not sby_id.get(E("REPO_SID"), {}).get("project_id"),
                "repo session list entry=%r" % (sby_id.get(E("REPO_SID")),))
    expect_true("repo-projects: the project session is in the sessions list", sid in sby_id,
                "ids=%r" % (list(sby_id),))

    # project.md on the human channel: verbatim instructions, readable by a different-uid agent.
    project_md = state + "/human/" + sid + "/project.md"
    expect("repo-projects: human/<id>/project.md holds the instructions verbatim",
           read_bytes(project_md), instructions.encode())
    try:
        md_mode = oct(os.stat(project_md).st_mode & 0o777)
        md_dir_mode = os.stat(state + "/human/" + sid).st_mode & 0o777
    except OSError:
        md_mode = "missing"
        md_dir_mode = 0
    expect("repo-projects: project.md is 0644 (agent-readable)", md_mode, "0o644")
    expect_true("repo-projects: the human channel dir is other-readable/traversable",
                (md_dir_mode & 0o005) == 0o005, "mode=%s" % oct(md_dir_mode))
    expect_true("repo-projects: project.md is not copied into the seed",
                not os.path.exists(state + "/workspaces/" + sid + "/project.md"),
                "seed contains project.md")

    report = read_bytes(state + "/ephemeral/" + sid + "/work/outputs/project-report.md") or b""
    expect("repo-projects: the agent read /human/project.md into outputs/project-report.md",
           report, b"# Project report\n\n" + instructions.encode())
    expect_true("repo-projects: project.md never carries the git token sentinel",
                not (sentinel and sentinel.encode() in (read_bytes(project_md) or b"")),
                "sentinel found in project.md")

    # Project session sources: one git row with ref main, commit = clone commit.
    src = read_json(E("PROJECT_SOURCES_JSON"))
    sources = (src.get("sources") if isinstance(src, dict) else []) or []
    expect("repo-projects: the project session lists one git source", len(sources), 1)
    entry = sources[0] if sources else {}
    expect("repo-projects: the project git source is kind git with ref main and the clone commit",
           (entry.get("kind"), entry.get("ref"), entry.get("commit"), entry.get("url"),
            entry.get("path"), entry.get("bytes"), entry.get("sha256"), entry.get("original_name")),
           ("git", "main", E("REPO_SEED_COMMIT"), url, "", 0, "", url))
    expect("repo-projects: the project git source id is the API id", entry.get("id"), E("PROJECT_SOURCE_ID"))

    # Kept project is still readable; deleted project is gone from the list.
    keep = project_of(E("PROJECT_KEEP_GET_JSON")) or {}
    expect("repo-projects: the kept project is still readable after the delete",
           (keep.get("id"), keep.get("name")), (keep_id, "Smoke kept project"))
    after = read_json(E("PROJECT_LIST_AFTER_DELETE_JSON"))
    aitems = (after.get("projects") if isinstance(after, dict) else []) or []
    expect("repo-projects: the projects list after delete has only the kept project",
           [p.get("id") for p in aitems if isinstance(p, dict)], [keep_id])

    # The deleted project's session keeps project.md, seed, git source row and launch project_id.
    expect_true("repo-projects: after the project delete the session seed (with .git) and project.md remain",
                os.path.isdir(state + "/workspaces/" + sid + "/.git")
                and os.path.isfile(project_md)
                and os.path.isfile(state + "/workspaces/" + sid + "/README.md"),
                "seed/project.md missing")
    db = db_open_ro()
    try:
        expect("repo-projects: console.db no longer has the deleted project",
               db.execute("SELECT COUNT(*) FROM projects WHERE id = ?", (project_id,)).fetchone()[0], 0)
        expect("repo-projects: console.db still has the kept project row",
               db.execute("SELECT COUNT(*) FROM projects WHERE id = ?", (keep_id,)).fetchone()[0], 1)
        expect("repo-projects: the project session's git source row remains after the project delete",
               db.execute("SELECT COUNT(*) FROM sources WHERE session = ? AND kind = 'git'", (sid,)).fetchone()[0], 1)
        rec = db.execute("SELECT record_json FROM launches WHERE session = ? ORDER BY seq DESC LIMIT 1",
                         (sid,)).fetchone()
        try:
            launch = json.loads(rec[0]) if rec else {}
        except Exception:
            launch = {}
        expect("repo-projects: the launch record still carries project_id after the project delete",
               launch.get("project_id"), project_id)
        audit = db.execute("SELECT action, ok FROM console_audit ORDER BY seq").fetchall()
        expect_true("repo-projects: audit has project_create ok x2, project_update ok, project_delete ok + failed",
                    sum(1 for a in audit if a == ("project_create", 1)) >= 2
                    and ("project_update", 1) in audit
                    and ("project_delete", 1) in audit
                    and ("project_delete", 0) in audit,
                    "audit=%r" % (audit,))
        raw = read_bytes(state + "/console.db") or b""
        raw += read_bytes(state + "/console.db-wal") or b""
        expect_true("repo-projects: the git token sentinel is never stored in console.db",
                    sentinel and sentinel.encode() not in raw, "sentinel found in the DB")
    finally:
        db.close()
    if fails:
        sys.exit(1)


def db_base():
    """First-start database state: console.db WAL/0600/schema, and the seeded legacy
    launches.jsonl + console-audit.jsonl imported once and renamed .imported."""
    state = E("STATE_REAL")
    path = state + "/console.db"
    legacy_sid = E("LEGACY_SID")
    expect_true("db-base: console.db exists under the console home", os.path.isfile(path), path)
    if not os.path.isfile(path):
        sys.exit(1)
    expect("db-base: console.db mode is 0600", db_file_mode(path), "0o600")
    db = db_open_ro()
    try:
        expect("db-base: PRAGMA journal_mode is wal", db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
        expect("db-base: PRAGMA user_version is 7 (schema v7)", db.execute("PRAGMA user_version").fetchone()[0], 7)
        expect("db-base: PRAGMA integrity_check is ok", db.execute("PRAGMA integrity_check").fetchone()[0], "ok")
        tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        expect_true("db-base: schema tables meta, launches, console_audit, file_sessions, sources, artifacts, human_files, projects, tools, tool_builds, capability_grants, control_events exist",
                    {"meta", "launches", "console_audit", "file_sessions", "sources", "artifacts", "human_files", "projects", "tools", "tool_builds", "capability_grants", "control_events"} <= tables,
                    "tables=%r" % (sorted(tables),))
        expect_true("db-base: schema v7 registry/outbox tables providers, provider_sessions, mcp_servers, mcp_server_sessions, skills, secrets, toolhost, outbox exist",
                    {"providers", "provider_sessions", "mcp_servers", "mcp_server_sessions", "skills", "secrets", "toolhost", "outbox"} <= tables,
                    "tables=%r" % (sorted(tables),))
        for table in ("providers", "provider_sessions", "mcp_servers", "mcp_server_sessions", "skills", "secrets"):
            expect("db-base: %s is empty before the person configures it" % table,
                   db.execute("SELECT COUNT(*) FROM " + table).fetchone()[0], 0)
        toolhost_rows = db.execute("SELECT mode, url, image, status FROM toolhost").fetchall()
        expect("db-base: the toolhost singleton has one managed row on the socket launcher",
               len(toolhost_rows), 1)
        if toolhost_rows:
            mode, url, image, status = toolhost_rows[0]
            expect("db-base: toolhost row is managed at the network URL with the configured image",
                   (mode, url, image), ("managed", "http://limes-toolhost:19876", E("TOOLHOST_IMAGE")))
            expect_true("db-base: toolhost is running after the explicit start (or failed without the image)",
                        status in ("running", "failed"), "status=%r" % (status,))
        source_cols = {r[1] for r in db.execute("PRAGMA table_info(sources)")}
        expect_true("db-base: sources has the v3 nullable url/ref/commit columns",
                    {"url", "ref", "commit"} <= source_cols, "columns=%r" % (sorted(source_cols),))
        fs_sql = db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='file_sessions'").fetchone()
        expect_true("db-base: file_sessions mode CHECK allows files, empty and repo",
                    fs_sql is not None and all(m in fs_sql[0] for m in ("'files'", "'empty'", "'repo'")),
                    "sql=%r" % (fs_sql[0] if fs_sql else None,))
        project_cols = [r[1] for r in db.execute("PRAGMA table_info(projects)")]
        expect("db-base: projects columns are id, name, repo_url, ref, instructions, created_at, updated_at",
               project_cols, ["id", "name", "repo_url", "ref", "instructions", "created_at", "updated_at"])
        expect("db-base: projects is empty before any project is created",
               db.execute("SELECT COUNT(*) FROM projects").fetchone()[0], 0)
        meta = dict(db.execute("SELECT key, value FROM meta").fetchall())
        expect("db-base: meta.legacy_imported is 1", meta.get("legacy_imported"), "1")

        legacy_line = ""
        try:
            legacy_line = open(state + "/launches.jsonl.imported", encoding="utf-8").read().strip()
        except OSError:
            legacy_line = ""
        launch_rows = db.execute(
            "SELECT ts, session, request_id, record_json FROM launches WHERE session = ? ORDER BY seq",
            (legacy_sid,)).fetchall()
        expect("db-base: legacy launches.jsonl imported as one launches row", len(launch_rows), 1)
        if launch_rows:
            ts, sess, rid, rec = launch_rows[0]
            expect("db-base: imported launch row keeps the exact record_json and extracted session/request_id",
                   (sess, rid, rec), (legacy_sid, None, legacy_line))
            expect_true("db-base: imported launch ts is a positive unix timestamp",
                        isinstance(ts, int) and ts > 0, "ts=%r" % (ts,))
        audit_rows = db.execute(
            "SELECT ts, user, action, session, ok FROM console_audit WHERE session = ? ORDER BY seq",
            (legacy_sid,)).fetchall()
        expect("db-base: legacy console-audit.jsonl imported as one console_audit row",
               [(r[1], r[2], r[3], r[4]) for r in audit_rows],
               [("legacy-person", "launch", legacy_sid, 1)])
    finally:
        db.close()
    expect_true("db-base: legacy launches.jsonl and console-audit.jsonl are renamed .imported",
                not os.path.exists(state + "/launches.jsonl")
                and os.path.isfile(state + "/launches.jsonl.imported")
                and not os.path.exists(state + "/console-audit.jsonl")
                and os.path.isfile(state + "/console-audit.jsonl.imported"),
                "launches=%r/%r audit=%r/%r" % (
                    os.path.exists(state + "/launches.jsonl"),
                    os.path.isfile(state + "/launches.jsonl.imported"),
                    os.path.exists(state + "/console-audit.jsonl"),
                    os.path.isfile(state + "/console-audit.jsonl.imported")))
    if fails:
        sys.exit(1)


def db_down():
    """After `down`: console.db (v3) persisted with launches/audit/file facts/human_files/
    projects and git source rows, declared+pinned snapshots and the human file remain, repo
    seeds + project.md + bare remote branches remain, and no legacy JSON or agent-writable
    facts or git token exist."""
    state = E("STATE_REAL")
    path = state + "/console.db"
    expect_true("db-down: console.db remains after down", os.path.isfile(path), path)
    if not os.path.isfile(path):
        sys.exit(1)
    expect("db-down: console.db mode is 0600", db_file_mode(path), "0o600")
    files_created = E("FILES_CREATED") == "1"
    stop_created = E("STOP_SESSION_CREATED") == "1"
    sessions = {
        "legacy": E("SID_LEGACY"),
        "dummy": E("SID_DUMMY"),
    }
    if stop_created:
        sessions["soft-stop"] = E("SID_STOP")
    if files_created:
        sessions["files"] = E("SID_FILES")
    repo_created = E("REPO_CREATED") == "1"
    if repo_created:
        sessions["repo"] = E("REPO_SID")
        sessions["repo-noop"] = E("REPO_NOOP_SID")
        sessions["project"] = E("PROJECT_SID")
    fid = E("SID_FILES")
    refused = E("REFUSED_SID")
    bad_repo = E("REPO_BAD_SID")
    db = db_open_rw()
    try:
        expect("db-down: PRAGMA journal_mode is still wal", db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
        expect("db-down: PRAGMA integrity_check is ok after shutdown", db.execute("PRAGMA integrity_check").fetchone()[0], "ok")
        missing = [name for name, sid in sessions.items()
                   if db.execute("SELECT COUNT(*) FROM launches WHERE session = ?", (sid,)).fetchone()[0] < 1]
        expect("db-down: launches still records the legacy and dummy sessions (and soft-stop/files when run)",
               missing, [])
        stop_missing = []
        for name, sid in sessions.items():
            if name == "legacy":
                continue
            rows = db.execute("SELECT record_json FROM launches WHERE session = ? ORDER BY seq",
                              (sid,)).fetchall()
            stopped = False
            for (text,) in rows:
                try:
                    stopped = stopped or isinstance(json.loads(text).get("stopped_at"), int)
                except Exception:
                    pass
            if not stopped:
                stop_missing.append(name)
        expect("db-down: launches kept a stop-marked copy for every started session (dummy and any soft-stop/files)",
               stop_missing, [])
        audit = db.execute("SELECT user, action, session, ok FROM console_audit ORDER BY seq").fetchall()
        def has(action, session):
            return any(a[1] == action and a[2] == session and a[3] == 1 for a in audit)
        expect("db-down: console_audit has ok launch rows for every started session",
               [name for name, sid in sessions.items() if not has("launch", sid)], [])
        expect("db-down: console_audit has ok stop rows for the dummy and any soft-stop/files sessions",
               [name for name, sid in sessions.items() if name != "legacy" and not has("stop", sid)], [])
        if files_created:
            expect("db-down: console_audit has ok human_file, attach, artifact_pin and artifact_download rows for the files session",
                   [a for a in ("human_file", "attach", "artifact_pin", "artifact_download") if not has(a, fid)], [])
            failed_human = [a for a in audit if a[1] == "human_file" and a[2] == fid and a[3] == 0]
            expect_true("db-down: console_audit kept the failed human_file attempts (duplicate + not-running)",
                        len(failed_human) >= 2, "failed=%r" % (failed_human,))
            expect("db-down: file_sessions keeps files mode for the files session",
                   db.execute("SELECT mode FROM file_sessions WHERE session = ?", (fid,)).fetchall(), [("files",)])
            expect("db-down: sources still lists two rows for the files session",
                   db.execute("SELECT COUNT(*) FROM sources WHERE session = ?", (fid,)).fetchone()[0], 2)
            expect("db-down: artifacts still lists two rows for the files session",
                   db.execute("SELECT COUNT(*) FROM artifacts WHERE session = ?", (fid,)).fetchone()[0], 2)
            art_from = [r[0] for r in db.execute(
                'SELECT "from" FROM artifacts WHERE session = ? ORDER BY "from"', (fid,)).fetchall()]
            expect("db-down: artifacts are declared and pinned (no convention outputs row)", art_from, ["declared", "pinned"])
            hrows = db.execute(
                "SELECT id, session, name, bytes, sha256 FROM human_files WHERE session = ? ORDER BY rowid",
                (fid,)).fetchall()
            expect("db-down: human_files still lists one row for the files session", len(hrows), 1)
            if hrows:
                hid, hsession, hname, hbytes, hsha = hrows[0]
                human_fixture = read_bytes(E("FILES_HUMAN_NOTE")) or b""
                expect("db-down: human_files row id/name match",
                       (hid, hname, hsession), (E("HUMAN_FILE_ID"), "human-note.txt", fid))
                expect("db-down: human_files row bytes/sha256 match the person's file",
                       (hbytes, hsha), (len(human_fixture), sha256_hex(human_fixture)))
        if repo_created:
            repo_sid = E("REPO_SID")
            noop_sid = E("REPO_NOOP_SID")
            project_sid = E("PROJECT_SID")
            expect("db-down: file_sessions kept repo mode for the repo, no-changes and project sessions",
                   [db.execute("SELECT mode FROM file_sessions WHERE session = ?", (s,)).fetchall()
                    for s in (repo_sid, noop_sid, project_sid)], [[("repo",)], [("repo",)], [("repo",)]])
            git_rows = db.execute(
                'SELECT session, url, ref, "commit", path, bytes, sha256, original_name FROM sources '
                "WHERE kind = 'git' ORDER BY session").fetchall()
            by_session = {r[0]: r for r in git_rows}
            expect("db-down: git sources kept one row each for repo, no-changes and project sessions",
                   sorted(by_session), sorted([repo_sid, noop_sid, project_sid]))
            repo_row = by_session.get(repo_sid, (None,) * 8)
            expect("db-down: the repo git row keeps url/commit and no ref",
                   (repo_row[1], repo_row[2], repo_row[3], repo_row[4], repo_row[5], repo_row[6], repo_row[7]),
                   (E("REPO_URL"), None, E("REPO_SEED_COMMIT"), "", 0, "", E("REPO_URL")))
            proj_row = by_session.get(project_sid, (None,) * 8)
            expect("db-down: the project git row keeps ref main and the clone commit",
                   (proj_row[1], proj_row[2], proj_row[3]),
                   (E("REPO_URL"), "main", E("REPO_SEED_COMMIT")))
            expect("db-down: the repo sessions have no upload source rows",
                   db.execute("SELECT COUNT(*) FROM sources WHERE session IN (?, ?, ?) AND path != ''",
                              (repo_sid, noop_sid, project_sid)).fetchone()[0], 0)
            projects = db.execute(
                "SELECT id, name, repo_url, ref, instructions FROM projects ORDER BY created_at DESC, id ASC"
            ).fetchall()
            expect("db-down: projects kept the kept project row (the deleted one stays gone)",
                   projects, [(E("PROJECT_KEEP_ID"), "Smoke kept project", E("REPO_URL"), None,
                               "Kept for the down check.")])
            launch_recs = {r[0]: r[1] for r in db.execute(
                "SELECT session, record_json FROM launches WHERE session IN (?, ?, ?)",
                (repo_sid, noop_sid, project_sid)).fetchall()}
            try:
                proj_launch = json.loads(launch_recs.get(project_sid, "{}"))
            except Exception:
                proj_launch = {}
            expect("db-down: the project launch record still carries project_id",
                   proj_launch.get("project_id"), E("PROJECT_ID"))
            audit_all = db.execute("SELECT action, session, ok FROM console_audit ORDER BY seq").fetchall()
            expect_true("db-down: audit kept git_push ok (repo pushes + project default) and failed rows",
                        len([a for a in audit_all if a[0] == "git_push" and a[2] == 1]) >= 3
                        and len([a for a in audit_all if a[0] == "git_push" and a[2] == 0]) >= 2,
                        "audit=%r" % ([a for a in audit_all if a[0] == "git_push"],))
            expect_true("db-down: audit kept project_create/update/delete rows",
                        len([a for a in audit_all if a[0] == "project_create" and a[2] == 1]) >= 2
                        and any(a[0] == "project_update" and a[2] == 1 for a in audit_all)
                        and any(a[0] == "project_delete" and a[2] == 1 for a in audit_all)
                        and any(a[0] == "project_delete" and a[2] == 0 for a in audit_all),
                        "audit=%r" % ([a for a in audit_all if a[0].startswith("project_")],))
            sentinel = E("GIT_TOKEN_SENTINEL").encode()
            raw = read_bytes(path) or b""
            raw += read_bytes(path + "-wal") or b""
            expect_true("db-down: the git token sentinel is never stored in console.db",
                        sentinel and sentinel not in raw, "sentinel found in the DB")
        refused_rows = sum(db.execute("SELECT COUNT(*) FROM " + t + " WHERE session = ?", (refused,)).fetchone()[0]
                           for t in ("file_sessions", "sources", "artifacts", "human_files"))
        expect("db-down: the refused create left no file-fact or human_files rows", refused_rows, 0)
        bad_repo_rows = sum(db.execute("SELECT COUNT(*) FROM " + t + " WHERE session = ?", (bad_repo,)).fetchone()[0]
                            for t in ("file_sessions", "sources", "artifacts", "human_files"))
        expect("db-down: the refused repo/project creates left no rows", bad_repo_rows, 0)
    finally:
        db.close()

    if E("PROVIDER_SEEDED") == "1":
        db = db_open_ro()
        try:
            providers = db.execute("SELECT name, base_url, style FROM providers").fetchall()
            expect("db-down: the mock-LLM provider row persisted (name, base_url, style)",
                   providers, [("mock", E("API_BASE"), "openai")])
            secret_rows = db.execute("SELECT kind, label, fingerprint FROM secrets").fetchall()
            expect("db-down: one secret metadata row persisted (kind, label, fingerprint)", len(secret_rows), 1)
            if secret_rows:
                expect("db-down: the secret row is kind provider, label mock, fingerprint = sha256(value)",
                       (secret_rows[0][0], secret_rows[0][1], secret_rows[0][2]),
                       ("provider", "mock", hashlib.sha256(E("DUMMY_KEY").encode()).hexdigest()))
        finally:
            db.close()

    primal = read_bytes(path) or b""
    wal = read_bytes(path + "-wal")
    if wal:
        primal += wal
    key = E("DUMMY_KEY").encode()
    expect_true("db-down: console.db (and any -wal) never contains the provider key", key not in primal,
                "provider key bytes found in console.db")
    expect_true("db-down: the provider key is not persisted anywhere under the state root",
                not any(key in (read_bytes(os.path.join(dp, fn)) or b"")
                        for dp, _, fns in os.walk(state) for fn in fns),
                "provider key bytes found under the state root")

    out_aid = E("ART_OUTPUT_ID")
    pin_aid = E("PIN_ID")
    facts_dir = state + "/files/" + fid
    legacy_candidates = [
        state + "/launches.jsonl", state + "/console-audit.jsonl",
    ]
    if files_created:
        legacy_candidates += [
            facts_dir + "/sources.json", facts_dir + "/artifacts.json",
            state + "/sessions/" + fid + "/sources.json",
            state + "/sessions/" + fid + "/artifacts.json",
            state + "/sessions/" + fid + "/artifacts",
        ]
    legacy_present = [p for p in legacy_candidates if os.path.exists(p)]
    expect_true("db-down: no legacy JSON files or agent-writable facts exist; the legacy seeds stay .imported",
                not legacy_present
                and os.path.isfile(state + "/launches.jsonl.imported")
                and os.path.isfile(state + "/console-audit.jsonl.imported"),
                "present=%r imported=%r/%r" % (
                    legacy_present, os.path.isfile(state + "/launches.jsonl.imported"),
                    os.path.isfile(state + "/console-audit.jsonl.imported")))
    if repo_created:
        repo_sid = E("REPO_SID")
        noop_sid = E("REPO_NOOP_SID")
        project_sid = E("PROJECT_SID")
        bare = E("REPO_BARE_DIR")
        seed_readme = b"# Smoke repository\n"
        seed_app = b"seed app line\n"
        edit_line = b"edited by the smoke agent\n"
        added_line = b"added by the smoke agent\n"
        seed = state + "/workspaces/" + repo_sid
        expect("db-down: the repo seed, with .git, persists unchanged after down",
               (read_bytes(seed + "/README.md"), read_bytes(seed + "/app.txt"), os.path.isdir(seed + "/.git")),
               (seed_readme, seed_app, True))
        work = state + "/ephemeral/" + repo_sid + "/work"
        expect("db-down: the repo work copy keeps the edits and the push commit",
               (read_bytes(work + "/README.md"), read_bytes(work + "/new-file.txt"), os.path.isdir(work + "/.git")),
               (seed_readme + edit_line, added_line, True))
        expect_true("db-down: the no-changes repo seed still has .git and no agent file",
                    os.path.isdir(state + "/workspaces/" + noop_sid + "/.git")
                    and not os.path.exists(state + "/workspaces/" + noop_sid + "/new-file.txt"),
                    "no-changes seed incomplete")
        expect_true("db-down: the project seed has .git and README.md; project.md persists at human/<id>/project.md",
                    os.path.isdir(state + "/workspaces/" + project_sid + "/.git")
                    and os.path.isfile(state + "/workspaces/" + project_sid + "/README.md")
                    and read_bytes(state + "/human/" + project_sid + "/project.md") == E("PROJECT_INSTRUCTIONS").encode(),
                    "project seed/project.md missing")
        expect("db-down: the project report stays in the work copy",
               read_bytes(state + "/ephemeral/" + project_sid + "/work/outputs/project-report.md"),
               b"# Project report\n\n" + E("PROJECT_INSTRUCTIONS").encode())
        code, out, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/smoke-branch"])
        expect("db-down: the bare remote keeps smoke-branch at the pushed commit",
               out.strip() if code == 0 else "", E("REPO_PUSH_COMMIT"))
        expect("db-down: the bare remote smoke-branch README.md keeps the edit",
               git_show(bare, "smoke-branch:README.md"), seed_readme + edit_line)
        expect("db-down: the bare remote smoke-branch new-file.txt keeps the added file",
               git_show(bare, "smoke-branch:new-file.txt"), added_line)
        code, out, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/limes/" + project_sid])
        expect("db-down: the bare remote keeps the project's default branch",
               out.strip() if code == 0 else "", E("REPO_PROJECT_PUSH_COMMIT"))
        expect_true("db-down: the project branch report contains project.md's instructions",
                    E("PROJECT_INSTRUCTIONS").encode() in (git_show(bare, "limes/" + project_sid + ":outputs/project-report.md") or b""),
                    "project report missing from remote")
        code, out, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/main"])
        expect("db-down: remote main is still the seed commit", out.strip() if code == 0 else "", E("REPO_SEED_COMMIT"))
        code, _, _ = git_out(["-C", bare, "rev-parse", "--verify", "refs/heads/limes/" + noop_sid])
        expect("db-down: the no-changes session never created a remote branch",
               "absent" if code != 0 else "present", "absent")
        expect("db-down: the bare repo fixture survives under git-fixtures/",
               os.path.isdir(bare + "/objects"), True)
    if files_created:
        out_snapshot = facts_dir + "/artifacts/" + out_aid + "/outputs/report.md"
        pin_snapshot = facts_dir + "/artifacts/" + pin_aid + "/sources/docs/note.txt"
        manifest_snapshot = facts_dir + "/artifacts/" + out_aid + "/outputs/artifacts.json"
        human_path = state + "/human/" + fid + "/files/human-note.txt"
        human_fixture = read_bytes(E("FILES_HUMAN_NOTE")) or b""
        snap = read_bytes(out_snapshot) or b""
        expect("db-down: the human file persists under human/<id>/files/human-note.txt",
               read_bytes(human_path), human_fixture)
        expect_true("db-down: the declared+pinned snapshots remain, the declared one includes the human note, and the manifest is not snapshotted",
                    os.path.isfile(out_snapshot) and snap == read_bytes(state + "/ephemeral/" + fid + "/work/outputs/report.md")
                    and human_fixture and human_fixture in snap
                    and os.path.isfile(pin_snapshot) and not os.path.exists(manifest_snapshot),
                    "snapshots=%r/%r manifest=%r human_note=%r" % (
                        os.path.isfile(out_snapshot), os.path.isfile(pin_snapshot),
                        os.path.exists(manifest_snapshot), human_fixture in snap))
    if fails:
        sys.exit(1)


def toolhost():
    """The managed local toolhost container on limes-console-net (ADR 0035 §6)."""
    name = E("TOOLHOST_NAME", "limes-toolhost")
    c = inspect(name)
    if c is None:
        bad("managed toolhost container %s exists" % name)
        sys.exit(1)
    ok("managed toolhost container %s exists" % name)
    state = c.get("State") or {}
    expect("toolhost container is running", bool(state.get("Running")), True)
    expect("toolhost image is the configured toolhost image", cfg(c).get("Image"), E("TOOLHOST_IMAGE"))
    expect("toolhost command is serve --tools-dir /tools --listen 0.0.0.0:19876",
           cfg(c).get("Cmd") or [], ["serve", "--tools-dir", "/tools", "--listen", "0.0.0.0:19876"])
    check_labels("toolhost", c, {
        "app.kubernetes.io/name": "limes",
        "limes/console-role": "toolhost",
        "limes/console-managed-by": "limes-console",
    })
    check_mount("toolhost mount tools active read-only", c, "/tools",
                E("STATE_REAL") + "/tools/active", False)
    check_mount("toolhost mount durable state read-write", c, "/state",
                E("STATE_REAL") + "/tools/state", True)
    check_env("toolhost", env_of(c), {
        "LIMES_TOOLHOST_STATE": "/state/idempotency.json",
    })
    expect("toolhost runs as LIMES_LAUNCHER_USER (root bootstrap default)",
           cfg(c).get("User"), "1000:1000")
    state_dir = E("STATE_REAL") + "/tools/state"
    try:
        st = os.stat(state_dir)
        expect("toolhost state dir mode is 0700", oct(stat.S_IMODE(st.st_mode)), "0o700")
        expect("toolhost state dir is owned by LIMES_LAUNCHER_USER (root bootstrap chown)",
               "%d:%d" % (st.st_uid, st.st_gid), "1000:1000")
    except OSError as error:
        bad("toolhost state dir exists under <home>/tools/state", str(error))
    net = net_of(c, "limes-console-net")
    expect_true("toolhost joins limes-console-net", net is not None,
                "networks=%r" % (list(((c.get("NetworkSettings") or {}).get("Networks") or {}).keys()),))
    expect_true("toolhost publishes no host ports",
                not (host_cfg(c).get("PortBindings") or {}),
                "PortBindings=%r" % (host_cfg(c).get("PortBindings"),))
    if fails:
        sys.exit(1)


if sys.argv[1] == "console":
    console()
elif sys.argv[1] == "toolhost":
    toolhost()
elif sys.argv[1] == "session":
    session()
elif sys.argv[1] == "files-created":
    files_created()
elif sys.argv[1] == "files-finished":
    files_finished()
elif sys.argv[1] == "repo-session":
    repo_session()
elif sys.argv[1] == "repo-finished":
    repo_finished()
elif sys.argv[1] == "repo-projects":
    repo_projects()
elif sys.argv[1] == "db-base":
    db_base()
elif sys.argv[1] == "db-down":
    db_down()
else:
    sys.stderr.write("unknown assertion mode: %s\n" % sys.argv[1])
    sys.exit(2)
PY

# Collect the `ok   ` / `FAIL ` lines printed by the Python assertions into this shell's
# counters. A helper crash (no FAIL line) still counts as a failure.
run_checks() {
  run_rc=0
  "$@" >"$TMP/assert.out" 2>"$TMP/assert.err" || run_rc=$?
  run_had_fail=0
  while IFS= read -r line; do
    case $line in
      "ok   "*) checks=$((checks + 1)); printf '%s\n' "$line" ;;
      "FAIL "*) checks=$((checks + 1)); fails=$((fails + 1)); run_had_fail=1; printf '%s\n' "$line" ;;
      *) [ -n "$line" ] && printf '%s\n' "$line" ;;
    esac
  done < "$TMP/assert.out"
  if [ -s "$TMP/assert.err" ]; then cat "$TMP/assert.err" >&2; fi
  if [ "$run_rc" -ne 0 ] && [ "$run_had_fail" -eq 0 ]; then
    checks=$((checks + 1)); fails=$((fails + 1))
    printf 'FAIL assertion helper exited %s\n' "$run_rc"
  fi
}

wait_gone() { # container name
  wait_i=0
  while [ "$wait_i" -lt 100 ]; do
    if ! docker container inspect "$1" >/dev/null 2>&1; then return 0; fi
    wait_i=$((wait_i + 1))
    sleep 0.1
  done
  return 1
}

api() { # method path [json body] -> API_CODE and $TMP/api.json
  api_method=$1
  api_path=$2
  api_body=${3:-}
  api_rc=0
  if [ -n "$api_body" ]; then
    API_CODE=$(curl -sS --max-time 30 -o "$TMP/api.json" -w '%{http_code}' \
      -X "$api_method" -H "Authorization: Bearer $TOKEN" \
      -H 'Content-Type: application/json' --data-binary "$api_body" "$URL$api_path") || api_rc=$?
  else
    API_CODE=$(curl -sS --max-time 30 -o "$TMP/api.json" -w '%{http_code}' \
      -X "$api_method" -H "Authorization: Bearer $TOKEN" "$URL$api_path") || api_rc=$?
  fi
  if [ "$api_rc" -ne 0 ]; then API_CODE=000; fi
}

# Read one top-level (or dotted) field out of the last API JSON body.
api_field() {
  python3 - "$TMP/api.json" "$1" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
value = data
for part in sys.argv[2].split("."):
    if not isinstance(value, dict) or part not in value:
        print("")
        sys.exit(0)
    value = value[part]
if value is None:
    print("null")
elif isinstance(value, bool):
    print("true" if value else "false")
elif isinstance(value, (dict, list)):
    print(json.dumps(value))
else:
    print(value)
PY
}

# Is the value exactly hex-length lowercase hex digits? Prints "yes" or "no".
is_hex() { # value length
  if [ "${#1}" -ne "$2" ]; then echo no; return; fi
  case $1 in
    *[!0-9a-f]*) echo no ;;
    *) echo yes ;;
  esac
}

# Is the value a positive decimal integer? Prints "yes" or "no".
is_positive_int() { # value
  case $1 in
    ''|*[!0-9]*) echo no ;;
    *) if [ "$1" -gt 0 ]; then echo yes; else echo no; fi ;;
  esac
}

# Is a session status terminal (done/failed/cancelled/interrupted)? Prints "yes" or "no".
is_terminal_status() { # status
  case $1 in
    done|failed|cancelled|interrupted) echo yes ;;
    *) echo no ;;
  esac
}

# Is the value a loopback bridge URL (http://127.0.0.1|localhost|[::1]:<port>)? yes/no.
is_bridge_url() {
  python3 - "$1" <<'PY'
import re
import sys
m = re.fullmatch(r"http://(127\.0\.0\.1|localhost|\[::1\]):([0-9]{1,5})", sys.argv[1])
print("yes" if m and 1 <= int(m.group(2)) <= 65535 else "no")
PY
}

# Is the host process alive (not a zombie)? Linux /proc only; the container smoke is Linux.
pid_alive() {
  [ -r "/proc/$1/stat" ] || return 1
  st=$(sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $1}' || true)
  [ -n "$st" ] && [ "$st" != "Z" ]
}

# Does no path contain the bridge token? Prints "yes" when absent, "no" when found.
bridge_token_absent() { # token path...
  hb_tok=$1
  shift
  if grep -r -q -F -- "$hb_tok" "$@" 2>/dev/null; then echo no; else echo yes; fi
}

# Validate <home>/host-bridge.json against the bridge URL/token and console URL: keys are
# exactly pid/url/origins/started_at, the pid is a positive int, the URL matches, the origins
# list includes the console origin (plus the loopback alias), started_at is a recent unix
# second, and the file carries no token. Prints "yes"/"no".
bridge_state_ok() { # state-file bridge-url token console-url
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import json
import sys
import time
import urllib.parse

path, bridge_url, token, console_url = sys.argv[1:5]
errs = []
try:
    text = open(path, encoding="utf-8").read()
except Exception as exc:
    print("no")
    print("  cannot read state: %s" % exc, file=sys.stderr)
    sys.exit(0)
if token in text:
    errs.append("token appears in the state file")
try:
    data = json.loads(text)
except Exception as exc:
    print("no")
    print("  bad JSON: %s" % exc, file=sys.stderr)
    sys.exit(0)
if set(data.keys()) != {"pid", "url", "origins", "started_at"}:
    errs.append("keys are %r" % sorted(data.keys()))
pid = data.get("pid")
if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
    errs.append("pid is not a positive integer: %r" % (pid,))
if data.get("url") != bridge_url:
    errs.append("url %r != %r" % (data.get("url"), bridge_url))
origins = data.get("origins")
if not isinstance(origins, list) or not all(isinstance(o, str) for o in origins):
    errs.append("origins is not a list of strings: %r" % (origins,))
else:
    parsed = urllib.parse.urlsplit(console_url)
    port = parsed.port
    want = [console_url, "http://localhost:%s" % port]
    if parsed.hostname == "127.0.0.1":
        want.append("http://127.0.0.1:%s" % port)
    for o in want:
        if o not in origins:
            errs.append("origins missing %s" % o)
started = data.get("started_at")
if not isinstance(started, int) or isinstance(started, bool) or abs(int(time.time()) - started) > 120:
    errs.append("started_at is not a recent unix second: %r" % (started,))
print("yes" if not errs else "no")
for e in errs:
    print("  " + e, file=sys.stderr)
PY
}

# Assert the local `start` brought up the loopback host bridge, and capture its state in
# BRIDGE_URL / BRIDGE_TOKEN / BRIDGE_PID / BRIDGE_STATE for later phases. `GET /api/host`
# must expose host_bridge:{url,token}; the token is 64 lower-case hex and never persisted or
# printed; the bridge /health answers; <home>/host-bridge.json is 0600 {pid,url,origins,
# started_at} with a live pid and no token; /api/health never exposes the bridge.
assert_host_bridge() { # label start-out start-err
  hb_label=$1
  hb_out=$2
  hb_err=$3
  api GET /api/host
  check "$hb_label: GET /api/host answers 200" "200" "$API_CODE"
  if [ "$API_CODE" != "200" ]; then
    printf 'GET /api/host body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
    return 1
  fi
  check "$hb_label: GET /api/host reports files:true on the socket launcher" "true" "$(api_field files)"
  check "$hb_label: GET /api/host reports host_bridge as {url,token}" "token,url" \
    "$(python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
hb = data.get("host_bridge")
print(",".join(sorted(hb.keys())) if isinstance(hb, dict) else "")
PY
)"
  BRIDGE_URL=$(api_field host_bridge.url)
  BRIDGE_TOKEN=$(api_field host_bridge.token)
  check "$hb_label: host_bridge.url is a loopback http URL" "yes" "$(is_bridge_url "$BRIDGE_URL")"
  check "$hb_label: host_bridge.token is 64 lower-case hex" "yes" "$(is_hex "$BRIDGE_TOKEN" 64)"
  hb_health=$(curl -sS --max-time 10 -o "$TMP/bridge-health.json" -w '%{http_code}' "$BRIDGE_URL/health" 2>/dev/null || true)
  check "$hb_label: bridge GET /health answers 200 without a token" "200" "$hb_health"
  check "$hb_label: bridge /health body is the bridge health JSON" '{"ok":true,"service":"limes-host-bridge"}' \
    "$(tr -d '\r\n' < "$TMP/bridge-health.json" 2>/dev/null || true)"
  hb_noauth=$(curl -sS --max-time 10 -o "$TMP/bridge-noauth.json" -w '%{http_code}' "$URL/api/host" 2>/dev/null || true)
  check "$hb_label: GET /api/host without the console token answers 401" "401" "$hb_noauth"
  check "$hb_label: unauthenticated /api/host does not leak the bridge token" "yes" \
    "$(bridge_token_absent "$BRIDGE_TOKEN" "$TMP/bridge-noauth.json")"
  curl -sS --max-time 10 -o "$TMP/hb-health.json" "$URL/api/health" 2>/dev/null || true
  check "$hb_label: GET /api/health does not expose the bridge token" "yes" \
    "$(bridge_token_absent "$BRIDGE_TOKEN" "$TMP/hb-health.json")"
  if grep -q -F '"host_bridge"' "$TMP/hb-health.json" 2>/dev/null; then
    bad "$hb_label: GET /api/health mentions host_bridge"
  else
    ok "$hb_label: GET /api/health mentions no host_bridge"
  fi
  BRIDGE_STATE="$STATE/host-bridge.json"
  check "$hb_label: start wrote <home>/host-bridge.json" "yes" "$([ -f "$BRIDGE_STATE" ] && echo yes || echo no)"
  check "$hb_label: <home>/host-bridge.json mode is 0600" "600" "$(stat -c %a "$BRIDGE_STATE" 2>/dev/null || echo missing)"
  BRIDGE_PID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("pid",""))' "$BRIDGE_STATE" 2>/dev/null || true)
  check "$hb_label: host-bridge.json records a live bridge pid" "yes" "$(pid_alive "$BRIDGE_PID" && echo yes || echo no)"
  check "$hb_label: host-bridge.json state matches the bridge and console" "yes" \
    "$(bridge_state_ok "$BRIDGE_STATE" "$BRIDGE_URL" "$BRIDGE_TOKEN" "$URL")"
  check "$hb_label: bridge token is not in the bridge process command line" "yes" \
    "$(bridge_token_absent "$BRIDGE_TOKEN" "/proc/$BRIDGE_PID/cmdline")"
  hb_args=$(docker inspect --format '{{json .Args}}' "$CONSOLE_NAME" 2>/dev/null || true)
  if printf '%s' "$hb_args" | grep -q -F -- "$BRIDGE_TOKEN" 2>/dev/null; then
    bad "$hb_label: console container argv contains the bridge token"
  else
    ok "$hb_label: console container argv does not contain the bridge token"
  fi
  check "$hb_label: host-bridge.json contains no token" "yes" "$(bridge_token_absent "$BRIDGE_TOKEN" "$BRIDGE_STATE")"
  check "$hb_label: bridge token is not persisted under state/config" "yes" \
    "$(bridge_token_absent "$BRIDGE_TOKEN" "$STATE" "$CONFIG")"
  check "$hb_label: start output does not print the bridge token" "yes" \
    "$(bridge_token_absent "$BRIDGE_TOKEN" "$hb_out" "$hb_err")"
}

# Is the value a <prefix>_<hex> id of the given hex length? Prints "yes" or "no".
is_hex_id() { # value prefix hex-length
  case $1 in
    "$2"_*) ;;
    *) echo no; return ;;
  esac
  is_id_rest=${1#"$2"_}
  if [ "${#is_id_rest}" -ne "$3" ]; then echo no; return; fi
  case $is_id_rest in
    *[!0-9a-f]*) echo no ;;
    *) echo yes ;;
  esac
}

# PUT raw bytes to an API path (upload content): body file -> API_CODE, $TMP/api.json.
api_put_bytes() { # path file
  put_path=$1
  put_file=$2
  put_rc=0
  API_CODE=$(curl -sS --max-time 30 -o "$TMP/api.json" -w '%{http_code}' \
    -X PUT -H "Authorization: Bearer $TOKEN" \
    -H 'Content-Type: application/octet-stream' \
    --data-binary "@$put_file" "$URL$put_path") || put_rc=$?
  if [ "$put_rc" -ne 0 ]; then API_CODE=000; fi
}

# GET/POST raw responses into a file, optionally saving response headers (-D <file>):
# method path outfile [curl args...] -> API_CODE.
api_raw() { # method path outfile [curl args...]
  raw_method=$1
  raw_path=$2
  raw_out=$3
  shift 3
  raw_rc=0
  API_CODE=$(curl -sS --max-time 30 -o "$raw_out" -w '%{http_code}' \
    -X "$raw_method" -H "Authorization: Bearer $TOKEN" "$@" "$URL$raw_path") || raw_rc=$?
  if [ "$raw_rc" -ne 0 ]; then API_CODE=000; fi
}

# HEAD a path with curl's --head: it sends HEAD and stops after the response headers.
# Do NOT use `-X HEAD`: that makes curl treat the reply like a GET and wait for the
# Content-Length body, which hangs against any correct keep-alive server (the old smoke's
# `api_raw HEAD` did exactly that). path outfile headerfile -> API_CODE; outfile is empty.
api_head() { # path outfile headerfile
  head_path=$1
  head_out=$2
  head_hdr=$3
  head_rc=0
  API_CODE=$(curl -sS --max-time 30 --head -D "$head_hdr" -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" "$URL$head_path") || head_rc=$?
  : > "$head_out"
  if [ "$head_rc" -ne 0 ]; then API_CODE=000; fi
}

# Print the source id for a workspace-relative source path from $TMP/api.json (GET /sources).
source_id_for() { # path
  python3 - "$TMP/api.json" "$1" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
for source in data.get("sources") or []:
    if isinstance(source, dict) and source.get("path") == sys.argv[2]:
        print(source.get("id", ""))
        break
PY
}

# Print the artifact id for (from, path) from the saved artifacts list file.
artifact_id_for() { # artifacts-file from path
  python3 - "$1" "$2" "$3" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
for artifact in data.get("artifacts") or []:
    if (isinstance(artifact, dict) and artifact.get("from") == sys.argv[2]
            and artifact.get("path") == sys.argv[3]):
        print(artifact.get("id", ""))
        break
PY
}

# Parse `URL: http://...` and `Token: <64 hex>` from a `start` transcript.
parse_start_output() { # file
  START_URL=$(sed -n 's/^[[:space:]]*URL:[[:space:]]*\(http[^[:space:]]*\).*/\1/p' "$1" | tail -n 1)
  START_TOKEN=$(sed -n 's/^[[:space:]]*Token:[[:space:]]*\([0-9a-fA-F]\{64\}\).*/\1/p' "$1" | tail -n 1)
  START_URL=${START_URL%/}
  if [ -z "$START_URL" ] || [ -z "$START_TOKEN" ]; then
    return 1
  fi
  return 0
}

# Print redacted tail logs for the two session containers when the mock-LLM phase fails
# before the command is running, so CI says why instead of only "never became ready".
print_session_diagnostics() {
  for name in "$AGENT_NAME" "$GATEWAY_NAME"; do
    [ -n "$name" ] || continue
    printf -- '--- %s logs (tail) ---\n' "$name" >&2
    docker logs --tail 25 "$name" 2>&1 | redact >&2 || true
  done
  if [ -f "$STATE/sessions/$SID_STOP/exec.jsonl" ]; then
    printf -- '--- exec.jsonl ---\n' >&2
    redact < "$STATE/sessions/$SID_STOP/exec.jsonl" >&2 || true
  fi
}

soft_stop_skip() {
  printf 'skip soft stop: %s\n' "$1"
  SOFT_STOP_SKIPPED=1
  if [ "$REQUIRE" = "1" ]; then
    bad "mock-LLM soft-stop phase could not run: $1"
  fi
}

# The files phase needs the same scripted mock and restarted console as soft stop; when
# that setup is unavailable it is a skip (REQUIRE=1 fails instead of silently passing).
files_skip() {
  printf 'skip files phase: %s\n' "$1"
  FILES_SKIPPED=1
  if [ "$REQUIRE" = "1" ]; then
    bad "files phase could not run: $1"
  fi
}

# The repo phase needs host `git` (to seed and verify the bare fixture) and the same mock
# console as the files phase; without git it is skipped (and fails when REQUIRE=1).
repo_skip() {
  printf 'skip repo phase: %s\n' "$1"
  REPO_SKIPPED=1
  if [ "$REQUIRE" = "1" ]; then
    bad "repo/project phase could not run: $1"
  fi
}

# Print redacted logs and the on-host state when the files session fails to finish or
# produce its output, so CI says why.
print_files_diagnostics() {
  for name in "$FILES_AGENT" "$FILES_GATEWAY"; do
    [ -n "$name" ] || continue
    printf -- '--- %s logs (tail) ---\n' "$name" >&2
    docker logs --tail 40 "$name" 2>&1 | redact >&2 || true
  done
  if [ -f "$STATE/sessions/$SID_FILES/exec.jsonl" ]; then
    printf -- '--- files session exec.jsonl ---\n' >&2
    redact < "$STATE/sessions/$SID_FILES/exec.jsonl" >&2 || true
  fi
  if [ -d "$STATE/ephemeral/$SID_FILES/work" ]; then
    printf -- '--- ephemeral work tree ---\n' >&2
    find "$STATE/ephemeral/$SID_FILES/work" -maxdepth 3 2>/dev/null >&2 || true
  fi
  if [ -d "$STATE/files/$SID_FILES" ]; then
    printf -- '--- artifact snapshots (files/<id>/) ---\n' >&2
    find "$STATE/files/$SID_FILES" -maxdepth 4 2>/dev/null >&2 || true
  fi
  if [ -d "$STATE/human/$SID_FILES/files" ]; then
    printf -- '--- human files (human/<id>/files/) ---\n' >&2
    find "$STATE/human/$SID_FILES/files" -maxdepth 3 2>/dev/null >&2 || true
    if [ -f "$STATE/human/$SID_FILES/files/human-note.txt" ]; then
      printf -- '--- human-note.txt ---\n' >&2
      cat "$STATE/human/$SID_FILES/files/human-note.txt" >&2 || true
    fi
  fi
  if [ -f "$STATE/console.db" ]; then
    printf -- '--- console.db file-fact rows (read-only) ---\n' >&2
    python3 - "$STATE/console.db" "$SID_FILES" <<'PYDB'
import sqlite3
import sys
try:
    try:
        conn = sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True, timeout=5.0)
        conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
    except sqlite3.Error:
        conn = sqlite3.connect(sys.argv[1], timeout=5.0)
    conn.execute("PRAGMA busy_timeout = 5000")
    for table in ("file_sessions", "sources", "artifacts", "human_files", "launches", "console_audit"):
        rows = conn.execute("SELECT * FROM " + table + " WHERE session = ?", (sys.argv[2],)).fetchall()
        print("%s: %r" % (table, rows[-5:]))
    conn.close()
except Exception as exc:
    print("could not read console.db: %s" % exc)
PYDB
  fi
}

# ---------------------------------------------------------------- files phase ------------
# ADR 0031 on the socket launcher: upload -> seed/sources -> shell session with a mock
# scripted run -> declared + pinned artifacts, previews, traversal. Runs after soft stop on the
# restarted mock-LLM console.
files_phase() {
  FILES_RAN=1
  FILES_TASK="write outputs/report.md and finish"
  FILES_TEXT=$TMP/files-notes.txt
  FILES_NESTED=$TMP/files-docs-note.txt
  printf 'smoke source: a small text file\n' > "$FILES_TEXT"
  printf 'smoke source: nested docs/note.txt\n' > "$FILES_NESTED"
  FILES_TEXT_SIZE=$(wc -c < "$FILES_TEXT" | tr -d ' ')
  FILES_NESTED_SIZE=$(wc -c < "$FILES_NESTED" | tr -d ' ')
  FILES_HUMAN_NOTE=$TMP/files-human-note.txt
  FILES_HUMAN_LATE=$TMP/files-human-note-late.txt
  printf 'human note from the person\n' > "$FILES_HUMAN_NOTE"
  printf 'late human note\n' > "$FILES_HUMAN_LATE"
  FILES_HUMAN_NOTE_SIZE=$(wc -c < "$FILES_HUMAN_NOTE" | tr -d ' ')
  FILES_HUMAN_LATE_SIZE=$(wc -c < "$FILES_HUMAN_LATE" | tr -d ' ')

  echo "== files: uploads, human file, sources, shell session, workspace, diff, artifacts =="

  # --- /api/host: local `start` starts the host bridge, so host_bridge is {url,token} (not
  # null): loopback URL, 64-hex token, reachable /health, 0600 state with a live pid and no
  # token. The explicit no-bridge case (serve without bridge env -> null) is checked after
  # `down`; K8s/remote stay null (deploy tests). ---
  if ! assert_host_bridge "files phase" "$TMP/start2.out" "$TMP/start2.err"; then
    bad "files phase: GET /api/host did not expose files:true and the host bridge"
    return 0
  fi
  check "GET /api/host reports files:true on the socket launcher" "true" "$(api_field files)"
  [ "$(api_field files)" = "true" ] || return 0

  # --- two-step uploads: a small text file and a nested path ---
  api POST /api/uploads "$(printf '{"name":"notes.txt","size":%s}' "$FILES_TEXT_SIZE")"
  if [ "$API_CODE" != "201" ]; then
    bad "POST /api/uploads (notes.txt) answers 201 (got $API_CODE)"
    printf 'POST /api/uploads body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
    return 0
  fi
  ok "POST /api/uploads (notes.txt) answers 201"
  UPLOAD_TEXT_ID=$(api_field upload_id)
  check "POST /api/uploads (notes.txt) returns an up_<24 hex> id" "yes" "$(is_hex_id "$UPLOAD_TEXT_ID" up 24)"
  check "POST /api/uploads (notes.txt) echoes the relative name" "notes.txt" "$(api_field name)"
  check "POST /api/uploads (notes.txt) echoes the size" "$FILES_TEXT_SIZE" "$(api_field size)"
  [ "$(is_hex_id "$UPLOAD_TEXT_ID" up 24)" = "yes" ] || return 0
  api_put_bytes "/api/uploads/$UPLOAD_TEXT_ID/content" "$FILES_TEXT"
  if [ "$API_CODE" != "200" ]; then
    bad "PUT /api/uploads/<id>/content (notes.txt) answers 200 (got $API_CODE)"
    printf 'PUT content body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
    return 0
  fi
  ok "PUT /api/uploads/<id>/content (notes.txt) answers 200"
  check "PUT /api/uploads/<id>/content marks the upload complete" "complete" "$(api_field state)"
  check "PUT /api/uploads/<id>/content records the exact byte count" "$FILES_TEXT_SIZE" "$(api_field bytes)"
  check "PUT /api/uploads/<id>/content records a 64-hex sha256" "yes" "$(is_hex "$(api_field sha256)" 64)"

  api POST /api/uploads "$(printf '{"name":"docs/note.txt","size":%s}' "$FILES_NESTED_SIZE")"
  if [ "$API_CODE" != "201" ]; then
    bad "POST /api/uploads (docs/note.txt) answers 201 (got $API_CODE)"
    printf 'POST /api/uploads body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
    return 0
  fi
  ok "POST /api/uploads (docs/note.txt) answers 201"
  UPLOAD_NESTED_ID=$(api_field upload_id)
  check "POST /api/uploads (docs/note.txt) returns an up_<24 hex> id" "yes" "$(is_hex_id "$UPLOAD_NESTED_ID" up 24)"
  check "POST /api/uploads (docs/note.txt) echoes the nested relative name" "docs/note.txt" "$(api_field name)"
  [ "$(is_hex_id "$UPLOAD_NESTED_ID" up 24)" = "yes" ] || return 0
  api_put_bytes "/api/uploads/$UPLOAD_NESTED_ID/content" "$FILES_NESTED"
  if [ "$API_CODE" != "200" ]; then
    bad "PUT /api/uploads/<id>/content (docs/note.txt) answers 200 (got $API_CODE)"
    printf 'PUT content body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
    return 0
  fi
  ok "PUT /api/uploads/<id>/content (docs/note.txt) answers 200"
  check "PUT /api/uploads/<id>/content (docs/note.txt) marks the upload complete" "complete" "$(api_field state)"
  check "PUT /api/uploads/<id>/content (docs/note.txt) records the exact byte count" "$FILES_NESTED_SIZE" "$(api_field bytes)"

  # --- tool-first + sources: refused before any container or seed, staging kept ---
  REFUSED_BODY=$(printf '{"task":"read the attached file","session":"%s","sources":[{"kind":"upload","upload_id":"%s"}]}' \
    "$SID_REFUSED" "$UPLOAD_TEXT_ID")
  api POST /api/sessions "$REFUSED_BODY"
  cp "$TMP/api.json" "$TMP/files-refused.json" 2>/dev/null || true
  check "POST /api/sessions with sources but allow_shell unset answers 400" "400" "$API_CODE"
  # Track the refused session's would-be container names as well: `files-created` asserts
  # they do not exist, and if a regression ever creates them the trap still removes them.
  TRACKED_CONTAINERS="$TRACKED_CONTAINERS limes-$SID_REFUSED limes-$SID_REFUSED-gateway"

  # --- create the real files session (allow_shell + both uploads) ---
  FILES_CREATE_BODY=$(python3 - "$SID_FILES" "$FILES_TASK" "$UPLOAD_TEXT_ID" "$UPLOAD_NESTED_ID" <<'PY'
import json
import sys
sid, task, text_upload, nested_upload = sys.argv[1:5]
print(json.dumps({
    "task": task,
    "session": sid,
    "allow_shell": True,
    "sources": [
        {"kind": "upload", "upload_id": text_upload},
        {"kind": "upload", "upload_id": nested_upload},
    ],
}))
PY
)
  api POST /api/sessions "$FILES_CREATE_BODY"
  if [ "$API_CODE" != "201" ]; then
    bad "POST /api/sessions with sources + allow_shell answers 201 (got $API_CODE)"
    printf 'POST /api/sessions body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
    return 0
  fi
  FILES_CREATED=1
  ok "POST /api/sessions with sources + allow_shell answers 201"
  check "POST returns the requested files session id" "$SID_FILES" "$(api_field session)"
  check "POST names the deterministic agent + gateway pair for the files session" \
    "limes-$SID_FILES limes-$SID_FILES-gateway" "$(python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
print(" ".join(str(x) for x in (data.get("containers") or [])))
PY
)"
  TRACKED_CONTAINERS="$TRACKED_CONTAINERS $FILES_AGENT $FILES_GATEWAY"

  # The files session is a normal socket session at the container level: reuse the session
  # assertions for labels, network, env and the /work seed + /state rw mounts.
  SESSION_ID="$SID_FILES" AGENT_NAME="$FILES_AGENT" GATEWAY_NAME="$FILES_GATEWAY"
  export SESSION_ID AGENT_NAME GATEWAY_NAME
  run_checks python3 "$TMP/assert.py" session

  # --- sources list + source downloads ---
  SOURCE_TEXT_ID=""
  SOURCE_NESTED_ID=""
  api GET "/api/sessions/$SID_FILES/sources"
  if [ "$API_CODE" != "200" ]; then
    bad "GET /api/sessions/<id>/sources answers 200 (got $API_CODE)"
  else
    cp "$TMP/api.json" "$TMP/files-sources.json" 2>/dev/null || true
    ok "GET /api/sessions/<id>/sources answers 200"
    check "GET /api/sessions/<id>/sources names the files session" "$SID_FILES" "$(api_field session)"
    SOURCE_TEXT_ID=$(source_id_for "sources/notes.txt")
    SOURCE_NESTED_ID=$(source_id_for "sources/docs/note.txt")
    check "GET /api/sessions/<id>/sources lists sources/notes.txt with a src_<24 hex> id" "yes" \
      "$(is_hex_id "$SOURCE_TEXT_ID" src 24)"
    check "GET /api/sessions/<id>/sources lists sources/docs/note.txt with a src_<24 hex> id" "yes" \
      "$(is_hex_id "$SOURCE_NESTED_ID" src 24)"
  fi
  if [ "$(is_hex_id "$SOURCE_TEXT_ID" src 24)" = "yes" ]; then
    api_raw GET "/api/sessions/$SID_FILES/sources/$SOURCE_TEXT_ID/content" \
      "$TMP/files-source-text.bin" -D "$TMP/files-source-text.hdr"
    check "GET .../sources/<sid>/content (notes.txt) answers 200" "200" "$API_CODE"
    if cmp -s "$TMP/files-source-text.bin" "$FILES_TEXT"; then
      ok "downloaded source notes.txt matches the uploaded bytes"
    else
      bad "downloaded source notes.txt matches the uploaded bytes"
    fi
  else
    bad "the notes.txt source download was skipped (no source id)"
  fi
  if [ "$(is_hex_id "$SOURCE_NESTED_ID" src 24)" = "yes" ]; then
    api_raw GET "/api/sessions/$SID_FILES/sources/$SOURCE_NESTED_ID/content" \
      "$TMP/files-source-nested.bin" -D "$TMP/files-source-nested.hdr"
    check "GET .../sources/<sid>/content (docs/note.txt) answers 200" "200" "$API_CODE"
    if cmp -s "$TMP/files-source-nested.bin" "$FILES_NESTED"; then
      ok "downloaded nested source docs/note.txt matches the uploaded bytes"
    else
      bad "downloaded nested source docs/note.txt matches the uploaded bytes"
    fi
  else
    bad "the docs/note.txt source download was skipped (no source id)"
  fi

  export FILES_SID="$SID_FILES" REFUSED_SID="$SID_REFUSED" FILES_TEXT FILES_NESTED \
    FILES_TASK UPLOAD_TEXT_ID UPLOAD_NESTED_ID \
    FILES_SOURCES_JSON="$TMP/files-sources.json" \
    FILES_SOURCE_TEXT_BIN="$TMP/files-source-text.bin" \
    FILES_SOURCE_TEXT_HDR="$TMP/files-source-text.hdr" \
    FILES_SOURCE_NESTED_BIN="$TMP/files-source-nested.bin" \
    FILES_SOURCE_NESTED_HDR="$TMP/files-source-nested.hdr" \
    FILES_REFUSED_JSON="$TMP/files-refused.json"
  run_checks python3 "$TMP/assert.py" files-created

  # --- human file: attach to the running session on the human channel (P1a) ---
  # The file must stay agent-readable: human/<id> + files/ are traversable (0755) and
  # human-note.txt is 0644 (like inbox.jsonl), because under the root bootstrap the agent
  # container runs as a different uid than the console.
  echo "-- attaching a human file to the running session --"
  api POST /api/uploads "$(printf '{"name":"human-note.txt","size":%s}' "$FILES_HUMAN_NOTE_SIZE")"
  if [ "$API_CODE" != "201" ]; then
    bad "POST /api/uploads (human-note.txt) answers 201 (got $API_CODE)"
    printf 'POST /api/uploads body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
    return 0
  fi
  HUMAN_UPLOAD_ID=$(api_field upload_id)
  check "POST /api/uploads (human-note.txt) returns an up_<24 hex> id" "yes" \
    "$(is_hex_id "$HUMAN_UPLOAD_ID" up 24)"
  if [ "$(is_hex_id "$HUMAN_UPLOAD_ID" up 24)" = "yes" ]; then
    api_put_bytes "/api/uploads/$HUMAN_UPLOAD_ID/content" "$FILES_HUMAN_NOTE"
    check "PUT /api/uploads/<id>/content (human-note.txt) answers 200" "200" "$API_CODE"
  else
    bad "the human-note.txt upload was skipped (no upload id)"
  fi
  api POST "/api/sessions/$SID_FILES/human-files" "$(printf '{"upload_id":"%s"}' "$HUMAN_UPLOAD_ID")"
  cp "$TMP/api.json" "$TMP/files-human-file.json" 2>/dev/null || true
  if [ "$API_CODE" != "201" ]; then
    bad "POST .../human-files answers 201 (got $API_CODE)"
    printf 'POST human-files body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
  else
    ok "POST /api/sessions/<files id>/human-files answers 201"
    HUMAN_FILE_ID=$(api_field file.id)
    check "the human file id is an hf_<24 hex> id" "yes" "$(is_hex_id "$HUMAN_FILE_ID" hf 24)"
    check "the human file name is human-note.txt" "human-note.txt" "$(api_field file.name)"
    check "the human file path is the agent-visible /human/files/human-note.txt" \
      "/human/files/human-note.txt" "$(api_field file.path)"
    check "the human file byte count matches the upload" "$FILES_HUMAN_NOTE_SIZE" "$(api_field file.bytes)"
    check "the human file records a 64-hex sha256" "yes" "$(is_hex "$(api_field file.sha256)" 64)"
    check "the human file created_at is a positive unix timestamp" "yes" \
      "$(is_positive_int "$(api_field file.created_at)")"
    if [ -f "$STATE/human/$SID_FILES/files/human-note.txt" ] &&
       cmp -s "$STATE/human/$SID_FILES/files/human-note.txt" "$FILES_HUMAN_NOTE"; then
      ok "the host human file <state>/human/<id>/files/human-note.txt matches the person's bytes"
    else
      bad "the host human file <state>/human/<id>/files/human-note.txt matches the person's bytes"
    fi
    check "attaching the human file consumed its staging upload" "no" \
      "$([ -d "$STATE/uploads/$HUMAN_UPLOAD_ID" ] && echo yes || echo no)"
    check "the human file is not in the workspace seed" "no" \
      "$([ -e "$STATE/workspaces/$SID_FILES/sources/human-note.txt" ] && echo yes || echo no)"
  fi

  api GET "/api/sessions/$SID_FILES/human-files"
  if [ "$API_CODE" != "200" ]; then
    bad "GET /api/sessions/<id>/human-files answers 200 (got $API_CODE)"
  else
    cp "$TMP/api.json" "$TMP/files-human-files.json" 2>/dev/null || true
    ok "GET /api/sessions/<id>/human-files answers 200"
    check "GET human-files names the files session" "$SID_FILES" "$(api_field session)"
    check "GET human-files lists one file" "1" "$(python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
print(len(data.get("files") or []))
PY
)"
    HUMAN_LIST_ID=$(python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
files = data.get("files") or []
if isinstance(files, list) and files and isinstance(files[0], dict):
    print(files[0].get("id", ""))
PY
)
    check "GET human-files returns the attached human file id" "$HUMAN_FILE_ID" "$HUMAN_LIST_ID"
  fi

  # A human file is not a source: GET /sources still lists only the two attached sources.
  api GET "/api/sessions/$SID_FILES/sources"
  check "GET /sources after the human attach still answers 200" "200" "$API_CODE"
  check "GET /sources after the human attach still lists two sources" "2" \
    "$(python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
print(len(data.get("sources") or []))
PY
)"

  # Duplicate human-file name while the session is running -> 409; staging kept; no overwrite.
  api POST /api/uploads "$(printf '{"name":"human-note.txt","size":%s}' "$FILES_HUMAN_NOTE_SIZE")"
  DUP_HUMAN_UPLOAD_ID=$(api_field upload_id)
  if [ "$API_CODE" = "201" ] && [ "$(is_hex_id "$DUP_HUMAN_UPLOAD_ID" up 24)" = "yes" ]; then
    api_put_bytes "/api/uploads/$DUP_HUMAN_UPLOAD_ID/content" "$FILES_HUMAN_NOTE"
    api POST "/api/sessions/$SID_FILES/human-files" "$(printf '{"upload_id":"%s"}' "$DUP_HUMAN_UPLOAD_ID")"
    check "POST .../human-files with a duplicate name answers 409" "409" "$API_CODE"
    if [ -d "$STATE/uploads/$DUP_HUMAN_UPLOAD_ID" ]; then
      ok "a rejected duplicate human-file attach keeps its staging upload"
    else
      bad "a rejected duplicate human-file attach keeps its staging upload"
    fi
    if [ -f "$STATE/human/$SID_FILES/files/human-note.txt" ] &&
       cmp -s "$STATE/human/$SID_FILES/files/human-note.txt" "$FILES_HUMAN_NOTE"; then
      ok "the duplicate human-file attach left the existing file untouched"
    else
      bad "the duplicate human-file attach left the existing file untouched"
    fi
    api DELETE "/api/uploads/$DUP_HUMAN_UPLOAD_ID"
    check "DELETE /api/uploads/<id> for the rejected duplicate answers 204" "204" "$API_CODE"
  else
    bad "the duplicate human-file upload could not be staged (got $API_CODE)"
  fi

  # --- wait for the mock-LLM shell run to finish, then for outputs + diff on disk ---
  fp_running=1
  fp_i=0
  while [ "$fp_i" -lt 240 ]; do
    api GET "/api/sessions/$SID_FILES"
    if [ "$API_CODE" = "200" ] && [ "$(api_field running)" = "false" ]; then
      fp_running=0
      break
    fi
    fp_i=$((fp_i + 1))
    sleep 0.25
  done
  if [ "$fp_running" = "1" ]; then
    print_files_diagnostics
    bad "the files session finished (GET /api/sessions/<id> still running after 60s)"
    api DELETE "/api/sessions/$SID_FILES" || true
    wait_gone "$FILES_AGENT" >/dev/null 2>&1 || true
    wait_gone "$FILES_GATEWAY" >/dev/null 2>&1 || true
    return 0
  fi
  ok "the files session finished (GET /api/sessions/<id> running=false)"

  # The host writes workspace.diff around shutdown, so wait for both marker files rather
  # than assuming they are there the moment the session stops running.
  fp_i=0
  while [ "$fp_i" -lt 100 ]; do
    if [ -s "$STATE/ephemeral/$SID_FILES/work/outputs/report.md" ] &&
       [ -s "$STATE/ephemeral/$SID_FILES/workspace.diff" ]; then
      break
    fi
    fp_i=$((fp_i + 1))
    sleep 0.25
  done
  if [ ! -s "$STATE/ephemeral/$SID_FILES/work/outputs/report.md" ] ||
     [ ! -s "$STATE/ephemeral/$SID_FILES/workspace.diff" ]; then
    print_files_diagnostics
    bad "the mock-LLM files session wrote outputs/report.md and workspace.diff within 25s"
  fi

  # Attach to a finished session -> 409; staging kept; no row/file written.
  echo "-- human-file attach to the finished session is refused --"
  api POST /api/uploads "$(printf '{"name":"human-note-late.txt","size":%s}' "$FILES_HUMAN_LATE_SIZE")"
  LATE_HUMAN_UPLOAD_ID=$(api_field upload_id)
  if [ "$API_CODE" = "201" ] && [ "$(is_hex_id "$LATE_HUMAN_UPLOAD_ID" up 24)" = "yes" ]; then
    api_put_bytes "/api/uploads/$LATE_HUMAN_UPLOAD_ID/content" "$FILES_HUMAN_LATE"
    api POST "/api/sessions/$SID_FILES/human-files" "$(printf '{"upload_id":"%s"}' "$LATE_HUMAN_UPLOAD_ID")"
    check "POST .../human-files after the session finished answers 409" "409" "$API_CODE"
    if [ -d "$STATE/uploads/$LATE_HUMAN_UPLOAD_ID" ]; then
      ok "the not-running human-file attach keeps its staging upload"
    else
      bad "the not-running human-file attach keeps its staging upload"
    fi
    check "the not-running human-file attach wrote no human file" "no" \
      "$([ -e "$STATE/human/$SID_FILES/files/human-note-late.txt" ] && echo yes || echo no)"
    api DELETE "/api/uploads/$LATE_HUMAN_UPLOAD_ID"
    check "DELETE /api/uploads/<id> for the late human upload answers 204" "204" "$API_CODE"
  else
    bad "the late human-file upload could not be staged (got $API_CODE)"
  fi

  # --- workspace tree, diff, lazy artifact snapshot, pin, previews, traversal ---
  api GET "/api/sessions/$SID_FILES/workspace"
  cp "$TMP/api.json" "$TMP/files-tree.json" 2>/dev/null || true
  check "GET /api/sessions/<id>/workspace answers 200 after the run" "200" "$API_CODE"

  api_raw GET "/api/sessions/$SID_FILES/diff" "$TMP/files-diff.bin" -D "$TMP/files-diff.hdr"
  check "GET /api/sessions/<id>/diff answers 200" "200" "$API_CODE"

  ART_OUTPUT_ID=""
  api GET "/api/sessions/$SID_FILES/artifacts"
  cp "$TMP/api.json" "$TMP/files-artifacts.json" 2>/dev/null || true
  check "GET /api/sessions/<id>/artifacts answers 200 and snapshots outputs + declared" "200" "$API_CODE"
  ART_OUTPUT_ID=$(artifact_id_for "$TMP/files-artifacts.json" declared "outputs/report.md")
  check "GET .../artifacts lists outputs/report.md with from:declared and an art_<24 hex> id" "yes" \
    "$(is_hex_id "$ART_OUTPUT_ID" art 24)"
  if [ "$(is_hex_id "$ART_OUTPUT_ID" art 24)" = "yes" ]; then
    api_raw GET "/api/sessions/$SID_FILES/artifacts/$ART_OUTPUT_ID" \
      "$TMP/files-artifact-output.bin" -D "$TMP/files-artifact-output.hdr"
    check "GET .../artifacts/<output-id> (download) answers 200" "200" "$API_CODE"
    api_raw GET "/api/sessions/$SID_FILES/artifacts/$ART_OUTPUT_ID/preview" \
      "$TMP/files-preview-output.bin" -D "$TMP/files-preview-output.hdr"
    check "GET .../artifacts/<output-id>/preview answers 200" "200" "$API_CODE"
  else
    bad "the declared artifact download/preview was skipped (no artifact id)"
  fi

  api_raw GET "/api/sessions/$SID_FILES/workspace/file?path=outputs/report.md" \
    "$TMP/files-ws-preview.bin" -D "$TMP/files-ws-preview.hdr"
  check "GET .../workspace/file?path=outputs/report.md (preview) answers 200" "200" "$API_CODE"

  # Pin a workspace file that is not under outputs/: the nested source. A second pin of the
  # same path+hash is idempotent (200, created=false, same id).
  PIN_BODY='{"path":"sources/docs/note.txt"}'
  PIN_ID=""
  api POST "/api/sessions/$SID_FILES/artifacts" "$PIN_BODY"
  cp "$TMP/api.json" "$TMP/files-pin.json" 2>/dev/null || true
  check "POST .../artifacts pins sources/docs/note.txt answers 201" "201" "$API_CODE"
  PIN_ID=$(api_field artifact.id)
  check "the pin returns an art_<24 hex> artifact id" "yes" "$(is_hex_id "$PIN_ID" art 24)"
  check "the pin response reports created=true" "true" "$(api_field created)"
  check "the pinned artifact records from:pinned" "pinned" "$(api_field artifact.from)"
  check "the pinned artifact keeps the workspace-relative path" "sources/docs/note.txt" "$(api_field artifact.path)"

  api POST "/api/sessions/$SID_FILES/artifacts" "$PIN_BODY"
  cp "$TMP/api.json" "$TMP/files-pin2.json" 2>/dev/null || true
  check "POST .../artifacts again answers 200 for the existing snapshot" "200" "$API_CODE"
  check "the repeated pin reports created=false" "false" "$(api_field created)"
  check "the repeated pin returns the same artifact id" "$PIN_ID" "$(api_field artifact.id)"
  api GET "/api/sessions/$SID_FILES/artifacts"
  cp "$TMP/api.json" "$TMP/files-artifacts2.json" 2>/dev/null || true
  check "GET .../artifacts after the pin answers 200" "200" "$API_CODE"

  if [ "$(is_hex_id "$PIN_ID" art 24)" = "yes" ]; then
    api_raw GET "/api/sessions/$SID_FILES/artifacts/$PIN_ID" \
      "$TMP/files-artifact-pin.bin" -D "$TMP/files-artifact-pin.hdr"
    check "GET .../artifacts/<pin-id> (download) answers 200" "200" "$API_CODE"
    api_raw GET "/api/sessions/$SID_FILES/artifacts/$PIN_ID/preview" \
      "$TMP/files-preview-pin.bin" -D "$TMP/files-preview-pin.hdr"
    check "GET .../artifacts/<pin-id>/preview answers 200" "200" "$API_CODE"
  else
    bad "the pinned artifact download/preview was skipped (no artifact id)"
  fi

  # A path traversal in ?path= is refused, never served as a file.
  api GET "/api/sessions/$SID_FILES/workspace/file?path=../../etc/passwd"
  cp "$TMP/api.json" "$TMP/files-traversal.json" 2>/dev/null || true
  case $API_CODE in
    400|404) ok "GET .../workspace/file?path=../../etc/passwd is refused ($API_CODE)" ;;
    *) bad "GET .../workspace/file?path=../../etc/passwd is refused (got $API_CODE)" ;;
  esac
  if grep -q 'root:x:0:0' "$TMP/files-traversal.json" 2>/dev/null; then
    bad "the traversal response carries no /etc/passwd contents"
  else
    ok "the traversal response carries no /etc/passwd contents"
  fi

  export FILES_TREE_JSON="$TMP/files-tree.json" \
    FILES_DIFF_BIN="$TMP/files-diff.bin" FILES_DIFF_HDR="$TMP/files-diff.hdr" \
    FILES_ARTIFACTS_JSON="$TMP/files-artifacts.json" \
    FILES_ARTIFACTS2_JSON="$TMP/files-artifacts2.json" \
    ART_OUTPUT_ID PIN_ID \
    FILES_ARTIFACT_OUTPUT_BIN="$TMP/files-artifact-output.bin" \
    FILES_ARTIFACT_OUTPUT_HDR="$TMP/files-artifact-output.hdr" \
    FILES_PREVIEW_OUTPUT_BIN="$TMP/files-preview-output.bin" \
    FILES_PREVIEW_OUTPUT_HDR="$TMP/files-preview-output.hdr" \
    FILES_WS_PREVIEW_BIN="$TMP/files-ws-preview.bin" \
    FILES_WS_PREVIEW_HDR="$TMP/files-ws-preview.hdr" \
    FILES_PIN_JSON="$TMP/files-pin.json" FILES_PIN2_JSON="$TMP/files-pin2.json" \
    FILES_HUMAN_NOTE HUMAN_FILE_ID \
    FILES_ARTIFACT_PIN_BIN="$TMP/files-artifact-pin.bin" \
    FILES_ARTIFACT_PIN_HDR="$TMP/files-artifact-pin.hdr" \
    FILES_PREVIEW_PIN_BIN="$TMP/files-preview-pin.bin" \
    FILES_PREVIEW_PIN_HDR="$TMP/files-preview-pin.hdr" \
    FILES_TRAVERSAL_JSON="$TMP/files-traversal.json"
  run_checks python3 "$TMP/assert.py" files-finished

  # A files session is not a repo session: pushing it is refused (P1b) and audited false.
  api POST "/api/sessions/$SID_FILES/push" '{}'
  check "POST .../push on a non-repo (files) session answers 409" "409" "$API_CODE"

  # Remove the files session's containers (its seed and host-only file facts under
  # files/<id>/ stay on the host for the `down` assertions below).
  api DELETE "/api/sessions/$SID_FILES"
  check "DELETE /api/sessions/<files id> answers 200" "200" "$API_CODE"
  if wait_gone "$FILES_AGENT" && wait_gone "$FILES_GATEWAY"; then
    ok "DELETE removed the files session's agent and gateway containers"
  else
    bad "DELETE removed the files session's agent and gateway containers"
  fi
}

# ---------------------------------------------------------------- repo/projects phase ----
# Print redacted logs and on-host state when a repo/project session or assertion fails.
print_repo_diagnostics() {
  for name in "limes-$SID_REPO" "limes-$SID_REPO-gateway" "limes-$SID_PROJECT" "limes-$SID_PROJECT-gateway"; do
    printf -- '--- %s logs (tail) ---\n' "$name" >&2
    docker logs --tail 40 "$name" 2>&1 | redact >&2 || true
  done
  for sid in "$SID_REPO" "$SID_REPO_NOOP" "$SID_PROJECT"; do
    if [ -f "$STATE/sessions/$sid/exec.jsonl" ]; then
      printf -- '--- sessions/%s/exec.jsonl ---\n' "$sid" >&2
      tail -c 2000 "$STATE/sessions/$sid/exec.jsonl" >&2 || true
    fi
    if [ -d "$STATE/ephemeral/$sid/work" ]; then
      printf -- '--- ephemeral/%s/work tree ---\n' "$sid" >&2
      find "$STATE/ephemeral/$sid/work" -maxdepth 2 -not -path '*/.git/*' 2>/dev/null >&2 || true
    fi
  done
  if [ -n "$REPO_BARE_DIR" ] && [ -d "$REPO_BARE_DIR" ]; then
    printf -- '--- bare remote refs ---\n' >&2
    git -C "$REPO_BARE_DIR" for-each-ref --format='%(refname) %(objectname:short)' 2>&1 >&2 || true
  fi
  if [ -f "$STATE/console.db" ]; then
    printf -- '--- console db (projects, git sources, audit) ---\n' >&2
    python3 - "$STATE/console.db" <<'PY' >&2 || true
import sqlite3
import sys
try:
    db = sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True, timeout=5.0)
    for title, sql in (
        ("projects", "SELECT id, name, repo_url, ref, updated_at FROM projects ORDER BY created_at DESC, id ASC"),
        ("git sources", "SELECT id, session, kind, url, ref, \"commit\" FROM sources WHERE kind = 'git' ORDER BY rowid"),
        ("audit", "SELECT action, session, ok FROM console_audit WHERE action IN ('git_push', 'project_create', 'project_update', 'project_delete') ORDER BY seq"),
    ):
        print("[" + title + "]")
        for row in db.execute(sql).fetchall():
            print("  " + repr(row))
    db.close()
except Exception as exc:
    print("could not read console.db:", exc)
PY
  fi
}

repo_phase() {
  REPO_RAN=1
  REPO_TASK="edit the repo and add a file"
  PROJECT_TASK="read project instructions and write a report"
  PROJECT_INSTRUCTIONS="Project instructions: keep changes small and write outputs/project-report.md."
  REPO_BARE_DIR="$STATE/git-fixtures/repo.git"
  REPO_URL="file:///state/git-fixtures/repo.git"
  GIT_TOKEN_SENTINEL="limes-git-smoke-token-$$"
  echo "== repo: git source, Projects, patch export and push =="

  if ! command -v git >/dev/null 2>&1; then
    repo_skip "host git is missing (the smoke seeds and verifies a bare repository fixture)"
    return 0
  fi

  # --- bare repo fixture under the host state dir (visible at /state in the console) ---
  mkdir -p "$STATE/git-fixtures"
  if git init --bare -q "$REPO_BARE_DIR" &&
     git -C "$REPO_BARE_DIR" symbolic-ref HEAD refs/heads/main; then
    ok "created the bare git fixture under <state>/git-fixtures/repo.git"
  else
    bad "created the bare git fixture under <state>/git-fixtures/repo.git"
    return 0
  fi
  REPO_SEED_WORK="$TMP/git-seed-work"
  rm -rf "$REPO_SEED_WORK"
  mkdir -p "$REPO_SEED_WORK"
  if ( cd "$REPO_SEED_WORK" &&
       git init -q &&
       git config user.name "Limes Smoke" &&
       git config user.email "smoke@localhost" &&
       printf '# Smoke repository\n' > README.md &&
       printf 'seed app line\n' > app.txt &&
       git add -A &&
       git commit -q -m "seed commit" &&
       git branch -M main &&
       git remote add origin "$REPO_BARE_DIR" &&
       git push -q origin main ); then
    REPO_SEED_COMMIT=$(git -C "$REPO_SEED_WORK" rev-parse HEAD)
    ok "seeded the bare repo fixture with README.md/app.txt on main"
  else
    bad "seeded the bare repo fixture with README.md/app.txt on main"
    return 0
  fi
  chmod -R a+rwX "$STATE/git-fixtures" 2>/dev/null || true

  # A local token in the config dir beside the secret store exercises the console-side token
  # path (file:// needs no token): the sentinel must never appear under the state dir, in the
  # DB, sources, launch records, logs or an agent/gateway env.
  printf '%s\n' "$GIT_TOKEN_SENTINEL" > "$CONFIG/git.token"
  chmod 600 "$CONFIG/git.token"

  # --- validation: bad git URL / bad project / empty project name are refused early ---
  api POST /api/sessions "$(printf '{"task":"%s","session":"%s","allow_shell":true,"sources":[{"kind":"git","url":"ssh://git@example.com/repo.git"}]}' "$REPO_TASK" "$SID_REPO_BAD")"
  check "POST /api/sessions with an ssh:// git source answers 400" "400" "$API_CODE"
  api POST /api/projects '{"name":"Bad project","repo_url":"ssh://git@example.com/repo.git"}'
  check "POST /api/projects with an ssh:// repo_url answers 400" "400" "$API_CODE"
  api POST /api/projects '{"name":"","repo_url":"file:///state/git-fixtures/repo.git"}'
  check "POST /api/projects with an empty name answers 400" "400" "$API_CODE"

  # --- repo session: clone, edit tracked file, add a file ---
  api POST /api/sessions "$(printf '{"task":"%s","session":"%s","allow_shell":true,"sources":[{"kind":"git","url":"%s"}]}' "$REPO_TASK" "$SID_REPO" "$REPO_URL")"
  check "POST /api/sessions (repo source) answers 201" "201" "$API_CODE"
  if [ "$API_CODE" != "201" ]; then
    printf 'POST repo session body: %s\n' "$(head -c 700 "$TMP/api.json" 2>/dev/null || true)" >&2
    return 0
  fi
  REPO_CREATED=1
  TRACKED_CONTAINERS="$TRACKED_CONTAINERS limes-$SID_REPO limes-$SID_REPO-gateway"

  # `running` alone is lock-based and can read false before the host has launched the
  # session; wait for the terminal metadata status too, then for the work artifacts below.
  repo_running=1
  repo_i=0
  while [ "$repo_i" -lt 240 ]; do
    api GET "/api/sessions/$SID_REPO"
    if [ "$API_CODE" = "200" ] && [ "$(api_field running)" = "false" ] &&
       [ "$(is_terminal_status "$(api_field status)")" = "yes" ]; then
      repo_running=0
      break
    fi
    repo_i=$((repo_i + 1))
    sleep 0.25
  done
  if [ "$repo_running" = "0" ]; then
    ok "the mock-LLM repo session finished"
  else
    print_repo_diagnostics
    bad "the mock-LLM repo session finished within 60s"
  fi
  repo_work=0
  repo_j=0
  while [ "$repo_j" -lt 100 ]; do
    if [ -f "$STATE/ephemeral/$SID_REPO/work/new-file.txt" ] &&
       grep -q 'edited by the smoke agent' "$STATE/ephemeral/$SID_REPO/work/README.md" 2>/dev/null &&
       [ -s "$STATE/ephemeral/$SID_REPO/workspace.diff" ]; then
      repo_work=1
      break
    fi
    repo_j=$((repo_j + 1))
    sleep 0.25
  done
  if [ "$repo_work" = "1" ]; then
    ok "the mock-LLM repo session edited README.md, added new-file.txt and wrote workspace.diff"
  else
    print_repo_diagnostics
    bad "the mock-LLM repo session edited README.md, added new-file.txt and wrote workspace.diff within 25s"
  fi

  REPO_SID="$SID_REPO" run_checks python3 "$TMP/assert.py" repo-session

  api GET "/api/sessions/$SID_REPO/sources"
  cp "$TMP/api.json" "$TMP/repo-sources.json" 2>/dev/null || true
  check "GET /sources (repo session) answers 200" "200" "$API_CODE"
  REPO_SOURCE_ID=$(source_id_for "")
  check "GET /sources (repo session) returns a src_<24 hex> git source id" "yes" \
    "$(is_hex_id "$REPO_SOURCE_ID" src 24)"
  if [ "$(is_hex_id "$REPO_SOURCE_ID" src 24)" = "yes" ]; then
    api_raw GET "/api/sessions/$SID_REPO/sources/$REPO_SOURCE_ID/content" \
      "$TMP/repo-source-content.bin" -D "$TMP/repo-source-content.hdr"
    check "GET /sources/<git-id>/content answers 400" "400" "$API_CODE"
    if grep -qF 'is a git repository, not a downloadable file' "$TMP/repo-source-content.bin" 2>/dev/null; then
      ok "GET /sources/<git-id>/content says a git source is not a downloadable file"
    else
      bad "GET /sources/<git-id>/content says a git source is not a downloadable file"
    fi
  else
    bad "the git source content check was skipped (no source id)"
  fi

  api_raw GET "/api/sessions/$SID_REPO/diff" "$TMP/repo-diff.bin" -D "$TMP/repo-diff.hdr"
  check "GET /diff (repo session) answers 200" "200" "$API_CODE"
  api_raw GET "/api/sessions/$SID_REPO/export/patch" "$TMP/repo-patch.bin" -D "$TMP/repo-patch.hdr"
  check "GET .../export/patch answers 200" "200" "$API_CODE"
  api_head "/api/sessions/$SID_REPO/export/patch" "$TMP/repo-patch-head.bin" "$TMP/repo-patch-head.hdr"
  check "HEAD .../export/patch answers 200" "200" "$API_CODE"

  # --- push: the person action pushes the finished session's branch to the bare remote ---
  REPO_DIFF_SHA_BEFORE=$(sha256sum "$STATE/ephemeral/$SID_REPO/workspace.diff" 2>/dev/null | cut -d' ' -f1)
  api POST "/api/sessions/$SID_REPO/push" '{"branch":"smoke-branch"}'
  cp "$TMP/api.json" "$TMP/repo-push.json" 2>/dev/null || true
  if [ "$API_CODE" != "200" ]; then
    bad "POST .../push {branch:smoke-branch} answers 200 (got $API_CODE)"
    printf 'POST push body: %s\n' "$(head -c 700 "$TMP/api.json" 2>/dev/null || true)" >&2
  else
    ok "POST /api/sessions/<repo id>/push {branch:smoke-branch} answers 200"
  fi
  REPO_PUSH_COMMIT=$(api_field commit)
  check "the push response names the session" "$SID_REPO" "$(api_field session)"
  check "the push response names the branch" "smoke-branch" "$(api_field branch)"
  check "the push response reports pushed:true" "true" "$(api_field pushed)"
  check "the push response carries a 40-hex commit" "yes" "$(is_hex "$REPO_PUSH_COMMIT" 40)"

  api POST "/api/sessions/$SID_REPO/push" '{"branch":"smoke-branch"}'
  cp "$TMP/api.json" "$TMP/repo-push2.json" 2>/dev/null || true
  check "pushing the same branch again answers 200 (idempotent)" "200" "$API_CODE"
  check "the repeated push reports the same commit" "$REPO_PUSH_COMMIT" "$(api_field commit)"

  api POST "/api/sessions/$SID_REPO/push" '{"branch":"refs/heads/nope"}'
  cp "$TMP/api.json" "$TMP/repo-bad-branch.json" 2>/dev/null || true
  check "push with a branch starting refs/ answers 400" "400" "$API_CODE"

  check "pushing the branch did not change workspace.diff" "$REPO_DIFF_SHA_BEFORE" \
    "$(sha256sum "$STATE/ephemeral/$SID_REPO/workspace.diff" 2>/dev/null | cut -d' ' -f1)"
  check "the bare remote now has refs/heads/smoke-branch at the pushed commit" "$REPO_PUSH_COMMIT" \
    "$(git -C "$REPO_BARE_DIR" rev-parse --verify refs/heads/smoke-branch 2>/dev/null || true)"

  # --- a repo session with no changes: export patch + /diff are 200 empty; push 409, no branch ---
  api POST /api/sessions "$(printf '{"task":"do nothing","session":"%s","allow_shell":true,"sources":[{"kind":"git","url":"%s"}]}' "$SID_REPO_NOOP" "$REPO_URL")"
  check "POST /api/sessions (repo source, no changes) answers 201" "201" "$API_CODE"
  if [ "$API_CODE" = "201" ]; then
    TRACKED_CONTAINERS="$TRACKED_CONTAINERS limes-$SID_REPO_NOOP limes-$SID_REPO_NOOP-gateway"
    # The no-op session has no work artifacts to wait for, so it must wait until the session
    # metadata is terminal as well as running=false (a lock-based running=false alone can be
    # observed before the host acquires the launch lock; pushing then says "still running").
    noop_running=1
    noop_i=0
    while [ "$noop_i" -lt 240 ]; do
      api GET "/api/sessions/$SID_REPO_NOOP"
      if [ "$API_CODE" = "200" ] && [ "$(api_field running)" = "false" ] &&
         [ "$(is_terminal_status "$(api_field status)")" = "yes" ]; then
        noop_running=0
        break
      fi
      noop_i=$((noop_i + 1))
      sleep 0.25
    done
    if [ "$noop_running" = "0" ]; then
      ok "the no-changes repo session finished"
    else
      print_repo_diagnostics
      bad "the no-changes repo session finished within 60s"
    fi
    # A finished session with no changes still gets an empty host-written workspace.diff,
    # so export/patch and /diff answer 200 with an empty body; 404 is only for a session
    # whose diff has not been written yet (e.g. while it is running; covered by server tests).
    api_raw GET "/api/sessions/$SID_REPO_NOOP/export/patch" "$TMP/repo-noop-patch.bin" -D "$TMP/repo-noop-patch.hdr"
    check "GET .../export/patch on a no-changes session answers 200" "200" "$API_CODE"
    check "the no-changes export/patch body is empty" "0" "$(wc -c < "$TMP/repo-noop-patch.bin" 2>/dev/null | tr -d ' ')"
    api_raw GET "/api/sessions/$SID_REPO_NOOP/diff" "$TMP/repo-noop-diff.bin" -D "$TMP/repo-noop-diff.hdr"
    check "GET /diff on a no-changes session answers 200" "200" "$API_CODE"
    check "the no-changes /diff body is empty" "0" "$(wc -c < "$TMP/repo-noop-diff.bin" 2>/dev/null | tr -d ' ')"
    api POST "/api/sessions/$SID_REPO_NOOP/push" '{}'
    cp "$TMP/api.json" "$TMP/repo-noop-push.json" 2>/dev/null || true
    check "push on a repo session with no changes answers 409" "409" "$API_CODE"
    check "no remote branch was created for the no-changes session" "no" \
      "$(git -C "$REPO_BARE_DIR" rev-parse --verify "refs/heads/limes/$SID_REPO_NOOP" >/dev/null 2>&1 && echo yes || echo no)"
  else
    bad "the no-changes repo session could not be created"
  fi

  # --- Projects: validation, create, update, list, get, session, default push, delete ---
  api POST /api/projects "$(printf '{"name":"Smoke project","repo_url":"%s","ref":"main","instructions":"%s"}' "$REPO_URL" "$PROJECT_INSTRUCTIONS")"
  cp "$TMP/api.json" "$TMP/project-created.json" 2>/dev/null || true
  check "POST /api/projects answers 201" "201" "$API_CODE"
  PROJECT_ID=$(api_field project.id)
  if [ "$API_CODE" = "201" ]; then
    ok "POST /api/projects returns a project"
  else
    bad "POST /api/projects returns a project"
    printf 'POST project body: %s\n' "$(head -c 700 "$TMP/api.json" 2>/dev/null || true)" >&2
  fi
  check "the project id is a prj_<24 hex> id" "yes" "$(is_hex_id "$PROJECT_ID" prj 24)"
  check "the created project keeps its name" "Smoke project" "$(api_field project.name)"
  check "the created project keeps its repo_url" "$REPO_URL" "$(api_field project.repo_url)"
  check "the created project keeps its ref" "main" "$(api_field project.ref)"
  check "the created project keeps its instructions" "$PROJECT_INSTRUCTIONS" "$(api_field project.instructions)"

  api POST /api/projects "$(printf '{"name":"Smoke kept project","repo_url":"%s","instructions":"Kept for the down check."}' "$REPO_URL")"
  cp "$TMP/api.json" "$TMP/project-keep.json" 2>/dev/null || true
  check "POST /api/projects (second, no ref) answers 201" "201" "$API_CODE"
  PROJECT_KEEP_ID=$(api_field project.id)
  check "the second project id is a prj_<24 hex> id" "yes" "$(is_hex_id "$PROJECT_KEEP_ID" prj 24)"
  check "a project without a ref reports ref:null" "null" "$(api_field project.ref)"

  api GET /api/projects
  cp "$TMP/api.json" "$TMP/project-list.json" 2>/dev/null || true
  check "GET /api/projects answers 200" "200" "$API_CODE"
  check "GET /api/projects lists two projects" "2" "$(python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
print(len(data.get("projects") or []))
PY
)"

  api GET "/api/projects/$PROJECT_ID"
  cp "$TMP/api.json" "$TMP/project-get.json" 2>/dev/null || true
  check "GET /api/projects/<id> answers 200" "200" "$API_CODE"
  check "GET /api/projects/<id> returns the project" "$PROJECT_ID" "$(api_field project.id)"

  api PUT "/api/projects/$PROJECT_ID" "$(printf '{"name":"Smoke project updated","repo_url":"%s","ref":"main","instructions":"%s"}' "$REPO_URL" "$PROJECT_INSTRUCTIONS")"
  cp "$TMP/api.json" "$TMP/project-updated.json" 2>/dev/null || true
  check "PUT /api/projects/<id> answers 200" "200" "$API_CODE"
  check "PUT /api/projects/<id> replaces the name" "Smoke project updated" "$(api_field project.name)"
  check "PUT /api/projects/<id> keeps the instructions" "$PROJECT_INSTRUCTIONS" "$(api_field project.instructions)"

  # The stored record after the update (the earlier GET was before the PUT).
  api GET "/api/projects/$PROJECT_ID"
  cp "$TMP/api.json" "$TMP/project-get-updated.json" 2>/dev/null || true
  check "GET /api/projects/<id> after PUT answers 200" "200" "$API_CODE"
  check "GET /api/projects/<id> after PUT returns the updated name" "Smoke project updated" "$(api_field project.name)"

  api GET "/api/projects/prj_000000000000000000000000"
  check "GET /api/projects/<missing> answers 404" "404" "$API_CODE"
  api PUT "/api/projects/prj_000000000000000000000000" '{"name":"x","repo_url":"file:///state/git-fixtures/repo.git"}'
  check "PUT /api/projects/<missing> answers 404" "404" "$API_CODE"
  api DELETE "/api/projects/prj_000000000000000000000000"
  check "DELETE /api/projects/<missing> answers 404" "404" "$API_CODE"

  api POST /api/sessions "$(printf '{"task":"%s","session":"%s","project_id":"prj_000000000000000000000000","allow_shell":true}' "$PROJECT_TASK" "$SID_REPO_BAD")"
  check "POST /api/sessions with an unknown project_id answers 400" "400" "$API_CODE"
  api POST /api/sessions "$(printf '{"task":"%s","session":"%s","project_id":"%s","allow_shell":true,"sources":[{"kind":"git","url":"%s"}]}' "$PROJECT_TASK" "$SID_REPO_BAD" "$PROJECT_ID" "$REPO_URL")"
  check "POST /api/sessions with project_id and sources together answers 400" "400" "$API_CODE"

  api POST /api/sessions "$(printf '{"task":"%s","session":"%s","project_id":"%s","allow_shell":true}' "$PROJECT_TASK" "$SID_PROJECT" "$PROJECT_ID")"
  check "POST /api/sessions (project_id) answers 201" "201" "$API_CODE"
  if [ "$API_CODE" != "201" ]; then
    printf 'POST project session body: %s\n' "$(head -c 700 "$TMP/api.json" 2>/dev/null || true)" >&2
    print_repo_diagnostics
  else
    PROJECT_CREATED=1
    TRACKED_CONTAINERS="$TRACKED_CONTAINERS limes-$SID_PROJECT limes-$SID_PROJECT-gateway"
    proj_running=1
    proj_i=0
    while [ "$proj_i" -lt 240 ]; do
      api GET "/api/sessions/$SID_PROJECT"
      if [ "$API_CODE" = "200" ] && [ "$(api_field running)" = "false" ] &&
         [ "$(is_terminal_status "$(api_field status)")" = "yes" ]; then
        proj_running=0
        break
      fi
      proj_i=$((proj_i + 1))
      sleep 0.25
    done
    if [ "$proj_running" = "0" ]; then
      ok "the mock-LLM project session finished"
    else
      print_repo_diagnostics
      bad "the mock-LLM project session finished within 60s"
    fi
    proj_work=0
    proj_j=0
    while [ "$proj_j" -lt 100 ]; do
      if [ -f "$STATE/ephemeral/$SID_PROJECT/work/outputs/project-report.md" ] &&
         [ -s "$STATE/ephemeral/$SID_PROJECT/workspace.diff" ]; then
        proj_work=1
        break
      fi
      proj_j=$((proj_j + 1))
      sleep 0.25
    done
    if [ "$proj_work" = "1" ]; then
      ok "the mock-LLM project session read /human/project.md into outputs/project-report.md and wrote workspace.diff"
    else
      print_repo_diagnostics
      bad "the mock-LLM project session read /human/project.md into outputs/project-report.md and wrote workspace.diff within 25s"
    fi

    REPO_SID="$SID_PROJECT" run_checks python3 "$TMP/assert.py" repo-session

    api GET "/api/sessions/$SID_PROJECT"
    cp "$TMP/api.json" "$TMP/project-session.json" 2>/dev/null || true
    check "GET /api/sessions/<project session> answers 200" "200" "$API_CODE"
    check "GET /api/sessions/<project session> reports project_id" "$PROJECT_ID" "$(api_field project_id)"
    api GET "/api/sessions"
    cp "$TMP/api.json" "$TMP/sessions-list.json" 2>/dev/null || true
    check "GET /api/sessions answers 200" "200" "$API_CODE"

    api GET "/api/sessions/$SID_PROJECT/sources"
    cp "$TMP/api.json" "$TMP/project-sources.json" 2>/dev/null || true
    check "GET /sources (project session) answers 200" "200" "$API_CODE"
    PROJECT_SOURCE_ID=$(source_id_for "")
    check "GET /sources (project session) returns a src_<24 hex> git source id" "yes" \
      "$(is_hex_id "$PROJECT_SOURCE_ID" src 24)"

    api POST "/api/sessions/$SID_PROJECT/push" '{}'
    cp "$TMP/api.json" "$TMP/project-push.json" 2>/dev/null || true
    if [ "$API_CODE" != "200" ]; then
      bad "POST .../push {} on the project session answers 200 (got $API_CODE)"
      printf 'POST project push body: %s\n' "$(head -c 700 "$TMP/api.json" 2>/dev/null || true)" >&2
    else
      ok "POST /api/sessions/<project id>/push {} answers 200"
    fi
    REPO_PROJECT_PUSH_COMMIT=$(api_field commit)
    check "the default push branch is limes/<session>" "limes/$SID_PROJECT" "$(api_field branch)"
    check "the default push commit is 40-hex" "yes" "$(is_hex "$REPO_PROJECT_PUSH_COMMIT" 40)"
    check "the bare remote has refs/heads/limes/<project-session> at the pushed commit" "$REPO_PROJECT_PUSH_COMMIT" \
      "$(git -C "$REPO_BARE_DIR" rev-parse --verify "refs/heads/limes/$SID_PROJECT" 2>/dev/null || true)"

    # Deleting the project leaves the running/finished session, its seed, project.md and source rows alone.
    api DELETE "/api/projects/$PROJECT_ID"
    check "DELETE /api/projects/<id> answers 204" "204" "$API_CODE"
    api GET "/api/projects/$PROJECT_ID"
    check "GET /api/projects/<deleted> answers 404" "404" "$API_CODE"
    api DELETE "/api/projects/$PROJECT_ID"
    check "deleting an already-deleted project answers 404" "404" "$API_CODE"
    api GET "/api/projects"
    cp "$TMP/api.json" "$TMP/project-list-after-delete.json" 2>/dev/null || true
    check "GET /api/projects after delete lists one project" "1" "$(python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
print(len(data.get("projects") or []))
PY
)"
    api GET "/api/projects/$PROJECT_KEEP_ID"
    cp "$TMP/api.json" "$TMP/project-keep-get.json" 2>/dev/null || true
    check "GET /api/projects/<kept id> after the delete answers 200" "200" "$API_CODE"
    check "the kept project is still the same id" "$PROJECT_KEEP_ID" "$(api_field project.id)"
    api GET "/api/sessions/$SID_PROJECT"
    check "GET /api/sessions/<project session> after the project delete answers 200" "200" "$API_CODE"
    check "the session still reports its deleted project_id" "$PROJECT_ID" "$(api_field project_id)"
    check "deleting the project kept the session's seed, repo and project.md" "yes" \
      "$([ -f "$STATE/workspaces/$SID_PROJECT/README.md" ] &&
         [ -d "$STATE/workspaces/$SID_PROJECT/.git" ] &&
         [ -f "$STATE/human/$SID_PROJECT/project.md" ] && echo yes || echo no)"
  fi

  export SID_FILES="$SID_FILES" \
    REPO_SID="$SID_REPO" REPO_NOOP_SID="$SID_REPO_NOOP" PROJECT_SID="$SID_PROJECT" \
    REPO_BARE_DIR REPO_URL REPO_SEED_COMMIT REPO_PUSH_COMMIT REPO_PROJECT_PUSH_COMMIT \
    REPO_SOURCE_ID PROJECT_SOURCE_ID PROJECT_ID PROJECT_KEEP_ID PROJECT_INSTRUCTIONS \
    GIT_TOKEN_SENTINEL REPO_CREATED PROJECT_CREATED \
    REPO_SOURCES_JSON="$TMP/repo-sources.json" \
    REPO_SOURCE_CONTENT_BIN="$TMP/repo-source-content.bin" \
    REPO_DIFF_BIN="$TMP/repo-diff.bin" REPO_DIFF_HDR="$TMP/repo-diff.hdr" \
    REPO_PATCH_BIN="$TMP/repo-patch.bin" REPO_PATCH_HDR="$TMP/repo-patch.hdr" \
    REPO_PATCH_HEAD_BIN="$TMP/repo-patch-head.bin" REPO_PATCH_HEAD_HDR="$TMP/repo-patch-head.hdr" \
    REPO_PUSH_JSON="$TMP/repo-push.json" REPO_PUSH2_JSON="$TMP/repo-push2.json" \
    REPO_BAD_BRANCH_JSON="$TMP/repo-bad-branch.json" \
    REPO_NOOP_PATCH_BIN="$TMP/repo-noop-patch.bin" REPO_NOOP_PATCH_HDR="$TMP/repo-noop-patch.hdr" \
    REPO_NOOP_DIFF_BIN="$TMP/repo-noop-diff.bin" REPO_NOOP_DIFF_HDR="$TMP/repo-noop-diff.hdr" \
    REPO_NOOP_PUSH_JSON="$TMP/repo-noop-push.json" \
    PROJECT_CREATED_JSON="$TMP/project-created.json" \
    PROJECT_UPDATED_JSON="$TMP/project-updated.json" \
    PROJECT_GET_JSON="$TMP/project-get.json" \
    PROJECT_GET_UPDATED_JSON="$TMP/project-get-updated.json" \
    PROJECT_LIST_JSON="$TMP/project-list.json" \
    PROJECT_LIST_AFTER_DELETE_JSON="$TMP/project-list-after-delete.json" \
    PROJECT_KEEP_GET_JSON="$TMP/project-keep-get.json" \
    PROJECT_SESSION_JSON="$TMP/project-session.json" \
    SESSIONS_LIST_JSON="$TMP/sessions-list.json" \
    PROJECT_SOURCES_JSON="$TMP/project-sources.json" \
    PROJECT_PUSH_JSON="$TMP/project-push.json"
  run_checks python3 "$TMP/assert.py" repo-finished
  run_checks python3 "$TMP/assert.py" repo-projects

  # Remove the repo/project sessions' containers; their seeds, project.md, git sources and the
  # bare remote branches stay on the host for the `down` assertions.
  for sid in "$SID_REPO" "$SID_REPO_NOOP" "$SID_PROJECT"; do
    api DELETE "/api/sessions/$sid"
    check "DELETE /api/sessions/$sid answers 200" "200" "$API_CODE"
    if wait_gone "limes-$sid" && wait_gone "limes-$sid-gateway"; then
      ok "DELETE removed the $sid agent and gateway containers"
    else
      bad "DELETE removed the $sid agent and gateway containers"
    fi
  done
  check "DELETE kept the repo seeds and the project's project.md" "yes" \
    "$([ -d "$STATE/workspaces/$SID_REPO/.git" ] &&
       [ -f "$STATE/human/$SID_PROJECT/project.md" ] &&
       [ -d "$REPO_BARE_DIR" ] && echo yes || echo no)"
}

# ---------------------------------------------------------------- setup + first start -----
echo "== setup, start, assert the console container and the API =="

SETUP_SET_ARGS=""
if [ "$SOCKET_PATH" != "/var/run/docker.sock" ]; then
  SETUP_SET_ARGS="--socket $SOCKET_PATH"
fi

# shellcheck disable=SC2086
if ! run_logged "limes-console setup" "$TMP/setup.out" "$TMP/setup.err" \
  "$CONSOLE_BIN" setup --runtime docker \
    --image "$SESSION_IMAGE" --console-image "$CONSOLE_IMAGE" \
    --config-dir "$CONFIG" --listen "127.0.0.1:$PORT" --no-pull $SETUP_SET_ARGS; then
  bad "limes-console setup writes config.json and the 0700 secrets store"
  finish
fi
ok "limes-console setup writes config.json and the 0700 secrets store"
CONFIG_REAL=$(readlink -f "$CONFIG")
[ -f "$CONFIG/config.json" ] || { bad "setup wrote config.json"; finish; }
[ -d "$SECRETS_DIR" ] || { bad "setup created the secrets store ($SECRETS_DIR)"; finish; }
SECRETS_REAL=$(readlink -f "$SECRETS_DIR")
check "setup creates the config directory 0700" "700" \
  "$(stat -c %a "$CONFIG" 2>/dev/null || echo missing)"
check "setup creates the secrets store 0700" "700" \
  "$(stat -c %a "$SECRETS_DIR" 2>/dev/null || echo missing)"
check "setup writes no provider.key (the person configures providers in the console)" "absent" \
  "$([ -e "$CONFIG/provider.key" ] && echo present || echo absent)"
if grep -q -F "$DUMMY_KEY" "$CONFIG/config.json" 2>/dev/null; then
  bad "config.json never contains a provider key"
else
  ok "config.json never contains a provider key"
fi

CONSOLE_TOUCHED=1
if ! run_logged "limes-console start --detach --no-open" "$TMP/start1.out" "$TMP/start1.err" \
  "$CONSOLE_BIN" start --detach --no-open --config-dir "$CONFIG"; then
  bad "limes-console start --detach --no-open succeeds"
  finish
fi
ok "limes-console start --detach --no-open succeeds"
if ! parse_start_output "$TMP/start1.out"; then
  bad "start prints URL and Token lines (output: $(sed 's/[0-9a-fA-F]\{64\}/[redacted-64hex]/g' "$TMP/start1.out" | tr '\n' '|'))"
  finish
fi
URL=$START_URL
TOKEN=$START_TOKEN
TOKEN_PHASE1=$TOKEN
ok "start prints URL and a 64-hex token once"
check "start prints the token exactly once" "1" "$(grep -c -F "$TOKEN" "$TMP/start1.out" || true)"
check "start prints the configured loopback URL" "http://127.0.0.1:$PORT" "$URL"

HEALTH_CODE=$(curl -sS --max-time 10 -o "$TMP/health.json" -w '%{http_code}' "$URL/api/health" || true)
check "GET /api/health answers 200 without a token" "200" "$HEALTH_CODE"
check "GET /api/health body is ok" '{"ok":true}' "$(tr -d '\r\n' < "$TMP/health.json" 2>/dev/null || true)"

NOAUTH_CODE=$(curl -sS --max-time 10 -o "$TMP/noauth.json" -w '%{http_code}' "$URL/api/tools" || true)
check "GET /api/tools without a token answers 401" "401" "$NOAUTH_CODE"

export LIMES_TOOLHOST_IMAGE="$TOOLHOST_IMAGE"
export TOOLHOST_IMAGE SECRETS_DIR SECRETS_REAL
export CONSOLE_NAME CONSOLE_IMAGE SESSION_IMAGE STATE_REAL CONFIG_REAL SOCKET_REAL
export CONSOLE_TOKEN="$TOKEN" HOST_PORT="$PORT" DUMMY_KEY EXPECTED_API_BASE=""
run_checks python3 "$TMP/assert.py" console

# `start` also starts the local host bridge (ADR 0034): /api/host exposes it, the bridge
# /health answers, and <home>/host-bridge.json is 0600 with a live pid and no token.
if ! assert_host_bridge "first start" "$TMP/start1.out" "$TMP/start1.err"; then
  bad "first start: /api/host did not expose the host bridge"
  finish
fi

# The managed toolhost is optional and lazy: with no active Wasm tool the console starts
# no container and reports it stopped. POST /api/toolhost/start brings it up on a socket
# launcher with LIMES_TOOLHOST_IMAGE at http://limes-toolhost:19876; a missing image is a
# soft failed status, not a dead console.
api GET /api/toolhost
check "GET /api/toolhost answers 200" "200" "$API_CODE"
check "GET /api/toolhost reports managed mode, the toolhost image and the network URL" \
  "managed|$TOOLHOST_IMAGE|http://limes-toolhost:19876" \
  "$(api_field mode)|$(api_field image)|$(api_field url)"
check "GET /api/toolhost is stopped before any Wasm tool is active (no container started)" \
  "stopped" "$(api_field status)"
if docker container inspect "$TOOLHOST_NAME" >/dev/null 2>&1; then
  bad "the toolhost container was started without an active Wasm tool"
else
  ok "no toolhost container exists while no Wasm tool is active"
fi
if [ -e "$STATE_REAL/tools/state" ]; then
  bad "the toolhost state directory was created before the toolhost was needed"
else
  ok "no toolhost state directory is created while no Wasm tool is active"
fi
api POST /api/toolhost/start
check "POST /api/toolhost/start answers 200" "200" "$API_CODE"
TOOLHOST_STATUS=$(api_field status)
case "$TOOLHOST_STATUS" in
  running)
    TOOLHOST_RUNNING=1
    ok "POST /api/toolhost/start reports the managed toolhost running"
    export TOOLHOST_NAME
    run_checks python3 "$TMP/assert.py" toolhost
    ;;
  failed)
    ok "POST /api/toolhost/start reports a soft failed status (image unavailable)"
    case "$(api_field detail)" in
      *"$TOOLHOST_IMAGE"*|*image*|*Image*)
        ok "the failed toolhost status names the missing image" ;;
      *)
        bad "the failed toolhost status does not name the image: $(api_field detail)" ;;
    esac
    ;;
  *)
    bad "unexpected managed toolhost status after start: $TOOLHOST_STATUS ($(api_field detail))" ;;
esac

api GET /api/tools
check "GET /api/tools with the printed token answers 200" "200" "$API_CODE"
if python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(data.get("tools"), list) else 1)
PY
then
  ok "GET /api/tools answers a JSON tools array"
else
  bad "GET /api/tools answers a JSON tools array (got: $(head -c 200 "$TMP/api.json" 2>/dev/null))"
fi

# ---------------------------------------------------------------- session through API -----
echo "== create a session through the socket launcher, inspect, delete =="

# A dummy provider key: the gateway will fail its LLM call, which is fine here — this phase
# proves creation, labels, mounts, environment and cleanup. (The mock-LLM phase below
# drives a real run.)
CREATE_BODY=$(printf '{"task":"reply with one short sentence","session":"%s"}' "$SID_DUMMY")
api POST /api/sessions "$CREATE_BODY"
check "POST /api/sessions answers 201" "201" "$API_CODE"
if [ "$API_CODE" != "201" ]; then
  printf 'POST /api/sessions body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
  finish
fi
CREATED_SESSION=$(api_field session)
CREATED_CONTAINERS=$(python3 - "$TMP/api.json" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    sys.exit(0)
print(" ".join(str(x) for x in (data.get("containers") or [])))
PY
)
check "POST returns the requested session id" "$SID_DUMMY" "$CREATED_SESSION"
check "POST names the deterministic agent + gateway pair" \
  "limes-$SID_DUMMY limes-$SID_DUMMY-gateway" "$CREATED_CONTAINERS"
AGENT_NAME="limes-$SID_DUMMY"
GATEWAY_NAME="limes-$SID_DUMMY-gateway"
TRACKED_CONTAINERS="$TRACKED_CONTAINERS $AGENT_NAME $GATEWAY_NAME"

export SESSION_ID="$SID_DUMMY" AGENT_NAME GATEWAY_NAME
run_checks python3 "$TMP/assert.py" session

api DELETE "/api/sessions/$SID_DUMMY"
check "DELETE /api/sessions/$SID_DUMMY answers 200" "200" "$API_CODE"
check "DELETE reports ok" "true" "$(api_field ok)"
if wait_gone "$AGENT_NAME" && wait_gone "$GATEWAY_NAME"; then
  ok "DELETE removed both the agent and gateway containers"
else
  bad "DELETE removed both the agent and gateway containers"
fi

# Clean launch record for the first session survives for the `down` assertion; assert its
# directory is on the host state root (not just inside the container).
check "the first session directory lives under the host state root" "yes" \
  "$([ -d "$STATE/sessions/$SID_DUMMY" ] && echo yes || echo no)"

# The first launch wrote console.db, so this is the first stable point to assert the
# database: WAL/0600/schema while the console runs, and the seeded legacy launches/audit
# imported once and renamed .imported.
export LEGACY_SID="$SID_LEGACY"
run_checks python3 "$TMP/assert.py" db-base

# ---------------------------------------------------------------- soft stop --------------
echo "== soft stop: mock LLM session -> POST /stop -> command exit 130 =="

GATEWAY_IP=$(docker inspect "$CONSOLE_NAME" 2>/dev/null | python3 -c '
import json
import sys
try:
    data = json.load(sys.stdin)[0]
except Exception:
    sys.exit(0)
nets = ((data.get("NetworkSettings") or {}).get("Networks") or {})
net = nets.get("limes-console-net") or next(iter(nets.values()), {})
print(net.get("Gateway") or "")
' || true)
if [ -z "$GATEWAY_IP" ]; then
  GATEWAY_IP=$(docker network inspect "$NETWORK" 2>/dev/null | python3 -c '
import json
import sys
try:
    cfg = (json.load(sys.stdin)[0].get("IPAM") or {}).get("Config") or []
except Exception:
    sys.exit(0)
print((cfg[0].get("Gateway") if cfg else "") or "")
' || true)
fi

if [ -z "$GATEWAY_IP" ]; then
  soft_stop_skip "could not determine the limes-console-net host gateway address for the mock LLM"
  files_skip "the mock LLM forwarder needs the limes-console-net host gateway address"
else
  # The session containers are on limes-console-net, so the mock must listen on the host
  # bridge: tests/mock_llm.py binds 127.0.0.1, so a tiny forwarder listens on 0.0.0.0 and
  # relays to it. The console is restarted with LIMES_LAUNCHER_API_BASE pointing at the
  # forwarder (the console bakes the provider base into the session gateway env).
  cat > "$TMP/forward.py" <<'PY'
import socket
import sys
import threading

listen_host, listen_port, target_host, target_port = (
    sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
)


def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def handle(client):
    try:
        upstream = socket.create_connection((target_host, target_port), timeout=10)
    except OSError:
        client.close()
        return
    worker = threading.Thread(target=pipe, args=(client, upstream), daemon=True)
    worker.start()
    pipe(upstream, client)
    worker.join(timeout=1)
    client.close()
    upstream.close()


server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind((listen_host, listen_port))
server.listen(16)
while True:
    client, _addr = server.accept()
    threading.Thread(target=handle, args=(client,), daemon=True).start()
PY
  # The default script drives the soft-stop session; the files phase has its own keyed
  # script so the two runs cannot consume each other's replies. The key is the exact task
  # text of the files session created in `files_phase`.
  cat > "$MOCK_REPLIES" <<'MOCK'
{"action":"exec","shell":"echo ready > \"$LIMES_SESSION_DIR/ready\"; sleep 60","stream":true,"timeout_s":120}
{"action":"done","summary":"stopped by a human"}
@key=write outputs/report.md and finish {"action":"exec","shell":"i=0; while [ ! -f /human/files/human-note.txt ] && [ \"$i\" -lt 100 ]; do i=$((i+1)); sleep 0.1; done; mkdir -p outputs && { printf '# Smoke report\\n\\n'; cat /human/files/human-note.txt 2>/dev/null || printf 'human note missing\\n'; } > outputs/report.md && printf '{\"version\":1,\"artifacts\":[{\"path\":\"outputs/report.md\",\"title\":\"Smoke report\"}]}\\n' > outputs/artifacts.json","timeout_s":60}
@key=write outputs/report.md and finish {"action":"done","summary":"wrote outputs/report.md with the human note"}
@key=edit the repo and add a file {"action":"exec","shell":"printf 'edited by the smoke agent\\n' >> README.md && printf 'added by the smoke agent\\n' > new-file.txt","timeout_s":60}
@key=edit the repo and add a file {"action":"done","summary":"edited README.md and added new-file.txt"}
@key=read project instructions and write a report {"action":"exec","shell":"mkdir -p outputs && { printf '# Project report\\n\\n'; cat /human/project.md; } > outputs/project-report.md","timeout_s":60}
@key=read project instructions and write a report {"action":"done","summary":"wrote outputs/project-report.md from /human/project.md"}
@key=do nothing {"action":"done","summary":"nothing to do"}
MOCK

  python3 "$ROOT/tests/mock_llm.py" "$MOCK_PORT" "$MOCK_REPLIES" >"$TMP/mock.log" 2>&1 &
  MOCK_PID=$!
  python3 "$TMP/forward.py" 0.0.0.0 "$FWD_PORT" 127.0.0.1 "$MOCK_PORT" >"$TMP/forward.log" 2>&1 &
  FWD_PID=$!

  mock_ready=0
  mock_i=0
  while [ "$mock_i" -lt 50 ]; do
    if curl -fsS --max-time 2 "http://127.0.0.1:$FWD_PORT/v1/models" >/dev/null 2>&1; then
      mock_ready=1
      break
    fi
    mock_i=$((mock_i + 1))
    sleep 0.1
  done
  if [ "$mock_ready" != "1" ]; then
    soft_stop_skip "the mock LLM forwarder did not answer /v1/models on 127.0.0.1:$FWD_PORT"
    files_skip "the mock LLM forwarder did not answer /v1/models on 127.0.0.1:$FWD_PORT"
  else
    API_BASE="http://$GATEWAY_IP:$FWD_PORT/v1"
    # Capture the bridge from the first start; the restart must stop and replace it.
    BRIDGE_PID_OLD=$BRIDGE_PID
    BRIDGE_URL_OLD=$BRIDGE_URL
    # Restart the owned console; start replaces it. The mock-LLM provider and its
    # credential are seeded through the authenticated person API after the restart (no
    # provider.key, no LIMES_LAUNCHER_API_BASE): the gateway leases the provider from DB.
    if ! run_logged "limes-console start (mock LLM)" "$TMP/start2.out" "$TMP/start2.err" \
      "$CONSOLE_BIN" start --detach --no-open --config-dir "$CONFIG"; then
      bad "restart the console for the mock-LLM provider phase"
      finish
    fi
    if ! parse_start_output "$TMP/start2.out"; then
      bad "second start prints URL and Token lines (output: $(sed 's/[0-9a-fA-F]\{64\}/[redacted-64hex]/g' "$TMP/start2.out" | tr '\n' '|'))"
      finish
    fi
    URL=$START_URL
    TOKEN=$START_TOKEN
    export CONSOLE_TOKEN="$TOKEN" EXPECTED_API_BASE="" API_BASE
    PROVIDER_SEEDED=1
    export PROVIDER_SEEDED
    check "POST /api/providers seeds the mock-LLM provider with an inline credential" "201|true|true|$API_BASE" \
      "$(console_seed_provider "$URL" "$TOKEN" mock "$API_BASE" openai "$DUMMY_KEY" 1 "$TMP/provider.json" && echo 201 || echo 000)|$(json_field "$TMP/provider.json" provider.has_credential)|$(json_field "$TMP/provider.json" provider.is_default)|$(json_field "$TMP/provider.json" provider.base_url)"
    console_http "$URL" GET /api/secrets "$TOKEN" - "$TMP/provider-secrets.json" >/dev/null
    PROVIDER_SECRET_ID=$(json_field "$TMP/provider-secrets.json" secrets.0.id)
    check "the provider credential is stored under config/secrets with mode 0600" "yes|600" \
      "$([ -n "$PROVIDER_SECRET_ID" ] && [ -f "$SECRETS_DIR/$PROVIDER_SECRET_ID" ] && echo yes || echo no)|$(stat -c %a "$SECRETS_DIR/$PROVIDER_SECRET_ID" 2>/dev/null || echo missing)"
    run_checks python3 "$TMP/assert.py" console

    # The restarted console also replaced the host bridge: a fresh state file, a new live
    # pid, a new token, and the old bridge process is gone.
    if ! assert_host_bridge "restarted console" "$TMP/start2.out" "$TMP/start2.err"; then
      bad "restarted console: /api/host did not expose the host bridge"
      finish
    fi
    check "restarting the console replaced the bridge process" "yes" \
      "$([ -n "$BRIDGE_PID_OLD" ] && [ "$BRIDGE_PID" != "$BRIDGE_PID_OLD" ] && echo yes || echo no)"
    hb_i=0
    while [ "$hb_i" -lt 50 ] && pid_alive "$BRIDGE_PID_OLD"; do
      hb_i=$((hb_i + 1))
      sleep 0.1
    done
    check "restarting the console stopped the previous bridge process" "yes" \
      "$(pid_alive "$BRIDGE_PID_OLD" && echo no || echo yes)"
    api GET /api/toolhost
    if [ "$TOOLHOST_RUNNING" = "1" ]; then
      check "GET /api/toolhost after restart reports the managed toolhost running" "managed|running" \
        "$(api_field mode)|$(api_field status)"
      export TOOLHOST_NAME
      run_checks python3 "$TMP/assert.py" toolhost
    else
      check "GET /api/toolhost after restart reports stopped/failed when no toolhost runs" \
        "managed|stopped|managed|failed" \
        "$(api_field mode)|$(api_field status)"
    fi

    # `allow_shell` is false by default (tool-first session): the mock's `exec` action needs
    # the grant, otherwise the command is refused and never runs.
    STOP_BODY=$(printf '{"task":"run a long command while the human stops it","session":"%s","allow_shell":true}' "$SID_STOP")
    api POST /api/sessions "$STOP_BODY"
    check "POST /api/sessions (soft-stop session) answers 201" "201" "$API_CODE"
    if [ "$API_CODE" != "201" ]; then
      printf 'POST /api/sessions body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
      soft_stop_skip "the soft-stop session could not be created"
    else
      STOP_SESSION_CREATED=1
      AGENT_NAME="limes-$SID_STOP"
      GATEWAY_NAME="limes-$SID_STOP-gateway"
      TRACKED_CONTAINERS="$TRACKED_CONTAINERS $AGENT_NAME $GATEWAY_NAME"

      # Wait until the in-flight command writes its ready marker into the session dir. The
      # marker is written by the command itself (through $LIMES_SESSION_DIR), i.e. inside
      # the agent container, and read on the host from the shared state mount.
      ready=0
      ready_i=0
      while [ "$ready_i" -lt 300 ]; do
        if [ -e "$STATE/sessions/$SID_STOP/ready" ]; then ready=1; break; fi
        ready_i=$((ready_i + 1))
        sleep 0.1
      done
      if [ "$ready" != "1" ]; then
        print_session_diagnostics
        soft_stop_skip "the mock-LLM session never reached its running command (no ready marker within 30s)"
        # Tear this session down too, so `down` below runs with no session containers left.
        api DELETE "/api/sessions/$SID_STOP" || true
      else
        ok "the mock-LLM session reached its running command"
        api GET "/api/sessions/$SID_STOP"
        check "GET /api/sessions/<id> while running answers 200" "200" "$API_CODE"
        check "GET /api/sessions/<id> reports running=true" "true" "$(api_field running)"
        check "GET /api/sessions/<id> advertises capabilities.stop_command=true for a socket session" \
          "true" "$(api_field capabilities.stop_command)"

        api POST "/api/sessions/$SID_STOP/stop"
        check "POST /api/sessions/<id>/stop answers 200" "200" "$API_CODE"
        check "POST /api/sessions/<id>/stop reports ok" "true" "$(api_field ok)"

        stopped=0
        stopped_i=0
        while [ "$stopped_i" -lt 150 ]; do
          if [ -f "$STATE/sessions/$SID_STOP/exec.jsonl" ] && python3 - "$STATE/sessions/$SID_STOP/exec.jsonl" <<'PY'
import json
import sys
for line in open(sys.argv[1], encoding="utf-8"):
    try:
        row = json.loads(line)
    except Exception:
        continue
    if row.get("exit") == 130 and row.get("stopped_early") is True:
        sys.exit(0)
sys.exit(1)
PY
          then
            stopped=1
            break
          fi
          stopped_i=$((stopped_i + 1))
          sleep 0.1
        done
        if [ "$stopped" = "1" ]; then
          ok "the in-flight command stopped with exit 130 and stopped_early=true (exec.jsonl)"
        else
          bad "the in-flight command stopped with exit 130 and stopped_early=true (no matching exec.jsonl row within 15s)"
          print_session_diagnostics
        fi

        api DELETE "/api/sessions/$SID_STOP"
        check "DELETE /api/sessions/$SID_STOP answers 200" "200" "$API_CODE"
        if wait_gone "$AGENT_NAME" && wait_gone "$GATEWAY_NAME"; then
          ok "DELETE removed the soft-stop session's agent and gateway containers"
        else
          bad "DELETE removed the soft-stop session's agent and gateway containers"
        fi
      fi
    fi

    # The files phase shares this restarted mock-LLM console; it runs after soft stop so a
    # soft-stop problem cannot mask the file assertions (and vice versa).
    files_phase
    # Repo/Projects phase: same mock console, host git fixture under $STATE/git-fixtures.
    repo_phase
  fi
fi

if [ "$SOFT_STOP_SKIPPED" = "1" ]; then
  printf 'soft stop was not exercised in this environment (see the skip line above)\n'
fi
if [ "$FILES_SKIPPED" = "1" ] && [ "$FILES_RAN" = "0" ]; then
  printf 'files phase was not exercised in this environment (see the skip line above)\n'
fi

# ---------------------------------------------------------------- down -------------------
echo "== down: only the console container goes; the host bridge stops; state and sessions remain =="

# The bridge from the latest start is still running before `down`; record its pid/url so the
# stop is checked even when the mock-LLM phases were skipped.
DOWN_BRIDGE_STATE="$STATE/host-bridge.json"
DOWN_BRIDGE_PID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("pid",""))' "$DOWN_BRIDGE_STATE" 2>/dev/null || true)
DOWN_BRIDGE_URL=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("url",""))' "$DOWN_BRIDGE_STATE" 2>/dev/null || true)
check "the host bridge state file exists before down" "yes" "$([ -f "$DOWN_BRIDGE_STATE" ] && echo yes || echo no)"
check "the host bridge pid is alive before down" "yes" "$(pid_alive "$DOWN_BRIDGE_PID" && echo yes || echo no)"
check "the host bridge answers /health before down" "200" \
  "$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "$DOWN_BRIDGE_URL/health" 2>/dev/null || true)"

if run_logged "limes-console down" "$TMP/down.out" "$TMP/down.err" \
  "$CONSOLE_BIN" down --config-dir "$CONFIG"; then
  ok "limes-console down exits 0"
else
  bad "limes-console down exits 0"
  finish
fi
if wait_gone "$CONSOLE_NAME"; then
  ok "down removed the console container"
else
  bad "down removed the console container"
fi
if wait_gone "$TOOLHOST_NAME"; then
  ok "down removed the managed toolhost container (or none was running)"
else
  bad "down removed the managed toolhost container"
fi
# `down` stops the bridge recorded in <home>/host-bridge.json: pid gone, state removed, the
# loopback port no longer answering. The state root and sessions survive (asserted below).
down_i=0
while [ "$down_i" -lt 50 ] && pid_alive "$DOWN_BRIDGE_PID"; do
  down_i=$((down_i + 1))
  sleep 0.1
done
check "down stopped the host bridge process" "yes" "$(pid_alive "$DOWN_BRIDGE_PID" && echo no || echo yes)"
check "down removed the host bridge state file" "yes" "$([ ! -e "$DOWN_BRIDGE_STATE" ] && echo yes || echo no)"
DOWN_BRIDGE_HEALTH=$(curl -sS --max-time 2 -o /dev/null -w '%{http_code}' "$DOWN_BRIDGE_URL/health" 2>/dev/null || true)
check "the host bridge is unreachable after down" "000" "$DOWN_BRIDGE_HEALTH"
check "down left the state root in place" "yes" "$([ -d "$STATE" ] && echo yes || echo no)"
check "down left the control-plane database (console.db) in place" "yes" \
  "$([ -f "$STATE/console.db" ] && echo yes || echo no)"
export SID_DUMMY SID_STOP SID_FILES SID_LEGACY REFUSED_SID="$SID_REFUSED" ART_OUTPUT_ID PIN_ID \
  HUMAN_FILE_ID FILES_HUMAN_NOTE STOP_SESSION_CREATED FILES_CREATED \
  REPO_SID="$SID_REPO" REPO_NOOP_SID="$SID_REPO_NOOP" PROJECT_SID="$SID_PROJECT" \
  REPO_BARE_DIR REPO_URL REPO_SEED_COMMIT REPO_PUSH_COMMIT REPO_PROJECT_PUSH_COMMIT \
  REPO_SOURCE_ID PROJECT_SOURCE_ID PROJECT_ID PROJECT_KEEP_ID PROJECT_INSTRUCTIONS \
  GIT_TOKEN_SENTINEL REPO_CREATED PROJECT_CREATED REPO_BAD_SID="$SID_REPO_BAD"
run_checks python3 "$TMP/assert.py" db-down
check "down left the first session directory in place" "yes" \
  "$([ -d "$STATE/sessions/$SID_DUMMY" ] && echo yes || echo no)"
if [ "$STOP_SESSION_CREATED" = "1" ]; then
  check "down left the soft-stop session's session directory in place" "yes" \
    "$([ -d "$STATE/sessions/$SID_STOP" ] && echo yes || echo no)"
fi
if [ "$FILES_CREATED" = "1" ]; then
  check "down left the files session's seed, human file and artifact snapshots (files/<id>/artifacts/) in place" "yes" \
    "$([ -f "$STATE/workspaces/$SID_FILES/sources/notes.txt" ] &&
       [ -f "$STATE/workspaces/$SID_FILES/sources/docs/note.txt" ] &&
       [ -f "$STATE/human/$SID_FILES/files/human-note.txt" ] &&
       [ -f "$STATE/files/$SID_FILES/artifacts/$ART_OUTPUT_ID/outputs/report.md" ] &&
       [ -f "$STATE/files/$SID_FILES/artifacts/$PIN_ID/sources/docs/note.txt" ] &&
       [ ! -e "$STATE/files/$SID_FILES/artifacts/$ART_OUTPUT_ID/outputs/artifacts.json" ] &&
       [ ! -e "$STATE/files/$SID_FILES/sources.json" ] &&
       [ ! -e "$STATE/files/$SID_FILES/artifacts.json" ] && echo yes || echo no)"
fi
if [ "$REPO_CREATED" = "1" ]; then
  check "down left the repo session's seed with .git, the bare remote branches, project.md and the kept project row in place" "yes" \
    "$([ -f "$STATE/workspaces/$SID_REPO/README.md" ] &&
       [ -f "$STATE/workspaces/$SID_REPO/app.txt" ] &&
       [ -d "$STATE/workspaces/$SID_REPO/.git" ] &&
       [ -f "$STATE/workspaces/$SID_PROJECT/.git/HEAD" ] &&
       [ -f "$STATE/human/$SID_PROJECT/project.md" ] &&
       [ "$(git -C "$REPO_BARE_DIR" rev-parse --verify refs/heads/smoke-branch 2>/dev/null)" = "$REPO_PUSH_COMMIT" ] &&
       [ "$(git -C "$REPO_BARE_DIR" rev-parse --verify refs/heads/limes/$SID_PROJECT 2>/dev/null)" = "$REPO_PROJECT_PUSH_COMMIT" ] &&
       [ -d "$REPO_BARE_DIR" ] && echo yes || echo no)"
  check "down kept the git token file in the config dir (never under state) and out of the state tree" "yes" \
    "$([ -f "$CONFIG/git.token" ] && ! grep -r -q -F "$GIT_TOKEN_SENTINEL" "$STATE" 2>/dev/null && echo yes || echo no)"
fi
check "down left config.json + the secrets store in place and no provider.key" "yes" \
  "$([ -f "$CONFIG/config.json" ] && [ -d "$SECRETS_DIR" ] && [ ! -e "$CONFIG/provider.key" ] && echo yes || echo no)"

# The tokens are printed once and live only in the container environment: neither the
# first nor the second run's token may have been written under the state or config dir.
for printed in "$TOKEN_PHASE1" "$TOKEN"; do
  [ -n "$printed" ] || continue
  if grep -r -q -F "$printed" "$STATE" "$CONFIG" 2>/dev/null; then
    bad "a console token was persisted under the state/config directories"
  else
    ok "the console token is not persisted under state/config"
  fi
done

# `down` on an absent console is a no-op (the person may call it twice).
if run_logged "limes-console down (already absent)" "$TMP/down2.out" "$TMP/down2.err" \
  "$CONSOLE_BIN" down --config-dir "$CONFIG"; then
  ok "a second limes-console down is a no-op and exits 0"
else
  bad "a second limes-console down is a no-op and exits 0"
fi

# ---------------------------------------------------------------- serve: no bridge -------
# The explicit no-bridge case: a host-run `serve` without LIMES_HOST_BRIDGE_* keeps
# host_bridge:null (K8s/remote consoles do the same; local `start` is the only entry that
# starts a bridge). The launcher is `none`, so files is false as well.
echo "== serve without bridge env: /api/host reports host_bridge:null =="
NO_BRIDGE_TOKEN=serve-no-bridge-person-token
NO_BRIDGE_OUT=$TMP/serve-nobridge.out
env -u LIMES_HOST_BRIDGE_URL -u LIMES_HOST_BRIDGE_TOKEN \
  LIMES_CONSOLE_TOKEN="$NO_BRIDGE_TOKEN" LIMES_CONSOLE_LISTEN=127.0.0.1:0 \
  LIMES_LAUNCHER=none "$CONSOLE_BIN" serve >"$NO_BRIDGE_OUT" 2>"$TMP/serve-nobridge.err" &
SERVE_PID=$!
NO_BRIDGE_ADDR=""
nb_i=0
while [ "$nb_i" -lt 200 ]; do
  if grep -q 'listening on http://' "$NO_BRIDGE_OUT" 2>/dev/null; then
    NO_BRIDGE_ADDR=$(sed -n 's/.*listening on http:\/\///p' "$NO_BRIDGE_OUT" | head -1)
    break
  fi
  if ! pid_alive "$SERVE_PID"; then break; fi
  nb_i=$((nb_i + 1))
  sleep 0.05
done
if [ -n "$NO_BRIDGE_ADDR" ]; then
  NO_BRIDGE_BASE="http://$NO_BRIDGE_ADDR"
  ok "serve without bridge env starts on loopback"
  NB_NOAUTH=$(curl -sS --max-time 10 -o "$TMP/nobridge-noauth.json" -w '%{http_code}' "$NO_BRIDGE_BASE/api/host" 2>/dev/null || true)
  check "serve without bridge env: GET /api/host without a token answers 401" "401" "$NB_NOAUTH"
  NB_CODE=$(curl -sS --max-time 10 -o "$TMP/api.json" -w '%{http_code}' \
    -H "Authorization: Bearer $NO_BRIDGE_TOKEN" "$NO_BRIDGE_BASE/api/host" 2>/dev/null || true)
  check "serve without bridge env: GET /api/host answers 200" "200" "$NB_CODE"
  check "serve without bridge env: GET /api/host reports host_bridge:null" "null" "$(api_field host_bridge)"
  check "serve without bridge env: GET /api/host reports files:false (launcher none)" "false" "$(api_field files)"
  check "serve without bridge env: no host bridge state file is written" "yes" \
    "$([ ! -e "$STATE/host-bridge.json" ] && echo yes || echo no)"
  kill -TERM "$SERVE_PID" 2>/dev/null || true
  nb_i=0
  while [ "$nb_i" -lt 100 ] && pid_alive "$SERVE_PID"; do
    nb_i=$((nb_i + 1))
    sleep 0.05
  done
  wait "$SERVE_PID" 2>/dev/null || true
  SERVE_PID=""
else
  bad "serve without bridge env starts on loopback"
  cat "$TMP/serve-nobridge.err" 2>/dev/null >&2 || true
fi

finish
