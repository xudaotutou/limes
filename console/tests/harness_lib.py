"""Shared plumbing for the Limes console black-box contract harness.

The harness starts the Rust console (the behaviour oracle) and the MoonBit
console (the candidate) under identical environments and isolated fixture
homes, sends both the same raw HTTP requests, and diffs the normalised
transcripts.

Design notes that matter when reading or extending this file:

- Requests are hand-written over a TCP socket, not sent through urllib or
  http.client: those normalise '..' and '%2f' in a path, and the traversal
  cases must deliver the bytes exactly as an attacker would.
- The server is started on a free, explicitly chosen port and readiness is
  probed with a real HTTP request, not by parsing stdout.  The Rust binary
  flushes its 'listening on' line immediately, but the MoonBit runtime does
  not flush block-buffered stdout when it is a pipe; the announcement contract
  is covered separately by the startup announcement case.
- All normalisation (home paths, ports, generated session ids, timestamps,
  retention clock fields) happens once, after a side has run, so every case
  can be written as a single plain scenario that runs on both binaries.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import select
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = TESTS_DIR.parents[1]

# Default binary locations.  LIMES_CONTRACT_ORACLE_BIN / LIMES_CONTRACT_CANDIDATE_BIN
# override them; the runner resolves the candidate from the newest of the two
# locations the build recipes produce.
ORACLE_DEFAULT = REPO_ROOT / "target" / "debug" / "limes-console"
CANDIDATE_DEFAULT = (
    REPO_ROOT / "_build" / "native" / "release" / "build" / "limes" / "console" / "src" / "src.exe"
)
CANDIDATE_BUILD_OUTPUT = REPO_ROOT / "build" / "console" / "limes-console"
CANDIDATE_DEBUG = (
    REPO_ROOT / "_build" / "native" / "debug" / "build" / "limes" / "console" / "src" / "src.exe"
)

# The shared bearer token the harness starts the console with.  The console is
# single-person: this one token authenticates every /api request and the default
# person label (LIMES_PERSON_LABEL) is "person".
TOKEN = "test-token-2f8c1d7a"

# Fixed fixture timestamps, so both sides report identical numbers.
OLD_MTIME = 1700000000  # 2023-11-14, far older than any retention threshold used
FIXED_TS = 1700000100

FAKE_PROVIDER_KEY = "sk-contract-test-do-not-leak-4f2b"

# --- structured store (console.db) --------------------------------------------------------
# Phase 1 moved launches, console audit rows and file-fact metadata out of
# append-only JSONL files into <home>/console.db (SQLite WAL).  Launch and
# audit seeding still writes the legacy files before startup, so the cases
# exercise the one-time legacy import; assertions read the DB through the
# helpers below.  In the transcript the DB is represented logically as
# files["console.db"] (and the tree entry) only when it holds rows, mirroring
# the old append-only files that did not exist until something was written;
# the physical SQLite file and its transient WAL/SHM sidecars are not compared.
CONTROL_DB_FILE = "console.db"
CONTROL_DB_TABLES = ("launches", "console_audit", "file_sessions", "sources", "artifacts")
# ADR 0035 registry tables (schema v5+, now v7 with the ADR 0037 outbox): console-managed providers/MCP servers/secrets/skills
# and the toolhost singleton. They enter the transcript only when they hold rows, so cases
# that never touch a registry keep their existing files snapshot unchanged.
REGISTRY_DB_TABLES = (
    "providers",
    "provider_sessions",
    "mcp_servers",
    "mcp_server_sessions",
    "skills",
    "secrets",
    "toolhost",
)
CONTROL_DB_SIDECAR_BASENAMES = frozenset(
    {CONTROL_DB_FILE + suffix for suffix in ("-wal", "-shm", "-journal")}
)
# Legacy JSON files renamed by the one-time importer are inert migration
# residue: the DB rows are the contract; if a legacy file were left un-renamed
# it would still show up in the transcript and fail the golden.
LEGACY_IMPORTED_BASENAMES = frozenset(
    {
        "launches.jsonl.imported",
        "console-audit.jsonl.imported",
        "sources.json.imported",
        "artifacts.json.imported",
    }
)
LEGACY_LAUNCHES_FILE = "launches.jsonl"

# --- fixture texts (mirroring crates/console/tests/common/mod.rs) ------------------------

TRANSCRIPT = """[
    {"role":"system","content":"you are an agent"},
    {"role":"user","content":"tidy the build"},
    {"role":"assistant","content":"{\\"action\\":\\"exec\\",\\"shell\\":\\"make\\"}"},
    {"role":"user","content":"\\n[exit 0]\\nbuild ok"},
    {"role":"user","content":"[human] use make -j4"},
    {"role":"user","content":"[turn 1 | 5 msgs | 3s]"}
]"""

LEDGER = """{"id":1,"event":"start","kind":"shell","at":"log/tasks/1.log"}
{"id":1,"event":"end","kind":"shell","at":"log/tasks/1.log","state":"done","exit":0,"output":""}
{"id":2,"event":"start","kind":"agent","at":"agents/agent-2"}
{"id":2,"event":"end","kind":"agent","at":"agents/agent-2","state":"cancelled"}
"""

# A richer session record: canonical memory/transcript.json (content blocks and
# unknown roles), exec.jsonl for the session and a sub-agent, and a task ledger
# with harnesses, errors and a torn last line.
RICH_TRANSCRIPT = """[
    {"role":"system","content":"you are an agent"},
    {"role":"user","content":"refactor the parser"},
    {"role":"assistant","content":[{"type":"text","text":"I will inspect the tree."},{"type":"text","text":"Then run the tests."}]},
    {"role":"user","content":"$ ls\\nsrc  tests"},
    {"role":"user","content":"[human] focus on parser.rs"},
    {"role":"user","content":"[turn 2 | 9 msgs | 7s]"},
    {"role":"critic","content":"a role the crate does not know"}
]"""

RICH_LEGACY_TRANSCRIPT = """[
    {"role":"system","content":"LEGACY-TRANSCRIPT-SHOULD-NOT-WIN"}
]"""

RICH_EXEC = """{"ts":210,"shell":"ls -la","exit":0,"duration_ms":12,"prev":"0000","hash":"aaaa"}
{"ts":212,"shell":"sleep 30","stopped_early":true,"duration_ms":40,"prev":"aaaa","hash":"bbbb"}
not-json-torn-line
"""

RICH_AGENT_EXEC = """{"ts":211,"shell":"cargo test -p limes-session","exit":0,"duration_ms":900,"prev":"0000","hash":"cccc"}
"""

RICH_LEDGER = """{"id":1,"event":"start","kind":"agent","at":"agents/agent-1","harness":"plan"}
{"id":1,"event":"end","kind":"agent","at":"agents/agent-1","state":"done","output":"planned it"}
{"id":2,"event":"start","kind":"shell","at":"log/tasks/2.out","harness":null}
{"id":2,"event":"end","kind":"shell","at":"log/tasks/2.out","state":"done","output":"log/tasks/2.out","exit":0}
{"id":3,"event":"end","kind":"shell","at":"log/tasks/3.out","state":"failed","error":"boom"}
{"id":4,"event":"start","kind":"shell","at":"log/tasks/4.log"}
torn-line
"""

UI_INDEX = (
    '<!DOCTYPE html><html><body><div id="app"></div>'
    '<script type="module" src="app.js"></script></body></html>'
)
UI_APP_JS = "// the luna console module\nexport const ready = true;\n"


# --- small utilities ----------------------------------------------------------------------

def now_seconds() -> int:
    return int(time.time())


def compact_json(value) -> str:
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


# --- console.db readers -------------------------------------------------------------------

def _checked_control_table(table: str) -> str:
    if table not in CONTROL_DB_TABLES and table not in REGISTRY_DB_TABLES:
        raise ValueError(
            f"unknown console.db table {table!r}; expected one of "
            f"{', '.join(CONTROL_DB_TABLES + REGISTRY_DB_TABLES)}"
        )
    return table


def _open_control_db(path: Path) -> sqlite3.Connection:
    """Open an existing console.db for reading without creating it.

    A read-only URI cannot create the WAL/SHM sidecars; while the console holds
    the DB open they exist and the read-only connection sees committed WAL
    rows.  If the read-only open fails (for example a missing -shm), fall back
    to a normal connection to the same existing file; callers check
    `path.is_file()` first, so this never creates a DB on a negative check.
    """
    conn = None
    try:
        conn = sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True, timeout=5.0)
        conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
        conn.execute("PRAGMA busy_timeout=5000")
        return conn
    except sqlite3.Error:
        if conn is not None:
            try:
                conn.close()
            except sqlite3.Error:
                pass
        conn = sqlite3.connect(str(path), timeout=5.0)
        conn.execute("PRAGMA busy_timeout=5000")
        return conn


def _control_db_rows(conn: sqlite3.Connection, table: str):
    """Read one logical table, in the order the old JSONL/file readers used."""
    if table == "launches":
        # record_json is the exact launch-record JSON line.
        rows = conn.execute("SELECT record_json FROM launches ORDER BY seq ASC").fetchall()
        out = []
        for (record_json,) in rows:
            try:
                out.append(json.loads(record_json))
            except Exception:
                out.append({"_raw": record_json})
        return out
    if table == "console_audit":
        rows = conn.execute(
            "SELECT ts, user, action, session, ok FROM console_audit ORDER BY seq ASC"
        ).fetchall()
        return [
            {"ts": ts, "user": user, "action": action, "session": session, "ok": bool(ok)}
            for ts, user, action, session, ok in rows
        ]
    if table == "file_sessions":
        rows = conn.execute("SELECT session, mode FROM file_sessions ORDER BY session ASC").fetchall()
        return [{"session": session, "mode": mode} for session, mode in rows]
    if table == "sources":
        rows = conn.execute(
            "SELECT id, session, kind, title, path, bytes, sha256, original_name, created_at "
            "FROM sources ORDER BY rowid ASC"
        ).fetchall()
        columns = (
            "id",
            "session",
            "kind",
            "title",
            "path",
            "bytes",
            "sha256",
            "original_name",
            "created_at",
        )
        return [dict(zip(columns, row)) for row in rows]
    if table == "artifacts":
        rows = conn.execute(
            'SELECT id, session, title, path, bytes, sha256, "from", created_at '
            "FROM artifacts ORDER BY created_at ASC, id ASC"
        ).fetchall()
        columns = ("id", "session", "title", "path", "bytes", "sha256", "from", "created_at")
        return [dict(zip(columns, row)) for row in rows]
    if table in REGISTRY_DB_TABLES:
        columns = [row[1] for row in conn.execute(f"PRAGMA table_info({table})").fetchall()]
        if not columns:
            return []
        if "name" in columns:
            order = "name ASC"
        elif "session" in columns:
            order = "session ASC"
        else:
            order = "rowid ASC"
        quoted = ", ".join('"' + column.replace('"', '""') + '"' for column in columns)
        rows = conn.execute(
            f"SELECT {quoted} FROM {table} ORDER BY {order}"
        ).fetchall()
        return [dict(zip(columns, row)) for row in rows]
    raise ValueError(f"unknown console.db table {table!r}")


def read_control_db_table(home, table: str):
    """Rows of one console.db table; a missing DB file (or table) reads as []."""
    _checked_control_table(table)
    path = Path(home) / CONTROL_DB_FILE
    if not path.is_file():
        return []
    conn = _open_control_db(path)
    try:
        try:
            return _control_db_rows(conn, table)
        except sqlite3.OperationalError as error:
            if "no such table" in str(error).lower():
                return []
            raise
    finally:
        conn.close()


def count_control_db_table(home, table: str) -> int:
    """Row count for one console.db table; a missing DB file (or table) is 0."""
    _checked_control_table(table)
    path = Path(home) / CONTROL_DB_FILE
    if not path.is_file():
        return 0
    conn = _open_control_db(path)
    try:
        try:
            row = conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()
        except sqlite3.OperationalError as error:
            if "no such table" in str(error).lower():
                return 0
            raise
        return int(row[0]) if row is not None else 0
    finally:
        conn.close()


def control_db_legacy_imported(home) -> bool:
    """True when console.db exists and its one-time legacy importer has run."""
    path = Path(home) / CONTROL_DB_FILE
    if not path.is_file():
        return False
    conn = _open_control_db(path)
    try:
        row = conn.execute("SELECT value FROM meta WHERE key = 'legacy_imported'").fetchone()
        return row is not None and row[0] == "1"
    except sqlite3.OperationalError:
        return False
    finally:
        conn.close()


def insert_control_db_launch(home, record: dict) -> None:
    """Insert one launch row directly, for fixture seeding after the one-time import.

    A legacy ``launches.jsonl`` append after the importer has already run is
    inert (the importer is guarded by ``meta['legacy_imported']``), so a
    mid-scenario fixture that needs a new launch record writes the same row the
    console's append would: ``record_json`` is the exact record JSON and
    ``ts``/``session``/``request_id`` are the extracted index columns.
    """
    ts = record.get("ts")
    session = record.get("session")
    if not isinstance(ts, int) or isinstance(ts, bool) or not isinstance(session, str):
        raise ValueError("launch record needs integer ts and string session")
    request_id = record.get("request_id")
    if not isinstance(request_id, str):
        request_id = None
    path = Path(home) / CONTROL_DB_FILE
    conn = sqlite3.connect(str(path), timeout=5.0)
    try:
        conn.execute("PRAGMA busy_timeout=5000")
        conn.execute(
            "INSERT INTO launches (ts, session, request_id, record_json) VALUES (?, ?, ?, ?)",
            (ts, session, request_id, compact_json(record)),
        )
        conn.commit()
    finally:
        conn.close()


def snapshot_control_db(home) -> dict:
    """All logical console.db tables ({} when the DB file does not exist)."""
    path = Path(home) / CONTROL_DB_FILE
    if not path.is_file():
        return {}
    conn = _open_control_db(path)
    try:
        out = {}
        for table in CONTROL_DB_TABLES:
            try:
                out[table] = _control_db_rows(conn, table)
            except sqlite3.OperationalError as error:
                if "no such table" in str(error).lower():
                    out[table] = []
                else:
                    raise
        for table in REGISTRY_DB_TABLES:
            try:
                rows = _control_db_rows(conn, table)
            except sqlite3.OperationalError as error:
                if "no such table" in str(error).lower():
                    rows = []
                else:
                    raise
            if rows:
                out[table] = rows
        return out
    finally:
        conn.close()


# --- DNS names (mirroring launcher.rs pod_name / session_label_value) ---------------------

def stable_hash_hex(value: str) -> str:
    """8 lowercase hex characters from FNV-1a 64-bit, as the Rust launcher does."""
    digest = 0xCBF29CE484222325
    for byte in value.encode("utf-8"):
        digest ^= byte
        digest = (digest * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"{digest:016x}"[:8]


def dns_escape(value: str, max_len: int) -> str:
    out = []
    for ch in value:
        lowered = ch.lower()
        if lowered.isascii() and (lowered.islower() or lowered.isdigit()):
            out.append(lowered)
        else:
            out.append("-")
    out = "".join(out).strip("-")
    if not out:
        out = "session"
    if len(out) > max_len:
        digest = stable_hash_hex(value)
        keep = max(max_len - len(digest) - 1, 1)
        out = out[:keep].rstrip("-")
        out = f"{out}-{digest}"
    return out


def pod_name_for(session: str) -> str:
    return "limes-" + dns_escape(session, 63 - len("limes-"))


def session_label_for(session: str) -> str:
    return dns_escape(session, 63)


# --- raw HTTP client ----------------------------------------------------------------------

class HttpError(Exception):
    pass


class HttpResponse:
    def __init__(self, status, headers, body: bytes, elapsed: float = 0.0):
        self.status = status
        self.headers = headers  # lowercased names -> value
        self.body = body
        self.elapsed = elapsed

    def text(self) -> str:
        return self.body.decode("utf-8", "replace")

    def json(self):
        return json.loads(self.text())

    def json_or(self, default=None):
        try:
            return self.json()
        except Exception:
            return default

    def header(self, name: str, default=None):
        return self.headers.get(name.lower(), default)


def _read_response(sock: socket.socket, method: str) -> tuple[int, dict, bytes]:
    buf = b""
    sock.settimeout(10.0)
    while b"\r\n\r\n" not in buf:
        try:
            chunk = sock.recv(65536)
        except socket.timeout:
            raise HttpError("timed out waiting for response headers")
        if not chunk:
            if not buf:
                raise HttpError("connection closed before a response was received")
            break
        buf += chunk
    head, sep, rest = buf.partition(b"\r\n\r\n")
    if not sep:
        raise HttpError(f"malformed HTTP response (no header terminator): {head[:120]!r}")
    lines = head.decode("latin-1").split("\r\n")
    if not lines or not lines[0].strip():
        raise HttpError("malformed HTTP response: empty status line")
    parts = lines[0].split()
    if len(parts) < 2 or not parts[1].isdigit():
        raise HttpError(f"malformed HTTP status line: {lines[0]!r}")
    status = int(parts[1])
    headers: dict[str, str] = {}
    for line in lines[1:]:
        if ":" in line:
            name, value = line.split(":", 1)
            headers[name.strip().lower()] = value.strip()

    body = rest
    if method.upper() == "HEAD" or status in (204, 304):
        return status, headers, b""

    def read_more() -> bytes:
        try:
            return sock.recv(65536)
        except socket.timeout:
            raise HttpError("timed out reading the response body")

    if "content-length" in headers:
        length = int(headers["content-length"])
        while len(body) < length:
            chunk = read_more()
            if not chunk:
                break
            body += chunk
        body = body[:length]
    elif "chunked" in headers.get("transfer-encoding", "").lower():
        out = bytearray()
        data = body
        while True:
            while b"\r\n" not in data:
                chunk = read_more()
                if not chunk:
                    raise HttpError("connection closed inside a chunked body")
                data += chunk
            size_line, _, data = data.partition(b"\r\n")
            try:
                size = int(size_line.split(b";")[0].strip(), 16)
            except ValueError:
                raise HttpError(f"bad chunk size: {size_line[:40]!r}")
            if size == 0:
                break
            while len(data) < size + 2:
                chunk = read_more()
                if not chunk:
                    break
                data += chunk
            out += data[:size]
            data = data[size + 2 :]
        body = bytes(out)
    else:
        # No length and not chunked: the response is delimited by connection
        # close.  Read what arrives; an idle keep-alive socket is a protocol
        # error, but returning what little we have gives a better diff than a
        # hard crash.
        sock.settimeout(2.0)
        try:
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                body += chunk
        except socket.timeout:
            pass
    return status, headers, body


def raw_request(
    host: str,
    port: int,
    method: str,
    path: str,
    *,
    token: str | None = None,
    headers: dict | None = None,
    body=None,
    timeout: float = 10.0,
) -> HttpResponse:
    """Send one HTTP/1.1 request with 'path' on the wire exactly as given."""
    if isinstance(path, str):
        target = path.encode("utf-8")
    else:
        target = path
    request_headers: list[tuple[str, str]] = [
        ("Host", "console.test"),
        ("Connection", "close"),
    ]
    if headers:
        request_headers.extend(headers.items())
    if token is not None:
        request_headers.append(("Authorization", f"Bearer {token}"))
    payload = b""
    if body is not None:
        if isinstance(body, bytes):
            payload = body
        elif isinstance(body, str):
            payload = body.encode("utf-8")
        else:
            payload = compact_json(body).encode("utf-8")
        request_headers.append(("Content-Type", "application/json"))
        request_headers.append(("Content-Length", str(len(payload))))
    head = f"{method} {target.decode('latin-1')} HTTP/1.1\r\n".encode("latin-1")
    for name, value in request_headers:
        head += f"{name}: {value}\r\n".encode("latin-1")
    head += b"\r\n"
    started = time.monotonic()
    sock = socket.create_connection((host, port), timeout=timeout)
    try:
        sock.sendall(head + payload)
        status, response_headers, response_body = _read_response(sock, method)
    finally:
        try:
            sock.close()
        except OSError:
            pass
    return HttpResponse(status, response_headers, response_body, time.monotonic() - started)


# --- fake runtimes ------------------------------------------------------------------------

FAKE_LOCAL_SCRIPT = """#!/bin/sh
# Fake local container runtime for the console parity harness.
#
# It records argv and key presence, and answers the commands both launchers use:
#   run -d --name <name> [--label k=v ...] ...   create a running container; print its id
#   rm -f <id-or-name> ...                       remove containers
#   inspect --format {{.State.Running}} <name>   Rust launcher's status query
#   inspect --format {{.State.ExitCode}} <name>  Rust launcher's exit-code query
#   inspect <id-or-name>                         full JSON inspect (MoonBit launcher)
#   image inspect <image>, pull <image>          MoonBit launcher's image policy
#
# State is kept under state/containers/<sha256(name)>/ so scenarios can create
# containers, flip running/exit state, or make inspect/rm fail.
runtime='__NAME__'
log='__LOG__'
state='__STATE__'
containers="$state/containers"
mkdir -p "$containers"
{
  printf 'INVOCATION\\n'
  for arg in "$@"; do printf 'ARG %s\\n' "$arg"; done
  if printenv LIMES_API_KEY >/dev/null 2>&1; then printf 'ENV key=present\\n'; else printf 'ENV key=absent\\n'; fi
  printf 'END\\n'
} >> "$log"

