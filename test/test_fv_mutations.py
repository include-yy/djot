# SPDX-License-Identifier: MIT
"""Unit tests for the FV8 reproducible mutation framework."""

import unittest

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
            if m.kind == "elisp":
                self.assertTrue(m.suites, f"{m.id} missing suites")
                self.assertTrue(m.selector, f"{m.id} missing ERT selector")

    def test_every_mutation_matches_uniquely_in_checkout(self):
        for m in fm.MUTATIONS:
            path = fm.ROOT / m.file
            self.assertTrue(path.is_file(), f"{m.id}: missing {m.file}")
            text = path.read_text(encoding="utf-8")
            patched, err = fm.apply_unique_patch(text, m.before, m.after)
            self.assertIsNotNone(patched, f"{m.id} ({m.file}): {err}")
            self.assertNotEqual(patched, text, f"{m.id}: patch was no-op")


class PatchAndClassifierTests(unittest.TestCase):
    def test_apply_unique_patch_guards(self):
        self.assertEqual(fm.apply_unique_patch("abc", "x", "y")[0], None)
        self.assertIn("0 matches", fm.apply_unique_patch("abc", "x", "y")[1])
        self.assertEqual(fm.apply_unique_patch("aba", "a", "z")[0], None)
        self.assertIn("2 matches", fm.apply_unique_patch("aba", "a", "z")[1])
        self.assertEqual(fm.apply_unique_patch("abc", "a", "a")[0], None)
        self.assertEqual(fm.apply_unique_patch("abc", "b", "B"), ("aBc", ""))

    def test_elisp_classifier_never_conflates_invalid_with_killed(self):
        # Compile failure -> Invalid (NOT Killed).
        st, _, _ = fm.classify_elisp_outcome(1, "", "", False, False, None)
        self.assertEqual(st, fm.STATUS_INVALID)
        # Unchanged bytecode -> Invalid (NOT Killed).
        st, _, _ = fm.classify_elisp_outcome(0, "Ran 5 tests, 5 results as expected, 0 unexpected", "", False, True, False)
        self.assertEqual(st, fm.STATUS_INVALID)
        # Load/syntax error without ERT summary -> Invalid (NOT Killed).
        st, _, _ = fm.classify_elisp_outcome(255, "", "End of file during parsing", False, True, True)
        self.assertEqual(st, fm.STATUS_INVALID)
        # Selector matched 0 tests -> Infrastructure error (NOT Survived).
        st, _, _ = fm.classify_elisp_outcome(0, "Ran 0 tests, 0 results as expected, 0 unexpected", "", False, True, True)
        self.assertEqual(st, fm.STATUS_INFRA)
        # Timeout -> Timeout (NOT Killed).
        st, _, _ = fm.classify_elisp_outcome(None, "", "", True, True, True)
        self.assertEqual(st, fm.STATUS_TIMEOUT)
        # Genuine ERT failure -> Killed with failed test names.
        out = (
            "   FAILED  2/5  djot-fv-cost-index-ops (0.01 sec)\n"
            "Ran 5 tests, 4 results as expected, 1 unexpected (2026-12-24)\n"
        )
        st, failed, _ = fm.classify_elisp_outcome(1, out, "", False, True, True)
        self.assertEqual(st, fm.STATUS_KILLED)
        self.assertEqual(failed, ["djot-fv-cost-index-ops"])
        # Clean pass -> Survived (or Equivalent / Unreached when annotated).
        ok_out = "Ran 5 tests, 5 results as expected, 0 unexpected\n"
        self.assertEqual(
            fm.classify_elisp_outcome(0, ok_out, "", False, True, True)[0],
            fm.STATUS_SURVIVED,
        )
        self.assertEqual(
            fm.classify_elisp_outcome(0, ok_out, "", False, True, True, fm.STATUS_EQUIVALENT)[0],
            fm.STATUS_EQUIVALENT,
        )
        self.assertEqual(
            fm.classify_elisp_outcome(0, ok_out, "", False, True, True, fm.STATUS_UNREACHED)[0],
            fm.STATUS_UNREACHED,
        )

    def test_lean_classifier_distinguishes_syntax_vs_proof_failure(self):
        self.assertEqual(
            fm.classify_lean_outcome(0, "", "", False)[0], fm.STATUS_SURVIVED
        )
        self.assertEqual(
            fm.classify_lean_outcome(1, "", "Foo.lean:10:2: error: expected token", False)[0],
            fm.STATUS_INVALID,
        )
        self.assertEqual(
            fm.classify_lean_outcome(1, "", "Foo.lean:10:2: error: unknown identifier 'bar'", False)[0],
            fm.STATUS_INVALID,
        )
        self.assertEqual(
            fm.classify_lean_outcome(1, "", "Foo.lean:40:4: error: unsolved goals", False)[0],
            fm.STATUS_KILLED,
        )
        self.assertEqual(
            fm.classify_lean_outcome(None, "", "", True)[0], fm.STATUS_TIMEOUT
        )

    def test_filter_mutations(self):
        el_only = fm.filter_mutations(fm.MUTATIONS)
        self.assertTrue(all(m.kind == "elisp" for m in el_only))
        with_lean = fm.filter_mutations(fm.MUTATIONS, include_lean=True)
        self.assertEqual(len(with_lean), len(fm.MUTATIONS))
        lean_only = fm.filter_mutations(fm.MUTATIONS, lean_only=True)
        self.assertEqual(len(lean_only), 6)
        fv7 = fm.filter_mutations(fm.MUTATIONS, stages=["FV7"])
        self.assertEqual(len(fv7), 5)
        by_id = fm.filter_mutations(fm.MUTATIONS, ids=["FV4-07,LEAN-05"])
        self.assertEqual([m.id for m in by_id], ["FV4-07", "LEAN-05"])


if __name__ == "__main__":
    unittest.main()
