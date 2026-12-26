#!/bin/sh
# SQLite layering source gate for the MoonBit console (ADR 0037).
#
# Dependency rules this gate enforces:
#   1. `console/db` is the only package that imports or calls
#      `moonbit-community/sqlite3` (the SQLite adapter).
#   2. `console/core` production code does not import `console/db` and does not
#      reference `@db.`; core owns domain records and ports, the server maps DB rows
#      onto them.
#   3. Direct `@db.` references are confined to `console/db` and the recorded
#      Phase 3 debt in `console/server` and `console/launcher`.
#   4. The server and launcher direct-`@db.` counts do not grow above the recorded
#      baseline. Both must be driven to zero in Phase 3; this gate only prevents the
#      debt from increasing while the adapter migration is pending.
#
# Source checks, not behavioural ones. Test files (`*_test.mbt` / `*_wbtest.mbt`),
# generated `.mbt` sources and `console/core/README.md` are excluded from the walk;
# the core check also scans `console/core/pkg.generated.mbti` so a stale public
# interface cannot keep `@db` types in core.
#
# Conventions follow scripts/check-console-security.sh: ok/bad lines, a failure count,
# and exit 1 on any failure.
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT" || exit 1

fails=0
section_fails=0
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
ok() { printf 'ok   %s\n' "$1"; }
section() { section_fails=$fails; }
section_ok() { [ "$fails" -eq "$section_fails" ] && ok "$1"; }

# Recorded task-47 baseline AFTER moving core's provider/MCP/audit DB reads into the
# server composition layer (before: 121 server, 28 launcher). Phase 3 must drive both
# to zero; until then these are ceilings, not targets. Lower them as debt is removed.
BASELINE_SERVER_DB=131
BASELINE_LAUNCHER_DB=28

tmp=$(mktemp -d) || { echo "mktemp failed" >&2; exit 1; }
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

# Production MoonBit/C sources: test files are allowed to seed/read the DB directly, and
# generated `*.generated.mbt` sources are not first-party. Every manifest is production
# configuration (test-only dependency blocks are not exempt in this gate).
find console -type f \( -name '*.mbt' -o -name '*.c' \) \
  ! -name '*_test.mbt' ! -name '*_wbtest.mbt' ! -name '*.generated.mbt' \
  ! -path '*/_build/*' | sort > "$tmp/sources"
find console -type f -name 'moon.pkg' ! -path '*/_build/*' | sort > "$tmp/pkgs"
count=$(wc -l < "$tmp/sources" | tr -d ' ')
pkgcount=$(wc -l < "$tmp/pkgs" | tr -d ' ')
if [ "$count" -lt 15 ] || [ "$pkgcount" -lt 5 ]; then
  bad "source walk found only $count production files and $pkgcount manifests (expected the console packages)"
else
  ok "source walk found $count production files and $pkgcount package manifests"
fi

# ---- 1. only console/db imports or calls sqlite3 -------------------------------------
section
grep -In 'moonbit-community/sqlite3' $(cat "$tmp/pkgs") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/db/*) ;;
        *) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/sqlite-imports"
grep -InE 'moonbit-community/sqlite3|@sqlite3\.' $(cat "$tmp/sources") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/db/*) ;;
        *) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/sqlite-refs"
cat "$tmp/sqlite-imports" "$tmp/sqlite-refs" > "$tmp/sqlite-hits"
if [ -s "$tmp/sqlite-hits" ]; then
  while IFS= read -r hit; do
    bad "SQLite adapter outside console/db: $hit"
  done < "$tmp/sqlite-hits"
fi
if [ -f console/db/moon.pkg ] && grep -q 'moonbit-community/sqlite3' console/db/moon.pkg; then
  :
else
  bad "console/db/moon.pkg does not import moonbit-community/sqlite3"
fi
section_ok "only console/db imports or references moonbit-community/sqlite3"

# ---- 2. console/core is off console/db ----------------------------------------------
section
grep -HnE '@db\.|limes/console/db|moonbit-community/sqlite3' \
  $(cat "$tmp/sources") $(cat "$tmp/pkgs") console/core/pkg.generated.mbti 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/core/*) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/core-db"
if [ -s "$tmp/core-db" ]; then
  while IFS= read -r hit; do
    bad "console/core production code depends on console/db: $hit"
  done < "$tmp/core-db"
fi
section_ok "console/core production code is off console/db and mentions no @db reference"

# ---- 3. @db references and db imports outside the adapter and recorded debt ---------
section
grep -HnE '@db\.|limes/console/db' $(cat "$tmp/sources") $(cat "$tmp/pkgs") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/db/*|console/server/*|console/launcher/*|console/core/*) ;;
        *) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/stray-db"
if [ -s "$tmp/stray-db" ]; then
  while IFS= read -r hit; do
    bad "console/db dependency outside console/db, console/server and console/launcher: $hit"
  done < "$tmp/stray-db"
fi
section_ok "console/db references are confined to console/db and the recorded server/launcher debt"

# ---- 4./5. server and launcher direct-@db baselines (Phase 3 debt) ------------------
# Count `@db.` occurrences (not grep lines, so two on one line count twice) in each
# production file under the package. Test files are already excluded from `sources`.
count_db_hits() {
  target=$1
  total=0
  while IFS= read -r file; do
    case "$file" in
      "$target"/*)
        if [ -f "$file" ]; then
          n=$(grep -o '@db\.' "$file" 2>/dev/null | wc -l | tr -d ' ')
          total=$((total + n))
        fi
        ;;
    esac
  done < "$tmp/sources"
  printf '%s\n' "$total"
}

section
server_db=$(count_db_hits console/server)
printf 'info console/server direct @db occurrences: %s (baseline ceiling %s; remaining Phase 3 debt, must reach 0)\n' \
  "$server_db" "$BASELINE_SERVER_DB"
if [ "$server_db" -gt "$BASELINE_SERVER_DB" ]; then
  bad "console/server direct @db occurrences increased above baseline: $server_db > $BASELINE_SERVER_DB (Phase 3 must drive this debt to zero; do not add new @db calls)"
elif [ "$server_db" -lt "$BASELINE_SERVER_DB" ]; then
  printf 'info console/server debt decreased; lower BASELINE_SERVER_DB in scripts/check-console-layers.sh\n'
fi
section_ok "console/server direct @db occurrences stay within baseline ($server_db <= $BASELINE_SERVER_DB; Phase 3 target 0)"

section
launcher_db=$(count_db_hits console/launcher)
printf 'info console/launcher direct @db occurrences: %s (baseline ceiling %s; remaining Phase 3 debt, must reach 0)\n' \
  "$launcher_db" "$BASELINE_LAUNCHER_DB"
if [ "$launcher_db" -gt "$BASELINE_LAUNCHER_DB" ]; then
  bad "console/launcher direct @db occurrences increased above baseline: $launcher_db > $BASELINE_LAUNCHER_DB (Phase 3 must drive this debt to zero; do not add new @db calls)"
elif [ "$launcher_db" -lt "$BASELINE_LAUNCHER_DB" ]; then
  printf 'info console/launcher debt decreased; lower BASELINE_LAUNCHER_DB in scripts/check-console-layers.sh\n'
fi
section_ok "console/launcher direct @db occurrences stay within baseline ($launcher_db <= $BASELINE_LAUNCHER_DB; Phase 3 target 0)"

printf '\n'
if [ "$fails" -eq 0 ]; then
  echo "all console layer gates passed"
else
  echo "$fails console layer gate(s) failed"
  exit 1
fi
