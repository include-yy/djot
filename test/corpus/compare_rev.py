# SPDX-License-Identifier: MIT
"""Compare full events, Pull stream and HTML against a Git revision."""

import argparse
import hashlib
from itertools import product
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import check
import tri_diff


def adversarial():
    """Exercise container boundaries and repeated prefix scans."""
    prefixes = ("", "- ", "* ", "- - ", "- * ", "- > ", "> - ", "> > ",
                "1. - ", "[^n]: - ", "- [^n]: ", "- > - ", "- - > - ",
                "- > - > ", "- [ ] ", "- + - ")
    markers = ("", "> ", "\t> ", "+ ", "1. ", ": ", "[^b]: ", "- > ", " > - ")
    endings = ("---", "* * *", "- * -", "- - ", "\t*\t*\t*", "* + ---",
               "- > ---", "- [ ] ---", "* **x", "- --\r", "* - -\t\t", "-\t* -\r\n")
    for parts in product(prefixes, markers, endings):
        yield "".join(parts) + "\n\nnext [^n][^b]\n"

    # Mixed fence widths, with and without a quote or footnote barrier.
    barriers = {"": "", "> ": "> ", "- ": "  ", "[^m]: ": "  "}
    for a, b, c, d in product((":::", "::::", ":::::"), repeat=4):
        for width in range(3, 7):
            for first, rest in barriers.items():
                yield (f"{a} d\n{b} d\n{first}{c} a\n{rest}{d} b\n"
                       f"{rest}x\n{rest}{':' * width}\n{rest}q\n\n"
                       "r\n:::\n::::\n:::::\n\n[^m]\n")

    # Fall just short of or beyond the indentation needed for continuation.
    depths = (1, 2, 4, 7, 14, 15, 16, 17, 31, 32, 33)
    markers = ("> - ", "- > ", "- ", "[^n]: ", "> ", "- [ ] ")
    for depth, extra, marker in product(depths, range(-2, 3), markers):
        start = "- " * depth + marker
        indent = " " * max(0, 2 * depth - 1 + extra)
        cont = indent + ("> " if ">" in marker else "") + " "
        for body in ("", " ", "\t", " text", " ---", " [r]: /x",
                     "> - ", " :::", "\t:::", "  中"):
            yield f"{start}a\n{cont}{body}\n{cont}b\n\nz [^n][x][r]\n"
        for attrs, end in (("{.a\n", ".b}"), ('{#z k="v\n', 'z"}'),
                           ("{% c\n", "b%}"), ("{.a\r\n", ".b}")):
            yield f"{start}{attrs}{cont} {end}\n{cont} body\n\nz [^n]\n"

    # Grow the frame vector, close part of a run and extend it again.
    for opening in ("::: d\n", ":::: d\n"):
        for depth in (2, 3, 16, 17, 32, 33, 128):
            for prefix in ("> ", "- ", "[^n]: ", ""):
                for inner in ("", "::: x\n", ":::: x\n", "{.a\n .b}\n"):
                    yield (opening * depth + prefix + inner + "text\n\n"
                           + ":::\n" * (depth // 2) + opening * depth
                           + "::::\n" * (2 * depth) + "x [^n]\n")


def render(emacs, inputs, parser, html):
    with tempfile.TemporaryDirectory(prefix="djot-compare-") as tmp:
        work = Path(tmp)
        (work / "djot.el").write_bytes(parser)
        (work / "djot-html.el").write_bytes(html)
        (work / "compare-rev.el").write_bytes((HERE / "compare-rev.el").read_bytes())
        (work / "docs.json").write_bytes(inputs)
        cmd = [emacs, "-Q", "--batch", "-L", ".",
               "--eval", "(setq native-comp-jit-compilation nil)"]
        subprocess.run([*cmd, "--eval",
                        "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                        "-f", "batch-byte-compile", "djot.el", "djot-html.el",
                        "compare-rev.el"], cwd=work, check=True, timeout=180)
        subprocess.run([*cmd, "-l", "./djot.elc", "-l", "./djot-html.elc",
                        "-l", "./compare-rev.elc", "-f", "djot-corpus-compare-rev"],
                       cwd=work, check=True, timeout=180)
        return (work / "events.txt").read_bytes()


def main():
    if len(sys.argv) != 2:
        sys.exit("Usage: python -B test/corpus/compare_rev.py REVISION")
    emacs = check.find_emacs(None)
    if Path(emacs).is_file():
        emacs = str(Path(emacs).resolve())
    revision, source = check.git_source(sys.argv[1])
    html = check.git_html_source(revision)
    if html is None:
        sys.exit("Choose a revision with a separate djot-html.el")
    opts = argparse.Namespace(with_spec=True, legacy_filters=True,
                              s1_fuzz=True, with_fuzz=None)
    base = [doc for _, doc in tri_diff.cases(opts)]
    docs = list(dict.fromkeys([*base, *adversarial()]))
    inputs = check.compact(docs)
    print(f"{len(base)} S1 + {len(docs) - len(base)} adversarial = {len(docs)} inputs")
    print("Input SHA-256", hashlib.sha256(inputs).hexdigest(), flush=True)
    old = render(emacs, inputs, source, html)
    new = render(emacs, inputs, (ROOT / "djot.el").read_bytes(),
                 (ROOT / "djot-html.el").read_bytes())
    if old.count(b"\n") != 2 * len(docs) or new.count(b"\n") != 2 * len(docs):
        sys.exit("Incomplete event/HTML records")
    if old != new:
        for i, (a, b) in enumerate(zip(old.split(b"\n"), new.split(b"\n"))):
            if a != b:
                kind = "HTML" if i % 2 else "events"
                sys.exit(f"Changed {kind} at input {i // 2}: {docs[i // 2]!r}")
    print(f"Events and HTML match {revision}", hashlib.sha256(new).hexdigest())


if __name__ == "__main__":
    main()
