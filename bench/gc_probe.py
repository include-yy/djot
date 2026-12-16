# SPDX-License-Identifier: MIT
"""Calibrate the GC counters, then measure how MPS diagnostics perturb edits."""

import argparse
import json
import os
from pathlib import Path
import re
from statistics import median
import tempfile

import copies
import gc_study as gc


N = 4096
COUNTERS = ("conses", "floats", "vector_cells", "symbols", "string_chars",
            "intervals", "strings")
TYPES = ("IGC_OBJ_CONS", "IGC_OBJ_FLOAT", "PVEC_NORMAL_VECTOR", "IGC_OBJ_SYMBOL",
         "IGC_OBJ_STRING_DATA", "IGC_OBJ_INTERVAL", "IGC_OBJ_STRING",
         "committed", "spare-committed", "reserved", "pause-time")
STEPS = gc.WORK["edit"]
INTERVAL = 400
PROFILES = (("off", 0, False), ("log", 0, True),
            ("snapshot", INTERVAL, False), ("both", INTERVAL, True))


def messages(log):
    """Keep starts and ends independent, even at the two window boundaries."""
    events = []
    phase = "edit"
    for line in log.splitlines():
        if line.startswith("Phase "):
            phase = line.split()[1]
        elif "GC start:" in line or "GC end:" in line:
            event = dict(phase=phase, reason=None, condemned=None, live=None,
                         not_condemned=None)
            if "GC start:" in line:
                event["reason"] = line.split("GC start: ", 1)[1]
            else:
                sizes = re.findall(r"(\w+): (\d+)", line)
                if [k for k, _ in sizes] != ["condemned", "live", "not_condemned"]:
                    raise ValueError(line)
                event.update((k, int(v)) for k, v in sizes)
            events.append(event)
    return events


def calibrate(root, programs, env, order, turn, tables):
    for key, n in order:
        label = dict(run=turn, collector=key, groups=n)
        result, log = gc.invoke(root, [*programs[key], "-f", "djot-gc-probe", str(n)], env)
        counts = dict(zip(COUNTERS, result["delta"], strict=True))
        tables["counters"].append(dict(**label, **counts))
        for event in messages(log):
            tables["messages"].append(dict(run=turn, case=f"{key}-{n}", **event))
        for phase in result["phases"]:
            entries = {name: row for name, *row in phase.pop("rows")}
            phase["ms"] = round(phase["ms"], 6)
            phase["raw_gc_ms"] = round(phase["raw_gc_ms"], 6)
            tables["requests"].append(dict(**label, **phase))
            if entries:
                for name in TYPES:
                    count, size, largest = entries[name]
                    tables["objects"].append(dict(run=turn, groups=n, phase=phase["name"],
                                                  type=name, count=count, value=size,
                                                  largest=largest))
    base, held = sorted((row for row in tables["counters"]
                         if row["run"] == turn and row["collector"] == "classic"),
                        key=lambda r: r["groups"])
    if [held[k] - base[k] for k in COUNTERS] != [3 * N, N, 3 * N, N, 8 * N, 2 * N, N]:
        raise ValueError("Recheck the classic allocation control for this Emacs build")


def arena(root, cmd, env, n, turn, tables):
    """Keep numeric fields only.  Raw arena descriptions contain addresses."""
    data, log = gc.invoke(root, [*cmd, "-f", "djot-gc-probe-arena", str(n)], env)
    report = "\n".join(data["reports"]) + "\n" + log
    rows = [dict(run=turn, conses=n, phase=phase, full_ms=None)
            for phase in ("before", "held", "after")]
    rows[-1]["full_ms"] = round(data["ms"], 6)
    for key in ("fillMutatorSize", "emptyMutatorSize", "allocMutatorSize",
                "tracedWork", "tracedTime", "droppedMessages"):
        values = re.findall(rf"^\s*{key} (\S+)", report, re.MULTILINE)
        for row, value in zip(rows, values, strict=True):
            row[key] = float(value) if key.startswith("traced") else int(value)
    tables["arena"].extend(rows)


def replay(root, cmd, env, info, profile, turn, tables):
    name, interval, log_enabled = profile
    policy = "messages" if log_enabled else "default"
    data, log = gc.invoke(root, [*cmd, "--eval", f"(setq djot-gc-probe-interval {interval})",
                                "-f", "djot-gc-run", "edit", str(STEPS), policy], env)
    samples = data.pop("snapshots")
    digest = data.pop("sha256")
    if len(samples) != (STEPS // interval if interval else 0) or len(data["times"]) != STEPS:
        raise ValueError("Incorrect probe sample count")
    events = messages(log)
    if events and not log_enabled:
        raise ValueError("Unexpected MPS log")
    for event in events:
        tables["messages"].append(dict(run=turn, case=name, **event))
    row = gc.summarize(data, info)
    row["window_ms"] = round(row["window_ms"], 4)
    row.update(ops_per_s=round(1000 * STEPS / row["total_ms"], 2),
               starts=sum(e["reason"] is not None for e in events) if log_enabled else None,
               ends=sum(e["live"] is not None for e in events) if log_enabled else None,
               samples=len(samples), sampling_ms=round(sum(samples), 4),
               sample_median_ms=round(median(samples), 4) if samples else None,
               sample_max_ms=round(max(samples), 4) if samples else None)
    tables["edits"].append(dict(run=turn, profile=name, **row))
    return digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True)
    parser.add_argument("--mps", required=True)
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    manifest = json.loads(copies.matklad.MANIFEST.read_bytes())
    docs = copies.matklad.documents(args.repo, manifest)
    tables = {k: [] for k in ("counters", "requests", "messages", "objects", "arena", "edits")}
    with tempfile.TemporaryDirectory(prefix="djot-probe-") as tmp:
        root = Path(tmp)
        article = root / "why.dj"
        article.write_bytes(docs[copies.ARTICLE].encode())
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article))
        programs, config = gc.prepare(root, copies.check.find_emacs(args.classic),
                                      copies.check.find_emacs(args.mps), env,
                                      (*gc.SOURCES, "bench/bench-gc-probe.el"))
        controls = [(key, n) for key in programs for n in (0, N)]
        cmd = [*programs["classic"], "-f", "djot-gc-run", "edit", "40", "control"]
        ms, first, gcs, elapsed = gc.invoke(root, cmd, env)[0]
        if first or gcs or elapsed:
            raise ValueError("GC during the 64 MiB edit control")
        print(f"40 edits in {ms:.4f} ms without GC", flush=True)
        digests = set()
        # Each profile occupies every position once, with balanced predecessors.
        for turn in range(4):
            print(f"Round {turn + 1}/4", flush=True)
            order = [(x + turn) % 4 for x in (0, 1, 3, 2)]
            calibrate(root, programs, env, [controls[x] for x in order], turn + 1, tables)
            for x in order:
                arena(root, programs["mps"], env, (0, 32, N, 65536)[x], turn + 1, tables)
            for x in order:
                digest = replay(root, programs["mps"], env, config["mps"],
                                PROFILES[x], turn + 1, tables)
                digests.add(digest)
            for key, rows in tables.items():
                gc.save(args.output / f"{key}.csv", rows)
        if len(digests) != 1:
            raise ValueError("Changed HTML across runs")
        config["sha256"] = digests.pop()
        (args.output / "builds.json").write_bytes((json.dumps(config, indent=2) + "\n").encode())


if __name__ == "__main__":
    main()
