# SPDX-License-Identifier: MIT
"""Unit and subprocess integration tests for the FV8 mutation framework."""

from __future__ import annotations

from dataclasses import replace
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import fv_mutations as fm


class MutationCatalogTests(unittest.TestCase):
    def test_unique_ids_and_valid_metadata(self):
        ids = [m.id for m in fm.MUTATIONS]
        self.assertEqual(len(ids), len(set(ids)), "Duplicate mutation IDs")
        valid_stages = {"FV1", "FV2", "FV3", "FV4", "FV5", "FV6", "FV7", "LEAN"}
        valid_cats = {"correctness", "state", "cost", "lean"}
        for m in fm.MUTATIONS:
            self.assertIn(m.stage, valid_stages)
            self.assertIn(m.category, valid_cats)
            self.assertIn(m.kind, {"elisp", "lean"})
            self.assertTrue(m.property.strip(), f"{m.id} missing property")
            if m.kind == "elisp":
                self.assertTrue(m.suites, f"{m.id} missing suites")
                self.assertTrue(m.selector, f"{m.id} missing ERT selector")
                if m.expected_status == fm.STATUS_KILLED:
                    self.assertTrue(
                        m.expected_tests, f"{m.id} missing expected_tests"
                    )
            else:
                self.assertTrue(
                    m.expected_theorems, f"{m.id} missing expected_theorems"
                )
            if m.expected_status == fm.STATUS_EQUIVALENT:
                self.assertTrue(m.rationale.strip(), f"{m.id} missing rationale")

    def test_every_mutation_matches_uniquely_within_declared_symbol(self):
        for m in fm.MUTATIONS:
            path = fm.ROOT / m.file
            self.assertTrue(path.is_file(), f"{m.id}: missing {m.file}")
            text = path.read_text(encoding="utf-8")
            patched, err = fm.apply_scoped_patch(
                text, m.before, m.after, m.kind, m.symbol
            )
            self.assertIsNotNone(
                patched, f"{m.id} ({m.file}:{m.symbol}): {err}"
            )
            self.assertNotEqual(patched, text, f"{m.id}: patch was no-op")

    def test_expected_tests_and_theorems_exist_in_sources(self):
        import re

        for m in fm.MUTATIONS:
            if m.kind == "elisp" and m.expected_tests:
                defined: set[str] = set()
                for s in m.suites:
                    stxt = (fm.ROOT / s).read_text(encoding="utf-8")
                    defined.update(re.findall(r"^\(ert-deftest\s+(\S+)", stxt, re.M))
                for tname in m.expected_tests:
                    self.assertIn(
                        tname,
                        defined,
                        f"{m.id}: expected test {tname!r} not in {m.suites}",
                    )
            elif m.kind == "lean" and m.expected_theorems:
                decls = fm.parse_lean_declarations(
                    (fm.ROOT / m.file).read_text(encoding="utf-8")
                )
                proof_names = {d.name for d in decls if d.kind == "proof"}
                for thm in m.expected_theorems:
                    if thm != "*":
                        self.assertIn(
                            thm,
                            proof_names,
                            f"{m.id}: expected theorem {thm!r} not in {m.file}",
                        )


