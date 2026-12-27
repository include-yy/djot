;;; query-imenu.el --- Q4 Imenu cross-check -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Load the Q0 to Q3 probes before this offline check.  Only the
;; reference query opens heading indexes to locate the hash marks.

;;; Code:

(require 'djot-mode)
(require 'ert)
(require 'outline)
(declare-function djot-q3--compile "query-execute" (query))
(declare-function djot-q3--map "query-execute" (plan fn &optional range))
(declare-function djot-q2--text "query-semantics" (source))

(defun djot-q4--query (plan)
  "Read marker positions and levels from public paths for PLAN hits."
  (let (records)
    (save-excursion
      (djot-q3--map
       plan
       (lambda (_name _type beg end)
         (goto-char beg)
         (let* ((path (djot-source-path-at-point))
                (open (plist-get (car path) :open))
                (level (- (cdr open) (car open)))
                (lines (djot--edit-lines (car open) end))
                (heading (djot--block-heading lines 0 (length lines) nil)))
           (push (list level (car open)
                       (string-replace "\n" " " (aref heading 3)))
                 records)))))
    (nreverse records)))

(defun djot-q4--flatten (menu depth)
  "Read the jump destinations and their section depths in MENU."
  (let (result)
    (dolist (item menu)
      (if (number-or-marker-p (cdr item))
          (push (cons depth (+ 0 (cdr item))) result)
        (unless (equal (caadr item) "..") (error "No parent jump"))
        (push (cons depth (+ 0 (cdadr item))) result)
        (dolist (child (djot-q4--flatten (cddr item) (1+ depth)))
          (push child result))))
    (nreverse result)))

(defun djot-q4--check-outline (headings)
  "Compare Outline levels and marker positions with Imenu's HEADINGS."
  (outline-map-region
   (lambda ()
     (let ((level (funcall outline-level)) (record (pop headings)))
       (unless (and record (= level (car record))
                    (= (- (match-end 0) level) (cadr record)))
         (error "Wrong Outline heading at %d" (point)))))
   (point-min) (point-max))
  (when headings (error "Missing Outline heading at %d" (cadar headings))))

(defun djot-q4--compare (plan)
  "Compare Imenu and Outline with Q3 records and fresh section events."
  (let ((menu (djot--imenu-index)) (direct (djot--headings))
        (depth 0) expected)
    (djot-q4--check-outline direct)
    (when djot--edit-paths (error "Section navigation opened a source index"))
    (let ((records (djot-q4--query plan)))
      (unless (equal records direct)
        (error "Query and direct heading records differ"))
      (dolist (event (djot-parse (buffer-string)))
        (when (eq (cadr event) 'section)
          (if (eq (car event) 'start)
              (progn
                (setq depth (1+ depth))
                (push (cons depth (cadr (pop records))) expected))
            (setq depth (1- depth)))))
      (unless (and (not records)
                   (equal (djot-q4--flatten menu 1) (nreverse expected)))
        (error "Wrong Imenu depth, order or jump position")))
    (length direct)))

(defun djot-q4--document (text plan)
  "Check TEXT as written, then after a local edit before its headings."
  (prog1 (with-temp-buffer
           (insert text)
           (djot-mode)
           (djot-q4--compare plan))
    ;; The reference path lookup above warmed the heading indexes.
    ;; Start separately so we can detect any eager reads after editing.
    (with-temp-buffer
      (insert "intro text\n\n" text)
      (djot-mode)
      (djot--imenu-index)
      (outline-on-heading-p)
      (goto-char 4)
      (insert "中文")
      (djot-q4--compare plan))))

(ert-deftest djot-q4-imenu ()
  (let ((plan (djot-q3--compile '((document heading) @title))))
    (dolist (sample '(headings attributes nested fence notes))
      (djot-q4--document (djot-q2--text sample) plan))
    (should (= 4 (djot-q4--document
                  "# A\n\n### B\n\n## B\n\n> # Hidden\n\n{#id}\n# A"
                  plan)))))

(defun djot-q4-check ()
  "Read a JSON array of document strings and verify both Imenu passes."
  (let* ((gc-cons-threshold (* 64 1024 1024))
         (coding-system-for-read 'utf-8-unix)
         (docs (with-temp-buffer
                 (insert-file-contents (pop command-line-args-left))
                 (json-parse-buffer)))
         (plan (djot-q3--compile '((document heading) @title)))
         (n 0) (total 0))
    (mapc (lambda (text)
            (setq n (1+ n))
            (condition-case err
                (setq total (+ total (djot-q4--document text plan)))
              (error (error "Document %d: %S" n err))))
          docs)
    (message "%s: %d docs, %d headings, %d edits"
             emacs-version n total n)))

;;; query-imenu.el ends here
