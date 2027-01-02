# SPDX-License-Identifier: MIT
"""Run one offline CI job from the checkout and keep its log and report."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

import check_docs

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check

# The stage-one review froze 14,021 matches, including fixes after 1fab2fd.
REVIEW = "86b0e0707097ef0851bac9e4f13c9fbd7fb9f5f1"
PACKAGE_MODULES = ("djot", "djot-html", "djot-incremental",
                   "djot-mode-base", "djot-mode-outline", "djot-mode-nav",
                   "djot-mode-edit", "djot-mode-blocks", "djot-mode")
SUITES = (*PACKAGE_MODULES, "test/djot-tests", "test/djot-mode-tests",
          "test/djot-mode-font-lock-tests", "test/djot-mode-outline-tests",
          "test/djot-mode-nav-tests", "test/djot-mode-edit-tests",
          "test/djot-mode-blocks-tests", "test/djot-spec",
          "test/djot-guide", "test/djot-invariants", "test/djot-fv",
          "test/djot-fv-prefix", "test/djot-fv-attrs",
          "test/djot-fv-stack", "test/djot-fv-inline",
          "test/djot-fv-text", "test/djot-fv-index",
          "test/djot-fv-edits", "test/djot-fv-events",
          "test/djot-fv-cost", "test/djot-fv-model")

# Arguments are Lisp files. Widths follow Emacs, which counts CJK as two columns.
STYLE = """(progn
  (require 'checkdoc)
  (let* ((coding-system-for-read 'utf-8-unix)
         (vc-handled-backends nil)      ; Do not run Git for every file.
         (core '("djot.el" "djot-html.el" "djot-incremental.el"
                 "djot-mode-base.el" "djot-mode-outline.el"
                 "djot-mode-nav.el" "djot-mode-edit.el"
                 "djot-mode-blocks.el" "djot-mode.el"))
         (status 0)
         (report (lambda (text start &rest _)
                   (message "%s:%d: %s" (buffer-name) (line-number-at-pos start)
                            text)
                   (setq status 1)
                   nil))
         (checkdoc-verb-check-experimental-flag t)
         (checkdoc-create-error-function report))
    (dolist (file command-line-args-left)
      (with-current-buffer (find-file-noselect file)
        (while (not (eobp))
          (end-of-line)
          (when (> (current-column) 80)
            (funcall report "Wider than 80 columns" (point)))
          (forward-line))
        (when (member file core)
          (checkdoc-current-buffer t))))
    (kill-emacs status)))"""


def full_checks():
    """Find the extended FV check that each suite defines."""
    for name in SUITES:
        text = (ROOT / f"{name}.el").read_text(encoding="utf-8")
        for match in re.finditer(r"^\(defun (djot-fv-\S+-check-full) ", text, re.M):
            yield match[1]


def lf_files(root):
    """Use the link checker's Markdown scope, excluding upstream snapshots."""
    yield from check_docs.documents(root)
    for pattern in ("*.el", "bench/*.el", "bench/*.py", "test/*.el", "test/*.cjs",
                    "test/fixtures/*.json", "test/corpus/*.py", "test/corpus/*.el",
                    "test/corpus/*.cjs", "test/corpus/*.rs", "test/corpus/*.html",
                    "test/*.py", "test/lean/*.lean", "test/lean/lean-toolchain",
                    "spec/*.py", "spec/clarifications/*.test",
                    ".github/workflows/ci.yml", "LICENSE"):
        yield from root.glob(pattern)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable, as in check.py")
    parser.add_argument("--expect-version", help="require this exact Emacs version")
    parser.add_argument("--output", type=Path, help="new directory for logs and report")
    parser.add_argument("--full", action="store_true",
                        help="also run the extended FV checks (about a minute)")
    parser.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 1,
                        help="run up to N independent checks at once "
                             "(default: CPU count; 1 runs them in order)")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")
    dest = args.output
    if dest is None:
        scratch = ROOT / "scratch"
        scratch.mkdir(exist_ok=True)
        dest = Path(tempfile.mkdtemp(prefix="ci-", dir=scratch))
    else:
        dest = dest.resolve()
        dest.mkdir(parents=True, exist_ok=False)
    print(f"Results: {dest}", flush=True)
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", PYTHONUTF8="1",
               DJOT_GUIDE_STRICT="1")
    # Always use this checkout's fixtures, even in a maintainer's shell.
    for key in ("DJOT_TEST_DIR", "DJOT_JS"):
        env.pop(key, None)
    env["EMACS"] = check.find_emacs(args.emacs)
    emacs = [env["EMACS"], "-Q", "--batch", "-L", ".",
             "--eval", "(setq native-comp-jit-compilation nil)"]
    python = [sys.executable, "-B"]
    failures = []
    started = time.perf_counter()

    with (dest / "ci.log").open("w", encoding="utf-8", newline="\n") as log:
        def record(line):
            print(line, flush=True)
            print(line, file=log, flush=True)

        def execute(command):
            begin = time.perf_counter()
            proc = subprocess.run(command, cwd=ROOT, env=env, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, text=True,
                                  encoding="utf-8", errors="replace")
            return proc.stdout, proc.returncode, time.perf_counter() - begin

        def report(label, command, result):
            output, code, seconds = result
            record(f"\n[{label}] {json.dumps(list(map(str, command)))}")
            for line in output.splitlines():
                record(line)
            record(f"[{label}] {seconds:.1f}s")
            if code:
                record(f"FAILED {label} (exit {code})")
                failures.append(label)
            return code == 0

        def run(label, command):
            return report(label, command, execute(command))

        def run_all(stages):
            """Run independent (LABEL COMMAND WEIGHT) stages and log them in order.
            Heavier stages start first.  Each buffers its output, so the log
            keeps the listed order whatever the completion order."""
            with ThreadPoolExecutor(max_workers=args.jobs) as pool:
                futures = {}
                for label, command, _ in sorted(stages, key=lambda s: -s[2]):
                    futures[label] = pool.submit(execute, command)
                for label, command, _ in stages:
                    report(label, command, futures[label].result())

        record(f"Python {sys.version}")
        run("revision", ["git", "rev-parse", "HEAD"])
        if args.expect_version:
            env["DJOT_CI_VERSION"] = args.expect_version
        else:
            env.pop("DJOT_CI_VERSION", None)
        if not run("Emacs", [*emacs, "--eval", """(progn
          (princ (emacs-version))
          (when-let* ((expected (getenv "DJOT_CI_VERSION")))
            (unless (equal expected emacs-version)
              (error "Expected Emacs %s, found %s" expected emacs-version))))"""]):
            return 1

        # Compile first.  Bytecode lands beside the sources, so no other
        # stage may run while it is written.  The source-loading stages
        # below name each .el file explicitly or copy sources elsewhere.
        files = [name + ".el" for name in SUITES]
        files.extend(["test/djot-package.el", "test/coverage.el",
                      "test/fv-scan.el", "test/fv-trace.el", "test/fv-examples.el",
                      "test/corpus/compare-rev.el",
                      "test/corpus/render.el", "test/corpus/tri-render.el",
                      "test/corpus/matklad.el"])
        files += sorted(str(f.relative_to(ROOT)) for f in (ROOT / "bench").glob("*.el"))
        compiled = run("strict compilation", [
            *emacs, "-L", "test", "--eval",
            "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
            "-f", "batch-byte-compile", *files])

        def ert(ext):
            loads = [arg for name in SUITES for arg in ("-l", f"./{name}.{ext}")]
            return [*emacs, *loads, "--eval",
                    "(ert-run-tests-batch-and-exit '(not (member djot-spec-differential)))"]

        lisp = sorted(path.relative_to(ROOT).as_posix() for path in lf_files(ROOT)
                      if path.suffix == ".el")
        with tempfile.TemporaryDirectory(prefix="djot-install-") as package_dir:
            # Weights are rough seconds, used only to start long stages first.
            stages = [
                ("Lisp style", [*emacs, "--eval", STYLE, *lisp], 1),
                ("snapshot", [*python, "spec/snapshot.py"], 0),
                ("links", [*python, "spec/links.py"], 0),
                ("Documentation tests", [*python, "-m", "unittest", "discover",
                                         "-s", "test", "-p", "test_*.py"], 31),
                ("Markdown links", [*python, "test/check_docs.py"], 1),
                ("installed package", [*python, "test/release.py", "--emacs",
                                       env["EMACS"], "--output", package_dir], 4),
                ("Python tests", [*python, "-m", "unittest", "discover",
                                  "-s", "test/corpus"], 7),
                ("historical baseline", [*python, "test/corpus/check.py",
                                         "--baseline"], 7),
                ("working tree", [*python, "test/corpus/report.py", "--previous",
                                  REVIEW, "--output", dest / "report",
                                  "--fail-on-regression"], 19),
                ("ERT .el", ert("el"), 44),
            ]
            if compiled:
                stages.append(("ERT .elc", ert("elc"), 9))
                if args.full:
                    loads = [arg for name in SUITES
                             for arg in ("-l", f"./{name}.elc")]
                    stages += [(check_full, [*emacs, *loads, "-f", check_full], 3)
                               for check_full in full_checks()]
                sources = dest / "sources.json"
                sources.write_bytes(check.corpus_bytes())
                stages += [
                    ("source paths", [*emacs, "-l", "./djot.elc",
                                      "-l", "./djot-html.elc",
                                      "-l", "./djot-incremental.elc", "-l",
                                      "./test/djot-tests.elc",
                                      "-f", "djot-test-source-batch", sources,
                                      "-f", "djot-test-source-edits"], 10),
                    ("Font Lock", [*emacs, "-l", "./djot.elc", "-l", "./djot-html.elc",
                                   "-l", "./djot-incremental.elc",
                                   "-l", "./djot-mode-base.elc",
                                   "-l", "./djot-mode-outline.elc",
                                   "-l", "./djot-mode-nav.elc",
                                   "-l", "./djot-mode-edit.elc",
                                   "-l", "./djot-mode-blocks.elc",
                                   "-l", "./djot-mode.elc",
                                   "-l", "./test/djot-mode-tests.elc",
                                   "-l", "./test/djot-mode-font-lock-tests.elc",
                                   "-f", "djot-mode-test-font-lock-replay"], 3),
                    ("depth", [*emacs, "-l", "./djot.elc", "-l",
                               "./bench/bench-depth.el",
                               "-f", "djot-bench-depth-check"], 0),
                    ("edits", [*emacs, "-l", "./djot.elc", "-l", "./djot-html.elc",
                               "-l", "./djot-incremental.elc",
                               "-l", "./bench/bench-edit.elc",
                               "-f", "djot-bench-edit-check",
                               "-f", "djot-bench-edit-bursts",
                               "-f", "djot-bench-edit-tables"], 21),
                ]
            run_all(stages)

        paths = list(lf_files(ROOT))
        for path in paths:
            if b"\r" in path.read_bytes():
                failures.append(f"CR in {path.relative_to(ROOT)}")
        record(f"Checked {len(paths)} files for LF line endings")
        record(f"Wall time {time.perf_counter() - started:.1f}s with {args.jobs} jobs")
        record("Failed: " + ", ".join(failures) if failures else "All checks passed.")
        return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
