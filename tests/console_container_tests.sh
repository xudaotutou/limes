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
#               state/config/socket/registry mounts and the socket-launcher environment
#   API         `GET /api/health` is public; `GET /api/tools` needs the printed token and
#               answers a tools array
#   session     `POST /api/sessions` launches an agent + gateway pair through the socket
#               launcher: deterministic names, session labels, shared network namespace,
#               agent env without the provider key, gateway lease env; `DELETE` removes both
#   soft stop   a running session driven by a mock LLM on the host: `POST /stop` answers
#               200 and the in-flight command's `exec.jsonl` row has exit 130 +
#               stopped_early (the socket launcher sends SIGUSR1 to the agent container's
#               PID 1). When the session network cannot reach the host mock, this phase is
#               reported as a skip unless CONSOLE_CONTAINER_TESTS_REQUIRE=1.
#   files       session file I/O (ADR 0031) on the socket launcher: `GET /api/host` reports
#               files:true; two-step uploads (a text file and a nested `docs/note.txt`);
#               a tool-first create with sources is refused (400, no containers, staging
#               kept); a shell session with both sources materializes the seed and the
#               host-only `files/<id>/sources.json`, launches with the seed at /work and
#               writable session/ephemeral dirs, and the mock LLM writes
#               `outputs/report.md`; after the run `GET /workspace`
#               shows the tree, `GET /diff` is a non-empty diff, `GET /artifacts` lazily
#               snapshots the output (download + text/plain preview), `POST .../artifacts`
#               pins `sources/docs/note.txt` (from:"pinned", idempotent), and a traversal
#               `?path=../../etc/passwd` is refused. It shares the mock-LLM setup with soft
#               stop and skips with it (REQUIRE=1 fails instead of skipping).
#   down        `down` removes only the console container; state, launch records and the
#               session directories remain, and a second `down` is a no-op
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
# Everything is a throwaway: temp LIMES_HOME + config dir with a dummy provider key, a free
# loopback port, a mock LLM and a TCP forwarder (so the session network can reach it on the
# host bridge gateway). A trap removes the containers, the mock/forwarder and the temp dir.

set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/tests/tmp.sh"
. "$ROOT/tests/ports.sh"

CONSOLE_BIN=${CONSOLE_BIN:-$ROOT/build/console/limes-console}
CONSOLE_IMAGE=${CONSOLE_IMAGE:-limes-console:dev}
SESSION_IMAGE=${SESSION_IMAGE:-limes:dev}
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
# container) could belong to the operator, and `start` replaces an owned one.
if docker container inspect "$CONSOLE_NAME" >/dev/null 2>&1; then
  skip "a container named $CONSOLE_NAME already exists; run 'limes-console down' or remove it, then rerun"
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
KEY_FILE=$TMP/provider-key.txt
REGISTRY=$TMP/mcp-registry.json
MOCK_REPLIES=$TMP/mock-replies.jsonl
AGENT_NAME=""
GATEWAY_NAME=""
TOKEN=""
URL=""
SID_DUMMY="smoke-dummy-$$"
SID_STOP="smoke-stop-$$"
SID_FILES="smoke-files-$$"
SID_REFUSED="smoke-refused-$$"
SOFT_STOP_SKIPPED=0
STOP_SESSION_CREATED=0
FILES_SKIPPED=0
FILES_RAN=0
FILES_CREATED=0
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
  fi
  if [ "$NET_EXISTED" = "0" ]; then
    docker network rm "$NETWORK" >/dev/null 2>&1 || true
  fi
  if [ -n "$TMP" ]; then remove_tmp "$TMP"; fi
  return 0
}
trap cleanup EXIT

mkdir -p "$STATE"
printf '%s\n' "$DUMMY_KEY" > "$KEY_FILE"
chmod 600 "$KEY_FILE"
# An empty operator registry exercises the optional MCP mount and keeps /api/tools valid.
printf '{"servers":[],"sessions":{}}\n' > "$REGISTRY"

