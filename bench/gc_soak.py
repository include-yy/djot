# SPDX-License-Identifier: MIT
"""Long-running Djot editor checks with real idle callbacks on Windows."""

import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile
import time

import copies
import gc_native as native
import gc_study as gc


PROFILES = {"classic": ("classic", 800000), "4m": ("classic", 4 * gc.MIB),
            "mps": ("mps", 800000)}
HELPERS = ("test/djot-mode-tests.el", "bench/bench-e3.el", "bench/bench-gc-soak.el")


def action(step):
    if step == 1000:
        return "mode"
    if step > 1000:
        return "close" if step % 2 else "open"
    return {7: "delete", 8: "preview", 9: "undo"}.get(step % 10, "insert")


def setup(root, base, config, env, docs, output, code):
    """Match M6 runtime checks, keeping the replay and validators byte-compiled."""
    programs, artifacts = native.runtimes(root, base, config, env, codes=(code,))
    gc.save(output / "artifacts.csv", artifacts)
    files = []
    for name in HELPERS:
        dest = root / Path(name).name
        dest.write_bytes((copies.ROOT / name).read_bytes())
        files.append(dest.name)
    cmd = base["classic"]
    subprocess.run([*cmd[:cmd.index("-l")], "--eval", native.INIT, "--eval",
                    "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                    "-f", "batch-byte-compile", *files], cwd=root, check=True, env=env)
    article = root / "why.dj"
    article.write_bytes(docs[copies.ARTICLE].encode())
    others = [s for name, s in docs.items() if name != copies.ARTICLE][:50]
    (root / "articles.json").write_bytes(copies.check.compact(others))
    args = [*programs["classic", code], "-f", "djot-gc-run", "edit", "40", "control"]
    ms, first, count, elapsed = gc.invoke(root, args, dict(env, DJOT_COPY_ARTICLE=str(article)))[0]
    if first or count or elapsed:
        raise ValueError("GC during 64 MiB short control")
    print(f"40 edits without GC: {ms:.4f} ms", flush=True)
    meta = dict(builds=config, control_ms=ms)
    (output / "builds.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")
    workers = {}
    for profile, (collector, threshold) in PROFILES.items():
        args = programs[collector, code].copy()
        args[args.index("--batch")] = "--iconic"
        if profile == "4m":
            args.extend(["--eval", f"(setq gc-cons-threshold {threshold})"])
        for f in files:
            args.extend(["-l", "./" + f + "c"])
        workers[profile] = [*args, "-f", "djot-soak-start"]
    return workers


def summarize(label, rows):
    values = sorted(r["us"] for r in rows)
    worst = max(rows, key=lambda r: r["us"])
    n = len(values)
    if not n or min(values) < 0:
        raise ValueError("Missing or negative duration")
    times = {k: values[math.ceil(n * q) - 1] for k, q in
             (("p50", .50), ("p99", .99), ("p999", .999), ("max_us", 1))}
    return dict(**label, steps=n, total_us=sum(values), ops_per_s=round(n * 1e6 / sum(values), 2),
                **times, over_8ms=sum(t > 8000 for t in values),
                over_16ms=sum(t > 16000 for t in values), worst_cycle=worst["cycle"],
                worst_step=worst["step"], worst_action=worst["action"])


def replay(root, output, cmd, env, label, cycles, checks, tables, diagnostic=False):
    profile = label["profile"]
    file = output / ("diagnostic.jsonl" if diagnostic else f"{profile}-{label['run']}.jsonl")
    child = dict(env, DJOT_SOAK_OUT=str(file), DJOT_SOAK_DIR=str(root),
                 DJOT_SOAK_CYCLES=str(cycles))
    if diagnostic:
        child["DJOT_SOAK_LOG"] = "1"
    start = time.monotonic()
    try:
        result = subprocess.run(cmd, cwd=root, env=child, timeout=90 + 10 * cycles)
    except subprocess.TimeoutExpired as exc:
        phase = f"last checkpoints in {file}" if file.exists() else "before first checkpoint"
        raise RuntimeError(f"{label} timed out {phase}") from exc
    wall = round(time.monotonic() - start, 3)
    records = [json.loads(line) for line in file.read_bytes().splitlines()] if file.exists() else []
    if result.returncode or len(records) != cycles + 2 + int(diagnostic):
        last = records[-1] if records else {}
        raise RuntimeError(f"{label}, exit {result.returncode}, cycle {last.get('cycle')}, "
                           f"step {last.get('step')}: {last.get('error', 'incomplete log')}")
    end = records.pop()
    if diagnostic:
        event_counts = records.pop()
    samples, memory = [], []
    for i, record in enumerate(records):
        if (record["cycle"] != i or len(record["times"]) != 1011
                or record["threshold"] != PROFILES[profile][1] or record["percentage"] != .1
                or record["idle"] < (1.19 if i and i % 6 == 0 else .049)
                or record["wait"] < 0
                or record["preview"] != checks.setdefault(i, record["preview"])):
            raise ValueError(f"Unexpected state in {label} at cycle {i}")
        memory.append(dict(**label, cycle=i, idle_s=record["idle"], dispatch_us=record["wait"],
                           **record["memory"]))
        if i:
            samples.extend(dict(**label, cycle=i, step=j, action=action(j), us=t)
                           for j, t in enumerate(record["times"]))
    if diagnostic:
        if not event_counts["starts"] or not event_counts["ends"]:
            raise ValueError("No automatic MPS cycles observed")
        gc.save(output / "messages.csv", [dict(cycles=cycles, **event_counts)])
        return
    tables["runs"].append(dict(**summarize(label, samples), wall_s=wall,
                               peak_rss=max(r["rss"] for r in memory),
                               peak_private=max(r["private"] for r in memory)))
    for kind in dict.fromkeys(r["action"] for r in samples):
        tables["actions"].append(summarize(dict(**label, kind=kind),
                                           [r for r in samples if r["action"] == kind]))
    for stage in ("closed", "collected"):
        memory.append(dict(**label, cycle=stage, idle_s=None, dispatch_us=None, **end[stage]))
    tables["memory"].extend(memory)
    tables["slow"].extend(r for r in samples if r["us"] > 8000)
    for name, rows in tables.items():
        if rows:
            gc.save(output / f"{name}.csv", rows)
    print(label, wall, "seconds", "max us", tables["runs"][-1]["max_us"], flush=True)


def trend(output):
    """Summarize the long worker in ten-cycle blocks, omitting warmup."""
    rows = []
    records = (output / "mps-1.jsonl").read_bytes().splitlines()[1:-1]
    for start in range(0, len(records), 10):
        steps = []
        for line in records[start:start + 10]:
            x = json.loads(line)
            steps.extend(dict(cycle=x["cycle"], step=i, us=t, action=action(i))
                         for i, t in enumerate(x["times"]))
        for kind in ("insert", "delete", "preview", "undo"):
            rows.append(summarize(dict(first=start + 1, kind=kind),
                                  [s for s in steps if s["action"] == kind]))
    gc.save(output / "trend.csv", rows)


def study(root, base, config, env, output, docs, code, cycles, rounds, extended=False):
    output = output.resolve()
    if (config["classic"]["version"] != config["mps"]["version"]
            or config["classic"]["revision"] != config["mps"]["revision"]
            or set(config["classic"]["features"].split())
            != set(config["mps"]["features"].split()) - {"MPS"}):
        raise ValueError("Unmatched Emacs builds")
    workers = setup(root, base, config, env, docs, output, code)
    tables = {k: [] for k in ("runs", "actions", "memory", "slow")}
    checks = {}
    order = ["mps"] if extended else list(PROFILES)
    for turn in range(rounds):
        for profile in order:
            label = dict(profile=profile, code=code, run=turn + 1)
            replay(root, output, workers[profile], env, label, cycles, checks, tables)
        order = order[1:] + order[:1]
    if extended:
        trend(output)
    print("Separate MPS message replay", flush=True)
    replay(root, output, workers["mps"], env, dict(profile="mps", code=code, run=0),
           cycles, checks, tables, True)
    gc.save(output / "checks.csv", [dict(cycle=i, preview_sha256=v) for i, v in checks.items()])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True)
    parser.add_argument("--mps", required=True)
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--code", choices=("native", "byte"), default="native")
    parser.add_argument("--cycles", type=int, default=24)
    parser.add_argument("--rounds", type=int, default=3)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--smoke", action="store_true", help="run 2 cycles and 1 round")
    mode.add_argument("--extended", action="store_true",
                      help="run only MPS for 120 cycles plus a separate message replay")
    args = parser.parse_args()
    if os.name != "nt" or args.rounds < 1 or args.cycles < 1:
        parser.error("Use an interactive Windows session and positive cycles and rounds")
    args.output.mkdir(parents=True, exist_ok=False)
    docs = copies.matklad.documents(args.repo, json.loads(copies.matklad.MANIFEST.read_bytes()))
    env = {k: v for k, v in os.environ.items() if not k.startswith(("EMACS_IGC_", "DJOT_SOAK_"))}
    with tempfile.TemporaryDirectory(prefix="djot-soak-") as tmp:
        root = Path(tmp)
        prepare = native.prepare if args.code == "native" else gc.prepare
        base, config = prepare(root, copies.check.find_emacs(args.classic),
                               copies.check.find_emacs(args.mps), env)
        cycles, rounds = args.cycles, args.rounds
        if args.smoke or args.extended:
            cycles, rounds = (120 if args.extended else 2), 1
        study(root, base, config, env, args.output, docs, args.code,
              cycles, rounds, args.extended)


if __name__ == "__main__":
    main()
