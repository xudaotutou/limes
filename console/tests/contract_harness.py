#!/usr/bin/env python3
"""Black-box contract harness for the Limes console.

The checked-in golden store under console/tests/golden/ is the contract
reference.  Candidate-only golden mode runs the MoonBit console, captures its
normalised transcript and diffs it against the golden store.  When a Rust
console binary is supplied explicitly with --oracle-bin (the in-tree Rust
oracle was removed), oracle-vs-candidate parity and --write-golden are also
available.  --record-golden records explicitly selected scenarios from the
MoonBit candidate into the store and manifest (ADR 0024); it never diffs and
never runs an oracle.

Usage (or run through console/tests/run.sh):

    python3 console/tests/contract_harness.py [--list]
    python3 console/tests/contract_harness.py [--golden] [--case NAME]
    python3 console/tests/contract_harness.py [--oracle-bin PATH] [--case NAME]
    python3 console/tests/contract_harness.py --record-golden --case NAME
    python3 console/tests/contract_harness.py --record-golden --group GROUP
    python3 console/tests/contract_harness.py [--group GROUP] [--filter TEXT]

Exit codes: 0 all selected cases passed (or selected goldens were written with
--write-golden, or recorded with --record-golden), 1 at least one API/golden
failure, 2 harness/oracle error (including a recording scenario that failed
its own checks or crashed).
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

import harness_lib as H  # noqa: E402
import golden_lib as G  # noqa: E402

# Importing the case modules registers every case in H.CASES.
import cases_read  # noqa: E402,F401
import cases_launcher  # noqa: E402,F401
import cases_startup  # noqa: E402,F401


def sha256_short(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()[:16]


def describe_binary(label: str, path: Path) -> str:
    if not path.exists():
        return f"{label}: {path} (missing)"
    stat = path.stat()
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(stat.st_mtime))
    return f"{label}: {path} ({stat.st_size} bytes, mtime {stamp}, sha256 {sha256_short(path)})"


class HarnessError(Exception):
    pass


def oracle_usable(path: Path) -> bool:
    return path.is_file() and os.access(path, os.X_OK)


def configured_oracle(args) -> tuple[Path, bool]:
    """Return (absolute path, explicitly configured).

    Explicit means --oracle-bin or LIMES_CONTRACT_ORACLE_BIN.  The in-tree Rust
    console oracle was removed, so no default binary is consulted: supply one
    explicitly to use --write-golden, --oracle-only or parity mode.
    """
    if args.oracle_bin:
        path = Path(args.oracle_bin)
        explicit = True
    elif os.environ.get("LIMES_CONTRACT_ORACLE_BIN"):
        path = Path(os.environ["LIMES_CONTRACT_ORACLE_BIN"])
        explicit = True
    else:
        path = H.ORACLE_DEFAULT
        explicit = False
    # Side runs the binary with cwd set to its temp home, so the path must be absolute.
    return path.expanduser().absolute(), explicit


def resolve_oracle(args) -> Path:
    path, explicit = configured_oracle(args)
    if not explicit:
        raise HarnessError(
            "the in-tree Rust console oracle was removed; supply one explicitly with "
            "--oracle-bin PATH (or LIMES_CONTRACT_ORACLE_BIN) to use --write-golden, "
            "--oracle-only or oracle-vs-candidate parity.\n"
            "To check the candidate against the checked-in golden store, run "
            "console/tests/run.sh --golden."
        )
    if not oracle_usable(path):
        raise HarnessError(
            f"oracle binary not found or not executable: {path} "
            "(--oracle-bin / LIMES_CONTRACT_ORACLE_BIN)\n"
            "Supply a Rust limes-console binary explicitly, or run "
            "console/tests/run.sh --golden against the checked-in golden store."
        )
    return path


def resolve_candidate(explicit: str | None) -> Path | None:
    if explicit:
        candidates = [Path(explicit).expanduser().absolute()]
    elif os.environ.get("LIMES_CONTRACT_CANDIDATE_BIN"):
        candidates = [Path(os.environ["LIMES_CONTRACT_CANDIDATE_BIN"]).expanduser().absolute()]
    else:
        # The canonical artifact is build/console/limes-console from "just
        # moon-console".  Fall back to the raw release/debug builds agents may
        # have produced; the newest-artifact note below warns when one is fresher.
        candidates = [H.CANDIDATE_BUILD_OUTPUT, H.CANDIDATE_DEFAULT, H.CANDIDATE_DEBUG]
    existing = [path for path in candidates if path.is_file() and os.access(path, os.X_OK)]
    return existing[0] if existing else None


def newer_candidate_note(chosen: Path) -> str | None:
    newer = [
        path
        for path in (H.CANDIDATE_DEFAULT, H.CANDIDATE_BUILD_OUTPUT, H.CANDIDATE_DEBUG)
        if path.is_file() and path.resolve() != chosen.resolve() and path.stat().st_mtime > chosen.stat().st_mtime + 1.0
    ]
    if not newer:
        return None
    details = ", ".join(f"{path} ({time.strftime('%H:%M:%S', time.gmtime(path.stat().st_mtime))}Z)" for path in newer)
    return f"NOTE: newer candidate artifact(s) exist: {details}; pass --candidate-bin PATH to test one"


def oracle_is_stale(oracle: Path) -> str | None:
    sources = []
    for base in (H.REPO_ROOT / "crates" / "console" / "src", H.REPO_ROOT / "crates" / "session" / "src"):
        if base.is_dir():
            sources.extend(base.rglob("*.rs"))
    for manifest in (
        H.REPO_ROOT / "crates" / "console" / "Cargo.toml",
        H.REPO_ROOT / "crates" / "session" / "Cargo.toml",
    ):
        if manifest.is_file():
            sources.append(manifest)
    if not sources:
        return None
    newest = max(path.stat().st_mtime for path in sources)
    if newest > oracle.stat().st_mtime + 1.0:
        return (
            "WARNING: oracle binary is older than the Rust console/session sources; "
            "rebuild it with: cargo build -p limes-console --bin limes-console"
        )
    return None


def filter_cases(args) -> list[H.Case]:
    names = list(args.case or [])
    groups = set(args.group or [])
    selected = []
    seen = set()
    for case in H.CASES:
        if case.full_name in seen:
            raise SystemExit(f"contract harness: duplicate case name {case.full_name}")
        seen.add(case.full_name)
        if names:
            if case.full_name not in names and case.name not in names:
                continue
        if groups and case.group not in groups:
            continue
        if args.filter and args.filter not in case.full_name and args.filter not in case.description:
            continue
        selected.append(case)
    if names:
        known = {case.full_name for case in H.CASES} | {case.name for case in H.CASES}
        unknown = [name for name in names if name not in known]
        if unknown:
            raise SystemExit("contract harness: unknown case(s): " + ", ".join(unknown))
    return selected


def classify_diff(diff: str) -> str:
    """Split a parity difference into API behaviour vs launcher runtime protocol."""
    path = diff.split(":", 1)[0]
    if path.startswith("runtime.") or ".runtime." in path or ".runtime[" in path:
        return "runtime"
    if path.startswith("observations.") and "runtime" in path:
        return "runtime"
    return "api"


def runtime_shape(raw: dict) -> str:
    """A compact view of which runtime commands each side issued."""
    runtime = raw.get("runtime", {})
    parts = []
    for name, calls in sorted(runtime.get("local", {}).items()):
        commands = [(call.get("args") or [""])[0] for call in calls]
        parts.append(f"{name}={commands}")
    kubectl = runtime.get("kubectl", [])
    if kubectl:
        commands = []
        for call in kubectl:
            args = call.get("args", [])
            sub = next((arg for arg in args if arg in ("create", "get", "delete")), args[0] if args else "")
            commands.append(sub)
        parts.append(f"kubectl={commands}")
    return ", ".join(parts) if parts else "(none)"


def print_case_list(cases: list[H.Case]) -> None:
    groups: dict[str, list[H.Case]] = {}
    for case in cases:
        groups.setdefault(case.group, []).append(case)
    for group, items in groups.items():
        print(f"[{group}]")
        for case in items:
            flags = " (unix only)" if case.unix_only else ""
            print(f"  {case.full_name}{flags}\n      {case.description}")


def run_side(case: H.Case, side_name: str, binary: Path, keep: bool) -> dict:
    prefix = "limes-contract-" + "".join(
        ch if ch.isalnum() or ch in "-_" else "-" for ch in case.name
    )
    work = Path(tempfile.mkdtemp(prefix=f"{prefix}-{side_name}-", dir=os.environ.get("TMPDIR") or None))
    ctx = H.Side(side_name, binary, work, case)
    error_kind = None
    error_message = None
    error_traceback = None
    try:
        case.fn(ctx)
    except H.OracleCheckError as error:
        error_kind = "oracle"
        error_message = str(error)
    except H.CandidateCheckError as error:
        error_kind = "candidate"
        error_message = str(error)
    except Exception as error:  # noqa: BLE001
        error_kind = "crash"
        error_message = f"{type(error).__name__}: {error}"
        error_traceback = traceback.format_exc()
    raw = ctx.finalize()
    ctx.stop()
    norm = H.normalize_transcript(raw, ctx.home)
    stdout, stderr = ctx.server_logs()
    return {
        "ctx": ctx,
        "work": work,
        "raw": raw,
        "norm": norm,
        "error_kind": error_kind,
        "error_message": error_message,
        "error_traceback": error_traceback,
        "server_stdout": stdout,
        "server_stderr": stderr,
    }


def _process_details(side: dict, other: dict | None) -> list[str]:
    """Raw process output for process steps whose compared result differs."""
    lines: list[str] = []
    raw_procs = side["raw"].get("processes", {})
    other_procs = (other or {}).get("raw", {}).get("processes", {})
    for name, record in raw_procs.items():
        other_record = other_procs.get(name, {})
        compared_keys = ("failed", "timed_out", "stdout_has_listening", "markers")
        differs = other is not None and any(record.get(key) != other_record.get(key) for key in compared_keys)
        if other is not None and not differs:
            continue
        lines.append(f"    process {name}:")
        for label in ("_exit_code", "_stdout", "_stderr"):
            value = record.get(label)
            if value is None or value == "":
                continue
            text = str(value)
            if len(text) > 1200:
                text = text[:1200] + f"... ({len(text)} chars)"
            lines.append(f"      {label}: {text.rstrip()}")
    return lines


def _server_details(side: dict) -> list[str]:
    lines: list[str] = []
    stdout = side.get("server_stdout", "")
    stderr = side.get("server_stderr", "")
    if stderr.strip():
        text = stderr.strip()
        if len(text) > 1200:
            text = text[:1200] + f"... ({len(text)} chars)"
        lines.append(f"    server stderr: {text.rstrip()}")
    if stdout.strip():
        text = stdout.strip()
        if len(text) > 600:
            text = text[:600] + f"... ({len(text)} chars)"
        lines.append(f"    server stdout: {text.rstrip()}")
    return lines


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="console/tests/run.sh",
        description=(
            "Black-box contract harness for the MoonBit console: candidate-only golden mode by "
            "default, with optional oracle-vs-candidate parity against a supplied Rust binary."
        ),
    )
    parser.add_argument("--list", action="store_true", help="list the cases and exit")
    parser.add_argument("--case", action="append", metavar="NAME", help="run one case (group/name or name); repeatable")
    parser.add_argument("--group", action="append", metavar="GROUP", help="run one group (read, write, retention, launcher, k8s, startup); repeatable")
    parser.add_argument("--filter", metavar="TEXT", help="run cases whose name or description contains TEXT")
    parser.add_argument("--oracle-only", action="store_true", help="only verify a supplied Rust oracle binary against the scenario's sanity checks")
    parser.add_argument(
        "--golden",
        action="store_true",
        help="candidate-only mode: run the candidate and diff it against console/tests/golden/ (the default; no oracle required)",
    )
    parser.add_argument(
        "--write-golden",
        action="store_true",
        help="run a supplied Rust oracle binary (--oracle-bin) for the selected cases and record normalized golden transcripts under console/tests/golden/ (records from a supplied oracle)",
    )
    parser.add_argument(
        "--record-golden",
        action="store_true",
        help="candidate-only: record the selected scenarios' normalised transcripts into the golden store and manifest (requires --case or --group; never diffs)",
    )
    parser.add_argument("--oracle-bin", metavar="PATH", help="supplied Rust oracle binary (the in-tree oracle was removed; --write-golden/--oracle-only/parity require it)")
    parser.add_argument("--candidate-bin", metavar="PATH", help="MoonBit candidate binary")
    parser.add_argument("--build-oracle", action="store_true", help="run cargo build -p limes-console --bin limes-console first (only for a supplied oracle build)")
    parser.add_argument("--max-diffs", type=int, default=25, help="API differences printed per failing case (default 25)")
    parser.add_argument(
        "--strict-runtime-protocol",
        action="store_true",
        help="make launcher runtime-command differences fail a case (default: advisory, still reported)",
    )
    parser.add_argument("--ignore-runtime-protocol", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--verbose", action="store_true", help="print oracle/candidate process output for failing process cases too")
    parser.add_argument("--keep", action="store_true", help="keep temp homes and print their paths")
    parser.add_argument("--report", metavar="PATH", help="write the full report here (default: /tmp/limes-console-contract-<ts>.txt)")
    args = parser.parse_args(argv)

    if sum((args.oracle_only, args.golden, args.write_golden, args.record_golden)) > 1:
        parser.error(
            "--oracle-only, --golden, --write-golden and --record-golden are mutually exclusive"
        )

    if args.record_golden and (args.oracle_bin or args.build_oracle):
        parser.error(
            "--record-golden records from the candidate; use --write-golden --oracle-bin for an oracle run"
        )

    if args.record_golden and not args.case and not args.group:
        parser.error(
            "--record-golden requires explicit selection: --case NAME or --group GROUP"
        )

    if args.build_oracle and args.golden:
        print("contract harness: --golden does not use the oracle; skipping --build-oracle", file=sys.stderr)
    elif args.build_oracle:
        cargo = shutil.which("cargo")
        if cargo is None:
            fallback = Path.home() / ".cargo" / "bin" / "cargo"
            cargo = str(fallback) if fallback.is_file() else None
        if cargo is None:
            print("contract harness: cargo not found on PATH (looked for ~/.cargo/bin/cargo)", file=sys.stderr)
            return 2
        print(f"building Rust oracle: {cargo} build -p limes-console --bin limes-console", flush=True)
        completed = subprocess.run(
            [cargo, "build", "-p", "limes-console", "--bin", "limes-console"],
            cwd=str(H.REPO_ROOT),
        )
        if completed.returncode != 0:
            print("contract harness: cargo build failed", file=sys.stderr)
            return 2

    selected = filter_cases(args)
    if args.list:
        print_case_list(selected)
        return 0

    _oracle_path, oracle_explicit = configured_oracle(args)
    fallback_reason = None
    if args.record_golden:
        mode = "record-golden"
    elif args.write_golden:
        mode = "write-golden"
    elif args.oracle_only:
        mode = "oracle-only"
    elif args.golden:
        mode = "golden"
    elif oracle_explicit:
        mode = "parity"
    else:
        # The in-tree Rust oracle was removed: golden mode is the default,
        # and a stale binary under target/debug is never consulted implicitly.
        mode = "golden"

    golden_dir = G.GOLDEN_DIR
    oracle = None
    candidate = None
    manifest = None

    if mode in ("golden", "record-golden"):
        candidate = resolve_candidate(args.candidate_bin)
        if candidate is None:
            print(
                "contract harness: no MoonBit console candidate binary found.\n"
                "Build it with: just moon-console (or moon build --release console/src),\n"
                "or pass --candidate-bin PATH.",
                file=sys.stderr,
            )
            return 2
        if mode == "golden":
            try:
                manifest = G.load_manifest(golden_dir)
            except G.GoldenError as error:
                prefix = f"{fallback_reason}, and there is no usable golden store" if fallback_reason else "no usable golden store"
                print(f"contract harness: {prefix}: {error}", file=sys.stderr)
                return 2
        elif G.manifest_path(golden_dir).is_file():
            # A broken store must be fixed before recording: loading validates
            # recordedFrom and the entry shape, and we must preserve the
            # untouched cases' provenance when the manifest is rewritten.
            try:
                manifest = G.load_manifest(golden_dir)
            except G.GoldenError as error:
                print(
                    f"contract harness: no usable golden store to record into: {error}",
                    file=sys.stderr,
                )
                return 2
    else:
        try:
            oracle = resolve_oracle(args)
        except HarnessError as error:
            print(f"contract harness: {error}", file=sys.stderr)
            return 2
        if mode == "parity":
            candidate = resolve_candidate(args.candidate_bin)
            if candidate is None:
                print(
                    "contract harness: no MoonBit console candidate binary found.\n"
                    "Build it with: just moon-console (or moon build --release console/src),\n"
                    "or use --oracle-only to check the scenarios against the Rust oracle alone,\n"
                    "or pass --candidate-bin PATH.",
                    file=sys.stderr,
                )
                return 2

    comparison = {
        "parity": "oracle-vs-candidate",
        "golden": "candidate-only golden mode (checked-in normalized reference transcripts)",
        "oracle-only": "oracle-only sanity",
        "write-golden": "write-golden (regenerate the golden store from a supplied Rust oracle binary)",
        "record-golden": "record-golden (candidate-recorded golden store)",
    }[mode]

    report_path = Path(
        args.report
        or Path(tempfile.gettempdir()) / f"limes-console-contract-{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}.txt"
    )
    report_lines: list[str] = []

    def report(line: str = "") -> None:
        report_lines.append(line)

    started = time.time()
    report("Limes console black-box contract report")
    report(f"started: {time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(started))}")
    report(f"comparison: {comparison}")
    if mode in ("golden", "record-golden"):
        report(
            "oracle: (not used; "
            + ("golden mode)" if mode == "golden" else "recording goldens from the candidate)")
        )
        report(f"golden store: {golden_dir}")
    else:
        report(describe_binary("oracle", oracle))
        if mode == "write-golden":
            report(f"golden store: {golden_dir}")
    if candidate is not None:
        report(describe_binary("candidate", candidate))
    elif mode == "oracle-only":
        report("candidate: (oracle-only run)")
    else:
        report("candidate: (not used)")
    report(f"cases selected: {len(selected)}")
    runtime_strict = args.strict_runtime_protocol
    if mode in ("parity", "golden"):
        if runtime_strict:
            report("mode: launcher runtime-protocol differences are strict (fail a case)")
        else:
            report("mode: launcher runtime-protocol differences are advisory (pass, still reported); --strict-runtime-protocol to fail")
    stale = oracle_is_stale(oracle) if oracle is not None else None
    if stale:
        report(stale)
    if fallback_reason:
        report(fallback_reason)
    report("")

    if mode in ("golden", "record-golden"):
        if fallback_reason:
            print(fallback_reason)
        print(f"candidate: {candidate}")
        print(f"golden:    {golden_dir}")
    else:
        print(f"oracle:    {oracle}")
        if candidate is not None:
            print(f"candidate: {candidate}")
        if stale:
            print(stale)
    if candidate is not None:
        candidate_note = newer_candidate_note(candidate)
        if candidate_note:
            report(candidate_note)
            print(candidate_note)
    run_note = {
        "parity": "",
        "golden": " (golden)",
        "oracle-only": " (oracle-only)",
        "write-golden": " (writing goldens from oracle)",
        "record-golden": " (recording goldens from the candidate)",
    }[mode]
    print(f"running {len(selected)} case(s){run_note}...", flush=True)

    passed: list[str] = []
    failed: list[str] = []
    errored: list[str] = []
    skipped: list[str] = []
    written: list[str] = []
    advisory_cases = 0
    oracle_label = "golden" if mode in ("golden", "record-golden") else "oracle"

    for case in selected:
        if case.unix_only and os.name != "posix":
            skipped.append(case.full_name)
            print(f"SKIP  {case.full_name} (requires Unix)")
            report(f"SKIP {case.full_name}: requires Unix")
            continue
        if mode == "record-golden":
            # Candidate-only recording (ADR 0024): never diff, never run an
            # oracle.  A scenario that fails its own candidate-side checks or
            # crashes is an error and writes nothing for that case.
            candidate_result = run_side(case, "candidate", candidate, args.keep)
            if args.keep:
                report(f"  candidate home: {candidate_result['work']}")
            if candidate_result["error_kind"] is not None:
                errored.append(case.full_name)
                kind = candidate_result["error_kind"]
                message = candidate_result["error_message"] or "candidate scenario failed"
                if kind == "candidate":
                    headline = "candidate check failed"
                elif kind == "crash":
                    headline = "candidate scenario crashed"
                else:
                    headline = f"candidate scenario check failed ({kind})"
                print(f"ERROR {case.full_name}: {headline}: {message}")
                report(f"ERROR {case.full_name}: {headline}: {message}")
                if candidate_result["error_traceback"]:
                    report(candidate_result["error_traceback"].rstrip())
                for line in _server_details(candidate_result):
                    report(line)
                report("")
                if not args.keep:
                    shutil.rmtree(candidate_result["work"], ignore_errors=True)
                continue
            try:
                written_path = G.write_golden(
                    case,
                    G.canonicalize_transcript_runtime(candidate_result["norm"]),
                    recorded_from="candidate",
                    golden_dir=golden_dir,
                )
            except (G.GoldenError, OSError) as error:
                errored.append(case.full_name)
                print(f"ERROR {case.full_name}: could not write golden: {error}")
                report(f"ERROR {case.full_name}: could not write golden: {error}")
                report("")
            else:
                written.append(case.full_name)
                relative = written_path.relative_to(golden_dir)
                print(f"RECORDED {case.full_name} ({relative})")
                report(f"RECORDED {case.full_name}: {relative}")
            if not args.keep:
                shutil.rmtree(candidate_result["work"], ignore_errors=True)
            continue
        golden_path = None
        if mode == "golden":
            try:
                golden_transcript, golden_path = G.load_golden(case, manifest, golden_dir)
            except G.GoldenError as error:
                errored.append(case.full_name)
                print(f"ERROR {case.full_name}: {error}")
                report(f"ERROR {case.full_name}: {error}")
                report("")
                continue
            # A candidate-only golden run has no oracle side; present the stored
            # transcript through the same comparison code so diffing and runtime
            # advisory classification stay identical to parity mode.
            oracle_result = {
                "ctx": None,
                "work": None,
                "raw": {
                    "processes": golden_transcript["processes"],
                    "runtime": golden_transcript["runtime"],
                },
                "norm": golden_transcript,
                "error_kind": None,
                "error_message": None,
                "error_traceback": None,
                "server_stdout": "",
                "server_stderr": "",
            }
        else:
            oracle_result = run_side(case, "oracle", oracle, args.keep)
            if args.keep:
                report(f"  oracle home: {oracle_result['work']}")
            if oracle_result["error_kind"] == "oracle":
                errored.append(case.full_name)
                print(f"ERROR {case.full_name}: oracle check failed")
                print(f"      {oracle_result['error_message']}")
                report(f"ERROR {case.full_name}: oracle check failed: {oracle_result['error_message']}")
                if oracle_result["error_traceback"]:
                    report(oracle_result["error_traceback"].rstrip())
                report("")
                if not args.keep:
                    shutil.rmtree(oracle_result["work"], ignore_errors=True)
                continue
            if oracle_result["error_kind"] == "crash":
                errored.append(case.full_name)
                print(f"ERROR {case.full_name}: oracle scenario crashed")
                print(f"      {oracle_result['error_message']}")
                report(f"ERROR {case.full_name}: oracle scenario crashed: {oracle_result['error_message']}")
                report(oracle_result["error_traceback"] or "")
                for line in _server_details(oracle_result):
                    report(line)
                report("")
                if not args.keep:
                    shutil.rmtree(oracle_result["work"], ignore_errors=True)
                continue

            if mode == "oracle-only":
                passed.append(case.full_name)
                print(f"ORACLE-OK {case.full_name}")
                report(f"ORACLE-OK {case.full_name}")
                if not args.keep:
                    shutil.rmtree(oracle_result["work"], ignore_errors=True)
                continue

            if mode == "write-golden":
                try:
                    written_path = G.write_golden(
                        case,
                        oracle_result["norm"],
                        recorded_from="oracle",
                        golden_dir=golden_dir,
                    )
                except (G.GoldenError, OSError) as error:
                    errored.append(case.full_name)
                    print(f"ERROR {case.full_name}: could not write golden: {error}")
                    report(f"ERROR {case.full_name}: could not write golden: {error}")
                    report("")
                else:
                    written.append(case.full_name)
                    relative = written_path.relative_to(golden_dir)
                    print(f"WROTE {case.full_name} ({relative})")
                    report(f"WROTE {case.full_name}: {relative}")
                if not args.keep:
                    shutil.rmtree(oracle_result["work"], ignore_errors=True)
                continue

        candidate_result = run_side(case, "candidate", candidate, args.keep)
        if args.keep:
            report(f"  candidate home: {candidate_result['work']}")
        if case.expected_divergence:
            if candidate_result["error_kind"] is None:
                passed.append(case.full_name)
                print(f"PASS  {case.full_name} (expected divergence)")
                print(f"      {case.expected_divergence}")
                report(f"PASS  {case.full_name} (expected divergence: {case.expected_divergence})")
                if golden_path is not None:
                    report(f"  golden: {golden_path.relative_to(golden_dir)} (not diffed; expected divergence)")
                report(f"  {oracle_label} observations: {H._brief(oracle_result['norm'].get('observations', {}), 700)}")
                report(f"  candidate observations: {H._brief(candidate_result['norm'].get('observations', {}), 700)}")
            else:
                failed.append(case.full_name)
                kind = candidate_result["error_kind"]
                message = candidate_result["error_message"] or "candidate scenario failed"
                print(f"FAIL  {case.full_name} (expected-divergence candidate check: {kind})")
                print(f"      {message}")
                report(f"FAIL  {case.full_name} (expected-divergence candidate check: {kind}): {message}")
                if candidate_result["error_traceback"]:
                    report(candidate_result["error_traceback"].rstrip())
            if not args.keep:
                if oracle_result["work"] is not None:
                    shutil.rmtree(oracle_result["work"], ignore_errors=True)
                shutil.rmtree(candidate_result["work"], ignore_errors=True)
            continue
        # Golden mode canonicalises runtime invocation order on both sides: the
        # oracle iterates some container sets in hash order, and runtime protocol
        # is advisory anyway.  API steps, observations, files and processes are
        # compared exactly as in oracle-vs-candidate mode.
        candidate_norm = (
            G.canonicalize_transcript_runtime(candidate_result["norm"])
            if mode == "golden"
            else candidate_result["norm"]
        )
        candidate_shape_source = candidate_norm if mode == "golden" else candidate_result["raw"]
        # Do not let a large runtime-protocol diff flood (local launcher cases
        # routinely have hundreds of advisory runtime differences) push the
        # later `files`/`tree` sections past diff_values' default cap and hide
        # real API differences from pass/fail classification.
        all_diffs = H.diff_values(
            oracle_result["norm"], candidate_norm, oracle_label=oracle_label, limit=10_000_000
        )
        api_diffs = [diff for diff in all_diffs if classify_diff(diff) == "api"]
        runtime_diffs = [diff for diff in all_diffs if classify_diff(diff) == "runtime"]
        runtime_advisory = (
            not runtime_strict
            and not api_diffs
            and candidate_result["error_kind"] is None
        )
        case_ok = not api_diffs and (not runtime_diffs or runtime_advisory) and candidate_result["error_kind"] is None
        if case_ok:
            passed.append(case.full_name)
            if runtime_advisory and runtime_diffs:
                advisory_cases += 1
                print(f"PASS  {case.full_name} (runtime protocol advisory: {len(runtime_diffs)} difference(s))")
                report(f"PASS  {case.full_name} (runtime protocol advisory: {len(runtime_diffs)} difference(s))")
                shape_line = (
                    f"runtime shape: {oracle_label}=[{runtime_shape(oracle_result['raw'])}] "
                    f"candidate=[{runtime_shape(candidate_shape_source)}]"
                )
                print(f"      {shape_line}")
                report(f"  {shape_line}")
                for diff in runtime_diffs[:3]:
                    print(f"      [runtime] {diff}")
                if len(runtime_diffs) > 3:
                    print(f"      ... {len(runtime_diffs) - 3} more runtime protocol differences in the report")
                for diff in runtime_diffs:
                    report(f"  [runtime] {diff}")
            else:
                print(f"PASS  {case.full_name}")
                report(f"PASS  {case.full_name}")
            if not args.keep:
                if oracle_result["work"] is not None:
                    shutil.rmtree(oracle_result["work"], ignore_errors=True)
                shutil.rmtree(candidate_result["work"], ignore_errors=True)
            continue

        failed.append(case.full_name)
        header = (
            f"{len(all_diffs)} diffs: {len(api_diffs)} api, {len(runtime_diffs)} runtime protocol"
        )
        print(f"FAIL  {case.full_name} ({header})")
        report(f"FAIL  {case.full_name} ({header})")
        if runtime_diffs:
            shape_line = (
                f"runtime shape: {oracle_label}=[{runtime_shape(oracle_result['raw'])}] "
                f"candidate=[{runtime_shape(candidate_shape_source)}]"
            )
            print(f"      {shape_line}")
            report(f"  {shape_line}")
        for diff in api_diffs[: args.max_diffs]:
            print(f"      [api] {diff}")
        if len(api_diffs) > args.max_diffs:
            print(f"      ... {len(api_diffs) - args.max_diffs} more API differences in the report")
        for diff in api_diffs:
            report(f"  [api] {diff}")
        runtime_shown = runtime_diffs if args.verbose else runtime_diffs[:5]
        for diff in runtime_shown:
            print(f"      [runtime] {diff}")
        if len(runtime_diffs) > len(runtime_shown):
            print(f"      ... {len(runtime_diffs) - len(runtime_shown)} more runtime protocol differences in the report")
        for diff in runtime_diffs:
            report(f"  [runtime] {diff}")
        if candidate_result["error_kind"]:
            detail = f"  candidate scenario {candidate_result['error_kind']}: {candidate_result['error_message']}"
            print(f"      {detail.strip()}")
            report(detail)
            if candidate_result["error_traceback"]:
                report(candidate_result["error_traceback"].rstrip())
        if candidate_result["raw"]["processes"]:
            for line in _process_details(candidate_result, oracle_result):
                report(line)
                if args.verbose:
                    print(line)
        if candidate_result["ctx"]._start_error or any(
            "error" in step for step in candidate_result["raw"].get("steps", {}).values()
        ):
            for line in _server_details(candidate_result):
                report(line)
                if args.verbose:
                    print(line)
        report("")
        if not args.keep:
            if oracle_result["work"] is not None:
                shutil.rmtree(oracle_result["work"], ignore_errors=True)
            shutil.rmtree(candidate_result["work"], ignore_errors=True)

    if mode in ("write-golden", "record-golden"):
        provenance = G.existing_provenance(golden_dir)
        stamp = "candidate" if mode == "record-golden" else "oracle"
        for name in written:
            provenance[name] = stamp
        try:
            manifest_written = G.write_manifest(H.CASES, provenance, golden_dir)
        except (G.GoldenError, OSError) as error:
            errored.append("golden/manifest.json")
            print(f"ERROR golden manifest: could not write {G.manifest_path(golden_dir)}: {error}")
            report(f"ERROR golden manifest: could not write {G.manifest_path(golden_dir)}: {error}")
        else:
            report(f"golden manifest: {manifest_written}")

    elapsed = time.time() - started
    advisory_note = f" ({advisory_cases} with runtime-protocol advisory)" if advisory_cases else ""
    if mode in ("write-golden", "record-golden"):
        summary = (
            f"summary: {len(written)} golden file(s) written, {len(failed)} failed, "
            f"{len(errored)} errors, {len(skipped)} skipped in {elapsed:.1f}s"
        )
    else:
        summary = (
            f"summary: {len(passed)} passed{advisory_note}, {len(failed)} failed, {len(errored)} errors, "
            f"{len(skipped)} skipped in {elapsed:.1f}s"
        )
    print(summary)
    report("")
    report(summary)
    report(f"report: {report_path}")
    try:
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text("\n".join(report_lines) + "\n", encoding="utf-8")
        print(f"report: {report_path}")
    except OSError as error:
        print(f"contract harness: could not write report {report_path}: {error}", file=sys.stderr)

    if errored:
        return 2
    if failed:
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("contract harness: interrupted", file=sys.stderr)
        sys.exit(130)
