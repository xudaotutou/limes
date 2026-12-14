# Benchmark: cost, tokens, turns, and the polling tax

Freehand measures harnesses on official score, per-task cost, tokens and net runtime. We
cannot reproduce its model side (five benchmarks on frontier models), but we can reproduce
the measurement *shape* and the claim that matters most for a harness of this design: **who
sets the command timeout, and what polling costs**.

This suite runs small deterministic tasks whose success is decided by a shell verifier — no
LLM judge, no dataset download — and records for every run:

| field | where it comes from |
|---|---|
| success | the task's `verify.sh` exit status |
| turns | `meta.json` |
| input/output/cached tokens | `meta.json` |
| cost | tokens priced at the model's list price (`report.py`, not the gateway's $0) |
| wall time | measured around `limes run` |

Two configurations, same tasks, same model:

- **default** — the runtime as shipped: the model sets each command's timeout.
- **fixed30** — `LIMES_MAX_COMMAND_TIMEOUT=30` plus an instruction to poll with short
  commands. This is the mini-swe-agent-style fixed cutoff Freehand's Figure 7c is about.

The `long-wait` task is the one that isolates the polling tax: a build script that takes 45
seconds. Under the default policy the model can wait once; under a 30 s cap it must poll.

## Compare harnesses

`bench/compare.sh` runs the same tasks through Limes, Pi, OpenCode and the Command Code
CLI on one model (any OpenAI-compatible endpoint), and `bench/compare_report.py` aggregates
the result. Requires a Command Code Provider API key (`CMD_API_KEY`) and the three CLIs
installed. Results and method: [COMPARE.md](COMPARE.md).

[COMPARE.md](COMPARE.md) is the v0.7.0 comparison, made before the FreeOrbit → Limes rename:
its raw rows in `compare-results.jsonl` keep the old `freeorbit` harness label, which the
report scripts map to `limes`, so regenerating a report from that data still works.

## Run it

```bash
export LIMES_API_KEY=... LIMES_MODEL=... LIMES_API_BASE=...
BENCH_BIN=./target/release/limes BENCH_COMPONENT=./build/components/limes-agent.component.wasm \
BENCH_ROUNDS=3 bench/run-all.sh > bench/results.jsonl
python3 bench/report.py bench/results.jsonl > bench/REPORT.md
```

Everything runs on one machine, offline except for the model endpoint. The model is stated in
the report; results are about the harness, not the model's absolute capability.

## Harness arms: fixed loop vs model choice

`bench/harness-arms.sh` measures whether a loop the model chooses beats a fixed one:

- **minimal**, **plan**, **code**, **verify**, **research**, **code-moonbit** — each profile as
  the root loop;
- **chosen** — minimal root, sub-agents enabled, every available profile offered; the model
  may hand over the whole task and wait. `meta.json` / `tasks/index.jsonl` record the choice.

It needs a real endpoint (the thing under test is the model's choice). Without
`LIMES_API_KEY`/`LIMES_MODEL` it prints a skip and exits 0, so `make check` never needs a key.

```sh
LIMES_API_KEY=... LIMES_MODEL=... bench/harness-arms.sh > bench/arms.jsonl
BENCH_TASKS="bugfix fizzbuzz" BENCH_ROUNDS=3 BENCH_ARMS="minimal code verify chosen" bench/harness-arms.sh
```

A profile ships as a recommended root only if its arm beats `minimal` on success, or matches
it at lower cost, at a pre-registered bar. A component in the tree is not a gate pass.
