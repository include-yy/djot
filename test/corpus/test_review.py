# SPDX-License-Identifier: MIT
"""Offline checks of corpus identity, review counts and control attribution."""

import json
import unittest
from unittest.mock import patch

import check
import drafts
import report
import review


class Review(unittest.TestCase):
    def test_suite_order_and_numbering(self):
        manifest = json.loads(review.MANIFEST.read_bytes())
        self.assertEqual(manifest["baseline"], check.BASELINE)
        suites = dict(review.groups())
        split = len(suites["drafts"]) - len(drafts.endings())
        suites["endings"] = suites["drafts"][split:]
        suites["drafts"] = suites["drafts"][:split]
        self.assertEqual(sum(map(len, suites.values())), 57314)
        for key, docs in suites.items():
            with self.subTest(key=key):
                result = manifest["groups"][key]
                self.assertEqual(result["inputs"], review.sha(docs))
                self.assertEqual(result["total"], len(docs))
                self.assertEqual(result["matches_after"], result["matches_before"]
                                 + result["corrected"] - len(result["regressions"]))
                if key != "blocks":
                    self.assertEqual(sum(result["signals"].values()),
                                     len(docs) - result["matches_after"])

    def test_regression_ids_stay_local(self):
        rows = report.compare(["a", "b", "c"], ["1", "2", "3"],
                              ["1", "x", "y"], ["x", "2", "z"])
        self.assertEqual(review.summarize(rows[1:])["remaining_changed"], 1)
        self.assertEqual(review.summarize(rows)["regressions"], [1])
        later = report.compare(["p"], ["x"], ["x"], ["y"])
        later[0]["case"] = 8531
        self.assertEqual(review.summarize(later)["regressions"], [8531])

    def test_control_must_preserve_a_complete_output(self):
        rows = report.compare(["["], ["js"], ["js"], ["el"])
        for html, signal in [("new", "unresolved"), ("el", "bracket")]:
            with patch.object(review, "node", side_effect=[[[]], [html]]), \
                 patch.object(check, "render", return_value=[html]) as render:
                evidence = review.audit(rows, None, None, (b"parser", b"renderer"))
            self.assertEqual(render.call_args.args[2:], (b"parser", b"renderer"))
            self.assertEqual(evidence["["]["signal"], signal)

    def test_symbol_control_restores_text(self):
        rows = report.compare([":x_y:"], ["js"], ["js"], ["<p>:x_y:</p>"])
        html = ["<p>XSYMBOLX</p>"]
        with patch.object(review, "node", side_effect=[[[]], html]), \
             patch.object(check, "render", return_value=html):
            evidence = review.audit(rows, None, None, (b"parser", b"renderer"))
        self.assertEqual(evidence[":x_y:"]["controls"]["symbol"]["actual"], "XSYMBOLX")

    def test_disagreeing_duplicates_fail(self):
        rows = report.compare(["x", "x"], ["js", "js"], ["js", "js"], ["A", "B"])
        with self.assertRaises(ValueError):
            review.audit(rows, None, None, (b"parser", b"renderer"))


if __name__ == "__main__":
    unittest.main()
