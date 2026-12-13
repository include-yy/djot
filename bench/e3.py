# SPDX-License-Identifier: MIT
"""Compare shared reads with the E2 baseline in isolated batch processes."""

import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import tempfile

import copies

BASE = "052ec6d41f20931ef9cfe070354506a0210da6b1"
TESTS = ("test/djot-tests.el", "test/djot-mode-tests.el")
EXPERIMENT = ("bench/e3-prototype.el", "bench/bench-e3.el")


def build(work, emacs, current=False):
    work.mkdir()
    files = []
    for path in (*copies.LIBS, "bench/bench-copies.el", *EXPERIMENT, *TESTS):
        name = Path(path).name
        data = ((copies.ROOT / path).read_bytes() if current or path in EXPERIMENT else
                subprocess.check_output(["git", "show", f"{BASE}:{path}"], cwd=copies.ROOT))
        (work / name).write_bytes(data)
        files.append(name)
    cmd = [emacs, "-Q", "--batch", "-L", ".", "--eval",
           "(setq native-comp-jit-compilation nil)"]
    subprocess.run([*cmd, "--eval",
                    "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                    "-f", "batch-byte-compile", *files], cwd=work, check=True)
    libs = files[:-len(TESTS)]
    return [*cmd, *(arg for name in libs for arg in ("-l", "./" + name + "c"))]


def measure(work, emacs, env, prototype):
    base_dir = work / "base"
    cmd = build(base_dir, emacs)
    programs = {"base": (base_dir, cmd)}
    if prototype:
        programs["reuse"] = (base_dir, [*cmd, "-f", "djot-e3-enable"])
    else:
        current = work / "current"
        programs["reuse"] = (current, build(current, emacs, True))
    directory, runner = programs["reuse"]
    subprocess.run([*runner, "-f", "djot-e3-verify", work / "blog.json",
                    "-l", "./djot-tests.elc", "-l", "./djot-mode-tests.elc",
                    "-f", "djot-test-source-edits", "-f", "djot-mode-test-font-lock-replay"],
                   env=env, cwd=directory, check=True)
    trace = {}
    results, bursts = [], []
    for variant, program in programs.items():
        for row in copies.run(program, "djot-e3-run", env, "trace"):
            trace[(variant, *row[:4])] = row[4:]
    if len(trace) != 38:
        raise ValueError("Incomplete read counts")
    for key, sample in trace.items():
        if key[0] != "reuse":
            continue
        base = trace[("base", *key[1:])]
        op = key[3]
        expected = {"edit": 1, "path-first": 1, "burst": 10}.get(op, 0)
        # E5 builds the block index with the first preview.
        fewer = int(not prototype and op == "preview-path")
        if (int(sample[0]) + fewer != int(base[0]) or sample[1] != base[1]
                or sample[-3:] != base[-3:]
                or int(sample[6]) != expected
                or int(sample[2]) + expected != int(base[2])):
            raise ValueError(f"Unexpected reuse or cache shape: {key}, {base}, {sample}")
    counts = {k[3]: int(v[-3]) for k, v in trace.items() if k[0] == "reuse"}
    if counts["preview"] or counts["edit-only"] or not 0 < counts["first"] < counts["scroll"]:
        raise ValueError(f"Unexpected eager cache population: {counts}")
    for turn, order in enumerate((programs, reversed(programs)), 1):
        for variant in order:
            print(f"Pass {turn}: {variant}", flush=True)
            program = programs[variant]
            for row in copies.run(program, "djot-e3-run", env, "time"):
                counts = trace[(variant, *row[:4])]
                results.append([variant, turn, *row, *counts])
            for row in copies.run(program, "djot-copy-burst", env):
                bursts.append([variant, turn, *row])
    tables = {
        "reads": ("variant,pass,emacs,site,op,chars,conses,string_units,vector_cells,ms,"
                  "full,paragraph,source,full_chars,paragraph_chars,source_chars,reused,"
                  "keys,rows,slots", results),
        "bursts": ("variant,pass,emacs,site,threshold,percentage,gcs,gc_ms,p50_ms,p95_ms",
                   bursts),
    }
    if not prototype:
        rows = [[name, *row] for name, program in programs.items()
                for row in copies.run(program, "djot-e3-long", env)]
        tables["long"] = ("variant,emacs,paragraphs,site,chars,conses,string_units,"
                          "vector_cells,ms", rows)
    return tables


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs")
    parser.add_argument("--prototype", action="store_true",
                        help="replay the isolated advice prototype instead of the checkout")
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.output.exists():
        parser.error("choose a new output directory")
    manifest = json.loads(copies.matklad.MANIFEST.read_bytes())
    articles = copies.matklad.documents(args.repo, manifest)
    with tempfile.TemporaryDirectory(prefix="djot-e3-") as tmp:
        work = Path(tmp)
        article = work / "sample.dj"
        article.write_bytes(articles[copies.ARTICLE].encode())
        (work / "blog.json").write_bytes(copies.check.compact(list(articles.values())))
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article))
        results = measure(work, copies.check.find_emacs(args.emacs), env, args.prototype)
    args.output.mkdir(parents=True)
    for name, (header, rows) in results.items():
        with (args.output / f"{name}.csv").open("x", encoding="ascii", newline="") as f:
            f.write(header + "\n")
            csv.writer(f, lineterminator="\n").writerows(rows)


if __name__ == "__main__":
    main()
