# SPDX-License-Identifier: MIT
"""Check the syntax and test indexes and refresh their line numbers."""

import argparse
from pathlib import Path
import re
import sys

SPEC = Path(__file__).resolve().parent
INDEX = SPEC / "conformance.zh-CN.md"
AUDIT = SPEC / "typescript-tests.zh-CN.md"
SYNTAX = SPEC / "djot" / "doc" / "syntax.md"
SOURCES = ("../djot.el", "../djot-html.el")
TESTS = "../test/djot-tests.el"
DEFINITION = re.compile(r"^\((?:defun|defsubst|defmacro|defconst|ert-deftest) (\S+)")
LINK = re.compile(r"\[`([^`]+)`\]\(([^)#]+)#L\d+\)")


def sections():
    # The heading examples in syntax.md contain real # and ## lines.
    text = SYNTAX.read_text(encoding="utf-8")
    text = re.sub(r"^(`{3,}|~{3,})[^\n]*\n.*?^\1[ \t]*$", "", text,
                  flags=re.M | re.S)
    return re.findall(r"^#{2,} +(.+)$", text, re.M)


def definitions(filename):
    lines = (SPEC / filename).read_text(encoding="utf-8").splitlines()
    return {m[1]: n for n, line in enumerate(lines, 1)
            if (m := DEFINITION.match(line))}


def check_audit():
    """Every vendored TypeScript suite needs a unique review row."""
    rows = re.findall(r"^\| \[([^]]+)\]\(djot\.js/src/([^)]+)\) \|",
                      AUDIT.read_text(encoding="utf-8"), re.M)
    expected = sorted(p.name for p in (SPEC / "djot.js/src").glob("*.spec.ts"))
    if not expected or sorted(rows) != [(s, s) for s in expected]:
        raise ValueError("Review the file list in typescript-tests.zh-CN.md")
    print(f"Checked {len(rows)} TypeScript test inventory entries")


def guide_ranges(headings):
    """Index the published example panels by their nearest HTML heading."""
    examples = {}
    number = 0
    title = None
    page = SYNTAX.with_suffix(".html").read_text(encoding="utf-8")
    for line, text in enumerate(page.splitlines(), 1):
        if match := re.fullmatch(r"<h[234]>([^<]+)</h[234]>", text.strip()):
            title = match[1]
        if '<div class="example">' in text:
            if title not in headings:
                raise ValueError(f"Unknown example section at HTML line {line}")
            number += 1
            examples.setdefault(title, []).append((number, line))
    if not number or number != page.count('<div class="example">'):
        raise ValueError("Could not map all syntax guide examples")
    return examples


def guide_link(items):
    if not items:
        return "—"
    first, line = items[0]
    last = items[-1][0]
    label = str(first) if first == last else f"{first}–{last}"
    return f"[{label}](djot/doc/syntax.html#L{line})"


def check(refresh):
    check_audit()
    original = INDEX.read_text(encoding="utf-8")
    files = {path: definitions(path) for path in (*SOURCES, TESTS)}
    headings = sections()
    rows = [s for s in original.splitlines() if s.startswith("| [")]
    if not headings or len(rows) != len(headings):
        raise ValueError(f"Found {len(rows)} rows for {len(headings)} sections")
    guide = guide_ranges(headings)
    updated = original
    for title, row in zip(headings, rows):
        slug = re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-")
        if not row.startswith(f"| [{title}](djot/doc/syntax.md#{slug}) |"):
            raise ValueError(f"Check heading and order for {title}")
        paths = [path for _, path in LINK.findall(row)]
        if len(paths) != 2 or paths[0] not in SOURCES or paths[1] != TESTS:
            raise ValueError(f"Missing implementation or ERT link for {title}")
        fields = row.split(" | ")
        if len(fields) != 6:
            raise ValueError(f"Check table columns for {title}")
        fields[4] = guide_link(guide.get(title))
        updated = updated.replace(row, " | ".join(fields), 1)
        for target in re.findall(r"\]\((djot\.js/test/[^)]+)\)", row):
            if not (SPEC / target).is_file():
                raise ValueError(f"Missing upstream fixture: {target}")

    def relink(match):
        symbol, path = match.groups()
        if symbol not in files.get(path, {}):
            raise ValueError(f"Missing {symbol} in {path}")
        return f"[`{symbol}`]({path}#L{files[path][symbol]})"

    updated = LINK.sub(relink, updated)
    if updated != original:
        if not refresh:
            raise ValueError("Stale example ranges or line numbers. Run python3 spec/links.py --refresh")
        INDEX.write_bytes(updated.encode("utf-8"))
    print(f"Checked {len(rows)} syntax sections and their implementation/test links")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true",
                        help="rewrite line numbers for existing symbols only")
    try:
        check(parser.parse_args().refresh)
    except (ValueError, OSError) as exc:
        sys.exit(f"Crosswalk check failed: {exc}")
