;;; bench-depth.el --- Probe block recursion in Djot -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Keep this driver interpreted for both runs.  Change only djot.el to
;; djot.elc to compare how much evaluation depth the parser consumes.
;;   emacs -Q --batch -L . -l ./djot.el -l bench/bench-depth.el \
;;     -f djot-bench-depth

;;; Code:

(require 'djot)

(defun djot-bench-depth--repeat (n text)
  "Join N copies of TEXT."
  (apply #'concat (make-list n text)))

(defun djot-bench-depth-input (family n)
  "Return the depth N document for FAMILY."
  (pcase family
    ('scan-lists
     (concat (djot-bench-depth--repeat n "- ") "a\n\n"
             (make-string (* 2 n) ?\s) "[r]: /u"))
    ('scan-quotes
     ;; Each child must see a definition after removing just one prefix.
     (mapconcat (lambda (i)
                  (concat (djot-bench-depth--repeat i "> ")
                          (format "[r]: /%d" i)))
                (number-sequence 1 n) "\n"))
    ('scan-note-lists
     (concat (mapconcat (lambda (i)
                          (let ((pad (make-string (* 2 i) ?\s)))
                            (concat pad (format "[^%d]:\n" i) pad " - a\n\n")))
                        (number-sequence 0 (1- n)) "")
             (make-string (* 2 n) ?\s) "[^end]: x"))
    ('scan-notes
     (concat (mapconcat (lambda (i) (format "[^%d]: " i))
                        (number-sequence 1 n) "")
             "x"))
    ((or 'mixed-lists 'definitions 'note-body)
     (concat
      (when (eq family 'note-body) "A[^n]\n\n[^n]:\n")
      (mapconcat (lambda (i)
                   (concat (when (eq family 'note-body) " ")
                           (make-string (* 2 i) ?\s)
                           (cond ((eq family 'definitions) ": term")
                                 ((zerop (% i 2)) "- a")
                                 (t "1. a"))))
                 (number-sequence 0 (1- n)) "\n\n")
      "\n\n" (make-string (1+ (* 2 n)) ?\s) "x"))
    ('quotes
     (concat (mapconcat (lambda (i)
                          (let ((prefix (djot-bench-depth--repeat i "> ")))
                            (concat prefix "a\n" prefix "\n")))
                        (number-sequence 1 (1- n)) "")
             (djot-bench-depth--repeat n "> ") "x"))
    ('mixed-blocks
     (concat (mapconcat (lambda (i)
                          (let ((prefix (djot-bench-depth--repeat i "  > ")))
                            (concat prefix "- > a\n" prefix "  >\n")))
                        (number-sequence 0 (- n 2)) "")
             (djot-bench-depth--repeat (1- n) "  > ") "- > x"))
    ('list-code
     (let ((pad (make-string (* 2 n) ?\s)))
       (concat (djot-bench-depth--repeat n "- ") "~~~\n"
               pad "x\n" pad "~~~")))
    ('div-code
     (concat (djot-bench-depth--repeat n "::: note\n")
             "~~~\n:::\n~~~\n" (djot-bench-depth--repeat n ":::\n")))
    ('mixed-prefixes (concat (djot-bench-depth--repeat n "- > ") "x"))
    (_ (error "Unknown family %s" family))))

(defun djot-bench-depth--check-scan (family n parser)
  "Check that PARSER reached the last declaration for FAMILY at N."
  (let* ((ctx (if (fboundp 'djot-parser--ctx)
                  (djot-parser--ctx parser)
                (aref parser 4)))
         (notes (djot--ctx-footnotes ctx))
         (url (car (gethash "r" (djot--ctx-links ctx)))))
    (unless (pcase family
              ('scan-lists (equal url "/u"))
              ('scan-quotes (equal url (format "/%d" n)))
              ('scan-note-lists (and (= (hash-table-count notes) (1+ n))
                                     (gethash "end" notes)))
              ('scan-notes (let ((body (gethash (number-to-string n) notes)))
                             (and (= (hash-table-count notes) n)
                                  (vectorp body) (> (length body) 0)))))
      (error "Missing declaration in %s at %d" family n))))

(defun djot-bench-depth--check-blocks (family n events)
  "Check the actual nesting in EVENTS for FAMILY at N."
  (let ((depth 0)
        (expected (if (memq family '(mixed-blocks mixed-prefixes)) (* 2 n) n))
        (leaf (pcase family ('list-code "x\n") ('div-code ":::\n") (_ "x")))
        found)
    (dolist (event events)
      (cond ((memq (cadr event) '(list blockquote div))
             (setq depth (+ depth (if (eq (car event) 'start) 1 -1))))
            ((and (eq (car event) 'str) (equal (cadr event) leaf))
             (setq found depth))))
    (unless (and (zerop depth) (equal found expected)
                 (pcase family
                   ('definitions
                    (member '(start definition nil nil) events))
                   ('note-body
                    (member '(start footnote-section nil nil) events))
                   ((or 'list-code 'div-code)
                    (member '(end code-block) events))
                   (_ t)))
      (error "Unexpected structure in %s at %d (leaf %s)" family n found))))

(defun djot-bench-depth--probe (family n limit)
  "Return the nesting error at LIMIT for FAMILY at N, or nil on success."
  (let* ((doc (djot-bench-depth-input family n))
         (scan (string-prefix-p "scan-" (symbol-name family)))
         (result
          (condition-case err
              (let ((max-lisp-eval-depth limit))
                (if scan (djot-parser-create doc) (djot-parse doc)))
            (error
             (if (or (eq (car err) 'excessive-lisp-nesting)
                     (string-match-p "max-lisp-eval-depth"
                                     (error-message-string err)))
                 (car err)
               (signal (car err) (cdr err)))))))
    (cond ((and result (symbolp result)) result)
          (scan (djot-bench-depth--check-scan family n result))
          (t (djot-bench-depth--check-blocks family n result)))))

(defconst djot-bench-depth--cases
  '((scan-lists 19 126) (scan-quotes 27 189) (scan-note-lists 10 63)
    (mixed-lists 15 95) (definitions 13 95) (quotes 26 126)
    (mixed-blocks 13 76) (note-body 15 94) (list-code 15 95)
    (scan-notes) (div-code) (mixed-prefixes))
  "First source and bytecode failures at limit 400 on a9f4d77.
Controls have no recorded failures.")

(defun djot-bench-depth-check ()
  "Require old failures and larger inputs to pass at limit 400.
Probe selected depths to keep the exhaustive sweep out of CI."
  (princ (format "Emacs %s  %s  limit=400\n"
                 emacs-version (symbol-file 'djot-parse)))
  (dolist (spec djot-bench-depth--cases)
    (let ((depths (if (cdr spec) (append (cdr spec) '(256)) '(1024))))
      (dolist (n depths)
        (when (djot-bench-depth--probe (car spec) n 400)
          (error "Evaluation depth exceeded for %s at %d" (car spec) n)))
      (princ (format "%-18s passed %S\n" (car spec) depths)))))

(defun djot-bench-depth (&optional limit)
  "Report first failures with evaluation depth LIMIT, default 400.
Sweep by one for recursive paths.  Sample controls at powers of two."
  (setq limit (or limit 400))
  (princ (format "Emacs %s  %s  limit=%d\n"
                 emacs-version (symbol-file 'djot-parse) limit))
  (princ "Family              Last-ok  Failed  Condition\n")
  (dolist (spec djot-bench-depth--cases)
    (let ((family (car spec)) (control (null (cdr spec)))
          (n 1) (last-ok 0) failure)
      (while (and (<= n (if control 1024 256))
                  (not (setq failure (djot-bench-depth--probe family n limit))))
        (setq last-ok n n (if control (* n 2) (1+ n))))
      (princ (format "%-18s %7d %7s  %s\n" family last-ok
                     (if failure n "-") (or failure "-"))))))

;;; bench-depth.el ends here