cid_of() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}

container_dir() {
  ref="$1"
  if [ -d "$containers/$ref" ]; then printf '%s' "$containers/$ref"; return 0; fi
  id=$(cid_of "$ref")
  if [ -d "$containers/$id" ]; then printf '%s' "$containers/$id"; return 0; fi
  return 1
}

json_labels() {
  first=1
  if [ -f "$1" ]; then
    while IFS= read -r line; do
      case "$line" in
        *=*)
          key=$(printf '%s' "$line" | cut -d= -f1)
          value=$(printf '%s' "$line" | cut -d= -f2-)
          if [ "$first" = 1 ]; then first=0; else printf ','; fi
          printf '"%s":"%s"' "$key" "$value"
          ;;
      esac
    done < "$1"
  fi
}

case "$1" in
  run)
    if [ -f "$state/run-fails" ]; then
      printf 'Error: fake %s could not start the container (run-fails)\\n' "$runtime" >&2
      exit 1
    fi
    name=
    labels_file="$state/labels.tmp.$$"
    : > "$labels_file"
    prev=
    for arg in "$@"; do
      case "$prev" in
        --name) name=$arg ;;
        --label)
          case "$arg" in
            *=*) printf '%s\\n' "$arg" >> "$labels_file" ;;
          esac
          ;;
      esac
      prev=$arg
    done
    if [ -z "$name" ]; then name="container-$$"; fi
    case "$name" in
      *-gateway)
        if [ -f "$state/gateway-fails" ]; then
          rm -f "$labels_file"
          printf 'Error: fake %s could not start the gateway container (gateway-fails)\\n' "$runtime" >&2
          exit 1
        fi
        ;;
    esac
    id=$(cid_of "$name")
    dir="$containers/$id"
    mkdir -p "$dir"
    printf '%s\\n' "$name" > "$dir/name"
    printf 'true\\n' > "$dir/running"
    printf '0\\n' > "$dir/exit"
    mv "$labels_file" "$dir/labels"
    printf '%s\\n' "$id"
    exit 0 ;;
  rm)
    if [ -f "$state/rm-fails" ]; then
      printf 'Error: fake %s could not remove the container (rm-fails)\\n' "$runtime" >&2
      exit 1
    fi
    missing=
    for ref in "$@"; do
      case "$ref" in
        rm|-*) continue ;;
      esac
      if dir=$(container_dir "$ref"); then
        rm -rf "$dir"
      else
        missing="$missing $ref"
      fi
    done
    if [ -n "$missing" ]; then
      printf 'Error: no such container:%s\\n' "$missing" >&2
      exit 1
    fi
    exit 0 ;;
  inspect)
    if [ -f "$state/inspect-fails" ]; then
      printf 'Error: fake inspect failure (inspect-fails)\\n' >&2
      exit 125
    fi
    format=
    target=
    saw_format=0
    shift
    for arg in "$@"; do
      if [ "$saw_format" = 1 ]; then
        format=$arg
        saw_format=0
        continue
      fi
      case "$arg" in
        --format) saw_format=1 ;;
        -*) ;;
        *) target=$arg ;;
      esac
    done
    if [ -z "$target" ]; then
      printf 'Error: inspect needs a container name\\n' >&2
      exit 125
    fi
    if ! dir=$(container_dir "$target"); then
      printf 'Error: no such container: %s\\n' "$target" >&2
      exit 125
    fi
    id=$(basename "$dir")
    name=$(cat "$dir/name")
    running=$(cat "$dir/running")
    exit_code=$(cat "$dir/exit")
    if [ -n "$format" ]; then
      case "$format" in
        *ExitCode*) printf '%s\\n' "$exit_code"; exit 0 ;;
        *Running*) printf '%s\\n' "$running"; exit 0 ;;
      esac
    fi
    labels=$(json_labels "$dir/labels")
    printf '[{"Id":"%s","Name":"%s","State":{"Running":%s,"ExitCode":%s},"Config":{"Labels":{%s}}}]\\n' \
      "$id" "$name" "$running" "$exit_code" "$labels"
    exit 0 ;;
  image)
    if [ -f "$state/image-missing" ]; then
      printf 'Error: no such image\\n' >&2
      exit 1
    fi
    printf '[{"Id":"sha256:fake-image"}]\\n'
    exit 0 ;;
  pull)
    if [ -f "$state/pull-fails" ]; then
      printf 'Error: fake pull failed (pull-fails)\\n' >&2
      exit 1
    fi
    printf 'fake-image\\n'
    exit 0 ;;
  *) exit 0 ;;
