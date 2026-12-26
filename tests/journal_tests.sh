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

# An explicit resume with a new task includes the factual briefing and the new task; the
# unknown started operation stays unknown and no retry recommendation is added.
TASK_RESUME="$TMP/home/sessions/durable-task-resume"
TASK_RESUME_JOURNAL="$TASK_RESUME/journal.jsonl"
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/one.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-task-resume "task resume setup" >/dev/null 2>"$TMP/resume-task-setup.err" )
python3 - "$TASK_RESUME_JOURNAL" <<'PY'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({
        "ts": 1, "seq": 999, "kind": "command.started",
        "data": {"call_id": "cmd-crashed-task", "label": "finish deploy"},
        "prev": "0" * 64, "hash": "stale",
    }, separators=(",", ":")) + "\n")
PY
cat > "$TMP/three.mock" <<'MOCK'
{"action":"done","summary":"continued with new task"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/three.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-task-resume --resume "finish the cleanup" \
    >"$TMP/resume-task.out" 2>"$TMP/resume-task.err" )
check "explicit --resume with a new task reaches the model" "continued with new task" "$(cat "$TMP/resume-task.out")"
if python3 - "$TASK_RESUME/memory/transcript.json" "$TASK_RESUME_JOURNAL" <<'PY'
import json, sys
transcript, journal = sys.argv[1:3]
messages = json.load(open(transcript))
prompts = [
    message["content"] for message in messages
    if isinstance(message.get("content"), str)
    and "Durable recovery briefing." in message["content"]
    and "New task from the person:" in message["content"]
]
assert len(prompts) == 1, prompts
prompt = prompts[0]
assert "Original task: task resume setup" in prompt, prompt
assert "cmd-crashed-task" in prompt and "outcome unknown" in prompt, prompt
assert "New task from the person:\nfinish the cleanup\n" in prompt, prompt
assert prompt.index("Durable recovery briefing.") < prompt.index("New task from the person:") < prompt.index("End of briefing."), prompt
lower = prompt.lower()
for word in ["should", "recommend", "safe to retry"]:
    assert word not in lower, (word, prompt)
events = [json.loads(line) for line in open(journal) if line.strip()]
resumed = [event["data"] for event in events if event["kind"] == "session.resumed"]
assert len(resumed) == 1, resumed
assert "New task from the person:" in resumed[-1]["task"], resumed[-1]
assert "finish the cleanup" in resumed[-1]["task"], resumed[-1]
PY
then
  ok "explicit --resume <task> combines the briefing with the new task; unknowns stay unknown"
else
  bad "explicit --resume <task> did not combine the briefing and the new task correctly"
fi

# A session started before the journal existed has no briefing to build. `--resume <task>`
# states that fact and still runs the new task; bare `--resume` keeps refusing it.
LEGACY="$TMP/home/sessions/durable-legacy"
mkdir -p "$LEGACY"
cat > "$TMP/legacy.mock" <<'MOCK'
{"action":"done","summary":"legacy continued"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/legacy.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-legacy --resume "continue the legacy session" \
    >"$TMP/legacy.out" 2>"$TMP/legacy.err" )
check "explicit --resume with a task continues a session that has no journal" "legacy continued" "$(cat "$TMP/legacy.out")"
if python3 - "$LEGACY/memory/transcript.json" "$LEGACY/journal.jsonl" <<'PY'
import json, sys
transcript, journal = sys.argv[1:3]
messages = json.load(open(transcript))
prompts = [
    message["content"] for message in messages
    if isinstance(message.get("content"), str)
    and "No durable recovery briefing is available" in message["content"]
]
assert len(prompts) == 1, prompts
prompt = prompts[0]
assert "no journal exists for this session" in prompt, prompt
assert "New task from the person:\ncontinue the legacy session\n" in prompt, prompt
events = [json.loads(line) for line in open(journal) if line.strip()]
assert [event["kind"] for event in events][0] == "session.started", events
assert "continue the legacy session" in events[0]["data"]["task"], events[0]
PY
then
  ok "a journal-less session gets a factual 'no briefing' note plus the new task"
else
  bad "a journal-less session did not state the missing briefing or lost the new task"
fi
LEGACY_EMPTY="$TMP/home/sessions/durable-legacy-empty"
mkdir -p "$LEGACY_EMPTY"
legacy_rc=0
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/three.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-legacy-empty --resume \
    >"$TMP/legacy-empty.out" 2>"$TMP/legacy-empty.err" ) || legacy_rc=$?
check "bare --resume on a session with no journal still fails" "1" "$legacy_rc"
if grep -q "no journal exists" "$TMP/legacy-empty.err"; then
  ok "bare --resume on a session with no journal names the missing journal"
