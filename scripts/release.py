#!/usr/bin/env python3
"""Prepare the next release version: one 0.1 step above the last release.

Every push to main publishes one release. The next version is one minor step
above the newest published release (0.1.0 -> 0.2.0 -> 0.3.0), never below the
version already recorded in VERSION, and carries no build suffix. Unreleased
changelog notes are promoted into the release section; when none were written,
notes are generated from the commits since the previous release.
"""

from __future__ import annotations

import argparse
import re
import subprocess
from datetime import date
from pathlib import Path

import version as store

ROOT = store.ROOT
TAG_RE = re.compile(r"v?(\d+)\.(\d+)\.(\d+)")
SECTION_RE = re.compile(r"(?m)^## .+$")
SKIP_CI = r"\[skip ci\]"


def parse(text: str) -> tuple[int, int, int] | None:
    match = TAG_RE.fullmatch(text.strip())
    return tuple(int(part) for part in match.groups()) if match else None


def as_text(parts: tuple[int, int, int]) -> str:
    return ".".join(str(part) for part in parts)


def next_version(
    current: tuple[int, int, int],
    released: tuple[int, int, int] | None,
) -> tuple[int, int, int]:
    if released is None:
        return current
    return max(current, (released[0], released[1] + 1, 0))


def parse_changelog(text: str) -> tuple[str, list[tuple[str, str]]]:
    matches = list(SECTION_RE.finditer(text))
    if not matches:
        return text, []
    preamble = text[:matches[0].start()]
    sections: list[tuple[str, str]] = []
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(text)
        sections.append((match.group(0).strip(), text[match.end():end].strip("\n")))
    return preamble, sections


def render_changelog(preamble: str, sections: list[tuple[str, str]]) -> str:
    parts = [preamble.rstrip("\n") + "\n\n"] if preamble.strip() else []
    for heading, body in sections:
        parts.append(heading + ("\n\n" + body.strip() + "\n\n" if body.strip() else "\n\n"))
    return "".join(parts).rstrip("\n") + "\n"


def parse_notes(body: str) -> list[tuple[str, list[str]]]:
    sections: list[tuple[str, list[str]]] = []
    for line in body.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith("### "):
            sections.append((stripped, []))
        elif sections:
            sections[-1][1].append(stripped)
        else:
            sections.append(("### Changed", [stripped]))
    return sections


def merge_notes(existing: str, extra: str) -> str:
    merged: list[tuple[str, list[str]]] = []
    index: dict[str, int] = {}
    for heading, items in parse_notes(existing) + parse_notes(extra):
        if heading not in index:
            index[heading] = len(merged)
            merged.append((heading, []))
        for item in items:
            if item not in merged[index[heading]][1]:
                merged[index[heading]][1].append(item)
    return "\n\n".join(
        heading + "\n\n" + "\n".join(items)
        for heading, items in merged
        if items
    )


def generated_notes(previous_tag: str) -> str:
    revision = f"{previous_tag}..HEAD" if previous_tag else "HEAD"
    result = subprocess.run(
        [
            "git", "log", "--no-merges", "--invert-grep", "--grep", SKIP_CI,
            "-n", "50", "--pretty=format:- %s", revision,
        ],
        cwd=ROOT, capture_output=True, text=True, check=True,
    )
    bullets = result.stdout.strip()
    return f"### Changed\n\n{bullets}" if bullets else ""


def write_text(path: Path, contents: str) -> None:
    with path.open("w", encoding="utf-8", newline="\n") as handle:
        handle.write(contents)


def metadata_updates(version: str) -> list[tuple[Path, str]]:
    updates: list[tuple[Path, str]] = []
    for relative_path, pattern, expected_count in store.TARGETS:
        path = ROOT / relative_path
        original = path.read_text(encoding="utf-8")
        matches = list(pattern.finditer(original))
        if len(matches) != expected_count:
            raise ValueError(
                f"{relative_path}: expected {expected_count} version field(s), found {len(matches)}"
            )
        updated = pattern.sub(
            lambda match: f"{match.group(1)}{version}{match.group(3)}", original
        )
        if updated != original:
            updates.append((path, updated))
    return updates


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--latest", default="", help="newest published release tag, e.g. v0.2.0")
    args = parser.parse_args()

    current = parse(store.read_text("VERSION").strip())
    if current is None:
        parser.error("VERSION must contain MAJOR.MINOR.PATCH")

    latest_tag = args.latest.strip()
    latest = parse(latest_tag) if latest_tag else None
    if latest_tag and latest is None:
        parser.error(f"latest release tag {latest_tag!r} is not vMAJOR.MINOR.PATCH")

    target = next_version(current, latest)
    version = as_text(target)
    if latest is not None and target == latest:
        parser.error(f"{version} is already released")

    original_changelog = store.read_text("CHANGELOG.md")
    preamble, sections = parse_changelog(original_changelog)
    headings = [heading for heading, _ in sections]
    if not headings or headings[0] != "## [Unreleased]":
        parser.error("CHANGELOG.md must start with '## [Unreleased]'")

    unreleased = sections[0][1].strip()
    if unreleased == "_No unreleased changes._":
        unreleased = ""

    dated = re.compile(rf"^## \[{re.escape(version)}\] - \d{{4}}-\d{{2}}-\d{{2}}$")
    existing = next((index for index, heading in enumerate(headings) if dated.fullmatch(heading)), None)

    if target == current and existing is not None:
        # The version is already prepared; fold any new notes into its section.
        if unreleased:
            heading, body = sections[existing]
            sections[existing] = (heading, merge_notes(body, unreleased))
            sections[0] = ("## [Unreleased]", "_No unreleased changes._")
    else:
        notes = unreleased or generated_notes(latest_tag)
        if not notes:
            parser.error(f"no changelog or commit notes found to release {version}")
        if existing is not None:
            heading, body = sections[existing]
            sections[existing] = (heading, merge_notes(body, notes))
        else:
            sections.insert(1, (f"## [{version}] - {date.today().isoformat()}", notes))
        sections[0] = ("## [Unreleased]", "_No unreleased changes._")

    updated_changelog = render_changelog(preamble, sections)
    changelog_changed = updated_changelog != original_changelog
    try:
        metadata = metadata_updates(version) if target != current else []
    except ValueError as exc:
        parser.error(str(exc))

    if changelog_changed:
        write_text(ROOT / "CHANGELOG.md", updated_changelog)
    if target != current:
        write_text(ROOT / "VERSION", f"{version}\n")
        for path, contents in metadata:
            write_text(path, contents)

    print(version)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
