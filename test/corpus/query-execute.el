;;; query-execute.el --- Q3 path query experiment -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Offline only.  Load the Q0, Q1 and Q2 probes first.  Reuse the Q1
;; lifetime and backing buffer, but walk flat rows without allocating
;; a node handle for every entry.  Only scalar captures leave the scan.

;;; Code:

(require 'djot-incremental)
(require 'ert)
(require 'seq)

(defvar djot-audit--examples)
(defvar djot-q2--cases)
(defvar djot-q2--invalid)
(defvar djot-q2--types)
(declare-function djot-audit--keys "query-audit" ())
(declare-function djot-q1--call "query-nodes" (fn))
(declare-function djot-q1--index "query-nodes" (node))
(declare-function djot-q1--walk "query-nodes" (root))
(declare-function djot-q2--validate "query-semantics" (query))
(declare-function djot-q2--validate-range "query-semantics" (range))
(declare-function djot-q2--text "query-semantics" (source))
(declare-function djot-q2--names "query-semantics" (query types))
(declare-function djot-q2-check-ranges "query-semantics" (&optional check))

(defun djot-q3--compile (query)
  "Group QUERY rules by target.  Keep names and reversed parent tests.
The second part of the plan selects no, some or all nested indexes."
  (djot-q2--validate query)
  (when query
    (let ((table (make-hash-table :test #'eq)) descend)
      (while query
        (let* ((path (reverse (pop query))) (name (pop query))
               (target (pop path)) (rule (cons name path)))
          (unless (equal path '(document))
            (cond ((not (eq target 'heading)) (setq descend t))
                  ((not descend)
                   (setq descend '(blockquote div list footnote-definition)))))
          ;; Expand wildcards here so they interleave with typed rules.
          (dolist (type (if (eq target '_) djot-q2--types (list target)))
            (push rule (gethash type table)))))
      (maphash (lambda (key rules) (puthash key (nreverse rules) table)) table)
      (cons table descend))))

(defun djot-q3--matches (tests block rows parent)
  "Check reversed TESTS from PARENT up through ROWS, BLOCK and document.
A gap searches for the next contiguous segment as a whole.  Once it
matches, taking the nearest such segment leaves the most room for
all remaining segments.  Only the latest gap needs a retry position."
  (let ((slot (or parent (if block 'block 'document))) segment retry)
    (while (and tests slot)
      (let* ((row (and (integerp slot) (aref rows slot)))
             (type (cond (row (aref row 2)) ((eq slot 'block) block)
                         (t 'document)))
             (up (cond (row (or (aref row 5) 'block))
                       ((eq slot 'block) 'document))))
        (when (eq (car tests) :descendant)
          (setq tests (cdr tests) segment tests))
        ;; On a partial match, retry one edge above its start.  Two
        ;; successive attempts may share rows of the same type.
        (when (eq tests segment) (setq retry up))
        (cond
         ((or (eq (car tests) type)
              (and (eq (car tests) '_) (not (eq type 'document))))
          (setq tests (cdr tests) slot up))
         (segment (setq tests segment slot retry))
         (t (setq slot nil)))))
    (null tests)))

(defun djot-q3--emit (rules fn type beg end &optional block rows slot)
  "Deliver each name once for this occurrence, in successful rule order."
  (let (seen)
    (dolist (rule rules)
      (when (and (not (memq (car rule) seen))
                 (or (not (cdr rule))
                     (djot-q3--matches (cdr rule) block rows slot)))
        (push (car rule) seen)
        (funcall fn (car rule) type beg end)))))

(defun djot-q3--rows (table fn block base data beg end contained)
  "Scan descendants, skipping the private root of each storage unit."
  (let ((rows (cdr data)) (i 0))
    (while (and (< i (length rows)) (< (+ base (aref (aref rows i) 0)) end))
      (let* ((row (aref rows i)) (type (aref row 2))
             (rules (gethash type table)))
        (when rules
          (let ((a (+ base (aref row 0))) (b (+ base (aref row 1))))
            (when (if contained (<= beg a b end) (< beg b))
              (djot-q3--emit rules fn type a b block rows (aref row 5))))))
      (setq i (1+ i)))))

(defun djot-q3--scan (plan fn beg end contained)
  "Run PLAN in the backing buffer.  Resolve shifts for candidates only."
  (let ((table (car plan)) (descend (cdr plan))
        (count (length djot--edit-blocks))
        (i (car (djot--edit-locate djot--edit-blocks (1+ beg)))))
    (while (and i (< i count))
      (let* ((key (aref djot--edit-blocks i)) (type (aref key 3))
             (rules (gethash type table))
             (open (or (eq descend t) (memq type descend))))
        (when (or rules open)
          (let* ((shift (cdr (djot--edit-locate djot--edit-blocks i t)))
                 (a (+ shift (aref key 0))) (b (+ shift (aref key 1))))
            (if (>= a end)
                (setq i count)
              (when (and rules (or (not contained) (<= beg a b end)))
                (djot-q3--emit rules fn type a b))
              (when open
                (if (and (> (length key) 4) (aref key 4))
                    (djot--map-source-blocks
                     (max a beg) (min b end)
                     (lambda (base data)
                       (djot-q3--rows table fn type base data
                                      beg end contained))
                     (aref key 4) a)
                  (djot-q3--rows table fn type a
                                 (djot--source-data a b type key)
                                 beg end contained))))))
        (setq i (1+ i))))))

(defun djot-q3--map (plan fn &optional range)
  "Call FN with NAME TYPE BEG END in source order.  FN must not edit text."
  (djot-q2--validate-range range)
  (let ((source (current-buffer)) (offset (1- (point-min)))
        (beg (or (car range) (point-min))) (end (or (cadr range) (point-max))))
    (when (and plan (< beg end))
      (djot-q1--call
       (lambda (root)
         (with-current-buffer (djot-q1--index root)
           (djot-q3--scan
            plan
            (lambda (name type a b)
              (with-current-buffer source
                (funcall fn name type (+ offset a) (+ offset b))
                (djot-q1--index root)))
            (- beg offset) (- end offset) (eq (nth 2 range) :contained))))))))

(defun djot-q3--capture (plan &optional range)
  "Collect fresh (NAME TYPE BEG END) tuples, with absolute coordinates."
  (let (result)
    (djot-q3--map plan (lambda (name type a b)
                         (push (list name type a b) result))
                  range)
    (nreverse result)))

;;;; Cross-checks

(defun djot-q3--check (plan expected &optional range)
  "Compare the stream one item at a time, then the entire collected list."
  (let ((pending expected))
    (djot-q3--map
     plan (lambda (name type a b)
            (unless (equal (list name type a b) (pop pending))
              (error "Unexpected capture %S" (list name type a b))))
     range)
    (when pending (error "Missing capture %S" (car pending))))
  (unless (equal expected (djot-q3--capture plan range))
    (error "Collected captures differ")))

(ert-deftest djot-q3-examples ()
  (dolist (case djot-q2--cases)
    (pcase-let ((`(,id ,source ,query ,range ,expected) case))
      (ert-info ((format "Case %s" id))
        (with-temp-buffer
          (insert (djot-q2--text source))
          (djot-incremental-mode 1)
          (djot-q3--check (djot-q3--compile query) expected range))))))

(ert-deftest djot-q3-errors-before-read ()
  (with-temp-buffer
    (insert "# A")
    (djot-incremental-mode 1)
    (dolist (case djot-q2--invalid)
      (should-error (djot-q3--compile (cadr case))
                    :type 'djot-q2-pattern-error))
    (let ((plan (djot-q3--compile '((_) @all))))
      (should-error (djot-q3--map plan #'ignore '(1 5 :contained))
                    :type 'djot-q2-range-error)
      (djot-q3--check plan nil '(2 2 :intersect))
      (djot-q3--check nil nil)
      (should-not djot--edit-owner))))

(ert-deftest djot-q3-lazy-edit ()
  (with-temp-buffer
    (insert "intro text\n\n" (djot-q2--text 'items) "\n# After\n")
    (djot-incremental-mode 1)
    (let* ((top (djot-q3--compile '((document _) @block)))
           (old (djot-q3--capture top)))
      (goto-char 4)
      (insert "中文")
      (search-forward "First ")
      (insert "extra ")
      (let ((fresh (with-temp-buffer
                     (insert "int中文ro text\n\n: alpha\n\n  First extra *one*"
                             "\n\n: beta\n\n  body\n\n# After\n")
                     (djot-q3--capture top))))
        (should-not (equal old fresh))
        (djot-q3--check top fresh)
        (should-not djot--edit-paths))
      (let ((a (point)))
        (djot-q3--check
         (djot-q3--compile '((list :descendant strong) @inside))
         (list (list '@inside 'strong a (+ a 5)))
         (list a (1+ a) :intersect))
        (should (= (djot-audit--keys) 1))))))

(ert-deftest djot-q3-context ()
  (dolist (cached '(t nil))
    (with-temp-buffer
      (insert "~~~\n# 标题\n~~~\n")
      (when cached (djot-incremental-mode 1))
      (let ((plan (djot-q3--compile '((heading) @h)))
            (source (current-buffer)))
        (djot-q3--check plan nil '(5 9 :contained))
        (save-restriction
          (narrow-to-region 5 9)
          (djot-q3--check plan '((@h heading 5 9)))
          (let (called)
            (should-error
             (djot-q3--map plan
                           (lambda (&rest _)
                             (setq called (current-buffer))
                             (insert "x"))))
            (should (eq source called))))
        (should (= (buffer-size) 14))))))

(defconst djot-q3--mixed
  '((document heading) @top (heading) @title (link) @link
    (link strong) @direct (strong) @bold (link :descendant strong) @inside
    (link strong) @inside (document _ :descendant _ strong) @deep
    (list-item definition paragraph strong) @definition)
  "Exercise multiple names, duplicates, wildcards and ancestry.")

(defun djot-q3--expected (query)
  "Apply the Q2 reference matcher to a full Q1 traversal."
  (let (stack result)
    (dolist (row (djot-q1--call #'djot-q1--walk))
      (let ((type (plist-get row :type)) (a (plist-get row :beg))
            (b (plist-get row :end)))
        (while (and stack (<= (caar stack) a)) (pop stack))
        (push (cons b type) stack)
        (let ((types (vconcat '(document) (nreverse (mapcar #'cdr stack)))))
          (dolist (name (djot-q2--names query types))
            (push (list name type a b) result)))))
    (nreverse result)))

(defun djot-q3--document (text)
  "Check heading pruning and mixed captures against unpruned traversal."
  (with-temp-buffer
    (insert text)
    (djot-incremental-mode 1)
    (let* ((plan (djot-q3--compile '((document heading) @top)))
           (top (djot-q3--capture plan))
           (cold (djot-audit--keys))
           (all (djot-q3--capture (djot-q3--compile '((heading) @title))))
           (selected (djot-audit--keys))
           (query (append '((_) @node) djot-q3--mixed
                          '((_) @node (document :descendant _) @last)))
           (expected (djot-q3--expected query)))
      (unless (and (zerop cold)
                   (equal top (seq-filter (lambda (x) (eq (car x) '@top))
                                          expected))
                   (equal all (seq-filter (lambda (x) (eq (car x) '@title))
                                          expected)))
        (error "Heading pruning failed"))
      (djot-q3--check (djot-q3--compile query) expected)
      (list (length expected) selected (djot-audit--keys)))))

(ert-deftest djot-q3-all-types ()
  (dolist (sample djot-audit--examples)
    (ert-info ((format "Case %s" (car sample)))
      (djot-q3--document (cadr sample)))))

(ert-deftest djot-q3-retry-segments ()
  "The closest pair of quotes fails the document anchor.  Try again."
  (with-temp-buffer
    (insert "> > > [*x*](u)")
    (djot-incremental-mode 1)
    (let ((query '((document blockquote blockquote :descendant strong) @pair
                   (document :descendant blockquote blockquote
                             :descendant link strong) @both
                   (document blockquote blockquote link strong) @miss)))
      (djot-q3--check (djot-q3--compile query)
                      '((@pair strong 8 11) (@both strong 8 11))))))

(defun djot-q3-check-ranges ()
  "Exercise both output paths on the same intervals as Q2."
  (let ((plan (djot-q3--compile '((_) @n))))
    (djot-q2-check-ranges
     (lambda (expected range) (djot-q3--check plan expected range)))))

(defun djot-q3-check ()
  "Check a JSON array of documents supplied on the command line."
  (let* ((gc-cons-threshold (* 64 1024 1024))
         (coding-system-for-read 'utf-8-unix)
         (docs (with-temp-buffer
                 (insert-file-contents (pop command-line-args-left))
                 (json-parse-buffer)))
         (n 0) (totals '(0 0 0)))
    (mapc (lambda (doc)
            (setq n (1+ n))
            (condition-case err
                (setq totals (seq-mapn #'+ totals (djot-q3--document doc)))
              (error (error "Document %d: %S" n err))))
          docs)
    (message "%s: %d docs, %d captures, heading units %d of %d"
             emacs-version n (car totals) (cadr totals) (caddr totals))))

;;; query-execute.el ends here
