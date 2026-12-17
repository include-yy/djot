# SPDX-License-Identifier: MIT
"""Summarize the standalone MPS list replay and its separate diagnostic log."""

import argparse
import csv
import json
import math
import os
from pathlib import Path
import re
import subprocess


def save(path, rows):
    with path.open("w", encoding="utf-8", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mps", required=True)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    env = {k: v for k, v in os.environ.items() if not k.startswith("EMACS_IGC_")}
    script = Path(__file__).with_name("bench-mps-pause.el").resolve()
    runs, slow, events = [], [], []
    for turn in range(5):
        diagnostic = turn == 4
        for slots in ((256, 1) if turn % 2 else (1, 256)):
            cmd = [args.mps, "-Q", "--batch", "-l", script]
            if diagnostic:
                cmd.extend(["--eval", "(setq garbage-collection-messages t)"])
            p = subprocess.run([*cmd, "-f", "djot-mps-pause", str(slots)], env=env,
                               capture_output=True, timeout=90, check=True)
            times = json.loads(p.stdout)
            if len(times) != 4096 or min(times) < 0:
                raise ValueError("Invalid timing series")
            order = sorted(times)
            label = dict(slots=slots, run=0 if diagnostic else turn + 1)
            if diagnostic:
                step = None
                for line in p.stderr.decode(errors="replace").splitlines():
                    if line.startswith("Step "):
                        step = int(line.split()[1])
                    elif step is not None and "GC start:" in line:
                        events.append(dict(slots=slots, step=step, us=times[step],
                                           reason=line.split("GC start: ", 1)[1]))
                    elif step is not None and re.search(r"GC end: condemned:", line):
                        events.append(dict(slots=slots, step=step, us=times[step], reason="end"))
            slow.extend(dict(**label, step=i, us=t) for i, t in enumerate(times) if t > 8000)
            stats = {k: order[math.ceil(q * len(order)) - 1] for k, q in
                     (("p50", .50), ("p99", .99), ("p999", .999))}
            runs.append(dict(**label, **stats, max_us=max(order), worst_step=times.index(max(order)),
                             over_8ms=sum(t > 8000 for t in times),
                             over_16ms=sum(t > 16000 for t in times), total_us=sum(times)))
            print(label, max(times), flush=True)
    save(args.output / "pause.csv", runs)
    if slow:
        save(args.output / "pause-slow.csv", slow)
    if events:
        save(args.output / "pause-events.csv", events)


if __name__ == "__main__":
    main()
