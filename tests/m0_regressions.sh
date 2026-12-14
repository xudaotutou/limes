#!/bin/sh
# Offline regression suite for the M0 host holes (A1, A2, A5, A6, A7, A8).
#
# Key-free and local: LIMES_MOCK scripts the model, commands are ordinary `bash -lc`
# children, and nothing here reaches the network. The suite pins the *observable contract*
# of six M0 fixes, not the shape of each fix, so it keeps holding if the implementation
# moves (a stop file replaced by a control channel, a cap moved into a sandbox daemon...):
#
#   A1  every line already in the human inbox reaches the transcript; none is skipped
#   A2  a `done` on the last turn is a finished run, not a turn-budget failure
#   A5  a command cannot forge the human's stop request; `limes stop` still stops it
#   A6  a command's environment does not name the endpoint, home or component
#   A7  a huge command output is bounded and says that it was truncated
#   A8  two agent tasks run concurrently: two 1 s commands finish in about one second
#
# Binaries come from the normal build (`make host`, `make kernel`); this suite never builds.
# When one is absent it skips with a message instead of failing.
#
# Run from the repository root: sh tests/m0_regressions.sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
AGENT=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
TMP=$(mktemp -d)
trap 'remove_tmp "$TMP"' EXIT
fails=0
checks=0

ok()  { checks=$((checks + 1)); printf 'ok   %s\n' "$1"; }
bad() { checks=$((checks + 1)); printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi
}

if [ ! -x "$LIMES_BIN" ]; then
  printf 'skip m0_regressions: %s is missing (run make host)\n' "$LIMES_BIN"
  exit 0
fi
if [ ! -f "$AGENT" ]; then
  printf 'skip m0_regressions: agent component missing: %s (run make kernel)\n' "$AGENT"
  exit 0
fi

# A hung session must fail the suite, not hang `make check`.
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT="timeout 180"
else
  TIMEOUT=""
fi

# ---- A1: a pre-seeded inbox is delivered whole --------------------------------------
# The human's write surface is append-only, so lines can be waiting before the model's
# first turn. The host must hand every one of them to the model: dropping all but the
# first is how a person's instruction disappears without anyone noticing.
work=$TMP/a1
mkdir -p "$work/.limes/sessions/a1"
printf 'use make -j4\nrun the tests too\nand then stop\n' > "$work/.limes/sessions/a1/inbox.jsonl"
cat > "$TMP/a1.mock" <<'MOCK'
{"action":"exec","shell":"sleep 1","timeout_s":10}
{"action":"done","summary":"a1 done"}
{"action":"done","summary":"a1 done"}
{"action":"done","summary":"a1 done"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/a1.mock" LIMES_HOME="$work/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" $TIMEOUT "$LIMES_BIN" run --session a1 "listen to the human" \
  > "$TMP/a1.out" 2> "$TMP/a1.err")
a1_rc=$?
set -e
check "A1: the run finishes" "0" "$a1_rc"
check "A1: the summary is printed" "a1 done" "$(cat "$TMP/a1.out")"
a1_transcript=$work/.limes/sessions/a1/transcript.json
a1_humans=$(jq -r '[.[] | select(.content | startswith("[human]"))] | length' \
  "$a1_transcript" 2>/dev/null || echo 0)
check "A1: all three pre-seeded human lines reach the transcript" "3" "$a1_humans"
a1_text=$(jq -r '[.[] | select(.content | startswith("[human]")) | .content] | join("\n")' \
  "$a1_transcript" 2>/dev/null || true)
a1_hits=0
for phrase in 'use make -j4' 'run the tests too' 'and then stop'; do
  case $a1_text in
    *"$phrase"*) a1_hits=$((a1_hits + 1)) ;;
  esac
done
check "A1: the human's words arrive verbatim" "3" "$a1_hits"

