# SPDX-License-Identifier: MIT
"""Compare structural edits with the E5 snapshot and trace every read."""

import copies
import repaint

BASE = "a916001e4b2b03f2c1bc6dfe1c3b44747a520130"


def measure(root, emacs, env):
    drivers = ("bench/bench-e3.el", "bench/bench-structure.el")
    programs = {v: repaint.build(root / v, emacs, v, BASE, drivers)
                for v in ("base", "current")}
    edits, bursts = [], []
    for turn, order in enumerate((programs, reversed(programs)), 1):
        for variant in order:
            print(f"Pass {turn}: {variant}", flush=True)
            program = programs[variant]
            rows = copies.run(program, "djot-structure-run", env)
            if len(rows) != 17:
                raise ValueError("Incomplete edit matrix")
            for row in rows:
                site, op = row[1:3]
                local = (site in ("intro", "dense") and op in ("line", "type")
                         or (site, op) == ("body", "type"))
                if variant == "current":
                    local |= site in ("intro", "dense") or (site, op) == ("fence", "type")
                if int(row[5]) != int(not local):
                    raise ValueError(f"Unexpected rebuild for {variant}: {row}")
                edits.append([variant, turn, *row])
            for row in copies.run(program, "djot-copy-burst", env):
                bursts.append([variant, turn, *row])
    return {
        "edits": ("variant,pass,emacs,site,op,chars,point,rebuild,ms,conses,string_units,"
                  "vector_cells,reads", edits),
        "bursts": ("variant,pass,emacs,site,threshold,percentage,gcs,gc_ms,p50_ms,p95_ms",
                   bursts),
        "paired": ("emacs,round,variant,case,ms",
                   copies.run(programs["current"], "djot-copy-paired", env,
                              root / "base", root / "current")),
    }


if __name__ == "__main__":
    repaint.main(measure, __doc__)
