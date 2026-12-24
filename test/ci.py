# SPDX-License-Identifier: MIT
"""Run one offline CI job from the checkout and keep its log and report."""

import argparse
import json
import os
from pathlib import Path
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
          "test/djot-fv-cost")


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