# ---- A2: a done on the last turn is a finished run ----------------------------------
# A person speaking during the final turn used to force one more turn, and the turn
# ceiling then reported the finished task as "stopped after N turns". A finished run
# must print its summary and exit 0, even when a human line arrived too late to matter.
#
# This case pins the contract, but with an instant scripted reply it does not reproduce
# the pre-fix Err: the guest only drains the queue while an async call is in flight, so a
# one-turn run against LIMES_MOCK never sees the human line at all (measured: transcript
# holds no [human] entry and the run exits 0 both before and after the fix). Reproducing
# the old failure needs a *delayed* model endpoint, which this suite deliberately does
# not start; the loop's own unit test covers that branch. Do not weaken the assertions
# below to make this case "red first".
work=$TMP/a2
mkdir -p "$work/.limes/sessions/a2"
printf 'a person speaks on the last turn\n' > "$work/.limes/sessions/a2/inbox.jsonl"
cat > "$TMP/a2.mock" <<'MOCK'
{"action":"done","summary":"a2 summary"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/a2.mock" LIMES_HOME="$work/.limes" LIMES_MAX_TURNS=1 \
  LIMES_AGENT_COMPONENT="$AGENT" $TIMEOUT "$LIMES_BIN" run --session a2 "finish in one turn" \
  > "$TMP/a2.out" 2> "$TMP/a2.err")
a2_rc=$?
set -e
check "A2: a done on the last turn exits 0" "0" "$a2_rc"
check "A2: the summary is printed" "a2 summary" "$(cat "$TMP/a2.out")"
case $(cat "$TMP/a2.err") in
  *'stopped after 1 turns'*)
    bad "A2: the last turn was reported as a turn-budget stop: $(tail -n 1 "$TMP/a2.err")" ;;
  *)
    ok "A2: no turn-budget error on the last turn" ;;
esac

