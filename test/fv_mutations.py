# SPDX-License-Identifier: MIT
"""Reproducible mutation verification runner for djot.el (FV8).

Applies curated, symbol-scoped mutations to isolated temporary copies of the
checkout, verifies clean baseline health first, collects structured ERT test
outcomes (including condition types and call-stack origin) or declaration-aware
Lean 4 proof diagnostics, separates target reachability from analyzed
equivalence, and refuses to credit syntax/definition/runtime/harness failures
as killed mutants.
"""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import asdict, dataclass, field
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check as corpus_check  # noqa: E402

SCHEMA_VERSION = 2

STATUS_KILLED = "Killed"
STATUS_SURVIVED = "Survived"
STATUS_EQUIVALENT = "Equivalent"
STATUS_UNREACHED = "Unreached"
STATUS_INVALID = "Invalid"
STATUS_TIMEOUT = "Timeout"
STATUS_INFRA = "Infrastructure error"

ALL_STATUSES = (
    STATUS_KILLED,
    STATUS_SURVIVED,
    STATUS_EQUIVALENT,
    STATUS_UNREACHED,
    STATUS_INVALID,
    STATUS_TIMEOUT,
    STATUS_INFRA,
)

CORE_EL = ("djot.el", "djot-html.el", "djot-incremental.el", "djot-mode.el")
FV_TESTS_EL = (
    "test/djot-fv.el",
    "test/djot-fv-prefix.el",
    "test/djot-fv-attrs.el",
    "test/djot-fv-stack.el",
    "test/djot-fv-inline.el",
    "test/djot-fv-text.el",
    "test/djot-fv-index.el",
    "test/djot-fv-edits.el",
    "test/djot-fv-events.el",
    "test/djot-fv-cost.el",
)
# Tests that read core source files at compile/load time and must be
# recompiled whenever their target core module changes.
SOURCE_HASH_DEPS = {
    "djot.el": ("test/djot-fv-inline.el", "test/djot-fv-cost.el"),
    "djot-html.el": ("test/djot-fv-cost.el",),
    "djot-incremental.el": ("test/djot-fv-cost.el",),
}

ERT_RAN_RE = re.compile(
    r"Ran (\d+) tests, (\d+) results as expected, (\d+) unexpected"
    r"(?:, (\d+) skipped)?"
)
LEAN_DIAG_RE = re.compile(r"^(.+?):(\d+):(\d+):\s*(error|warning):\s*(.*)$")
LEAN_INFRA_RE = re.compile(
    r"(?:failed to open file|no such file or directory|unknown package|"
    r"unknown module|object file .* does not exist|bad import|"
    r"could not find|error reading file)",
    re.I,
)
LEAN_SYNTAX_RE = re.compile(
    r"(?:expected token|unexpected token|unexpected end of input|"
    r"unknown identifier|unknown constant|unknown tactic|unknown namespace|"
    r"invalid syntax|invalid field|expected command|unterminated)",
    re.I,
)
LEAN_TOP_DECL_RE = re.compile(
    r"^(?:(?:private|protected|noncomputable|partial|unsafe)\s+)*"
    r"(theorem|lemma|example|def|abbrev|structure|inductive|class|"
    r"instance|opaque|axiom|import|open|namespace|section|end|"
    r"variable|universe|set_option|#print|#check|#eval)\b(?:\s+([A-Za-z0-9_'.]+))?"
)

# Backtrace frames to skip when determining whether a bare (error ...) came
# from a test assertion helper vs production code.
_BT_WRAPPER_FRAMES = frozenset(
    {
        "error",
        "signal",
        "apply",
        "funcall",
        "eval",
        "if",
        "when",
        "unless",
        "cond",
        "pcase",
        "progn",
        "prog1",
        "prog2",
        "setq",
        "setf",
        "let",
        "let*",
        "cl-letf",
        "cl-letf*",
        "cl-flet",
        "cl-labels",
        "while",
        "dolist",
        "dotimes",
        "and",
        "or",
        "catch",
        "unwind-protect",
        "save-excursion",
        "save-restriction",
        "with-current-buffer",
        "with-temp-buffer",
    }
)
_TEST_ORIGIN_PREFIXES = ("djot-fv-", "djot-invariants-", "djot-test-")
_CLONE_ORIGIN_PREFIXES = ("djot-fv-clone--",)
_ERT_TOP_FRAMES = frozenset(
    {"handler-bind-1", "ert--run-test-internal", "ert-run-test"}
)
_HARNESS_CONDITIONS = frozenset({"no-catch", "void-function", "void-variable"})


@dataclass(frozen=True)
class Mutation:
    """Single reproducible mutation specification."""

    id: str
    stage: str
    category: str
    file: str
    symbol: str
    summary: str
    before: str
    after: str
    property: str
    suites: tuple[str, ...] = ()
    selector: str = ""
    expected_tests: tuple[str, ...] = ()
    expected_theorems: tuple[str, ...] = ()
    kind: str = "elisp"  # "elisp" or "lean"
    expected_status: str = STATUS_KILLED
    rationale: str = ""
    reach_expr: str = ""


@dataclass
class MutationResult:
    """Structured result for one mutation execution in one mode."""

    id: str
    stage: str
    category: str
    kind: str
    mode: str
    file: str
    symbol: str
    property: str
    summary: str
    status: str
    expected_status: str
    rationale: str
    expected_tests: list[str]
    expected_theorems: list[str]
    executed_tests: list[str]
    failed_tests: list[str]
    test_diagnostics: list[dict[str, Any]]
    lean_diagnostics: list[dict[str, Any]]
    stage_exit_codes: dict[str, int | None]
    exit_code: int | None
    duration_sec: float
    reached: bool | str  # True, False, or "unknown"
    reach_count: int | None
    reach_detail: str
    detail: str
    repro: str


