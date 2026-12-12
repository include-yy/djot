# SPDX-License-Identifier: MIT
"""Tests of evidence selection, aggregation, and frozen classifications."""

from collections import Counter
import gzip
import json
from pathlib import Path
import tempfile
import unittest

import check
import generate
import probes
import reduce
import triage


class Controls(unittest.TestCase):
    def test_closest_pair_owns_a_literal_bracket(self):
        source = "*'['*][]"
        events = [("+strong", 0, 1), ("+single_quoted", 1, 2), ("str", 2, 3),
                  ("-single_quoted", 3, 4), ("-strong", 4, 5)]
        self.assertEqual(list(probes.probes(source, events)),
                         [("quote-label", [(2, 3, "\\[")])])

    def test_positions_are_original_code_points(self):
        self.assertEqual(probes.apply_edits("中[a][b]", [(1, 2, "\\["), (4, 5, "\\[")]),
                         "中\\[a]\\[b]")
        with self.assertRaises(ValueError):
            probes.apply_edits("abc", [(0, 2, ""), (1, 3, "")])

    def test_only_one_preserved_output_is_required(self):
        pair = ("js", "el")
        self.assertEqual(triage.outcome(pair, "js", "js"), "reference")
        self.assertEqual(triage.outcome(pair, "el", "el"), "actual")
        self.assertEqual(triage.outcome(pair, "x", "x"), "both-changed")
        self.assertEqual(triage.outcome(pair, {"error": "bad"}, "el"), "error")
        self.assertEqual(triage.outcome(pair, "x", "y"), "different")

    def test_conflicts_and_insufficient_evidence(self):
        def decision(*tests):
            return triage.diagnose("x", tests)

        first = ["quote-label", [(0, 1, "y")], "reference"]
        other = ["label-end", [(0, 1, "z")], "reference"]
        self.assertEqual(decision(first, first)["cause"], "quote-label")
        self.assertEqual(decision(first, other)["reason"], "ambiguous")
        other[2] = "actual"
        self.assertEqual(decision(other, first)["cause"], "quote-label")
        other[2] = "both-changed"
        self.assertEqual(decision(other)["reason"], "both-changed")
        self.assertEqual(decision()["reason"], "no-probe")


class FrozenTriage(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows, cls.before, cls.current, _ = reduce.replay(json.loads(generate.corpus_bytes()))
        cls.raw = gzip.decompress(triage.EVIDENCE.read_bytes())
        check.verify(cls.raw, triage.EVIDENCE_SHA, "Controls")
        cls.samples = triage.inputs(cls.rows)
        cls.counts = triage.classify(cls.rows, cls.samples, cls.raw)
        cls.families, cls.clusters = triage.summarize(cls.rows)
        cls.by_id = {r["case"]: r for r in cls.rows}

    def test_frozen_evidence_must_align(self):
        with self.assertRaises(ValueError):
            triage.classify([], {}, self.raw)
        with self.assertRaises(ValueError):
            triage.classify([], self.samples, check.compact({
                **json.loads(self.raw), "experiments": [],
            }))

    def test_partition_and_representatives(self):
        ids = [r["case"] for r in self.rows]
        check.verify(check.compact(ids), check.DIFF_IDS, "Case IDs")
        pending = [r["case"] for r in self.rows if r["analysis"]["cause"] == "unresolved"]
        self.assertEqual(len(pending), 511)
        self.assertEqual(len(self.families), 18)
        self.assertCountEqual(ids, pending + [i for g in self.families for i in g["cases"]])
        for group in self.families:
            rep = self.by_id[group["representative"]]
            self.assertEqual(rep["agreement"], "same")
            self.assertIn(rep["case"], group["cases"])
            self.assertEqual(group["count"], len(group["cases"]))
            for item in (rep, rep["minimal"]):
                self.assertEqual(item["analysis"]["cause"], group["key"])
                self.assertNotEqual(item["source"], item["analysis"]["witnesses"][0]["control"])

    def test_shared_reduction_does_not_determine_original_cause(self):
        self.assertEqual(len(self.clusters), 1152)
        self.assertCountEqual(self.by_id.keys(), [i for c in self.clusters for i in c["cases"]])
        cluster = next(c for c in self.clusters if c["minimal"]["source"] == "[[]][]")
        self.assertEqual(len(cluster["cases"]), 105)
        self.assertEqual(cluster["original_causes"]["quote-label"], 17)
        self.assertEqual(cluster["original_causes"]["label-end"], 58)
        self.assertEqual(Counter(r["agreement"] for r in self.rows),
                         {"same": 1722, "original-only": 141,
                          "different": 286, "unresolved": 511})

    def test_all_thirteen_regressions_have_matching_controls(self):
        expected = {
            "dest-bracket": [9002, 11358, 12869, 13873],
            "marker-brace": [60, 8270, 13187],
            "quote-brace": [3393, 7436, 7622, 7700, 7908, 10196],
        }
        self.assertEqual({g["key"]: g["regressions"] for g in self.families
                          if g["regressions"]}, expected)
        for row in self.rows:
            if row["status"] == "regressions":
                self.assertEqual(row["agreement"], "same")
                self.assertEqual(row["analysis"]["reason"], "reference")

    def test_report_outputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "report"
            triage.save(root, self.rows, self.before, self.current, self.counts, self.raw)
            summary = json.loads((root / "summary.json").read_bytes())
            self.assertEqual(summary["assigned"] + summary["unresolved"], summary["total"])
            for name, n in (("regressions", 13), ("unresolved", 511), ("clusters", 1152)):
                self.assertEqual(len((root / (name + ".jsonl")).read_bytes().splitlines()), n)
            page = (root / "index.html").read_text(encoding="utf-8")
            data = page.split('id="data">', 1)[1].split("</script>", 1)[0]
            self.assertNotIn("<", data)
            self.assertEqual(json.loads(data)["cases"], self.rows)


if __name__ == "__main__":
    unittest.main()
