# SPDX-License-Identifier: MIT
"""Measure allocation, reads and generation survival on the MPS Windows build."""

import argparse
import json
import math
import os
from pathlib import Path
import re
import subprocess
import tempfile

import copies
import gc_probe
import gc_space
import gc_study as gc


LAYOUT = {
    "cons": {"IGC_OBJ_CONS": 24},
    "string": {"IGC_OBJ_STRING": 40, "IGC_OBJ_STRING_DATA": 24},
    "vector": {"PVEC_NORMAL_VECTOR": 48},
    "hash": {"PVEC_HASH_TABLE": 88, "IGC_OBJ_PAIR_VECTOR": 80, "IGC_OBJ_STRING_DATA": 88},
}
KEEP = {"drop": 0, "keep16": 16, "churn": 16, "keep4": 4}
CHAINS = {"default": (16000,), "larger": (32000,), "two": (16000, 32000)}
BATCH_BYTES = 48 * 1024
SOURCES = (*gc.SOURCES, "bench/bench-gc-space.el", "bench/bench-gc-gen.el")


def calibrate(root, cmd, env):
    """Subtract a matching empty process for each constructor."""
    rows = []
    for kind, layout in LAYOUT.items():
        def retained(n):
            result, _ = gc.invoke(root, [*cmd, "-f", "djot-gen-calibrate", kind, str(n)], env)
            return {key: size for key, _, size, _ in result}
        a, b = retained(0), retained(4096)
        for name, size in layout.items():
            delta = b[name] - a[name]
            if delta != 4096 * size:
                raise ValueError(f"Recheck {kind} layout: {name} grew by {delta}")
            rows.append(dict(kind=kind, component=name, objects=4096, delta=delta, unit=size))
    return rows


def field(text, key):
    return int(re.search(rf"^ *{key} +(\d+)", text, re.M)[1])


def generation(report, chain="default"):
    """Read Emacs's chain. The built-in MPS chain also appears in the dump."""
    matches = [g for g in re.findall(r"GenDesc \w+ \{(.*?)\} GenDesc", report, re.S)
               if "PoolGen " in g]
    if [field(g, "capacity") for g in matches] != [n * 1024 for n in CHAINS[chain]]:
        raise ValueError(f"Missing or unexpected MPS generation chain: {chain}")
    gen = matches[0]
    # PoolGen is printed twice for generation 0, inside AMC and its chain.
    # Match by identity within this report, never across moving heaps.
    pools = re.findall(r"amcGen \w+ \{.*?PoolGen (\w+) \{(.*?)\} PoolGen", report, re.S)
    young = set(re.findall(r"PoolGen (\w+) \{", "\n".join(matches)))
    sizes = [0, 0]
    for ident, pool in pools:
        sizes[int(ident not in young)] += field(pool, "totalSize")
    if not all(sizes) or len(pools) != 4 * (1 + len(matches)):
        raise ValueError("Missing AMC generation totals")
    return dict(epoch=field(report, "epoch *="), allocated=field(report, "allocMutatorSize"),
                young=sizes[0], top=sizes[1], active=int("1" in re.search(
                    r"activeTraces +([01]+)", gen)[1]),
                condemned=field(gen, "condemned"), forwarded=field(gen, "forwarded"),
                pinned=field(gen, "preservedInPlace"))


def traces(log, label, steps, interval):
    """Keep only completed, cross-checked generation-0 records."""
    reports = log.split("VMArena ")[1:]
    if len(reports) != 1 + math.ceil(steps / interval):
        raise ValueError("Unexpected number of arena reports")
    rows, reasons = [], []
    for index, report in enumerate(reports[1:], 1):
        ends = []
        for event in gc_probe.messages(reports[index - 1]):
            if event["reason"] is not None:
                reasons.append(event["reason"])
            else:
                ends.append((reasons.pop(0), event))
        if not ends:
            continue
        state = generation(report)
        minor = sum("minor collection" in reason for reason, _ in ends)
        match = (len(ends) == minor == 1 and not state["active"]
                 and ends[0][1]["condemned"] == state["condemned"]
                 and ends[0][1]["live"] == state["forwarded"] + state["pinned"])
        rows.append(dict(**label, step=min(index * interval, steps), ends=len(ends),
                         minor=minor, live=sum(e["live"] for _, e in ends),
                         forwarded=state["forwarded"] if match else None,
                         pinned=state["pinned"] if match else None,
                         top=state["top"], epoch=state["epoch"]))
    return rows