esac
"""

FAKE_KUBECTL_SCRIPT = """#!/bin/sh
# Fake kubectl for the console parity harness: record argv + stdin, answer deterministically.
state='__STATE__'
log='__LOG__'
n=0
if [ -f "$state/kubectl-count" ]; then n=$(cat "$state/kubectl-count"); fi
n=$((n + 1))
printf '%s\\n' "$n" > "$state/kubectl-count"
{
  printf 'INVOCATION %s\\n' "$n"
  for arg in "$@"; do printf 'ARG %s\\n' "$arg"; done
  if printenv LIMES_API_KEY >/dev/null 2>&1; then printf 'ENV key=present\\n'; else printf 'ENV key=absent\\n'; fi
  printf 'END\\n'
} >> "$log"
cat > "$state/stdin.$n"
sub=
for arg in "$@"; do
  case "$arg" in create|get|delete) sub=$arg; break ;; esac
done
case "$sub" in
  create)
    if [ -f "$state/create-fails" ]; then
      printf 'error: error validating "STDIN": the Pod is invalid\\n' >&2
      exit 1
    fi
    printf 'pod/limes-created\\n'
    exit 0 ;;
  get)
    if [ -f "$state/get-fails" ]; then
      printf 'Error from server (Forbidden): pods is forbidden\\n' >&2
      exit 1
    fi
    is_events=0
    for arg in "$@"; do
      case "$arg" in events) is_events=1 ;; esac
    done
    if [ "$is_events" = 1 ]; then
      if [ -f "$state/events-fails" ]; then
        printf 'Error from server (Forbidden): events is forbidden\\n' >&2
        exit 1
      fi
      if [ -f "$state/events.json" ]; then cat "$state/events.json"; exit 0; fi
      printf '{"items":[]}\\n'
      exit 0
    fi
    if [ -f "$state/pod.json" ]; then cat "$state/pod.json"; exit 0; fi
    printf 'Error from server (NotFound): pods "limes-x" not found\\n' >&2
    exit 1 ;;
  delete)
    if [ -f "$state/delete-fails" ]; then
      printf 'Error from server (Forbidden): pods is forbidden\\n' >&2
      exit 1
    fi
    printf 'pod deleted\\n'
    exit 0 ;;
  *) exit 0 ;;
