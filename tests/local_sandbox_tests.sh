#!/bin/sh
# The optional local sandbox: does `LIMES_LOCAL_SANDBOX=bwrap` narrow what a command sees
# without breaking what it is for?
#
# The container is the real boundary, and the credentials live in a sidecar, so this is
# defense in depth for the single-host/offline case: bubblewrap wraps each command in its own
# mount view (the workdir, `$LIMES_TRANSCRIPT`, the toolchain) and, opt-in, its own network
# namespace. The contract this suite pins is behavioural, not the shape of the wrapper:
#
#   none/default  the existing `bash -lc` behaviour is unchanged; the suite still runs there
#   bwrap         workdir writable; $LIMES_TRANSCRIPT readable and writable; a marker and
#                 `meta.json` in the session ROOT are not visible; a shell edit to the
#                 transcript survives the next turn; the deadline still kills the group;
#                 `limes stop` still stops the command in flight
#   net=share     the host network namespace is shared: the gateway's loopback is reachable
#   net=isolate   a fresh network namespace: only `lo`, the gateway is not reachable
#   failure       an explicitly requested bwrap that cannot run is a clear error, and `auto`
#                 falls back to the shared-namespace behaviour instead of failing the run
#
# Offline and key-free: `LIMES_MOCK` scripts the model, the only socket is a throwaway
# loopback listener this script starts to tell `share` from `isolate`, and no command talks
# to the internet. bwrap 0.8 is installed on this dev host; the tight assertions about PID
# namespaces are deliberately absent because nested `--unshare-pid` + proc mounts are denied
# inside this container (the host probes and omits them; `limes doctor` reports the truth).
#
# It skips with exit 0 when a binary, the component or a usable bwrap is missing, because a
# machine without bubblewrap is a supported deployment (`LIMES_LOCAL_SANDBOX=none`).
#
# Run from the repository root: sh tests/local_sandbox_tests.sh

set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
. "$ROOT/tests/ports.sh"
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
AGENT=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
BWRAP=${LIMES_BWRAP:-bwrap}
TMP=$(mktemp -d)
LISTENER=""
cleanup() {
  if [ -n "$LISTENER" ]; then kill "$LISTENER" 2>/dev/null || true; fi
  remove_tmp "$TMP"
}
trap cleanup EXIT
fails=0
checks=0

ok()  { checks=$((checks + 1)); printf 'ok   %s\n' "$1"; }
bad() { checks=$((checks + 1)); printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }
note() { printf 'skip %s\n' "$1"; }

# A file the command wrote into the workdir, one status line per assertion.
check_line() { # label, file, exact line
  if [ -f "$2" ] && grep -Fqx "$3" "$2" 2>/dev/null; then
    ok "$1"
  else
    bad "$1: expected [$3] in $(basename "$2")"
  fi
}
# Number of lines that are not exactly `lo` (0 when the file is missing).
nonlo_count() {
  if [ -f "$1" ]; then
    awk '{ gsub(/^[ \t]+|[ \t]+$/, ""); if ($0 != "lo" && NF > 0) n += 1 } END { print n + 0 }' "$1"
  else
    echo 0
  fi
}

# No network is used, but an external `timeout` keeps a mistake from hanging `just check`.
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT="timeout 240"
else
  TIMEOUT=""
fi

skip_all() {
  printf 'skip local_sandbox_tests: %s\n' "$1"
  exit 0
}

[ -x "$LIMES_BIN" ] || skip_all "$LIMES_BIN is missing (run just host)"
[ -f "$AGENT" ] || skip_all "agent component missing: $AGENT (run just kernel)"
command -v jq >/dev/null 2>&1 || skip_all "jq is missing (the suite reads the transcript)"
command -v python3 >/dev/null 2>&1 || skip_all "python3 is missing (the network cases need a listener)"

# `EXTRA_ENV` holds the mode's variable assignments for one run, e.g.
# "LIMES_LOCAL_SANDBOX=bwrap LIMES_LOCAL_SANDBOX_NET=isolate". It is expanded unquoted into
# `env`, so the assignments reach `limes` without leaking into this script.
EXTRA_ENV=""
limes_run() { # work home session mock out err task
  (cd "$1" && env $EXTRA_ENV LIMES_MOCK="$4" LIMES_HOME="$2" LIMES_AGENT_COMPONENT="$AGENT" \
    $TIMEOUT "$LIMES_BIN" run --session "$3" "$7" >"$5" 2>"$6")
}
limes_stop() { # work home session out err
  (cd "$1" && LIMES_HOME="$2" $TIMEOUT "$LIMES_BIN" stop "$3" >"$4" 2>"$5")
}
limes_doctor() { # work home
  (cd "$1" && env $EXTRA_ENV LIMES_HOME="$2" LIMES_AGENT_COMPONENT="$AGENT" \
    $TIMEOUT "$LIMES_BIN" doctor 2>/dev/null)
}

