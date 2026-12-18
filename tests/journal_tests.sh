#!/bin/sh
# Durable journal and explicit resume: the host records facts, the model decides next.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
case "$LIMES_BIN" in
  /*) ;;
  *) LIMES_BIN="$ROOT/$LIMES_BIN" ;;
esac
AGENT=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
[ -x "$LIMES_BIN" ] || { echo "limes missing: $LIMES_BIN" >&2; exit 1; }
[ -f "$AGENT" ] || { echo "agent missing: $AGENT" >&2; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/work" "$TMP/home"
fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }

cat > "$TMP/one.mock" <<'MOCK'
{"action":"done","summary":"first run done"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/one.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-one "initial task" >/dev/null 2>"$TMP/one.err" )
JOURNAL="$TMP/home/sessions/durable-one/journal.jsonl"
if [ -f "$JOURNAL" ] && grep -q '"kind":"session.started"' "$JOURNAL" && grep -q '"kind":"llm.finished"' "$JOURNAL"; then
  ok "the host writes a durable journal"
else
  bad "journal missing or incomplete"
fi
if grep -q '"v":1' "$JOURNAL"; then
  ok "journal lines carry the schema version"
else
  bad "journal lines lost the schema version"
fi
CHECKPOINT="$TMP/home/sessions/durable-one/checkpoints/latest.json"
if [ -f "$CHECKPOINT" ] && grep -q '"journalSeq"' "$CHECKPOINT" && grep -q '"transcriptSha256"' "$CHECKPOINT"; then
  ok "the host writes a checkpoint"
else
  bad "checkpoint missing or incomplete"
fi

# Simulate a process that started a command and died before recording its finish.
python3 - "$JOURNAL" <<'PY'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({
        "ts": 1, "seq": 999, "kind": "command.started",
        "data": {"call_id": "cmd-crashed", "label": "make deploy"},
        "prev": "0" * 64, "hash": "stale",
    }, separators=(",", ":")) + "\n")
PY
cat > "$TMP/two.mock" <<'MOCK'
{"action":"done","summary":"resume reviewed"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/two.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-one --resume >"$TMP/resume.out" 2>"$TMP/resume.err" )
check "explicit --resume reaches the model" "resume reviewed" "$(cat "$TMP/resume.out")"
if grep -q '"kind":"session.resumed"' "$JOURNAL" && grep -q '"call_id":"cmd-crashed"' "$JOURNAL"; then
  ok "resume records the resumed run and preserves the unknown command"
else
  bad "resume did not record the expected facts"
fi
if grep -q '"resume_count":1.*"kind":"session.resumed"' "$JOURNAL"; then
  ok "resume records the resume count"
else
  bad "resume did not record the resume count"
fi
journal=$(LIMES_HOME="$TMP/home" "$LIMES_BIN" journal durable-one)
case "$journal" in
  *cmd-crashed*) ok "journal command exposes host facts" ;;
  *) bad "journal command did not expose the crash fact" ;;
esac

# Background task lifecycle: spawn/wait are recorded, and repeated polls do not duplicate
# the terminal event because the host owns a per-task once-only set.
cat > "$TMP/tasks.mock" <<'MOCK'
{"action":"exec","shell":"true","background":true,"timeout_s":1}
{"action":"task","op":"wait","id":1,"timeout_s":5}
{"action":"done","summary":"background done"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/tasks.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-tasks "run a background task" >/dev/null 2>"$TMP/tasks.err" )
BTASK="$TMP/home/sessions/durable-tasks/journal.jsonl"
if grep -q '"kind":"task.requested"' "$BTASK" && grep -q '"kind":"task.started"' "$BTASK" && grep -q '"kind":"task.finished"' "$BTASK"; then
  ok "background task lifecycle is journaled"
else
  bad "background task lifecycle was not journaled"
fi
if [ "$(grep -c '"kind":"task.finished"' "$BTASK")" = "1" ]; then
  ok "background task terminal fact is written once"
else
  bad "background task terminal fact was duplicated"
fi
cat > "$TMP/exec.mock" <<'MOCK'
{"action":"exec","shell":"true"}
{"action":"done","summary":"command done"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/exec.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-command "run one command" >/dev/null 2>"$TMP/exec.err" )
CMDJOURNAL="$TMP/home/sessions/durable-command/journal.jsonl"
if grep -q '"kind":"command.started"' "$CMDJOURNAL" && grep -q '"workdir":' "$CMDJOURNAL" && \
   grep -q '"kind":"command.finished"' "$CMDJOURNAL" && grep -q '"duration_ms":' "$CMDJOURNAL"; then
  ok "command facts carry workdir and duration_ms"
else
  bad "command facts are missing workdir or duration_ms"
fi

# Sub-agent lifecycle: the child has its own session directory and journal, and the parent
# records the spawned task.
cat > "$TMP/agents.mock" <<'MOCK'
@key=parent {"action":"task","op":"spawn","kind":"agent","spec":"child work","harness":"minimal"}
@key=parent {"action":"task","op":"wait","id":1,"timeout_s":10}
@key=parent {"action":"done","summary":"parent done"}
@key=child work {"action":"done","summary":"child done"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/agents.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --allow-subagents --session durable-agents "parent" >/dev/null 2>"$TMP/agents.err" )
child_journals=$(find "$TMP/home/sessions" -name journal.jsonl -type f | wc -l | tr -d ' ')
if [ "$child_journals" -ge 2 ]; then
  ok "sub-agent gets its own journal"
else
  bad "sub-agent journal was not created"
fi
if grep -Rq '"subagent":true' "$TMP/home/sessions" 2>/dev/null; then
  ok "sub-agent journal is marked as a sub-agent"
else
  bad "sub-agent journal lost its identity"
fi

if [ "$fails" -eq 0 ]; then echo "all journal checks passed"; else exit 1; fi