esac
"""

LOCAL_RUNTIMES = ("podman", "docker", "kiri")


class FakeRuntime:
    """Handle on the fake runtimes installed under <home>/.fake-runtime."""

    def __init__(self, home: Path):
        self.home = Path(home)
        self.root = self.home / ".fake-runtime"
        self.bin = self.root / "bin"
        self.state = self.root / "state"
        self.installed = False

    def install(self) -> "FakeRuntime":
        if self.installed:
            return self
        self.bin.mkdir(parents=True, exist_ok=True)
        self.state.mkdir(parents=True, exist_ok=True)
        for name in LOCAL_RUNTIMES:
            script = (
                FAKE_LOCAL_SCRIPT.replace("__NAME__", name)
                .replace("__LOG__", str(self.root / f"{name}.log"))
                .replace("__STATE__", str(self.state))
            )
            self._write_executable(self.bin / name, script)
        kubectl = (
            FAKE_KUBECTL_SCRIPT.replace("__LOG__", str(self.root / "kubectl.log")).replace(
                "__STATE__", str(self.state)
            )
        )
        self._write_executable(self.bin / "kubectl", kubectl)
        self.installed = True
        return self

    @staticmethod
    def _write_executable(path: Path, text: str) -> None:
        path.write_text(text, encoding="utf-8")
        path.chmod(0o755)

    # -- state controls used by cases ------------------------------------------------------
    def set_flag(self, name: str, on: bool = True) -> None:
        self.install()
        marker = self.state / name
        if on:
            marker.write_text("", encoding="utf-8")
        else:
            try:
                marker.unlink()
            except FileNotFoundError:
                pass

    def clear_flag(self, name: str) -> None:
        self.set_flag(name, False)

    # -- container state used by the local launcher cases --------------------------------
    @staticmethod
    def container_id(name: str) -> str:
        return hashlib.sha256(name.encode("utf-8")).hexdigest()

    def _container_dirs(self) -> list[Path]:
        containers = self.state / "containers"
        if not containers.is_dir():
            return []
        return sorted(path for path in containers.iterdir() if path.is_dir())

    def _container_dir(self, name: str) -> Path:
        return self.state / "containers" / self.container_id(name)

    def _write_container(
        self,
        name: str,
        *,
        running: bool,
        exit_code: int,
        labels: dict | None = None,
    ) -> Path:
        self.install()
        directory = self._container_dir(name)
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "name").write_text(name + "\n", encoding="utf-8")
        (directory / "running").write_text(("true" if running else "false") + "\n", encoding="utf-8")
        (directory / "exit").write_text(f"{exit_code}\n", encoding="utf-8")
        label_lines = "".join(f"{key}={value}\n" for key, value in (labels or {}).items())
        (directory / "labels").write_text(label_lines, encoding="utf-8")
        return directory

    def create_container(
        self,
        name: str,
        *,
        running: bool = False,
        exit_code: int = 1,
        labels: dict | None = None,
    ) -> None:
        """Seed a container as if a runtime had created it."""
        self._write_container(name, running=running, exit_code=exit_code, labels=labels)

    def containers(self) -> dict[str, dict]:
        """Existing fake containers keyed by name."""
        out = {}
        for directory in self._container_dirs():
            try:
                name = (directory / "name").read_text(encoding="utf-8").strip()
                running = (directory / "running").read_text(encoding="utf-8").strip() == "true"
                exit_code = int((directory / "exit").read_text(encoding="utf-8").strip())
            except (OSError, ValueError):
                continue
            out[name] = {"running": running, "exit_code": exit_code}
        return out

    def set_running(self, running: bool = True) -> None:
        """Flip every existing container's running state (exited containers get exit-code or 1)."""
        self.install()
        code_file = self.state / "exit-code"
        stopped_code = 1
        if code_file.exists():
            try:
                stopped_code = int(code_file.read_text(encoding="utf-8").strip())
            except ValueError:
                stopped_code = 1
        for name, info in self.containers().items():
            if running:
                self._write_container_states(name, running=True, exit_code=info["exit_code"])
            else:
                self._write_container_states(name, running=False, exit_code=stopped_code)

    def _write_container_states(self, name: str, *, running: bool, exit_code: int) -> None:
        directory = self._container_dir(name)
        if not directory.is_dir():
            return
        (directory / "running").write_text(("true" if running else "false") + "\n", encoding="utf-8")
        (directory / "exit").write_text(f"{exit_code}\n", encoding="utf-8")

    def set_exit_code(self, code: int) -> None:
        """Set the exit code for exited containers (and the default for later exits)."""
        self.install()
        (self.state / "exit-code").write_text(f"{code}\n", encoding="utf-8")
        for name, info in self.containers().items():
            if not info["running"]:
                self._write_container_states(name, running=False, exit_code=code)

    def set_inspect_fails(self, fails: bool = True) -> None:
        self.set_flag("inspect-fails", fails)

    def write_pod_json(self, pod: dict) -> None:
        self.install()
        (self.state / "pod.json").write_text(compact_json(pod), encoding="utf-8")

    def clear_pod(self) -> None:
        self.set_flag("pod.json", False)

    def managed_pod(
        self,
        session: str,
        *,
        phase: str = "Running",
        status: dict | None = None,
        managed: bool = True,
        exit_code: int | None = None,
    ) -> dict:
        labels = (
            {
                "app.kubernetes.io/name": "limes",
                "limes/managed-by": "console",
                "limes/session": session_label_for(session),
            }
            if managed
            else {"app": "somebody-else"}
        )
        pod_status = status if status is not None else {"phase": phase}
        if exit_code is not None and "containerStatuses" not in pod_status:
            pod_status = dict(pod_status)
            pod_status["containerStatuses"] = [
                {
                    "name": "agent",
                    "state": {"terminated": {"exitCode": exit_code}},
                }
            ]
        return {
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": {"name": pod_name_for(session), "labels": labels},
            "status": pod_status,
        }

    def write_managed_pod(self, session: str, **kwargs) -> None:
        self.write_pod_json(self.managed_pod(session, **kwargs))

    def write_events(self, events) -> None:
        self.install()
        value = events if isinstance(events, dict) else {"items": events}
        (self.state / "events.json").write_text(compact_json(value), encoding="utf-8")

    # -- readers ---------------------------------------------------------------------------
    def _read_local_log(self, runtime: str) -> list[dict]:
        log = self.root / f"{runtime}.log"
        if not log.exists():
            return []
        calls: list[dict] = []
        current = None
        for line in log.read_text(encoding="utf-8", errors="replace").splitlines():
            if line == "INVOCATION":
                current = {"args": [], "key_in_env": False}
            elif line == "END":
                if current is not None:
                    calls.append(current)
                    current = None
            elif current is not None and line.startswith("ARG "):
                current["args"].append(line[4:])
            elif current is not None and line.startswith("ENV key="):
                current["key_in_env"] = line.endswith("present")
        return calls

    def _read_kubectl_log(self) -> list[dict]:
        log = self.root / "kubectl.log"
        if not log.exists():
            return []
        calls: list[dict] = []
        current = None
        for line in log.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("INVOCATION "):
                number = int(line.split(" ", 1)[1])
                current = {"number": number, "args": [], "key_in_env": False}
            elif line == "END":
                if current is not None:
                    calls.append(current)
                    current = None
            elif current is not None and line.startswith("ARG "):
                current["args"].append(line[4:])
            elif current is not None and line.startswith("ENV key="):
                current["key_in_env"] = line.endswith("present")
        result = []
        for call in calls:
            stdin_path = self.state / f"stdin.{call['number']}"
            raw = stdin_path.read_text(encoding="utf-8", errors="replace") if stdin_path.exists() else ""
            stdin_value = ""
            if raw.strip():
                try:
                    stdin_value = json.loads(raw)
                except Exception:
                    stdin_value = raw
            result.append(
                {
                    "args": call["args"],
                    "key_in_env": call["key_in_env"],
                    "stdin": stdin_value,
                }
            )
        return result

    def capture(self) -> dict:
        """The runtime observation before normalisation."""
        out = {"local": {}, "kubectl": []}
        for runtime in LOCAL_RUNTIMES:
            calls = self._read_local_log(runtime)
            if calls:
                out["local"][runtime] = calls
        out["kubectl"] = self._read_kubectl_log()
        return out


