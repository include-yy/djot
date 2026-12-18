;;; bench-query.el --- Q3 structural query costs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Load bench-scaling and the four offline query probes first.
;; Compare precompiled queries with hand-written scans on identical text.
;; Validate actual captures in a separate run before discarding output.

;;; Code:

(require 'djot-incremental)
(declare-function djot-audit--keys "query-audit" ())
(declare-function djot-q3--compile "query-execute" (query))
(declare-function djot-q3--map "query-execute" (plan fn &optional range))
(declare-function djot-q3--capture "query-execute" (plan &optional range))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--repeat "bench-scaling" (n s))

(defconst djot-bq--cases
  '((top (document heading) @title)
    (titles (heading) @title)
    (mixed (heading) @title (link) @link (strong) @bold (link strong) @direct)))

(defun djot-bq--direct (kind fn)
  "Specialized baseline for KIND, with whole-buffer caching enabled."
  (save-match-data
    (let ((case-fold-search nil))
      (djot--edit-refresh)
      (let ((blocks (djot--cache-blocks djot--edit-cache)))
        (dotimes (i (length blocks))
          (let* ((key (aref blocks i)) (type (aref key 3))
                 (nested (or (eq kind 'mixed)
                             (and (eq kind 'titles)
                                  (memq type '(blockquote div list
                                               footnote-definition))))))
            (when (or nested (eq type 'heading))
              (let* ((shift (cdr (djot--edit-locate blocks i t)))
                     (a (+ shift (aref key 0))) (b (+ shift (aref key 1))))
                (when (eq type 'heading) (funcall fn '@title type a b))
                (when nested
                  (if-let* ((items (djot--block-items key)))
                      (djot--map-source-blocks
                       a b (lambda (base data)
                             (djot-bq--rows kind fn base (cdr data)))
                       items a)
                    (let ((data (djot--source-data a b type key)))
                      (djot-bq--rows kind fn a (cdr data)))))))))))))

(defun djot-bq--rows (kind fn base rows)
  (dotimes (i (length rows))
    (let* ((row (aref rows i)) (type (aref row 2))
           (name (cond ((eq type 'heading) '@title)
                       ((not (eq kind 'mixed)) nil)
                       ((eq type 'link) '@link)
                       ((eq type 'strong) '@bold))))
      (when name
        (let ((a (+ base (aref row 0))) (b (+ base (aref row 1)))
              (parent (aref row 5)))
          (funcall fn name type a b)
          (when (and (eq type 'strong) parent
                     (eq (aref (aref rows parent) 2) 'link))
            (funcall fn '@direct type a b)))))))

(defun djot-bq--prepare (site)
  (if (eq site 'article)
      (let ((coding-system-for-read 'utf-8-unix))
        (insert-file-contents (getenv "DJOT_COPY_ARTICLE"))
        (goto-char 1)
        (forward-line 2)
        (forward-char 24))
    (insert (djot-bench--repeat
             100 (concat "# Heading\n\nEdit this [*link*](u) and *word*.\n\n"
                         "> ## Inside\n\n: term\n\n  More [text](x).\n\n")))
    (goto-char 1)
    (search-forward "Edit " nil nil 51))
  (djot-incremental-mode 1))

(defun djot-bq--case (site case state method)
  (let* ((kind (car case)) (plan (djot-q3--compile (cdr case)))
         (run (lambda (fn)
                (pcase method
                  ('direct (djot-bq--direct kind fn))
                  ('map (djot-q3--map plan fn))
                  ('collect (djot-q3--capture plan)))))
         (empty (djot-bench--event-allocations nil #'ignore))
         size hits units alloc times)
    (dotimes (i 9)
      (with-temp-buffer
        (djot-bq--prepare site)
        (unless (eq state 'cold) (funcall run #'ignore))
        (when (eq state 'edit) (insert "x"))
        (cond
         ((zerop i)
          (let* ((before (djot-audit--keys)) captures
                 (value (funcall run (lambda (name type a b)
                                       (push (list name type a b) captures))))
                 (actual (if (eq method 'collect) value (nreverse captures)))
                 (text (buffer-string)) expected)
            (setq size (length text) hits (length actual)
                  units (- (djot-audit--keys) before))
            (with-temp-buffer
              (insert text)
              (djot-incremental-mode 1)
              (djot-bq--direct kind (lambda (name type a b)
                                      (push (list name type a b) expected))))
            (unless (and (equal actual (nreverse expected))
                         (or (not (eq kind 'top)) (zerop (djot-audit--keys))))
              (error "Mismatch: %s %s %s %s" site kind state method))))
         ((= i 1)
          (setq alloc (djot-bench--event-allocations #'ignore run)))
         (t (push (djot-bench--elapsed #'ignore 1 run nil) times)))))
    (princ (format "%s,%s,%d,%s,%s,%s,%d,%d,%.6f,%s\n"
                   emacs-version site size kind state method hits units
                   (nth 3 (sort times #'<))
                   (mapconcat (lambda (n) (number-to-string (- n (pop empty))))
                              alloc ",")))))

(defun djot-bq-run ()
  "Measure one query per sample.  Exclude setup, plan creation and typing."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (princ (concat "emacs,site,chars,query,state,method,hits,new_keys,ms,"
                   "conses,string_chars,vector_cells\n"))
    (dolist (site (if (getenv "DJOT_COPY_ARTICLE") '(dense article) '(dense)))
      (dolist (case djot-bq--cases)
        (dolist (state '(cold repeat edit))
          (dolist (method '(direct map collect))
            (djot-bq--case site case state method)))))))

;;; bench-query.el ends here
