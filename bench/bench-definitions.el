;;; bench-definitions.el --- List editing costs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Load the runtime and bench-scaling.el first.  These cases use the
;; production mode and the same 1 KiB units as the E0 experiment.

;;; Code:

(require 'djot-mode)
(require 'jit-lock)

(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--repeat "bench-scaling" (n s))

(defun djot-def-bench--edit (_)
  (insert "x")
  (font-lock-ensure (1- (point)) (point)))

(defun djot-def-bench--undo ()
  (delete-char -1)
  (font-lock-ensure (1- (point)) (point))
  ;; JIT Lock queues redisplay timers for regions extended backwards.
  ;; Let them run outside timing instead of growing the batch timer list.
  (sleep-for 0.001))

(defun djot-def-bench--trace ()
  "Observe reads and repaint bounds separately from the timed edit."
  (let* ((reads 0) (source 0) (rebuilds 0) painted
         (paragraph (lambda (beg end _)
                      (setq reads (+ reads (- end beg)
                                     (if (eq (char-after end) ?\n) 1 0)))))
         (index (lambda (beg end &optional tag)
                  (when tag (setq source (+ source (- end beg))))))
         (rebuild (lambda (&rest _) (setq rebuilds (1+ rebuilds))))
         (bounds (lambda (result)
                   (setq painted (- (cddr result) (cadr result)))
                   result)))
    (unwind-protect
        (progn
          (advice-add 'djot--edit-paragraph :before paragraph)
          (advice-add 'djot--edit-parser :before index)
          (advice-add 'djot--edit-rebuild :before rebuild)
          (add-function :filter-return
                        (local 'font-lock-fontify-region-function) bounds)
          (djot-def-bench--edit nil))
      (remove-function (local 'font-lock-fontify-region-function) bounds)
      (advice-remove 'djot--edit-rebuild rebuild)
      (advice-remove 'djot--edit-parser index)
      (advice-remove 'djot--edit-paragraph paragraph))
    ;; Since E3 a warm paragraph can supply positions with no second read.
    (unless (and (zerop rebuilds) (> reads 0) painted)
      (error "Unexpected reads %S" (list rebuilds reads source painted)))
    (djot-def-bench--undo)
    (list reads source painted rebuilds)))

(defun djot-def-bench--site (name slot)
  "Measure NAME at zero-based SLOT after initial fontification."
  (goto-char (1+ (* slot 1024)))
  (search-forward "Edit *so")
  (let* ((block (djot-block-at-point))
         (trace (djot-def-bench--trace))
         (zero (djot-bench--event-allocations nil #'ignore))
         (alloc (djot-bench--event-allocations nil #'djot-def-bench--edit))
         times)
    (djot-def-bench--undo)
    (dotimes (_ 7)
      (push (djot-bench--elapsed nil 1 #'djot-def-bench--edit nil) times)
      (djot-def-bench--undo))
    (unless (equal block (djot-block-at-point))
      (error "Outer block did not recover"))
    (princ (format "%s,%d,%s,%.5f,%s,%s\n" emacs-version (buffer-size)
                   name (nth 3 (sort times #'<))
                   (mapconcat #'number-to-string trace ",")
                   (mapconcat (lambda (n) (number-to-string (- n (pop zero))))
                              alloc ",")))))

(defun djot-bench-definitions ()
  "Check the first, middle and last items and a standalone paragraph."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (princ (concat "emacs,bytes,site,ms,paragraph_chars,source_chars,"
                   "paint_chars,rebuilds,conses,string_chars,vector_cells\n"))
    (dolist (count '(10 100 1024 10240))
      (dolist (listp '(nil t))
        (with-temp-buffer
          (let* ((prefix (if listp ": topic\n\n  " ""))
                 (start (concat prefix "Edit *some* text "))
                 (unit (concat start (make-string (- 1022 (length start)) ?a)
                               "\n\n")))
            (insert (djot-bench--repeat count unit)))
          (djot-mode)
          (setq-local font-lock-mode t)
          (font-lock-mode-internal t)
          (unwind-protect
              (progn
                (font-lock-ensure)
                (when listp (djot-def-bench--site 'first 0))
                (djot-def-bench--site (if listp 'middle 'prose) (/ count 2))
                (when listp (djot-def-bench--site 'last (1- count))))
            (font-lock-mode -1)))))))

;;; bench-definitions.el ends here