# ---- none/default: the behaviour every deployment keeps ------------------------------
# Before bwrap is considered, the baseline has to hold: an unset mode runs the command in
# the workdir exactly as it did before the mode existed.
work=$TMP/none/work && mkdir -p "$work"
home=$TMP/none/state
cat > "$TMP/none.mock" <<'MOCK'
{"action":"exec","shell":"printf default-mode > out.txt; cat out.txt","timeout_s":10}
{"action":"done","summary":"none done"}
MOCK
rc=0
limes_run "$work" "$home" none "$TMP/none.mock" "$TMP/none.out" "$TMP/none.err" \
  "run a command" || rc=$?
check "none: the run finishes" "0" "$rc"
check "none: the summary is printed" "none done" "$(cat "$TMP/none.out")"
check "none: the command ran in the workdir" "default-mode" "$(cat "$work/out.txt" 2>/dev/null || true)"
# The default is the documented one, and `doctor` says so without the operator having to
# guess from behaviour: `none` is the legacy wrapper, not bwrap.
doc_none=$(limes_doctor "$work" "$home" || true)
case $doc_none in
  *"local-sandbox: none"*) ok "none: doctor reports the default mode" ;;
  *) bad "none: doctor does not report local-sandbox: none (got: $(printf '%s' "$doc_none" | grep '^local-sandbox:' || echo missing))" ;;
esac

# The explicit value that means "no wrapper" must be the same behaviour as unset.
EXTRA_ENV="LIMES_LOCAL_SANDBOX=none"
work=$TMP/none-explicit/work && mkdir -p "$work"
home=$TMP/none-explicit/state
cat > "$TMP/none-explicit.mock" <<'MOCK'
{"action":"exec","shell":"printf explicit-none > out.txt; cat out.txt","timeout_s":10}
{"action":"done","summary":"explicit none done"}
MOCK
rc=0
limes_run "$work" "$home" nonexplicit "$TMP/none-explicit.mock" \
  "$TMP/none-explicit.out" "$TMP/none-explicit.err" "run a command" || rc=$?
check "none: LIMES_LOCAL_SANDBOX=none runs too" "0" "$rc"
check "none: explicit none prints its summary" "explicit none done" "$(cat "$TMP/none-explicit.out")"
check "none: explicit none still writes the workdir" "explicit-none" \
  "$(cat "$work/out.txt" 2>/dev/null || true)"
EXTRA_ENV=""

# ---- is bwrap usable here at all? ----------------------------------------------------
# A host that forbids unprivileged user namespaces is a supported deployment: the mode
# degrades to the shared namespace (the host probes it and says so). Only the baseline above
# is meaningful there, so the suite stops after it with an honest note.
BWRAP_PATH=$(command -v "$BWRAP" 2>/dev/null || true)
if [ -z "$BWRAP_PATH" ]; then
  printf '\nskip bwrap cases: %s is not installed (LIMES_LOCAL_SANDBOX=none is supported)\n' "$BWRAP"
  printf 'all local sandbox checks passed (%s)\n' "$checks"
  exit 0
fi
if ! "$BWRAP_PATH" --unshare-user --ro-bind / / --dev /dev true >/dev/null 2>&1; then
  printf '\nskip bwrap cases: %s cannot create an unprivileged user namespace here\n' "$BWRAP_PATH"
  printf 'all local sandbox checks passed (%s)\n' "$checks"
  exit 0
fi

# Does this build know the mode at all? `limes doctor` is the operator's readout; an older
# binary silently ignores the variable, and failing its tests would blame bwrap for a stale
# build. (The build is rebuilt by the operator, not by this suite.)
extras_before=$EXTRA_ENV
EXTRA_ENV="LIMES_LOCAL_SANDBOX=bwrap LIMES_BWRAP=$BWRAP_PATH"
work=$TMP/probe/work && mkdir -p "$work"
home=$TMP/probe/state
doctor=$(limes_doctor "$work" "$home" || true)
EXTRA_ENV="$extras_before"
doctor_lc=$(printf '%s' "$doctor" | tr 'A-Z' 'a-z')
case $doctor_lc in
  *local-sandbox*|*local_sandbox*|*"local sandbox"*) ;;
  *)
    printf '\nskip bwrap cases: this limes build has no local-sandbox readout in `doctor`\n'
    printf '  (rebuild with just host; the baseline above passed %s checks)\n' "$checks"
    exit 0
    ;;
