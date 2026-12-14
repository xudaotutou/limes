#!/bin/sh
# OpenSandbox proof-of-concept for a target machine: prove the control plane can create a
# sandbox, run a command in it, move a file in and out, and delete it — with NO model
# provider key and NO Limes agent involved.
#
# Why this script exists: `deploy/opensandbox/compose.yaml` cannot be trusted on a host until
# the OpenSandbox API shape in this repository's docs has been exercised against the real
# release. This script is that narrow exercise: lifecycle (`POST/GET/DELETE /v1/sandboxes`),
# endpoint resolution, execd command execution (`POST /command`, foreground SSE) and execd
# file transfer (`POST /files/upload`, `GET /files/download`). Everything it starts is a
# throwaway container with a throwaway SQLite store, and it tears all of it down.
#
# What it does (in order):
#   1. detects a container runtime (podman or docker; Kiri serves the Docker Engine API, so
#      `docker context use kiri` first) and its unix socket;
#   2. starts `opensandbox/server:release-1.3.0` with a generated local API key, a config
#      that pins the Docker runtime to `network_mode = "bridge"` (never host) and publishes
#      execd ports on 127.0.0.1 only;
#   3. waits for `GET /health`;
#   4. prepares the session volume and creates a sandbox from a tiny pinned image
#      (`busybox:1.36` by default) with that volume mounted at /workdata. The default backend
#      is `pvc`: a Docker named volume named through the lifecycle `pvc.claimName` field —
#      the same contract the Kubernetes profile and the Limes agent Pod use. `OSB_VOLUME=host`
#      uses a host directory instead (the legacy host-path backend), `OSB_VOLUME=none` skips
#      the volume checks;
#   5. polls until it reports Running, resolves the execd endpoint on port 44772;
#   6. executes `printf OSB-OK` and asserts the streamed stdout contains OSB-OK and that the
#      command completed (no error event);
#   7. writes `OSB-VOLUME-OK` to /workdata/probe.txt through execd and downloads it back
#      through the files API — the volume is mounted and writable inside the sandbox;
#   8. uploads `OSB-FILE-OK` to /tmp/osb-poc.txt through the files API and downloads it back,
#      asserting the round trip;
#   9. deletes the sandbox, asserts the delete succeeded (no orphan left behind), then reads
#      the volume from a separate container and asserts the probe file is still there: the
#      named-volume data outlives the sandbox (the agent Pod depends on exactly this);
#  10. prints the versions/images this run used, so the deployment can pin them by digest.
#
# Usage (from anywhere; no repository build required):
#
#   sh scripts/opensandbox-poc.sh              # run it, tear down, exit 0 only if all passed
#   sh scripts/opensandbox-poc.sh --keep       # leave the server container for debugging
#   sh scripts/opensandbox-poc.sh --dry-run    # print the exact commands, change nothing
#   OSB_VOLUME=pvc sh scripts/opensandbox-poc.sh    # named volume (default; K8s contract)
#   OSB_VOLUME=host sh scripts/opensandbox-poc.sh   # host-directory volume (legacy backend)
#   OSB_VOLUME=none sh scripts/opensandbox-poc.sh   # skip the volume checks
#   LIMES_OSB_RUNTIME=podman sh scripts/opensandbox-poc.sh      # force the runtime
#   POC_PORT=18090 sh scripts/opensandbox-poc.sh                # control-plane port
#   OPENSANDBOX_SERVER_IMAGE=opensandbox/server@sha256:... sh scripts/opensandbox-poc.sh
#
# Exit status: 0 when every step passed, or when this machine cannot run the PoC (no
# podman/docker engine, no unix socket, no curl) — the skip is printed and nothing is left
# running. 1 on a real failure. No provider key is read or needed; the OPENSANDBOX_API_KEY
# generated here is a local control-plane key, never a model credential.
set -u

