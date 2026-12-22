#!/usr/bin/env python3
"""Check relative Markdown links and heading anchors across the repository.

`scripts/check-docs.sh` resolves link paths for README and docs; this companion covers every
Markdown file (README, AGENTS, docs, component READMEs, skills, releases, ...) and checks:
  * a relative link's target exists (root-absolute paths and http/mailto links are skipped);
  * a `#fragment` on a Markdown target (or `#fragment` alone, same file) is a real heading.
The heading slug follows GitHub's anchors: lowercase, drop punctuation (backtick code, links
and emphasis are reduced to their text), keep letters/digits/underscores/hyphens, turn each
space into a hyphen; duplicate headings get -1, -2, ... suffixes.

Offline and read-only; exits 1 with `FAIL file:line: ...` lines when a link or anchor is
missing. Run standalone or through `just docs-check`.
"""
from __future__ import annotations

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP_DIRS = {".git", ".mooncakes", "_build", "build", "target", "node_modules"}
HEADING = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
LINK = re.compile(r"\]\(([^)]+)\)")
FENCE = re.compile(r"^\s*(```|~~~)")


def walk_markdown():
    for base, dirs, files in os.walk(ROOT):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for name in sorted(files):
            if name.endswith(".md"):
                yield os.path.join(base, name)


def slug(text: str) -> str:
    text = text.strip().lower()
    text = re.sub(r"[^\w\- ]", "", text, flags=re.UNICODE)
    return text.replace(" ", "-")


def anchors(path: str):
    """Return the set of heading anchors in one Markdown file (fenced code skipped)."""
    out = set()
    seen = {}
    in_fence = False
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            if FENCE.match(line):
                in_fence = not in_fence
                continue
            if in_fence:
                continue
            match = HEADING.match(line)
            if not match:
                continue
            text = match.group(2).strip()
            text = re.sub(r"`([^`]*)`", r"\1", text)
            text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
            text = re.sub(r"[*_~]", "", text)
            text = re.sub(r"<[^>]+>", "", text)
            base = slug(text)
            count = seen.get(base, 0)
            seen[base] = count + 1
            out.add(base if count == 0 else f"{base}-{count}")
    return out


def main() -> int:
    cache = {}
    files = 0
    links = 0
    anchors_checked = 0
    failures = []
    for path in walk_markdown():
        files += 1
        rel = os.path.relpath(path, ROOT)
        in_fence = False
        with open(path, encoding="utf-8") as handle:
            for lineno, line in enumerate(handle, 1):
                if FENCE.match(line):
                    in_fence = not in_fence
                    continue
                if in_fence:
                    continue
                for match in LINK.finditer(line):
                    link = match.group(1).strip()
                    if link.startswith(("http://", "https://", "mailto:")):
                        continue
                    target, has_fragment, fragment = link.partition("#")
                    if target.startswith("/"):
                        continue
                    if target:
                        resolved = os.path.normpath(
                            os.path.join(os.path.dirname(path), target)
                        )
                        links += 1
                        if not os.path.exists(resolved):
                            failures.append(
                                f"{rel}:{lineno}: link does not resolve: {link}"
                            )
                            continue
                    else:
                        if not has_fragment:
                            continue
                        resolved = path
                    if not has_fragment or not fragment:
                        continue
                    if not resolved.endswith(".md") or not os.path.isfile(resolved):
                        continue
                    anchors_checked += 1
                    if resolved not in cache:
                        cache[resolved] = anchors(resolved)
                    if fragment not in cache[resolved]:
                        failures.append(
                            f"{rel}:{lineno}: heading anchor does not resolve: {link}"
                        )
    for failure in failures:
        print(f"FAIL {failure}")
    if failures:
        print(f"link/anchor check failed: {len(failures)} failure(s)", file=sys.stderr)
        return 1
    print(
        f"Markdown links and heading anchors resolve "
        f"({links} links, {anchors_checked} anchored links in {files} files)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
