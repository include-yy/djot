;;; query-semantics.el --- Q2 capture examples -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; An offline reference for small examples, deliberately independent of
;; query planning.  Read the public path at every character, even when
;; only top-level blocks match.  Load the Q0 and Q1 probes first.

;;; Code:

(require 'djot-incremental)
(require 'ert)

(defvar djot-audit--examples)
(declare-function djot-q1--call "query-nodes" (fn))
(declare-function djot-q1--walk "query-nodes" (root))

(defconst djot-q2--types
  '(heading paragraph blockquote div list table caption code-block raw-block
    thematic-break link-definition footnote-definition list-item term
    definition table-row table-cell emphasis strong mark insert delete
    superscript subscript link image span footnote-ref code raw-inline
    inline-math display-math attributes comment escape symbol dashes ellipses
    left-single-quote right-single-quote left-double-quote right-double-quote)
  "Source types observed in Q0.  The document root is only an anchor.")

(define-error 'djot-q2-pattern-error "Invalid structural query")
(define-error 'djot-q2-range-error "Invalid capture range")

(defun djot-q2--validate (query)
  "Check the whole QUERY as data before visiting any text."
  (unless (proper-list-p query)
    (signal 'djot-q2-pattern-error (list 'query)))
  (let ((case-fold-search nil) (rule 0))
    (while query
      (let ((path (pop query)) (name (pop query)) previous)
        (setq rule (1+ rule))
        (unless (and path (proper-list-p path))
          (signal 'djot-q2-pattern-error (list rule 'path)))
        (dolist (step path)
          (unless (or (memq step djot-q2--types)
                      (eq step '_)
                      (and (eq step 'document) (not previous))
                      (and (eq step :descendant) previous
                           (not (eq previous :descendant))))
            (signal 'djot-q2-pattern-error (list rule 'step step)))
          (setq previous step))
        (when (memq previous '(document :descendant))
          (signal 'djot-q2-pattern-error (list rule 'target)))
        (unless (and (symbolp name)
                     (string-match-p "\\`@[a-z][a-z0-9-]*\\'"
                                     (symbol-name name)))
          (signal 'djot-q2-pattern-error (list rule 'name name)))))))

(defun djot-q2--matches-p (path types)
  "Can PATH end at the last entry in the root-to-node vector TYPES?
Keep all possible depths of the previous step.  A closer ancestor may
fail a constraint that a more distant ancestor satisfies."
  (let ((n (length types)) previous descendant)
    (dolist (step path)
      (if (eq step :descendant)
          (setq descendant t)
        (let ((matches (make-vector n nil)) seen)
          (dotimes (i n)
            (let ((parent (and previous (> i 0) (aref previous (1- i)))))
              (when parent (setq seen t))
              (when (and (or (not previous) (if descendant seen parent))
                         (or (eq step (aref types i))
                             (and (eq step '_) (> i 0))))
                (aset matches i t))))
          (setq previous matches descendant nil))))
    (aref previous (1- n))))

(defun djot-q2--names (query types)
  "Collect distinct capture names in rule order for one occurrence."
  (let (seen)
    (while query
      (let ((path (pop query)) (name (pop query)))
        (when (and (not (memq name seen)) (djot-q2--matches-p path types))
          (push name seen))))
    (nreverse seen)))

(defun djot-q2--validate-range (range)
  "Check RANGE against the accessible text before opening any index."
  (unless (or (null range)
              (pcase range
                (`(,(and (pred integerp) a) ,(and (pred integerp) b) ,policy)
                 (and (<= (point-min) a b (point-max))
                      (memq policy '(:intersect :contained))))))
    (signal 'djot-q2-range-error (list range))))

(defun djot-q2--reference (query &optional range)
  "Return (NAME TYPE BEG END) tuples for comparison with future probes.
RANGE is nil for the accessible text or (BEG END POLICY)."
  (djot-q2--validate query)
  (djot-q2--validate-range range)
  (pcase-let ((`(,beg ,end ,policy)
               (or range (list (point-min) (point-max) :intersect)))
              (result nil))
    (when (and query (< beg end))
      (save-excursion
        (goto-char (point-min))
        (while (< (point) (point-max))
          (let ((chain '(document)))
            (dolist (row (djot-source-path-at-point))
              (let ((a (plist-get row :beg)) (b (plist-get row :end))
                    (type (plist-get row :type)))
                (push type chain)
                ;; Visit each occurrence at its start.  Equal bounds do
                ;; not make two occurrences the same node.
                (when (and (= (point) a)
                           (if (eq policy :contained)
                               (<= beg a b end)
                             (and (< a end) (< beg b))))
                  (let ((types (vconcat (reverse chain))))
                    (dolist (name (djot-q2--names query types))
                      (push (list name type a b) result)))))))
          (forward-char))))
    (nreverse result)))

;;;; Shared fixtures for the Q3 executor

(defconst djot-q2--cases
  '((top "# A\n\n> ## B\n\n# C"
         ((document heading) @h) nil
         ((@h heading 1 5) (@h heading 14 17)))
    (any "# A\n\n> ## B\n\n# C"
         ((heading) @h) nil
         ((@h heading 1 5) (@h heading 8 12) (@h heading 14 17)))
    (nested nested ((heading) @h) nil
            ((@h heading 3 11) (@h heading 21 29)
             (@h heading 37 43) (@h heading 51 57)))
    (no-top nested ((document heading) @h) nil nil)
    (sections headings ((heading heading) @sub) nil nil)
    (fence "~~~\n# fake\n~~~\n\n# real" ((heading) @h) nil ((@h heading 17 23)))
    (direct direct ((link strong) @bold) nil ((@bold strong 2 5)))
    (ancestor direct ((link :descendant strong) @bold) nil
              ((@bold strong 2 5) (@bold strong 7 10)))
    (one-hop direct ((link _ strong) @bold) nil ((@bold strong 7 10)))
    (strict direct ((strong :descendant strong) @nested) nil nil)
    (root-excluded "# A" ((_ heading) @sub) nil nil)
    (two-ancestors "> > *x*"
                   ((blockquote :descendant strong) @hit
                    (document blockquote :descendant strong) @outer)
                   nil ((@hit strong 5 8) (@outer strong 5 8)))
    (multiple-gaps direct
                   ((document :descendant link :descendant strong) @s)
                   nil ((@s strong 2 5) (@s strong 7 10)))
    (same-bounds same-bounds ((link) @n (paragraph) @n) nil
                 ((@n paragraph 1 21) (@n link 1 21)))
    (overlap direct
             ((strong) @base (link strong) @special (strong) @base
              (link :descendant strong) @special)
             nil ((@base strong 2 5) (@special strong 2 5)
                  (@base strong 7 10) (@special strong 7 10)
                  (@base strong 16 19)))
    (first-success direct
                   ((link strong) @special (strong) @all (strong) @special)
                   nil ((@special strong 2 5) (@all strong 2 5)
                        (@all strong 7 10) (@special strong 7 10)
                        (@all strong 16 19) (@special strong 16 19)))
    (item-roots items ((document _) @block (list list-item) @item) nil
                ((@block list 1 40) (@item list-item 1 23)
                 (@item list-item 25 39)))
    (item-content items ((list-item definition paragraph strong) @s) nil
                  ((@s strong 18 23)))
    (table table ((caption) @cap (table-row table-cell) @cell) nil
           ((@cell table-cell 3 6) (@cell table-cell 22 26)
            (@cell table-cell 27 28) (@cap caption 31 36)))
    (note notes ((footnote-definition :descendant strong) @s) nil
          ((@s strong 14 21)))
    (unclosed incomplete ((code) @code (strong) @s) nil ((@code code 16 29)))
    (marker attributes ((document heading) @h) (1 6 :intersect)
            ((@h heading 1 24)))
    (context direct ((link :descendant strong) @s) (7 10 :contained)
             ((@s strong 7 10)))
    (partial direct ((strong) @s) (8 9 :intersect) ((@s strong 7 10)))
    (not-contained direct ((strong) @s) (8 9 :contained) nil)
    (touching direct ((strong) @s) (5 7 :intersect) nil)
    (empty-range direct ((_) @n) (3 3 :intersect) nil)
    (end-of-buffer direct ((_) @n) (19 19 :contained) nil)
    (multiline "p *one\ntwo*" ((strong) @s) (8 9 :intersect)
               ((@s strong 3 12)))
    (empty-document "" ((_) @n) nil nil)
    (no-rules "p" nil nil nil))
  "Cases have the form (ID TEXT-OR-Q0-KEY QUERY RANGE EXPECTED).")

(defconst djot-q2--invalid
  '((unknown ((headng) @h))
    (event-only ((section) @s))
    (root-target ((document) @root))
    (misplaced-root ((list document heading) @h))
    (missing-name ((heading)))
    (bad-name ((heading) title))
    (empty-name ((heading) @))
    (bare-type (heading @h))
    (empty-path (() @h))
    (improper-path ((link . strong) @s))
    (improper-query ((heading) . @h))
    (leading-edge ((:descendant strong) @s))
    (missing-target ((link :descendant) @s))
    (double-edge ((link :descendant :descendant strong) @s))
    (broken-second-rule ((heading) @ok (bad) @bad))
    (nested-pattern ((link (strong) @s)))
    (field ((link destination: _) @url))
    (marker ((strong open: _) @delimiter))
    (quantifier ((paragraph strong +) @many))
    (predicate ((heading) @title (:match @title "abc")))
    (siblings ((link :next emphasis) @pair)))
  "Invalid inputs must fail before any result is delivered.")

(defun djot-q2--text (source)
  (if (stringp source) source
    (or (cadr (assq source djot-audit--examples))
        (error "Unknown Q0 case %S" source))))

(ert-deftest djot-q2-examples ()
  (dolist (case djot-q2--cases)
    (pcase-let ((`(,id ,source ,query ,range ,expected) case))
      (ert-info ((format "Case %s" id))
        (with-temp-buffer
          (insert (djot-q2--text source))
          (djot-incremental-mode 1)
          (should (equal (djot-q2--reference query range) expected)))))))

(ert-deftest djot-q2-errors-before-read ()
  (with-temp-buffer
    (insert "# A")
    (djot-incremental-mode 1)
    (dolist (case djot-q2--invalid)
      (ert-info ((format "Case %s" (car case)))
        (should-error (djot-q2--reference (cadr case))
                      :type 'djot-q2-pattern-error)))
    (dolist (range '((0 3 :contained) (2 1 :intersect) (1 5 :intersect)
                     (1 3 :bad) (1 3) ("1" 2 :intersect)))
      (should-error (djot-q2--reference '((heading) @h) range)
                    :type 'djot-q2-range-error))
    (should-error (djot-q2--reference '((typo) @bad) '(0 0 :bad))
                  :type 'djot-q2-pattern-error)
    (should-not (djot-q2--reference '((_) @all) '(2 2 :intersect)))
    (should-not djot--edit-owner)))

(ert-deftest djot-q2-wildcard-order ()
  "Compare the character-wise oracle with Q1 traversal on every Q0 input."
  (let (types)
    (dolist (sample djot-audit--examples)
      (with-temp-buffer
        (insert (cadr sample))
        (djot-incremental-mode 1)
        (let ((rows (djot-q1--call #'djot-q1--walk)))
          (should
           (equal (djot-q2--reference '((_) @node))
                  (mapcar
                   (lambda (row)
                     (let ((type (plist-get row :type)))
                       (push type types)
                       (list '@node type (plist-get row :beg)
                             (plist-get row :end))))
                   rows))))))
    (should (equal (sort (delete-dups types) #'string<)
                   (sort (copy-sequence djot-q2--types) #'string<)))))

(ert-deftest djot-q2-narrowing ()
  "A filter preserves context.  Narrowing supplies a different document."
  (with-temp-buffer
    (insert "~~~\n# 标题\n~~~\n")
    (djot-incremental-mode 1)
    (let ((query '((document heading) @h)))
      (should-not (djot-q2--reference query '(5 9 :contained)))
      (save-restriction
        (narrow-to-region 5 9)
        (should (equal (djot-q2--reference query) '((@h heading 5 9))))
        (should-error (djot-q2--reference query '(1 9 :intersect))
                      :type 'djot-q2-range-error))
      (should-not (djot-q2--reference query)))))

(defun djot-q2--check-interval (id rows beg end check)
  "Cross-check both interval policies for one Q1 walk of sample ID."
  (let (overlap contained)
    (dolist (row rows)
      (let* ((a (plist-get row :beg)) (b (plist-get row :end))
             (size (- (min end b) (max beg a)))
             (hit (list '@n (plist-get row :type) a b)))
        (when (> size 0) (push hit overlap))
        (when (= size (- b a)) (push hit contained))))
    (dolist (mode '(:intersect :contained))
      (let ((range (list beg end mode))
            (expected (if (eq mode :intersect)
                          (nreverse overlap)
                        (nreverse contained))))
        (unless (equal (djot-q2--reference '((_) @n) range) expected)
          (error "Range mismatch %S %S" id range))
        (when check (funcall check expected range))))))

(defun djot-q2-check-ranges (&optional check)
  "Check both policies at every pair of accessible boundaries in Q0.
Use Q1 preorder and clipped lengths as the independent expectation.
If supplied, call CHECK with the expected captures and the range.
Keep this exhaustive check separate from the small ERT examples."
  (let ((checks 0))
    (dolist (sample djot-audit--examples)
      (with-temp-buffer
        (insert (cadr sample))
        (djot-incremental-mode 1)
        (let ((rows (djot-q1--call #'djot-q1--walk))
              (beg (point-min)))
          (while (<= beg (point-max))
            (let ((end beg))
              (while (<= end (point-max))
                (djot-q2--check-interval (car sample) rows beg end check)
                (setq checks (+ checks 2) end (1+ end))))
            (setq beg (1+ beg))))))
    (message "Checked %d range queries on %d documents"
             checks (length djot-audit--examples))))

;;; query-semantics.el ends here