# ---- defaults and arguments ------------------------------------------------------------
SERVER_IMAGE=${OPENSANDBOX_SERVER_IMAGE:-opensandbox/server:release-1.3.0}
EXECD_IMAGE=${OPENSANDBOX_EXECD_IMAGE:-opensandbox/execd:release-1.3.0}
SANDBOX_IMAGE=${OPENSANDBOX_SANDBOX_IMAGE:-busybox:1.36}
PORT=${POC_PORT:-18090}
TIMEOUT_S=${POC_TIMEOUT:-180}
# Which volume backend the sandbox gets: pvc (Docker named volume, the K8s/PVC contract),
# host (a host directory, the legacy backend) or none (skip the volume checks).
VOLUME_MODE=${OSB_VOLUME:-pvc}
KEEP=0
DRY_RUN=0
RUN_ID=$$
SERVER_NAME="limes-osb-poc-server-$$"
STATE_VOLUME="limes-osb-poc-state-$$"
DATA_VOLUME="limes-osb-poc-data-$$"
HOST_VOL_DIR=
TMP_DIR=
SERVER_STARTED=0
SANDBOX_ID=
PASSED=0
FAILED=0
RUNTIME=
SOCK=
KEY=
HDR_CONF=

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s ==\n' "$*"; }
ok() { PASSED=$((PASSED + 1)); printf 'ok:   %s\n' "$*"; }
fail() { FAILED=$((FAILED + 1)); printf 'FAIL: %s\n' "$*" >&2; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
# Every runtime/HTTP command goes through this, so the transcript is the exact command list.
crun() { printf '+ %s\n' "$*"; "$@"; }
curl_out() { printf '+ curl %s\n' "$*"; }

usage() {
  sed -n 's/^# \{0,1\}//p' "$0" | sed -n '/^Usage (from anywhere/,/^Exit status:/p' | sed '$d'
}

while [ "$#" -gt 0 ]; do
  case $1 in
    --keep) KEEP=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h | --help) usage; exit 0 ;;
    *) printf 'unknown argument: %s (try --help)\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

case $VOLUME_MODE in
  pvc | host | none) ;;
  *)
    printf 'OSB_VOLUME must be pvc, host or none (got %s)\n' "$VOLUME_MODE" >&2
    exit 2
    ;;
esac

# ---- runtime detection -----------------------------------------------------------------
detect_runtime() {
  candidate=${LIMES_OSB_RUNTIME:-}
  if [ -z "$candidate" ]; then
    for c in podman docker; do
      if command -v "$c" >/dev/null 2>&1; then candidate=$c; break; fi
    done
  fi
  if [ -z "$candidate" ]; then
    return 1
  fi
  command -v "$candidate" >/dev/null 2>&1 || return 1
  RUNTIME=$candidate
  return 0
}

detect_socket() {
  # An explicit DOCKER_HOST wins, for all runtimes (podman honours it too).
  if [ -n "${DOCKER_HOST:-}" ]; then
    case $DOCKER_HOST in
      unix://*) SOCK=${DOCKER_HOST#unix://} ;;
      *) return 1 ;;
    esac
    [ -S "$SOCK" ] && return 0
    return 1
  fi
  case $RUNTIME in
    docker) SOCK=/var/run/docker.sock ;;
    podman)
      # Ask podman where its service socket is; fall back to the usual locations.
      SOCK=$("$RUNTIME" info --format '{{.Host.RemoteSocket.Path}}' 2>/dev/null || true)
      if [ -z "$SOCK" ] || [ ! -S "$SOCK" ]; then
        for c in "/run/podman/podman.sock" \
                 "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock" \
                 "/run/user/$(id -u)/podman/podman.sock"; do
          if [ -S "$c" ]; then SOCK=$c; break; fi
        done
      fi
      ;;
  esac
  [ -n "$SOCK" ] && [ -S "$SOCK" ]
}

# ---- no runtime at all: skip, but say what this machine would need ----------------------
if [ "$DRY_RUN" = 0 ]; then
  if ! detect_runtime; then
    say "skip OpenSandbox PoC: no podman or docker CLI on PATH."
    say "  podman:  install podman (rootless is the documented single-host mode)."
    say "  docker:  install Docker Engine, or Kiri and run 'docker context use kiri'."
    if command -v kubectl >/dev/null 2>&1; then
      say "  kubectl is present, but a cluster PoC needs the OpenSandbox server installed"
      say "  first (CRDs + controller + server; see deploy/opensandbox/kubernetes.yaml and"
      say "  the upstream Helm order base -> opensandbox-controller -> ingress-gateway ->"
      say "  opensandbox-server). This script does not install cluster components."
    fi
    say "Nothing was started and nothing was changed."
    exit 0
  fi
else
  if detect_runtime; then
    detect_socket || SOCK=${DOCKER_HOST:-/var/run/docker.sock}
  else
    RUNTIME=${LIMES_OSB_RUNTIME:-podman-or-docker}
    SOCK=${DOCKER_HOST:-/var/run/docker.sock}
  fi
fi

