;;; query-font-lock.el --- Q5 capture styles -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Offline batch experiment.  Load the Q0-Q3 probes and djot-mode-tests.
;; Preserve the production window traversal, ancestor recovery and damage
;; tracking.  Q3 captures alone lack delimiters, so match at the point
;; where the painter already holds the relevant source row.

;;; Code:

(require 'djot-mode)
(require 'ert)

(defvar djot-audit--examples)
(declare-function djot-q3--compile "query-execute" (query))
(declare-function djot-q3--emit "query-execute"
                  (rules fn type beg end &optional block rows slot))
(declare-function djot-mode-test--faces "djot-mode-tests" ())
(declare-function djot-mode-test--face "djot-mode-tests" (text))
(declare-function djot-mode-test--fresh-faces "djot-mode-tests" ())
(declare-function djot-mode-test-font-lock-replay "djot-mode-tests" ())

(defconst djot-q5--rules
  '((heading) @heading (strong) @bold (emphasis) @italic
    (mark) @mark (insert) @added (delete) @deleted
    (code) @code (raw-inline) @code (code-block) @code (raw-block) @code
    (link) @link (image) @link (footnote-ref) @note
    (link-definition) @target
    (inline-math) @constant (display-math) @constant (symbol) @constant
    (superscript) @constant (subscript) @constant
    (comment) @comment (attributes) @markup (thematic-break) @markup
    (span) @markers (escape) @markers (blockquote) @markers
    (div) @markers (list-item) @markers (caption) @markers
    (footnote-definition) @markers))

(defconst djot-q5--styles
  '((@heading djot-heading) (@bold bold) (@italic italic)
    (@mark highlight) (@added success) (@deleted djot-deletion)
    (@code djot-code) (@link djot-link djot-link-target) (@note djot-link)
    (@target djot-link-target) (@constant font-lock-constant-face)
    (@comment font-lock-comment-face) (@markup djot-markup) (@markers nil))
  "Capture, body face and optional suffix face.  Markers default to markup.")

(defvar djot-q5--rules-by-type (car (djot-q3--compile djot-q5--rules)))

