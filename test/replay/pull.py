# SPDX-License-Identifier: MIT
"""Compare the eager parent, an independent lazy reader and commit 009f1c0."""

import argparse
from contextlib import ExitStack
import csv
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path[:0] = [str(ROOT / "test/corpus"), str(ROOT / "bench")]
import check
import generate
import origins
from guide_history import orders
from reduce import worker

PARENT = "b56a149bc79bbbe8104681a040f50c2d374d39ad"
TARGET = "009f1c059816f86a1ad9ec077a68e540ccf994dd"
# Archived in docs/history/origins/pull-replay.md.  The order includes duplicates.
INPUT_SHA256 = "e551ebbf50a435a911550f04029ad452aefabe9acc7a4bac7d60519608d1ec5a"
OUTPUT_SHA256 = "0e9acb6775e470e85ca9fea45346655e617dc5cf802377a2b10d7c51317aebaf"
FLAGS = ["-Q", "--batch", "--eval", "(setq native-comp-jit-compilation nil)"]
STRICT = "(setq byte-compile-warnings t byte-compile-error-on-warn t)"


def cases(emacs):
    # Use only the inputs here. Later syntax fixes are not replay requirements.
    docs = [
        "", "\n\n", "[r]: /definition", "{.unused}", "A\n\nB\n\nC",
        "[r]: /u\n\n{.a}\n{#id}\n[x][r]\n\nEnd",
        "# A\n\n## B\n\n# C\n\nBody",
        "::: box\n> # A\n>\n> B\n:::\n\nEnd",
        "- a\n  - b\n- c\n\nAfter", "|x|\n|-|\n\n^ Cap\n\nNext",
        "# A\n\nx[^a] y[^b] z[^a]\n\n[^a]: a[^c]\n[^b]: b\n[^c]: c[^a]",
        "[^missing]", "A[^a]\n\n[^a]: B[^b]\n[^b]: C",
        "A[^a]\n\n[^a]: # Heading", "A\n\n{.unused}",
        "![a[^n]](x)\n\n[^n]: Note", "A\n\n~~~\n# text\n~~~\n\nC",
    ]
    docs.extend(source for _, source, _ in origins.examples(emacs, None))
    boundary = ROOT / "test/fixtures/inline-boundaries.json"
    docs.extend(row["source"] for row in json.loads(boundary.read_bytes()))
    docs.extend(workloads().values())
    return docs


def workloads():
    text = ("a" * 30 + "\n\n") * 256
    return {
        "paragraphs": text,
        "div": "::: box\n" + text + ":::\n",
        "syntax": (ROOT / "spec/djot/doc/syntax.md").read_bytes().decode(),
    }


def prepare(work, emacs):
    """Apply the experimental patch only to the pinned parent in a temp dir."""
    libs = {}
    for name, rev in (("parent", PARENT), ("replay", PARENT), ("original", TARGET)):
        directory = work / name
        directory.mkdir()
        source = directory / "djot.el"
        source.write_bytes(check.git_source(rev)[1])
        if name == "replay":
            subprocess.run(["git", "apply", "--no-index", HERE / "pull.patch"],
                           cwd=directory, check=True)
        print(name, hashlib.sha256(source.read_bytes()).hexdigest(), flush=True)
        subprocess.run([emacs, *FLAGS, "--eval", STRICT, "-f", "batch-byte-compile",
                        source], cwd=directory, check=True)
        libs[name] = source.with_suffix(".elc")
    return libs


