# SPDX-License-Identifier: MIT
"""Measure Windows Emacs memory while opening, editing and closing Djot buffers."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

import copies
import gc_study as gc


PHASES = {"text10": 10, "text50": 50, "events": 50, "source": 50, "edited": 50,
          "undo": 50, "cleared": 50, "left10": 10, "closed": 0}
CASES = [("classic", "natural"), ("mps", "natural"),
         ("classic", "forced"), ("mps", "forced")]


def arena_fields(log, count):
    """Extract only numeric fields. Raw arena reports include memory addresses."""
    fields = {}
    for name in ("reserved", "committed", "spareCommitted"):
        matches = re.findall(rb"^  " + name.encode() + rb" +([0-9a-fA-F]+)\s*$", log, re.M)
        if len(matches) != count:
            raise ValueError(f"Expected {count} Windows arena entries for {name}")
        fields[name] = [int(value, 16) for value in matches]
    for values in zip(*fields.values(), strict=True):
        reserved, committed, spare = values
        if not 0 <= spare <= committed <= reserved:
            raise ValueError(f"Invalid arena sizes {values}")
        yield reserved, committed, spare


def measure(root, cmd, env, collector, policy, cycles, sizes, *, inspect_arena=None):
    # The worker loads only the probe before its startup sample.
    args = [*cmd[:cmd.index("-l")], "-l", "./bench-gc-space.elc",
            "-f", "djot-space-run", policy, str(cycles)]
    proc = subprocess.run(args, cwd=root, env=env, capture_output=True, timeout=240)
    if proc.returncode:
        raise RuntimeError(proc.stderr[-1600:].decode(errors="replace"))
    rows = [json.loads(line) for line in proc.stdout.splitlines()]
    stages = [(0, name, 0) for name in ("empty", "loaded", "warm", "base")]
    stages += [(i, name, n) for i in range(1, cycles + 1) for name, n in PHASES.items()]
    stages.append((cycles, "final-gc", 0))
    if policy == "verify":
        stages.append((cycles, "next", 0))
    if [(r["cycle"], r["phase"], r["buffers"]) for r in rows] != stages:
        raise ValueError("Incomplete buffer lifecycle")
    if inspect_arena:
        inspect_arena(rows, proc.stderr)
    quiet = policy in ("quiet", "messages")
    arena = (arena_fields(proc.stderr, len(rows)) if collector == "mps" and not quiet
             else [(None, None, None)] * len(rows))
    for row, (reserved, committed, spare) in zip(rows, arena, strict=True):
        row.update(reserved=reserved, committed=committed, spare=spare,
                   in_use=committed - spare if committed is not None else None)
        if not (row["rss_kib"] > 0 and row["private_kib"] > 0):
            raise ValueError("Windows memory counters unavailable")
        if row["text_bytes"] != sum(sizes[:row["buffers"]]):
            raise ValueError(f"Unexpected text payload: {row}")
        expected = 50 * 32 * 512 if row["phase"] == "undo" else 0
        if row["undo_bytes"] != expected:
            raise ValueError(f"Undo payload changed: {row}")
        if quiet:
            row.update(weak_events=None, weak_paths=None, weak_undo=None)
        elif row["phase"] == "undo" and min(row[k] for k in
                ("weak_events", "weak_paths", "weak_undo")) < 50:
            raise ValueError(f"Weak controls lost live roots: {row}")
    if policy == "messages":
        parts = re.split(rb"Cycle (\d+)\r?\n", proc.stderr)
        if len(parts) != cycles * 2 + 1:
            raise ValueError("Missing diagnostic cycle markers")
        log = []
        for number, segment in zip(parts[1::2], parts[2::2], strict=True):
            reasons = re.findall(rb"GC start: ([^\r\n]+)", segment)
            other = [s.decode() for s in reasons if b"start a minor collection" not in s]
            log.append(dict(cycle=int(number), starts=len(reasons), ends=segment.count(b"GC end:"),
                            minor=len(reasons) - len(other), other=" | ".join(other)))
        return log
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True)
    parser.add_argument("--mps", required=True)
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--smoke", action="store_true", help="one round, one cycle")
    mode.add_argument("--extended", action="store_true",
                      help="24 natural cycles and a separate low-overhead MPS control")
    mode.add_argument("--messages", action="store_true",
                      help="separate MPS diagnostic replay with 24 cycle markers")
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("This study uses Windows process and arena counters")
    args.output.mkdir(parents=True, exist_ok=False)
    manifest = json.loads(copies.matklad.MANIFEST.read_bytes())
    docs = copies.matklad.documents(args.repo, manifest)
    articles = [s.encode() for name, s in docs.items() if name != copies.ARTICLE][:50]
    sizes = list(map(len, articles))
    with tempfile.TemporaryDirectory(prefix="djot-space-") as tmp:
        root = Path(tmp)
        for i, data in enumerate(articles):
            (root / f"{i}.dj").write_bytes(data)
        article = root / "why.dj"
        article.write_bytes(docs[copies.ARTICLE].encode())
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article))
        programs, config = gc.prepare(root, copies.check.find_emacs(args.classic),
                                      copies.check.find_emacs(args.mps), env,
                                      (*gc.SOURCES, "bench/bench-gc-space.el"))
        control = [*programs["classic"], "-f", "djot-gc-run", "edit", "40", "control"]
        ms, first, gcs, elapsed = gc.invoke(root, control, env)[0]
        if first or gcs or elapsed:
            raise ValueError("GC during 64 MiB control")
        print(f"40 edits without GC: {ms:.4f} ms", flush=True)
        config["control_ms"] = ms
        (args.output / "builds.json").write_text(json.dumps(config, indent=2), encoding="utf-8")
        # Full reparses create garbage. Verify in separate workers.
        checks = []
        for key, cmd in programs.items():
            rows = measure(root, cmd, env, key, "verify", 1, sizes)
            checks.extend(dict(gc=key, **r) for r in rows
                          if r["phase"] in ("loaded", "warm", "final-gc", "next"))
            print(f"Verified edits: {key}", flush=True)
        gc.save(args.output / "checks.csv", checks)
        if args.messages:
            log = measure(root, programs["mps"], env, "mps", "messages", 24, sizes)
            gc.save(args.output / "messages.csv", log)
            return
        rounds, cycles = (1, 1) if args.smoke else (3, 24 if args.extended else 5)
        cases = CASES[:2] if args.extended else CASES
        results = []
        for turn in range(rounds):
            shift = turn % len(cases)
            order = cases[shift:] + cases[:shift]
            if not args.extended and turn % 2:
                order.reverse()
            for key, policy in order:
                print(turn + 1, key, policy, flush=True)
                rows = measure(root, programs[key], env, key, policy, cycles, sizes)
                results.extend(dict(run=turn + 1, gc=key, policy=policy, **r) for r in rows)
                gc.save(args.output / "runs.csv", results)
        if args.extended:
            print("MPS without weak keys or arena reports", flush=True)
            rows = measure(root, programs["mps"], env, "mps", "quiet", cycles, sizes)
            results.extend(dict(run=1, gc="mps", policy="quiet", **r) for r in rows)
            gc.save(args.output / "closed.csv", [r for r in results
                    if r["phase"] in ("base", "closed", "final-gc")])


if __name__ == "__main__":
    main()
