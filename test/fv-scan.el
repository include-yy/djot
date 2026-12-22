;;; fv-scan.el --- Read forms for FV audit -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; The Python driver only needs symbols, integers and list structure.
;; Let the Emacs reader handle character literals, quoting and comments.
;; Do not load or macroexpand the inspected files in this pass.

;;; Code:

(require 'json)

(defun djot-fv-scan--tree (form)
  "Encode the relevant syntax of FORM without evaluating it."
  (cond
   ((symbolp form) (symbol-name form))
   ((integerp form) form)
   ((consp form)
    (let (items)
      (while (consp form)
        (push (djot-fv-scan--tree (pop form)) items))
      (unless (null form) (push (djot-fv-scan--tree form) items))
      (vconcat (nreverse items))))
   ;; Strings and literal vectors must not create call edges.
   (t :null)))

(defun djot-fv-scan--file (file)
  "Read top-level definitions in FILE and record their inclusive lines."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix)
          (read-circle nil)
          defs)
      (insert-file-contents file)
      (goto-char (point-min))
      (while (progn
               (skip-chars-forward " \t\r\n")
               (while (looking-at-p ";")
                 (forward-line 1)
                 (skip-chars-forward " \t\r\n"))
               (not (eobp)))
        (let* ((line (line-number-at-pos))
               (form (condition-case err (read (current-buffer))
                       (error (error "%s:%d: %S" file line err)))))
          (when (memq (car-safe form)
                      '(defun defsubst defmacro cl-defun cl-defmethod
                        define-minor-mode define-derived-mode ert-deftest
                        cl-defstruct oclosure-define defvar-local defvar))
            (push (vector line (line-number-at-pos)
                          (djot-fv-scan--tree form)) defs))))
      (list :file file :forms (vconcat (nreverse defs))))))

(defun djot-fv-scan-run ()
  "Write JSON to the first command-line argument for the remaining files."
  (let* ((out (pop command-line-args-left))
         (files (prog1 command-line-args-left
                  (setq command-line-args-left nil)))
         (coding-system-for-write 'utf-8-unix))
    (unless (and out files) (error "Expected output and input paths"))
    (with-temp-file out
      (insert (json-serialize
               (vconcat (mapcar #'djot-fv-scan--file files))) "\n"))))

(provide 'djot-fv-scan)
;;; fv-scan.el ends here
