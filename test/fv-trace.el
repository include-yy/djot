;;; fv-trace.el --- Trace Djot entries per ERT test -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Load test/coverage.el first in a fresh batch Emacs.  Supply an output
;; file followed by the four core sources and the offline ERT suites.
;; Use the existing source probes for all four files.  Their denominator
;; includes explicit clause bodies, not every decision in the program.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'json)

(defvar djot-cov--sites)
(defvar djot-cov--hits)
(defvar djot-cov--index)
(declare-function djot-cov--load "coverage" (file))

(defun djot-fv-trace--rows (loaded hits)
  "Group source probes by function, separating LOADED counts from ERT HITS."
  (let ((i 0) rows row)
    (dolist (site djot-cov--sites)
      (pcase-let ((`(,location ,kind ,form) site))
        (if (eq kind 'defun)
            (progn
              (unless (string-match "\\`\\(.+\\):\\([0-9]+\\) \\[" location)
                (error "Malformed coverage location %s" location))
              (setq row
                    (list :name form :file (match-string 1 location)
                          :line (string-to-number (match-string 2 location))
                          :tests (vconcat (nreverse (aref hits i)))
                          :load (if (> (aref loaded i) 0) t :false)
                          :branches 0 :covered 0 :missed nil))
              (push row rows))
          (cl-incf (plist-get row :branches))
          (if (aref hits i)
              (cl-incf (plist-get row :covered))
            (push (format "%s %s" kind form) (plist-get row :missed)))))
      (cl-incf i))
    (dolist (entry rows)
      (setf (plist-get entry :missed)
            (vconcat (nreverse (plist-get entry :missed)))))
    (vconcat (nreverse rows))))

(defun djot-fv-trace--collect ()
  "Return a trace only after a successful offline ERT run."
  (let* ((loaded djot-cov--hits)
         (djot-cov--hits (make-vector djot-cov--index 0))
         (hits (make-vector djot-cov--index nil))
         names failures
         (listener
          (lambda (event &rest args)
            (pcase event
              ('test-started (fillarray djot-cov--hits 0))
              ('test-ended
               (let ((name (symbol-name (ert-test-name (cadr args))))
                     (result (caddr args))
                     (i 0))
                 (unless (ert-test-passed-p result)
                   (push (list name (type-of result)
                               (when (ert-test-result-with-condition-p result)
                                 (ert-test-result-with-condition-condition
                                  result)))
                         failures))
                 (push name names)
                 (dolist (site djot-cov--sites)
                   (when (> (aref djot-cov--hits i) 0)
                     (if (eq (cadr site) 'defun)
                         (push name (aref hits i))
                       (aset hits i t)))
                   (cl-incf i)))))))
         (stats (ert-run-tests '(not (member djot-spec-differential))
                               listener)))
    (when (or failures (null names) (/= (length names) (ert-stats-total stats))
              (> (ert-stats-completed-unexpected stats) 0))
      (let ((print-length 10) (print-level 8) (print-circle t))
        (error "Incomplete ERT trace (%d/%d), failures %S"
               (length names) (ert-stats-total stats) (nreverse failures))))
    (list :emacs emacs-version :tests (vconcat (nreverse names))
          :functions (djot-fv-trace--rows loaded hits))))

(defun djot-fv-trace-run ()
  "Write a UTF-8 trace for the sources in `command-line-args-left'."
  (unless (and noninteractive (not (featurep 'djot))
               (> (length command-line-args-left) 5))
    (error "Use fresh batch Emacs with OUTPUT, four core files and tests"))
  (let ((output (pop command-line-args-left))
        (djot-cov--sites nil) (djot-cov--index 0)
        (djot-cov--hits (make-vector 256 0))
        (coding-system-for-write 'utf-8-unix))
    (setenv "DJOT_GUIDE_STRICT" "1")
    (setenv "DJOT_TEST_DIR" nil)
    (dotimes (_ 4)
      (djot-cov--load (file-relative-name (pop command-line-args-left))))
    (while command-line-args-left (load-file (pop command-line-args-left)))
    (setq djot-cov--sites (nreverse djot-cov--sites))
    (let ((report (djot-fv-trace--collect)))
      (with-temp-file output (insert (json-serialize report) "\n")))))

(provide 'djot-fv-trace)
;;; fv-trace.el ends here
