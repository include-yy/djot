# SPDX-License-Identifier: MIT
"""Compare direct container paragraphs with the E10 runtime."""

import commands
import copies
import repaint

BASE = "f94c0202e2dade868cb1c5eae15b0b853a741e03"


def measure(root, emacs, env):
    drivers = ("bench/bench-e3.el", "bench/bench-structure.el",
               "bench/bench-commands.el", "bench/bench-containers.el")
    programs = {v: repaint.build(root / v, emacs, v, BASE, drivers)
                for v in ("base", "current")}
    probe, = copies.run(programs["current"], "djot-commands-counters", env)
    missing = [i for i, n in enumerate(probe[2:]) if int(n) < 1000]
    if missing:
        print("Inactive allocation counters will be marked NA.", flush=True)
    traces, costs, article, bursts = [], [], [], []
    for variant, program in programs.items():
        rows = copies.run(program, "djot-containers-replay", env)
        outputs = {(r[1], r[2]): r[-1] for r in rows}
        if len(outputs) != 40:
            raise ValueError("Missing container edits or undo steps")
        if variant == "base":
            original = outputs
        elif original != outputs:
            raise ValueError("Container texts differ from baseline")
        traces.extend([variant, *row] for row in rows)
    for turn, order in enumerate((programs, reversed(programs)), 1):
        for variant in order:
            print(f"Pass {turn}: {variant}", flush=True)
            for target, function, size, start in (
                    (costs, "djot-containers-run", 22, 10),
                    (article, "djot-commands-article", 2, 7),
                    (bursts, "djot-copy-burst", 2, None)):
                rows = copies.run(programs[variant], function, env)
                if len(rows) != size:
                    raise ValueError(f"Missing {function} measurements")
                for row in rows:
                    if start is not None:
                        for i in missing:
                            row[start + i] = "NA"
                    if target is costs and row[4] != "first":
                        if not int(row[8]) or not int(row[6]):
                            raise ValueError(f"Missing paint or text read: {row}")
                    target.append([variant, turn, *row])
    return {
        "counters": ("emacs,build,conses,string_units,vector_cells", [probe]),
        "trace": ("variant," + commands.TRACE, traces),
        "costs": ("variant,pass,emacs,kind,units,chars,mode,rebuild,body,source,paint,"
                  "ms,conses,string_units,vector_cells", costs),
        "article": ("variant,pass,emacs,site,op,chars,point,rebuild,ms,conses,"
                    "string_units,vector_cells,reads", article),
        "bursts": ("variant,pass,emacs,site,threshold,percentage,gcs,gc_ms,p50_ms,p95_ms",
                   bursts),
        "paired": ("emacs,round,variant,case,ms",
                   copies.run(programs["current"], "djot-copy-paired", env,
                              root / "base", root / "current")),
    }


if __name__ == "__main__":
    repaint.main(measure, __doc__)
