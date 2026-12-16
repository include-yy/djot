# SPDX-License-Identifier: MIT
"""Compare Djot latency under classic GC and default MPS in fresh processes."""

import argparse
import csv
import json
import math
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import tempfile

import copies

WORK = {"edit": 6000, "split": 640, "heading": 480, "preview": 1200, "render": 480}
MIB = 1024 * 1024
SOURCES = (*copies.LIBS, "bench/bench-gc.el")
POLICIES = {
    "mps": "default",
    "batch": "default",
    "interactive": "800000,0.1",
    **{f"{n}m": f"{n * MIB},0.1" for n in (1, 2, 4, 64)},
    **{f"{n}m-fixed": f"{n * MIB},0.0" for n in (1, 2, 4)},
}


def invoke(root, cmd, env):
    proc = subprocess.run(cmd, cwd=root, env=env, capture_output=True, timeout=180)
    if proc.returncode:
        raise RuntimeError(f"{cmd[-4:]}: {proc.stderr.decode(errors='replace')}")
    return json.loads(proc.stdout), proc.stderr.decode(errors="replace")


def prepare(root, classic, mps, env, sources=SOURCES):
    """Compile once so both collectors execute the same bytecode."""
    files = []
    for path in sources:
        file = root / Path(path).name
        file.write_bytes((copies.ROOT / path).read_bytes())
        files.append(file.name)
    args = ["-Q", "--batch", "-L", ".", "--eval", "(setq native-comp-jit-compilation nil)"]
    subprocess.run([classic, *args, "--eval",
                    "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                    "-f", "batch-byte-compile", *files], cwd=root, check=True, env=env)
    loads = [x for f in files for x in ("-l", "./" + f + "c")]
    programs = {"classic": [classic, *args, *loads], "mps": [mps, *args, *loads]}
    config = {}
    for key, cmd in programs.items():
        info, _ = invoke(root, [*cmd, "-f", "djot-gc-environment"], env)
        if info["collector"] != key:
            raise ValueError(f"Expected {key}, got {info}")
        config[key] = info
    if (config["classic"]["version"] != config["mps"]["version"]
            or config["classic"]["revision"] != config["mps"]["revision"]
            or set(config["classic"]["features"].split())
            != set(config["mps"]["features"].split()) - {"MPS"}):
        print("Warning: builds differ beyond the GC feature.", flush=True)
    return programs, config


def summarize(row, info):
    samples = sorted(row.pop("times"))
    n = len(samples)
    if not samples or samples[0] < 0:
        raise ValueError("Missing samples or negative duration")
    for col, check in zip(("conses", "string_units", "vector_cells"), info["counters"]):
        if check < 1000:
            row[col] = None
    for label, quantile in (("p50", .50), ("p95", .95), ("p99", .99), ("p999", .999)):
        row[label] = round(samples[math.ceil(n * quantile) - 1], 6)
    row.update(steps=n, total_ms=round(sum(samples), 4),
               mean_ms=round(sum(samples) / n, 6), max_ms=round(max(samples), 6),
               over_4ms=sum(x > 4 for x in samples), over_8ms=sum(x > 8 for x in samples),
               over_16ms=sum(x > 16 for x in samples))
    if row["gc_ms"] is not None:
        row["gc_ms"] = round(row["gc_ms"], 4)
    return row


def save(file, rows):
    with file.open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def measure(root, output, env, programs, config, jobs, rounds, policies):
    runs, diagnostic, controls = [], [], []
    by_work = {}
    for kind, n in jobs.items():
        # Use the classic collector's counters to verify the short control.
        cmd = [*programs["classic"], "-f", "djot-gc-run", kind, "40", "control"]
        ms, first, gcs, elapsed = invoke(root, cmd, env)[0]
        if first or gcs or elapsed:
            raise ValueError("Unexpected GC during control")
        controls.append(dict(work=kind, steps=40, total_ms=ms, gcs=gcs))
        save(output / "control.csv", controls)
    for turn in range(rounds):
        for j, (kind, n) in enumerate(jobs.items()):
            profiles = list(policies)
            # Rotate start and reverse direction to spread warm-machine effects.
            shift = (turn * 3 + j) % len(profiles)
            profiles = profiles[shift:] + profiles[:shift]
            if turn % 2:
                profiles.reverse()
            print(f"Round {turn + 1} / {kind}", flush=True)
            for name in profiles:
                key = "mps" if name == "mps" else "classic"
                cmd = [*programs[key], "-f", "djot-gc-run", kind, str(n), POLICIES[name]]
                data, _ = invoke(root, cmd, env)
                digest = data.pop("sha256")
                if digest != by_work.setdefault(kind, digest) or len(data["times"]) != n:
                    raise ValueError(f"Changed output or sample count: {kind} {name}")
                if POLICIES[name] != "default":
                    limit, pct = POLICIES[name].split(",")
                    if (int(limit), float(pct)) != (data["threshold"], data["percentage"]):
                        raise ValueError(f"Incorrect GC settings for {name}")
                runs.append(dict(work=kind, profile=name, run=turn + 1,
                                 **summarize(data, config[key])))
                save(output / "runs.csv", runs)
    for kind, n in jobs.items():
        if "mps" not in policies:
            break
        print(f"Separate MPS message replay / {kind}", flush=True)
        cmd = [*programs["mps"], "-f", "djot-gc-run", kind, str(n), "messages"]
        data, log = invoke(root, cmd, env)
        if data["sha256"] != by_work[kind]:
            raise ValueError("Changed MPS diagnostic result")
        starts = len(re.findall(r"GC start:", log))
        ends = len(re.findall(r"GC end:", log))
        diagnostic.append(dict(work=kind, steps=n, starts=starts, ends=ends,
                               minor=log.count("start a minor collection")))
    if diagnostic:
        save(output / "mps-messages.csv", diagnostic)
    (output / "html-sha256.json").write_bytes((json.dumps(by_work, indent=2) + "\n").encode())
    summary = []
    for kind in jobs:
        for name in policies:
            subset = [r for r in runs if r["work"] == kind and r["profile"] == name]
            summary.append(dict(work=kind, profile=name, **{
                k: median(r[k] for r in subset) if subset[0][k] is not None else None
                for k in subset[0] if k not in ("work", "profile", "run")}))
    save(output / "medians.csv", summary)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True, help="ordinary Emacs executable")
    parser.add_argument("--mps", required=True, help="MPS Emacs executable")
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--work", choices=WORK, nargs="+", default=list(WORK))
    parser.add_argument("--profiles", choices=POLICIES, nargs="+", default=list(POLICIES))
    parser.add_argument("--background", type=int, default=0,
                        help="keep this many other articles and indexes live")
    length = parser.add_mutually_exclusive_group()
    length.add_argument("--smoke", dest="steps", action="store_const", const=40,
                        help="40 steps per workload")
    length.add_argument("--steps", type=int, help="override step count (multiple of 40)")
    args = parser.parse_args()
    if args.rounds < 1 or args.output.exists():
        parser.error("use positive rounds and a fresh output directory")
    if args.steps is not None and (args.steps <= 0 or args.steps % 40):
        parser.error("steps must be a positive multiple of 40")
    manifest = json.loads(copies.matklad.MANIFEST.read_bytes())
    docs = copies.matklad.documents(args.repo, manifest)
    if not 0 <= args.background < len(docs):
        parser.error("background count must fit the remaining corpus")
    with tempfile.TemporaryDirectory(prefix="djot-gc-") as tmp:
        root = Path(tmp)
        article = root / "why.dj"
        article.write_bytes(docs[copies.ARTICLE].encode())
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article))
        programs, config = prepare(root, copies.check.find_emacs(args.classic),
                                   copies.check.find_emacs(args.mps), env)
        print(json.dumps(config, indent=2), flush=True)
        args.output.mkdir(parents=True)
        if args.background:
            others = [s for name, s in docs.items() if name != copies.ARTICLE][:args.background]
            source = root / "background.json"
            source.write_bytes(copies.check.compact(others))
            for cmd in programs.values():
                cmd.extend(["-f", "djot-gc-background", source])
            print(f"Keeping {len(others)} buffers, {sum(map(len, others))} characters", flush=True)
        (args.output / "builds.json").write_bytes((json.dumps(config, indent=2) + "\n").encode())
        jobs = {k: args.steps or WORK[k] for k in args.work}
        measure(root, args.output, env, programs, config, jobs, args.rounds, args.profiles)


if __name__ == "__main__":
    main()
