# SPDX-License-Identifier: MIT
"""Scope and evidence checks for FV8's optional Lean subprocess."""

from dataclasses import replace
import json
import os
from pathlib import Path
import tempfile
import unittest

import fv_mutations as fm


class LeanEvidenceTests(unittest.TestCase):
    SOURCE = (
        "import Std\n"
        "def number : Nat := 8\n"
        "theorem correct : number = 7 := rfl\n"
        "theorem other : number = 7 := rfl\n"
    )

    def test_scope_ignores_comments_and_stops_at_attributes(self):
        source = (
            "def number : Nat :=\n"
            "  /- note /- def number := 10 -/ -/ 7 -- 5\n"
            "  @[simp] def other : Nat := 9\n"
            "  def last : String := \"--\"\n"
        )
        for anchor in ("10", "5", "9", '"--"'):
            with self.subTest(anchor=anchor):
                self.assertIsNone(fm.apply_scoped_patch(
                    source, anchor, "6", "lean", "number",
                )[0])
        updated, err = fm.apply_scoped_patch(source, "7", "6", "lean", "number")
        self.assertEqual(updated, source.replace("7", "6"), err)
        self.assertIsNone(fm.apply_scoped_patch(
            source, "7", "6\ndef extra := 1", "lean", "number",
        )[0])

    def test_header_with_let_default_binders_and_anonymous_examples(self):
        source = (
            "example (n : Nat := 0) :\n"
            "    let k := n\n"
            "    k = n := by rfl\n"
            "example : True := trivial\n"
        )
        a, b = fm.parse_lean_declarations(source)
        self.assertEqual((a.name, b.name), ("example#1", "example#2"))
        self.assertEqual(a.proof_pos, (3, len("    k = n :=")))

    @staticmethod
    def diag(line=3, column=32, kind="Tactic.unsolvedGoals",
             msg="unsolved goals", file="Trial.lean"):
        return json.dumps({
            "severity": "error", "pos": {"line": line, "column": column},
            "fileName": file, "kind": kind, "data": msg,
        })

    def status(self, *diags, rc=1):
        return fm.classify_lean_outcome(
            rc, "\n".join(diags), "", False, self.SOURCE,
            ("correct",), expected_path=Path("Trial.lean"),
        )[0]

    def test_proof_body_and_allowlist_are_both_required(self):
        proof = self.diag()
        lint = self.diag(kind="linter.unusedSimpArgs", msg="unused argument")
        self.assertEqual(self.status(proof), fm.STATUS_KILLED)
        self.assertEqual(self.status(lint), fm.STATUS_INVALID)
        self.assertEqual(self.status(lint, proof), fm.STATUS_KILLED)
        for unexpected in (
            self.diag(line=4),
            self.diag(column=20, kind="[anonymous]", msg="type mismatch"),
            self.diag(kind="[anonymous]", msg="unknown compiler error"),
        ):
            with self.subTest(unexpected=unexpected):
                self.assertEqual(self.status(proof, unexpected), fm.STATUS_INVALID)

    def test_reject_untrusted_compiler_output(self):
        proof = self.diag()
        for rc in (0, 2, 137):
            self.assertEqual(self.status(proof, rc=rc), fm.STATUS_INFRA)
        for invalid in (
            "null", "{}", "{", "panic: crashed", "segmentation fault",
            self.diag(file="Other.lean"), self.diag(kind="runtime.maxRecDepth"),
        ):
            with self.subTest(invalid=invalid):
                self.assertEqual(self.status(proof, invalid), fm.STATUS_INFRA)

    @unittest.skipUnless(os.getenv("DJOT_FV8_TEST_LEAN") == "1",
                         "enable real Lean with DJOT_FV8_TEST_LEAN=1")
    def test_real_strict_lean_diagnostics(self):
        lean = fm.find_lean(None)
        self.assertIsNotNone(lean)
        source = (
            "import Std\n"
            "def y : Nat := 7\n"
            "def number := y\n"
            "theorem correct : number = 7 := by simp only [number, y]\n"
            "def n : Nat := 7\n"
            "set_option maxRecDepth 128 in\n"
            "theorem length_ok : (List.replicate n 1).length = n := by decide\n"
        )
        fixture = replace(
            next(m for m in fm.MUTATIONS if m.kind == "lean"),
            file="test/lean/Trial.lean", symbol="number", before=":= y",
            expected_theorems=("correct",),
        )
        cases = [
            replace(fixture, id="lint", after=":= 7"),
            replace(fixture, id="statement", after=':= "bad"'),
            replace(fixture, id="resource", symbol="n", before=":= 7",
                    after=":= 100000", expected_theorems=("length_ok",)),
        ]
        with tempfile.TemporaryDirectory() as td:
            target = Path(td) / fixture.file
            target.parent.mkdir(parents=True)
            target.write_text(source, encoding="utf-8", newline="\n")
            results, baseline, err = fm.run_lean_mutations(Path(td), lean, cases, 60)
        self.assertEqual(baseline["status"], "passed", err)
        self.assertEqual([row.status for row in results],
                         [fm.STATUS_INVALID, fm.STATUS_INVALID, fm.STATUS_INFRA])
        lint, statement, resource = [row.lean_diagnostics for row in results]
        self.assertTrue(lint and all(d["lint"] for d in lint))
        self.assertTrue(any(not d["in_proof"] for d in statement))
        self.assertTrue(any(d["kind"].startswith("runtime.") for d in resource))