esac

# ---- bwrap: narrower filesystem, same workdir and transcript -------------------------
# The session root is deliberately NOT in the sandbox's view: `meta.json`, `exec.jsonl` and
# the human's directory stay out, while `<session>/memory` is bound so `$LIMES_TRANSCRIPT`
# keeps its absolute path and can still be edited with `jq`/`sed` (that behaviour is kept by
# decision). LIMES_HOME is outside the workdir here, as in a real deployment (/state vs
# /work) — a workdir with the session root inside it would expose the root through the
# workdir bind and test the fixture, not the wrapper.
work=$TMP/bwrap/work && mkdir -p "$work"
home=$TMP/bwrap/state
mkdir -p "$home/sessions/bwrapfs"
printf 'this file lives in the session root and must stay hidden\n' \
  > "$home/sessions/bwrapfs/sandbox-marker"
EXTRA_ENV="LIMES_LOCAL_SANDBOX=bwrap LIMES_BWRAP=$BWRAP_PATH"
cat > "$TMP/bwrap.mock" <<'MOCK'
{"action":"exec","shell":"{ echo \"PWD=$(pwd)\"; printf WORKDIR-WRITE > bwrap-write.txt; test -f bwrap-write.txt && echo WORKDIR-WRITE-OK || echo WORKDIR-WRITE-FAIL; test -n \"$LIMES_TRANSCRIPT\" && echo TRANSCRIPT-VAR-SET || echo TRANSCRIPT-VAR-EMPTY; test -n \"$LIMES_SESSION_DIR\" && echo SESSION-VAR-SET || echo SESSION-VAR-EMPTY; test -r \"$LIMES_TRANSCRIPT\" && echo TRANSCRIPT-READ-OK || echo TRANSCRIPT-READ-FAIL; if jq --arg m SHELL-EDIT-MARKER '. + [{\"role\":\"user\",\"content\":$m}]' \"$LIMES_TRANSCRIPT\" > \"$LIMES_TRANSCRIPT.tmp\" && mv \"$LIMES_TRANSCRIPT.tmp\" \"$LIMES_TRANSCRIPT\"; then echo TRANSCRIPT-WRITE-OK; else echo TRANSCRIPT-WRITE-FAIL; fi; test -e \"$LIMES_SESSION_DIR/meta.json\" && echo SESSION-META-VISIBLE || echo SESSION-META-HIDDEN; test -e \"$LIMES_SESSION_DIR/sandbox-marker\" && echo SESSION-MARKER-VISIBLE || echo SESSION-MARKER-HIDDEN; } > results.txt; cat results.txt","timeout_s":15}
{"action":"exec","shell":"{ test -f bwrap-write.txt && echo WORKDIR-PERSISTED || echo WORKDIR-LOST; grep -q SHELL-EDIT-MARKER \"$LIMES_TRANSCRIPT\" && echo SURVIVED > survived.txt || echo LOST > survived.txt; cat survived.txt; } >> results.txt; cat results.txt","timeout_s":15}
{"action":"task","op":"spawn","kind":"shell","spec":"{ echo \"TASK-PWD=$(pwd)\"; test -e \"$LIMES_SESSION_DIR/meta.json\" && echo TASK-META-VISIBLE || echo TASK-META-HIDDEN; } > task-results.txt","workdir":"sub","timeout_s":15}
{"action":"task","op":"wait","id":1,"timeout_s":15}
{"action":"exec","shell":"{ cat sub/task-results.txt; echo TASK-VIEW-END; } > task-view.txt; cat task-view.txt","timeout_s":10}
{"action":"task","op":"spawn","kind":"shell","spec":"echo ESCAPED > escaped.txt","workdir":"../state/sessions/bwrapfs","timeout_s":10}
{"action":"done","summary":"bwrap filesystem done"}
MOCK
rc=0
limes_run "$work" "$home" bwrapfs "$TMP/bwrap.mock" "$TMP/bwrap.out" "$TMP/bwrap.err" \
  "show the sandbox" || rc=$?
