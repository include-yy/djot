# SPDX-License-Identifier: MIT
"""Compare native compiler settings on private copies of the Djot parser.

For the reviewed source only. Some variants bypass advice or suppress
type checks. Never load experimental artifacts into an interactive Emacs.
See docs/history/parser/native-study.zh-CN.md for the baselines and limitations.
"""

import argparse
import csv
from pathlib import Path
import re
import statistics
import subprocess
import tempfile

import guide_history as history

ROOT = history.ROOT
# Recheck all unchecked type assumptions before targeting another parser.
SOURCE_SHA256 = "79b9fe1f23803a37c61b7df9d3ef9d65385e9f19615634a5138400ef9091555b"
VARIANTS = ("base", "speed3", "blocks3", "types", "local0", "types0", "hints0")
HINTS = ("base", "raw", "checked")
BLOCKS = ("scan-definitions", "read-blocks", "run-blocks", "prescan-item",
          "parse-list", "parse-table")
# Only these functions consume unchecked hints, in the experimental copies.
HOT = ("scan-definitions", "read-blocks", "inline-pairs", "push-inlines",
       "insert-html")
SIGNATURES = {
    "split-lines": "(string) vector",
    "prescan": "(vector &optional t) vector",
    "make-parser": "(vector vector) vector",
    "prescan-link": "(vector fixnum cons hash-table t vector) fixnum",
    "text-end": "(vector fixnum fixnum &optional t t) fixnum",
    "indented-end": "(vector fixnum fixnum string &optional t) fixnum",
    "quote-body": "(vector fixnum fixnum fixnum) cons",
    "parse-list": "(vector fixnum vector t vector fixnum) cons",
    "parse-table": "(vector fixnum cons t vector t fixnum) cons",
    "pair-code-end": "(string fixnum fixnum) fixnum",
    "inline-pairs": "(string fixnum fixnum) hash-table",
    "pair-run": "(string fixnum fixnum vector hash-table) fixnum",
}


def variant(source, name):
    """Insert declarations after docstrings, keeping all changes local."""
    if name in ("base", "speed3"):
        return source
    typed = name in ("types", "types0", "hints0")
    unsafe = name.endswith("0")
    for fn in dict.fromkeys((*SIGNATURES, *HOT, *BLOCKS)):
        pos = source.index(f"(defun djot--{fn} (")
        end = source.index("\n(def", pos + 1)
        body = source[pos:end]
        decls = []
        if fn in BLOCKS and name == "blocks3":
            decls.append("(speed 3)")
        if fn in HOT and unsafe:
            decls.append("(safety 0)")
        if fn in SIGNATURES and typed:
            decls.append(f"(ftype (function {SIGNATURES[fn]}))")
        if decls:
            decl = " ".join(decls)
            # Read only the parameter list and docstring of these known defuns.
            hdr = re.match(r'[^)]*\)\n  "(?:[^"\\]|\\.)*"\n', body)
            if not hdr:
                raise ValueError(f"Unexpected header of {fn}")
            i = hdr.end()
            body = body[:i] + f"  (declare {decl})\n" + body[i:]
        if name in ("hints0", "raw", "checked") and fn in HOT:
            # Index i is a valid position whenever incremented/decremented.
            # EV is the non-nil event just produced by the parser.
            if fn == "insert-html":
                tag = "(pcase (car ev)"
                if body.count(tag) != 1:
                    raise ValueError("Unexpected HTML dispatch")
                body = body.replace(tag, "(pcase (car (comp-hint-cons ev))")
            else:
                if "(1+ i)" not in body:
                    raise ValueError(f"No index increments in {fn}")
                body = re.sub(r"\((1[+-]) i\)", r"(\1 (comp-hint-fixnum i))", body)
        source = source[:pos] + body + source[end:]
    if name == "checked":
        source = source.replace("(comp-hint-cons ev)", "(cl-the cons ev)")
        source = source.replace("(comp-hint-fixnum i)", "(cl-the fixnum i)")
        pos = source.index("(defun ")
        source = source[:pos] + "(eval-when-compile (require 'cl-lib))\n" + source[pos:]
    return source


COMPILE = """(progn
  (setq native-comp-jit-compilation nil)
  (require 'comp)
  (startup-redirect-eln-cache (expand-file-name "cache"))
  (setq native-comp-speed %d compilation-safety 1 native-comp-debug 2)
  (native-compile (expand-file-name "djot.el") (expand-file-name "djot.eln")))"""

LOADER = """;;; -*- lexical-binding: t; -*-
(setq native-comp-jit-compilation nil)
(let ((dir (file-name-directory load-file-name)))
  (startup-redirect-eln-cache (expand-file-name "cache" dir))
  (load (expand-file-name "djot.eln" dir) nil t t))
(dolist (f '(djot-parse djot-render-html djot--push-inlines djot--inline-pairs
             djot--scan-definitions djot--read-blocks djot--insert-html))
  (unless (native-comp-function-p (symbol-function f))
    (error "Not native: %s" f)))
"""


