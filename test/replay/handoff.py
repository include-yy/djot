# SPDX-License-Identifier: MIT
"""Repeat the three historical probes from the first context-free handoff."""

import argparse
import csv
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check

CHECKOUT = "d81e2368286c9578d1ebf6259d064f001ee7dc44"


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def probe(emacs, commit, name, changed, driver=None):
    """Keep historical libraries separate from the checkout and each other."""
    with tempfile.TemporaryDirectory(prefix="djot-handoff-") as tmp:
        command = [emacs, "-Q", "--batch"]

        def load(revision, path):
            target = Path(tmp) / Path(path).name
            target.write_bytes(git("show", f"{revision}:{path}"))
            command.extend(["-l", target])

        load(commit, "djot.el")
        if driver:
            load(commit, "djot-incremental.el")
            # The older benchmark inferred the marker count from index lengths.
            load(driver, "bench/bench-edit.el")
            guide = "spec/djot/doc/syntax.md"
            target = Path(tmp) / guide
            target.parent.mkdir(parents=True)
            target.write_bytes(git("show", f"{driver}:{guide}"))
        command.extend(["-l", HERE / "handoff.el", "--eval",
                        f"(djot-handoff-{name} {'t' if changed else 'nil'})"])
        print(f"{name} {commit[:7]}", file=sys.stderr, flush=True)
        subprocess.run(command, cwd=tmp, check=True, timeout=60)


def vector_objects():
    """Report local availability. Never fetch or run experimental code."""
    with (ROOT / "docs/history/throughput.csv").open(encoding="utf-8") as stream:
        row = next(r for r in csv.DictReader(stream) if r["series"] == "codex/event-vector")
    for field, kind in (("commit", "commit"), ("djot_el_blob", "blob")):
        oid = row[field]
        result = subprocess.run(["git", "cat-file", "-t", oid], cwd=ROOT,
                                env=dict(os.environ, GIT_NO_LAZY_FETCH="1"),
                                capture_output=True)
        found = result.returncode == 0 and result.stdout.strip() == kind.encode()
        print(f"{kind} {oid}: {'present' if found else 'unavailable'}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable, as in test/ci.py")
    args = parser.parse_args()
    emacs = check.find_emacs(args.emacs)
    commits = git("rev-list", "--first-parent", "--reverse", CHECKOUT).decode().splitlines()
    if len(commits) != 100:
        sys.exit("Expected the full first-parent history through d81e236")
    # Use the index's one-based numbers and the handoff revision as a control.
    for n in (1, 2, 3, 4):
        probe(emacs, commits[n - 1], "pull", n == 4)
    for n in (1, 47, 48, 50, 51, 100):
        probe(emacs, commits[n - 1], "image", n >= 48)
    counter_revision = commits[84 - 1]
    for n in (83, 84):
        probe(emacs, commits[n - 1], "edit", n == 84, driver=counter_revision)
    vector_objects()


if __name__ == "__main__":
    main()