check "bwrap: the run finishes" "0" "$rc"
check "bwrap: the summary is printed" "bwrap filesystem done" "$(cat "$TMP/bwrap.out" 2>/dev/null || true)"
check_line "bwrap: the workdir is the command's cwd" "$work/results.txt" "PWD=$work"
check_line "bwrap: the workdir is writable" "$work/results.txt" "WORKDIR-WRITE-OK"
check_line "bwrap: the workdir write persists across commands" "$work/results.txt" "WORKDIR-PERSISTED"
check_line "bwrap: \$LIMES_TRANSCRIPT is set" "$work/results.txt" "TRANSCRIPT-VAR-SET"
check_line "bwrap: \$LIMES_SESSION_DIR is set" "$work/results.txt" "SESSION-VAR-SET"
check_line "bwrap: \$LIMES_TRANSCRIPT is readable" "$work/results.txt" "TRANSCRIPT-READ-OK"
check_line "bwrap: \$LIMES_TRANSCRIPT is writable" "$work/results.txt" "TRANSCRIPT-WRITE-OK"
check_line "bwrap: a file in the session root is hidden" "$work/results.txt" "SESSION-MARKER-HIDDEN"
check_line "bwrap: meta.json in the session root is hidden" "$work/results.txt" "SESSION-META-HIDDEN"
check "bwrap: the shell edit survives the next turn" "SURVIVED" \
  "$(cat "$work/survived.txt" 2>/dev/null || true)"
check "bwrap: the shell edit is in the persisted transcript" "yes" \
  "$(jq -r '[.[] | select(.content == "SHELL-EDIT-MARKER")] | length > 0 | if . then "yes" else "no" end' \
     "$home/sessions/bwrapfs/memory/transcript.json" 2>/dev/null || echo "no")"
check_line "bwrap: a task workdir runs where it was given" "$work/task-view.txt" "TASK-PWD=$work/sub"
check_line "bwrap: a task workdir does not expose the session root" "$work/task-view.txt" "TASK-META-HIDDEN"
bwrap_escape=no
if grep -q "must not contain '\.\.'" "$home/sessions/bwrapfs/memory/transcript.json" 2>/dev/null \
   && [ ! -e "$home/sessions/bwrapfs/escaped.txt" ]; then
  bwrap_escape=yes
fi
check "bwrap: a task workdir escape is rejected without touching the session root" "yes" "$bwrap_escape"
case $doctor in
  *"local-sandbox: bwrap"*) ok "bwrap: doctor reports the mode" ;;
  *) bad "bwrap: doctor does not report local-sandbox: bwrap (got: $(printf '%s' "$doctor" | grep '^local-sandbox:' || echo missing))" ;;
esac

# ---- bwrap: a nested LIMES_HOME inside the workdir is hidden with a tmpfs ---------------
# The CLI convenience LIMES_HOME=$work/.limes puts the session records and other home state
# inside the bound workdir. The workdir bind still exposes the tree, but a fresh tmpfs is
# mounted over the home before memory/, log/tasks/ and skills/ are bound back in.
nested_work=$TMP/nested/work
nested_home=$nested_work/.limes
mkdir -p "$nested_home/sessions/nested"
printf 'nested session record\n' > "$nested_home/sessions/nested/nested-marker"
printf 'nested home secret\n' > "$nested_home/nested-home-secret"
EXTRA_ENV="LIMES_LOCAL_SANDBOX=bwrap LIMES_BWRAP=$BWRAP_PATH"
cat > "$TMP/nested.mock" <<'MOCK'
{"action":"exec","shell":"{ echo \"NESTED-PWD=$(pwd)\"; if test -e \"$LIMES_SESSION_DIR/nested-marker\" || test -e \"$LIMES_SESSION_DIR/meta.json\" || test -e \"$LIMES_SESSION_DIR/../../nested-home-secret\"; then echo NESTED-HIDDEN=no; else echo NESTED-HIDDEN=yes; fi; test -r \"$LIMES_TRANSCRIPT\" && echo NESTED-TRANSCRIPT=OK || echo NESTED-TRANSCRIPT=FAIL; printf NESTED-WRITE > nested-write.txt && echo NESTED-WRITE=OK || echo NESTED-WRITE=FAIL; } > nested-results.txt; cat nested-results.txt","timeout_s":15}
{"action":"done","summary":"nested bwrap done"}
MOCK
rc=0
limes_run "$nested_work" "$nested_home" nested "$TMP/nested.mock" "$TMP/nested.out" "$TMP/nested.err" \
  "show the nested sandbox" || rc=$?