class ScopedPatchTests(unittest.TestCase):
    def test_apply_unique_patch_guards(self):
        self.assertIsNone(fm.apply_unique_patch("abc", "x", "y")[0])
        self.assertIn("0 matches", fm.apply_unique_patch("abc", "x", "y")[1])
        self.assertIsNone(fm.apply_unique_patch("aba", "a", "z")[0])
        self.assertIn("2 matches", fm.apply_unique_patch("aba", "a", "z")[1])
        self.assertIsNone(fm.apply_unique_patch("abc", "a", "a")[0])
        self.assertEqual(fm.apply_unique_patch("abc", "b", "B"), ("aBc", ""))

    def test_elisp_scoped_patch_respects_symbol_boundary(self):
        src = (
            "(defun foo (x)\n  (+ x 1))\n\n"
            "(defun bar (x)\n  (+ x 1))\n"
        )
        # Snippet occurs twice in file, but once inside `bar`.
        patched, err = fm.apply_scoped_patch(
            src, "(+ x 1)", "(+ x 2)", "elisp", "bar"
        )
        self.assertEqual(err, "")
        self.assertIn("(defun foo (x)\n  (+ x 1))", patched)
        self.assertIn("(defun bar (x)\n  (+ x 2))", patched)
        # Missing symbol is rejected.
        self.assertIsNone(
            fm.apply_scoped_patch(src, "(+ x 1)", "(+ x 2)", "elisp", "baz")[0]
        )
        # Snippet outside declared symbol is rejected.
        src2 = "(defun foo (x) (+ x 1))\n(defun bar (x) (- x 1))\n"
        self.assertIsNone(
            fm.apply_scoped_patch(src2, "(+ x 1)", "(+ x 2)", "elisp", "bar")[0]
        )

    def test_lean_scoped_patch_and_declaration_parsing(self):
        src = (
            "import Std\n\n"
            "def f (x : Nat) : Nat := x + 1\n\n"
            "theorem t : f 0 = 1 := rfl\n"
        )
        decls = fm.parse_lean_declarations(src)
        by_name = {d.name: d for d in decls}
        self.assertEqual(by_name["f"].kind, "definition")
        self.assertEqual(by_name["t"].kind, "proof")
        patched, err = fm.apply_scoped_patch(src, "x + 1", "x + 2", "lean", "f")
        self.assertEqual(err, "")
        self.assertIn("def f (x : Nat) : Nat := x + 2", patched)
        # Cannot patch inside `t` when symbol is `f`.
        self.assertIsNone(
            fm.apply_scoped_patch(src, "f 0 = 1", "f 0 = 2", "lean", "f")[0]
        )


