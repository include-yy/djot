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
(cl-defstruct (djot--node (:type vector) (:constructor nil))
  "Deferred-offset range/block prefix [BEG END SHIFT]."
  beg end shift)

(cl-defstruct (djot--range (:type vector) (:include djot--node)
                           (:constructor nil))
  "Independently editable range [BEG END SHIFT CELL RULE DIRTY]."
  cell rule dirty)

(cl-defstruct (djot--block (:type vector) (:include djot--node)
                           (:constructor nil))
  "Top-level block index entry [BEG END SHIFT TYPE &optional ITEMS]."
  type items)

(cl-defstruct (djot--damage (:type vector) (:constructor nil))
  "Pending font-lock damage interval [TICK BEG END SHIFT]."
  tick beg end shift)

(cl-defstruct (djot--span (:type vector) (:constructor nil))
  "Coalesced outer edit span [TICK BEG END DELTA]."
  tick beg end delta)

(cl-defstruct (djot--srow (:type vector) (:constructor nil))
  "Source-index tree row [BEG END TYPE OPEN-END CLOSE-BEG PARENT]."
  beg end type open-end close-beg parent)

(cl-defstruct (djot--prose-parts (:type vector) (:constructor nil))
  "Reparsed prose replacement parts [GROUPS RANGES BLOCKS]."
  groups ranges blocks)

(cl-defstruct (djot--cache (:type vector) (:constructor djot--make-cache))
  "Per-buffer incremental parse and source-index cache.
GROUPS holds event batches in reverse document order.  INDEX and BLOCKS
are sorted vectors whose entries begin with [beg end shift], where SHIFT
applies to the right half of a binary search below that pivot.
DAMAGE is [tick beg end shift] in post-edit coordinates, tracking length
changes not yet applied to the old block index."
  owner tick context blocks index groups result paths
  dirty pending span damage)

(defsubst djot--block-has-items-p (block)
  "Return non-nil when top-level BLOCK carries a per-item index."
  (> (length block) 4))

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
    ;; Definition edits passed both line checks.  For ordinary paragraphs
    ;; only trust edits past the first word on the first line.  Otherwise
    ;; even one changed character could open a fence.
    (when (or (memq (car rule) '(definition item quote))
              (and (eq (car rule) 'paragraph)
                   (save-excursion
                     (goto-char end)
                     (when (= (line-beginning-position) start)
                       (goto-char start)
                       (skip-chars-forward "^ \t\n" beg)
                       (< (point) beg)))))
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
        (vector (djot--damage-tick state)
                (if (zerop first) (point-min)
                  (djot--block-end (aref new (1- first))))
                (if (= j (length new)) (point-max)
                  (djot--block-beg (aref new j)))
                0)))))

;;;; Building the editing indexes

(defun djot--edit-clear ()
  "Release the current buffer's ranges and cached events."
  (setq djot--edit-cache nil))

(defsubst djot--edit-buf-line-beg (pos)
  "Return the line-start buffer position containing POS."
  (goto-char pos)
  (line-beginning-position))

(defsubst djot--edit-buf-line-after (pos)
  "Return the buffer position after the line containing POS."
  (goto-char pos)
  (let ((eol (line-end-position)))
    (if (< eol (point-max)) (1+ eol) eol)))

(defsubst djot--edit-ir-line-after (beg end)
  "Return buffer position after the line ending 0-based range [BEG, END)."
  (djot--edit-buf-line-after (1+ (max beg (1- end)))))

