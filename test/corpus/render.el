;;; render.el --- Compare Djot renderers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; The driver loads the selected renderer before this file.  Early
;; revisions defined both functions in djot.el itself.

;;; Code:

(require 'djot)

(declare-function djot-render-html "djot-html" (source &optional options))

(defun djot-corpus--render-events (events)
  "Render EVENTS on both older and unified `djot-render-html' revisions."
  (if (fboundp 'djot-events-to-html)
      (funcall 'djot-events-to-html events)
    (djot-render-html events)))

(defun djot-corpus-render ()
  "Read input and output paths from the remaining batch arguments.
Replace each input string with the HTML agreed on by both renderers."
  (let* ((input (pop command-line-args-left))
         (output (pop command-line-args-left))
         (coding-system-for-read 'utf-8-unix)
         (coding-system-for-write 'utf-8-unix)
         (gc-cons-threshold (* 64 1024 1024))
         (docs (with-temp-buffer
                 (insert-file-contents input)
                 (json-parse-buffer :array-type 'array))))
    (dotimes (i (length docs))
      (let* ((source (aref docs i))
             (html (djot-render-html source)))
        (unless (equal html (djot-corpus--render-events (djot-parse source)))
          (error "Rendering paths disagree on case %d" (1+ i)))
        (aset docs i html)))
    (with-temp-file output
      (insert (json-serialize docs)))
    (message "Emacs %s: both paths agree on %d cases"
             emacs-version (length docs))))

(defun djot-corpus-stream ()
  "Render one JSON array per line for reduction, until a blank line.
The final results are verified separately with both rendering paths."
  (let ((coding-system-for-read 'utf-8-unix)
        (coding-system-for-write 'utf-8-unix)
        (gc-cons-threshold (* 64 1024 1024))
        line)
    (while (not (string-empty-p (setq line (read-string ""))))
      (let ((docs (json-parse-string line :array-type 'array)))
        (dotimes (i (length docs))
          (aset docs i (djot-render-html (aref docs i))))
        (princ (json-serialize docs))
        (terpri)))))

(provide 'djot-corpus-render)
;;; render.el ends here
