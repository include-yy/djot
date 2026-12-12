;;; bench-edit.el --- Djot editing workloads -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run with -Q --batch from the repository root.  Load djot,
;; djot-incremental and bench/bench-scaling.elc before this file.
;; The preview measurement runs the real buffer command in batch mode.

;;; Code:

(require 'djot-incremental)

(declare-function djot-bench--elapsed "bench-scaling"
                  (doc count operation prepare))
(declare-function djot-bench--event-allocations "bench-scaling" (doc operation))

(defun djot-edit-bench--unit ()
  "Read the pinned guide with the separators used by the 41-copy benchmark."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents "spec/djot/doc/syntax.md"))
    (concat (buffer-string) "\n\n")))

(defconst djot-edit-bench--targets
  '((paragraph "Most inline")
    (code-block "A level _two_ head")
    (list "- Backslash before")
    (blockquote "> This is a block quote")
    (table "| Marker")
    (heading "# Djot syntax")
    (split "Most inline" "\n\n"))
  "Block type, text preceding point and optional insertion instead of x.")

(defun djot-edit-bench--locate (start target)
  "Move to TARGET in the guide copy at START."
  (goto-char start)
  (search-forward (cadr target)))

(defun djot-edit-bench--check-preview ()
  "Check the displayed preview against independent HTML."
  (let ((preview (get-buffer "*djot-html*"))
        (html (djot-render-html (buffer-string))))
    (unless (equal html (with-current-buffer preview (buffer-string)))
      (error "Preview differs from full rendering"))))