# ---- prerequisites ---------------------------------------------------------------------
for tool in curl mktemp; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done
if [ -z "$KEY" ]; then
  if command -v openssl >/dev/null 2>&1; then
    KEY=$(openssl rand -hex 32)
  else
    KEY=$(od -An -N32 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  fi
fi
[ -n "$KEY" ] || die "could not generate a local API key (need openssl or /dev/urandom)"

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/limes-osb-poc.XXXXXX") || die "mktemp failed"
CONFIG_FILE=$TMP_DIR/config.toml
PAYLOAD_FILE=$TMP_DIR/payload.txt
STREAM_FILE=$TMP_DIR/stream.txt
VOLUME_STREAM_FILE=$TMP_DIR/volume-stream.txt
# The host-directory backend's directory (OSB_VOLUME=host); it lives inside the temp dir so
# teardown removes it and the server can bind it at the same path.
HOST_VOL_DIR=$TMP_DIR/hostvol
HDR_CONF=$TMP_DIR/execd-headers.conf
: >"$HDR_CONF"
printf 'OSB-FILE-OK\n' >"$PAYLOAD_FILE"

# ---- the exact commands, for a machine that cannot run them ----------------------------
if [ "$DRY_RUN" = 1 ]; then
  step "dry run: the commands this PoC would run"
  say "# runtime: $RUNTIME, socket: $SOCK, control plane: 127.0.0.1:$PORT"
  say "# volume backend: $VOLUME_MODE (OSB_VOLUME=pvc|host|none)"
  say "$RUNTIME run -d --name $SERVER_NAME --network host \\
  -e SANDBOX_CONFIG_PATH=/etc/opensandbox/config.toml \\
  -e OPENSANDBOX_SERVER_API_KEY='<local random key>' \\
  -v <tmp>/config.toml:/etc/opensandbox/config.toml:ro \\
  -v $SOCK:/var/run/docker.sock \\
  -v $STATE_VOLUME:/root/.opensandbox \\"
  case $VOLUME_MODE in
    host) say "  -v $HOST_VOL_DIR:$HOST_VOL_DIR \\" ;;
  esac
  say "  $SERVER_IMAGE"
  say "curl -fsS http://127.0.0.1:$PORT/health   # poll until ready"
  case $VOLUME_MODE in
    pvc)
      say "$RUNTIME volume create $DATA_VOLUME"
      say "  # create body: \"volumes\":[{\"name\":\"workdata\",\"pvc\":{\"claimName\":\"$DATA_VOLUME\",\"createIfNotExists\":false},\"mountPath\":\"/workdata\"}]"
      ;;
    host)
      say "mkdir -p $HOST_VOL_DIR   # the only allowlisted host prefix in the generated config"
      say "  # create body: \"volumes\":[{\"name\":\"workdata\",\"host\":{\"path\":\"$HOST_VOL_DIR\"},\"mountPath\":\"/workdata\"}]"
      ;;
    none) say "# no volume: the volume write/read/persistence checks are skipped" ;;
  esac
  say "curl -fsS -X POST http://127.0.0.1:$PORT/v1/sandboxes -H 'OPEN-SANDBOX-API-KEY: <key>' \\"
  say "  -H 'Content-Type: application/json' -d '{\"image\":{\"uri\":\"$SANDBOX_IMAGE\"},...}'"
  say "curl -fsS http://127.0.0.1:$PORT/v1/sandboxes/<id>/endpoints/44772   # execd URL"
  say "curl -N -X POST <execd>/command -d '{\"command\":\"printf OSB-OK\",...}'   # SSE"
  case $VOLUME_MODE in
    pvc | host)
      say "curl -N -X POST <execd>/command -d '{\"command\":\"printf OSB-VOLUME-OK > /workdata/probe.txt\",...}'"
      say "curl -fsS '<execd>/files/download?path=/workdata/probe.txt'   # assert OSB-VOLUME-OK"
      ;;
  esac
  say "curl -fsS -X POST <execd>/files/upload -F 'metadata={\"path\":\"/tmp/osb-poc.txt\",...}' -F file=@payload"
  say "curl -fsS '<execd>/files/download?path=/tmp/osb-poc.txt'   # assert OSB-FILE-OK"
  say "curl -fsS -X DELETE http://127.0.0.1:$PORT/v1/sandboxes/<id>"
  case $VOLUME_MODE in
    pvc) say "$RUNTIME run --rm -v $DATA_VOLUME:/vol $SANDBOX_IMAGE cat /vol/probe.txt   # outlives the sandbox" ;;
    host) say "$RUNTIME run --rm -v $HOST_VOL_DIR:/vol $SANDBOX_IMAGE cat /vol/probe.txt" ;;
  esac
  say "$RUNTIME rm -f $SERVER_NAME && $RUNTIME volume rm -f $STATE_VOLUME"
  case $VOLUME_MODE in
    pvc) say "$RUNTIME volume rm -f $DATA_VOLUME" ;;
  esac
  say ""
  say "No provider key is read. Nothing was started or changed."
  rm -rf "$TMP_DIR"
  exit 0
fi

