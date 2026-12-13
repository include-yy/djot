;;; query-audit.el --- Survey source rows and events -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; A batch probe for the Q0 inventory.  All buffers start with fresh
;; indexes.  Only the small inputs below are included in the detailed log.

;;; Code:

(require 'djot-incremental)
(require 'seq)

(defconst djot-audit--examples
  '((same-bounds "[hello *world*](url)" "world" "url")
    (direct "[*x* _*y*_](u) *z*" "x" "y" "z")
    (headings "# A\n\n## B\n\n# A" "B")
    (attributes "{#ID}\n## *abc*\n## next\n\nother" "ID" "abc" "next")
    (nested "> # quoted\n\n::: box\n## inner\n:::\n\n- # item\n\n[^n]: # note"
            "quoted" "inner" "item" "note")
    (items ": alpha\n\n  First *one*\n\n: beta\n\n  body\n"
           "alpha" "one" "\n: beta" "body")
    (table "| *a* | |\n|:--|--:|\n|x\\|y|z|\n\n^ cap"
           "a" " |\n" "--" "y" "cap")
    (links "[hi](u){.red} [read][ref]\n\n[ref]: /url" "red" "ref" "url")
    (inline "![*x*](a){.k} <a@b.com> word{.x} [s]{.b}" "x" "@" "word" ".x")
    (notes "a[^n]\n\n[^m]: *never*\n\n[^n]: note" "n" "never" "note")
    (caption "^ orphan" "orphan")
    (unattached "{#id}" "id")
    (incomplete "word *open and `unterminated" "open" "unterminated")
    (fence "~~~ js\n# fake" "js" "fake")
    (raw "``` =html\n# literal\n```" "literal")
    (multiline "> *中\r\n> 文*\n" "文")
    (delimiters "a _b_ {=c=} {+d+} {-e-} x^f^ y~g~ `h`{=tex}" "c" "tex")
    (special "a \\* {%hidden%} :name: ... -- 's' \"d\" $`m` $$`n`" "hidden")
    (breaks "a\\ b\nc\\\nd\n\n---" "b" "c" "d")
    (bare-cr "\rX" "X"))
  "Each case specifies a name, text and substrings to query at their start.")

(defvar djot-audit--types nil)

(defun djot-audit--count (type col)
  "Increment column COL for TYPE in this dataset."
  (let ((counts (or (gethash type djot-audit--types)
                    (puthash type (make-vector 6 0) djot-audit--types))))
    (aset counts col (1+ (aref counts col)))))

(defun djot-audit--row (row col)
  (let ((type (aref row 2)))
    (djot-audit--count type col)
    (when (aref row 3) (djot-audit--count type 3))
    (when (aref row 4) (djot-audit--count type 4))))

(defun djot-audit--keys ()
  (if djot--edit-paths (hash-table-count djot--edit-paths) 0))

(defun djot-audit--headings (nested)
  "Return block starts and optional NESTED heading starts in source order.
The caller has just built both indexes.  Resolve positions by slot so
the same code works with deferred shifts."
  (let (hits)
    (dotimes (i (length djot--edit-blocks))
      (let* ((entry (aref djot--edit-blocks i))
             (type (aref entry 3)))
        (when (or (eq type 'heading)
                  (and nested (memq type '(blockquote div list
                                           footnote-definition))))
          (let* ((shift (cdr (djot--edit-locate djot--edit-blocks i t)))
                 (beg (+ shift (aref entry 0))))
            (if (eq type 'heading)
                (push beg hits)
              (djot--map-source-blocks
               beg (+ shift (aref entry 1))
               (lambda (base data)
                 (mapc (lambda (row)
                         (when (eq (aref row 2) 'heading)
                           (push (+ base (aref row 0)) hits)))
                       (cdr data)))))))))
    (nreverse hits)))

(defun djot-audit--check-point (units)
  "Compare the public path with a linear scan of UNITS at point.
Use the public outer block even when a list has several private roots."
  (let* ((pos (point)) (block (djot-block-at-point))
         (expected (and block (list (plist-get block :type))))
         (actual (djot-source-path-at-point)))
    (dolist (unit units)
      (let ((offset (- pos (car unit))))
        (mapc (lambda (row)
                (when (and (<= (aref row 0) offset) (< offset (aref row 1)))
                  (push (aref row 2) expected)))
              (cddr unit))))
    (unless (equal (nreverse expected)
                   (mapcar (lambda (row) (plist-get row :type)) actual))
      (error "Inconsistent path at %s" pos))
    (princ (format "point %d %S\n" pos actual))))

(defun djot-audit--document (text &optional sample)
  "Cross-check TEXT and return counts.  Log positions only for SAMPLE."
  (with-temp-buffer
    (insert text)
    (djot-incremental-mode 1)
    (let* ((events (djot-buffer-events))
           (top (djot-audit--headings nil))
           (cold (djot-audit--keys))
           (filtered (djot-audit--headings t))
           (selected (djot-audit--keys))
           (missing 0) all units)
      (when (> cold 0) (error "Top-level scan opened a nested index"))
      (mapc (lambda (block) (djot-audit--count (aref block 3) 0))
            djot--edit-blocks)
      (dolist (event events)
        (unless (eq (car event) 'end)
          (djot-audit--count (if (eq (car event) 'start)
                                 (cadr event) (car event)) 5)))
      (when sample
        (unless (eq sample (car djot-audit--examples)) (terpri))
        (princ (format "%s %S\nblocks %S\nevents %S\n"
                       (car sample) text djot--edit-blocks events)))
      (djot--map-source-blocks
       1 (point-max)
       (lambda (base data)
         (let ((root (car data)) (rows (cdr data)))
           (when sample
             (push (cons base data) units)
             (princ (format "unit %d %S\n" base data)))
           (if root
               (progn
                 (djot-audit--row root 1)
                 (when (eq (aref root 2) 'heading) (push base all)))
             (setq missing (1+ missing)))
           (dotimes (i (length rows))
             (let* ((row (aref rows i)) (parent (aref row 5)))
               (when parent
                 (unless (and (< -1 parent i)
                              (<= (aref (aref rows parent) 0) (aref row 0)
                                  (aref row 1) (aref (aref rows parent) 1)))
                   (error "Invalid parent %S in %S" parent row)))
               (djot-audit--row row 2)
               (when (eq (aref row 2) 'heading)
                 (push (+ base (aref row 0)) all)))))))
      (unless (equal filtered (nreverse all))
        (error "Filtered and full heading scans disagree"))
      (when sample
        (setq units (nreverse units))
        (dolist (needle (cddr sample))
          (goto-char 1)
          (search-forward needle)
          (goto-char (match-beginning 0))
          (djot-audit--check-point units)))
      (unless (equal-including-properties events (djot-parse text))
        (error "Snapshot differs from full events"))
      (list (length djot--edit-blocks) (length top) (length filtered)
            cold selected (djot-audit--keys) missing))))

(defun djot-audit--dataset (label docs &optional examples)
  (let ((djot-audit--types (make-hash-table :test #'eq))
        (totals '(0 0 0 0 0 0 0)) (n 0) types)
    (mapc (lambda (doc)
            (setq n (1+ n))
            (condition-case err
                (let ((counts (if examples
                                  (djot-audit--document (cadr doc) doc)
                                (djot-audit--document doc))))
                  (setq totals (seq-mapn #'+ totals counts)))
              (error (error "%s document %d: %S" label n err))))
          docs)
    (maphash (lambda (type _) (push type types)) djot-audit--types)
    (princ (format "\n%s documents=%d blocks=%d top=%d all=%d "
                   label n (nth 0 totals) (nth 1 totals) (nth 2 totals)))
    (princ (format "keys=%d/%d/%d missing=%d\n"
                   (nth 3 totals) (nth 4 totals) (nth 5 totals) (nth 6 totals)))
    (princ "type,blocks,roots,descendants,open,close,events\n")
    (dolist (type (sort types #'string<))
      (princ (format "%s,%s\n" type
                     (mapconcat #'number-to-string
                                (gethash type djot-audit--types) ","))))))

(defun djot-query-audit ()
  "Write the Q0 report for a JSON array of strings to a new output file."
  (let* ((input (pop command-line-args-left))
         (output (pop command-line-args-left))
         (coding-system-for-read 'utf-8-unix)
         (coding-system-for-write 'utf-8-unix)
         (print-escape-newlines t) (print-escape-control-characters t)
         (print-length nil) (print-level nil)
         (docs (with-temp-buffer
                 (insert-file-contents input) (json-parse-buffer))))
    (when (file-exists-p output) (error "Choose a new output file"))
    (with-temp-file output
      (let ((standard-output (current-buffer)))
        (djot-audit--dataset "Examples" djot-audit--examples t)
        (djot-audit--dataset "Corpus" docs)))))

;;; query-audit.el ends here
