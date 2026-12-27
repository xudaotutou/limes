#!/bin/sh
# SQLite layering source gate for the MoonBit console (ADR 0037).
#
# Dependency rules this gate enforces:
#   1. `console/db` is the only package that imports or calls
#      `moonbit-community/sqlite3` (the SQLite adapter).
#   2. `console/core` production code does not import `console/db` and does not
#      reference `@db.`; core owns domain records and ports, the server maps DB rows
#      onto them.
#   2b. `console/core` production code performs no filesystem I/O (`@fs.` or the
#      `@afs.` alias of `moonbitlang/core/async/fs`): the durable layer owns the file
#      reads/writes behind core ports and the remaining launcher file store; fs imports
#      remain allowed only in core test files.
#   3. Direct `@db.` references are confined to the SQLite adapter (`console/db`) and
#      the control-plane repository layer (`console/repo`). `console/core`,
#      `console/durable`, `console/server` and `console/launcher` name neither.
#   4. The server and launcher direct-`@db.` counts are zero and must stay zero
#      (ADR 0037 Phase 3: repositories own the SQLite calls; server/launcher call
#      `console/repo`).
#
# Source checks, not behavioural ones. Test files (`*_test.mbt` / `*_wbtest.mbt`),
# generated `.mbt` sources and README files are excluded from the walk;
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

# ADR 0037 Phase 3 closed the direct-@db debt: `console/repo` is now the only layer
# besides `console/db` that names @db. These ceilings stay at zero; a regression fails.
BASELINE_SERVER_DB=0
BASELINE_LAUNCHER_DB=0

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

# ---- 2b. console/core production code is filesystem-free -----------------------------
# ADR 0037 Phase 3: core owns policy, validation, records and ports; the filesystem
# work lives in the durable layer (`console/durable`) or the launcher file store.
# Test files may create fixtures with @fs; production core must not.
section
grep -HnE '@(fs|afs)\.' $(cat "$tmp/sources") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/core/*) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/core-fs"
if [ -s "$tmp/core-fs" ]; then
  while IFS= read -r hit; do
    bad "console/core production code performs filesystem I/O: $hit"
  done < "$tmp/core-fs"
fi
section_ok "console/core production code uses no filesystem I/O (@fs/@afs)"

# ---- 3. @db references and db imports outside the adapter/repository layer ----------
# Production sources may name @db only in console/db (SQL adapter) and console/repo
# (repositories). Manifests may import limes/console/db in those two packages, and in
# console/server + console/launcher only as a test-only (`for "wbtest"`) block; their
# production files are checked to contain zero `@db.` references below, and an unused
# main-block import fails `moon-check --deny-warn`.
section
grep -Hn '@db\.' $(cat "$tmp/sources") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/db/*|console/repo/*) ;;
        *) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done > "$tmp/stray-db"
grep -Hn 'limes/console/db' $(cat "$tmp/pkgs") 2>/dev/null \
  | while IFS=: read -r file line rest; do
      case "$file" in
        console/db/*|console/repo/*|console/server/moon.pkg|console/launcher/moon.pkg) ;;
        *) printf '%s:%s: %s\n' "$file" "$line" "$rest" ;;
      esac
    done >> "$tmp/stray-db"
if [ -s "$tmp/stray-db" ]; then
  while IFS= read -r hit; do
    bad "direct @db reference outside console/db and console/repo: $hit"
  done < "$tmp/stray-db"
fi
section_ok "@db references are confined to console/db and console/repo"

# ---- 4./5. server and launcher direct-@db must stay at zero ------------------------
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
printf 'info console/server direct @db occurrences: %s (must be 0; call console/repo)\n' \
  "$server_db"
if [ "$server_db" -gt "$BASELINE_SERVER_DB" ]; then
  bad "console/server directly references @db $server_db time(s); call console/repo instead"
fi
section_ok "console/server has no direct @db references ($server_db = 0)"

section
launcher_db=$(count_db_hits console/launcher)
printf 'info console/launcher direct @db occurrences: %s (must be 0; call console/repo)\n' \
  "$launcher_db"
if [ "$launcher_db" -gt "$BASELINE_LAUNCHER_DB" ]; then
  bad "console/launcher directly references @db $launcher_db time(s); call console/repo instead"
fi
section_ok "console/launcher has no direct @db references ($launcher_db = 0)"

printf '\n'
if [ "$fails" -eq 0 ]; then
  echo "all console layer gates passed"
else
  echo "$fails console layer gate(s) failed"
  exit 1
fi
