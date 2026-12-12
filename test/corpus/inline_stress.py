# SPDX-License-Identifier: MIT
"""Compare extra inline cases outside the frozen 14,500-document corpus."""

import argparse
import json
from pathlib import Path
import random
import subprocess
import sys

import check


def mixed():
    """Combine partial tokens. Duplicates are intentional sampling weights."""
    tokens = [
        '*', '_', '~', '^', '!', '[', ']', '](x)', '[x][]', '[x](u)', '[^n]', '[^',
        '{*', '*}', '{_', '_}', '{+', '+}', "{'", "'}", '{}', '{.s}', '{k="a*b"}',
        "'", '"', 'a', ' ', ' ', '*x*', '_', r'\*', '`', '``', 'a', '`a`', '[x]{.q}',
        '![', '**', '___', '{', '}', '<http://x>', '<x:a[b]>', '\\', '--', '{%', '%}',
        ':x_y:', '\n',
    ]
    rng = random.Random(1717)
    return ["p " + "".join(rng.choices(tokens, k=rng.randrange(1, 33))) for _ in range(12000)]


def runs():
    """Exercise consecutive markers with competing opening and closing positions."""
    return [
        "p " + marker * left + body + marker * right + tail
        for marker in "^_*~"
        for left in range(1, 11)
        for right in range(1, 11)
        for body in ("a", " a", "}a", "a ", "a{.x}", "[")
        for tail in ("", "}", "a", " b" + marker)
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--djot-js", required=True, help="pinned CommonJS build")
    parser.add_argument("--emacs")
    parser.add_argument("--previous", default=check.BASELINE, metavar="REV",
                        help="compare with djot.el from this revision (default 1fab2fd)")
    parser.add_argument("--output", required=True, type=Path, help="new regression JSONL file")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose a new JSONL file")
    inputs = mixed()
    split = len(inputs)
    inputs.extend(runs())
    data = check.compact(inputs)
    check.verify(data, "895dbdfc58a175a6c4987e258135a37f3d2bf48a79ff01d2bef9dde48b4c8b8e",
                 "Extra inline inputs")
    raw = subprocess.check_output(["node", check.HERE / "reference.cjs", args.djot_js],
                                  input=data)
    check.verify(raw, "5d54502b302fa354ed5ab24237569db821bbd118abe27ecb20904f3813843ed3",
                 "Extra reference HTML")
    reference = json.loads(raw)
    emacs = check.find_emacs(args.emacs)
    previous, source = check.git_source(args.previous)
    print(f"Before: {previous}")
    before = check.render(data, emacs, source)
    actual = check.render(data, emacs, (check.ROOT / "djot.el").read_bytes())
    if len(inputs) != len(before) or len(inputs) != len(actual):
        raise ValueError("Missing renderer output")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("xb") as out:
        for name, indices in (("mixed", range(split)), ("runs", range(split, len(inputs)))):
            old = {i for i in indices if before[i] == reference[i]}
            new = {i for i in indices if actual[i] == reference[i]}
            print(f"{name}: {len(old)} -> {len(new)} / {len(indices)}, "
                  f"{len(new - old)} corrected, {len(old - new)} regressions")
            for i in sorted(old - new):
                row = {"family": name, "case": i - indices.start + 1, "source": inputs[i],
                       "reference": reference[i], "actual": actual[i]}
                out.write(check.compact(row) + b"\n")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"Extra inline comparison failed: {exc}")