else
  bad "bare --resume on a session with no journal lost its error"
fi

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
if python3 - "$BTASK" <<'PY'
import json, sys
waits = [
    event["data"]
    for event in (json.loads(line) for line in open(sys.argv[1]) if line.strip())
    if event["kind"] == "task.wait"
]
assert len(waits) == 1, waits
wait = waits[0]
assert wait.get("call_id"), wait
assert wait["task_id"] == 1, wait
assert wait["timeout_s"] == 5, wait
assert isinstance(wait["waited_ms"], int) and wait["waited_ms"] >= 0, wait
assert wait["state"] in ("running", "done", "cancelled", "failed", "error"), wait
PY
then
  ok "background task wait is journaled with its timeout and outcome"
else
  bad "task.wait is missing its call id, task id, timeout, waited_ms or state"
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

# Recovery-start facts: the checkpoint records the unresolved calls, the tasks a `task.wait`
# saw running, and the resume count, all derived from the journal when it was written.
if python3 - "$CHECKPOINT" <<'PY'
import json, sys
checkpoint = json.load(open(sys.argv[1]))
assert checkpoint["resumeCount"] == 1, checkpoint
assert checkpoint["pendingCalls"] == [
    {"kind": "command.started", "call_id": "cmd-crashed", "label": "make deploy"}
], checkpoint["pendingCalls"]
assert checkpoint["waitingTasks"] == [], checkpoint["waitingTasks"]
PY
then
  ok "checkpoint carries the resume count and the unresolved command"
else
  bad "checkpoint lost the resume count or the unresolved command"
fi

cat > "$TMP/waiting.mock" <<'MOCK'
{"action":"exec","shell":"sleep 5","background":true,"timeout_s":5}
{"action":"task","op":"wait","id":1,"timeout_s":1}
{"action":"done","summary":"waited once"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/waiting.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-waiting "wait on a running task" >/dev/null 2>"$TMP/waiting.err" )
WAITCHECKPOINT="$TMP/home/sessions/durable-waiting/checkpoints/latest.json"
if python3 - "$WAITCHECKPOINT" <<'PY'
import json, sys
checkpoint = json.load(open(sys.argv[1]))
assert checkpoint["resumeCount"] == 0, checkpoint
assert checkpoint["waitingTasks"] == [1], checkpoint["waitingTasks"]
started = [call for call in checkpoint["pendingCalls"] if call["kind"] == "task.started"]
assert started and all(call.get("task_id") == 1 for call in started), started
PY
then
  ok "checkpoint records a task that was waited on while running"
else
  bad "checkpoint lost the wait-on-running task fact"
fi

# ---- human delivery facts and resume position (inbox offset) --------------------------
# The inbox is append-only. The host records each delivered line as a `human.message` fact
# before the guest sees it, and a resume continues from the offset in a verified checkpoint:
# an already-consumed line is not delivered again, while a new line still arrives once.
HSESSION="$TMP/home/sessions/durable-human"
HJOURNAL="$HSESSION/journal.jsonl"
HTRANSCRIPT="$HSESSION/memory/transcript.json"
HCHECKPOINT="$HSESSION/checkpoints/latest.json"
cat > "$TMP/human-one.mock" <<'MOCK'
{"action":"exec","shell":"sleep 3","timeout_s":30}
{"action":"done","summary":"first human run done"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/human-one.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-human "talk to me" >"$TMP/human-one.out" 2>"$TMP/human-one.err" ) &
human_pid=$!
sleep 1.2
mkdir -p "$HSESSION/human"
printf 'please keep the old output\n' >> "$HSESSION/human/inbox.jsonl"
wait "$human_pid" || true
if python3 - "$HTRANSCRIPT" "$HJOURNAL" "$HCHECKPOINT" <<'PY'
import hashlib, json, sys
transcript, journal, checkpoint = sys.argv[1:4]
messages = json.load(open(transcript))
humans = [
    message for message in messages
    if isinstance(message.get("content"), str) and message["content"].startswith("[human]")
]
assert len(humans) == 1, humans
events = [json.loads(line) for line in open(journal) if line.strip()]
human_events = [event["data"] for event in events if event["kind"] == "human.message"]
assert len(human_events) == 1, human_events
data = human_events[0]
line = "please keep the old output"
assert data["offset"] > 0, data
assert data["bytes"] == len(line.encode()), data
assert data["sha256"] == hashlib.sha256(line.encode()).hexdigest(), data
assert data["preview"] == line, data
assert json.load(open(checkpoint))["inboxOffset"] == data["offset"], (data, checkpoint)
PY
then
  ok "human delivery is journaled and the checkpoint records the inbox offset"
