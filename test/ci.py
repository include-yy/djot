# SPDX-License-Identifier: MIT
"""Run one offline CI job from the checkout and keep its log and report."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import check_docs

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check

# The stage-one review froze 14,021 matches, including fixes after 1fab2fd.
REVIEW = "86b0e0707097ef0851bac9e4f13c9fbd7fb9f5f1"
SUITES = ("djot", "djot-html", "djot-incremental", "djot-mode",
          "test/djot-tests", "test/djot-mode-tests", "test/djot-spec",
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
         (core '("djot.el" "djot-html.el" "djot-incremental.el" "djot-mode.el"))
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
    args = parser.parse_args()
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

    with (dest / "ci.log").open("w", encoding="utf-8", newline="\n") as log:
        def record(line):
            print(line, flush=True)
            print(line, file=log, flush=True)

        def run(label, command):
            record(f"\n[{label}] {json.dumps(list(map(str, command)))}")
            with subprocess.Popen(command, cwd=ROOT, env=env, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, text=True,
                                  encoding="utf-8", errors="replace") as proc:
                for line in proc.stdout:
                    record(line.rstrip("\n"))
            if proc.returncode:
                record(f"FAILED {label} (exit {proc.returncode})")
                failures.append(label)
            return proc.returncode == 0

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

        lisp = sorted(path.relative_to(ROOT).as_posix() for path in lf_files(ROOT)
                      if path.suffix == ".el")
        run("Lisp style", [*emacs, "--eval", STYLE, *lisp])
        run("snapshot", [*python, "spec/snapshot.py"])
        run("links", [*python, "spec/links.py"])
        run("Documentation tests", [*python, "-m", "unittest", "discover", "-s", "test",
                                    "-p", "test_*.py"])
        run("Markdown links", [*python, "test/check_docs.py"])
        with tempfile.TemporaryDirectory(prefix="djot-install-") as package_dir:
            run("installed package", [*python, "test/release.py", "--emacs", env["EMACS"],
                                      "--output", package_dir])
        run("Python tests", [*python, "-m", "unittest", "discover", "-s", "test/corpus"])
        run("historical baseline", [*python, "test/corpus/check.py", "--baseline"])
        run("working tree", [*python, "test/corpus/report.py", "--previous", REVIEW,
                             "--output", dest / "report", "--fail-on-regression"])

        def ert(ext):
            loads = [arg for name in SUITES for arg in ("-l", f"./{name}.{ext}")]
            run(f"ERT .{ext}", [*emacs, *loads, "--eval",
                "(ert-run-tests-batch-and-exit '(not (member djot-spec-differential)))"])

        ert("el")
        files = [name + ".el" for name in SUITES]
        files.extend(["test/djot-package.el", "test/coverage.el",
                      "test/fv-scan.el", "test/fv-trace.el", "test/fv-examples.el",
                      "test/corpus/compare-rev.el",
                      "test/corpus/render.el", "test/corpus/tri-render.el",
                      "test/corpus/matklad.el"])
        files += sorted(str(f.relative_to(ROOT)) for f in (ROOT / "bench").glob("*.el"))
        if run("strict compilation", [*emacs, "-L", "test", "--eval",
               "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
               "-f", "batch-byte-compile", *files]):
            ert("elc")
            if args.full:
                loads = [arg for name in SUITES for arg in ("-l", f"./{name}.elc")]
                for check_full in full_checks():
                    run(check_full, [*emacs, *loads, "-f", check_full])
            sources = dest / "sources.json"
            sources.write_bytes(check.corpus_bytes())
            run("source paths", [*emacs, "-l", "./djot.elc", "-l", "./djot-html.elc",
                                 "-l", "./djot-incremental.elc", "-l",
                                 "./test/djot-tests.elc",
                                 "-f", "djot-test-source-batch", sources,
                                 "-f", "djot-test-source-edits"])
            run("Font Lock", [*emacs, "-l", "./djot.elc", "-l", "./djot-html.elc",
                              "-l", "./djot-incremental.elc",
                              "-l", "./djot-mode.elc", "-l", "./test/djot-mode-tests.elc",
                              "-f", "djot-mode-test-font-lock-replay"])
            run("depth", [*emacs, "-l", "./djot.elc", "-l", "./bench/bench-depth.el",
                          "-f", "djot-bench-depth-check"])
            run("edits", [*emacs, "-l", "./djot.elc", "-l", "./djot-html.elc",
                          "-l", "./djot-incremental.elc",
                          "-l", "./bench/bench-edit.elc", "-f", "djot-bench-edit-check",
                          "-f", "djot-bench-edit-bursts", "-f", "djot-bench-edit-tables"])

        paths = list(lf_files(ROOT))
        for path in paths:
            if b"\r" in path.read_bytes():
                failures.append(f"CR in {path.relative_to(ROOT)}")
        record(f"Checked {len(paths)} files for LF line endings")
        record("Failed: " + ", ".join(failures) if failures else "All checks passed.")
        return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
