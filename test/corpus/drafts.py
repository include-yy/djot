# SPDX-License-Identifier: MIT
"""Compare drafts and replay character-level edits against full parsing."""

import argparse
from collections import Counter
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import check
import generate
import inline_stress
import reduce
import report

# Read the historical fixture list so adding a regression cannot renumber drafts.
BASE = "9114caf8529fe59456b9a7afa202379e301fae07"
# Zero-based positions to escape to reproduce the Elisp and JS choices.
CONTROLS = {
    3331: [([16], [25]), ([8], [9])],
    13552: [([11, 15], [19]), ([3], [4])],
}


def seeds():
    data = subprocess.check_output(
        ["git", "show", f"{BASE}:test/fixtures/inline-boundaries.json"], cwd=check.ROOT)
    docs = json.loads(generate.corpus_bytes())
    sources = [x["source"] for x in json.loads(data)]
    sources.extend(docs[n - 1] for n in CONTROLS)
    sources.extend([
        'A [label](dest(a)b){.c}', 'a [*bold*][r]\n\n[r]: /url', '![a [b](u)](img)',
        'hello ![a[^n]](x) [^n]\n\n[^n]: hello', 'a [b]{.x k="v"} c', 'x[^a[b]c]',
        'p {+a *b* +} c', 'before "x \'y\'!" after', 'a {=x=} and {~y~}',
        'a ``x ` y`` z', '<https://example.org/a(b)>', 'word {%hidden%} end',
        'before [a]([x][] "hi") after', '[a [b [c](d)](u)](v)', 'a {k="xx\\\""}b',
        '### H\n\n中文 _中_ \\* 🙂', 'a\r\n\r\nb\\ \r\nc', 'foo \t\\ \t\nbar',
        '~~~ lang\n[x](u)\n~~~\nafter', '::: box\n|a|b|\n|:-|-:|\n^ hi\n:::\nend',
        '> item\n> next\n\np', '- a\n  - b\n\n  body\n- next', 'a \\\\ \n', 'a\\\n',
    ])
    return sources


def drafts(sources):
    """Keep the first occurrence of each prefix or single-character deletion."""
    result = {}
    for s in sources:
        for i in range(len(s) + 1):
            result.setdefault(s[:i], None)
        for i in range(len(s)):
            result.setdefault(s[:i] + s[i+1:], None)
    return list(result)


def endings():
    return [
        head + '\\' * n + space + after
        for head in ['p x', 'p x ', '*x', '[x](u', 'a\nb', 'x`y', '- x', '> x',
                     'a[^n]\n\n[^n]: x', '|a|\n^ x', '[x]{a=v}', 'a{{.a}', 'x`x`']
        for n in range(1, 5)
        for space in ['', ' ', '  ', '\t', ' \t', '\t ']
        for after in ['', '\n', '\r\n', '\n\n', '\n\nz', '\ny', '\r\ny']
    ]


def edit_check(sources, emacs):
    with tempfile.TemporaryDirectory(prefix="djot-edits-") as directory:
        batch = Path(directory) / "seeds.json"
        batch.write_bytes(check.compact(sources))
        subprocess.run([
            emacs, "-Q", "--batch", "-L", ".", "-l", "./djot.el",
            "-l", "./djot-incremental.el", "-l", "./test/djot-tests.el",
            "-f", "djot-test-draft-batch", batch,
        ], cwd=check.ROOT, check=True)


def label_checks(emacs, js, current):
    """Compare each reading to a source spelling that both renderers accept."""
    cases = reduce.replay(json.loads(generate.corpus_bytes()))[0]
    index = {r["case"]: r for r in cases}
    batch = []
    for number, offsets in CONTROLS.items():
        case = index[number]
        for item, choices in zip((case, case["minimal"]), offsets):
            text = item["source"]
            batch.append(text)
            for positions in choices:
                if not all(text[i] in "[]" for i in positions):
                    raise ValueError(f"Control no longer selects a bracket in #{number}")
                batch.append("".join(("\\" if i in positions else "") + c
                                     for i, c in enumerate(text)))
    data = check.compact(batch)
    el = check.render(data, emacs, current)
    ref = json.loads(subprocess.check_output(
        ["node", check.HERE / "reference.cjs", js], input=data))
    if len(el) != len(batch) or len(ref) != len(batch):
        raise ValueError("Missing control output")
    for i in range(0, len(batch), 3):
        if not (el[i] == el[i+1] == ref[i+1] and ref[i] == el[i+2] == ref[i+2]):
            raise ValueError(f"Review bracket ownership for {batch[i]!r}")
    print("Verified both readings of #3331 and #13552 and their reductions.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--previous", default=BASE)
    parser.add_argument("--djot-js", required=True, help="pinned CommonJS build")
    parser.add_argument("--emacs")
    parser.add_argument("--output", type=Path, required=True, help="new JSONL report")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose a new file")
    sources = seeds()
    inputs = drafts(sources)
    split = len(inputs)
    inputs.extend(endings())
    expected = inline_stress.verified_reference(
        inputs, args.djot_js,
        "6a9ad1e3b6339a1eb55404a3119b453fe172d2a8b3d857a3f7366580ee84601a",
        "b594db9647975798cf76d55c5c3c7ad04e5411cd4b7fdeeee5ef3b449401e6cf",
    )
    emacs = check.find_emacs(args.emacs)
    current = (check.ROOT / "djot.el").read_bytes()
    revision, previous = check.git_source(args.previous)
    print("Before:", revision)
    data = check.compact(inputs)
    rows = report.compare(inputs, expected, check.render(data, emacs, previous),
                          check.render(data, emacs, current))
    label_checks(emacs, args.djot_js, current)
    edit_check(sources, emacs)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("xb") as out:
        for name, group in (("drafts", rows[:split]), ("endings", rows[split:])):
            print(name, len(group), dict(Counter(r["status"] for r in group)))
            for row in group:
                out.write(check.compact(dict(row, family=name)) + b"\n")
    return int(any(r["status"] == "regressions" for r in rows))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"Draft comparison failed: {exc}")