# ---- cleanup ---------------------------------------------------------------------------
cleanup() {
  status=$?
  trap - EXIT INT TERM
  step "teardown"
  if [ -n "$SANDBOX_ID" ]; then
    if curl -fsS -X DELETE -H "OPEN-SANDBOX-API-KEY: $KEY" \
      "http://127.0.0.1:$PORT/v1/sandboxes/$SANDBOX_ID" >/dev/null 2>&1; then
      say "sandbox ${SANDBOX_ID}: deleted"
    else
      say "warning: could not DELETE sandbox ${SANDBOX_ID} (server already gone?);"
      say "         if it persists, remove it with: $RUNTIME ps -a | grep $SANDBOX_ID"
    fi
    SANDBOX_ID=
  fi
  if [ "$SERVER_STARTED" = 1 ]; then
    if [ "$KEEP" = 1 ]; then
      say "--keep: $SERVER_NAME is still running."
      say "  inspect: $RUNTIME logs $SERVER_NAME"
      say "  remove:  $RUNTIME rm -f $SERVER_NAME && $RUNTIME volume rm -f $STATE_VOLUME"
      say "  state:   $STATE_VOLUME"
      if [ "$VOLUME_MODE" = pvc ]; then
        say "  data:    $DATA_VOLUME (the sandbox volume; the probe file is in it)"
        say "  remove:  $RUNTIME volume rm -f $DATA_VOLUME"
      fi
    else
      crun "$RUNTIME" rm -f "$SERVER_NAME" >/dev/null 2>&1 || true
      crun "$RUNTIME" volume rm -f "$STATE_VOLUME" >/dev/null 2>&1 || true
      say "removed $SERVER_NAME and volume $STATE_VOLUME"
      if [ "$VOLUME_MODE" = pvc ]; then
        crun "$RUNTIME" volume rm -f "$DATA_VOLUME" >/dev/null 2>&1 || true
        say "removed volume $DATA_VOLUME (the sandbox volume)"
      fi
    fi
  fi
  [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
  if [ "$FAILED" -gt 0 ]; then
    say "result: FAILED ($FAILED failing step(s), $PASSED passed)"
    exit 1
  fi
  say "result: ok ($PASSED checks passed)"
  exit "$status"
}
trap cleanup EXIT INT TERM

# ---- small JSON helpers ----------------------------------------------------------------
# python3 is present on virtually every machine with a container runtime; the fallbacks keep
# the script usable without it (they only look for one field at a time).
json_field() {
  body=$1
  expr=$2
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$body" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
cur = data
for part in sys.argv[1].split("."):
    if not isinstance(cur, dict) or part not in cur:
        sys.exit(1)
    cur = cur[part]
print(cur)
' "$expr"
    return $?
  fi
  case $expr in
    status.state) printf '%s' "$body" | grep -o '"state"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/' ;;
    id) printf '%s' "$body" | grep -o '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/' ;;
    endpoint) printf '%s' "$body" | grep -o '"endpoint"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/' ;;
    *) return 1 ;;
  esac
}

# execd endpoint responses may carry required headers (X-EXECD-ACCESS-TOKEN when configured).
# Translate a JSON headers object into a curl config file, so every later curl can use it.
write_execd_headers() {
  body=$1
  : >"$HDR_CONF"
  command -v python3 >/dev/null 2>&1 || return 0
  printf '%s' "$body" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
headers = data.get("headers") or {}
with open(sys.argv[1], "w") as fh:
    for name, value in headers.items():
        fh.write("header = \"%s: %s\"\n" % (name, str(value).replace("\\", "\\\\").replace("\"", "\\\"")))
' "$HDR_CONF"
}

http_port_open() {
  curl -fsS --max-time 2 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1
}

