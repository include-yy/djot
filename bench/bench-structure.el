;;; bench-structure.el --- Structural edit probes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run via structure.py with the real article and byte-compiled runtimes.

;;; Code:

(require 'djot-mode)
(require 'jit-lock)
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--repeat "bench-scaling" (n s))
(declare-function djot-copy--prepare "bench-copies" (name))
(declare-function djot-e3--check "bench-e3" (snapshot saved))
(declare-function djot-mode-test--faces "djot-mode-tests" ())
(declare-function djot-mode-test--fresh-faces "djot-mode-tests" ())

(defun djot-structure--prepare (site op)
  "Return the text to insert, or nil to join by deleting a blank line."
  (pcase site
    ((or 'intro 'body) (djot-copy--prepare site))
    ('dense
     (insert (djot-bench--repeat 1000 "Edit *this* paragraph.\n\n"))
     (goto-char 1)
     (search-forward "parag" nil nil 501))
    ('fence
     (insert "{.lisp}\n```\n(+ 1 2)\n```\n\n"
             (djot-bench--repeat 1000 "Edit *this* paragraph.\n\n"))
     (goto-char 1)
     (search-forward (pcase op ('attr ".l") ('close "2)\n`") (_ "(+ 1"))))
    ('dependencies
     (insert "First text\n\n# Heading\n\nSee [ref][] and note[^a]\n\n"
             "[ref]: /url\n\n[^a]: Alpha\n\n[^b]: Beta\n\n: term\n\n  second\n")
     (goto-char 1)
     (search-forward (pcase op ('heading "# Head") ('ref "/ur")
                       ('note "note[^") ('indent "term\n\n ")))))
  (pcase op
    ('join (insert "\n\n") nil)
    ('split "\n\n")
    ('line "\n")
    (_ "x")))

(defun djot-structure--edit (text)
  (if text (insert text) (delete-char -2))
  (font-lock-ensure (1- (point)) (1+ (point))))

(defun djot-structure--undo (text)
  (if text (delete-char (- (length text))) (insert "\n\n"))
  (font-lock-ensure (1- (point)) (1+ (point)))
  (sleep-for 0.001))

(defun djot-structure--trace (text)
  "Check the edit, its inverse and the original snapshot outside timing."
  (let* ((old (djot-buffer-events)) (saved (copy-tree old t))
         (ctx (djot--cache-context djot--edit-cache)) reads rebuilt
         (trace (lambda (beg end &optional purpose)
                  (push (format "%s[%d,%d)" (or purpose 'lines) beg end)
                        reads))))
    (unwind-protect
        (progn
          (advice-add 'djot--edit-lines :before trace)
          (djot-structure--edit text))
      (advice-remove 'djot--edit-lines trace))
    (setq rebuilt (if (eq ctx (djot--cache-context djot--edit-cache)) 0 1))
    (djot-e3--check old saved)
    (unless (equal (djot-mode-test--faces) (djot-mode-test--fresh-faces))
      (error "Changed faces after edit"))
    (djot-structure--undo text)
    (djot-e3--check old saved)
    (unless (and (equal (djot-buffer-events) saved)
                 (equal (djot-mode-test--faces) (djot-mode-test--fresh-faces)))
      (error "Undo failed"))
    (list rebuilt (string-join (nreverse reads) " "))))

(defun djot-structure--measure (site op text)
  (let* ((check (djot-structure--trace text))
         (base (djot-bench--event-allocations nil #'ignore))
         (alloc (djot-bench--event-allocations text #'djot-structure--edit))
         times)
    (djot-structure--undo text)
    (dotimes (_ 7)
      (push (djot-bench--elapsed text 1 #'djot-structure--edit nil) times)
      (djot-structure--undo text))
    (princ (format "%s,%s,%s,%d,%d,%d,%.6f,%s,\"%s\"\n"
                   emacs-version site op (buffer-size) (point) (car check)
                   (nth 3 (sort times #'<))
                   (mapconcat (lambda (n) (number-to-string (- n (pop base))))
                              alloc ",")
                   (cadr check)))))

(defun djot-structure-run ()
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (dolist (group '((intro type line split join) (body type line split)
                     (dense line split join) (fence type attr close)
                     (dependencies heading ref note indent)))
      (dolist (op (cdr group))
        (with-temp-buffer
          (let ((text (djot-structure--prepare (car group) op)))
            (djot-mode)
            (setq-local font-lock-mode t)
            (font-lock-mode-internal t)
            (unwind-protect
                (progn
                  (font-lock-ensure)
                  (djot-structure--measure (car group) op text))
              (font-lock-mode -1))))))))

(provide 'bench-structure)
;;; bench-structure.el ends here
