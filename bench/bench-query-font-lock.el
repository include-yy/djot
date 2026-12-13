;;; bench-query-font-lock.el --- Q5 paint costs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Batch only.  Load query-font-lock and the E4 benchmark first.
;; Alternate order across runs.  Measure production JIT edits separately
;; from repeated full matcher calls on already indexed documents.

;;; Code:

(require 'djot-mode)
(require 'jit-lock)
(declare-function djot-q5--run "query-font-lock" (method fn))
(declare-function djot-copy--prepare "bench-copies" (site))
(declare-function djot-repaint--measure "bench-repaint" (n site phase))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-mode-test--faces "djot-mode-tests" ())
(declare-function djot-mode-test--fresh-faces "djot-mode-tests" ())

(defun djot-q5-bench--match (_)
  (with-silent-modifications
    (goto-char 1)
    (djot--font-lock-match (point-max))))

(defun djot-q5-bench--full (site)
  "Measure a warm matcher call without charging for clearing old faces."
  (with-temp-buffer
    (if (eq site 'article)
        (djot-copy--prepare 'intro)
      (dotimes (_ 1000) (insert "Edit *this* text with a [link](url).\n\n")))
    (djot-mode)
    (font-lock-ensure)
    (let ((expected (djot-mode-test--fresh-faces))
          (empty (djot-bench--event-allocations nil #'ignore))
          alloc times)
      (dotimes (i 8)
        (with-silent-modifications
          (remove-text-properties 1 (point-max) '(face nil)))
        (if (zerop i)
            (setq alloc (djot-bench--event-allocations
                         nil #'djot-q5-bench--match))
          (push (djot-bench--elapsed nil 1 #'djot-q5-bench--match nil) times))
        (unless (equal expected (djot-mode-test--faces))
          (error "Changed full paint in %s" site)))
      (princ (format "%s,0,%s,%d,full,0,%d,%.6f,%s\n"
                     emacs-version site (buffer-size) (buffer-size)
                     (nth 3 (sort times #'<))
                     (mapconcat (lambda (n)
                                  (number-to-string (- n (pop empty))))
                                alloc ","))))))

(defun djot-q5-bench--edits (site)
  "Reuse the E4 edit, trace and full-buffer reference checks."
  (with-temp-buffer
    (let ((n (if (eq site 'last) 3000 0)))
      (if (zerop n)
          (djot-copy--prepare site)
        (insert ": topic\n")
        (dotimes (_ n) (insert "\n  Edit *this* text with a [link](url).\n"))
        (goto-char 1)
        (search-forward "Edit " nil nil n))
      (djot-mode)
      (setq-local font-lock-mode t)
      (font-lock-mode-internal t)
      (unwind-protect
          (progn
            (font-lock-ensure)
            (dolist (phase '(paint whole))
              (djot-repaint--measure n site phase)))
        (font-lock-mode -1)))))

(defun djot-q5-bench ()
  "Compare row painters in both orders using DJOT_COPY_ARTICLE."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (princ (concat "run,method,emacs,paragraphs,site,chars,phase,notified,"
                   "painted,ms,conses,string_chars,vector_cells\n"))
    (dotimes (run 2)
      (dolist (method (if (zerop run) '(direct capture closure table)
                        '(table closure capture direct)))
        (let ((output
               (with-output-to-string
                 (djot-q5--run
                  method
                  (lambda ()
                    (dolist (site '(intro body last))
                      (djot-q5-bench--edits site))
                    (dolist (site '(article dense))
                      (djot-q5-bench--full site)))))))
          (dolist (line (split-string output "\n" t))
            (princ (format "%d,%s,%s\n" (1+ run) method line))))))))

;;; bench-query-font-lock.el ends here
