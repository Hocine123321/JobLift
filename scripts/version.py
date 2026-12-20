#!/usr/bin/env python3
"""Bump or check RenderNode/JobLift's shared semantic version."""

from __future__ import annotations

import argparse
import re
import sys
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VERSION_RE = re.compile(r"(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\Z")
CHANGELOG_RELEASE_RE = re.compile(
    r"(?m)^## \[(\d+\.\d+\.\d+)\] - \d{4}-\d{2}-\d{2}[ \t]*$"
)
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
    (
        "ios/Sources/Encoding/Capabilities.swift",
        re.compile(
            r'(?m)^([ \t]*\(Bundle\.main\.object\(forInfoDictionaryKey: '
            r'"CFBundleShortVersionString"\) as\? String\) \?\? ")([^"]+)(")$'
        ),
        1,
    ),
)


def read_text(relative_path: str) -> str:
    return (ROOT / relative_path).read_text(encoding="utf-8")


def increment(version: str, component: str) -> str:
    major, minor, patch = (int(part) for part in version.split("."))
    if component == "major":
        return f"{major + 1}.0.0"
    if component == "minor":
        return f"{major}.{minor + 1}.0"
    return f"{major}.{minor}.{patch + 1}"


def promote_unreleased(changelog: str, version: str) -> str:
    headings = list(re.finditer(r"(?m)^## ", changelog))
    unreleased = next(
        (index for index, heading in enumerate(headings)
         if changelog[heading.start():].splitlines()[0].strip() == "## [Unreleased]"),
        None,
    )
    if unreleased is None:
        raise ValueError("CHANGELOG.md has no '## [Unreleased]' section")
    heading = headings[unreleased]
    line_end = changelog.find("\n", heading.start())
    if line_end < 0:
        raise ValueError("The Unreleased changelog heading has no content")
    end = headings[unreleased + 1].start() if unreleased + 1 < len(headings) else len(changelog)
    notes = changelog[line_end + 1:end].strip()
    if not notes or notes == "_No unreleased changes._":
        raise ValueError("Add release notes under '## [Unreleased]' before bumping the version")
    if any(match.group(1) == version for match in CHANGELOG_RELEASE_RE.finditer(changelog)):
        raise ValueError(f"CHANGELOG.md already has a dated section for {version}")

    replacement = (
        "## [Unreleased]\n\n_No unreleased changes._\n\n"
        f"## [{version}] - {date.today().isoformat()}\n\n{notes}\n\n"
    )
    return changelog[:heading.start()] + replacement + changelog[end:]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", nargs="?", help="set an exact stable SemVer version")
    parser.add_argument("--bump", choices=("major", "minor", "patch"),
                        help="increment a SemVer component and promote Unreleased notes")
    parser.add_argument("--check", action="store_true",
                        help="verify VERSION, changelog, Python package/server, and Xcode metadata")
    args = parser.parse_args()

    if sum((args.version is not None, args.bump is not None, args.check)) != 1:
        parser.error("choose exactly one of VERSION, --bump {major,minor,patch}, or --check")

    version_file = read_text("VERSION")
    current = version_file.strip()
    if not VERSION_RE.fullmatch(current) or version_file != current + "\n":
        parser.error("VERSION must contain exactly one clean MAJOR.MINOR.PATCH line")

    target_version = current if args.check else (
        increment(current, args.bump) if args.bump else args.version
    )
    if not VERSION_RE.fullmatch(target_version or ""):
        parser.error("version must be stable SemVer in MAJOR.MINOR.PATCH form")
    if not args.check and target_version == current:
        parser.error(f"{target_version} is already the current version")

    changelog = read_text("CHANGELOG.md")
    releases = list(CHANGELOG_RELEASE_RE.finditer(changelog))
    if args.check:
        if not releases or releases[0].group(1) != current:
            print(
                "ERROR: the newest dated CHANGELOG.md release must match VERSION "
                f"({current})",
                file=sys.stderr,
            )
            return 1
    else:
        try:
            updated_changelog = promote_unreleased(changelog, target_version)
        except ValueError as exc:
            parser.error(str(exc))

    failures: list[str] = []
    updates: list[tuple[Path, str]] = []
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
            if any(value != current for value in values):
                failures.append(f"{relative_path}: found {values}, expected {current}")
        else:
            updated = pattern.sub(
                lambda match: f"{match.group(1)}{target_version}{match.group(3)}", original
            )
            updates.append((path, updated))

    if failures:
        for failure in failures:
            print(f"ERROR: {failure}", file=sys.stderr)
        return 1

    if args.check:
        print(f"Version metadata and changelog are consistent: {current}.")
        return 0

    for path, contents in updates:
        path.write_text(contents, encoding="utf-8", newline="\n")
    (ROOT / "VERSION").write_text(f"{target_version}\n", encoding="utf-8", newline="\n")
    (ROOT / "CHANGELOG.md").write_text(updated_changelog, encoding="utf-8", newline="\n")
    print(f"Bumped version {current} -> {target_version}; promoted Unreleased notes and synchronized metadata.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
