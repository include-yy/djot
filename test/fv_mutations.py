# SPDX-License-Identifier: MIT
"""Reproducible mutation verification runner for djot.el (FV8).

Applies curated, context-anchored mutations to isolated temporary copies of
the checkout, verifies baseline health first, runs strict source/bytecode ERT
or Lean 4 checks, and classifies outcomes without conflating invalid builds,
syntax errors, timeouts, or infrastructure failures with killed mutants.
"""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import asdict, dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check as corpus_check  # noqa: E402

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
    "djot.el": ("test/djot-fv-inline.el",),
    "djot-incremental.el": ("test/djot-fv-cost.el",),
}

ERT_RAN_RE = re.compile(
    r"Ran (\d+) tests, (\d+) results as expected, (\d+) unexpected"
)
ERT_FAILED_RE = re.compile(r"^\s*FAILED\s+\d+/\d+\s+(\S+)", re.M)
LEAN_SYNTAX_RE = re.compile(
    r"error: (?:expected token|unexpected token|unexpected end of input|"
    r"unknown identifier|unknown constant)"
)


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
    suites: tuple[str, ...] = ()
    selector: str = ""
    kind: str = "elisp"  # "elisp" or "lean"
    expected_status: str = STATUS_KILLED
    rationale: str = ""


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
    summary: str
    status: str
    exit_code: int | None
    duration_sec: float
    failed_tests: list[str]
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
        summary="Collapse the three attribute continuation states into one nil key",
        before="(key (and misses (cons col state)))",
        after="(key (and misses (progn state (cons col nil))))",
        suites=("test/djot-fv-attrs.el",),
        selector="^djot-fv-attr",
    ),
    Mutation(
        id="FV1-02",
        stage="FV1",
        category="correctness",
        file="djot.el",
        symbol="djot--next-attr-line",
        summary="Invert div fence width comparison in continuation guard",
        before="(unless (or (and width (<= min-div width))",
        after="(unless (or (and width (>= min-div width))",
        suites=("test/djot-fv-prefix.el", "test/djot-fv-attrs.el"),
        selector=r"^djot-fv-\(prefix\|attr\)",
    ),
    Mutation(
        id="FV1-03",
        stage="FV1",
        category="state",
        file="djot.el",
        symbol="djot--try-block-attrs-src",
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
    ),
    Mutation(
        id="FV1-04",
        stage="FV1",
        category="state",
        file="djot.el",
        symbol="djot--try-block-attrs-src",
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
    ),
    Mutation(
        id="FV1-05",
        stage="FV1",
        category="state",
        file="djot.el",
        symbol="djot--try-block-attrs-src",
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
    ),
    Mutation(
        id="FV1-06",
        stage="FV1",
        category="cost",
        file="djot.el",
        symbol="djot--next-attr-line",
        summary="Disable attr-misses lookup while keeping output identical",
        before="(hit (and key (gethash key misses)))",
        after="(hit (progn key misses nil))",
        suites=("test/djot-fv-attrs.el", "test/djot-fv-cost.el"),
        selector=r"^djot-fv-\(attr\|cost-attr\)",
    ),
    # ---- FV2: Inline cursor reuse and opener stack invariants ----
    Mutation(
        id="FV2-01",
        stage="FV2",
        category="cost",
        file="djot.el",
        symbol="djot--push-inlines",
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
    ),
    Mutation(
        id="FV2-02",
        stage="FV2",
        category="state",
        file="djot.el",
        symbol="djot--push-inlines",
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
    ),
    Mutation(
        id="FV2-03",
        stage="FV2",
        category="correctness",
        file="djot.el",
        symbol="djot--pop-through",
        summary="Restore demoted bracket head unconditionally (historic FV2 bug)",
        before=(
            "        (when (eq (aref heads key) stack)\n"
            "          (aset heads key (djot--opener-prev stack)))"
        ),
        after="        (aset heads key (djot--opener-prev stack))",
        suites=("test/djot-fv-stack.el",),
        selector="^djot-fv-stack",
    ),
    Mutation(
        id="FV2-04",
        stage="FV2",
        category="state",
        file="djot.el",
        symbol="djot--pair-delimiter",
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
    ),
    Mutation(
        id="FV2-05",
        stage="FV2",
        category="state",
        file="djot.el",
        symbol="djot--pair-close-paren",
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
    ),
    Mutation(
        id="FV2-06",
        stage="FV2",
        category="correctness",
        file="djot.el",
        symbol="djot--pair-delimiter",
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
    ),
    Mutation(
        id="FV2-07",
        stage="FV2",
        category="cost",
        file="djot.el",
        symbol="djot--pair-delimiter",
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
    ),
    Mutation(
        id="FV2-08",
        stage="FV2",
        category="cost",
        file="djot.el",
        symbol="djot--inline-has-rbracket-p",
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
    ),
    # ---- FV3: Multibyte text, normalization and slice maps ----
    Mutation(
        id="FV3-01",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--chars-slice",
        summary="Drop multibyte tag when slicing a raw eight-bit character vector",
        before="(if (vectorp part) (concat (make-string 0 0 t) part) part))))",
        after="(if (vectorp part) (concat part) part))))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-",
    ),
    Mutation(
        id="FV3-02",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--join-lines",
        summary="Strip literal CR in folded quoted attribute mode",
        before="(if (or (= ch ?\\n) (and (not fold) (= ch ?\\r)))",
        after="(if (or (= ch ?\\n) (= ch ?\\r))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-joins$",
    ),
    Mutation(
        id="FV3-03",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--normalize-ref",
        summary="Skip whitespace folding on long multibyte bounded slices",
        before=(
            "              (or (not end) (= end (length str)) (/= (aref str end) ?\\])\n"
            "                  (< (string-match-p \"[]\\t\\n\\r]\\\\|  \" str start) limit)))))"
        ),
        after="              nil)))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-refs$",
    ),
    Mutation(
        id="FV3-04",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--slice-map-pos",
        summary="Use strict < instead of <= in binary search for exclusive end",
        before="(if (<= pos (djot--sseg-lend (aref smap mid)))",
        after="(if (< pos (djot--sseg-lend (aref smap mid)))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-smaps$",
    ),
    Mutation(
        id="FV3-05",
        stage="FV3",
        category="correctness",
        file="djot.el",
        symbol="djot--split-table-cells",
        summary="Advance by 1 instead of 2 past non-pipe backslash escape in table",
        before="         (t (setq i (+ hit 2))))))",
        after="         (t (setq i (+ hit 1))))))",
        suites=("test/djot-fv-text.el",),
        selector="^djot-fv-text-smaps$",
    ),
    # ---- FV4: Deferred-offset interval index algebra ----
    Mutation(
        id="FV4-01",
        stage="FV4",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-shift",
        summary="Omit beg adjustment when shifting pivots strictly after slot",
        before=(
            "              (setf (djot--node-beg entry) (+ delta (djot--node-beg entry)))\n"
            "              (setq hi mid))))))))"
        ),
        after="              (setq hi mid))))))))",
        suites=("test/djot-fv-index.el",),
        selector="^djot-fv-index-",
    ),
    Mutation(
        id="FV4-02",
        stage="FV4",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-overwrite",
        summary="Zero out pivot shift instead of preserving old shift on overwrite",
        before="(setf (djot--node-shift entry) (djot--node-shift old))",
        after="(setf (djot--node-shift entry) 0)",
        suites=("test/djot-fv-index.el",),
        selector="^djot-fv-index-",
    ),
    Mutation(
        id="FV4-03",
        stage="FV4",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-resize",
        summary="Drop suffix delta when resizing interval index",
        before="(offset (+ (aref offsets i) (if after delta 0)))",
        after="(offset (progn delta (aref offsets i)))",
        suites=("test/djot-fv-index.el",),
        selector="^djot-fv-index-",
    ),
    Mutation(
        id="FV4-04",
        stage="FV4",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-resize",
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
    ),
    Mutation(
        id="FV4-05",
        stage="FV4",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-resize",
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
    ),
    Mutation(
        id="FV4-06",
        stage="FV4",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-shift",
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
    ),
    Mutation(
        id="FV4-07",
        stage="FV4",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-shift",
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
    ),
    # ---- FV5: Edit histories, snapshots, undo/redo and interrupts ----
    Mutation(
        id="FV5-01",
        stage="FV5",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-after",
        summary="Invalidate entire incremental cache on every local edit",
        before="(djot--edit-after-local cache pending beg end delta tick))",
        after=(
            "(djot--edit-after-invalidate\n"
            "           cache beg end old-length delta tick nil nil))"
        ),
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-local-rules$",
    ),
    Mutation(
        id="FV5-02",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-trim-tail",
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
    ),
    Mutation(
        id="FV5-03",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-publish-ranges",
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
    ),
    Mutation(
        id="FV5-04",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-publish-ranges",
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
    ),
    Mutation(
        id="FV5-05",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-publish-ranges",
        summary="Forget to mark refs as stale-links after local heading edit",
        before=(
            "    (when (and heading-hit (null (djot--cache-refs cache)))\n"
            "      (setf (djot--cache-refs cache) 'stale-links))"
        ),
        after="    (ignore heading-hit)",
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-local-rules$",
    ),
    Mutation(
        id="FV5-06",
        stage="FV5",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-code-slices",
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
    ),
    Mutation(
        id="FV5-07",
        stage="FV5",
        category="state",
        file="djot-incremental.el",
        symbol="djot--edit-after-local",
        summary="Forget to shift per-item sub-index on list-item edit",
        before=(
            "      (when (and items (not (zerop delta)))\n"
            "        (djot--edit-shift items item-slot delta)))"
        ),
        after="      (ignore items item-slot))",
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-",
    ),
    Mutation(
        id="FV5-08",
        stage="FV5",
        category="correctness",
        file="djot-incremental.el",
        symbol="djot--edit-heading-id-change",
        summary="Disable heading suffix collision guard djot--edit-heading-suffix-used-p",
        before="             (not (djot--edit-heading-suffix-used-p cur-id used-ids))",
        after="             t",
        suites=("test/djot-fv-edits.el",),
        selector="^djot-fv-edits-",
    ),
    # ---- FV6: Event consumption, Pull handoff and HTML rendering ----
    Mutation(
        id="FV6-01",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--render-html-string",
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
    ),
    Mutation(
        id="FV6-02",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--html-fold-attrs",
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
    ),
    Mutation(
        id="FV6-03",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--push-image",
        summary="Corrupt nested image alt text collection inside djot--push-image",
        before="        ('start (when (eq (cadr event) 'image) (setq depth (1+ depth))))",
        after="        ('start (when (eq (cadr event) 'image) (setq depth (1+ depth)) (push \"X\" pieces)))",
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-literal-fragments$",
    ),
    Mutation(
        id="FV6-04",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--html-consider-title",
        summary="Disable automatic page title extraction from headings",
        before="  (when (and (not (car titles)) (or (= level 1) (not (cdr titles))))",
        after="  (when (and nil (not (car titles)) (or (= level 1) (not (cdr titles))))",
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-page-title$",
    ),
    Mutation(
        id="FV6-05",
        stage="FV6",
        category="state",
        file="djot-html.el",
        symbol="djot--html-resume",
        summary="Omit div from tight-stack recovery on Pull-to-HTML handoff",
        before="             ((or 'blockquote 'div) (push nil tight))",
        after="             ('blockquote (push nil tight))",
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-pull-handoff$",
    ),
    Mutation(
        id="FV6-06",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--html-ends-newline-p",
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
    ),
    Mutation(
        id="FV6-07",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--html-attrs",
        summary="Drop generated class when user attributes contain uppercase names",
        before=(
            "     (tail (djot--html-fold-attrs\n"
            "            (if class (cons (cons \"class\" class) attrs) attrs)))"
        ),
        after="     (tail (djot--html-fold-attrs attrs))",
        suites=("test/djot-fv-events.el",),
        selector="^djot-fv-events-",
    ),
    Mutation(
        id="FV6-EQ1",
        stage="FV6",
        category="correctness",
        file="djot-html.el",
        symbol="djot--push-heading-open",
        summary="Format level-6 heading dynamically instead of prebuilt <h6> string",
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
        expected_status=STATUS_EQUIVALENT,
        rationale=(
            "Level 6 falls through to (format \"<h%d\" 6) + \">\", yielding "
            "identical HTML; only changes string constant reuse for <h6>."
        ),
    ),
    # ---- FV7: Output-preserving performance & resource regressions ----
    Mutation(
        id="FV7-01",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--inline-read-delimiter",
        summary="Bypass plain delimiter shortcut so simple text always builds pairs",
        before=(
            "         (plain (and can-open (not (djot--istate-pairs st))\n"
            "                     (djot--plain-delimiter-close str next len c)))"
        ),
        after="         (plain nil)",
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-inline-work$",
    ),
    Mutation(
        id="FV7-02",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--pair-autolink",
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
    ),
    Mutation(
        id="FV7-03",
        stage="FV7",
        category="cost",
        file="djot.el",
        symbol="djot--pass1-merge-notes",
        summary="Duplicate observer-visible footnote table transfers quadratically",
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
    ),
    Mutation(
        id="FV7-04",
        stage="FV7",
        category="cost",
        file="djot-html.el",
        symbol="djot--render-html-string",
        summary="Off-by-one (> instead of >=) on HTML output flush threshold",
        before="      (when (and (>= chunk-n djot--html-flush-threshold)",
        after="      (when (and (> chunk-n djot--html-flush-threshold)",
        suites=("test/djot-fv-cost.el", "test/djot-fv-events.el"),
        selector=r"^djot-fv-\(cost-stream\|events-flush\)",
    ),
    Mutation(
        id="FV7-05",
        stage="FV7",
        category="cost",
        file="djot-incremental.el",
        symbol="djot--edit-locate",
        summary="Add a full linear read-only scan before binary search in locate",
        before="(let ((lo 0) (hi (length index)) (shift 0) selected)",
        after=(
            "(let ((lo 0) (hi (length index)) (shift 0) (acc 0) selected)\n"
            "    (dotimes (k hi) (setq acc (+ acc (djot--node-end (aref index k)))))\n"
            "    (ignore acc)"
        ),
        suites=("test/djot-fv-cost.el",),
        selector="^djot-fv-cost-index-ops$",
    ),
    # ---- LEAN: Proof soundness mutations across all three Lean files ----
    Mutation(
        id="LEAN-01",
        stage="LEAN",
        category="lean",
        file="test/lean/AttrCache.lean",
        symbol="tighter",
        summary="Invert fence threshold monotonicity direction in AttrCache.lean",
        before="  | some m, some old => decide (m ≤ old)",
        after="  | some m, some old => decide (old ≤ m)",
        kind="lean",
    ),
    Mutation(
        id="LEAN-02",
        stage="LEAN",
        category="lean",
        file="test/lean/AttrCache.lean",
        symbol="blocks",
        summary="Make blocks always return false in AttrCache.lean",
        before="  | some m, some w => decide (m ≤ w)",
        after="  | some _, some _ => false",
        kind="lean",
    ),
    Mutation(
        id="LEAN-03",
        stage="LEAN",
        category="lean",
        file="test/lean/Inline.lean",
        symbol="guardedRestore",
        summary="Remove head identity guard in Inline.lean guardedRestore",
        before="  if heads f.key = some f.id then put heads f.key f.prev else heads",
        after="  put heads f.key f.prev",
        kind="lean",
    ),
    Mutation(
        id="LEAN-04",
        stage="LEAN",
        category="lean",
        file="test/lean/Inline.lean",
        symbol="replay",
        summary="Re-search when cached hit equals i (<= instead of <) in Inline.lean",
        before="    let p := if hit < i then search trigger n i else (hit, 0)",
        after="    let p := if hit ≤ i then search trigger n i else (hit, 0)",
        kind="lean",
    ),
    Mutation(
        id="LEAN-05",
        stage="LEAN",
        category="lean",
        file="test/lean/IntervalIndex.lean",
        symbol="trimEnd",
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
    ),
    Mutation(
        id="LEAN-06",
        stage="LEAN",
        category="lean",
        file="test/lean/IntervalIndex.lean",
        symbol="locateLoopSteps",
        summary="Double step count per binary descent in locateLoopSteps",
        before="      locateLoopSteps nodes key bySlot lo mid shift + 1",
        after="      locateLoopSteps nodes key bySlot lo mid shift + 2",
        kind="lean",
    ),
)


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


