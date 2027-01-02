;;; bench-research.el --- J7 and F2 probes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run with bench-scaling.el in a fresh batch Emacs.  See bench/README.md.
;; These are workload probes, not machine-specific acceptance thresholds.

;;; Code:

(require 'cl-lib)
(require 'djot-incremental)

(declare-function djot-bench--gc-sample "bench-scaling" (doc op count high))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--repeat "bench-scaling" (n s))

(defvar djot-research--counts nil
  "Non-nil if allocation counters passed the calibration probe.")

(defvar djot-research--gcs 0
  "Total collections reported by the timed windows.")

(defun djot-research--sample (pass op &optional arg)
  "Measure OP on ARG, counting allocations separately on PASS zero."
  (if (zerop pass)
      (djot-bench--event-allocations arg op)
    ;; The shared timer collects first and rejects any GC in its window.
    (let ((sample (djot-bench--gc-sample arg op 1 t)))
      (cl-incf djot-research--gcs (nth 2 sample))
      (car sample))))

(defun djot-research--stats (samples)
  "Return median time and optional allocation counters from SAMPLES."
  (let* ((ordered (nreverse samples))
         (counts (pop ordered))
         (times (vconcat (sort ordered #'<)))
         (mid (/ (length times) 2)))
    (cons (/ (+ (aref times mid) (aref times (1- mid))) 2.0)
          (when djot-research--counts counts))))

(defun djot-research--row (name text stats &optional total)
  "Print NAME, UTF-8 size of TEXT, STATS and optional share of TOTAL."
  (princ (format "%s\t%d\t%.4f\t%s\t%s\n"
                 name (string-bytes (encode-coding-string text 'utf-8-unix))
                 (car stats)
                 (if total (format "%.1f" (* 100 (/ (car stats) total))) "-")
                 (if (cdr stats)
                     (mapconcat #'number-to-string (cdr stats) "\t")
                   "NA\tNA\tNA"))))

(defun djot-research--parse (name text)
  "Warm up and measure full parsing of TEXT under NAME."
  (djot-parse text)
  (let (samples)
    (dotimes (i 7)
      (push (djot-research--sample i #'djot-parse text) samples))
    (djot-research--row name text (djot-research--stats samples))))

(defun djot-research--labels ()
  "Exercise all four label forms in ASCII and multibyte contexts."
  (dolist (form '((def . "[%s]: /u\n\n") (fndef . "[^%s]: x\n\n")
                  (fnref . "[^%s] ") (implicit . "[%s][] ")))
    (let* ((pattern (cdr form))
           (english (concat (djot-bench--repeat 128 "some words ") "end"))
           (chinese (concat (djot-bench--repeat 128 "多字节 引用名称测试 ")
                            "结束词"))
           (prefix (if (memq (car form) '(def fndef)) "中\n\n" "中 ")))
      (dolist (case (list (list 'en "" english 64)
                          (list 'mixed prefix english 64)
                          (list 'zh "" chinese 64)
                          (list 'short-zh "" "中文abc" 2048)
                          (list 'fold-zh "" "中文   abc" 2048)))
        (pcase-let ((`(,kind ,before ,key ,n) case))
          (djot-research--parse
           (format "%s/%s" (car form) kind)
           (concat before (djot-bench--repeat n (format pattern key)))))))))

(defun djot-research--table (columns)
  "Return the J7 table with COLUMNS cells per data row."
  (let ((row (concat (djot-bench--repeat columns "|中 [x](p) *v*") "|\n")))
    (concat row (djot-bench--repeat columns "|:-") "|\n" row row row)))

(defun djot-research--edit (separate &optional check)
  "Insert and delete at point, refreshing before lookup if SEPARATE.
Call CHECK on each path only during verification."
  (dotimes (i 2)
    (if (zerop i) (insert "x") (delete-char -1))
    (when separate (djot--edit-refresh))
    (let ((path (djot-source-path-at-point)))
      (when check (funcall check path)))))

(defun djot-research--verify-table (separate)
  "Verify local edits, event snapshots and emission counts for SEPARATE."
  (let* ((cache djot--edit-cache)
         (old (djot-buffer-events))
         (saved (copy-tree old t))
         (emit (symbol-function 'djot--emit-table-ir))
         (calls 0))
    (cl-letf (((symbol-function 'djot--emit-table-ir)
               (lambda (&rest args)
                 (cl-incf calls)
                 (apply emit args))))
      (djot-research--edit separate))
    (cl-assert (= calls (if separate 4 2)))
    (djot-research--edit
     separate
     (lambda (path)
       (let ((src (buffer-string)) (pos (point)))
         (cl-assert (eq cache djot--edit-cache))
         (cl-assert (equal (djot-buffer-events) (djot-parse src)))
         (with-temp-buffer
           (insert src)
           (goto-char pos)
           (cl-assert (equal path (djot-source-path-at-point)))))))
    (cl-assert (equal old saved))))

(defun djot-research--table-edits (text &optional pos)
  "Compare both queries at POS in TEXT, defaulting to the synthetic table."
  (with-temp-buffer
    (insert text)
    (djot-incremental-mode 1)
    (if pos
        (goto-char pos)
      (goto-char (1+ (/ (buffer-size) 2)))
      (search-forward "中"))
    (djot-source-path-at-point)
    (djot-research--verify-table nil)
    (djot-research--verify-table t)
    (let ((cache djot--edit-cache) fused split)
      (dotimes (i 7)
        (dolist (separate (if (zerop (% i 2)) '(nil t) '(t nil)))
          (let ((sample (djot-research--sample
                         i #'djot-research--edit separate)))
            (if separate (push sample split) (push sample fused)))
          (cl-assert (eq cache djot--edit-cache))))
      (cl-assert (equal text (buffer-string)))
      (dolist (case (list (cons "table/fused" fused)
                          (cons "table/separate" split)))
        ;; One timed pair contains two edits.  Report per-edit averages.
        (djot-research--row
         (car case) text
         (mapcar (lambda (x) (/ x 2.0))
                 (djot-research--stats (cdr case))))))))

(defun djot-research--pass1 (_)
  "Prepare a fresh parser exactly as for a full cache rebuild."
  (let ((src (buffer-substring-no-properties (point-min) (point-max))))
    (cons (string-search "[^" src) (djot--make-parser src))))

(defun djot-research--pass2 (input &optional collect)
  "Replay event work in `djot--edit-rebuild' from fresh INPUT.
When COLLECT is set, assemble the snapshot for untimed verification."
  (let* ((parser (cdr input))
         (notes (car input))
         (state (djot-parser--state parser))
         (ctx (djot-parser--ctx parser))
         (blocks (djot-parser--blocks parser))
         (i 0) groups tails batch result)
    (while (< i (length blocks))
      (let* ((next (djot--ir-next-top blocks i))
             (events (nreverse (djot--emit-ir-range
                                blocks i next ctx nil state))))
        (when events
          (when notes (djot--edit-record-notes state events))
          (when collect (push events groups)))
        (setq i next)))
    (setf (djot--pstate-cursor state) i)
    (while (progn (djot--parser-refill state)
                  (setq batch (djot--pstate-events state)))
      (setf (djot--pstate-events state) nil)
      (when notes (djot--edit-record-notes state batch))
      (push batch tails))
    (dolist (events tails) (setq result (append events result)))
    (when collect
      (dolist (events groups) (setq result (append events result)))
      result)))

(defun djot-research--rebuild (name body)
  "Force a full refresh by editing a control heading before BODY for NAME."
  (let ((text (concat "# F2Control heading\n\n" body)) p1 p2 refresh)
    (with-temp-buffer
      (insert text)
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char (point-min))
      ;; Toggle heading level (# <-> ##) so single-line heading reparsing
      ;; always falls back to a full rebuild.
      ;; One allocation probe, then six insertions and six deletions.
      (dotimes (i 13)
        (if (zerop (% i 2)) (insert "#") (delete-char -1))
        (let ((old djot--edit-cache))
          (dolist (phase (if (zerop (% i 2)) '(1 2) '(2 1)))
            (if (= phase 1)
                (push (djot-research--sample i #'djot-research--pass1) p1)
              (push (djot-research--sample i #'djot-research--pass2
                                           (djot-research--pass1 nil))
                    p2)))
          (push (djot-research--sample i #'djot--edit-refresh) refresh)
          (cl-assert (not (eq old djot--edit-cache)))
          (cl-assert (djot--edit-take-damage))
          (when (< i 2)
            (let ((expected (djot-parse (buffer-string))))
              (cl-assert (equal (djot-buffer-events) expected))
              (cl-assert (equal (djot-research--pass2
                                 (djot-research--pass1 nil) t)
                                expected)))))))
    (let* ((first (djot-research--stats p1))
           (second (djot-research--stats p2))
           (all (djot-research--stats refresh))
           (rest (cl-mapcar #'- all first second)))
      (cl-mapc (lambda (part stats)
                 (djot-research--row (concat name "/" part) text
                                     stats (car all)))
               '("p1" "p2" "index-est" "refresh")
               (list first second rest all)))))

(defun djot-research--mixed ()
  "Generate a closed set of cross-references and nested blocks."
  (concat
   (mapconcat (lambda (i)
                (format (concat "## Chapter %d\n\n"
                                "SimpleBody words [Chapter %d][] and "
                                "[target][] and [^z].\n\n"
                                "::: aside\nDivBody words *here*.\n\n"
                                "- - - - - - - - DeepBody text\n:::\n\n"
                                "- ListBody words\n- - nested\n\n")
                        i (% (1+ i) 48)))
              (number-sequence 0 47) "")
   "\n" (djot-research--table 128)
   "\n[^z]: FootBody [target][]\n\n[target]: /destination\n"))

(defun djot-research--file (file)
  "Measure a copy of FILE and optionally edit an eligible table inside it."
  (let ((text (with-temp-buffer
                (let ((coding-system-for-read 'utf-8-unix))
                  (insert-file-contents file))
                (buffer-string))))
    (djot-research--parse "file" text)
    (djot-research--rebuild "file" text)
    (when (equal (car command-line-args-left) "--table-at")
      (pop command-line-args-left)
      (let ((pos (string-to-number (pop command-line-args-left))))
        (unless (<= 1 pos (length text))
          (error "Expected a buffer position inside a top-level table"))
        (djot-research--table-edits text pos)))))

(defun djot-bench-research ()
  "Measure J7 and F2 workloads, or a document specified with --input."
  (let* ((gc-cons-threshold (* 64 1024 1024))
         (case-fold-search nil)
         (djot-research--gcs 0)
         (probe (djot-bench--event-allocations
                 1000 (lambda (n) (list (make-list n t) (make-string n ?a)
                                        (make-vector n nil)))))
         (djot-research--counts (cl-every (lambda (n) (>= n 1000)) probe)))
    (message "Emacs %s, parser %s, allocation counters %s"
             emacs-version (symbol-file 'djot-parse)
             (if djot-research--counts "available" "unavailable"))
    (princ "case\tbytes\tms\tpct\tcons\tstring-chars\tvector-cells\n")
    (if (equal (car command-line-args-left) "--input")
        (progn
          (pop command-line-args-left)
          (djot-research--file (pop command-line-args-left)))
      (let ((table (djot-research--table 384)))
        (djot-research--labels)
        (djot-research--table-edits table)
        (djot-research--rebuild "wide" table)
        (djot-research--rebuild "short" (djot-bench--repeat 2048 "alpha\n\n"))
        (djot-research--rebuild "mixed" (djot-research--mixed))))
    (message "Timed GCs: %d" djot-research--gcs)))

;;; bench-research.el ends here
