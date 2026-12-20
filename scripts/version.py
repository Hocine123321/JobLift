#!/usr/bin/env python3
"""Check or synchronize RenderNode/JobLift's shared semantic version."""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VERSION_RE = re.compile(r"(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\Z")
TARGETS: tuple[tuple[str, re.Pattern[str], int], ...] = (
    (
        "server/pyproject.toml",
        re.compile(r'(?m)^(version\s*=\s*")([^"]+)("\s*)$'),
        1,
    ),
    (
        "server/rendernode/__init__.py",
        re.compile(r'(?m)^(__version__\s*=\s*")([^"]+)("\s*)$'),
        1,
    ),
    (
        "server/rendernode/config.py",
        re.compile(r'(?m)^(APP_VERSION\s*=\s*")([^"]+)("\s*)$'),
        1,
    ),
    (
        "ios/RenderNode.xcodeproj/project.pbxproj",
        re.compile(r"(?m)^([ \t]*MARKETING_VERSION = )([^;]+)(;[ \t]*)$"),
        4,
    ),
)


def read_text(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", nargs="?", help="new stable version, e.g. 0.2.0")
    parser.add_argument("--check", action="store_true", help="verify all version metadata matches VERSION")
    args = parser.parse_args()

    if args.check and args.version:
        parser.error("do not pass a version together with --check")
    if not args.check and not args.version:
        parser.error("pass a new version, or use --check")

    version = read_text("VERSION").strip() if args.check else args.version
    if not VERSION_RE.fullmatch(version or ""):
        parser.error("version must be stable SemVer in MAJOR.MINOR.PATCH form")

    failures: list[str] = []
    if args.check and read_text("VERSION").strip() != version:
        failures.append("VERSION does not contain one clean version line")

    for relative_path, pattern, expected_count in TARGETS:
        path = ROOT / relative_path
        original = path.read_text(encoding="utf-8")
        matches = list(pattern.finditer(original))
        if len(matches) != expected_count:
            failures.append(
                f"{relative_path}: expected {expected_count} version field(s), found {len(matches)}"
            )
            continue
        values = [match.group(2).strip() for match in matches]
        if args.check:
            if any(value != version for value in values):
                failures.append(f"{relative_path}: found {values}, expected {version}")
            continue
        updated = pattern.sub(
            lambda match: f"{match.group(1)}{version}{match.group(3)}", original
        )
        path.write_text(updated, encoding="utf-8", newline="\n")

    if failures:
        for failure in failures:
            print(f"ERROR: {failure}", file=sys.stderr)
        return 1

    if not args.check:
        (ROOT / "VERSION").write_text(f"{version}\n", encoding="utf-8", newline="\n")
        print(f"Synchronized repository version to {version}.")
    else:
        print(f"Version metadata is consistent: {version}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
