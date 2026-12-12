# SPDX-License-Identifier: MIT
"""Check the three-way evidence without Git, Rust, Node or Emacs."""

from collections import Counter
import gzip
import json
import unittest

import check
import compat
import generate
import reduce
import triage


class FrozenComparison(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        rows = reduce.replay(json.loads(generate.corpus_bytes()))[0]
        cls.samples = triage.inputs(rows)
        cls.raw = gzip.decompress(compat.ARCHIVE.read_bytes())
        check.verify(cls.raw, compat.SHA256, "Three-way comparison")
        cls.counts, boundaries = compat.compare(rows, cls.samples, cls.raw)
        cls.rows = {r["case"]: r for r in rows}
        cls.boundaries = {b["source"]: b for b in boundaries}

    def test_originals_and_distinct_minima(self):
        self.assertEqual(self.counts, {"reference": 537, "actual": 385, "neither": 1738})
        unique = {r["minimal"]["source"]: r["minimal"]["match"] for r in self.rows.values()}
        self.assertEqual(Counter(unique.values()),
                         {"reference": 285, "actual": 342, "neither": 525})
        self.assertEqual(len(self.boundaries), 57)

    def test_regressions_can_change_alignment_after_reduction(self):
        cases = [r for r in self.rows.values() if r["status"] == "regressions"]
        self.assertEqual(len(cases), 13)
        self.assertEqual({r["case"] for r in cases if r["match"] == "reference"},
                         {7436, 8270, 11358})
        self.assertEqual(self.rows[7700]["match"], "neither")
        self.assertEqual(self.rows[7700]["minimal"]["match"], "actual")
        self.assertEqual(self.rows[12869]["minimal"]["jotdown"],
                         '<p><a href="[^]"></a></p>\n')

    def test_neighbors_disagree_in_both_directions(self):
        span = self.boundaries["[a]{*b*}"]
        self.assertEqual(span["actual"], span["jotdown"])
        self.assertNotEqual(span["actual"], span["reference"])
        link = self.boundaries["[x]([a][])"]
        self.assertEqual(link["reference"], link["jotdown"])
        self.assertNotEqual(link["actual"], link["reference"])
        self.assertEqual(self.boundaries["[x](a[b)"]["reference"], "<p>[x](a[b)</p>\n")

    def test_missing_or_misaligned_evidence(self):
        with self.assertRaises(ValueError):
            compat.compare([], {}, self.raw)
        for field in ("html", "reference", "actual"):
            broken = json.loads(self.raw)
            broken[field].pop()
            with self.assertRaises(ValueError):
                compat.compare([], self.samples, check.compact(broken))


if __name__ == "__main__":
    unittest.main()