def classify_elisp_outcome(
    exit_code: int | None,
    stdout: str,
    stderr: str,
    timed_out: bool,
    compile_ok: bool,
    bytecode_changed: bool | None,
    expected_status: str = STATUS_KILLED,
) -> tuple[str, list[str], str]:
    """Strictly classify an Elisp mutation test outcome."""
    if timed_out:
        return STATUS_TIMEOUT, [], "test execution timed out"
    if not compile_ok:
        return STATUS_INVALID, [], "strict byte-compilation failed"
    if bytecode_changed is False:
        return STATUS_INVALID, [], "compiled bytecode identical to baseline"

    combined = f"{stdout}\n{stderr}"
    ran_match = ERT_RAN_RE.search(combined)
    if not ran_match:
        return (
            STATUS_INVALID if exit_code else STATUS_INFRA,
            [],
            "ERT summary missing (load/syntax error or harness failure)",
        )
    total, expected, unexpected = (int(ran_match.group(i)) for i in (1, 2, 3))
    if total == 0:
        return STATUS_INFRA, [], "ERT selector matched 0 tests"

    failed = ERT_FAILED_RE.findall(combined)
    if unexpected > 0 and exit_code not in (0, None):
        return (
            STATUS_KILLED,
            failed,
            f"Ran {total}, unexpected {unexpected}",
        )
    if unexpected == 0 and expected == total and exit_code == 0:
        if expected_status == STATUS_EQUIVALENT:
            return STATUS_EQUIVALENT, [], f"Ran {total}, all passed (analyzed equivalent)"
        if expected_status == STATUS_UNREACHED:
            return STATUS_UNREACHED, [], f"Ran {total}, target path unreached"
        return STATUS_SURVIVED, [], f"Ran {total}, all passed"
    return (
        STATUS_INFRA,
        failed,
        f"inconsistent ERT outcome exit={exit_code} total={total} unexpected={unexpected}",
    )


