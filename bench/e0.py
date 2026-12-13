# SPDX-License-Identifier: MIT
"""Run the E0 architecture experiment against a pinned Djot checkout."""

import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check
import matklad

BASE = "e7c91dc214d4f726adc18962a84665ac28944f4d"
ARTICLE = "content/posts/2020-09-20-why-not-rust.dj"
HEADER = ("emacs,shape,bytes,variant,round,phase,ms,gcs,gc_ms,"
          "conses,string_chars,vector_cells,refresh_chars,source_chars")


def cases(synthetic):
    if not synthetic:
        yield "intro", 0, "main"
        for variant in ("main", "events", "item", "bounded"):
            yield "article", 0, variant
    for size in (10, 100, 1024, 10240):
        yield "prose", size, "main"
        for variant in ("main", "item", "bounded"):
            yield "outside", size, variant
        for variant in ("main", "events", "item", "bounded"):
            yield "siblings", size, variant


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable as in test/corpus/check.py")
    parser.add_argument("--output", type=Path, required=True, help="new CSV file")
    parser.add_argument("--synthetic-only", action="store_true", help="omit blog samples")
    parser.add_argument("--repo", type=Path, default=matklad.CACHE,
                        help="repository with pinned blog revision")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("choose a new output path")
    if not args.synthetic_only and not args.repo.is_dir():
        parser.error("first run test/corpus/matklad.py --fetch or use --synthetic-only")
    command = [check.find_emacs(args.emacs), "-Q", "--batch", "-L", ".",
               "--eval", "(setq native-comp-jit-compilation nil)"]
    with tempfile.TemporaryDirectory(prefix="djot-e0-") as tmp:
        work = Path(tmp)
        env = os.environ.copy()
        if not args.synthetic_only:
            manifest = json.loads(matklad.MANIFEST.read_bytes())
            doc = matklad.documents(args.repo, manifest)[ARTICLE]
            article = work / "sample.dj"
            article.write_bytes(doc.encode())
            env["DJOT_E0_ARTICLE"] = str(article)
        sources = []
        for path in ("djot.el", "djot-incremental.el", "djot-mode.el",
                     "bench/bench-scaling.el"):
            name = Path(path).name
            (work / name).write_bytes(subprocess.check_output(
                ["git", "show", f"{BASE}:{path}"], cwd=ROOT))
            sources.append(name)
        driver = Path(__file__).with_name("bench-e0.el")
        (work / driver.name).write_bytes(driver.read_bytes())
        sources.append(driver.name)
        subprocess.run([*command, "--eval",
                        "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                        "-f", "batch-byte-compile", *sources], cwd=work, check=True)
        loads = [arg for name in sources for arg in ("-l", "./" + name + "c")]
        rows = []
        for shape, size, variant in cases(args.synthetic_only):
            print(f"{shape} {size} {variant}", flush=True)
            out = subprocess.check_output(
                [*command, *loads, "-f", "djot-e0-run", shape, str(size), variant],
                cwd=work, env=env)
            batch = list(csv.reader(out.decode("ascii").splitlines()))
            ranges, = [r for r in batch if r[0] == "ranges"]
            batch.remove(ranges)
            if (len(ranges) != 3 or not batch or
                    any(len(row) != 12 or row[1] != shape or row[3] != variant
                        for row in batch)):
                raise ValueError(f"Unexpected result for {shape} {size} {variant}")
            rows.extend(r + ranges[1:] for r in batch)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("x", encoding="ascii", newline="") as stream:
        stream.write(HEADER + "\n")
        csv.writer(stream, lineterminator="\n").writerows(rows)
    print(f"Saved {len(rows)} samples to {args.output}")


if __name__ == "__main__":
    main()
