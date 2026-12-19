# SPDX-License-Identifier: MIT
"""Check the syntax and test indexes and refresh their line numbers."""

import argparse
from pathlib import Path
import re
import sys

SPEC = Path(__file__).resolve().parent
INDEX = SPEC / "conformance.zh-CN.md"
AUDIT = SPEC / "typescript-tests.zh-CN.md"
CLARIFICATIONS = SPEC / "clarifications.zh-CN.md"
CLARIFICATIONS_DIR = SPEC / "clarifications"
SYNTAX = SPEC / "djot" / "doc" / "syntax.md"
SOURCES = ("../djot.el", "../djot-html.el")
TESTS = "../test/djot-tests.el"
DEFINITION = re.compile(r"^\((?:defun|defsubst|defmacro|defconst|ert-deftest) (\S+)")
LINK = re.compile(r"\[`([^`]+)`\]\(([^)#]+)#L\d+\)")
CLARIFICATION_FLAGS = {"no-eol", "cr"}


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


def check_clarifications():
    """Verify two-way indexing between clarifications.zh-CN.md and *.test."""
    text = CLARIFICATIONS.read_text(encoding="utf-8")
    summary = re.findall(
        r"^\| \[([A-Z]+-\d{2})\]\(#([^)]+)\) \| (?:\\.|[^|])+ \| (?:\\.|[^|])+ \| "
        r"\[([^\]]+\.test)\]\(clarifications/([^)]+\.test)\) \|$",
        text, re.M)
    if not summary:
        raise ValueError("No rule rows found in clarifications.zh-CN.md")
    summary_ids = [rule_id for rule_id, _, _, _ in summary]
    if len(summary_ids) != len(set(summary_ids)):
        raise ValueError("Duplicate rule ID in clarifications.zh-CN.md table")
    summary_map = {}
    anchor_map = {}
    for rule_id, anchor, label, filename in summary:
        if label != filename:
            raise ValueError(f"Mismatched test link label for {rule_id}")
        summary_map[rule_id] = filename
        anchor_map[rule_id] = anchor

    headings = list(re.finditer(r"^### (([A-Z]+-\d{2}) .+)$", text, re.M))
    body_ids = [m[2] for m in headings]
    if body_ids != summary_ids:
        raise ValueError("Rule table and section headings differ in clarifications.zh-CN.md")

    for i, match in enumerate(headings):
        full_heading = match[1]
        rule_id = match[2]
        expected_anchor = re.sub(r"[^\w -]", "", full_heading.lower()).replace(" ", "-")
        if anchor_map[rule_id] != expected_anchor:
            raise ValueError(
                f"Anchor mismatch for {rule_id}: {anchor_map[rule_id]!r} != {expected_anchor!r}")
        end = headings[i + 1].start() if i + 1 < len(headings) else len(text)
        section = text[match.end():end]
        lock = re.search(
            r"^- \*\*锁定测试\*\*：\[([^\]]+\.test)\]\(clarifications/([^)]+\.test)\)"
            r"（`([A-Z]+-\d{2})`）。$",
            section, re.M)
        if not lock or lock[1] != lock[2] or lock[3] != rule_id:
            raise ValueError(f"Check test backlink in section {rule_id}")
        if lock[2] != summary_map[rule_id]:
            raise ValueError(f"Section {rule_id} test file differs from summary table")

    expected_by_file = {}
    for rule_id, filename in summary_map.items():
        expected_by_file.setdefault(filename, []).append(rule_id)

    actual_files = sorted(p.name for p in CLARIFICATIONS_DIR.glob("*.test"))
    if actual_files != sorted(expected_by_file):
        raise ValueError("Clarification .test file set differs from clarifications.zh-CN.md")

    total_examples = 0
    for filename in actual_files:
        path = CLARIFICATIONS_DIR / filename
        lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
        seen_rules = []
        counts = {}
        current_rule = None
        idx = 0
        while idx < len(lines):
            line = lines[idx]
            if m := re.fullmatch(r"## ([A-Z]+-\d{2})\n?", line):
                current_rule = m[1]
                if current_rule in counts:
                    raise ValueError(f"Duplicate rule {current_rule} in {filename}")
                seen_rules.append(current_rule)
                counts[current_rule] = 0
                idx += 1
                continue
            if m := re.fullmatch(r"(`{3,})([^`\n]*)\n", line):
                if current_rule is None:
                    raise ValueError(f"Orphan example before rule heading in {filename}:{idx + 1}")
                fence, raw_flags = m[1], m[2]
                flags = set(raw_flags.split())
                if not flags <= CLARIFICATION_FLAGS:
                    raise ValueError(f"Unknown flags {raw_flags!r} in {filename}:{idx + 1}")
                start = idx + 1
                idx = start
                while idx < len(lines) and lines[idx].rstrip("\n") != fence:
                    idx += 1
                if idx >= len(lines):
                    raise ValueError(f"Unclosed fence in {filename}:{start}")
                body = "".join(lines[start:idx])
                if not re.search(r"^\.\n", body, re.M):
                    raise ValueError(f"Missing separator in {filename}:{start}")
                counts[current_rule] += 1
                total_examples += 1
                idx += 1
                continue
            idx += 1
        if seen_rules != expected_by_file[filename]:
            raise ValueError(
                f"Rules in {filename} ({seen_rules}) differ from doc ({expected_by_file[filename]})")
        empty = [r for r, n in counts.items() if n == 0]
        if empty:
            raise ValueError(f"Rules without examples in {filename}: {empty}")
    print(f"Checked {len(summary_ids)} clarification rules across "
          f"{len(actual_files)} files ({total_examples} examples)")


def check(refresh):
    check_audit()
    check_clarifications()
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