# --- fixture helpers ----------------------------------------------------------------------

def standard_meta(session: str, **overrides) -> dict:
    meta = {
        "session": session,
        "task": "tidy the build",
        "turns": 3,
        "cost_usd": 0.25,
        "status": "running",
        "started": "epoch:200",
    }
    meta.update(overrides)
    return meta


def launch_record(
    session: str,
    *,
    ts: int = FIXED_TS,
    backend: str = "local",
    task: str = "tidy the build",
    containers=None,
    owner=None,
    model_endpoint=None,
    human_claim=None,
    stopped_at=None,
) -> dict:
    if containers is None:
        if backend == "local":
            containers = [f"limes-{session}", f"limes-{session}-gateway"]
        else:
            containers = [pod_name_for(session)]
    record = {
        "ts": ts,
        "session": session,
        "backend": backend,
        "task": task,
        "containers": list(containers),
    }
    if owner is not None:
        record["owner"] = owner
    if model_endpoint is not None:
        record["model_endpoint"] = model_endpoint
    if human_claim is not None:
        record["human_claim"] = human_claim
    if stopped_at is not None:
        record["stopped_at"] = stopped_at
    return record


# --- environment presets ------------------------------------------------------------------

def console_env(**overrides) -> dict:
    env = {
        "LIMES_HOME": "{HOME}",
        "LIMES_CONSOLE_LISTEN": "127.0.0.1:{PORT}",
        "LIMES_UI_DIST": "{HOME}/ui-dist",
        # The console secret store is outside the state home (as in a deployment); tests
        # keep it beside the home so secret bytes never enter the golden transcript.
        "LIMES_CONSOLE_SECRETS_DIR": "{HOME}/../secrets",
    }
    env.update(overrides)
    return env


def token_env(token: str = TOKEN, **overrides) -> dict:
    env = console_env(LIMES_CONSOLE_TOKEN=token)
    env.update(overrides)
    return env


FAKE_BIN = "{HOME}/.fake-runtime/bin"


def local_env(runtime: str = "podman", **overrides) -> dict:
    # The local launcher uses console provider leasing (ADR 0035): the gateway gets the
    # console's internal URL/token and no provider key file; the console-managed provider
    # lives in console.db and is seeded through the API when a case calls a model.
    env = console_env(
        LIMES_LAUNCHER="local",
        LIMES_LAUNCHER_CMD=f"{FAKE_BIN}/{runtime}",
        LIMES_LAUNCHER_IMAGE="limes:test",
        LIMES_LAUNCHER_PROVIDER_LEASE="1",
        LIMES_LAUNCHER_MCP_INTERNAL_URL="http://limes-console:18991",
        LIMES_MCP_INTERNAL_TOKEN="test-internal-token",
        LIMES_CONSOLE_TOKEN=TOKEN,
    )
    env.update(overrides)
    return env


def k8s_env(
    *,
    human_pvc: str | None = None,
    key_secret: str | None = None,
    inline_key: bool = False,
    **overrides,
) -> dict:
    env = console_env(
        LIMES_LAUNCHER="k8s",
        LIMES_LAUNCHER_CMD=f"{FAKE_BIN}/kubectl",
        LIMES_LAUNCHER_IMAGE="limes:test",
        LIMES_LAUNCHER_NAMESPACE="limes",
        LIMES_CONSOLE_TOKEN=TOKEN,
    )
    if key_secret is not None:
        env["LIMES_LAUNCHER_KEY_SECRET"] = key_secret
    if inline_key or key_secret is None:
        env["LIMES_PROVIDER_KEY_FILE"] = "{HOME}/provider.key"
    if human_pvc is not None:
        env["LIMES_LAUNCHER_HUMAN_PVC"] = human_pvc
    env.update(overrides)
    return env


# --- cases registry -----------------------------------------------------------------------

CASES: list["Case"] = []


class Case:
    def __init__(self, name, group, description, fn, env=None, *, unix_only=False, skip_reason=None,
                 expected_divergence=None):
        self.name = name
        self.group = group
        self.description = description
        self.fn = fn
        self.env = env or {}
        # Fake podman/docker/kiri/kubectl are POSIX shell scripts, so every
        # case that points the launcher at one runs on Unix only.
        uses_fake_runtime = any(".fake-runtime/" in str(value) for value in self.env.values())
        self.unix_only = unix_only or uses_fake_runtime
        self.skip_reason = skip_reason
        # A tracked intentional divergence: the transcripts are not diffed; the
        # candidate-side assertions (ctx.check_candidate) decide pass/fail and
        # the explanation is printed with the result.
        self.expected_divergence = expected_divergence

    @property
    def full_name(self) -> str:
        return f"{self.group}/{self.name}"


def case(name: str, group: str, description: str, *, env=None, unix_only: bool = False,
         expected_divergence: str | None = None):
    def deco(fn):
        CASES.append(
            Case(
                name,
                group,
                description,
                fn,
                env,
                unix_only=unix_only,
                expected_divergence=expected_divergence,
            )
        )
        return fn

    return deco


class OracleCheckError(Exception):
    pass


class CandidateCheckError(Exception):
    pass


class ServerStartError(Exception):
    pass


# --- normalisation ------------------------------------------------------------------------

GENERATED_ID_RE = re.compile(r"\b\d{9,12}-[0-9a-f]{6}\b")
SECRET_ID_RE = re.compile(r"\bsec_[0-9a-f]{24}\b")
EPOCH_TS_RE = re.compile(r"\bepoch:(\d{10,})\b")
# Stop errors name the pid published in host.pid, which is a different process per side.
PID_RE = re.compile(r"\bpid \d+\b")
ADDR_RE = re.compile(r"\b(127\.0\.0\.1|0\.0\.0\.0|localhost|\[::1\]):\d{1,5}\b")
# The console mints a fresh 32-byte (64 lower-case hex) MCP session token per launch
# and passes it in the agent/gateway argv. Its presence is the launcher evidence; its
# value is not.
MCP_SESSION_TOKEN_RE = re.compile(r"(LIMES_MCP_SESSION_TOKEN=)[0-9a-f]{64}")
# K8s Pod manifests carry the same per-launch token as a name/value env entry
# rather than `NAME=value` argv, so the regex above cannot see it.
MCP_SESSION_TOKEN_ENV_NAME = "LIMES_MCP_SESSION_TOKEN"
MCP_SESSION_TOKEN_HEX_RE = re.compile(r"[0-9a-f]{64}")
TIMESTAMP_KEYS = {"ts", "stopped_at", "created_at", "updated_at"}
VOLATILE_KEYS = {"cutoff": "<CUTOFF>", "age_days": "<AGE_DAYS>"}


def _replace_home(text: str, home: Path) -> str:
    candidates = [str(home), os.path.realpath(str(home))] if os.path.exists(home) else [str(home)]
    for candidate in sorted(set(candidates), key=len, reverse=True):
        text = text.replace(candidate, "<HOME>")
    return text


# Axum's JsonRejection::body_text() appends serde_json's parser detail in
# parentheses.  The console's own deterministic prefix is the contract; the
# parenthesised parser prose (and line/column positions) is framework-specific,
# so both sides are reduced to the same marker while the prefix and the
# {"error": "<string>"} shape are still compared exactly.
REJECTION_PREFIXES = (
    'body must be a JSON object with a "text" string (',
    'body must be a JSON object with a "task" string and optional "session" and "model" strings (',
)


def _normalize_rejection_detail(value: str) -> str:
    for prefix in REJECTION_PREFIXES:
        if value.startswith(prefix) and value.endswith(")"):
            return prefix + "<REJECTION_DETAIL>)"
    return value


def normalize_string(value: str, home: Path) -> str:
    value = _replace_home(value, home)
    value = ADDR_RE.sub(lambda m: f"{m.group(1)}:<PORT>", value)
    value = GENERATED_ID_RE.sub("<SESSION_ID>", value)
    value = SECRET_ID_RE.sub("<SECRET_ID>", value)
    value = EPOCH_TS_RE.sub("epoch:<TS>", value)
    value = PID_RE.sub("pid <PID>", value)
    value = MCP_SESSION_TOKEN_RE.sub(r"\1<TOKEN>", value)
    value = _normalize_rejection_detail(value)
    return value


def normalize_value(value, home: Path):
    if isinstance(value, str):
        return normalize_string(value, home)
    if isinstance(value, list):
        return [normalize_value(item, home) for item in value]
    if isinstance(value, dict):
        out = {}
        for key, item in value.items():
            if key in TIMESTAMP_KEYS and isinstance(item, (int, float)) and not isinstance(item, bool):
                out[key] = "<TS>"
            elif key in VOLATILE_KEYS and isinstance(item, (int, float)) and not isinstance(item, bool):
                out[key] = VOLATILE_KEYS[key]
            elif key.startswith("_"):
                # Underscore-prefixed fields carry diagnostic detail and are
                # deliberately excluded from the parity comparison.
                continue
            else:
                normalized = normalize_value(item, home)
                if (
                    key == "value"
                    and value.get("name") == MCP_SESSION_TOKEN_ENV_NAME
                    and isinstance(normalized, str)
                    and MCP_SESSION_TOKEN_HEX_RE.fullmatch(normalized)
                ):
                    normalized = "<TOKEN>"
                out[key] = normalized
        return out
    return value