# The server must be reachable before anything else; the loop also notices a dead container.
wait_for_health() {
  deadline=$(( $(date +%s) + TIMEOUT_S ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if http_port_open; then return 0; fi
    running=$("$RUNTIME" inspect -f '{{.State.Running}}' "$SERVER_NAME" 2>/dev/null || true)
    if [ "$running" = "false" ]; then
      say "---- opensandbox-server logs (tail) ----"
      "$RUNTIME" logs --tail 60 "$SERVER_NAME" 2>&1 || true
      return 1
    fi
    sleep 1
  done
  return 1
}

wait_for_running_state() {
  id=$1
  deadline=$(( $(date +%s) + TIMEOUT_S ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    body=$(curl -fsS --max-time 10 -H "OPEN-SANDBOX-API-KEY: $KEY" \
      "http://127.0.0.1:$PORT/v1/sandboxes/$id" 2>/dev/null || true)
    state=$(json_field "$body" "status.state" 2>/dev/null || true)
    case $state in
      Running) return 0 ;;
      Failed | Terminated)
        say "sandbox state: $state"
        printf '%s\n' "$body"
        return 1
        ;;
    esac
    sleep 2
  done
  return 1
}

# ---- 0. what this machine is -----------------------------------------------------------
step "runtime and versions"
"$RUNTIME" info >/dev/null 2>&1 || {
  say "skip OpenSandbox PoC: the '$RUNTIME' CLI is present but its engine does not answer."
  say "  ('$RUNTIME info' failed — start the daemon/VM or check DOCKER_HOST.)"
  say "Nothing was started and nothing was changed."
  trap - EXIT INT TERM
  rm -rf "$TMP_DIR"
  exit 0
}
if ! detect_socket; then
  say "skip OpenSandbox PoC: no unix socket for '$RUNTIME' was found."
  say "  docker: /var/run/docker.sock (or DOCKER_HOST=unix://...)."
  say "  podman: 'podman info --format {{.Host.RemoteSocket.Path}}' must name a socket."
  say "Nothing was started and nothing was changed."
  exit 0
fi
say "runtime:   $RUNTIME ($("$RUNTIME" --version 2>/dev/null | head -1))"
say "socket:    $SOCK"
if [ "$RUNTIME" = docker ] && "$RUNTIME" context show >/dev/null 2>&1; then
  say "context:   $("$RUNTIME" context show 2>/dev/null)"
fi
say "server:    $SERVER_IMAGE"
say "execd:     $EXECD_IMAGE"
say "sandbox:   $SANDBOX_IMAGE"
say "volume:    $VOLUME_MODE (OSB_VOLUME=pvc|host|none)"
say "port:      127.0.0.1:$PORT (loopback only)"

# ---- 1. config, the shape being proven -------------------------------------------------
# A deliberately minimal Docker-runtime profile: bridge network (never host), execd ports
# published on loopback only, sqlite store in a throwaway volume. In host mode the one host
# directory is the only allowlisted prefix; in pvc mode the allowlist stays empty (named
# volumes do not consult it).
ALLOWED_HOST_PATHS=
if [ "$VOLUME_MODE" = host ]; then
  ALLOWED_HOST_PATHS="\"$HOST_VOL_DIR\""
fi
cat >"$CONFIG_FILE" <<EOF
# Generated by scripts/opensandbox-poc.sh — throwaway, deleted with the run.
[server]
host = "127.0.0.1"
port = $PORT
eip = "127.0.0.1"
max_sandbox_timeout_seconds = 900

[proxy]
resolve_internal = false

[log]
level = "INFO"

[runtime]
type = "docker"
execd_image = "$EXECD_IMAGE"

[docker]
# Never "host": the sandbox must have its own network namespace.
network_mode = "bridge"
# The server itself runs with --network host, so 127.0.0.1 is where host-mapped ports are.
publish_host = "127.0.0.1"
port_range_min = 41000
port_range_max = 42000
no_new_privileges = true

[storage]
allowed_host_paths = [$ALLOWED_HOST_PATHS]

[store]
type = "sqlite"
path = "/root/.opensandbox/opensandbox.db"

[ingress]
mode = "direct"
EOF
say "config:    $CONFIG_FILE"

# ---- 2. start the control plane --------------------------------------------------------
step "start opensandbox-server"
crun "$RUNTIME" pull -q "$SERVER_IMAGE" >/dev/null 2>&1 || say "note: pull of $SERVER_IMAGE failed; trying to run a local copy"
crun "$RUNTIME" pull -q "$EXECD_IMAGE" >/dev/null 2>&1 || say "note: pull of $EXECD_IMAGE failed; trying to run a local copy"
crun "$RUNTIME" pull -q "$SANDBOX_IMAGE" >/dev/null 2>&1 || say "note: pull of $SANDBOX_IMAGE failed; trying to run a local copy"
crun "$RUNTIME" volume create "$STATE_VOLUME" >/dev/null || die "volume create failed"
# The session volume: named volume (pvc) or host directory (host). In pvc mode it must exist
# before the create request carries `createIfNotExists: false`; in host mode the server needs
# the directory bind-mounted at the same path to validate/mount it.
SERVER_EXTRA_MOUNT=
case $VOLUME_MODE in
  pvc) crun "$RUNTIME" volume create "$DATA_VOLUME" >/dev/null || die "volume create of $DATA_VOLUME failed" ;;
  host)
    mkdir -p "$HOST_VOL_DIR" || die "could not create $HOST_VOL_DIR"
    SERVER_EXTRA_MOUNT="-v $HOST_VOL_DIR:$HOST_VOL_DIR"
    ;;
esac
SERVER_STARTED=1
# shellcheck disable=SC2086  # SERVER_EXTRA_MOUNT is intentionally word-split into two args
crun "$RUNTIME" run -d --name "$SERVER_NAME" --network host \
  --security-opt no-new-privileges:true \
  -e SANDBOX_CONFIG_PATH=/etc/opensandbox/config.toml \
  -e OPENSANDBOX_SERVER_API_KEY="$KEY" \
  -v "$CONFIG_FILE":/etc/opensandbox/config.toml:ro \
  -v "$SOCK":/var/run/docker.sock \
  -v "$STATE_VOLUME":/root/.opensandbox \
  $SERVER_EXTRA_MOUNT \
  "$SERVER_IMAGE" >/dev/null || die "could not start $SERVER_NAME"