def classify_lean_outcome(
    exit_code: int | None,
    stdout: str,
    stderr: str,
    timed_out: bool,
    expected_status: str = STATUS_KILLED,
) -> tuple[str, str]:
    """Strictly classify a Lean 4 mutation outcome."""
    if timed_out:
        return STATUS_TIMEOUT, "Lean check timed out"
    combined = f"{stdout}\n{stderr}"
    if exit_code == 0:
        if expected_status == STATUS_EQUIVALENT:
            return STATUS_EQUIVALENT, "Lean accepted (analyzed equivalent)"
        return STATUS_SURVIVED, "Lean accepted mutated file with -DwarningAsError=true"
    if LEAN_SYNTAX_RE.search(combined):
        return STATUS_INVALID, "Lean syntax or unknown-identifier error"
    for line in combined.splitlines():
        if "error:" in line:
            return STATUS_KILLED, line.strip()
    return STATUS_KILLED, f"Lean rejected proof (exit {exit_code})"


def find_lean(explicit: str | None = None) -> str | None:
    """Locate Lean 4 executable via explicit arg, LEAN env, PATH, or local tool."""
    candidates: list[str] = []
    if explicit:
        candidates.append(explicit)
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


def _file_sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _copy_elisp_workspace(root: Path, dest: Path) -> None:
    """Copy minimal core modules, FV tests, and guide fixtures for isolation."""
    (dest / "test").mkdir(parents=True, exist_ok=True)
    for rel in CORE_EL + FV_TESTS_EL:
        src = root / rel
        if src.is_file():
            shutil.copy2(src, dest / rel)
    # Copy guide docs if needed by optional full checks.
    doc_src = root / "spec/djot/doc"
    if doc_src.is_dir():
        shutil.copytree(doc_src, dest / "spec/djot/doc")