def _parse_jsonl(text: str):
    lines = [line for line in text.splitlines() if line.strip()]
    if not lines:
        return []
    parsed = []
    for line in lines:
        try:
            parsed.append(json.loads(line))
        except Exception:
            return None
    return parsed


def normalize_files(raw_files: dict, home: Path) -> dict:
    out = {}
    for rel, content in raw_files.items():
        nrel = normalize_string(rel, home)
        if rel == CONTROL_DB_FILE:
            # The transcript holds the logical tables as a JSON document, not
            # the SQLite bytes; normalise its timestamps like the old JSONL.
            try:
                out[nrel] = normalize_value(json.loads(content), home)
            except Exception:
                out[nrel] = normalize_string(content, home)
        elif rel.endswith(".jsonl"):
            parsed = _parse_jsonl(content)
            out[nrel] = normalize_value(parsed, home) if parsed is not None else normalize_string(content, home)
        elif rel.endswith(".json"):
            try:
                out[nrel] = normalize_value(json.loads(content), home)
            except Exception:
                out[nrel] = normalize_string(content, home)
        elif "\x00" in content:
            out[nrel] = f"<{len(content)} bytes>"
        else:
            out[nrel] = normalize_string(content, home)
    return out


def normalize_transcript(raw: dict, home: Path) -> dict:
    return {
        "steps": normalize_value(raw.get("steps", {}), home),
        "observations": normalize_value(raw.get("observations", {}), home),
        "processes": normalize_value(raw.get("processes", {}), home),
        "runtime": normalize_value(raw.get("runtime", {}), home),
        "files": normalize_files(raw.get("files", {}), home),
        "tree": sorted(normalize_string(path, home) for path in raw.get("tree", [])),
    }


# --- diffing ------------------------------------------------------------------------------

def _brief(value, limit: int = 360) -> str:
    if isinstance(value, (dict, list)):
        try:
            text = json.dumps(value, sort_keys=True, ensure_ascii=False)
        except Exception:
            text = repr(value)
    else:
        text = repr(value)
    if len(text) > limit:
        return text[:limit] + f"... ({len(text)} chars)"
    return text


def diff_values(
    oracle,
    candidate,
    path: str = "",
    out: list[str] | None = None,
    limit: int = 200,
    *,
    oracle_label: str = "oracle",
    candidate_label: str = "candidate",
) -> list[str]:
    """Collect human-readable differences between two normalised transcripts.

    `oracle_label` names the reference side: "oracle" for oracle-vs-candidate
    parity and "golden" when comparing a candidate against a stored golden
    transcript.  The default labels keep the parity report wording unchanged.
    """
    if out is None:
        out = []
    if len(out) >= limit:
        return out
    if isinstance(oracle, dict) and isinstance(candidate, dict):
        okeys = list(oracle.keys())
        ckeys = list(candidate.keys())
        for key in okeys:
            sub = f"{path}.{key}" if path else str(key)
            if key not in candidate:
                out.append(
                    f"{sub}: missing in {candidate_label} ({oracle_label}: {_brief(oracle[key])})"
                )
            else:
                diff_values(
                    oracle[key],
                    candidate[key],
                    sub,
                    out,
                    limit,
                    oracle_label=oracle_label,
                    candidate_label=candidate_label,
                )
            if len(out) >= limit:
                return out
        for key in ckeys:
            if key not in oracle:
                sub = f"{path}.{key}" if path else str(key)
                out.append(f"{sub}: unexpected in {candidate_label} ({_brief(candidate[key])})")
                if len(out) >= limit:
                    return out
        return out
    if isinstance(oracle, list) and isinstance(candidate, list):
        if len(oracle) != len(candidate):
            out.append(
                f"{path or '<root>'}: list length {oracle_label}={len(oracle)} "
                f"{candidate_label}={len(candidate)}"
            )
        for index in range(min(len(oracle), len(candidate))):
            diff_values(
                oracle[index],
                candidate[index],
                f"{path}[{index}]",
                out,
                limit,
                oracle_label=oracle_label,
                candidate_label=candidate_label,
            )
            if len(out) >= limit:
                return out
        for index in range(len(candidate), len(oracle)):
            out.append(
                f"{path}[{index}]: missing in {candidate_label} ({oracle_label}: {_brief(oracle[index])})"
            )
        for index in range(len(oracle), len(candidate)):
            out.append(
                f"{path}[{index}]: unexpected in {candidate_label} ({_brief(candidate[index])})"
            )
        return out
    if oracle != candidate:
        out.append(
            f"{path or '<root>'}: {oracle_label}={_brief(oracle)} {candidate_label}={_brief(candidate)}"
        )
    return out


# --- per-side execution context -----------------------------------------------------------

IGNORED_FILE_BASENAMES = {"host.pid"}


