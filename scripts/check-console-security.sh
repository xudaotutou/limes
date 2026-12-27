#!/bin/sh
# Security source gate for the MoonBit console (the port of crates/console/tests/security.rs
# and the plan's "only launcher/src spawn, only the console's provider/secret control plane
# names a key, only the allow-listed modules write" rules; updated for ADR 0035, where the
# console itself owns the DB registries and the console-owned secret store).
#
# These are source checks, not behavioural ones: a future change must not silently gain a
# capability outside the module that owns it. Behaviour is covered by the package tests, the
# smoke script and the black-box harness.
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT" || exit 1

fails=0
section_fails=0
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
ok() { printf 'ok   %s\n' "$1"; }
section() { section_fails=$fails; }
section_ok() { [ "$fails" -eq "$section_fails" ] && ok "$1"; }

# Production MoonBit/C sources: test files are allowed to write temp fixtures and name the
# dummy provider key; generated interfaces are not source. `console/db` calls SQLite through
# the community package `moonbit-community/sqlite3` (its vendored SQLite C source lives in
# `.mooncakes/`, outside `console/`), so there is no vendored SQLite source under `console/`
# to exclude: every file this walk finds, including `console/db/*.mbt`, is first-party code.
tmp=$(mktemp -d) || { echo "mktemp failed" >&2; exit 1; }
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
find console -type f \( -name '*.mbt' -o -name '*.c' \) \
  ! -name '*_test.mbt' ! -name '*_wbtest.mbt' ! -name '*.generated.mbt' \
  ! -path '*/_build/*' | sort > "$tmp/sources"
count=$(wc -l < "$tmp/sources" | tr -d ' ')
if [ "$count" -lt 15 ]; then
  bad "source walk found only $count production files (expected the console modules)"
else
  ok "source walk found $count production files"
fi