def _elisp_escape(s: str) -> str:
    return s.replace("\\", "\\\\").replace('"', '\\"')


def _byte_compile(
    emacs: str, cwd: Path, rel_files: list[str], timeout: int
) -> tuple[bool, str]:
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
    except subprocess.TimeoutExpired:
        return False, "byte-compile timeout"
    return proc.returncode == 0, (proc.stdout + "\n" + proc.stderr).strip()


def _run_ert(
    emacs: str,
    cwd: Path,
    suites: tuple[str, ...],
    selector: str,
    mode: str,
    timeout: int,
) -> tuple[int | None, str, str, bool]:
    ext = ".elc" if mode == "elc" else ".el"
    base_loads = [
        "djot",
        "djot-html",
        "djot-incremental",
        "test/djot-fv",
    ]
    load_paths = [str(cwd / f"{name}{ext}") for name in base_loads]
    for suite in suites:
        stem = suite[:-3] if suite.endswith(".el") else suite
        path = str(cwd / f"{stem}{ext}")
        if path not in load_paths:
            load_paths.append(path)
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
    cmd.extend(["--eval", f'(ert-run-tests-batch-and-exit "{_elisp_escape(selector)}")'])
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
        return proc.returncode, proc.stdout, proc.stderr, False
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout.decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        err = exc.stderr.decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
        return None, out, err, True