check "nested: the run finishes" "0" "$rc"
check "nested: the summary is printed" "nested bwrap done" "$(cat "$TMP/nested.out" 2>/dev/null || true)"
check_line "nested: the workdir is the command's cwd" "$nested_work/nested-results.txt" "NESTED-PWD=$nested_work"
check_line "nested: session records and home state stay hidden" "$nested_work/nested-results.txt" "NESTED-HIDDEN=yes"
check_line "nested: \$LIMES_TRANSCRIPT is readable inside the hidden home" "$nested_work/nested-results.txt" "NESTED-TRANSCRIPT=OK"
check_line "nested: the workdir is still writable" "$nested_work/nested-results.txt" "NESTED-WRITE=OK"

# ---- bwrap: LIMES_HOME == workdir hides private home trees and host files ---------------
# The workdir itself cannot be hidden, so the known private home trees (sessions/, human/,
# audit/, files/, ...) get a tmpfs and console.db/host-bridge.json are replaced with
# /dev/null; the model's own files in the workdir stay visible.
samework=$TMP/samework
mkdir -p "$samework/sessions/same" "$samework/human" "$samework/audit" "$samework/files" "$samework/tools"
printf 'same session marker\n' > "$samework/sessions/same/same-marker"
printf 'human secret\n' > "$samework/human/inbox.jsonl"
printf 'audit row\n' > "$samework/audit/usage.jsonl"
printf 'file fact\n' > "$samework/files/marker"
printf 'tool artifact\n' > "$samework/tools/marker"
printf 'db secret\n' > "$samework/console.db"
printf 'work file\n' > "$samework/keep.txt"
EXTRA_ENV="LIMES_LOCAL_SANDBOX=bwrap LIMES_BWRAP=$BWRAP_PATH"
cat > "$TMP/same.mock" <<'MOCK'
{"action":"exec","shell":"{ echo \"SAME-PWD=$(pwd)\"; hidden=yes; for p in \"$LIMES_SESSION_DIR/same-marker\" \"$LIMES_SESSION_DIR/meta.json\" human/inbox.jsonl audit/usage.jsonl files/marker tools/marker; do if test -e \"$p\"; then hidden=no; fi; done; if cat console.db >/dev/null 2>&1; then hidden=no; fi; echo SAME-HIDDEN=$hidden; test -r \"$LIMES_TRANSCRIPT\" && echo SAME-TRANSCRIPT=OK || echo SAME-TRANSCRIPT=FAIL; printf SAME-WRITE > keep.txt && echo SAME-KEEP=OK || echo SAME-KEEP=FAIL; } > same-results.txt; cat same-results.txt","timeout_s":15}
{"action":"done","summary":"same bwrap done"}
MOCK
rc=0
limes_run "$samework" "$samework" same "$TMP/same.mock" "$TMP/same.out" "$TMP/same.err" \
  "show the same-home sandbox" || rc=$?
check "same: the run finishes" "0" "$rc"
check "same: the summary is printed" "same bwrap done" "$(cat "$TMP/same.out" 2>/dev/null || true)"
check_line "same: the workdir is the command's cwd" "$samework/same-results.txt" "SAME-PWD=$samework"
check_line "same: session records, private home trees and console.db stay hidden" "$samework/same-results.txt" "SAME-HIDDEN=yes"
check_line "same: \$LIMES_TRANSCRIPT is readable" "$samework/same-results.txt" "SAME-TRANSCRIPT=OK"
check_line "same: the model's own workdir file stays writable" "$samework/same-results.txt" "SAME-KEEP=OK"

# ---- network namespace: share keeps the gateway reachable, isolate takes it away ------
# A fresh netns has its own loopback, so a listener bound on this process's loopback is the
# cheapest offline way to tell the two modes apart — and it is the property that matters:
# in `share` a command can still reach the gateway on 127.0.0.1; in `isolate` it cannot, and
# it also loses egress (the same namespace is what would have carried it).
PORT=$(alloc_ports 1)
python3 - "$PORT" <<'PY' >/dev/null 2>&1 &
import socket, sys
sock = socket.socket()
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.bind(("127.0.0.1", int(sys.argv[1])))
sock.listen(8)
while True:
    try:
        conn, _ = sock.accept()
        conn.close()
    except OSError:
        break
PY
LISTENER=$!
sleep 0.3