deadline_note="up to ${TIMEOUT_S}s"
say "waiting for http://127.0.0.1:$PORT/health ($deadline_note)"
if ! wait_for_health; then
  die "opensandbox-server did not become healthy (see its logs above)"
fi
ok "lifecycle server answered GET /health"

# ---- 3. create a sandbox ---------------------------------------------------------------
step "create a sandbox from $SANDBOX_IMAGE (volume backend: $VOLUME_MODE)"
# The volume is the part of the contract that matters on Kubernetes: a `pvc` backend names a
# platform-managed volume (a Docker named volume here, a PVC there) and mounts it at
# mountPath; `host` is the legacy same-path bind mount; `none` omits it. The name is the
# client-fixed DNS label `workdata`; only the backend fields vary.
VOLUME_BODY=
case $VOLUME_MODE in
  pvc)
    VOLUME_BODY=$(printf ',\n "volumes":[{"name":"workdata","pvc":{"claimName":"%s","createIfNotExists":false},"mountPath":"/workdata"}]' "$DATA_VOLUME")
    ;;
  host)
    VOLUME_BODY=$(printf ',\n "volumes":[{"name":"workdata","host":{"path":"%s"},"mountPath":"/workdata"}]' "$HOST_VOL_DIR")
    ;;
  none) ;;
esac
CREATE_BODY=$(cat <<EOF
{"image":{"uri":"$SANDBOX_IMAGE"},
 "entrypoint":["tail","-f","/dev/null"]$VOLUME_BODY,
 "resourceLimits":{"cpu":"500m","memory":"512Mi"},
 "timeout":900,
 "metadata":{"name":"limes-osb-poc"}}
EOF
)
CREATE_FILE=$TMP_DIR/create.json
printf '%s\n' "$CREATE_BODY" >"$CREATE_FILE"
say "create body: $CREATE_FILE"
case $VOLUME_MODE in
  pvc) say "  volume: workdata -> pvc $DATA_VOLUME at /workdata (createIfNotExists=false)" ;;
  host) say "  volume: workdata -> host $HOST_VOL_DIR at /workdata" ;;
  none) say "  volume: none (volume checks skipped)" ;;
esac
curl_out "POST /v1/sandboxes"
CREATE_RAW=$(curl -sS --max-time 30 -w '\n%{http_code}' -X POST \
  -H "OPEN-SANDBOX-API-KEY: $KEY" -H 'Content-Type: application/json' \
  --data-binary "@$CREATE_FILE" "http://127.0.0.1:$PORT/v1/sandboxes" 2>&1) ||
  die "POST /v1/sandboxes failed (transport)"
CREATE_CODE=$(printf '%s\n' "$CREATE_RAW" | tail -n 1)
CREATE_RESP=$(printf '%s\n' "$CREATE_RAW" | sed '$d')
case $CREATE_CODE in
  2*) ;;
  *)
    say "HTTP $CREATE_CODE from POST /v1/sandboxes:"
    printf '%s\n' "$CREATE_RESP" | head -c 2000
    die "create request was rejected"
    ;;
esac
SANDBOX_ID=$(json_field "$CREATE_RESP" "id" 2>/dev/null || true)
if [ -z "$SANDBOX_ID" ]; then
  printf '%s\n' "$CREATE_RESP"
  # Some releases wrap the object; try the common envelope keys once.
  SANDBOX_ID=$(printf '%s' "$CREATE_RESP" | sed -n 's/.*"sandboxId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
fi
[ -n "$SANDBOX_ID" ] || die "create response did not contain a sandbox id"
say "sandbox id: $SANDBOX_ID"
ok "POST /v1/sandboxes returned an id"

step "poll GET /v1/sandboxes/{id} until Running"
if ! wait_for_running_state "$SANDBOX_ID"; then
  die "sandbox $SANDBOX_ID never reached state Running"
fi
ok "sandbox reported state Running"

# ---- 4. resolve execd and run a command -----------------------------------------------
step "resolve the execd endpoint on port 44772"
EP_RAW=$(curl -sS --max-time 15 -w '\n%{http_code}' -H "OPEN-SANDBOX-API-KEY: $KEY" \
  "http://127.0.0.1:$PORT/v1/sandboxes/$SANDBOX_ID/endpoints/44772") ||
  die "GET endpoints/44772 failed (transport)"
EP_CODE=$(printf '%s\n' "$EP_RAW" | tail -n 1)
EP_RESP=$(printf '%s\n' "$EP_RAW" | sed '$d')
case $EP_CODE in
  2*) ;;
  *)
    say "HTTP $EP_CODE from GET endpoints/44772:"
    printf '%s\n' "$EP_RESP" | head -c 2000
    die "endpoint resolution failed"
    ;;
