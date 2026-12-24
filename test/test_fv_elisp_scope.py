# SPDX-License-Identifier: MIT
"""Regression tests for Elisp mutation scope using only Python."""

import unittest

from fv_elisp_scope import apply_elisp_patch


class ElispScopeTests(unittest.TestCase):
    def reject(self, source, before="(+ x 1)", after="(+ x 2)"):
        result, reason = apply_elisp_patch(source, before, after, "f")
        self.assertIsNone(result)
        self.assertTrue(reason)

    def test_symbol_question_mark_does_not_eat_closing_parenthesis(self):
        source = "(defun test? () 1)\n(defun f (x) (test?))\n(defun g (x) (+ x 1))"
        self.reject(source)
        self.assertEqual(
            apply_elisp_patch(source, "(test?)", "x", "f"),
            (source.replace("(test?)", "x"), ""),
        )

    def test_only_code_in_the_named_function_matches(self):
        prefix = r"""
        '(defun f (x) (+ x 1))
        #'(defun f (x) (+ x 1))
        [(defun f (x) (+ x 1))]
        (defun f (x)
          "Documentation: (+ x 1) \"quoted\""
          ;; (+ x 1)
          (list ?\( ?\) ?\; ?\" ?\[ ?\] ?\C-\( ?# ?`
                '((+ x 1)) (quote (+ x 1)) `((+ x 1)) [(+ x 1)]
                "(+ x 1)" """
        self.reject(prefix + "nil))")
        source = prefix + "(+ x 1)))"
        self.assertEqual(
            apply_elisp_patch(source, "(+ x 1)", "(+ x 2)", "f"),
            (prefix + "(+ x 2)))", ""),
        )

    def test_reject_header_comments_docstring_and_partial_tokens(self):
        source = '(defun f (xx) "doc" ;; (+ x 1)\n (foo #\'x "ok" ?\\u0041))'
        for bad in ["f", "(xx)", '"doc"', "(+ x 1)", "fo", "x", "ok", "0041"]:
            with self.subTest(bad=bad):
                self.reject(source, bad, "other")

    def test_explicit_data_replacements_and_executable_lambdas(self):
        for before, after in [('"abc"', '"xyz"'), ("'(x)", "'(y)"),
                              ("#'a", "#'b"), ("?\\u0041", "?\\u0042")]:
            source = f"(defun f () {before})"
            self.assertEqual(
                apply_elisp_patch(source, before, after, "f"),
                (f"(defun f () {after})", ""),
            )
        source = "(defsubst f () #'(lambda (x) (+ x 1)))"
        self.assertEqual(
            apply_elisp_patch(source, "(+ x 1)", "(+ x 2)", "f"),
            (source.replace("1", "2"), ""),
        )

    def test_reject_ambiguous_scope_and_escaping_replacement(self):
        source = "(defun f (x) (+ x 1))"
        self.reject(source + source)
        self.reject(source + r"(defun \f () 42)")
        self.reject("(defun f (x) (list (+ x 1) (+ x 1)))")
        self.reject("(defun f (x) (+ x 1)")
        self.reject("(defun f (x) (+ x 1)]")
        for replacement in ["x) (defun g () 2", "x) ;", "(x", '"unterminated',
                            "(+  x 1)", "(+ x 1) ; added comment\n"]:
            with self.subTest(replacement=replacement):
                self.reject(source, after=replacement)