# The probe writes its answer into the workdir; no output parsing of the model's context is
# needed. `ip` is the primary source (Alpine's busybox and iproute2 both provide it) and
# /proc/net/dev the fallback when the wrapper does not mount proc.
net_probe() { # name, net mode
  work=$TMP/net-$1/work && mkdir -p "$work"
  home=$TMP/net-$1/state
  printf '%s' "$PORT" > "$work/net-port.txt"
  EXTRA_ENV="LIMES_LOCAL_SANDBOX=bwrap LIMES_BWRAP=$BWRAP_PATH LIMES_LOCAL_SANDBOX_NET=$2"
  cat > "$TMP/net-$1.mock" <<'MOCK'
{"action":"exec","shell":"port=$(cat net-port.txt); if command -v timeout >/dev/null 2>&1; then to='timeout 3'; else to=''; fi; if $to bash -c \"exec 3<>/dev/tcp/127.0.0.1/$port\" 2>/dev/null; then echo LOOPBACK-REACHABLE > net-loopback.txt; else echo LOOPBACK-UNREACHABLE > net-loopback.txt; fi; if ip -o link show >/dev/null 2>&1; then ip -o link show | awk -F': ' '/^[0-9]+: / {print $2}' > net-ifaces.txt; ip route show 2>/dev/null > net-routes.txt; elif ip link show >/dev/null 2>&1; then ip link show | awk -F': ' '/^[0-9]+: / {print $2}' > net-ifaces.txt; ip route show 2>/dev/null > net-routes.txt; elif [ -r /proc/net/dev ]; then awk -F: 'NR>2 {gsub(/[ \\t]/,\"\",$1); print $1}' /proc/net/dev > net-ifaces.txt; cp /proc/net/route net-routes.txt 2>/dev/null || : > net-routes.txt; else echo NO-NETINFO > net-ifaces.txt; : > net-routes.txt; fi; echo probe-done","timeout_s":20}
{"action":"done","summary":"net done"}
MOCK
  rc=0
  limes_run "$work" "$home" "net$1" "$TMP/net-$1.mock" "$TMP/net-$1.out" "$TMP/net-$1.err" \
    "probe the network" || rc=$?
  check "net=$2: the run finishes" "0" "$rc"
}

# What this process's own namespace has, as the reference `share` must reproduce. An
# offline CI host has no default route and is still a valid host: the suite then asserts
# namespace equality, not the presence of egress it cannot have.
host_nonlo=$(awk -F: 'NR > 2 { gsub(/[ \t]/, "", $1); if ($1 != "lo" && NF > 0) n += 1 } END { print n + 0 }' \
  /proc/net/dev 2>/dev/null || echo 0)
host_default=no
if [ -r /proc/net/route ] \
   && awk 'NR > 1 && $2 == "00000000" { found = 1 } END { exit !found }' /proc/net/route 2>/dev/null; then
  host_default=yes
fi

net_probe share share
check "net=share: the host loopback is reachable (the gateway is too)" "LOOPBACK-REACHABLE" \
  "$(cat "$TMP/net-share/work/net-loopback.txt" 2>/dev/null || echo missing)"
if grep -qx 'NO-NETINFO' "$TMP/net-share/work/net-ifaces.txt" 2>/dev/null; then
  note "net=share: no ip/proc in the sandbox, interface list not asserted"
elif [ "$host_nonlo" -gt 0 ]; then
  nonlo=$(nonlo_count "$TMP/net-share/work/net-ifaces.txt")
  check "net=share: the sandbox shares the host's interfaces" "yes" \
    "$(if [ "$nonlo" -gt 0 ]; then echo yes; else echo no; fi)"
else
  note "net=share: this host has no non-loopback interface, interface list not asserted"
fi
if [ "$host_default" = no ]; then
  note "net=share: this host has no default route (offline runner), egress not asserted"
elif [ -s "$TMP/net-share/work/net-routes.txt" ]; then
  # `ip route` prints `default via ...`; /proc/net/route is hex, with destination 00000000.
  if grep -q '^default' "$TMP/net-share/work/net-routes.txt" 2>/dev/null \
     || awk 'NR > 1 && $2 == "00000000" { found = 1 } END { exit !found }' \
          "$TMP/net-share/work/net-routes.txt" 2>/dev/null; then
    ok "net=share: a default route is still present (egress is not cut)"
  else
    bad "net=share: no default route in the shared namespace"
  fi
elif [ "$host_default" = yes ]; then
  note "net=share: no route table visible in the sandbox, route not asserted"
fi

net_probe isolate isolate
check "net=isolate: the host loopback is unreachable (the gateway is too)" \
  "LOOPBACK-UNREACHABLE" "$(cat "$TMP/net-isolate/work/net-loopback.txt" 2>/dev/null || echo missing)"
