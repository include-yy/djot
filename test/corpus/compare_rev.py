# SPDX-License-Identifier: MIT
"""Compare full events, Pull stream and HTML against a Git revision."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
from itertools import product
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import check
import tri_diff
import tri_enum
import tri_render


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


def render(emacs, docs, parser, html):
    """Return one (events, HTML) pair of printed Lisp values per input."""
    with tempfile.TemporaryDirectory(prefix="djot-compare-") as tmp:
        work = Path(tmp)
        (work / "djot.el").write_bytes(parser)
        (work / "djot-html.el").write_bytes(html)
        (work / "compare-rev.el").write_bytes((HERE / "compare-rev.el").read_bytes())
        cmd = [emacs, "-Q", "--batch", "-L", ".",
               "--eval", "(setq native-comp-jit-compilation nil)"]
        subprocess.run([*cmd, "--eval",
                        "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                        "-f", "batch-byte-compile", "djot.el", "djot-html.el",
                        "compare-rev.el"], cwd=work, check=True, timeout=180)
        load = [arg for name in ("djot", "djot-html", "compare-rev")
                for arg in ("-l", work / f"{name}.elc")]

        def batch(index, part):
            cwd = work / str(index)
            cwd.mkdir()
            (cwd / "docs.json").write_bytes(check.compact(part))
            subprocess.run([*cmd, *load, "-f", "djot-corpus-compare-rev"],
                           cwd=cwd, check=True, timeout=180)
            lines = (cwd / "events.txt").read_bytes().decode().split("\n")
            if len(lines) != 2 * len(part) + 1:
                raise ValueError("Incomplete event/HTML records")
            return list(zip(lines[::2], lines[1::2]))

        parts = tri_render.batches(docs)
        with ThreadPoolExecutor(tri_render.JOBS) as pool:
            return [row for rows in pool.map(batch, range(len(parts)), parts)
                    for row in rows]


def changes(docs, old, new):
    """List the inputs whose output changed, shortest first."""
    rows = [dict(input=doc, old_events=a[0], new_events=b[0], old_html=a[1],
                 new_html=b[1])
            for doc, a, b in zip(docs, old, new, strict=True) if a != b]
    return sorted(rows, key=lambda r: (len(r["input"]), r["input"]))


def show(row):
    kind = "html" if row["old_html"] != row["new_html"] else "events"
    print(f"\n{row['input']!r} ({kind})")
    print("  old", row[f"old_{kind}"])
    print("  new", row[f"new_{kind}"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("revision", help="Git revision with a separate djot-html.el")
    parser.add_argument("--enum", action="store_true",
                        help="add all short inputs from tri_enum.py")
    parser.add_argument("--show", type=int, default=10, metavar="N",
                        help="print the N shortest changed inputs (default: 10)")
    args = parser.parse_args()
    sys.stdout.reconfigure(errors="backslashreplace")
    emacs = check.find_emacs(None)
    if Path(emacs).is_file():
        emacs = str(Path(emacs).resolve())
    revision, source = check.git_source(args.revision)
    html = check.git_html_source(revision)
    if html is None:
        sys.exit("Choose a revision with a separate djot-html.el")
    opts = argparse.Namespace(with_spec=True, legacy_filters=True,
                              s1_fuzz=True, with_fuzz=None, enum=False)
    base = [doc for _, doc in tri_diff.cases(opts)]
    docs = list(dict.fromkeys([*base, *adversarial()]))
    print(f"{len(base)} S1 + {len(docs) - len(base)} adversarial = {len(docs)} inputs")
    if args.enum:
        docs = list(dict.fromkeys([*docs, *(doc for _, doc in tri_enum.generate())]))
        print(f"With enumeration: {len(docs)} inputs")
    print("Input SHA-256", hashlib.sha256(check.compact(docs)).hexdigest(), flush=True)
    # Read the checkout first, so that edits during a long run cannot mix versions.
    current = [(ROOT / name).read_bytes() for name in ("djot.el", "djot-html.el")]
    old = render(emacs, docs, source, html)
    new = render(emacs, docs, *current)
    rows = changes(docs, old, new)
    if not rows:
        digest = hashlib.sha256()
        for events, text in new:
            digest.update(f"{events}\n{text}\n".encode())
        print(f"Events and HTML match {revision}", digest.hexdigest())
        return 0
    for row in rows[:args.show]:
        show(row)
    scratch = ROOT / "scratch"
    scratch.mkdir(exist_ok=True)
    dest = Path(tempfile.mkdtemp(dir=scratch, prefix="compare-rev-")) / "changes.jsonl"
    with dest.open("w", encoding="utf-8", newline="\n") as out:
        for row in rows:
            out.write(json.dumps(row, ensure_ascii=False) + "\n")
    visible = sum(row["old_html"] != row["new_html"] for row in rows)
    print(f"\n{len(rows)} of {len(docs)} inputs changed ({visible} in HTML). "
          f"Full list: {dest}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