# 1. Provider-key/secret names belong to the launcher (legacy gateway env and `git.token`),
#    the executable (the legacy setup key path), the provider/MCP control plane (DB
#    registries, secret-file custody and gateway leases), the internal lease handler that
#    returns the one provider a gateway may use, and the person-facing registry/secret
#    endpoints (request/response field names only; they never read secret files). The
#    secret store itself lives in `console/durable/secrets.mbt` (ADR 0037 Phase 3
#    read/health, wave 5 write/delete) and never names a provider-key field; the durable
#    adapter is the only value reader/writer. No other module may name one. The console itself no longer requires a
#    provider.key (ADR 0035): the legacy env/key-file path remains only for console-less
#    Compose and manual gateway deployments.
section
grep -InE 'LIMES_API_KEY|OPENAI_API_KEY|ANTHROPIC_API_KEY|api_key|apiKey' $(cat "$tmp/sources") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/launcher/*|console/src/*|console/core/provider.mbt|console/core/mcp.mbt|console/server/mcp_internal.mbt|console/server/registries.mbt) ;;
        *) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/key-hits"
if [ -s "$tmp/key-hits" ]; then
  while IFS= read -r hit; do bad "provider key/secret name outside the launcher and registry/lease control plane: $hit"; done < "$tmp/key-hits"
fi
section_ok "only launcher, provider/MCP control plane and registry/lease/secret endpoints name provider-key fields"

# 2. Starting a process (the container runtime, probes, the browser, git for skills and repo
#    sources) belongs to the launcher and the executable's setup/start path. The API, core
#    and session packages must not spawn.
section
grep -InE '@process\.(run|spawn|Cmd)|Command::|process\.spawn|system\(|popen\(' $(cat "$tmp/sources") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/launcher/*|console/src/*) ;;
        *) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/spawn-hits"
if [ -s "$tmp/spawn-hits" ]; then
  while IFS= read -r hit; do bad "process spawn outside launcher/setup: $hit"; done < "$tmp/spawn-hits"
fi
section_ok "only launcher/setup spawn processes"

# 3. Writes are allow-listed by owner: the launcher's own records/workspace dirs, the
#    console-owned secret store (<config>/secrets), imported skills (<home>/skills), tool
#    artifacts, the console records, the session crate's human inbox, the console
#    audit/retention, the shared write helpers, and the entry's setup config/secret dirs.
#    The HTTP server and the rest of core must stay read-only. Since ADR 0037 wave 5 the
#    durable adapter owns the console secret store and the tool artifact store (using the
#    async fs as the `@afs` alias), so the write scan covers both `@fs.` and `@afs.` writes.
section
grep -InE '@(fs|afs)\.(open|create|write|write_text|write_binary|remove|remove_file|remove_dir|rename|mkdir|create_dir|chmod|symlink|copy)' $(cat "$tmp/sources") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/launcher/*|console/session/*|console/src/*) ;;
        # The durable adapter owns the retention sweep, the derived MCP catalogs, the
        # console secret store and the tool artifact store (ADR 0037 Phase 2/3): retention
        # only removes ephemeral/, catalogs live under <home>/mcp, secrets under
        # <secrets_dir>, and tool candidates/active under <home>/tools. Core keeps the
        # policy/port and writes no files.
        console/durable/retention.mbt|console/durable/mcp_catalog.mbt|console/durable/secrets.mbt|console/durable/tools.mbt) ;;
        # The control-plane DB package creates the state root and drives SQLite through the
        # community SQLite client (`moonbit-community/sqlite3`); its only `@fs` mutations are
        # creating the state root and preparing the database file, while its other filesystem
        # writes are the one-time legacy importer's `<name>.imported` rename and the database
        # file's 0600 mode (libc `rename`/`chmod` externs, not @fs). SQLite's DB/WAL writes are
        # not @fs calls either, so this entry covers only that directory/file handling.
        console/db/*) ;;
        *) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/write-hits"
if [ -s "$tmp/write-hits" ]; then
  while IFS= read -r hit; do bad "file write outside the allow-listed owner: $hit"; done < "$tmp/write-hits"
fi
section_ok "only allow-listed modules write files"

# 3b. The durable retention sweep removes only disposable ephemeral/ workspace copies: it must
#     not build a path under sessions/ (the record is never in scope). The package tests pin the
#     behaviour; this keeps the capability from silently appearing in a refactor.
section
if grep -nE 'join_path\([^)]*"sessions"|sessions_root|"sessions"' console/durable/retention.mbt 2>/dev/null > "$tmp/retention-hits"; then
  while IFS= read -r hit; do bad "retention names a sessions path: $hit"; done < "$tmp/retention-hits"
fi
if ! grep -q 'EPHEMERAL_DIR' console/durable/retention.mbt 2>/dev/null; then
  bad "retention does not name EPHEMERAL_DIR; its target must be the ephemeral root"
fi
section_ok "retention only targets ephemeral/, never sessions/"

# 4. MoonBack is confined to console/server (the adapter). The module dependency stays in
#    console/moon.mod; no other package may import or mention it in production code.
section
grep -RIn 'moonbitlang/moonback' console --include='moon.pkg' --include='*.mbt' --include='*.c' 2>/dev/null \
  | grep -vE '^console/server/|^console/moon.mod:' \
  | grep -vE '_test\.mbt:|_wbtest\.mbt:' > "$tmp/moonback-hits" || true
if [ -s "$tmp/moonback-hits" ]; then
  while IFS= read -r hit; do bad "MoonBack import outside console/server: $hit"; done < "$tmp/moonback-hits"
fi
if [ -f console/server/moon.pkg ] && grep -q 'moonbitlang/moonback' console/server/moon.pkg; then
  :
else
  bad "console/server/moon.pkg does not import moonbitlang/moonback"
fi
section_ok "MoonBack is confined to console/server"

printf '\n'
if [ "$fails" -eq 0 ]; then
  echo "all console security gates passed"
else
  echo "$fails console security gate(s) failed"
  exit 1
fi
