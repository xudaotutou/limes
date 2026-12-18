"""Golden transcript store for the Limes console black-box contract harness.

The Rust console oracle (crates/console) is removed at cutover, so the golden
store keeps the black-box contract alive.  A golden file is the *normalised*
transcript of one scenario captured from the oracle (the same
`harness_lib.normalise_transcript` output the oracle-vs-candidate mode diffs),
so no fixture home paths, ports, pids, generated session ids or timestamps are
stored.  Exceptions: `startup/startup_fail_closed` was regenerated from the MoonBit
candidate after the multi-user removal, and `launcher/local_create`,
`launcher/local_create_docker` and `launcher/local_create_generated_id` were
regenerated from the candidate after the local usage-ledger/Kiri `--user` change.
New cases may be recorded from the candidate with `--record-golden`; each
manifest entry carries `recordedFrom: "oracle" | "candidate"` so the store says
which lineage a transcript has (ADR 0024).  The provenance lives only in the
manifest, never in the golden transcript file.

Launcher runtime-protocol calls (the fake podman/docker/kiri/kubectl argv and
the runtime observations) are kept in the transcript for diagnostics and
marked advisory: the runner classifies them exactly as it classifies
oracle-vs-candidate diffs, so MoonBit's deliberate launcher preflight
differences do not fail a golden case unless `--strict-runtime-protocol` is
given.

Layout:

    console/tests/golden/manifest.json           index + case metadata
    console/tests/golden/<group>/<name>.json     one normalised transcript per case

The manifest is regenerated from the case registry (`harness_lib.CASES`), so
it also records each case's description, Unix-only flag and tracked expected
divergence.  Files are written atomically and deterministically (no generation
timestamp) so regenerating an unchanged contract produces no diff.
"""

from __future__ import annotations

import json
import os
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
GOLDEN_DIR = TESTS_DIR / "golden"

SCHEMA = 1
MANIFEST_NAME = "manifest.json"
TRANSCRIPT_KEYS = ("steps", "observations", "processes", "runtime", "files", "tree")
PROVENANCE_VALUES = {"oracle", "candidate"}
MANIFEST_DESCRIPTION = (
    "Normalized reference transcripts for the Limes console black-box contract. "
    "Compare with console/tests/run.sh --golden; launcher runtime-protocol calls "
    "are stored in canonical invocation order and are advisory unless "
    "--strict-runtime-protocol is given."
)


class GoldenError(Exception):
    """The golden store is missing, unreadable or malformed."""


def golden_relpath(case) -> str:
    """Repository-relative (tests-relative) path of a case's golden file."""
    return f"{case.group}/{case.name}.json"


def manifest_path(golden_dir: Path | None = None) -> Path:
    return (golden_dir or GOLDEN_DIR) / MANIFEST_NAME


def manifest_case_entry(case, recorded_from=None) -> dict:
    entry = {
        "case": case.full_name,
        "group": case.group,
        "description": case.description,
        "file": golden_relpath(case),
        "unix_only": bool(case.unix_only),
        "expected_divergence": case.expected_divergence,
    }
    if recorded_from is not None:
        entry["recordedFrom"] = recorded_from
    return entry


def manifest_document(cases, provenance=None) -> dict:
    provenance = provenance or {}
    return {
        "schema": SCHEMA,
        "description": MANIFEST_DESCRIPTION,
        "runtime_protocol": "advisory",
        "cases": [
            manifest_case_entry(case, provenance.get(case.full_name)) for case in cases
        ],
    }


