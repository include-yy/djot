# SPDX-License-Identifier: MIT
"""Offline checks for the real-document corpus and its regression policy."""

import hashlib
import json
import unittest

import check
import matklad


class Matklad(unittest.TestCase):
    def test_isolated_render(self):
        """Compile the real driver without the checkout or a cached blog."""
        docs = {"sample.dj": "A *test*.\n"}
        html = matklad.run(check.find_emacs(None), docs, bench=False)
        self.assertEqual(html, ["<p>A <strong>test</strong>.</p>\n"])

    def test_snapshot(self):
        manifest = json.loads(matklad.MANIFEST.read_bytes())
        files = manifest["html_sha256"]
        known = manifest["known_elisp_sha256"]
        version = json.loads((check.ROOT / "spec/versions.json").read_bytes())
        self.assertEqual(manifest["djot.js"], version["djot.js"]["version"])
        self.assertEqual(len(files), 211)
        self.assertEqual(sum(p.startswith("content/posts/") for p in files), 207)
        self.assertTrue(known.keys() <= files.keys())
        self.assertRegex(manifest["commit"], r"^[0-9a-f]{40}$")
        for digest in [manifest["source_sha256"], *files.values(), *known.values()]:
            self.assertRegex(digest, r"^[0-9a-f]{64}$")

    def test_known_output_or_fix(self):
        def sha(text):
            return hashlib.sha256(text.encode()).hexdigest()

        names = ["one.dj", "two.dj"]
        baseline = {"html_sha256": {"one.dj": sha("a"), "two.dj": sha("b")},
                    "known_elisp_sha256": {"two.dj": sha("old")}}
        self.assertEqual(matklad.compare(names, ["a", "old"], baseline), ["two.dj"])
        self.assertEqual(matklad.compare(names, ["a", "b"], baseline), [])
        for output in (["a"], ["wrong", "b"], ["a", "changed"], ["b", "a"]):
            with self.assertRaises(ValueError):
                matklad.compare(names, output, baseline)
        with self.assertRaises(ValueError):
            matklad.compare(names, ["a", "old"], baseline, reference=True)