class StrictClassifierTests(unittest.TestCase):
    def _rec(
        self,
        name: str,
        *,
        passed: bool = True,
        skipped: bool = False,
        cond: str | None = None,
        bt: list[str] | None = None,
    ) -> dict:
        if skipped:
            return {
                "name": name,
                "type": "ert-test-skipped",
                "expected": True,
                "cond_sym": None,
                "cond_data": None,
                "bt": [],
            }
        if passed:
            return {
                "name": name,
                "type": "ert-test-passed",
                "expected": True,
                "cond_sym": None,
                "cond_data": None,
                "bt": [],
            }
        return {
            "name": name,
            "type": "ert-test-failed",
            "expected": False,
            "cond_sym": cond,
            "cond_data": "(\"boom\")",
            "bt": bt or [],
        }

    def test_elisp_rejects_invalid_timeout_infra_and_unexpected_errors(self):
        ok_sum = "Ran 2 tests, 2 results as expected, 0 unexpected\n"
        fail_sum = "Ran 2 tests, 1 results as expected, 1 unexpected\n"
        # Compile timeout -> Timeout (NOT Invalid).
        st, _, _, _ = fm.classify_elisp_structured(
            None, "", "", False, False, True, None, None
        )
        self.assertEqual(st, fm.STATUS_TIMEOUT)
        # ERT timeout -> Timeout.
        st, _, _, _ = fm.classify_elisp_structured(
            None, "", "", True, True, False, True, None
        )
        self.assertEqual(st, fm.STATUS_TIMEOUT)
        # Compile failure -> Invalid.
        st, _, _, _ = fm.classify_elisp_structured(
            1, "", "", False, False, False, None, None
        )
        self.assertEqual(st, fm.STATUS_INVALID)
        # Unchanged bytecode -> Invalid.
        st, _, _, _ = fm.classify_elisp_structured(
            0, ok_sum, "", False, True, False, False,
            [self._rec("t1"), self._rec("t2")],
        )
        self.assertEqual(st, fm.STATUS_INVALID)
        # No batch evidence: cannot distinguish a broken harness from bad Lisp.
        st, _, _, _ = fm.classify_elisp_structured(
            255, "", "End of file", False, True, False, True, None
        )
        self.assertEqual(st, fm.STATUS_INFRA)
        # Summary present but JSON missing -> Infrastructure error.
        st, _, _, _ = fm.classify_elisp_structured(
            1, fail_sum, "", False, True, False, True, None
        )
        self.assertEqual(st, fm.STATUS_INFRA)
        # 0 tests -> Infrastructure error.
        st, _, _, _ = fm.classify_elisp_structured(
            0, "Ran 0 tests, 0 results as expected, 0 unexpected\n", "",
            False, True, False, True, [],
        )
        self.assertEqual(st, fm.STATUS_INFRA)
        # Skipped test -> Infrastructure error.
        st, _, _, _ = fm.classify_elisp_structured(
            0, "Ran 2 tests, 1 results as expected, 0 unexpected, 1 skipped\n", "",
            False, True, False, True, [self._rec("t1"), self._rec("t2", skipped=True)],
        )
        self.assertEqual(st, fm.STATUS_INFRA)
        # Unexpected failure with missing test name -> Infrastructure error.
        st, _, _, _ = fm.classify_elisp_structured(
            1, fail_sum, "", False, True, False, True,
            [self._rec("t1"), {"name": "", "type": "ert-test-failed", "expected": False, "cond_sym": "ert-test-failed", "bt": []}],
        )
        self.assertEqual(st, fm.STATUS_INFRA)
        # Exit code inconsistent with 0 unexpected -> Infrastructure error.
        st, _, _, _ = fm.classify_elisp_structured(
            1, ok_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("t2")],
        )
        self.assertEqual(st, fm.STATUS_INFRA)
        # Unexpected runtime signal (file-missing) -> Invalid (NOT Killed).
        st, _, _, _ = fm.classify_elisp_structured(
            1, fail_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("djot-fv-cost-index-ops", passed=False, cond="file-missing", bt=["signal", "djot--edit-locate"])],
            expected_tests=("djot-fv-cost-index-ops",),
        )
        self.assertEqual(st, fm.STATUS_INVALID)
        # Harness error (no-catch) -> Infrastructure error (NOT Killed).
        st, _, _, _ = fm.classify_elisp_structured(
            1, fail_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("djot-fv-inline-boundaries", passed=False, cond="no-catch", bt=["throw", "djot-fv--drive"])],
            expected_tests=("djot-fv-inline-boundaries",),
        )
        self.assertEqual(st, fm.STATUS_INFRA)
        # Production bare (error ...) -> Invalid (NOT Killed).
        st, _, _, _ = fm.classify_elisp_structured(
            1, fail_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("djot-fv-cost-index-ops", passed=False, cond="error", bt=["error", "djot--edit-locate"])],
            expected_tests=("djot-fv-cost-index-ops",),
        )
        self.assertEqual(st, fm.STATUS_INVALID)
        # Mixed failure: one valid property failure + one no-catch -> Infrastructure error!
        mixed_sum = "Ran 2 tests, 0 results as expected, 2 unexpected\n"
        st, _, failed, detail = fm.classify_elisp_structured(
            1, mixed_sum, "", False, True, False, True,
            [
                self._rec("djot-fv-inline-dispatch", passed=False, cond="djot-fv-failure", bt=["signal", "djot-fv--inline-batch"]),
                self._rec("djot-fv-inline-boundaries", passed=False, cond="no-catch", bt=["throw"]),
            ],
            expected_tests=("djot-fv-inline-dispatch",),
        )
        self.assertEqual(st, fm.STATUS_INFRA)
        self.assertEqual(len(failed), 2)
        self.assertIn("no-catch", detail)
        self.assertIn("djot-fv-inline-dispatch", detail)
        # Valid failure in wrong test name -> Invalid (NOT Killed).
        st, _, _, detail = fm.classify_elisp_structured(
            1, fail_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("wrong-test", passed=False, cond="ert-test-failed")],
            expected_tests=("expected-test",),
        )
        self.assertEqual(st, fm.STATUS_INVALID)
        self.assertIn("outside expected_tests", detail)

    def test_elisp_valid_property_failures_and_reachability_equivalence(self):
        fail_sum = "Ran 2 tests, 1 results as expected, 1 unexpected\n"
        ok_sum = "Ran 2 tests, 2 results as expected, 0 unexpected\n"
        for cond, bt in [
            ("ert-test-failed", ["ert-fail"]),
            ("djot-fv-failure", ["signal", "djot-fv--inline-batch"]),
        ]:
            st, _, failed, _ = fm.classify_elisp_structured(
                1, fail_sum, "", False, True, False, True,
                [self._rec("t1"), self._rec("t2", passed=False, cond=cond, bt=bt)],
                expected_tests=("t2",),
            )
            self.assertEqual(st, fm.STATUS_KILLED, f"cond={cond} bt={bt}")
            self.assertEqual(failed, ["t2"])
        # Reachability vs Equivalence separation:
        # 1. Equivalent + reached=False -> Unreached (NEVER Equivalent!).
        st, _, _, _ = fm.classify_elisp_structured(
            0, ok_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("t2")],
            expected_status=fm.STATUS_EQUIVALENT,
            rationale="same output",
            reached=False,
        )
        self.assertEqual(st, fm.STATUS_UNREACHED)
        # 2. Equivalent + reached="unknown" -> Survived (cannot claim Equivalent).
        st, _, _, _ = fm.classify_elisp_structured(
            0, ok_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("t2")],
            expected_status=fm.STATUS_EQUIVALENT,
            rationale="same output",
            reached="unknown",
        )
        self.assertEqual(st, fm.STATUS_SURVIVED)
        # 3. Equivalent + reached=True + rationale -> Equivalent.
        st, _, _, _ = fm.classify_elisp_structured(
            0, ok_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("t2")],
            expected_status=fm.STATUS_EQUIVALENT,
            rationale="same output",
            reached=True,
        )
        self.assertEqual(st, fm.STATUS_EQUIVALENT)
        # 4. Normal mutant passing with reached=False -> Unreached.
        st, _, _, _ = fm.classify_elisp_structured(
            0, ok_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("t2")],
            reached=False,
        )
        self.assertEqual(st, fm.STATUS_UNREACHED)
        # 5. Normal mutant passing with reached=True -> Survived.
        st, _, _, _ = fm.classify_elisp_structured(
            0, ok_sum, "", False, True, False, True,
            [self._rec("t1"), self._rec("t2")],
            reached=True,
        )
        self.assertEqual(st, fm.STATUS_SURVIVED)

    def test_contradictory_or_malformed_evidence_never_scores(self):
        summary = "Ran 1 tests, 0 results as expected, 1 unexpected"
        failure = self._rec("a", passed=False, cond="ert-test-failed")
        for code, log, records in [
            (2, summary, [failure]), (255, summary, [failure]),
            (1, summary.replace("0 results", "1 results"), [failure]),
            (1, summary, [None]), (1, summary, [{}]),
            (1, summary, [{**failure, "type": "ert-test-passed"}]),
            (1, summary, [{**failure, "expected": "false"}]),
            (1, summary, [{**failure, "cond_data": None}]),
            (1, summary + "\n" + summary, [failure]),
            (1, "Ran 2 tests, 1 results as expected, 1 unexpected",
             [failure, self._rec("a")]),
        ]:
            with self.subTest(code=code, log=log, records=records):
                st = fm.classify_elisp_structured(
                    code, log, "", False, True, False, True, records, ("a",)
                )[0]
                self.assertEqual(st, fm.STATUS_INFRA)
        mixed = [failure, {**failure, "name": "extra"}]
        st = fm.classify_elisp_structured(
            1, "Ran 2 tests, 0 results as expected, 2 unexpected", "",
            False, True, False, True, mixed, ("a",)
        )[0]
        self.assertEqual(st, fm.STATUS_INVALID)
        for frames in [[], ["signal", "djot-fv-check"], ["error", "handler-bind-1"]]:
            st = fm.classify_elisp_structured(
                1, summary, "", False, True, False, True,
                [self._rec("a", passed=False, cond="error", bt=frames)], ("a",)
            )[0]
            self.assertEqual(st, fm.STATUS_INVALID)

    def test_controls_and_reachability_require_healthy_matching_batches(self):
        m = next(m for m in fm.MUTATIONS if m.id == "FV6-EQ1")
        summary = "Ran 1 tests, 1 results as expected, 0 unexpected"
        ok = (0, summary, "", False, None, {"records": [self._rec("a")]})
        hits = {"entry_count": 2, "reach_count": 1, "reach_ok": True}
        for probe, state in [
            ((None, "", "", True, None, None), fm.STATUS_TIMEOUT),
            ((None, "", "", False, "launch error", None), fm.STATUS_INFRA),
            ((0, summary, "", False, None, {**hits, "records": [None]}), fm.STATUS_INFRA),
            ((0, summary, "", False, None, {**hits, "records": [self._rec("b")]}),
             fm.STATUS_INFRA),
            ((0, summary, "", False, None,
              {**hits, "entry_count": 0, "records": [self._rec("a")]}), fm.STATUS_INFRA),
        ]:
            with self.subTest(probe=probe), mock.patch.object(
                fm, "_run_ert_structured", side_effect=[ok, ok, probe]
            ):
                rows, info, err = fm.run_elisp_mutations(
                    fm.ROOT, "mock", [m], ("el",), 10
                )
                self.assertIsNone(err)
                self.assertEqual(rows[0].status, state)
                self.assertIsNone(rows[0].reach_count)
        with mock.patch.object(fm, "_run_ert_structured", return_value=(
            0, summary, "", False, None, {"records": [None]}
        )) as batch:
            rows, info, err = fm.run_elisp_mutations(fm.ROOT, "mock", [m], ("el",), 10)
            self.assertEqual(batch.call_count, 1)
            self.assertEqual(rows, [])
            self.assertTrue(err)
            self.assertFalse(info["checked"])

    def test_lean_classifier_distinguishes_def_error_proof_fail_and_infra(self):
        # 7 -> "oops" (definition type error) vs 7 -> 8 (proof obligation failure)
        src_oops = 'import Std\ndef number : Nat := "oops"\ntheorem correct : number = 7 := rfl\n'
        diag_oops = (
            'Oops.lean:2:20: error: type mismatch\n  "oops"\nhas type\n  String\n'
            'Oops.lean:3:0: error: Not a definitional equality\n'
        )
        st, _, detail = fm.classify_lean_outcome(
            1, "", diag_oops, False, patched_source=src_oops,
            expected_theorems=("correct",),
        )
        self.assertEqual(st, fm.STATUS_INVALID)
        self.assertIn("def number", detail)

        src_8 = "import Std\ndef number : Nat := 8\ntheorem correct : number = 7 := rfl\n"
        diag_8 = (
            "Eight.lean:3:0: error: Not a definitional equality\n"
            "Eight.lean:3:32: error: type mismatch\n"
        )
        st, _, detail = fm.classify_lean_outcome(
            1, "", diag_8, False, patched_source=src_8,
            expected_theorems=("correct",),
        )
        self.assertEqual(st, fm.STATUS_KILLED)
        self.assertIn("correct", detail)

        # Proof failure in unexpected theorem -> Invalid.
        st, _, _ = fm.classify_lean_outcome(
            1, "", diag_8, False, patched_source=src_8,
            expected_theorems=("other_thm",),
        )
        self.assertEqual(st, fm.STATUS_INVALID)

        # No diagnostics + non-zero exit -> Infrastructure error (NOT Killed).
        st, _, _ = fm.classify_lean_outcome(1, "", "", False, patched_source=src_8)
        self.assertEqual(st, fm.STATUS_INFRA)

        # File open error -> Infrastructure error (NOT Killed).
        st, _, _ = fm.classify_lean_outcome(
            1, "", "error: failed to open file 'missing.lean'", False
        )
        self.assertEqual(st, fm.STATUS_INFRA)

        # Syntax error -> Invalid.
        st, _, _ = fm.classify_lean_outcome(
            1, "", "Foo.lean:10:2: error: expected token", False
        )
        self.assertEqual(st, fm.STATUS_INVALID)

        # Timeout -> Timeout.
        st, _, _ = fm.classify_lean_outcome(None, "", "", True)
        self.assertEqual(st, fm.STATUS_TIMEOUT)

        # Accepted -> Survived.
        st, _, _ = fm.classify_lean_outcome(0, "", "", False, patched_source=src_8)
        self.assertEqual(st, fm.STATUS_SURVIVED)


