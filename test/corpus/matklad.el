;;; matklad.el --- Real document checks for djot.el -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run with test/corpus/matklad.py in a private batch process.

;;; Code:

(require 'djot-mode)
(require 'djot-html)
(require 'jit-lock)

(declare-function djot-test--source-check "djot-tests" (source))
(declare-function djot-mode-test--faces "djot-mode-tests" ())
(declare-function djot-mode-test--fresh-faces "djot-mode-tests" ())
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))

(defun djot-matklad--document (text)
  "Return (HTML BLOCKS CHUNKS) after checking TEXT and one real edit."
  (let ((html (djot-render-html text))
        (blocks (djot-test--source-check text))
        (chunks 0))
    (unless (and (equal html (djot-events-to-html (djot-parse text)))
                 (equal html (djot-events-to-html (djot-parser-create text))))
      (error "Full, event and Pull rendering disagree"))
    (with-temp-buffer
      (insert text)
      (djot-mode)
      (let ((end (point-max)))
        (while (> end 1)
          (let ((beg (max 1 (- end 197))))
            (font-lock-ensure beg end)
            (setq chunks (1+ chunks) end beg))))
      (unless (equal (djot-mode-test--faces) (djot-mode-test--fresh-faces))
        (error "Reverse chunks differ from whole-buffer highlighting"))
      (let ((old (djot-buffer-events)))
        (goto-char (1+ (/ (buffer-size) 2)))
        (insert "文")
        (font-lock-ensure (1- (point)) (point))
        (unless (and (equal (djot-buffer-events)
                            (djot-parse (buffer-substring-no-properties
                                         (point-min) (point-max))))
                     (equal old (djot-parse text))
                     (equal (djot-mode-test--faces)
                            (djot-mode-test--fresh-faces)))
          (error "Edited events, old snapshot or highlighting differ"))))
    (list html blocks chunks)))

(defun djot-matklad--allocate (phase action)
  "Measure ACTION separately from timing, subtracting the empty call."
  (let* ((base (djot-bench--event-allocations nil #'ignore))
         (counts (djot-bench--event-allocations nil action)))
    (princ (format "  %-12s %s\n" phase
                   (mapcar (lambda (x) (- x (pop base))) counts)))))

(defun djot-matklad--paint (_)
  (font-lock-ensure (1- (point)) (1+ (point))))

(defun djot-matklad--edit (text line column)
  "Measure one insertion at LINE and COLUMN with a fresh warm cache."
  (let ((gc-cons-threshold (* 64 1024 1024))
        (edit (lambda (_) (insert "x") (djot-matklad--paint nil)))
        times)
    (princ (format "L%d column %d (conses string-chars vector-cells)\n"
                   line column))
    (dotimes (pass 13)
      (with-temp-buffer
        (insert text)
        (djot-mode)
        (setq-local font-lock-mode t)
        (font-lock-mode-internal t)
        (unwind-protect
            (progn
              (font-lock-ensure)
              (goto-char 1)
              (forward-line (1- line))
              (forward-char column)
              (cond
               ((= pass 0)
                (djot-matklad--allocate 'insert (lambda (_) (insert "x")))
                (djot-matklad--allocate 'refresh
                                         (lambda (_) (djot-block-at-point)))
                (djot-matklad--allocate
                 'source (lambda (_) (djot-source-path-at-point)))
                (djot-matklad--allocate 'paint #'djot-matklad--paint))
               ((= pass 1) (djot-matklad--allocate 'whole edit))
               (t (push (djot-bench--elapsed nil 1 edit nil) times))))
          (font-lock-mode -1))))
    (princ (format "  median %.4f ms\n" (nth 5 (sort times #'<))))))

(defun djot-matklad-check ()
  "Check named documents and emit HTML in input order."
  (let* ((file (pop command-line-args-left))
         (output (pop command-line-args-left))
         (bench (equal (pop command-line-args-left) "bench"))
         (coding-system-for-read 'utf-8-unix)
         (coding-system-for-write 'utf-8-unix)
         (docs (with-temp-buffer
                 (insert-file-contents file)
                 (json-parse-buffer :array-type 'list)))
         (blocks 0) (chunks 0) results)
    (dolist (doc docs)
      (condition-case err
          (pcase-let ((`(,html ,count ,parts)
                       (djot-matklad--document (cadr doc))))
            (push html results)
            (setq blocks (+ blocks count) chunks (+ chunks parts)))
        (error (error "%s: %S" (car doc) err))))
    (with-temp-file output
      (insert (json-serialize (vconcat (nreverse results)))))
    (message "Emacs %s: %d blocks, %d reverse chunks, %d edits"
             emacs-version blocks chunks (length docs))
    (when bench
      (let ((sample (cadr (assoc "content/posts/2020-09-20-why-not-rust.dj"
                                 docs))))
        (djot-matklad--edit sample 3 24)
        (djot-matklad--edit sample 82 26)))))

;;; matklad.el ends here