(defun djot-edit-bench--trial (doc start allocate)
  "Exercise DOC at START, collecting allocation counts if ALLOCATE.
Otherwise measure elapsed time.  Each edit starts with the original text."
  (let* (rows
         (sample
          (lambda (name action &optional repeats)
            (let* ((before djot--edit-context)
                   (op (lambda (_) (funcall action)))
                   (result
                    (if allocate
                        (let ((base (djot-bench--event-allocations
                                     nil #'ignore)))
                          (mapcar (lambda (x) (- x (pop base)))
                                  (djot-bench--event-allocations nil op)))
                      (djot-bench--elapsed nil (or repeats 1) op nil))))
              (push (list name (not (eq before djot--edit-context)) result)
                    rows)))))
    ;; Only the editable-range index is needed for snapshots and previews.
    (with-temp-buffer
      (insert doc)
      (djot-edit-bench--locate start (car djot-edit-bench--targets))
      (funcall sample 'full #'djot-buffer-events)
      (funcall sample 'full-edit (lambda () (insert "x") (djot-buffer-events)))
      (delete-char -1)
      ;; Warm HTML mode and replace an existing preview in both paths.
      (djot-render-buffer)
      (funcall sample 'full-preview
               (lambda () (insert "x") (djot-render-buffer)))
      (djot-edit-bench--check-preview)
      (delete-char -1)
      (djot-incremental-mode 1)
      (funcall sample 'first-events #'djot-buffer-events)
      (let ((snapshot (djot-buffer-events)))
        (funcall sample 'repeat-events #'djot-buffer-events 5000)
        (unless (eq snapshot (djot-buffer-events)) (error "Cache miss")))
      (djot-render-buffer)
      (funcall sample 'preview (lambda () (insert "x") (djot-render-buffer)))
      (djot-edit-bench--check-preview))
    ;; Start with both indexes and separate refreshing one range from
    ;; assembling the public list.  Validate the other edit sites here.
    (with-temp-buffer
      (insert doc)
      (djot-incremental-mode 1)
      (djot-edit-bench--locate start (car djot-edit-bench--targets))
      (funcall sample 'first-block #'djot-block-at-point)
      (djot-buffer-events)
      (funcall sample 'repeat-block #'djot-block-at-point 5000)
      (dolist (target djot-edit-bench--targets)
        (djot-edit-bench--locate start target)
        (let ((kind (car target)))
          (unless (eq (if (eq kind 'split) 'paragraph kind)
                      (plist-get (djot-block-at-point) :type))
            (error "Unexpected block at %S" target))))
      (djot-edit-bench--locate start (car djot-edit-bench--targets))
      (funcall sample 'edit-block
               (lambda () (insert "x") (djot-block-at-point)))
      (when djot--edit-result (error "Block lookup materialized a snapshot"))
      (funcall sample 'assemble #'djot-buffer-events))
    ;; Start each snapshot edit with exactly one fresh range index.
    (dolist (target djot-edit-bench--targets)
      (with-temp-buffer
        (insert doc)
        (djot-incremental-mode 1)
        (djot-buffer-events)
        (djot-edit-bench--locate start target)
        (let ((kind (car target)) (text (or (nth 2 target) "x")))
          (funcall sample kind (lambda () (insert text) (djot-buffer-events)))
          (when (and allocate (not (equal (djot-buffer-events)
                                          (djot-parse (buffer-string)))))
            (error "Wrong snapshot after %s" kind)))))
    (nreverse rows)))

(defun djot-bench-edit (&optional copies)
  "Measure index creation, editing, queries and preview for COPIES of the guide.
Default to one, ten and 41 copies.  Collect five timings for each workload."
  (unless (and noninteractive (not (get-buffer "*djot-html*")))
    (error "Run in a fresh batch process without an existing preview"))
  (let ((unit (djot-edit-bench--unit))
        (gc-cons-threshold (* 64 1024 1024)))
    (princ (concat "Copies Bytes Action New-context Conses String-chars "
                   "Vector-cells Ms1 Ms2 Ms3 Ms4 Ms5\n"))
    (unwind-protect
        (dolist (n (or copies '(1 10 41)))
          (let* ((doc (apply #'concat (make-list n unit)))
                 (start (1+ (* (/ n 2) (length unit))))
                 (rows (djot-edit-bench--trial doc start t)))
            (dotimes (_ 5)
              (dolist (timing (djot-edit-bench--trial doc start nil))
                (let ((row (assq (car timing) rows)))
                  (unless (eq (cadr row) (cadr timing))
                    (error "Unstable path for %s" (car timing)))
                  (nconc row (list (nth 2 timing))))))
            (dolist (row rows)
              (princ (apply #'format
                            (concat "%d %d %s %s %d %d %d "
                                    "%.6f %.6f %.6f %.6f %.6f\n")
                            n (string-bytes doc) (car row) (cadr row)
                            (append (nth 2 row) (nthcdr 3 row)))))))
      (when (get-buffer "*djot-html*") (kill-buffer "*djot-html*")))))

;;;; Seeded edit replay

(defun djot-edit-bench--digest (events)
  "Fingerprint the complete EVENTS, including mutable string payloads."
  (let ((print-length nil) (print-level nil) (print-circle nil))
    (secure-hash 'sha256 (prin1-to-string events))))

(defun djot-edit-bench--change (draw)
  "Use DRAW to select a position and splice.  Return the edit description."
  (let* ((pieces ["x" "中文" " " "*" "[" "]" "\n" "\n\n" "# " "- " "> "
                  "~~~" "[^foo]" "[x][foo bar]" "{.c}" "|" "\\" "\t"])
         (action (funcall draw 3))
         (pos (+ (point-min) (funcall draw (buffer-size))))
         (end (if (zerop action) pos
                (min (point-max) (+ pos 1 (funcall draw 5)))))
         (text (if (= action 1) ""
                 (aref pieces (funcall draw (length pieces))))))
    (goto-char pos)
    (let ((kind (plist-get (djot-block-at-point) :type)))
      (delete-region pos end)
      (insert text)
      (list (or kind 'separator) pos (- end pos) text))))

(defun djot-edit-bench--replay (copies steps seed totals)
  "Check STEPS edits on COPIES of the syntax guide, recording TOTALS.
Use the Park-Miller generator with SEED for reproducible positions."
  (let* ((state seed)
         (draw (lambda (limit)
                 (setq state (% (* state 48271) 2147483647))
                 (% state limit))))
    (with-temp-buffer
      (insert (apply #'concat (make-list copies (djot-edit-bench--unit))))
      (djot-incremental-mode 1)
      (djot-block-at-point)
      (let* ((initial (djot-buffer-events))
             (saved (djot-edit-bench--digest initial))
             (previous initial) (digest saved)
             (local 0))
        (dotimes (i steps)
          (let ((old djot--edit-context)
                (edit (djot-edit-bench--change draw))
                block current)
            ;; Exercise both entry points for refreshing dirty ranges.
            (if (zerop (% i 2))
                (setq block (djot-block-at-point) current (djot-buffer-events))
              (setq current (djot-buffer-events) block (djot-block-at-point)))
            (let* ((doc (buffer-string))
                   (mismatch
                    (cond
                     ((not (equal current (djot-parse doc))) 'events)
                     ((not (equal block (let ((djot-incremental-mode nil))
                                          (djot-block-at-point)))) 'block)
                     ((not (equal (djot-events-to-html current)
                                  (djot-render-html doc))) 'html)
                     ((not (equal digest (djot-edit-bench--digest previous)))
                      'snapshot))))
              (when mismatch
                (error "%s mismatch: copies=%d seed=%d step=%d edit=%S"
                       mismatch copies seed (1+ i) edit)))
            (let* ((kind (car edit))
                   (counts (or (gethash kind totals)
                               (puthash kind (vector 0 0) totals)))
                   (path (if (eq old djot--edit-context) 0 1)))
              (when (zerop path) (setq local (1+ local)))
              (aset counts path (1+ (aref counts path))))
            (setq previous current digest (djot-edit-bench--digest current))))
        (djot-incremental-mode -1)
        (unless (equal saved (djot-edit-bench--digest initial))
          (error "Initial snapshot changed: copies=%d seed=%d" copies seed))
        (princ (format "%d %d %d %d %d\n"
                       copies seed steps local (- steps local)))))))

(defun djot-bench-edit-check (&optional cases)
  "Replay independent (COPIES STEPS SEED) triples from CASES."
  (let ((totals (make-hash-table :test 'eq))
        (gc-cons-threshold (* 64 1024 1024)))
    (princ "Copies Seed Steps Local Rebuild\n")
    (dolist (spec (or cases '((1 256 2601) (10 64 2610) (41 16 2641))))
      (djot-edit-bench--replay (car spec) (cadr spec) (nth 2 spec) totals))
    (princ "Original-block Local Rebuild\n")
    (maphash (lambda (kind count)
               (princ (format "%s %d %d\n" kind (aref count 0) (aref count 1))))
             totals)))

;;;; Timing a rebuild with and without the optional block index

(defun djot-bench-edit-rebuild ()
  "Measure how much of a list edit is spent releasing the old index."
  (let ((unit (djot-edit-bench--unit))
        (gc-cons-threshold (* 64 1024 1024)))
    (princ "Copies Blocks Markers Trial Total-ms Clear-ms\n")
    (dolist (n '(1 10 41))
      (dolist (blocks '(nil t))
        (with-temp-buffer
          (insert (apply #'concat (make-list n unit)))
          (djot-incremental-mode 1)
          (djot-edit-bench--locate (1+ (* (/ n 2) (length unit)))
                                   (assq 'list djot-edit-bench--targets))
          (when blocks (djot-block-at-point))
          (djot-buffer-events)
          (let* (clear-ms
                 (watch
                  (lambda (fn)
                    (let ((start (current-time)))
                      (prog1 (funcall fn)
                        (setq clear-ms (* 1000 (float-time
                                                 (time-since start)))))))))
            (unwind-protect
                (progn
                  (advice-add 'djot--edit-clear :around watch)
                  (dotimes (i 3)
                    (let* ((markers (* 2 (+ (length djot--edit-index)
                                            (length djot--edit-blocks))))
                           (edit (lambda (_)
                                   (insert "x")
                                   (djot-buffer-events)))
                           (ms (djot-bench--elapsed nil 1 edit nil)))
                      (princ (format "%d %s %d %d %.4f %.4f\n" n blocks
                                     markers (1+ i) ms (or clear-ms 0.0)))
                      (setq clear-ms nil))))
              (advice-remove 'djot--edit-clear watch))))))))

;;; bench-edit.el ends here
