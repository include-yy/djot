# SPDX-License-Identifier: MIT
"""Compare definition paragraph repainting with the E3 runtime."""

import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import tempfile

import copies

BASE = "31930951b319e0f6d8fa9e33761d4c2862a842e0"


def build(work, emacs, variant, revision=BASE, drivers=("bench/bench-repaint.el",)):
    work.mkdir()
    sources = []
    for path in (*copies.LIBS, "bench/bench-copies.el", "test/djot-mode-tests.el", *drivers):
        name = Path(path).name
        if variant == "base" and path not in drivers:
            data = subprocess.check_output(["git", "show", f"{revision}:{path}"], cwd=copies.ROOT)
        else:
            data = (copies.ROOT / path).read_bytes()
        (work / name).write_bytes(data)
        sources.append(name)
    cmd = [emacs, "-Q", "--batch", "-L", ".", "--eval",
           "(setq native-comp-jit-compilation nil)"]
    subprocess.run([*cmd, "--eval",
                    "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                    "-f", "batch-byte-compile", *sources], cwd=work, check=True)
    return work, [*cmd, *(arg for name in sources for arg in ("-l", "./" + name + "c"))]


def measure(root, emacs, env):
    programs = {v: build(root / v, emacs, v) for v in ("base", "current")}
    traces, bursts = [], []
    for turn, order in enumerate((programs, reversed(programs)), 1):
        for variant in order:
            print(f"Pass {turn}: {variant}", flush=True)
            program = programs[variant]
            rows = copies.run(program, "djot-repaint-run", env)
            if len(rows) != 42:
                raise ValueError("Incomplete repaint measurements")
            for row in rows:
                _, count, site, _, phase, notified, painted, *_ = row
                if not int(notified) or (int(painted) == 0) != (phase == "index"):
                    raise ValueError(f"Missing trace for {variant}: {row}")
                if variant == "current" and int(count) and phase != "index":
                    if int(painted) > 40 or int(notified) > 40:
                        raise ValueError(f"Painted beyond {site} paragraph: {row}")
                traces.append([variant, turn, *row])
            for row in copies.run(program, "djot-copy-burst", env):
                bursts.append([variant, turn, *row])
    return {
        "repaint": ("variant,pass,emacs,paragraphs,site,chars,phase,notified,painted,"
                    "ms,conses,string_units,vector_cells", traces),
        "bursts": ("variant,pass,emacs,site,threshold,percentage,gcs,gc_ms,p50_ms,p95_ms",
                   bursts),
    }


def main(run=measure, description=__doc__, *, baseline=None, with_articles=False):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--emacs")
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    if baseline is not None:
        parser.add_argument("--baseline", default=baseline,
                            help=f"Git revision for comparison (default: {baseline[:7]})")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("choose a new output directory")
    manifest = json.loads(copies.matklad.MANIFEST.read_bytes())
    articles = copies.matklad.documents(args.repo, manifest)
    with tempfile.TemporaryDirectory(prefix="djot-repaint-") as tmp:
        root = Path(tmp)
        article = root / "sample.dj"
        article.write_bytes(articles[copies.ARTICLE].encode())
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article))
        options = {} if baseline is None else {"baseline": args.baseline}
        if with_articles:
            options["articles"] = articles
        results = run(root, copies.check.find_emacs(args.emacs), env, **options)
    args.output.mkdir(parents=True)
    for name, (header, rows) in results.items():
        with (args.output / f"{name}.csv").open("x", encoding="ascii", newline="") as f:
            f.write(header + "\n")
            csv.writer(f, lineterminator="\n").writerows(rows)


if __name__ == "__main__":
    main()
