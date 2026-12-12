;;; djot-incremental.el --- Djot buffer snapshots -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Enable `djot-incremental-mode' in a source buffer and call
;; `djot-buffer-events' to obtain a read-only snapshot in document order.
;; The normal block reader establishes the boundaries.  Change hooks
;; record edits, and the next request reparses the affected paragraphs or
;; fenced code bodies.  Structural and document-wide changes rebuild the
;; index with the same block reader.

;;; Code:

(require 'djot)

;; GROUPS holds event batches in reverse document order.  Both position
;; indexes are sorted vectors.  Each entry starts with [beg end shift],
;; where SHIFT applies to the right half of a binary search below it.
;; INDEX adds [group-cell rule dirty] for independently editable ranges.
;; BLOCKS optionally adds [type] for all top-level blocks.
(defvar-local djot--edit-blocks nil)
(defvar-local djot--edit-groups nil)
(defvar-local djot--edit-index nil)
(defvar-local djot--edit-context nil)
(defvar-local djot--edit-tick nil)
(defvar-local djot--edit-result nil)
(defvar-local djot--edit-dirty nil)
(defvar-local djot--edit-pending nil)
(defvar-local djot--edit-owner nil)

(defun djot--edit-clear ()
  "Release the current buffer's ranges and cached events."
  (setq djot--edit-blocks nil djot--edit-groups nil
        djot--edit-index nil djot--edit-context nil
        djot--edit-tick nil djot--edit-result nil djot--edit-dirty nil
        djot--edit-pending nil djot--edit-owner nil))

(defun djot--edit-paragraph-p (lines start end)
  "Can LINES from START up to END be parsed as an isolated paragraph?
Exclude starts that can extend a preceding list, table caption or note.
Keep lines with potential block syntax on the full rebuild path."
  (let ((first (aref lines start)) (i start))
    (and (eq (djot--first-nonblank-pos first) 0)
         (/= (aref first 0) ?^)
         (not (aref djot--subblock-starter-table (aref first 0)))
         (not (and (djot--list-plausible-p first 0)
                   (djot--list-marker-match first t)))
         (progn
           (while (and (< i end)
                       (let ((ch (djot--first-nonblank-char (aref lines i))))
                         (and ch (not (memq ch '(?# ?\[ ?\{ ?` ?~))))))
             (setq i (1+ i)))
           (= i end)))))

(defun djot--edit-range (parser starts first end cell link-count)
  "Index the block FIRST..END in PARSER, whose events are in CELL.
STARTS maps line indices to buffer positions.  LINK-COUNT is the size
of the reference namespace when this block began."
  (let* ((lines (aref parser 2)) (ctx (aref parser 4))
         (pre (djot--ctx-pre ctx)))
    (while (and (< first end) (djot--blank-line-p (aref lines first)))
      (setq first (1+ first)))
    (when (< first end)
      (let ((record (aref pre first)) (opener (caar cell)) beg finish rule)
        (cond
         ((and (vectorp record) (eq (aref record 0) 'code)
               (or (eq (car opener) 'raw-block) (eq (cadr opener) 'code-block)))
          (let ((closing-line (aref record 2)) (next-line (aref record 3)))
            ;; An unclosed fence has closing-line at EOF.  For a closed
            ;; fence, the editable body ends where the closing line begins.
            (when (and (< closing-line (length lines)) (= next-line end))
              (setq beg (aref starts (1+ first))
                    finish (aref starts closing-line)
                    rule
                    (cons 'code (djot--code-fence-match (aref lines first)))))))
         ((and (equal opener '(start paragraph nil))
               (or (= first 0) (djot--blank-line-p (aref lines (1- first))))
               (or (= end (length lines)) (djot--blank-line-p (aref lines end)))
               (djot--edit-paragraph-p lines first end))
          (setq beg (aref starts first)
                finish (aref starts end)
                rule (cons 'paragraph link-count))
          ;; Leave the final LF outside the editable range.  An edit
          ;; which deletes that boundary may join two blocks.
          (when (eq (char-before finish) ?\n) (setq finish (1- finish)))))
        (when rule
          (vector beg finish 0 cell rule nil))))))

(defun djot--edit-take-events (parser)
  "Take PARSER's forward event queue and record its footnote references."
  (let ((events (aref parser 1)))
    (aset parser 1 nil)
    (dolist (event events)
      (when (eq (car event) 'footnote-ref)
        (djot--record-footnote-ref parser (cadr event))))
    events))

(defun djot--edit-block (lines starts first end type)
  "Make a TYPE range for LINES from FIRST to END using line STARTS."
  ;; Lists and definitions can consume trailing separator lines.
  (unless (memq type '(code-block raw-block))
    (while (and (> end first) (djot--blank-line-p (aref lines (1- end))))
      (setq end (1- end))))
  (vector (aref starts first) (aref starts end) 0 type))

(defun djot--edit-index-batch (parser starts first blocks)
  "Add PARSER's batch beginning at FIRST to reversed BLOCKS using STARTS.
A pull can consume several definitions before the first visible event."
  (let* ((lines (aref parser 2)) (end (aref parser 3))
         (pre (djot--ctx-pre (aref parser 4)))
         (opener (car (aref parser 1)))
         attrs)
    (while (< first end)
      (let ((record (aref pre first)))
        (cond
         ((djot--blank-line-p (aref lines first))
          (setq attrs nil first (1+ first)))
         ((consp record)
          (unless attrs (setq attrs first))
          (setq first (cdr record)))
         ((integerp record)
          (let* ((line (aref lines first))
                 (type (cond
                        ((eq (djot--first-nonblank-char line) ?^) 'caption)
                        ((djot--footnote-def-match line) 'footnote-definition)
                        (t 'link-definition))))
            (push (djot--edit-block lines starts (or attrs first) record type)
                  blocks))
          (setq first record attrs nil))
         (t
          ;; A heading may close several sections before opening its own.
          (when opener
            (let ((type (cond ((eq (cadr opener) 'section) 'heading)
                              ((eq (car opener) 'start) (cadr opener))
                              (t (car opener)))))
              (push (djot--edit-block lines starts (or attrs first) end type)
                    blocks)))
          (setq first end)))))
    blocks))

(defun djot--edit-rebuild (&optional index-blocks)
  "Rebuild events and editable ranges, adding source ranges for INDEX-BLOCKS."
  (let* ((index-blocks (or index-blocks djot--edit-blocks))
         (parser
          (djot-parser-create
           (buffer-substring-no-properties (point-min) (point-max))))
         (ctx (aref parser 4))
         (count (length (aref parser 2)))
         (starts (make-vector (1+ count) (point-max)))
         groups ranges blocks)
    (save-excursion
      (goto-char (point-min))
      (dotimes (i count)
        (aset starts i (point))
        (search-forward "\n" nil 'move)))
    (while (< (aref parser 3) count)
      (let ((first (aref parser 3))
            (link-count (hash-table-count (djot--ctx-links ctx))))
        (djot--parse-block-batch parser 0)
        (aset parser 1 (nreverse (aref parser 1)))
        (when index-blocks
          (setq blocks (djot--edit-index-batch parser starts first blocks)))
        (when (aref parser 1)
          (push (djot--edit-take-events parser) groups)
          (let ((range
                 (djot--edit-range
                  parser starts first (aref parser 3) groups link-count)))
            (when range (push range ranges))))))
    ;; Closing sections and footnote bodies come from the normal pull
    ;; reader.  A footnote may itself enqueue another referenced note.
    (while (progn (djot--parser-refill parser) (aref parser 1))
      (push (djot--edit-take-events parser) groups))
    (djot--edit-clear)
    (setq djot--edit-owner (current-buffer)
          djot--edit-blocks (and index-blocks (vconcat (nreverse blocks)))
          djot--edit-groups groups djot--edit-index (vconcat (nreverse ranges))
          djot--edit-context ctx djot--edit-tick (buffer-chars-modified-tick))))

(defun djot--edit-locate (index key &optional by-slot)
  "Return (SLOT . OFFSET) for KEY in INDEX, or nil if past the last entry.
Find the first entry ending at or after KEY.  With BY-SLOT, KEY is an
entry number, used to recover a dirty range after other edits.
Add OFFSET to both stored bounds to get current buffer positions."
  (let ((lo 0) (hi (length index)) (offset 0) selected)
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2))
             (entry (aref index mid))
             (pivot (if by-slot mid (+ offset (aref entry 1)))))
        (if (<= key pivot)
            ;; Further descent to the left can accumulate shifts that
            ;; are already included in this candidate's stored bounds.
            (setq hi mid selected offset)
          (setq lo (1+ mid)
                offset (+ offset (aref entry 2))))))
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
            (aset entry 1 (+ delta (aref entry 1)))
            (aset entry 2 (+ delta (aref entry 2)))
            (if (= mid slot)
                (setq hi lo)
              (aset entry 0 (+ delta (aref entry 0)))
              (setq hi mid))))))))

(defun djot--edit-containing (index beg end)
  "Return the slot enclosing BEG..END in INDEX, including edge insertions."
  (when-let* ((hit (djot--edit-locate index beg))
              (entry (aref index (car hit))))
    (and (<= (+ (cdr hit) (aref entry 0)) beg)
         (<= end (+ (cdr hit) (aref entry 1)))
         (car hit))))

(defun djot--edit-before (beg end)
  "Remember the pre-edit slots containing BEG..END."
  (setq djot--edit-pending nil)
  (when (and (eq djot--edit-owner (current-buffer))
             (eq djot--edit-tick (buffer-chars-modified-tick)))
    (when-let* ((slot (djot--edit-containing djot--edit-index beg end)))
      (let ((block (and djot--edit-blocks
                        (djot--edit-containing djot--edit-blocks beg end))))
        (when (or block (not djot--edit-blocks))
          (setq djot--edit-pending
                (list slot block beg (- end beg) (buffer-size))))))))

(defun djot--edit-after (beg end old-length)
  "Update both position indexes for a replacement of OLD-LENGTH at BEG..END."
  (pcase-let ((`(,slot ,block ,old-beg ,size ,total) djot--edit-pending)
              (delta (- end beg old-length)))
    (setq djot--edit-pending nil djot--edit-result nil)
    ;; A combined or mismatched notification can span several blocks.
    (if (not (and slot (= beg old-beg) (= old-length size)
                  (= (buffer-size) (+ total delta))))
        (setq djot--edit-tick nil)
      (unless (zerop delta)
        (djot--edit-shift djot--edit-index slot delta)
        (when block (djot--edit-shift djot--edit-blocks block delta)))
      (let ((range (aref djot--edit-index slot)))
        (unless (aref range 5)
          (aset range 5 t)
          (push slot djot--edit-dirty)))
      (setq djot--edit-tick (buffer-chars-modified-tick)))))

(defun djot--edit-note-labels (events)
  "Collect the footnote reference labels in EVENTS for comparison."
  (let (labels)
    (dolist (event events labels)
      (when (eq (car event) 'footnote-ref) (push (cadr event) labels)))))

(defun djot--edit-paragraph (beg end old-events link-count)
  "Reparse BEG..END if its reference context still matches OLD-EVENTS.
LINK-COUNT records how many links were visible at this paragraph."
  (let* ((text
          (buffer-substring-no-properties
           beg
           (if (eq (char-after end) ?\n) (1+ end) end)))
         (lines (djot--split-lines text)))
    (when (and (djot--edit-paragraph-p lines 0 (length lines))
               ;; Headings encountered later can add plain-text aliases.
               ;; The link table grows monotonically during the full parse.
               (or (= link-count
                      (hash-table-count (djot--ctx-links djot--edit-context)))
                   (not (string-search "][" text))))
      (let (parts events)
        (dotimes (i (length lines))
          (push (djot--trim-left-hws (aref lines i)) parts))
        (setq events
              (nreverse
               ;; The buffer may have gained or lost its final LF
               ;; since the last full parse.  Use the current text.
               (djot--push-paragraph parts nil djot--edit-context nil
                                     (not (string-suffix-p "\n" text)))))
        (when (equal (djot--edit-note-labels old-events)
                     (djot--edit-note-labels events))
          events)))))

(defun djot--edit-code (beg end fence)
  "Reparse BEG..END while the original enclosing FENCE still closes it."
  (when (or (= beg end) (eq (char-before end) ?\n))
    (let* ((lines (if (= beg end)
                      []
                    (djot--split-lines
                     (buffer-substring-no-properties beg end))))
           (n (length lines)) (i 0))
      (while (and (< i n)
                  (not (djot--code-fence-close-p
                        (aref lines i) (car fence) (cadr fence))))
        (setq i (1+ i)))
      (when (= i n)
        (nreverse
         (djot--push-code-block
          lines 0 n (nth 3 fence) (nth 2 fence) nil nil))))))

(defun djot--edit-refresh ()
  "Refresh dirty ranges, rebuilding when a dependency or boundary changed."
  (if (or (not (eq djot--edit-owner (current-buffer)))
          (not (eq djot--edit-tick (buffer-chars-modified-tick))))
      (djot--edit-rebuild)
    (let ((dirty djot--edit-dirty) replacements failed)
      (while (and dirty (not failed))
        (pcase-let* ((slot (pop dirty))
                     (range (aref djot--edit-index slot))
                     (shift (cdr (djot--edit-locate djot--edit-index slot t)))
                     (`[,left ,right ,_ ,cell ,rule ,_] range)
                     (beg (+ left shift))
                     (end (+ right shift))
                     (events (if (eq (car rule) 'code)
                                 (djot--edit-code beg end (cdr rule))
                               (djot--edit-paragraph
                                beg end (car cell) (cdr rule)))))
          (if events (push (cons range events) replacements) (setq failed t))))
      (if failed (djot--edit-rebuild)
        (dolist (replacement replacements)
          (let ((range (car replacement)))
            (setcar (aref range 3) (cdr replacement))
            (aset range 5 nil)))
        (setq djot--edit-dirty nil)))))

;;;###autoload
(define-minor-mode djot-incremental-mode
  "Cache Djot parsing for repeated queries and previews in this buffer.
Build the index on the first call to `djot-buffer-events'."
  :lighter " DjotΔ"
  (djot--edit-clear)
  (if djot-incremental-mode
      (progn
        (add-hook 'before-change-functions #'djot--edit-before nil t)
        (add-hook 'after-change-functions #'djot--edit-after nil t))
    (remove-hook 'before-change-functions #'djot--edit-before t)
    (remove-hook 'after-change-functions #'djot--edit-after t)))

;;;###autoload
(defun djot-buffer-events ()
  "Return a read-only snapshot of Djot events in the accessible buffer.
With `djot-incremental-mode' enabled, the whole buffer shares unchanged
blocks between snapshots.  A narrowed region is parsed independently."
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

(defun djot--block-lookup (pos offset)
  "Look up POS in the block index, adding OFFSET to reported positions."
  ;; Block intervals exclude their ends, even when the next block starts
  ;; exactly there.  Editing instead includes an insertion at either edge.
  (when-let* ((hit (djot--edit-locate djot--edit-blocks (1+ pos)))
              (block (aref djot--edit-blocks (car hit)))
              (beg (+ (cdr hit) (aref block 0))))
    (when (<= beg pos)
      (list :type (aref block 3) :beg (+ beg offset)
            :end (+ (aref block 1) (cdr hit) offset)))))

;;;###autoload
(defun djot-block-at-point ()
  "Return the top-level Djot block at point as (:type TYPE :beg BEG :end END).
The half-open range includes attached attributes and the final newline
when present.  Return nil on separators or after the last character.
A narrowed buffer is an independent document.  With `djot-incremental-mode'
enabled, the first whole-buffer query builds a reusable block index."
  (save-match-data
    (let ((case-fold-search nil))
      (if (and djot-incremental-mode (not (buffer-narrowed-p)))
          (progn
            (if djot--edit-blocks (djot--edit-refresh)
              (djot--edit-rebuild t))
            (djot--block-lookup (point) 0))
        (let ((source (current-buffer)) (offset (1- (point-min)))
              (pos (point)))
          (with-temp-buffer
            (insert-buffer-substring-no-properties source)
            (djot--edit-rebuild t)
            (djot--block-lookup (- pos offset) offset)))))))

(provide 'djot-incremental)
;;; djot-incremental.el ends here
