# SPDX-License-Identifier: MIT
"""Profile copies in isolated byte-compiled Djot editing workloads."""

import argparse
import csv
import json
import os
from pathlib import Path
import random
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check
import matklad

BASE = "1b448d15683a511c630a79dc896a2d11c09eda98"
ARTICLE = "content/posts/2020-09-20-why-not-rust.dj"
LIBS = ("djot.el", "djot-incremental.el", "djot-mode.el", "bench/bench-scaling.el")
DRIVER = Path(__file__).with_name("bench-copies.el")

# Instrument before compilation so expanded defsubst calls count, too.
# Only count the string produced by each primitive, never its children.
GROUPS = {
    "lines": ("djot--split-lines",),
    "prefix": ("djot--strip-indent", "djot--trim-left-hws",
               "djot--strip-common-quotes", "djot--quote-body",
               "djot--peel-container-chain", "djot--prescan-item",
               "djot--parse-list", "djot--read-blocks"),
    "table": ("djot--slice-table-cell", "djot--split-table-cells"),
    "join": ("djot--push-multiline-paragraph", "djot--push-code-block",
             "djot--read-heading", "djot--table-caption",
             "djot--push-definition-item"),
}
PROBES = r"""
(defvar djot-copy--counts nil)
(defun djot-copy--track (kind value)
  (when (and djot-copy--counts (stringp value))
    (aset djot-copy--counts kind (+ (aref djot-copy--counts kind)
                                    (length value))))
  value)
(defun djot-copy--extract (beg end)
  (djot-copy--track 0 (buffer-substring-no-properties beg end)))
(defun djot-copy--part (kind s beg &optional end)
  (djot-copy--track kind (substring s beg end)))
(defun djot-copy--join (kind fn seq sep)
  (djot-copy--track kind (mapconcat fn seq sep)))
(defun djot-copy--concat (kind parts)
  (djot-copy--track kind (apply #'concat parts)))
"""


def instrument(name, source):
    source = source.replace("(buffer-substring-no-properties",
                            "(djot-copy--extract")
    pieces = re.split(r"(?m)(?=^\(def)", source)
    for i, body in enumerate(pieces):
        m = re.match(r"\(def(?:un|subst) (\S+) ", body)
        if not m:
            continue
        for key, (category, helpers) in enumerate(GROUPS.items(), 1):
            if m[1] not in helpers:
                continue
            if category == "join":
                body = body.replace("(mapconcat ", f"(djot-copy--join {key} ")
            else:
                body = body.replace("(substring ", f"(djot-copy--part {key} ")
                body = body.replace("(apply #'concat ", f"(djot-copy--concat {key} ")
            pieces[i] = body
    source = "".join(pieces)
    if name == "djot.el":
        source = source.replace(";;; Code:\n", ";;; Code:\n" + PROBES, 1)
    return source