def run(root, cmd, env, label, batch, steps, interval, tables):
    kind, policy = label["kind"], label["policy"]
    data, log = gc.invoke(root, [*cmd, "-f", "djot-gen-run", kind, policy,
                                str(batch), str(steps), str(interval)], env)
    reports = log.split("VMArena ")[1:]
    chain = label.get("chain", "default")
    before, after = generation(reports[0], chain), generation(reports[-1], chain)
    n = steps * batch
    if len(data["times"]) != steps:
        raise ValueError("Incorrect step count")
    if policy in KEEP:
        expected = n // KEEP[policy] if KEEP[policy] else 0
        if before["pinned"] >= n // 4 * 8:
            raise ValueError("Preallocated holder may be pinned in generation 0")
    elif policy == "read":
        expected = batch
        if data["checksum"] != n * 42:
            raise ValueError("Read checksum mismatch")
    else:
        expected = 50 if policy == "rolling" else 0
    if expected != data["held"]:
        raise ValueError(f"Expected {expected} roots, got {data['held']}")
    stats = dict(**label, batch=batch, steps=steps, held=expected, checksum=data["checksum"],
                 wall_ms=round(data["wall_ms"], 4), rss_kib=data["rss_kib"],
                 private_kib=data["private_kib"],
                 alloc_estimate=after["allocated"] - before["allocated"],
                 epochs=after["epoch"] - before["epoch"], young_start=before["young"],
                 young_end=after["young"], top_start=before["top"], top_end=after["top"],
                 busy_end=after["active"])
    if interval:
        events = gc_probe.messages(log)
        rows = traces(log, label, steps, interval)
        tables["traces"].extend(rows)
        checked = [r for r in rows if r["forwarded"] is not None]
        complete = len(checked) == sum(r["minor"] for r in rows)
        stats.update(starts=sum(e["reason"] is not None for e in events),
                     minor=log.count("start a minor collection"),
                     ends=sum(r["ends"] for r in rows),
                     matched=len(checked),
                     forwarded=sum(r["forwarded"] for r in checked) if complete else None,
                     pinned=sum(r["pinned"] for r in checked) if complete else None)
        tables["diagnostics"].append(stats)
    else:
        times = data["times"]
        for i, ms in enumerate(times):
            if ms > 8:
                tables["slow"].append(dict(**label, step=i, ms=round(ms, 6)))
        values = sorted(times)
        for key, q in (("p50", .50), ("p99", .99), ("p999", .999), ("max_ms", 1)):
            stats[key] = round(values[math.ceil(steps * q) - 1], 6)
        stats.update(over_8ms=sum(t > 8 for t in times), over_16ms=sum(t > 16 for t in times),
                     total_ms=round(sum(times), 4), items_per_s=round(1000 * n / sum(times)))
        tables["runs"].append(stats)


def chain_env(env, name):
    if name == "default":
        return env
    return dict(env, EMACS_IGC_GENS=" ".join(f"{n} 0.5" for n in CHAINS[name]))


