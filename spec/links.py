# SPDX-License-Identifier: MIT
"""Check the syntax crosswalk and refresh its source line numbers."""

import argparse
from pathlib import Path
import re
import sys

SPEC = Path(__file__).resolve().parent
INDEX = SPEC / "conformance.zh-CN.md"
SYNTAX = SPEC / "djot" / "syntax.md"
SOURCE = "../djot.el"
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


def check(refresh):
    original = INDEX.read_text(encoding="utf-8")
    files = {path: definitions(path) for path in (SOURCE, TESTS)}
    headings = sections()
    rows = [s for s in original.splitlines() if s.startswith("| [")]
    if not headings or len(rows) != len(headings):
        raise ValueError(f"Found {len(rows)} rows for {len(headings)} sections")
    for title, row in zip(headings, rows):
        slug = re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-")
        if not row.startswith(f"| [{title}](djot/syntax.md#{slug}) |"):
            raise ValueError(f"Check heading and order for {title}")
        if [path for _, path in LINK.findall(row)] != [SOURCE, TESTS]:
            raise ValueError(f"Missing implementation or ERT link for {title}")
        for target in re.findall(r"\]\((djot\.js/test/[^)]+)\)", row):
            if not (SPEC / target).is_file():
                raise ValueError(f"Missing upstream fixture: {target}")

    def relink(match):
        symbol, path = match.groups()
        if symbol not in files.get(path, {}):
            raise ValueError(f"Missing {symbol} in {path}")
        return f"[`{symbol}`]({path}#L{files[path][symbol]})"

    updated = LINK.sub(relink, original)
    if updated != original:
        if not refresh:
            raise ValueError("Stale line numbers. Run python3 spec/links.py --refresh")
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
