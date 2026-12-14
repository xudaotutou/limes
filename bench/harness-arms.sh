#!/bin/sh
# Three arms over the same tasks and the same model: is a harness the model picks when it
# delegates better than a fixed one?
#
#   minimal — the run's own loop, no delegation (`minimal` everywhere)
#   plan    — the plan policy as the root loop, no delegation
#   chosen  — the minimal root loop with sub-agents enabled and the `plan` harness offered,
#             told in one line that delegating to it is allowed. The model decides; the
#             record (`meta.json`, `tasks/index.jsonl`) says what it decided.
#
# This needs a real endpoint: it is the one experiment here that cannot be scripted, because
# the thing under test is the model's choice. Without LIMES_API_KEY/LIMES_MODEL it prints the
# command and exits 0, so `make check` never needs a key.
#
#   LIMES_API_KEY=... LIMES_MODEL=... bench/harness-arms.sh > bench/arms.jsonl
#   BENCH_TASKS="bugfix fizzbuzz" BENCH_ROUNDS=3 bench/harness-arms.sh
#
# enventory: BENCH_BIN, BENCH_COMPONENT (minimal), BENCH_PLAN_COMPONENT, BENCH_ROUNDS,
#           BENCH_TASKS, BENCH_WORK, BENCH_GAP_S, LIMES_*
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
BENCH_BIN=${BENCH_BIN:-$ROOT/target/release/limes}
MINIMAL=${BENCH_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
PLAN=${BENCH_PLAN_COMPONENT:-$ROOT/build/components/limes-harness-plan.component.wasm}
CODE=${BENCH_CODE_COMPONENT:-$ROOT/build/components/limes-harness-code.component.wasm}
VERIFY=${BENCH_VERIFY_COMPONENT:-$ROOT/build/components/limes-harness-verify.component.wasm}
RESEARCH=${BENCH_RESEARCH_COMPONENT:-$ROOT/build/components/limes-harness-research.component.wasm}
MOONBIT_CODE=${BENCH_MOONBIT_COMPONENT:-$ROOT/build/components/limes-harness-code-moonbit.component.wasm}
BENCH_ROUNDS=${BENCH_ROUNDS:-3}
BENCH_GAP_S=${BENCH_GAP_S:-3}
export BENCH_WORK=${BENCH_WORK:-$HERE/work-arms}

if [ ! -x "$BENCH_BIN" ] || [ ! -f "$MINIMAL" ]; then
  echo "build first: make host kernel (missing limes or the minimal component)" >&2
  exit 1
fi
if [ -z "${LIMES_API_KEY:-}" ] && [ "${LIMES_LLM_PROXY:-}" != "1" ]; then
  echo "skip harness arms: no LIMES_API_KEY (or LIMES_LLM_PROXY=1); this experiment needs a model" >&2
  exit 0
fi
if [ -z "${LIMES_MODEL:-}" ]; then
  echo "skip harness arms: set LIMES_MODEL as well" >&2
  exit 0
fi
if [ ! -f "$PLAN" ]; then
  echo "skip harness arms: the plan harness is not built ($PLAN; run make kernel)" >&2
  exit 0
fi

if [ -z "${BENCH_TASKS:-}" ]; then
  BENCH_TASKS=$(ls "$HERE/tasks")
fi

echo "# harness arms on $(hostname), $(date -u +%Y-%m-%dT%H:%M:%SZ), model ${LIMES_MODEL:-?}, rounds $BENCH_ROUNDS" >&2

arm_minimal() {
  BENCH_COMPONENT="$MINIMAL" LIMES_HARNESS_NAME=minimal "$@"
}
arm_plan() {
  BENCH_COMPONENT="$PLAN" LIMES_HARNESS_NAME=plan "$@"
}
arm_code() {
  BENCH_COMPONENT="$CODE" LIMES_HARNESS_NAME=code "$@"
}
arm_verify() {
  BENCH_COMPONENT="$VERIFY" LIMES_HARNESS_NAME=verify "$@"
}
arm_research() {
  BENCH_COMPONENT="$RESEARCH" LIMES_HARNESS_NAME=research "$@"
}
arm_code_moonbit() {
  BENCH_COMPONENT="$MOONBIT_CODE" LIMES_HARNESS_NAME=code-moonbit "$@"
}
arm_chosen() {
  offered="plan=$PLAN"
  [ -f "$CODE" ] && offered="$offered,code=$CODE"
  [ -f "$VERIFY" ] && offered="$offered,verify=$VERIFY"
  [ -f "$RESEARCH" ] && offered="$offered,research=$RESEARCH"
  [ -f "$MOONBIT_CODE" ] && offered="$offered,code-moonbit=$MOONBIT_CODE"
  BENCH_COMPONENT="$MINIMAL" LIMES_HARNESS_NAME=minimal \
    LIMES_HARNESSES="$offered" \
    BENCH_RUN_ARGS="--allow-subagents" \
    BENCH_PROMPT_PREFIX='If the whole task fits one of the offered loops better than the loop you are running, you may hand over the entire task with {"action":"task","op":"spawn","kind":"agent","harness":"<name>","spec":"<the whole task>"} and wait for its summary. Delegation costs tokens on every turn; use it only when the fit is genuinely better.' "$@"
}

run_arm() { # arm-name, then the env assignment function
  arm=$1
  shift
  for task in $BENCH_TASKS; do
    round=1
    while [ "$round" -le "$BENCH_ROUNDS" ]; do
      "$@" sh "$HERE/run.sh" "$arm" "$task" "$round" /dev/stdout
      sleep "$BENCH_GAP_S"
      round=$((round + 1))
    done
  done
}

for arm in ${BENCH_ARMS:-minimal plan code verify research code-moonbit chosen}; do
  case "$arm" in
    minimal) run_arm minimal arm_minimal ;;
    plan) run_arm plan arm_plan ;;
    code) [ -f "$CODE" ] && run_arm code arm_code || echo "skip code: $CODE missing" >&2 ;;
    verify) [ -f "$VERIFY" ] && run_arm verify arm_verify || echo "skip verify: $VERIFY missing" >&2 ;;
    research) [ -f "$RESEARCH" ] && run_arm research arm_research || echo "skip research: $RESEARCH missing" >&2 ;;
    code-moonbit) [ -f "$MOONBIT_CODE" ] && run_arm code-moonbit arm_code_moonbit || echo "skip code-moonbit: $MOONBIT_CODE missing" >&2 ;;
    chosen) run_arm chosen arm_chosen ;;
    *) echo "unknown arm: $arm" >&2; exit 2 ;;
  esac
done
