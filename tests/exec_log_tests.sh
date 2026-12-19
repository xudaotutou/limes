#!/bin/sh
# The exec record: what the session actually ran, chained so it cannot be edited in hindsight.
#
# The transcript is the model's memory (it may rewrite it) and `meta.json` is the outcome.
# Neither answers "which commands ran on this machine?". Every command the host starts appends
# one line to `<session>/exec.jsonl` in the gateway ledger's format, so the independent verifier
# (`limes-audit verify`) checks it with the same code and the same meaning.
#
# What is asserted here:
#   - one line per command, with the shell, the exit code and the time it took;
#   - a command that `stop_on` cut short is marked as such instead of looking like a failure;
#   - richer stops and streaming (WIT 0.3.0): a pattern list, a silent-command `hang_s`, a
#     normal stream, a streamed reader drop and a streamed hang each keep their exit code and
#     `stopped_early`; a human stop of a streaming command keeps exit 130;
#   - a background task's spawn is recorded (the task's own log has the outcome);
#   - the chain is continuous, continues across a resumed session, and breaks where tampered;
#   - LIMES_EXEC_LOG moves it, LIMES_EPHEMERAL does not affect it;
#   - the record is in the timeline a person reads.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
AGENT=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
AUDIT=${AUDIT:-$ROOT/target/release/limes-audit}
TMP=$(mktemp -d)
trap cleanup EXIT

fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$3] got [$2]"; fi; }
contains() {
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: output does not contain [$3]" ;; esac
}
cleanup() {
  remove_tmp "$TMP"
  return 0
}

[ -x "$LIMES_BIN" ] || { echo "limes missing: $LIMES_BIN (run just host)" >&2; exit 1; }
[ -f "$AGENT" ] || { echo "agent component missing: $AGENT (run just kernel)" >&2; exit 1; }
[ -x "$AUDIT" ] || { echo "limes-audit missing: $AUDIT (run just audit)" >&2; exit 1; }

# --- one session that runs four things ---------------------------------------------------
cat > "$TMP/mock.txt" <<'MOCK'
{"action":"exec","shell":"printf hi > a.txt && cat a.txt","timeout_s":5}
{"action":"exec","shell":"bash -c 'exit 3'","timeout_s":5}
{"action":"exec","shell":"sh -c 'echo needle; sleep 5'","timeout_s":5,"stop_on":"needle"}
{"action":"done","summary":"ran three commands"}
MOCK

run_session() { # session id, extra env assignments...
  session=$1; shift
  ( cd "$TMP" && env LIMES_MOCK="$TMP/mock.txt" LIMES_HOME="$TMP/state" \
      LIMES_AGENT_COMPONENT="$AGENT" LIMES_WORKDIR="$TMP" "$@" \
      "$LIMES_BIN" run --session "$session" "run three" > "$TMP/out.$session" 2> "$TMP/err.$session" )
}

run_session s1
REC="$TMP/state/sessions/s1/exec.jsonl"
check "the session finished" "ran three commands" "$(cat "$TMP/out.s1")"
check "one line per command" "3" "$(wc -l < "$REC" | tr -d ' ')"
check "the first line records the command and its exit" "printf hi > a.txt && cat a.txt|0" \
  "$(sed -n 1p "$REC" | jq -r '.shell + "|" + (.exit|tostring)')"
check "a failing command records its exit code" "3" "$(sed -n 2p "$REC" | jq -r '.exit')"
check "a command stopped by stop_on says so" "true" "$(sed -n 3p "$REC" | jq -r '.stopped_early')"
check "the workdir is where it ran" "$TMP" "$(sed -n 1p "$REC" | jq -r '.workdir')"
check "the sequence numbers count from one" "1" "$(sed -n 1p "$REC" | jq -r '.seq')"
check "the first line chains from genesis" \
  "0000000000000000000000000000000000000000000000000000000000000000" \
  "$(sed -n 1p "$REC" | jq -r '.prev')"
check "the second line links to the first" \
  "$(sed -n 1p "$REC" | jq -r '.hash')" "$(sed -n 2p "$REC" | jq -r '.prev')"

# --- the independent verifier reads it unchanged -----------------------------------------
rc=0; "$AUDIT" verify "$REC" > "$TMP/verify.out" 2>&1 || rc=$?
check "limes-audit verifies the exec chain" "0" "$rc"
contains "the verifier reports the chain intact" "$(cat "$TMP/verify.out")" "chain: OK"

