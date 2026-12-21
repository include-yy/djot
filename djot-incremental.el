;;; djot-incremental.el --- Djot buffer snapshots -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Enable `djot-incremental-mode' in a source buffer and call
;; `djot-buffer-events' to obtain a read-only snapshot in document order.
;; The single-pass block parser establishes native character boundaries.
;; Change hooks record edits in a single buffer-local cache struct, and
;; the next request reparses only affected paragraphs, tables or fenced
;; code bodies.  Structural and document-wide changes rebuild the index.

;;; Code:

(require 'cl-lib)
(require 'djot)

;; Shared [beg end shift] prefix for deferred-offset range and block indexes.
(cl-defstruct (djot--node (:type vector) (:constructor nil) (:copier nil))
  "Deferred-offset range/block prefix [BEG END SHIFT]."
  beg end shift)

(cl-defstruct (djot--rule (:type vector) (:copier nil)
                          (:constructor djot--make-rule
                           (kind links &optional slot extra single)))
  "Read-only reparse metadata for an editable range.
KIND is `paragraph', `attributed', `table', `code', `definition',
`item', or `quote'.  LINKS is the reference-table count at block entry.
SLOT is the container item index, if any.  EXTRA stores fence data for
`code', a layout signature for `table', or marker width for `item'.
SINGLE marks a single-line list item paragraph.
Ordinary paragraphs share a rule by identity only when the intervening
source cannot hide a dependency, such as a discarded block ID."
  kind links slot extra single)

(cl-defstruct (djot--range (:type vector) (:include djot--node) (:copier nil)
                           (:constructor djot--make-range
                            (beg end shift chunk rule dirty)))
  "Independently editable range [BEG END SHIFT CHUNK RULE DIRTY].
During container splitting, CHUNK holds (BEFORE . LAST) event list tails.
Before publication, `djot--edit-partition' replaces these bounds with
the zero-based slot in the cache's chunk vector."
  chunk rule dirty)

(cl-defstruct (djot--block (:type vector) (:include djot--node) (:copier nil)
                           (:constructor djot--make-block
                            (beg end shift type &optional items)))
  "Top-level block index entry [BEG END SHIFT TYPE ITEMS]."
  type items)

(cl-defstruct (djot--damage (:type vector) (:copier nil)
                            (:constructor djot--make-damage
                             (tick beg end shift)))
  "Pending font-lock damage interval [TICK BEG END SHIFT]."
  tick beg end shift)

(cl-defstruct (djot--span (:type vector) (:copier nil)
                          (:constructor djot--make-span
                           (tick beg end delta)))
  "Coalesced outer edit span [TICK BEG END DELTA]."
  tick beg end delta)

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

(cl-defstruct (djot--cache (:type vector) (:copier nil)
                           (:constructor djot--make-cache))
  "Per-buffer incremental parse and source-index cache.
CHUNKS is a vector of immutable event lists in document order, followed
by TAIL (closing sections and footnote bodies).  INDEX and BLOCKS are
sorted vectors whose entries begin with [beg end shift], where SHIFT
applies to the right half of a binary search below that pivot.
DAMAGE is [tick beg end shift] in post-edit coordinates, tracking length
changes not yet applied to the old block index."
  owner tick context blocks index chunks tail result paths
  dirty pending span damage refs)

(defsubst djot--block-has-items-p (block)
  "Return non-nil when top-level BLOCK carries a per-item index."
  (djot--block-items block))

(defvar-local djot--edit-cache nil
  "Active `djot--cache' for this buffer, or nil until first build.")

(defsubst djot--edit-live-cache ()
  "Return the buffer's cache when owned by the current buffer."
  (let ((c djot--edit-cache))
    (and c (eq (djot--cache-owner c) (current-buffer)) c)))

;;;; Deferred invalidation of source-based highlighting

(defun djot--edit-note-change (cache beg end delta index slot)
  "Merge a change at BEG..END with length difference DELTA in CACHE.
Include the shifted block or definition paragraph at SLOT in INDEX."
  (let ((state (djot--cache-damage cache)))
    (if (djot--damage-tick state)
        ;; No corresponding before-change notification.
        (setf (djot--cache-damage cache) nil)
      (when (and (djot--cache-tick cache) slot)
        (let ((entry (aref index slot))
              (offset (cdr (djot--edit-locate index slot t))))
          (setq beg (+ offset (djot--node-beg entry))
                end (+ offset (djot--node-end entry)))))
      (setf (djot--damage-tick state) (buffer-chars-modified-tick)
            (djot--damage-beg state) (min beg (or (djot--damage-beg state) beg))
            (djot--damage-end state)
            (max end (+ (or (djot--damage-end state) 0) delta)))
      (unless (djot--cache-tick cache)
        (setf (djot--damage-shift state)
              (+ (djot--damage-shift state) delta))))))

(defsubst djot--code-raw-p (info)
  "Return non-nil when code fence INFO designates a raw block."
  (and (> (length info) 1) (= (aref info 0) ?=)))

(defun djot--edit-code-fence-compatible-p (old new)
  "Return non-nil when NEW fence matches OLD delimiter, indent and kind."
  (and new
       (eq (car old) (car new))
       (= (cadr old) (cadr new))
       (= (nth 3 old) (nth 3 new))
       (eq (djot--code-raw-p (nth 2 old))
           (djot--code-raw-p (nth 2 new)))))

(defun djot--edit-code-safe-p (cache slot beg end rule)
  "Return non-nil if edited BEG..END in CACHE code SLOT has stable bounds.
RULE carries the original code fence specification."
  (let* ((index (djot--cache-index cache))
         (range (aref index slot))
         (shift (cdr (djot--edit-locate index slot t)))
         (rbeg (+ shift (djot--range-beg range)))
         (rend (+ shift (djot--range-end range)))
         (fence (djot--rule-extra rule)))
    (when (and (< rbeg rend) (eq (char-before rend) ?\n))
      (save-excursion
        (goto-char rbeg)
        (let* ((olend (line-end-position))
               (open-end (1+ olend)))
          (when (<= open-end rend)
            (let* ((cr (and (> olend rbeg) (eq (char-before olend) ?\r)))
                   (open-line (buffer-substring-no-properties
                               rbeg (if cr (1- olend) olend)))
                   (new-fence (djot--code-fence-match open-line)))
              (when (djot--edit-code-fence-compatible-p fence new-fence)
                (if (< end open-end)
                    t
                  (let ((ch (car fence))
                        (cnt (cadr fence))
                        (ok t))
                    (goto-char (max open-end beg))
                    (beginning-of-line)
                    (while (and ok (< (point) rend)
                                (or (<= (point) end)
                                    (= (point) (max open-end beg))))
                      (let* ((lb (point))
                             (le (min (line-end-position) rend))
                             (lcr (and (> le lb) (eq (char-before le) ?\r)))
                             (line (buffer-substring-no-properties
                                    lb (if lcr (1- le) le))))
                        (when (djot--code-fence-close-p
                               line ch cnt 0 (length line))
                          (setq ok nil)))
                      (forward-line 1))
                    ok))))))))))

(defun djot--edit-heading-safe-p (cache slot rule)
  "Return non-nil if edited heading SLOT in CACHE stays single-line with RULE."
  (when (not (eq (djot--cache-refs cache) t))
    (let* ((index (djot--cache-index cache))
           (range (aref index slot))
           (shift (cdr (djot--edit-locate index slot t)))
           (rbeg (+ shift (djot--range-beg range)))
           (rend (+ shift (djot--range-end range))))
      (when (< rbeg rend)
        (let* ((raw (buffer-substring-no-properties rbeg rend))
               (rlen (length raw))
               (cr (and (> rlen 0) (= (aref raw (1- rlen)) ?\r)))
               (line (if cr (substring raw 0 (1- rlen)) raw))
               (state (djot--rule-extra rule)))
          (and (not (string-search "\n" line))
               (not (string-search "][" line))
               (= (djot--scan-hspace line 0 (length line)) (aref state 1))
               (let ((match (djot--heading-match line)))
                 (and match (= (car match) (aref state 0))))))))))

(defun djot--edit-provisional-damage (beg end)
  "Return a safe local repaint interval for BEG..END, or nil if uncertain.
Called after the change hook in the widened buffer.  Do not refresh or
consume damage here.  The next fontification checks the final extent."
  (when-let* ((cache (djot--edit-live-cache))
              (state (djot--cache-damage cache))
              (start (djot--damage-beg state))
              (dirty (djot--cache-dirty cache))
              (slot (car dirty))
              (_ (and (djot--cache-tick cache) (not (cdr dirty))))
              (rule (djot--range-rule (aref (djot--cache-index cache) slot))))
    ;; Definition edits passed both line checks.  Code and heading ranges
    ;; verify their opener lines; ordinary paragraphs trust single-line
    ;; edits past the first word on lines that cannot open another block.
    (when (or (memq (djot--rule-kind rule) '(definition item quote))
              (and (eq (djot--rule-kind rule) 'code)
                   (djot--edit-code-safe-p cache slot beg end rule))
              (and (eq (djot--rule-kind rule) 'heading)
                   (djot--edit-heading-safe-p cache slot rule))
              (and (eq (djot--rule-kind rule) 'paragraph)
                   (save-excursion
                     (goto-char beg)
                     (let ((lbol (line-beginning-position)))
                       (goto-char end)
                       (when (= (line-beginning-position) lbol)
                         (goto-char lbol)
                         (skip-chars-forward " \t" beg)
                         (and (not (memq (char-after) '(?\` ?~ ?: ?\{ ?\[)))
                              (progn
                                (skip-chars-forward "^ \t\n" beg)
                                (< (point) beg))))))))
      (cons start (djot--damage-end state)))))

(defun djot--edit-expand-offsets (index offsets lo hi offset)
  "Fill OFFSETS[LO..HI) with the pending shifts in INDEX.
Descend the same balanced partitions as `djot--edit-locate'.  Stack
depth depends on the logarithm of the block count, not document nesting."
  (when (< lo hi)
    (let* ((mid (/ (+ lo hi) 2))
           (shift (djot--node-shift (aref index mid))))
      (aset offsets mid offset)
      (djot--edit-expand-offsets index offsets lo mid offset)
      (djot--edit-expand-offsets index offsets (1+ mid) hi (+ offset shift)))))

(defun djot--edit-same-block-p (old new delta)
  "Do OLD shifted by DELTA and NEW have the same bounds and type?"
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

;;;; Building the editing indexes

(defun djot--edit-clear ()
  "Release the current buffer's ranges and cached events."
  (setq djot--edit-cache nil))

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

(defsubst djot--buf-blank-at-p (pos)
  "Return non-nil if the line starting at POS in the current buffer is blank."
  (goto-char pos)
  (skip-chars-forward " \t")
  (or (eolp)
      (and (eq (char-after) ?\r) (= (1+ (point)) (line-end-position)))))

(defun djot--buf-all-indented-p (beg end)
  "Return non-nil if all lines in BEG..END begin with horizontal space."
  (goto-char beg)
  (let ((ok t))
    (while (and ok (< (point) end))
      (if (djot--hspace-p (char-after))
          (forward-line 1)
        (setq ok nil)))
    ok))

(defun djot--buf-quote-lines-p (beg end)
  "Return non-nil if all lines in BEG..END start with `> ' or equal `>'."
  (goto-char beg)
  (let ((ok t))
    (while (and ok (< (point) end))
      (let ((eol (line-end-position)))
        (when (and (> eol (point)) (eq (char-before eol) ?\r))
          (setq eol (1- eol)))
        (if (and (eq (char-after) ?>)
                 (or (= (1+ (point)) eol) (eq (char-after (1+ (point))) ?\s)))
            (forward-line 1)
          (setq ok nil))))
    ok))

(defun djot--edit-read-lines (beg end &optional kind)
  "Read BEG..END as a vector of physical lines without trailing CR.
When KIND is `paragraph' or `quote', strip continuation indentation and
verified quote prefixes after the first line."
  (if (= beg end) (vector "")
    (save-excursion
      (goto-char beg)
      (let (lines)
        (while (< (point) end)
          (when (and lines (memq kind '(paragraph quote)))
            (when (and (eq kind 'quote)
                       (eq (char-after) ?>)
                       (< (1+ (point)) end)
                       (eq (char-after (1+ (point))) ?\s))
              (forward-char 2))
            (skip-chars-forward " \t" end))
          (let ((start (point)))
            (skip-chars-forward "^\n" end)
            (let ((stop (if (and (< (point) end) (> (point) start)
                                 (eq (char-before) ?\r))
                            (1- (point)) (point))))
              (push (if (= start stop) ""
                      (buffer-substring-no-properties start stop))
                    lines)))
          (when (< (point) end) (forward-char)))
        (vconcat (nreverse lines))))))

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

(defun djot--edit-prose-rule (beg links previous)
  "Reuse the rule of PREVIOUS across a blank separator before BEG.
LINKS is the current link count.  Offsets are zero during this build.
A discarded attribute can reserve a heading ID without emitting a block."
  (let ((rule (and previous (djot--range-rule previous))))
    (if (and rule (eq (djot--rule-kind rule) 'paragraph)
             (= links (djot--rule-links rule))
             (progn
               (goto-char (djot--range-end previous))
               (skip-chars-forward " \t\r\n" beg)
               (= (point) beg)))
        rule
      (djot--make-rule 'paragraph links))))

(defun djot--edit-range (ir blk-beg blk-end chunk opener links previous
                            &optional ctx)
  "Index top-level IR at BLK-BEG..BLK-END in buffer with event CHUNK.
OPENER is the first event in CHUNK.  LINKS is the link-table count at
block entry.  PREVIOUS is the previous editable range, if any.
CTX provides heading plain-text resolution for unique auto-IDs."
  (let* ((kind (djot--ir-kind ir))
         (body-beg (djot--buf-line-beg (1+ (djot--ir-beg ir))))
         beg finish rule)
    (cond
     ((and (eq kind 'heading)
           (let ((hm (djot--ir-meta ir)))
             (and (not (djot--heading-meta-nested-p hm))
                  (null (cdr (djot--heading-meta-slices hm)))))
           (or (= blk-end (point-max)) (djot--buf-blank-at-p blk-end))
           (< body-beg blk-end))
      (let* ((hm (djot--ir-meta ir))
             (level (djot--heading-meta-level hm))
             (explicit-id (djot--heading-meta-explicit-id hm))
             (sec-id (or explicit-id (djot--heading-meta-id hm)))
             (unique (or explicit-id
                         (and ctx
                              (let ((base (djot--slug-base
                                           (djot--heading-plain-text
                                            (djot--heading-meta-text hm)
                                            ctx))))
                                (and (not (string-empty-p base))
                                     (equal sec-id base)))))))
        (when unique
          (let ((indent (save-excursion
                          (goto-char body-beg)
                          (skip-chars-forward " \t" blk-end)
                          (- (point) body-beg))))
            (setq beg body-beg
                  finish blk-end
                  rule (djot--make-rule
                        'heading links nil
                        (vector level indent
                                (not (null explicit-id)) sec-id)))))))
     ((and (eq kind 'code)
           (djot--code-meta-closed-p (djot--ir-meta ir))
           (djot--ir-close-beg ir)
           (or (eq (car opener) 'raw-block) (eq (cadr opener) 'code-block)))
      (let* ((open-end (djot--buf-line-after body-beg))
             (close-beg (djot--buf-line-beg (1+ (djot--ir-close-beg ir))))
             (fence-end (if (and (> open-end body-beg)
                                 (eq (char-before open-end) ?\n))
                            (let ((e (1- open-end)))
                              (if (and (> e body-beg)
                                       (eq (char-before e) ?\r))
                                  (1- e) e))
                          open-end))
             (fence-line (buffer-substring-no-properties body-beg fence-end)))
        (when (<= open-end close-beg)
          (setq beg body-beg
                finish close-beg
                rule (djot--make-rule
                      'code links nil (djot--code-fence-match fence-line))))))
     ((and (eq kind 'table) (eq (car opener) 'start) (eq (cadr opener) 'table))
      (when (< body-beg blk-end)
        (goto-char body-beg)
        (skip-chars-forward " \t" blk-end)
        (when (eq (char-after) ?|)
          (setq beg body-beg
                finish blk-end
                rule (djot--make-rule
                      'table links nil (djot--edit-table-sig ir))))))
     ((and (eq kind 'paragraph) (eq (car opener) 'start)
           (eq (cadr opener) 'paragraph)
           (or (= blk-beg (point-min))
               (progn (goto-char blk-beg) (forward-line -1)
                      (djot--buf-blank-at-p (point))))
           (or (= blk-end (point-max)) (djot--buf-blank-at-p blk-end))
           (< body-beg blk-end)
           (not (djot--hspace-p (char-after body-beg))))
      (setq beg body-beg
            finish blk-end
            rule (if (= blk-beg body-beg)
                     (djot--edit-prose-rule beg links previous)
                   (djot--make-rule 'attributed links)))))
    (when rule
      ;; Deleting the final LF may join two blocks.  Code ranges
      ;; instead end at the beginning of the closing fence.
      (when (and (not (eq (djot--rule-kind rule) 'code))
                 (> finish beg)
                 (eq (char-before finish) ?\n))
        (setq finish (1- finish)))
      (djot--make-range beg finish 0 chunk rule nil))))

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
    (k k)))

(defun djot--edit-paragraph-end (anchor)
  "Return the closing cell of a direct plain paragraph after ANCHOR."
  (when (equal (cadr anchor) '(start paragraph nil))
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

(defun djot--edit-def-item-ranges (ir-blocks start limit slot anchor links)
  "Collect editable paragraph ranges for definition IR-BLOCKS[START..LIMIT).
Records item SLOT and LINKS count while advancing event ANCHOR.  Return
nil if the item contains non-paragraph blocks or lazy lines."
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
                 (offset (- pbeg line-beg))
                 (last (djot--edit-paragraph-end anchor)))
            (unless (and last (> offset 0)
                         (djot--buf-all-indented-p line-beg pend-after))
              (throw 'complex nil))
            (let ((ch (char-after pbeg)))
              (when (and ch (/= ch ?^)
                         (not (aref djot--subblock-starter-table ch)))
                (let ((pend (if (and (> pend-after pbeg)
                                     (eq (char-before pend-after) ?\n))
                                (1- pend-after) pend-after)))
                  (push (djot--make-range
                         pbeg pend 0 (cons anchor last)
                         (djot--make-rule 'definition links slot) nil)
                        ranges))))
            (setq anchor last idx (1+ idx)))))
      (and (equal (cadr anchor) '(end definition)) (nreverse ranges)))))

(defun djot--edit-definitions (ir-blocks cursor next links ev
                                   chunks-rev chunk-count ranges block)
  "Partition a top-level definition list using IR-BLOCKS[CURSOR..NEXT).
Record LINKS count and split EV into CHUNKS-REV/CHUNK-COUNT/RANGES,
keeping item coordinates relative to the public outer BLOCK."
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
                (unless (equal (car cur) '(start definition nil))
                  (throw 'unsupported nil))
                (push (djot--make-block (- ibeg base) (- iend base) 0 'list)
                      items)
                (dolist (r (djot--edit-def-item-ranges
                            ir-blocks (1+ idx) eidx slot cur links))
                  (push r parts))
                (setq cur (djot--edit-skip-event-block (cdr cur) 'definition)
                      idx (1+ eidx) slot (1+ slot))))
             (t (throw 'unsupported nil)))))
        (when parts
          (djot--edit-partition
           ev parts items chunks-rev chunk-count ranges))))))

(defun djot--edit-quote-parts (ir-blocks idx limit anchor links)
  "Collect (ANCHOR . PARTS) for a blockquote in IR-BLOCKS[IDX..LIMIT).
Each range rule records LINKS."
  (let (parts)
    (while (< idx limit)
      (let ((pir (aref ir-blocks idx)))
        (unless (and (eq (djot--ir-kind pir) 'paragraph)
                     (null (djot--ir-attrs pir)))
          (throw 'unsupported nil))
        (let* ((pbeg (1+ (djot--ir-beg pir)))
               (pend-after (djot--buf-ir-line-after
                            (djot--ir-beg pir) (djot--ir-end pir)))
               (pend (if (and (> pend-after pbeg)
                              (eq (char-before pend-after) ?\n))
                         (1- pend-after) pend-after))
               (last (djot--edit-paragraph-end anchor)))
          (unless (and last (not (aref djot--subblock-starter-table
                                       (char-after pbeg))))
            (throw 'unsupported nil))
          (push (djot--make-range
                 pbeg pend 0 (cons anchor last)
                 (djot--make-rule 'quote links) nil)
                parts)
          (setq anchor last idx (1+ idx)))))
    (cons anchor parts)))

(defun djot--edit-list-parts (ir-blocks idx limit anchor base links)
  "Collect (ANCHOR PARTS . ITEMS) for a list in IR-BLOCKS[IDX..LIMIT).
Item offsets are relative to BASE; each rule records LINKS count."
  (let ((slot 0) items parts)
    (while (< idx limit)
      (let ((iir (aref ir-blocks idx)))
        (unless (eq (djot--ir-kind iir) 'open-list-item)
          (throw 'unsupported nil))
        (let* ((eidx (djot--ir-end-idx iir))
               (ibeg (1+ (djot--ir-beg iir)))
               (iend (djot--buf-ir-line-after
                      (djot--ir-beg iir) (djot--ir-end iir)))
               (eol (progn (goto-char ibeg) (line-end-position)))
               (eol (if (and (> eol ibeg) (eq (char-before eol) ?\r))
                        (1- eol) eol))
               (line (buffer-substring-no-properties ibeg eol))
               (lm (and (= ibeg (line-beginning-position))
                        (djot--list-marker-match line)))
               (marker (and lm (djot--lm-body-start lm)))
               (first-para t) (j (1+ idx)))
          (unless (and marker
                       (< (djot--scan-hspace line marker (length line))
                          (length line))
                       (eq (car (cadr anchor)) 'start)
                       (eq (cadr (cadr anchor)) 'list-item))
            (throw 'unsupported nil))
          (setq anchor (cdr anchor))
          (while (< j eidx)
            (let ((pir (aref ir-blocks j)))
              (unless (and (eq (djot--ir-kind pir) 'paragraph)
                           (null (djot--ir-attrs pir)))
                (throw 'unsupported nil))
              (let* ((pbeg (1+ (djot--ir-beg pir)))
                     (p-line-beg (djot--buf-line-beg pbeg))
                     (pend-after (djot--buf-ir-line-after
                                  (djot--ir-beg pir) (djot--ir-end pir)))
                     (pend (if (and (> pend-after pbeg)
                                    (eq (char-before pend-after) ?\n))
                               (1- pend-after) pend-after))
                     (next-line (djot--buf-line-after pbeg))
                     (last (djot--edit-paragraph-end anchor)))
                (unless (and last
                             (or first-para
                                 (djot--hspace-p (char-after p-line-beg)))
                             (or (>= next-line pend-after)
                                 (djot--buf-all-indented-p
                                  next-line pend-after))
                             (not (aref djot--subblock-starter-table
                                        (char-after pbeg))))
                  (throw 'unsupported nil))
                (let ((single (and first-para (>= next-line pend-after)
                                   (equal (cadr last) '(end list-item)))))
                  (push (djot--make-range
                         pbeg pend 0 (cons anchor last)
                         (djot--make-rule 'item links slot
                                          (and first-para marker) single)
                         nil)
                        parts))
                (setq anchor last first-para nil j (1+ j)))))
          (unless (equal (cadr anchor) '(end list-item))
            (throw 'unsupported nil))
          (push (djot--make-block (- ibeg base) (- iend base) 0 'list) items)
          (setq anchor (cdr anchor) idx (1+ eidx) slot (1+ slot)))))
    (cons anchor (cons parts items))))

(defun djot--edit-container (ir-blocks cursor next links ev
                                 chunks-rev chunk-count ranges block)
  "Partition a top-level quote or list from IR-BLOCKS[CURSOR..NEXT).
Uses LINKS count and BLOCK bounds to split EV into CHUNKS-REV,
CHUNK-COUNT, and RANGES; reject lazy continuations and `]:' definitions."
  (let* ((top (aref ir-blocks cursor))
         (quote-p (eq (djot--ir-kind top) 'open-blockquote))
         (base (djot--block-beg block))
         (blk-end (djot--block-end block)))
    (when (and (= base (djot--buf-line-beg (1+ (djot--ir-beg top))))
               (not (progn (goto-char base) (search-forward "]:" blk-end t)))
               (or (not quote-p) (djot--buf-quote-lines-p base blk-end)))
      (catch 'unsupported
        (let* ((res (if quote-p
                        (djot--edit-quote-parts
                         ir-blocks (1+ cursor) (1- next) ev links)
                      (djot--edit-list-parts
                       ir-blocks (1+ cursor) (1- next) ev base links)))
               (anchor (car res))
               (parts (if quote-p (cdr res) (cadr res)))
               (items (unless quote-p (cddr res))))
          (when (and parts (null (cddr anchor))
                     (equal (cadr anchor)
                            (if quote-p '(end blockquote) '(end list))))
            (djot--edit-partition
             ev parts items chunks-rev chunk-count ranges)))))))

(defun djot--edit-parser (beg end &optional observer)
  "Build a parser for BEG..END with optional `djot--observer' OBSERVER."
  (djot--make-parser (buffer-substring-no-properties beg end) nil observer))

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
               (iend (djot--ir-end ir))
               (blk-beg (djot--buf-line-beg (1+ abeg)))
               (blk-end (djot--buf-ir-line-after abeg iend))
               (type (djot--edit-ir-block-type ir))
               (link-count (hash-table-count (djot--ctx-links ctx)))
               (blk (djot--make-block blk-beg blk-end 0 type)))
          (push blk blocks)
          (let ((ev (nreverse (djot--emit-ir-range
                               ir-blocks cursor next ctx nil pstate))))
            (when ev
              (when has-notes (djot--edit-record-notes pstate ev))
              (let* ((opener (car ev))
                     (parts
                      (cond
                       ((and (eq (car opener) 'start)
                             (eq (cadr opener) 'list)
                             (eq (plist-get (nth 2 opener) :kind) 'definition)
                             (not (plist-get (nth 2 opener) :attrs)))
                        (djot--edit-definitions
                         ir-blocks cursor next link-count ev
                         chunks-rev chunk-count ranges blk))
                       ((and (eq (car opener) 'start)
                             (or (equal opener '(start blockquote nil))
                                 (and (eq (cadr opener) 'list)
                                      (memq (plist-get (nth 2 opener) :kind)
                                            '(bullet ordered task))
                                      (not (plist-get (nth 2 opener) :attrs)))))
                        (djot--edit-container
                         ir-blocks cursor next link-count ev
                         chunks-rev chunk-count ranges blk)))))
                (if parts
                    (progn
                      (setq chunks-rev (nth 0 parts)
                            chunk-count (nth 1 parts)
                            ranges (nth 2 parts))
                      (when (nth 3 parts)
                        (setf (djot--block-items blk) (nth 3 parts))))
                  (let ((cid chunk-count))
                    (push ev chunks-rev)
                    (setq chunk-count (1+ chunk-count))
                    (when-let* ((range (djot--edit-range
                                        ir blk-beg blk-end cid opener
                                        link-count (car ranges) ctx)))
                      (push range ranges)))))))
          (setq cursor next))))
    (setf (djot--pstate-cursor pstate) ir-count)
    ;; Closing sections and footnote bodies come from the normal pull
    ;; reader.  A footnote may itself enqueue another referenced note.
    (let (tail-batches tail batch)
      (while (progn (djot--parser-refill pstate)
                    (setq batch (djot--pstate-events pstate)))
        (setf (djot--pstate-events pstate) nil)
        (when has-notes (djot--edit-record-notes pstate batch))
        (push batch tail-batches))
      (dolist (batch tail-batches)
        (setq tail (append batch tail)))
      (let* ((new (vconcat (nreverse blocks)))
             (damage (djot--edit-rebuilt-damage djot--edit-cache new)))
        (setq djot--edit-cache
              (djot--make-cache
               :owner (current-buffer)
               :tick (buffer-chars-modified-tick)
               :context ctx
               :blocks new
               :index (vconcat (nreverse ranges))
               :chunks (vconcat (nreverse chunks-rev))
               :tail tail
               :damage damage
               :refs (and (string-search "][" src) t)))))))

;;;; Deferred-offset interval index

(defun djot--edit-locate (index key &optional by-slot)
  "Return (SLOT . OFFSET) for KEY in INDEX, or nil if past the last entry.
Find the first entry ending at or after KEY.  With BY-SLOT, KEY is an
entry number, used to recover a dirty range after other edits.
Add OFFSET to both stored bounds to get current buffer positions."
  (let ((lo 0) (hi (length index)) (offset 0) selected)
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2))
             (entry (aref index mid))
             (pivot (if by-slot mid (+ offset (djot--node-end entry)))))
        (if (<= key pivot)
            ;; Further descent to the left can accumulate shifts that
            ;; are already included in this candidate's stored bounds.
            (setq hi mid selected offset)
          (setq lo (1+ mid)
                offset (+ offset (djot--node-shift entry))))))
    (when selected (cons lo selected))))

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

;;;; Change hooks and local validation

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
                 (not (aref djot--subblock-starter-table (char-after)))
                 (djot--edit-stable-word-p beg))))))))

(defun djot--edit-paragraph-tail (cache beg end)
  "Find a plain paragraph in CACHE whose following LFs can absorb BEG..END.
Only borrow the separator up to END.  The untouched suffix must start
with a blank line after the edited text, or end after at most one LF."
  (when (and (not (buffer-narrowed-p))
             (or (= end (point-max))
                 (and (eq (char-after end) ?\n)
                      (or (= (1+ end) (point-max))
                          (eq (char-after (1+ end)) ?\n)))))
    (let* ((index (djot--cache-index cache))
           (next (djot--edit-locate index (1+ end)))
           (slot (1- (or (car next) (length index)))))
      (when-let* ((_ (>= slot 0))
                  (range (aref index slot))
                  (_ (eq (djot--rule-kind (djot--range-rule range)) 'paragraph))
                  (offset (cdr (djot--edit-locate index slot t)))
                  (tail (+ offset (djot--range-end range)))
                  (_ (and (<= tail beg) (< tail end)))
                  (_ (save-excursion
                       (goto-char end)
                       (skip-chars-backward "\n" tail)
                       (= (point) tail)))
                  (block (djot--edit-containing
                          (djot--cache-blocks cache) tail tail)))
        (list slot block beg (- end beg) (buffer-size) (- end tail))))))

(defun djot--edit-before (beg end)
  "Remember the pre-edit slots containing BEG..END."
  (when-let* ((cache (djot--edit-live-cache)))
    (save-restriction
      (widen)
      (setf (djot--cache-pending cache) nil)
      ;; Deletion followed by insertion (including undo) can be reported
      ;; separately.  Coalesce only changes inside the new replacement.
      (when-let* ((span (djot--cache-span cache)))
        (pcase-let ((`[,tick ,start ,limit ,delta] span))
          (if (and (eq tick (buffer-chars-modified-tick))
                   (<= start beg end (+ limit delta)))
              (setf (djot--cache-pending cache)
                    (list nil nil beg (- end beg) (buffer-size)))
            (setf (djot--cache-span cache) nil))))
      (when-let* ((damage (djot--cache-damage cache)))
        (if (eq (djot--damage-tick damage) (buffer-chars-modified-tick))
            (setf (djot--damage-tick damage) nil)
          (setf (djot--cache-damage cache) nil)))
      (when (eq (djot--cache-tick cache) (buffer-chars-modified-tick))
        (let ((index (djot--cache-index cache))
              (blocks (djot--cache-blocks cache)))
          (when-let* ((slot (djot--edit-containing index beg end))
                      (block (djot--edit-containing blocks beg end))
                      (rule (djot--range-rule (aref index slot))))
            (when (or (not (memq (djot--rule-kind rule)
                                 '(definition item quote)))
                      (djot--edit-body-safe-p beg end rule))
              (setf (djot--cache-pending cache)
                    (list slot block beg (- end beg) (buffer-size)))))
          (unless (or (djot--cache-pending cache) (djot--cache-dirty cache))
            (setf (djot--cache-pending cache)
                  (or (djot--edit-paragraph-tail cache beg end)
                      (list nil nil beg (- end beg) (buffer-size))))))))))

(defun djot--edit-after (beg end old-length)
  "Update both position indexes for a replacement of OLD-LENGTH at BEG..END."
  (when-let* ((cache (djot--edit-live-cache)))
    (save-restriction
      (widen)
      (pcase-let* ((`(,slot ,block ,old-beg ,size ,total ,extra)
                    (djot--cache-pending cache))
                   (delta (- end beg old-length))
                   (tick (buffer-chars-modified-tick))
                   (ctick (djot--cache-tick cache))
                   (index (djot--cache-index cache))
                   (blocks (djot--cache-blocks cache))
                   (matched
                    (and old-beg (= (buffer-size) (+ total delta))
                         (or (zerop delta) (not (eq tick ctick)))
                         (or (and (= beg old-beg) (= old-length size))
                             ;; Case conversion can omit unchanged edges.
                             ;; Compare both spans in pre-edit coordinates.
                             ;; Spans and borrowed LFs need exact boundaries.
                             (and slot (not extra) (not (eq tick ctick))
                                  (<= old-beg beg end) (>= old-length 0)
                                  (<= (+ beg old-length)
                                      (+ old-beg size))))))
                   (range (and slot (aref index slot)))
                   (rule (and range (djot--range-rule range)))
                   (body (and rule (memq (djot--rule-kind rule)
                                         '(definition item quote))))
                   (item (and body (djot--rule-slot rule)))
                   (introduced-ref
                    (and matched slot (not (eq (djot--cache-refs cache) t))
                         (save-excursion
                           (goto-char (max (point-min) (1- beg)))
                           (search-forward
                            "][" (min (point-max) (1+ end)) t)))))
        (setf (djot--cache-pending cache) nil)
        (cond
         ;; A paired property change (e.g., before undoing a yank) leaves
         ;; the previous text snapshot and any queued edits intact.
         ((and matched (zerop delta) (eq tick ctick))
          (when-let* ((damage (djot--cache-damage cache)))
            (setf (djot--damage-tick damage) tick)))
         ((or (not (and matched slot
                        (or (not body)
                            (djot--edit-body-safe-p
                             old-beg (+ old-beg size delta) rule))))
              (and introduced-ref
                   (eq (djot--cache-refs cache) 'stale-links)))
          (let ((span (djot--cache-span cache)))
            (setf (djot--cache-span cache)
                  (when (and matched (not slot))
                    (if span
                        (djot--make-span
                         tick (djot--span-beg span) (djot--span-end span)
                         (+ delta (djot--span-delta span)))
                      (djot--make-span tick beg (+ beg old-length) delta)))
                  (djot--cache-tick cache) nil
                  (djot--cache-result cache) nil))
          (when (djot--cache-damage cache)
            ;; A contradictory pair cannot bound the affected text either.
            (if (and old-beg (not matched))
                (setf (djot--cache-damage cache) nil)
              (djot--edit-note-change cache beg end delta nil nil))))
         (t
          (when introduced-ref
            (setf (djot--cache-refs cache) t))
          (setf (djot--cache-result cache) nil)
          (unless (djot--range-dirty range)
            (setf (djot--range-dirty range) t)
            (push slot (djot--cache-dirty cache)))
          (let* ((key (aref blocks block))
                 (items (and item (djot--block-items key))))
            ;; Include the borrowed LFs in this read, not in the suffix shift.
            ;; The block already owned one LF, unlike the editable range.
            (when extra
              (setf (djot--range-end range) (+ (djot--range-end range) extra)
                    (djot--block-end key)
                    (+ (djot--block-end key) extra
                       (if (= end (point-max)) -1 0))))
            (when-let* ((paths (djot--cache-paths cache)))
              (remhash (if items (aref items item) key) paths))
            (when (and items (not (zerop delta)))
              (djot--edit-shift items item delta)))
          (unless (zerop delta)
            (djot--edit-shift index slot delta)
            (djot--edit-shift blocks block delta))
          (setf (djot--cache-tick cache) tick)
          (when (djot--cache-damage cache)
            ;; Inline markers can span a paragraph but not its separator.
            (if body
                (djot--edit-note-change cache beg end delta index slot)
              (djot--edit-note-change cache beg end delta blocks block)))))))))

;;;; Local reparsing of dirty ranges

(defun djot--edit-note-order (events)
  "Return footnote labels in order of first reference in EVENTS.
The parser queues each label only once.  Repeating a reference cannot
change the queue, even if an earlier group has already used the label."
  (let (labels)
    (dolist (event events)
      (when (eq (car event) 'footnote-ref) (push (cadr event) labels)))
    (if (cdr labels) (delete-dups (nreverse labels)) labels)))

(defun djot--edit-chunks-notes (chunks c0 c1)
  "Collect first footnote references in CHUNKS[C0..C1] in document order."
  (let (labels)
    (let ((i c0))
      (while (<= i c1)
        (dolist (event (aref chunks i))
          (when (eq (car event) 'footnote-ref) (push (cadr event) labels)))
        (setq i (1+ i))))
    (if (cdr labels) (delete-dups (nreverse labels)) labels)))

(defun djot--edit-list-notes (batches)
  "Collect first footnote references in forward event list BATCHES."
  (let (labels)
    (dolist (events batches)
      (dolist (event events)
        (when (eq (car event) 'footnote-ref) (push (cadr event) labels))))
    (if (cdr labels) (delete-dups (nreverse labels)) labels)))

(defsubst djot--edit-text-links-safe-p (ctx text link-count)
  "Can TEXT use CTX's final link table given LINK-COUNT at block entry?"
  ;; Later headings can add plain-text aliases.  The namespace only grows.
  (or (= link-count (hash-table-count (djot--ctx-links ctx)))
      (not (string-search "][" text))))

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

(defun djot--edit-paragraph (ctx beg end link-count &optional attrs kind)
  "Reparse BEG..END via `djot--block-parse' reusing CTX and optional ATTRS.
KIND is nil for top-level paragraphs, `quote' for blockquotes, `indent'
for list/definition paragraphs, or `single' for a single-line list item."
  (let* ((limit (if (eq (char-after end) ?\n) (1+ end) end))
         (raw (buffer-substring-no-properties beg limit))
         (text (if (memq kind '(quote indent))
                   (djot--edit-strip-container raw kind)
                 raw)))
    (when (and text
               (> (length text) 0)
               (not (djot--hspace-p (aref text 0)))
               (not (memq (aref text 0) '(?\n ?\r)))
               (djot--edit-text-links-safe-p ctx text link-count))
      (if (and (eq kind 'single)
               (not (eq (char-before limit) ?\n)))
          (let* ((wrapped (concat "- " text))
                 (parsed (djot--block-parse wrapped))
                 (blocks (car parsed))
                 (pctx (cdr parsed))
                 (n (length blocks)))
            ;; Require one bullet list containing one item with one plain
            ;; paragraph, located via IR end-indices rather than fixed length.
            (when (and (>= n 3)
                       (eq (djot--ir-kind (aref blocks 0)) 'open-list)
                       (eq (djot--list-meta-kind
                            (djot--ir-meta (aref blocks 0)))
                           'bullet)
                       (= (djot--ir-end-idx (aref blocks 0)) (1- n))
                       (eq (djot--ir-kind (aref blocks 1)) 'open-list-item))
              (let* ((item-end (djot--ir-end-idx (aref blocks 1)))
                     (para-idx 2))
                (when (and (= (1+ item-end) (djot--ir-end-idx (aref blocks 0)))
                           (= (1+ para-idx) item-end)
                           (eq (djot--ir-kind (aref blocks para-idx))
                               'paragraph)
                           (null (djot--ir-attrs (aref blocks para-idx)))
                           (null (djot--ir-attr-spans (aref blocks para-idx)))
                           (zerop (hash-table-count (djot--ctx-links pctx)))
                           (zerop (hash-table-count (djot--ctx-footnotes pctx)))
                           (zerop (hash-table-count (djot--ctx-used-ids pctx))))
                  (setf (djot--ctx-links pctx) (djot--ctx-links ctx)
                        (djot--ctx-footnotes pctx) (djot--ctx-footnotes ctx))
                  (nreverse (djot--emit-ir-range
                             blocks para-idx (1+ para-idx) pctx nil nil))))))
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
                            (= (djot--str-ir-line-after
                                text 0 (djot--ir-end ir) tlen)
                               tlen)))
                     (zerop (hash-table-count (djot--ctx-links pctx)))
                     (zerop (hash-table-count (djot--ctx-footnotes pctx)))
                     (zerop (hash-table-count (djot--ctx-used-ids pctx))))
            (let ((ir (aref blocks 0)))
              (when attrs (setf (djot--ir-attrs ir) attrs))
              (setf (djot--ctx-links pctx) (djot--ctx-links ctx)
                    (djot--ctx-footnotes pctx) (djot--ctx-footnotes ctx))
              (nreverse (djot--emit-ir-range blocks 0 1 pctx nil nil)))))))))

(defun djot--edit-table (ctx beg end attrs rule path)
  "Read BEG..END as a table with CTX, unchanged ATTRS and RULE.
If PATH is supplied, save source rows in its cdr during emission."
  (let* ((sig (djot--rule-extra rule))
         (link-count (djot--rule-links rule))
         (stop (if (eq (char-after end) ?\n) (1+ end) end))
         (text (buffer-substring-no-properties beg stop)))
    (when (djot--edit-text-links-safe-p ctx text link-count)
      (let* ((parsed (djot--block-parse text))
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
                   (zerop (hash-table-count (djot--ctx-links tctx)))
                   (zerop (hash-table-count (djot--ctx-footnotes tctx)))
                   (zerop (hash-table-count (djot--ctx-used-ids tctx)))
                   (equal sig (djot--edit-table-sig (aref blocks 0) text)))
          (let ((ir (aref blocks 0)))
            (setf (djot--ir-attrs ir) attrs
                  (djot--ctx-links tctx) (djot--ctx-links ctx)
                  (djot--ctx-footnotes tctx) (djot--ctx-footnotes ctx)
                  (djot--ctx-used-ids tctx) (djot--ctx-used-ids ctx))
            (if (not path)
                (nreverse (djot--emit-table-ir text ir tctx nil))
              (let (events)
                (setcdr path
                        (djot--source-collect
                         text 'table
                         (lambda (src obs)
                           (setf (djot--ctx-observer tctx) obs)
                           (setq events
                                 (djot--emit-table-ir src ir tctx nil)))))
                (nreverse events)))))))))

(defun djot--edit-code (beg end fence attrs)
  "Reparse BEG..END with ATTRS while FENCE preserves its closing syntax."
  (when (and (< beg end) (eq (char-before end) ?\n))
    (let* ((text (buffer-substring-no-properties beg end))
           (len (length text))
           (first-nl (string-search "\n" text 0))
           (open-end (and first-nl
                          (if (and (> first-nl 0)
                                   (= (aref text (1- first-nl)) ?\r))
                              (1- first-nl)
                            first-nl)))
           (new-fence (and open-end
                           (djot--code-fence-match text 0 open-end))))
      (when (djot--edit-code-fence-compatible-p fence new-fence)
        (let* ((ch (car new-fence))
               (cnt (cadr new-fence))
               (info (nth 2 new-fence))
               (indent (nth 3 new-fence))
               (pos (1+ first-nl))
               (closed nil)
               slices)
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
          (unless closed
            (let ((body (djot--code-slices-text
                         text (nreverse slices) indent nil)))
              (if (djot--code-raw-p info)
                  (list (list 'raw-block (substring info 1) body))
                (let ((start (if (and (null attrs) (string-empty-p info))
                                 '(start code-block (:lang "" :attrs nil))
                               (list 'start 'code-block
                                     (list :lang info :attrs attrs)))))
                  (if (string-empty-p body)
                      (list start '(end code-block))
                    (list start (list 'str body) '(end code-block))))))))))))

(defun djot--edit-reparse-heading (ctx beg end old rule cache id-slot)
  "Reparse single-line heading BEG..END with CTX, OLD, RULE and CACHE.
Store any deferred `(STATE OLD-ID NEW-ID)' auto-ID swap in ID-SLOT."
  (when (and (not (eq (djot--cache-refs cache) t))
             (< beg end))
    (let* ((raw (buffer-substring-no-properties beg end))
           (rlen (length raw))
           (cr (and (> rlen 0) (= (aref raw (1- rlen)) ?\r)))
           (line (if cr (substring raw 0 (1- rlen)) raw)))
      (when (and (not (string-search "\n" line))
                 (not (string-search "][" line)))
        (let* ((state (djot--rule-extra rule))
               (level (aref state 0))
               (indent (aref state 1))
               (explicit-p (aref state 2))
               (cur-id (aref state 3))
               (actual-indent (djot--scan-hspace line 0 (length line)))
               (match (and (= actual-indent indent)
                           (djot--heading-match line))))
          (when (and match (= (car match) level))
            (let* ((text (cdr match))
                   (used-ids (djot--ctx-used-ids ctx))
                   (id-change nil)
                   (new-id cur-id)
                   (id-ok t))
              (unless explicit-p
                (let* ((plain (djot--heading-plain-text text ctx))
                       (base (djot--slug-base plain)))
                  (cond
                   ((equal base cur-id) nil)
                   ((and (null (car id-slot))
                         (not (string-empty-p base))
                         (eq (gethash cur-id used-ids) 1)
                         (not (gethash base used-ids)))
                    (setq new-id base
                          id-change (list state cur-id base)))
                   (t (setq id-ok nil)))))
              (when id-ok
                (let ((tail old)
                      (rev nil))
                  (while (and tail (equal (car tail) '(end section)))
                    (push (pop tail) rev))
                  (when (and (eq (caar tail) 'start)
                             (eq (cadar tail) 'section)
                             (consp (cdr tail))
                             (eq (car (cadr tail)) 'start)
                             (eq (cadr (cadr tail)) 'heading))
                    (let ((sec-ev (if id-change
                                      (list 'start 'section
                                            (list (cons "id" new-id)))
                                    (car tail)))
                          (hd-ev (cadr tail)))
                      (push sec-ev rev)
                      (push hd-ev rev)
                      (setq rev (djot--push-inlines
                                 text ctx rev (not (= end (point-max)))))
                      (when id-change (setcar id-slot id-change))
                      (nreverse (cons '(end heading) rev)))))))))))))

(defun djot--edit-reparse (ctx beg end old rule
                               &optional path cache id-slot)
  "Read BEG..END under CTX and RULE if note order matches OLD.
Pass PATH to the table reader for a pending source query.  CACHE and
ID-SLOT support safe local single-line heading reparsing."
  (let* ((links (djot--rule-links rule))
         (events
          (pcase (djot--rule-kind rule)
            ('paragraph (djot--edit-paragraph ctx beg end links))
            ('attributed
             (djot--edit-paragraph ctx beg end links (nth 2 (car old))))
            ('definition
             (djot--edit-paragraph ctx beg end links nil 'indent))
            ('item
             (djot--edit-paragraph ctx beg end links nil
                                   (if (djot--rule-single rule)
                                       'single 'indent)))
            ('quote
             (djot--edit-paragraph ctx beg end links nil 'quote))
            ('table (djot--edit-table ctx beg end (nth 2 (car old)) rule path))
            ('heading
             (and cache
                  (djot--edit-reparse-heading
                   ctx beg end old rule cache id-slot)))
            ('code (djot--edit-code
                    beg end (djot--rule-extra rule)
                    (and (eq (caar old) 'start)
                         (plist-get (nth 2 (car old)) :attrs)))))))
    (when (and events (equal (djot--edit-note-order old)
                             (djot--edit-note-order events)))
      events)))

;;;; Splitting and joining isolated top-level paragraphs

(defun djot--edit-resize (index slot count entries delta
                                &optional paths chunk-delta)
  "Replace COUNT entries at SLOT in INDEX with ENTRIES.
Changing the vector length changes the binary partitions.  Resolve old
shifts before applying DELTA to the suffix.  Transfer cached rows to
PATHS under their new keys without modifying the live index.  When
CHUNK-DELTA is non-nil, shift suffix range chunk indices by CHUNK-DELTA."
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
          (when paths (remhash (aref index i) paths))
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
          (aset result j entry)
          (setq j (1+ j)))))
    result))

(defun djot--edit-splice-chunks (chunks c0 count new-events)
  "Return a fresh chunk vector replacing CHUNKS[C0..C0+COUNT) with NEW-EVENTS."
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

(defun djot--edit-read-prose (ctx beg limit rule chunks c0 c1)
  "Reparse ordinary paragraphs in BEG..LIMIT using CTX and RULE.
Compare footnote order against CHUNKS[C0..C1].  Assign fresh chunk
indices starting at C0.  Reject the entire span on any non-paragraph."
  (let ((text (buffer-substring-no-properties beg limit)))
    (when (djot--edit-text-links-safe-p ctx text (djot--rule-links rule))
      (let* ((tlen (length text))
             (parsed (djot--block-parse text))
             (ir-blocks (car parsed))
             (pctx (cdr parsed))
             (n (length ir-blocks)))
        (when (and (> n 0)
                   (zerop (hash-table-count (djot--ctx-links pctx)))
                   (zerop (hash-table-count (djot--ctx-footnotes pctx)))
                   (zerop (hash-table-count (djot--ctx-used-ids pctx))))
          (setf (djot--ctx-links pctx) (djot--ctx-links ctx)
                (djot--ctx-footnotes pctx) (djot--ctx-footnotes ctx))
          (let ((k 0) (ok t) evs ranges blocks)
            (while (and ok (< k n))
              (let ((ir (aref ir-blocks k)))
                (if (and (eq (djot--ir-kind ir) 'paragraph)
                         (null (djot--ir-attrs ir))
                         (null (djot--ir-attr-spans ir))
                         (let ((ibeg (djot--ir-beg ir)))
                           (= ibeg (djot--str-line-beg text ibeg))))
                    (let* ((ibeg (djot--ir-beg ir))
                           (stop-0 (djot--str-ir-line-after
                                    text ibeg (djot--ir-end ir) tlen))
                           (start (+ beg ibeg))
                           (stop (+ beg stop-0))
                           (end (if (and (> stop-0 ibeg)
                                         (= (aref text (1- stop-0)) ?\n))
                                    (1- stop) stop))
                           (ev (nreverse (djot--emit-ir-range
                                          ir-blocks k (1+ k) pctx nil nil))))
                      (push ev evs)
                      (push (djot--make-range start end 0 (+ c0 k) rule nil)
                            ranges)
                      (push (djot--make-block start stop 0 'paragraph) blocks)
                      (setq k (1+ k)))
                  (setq ok nil))))
            (when ok
              (let ((new-evs (nreverse evs)))
                (when (equal (djot--edit-chunks-notes chunks c0 c1)
                             (djot--edit-list-notes new-evs))
                  (djot--make-prose-parts
                   new-evs (nreverse ranges) (nreverse blocks)))))))))))

(defun djot--edit-localize (index slot entries)
  "Convert fresh ENTRIES to the existing offsets of INDEX from SLOT.
When the paragraph count stays the same, so do the binary partitions."
  (dolist (entry entries)
    (let ((offset (cdr (djot--edit-locate index slot t))))
      (setf (djot--node-beg entry) (- (djot--node-beg entry) offset)
            (djot--node-end entry) (- (djot--node-end entry) offset)))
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
Only `djot--edit-commit-prose' may install the returned values."
  (let ((index (djot--cache-index cache))
        (cblocks (djot--cache-blocks cache))
        (cchunks (djot--cache-chunks cache)))
    (when-let* ((left (aref index slot))
                (right (aref index last))
                (rule (djot--range-rule left))
                (_ (eq (djot--rule-kind rule) 'paragraph))
                (count (1+ (- last slot)))
                (beg (+ (djot--range-beg left)
                        (cdr (djot--edit-locate index slot t))))
                (end (+ (djot--range-end right) delta
                        (cdr (djot--edit-locate index last t))))
                ;; Only an edit reaching EOF can consume the final LF.
                ;; Elsewhere the suffix starts beyond an untouched LF.
                (limit (cond ((>= end (1- (point-max))) (point-max))
                             ((eq (char-after end) ?\n) (1+ end))))
                (block (djot--edit-prose-block
                        cblocks beg (- limit delta) count))
                (_ (djot--edit-prose-compatible-p cache slot last block))
                (c0 (djot--range-chunk left))
                (c1 (djot--range-chunk right))
                (parts (djot--edit-read-prose
                        (djot--cache-context cache)
                        beg limit rule cchunks c0 c1)))
      (let ((new-evs (djot--prose-parts-events parts))
            (ranges (djot--prose-parts-ranges parts))
            (blocks (djot--prose-parts-blocks parts))
            (paths (djot--cache-paths cache))
            (chunks cchunks)
            patch)
        (if (= count (length ranges))
            (progn
              (djot--edit-localize index slot ranges)
              (djot--edit-localize cblocks block blocks)
              (setq patch (vector slot block c0 delta new-evs ranges blocks)
                    ranges index blocks cblocks))
          (when paths (setq paths (copy-hash-table paths)))
          (let ((cdelta (- (length ranges) count)))
            (setq chunks (djot--edit-splice-chunks cchunks c0 count new-evs)
                  ranges (djot--edit-resize index slot count ranges delta
                                            nil cdelta)
                  blocks (djot--edit-resize cblocks block count
                                            blocks delta paths))))
        (vector chunks ranges blocks paths beg limit patch)))))

(defun djot--edit-commit-prose (cache change)
  "Publish CHANGE into CACHE in one step, or rebuild if preparation failed."
  (if (not change) (djot--edit-rebuild)
    (pcase-let ((`[,chunks ,ranges ,blocks ,paths ,beg ,limit ,patch] change)
                (inhibit-quit t))
      (when patch
        (pcase-let ((`[,slot ,block ,c0 ,delta ,evs ,rs ,bs] patch))
          (let ((i c0))
            (dolist (ev evs)
              (aset chunks i ev)
              (setq i (1+ i))))
          (djot--edit-overwrite ranges slot rs delta)
          (djot--edit-overwrite blocks block bs delta paths)))
      (setf (djot--cache-chunks cache) chunks
            (djot--cache-index cache) ranges
            (djot--cache-blocks cache) blocks
            (djot--cache-paths cache) paths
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
              (_ (not (cdr dirty)))
              (range (aref (djot--cache-index cache) slot))
              (_ (eq (djot--rule-kind (djot--range-rule range)) 'paragraph)))
    (if (= (djot--range-beg range) (djot--range-end range))
        (djot--edit-remove-prose cache slot slot 0)
      (djot--edit-prepare-prose cache slot slot 0))))

(defun djot--edit-try-span (cache)
  "Locate a replacement in CACHE's original indexes before shifting the suffix.
An edit starting on a separator needs the paragraph to its left too."
  (pcase-let ((`[,tick ,beg ,end ,delta] (djot--cache-span cache))
              (index (djot--cache-index cache)))
    (when-let* ((_ (eq tick (buffer-chars-modified-tick)))
                (first (djot--edit-locate index beg))
                (final (or (djot--edit-locate index end)
                           (and (= (+ end delta) (point-max))
                                (djot--edit-locate index (1- end)))))
                (last (car final))
                (right-end (+ (cdr final)
                              (djot--range-end (aref index last))))
                (left (aref index (car first)))
                (slot (if (< beg (+ (cdr first) (djot--range-beg left)))
                          (1- (car first)) (car first)))
                (_ (and (>= slot 0) (or (< slot last) (> end right-end)))))
      (if (and (= (+ end delta) beg)
               (= beg (+ (cdr first) (djot--range-beg left)))
               (>= end right-end))
          (djot--edit-remove-prose cache slot last delta)
        (djot--edit-prepare-prose cache slot last delta)))))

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
             (limit (if (eq (char-after end) ?\n) (1+ end) end))
             (inhibit-quit t))
        (setf (djot--range-end range) (+ (djot--range-end range) (- cut end))
              (djot--block-end block)
              (+ (djot--block-end block) (- (1+ cut) limit)))
        cut))))

(defun djot--edit-table-path (cache beg)
  "Return a private (BLOCK . nil) for a table starting at BEG in CACHE.
A table with preceding attribute lines needs the wider source slice."
  (let* ((blocks (djot--cache-blocks cache))
         (hit (djot--edit-locate blocks (1+ beg)))
         (block (aref blocks (car hit))))
    (when (= beg (+ (cdr hit) (djot--block-beg block)))
      (list block))))

(defun djot--edit-refresh-ranges (cache &optional path-pos)
  "Refresh dirty ranges in CACHE if every replacement succeeds.
For a path query at PATH-POS, collect rows while reading the table.
Return nil on failure, leaving event chunks and dirty queue intact."
  (let ((dirty (djot--cache-dirty cache))
        (index (djot--cache-index cache))
        (chunks (djot--cache-chunks cache))
        (ctx (djot--cache-context cache))
        (id-slot (list nil))
        replacements prepared heading-hit failed)
    (while (and dirty (not failed))
      (pcase-let* ((slot (pop dirty))
                   (range (aref index slot))
                   (shift (cdr (djot--edit-locate index slot t)))
                   (`[,left ,right ,_ ,cid ,rule ,_] range)
                   (beg (+ left shift))
                   (raw-end (+ right shift))
                   (end (if (and (eq (djot--rule-kind rule) 'paragraph)
                                 (< beg raw-end)
                                 (eq (char-before raw-end) ?\n))
                            (djot--edit-trim-tail cache range beg raw-end)
                          raw-end))
                   (path (and path-pos (eq (djot--rule-kind rule) 'table)
                              (<= beg path-pos end)
                              (djot--edit-table-path cache beg)))
                   (events (djot--edit-reparse
                            ctx beg end (aref chunks cid) rule
                            path cache id-slot)))
        (when path (setq prepared path))
        (when (eq (djot--rule-kind rule) 'heading)
          (setq heading-hit t))
        (if events (push (cons range events) replacements) (setq failed t))))
    (unless failed
      (let ((inhibit-quit t))
        (dolist (replacement replacements)
          (let ((range (car replacement)))
            (aset chunks (djot--range-chunk range) (cdr replacement))
            (setf (djot--range-dirty range) nil)))
        (when-let* ((change (car id-slot)))
          (pcase-let ((`(,state ,old-id ,new-id) change)
                      (used-ids (djot--ctx-used-ids ctx)))
            (remhash old-id used-ids)
            (puthash new-id 1 used-ids)
            (aset state 3 new-id)))
        (when (and heading-hit (null (djot--cache-refs cache)))
          (setf (djot--cache-refs cache) 'stale-links))
        (when prepared
          (djot--source-store cache (car prepared) (cdr prepared)))
        (setf (djot--cache-dirty cache) nil))
      t)))

(defun djot--edit-refresh (&optional path-pos)
  "Refresh dirty ranges, optionally for a path query at PATH-POS.
Rebuild when a dependency or boundary changed."
  (let ((cache (djot--edit-live-cache)))
    (cond
     ((not cache) (djot--edit-rebuild))
     ((not (eq (djot--cache-tick cache) (buffer-chars-modified-tick)))
      ;; A cross-range replacement still refers to the pre-edit indexes.
      (if (djot--cache-span cache)
          (djot--edit-commit-prose cache (djot--edit-try-span cache))
        (djot--edit-rebuild)))
     ((djot--cache-dirty cache)
      (unless (djot--edit-refresh-ranges cache path-pos)
        (djot--edit-commit-prose cache (djot--edit-try-repartition cache)))))))

;;;; Minor mode and public snapshot API

;;;###autoload
(define-minor-mode djot-incremental-mode
  "Cache Djot parsing for repeated queries and previews in this buffer.
A whole-buffer call to `djot-buffer-events', `djot-block-at-point' or
`djot-render-buffer' builds the cache on demand.  Disabling this mode
releases the buffer's cache without invalidating previous snapshots."
  :lighter " DjotΔ"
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
        (unless state
          (setf (djot--cache-damage cache)
                (djot--make-damage (buffer-chars-modified-tick) nil nil 0)))
        (cond ((not state) (cons (point-min) (point-max)))
              ((djot--damage-beg state)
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

;;;; Native-offset source paths within one top-level block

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
            (let* ((start (djot--scan-hspace src b e))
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
                        (_ (< start finish)))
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

(defun djot--source-emit (src obs)
  "Emit blocks of SRC to the source observer OBS."
  (let* ((parser (djot--make-parser src nil obs))
         (ctx (djot--parser-ctx parser))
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
    (when (and row (djot--srow-open-end row))
      (setq result (plist-put result :open
                              (cons (+ base (djot--srow-beg row))
                                    (+ base (djot--srow-open-end row))))))
    (when (and row (djot--srow-close-beg row))
      (setq result (plist-put result :close
                              (cons (+ base (djot--srow-close-beg row))
                                    (+ base (djot--srow-end row))))))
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

;;;; Point queries and range traversal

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

(defun djot--source-store (cache key data)
  "Store source DATA under block KEY in CACHE."
  (let ((paths (djot--cache-paths cache)))
    (unless paths
      (setq paths (make-hash-table :test #'eq))
      (setf (djot--cache-paths cache) paths))
    (puthash key data paths)))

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
    (if (and key (djot--block-has-items-p key))
        (let* ((items (djot--block-items key))
               (hit (djot--edit-locate items (1+ (- (point) base))))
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
  "Call FUNCTION with the base and source index of blocks touching BEG..END.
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
          (if (djot--block-has-items-p key)
              (djot--map-source-blocks beg end function
                                       (djot--block-items key) base)
            (funcall function base
                     (djot--source-data base (+ pos offset)
                                        (djot--block-type key) key))))))))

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

;;;; Document headings

(defun djot--edit-heading (beg end &optional offset)
  "Read (LEVEL POSITION TITLE) from a known heading block at BEG..END.
POSITION points at the first #, adjusted by OFFSET for a temporary
buffer.  Reuse the block parser without building an inline index."
  (let* ((text (buffer-substring-no-properties beg end))
         (blocks (car (djot--block-parse text)))
         (ir (aref blocks 0))
         (hm (djot--ir-meta ir)))
    (list (djot--heading-meta-level hm)
          (+ (or offset 0) beg (djot--ir-beg ir))
          (djot--slices-text text (djot--heading-meta-slices hm) " "))))

(defun djot--edit-headings (&optional offset with-end)
  "Collect section headings from refreshed blocks, shifted by OFFSET.
With WITH-END, append the exclusive block end to each entry."
  (let ((blocks (djot--cache-blocks djot--edit-cache))
        headings)
    (dotimes (i (length blocks))
      (let ((block (aref blocks i)))
        (when (eq (djot--block-type block) 'heading)
          (let* ((shift (cdr (djot--edit-locate blocks i t)))
                 (end (+ shift (djot--block-end block)))
                 (entry (djot--edit-heading (+ shift (djot--block-beg block))
                                            end offset)))
            (when with-end (nconc entry (list (+ (or offset 0) end))))
            (push entry headings)))))
    (nreverse headings)))

(defun djot--headings (&optional with-end)
  "Return fresh (LEVEL POSITION TITLE) records for accessible sections.
With WITH-END, append the exclusive block end for structural editing."
  (save-excursion
    (save-match-data
      (let ((case-fold-search nil))
        (if (and djot-incremental-mode (not (buffer-narrowed-p)))
            (progn (djot--edit-refresh) (djot--edit-headings 0 with-end))
          (let ((source (current-buffer)) (offset (1- (point-min))))
            (with-temp-buffer
              (insert-buffer-substring-no-properties source)
              (djot--edit-rebuild)
              (djot--edit-headings offset with-end))))))))

;;;; Link navigation

(defun djot--navigation-record (locations table key source offset)
  "Record KEY in TABLE from SOURCE at OFFSET inside LOCATIONS.
Each parser table has its own map from normalized names to positions."
  (let* ((positions (or (gethash table locations)
                        (puthash table (make-hash-table :test #'equal)
                                 locations)))
         (pos (if offset
                  (1+ offset)
                (when-let* ((child (gethash source locations)))
                  (gethash key child)))))
    ;; An explicit ID can be repeated.  A fragment selects its first use.
    (unless (and (eq table 'heading) (gethash key positions))
      (puthash key pos positions))))

(defun djot--navigation-lookup (locations table key)
  "Look up recorded position for KEY in TABLE within LOCATIONS."
  (when-let* ((positions (gethash table locations)))
    (gethash key positions)))

(defun djot--navigation-target (ctx locations type text beg end from to)
  "Resolve TYPE link at TEXT[BEG..END) (label FROM..TO) via CTX and LOCATIONS.
Resolve references now, before later headings add plain-text aliases.
Only the occurrence at point needs its suffix and implicit label read."
  (cond
   ((eq type 'footnote-ref)
    (djot--navigation-lookup locations (djot--ctx-footnotes ctx)
                             (djot--normalize-ref (substring text from to))))
   ((eq (aref text beg) ?<)
    (let ((url (substring text from to)))
      (if (string-search ":" url) url (concat "mailto:" url))))
   (t
    (let* ((pairs (djot--inline-pairs text beg end))
           (suffix (djot--label-suffix text (1+ to) end pairs (eq type 'image)))
           (target (and suffix (djot--suffix-target suffix))))
      (pcase (and suffix (djot--suffix-kind suffix))
        ('inline target)
        ('reference
         (let* ((label (or target (djot--heading-id-text
                                   (substring text from to) ctx)))
                (key (djot--normalize-ref label))
                (links (djot--ctx-links ctx))
                (entry (and (not (string-empty-p key)) (gethash key links))))
           (when entry
             (or (djot--navigation-lookup locations links key)
                 (car entry))))))))))

(defun djot--decode-link (text)
  "Decode percent escapes in local path or fragment TEXT as UTF-8."
  (decode-coding-string (url-unhex-string (encode-coding-string text 'utf-8))
                        'utf-8))

(defun djot--navigation-unused-notes (parser &optional observer)
  "Read links inside definitions not reached by PARSER using OBSERVER."
  ;; Unpublished notes can contain links but cannot supply HTML anchors.
  (let* ((ctx (djot--parser-ctx parser))
         (saved (djot--ctx-observer ctx))
         (fn-state (djot--pstate-footnotes (djot--parser-state parser)))
         (seen (and fn-state (djot--fn-numbers fn-state))))
    (unwind-protect
        (progn
          (when observer (setf (djot--ctx-observer ctx) observer))
          (maphash (lambda (key body)
                     (unless (and seen (gethash key seen))
                       (when (> (length body) 0)
                         (djot--emit-ir-range body 0 (length body)
                                              ctx nil nil))))
                   (djot--ctx-footnotes ctx)))
      (setf (djot--ctx-observer ctx) saved))))

(defun djot--link-at-point-local (pos)
  "Resolve an inline link or autolink at 0-based POS in the current block.
Return `fallback' when document-wide tables are needed, `none' when
POS is not on a link, or a non-empty destination string."
  (djot--edit-refresh)
  (let* ((block (djot--block-lookup (1+ pos) 0))
         (type (plist-get block :type)))
    (cond
     ((or (null block)
          (memq type '(code-block raw-block thematic-break link-definition)))
      'none)
     ((eq type 'footnote-definition)
      'fallback)
     (t
      (let* ((beg (plist-get block :beg))
             (end (plist-get block :end))
             (local-pos (- pos (1- beg)))
             (hit 'none)
             (on-inline
              (lambda (kind text smap b e from to)
                (when-let* (((memq kind '(link image footnote-ref)))
                            (a (and (< b e) (djot--slice-map-pos smap b)))
                            ((<= a local-pos))
                            (z (djot--slice-map-end smap text e))
                            ((< local-pos z)))
                  (setq hit
                        (cond
                         ((eq kind 'footnote-ref) 'fallback)
                         ((eq (aref text b) ?<)
                          (let ((url (substring text from to)))
                            (if (string-search ":" url)
                                url
                              (concat "mailto:" url))))
                         (t
                          (let* ((pairs (djot--inline-pairs text b e))
                                 (suffix (djot--label-suffix
                                          text (1+ to) e pairs
                                          (eq kind 'image)))
                                 (target (and suffix
                                              (djot--suffix-target suffix))))
                            (pcase (and suffix (djot--suffix-kind suffix))
                              ('inline
                               (cond
                                ((or (null target) (string-empty-p target))
                                 'none)
                                ((string-prefix-p "#" target) 'fallback)
                                (t (substring-no-properties target))))
                              ('reference 'fallback)
                              (_ 'none)))))))))
             (obs (djot--make-observer nil on-inline nil nil))
             (parser (djot--edit-parser beg end obs))
             (ctx (djot--parser-ctx parser)))
        (if (> (hash-table-count (djot--ctx-footnotes ctx)) 0)
            'fallback
          (while (djot-parser-next parser))
          hit))))))

(defun djot--link-at-point (&optional fragment)
  "Return an absolute destination position or URL for the link at point.
With FRAGMENT, locate that heading ID instead of reading a link."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (when (and (eobp) (not (bolp))) (backward-char))
        (let* ((case-fold-search nil)
               (pos (1- (point)))
               (fast (and (not fragment) djot-incremental-mode
                          (djot--link-at-point-local pos))))
          (cond
           ((eq fast 'none) nil)
           ((stringp fast) fast)
           (t
            (let* ((locations (make-hash-table :test #'eq))
                   ctx target
                   (on-def
                    (lambda (table key source offset)
                      (djot--navigation-record
                       locations table key source offset)))
                   (on-inline
                    (unless fragment
                      (lambda (type text smap beg end from to)
                        ;; Outer labels are reported before their children.
                        (when-let* (((memq type '(link image footnote-ref)))
                                    (a (and (< beg end)
                                            (djot--slice-map-pos smap beg)))
                                    ((<= a pos))
                                    (b (djot--slice-map-end smap text end))
                                    ((< pos b)))
                          (setq target (djot--navigation-target
                                        ctx locations type text beg end
                                        from to))))))
                   (obs (djot--make-observer nil on-inline on-def nil))
                   (parser (djot--edit-parser 1 (point-max) obs)))
              (setq ctx (djot--parser-ctx parser))
              ;; Keep the renderer's first-reference order for heading IDs.
              (while (djot-parser-next parser))
              (unless (or fragment target)
                (djot--navigation-unused-notes
                 parser (djot--make-observer nil on-inline nil nil)))
              (cond
               (fragment
                (djot--navigation-lookup locations 'heading fragment))
               ((integerp target) target)
               ((or (null target) (string-empty-p target)) nil)
               ((string-prefix-p "#" target)
                (djot--navigation-lookup
                 locations 'heading
                 (djot--decode-link (substring target 1))))
               (t (substring-no-properties target)))))))))))

(defun djot--xref-definitions-table ()
  "Return a hash table mapping definition identifiers to buffer positions.
Keys are normalized link labels, `[^name]' for footnotes, and `#id' for
heading anchors, following the parser's effective definition rules."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (let* ((case-fold-search nil)
               (locations (make-hash-table :test #'eq))
               (on-def
                (lambda (table key source offset)
                  (djot--navigation-record
                   locations table key source offset)))
               (obs (djot--make-observer nil nil on-def nil))
               (parser (djot--edit-parser 1 (point-max) obs))
               (ctx (djot--parser-ctx parser))
               (defs (make-hash-table :test #'equal)))
          (while (djot-parser-next parser))
          (let ((links-map (gethash (djot--ctx-links ctx) locations))
                (heads (gethash 'heading locations)))
            ;; Record heading aliases first so explicit link defs win on ties.
            (when heads
              (maphash (lambda (k entry)
                         (let ((url (car entry)))
                           (when (and (stringp url) (string-prefix-p "#" url))
                             (when-let* ((pos (gethash (substring url 1)
                                                       heads)))
                               (puthash k pos defs)))))
                       (djot--ctx-links ctx)))
            (when links-map
              (maphash (lambda (k pos)
                         (when (integerp pos) (puthash k pos defs)))
                       links-map))
            (when-let* ((notes (gethash (djot--ctx-footnotes ctx) locations)))
              (maphash (lambda (k pos)
                         (when (integerp pos)
                           (puthash (concat "[^" k "]") pos defs)))
                       notes))
            (when heads
              (maphash (lambda (k pos)
                         (when (integerp pos)
                           (puthash (concat "#" k) pos defs)))
                       heads)))
          defs)))))

(defun djot--definition-at-point (node)
  "Return the canonical xref identifier for definition NODE, or nil.
NODE is a source-path entry of type `link-definition',
`footnote-definition' or `heading'."
  (let* ((type (plist-get node :type))
         (target (if (eq type 'heading)
                     (car (plist-get node :open))
                   (plist-get node :beg))))
    (when target
      (save-excursion
        (save-match-data
          (save-restriction
            (widen)
            (let* ((case-fold-search nil)
                   found
                   (on-def
                    (lambda (table key _source offset)
                      (when (and offset (= (1+ offset) target)
                                 (eq (eq table 'heading) (eq type 'heading)))
                        (setq found
                              (pcase type
                                ('heading (concat "#" key))
                                ('footnote-definition (concat "[^" key "]"))
                                (_ key))))))
                   (obs (djot--make-observer nil nil on-def nil))
                   (parser (djot--edit-parser 1 (point-max) obs)))
              (while (and (not found) (djot-parser-next parser)))
              (unless found
                (djot--navigation-unused-notes parser))
              found)))))))

(defun djot--xref-references (identifier)
  "Return sorted buffer positions referencing IDENTIFIER in the full buffer.
IDENTIFIER uses `[^name]' for footnotes, `#id' for document anchors, a
normalized label for reference links and images, or a direct URL."
  (when (and (stringp identifier) (not (string-empty-p identifier)))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (let* ((case-fold-search nil)
                 (mode (cond
                        ((and (string-prefix-p "[^" identifier)
                              (string-suffix-p "]" identifier)
                              (> (length identifier) 3))
                         'footnote)
                        ((and (string-prefix-p "#" identifier)
                              (> (length identifier) 1))
                         'anchor)
                        (t 'link)))
                 (want (pcase mode
                         ('footnote
                          (djot--normalize-ref (substring identifier 2 -1)))
                         ('anchor
                          (djot--decode-link (substring identifier 1)))
                         (_ (djot--normalize-ref identifier))))
                 ctx ref-hits url-hits
                 (on-inline
                  (when (eq mode 'link)
                    (lambda (type text smap beg end from to)
                      (when (and (memq type '(link image))
                                 (< beg end)
                                 (/= (aref text beg) ?<))
                        (let* ((pairs (djot--inline-pairs text beg end))
                               (suffix (djot--label-suffix
                                        text (1+ to) end pairs
                                        (eq type 'image))))
                          (when (and suffix
                                     (eq (djot--suffix-kind suffix)
                                         'reference))
                            (let* ((label (or (djot--suffix-target suffix)
                                              (djot--heading-id-text
                                               (substring text from to) ctx)))
                                   (key (djot--normalize-ref label)))
                              (when (and (not (string-empty-p key))
                                         (equal key want))
                                (when-let* ((a (djot--slice-map-pos smap beg)))
                                  (push (1+ a) ref-hits))))))))))
                 (on-ref
                  (lambda (_text smap beg end cell)
                    (when-let* ((a (and (< beg end)
                                        (djot--slice-map-pos smap beg)))
                                (ev (car cell)))
                      (pcase mode
                        ('footnote
                         (when (and (eq (car ev) 'footnote-ref)
                                    (equal (cadr ev) want))
                           (push (1+ a) ref-hits)))
                        ('anchor
                         (when (and (eq (car ev) 'start)
                                    (eq (cadr ev) 'link))
                           (let* ((meta (nth 2 ev))
                                  (url (or (cdr (assoc "href"
                                                       (plist-get meta :attrs)))
                                           (plist-get meta :href))))
                             (when (and (stringp url)
                                        (> (length url) 1)
                                        (eq (aref url 0) ?#)
                                        (equal (djot--decode-link
                                                (substring url 1))
                                               want))
                               (push (1+ a) ref-hits)))))
                        ('link
                         (when (and (eq (car ev) 'start)
                                    (memq (cadr ev) '(link image)))
                           (let* ((image (eq (cadr ev) 'image))
                                  (meta (nth 2 ev))
                                  (url (if image
                                           (plist-get meta :src)
                                         (or (cdr (assoc
                                                   "href"
                                                   (plist-get meta :attrs)))
                                             (plist-get meta :href)))))
                             (when (equal url identifier)
                               (push (1+ a) url-hits)))))))))
                 (obs (djot--make-observer nil on-inline nil on-ref))
                 (parser (djot--edit-parser 1 (point-max) obs)))
            (setq ctx (djot--parser-ctx parser))
            (while (djot-parser-next parser))
            (djot--navigation-unused-notes parser obs)
            (let* ((hits (if (or (not (eq mode 'link))
                                 ref-hits
                                 (gethash want (djot--ctx-links ctx)))
                             ref-hits
                           url-hits))
                   (sorted (sort hits #'<)))
              (cl-delete-duplicates sorted))))))))

(defun djot--eldoc-node-info (ctx locations type text beg end from to)
  "Describe TYPE link or footnote in TEXT[BEG..END) (label FROM..TO) for Eldoc.
Resolve definitions against CTX and recorded LOCATIONS."
  (cond
   ((eq type 'footnote-ref)
    (let ((key (djot--normalize-ref (substring text from to))))
      (list :kind 'footnote :key key
            :pos (djot--navigation-lookup
                  locations (djot--ctx-footnotes ctx) key))))
   ((eq (aref text beg) ?<)
    (let ((url (substring text from to)))
      (list :kind 'link
            :url (if (string-search ":" url) url (concat "mailto:" url)))))
   (t
    (let* ((pairs (djot--inline-pairs text beg end))
           (suffix (djot--label-suffix text (1+ to) end pairs
                                       (eq type 'image)))
           (target (and suffix (djot--suffix-target suffix))))
      (pcase (and suffix (djot--suffix-kind suffix))
        ('inline
         (cond
          ((or (null target) (string-empty-p target)) nil)
          ((and (not (eq type 'image)) (string-prefix-p "#" target))
           (let ((frag (djot--decode-link (substring target 1))))
             (list :kind 'anchor :frag frag
                   :pos (djot--navigation-lookup locations 'heading frag))))
          (t (list :kind (if (eq type 'image) 'image 'link)
                   :url (substring-no-properties target)))))
        ('reference
         (let* ((label (or target (djot--heading-id-text
                                   (substring text from to) ctx)))
                (key (djot--normalize-ref label))
                (links (djot--ctx-links ctx))
                (entry (and (not (string-empty-p key)) (gethash key links)))
                (url (and entry (car entry)))
                (pos (and entry (djot--navigation-lookup locations links key)))
                (apos (and (stringp url) (string-prefix-p "#" url)
                           (djot--navigation-lookup
                            locations 'heading
                            (djot--decode-link (substring url 1))))))
           (unless (string-empty-p key)
             (list :kind 'ref :image (eq type 'image) :key key
                   :url (and (stringp url) (substring-no-properties url))
                   :pos pos :anchor-pos apos)))))))))

(defun djot--eldoc-at-point ()
  "Return a plist describing the Djot link, image or footnote at point, or nil."
  (save-excursion
    (save-match-data
      (let ((case-fold-search nil)
            node)
        (dolist (item (djot-source-path-at-point))
          (when (memq (plist-get item :type) '(link image footnote-ref))
            (setq node item)))
        (when node
          (let* ((pos (1- (point)))
                 (fast (and djot-incremental-mode (not (buffer-narrowed-p))
                            (djot--link-at-point-local pos))))
            (cond
             ((eq fast 'none) nil)
             ((stringp fast)
              (list :kind (if (eq (plist-get node :type) 'image) 'image 'link)
                    :url fast))
             (t
              (save-restriction
                (widen)
                (let* ((locations (make-hash-table :test #'eq))
                       ctx info
                       (on-def
                        (lambda (table key source offset)
                          (djot--navigation-record
                           locations table key source offset)))
                       (on-inline
                        (lambda (type text smap beg end from to)
                          (when-let* (((memq type '(link image footnote-ref)))
                                      (a (and (< beg end)
                                              (djot--slice-map-pos smap beg)))
                                      ((<= a pos))
                                      (b (djot--slice-map-end smap text end))
                                      ((< pos b)))
                            (setq info
                                  (djot--eldoc-node-info
                                   ctx locations type text beg end from to)))))
                       (obs (djot--make-observer nil on-inline on-def nil))
                       (parser (djot--edit-parser 1 (point-max) obs)))
                  (setq ctx (djot--parser-ctx parser))
                  (while (djot-parser-next parser))
                  (unless info
                    (djot--navigation-unused-notes
                     parser (djot--make-observer nil on-inline nil nil)))
                  ;; Resolve heading anchors even when the link precedes it.
                  (when (and info (eq (plist-get info :kind) 'anchor)
                             (null (plist-get info :pos)))
                    (plist-put info :pos
                               (djot--navigation-lookup
                                locations 'heading (plist-get info :frag))))
                  (when (and info (eq (plist-get info :kind) 'ref)
                             (null (plist-get info :anchor-pos))
                             (stringp (plist-get info :url))
                             (string-prefix-p "#" (plist-get info :url)))
                    (plist-put info :anchor-pos
                               (djot--navigation-lookup
                                locations 'heading
                                (djot--decode-link
                                 (substring (plist-get info :url) 1)))))
                  info))))))))))

(provide 'djot-incremental)
;;; djot-incremental.el ends here
