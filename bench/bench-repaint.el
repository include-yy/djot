;;; bench-repaint.el --- Paragraph repaint costs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run via repaint.py.  Measure the same edit with and without a refresh
;; before Font Lock, keeping its pending damage available in both cases.

;;; Code:

(require 'djot-mode)
(require 'djot-html nil t)
(require 'jit-lock)
(declare-function djot-copy--prepare "bench-copies" (name))
(declare-function djot-copy--undo "bench-copies" ())
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-mode-test--faces "djot-mode-tests" ())
(declare-function djot-mode-test--fresh-faces "djot-mode-tests" ())

(defun djot-repaint--run (phase)
  (unless (eq phase 'paint) (insert "x"))
  (if (eq phase 'index)
      (let ((case-fold-search nil)) (djot--edit-refresh))
    (font-lock-ensure (1- (point)) (point))))

(defun djot-repaint--trace (phase)
  "Count JIT notification and actual matcher characters outside timing."
  (let* ((old (djot-buffer-events)) (saved (copy-tree old t))
         (ctx (djot--cache-context djot--edit-cache)) (painted 0) notified
         (count (lambda (end) (setq painted (+ painted (- end (point))))))
         (notice (lambda (bounds)
                   (setq notified (- (cdr bounds) (car bounds)))
                   bounds)))
    (unwind-protect
        (progn
          (advice-add 'djot--font-lock-match :before count)
          (advice-add 'djot--font-lock-after-change :filter-return notice)
          (when (eq phase 'paint) (djot-repaint--run 'index))
          (djot-repaint--run phase))
      (advice-remove 'djot--font-lock-match count)
      (advice-remove 'djot--font-lock-after-change notice))
    (when (eq phase 'index) (djot-repaint--run 'paint))
    (let ((text (buffer-substring-no-properties 1 (point-max))))
      (unless (and (eq ctx (djot--cache-context djot--edit-cache))
                   (equal-including-properties (djot-buffer-events)
                                               (djot-parse text))
                   (equal (djot-events-to-html (djot-buffer-events))
                          (djot-render-html text))
                   (equal old saved)
                   (equal (djot-mode-test--faces)
                          (djot-mode-test--fresh-faces)))
        (error "Changed context, events, HTML, snapshot or faces")))
    (djot-copy--undo)
    (unless (equal old (djot-buffer-events)) (error "Undo failed"))
    (list notified painted)))

(defun djot-repaint--measure (n site phase)
  (let ((trace (djot-repaint--trace phase))
        (base (djot-bench--event-allocations nil #'ignore))
        alloc times)
    (dotimes (i 8)
      (when (eq phase 'paint) (djot-repaint--run 'index))
      (if (zerop i)
          (setq alloc (djot-bench--event-allocations phase #'djot-repaint--run))
        (push (djot-bench--elapsed phase 1 #'djot-repaint--run nil) times))
      (when (eq phase 'index) (djot-repaint--run 'paint))
      (djot-copy--undo))
    (princ (format "%s,%d,%s,%d,%s,%d,%d,%.6f,%s\n"
                   emacs-version n site (buffer-size) phase
                   (car trace) (cadr trace) (nth 3 (sort times #'<))
                   (mapconcat (lambda (x) (number-to-string (- x (pop base))))
                              alloc ",")))))

(defun djot-repaint-run ()
  "Compare first, middle and last paragraphs within a single definition."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (dolist (n '(0 10 100 1000 3000))
      (dolist (site (if (zerop n) '(intro body) '(first middle last)))
        (with-temp-buffer
          (if (zerop n)
              (djot-copy--prepare site)
            (insert ": topic\n")
            (dotimes (_ n)
              (insert "\n  Edit *this* text with a [link](url).\n"))
            (goto-char 1)
            (search-forward "Edit " nil nil
                            (pcase site
                              ('first 1) ('middle (1+ (/ n 2))) (_ n))))
          (djot-mode)
          (setq-local font-lock-mode t)
          (font-lock-mode-internal t)
          (unwind-protect
              (progn
                (font-lock-ensure)
                (dolist (phase '(index paint whole))
                  (djot-repaint--measure n site phase)))
            (font-lock-mode -1)))))))

(provide 'bench-repaint)
;;; bench-repaint.el ends here
