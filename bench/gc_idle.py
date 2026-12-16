# SPDX-License-Identifier: MIT
"""Compare one MPS setting at a time with the Windows GUI driver."""

import argparse
import csv
import ctypes as ct
from ctypes import wintypes
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

import copies
import gc_gui as gui
import gc_study as gc


POLICIES = ("default", "step", "timer", "pause")
JOBS = [("edit", 320), ("heading", 160)]
SOURCES = (*gc.SOURCES, "bench/bench-gc-gui.el", "bench/bench-gc-idle.el")


def usage(proc):
    """Read process CPU time and cycles from outside the Emacs process."""
    api = ct.WinDLL("kernel32", use_last_error=True)
    api.OpenProcess.restype = wintypes.HANDLE
    handle = wintypes.HANDLE(api.OpenProcess(0x1000, False, proc.pid))
    if not handle:
        raise ct.WinError(ct.get_last_error())
    try:
        created, exited, kernel, user, cycles = (ct.c_ulonglong() for _ in range(5))
        if not api.GetProcessTimes(handle, ct.byref(created), ct.byref(exited),
                                   ct.byref(kernel), ct.byref(user)):
            raise ct.WinError(ct.get_last_error())
        if not api.QueryProcessCycleTime(handle, ct.byref(cycles)):
            raise ct.WinError(ct.get_last_error())
        return (kernel.value + user.value) // 10, cycles.value
    finally:
        api.CloseHandle(handle)


def cadence(probes):
    """Balance both pauses across the two editing sites in every four bursts."""
    def wait(proc, kind, i):
        if kind != "edit" or i < 0 or i % 20:
            time.sleep(.06 if i % 20 == 0 else gui.GAP)
            return False
        gap = (250, 1200, 1200, 250)[i // 20 % 4]
        # Skip the last edit, repositioning and initial redisplay.
        time.sleep(.05)
        start = time.time_ns() // 1000
        cpu, cycles = usage(proc)
        time.sleep((gap - 50) / 1000)
        cpu_end, cycles_end = usage(proc)
        end = time.time_ns() // 1000
        probes[i] = dict(gap_ms=gap, window_us=end - start,
                         cpu_us=cpu_end - cpu, cycles=cycles_end - cycles)
        return True
    return wait


def collect(output, policy, turn, probes, runs, resume, slow):
    """Retain matched first-key/CPU samples and each slow operation."""
    for kind, _ in JOBS:
        file = output / policy / f"{turn}-mps-0-{kind}.csv"
        with file.open(encoding="utf-8", newline="") as stream:
            for record in csv.DictReader(stream):
                row = dict(policy=policy, **{k: int(record[k]) for k in
                           ("run", "step", "wait", "command", "draw", "total")})
                if int(record["idle"]):
                    resume.append(dict(**row, **probes.pop(row["step"])))
                if row["total"] > 8000:
                    slow.append(dict(work=kind, **row))
    if probes:
        raise ValueError("Missing first-key measurements")
    for name, rows in (("resume", resume), ("slow", slow), ("runs", runs)):
        if rows:
            gc.save(output / f"{name}.csv", rows)


def aggregate(output):
    """Pool step latencies per policy, retaining a clock per workload and run."""
    with (output / "runs.csv").open(encoding="utf-8", newline="") as stream:
        runs = list(csv.DictReader(stream))
    groups = []
    for policy in POLICIES:
        rows, peak = [], 0
        for run in runs:
            if run["policy"] != policy:
                continue
            peak = max(peak, int(run["rss_kib"]))
            path = output / policy / "{run}-mps-0-{work}.csv".format(**run)
            with path.open(encoding="utf-8", newline="") as stream:
                for r in csv.DictReader(stream):
                    rows.append(dict(run=(r["run"], r["work"]),
                                     **{k: int(r[k]) for k in ("offset", "wait", "command",
                                                               "draw", "total", "fontified")}))
        label = dict(policy=policy, gc="mps", work="combined")
        groups.append(gui.summary(label, rows, peak))
    gc.save(output / "groups.csv", groups)


def probe(root, cmd, env, turn, policy, readings, calls):
    """Observe one requested incremental cycle, outside all timed workloads."""
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        args = [*gui.gui_args(cmd), "-f", "djot-idle-probe"]
        proc = subprocess.Popen(args, cwd=tmp, env=dict(env, DJOT_GUI_DIR=tmp))
        try:
            data = gui.read(Path(tmp), "probe.json", proc)
            if proc.wait(timeout=10):
                raise RuntimeError("Idle control failed")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    for target, actual, starts, ends, count in data["readings"]:
        readings.append(dict(run=turn, policy=policy, target_s=target, idle_s=actual,
                             starts=starts, ends=ends, calls=count))
    for idle, interval, multiplier, work, elapsed in data["steps"]:
        calls.append(dict(run=turn, policy=policy, idle_s=idle, interval_s=interval,
                          multiplier=multiplier, work=work, elapsed_s=elapsed))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True)
    parser.add_argument("--mps", required=True)
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--smoke", action="store_true")
    mode.add_argument("--messages", action="store_true")
    mode.add_argument("--probe", action="store_true",
                      help="separate positive control with an incremental request")
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("An interactive Windows desktop is required")
    output = args.output
    output.mkdir(parents=True, exist_ok=False)
    docs = copies.matklad.documents(args.repo, json.loads(copies.matklad.MANIFEST.read_bytes()))
    with tempfile.TemporaryDirectory(prefix="djot-idle-") as tmp:
        root = Path(tmp)
        article = root / "why.dj"
        article.write_bytes(docs[copies.ARTICLE].encode())
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article),
                   DJOT_GUI_MESSAGES="1" if args.messages else "0")
        programs, config = gc.prepare(root, copies.check.find_emacs(args.classic),
                                      copies.check.find_emacs(args.mps), env, SOURCES)
        control = [*programs["classic"], "-f", "djot-gc-run", "edit", "40", "control"]
        ms, first, gcs, elapsed = gc.invoke(root, control, env)[0]
        if first or gcs or elapsed:
            raise ValueError("GC in short control")
        print(f"40 edits without GC: {ms:.4f} ms", flush=True)
        cmd = [*programs["mps"], "-f", "djot-idle-setup"]
        display, hashes = {}, {}
        runs, resume, slow = [], [], []
        readings, calls = [], []
        jobs = [("edit", 80), ("heading", 40)] if args.smoke else JOBS
        for turn in range(1 if args.smoke or args.messages else 3):
            order = POLICIES[turn:] + POLICIES[:turn]
            for policy in (reversed(order) if turn % 2 else order):
                print(turn + 1, policy, flush=True)
                child = dict(env, DJOT_IDLE_POLICY=policy)
                if args.probe:
                    probe(root, programs["mps"], child, turn + 1, policy, readings, calls)
                    gc.save(output / "probe.csv", readings)
                    if calls:
                        gc.save(output / "calls.csv", calls)
                    continue
                dest = output / policy
                dest.mkdir(exist_ok=True)
                probes = {}
                worker = gui.worker(root, cmd, child, jobs, [], "mps", turn + 1,
                                    display, hashes, dest, pace=cadence(probes))
                for result in worker:
                    if result["work"] != "idle":
                        runs.append(dict(policy=policy, **result))
                if args.messages:
                    gc.save(output / "messages.csv", runs)
                else:
                    collect(output, policy, turn + 1, probes, runs, resume, slow)
        if runs and not args.messages:
            aggregate(output)
        meta = dict(config=config, gui=display, hashes=hashes, control_ms=ms)
        (output / "builds.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