def run_elisp_mutations(
    root: Path,
    emacs: str,
    mutations: list[Mutation],
    modes: tuple[str, ...],
    timeout: int,
    skip_baseline: bool = False,
) -> tuple[list[MutationResult], str | None]:
    """Run Elisp mutations in isolated temp copies with baseline verification."""
    results: list[MutationResult] = []
    if not mutations:
        return results, None

    with tempfile.TemporaryDirectory(prefix="djot-fv8-base-") as base_tmp:
        base_dir = Path(base_tmp)
        _copy_elisp_workspace(root, base_dir)

        need_elc = "elc" in modes
        base_hashes: dict[str, str] = {}
        if need_elc:
            compile_list = list(CORE_EL[:3]) + list(FV_TESTS_EL)
            ok, log = _byte_compile(emacs, base_dir, compile_list, timeout)
            if not ok:
                return [], f"Baseline strict byte-compile failed: {log[:400]}"
            for rel in CORE_EL[:3]:
                base_hashes[rel] = _file_sha256(base_dir / (rel + "c"))

        if not skip_baseline:
            # Verify every referenced suite/selector passes on clean baseline.
            seen_checks: set[tuple[tuple[str, ...], str, str]] = set()
            for m in mutations:
                for mode in modes:
                    key = (m.suites, m.selector, mode)
                    if key in seen_checks:
                        continue
                    seen_checks.add(key)
                    rc, out, err, to = _run_ert(
                        emacs, base_dir, m.suites, m.selector, mode, timeout
                    )
                    if to or rc != 0:
                        return (
                            [],
                            f"Baseline failed ({mode}, {m.selector}): "
                            f"rc={rc} out={(out + err)[-300:]}",
                        )
                    ran = ERT_RAN_RE.search(out + "\n" + err)
                    if not ran or int(ran.group(1)) == 0:
                        return [], f"Baseline ran 0 tests for {m.selector}"

        for m in mutations:
            for mode in modes:
                t0 = time.monotonic()
                repro = (
                    f"python -B test/fv_mutations.py --id {m.id} --mode {mode}"
                )
                with tempfile.TemporaryDirectory(prefix=f"djot-fv8-{m.id}-") as mtmp:
                    mdir = Path(mtmp)
                    shutil.copytree(base_dir, mdir, dirs_exist_ok=True)
                    target = mdir / m.file
                    if not target.is_file():
                        results.append(
                            MutationResult(
                                m.id, m.stage, m.category, m.kind, mode,
                                m.file, m.symbol, m.summary, STATUS_INVALID,
                                None, time.monotonic() - t0, [],
                                f"target file missing: {m.file}", repro,
                            )
                        )
                        continue
                    orig_text = target.read_text(encoding="utf-8")
                    patched, err_msg = apply_unique_patch(orig_text, m.before, m.after)
                    if patched is None:
                        results.append(
                            MutationResult(
                                m.id, m.stage, m.category, m.kind, mode,
                                m.file, m.symbol, m.summary, STATUS_INVALID,
                                None, time.monotonic() - t0, [], err_msg, repro,
                            )
                        )
                        continue
                    target.write_text(patched, encoding="utf-8", newline="\n")

                    compile_ok = True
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
                        compile_ok, clog = _byte_compile(
                            emacs, mdir, to_compile, timeout
                        )
                        if not compile_ok:
                            results.append(
                                MutationResult(
                                    m.id, m.stage, m.category, m.kind, mode,
                                    m.file, m.symbol, m.summary, STATUS_INVALID,
                                    None, time.monotonic() - t0, [],
                                    f"strict byte-compile failed: {clog[:240]}",
                                    repro,
                                )
                            )
                            continue
                        new_hash = _file_sha256(mdir / (m.file + "c"))
                        bytecode_changed = new_hash != base_hashes.get(m.file)

                    rc, out, err, timed_out = _run_ert(
                        emacs, mdir, m.suites, m.selector, mode, timeout
                    )
                    status, failed, detail = classify_elisp_outcome(
                        rc, out, err, timed_out, compile_ok, bytecode_changed,
                        m.expected_status,
                    )
                    results.append(
                        MutationResult(
                            m.id, m.stage, m.category, m.kind, mode,
                            m.file, m.symbol, m.summary, status, rc,
                            round(time.monotonic() - t0, 3), failed, detail, repro,
                        )
                    )
    return results, None


