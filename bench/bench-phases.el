;;; bench-phases.el --- Split guide rendering time -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run via guide_history.py --phases in fresh batch processes.
;; Only time boundaries shared by all revisions.  Count finer-grained
;; operations in a separate pass, including any nested calls.

;;; Code:

(require 'djot)
(require 'djot-html nil t)

(declare-function djot-bench--elapsed "bench-scaling"
                  (doc count operation prepare))

(defun djot-phase--with-probes (probes run)
  "Call RUN with temporary PROBES, skipping helpers absent in old revisions."
  (unwind-protect
      (progn
        (dolist (spec probes)
          (when (fboundp (car spec))
            (advice-add (car spec) (cadr spec) (nth 2 spec))))
        (funcall run))
    (dolist (spec probes)
      (when (fboundp (car spec))
        (advice-remove (car spec) (nth 2 spec))))))

(defun djot-phase--counts (doc html)
  "Count calls during a direct render of DOC and check against HTML."
  (let ((phase 'blocks) (counts (make-hash-table :test 'equal))
        (inlines 0) (indexed 0) probes inputs)
    (dolist (name '(djot--prescan djot--parse-block-batch
                    djot--block-line-kind djot--text-end
                    djot--prescan-item djot--indented-end
                    djot--container-state djot--quote-body
                    djot--list-marker-match djot--table-row
                    djot--split-table-cells djot--table-caption
                    djot--parse-list djot--parse-table
                    djot--push-inlines djot--inline-pairs))
      ;; A repeated call count alone does not show that the stages
      ;; examined the very same source line.  Keep identities, not text.
      (let ((fn name)
            (seen (when (memq name '(djot--list-marker-match
                                     djot--split-table-cells djot--table-row))
                    (make-hash-table :test 'eq))))
        (when seen (push (cons fn seen) inputs))
        (push (list fn :before
                    (lambda (&rest args)
                      (let ((key (cons phase fn)))
                        (puthash key (1+ (gethash key counts 0)) counts))
                      (when seen
                        (let ((line (car args)))
                          (cond
                           ((eq phase 'scan) (puthash line 'first seen))
                           ((gethash line seen) (puthash line 'both seen)))))
                      (cond
                       ((eq fn 'djot--push-inlines)
                        (setq inlines (+ inlines (length (car args)))))
                       ((eq fn 'djot--inline-pairs)
                        (setq indexed (+ indexed (- (nth 2 args)
                                                    (nth 1 args))))))))
              probes)))
    (push (list 'djot-parser-create :around
                (lambda (fn text)
                  (setq phase 'scan)
                  (prog1 (funcall fn text) (setq phase 'blocks))))
          probes)
    (unless (equal html (djot-phase--with-probes
                         probes (lambda () (djot-render-html doc))))
      (error "Counting changed the rendered document"))
    (let ((rows (list (format "inline_chars=%d" inlines)
                      (format "pair_chars=%d" indexed))))
      (dolist (item inputs)
        (let ((name (substring (symbol-name (car item)) 6))
              (seen (cdr item)) (both 0))
          (maphash (lambda (_ tag)
                     (when (eq tag 'both) (setq both (1+ both))))
                   seen)
          (push (format "unique.%s=%d" name (hash-table-count seen)) rows)
          (push (format "shared.%s=%d" name both) rows)))
      (maphash (lambda (key n)
                 (push (format "%s.%s=%d" (car key)
                               (substring (symbol-name (cdr key)) 6) n)
                       rows))
               counts)
      (mapconcat #'identity (sort rows #'string<) ","))))

(defun djot-phase--trace (doc count html)
  "Measure COUNT direct renders of DOC with nested inline time removed.
Check the instrumented path against HTML before starting the clocks."
  (let ((scan 0.0) (blocks 0.0) (inline 0.0) (title 0.0) (pairs 0.0)
        (fills 0) scanning)
    (djot-phase--with-probes
     (list
      (list 'djot-parser-create :around
            (lambda (fn text)
              (setq scanning t)
              (let ((start (float-time)))
                (prog1 (funcall fn text)
                  (setq scan (+ scan (- (float-time) start))
                        scanning nil)))))
      (list 'djot--parser-refill :around
            (lambda (fn parser &optional lines)
              (setq fills (1+ fills))
              (let ((start (float-time)))
                (prog1 (funcall fn parser lines)
                  (setq blocks (+ blocks (- (float-time) start)))))))
      (list 'djot--push-inlines :around
            (lambda (fn &rest args)
              (let ((start (float-time)))
                (prog1 (apply fn args)
                  (let ((dt (- (float-time) start)))
                    (setq inline (+ inline dt))
                    (when scanning (setq title (+ title dt))))))))
      (list 'djot--inline-pairs :around
            (lambda (fn &rest args)
              (let ((start (float-time)))
                (prog1 (apply fn args)
                  (setq pairs (+ pairs (- (float-time) start))))))))
     (lambda ()
       (unless (equal html (djot-render-html doc))
         (error "Timing changed the rendered document"))
       (setq scan 0.0 blocks 0.0 inline 0.0 title 0.0 pairs 0.0 fills 0)
       (let* ((total (djot-bench--elapsed doc count #'djot-render-html nil))
              (scale (/ 1000.0 count)))
         ;; Creation and refills are disjoint.  Attribute their inline
         ;; children to a single bucket.  Pairs are a subset of that bucket.
         (list total (* scale (- scan title))
               (* scale (- blocks (- inline title))) (* scale inline)
               (- total (* scale (+ scan blocks)))
               (* scale title) (* scale pairs) (/ fills count)))))))

(defun djot-phase--guide (name doc)
  "Print clean controls and a matching trace for guide NAME with text DOC."
  (let* ((events (djot-parse doc))
         (html (djot-render-html doc))
         (count (max 4 (/ 80000 (string-bytes doc))))
         (calls (djot-phase--counts doc html))
         scans parses writes totals traces)
    (unless (equal html (djot-events-to-html events))
      (error "HTML paths disagree on %s" name))
    (dotimes (i 3)
      (let* ((scan (djot-bench--elapsed doc count #'djot-parser-create nil))
             (parse (djot-bench--elapsed doc count #'djot-parse nil))
             (write (djot-bench--elapsed
                     events count #'djot-events-to-html nil))
             (trace (when (= i 1) (djot-phase--trace doc count html)))
             (clean (djot-bench--elapsed doc count #'djot-render-html nil)))
        (push scan scans)
        (push parse parses)
        (push write writes)
        (push clean totals)
        (push (or trace (djot-phase--trace doc count html)) traces)))
    (princ (format "%s %d %d %d " name (string-bytes doc) count
                   (length events)))
    (dolist (control (list totals scans parses writes))
      (princ (format "%.7f " (cadr (sort control #'<)))))
    ;; Select the entire middle trace to preserve additivity.
    (dolist (value (cadr (sort traces (lambda (a b) (< (car a) (car b))))))
      (princ (format "%.7f " value)))
    (princ calls)
    (terpri)))

(defun djot-bench-phases ()
  "Report per-call milliseconds and operation counts for the pinned guides."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (princ (format "Emacs %s   %s\n" emacs-version (symbol-file 'djot-parse)))
    (princ (concat "guide bytes repeats events html_ms create_ms parse_ms "
                   "write_ms traced_ms scan_ms blocks_ms inline_ms emit_ms "
                   "title_ms pairs_ms refills calls\n"))
    (dolist (name '("quickstart-for-markdown-users" "cheatsheet" "syntax"))
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents (concat "spec/djot/doc/" name ".md")))
        (djot-phase--guide name (buffer-string))))))

;;; bench-phases.el ends here
