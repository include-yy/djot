;;; djot-fv-edits.el --- Edit sequences & snapshots -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV5 checks for incremental editing histories, cold-start equivalence,
;; full old-snapshot retention, undo/redo, narrowing, refresh
;; interruption recovery and structured edit-sequence shrinking.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-html)
(require 'djot-incremental)
(require 'djot-fv)

;;;; Seed documents and operation generators

(defconst djot-fv--edit-seeds
  (vector
   "Alpha *one*.\n\nBeta _two_.\n\nGamma `three`.\n"
   "# One\n\nPara [a][r] and [^n].\n\n## Two\n\n[r]: /u\n\n[^n]: note\n"
   "- item 1\n- item 2\n\n> quote 1\n> quote 2\n"
   "| a | b |\n|---|---|\n| 1 | 2 |\n\n``` elisp\n(+ 1 2)\n```\n"
   "\u4e2d\u6587 *a*\n\n\u6587\u5b57 _b_\n\n- \u9879\u4e00\n- \u9879\u4e8c\n"
   "{.cls}\nPara one.\n\nPara two.\n\nPara three.\n"
   ": term\n\n  def body\n\n::: warn\nbox\n:::\n"
   "")
  "Representative seed documents for FV5 edit histories.")

(defconst djot-fv--edit-inline-atoms
  ["x" " " "\u4e2d" " *e*" " _i_" " `c`" " [k][r]" " [^n]" " {.a}" "\\" "|"]
  "Inline fragments likely to trigger local incremental updates.")

(defconst djot-fv--edit-struct-atoms
  ["\n" "\n\n" "\n- " "\n> " "\n# H\n" "\n```\n" "\n| a | b |\n|---|---|\n"
   "\n[r]: /v\n" "\n[^n]: m\n" "\n{.id}\n"]
  "Structural fragments likely to split, merge or invalidate ranges.")

(defconst djot-fv--edit-query-kinds
  [events html block path headings damage]
  "Query kinds interleaved across incremental edit sequences.")

(defun djot-fv--edit-prng (seed index)
  "Return a deterministic local RNG function for SEED and INDEX."
  (let ((state (1+ (mod (+ seed (* 104729 index)) 2147483646))))
    (lambda (bound)
      (setq state (mod (* 48271 state) 2147483647))
      (mod state bound))))

(defun djot-fv-edits-sample (seed index &optional max-ops)
  "Generate a structured (DOC . OPS) edit sequence from SEED and INDEX.
Draw 3 to MAX-OPS + 2 operations (MAX-OPS defaults to 14).
Each operation in OPS has a well-typed form:
  (insert POS TEXT)
  (delete POS LEN)
  (replace POS LEN TEXT)
  (undo)
  (redo)
  (narrow A B TEXT)
  (query KIND POS)
Positions are 1-based and clamped to the live buffer range on execution."
  (let* ((next (djot-fv--edit-prng seed index))
         (doc (aref djot-fv--edit-seeds
                    (funcall next (length djot-fv--edit-seeds))))
         (count (+ 3 (funcall next (or max-ops 14))))
         (pick (lambda (v) (aref v (funcall next (length v)))))
         ops)
    (dotimes (_ count)
      (pcase (funcall next 12)
        ((or 0 1 2)
         (push (list 'insert (1+ (funcall next 96))
                     (funcall pick djot-fv--edit-inline-atoms))
               ops))
        ((or 3 4)
         (push (list 'insert (1+ (funcall next 96))
                     (funcall pick djot-fv--edit-struct-atoms))
               ops))
        (5
         (push (list 'delete (1+ (funcall next 96))
                     (1+ (funcall next 10)))
               ops))
        (6
         (push (list 'replace (1+ (funcall next 96))
                     (1+ (funcall next 8))
                     (funcall pick (if (zerop (funcall next 2))
                                       djot-fv--edit-inline-atoms
                                     djot-fv--edit-struct-atoms)))
               ops))
        (7 (push '(undo) ops))
        (8 (push '(redo) ops))
        (9
         (push (list 'narrow (1+ (funcall next 64))
                     (+ 2 (funcall next 64))
                     (funcall pick djot-fv--edit-inline-atoms))
               ops))
        (_
         (push (list 'query (funcall pick djot-fv--edit-query-kinds)
                     (1+ (funcall next 96)))
               ops))))
    (cons doc (nreverse ops))))

;;;; Cold-start reference and snapshot checks

(defun djot-fv--edits-clamp (pos)
  "Clamp 1-based POS into the current accessible buffer range."
  (max (point-min) (min (point-max) pos)))

(defun djot-fv--edits-freeze (value)
  "Copy all cons cells, strings and vectors in event VALUE."
  (cond ((consp value) (cons (djot-fv--edits-freeze (car value))
                             (djot-fv--edits-freeze (cdr value))))
        ((stringp value) (copy-sequence value))
        ((vectorp value) (vconcat (mapcar #'djot-fv--edits-freeze value)))
        (t value)))

(defun djot-fv--edits-check-snapshots (snapshots tag)
  "Check retained SNAPSHOTS against frozen values, reporting TAG on failure."
  (dolist (snap snapshots)
    (unless (equal-including-properties (car snap) (cdr snap))
      (throw 'fv5-fail (cons 'snapshot-mutated tag)))))

(defun djot-fv--edits-record-snapshot (events snapshots)
  "Add EVENTS and an independent copy to SNAPSHOTS."
  (cons (cons events (mapcar #'djot-fv--edits-freeze events)) snapshots))

(defun djot-fv--edits-cold-check (str focus)
  "Compare queries near FOCUS with a cold buffer containing STR."
  (let* ((ev (djot-buffer-events))
         (html (djot-events-to-html ev))
         (pmax (point-max))
         (pts (delete-dups
               (sort (list (point-min)
                           (max (point-min) (min pmax (1- focus)))
                           focus
                           (max (point-min) (min pmax (1+ focus)))
                           pmax)
                     #'<)))
         (got-h0 (djot--headings nil))
         (got-h1 (djot--headings t))
         got-pts cold-ev cold-html cold-h0 cold-h1 cold-pts)
    (save-excursion
      (dolist (pt pts)
        (goto-char pt)
        (push (list pt (djot-block-at-point) (djot-source-path-at-point))
              got-pts)))
    (setq got-pts (nreverse got-pts))
    (with-temp-buffer
      (insert str)
      (setq cold-ev (djot-parse str)
            cold-html (djot-render-html str)
            cold-h0 (djot--headings nil)
            cold-h1 (djot--headings t))
      (dolist (pt pts)
        (goto-char pt)
        (push (list pt (djot-block-at-point) (djot-source-path-at-point))
              cold-pts))
      (setq cold-pts (nreverse cold-pts)))
    (unless (equal ev cold-ev)
      (throw 'fv5-fail (cons 'events-mismatch (list str ev cold-ev))))
    (unless (equal html cold-html)
      (throw 'fv5-fail (cons 'html-mismatch (list str html cold-html))))
    (unless (equal got-h0 cold-h0)
      (throw 'fv5-fail (cons 'headings-mismatch (list nil got-h0 cold-h0))))
    (unless (equal got-h1 cold-h1)
      (throw 'fv5-fail (cons 'headings-mismatch (list t got-h1 cold-h1))))
    (unless (equal got-pts cold-pts)
      (throw 'fv5-fail (cons 'path-mismatch (list got-pts cold-pts))))
    ev))

(defun djot-fv--edits-apply-op (op)
  "Apply one edit OP in current buffer; return focus point or nil for query."
  (pcase op
    (`(insert ,pos ,text)
     (let ((p (djot-fv--edits-clamp pos)))
       (goto-char p)
       (insert text)
       (undo-boundary)
       (point)))
    (`(delete ,pos ,len)
     (let* ((p (djot-fv--edits-clamp pos))
            (end (min (point-max) (+ p len))))
       (when (> end p)
         (delete-region p end)
         (undo-boundary))
       p))
    (`(replace ,pos ,len ,text)
     (let* ((p (djot-fv--edits-clamp pos))
            (end (min (point-max) (+ p len))))
       (when (> end p)
         (delete-region p end))
       (goto-char p)
       (insert text)
       (undo-boundary)
       (point)))
    ((or '(undo) '(redo))
     (let ((inhibit-message t) (undo (eq (car op) 'undo))
           (before (buffer-chars-modified-tick)))
       (condition-case err
           (progn (if undo (undo-only 1) (undo-redo 1)) (undo-boundary))
         (user-error
          ;; Only an exhausted history is a legal no-op.
          (unless (and (= before (buffer-chars-modified-tick))
                       (equal (cadr err)
                              (if undo "No further undo information"
                                "No undone changes to redo")))
            (signal (car err) (cdr err))))))
     (point))
    (`(narrow ,a ,b ,text)
     (let* ((full (buffer-string))
            (p1 (djot-fv--edits-clamp a))
            (p2 (djot-fv--edits-clamp b))
            (lo (min p1 p2))
            (hi (max p1 p2)))
       (when (< lo hi)
         (save-restriction
           (narrow-to-region lo hi)
           (let ((sub (buffer-substring-no-properties (point-min) (point-max)))
                 (pt (point-min)))
             (unless (equal (djot-buffer-events) (djot-parse sub))
               (throw 'fv5-fail (cons 'narrow-events sub)))
             (unless (equal (djot-events-to-html (djot-buffer-events))
                            (djot-render-html sub))
               (throw 'fv5-fail (cons 'narrow-html sub)))
             (goto-char pt)
             (let ((got-blk (djot-block-at-point))
                   (got-path (djot-source-path-at-point))
                   (got-heads (djot--headings t))
                   want-blk want-path want-heads)
               (with-temp-buffer
                 (insert full)
                 (narrow-to-region lo hi)
                 (goto-char pt)
                 (setq want-blk (djot-block-at-point)
                       want-path (djot-source-path-at-point)
                       want-heads (djot--headings t)))
               (unless (equal got-blk want-blk)
                 (throw 'fv5-fail (cons 'narrow-block (list got-blk want-blk))))
               (unless (equal got-path want-path)
                 (throw 'fv5-fail
                        (cons 'narrow-path (list got-path want-path))))
               (unless (equal got-heads want-heads)
                 (throw 'fv5-fail
                        (cons 'narrow-heads (list got-heads want-heads))))))
           (goto-char (point-min))
           (insert text)
           (undo-boundary)))
       (point)))
    (`(query ,_ ,_) nil)
    (_ (error "Unknown FV5 op %S" op))))

(defun djot-fv--edits-run-query (kind pos snapshots)
  "Run a single interleaved query of KIND at POS and check against cold start.
Return updated SNAPSHOTS."
  (let ((focus (djot-fv--edits-clamp pos))
        (str (buffer-string)))
    (pcase kind
      ('events
       (let ((ev (djot-buffer-events)))
         (unless (equal ev (djot-parse str))
           (throw 'fv5-fail (cons 'events-mismatch (list 'interleaved str))))
         (setq snapshots (djot-fv--edits-record-snapshot ev snapshots))))
      ('html
       (let ((ev (djot-buffer-events)))
         (unless (equal (djot-events-to-html ev) (djot-render-html str))
           (throw 'fv5-fail (cons 'html-mismatch (list 'interleaved str))))
         (setq snapshots (djot-fv--edits-record-snapshot ev snapshots))))
      ('block
       (goto-char focus)
       (let ((got (djot-block-at-point))
             (want (with-temp-buffer
                     (insert str)
                     (goto-char focus)
                     (djot-block-at-point))))
         (unless (equal got want)
           (throw 'fv5-fail (cons 'block-mismatch (list focus got want))))))
      ('path
       (goto-char focus)
       (let ((got (djot-source-path-at-point))
             (want (with-temp-buffer
                     (insert str)
                     (goto-char focus)
                     (djot-source-path-at-point))))
         (unless (equal got want)
           (throw 'fv5-fail (cons 'path-mismatch (list focus got want))))))
      ('headings
       (let ((got (djot--headings t))
             (want (with-temp-buffer
                     (insert str)
                     (djot--headings t))))
         (unless (equal got want)
           (throw 'fv5-fail (cons 'headings-mismatch (list got want))))))
      ('damage
       (let ((dmg (djot--edit-take-damage)))
         (when (and dmg
                    (not (and (consp dmg) (integerp (car dmg))
                              (integerp (cdr dmg))
                              (<= (point-min) (car dmg))
                              (<= (car dmg) (cdr dmg))
                              (<= (cdr dmg) (point-max)))))
           (throw 'fv5-fail (cons 'bad-damage dmg))))))
    (djot-fv--edits-check-snapshots snapshots kind)
    snapshots))

(defun djot-fv--edits-command (op)
  "Run OP and carry its command state into the next operation."
  (let* ((this-command (car op))
         (focus (djot-fv--edits-apply-op op)))
    ;; In particular, undo-only and undo-redo set this-command themselves.
    (setq last-command this-command)
    focus))

(defun djot-fv--edits-history (case mode stats)
  "Replay CASE under MODE with optional STATS.
Return the text after each editing command, including no-ops."
  (let ((last-command nil) (pending-undo-list nil) (undo-in-region nil)
        (focus (point-min)) history)
    (insert (car case))
    (setq buffer-undo-list nil)
    (undo-boundary)
    (djot-incremental-mode 1)
    (let* ((ev0 (djot-fv--edits-cold-check (buffer-string) focus))
           (snaps (djot-fv--edits-record-snapshot ev0 nil)))
      ;; Observation points are transparent to the undo command chain.
      (dolist (op (cdr case))
        (if (eq (car op) 'query)
            (when (eq mode 'interleaved)
              (setq snaps (djot-fv--edits-run-query
                           (nth 1 op) (nth 2 op) snaps)))
          (setq focus (djot-fv--edits-command op))
          (let ((text (buffer-string)))
            (when stats
              (let ((prev (if history (car history) (car case))))
                (cl-incf (gethash (if (equal text prev) 'noop 'edit)
                                  stats 0))))
            (push text history)
            (djot-fv--edits-check-snapshots snaps (list mode op))
            (when (eq mode 'step)
              (setq snaps (djot-fv--edits-record-snapshot
                           (djot-fv--edits-cold-check text focus) snaps))
              (djot-fv--edits-check-snapshots snaps (list 'after-step op))))))
      (setq snaps (djot-fv--edits-record-snapshot
                   (djot-fv--edits-cold-check (buffer-string) focus) snaps))
      (djot-incremental-mode -1)
      (djot-fv--edits-check-snapshots snaps (list mode 'disable))
      (unless (equal (djot-buffer-events) (djot-parse (buffer-string)))
        (throw 'fv5-fail (cons 'after-disable mode))))
    (nreverse history)))

(defun djot-fv--edits-step (case stats)
  "Replay CASE stepwise, counting actual publications in STATS.
Separate rejected reparses from successful results later discarded
because a different dirty range forced a rebuild."
  (let ((target (current-buffer)) (phase 'initial)
        (rebuild (symbol-function 'djot--edit-rebuild))
        (reparse (symbol-function 'djot--edit-reparse))
        (publish (symbol-function 'djot--edit-publish-ranges)))
    (cl-letf
        (((symbol-function 'djot--edit-rebuild)
          (lambda ()
            (when (eq target (current-buffer))
              (cl-incf (gethash phase stats 0))
              (setq phase 'rebuild))
            (funcall rebuild)))
         ((symbol-function 'djot--edit-reparse)
          (lambda (&rest args)
            (let ((result (apply reparse args)))
              (when (and (eq target (current-buffer)) (not result))
                (let ((kind (djot--rule-kind (nth 4 args))))
                  (cl-incf (gethash (cons 'reject kind) stats 0))))
              result)))
         ((symbol-function 'djot--edit-publish-ranges)
          (lambda (&rest args)
            (prog1 (apply publish args)
              (when (eq target (current-buffer))
                (dolist (replacement (nth 3 args))
                  (let ((rule (djot--range-rule (car replacement))))
                    (cl-incf (gethash (djot--rule-kind rule) stats 0)))))))))
      (djot-fv--edits-history case 'step stats))))

(defun djot-fv-edits-run-case (case &optional stats)
  "Run CASE = (DOC . OPS) in step, batch and interleaved modes.
Return nil on success or (CATEGORY . DETAILS) on failure.
Optional STATS is an equal hash table for stepwise operations."
  (catch 'fv5-fail
    (let ((history (with-temp-buffer
                     (if stats (djot-fv--edits-step case stats)
                       (djot-fv--edits-history case 'step nil)))))
      (dolist (mode '(batch interleaved))
        (with-temp-buffer
          (unless (equal history (djot-fv--edits-history case mode nil))
            (throw 'fv5-fail (list 'text-mismatch mode))))))))

;;;; Structured edit-sequence shrinker

(defun djot-fv--edits-shrink-list (items reproduces)
  "Drop chunks of ITEMS while REPRODUCES succeeds, preserving order."
  (let ((width (length items)))
    (while (> width 0)
      (let ((beg 0))
        (while (< beg (length items))
          (let* ((end (min (+ beg width) (length items)))
                 (trial (append (take beg items) (nthcdr end items))))
            (if (funcall reproduces trial)
                (setq items trial beg 0)
              (setq beg end)))))
      (setq width (/ width 2)))
    items))

(defun djot-fv--edits-shrink-op-payloads (doc ops reproduces)
  "Shrink strings in edit OPS on DOC while REPRODUCES succeeds."
  (let ((idx 0))
    (while (< idx (length ops))
      (let ((op (nth idx ops)))
        (pcase op
          (`(insert ,pos ,text)
           (let ((smaller
                  (djot-fv--shrink
                   text
                   (lambda (cand)
                     (let ((copy (copy-sequence ops)))
                       (setf (nth idx copy) (list 'insert pos cand))
                       (funcall reproduces (cons doc copy))))
                   nil)))
             (setf (nth idx ops) (list 'insert pos smaller))))
          (`(replace ,pos ,len ,text)
           (let ((smaller
                  (djot-fv--shrink
                   text
                   (lambda (cand)
                     (let ((copy (copy-sequence ops)))
                       (setf (nth idx copy) (list 'replace pos len cand))
                       (funcall reproduces (cons doc copy))))
                   nil)))
             (setf (nth idx ops) (list 'replace pos len smaller))))
          (`(narrow ,a ,b ,text)
           (let ((smaller
                  (djot-fv--shrink
                   text
                   (lambda (cand)
                     (let ((copy (copy-sequence ops)))
                       (setf (nth idx copy) (list 'narrow a b cand))
                       (funcall reproduces (cons doc copy))))
                   nil)))
             (setf (nth idx ops) (list 'narrow a b smaller))))))
      (setq idx (1+ idx)))
    ops))

(defun djot-fv-edits-shrink (case check)
  "Shrink failing (DOC . OPS) CASE under CHECK, preserving failure category.
Preserves legal op structure and the relative order of retained queries."
  (let* ((first (funcall check case))
         (last first))
    (when first
      (let* ((same (lambda (trial)
                     (let ((fail (funcall check trial)))
                       (when (equal (car fail) (car first))
                         (setq last fail)))))
             (doc (car case))
             (ops (djot-fv--edits-shrink-list
                   (cdr case)
                   (lambda (trial-ops) (funcall same (cons doc trial-ops)))))
             (doc1 (djot-fv--shrink
                    doc (lambda (d) (funcall same (cons d ops))) t))
             (doc2 (djot-fv--shrink
                    doc1 (lambda (d) (funcall same (cons d ops))) nil))
             (ops2 (djot-fv--edits-shrink-op-payloads
                    doc2 (copy-sequence ops) same)))
        (list :input case :failure first
              :reduced (cons doc2 ops2) :reduced-failure last)))))

(defun djot-fv-edits-check (property seed count check &optional max-ops)
  "Test PROPERTY on COUNT edit sequences from SEED using CHECK.
Signal `djot-fv-failure' with replay info and a shrunk sequence on failure."
  (dotimes (index count)
    (let* ((case (djot-fv-edits-sample seed index max-ops))
           (where (list :property property :seed seed :index index))
           (run (lambda (trial)
                  (condition-case err
                      (funcall check trial)
                    (error
                     (signal (car err)
                             (append (cdr err) where
                                     (list :input case :candidate trial)))))))
           (report (djot-fv-edits-shrink case run)))
      (when report
        (signal 'djot-fv-failure (append where report)))))
  count)

;;;; Refresh interruption, undo/redo and narrowing checks

(defun djot-fv--edits-check-interrupts ()
  "Interrupt refresh in reparse, prepare-prose and rebuild, then verify."
  (let ((fail
         (catch 'fv5-fail
           (let ((quits 0))
             ;; 1. Interrupt during dirty-range reparse (two dirty paragraphs).
             (with-temp-buffer
               (insert "Alpha one.\n\nBeta two.\n\nGamma three.\n")
               (djot-incremental-mode 1)
               (let* ((s0 (djot-buffer-events))
                      (snaps (djot-fv--edits-record-snapshot s0 nil))
                      (orig-reparse (symbol-function 'djot--edit-reparse))
                      (calls 0)
                      (tripped nil))
                 (goto-char 6) (insert "!")
                 (search-forward "Beta") (insert "?")
                 (let ((chunks-before
                        (copy-sequence (djot--cache-chunks djot--edit-cache)))
                       (dirty-before
                        (copy-sequence (djot--cache-dirty djot--edit-cache))))
                   (cl-letf (((symbol-function 'djot--edit-reparse)
                              (lambda (&rest args)
                                (setq calls (1+ calls))
                                (when (and (not tripped) (= calls 2))
                                  (setq tripped t quits (1+ quits))
                                  (signal 'quit nil))
                                (apply orig-reparse args))))
                     (condition-case nil (djot-buffer-events) (quit nil)))
                   (unless tripped
                     (error "FV5 reparse interrupt never triggered"))
                   ;; Atomicity: quit mid-refresh must not half-publish chunks.
                   (unless (equal (djot--cache-chunks djot--edit-cache)
                                  chunks-before)
                     (djot-fv-fail "FV5 reparse quit partially mutated chunks"))
                   (unless (equal (djot--cache-dirty djot--edit-cache)
                                  dirty-before)
                     (djot-fv-fail "FV5 reparse quit corrupted dirty queue")))
                 (djot-fv--edits-check-snapshots snaps 'after-reparse-quit)
                 (let ((s1 (djot-fv--edits-cold-check (buffer-string) (point))))
                   (setq snaps (djot-fv--edits-record-snapshot s1 snaps)))
                 (goto-char (point-max)) (insert "\nDelta.\n")
                 (djot-fv--edits-cold-check (buffer-string) (point))
                 (djot-fv--edits-check-snapshots
                  snaps 'after-reparse-followup)))
             ;; 2. Interrupt during djot--edit-prepare-prose (split & merge).
             (dolist (edit '(split merge))
               (with-temp-buffer
                 (insert "One alpha.\n\nTwo beta.\n\nThree gamma.\n")
                 (djot-incremental-mode 1)
                 (let* ((s0 (djot-buffer-events))
                        (snaps (djot-fv--edits-record-snapshot s0 nil))
                        (orig-prep (symbol-function 'djot--edit-prepare-prose))
                        (tripped nil))
                   (if (eq edit 'split)
                       (progn (goto-char 5) (insert "\n\n"))
                     (goto-char 1)
                     (search-forward "\n\n")
                     (delete-char -2)
                     (insert " "))
                   (cl-letf (((symbol-function 'djot--edit-prepare-prose)
                              (lambda (&rest args)
                                (unless tripped
                                  (setq tripped t quits (1+ quits))
                                  (signal 'quit nil))
                                (apply orig-prep args))))
                     (condition-case nil (djot-buffer-events) (quit nil)))
                   (unless tripped
                     (error "FV5 prepare-prose (%S) quit not triggered" edit))
                   (djot-fv--edits-check-snapshots snaps
                                                   (list 'prepare-quit edit))
                   (djot-fv--edits-cold-check (buffer-string) (point)))))
             ;; 3. Interrupt during djot--edit-rebuild.
             (with-temp-buffer
               (insert "# Title\n\nBody.\n")
               (djot-incremental-mode 1)
               (let* ((s0 (djot-buffer-events))
                      (snaps (djot-fv--edits-record-snapshot s0 nil))
                      (orig-parse (symbol-function 'djot--block-parse))
                      (tripped nil))
                 (goto-char (point-min)) (insert "[r]: /x\n\n")
                 (cl-letf (((symbol-function 'djot--block-parse)
                            (lambda (&rest args)
                              (unless tripped
                                (setq tripped t quits (1+ quits))
                                (signal 'quit nil))
                              (apply orig-parse args))))
                   (condition-case nil (djot-buffer-events) (quit nil)))
                 (unless tripped
                   (error "FV5 rebuild interrupt never triggered"))
                 (djot-fv--edits-check-snapshots snaps 'after-rebuild-quit)
                 (djot-fv--edits-cold-check (buffer-string) (point))))
             ;; 4. Trim both indexes, then quit before publishing the range.
             (with-temp-buffer
               (insert "Alpha\n\nBeta\n")
               (djot-incremental-mode 1)
               (let ((snaps (djot-fv--edits-record-snapshot
                             (djot-buffer-events) nil))
                     (trim (symbol-function 'djot--edit-trim-tail))
                     trimmed)
                 (goto-char 6)
                 (insert "\n")
                 (cl-letf (((symbol-function 'djot--edit-trim-tail)
                            (lambda (&rest args)
                              (setq trimmed (apply trim args))))
                           ((symbol-function 'djot--edit-reparse)
                            (lambda (&rest _)
                              (unless (eq trimmed 6)
                                (error "Missing tail trim"))
                              (cl-incf quits)
                              (signal 'quit nil))))
                   (condition-case nil (djot-buffer-events) (quit nil)))
                 (djot-fv--edits-check-snapshots snaps 'after-trim-quit)
                 (djot-fv--edits-cold-check (buffer-string) 7)
                 (djot-fv--edits-check-snapshots snaps 'after-trim-retry)))
             quits))))
    (if (integerp fail) fail (djot-fv-fail "FV5 interrupt failed: %S" fail))))

(defun djot-fv--edits-check-undo-redo-narrow ()
  "Verify multi-step undo, redo, narrowing and full snapshot preservation."
  (let ((res
         (catch 'fv5-fail
           (with-temp-buffer
             (insert (concat "# Head\n\nFirst *a*.\n\nSecond _b_.\n\n"
                             "| x | y |\n|---|---|\n| 1 | 2 |\n"))
             (setq buffer-undo-list nil)
             (undo-boundary)
             (djot-incremental-mode 1)
             (let* ((ev0 (djot-fv--edits-cold-check (buffer-string) 1))
                    (snaps (djot-fv--edits-record-snapshot ev0 nil))
                    (history (list (buffer-string))))
               ;; Four undoable edits: inline, split, heading and table.
               (goto-char 15) (insert " \u4e2d") (undo-boundary)
               (push (buffer-string) history)
               (setq snaps (djot-fv--edits-record-snapshot
                            (djot-fv--edits-cold-check (buffer-string) (point))
                            snaps))
               (goto-char 12) (insert "\n\nMid.\n\n") (undo-boundary)
               (push (buffer-string) history)
               (setq snaps (djot-fv--edits-record-snapshot
                            (djot-fv--edits-cold-check (buffer-string) (point))
                            snaps))
               (goto-char 3) (insert "New ") (undo-boundary)
               (push (buffer-string) history)
               (setq snaps (djot-fv--edits-record-snapshot
                            (djot-fv--edits-cold-check (buffer-string) (point))
                            snaps))
               (let ((inhibit-message t))
                 (goto-char (point-min))
                 (search-forward "| 1") (insert "9") (undo-boundary)
                 (push (buffer-string) history)
                 (setq snaps (djot-fv--edits-record-snapshot
                              (djot-fv--edits-cold-check
                               (buffer-string) (point))
                              snaps))
                 ;; Undo all 4 steps one by one (chaining via `last-command').
                 (let ((last-command nil))
                   (dotimes (_ 4)
                     (undo-only 1)
                     (undo-boundary)
                     (setq last-command 'undo)
                     (setq snaps (djot-fv--edits-record-snapshot
                                  (djot-fv--edits-cold-check
                                   (buffer-string) (point))
                                  snaps))
                     (djot-fv--edits-check-snapshots snaps 'undo)))
                 (unless (equal (buffer-string) (car (last history)))
                   (djot-fv-fail "FV5 undo did not return to initial document"))
                 ;; Redo all 4 steps one by one.
                 (let ((last-command nil))
                   (dotimes (_ 4)
                     (undo-redo 1)
                     (undo-boundary)
                     (setq last-command 'undo-redo)
                     (setq snaps (djot-fv--edits-record-snapshot
                                  (djot-fv--edits-cold-check
                                   (buffer-string) (point))
                                  snaps))
                     (djot-fv--edits-check-snapshots snaps 'redo)))
                 (unless (equal (buffer-string) (car history))
                   (djot-fv-fail "FV5 redo did not return to latest document"))
                 ;; Narrow, query, edit, undo while narrowed, then widen.
                 (let ((a 10) (b (min (point-max) 35)))
                   (save-restriction
                     (narrow-to-region a b)
                     (let ((sub (buffer-substring-no-properties
                                 (point-min) (point-max))))
                       (unless (equal (djot-buffer-events) (djot-parse sub))
                         (djot-fv-fail "FV5 narrowed events mismatch"))
                       (unless (equal (djot-events-to-html
                                       (djot-buffer-events))
                                      (djot-render-html sub))
                         (djot-fv-fail "FV5 narrowed html mismatch")))
                     (goto-char (point-min))
                     (insert "NARROW ")
                     (undo-boundary)
                     (let ((sub2 (buffer-substring-no-properties
                                  (point-min) (point-max))))
                       (unless (equal (djot-buffer-events) (djot-parse sub2))
                         (djot-fv-fail
                          "FV5 narrowed post-edit events mismatch")))
                     (let ((last-command nil))
                       (undo-only 1)))))
               (djot-fv--edits-cold-check (buffer-string) (point))
               (djot-fv--edits-check-snapshots snaps 'final)
               (length snaps))))))
    (if (integerp res) res (djot-fv-fail
                            "FV5 undo-redo-narrow failed: %S" res))))

;;;; ERT entry points and extended sweep

(defun djot-fv--edits-batch (n max-ops)
  "Check N seeded histories with MAX-OPS and return stepwise counts."
  (let ((stats (make-hash-table :test #'equal)))
    (djot-fv-edits-check
     'fv5-edits 501501 n (lambda (case) (djot-fv-edits-run-case case stats))
     max-ops)
    (should (= (gethash 'initial stats 0) n))
    (dolist (key '(edit noop rebuild paragraph))
      (should (> (gethash key stats 0) 0)))
    stats))

(ert-deftest djot-fv-edits-seeded ()
  "Compare step, batch and interleaved incremental edits against cold start."
  (djot-fv--edits-batch 24 10))

(ert-deftest djot-fv-edits-local-rules ()
  "Require each local rule to publish and unsafe edits to rebuild."
  ;; Each edit should publish its rule, except a final fallback if listed.
  ;; Test ID collision, old ID reuse and new references in separate caches.
  (dolist (row
           '((paragraph nil "Alpha\n\nBeta\n" (insert 6 "\n") (query block 7))
             (attributed nil "{.cls}\nAlpha one.\n\nBeta\n" (insert 13 "!"))
             (definition nil ": term\n\n  Alpha one.\n" (insert 19 "!"))
             (item nil "- Alpha one.\n- Beta\n" (insert 11 "!"))
             (quote nil "> Alpha one.\n> Beta\n" (insert 11 "!"))
             (table nil "| a | b |\n|---|---|\n| 1 | 2 |\n" (insert 24 "2"))
             (heading reject "# Head\n\n# Head2\n\nAlpha\n"
                      (insert 3 "New ") (replace 15 5 "New Head"))
             (heading nil "# Head\n\n# Head2\n\nAlpha\n"
                      (insert 3 "New ") (delete 19 1))
             (heading stale "# Head\n\n# Head2\n\nAlpha\n"
                      (insert 3 "New ") (insert 27 " [New Head][]"))
             (heading reject "# a-1\n\n# a\n\n# a\n"
                      (replace 3 3 "b"))
             (code reject "~~~\nAlpha\nBeta\n~~~\n"
                   (insert 9 "!") (insert 12 "~~~\n"))))
    (pcase-let ((`(,kind ,fallback . ,case) row)
                (stats (make-hash-table :test #'equal)))
      (ert-info ((format "Local rule %S" row))
        (should-not (djot-fv-edits-run-case case stats))
        (let ((edits (cl-count-if-not (lambda (op) (eq (car op) 'query))
                                      (cdr case))))
          (should (= (gethash 'edit stats 0) edits))
          (should (= (gethash kind stats 0) (if fallback (1- edits) edits))))
        (should (= (gethash 'initial stats 0) 1))
        (should (= (gethash 'rebuild stats 0) (if fallback 1 0)))
        (should (= (gethash (cons 'reject kind) stats 0)
                   (if (eq fallback 'reject) 1 0)))))))

(ert-deftest djot-fv-edits-commands ()
  "Check consecutive undo and redo, exhaustion and unexpected failures."
  (let ((case '("x" (undo) (redo) (insert 2 "a") (insert 3 "b")
                (undo) (undo) (undo) (redo) (redo) (redo))))
    (should (equal (with-temp-buffer
                     (djot-fv--edits-history case 'step nil))
                   '("x" "x" "xa" "xab" "xa" "x" "x" "xa" "xab" "xab"))))
  (cl-letf (((symbol-function 'undo-only)
             (lambda (_) (user-error "Unexpected undo failure"))))
    (should-error (djot-fv--edits-command '(undo)) :type 'user-error)))

(ert-deftest djot-fv-edits-interrupt-recovery ()
  "Verify cache recovery after quit in each refresh phase."
  (should (= 5 (djot-fv--edits-check-interrupts))))

(ert-deftest djot-fv-edits-undo-redo-narrow ()
  "Verify multi-step undo/redo, narrowing and all retained snapshots."
  (should (= 13 (djot-fv--edits-check-undo-redo-narrow))))

(ert-deftest djot-fv-edits-shrinker ()
  "Shrink an edit sequence while preserving category, legality and query order."
  (let* ((case (cons "Line one.\nLine two.\n"
                     '((insert 1 "aaa")
                       (query block 1)
                       (insert 5 "xxxBADyyy")
                       (delete 2 1)
                       (query events 2)
                       (insert 1 "zzz")
                       (query html 3))))
         ;; Require BOTH an edit inserting "BAD" AND (query events _) before
         ;; (query html _), while a smaller unrelated bug fires on empty doc.
         (check
          (lambda (trial)
            (let* ((doc (car trial))
                   (ops (cdr trial))
                   (has-bad (cl-some
                             (lambda (op)
                               (and (eq (car op) 'insert)
                                    (string-search "BAD" (nth 2 op))))
                             ops))
                   (qs (cl-remove-if-not (lambda (op) (eq (car op) 'query))
                                         ops))
                   (seen-ev nil)
                   (ordered nil))
              (dolist (q qs)
                (when (eq (nth 1 q) 'events) (setq seen-ev t))
                (when (and seen-ev (eq (nth 1 q) 'html)) (setq ordered t)))
              (cond
               ((and has-bad ordered) '(target-bug . ok))
               ((string-empty-p doc) '(other-bug . empty))
               (t nil)))))
         (rep (djot-fv-edits-shrink case check))
         (red (plist-get rep :reduced)))
    (should (equal (car (plist-get rep :failure)) 'target-bug))
    (should (equal (car (plist-get rep :reduced-failure)) 'target-bug))
    (should (equal (car red) ""))
    (should (equal (cdr red)
                   '((insert 5 "BAD") (query events 2) (query html 3))))
    ;; Replay with the original coordinates clamped to the reduced document.
    (should-not (djot-fv-edits-run-case red))
    (should (equal (funcall check red) (plist-get rep :reduced-failure)))))

(defun djot-fv-edits-check-full ()
  "Run the FV5 sweep over 256 seeded edit histories."
  (let ((stats (djot-fv--edits-batch 256 18))
        (quits (djot-fv--edits-check-interrupts))
        (snaps (djot-fv--edits-check-undo-redo-narrow)))
    (should (= quits 5))
    (should (= snaps 13))
    (princ (format "FV5 histories=256 stats=%S quits=%d snaps=%d\n"
                   stats quits snaps))))

(provide 'djot-fv-edits)
;;; djot-fv-edits.el ends here