(defsubst djot--edit-buf-blank-p (pos)
  "Return non-nil if the line starting at POS is blank."
  (goto-char pos)
  (skip-chars-forward " \t")
  (or (eolp) (and (eq (char-after) ?\r) (= (1+ (point)) (line-end-position)))))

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
            (when (eq kind 'quote) (forward-char 2))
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

(defun djot--edit-paragraph-p (lines start end &optional offset)
  "Can LINES[START..END) be parsed as an isolated paragraph?
OFFSET is the body's first column inside an indented definition.
Exclude starts that can extend a preceding list, table caption or note.
Keep lines with potential block syntax on the full rebuild path."
  (let ((first (aref lines start)) (i start) (pos (or offset 0)))
    (and (eq (djot--first-nonblank-pos first) pos)
         (/= (aref first pos) ?^)
         (not (aref djot--subblock-starter-table (aref first pos)))
         (not (and (djot--list-plausible-p first pos)
                   (djot--list-marker-match first t pos)))
         (progn
           (while (and (< i end)
                       (let ((ch (djot--first-nonblank-char (aref lines i))))
                         (and ch (not (memq ch '(?# ?\[ ?\{ ?` ?~))))))
             (setq i (1+ i)))
           (= i end)))))

(defun djot--edit-buf-paragraph-p (beg end &optional offset)
  "Return non-nil if buffer lines BEG..END form an isolated paragraph.
OFFSET is the expected leading horizontal whitespace on the first line."
  (let ((lines (djot--edit-read-lines beg end)))
    (djot--edit-paragraph-p lines 0 (length lines) offset)))

(defun djot--edit-range (ir blk-beg blk-end cell link-count)
  "Index the top-level IR block at BLK-BEG..BLK-END, whose events are in CELL.
LINK-COUNT is the size of the reference namespace when this block began."
  (let* ((kind (djot--ir-kind ir))
         (body-beg (djot--edit-buf-line-beg (1+ (djot--ir-beg ir))))
         (opener (caar cell))
         beg finish rule)
    (cond
     ((and (eq kind 'code)
           (djot--code-meta-closed-p (djot--ir-meta ir))
           (djot--ir-close-beg ir)
           (or (eq (car opener) 'raw-block) (eq (cadr opener) 'code-block)))
      (let* ((open-end (djot--edit-buf-line-after body-beg))
             (close-beg (djot--edit-buf-line-beg (1+ (djot--ir-close-beg ir))))
             (fence-end (if (and (> open-end body-beg)
                                 (eq (char-before open-end) ?\n))
                            (let ((e (1- open-end)))
                              (if (and (> e body-beg) (eq (char-before e) ?\r))
                                  (1- e) e))
                          open-end))
             (fence-line (buffer-substring-no-properties body-beg fence-end)))
        (when (<= open-end close-beg)
          (setq beg open-end
                finish close-beg
                rule (cons 'code (djot--code-fence-match fence-line))))))
     ((and (eq kind 'table) (eq (car opener) 'start) (eq (cadr opener) 'table))
      (when (< body-beg blk-end)
        (let ((tlines (djot--edit-read-lines body-beg blk-end)))
          (when (eq (djot--first-nonblank-char (aref tlines 0)) ?|)
            (setq beg body-beg
                  finish blk-end
                  rule (list 'table tlines link-count))))))
     ((and (eq kind 'paragraph) (eq (car opener) 'start)
           (eq (cadr opener) 'paragraph)
           (or (= blk-beg (point-min))
               (progn (goto-char blk-beg) (forward-line -1)
                      (djot--edit-buf-blank-p (point))))
           (or (= blk-end (point-max)) (djot--edit-buf-blank-p blk-end))
           (djot--edit-buf-paragraph-p body-beg blk-end))
      (setq beg body-beg
            finish blk-end
            rule (cons (if (/= blk-beg body-beg) 'attributed 'paragraph)
                       link-count))))
    (when rule
      ;; Deleting the final LF may join two blocks.  Code ranges
      ;; instead end at the beginning of the closing fence.
      (when (and (not (eq (car rule) 'code))
                 (eq (char-before finish) ?\n))
        (setq finish (1- finish)))
      (vector beg finish 0 cell rule nil))))

(defun djot--edit-take-events (parser)
  "Take PARSER's forward event queue and record its footnote references."
  (let* ((pstate (djot--parser-state parser))
         (events (djot--pstate-events pstate)))
    (setf (djot--pstate-events pstate) nil)
    (dolist (event events)
      (when (eq (car event) 'footnote-ref)
        (djot--record-footnote-ref pstate (cadr event))))
    events))

(defun djot--edit-ir-block-type (ir)
  "Map top-level IR node to the public block-index type symbol."
  (pcase (djot--ir-kind ir)
    ('open-div 'div)
    ('open-blockquote 'blockquote)
    ('open-list 'list)
    ('code (if (string-prefix-p "=" (djot--code-meta-info (djot--ir-meta ir)))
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

(defun djot--edit-all-indented-p (beg end)
  "Return non-nil when every line in BEG..END starts with horizontal space."
  (goto-char beg)
  (let ((ok t))
    (while (and ok (< (point) end))
      (if (djot--hspace-p (char-after))
          (forward-line 1)
        (setq ok nil)))
    ok))

(defun djot--edit-partition (groups ranges parts items)
  "Give each checked paragraph in PARTS a private event group.
PARTS and optional ITEMS are in reverse source order.  Only cut the
unpublished event spine after the entire container has been checked."
  (let ((events (pop groups)) previous)
    (dolist (range (nreverse parts))
      (let* ((bounds (djot--range-cell range))
             (before (car bounds)) (last (cdr bounds)))
        (unless (eq before previous)
          (push events groups)
          (setq events (cdr before))
          (setcdr before nil))
        (push events groups)
        (setq events (cdr last) previous last)
        (setcdr last nil)
        (setf (djot--range-cell range) groups)
        (push range ranges)))
    (push events groups))
  (list groups ranges (and items (vconcat (nreverse items)))))

(defun djot--edit-def-item-ranges (ir-blocks start limit slot anchor links)
  "Collect editable paragraph ranges for definition IR-BLOCKS[START..LIMIT).
Return nil if the item contains non-paragraph blocks or lazy lines."
  (let ((idx start) ranges)
    (catch 'complex
      (while (< idx limit)
        (let ((pir (aref ir-blocks idx)))
          (unless (and (eq (djot--ir-kind pir) 'paragraph)
                       (null (djot--ir-attrs pir)))
            (throw 'complex nil))
          (let* ((pbeg (1+ (djot--ir-beg pir)))
                 (line-beg (djot--edit-buf-line-beg pbeg))
                 (pend-after (djot--edit-ir-line-after
                              (djot--ir-beg pir) (djot--ir-end pir)))
                 (offset (- pbeg line-beg))
                 (last (djot--edit-paragraph-end anchor)))
            (unless (and last (> offset 0)
                         (djot--edit-all-indented-p line-beg pend-after))
              (throw 'complex nil))
            (when (djot--edit-buf-paragraph-p line-beg pend-after offset)
              (let ((pend (if (eq (char-before pend-after) ?\n)
                              (1- pend-after) pend-after)))
                (push (vector pbeg pend 0 (cons anchor last)
                              (list 'definition links slot) nil)
                      ranges)))
            (setq anchor last idx (1+ idx)))))
      (and (equal (cadr anchor) '(end definition)) (nreverse ranges)))))

(defun djot--edit-definitions (ir-blocks cursor next links groups ranges block)
  "Partition a top-level definition list using IR-BLOCKS[CURSOR..NEXT).
Use only unindented lists without attached attributes or `]:' tokens.
Keep item coordinates relative to the public outer BLOCK."
  (let* ((base (djot--block-beg block))
         (blk-end (djot--block-end block))
         (ev (car groups))
         (idx (1+ cursor)) (limit (1- next)) (slot 0) items parts)
    (when (and (eq (char-after base) ?:)
               (not (progn (goto-char base) (search-forward "]:" blk-end t))))
      (catch 'unsupported
        (while (< idx limit)
          (let* ((child (aref ir-blocks idx))
                 (ckind (djot--ir-kind child)))
            (cond
             ((eq ckind 'term)
              (setq ev (djot--edit-skip-event-block (cddr ev) 'term)
                    idx (1+ idx)))
             ((eq ckind 'open-definition)
              (let* ((eidx (djot--ir-end-idx child))
                     (ibeg-raw (djot--def-item-item-beg (djot--ir-meta child)))
                     (ibeg (1+ ibeg-raw))
                     (iend (djot--edit-ir-line-after
                            ibeg-raw (djot--ir-end child))))
                (unless (and (= ibeg (djot--edit-buf-line-beg ibeg))
                             (eq (char-after ibeg) ?:))
                  (throw 'unsupported nil))
                (setq ev (cdr ev))
                (unless (equal (car ev) '(start definition nil))
                  (throw 'unsupported nil))
                (push (vector (- ibeg base) (- iend base) 0 'list) items)
                (dolist (r (djot--edit-def-item-ranges
                            ir-blocks (1+ idx) eidx slot ev links))
                  (push r parts))
                (setq ev (djot--edit-skip-event-block (cdr ev) 'definition)
                      idx (1+ eidx) slot (1+ slot))))
             (t (throw 'unsupported nil)))))
        (when parts (djot--edit-partition groups ranges parts items))))))

(defun djot--edit-quote-lines-p (beg end)
  "Return non-nil when every line in BEG..END starts with `>' or `> '."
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

(defun djot--edit-quote-parts (ir-blocks idx limit anchor links)
  "Collect (ANCHOR . PARTS) for a plain top-level blockquote from IR."
  (let (parts)
    (while (< idx limit)
      (let ((pir (aref ir-blocks idx)))
        (unless (and (eq (djot--ir-kind pir) 'paragraph)
                     (null (djot--ir-attrs pir)))
          (throw 'unsupported nil))
        (let* ((pbeg (1+ (djot--ir-beg pir)))
               (pend-after (djot--edit-ir-line-after
                            (djot--ir-beg pir) (djot--ir-end pir)))
               (pend (if (eq (char-before pend-after) ?\n)
                         (1- pend-after) pend-after))
               (last (djot--edit-paragraph-end anchor)))
          (unless (and last (not (aref djot--subblock-starter-table
                                       (char-after pbeg))))
            (throw 'unsupported nil))
          (push (vector pbeg pend 0 (cons anchor last) (list 'quote links) nil)
                parts)
          (setq anchor last idx (1+ idx)))))
    (cons anchor parts)))

(defun djot--edit-list-parts (ir-blocks idx limit anchor base links)
  "Collect (ANCHOR PARTS . ITEMS) for a plain top-level list from IR."
  (let ((slot 0) items parts)
    (while (< idx limit)
      (let ((iir (aref ir-blocks idx)))
        (unless (eq (djot--ir-kind iir) 'open-list-item)
          (throw 'unsupported nil))
        (let* ((eidx (djot--ir-end-idx iir))
               (ibeg (1+ (djot--ir-beg iir)))
               (iend (djot--edit-ir-line-after
                      (djot--ir-beg iir) (djot--ir-end iir)))
               (eol (progn (goto-char ibeg) (line-end-position)))
               (eol (if (and (> eol ibeg) (eq (char-before eol) ?\r))
                        (1- eol) eol))
               (line (buffer-substring-no-properties ibeg eol))
               (lm (and (= ibeg (line-beginning-position))
                        (djot--list-marker-match line)))
               (marker (and lm (djot--lm-body-start lm)))
               (first-para t) (j (1+ idx)))
          (unless (and marker (string-match-p "[^ \t]" line marker)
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
                     (p-line-beg (djot--edit-buf-line-beg pbeg))
                     (pend-after (djot--edit-ir-line-after
                                  (djot--ir-beg pir) (djot--ir-end pir)))
                     (pend (if (eq (char-before pend-after) ?\n)
                               (1- pend-after) pend-after))
                     (next-line (djot--edit-buf-line-after pbeg))
                     (last (djot--edit-paragraph-end anchor)))
                (unless (and last
                             (or first-para
                                 (djot--hspace-p (char-after p-line-beg)))
                             (or (>= next-line pend-after)
                                 (djot--edit-all-indented-p
                                  next-line pend-after))
                             (not (aref djot--subblock-starter-table
                                        (char-after pbeg))))
                  (throw 'unsupported nil))
                (let ((single (and first-para (>= next-line pend-after)
                                   (equal (cadr last) '(end list-item)))))
                  (push (vector pbeg pend 0 (cons anchor last)
                                (list 'item links slot
                                      (and first-para marker) single)
                                nil)
                        parts))
                (setq anchor last first-para nil j (1+ j)))))
          (unless (equal (cadr anchor) '(end list-item))
            (throw 'unsupported nil))
          (push (vector (- ibeg base) (- iend base) 0 'list) items)
          (setq anchor (cdr anchor) idx (1+ eidx) slot (1+ slot)))))
    (cons anchor (cons parts items))))

(defun djot--edit-container (ir-blocks cursor next links groups ranges block)
  "Partition a top-level blockquote or bullet/ordered/task list from IR.
Only accept unindented markers, direct plain paragraphs and matching
events.  Reject lazy continuations, nested blocks and `]:' definitions."
  (let* ((top (aref ir-blocks cursor))
         (quote-p (eq (djot--ir-kind top) 'open-blockquote))
         (base (djot--block-beg block))
         (blk-end (djot--block-end block)))
    (when (and (= base (djot--edit-buf-line-beg (1+ (djot--ir-beg top))))
               (not (progn (goto-char base) (search-forward "]:" blk-end t)))
               (or (not quote-p) (djot--edit-quote-lines-p base blk-end)))
      (catch 'unsupported
        (let* ((res (if quote-p
                        (djot--edit-quote-parts
                         ir-blocks (1+ cursor) (1- next) (car groups) links)
                      (djot--edit-list-parts
                       ir-blocks (1+ cursor) (1- next) (car groups)
                       base links)))
               (anchor (car res))
               (parts (if quote-p (cdr res) (cadr res)))
               (items (unless quote-p (cddr res))))
          (when (and parts (null (cddr anchor))
                     (equal (cadr anchor)
                            (if quote-p '(end blockquote) '(end list))))
            (djot--edit-partition groups ranges parts items)))))))

(defun djot--edit-parser (beg end &optional observer)
  "Build a parser for BEG..END with optional `djot--observer' OBSERVER."
  (djot--make-parser (buffer-substring-no-properties beg end) nil observer))

(defun djot--edit-rebuild ()
  "Build events, editable ranges and top-level blocks in the same pass.
Only this pass has the original batch boundaries.  Nested source
positions remain lazy."
  (let* ((src (buffer-substring-no-properties (point-min) (point-max)))
         (parser (djot--make-parser src))
         (pstate (djot-parser--state parser))
         (ctx (djot--parser-ctx parser))
         (ir-blocks (djot-parser--blocks parser))
         (ir-count (length ir-blocks))
         groups ranges blocks
         (cursor 0))
    (save-excursion
      (while (< cursor ir-count)
        (let* ((ir (aref ir-blocks cursor))
               (next (djot--ir-next-top ir-blocks cursor))
               (abeg (or (djot--ir-attr-beg ir) (djot--ir-beg ir)))
               (iend (djot--ir-end ir))
               (blk-beg (djot--edit-buf-line-beg (1+ abeg)))
               (blk-end (djot--edit-ir-line-after abeg iend))
               (type (djot--edit-ir-block-type ir))
               (link-count (hash-table-count (djot--ctx-links ctx))))
          (push (vector blk-beg blk-end 0 type) blocks)
          (let ((ev (nreverse (djot--emit-ir-range
                               ir-blocks cursor next ctx nil pstate))))
            (when ev
              (setf (djot--pstate-events pstate) ev)
              (push (djot--edit-take-events parser) groups)
              (let* ((opener (caar groups))
                     (parts
                      (cond
                       ((and (eq (car opener) 'start)
                             (eq (cadr opener) 'list)
                             (eq (plist-get (nth 2 opener) :kind) 'definition)
                             (not (plist-get (nth 2 opener) :attrs)))
                        (djot--edit-definitions
                         ir-blocks cursor next link-count
                         groups ranges (car blocks)))
                       ((and (eq (car opener) 'start)
                             (or (equal opener '(start blockquote nil))
                                 (and (eq (cadr opener) 'list)
                                      (memq (plist-get (nth 2 opener) :kind)
                                            '(bullet ordered task))
                                      (not (plist-get (nth 2 opener) :attrs)))))
                        (djot--edit-container
                         ir-blocks cursor next link-count
                         groups ranges (car blocks))))))
                (if parts
                    (progn
                      (setq groups (car parts) ranges (cadr parts))
                      (when (nth 2 parts)
                        (setcar blocks (vconcat (car blocks)
                                                (list (nth 2 parts))))))
                  (when-let* ((range (djot--edit-range
                                      ir blk-beg blk-end groups link-count)))
                    (push range ranges))))))
          (setq cursor next))))
    (setf (djot--pstate-cursor pstate) ir-count)
    ;; Closing sections and footnote bodies come from the normal pull
    ;; reader.  A footnote may itself enqueue another referenced note.
    (while (progn (djot--parser-refill pstate) (djot--pstate-events pstate))
      (push (djot--edit-take-events parser) groups))
    (let* ((new (vconcat (nreverse blocks)))
           (damage (djot--edit-rebuilt-damage djot--edit-cache new)))
      (setq djot--edit-cache
            (djot--make-cache
             :owner (current-buffer)
             :tick (buffer-chars-modified-tick)
             :context ctx
             :blocks new
             :index (vconcat (nreverse ranges))
             :groups groups
             :damage damage)))))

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
        (cond ((eq (car rule) 'quote) (forward-char 2))
              ((and (eq (car rule) 'item) (nth 3 rule)
                    (not (djot--hspace-p (char-after))))
               (forward-char (nth 3 rule))))
        (skip-chars-forward " \t" beg)
        (and (< (point) beg)
             (not (aref djot--subblock-starter-table (char-after)))
             (djot--edit-stable-word-p beg))))))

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
                  (_ (eq (car (djot--range-rule range)) 'paragraph))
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
          (when (or (not (memq (car rule) '(definition item quote)))
                    (djot--edit-body-safe-p beg end rule))
            (setf (djot--cache-pending cache)
                  (list slot block beg (- end beg) (buffer-size)))))
        (unless (or (djot--cache-pending cache) (djot--cache-dirty cache))
          (setf (djot--cache-pending cache)
                (or (djot--edit-paragraph-tail cache beg end)
                    (list nil nil beg (- end beg) (buffer-size)))))))))

(defun djot--edit-after (beg end old-length)
  "Update both position indexes for a replacement of OLD-LENGTH at BEG..END."
  (when-let* ((cache (djot--edit-live-cache)))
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
                                (<= (+ beg old-length) (+ old-beg size))))))
                 (range (and slot (aref index slot)))
                 (rule (and range (djot--range-rule range)))
                 (body (memq (car rule) '(definition item quote)))
                 (item (and body (nth 2 rule))))
      (setf (djot--cache-pending cache) nil)
      (cond
       ;; A paired property change (e.g., before undoing a yank) leaves
       ;; the previous text snapshot and any queued edits intact.
       ((and matched (zerop delta) (eq tick ctick))
        (when-let* ((damage (djot--cache-damage cache)))
          (setf (djot--damage-tick damage) tick)))
       ((not (and matched slot
                  (or (not body)
                      (djot--edit-body-safe-p
                       old-beg (+ old-beg size delta) rule))))
        (let ((span (djot--cache-span cache)))
          (setf (djot--cache-span cache)
                (when (and matched (not slot))
                  (if span
                      (vector tick (djot--span-beg span) (djot--span-end span)
                              (+ delta (djot--span-delta span)))
                    (vector tick beg (+ beg old-length) delta)))
                (djot--cache-tick cache) nil
                (djot--cache-result cache) nil))
        (when (djot--cache-damage cache)
          ;; A contradictory pair cannot bound the affected text either.
          (if (and old-beg (not matched))
              (setf (djot--cache-damage cache) nil)
            (djot--edit-note-change cache beg end delta nil nil))))
       (t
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
            (djot--edit-note-change cache beg end delta blocks block))))))))

;;;; Local reparsing of dirty ranges

(defun djot--edit-note-order (events)
  "Return footnote labels in order of first reference in EVENTS.
The parser queues each label only once.  Repeating a reference cannot
change the queue, even if an earlier group has already used the label."
  (let (labels)
    (dolist (event events)
      (when (eq (car event) 'footnote-ref) (push (cadr event) labels)))
    (if (cdr labels) (delete-dups (nreverse labels)) labels)))

(defun djot--edit-span-notes (groups tail)
  "Collect first references in reverse-linked GROUPS up to shared TAIL."
  (let (labels)
    (while (not (eq groups tail))
      ;; Only the freshly collected label lists may be modified.
      (setq labels (nconc (djot--edit-note-order (car groups)) labels)
            groups (cdr groups)))
    (if (cdr labels) (delete-dups labels) labels)))

(defun djot--edit-links-safe-p (ctx lines link-count)
  "Can LINES use CTX's final link table given LINK-COUNT at block entry?"
  ;; Later headings can add plain-text aliases.  The namespace only grows.
  (or (= link-count (hash-table-count (djot--ctx-links ctx)))
      (let ((i 0))
        (while (and (< i (length lines))
                    (not (string-search "][" (aref lines i))))
          (setq i (1+ i)))
        (= i (length lines)))))

(defun djot--edit-paragraph (ctx beg end link-count &optional kind)
  "Reparse BEG..END with CTX if it can reuse its original LINK-COUNT.
KIND selects explicit quote prefixes or single-line item trimming."
  (let* ((limit (if (eq (char-after end) ?\n) (1+ end) end))
         (lines (djot--edit-read-lines beg limit
                                       (if (eq kind 'quote)
                                           'quote 'paragraph))))
    (when (and (djot--edit-paragraph-p lines 0 (length lines))
               (djot--edit-links-safe-p ctx lines link-count))
      (let* ((partial (not (eq (char-before limit) ?\n)))
             (n (length lines))
             (last-line (aref lines (1- n)))
             (single-item (and partial (eq kind 'single) (= n 1)
                               (not (djot--list-plausible-p last-line 0 t))))
             (trimmed-end (djot--paragraph-last-end
                           last-line 0 (length last-line) partial single-item))
             (last-trimmed (if (= trimmed-end (length last-line))
                               last-line
                             (substring last-line 0 trimmed-end)))
             (text (if (= n 1)
                       last-trimmed
                     (aset lines (1- n) last-trimmed)
                     (mapconcat #'identity lines "\n"))))
        (nreverse
         (cons '(end paragraph)
               (djot--push-inlines text ctx (list '(start paragraph nil))
                                   (not partial))))))))

(defun djot--edit-table-row-p (before after)
  "Can BEFORE become AFTER without changing the layout of a table row?
Use the normal reader to distinguish cell boundaries from literal pipes."
  (let ((a (djot--table-row before)) (b (djot--table-row after)))
    (and (eq (car a) 'row) (eq (car b) 'row)
         (= (length a) (length b))
         (= (djot--first-nonblank-pos before)
            (djot--first-nonblank-pos after)))))

(defun djot--edit-table-lines-p (old lines)
  "Check LINES against the original table lines OLD.
Only data or header rows may change.  Keep indentation, row and cell
counts, alignment separators and any caption material intact."
  (let ((i 0) (rows t) (ok (= (length lines) (length old))))
    (while (and ok (< i (length lines)))
      (let ((before (aref old i)) (after (aref lines i)))
        ;; A caption continuation can itself look like a table row.
        (unless (eq (djot--first-nonblank-char before) ?|) (setq rows nil))
        (unless (equal before after)
          (setq ok (and rows (djot--edit-table-row-p before after)))))
      (setq i (1+ i)))
    ok))

(defun djot--edit-table (ctx beg end attrs rule)
  "Read a complete table at BEG..END with CTX, unchanged ATTRS and RULE."
  (pcase-let* ((`(table ,old-lines ,link-count) rule)
               (stop (if (eq (char-after end) ?\n) (1+ end) end))
               (lines (djot--edit-read-lines beg stop)))
    (when (and (djot--edit-links-safe-p ctx lines link-count)
               (djot--edit-table-lines-p old-lines lines))
      (let* ((text (buffer-substring-no-properties beg stop))
             (parsed (djot--block-parse text))
             (blocks (car parsed))
             (tctx (cdr parsed)))
        (when (and (= (length blocks) 1)
                   (eq (djot--ir-kind (aref blocks 0)) 'table))
          (let ((ir (aref blocks 0)))
            (setf (djot--ir-attrs ir) attrs
                  (djot--ctx-links tctx) (djot--ctx-links ctx)
                  (djot--ctx-footnotes tctx) (djot--ctx-footnotes ctx)
                  (djot--ctx-used-ids tctx) (djot--ctx-used-ids ctx))
            (nreverse (djot--emit-table-ir text ir tctx nil))))))))

(defun djot--edit-code (beg end fence attrs)
  "Reparse BEG..END with ATTRS while the original FENCE still closes it."
  (when (or (= beg end) (eq (char-before end) ?\n))
    (let* ((ch (car fence))
           (cnt (cadr fence))
           (info (nth 2 fence))
           (indent (nth 3 fence))
           (text (if (= beg end) "" (buffer-substring-no-properties beg end)))
           (len (length text))
           (pos 0)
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
        (let ((body (djot--code-slices-text text (nreverse slices) indent nil)))
          (if (string-prefix-p "=" info)
              (list (list 'raw-block (substring info 1) body))
            (let ((start (if (and (null attrs) (string-empty-p info))
                             '(start code-block (:lang "" :attrs nil))
                           (list 'start 'code-block
                                 (list :lang info :attrs attrs)))))
              (if (string-empty-p body)
                  (list start '(end code-block))
                (list start (list 'str body) '(end code-block))))))))))

(defun djot--edit-reparse (ctx beg end old rule)
  "Return new events for BEG..END under CTX and RULE if note order matches OLD."
  (let ((events
         (pcase (car rule)
           ('paragraph (djot--edit-paragraph ctx beg end (cdr rule)))
           ('attributed
            (when-let* ((new (djot--edit-paragraph ctx beg end (cdr rule))))
              (setcar new (car old))
              new))
           ('definition (djot--edit-paragraph ctx beg end (nth 1 rule)))
           ('item (djot--edit-paragraph ctx beg end (nth 1 rule)
                                        (and (nth 4 rule) 'single)))
           ('quote (djot--edit-paragraph ctx beg end (nth 1 rule) 'quote))
           ('table (djot--edit-table ctx beg end (nth 2 (car old)) rule))
           ('code (djot--edit-code
                   beg end (cdr rule)
                   (and (eq (caar old) 'start)
                        (plist-get (nth 2 (car old)) :attrs)))))))
    (when (and events (equal (djot--edit-note-order old)
                             (djot--edit-note-order events)))
      events)))

;;;; Splitting and joining isolated top-level paragraphs

(defun djot--edit-resize (index slot count entries delta &optional paths)
  "Replace COUNT entries at SLOT in INDEX with ENTRIES.
Changing the vector length changes the binary partitions.  Resolve old
shifts before applying DELTA to the suffix.  Transfer cached rows to
PATHS under their new keys without modifying the live index."
  (let* ((n (length index)) (offsets (make-vector n 0))
         (result (make-vector (+ (- n count) (length entries)) nil))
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
               (offset (+ (aref offsets i) (if (< i slot) 0 delta)))
               (entry old))
          (unless (and (zerop offset) (zerop (djot--node-shift entry)))
            (setq entry (copy-sequence old))
            (setf (djot--node-beg entry) (+ offset (djot--node-beg old))
                  (djot--node-end entry) (+ offset (djot--node-end old))
                  (djot--node-shift entry) 0))
          (when-let* ((data (and paths (not (eq old entry))
                                 (gethash old paths))))
            (remhash old paths)
            (puthash entry data paths))
          (aset result j entry)
          (setq j (1+ j)))))
    result))

(defun djot--edit-prose-block (blocks beg limit count)
  "Find exactly COUNT consecutive top-level paragraphs covering BEG..LIMIT."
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
             (cell (djot--range-cell range)))
        (setq valid
              (and (eq (djot--block-type (aref blocks block)) 'paragraph)
                   (equal rule (djot--range-rule range))
                   (or (not previous) (eq (cdr cell) previous)))
              previous cell
              slot (1+ slot)
              block (1+ block))))
    valid))

(defun djot--edit-read-prose (ctx beg limit rule head tail)
  "Read ordinary paragraphs in BEG..LIMIT with CTX and prepare private groups.
Link new groups to TAIL.  Keep the last range keyed by HEAD, which will
be updated only on commit.  Reject the entire span on any unsafe part."
  (save-excursion
    (goto-char beg)
    (let ((groups tail) ranges blocks failed)
      (while (and (not failed) (< (point) limit))
        ;; Empty lines do not own ranges.  Keep the first LF of each
        ;; separator in the preceding block, outside its editable text.
        (while (and (< (point) limit) (looking-at "[ \t]*\r?\n")
                    (<= (match-end 0) limit))
          (goto-char (match-end 0)))
        (when (< (point) limit)
          (let* ((start (point))
                 (stop (if (re-search-forward "\n[ \t]*\r?\n" limit t)
                           (1+ (match-beginning 0))
                         limit))
                 (end (if (eq (char-before stop) ?\n) (1- stop) stop))
                 (events (djot--edit-paragraph ctx start end (cdr rule))))
            (goto-char stop)
            (if (not events)
                (setq failed t)
              (push events groups)
              (push (vector start end 0 groups rule nil) ranges)
              (push (vector start stop 0 'paragraph) blocks)))))
      (when (and ranges (not failed)
                 (equal (djot--edit-span-notes head tail)
                        (djot--edit-span-notes groups tail)))
        (setf (djot--range-cell (car ranges)) head)
        (vector groups (nreverse ranges) (nreverse blocks))))))

(defun djot--edit-localize (index slot entries)
  "Convert fresh ENTRIES to the existing offsets of INDEX from SLOT.
When the paragraph count stays the same, so do the binary partitions."
  (dolist (entry entries)
    (let ((offset (cdr (djot--edit-locate index slot t))))
      (setf (djot--node-beg entry) (- (djot--node-beg entry) offset)
            (djot--node-end entry) (- (djot--node-end entry) offset)))
    (setq slot (1+ slot))))

(defun djot--edit-overwrite (index slot entries delta &optional paths)
  "Install localized ENTRIES from SLOT, deferring DELTA past the last one.
Called only during commit.  Preserve the shift at each old pivot."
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
        (cblocks (djot--cache-blocks cache)))
    (when-let* ((left (aref index slot))
                (right (aref index last))
                (rule (djot--range-rule left))
                (_ (eq (car rule) 'paragraph))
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
                (head (djot--range-cell right))
                (parts (djot--edit-read-prose
                        (djot--cache-context cache)
                        beg limit rule head (cdr (djot--range-cell left)))))
      (let ((groups (djot--prose-parts-groups parts))
            (ranges (djot--prose-parts-ranges parts))
            (blocks (djot--prose-parts-blocks parts))
            (paths (djot--cache-paths cache)) patch)
        (if (= count (length ranges))
            (progn
              (djot--edit-localize index slot ranges)
              (djot--edit-localize cblocks block blocks)
              (setq patch (vector slot block delta ranges blocks)
                    ranges index blocks cblocks))
          (when paths (setq paths (copy-hash-table paths)))
          (setq ranges (djot--edit-resize index slot count ranges delta)
                blocks (djot--edit-resize cblocks block count
                                          blocks delta paths)))
        (vector head (car groups) (cdr groups)
                ranges blocks paths beg limit patch)))))

(defun djot--edit-commit-prose (cache change)
  "Publish CHANGE into CACHE in one step, or rebuild if preparation failed."
  (if (not change) (djot--edit-rebuild)
    (pcase-let ((`[,head ,events ,prev ,ranges ,blocks ,paths
                         ,beg ,limit ,patch] change)
                (inhibit-quit t))
      (when patch
        (pcase-let ((`[,slot ,block ,delta ,rs ,bs] patch))
          (djot--edit-overwrite ranges slot rs delta)
          (djot--edit-overwrite blocks block bs delta paths)))
      (setcar head events)
      (setcdr head prev)
      (setf (djot--cache-index cache) ranges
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
  "Include one adjacent paragraph when SLOT through LAST disappear.
Keep a surviving group to attach to the unchanged suffix.  If the
neighbors could interact across the deletion, rebuild instead."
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
              (_ (eq (car (djot--range-rule range)) 'paragraph)))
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
  "Exclude trailing LFs from a dirty paragraph in CACHE before reading it.
The block owns the first LF.  Both indexes already account for the
total edit length, so their deferred suffix shifts stay unchanged."
  (save-excursion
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
      cut)))

(defun djot--edit-refresh-ranges (cache)
  "Refresh dirty ranges in CACHE if every replacement succeeds.
Return nil on failure, leaving the event groups and dirty queue intact."
  (let ((dirty (djot--cache-dirty cache))
        (index (djot--cache-index cache))
        (ctx (djot--cache-context cache))
        replacements failed)
    (while (and dirty (not failed))
      (pcase-let* ((slot (pop dirty))
                   (range (aref index slot))
                   (shift (cdr (djot--edit-locate index slot t)))
                   (`[,left ,right ,_ ,cell ,rule ,_] range)
                   (beg (+ left shift))
                   (raw-end (+ right shift))
                   (end (if (and (eq (car rule) 'paragraph)
                                 (< beg raw-end)
                                 (eq (char-before raw-end) ?\n))
                            (djot--edit-trim-tail cache range beg raw-end)
                          raw-end))
                   (events (djot--edit-reparse ctx beg end (car cell) rule)))
        (if events (push (cons range events) replacements) (setq failed t))))
    (unless failed
      (dolist (replacement replacements)
        (let ((range (car replacement)))
          (setcar (djot--range-cell range) (cdr replacement))
          (setf (djot--range-dirty range) nil)))
      (setf (djot--cache-dirty cache) nil)
      t)))

(defun djot--edit-refresh ()
  "Refresh dirty ranges, rebuilding when a dependency or boundary changed."
  (let ((cache (djot--edit-live-cache)))
    (cond
     ((not cache) (djot--edit-rebuild))
     ((not (eq (djot--cache-tick cache) (buffer-chars-modified-tick)))
      ;; A cross-range replacement still refers to the pre-edit indexes.
      (if (djot--cache-span cache)
          (djot--edit-commit-prose cache (djot--edit-try-span cache))
        (djot--edit-rebuild)))
     ((djot--cache-dirty cache)
      (unless (djot--edit-refresh-ranges cache)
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
                (vector (buffer-chars-modified-tick) nil nil 0)))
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
                    (let (result)
                      (dolist (events (djot--cache-groups cache) result)
                        (setq result (append events result)))))))))))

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
  (djot--edit-refresh)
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
  "Order containers before children with exactly the same source bounds."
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

(defun djot--source-index (beg end type)
  "Build (ROOT . DESCENDANTS) source tree for BEG..END of TYPE.
Uses native block offsets and lightweight slice maps through an explicit
`djot--observer' oclosure without modifying or propertizing any text."
  (let* ((src (buffer-substring-no-properties beg end))
         rows
         (on-block
          (lambda (kind b e body close)
            (let* ((start (djot--scan-hspace src b e))
                   (finish (djot--source-trim-end src start e)))
              (when (> finish start)
                (push (vector start finish kind
                              (and body (djot--source-trim-end src start body))
                              close nil)
                      rows)))))
         (on-inline
          (lambda (kind text smap b e from to)
            (when-let* ((start (and (< b e) (djot--slice-map-pos smap b)))
                        (finish (djot--slice-map-end smap text e))
                        (_ (< start finish)))
              (push (vector start finish kind
                            (and from (djot--slice-map-end smap text from))
                            (and to (djot--slice-map-pos smap to)) nil)
                    rows))))
         (obs (djot--make-observer on-block on-inline nil nil))
         (parser (djot--make-parser src nil obs))
         (ctx (djot--parser-ctx parser))
         (blocks (djot-parser--blocks parser))
         root)
    (djot--emit-ir-range blocks 0 (length blocks) ctx nil
                         (djot-parser--state parser))
    ;; Include unreferenced notes, without relying on rendered note order.
    (maphash (lambda (_ body)
               (when (> (length body) 0)
                 (djot--emit-ir-range body 0 (length body) ctx nil nil)))
             (djot--ctx-footnotes ctx))
    (setq rows (sort rows #'djot--source-before))
    (let ((scan rows))
      (while (and scan (not root))
        (let ((row (pop scan)))
          (when (eq type (djot--srow-type row)) (setq root row)))))
    (let ((rest (delq root rows)))
      (cons root (djot--source-fill (make-vector (length rest) nil) 0 rest)))))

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

(defun djot--source-data (beg end type key)
  "Read BEG..END of TYPE, caching by block identity when KEY is non-nil."
  (let* ((cache (and key djot--edit-cache))
         (paths (and cache (djot--cache-paths cache)))
         (data (and paths (gethash key paths))))
    (unless data
      (setq data (djot--source-index beg end type))
      (when cache
        (unless paths
          (setq paths (make-hash-table :test #'eq))
          (setf (djot--cache-paths cache) paths))
        (puthash key data paths)))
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
(BEG . END) pairs for the opening marker and closing suffix.  All ranges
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
  "Collect section headings from refreshed blocks in source order."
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
  "Mirror a parser definition write or note merge in LOCATIONS.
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
  (when-let* ((positions (gethash table locations)))
    (gethash key positions)))

(defun djot--navigation-target (ctx locations type text beg end from to)
  "Read a confirmed link in logical TEXT, without container prefixes.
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
  "Decode percent escapes in a local path or fragment as UTF-8."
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
               (locations (make-hash-table :test #'eq))
               ctx target
               (on-def
                (lambda (table key source offset)
                  (djot--navigation-record locations table key source offset)))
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
           (fragment (djot--navigation-lookup locations 'heading fragment))
           ((integerp target) target)
           ((or (null target) (string-empty-p target)) nil)
           ((string-prefix-p "#" target)
            (djot--navigation-lookup locations 'heading
                                     (djot--decode-link (substring target 1))))
           (t (substring-no-properties target))))))))

(provide 'djot-incremental)
;;; djot-incremental.el ends here
