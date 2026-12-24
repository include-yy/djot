# SPDX-License-Identifier: MIT
"""Check inputs, voting and reductions without external renderers."""

from argparse import Namespace
from collections import Counter
import unittest

import check
import compare_rev
import tri_diff as tri
import tri_enum


def render(docs):
    def row(doc):
        ok = ("OK", "same")
        other = ("OK", "different")
        if "!" in doc:
            return ("ERR", "bad input"), ok, ok
        if "x" in doc:
            return other, ok, ok
        if "y" in doc:
            return ok, ok, other
        return ok, ok, ok
    return list(map(row, docs))


class ThreeWay(unittest.TestCase):
    def test_ordered_inputs(self):
        self.assertEqual(len(tri.examples()), 311)
        self.assertEqual(len(tri.examples(legacy=True)), 313)
        for spec, legacy, fuzz, count, digest in [
            (False, False, False, 2358,
             "386f8a373b80df2e77f45579d53760cfc581900e16fe0851ea6aa8d9f1ae704d"),
            (True, False, False, 2662,
             "9e385da211d97e599233bfd1f43a427bf72277f5a49aeff3b684e2feac3db8ed"),
            (True, True, False, 2664,
             "fe818b33928588200979701a44ec91ec5fca5e11fc780c368e9c59ccfe004718"),
            (True, True, True, 4124,
             "cae3dcb8ee86c876114316088969e7bc72b41ea2620b74e338dc83677132683f"),
        ]:
            args = Namespace(with_spec=spec, legacy_filters=legacy,
                             s1_fuzz=fuzz, with_fuzz=None, enum=False)
            rows = tri.cases(args)
            self.assertEqual(len(rows), count)
            check.verify(check.compact(rows), digest, "ordered inputs")

    def test_enumeration(self):
        rows = list(tri_enum.generate())
        self.assertEqual(Counter(family for family, _ in rows), {
            "emph": 55986, "link": 55986, "dest": 37448, "attr": 111110,
            "misc": 111110, "quote": 37448, "raw": 37448, "block": 72240,
        })
        check.verify(check.compact(rows),
                     "e3e27017160e360b950f3a11f6888df5f1695032675cf5836224300c5ecd5077",
                     "enumerated inputs")
        docs = {doc for _, doc in rows}
        # Each input once separated a mutant that the fixed tests missed.
        for doc in ("- a\n```\n", "> a\n```\n", "``` =a\n", "`a`{=h0}",
                    "a\t'a'", 'a{"a"}', "[a](\\\ta\n)",
                    # Inputs fixed together with their rules.
                    "c. a\nd. a\ne. a\n", "|a|\n|-|\n|:-|\n", "<a:>",
                    "[a][]\n# *a*\n"):
            self.assertIn(doc, docs)

    def test_differences_from_js(self):
        def row(doc, el, js, jd):
            results = [("OK", html) for html in (el, js, jd)]
            return dict(input=doc, bucket=tri.classify(*results), el=el, js=js, jd=jd)
        rows = [row("long", '<ol start="0">\nb', "<ol>\nb", "<ol>\nb"),
                row("ol", '<ol start="7">\nc', "<ol>\nc", "\n<ol>\nc"),
                row("jd", "a", "a", "b"),
                row("u", '<a href="1">', '<a href="2">', '<a href="1">'),
                row("t", "a\n", "b\n", "a\n")]
        self.assertEqual(
            [(g["example"], g["change"], g["counts"]) for g in tri.by_change(rows)],
            [("ol", """'<ol start="">' -> '<ol>'""",
              {"B1_EL_ONLY": 1, "B2C_ALL_DIFFER": 1}),
             ("t", "words only", {"B2B_EL_EQ_JD": 1}),
             ("u", "values of href", {"B2B_EL_EQ_JD": 1})])

    def test_revision_changes(self):
        same, old = ("(a)", "1"), ("(b)", "2")
        rows = compare_rev.changes(["ccc", "x", "bb"], [same, same, old],
                                   [("(z)", "1"), same, ("(b)", "3")])
        self.assertEqual([(r["input"], r["old_events"], r["new_events"],
                           r["old_html"], r["new_html"]) for r in rows],
                         [("bb", "(b)", "(b)", "2", "3"), ("ccc", "(a)", "(z)", "1", "1")])

    def test_buckets(self):
        a, b, c = (("OK", s) for s in ["a", "a\r", "a\n"])
        err = ("ERR", "a")
        self.assertEqual(tri.classify(a, a, a), "EQ")
        self.assertEqual(tri.classify(b, a, a), "B1_EL_ONLY")
        self.assertEqual(tri.classify(a, a, b), "B2A_EL_EQ_JS")
        self.assertEqual(tri.classify(a, b, a), "B2B_EL_EQ_JD")
        self.assertEqual(tri.classify(a, b, c), "B2C_ALL_DIFFER")
        for row in [(err, a, a), (a, err, a), (a, a, err), (err, err, err)]:
            self.assertEqual(tri.classify(*row), "ERR")

    def test_shrink_preserves_bucket_and_originals(self):
        self.assertEqual(list(tri.candidates("\n")), [])
        cases = [("M1", s) for s in ["xy", "xx", "yy", "!", ""]]
        result = tri.scan(cases, render, 1, True)
        self.assertEqual([r["input"] for r in result["differences"]], ["xy", "xx", "yy"])
        self.assertEqual([(r["input"], r["bucket"]) for r in result["reduced"]],
                         [("x", "B1_EL_ONLY"), ("y", "B2A_EL_EQ_JS")])
        self.assertEqual(result["errors"][0]["input"], "!")
        self.assertEqual(sum(result["counts"].values()), 5)

    def test_round_robin(self):
        rows = [dict(cat=cat, bucket="B2C_ALL_DIFFER") for cat in ["a", "a", "b"]]
        self.assertEqual(tri.sample(rows, 2), [rows[0], rows[2]])
        self.assertEqual(tri.sample(rows, 0), [])

    def test_incomplete_output(self):
        with self.assertRaises(ValueError):
            tri.scan([("M1", "a")], lambda _: [], 0, False)
