;;; bench-edit.el --- Djot editing workloads -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run with -Q --batch from the repository root.  Load djot,
;; djot-incremental and bench/bench-scaling.elc before this file.
;; The preview measurement runs the real buffer command in batch mode.

;;; Code:

(require 'djot-incremental)
(require 'djot-html)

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
            (let* ((before (and djot--edit-cache
                                (djot--cache-context djot--edit-cache)))
                   (op (lambda (_) (funcall action)))
                   (result
                    (if allocate
                        (let ((base (djot-bench--event-allocations
                                     nil #'ignore)))
                          (mapcar (lambda (x) (- x (pop base)))
                                  (djot-bench--event-allocations nil op)))
                      (djot-bench--elapsed nil (or repeats 1) op nil))))
              (push (list name
                          (not (eq before
                                   (and djot--edit-cache
                                        (djot--cache-context
                                         djot--edit-cache))))
                          result)
                    rows)))))
    ;; Start with an event snapshot before any explicit block query.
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
      (when (and djot--edit-cache (djot--cache-result djot--edit-cache))
        (error "Block lookup materialized a snapshot"))
      (funcall sample 'assemble #'djot-buffer-events))
    ;; Start each snapshot edit with a fresh pair of indexes.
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
          (let ((old (and djot--edit-cache
                          (djot--cache-context djot--edit-cache)))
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
                   (path (if (eq old (and djot--edit-cache
                                          (djot--cache-context
                                           djot--edit-cache)))
                             0 1)))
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

;;;; Timing a rebuild after a block lookup or an event snapshot

(defun djot-edit-bench--markers ()
  "Count actual index markers for comparisons with older parsers."
  (let ((count 0) (cache djot--edit-cache))
    (when cache
      (dolist (index (list (djot--cache-index cache)
                           (djot--cache-blocks cache)))
        (mapc (lambda (entry)
                (dotimes (i 2)
                  (when (markerp (aref entry i)) (setq count (1+ count)))))
              index)))
    count))

(defun djot-bench-edit-rebuild ()
  "Measure how much of a list edit is spent releasing the old index."
  (let ((unit (djot-edit-bench--unit))
        (gc-cons-threshold (* 64 1024 1024)))
    (princ "Copies Block-first Markers Trial Total-ms Clear-ms\n")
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
                    (let* ((markers (djot-edit-bench--markers))
                           (edit (lambda (_)
                                   (insert "x")
                                   (djot-buffer-events)))
                           (ms (djot-bench--elapsed nil 1 edit nil)))
                      (princ (format "%d %s %d %d %.4f %.4f\n" n blocks
                                     markers (1+ i) ms (or clear-ms 0.0)))
                      (setq clear-ms nil))))
              (advice-remove 'djot--edit-clear watch))))))))

(defun djot-edit-bench--ms (start end)
  "Return elapsed milliseconds between START and END."
  (* 1000 (float-time (time-subtract end start))))

(defun djot-bench-edit-followup ()
  "Measure rebuilding, the next query, mode shutdown and a final collection.
Use the caller's GC policy.  Report milliseconds for the 41-copy workload."
  (let* ((unit (djot-edit-bench--unit))
         (doc (apply #'concat (make-list 41 unit))))
    (princ "Trial Rebuild-ms GCs GC-ms Next-ms Disable-ms Collect-ms\n")
    (dotimes (i 5)
      (with-temp-buffer
        (insert doc)
        (djot-incremental-mode 1)
        (djot-edit-bench--locate (1+ (* 20 (length unit)))
                                 (assq 'list djot-edit-bench--targets))
        (djot-block-at-point)
        (djot-buffer-events)
        (garbage-collect)
        (let* ((count gcs-done)
               (elapsed gc-elapsed)
               (start (current-time))
               (events (progn (insert "x") (djot-buffer-events)))
               (end (current-time))
               (gcs (- gcs-done count))
               (gc-ms (* 1000 (- gc-elapsed elapsed)))
               (query-start (current-time))
               (again (djot-buffer-events))
               (queried (current-time)))
          (djot-incremental-mode -1)
          (let ((disabled (current-time)))
            (unless (eq events again) (error "Unexpected cache miss"))
            (setq events nil again nil)
            (garbage-collect)
            (princ (format "%d %.4f %d %.4f %.4f %.4f %.4f\n"
                           (1+ i) (djot-edit-bench--ms start end) gcs gc-ms
                           (djot-edit-bench--ms query-start queried)
                           (djot-edit-bench--ms queried disabled)
                           (* 1000 (float-time (time-since disabled)))))))))))

(defun djot-bench-edit-bursts ()
  "Apply batches of 32 local edits before querying either index.
Paragraphs alternate with read-only lists so the indexes differ in size."
  (let ((state 125794) (count 0)
        (gc-cons-threshold (* 64 1024 1024)))
    (dolist (size '(6 31 64 255 512))
      (with-temp-buffer
        (insert
         (mapconcat (lambda (i)
                      (format "P%04d: Hello world!\n\n- item %d\n\n" i i))
                    (number-sequence 0 (1- size)) ""))
        (djot-incremental-mode 1)
        (djot-block-at-point)
        (let* ((old (djot-buffer-events))
               (digest (djot-edit-bench--digest old))
               (index (djot--cache-index djot--edit-cache)))
          (dotimes (batch 25)
            (dotimes (_ 32)
              (setq state (% (* 48271 state) 2147483647))
              (goto-char (point-min))
              (search-forward (format "P%04d: " (% state size)))
              (cond
               ((and (eq (char-after) ?x) (zerop (% state 3))) (delete-char 1))
               ((zerop (% state 2)) (insert-before-markers "x"))
               (t (insert "x中")))
              (setq count (1+ count)))
            (unless (and (equal (djot-buffer-events)
                                (djot-parse (buffer-string)))
                         (eq index (djot--cache-index djot--edit-cache)))
              (error "Snapshot mismatch or rebuild at %d/%d" size batch))
            (goto-char (point-min))
            (dotimes (i (* 2 size))
              (let* ((kind (if (zerop (% i 2)) 'paragraph 'list))
                     (expected (list :type kind :beg (point)
                                     :end (1+ (line-end-position)))))
                (unless (equal expected (djot-block-at-point))
                  (error "Block mismatch at %d/%d/%d" size batch i)))
              (forward-line 2)))
          (djot-incremental-mode -1)
          (unless (equal digest (djot-edit-bench--digest old))
            (error "Initial snapshot changed at size %d" size)))))
    (princ (format "Checked %d edits in batches of 32\n" count))))

(defun djot-edit-bench--table-splice (doc pos text)
  "Check one insertion of TEXT or a short deletion at POS in DOC.
Return non-nil if the original index survived."
  (with-temp-buffer
    (insert doc)
    (djot-incremental-mode 1)
    (goto-char pos)
    (djot-block-at-point)
    (let ((old (djot-buffer-events))
          (ctx (djot--cache-context djot--edit-cache)))
      (if (string-empty-p text)
          (delete-region pos (min (+ pos 2) (point-max)))
        (insert text))
      (let ((events (djot-buffer-events)) (source (buffer-string)))
        (unless (and (equal events (djot-parse source))
                     (equal (djot-events-to-html events)
                            (djot-render-html source))
                     (equal old (djot-parse doc)))
          (error "Table mismatch at %d inserting %S into %S" pos text doc)))
      (dolist (p (list pos (point) (max 1 (1- (point-max))) (point-max)))
        (goto-char p)
        (unless (equal (djot-block-at-point)
                       (let ((djot-incremental-mode nil))
                         (djot-block-at-point)))
          (error "Block mismatch at %d after %d %S in %S" p pos text doc)))
      (eq ctx (djot--cache-context djot--edit-cache)))))

(defun djot-bench-edit-tables ()
  "Replay independent edits at every position in and around pipe tables."
  (let ((gc-cons-threshold (* 64 1024 1024)) (local 0) (rebuilt 0))
    (dolist (doc (list "| A | B |\n|:-|-:|\n| C | D |"
                       (concat "Intro\n\n{.grid}\n|Head|\n|---|\n|a\\|b|\n\n"
                               "{.cap}\n^ Cap\n|more|\n\nNext")
                       (concat "| a | [x][r] |\r\n|`a|b`|[^n]|\r\n\r\n"
                               "[r]: /u\r\n[^n]: Hi")
                       "| first |\n\n| second |\n\n# *Later*"
                       "  |a|\n  |b|\n^ last\\ "
                       "[r]: /z\n\n|x|y|\n\n- tail"))
      (dotimes (i (1+ (length doc)))
        (dolist (text '("x" "" " " "\n" "|" "\\" "\\|" "`" "# " "x|y"
                        "[x][Later]" "[^n]" "\r\n" "[^z]" "中"))
          (if (djot-edit-bench--table-splice doc (1+ i) text)
              (setq local (1+ local))
            (setq rebuilt (1+ rebuilt))))))
    (princ (format "Table edits: %d local, %d rebuilt\n" local rebuilt))))

;;; bench-edit.el ends here