class FilterAndCLITests(unittest.TestCase):
    def test_filter_mutations_and_reject_unknown_ids(self):
        el_only, unk = fm.filter_mutations(fm.MUTATIONS)
        self.assertEqual(unk, [])
        self.assertTrue(all(m.kind == "elisp" for m in el_only))
        with_lean, unk = fm.filter_mutations(fm.MUTATIONS, include_lean=True)
        self.assertEqual(unk, [])
        self.assertEqual(len(with_lean), len(fm.MUTATIONS))
        lean_only, unk = fm.filter_mutations(fm.MUTATIONS, lean_only=True)
        self.assertEqual(unk, [])
        self.assertTrue(all(m.kind == "lean" for m in lean_only))
        by_id, unk = fm.filter_mutations(fm.MUTATIONS, ids=["FV4-07,LEAN-05"])
        self.assertEqual(unk, [])
        self.assertEqual([m.id for m in by_id], ["FV4-07", "LEAN-05"])
        # Mixed valid and unknown ID MUST fail loudly, not silently skip.
        sel, unk = fm.filter_mutations(fm.MUTATIONS, ids=["FV4-07,BOGUS-99"])
        self.assertEqual(sel, [])
        self.assertEqual(unk, ["id:BOGUS-99"])

    def test_missing_tools_return_controlled_infra_exit_code_and_json(self):
        with tempfile.TemporaryDirectory() as td:
            jpath = Path(td) / "missing_emacs.json"
            rc = fm.main(
                ["--id", "FV4-07", "--emacs", str(Path(td) / "no-such-emacs.exe"),
                 "--json", str(jpath)]
            )
            self.assertEqual(rc, 2)
            data = json.loads(jpath.read_text(encoding="utf-8"))
            self.assertEqual(data["status"], fm.STATUS_INFRA)
            self.assertEqual(data["counts"], {})
            self.assertFalse(data["auditable"])
            self.assertFalse(data["baseline_checked"])

            jpath2 = Path(td) / "missing_lean.json"
            rc2 = fm.main(
                ["--id", "LEAN-01", "--lean-only",
                 "--lean", str(Path(td) / "no-such-lean.exe"),
                 "--json", str(jpath2)]
            )
            self.assertEqual(rc2, 2)
            data2 = json.loads(jpath2.read_text(encoding="utf-8"))
            self.assertEqual(data2["status"], fm.STATUS_INFRA)

            # Mixed valid + invalid ID via CLI returns 2.
            rc3 = fm.main(["--id", "FV4-07,NOPE-1"])
            self.assertEqual(rc3, 2)

    def test_cli_replaces_stale_report_on_invalid_or_empty_selection(self):
        with tempfile.TemporaryDirectory() as td:
            dst = Path(td) / "report.json"
            for args in (["--id", "FV1-01,bad"], ["--stage", "FV1", "--id", "FV2-01"]):
                dst.write_text('{"stale":true}', encoding="utf-8")
                self.assertEqual(fm.main([*args, "--json", str(dst)]), 2)
                result = json.loads(dst.read_text(encoding="utf-8"))
                self.assertEqual(result["status"], fm.STATUS_INFRA)
                self.assertFalse(result["baseline_checked"])
                self.assertFalse(result["auditable"])
                self.assertEqual(result["results"], [])

    def test_timeout_and_baseline_block_paths(self):
        # Lean baseline timeout blocks subsequent mutations with controlled error.
        lmut = next(m for m in fm.MUTATIONS if m.id == "LEAN-01")
        with mock.patch.object(
            fm,
            "_run_subprocess_safe",
            return_value=(None, "", "", True, None),
        ):
            res, binfo, err = fm.run_lean_mutations(
                fm.ROOT, "lean-mock", [lmut], 5
            )
            self.assertEqual(res, [])
            self.assertEqual(binfo["status"], fm.STATUS_TIMEOUT)
            self.assertIn("timed out", err or "")

        # Byte-compile timeout on a mutant yields Timeout (not Invalid).
        emut = next(m for m in fm.MUTATIONS if m.id == "FV4-07")
        call_n = {"n": 0}

        def fake_compile(emacs, cwd, rel_files, timeout):
            call_n["n"] += 1
            if call_n["n"] == 1:
                # Baseline compile succeeds; write stub .elc files.
                for rel in rel_files:
                    (cwd / (rel + "c")).write_bytes(b"base")
                return True, False, 0, "", None
            return False, True, None, "", None

        with mock.patch.object(fm, "_byte_compile", side_effect=fake_compile):
            res, _, err = fm.run_elisp_mutations(
                fm.ROOT, "emacs-mock", [emut], ("elc",), 5, skip_baseline=True
            )
            self.assertIsNone(err)
            self.assertEqual(len(res), 1)
            self.assertEqual(res[0].status, fm.STATUS_TIMEOUT)
            self.assertIn("byte-compilation timed out", res[0].detail)


