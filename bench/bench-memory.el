;;; bench-memory.el --- Djot cache lifetimes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run from the repository root in a fresh batch process.  Use bytecode
;; for cumulative allocations and explicit source for the lifetime probes.
;; See docs/history/parser/cache-space.zh-CN.md for the commands and units.

;;; Code:

(require 'djot)
(require 'djot-incremental)

(defun djot-memory--guides (report)
  "Call REPORT with each guide's name and text."
  (dolist (name '("quickstart-for-markdown-users" "cheatsheet" "syntax"))
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (insert-file-contents (concat "spec/djot/doc/" name ".md")))
      (funcall report name (buffer-string)))))

(defun djot-bench-memory-allocations ()
  "Measure cumulative vector cells with and without pair indexing advice.
Older revisions without djot--inline-pairs only report the total."
  (princ (format "Emacs %s %s\n" emacs-version (symbol-file 'djot-parse)))
  (princ "Guide Bytes Vector-cells Index-calls Index-cells\n")
  (djot-memory--guides
   (lambda (name doc)
     (let* ((gc-cons-threshold (* 64 1024 1024))
            (calls 0) (cells 0)
            (measure
             (lambda (fn str start end)
               (let ((before (nth 2 (memory-use-counts))))
                 (prog1 (funcall fn str start end)
                   (setq calls (1+ calls)
                         cells (+ cells (- (nth 2 (memory-use-counts))
                                           before))))))))
       (djot-parse doc)
       (let* ((before (nth 2 (memory-use-counts)))
              (events (djot-parse doc))
              (total (- (nth 2 (memory-use-counts)) before)))
         (when (fboundp 'djot--inline-pairs)
           (unwind-protect
               (progn
                 (advice-add 'djot--inline-pairs :around measure)
                 (unless (equal events (djot-parse doc))
                   (error "Allocation probe changed %s" name)))
             (advice-remove 'djot--inline-pairs measure)))
         (princ (format "%s %d %d %d %d\n"
                        name (string-bytes doc) total calls cells)))))))

;;;; Temporary instrumentation of local state

(defvar djot-memory--weak)
(defvar djot-memory--peaks)

(defun djot-memory--peak (key value)
  "Record the largest VALUE seen for KEY."
  (when (> value (gethash key djot-memory--peaks 0))
    (puthash key value djot-memory--peaks)))

(defun djot-memory--track (object kind)
  "Observe OBJECT without keeping it alive.  KIND must not refer to it."
  (when object (puthash object kind djot-memory--weak)))

(defun djot-memory--remaining ()
  "Return counts of tracked objects still reachable after collection."
  (garbage-collect)
  (garbage-collect)
  (let (counts)
    (maphash (lambda (_ kind)
               (let ((entry (assq kind counts)))
                 (if entry (setcdr entry (1+ (cdr entry)))
                   (push (cons kind 1) counts))))
             djot-memory--weak)
    counts))

(defun djot-memory--probe (name anchor sample &optional before)
  "Copy NAME, inserting SAMPLE after ANCHOR or before it if BEFORE.
Read only the named definition from its source.  Fail if the insertion
point is missing or ambiguous.  Never write to the loaded file."
  (let ((file (symbol-file name)))
    (unless (and file (string-suffix-p ".el" file))
      (error "Load explicit source for %s" name))
    (with-temp-buffer
      (insert-file-contents file)
      (search-forward (concat "(defun " (symbol-name name) " "))
      (beginning-of-line)
      (let ((beg (point)))
        (read (current-buffer))
        (narrow-to-region beg (point)))
      (goto-char (point-min))
      (search-forward anchor)
      (when (save-excursion (search-forward anchor nil t))
        (error "Ambiguous probe in %s" name))
      (backward-char (length anchor))
      (unless before (read (current-buffer)))
      (insert "\n" (prin1-to-string sample) "\n")
      (goto-char (point-min))
      (let ((form (read (current-buffer))))
        (unless (eq (cadr form) name) (error "Unexpected source for %s" name))
        (eval (cons 'lambda (cddr form)) t)))))

(defun djot-memory--observe-pairs (pairs heads stack brackets replay)
  "Sample PAIRS, HEADS, STACK, BRACKETS and REPLAY at a token boundary."
  (unless (gethash heads djot-memory--weak)
    (djot-memory--track heads 'heads)
    (djot-memory--track pairs 'pairs)
    (djot-memory--track replay 'replay)
    (djot-memory--peak 'head-slots (length heads))
    (let ((live (djot-memory--remaining)))
      (dolist (kind '(pairs heads replay))
        (djot-memory--peak kind (or (cdr (assq kind live)) 0)))))
  (djot-memory--peak 'entries (hash-table-count pairs))
  (djot-memory--peak 'capacity (hash-table-size pairs))
  (djot-memory--peak 'brackets (length brackets))
  (unless (gethash (car replay) pairs)
    (djot-memory--peak 'failed (- (cdr replay) (car replay))))
  (djot-memory--track stack 'opener)
  (let ((depth 0) (slots 0))
    (while stack
      (setq depth (1+ depth) slots (+ slots (length stack))
            stack (aref stack 3)))
    (djot-memory--peak 'openers depth)
    (djot-memory--peak 'slots slots)))

(defun djot-memory--observe-labels (labels)
  "Count cached text as well as entries in LABELS."
  (djot-memory--track labels 'labels)
  (djot-memory--peak 'labels (hash-table-count labels))
  (let ((chars 0))
    (maphash (lambda (_ entry) (setq chars (+ chars (length (car entry)))))
             labels)
    (djot-memory--peak 'label-chars chars)))

(defvar djot-memory--probes)

(defun djot-memory--parse (doc)
  "Run the temporary probes on DOC and restore the original definitions."
  (unwind-protect
      (progn
        (dolist (probe djot-memory--probes)
          (advice-add (car probe) :override (cdr probe)))
        (djot-parse doc))
    (dolist (probe djot-memory--probes)
      (advice-remove (car probe) (cdr probe)))))

(defun djot-memory--inline (name doc)
  "Check DOC with probes and report logical high-water marks for NAME."
  (let* ((djot-memory--weak (make-hash-table :test 'eq :weakness 'key))
         (djot-memory--peaks (make-hash-table :test 'eq))
         (probes djot-memory--probes)
         events)
    ;; Keep the returned events alive, but not the probe's stack.
    (djot-memory--stage
     (lambda ()
       (let ((djot-memory--probes probes))
         (setq events (djot-memory--parse doc)))))
    (when-let* ((remaining (djot-memory--remaining)))
      (error "Retained after %s: %S" name remaining))
    (unless (equal events (djot-parse doc))
      (error "Probe changed events for %s" name))
    (princ (format "%s %d" name (string-bytes doc)))
    (dolist (key '(pairs heads head-slots replay entries capacity
                   openers slots brackets failed frames gaps
                   labels label-chars))
      (princ (format " %d" (gethash key djot-memory--peaks 0))))
    (princ (format " %d\n" (hash-table-count djot-memory--weak)))))

(defun djot-bench-memory-inline ()
  "Measure inline caches on the guides and isolated stress inputs."
  (let ((djot-memory--probes
         (list
          (cons 'djot--inline-pairs
                (djot-memory--probe
                 'djot--inline-pairs "(setq i after)"
                 '(djot-memory--observe-pairs
                   pairs heads stack brackets replay)))
          (cons 'djot--push-inlines
                (djot-memory--probe
                 'djot--push-inlines "(push (vector closer resume"
                 '(progn
                    (djot-memory--track (car frames) 'frame)
                    (djot-memory--peak 'gaps (length run-gaps))
                    (djot-memory--peak 'frames (length frames)))))
          (cons 'djot--finish-reference
                (djot-memory--probe
                 'djot--finish-reference "(puthash events"
                 '(djot-memory--observe-labels labels))))))
    (princ (concat "Input Bytes Tables Live-heads Head-slots Replay Pairs "
                   "Capacity Openers Slots Brackets Failed-span Frames "
                   "Gaps Labels Label-chars Retained\n"))
    (djot-memory--guides #'djot-memory--inline)
    (dolist (n '(128 256 512))
      (dolist (case '(("nested" "[a " "]{.s}")
                      ("unclosed" "[a " "")
                      ("references" "[a " "][]")
                      ("run" "*" "*")))
        (djot-memory--inline
         (format "%s-%d" (car case) n)
         (concat "a " (apply #'concat (make-list n (cadr case)))
                 "x" (apply #'concat (make-list n (nth 2 case))))))
      (djot-memory--inline
       (format "failed-%d" n)
       (concat "a {%" (apply #'concat (make-list n "a{b=")))))))

;;;; Buffer indexes

(defun djot-memory--entry-slots (entries)
  "Count vector cells in ENTRIES, excluding the outer sequence."
  (let ((slots 0))
    (mapc (lambda (entry) (setq slots (+ slots (length entry)))) entries)
    slots))

(defun djot-memory--index-size (&optional starts ranges blocks)
  "Account for old indexes plus STARTS and new RANGES and BLOCKS.
One index slot per entry, six slots per range, four per block.
During a rebuild the new entries still live in lists before edit-clear."
  (let* ((cache djot--edit-cache)
         (cur-idx (and cache (djot--cache-index cache)))
         (cur-blk (and cache (djot--cache-blocks cache)))
         (r (length cur-idx)) (b (length cur-blk))
         (cells (+ r b (djot-memory--entry-slots cur-idx)
                   (djot-memory--entry-slots cur-blk))))
    (djot-memory--peak 'cells (+ cells (length starts)
                                 (djot-memory--entry-slots ranges)
                                 (djot-memory--entry-slots blocks)))
    (djot-memory--peak 'entries (+ r b (length ranges) (length blocks)))
    cells))

(defun djot-memory--watch-index ()
  "Track cache roots and entries, checking integer bounds and lazy shifts."
  (let* ((cache djot--edit-cache)
         (idx (djot--cache-index cache))
         (blks (djot--cache-blocks cache))
         (ctx (djot--cache-context cache)))
    (djot-memory--track (djot--cache-result cache) 'snapshot)
    (djot-memory--track idx 'ranges)
    (djot-memory--track blks 'blocks)
    (djot-memory--track ctx 'context)
    (djot-memory--track (djot--ctx-src ctx) 'line)
    (djot-memory--track (djot--cache-chunks cache) 'groups)
    (dolist (index (list idx blks))
      (mapc (lambda (entry)
              (dotimes (i 3)
                (unless (integerp (aref entry i))
                  (error "Noninteger position or shift")))
              (djot-memory--track entry 'entry))
            index))))

(defun djot-memory--check-events ()
  "Check the refreshed snapshot and record the size of both indexes."
  (unless (equal (djot-buffer-events) (djot-parse (buffer-string)))
    (error "Incremental events changed"))
  (djot-memory--index-size))

(defun djot-memory--local-edits ()
  "Replace the first event group repeatedly, discarding old snapshots."
  (dotimes (_ 32)
    (let ((cache djot--edit-cache))
      (djot-memory--track (djot--cache-result cache) 'snapshot)
      (djot-memory--track
       (aref (djot--cache-chunks cache)
             (djot--range-chunk (aref (djot--cache-index cache) 0)))
       'group))
    (goto-char 3)
    (insert "x")
    (djot-memory--check-events)))

(defun djot-memory--stage (action)
  "Run ACTION on a disposable stack before inspecting weak keys.
A conservative GC can otherwise find stale pointers in the probe itself.
Only one thread touches the test buffer at a time."
  (let* ((buffer (current-buffer))
         (weak djot-memory--weak)
         (peaks djot-memory--peaks)
         (worker
          (make-thread
           (lambda ()
             (let ((djot-memory--weak weak)
                   (djot-memory--peaks peaks))
               (with-current-buffer buffer
                 (funcall action)
                 t))))))
    (unless (thread-join worker) (error "Memory probe failed"))))

(defun djot-memory--indexes (n)
  "Exercise local edits, structural rebuilds and shutdown on N paragraphs."
  (let ((djot-memory--weak (make-hash-table :test 'eq :weakness 'key))
        (djot-memory--peaks (make-hash-table :test 'eq)))
    (with-temp-buffer
      (insert (mapconcat (lambda (i) (format "paragraph %d" i))
                         (number-sequence 1 n) "\n\n"))
      (djot-incremental-mode 1)
      (princ (format "%d %d" n (djot-memory--check-events)))
      (goto-char (point-min))
      (djot-block-at-point)
      (princ (format " %d" (djot-memory--check-events)))
      (djot-memory--stage
       (lambda ()
         (djot-memory--watch-index)
         (djot-memory--local-edits)))
      (let* ((live (djot-memory--remaining))
             (entries (or (cdr (assq 'entry live)) 0)))
        (princ (format " %d %d" entries (or (cdr (assq 'line live)) 0)))
        (unless (and (= entries (* 2 n))
                     (assq 'ranges live) (assq 'blocks live)
                     (not (assq 'snapshot live)) (not (assq 'group live)))
          (error "Unexpected retention after local edits: %S" live)))
      ;; Change block boundaries twice.  Each rebuild must release both
      ;; indexes from the preceding generation, including their entries.
      (dotimes (step 2)
        (djot-memory--stage
         (lambda ()
           (djot-memory--watch-index)
           (goto-char (point-min))
           (if (zerop step) (insert "# H\n\n") (delete-region 1 6))
           (djot-memory--check-events)))
        (let ((old (djot-memory--remaining)))
          (when old (error "Retained after rebuild: %S" old))))
      (djot-memory--stage
       (lambda ()
         (djot-memory--watch-index)
         (djot-incremental-mode -1)))
      (let ((old (djot-memory--remaining)))
        (when old (error "Retained after shutdown: %S" old)))
      (princ (format " %d %d OK\n" (gethash 'cells djot-memory--peaks)
                     (gethash 'entries djot-memory--peaks))))))

(defun djot-bench-memory-indexes ()
  "Measure the vector slots and entry counts around cache replacement."
  (let ((probe (djot-memory--probe
                'djot--edit-rebuild "(djot--edit-clear)"
                '(djot-memory--index-size starts ranges blocks) t)))
    (unwind-protect
        (progn
          (advice-add 'djot--edit-rebuild :override probe)
          (princ (concat "N Snapshot Lookup Entries Old-line Peak-slots "
                         "Peak-entries Lifetime\n"))
          (dolist (n '(64 256 1024)) (djot-memory--indexes n)))
      (advice-remove 'djot--edit-rebuild probe))))

;;; bench-memory.el ends here
