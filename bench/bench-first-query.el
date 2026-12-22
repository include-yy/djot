;;; bench-first-query.el --- Preview and lookup -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run in private processes via first_query.py.  The deferred variant
;; retains each batch's end line and an existing event reference.

;;; Code:

(require 'djot-mode)
(require 'djot-html nil t)
(require 'jit-lock)
(declare-function djot-copy--prepare "bench-copies" (name))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--repeat "bench-scaling" (n s))

(defvar-local djot-query--plan nil)
(defvar djot-query--reads nil)
(defvar djot-query--text nil)

(defun djot-query--count (_beg _end &optional purpose)
  (when djot-query--reads
    (let ((i (pcase purpose ('source 1) ('paragraph 2) (_ 0))))
      (aset djot-query--reads i (1+ (aref djot-query--reads i))))))

(defun djot-query--slots ()
  "Count retained vector slots for block lookup, excluding shared events."
  (let* ((blocks (and djot--edit-cache (djot--cache-blocks djot--edit-cache)))
         (slots (+ (length blocks) (length djot-query--plan))))
    (mapc (lambda (row)
            (setq slots (+ slots (length row)))
            (when-let* ((items (djot--block-items row)))
              (setq slots (+ slots (* 5 (length items))))))
          blocks)
    (mapc (lambda (record)
            (when (vectorp record)
              (setq slots (+ slots 2 (* 5 (length (aref record 1)))))))
          djot-query--plan)
    slots))

(defun djot-query--run (op)
  (if (eq op 'pull)
      (djot-parser-next (djot-parser-create djot-query--text))
    (when (eq op 'paint-preview)
      (font-lock-ensure (point) (1+ (point))))
    (djot-events-to-html (djot-buffer-events))
    (pcase op
      ('preview-paint (font-lock-ensure (point) (1+ (point))))
      ((or 'preview-path 'edit-path 'split-path)
       (pcase op ('edit-path (insert "x")) ('split-path (insert "\n\n")))
       (djot-source-path-at-point)))))

(defun djot-query--verify (op)
  "Compare the final state with a fresh block-first read."
  (unless (eq op 'pull)
    (let* ((text (buffer-substring-no-properties 1 (point-max)))
           (pos (point)) (events (djot-buffer-events))
           (path (djot-source-path-at-point))
           (fresh (with-temp-buffer
                    (insert text)
                    (goto-char pos)
                    (djot-incremental-mode 1)
                    (list (djot-source-path-at-point)
                          (djot--cache-blocks djot--edit-cache)))))
      (unless (and (equal-including-properties events (djot-parse text))
                   (equal (djot-events-to-html events) (djot-render-html text))
                   (equal (car fresh) path)
                   ;; Local edits may leave lazy offsets in the block vector.
                   (or (eq op 'edit-path)
                       (equal (cadr fresh)
                              (djot--cache-blocks djot--edit-cache))))
        (error "Inconsistent result for %s" op)))))

(defun djot-query--case (site op)
  (let ((base (djot-bench--event-allocations nil #'ignore))
        times alloc trace)
    (dotimes (i 9)
      (with-temp-buffer
        (if (eq site 'dense)
            (progn
              (insert (djot-bench--repeat 1000 "Edit *this* paragraph.\n\n"))
              (goto-char 1)
              (search-forward "Edit " nil nil 501))
          (djot-copy--prepare site))
        (djot-mode)
        (setq-local font-lock-mode t)
        (font-lock-mode-internal t)
        (unwind-protect
            (let ((djot-query--text
                   (buffer-substring-no-properties 1 (point-max))))
              (cond
               ((zerop i)
                (let ((djot-query--reads (vector 0 0 0)))
                  (unwind-protect
                      (progn
                        (advice-add 'djot--edit-lines :before
                                    #'djot-query--count)
                        (djot-query--run op))
                    (advice-remove 'djot--edit-lines #'djot-query--count))
                  (setq trace
                        (append djot-query--reads
                                (list (djot-query--slots)
                                      (let ((paths (and djot--edit-cache
                                                        (djot--cache-paths
                                                         djot--edit-cache))))
                                        (if paths (hash-table-count paths)
                                          0)))))
                  (djot-query--verify op)))
               ((= i 1)
                (setq alloc (djot-bench--event-allocations
                             op #'djot-query--run)))
               (t
                (push (djot-bench--elapsed op 1 #'djot-query--run nil) times))))
          (font-lock-mode -1))))
    (princ (format "%s,%s,%s,%.6f,%s,%s\n"
                   emacs-version site op (nth 3 (sort times #'<))
                   (mapconcat (lambda (x) (number-to-string (- x (pop base))))
                              alloc ",")
                   (mapconcat #'number-to-string trace ",")))))

(defun djot-query-run ()
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (dolist (site '(intro body dense))
      (dolist (op '(pull preview preview-path preview-paint paint-preview
                    edit-path split-path))
        (unless (and (eq site 'body) (memq op '(pull preview)))
          (djot-query--case site op))))))

(provide 'bench-first-query)
;;; bench-first-query.el ends here
