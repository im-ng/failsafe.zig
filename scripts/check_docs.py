#!/usr/bin/env python3
"""Check internal links and code fences in docs/*.md.

Run from the repository root: python3 scripts/check_docs.py
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
DOCS = ROOT / "docs"
LINK = re.compile(r"\]\((/[^)]*)\)")


def target_exists(target: str) -> bool:
    clean = target.split("#", 1)[0]
    if clean == "/":
        return (DOCS / "index.md").exists()
    path = DOCS / clean.lstrip("/")
    return path.with_suffix(".md").exists() or (path / "index.md").exists()


def main() -> int:
    errors = []
    for page in sorted(DOCS.rglob("*.md")):
        text = page.read_text()
        if text.count("```") % 2 != 0:
            errors.append(f"{page.relative_to(ROOT)}: unbalanced code fence")
        for match in LINK.finditer(text):
            target = match.group(1)
            if target.startswith("//"):
                continue
            if not target_exists(target):
                errors.append(f"{page.relative_to(ROOT)}: missing link {target}")

    for error in errors:
        print(error)
    if errors:
        print(f"{len(errors)} documentation error(s)")
        return 1
    print("documentation links and fences OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