esac
EXECD=$(json_field "$EP_RESP" "endpoint" 2>/dev/null || true)
[ -n "$EXECD" ] || die "endpoint response did not contain an endpoint"
case $EXECD in
  http://* | https://*) ;;
  *) EXECD="http://$EXECD" ;;
esac
write_execd_headers "$EP_RESP"
# The Docker runtime returns `host:port/proxy/44772`; requests are appended to that prefix.
say "execd:     $EXECD"
ok "endpoint resolved"

step "exec 'printf OSB-OK' through execd (foreground SSE)"
curl_out "POST <execd>/command"
: >"$STREAM_FILE"
curl -sS -N --max-time 60 --config "$HDR_CONF" \
  -H "OPEN-SANDBOX-API-KEY: $KEY" -H 'Content-Type: application/json' \
  -d '{"command":"printf OSB-OK","timeout":30000,"background":false}' \
  "$EXECD/command" >"$STREAM_FILE" 2>"$TMP_DIR/exec.err" || true
if grep -q 'OSB-OK' "$STREAM_FILE"; then
  ok "command output contains OSB-OK"
else
  say "---- last SSE lines ----"
  tail -n 20 "$STREAM_FILE" 2>/dev/null || true
  tail -n 5 "$TMP_DIR/exec.err" 2>/dev/null || true
  fail "command output did not contain OSB-OK"
fi
if grep -q '"type":"error"' "$STREAM_FILE"; then
  say "---- error event ----"
  grep -o '"type":"error".*' "$STREAM_FILE" | head -1 || true
  fail "execd reported an error event for the command"
elif grep -q '"type":"execution_complete"' "$STREAM_FILE"; then
  ok "command reported execution_complete"
else
  fail "no execution_complete event in the SSE stream"
fi

# ---- 5. file round-trip through the files API -----------------------------------------
step "upload a file, download it back, compare"
UP_RESP=$(curl -sS --max-time 30 --config "$HDR_CONF" \
  -H "OPEN-SANDBOX-API-KEY: $KEY" \
  -F 'metadata={"path":"/tmp/osb-poc.txt","mode":644};type=application/json' \
  -F "file=@$PAYLOAD_FILE" \
  "$EXECD/files/upload" 2>&1) || true
printf '%s' "$UP_RESP" >"$TMP_DIR/upload.out"
curl_out "POST <execd>/files/upload"
DOWNLOADED=$(curl -sS --max-time 30 --config "$HDR_CONF" \
  -H "OPEN-SANDBOX-API-KEY: $KEY" \
  "$EXECD/files/download?path=/tmp/osb-poc.txt" 2>"$TMP_DIR/download.err" || true)
if printf '%s' "$DOWNLOADED" | grep -q 'OSB-FILE-OK'; then
  ok "uploaded file read back through /files/download"
else
  say "---- upload response ----"
  printf '%s\n' "$UP_RESP" | head -c 2000 || true
  say "---- download ----"
  printf '%s\n' "$DOWNLOADED" | head -c 2000 || true
  tail -n 5 "$TMP_DIR/download.err" 2>/dev/null || true
  fail "file round-trip did not return OSB-FILE-OK"
fi

# ---- 6. the volume contract: write inside the sandbox, read it back --------------------
# This is the check the Kubernetes profile depends on: the sandbox mounts a platform-managed
# volume (`pvc`) at a fixed absolute path, and the same volume is visible to the agent Pod.
# Writing through execd proves the mount exists and is writable; downloading through the
# files API proves the bytes landed where the mount says.
if [ "$VOLUME_MODE" = none ]; then
  step "volume contract: skipped (OSB_VOLUME=none)"
  say "no volume was requested; the sandbox writes only its own filesystem"
else
  step "volume contract ($VOLUME_MODE): write /workdata/probe.txt through execd"
  : >"$VOLUME_STREAM_FILE"
  curl_out "POST <execd>/command (write to the mounted volume)"
  curl -sS -N --max-time 60 --config "$HDR_CONF" \
    -H "OPEN-SANDBOX-API-KEY: $KEY" -H 'Content-Type: application/json' \
    -d '{"command":"printf OSB-VOLUME-OK > /workdata/probe.txt","timeout":30000,"background":false}' \
    "$EXECD/command" >"$VOLUME_STREAM_FILE" 2>"$TMP_DIR/volume.err" || true
  if grep -q '"type":"execution_complete"' "$VOLUME_STREAM_FILE" &&
    ! grep -q '"type":"error"' "$VOLUME_STREAM_FILE"; then
    ok "command wrote to the mounted volume (execution_complete, no error event)"
  else
    say "---- last SSE lines ----"
    tail -n 20 "$VOLUME_STREAM_FILE" 2>/dev/null || true
    tail -n 5 "$TMP_DIR/volume.err" 2>/dev/null || true
    fail "writing to the mounted volume did not complete"
  fi
  PROBE=$(curl -sS --max-time 30 --config "$HDR_CONF" \
    -H "OPEN-SANDBOX-API-KEY: $KEY" \
    "$EXECD/files/download?path=/workdata/probe.txt" 2>"$TMP_DIR/probe.err" || true)
  if printf '%s' "$PROBE" | grep -q 'OSB-VOLUME-OK'; then
    ok "probe file read back through /files/download"
  else
    say "---- download ----"
    printf '%s\n' "$PROBE" | head -c 1000 || true
    tail -n 5 "$TMP_DIR/probe.err" 2>/dev/null || true
    fail "probe file did not read back from the mounted volume"
  fi