def build(work, emacs, version, profile):
    work.mkdir()
    files = []
    for path in LIBS:
        baseline = version == "base" or (version == "prefix" and path != "djot.el")
        source = (subprocess.check_output(["git", "show", f"{BASE}:{path}"], cwd=ROOT)
                  if baseline else (ROOT / path).read_bytes())
        name = Path(path).name
        if profile and name.startswith("djot"):
            source = instrument(name, source.decode()).encode()
        (work / name).write_bytes(source)
        files.append(name)
    (work / DRIVER.name).write_bytes(DRIVER.read_bytes())
    files.append(DRIVER.name)
    command = [emacs, "-Q", "--batch", "-L", ".", "--eval",
               "(setq native-comp-jit-compilation nil)"]
    subprocess.run([*command, "--eval",
                    "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                    "-f", "batch-byte-compile", *files], cwd=work, check=True)
    return [*command, *(arg for f in files for arg in ("-l", "./" + f + "c"))]


def run(program, function, env, *args):
    work, cmd = program
    raw = subprocess.check_output([*cmd, "-f", function, *args], cwd=work, env=env)
    return list(csv.reader(raw.decode("ascii").splitlines()))


def containers():
    """Exercise indent-sensitive transitions after plain definition lines."""
    rng = random.Random(1312)
    tail = ["x", "p *a_ x*", "  ", "  - nested", "\tcode", "| a\\|b | _word_ |",
            "end\\ ", "  中*文*", "  ---", " [r]: /foo", " [^n]: note", " ```",
            " ~~", "  ::: box", "  :::", "lazy", "> hi", "  1) item", "  *foo*",
            "  word\tfield", "  a  ", "  # Title"]
    for _ in range(3500):
        sep = rng.choice(["\r\n", "\n"])
        lines = [": " + rng.choice(["term", "foo *one*", "", "  quote", "~~~"]),
                 "", "  " + rng.choice(["Quick start here", "A *span", "text _a_",
                                        "first note", "V. line"]),
                 "  " + rng.choice(tail)]
        lines += [" " * rng.randint(0, 4) + rng.choice(tail)
                  for _ in range(rng.randint(1, 12))]
        yield sep.join(lines + ["", ": other", "", "  next *word*", "", "after"])


def verify(programs, root, env):
    docs = json.loads(check.corpus_bytes()) + list(containers())
    docs.extend(json.loads((root / "blog.json").read_bytes()))
    inputs = root / "verify.json"
    inputs.write_bytes(check.compact(docs))
    old, new = [run(programs[k], "djot-copy-signatures", env, inputs)
                for k in ("base", "current")]
    if len(old) != len(docs) or len(new) != len(docs):
        raise ValueError("Missing document signatures")
    for i, (a, b) in enumerate(zip(old, new), 1):
        if a != b:
            raise ValueError(f"Output or source positions changed in case {i}")
    print(f"Verified {len(docs)} document signatures", flush=True)


def measure(root, emacs, env):
    programs = {}
    copies = {}
    for name in ("base", "prefix", "current"):
        for trace in (True, False):
            work = root / (name + ("-trace" if trace else ""))
            program = work, build(work, emacs, name, trace)
            if trace:
                for row in run(program, "djot-copy-run", env, "trace"):
                    copies[name, row[1]] = row
            else:
                programs[name] = program

    verify(programs, root, env)
    edits, bursts = [], []
    for turn, order in enumerate((programs, reversed(programs)), 1):
        for name in order:
            print(f"Pass {turn}: {name}", flush=True)
            program = programs[name]
            for row in run(program, "djot-copy-run", env, "time"):
                traced = copies[name, row[1]]
                if row[:6] != traced[:6] or sum(map(int, traced[6:])) > int(row[4]):
                    raise ValueError(f"Copy mismatch for {name}: {row}, {traced}")
                edits.append([name, turn, *row, *traced[6:]])
            if name != "prefix":
                rows = run(program, "djot-copy-burst", env)
                bursts.extend([name, turn, *r] for r in rows)
    return {
        "edits": ("variant,pass,emacs,case,chars,conses,string_units,vector_cells,"
                  "ms,extract,lines,prefix,table,join", edits),
        "bursts": ("variant,pass,emacs,case,threshold,percentage,gcs,gc_ms,"
                   "p50_ms,p95_ms", bursts),
        "paired": ("emacs,round,variant,case,ms",
                   run(programs["current"], "djot-copy-paired", env,
                       root / "base", root / "current")),
        "slices": ("emacs,chars,reader,ms,conses,string_units,vector_cells",
                   run(programs["current"], "djot-copy-slices", env)),
        "lifetime": ("emacs,kind,allocated_units,held_sources,released_sources,"
                     "held_delta_bytes,released_delta_bytes",
                     run(programs["current"], "djot-copy-lifetime", env)),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs binary as in test/corpus/check.py")
    parser.add_argument("--repo", type=Path, default=matklad.CACHE,
                        help="local Git repository with the pinned matklad commit")
    parser.add_argument("--output", type=Path, required=True, help="new directory")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("choose a new output directory")
    if not args.repo.is_dir():
        parser.error("run test/corpus/matklad.py --fetch or specify --repo")
    manifest = json.loads(matklad.MANIFEST.read_bytes())
    with tempfile.TemporaryDirectory(prefix="djot-copy-") as tmp:
        root = Path(tmp)
        article = root / "sample.dj"
        blog = matklad.documents(args.repo, manifest)
        article.write_bytes(blog[ARTICLE].encode())
        (root / "blog.json").write_bytes(check.compact(list(blog.values())))
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article))
        results = measure(root, check.find_emacs(args.emacs), env)
    args.output.mkdir(parents=True)
    for label, (header, rows) in results.items():
        with (args.output / f"{label}.csv").open("x", encoding="ascii", newline="") as f:
            f.write(header + "\n")
            csv.writer(f, lineterminator="\n").writerows(rows)
    print(f"Saved results to {args.output}")


if __name__ == "__main__":
    main()
