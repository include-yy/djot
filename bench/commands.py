# SPDX-License-Identifier: MIT
"""Replay editing commands against a Git revision and the checkout."""

from collections import Counter

import copies
import repaint

BASE = "84c67d618c9ecd0615c8c4533d71a678ba8eee9f"
TRACE = ("emacs,case,stage,chars,result,rebuilds,reasons,structure,triggers,"
         "before,after,reads,paint,ticks,sha256")


def check_trace(rows):
    """Check coverage, undo pairs and equal-output controls, not speed."""
    outputs = {}
    stages = Counter()
    for row in rows:
        if len(row) != len(TRACE.split(",")):
            raise ValueError(f"Bad command trace: {row}")
        _, name, stage, _, kind, count, reasons, structure, triggers, *rest = row
        if (name, stage) in outputs or kind not in ("local", "structure", "full", "none"):
            raise ValueError(f"Unexpected command row: {row}")
        outputs[name, stage] = rest[-1]
        stages[stage] += 1
        if (int(count) != len(reasons.split()) or (kind == "full") != bool(int(count))
                or (kind == "structure" and not structure)
                or (kind != "none" and not triggers)):
            raise ValueError(f"Inconsistent refresh trace: {row}")
    if stages != {"edit": 72, "undo": 68, "1": 6, "2": 6, "3": 6, "4": 6,
                  "each-undo": 6, "burst": 3, "burst-undo": 3, "paste": 3, "paste-undo": 3}:
        raise ValueError(f"Incomplete scenarios: {stages}")
    for row in rows:
        name, stage, _, kind = row[1:5]
        if stage == "edit" and ((name, "undo") in outputs) != (kind != "none"):
            raise ValueError(f"Unexpected undo coverage: {row}")
    for group in (("upper-single", "up-two", "upper-tight"),
                  ("upper-bare", "upper-word"),
                  ("end-newpara", "end-newpara2", "end-newpara3"),
                  ("paste-replace", "replace")):
        if len({outputs[name, "edit"] for name in group}) != 1:
            raise ValueError(f"Different final texts: {group}")
    for site in ("eof", "lf", "between"):
        back = site + "-back"
        if not (outputs[site, "4"] == outputs[site, "burst"]
                == outputs[site, "paste"] == outputs[back, "each-undo"]
                and outputs[site, "each-undo"] == outputs[site, "burst-undo"]
                == outputs[site, "paste-undo"] == outputs[back, "4"]
                and all(outputs[site, str(i)] == outputs[back, str(4-i)]
                        for i in (1, 2, 3))):
            raise ValueError(f"Different paragraph endings: {site}")
    print(f"Checked {len(rows)} rows including undo and equal-output controls", flush=True)
    return outputs


def measure(root, emacs, env, baseline=BASE):
    drivers = ("bench/bench-e3.el", "bench/bench-structure.el", "bench/bench-commands.el")
    programs = {v: repaint.build(root / v, emacs, v, baseline, drivers)
                for v in ("base", "current")}
    probe, = copies.run(programs["current"], "djot-commands-counters", env)
    version, build, *counts = probe
    print(f"Emacs {version} build {build}, allocation probe: {counts}", flush=True)
    missing = [i for i, n in enumerate(counts) if int(n) < 1000]
    if missing:
        print("Inactive allocation counters will be marked NA.", flush=True)
    traces, article, dense, bursts, phases = {}, [], [], [], []
    for variant, program in programs.items():
        rows = copies.run(program, "djot-commands-run", env)
        rows += copies.run(program, "djot-commands-endings", env)
        rows += copies.run(program, "djot-commands-selections", env)
        rows += copies.run(program, "djot-commands-spans", env)
        outputs = check_trace(rows)
        if variant == "base":
            original = outputs
        elif outputs != original:
            raise ValueError("Replay texts differ from baseline")
        traces[variant] = rows
    # Store identical traces just once. Future optimizations may change them.
    if traces["base"] == traces["current"]:
        traces = {"both": traces["base"]}
    for turn, order in enumerate((programs, reversed(programs)), 1):
        for variant in order:
            print(f"Pass {turn}: {variant}", flush=True)
            for target, function, size in (
                    (article, "djot-commands-article", 2),
                    (dense, "djot-commands-time", 23),
                    (phases, "djot-commands-phases", 5),
                    (bursts, "djot-copy-burst", 2)):
                rows = copies.run(programs[variant], function, env)
                if len(rows) != size:
                    raise ValueError(f"Missing {function} measurements")
                if target is article or target is dense:
                    start = 7 if target is article else 5
                    for row in rows:
                        for i in missing:
                            row[start + i] = "NA"
                target.extend([variant, turn, *row] for row in rows)
    return {
        "counters": ("emacs,build,conses,string_units,vector_cells", [probe]),
        "trace": ("variant," + TRACE,
                  [[v, *row] for v, rows in traces.items() for row in rows]),
        "article": ("variant,pass,emacs,site,op,chars,point,rebuild,ms,conses,"
                    "string_units,vector_cells,reads", article),
        "dense": ("variant,pass,emacs,case,chars,rebuild,ms,conses,string_units,"
                  "vector_cells", dense),
        "phases": ("variant,pass,emacs,case,paragraph_ms,resize_ms,refresh_ms,paint_ms",
                   phases),
        "bursts": ("variant,pass,emacs,site,threshold,percentage,gcs,gc_ms,p50_ms,p95_ms",
                   bursts),
    }


if __name__ == "__main__":
    repaint.main(measure, __doc__, baseline=BASE)
