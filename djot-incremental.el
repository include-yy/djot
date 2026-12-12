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

;; GROUPS holds complete event batches in reverse document order.  INDEX
;; contains only independently editable ranges, sorted by source position.
;; A range is [start-marker end-marker group-cell rule dirty].  Replacing
;; the car of GROUP-CELL leaves previously returned snapshots intact.
;; BLOCKS is optional.  Each entry is [start-marker end-marker type],
;; including read-only blocks such as definitions, in source order.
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
  ;; An indirect clone can inherit the source buffer's local variables.
  (when (eq djot--edit-owner (current-buffer))
    (dolist (index (list djot--edit-index djot--edit-blocks))
      (dotimes (i (length index))
        (let ((range (aref index i)))
          (set-marker (aref range 0) nil)
          (set-marker (aref range 1) nil)))))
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
          (vector (copy-marker beg) (copy-marker finish t) cell rule nil))))))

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
  (vector (copy-marker (aref starts first))
          (copy-marker (aref starts end) t) type))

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

(defun djot--edit-find-range (beg end)
  "Find the indexed range containing the entire edit BEG..END."
  (let ((lo 0) (hi (length djot--edit-index)) found)
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2)) (range (aref djot--edit-index mid)))
        (cond
         ((< beg (aref range 0)) (setq hi mid))
         ((> beg (aref range 1)) (setq lo (1+ mid)))
         (t (when (<= end (aref range 1)) (setq found range))
            (setq hi lo)))))
    found))

(defun djot--edit-before (beg end)
  "Remember the pre-edit range containing BEG..END."
  (setq djot--edit-pending nil)
  (when (and (eq djot--edit-owner (current-buffer))
             (eq djot--edit-tick (buffer-chars-modified-tick)))
    (let ((range (djot--edit-find-range beg end)))
      (when range
        (setq djot--edit-pending
              (list range beg (- end beg) (marker-position (aref range 0))
                    (marker-position (aref range 1))))))))

(defun djot--edit-after (beg end old-length)
  "Invalidate events affected by replacing OLD-LENGTH characters at BEG..END."
  (pcase-let ((`(,range ,old-beg ,size ,left ,right) djot--edit-pending))
    (setq djot--edit-pending nil djot--edit-result nil)
    ;; Combined changes and insert-before-markers can move a boundary
    ;; differently from an ordinary edit inside the remembered range.
    (if (and range (= beg old-beg) (= size old-length)
             (= left (aref range 0))
             (= (+ right (- end beg old-length)) (aref range 1)))
        (progn
          (unless (aref range 4)
            (aset range 4 t)
            (push range djot--edit-dirty))
          (setq djot--edit-tick (buffer-chars-modified-tick)))
      (setq djot--edit-tick nil))))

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
        (pcase-let* ((range (pop dirty))
                     (`[,beg ,end ,cell ,rule ,_] range)
                     (events (if (eq (car rule) 'code)
                                 (djot--edit-code beg end (cdr rule))
                               (djot--edit-paragraph
                                beg end (car cell) (cdr rule)))))
          (if events (push (cons range events) replacements) (setq failed t))))
      (if failed (djot--edit-rebuild)
        (dolist (replacement replacements)
          (let ((range (car replacement)))
            (setcar (aref range 2) (cdr replacement))
            (aset range 4 nil)))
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
  (let ((lo 0) (hi (length djot--edit-blocks)) found)
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2)) (block (aref djot--edit-blocks mid))
             (beg (marker-position (aref block 0)))
             (end (marker-position (aref block 1))))
        (cond
         ((< pos beg) (setq hi mid))
         ((>= pos end) (setq lo (1+ mid)))
         (t (setq found (list :type (aref block 2) :beg (+ beg offset)
                              :end (+ end offset))
                  lo hi)))))
    found))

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