(defun djot-q5--specialize (rules)
  "Resolve a single unconditional capture per type before painting."
  (let ((table (make-hash-table :test #'eq)))
    (maphash
     (lambda (type entries)
       (when (or (cdr entries) (cdar entries))
         (error "Cannot specialize %S" entries))
       (puthash type (or (assq (caar entries) djot-q5--styles)
                         (error "No style for %S" (caar entries)))
                table))
     rules)
    table))

(defconst djot-q5--table (djot-q5--specialize djot-q5--rules-by-type))

(defun djot-q5--paint (style row base start limit)
  "Clip the three parts of ROW separately, preserving outer faces."
  (let* ((beg (+ base (aref row 0))) (end (+ base (aref row 1)))
         (open (aref row 3)) (close (aref row 4))
         (from (if open (+ base open) beg))
         (to (if close (+ base close) end)))
    (when open
      (djot--font-lock-paint beg from 'djot-markup start limit))
    (djot--font-lock-paint from to (cadr style) start limit)
    (when close
      (djot--font-lock-paint to end (or (caddr style) 'djot-markup)
                             start limit))))

(defun djot-q5--lookup (row base start limit)
  (when-let* ((style (gethash (aref row 2) djot-q5--table)))
    (djot-q5--paint style row base start limit)))

(defvar djot-q5--unit nil)
(defvar djot-q5--row nil)
(defvar djot-q5--base nil)
(defvar djot-q5--start nil)
(defvar djot-q5--limit nil)
(defvar djot-q5--closure nil)

(defun djot-q5--apply (name _type _beg _end)
  "Use the current paint context without allocating a closure per row."
  (djot-q5--paint (assq name djot-q5--styles) djot-q5--row
                  djot-q5--base djot-q5--start djot-q5--limit))

(defun djot-q5--capture (row base start limit)
  "Run Q3 rules on a borrowed row, with the same parent slots as Q3."
  (let* ((type (aref row 2)) (rules (gethash type djot-q5--rules-by-type))
         (root (car djot-q5--unit))
         (a (+ base (aref row 0))) (b (+ base (aref row 1))))
    (when (and rules (< a limit) (< start b))
      (let ((djot-q5--row row))
        (djot-q3--emit
         rules
         (if djot-q5--closure
             (lambda (name _type _beg _end)
               (djot-q5--paint (assq name djot-q5--styles) row
                               base start limit))
           #'djot-q5--apply)
         type a b (and root (not (eq root row)) (aref root 2))
         (cdr djot-q5--unit) (aref row 5))))))

(defun djot-q5--run (method fn)
  "Run FN with METHOD only in this batch process.
Always use the original painter for fresh reference buffers, including
when the candidate and reference are called from the same replay loop."
  (unless noninteractive (error "Batch experiment only"))
  (let ((djot-q5--closure (eq method 'closure))
        (block (symbol-function 'djot--font-lock-block))
        (row (symbol-function 'djot--font-lock-row))
        (fresh (symbol-function 'djot-mode-test--fresh-faces)))
    (unwind-protect
        (progn
          (pcase method
            ((or 'capture 'closure)
             (fset 'djot--font-lock-block
                   (lambda (base data start limit)
                     (let ((djot-q5--unit data) (djot-q5--base base)
                           (djot-q5--start start) (djot-q5--limit limit))
                       (funcall block base data start limit))))
             (fset 'djot--font-lock-row #'djot-q5--capture))
            ('table (fset 'djot--font-lock-row #'djot-q5--lookup))
            ('direct nil)
            (_ (error "Unknown method %S" method)))
          (fset 'djot-mode-test--fresh-faces
                (lambda ()
                  (let ((candidate (symbol-function 'djot--font-lock-row)))
                    (unwind-protect
                        (progn (fset 'djot--font-lock-row row) (funcall fresh))
                      (fset 'djot--font-lock-row candidate)))))
          (funcall fn))
      (fset 'djot-mode-test--fresh-faces fresh)
      (fset 'djot--font-lock-row row)
      (fset 'djot--font-lock-block block))))

;;;; Equivalence and a context-sensitive counterexample

(ert-deftest djot-q5-windows ()
  "Check every single-character window, including gaps and delimiters."
  (dolist (case djot-audit--examples)
    (with-temp-buffer
      (insert (cadr case))
      (djot-mode)
      (djot--edit-refresh)
      (let ((expected (djot-mode-test--fresh-faces)))
        (dolist (method '(capture closure table))
          (ert-info ((format "%s %s" method (car case)))
            (djot-q5--run
             method
             (lambda ()
               (dotimes (i (buffer-size))
                 (goto-char (1+ i))
                 (with-silent-modifications
                   (djot--font-lock-match (1+ (point))))
                 (let ((one (make-vector (buffer-size) nil)))
                   (aset one i (aref expected i))
                   (should (equal (djot-mode-test--faces) one)))
                 (with-silent-modifications
                   (remove-text-properties 1 (point-max) '(face nil))))))))))))

(ert-deftest djot-q5-context ()
  "Use one real ancestry test.  The static table cannot encode it."
  (let* ((rules '((link) @link (link :descendant strong) @added))
         (djot-q5--rules-by-type (car (djot-q3--compile rules))))
    (should-error (djot-q5--specialize djot-q5--rules-by-type))
    (with-temp-buffer
      (insert "[_*one*_](url) *two*")
      (djot-mode)
      (djot-q5--run
       'capture
       (lambda ()
         (font-lock-ensure)
         (should-not (equal (djot-mode-test--faces)
                            (djot-mode-test--fresh-faces)))))
      (should (equal '(success djot-link) (get-text-property 4 'face)))
      (should-not (get-text-property 17 'face)))))

(ert-deftest djot-q5-no-cache ()
  "Check overlapping styles and a temporary index on restricted text."
  (dolist (method '(capture closure table))
    (with-temp-buffer
      (insert "~~~\n# fake\n~~~\n\n# [*title*](url){.red}\n")
      (djot-mode)
      (djot-incremental-mode -1)
      (djot-q5--run
       method
       (lambda ()
         (save-restriction
           (narrow-to-region 5 11)
           (font-lock-ensure)
           (should (equal (djot-mode-test--face "fake") '(djot-code))))
         (font-lock-ensure)
         (should (equal (djot-mode-test--faces)
                        (djot-mode-test--fresh-faces)))
         (should-not djot--edit-owner))))))

(defun djot-q5-replay ()
  "Replay candidate painters against production full highlighting."
  (dolist (method '(capture closure table))
    (message "%s %s" emacs-version method)
    (djot-q5--run method #'djot-mode-test-font-lock-replay)))

;;; query-font-lock.el ends here