def lifetimes(root, cmd, env, output, articles):
    """Repeat M4 with one extra generation, verifying each worker's layout."""
    sizes = []
    for i, article in enumerate(articles):
        sizes.append((root / f"{i}.dj").write_bytes(article.encode()))
    results = []
    for turn in range(3):
        for name in (("default", "two") if turn % 2 == 0 else ("two", "default")):
            print(turn + 1, name, flush=True)

            def inspect(rows, log):
                reports = log.decode(errors="replace").split("VMArena ")[1:]
                for row, report in zip(rows, reports, strict=True):
                    if row["phase"] in ("base", "closed", "final-gc"):
                        state = generation(report, name)
                        row.update(young=state["young"], top=state["top"],
                                   active=state["active"], epoch=state["epoch"])

            rows = gc_space.measure(root, cmd, chain_env(env, name), "mps", "natural",
                                    24, sizes, inspect_arena=inspect)
            results.extend(dict(run=turn + 1, chain=name, **r) for r in rows if "top" in r)
            gc.save(output / "lifetimes.csv", results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True)
    parser.add_argument("--mps", required=True)
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--smoke", action="store_true")
    mode.add_argument("--diagnostics", action="store_true",
                      help="run just the separate generation replay")
    mode.add_argument("--chains", action="store_true",
                      help="compare generation capacities only for index lifetimes")
    mode.add_argument("--lifetimes", action="store_true",
                      help="replicate the M4 long run with an extra generation")
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("This probe expects Windows arena reports on stderr")
    args.output.mkdir(parents=True, exist_ok=False)
    docs = copies.matklad.documents(args.repo, json.loads(copies.matklad.MANIFEST.read_bytes()))
    articles = [s for name, s in docs.items() if name != copies.ARTICLE][:50]
    with tempfile.TemporaryDirectory(prefix="djot-gen-") as tmp:
        root = Path(tmp)
        (root / "articles.json").write_bytes(copies.check.compact(articles))
        article = root / "why.dj"
        article.write_bytes(docs[copies.ARTICLE].encode())
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article))
        env.pop("EMACS_IGC_GENS", None)
        programs, config = gc.prepare(root, copies.check.find_emacs(args.classic),
                                      copies.check.find_emacs(args.mps), env, SOURCES)
        control = [*programs["classic"], "-f", "djot-gc-run", "edit", "40", "control"]
        ms, first, gcs, elapsed = gc.invoke(root, control, env)[0]
        if first or gcs or elapsed:
            raise ValueError("GC in 64 MiB control")
        print(f"40 edits without GC: {ms:.4f} ms", flush=True)
        cmd = programs["mps"]
        gc.save(args.output / "layout.csv", calibrate(root, cmd, env))
        config["control_ms"] = ms
        (args.output / "builds.json").write_text(json.dumps(config, indent=2), encoding="utf-8")
        if args.lifetimes:
            lifetimes(root, cmd, env, args.output, articles)
            return
        jobs = [(kind, policy) for kind in LAYOUT for policy in (*KEEP, "read")]
        jobs += [("articles", p) for p in ("parse", "immediate", "rolling")]
        tables = {k: [] for k in ("runs", "slow", "diagnostics", "traces")}
        if args.chains:
            for turn in range(3):
                order = list(CHAINS)
                for chain in order[turn:] + order[:turn]:
                    child = chain_env(env, chain)
                    pair = ["immediate", "rolling"]
                    for policy in (reversed(pair) if turn % 2 else pair):
                        print(turn + 1, chain, policy, flush=True)
                        label = dict(kind="articles", policy=policy, chain=chain, run=turn + 1)
                        run(root, cmd, child, label, 1, 1000, 0, tables)
                        for name in ("runs", "slow"):
                            if tables[name]:
                                gc.save(args.output / f"chains-{name}.csv", tables[name])
            if len({r["checksum"] for r in tables["runs"]}) != 1:
                raise ValueError("Index workloads disagree")
            return
        turns = [3] if args.diagnostics else [0, 3] if args.smoke else range(4)
        for turn in turns:
            diagnostic = turn == 3
            shift = turn * 7 % len(jobs)
            order = jobs[shift:] + jobs[:shift]
            for kind, policy in (reversed(order) if turn % 2 else order):
                if diagnostic and policy == "read":
                    continue
                if kind == "articles":
                    batch, steps, interval = 1, 100 if args.smoke else 1000, 10
                else:
                    batch = 4096 if policy == "read" else BATCH_BYTES // sum(LAYOUT[kind].values())
                    steps, interval = (512 if args.smoke else 1024), 128
                label = dict(kind=kind, policy=policy, run=0 if diagnostic else turn + 1)
                print(*label.values(), flush=True)
                run(root, cmd, env, label, batch, steps, interval if diagnostic else 0, tables)
                for name, rows in tables.items():
                    if rows:
                        gc.save(args.output / f"{name}.csv", rows)
        counts = {r["checksum"] for name in ("runs", "diagnostics") for r in tables[name]
                  if r["kind"] == "articles"}
        if len(counts) != 1:
            raise ValueError("Article event counts differ across workers")


if __name__ == "__main__":
    main()
