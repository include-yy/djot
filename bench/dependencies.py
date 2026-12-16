# SPDX-License-Identifier: MIT
"""Trace nonlocal edits and measure a restricted reverse link index."""

import commands
import copies
import repaint

BASE = "028ce5b5f86145fb8fa572056c60cef206002faa"
COST = "emacs,kind,chars,op,indexed,keys,edges,capacity,ms,conses,string_units,vector_cells"


def measure(root, emacs, env, *, articles):
    drivers = ("bench/bench-e3.el", "bench/bench-structure.el",
               "bench/bench-commands.el", "bench/bench-dependencies.el")
    programs = {v: repaint.build(root / v, emacs, v, BASE, drivers)
                for v in ("base", "current")}
    probe, = copies.run(programs["current"], "djot-commands-counters", env)
    missing = [i for i, n in enumerate(probe[2:]) if int(n) < 1000]
    if missing:
        print("Inactive allocation counters will be marked NA.", flush=True)

    inputs = root / "blog.json"
    inputs.write_bytes(copies.check.compact(list(articles.values())))
    survey = copies.run(programs["current"], "djot-deps-survey", env, inputs)
    if len(survey) != len(articles):
        raise ValueError("Incomplete article survey")

    traces, article, notes, graph, bursts = [], [], [], [], []
    for variant, program in programs.items():
        rows = copies.run(program, "djot-deps-replay", env)
        outputs = {(r[1], r[2]): r[-1] for r in rows}
        if len(outputs) != 36:
            raise ValueError("Missing dependency edits or undo steps")
        if variant == "base":
            original = outputs
        elif outputs != original:
            raise ValueError("Edited documents differ from baseline")
        traces.extend([variant, *row] for row in rows)
    for turn, order in enumerate((programs, reversed(programs)), 1):
        for variant in order:
            print(f"Pass {turn}: {variant}", flush=True)
            for target, function, size, start in (
                    (article, "djot-commands-article", 2, 7),
                    (notes, "djot-deps-notes", 3, 9),
                    (graph, "djot-deps-graph", 28, 9),
                    (bursts, "djot-copy-burst", 2, None)):
                if target is graph and variant != "current":
                    continue
                rows = copies.run(programs[variant], function, env)
                if len(rows) != size:
                    raise ValueError(f"Missing {function} measurements")
                for row in rows:
                    if start is not None:
                        for i in missing:
                            row[start + i] = "NA"
                    target.append([variant, turn, *row])
    return {
        "counters": ("emacs,build,conses,string_units,vector_cells", [probe]),
        "survey": ("document,chars,explicit_keys,references,explicit_uses,max_uses,"
                   "late_aliases,note_mentions,note_keys", survey),
        "trace": ("variant," + commands.TRACE, traces),
        "notes": ("variant,pass," + COST, notes),
        "graph": ("variant,pass," + COST, graph),
        "article": ("variant,pass,emacs,site,op,chars,point,rebuild,ms,conses,"
                    "string_units,vector_cells,reads", article),
        "bursts": ("variant,pass,emacs,site,threshold,percentage,gcs,gc_ms,p50_ms,p95_ms",
                   bursts),
    }


if __name__ == "__main__":
    repaint.main(measure, __doc__, with_articles=True)
