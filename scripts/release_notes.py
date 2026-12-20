#!/usr/bin/env python3
"""Extract one dated version section from CHANGELOG.md for a stable release."""

from __future__ import annotations

import argparse
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", help="stable version such as 0.1.0")
    parser.add_argument("output", type=Path, help="destination Markdown file")
    args = parser.parse_args()

    changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
    headings = list(re.finditer(r"(?m)^## ", changelog))
    for index, heading in enumerate(headings):
        line_end = changelog.find("\n", heading.start())
        title = changelog[heading.start():line_end if line_end >= 0 else len(changelog)]
        if not title.startswith(f"## [{args.version}]"):
            continue
        end = headings[index + 1].start() if index + 1 < len(headings) else len(changelog)
        section = changelog[line_end + 1:end].strip()
        if not section or section == "_No unreleased changes._":
            break
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(section + "\n", encoding="utf-8")
        print(f"Extracted changelog notes for {args.version} to {args.output}.")
        return 0

    parser.error(f"no non-empty changelog section found for version {args.version}")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
