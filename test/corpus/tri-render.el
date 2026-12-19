;;; tri-render.el --- Compare Djot HTML paths -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Code:

(require 'djot)
(require 'djot-html)

(defun djot-tri-render ()
  "Read and write JSON arrays at the two remaining batch argument paths."
  (let* ((input (pop command-line-args-left))
         (output (pop command-line-args-left))
         (coding-system-for-read 'utf-8-unix)
         (coding-system-for-write 'utf-8-unix)
         (docs (with-temp-buffer
                 (insert-file-contents input)
                 (json-parse-buffer :array-type 'array))))
    (dotimes (i (length docs))
      (aset docs i
            (condition-case err
                (let* ((doc (aref docs i))
                       (pull (djot-render-html doc))
                       (full (djot-events-to-html (djot-parse doc))))
                  (if (equal pull full)
                      (vector "OK" pull)
                    (vector "ERR" (format "Pull %S vs full %S" pull full))))
              (error (vector "ERR" (error-message-string err))))))
    (with-temp-file output
      (insert (json-serialize docs)))))

;;; tri-render.el ends here
