;;; pull.el --- Replay lazy Pull -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Loaded by pull.py after exactly one historical parser, never into the
;; user's editing session.  Observe calls only outside timed regions.

;;; Code:

(require 'djot)
(require 'ert)

(defun djot-replay--trace (source)
  "Count cumulative inline parses at creation, first event and EOF of SOURCE."
  (let* ((calls 0)
         (count (lambda (&rest _) (setq calls (1+ calls)))))
    (unwind-protect
        (progn
          (advice-add 'djot--parse-inlines :before count)
          (let* ((parser (djot-parser-create source))
                 (created calls)
                 (first (djot-parser-next parser))
                 (started calls)
                 event notes)
            (should (equal first '(start paragraph nil)))
            (while (setq event (djot-parser-next parser))
              (when (and (eq (car event) 'start)
                         (memq (cadr event) '(footnote-section footnote-item)))
                (push calls notes)))
            (append (list created started calls) (nreverse notes))))
      (advice-remove 'djot--parse-inlines count))))

(defun djot-replay-probe (version)
  "Check the block boundaries and observed note timing for VERSION."
  (let ((flat (djot-replay--trace "First para.\n\nSecond para.\n\nThird para."))
        (notes (djot-replay--trace "A[^a]\n\n[^a]: B[^b]\n[^b]: C")))
    (message "Inline calls (create, first, EOF, then note opens): %S %S"
             flat notes)
    (should (equal flat (if (eq version 'parent) '(3 3 3) '(0 1 3))))
    ;; Preserve the recorded difference between the two lazy readers.
    ;; This is an observation about these revisions, not a public contract.
    (should (equal notes (pcase version
                           ('parent   '(3 3 3 3 3 3))
                           ('replay   '(0 1 3 1 2 3))
                           ('original '(0 1 3 2 2 3))
                           (_ (error "Unknown reader %S" version))))))
  (let ((a (djot-parser-create "[x][r]\n\n[r]: /u"))
        (b (djot-parser-create "[x][r]\n\n[r]: /v")))
    (dolist (p (list a b))
      (should (equal (djot-parser-next p) '(start paragraph nil))))
    (should (equal (plist-get (nth 2 (djot-parser-next b)) :href) "/v"))
    (should (equal (plist-get (nth 2 (djot-parser-next a)) :href) "/u"))))

(defun djot-replay--read ()
  "Read a JSON array from the next argument's file."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents (pop command-line-args-left)))
    (json-parse-buffer)))

(defun djot-replay-dump ()
  "Save every event and the complete HTML of each input in order."
  (let ((docs (djot-replay--read))
        (output (pop command-line-args-left))
        (gc-cons-threshold (* 64 1024 1024))
        (coding-system-for-write 'utf-8-unix)
        (print-level nil) (print-length nil) (print-escape-newlines t)
        (total 0))
    (with-temp-file output
      (dotimes (i (length docs))
        (let* ((source (aref docs i))
               (events (djot-parse source))
               (parser (djot-parser-create source))
               (html (djot-render-html source)))
          (dolist (event events)
            (unless (equal event (djot-parser-next parser))
              (error "Pull mismatch at input %d" (1+ i))))
          (when (or (djot-parser-next parser) (djot-parser-next parser))
            (error "Unstable EOF at input %d" (1+ i)))
          (unless (equal html (djot-events-to-html events))
            (error "HTML mismatch at input %d" (1+ i)))
          (setq total (+ total (length events)))
          (insert (json-serialize (vector (prin1-to-string events) html))
                  "\n"))))
    (message "%d inputs, %d events" (length docs) total)))

(declare-function djot-bench--elapsed "bench-scaling"
                  (doc count operation prepare))
(declare-function djot-bench--event-allocations "bench-scaling" (doc operation))

(defun djot-replay-time ()
  "Answer one job at a time in a warm, isolated bytecode process."
  (let ((docs (djot-replay--read))
        (ops [djot-bench--pull-first djot-bench--pull-all djot-parse
              djot-render-html])
        (gc-cons-threshold (* 64 1024 1024))
        line)
    (unless (byte-code-function-p (symbol-function 'djot-parse))
      (error "Expected bytecode"))
    (while (not (string-empty-p (setq line (read-string ""))))
      (let* ((job (aref (json-parse-string line) 0))
             (doc (aref docs (/ job (length ops))))
             (op (aref ops (% job (length ops))))
             (ms (djot-bench--elapsed doc 3 op nil))
             (alloc (djot-bench--event-allocations doc op)))
        (princ (json-serialize (vector (vconcat (cons ms alloc)))))
        (terpri)))))

;;; pull.el ends here
