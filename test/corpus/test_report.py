# SPDX-License-Identifier: MIT
"""Exercise the report with both synthetic edge cases and archived results."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import check
import generate
import report


def lines(path):
    return [json.loads(line) for line in path.read_bytes().splitlines()]


class ReportTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dest = Path(temp.name) / "sample report"

    def test_duplicate_inputs_keep_separate_ids(self):
        rows = report.compare(["x", "x"], ["a\n", "a\n"], ["a\n", "a"], ["a", "a\n"])
        self.assertEqual([r["case"] for r in rows], [1, 2])
        self.assertEqual([r["status"] for r in rows], ["regressions", "corrected"])
        with self.assertRaises(ValueError):
            report.compare(["x"], [], [], [])

    def test_raw_html_is_only_data(self):
        text = '</script><script>alert("test")</script>\n中文\t'
        rows = report.compare([text], [text], [text], [text])
        meta = report.version("local", "hash", [text])
        report.write_report(self.dest, rows, meta, meta)
        html = (self.dest / "index.html").read_text(encoding="utf-8")
        self.assertNotIn("</script><script>alert", html)
        payload = html.split('id="data">', 1)[1].split("</script>", 1)[0]
        self.assertEqual(json.loads(payload)["cases"], rows)
        self.assertEqual(lines(self.dest / "cases.jsonl"), rows)
        self.assertEqual(lines(self.dest / "regressions.jsonl"), [])
        with self.assertRaises(FileExistsError):
            report.write_report(self.dest, rows, meta, meta)

    def test_previous_report_requires_alignment(self):
        docs = ["same", "same"]
        ref = ["one", "one"]
        actual = ["two", "three"]
        rows = report.compare(docs, ref, ref, actual)
        meta = report.version("local", "hash", actual)
        report.write_report(self.dest, rows, meta, meta)
        path = self.dest / "cases.jsonl"
        for bad in [rows[:1], rows[::-1], rows + rows[:1],
                    [dict(rows[0], source="different"), rows[1]],
                    [dict(rows[0], reference="different"), rows[1]],
                    [dict(rows[0], actual="different"), rows[1]]]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                path.write_bytes(b"".join(check.compact(r) + b"\n" for r in bad))
                report.load_previous(self.dest, docs, ref)

    def test_historical_transition(self):
        # Replay saved HTML. There is no Git commit for either intermediate state.
        result = subprocess.run([
            sys.executable, check.HERE / "report.py", "--output", self.dest,
            "--replay", "--fail-on-regression",
        ], cwd=self.dest.parent, capture_output=True)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn(b"Regression IDs (first 20): 3131, 8632", result.stderr)
        summary = json.loads((self.dest / "summary.json").read_bytes())
        self.assertEqual(summary["counts"], {
            "matched": 10984, "corrected": 523, "regressions": 11, "remaining": 2982,
        })
        self.assertEqual(summary["remaining_changed"], 222)
        self.assertEqual(summary["before"]["html_sha256"],
                         "f1920f4fd581a6e280bcbe8be3d8a62fbdd1e4cf850eca5cde57cff8b0fe64a2")
        self.assertEqual(summary["actual"]["html_sha256"],
                         "b1c3d375dac06b0687002d89adcdb32ac0e5c8192c8bd7398e1bf7d3f89aa4e3")
        docs = json.loads(generate.corpus_bytes())
        expected = check.reference(None, None)
        meta, actual = report.load_previous(self.dest, docs, expected)
        self.assertEqual(meta, summary["actual"])
        self.assertEqual(sum(a == b for a, b in zip(actual, expected)), 11507)
        all_rows = lines(self.dest / "cases.jsonl")
        for status in ["regressions", "corrected", "remaining"]:
            self.assertEqual(lines(self.dest / (status + ".jsonl")),
                             [r for r in all_rows if r["status"] == status])
        regressions = lines(self.dest / "regressions.jsonl")
        self.assertEqual([r["case"] for r in regressions],
                         [3131, 8632, 9487, 10902, 10922, 11144, 11745, 12461,
                          13371, 13375, 13441])
        fixed = json.loads((check.HERE.parent / "fixtures" / "inline-boundaries.json")
                           .read_bytes())
        for row in regressions:
            self.assertIn({"source": row["source"], "html": row["reference"]}, fixed)
            self.assertEqual(row["before"], row["reference"])
            self.assertNotEqual(row["actual"], row["reference"])


if __name__ == "__main__":
    unittest.main()