STATE_REAL=$(readlink -f "$STATE")
REGISTRY_REAL=$(readlink -f "$REGISTRY")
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
        "LIMES_PROVIDER_KEY_FILE": "/config/provider.key",
        "LIMES_LAUNCHER_IMAGE": E("SESSION_IMAGE"),
        "LIMES_LAUNCHER_NETWORK": "limes-console-net",
        "LIMES_LAUNCHER_MCP_INTERNAL_URL": "http://limes-console:18991",
        "LIMES_AUDIT_FILE": "/state/audit/usage.jsonl",
        "LIMES_MCP_CONFIG_FILE": "/mcp/registry.json",
    })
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
    check_mount("console mount runtime socket read-only", c, "/run/runtime.sock", E("SOCKET_REAL"), False)
    check_mount("console mount MCP registry read-only", c, "/mcp/registry.json",
                E("REGISTRY_REAL"), False)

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
        "LIMES_MCP_CATALOG": "/state/mcp/catalog.json",
    })
    session_token = aenv.get("LIMES_MCP_SESSION_TOKEN", "")
    expect_true("agent env LIMES_MCP_SESSION_TOKEN is set", len(session_token) > 0, "missing")
    leaked = [k for k, v in aenv.items() if E("DUMMY_KEY") and E("DUMMY_KEY") in v]
    expect_true("agent env never contains the provider key", not leaked,
                "found in " + ",".join(leaked))
    for forbidden in ("LIMES_API_KEY", "LIMES_GATEWAY_KEY_FILE", "LIMES_PROVIDER_KEY",
                      "LIMES_PROVIDER_KEY_FILE"):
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
    """Host state + source API after a create-with-sources: seed, host-only
    files/<id>/sources.json, staging consumed, refusal before any container/seed,
    GET /sources and source downloads."""
    sid = E("FILES_SID")
    state = E("STATE_REAL")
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
    sources_json = read_json(state + "/files/" + sid + "/sources.json")
    if not isinstance(sources_json, dict):
        bad("files-created: files/<id>/sources.json is missing or unreadable")
    else:
        expect("files-created: sources.json version is 1", sources_json.get("version"), 1)
        expect("files-created: sources.json names the session", sources_json.get("session"), sid)
        expect("files-created: sources.json mode is files", sources_json.get("mode"), "files")
        entries = sources_json.get("sources") if isinstance(sources_json.get("sources"), list) else []
        expect("files-created: sources.json lists two sources", len(entries), 2)
        by_path = {s.get("path"): s for s in entries if isinstance(s, dict)}
        for rel, expected_bytes in (("sources/notes.txt", text), ("sources/docs/note.txt", nested)):
            entry = by_path.get(rel)
            if not isinstance(entry, dict):
                bad("files-created: sources.json has no entry for " + rel)
                continue
            expect_true("files-created: sources.json entry %s has a src_<24 hex> id" % rel,
                        id_ok(entry.get("id"), "src"), "id=%r" % (entry.get("id"),))
            expect("files-created: sources.json entry %s kind is upload" % rel, entry.get("kind"), "upload")
            expect("files-created: sources.json entry %s bytes match" % rel, entry.get("bytes"), len(expected_bytes))
            expect("files-created: sources.json entry %s sha256 matches" % rel, entry.get("sha256"), sha256_hex(expected_bytes))
            expect("files-created: sources.json entry %s original_name" % rel, entry.get("original_name"), rel[len("sources/"):])
            expect_true("files-created: sources.json entry %s has a title and created_at" % rel,
                        isinstance(entry.get("title"), str) and len(entry["title"]) > 0
                        and non_empty_created(entry.get("created_at")),
                        "title=%r created_at=%r" % (entry.get("title"), entry.get("created_at")))

    # The file facts are host-only: the console reads them under /state/files/<id>/ on its
    # own state volume, never from the session directory a session Pod can write.
    expect_true("files-created: sources.json is host-only under files/<id>/ (not under sessions/<id>/)",
                os.path.exists(state + "/files/" + sid + "/sources.json")
                and not os.path.exists(state + "/sessions/" + sid + "/sources.json"),
                "files=%r sessions=%r" % (os.path.exists(state + "/files/" + sid + "/sources.json"),
                                          os.path.exists(state + "/sessions/" + sid + "/sources.json")))

    # A successful create consumes the staging directories.
    for upload_var in ("UPLOAD_TEXT_ID", "UPLOAD_NESTED_ID"):
        uid = E(upload_var)
        if uid:
            expect_true("files-created: create consumed staging upload " + upload_var,
                        not os.path.exists(state + "/uploads/" + uid),
                        "still at " + state + "/uploads/" + uid)

    # Tool-first + sources: refused with an allow_shell explanation, before any container,
    # seed or sources.json.
    refused = read_json(E("FILES_REFUSED_JSON"))
    msg = refused.get("error") if isinstance(refused, dict) else None
    expect_true("files-created: the refused tool-first create explains allow_shell",
                isinstance(msg, str) and "allow_shell" in msg, "error=%r" % (msg,))
    refused_sid = E("REFUSED_SID")
    expect_true("files-created: the refused create left no workspace seed",
                not os.path.exists(state + "/workspaces/" + refused_sid),
                state + "/workspaces/" + refused_sid + " exists")
    expect_true("files-created: the refused create left no sources.json (files/<id>/ or sessions/<id>/)",
                not os.path.exists(state + "/files/" + refused_sid + "/sources.json")
                and not os.path.exists(state + "/sessions/" + refused_sid + "/sources.json"),
                state + "/files/" + refused_sid + "/sources.json or "
                + state + "/sessions/" + refused_sid + "/sources.json exists")
    for name in ("limes-" + refused_sid, "limes-" + refused_sid + "-gateway"):
        expect_true("files-created: the refused create started no container " + name,
                    inspect(name) is None, "container exists")

    # GET /sources: the same set as sources.json, no bytes.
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
            expect_true("files-created: GET /sources entry %s id matches sources.json" % rel,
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
    """After the mock-LLM run: workspace tree, diff, lazy outputs artifact, pin, previews,
    downloads and the traversal refusal, from the saved API bodies and host files."""
    sid = E("FILES_SID")
    state = E("STATE_REAL")
    report = read_bytes(state + "/ephemeral/" + sid + "/work/outputs/report.md")
    if not report:
        bad("files-finished: the agent's outputs/report.md is missing or empty in the working copy")
        report = b""
    else:
        expect_true("files-finished: the agent wrote outputs/report.md into the working copy",
                    b"smoke report" in report, "content=%r" % (report[:80],))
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
        for rel, expected in (("outputs/report.md", report), ("sources/notes.txt", text),
                              ("sources/docs/note.txt", nested)):
            entry = by_path.get(rel)
            if not isinstance(entry, dict):
                bad("files-finished: GET /workspace lists " + rel)
                continue
            expect("files-finished: GET /workspace entry %s is a file" % rel, entry.get("kind"), "file")
            expect("files-finished: GET /workspace entry %s bytes match" % rel, entry.get("bytes"), len(expected))
            expect_true("files-finished: GET /workspace entry %s has an mtime" % rel,
                        isinstance(entry.get("mtime"), int), "mtime=%r" % (entry.get("mtime"),))

    # Diff: non-empty text naming the new output.
    diff = read_bytes(E("FILES_DIFF_BIN")) or b""
    expect_true("files-finished: GET /diff is a non-empty diff naming outputs/report.md",
                len(diff) > 0 and b"outputs/report.md" in diff, "diff=%r" % (diff[:120],))
    expect("files-finished: GET /diff content-type is text/plain; charset=utf-8",
           read_headers(E("FILES_DIFF_HDR")).get("content-type"), "text/plain; charset=utf-8")

    # Lazy snapshot of outputs/.
    artifacts = read_json(E("FILES_ARTIFACTS_JSON"))
    if not isinstance(artifacts, dict):
        bad("files-finished: GET /artifacts body is missing or unreadable")
    else:
        expect("files-finished: GET /artifacts names the session", artifacts.get("session"), sid)
        items = artifacts.get("artifacts") if isinstance(artifacts.get("artifacts"), list) else []
        outputs = [a for a in items if isinstance(a, dict) and a.get("from") == "outputs"]
        expect("files-finished: GET /artifacts lazily snapshots exactly one outputs artifact", len(outputs), 1)
        output_artifact = outputs[0] if outputs else {}
        expect("files-finished: the outputs artifact path is outputs/report.md",
               output_artifact.get("path"), "outputs/report.md")
        expect("files-finished: the outputs artifact bytes match the report",
               output_artifact.get("bytes"), len(report))
        expect("files-finished: the outputs artifact sha256 matches the report",
               output_artifact.get("sha256"), sha256_hex(report))
        expect_true("files-finished: the outputs artifact id is art_<24 hex>",
                    id_ok(output_artifact.get("id"), "art"), "id=%r" % (output_artifact.get("id"),))
        expect("files-finished: the outputs artifact id is the one the shell downloaded",
               output_artifact.get("id"), E("ART_OUTPUT_ID"))
        expect_true("files-finished: the outputs artifact has a title and created_at",
                    isinstance(output_artifact.get("title"), str) and len(output_artifact["title"]) > 0
                    and non_empty_created(output_artifact.get("created_at")),
                    "title=%r created_at=%r" % (output_artifact.get("title"), output_artifact.get("created_at")))

    body = read_bytes(E("FILES_ARTIFACT_OUTPUT_BIN"))
    expect("files-finished: downloaded outputs/report.md artifact matches the report", body, report)
    headers_are("files-finished: output artifact download is an octet-stream attachment with nosniff",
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
        expect("files-finished: GET /artifacts after the pin lists both artifacts", len(items2), 2)
        pinned2 = [a for a in items2 if isinstance(a, dict) and a.get("from") == "pinned"]
        expect("files-finished: the pinned artifact appears in GET /artifacts with from=pinned", len(pinned2), 1)
        expect("files-finished: the pinned entry is the same artifact id",
               pinned2[0].get("id") if pinned2 else None, E("PIN_ID"))
        expect("files-finished: the outputs artifact survives the pin",
               len([a for a in items2 if isinstance(a, dict) and a.get("from") == "outputs"
                    and a.get("path") == "outputs/report.md"]), 1)

    # Artifact facts (metadata + snapshots) are host-only on the console's state volume,
    # not in the session directory a session Pod can write.
    facts_dir = state + "/files/" + sid
    out_aid = E("ART_OUTPUT_ID")
    snapshot_ok = bool(out_aid) and os.path.isfile(
        facts_dir + "/artifacts/" + out_aid + "/outputs/report.md")
    expect_true("files-finished: artifacts.json and snapshots are host-only under files/<id>/ (not under sessions/<id>/)",
                os.path.isfile(facts_dir + "/artifacts.json")
                and snapshot_ok
                and not os.path.exists(state + "/sessions/" + sid + "/artifacts.json")
                and not os.path.exists(state + "/sessions/" + sid + "/artifacts"),
                "files artifacts.json=%r snapshot=%r sessions facts=%r" % (
                    os.path.isfile(facts_dir + "/artifacts.json"), snapshot_ok,
                    (os.path.exists(state + "/sessions/" + sid + "/artifacts.json"),
                     os.path.exists(state + "/sessions/" + sid + "/artifacts"))))

    body = read_bytes(E("FILES_ARTIFACT_PIN_BIN"))
    expect("files-finished: downloaded pinned artifact matches sources/docs/note.txt", body, nested)
    headers_are("files-finished: pinned artifact download is an octet-stream attachment with nosniff",
                read_headers(E("FILES_ARTIFACT_PIN_HDR")), content_type="application/octet-stream",
                disposition="attachment", length=len(nested))

    body = read_bytes(E("FILES_PREVIEW_PIN_BIN"))
    expect("files-finished: pinned artifact preview returns the nested source bytes", body, nested)
    headers_are("files-finished: pinned text artifact preview is text/plain; charset=utf-8 inline with nosniff",
                read_headers(E("FILES_PREVIEW_PIN_HDR")), content_type="text/plain; charset=utf-8",
                disposition="inline", length=len(nested))

    # Traversal: a JSON error, never file contents.
    traversal = read_json(E("FILES_TRAVERSAL_JSON"))
    tr_msg = traversal.get("error") if isinstance(traversal, dict) else None
    expect_true("files-finished: the traversal refusal is a JSON error, not file contents",
                isinstance(tr_msg, str) and "root:x:" not in json.dumps(traversal),
                "body=%r" % (json.dumps(traversal)[:140],))

    if fails:
        sys.exit(1)


if sys.argv[1] == "console":
    console()
elif sys.argv[1] == "session":
    session()
elif sys.argv[1] == "files-created":
    files_created()
elif sys.argv[1] == "files-finished":
    files_finished()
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
    printf -- '--- host-only file facts (files/<id>/) ---\n' >&2
    find "$STATE/files/$SID_FILES" -maxdepth 3 2>/dev/null >&2 || true
    if [ -f "$STATE/files/$SID_FILES/sources.json" ]; then
      printf -- '--- sources.json ---\n' >&2
      cat "$STATE/files/$SID_FILES/sources.json" >&2 || true
    fi
    if [ -f "$STATE/files/$SID_FILES/artifacts.json" ]; then
      printf -- '--- artifacts.json ---\n' >&2
      cat "$STATE/files/$SID_FILES/artifacts.json" >&2 || true
    fi
  fi
}

# ---------------------------------------------------------------- files phase ------------
# ADR 0031 on the socket launcher: upload -> seed/sources -> shell session with a mock
# scripted run -> outputs artifact, pin, previews, traversal. Runs after soft stop on the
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

  echo "== files: uploads, sources, shell session, workspace, diff, artifacts =="

  # --- /api/host: file sources are available on the socket launcher ---
  api GET /api/host
  check "GET /api/host answers 200" "200" "$API_CODE"
  if [ "$API_CODE" != "200" ]; then
    printf 'GET /api/host body: %s\n' "$(head -c 500 "$TMP/api.json" 2>/dev/null || true)" >&2
    bad "GET /api/host reports files:true on the socket launcher"
    return 0
  fi
  check "GET /api/host reports files:true on the socket launcher" "true" "$(api_field files)"
  check "GET /api/host reports host_bridge:null (P0 has no host bridge)" "null" "$(api_field host_bridge)"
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
    UPLOAD_TEXT_ID UPLOAD_NESTED_ID \
    FILES_SOURCES_JSON="$TMP/files-sources.json" \
    FILES_SOURCE_TEXT_BIN="$TMP/files-source-text.bin" \
    FILES_SOURCE_TEXT_HDR="$TMP/files-source-text.hdr" \
    FILES_SOURCE_NESTED_BIN="$TMP/files-source-nested.bin" \
    FILES_SOURCE_NESTED_HDR="$TMP/files-source-nested.hdr" \
    FILES_REFUSED_JSON="$TMP/files-refused.json"
  run_checks python3 "$TMP/assert.py" files-created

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

  # --- workspace tree, diff, lazy artifact snapshot, pin, previews, traversal ---
  api GET "/api/sessions/$SID_FILES/workspace"
  cp "$TMP/api.json" "$TMP/files-tree.json" 2>/dev/null || true
  check "GET /api/sessions/<id>/workspace answers 200 after the run" "200" "$API_CODE"

  api_raw GET "/api/sessions/$SID_FILES/diff" "$TMP/files-diff.bin" -D "$TMP/files-diff.hdr"
  check "GET /api/sessions/<id>/diff answers 200" "200" "$API_CODE"

  ART_OUTPUT_ID=""
  api GET "/api/sessions/$SID_FILES/artifacts"
  cp "$TMP/api.json" "$TMP/files-artifacts.json" 2>/dev/null || true
  check "GET /api/sessions/<id>/artifacts answers 200 and snapshots outputs" "200" "$API_CODE"
  ART_OUTPUT_ID=$(artifact_id_for "$TMP/files-artifacts.json" outputs "outputs/report.md")
  check "GET .../artifacts lists outputs/report.md with from:outputs and an art_<24 hex> id" "yes" \
    "$(is_hex_id "$ART_OUTPUT_ID" art 24)"
  if [ "$(is_hex_id "$ART_OUTPUT_ID" art 24)" = "yes" ]; then
    api_raw GET "/api/sessions/$SID_FILES/artifacts/$ART_OUTPUT_ID" \
      "$TMP/files-artifact-output.bin" -D "$TMP/files-artifact-output.hdr"
    check "GET .../artifacts/<output-id> (download) answers 200" "200" "$API_CODE"
    api_raw GET "/api/sessions/$SID_FILES/artifacts/$ART_OUTPUT_ID/preview" \
      "$TMP/files-preview-output.bin" -D "$TMP/files-preview-output.hdr"
    check "GET .../artifacts/<output-id>/preview answers 200" "200" "$API_CODE"
  else
    bad "the outputs artifact download/preview was skipped (no artifact id)"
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
    FILES_ARTIFACT_PIN_BIN="$TMP/files-artifact-pin.bin" \
    FILES_ARTIFACT_PIN_HDR="$TMP/files-artifact-pin.hdr" \
    FILES_PREVIEW_PIN_BIN="$TMP/files-preview-pin.bin" \
    FILES_PREVIEW_PIN_HDR="$TMP/files-preview-pin.hdr" \
    FILES_TRAVERSAL_JSON="$TMP/files-traversal.json"
  run_checks python3 "$TMP/assert.py" files-finished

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
    --config-dir "$CONFIG" --listen "127.0.0.1:$PORT" --no-pull --key-file "$KEY_FILE" $SETUP_SET_ARGS; then
  bad "limes-console setup writes config.json and provider.key"
  finish
fi
ok "limes-console setup writes config.json and provider.key"
CONFIG_REAL=$(readlink -f "$CONFIG")
[ -f "$CONFIG/config.json" ] || { bad "setup wrote config.json"; finish; }
[ -f "$CONFIG/provider.key" ] || { bad "setup wrote provider.key"; finish; }
check "setup creates the config directory 0700" "700" \
  "$(stat -c %a "$CONFIG" 2>/dev/null || echo missing)"
check "setup writes provider.key 0600" "600" \
  "$(stat -c %a "$CONFIG/provider.key" 2>/dev/null || echo missing)"
if grep -q -F "$DUMMY_KEY" "$CONFIG/config.json" 2>/dev/null; then
  bad "config.json never contains the provider key"
else
  ok "config.json never contains the provider key"
fi

export LIMES_MCP_CONFIG_FILE="$REGISTRY"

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

export CONSOLE_NAME CONSOLE_IMAGE SESSION_IMAGE STATE_REAL CONFIG_REAL SOCKET_REAL REGISTRY_REAL
export CONSOLE_TOKEN="$TOKEN" HOST_PORT="$PORT" DUMMY_KEY EXPECTED_API_BASE=""
run_checks python3 "$TMP/assert.py" console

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
@key=write outputs/report.md and finish {"action":"exec","shell":"mkdir -p outputs && printf 'smoke report from the mock agent\\nline two\\n' > outputs/report.md","timeout_s":30}
@key=write outputs/report.md and finish {"action":"done","summary":"wrote outputs/report.md"}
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
    # Restart the owned console so it carries the provider base; start replaces it.
    if ! run_logged "limes-console start (mock LLM base)" "$TMP/start2.out" "$TMP/start2.err" \
      env LIMES_LAUNCHER_API_BASE="$API_BASE" LIMES_LAUNCHER_API_STYLE=openai \
      "$CONSOLE_BIN" start --detach --no-open --config-dir "$CONFIG"; then
      bad "start the console with LIMES_LAUNCHER_API_BASE (mock LLM)"
      finish
    fi
    if ! parse_start_output "$TMP/start2.out"; then
      bad "second start prints URL and Token lines (output: $(sed 's/[0-9a-fA-F]\{64\}/[redacted-64hex]/g' "$TMP/start2.out" | tr '\n' '|'))"
      finish
    fi
    URL=$START_URL
    TOKEN=$START_TOKEN
    export CONSOLE_TOKEN="$TOKEN" EXPECTED_API_BASE="$API_BASE"
    run_checks python3 "$TMP/assert.py" console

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
  fi
fi

if [ "$SOFT_STOP_SKIPPED" = "1" ]; then
  printf 'soft stop was not exercised in this environment (see the skip line above)\n'
fi
if [ "$FILES_SKIPPED" = "1" ] && [ "$FILES_RAN" = "0" ]; then
  printf 'files phase was not exercised in this environment (see the skip line above)\n'
fi

# ---------------------------------------------------------------- down -------------------
echo "== down: only the console container goes; state and sessions remain =="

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
check "down left the state root in place" "yes" "$([ -d "$STATE" ] && echo yes || echo no)"
check "down left the launch record in place" "yes" \
  "$([ -f "$STATE/launches.jsonl" ] && echo yes || echo no)"
if [ -f "$STATE/launches.jsonl" ]; then
  if grep -q -F "$SID_DUMMY" "$STATE/launches.jsonl"; then
    ok "launches.jsonl still records the deleted session"
  else
    bad "launches.jsonl still records the deleted session"
  fi
  if grep -q -F "$DUMMY_KEY" "$STATE/launches.jsonl"; then
    bad "launches.jsonl never contains the provider key"
  else
    ok "launches.jsonl never contains the provider key"
  fi
fi
check "down left the first session directory in place" "yes" \
  "$([ -d "$STATE/sessions/$SID_DUMMY" ] && echo yes || echo no)"
if [ "$STOP_SESSION_CREATED" = "1" ]; then
  check "down left the soft-stop session's session directory in place" "yes" \
    "$([ -d "$STATE/sessions/$SID_STOP" ] && echo yes || echo no)"
fi
if [ "$FILES_CREATED" = "1" ]; then
  check "down left the files session's seed and host-only file facts (files/<id>/ sources.json, artifacts.json, snapshots) in place" "yes" \
    "$([ -f "$STATE/workspaces/$SID_FILES/sources/notes.txt" ] &&
       [ -f "$STATE/workspaces/$SID_FILES/sources/docs/note.txt" ] &&
       [ -f "$STATE/files/$SID_FILES/sources.json" ] &&
       [ -f "$STATE/files/$SID_FILES/artifacts.json" ] &&
       [ -d "$STATE/files/$SID_FILES/artifacts" ] && echo yes || echo no)"
fi
check "down left config.json + provider.key in place" "yes" \
  "$([ -f "$CONFIG/config.json" ] && [ -f "$CONFIG/provider.key" ] && echo yes || echo no)"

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

# `down` on an absent console is a no-op (the operator may call it twice).
if run_logged "limes-console down (already absent)" "$TMP/down2.out" "$TMP/down2.err" \
  "$CONSOLE_BIN" down --config-dir "$CONFIG"; then
  ok "a second limes-console down is a no-op and exits 0"
else
  bad "a second limes-console down is a no-op and exits 0"
fi

finish
