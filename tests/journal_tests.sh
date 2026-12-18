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
journal=$(LIMES_HOME="$TMP/home" "$LIMES_BIN" journal durable-one)
case "$journal" in
  *cmd-crashed*) ok "journal command exposes host facts" ;;
  *) bad "journal command did not expose the crash fact" ;;
esac

if [ "$fails" -eq 0 ]; then echo "all journal checks passed"; else exit 1; fi
