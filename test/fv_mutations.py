# SPDX-License-Identifier: MIT
"""Reproducible mutation verification runner for djot.el (FV8).

Applies curated, symbol-scoped mutations to isolated temporary copies of the
checkout, verifies clean baseline health first, collects structured ERT test
outcomes (explicit failure conditions and diagnostic frames) or Lean 4
proof diagnostics, separates target reachability from analyzed
equivalence, and refuses to credit syntax/definition/runtime/harness failures
as killed mutants.
"""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import asdict, dataclass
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

SCHEMA_VERSION = 3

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
    "test/djot-fv-model.el",
)
# Tests that read core source files at compile/load time and must be
# recompiled whenever their target core module changes.
SOURCE_HASH_DEPS = {
    "djot.el": ("test/djot-fv-inline.el", "test/djot-fv-cost.el"),
    "djot-html.el": ("test/djot-fv-cost.el",),
    "djot-incremental.el": ("test/djot-fv-cost.el",),
}

ERT_RAN_RE = re.compile(
    r"(?:^|\n)Ran (\d+) tests, (\d+) results as expected, (\d+) unexpected"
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
    r"^(?:@\[[^]\n]+\]\s*)*"
    r"(?:(?:private|protected|noncomputable|partial|unsafe|local|scoped)\s+)*"
    r"(theorem|lemma|example|def|abbrev|structure|inductive|class|"
    r"instance|opaque|axiom|import|open|namespace|section|end|"
    r"variable|universe|set_option|#print|#check|#eval)\b(?:\s+([\w'.]+))?"
)
LEAN_RESOURCE_RE = re.compile(
    r"maximum recursion depth|maximum heartbeats|deterministic timeout|"
    r"out of memory|stack overflow|segmentation fault|panic|internal error",
    re.I,
)
LEAN_PROOF_RE = re.compile(
    r"^(?:unsolved goals|omega could not prove|tactic .+ failed|"
    r"(?:application )?type mismatch|not a definitional equality)",
    re.I,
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
    entry_count: int | None = None
    probe_diagnostics: list[dict[str, Any]] | None = None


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
        expected_tests=(
            "djot-fv-attribute-cache",
            "djot-fv-attribute-histories",
            "djot-fv-attribute-reuse-guards",
        ),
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
            "djot-fv-attribute-histories",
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
        expected_tests=(
            "djot-fv-attribute-cache",
            "djot-fv-cost-attr-cache",
            "djot-fv-attribute-reuse-guards",
        ),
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
        expected_tests=(
            "djot-fv-attribute-cache",
            "djot-fv-attribute-reuse-guards",
        ),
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
        expected_tests=(
            "djot-fv-attribute-cache",
            "djot-fv-cost-attr-cache",
            "djot-fv-attribute-reuse-guards",
        ),
    ),
    Mutation(
        id="FV1-07",
        stage="FV1",
        category="correctness",
        file="djot.el",
        symbol="djot--cstack-matching-div",
        property="A fence closes the innermost of the widest fitting divs",
        summary="Let an equally wide outer div replace the inner one",
        before="(> w best-w)",
        after="(>= w best-w)",
        suites=("test/djot-fv-prefix.el", "test/djot-fv-model.el"),
        selector=r"^djot-fv-\(prefix\|model-lean\)",
        expected_tests=("djot-fv-prefix-equivalence", "djot-fv-model-lean-vectors"),
    ),
    Mutation(
        id="FV1-08",
        stage="FV1",
        category="state",
        file="djot.el",
        symbol="djot--attr-context",
        property="The Lean model of the prefix still describes the code",
        summary="Keep consecutive indents separate, with the same public output",
        before=(
            "             (if (integerp (car prefix))\n"
            "                 (cl-incf (car prefix) need)\n"
            "               (push need prefix))"
        ),
        after="             (push need prefix)",
        suites=("test/djot-fv-model.el",),
        selector="^djot-fv-model-lean-vectors$",
        expected_tests=("djot-fv-model-lean-vectors",),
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
            "djot-fv-index-work-and-deferred",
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
        symbol="djot--consume-image-alt",
        property="Nested image alt text excludes synthetic opener text",
        summary="Corrupt nested image alt text in the shared image reader",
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
        symbol="djot--consume-image-alt",
        property="Nested image alt extraction consumes cursor in one linear pass",
        summary="Call (length cursor) on every consumed image child event (O(d^2))",
        before="(setq event (djot--next-stream-event cursor pstate)))",
        after=(
            "(setq event (djot--next-stream-event cursor pstate)))\n"
            "      (ignore (length cursor))"
        ),
        reach_expr="(cdar args)",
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
        # A nonempty vector always enters the first iteration.
        reach_expr="(> (length (car args)) 0)",
        rationale=(
            "On a vector INDEX, (elt index mid) performs the same O(1) slot lookup "
            "as (aref index mid) and is counted identically by FV7.3 probes."
        ),
    ),
    # Independent output-preserving regressions from the second review.
    Mutation(
        id="FV7-15", stage="FV7", category="cost", file="djot.el",
        symbol="djot--next-attr-line",
        property="At most one lookup per continuation attempt",
        summary="Repeat the cache lookup for every source character",
        before="(and key (gethash key misses))",
        after="""(when key
                      (defvar djot-fv-extra-lookups 0)
                      (dotimes (_ (length src))
                        (when (gethash key misses) (cl-incf djot-fv-extra-lookups)))
                      (gethash key misses))""",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-attr-cache$",
        expected_tests=("djot-fv-cost-attr-cache",),
    ),
    Mutation(
        id="FV7-16", stage="FV7", category="cost", file="djot.el",
        symbol="djot--try-block-attrs-src",
        property="No more cache writes than recorded path keys",
        summary="Alternate temporary and correct values, preserving final cache contents",
        before="(puthash key context misses)",
        after="""(if (cdr context) (puthash key context misses)
              (dotimes (_ (length (djot--attr-src-path source)))
                (puthash key (cons 999 nil) misses)
                (puthash key context misses)))""",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-attr-cache$",
        expected_tests=("djot-fv-cost-attr-cache",),
    ),
    Mutation(
        id="FV7-17", stage="FV7", category="cost", file="djot.el",
        symbol="djot--pair-close-paren",
        property="Exactly one decode per confirmed destination",
        summary="Decode the same destination twice",
        before="(djot--scan-destination str (+ close 2) i pairs)",
        after="""(progn (djot--scan-destination str (+ close 2) i pairs)
                           (djot--scan-destination str (+ close 2) i pairs))""",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    Mutation(
        id="FV7-18", stage="FV7", category="cost", file="djot.el",
        symbol="djot--scan-destination",
        property="A search in a cond test contributes to scanned distance",
        summary="Scan the entire suffix in a cond clause test",
        before="(let ((i start) parts hit)",
        after=r"""(let ((i start) parts hit)
    (defvar djot-fv-extra-distance 0)
    (cond ((string-search "\0" str start) nil)
          (t (cl-incf djot-fv-extra-distance (- (length str) start))))""",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
        expected_tests=("djot-fv-cost-inline-work",),
    ),
    *(
        Mutation(
            id=mid, stage="FV7", category="cost", file="djot-incremental.el",
            symbol="djot--edit-resize",
            property="Each resize takes one linear pass after expansion",
            summary=f"Read all nodes for each slot during {case}",
            before="(dotimes (i n)",
            after=f"""(dotimes (i n)
      (when {guard}
        (let ((sum 0))
          (dotimes (k n)
            (setq sum (+ sum (djot--node-end (aref index k)))))
          (ignore sum)))""",
            suites=("test/djot-fv-cost.el",),
            selector="^djot-fv-cost-index-ops$",
            expected_tests=("djot-fv-cost-index-ops",),
        )
        for mid, case, guard in (
            ("FV7-19", "a join with paths", "paths"),
            ("FV7-20", "a clean split", "(and (not paths) (zerop cshift))"),
        )
    ),
    Mutation(
        id="FV7-21", stage="FV7", category="cost", file="djot.el",
        symbol="djot--pass1-merge-notes",
        property="All child table visits count, including inside function-quoted lambdas",
        summary="Repeat read-only footnote traversals in a callback",
        before="(dolist (table (nreverse tables))",
        after="""(let ((visits 0))
    (mapc #'(lambda (_x)
              (dolist (child tables)
                (maphash (lambda (_k _v) (cl-incf visits)) child)))
          tables)
    (ignore visits))
  (dolist (table (nreverse tables))""",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-stream-and-html$",
        expected_tests=("djot-fv-cost-stream-and-html",),
    ),
    Mutation(
        id="FV7-22", stage="FV7", category="cost", file="djot-html.el",
        symbol="djot--consume-image-alt",
        property="No repeated tail walks over remaining image events",
        summary="Walk depth links into the remaining event list at every child",
        before="(setq event (djot--next-stream-event cursor pstate)))",
        after="""(setq event (djot--next-stream-event cursor pstate)))
      (defvar djot-fv-extra-tail 0)
      (when (nthcdr depth cursor) (cl-incf djot-fv-extra-tail depth))""",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-stream-and-html$",
        expected_tests=("djot-fv-cost-stream-and-html",),
    ),
    Mutation(
        id="FV7-EQ2", stage="FV7", category="cost", file="djot-html.el",
        symbol="djot--consume-image-alt",
        property="Reversing collected alt pieces does not revisit the event cursor",
        summary="Use reverse on the independent output pieces",
        before="(nreverse pieces)", after="(reverse pieces)",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-stream-and-html$",
        expected_status=STATUS_EQUIVALENT,
        # A leading text run and a nested image exercise the multi-piece
        # assembly path only when the client actually needs the alt text.
        reach_expr=(
            "(and (not (nth 2 args)) (eq (car (caar args)) 'str) "
            "(equal (take 2 (cadar args)) '(start image)))"
        ),
        rationale="Same HTML and cursor traversal. The fresh list costs extra allocation.",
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
            "example#2",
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
            "example#1",
            "example#2",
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
        expected_theorems=("pop_spec", "multi_step_spec", "example#1"),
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
        expected_theorems=(
            "locateLoopTraced_snd_le", "editLocateSteps_log", "locateLoop_depth",
            "editLocateSteps_16_0", "editLocateSteps_16_15",
            "editLocateSteps_16_positions",
        ),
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
        expected_theorems=(
            "editLocateSteps_pos", "locateLoop_depth",
            "editLocateSteps_16_0", "editLocateSteps_16_15",
            "editLocateSteps_16_positions",
        ),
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
    Mutation(
        id="LEAN-09",
        stage="LEAN",
        category="lean",
        file="test/lean/IntervalIndex.lean",
        symbol="locateLoopTraced",
        property="By-position lookup pays the full depth of its result slot",
        summary="Discard a recursive step only on left turns in position mode",
        before=(
            "      let r := locateLoopTraced nodes key bySlot lo mid shift (some shift)\n"
            "      (r.1, r.2 + 1)"
        ),
        after=(
            "      let r := locateLoopTraced nodes key bySlot lo mid shift (some shift)\n"
            "      (r.1, r.2 - (if bySlot then 0 else 1) + 1)"
        ),
        kind="lean",
        expected_theorems=("locateLoop_depth", "editLocateSteps_16_positions"),
    ),
    Mutation(
        id="LEAN-10",
        stage="LEAN",
        category="lean",
        file="test/lean/AttrCache.lean",
        symbol="matchingDiv",
        property="A fence closes the innermost of the widest fitting divs",
        summary="Let an equally wide outer div replace the inner one",
        before="    if d ≤ w ∧ best < d then",
        after="    if d ≤ w ∧ best ≤ d then",
        kind="lean",
        # The private lemma carries the induction for matchingDiv_closes.
        expected_theorems=("matchingDiv_closes", "matchingDiv_frame"),
    ),
)


# ---------------------------------------------------------------------------
# Symbol-scoped patching and declaration parsing
# ---------------------------------------------------------------------------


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
    proof_pos: tuple[int, int] | None = None


def _lean_code(text: str) -> str:
    """Blank nested comments, preserving character offsets and string literals."""
    code = list(text)
    depth = i = 0
    while i < len(text):
        if text.startswith("/-", i):
            depth += 1
            code[i:i + 2] = "  "
            i += 2
        elif depth and text.startswith("-/", i):
            depth -= 1
            code[i:i + 2] = "  "
            i += 2
        elif depth:
            if code[i] != "\n":
                code[i] = " "
            i += 1
        elif text.startswith("--", i):
            end = text.find("\n", i)
            if end < 0:
                end = len(text)
            code[i:end] = " " * (end - i)
            i = end
        elif text[i] == '"':
            lit = re.compile(r'"(?:[^"\\\n]|\\.)*"').match(text, i)
            if not lit:
                return ""
            i = lit.end()
        else:
            i += 1
    return "" if depth else "".join(code)


def _lean_proof_pos(body: str, first_line: int) -> tuple[int, int] | None:
    """Find the outer :=, excluding default arguments and let assignments."""
    depth = lets = 0
    for match in re.finditer(r'"(?:[^"\\]|\\.)*"|[()[\]{}]|\blet\b|:=', body):
        tok = match.group()
        if tok in "([{":
            depth += 1
        elif tok in ")]}":
            depth -= 1
        elif depth == 0 and tok == "let":
            lets += 1
        elif depth == 0 and tok == ":=":
            if lets:
                lets -= 1
            else:
                head = body[:match.end()]
                return first_line + head.count("\n"), len(head.rsplit("\n", 1)[-1])
    return None


def parse_lean_declarations(text: str) -> list[LeanDecl]:
    """Conservative command spans for the line-oriented FV Lean subset."""
    code = _lean_code(text)
    starts = []
    example = offset = 0
    indent = 0
    for number, line in enumerate(code.splitlines(keepends=True), 1):
        stripped = line.lstrip()
        margin = len(line) - len(stripped)
        m = LEAN_TOP_DECL_RE.match(stripped)
        if m:
            kw, name = m.groups()
            if kw == "example":
                example += 1
                name = f"example#{example}"
            starts.append((kw, name or kw, number, offset))
            indent = margin
        elif stripped and (margin <= indent or stripped.startswith(("@[", "#"))):
            # An attribute on its own line or an unsupported command must
            # not be swallowed by the preceding declaration.
            starts.append(("unknown", "", number, offset))
        offset += len(line)
    starts.append(("", "", code.count("\n") + 2, len(code)))

    decls = []
    for (kw, name, line, start), (_, _, _, end) in zip(starts, starts[1:]):
        body = code[start:end].rstrip()
        proof = kw in ("theorem", "lemma", "example")
        decls.append(LeanDecl(
            "proof" if proof else "definition", kw, name, line,
            line + body.count("\n"), start, start + len(body),
            _lean_proof_pos(body, line) if proof else None,
        ))
    return decls


def _apply_lean_patch(
    text: str, before: str, after: str, symbol: str
) -> tuple[str | None, str]:
    """Require an executable change inside one declaration, preserving neighbors."""
    decls = parse_lean_declarations(text)
    hits = [d for d in decls if d.name == symbol]
    if len(hits) != 1:
        return None, f"expected one declaration of {symbol!r}, got {len(hits)}"
    decl = hits[0]
    s, e = decl.start_char, decl.end_char
    body, err = apply_unique_patch(text[s:e], before, after)
    if body is None:
        return None, f"{err} inside {symbol!r}"
    patched = text[:s] + body + text[e:]
    changed = parse_lean_declarations(patched)
    if [(d.keyword, d.name) for d in decls] != [(d.keyword, d.name) for d in changed]:
        return None, "Lean patch changes declaration boundaries"
    for old, new in zip(decls, changed):
        was = text[old.start_char:old.end_char]
        now = patched[new.start_char:new.end_char]
        if old != decl and was != now:
            return None, f"Lean patch affects adjacent command {old.name!r}"
        if old == decl and _lean_code(was).split() == _lean_code(now).split():
            return None, "no executable Lean change"
    return patched, ""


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
        from fv_elisp_scope import apply_elisp_patch

        return apply_elisp_patch(text, before, after, symbol)
    if kind == "lean":
        return _apply_lean_patch(text, before, after, symbol)
    return None, f"unsupported mutation kind: {kind}"


def _validate_ert(
    rc: int | None, out: str, err: str, records: Any,
    baseline_names: set[str] | None = None,
) -> str | None:
    """Check the same batch protocol for controls, mutations and reach probes."""
    matches = ERT_RAN_RE.findall(out + "\n" + err)
    if len(matches) != 1:
        return "missing or ambiguous ERT batch summary"
    if not isinstance(records, list):
        return "missing or malformed ERT JSON report"
    total, expected, unexpected, skipped = (int(x or 0) for x in matches[0])
    if not total:
        return "ERT selector matched 0 tests"
    if skipped or total != len(records) or expected + unexpected != total:
        return "inconsistent ERT counts or skipped tests"
    if rc != int(unexpected > 0):
        return f"inconsistent ERT exit={rc}, unexpected={unexpected}"
    names: set[str] = set()
    failures = 0
    for rec in records:
        if not isinstance(rec, dict):
            return "malformed ERT record"
        name = rec.get("name")
        if not isinstance(name, str) or not name.strip() or name in names:
            return "invalid or duplicate ERT test name"
        names.add(name)
        if not isinstance(rec.get("bt"), list) or not all(
            isinstance(frame, str) for frame in rec["bt"]
        ):
            return f"{name}: malformed ERT backtrace"
        passed = rec.get("type") == "ert-test-passed"
        failed = rec.get("type") == "ert-test-failed"
        if not (passed or failed) or rec.get("expected") is not passed:
            return f"{name}: skipped, unsupported or inconsistent ERT result"
        for k in ("cond_sym", "cond_data"):
            if k not in rec or (passed and rec[k] is not None):
                return f"{name}: inconsistent {k}"
            if failed and (not isinstance(rec[k], str) or not rec[k].strip()):
                return f"{name}: missing {k}"
        failures += failed
    if failures != unexpected:
        return "ERT failure count differs from summary"
    if baseline_names is not None and names != baseline_names:
        return "ERT test names differ from control"
    return None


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
    baseline_names: set[str] | None = None,
) -> tuple[str, list[str], list[str], str]:
    """Credit only explicit property conditions from the declared tests."""
    if compile_timed_out or timed_out:
        stage = "strict byte-compilation" if compile_timed_out else "ERT execution"
        return STATUS_TIMEOUT, [], [], f"{stage} timed out"
    if not compile_ok or bytecode_changed is False:
        reason = "strict byte-compilation failed" if not compile_ok else "unchanged bytecode"
        return STATUS_INVALID, [], [], reason

    problem = _validate_ert(exit_code, stdout, stderr, ert_records, baseline_names)
    if problem:
        return STATUS_INFRA, [], [], problem
    assert ert_records
    executed = [r["name"] for r in ert_records]
    failures = [r for r in ert_records if not r["expected"]]
    if not failures:
        note = f"Ran {len(executed)}, all passed"
        if reached is False:
            return STATUS_UNREACHED, executed, [], note + "; target not reached"
        if expected_status == STATUS_EQUIVALENT:
            if not rationale.strip():
                return STATUS_INVALID, executed, [], "marked Equivalent without rationale"
            if reached is True:
                return STATUS_EQUIVALENT, executed, [], note + "; guarded path reached"
        return STATUS_SURVIVED, executed, [], note + f"; reached={reached}"

    # A re-signal by should or djot-fv-check loses the original stack.
    # Frame names are diagnostics only. Never infer an assertion from them.
    failed = [r["name"] for r in failures]
    unexpected = [
        r for r in failures
        if r["cond_sym"] not in ("ert-test-failed", "djot-fv-failure")
    ]
    if unexpected:
        harness = any(r["cond_sym"] in _HARNESS_CONDITIONS for r in unexpected)
        why = ", ".join(
            f"{r['name']}:{r['cond_sym']} ({' '.join(r['bt'])})" for r in failures
        )
        return STATUS_INFRA if harness else STATUS_INVALID, executed, failed, why
    extra = sorted(set(failed).difference(expected_tests))
    if extra or expected_status != STATUS_KILLED:
        return STATUS_INVALID, executed, failed, f"outside expected_tests: {extra or failed}"
    return STATUS_KILLED, executed, failed, f"Expected property failure in {', '.join(failed)}"


