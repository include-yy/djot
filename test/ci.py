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
import unittest

import check_docs

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check

# The stage-one review froze 14,021 matches, including fixes after 1fab2fd.
REVIEW = "86b0e0707097ef0851bac9e4f13c9fbd7fb9f5f1"
PACKAGE_MODULES = ("djot", "djot-html", "djot-incremental",
                   "djot-mode-base", "djot-mode-outline", "djot-mode-nav",
                   "djot-mode-edit", "djot-mode-blocks", "djot-mode")
MODE_MODULES = ("djot-mode-base", "djot-mode-outline", "djot-mode-nav",
                "djot-mode-edit", "djot-mode-blocks", "djot-mode")
MODE_TESTS = ("test/djot-mode-tests", "test/djot-mode-font-lock-tests",
              "test/djot-mode-outline-tests", "test/djot-mode-nav-tests",
              "test/djot-mode-edit-tests", "test/djot-mode-blocks-tests")
MODE_FILES = frozenset(f"{name}.el" for name in (*MODE_MODULES, *MODE_TESTS))
MODE_INVARIANT_SELECTOR = (
    r"^djot-invariants-\(heading-join-undo\|subtree-table-history\|code-write-history\)$"
)
SUITES = (*PACKAGE_MODULES, "test/djot-tests", *MODE_TESTS, "test/djot-spec",
          "test/djot-guide", "test/djot-invariants", "test/djot-fv",
          "test/djot-fv-prefix", "test/djot-fv-attrs",
          "test/djot-fv-stack", "test/djot-fv-inline",
          "test/djot-fv-text", "test/djot-fv-index",
          "test/djot-fv-edits", "test/djot-fv-events",
          "test/djot-fv-cost", "test/djot-fv-model")
ERT_SHARDS = (
    ("core", (), ("test/djot-tests", "test/djot-spec", "test/djot-guide"), 10, 3),
    ("mode", (), MODE_TESTS, 7, 2),
    ("invariants", (), ("test/djot-invariants",), 15, 4),
    ("fv-parser", (), ("test/djot-fv", "test/djot-fv-prefix", "test/djot-fv-attrs",
                       "test/djot-fv-stack", "test/djot-fv-inline",
                       "test/djot-fv-text", "test/djot-fv-events",
                       "test/djot-fv-cost", "test/djot-fv-model"), 10, 4),
    ("fv-edit", ("test/djot-fv",), ("test/djot-fv-index", "test/djot-fv-edits"), 14, 5),
)

_sharded_suites = [suite for _, _, suites, _, _ in ERT_SHARDS for suite in suites]
_expected_suites = list(SUITES[len(PACKAGE_MODULES):])
if (len(_sharded_suites) != len(set(_sharded_suites))
        or set(_sharded_suites) != set(_expected_suites)):
    raise RuntimeError("ERT_SHARDS must partition SUITES[len(PACKAGE_MODULES):] 1-to-1")

UNITTEST_RUNNER = (
    "import sys, unittest; "
    "sys.path.insert(0, sys.argv[1]); "
    "res = unittest.main(module=None, argv=['unittest', *sys.argv[2:]], exit=False).result; "
    "sys.exit(0 if res.wasSuccessful() else 1)"
)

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


def _normalize_path(path):
    norm = path.replace("\\", "/")
    while norm.startswith("./"):
        norm = norm[2:]
    return norm


def is_doc_path(path):
    """Return True for maintained Markdown docs outside vendored spec snapshots."""
    norm = _normalize_path(path)
    return (bool(norm) and Path(norm).suffix.lower() == ".md"
            and not norm.startswith(("spec/djot/", "spec/djot.js/")))


def classify_scope(paths):
    """Map changed paths to a conservative coarse CI scope."""
    normalized = [p for p in (_normalize_path(raw) for raw in paths) if p]
    if not normalized:
        return "all"
    saw_mode = False
    for path in normalized:
        if is_doc_path(path):
            continue
        if path in MODE_FILES:
            saw_mode = True
        else:
            return "all"
    return "mode" if saw_mode else "docs"