def _call_sort_key(call) -> str:
    return json.dumps(call, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def canonicalize_runtime_capture(capture):
    """Sort runtime invocations so the oracle's non-deterministic inspect order is stable.

    The Rust console iterates some session/container collections in hash order,
    so the same scenario can emit the same runtime invocations in a different
    order.  Runtime protocol is advisory, and its *order* is not part of the
    contract; sorting by argv/stdin makes `--write-golden` reproducible and
    keeps order-only noise out of golden diffs.  API steps and files are never
    reordered.
    """
    if not isinstance(capture, dict):
        return capture
    out = {}
    for key, value in capture.items():
        if key == "local" and isinstance(value, dict):
            out[key] = {
                name: sorted(calls, key=_call_sort_key) if isinstance(calls, list) else calls
                for name, calls in sorted(value.items())
            }
        elif key == "kubectl" and isinstance(value, list):
            out[key] = sorted(value, key=_call_sort_key)
        else:
            out[key] = value
    return out


def _canonicalize_runtime_values(value):
    if isinstance(value, dict):
        if (
            "local" in value
            and "kubectl" in value
            and isinstance(value.get("local"), dict)
            and isinstance(value.get("kubectl"), list)
        ):
            return canonicalize_runtime_capture(value)
        return {key: _canonicalize_runtime_values(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_canonicalize_runtime_values(item) for item in value]
    return value


def canonicalize_transcript_runtime(transcript: dict) -> dict:
    """Return a copy of a normalised transcript with runtime-protocol calls canonically ordered."""
    out = dict(transcript)
    out["runtime"] = _canonicalize_runtime_values(transcript.get("runtime", {}))
    out["observations"] = _canonicalize_runtime_values(transcript.get("observations", {}))
    return out


def _write_json(path: Path, document: dict) -> None:
    """Write deterministic, human-readable JSON atomically."""
    path.parent.mkdir(parents=True, exist_ok=True)
    text = json.dumps(document, indent=2, ensure_ascii=False) + "\n"
    temporary = path.with_name(f"{path.name}.tmp.{os.getpid()}")
    try:
        temporary.write_text(text, encoding="utf-8")
        os.replace(temporary, path)
    except BaseException:
        try:
            temporary.unlink()
        except OSError:
            pass
        raise


def existing_provenance(golden_dir: Path | None = None) -> dict[str, str]:
    """Return the manifest's `recordedFrom` map, or {} when it is unreadable/invalid."""
    path = manifest_path(golden_dir)
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(raw, dict) or raw.get("schema") != SCHEMA:
        return {}
    if not isinstance(raw.get("cases"), list):
        return {}
    provenance: dict[str, str] = {}
    for entry in raw["cases"]:
        if not isinstance(entry, dict):
            continue
        name = entry.get("case")
        recorded_from = entry.get("recordedFrom")
        if isinstance(name, str) and recorded_from in PROVENANCE_VALUES:
            provenance[name] = recorded_from
    return provenance


def write_manifest(cases, provenance=None, golden_dir: Path | None = None) -> Path:
    """Write the manifest, preserving existing provenance for untouched cases.

    With `provenance=None` the existing manifest's `recordedFrom` map is carried
    over; otherwise the passed map is merged over the existing one.
    """
    path = manifest_path(golden_dir)
    existing = existing_provenance(golden_dir)
    merged = existing if provenance is None else {**existing, **provenance}
    _write_json(path, manifest_document(cases, merged))
    return path


def load_manifest(golden_dir: Path | None = None) -> dict:
    path = manifest_path(golden_dir)
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise GoldenError(
            f"golden manifest not found: {path}; generate the store with "
            "console/tests/run.sh --write-golden --oracle-bin PATH (requires a supplied Rust oracle binary)"
        ) from None
    except (OSError, ValueError) as error:
        raise GoldenError(f"could not read golden manifest {path}: {error}") from error
    if not isinstance(raw, dict):
        raise GoldenError(f"golden manifest {path} is not a JSON object")
    if raw.get("schema") != SCHEMA:
        raise GoldenError(
            f"golden manifest {path}: unsupported schema {raw.get('schema')!r} "
            f"(expected {SCHEMA}; regenerate with --write-golden)"
        )
    entries = raw.get("cases")
    if not isinstance(entries, list):
        raise GoldenError(f"golden manifest {path}: 'cases' must be a list")
    seen = set()
    for entry in entries:
        if not isinstance(entry, dict):
            raise GoldenError(f"golden manifest {path}: malformed case entry {entry!r}")
        for field in ("case", "group", "file"):
            if not isinstance(entry.get(field), str) or not entry[field]:
                raise GoldenError(f"golden manifest {path}: case entry missing {field!r}: {entry!r}")
        if entry["case"] in seen:
            raise GoldenError(f"golden manifest {path}: duplicate case {entry['case']!r}")
        seen.add(entry["case"])
        if "recordedFrom" in entry and entry["recordedFrom"] not in PROVENANCE_VALUES:
            raise GoldenError(
                f"golden manifest {path}: case {entry['case']!r} has invalid recordedFrom "
                f"{entry['recordedFrom']!r} (expected 'oracle' or 'candidate')"
            )
    return raw


def manifest_entry(manifest: dict, case) -> dict | None:
    for entry in manifest["cases"]:
        if entry["case"] == case.full_name:
            return entry
    return None


def _golden_path_for(case, entry: dict, golden_dir: Path) -> Path:
    rel = Path(entry["file"])
    if rel.is_absolute() or ".." in rel.parts:
        raise GoldenError(
            f"golden manifest entry for {case.full_name!r} has an unsafe file path: {entry['file']!r}"
        )
    if entry.get("group") != case.group:
        raise GoldenError(
            f"golden manifest entry for {case.full_name!r} names group {entry.get('group')!r}; "
            f"the case is in group {case.group!r}"
        )
    return golden_dir / rel


def load_golden(case, manifest: dict, golden_dir: Path | None = None) -> tuple[dict, Path]:
    """Return (normalised golden transcript, path) for one case."""
    root = golden_dir or GOLDEN_DIR
    entry = manifest_entry(manifest, case)
    if entry is None:
        raise GoldenError(
            f"case {case.full_name!r} is not in golden manifest {manifest_path(root)}; "
            "regenerate with console/tests/run.sh --write-golden --oracle-bin PATH (requires a supplied Rust oracle binary)"
        )
    path = _golden_path_for(case, entry, root)
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise GoldenError(
            f"golden file missing for {case.full_name}: {path}; "
            "regenerate with console/tests/run.sh --write-golden --oracle-bin PATH (requires a supplied Rust oracle binary)"
        ) from None
    except (OSError, ValueError) as error:
        raise GoldenError(f"could not read golden file {path}: {error}") from error
    if not isinstance(raw, dict):
        raise GoldenError(f"golden file {path} is not a JSON object")
    if raw.get("schema") != SCHEMA:
        raise GoldenError(
            f"golden file {path}: unsupported schema {raw.get('schema')!r} (expected {SCHEMA})"
        )
    if raw.get("case") != case.full_name:
        raise GoldenError(
            f"golden file {path} is for case {raw.get('case')!r}, expected {case.full_name!r}"
        )
    transcript = raw.get("transcript")
    if not isinstance(transcript, dict):
        raise GoldenError(f"golden file {path}: 'transcript' must be an object")
    missing = [key for key in TRANSCRIPT_KEYS if key not in transcript]
    unexpected = [key for key in transcript if key not in TRANSCRIPT_KEYS]
    if missing or unexpected:
        detail = []
        if missing:
            detail.append("missing " + ", ".join(missing))
        if unexpected:
            detail.append("unexpected " + ", ".join(unexpected))
        raise GoldenError(
            f"golden file {path}: transcript keys differ from the harness contract ({'; '.join(detail)})"
        )
    for key in ("steps", "observations", "processes", "runtime", "files"):
        if not isinstance(transcript[key], dict):
            raise GoldenError(f"golden file {path}: transcript.{key} must be an object")
    if not isinstance(transcript["tree"], list):
        raise GoldenError(f"golden file {path}: transcript.tree must be a list")
    return canonicalize_transcript_runtime(transcript), path


def write_golden(
    case,
    transcript: dict,
    recorded_from: str | None = None,
    golden_dir: Path | None = None,
) -> Path:
    """Write one normalised reference transcript to the golden store.

    The golden transcript document is schema 1 and carries no provenance; the
    manifest is the source of `recordedFrom`.  `recorded_from` is accepted so a
    recording caller can state the lineage alongside the write; the caller is
    responsible for stamping the case in the manifest (see `write_manifest`).
    """
    root = golden_dir or GOLDEN_DIR
    if set(transcript) != set(TRANSCRIPT_KEYS):
        raise GoldenError(
            f"refusing to write golden for {case.full_name}: transcript keys are {sorted(transcript)}, "
            f"expected {sorted(TRANSCRIPT_KEYS)}"
        )
    canonical = canonicalize_transcript_runtime(transcript)
    document = {
        "schema": SCHEMA,
        "case": case.full_name,
        "group": case.group,
        "runtime_protocol": "advisory",
        "transcript": {key: canonical[key] for key in TRANSCRIPT_KEYS},
    }
    path = root / golden_relpath(case)
    _write_json(path, document)
    return path