def compare(work, emacs, libs, full_source):
    samples = cases(emacs)
    docs = samples + json.loads(generate.corpus_bytes())
    check.verify(check.compact(docs), INPUT_SHA256, "Ordered replay inputs")
    print("Input SHA-256:", INPUT_SHA256)
    reference = None
    for name, lib in libs.items():
        parent = name == "parent"
        rev = PARENT if parent else TARGET
        suite = lib.with_name("djot-tests.el")
        suite.write_bytes(subprocess.check_output(
            ["git", "show", rev + ":djot-tests.el"], cwd=ROOT))
        selector = ("'(not (member djot-test-render-buffer-and-region))"
                    if name == "replay" else "t")
        for ext in (".elc", ".el"):
            # Interpreted versions before 009f1c0 are slow on the stress set.
            inputs = docs if full_source or ext == ".elc" else samples
            path = work / "docs.json"
            path.write_bytes(check.compact(inputs))
            print("Checking", name, ext, len(inputs), flush=True)
            cmd = [emacs, *FLAGS, "-l", lib.with_suffix(ext), "-l", HERE / "pull.el"]
            subprocess.run([*cmd, "--eval", f"(djot-replay-probe '{name})",
                            "-l", suite, "--eval", f"(ert-run-tests-batch-and-exit {selector})"],
                           cwd=work, check=True, timeout=90)
            result = work / "output.jsonl"
            subprocess.run([*cmd, "-f", "djot-replay-dump", path, result],
                           cwd=work, check=True, timeout=600)
            raw = result.read_bytes()
            rows = raw.splitlines()
            if len(rows) != len(inputs):
                raise ValueError(f"Incomplete dump for {name} {ext}")
            if reference is None:
                check.verify(raw, OUTPUT_SHA256, "Parent events and HTML")
                reference = rows
                print("Output SHA-256:", OUTPUT_SHA256)
            for i, (expected, actual) in enumerate(zip(reference, rows), 1):
                if expected != actual:
                    raise ValueError(f"{name} {ext}, input {i}: {docs[i-1]!r}\n"
                                     f"Parent: {expected!r}\nActual: {actual!r}")


def measure(work, emacs, libs, dest):
    """Balance run order and save allocations and raw milliseconds per call."""
    driver = work / "bench-scaling.el"
    driver.write_bytes((ROOT / "bench/bench-scaling.el").read_bytes())
    subprocess.run([emacs, *FLAGS, "-l", ROOT / "djot.el", "-l", ROOT / "djot-html.el",
                    "--eval", STRICT,
                    "-f", "batch-byte-compile", driver], cwd=work, check=True)
    docs = workloads()
    inputs = work / "bench.json"
    inputs.write_bytes(check.compact(list(docs.values())))
    jobs = [(doc, op) for doc in docs for op in ("first", "drain", "parse", "html")]
    version = subprocess.check_output(
        [emacs, *FLAGS, "--eval", "(princ emacs-version)"]).decode()
    with ExitStack() as stack, dest.open("x", newline="", encoding="utf-8") as stream:
        write = csv.writer(stream, lineterminator="\n").writerow
        write(["emacs", "round", "version", "input", "bytes", "operation",
               "ms", "conses", "string_chars", "vector_cells"])
        runners = []
        for name, lib in libs.items():
            run = stack.enter_context(worker([
                emacs, *FLAGS, "-l", lib, "-l", driver.with_suffix(".elc"),
                "-l", HERE / "pull.el", "-f", "djot-replay-time", inputs,
            ], stop=b"\n"))
            runners.append((name, run))
            for j in range(len(jobs)):
                run([j])
        forward = list(orders(len(libs)))
        balanced = forward + [order[::-1] for order in forward]
        for number, order in enumerate(balanced * 2, 1):
            for j, (doc, op) in enumerate(jobs):
                for k in order:
                    name, run = runners[k]
                    write([version, number, name, doc, len(docs[doc].encode()), op,
                           *run([j])[0]])
            stream.flush()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable, as in check.py")
    parser.add_argument("--timings", type=Path, help="also write a new benchmark CSV")
    parser.add_argument("--full-source", action="store_true",
                        help="also run all 14,500 stress inputs interpreted")
    args = parser.parse_args()
    if args.timings and args.timings.exists():
        parser.error("Choose a new --timings path")
    emacs = check.find_emacs(args.emacs)
    with tempfile.TemporaryDirectory(prefix="djot-pull-") as tmp:
        work = Path(tmp)
        libs = prepare(work, emacs)
        compare(work, emacs, libs, args.full_source)
        if args.timings:
            measure(work, emacs, libs, args.timings)


if __name__ == "__main__":
    main()
