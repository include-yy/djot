;;; djot-incremental.el --- Djot buffer snapshots -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Enable `djot-incremental-mode' in a source buffer and call
;; `djot-buffer-events' to obtain a read-only snapshot in document order.
;; The normal block reader establishes the boundaries.  Change hooks
;; record edits, and the next request reparses the affected paragraphs,
;; tables or fenced code bodies.  Structural and document-wide changes
;; rebuild the index with the same block reader.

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

(cl-defstruct (djot--saved-path (:type vector) (:constructor nil))
  "Evicted warm source-path cache entry [KEY DATA BLOCK DELTA]."
  key data block delta)

(cl-defstruct (djot--def-rec (:type vector) (:constructor nil))
  "Definition-item layout record [FIRST BODY END CELL]."
  first body end cell)

(cl-defstruct (djot--srow (:type vector) (:constructor nil))
  "Source-index tree row [BEG END TYPE OPEN-END CLOSE-BEG PARENT]."
  beg end type open-end close-beg parent)

(cl-defstruct (djot--lmap (:type vector) (:constructor nil))
  "Line-to-source offset mapping entry [OFFSET DELTA]."
  offset delta)

(cl-defstruct (djot--prose-parts (:type vector) (:constructor nil))
  "Reparsed prose replacement parts [GROUPS RANGES BLOCKS]."
  groups ranges blocks)

(defsubst djot--block-has-items-p (block)
  "Return non-nil when top-level BLOCK carries a per-item index."
  (> (length block) 4))

;; GROUPS holds event batches in reverse document order.  Both position
;; indexes are sorted vectors.  Each entry starts with [beg end shift],
;; where SHIFT applies to the right half of a binary search below it.
;; INDEX adds [group-cell rule dirty] for independently editable ranges.
;; BLOCKS adds [type] and optionally a block-relative list item index.
(defvar-local djot--edit-blocks nil)
(defvar-local djot--edit-paths nil)
(defvar-local djot--edit-groups nil)
(defvar-local djot--edit-index nil)
(defvar-local djot--edit-context nil)
(defvar-local djot--edit-tick nil)
(defvar-local djot--edit-result nil)
(defvar-local djot--edit-dirty nil)
(defvar-local djot--edit-pending nil)
;; [tick beg old-end delta] for an edit spanning several old ranges.
(defvar-local djot--edit-span nil)
(defvar-local djot--edit-owner nil)
(defvar-local djot--edit-lines-cache nil)

;;;; Deferred invalidation of source-based highlighting

;; A consumer starts tracking on its first read.  Keep this independent
;; of the dirty queue, which a preview or point query may drain first.
;; [tick beg end shift] uses post-edit coordinates.  SHIFT counts only
;; length changes not already applied to the old block index.
(defvar-local djot--edit-damage nil)

(defun djot--edit-note-change (beg end delta index slot)
  "Merge a change at BEG..END with length difference DELTA.
Include the shifted block or definition paragraph at SLOT in INDEX."
  (let ((state djot--edit-damage))
    (if (djot--damage-tick state)
        ;; No corresponding before-change notification.
        (setq djot--edit-damage nil)
      (when (and djot--edit-tick slot)
        (let ((entry (aref index slot))
              (offset (cdr (djot--edit-locate index slot t))))
          (setq beg (+ offset (djot--node-beg entry))
                end (+ offset (djot--node-end entry)))))
      (setf (djot--damage-tick state) (buffer-chars-modified-tick)
            (djot--damage-beg state) (min beg (or (djot--damage-beg state) beg))
            (djot--damage-end state)
            (max end (+ (or (djot--damage-end state) 0) delta)))
      (unless djot--edit-tick
        (setf (djot--damage-shift state)
              (+ (djot--damage-shift state) delta))))))

