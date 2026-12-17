# SPDX-License-Identifier: MIT
"""Cross MPS and classic GC with byte- and native-compiled Djot runtimes."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

import copies
import gc_probe
import gc_study as gc


MODULES = {
    "djot": ("djot-parse djot-parser-next djot--read-blocks djot--push-inlines "
             "djot--insert-html djot-events-to-html djot-render-html"),
    "djot-incremental": ("djot-buffer-events djot--edit-after djot--edit-refresh "
                         "djot--source-index"),
    "djot-mode": "djot-mode djot--font-lock-match",
}
DRIVERS = {"bench-scaling": "djot-bench--gc-sample",
           "bench-gc": "djot-gc-run djot-gc--step djot-gc--sample"}
INIT = """(progn
  (setq native-comp-jit-compilation nil)
  (startup-redirect-eln-cache (expand-file-name "cache")))"""
COMPILE = """(progn
  (require 'comp)
  (setq native-comp-speed 2 compilation-safety 1 native-comp-debug 0)
  (dolist (name '("djot" "djot-incremental" "djot-mode"))
    (let ((source (expand-file-name (concat name ".el")))
          (dest (expand-file-name (concat "%s/" name ".eln"))))
      (native-compile source dest)
      (load dest nil t t))))"""
CHECK = """(progn
  (dolist (item '(%s))
    (let ((file (expand-file-name (car item))))
      (dolist (fn (cdr item))
        (let* ((def (symbol-function fn))
               (native (native-comp-function-p def))
               (path (if native (native-comp-unit-file (subr-native-comp-unit def))
                       (symbol-file fn 'defun))))
          (unless (and (if (string-suffix-p ".eln" file)
                           native (byte-code-function-p def))
                       path (file-equal-p file path))
            (error "Unexpected code for %%s: %%s, expected %%s" fn path file))))))
  (time-since (current-time)))"""


def runtimes(root, base, config, env, codes=("byte", "native")):
    """Verify both function types and artifact paths in every worker."""
    programs, artifacts = {}, []
    for collector, byte_cmd in base.items():
        start = [*byte_cmd[:byte_cmd.index("-l")], "--eval", INIT]
        for code in codes:
            cmd, checks = start.copy(), []
            for name, symbols in {**MODULES, **DRIVERS}.items():
                file = (f"{collector}/{name}.eln" if code == "native" and name in MODULES
                        else f"{name}.elc")
                cmd.extend(["-l", "./" + file])
                checks.append(f'("{file}" {symbols})')
                artifacts.append(dict(gc=collector, code=code, file=file,
                                      sha256=hashlib.sha256((root / file).read_bytes()).hexdigest(),
                                      functions=symbols))
            cmd.extend(["--eval", CHECK % " ".join(checks)])
            info, _ = gc.invoke(root, [*cmd, "-f", "djot-gc-environment"], env)
            if info["collector"] != collector or info["version"] != config[collector]["version"]:
                raise ValueError(f"Wrong build: {info}")
            if collector == "mps" and (info["step"] != 0 or info["pause"] != .01):
                raise ValueError("Expected default MPS")
            programs[collector, code] = cmd
    return programs, artifacts


def prepare(root, classic, mps, env):
    """Compile the runtime separately for each native ABI. Share all bytecode."""
    base, config = gc.prepare(root, classic, mps, env)
    for collector, cmd in base.items():
        print(f"Compiling {collector} at speed 2, safety 1", flush=True)
        (root / collector).mkdir()
        start = [*cmd[:cmd.index("-l")], "--eval", INIT]
        subprocess.run([*start, "--eval", COMPILE % collector], cwd=root, env=env,
                       check=True, timeout=600)
    return base, config


# Instrument a separate replay. Every 40 edits repeat the same sites and
# text states. The digest includes events and rendered HTML at each step.
VERIFY = """;;; -*- lexical-binding: t; -*-
(defvar djot-m6-steps nil)
(defun djot-m6-observe (fn kind doc i)
  (let* ((value (funcall fn kind doc i))
         (text (if (eq kind 'render) doc (buffer-substring-no-properties
                                          (point-min) (point-max))))
         (events (djot-parse text))
         (html (djot-events-to-html events)))
    (unless (and (or (eq kind 'render) (equal events (djot-buffer-events)))
                 (or (not (memq kind '(preview render))) (equal html value)))
      (error "Changed output for %s at %d" kind i))
    (push (secure-hash 'sha256 (encode-coding-string
           (prin1-to-string (list i events html)) 'utf-8-unix)) djot-m6-steps)
    value))
(advice-add 'djot-gc--step :around #'djot-m6-observe)
(defun djot-m6-check ()
  (let ((standard-output (get-buffer-create " *M6 output*")))
    (djot-gc-run))
  (unless (and (= (length djot-m6-steps) 80)
               (equal (take 40 djot-m6-steps) (nthcdr 40 djot-m6-steps)))
    (error "Warmup and replay disagree"))
  (princ (json-serialize
          (vector (secure-hash 'sha256 (apply #'concat djot-m6-steps))))))
"""


def verify(root, programs, env, output, ert):
    (root / "verify.el").write_bytes(VERIFY.encode())
    hashes, checks, controls = {}, [], []
    for (collector, code), cmd in programs.items():
        print("Checking", collector, code, flush=True)
        if ert:
            tests = [copies.ROOT / "test" / f"djot-{name}.el"
                     for name in ("tests", "mode-tests", "spec", "guide")]
            with (output / f"{collector}-{code}.log").open("wb") as log:
                subprocess.run([*cmd, *(arg for f in tests for arg in ("-l", f)),
                                "-f", "ert-run-tests-batch-and-exit"], cwd=root, env=env,
                               stdout=log, stderr=subprocess.STDOUT, check=True, timeout=180)
        for kind in gc.WORK:
            args = [*cmd, "-l", "./verify.el", "-f", "djot-m6-check", kind, "40", "default"]
            (digest,), _ = gc.invoke(root, args, env)
            if digest != hashes.setdefault(kind, digest):
                raise ValueError(f"Changed event or HTML sequence: {kind}")
            checks.append(dict(gc=collector, code=code, work=kind, sequence_sha256=digest))
            if collector == "classic":
                args = [*cmd, "-f", "djot-gc-run", kind, "40", "control"]
                ms, first, gcs, elapsed = gc.invoke(root, args, env)[0]
                if first or gcs or elapsed:
                    raise ValueError("GC during 64 MiB control")
                controls.append(dict(code=code, work=kind, steps=40, ms=round(ms, 6), gcs=gcs))
    gc.save(output / "checks.csv", checks)
    gc.save(output / "control.csv", controls)


def effects(rows):
    """Pair cells within the same round and workload before taking ratios."""
    times = {}
    for r in rows:
        key = (r["work"], r["run"])
        times.setdefault(key, {})[r["gc"], r["code"]] = float(r["total_ms"])
    out = []
    for (work, turn), t in times.items():
        classic = t["classic", "byte"] / t["classic", "native"]
        mps = t["mps", "byte"] / t["mps", "native"]
        out.append(dict(work=work, run=turn, native_classic=round(classic, 6),
                        native_mps=round(mps, 6), interaction=round(mps / classic, 6),
                        mps_byte=round(t["classic", "byte"] / t["mps", "byte"], 6),
                        mps_native=round(t["classic", "native"] / t["mps", "native"], 6)))
    return out


def measure(root, programs, config, env, output, smoke):
    rows, slow, hashes, messages = [], [], {}, []
    profiles = list(programs)
    jobs = {kind: 40 if smoke else n for kind, n in gc.WORK.items()}

    def replay(kind, n, key, policy):
        data, log = gc.invoke(root, [*programs[key], "-f", "djot-gc-run",
                                     kind, str(n), policy], env)
        digest = data.pop("sha256")
        if digest != hashes.setdefault(kind, digest) or len(data["times"]) != n:
            raise ValueError(f"Changed HTML or number of steps: {kind} {key}")
        if key[0] == "classic" and (data["threshold"], data["percentage"]) != (800000, .1):
            raise ValueError("Incorrect interactive GC policy")
        return data, log

    for turn in range(1 if smoke else 4):
        for j, (kind, n) in enumerate(jobs.items()):
            print(f"Round {turn + 1}: {kind}", flush=True)
            # Each cell occupies every position once, with balanced predecessors.
            for offset in (0, 1, 3, 2):
                key = profiles[(turn + j + offset) % 4]
                collector, code = key
                policy = gc.POLICIES["interactive"] if collector == "classic" else "default"
                data, _ = replay(kind, n, key, policy)
                label = dict(work=kind, run=turn + 1, gc=collector, code=code)
                slow.extend(dict(**label, step=i, ms=round(t, 6))
                            for i, t in enumerate(data["times"]) if t > 8)
                stats = gc.summarize(data, config[collector])
                rate = round(1000 * n / stats["total_ms"], 2)
                rows.append(dict(**label, **stats, ops_per_s=rate))
            gc.save(output / "runs.csv", rows)
            if slow:
                gc.save(output / "slow.csv", slow)
    gc.save(output / "effects.csv", effects(rows))
    for kind, n in jobs.items():
        print("Separate MPS diagnostics", kind, flush=True)
        for code in ("byte", "native"):
            _, log = replay(kind, n, ("mps", code), "messages")
            events = gc_probe.messages(log)
            messages.append(dict(work=kind, code=code, steps=n,
                                 starts=sum(e["reason"] is not None for e in events),
                                 ends=sum(e["live"] is not None for e in events),
                                 minor=log.count("start a minor collection")))
    gc.save(output / "messages.csv", messages)
    (output / "html.json").write_bytes((json.dumps(hashes, indent=2) + "\n").encode())


def study(root, base, config, env, output, docs, smoke, ert):
    if (config["classic"]["version"] != config["mps"]["version"]
            or config["classic"]["revision"] != config["mps"]["revision"]
            or set(config["classic"]["features"].split())
            != set(config["mps"]["features"].split()) - {"MPS"}):
        raise ValueError("Unmatched Emacs builds")
    programs, artifacts = runtimes(root, base, config, env)
    gc.save(output / "artifacts.csv", artifacts)
    (output / "builds.json").write_bytes((json.dumps(config, indent=2) + "\n").encode())
    article = root / "why.dj"
    article.write_bytes(docs[copies.ARTICLE].encode())
    env = dict(env, DJOT_COPY_ARTICLE=str(article))
    verify(root, programs, env, output, ert)
    measure(root, programs, config, env, output, smoke)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classic", required=True)
    parser.add_argument("--mps", required=True)
    parser.add_argument("--repo", type=Path, default=copies.matklad.CACHE)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--ert", action="store_true", help="also run ERT in all four cells")
    parser.add_argument("--smoke", action="store_true", help="measure only one 40-step round")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith("EMACS_IGC_")}
    docs = copies.matklad.documents(args.repo, json.loads(copies.matklad.MANIFEST.read_bytes()))
    with tempfile.TemporaryDirectory(prefix="djot-gc-native-") as tmp:
        root = Path(tmp)
        base, config = prepare(root, copies.check.find_emacs(args.classic),
                               copies.check.find_emacs(args.mps), env)
        study(root, base, config, env, args.output, docs, args.smoke, args.ert)


if __name__ == "__main__":
    main()