fi

# ---- 7. versions to pin ----------------------------------------------------------------
step "versions to pin"
say "OpenSandbox release: release-1.3.0 (server, execd, egress must match)"
for image in "$SERVER_IMAGE" "$EXECD_IMAGE" "$SANDBOX_IMAGE"; do
  digest=$("$RUNTIME" image inspect --format '{{index .RepoDigests 0}}' "$image" 2>/dev/null || true)
  if [ -z "$digest" ] || [ "$digest" = "<no value>" ]; then
    digest=$("$RUNTIME" image inspect --format '{{.Digest}}' "$image" 2>/dev/null || true)
  fi
  [ -n "$digest" ] || digest="(not pulled as a digest; pin with ${image}@sha256:<digest>)"
  say "  $image"
  say "    -> $digest"
done
say "runtime: $RUNTIME $("$RUNTIME" --version 2>/dev/null | head -1)"
say "host kernel: $(uname -sr)"
say "control-plane /health: $(curl -fsS --max-time 5 "http://127.0.0.1:$PORT/health" 2>/dev/null || echo '(no /health)')"
say "control-plane /version: $(curl -fsS --max-time 5 "http://127.0.0.1:$PORT/version" 2>/dev/null || echo '(not exposed by this release)')"
say ""
say "Stop here and record the digests above before pinning a deployment. The Compose profile"
say "uses tags; a real deployment should replace them with @sha256: digests."

# ---- 8. delete the sandbox (checked here, not only in the trap) ------------------------
step "delete the sandbox and assert it is gone"
curl_out "DELETE /v1/sandboxes/$SANDBOX_ID"
if curl -fsS -X DELETE -H "OPEN-SANDBOX-API-KEY: $KEY" \
  "http://127.0.0.1:$PORT/v1/sandboxes/$SANDBOX_ID" >/dev/null; then
  ok "DELETE /v1/sandboxes/{id} succeeded"
  deleted_id=$SANDBOX_ID
  SANDBOX_ID=
else
  fail "DELETE /v1/sandboxes/{id} failed"
fi
# Poll until the API reports the sandbox gone (deletion is asynchronous on some runtimes).
if [ -n "${deleted_id:-}" ]; then
  deadline=$(( $(date +%s) + 30 ))
  gone=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
      -H "OPEN-SANDBOX-API-KEY: $KEY" \
      "http://127.0.0.1:$PORT/v1/sandboxes/$deleted_id" 2>/dev/null || true)
    if [ "$code" = "404" ]; then gone=1; break; fi
    sleep 1
  done
  if [ "$gone" = 1 ]; then ok "sandbox no longer answers GET after delete"; else fail "sandbox still visible 30s after delete"; fi
fi

# ---- 9. the volume outlives the sandbox -------------------------------------------------
# A sandbox is deleted at session end; the named volume must not be. If this step fails, a
# deployment's workspace and transcript disappear with the sandbox, which is the bug the
# `pvc` backend exists to prevent.
if [ "$VOLUME_MODE" = none ]; then
  step "volume persistence: skipped (OSB_VOLUME=none)"
else
  step "volume persistence: the probe file survives sandbox deletion"
  case $VOLUME_MODE in
    pvc)
      crun "$RUNTIME" run --rm -v "$DATA_VOLUME":/vol "$SANDBOX_IMAGE" cat /vol/probe.txt \
        >"$TMP_DIR/probe-read.txt" 2>&1 || true
      ;;
    host)
      crun "$RUNTIME" run --rm -v "$HOST_VOL_DIR":/vol "$SANDBOX_IMAGE" cat /vol/probe.txt \
        >"$TMP_DIR/probe-read.txt" 2>&1 || true
      ;;
  esac
  if grep -q 'OSB-VOLUME-OK' "$TMP_DIR/probe-read.txt"; then
    ok "the volume still holds OSB-VOLUME-OK after the sandbox was deleted"
  else
    say "---- read from a fresh container ----"
    head -c 1000 "$TMP_DIR/probe-read.txt" 2>/dev/null || true
    fail "the volume did not keep the probe file after the sandbox was deleted"
  fi
fi

exit 0