class Side:
    """One binary's isolated home, server process and transcript."""

    def __init__(self, side_name: str, binary: Path, work_root: Path, case: Case):
        self.side = side_name  # "oracle" | "candidate"
        self.binary = Path(binary)
        self.case = case
        self.work_root = Path(work_root)
        self.home = self.work_root / "home"
        self.home.mkdir(parents=True, exist_ok=True)
        self.logs = self.work_root / "logs"
        self.logs.mkdir(parents=True, exist_ok=True)
        self.userhome = self.work_root / "userhome"
        self.userhome.mkdir(parents=True, exist_ok=True)
        self.tmp = self.work_root / "tmp"
        self.tmp.mkdir(parents=True, exist_ok=True)
        self.env_template = dict(case.env)
        self.port: int | None = None
        self._server: subprocess.Popen | None = None
        self._server_out_path = self.logs / "server.out"
        self._server_err_path = self.logs / "server.err"
        self._server_out_fp = None
        self._server_err_fp = None
        self._start_error: str | None = None
        self._fake: FakeRuntime | None = None
        self.transcript = {
            "steps": {},
            "observations": {},
            "processes": {},
            "runtime": {},
            "files": {},
            "tree": [],
        }
        self._server_stdout = ""
        self._server_stderr = ""

    # -- filesystem helpers ----------------------------------------------------------------
    def path(self, rel: str) -> Path:
        return self.home / rel

    def write(self, rel: str, text: str) -> Path:
        path = self.home / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def write_bytes(self, rel: str, data: bytes) -> Path:
        path = self.home / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def mkdir(self, rel: str) -> Path:
        path = self.home / rel
        path.mkdir(parents=True, exist_ok=True)
        return path

    def symlink(self, rel: str, target: str) -> Path:
        path = self.home / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.symlink_to(target)
        return path

    def remove(self, rel: str) -> None:
        path = self.home / rel
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        else:
            try:
                path.unlink()
            except FileNotFoundError:
                pass

    def read(self, rel: str) -> str | None:
        path = self.home / rel
        try:
            return path.read_text(encoding="utf-8")
        except FileNotFoundError:
            return None

    # -- structured store helpers ----------------------------------------------------------
    def db_rows(self, table: str):
        """Rows of one console.db table (missing DB -> []); never creates the DB."""
        return read_control_db_table(self.home, table)

    def db_count(self, table: str) -> int:
        """Row count for one console.db table (missing DB -> 0); never creates the DB."""
        return count_control_db_table(self.home, table)

    def write_session(
        self,
        session_id: str,
        *,
        meta: dict | str | None = None,
        transcript: str = TRANSCRIPT,
        ledger: str = LEDGER,
    ) -> None:
        if meta is None:
            meta_text = compact_json(standard_meta(session_id))
        elif isinstance(meta, dict):
            meta_text = compact_json(meta)
        else:
            meta_text = meta
        self.write(f"sessions/{session_id}/meta.json", meta_text)
        self.write(f"sessions/{session_id}/transcript.json", transcript)
        self.write(f"sessions/{session_id}/log/tasks/index.jsonl", ledger)

    def write_usage(self, lines) -> None:
        text = "".join(
            (line if isinstance(line, str) else compact_json(line)) + "\n" for line in lines
        )
        self.write("audit/usage.jsonl", text)

    def append_launch(self, record: dict) -> None:
        """Seed one launch record for a scenario.

        Before the console has opened console.db, this writes the legacy
        ``launches.jsonl``: the console's one-time importer consumes it at
        startup, so seeding through the old file exercises migration on every
        launch case.  If the console has already imported (the flag is set), a
        legacy append would be inert, so a mid-scenario fixture inserts the
        same row the console's append would write into the ``launches`` table.
        """
        if control_db_legacy_imported(self.home):
            insert_control_db_launch(self.home, record)
            return
        path = self.home / LEGACY_LAUNCHES_FILE
        existing = path.read_text(encoding="utf-8") if path.exists() else ""
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(existing + compact_json(record) + "\n", encoding="utf-8")

    def write_ui(self, rel: str = "ui-dist", *, index: str | None = UI_INDEX, app_js: str | None = UI_APP_JS) -> None:
        if index is not None:
            self.write(f"{rel}/index.html", index)
        if app_js is not None:
            self.write(f"{rel}/app.js", app_js)

    def write_key(self, content: str = FAKE_PROVIDER_KEY + "\n") -> None:
        self.write("provider.key", content)

    def age_tree(self, rel: str, when: int = OLD_MTIME) -> None:
        """Set mtime on every node below rel (children first), without following symlinks."""
        root = self.home / rel
        if not root.exists() and not root.is_symlink():
            return
        paths = []
        stack = [root]
        while stack:
            path = stack.pop()
            paths.append(path)
            if path.is_dir() and not path.is_symlink():
                stack.extend(sorted(path.iterdir()))
        for path in reversed(paths):
            os.utime(path, (when, when), follow_symlinks=False)

    # -- fake runtimes ---------------------------------------------------------------------
    def ensure_fake(self) -> FakeRuntime:
        if self._fake is None:
            self._fake = FakeRuntime(self.home)
        self._fake.install()
        return self._fake

    @property
    def fake(self) -> FakeRuntime:
        return self.ensure_fake()

    def _maybe_install_fake(self, env: dict) -> None:
        if any(".fake-runtime/bin/" in str(value) for value in env.values()):
            self.ensure_fake()

    # -- environment -----------------------------------------------------------------------
    def _base_env(self) -> dict:
        return {
            "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME": str(self.userhome),
            "TMPDIR": str(self.tmp),
            "LANG": "C.UTF-8",
        }

    def resolve_env(self, port: int | None, overrides: dict | None = None) -> dict:
        merged = dict(self.env_template)
        if overrides:
            merged.update(overrides)
        env = self._base_env()
        for key, value in merged.items():
            if value is None:
                env.pop(key, None)
                continue
            text = str(value)
            text = text.replace("{HOME}", str(self.home))
            text = text.replace("{REPO}", str(REPO_ROOT))
            if port is not None:
                text = text.replace("{PORT}", str(port))
            env[key] = text
        if port is None and "{PORT}" in "".join(env.values()):
            raise ValueError("environment references {PORT} but no port was chosen")
        self._maybe_install_fake(env)
        return env

    @staticmethod
    def choose_port() -> int:
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            sock.bind(("127.0.0.1", 0))
            return sock.getsockname()[1]
        finally:
            sock.close()

    # -- server lifecycle ------------------------------------------------------------------
    def start(self) -> None:
        if self._server is not None and self._server.poll() is None:
            return
        if self._start_error is not None:
            raise ServerStartError(self._start_error)
        port = self.choose_port()
        self.port = port
        env = self.resolve_env(port)
        self._server_out_fp = open(self._server_out_path, "wb")
        self._server_err_fp = open(self._server_err_path, "wb")
        try:
            self._server = subprocess.Popen(
                [str(self.binary)],
                cwd=str(self.work_root),
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=self._server_out_fp,
                stderr=self._server_err_fp,
                start_new_session=False,
            )
        except OSError as error:
            self._start_error = f"could not spawn {self.binary}: {error}"
            raise ServerStartError(self._start_error) from error
        deadline = time.monotonic() + 20.0
        last_error = "no response"
        while time.monotonic() < deadline:
            if self._server.poll() is not None:
                break
            try:
                response = raw_request("127.0.0.1", port, "GET", "/api/health", timeout=1.0)
                if response.status is not None:
                    # Give a just-bound listener a beat to enter its accept loop.
                    time.sleep(0.01)
                    return
            except Exception as error:  # noqa: BLE001 - readiness probes retry on any failure
                last_error = f"{type(error).__name__}: {error}"
            time.sleep(0.02)
        # Failed to become ready: collect what the process said and clean it up.
        self._collect_server_logs()
        error_text = f"server did not become ready on 127.0.0.1:{port} ({last_error})"
        if self._server.poll() is not None:
            error_text += f"; process exited with code {self._server.returncode}"
        if self._server_stdout.strip():
            error_text += f"\nstdout: {self._server_stdout.strip()[:1500]}"
        if self._server_stderr.strip():
            error_text += f"\nstderr: {self._server_stderr.strip()[:1500]}"
        self.stop()
        self._start_error = error_text
        raise ServerStartError(error_text)

    def _collect_server_logs(self) -> None:
        for fp in (self._server_out_fp, self._server_err_fp):
            if fp is not None:
                try:
                    fp.flush()
                except Exception:
                    pass
        try:
            self._server_stdout = self._server_out_path.read_text(encoding="utf-8", errors="replace")
        except FileNotFoundError:
            pass
        try:
            self._server_stderr = self._server_err_path.read_text(encoding="utf-8", errors="replace")
        except FileNotFoundError:
            pass

    def stop(self, grace: float = 5.0) -> None:
        proc = self._server
        if proc is not None:
            if proc.poll() is None:
                try:
                    proc.send_signal(signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    proc.wait(timeout=grace)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    try:
                        proc.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        pass
            for fp in (self._server_out_fp, self._server_err_fp):
                if fp is not None:
                    try:
                        fp.close()
                    except Exception:
                        pass
            self._server_out_fp = None
            self._server_err_fp = None
            self._server = None
            self._collect_server_logs()

    def server_logs(self) -> tuple[str, str]:
        if self._server is not None:
            self._collect_server_logs()
        return self._server_stdout, self._server_stderr

    def ensure_started(self) -> None:
        if self._server is not None and self._server.poll() is None:
            return
        if self._start_error is not None:
            raise ServerStartError(self._start_error)
        self.start()

    # -- transcript recording --------------------------------------------------------------
    def _require_name(self, mapping: dict, name: str) -> None:
        if name in mapping:
            raise ValueError(f"duplicate transcript name {name!r} in case {self.case.name}")

    def observe(self, name: str, value) -> None:
        self._require_name(self.transcript["observations"], name)
        self.transcript["observations"][name] = value

    def check(self, condition, message: str) -> None:
        """Oracle-only sanity check: a broken oracle is a harness error, not a diff."""
        if self.side != "oracle":
            return
        try:
            ok = condition() if callable(condition) else condition
        except Exception as error:  # noqa: BLE001
            raise OracleCheckError(f"{message}: oracle check raised {type(error).__name__}: {error}") from error
        if not ok:
            raise OracleCheckError(message)

    def check_candidate(self, condition, message: str) -> None:
        """Candidate-side assertion for a tracked expected-divergence case."""
        if self.side != "candidate":
            return
        try:
            ok = condition() if callable(condition) else condition
        except Exception as error:  # noqa: BLE001
            raise CandidateCheckError(f"{message}: check raised {type(error).__name__}: {error}") from error
        if not ok:
            raise CandidateCheckError(message)

    def _expect(self, response: HttpResponse, name: str, expect_status, expect_json, expect_error_contains,
                expect_body_contains, expect_headers) -> None:
        if self.side != "oracle":
            return
        problems = []
        if expect_status is not None:
            allowed = expect_status if isinstance(expect_status, (list, tuple, set)) else (expect_status,)
            if response.status not in allowed:
                problems.append(f"status {response.status} not in {sorted(allowed)}")
        if expect_json is not None:
            actual = response.json_or(None)
            if actual != expect_json:
                problems.append(f"JSON body {_brief(actual)} != {_brief(expect_json)}")
        if expect_error_contains is not None:
            needles = [expect_error_contains] if isinstance(expect_error_contains, str) else list(expect_error_contains)
            body = response.json_or({})
            error = body.get("error") if isinstance(body, dict) else None
            if not isinstance(error, str):
                problems.append(f"error must be a JSON string, body={_brief(response.text())}")
            else:
                for needle in needles:
                    if needle not in error:
                        problems.append(f"error missing {needle!r}: {error!r}")
        if expect_body_contains is not None:
            needles = [expect_body_contains] if isinstance(expect_body_contains, str) else list(expect_body_contains)
            text = response.text()
            for needle in needles:
                if needle not in text:
                    problems.append(f"body missing {needle!r}: {_brief(text)}")
        if expect_headers:
            for header, expected in expect_headers.items():
                actual = response.header(header)
                if isinstance(expected, (list, tuple)):
                    if actual not in expected:
                        problems.append(f"header {header}={actual!r} not in {list(expected)}")
                elif actual != expected:
                    problems.append(f"header {header}={actual!r} != {expected!r}")
        if problems:
            raise OracleCheckError(f"{name}: " + "; ".join(problems))

    def request(
        self,
        name: str,
        method: str,
        path: str,
        *,
        token: str | None = None,
        headers: dict | None = None,
        body=None,
        expect_status=None,
        expect_json=None,
        expect_error_contains=None,
        expect_body_contains=None,
        expect_headers=None,
    ) -> HttpResponse:
        self._require_name(self.transcript["steps"], name)
        try:
            self.ensure_started()
        except ServerStartError as error:
            if self.side == "oracle":
                raise
            step = {"error": "server did not start", "_detail": str(error)}
            self.transcript["steps"][name] = step
            return HttpResponse(None, {}, b"")
        try:
            response = raw_request(
                "127.0.0.1", self.port, method, path, token=token, headers=headers, body=body
            )
        except Exception as error:  # noqa: BLE001
            if self.side == "oracle":
                raise OracleCheckError(f"{name}: oracle request failed: {type(error).__name__}: {error}") from error
            self.transcript["steps"][name] = {"error": f"{type(error).__name__}: {error}"}
            return HttpResponse(None, {}, b"")
        self._expect(
            response,
            name,
            expect_status,
            expect_json,
            expect_error_contains,
            expect_body_contains,
            expect_headers,
        )
        contract_headers = {
            "content-type": response.header("content-type"),
            "www-authenticate": response.header("www-authenticate"),
            "x-content-type-options": response.header("x-content-type-options"),
            "cache-control": response.header("cache-control"),
            "allow": response.header("allow"),
            "location": response.header("location"),
        }
        contract_headers = {k: v for k, v in contract_headers.items() if v is not None}
        body_text = response.text()
        parsed_body = None
        parsed = False
        if body_text.strip():
            content_type = (response.header("content-type") or "").lower()
            if "json" in content_type or body_text.lstrip().startswith(("{", "[")):
                try:
                    parsed_body = json.loads(body_text)
                    parsed = True
                except Exception:
                    parsed = False
        step = {
            "status": response.status,
            "headers": contract_headers,
            "body": parsed_body if parsed else body_text,
        }
        self.transcript["steps"][name] = step
        return response

    def get(self, name: str, path: str, **kwargs) -> HttpResponse:
        return self.request(name, "GET", path, **kwargs)

    def delete(self, name: str, path: str, **kwargs) -> HttpResponse:
        return self.request(name, "DELETE", path, **kwargs)

    def post(self, name: str, path: str, **kwargs) -> HttpResponse:
        return self.request(name, "POST", path, **kwargs)

    def post_json(self, name: str, path: str, body, **kwargs) -> HttpResponse:
        return self.request(name, "POST", path, body=body, **kwargs)

    # -- process-level observations -------------------------------------------------------
    def _new_process_env(self, overrides: dict | None):
        merged = dict(self.env_template)
        if overrides:
            merged.update(overrides)
        needs_port = any(value is not None and "{PORT}" in str(value) for value in merged.values())
        port = self.choose_port() if needs_port else None
        return self.resolve_env(port, overrides), port

    def run_process(self, name: str, *, overrides: dict | None = None, timeout: float = 15.0,
                    markers=()) -> dict:
        self._require_name(self.transcript["processes"], name)
        env, _port = self._new_process_env(overrides)
        timed_out = False
        stdout = stderr = ""
        returncode = 127
        try:
            proc = subprocess.Popen(
                [str(self.binary)],
                cwd=str(self.work_root),
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            try:
                out_bytes, err_bytes = proc.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
                try:
                    proc.send_signal(signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    out_bytes, err_bytes = proc.communicate(timeout=3.0)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    out_bytes, err_bytes = proc.communicate()
            stdout = out_bytes.decode("utf-8", "replace")
            stderr = err_bytes.decode("utf-8", "replace")
            returncode = proc.returncode
        except OSError as error:
            stderr = f"could not spawn: {error}"
            returncode = 127
        record = {
            "failed": returncode != 0,
            "timed_out": timed_out,
            "stdout_has_listening": "listening on http://" in stdout,
            "markers": {marker: marker in stderr for marker in markers},
            "_stdout": stdout,
            "_stderr": stderr,
            "_exit_code": returncode,
        }
        self.transcript["processes"][name] = record
        return record

    def observe_announcement(self, name: str, *, overrides: dict | None = None,
                             window: float = 5.0, markers=()) -> dict:
        """Spawn the server, wait for a flushed listening line, probe it, then stop it."""
        self._require_name(self.transcript["processes"], name)
        env, _port = self._new_process_env(overrides)
        proc = subprocess.Popen(
            [str(self.binary)],
            cwd=str(self.work_root),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert proc.stdout is not None and proc.stderr is not None
        collected = b""
        deadline = time.monotonic() + window
        announced_line = None
        post_stop_has = False
        returncode = None
        full_stdout = ""
        full_stderr = ""
        health = {"status": None, "body": None}
        try:
            while time.monotonic() < deadline:
                remaining = max(0.0, deadline - time.monotonic())
                ready, _, _ = select.select([proc.stdout], [], [], min(remaining, 0.05))
                if ready:
                    chunk = os.read(proc.stdout.fileno(), 4096)
                    if not chunk:
                        break
                    collected += chunk
                    text = collected.decode("utf-8", "replace")
                    for line in text.splitlines():
                        if "listening on http://" in line:
                            announced_line = line.strip()
                            break
                    if announced_line:
                        break
                if proc.poll() is not None:
                    break
            if announced_line:
                match = re.search(r"listening on http://([^\s/]+)", announced_line)
                if match:
                    address = match.group(1)
                    if ":" in address:
                        host, port_text = address.rsplit(":", 1)
                        try:
                            response = raw_request(host.strip("[]"), int(port_text), "GET", "/api/health", timeout=3.0)
                            health = {
                                "status": response.status,
                                "body": response.json_or(response.text()),
                            }
                        except Exception as error:  # noqa: BLE001
                            health = {"status": None, "error": f"{type(error).__name__}: {error}"}
            # The listening line is printed just before the server future is
            # polled; a SIGTERM racing that instant can hit the default
            # disposition instead of the graceful handler.  The successful
            # health probe means the listener is up; give signal registration a
            # moment so the clean-drain assertion is deterministic.
            time.sleep(0.1)
            try:
                proc.send_signal(signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                rest_out, rest_err = proc.communicate(timeout=5.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                rest_out, rest_err = proc.communicate()
            full_stdout = (collected + rest_out).decode("utf-8", "replace")
            full_stderr = rest_err.decode("utf-8", "replace")
            post_stop_has = "listening on http://" in rest_out.decode("utf-8", "replace")
            returncode = proc.returncode
        except Exception:
            try:
                proc.kill()
                proc.wait(timeout=3)
            except Exception:
                pass
            raise
        record = {
            "announcement_seen_before_stop": announced_line is not None,
            "announcement_line": announced_line,
            "health_after_announcement": health,
            "post_stop_stdout_has_listening": post_stop_has,
            "failed": returncode != 0,
            "markers": {marker: marker in full_stderr for marker in markers},
            "_stdout": full_stdout,
            "_stderr": full_stderr,
            "_exit_code": returncode,
        }
        self.transcript["processes"][name] = record
        return record

    # -- runtime observation + snapshot ----------------------------------------------------
    def capture_runtime(self) -> dict:
        if self._fake is None:
            return {"local": {}, "kubectl": []}
        return self._fake.capture()

    def observe_runtime(self, name: str) -> None:
        self.observe(name, {"runtime": self.capture_runtime()})

    def _snapshot(self) -> None:
        tree: list[str] = []
        files: dict[str, str] = {}
        # Read the structured store before walking: console.db is captured as
        # its logical tables (only when it has rows) instead of SQLite bytes,
        # and its transient WAL/SHM sidecars are not part of the transcript.
        db_dump = snapshot_control_db(self.home)
        db_has_rows = any(
            db_dump.get(table) for table in CONTROL_DB_TABLES + REGISTRY_DB_TABLES
        )
        for dirpath, dirnames, filenames in os.walk(self.home, followlinks=False):
            dirnames.sort()
            filenames.sort()
            rel_dir = os.path.relpath(dirpath, self.home)
            if rel_dir == ".":
                rel_dir = ""
            # Do not descend into the fake-runtime plumbing; it is compared
            # through the invocation log instead.
            if rel_dir == ".fake-runtime" or rel_dir.startswith(".fake-runtime/"):
                dirnames[:] = []
                continue
            if ".fake-runtime" in dirnames:
                dirnames.remove(".fake-runtime")
            for dirname in list(dirnames):
                child = os.path.join(rel_dir, dirname) if rel_dir else dirname
                tree.append(child + "/")
            for filename in filenames:
                rel = os.path.join(rel_dir, filename) if rel_dir else filename
                basename = os.path.basename(rel)
                if basename in IGNORED_FILE_BASENAMES:
                    # host.pid names a live process and therefore differs per side.
                    tree.append(rel)
                    continue
                if basename in CONTROL_DB_SIDECAR_BASENAMES or basename in LEGACY_IMPORTED_BASENAMES:
                    # Transient SQLite state and inert renamed legacy files are
                    # not part of the logical contract.
                    continue
                if rel == CONTROL_DB_FILE:
                    if db_has_rows:
                        tree.append(rel)
                        files[rel] = compact_json(db_dump)
                    continue
                path = os.path.join(dirpath, filename)
                try:
                    if os.path.islink(path):
                        tree.append(rel)
                        continue
                    data = Path(path).read_bytes()
                except OSError:
                    continue
                tree.append(rel)
                files[rel] = data.decode("utf-8", "replace")
        self.transcript["tree"] = tree
        self.transcript["files"] = files
        self.transcript["runtime"] = self.capture_runtime()

    def finalize(self) -> dict:
        self._snapshot()
        return self.transcript