else
  bad "human.message fact or the checkpoint inboxOffset is wrong"
fi

# A resume with a model that does not wait for a human: the consumed line must not be
# delivered (or journaled) a second time, and the briefing reports the verified checkpoint
# and the delivered count.
cat > "$TMP/human-resume.mock" <<'MOCK'
{"action":"done","summary":"resumed without a human"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/human-resume.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-human --resume >"$TMP/human-resume.out" 2>"$TMP/human-resume.err" )
if python3 - "$HTRANSCRIPT" "$HJOURNAL" <<'PY'
import json, sys
transcript, journal = sys.argv[1:3]
messages = json.load(open(transcript))
humans = [
    message for message in messages
    if isinstance(message.get("content"), str) and message["content"].startswith("[human]")
]
assert len(humans) == 1, humans
briefings = [
    message["content"] for message in messages
    if isinstance(message.get("content"), str) and "Durable recovery briefing." in message["content"]
]
assert briefings, "no recovery briefing reached the model"
briefing = briefings[-1]
assert "Latest checkpoint:" in briefing, briefing
assert "; verified against the transcript and journal" in briefing, briefing
assert "Human messages recorded as delivered: 1." in briefing, briefing
events = [json.loads(line) for line in open(journal) if line.strip()]
assert sum(1 for event in events if event["kind"] == "human.message") == 1, events
assert sum(1 for event in events if event["kind"] == "session.resumed") == 1, events
PY
then
  ok "resume does not re-deliver a consumed human line and the briefing says verified"
else
  bad "resume duplicated the human line or lost the verified briefing"
fi

# A new human line written after the resume is delivered once and journaled with its own
# offset, length and digest; the earlier line is still delivered only once.
cat > "$TMP/human-two.mock" <<'MOCK'
{"action":"exec","shell":"sleep 3","timeout_s":30}
{"action":"done","summary":"second human run done"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/human-two.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-human --resume >"$TMP/human-two.out" 2>"$TMP/human-two.err" ) &
human2_pid=$!
sleep 1.2
printf 'and now keep it short\n' >> "$HSESSION/human/inbox.jsonl"
wait "$human2_pid" || true
if python3 - "$HTRANSCRIPT" "$HJOURNAL" <<'PY'
import hashlib, json, sys
transcript, journal = sys.argv[1:3]
messages = json.load(open(transcript))
humans = [
    message for message in messages
    if isinstance(message.get("content"), str) and message["content"].startswith("[human]")
]
assert len(humans) == 2, humans
events = [json.loads(line) for line in open(journal) if line.strip()]
human_events = [event["data"] for event in events if event["kind"] == "human.message"]
assert len(human_events) == 2, human_events
first = "please keep the old output"
second = "and now keep it short"
assert human_events[1]["offset"] == len((first + "\n" + second + "\n").encode()), human_events
assert human_events[1]["bytes"] == len(second.encode()), human_events
assert human_events[1]["sha256"] == hashlib.sha256(second.encode()).hexdigest(), human_events
assert human_events[1]["preview"] == second, human_events
assert sum(1 for event in events if event["kind"] == "session.resumed") == 2, events
PY
then
  ok "a new human line after resume is delivered once and journaled"
else
  bad "the new human line after resume was lost, duplicated or mis-journaled"
fi

# A stale checkpoint (transcript edited after the last checkpoint) is refused: the briefing
# says `stale` and the inbox is read from byte 0 again, so the old line is delivered a second
# time (at-least-once: a duplicate, never a loss).
STALE="$TMP/home/sessions/durable-stale"
STALEJOURNAL="$STALE/journal.jsonl"
STALETRANSCRIPT="$STALE/memory/transcript.json"
mkdir -p "$STALE/human"
printf 'the first stale message\n' > "$STALE/human/inbox.jsonl"
cat > "$TMP/stale-one.mock" <<'MOCK'
{"action":"exec","shell":"sleep 1","timeout_s":30}
{"action":"done","summary":"stale setup done"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/stale-one.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-stale "stale setup" >"$TMP/stale-one.out" 2>"$TMP/stale-one.err" )
# An extra trailing newline is still valid JSON but no longer the digest the checkpoint saw.
printf '\n' >> "$STALETRANSCRIPT"
cat > "$TMP/stale-resume.mock" <<'MOCK'
{"action":"exec","shell":"sleep 1","timeout_s":30}
{"action":"done","summary":"stale resumed"}
MOCK
( cd "$TMP/work" && \
  LIMES_MOCK="$TMP/stale-resume.mock" LIMES_HOME="$TMP/home" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session durable-stale --resume >"$TMP/stale-resume.out" 2>"$TMP/stale-resume.err" )
