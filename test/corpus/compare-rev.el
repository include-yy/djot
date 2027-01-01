;;; compare-rev.el --- Capture Djot events and HTML -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Code:

(require 'djot)
(require 'djot-html)

(defun djot-corpus-compare-rev ()
  "Check both event and HTML paths and write two lines per input."
  (let* ((coding-system-for-read 'utf-8-unix)
         (coding-system-for-write 'utf-8-unix)
         (print-escape-newlines t)
         (print-length nil)
         (print-level nil)
         (print-circle nil)
         (gc-cons-threshold (* 64 1024 1024))
         (docs (with-temp-buffer
                 (insert-file-contents "docs.json")
                 (json-parse-buffer :array-type 'array))))
    (with-temp-file "events.txt"
      (dotimes (i (length docs))
        (let* ((doc (aref docs i))
               (events (djot-parse doc))
               (parser (djot-parser-create doc))
               (html (djot-render-html doc)))
          (dolist (event events)
            (unless (equal event (djot-parser-next parser))
              (error "Pull mismatch at input %d: %S" i doc)))
          (when (djot-parser-next parser)
            (error "Extra Pull event at input %d: %S" i doc))
          (unless (equal html
                         (if (fboundp 'djot-events-to-html)
                             (funcall 'djot-events-to-html events)
                           (djot-render-html events)))
            (error "HTML mismatch at input %d: %S" i doc))
          (insert (prin1-to-string events) "\n"
                  (prin1-to-string html) "\n"))))))

;;; compare-rev.el ends here
