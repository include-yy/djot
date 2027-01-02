# SPDX-License-Identifier: MIT
"""Unit tests for test/ci.py sharding and coarse scope classification."""

from __future__ import annotations

from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

import ci


def _collect_ids(suite):
    ids = []
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            ids.extend(_collect_ids(item))
        else:
            ids.append(item.id())
    return ids


def _elisp_regex_to_python(pattern):
    return (pattern.replace(r"\(", "(")
            .replace(r"\)", ")")
            .replace(r"\|", "|"))


class ShardingTests(unittest.TestCase):
    def test_ert_shards_partition_suites(self):
        sharded = [suite for _, _, suites, _, _ in ci.ERT_SHARDS
                   for suite in suites]
        expected = list(ci.SUITES[len(ci.PACKAGE_MODULES):])
        self.assertEqual(len(sharded), len(set(sharded)))
        self.assertEqual(set(sharded), set(expected))
        self.assertEqual(
            ci.MODE_MODULES,
            tuple(m for m in ci.PACKAGE_MODULES if m.startswith("djot-mode")),
        )
        self.assertEqual(
            ci.MODE_TESTS,
            tuple(s for s in ci.SUITES if s.startswith("test/djot-mode-")),
        )

    def test_mode_invariant_selector_covers_all_mode_invariants(self):
        text = (ci.ROOT / "test/djot-invariants.el").read_text(encoding="utf-8")
        pattern = re.compile(_elisp_regex_to_python(ci.MODE_INVARIANT_SELECTOR))
        starts = list(re.finditer(r"^\(ert-deftest\s+(\S+)\b", text, re.M))
        self.assertTrue(starts)
        mode_tests = []
        for idx, match in enumerate(starts):
            end = starts[idx + 1].start() if idx + 1 < len(starts) else len(text)
            body = text[match.start():end]
            if "djot-mode" in body:
                mode_tests.append(match.group(1))
        self.assertGreaterEqual(len(mode_tests), 3)
        for name in mode_tests:
            self.assertRegex(name, pattern)

    def test_discover_python_tests_matches_full_discovery(self):
        fast_modules, fv_unit_ids, fv_integ_chunks = ci.discover_python_tests(ci.ROOT)
        self.assertTrue(fast_modules)
        self.assertTrue(fv_unit_ids)
        self.assertTrue(fv_integ_chunks)
        sharded_ids = []
        for mod in fast_modules:
            suite = unittest.TestLoader().loadTestsFromName(mod)
            sharded_ids.extend(_collect_ids(suite))
        sharded_ids.extend(fv_unit_ids)
        for chunk in fv_integ_chunks:
            self.assertTrue(chunk)
            sharded_ids.extend(chunk)

        full_suite = unittest.TestLoader().discover(
            str(ci.ROOT / "test"), pattern="test_*.py"
        )
        full_ids = _collect_ids(full_suite)
        self.assertEqual(len(sharded_ids), len(set(sharded_ids)))
        self.assertEqual(set(sharded_ids), set(full_ids))


class ScopeTests(unittest.TestCase):
    def test_classify_scope(self):
        self.assertEqual(ci.classify_scope([]), "all")
        self.assertEqual(
            ci.classify_scope([
                "README.md",
                "docs/roadmap6.md",
                "spec/conformance.md",
                "test/README.md",
                "NOTES.MD",
                r"docs\a.md",
            ]),
            "docs",
        )
        self.assertEqual(ci.classify_scope(["spec/djot/doc/syntax.md"]), "all")
        self.assertEqual(ci.classify_scope(["spec/djot.js/README.md"]), "all")
        self.assertEqual(
            ci.classify_scope(["djot-mode-nav.el", "test/djot-mode-nav-tests.el"]),
            "mode",
        )
        self.assertEqual(
            ci.classify_scope(["README.md", "djot-mode.el"]),
            "mode",
        )
        for path in (
            "djot.el",
            "djot-html.el",
            "djot-incremental.el",
            "test/ci.py",
            "test/djot-package.el",
            "test/djot-tests.el",
            ".github/workflows/ci.yml",
            "bench/bench-edit.el",
            "spec/clarifications/links.test",
            "LICENSE",
        ):
            self.assertEqual(ci.classify_scope([path]), "all", path)
        self.assertEqual(
            ci.classify_scope(["djot-mode.el", "djot.el"]),
            "all",
        )

    def test_changed_files_git_scenarios(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)

            def git(*args):
                proc = subprocess.run(
                    [
                        "git",
                        "-c", "user.name=Test",
                        "-c", "user.email=test@example.com",
                        "-c", "commit.gpgsign=false",
                        "-c", "core.autocrlf=false",
                        *args,
                    ],
                    cwd=repo,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                if proc.returncode:
                    raise AssertionError(f"git {args} failed: {proc.stderr}")
                return proc.stdout

            git("init")
            (repo / ".gitignore").write_text("*.tmp\n", encoding="utf-8", newline="\n")
            (repo / "djot.el").write_text(";; v1\n", encoding="utf-8", newline="\n")
            (repo / "README.md").write_text("# Doc\n", encoding="utf-8", newline="\n")
            (repo / "djot-mode-nav.el").write_text(";; nav\n", encoding="utf-8", newline="\n")
            git("add", ".gitignore", "djot.el", "README.md", "djot-mode-nav.el")
            git("commit", "-m", "initial")

            self.assertEqual(ci.changed_files(repo), [])
            self.assertEqual(ci.classify_scope(ci.changed_files(repo)), "all")

            # Ignored file should not appear.
            (repo / "scratch.tmp").write_text("ignore\n", encoding="utf-8", newline="\n")
            self.assertEqual(ci.changed_files(repo), [])

            # Untracked, unstaged, and staged changes.
            (repo / "docs").mkdir()
            (repo / "docs/note.md").write_text("# Note\n", encoding="utf-8", newline="\n")
            (repo / "README.md").write_text("# Doc v2\n", encoding="utf-8", newline="\n")
            (repo / "djot-mode-nav.el").write_text(";; nav v2\n", encoding="utf-8", newline="\n")
            git("add", "djot-mode-nav.el")
            self.assertEqual(
                ci.changed_files(repo),
                ["README.md", "djot-mode-nav.el", "docs/note.md"],
            )
            self.assertEqual(ci.classify_scope(ci.changed_files(repo)), "mode")

            git("add", "README.md", "docs/note.md")
            git("commit", "-m", "docs and mode")

            # Explicit REF and commit range checks.
            self.assertEqual(
                ci.changed_files(repo, "HEAD~1"),
                ["README.md", "djot-mode-nav.el", "docs/note.md"],
            )
            self.assertEqual(
                ci.changed_files(repo, "HEAD~1..HEAD"),
                ["README.md", "djot-mode-nav.el", "docs/note.md"],
            )

            # Rename from core file to doc must report both paths (--no-renames).
            git("mv", "djot.el", "docs/moved.md")
            renamed = ci.changed_files(repo)
            self.assertIn("djot.el", renamed)
            self.assertIn("docs/moved.md", renamed)
            self.assertEqual(ci.classify_scope(renamed), "all")

            with self.assertRaises(RuntimeError):
                ci.changed_files(repo, "nonexistent-ref-12345")

    def test_cli_rejects_conflicting_scope_and_changed(self):
        proc = subprocess.run(
            [sys.executable, "-B", "test/ci.py", "--scope", "docs", "--changed"],
            cwd=ci.ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("--scope and --changed cannot be used together", proc.stderr)


if __name__ == "__main__":
    unittest.main()
