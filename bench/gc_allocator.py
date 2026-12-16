# SPDX-License-Identifier: MIT
"""Compare Windows MPS builds with identical byte-compiled Djot workloads."""

import argparse
import csv
import ctypes as ct
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile

import copies
import gc_gen
import gc_gui
import gc_study as gc


JOBS = dict(gc.WORK, immediate=1000, rolling=1000, temp=3000, grow=1024)
SOURCES = (*gc_gen.SOURCES, "bench/bench-gc-allocator.el")


def image_sample(exe):
    """Count resident pages of the benchmark child's own main image."""
    class Module(ct.Structure):
        _fields_ = [("base", ct.c_void_p), ("size", ct.c_uint32), ("entry", ct.c_void_p)]

    class Page(ct.Structure):
        _fields_ = [("address", ct.c_void_p), ("flags", ct.c_size_t)]

    api = ct.WinDLL("kernel32", use_last_error=True)
    with tempfile.TemporaryDirectory(prefix="djot-image-") as tmp:
        # Start an empty GUI without loading Djot or visiting any documents.
        program = """(add-hook 'emacs-startup-hook
          (lambda ()
            (run-at-time 1 nil
              (lambda ()
                (let ((a (process-attributes (emacs-pid))))
                  (write-region
                   (json-serialize (vector (cdr (assq 'rss a)) (cdr (assq 'vsize a))))
                   nil "writing" nil 'silent)
                  (rename-file "writing" "ready"))
                (run-at-time 0.4 nil #'kill-emacs)))))"""
        proc = subprocess.Popen([exe, "-Q", "--iconic", "--eval", program], cwd=tmp)
        try:
            rss, private = gc_gui.read(Path(tmp), "ready", proc)
            handle = ct.c_void_p(int(proc._handle))
            main, size, module = ct.c_void_p(), ct.c_uint32(), Module()
            if not api.K32EnumProcessModules(handle, ct.byref(main), ct.sizeof(main),
                                            ct.byref(size)):
                raise ct.WinError(ct.get_last_error())
            if not api.K32GetModuleInformation(handle, main, ct.byref(module), ct.sizeof(module)):
                raise ct.WinError(ct.get_last_error())
            pages = (Page * ((module.size + 4095) // 4096))()
            for i, page in enumerate(pages):
                page.address = module.base + i * 4096
            if not api.K32QueryWorkingSetEx(handle, ct.byref(pages), ct.sizeof(pages)):
                raise ct.WinError(ct.get_last_error())
            resident = 4 * sum(bool(p.flags & 1) for p in pages)
            if proc.wait(timeout=10):
                raise RuntimeError("Image worker exited unsuccessfully")
            return dict(rss_kib=rss, private_kib=private, image_kib=module.size // 1024,
                        image_rss_kib=resident, other_rss_kib=rss - resident)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def verify(root, cmd, env, name):
    info, _ = gc.invoke(root, [*cmd, "-f", "djot-gc-environment"], env)
    code, _ = gc.invoke(root, [*cmd, "-f", "djot-allocator-environment"], env)
    if info["collector"] != "mps" or info["pause"] != .01 or info["step"] != 0:
        raise ValueError(f"Expected default MPS: {info}")
    mi = name == "mi"
    if code["idle"] or code["mi"] != mi or ("MIMALLOC" in info["features"].split()) != mi:
        raise ValueError(f"Unexpected allocator or idle settings: {name} {code}")
    with open(cmd[0], "rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    return dict(**info, **code, exe_sha256=digest)


def measure(root, cmd, env, label, n, checks, slow, edges):
    kind = label["work"]
    if kind in gc.WORK:
        args = ["djot", kind, str(n), "default"]
    elif kind in ("temp", "grow", "ramp", "pool"):
        args = [kind, str(n)]
    else:
        args = ["index", "articles", kind, "1", str(n), "0"]
    (data, mem), log = gc.invoke(root, [*cmd, "-f", "djot-allocator-run", *args], env)
    epochs = None
    if kind in gc.WORK:
        key = "split" if kind == "split" else "article"
        value = data["sha256"]
    elif kind in ("immediate", "rolling"):
        if data["held"] != (50 if kind == "rolling" else 0):
            raise ValueError("Wrong number of retained buffers")
        key, value = "events", data["checksum"]
        before, after = [gc_gen.generation(s) for s in log.split("VMArena ")[1:]]
        epochs = after["epoch"] - before["epoch"]
    else:
        key, value = kind, n
    if checks.setdefault(key, value) != value:
        raise ValueError(f"Output differs: {label}")
    times = data["times"]
    if len(times) != n or min(times) < 0 or sum(times) <= 0:
        raise ValueError("Invalid timing sample")
    if kind == "ramp" and n == 2048:
        capacity = data["capacity"]
        i = next(i for i, size in enumerate(capacity) if size > 64 * gc.MIB)
        edges.append(dict(**label, step=i + 1, before=capacity[i-1], after=capacity[i],
                          crossing_ms=round(times[i], 5),
                          **{f"to_{m}_ms": round(sum(times[:m*16]), 5)
                             for m in (1, 16, 32, 60, 63, 64, 65, 96, 128)}))
    for i, ms in enumerate(times):
        if ms > 8:
            slow.append(dict(**label, step=i, ms=round(ms, 6)))
    ordered = sorted(times)
    quantiles = {k: round(ordered[math.ceil(q * n) - 1], 6) for k, q in
                 (("p50", .5), ("p99", .99), ("p999", .999), ("max_ms", 1))}
    rss, private = mem["end"]
    after_rss, after_private = mem["after"] or (None, None)
    return dict(**label, steps=n, total_ms=round(sum(times), 4),
                ops_per_s=round(n * 1000 / sum(times), 2), **quantiles,
                over_8ms=sum(t > 8 for t in times), over_16ms=sum(t > 16 for t in times),
                rss_high_kib=data.get("rss_high"), live_private_kib=data.get("live", [0, None])[1],
                rss_kib=rss, private_kib=private, epochs=epochs,
                purge_ms=round(mem["purge_ms"], 6) if mem["purge_ms"] is not None else None,
                after_rss_kib=after_rss, after_private_kib=after_private)


def graphical(root, programs, env, output, smoke):
    """Run the M2 input path on the installs or a matched arena comparison."""
    env = dict(env, DJOT_GUI_MESSAGES="0")
    display, hashes, rows = {}, {}, []
    arena = "arena" in programs
    for turn in range(1 if smoke else (3 if arena else 4)):
        names = ["installed", "mi"]
        if arena:
            names = ["stock" if "stock" in programs else "installed", "arena", "mi"]
            names = names[turn:] + names[:turn]
        jobs = [("edit", 40 if smoke else 200), ("heading", 40 if smoke else 120)]
        if turn >= 2:
            jobs.reverse()
        for name in (reversed(names) if not arena and turn % 2 else names):
            dest = output / name
            dest.mkdir(exist_ok=True)
            print(name, flush=True)
            worker = gc_gui.worker(root, programs[name], env, jobs, [], "mps",
                                   turn + 1, display, hashes, dest)
            for row in worker:
                if row["work"] != "idle":
                    rows.append(dict(build=name, **row))
                    gc.save(output / "gui.csv", rows)
    save_gui_slow(output)
    return dict(gui=display, hashes=hashes)


def save_gui_slow(output):
    steps = []
    for path in sorted(output.glob("*/*.csv")):
        with path.open(encoding="utf-8", newline="") as stream:
            steps.extend(dict(build=path.parent.name, **r) for r in csv.DictReader(stream)
                         if int(r["total"]) > 8000)
    if steps:
        gc.save(output / "gui-slow.csv", steps)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True, help="non-MPS build for the 64 MiB control")
    parser.add_argument("--installed", required=True, help="original installed MPS build")
    parser.add_argument("--mi", required=True, help="MPS executable with built-in mimalloc")
    parser.add_argument("--stock", help="optional original source-tree MPS build")
    parser.add_argument("--arena", help="optional private Win64 buffer slot build")
    parser.add_argument("--ucrt", help="optional patched MPS build without mimalloc")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--smoke", action="store_true")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--work", choices=[*JOBS, "ramp", "pool"], nargs="+")
    mode.add_argument("--gui", action="store_true", help="M2 GUI input replay")
    mode.add_argument("--images", action="store_true", help="sample empty GUI image residency")
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("Use Windows builds")
    args.output.mkdir(parents=True, exist_ok=False)
    find = copies.check.find_emacs
    builds = {k: find(getattr(args, k)) for k in ("installed", "stock", "ucrt", "arena", "mi")
              if getattr(args, k)}
    if args.images:
        rows, keys = [], list(builds)
        for i in range(1 if args.smoke else 3):
            for name in keys[i:] + keys[:i]:
                rows.append(dict(build=name, run=i + 1, **image_sample(builds[name])))
                gc.save(args.output / "images.csv", rows)
        return
    docs = copies.matklad.documents(args.repo, json.loads(copies.matklad.MANIFEST.read_bytes()))
    with tempfile.TemporaryDirectory(prefix="djot-allocator-") as tmp:
        root = Path(tmp)
        article = root / "why.dj"
        article.write_bytes(docs[copies.ARTICLE].encode())
        others = [s for k, s in docs.items() if k != copies.ARTICLE][:50]
        (root / "articles.json").write_bytes(copies.check.compact(others))
        env = {k: v for k, v in os.environ.items()
               if not k.upper().startswith(("MIMALLOC_", "EMACS_IGC_"))}
        env["DJOT_COPY_ARTICLE"] = str(article)
        sources = (*SOURCES, "bench/bench-gc-gui.el") if args.gui else SOURCES
        base, _ = gc.prepare(root, find(args.classic), builds.get("stock", builds["installed"]),
                             env, sources)
        programs = {k: [exe, *base["mps"][1:]] for k, exe in builds.items()}
        config = {k: verify(root, cmd, env, k) for k, cmd in programs.items()}
        for k, info in config.items():
            print(k, info["version"], info["units"], info["jit"], info["timer"], flush=True)
        if len({(v["version"], frozenset(v["features"].split()) - {"MIMALLOC"})
                for v in config.values()}) != 1:
            raise ValueError("Different versions or features")
        controls = []
        for work in gc.WORK:
            cmd = [*base["classic"], "-f", "djot-gc-run", work, "40", "control"]
            ms, first, count, elapsed = gc.invoke(root, cmd, env)[0]
            if first or count or elapsed:
                raise ValueError("Unexpected GC in control")
            controls.append(dict(work=work, ms=ms, gcs=count))
        gc.save(args.output / "control.csv", controls)
        if args.gui:
            result = graphical(root, programs, env, args.output, args.smoke)
            meta = dict(builds=config, **result)
            (args.output / "builds.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")
            return
        checks, runs, slow, edges = {}, [], [], []
        jobs = dict(JOBS)
        if args.arena or args.work:
            jobs.update(ramp=2048, pool=2048)
        keys = list(programs)
        # Rotate the first build for each workload and round.
        rounds = 1 if args.smoke else (4 if len(keys) == 2 else len(keys))
        for turn in range(rounds):
            for j, work in enumerate(args.work or jobs):
                print(turn + 1, work, flush=True)
                shift = (turn + j) % len(keys)
                for name in keys[shift:] + keys[:shift]:
                    label = dict(run=turn + 1, work=work, build=name)
                    n = min(120, jobs[work]) if args.smoke else jobs[work]
                    runs.append(measure(root, programs[name], env, label, n, checks, slow, edges))
                gc.save(args.output / "runs.csv", runs)
                if slow:
                    gc.save(args.output / "slow.csv", slow)
                if edges:
                    gc.save(args.output / "edges.csv", edges)
        meta = dict(builds=config, checks=checks)
        (args.output / "builds.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
