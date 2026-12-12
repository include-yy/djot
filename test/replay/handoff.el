;;; handoff.el --- Historical handoff probes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run via handoff.py.  Each probe has a fresh process and one parser.
;; Inspect private state only at the specific revisions in this exercise.

;;; Code:

(require 'djot)
(require 'ert)

(defvar djot--edit-index)
(defvar djot--edit-blocks)
(defvar djot-edit-bench--targets)
(declare-function djot-edit-bench--unit "bench-edit" ())
(declare-function djot-edit-bench--locate "bench-edit" (start target))
(declare-function djot-edit-bench--markers "bench-edit" ())
(declare-function djot-incremental-mode "djot-incremental" (&optional arg))
(declare-function djot-buffer-events "djot-incremental" ())
(declare-function djot-block-at-point "djot-incremental" ())

(defun djot-handoff-pull (lazy)
  "Check the first four revisions, expecting LAZY reading only on the last."
  (let* ((text "First para.\n\nSecond para.\n\nThird para.\n")
         (scans 0) (calls 0)
         (scan (lambda (&rest _) (setq scans (1+ scans))))
         (inline (lambda (&rest _) (setq calls (1+ calls))))
         events trace)
    (unwind-protect
        (progn
          (advice-add 'djot--prescan :before scan)
          (advice-add 'djot--parse-inlines :before inline)
          (let* ((p (djot-parser-create text))
                 (created calls)
                 (queued (length (aref p 1)))
                 (first (djot-parser-next p))
                 (started calls)
                 event)
            (push first events)
            (while (setq event (djot-parser-next p)) (push event events))
            (should-not (djot-parser-next p))
            (setq trace (list scans created queued started calls))))
      (advice-remove 'djot--parse-inlines inline)
      (advice-remove 'djot--prescan scan))
    (setq events (nreverse events))
    (should (equal trace (if lazy '(1 0 0 1 3) '(1 3 9 3 3))))
    (should (equal events (djot-parse text)))
    (should
     (equal events
            '((start paragraph nil) (str "First para.") (end paragraph)
              (start paragraph nil) (str "Second para.") (end paragraph)
              (start paragraph nil) (str "Third para.") (end paragraph))))
    (should (equal (djot-events-to-html events)
                   (concat "<p>First para.</p>\n<p>Second para.</p>\n"
                           "<p>Third para.</p>\n")))
    (message "Prescans, inline at create, queued, inline at first/EOF: %S"
             trace)))

(defun djot-handoff-image (paired)
  "Check PAIRED quote events, alt text and two controls."
  (let* ((text "![some \"alt\" text](img.png)")
         (events (djot-parse text))
         (alt (if paired "some alt text" "some \u201calt\u201d text"))
         (html (format "<p><img alt=\"%s\" src=\"img.png\"></p>\n" alt))
         (print-escape-multibyte t))
    (dolist (kind '(left-double-quote right-double-quote))
      (should (equal (assq kind events)
                     (if paired (list kind 'paired) (list kind)))))
    (should (equal html (djot-events-to-html events)))
    (should (equal html (djot-render-html text)))
    (should (equal (djot-render-html "some \"alt\" text")
                   "<p>some \u201calt\u201d text</p>\n"))
    (should (equal (djot-render-html "![\"open](img.png)")
                   (format "<p><img alt=\"%sopen\" src=\"img.png\"></p>\n"
                           (if paired "&quot;" "\u201c"))))
    (message "Paired: %S, alt: %s" paired (prin1-to-string alt))))

(defun djot-handoff-edit (integers)
  "Check old marker lifetimes and the replacement by INTEGERS."
  (with-temp-buffer
    (insert (djot-edit-bench--unit))
    (djot-incremental-mode 1)
    (djot-edit-bench--locate 1 (assq 'list djot-edit-bench--targets))
    (djot-block-at-point)
    (let* ((before (djot-buffer-events))
           (saved (copy-tree before t))
           (ranges djot--edit-index)
           (blocks djot--edit-blocks)
           (clears 0)
           (count (lambda () (setq clears (1+ clears))))
           markers)
      (should (= (length ranges) 109))
      (should (= (length blocks) 255))
      (dolist (index (list ranges blocks))
        (mapc (lambda (entry)
                (dotimes (i 2)
                  (let ((pos (aref entry i)))
                    (if integers (should (integerp pos))
                      (should (eq (marker-buffer pos) (current-buffer)))
                      (push pos markers)))))
              index))
      (should (= (length markers) (djot-edit-bench--markers)
                 (if integers 0 728)))
      (unwind-protect
          (progn
            (advice-add 'djot--edit-clear :before count)
            (insert "x")
            (should (equal (djot-buffer-events) (djot-parse (buffer-string)))))
        (advice-remove 'djot--edit-clear count))
      (should (= clears 1))
      (should-not (eq ranges djot--edit-index))
      (should-not (eq blocks djot--edit-blocks))
      (should (equal saved before))
      (should (= (length djot--edit-index) (length ranges)))
      (should (= (length djot--edit-blocks) (length blocks)))
      (dolist (m markers) (should-not (marker-buffer m)))
      (should (= (length markers) (djot-edit-bench--markers)))
      (message "Ranges/blocks: %d/%d, markers detached: %d, new: %d, clears: %d"
               (length ranges) (length blocks) (length markers)
               (djot-edit-bench--markers) clears))))

;;; handoff.el ends here
