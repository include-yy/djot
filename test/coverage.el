;;; coverage.el --- Scan Djot branches offline -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run from the checkout root in a fresh batch Emacs with -f djot-cov-run.
;; Keep the S4 denominator: count explicit clause bodies and function
;; entries in the parser and cache, before macro expansion.  Report the
;; enclosing definition's line, not an inferred location for a subform.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defvar djot-cov--sites nil)
(defvar djot-cov--hits nil)
(defvar djot-cov--index 0)
(defvar djot-cov--location nil)

(defun djot-cov--probe (kind form)
  "Register KIND for FORM and return a counter increment."
  (let ((id djot-cov--index)
        (print-length 4)
        (print-level 3)
        (print-escape-newlines t))
    (push (list djot-cov--location kind (prin1-to-string form))
          djot-cov--sites)
    (when (= id (length djot-cov--hits))
      (setq djot-cov--hits (vconcat djot-cov--hits (make-vector id 0))))
    (setq djot-cov--index (1+ id))
    `(aset djot-cov--hits ,id (1+ (aref djot-cov--hits ,id)))))

(defun djot-cov--body (kind test body)
  "Count entry into BODY selected by TEST without changing its value."
  (cons (djot-cov--probe kind test)
        (mapcar #'djot-cov--walk (or body '(nil)))))

(defun djot-cov--if (head test then &rest otherwise)
  "Instrument the THEN and explicit OTHERWISE arms under HEAD and TEST."
  (let ((plain (eq head 'if)))
    `(,head ,(if plain (djot-cov--walk test) test)
            (progn ,@(djot-cov--body (if plain 'if-then 'if-let-then)
                                     test (list then)))
            ,@(when otherwise
                (djot-cov--body (if plain 'if-else 'if-let-else)
                                test otherwise)))))

