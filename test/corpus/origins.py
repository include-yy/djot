# SPDX-License-Identifier: MIT
"""Replay pinned HTML examples on the original parser and later revisions."""

import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import block_stress
import check

sys.path.insert(0, str(check.ROOT / "spec"))
import snapshot


FIRST = "f73ec0ee17233c5bbf27396648a6242bb5618a16"
END = "7cae97c9c8000312103bb15e44abfed320cd2630"


def batch(emacs, files, expr):
    loads = [arg for file in files for arg in ("-l", file)]
    return json.loads(subprocess.check_output(
        [emacs, "-Q", "--batch", *loads, "--eval", expr], cwd=check.ROOT))


def original_inputs(emacs):
    """Observe what the seven original ERT tests pass to the parser."""
    with tempfile.TemporaryDirectory(prefix="djot-origin-") as tmp:
        files = [Path(tmp) / name for name in ("djot.el", "djot-tests.el")]
        for path in files:
            path.write_bytes(subprocess.check_output(
                ["git", "show", f"{FIRST}:{path.name}"], cwd=check.ROOT))
        return batch(emacs, files, r"""(progn
          (defvar djot-origin-inputs nil)
          (advice-add 'djot-parser-create :before
                      (lambda (s) (push s djot-origin-inputs)))
          (let ((stats (ert-run-tests-batch "^djot-test-")))
            (unless (= 7 (ert-stats-total stats) (ert-stats-completed-expected stats))
              (error "Unexpected original test results")))
          (princ (json-serialize (vconcat (delete-dups djot-origin-inputs)))))""")


def examples(emacs, repo):
    """Read each suite independently. Keep final newlines and duplicate inputs."""
    js = []
    for path in sorted((check.ROOT / "spec/djot.js/test").glob("*.test")):
        if path.name == "filters.test":
            continue
        text = path.read_text(encoding="utf-8")
        for m in snapshot.EXAMPLE.finditer(text):
            if not m[2]:
                source, html = m[3].split("\n.\n", 1)
                line = text.count("\n", 0, m.start()) + 2
                js.append((f"js/{path.name}:{line}", source + "\n", html))
    guide = batch(emacs, ["./djot.el", "./djot-html.el", "./test/djot-guide.el"], r"""
      (princ (json-serialize
              (vconcat (mapcar (lambda (p) (vector (car p) (cdr p)))
                               (djot-guide--examples)))))""")
    suites = {"js": js, "guide": [(f"guide#{n}", *p) for n, p in enumerate(guide, 1)]}
    if repo:
        suites["jotdown"] = [(f"jotdown/{key}", text, html)
                             for key, text, html in block_stress.jotdown_cases(repo)]
    for name, cases in suites.items():
        if len(cases) != {"js": 311, "guide": 74, "jotdown": 52}[name]:
            raise ValueError(f"Unexpected {name} example count: {len(cases)}")
    return [case for cases in suites.values() for case in cases]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable, as in check.py")
    parser.add_argument("--jotdown", type=Path, help="Git repository containing 13f17f6")
    parser.add_argument("--history", action="store_true", help="compare all 69 core revisions")
    args = parser.parse_args()
    emacs = check.find_emacs(args.emacs)
    initial = original_inputs(emacs)
    cases = examples(emacs, args.jotdown)
    print(f"Original ERT: {len(initial)} distinct inputs. Identical inputs:")
    for key, source, _ in cases:
        if source in initial:
            print(key, repr(source))

    data = check.compact([source for _, source, _ in cases])
    commits = [FIRST, END]
    if args.history:
        commits = subprocess.check_output(
            ["git", "rev-list", "--reverse", "--first-parent", END, "--", "djot.el"],
            cwd=check.ROOT).decode().splitlines()
        if len(commits) != 69 or commits[0] != FIRST:
            raise ValueError("Expected the full history through 7cae97c")
    previous = None
    for rev in commits:
        actual = check.render(data, emacs, check.git_source(rev)[1])
        if len(actual) != len(cases):
            raise ValueError(f"Incomplete output for {rev}")
        misses = [key for (key, _, html), output in zip(cases, actual) if html != output]
        if previous != misses or rev == commits[-1]:
            print(rev[:7], "differences:", ", ".join(misses) or "none", flush=True)
        previous = misses


if __name__ == "__main__":
    main()