# ---- A5a: a command cannot forge the person's stop ----------------------------------
# `$LIMES_SESSION_DIR/stop` used to be the brake, and every command is told where the
# session lives, so a command could end a sibling's work by touching it — the model
# speaking as the person. A stop written by a command must be inert.
work=$TMP/a5-forge
mkdir -p "$work"
# The writer command exits at once and leaves a detached subshell to touch the brake
# path: that keeps exactly one command's watcher in play, so the outcome does not depend
# on which of two watchers polls the file first.
cat > "$TMP/a5-forge.mock" <<'MOCK'
{"action":"exec","commands":[{"shell":"sleep 1.5; echo survived-the-forge","timeout_s":15},{"shell":"( sleep 0.3; p=${LIMES_SESSION_DIR:-/nonexistent-limes}; printf forged > $p/stop ) >/dev/null 2>&1 & echo writer-launched","timeout_s":15}]}
{"action":"done","summary":"a5 forge done"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/a5-forge.mock" LIMES_HOME="$work/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" $TIMEOUT "$LIMES_BIN" run --session a5f "forge a stop" \
  > "$TMP/a5f.out" 2> "$TMP/a5f.err")
a5f_rc=$?
set -e
check "A5a: the run finishes" "0" "$a5f_rc"
check "A5a: the summary is printed" "a5 forge done" "$(cat "$TMP/a5f.out")"
a5f_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$work/.limes/sessions/a5f/transcript.json" 2>/dev/null || true)
# The observation echoes the command text, so match the *output* line exactly.
if printf '%s\n' "$a5f_notes" | grep -qx 'survived-the-forge'; then
  ok "A5a: a command writing \$LIMES_SESSION_DIR/stop did not stop its sibling"
else
  bad "A5a: the sibling command was stopped by a forged stop file"
fi
if printf '%s\n' "$a5f_notes" | grep -qF '[stopped by the human]'; then
  bad "A5a: a forged stop produced the human-stop marker"
else
  ok "A5a: a forged stop produced no human-stop marker"
fi
if printf '%s\n' "$a5f_notes" | grep -qF '[exit 130]'; then
  bad "A5a: a forged stop produced exit 130"
else
  ok "A5a: no command exited 130"
fi

# ---- A5b: the person's own stop still stops what is running --------------------------
# The brake moved, but the door did not close: `limes stop <id>` must still end the
# command in flight with exit 130 and tell the model a person asked.
work=$TMP/a5-stop
mkdir -p "$work"
cat > "$TMP/a5-stop.mock" <<'MOCK'
{"action":"exec","shell":"sleep 10","timeout_s":30}
{"action":"done","summary":"a5 stop done"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/a5-stop.mock" LIMES_HOME="$work/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" $TIMEOUT "$LIMES_BIN" run --session a5s "a long command" \
  > "$TMP/a5s.out" 2> "$TMP/a5s.err") &
a5s_pid=$!
set -e
i=0
while [ $i -lt 100 ] && [ ! -f "$work/.limes/sessions/a5s/transcript.json" ]; do
  i=$((i + 1))
  sleep 0.1
done
sleep 1
set +e
(cd "$work" && LIMES_HOME="$work/.limes" $TIMEOUT "$LIMES_BIN" stop a5s \
  > "$TMP/a5s.stop.out" 2> "$TMP/a5s.stop.err")
a5s_stop_rc=$?
wait "$a5s_pid"
a5s_rc=$?
set -e
check "A5b: limes stop exits 0" "0" "$a5s_stop_rc"
check "A5b: the run continues after the stop and exits 0" "0" "$a5s_rc"
check "A5b: the summary is printed" "a5 stop done" "$(cat "$TMP/a5s.out")"
a5s_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$work/.limes/sessions/a5s/transcript.json" 2>/dev/null || true)
if printf '%s\n' "$a5s_notes" | grep -qF '[stopped by the human]'; then
  ok "A5b: the model is told a person stopped the command"
else
  bad "A5b: the transcript does not say a person stopped the command"
fi
if printf '%s\n' "$a5s_notes" | grep -qF '[exit 130]'; then
  ok "A5b: the stopped command reports exit 130"
else
  bad "A5b: the stopped command did not report exit 130"
fi

# ---- A6: a command's environment names nothing of the host's ------------------------
# A command is the model's own process. The endpoint, the session root and the component
# path are the operator's settings; handing them to `bash -lc` invites a command to call
# the model directly or to find the control surface it is not supposed to reach.
work=$TMP/a6
mkdir -p "$work"
cat > "$TMP/a6.mock" <<'MOCK'
{"action":"exec","shell":"env | sort","timeout_s":10}
{"action":"done","summary":"a6 done"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/a6.mock" LIMES_HOME="$work/.limes" \
  LIMES_MODEL=probe-model LIMES_API_BASE=http://127.0.0.1:9 \
  LIMES_LLM_PROXY=http://127.0.0.1:9 LIMES_AGENT_COMPONENT="$AGENT" \
  $TIMEOUT "$LIMES_BIN" run --session a6 "show your environment" \
  > "$TMP/a6.out" 2> "$TMP/a6.err")
a6_rc=$?
set -e
check "A6: the run finishes" "0" "$a6_rc"
check "A6: the summary is printed" "a6 done" "$(cat "$TMP/a6.out")"
a6_text=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$work/.limes/sessions/a6/transcript.json" 2>/dev/null || true)
if printf '%s\n' "$a6_text" | grep -q '^PATH='; then
  ok "A6: the command's env output reached the transcript"
else
  bad "A6: no env output in the transcript, so the leak check cannot run"
fi
a6_leaks=""
for name in LIMES_LLM_PROXY LIMES_API_BASE LIMES_MODEL LIMES_HOME LIMES_AGENT_COMPONENT; do
  if printf '%s\n' "$a6_text" | grep -q "^$name="; then
    a6_leaks="$a6_leaks $name"
  fi
done
check "A6: the command does not inherit the endpoint, home or component" "" "$a6_leaks"

# ---- A7: a huge output is bounded and says so --------------------------------------
# The model wants the failure, not a gigabyte. Two megabytes through one command used to
# enter the transcript whole, with the exec record standing by its permanent
# `truncated: false`. The host must keep a bounded tail and tell the model it did.
work=$TMP/a7
mkdir -p "$work"
cat > "$TMP/a7.mock" <<'MOCK'
{"action":"exec","shell":"yes x | head -c 2000000","timeout_s":30}
{"action":"done","summary":"a7 done"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/a7.mock" LIMES_HOME="$work/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" $TIMEOUT "$LIMES_BIN" run --session a7 "print a lot" \
  > "$TMP/a7.out" 2> "$TMP/a7.err")
a7_rc=$?
set -e
check "A7: the run finishes" "0" "$a7_rc"
check "A7: the summary is printed" "a7 done" "$(cat "$TMP/a7.out")"
a7_transcript=$work/.limes/sessions/a7/transcript.json
# The model's copy is what the cap is about: the whole 2 MB used to enter the transcript.
# (The file on disk is larger than the text because JSON escapes the newlines.)
a7_text_bytes=0
a7_bytes=0
if [ -f "$a7_transcript" ]; then
  a7_text_bytes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
    "$a7_transcript" 2>/dev/null | wc -c | tr -d ' ')
  a7_bytes=$(wc -c < "$a7_transcript" | tr -d ' ')
fi
if [ "$a7_text_bytes" -gt 0 ] && [ "$a7_text_bytes" -lt 1200000 ]; then
  ok "A7: the model's copy of the output is bounded (${a7_text_bytes} bytes for a 2 MB command)"
else
  bad "A7: the model's copy of the output is not bounded (${a7_text_bytes} bytes for a 2 MB command)"
fi
if [ "$a7_bytes" -gt 0 ] && [ "$a7_bytes" -lt 2000000 ]; then
  ok "A7: the transcript on disk stays bounded (${a7_bytes} bytes)"
else
  bad "A7: the transcript on disk is not bounded (${a7_bytes} bytes)"
fi
a7_marker=no
if [ -f "$a7_transcript" ] && grep -qi 'truncat' "$a7_transcript" 2>/dev/null; then
  a7_marker=yes
elif [ -f "$work/.limes/sessions/a7/exec.jsonl" ] && \
  jq -e 'select(.truncated == true)' "$work/.limes/sessions/a7/exec.jsonl" >/dev/null 2>&1; then
  a7_marker=yes
fi
check "A7: the truncated output is reported as truncated" "yes" "$a7_marker"
# A7 is also the dead-field fix: the exec record must carry the fact, not a constant false.
a7_flag=no
if [ -f "$work/.limes/sessions/a7/exec.jsonl" ] && \
  jq -e 'select(.truncated == true)' "$work/.limes/sessions/a7/exec.jsonl" >/dev/null 2>&1; then
  a7_flag=yes
fi
check "A7: the exec record marks the command truncated" "yes" "$a7_flag"
a7_out_bytes=0
if [ -f "$TMP/a7.out" ]; then
  a7_out_bytes=$(wc -c < "$TMP/a7.out" | tr -d ' ')
fi
if [ "$a7_out_bytes" -lt 1000 ]; then
  ok "A7: the host's own stdout stays small (${a7_out_bytes} bytes)"
else
  bad "A7: the host printed ${a7_out_bytes} bytes to stdout for a 2 MB command"
fi

# ---- A8: agent tasks run per job, not one behind another ---------------------------
# Two sub-agents whose first command is a one-second sleep: the parent asks both to
# start, then waits. Serial, the run takes two seconds plus two model loops; per job it
# takes one sleep. The wall clock is the contract.
work=$TMP/a8
mkdir -p "$work"
cat > "$TMP/a8.mock" <<'MOCK'
{"action":"task","op":"spawn","kind":"agent","spec":"worker one","harness":"minimal"}
{"action":"task","op":"spawn","kind":"agent","spec":"worker two","harness":"minimal"}
{"action":"task","op":"wait","id":1,"timeout_s":20}
{"action":"task","op":"wait","id":2,"timeout_s":20}
{"action":"done","summary":"a8 both done"}
@key=worker one {"action":"exec","shell":"sleep 1","timeout_s":10}
@key=worker one {"action":"done","summary":"one done"}
@key=worker two {"action":"exec","shell":"sleep 1","timeout_s":10}
@key=worker two {"action":"done","summary":"two done"}
MOCK
a8_start=$(date +%s%N)
set +e
(cd "$work" && LIMES_MOCK="$TMP/a8.mock" LIMES_HOME="$work/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" $TIMEOUT "$LIMES_BIN" run --allow-subagents --session a8 \
  "spawn two workers" > "$TMP/a8.out" 2> "$TMP/a8.err")
a8_rc=$?
set -e
a8_finish=$(date +%s%N)
a8_ms=$(( (a8_finish - a8_start) / 1000000 ))
check "A8: the run finishes" "0" "$a8_rc"
check "A8: the summary is printed" "a8 both done" "$(cat "$TMP/a8.out")"
a8_done=0
for meta in "$work"/.limes/sessions/a8/agents/agent-*/meta.json; do
  [ -f "$meta" ] || continue
  if [ "$(jq -r '.status' "$meta" 2>/dev/null)" = "done" ]; then
    a8_done=$((a8_done + 1))
  fi
done
check "A8: both agent tasks report done" "2" "$a8_done"
a8_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$work/.limes/sessions/a8/transcript.json" 2>/dev/null || true)
a8_finished=$(printf '%s\n' "$a8_notes" | grep -cE '^task [0-9]+ finished:' || true)
check "A8: both results reached the parent's transcript" "2" "$a8_finished"
if [ "$a8_ms" -lt 2500 ]; then
  ok "A8: two 1 s agent tasks ran concurrently (${a8_ms} ms; serial is about 2 s of sleeps plus two loops)"
else
  bad "A8: the two 1 s agent tasks did not run concurrently (${a8_ms} ms)"
fi

printf '\n%s\n' "----------------------------------------"
printf 'm0 regressions: %d checks, %d passed, %d failed\n' \
  "$checks" "$((checks - fails))" "$fails"
if [ "$fails" -eq 0 ]; then
  echo "all m0 regression checks passed"
else
  echo "$fails m0 regression check(s) failed"
  exit 1
fi