def parse_lean_diagnostics(
    stdout: str, stderr: str, decls: list[LeanDecl], *, structured: bool = False,
) -> tuple[list[dict[str, Any]], list[str]]:
    """Read newline-delimited Lean JSON, or legacy text for saved examples."""
    records: list[dict[str, Any]] = []
    raw: list[str] = []
    for line in (stdout + "\n" + stderr).splitlines():
        if not line.strip():
            continue
        kind = ""
        if structured or line.startswith("{"):
            try:
                msg = json.loads(line)
                sev, kind, file = msg["severity"], msg["kind"], msg["fileName"]
                ln, col = msg["pos"]["line"], msg["pos"]["column"]
                if (sev not in ("information", "warning", "error")
                        or not all(isinstance(x, str) and x
                                   for x in (kind, file, msg["data"]))
                        or type(ln) is not int or type(col) is not int
                        or ln < 1 or col < 0):
                    raise ValueError()
                if sev == "information":
                    continue
                message, *context = msg["data"].splitlines()
            except (ValueError, KeyError, TypeError):
                raw.append(line[:200])
                continue
        else:
            m = LEAN_DIAG_RE.fullmatch(line)
            if not m:
                if not records or "error:" in line or LEAN_RESOURCE_RE.search(line):
                    raw.append(line[:200])
                else:
                    records[-1]["context"].append(line)
                continue
            file, line_no, column, sev, message = m.groups()
            ln, col, context = int(line_no), int(column), []
        decl = next((d for d in decls if d.start_line <= ln <= d.end_line), None)
        records.append({
            "file": file, "line": ln, "col": col, "kind": kind, "severity": sev,
            "message": message, "context": context,
            "decl_kind": decl.kind if decl else "unknown",
            "decl_keyword": decl.keyword if decl else "unknown",
            "decl_name": decl.name if decl else "unknown",
            "in_proof": bool(decl and decl.proof_pos and (ln, col) >= decl.proof_pos),
            "lint": kind.startswith("linter.") or message.startswith("This simp argument is unused"),
        })
    return records, raw