if grep -qx 'NO-NETINFO' "$TMP/net-isolate/work/net-ifaces.txt" 2>/dev/null; then
  note "net=isolate: no ip/proc in the sandbox, interface list not asserted"
else
  only_lo=$(nonlo_count "$TMP/net-isolate/work/net-ifaces.txt")
  check "net=isolate: only loopback exists" "0" "$only_lo"
fi
if [ -s "$TMP/net-isolate/work/net-routes.txt" ]; then
  if grep -q '^default' "$TMP/net-isolate/work/net-routes.txt" 2>/dev/null \
     || awk 'NR > 1 && $2 == "00000000" { found = 1 } END { exit !found }' \
          "$TMP/net-isolate/work/net-routes.txt" 2>/dev/null; then
    bad "net=isolate: a default route survived, so egress was not cut"
  else
    ok "net=isolate: no default route (egress is cut)"
  fi
fi
EXTRA_ENV=""

# ---- the deadline still kills the group under bwrap ----------------------------------
# A wrapper must not outlive the deadline: `--die-with-parent` plus the host's process-group
# kill should take bwrap and its child. A unique sleep marker makes the leftover check exact
# (other agents' tests run in this container too).
work=$TMP/timeout/work && mkdir -p "$work"
home=$TMP/timeout/state
EXTRA_ENV="LIMES_LOCAL_SANDBOX=bwrap LIMES_BWRAP=$BWRAP_PATH"
cat > "$TMP/timeout.mock" <<'MOCK'
{"action":"exec","shell":"sleep 33771","timeout_s":2}
{"action":"done","summary":"timeout done"}
MOCK
started=$(date +%s)
rc=0
limes_run "$work" "$home" bwtimeout "$TMP/timeout.mock" "$TMP/timeout.out" \
  "$TMP/timeout.err" "run past the deadline" || rc=$?
elapsed=$(( $(date +%s) - started ))
check "timeout: the run finishes" "0" "$rc"
check "timeout: the summary is printed" "timeout done" "$(cat "$TMP/timeout.out" 2>/dev/null || true)"
if [ "$elapsed" -lt 60 ]; then
  ok "timeout: the deadline ended the command (${elapsed}s wall clock)"
else
  bad "timeout: the deadline did not end the command (${elapsed}s wall clock)"
fi
timeout_text=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$home/sessions/bwtimeout/memory/transcript.json" 2>/dev/null || true)
case $timeout_text in
  *"killed after"*) ok "timeout: the model is told the command hit its deadline" ;;
  *) bad "timeout: the transcript has no deadline marker" ;;
esac
left=$(ps -eo cmd --no-headers 2>/dev/null | awk '$1 == "sleep" && $2 == "33771"' | wc -l | tr -d ' ')
check "timeout: no orphan child survives the group kill" "0" "$left"

# ---- limes stop still reaches the command in flight ---------------------------------
# The human's brake is a signal to the host, and the host kills the group. Under bwrap the
# group leader is `bwrap`, so this proves the wrapper did not interpose itself between the
# signal and the command.
work=$TMP/stop/work && mkdir -p "$work"
home=$TMP/stop/state
cat > "$TMP/stop.mock" <<'MOCK'
{"action":"exec","shell":"sleep 60","timeout_s":90}
{"action":"done","summary":"bwrap stop done"}
MOCK
limes_run "$work" "$home" bwstop "$TMP/stop.mock" "$TMP/stop.out" "$TMP/stop.err" \
  "run until stopped" &
run_pid=$!
i=0
while [ $i -lt 200 ] && [ ! -e "$home/sessions/bwstop/memory/transcript.json" ]; do
  i=$((i + 1))
  sleep 0.1
done
sleep 1
rc_stop=0
limes_stop "$work" "$home" bwstop "$TMP/stop.stop.out" "$TMP/stop.stop.err" || rc_stop=$?
rc_run=0
wait "$run_pid" || rc_run=$?
check "stop: limes stop exits 0" "0" "$rc_stop"
check "stop: the run finishes after the stop" "0" "$rc_run"
check "stop: the summary is printed" "bwrap stop done" "$(cat "$TMP/stop.out" 2>/dev/null || true)"
stop_text=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$home/sessions/bwstop/memory/transcript.json" 2>/dev/null || true)
case $stop_text in
  *"[stopped by the human]"*) ok "stop: the model is told a person stopped the command" ;;
  *) bad "stop: the transcript does not say a person stopped the command" ;;
