;;; djot-fv-index.el --- Interval index algebra -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV4 checks for the deferred-offset interval indexes in
;; `djot-incremental.el': `djot--edit-locate', `djot--edit-shift',
;; `djot--edit-containing', `djot--edit-expand-offsets',
;; `djot--edit-localize', `djot--edit-overwrite' and `djot--edit-resize'.
;;
;; Source coordinate convention: buffer positions are 1-based integers
;; (matching Emacs point), though the index algebra holds over all
;; integers.  A valid interval table has non-negative widths
;; (beg_i <= end_i) and non-overlapping ordered bounds
;; (end_i <= beg_{i+1}).  A shift (slot, delta) is legal when
;; 0 <= slot < n and beg_slot <= end_slot + delta.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-incremental)
(require 'djot-fv)

;;;; Independent linear reference model

(defun djot-fv--idx-log2-bound (n)
  "Return the exact Lean-proven visit cap (floor (log2 n)) + 1 for N > 0."
  (let ((k 0) (v n))
    (while (> v 1)
      (setq v (ash v -1) k (1+ k)))
    (1+ k)))

(defun djot-fv--idx-valid-p (expected)
  "Return non-nil if EXPECTED vector of (BEG . END) is ordered non-overlapping."
  (let ((n (length expected)) (ok t))
    (dotimes (i n)
      (let ((cur (aref expected i)))
        (unless (<= (car cur) (cdr cur))
          (setq ok nil))
        (when (< (1+ i) n)
          (unless (<= (cdr cur) (car (aref expected (1+ i))))
            (setq ok nil)))))
    ok))

(defun djot-fv--idx-linear-locate (expected key)
  "Return the first index in EXPECTED whose end is >= KEY, or nil."
  (let ((n (length expected)) (i 0) found)
    (while (and (< i n) (not found))
      (when (>= (cdr (aref expected i)) key)
        (setq found i))
      (setq i (1+ i)))
    found))

(defun djot-fv--idx-linear-containing (expected beg end)
  "Find the expected slot covering BEG..END in the linear model EXPECTED."
  (when-let* ((slot (djot-fv--idx-linear-locate expected beg))
              (bounds (aref expected slot)))
    (and (<= (car bounds) beg) (<= end (cdr bounds)) slot)))

(defun djot-fv--idx-eager-shift (expected slot delta)
  "Return a fresh copy of EXPECTED with SLOT end and suffix shifted by DELTA."
  (let* ((n (length expected))
         (out (make-vector n nil)))
    (dotimes (i n)
      (let ((b (aref expected i)))
        (aset out i
              (cond
               ((< i slot) (cons (car b) (cdr b)))
               ((= i slot) (cons (car b) (+ (cdr b) delta)))
               (t (cons (+ (car b) delta) (+ (cdr b) delta)))))))
    out))

(defun djot-fv--idx-eager-overwrite (expected slot entries delta)
  "Return a fresh copy of EXPECTED replacing SLOT.. with ENTRIES and DELTA."
  (let* ((n (length expected))
         (cnt (length entries))
         (out (make-vector n nil)))
    (dotimes (i n)
      (aset out i
            (cond
             ((< i slot)
              (let ((b (aref expected i))) (cons (car b) (cdr b))))
             ((< i (+ slot cnt))
              (let ((e (nth (- i slot) entries))) (cons (car e) (cdr e))))
             (t
              (let ((b (aref expected i)))
                (cons (+ (car b) delta) (+ (cdr b) delta)))))))
    out))

(defun djot-fv--idx-eager-resize (expected slot count entries delta)
  "Return a fresh copy of EXPECTED splicing ENTRIES at SLOT..SLOT+COUNT."
  (let* ((n (length expected))
         (m (length entries))
         (out (make-vector (+ (- n count) m) nil))
         (j 0))
    (dotimes (i slot)
      (let ((b (aref expected i)))
        (aset out j (cons (car b) (cdr b)))
        (setq j (1+ j))))
    (dolist (e entries)
      (aset out j (cons (car e) (cdr e)))
      (setq j (1+ j)))
    (let ((i (+ slot count)))
      (while (< i n)
        (let ((b (aref expected i)))
          (aset out j (cons (+ (car b) delta) (+ (cdr b) delta)))
          (setq i (1+ i) j (1+ j)))))
    out))

(defun djot-fv--idx-eager-chunks (chunks slot count new-count cdelta)
  "Splice NEW-COUNT indices into CHUNKS at SLOT in place of COUNT entries.
Adjust each later chunk number by CDELTA."
  (let* ((n (length chunks))
         (base (if (< slot n) (aref chunks slot) n))
         (out (make-vector (+ (- n count) new-count) nil))
         (j 0))
    (dotimes (i slot)
      (aset out j (aref chunks i))
      (setq j (1+ j)))
    (dotimes (k new-count)
      (aset out j (+ base k))
      (setq j (1+ j)))
    (let ((i (+ slot count)))
      (while (< i n)
        (aset out j (+ (aref chunks i) cdelta))
        (setq i (1+ i) j (1+ j))))
    out))

;;;; Node snapshot and verification helpers

(defun djot-fv--idx-snapshot (index)
  "Copy every slot of INDEX, including chunk numbers and nested payloads.
The synthetic range and block fixtures contain acyclic lists and vectors."
  (copy-tree index t))

(defun djot-fv--idx-count-mutations (before index slot)
  "Count entries whose raw fields changed from BEFORE to INDEX.
Signal an error if any slot strictly below SLOT was modified."
  (let ((n (length index)) (changed 0))
    (dotimes (i n)
      (let* ((old (aref before i))
             (cur (aref index i)))
        (unless (equal old cur)
          (when (< i slot)
            (djot-fv-fail
             "FV4 shift(%d) mutated earlier slot %d: %S -> %S"
             slot i old cur))
          (setq changed (1+ changed)))))
    changed))

(defun djot-fv--idx-verify (index expected &optional chunks paths exp-paths)
  "Check INDEX against EXPECTED bounds and optional CHUNKS.
If PATHS is non-nil, compare its values with EXP-PATHS."
  (unless (djot-fv--idx-valid-p expected)
    (error "FV4 invalid expected intervals %S" expected))
  (let* ((n (length expected))
         (offsets (make-vector n 0)))
    (unless (= (length index) n)
      (djot-fv-fail
       "FV4 length mismatch: index=%d expected=%d" (length index) n))
    (djot--edit-expand-offsets index offsets 0 n 0)
    ;; Out-of-range by-slot query past the end must return nil.
    (when (djot--edit-locate index n t)
      (djot-fv-fail "FV4 locate by-slot past end returned non-nil for n=%d" n))
    (when (zerop n)
      (when (or (djot--edit-locate index 0)
                (djot--edit-locate index 1)
                (djot--edit-containing index 1 1))
        (djot-fv-fail "FV4 non-nil lookup on empty index")))
    (dotimes (i n)
      (let* ((entry (aref index i))
             (bounds (aref expected i))
             (off (aref offsets i))
             (hit (djot--edit-locate index i t)))
        (unless (and hit (= (car hit) i) (= (cdr hit) off))
          (djot-fv-fail "FV4 locate by-slot %d: hit=%S expand=%d" i hit off))
        (unless (and (= (+ off (djot--node-beg entry)) (car bounds))
                     (= (+ off (djot--node-end entry)) (cdr bounds)))
          (djot-fv-fail
           "FV4 real bounds mismatch at %d: got=(%d . %d) want=%S"
           i (+ off (djot--node-beg entry))
           (+ off (djot--node-end entry)) bounds))
        (when chunks
          (unless (= (djot--range-chunk entry) (aref chunks i))
            (djot-fv-fail
             "FV4 chunk mismatch at %d: got=%d want=%d"
             i (djot--range-chunk entry) (aref chunks i))))
        (when paths
          (let ((got (gethash entry paths))
                (want (aref exp-paths i)))
            (unless (equal got want)
              (djot-fv-fail
               "FV4 path mismatch at %d: got=%S want=%S"
               i got want))))))
    (when paths
      (unless (= (hash-table-count paths) n)
        (djot-fv-fail
         "FV4 paths count=%d expected=%d" (hash-table-count paths) n)))
    ;; Exhaustively probe locate-by-pos and containing around all boundaries.
    (when (> n 0)
      (let* ((first-beg (car (aref expected 0)))
             (last-end (cdr (aref expected (1- n))))
             (keys (list (- first-beg 2) (1- first-beg)
                         (1+ last-end) (+ last-end 5))))
        (dotimes (i n)
          (let* ((b (car (aref expected i)))
                 (e (cdr (aref expected i)))
                 (mid (/ (+ b e) 2)))
            (dolist (k (list (1- b) b (1+ b) mid (1- e) e (1+ e)))
              (push k keys))))
        (setq keys (sort keys #'<))
        (let ((prev nil))
          (dolist (k keys)
            (unless (eql k prev)
              (setq prev k)
              (let ((want-slot (djot-fv--idx-linear-locate expected k))
                    (got (djot--edit-locate index k)))
                (if (null want-slot)
                    (when got
                      (djot-fv-fail "FV4 locate(%d) want=nil got=%S" k got))
                  (unless (and got (= (car got) want-slot)
                               (= (cdr got) (aref offsets want-slot)))
                    (djot-fv-fail
                     "FV4 locate(%d) want=(%d . %d) got=%S"
                     k want-slot (aref offsets want-slot) got)))))))
        ;; Check containing on edges, interiors, gaps, adjacent touches, oob.
        (let ((spans (list (cons (1- first-beg) (1- first-beg))
                           (cons (1- first-beg) first-beg)
                           (cons (1+ last-end) (1+ last-end))
                           (cons last-end (1+ last-end)))))
          (dotimes (i n)
            (let* ((b (car (aref expected i)))
                   (e (cdr (aref expected i)))
                   (mid (/ (+ b e) 2)))
              (dolist (sp (list (cons b b) (cons e e) (cons b e)
                                (cons b mid) (cons mid e)
                                (cons (1- b) e) (cons b (1+ e))
                                (cons e (1+ e))))
                (push sp spans))
              (when (< (1+ i) n)
                (let* ((nb (car (aref expected (1+ i))))
                       (ne (cdr (aref expected (1+ i)))))
                  (push (cons e nb) spans)
                  (push (cons b ne) spans)
                  (when (< (1+ e) nb)
                    (push (cons (1+ e) (1+ e)) spans))))))
          (dolist (sp spans)
            (let ((got (djot--edit-containing index (car sp) (cdr sp)))
                  (want (djot-fv--idx-linear-containing
                         expected (car sp) (cdr sp))))
              (unless (equal got want)
                (djot-fv-fail
                 "FV4 containing(%d, %d) want=%S got=%S"
                 (car sp) (cdr sp) want got)))))))))

(defun djot-fv--idx-make-initial (n layout)
  "Build initial (RANGES BLOCKS EXPECTED CHUNKS PATHS EXP-PATHS) for N, LAYOUT."
  (let ((ranges (make-vector n nil))
        (blocks (make-vector n nil))
        (expected (make-vector n nil))
        (chunks (make-vector n nil))
        (paths (make-hash-table :test #'eq))
        (exp-paths (make-vector n nil))
        (pos 1)
        (rule (djot--make-rule 'paragraph)))
    (dotimes (i n)
      (let* ((width (pcase layout
                      ('sep (+ 3 (mod i 4)))
                      ('adj (+ 2 (mod i 3)))
                      ('mix (if (zerop (mod i 3)) 0 (+ 2 (mod i 5))))))
             (gap (pcase layout
                    ('sep 2)
                    ('adj 0)
                    ('mix (mod i 3))))
             (beg pos)
             (end (+ pos width))
             (blk (djot--make-block beg end 0 'paragraph))
             (tag (list 'blk i beg)))
        (aset ranges i (djot--make-range beg end 0 i rule nil))
        (aset blocks i blk)
        (aset expected i (cons beg end))
        (aset chunks i i)
        (puthash blk tag paths)
        (aset exp-paths i tag)
        (setq pos (+ end gap))))
    (list ranges blocks expected chunks paths exp-paths)))

(defun djot-fv--idx-do-shift (index expected slot delta &optional check-work)
  "Shift INDEX and EXPECTED at SLOT by DELTA.
With CHECK-WORK, bound the number of entries with changed fields."
  (let* ((n (length index))
         (before (djot-fv--idx-snapshot index))
         (next-exp (djot-fv--idx-eager-shift expected slot delta)))
    (djot--edit-shift index slot delta)
    (let ((mutated (djot-fv--idx-count-mutations before index slot)))
      (when (and check-work (not (zerop delta)))
        (let ((cap (djot-fv--idx-log2-bound n)))
          (when (> mutated cap)
            (djot-fv-fail
             "FV4 shift(%d, %d) on n=%d mutated %d > %d entries"
             slot delta n mutated cap))))
      (cons next-exp mutated))))

(defun djot-fv--idx-make-fresh-spans (beg end count)
  "Partition [BEG..END] into COUNT valid non-overlapping (B . E) pairs."
  (if (zerop count) nil
    (let* ((avail (- end beg))
           (step (/ avail count))
           (cur beg)
           out)
      (dotimes (k count)
        (let* ((next (if (= k (1- count)) end (+ cur step)))
               ;; Leave a 1-char gap when space allows, else touch cleanly.
               (hi (if (and (< k (1- count)) (> (- next cur) 1))
                       (1- next) next)))
          (push (cons cur hi) out)
          (setq cur next)))
      (nreverse out))))

;;;; Structured FV4 checks

(defun djot-fv--idx-check-shifts (sizes)
  "Run non-monotone shift sequences across SIZES and all three layouts."
  (let ((total-steps 0) (max-mutated 0))
    (dolist (layout '(sep adj mix))
      (dolist (n sizes)
        (pcase-let* ((`(,ranges ,blocks ,expected ,chunks ,paths ,exp-paths)
                      (djot-fv--idx-make-initial n layout))
                     (steps (max 6 (min 24 (* 2 n)))))
          (djot-fv--idx-verify ranges expected chunks)
          (djot-fv--idx-verify blocks expected nil paths exp-paths)
          (dotimes (step steps)
            (let* ((slot (cond
                          ((= step 0) 0)
                          ((= step 1) (1- n))
                          (t (mod (+ 5 (* 13 step)) n))))
                   (bounds (aref expected slot))
                   (width (- (cdr bounds) (car bounds)))
                   (delta (pcase (mod step 5)
                            (0 7)
                            (1 (- width))
                            (2 (- (min width 2)))
                            (3 0)
                            (_ 3)))
                   (rres (djot-fv--idx-do-shift ranges expected slot delta t))
                   (bres (djot-fv--idx-do-shift blocks expected slot delta t)))
              (setq expected (car rres)
                    total-steps (1+ total-steps)
                    max-mutated (max max-mutated (cdr rres) (cdr bres)))
              (djot-fv--idx-verify ranges expected chunks)
              (djot-fv--idx-verify blocks expected nil paths exp-paths)))
          ;; Verify exact +d/-d cancellation on the accumulated tree.
          (let* ((slot (/ n 2))
                 (saved expected)
                 (r1 (djot-fv--idx-do-shift ranges expected slot 19 t)))
            (setq expected (car r1))
            (djot--edit-shift blocks slot 19)
            (djot-fv--idx-verify ranges expected chunks)
            (let ((r2 (djot-fv--idx-do-shift ranges expected slot -19 t)))
              (setq expected (car r2)))
            (djot--edit-shift blocks slot -19)
            (unless (equal expected saved)
              (djot-fv-fail "FV4 cancellation failed"))
            (djot-fv--idx-verify ranges expected chunks)
            (djot-fv--idx-verify blocks expected nil paths exp-paths)))))
    (list total-steps max-mutated)))

(defun djot-fv--idx-check-work ()
  "Check net mutation counts and detect unnecessary offset expansion."
  ;; A throwaway expansion leaves no changed slots.  Probe the actual
  ;; function in both builds and calibrate on verification after shifts.
  (let ((expand (symbol-function 'djot--edit-expand-offsets))
        (shift (symbol-function 'djot--edit-shift))
        (expansions 0) (shifts 0))
    (cl-letf (((symbol-function 'djot--edit-expand-offsets)
               (lambda (&rest args)
                 (cl-incf expansions)
                 (apply expand args)))
              ((symbol-function 'djot--edit-shift)
               (lambda (index slot delta)
                 (cl-incf shifts)
                 (let ((before expansions))
                   (prog1 (funcall shift index slot delta)
                     (unless (= before expansions)
                       (djot-fv-fail
                        "FV4 shift(%d) expanded offsets" slot)))))))
      (prog1 (djot-fv--idx-work-sweep)
        (unless (and (> shifts 0) (> expansions 0))
          (error "FV4 inactive probe: %d shifts, %d expansions"
                 shifts expansions))))))

(defun djot-fv--idx-work-sweep ()
  "Verify logarithmic mutation counts and retained deferred shifts."
  (let ((max-seen 0))
    (dolist (n '(64 128 256))
      (pcase-let* ((`(,ranges _ ,expected _ _ _)
                    (djot-fv--idx-make-initial n 'sep))
                   (cap (djot-fv--idx-log2-bound n)))
        ;; Shift slot 0: an eager O(n) implementation would mutate all N slots.
        (let ((res (djot-fv--idx-do-shift ranges expected 0 11 t)))
          (setq expected (car res)
                max-seen (max max-seen (cdr res)))
          (when (> (cdr res) cap)
            (djot-fv-fail
             "FV4 n=%d slot=0 mutated=%d > cap=%d" n (cdr res) cap))
          ;; Non-zero deferred shifts must remain in the tree.
          (let ((nonzero 0))
            (dotimes (i n)
              (unless (zerop (djot--node-shift (aref ranges i)))
                (setq nonzero (1+ nonzero))))
            (when (zerop nonzero)
              (djot-fv-fail "FV4 shift(0) left no deferred shift in tree"))))
        ;; Check every slot on n=64/128, representative slots on n=256.
        (let ((slots (if (<= n 128)
                         (number-sequence 0 (1- n))
                       (list 0 1 2 63 64 127 128 129 254 255))))
          (dolist (s slots)
            (let* ((delta (if (zerop (mod s 2)) 5 -1))
                   (res (djot-fv--idx-do-shift ranges expected s delta t)))
              (setq expected (car res)
                    max-seen (max max-seen (cdr res))))))
        (djot-fv--idx-verify ranges expected)))
    max-seen))

(defun djot-fv--idx-apply-overwrite
    (ranges blocks expected chunks paths exp-paths slot count delta)
  "Overwrite COUNT entries at SLOT in RANGES and BLOCKS, moving tails by DELTA.
Check against EXPECTED coordinates, CHUNKS and PATHS updated from EXP-PATHS."
  (let* ((first-beg (car (aref expected slot)))
         (last-end (+ (cdr (aref expected (+ slot count -1))) delta))
         (fresh-spans (djot-fv--idx-make-fresh-spans first-beg last-end count))
         (rule (djot--make-rule 'paragraph))
         (c0 (aref chunks slot))
         new-ranges new-blocks new-tags)
    (let ((k 0))
      (dolist (sp fresh-spans)
        (let ((blk (djot--make-block (car sp) (cdr sp) 0 'paragraph))
              (tag (list 'ov slot k (car sp))))
          (push (djot--make-range (car sp) (cdr sp) 0 (+ c0 k) rule nil)
                new-ranges)
          (push blk new-blocks)
          (push tag new-tags)
          (setq k (1+ k)))))
    (setq new-ranges (nreverse new-ranges)
          new-blocks (nreverse new-blocks)
          new-tags (nreverse new-tags))
    (djot--edit-localize ranges slot new-ranges)
    (djot--edit-localize blocks slot new-blocks)
    (djot--edit-overwrite ranges slot new-ranges delta)
    (djot--edit-overwrite blocks slot new-blocks delta paths)
    (let ((k 0))
      (dolist (blk new-blocks)
        (let ((tag (nth k new-tags)))
          (puthash blk tag paths)
          (aset exp-paths (+ slot k) tag))
        (setq k (1+ k))))
    (let ((next-exp (djot-fv--idx-eager-overwrite
                     expected slot fresh-spans delta)))
      (djot-fv--idx-verify ranges next-exp chunks)
      (djot-fv--idx-verify blocks next-exp nil paths exp-paths)
      next-exp)))

(defun djot-fv--idx-apply-resize
    (ranges blocks expected chunks paths exp-paths slot count new-count delta)
  "Replace COUNT entries with NEW-COUNT at SLOT in RANGES and BLOCKS.
Apply DELTA to the suffix.  Check EXPECTED coordinates, CHUNKS,
PATHS against EXP-PATHS, and preservation of the old indexes."
  (let* ((n (length expected))
         (snap-r (djot-fv--idx-snapshot ranges))
         (snap-b (djot-fv--idx-snapshot blocks))
         (first-beg (cond
                     ((> count 0) (car (aref expected slot)))
                     ((< slot n) (car (aref expected slot)))
                     ((> n 0) (1+ (cdr (aref expected (1- n)))))
                     (t 1)))
         (span-end (cond
                    ((> count 0)
                     (+ (cdr (aref expected (+ slot count -1))) delta))
                    (t (+ first-beg (max 0 delta)))))
         (fresh-spans (djot-fv--idx-make-fresh-spans
                       first-beg span-end new-count))
         (rule (djot--make-rule 'paragraph))
         (base-chunk (if (< slot n) (aref chunks slot) n))
         (cdelta (- new-count count))
         new-ranges new-blocks new-tags)
    (let ((k 0))
      (dolist (sp fresh-spans)
        (let ((blk (djot--make-block (car sp) (cdr sp) 0 'paragraph))
              (tag (list 'rs slot k (car sp))))
          (push (djot--make-range (car sp) (cdr sp) 0 (+ base-chunk k) rule nil)
                new-ranges)
          (push blk new-blocks)
          (push tag new-tags)
          (setq k (1+ k)))))
    (setq new-ranges (nreverse new-ranges)
          new-blocks (nreverse new-blocks)
          new-tags (nreverse new-tags))
    (let* ((next-r (djot--edit-resize ranges slot count new-ranges
                                      delta nil cdelta))
           (next-b (djot--edit-resize blocks slot count new-blocks
                                      delta paths))
           (next-exp (djot-fv--idx-eager-resize
                      expected slot count fresh-spans delta))
           (next-chunks (djot-fv--idx-eager-chunks
                         chunks slot count new-count cdelta))
           (next-paths (make-vector (+ (- n count) new-count) nil)))
      ;; Old vectors must remain completely untouched after resize.
      (unless (and (equal snap-r ranges) (equal snap-b blocks))
        (djot-fv-fail "FV4 djot--edit-resize mutated live old index"))
      ;; Every entry in a resized vector must have zero pending shift.
      (dotimes (i (length next-r))
        (unless (and (zerop (djot--node-shift (aref next-r i)))
                     (zerop (djot--node-shift (aref next-b i))))
          (djot-fv-fail "FV4 resized entry at %d retained non-zero shift" i)))
      ;; Rebuild expected paths table and register newly inserted blocks.
      (let ((j 0))
        (dotimes (i slot)
          (aset next-paths j (aref exp-paths i))
          (setq j (1+ j)))
        (let ((k 0))
          (dolist (blk new-blocks)
            (let ((tag (nth k new-tags)))
              (puthash blk tag paths)
              (aset next-paths j tag))
            (setq k (1+ k) j (1+ j))))
        (let ((i (+ slot count)))
          (while (< i n)
            (aset next-paths j (aref exp-paths i))
            (setq i (1+ i) j (1+ j)))))
      (djot-fv--idx-verify next-r next-exp next-chunks)
      (djot-fv--idx-verify next-b next-exp nil paths next-paths)
      (list next-r next-b next-exp next-chunks next-paths))))

(defun djot-fv--idx-check-overwrite-and-resize ()
  "Test index replacement with and without a change in size."
  (let ((ops 0))
    (dolist (layout '(sep adj mix))
      (pcase-let* ((`(,ranges ,blocks ,expected ,chunks ,paths ,exp-paths)
                    (djot-fv--idx-make-initial 11 layout)))
        ;; Accumulate mixed positive and negative deferred shifts first.
        (dolist (op '((0 . 6) (5 . -1) (2 . 4) (10 . 3) (1 . 2)))
          (let ((r (djot-fv--idx-do-shift
                    ranges expected (car op) (cdr op) t)))
            (setq expected (car r)))
          (djot--edit-shift blocks (car op) (cdr op))
          (cl-incf ops))
        ;; Same-count overwrite with positive, zero and negative delta.
        (dolist (ov '((1 3 5) (0 2 0) (8 3 -2)))
          (setq expected
                (djot-fv--idx-apply-overwrite
                 ranges blocks expected chunks paths exp-paths
                 (nth 0 ov) (nth 1 ov) (nth 2 ov)))
          (cl-incf ops))
        ;; Shift again so resize sees non-zero pending offsets!
        (setq expected (car (djot-fv--idx-do-shift ranges expected 0 9 t)))
        (djot--edit-shift blocks 0 9)
        ;; Split (1->3), merge (3->1), head insert (0->2 at slot 0),
        ;; tail replace (last 1->3), delete middle (2->0), delete all (n->0).
        ;; Note: `djot--edit-resize' loops i in 0..n-1, requiring slot < n.
        (dolist (rs '((2 1 3 8)
                      (3 3 1 -2)
                      (0 0 2 6)
                      (last 1 3 5)
                      (4 2 0 0)
                      (0 all 0 0)))
          (let* ((n (length expected))
                 (slot (if (eq (nth 0 rs) 'last) (1- n) (nth 0 rs)))
                 (cnt (if (eq (nth 1 rs) 'all) n (nth 1 rs)))
                 (ncnt (nth 2 rs))
                 (delta (if (eq (nth 1 rs) 'all) 0
                          (let ((d (nth 3 rs)))
                            (if (and (> cnt 0) (= ncnt 0))
                                (let ((b (car (aref expected slot)))
                                      (e (cdr (aref expected (+ slot cnt -1)))))
                                  (- b e))
                              d))))
                 (res (djot-fv--idx-apply-resize
                       ranges blocks expected chunks paths exp-paths
                       slot cnt ncnt delta)))
            (setq ranges (nth 0 res)
                  blocks (nth 1 res)
                  expected (nth 2 res)
                  chunks (nth 3 res)
                  exp-paths (nth 4 res))
            (cl-incf ops)
            ;; Shift after resize to verify new tree partitions work.
            (when (> (length expected) 0)
              (setq expected
                    (car (djot-fv--idx-do-shift ranges expected 0 4 t)))
              (djot--edit-shift blocks 0 4)
              (cl-incf ops))))))
    ops))

;;;; Seeded operation-history generator and FV0 property

(defun djot-fv--idx-generate-script (next _index max-ops)
  "Generate a line-oriented script with NEXT for `djot-fv-check'.
Draw up to MAX-OPS extra operations after the first four."
  (let* ((layouts [sep adj mix])
         (n (+ 1 (funcall next 19)))
         (layout (aref layouts (funcall next 3)))
         (steps (+ 4 (funcall next max-ops)))
         (lines (list (format "I %d %s" n layout))))
    (dotimes (_ steps)
      (pcase (funcall next 10)
        ((or 0 1 2 3 4 5)
         ;; Deferred shift (60% of ops, keeping high pending-shift depth).
         (push (format "S %d %d" (funcall next 64) (- (funcall next 21) 8))
               lines))
        ((or 6 7)
         ;; Same-count localize + overwrite (20%).
         (push (format "O %d %d %d"
                       (funcall next 64) (1+ (funcall next 4))
                       (- (funcall next 15) 5))
               lines))
        (_
         ;; Length-changing resize: split, merge, insert, delete (20%).
         (push (format "R %d %d %d %d"
                       (funcall next 64) (funcall next 4)
                       (funcall next 5) (- (funcall next 17) 5))
               lines))))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun djot-fv-index-check-script (script)
  "Execute operation SCRIPT on range and block indexes; return nil or failure."
  (condition-case err
      (let* ((lines (split-string script "\n" t))
             (head (and lines (split-string (car lines) " " t)))
             (n (if (and head (equal (car head) "I") (nth 1 head))
                    (max 1 (min 32 (string-to-number (nth 1 head))))
                  4))
             (layout (if (and head (nth 2 head)
                              (member (nth 2 head) '("sep" "adj" "mix")))
                         (intern (nth 2 head))
                       'sep))
             (init (djot-fv--idx-make-initial n layout))
             (ranges (nth 0 init))
             (blocks (nth 1 init))
             (expected (nth 2 init))
             (chunks (nth 3 init))
             (paths (nth 4 init))
             (exp-paths (nth 5 init))
             (step 0))
        (djot-fv--idx-verify ranges expected chunks)
        (djot-fv--idx-verify blocks expected nil paths exp-paths)
        (dolist (line (cdr lines))
          (setq step (1+ step))
          (let* ((toks (split-string line " " t))
                 (op (car toks))
                 (cur-n (length expected)))
            (cond
             ((and (equal op "S") (= (length toks) 3) (> cur-n 0))
              (let* ((slot (mod (abs (string-to-number (nth 1 toks))) cur-n))
                     (raw-d (string-to-number (nth 2 toks)))
                     (b (aref expected slot))
                     (min-d (- (car b) (cdr b)))
                     (delta (max min-d raw-d))
                     (rres (djot-fv--idx-do-shift
                            ranges expected slot delta t))
                     (bres (djot-fv--idx-do-shift
                            blocks expected slot delta t)))
                (ignore bres)
                (setq expected (car rres))
                (djot-fv--idx-verify ranges expected chunks)
                (djot-fv--idx-verify blocks expected nil paths exp-paths)))
             ((and (equal op "O") (= (length toks) 4) (> cur-n 0))
              (let* ((slot (mod (abs (string-to-number (nth 1 toks))) cur-n))
                     (cnt (max 1 (min (- cur-n slot)
                                      (string-to-number (nth 2 toks)))))
                     (raw-d (string-to-number (nth 3 toks)))
                     (b0 (car (aref expected slot)))
                     (e1 (cdr (aref expected (+ slot cnt -1))))
                     (delta (max (- b0 e1) raw-d)))
                (setq expected
                      (djot-fv--idx-apply-overwrite
                       ranges blocks expected chunks paths exp-paths
                       slot cnt delta))))
             ((and (equal op "R") (= (length toks) 5) (> cur-n 0))
              (let* ((slot (mod (abs (string-to-number (nth 1 toks))) cur-n))
                     (cnt (min (- cur-n slot)
                               (max 0 (string-to-number (nth 2 toks)))))
                     (ncnt (min 6 (max 0 (string-to-number (nth 3 toks)))))
                     (raw-d (string-to-number (nth 4 toks)))
                     (delta
                      (cond
                       ((and (= cnt 0) (= ncnt 0)) 0)
                       ((= cnt 0) (max 0 raw-d))
                       (t
                        (let ((b0 (car (aref expected slot)))
                              (e1 (cdr (aref expected (+ slot cnt -1)))))
                          (max (- b0 e1) raw-d)))))
                     ;; Ensure insertion before slot doesn't overlap neighbor.
                     (safe-delta
                      (if (and (= cnt 0) (> ncnt 0))
                          (let ((gap (if (> slot 0)
                                         (- (car (aref expected slot))
                                            (cdr (aref expected (1- slot))))
                                       10)))
                            (max delta (if (> gap 0) 0 1)))
                        delta)))
                ;; Keep total size bounded in random runs.
                (when (<= (+ (- cur-n cnt) ncnt) 40)
                  (let ((res (djot-fv--idx-apply-resize
                              ranges blocks expected chunks paths exp-paths
                              slot cnt ncnt safe-delta)))
                    (setq ranges (nth 0 res)
                          blocks (nth 1 res)
                          expected (nth 2 res)
                          chunks (nth 3 res)
                          exp-paths (nth 4 res)))))))))
        nil)
    (djot-fv-failure (cons 'index-mismatch (cdr err)))))

;;;; ERT entry points and extended sweep

(ert-deftest djot-fv-index-shifts ()
  "Verify deferred shifts against eager coordinates across layouts and sizes."
  (let ((res (djot-fv--idx-check-shifts '(1 2 3 4 7 8 9 15 16 17 31 32 33))))
    (should (= (car res) 654))
    (should (<= (cadr res) 6))))

(ert-deftest djot-fv-index-work-and-deferred ()
  "Reject hidden offset expansions and eager suffix rewrites."
  (should (<= (djot-fv--idx-check-work) 9)))

(ert-deftest djot-fv-index-chunk-only-resize ()
  "Split a range without moving the suffix or changing pending offsets."
  (let* ((rule (djot--make-rule 'paragraph))
         (tail (djot--make-range 7 11 0 1 rule nil))
         (ranges (vector (djot--make-range 1 5 0 0 rule nil) tail))
         (before (djot-fv--idx-snapshot ranges))
         (split (list (djot--make-range 1 3 0 0 rule nil)
                      (djot--make-range 3 5 0 1 rule nil)))
         (next (djot--edit-resize ranges 0 1 split 0 nil 1)))
    (should (equal before ranges))
    (should (eq tail (aref ranges 1)))
    (should (= (djot--range-chunk tail) 1))
    (should-not (eq tail (aref next 2)))
    (djot-fv--idx-verify next [(1 . 3) (3 . 5) (7 . 11)] [0 1 2])))

(ert-deftest djot-fv-index-fresh-entries ()
  "Check the premise of editResize: new entries carry no pending shift."
  (let ((resize (symbol-function 'djot--edit-resize)) (fresh 0))
    (cl-letf (((symbol-function 'djot--edit-resize)
               (lambda (index slot count entries &rest args)
                 (dolist (entry entries)
                   (cl-incf fresh)
                   (unless (zerop (djot--node-shift entry))
                     (djot-fv-fail "FV4 fresh entry has a shift: %S" entry)))
                 (apply resize index slot count entries args))))
      (with-temp-buffer
        (insert "a\n\nb\n\nc\n")
        (djot-incremental-mode 1)
        (djot-buffer-events)
        ;; Leave a pending shift before splitting and joining paragraphs.
        (pcase-dolist (`(,pos ,old ,new) '((1 0 "x") (6 0 "\n\ny") (3 2 " ")))
          (goto-char pos)
          (delete-char old)
          (insert new)
          (should (equal (djot-buffer-events)
                         (djot-parse (buffer-string)))))))
    (should (> fresh 0))))

(ert-deftest djot-fv-index-overwrite-and-resize ()
  "Verify localize+overwrite and resize preserve bounds, chunks and paths."
  (should (= (djot-fv--idx-check-overwrite-and-resize) 57)))

(ert-deftest djot-fv-index-subrange-counterexample ()
  "Check a missing ancestor offset and an out-of-contract negative slot."
  (let ((index (vector (vector 1 9 0) (vector 11 19 0)
                       (vector 21 29 0) (vector 31 39 0)))
        (full (make-vector 4 0))
        (bad (make-vector 4 0)))
    (djot--edit-shift index 0 10)
    ;; Negative slots violate the caller contract, yet select slot zero.
    (should (equal (djot--edit-locate index -1 t) '(0 . 0)))
    (djot--edit-expand-offsets index full 0 4 0)
    (djot--edit-expand-offsets index bad 2 4 0)
    (should (equal full [0 0 0 10]))
    (should (= (aref bad 3) 0))))

(ert-deftest djot-fv-index-seeded-histories ()
  "Run 64 seeded histories mixing shifts, overwrites and resizes."
  (should (= 64 (djot-fv-check
                 'fv4-histories 401401 64
                 (lambda (next i) (djot-fv--idx-generate-script next i 16))
                 #'djot-fv-index-check-script))))

(defun djot-fv-index-check-full ()
  "Run the extended FV4 suite including 1,024 seeded histories."
  (let ((shifts (djot-fv--idx-check-shifts
                 '(1 2 3 4 5 7 8 9 15 16 17 31 32 33 63 64 65)))
        (work (djot-fv--idx-check-work))
        (ovrs (djot-fv--idx-check-overwrite-and-resize))
        (hist (djot-fv-check
               'fv4-histories-full 401401 1024
               (lambda (next i) (djot-fv--idx-generate-script next i 40))
               #'djot-fv-index-check-script)))
    (princ (format "FV4 shifts=%S max-work=%d ovrs=%d histories=%d\n"
                   shifts work ovrs hist))))

(provide 'djot-fv-index)
;;; djot-fv-index.el ends here