(defun djot-cov--clause (kind clause)
  "Instrument CLAUSE of KIND, preserving patterns and bodyless cond."
  (let* ((test (car clause))
         (expr (if (eq kind 'cond) (djot-cov--walk test) test)))
    (cons expr (unless (and (eq kind 'cond) (null (cdr clause)))
                 (djot-cov--body kind test (cdr clause))))))

(defun djot-cov--binding (binding)
  "Walk the initializer of BINDING, leaving the variable untouched."
  (if (consp binding)
      (cons (car binding) (mapcar #'djot-cov--walk (cdr binding)))
    binding))

(defun djot-cov--walk (form)
  "Rewrite the subset of FORM measured by the S4 source scanner."
  (if (not (and (consp form) (symbolp (car form)))) form
    (let ((head (car form)) (tail (cdr form)))
      (pcase head
        ;; Do not walk data, declarations, places or loop syntax.
        ((or 'quote 'function '\` 'declare 'interactive 'setq 'setf
             'cl-incf 'cl-decf 'push 'pop 'cl-loop 'cl-destructuring-bind)
         form)
        ((or 'if 'if-let*) (apply #'djot-cov--if form))
        ((or 'when 'unless 'when-let* 'and-let*)
         (let ((test (car tail)))
           (if (and (eq head 'and-let*) (null (cdr tail))) form
             (cl-list* head
                       (if (memq head '(when unless))
                           (djot-cov--walk test) test)
                       (djot-cov--body head test (cdr tail))))))
        ('cond
         (cons head (mapcar (lambda (c) (djot-cov--clause 'cond c)) tail)))
        ((or 'pcase 'pcase-exhaustive)
         (cl-list* head (djot-cov--walk (car tail))
                   (mapcar (lambda (c) (djot-cov--clause 'pcase c))
                           (cdr tail))))
        ('condition-case
         (cl-list* head (car tail) (djot-cov--walk (cadr tail))
                   (mapcar (lambda (c) (djot-cov--clause 'handler c))
                           (cddr tail))))
        ((or 'let 'let*)
         (cl-list* head (mapcar #'djot-cov--binding (car tail))
                   (mapcar #'djot-cov--walk (cdr tail))))
        ((or 'lambda 'cl-letf 'dolist 'dotimes 'pcase-let 'pcase-let*)
         (cl-list* head (car tail) (mapcar #'djot-cov--walk (cdr tail))))
        ('oclosure-lambda
         (cl-list* head (car tail) (cadr tail)
                   (mapcar #'djot-cov--walk (cddr tail))))
        (_ (cons head (mapcar #'djot-cov--walk tail)))))))

(defun djot-cov--definition (form file line)
  "Instrument a top-level definition FORM in FILE at LINE."
  (let* ((name (cadr form))
         (djot-cov--location (format "%s:%d [%s]" file line name))
         (body (nthcdr 3 form))
         prefix)
    (when (and (stringp (car body)) (cdr body))
      (push (pop body) prefix))
    (while (and (consp (car body)) (memq (caar body) '(declare interactive)))
      (push (pop body) prefix))
    (append (take 3 form) (nreverse prefix)
            (djot-cov--body 'defun name body))))

(defun djot-cov--load (file)
  "Read FILE as lexical source, rejecting truncated forms."
  (let ((load-file-name (expand-file-name file)))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (while (progn
               (skip-chars-forward " \t\n\r")
               (while (looking-at-p ";")
                 (forward-line 1)
                 (skip-chars-forward " \t\n\r"))
               (not (eobp)))
        (let* ((line (line-number-at-pos))
               (form (read (current-buffer))))
          (eval (if (memq (car-safe form) '(defun defsubst))
                    (djot-cov--definition form file line)
                  form)
                t))))))

(defun djot-cov--report (functions loaded)
  "Report ERT hits for FUNCTIONS or branches, with LOADED counts separate."
  (let ((id 0) (total 0) missed load-only)
    (dolist (site djot-cov--sites)
      (when (eq functions (eq (cadr site) 'defun))
        (setq total (1+ total))
        (when (zerop (aref djot-cov--hits id))
          (if (zerop (aref loaded id))
              (push site missed)
            (push site load-only))))
      (setq id (1+ id)))
    (when (zerop total) (error "No coverage sites found"))
    (let ((hit (- total (length missed) (length load-only))))
      (princ (format "%s: ERT %d/%d (%.1f%%), load only %d, missed %d\n"
                     (if functions "FUNCTIONS" "BRANCHES") hit total
                     (/ (* 100.0 hit) total) (length load-only)
                     (length missed))))
    (dolist (site (nreverse load-only))
      (princ (apply #'format "  LOAD ONLY %s (%s) %s\n" site)))
    (dolist (site (nreverse missed))
      (princ (apply #'format "  MISS %s (%s) %s\n" site)))))

(defun djot-cov-run ()
  "Run offline ERT on instrumented sources in a fresh batch Emacs."
  (unless (and noninteractive (not (featurep 'djot)))
    (error "Use a fresh batch Emacs without Djot loaded"))
  (setenv "DJOT_TEST_DIR" nil)
  (setenv "DJOT_GUIDE_STRICT" "1")
  (let ((djot-cov--sites nil)
        (djot-cov--index 0)
        (djot-cov--hits (make-vector 256 0))
        (coding-system-for-write 'utf-8-unix))
    (djot-cov--load "djot.el")
    (load-file "djot-html.el")
    (djot-cov--load "djot-incremental.el")
    (dolist (sub '("djot-mode-base.el" "djot-mode-outline.el"
                   "djot-mode-nav.el" "djot-mode-edit.el"
                   "djot-mode-blocks.el" "djot-mode.el"))
      (load-file sub))
    (dolist (suite '("tests" "mode-tests" "mode-font-lock-tests"
                     "mode-outline-tests" "mode-nav-tests"
                     "mode-edit-tests" "mode-blocks-tests"
                     "spec" "guide" "invariants"
                     "fv" "fv-prefix" "fv-attrs" "fv-stack" "fv-inline"
                     "fv-text" "fv-index" "fv-edits" "fv-events" "fv-cost"))
      (load-file (format "test/djot-%s.el" suite)))
    (setq djot-cov--sites (nreverse djot-cov--sites))
    (let* ((loaded djot-cov--hits)
           (djot-cov--hits (make-vector djot-cov--index 0))
           (selector '(not (member djot-spec-differential)))
           (stats (ert-run-tests-batch selector))
           (failed (ert-stats-completed-unexpected stats)))
      (princ (format "ERT unexpected: %d\n" failed))
      (djot-cov--report t loaded)
      (djot-cov--report nil loaded)
      (unless (zerop failed) (kill-emacs 1)))))

;;; coverage.el ends here
