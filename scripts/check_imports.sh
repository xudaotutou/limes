#!/bin/sh
# The kernel is a WebAssembly component that imports nothing (pure), so the stock
# wasmtime CLI can run it with no custom host and no embedding: that is the invariant
# the whole deployment rests on. Catch drift here instead of at runtime.
set -eu
KERNEL=${LIMES_KERNEL:-build/fixtures/limes-kernel.component.wasm}
AGENT=${LIMES_AGENT_COMPONENT:-build/components/limes-agent.component.wasm}
[ -f "$KERNEL" ] || { echo "kernel not found: $KERNEL" >&2; exit 1; }
command -v wasm-tools >/dev/null 2>&1 || {
  echo "wasm-tools not found: install it or put it on PATH — the import gate needs it" >&2
  exit 1
}
if ! wasm-tools component wit "$KERNEL" >/dev/null 2>&1; then
  echo "$KERNEL is not a WebAssembly component" >&2
  exit 1
fi
imports=$(wasm-tools component wit "$KERNEL" | sed -n 's/^  import \(.*\);/\1/p')
bad=$(printf '%s\n' "$imports" | grep -v '^wasi:' | grep -v '^$' || true)
if [ -n "$bad" ]; then
  echo "the kernel imports non-WASI interfaces:" >&2
  printf '  %s\n' $bad >&2
  exit 1
fi
if [ -n "$imports" ]; then
  printf 'kernel imports WASI only: %s\n' "$(printf '%s' "$imports" | tr '\n' ' ')"
else
  printf 'kernel is a component with no imports (pure), interface: %s\n' \
    "$(wasm-tools component wit "$KERNEL" | sed -n 's/^  export \(.*\);/\1/p' | tr '\n' ' ')"
fi

# ---- the shipped component: exactly the five capabilities, no WASI -------------------
[ -f "$AGENT" ] || { echo "agent component not found: $AGENT" >&2; exit 1; }
agent_imports=$(wasm-tools component wit "$AGENT" | sed -n 's/^  import \(.*\);$/\1/p')
expected="limes:agent/work@0.2.0 limes:agent/control@0.2.0 limes:agent/memory@0.2.0 limes:agent/llm@0.2.0 limes:agent/state@0.2.0"
if [ "$(printf '%s' "$agent_imports" | tr '\n' ' ' | sed 's/ *$//')" != "$expected" ]; then
  echo "the agent component's imports drifted from its capabilities:" >&2
  printf '%s\n' "$agent_imports" >&2
  exit 1
fi
wasi=$(printf '%s\n' "$agent_imports" | grep -c '^wasi:' || true)
if [ "$wasi" -ne 0 ]; then
  echo "the agent component imports WASI ($wasi interfaces); it must not" >&2
  exit 1
fi
printf 'agent imports exactly its five capabilities, no WASI\n'

# ---- every shipped harness: same five capabilities, no WASI -------------------------
for harness in build/components/limes-harness-*.component.wasm; do
  [ -f "$harness" ] || continue
  imports=$(wasm-tools component wit "$harness" | sed -n 's/^  import \(.*\);$/\1/p')
  if [ "$(printf '%s' "$imports" | tr '\n' ' ' | sed 's/ *$//')" != "$expected" ]; then
    echo "$harness imports drifted from the five capabilities:" >&2
    printf '%s\n' "$imports" >&2
    exit 1
  fi
  wasi=$(printf '%s\n' "$imports" | grep -c '^wasi:' || true)
  if [ "$wasi" -ne 0 ]; then
    echo "$harness imports WASI ($wasi interfaces); it must not" >&2
    exit 1
  fi
  printf '%s imports exactly its five capabilities, no WASI\n' "$harness"
done
