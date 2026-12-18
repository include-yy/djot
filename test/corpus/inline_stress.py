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


def destinations():
    """Mix complete and incomplete destinations inside other inline containers."""
    tokens = [
        "a", "b", "(", "(", ")", ")", "[", "]", "!", "[r]", "[a][]", "[b](u)",
        "[^n]", "[a]{.x}", r"[^a\]b]", "*", "_", "{*", "*}", "'", '"', "[x][r]",
        "\\", r"\[", r"\)", r"\*", "<x:y>", "<x:y)z>", "`", "`x`", "`)`",
        "{.s}", '{k="a)b"}', " ", "[]",
    ]
    rng = random.Random(1919)
    docs = []
    for _ in range(7000):
        url = "".join(rng.choices(tokens, k=rng.randrange(1, 10)))
        start = rng.choice(["[x](", "![x](", "[*a*](", "![a [q](u)]("])
        end = rng.choice([")", ")", "){.x}", ") z", "", "))"])
        context = rng.choice(["p {}", "[o {} z](v)", "*a {} b*", "'a {} b'",
                              "![{}][r]\n\n[r]: url", "p {} [x](u)", "p {}[^n]\n\n[^n]: hi"])
        docs.append(context.format(start + url + end))
    return docs


def verified_reference(inputs, js, source_digest, html_digest):
    """Check each independently frozen batch before comparing versions."""
    data = check.compact(inputs)
    check.verify(data, source_digest, "Extra inline inputs")
    raw = subprocess.check_output(["node", check.HERE / "reference.cjs", js], input=data)
    check.verify(raw, html_digest, "Extra reference HTML")
    return json.loads(raw)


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
    reference = verified_reference(
        inputs, args.djot_js,
        "895dbdfc58a175a6c4987e258135a37f3d2bf48a79ff01d2bef9dde48b4c8b8e",
        "5d54502b302fa354ed5ab24237569db821bbd118abe27ecb20904f3813843ed3",
    )
    offset = len(inputs)
    targets = destinations()
    reference.extend(verified_reference(
        targets, args.djot_js,
        "cc85aee0ab33ed98a10f684c451d7d9e2e29a133769fd66dca29b6df6b5da728",
        "fd70a17fbac71eb6bcc99ffafc017da7ec85f4c6963f34e0b0041c4b53b42456",
    ))
    inputs.extend(targets)
    data = check.compact(inputs)
    emacs = check.find_emacs(args.emacs)
    previous, source = check.git_source(args.previous)
    prev_html = check.git_html_source(previous)
    cur_html_path = check.ROOT / "djot-html.el"
    cur_html = cur_html_path.read_bytes() if cur_html_path.is_file() else None
    print(f"Before: {previous}")
    before = check.render(data, emacs, source, prev_html)
    actual = check.render(data, emacs, (check.ROOT / "djot.el").read_bytes(), cur_html)
    if len(inputs) != len(before) or len(inputs) != len(actual):
        raise ValueError("Missing renderer output")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("xb") as out:
        for name, indices in (("mixed", range(split)), ("runs", range(split, offset)),
                              ("destinations", range(offset, len(inputs)))):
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