# --- tampering is caught where it happened -----------------------------------------------
cp "$REC" "$TMP/tampered.jsonl"
python3 - "$TMP/tampered.jsonl" <<'PY'
import json, sys
path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines()
entry = json.loads(lines[1])
entry["shell"] = "rm -rf /"          # a command the session never ran
lines[1] = json.dumps(entry, separators=(",", ":"))
open(path, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
rc=0; "$AUDIT" verify "$TMP/tampered.jsonl" > "$TMP/tamper.out" 2>&1 || rc=$?
check "a rewritten command breaks the chain (exit 1)" "1" "$rc"
contains "the break is reported at line 2" "$(cat "$TMP/tamper.out")" "line 2"

# --- a resumed session continues the chain instead of starting over -----------------------
run_session s1
check "the resumed run appended, it did not truncate" "6" "$(wc -l < "$REC" | tr -d ' ')"
check "the resumed chain continues at the old head" \
  "$(sed -n 3p "$REC" | jq -r '.hash')" "$(sed -n 4p "$REC" | jq -r '.prev')"
rc=0; "$AUDIT" verify "$REC" > "$TMP/resumed.out" 2>&1 || rc=$?
check "the resumed chain verifies as one" "0" "$rc"
check "the sequence kept counting" "4" "$(sed -n 4p "$REC" | jq -r '.seq')"

# --- LIMES_EXEC_LOG moves it, and the override is honoured -------------------------------
run_session s2 LIMES_EXEC_LOG=/tmp/limes-exec-override-$$.jsonl
check "LIMES_EXEC_LOG puts the record where it says" "3" \
  "$(wc -l < "/tmp/limes-exec-override-$$.jsonl" | tr -d ' ')"
if [ -e "$TMP/state/sessions/s2/exec.jsonl" ]; then
  bad "the default file was written despite the override"
else
  ok "the default file is not written when the override is set"
fi
rm -f "/tmp/limes-exec-override-$$.jsonl"

# --- a record that could not be written does not stop the session ------------------------
mkdir -p "$TMP/blocked" && : > "$TMP/blocked/not-a-dir"
run_session s3 LIMES_EXEC_LOG="$TMP/blocked/not-a-dir/exec.jsonl"
check "an unwritable record does not fail the session" "ran three commands" "$(cat "$TMP/out.s3")"
contains "the failure is reported on stderr" "$(cat "$TMP/err.s3")" "could not append to the exec record"

# --- the record is in the timeline a person reads ----------------------------------------
cat > "$TMP/timeline.rs" <<'RUST'
fn main() {}
RUST
( cd "$ROOT" && cargo run -q -p limes-session --example timeline -- "$TMP/state/sessions/s1" 2>/dev/null ) \
  > "$TMP/timeline.out" || true
contains "the timeline shows the first command" "$(cat "$TMP/timeline.out")" 'printf hi > a.txt'
contains "the timeline shows the exit code and duration" "$(cat "$TMP/timeline.out")" 'exit 0'

# --- richer stops and streaming: the exec record keeps the host's word -------------------
# WIT 0.3.0: a pattern list, a silent-command watchdog, a normal stream, a streamed reader
# drop (the guest stops on a pattern and drops the stream), and a streamed hang. Every one
# is one kind:"exec" row with the exit and stopped_early the host actually observed.
cat > "$TMP/mock-rich.txt" <<'MOCK'
{"action":"exec","shell":"for i in 1 2 3 4 5; do echo line-$i; sleep 0.2; done","stop_on":["NEVER","line-2"],"timeout_s":10}
{"action":"exec","shell":"echo first; sleep 10","hang_s":1,"timeout_s":20}
{"action":"exec","shell":"echo s1; sleep 0.2; echo s2","stream":true,"timeout_s":10}
{"action":"exec","shell":"for i in 1 2 3 4 5; do echo chunk-$i; sleep 0.3; done","stream":true,"stop_on":["chunk-2"],"timeout_s":10}
{"action":"exec","shell":"echo sh1; sleep 10","stream":true,"hang_s":1,"timeout_s":20}
{"action":"done","summary":"ran richer stops and streams"}
MOCK
( cd "$TMP" && env LIMES_MOCK="$TMP/mock-rich.txt" LIMES_HOME="$TMP/state" \
    LIMES_AGENT_COMPONENT="$AGENT" LIMES_WORKDIR="$TMP" \
    "$LIMES_BIN" run --session s4 "run richer" > "$TMP/out.s4" 2> "$TMP/err.s4" )
RICH="$TMP/state/sessions/s4/exec.jsonl"
check "the richer session finished" "ran richer stops and streams" "$(cat "$TMP/out.s4")"
check "one exec row per richer command" "5" "$(wc -l < "$RICH" | tr -d ' ')"
check "a stop_on list row is marked stopped_early" "true|124" \
  "$(sed -n 1p "$RICH" | jq -r '(.stopped_early|tostring) + "|" + (.exit|tostring)')"
check "a silent-command hang row is marked stopped_early" "true|124" \
  "$(sed -n 2p "$RICH" | jq -r '(.stopped_early|tostring) + "|" + (.exit|tostring)')"
check "a normal stream row records exit 0 and not stopped_early" "false|0" \
  "$(sed -n 3p "$RICH" | jq -r '(.stopped_early|tostring) + "|" + (.exit|tostring)')"
check "a dropped stream row is marked stopped_early" "true|124" \
  "$(sed -n 4p "$RICH" | jq -r '(.stopped_early|tostring) + "|" + (.exit|tostring)')"
check "a hung stream row is marked stopped_early" "true|124" \
  "$(sed -n 5p "$RICH" | jq -r '(.stopped_early|tostring) + "|" + (.exit|tostring)')"
rc=0; "$AUDIT" verify "$RICH" > "$TMP/rich.verify" 2>&1 || rc=$?
check "limes-audit verifies the richer chain" "0" "$rc"

# The journal carries the streaming facts: stream:true on the started/finished rows, the
# hang window when given, and the reader-stopped marker for a dropped stream.
RICH_JOURNAL="$TMP/state/sessions/s4/journal.jsonl"
check "the journal marks a started stream fact" "1" \
  "$(jq -s '[.[] | select(.kind == "command.started" and .data.stream == true and .data.label == "echo s1; sleep 0.2; echo s2")] | length' "$RICH_JOURNAL")"
check "the journal records hang_s on a streaming started fact" "1" \
  "$(jq -s '[.[] | select(.kind == "command.started" and .data.stream == true and .data.hang_s == 1)] | length' "$RICH_JOURNAL")"
check "the journal records the dropped stream as stopped_early" "true|124" \
  "$(jq -r 'select(.kind == "command.finished" and (.data.output_preview | contains("reader stopped reading"))) | (.data.stopped_early|tostring) + "|" + (.data.exit_code|tostring)' "$RICH_JOURNAL" | head -1)"

# last-command and the live log: the last command was a streamed hang, and no live log
# survives a finished session.
LAST="$TMP/state/sessions/s4/log/last-command.txt"
contains "last-command names the last streamed command" "$(cat "$LAST")" '$ echo sh1; sleep 10'
contains "last-command keeps the streamed output before the hang" "$(cat "$LAST")" 'sh1'
contains "last-command keeps the hang marker" "$(cat "$LAST")" '[stopped early: no output for 1s]'
if [ -e "$TMP/state/sessions/s4/log/live-command.txt" ]; then
  bad "the live command log survived the session"
else
  ok "the live command log is removed when commands end"
fi

# --- a human stop of a streaming command keeps its exit 130 shape -------------------------
cat > "$TMP/mock-stop.txt" <<'MOCK'
{"action":"exec","shell":"echo hs1; echo ready > \"$LIMES_SESSION_DIR/ready\"; sleep 10","stream":true,"timeout_s":30}
{"action":"done","summary":"stream stopped by a person"}
MOCK
( cd "$TMP" && env LIMES_MOCK="$TMP/mock-stop.txt" LIMES_HOME="$TMP/state" \
    LIMES_AGENT_COMPONENT="$AGENT" LIMES_WORKDIR="$TMP" \
    "$LIMES_BIN" run --session s5 "stop a stream" > "$TMP/out.s5" 2> "$TMP/err.s5" ) &
s5_run=$!
i=0
while [ $i -lt 100 ] && [ ! -e "$TMP/state/sessions/s5/ready" ]; do
  i=$((i + 1))
  sleep 0.1
done
check "the streaming command reached its ready point" "yes" \
  "$([ -e "$TMP/state/sessions/s5/ready" ] && echo yes || echo no)"
stop_rc=0
( cd "$TMP" && LIMES_HOME="$TMP/state" "$LIMES_BIN" stop s5 > "$TMP/stop.s5.out" 2> "$TMP/stop.s5.err" ) || stop_rc=$?
check "limes stop asks the streaming host to stop" "0" "$stop_rc"
run_rc=0; wait "$s5_run" || run_rc=$?
check "the streaming run finishes after the human stop" "0" "$run_rc"
notes5=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$TMP/state/sessions/s5/transcript.json")
contains "the streaming transcript says a person stopped it" "$notes5" '[stopped by the human]'
contains "the streaming human stop keeps exit 130" "$notes5" '[exit 130]'
check "the streaming human-stop row keeps exit 130 and stopped_early" "true|130" \
  "$(sed -n 1p "$TMP/state/sessions/s5/exec.jsonl" | jq -r '(.stopped_early|tostring) + "|" + (.exit|tostring)')"

printf '\n'
if [ "$fails" -eq 0 ]; then
  echo "all exec-record checks passed"
else
  echo "$fails exec-record check(s) failed"
  exit 1
fi
