# SPDX-License-Identifier: MIT
"""Measure input dispatch, Djot commands and redisplay on Windows GUI Emacs."""

import argparse
import csv
import ctypes as ct
from ctypes import wintypes
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile
import time

import copies
import gc_probe
import gc_study as gc


JOBS = [("edit", 600), ("split", 120), ("heading", 120), ("preview", 120)]
PROFILES = [("classic", 0), ("mps", 0), ("classic", 50), ("mps", 50)]
GAP = 0.020
IDLE = 1.2


def read(directory, name, proc):
    """Wait for the child's atomic file rename, checking for early errors."""
    path = directory / name
    failed = directory / "failed.json"
    deadline = time.monotonic() + 20
    while not path.exists():
        if failed.exists():
            raise RuntimeError(failed.read_text(encoding="utf-8"))
        if proc.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError(f"No {name} from GUI worker, exit={proc.poll()}")
        time.sleep(.01)
    return json.loads(path.read_bytes())


def send(proc, ready, kind, count, pace=None):
    """Address only this worker's frame. Never type into the foreground app."""
    user = ct.WinDLL("user32", use_last_error=True)
    user.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ct.POINTER(wintypes.DWORD)]
    user.PostMessageW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
    user.SetWindowPos.argtypes = [wintypes.HWND, wintypes.HWND, *([ct.c_int] * 4), wintypes.UINT]
    hwnd = int(ready["hwnd"], 0)
    owner = wintypes.DWORD()

    def check_target():
        thread = user.GetWindowThreadProcessId(hwnd, ct.byref(owner))
        if (not thread or proc.poll() is not None
                or owner.value != proc.pid or ready["pid"] != proc.pid):
            raise RuntimeError(f"Benchmark frame lost, exit={proc.poll()}")

    check_target()
    # HWND_BOTTOM with SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE.
    if not user.SetWindowPos(hwnd, 1, 0, 0, 0, 0, 0x13):
        raise ct.WinError(ct.get_last_error())
    timestamps = []
    for i in range(-40, count):
        # Leave room for the unmeasured site change after every 20 commands.
        if pace is None:
            idle = kind == "edit" and i > 0 and i % 100 == 0
            time.sleep(IDLE if idle else (.06 if i % 20 == 0 else GAP))
        else:
            idle = pace(proc, kind, i)
        check_target()
        when = time.time_ns() // 1000
        if not user.PostMessageW(hwnd, 0x0102, 0xE000 + (i + 40) % 16, 1):  # WM_CHAR
            raise ct.WinError(ct.get_last_error())
        timestamps.append((when, idle))
    return timestamps


def samples(label, sent, result):
    rows = []
    prev_gc = None
    for i, ((stamp, idle), step) in enumerate(zip(sent, result["rows"], strict=True), -40):
        entry, post, end, before_gc, after_gc, fontified = step
        if not stamp <= entry <= post <= end:
            raise ValueError(f"Clock or event order mismatch: {stamp}, {step}")
        if i >= 0:
            classic = label["gc"] == "classic"
            rows.append(dict(**label, step=i, idle=int(idle), offset=stamp - sent[40][0],
                             wait=entry - stamp, command=post - entry, draw=end - post,
                             total=end - stamp, gc_before=before_gc - prev_gc if classic else None,
                             gc_during=after_gc - before_gc if classic else None,
                             fontified=fontified))
        prev_gc = after_gc
    return rows


def gui_args(cmd):
    """Run the prepared bytecode in a private subdirectory with a frame."""
    args = [x.replace("./", "../", 1) if x.startswith("./") else x for x in cmd]
    args[args.index("--batch")] = "--iconic"
    args[args.index("-L") + 1] = ".."
    return args


