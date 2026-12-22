# SPDX-License-Identifier: MIT
"""Check the FV audit with small reader-shaped fixtures, without running ERT."""

import csv
import json
from pathlib import Path
import tempfile
import unittest

import fv_audit as audit


def forms(file, *definitions):
    return dict(file=file, forms=[[i, i, x] for i, x in enumerate(definitions, 1)])


def inputs():
    return [
        forms("djot.el",
              ["defun", "parse", "nil", ["piece"], ["function", "callback"]],
              ["defsubst", "piece", "nil", ["if", "ok", 1, 2]],
              ["defmacro", "template", "nil", ["`", ["piece"]]]),
        forms("djot-mode.el", ["defun", "callback", "nil", ["parse"]]),
        forms("test/test.el",
              ["defun", "sample", "nil", ["parse"]],
              ["ert-deftest", "sample", "nil", ["sample"], ["quote", ["piece"]],
               ["symbol-function", ["quote", "callback"]]],
              ["ert-deftest", "another", "nil", ["should", ["equal", 1, ["piece"]]]],
              ["ert-deftest", "djot-spec-differential", "nil", ["callback"]])]


def observed():
    data = [
        dict(file="djot.el", line=1, name="parse", tests=["sample"]),
        dict(file="djot.el", line=2, name="piece", tests=["sample", "generated"]),
        dict(file="djot-mode.el", line=1, name="callback", tests=[])]
    for item in data:
        item.update(load=False, branches=0, covered=0, missed=[])
    return dict(tests=["sample", "another", "generated"], functions=data)


class Audit(unittest.TestCase):
    def test_namespaces_and_evidence(self):
        report = audit.analyze(inputs(), observed())
        funcs = report["functions"]
        self.assertEqual(report["registered_only"], ["generated"])
        self.assertEqual(funcs["parse"]["helpers"], ["sample"])
        self.assertEqual(funcs["piece"]["direct"], ["another"])
        self.assertFalse(funcs["piece"]["helpers"])
        self.assertEqual(funcs["piece"]["runtime"]["tests"], ["sample", "generated"])
        self.assertEqual(funcs["callback"]["spies"], ["sample"])
        self.assertFalse(funcs["callback"]["direct"])
        self.assertFalse(funcs["callback"]["callers"])
        self.assertEqual(funcs["parse"]["refs"], ["callback"])
        self.assertIn("cross-module", funcs["parse"]["review"])
        self.assertIsNone(funcs["template"]["runtime"])
        self.assertEqual(funcs["template"]["templates"], ["piece"])
        self.assertEqual(funcs["piece"]["callers"], ["parse"])
        self.assertEqual(report["tests"]["another"]["checks"]["predicate:equal"], 1)

    def test_inherited_slots_and_local_mutation(self):
        files = [forms("djot-incremental.el",
                       ["cl-defstruct", ["node"], "end"],
                       ["cl-defstruct", ["block", [":include", "node"]], "type"],
                       ["defun", "put", ["x"], ["setf", ["block-end", "x"], 9],
                        ["cl-incf", ["node-end", "x"]], ["setq", "tmp", 1]])]
        r = audit.analyze(files)["functions"]["put"]
        self.assertEqual(r["writes"], ["block-end", "node-end"])
        self.assertEqual(r["reads"], ["node-end"])

    def test_cycles_and_literal_bounds(self):
        data = forms("djot.el",
                     ["defun", "a", "nil", ["b"], ["a"]],
                     ["defun", "b", "nil", ["a"]],
                     ["defun", "c", "nil",
                      ["dolist", ["n", ["quote", [7, 8, 9]]], ["b"]]])
        funcs = audit.analyze([data])["functions"]
        self.assertTrue(funcs["a"]["recursive"])
        self.assertEqual(funcs["a"]["callers"], ["b"])
        self.assertTrue(funcs["b"]["recursive"])
        self.assertFalse(funcs["c"]["recursive"])
        self.assertEqual(funcs["c"]["sizes"], [7, 8, 9])

    def test_incomplete_or_mixed_trace_is_rejected(self):
        for change in ({"line": 99}, {"tests": ["unregistered"]},
                       {"tests": ["sample", "sample"]}, {"covered": 1}):
            data = observed()
            data["functions"][0].update(change)
            with self.assertRaises(ValueError):
                audit.analyze(inputs(), data)
        for key in ("tests", "functions"):
            data = observed()
            data[key].pop(0)
            with self.assertRaises(ValueError):
                audit.analyze(inputs(), data)

    def test_missing_measurement_is_not_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            for flag in (False, True):
                report = audit.analyze(inputs(), observed() if flag else None)
                out = Path(tmp, str(flag))
                audit.export(report, out)
                self.assertEqual(json.loads((out / "audit.json").read_bytes()), report)
                with (out / "candidates.tsv").open(encoding="utf-8") as f:
                    rows = {r["symbol"]: r for r in csv.DictReader(f, delimiter="\t")}
                self.assertEqual(rows["callback"]["observed"], "0" if flag else "")
                self.assertEqual(rows["template"]["observed"], "")
                with self.assertRaises(FileExistsError):
                    audit.export(report, out)
