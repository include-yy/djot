# SPDX-License-Identifier: MIT
"""Compare immediate and deferred block indexing after a Djot preview."""

import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import tempfile

import copies

BASE = "3de07116cc8dedceac615cc63ead7bb47604ac65"

# Instrument the frozen baseline only.  Reuse the normal batch indexer,
# reconstructing line starts from the buffer without parsing the text.
DEFERRED = r"""
(defun djot-query--finish ()
  (let* ((ctx djot--edit-context)
         (lines (djot--ctx-lines ctx))
         (parser (djot--make-parser lines ctx))
         (starts (make-vector (1+ (length lines)) (point-max)))
         (first 0) (i 0) blocks)
    (save-excursion
      (goto-char (point-min))
      (dotimes (j (length lines))
        (aset starts j (point))
        (search-forward "\n" nil 'move)))
    (while (< i (length djot-query--plan))
      (let* ((end (aref djot-query--plan i))
             (row (aref djot-query--plan (1+ i)))
             (items (and (vectorp row) (aref row 1))))
        (aset parser 3 end)
        (aset parser 1 (list (if items (aref row 0) row)))
        (setq blocks (djot--edit-index-batch parser starts first blocks))
        (when items (setcar blocks (vconcat (car blocks) (list items))))
        (setq first end i (+ i 2))))
    (setq djot--edit-blocks (vconcat (nreverse blocks))
          djot-query--plan nil)))

(defun djot--edit-rebuild (&optional index-blocks)
  (if (and index-blocks djot-query--plan
           (eq djot--edit-owner (current-buffer))
           (eq djot--edit-tick (buffer-chars-modified-tick)))
      (djot-query--finish)
    (djot-query--rebuild index-blocks)))

(defun djot-query--rebuild (&optional index-blocks)
"""


def deferred(source):
    changes = [
        ("(defun djot--edit-rebuild (&optional index-blocks)\n", DEFERRED),
        ("records groups ranges blocks\n", "records groups ranges blocks plan\n"),
        ("(when index-blocks\n          (setq blocks",
         """(unless index-blocks
          (push (aref parser 3) plan)
          (push (car (aref parser 1)) plan))
        (when index-blocks
          (setq blocks"""),
        ("(when block\n              (push (vector", "(progn\n              (push (vector"),
        ("(when index-blocks\n                    (setcar blocks",
         """(unless index-blocks
                    (setcar plan (vector (car plan) (nth 2 parts))))
                  (when index-blocks
                    (setcar blocks"""),
        ("(setq djot--edit-owner (current-buffer)",
         """(setq djot-query--plan (unless index-blocks (vconcat (nreverse plan))))
      (setq djot--edit-owner (current-buffer)"""),
        ("(defvar-local djot--edit-blocks nil)",
         "(defvar-local djot-query--plan nil)\n(defvar-local djot--edit-blocks nil)"),
        ("(setq djot--edit-damage nil djot--edit-blocks nil",
         "(setq djot-query--plan nil djot--edit-damage nil djot--edit-blocks nil"),
        ("(setq djot--edit-pending nil djot--edit-result nil)",
         "(setq djot-query--plan nil djot--edit-pending nil djot--edit-result nil)"),
    ]
    for old, new in changes:
        if source.count(old) != 1:
            raise ValueError(f"Unexpected baseline for {old}")
        source = source.replace(old, new)
    return source


def build(work, emacs, variant):
    work.mkdir()
    files = []
    for path in (*copies.LIBS, "bench/bench-copies.el", "bench/bench-first-query.el"):
        if variant != "current" and path in copies.LIBS:
            data = subprocess.check_output(["git", "show", f"{BASE}:{path}"], cwd=copies.ROOT)
            if variant == "deferred" and path == "djot-incremental.el":
                data = deferred(data.decode()).encode()
        else:
            data = (copies.ROOT / path).read_bytes()
        files.append(Path(path).name)
        (work / files[-1]).write_bytes(data)
    cmd = [emacs, "-Q", "--batch", "-L", ".", "--eval",
           "(setq native-comp-jit-compilation nil)"]
    subprocess.run([*cmd, "--eval",
                    "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                    "-f", "batch-byte-compile", *files], cwd=work, check=True)
    return work, [*cmd, *(arg for name in files for arg in ("-l", "./" + name + "c"))]


def measure(root, emacs, env):
    programs = {v: build(root / v, emacs, v) for v in ("base", "deferred", "current")}
    queries, bursts = [], []
    for turn, order in enumerate((programs, reversed(programs)), 1):
        for variant in order:
            print(f"Pass {turn}: {variant}", flush=True)
            program = programs[variant]
            rows = copies.run(program, "djot-query-run", env)
            if len(rows) != 19:
                raise ValueError("Missing measurements")
            for row in rows:
                op = row[2]
                full, source, local, slots, keys = map(int, row[7:])
                expected = 0 if op == "pull" else 1
                # Only the intro splits into two independently editable runs.
                # Dense would start the second paragraph with "*this*".
                if ((op == "split-path" and (variant != "current" or row[1] != "intro"))
                        or (op == "edit-path" and variant != "current")
                        or (variant == "base" and op in ("preview-path", "preview-paint"))):
                    expected = 2
                reads = int(op not in ("preview", "pull"))
                # E6 first tries the old paragraph, then reads the two halves.
                attempts = int(op == "edit-path")
                if op == "split-path" and row[1] != "body":
                    attempts = 3
                indexed = op != "pull" and (op != "preview" or variant != "base")
                if (full != expected or source != reads or keys != reads
                        or local != (attempts if variant == "current" else 0)
                        or bool(slots) != indexed):
                    raise ValueError(f"Unexpected reads for {variant}: {row}")
                queries.append([variant, turn, *row])
            for row in copies.run(program, "djot-copy-burst", env):
                bursts.append([variant, turn, *row])
    return {
        "queries": ("variant,pass,emacs,site,op,ms,conses,string_units,vector_cells,"
                    "full,source,paragraph,block_slots,keys", queries),
        "bursts": ("variant,pass,emacs,site,threshold,percentage,gcs,gc_ms,p50_ms,p95_ms",
                   bursts),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs")
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.output.exists():
        parser.error("choose a new output directory")
    manifest = json.loads(copies.matklad.MANIFEST.read_bytes())
    articles = copies.matklad.documents(args.repo, manifest)
    with tempfile.TemporaryDirectory(prefix="djot-query-") as tmp:
        root = Path(tmp)
        article = root / "sample.dj"
        article.write_bytes(articles[copies.ARTICLE].encode())
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article))
        results = measure(root, copies.check.find_emacs(args.emacs), env)
    args.output.mkdir(parents=True)
    for name, (header, rows) in results.items():
        with (args.output / f"{name}.csv").open("x", encoding="ascii", newline="") as f:
            f.write(header + "\n")
            csv.writer(f, lineterminator="\n").writerows(rows)


if __name__ == "__main__":
    main()