def worker(root, cmd, env, jobs, background, key, turn, display, hashes, output,
           pace=None):
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        directory = Path(tmp)
        if background:
            (directory / "background.json").write_bytes(copies.check.compact(background))
        env = dict(env, DJOT_GUI_DIR=tmp, DJOT_GUI_JOBS=json.dumps(jobs))
        proc = subprocess.Popen([*gui_args(cmd), "-f", "djot-gui-start"], cwd=directory,
                                env=env)
        try:
            for kind, count in jobs:
                ready = read(directory, f"{kind}-ready.json", proc)
                if (ready["collector"], ready["background"]) != (key, len(background)):
                    raise ValueError(ready)
                for field in ("display", "percentage", "threshold"):
                    if display.setdefault(field, ready[field]) != ready[field]:
                        raise ValueError(f"Changed GUI environment: {ready} vs {display}")
                print(f"{turn} {key} +{len(background)} {kind} {count}", flush=True)
                try:
                    sent = send(proc, ready, kind, count, pace)
                except RuntimeError:
                    if (directory / "failed.json").exists():
                        raise RuntimeError((directory / "failed.json").read_bytes())
                    raise
                result = read(directory, f"{kind}.json", proc)
                if (result["display"] != display["display"]
                        or hashes.setdefault(kind, result["sha256"]) != result["sha256"]):
                    raise ValueError(f"Display or HTML changed for {kind}")
                label = dict(run=turn, gc=key, background=len(background), work=kind)
                rows = samples(label, sent, result)
                if env["DJOT_GUI_MESSAGES"] == "1":
                    log = read(directory, f"{kind}-log.json", proc)["messages"]
                    events = gc_probe.messages(log)
                    yield dict(**label, steps=count,
                               starts=sum(e["reason"] is not None for e in events),
                               ends=sum(e["live"] is not None for e in events),
                               minor=log.count("start a minor collection"))
                    continue
                path = output / f"{turn}-{key}-{len(background)}-{kind}.csv"
                gc.save(path, rows)
                yield summary(label, rows, result["rss"])
                idle = [r for r in rows if r["idle"]]
                if idle:
                    yield summary(dict(label, work="idle"), idle, result["rss"])
            if proc.wait(timeout=10):
                raise RuntimeError("GUI worker exited unsuccessfully")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def summary(label, rows, rss):
    # Each run starts its own clock. Include the deliberate gaps in the rate.
    runs = {r["run"]: r["offset"] + r["total"] for r in rows}
    span = sum(runs.values())
    rate = round(len(rows) * 1e6 / span, 2) if label["work"] != "idle" else None
    result = dict(**label, steps=len(rows), rss_kib=rss, ops_per_s=rate)
    for field in ("wait", "command", "draw", "total"):
        v = sorted(r[field] for r in rows)
        for name, fraction in (("p50", .50), ("p99", .99), ("p999", .999), ("max", 1)):
            result[f"{field}_{name}"] = v[math.ceil(len(v) * fraction) - 1]
    for ms in (8, 16):
        result[f"over_{ms}ms"] = sum(r["total"] > ms * 1000 for r in rows)
    result["unfontified"] = sum(not r["fontified"] for r in rows)
    for k in ("gc_before", "gc_during"):
        result[k] = sum(r[k] for r in rows) if label["gc"] == "classic" else None
    return result


def aggregate(output):
    """Pool actual steps across runs and retain slow steps and post-idle keys."""
    groups, peaks, selected = {}, {}, []
    with (output / "runs.csv").open(encoding="utf-8", newline="") as stream:
        for r in csv.DictReader(stream):
            key = (r["gc"], int(r["background"]), r["work"])
            peaks[key] = max(peaks.get(key, 0), int(r["rss_kib"]))
    for path in sorted(output.glob("[0-9]*-*.csv")):
        with path.open(encoding="utf-8", newline="") as stream:
            for record in csv.DictReader(stream):
                r = {k: (v if k in ("gc", "work") else int(v) if v else None)
                     for k, v in record.items()}
                key = (r["gc"], r["background"], r["work"])
                groups.setdefault(key, []).append(r)
                if r["idle"]:
                    groups.setdefault((*key[:2], "idle"), []).append(r)
                if r["total"] > 8000 or r["idle"]:
                    selected.append(r)
    pooled = []
    for key, rows in sorted(groups.items()):
        label = dict(zip(("gc", "background", "work"), key))
        pooled.append(summary(label, rows, peaks[key]))
    gc.save(output / "groups.csv", pooled)
    if selected:
        gc.save(output / "highlights.csv", selected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True)
    parser.add_argument("--mps", required=True)
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--smoke", action="store_true")
    mode.add_argument("--messages", action="store_true",
                      help="separate MPS diagnostic pass, without timing output")
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("This benchmark requires an interactive Windows desktop")
    args.output.mkdir(parents=True, exist_ok=False)
    manifest = json.loads(copies.matklad.MANIFEST.read_bytes())
    docs = copies.matklad.documents(args.repo, manifest)
    others = [s for name, s in docs.items() if name != copies.ARTICLE][:50]
    with tempfile.TemporaryDirectory(prefix="djot-gui-") as tmp:
        root = Path(tmp)
        article = root / "why.dj"
        article.write_bytes(docs[copies.ARTICLE].encode())
        env = dict(os.environ, DJOT_COPY_ARTICLE=str(article),
                   DJOT_GUI_MESSAGES="1" if args.messages else "0")
        programs, config = gc.prepare(root, copies.check.find_emacs(args.classic),
                                      copies.check.find_emacs(args.mps), env,
                                      (*gc.SOURCES, "bench/bench-gc-gui.el"))
        cmd = [*programs["classic"], "-f", "djot-gc-run", "edit", "40", "control"]
        ms, first, gcs, elapsed = gc.invoke(root, cmd, env)[0]
        if first or gcs or elapsed:
            raise ValueError("GC in short control")
        print(f"40 edits without GC: {ms:.4f} ms", flush=True)
        display, hashes, results = {}, {}, []
        report = "messages.csv" if args.messages else "runs.csv"
        for turn in range(1 if args.smoke or args.messages else 3):
            jobs = JOBS[turn:] + JOBS[:turn]
            if args.smoke:
                jobs = [(name, 40) for name, _ in jobs]
            order = PROFILES[turn:] + PROFILES[:turn]
            for key, n in (reversed(order) if turn % 2 else order):
                if args.messages and key != "mps":
                    continue
                for row in worker(root, programs[key], env, jobs, others[:n],
                                  key, turn + 1, display, hashes, args.output):
                    results.append(row)
                    gc.save(args.output / report, results)
                meta = dict(config=config, gui=display, hashes=hashes, control_ms=ms)
                (args.output / "builds.json").write_text(json.dumps(meta, indent=2),
                                                        encoding="utf-8")
        if not args.messages:
            aggregate(args.output)


if __name__ == "__main__":
    main()
