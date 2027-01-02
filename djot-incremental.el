;;; djot-incremental.el --- Djot buffer snapshots -*- lexical-binding: t; -*-

;; Copyright (C) 2026-2027 include-yy <yy@egh0bww1.com>

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Enable `djot-incremental-mode' in a source buffer and call
;; `djot-buffer-events' to obtain a read-only snapshot in document order.
;; The single-pass block parser establishes native character boundaries.
;; Change hooks record edits in a single buffer-local cache struct, and
;; the next request reparses only affected paragraphs, tables, headings
;; or fenced code bodies.  Structural and document-wide changes rebuild
;; the index.  The same block index also backs buffer-level source path
;; and section heading queries.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot)

;;;; Data structures and buffer cache

;; Shared [beg end shift] prefix for deferred-offset range and block indexes.

(cl-defstruct (djot--node (:type vector) (:constructor nil) (:copier nil))
  "Deferred-offset range/block prefix [BEG END SHIFT]."
  beg end shift)

(cl-defstruct (djot--heading-state
               (:type vector) (:copier nil)
               (:constructor djot--make-heading-state
                (level indent explicit-p id)))
  "Single-line heading reparse state [LEVEL INDENT EXPLICIT-P ID].
ID is updated in place during `djot--edit-publish-ranges' when a unique
auto-generated section ID changes."
  level indent explicit-p id)

(cl-defstruct (djot--rule (:type vector) (:copier nil)
                          (:constructor djot--make-rule
                           (kind &optional slot extra single)))
  "Reparse metadata for an editable range.
KIND is `paragraph', `attributed', `table', `code', `heading',
`definition', `item', or `quote'.  SLOT is the container item index, if
any.  EXTRA stores fence data for `code', a layout signature for `table',
a `djot--heading-state' (whose ID field may update on publish) for
`heading', or marker width for `item'.  SINGLE marks a single-line list
item paragraph.  Ordinary paragraphs share a rule by identity only when
the intervening source cannot hide a dependency, such as a discarded
block ID."
  kind slot extra single)

(cl-defstruct (djot--range (:type vector) (:include djot--node) (:copier nil)
                           (:constructor djot--make-range
                            (beg end shift chunk rule dirty)))
  "Independently editable range [BEG END SHIFT CHUNK RULE DIRTY].
All non-`code' ranges exclude their trailing newline; `code' ranges end
at the closing fence's line start.  During container splitting, CHUNK
holds (BEFORE . LAST) event list tails; before publication,
`djot--edit-partition' replaces these bounds with the zero-based slot in
the cache's chunk vector."
  chunk rule dirty)

(cl-defstruct (djot--block (:type vector) (:include djot--node) (:copier nil)
                           (:constructor djot--make-block
                            (beg end shift type &optional items)))
  "Top-level block index entry [BEG END SHIFT TYPE ITEMS].
When ITEMS is non-nil, it is a vector of `djot--block' entries storing
0-based coordinates relative to the parent block's start, with TYPE
fixed to `list' so per-item source indexing matches a single-item parse."
  type items)

(cl-defstruct (djot--damage (:type vector) (:copier nil)
                            (:constructor djot--make-damage
                             (tick beg end shift)))
  "Pending font-lock damage interval [TICK BEG END SHIFT].
`djot--edit-before' clears TICK to nil as a pairing handshake; if
`djot--edit-note-change' still sees a non-nil TICK, a hook was missed
and damage is discarded."
  tick beg end shift)

(cl-defstruct (djot--span (:type vector) (:copier nil)
                          (:constructor djot--make-span
                           (tick beg end delta)))
  "Coalesced outer edit span [TICK BEG END DELTA]."
  tick beg end delta)

(cl-defstruct (djot--edit-pending
               (:type vector) (:copier nil)
               (:constructor djot--make-edit-pending
                (slot block-slot beg size total &optional extra)))
  "Pre-edit hook snapshot [SLOT BLOCK-SLOT BEG SIZE TOTAL EXTRA]."
  slot block-slot beg size total extra)

(cl-defstruct (djot--srow (:type vector) (:copier nil)
                          (:constructor djot--make-srow
                           (beg end type open-end close-beg parent)))
  "Source-index tree row [BEG END TYPE OPEN-END CLOSE-BEG PARENT]."
  beg end type open-end close-beg parent)

(cl-defstruct (djot--prose-parts (:type vector) (:copier nil)
                                 (:constructor djot--make-prose-parts
                                  (events ranges blocks)))
  "Reparsed prose replacement parts [EVENTS RANGES BLOCKS]."
  events ranges blocks)

(cl-defstruct (djot--prose-patch
               (:type vector) (:copier nil)
               (:constructor djot--make-prose-patch
                (slot block-slot c0 delta events ranges blocks)))
  "In-place prose overwrite plan for SLOT/BLOCK-SLOT at C0."
  slot block-slot c0 delta events ranges blocks)

(cl-defstruct (djot--prose-change
               (:type vector) (:copier nil)
               (:constructor djot--make-prose-change
                (chunks index blocks paths hmeta beg limit patch)))
  "Staged prose replacement [CHUNKS INDEX BLOCKS PATHS HMETA BEG LIMIT PATCH]."
  chunks index blocks paths hmeta beg limit patch)

(cl-defstruct (djot--cache (:type vector) (:copier nil)
                           (:constructor djot--make-cache))
  "Per-buffer incremental parse and source-index cache.
OWNER is the owning buffer, TICK the validated `buffer-chars-modified-tick',
and CONTEXT the `djot--ctx' from the last full build.
CHUNKS is a vector of immutable event lists in document order, followed
by TAIL (closing sections and footnote bodies).  INDEX and BLOCKS are
sorted vectors whose entries begin with [beg end shift], where SHIFT
applies to the right half of a binary search below that pivot.
PATHS maps `djot--block' identity (`eq') to cached source trees.
HMETA maps heading `djot--block' identity (`eq') to [level rel-pos title].
DIRTY lists dirty `INDEX' slot numbers, PENDING holds the active
pre-change hook snapshot, and SPAN coalesces cross-range prose edits.
DAMAGE is [tick beg end shift] in post-edit coordinates, tracking length
changes not yet applied to the old block index.
REFS is three-state: nil (no `][' seen), `stale-links' (a local heading
edit may have changed heading link aliases while no `][' existed), or t
(`][' exists so local heading edits must rebuild).
HEADINGS caches a vector of [level pos title end] records for the
current snapshot, cleared alongside RESULT on edits.
DEF-GEN counts local heading updates so downstream definition caches
refresh without requiring a full rebuild."
  owner tick context blocks index chunks tail result paths hmeta
  dirty pending span damage refs headings def-gen)

(defvar-local djot--edit-cache nil
  "Active `djot--cache' for this buffer, or nil until first build.")

(defsubst djot--edit-live-cache ()
  "Return the buffer's cache when owned by the current buffer."
  (let ((c djot--edit-cache))
    (and c (eq (djot--cache-owner c) (current-buffer)) c)))

;;;; Line boundaries and deferred-offset interval index
;; Note: `djot--buf-*' helpers move point; callers save excursion.

(defsubst djot--str-line-beg (src pos)
  "Return the 0-based line start in SRC containing POS."
  (while (and (> pos 0) (/= (aref src (1- pos)) ?\n))
    (setq pos (1- pos)))
  pos)

(defsubst djot--str-line-after (src pos slen)
  "Return the 0-based offset after the line containing POS in SRC of SLEN."
  (let ((nl (string-search "\n" src pos)))
    (if nl (1+ nl) slen)))

(defsubst djot--str-ir-line-after (src beg end slen)
  "Return 0-based offset after the line ending [BEG, END) in SRC of SLEN."
  (djot--str-line-after src (max beg (1- end)) slen))

(defsubst djot--buf-trim-cr (beg end)
  "Return END minus 1 if BEG..END ends with CR, else END."
  (if (and (> end beg) (eq (char-before end) ?\r)) (1- end) end))

(defsubst djot--buf-trim-lf (beg end)
  "Return END minus 1 if BEG..END ends with LF, else END."
  (if (and (> end beg) (eq (char-before end) ?\n)) (1- end) end))

(defsubst djot--buf-include-lf (end)
  "Return END plus 1 if an LF immediately follows END, else END."
  (if (eq (char-after end) ?\n) (1+ end) end))

(defsubst djot--buf-line-beg (pos)
  "Return the line-start buffer position containing POS."
  (goto-char pos)
  (line-beginning-position))

(defsubst djot--buf-line-after (pos)
  "Return the buffer position after the line containing POS."
  (goto-char pos)
  (let ((eol (line-end-position)))
    (if (< eol (point-max)) (1+ eol) eol)))

(defsubst djot--buf-ir-line-after (beg end)
  "Return buffer position after the line ending 0-based range [BEG, END)."
  (djot--buf-line-after (1+ (max beg (1- end)))))

(defun djot--edit-locate (index key &optional by-slot)
  "Return (SLOT . SHIFT) for KEY in INDEX, or nil if past the last entry.
Find the first entry ending at or after KEY.  With BY-SLOT, KEY is an
entry number, used to recover a dirty range after other edits.
Add SHIFT to both stored bounds to get current buffer positions."
  (let ((lo 0) (hi (length index)) (shift 0) selected)
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2))
             (entry (aref index mid))
             (pivot (if by-slot mid (+ shift (djot--node-end entry)))))
        (if (<= key pivot)
            ;; Further descent to the left can accumulate shifts that
            ;; are already included in this candidate's stored bounds.
            (setq hi mid selected shift)
          (setq lo (1+ mid)
                shift (+ shift (djot--node-shift entry))))))
    (when selected (cons lo selected))))

(defsubst djot--edit-slot-offset (index slot)
  "Return the cumulative deferred shift for SLOT in INDEX."
  (cdr (djot--edit-locate index slot t)))

(defun djot--edit-shift (index slot delta)
  "Resize SLOT by DELTA and shift every later interval in INDEX.
Use the same binary partitions as `djot--edit-locate'.  At each pivot
at or after SLOT, move its end and defer the entire right subtree.
Only pivots strictly after SLOT need their start moved as well."
  (let ((lo 0) (hi (length index)))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (< mid slot)
            (setq lo (1+ mid))
          (let ((entry (aref index mid)))
            (setf (djot--node-end entry) (+ delta (djot--node-end entry))
                  (djot--node-shift entry) (+ delta (djot--node-shift entry)))
            (if (= mid slot)
                (setq hi lo)
              (setf (djot--node-beg entry) (+ delta (djot--node-beg entry)))
              (setq hi mid))))))))

(defun djot--edit-containing (index beg end)
  "Return the slot enclosing BEG..END in INDEX, including edge insertions."
  (when-let* ((hit (djot--edit-locate index beg))
              (entry (aref index (car hit))))
    (and (<= (+ (cdr hit) (djot--node-beg entry)) beg)
         (<= end (+ (cdr hit) (djot--node-end entry)))
         (car hit))))

