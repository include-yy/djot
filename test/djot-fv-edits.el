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

(defun djot-fv--edits-check-snapshots (snapshots tag)
  "Verify every retained (EVENTS . PRINTED) entry in SNAPSHOTS is untouched."
  (let ((print-level nil) (print-length nil))
    (dolist (snap snapshots)
      (unless (equal (prin1-to-string (car snap)) (cdr snap))
        (throw 'fv5-fail (cons 'snapshot-mutated tag))))))

(defun djot-fv--edits-record-snapshot (events snapshots)
  "Return SNAPSHOTS with (EVENTS . PRINTED) prepended."
  (let ((print-level nil) (print-length nil))
    (cons (cons events (prin1-to-string events)) snapshots)))

(defun djot-fv--edits-cold-check (str focus)
  "Compare current buffer queries at FOCUS against an independent cold buffer."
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
    ('(undo)
     (let ((inhibit-message t))
       (ignore-errors (undo-only 1) (undo-boundary)))
     (point))
    ('(redo)
     (let ((inhibit-message t))
       (ignore-errors (undo-redo 1) (undo-boundary)))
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

(defun djot-fv-edits-run-case (case &optional stats)
  "Run CASE = (DOC . OPS) in step, batch and interleaved modes.
Return nil on success or (CATEGORY . DETAILS) on failure.
When STATS vector [EDITS REBUILDS] is given, count edits and rebuilds."
  (catch 'fv5-fail
    (let ((doc (car case))
          (ops (cdr case))
          (orig-rebuild (symbol-function 'djot--edit-rebuild))
          target-buf)
      (cl-letf (((symbol-function 'djot--edit-rebuild)
                 (lambda ()
                   (when (and stats (eq (current-buffer) target-buf))
                     (aset stats 1 (1+ (aref stats 1))))
                   (funcall orig-rebuild))))
        (dolist (mode '(step batch interleaved))
          (with-temp-buffer
            (setq target-buf (and (eq mode 'step) (current-buffer)))
            (insert doc)
            (setq buffer-undo-list nil)
            (undo-boundary)
            (djot-incremental-mode 1)
            (let* ((ev0 (djot-fv--edits-cold-check (buffer-string) (point-min)))
                   (snapshots (djot-fv--edits-record-snapshot ev0 nil))
                   (last-focus (point-min)))
              (dolist (op ops)
                (if (eq (car op) 'query)
                    (when (eq mode 'interleaved)
                      (setq snapshots
                            (djot-fv--edits-run-query
                             (nth 1 op) (nth 2 op) snapshots)))
                  (let ((focus (djot-fv--edits-apply-op op)))
                    (when (and stats (eq mode 'step))
                      (aset stats 0 (1+ (aref stats 0))))
                    (setq last-focus (or focus last-focus))
                    (djot-fv--edits-check-snapshots snapshots (list mode op))
                    (when (eq mode 'step)
                      (let ((ev (djot-fv--edits-cold-check
                                 (buffer-string) last-focus)))
                        (setq snapshots
                              (djot-fv--edits-record-snapshot ev snapshots))
                        (djot-fv--edits-check-snapshots
                         snapshots (list 'after-step op)))))))
              ;; Final full cold-start verification for all three modes.
              (let ((final-ev (djot-fv--edits-cold-check
                               (buffer-string) last-focus)))
                (setq snapshots
                      (djot-fv--edits-record-snapshot final-ev snapshots)))
              ;; Disabling incremental mode must not mutate prior snapshots.
              (djot-incremental-mode -1)
              (djot-fv--edits-check-snapshots snapshots (list mode 'disable))
              (unless (equal (djot-buffer-events) (djot-parse (buffer-string)))
                (throw 'fv5-fail (cons 'after-disable mode)))))))
      nil)))

;;;; Structured edit-sequence shrinker

(defun djot-fv--edits-shrink-list (items reproduces)
  "Shrink list ITEMS by dropping chunks, preserving order of kept elements."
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
  "Shrink string payloads inside edit OPS while REPRODUCES still accepts."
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
           (report (djot-fv-edits-shrink case check)))
      (when report
        (signal 'djot-fv-failure
                (append (list :property property :seed seed :index index)
                        report)))))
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
                     (error "FV5 reparse quit partially mutated chunks"))
                   (unless (equal (djot--cache-dirty djot--edit-cache)
                                  dirty-before)
                     (error "FV5 reparse quit corrupted dirty queue")))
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
             quits))))
    (if (integerp fail) fail (error "FV5 interrupt failed: %S" fail))))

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
                   (error "FV5 undo did not return to initial document"))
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
                   (error "FV5 redo did not return to latest document"))
                 ;; Narrow, query, edit, undo while narrowed, then widen.
                 (let ((a 10) (b (min (point-max) 35)))
                   (save-restriction
                     (narrow-to-region a b)
                     (let ((sub (buffer-substring-no-properties
                                 (point-min) (point-max))))
                       (unless (equal (djot-buffer-events) (djot-parse sub))
                         (error "FV5 narrowed events mismatch"))
                       (unless (equal (djot-events-to-html
                                       (djot-buffer-events))
                                      (djot-render-html sub))
                         (error "FV5 narrowed html mismatch")))
                     (goto-char (point-min))
                     (insert "NARROW ")
                     (undo-boundary)
                     (let ((sub2 (buffer-substring-no-properties
                                  (point-min) (point-max))))
                       (unless (equal (djot-buffer-events) (djot-parse sub2))
                         (error "FV5 narrowed post-edit events mismatch")))
                     (let ((last-command nil))
                       (undo-only 1)))))
               (djot-fv--edits-cold-check (buffer-string) (point))
               (djot-fv--edits-check-snapshots snaps 'final)
               (length snaps))))))
    (if (integerp res) res (error "FV5 undo-redo-narrow failed: %S" res))))

;;;; ERT entry points and extended sweep

(ert-deftest djot-fv-edits-seeded ()
  "Compare step, batch and interleaved incremental edits against cold start."
  (let ((stats (vector 0 0)))
    (should (= 24 (djot-fv-edits-check
                   'fv5-edits 501501 24
                   (lambda (case) (djot-fv-edits-run-case case stats))
                   10)))
    ;; Confirm local incremental paths actually fired (not all rebuilds).
    (should (> (aref stats 0) (aref stats 1)))))

(ert-deftest djot-fv-edits-interrupt-recovery ()
  "Verify cache recovery after quit during reparse, prepare-prose and rebuild."
  (should (= 4 (djot-fv--edits-check-interrupts))))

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
                   '((insert 5 "BAD") (query events 2) (query html 3))))))

(defun djot-fv-edits-check-full ()
  "Run extended FV5 check across 256 seeded edit histories."
  (let ((stats (vector 0 0))
        (quits (djot-fv--edits-check-interrupts))
        (snaps (djot-fv--edits-check-undo-redo-narrow)))
    (djot-fv-edits-check
     'fv5-edits-full 501501 256
     (lambda (case) (djot-fv-edits-run-case case stats))
     18)
    (princ (format "FV5 histories=256 edits=%d rebuilds=%d quits=%d snaps=%d\n"
                   (aref stats 0) (aref stats 1) quits snaps))))

(provide 'djot-fv-edits)
;;; djot-fv-edits.el ends here