(defun djot--edit-provisional-damage (beg end)
  "Return a safe local repaint interval for BEG..END, or nil if uncertain.
Called after the change hook in the widened buffer.  Do not refresh or
consume damage here.  The next fontification checks the final extent."
  (when-let* ((state djot--edit-damage)
              (start (djot--damage-beg state))
              (slot (car djot--edit-dirty))
              (_ (and djot--edit-tick (not (cdr djot--edit-dirty))))
              (rule (djot--range-rule (aref djot--edit-index slot))))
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

(defun djot--edit-rebuilt-damage (new)
  "Exclude intact blocks outside the edits when replacing the index by NEW.
A changed fence can absorb following blocks or expose their former text.
Check both ends against the old index before discarding it."
  (when-let* ((state djot--edit-damage)
              (beg (djot--damage-beg state))
              (end (djot--damage-end state)))
    (when (and (eq (current-buffer) djot--edit-owner)
               (eq (djot--damage-tick state) (buffer-chars-modified-tick)))
      (let* ((old djot--edit-blocks)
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
  (setq djot--edit-damage nil djot--edit-blocks nil
        djot--edit-paths nil djot--edit-groups nil
        djot--edit-index nil djot--edit-context nil
        djot--edit-tick nil djot--edit-result nil djot--edit-dirty nil
        djot--edit-pending nil djot--edit-span nil djot--edit-owner nil
        djot--edit-lines-cache nil))

(defun djot--edit-paragraph-p (lines start end &optional offset)
  "Can LINES from START up to END be parsed as an isolated paragraph?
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

(defun djot--edit-line-for-pos (starts pos)
  "Return the 0-based line index in STARTS containing buffer position POS."
  (let ((lo 0) (hi (- (length starts) 2)))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi 1) 2)))
        (if (<= (aref starts mid) pos)
            (setq lo mid)
          (setq hi (1- mid)))))
    lo))

(defun djot--edit-range (ir lines starts first end cell link-count)
  "Index the block FIRST..END for IR node, whose events are in CELL.
LINES and STARTS map line indices to buffer positions.  LINK-COUNT is
the size of the reference namespace when this block began."
  (let* ((origin first)
         (kind (djot--ir-kind ir))
         (body-first (djot--edit-line-for-pos starts (1+ (djot--ir-beg ir))))
         (opener (caar cell))
         beg finish rule)
    (cond
     ((and (eq kind 'code)
           (djot--code-meta-closed-p (djot--ir-meta ir))
           (djot--ir-close-beg ir)
           (or (eq (car opener) 'raw-block) (eq (cadr opener) 'code-block)))
      (let ((closing-line
             (djot--edit-line-for-pos starts (1+ (djot--ir-close-beg ir)))))
        (when (< closing-line (length lines))
          (setq beg (aref starts (1+ body-first))
                finish (aref starts closing-line)
                rule (cons 'code (djot--code-fence-match
                                  (aref lines body-first)))))))
     ((and (eq kind 'table) (eq (car opener) 'start) (eq (cadr opener) 'table))
      (when (and (< body-first end)
                 (eq (djot--first-nonblank-char (aref lines body-first)) ?|))
        (setq beg (aref starts body-first)
              finish (aref starts end)
              rule (list 'table body-first end link-count))))
     ((and (eq kind 'paragraph) (eq (car opener) 'start)
           (eq (cadr opener) 'paragraph)
           (or (= origin 0) (djot--blank-line-p (aref lines (1- origin))))
           (or (= end (length lines)) (djot--blank-line-p (aref lines end)))
           (djot--edit-paragraph-p lines body-first end))
      (setq beg (aref starts body-first)
            finish (aref starts end)
            rule (cons (if (/= origin body-first) 'attributed 'paragraph)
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

(defun djot--edit-definition-ranges (record slot lines starts links)
  "Identify plain paragraphs in a definition body recorded by the parser.
Pair each blank-separated run with the next direct paragraph in the
actual event stream.  Reject the item on any mismatch or lazy line."
  (pcase-let* ((`[,_ ,i ,limit ,anchor] record)
               (events (cdr anchor))
               (ranges nil))
    (catch 'complex
      (while (< i limit)
        (let ((first i)
              (offset (djot--first-nonblank-pos (aref lines i))))
          (while (and (< i limit) (not (djot--blank-line-p (aref lines i))))
            (unless (djot--hspace-p (aref (aref lines i) 0))
              (throw 'complex nil))
            (setq i (1+ i)))
          (setq events (djot--edit-paragraph-end anchor))
          (unless events (throw 'complex nil))
          (when (and offset (djot--edit-paragraph-p lines first i offset))
            (let ((beg (+ (aref starts first) offset)) (end (aref starts i)))
              (when (eq (char-before end) ?\n) (setq end (1- end)))
              ;; Save the cells before and at the end of this paragraph.
              (push (vector beg end 0 (cons anchor events)
                            (list 'definition links slot) nil)
                    ranges))))
        (setq anchor events events (cdr events))
        (while (and (< i limit) (djot--blank-line-p (aref lines i)))
          (setq i (1+ i))))
      (and (equal (car events) '(end definition)) (nreverse ranges)))))

(defun djot--edit-definitions (records lines starts links groups ranges block)
  "Partition a top-level definition list before publishing its events.
Each record holds the item, body and end line numbers and the list cell
of the definition opener.  Use only unindented lists without attached
attributes.  Keep item coordinates relative to the public outer BLOCK."
  (let* ((base (aref starts (djot--def-rec-first (car records))))
         (slot 0) items parts)
    (when (= base (djot--block-beg block))
      (catch 'unsupported
        (dolist (record records)
          (let* ((first (djot--def-rec-first record))
                 (end (djot--def-rec-end record)) (i first))
            (unless (eq (aref (aref lines first) 0) ?:)
              (throw 'unsupported nil))
            ;; Two items may define the same note.  Reading each one on
            ;; its own would expose a body hidden by the full list.
            (while (< i end)
              (when (string-search "]:" (aref lines i))
                (throw 'unsupported nil))
              (setq i (1+ i)))
            (push (vector (- (aref starts first) base)
                          (- (aref starts end) base) 0 'list)
                  items)
            (dolist (range (djot--edit-definition-ranges
                            record slot lines starts links))
              (push range parts)))
          (setq slot (1+ slot)))
        (when parts
          (djot--edit-partition groups ranges parts items))))))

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

(defun djot--edit-container (lines starts first end links groups ranges block)
  "Pair explicit top-level list or quote lines with direct paragraphs.
Only accept unindented markers and a matching event stream.  Reject
lazy continuations, nested blocks and definitions before cutting any
groups.  Each list item can then be located independently."
  (let* ((anchor (car groups))
         (quote-p (eq (cadar anchor) 'blockquote))
         (kind (plist-get (nth 2 (car anchor)) :kind))
         (base (djot--block-beg block))
         (slot -1) item parts items)
    (while (and (< first end) (djot--blank-line-p (aref lines first)))
      (setq first (1+ first)))
    (when (and (< first end) (= base (aref starts first)))
      (catch 'unsupported
        (let ((i first) start offset marker)
          ;; At each boundary, finish the preceding paragraph and item
          ;; before taking the next marker.  The sentinel closes the last.
          (while (<= i end)
            (let* ((line (and (< i end) (aref lines i)))
                   (pos (and line (djot--first-nonblank-pos line)))
                   (new-item (and (not quote-p) (eq pos 0))))
              (when (and line (string-search "]:" line))
                (throw 'unsupported nil))
              (when (and quote-p line)
                (unless (or (equal line ">") (string-prefix-p "> " line))
                  (throw 'unsupported nil))
                (setq pos (string-match-p "[^ \t]" line 1)))
              (when (and start (or (not pos) new-item))
                (let ((last (djot--edit-paragraph-end anchor))
                      (limit (aref starts i)))
                  (unless last (throw 'unsupported nil))
                  (when (eq (char-before limit) ?\n)
                    (setq limit (1- limit)))
                  (let* ((single (and marker (= i (1+ start))
                                      (equal (cadr last) '(end list-item))))
                         (rule (if quote-p (list 'quote links)
                                 (list 'item links slot marker single))))
                    (push (vector (+ (aref starts start) offset) limit 0
                                  (cons anchor last) rule nil)
                          parts))
                  (when item
                    (setf (djot--block-end item) (- (aref starts i) base)))
                  (setq anchor last start nil marker nil)))
              (when (and item (or new-item (not line)))
                (unless (equal (cadr anchor) '(end list-item))
                  (throw 'unsupported nil))
                (push item items)
                (setq anchor (cdr anchor) item nil))
              (when new-item
                (let ((lm (djot--list-marker-match line)))
                  (unless (and lm (eq (djot--lm-kind lm) kind)
                               (eq (car (cadr anchor)) 'start)
                               (eq (cadr (cadr anchor)) 'list-item))
                    (throw 'unsupported nil))
                  (setq marker (djot--lm-body-start lm)
                        pos (string-match-p "[^ \t]" line marker)
                        anchor (cdr anchor) slot (1+ slot)
                        item (vector (- (aref starts i) base) nil 0 'list))
                  (unless pos (throw 'unsupported nil))))
              (when (and pos (not start))
                (unless (and (or item quote-p)
                             (not (aref djot--subblock-starter-table
                                        (aref line pos))))
                  (throw 'unsupported nil))
                (setq start i offset pos)))
            (setq i (1+ i))))
        (when (and parts (null (cddr anchor))
                   (equal (cadr anchor)
                          (if quote-p '(end blockquote) '(end list))))
          (djot--edit-partition groups ranges parts items))))))

(defun djot--edit-lines (beg end &optional purpose)
  "Read BEG..END as physical lines, with the rules of `djot--split-lines'.
Keep each slice as two buffer positions until it needs its own string.
For PURPOSE `source', tag positions relative to BEG.  For `paragraph'
and `quote', skip continuation indentation and verified quote prefixes.
Leave the first line intact to detect changed indentation."
  (if (= beg end) (vector "")
    (save-excursion
      (goto-char beg)
      (let (lines)
        (while (< (point) end)
          (when (and lines (memq purpose '(paragraph quote)))
            (when (eq purpose 'quote) (forward-char 2))
            (skip-chars-forward " \t" end))
          (let ((start (point)))
            (skip-chars-forward "^\n" end)
            (let* ((stop (if (and (< (point) end) (> (point) start)
                                  (eq (char-before) ?\r))
                             (1- (point)) (point)))
                   (text (if (= start stop) ""
                           (buffer-substring-no-properties start stop))))
              (when (eq purpose 'source)
                (djot--source-tag text (- start beg)))
              (push text lines)))
          (when (< (point) end) (forward-char)))
        (vconcat (nreverse lines))))))

(defun djot--edit-parser (beg end &optional tag)
  "Build a parser for BEG..END, optionally marking source slices with TAG."
  (let ((text (buffer-substring-no-properties beg end)))
    (when tag (djot--source-tag text))
    (djot--make-parser text)))

(defun djot--edit-rebuild ()
  "Build events, editable ranges and top-level blocks in the same pass.
Only this pass has the original batch boundaries and definition records.
Nested source positions remain lazy."
  (let* ((src (buffer-substring-no-properties (point-min) (point-max)))
         (parser (djot--make-parser src))
         (pstate (djot-parser--state parser))
         (ctx (djot--parser-ctx parser))
         (ir-blocks (djot-parser--blocks parser))
         (ir-count (length ir-blocks))
         (lines (djot--split-lines src))
         (count (length lines))
         (starts (make-vector (1+ count) (point-max)))
         records groups ranges blocks
         (djot--definition-item-function
          (lambda (item-beg body-beg body-end cell)
            (let* ((first (djot--edit-line-for-pos starts (1+ item-beg)))
                   (body (if (< body-beg body-end)
                             (djot--edit-line-for-pos starts (1+ body-beg))
                           (1+ (djot--edit-line-for-pos
                                starts (1+ (max item-beg (1- body-end)))))))
                   (end (1+ (djot--edit-line-for-pos
                             starts (1+ (max item-beg (1- body-end)))))))
              (push (vector first body end cell) records))))
         (cursor 0))
    (save-excursion
      (goto-char (point-min))
      (dotimes (i count)
        (aset starts i (point))
        (search-forward "\n" nil 'move)))
    (while (< cursor ir-count)
      (let* ((ir (aref ir-blocks cursor))
             (next (djot--ir-next-top ir-blocks cursor))
             (abeg (or (djot--ir-attr-beg ir) (djot--ir-beg ir)))
             (iend (djot--ir-end ir))
             (first (djot--edit-line-for-pos starts (1+ abeg)))
             (end (1+ (djot--edit-line-for-pos
                       starts (1+ (max abeg (1- iend))))))
             (type (djot--edit-ir-block-type ir))
             (link-count (hash-table-count (djot--ctx-links ctx))))
        (setq records nil)
        (push (vector (aref starts first) (aref starts end) 0 type) blocks)
        (let ((ev (nreverse (djot--emit-ir-range
                             ir-blocks cursor next ctx nil pstate))))
          (when ev
            (setf (djot--pstate-events pstate) ev)
            (push (djot--edit-take-events parser) groups)
            (let* ((opener (caar groups))
                   (parts
                    (cond
                     ((and records (eq (cadr opener) 'list)
                           (eq (plist-get (nth 2 opener) :kind) 'definition)
                           (not (plist-get (nth 2 opener) :attrs)))
                      (djot--edit-definitions
                       (nreverse records) lines starts link-count
                       groups ranges (car blocks)))
                     ((and (eq (car opener) 'start)
                           (or (equal opener '(start blockquote nil))
                               (and (eq (cadr opener) 'list)
                                    (memq (plist-get (nth 2 opener) :kind)
                                          '(bullet ordered task))
                                    (not (plist-get (nth 2 opener) :attrs)))))
                      (djot--edit-container
                       lines starts first end
                       link-count groups ranges (car blocks))))))
              (if parts
                  (progn
                    (setq groups (car parts) ranges (cadr parts))
                    (when (nth 2 parts)
                      (setcar blocks (vconcat (car blocks)
                                              (list (nth 2 parts))))))
                (when-let* ((range (djot--edit-range
                                    ir lines starts first end
                                    groups link-count)))
                  (push range ranges))))))
        (setq cursor next)))
    (setf (djot--pstate-cursor pstate) ir-count)
    ;; Closing sections and footnote bodies come from the normal pull
    ;; reader.  A footnote may itself enqueue another referenced note.
    (while (progn (djot--parser-refill pstate) (djot--pstate-events pstate))
      (push (djot--edit-take-events parser) groups))
    (let* ((new (vconcat (nreverse blocks)))
           (damage (djot--edit-rebuilt-damage new)))
      (djot--edit-clear)
      (setq djot--edit-owner (current-buffer)
            djot--edit-blocks new djot--edit-damage damage
            djot--edit-groups groups
            djot--edit-index (vconcat (nreverse ranges))
            djot--edit-context ctx
            djot--edit-lines-cache lines
            djot--edit-tick (buffer-chars-modified-tick)))))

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

(defun djot--edit-paragraph-tail (beg end)
  "Find a plain paragraph whose following LFs can absorb BEG..END.
Only borrow the separator up to END.  The untouched suffix must start
with a blank line after the edited text, or end after at most one LF."
  (when (and (not (buffer-narrowed-p))
             (or (= end (point-max))
                 (and (eq (char-after end) ?\n)
                      (or (= (1+ end) (point-max))
                          (eq (char-after (1+ end)) ?\n)))))
    (let* ((index djot--edit-index)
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
                  (block (djot--edit-containing djot--edit-blocks tail tail)))
        (list slot block beg (- end beg) (buffer-size) (- end tail))))))

(defun djot--edit-before (beg end)
  "Remember the pre-edit slots containing BEG..END."
  (setq djot--edit-pending nil)
  ;; Deletion followed by insertion (including undo) can be reported
  ;; separately.  Coalesce only changes inside the new replacement.
  (when djot--edit-span
    (pcase-let ((`[,tick ,start ,limit ,delta] djot--edit-span))
      (if (and (eq djot--edit-owner (current-buffer))
               (eq tick (buffer-chars-modified-tick))
               (<= start beg end (+ limit delta)))
          (setq djot--edit-pending (list nil nil beg (- end beg)
                                         (buffer-size)))
        (setq djot--edit-span nil))))
  (when djot--edit-damage
    (if (and (eq djot--edit-owner (current-buffer))
             (eq (djot--damage-tick djot--edit-damage)
                 (buffer-chars-modified-tick)))
        (setf (djot--damage-tick djot--edit-damage) nil)
      (setq djot--edit-damage nil)))
  (when (and (eq djot--edit-owner (current-buffer))
             (eq djot--edit-tick (buffer-chars-modified-tick)))
    (when-let* ((slot (djot--edit-containing djot--edit-index beg end))
                (block (djot--edit-containing djot--edit-blocks beg end))
                (rule (djot--range-rule (aref djot--edit-index slot))))
      (when (or (not (memq (car rule) '(definition item quote)))
                (djot--edit-body-safe-p beg end rule))
        (setq djot--edit-pending
              (list slot block beg (- end beg) (buffer-size)))))
    (unless (or djot--edit-pending djot--edit-dirty)
      (setq djot--edit-pending
            (or (djot--edit-paragraph-tail beg end)
                (list nil nil beg (- end beg) (buffer-size)))))))

(defun djot--edit-invalidate-path (range block key delta)
  "Evict KEY, retaining one warm paragraph's index until refresh.
The dirty slot is normally t.  A vector holds the displaced index and
the total length change within this paragraph of BLOCK.  An edit in a
different range makes the saved coordinates ineligible for reuse."
  (let ((data (gethash key djot--edit-paths))
        (dirty (djot--range-dirty range)))
    (remhash key djot--edit-paths)
    (cond
     ((vectorp dirty)
      (setf (djot--saved-path-delta dirty)
            (+ delta (djot--saved-path-delta dirty))))
     ((and (not (cdr djot--edit-dirty)) (car data)
           (memq (car (djot--range-rule range))
                 '(paragraph definition item quote)))
      (setf (djot--range-dirty range) (vector key data block delta))))))

(defun djot--edit-after (beg end old-length)
  "Update both position indexes for a replacement of OLD-LENGTH at BEG..END."
  (pcase-let* ((`(,slot ,block ,old-beg ,size ,total ,extra) djot--edit-pending)
               (delta (- end beg old-length))
               (tick (buffer-chars-modified-tick))
               (matched
                (and old-beg (= (buffer-size) (+ total delta))
                     (or (zerop delta) (not (eq tick djot--edit-tick)))
                     (or (and (= beg old-beg) (= old-length size))
                         ;; Case conversion can omit unchanged edges.
                         ;; Compare both spans in pre-edit coordinates.
                         ;; Spans and borrowed LFs need exact boundaries.
                         (and slot (not extra) (not (eq tick djot--edit-tick))
                              (<= old-beg beg end) (>= old-length 0)
                              (<= (+ beg old-length) (+ old-beg size))))))
               (range (and slot (aref djot--edit-index slot)))
               (rule (and range (djot--range-rule range)))
               (body (memq (car rule) '(definition item quote)))
               (item (and body (nth 2 rule))))
    (setq djot--edit-pending nil)
    (cond
     ;; A paired property change (e.g., before undoing a yank) leaves
     ;; the previous text snapshot and any queued edits intact.
     ((and matched (zerop delta) (eq tick djot--edit-tick))
      (when djot--edit-damage
        (setf (djot--damage-tick djot--edit-damage) tick)))
     ((not (and matched slot
                (or (not body)
                    (djot--edit-body-safe-p
                     old-beg (+ old-beg size delta) rule))))
      (setq djot--edit-span
            (when (and matched (not slot))
              (if djot--edit-span
                  (vector tick (djot--span-beg djot--edit-span)
                          (djot--span-end djot--edit-span)
                          (+ delta (djot--span-delta djot--edit-span)))
                (vector tick beg (+ beg old-length) delta))))
      (setq djot--edit-tick nil djot--edit-result nil)
      (when djot--edit-damage
        ;; A contradictory pair cannot bound the affected text either.
        (if (and old-beg (not matched))
            (setq djot--edit-damage nil)
          (djot--edit-note-change beg end delta nil nil))))
     (t
      (setq djot--edit-result nil)
      (unless (djot--range-dirty range)
        (setf (djot--range-dirty range) t)
        (push slot djot--edit-dirty))
      (let* ((key (aref djot--edit-blocks block))
             (items (and item (djot--block-items key))))
        ;; Include the borrowed LFs in this read, not in the suffix shift.
        ;; The block already owned one LF, unlike the editable range.
        (when extra
          (setf (djot--range-end range) (+ (djot--range-end range) extra)
                (djot--block-end key)
                (+ (djot--block-end key) extra
                   (if (= end (point-max)) -1 0))))
        (when djot--edit-paths
          (djot--edit-invalidate-path
           range block (if items (aref items item) key) delta))
        (when (and items (not (zerop delta)))
          (djot--edit-shift items item delta)))
      (unless (zerop delta)
        (djot--edit-shift djot--edit-index slot delta)
        (djot--edit-shift djot--edit-blocks block delta))
      (setq djot--edit-tick tick)
      (when djot--edit-damage
        ;; Inline markers can span a paragraph but not its separator.
        (if body
            (djot--edit-note-change beg end delta djot--edit-index slot)
          (djot--edit-note-change beg end delta djot--edit-blocks block)))))))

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

(defun djot--edit-links-safe-p (lines link-count)
  "Can LINES use the final link table given LINK-COUNT at block entry?"
  ;; Later headings can add plain-text aliases.  The namespace only grows.
  (or (= link-count (hash-table-count (djot--ctx-links djot--edit-context)))
      (let ((i 0))
        (while (and (< i (length lines))
                    (not (string-search "][" (aref lines i))))
          (setq i (1+ i)))
        (= i (length lines)))))

(defun djot--edit-paragraph (beg end link-count &optional kind)
  "Reparse BEG..END if it can reuse its original LINK-COUNT.
KIND selects explicit quote prefixes or single-line item trimming."
  (let* ((limit (if (eq (char-after end) ?\n) (1+ end) end))
         (lines (djot--edit-lines beg limit (if (eq kind 'quote)
                                               'quote 'paragraph))))
    (when (and (djot--edit-paragraph-p lines 0 (length lines))
               (djot--edit-links-safe-p lines link-count))
      (let ((partial (not (eq (char-before limit) ?\n))) parts)
        ;; A direct one-line item keeps only the first escaped space
        ;; at EOF.  Possible ordered markers use the child block reader.
        (when (and partial (eq kind 'single)
                   (not (djot--list-plausible-p (aref lines 0) 0 t)))
          (aset lines 0 (djot--paragraph-last-line (aref lines 0) t t)))
        (dotimes (i (length lines))
          (push (aref lines i) parts))
        (nreverse
         (djot--push-paragraph parts nil djot--edit-context nil partial))))))

(defun djot--edit-table-row-p (before after)
  "Can BEFORE become AFTER without changing the layout of a table row?
Use the normal reader to distinguish cell boundaries from literal pipes."
  (let ((a (djot--table-row before)) (b (djot--table-row after)))
    (and (eq (car a) 'row) (eq (car b) 'row)
         (= (length a) (length b))
         (= (djot--first-nonblank-pos before)
            (djot--first-nonblank-pos after)))))

(defun djot--edit-table-lines-p (lines first limit)
  "Check LINES against the original table at FIRST..LIMIT.
Only data or header rows may change.  Keep indentation, row and cell
counts, alignment separators and any caption material intact."
  (let ((old djot--edit-lines-cache)
        (i 0) (rows t) (ok (= (length lines) (- limit first))))
    (while (and ok (< i (length lines)))
      (let ((before (aref old (+ first i))) (after (aref lines i)))
        ;; A caption continuation can itself look like a table row.
        (unless (eq (djot--first-nonblank-char before) ?|) (setq rows nil))
        (unless (equal before after)
          (setq ok (and rows (djot--edit-table-row-p before after)))))
      (setq i (1+ i)))
    ok))

(defun djot--edit-table (beg end attrs rule)
  "Read a complete table at BEG..END with unchanged ATTRS and bounds in RULE."
  (pcase-let* ((`(table ,first ,limit ,link-count) rule)
               (stop (if (eq (char-after end) ?\n) (1+ end) end))
               (lines (djot--edit-lines beg stop)))
    (when (and (djot--edit-links-safe-p lines link-count)
               (djot--edit-table-lines-p lines first limit))
      (let* ((text (buffer-substring-no-properties beg stop))
             (parsed (djot--block-parse text))
             (blocks (car parsed))
             (tctx (cdr parsed)))
        (when (and (= (length blocks) 1)
                   (eq (djot--ir-kind (aref blocks 0)) 'table))
          (let ((ir (aref blocks 0)))
            (setf (djot--ir-attrs ir) attrs
                  (djot--ctx-links tctx) (djot--ctx-links djot--edit-context)
                  (djot--ctx-footnotes tctx)
                  (djot--ctx-footnotes djot--edit-context)
                  (djot--ctx-used-ids tctx)
                  (djot--ctx-used-ids djot--edit-context))
            (nreverse (djot--emit-table-ir text ir tctx nil))))))))

(defun djot--edit-code (beg end fence attrs)
  "Reparse BEG..END with ATTRS while the original FENCE still closes it."
  (when (or (= beg end) (eq (char-before end) ?\n))
    (let* ((lines (if (= beg end) [] (djot--edit-lines beg end)))
           (n (length lines)) (i 0))
      (while (and (< i n)
                  (not (djot--code-fence-close-p
                        (aref lines i) (car fence) (cadr fence))))
        (setq i (1+ i)))
      (when (= i n)
        (nreverse
         (djot--push-code-block
          lines 0 n (nth 3 fence) (nth 2 fence) attrs nil))))))

(defun djot--edit-reparse (beg end old rule)
  "Return new events for BEG..END under RULE if note order matches OLD."
  (let ((events
         (pcase (car rule)
           ('paragraph (djot--edit-paragraph beg end (cdr rule)))
           ('attributed
            (when-let* ((new (djot--edit-paragraph beg end (cdr rule))))
              (setcar new (car old))
              new))
           ('definition (djot--edit-paragraph beg end (nth 1 rule)))
           ('item (djot--edit-paragraph beg end (nth 1 rule)
                                        (and (nth 4 rule) 'single)))
           ('quote (djot--edit-paragraph beg end (nth 1 rule) 'quote))
           ('table (djot--edit-table beg end (nth 2 (car old)) rule))
           ('code (djot--edit-code
                   beg end (cdr rule)
                   (and (eq (caar old) 'start)
                        (plist-get (nth 2 (car old)) :attrs)))))))
    (when (and events (equal (djot--edit-note-order old)
                             (djot--edit-note-order events)))
      events)))

(defun djot--edit-reuse-p (saved request beg end)
  "Can REQUEST use SAVED while reading the dirty paragraph BEG..END?
Do not combine coordinates from different dirty ranges.  Leave bare
CRs, CRLF and a newly inserted final LF to the tagged line reader."
  (and (vectorp saved) (not (cdr djot--edit-dirty))
       (or (eq request 'paint) (and request (<= beg request end)))
       (not (eq (char-before end) ?\n))
       (not (save-excursion (goto-char beg) (search-forward "\r" end t)))))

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

(defun djot--edit-prose-block (beg limit count)
  "Find exactly COUNT consecutive top-level paragraphs covering BEG..LIMIT."
  (when-let* ((hit (djot--edit-locate djot--edit-blocks (1+ beg)))
              (slot (car hit))
              (first (aref djot--edit-blocks slot))
              (last (djot--edit-locate djot--edit-blocks (+ slot count -1) t))
              (final (aref djot--edit-blocks (car last))))
    (and (eq (djot--block-type first) 'paragraph)
         (eq (djot--block-type final) 'paragraph)
         (= beg (+ (cdr hit) (djot--block-beg first)))
         (= limit (+ (cdr last) (djot--block-end final)))
         slot)))

(defun djot--edit-prose-compatible-p (slot last block)
  "Check every old range from SLOT through LAST against BLOCK and its peers.
Each must own one top-level paragraph with the same link context.
Private event cells run backwards and must form one continuous chain."
  (let ((rule (djot--range-rule (aref djot--edit-index slot)))
        (valid t) previous)
    (while (and valid (<= slot last))
      (let* ((range (aref djot--edit-index slot))
             (cell (djot--range-cell range)))
        (setq valid
              (and (eq (djot--block-type (aref djot--edit-blocks block))
                       'paragraph)
                   (equal rule (djot--range-rule range))
                   (or (not previous) (eq (cdr cell) previous)))
              previous cell
              slot (1+ slot)
              block (1+ block))))
    valid))

(defun djot--edit-read-prose (beg limit rule head tail)
  "Read ordinary paragraphs in BEG..LIMIT and prepare their private groups.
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
                 (events (djot--edit-paragraph start end (cdr rule))))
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

(defun djot--edit-prepare-prose (slot last delta)
  "Replace SLOT through LAST with independently checked ordinary paragraphs.
DELTA is the length change not already applied to the indexes.
Only `djot--edit-commit-prose' may install the returned values."
  (when-let* ((left (aref djot--edit-index slot))
              (right (aref djot--edit-index last))
              (rule (djot--range-rule left))
              (_ (eq (car rule) 'paragraph))
              (count (1+ (- last slot)))
              (beg (+ (djot--range-beg left)
                      (cdr (djot--edit-locate djot--edit-index slot t))))
              (end (+ (djot--range-end right) delta
                      (cdr (djot--edit-locate djot--edit-index last t))))
              ;; Only an edit reaching EOF can consume the final LF.
              ;; Elsewhere the suffix starts beyond an untouched LF.
              (limit (cond ((>= end (1- (point-max))) (point-max))
                           ((eq (char-after end) ?\n) (1+ end))))
              (block (djot--edit-prose-block beg (- limit delta) count))
              (_ (djot--edit-prose-compatible-p slot last block))
              (head (djot--range-cell right))
              (parts (djot--edit-read-prose
                      beg limit rule head (cdr (djot--range-cell left)))))
    (let ((groups (djot--prose-parts-groups parts))
          (ranges (djot--prose-parts-ranges parts))
          (blocks (djot--prose-parts-blocks parts))
          (paths djot--edit-paths) patch)
      (if (= count (length ranges))
          (progn
            (djot--edit-localize djot--edit-index slot ranges)
            (djot--edit-localize djot--edit-blocks block blocks)
            (setq patch (vector slot block delta ranges blocks)
                  ranges djot--edit-index blocks djot--edit-blocks))
        (when paths (setq paths (copy-hash-table paths)))
        (setq ranges (djot--edit-resize djot--edit-index slot count
                                        ranges delta)
              blocks (djot--edit-resize djot--edit-blocks block count
                                        blocks delta paths)))
      (vector head (car groups) (cdr groups)
              ranges blocks paths beg limit patch))))

(defun djot--edit-commit-prose (change)
  "Publish CHANGE in one step, or rebuild if preparation failed."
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
      (setq djot--edit-index ranges djot--edit-blocks blocks
            djot--edit-paths paths djot--edit-dirty nil djot--edit-span nil
            djot--edit-tick (buffer-chars-modified-tick))
      (when-let* ((state djot--edit-damage) (start (djot--damage-beg state)))
        (setf (djot--damage-beg state) (min start beg)
              (djot--damage-end state) (max (djot--damage-end state) limit)
              (djot--damage-shift state) 0)))))

(defun djot--edit-remove-prose (slot last delta)
  "Include one adjacent paragraph when SLOT through LAST disappear.
Keep a surviving group to attach to the unchanged suffix.  If the
neighbors could interact across the deletion, rebuild instead."
  (or (and (> slot 0)
           (djot--edit-prepare-prose (1- slot) last delta))
      (and (< (1+ last) (length djot--edit-index))
           (djot--edit-prepare-prose slot (1+ last) delta))))

(defun djot--edit-try-repartition ()
  "Repartition one dirty paragraph after normal reparse failed.
The change hook has already shifted both indexes."
  (when-let* ((slot (car djot--edit-dirty))
              (_ (not (cdr djot--edit-dirty)))
              (range (aref djot--edit-index slot))
              (_ (eq (car (djot--range-rule range)) 'paragraph)))
    (if (= (djot--range-beg range) (djot--range-end range))
        (djot--edit-remove-prose slot slot 0)
      (djot--edit-prepare-prose slot slot 0))))

(defun djot--edit-try-span ()
  "Locate a replacement in the original indexes before shifting the suffix.
An edit starting on a separator needs the paragraph to its left too."
  (pcase-let ((`[,tick ,beg ,end ,delta] djot--edit-span))
    (when-let* ((_ (eq tick (buffer-chars-modified-tick)))
                (first (djot--edit-locate djot--edit-index beg))
                (final (or (djot--edit-locate djot--edit-index end)
                           (and (= (+ end delta) (point-max))
                                (djot--edit-locate djot--edit-index (1- end)))))
                (last (car final))
                (right-end (+ (cdr final)
                              (djot--range-end (aref djot--edit-index last))))
                (left (aref djot--edit-index (car first)))
                (slot (if (< beg (+ (cdr first) (djot--range-beg left)))
                          (1- (car first)) (car first)))
                (_ (and (>= slot 0) (or (< slot last) (> end right-end)))))
      (if (and (= (+ end delta) beg)
               (= beg (+ (cdr first) (djot--range-beg left)))
               (>= end right-end))
          (djot--edit-remove-prose slot last delta)
        (djot--edit-prepare-prose slot last delta)))))

(defun djot--edit-trim-tail (range beg end)
  "Exclude trailing LFs from a dirty paragraph before reading it.
The block owns the first LF.  Both indexes already account for the
total edit length, so their deferred suffix shifts stay unchanged."
  (save-excursion
    (goto-char end)
    (skip-chars-backward "\n" beg)
    (let* ((cut (point))
           (slot (djot--edit-containing djot--edit-blocks beg end))
           (block (aref djot--edit-blocks slot))
           (limit (if (eq (char-after end) ?\n) (1+ end) end))
           (inhibit-quit t))
      (setf (djot--range-end range) (+ (djot--range-end range) (- cut end))
            (djot--block-end block)
            (+ (djot--block-end block) (- (1+ cut) limit)))
      cut)))

(defun djot--edit-refresh-ranges (request)
  "Refresh existing ranges for REQUEST if every replacement succeeds.
Return nil on failure, leaving the event groups and dirty queue intact."
  (let ((dirty djot--edit-dirty) replacements failed)
    (while (and dirty (not failed))
      (pcase-let* ((slot (pop dirty))
                   (range (aref djot--edit-index slot))
                   (shift (cdr (djot--edit-locate djot--edit-index slot t)))
                   (`[,left ,right ,_ ,cell ,rule ,saved] range)
                   (beg (+ left shift))
                   (raw-end (+ right shift))
                   (end (if (and (eq (car rule) 'paragraph)
                                 (< beg raw-end)
                                 (eq (char-before raw-end) ?\n))
                            (djot--edit-trim-tail range beg raw-end)
                          raw-end))
                   (events
                    (if (djot--edit-reuse-p saved request beg end)
                        (progn
                          ;; Transfer sole ownership before any mutation.
                          ;; A quit leaves no stale index for a retry.
                          (setf (djot--range-dirty range) t)
                          (djot--edit-with-path beg end (car cell) rule saved))
                      (djot--edit-reparse beg end (car cell) rule))))
        (if events (push (cons range events) replacements) (setq failed t))))
    (unless failed
      (dolist (replacement replacements)
        (let ((range (car replacement)))
          (setcar (djot--range-cell range) (cdr replacement))
          (setf (djot--range-dirty range) nil)))
      (setq djot--edit-dirty nil)
      t)))

(defun djot--edit-refresh (&optional request)
  "Refresh dirty ranges, rebuilding when a dependency or boundary changed.
REQUEST is `paint' for highlighting, a position for a path, or nil."
  (cond
   ((not (eq djot--edit-owner (current-buffer))) (djot--edit-rebuild))
   ((not (eq djot--edit-tick (buffer-chars-modified-tick)))
    ;; A cross-range replacement still refers to the pre-edit indexes.
    (if djot--edit-span
        (djot--edit-commit-prose (djot--edit-try-span))
      (djot--edit-rebuild)))
   (djot--edit-dirty
    (unless (djot--edit-refresh-ranges request)
      (djot--edit-commit-prose (djot--edit-try-repartition))))))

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
        (djot--edit-refresh 'paint))
      (let ((state djot--edit-damage))
        (unless state
          (setq djot--edit-damage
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
        (or djot--edit-result
            (setq djot--edit-result
                  (let (result)
                    (dolist (events djot--edit-groups result)
                      (setq result (append events result))))))))))

(defun djot--block-lookup (pos offset &optional with-path)
  "Look up POS, adding OFFSET to reported positions.
WITH-PATH requests a cached source path in the current full buffer."
  ;; Block intervals exclude their ends, even when the next block starts
  ;; exactly there.  Editing instead includes an insertion at either edge.
  (when-let* ((hit (djot--edit-locate djot--edit-blocks (1+ pos)))
              (block (aref djot--edit-blocks (car hit)))
              (beg (+ (cdr hit) (djot--block-beg block))))
    (when (<= beg pos)
      (let ((bounds (list :type (djot--block-type block) :beg (+ beg offset)
                          :end (+ (djot--block-end block) (cdr hit) offset))))
        (if with-path (djot--source-query bounds block) bounds)))))

(defun djot--cached-block (&optional with-path)
  "Refresh the full buffer and look up point, optionally WITH-PATH."
  (djot--edit-refresh (and with-path (point)))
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

;;;; Source paths within one top-level block

;; Rows are [beg end type open-end close-beg parent-slot].  All positions
;; are character offsets relative to the block, never buffer markers.
(defvar djot--source-rows nil)

(defun djot--source-tag (text &optional offset)
  "Tag the right edge of each line or table slice in private TEXT.
OFFSET is the original start of TEXT relative to its block.
Removing container prefixes preserves the last nonblank character.
Store its exclusive end so ordinary spaces need no property boundaries.
Pipes and backslashes split runs where the table reader may splice text."
  (let ((i 0))
    (while (string-match "[^\r\n|\\\\]+\\|[|\\\\]" text i)
      (setq i (match-end 0))
      (let ((beg (match-beginning 0)) (end i))
        (while (and (> end beg) (djot--hspace-p (aref text (1- end))))
          (setq end (1- end)))
        (when (> end beg)
          (put-text-property beg end 'djot--origin (+ (or offset 0) end)
                             text)))))
  text)

(defun djot--source-pos (text pos)
  "Map a nonblank character at POS in a reader slice TEXT to its source."
  (when-let* ((end (get-text-property pos 'djot--origin text)))
    (let ((local-end (next-single-property-change
                      pos 'djot--origin text (length text))))
      (+ pos (- end local-end)))))

(defun djot--source-end (text end)
  "Map the boundary after the last source token before END in TEXT."
  (while (and (> end 0)
              (or (djot--hspace-p (aref text (1- end)))
                  (not (get-text-property (1- end) 'djot--origin text))))
    (setq end (1- end)))
  (and (> end 0) (1+ (djot--source-pos text (1- end)))))

(defun djot--source-add-inline (type text beg end from to)
  "Collect TYPE from TEXT with outer BEG..END and inner FROM..TO."
  (when-let* ((start (and (< beg end) (djot--source-pos text beg)))
              (finish (djot--source-end text end)))
    (push (vector start finish type
                  (and from (djot--source-end text from))
                  (and to (djot--source-pos text to)) nil)
          djot--source-rows)))

(defvar djot--source-src nil
  "Source string active during `djot--source-index' block collection.")

(defun djot--source-trim-end (src beg end)
  "Trim trailing ASCII whitespace in SRC[BEG..END) and return exclusive end."
  (while (and (> end beg) (djot--ws-char-p (aref src (1- end))))
    (setq end (1- end)))
  end)

(defun djot--source-add-block (type beg end body close)
  "Collect TYPE spanning BEG..END with optional BODY and CLOSE offsets."
  (let* ((src djot--source-src)
         (start (and src (djot--scan-hspace src beg end)))
         (finish (and start (djot--source-trim-end src start end))))
    (when (and finish (> finish start))
      (push (vector start finish type
                    (and body (djot--source-trim-end src start body))
                    close nil)
            djot--source-rows))))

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

(defun djot--source-index (parser type)
  "Read a tagged block of TYPE from PARSER, returning (ROOT . DESCENDANTS).
ROOT retains its marker positions.  Its full extent, including attached
attributes and the final newline, comes from the top-level block index."
  (let* ((ctx (djot--parser-ctx parser))
         (blocks (djot-parser--blocks parser))
         (djot--source-src (djot--ctx-src ctx))
         ;; Record only after prescan to avoid duplicate heading labels.
         (djot--source-inline-function #'djot--source-add-inline)
         (djot--source-block-function #'djot--source-add-block)
         djot--source-rows root)
    (djot--emit-ir-range blocks 0 (length blocks) ctx nil
                         (djot-parser--state parser))
    ;; Include unreferenced notes, without relying on rendered note order.
    (maphash (lambda (_ body)
               (when (> (length body) 0)
                 (djot--emit-ir-range body 0 (length body) ctx nil nil)))
             (djot--ctx-footnotes ctx))
    (setq djot--source-rows (sort djot--source-rows #'djot--source-before))
    (let ((rows djot--source-rows))
      (while (and rows (not root))
        (let ((row (pop rows)))
          (when (eq type (djot--srow-type row)) (setq root row)))))
    (let ((rows (delq root djot--source-rows)))
      (cons root (djot--source-fill (make-vector (length rows) nil) 0 rows)))))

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

;;;; Updating a warm source index with the paragraph's event read

(defun djot--source-line-map (text beg end base quote-p)
  "Map offsets in joined paragraph TEXT to buffer positions minus BASE.
The reader can skip plain lines before the first markup and retain a
leading newline.  Align from the final physical line at END.  Keep
all source information separate from the strings in published events."
  (save-excursion
    (goto-char end)
    (let ((starts '(0)) (i 0) map)
      (while (setq i (string-search "\n" text i))
        (push (setq i (1+ i)) starts))
      (beginning-of-line)
      (dolist (offset starts)
        (cond ((< (point) beg) (goto-char beg))
              (quote-p (forward-char 2)))
        (skip-chars-forward " \t")
        (push (vector offset (- (point) base offset)) map)
        (forward-line -1))
      (vconcat map))))

(defun djot--source-offset (lines pos)
  "Translate POS with a paragraph's LINES, preserving absent markers."
  (when pos
    (+ pos (djot--lmap-delta (aref lines (1- (djot--source-next lines pos)))))))

(defun djot--source-move-tail (index tail delta shift)
  "Move private rows from TAIL by DELTA characters and SHIFT slots.
Only parents in the suffix changed slots.  Earlier ancestors enclosing
both the edited paragraph and later paragraphs keep their numbers."
  (unless (and (zerop delta) (zerop shift))
    (let ((i (+ tail shift)))
      (while (< i (length index))
        (let* ((row (aref index i)) (parent (djot--srow-parent row)))
          (unless (zerop delta)
            (dolist (k '(0 1 3 4))
              (when (aref row k) (aset row k (+ delta (aref row k))))))
          (when (and parent (>= parent tail))
            (setf (djot--srow-parent row) (+ parent shift))))
        (setq i (1+ i))))))

(defun djot--source-splice (data start finish delta rows)
  "Consume evicted DATA, replacing a paragraph with sorted inline ROWS.
START and FINISH are new bounds relative to the item or quote.
DELTA includes any change in trailing whitespace.
Public paths contain fresh plists and never reference these vectors."
  (let* ((old (cdr data))
         (slot (djot--source-next old (1- start)))
         (limit (djot--source-next old start)))
    ;; The enclosing definition can begin at the very same character.
    (while (and (< slot limit)
                (not (eq (djot--srow-type (aref old slot)) 'paragraph)))
      (setq slot (1+ slot)))
    (when (< slot limit)
      (let* ((para (aref old slot))
             (stop (djot--srow-end para))
             (tail (djot--source-next old (1- stop)))
             (shift (- (+ slot 1 (length rows)) tail))
             (index (if (zerop shift) old
                      (vconcat (substring old 0 (1+ slot))
                               (make-vector (length rows) nil)
                               (substring old tail))))
             (row para))
        ;; Containers ending with this paragraph exclude trailing spaces.
        (while row
          (setf (djot--srow-end row)
                (if (= (djot--srow-end row) stop)
                    finish (+ (djot--srow-end row) delta)))
          (setq row (if (djot--srow-parent row)
                        (aref old (djot--srow-parent row))
                      (unless (eq row (car data)) (car data)))))
        (djot--source-fill index (1+ slot) rows slot)
        (djot--source-move-tail index tail delta shift)
        (cons (car data) index)))))

(defun djot--edit-with-path (beg end old rule saved)
  "Reparse BEG..END and replace the evicted source index in SAVED.
Only called for a single dirty paragraph.  Publish positions only
after the same dependency checks against OLD and RULE as an event read."
  (pcase-let* ((`[,key ,data ,block ,delta] saved)
               (item (and (memq (car rule) '(definition item)) (nth 2 rule)))
               (quote-p (eq (car rule) 'quote))
               (entry (aref djot--edit-blocks block))
               (base (if (or item quote-p)
                         (+ (djot--block-beg entry)
                            (cdr (djot--edit-locate djot--edit-blocks block t))
                            (if item
                                (+ (djot--block-beg key)
                                   (cdr (djot--edit-locate
                                         (djot--block-items entry) item t)))
                              0))
                       beg)))
    (let* (source lines rows ambiguous
           (djot--source-inline-function
            (lambda (kind text a z open close)
              (unless source
                (setq source text
                      lines (djot--source-line-map text beg end base quote-p)))
              (if (not (eq text source)) (setq ambiguous t)
                ;; Unclosed verbatim spans can include trailing whitespace.
                (while (and (> z a) (djot--hspace-p (aref text (1- z))))
                  (setq z (1- z)))
                (push (vector (djot--source-offset lines a)
                              (djot--source-offset lines z) kind
                              (djot--source-offset lines open)
                              (djot--source-offset lines close) nil)
                      rows))))
           (events (djot--edit-reparse beg end old rule)))
      (when (and events (not ambiguous))
        (let* ((finish (save-excursion
                         (goto-char end)
                         (skip-chars-backward " \t" beg)
                         (- (point) base)))
               (sorted (sort rows #'djot--source-before))
               (new (if (or item quote-p)
                        (djot--source-splice data (- beg base) finish delta
                                             sorted)
                      (cons (vector 0 finish 'paragraph nil nil nil)
                            (djot--source-fill
                             (make-vector (length sorted) nil) 0 sorted)))))
          (when new (puthash key new djot--edit-paths))))
      events)))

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
  (let ((data (and key djot--edit-paths (gethash key djot--edit-paths))))
    (unless data
      (setq data (djot--source-index (djot--edit-parser beg end t) type))
      (when key
        (unless djot--edit-paths
          (setq djot--edit-paths (make-hash-table :test #'eq)))
        (puthash key data djot--edit-paths)))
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
  (let* ((index (or items djot--edit-blocks)) (offset (or offset 0))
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
  (let (headings)
    (dotimes (i (length djot--edit-blocks))
      (let ((block (aref djot--edit-blocks i)))
        (when (eq (djot--block-type block) 'heading)
          (let* ((shift (cdr (djot--edit-locate djot--edit-blocks i t)))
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
    (let* ((djot--source-inline-function nil)
           (pairs (djot--inline-pairs text beg end))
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

(defun djot--navigation-unused-notes (parser)
  "Read links inside definitions not reached by PARSER."
  ;; Unpublished notes can contain links but cannot supply HTML anchors.
  (let* ((ctx (djot--parser-ctx parser))
         (djot--definition-function nil)
         (fn-state (djot--pstate-footnotes (djot--parser-state parser)))
         (seen (and fn-state (djot--fn-numbers fn-state))))
    (maphash (lambda (key body)
               (unless (and seen (gethash key seen))
                 (when (> (length body) 0)
                   (djot--emit-ir-range body 0 (length body) ctx nil nil))))
             (djot--ctx-footnotes ctx))))

(defun djot--link-at-point (&optional fragment)
  "Return an absolute destination position or URL for the link at point.
With FRAGMENT, locate that heading ID instead of reading a link.
Use a private tagged parse on demand.  The normal editing cache does
not retain definition origins or the logical text of multiline links."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (when (and (eobp) (not (bolp))) (backward-char))
        (let* ((case-fold-search nil)
               (pos (1- (point)))
               (locations (make-hash-table :test #'eq))
               (djot--definition-function
                (lambda (table key line offset)
                  (djot--navigation-record locations table key line offset)))
               (parser (djot--edit-parser 1 (point-max) t))
               (ctx (djot--parser-ctx parser))
               target
               (djot--source-inline-function
                (lambda (type text beg end from to)
                  ;; Outer labels are reported before their children.
                  (when-let* (((not fragment))
                              ((memq type '(link image footnote-ref)))
                              (a (djot--source-pos text beg))
                              ((<= a pos))
                              (b (djot--source-end text end))
                              ((< pos b)))
                    (setq target (djot--navigation-target
                                  ctx locations type text beg end from to))))))
          ;; Keep the renderer's first-reference order for heading IDs.
          (while (djot-parser-next parser))
          (unless (or fragment target)
            (djot--navigation-unused-notes parser))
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