(defun djot--edit-expand-offsets (index offsets lo hi offset)
  "Fill OFFSETS[LO..HI) with pending shifts in INDEX starting from OFFSET.
Descend the same balanced partitions as `djot--edit-locate'.  Stack
depth depends on the logarithm of the block count, not document nesting."
  (when (< lo hi)
    (let* ((mid (/ (+ lo hi) 2))
           (shift (djot--node-shift (aref index mid))))
      (aset offsets mid offset)
      (djot--edit-expand-offsets index offsets lo mid offset)
      (djot--edit-expand-offsets index offsets (1+ mid) hi (+ offset shift)))))

;;;; Index build: Top-level block rules

(defsubst djot--code-raw-p (info)
  "Return non-nil when code fence INFO designates a raw block."
  (and (> (length info) 1) (= (aref info 0) ?=)))

(defun djot--edit-table-sig (ir &optional text)
  "Return a lightweight layout signature for table IR.
When TEXT is non-nil, read coordinates from TEXT; otherwise use the
current buffer to avoid random multibyte string indexing."
  (let* ((tm (djot--ir-meta ir))
         (cap (djot--table-meta-caption tm))
         rows)
    (dolist (raw (djot--table-meta-rows tm))
      (let* ((bounds (car raw))
             (rstr (cdr raw))
             (rbeg (car bounds))
             (rend (cdr bounds))
             (indent (if text
                         (- rbeg (djot--str-line-beg text rbeg))
                       (- (1+ rbeg) (djot--buf-line-beg (1+ rbeg)))))
             (parsed (cond
                      (rstr (djot--table-row rstr))
                      (text (djot--table-row text rbeg rend))
                      (t (djot--table-row
                          (buffer-substring-no-properties
                           (1+ rbeg) (1+ rend)))))))
        (push (if (eq (car parsed) 'row)
                  (cons indent (length (cdr parsed)))
                (cons indent parsed))
              rows)))
    (cons (nreverse rows)
          (when cap
            (let ((cbeg (or (djot--ir-attr-beg cap) (djot--ir-beg cap)))
                  (cend (djot--ir-end cap)))
              (if text
                  (substring text cbeg cend)
                (buffer-substring-no-properties (1+ cbeg) (1+ cend))))))))

(defun djot--edit-prose-rule (beg previous)
  "Reuse the rule of PREVIOUS across a blank separator before BEG.
Offsets are zero during this build.
A discarded attribute can reserve a heading ID without emitting a block."
  (let ((rule (and previous (djot--range-rule previous))))
    (if (and rule (eq (djot--rule-kind rule) 'paragraph)
             (progn
               (goto-char (djot--range-end previous))
               (skip-chars-forward " \t\r\n" beg)
               (= (point) beg)))
        rule
      (djot--make-rule 'paragraph))))

(defun djot--edit-heading-rule (ir body-beg blk-end ctx)
  "Build a local heading rule for IR at BODY-BEG..BLK-END with CTX."
  (let* ((hm (djot--ir-meta ir))
         (level (djot--heading-meta-level hm))
         (explicit-id (djot--heading-meta-explicit-id hm))
         (sec-id (or explicit-id (djot--heading-meta-id hm)))
         (unique (or explicit-id
                     (let ((base (djot--slug-base
                                  (djot--heading-plain-text
                                   (djot--heading-meta-text hm) ctx))))
                       (and (not (string-empty-p base))
                            (equal sec-id base))))))
    (when unique
      (goto-char body-beg)
      (skip-chars-forward " \t" blk-end)
      (djot--make-rule
       'heading nil
       (djot--make-heading-state
        level (- (point) body-beg) (not (null explicit-id)) sec-id)))))

(defun djot--edit-code-rule (ir body-beg)
  "Return `(FINISH . RULE)' for a closed code block IR at BODY-BEG."
  (let* ((open-end (djot--buf-line-after body-beg))
         (close-beg (djot--buf-line-beg (1+ (djot--ir-close-beg ir))))
         (fence-end (djot--buf-trim-cr
                     body-beg (djot--buf-trim-lf body-beg open-end)))
         (fence-line (buffer-substring-no-properties body-beg fence-end)))
    (when (<= open-end close-beg)
      (cons close-beg
            (djot--make-rule
             'code nil (djot--code-fence-match fence-line))))))

(defsubst djot--buf-blank-at-p (pos)
  "Return non-nil if the line starting at POS in the current buffer is blank."
  (goto-char pos)
  (skip-chars-forward " \t")
  (or (eolp)
      (and (eq (char-after) ?\r) (= (1+ (point)) (line-end-position)))))

(defun djot--edit-range (ir blk-beg blk-end chunk opener previous ctx)
  "Index top-level IR at BLK-BEG..BLK-END in buffer with event CHUNK.
OPENER is the first event in CHUNK.  PREVIOUS is the previous editable
range, if any.  CTX resolves heading plain text for unique auto-IDs."
  (let* ((kind (djot--ir-kind ir))
         (body-beg (djot--buf-line-beg (1+ (djot--ir-beg ir))))
         (finish blk-end)
         rule)
    (cond
     ((and (eq kind 'heading)
           (let ((hm (djot--ir-meta ir)))
             (and (not (djot--heading-meta-nested-p hm))
                  (null (cdr (djot--heading-meta-slices hm)))))
           (or (= blk-end (point-max)) (djot--buf-blank-at-p blk-end))
           (< body-beg blk-end))
      (setq rule (djot--edit-heading-rule ir body-beg blk-end ctx)))
     ((and (eq kind 'code)
           (djot--code-meta-closed-p (djot--ir-meta ir))
           (djot--ir-close-beg ir)
           (or (eq (car opener) 'raw-block) (eq (cadr opener) 'code-block)))
      (when-let* ((code (djot--edit-code-rule ir body-beg)))
        (setq finish (car code)
              rule (cdr code))))
     ((and (eq kind 'table) (eq (car opener) 'start) (eq (cadr opener) 'table)
           (< body-beg blk-end))
      (goto-char body-beg)
      (skip-chars-forward " \t" blk-end)
      (when (eq (char-after) ?|)
        (setq rule (djot--make-rule
                    'table nil (djot--edit-table-sig ir)))))
     ((and (eq kind 'paragraph) (eq (car opener) 'start)
           (eq (cadr opener) 'paragraph)
           (or (= blk-beg (point-min))
               (progn (goto-char blk-beg) (forward-line -1)
                      (djot--buf-blank-at-p (point))))
           (or (= blk-end (point-max)) (djot--buf-blank-at-p blk-end))
           (< body-beg blk-end)
           (not (djot--hspace-p (char-after body-beg))))
      (setq rule (if (= blk-beg body-beg)
                     (djot--edit-prose-rule body-beg previous)
                   (djot--make-rule 'attributed)))))
    (when rule
      ;; Deleting the final LF may join two blocks.  Code ranges
      ;; instead end at the beginning of the closing fence.
      (unless (eq (djot--rule-kind rule) 'code)
        (setq finish (djot--buf-trim-lf body-beg finish)))
      (djot--make-range body-beg finish 0 chunk rule nil))))

(defun djot--edit-record-notes (pstate events)
  "Record any footnote references in EVENTS onto PSTATE."
  (dolist (event events)
    (when (eq (car event) 'footnote-ref)
      (djot--record-footnote-ref pstate (cadr event)))))

(defun djot--edit-ir-block-type (ir)
  "Map top-level IR node to the public block-index type symbol."
  (pcase (djot--ir-kind ir)
    ('open-div 'div)
    ('open-blockquote 'blockquote)
    ('open-list 'list)
    ('code (if (djot--code-raw-p (djot--code-meta-info (djot--ir-meta ir)))
               'raw-block 'code-block))
    ('link-def 'link-definition)
    ('footnote-def 'footnote-definition)
    ('orphan-caption 'caption)
    ('orphan-attr (djot--ir-meta ir))
    (k k)))

;;;; Index build: Container subblock partitioning

(defun djot--edit-paragraph-end (anchor)
  "Return the closing cell of a direct plain paragraph after ANCHOR."
  (when (equal (cadr anchor) '(start paragraph nil nil))
    (let ((events (cdr anchor)))
      (while (and events (not (equal (car events) '(end paragraph))))
        (setq events (cdr events)))
      events)))

(defun djot--edit-skip-event-block (cell end-tag)
  "Advance CELL past its nested events to the matching `(end END-TAG)' cell."
  (let ((depth 0))
    (while (and cell
                (not (and (zerop depth)
                          (eq (caar cell) 'end)
                          (eq (cadar cell) end-tag))))
      (cond
       ((and (eq (caar cell) 'start) (eq (cadar cell) end-tag))
        (setq depth (1+ depth)))
       ((and (eq (caar cell) 'end) (eq (cadar cell) end-tag))
        (setq depth (1- depth))))
      (setq cell (cdr cell)))
    cell))

(defun djot--edit-take-until (cell stop)
  "Return a fresh list of elements from CELL up to and including STOP."
  (let (out)
    (while (not (eq cell stop))
      (push (car cell) out)
      (setq cell (cdr cell)))
    (push (car stop) out)
    (nreverse out)))

(defun djot--edit-partition (ev parts items chunks-rev chunk-count ranges)
  "Split container event list EV into immutable chunk slots.
PARTS and optional ITEMS are in reverse source order.  Append new chunks
to CHUNKS-REV from CHUNK-COUNT and accumulate ranges into RANGES."
  (let ((cur ev) previous)
    (dolist (range (nreverse parts))
      (let* ((bounds (djot--range-chunk range))
             (before (car bounds))
             (last (cdr bounds)))
        (unless (eq before previous)
          (push (djot--edit-take-until cur before) chunks-rev)
          (setq chunk-count (1+ chunk-count)
                cur (cdr before)))
        (push (djot--edit-take-until cur last) chunks-rev)
        (setf (djot--range-chunk range) chunk-count)
        (setq chunk-count (1+ chunk-count)
              cur (cdr last)
              previous last)
        (push range ranges)))
    (when cur
      (push cur chunks-rev)
      (setq chunk-count (1+ chunk-count))))
  (list chunks-rev chunk-count ranges (and items (vconcat (nreverse items)))))

(defconst djot--subblock-starter-table
  (djot--make-char-table nil '(?\{ ?\[ ?- ?* ?# ?` ?~ ?: ?> ?| ?^))
  "Leading characters that rule out local edits to a container paragraph.")

(defsubst djot--edit-short-fence-p (pos)
  "Return non-nil if POS begins with 1 or 2 backticks or tildes."
  (let ((ch (char-after pos)))
    (and (memq ch '(?` ?~))
         (not (and (eq (char-after (1+ pos)) ch)
                   (eq (char-after (+ pos 2)) ch))))))

(defsubst djot--edit-safe-starter-p (pos)
  "Return non-nil if buffer POS does not start a subblock marker."
  (let ((ch (char-after pos)))
    (and ch
         (or (djot--edit-short-fence-p pos)
             (not (aref djot--subblock-starter-table ch))))))

(defun djot--buf-all-indented-p (beg end)
  "Return non-nil if all lines in BEG..END begin with horizontal space."
  (goto-char beg)
  (let ((ok t))
    (while (and ok (< (point) end))
      (if (djot--hspace-p (char-after))
          (forward-line 1)
        (setq ok nil)))
    ok))

(defun djot--edit-def-item-ranges (ir-blocks start limit slot anchor)
  "Collect editable paragraph ranges for definition IR-BLOCKS[START..LIMIT).
Records item SLOT while advancing event ANCHOR.  Return nil if the item
contains non-paragraph blocks or lazy lines."
  (let ((idx start) ranges)
    (catch 'complex
      (while (< idx limit)
        (let ((pir (aref ir-blocks idx)))
          (unless (and (eq (djot--ir-kind pir) 'paragraph)
                       (null (djot--ir-attrs pir)))
            (throw 'complex nil))
          (let* ((pbeg (1+ (djot--ir-beg pir)))
                 (line-beg (djot--buf-line-beg pbeg))
                 (pend-after (djot--buf-ir-line-after
                              (djot--ir-beg pir) (djot--ir-end pir)))
                 (indent (- pbeg line-beg))
                 (last (djot--edit-paragraph-end anchor)))
            (unless (and last (> indent 0)
                         (djot--buf-all-indented-p line-beg pend-after))
              (throw 'complex nil))
            (when (djot--edit-safe-starter-p pbeg)
              (let ((pend (djot--buf-trim-lf pbeg pend-after)))
                (push (djot--make-range
                       pbeg pend 0 (cons anchor last)
                       (djot--make-rule 'definition slot) nil)
                      ranges)))
            (setq anchor last idx (1+ idx)))))
      (and (equal (cadr anchor) '(end definition)) (nreverse ranges)))))

(defun djot--edit-definitions (ir-blocks cursor next ev block)
  "Analyze top-level definition list IR-BLOCKS[CURSOR..NEXT) with EV.
Return `(PARTS . ITEMS)' in reverse source order with item coordinates
relative to the public outer BLOCK, or nil when unsupported."
  (let* ((base (djot--block-beg block))
         (blk-end (djot--block-end block))
         (idx (1+ cursor)) (limit (1- next)) (slot 0)
         (cur ev) items parts)
    (when (and (eq (char-after base) ?:)
               (not (progn (goto-char base) (search-forward "]:" blk-end t))))
      (catch 'unsupported
        (while (< idx limit)
          (let* ((child (aref ir-blocks idx))
                 (ckind (djot--ir-kind child)))
            (cond
             ((eq ckind 'term)
              (setq cur (djot--edit-skip-event-block (cddr cur) 'term)
                    idx (1+ idx)))
             ((eq ckind 'open-definition)
              (let* ((eidx (djot--ir-end-idx child))
                     (ibeg-raw (djot--def-item-item-beg (djot--ir-meta child)))
                     (ibeg (1+ ibeg-raw))
                     (iend (djot--buf-ir-line-after
                            ibeg-raw (djot--ir-end child))))
                (unless (and (= ibeg (djot--buf-line-beg ibeg))
                             (eq (char-after ibeg) ?:))
                  (throw 'unsupported nil))
                (setq cur (cdr cur))
                (unless (equal (car cur) '(start definition nil nil))
                  (throw 'unsupported nil))
                (push (djot--make-block (- ibeg base) (- iend base) 0 'list)
                      items)
                (dolist (r (djot--edit-def-item-ranges
                            ir-blocks (1+ idx) eidx slot cur))
                  (push r parts))
                (setq cur (djot--edit-skip-event-block (cdr cur) 'definition)
                      idx (1+ eidx) slot (1+ slot))))
             (t (throw 'unsupported nil)))))
        (when parts (cons parts items))))))

(defun djot--edit-quote-parts (ir-blocks idx limit anchor)
  "Collect `(PARTS . nil)' for a blockquote in IR-BLOCKS[IDX..LIMIT).
ANCHOR starts at the blockquote opener event cell."
  (let (parts)
    (while (< idx limit)
      (let ((pir (aref ir-blocks idx)))
        (unless (and (eq (djot--ir-kind pir) 'paragraph)
                     (null (djot--ir-attrs pir)))
          (throw 'unsupported nil))
        (let* ((pbeg (1+ (djot--ir-beg pir)))
               (pend-after (djot--buf-ir-line-after
                            (djot--ir-beg pir) (djot--ir-end pir)))
               (pend (djot--buf-trim-lf pbeg pend-after))
               (last (djot--edit-paragraph-end anchor)))
          (unless (and last (djot--edit-safe-starter-p pbeg))
            (throw 'unsupported nil))
          (push (djot--make-range
                 pbeg pend 0 (cons anchor last)
                 (djot--make-rule 'quote) nil)
                parts)
          (setq anchor last idx (1+ idx)))))
    (when (and parts (null (cddr anchor))
               (equal (cadr anchor) '(end blockquote)))
      (cons parts nil))))

(defun djot--edit-list-item-parts (ir-blocks idx eidx anchor slot marker)
  "Collect paragraph ranges for list item IR-BLOCKS[IDX..EIDX).
Use ANCHOR, SLOT and MARKER; return `(ANCHOR . ITEM-PARTS)' or throw."
  (let ((first-para t)
        (j idx)
        parts)
    (while (< j eidx)
      (let ((pir (aref ir-blocks j)))
        (unless (and (eq (djot--ir-kind pir) 'paragraph)
                     (null (djot--ir-attrs pir)))
          (throw 'unsupported nil))
        (let* ((pbeg (1+ (djot--ir-beg pir)))
               (p-line-beg (djot--buf-line-beg pbeg))
               (pend-after (djot--buf-ir-line-after
                            (djot--ir-beg pir) (djot--ir-end pir)))
               (pend (djot--buf-trim-lf pbeg pend-after))
               (next-line (djot--buf-line-after pbeg))
               (last (djot--edit-paragraph-end anchor)))
          (unless (and last
                       (or first-para
                           (djot--hspace-p (char-after p-line-beg)))
                       (or (>= next-line pend-after)
                           (djot--buf-all-indented-p next-line pend-after))
                       (djot--edit-safe-starter-p pbeg))
            (throw 'unsupported nil))
          (let ((single (and first-para (>= next-line pend-after)
                             (equal (cadr last) '(end list-item)))))
            (push (djot--make-range
                   pbeg pend 0 (cons anchor last)
                   (djot--make-rule 'item slot
                                    (and first-para marker) single)
                   nil)
                  parts))
          (setq anchor last first-para nil j (1+ j)))))
    (cons anchor parts)))

(defun djot--edit-list-parts (ir-blocks idx limit anchor base)
  "Collect `(PARTS . ITEMS)' for a list in IR-BLOCKS[IDX..LIMIT).
ANCHOR starts at the list opener event cell; item offsets use BASE."
  (let ((slot 0) items parts)
    (while (< idx limit)
      (let ((iir (aref ir-blocks idx)))
        (unless (eq (djot--ir-kind iir) 'open-list-item)
          (throw 'unsupported nil))
        (let* ((eidx (djot--ir-end-idx iir))
               (ibeg (1+ (djot--ir-beg iir)))
               (iend (djot--buf-ir-line-after
                      (djot--ir-beg iir) (djot--ir-end iir)))
               (eol (djot--buf-trim-cr
                     ibeg (progn (goto-char ibeg) (line-end-position))))
               (line (buffer-substring-no-properties ibeg eol))
               (lm (and (= ibeg (line-beginning-position))
                        (djot--list-marker-match line)))
               (marker (and lm (djot--lm-body-start lm))))
          (unless (and marker
                       (< (djot--scan-hspace line marker (length line))
                          (length line))
                       (eq (car (cadr anchor)) 'start)
                       (eq (cadr (cadr anchor)) 'list-item))
            (throw 'unsupported nil))
          (let ((res (djot--edit-list-item-parts
                      ir-blocks (1+ idx) eidx (cdr anchor) slot marker)))
            (setq anchor (car res)
                  parts (nconc (cdr res) parts)))
          (unless (equal (cadr anchor) '(end list-item))
            (throw 'unsupported nil))
          (push (djot--make-block (- ibeg base) (- iend base) 0 'list) items)
          (setq anchor (cdr anchor) idx (1+ eidx) slot (1+ slot)))))
    (when (and parts (null (cddr anchor))
               (equal (cadr anchor) '(end list)))
      (cons parts items))))

(defun djot--buf-quote-lines-p (beg end)
  "Return non-nil if all lines in BEG..END start with `> ' or equal `>'."
  (goto-char beg)
  (let ((ok t))
    (while (and ok (< (point) end))
      (let ((eol (djot--buf-trim-cr (point) (line-end-position))))
        (if (and (eq (char-after) ?>)
                 (or (= (1+ (point)) eol) (eq (char-after (1+ (point))) ?\s)))
            (forward-line 1)
          (setq ok nil))))
    ok))

(defun djot--edit-container (ir-blocks cursor next ev block)
  "Analyze top-level quote or list IR-BLOCKS[CURSOR..NEXT) with EV.
Return `(PARTS . ITEMS)' in reverse source order relative to BLOCK, or
nil on lazy continuations or `]:' definitions."
  (let* ((top (aref ir-blocks cursor))
         (quote-p (eq (djot--ir-kind top) 'open-blockquote))
         (base (djot--block-beg block))
         (blk-end (djot--block-end block)))
    (when (and (= base (djot--buf-line-beg (1+ (djot--ir-beg top))))
               (not (progn (goto-char base) (search-forward "]:" blk-end t)))
               (or (not quote-p) (djot--buf-quote-lines-p base blk-end)))
      (catch 'unsupported
        (if quote-p
            (djot--edit-quote-parts ir-blocks (1+ cursor) (1- next) ev)
          (djot--edit-list-parts ir-blocks (1+ cursor) (1- next) ev base))))))

(defun djot--edit-rebuild-container (ir-blocks cursor next ev blk)
  "Analyze top-level list or quote IR-BLOCKS[CURSOR..NEXT) if partitionable.
Uses EV and BLK.  Return `(PARTS . ITEMS)' or nil."
  (let ((opener (car ev)))
    (cond
     ((and (eq (car opener) 'start)
           (eq (cadr opener) 'list)
           (null (nth 2 opener))
           (eq (plist-get (nth 3 opener) :kind) 'definition))
      (djot--edit-definitions ir-blocks cursor next ev blk))
     ((and (eq (car opener) 'start)
           (or (equal opener '(start blockquote nil nil))
               (and (eq (cadr opener) 'list)
                    (null (nth 2 opener))
                    (memq (plist-get (nth 3 opener) :kind)
                          '(bullet ordered task)))))
      (djot--edit-container ir-blocks cursor next ev blk)))))

;;;; Index build: Single-pass rebuild and damage diff

(defun djot--edit-drain-tail (pstate has-notes)
  "Drain closing section and footnote tail events from PSTATE.
When HAS-NOTES is non-nil, record newly referenced footnotes."
  (let (tail-batches tail batch)
    (while (progn (djot--parser-refill pstate)
                  (setq batch (djot--pstate-events pstate)))
      (setf (djot--pstate-events pstate) nil)
      (when has-notes (djot--edit-record-notes pstate batch))
      (push batch tail-batches))
    (dolist (batch tail-batches)
      (setq tail (append batch tail)))
    tail))

(defun djot--edit-same-block-p (old new delta)
  "Return non-nil if OLD shifted by DELTA matches NEW in bounds and type."
  (and (eq (djot--block-type old) (djot--block-type new))
       (= (+ delta (djot--block-beg old)) (djot--block-beg new))
       (= (+ delta (djot--block-end old)) (djot--block-end new))))

(defun djot--edit-rebuilt-damage (cache new)
  "Exclude intact blocks outside the edits when replacing CACHE blocks by NEW.
A changed fence can absorb following blocks or expose their former text.
Check both ends against the old index before discarding it."
  (when-let* ((_ cache)
              (state (djot--cache-damage cache))
              (beg (djot--damage-beg state))
              (end (djot--damage-end state)))
    (when (and (eq (current-buffer) (djot--cache-owner cache))
               (eq (djot--damage-tick state) (buffer-chars-modified-tick)))
      (let* ((old (djot--cache-blocks cache))
             (i (length old)) (j (length new)) (first 0)
             (offsets (make-vector i 0))
             (shift (djot--damage-shift state)))
        (djot--edit-expand-offsets old offsets 0 i 0)
        (while (and (< first i) (< first j)
                    (<= (djot--block-end (aref new first)) beg)
                    (djot--edit-same-block-p (aref old first)
                                             (aref new first)
                                             (aref offsets first)))
          (setq first (1+ first)))
        (while (and (> i first) (> j first)
                    (>= (djot--block-beg (aref new (1- j))) end)
                    (djot--edit-same-block-p
                     (aref old (1- i)) (aref new (1- j))
                     (+ shift (aref offsets (1- i)))))
          (setq i (1- i) j (1- j)))
        (djot--make-damage
         (djot--damage-tick state)
         (if (zerop first) (point-min)
           (djot--block-end (aref new (1- first))))
         (if (= j (length new)) (point-max)
           (djot--block-beg (aref new j)))
         0)))))

(defun djot--edit-rebuild ()
  "Build immutable event chunks, editable ranges and blocks in one pass.
Uses the buffer cursor for O(1) multibyte-safe line boundaries while
keeping nested source positions lazy."
  (let* ((src (buffer-substring-no-properties (point-min) (point-max)))
         (has-notes (string-search "[^" src))
         (parser (djot--make-parser src))
         (pstate (djot-parser--state parser))
         (ctx (djot-parser--ctx parser))
         (ir-blocks (djot-parser--blocks parser))
         (ir-count (length ir-blocks))
         chunks-rev ranges blocks
         (chunk-count 0)
         (cursor 0))
    (save-excursion
      (while (< cursor ir-count)
        (let* ((ir (aref ir-blocks cursor))
               (next (djot--ir-next-top ir-blocks cursor))
               (abeg (or (djot--ir-attr-beg ir) (djot--ir-beg ir)))
               (blk-beg (djot--buf-line-beg (1+ abeg)))
               (blk-end (djot--buf-ir-line-after abeg (djot--ir-end ir)))
               (blk (djot--make-block
                     blk-beg blk-end 0 (djot--edit-ir-block-type ir)))
               (ev (nreverse (djot--emit-ir-range
                              ir-blocks cursor next ctx nil pstate))))
          (push blk blocks)
          (when ev
            (when has-notes (djot--edit-record-notes pstate ev))
            (if-let* ((split (djot--edit-rebuild-container
                              ir-blocks cursor next ev blk)))
                (pcase-let ((`(,new-chunks ,new-count ,new-ranges ,items)
                             (djot--edit-partition
                              ev (car split) (cdr split)
                              chunks-rev chunk-count ranges)))
                  (setq chunks-rev new-chunks
                        chunk-count new-count
                        ranges new-ranges)
                  (when items
                    (setf (djot--block-items blk) items)))
              (let ((cid chunk-count))
                (push ev chunks-rev)
                (setq chunk-count (1+ chunk-count))
                (when-let* ((range (djot--edit-range
                                    ir blk-beg blk-end cid (car ev)
                                    (car ranges) ctx)))
                  (push range ranges)))))
          (setq cursor next))))
    (setf (djot--pstate-cursor pstate) ir-count)
    ;; Closing sections and footnote bodies come from the normal pull
    ;; reader.  A footnote may itself enqueue another referenced note.
    (let* ((tail (djot--edit-drain-tail pstate has-notes))
           (new (vconcat (nreverse blocks)))
           (damage (djot--edit-rebuilt-damage djot--edit-cache new)))
      (setq djot--edit-cache
            (djot--make-cache
             :owner (current-buffer) :tick (buffer-chars-modified-tick)
             :context ctx :blocks new :index (vconcat (nreverse ranges))
             :chunks (vconcat (nreverse chunks-rev)) :tail tail
             :damage damage :refs (and (string-search "][" src) t))))))

;;;; Change hooks and deferred damage tracking

(defun djot--edit-stable-word-p (beg)
  "At the first token, check that BEG cannot change a block marker."
  (let ((first (point)))
    (skip-chars-forward "^ \t\n" beg)
    (or (< (point) beg)
        (progn
          (goto-char first)
          (skip-chars-forward "[:alnum:]")
          (or (eolp) (djot--hspace-p (char-after)))))))

(defun djot--edit-body-safe-p (beg end rule)
  "Check one side of a list or quote edit at BEG..END under RULE.
Preserve indentation, line breaks and a plain first token.  An edit
inside that token is safe only while it remains alphanumeric."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char beg)
      (skip-chars-forward "^\r\n" end)
      (when (= (point) end)
        (beginning-of-line)
        (let ((kind (djot--rule-kind rule))
              (prefix-ok t))
          (cond ((eq kind 'quote)
                 (if (and (eq (char-after) ?>)
                          (eq (char-after (1+ (point))) ?\s))
                     (forward-char 2)
                   (setq prefix-ok nil)))
                ((and (eq kind 'item) (djot--rule-extra rule)
                      (not (djot--hspace-p (char-after))))
                 (if (<= (+ (point) (djot--rule-extra rule)) beg)
                     (forward-char (djot--rule-extra rule))
                   (setq prefix-ok nil))))
          (when prefix-ok
            (skip-chars-forward " \t" beg)
            (and (< (point) beg)
                 (or (djot--edit-short-fence-p (point))
                     (and (not (aref djot--subblock-starter-table (char-after)))
                          (djot--edit-stable-word-p beg))))))))))

(defun djot--edit-paragraph-tail (cache beg end)
  "Find a plain paragraph in CACHE whose following LFs can absorb BEG..END.
Called in the widened buffer.  Only borrow the separator up to END; the
untouched suffix must start with a blank line after the edited text, or
end after at most one LF."
  (when (or (= end (point-max))
            (and (eq (char-after end) ?\n)
                 (or (= (1+ end) (point-max))
                     (eq (char-after (1+ end)) ?\n))))
    (let* ((index (djot--cache-index cache))
           (next (djot--edit-locate index (1+ end)))
           (slot (1- (or (car next) (length index)))))
      (when-let* (((>= slot 0))
                  (range (aref index slot))
                  ((eq (djot--rule-kind (djot--range-rule range)) 'paragraph))
                  (shift (djot--edit-slot-offset index slot))
                  (tail (+ shift (djot--range-end range)))
                  ((and (<= tail beg) (< tail end)))
                  ((save-excursion
                     (goto-char end)
                     (skip-chars-backward "\n" tail)
                     (= (point) tail)))
                  (block-slot (djot--edit-containing
                               (djot--cache-blocks cache) tail tail)))
        (djot--make-edit-pending
         slot block-slot beg (- end beg) (buffer-size) (- end tail))))))

(defun djot--edit-before (beg end)
  "Remember the pre-edit slots containing BEG..END."
  (when-let* ((cache (djot--edit-live-cache)))
    (save-restriction
      (widen)
      (setf (djot--cache-pending cache) nil)
      ;; Deletion followed by insertion (including undo) can be reported
      ;; separately.  Coalesce only changes inside the new replacement.
      (when-let* ((span (djot--cache-span cache)))
        (if (and (eq (djot--span-tick span) (buffer-chars-modified-tick))
                 (<= (djot--span-beg span) beg end
                     (+ (djot--span-end span) (djot--span-delta span))))
            (setf (djot--cache-pending cache)
                  (djot--make-edit-pending
                   nil nil beg (- end beg) (buffer-size)))
          (setf (djot--cache-span cache) nil)))
      (when-let* ((damage (djot--cache-damage cache)))
        (if (eq (djot--damage-tick damage) (buffer-chars-modified-tick))
            (setf (djot--damage-tick damage) nil)
          (setf (djot--cache-damage cache) nil)))
      (when (eq (djot--cache-tick cache) (buffer-chars-modified-tick))
        (let ((index (djot--cache-index cache))
              (blocks (djot--cache-blocks cache)))
          (when-let* ((slot (djot--edit-containing index beg end))
                      (block-slot (djot--edit-containing blocks beg end))
                      (rule (djot--range-rule (aref index slot))))
            (when (or (not (memq (djot--rule-kind rule)
                                 '(definition item quote)))
                      (djot--edit-body-safe-p beg end rule))
              (setf (djot--cache-pending cache)
                    (djot--make-edit-pending
                     slot block-slot beg (- end beg) (buffer-size)))))
          (unless (or (djot--cache-pending cache) (djot--cache-dirty cache))
            (setf (djot--cache-pending cache)
                  (or (djot--edit-paragraph-tail cache beg end)
                      (djot--make-edit-pending
                       nil nil beg (- end beg) (buffer-size))))))))))

(defun djot--edit-note-change (cache beg end delta index slot)
  "Merge a change at BEG..END with length difference DELTA in CACHE.
When SLOT is non-nil (local shifted edit), widen to SLOT's entry in INDEX.
Callers must update `djot--cache-tick' before calling this function."
  (let ((state (djot--cache-damage cache)))
    (if (djot--damage-tick state)
        ;; No corresponding before-change notification.
        (setf (djot--cache-damage cache) nil)
      (when (and (djot--cache-tick cache) slot)
        (let ((entry (aref index slot))
              (shift (djot--edit-slot-offset index slot)))
          (setq beg (+ shift (djot--node-beg entry))
                end (+ shift (djot--node-end entry)))))
      (setf (djot--damage-tick state) (buffer-chars-modified-tick)
            (djot--damage-beg state) (min beg (or (djot--damage-beg state) beg))
            (djot--damage-end state)
            (max end (+ (or (djot--damage-end state) 0) delta)))
      (unless (djot--cache-tick cache)
        (setf (djot--damage-shift state)
              (+ (djot--damage-shift state) delta))))))

(defun djot--edit-after-invalidate
    (cache beg end old-length delta tick keep-span inconsistent)
  "Invalidate CACHE after a change of OLD-LENGTH at BEG..END.
KEEP-SPAN allows a prose retry with DELTA and TICK.  INCONSISTENT
notifications also invalidate the accumulated repaint bounds."
  (let ((span (djot--cache-span cache)))
    (setf (djot--cache-span cache)
          (when keep-span
            (if span
                (djot--make-span
                 tick (djot--span-beg span) (djot--span-end span)
                 (+ delta (djot--span-delta span)))
              (djot--make-span tick beg (+ beg old-length) delta)))
          (djot--cache-tick cache) nil
          (djot--cache-result cache) nil
          (djot--cache-headings cache) nil))
  (when (djot--cache-damage cache)
    ;; A contradictory pair cannot bound the affected text either.
    (if inconsistent
        (setf (djot--cache-damage cache) nil)
      (djot--edit-note-change cache beg end delta nil nil))))

(defun djot--edit-after-local (cache pending beg end delta tick)
  "Apply the local edit in CACHE for PENDING at BEG..END with DELTA and TICK."
  (let* ((index (djot--cache-index cache))
         (blocks (djot--cache-blocks cache))
         (slot (djot--edit-pending-slot pending))
         (block-slot (djot--edit-pending-block-slot pending))
         (extra (djot--edit-pending-extra pending))
         (range (aref index slot))
         (rule (djot--range-rule range))
         (body (memq (djot--rule-kind rule) '(definition item quote)))
         (item-slot (and body (djot--rule-slot rule))))
    (setf (djot--cache-result cache) nil
          (djot--cache-headings cache) nil)
    (unless (djot--range-dirty range)
      (setf (djot--range-dirty range) t)
      (push slot (djot--cache-dirty cache)))
    (let* ((block (aref blocks block-slot))
           (items (and item-slot (djot--block-items block))))
      ;; Include the borrowed LFs in this read, not in the suffix shift.
      ;; The block already owned one LF, unlike the editable range.
      (when extra
        (setf (djot--range-end range) (+ (djot--range-end range) extra)
              (djot--block-end block)
              (+ (djot--block-end block) extra
                 (if (= end (point-max)) -1 0))))
      (when-let* ((paths (djot--cache-paths cache)))
        (remhash (if items (aref items item-slot) block) paths))
      (when-let* ((hmeta (djot--cache-hmeta cache)))
        (remhash block hmeta))
      (when (and items (not (zerop delta)))
        (djot--edit-shift items item-slot delta)))
    (unless (zerop delta)
      (djot--edit-shift index slot delta)
      (djot--edit-shift blocks block-slot delta))
    (setf (djot--cache-tick cache) tick)
    (when (djot--cache-damage cache)
      ;; Inline markers can span a paragraph but not its separator.
      (if body
          (djot--edit-note-change cache beg end delta index slot)
        (djot--edit-note-change cache beg end delta blocks block-slot)))))

(defun djot--edit-after-matched-p (pending beg end old-length delta tick ctick)
  "Return non-nil if after-change BEG..END matches PENDING hook snapshot.
OLD-LENGTH, DELTA, TICK and CTICK validate size accounting and bounds."
  (when pending
    (let ((old-beg (djot--edit-pending-beg pending))
          (size (djot--edit-pending-size pending))
          (total (djot--edit-pending-total pending))
          (slot (djot--edit-pending-slot pending))
          (extra (djot--edit-pending-extra pending)))
      (and (= (buffer-size) (+ total delta))
           (or (zerop delta) (not (eq tick ctick)))
           (or (and (= beg old-beg) (= old-length size))
               ;; Case conversion can omit unchanged edges.
               ;; Compare both spans in pre-edit coordinates.
               ;; Spans and borrowed LFs need exact boundaries.
               (and slot (not extra) (not (eq tick ctick))
                    (<= old-beg beg end) (>= old-length 0)
                    (<= (+ beg old-length) (+ old-beg size))))))))

(defun djot--edit-track-refs (cache beg end)
  "Track new references at BEG..END in CACHE.  Return nil for stale aliases.
A deletion may join ] and [ across a paragraph boundary.  Check both
edges before choosing between a single slot and a cross-range edit."
  (or (eq (djot--cache-refs cache) t)
      (save-excursion
        (save-match-data
          (let ((case-fold-search nil))
            (goto-char (max (point-min) (1- beg)))
            (not (search-forward "][" (min (point-max) (1+ end)) t)))))
      (and (null (djot--cache-refs cache))
           (setf (djot--cache-refs cache) t))))

(defun djot--edit-after (beg end old-length)
  "Update both position indexes for a replacement of OLD-LENGTH at BEG..END."
  (when-let* ((cache (djot--edit-live-cache)))
    (save-restriction
      (widen)
      (let* ((pending (djot--cache-pending cache))
             (slot (and pending (djot--edit-pending-slot pending)))
             (delta (- end beg old-length))
             (tick (buffer-chars-modified-tick))
             (ctick (djot--cache-tick cache))
             (matched (djot--edit-after-matched-p
                       pending beg end old-length delta tick ctick))
             (rule (and slot (djot--range-rule
                              (aref (djot--cache-index cache) slot))))
             (body (and rule (memq (djot--rule-kind rule)
                                   '(definition item quote))))
             (reuse (and matched (djot--edit-track-refs cache beg end))))
        (setf (djot--cache-pending cache) nil)
        (cond
         ;; A paired property change (e.g., before undoing a yank) leaves
         ;; the previous text snapshot and any queued edits intact.
         ((and matched (zerop delta) (eq tick ctick))
          (when-let* ((damage (djot--cache-damage cache)))
            (setf (djot--damage-tick damage) tick)))
         ((and reuse slot
               (or (not body)
                   (djot--edit-body-safe-p
                    (djot--edit-pending-beg pending)
                    (+ (djot--edit-pending-beg pending)
                       (djot--edit-pending-size pending) delta)
                    rule)))
          (djot--edit-after-local cache pending beg end delta tick))
         (t
          (djot--edit-after-invalidate
           cache beg end old-length delta tick (and reuse (not slot))
           (and pending (not matched)))))))))

;;;; Provisional repaint checks

(defun djot--edit-code-fence-compatible-p (old new)
  "Return non-nil when NEW fence matches OLD delimiter, indent and kind."
  (and new
       (eq (car old) (car new))
       (= (cadr old) (cadr new))
       (= (nth 3 old) (nth 3 new))
       (eq (djot--code-raw-p (nth 2 old))
           (djot--code-raw-p (nth 2 new)))))

(defun djot--edit-code-body-safe-p (open-end beg end rend ch cnt)
  "Return non-nil if lines in BEG..END avoid closing fence CH of width CNT.
OPEN-END is the body start and REND is the exclusive range end."
  (let ((ok t))
    (goto-char (max open-end beg))
    (beginning-of-line)
    (while (and ok (< (point) rend)
                (or (<= (point) end)
                    (= (point) (max open-end beg))))
      (let* ((lb (point))
             (le (djot--buf-trim-cr lb (min (line-end-position) rend)))
             (line (buffer-substring-no-properties lb le)))
        (when (djot--code-fence-close-p line ch cnt 0 (length line))
          (setq ok nil)))
      (forward-line 1))
    ok))

(defun djot--edit-code-safe-p (cache slot beg end rule)
  "Return non-nil if edited BEG..END in CACHE code SLOT has stable bounds.
RULE carries the original code fence specification."
  (let* ((index (djot--cache-index cache))
         (range (aref index slot))
         (shift (djot--edit-slot-offset index slot))
         (rbeg (+ shift (djot--range-beg range)))
         (rend (+ shift (djot--range-end range)))
         (fence (djot--rule-extra rule)))
    (when (and (< rbeg rend) (eq (char-before rend) ?\n))
      (save-excursion
        (goto-char rbeg)
        (let* ((olend (line-end-position))
               (open-end (1+ olend))
               (open-line (and (<= open-end rend)
                               (buffer-substring-no-properties
                                rbeg (djot--buf-trim-cr rbeg olend))))
               (new-fence (and open-line (djot--code-fence-match open-line))))
          (when (and new-fence
                     (djot--edit-code-fence-compatible-p fence new-fence))
            (or (< end open-end)
                (djot--edit-code-body-safe-p
                 open-end beg end rend (car fence) (cadr fence)))))))))

(defun djot--heading-match (line)
  "Return (LEVEL . TEXT) for a complete heading LINE, or nil.
Keep an escaped trailing space as in the block parser."
  (when-let* ((b (djot--heading-bounds line 0 (length line))))
    (let* ((tb (cadr b))
           (te (djot--trim-content-end line tb (cddr b))))
      (cons (car b) (if (= tb te) "" (substring line tb te))))))

(defun djot--edit-heading-match-line (beg end state)
  "Return heading text for single-line BEG..END matching STATE, or nil."
  (when (< beg end)
    (let* ((stop (if (eq (char-after end) ?\n)
                     (djot--buf-trim-cr beg end)
                   end))
           (line (buffer-substring-no-properties beg stop)))
      (when-let* (((not (string-search "\n" line)))
                  ((not (string-search "][" line)))
                  ((= (djot--scan-hspace line 0 (length line))
                      (djot--heading-state-indent state)))
                  (match (djot--heading-match line))
                  ((= (car match) (djot--heading-state-level state))))
        (cdr match)))))

(defun djot--edit-heading-safe-p (cache slot rule)
  "Return non-nil if edited heading SLOT in CACHE stays single-line with RULE."
  (when (not (eq (djot--cache-refs cache) t))
    (let* ((index (djot--cache-index cache))
           (range (aref index slot))
           (shift (djot--edit-slot-offset index slot)))
      (djot--edit-heading-match-line
       (+ shift (djot--range-beg range))
       (+ shift (djot--range-end range))
       (djot--rule-extra rule)))))

(defun djot--edit-paragraph-safe-p (beg end)
  "Return non-nil if single-line edit BEG..END cannot open another block."
  (save-excursion
    (goto-char beg)
    (let ((lbol (line-beginning-position)))
      (goto-char end)
      (when (= (line-beginning-position) lbol)
        (goto-char lbol)
        (skip-chars-forward " \t" beg)
        (and (< (point) beg)
             (or (djot--edit-short-fence-p (point))
                 ;; Exclude starters whose trailing edit can complete a fence,
                 ;; div, thematic break, block attribute, table or link def.
                 (and (not (memq (char-after)
                                 '(?` ?~ ?: ?\{ ?\[ ?- ?* ?_ ?|)))
                      (djot--edit-stable-word-p beg))))))))

(defun djot--edit-table-safe-p (beg end)
  "Return non-nil if single-line edit BEG..END stays inside a pipe row."
  (save-excursion
    (goto-char beg)
    (let ((lbol (line-beginning-position)))
      (goto-char end)
      (when (= (line-beginning-position) lbol)
        (let* ((leol (djot--buf-trim-cr lbol (line-end-position)))
               (p (progn (goto-char lbol)
                         (skip-chars-forward " \t" leol)
                         (point))))
          (and (< p beg)
               (< end leol)
               (eq (char-after p) ?|)
               (not (null (djot--table-row
                           (buffer-substring-no-properties p leol))))))))))

(defun djot--edit-provisional-damage (beg end)
  "Return a safe local repaint interval for BEG..END, or nil if uncertain.
Called after the change hook in the widened buffer.  Do not refresh or
consume damage here.  The next fontification checks the final extent."
  (when-let* ((cache (djot--edit-live-cache))
              (state (djot--cache-damage cache))
              (start (djot--damage-beg state))
              (dirty (djot--cache-dirty cache))
              (slot (car dirty))
              ((and (djot--cache-tick cache) (not (cdr dirty))))
              (rule (djot--range-rule (aref (djot--cache-index cache) slot))))
    ;; Container body edits (definition, item, quote) passed both line
    ;; checks.  Code, heading and table ranges verify their edited lines;
    ;; paragraphs trust single-line edits past a stable first word.
    (when (pcase (djot--rule-kind rule)
            ((or 'definition 'item 'quote) t)
            ('code (djot--edit-code-safe-p cache slot beg end rule))
            ('heading (djot--edit-heading-safe-p cache slot rule))
            ('table (djot--edit-table-safe-p beg end))
            ((or 'paragraph 'attributed) (djot--edit-paragraph-safe-p beg end)))
      (cons start (djot--damage-end state)))))

;;;; Source-row collection for block path indexes

(defun djot--source-trim-end (src beg end)
  "Trim trailing ASCII whitespace in SRC[BEG..END) and return exclusive end."
  (while (and (> end beg) (djot--ws-char-p (aref src (1- end))))
    (setq end (1- end)))
  end)

(defun djot--source-rank (type)
  "Return sort rank for source-index TYPE when bounds are identical."
  (pcase type
    ('definition 0)
    ((or 'list 'table) 1)
    ((or 'list-item 'table-row) 2)
    ((or 'paragraph 'term 'caption 'table-cell) 3)
    (_ 4)))

(defun djot--source-before (a b)
  "Order A and B by source nesting, independent of event delivery order."
  (cond ((/= (djot--srow-beg a) (djot--srow-beg b))
         (< (djot--srow-beg a) (djot--srow-beg b)))
        ((/= (djot--srow-end a) (djot--srow-end b))
         (> (djot--srow-end a) (djot--srow-end b)))
        (t (< (djot--source-rank (djot--srow-type a))
              (djot--source-rank (djot--srow-type b))))))

(defun djot--source-fill (index i rows &optional parent)
  "Install sorted, private ROWS at I in INDEX, starting under PARENT."
  (dolist (row rows)
    (while (and parent (>= (djot--srow-beg row)
                           (djot--srow-end (aref index parent))))
      (setq parent (djot--srow-parent (aref index parent))))
    (setf (djot--srow-parent row) parent)
    (aset index i row)
    (setq parent i i (1+ i)))
  index)

(defun djot--source-collect (src type emit)
  "Collect rows for TYPE by calling EMIT with SRC and an observer."
  (let* (rows
         (on-block
          (lambda (kind b e body close)
            (let* ((kind (if (eq kind 'orphan-attributes) 'attributes kind))
                   (start (djot--scan-hspace src b e))
                   (finish (djot--source-trim-end src start e)))
              (when (> finish start)
                (push (djot--make-srow
                       start finish kind
                       (and body (djot--source-trim-end src start body))
                       close nil)
                      rows)))))
         (on-inline
          (lambda (kind text smap b e from to)
            (when-let* ((start (and (< b e) (djot--slice-map-pos smap b)))
                        (finish (djot--slice-map-end smap text e))
                        ((< start finish)))
              (push (djot--make-srow
                     start finish kind
                     (and from (djot--slice-map-end smap text from))
                     (and to (djot--slice-map-pos smap to))
                     nil)
                    rows))))
         (obs (djot--make-observer on-block on-inline nil nil))
         root)
    (funcall emit src obs)
    (setq rows (sort rows #'djot--source-before))
    (let ((scan rows))
      (while (and scan (not root))
        (let ((row (pop scan)))
          (when (eq type (djot--srow-type row)) (setq root row)))))
    (let ((rest (delq root rows)))
      (cons root (djot--source-fill (make-vector (length rest) nil) 0 rest)))))

(defun djot--source-store (cache key data)
  "Store source DATA under block KEY in CACHE."
  (let ((paths (djot--cache-paths cache)))
    (unless paths
      (setq paths (make-hash-table :test #'eq))
      (setf (djot--cache-paths cache) paths))
    (puthash key data paths)))

;;;; Local reparsing of dirty ranges

(defsubst djot--edit-push-notes (events labels)
  "Push `footnote-ref' names from EVENTS onto LABELS in reverse order."
  (dolist (event events labels)
    (when (eq (car event) 'footnote-ref)
      (push (cadr event) labels))))

(defsubst djot--edit-unique-notes (labels)
  "Finalize reversed footnote LABELS in order of first reference."
  (if (cdr labels) (delete-dups (nreverse labels)) labels))

(defun djot--edit-note-order (events)
  "Return footnote labels in order of first reference in EVENTS.
The parser queues each label only once.  Repeating a reference cannot
change the queue, even if an earlier group has already used the label."
  (djot--edit-unique-notes (djot--edit-push-notes events nil)))

(defun djot--edit-strip-container (raw kind)
  "Strip container continuation prefixes from RAW for KIND (`quote' or indent).
Return nil if any continuation line lacks its required prefix."
  (let* ((len (length raw))
         (nl (string-search "\n" raw)))
    (if (or (null nl) (= (1+ nl) len))
        raw
      (let ((pos (1+ nl))
            (parts (list (substring raw 0 (1+ nl))))
            (ok t))
        (while (and ok (< pos len))
          (cond
           ((eq kind 'quote)
            (if (and (< (1+ pos) len)
                     (= (aref raw pos) ?>)
                     (= (aref raw (1+ pos)) ?\s))
                (setq pos (djot--scan-hspace raw (+ pos 2) len))
              (setq ok nil)))
           (t
            (if (djot--hspace-p (aref raw pos))
                (setq pos (djot--scan-hspace raw pos len))
              (setq ok nil))))
          (when ok
            (let* ((next-nl (string-search "\n" raw pos))
                   (stop (if next-nl (1+ next-nl) len)))
              (push (substring raw pos stop) parts)
              (setq pos stop))))
        (when ok (apply #'concat (nreverse parts)))))))

(defsubst djot--edit-clean-ctx-p (pctx)
  "Return non-nil if local parse context PCTX has no global entries."
  (and (zerop (hash-table-count (djot--ctx-links pctx)))
       (zerop (hash-table-count (djot--ctx-footnotes pctx)))
       (zerop (hash-table-count (djot--ctx-used-ids pctx)))))

(defun djot--edit-single-list-paragraph (ctx text)
  "Reparse single-line list item TEXT reusing CTX, or return nil."
  (let* ((parsed (djot--block-parse (concat "- " text)))
         (blocks (car parsed))
         (pctx (cdr parsed))
         (n (length blocks)))
    ;; Require one bullet list containing one item with one plain
    ;; paragraph, located via IR end-indices rather than fixed length.
    (when (and (>= n 3)
               (eq (djot--ir-kind (aref blocks 0)) 'open-list)
               (eq (djot--list-meta-kind (djot--ir-meta (aref blocks 0)))
                   'bullet)
               (= (djot--ir-end-idx (aref blocks 0)) (1- n))
               (eq (djot--ir-kind (aref blocks 1)) 'open-list-item))
      (let* ((item-end (djot--ir-end-idx (aref blocks 1)))
             (para (aref blocks 2)))
        (when (and (= (1+ item-end) (djot--ir-end-idx (aref blocks 0)))
                   (= 3 item-end)
                   (eq (djot--ir-kind para) 'paragraph)
                   (null (djot--ir-attrs para))
                   (null (djot--ir-attr-spans para))
                   (djot--edit-clean-ctx-p pctx))
          (setf (djot--ctx-links pctx) (djot--ctx-links ctx)
                (djot--ctx-footnotes pctx) (djot--ctx-footnotes ctx))
          (nreverse (djot--emit-ir-range blocks 2 3 pctx nil nil)))))))

(defun djot--edit-plain-paragraph (ctx text attrs)
  "Reparse plain paragraph TEXT with CTX and optional ATTRS, or return nil."
  (let* ((tlen (length text))
         (parsed (djot--block-parse text))
         (blocks (car parsed))
         (pctx (cdr parsed)))
    (when (and (= (length blocks) 1)
               (let ((ir (aref blocks 0)))
                 (and (eq (djot--ir-kind ir) 'paragraph)
                      (null (djot--ir-attrs ir))
                      (null (djot--ir-attr-spans ir))
                      (zerop (djot--ir-beg ir))
                      (= (djot--str-ir-line-after text 0 (djot--ir-end ir) tlen)
                         tlen)))
               (djot--edit-clean-ctx-p pctx))
      (when attrs (setf (djot--ir-attrs (aref blocks 0)) attrs))
      (setf (djot--ctx-links pctx) (djot--ctx-links ctx)
            (djot--ctx-footnotes pctx) (djot--ctx-footnotes ctx))
      (nreverse (djot--emit-ir-range blocks 0 1 pctx nil nil)))))

(defun djot--edit-paragraph (ctx beg end &optional attrs kind)
  "Reparse BEG..END via `djot--block-parse' reusing CTX and optional ATTRS.
KIND is nil for top-level paragraphs, `quote' for blockquotes, `indent'
for list/definition paragraphs, or `single' for a single-line list item."
  (let* ((limit (djot--buf-include-lf end))
         (raw (buffer-substring-no-properties beg limit))
         (text (if (memq kind '(quote indent))
                   (djot--edit-strip-container raw kind)
                 raw)))
    (when (and text
               (> (length text) 0)
               (not (djot--hspace-p (aref text 0)))
               (not (memq (aref text 0) '(?\n ?\r))))
      (if (and (eq kind 'single) (not (eq (char-before limit) ?\n)))
          (djot--edit-single-list-paragraph ctx text)
        (djot--edit-plain-paragraph ctx text attrs)))))

(defun djot--edit-table (ctx beg end attrs rule &optional with-path)
  "Reparse BEG..END as a table with CTX, unchanged ATTRS and RULE.
Return `(EVENTS . SOURCE-DATA)' on success; collect SOURCE-DATA only
when WITH-PATH is non-nil."
  (let* ((sig (djot--rule-extra rule))
         (stop (djot--buf-include-lf end))
         (text (buffer-substring-no-properties beg stop))
         (parsed (djot--block-parse text))
         (blocks (car parsed))
         (tctx (cdr parsed)))
    (when (and (= (length blocks) 1)
               (let ((ir (aref blocks 0)))
                 (and (eq (djot--ir-kind ir) 'table)
                      (null (djot--ir-attrs ir))
                      (null (djot--ir-attr-spans ir))
                      (zerop (djot--str-line-beg text (djot--ir-beg ir)))
                      (= (djot--str-ir-line-after
                          text 0 (djot--ir-end ir) (length text))
                         (length text))))
               (djot--edit-clean-ctx-p tctx)
               (equal sig (djot--edit-table-sig (aref blocks 0) text)))
      (let ((ir (aref blocks 0)))
        (setf (djot--ir-attrs ir) attrs
              (djot--ctx-links tctx) (djot--ctx-links ctx)
              (djot--ctx-footnotes tctx) (djot--ctx-footnotes ctx))
        (if (not with-path)
            (cons (nreverse (djot--emit-table-ir text ir tctx nil)) nil)
          (let (events)
            (let ((data (djot--source-collect
                         text 'table
                         (lambda (src obs)
                           (setf (djot--ctx-observer tctx) obs)
                           (setq events
                                 (djot--emit-table-ir src ir tctx nil))))))
              (cons (nreverse events) data))))))))

(defun djot--edit-code-slices (text pos len ch cnt)
  "Collect line slices of TEXT[POS..LEN) unless closed by CH of width CNT.
Return `(CLOSED . SLICES)' where CLOSED is non-nil on an interior fence."
  (let (closed slices)
    (while (and (< pos len) (not closed))
      (let* ((nl (string-search "\n" text pos))
             (raw-end (or nl len))
             (lend (if (and nl (> raw-end pos)
                            (= (aref text (1- raw-end)) ?\r))
                       (1- raw-end) raw-end)))
        (if (djot--code-fence-close-p text ch cnt pos lend)
            (setq closed t)
          (push (cons pos lend) slices)
          (setq pos (if nl (1+ nl) len)))))
    (cons closed (nreverse slices))))

(defun djot--edit-code-events (info body attrs)
  "Build code-block or raw-block events for INFO, BODY and ATTRS."
  (if (djot--code-raw-p info)
      (list (list 'raw-block (substring info 1) body))
    (let ((start (if (and (null attrs) (string-empty-p info))
                     '(start code-block nil (:lang ""))
                   (list 'start 'code-block attrs
                         (if (string-empty-p info) '(:lang "")
                           (list :lang info))))))
      (if (string-empty-p body)
          (list start '(end code-block))
        (list start (list 'str body) '(end code-block))))))

(defun djot--edit-code (beg end fence attrs)
  "Reparse BEG..END with ATTRS while FENCE preserves its closing syntax."
  (when (and (< beg end) (eq (char-before end) ?\n))
    (let* ((text (buffer-substring-no-properties beg end))
           (first-nl (string-search "\n" text 0))
           (open-end (and first-nl
                          (if (and (> first-nl 0)
                                   (= (aref text (1- first-nl)) ?\r))
                              (1- first-nl) first-nl)))
           (new-fence (and open-end
                           (djot--code-fence-match text 0 open-end))))
      (when (djot--edit-code-fence-compatible-p fence new-fence)
        (let ((res (djot--edit-code-slices
                    text (1+ first-nl) (length text)
                    (car new-fence) (cadr new-fence))))
          (unless (car res)
            (let ((body (djot--code-slices-text
                         text (cdr res) (nth 3 new-fence) nil)))
              (djot--edit-code-events (nth 2 new-fence) body attrs))))))))

(defun djot--edit-heading-suffix-used-p (id used-ids)
  "Return non-nil if another heading may have skipped ID in USED-IDS.
An ID like a-1 can be unique yet affect the counter for a.  Empty
slugs use the same suffixes as s, advancing the empty key in USED-IDS."
  (when-let* ((dash (string-match-p "-[1-9][0-9]*\\'" id))
              (stem (substring id 0 dash)))
    (or (> (gethash stem used-ids 1) 1)
        (and (equal stem "s") (> (gethash "" used-ids 1) 1)))))

(defun djot--edit-heading-id-change (ctx text state allow-swap)
  "Check auto-ID update for heading TEXT with CTX and STATE.
ALLOW-SWAP permits at most one auto-ID rename per refresh batch.
Return `unchanged', a `(STATE OLD-ID NEW-ID)' swap list, or nil on conflict."
  (if (djot--heading-state-explicit-p state)
      'unchanged
    (let* ((cur-id (djot--heading-state-id state))
           (used-ids (djot--ctx-used-ids ctx))
           (base (djot--slug-base (djot--heading-plain-text text ctx))))
      (cond
       ((equal base cur-id) 'unchanged)
       ((and allow-swap
             (not (string-empty-p base))
             (eq (gethash cur-id used-ids) 1)
             (not (djot--edit-heading-suffix-used-p cur-id used-ids))
             (not (gethash base used-ids)))
        (list state cur-id base))
       (t nil)))))

(defun djot--edit-reparse-heading (cache beg end old rule allow-swap)
  "Reparse single-line heading BEG..END with CACHE, OLD and RULE.
ALLOW-SWAP permits one auto-ID rename; return `(EVENTS . ID-CHANGE)'."
  (when (not (eq (djot--cache-refs cache) t))
    (let ((ctx (djot--cache-context cache))
          (state (djot--rule-extra rule)))
      (when-let* ((text (djot--edit-heading-match-line beg end state))
                  (id-res (djot--edit-heading-id-change
                           ctx text state allow-swap)))
        (let ((tail old)
              (id-change (and (consp id-res) id-res))
              rev)
          (while (and tail (equal (car tail) '(end section)))
            (push (pop tail) rev))
          (when (and (eq (caar tail) 'start)
                     (eq (cadar tail) 'section)
                     (consp (cdr tail))
                     (eq (car (cadr tail)) 'start)
                     (eq (cadr (cadr tail)) 'heading))
            (let ((sec-ev (if id-change
                              (list 'start 'section
                                    (list (cons "id" (nth 2 id-change)))
                                    nil)
                            (car tail))))
              (push sec-ev rev)
              (push (cadr tail) rev)
              (setq rev (djot--push-inlines
                         text ctx rev (not (= end (point-max)))))
              (cons (nreverse (cons '(end heading) rev)) id-change))))))))

(defun djot--edit-reparse (cache beg end old rule
                                 &optional with-path allow-swap)
  "Reparse BEG..END in CACHE under RULE if note order matches OLD.
Return `(EVENTS . EXTRA)' on success, or nil on failure.  EXTRA carries
source-row data when WITH-PATH is non-nil on a table, or a deferred
auto-ID swap when ALLOW-SWAP permits a heading rename."
  (let* ((ctx (djot--cache-context cache))
         (kind (djot--rule-kind rule))
         (pair (pcase kind
                 ('table
                  (djot--edit-table
                   ctx beg end (nth 2 (car old)) rule with-path))
                 ('heading
                  (djot--edit-reparse-heading
                   cache beg end old rule allow-swap))
                 (_
                  (when-let* ((ev (pcase kind
                                    ('paragraph
                                     (djot--edit-paragraph ctx beg end))
                                    ('attributed
                                     (djot--edit-paragraph
                                      ctx beg end (nth 2 (car old))))
                                    ('definition
                                     (djot--edit-paragraph
                                      ctx beg end nil 'indent))
                                    ('item
                                     (djot--edit-paragraph
                                      ctx beg end nil
                                      (if (djot--rule-single rule)
                                          'single 'indent)))
                                    ('quote
                                     (djot--edit-paragraph
                                      ctx beg end nil 'quote))
                                    ('code
                                     (djot--edit-code
                                      beg end (djot--rule-extra rule)
                                      (and (eq (caar old) 'start)
                                           (nth 2 (car old))))))))
                    (cons ev nil))))))
    (when (and pair (equal (djot--edit-note-order old)
                           (djot--edit-note-order (car pair))))
      pair)))

;;;; Splitting and joining prose ranges

(defun djot--edit-resize (index slot count entries delta
                                &optional paths chunk-delta hmeta)
  "Replace COUNT entries at SLOT in INDEX with ENTRIES.
Changing the vector length changes the binary partitions.  Resolve old
shifts before applying DELTA to the suffix.  Transfer cached rows to
PATHS and HMETA under their new keys without modifying the live index.
When CHUNK-DELTA is non-nil, shift suffix range chunk indices by
CHUNK-DELTA."
  (let* ((n (length index)) (offsets (make-vector n 0))
         (result (make-vector (+ (- n count) (length entries)) nil))
         (cshift (or chunk-delta 0))
         (j 0))
    (djot--edit-expand-offsets index offsets 0 n 0)
    (dotimes (i n)
      (when (= i slot)
        (dolist (entry entries)
          (aset result j entry)
          (setq j (1+ j))))
      (if (and (>= i slot) (< i (+ slot count)))
          (progn
            (when paths (remhash (aref index i) paths))
            (when hmeta (remhash (aref index i) hmeta)))
        (let* ((old (aref index i))
               (after (>= i (+ slot count)))
               (offset (+ (aref offsets i) (if after delta 0)))
               (cs (if after cshift 0))
               (entry old))
          (unless (and (zerop offset) (zerop (djot--node-shift entry))
                       (zerop cs))
            (setq entry (copy-sequence old))
            (setf (djot--node-beg entry) (+ offset (djot--node-beg old))
                  (djot--node-end entry) (+ offset (djot--node-end old))
                  (djot--node-shift entry) 0)
            (unless (zerop cs)
              (setf (djot--range-chunk entry)
                    (+ cs (djot--range-chunk old)))))
          (when-let* ((data (and paths (not (eq old entry))
                                 (gethash old paths))))
            (remhash old paths)
            (puthash entry data paths))
          (when-let* ((hm (and hmeta (not (eq old entry))
                               (gethash old hmeta))))
            (remhash old hmeta)
            (puthash entry hm hmeta))
          (aset result j entry)
          (setq j (1+ j)))))
    result))

(defun djot--edit-splice-chunks (chunks c0 count new-events)
  "Return a copy of CHUNKS replacing COUNT slots at C0 with NEW-EVENTS."
  (let* ((old-len (length chunks))
         (new-count (length new-events))
         (out (make-vector (+ (- old-len count) new-count) nil))
         (j 0))
    (dotimes (i c0)
      (aset out j (aref chunks i))
      (setq j (1+ j)))
    (dolist (ev new-events)
      (aset out j ev)
      (setq j (1+ j)))
    (let ((i (+ c0 count)))
      (while (< i old-len)
        (aset out j (aref chunks i))
        (setq i (1+ i) j (1+ j))))
    out))

(defun djot--edit-prose-block (blocks beg limit count)
  "Find COUNT consecutive paragraphs in BLOCKS covering BEG..LIMIT."
  (when-let* ((hit (djot--edit-locate blocks (1+ beg)))
              (slot (car hit))
              (first (aref blocks slot))
              (last (djot--edit-locate blocks (+ slot count -1) t))
              (final (aref blocks (car last))))
    (and (eq (djot--block-type first) 'paragraph)
         (eq (djot--block-type final) 'paragraph)
         (= beg (+ (cdr hit) (djot--block-beg first)))
         (= limit (+ (cdr last) (djot--block-end final)))
         slot)))

(defun djot--edit-prose-compatible-p (cache slot last block)
  "Check every old range in CACHE from SLOT through LAST against BLOCK."
  (let* ((index (djot--cache-index cache))
         (blocks (djot--cache-blocks cache))
         (rule (djot--range-rule (aref index slot)))
         (valid t) previous)
    (while (and valid (<= slot last))
      (let* ((range (aref index slot))
             (cid (djot--range-chunk range)))
        (setq valid
              (and (eq (djot--block-type (aref blocks block)) 'paragraph)
                   ;; Equal fields alone do not certify the old gap.
                   (eq rule (djot--range-rule range))
                   (or (not previous) (= cid (1+ previous))))
              previous cid
              slot (1+ slot)
              block (1+ block))))
    valid))

(defun djot--edit-collect-prose (text ir-blocks beg pctx rule c0)
  "Emit ordinary paragraph IR-BLOCKS from TEXT at BEG using PCTX, RULE and C0.
Return a `djot--prose-parts' struct, or nil if any block is not plain prose."
  (let ((tlen (length text))
        (n (length ir-blocks))
        (k 0)
        (ok t)
        evs ranges blocks)
    (while (and ok (< k n))
      (let* ((ir (aref ir-blocks k))
             (ibeg (djot--ir-beg ir)))
        (if (and (eq (djot--ir-kind ir) 'paragraph)
                 (null (djot--ir-attrs ir))
                 (null (djot--ir-attr-spans ir))
                 (= ibeg (djot--str-line-beg text ibeg)))
            (let* ((stop-0 (djot--str-ir-line-after
                            text ibeg (djot--ir-end ir) tlen))
                   (start (+ beg ibeg))
                   (stop (+ beg stop-0))
                   (end (if (and (> stop-0 ibeg)
                                 (= (aref text (1- stop-0)) ?\n))
                            (1- stop) stop))
                   (ev (nreverse (djot--emit-ir-range
                                  ir-blocks k (1+ k) pctx nil nil))))
              (push ev evs)
              (push (djot--make-range start end 0 (+ c0 k) rule nil) ranges)
              (push (djot--make-block start stop 0 'paragraph) blocks)
              (setq k (1+ k)))
          (setq ok nil))))
    (when ok
      (djot--make-prose-parts
       (nreverse evs) (nreverse ranges) (nreverse blocks)))))

(defun djot--edit-chunks-notes (chunks c0 c1)
  "Collect first footnote references in CHUNKS[C0..C1] in document order."
  (let (labels (i c0))
    (while (<= i c1)
      (setq labels (djot--edit-push-notes (aref chunks i) labels)
            i (1+ i)))
    (djot--edit-unique-notes labels)))

(defun djot--edit-list-notes (batches)
  "Collect first footnote references in forward event list BATCHES."
  (let (labels)
    (dolist (events batches (djot--edit-unique-notes labels))
      (setq labels (djot--edit-push-notes events labels)))))

(defun djot--edit-read-prose (cache beg limit rule c0 c1)
  "Reparse ordinary paragraphs in BEG..LIMIT for CACHE using RULE.
Compare footnote order against chunks C0..C1.  Assign fresh chunk
indices starting at C0.  Reject the entire span on any non-paragraph."
  (let* ((ctx (djot--cache-context cache))
         (chunks (djot--cache-chunks cache))
         (text (buffer-substring-no-properties beg limit))
         (parsed (djot--block-parse text))
         (ir-blocks (car parsed))
         (pctx (cdr parsed)))
    (when (and (> (length ir-blocks) 0)
               (djot--edit-clean-ctx-p pctx))
      (setf (djot--ctx-links pctx) (djot--ctx-links ctx)
            (djot--ctx-footnotes pctx) (djot--ctx-footnotes ctx))
      (when-let* ((parts (djot--edit-collect-prose
                          text ir-blocks beg pctx rule c0))
                  ((equal (djot--edit-chunks-notes chunks c0 c1)
                          (djot--edit-list-notes
                           (djot--prose-parts-events parts)))))
        parts))))

(defun djot--edit-localize (index slot entries)
  "Convert fresh ENTRIES to the existing offsets of INDEX from SLOT.
When the paragraph count stays the same, so do the binary partitions."
  (dolist (entry entries)
    (let ((shift (djot--edit-slot-offset index slot)))
      (setf (djot--node-beg entry) (- (djot--node-beg entry) shift)
            (djot--node-end entry) (- (djot--node-end entry) shift)))
    (setq slot (1+ slot))))

(defun djot--edit-overwrite (index slot entries delta &optional paths)
  "Install ENTRIES into INDEX from SLOT, deferring DELTA past the last one.
Invalidate replaced entries from PATHS and preserve each old pivot shift."
  (unless (zerop delta)
    (djot--edit-shift index (+ slot (length entries) -1) delta))
  (dolist (entry entries)
    (let ((old (aref index slot)))
      (when paths (remhash old paths))
      (setf (djot--node-shift entry) (djot--node-shift old))
      (aset index slot entry))
    (setq slot (1+ slot))))

(defun djot--edit-prepare-prose (cache slot last delta)
  "Replace SLOT through LAST in CACHE with checked ordinary paragraphs.
DELTA is the length change not already applied to the indexes.
Only `djot--edit-commit-prose' may install the returned `djot--prose-change'."
  (let ((index (djot--cache-index cache))
        (cblocks (djot--cache-blocks cache))
        (cchunks (djot--cache-chunks cache)))
    (when-let* ((left (aref index slot))
                (right (aref index last))
                (rule (djot--range-rule left))
                ((eq (djot--rule-kind rule) 'paragraph))
                (count (1+ (- last slot)))
                (beg (+ (djot--range-beg left)
                        (djot--edit-slot-offset index slot)))
                (end (+ (djot--range-end right) delta
                        (djot--edit-slot-offset index last)))
                ;; Only an edit reaching EOF can consume the final LF.
                ;; Elsewhere the suffix starts beyond an untouched LF.
                (limit (cond ((>= end (1- (point-max))) (point-max))
                             ((eq (char-after end) ?\n) (1+ end))))
                (block-slot (djot--edit-prose-block
                             cblocks beg (- limit delta) count))
                ((djot--edit-prose-compatible-p cache slot last block-slot))
                (c0 (djot--range-chunk left))
                (c1 (djot--range-chunk right))
                (parts (djot--edit-read-prose cache beg limit rule c0 c1)))
      (let ((new-evs (djot--prose-parts-events parts))
            (new-ranges (djot--prose-parts-ranges parts))
            (new-blocks (djot--prose-parts-blocks parts))
            (paths (djot--cache-paths cache))
            (hmeta (djot--cache-hmeta cache)))
        (if (= count (length new-ranges))
            (progn
              (djot--edit-localize index slot new-ranges)
              (djot--edit-localize cblocks block-slot new-blocks)
              (djot--make-prose-change
               cchunks index cblocks paths hmeta beg limit
               (djot--make-prose-patch
                slot block-slot c0 delta new-evs new-ranges new-blocks)))
          (when paths (setq paths (copy-hash-table paths)))
          (when hmeta (setq hmeta (copy-hash-table hmeta)))
          (let ((cdelta (- (length new-ranges) count)))
            (djot--make-prose-change
             (djot--edit-splice-chunks cchunks c0 count new-evs)
             (djot--edit-resize index slot count new-ranges delta nil cdelta)
             (djot--edit-resize
              cblocks block-slot count new-blocks delta paths nil hmeta)
             paths hmeta beg limit nil)))))))

(defun djot--edit-commit-prose (cache change)
  "Publish CHANGE into CACHE in one step, or rebuild if preparation failed."
  (if (not change)
      (or (djot--edit-sync-peer) (djot--edit-rebuild))
    (let ((chunks (djot--prose-change-chunks change))
          (next-index (djot--prose-change-index change))
          (next-blocks (djot--prose-change-blocks change))
          (paths (djot--prose-change-paths change))
          (hmeta (djot--prose-change-hmeta change))
          (beg (djot--prose-change-beg change))
          (limit (djot--prose-change-limit change))
          (patch (djot--prose-change-patch change))
          (inhibit-quit t))
      (when patch
        (let ((i (djot--prose-patch-c0 patch))
              (delta (djot--prose-patch-delta patch)))
          (dolist (ev (djot--prose-patch-events patch))
            (aset chunks i ev)
            (setq i (1+ i)))
          (djot--edit-overwrite
           next-index (djot--prose-patch-slot patch)
           (djot--prose-patch-ranges patch) delta)
          (djot--edit-overwrite
           next-blocks (djot--prose-patch-block-slot patch)
           (djot--prose-patch-blocks patch) delta paths)))
      (setf (djot--cache-chunks cache) chunks
            (djot--cache-index cache) next-index
            (djot--cache-blocks cache) next-blocks
            (djot--cache-paths cache) paths
            (djot--cache-hmeta cache) hmeta
            (djot--cache-result cache) nil
            (djot--cache-headings cache) nil
            (djot--cache-dirty cache) nil
            (djot--cache-span cache) nil
            (djot--cache-tick cache) (buffer-chars-modified-tick))
      (when-let* ((state (djot--cache-damage cache))
                  (start (djot--damage-beg state)))
        (setf (djot--damage-beg state) (min start beg)
              (djot--damage-end state) (max (djot--damage-end state) limit)
              (djot--damage-shift state) 0)))))

(defun djot--edit-remove-prose (cache slot last delta)
  "Include an adjacent paragraph in CACHE when SLOT..LAST vanish by DELTA.
Keep a surviving neighbor to anchor the window, or return nil to rebuild."
  (or (and (> slot 0)
           (djot--edit-prepare-prose cache (1- slot) last delta))
      (and (< (1+ last) (length (djot--cache-index cache)))
           (djot--edit-prepare-prose cache slot (1+ last) delta))))

(defun djot--edit-try-repartition (cache)
  "Repartition one dirty paragraph in CACHE after normal reparse failed.
The change hook has already shifted both indexes."
  (when-let* ((dirty (djot--cache-dirty cache))
              (slot (car dirty))
              ((not (cdr dirty)))
              (range (aref (djot--cache-index cache) slot))
              ((eq (djot--rule-kind (djot--range-rule range)) 'paragraph)))
    (if (= (djot--range-beg range) (djot--range-end range))
        (djot--edit-remove-prose cache slot slot 0)
      (djot--edit-prepare-prose cache slot slot 0))))

(defun djot--edit-try-span (cache)
  "Locate a replacement in CACHE's original indexes before shifting the suffix.
An edit starting on a separator needs the paragraph to its left too."
  (let* ((span (djot--cache-span cache))
         (tick (djot--span-tick span))
         (beg (djot--span-beg span))
         (end (djot--span-end span))
         (delta (djot--span-delta span))
         (index (djot--cache-index cache)))
    (when-let* (((eq tick (buffer-chars-modified-tick)))
                (first (djot--edit-locate index beg))
                (final (or (djot--edit-locate index end)
                           (and (= (+ end delta) (point-max))
                                (djot--edit-locate index (1- end)))))
                (last (car final))
                (right-end (+ (cdr final)
                              (djot--range-end (aref index last))))
                (left (aref index (car first)))
                (left-beg (+ (cdr first) (djot--range-beg left)))
                (slot (if (< beg left-beg) (1- (car first)) (car first)))
                ((and (>= slot 0) (or (< slot last) (> end right-end)))))
      ;; Deleting from the start of the first paragraph past the last leaves
      ;; no text in SLOT..LAST, so borrow an adjacent surviving paragraph.
      (if (and (= (+ end delta) beg)
               (= beg left-beg)
               (>= end right-end))
          (djot--edit-remove-prose cache slot last delta)
        (djot--edit-prepare-prose cache slot last delta)))))

;;;; Refreshing and publishing dirty ranges

(defun djot--edit-trim-tail (cache range beg end)
  "Exclude trailing LFs from dirty paragraph RANGE at BEG..END in CACHE.
The block owns the first LF.  Both indexes already account for the
total edit length, so their deferred suffix shifts stay unchanged."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char end)
      (skip-chars-backward "\n" beg)
      (let* ((cut (point))
             (blocks (djot--cache-blocks cache))
             (slot (djot--edit-containing blocks beg end))
             (block (aref blocks slot))
             (limit (djot--buf-include-lf end))
             (inhibit-quit t))
        (setf (djot--range-end range) (+ (djot--range-end range) (- cut end))
              (djot--block-end block)
              (+ (djot--block-end block) (- (1+ cut) limit)))
        cut))))

(defun djot--edit-table-block (cache beg)
  "Return the top-level table block starting at BEG in CACHE, or nil.
A table with preceding attribute lines needs the wider source slice."
  (when-let* ((blocks (djot--cache-blocks cache))
              (hit (djot--edit-locate blocks (1+ beg)))
              (block (aref blocks (car hit)))
              ((= beg (+ (cdr hit) (djot--block-beg block)))))
    block))

(defun djot--edit-publish-ranges
    (cache replacements change heading-hit prepared)
  "Atomically install validated REPLACEMENTS into CACHE.
Apply any deferred auto-ID CHANGE, HEADING-HIT and PREPARED path."
  (let ((chunks (djot--cache-chunks cache))
        (ctx (djot--cache-context cache))
        (inhibit-quit t))
    (dolist (replacement replacements)
      (let ((range (car replacement)))
        (aset chunks (djot--range-chunk range) (cdr replacement))
        (setf (djot--range-dirty range) nil)))
    (when change
      (pcase-let ((`(,state ,old-id ,new-id) change)
                  (used-ids (djot--ctx-used-ids ctx)))
        (remhash old-id used-ids)
        (puthash new-id 1 used-ids)
        (setf (djot--heading-state-id state) new-id)))
    (when heading-hit
      (setf (djot--cache-def-gen cache)
            (1+ (or (djot--cache-def-gen cache) 0))))
    (when (and heading-hit (null (djot--cache-refs cache)))
      (setf (djot--cache-refs cache) 'stale-links))
    (when prepared
      (djot--source-store cache (car prepared) (cdr prepared)))
    (setf (djot--cache-result cache) nil
          (djot--cache-headings cache) nil
          (djot--cache-dirty cache) nil)))

(defun djot--edit-refresh-ranges (cache &optional path-pos)
  "Refresh dirty ranges in CACHE if every replacement succeeds.
For a path query at PATH-POS, collect rows while reading the table.
Return nil on failure, leaving event chunks and dirty queue intact."
  (let ((dirty (djot--cache-dirty cache))
        (index (djot--cache-index cache))
        (chunks (djot--cache-chunks cache))
        replacements id-change prepared heading-hit failed)
    (while (and dirty (not failed))
      (let* ((slot (pop dirty))
             (range (aref index slot))
             (shift (djot--edit-slot-offset index slot))
             (cid (djot--range-chunk range))
             (rule (djot--range-rule range))
             (kind (djot--rule-kind rule))
             (beg (+ (djot--range-beg range) shift))
             (raw-end (+ (djot--range-end range) shift))
             ;; Trimming borrowed trailing LFs preserves index invariants
             ;; even if reparsing fails and falls back to try-repartition.
             (end (if (and (eq kind 'paragraph)
                           (< beg raw-end)
                           (eq (char-before raw-end) ?\n))
                      (djot--edit-trim-tail cache range beg raw-end)
                    raw-end))
             (tblock (and path-pos (eq kind 'table)
                          (<= beg path-pos end)
                          (djot--edit-table-block cache beg)))
             (pair (djot--edit-reparse
                    cache beg end (aref chunks cid) rule
                    (not (null tblock)) (null id-change))))
        (if (not pair)
            (setq failed t)
          (push (cons range (car pair)) replacements)
          (when tblock
            (setq prepared (cons tblock (cdr pair))))
          (when (eq kind 'heading)
            (setq heading-hit t)
            (when (cdr pair)
              (setq id-change (cdr pair)))))))
    (unless failed
      (djot--edit-publish-ranges
       cache replacements id-change heading-hit prepared)
      t)))

;;;; Peer-buffer cache sync and refresh entry

(defun djot--edit-clone-nodes (old-vec)
  "Return a 0-shift copy of node vector OLD-VEC."
  (let* ((n (length old-vec))
         (offsets (make-vector n 0))
         (out (make-vector n nil)))
    (djot--edit-expand-offsets old-vec offsets 0 n 0)
    (dotimes (i n)
      (let ((old (aref old-vec i))
            (off (aref offsets i)))
        (let ((copy (copy-sequence old)))
          (setf (djot--node-beg copy) (+ off (djot--node-beg old))
                (djot--node-end copy) (+ off (djot--node-end old))
                (djot--node-shift copy) 0)
          (aset out i copy))))
    out))

(defun djot--edit-clone-cache (peer)
  "Clone clean `djot--cache' PEER into `djot--edit-cache' for this buffer."
  (let* ((old-blocks (djot--cache-blocks peer))
         (nb (length old-blocks))
         (new-blocks (djot--edit-clone-nodes old-blocks))
         (old-paths (djot--cache-paths peer))
         (new-paths (and old-paths (> (hash-table-count old-paths) 0)
                         (make-hash-table :test #'eq
                                          :size (hash-table-count old-paths))))
         (old-hmeta (djot--cache-hmeta peer))
         (new-hmeta (and old-hmeta (> (hash-table-count old-hmeta) 0)
                         (make-hash-table :test #'eq
                                          :size (hash-table-count old-hmeta))))
         (old-index (djot--cache-index peer))
         (ni (length old-index))
         (new-index (djot--edit-clone-nodes old-index))
         (pctx (djot--cache-context peer))
         (new-ctx (copy-sequence pctx)))
    (setf (djot--ctx-used-ids new-ctx)
          (copy-hash-table (djot--ctx-used-ids pctx)))
    (dotimes (i nb)
      (let* ((ob (aref old-blocks i))
             (nb-entry (aref new-blocks i))
             (oitems (djot--block-items ob)))
        (when oitems
          (let ((nitems (djot--edit-clone-nodes oitems)))
            (when new-paths
              (dotimes (j (length oitems))
                (when-let* ((d (gethash (aref oitems j) old-paths)))
                  (puthash (aref nitems j) d new-paths))))
            (setf (djot--block-items nb-entry) nitems)))
        (when new-paths
          (when-let* ((d (gethash ob old-paths)))
            (puthash nb-entry d new-paths)))
        (when new-hmeta
          (when-let* ((hm (gethash ob old-hmeta)))
            (puthash nb-entry hm new-hmeta)))))
    (dotimes (i ni)
      (let* ((nrng (aref new-index i))
             (rule (djot--range-rule nrng)))
        (when (and rule (eq (djot--rule-kind rule) 'heading))
          (let ((nrule (copy-sequence rule)))
            (setf (djot--rule-extra nrule)
                  (copy-sequence (djot--rule-extra rule))
                  (djot--range-rule nrng) nrule)))))
    (let ((damage (djot--edit-rebuilt-damage djot--edit-cache new-blocks)))
      (setq djot--edit-cache
            (djot--make-cache
             :owner (current-buffer) :tick (djot--cache-tick peer)
             :context new-ctx :blocks new-blocks :index new-index
             :chunks (copy-sequence (djot--cache-chunks peer))
             :tail (djot--cache-tail peer) :result (djot--cache-result peer)
             :paths new-paths :hmeta new-hmeta :damage damage
             :refs (djot--cache-refs peer)
             :headings (djot--cache-headings peer)
             :def-gen (djot--cache-def-gen peer))))))

(defun djot--edit-sync-peer ()
  "Adopt a clean cache from a buffer sharing this buffer's text, or nil."
  (when (not (buffer-narrowed-p))
    (let* ((self (current-buffer))
           (root (or (buffer-base-buffer self) self))
           (tick (buffer-chars-modified-tick))
           (cands (if (eq self root) nil (list root)))
           donor)
      (dolist (buf (buffer-list))
        (when (and (not (eq buf self))
                   (not (eq buf root))
                   (eq (buffer-base-buffer buf) root))
          (push buf cands)))
      (while (and cands (not donor))
        (let* ((buf (pop cands))
               (pc (and (buffer-live-p buf)
                        (buffer-local-value 'djot-incremental-mode buf)
                        (buffer-local-value 'djot--edit-cache buf))))
          (when (and pc (eq (djot--cache-owner pc) buf))
            (when (and (or (eq (djot--cache-tick pc) tick)
                           (djot--cache-span pc))
                       (or (djot--cache-dirty pc)
                           (not (eq (djot--cache-tick pc) tick))))
              (with-current-buffer buf
                (save-excursion
                  (save-restriction
                    (widen)
                    (let ((case-fold-search nil))
                      (when (eq (djot--cache-tick pc) tick)
                        (unless (djot--edit-refresh-ranges pc)
                          (when-let* ((ch (djot--edit-try-repartition pc)))
                            (djot--edit-commit-prose pc ch))))
                      (when (and (not (eq (djot--cache-tick pc) tick))
                                 (djot--cache-span pc))
                        (when-let* ((ch (djot--edit-try-span pc)))
                          (djot--edit-commit-prose pc ch))))))))
            (setq pc (buffer-local-value 'djot--edit-cache buf))
            (when (and pc
                       (eq (djot--cache-owner pc) buf)
                       (eq (djot--cache-tick pc) tick)
                       (null (djot--cache-dirty pc)))
              (setq donor pc)))))
      (when donor
        (djot--edit-clone-cache donor)))))

(defun djot--edit-refresh (&optional path-pos)
  "Refresh dirty ranges, optionally for a path query at PATH-POS.
Rebuild when a dependency or boundary changed."
  (save-match-data
    (let ((cache (djot--edit-live-cache)))
      (cond
       ((not cache)
        (or (djot--edit-sync-peer) (djot--edit-rebuild)))
       ((not (eq (djot--cache-tick cache) (buffer-chars-modified-tick)))
        ;; A cross-range replacement still refers to the pre-edit indexes.
        (if (djot--cache-span cache)
            (djot--edit-commit-prose cache (djot--edit-try-span cache))
          (or (djot--edit-sync-peer) (djot--edit-rebuild))))
       ((djot--cache-dirty cache)
        (unless (djot--edit-refresh-ranges cache path-pos)
          (djot--edit-commit-prose
           cache (djot--edit-try-repartition cache))))))))

;;;; Point queries and range traversal

(defun djot--source-emit (src obs)
  "Emit blocks of SRC to the source observer OBS."
  (let* ((parser (djot--make-parser src nil obs))
         (ctx (djot-parser--ctx parser))
         (blocks (djot-parser--blocks parser)))
    (djot--emit-ir-range blocks 0 (length blocks) ctx nil
                         (djot-parser--state parser))
    ;; Include unreferenced notes independently of rendered note order.
    (maphash (lambda (_ body)
               (when (> (length body) 0)
                 (djot--emit-ir-range body 0 (length body) ctx nil nil)))
             (djot--ctx-footnotes ctx))))

(defun djot--source-index (beg end type)
  "Build (ROOT . DESCENDANTS) source tree for BEG..END of TYPE."
  (djot--source-collect (buffer-substring-no-properties beg end)
                        type #'djot--source-emit))

(defun djot--source-describe (row base &optional block)
  "Return a fresh description of ROW relative to BASE, or extend BLOCK."
  (let ((result (or block (list :type (djot--srow-type row)
                                :beg (+ base (djot--srow-beg row))
                                :end (+ base (djot--srow-end row))))))
    (when row
      (when-let* ((open-end (djot--srow-open-end row)))
        (setq result (plist-put result :open
                                (cons (+ base (djot--srow-beg row))
                                      (+ base open-end)))))
      (when-let* ((close-beg (djot--srow-close-beg row)))
        (setq result (plist-put result :close
                                (cons (+ base close-beg)
                                      (+ base (djot--srow-end row)))))))
    result))

(defun djot--source-next (index pos)
  "Return the first slot in INDEX starting after POS, or its length."
  (let ((lo 0) (hi (length index)))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (<= (djot--srow-beg (aref index mid)) pos)
            (setq lo (1+ mid))
          (setq hi mid))))
    lo))

(defun djot--source-path (block data &optional item-base)
  "Find the path in BLOCK using DATA, relative to ITEM-BASE if given."
  (let* ((base (or item-base (plist-get block :beg))) (pos (- (point) base))
         (index (cdr data)) (lo (djot--source-next index pos)) path)
    ;; A predecessor that already ended can still have an enclosing parent.
    (let ((slot (and (> lo 0) (1- lo))))
      (while slot
        (let ((row (aref index slot)))
          (when (< pos (djot--srow-end row))
            (push (djot--source-describe row base) path))
          (setq slot (djot--srow-parent row)))))
    (cons (djot--source-describe (car data) base block) path)))

(defun djot--source-data (beg end type key)
  "Read BEG..END of TYPE, caching by block identity when KEY is non-nil."
  (let* ((cache (and key djot--edit-cache))
         (paths (and cache (djot--cache-paths cache)))
         (data (and paths (gethash key paths))))
    (unless data
      (setq data (djot--source-index beg end type))
      (when cache (djot--source-store cache key data)))
    data))

(defun djot--source-query (block &optional key)
  "Read the path at point using the source index for BLOCK and KEY."
  (let ((base (plist-get block :beg)))
    (if-let* ((items (and key (djot--block-items key))))
        (let* ((hit (djot--edit-locate items (1+ (- (point) base))))
               (item (and hit (aref items (car hit))))
               (beg (and item (+ base (cdr hit) (djot--block-beg item)))))
          ;; Separators between items still belong to the outer list.
          (if (and beg (<= beg (point)))
              (djot--source-path
               block (djot--source-data
                      beg (+ base (cdr hit) (djot--block-end item))
                      'list item)
               beg)
            (list block)))
      (djot--source-path
       block (djot--source-data base (plist-get block :end)
                                (plist-get block :type) key)))))

(defun djot--map-source-blocks (beg end function &optional items offset)
  "Call FUNCTION with `(BASE DATA)' for blocks touching BEG..END.
Optional sub-block vector ITEMS and base OFFSET recurse into list items.
The caller has already refreshed both position indexes.  FUNCTION borrows
private rows for this call only.  They can be reused on the next edit."
  (let* ((index (or items (djot--cache-blocks djot--edit-cache)))
         (offset (or offset 0))
         (pos (- beg offset)) (limit (- end offset)) hit)
    (while (and (< pos limit)
                (setq hit (djot--edit-locate index (1+ pos))))
      (let* ((key (aref index (car hit)))
             (base (+ offset (cdr hit) (djot--block-beg key))))
        (setq pos (+ (cdr hit) (djot--block-end key)))
        (when (< base end)
          (if-let* ((sub (djot--block-items key)))
              (djot--map-source-blocks beg end function sub base)
            (funcall function base
                     (djot--source-data base (+ pos offset)
                                        (djot--block-type key) key))))))))

(defun djot--block-lookup (pos offset &optional with-path)
  "Look up POS, adding OFFSET to reported positions.
WITH-PATH requests a cached source path in the current full buffer."
  ;; Block intervals exclude their ends, even when the next block starts
  ;; exactly there.  Editing instead includes an insertion at either edge.
  (let ((blocks (djot--cache-blocks djot--edit-cache)))
    (when-let* ((hit (djot--edit-locate blocks (1+ pos)))
                (block (aref blocks (car hit)))
                (beg (+ (cdr hit) (djot--block-beg block))))
      (when (<= beg pos)
        (let ((bounds (list :type (djot--block-type block) :beg (+ beg offset)
                            :end (+ (djot--block-end block) (cdr hit) offset))))
          (if with-path (djot--source-query bounds block) bounds))))))

(defun djot--cached-block (&optional with-path)
  "Refresh the full buffer and look up point, optionally WITH-PATH."
  (djot--edit-refresh (and with-path (not (eobp)) (point)))
  (djot--block-lookup (point) 0 with-path))

;;;; Minor mode and public snapshot API

(defun djot--edit-clear ()
  "Release the current buffer's ranges and cached events."
  (setq djot--edit-cache nil))

;;;###autoload
(define-minor-mode djot-incremental-mode
  "Cache Djot parsing for repeated queries and previews in this buffer.
A whole-buffer call to `djot-buffer-events', `djot-block-at-point' or
`djot-render-buffer' builds the cache on demand.  Disabling this mode
releases the buffer's cache without invalidating previous snapshots."
  :lighter nil
  (djot--edit-clear)
  (if djot-incremental-mode
      (progn
        (add-hook 'before-change-functions #'djot--edit-before nil t)
        ;; Publish the pending interval before JIT Lock marks stale text.
        (add-hook 'after-change-functions #'djot--edit-after -10 t))
    (remove-hook 'before-change-functions #'djot--edit-before t)
    (remove-hook 'after-change-functions #'djot--edit-after t)))

(defun djot--edit-take-damage ()
  "Consume the pending half-open source interval, or nil if unchanged.
Call outside change hooks.  The first read or a missed edit covers the
accessible buffer.  A narrowed read never consumes whole-buffer changes."
  (save-match-data
    (if (or (not djot-incremental-mode) (buffer-narrowed-p))
        (cons (point-min) (point-max))
      (let ((case-fold-search nil))
        (djot--edit-refresh))
      (let* ((cache djot--edit-cache)
             (state (djot--cache-damage cache)))
        (if (not state)
            (progn
              (setf (djot--cache-damage cache)
                    (djot--make-damage
                     (buffer-chars-modified-tick) nil nil 0))
              (cons (point-min) (point-max)))
          (when (djot--damage-beg state)
            (prog1 (cons (djot--damage-beg state) (djot--damage-end state))
              (setf (djot--damage-beg state) nil
                    (djot--damage-end state) nil))))))))

;;;###autoload
(defun djot-buffer-events ()
  "Return read-only Djot events for the accessible text in document order.
Without `djot-incremental-mode' or while narrowed, parse independently.
Otherwise unchanged blocks can be shared between snapshots.  A later
edit does not change the value of a previously returned snapshot."
  (save-match-data
    (if (or (not djot-incremental-mode) (buffer-narrowed-p))
        (djot-parse (buffer-substring-no-properties (point-min) (point-max)))
      (let ((case-fold-search nil))
        (djot--edit-refresh)
        (let ((cache djot--edit-cache))
          (or (djot--cache-result cache)
              (setf (djot--cache-result cache)
                    (let* ((chunks (djot--cache-chunks cache))
                           (result (djot--cache-tail cache))
                           (i (length chunks)))
                      (while (> i 0)
                        (setq i (1- i)
                              result (append (aref chunks i) result)))
                      result))))))))

;;;###autoload
(defun djot-block-at-point ()
  "Return the top-level Djot block at point as (:type TYPE :beg BEG :end END).
BEG and END are absolute buffer positions, even when narrowed.  The
half-open range includes attached attributes and the final newline
when present.  Return nil on separators or at `point-max'.
A narrowed buffer is an independent document.  With `djot-incremental-mode'
enabled, the first whole-buffer query builds a reusable block index."
  (save-match-data
    (let ((case-fold-search nil))
      (if (and djot-incremental-mode (not (buffer-narrowed-p)))
          (djot--cached-block)
        (let ((source (current-buffer)) (offset (1- (point-min)))
              (pos (point)))
          (with-temp-buffer
            (insert-buffer-substring-no-properties source)
            (djot--edit-rebuild)
            (djot--block-lookup (- pos offset) offset)))))))

;;;###autoload
(defun djot-source-path-at-point ()
  "Return Djot source ranges at point, outermost first.
Each entry has :type, :beg and :end.  Optional :open and :close are
\(BEG . END) pairs for the opening marker and closing suffix.  All ranges
use absolute character positions with exclusive ends.  Return nil on
top-level separators and at the end of the accessible text.
With `djot-incremental-mode', cache paths per queried top-level block.
Narrowed text is an independent document."
  (save-match-data
    (let ((case-fold-search nil))
      (if (and djot-incremental-mode (not (buffer-narrowed-p)))
          (djot--cached-block t)
        (when-let* ((block (djot-block-at-point)))
          (djot--source-query block))))))

(defun djot--map-buffer-source-blocks (beg end fn &optional widen)
  "Call FN with `(BASE DATA)' for source blocks overlapping BEG..END.
When WIDEN is non-nil, query the widened buffer; otherwise respect the
current narrowing and refresh the incremental cache when active."
  (save-excursion
    (save-match-data
      (let ((case-fold-search nil))
        (if (and djot-incremental-mode (or widen (not (buffer-narrowed-p))))
            (save-restriction
              (when widen (widen))
              (djot--edit-refresh)
              (djot--map-source-blocks beg end fn))
          (let ((source (current-buffer))
                (offset (if widen 0 (1- (point-min)))))
            (save-restriction
              (when widen (widen))
              (with-temp-buffer
                (insert-buffer-substring-no-properties source)
                (djot--edit-rebuild)
                (djot--map-source-blocks
                 (- beg offset) (- end offset)
                 (lambda (base data)
                   (with-current-buffer source
                     (funcall fn (+ base offset) data))))))))))))

;;;; Document headings

(defun djot--edit-heading-meta (beg end)
  "Return `[LEVEL REL-POS TITLE]' for heading block BEG..END."
  (let* ((text (buffer-substring-no-properties beg end))
         (blocks (car (djot--block-parse text)))
         (ir (aref blocks 0))
         (hm (djot--ir-meta ir)))
    (vector (djot--heading-meta-level hm)
            (djot--ir-beg ir)
            (djot--slices-text text (djot--heading-meta-slices hm) " "))))

(defun djot--edit-heading (beg end &optional offset block)
  "Read [LEVEL POSITION TITLE END] from a known heading block at BEG..END.
POSITION points at the first #, adjusted by OFFSET for a temporary
buffer.  When BLOCK is non-nil and OFFSET is nil, cache block-relative
metadata in `djot--cache-hmeta'."
  (let* ((adj (or offset 0))
         (cache (and block (null offset) djot--edit-cache))
         (hmeta (and cache (djot--cache-hmeta cache)))
         (meta (or (and hmeta (gethash block hmeta))
                   (let ((m (djot--edit-heading-meta beg end)))
                     (when cache
                       (unless hmeta
                         (setq hmeta (make-hash-table :test #'eq))
                         (setf (djot--cache-hmeta cache) hmeta))
                       (puthash block m hmeta))
                     m))))
    (vector (aref meta 0)
            (+ adj beg (aref meta 1))
            (aref meta 2)
            (+ adj end))))

(defun djot--edit-headings (&optional offset)
  "Collect a vector of [LEVEL POSITION TITLE END] records shifted by OFFSET."
  (let* ((blocks (djot--cache-blocks djot--edit-cache))
         (n (length blocks))
         (offsets (make-vector n 0))
         headings)
    (djot--edit-expand-offsets blocks offsets 0 n 0)
    (dotimes (i n)
      (let ((block (aref blocks i)))
        (when (eq (djot--block-type block) 'heading)
          (let ((shift (aref offsets i)))
            (push (djot--edit-heading (+ shift (djot--block-beg block))
                                      (+ shift (djot--block-end block))
                                      offset block)
                  headings)))))
    (vconcat (nreverse headings))))

(defun djot--copy-headings (vec &optional with-end)
  "Return fresh heading lists from VEC, appending block end when WITH-END."
  (let ((i (length vec))
        out)
    (while (> i 0)
      (setq i (1- i))
      (let ((h (aref vec i)))
        (push (if with-end
                  (list (aref h 0) (aref h 1) (aref h 2) (aref h 3))
                (list (aref h 0) (aref h 1) (aref h 2)))
              out)))
    out))

(defun djot--headings (&optional with-end)
  "Return fresh (LEVEL POSITION TITLE) records for accessible sections.
With WITH-END, append the exclusive block end for structural editing."
  (save-excursion
    (save-match-data
      (let ((case-fold-search nil))
        (if (and djot-incremental-mode (not (buffer-narrowed-p)))
            (progn
              (djot--edit-refresh)
              (let ((cache djot--edit-cache))
                (djot--copy-headings
                 (or (djot--cache-headings cache)
                     (setf (djot--cache-headings cache)
                           (djot--edit-headings)))
                 with-end)))
          (let ((source (current-buffer)) (offset (1- (point-min))))
            (with-temp-buffer
              (insert-buffer-substring-no-properties source)
              (djot--edit-rebuild)
              (djot--copy-headings (djot--edit-headings offset)
                                   with-end))))))))

(provide 'djot-incremental)
;;; djot-incremental.el ends here