def classify_lean_outcome(
    exit_code: int | None,
    stdout: str,
    stderr: str,
    timed_out: bool,
    patched_source: str | None = None,
    expected_theorems: tuple[str, ...] = (),
    expected_status: str = STATUS_KILLED,
    rationale: str = "",
    *,
    expected_path: Path | None = None,
) -> tuple[str, list[dict[str, Any]], str]:
    """Credit only proof-body failures in the declared file and theorem set."""
    if timed_out:
        return STATUS_TIMEOUT, [], "Lean check timed out"
    decls = parse_lean_declarations(patched_source or "")
    diags, raw = parse_lean_diagnostics(
        stdout, stderr, decls, structured=expected_path is not None,
    )
    if raw or exit_code not in (0, 1):
        return STATUS_INFRA, diags, f"unexpected Lean output or exit {exit_code}: {raw[:1]}"
    files = {Path(d["file"]) for d in diags}
    if len(files) > 1 or (expected_path and files - {expected_path}):
        return STATUS_INFRA, diags, f"Lean diagnostics outside target file: {files}"
    if exit_code == 0:
        if diags:
            return STATUS_INFRA, diags, "Lean strict check exited 0 with diagnostics"
        # Acceptance alone supplies no independent equivalence witness.
        return STATUS_SURVIVED, diags, "Lean accepted mutated file with -DwarningAsError=true"

    errors = [d for d in diags if d["severity"] == "error"]
    if not errors:
        return STATUS_INFRA, diags, "Lean failed without a located error"
    for d in errors:
        if (d["kind"].startswith("runtime.") or LEAN_INFRA_RE.search(d["message"])
                or LEAN_RESOURCE_RE.search("\n".join([d["message"], *d["context"]]))):
            return STATUS_INFRA, diags, f"Lean resource or tool error: {d['message']}"
    for d in errors:
        if d["decl_kind"] != "proof":
            return STATUS_INVALID, diags, (
                f"Lean model/definition error in {d['decl_keyword']} "
                f"{d['decl_name']} (line {d['line']}): {d['message']}"
            )

    # With warningAsError, Lean preserves linter.* kinds. Keep them in the
    # report, but require an independent error in an actual proof body.
    failures = [d for d in errors if not d["lint"]]
    if not failures:
        return STATUS_INVALID, diags, "Lean strict check failed only on linter warnings"
    names = list(dict.fromkeys(d["decl_name"] for d in failures))
    if set(names) - set(expected_theorems):
        return STATUS_INVALID, diags, f"Lean failures outside expected_theorems: {names}"
    for d in failures:
        msg = d["message"]
        # An rfl failure can report both the entire declaration and the
        # failing term. The declaration-wide message alone proves nothing.
        if (not d["in_proof"] and msg.lower().startswith("not a definitional equality")
                and any(x["in_proof"] and x["decl_name"] == d["decl_name"] for x in failures)):
            continue
        if (not d["in_proof"] or LEAN_SYNTAX_RE.search(msg)
                or not LEAN_PROOF_RE.match(msg)):
            return STATUS_INVALID, diags, f"unconfirmed Lean proof failure at {d['line']}: {msg}"
    return STATUS_KILLED, diags, f"Lean proof obligation failed in {', '.join(names)}"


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
    """Copy core modules, FV tests, guide fixtures and Lean vectors."""
    (dest / "test").mkdir(parents=True, exist_ok=True)
    for rel in CORE_EL + FV_TESTS_EL:
        src = root / rel
        if src.is_file():
            shutil.copy2(src, dest / rel)
    doc_src = root / "spec/djot/doc"
    if doc_src.is_dir():
        shutil.copytree(doc_src, dest / "spec/djot/doc")
    vectors = "test/fixtures/lean-vectors.json"
    if (root / vectors).is_file():
        (dest / vectors).parent.mkdir(exist_ok=True)
        shutil.copy2(root / vectors, dest / vectors)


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
        cond_form = reach_expr or "nil"
        probe_setup = (
            f"(let* ((fv8-reach-count 0) (fv8-entry-count 0) "
            f"(fv8-reach-ok (fboundp '{reach_symbol})) "
            f"(fv8-orig (and fv8-reach-ok (symbol-function '{reach_symbol})))) "
        )
        probe_wrap_open = (
            f"(if fv8-reach-ok "
            f"(cl-letf (((symbol-function '{reach_symbol}) "
            f"(lambda (&rest args) (setq fv8-entry-count (1+ fv8-entry-count)) "
            f"(when {cond_form} (setq fv8-reach-count (1+ fv8-reach-count))) "
            f"(apply fv8-orig args)))) "
        )
        probe_wrap_close = ") nil)"
    else:
        probe_setup = "(let ((fv8-reach-count nil) (fv8-entry-count nil) (fv8-reach-ok nil)) "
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
        "(when (symbolp fn) (symbol-name fn)))) (seq-take bt 32))))) "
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
        "(cons 'entry_count fv8-entry-count) (cons 'reach_count fv8-reach-count))) "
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
            payload = json.loads(report_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            payload = None
    return rc, out, err, to, oserr, payload


def _repro_argv(
    mut_id: str, mode: str, kind: str, emacs: str | None, lean: str | None,
    timeout: int, skip_baseline: bool,
) -> list[str]:
    parts = [sys.executable, "-B", "test/fv_mutations.py", "--id", mut_id]
    if kind == "lean":
        parts.append("--lean-only")
        if lean:
            parts.extend(["--lean", lean])
    else:
        parts.extend(["--mode", mode])
        if emacs:
            parts.extend(["--emacs", emacs])
    parts.extend(["--timeout", str(timeout)])
    if skip_baseline:
        parts.append("--skip-baseline")
    return parts


def _build_repro_cmd(
    mut_id: str, mode: str, kind: str, emacs: str | None, lean: str | None,
    timeout: int = 60, skip_baseline: bool = False,
) -> str:
    return shlex.join(_repro_argv(mut_id, mode, kind, emacs, lean, timeout, skip_baseline))


def _failure_records(records: Any) -> list[dict[str, Any]]:
    if not isinstance(records, list):
        return []
    return [r for r in records if isinstance(r, dict) and r.get("expected") is not True]


def _probe_elisp_reach(
    row: MutationResult, m: Mutation, emacs: str, cwd: Path, timeout: int
) -> None:
    """Keep function calls distinct from evidence for a particular branch."""
    rc, out, err, timed_out, failure, data = _run_ert_structured(
        emacs, cwd, m.suites, m.selector, "el", timeout, m.symbol, m.reach_expr
    )
    row.stage_exit_codes["reach_probe"] = rc
    payload = data if isinstance(data, dict) else {}
    records = payload.get("records")
    row.probe_diagnostics = _failure_records(records)
    entries, hits = payload.get("entry_count"), payload.get("reach_count")
    problem = failure or _validate_ert(rc, out, err, records, set(row.executed_tests))
    if timed_out:
        row.status = STATUS_TIMEOUT
        row.reach_detail = "reachability probe timed out"
    elif problem or rc != 0:
        row.status = STATUS_INFRA
        row.reach_detail = f"reachability probe failed: {problem or 'unexpected ERT failure'}"
    elif (
        payload.get("reach_ok") is not True or type(entries) is not int
        or type(hits) is not int or not 0 <= hits <= entries
        or (not m.reach_expr and hits)
    ):
        row.status = STATUS_INFRA
        row.reach_detail = "missing or inconsistent probe counters"
    else:
        row.entry_count = entries
        if not m.reach_expr:
            row.reach_detail = f"{entries} source calls; no branch predicate"
        else:
            row.reached, row.reach_count = hits > 0, hits
            row.reach_detail = f"{hits}/{entries} source calls matching {m.reach_expr}"
            if not hits:
                row.status = STATUS_UNREACHED
            elif m.expected_status == STATUS_EQUIVALENT:
                row.status = STATUS_EQUIVALENT
    row.detail = row.reach_detail


def _run_elisp_case(
    root: Path, base: Path, emacs: str, m: Mutation, mode: str,
    timeout: int, base_names: set[str] | None, repro: str,
) -> MutationResult:
    """Execute one isolated edit, preserving stage results on early exits."""
    row = MutationResult(
        id=m.id, stage=m.stage, category=m.category, kind=m.kind, mode=mode,
        file=m.file, symbol=m.symbol, property=m.property, summary=m.summary,
        status=STATUS_INVALID, expected_status=m.expected_status, rationale=m.rationale,
        expected_tests=list(m.expected_tests), expected_theorems=[],
        executed_tests=[], failed_tests=[], test_diagnostics=[], lean_diagnostics=[],
        stage_exit_codes={}, exit_code=None, duration_sec=0.0, reached="unknown",
        reach_count=None, reach_detail="unprobed", detail="", repro=repro,
    )
    target = root / m.file
    if not target.is_file():
        row.detail = f"target file missing: {m.file}"
        return row
    patched, problem = apply_scoped_patch(
        target.read_text(encoding="utf-8"), m.before, m.after, m.kind, m.symbol
    )
    if patched is None:
        row.detail = problem
        return row
    target.write_text(patched, encoding="utf-8", newline="\n")
    if mode == "elc":
        deps = [m.file]
        if m.file == "djot.el":
            deps.extend(["djot-html.el", "djot-incremental.el"])
        deps.extend(SOURCE_HASH_DEPS.get(m.file, ()))
        deps.extend(m.suites)
        ok, expired, rc, log, error = _byte_compile(
            emacs, root, list(dict.fromkeys(deps)), timeout
        )
        row.stage_exit_codes["byte_compile"] = row.exit_code = rc
        if not ok:
            if expired:
                row.status, row.detail = STATUS_TIMEOUT, "strict byte-compilation timed out"
            elif error:
                row.status, row.detail = STATUS_INFRA, error
            else:
                row.detail = f"strict byte-compile failed: {log[:600]}"
            return row
        if _file_sha256(target.with_suffix(".elc")) == _file_sha256(base / (m.file + "c")):
            row.detail = "compiled bytecode identical to baseline"
            return row

    rc, out, err, timed_out, error, data = _run_ert_structured(
        emacs, root, m.suites, m.selector, mode, timeout
    )
    row.stage_exit_codes["ert"] = row.exit_code = rc
    if error:
        row.status, row.detail = STATUS_INFRA, error
        return row
    records = data.get("records") if isinstance(data, dict) else None
    row.test_diagnostics = _failure_records(records)
    row.status, row.executed_tests, row.failed_tests, row.detail = classify_elisp_structured(
        rc, out, err, timed_out, True, False, True if mode == "elc" else None, records,
        expected_tests=m.expected_tests, expected_status=m.expected_status,
        rationale=m.rationale, baseline_names=base_names,
    )
    if row.status == STATUS_KILLED:
        row.reached = True
        row.reach_detail = "inferred from expected property failure; no direct counter"
    elif row.status == STATUS_SURVIVED:
        _probe_elisp_reach(row, m, emacs, root, timeout)
    return row


def run_elisp_mutations(
    root: Path,
    emacs: str,
    mutations: list[Mutation],
    modes: tuple[str, ...],
    timeout: int,
    skip_baseline: bool = False,
    explicit_emacs: str | None = None,
) -> tuple[list[MutationResult], dict[str, Any], str | None]:
    """Validate every selected control before starting any mutations."""
    results: list[MutationResult] = []
    info: dict[str, Any] = {
        "checked": False, "status": "skipped" if skip_baseline else "pending", "checks": []
    }
    if not mutations:
        info["status"] = "not_needed"
        return [], info, None
    controls: dict[tuple[tuple[str, ...], str, str], set[str]] = {}
    with tempfile.TemporaryDirectory(prefix="djot-fv8-base-") as tmp:
        base = Path(tmp)
        _copy_elisp_workspace(root, base)
        if "elc" in modes:
            start = time.monotonic()
            ok, expired, rc, log, error = _byte_compile(
                emacs, base, [*CORE_EL[:3], *FV_TESTS_EL], timeout
            )
            info["byte_compile"] = {
                "ok": ok, "timed_out": expired, "exit_code": rc,
                "duration_sec": round(time.monotonic() - start, 3),
            }
            if not ok:
                info["status"] = STATUS_TIMEOUT if expired else STATUS_INFRA
                reason = "timed out" if expired else error or log[:600]
                return [], info, f"Baseline strict byte-compilation failed: {reason}"

        if not skip_baseline:
            for m in mutations:
                for mode in modes:
                    key = (m.suites, m.selector, mode)
                    if key in controls:
                        continue
                    start = time.monotonic()
                    rc, out, err, expired, error, data = _run_ert_structured(
                        emacs, base, m.suites, m.selector, mode, timeout
                    )
                    records = data.get("records") if isinstance(data, dict) else None
                    problem = error or _validate_ert(rc, out, err, records)
                    check = {
                        "mode": mode, "selector": m.selector, "suites": m.suites,
                        "exit_code": rc, "timed_out": expired,
                        "duration_sec": round(time.monotonic() - start, 3),
                        "tests": len(records) if isinstance(records, list) else 0,
                        "failures": _failure_records(records),
                    }
                    info["checks"].append(check)
                    if expired or problem or rc != 0:
                        info["status"] = STATUS_TIMEOUT if expired else STATUS_INFRA
                        why = "timed out" if expired else problem or (out + err)[-400:]
                        return [], info, f"Baseline failed ({mode}, {m.selector}): {why}"
                    names = {r["name"] for r in records}
                    controls[key] = names
                    check["executed_tests"] = sorted(names)
            info.update(checked=True, status="passed")

        for m in mutations:
            for mode in modes:
                start = time.monotonic()
                repro = _build_repro_cmd(m.id, mode, m.kind, explicit_emacs or emacs, None,
                                         timeout, skip_baseline)
                with tempfile.TemporaryDirectory(prefix=f"djot-fv8-{m.id}-") as td:
                    work = Path(td)
                    shutil.copytree(base, work, dirs_exist_ok=True)
                    row = _run_elisp_case(
                        work, base, emacs, m, mode, timeout,
                        controls.get((m.suites, m.selector, mode)), repro,
                    )
                row.duration_sec = round(time.monotonic() - start, 3)
                results.append(row)
    return results, info, None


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
        "checked": False,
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
        baseline_info.update(checked=True, status="passed")

    for m in mutations:
        t0 = time.monotonic()
        repro = _build_repro_cmd(
            m.id, "lean", m.kind, None, explicit_lean or lean_exe, timeout, skip_baseline
        )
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
                [lean_exe, "--json", "-DwarningAsError=true", str(tmp_file)],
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
                    expected_path=tmp_file,
                    expected_theorems=m.expected_theorems,
                    expected_status=m.expected_status,
                    rationale=m.rationale,
                )
        failed_thms = list(
            dict.fromkeys(
                d["decl_name"]
                for d in ldiags
                if d["severity"] == "error" and not d["lint"] and d["in_proof"]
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
        lines.append("WARNING: run is NOT auditable (skipped control or incomplete evidence).")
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
    files = {m.file for m in mutations}
    files.update(("test/fv_mutations.py", "test/fv_elisp_scope.py", "test/corpus/check.py"))
    if any(m.kind == "elisp" for m in mutations):
        files.update(CORE_EL + FV_TESTS_EL)
    out: dict[str, str] = {}
    for rel in sorted(files):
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
    elisp_muts = [m for m in selected if m.kind == "elisp"]
    lean_muts = [m for m in selected if m.kind == "lean"]
    modes = ("el", "elc") if args.mode == "both" else (args.mode,)
    results: list[MutationResult] = []
    baseline: dict[str, Any] = {}
    tools = {"python": platform.python_version()}
    paths = {"python": sys.executable}
    snapshot = _source_hashes(ROOT, selected)
    planned = len(elisp_muts) * len(modes) + len(lean_muts)

    def finish(error: str | None = None) -> int:
        counts = Counter(r.status for r in results)
        if error:
            print(f"{STATUS_INFRA}: {error}", file=sys.stderr)
        if error or counts[STATUS_INFRA]:
            code = 2
        else:
            code = int(any(s not in (STATUS_KILLED, STATUS_EQUIVALENT) for s in counts))
        checked = bool(selected) and not args.skip_baseline and all(
            baseline.get(m.kind, {}).get("status") == "passed" for m in selected
        )
        auditable = checked and code != 2 and planned == len(results)
        if results:
            print(format_summary(results, auditable=auditable))
        if args.json:
            rows = []
            for row in results:
                cmd = _repro_argv(row.id, row.mode, row.kind, paths.get("emacs"),
                                  paths.get("lean"), args.timeout, args.skip_baseline)
                rows.append({**asdict(row), "repro_argv": cmd})
            payload = {
                "schema_version": SCHEMA_VERSION, "git_head": _git_head(ROOT),
                "auditable": auditable, "baseline_requested": not args.skip_baseline,
                "baseline_checked": checked, "baseline": baseline,
                "timeout_sec": args.timeout,
                "timeout_scope": "per subprocess (byte-compile, ERT, reachability probe, Lean)",
                "selector_args": {k: v for k, v in vars(args).items() if k != "json"},
                "tools": tools, "tool_paths": paths, "source_hashes": snapshot,
                "specifications": {m.id: asdict(m) for m in selected},
                "status": STATUS_INFRA if code == 2 else ("failed" if code else "passed"),
                "error": error, "exit_code": code, "planned": planned,
                "total": len(results), "counts": dict(counts), "results": rows,
            }
            _write_json_report(args.json, payload)
        return code

    if unknown:
        return finish(f"unknown filter item(s): {', '.join(unknown)}")
    if not selected:
        return finish("No mutations matched the given filters.")
    if args.timeout <= 0:
        return finish("--timeout must be positive")
    if elisp_muts:
        emacs, problem = resolve_emacs_safe(args.emacs)
        if problem or not emacs:
            return finish(problem or "Emacs executable not found")
        paths["emacs"] = str(Path(emacs).resolve())
        tools["emacs"] = _probe_tool_version(paths["emacs"]) or "unknown"
        rows, info, error = run_elisp_mutations(
            ROOT, paths["emacs"], elisp_muts, modes, args.timeout, args.skip_baseline
        )
        baseline["elisp"] = info
        results.extend(rows)
        if error:
            return finish(error)
    if lean_muts:
        lean = find_lean(args.lean)
        if not lean:
            return finish("Lean executable not found (pass --lean)")
        paths["lean"] = str(Path(lean).resolve())
        tools["lean"] = _probe_tool_version(paths["lean"]) or "unknown"
        rows, info, error = run_lean_mutations(
            ROOT, paths["lean"], lean_muts, args.timeout, args.skip_baseline,
            explicit_lean=paths["lean"],
        )
        baseline["lean"] = info
        results.extend(rows)
        if error:
            return finish(error)
    if len(results) != planned:
        return finish("incomplete result set")
    if snapshot != _source_hashes(ROOT, selected):
        return finish("input files changed during the run")
    return finish()


if __name__ == "__main__":
    sys.exit(main())