esac
case $stop_text in
  *"[exit 130]"*) ok "stop: the stopped command reports exit 130" ;;
  *) bad "stop: the stopped command did not report exit 130" ;;
esac
EXTRA_ENV=""

# ---- an explicitly requested bwrap that cannot run is a clear error ------------------
# A run that silently ignored `LIMES_LOCAL_SANDBOX=bwrap` would be isolation that is not
# there. With `auto`, the same broken path must fall back to the shared-namespace behaviour
# and still finish: a security improvement that can stop a run is not one.
work=$TMP/missing/work && mkdir -p "$work"
home=$TMP/missing/state
EXTRA_ENV="LIMES_LOCAL_SANDBOX=bwrap LIMES_BWRAP=/nonexistent/bwrap"
cat > "$TMP/missing.mock" <<'MOCK'
{"action":"exec","shell":"printf should-not-run > forged.txt","timeout_s":10}
{"action":"done","summary":"missing bwrap done"}
MOCK
rc=0
limes_run "$work" "$home" bwrapmissing "$TMP/missing.mock" "$TMP/missing.out" \
  "$TMP/missing.err" "request a missing bwrap" || rc=$?
missing_err=$(cat "$TMP/missing.err" 2>/dev/null || true)
if [ "$rc" -ne 0 ]; then
  ok "missing bwrap: explicit bwrap fails instead of pretending to isolate"
else
  bad "missing bwrap: the run finished as if bwrap were there (expected a startup failure)"
fi
case $missing_err in
  *"LIMES_LOCAL_SANDBOX=bwrap"*) ok "missing bwrap: the error names the setting to fix" ;;
  *) bad "missing bwrap: the error does not name LIMES_LOCAL_SANDBOX=bwrap: $(printf '%s' "$missing_err" | head -1)" ;;
esac
case $missing_err in
  *"could not be executed"*) ok "missing bwrap: the error says the binary could not run" ;;
  *) bad "missing bwrap: the error does not explain that the binary could not run: $(printf '%s' "$missing_err" | head -1)" ;;
esac
if [ -e "$work/forged.txt" ]; then
  bad "missing bwrap: a command ran before the refused start (it must not)"
else
  ok "missing bwrap: no command executed before the refusal"
fi
# `doctor` is the diagnosis path: it must not fail, and must print the reason.
EXTRA_ENV="LIMES_LOCAL_SANDBOX=bwrap LIMES_BWRAP=/nonexistent/bwrap"
doc_invalid=$(limes_doctor "$work" "$home" || true)
EXTRA_ENV=""
case $doc_invalid in
  *"local-sandbox: invalid:"*) ok "missing bwrap: doctor reports the invalid mode without failing" ;;
  *) bad "missing bwrap: doctor does not report the invalid local-sandbox mode" ;;
esac

work=$TMP/auto/work && mkdir -p "$work"
home=$TMP/auto/state
EXTRA_ENV="LIMES_LOCAL_SANDBOX=auto LIMES_BWRAP=/nonexistent/bwrap"
cat > "$TMP/auto.mock" <<'MOCK'
{"action":"exec","shell":"printf auto-fell-back > out.txt; cat out.txt","timeout_s":10}
{"action":"done","summary":"auto done"}
MOCK
rc=0
limes_run "$work" "$home" bwautofallback "$TMP/auto.mock" "$TMP/auto.out" \
  "$TMP/auto.err" "fall back from a missing bwrap" || rc=$?
check "auto fallback: the run finishes" "0" "$rc"
check "auto fallback: the summary is printed" "auto done" "$(cat "$TMP/auto.out" 2>/dev/null || true)"
check "auto fallback: the command still runs" "auto-fell-back" \
  "$(cat "$work/out.txt" 2>/dev/null || true)"
# A fallback that is only invisible is a lie of omission: `auto` must say it fell back.
doc_auto=$(limes_doctor "$work" "$home" || true)
case $doc_auto in
  *"local-sandbox: unshare (mode=auto, fell back:"*) \
    ok "auto fallback: doctor says it fell back and why" ;;
  *) bad "auto fallback: doctor does not report the fallback (got: $(printf '%s' "$doc_auto" | grep '^local-sandbox:' || echo missing))" ;;
esac
EXTRA_ENV=""

# ---- verdict ------------------------------------------------------------------------
printf '\n%s\n' "----------------------------------------"
if [ "$fails" -eq 0 ]; then
  printf 'all local sandbox checks passed (%s)\n' "$checks"
else
  printf '%s local sandbox check(s) failed out of %s\n' "$fails" "$checks"
  exit 1
fi
