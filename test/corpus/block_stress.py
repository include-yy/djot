# SPDX-License-Identifier: MIT
"""Check mixed block boundaries and optionally the pinned jotdown HTML examples."""

import argparse
from collections import Counter
import io
import json
from pathlib import Path
import random
import re
import subprocess
import sys
import zipfile

import check
import compat
import inline_stress
import report


def blocks():
    """Keep repeated markers and empty lines as sampling weights."""
    parts = [
        'A', 'abcd', '[x][]', '[x]: /x', '[^n]: one', 'a[^n]', '# H', '- a', '  - b',
        '> x', '>', '|a|', '|:-|', '^ cap', '***', '---', '::: box', ':::', '~~~',
        '```', '  ~~~', '  text', '  [x]: /u', '{.foo}', '{#H}', '\ttext',
        '', '', '', '', ' ', '  ', '---',
    ]
    rng = random.Random(111)
    return ["\n".join(rng.choices(parts, k=rng.randrange(2, 10))) for _ in range(3500)]


def jotdown_cases(repo):
    """Read the same commit used to build the Rust renderer."""
    archive = subprocess.check_output(
        ["git", "-C", repo, "archive", "--format=zip", compat.JOTDOWN, "tests/html-ut/ut"])
    fence = re.compile(r"^(`{3,})\n(.*?)^\.\n(.*?)^\1$", re.M | re.S)
    with zipfile.ZipFile(io.BytesIO(archive)) as files:
        for path in sorted(files.namelist()):
            if path.endswith(".test"):
                text = files.read(path).decode().replace("\r\n", "\n")
                for number, match in enumerate(fence.finditer(text), 1):
                    yield f"{Path(path).name}#{number}", match[2], match[3]


def verify_jotdown(repo, js, emacs, source):
    cases = list(jotdown_cases(repo))
    if len(cases) != 52:
        raise ValueError(f"Expected 52 jotdown cases, got {len(cases)}")
    inputs = [text for _, text, _ in cases]
    data = check.compact(inputs)
    rust = compat.render(repo, inputs)
    actual = check.render(data, emacs, source)
    reference = json.loads(subprocess.check_output(
        ["node", check.HERE / "reference.cjs", js], input=data))
    if len(actual) != len(cases) or len(reference) != len(cases):
        raise ValueError("Incomplete comparison")
    differences, js_differences = set(), set()
    for i, (name, _, expected) in enumerate(cases):
        if rust[i] != expected:
            raise ValueError(f"jotdown failed its own fixture {name}")
        if reference[i] != expected:
            js_differences.add(name)
        if actual[i] != expected:
            differences.add(name)
    if differences != {"images.test#3", "tables.test#2"}:
        raise ValueError(f"Review jotdown differences: {sorted(differences)}")
    if js_differences != differences | {"attributes.test#1", "attributes.test#6", "lists.test#5"}:
        raise ValueError(f"Review djot.js differences: {sorted(js_differences)}")
    print("jotdown: 52/52")
    print("djot.el: 50/52, differences:", ", ".join(sorted(differences)))
    print("djot.js: 47/52, differences:", ", ".join(sorted(js_differences)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--previous", default="bebc000", help="Git revision before the change")
    parser.add_argument("--emacs")
    parser.add_argument("--djot-js", required=True, help="pinned CommonJS build")
    parser.add_argument("--jotdown", type=Path, help="local Git checkout for optional comparison")
    parser.add_argument("--output", required=True, type=Path, help="new JSONL report")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose a new output file")
    inputs = blocks()
    expected = inline_stress.verified_reference(
        inputs, args.djot_js,
        "05f34f81b4d23ffac00e0822c39c5c036738c8aa0367899756fe2d0ed0533b5a",
        "519924b70c7b81561963b6b5a0622d9fb1ec98f43864377be86fdb7157046271",
    )
    emacs = check.find_emacs(args.emacs)
    current = (check.ROOT / "djot.el").read_bytes()
    if args.jotdown:
        verify_jotdown(args.jotdown, args.djot_js, emacs, current)
    revision, source = check.git_source(args.previous)
    data = check.compact(inputs)
    rows = report.compare(inputs, expected, check.render(data, emacs, source),
                          check.render(data, emacs, current))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("xb") as out:
        for row in rows:
            out.write(check.compact(row) + b"\n")
    counts = Counter(row["status"] for row in rows)
    print("Before:", revision)
    for status in ("matched", "corrected", "regressions", "remaining"):
        print(status, counts[status])
    return int(bool(counts["regressions"]))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError, zipfile.BadZipFile) as exc:
        sys.exit(f"Block comparison failed: {exc}")
