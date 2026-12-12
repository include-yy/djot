# SPDX-License-Identifier: MIT
"""Reducer invariants and the frozen 1fab2fd reproductions."""

import json
import unittest
from unittest.mock import patch

import check
import generate
import reduce
import report


class ReductionTests(unittest.TestCase):
    def test_signature_direction_and_attributes(self):
        sig = reduce.signature
        self.assertIsNone(sig("equal", "equal"))
        self.assertEqual(sig("<p><a>x</a>", "<p>[x]"), "<a> -> '['")
        self.assertNotEqual(sig("x", "<a>"), sig("<a>", "x"))
        self.assertEqual(sig('<a href="x">', "<a>"), "<a> @href missing")
        self.assertEqual(sig("<a>", '<a href="x">'), "<a> @href extra")
        self.assertEqual(sig('<a href="x">', '<a href="y">'), "<a> @href value")
        self.assertNotEqual(sig("a ", "a"), sig("a\n", "a"))

    def test_delete_by_character_and_preserve_status(self):
        # Losing 中 changes the kind of mismatch. Losing the newline
        # makes the old version fail too, so only one case can drop it.
        def classify(s):
            if "中" not in s:
                return "other", "regressions"
            return "text -> eof", "regressions" if "\n" in s else "remaining"

        rows = report.compare(["前中\n后", "前中后"], ["x", "x"], ["x", ""], ["", ""])
        minimal = reduce.shrink(rows, lambda ss: {s: classify(s) for s in ss})
        self.assertEqual(minimal, ["中\n", "中"])

    def test_oracle_exception_is_not_a_difference(self):
        errors = {}
        self.assertFalse(reduce.rejected("empty", "", errors))
        self.assertTrue(reduce.rejected("input", {"error": "bad parse"}, errors))
        self.assertEqual(errors, {"input": "bad parse"})
        with self.assertRaises(ValueError):
            reduce.rejected("broken", None, errors)

    def test_final_check_rejects_drift_and_nonminimal_results(self):
        def rerender(docs, *args, **kwargs):
            return report.compare(docs, ["x"] * len(docs), ["x"] * len(docs),
                                  ["" if "a" in s else "x" for s in docs])

        rows = rerender(["abc"])
        with patch.object(reduce, "evaluate", side_effect=rerender):
            for bad in ["b", "ab"]:
                with self.assertRaises(ValueError):
                    reduce.verify(rows, [bad], None, None, None, None, {})
            reduce.verify(rows, ["a"], None, None, None, None, {})
        self.assertEqual(rows[0]["minimal"]["source"], "a")

    def test_frozen_reductions(self):
        docs = json.loads(generate.corpus_bytes())
        rows, previous, current, errors = reduce.replay(docs)
        self.assertEqual(previous["label"][:7], "ea18f35")
        self.assertEqual(current["html_sha256"], check.EL_HTML)
        self.assertEqual(report.digest(check.compact([r["case"] for r in rows])),
                         check.DIFF_IDS)
        self.assertEqual([r["case"] for r in rows if r["status"] == "regressions"],
                         [60, 3393, 7436, 7622, 7700, 7908, 8270, 9002, 10196,
                          11358, 12869, 13187, 13873])
        for row in rows:
            small = row["minimal"]
            self.assertNotIn(small["source"], errors)
            self.assertLess(len(small["source"]), len(row["source"]))
            chars = iter(row["source"])
            self.assertTrue(all(c in chars for c in small["source"]))
            self.assertIsNotNone(row["signature"])
            self.assertEqual(row["signature"],
                             reduce.signature(small["reference"], small["actual"]))
            self.assertEqual(small["before"] == small["reference"],
                             row["status"] == "regressions")
        check.verify(reduce.archive(rows, previous, current, errors),
                     reduce.ARCHIVE_SHA256, "Repacked reductions")


if __name__ == "__main__":
    unittest.main()