def changed_files(root=ROOT, ref=""):
    """Return sorted changed/untracked POSIX paths relative to ROOT."""
    def git_z(*git_args):
        proc = subprocess.run(["git", *git_args], cwd=root,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if proc.returncode:
            err = proc.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(err or f"git {' '.join(git_args)} failed")
        return [item for item in proc.stdout.decode("utf-8").split("\0") if item]

    if ".." in ref:
        paths = git_z("diff", "--name-only", "--no-renames", "-z", ref, "--")
    else:
        paths = git_z("diff", "--name-only", "--no-renames", "-z", ref or "HEAD", "--")
        paths.extend(git_z("ls-files", "--others", "--exclude-standard", "-z"))
    return sorted(set(_normalize_path(p) for p in paths if _normalize_path(p)))


def _iter_test_cases(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from _iter_test_cases(item)
        else:
            yield item


def discover_python_tests(root=ROOT, fv_shards=3):
    """Discover top-level Python test modules and shard FV mutation integration."""
    test_dir = root / "test"
    fast_modules = sorted(p.stem for p in test_dir.glob("test_*.py")
                          if p.stem != "test_fv_mutations")
    test_dir_str = str(test_dir)
    added = test_dir_str not in sys.path
    if added:
        sys.path.insert(0, test_dir_str)
    try:
        suite = unittest.TestLoader().loadTestsFromName("test_fv_mutations")
    finally:
        if added:
            sys.path.remove(test_dir_str)

    fv_unit_ids = []
    fv_integ_ids = []
    for case in _iter_test_cases(suite):
        if "_FailedTest" in type(case).__name__:
            raise RuntimeError(f"Failed to load test_fv_mutations: {case.id()}")
        cid = case.id()
        if ".SubprocessIntegrationTests." in cid:
            fv_integ_ids.append(cid)
        else:
            fv_unit_ids.append(cid)
    if not fv_unit_ids or not fv_integ_ids:
        raise RuntimeError("Unexpected empty test split in test_fv_mutations")
    shards = max(1, min(fv_shards, len(fv_integ_ids)))
    fv_integ_chunks = [fv_integ_ids[i::shards] for i in range(shards)]
    return fast_modules, fv_unit_ids, fv_integ_chunks


def unittest_command(python, targets, root=ROOT):
    """Build a unittest command running the given modules or dotted test IDs."""
    return [*python, "-c", UNITTEST_RUNNER, str(root / "test"), *targets]


def ert_command(emacs, ext, suites, preload=(), selector=None):
    """Build an Emacs batch ERT command loading PACKAGE_MODULES first."""
    loads = [arg for name in (*PACKAGE_MODULES, *preload)
             for arg in ("-l", f"./{name}.{ext}")]
    if preload:
        suite_loads = " ".join(f'(load "./{name}.{ext}" nil t t)' for name in suites)
        expr = (
            "(let (before) "
            "(mapatoms (lambda (s) (when (ert-test-boundp s) (push s before)))) "
            f"{suite_loads} "
            "(let ((base (if (ert-test-boundp 'djot-spec-differential) "
            "'(not (member djot-spec-differential)) t))) "
            "(ert-run-tests-batch-and-exit "
            "`(and ,base (not (member ,@before))))))"
        )
        return [*emacs, *loads, "--eval", expr]
    suite_loads = [arg for name in suites for arg in ("-l", f"./{name}.{ext}")]
    if selector is not None:
        sel_lit = json.dumps(selector)
        expr = (
            f"(let ((sel {sel_lit})) "
            "(unless (ert-select-tests sel t) "
            '(error "Selector %s matched no tests" sel)) '
            "(ert-run-tests-batch-and-exit sel))"
        )
        return [*emacs, *loads, *suite_loads, "--eval", expr]
    return [*emacs, *loads, *suite_loads, "--eval",
            "(ert-run-tests-batch-and-exit "
            "(if (ert-test-boundp 'djot-spec-differential) "
            "'(not (member djot-spec-differential)) t))"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable, as in check.py")
    parser.add_argument("--expect-version", help="require this exact Emacs version")
    parser.add_argument("--output", type=Path, help="new directory for logs and report")
    parser.add_argument("--full", action="store_true",
                        help="also run the extended FV checks (about a minute)")
    parser.add_argument("--scope", choices=("all", "docs", "mode"), default=None,
                        help="run only checks for the selected coarse scope "
                             "(default: all)")
    parser.add_argument("--changed", nargs="?", const="", default=None, metavar="REF",
                        help="infer --scope from git diff against REF (default HEAD) "
                             "plus untracked files")
    parser.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 1,
                        help="run up to N independent checks at once "
                             "(default: CPU count; 1 runs them in order)")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")
    if args.scope is not None and args.changed is not None:
        parser.error("--scope and --changed cannot be used together")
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
        if args.changed is not None:
            try:
                changed = changed_files(ROOT, args.changed)
            except RuntimeError as exc:
                record(f"Failed to inspect changed files: {exc}")
                return 1
            scope = classify_scope(changed)
            if changed:
                preview = ", ".join(changed[:10])
                if len(changed) > 10:
                    preview += f", ... (+{len(changed) - 10} more)"
                record(f"Scope: {scope} (from {len(changed)} changed paths: {preview})")
            else:
                record("Scope: all (clean tree fallback)")
        else:
            scope = args.scope or "all"
            record(f"Scope: {scope}")
        if args.full and scope != "all":
            record("Note: --full extended FV checks only run in scope 'all'.")

        if args.expect_version:
            env["DJOT_CI_VERSION"] = args.expect_version
        else:
            env.pop("DJOT_CI_VERSION", None)
        emacs = None
        if scope != "docs" or args.expect_version or args.emacs:
            env["EMACS"] = check.find_emacs(args.emacs)
            emacs = [env["EMACS"], "-Q", "--batch", "-L", ".",
                     "--eval", "(setq native-comp-jit-compilation nil)"]
            if not run("Emacs", [*emacs, "--eval", """(progn
              (princ (emacs-version))
              (when-let* ((expected (getenv "DJOT_CI_VERSION")))
                (unless (equal expected emacs-version)
                  (error "Expected Emacs %s, found %s" expected emacs-version))))"""]):
                return 1

        # Compile first when running Emacs suites.  Bytecode lands beside the
        # sources, so no other stage may run while it is written.
        compiled = False
        if scope in ("all", "mode"):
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

        fast_modules, fv_unit_ids, fv_integ_chunks = discover_python_tests(ROOT)
        lisp = sorted(path.relative_to(ROOT).as_posix() for path in lf_files(ROOT)
                      if path.suffix == ".el")
        with tempfile.TemporaryDirectory(prefix="djot-install-") as package_dir:
            # Weights are rough seconds, used only to start long stages first.
            stages = [
                ("snapshot", [*python, "spec/snapshot.py"], 0),
                ("links", [*python, "spec/links.py"], 0),
                ("Documentation tests", unittest_command(python, fast_modules, ROOT), 1),
                ("Markdown links", [*python, "test/check_docs.py"], 1),
            ]
            if scope in ("all", "mode"):
                stages += [
                    ("Lisp style", [*emacs, "--eval", STYLE, *lisp], 2),
                    ("installed package", [*python, "test/release.py", "--emacs",
                                           env["EMACS"], "--output", package_dir], 5),
                ]
            if scope == "mode":
                stages += [
                    ("ERT .el (mode)", ert_command(emacs, "el", MODE_TESTS), 7),
                    ("ERT .el (invariants-mode)",
                     ert_command(emacs, "el", ("test/djot-invariants",),
                                 selector=MODE_INVARIANT_SELECTOR), 1),
                ]
                if compiled:
                    stages += [
                        ("ERT .elc (mode)", ert_command(emacs, "elc", MODE_TESTS), 2),
                        ("ERT .elc (invariants-mode)",
                         ert_command(emacs, "elc", ("test/djot-invariants",),
                                     selector=MODE_INVARIANT_SELECTOR), 1),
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
                    ]
            elif scope == "all":
                stages += [
                    ("FV mutation unit tests",
                     unittest_command(python, fv_unit_ids, ROOT), 1),
                    *[(f"FV mutation integration {i}/{len(fv_integ_chunks)}",
                       unittest_command(python, chunk, ROOT), 12)
                      for i, chunk in enumerate(fv_integ_chunks, 1)],
                    ("Python tests", [*python, "-m", "unittest", "discover",
                                      "-s", "test/corpus"], 10),
                    ("historical baseline", [*python, "test/corpus/check.py",
                                             "--baseline"], 10),
                    ("working tree", [*python, "test/corpus/report.py", "--previous",
                                      REVIEW, "--output", dest / "report",
                                      "--fail-on-regression"], 22),
                    *[(f"ERT .el ({name})",
                       ert_command(emacs, "el", suites, preload=preload), weight_el)
                      for name, preload, suites, weight_el, _ in ERT_SHARDS],
                ]
                if compiled:
                    stages += [
                        (f"ERT .elc ({name})",
                         ert_command(emacs, "elc", suites, preload=preload), weight_elc)
                        for name, preload, suites, _, weight_elc in ERT_SHARDS
                    ]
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
                                          "-f", "djot-test-source-edits"], 15),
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
                        ("edits (check)", [*emacs, "-l", "./djot.elc", "-l", "./djot-html.elc",
                                           "-l", "./djot-incremental.elc",
                                           "-l", "./bench/bench-edit.elc",
                                           "-f", "djot-bench-edit-check"], 10),
                        ("edits (bursts)", [*emacs, "-l", "./djot.elc", "-l", "./djot-html.elc",
                                            "-l", "./djot-incremental.elc",
                                            "-l", "./bench/bench-edit.elc",
                                            "-f", "djot-bench-edit-bursts"], 10),
                        ("edits (tables)", [*emacs, "-l", "./djot.elc", "-l", "./djot-html.elc",
                                            "-l", "./djot-incremental.elc",
                                            "-l", "./bench/bench-edit.elc",
                                            "-f", "djot-bench-edit-tables"], 15),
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