class SubprocessIntegrationTests(unittest.TestCase):
    """Real batch Emacs integration tests (no Lean dependency in default CI)."""

    @classmethod
    def setUpClass(cls):
        emacs, err = fm.resolve_emacs_safe(None)
        if err or not emacs:
            raise unittest.SkipTest(f"Emacs unavailable: {err}")
        cls.emacs = emacs

    def test_real_file_missing_mutation_classified_invalid_not_killed(self):
        mut = fm.Mutation(
            id="INT-FMISS",
            stage="FV7",
            category="cost",
            file="djot-incremental.el",
            symbol="djot--edit-locate",
            property="Index locate binary search step bound",
            summary="Inject unexpected file-missing runtime signal",
            before="(let ((lo 0) (hi (length index)) (shift 0) selected)",
            after=(
                "(when (= (length index) 16)\n"
                "    (signal 'file-missing '(\"probe: fixture not available\")))\n"
                "  (let ((lo 0) (hi (length index)) (shift 0) selected)"
            ),
            suites=("test/djot-fv-cost.el",),
            selector="^djot-fv-cost-index-ops$",
            expected_tests=("djot-fv-cost-index-ops",),
        )
        res, binfo, err = fm.run_elisp_mutations(
            fm.ROOT, self.emacs, [mut], ("elc",), 60
        )
        self.assertIsNone(err)
        self.assertEqual(binfo["status"], "passed")
        self.assertEqual(len(res), 1)
        self.assertEqual(res[0].status, fm.STATUS_INVALID)
        self.assertIn("file-missing", res[0].detail)

    def test_real_prod_bare_error_in_clone_classified_invalid(self):
        mut = fm.Mutation(
            id="INT-PROD-ERR",
            stage="FV7",
            category="cost",
            file="djot-incremental.el",
            symbol="djot--edit-locate",
            property="Index locate binary search step bound",
            summary="Inject unexpected bare (error ...) inside production function",
            before="(let ((lo 0) (hi (length index)) (shift 0) selected)",
            after=(
                "(when (= (length index) 16)\n"
                "    (error \"unexpected internal boom\"))\n"
                "  (let ((lo 0) (hi (length index)) (shift 0) selected)"
            ),
            suites=("test/djot-fv-cost.el",),
            selector="^djot-fv-cost-index-ops$",
            expected_tests=("djot-fv-cost-index-ops",),
        )
        res, _, err = fm.run_elisp_mutations(
            fm.ROOT, self.emacs, [mut], ("elc",), 60
        )
        self.assertIsNone(err)
        self.assertEqual(res[0].status, fm.STATUS_INVALID)
        self.assertIn("djot-fv-clone--edit-locate", res[0].detail)

    def test_real_wrong_expected_test_rejected_as_invalid(self):
        mut = next(m for m in fm.MUTATIONS if m.id == "FV4-07")
        wrong = fm.Mutation(
            **{**mut.__dict__, "id": "INT-WRONG-TEST", "expected_tests": ("nonexistent-test",)}
        )
        res, _, err = fm.run_elisp_mutations(
            fm.ROOT, self.emacs, [wrong], ("el",), 60
        )
        self.assertIsNone(err)
        self.assertEqual(res[0].status, fm.STATUS_INVALID)
        self.assertIn("outside expected_tests", res[0].detail)

    def test_real_resignal_and_probe_errors_do_not_score(self):
        by_id = {m.id: m for m in fm.MUTATIONS}
        newline = by_id["FV6-06"]
        prod = replace(newline, id="production-error", after=(
            '  (when flushed (error "resource missing"))\n' + newline.before
        ))
        broken = replace(by_id["FV6-EQ1"], id="probe-error",
                         reach_expr='(if (> fv8-reach-count 0) (error "probe") t)')
        rows, _, err = fm.run_elisp_mutations(
            fm.ROOT, self.emacs, [prod, broken], ("el", "elc"), 60
        )
        self.assertIsNone(err)
        self.assertEqual([r.status for r in rows], [fm.STATUS_INVALID] * 2 +
                         [fm.STATUS_INFRA] * 2)
        for r in rows[2:]:
            self.assertEqual(r.stage_exit_codes["reach_probe"], 1)
            self.assertTrue(r.probe_diagnostics)
            self.assertIsNone(r.reach_count)

    def test_real_entry_is_not_branch_evidence(self):
        base = next(m for m in fm.MUTATIONS if m.id == "FV6-EQ1")
        entry = replace(base, before='(format "<h%d" lvl)',
                        after='(concat "<h" (number-to-string lvl))', reach_expr="")
        guarded = replace(entry, id="guard", reach_expr="(> (car args) 6)")
        rows, _, err = fm.run_elisp_mutations(
            fm.ROOT, self.emacs, [entry, guarded], ("el",), 60
        )
        self.assertIsNone(err)
        self.assertGreater(rows[0].entry_count, 0)
        self.assertEqual(rows[0].status, fm.STATUS_SURVIVED)
        self.assertEqual(rows[0].reached, "unknown")
        self.assertEqual(rows[1].status, fm.STATUS_UNREACHED)
        self.assertEqual(rows[1].reach_count, 0)

    def test_cli_retains_elisp_evidence_if_lean_missing(self):
        with tempfile.TemporaryDirectory() as td:
            dst = Path(td) / "report.json"
            rc = fm.main(["--id", "FV6-EQ1,LEAN-01", "--mode", "el",
                          "--emacs", self.emacs, "--lean", str(dst.with_suffix(".exe")),
                          "--timeout", "55", "--skip-baseline", "--json", str(dst)])
            result = json.loads(dst.read_text(encoding="utf-8"))
            self.assertEqual(rc, 2)
            self.assertFalse(result["auditable"])
            self.assertEqual(result["total"], 1)
            self.assertEqual(result["counts"], {"Equivalent": 1})
            self.assertIn("test/djot-fv-events.el", result["source_hashes"])
            self.assertIn("test/fv_mutations.py", result["source_hashes"])
            self.assertIn("before", result["specifications"]["FV6-EQ1"])
            self.assertEqual(result["results"][0]["repro_argv"][-3:],
                             ["--timeout", "55", "--skip-baseline"])

    def test_real_true_positive_and_reached_equivalent_via_cli(self):
        with tempfile.TemporaryDirectory() as td:
            jpath = Path(td) / "int_report.json"
            rc = fm.main(
                [
                    "--id",
                    "FV2-02,FV6-EQ1",
                    "--mode",
                    "elc",
                    "--emacs",
                    self.emacs,
                    "--json",
                    str(jpath),
                ]
            )
            self.assertEqual(rc, 0)
            data = json.loads(jpath.read_text(encoding="utf-8"))
            self.assertTrue(data["auditable"])
            self.assertTrue(data["baseline_checked"])
            by_id = {r["id"]: r for r in data["results"]}
            # FV2-02 must now kill cleanly without any no-catch harness error.
            self.assertEqual(by_id["FV2-02"]["status"], fm.STATUS_KILLED)
            self.assertTrue(by_id["FV2-02"]["reached"])
            # FV6-EQ1 must prove real H6 reachability (> 0 hits) and Equivalent.
            self.assertEqual(by_id["FV6-EQ1"]["status"], fm.STATUS_EQUIVALENT)
            self.assertTrue(by_id["FV6-EQ1"]["reached"])
            self.assertGreater(by_id["FV6-EQ1"]["reach_count"], 0)

    def test_real_lean_def_error_vs_proof_failure_when_enabled(self):
        if os.environ.get("DJOT_FV8_TEST_LEAN") != "1":
            self.skipTest("Set DJOT_FV8_TEST_LEAN=1 to run real Lean integration test")
        lean = fm.find_lean(None)
        self.assertIsNotNone(lean, "Lean executable not found")
        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            base_src = "import Std\ndef number : Nat := 7\ntheorem correct : number = 7 := rfl\n"
            f_oops = tdir / "Oops.lean"
            s_oops = base_src.replace("7", '"oops"', 1)
            f_oops.write_text(s_oops, encoding="utf-8", newline="\n")
            p1 = subprocess.run(
                [lean, "-DwarningAsError=true", str(f_oops)],
                capture_output=True, text=True, encoding="utf-8", errors="replace",
            )
            st1, _, d1 = fm.classify_lean_outcome(
                p1.returncode, p1.stdout, p1.stderr, False,
                patched_source=s_oops, expected_theorems=("correct",),
            )
            self.assertEqual(st1, fm.STATUS_INVALID, d1)

            f_8 = tdir / "Eight.lean"
            s_8 = base_src.replace("7", "8", 1)
            f_8.write_text(s_8, encoding="utf-8", newline="\n")
            p2 = subprocess.run(
                [lean, "-DwarningAsError=true", str(f_8)],
                capture_output=True, text=True, encoding="utf-8", errors="replace",
            )
            st2, _, d2 = fm.classify_lean_outcome(
                p2.returncode, p2.stdout, p2.stderr, False,
                patched_source=s_8, expected_theorems=("correct",),
            )
            self.assertEqual(st2, fm.STATUS_KILLED, d2)


if __name__ == "__main__":
    unittest.main()