if python3 - "$STALETRANSCRIPT" "$STALEJOURNAL" <<'PY'
import json, sys
transcript, journal = sys.argv[1:3]
messages = json.load(open(transcript))
humans = [
    message for message in messages
    if isinstance(message.get("content"), str) and message["content"].startswith("[human]")
]
assert len(humans) == 2, humans
briefings = [
    message["content"] for message in messages
    if isinstance(message.get("content"), str) and "Durable recovery briefing." in message["content"]
]
assert briefings, "no recovery briefing reached the model"
briefing = briefings[-1]
assert "; stale (checkpoint transcript digest is stale)" in briefing, briefing
assert "; verified against the transcript and journal" not in briefing, briefing
events = [json.loads(line) for line in open(journal) if line.strip()]
assert sum(1 for event in events if event["kind"] == "human.message") == 2, events
PY
then
  ok "a stale checkpoint resets the inbox offset and the briefing says stale"
else
  bad "a stale checkpoint was trusted or the briefing did not say stale"
fi

if python3 - "$TMP/home/sessions" <<'PY'
import json, os, sys

def expected(path):
    events = [json.loads(line) for line in open(path) if line.strip()]
    finished_calls = {
        event["data"]["call_id"]
        for event in events
        if event["kind"].endswith(".finished") and event["data"].get("call_id")
    }
    finished_tasks = {
        event["data"]["task_id"]
        for event in events
        if event["kind"] == "task.finished" and isinstance(event["data"].get("task_id"), int)
    }
    pending = []
    for event in events:
        kind = event["kind"]
        data = event["data"]
        if not kind.endswith(".started") or not data.get("call_id"):
            continue
        resolved = data["call_id"] in finished_calls or (
            kind.startswith("task.") and data.get("task_id") in finished_tasks
        )
        if resolved:
            continue
        call = {"kind": kind, "call_id": data["call_id"]}
        if isinstance(data.get("task_id"), int):
            call["task_id"] = data["task_id"]
        if isinstance(data.get("label"), str):
            call["label"] = data["label"][:200]
        pending.append(call)
    waiting = sorted({
        event["data"]["task_id"]
        for event in events
        if event["kind"] == "task.wait"
        and event["data"].get("state") == "running"
        and isinstance(event["data"].get("task_id"), int)
        and event["data"]["task_id"] not in finished_tasks
    })
    resume = sum(1 for event in events if event["kind"] == "session.resumed")
    return {"resumeCount": resume, "pendingCalls": pending, "waitingTasks": waiting}

sessions = sys.argv[1]
checked = 0
saw_waiting = False
for name in sorted(os.listdir(sessions)):
    directory = os.path.join(sessions, name)
    journal = os.path.join(directory, "journal.jsonl")
    checkpoint = os.path.join(directory, "checkpoints", "latest.json")
    if not (os.path.isfile(journal) and os.path.isfile(checkpoint)):
        continue
    got = json.load(open(checkpoint))
    want = expected(journal)
    for key, value in want.items():
        assert got.get(key) == value, (name, key, got.get(key), value)
    checked += 1
    saw_waiting = saw_waiting or bool(want["waitingTasks"])
assert checked >= 4, checked
assert saw_waiting, "no checkpoint contained a waiting task"
PY
then
  ok "checkpoint recovery facts match the journal for every session"
else
  bad "checkpoint recovery facts drifted from the journal"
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
PARENT_JOURNAL="$TMP/home/sessions/durable-agents/journal.jsonl"
CHILD_JOURNAL=$(find "$TMP/home/sessions/durable-agents/agents" -name journal.jsonl -type f 2>/dev/null | head -n 1 || true)
if [ -n "$CHILD_JOURNAL" ] && python3 - "$PARENT_JOURNAL" "$CHILD_JOURNAL" <<'PY'
import json, sys

def events(path):
    return [json.loads(line) for line in open(path) if line.strip()]

parent, child = events(sys.argv[1]), events(sys.argv[2])
spawned = [
    event["data"]
    for event in parent
    if event["kind"] == "task.started" and event["data"].get("kind") == "agent"
]
assert len(spawned) == 1, spawned
call_id = spawned[0]["call_id"]
started = [event["data"] for event in child if event["kind"] == "session.started"]
assert started, child
data = started[0]
assert data.get("subagent") is True, data
assert data.get("parent") == "durable-agents", data
assert data.get("parent_call_id") == call_id, (data, call_id)
PY
then
  ok "sub-agent session.started names its parent session and spawn call"
else
  bad "sub-agent session.started is missing parent or parent_call_id"
fi

if [ "$fails" -eq 0 ]; then echo "all journal checks passed"; else exit 1; fi
