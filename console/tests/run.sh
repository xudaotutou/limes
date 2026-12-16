#!/bin/sh
# Entry point for the console black-box contract harness.
#
# Runs the MoonBit console candidate against the checked-in golden store under
# console/tests/golden/ and diffs its normalised HTTP, filesystem and
# fake-runtime transcripts.  The in-tree Rust oracle was removed; a Rust
# console binary can still be supplied explicitly with --oracle-bin for
# oracle-vs-candidate parity or --write-golden.  See console/tests/README.md.
#
#   console/tests/run.sh --list
#   console/tests/run.sh                       # candidate-only golden mode (default)
#   console/tests/run.sh --golden              # same, explicit
#   console/tests/run.sh --write-golden --oracle-bin path/to/limes-console
#   console/tests/run.sh --oracle-only --oracle-bin path/to/limes-console
#   console/tests/run.sh --group read
#   console/tests/run.sh --case read/health_public
#   console/tests/run.sh --candidate-bin path/to/limes-console
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
exec python3 "$ROOT/console/tests/contract_harness.py" "$@"