def run_lean_mutations(
    root: Path,
    lean_exe: str,
    mutations: list[Mutation],
    timeout: int,
    skip_baseline: bool = False,
) -> tuple[list[MutationResult], str | None]:
    """Run Lean 4 mutations in isolated temp copies with baseline check."""
    results: list[MutationResult] = []
    if not mutations:
        return results, None

    if not skip_baseline:
        for rel in sorted({m.file for m in mutations}):
            p = subprocess.run(
                [lean_exe, "-DwarningAsError=true", str(root / rel)],
                cwd=root / "test/lean",
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=timeout,
            )
            if p.returncode != 0:
                return [], f"Lean baseline failed for {rel}: {(p.stdout + p.stderr)[:300]}"

    for m in mutations:
        t0 = time.monotonic()
        repro = f"python -B test/fv_mutations.py --id {m.id} --lean-only"
        src_path = root / m.file
        if not src_path.is_file():
            results.append(
                MutationResult(
                    m.id, m.stage, m.category, m.kind, "lean",
                    m.file, m.symbol, m.summary, STATUS_INVALID,
                    None, round(time.monotonic() - t0, 3), [],
                    f"missing Lean file {m.file}", repro,
                )
            )
            continue
        orig = src_path.read_text(encoding="utf-8")
        patched, err_msg = apply_unique_patch(orig, m.before, m.after)
        if patched is None:
            results.append(
                MutationResult(
                    m.id, m.stage, m.category, m.kind, "lean",
                    m.file, m.symbol, m.summary, STATUS_INVALID,
                    None, round(time.monotonic() - t0, 3), [], err_msg, repro,
                )
            )
            continue
        with tempfile.TemporaryDirectory(prefix=f"djot-lean-{m.id}-") as ltmp:
            tmp_file = Path(ltmp) / Path(m.file).name
            tmp_file.write_text(patched, encoding="utf-8", newline="\n")
            try:
                proc = subprocess.run(
                    [lean_exe, "-DwarningAsError=true", str(tmp_file)],
                    cwd=ltmp,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=timeout,
                )
                status, detail = classify_lean_outcome(
                    proc.returncode, proc.stdout, proc.stderr, False,
                    m.expected_status,
                )
                rc: int | None = proc.returncode
            except subprocess.TimeoutExpired:
                status, detail = classify_lean_outcome(
                    None, "", "", True, m.expected_status
                )
                rc = None
        results.append(
            MutationResult(
                m.id, m.stage, m.category, m.kind, "lean",
                m.file, m.symbol, m.summary, status, rc,
                round(time.monotonic() - t0, 3), [], detail, repro,
            )
        )
    return results, None