def prepare(emacs, work, source):
    """Keep unchecked variants out of the checkout and the user's cache."""
    history.check.verify(source, SOURCE_SHA256, "reviewed djot.el")
    for name in dict.fromkeys((*VARIANTS, *HINTS)):
        directory = work / name
        directory.mkdir()
        text = variant(source.decode(), name)
        (directory / "djot.el").write_bytes(text.encode())
        print(f"Compiling {name}", flush=True)
        speed = 3 if name == "speed3" else 2
        subprocess.run([emacs, "-Q", "--batch", "--eval", COMPILE % speed],
                       cwd=directory, check=True)


def code_counts(path):
    """Count static call sites in the GCC pseudo-C dump, not executions."""
    code = path.read_text(encoding="utf-8", errors="replace")
    calls = re.findall(r" = (?:CAR|CDR|add1|sub1) \([^\n]*?\(bool\)([01])\);", code)
    if not calls:
        raise ValueError("Unrecognized compiler dump format")
    return len(calls), calls.count("1"), code.count("/* direct call to: ")


def compile_drivers(emacs, work):
    drivers = [work / "bench-scaling.el", work / "bench-isolate.el"]
    for driver in drivers:
        driver.write_bytes((ROOT / "bench" / driver.name).read_bytes())
    subprocess.run([emacs, "-Q", "--batch", "-L", work / "base",
                    "--eval", "(setq native-comp-jit-compilation nil)",
                    "-f", "batch-byte-compile", *drivers], cwd=work, check=True)


def measure(emacs, work, output, cycles, variants=VARIANTS):
    docs = history.read_guides(work)
    loaders = {}
    counts = {}
    for name in variants:
        folder = work / name
        counts[name] = code_counts(folder / "djot.c")
        loader = folder / "load.el"
        loader.write_bytes(LOADER.encode())
        loaders[name] = loader
    loaders["control"] = loaders["base"]
    rows = history.interleaved(emacs, work, loaders, docs, cycles)
    for (_, guide, op), (meta, _) in rows.items():
        if meta[-1] != rows["base", guide, op][0][-1]:
            raise ValueError(f"HTML differs on {guide} {op}")
    output.mkdir(parents=True)
    with (output / "code.csv").open("x", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream, lineterminator="\n")
        writer.writerow(["variant", "sites", "certified", "direct_calls"])
        for name, values in counts.items():
            writer.writerow([name, *values])
    with (output / "guides.csv").open("x", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream, lineterminator="\n")
        writer.writerow(["variant", "guide", "operation", "emacs", "bytes",
                         "conses", "string_chars", "vector_cells", "html_sha256",
                         "median_ms", *[f"ms_{i+1}" for i in range(cycles * len(loaders))]])
        for key, (meta, times) in rows.items():
            writer.writerow([*key, *meta, round(statistics.median(times), 7),
                             *[round(t, 7) for t in times]])


def measure_gc(emacs, work, output):
    """Compare repeated HTML rendering under the process defaults."""
    names = ("base", "speed3", "blocks3", "hints0")
    hashes = {}
    orders = list(history.orders(len(names)))
    with (output / "gc.csv").open("x", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream, lineterminator="\n")
        writer.writerow(["variant", "guide", "round", "position", "bytes", "calls",
                         "events_html_sha256", "conses", "string_chars",
                         "vector_cells", "html_ms", "first_gc", "gc_count",
                         "gc_ms", "total_ms"])
        for n, order in enumerate(orders + [o[::-1] for o in orders], 1):
            for position, index in enumerate(order, 1):
                name = names[index]
                lines = subprocess.check_output([
                    emacs, "-Q", "--batch", "-l", work / name / "load.el",
                    "-l", work / "bench-scaling.elc", "-l", work / "bench-isolate.elc",
                    "-f", "djot-bench-recovery",
                ], cwd=ROOT, text=True).splitlines()
                html = {}
                seen = set()
                for line in lines:
                    guide, op, digest, size, count, ms, *values = line.split()
                    if hashes.setdefault(guide, digest) != digest:
                        raise ValueError(f"Event or HTML drift for {guide}")
                    if op == "djot-render-html":
                        html[guide] = [*values, ms]
                    elif op == "gc":
                        writer.writerow([name, guide, n, position, size, count,
                                         digest, *html[guide], *values, ms])
                        seen.add(guide)
                if seen != {*history.GUIDES, "markup"}:
                    raise ValueError(f"Incomplete GC sample for {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs")
    parser.add_argument("--source", type=Path,
                        help="reviewed source file (default: rebuild from fdf6ce2)")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cycles", type=int, default=4)
    args = parser.parse_args()
    if args.cycles < 1 or args.output.exists():
        parser.error("Use a positive cycle count and a new output directory")
    emacs = history.check.find_emacs(args.emacs)
    if args.source:
        source = args.source.read_bytes()
    else:
        # The study preceded the parser changes in 3.2a-c.  Only the
        # package requirement had changed from the last commit.
        _, original = history.check.git_source("fdf6ce2")
        source = original.replace(b'((emacs "29.1"))', b'((emacs "30.1"))', 1)
    with tempfile.TemporaryDirectory(prefix="djot-native-") as tmp:
        work = Path(tmp)
        prepare(emacs, work, source)
        compile_drivers(emacs, work)
        measure(emacs, work, args.output, args.cycles)
        measure(emacs, work, args.output / "hints", args.cycles * 2, HINTS)
        measure_gc(emacs, work, args.output)


if __name__ == "__main__":
    main()