MUTATIONS: tuple[Mutation, ...] = (
    # ---- FV1: Multiline block attribute failure cache ----
    Mutation(
        id="FV1-01",
        stage="FV1",
        category="state",
        file="djot.el",
        symbol="djot--next-attr-line",
        property="Attribute failure cache separates nil/comment/quoted states",
        summary="Collapse the three attribute continuation states into one nil key",
        before="(key (and misses (cons col state)))",
        after="(key (and misses (progn state (cons col nil))))",
        suites=("test/djot-fv-attrs.el",),
        selector="^djot-fv-attr",
        expected_tests=("djot-fv-attribute-cache", "djot-fv-attribute-histories"),
    ),
    Mutation(
        id="FV1-02",
        stage="FV1",
        category="correctness",
        file="djot.el",
        symbol="djot--next-attr-line",
        property="Visible div closer blocks continuation iff width >= min-div",
        summary="Invert div fence width comparison in continuation guard",
        before="(unless (or (and width (<= min-div width))",
        after="(unless (or (and width (>= min-div width))",
        suites=("test/djot-fv-prefix.el", "test/djot-fv-attrs.el"),
        selector=r"^djot-fv-\(prefix\|attr\)",
        expected_tests=(
            "djot-fv-prefix-equivalence",
            "djot-fv-prefix-indented-closer",
            "djot-fv-attribute-cache",
            "djot-fv-attribute-reuse-guards",
        ),
    ),
    Mutation(
        id="FV1-03",
        stage="FV1",
        category="state",
        file="djot.el",
        symbol="djot--try-block-attrs-src",
        property="Failed multiline attribute scan records traversed path keys",
        summary="Skip recording traversed keys on failed multiline attribute scan",
        before=(
            "          (dolist (key (djot--attr-src-path source))\n"
            "            (puthash key context misses)))))))"
        ),
        after=(
            "          (ignore context misses)\n"
            "          (dolist (key (djot--attr-src-path source))\n"
            "            (ignore key)))))))"
        ),
        suites=("test/djot-fv-attrs.el", "test/djot-fv-cost.el"),
        selector=r"^djot-fv-\(attr\|cost-attr\)",
        expected_tests=("djot-fv-attribute-cache", "djot-fv-cost-attr-cache"),
    ),
    Mutation(
        id="FV1-04",
        stage="FV1",
        category="state",
        file="djot.el",
        symbol="djot--try-block-attrs-src",
        property="Failed multiline attribute scan remembers every traversed key",
        summary="Record only the first key in the failure path instead of all keys",
        before=(
            "          (dolist (key (djot--attr-src-path source))\n"
            "            (puthash key context misses)))))))"
        ),
        after=(
            "          (when-let* ((key (car (djot--attr-src-path source))))\n"
            "            (puthash key context misses)))))))"
        ),
        suites=("test/djot-fv-attrs.el",),
        selector="^djot-fv-attr",
        expected_tests=("djot-fv-attribute-cache",),
    ),
    Mutation(
        id="FV1-05",
        stage="FV1",
        category="state",
        file="djot.el",
        symbol="djot--try-block-attrs-src",
        property="Successful attribute scan preserves existing attr-misses entries",
        summary="Clear non-empty attr-misses table on a successful attribute scan",
        before=(
            "    (if (and groups (= (djot--scan-hspace src pos line-end) line-end))\n"
            "        (cons (djot--finish-attrs groups)\n"
            "              (cons (if source (djot--attr-src-next-pos source) next-pos)\n"
            "                    line-end))"
        ),
        after=(
            "    (if (and groups (= (djot--scan-hspace src pos line-end) line-end))\n"
            "        (progn\n"
            "          (when-let* ((m (djot--bstate-attr-misses bs))) (clrhash m))\n"
            "          (cons (djot--finish-attrs groups)\n"
            "                (cons (if source (djot--attr-src-next-pos source) next-pos)\n"
            "                      line-end)))"
        ),
        suites=("test/djot-fv-attrs.el",),
        selector="^djot-fv-attr",
        expected_tests=("djot-fv-attribute-cache",),
    ),
    Mutation(
        id="FV1-06",
        stage="FV1",
        category="cost",
        file="djot.el",
        symbol="djot--next-attr-line",
        property="Attribute failure cache actually reuses recorded misses",
        summary="Disable attr-misses lookup while keeping output identical",
        before="(hit (and key (gethash key misses)))",
        after="(hit (progn key misses nil))",
        suites=("test/djot-fv-attrs.el", "test/djot-fv-cost.el"),
        selector=r"^djot-fv-\(attr\|cost-attr\)",
        expected_tests=("djot-fv-attribute-cache", "djot-fv-cost-attr-cache"),
    ),
    # ---- FV2: Inline cursor reuse and opener stack invariants ----
    Mutation(
        id="FV2-01",
        stage="FV2",
        category="cost",
        file="djot.el",
        symbol="djot--push-inlines",
        property="Inline cursor reuses next-hit when next-hit == i without rescan",
        summary="Re-search trigger when next-hit equals i (<= instead of <)",
        before=(
            "                     (when (< next-hit i)\n"
            "                       (setq next-hit (or (string-match-p special-re str i)"
        ),
        after=(
            "                     (when (<= next-hit i)\n"
            "                       (setq next-hit (or (string-match-p special-re str i)"
        ),
        suites=("test/djot-fv-inline.el", "test/djot-fv-cost.el"),
        selector=r"^djot-fv-\(inline\|cost-inline\)",
        expected_tests=("djot-fv-inline-dispatch", "djot-fv-cost-inline-work"),
    ),
    Mutation(
        id="FV2-02",
        stage="FV2",
        category="state",
        file="djot.el",
        symbol="djot--push-inlines",
        property="Inline cursor stores full-string next-hit without clipping to slice len",
        summary="Clip cached next-hit to inner slice end len instead of full-len",
        before=(
            "                     (when (< next-hit i)\n"
            "                       (setq next-hit (or (string-match-p special-re str i)\n"
            "                                          full-len)))"
        ),
        after=(
            "                     (when (< next-hit i)\n"
            "                       (setq next-hit (min len\n"
            "                                           (or (string-match-p special-re str i)\n"
            "                                               full-len))))"
        ),
        suites=("test/djot-fv-inline.el",),
        selector="^djot-fv-inline",
        expected_tests=("djot-fv-inline-dispatch", "djot-fv-inline-boundaries"),
    ),
    Mutation(
        id="FV2-03",
        stage="FV2",
        category="correctness",
        file="djot.el",
        symbol="djot--pop-through",
        property="Popping a demoted bracket does not overwrite an active head slot",
        summary="Restore demoted bracket head unconditionally (historic FV2 bug)",
        before=(
            "        (when (eq (aref heads key) stack)\n"
            "          (aset heads key (djot--opener-prev stack)))"
        ),
        after="        (aset heads key (djot--opener-prev stack))",
        suites=("test/djot-fv-stack.el",),
        selector="^djot-fv-stack",
        expected_tests=("djot-fv-stack-brackets", "djot-fv-stack-pairs"),
    ),
    Mutation(
        id="FV2-04",
        stage="FV2",
        category="state",
        file="djot.el",
        symbol="djot--pair-delimiter",
        property="Partially closed delimiter run retains same-kind predecessor on reattach",
        summary="Lose opener predecessor when reattaching partially closed run",
        before=(
            "          (if (>= (djot--opener-pos open) (djot--opener-extra open))\n"
            "              (progn\n"
            "                (aset heads key open)\n"
            "                (setf (djot--pidx-stack st) open))"
        ),
        after=(
            "          (if (>= (djot--opener-pos open) (djot--opener-extra open))\n"
            "              (progn\n"
            "                (setf (djot--opener-prev open) nil)\n"
            "                (aset heads key open)\n"
            "                (setf (djot--pidx-stack st) open))"
        ),
        suites=("test/djot-fv-stack.el",),
        selector="^djot-fv-stack",
        expected_tests=("djot-fv-stack-pairs", "djot-fv-stack-brackets"),
    ),
    Mutation(
        id="FV2-05",
        stage="FV2",
        category="state",
        file="djot.el",
        symbol="djot--pair-close-paren",
        property="Closing link target restores saved literal bracket balance stack",
        summary="Forget to restore saved literal brackets stack on link close",
        before=(
            "            (setf (djot--pidx-stack st)\n"
            "                  (djot--pop-through heads (djot--pidx-stack st) open)\n"
            "                  (djot--pidx-brackets st) balance)))"
        ),
        after=(
            "            (ignore balance)\n"
            "            (setf (djot--pidx-stack st)\n"
            "                  (djot--pop-through heads (djot--pidx-stack st) open))))"
        ),
        suites=("test/djot-fv-stack.el",),
        selector="^djot-fv-stack",
        expected_tests=("djot-fv-stack-pairs",),
    ),
    Mutation(
        id="FV2-06",
        stage="FV2",
        category="correctness",
        file="djot.el",
        symbol="djot--pair-delimiter",
        property="Pending link destination cannot close a delimiter outside the link",
        summary="Drop pending destination cross-layer delimiter protection",
        before=(
            "     ((and open pending\n"
            "           (eq (djot--pending-opener pending)\n"
            "               (aref heads (djot--bracket-slot)))\n"
            "           (< (djot--opener-pos open) (djot--pending-close pending))\n"
            "           (or explicit (not (djot--ws-char-p prev))))\n"
            "      ;; A target cannot close a marker from outside the link.\n"
            "      nil)"
        ),
        after=(
            "     ((and nil open pending\n"
            "           (eq (djot--pending-opener pending)\n"
            "               (aref heads (djot--bracket-slot)))\n"
            "           (< (djot--opener-pos open) (djot--pending-close pending))\n"
            "           (or explicit (not (djot--ws-char-p prev))))\n"
            "      nil)"
        ),
        suites=("test/djot-fv-stack.el",),
        selector="^djot-fv-stack",
        expected_tests=("djot-fv-stack-pairs",),
    ),
    Mutation(
        id="FV2-07",
        stage="FV2",
        category="cost",
        file="djot.el",
        symbol="djot--pair-delimiter",
        property="Consecutive identical delimiters collapse into one run opener",
        summary="Disable consecutive delimiter run collapsing (push char by char)",
        before=(
            "             (if (or quote-p (not (eq next c)))\n"
            "                 (djot--make-opener key i open (djot--pidx-stack st))"
        ),
        after=(
            "             (if (or t quote-p (not (eq next c)))\n"
            "                 (djot--make-opener key i open (djot--pidx-stack st))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    Mutation(
        id="FV2-08",
        stage="FV2",
        category="cost",
        file="djot.el",
        symbol="djot--inline-has-rbracket-p",
        property="Missing closing bracket is cached to prevent repeated full scans",
        summary="Disable missing closing-bracket negative cache",
        before=(
            "        (setf (djot--istate-no-rbracket st) t)\n"
            "        nil))))"
        ),
        after=(
            "        (ignore st)\n"
            "        nil))))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    # ---- FV3: Multibyte text, normalization and slice maps ----
    Mutation(
        id="FV3-01",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--chars-slice",
        property="Raw eight-bit vector slice preserves multibyte character representation",
        summary="Drop multibyte tag when slicing a raw eight-bit character vector",
        before="(if (vectorp part) (concat (make-string 0 0 t) part) part))))",
        after="(if (vectorp part) (concat part) part))))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-",
        expected_tests=(
            "djot-fv-text-slices",
            "djot-fv-text-joins",
            "djot-fv-text-refs",
            "djot-fv-text-random-and-e2e",
        ),
    ),
    Mutation(
        id="FV3-02",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--join-lines",
        property="Folded line joins preserve literal standalone CR",
        summary="Strip literal CR in folded quoted attribute mode",
        before="(if (or (= ch ?\\n) (and (not fold) (= ch ?\\r)))",
        after="(if (or (= ch ?\\n) (= ch ?\\r))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-joins$",
        expected_tests=("djot-fv-text-joins",),
    ),
    Mutation(
        id="FV3-03",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--normalize-ref",
        property="Long multibyte bounded reference slices still fold whitespace",
        summary="Skip whitespace folding on long multibyte bounded slices",
        before=(
            "              (or (not end) (= end (length str)) (/= (aref str end) ?\\])\n"
            "                  (< (string-match-p \"[]\\t\\n\\r]\\\\|  \" str start) limit)))))"
        ),
        after="              nil)))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-refs$",
        expected_tests=("djot-fv-text-refs",),
    ),
    Mutation(
        id="FV3-04",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--slice-map-pos",
        property="Exclusive-end slice-map binary search keeps zero-gap boundary on left segment",
        summary="Use strict < instead of <= in binary search for exclusive end",
        before="(if (<= pos (djot--sseg-lend (aref smap mid)))",
        after="(if (< pos (djot--sseg-lend (aref smap mid)))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-smaps$",
        expected_tests=("djot-fv-text-smaps",),
    ),
    Mutation(
        id="FV3-05",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--split-table-cells",
        property="Table cell splitter skips both chars of non-pipe backslash escapes",
        summary="Advance by 1 instead of 2 past non-pipe backslash escape in table",
        before="         (t (setq i (+ hit 2))))))",
        after="         (t (setq i (+ hit 1))))))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-smaps$",
        expected_tests=("djot-fv-text-smaps",),
    ),
    # ---- FV4: Deferred-offset interval index algebra ----
    Mutation(
        id="FV4-01",
        stage="FV4",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-shift",
        property="Deferred shift adjusts beg on pivots strictly after slot",
        summary="Omit beg adjustment when shifting pivots strictly after slot",
        before=(
            "              (setf (djot--node-beg entry) (+ delta (djot--node-beg entry)))\n"
            "              (setq hi mid))))))))"
        ),
        after="              (setq hi mid))))))))",
        suites=("test/djot-fv-index.el",),
        selector="^djot-fv-index-",
        expected_tests=(
            "djot-fv-index-shifts",
            "djot-fv-index-overwrite-and-resize",
            "djot-fv-index-seeded-histories",
        ),
    ),
    Mutation(
        id="FV4-02",
        stage="FV4",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-overwrite",
        property="In-place overwrite preserves old pivot deferred shift",
        summary="Zero out pivot shift instead of preserving old shift on overwrite",
        before="(setf (djot--node-shift entry) (djot--node-shift old))",
        after="(setf (djot--node-shift entry) 0)",
        suites=("test/djot-fv-index.el",),
        selector="^djot-fv-index-",
        expected_tests=("djot-fv-index-overwrite-and-resize", "djot-fv-index-seeded-histories"),
    ),
    Mutation(
        id="FV4-03",
        stage="FV4",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-resize",
        property="Index resize applies suffix delta to entries after replaced span",
        summary="Drop suffix delta when resizing interval index",
        before="(offset (+ (aref offsets i) (if after delta 0)))",
        after="(offset (progn delta (aref offsets i)))",
        suites=("test/djot-fv-index.el",),
        selector="^djot-fv-index-",
        expected_tests=("djot-fv-index-overwrite-and-resize", "djot-fv-index-seeded-histories"),
    ),
    Mutation(
        id="FV4-04",
        stage="FV4",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-resize",
        property="Index resize copies range entry before updating chunk index",
        summary="Mutate old range chunk in place when offset=0 and shift=0",
        before=(
            "          (unless (and (zerop offset) (zerop (djot--node-shift entry))\n"
            "                       (zerop cs))\n"
            "            (setq entry (copy-sequence old))"
        ),
        after=(
            "          (unless (and (zerop offset) (zerop (djot--node-shift entry))\n"
            "                       (zerop cs))\n"
            "            (unless (and (zerop offset) (zerop (djot--node-shift entry)))\n"
            "              (setq entry (copy-sequence old)))"
        ),
        suites=("test/djot-fv-index.el",),
        selector="^djot-fv-index-",
        expected_tests=(
            "djot-fv-index-chunk-only-resize",
            "djot-fv-index-seeded-histories",
        ),
    ),
    Mutation(
        id="FV4-05",
        stage="FV4",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-resize",
        property="Index resize migrates source-path cache keys for copied entries",
        summary="Drop source-path cache migration when copying shifted entries",
        before=(
            "          (when-let* ((data (and paths (not (eq old entry))\n"
            "                                 (gethash old paths))))\n"
            "            (remhash old paths)\n"
            "            (puthash entry data paths))"
        ),
        after=(
            "          (when-let* ((data (and nil paths (not (eq old entry))\n"
            "                                 (gethash old paths))))\n"
            "            (remhash old paths)\n"
            "            (puthash entry data paths))"
        ),
        suites=("test/djot-fv-index.el",),
        selector="^djot-fv-index-",
        expected_tests=("djot-fv-index-overwrite-and-resize", "djot-fv-index-seeded-histories"),
    ),
    Mutation(
        id="FV4-06",
        stage="FV4",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-shift",
        property="Deferred shift does not invoke O(n) expand-offsets",
        summary="Run an unnecessary throwaway expand-offsets inside djot--edit-shift",
        before=(
            "  (let ((lo 0) (hi (length index)))\n"
            "    (while (< lo hi)\n"
            "      (let ((mid (/ (+ lo hi) 2)))\n"
            "        (if (< mid slot)"
        ),
        after=(
            "  (let ((lo 0) (hi (length index)))\n"
            "    (djot--edit-expand-offsets index (make-vector hi 0) 0 hi 0)\n"
            "    (while (< lo hi)\n"
            "      (let ((mid (/ (+ lo hi) 2)))\n"
            "        (if (< mid slot)"
        ),
        suites=("test/djot-fv-index.el", "test/djot-fv-cost.el"),
        selector=r"^djot-fv-\(index-work\|cost-index\)",
        expected_tests=("djot-fv-index-work-and-deferred", "djot-fv-cost-index-ops"),
    ),
    Mutation(
        id="FV4-07",
        stage="FV4",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-shift",
        property="Deferred shift performs O(log n) reads and loop steps",
        summary="Hand-written O(n) read-only vector scan inside djot--edit-shift",
        before=(
            "  (let ((lo 0) (hi (length index)))\n"
            "    (while (< lo hi)\n"
            "      (let ((mid (/ (+ lo hi) 2)))\n"
            "        (if (< mid slot)"
        ),
        after=(
            "  (let ((lo 0) (hi (length index)) (acc 0))\n"
            "    (dotimes (k hi) (setq acc (+ acc (djot--node-beg (aref index k)))))\n"
            "    (ignore acc)\n"
            "    (while (< lo hi)\n"
            "      (let ((mid (/ (+ lo hi) 2)))\n"
            "        (if (< mid slot)"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-index-ops$",
        expected_tests=("djot-fv-cost-index-ops",),
    ),
    # ---- FV5: Edit histories, snapshots, undo/redo and interrupts ----
    Mutation(
        id="FV5-01",
        stage="FV5",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-after",
        property="Local edits actually publish incremental updates instead of full rebuild",
        summary="Invalidate entire incremental cache on every local edit",
        before="(djot--edit-after-local cache pending beg end delta tick))",
        after=(
            "(djot--edit-after-invalidate\n"
            "           cache beg end old-length delta tick nil nil))"
        ),
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-local-rules$",
        expected_tests=("djot-fv-edits-local-rules",),
    ),
    Mutation(
        id="FV5-02",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-trim-tail",
        property="Trimming trailing LFs keeps block-end aligned with range-end",
        summary="Forget to update block-end when trimming trailing LFs",
        before=(
            "        (setf (djot--range-end range) (+ (djot--range-end range) (- cut end))\n"
            "              (djot--block-end block)\n"
            "              (+ (djot--block-end block) (- (1+ cut) limit)))"
        ),
        after=(
            "        (ignore block limit)\n"
            "        (setf (djot--range-end range) (+ (djot--range-end range) (- cut end)))"
        ),
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-",
        expected_tests=(
            "djot-fv-edits-interrupt-recovery",
            "djot-fv-edits-seeded",
            "djot-fv-edits-local-rules",
        ),
    ),
    Mutation(
        id="FV5-03",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-publish-ranges",
        property="Local heading rename registers new ID in used-ids table",
        summary="Skip updating used-ids table on local heading rename",
        before=(
            "      (pcase-let ((`(,state ,old-id ,new-id) change)\n"
            "                  (used-ids (djot--ctx-used-ids ctx)))\n"
            "        (remhash old-id used-ids)\n"
            "        (puthash new-id 1 used-ids)\n"
            "        (setf (djot--heading-state-id state) new-id)))"
        ),
        after=(
            "      (ignore ctx)\n"
            "      (pcase-let ((`(,state _ ,new-id) change))\n"
            "        (setf (djot--heading-state-id state) new-id)))"
        ),
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-local-rules$",
        expected_tests=("djot-fv-edits-local-rules",),
    ),
    Mutation(
        id="FV5-04",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-publish-ranges",
        property="Local heading rename releases old ID from used-ids table",
        summary="Forget to remove old heading ID from used-ids after rename",
        before=(
            "        (remhash old-id used-ids)\n"
            "        (puthash new-id 1 used-ids)"
        ),
        after=(
            "        (ignore old-id)\n"
            "        (puthash new-id 1 used-ids)"
        ),
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-local-rules$",
        expected_tests=("djot-fv-edits-local-rules",),
    ),
    Mutation(
        id="FV5-05",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-publish-ranges",
        property="Local heading edit marks cache refs as stale-links",
        summary="Forget to mark refs as stale-links after local heading edit",
        before=(
            "    (when (and heading-hit (null (djot--cache-refs cache)))\n"
            "      (setf (djot--cache-refs cache) 'stale-links))"
        ),
        after="    (ignore heading-hit)",
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-local-rules$",
        expected_tests=("djot-fv-edits-local-rules",),
    ),
    Mutation(
        id="FV5-06",
        stage="FV5",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-code-slices",
        property="Local code edit rejects newly inserted interior closing fence",
        summary="Ignore newly inserted interior closing code fence on local edit",
        before=(
            "        (if (djot--code-fence-close-p text ch cnt pos lend)\n"
            "            (setq closed t)\n"
            "          (push (cons pos lend) slices)\n"
            "          (setq pos (if nl (1+ nl) len)))"
        ),
        after=(
            "        (ignore ch cnt)\n"
            "        (when nil (setq closed t))\n"
            "        (push (cons pos lend) slices)\n"
            "        (setq pos (if nl (1+ nl) len))"
        ),
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-local-rules$",
        expected_tests=("djot-fv-edits-local-rules",),
    ),
    Mutation(
        id="FV5-07",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-after-local",
        property="Local list-item edit shifts per-item sub-index by delta",
        summary="Forget to shift per-item sub-index on list-item edit",
        before=(
            "      (when (and items (not (zerop delta)))\n"
            "        (djot--edit-shift items item-slot delta)))"
        ),
        after="      (ignore items item-slot))",
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-",
        expected_tests=("djot-fv-edits-local-rules", "djot-fv-edits-seeded"),
    ),
    Mutation(
        id="FV5-08",
        stage="FV5",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-heading-id-change",
        property="Local heading rename rejects reuse when numbered suffix IDs exist",
        summary="Disable heading suffix collision guard djot--edit-heading-suffix-used-p",
        before="             (not (djot--edit-heading-suffix-used-p cur-id used-ids))",
        after="             t",
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-",
        expected_tests=("djot-fv-edits-local-rules",),
    ),
    # ---- FV6: Event consumption, Pull handoff and HTML rendering ----
    Mutation(
        id="FV6-01",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--render-html-string",
        property="HTML flush defers while close-stack top holds integer footnote/heading",
        summary="Remove integer close-stack guard before flushing HTML chunks",
        before=(
            "      (when (and (>= chunk-n djot--html-flush-threshold)\n"
            "                 out\n"
            "                 (or (null close-stack)\n"
            "                     (not (integerp (car close-stack)))))"
        ),
        after=(
            "      (when (and (>= chunk-n djot--html-flush-threshold)\n"
            "                 out)"
        ),
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-flush-boundaries$",
        expected_tests=("djot-fv-events-flush-boundaries",),
    ),
    Mutation(
        id="FV6-02",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--html-fold-attrs",
        property="HTML attribute case-folding prefers exact lowercase spelling (HTML-02)",
        summary="Drop lowercase spelling preference when folding HTML attributes",
        before=(
            "              ((equal key (car attr))\n"
            "               (setcar slot attr))"
        ),
        after=(
            "              ((equal key (car attr))\n"
            "               (ignore slot))"
        ),
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-literal-fragments$",
        expected_tests=("djot-fv-events-literal-fragments",),
    ),
    Mutation(
        id="FV6-03",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--push-image",
        property="Nested image alt text excludes synthetic opener text",
        summary="Corrupt nested image alt text collection inside djot--push-image",
        before="        ('start (when (eq (cadr event) 'image) (setq depth (1+ depth))))",
        after="        ('start (when (eq (cadr event) 'image) (setq depth (1+ depth)) (push \"X\" pieces)))",
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-literal-fragments$",
        expected_tests=("djot-fv-events-literal-fragments",),
    ),
    Mutation(
        id="FV6-04",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--html-consider-title",
        property="HTML page export extracts title from first unread H1 or fallback heading",
        summary="Disable automatic page title extraction from headings",
        before="  (when (and (not (car titles)) (or (= level 1) (not (cdr titles))))",
        after="  (when (and nil (not (car titles)) (or (= level 1) (not (cdr titles))))",
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-page-title$",
        expected_tests=("djot-fv-events-page-title",),
    ),
    Mutation(
        id="FV6-05",
        stage="FV6",
        category="state",
        file="djot-html.el",
        symbol="djot--html-resume",
        property="Pull-to-HTML resume restores loose tight-stack inside div",
        summary="Omit div from tight-stack recovery on Pull-to-HTML handoff",
        before="             ((or 'blockquote 'div) (push nil tight))",
        after="             ('blockquote (push nil tight))",
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-pull-handoff$",
        expected_tests=("djot-fv-events-pull-handoff",),
    ),
    Mutation(
        id="FV6-06",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--html-ends-newline-p",
        property="Trailing newline check inspects flushed chunks when out is empty",
        summary="Ignore previously flushed chunks when checking trailing newline",
        before=(
            "  (let ((p (or out flushed))\n"
            "        (second (and out flushed))"
        ),
        after=(
            "  (ignore flushed)\n"
            "  (let ((p out)\n"
            "        (second nil)"
        ),
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-ends-newline$",
        expected_tests=("djot-fv-events-ends-newline",),
    ),
    Mutation(
        id="FV6-07",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--html-attrs",
        property="Generated class merges with uppercase user attributes (HTML-02)",
        summary="Drop generated class when user attributes contain uppercase names",
        before=(
            "     (tail (djot--html-fold-attrs\n"
            "            (if class (cons (cons \"class\" class) attrs) attrs)))"
        ),
        after="     (tail (djot--html-fold-attrs attrs))",
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-",
        expected_tests=("djot-fv-events-literal-fragments",),
    ),
    Mutation(
        id="FV6-EQ1",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--push-heading-open",
        property="Bare level-6 heading HTML output contract",
        summary="Route bare <h6> through prebuilt \"<h6\" + \">\" instead of bare \"<h6>\" constant",
        before=(
            "  (if (and (null attrs) (<= lvl 6))\n"
            "      (cons (aref djot--heading-bare-open-tags lvl) out)"
        ),
        after=(
            "  (if (and (null attrs) (<= lvl 5))\n"
            "      (cons (aref djot--heading-bare-open-tags lvl) out)"
        ),
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-",
        expected_tests=(),
        expected_status=STATUS_EQUIVALENT,
        rationale=(
            "Bare level-6 heading falls through to the second (<= lvl 6) branch, "
            "pushing prebuilt \"<h6\" from djot--heading-open-tags followed by \">\". "
            "It does not call format; it allocates one extra cons cell while "
            "producing identical HTML and event output."
        ),
        reach_expr="(and (= (nth 0 args) 6) (null (nth 1 args)))",
    ),
    # ---- FV7: Output-preserving performance & resource regressions ----
    Mutation(
        id="FV7-01",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--inline-read-delimiter",
        property="Simple inline delimiters avoid building the pair index",
        summary="Bypass plain delimiter shortcut so simple text always builds pairs",
        before=(
            "         (plain (and can-open (not (djot--istate-pairs st))\n"
            "                     (djot--plain-delimiter-close str next len c)))"
        ),
        after="         (plain nil)",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    Mutation(
        id="FV7-02",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--pair-autolink",
        property="Autolink label-closer check stops at closing > instead of scanning to end",
        summary="Search to end of string for ] instead of stopping at autolink >",
        before=(
            "               (pos (string-match-p \"[]>]\" str (1+ i))))\n"
            "          (while (and (< pos limit) (not bare-close)\n"
            "                      (not (djot--label-suffix-p str pos end)))\n"
            "            (setq pos (string-match-p \"[]>]\" str (1+ pos))))\n"
            "          (and (= pos limit) tail))))))"
        ),
        after=(
            "               (pos (or (string-match-p \"[]]\" str (1+ i)) limit)))\n"
            "          (while (and (< pos limit) (not bare-close)\n"
            "                      (not (djot--label-suffix-p str pos end)))\n"
            "            (setq pos (or (string-match-p \"[]]\" str (1+ pos)) limit)))\n"
            "          (and (>= pos limit) tail))))))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    Mutation(
        id="FV7-03",
        stage="FV7",
        category="state",
        file="djot.el",
        symbol="djot--pass1-merge-notes",
        property="Footnote merge notifies observer once per transferred entry (no second pass)",
        summary="Run a second linear pass that duplicates observer-visible footnote callbacks",
        before=(
            "  (dolist (table (nreverse tables))\n"
            "    (maphash (lambda (key body)\n"
            "               (unless (gethash key notes)\n"
            "                 (djot--obs-def obs notes key table nil)\n"
            "                 (puthash key body notes)))\n"
            "             table)))"
        ),
        after=(
            "  (let ((ordered (nreverse tables)))\n"
            "    (dolist (table ordered)\n"
            "      (maphash (lambda (key body)\n"
            "                 (djot--obs-def obs notes key table nil)\n"
            "                 (unless (gethash key notes)\n"
            "                   (puthash key body notes)))\n"
            "               table))\n"
            "    (dolist (table ordered)\n"
            "      (maphash (lambda (key _body)\n"
            "                 (djot--obs-def obs notes key table nil))\n"
            "               table))))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-stream-and-html$",
        expected_tests=("djot-fv-cost-stream-and-html",),
    ),
    Mutation(
        id="FV7-04",
        stage="FV7",
        category="cost",
        file="djot-html.el",
        symbol="djot--render-html-string",
        property="HTML output flush triggers at exact djot--html-flush-threshold",
        summary="Off-by-one (> instead of >=) on HTML output flush threshold",
        before="      (when (and (>= chunk-n djot--html-flush-threshold)",
        after="      (when (and (> chunk-n djot--html-flush-threshold)",
        suites=("test/djot-fv-cost.el", "test/djot-fv-events.el"),
        selector=r"^djot-fv-\(cost-stream\|events-flush\)",
        expected_tests=(
            "djot-fv-cost-stream-and-html",
            "djot-fv-events-flush-boundaries",
        ),
    ),
    Mutation(
        id="FV7-05",
        stage="FV7",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-locate",
        property="Interval locate performs O(log n) reads and steps without linear pre-scan",
        summary="Add a full linear read-only scan before binary search in locate",
        before="(let ((lo 0) (hi (length index)) (shift 0) selected)",
        after=(
            "(let ((lo 0) (hi (length index)) (shift 0) (acc 0) selected)\n"
            "    (dotimes (k hi) (setq acc (+ acc (djot--node-end (aref index k)))))\n"
            "    (ignore acc)"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-index-ops$",
        expected_tests=("djot-fv-cost-index-ops",),
    ),
    Mutation(
        id="FV7-06",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--try-block-attrs-src",
        property="Attribute cache writes each failed path key once without redundant rewrites",
        summary="Repeat puthash for each failed path key leaving final table unchanged",
        before=(
            "          (dolist (key (djot--attr-src-path source))\n"
            "            (puthash key context misses)))))))"
        ),
        after=(
            "          (dotimes (_ (length (djot--attr-src-path source)))\n"
            "            (dolist (key (djot--attr-src-path source))\n"
            "              (puthash key context misses))))))))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-attr-cache$",
        expected_tests=("djot-fv-cost-attr-cache",),
    ),
    Mutation(
        id="FV7-07",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--pop-through",
        property="Opener pop-through reads parent chain only for popped frames",
        summary="Add extra full parent-chain walk before popping in djot--pop-through",
        before="  (let ((rest (djot--opener-parent match)))",
        after=(
            "  (let ((walk stack) (extra 0))\n"
            "    (while walk (setq extra (1+ extra) walk (djot--opener-parent walk)))\n"
            "    (ignore extra))\n"
            "  (let ((rest (djot--opener-parent match)))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    Mutation(
        id="FV7-08",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--scan-destination",
        property="Destination decoder scans within confirmed target bounds only",
        summary="Add extra full-string search to end of str inside djot--scan-destination",
        before="  (let ((i start) parts hit)",
        after=(
            "  (let ((i start) parts hit)\n"
            "    (ignore (string-search \"\\0\" str start))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    Mutation(
        id="FV7-09",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--inline-has-rbrace-p",
        property="Missing closing brace is cached to prevent repeated full scans",
        summary="Disable missing closing-brace negative cache",
        before=(
            "        (setf (djot--istate-no-rbrace st) t)\n"
            "        nil))))"
        ),
        after=(
            "        (ignore st)\n"
            "        nil))))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    Mutation(
        id="FV7-10",
        stage="FV7",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-shift",
        property="Deferred shift avoids indirect higher-order full scans (mapc)",
        summary="Add mapc read-only full traversal over index inside djot--edit-shift",
        before=(
            "  (let ((lo 0) (hi (length index)))\n"
            "    (while (< lo hi)\n"
            "      (let ((mid (/ (+ lo hi) 2)))\n"
            "        (if (< mid slot)"
        ),
        after=(
            "  (let ((lo 0) (hi (length index)) (extra 0))\n"
            "    (mapc (lambda (e) (when (djot--node-end e) (setq extra (1+ extra)))) index)\n"
            "    (ignore extra)\n"
            "    (while (< lo hi)\n"
            "      (let ((mid (/ (+ lo hi) 2)))\n"
            "        (if (< mid slot)"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-index-ops$",
        expected_tests=("djot-fv-cost-index-ops",),
    ),
    Mutation(
        id="FV7-11",
        stage="FV7",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-shift",
        property="Deferred shift stays O(log n) for negative deltas as well as positive",
        summary="Add linear read-only scan only when delta < 0 inside djot--edit-shift",
        before=(
            "  (let ((lo 0) (hi (length index)))\n"
            "    (while (< lo hi)\n"
            "      (let ((mid (/ (+ lo hi) 2)))\n"
            "        (if (< mid slot)"
        ),
        after=(
            "  (let ((lo 0) (hi (length index)) (extra 0))\n"
            "    (when (< delta 0) (dotimes (k hi) (setq extra (+ extra (djot--node-beg (aref index k))))))\n"
            "    (ignore extra)\n"
            "    (while (< lo hi)\n"
            "      (let ((mid (/ (+ lo hi) 2)))\n"
            "        (if (< mid slot)"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-index-ops$",
        expected_tests=("djot-fv-cost-index-ops",),
    ),
    Mutation(
        id="FV7-12",
        stage="FV7",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-resize",
        property="Index resize reuses clean prefix nodes without redundant copy-sequence",
        summary="Copy clean prefix nodes in djot--edit-resize without modifying fields",
        before=(
            "          (unless (and (zerop offset) (zerop (djot--node-shift entry))\n"
            "                       (zerop cs))\n"
            "            (setq entry (copy-sequence old))"
        ),
        after=(
            "          (when (and (zerop offset) (zerop (djot--node-shift entry)) (zerop cs))\n"
            "            (setq entry (copy-sequence old)))\n"
            "          (unless (and (zerop offset) (zerop (djot--node-shift entry))\n"
            "                       (zerop cs))\n"
            "            (setq entry (copy-sequence old))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-index-ops$",
        expected_tests=("djot-fv-cost-index-ops",),
    ),
    Mutation(
        id="FV7-13",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--pass1-merge-notes",
        property="Footnote merge visits each child table entry once (O(F), not O(F^2))",
        summary="Add quadratic read-only maphash scan preserving output and observer callbacks",
        before="  (dolist (table (nreverse tables))",
        after=(
            "  (let ((extra 0))\n"
            "    (dotimes (_ (length tables))\n"
            "      (dolist (child tables)\n"
            "        (maphash (lambda (_k _v) (setq extra (1+ extra))) child)))\n"
            "    (ignore extra))\n"
            "  (dolist (table (nreverse tables))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-stream-and-html$",
        expected_tests=("djot-fv-cost-stream-and-html",),
    ),
    Mutation(
        id="FV7-14",
        stage="FV7",
        category="cost",
        file="djot-html.el",
        symbol="djot--push-image",
        property="Nested image alt extraction consumes cursor in one linear pass",
        summary="Call (length cursor) on every consumed image child event (O(d^2))",
        before="    (while (and (> depth 0) (setq event (djot--next-html-event cursor pstate)))",
        after=(
            "    (while (and (> depth 0) (setq event (djot--next-html-event cursor pstate)))\n"
            "      (ignore (length cursor))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-stream-and-html$",
        expected_tests=("djot-fv-cost-stream-and-html",),
    ),
    Mutation(
        id="FV7-EQ1",
        stage="FV7",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-locate",
        property="Vector read instrumentation counts equivalent elt access accurately",
        summary="Replace (aref index mid) with equivalent (elt index mid) in djot--edit-locate",
        before=(
            "             (entry (aref index mid))\n"
            "             (pivot (if by-slot mid (+ shift (djot--node-end entry))))"
        ),
        after=(
            "             (entry (elt index mid))\n"
            "             (pivot (if by-slot mid (+ shift (djot--node-end entry))))"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-index-ops$",
        expected_tests=(),
        expected_status=STATUS_EQUIVALENT,
        rationale=(
            "On a vector INDEX, (elt index mid) performs the same O(1) slot lookup "
            "as (aref index mid) and is counted identically by FV7.3 probes."
        ),
    ),
    # ---- LEAN: Proof soundness mutations across all three Lean files ----
    Mutation(
        id="LEAN-01",
        stage="LEAN",
        category="lean",
        file="test/lean/AttrCache.lean",
        symbol="tighter",
        property="Fence threshold monotonicity permits narrower-or-equal reuse only",
        summary="Invert fence threshold monotonicity direction in AttrCache.lean",
        before="  | some m, some old => decide (m ≤ old)",
        after="  | some m, some old => decide (old ≤ m)",
        kind="lean",
        expected_theorems=(
            "blocks_mono",
            "hit_iff",
            "hit_sound",
        ),
    ),
    Mutation(
        id="LEAN-02",
        stage="LEAN",
        category="lean",
        file="test/lean/AttrCache.lean",
        symbol="blocks",
        property="Div closer blocks continuation when width >= min-div",
        summary="Make blocks always return false in AttrCache.lean",
        before="  | some m, some w => decide (m ≤ w)",
        after="  | some _, some _ => false",
        kind="lean",
        expected_theorems=(
            "minimum_spec",
            "attrAux_blocks",
            "attrContext_limit",
            "hit_iff",
        ),
    ),
    Mutation(
        id="LEAN-03",
        stage="LEAN",
        category="lean",
        file="test/lean/Inline.lean",
        symbol="guardedRestore",
        property="Guarded pop only restores head when popped frame is current head",
        summary="Remove head identity guard in Inline.lean guardedRestore",
        before="  if heads f.key = some f.id then put heads f.key f.prev else heads",
        after="  put heads f.key f.prev",
        kind="lean",
        expected_theorems=("pop_spec", "multi_step_spec", "example"),
    ),
    Mutation(
        id="LEAN-04",
        stage="LEAN",
        category="lean",
        file="test/lean/Inline.lean",
        symbol="replay",
        property="Inline cursor replay avoids rescanning when cached hit == i",
        summary="Re-search when cached hit equals i (<= instead of <) in Inline.lean",
        before="    let p := if hit < i then search trigger n i else (hit, 0)",
        after="    let p := if hit ≤ i then search trigger n i else (hit, 0)",
        kind="lean",
        expected_theorems=("replay_spec", "run_spec"),
    ),
    Mutation(
        id="LEAN-05",
        stage="LEAN",
        category="lean",
        file="test/lean/IntervalIndex.lean",
        symbol="trimEnd",
        property="End-only trim leaves deferred offsets unchanged",
        summary="Modify deferred shift inside trimEnd in IntervalIndex.lean",
        before=(
            "  fun i => if i = slot then { nodes i with stop := (nodes i).stop + delta } else nodes i"
        ),
        after=(
            "  fun i => if i = slot then "
            "{ nodes i with stop := (nodes i).stop + delta, shift := (nodes i).shift + delta } "
            "else nodes i"
        ),
        kind="lean",
        expected_theorems=("trimEnd_preserves_offsets", "trimEnd_spec"),
    ),
    Mutation(
        id="LEAN-06",
        stage="LEAN",
        category="lean",
        file="test/lean/IntervalIndex.lean",
        symbol="locateLoopTraced",
        property="Left-branch locate step increment in unified locateLoopTraced is +1",
        summary="Change only the left-descent step increment from +1 to +2 in locateLoopTraced",
        before=(
            "      let r := locateLoopTraced nodes key bySlot lo mid shift (some shift)\n"
            "      (r.1, r.2 + 1)"
        ),
        after=(
            "      let r := locateLoopTraced nodes key bySlot lo mid shift (some shift)\n"
            "      (r.1, r.2 + 2)"
        ),
        kind="lean",
        expected_theorems=("locateLoopTraced_snd_le", "editLocateSteps_log", "editLocateSteps_16_0"),
    ),
    Mutation(
        id="LEAN-07",
        stage="LEAN",
        category="lean",
        file="test/lean/IntervalIndex.lean",
        symbol="locateLoopTraced",
        property="Unified locateLoopTraced rejects under-counting (+0) via exact witnesses",
        summary="Change left-descent step increment from +1 to +0 in locateLoopTraced",
        before=(
            "      let r := locateLoopTraced nodes key bySlot lo mid shift (some shift)\n"
            "      (r.1, r.2 + 1)"
        ),
        after=(
            "      let r := locateLoopTraced nodes key bySlot lo mid shift (some shift)\n"
            "      (r.1, r.2 + 0)"
        ),
        kind="lean",
        expected_theorems=("editLocateSteps_pos", "editLocateSteps_16_0"),
    ),
    Mutation(
        id="LEAN-08",
        stage="LEAN",
        category="lean",
        file="test/lean/IntervalIndex.lean",
        symbol="expandOffsetsTraced",
        property="Unified expandOffsetsTraced visits both subtrees and matches expandOffsets",
        summary="Skip right subtree recursion inside expandOffsetsTraced",
        before=(
            "    let shift := (nodes mid).shift\n"
            "    let out1 := fun k => if k = mid then acc else out k\n"
            "    let r1 := expandOffsetsTraced nodes lo mid acc out1\n"
            "    let r2 := expandOffsetsTraced nodes (mid + 1) hi (acc + shift) r1.1\n"
            "    (r2.1, 1 + r1.2 + r2.2)"
        ),
        after=(
            "    let _shift := (nodes mid).shift\n"
            "    let out1 := fun k => if k = mid then acc else out k\n"
            "    let r1 := expandOffsetsTraced nodes lo mid acc out1\n"
            "    (r1.1, 1 + r1.2)"
        ),
        kind="lean",
        expected_theorems=("expandOffsetsTraced_fst", "expandOffsetsTraced_snd"),
    ),
)


# ---------------------------------------------------------------------------
# Symbol-scoped patching and declaration parsing
# ---------------------------------------------------------------------------


def _find_elisp_symbol_spans(text: str, symbol: str) -> list[tuple[int, int]]:
    """Return character spans (start, end) of top-level definitions of SYMBOL."""
    n = len(text)
    i = 0
    spans: list[tuple[int, int]] = []
    def_heads = {"defun", "defsubst", "defmacro", "cl-defun", "cl-defsubst"}

    def skip_ws_and_comments(pos: int) -> int:
        while pos < n:
            ch = text[pos]
            if ch in " \t\r\n\f":
                pos += 1
            elif ch == ";":
                nl = text.find("\n", pos)
                pos = n if nl < 0 else nl + 1
            else:
                break
        return pos

    def read_token(pos: int) -> tuple[str, int]:
        start = pos
        while pos < n and text[pos] not in " \t\r\n\f()[]'\";`":
            if text[pos] == "\\" and pos + 1 < n:
                pos += 2
            else:
                pos += 1
        return text[start:pos], pos

    def skip_sexp(pos: int) -> int:
        pos = skip_ws_and_comments(pos)
        if pos >= n:
            return n
        ch = text[pos]
        if ch in "([":
            depth = 1
            pos += 1
            while pos < n and depth > 0:
                c = text[pos]
                if c == ";":
                    nl = text.find("\n", pos)
                    pos = n if nl < 0 else nl + 1
                elif c == '"':
                    pos += 1
                    while pos < n:
                        if text[pos] == "\\" and pos + 1 < n:
                            pos += 2
                        elif text[pos] == '"':
                            pos += 1
                            break
                        else:
                            pos += 1
                elif c == "?":
                    pos += 1
                    if pos < n:
                        if text[pos] == "\\" and pos + 1 < n:
                            pos += 2
                        else:
                            pos += 1
                elif c in "([":
                    depth += 1
                    pos += 1
                elif c in ")]":
                    depth -= 1
                    pos += 1
                else:
                    pos += 1
            return pos
        if ch == '"':
            pos += 1
            while pos < n:
                if text[pos] == "\\" and pos + 1 < n:
                    pos += 2
                elif text[pos] == '"':
                    return pos + 1
                else:
                    pos += 1
            return n
        if ch == "?":
            pos += 1
            if pos < n and text[pos] == "\\" and pos + 1 < n:
                return pos + 2
            return min(n, pos + 1)
        if ch in "'`,#":
            return skip_sexp(pos + 1)
        _, end = read_token(pos)
        return max(end, pos + 1)

    while i < n:
        i = skip_ws_and_comments(i)
        if i >= n:
            break
        start = i
        end = skip_sexp(i)
        if text[start] == "(":
            p = skip_ws_and_comments(start + 1)
            head, p = read_token(p)
            if head in def_heads:
                p = skip_ws_and_comments(p)
                name, _ = read_token(p)
                if name == symbol:
                    spans.append((start, end))
        i = max(end, i + 1)
    return spans


@dataclass(frozen=True)
class LeanDecl:
    """Top-level declaration span in a Lean 4 file."""

    kind: str  # "proof" or "definition"
    keyword: str
    name: str
    start_line: int  # 1-based inclusive
    end_line: int  # 1-based inclusive
    start_char: int
    end_char: int


def parse_lean_declarations(text: str) -> list[LeanDecl]:
    """Parse top-level Lean declarations and their 1-based line ranges."""
    lines = text.splitlines(keepends=True)
    offsets: list[int] = []
    pos = 0
    for ln in lines:
        offsets.append(pos)
        pos += len(ln)
    offsets.append(pos)

    raw_decls: list[tuple[str, str, str, int]] = []
    block_comment_depth = 0
    for idx, ln in enumerate(lines, start=1):
        stripped = ln.strip()
        if block_comment_depth > 0:
            block_comment_depth += ln.count("/-") - ln.count("-/")
            if block_comment_depth < 0:
                block_comment_depth = 0
            continue
        if stripped.startswith("/-"):
            block_comment_depth = ln.count("/-") - ln.count("-/")
            if block_comment_depth < 0:
                block_comment_depth = 0
            continue
        if not stripped or stripped.startswith("--"):
            continue
        # Only top-level unindented declarations start new spans.
        if ln[0] in " \t":
            continue
        m = LEAN_TOP_DECL_RE.match(stripped)
        if m:
            kw = m.group(1)
            name = m.group(2) or kw
            kind = "proof" if kw in ("theorem", "lemma", "example") else "definition"
            raw_decls.append((kind, kw, name, idx))

    decls: list[LeanDecl] = []
    total_lines = len(lines)
    for k, (kind, kw, name, start_line) in enumerate(raw_decls):
        end_line = (
            raw_decls[k + 1][3] - 1 if k + 1 < len(raw_decls) else total_lines
        )
        decls.append(
            LeanDecl(
                kind=kind,
                keyword=kw,
                name=name,
                start_line=start_line,
                end_line=max(start_line, end_line),
                start_char=offsets[start_line - 1],
                end_char=offsets[max(start_line, end_line)],
            )
        )
    return decls


def apply_unique_patch(text: str, before: str, after: str) -> tuple[str | None, str]:
    """Replace BEFORE with AFTER only if BEFORE occurs exactly once."""
    if before == after:
        return None, "no-op mutation (before == after)"
    count = text.count(before)
    if count == 0:
        return None, "target snippet not found (0 matches)"
    if count > 1:
        return None, f"ambiguous target snippet ({count} matches)"
    return text.replace(before, after, 1), ""


def apply_scoped_patch(
    text: str, before: str, after: str, kind: str, symbol: str
) -> tuple[str | None, str]:
    """Apply BEFORE->AFTER strictly inside the unique declaration of SYMBOL."""
    if before == after:
        return None, "no-op mutation (before == after)"
    if kind == "elisp":
        spans = _find_elisp_symbol_spans(text, symbol)
    elif kind == "lean":
        decls = parse_lean_declarations(text)
        spans = [
            (d.start_char, d.end_char)
            for d in decls
            if d.name == symbol
        ]
    else:
        return None, f"unsupported mutation kind: {kind}"

    if len(spans) == 0:
        return None, f"target symbol {symbol!r} not found in file"
    if len(spans) > 1:
        return None, f"target symbol {symbol!r} defined {len(spans)} times"

    s_start, s_end = spans[0]
    body = text[s_start:s_end]
    in_scope = body.count(before)
    if in_scope == 0:
        return None, f"target snippet not found inside symbol {symbol!r}"
    if in_scope > 1:
        return None, (
            f"ambiguous target snippet inside symbol {symbol!r} ({in_scope} matches)"
        )
    patched_body = body.replace(before, after, 1)
    return text[:s_start] + patched_body + text[s_end:], ""


# ---------------------------------------------------------------------------
# Strict classifiers (Elisp structured ERT + Lean declaration-aware)
# ---------------------------------------------------------------------------


def _is_valid_elisp_property_failure(diag: dict[str, Any]) -> tuple[bool, str, str]:
    """Return (is_valid_property_failure, severity_bucket, reason).

    severity_bucket is one of: "property", "harness", "runtime".
    """
    cond = diag.get("cond_sym")
    bt: list[str] = list(diag.get("bt") or [])
    if cond in ("ert-test-failed", "djot-fv-failure"):
        return True, "property", f"{cond}"
    if cond in _HARNESS_CONDITIONS:
        return False, "harness", f"harness/probe error ({cond})"
    if cond == "error":
        # Inspect backtrace to separate explicit test assertion (error ...)
        # from unexpected bare (error ...) raised inside production/system code.
        origin = None
        for sym in bt:
            if sym in _BT_WRAPPER_FRAMES:
                continue
            origin = sym
            break
        if origin is None or origin in _ERT_TOP_FRAMES:
            return True, "property", "error from ERT test body"
        if any(origin.startswith(pfx) for pfx in _CLONE_ORIGIN_PREFIXES):
            return False, "runtime", f"unexpected bare error from instrumented clone {origin}"
        if any(origin.startswith(pfx) for pfx in _TEST_ORIGIN_PREFIXES):
            return True, "property", f"error from test helper {origin}"
        return False, "runtime", f"unexpected bare error from non-test frame {origin}"
    return False, "runtime", f"unexpected runtime condition ({cond or 'unknown'})"


def classify_elisp_structured(
    exit_code: int | None,
    stdout: str,
    stderr: str,
    timed_out: bool,
    compile_ok: bool,
    compile_timed_out: bool,
    bytecode_changed: bool | None,
    ert_records: list[dict[str, Any]] | None,
    expected_tests: tuple[str, ...] = (),
    expected_status: str = STATUS_KILLED,
    rationale: str = "",
    reached: bool | str = "unknown",
) -> tuple[str, list[str], list[str], str]:
    """Strictly classify an Elisp mutation using structured ERT diagnostics.

    Returns (status, executed_tests, failed_tests, detail).
    """
    if compile_timed_out:
        return STATUS_TIMEOUT, [], [], "strict byte-compilation timed out"
    if timed_out:
        return STATUS_TIMEOUT, [], [], "ERT execution timed out"
    if not compile_ok:
        return STATUS_INVALID, [], [], "strict byte-compilation failed"
    if bytecode_changed is False:
        return STATUS_INVALID, [], [], "compiled bytecode identical to baseline"

    combined = f"{stdout}\n{stderr}"
    ran_match = ERT_RAN_RE.search(combined)
    if ert_records is None:
        if not ran_match:
            return (
                STATUS_INVALID if exit_code not in (0, None) else STATUS_INFRA,
                [],
                [],
                "structured ERT report and summary missing (load/syntax/harness failure)",
            )
        return (
            STATUS_INFRA,
            [],
            [],
            "structured ERT JSON report missing despite ERT summary",
        )
    if not ran_match:
        return (
            STATUS_INFRA,
            [r.get("name", "") for r in ert_records if r.get("name")],
            [],
            "ERT batch summary line missing; cannot cross-check exit status",
        )

    total = int(ran_match.group(1))
    expected_cnt = int(ran_match.group(2))
    unexpected_cnt = int(ran_match.group(3))
    skipped_cnt = int(ran_match.group(4) or 0)

    executed = [str(r["name"]) for r in ert_records if r.get("name")]
    if total == 0 or len(executed) == 0:
        return STATUS_INFRA, executed, [], "ERT selector matched 0 tests"
    if len(executed) != total:
        return (
            STATUS_INFRA,
            executed,
            [],
            f"ERT report count mismatch: summary={total} records={len(executed)}",
        )
    if skipped_cnt > 0 or any(r.get("type") == "ert-test-skipped" for r in ert_records):
        return (
            STATUS_INFRA,
            executed,
            [],
            f"ERT reported skipped test(s) (skipped={skipped_cnt})",
        )

    unexpected_recs = [r for r in ert_records if not r.get("expected")]
    failed_names = [str(r["name"]) for r in unexpected_recs if r.get("name")]

    if len(unexpected_recs) != unexpected_cnt:
        return (
            STATUS_INFRA,
            executed,
            failed_names,
            f"unexpected count mismatch: summary={unexpected_cnt} records={len(unexpected_recs)}",
        )
    if unexpected_cnt > 0 and not failed_names:
        return (
            STATUS_INFRA,
            executed,
            [],
            "ERT reported unexpected failures without failing test names",
        )

    # Check exit-code consistency with ERT unexpected count.
    if unexpected_cnt == 0 and exit_code != 0:
        return (
            STATUS_INFRA,
            executed,
            failed_names,
            f"inconsistent outcome: 0 unexpected tests but exit_code={exit_code}",
        )
    if unexpected_cnt > 0 and exit_code in (0, None):
        return (
            STATUS_INFRA,
            executed,
            failed_names,
            f"inconsistent outcome: {unexpected_cnt} unexpected tests but exit_code={exit_code}",
        )

    if unexpected_cnt == 0 and expected_cnt == total and exit_code == 0:
        if reached is False:
            return (
                STATUS_UNREACHED,
                executed,
                [],
                f"Ran {total}, all passed; target path unreached (0 hits)",
            )
        if expected_status == STATUS_EQUIVALENT:
            if not rationale:
                return (
                    STATUS_INVALID,
                    executed,
                    [],
                    "marked Equivalent without rationale",
                )
            if reached is True:
                return (
                    STATUS_EQUIVALENT,
                    executed,
                    [],
                    f"Ran {total}, all passed; target reached and analyzed equivalent",
                )
            return (
                STATUS_SURVIVED,
                executed,
                [],
                f"Ran {total}, all passed; target reachability unconfirmed for Equivalent claim",
            )
        reach_note = (
            "target reached" if reached is True else "reachability unknown"
        )
        return (
            STATUS_SURVIVED,
            executed,
            [],
            f"Ran {total}, all passed ({reach_note})",
        )

    # Analyze every unexpected failure individually so mixed failures never
    # hide harness or unexpected runtime crashes behind a valid assertion.
    valid_prop: list[str] = []
    harness_errs: list[str] = []
    runtime_errs: list[str] = []
    for rec in unexpected_recs:
        name = str(rec.get("name") or "<unnamed>")
        ok_prop, bucket, reason = _is_valid_elisp_property_failure(rec)
        if ok_prop:
            valid_prop.append(name)
        elif bucket == "harness":
            harness_errs.append(f"{name}:{reason}")
        else:
            runtime_errs.append(f"{name}:{reason}")

    if harness_errs:
        detail = (
            f"harness/probe failure(s): {', '.join(harness_errs)}"
            + (f"; property failure(s): {', '.join(valid_prop)}" if valid_prop else "")
        )
        return STATUS_INFRA, executed, failed_names, detail

    if runtime_errs:
        detail = (
            f"unexpected runtime exception(s): {', '.join(runtime_errs)}"
            + (f"; property failure(s): {', '.join(valid_prop)}" if valid_prop else "")
        )
        return STATUS_INVALID, executed, failed_names, detail

    if expected_tests:
        matched = [t for t in valid_prop if t in expected_tests]
        if not matched:
            return (
                STATUS_INVALID,
                executed,
                failed_names,
                (
                    f"failing test(s) {valid_prop} outside expected_tests "
                    f"{list(expected_tests)}"
                ),
            )
        return (
            STATUS_KILLED,
            executed,
            failed_names,
            f"Ran {total}, killed by expected test(s) {', '.join(matched)}",
        )

    return (
        STATUS_KILLED,
        executed,
        failed_names,
        f"Ran {total}, property failure in {', '.join(valid_prop)}",
    )


def parse_lean_diagnostics(
    stdout: str, stderr: str, decls: list[LeanDecl]
) -> tuple[list[dict[str, Any]], list[str]]:
    """Parse Lean compiler output into structured per-location and raw errors."""
    combined = f"{stdout}\n{stderr}"
    structured: list[dict[str, Any]] = []
    raw_errors: list[str] = []

    def decl_for_line(line_no: int) -> LeanDecl | None:
        for d in decls:
            if d.start_line <= line_no <= d.end_line:
                return d
        return None

    lines = combined.splitlines()
    i = 0
    while i < len(lines):
        ln = lines[i]
        m = LEAN_DIAG_RE.match(ln)
        if m:
            path_s, line_s, col_s, sev, msg = m.groups()
            line_no = int(line_s)
            col_no = int(col_s)
            extra: list[str] = []
            j = i + 1
            while j < len(lines) and (lines[j].startswith("  ") or lines[j] == ""):
                if lines[j].strip():
                    extra.append(lines[j].rstrip())
                j += 1
            decl = decl_for_line(line_no)
            structured.append(
                {
                    "file": path_s,
                    "line": line_no,
                    "col": col_no,
                    "severity": sev,
                    "message": msg.strip(),
                    "context": extra[:6],
                    "decl_kind": decl.kind if decl else "unknown",
                    "decl_keyword": decl.keyword if decl else "unknown",
                    "decl_name": decl.name if decl else "unknown",
                }
            )
            i = j
            continue
        if "error:" in ln.lower() or LEAN_INFRA_RE.search(ln):
            raw_errors.append(ln.strip())
        i += 1
    return structured, raw_errors


def classify_lean_outcome(
    exit_code: int | None,
    stdout: str,
    stderr: str,
    timed_out: bool,
    patched_source: str | None = None,
    expected_theorems: tuple[str, ...] = (),
    expected_status: str = STATUS_KILLED,
    rationale: str = "",
) -> tuple[str, list[dict[str, Any]], str]:
    """Strictly classify a Lean 4 mutation using declaration-aware diagnostics."""
    if timed_out:
        return STATUS_TIMEOUT, [], "Lean check timed out"

    decls = parse_lean_declarations(patched_source) if patched_source else []
    diags, raw_errors = parse_lean_diagnostics(stdout, stderr, decls)
    err_diags = [d for d in diags if d["severity"] == "error"]

    if exit_code == 0:
        if err_diags or raw_errors:
            return (
                STATUS_INFRA,
                diags,
                "inconsistent Lean outcome: exit 0 with error diagnostics",
            )
        if expected_status == STATUS_EQUIVALENT and rationale:
            return STATUS_EQUIVALENT, diags, "Lean accepted (analyzed equivalent)"
        return (
            STATUS_SURVIVED,
            diags,
            "Lean accepted mutated file with -DwarningAsError=true",
        )

    # Check raw / infrastructure / file-IO / module-import errors first.
    if raw_errors:
        for re_line in raw_errors:
            if LEAN_INFRA_RE.search(re_line):
                return STATUS_INFRA, diags, f"Lean tool/IO error: {re_line}"
    for d in err_diags:
        if LEAN_INFRA_RE.search(d["message"]):
            return STATUS_INFRA, diags, f"Lean import/IO error: {d['message']}"

    if not err_diags and not raw_errors:
        return (
            STATUS_INFRA,
            diags,
            f"Lean exited with code {exit_code} without any error diagnostics",
        )
    if not err_diags and raw_errors:
        return (
            STATUS_INFRA,
            diags,
            f"Lean failed without source-located diagnostics: {raw_errors[0]}",
        )

    # Check syntax / unknown-identifier errors anywhere.
    for d in err_diags:
        if LEAN_SYNTAX_RE.search(d["message"]):
            return (
                STATUS_INVALID,
                diags,
                f"Lean syntax/identifier error at line {d['line']}: {d['message']}",
            )

    # If patched source declarations are available, verify NO error occurred in
    # a non-proof declaration (e.g. broken def/structure/inductive type).
    if decls:
        def_errs = [d for d in err_diags if d["decl_kind"] != "proof"]
        if def_errs:
            first = def_errs[0]
            return (
                STATUS_INVALID,
                diags,
                (
                    f"Lean model/definition error in {first['decl_keyword']} "
                    f"{first['decl_name']} (line {first['line']}): {first['message']}"
                ),
            )
        failed_thms = list(dict.fromkeys(d["decl_name"] for d in err_diags))
        if expected_theorems and "*" not in expected_theorems:
            matched = [t for t in failed_thms if t in expected_theorems]
            if not matched:
                return (
                    STATUS_INVALID,
                    diags,
                    (
                        f"Lean proof failure in {failed_thms} outside "
                        f"expected_theorems {list(expected_theorems)}"
                    ),
                )
            return (
                STATUS_KILLED,
                diags,
                f"Lean proof obligation failed in {', '.join(matched)}",
            )
        return (
            STATUS_KILLED,
            diags,
            f"Lean proof obligation failed in {', '.join(failed_thms)}",
        )

    # Fallback when called without source declarations (unit tests without text):
    # only accept unambiguous proof failure messages, never raw type mismatches
    # on unknown declarations.
    proof_msgs = (
        "unsolved goals",
        "omega could not prove",
        "tactic '",
        "not a definitional equality",
        "failed to synthesize",
    )
    for d in err_diags:
        low = d["message"].lower()
        if any(tok in low for tok in proof_msgs):
            return STATUS_KILLED, diags, f"line {d['line']}: {d['message']}"
    first = err_diags[0]
    return (
        STATUS_INVALID,
        diags,
        f"unscoped Lean error (cannot confirm proof-only failure): {first['message']}",
    )


# ---------------------------------------------------------------------------
# Tool discovery, versioning, workspace isolation and subprocess drivers
# ---------------------------------------------------------------------------


def find_lean(explicit: str | None = None) -> str | None:
    """Locate Lean 4 executable via explicit arg, LEAN env, PATH, or local tool."""
    if explicit:
        return explicit if Path(explicit).is_file() else None
    candidates: list[str] = []
    if os.environ.get("LEAN"):
        candidates.append(os.environ["LEAN"])
    which = shutil.which("lean")
    if which:
        candidates.append(which)
    local_app = os.environ.get("LOCALAPPDATA")
    if local_app:
        candidates.append(
            str(Path(local_app) / "djot/tools/lean-4.22.0-windows/bin/lean.exe")
        )
    for cand in candidates:
        if cand and Path(cand).is_file():
            return cand
    return None


def resolve_emacs_safe(explicit: str | None = None) -> tuple[str | None, str | None]:
    """Locate Emacs safely without allowing SystemExit or OSError to escape."""
    if explicit:
        p = Path(explicit)
        if not p.is_file():
            return None, f"Emacs executable not found: {explicit}"
        return str(p), None
    try:
        found = corpus_check.find_emacs(None)
    except (SystemExit, OSError, RuntimeError) as exc:
        return None, f"Emacs discovery failed: {exc}"
    if not found or not Path(found).is_file():
        return None, f"Emacs executable not found: {found!r}"
    return found, None


def _run_subprocess_safe(
    cmd: list[str], cwd: Path, timeout: int
) -> tuple[int | None, str, str, bool, str | None]:
    """Run a subprocess capturing stdout/stderr, timeouts, and OS launch errors."""
    try:
        proc = subprocess.run(
            cmd,
            cwd=cwd,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
        return proc.returncode, proc.stdout, proc.stderr, False, None
    except subprocess.TimeoutExpired as exc:
        out = (
            exc.stdout.decode("utf-8", "replace")
            if isinstance(exc.stdout, bytes)
            else (exc.stdout or "")
        )
        err = (
            exc.stderr.decode("utf-8", "replace")
            if isinstance(exc.stderr, bytes)
            else (exc.stderr or "")
        )
        return None, out, err, True, None
    except OSError as exc:
        return None, "", "", False, f"failed to launch {cmd[0]}: {exc}"


def _probe_tool_version(exe: str, flag: str = "--version") -> str | None:
    rc, out, err, to, oserr = _run_subprocess_safe([exe, flag], ROOT, 15)
    if to or oserr or rc != 0:
        return None
    first = (out or err).strip().splitlines()
    return first[0].strip() if first else None


def _git_head(root: Path) -> str | None:
    rc, out, _, to, oserr = _run_subprocess_safe(
        ["git", "rev-parse", "HEAD"], root, 10
    )
    if to or oserr or rc != 0:
        return None
    return out.strip()


def _file_sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _copy_elisp_workspace(root: Path, dest: Path) -> None:
    """Copy minimal core modules, FV tests, and guide fixtures for isolation."""
    (dest / "test").mkdir(parents=True, exist_ok=True)
    for rel in CORE_EL + FV_TESTS_EL:
        src = root / rel
        if src.is_file():
            shutil.copy2(src, dest / rel)
    doc_src = root / "spec/djot/doc"
    if doc_src.is_dir():
        shutil.copytree(doc_src, dest / "spec/djot/doc")


def _elisp_escape(s: str) -> str:
    return s.replace("\\", "\\\\").replace('"', '\\"')


def _byte_compile(
    emacs: str, cwd: Path, rel_files: list[str], timeout: int
) -> tuple[bool, bool, int | None, str, str | None]:
    """Return (ok, timed_out, exit_code, log, launch_error)."""
    cmd = [
        emacs,
        "-Q",
        "--batch",
        "-L",
        str(cwd),
        "-L",
        str(cwd / "test"),
        "--eval",
        "(setq native-comp-jit-compilation nil "
        "byte-compile-warnings t byte-compile-error-on-warn t)",
        "-f",
        "batch-byte-compile",
        *[str(cwd / rel) for rel in rel_files],
    ]
    rc, out, err, to, oserr = _run_subprocess_safe(cmd, cwd, timeout)
    log = (out + "\n" + err).strip()
    if oserr:
        return False, False, None, log, oserr
    if to:
        return False, True, None, log, None
    return rc == 0, False, rc, log, None


def _build_ert_driver_elisp(
    selector: str, report_path: Path, reach_symbol: str = "", reach_expr: str = ""
) -> str:
    """Build Elisp snippet that runs ERT and writes structured JSON diagnostics."""
    sel_esc = _elisp_escape(selector)
    rep_esc = _elisp_escape(str(report_path).replace("\\", "/"))
    probe_setup = ""
    probe_wrap_open = ""
    probe_wrap_close = ""
    if reach_symbol:
        cond_form = reach_expr if reach_expr else "t"
        probe_setup = (
            f"(let* ((fv8-reach-count 0) "
            f"(fv8-reach-ok (fboundp '{reach_symbol})) "
            f"(fv8-orig (and fv8-reach-ok (symbol-function '{reach_symbol})))) "
        )
        probe_wrap_open = (
            f"(if fv8-reach-ok "
            f"(cl-letf (((symbol-function '{reach_symbol}) "
            f"(lambda (&rest args) "
            f"(when {cond_form} (setq fv8-reach-count (1+ fv8-reach-count))) "
            f"(apply fv8-orig args)))) "
        )
        probe_wrap_close = ") nil)"
    else:
        probe_setup = "(let ((fv8-reach-count nil) (fv8-reach-ok nil)) "
        probe_wrap_open = ""
        probe_wrap_close = ""

    return (
        "(progn "
        "(require 'cl-lib) (require 'ert) (require 'json) (require 'seq) "
        f"{probe_setup}"
        f"(let* ((stats {probe_wrap_open}(ert-run-tests-batch \"{sel_esc}\"){probe_wrap_close}) "
        "(tests (and stats (ert--stats-tests stats))) "
        "(results (and stats (ert--stats-test-results stats))) "
        "(recs nil)) "
        "(when tests "
        "(dotimes (i (length tests)) "
        "(let* ((tst (aref tests i)) "
        "(res (aref results i)) "
        "(cond-val (and (ert-test-failed-p res) (ert-test-failed-condition res))) "
        "(bt (and (ert-test-failed-p res) (ert-test-failed-backtrace res))) "
        "(bt-syms (delq nil (mapcar (lambda (fr) "
        "(let ((fn (backtrace-frame-fun fr))) "
        "(when (symbolp fn) (symbol-name fn)))) (seq-take bt 16))))) "
        "(push (list (cons 'name (symbol-name (ert-test-name tst))) "
        "(cons 'type (symbol-name (type-of res))) "
        "(cons 'expected (if (ert-test-result-expected-p tst res) t :json-false)) "
        "(cons 'cond_sym (and (consp cond-val) (symbol-name (car cond-val)))) "
        "(cons 'cond_data (and cond-val (let ((print-length 12) (print-level 4) "
        "(print-escape-nonascii t)) "
        "(format \"%S\" (cdr cond-val))))) "
        "(cons 'bt (vconcat bt-syms))) recs)))) "
        "(let ((payload (list (cons 'records (vconcat (nreverse recs))) "
        "(cons 'reach_ok (if fv8-reach-ok t :json-false)) "
        "(cons 'reach_count fv8-reach-count))) "
        "(coding-system-for-write 'utf-8-unix)) "
        f"(with-temp-file \"{rep_esc}\" (insert (json-encode payload)))) "
        "(kill-emacs (if (and stats (zerop (ert-stats-completed-unexpected stats))) 0 1)))))"
    )


def _run_ert_structured(
    emacs: str,
    cwd: Path,
    suites: tuple[str, ...],
    selector: str,
    mode: str,
    timeout: int,
    reach_symbol: str = "",
    reach_expr: str = "",
) -> tuple[int | None, str, str, bool, str | None, dict[str, Any] | None]:
    """Run ERT in batch mode and return structured JSON payload alongside logs."""
    ext = ".elc" if mode == "elc" else ".el"
    base_loads = ["djot", "djot-html", "djot-incremental", "test/djot-fv"]
    load_paths = [str(cwd / f"{name}{ext}") for name in base_loads]
    for suite in suites:
        stem = suite[:-3] if suite.endswith(".el") else suite
        path = str(cwd / f"{stem}{ext}")
        if path not in load_paths:
            load_paths.append(path)

    report_path = cwd / "_fv8_ert_report.json"
    if report_path.exists():
        report_path.unlink()

    driver = _build_ert_driver_elisp(selector, report_path, reach_symbol, reach_expr)
    cmd = [
        emacs,
        "-Q",
        "--batch",
        "-L",
        str(cwd),
        "-L",
        str(cwd / "test"),
        "--eval",
        "(setq native-comp-jit-compilation nil)",
    ]
    for lp in load_paths:
        cmd.extend(["-l", lp])
    cmd.extend(["--eval", driver])

    rc, out, err, to, oserr = _run_subprocess_safe(cmd, cwd, timeout)
    payload: dict[str, Any] | None = None
    if report_path.is_file():
        try:
            payload = json.loads(
                report_path.read_text(encoding="utf-8", errors="replace")
            )
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            payload = None
    return rc, out, err, to, oserr, payload


def _build_repro_cmd(
    mut_id: str, mode: str, kind: str, emacs: str | None, lean: str | None
) -> str:
    parts = ["python", "-B", "test/fv_mutations.py", "--id", mut_id]
    if kind == "lean":
        parts.append("--lean-only")
        if lean:
            parts.extend(["--lean", lean])
    else:
        parts.extend(["--mode", mode])
        if emacs:
            parts.extend(["--emacs", emacs])
    return " ".join(shlex.quote(p) for p in parts)


def run_elisp_mutations(
    root: Path,
    emacs: str,
    mutations: list[Mutation],
    modes: tuple[str, ...],
    timeout: int,
    skip_baseline: bool = False,
    explicit_emacs: str | None = None,
) -> tuple[list[MutationResult], dict[str, Any], str | None]:
    """Run Elisp mutations in isolated temp copies with baseline verification."""
    results: list[MutationResult] = []
    baseline_info: dict[str, Any] = {
        "checked": not skip_baseline,
        "status": "skipped" if skip_baseline else "pending",
        "checks": [],
    }
    if not mutations:
        baseline_info["status"] = "not_needed"
        return results, baseline_info, None

    with tempfile.TemporaryDirectory(prefix="djot-fv8-base-") as base_tmp:
        base_dir = Path(base_tmp)
        _copy_elisp_workspace(root, base_dir)

        need_elc = "elc" in modes
        base_hashes: dict[str, str] = {}
        if need_elc:
            t_bc = time.monotonic()
            compile_list = list(CORE_EL[:3]) + list(FV_TESTS_EL)
            ok, c_to, c_rc, log, oserr = _byte_compile(
                emacs, base_dir, compile_list, timeout
            )
            baseline_info["byte_compile"] = {
                "ok": ok,
                "timed_out": c_to,
                "exit_code": c_rc,
                "duration_sec": round(time.monotonic() - t_bc, 3),
            }
            if oserr:
                baseline_info["status"] = STATUS_INFRA
                return [], baseline_info, f"Baseline byte-compile launch error: {oserr}"
            if c_to:
                baseline_info["status"] = STATUS_TIMEOUT
                return [], baseline_info, "Baseline strict byte-compile timed out"
            if not ok:
                baseline_info["status"] = STATUS_INFRA
                return (
                    [],
                    baseline_info,
                    f"Baseline strict byte-compile failed (rc={c_rc}): {log[:400]}",
                )
            for rel in CORE_EL[:3]:
                base_hashes[rel] = _file_sha256(base_dir / (rel + "c"))

        if not skip_baseline:
            seen_checks: set[tuple[tuple[str, ...], str, str]] = set()
            for m in mutations:
                for mode in modes:
                    key = (m.suites, m.selector, mode)
                    if key in seen_checks:
                        continue
                    seen_checks.add(key)
                    t_b = time.monotonic()
                    rc, out, err, to, oserr, payload = _run_ert_structured(
                        emacs, base_dir, m.suites, m.selector, mode, timeout
                    )
                    recs = payload.get("records") if isinstance(payload, dict) else None
                    chk = {
                        "mode": mode,
                        "selector": m.selector,
                        "exit_code": rc,
                        "timed_out": to,
                        "tests": len(recs) if isinstance(recs, list) else 0,
                        "duration_sec": round(time.monotonic() - t_b, 3),
                    }
                    baseline_info["checks"].append(chk)
                    if oserr:
                        baseline_info["status"] = STATUS_INFRA
                        return [], baseline_info, f"Baseline launch error: {oserr}"
                    if to:
                        baseline_info["status"] = STATUS_TIMEOUT
                        return (
                            [],
                            baseline_info,
                            f"Baseline timed out ({mode}, {m.selector})",
                        )
                    if rc != 0 or not isinstance(recs, list) or len(recs) == 0:
                        baseline_info["status"] = STATUS_INFRA
                        return (
                            [],
                            baseline_info,
                            (
                                f"Baseline failed ({mode}, {m.selector}): "
                                f"rc={rc} tests={len(recs) if isinstance(recs, list) else 'missing'} "
                                f"tail={(out + err)[-300:]}"
                            ),
                        )
                    if any(
                        not r.get("expected") or r.get("type") == "ert-test-skipped"
                        for r in recs
                    ):
                        baseline_info["status"] = STATUS_INFRA
                        return (
                            [],
                            baseline_info,
                            f"Baseline had unexpected/skipped tests ({mode}, {m.selector})",
                        )
            baseline_info["status"] = "passed"

        for m in mutations:
            for mode in modes:
                t0 = time.monotonic()
                repro = _build_repro_cmd(m.id, mode, m.kind, explicit_emacs, None)
                stage_codes: dict[str, int | None] = {}
                with tempfile.TemporaryDirectory(prefix=f"djot-fv8-{m.id}-") as mtmp:
                    mdir = Path(mtmp)
                    shutil.copytree(base_dir, mdir, dirs_exist_ok=True)
                    target = mdir / m.file
                    if not target.is_file():
                        results.append(
                            MutationResult(
                                m.id, m.stage, m.category, m.kind, mode,
                                m.file, m.symbol, m.property, m.summary,
                                STATUS_INVALID, m.expected_status, m.rationale,
                                list(m.expected_tests), [], [], [], [], [],
                                stage_codes, None, round(time.monotonic() - t0, 3),
                                "unknown", None, "target file missing",
                                f"target file missing: {m.file}", repro,
                            )
                        )
                        continue
                    orig_text = target.read_text(encoding="utf-8")
                    patched, err_msg = apply_scoped_patch(
                        orig_text, m.before, m.after, m.kind, m.symbol
                    )
                    if patched is None:
                        results.append(
                            MutationResult(
                                m.id, m.stage, m.category, m.kind, mode,
                                m.file, m.symbol, m.property, m.summary,
                                STATUS_INVALID, m.expected_status, m.rationale,
                                list(m.expected_tests), [], [], [], [], [],
                                stage_codes, None, round(time.monotonic() - t0, 3),
                                "unknown", None, "patch did not apply",
                                err_msg, repro,
                            )
                        )
                        continue
                    target.write_text(patched, encoding="utf-8", newline="\n")

                    compile_ok = True
                    compile_to = False
                    bytecode_changed: bool | None = None
                    if mode == "elc":
                        to_compile = [m.file]
                        if m.file == "djot.el":
                            to_compile.extend(["djot-html.el", "djot-incremental.el"])
                        for dep in SOURCE_HASH_DEPS.get(m.file, ()):
                            if dep not in to_compile:
                                to_compile.append(dep)
                        for s in m.suites:
                            if s not in to_compile:
                                to_compile.append(s)
                        compile_ok, compile_to, c_rc, clog, c_oserr = _byte_compile(
                            emacs, mdir, to_compile, timeout
                        )
                        stage_codes["byte_compile"] = c_rc
                        if c_oserr:
                            results.append(
                                MutationResult(
                                    m.id, m.stage, m.category, m.kind, mode,
                                    m.file, m.symbol, m.property, m.summary,
                                    STATUS_INFRA, m.expected_status, m.rationale,
                                    list(m.expected_tests), [], [], [], [], [],
                                    stage_codes, None, round(time.monotonic() - t0, 3),
                                    "unknown", None, "compile launch error",
                                    c_oserr, repro,
                                )
                            )
                            continue
                        if compile_to:
                            results.append(
                                MutationResult(
                                    m.id, m.stage, m.category, m.kind, mode,
                                    m.file, m.symbol, m.property, m.summary,
                                    STATUS_TIMEOUT, m.expected_status, m.rationale,
                                    list(m.expected_tests), [], [], [], [], [],
                                    stage_codes, None, round(time.monotonic() - t0, 3),
                                    "unknown", None, "byte-compile timed out",
                                    "strict byte-compilation timed out", repro,
                                )
                            )
                            continue
                        if not compile_ok:
                            results.append(
                                MutationResult(
                                    m.id, m.stage, m.category, m.kind, mode,
                                    m.file, m.symbol, m.property, m.summary,
                                    STATUS_INVALID, m.expected_status, m.rationale,
                                    list(m.expected_tests), [], [], [], [], [],
                                    stage_codes, c_rc, round(time.monotonic() - t0, 3),
                                    "unknown", None, "strict byte-compile failed",
                                    f"strict byte-compile failed: {clog[:260]}", repro,
                                )
                            )
                            continue
                        new_hash = _file_sha256(mdir / (m.file + "c"))
                        bytecode_changed = new_hash != base_hashes.get(m.file)
                        if not bytecode_changed:
                            results.append(
                                MutationResult(
                                    m.id, m.stage, m.category, m.kind, mode,
                                    m.file, m.symbol, m.property, m.summary,
                                    STATUS_INVALID, m.expected_status, m.rationale,
                                    list(m.expected_tests), [], [], [], [], [],
                                    stage_codes, c_rc, round(time.monotonic() - t0, 3),
                                    "unknown", None, "bytecode unchanged",
                                    "compiled bytecode identical to baseline", repro,
                                )
                            )
                            continue

                    rc, out, err, timed_out, oserr, payload = _run_ert_structured(
                        emacs, mdir, m.suites, m.selector, mode, timeout
                    )
                    stage_codes["ert"] = rc
                    if oserr:
                        results.append(
                            MutationResult(
                                m.id, m.stage, m.category, m.kind, mode,
                                m.file, m.symbol, m.property, m.summary,
                                STATUS_INFRA, m.expected_status, m.rationale,
                                list(m.expected_tests), [], [], [], [], [],
                                stage_codes, None, round(time.monotonic() - t0, 3),
                                "unknown", None, "ERT launch error", oserr, repro,
                            )
                        )
                        continue

                    recs = payload.get("records") if isinstance(payload, dict) else None
                    # Probe runtime target reachability whenever all tests pass
                    # or when Equivalence is claimed, using source mode so
                    # defsubst/cl-letf interception observes the real calls.
                    reached: bool | str = "unknown"
                    reach_count: int | None = None
                    reach_detail = "unprobed"
                    all_passed = (
                        not timed_out
                        and rc == 0
                        and isinstance(recs, list)
                        and len(recs) > 0
                        and all(r.get("expected") for r in recs)
                    )
                    if all_passed or m.expected_status == STATUS_EQUIVALENT:
                        p_rc, _, _, p_to, p_oserr, p_pay = _run_ert_structured(
                            emacs,
                            mdir,
                            m.suites,
                            m.selector,
                            "el",
                            timeout,
                            reach_symbol=m.symbol,
                            reach_expr=m.reach_expr,
                        )
                        stage_codes["reach_probe"] = p_rc
                        if (
                            not p_to
                            and not p_oserr
                            and isinstance(p_pay, dict)
                            and p_pay.get("reach_ok") is True
                            and isinstance(p_pay.get("reach_count"), int)
                        ):
                            reach_count = p_pay["reach_count"]
                            reached = reach_count > 0
                            expr_note = (
                                f" matching {m.reach_expr}" if m.reach_expr else ""
                            )
                            reach_detail = (
                                f"source probe on {m.symbol}{expr_note}: "
                                f"{reach_count} hit(s)"
                            )
                        else:
                            reached = "unknown"
                            reach_detail = (
                                f"reachability probe inconclusive (rc={p_rc}, to={p_to})"
                            )

                    status, executed, failed, detail = classify_elisp_structured(
                        rc,
                        out,
                        err,
                        timed_out,
                        compile_ok,
                        compile_to,
                        bytecode_changed,
                        recs if isinstance(recs, list) else None,
                        expected_tests=m.expected_tests,
                        expected_status=m.expected_status,
                        rationale=m.rationale,
                        reached=reached,
                    )
                    if status == STATUS_KILLED and reached == "unknown":
                        reached = True
                        reach_detail = "confirmed via expected property failure"

                    test_diags = (
                        [
                            {
                                "name": r.get("name"),
                                "type": r.get("type"),
                                "expected": r.get("expected"),
                                "cond_sym": r.get("cond_sym"),
                                "cond_data": r.get("cond_data"),
                                "bt_top": (r.get("bt") or [])[:5],
                            }
                            for r in recs
                            if not r.get("expected")
                            or r.get("type") == "ert-test-skipped"
                        ]
                        if isinstance(recs, list)
                        else []
                    )

                    results.append(
                        MutationResult(
                            m.id, m.stage, m.category, m.kind, mode,
                            m.file, m.symbol, m.property, m.summary,
                            status, m.expected_status, m.rationale,
                            list(m.expected_tests), [], executed, failed,
                            test_diags, [], stage_codes, rc,
                            round(time.monotonic() - t0, 3),
                            reached, reach_count, reach_detail, detail, repro,
                        )
                    )
    return results, baseline_info, None


def run_lean_mutations(
    root: Path,
    lean_exe: str,
    mutations: list[Mutation],
    timeout: int,
    skip_baseline: bool = False,
    explicit_lean: str | None = None,
) -> tuple[list[MutationResult], dict[str, Any], str | None]:
    """Run Lean 4 mutations in isolated temp copies with baseline check."""
    results: list[MutationResult] = []
    baseline_info: dict[str, Any] = {
        "checked": not skip_baseline,
        "status": "skipped" if skip_baseline else "pending",
        "files": [],
    }
    if not mutations:
        baseline_info["status"] = "not_needed"
        return results, baseline_info, None

    if not skip_baseline:
        for rel in sorted({m.file for m in mutations}):
            t_b = time.monotonic()
            fpath = root / rel
            if not fpath.is_file():
                baseline_info["status"] = STATUS_INFRA
                return [], baseline_info, f"Lean baseline file missing: {rel}"
            rc, out, err, to, oserr = _run_subprocess_safe(
                [lean_exe, "-DwarningAsError=true", str(fpath)],
                root / "test/lean",
                timeout,
            )
            baseline_info["files"].append(
                {
                    "file": rel,
                    "exit_code": rc,
                    "timed_out": to,
                    "duration_sec": round(time.monotonic() - t_b, 3),
                }
            )
            if oserr:
                baseline_info["status"] = STATUS_INFRA
                return [], baseline_info, f"Lean baseline launch error: {oserr}"
            if to:
                baseline_info["status"] = STATUS_TIMEOUT
                return [], baseline_info, f"Lean baseline timed out for {rel}"
            if rc != 0:
                baseline_info["status"] = STATUS_INFRA
                return (
                    [],
                    baseline_info,
                    f"Lean baseline failed for {rel} (rc={rc}): {(out + err)[:300]}",
                )
        baseline_info["status"] = "passed"

    for m in mutations:
        t0 = time.monotonic()
        repro = _build_repro_cmd(m.id, "lean", m.kind, None, explicit_lean)
        src_path = root / m.file
        if not src_path.is_file():
            results.append(
                MutationResult(
                    m.id, m.stage, m.category, m.kind, "lean",
                    m.file, m.symbol, m.property, m.summary,
                    STATUS_INVALID, m.expected_status, m.rationale,
                    [], list(m.expected_theorems), [], [], [], [],
                    {}, None, round(time.monotonic() - t0, 3),
                    "unknown", None, "missing Lean file",
                    f"missing Lean file {m.file}", repro,
                )
            )
            continue
        orig = src_path.read_text(encoding="utf-8")
        patched, err_msg = apply_scoped_patch(
            orig, m.before, m.after, m.kind, m.symbol
        )
        if patched is None:
            results.append(
                MutationResult(
                    m.id, m.stage, m.category, m.kind, "lean",
                    m.file, m.symbol, m.property, m.summary,
                    STATUS_INVALID, m.expected_status, m.rationale,
                    [], list(m.expected_theorems), [], [], [], [],
                    {}, None, round(time.monotonic() - t0, 3),
                    "unknown", None, "patch did not apply", err_msg, repro,
                )
            )
            continue
        with tempfile.TemporaryDirectory(prefix=f"djot-lean-{m.id}-") as ltmp:
            tmp_file = Path(ltmp) / Path(m.file).name
            tmp_file.write_text(patched, encoding="utf-8", newline="\n")
            rc, out, err, to, oserr = _run_subprocess_safe(
                [lean_exe, "-DwarningAsError=true", str(tmp_file)],
                Path(ltmp),
                timeout,
            )
            if oserr:
                status, ldiags, detail = STATUS_INFRA, [], oserr
            else:
                status, ldiags, detail = classify_lean_outcome(
                    rc,
                    out,
                    err,
                    to,
                    patched_source=patched,
                    expected_theorems=m.expected_theorems,
                    expected_status=m.expected_status,
                    rationale=m.rationale,
                )
        failed_thms = list(
            dict.fromkeys(
                d["decl_name"]
                for d in ldiags
                if d.get("severity") == "error" and d.get("decl_kind") == "proof"
            )
        )
        reached: bool | str = (
            True if status == STATUS_KILLED else "unknown"
        )
        reach_detail = (
            f"proof failure in {', '.join(failed_thms)}"
            if status == STATUS_KILLED and failed_thms
            else "static Lean proof check"
        )
        results.append(
            MutationResult(
                m.id, m.stage, m.category, m.kind, "lean",
                m.file, m.symbol, m.property, m.summary,
                status, m.expected_status, m.rationale,
                [], list(m.expected_theorems), [], failed_thms,
                [], ldiags, {"lean": rc}, rc,
                round(time.monotonic() - t0, 3),
                reached, None, reach_detail, detail, repro,
            )
        )
    return results, baseline_info, None


# ---------------------------------------------------------------------------
# Strict filter selection, reporting and CLI
# ---------------------------------------------------------------------------


def filter_mutations(
    mutations: tuple[Mutation, ...],
    ids: list[str] | None = None,
    stages: list[str] | None = None,
    categories: list[str] | None = None,
    include_lean: bool = False,
    lean_only: bool = False,
) -> tuple[list[Mutation], list[str]]:
    """Select mutations matching CLI criteria and return (selected, unknown_items)."""
    known_ids = {m.id.upper() for m in mutations}
    known_stages = {m.stage.upper() for m in mutations}
    known_cats = {m.category.lower() for m in mutations}

    id_list = [x.strip().upper() for item in (ids or []) for x in item.split(",") if x.strip()]
    stage_list = [x.strip().upper() for item in (stages or []) for x in item.split(",") if x.strip()]
    cat_list = [x.strip().lower() for item in (categories or []) for x in item.split(",") if x.strip()]

    unknown: list[str] = []
    for x in id_list:
        if x not in known_ids:
            unknown.append(f"id:{x}")
    for x in stage_list:
        if x not in known_stages:
            unknown.append(f"stage:{x}")
    for x in cat_list:
        if x not in known_cats:
            unknown.append(f"category:{x}")
    if unknown:
        return [], unknown

    id_set = set(id_list)
    stage_set = set(stage_list)
    cat_set = set(cat_list)

    selected: list[Mutation] = []
    for m in mutations:
        if lean_only and m.kind != "lean":
            continue
        if not lean_only and not include_lean and m.kind == "lean":
            if not id_set and "LEAN" not in stage_set and "lean" not in cat_set:
                continue
        if id_set and m.id.upper() not in id_set:
            continue
        if stage_set and m.stage.upper() not in stage_set:
            continue
        if cat_set and m.category.lower() not in cat_set:
            continue
        selected.append(m)
    return selected, []


def format_summary(results: list[MutationResult], auditable: bool = True) -> str:
    """Format a compact human-readable table and counts summary."""
    counts = Counter(r.status for r in results)
    lines: list[str] = []
    if not auditable:
        lines.append("WARNING: --skip-baseline was set; run is NOT auditable.")
    lines.extend(
        [
            f"{'ID':8s} {'Stage':5s} {'Mode':4s} {'Status':12s} {'Reach':7s} {'Time':6s} Summary / Detail",
            "-" * 88,
        ]
    )
    for r in results:
        extra = f" [{', '.join(r.failed_tests[:2])}]" if r.failed_tests else ""
        r_str = (
            "yes"
            if r.reached is True
            else ("no" if r.reached is False else "unknown")
        )
        lines.append(
            f"{r.id:8s} {r.stage:5s} {r.mode:4s} {r.status:12s} "
            f"{r_str:7s} {r.duration_sec:5.2f}s {r.summary}{extra}"
        )
        if r.status not in (STATUS_KILLED, STATUS_EQUIVALENT):
            lines.append(f"         detail: {r.detail}")
    lines.append("-" * 88)
    parts = [f"{st}={counts[st]}" for st in ALL_STATUSES if counts[st]]
    lines.append(f"Total={len(results)}  " + "  ".join(parts))
    return "\n".join(lines)


def _write_json_report(
    path: Path,
    payload: dict[str, Any],
) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(payload, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
        newline="\n",
    )


def _source_hashes(root: Path, mutations: list[Mutation]) -> dict[str, str]:
    files = sorted({m.file for m in mutations} | set(CORE_EL))
    out: dict[str, str] = {}
    for rel in files:
        p = root / rel
        if p.is_file():
            out[rel] = _file_sha256(p)
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--id", action="append", help="mutation ID(s), comma-separated")
    parser.add_argument("--stage", action="append", help="stage(s): FV1..FV7, LEAN")
    parser.add_argument("--category", action="append", help="correctness, state, cost, lean")
    parser.add_argument("--mode", choices=("el", "elc", "both"), default="elc")
    parser.add_argument("--include-lean", action="store_true", help="include Lean mutations")
    parser.add_argument("--lean-only", action="store_true", help="run only Lean mutations")
    parser.add_argument("--emacs", help="Emacs executable path")
    parser.add_argument("--lean", help="Lean 4 executable path")
    parser.add_argument(
        "--timeout",
        type=int,
        default=60,
        help="per-stage timeout in seconds (applies to compile, ERT, reach probe, Lean)",
    )
    parser.add_argument(
        "--skip-baseline",
        action="store_true",
        help="skip clean baseline check (marks report non-auditable)",
    )
    parser.add_argument("--json", type=Path, help="write machine-readable JSON report")
    parser.add_argument("--list", action="store_true", help="list registered mutations and exit")
    args = parser.parse_args(argv)

    if args.list:
        for m in MUTATIONS:
            print(
                f"{m.id:8s} {m.stage:5s} {m.category:11s} {m.file:20s} "
                f"{m.symbol}: {m.summary}"
            )
        print(f"Total registered mutations: {len(MUTATIONS)}")
        return 0

    selected, unknown = filter_mutations(
        MUTATIONS,
        ids=args.id,
        stages=args.stage,
        categories=args.category,
        include_lean=args.include_lean,
        lean_only=args.lean_only,
    )
    if unknown:
        print(
            f"{STATUS_INFRA}: unknown filter item(s): {', '.join(unknown)}",
            file=sys.stderr,
        )
        return 2
    if not selected:
        print("No mutations matched the given filters.", file=sys.stderr)
        return 2

    elisp_muts = [m for m in selected if m.kind == "elisp"]
    lean_muts = [m for m in selected if m.kind == "lean"]
    modes = ("el", "elc") if args.mode == "both" else (args.mode,)
    auditable = not args.skip_baseline

    report_meta: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "git_head": _git_head(ROOT),
        "auditable": auditable,
        "baseline_checked": not args.skip_baseline,
        "timeout_sec": args.timeout,
        "timeout_scope": "per subprocess (byte-compile, ERT, reachability probe, Lean)",
        "selector_args": {
            "id": args.id,
            "stage": args.stage,
            "category": args.category,
            "mode": args.mode,
            "include_lean": args.include_lean,
            "lean_only": args.lean_only,
        },
        "tools": {"python": platform.python_version()},
        "source_hashes": _source_hashes(ROOT, selected),
        "baseline": {},
    }

    def fail_infra(msg: str, err_status: str = STATUS_INFRA) -> int:
        print(f"{err_status}: {msg}", file=sys.stderr)
        if args.json:
            payload = {
                **report_meta,
                "status": err_status,
                "error": msg,
                "total": 0,
                "counts": {err_status: 1},
                "results": [],
            }
            _write_json_report(args.json, payload)
        return 2

    all_results: list[MutationResult] = []
    if elisp_muts:
        emacs, em_err = resolve_emacs_safe(args.emacs)
        if em_err or not emacs:
            return fail_infra(em_err or "Emacs executable not found")
        report_meta["tools"]["emacs"] = _probe_tool_version(emacs) or emacs
        res, binfo, err = run_elisp_mutations(
            ROOT,
            emacs,
            elisp_muts,
            modes,
            args.timeout,
            args.skip_baseline,
            explicit_emacs=args.emacs,
        )
        report_meta["baseline"]["elisp"] = binfo
        if err:
            return fail_infra(err, binfo.get("status", STATUS_INFRA))
        all_results.extend(res)

    if lean_muts:
        lean_exe = find_lean(args.lean)
        if not lean_exe:
            return fail_infra("Lean executable not found (pass --lean)")
        report_meta["tools"]["lean"] = _probe_tool_version(lean_exe) or lean_exe
        res, binfo, err = run_lean_mutations(
            ROOT,
            lean_exe,
            lean_muts,
            args.timeout,
            args.skip_baseline,
            explicit_lean=args.lean,
        )
        report_meta["baseline"]["lean"] = binfo
        if err:
            return fail_infra(err, binfo.get("status", STATUS_INFRA))
        all_results.extend(res)

    print(format_summary(all_results, auditable=auditable))
    counts = dict(Counter(r.status for r in all_results))
    if args.json:
        payload = {
            **report_meta,
            "total": len(all_results),
            "counts": counts,
            "results": [asdict(r) for r in all_results],
        }
        _write_json_report(args.json, payload)

    bad = [
        r
        for r in all_results
        if r.status not in (STATUS_KILLED, STATUS_EQUIVALENT)
    ]
    if any(r.status == STATUS_INFRA for r in bad):
        return 2
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