def filter_mutations(
    mutations: tuple[Mutation, ...],
    ids: list[str] | None = None,
    stages: list[str] | None = None,
    categories: list[str] | None = None,
    include_lean: bool = False,
    lean_only: bool = False,
) -> list[Mutation]:
    """Select mutations matching CLI criteria."""
    id_set = {x.strip().upper() for item in (ids or []) for x in item.split(",") if x.strip()}
    stage_set = {x.strip().upper() for item in (stages or []) for x in item.split(",") if x.strip()}
    cat_set = {x.strip().lower() for item in (categories or []) for x in item.split(",") if x.strip()}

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
    return selected


def format_summary(results: list[MutationResult]) -> str:
    """Format a compact human-readable table and counts summary."""
    counts = Counter(r.status for r in results)
    lines = [
        f"{'ID':8s} {'Stage':5s} {'Mode':4s} {'Status':12s} {'Time':6s} Summary / Detail",
        "-" * 78,
    ]
    for r in results:
        extra = f" [{', '.join(r.failed_tests[:2])}]" if r.failed_tests else ""
        lines.append(
            f"{r.id:8s} {r.stage:5s} {r.mode:4s} {r.status:12s} "
            f"{r.duration_sec:5.2f}s {r.summary}{extra}"
        )
        if r.status not in (STATUS_KILLED, STATUS_EQUIVALENT):
            lines.append(f"         detail: {r.detail}")
    lines.append("-" * 78)
    parts = [f"{st}={counts[st]}" for st in ALL_STATUSES if counts[st]]
    lines.append(f"Total={len(results)}  " + "  ".join(parts))
    return "\n".join(lines)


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
    parser.add_argument("--timeout", type=int, default=60, help="per-mutant timeout (s)")
    parser.add_argument("--skip-baseline", action="store_true", help="skip clean baseline check")
    parser.add_argument("--json", type=Path, help="write machine-readable JSON report")
    parser.add_argument("--list", action="store_true", help="list registered mutations and exit")
    args = parser.parse_args(argv)

    if args.list:
        for m in MUTATIONS:
            print(f"{m.id:8s} {m.stage:5s} {m.category:11s} {m.file:20s} {m.symbol}: {m.summary}")
        print(f"Total registered mutations: {len(MUTATIONS)}")
        return 0

    selected = filter_mutations(
        MUTATIONS,
        ids=args.id,
        stages=args.stage,
        categories=args.category,
        include_lean=args.include_lean,
        lean_only=args.lean_only,
    )
    if not selected:
        print("No mutations matched the given filters.", file=sys.stderr)
        return 2

    elisp_muts = [m for m in selected if m.kind == "elisp"]
    lean_muts = [m for m in selected if m.kind == "lean"]
    modes = ("el", "elc") if args.mode == "both" else (args.mode,)

    all_results: list[MutationResult] = []
    if elisp_muts:
        emacs = corpus_check.find_emacs(args.emacs)
        res, err = run_elisp_mutations(
            ROOT, emacs, elisp_muts, modes, args.timeout, args.skip_baseline
        )
        if err:
            print(f"{STATUS_INFRA}: {err}", file=sys.stderr)
            return 2
        all_results.extend(res)

    if lean_muts:
        lean_exe = find_lean(args.lean)
        if not lean_exe:
            print(f"{STATUS_INFRA}: Lean executable not found (pass --lean)", file=sys.stderr)
            return 2
        res, err = run_lean_mutations(
            ROOT, lean_exe, lean_muts, args.timeout, args.skip_baseline
        )
        if err:
            print(f"{STATUS_INFRA}: {err}", file=sys.stderr)
            return 2
        all_results.extend(res)

    print(format_summary(all_results))
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "total": len(all_results),
            "counts": dict(Counter(r.status for r in all_results)),
            "results": [asdict(r) for r in all_results],
        }
        args.json.write_text(
            json.dumps(payload, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
            newline="\n",
        )

    bad = [
        r for r in all_results
        if r.status not in (STATUS_KILLED, STATUS_EQUIVALENT)
    ]
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
