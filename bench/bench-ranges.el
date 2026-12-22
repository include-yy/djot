;;; bench-ranges.el --- Block-local source ranges -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run through bench/ranges.py.  Its private copy of the inline reader
;; calls RECORD with bounds relative to one single-line paragraph and
;; the corresponding opening event.  Event objects need not be unique.

;;; Code:

(require 'djot-incremental)
(require 'djot-html nil t)

(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--event-input "bench-scaling" (name))
(declare-function djot-bench--repeat "bench-scaling" (n s))

(defvar djot-ranges--record nil)
(defvar djot-ranges--rows nil)
(defvar djot-ranges--parent nil)

;; All three representations store [beg end body-beg body-end event ...].
;; A path is a list of row references, from outermost to innermost.

(defun djot-ranges--side (beg end from to event)
  (push (vector beg end from to event) djot-ranges--rows))

(defun djot-ranges--side-path (rows pos)
  (let (path)
    (while (and rows (<= (aref (car rows) 0) pos))
      (let ((row (pop rows)))
        (when (< pos (aref row 1)) (push row path))))
    (nreverse path)))

(defun djot-ranges--tree (beg end from to event)
  ;; Link the newest child first.  The parent slot doubles as a stack.
  (while (and djot-ranges--parent (>= beg (aref djot-ranges--parent 1)))
    (setq djot-ranges--parent (aref djot-ranges--parent 5)))
  (let ((node (vector beg end from to event djot-ranges--parent nil)))
    (if djot-ranges--parent
        (push node (aref djot-ranges--parent 6))
      (push node djot-ranges--rows))
    (setq djot-ranges--parent node)))

(defun djot-ranges--tree-path (siblings pos)
  (let (path)
    (while siblings
      (let ((node (pop siblings)))
        (when (<= (aref node 0) pos)
          (setq siblings nil)
          (when (< pos (aref node 1))
            (push node path)
            (setq siblings (aref node 6))))))
    (nreverse path)))

(defun djot-ranges--flat (beg end from to event)
  (push (vector beg end from to event nil) djot-ranges--rows))

(defun djot-ranges--index (rows)
  "Assign parent slots in preorder, skipping completed sibling subtrees."
  (let ((index (vconcat (nreverse rows))) parent)
    (dotimes (i (length index))
      (let ((row (aref index i)))
        (while (and parent (>= (aref row 0) (aref (aref index parent) 1)))
          (setq parent (aref (aref index parent) 5)))
        (aset row 5 parent)
        (setq parent i)))
    index))

(defun djot-ranges--flat-path (index pos)
  (let ((lo 0) (hi (length index)) path)
    (while (< lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (<= (aref (aref index mid) 0) pos)
            (setq lo (1+ mid))
          (setq hi mid))))
    ;; The predecessor may already have closed.  Its parent may still
    ;; contain POS, including the closing bracket and link destination.
    (let ((slot (and (> lo 0) (1- lo))))
      (while slot
        (let ((row (aref index slot)))
          (when (< pos (aref row 1)) (push row path))
          (setq slot (aref row 5)))))
    path))

(defconst djot-ranges--variants
  '((off nil nil)
    (side djot-ranges--side djot-ranges--side-path)
    (tree djot-ranges--tree djot-ranges--tree-path)
    (flat djot-ranges--flat djot-ranges--flat-path)))

(defun djot-ranges--refresh (variant &optional replay)
  "Index a single paragraph at point, or replay its recorded openers."
  (let ((djot-ranges--record (or (cadr variant) (and replay #'ignore)))
        djot-ranges--rows djot-ranges--parent)
    (if replay
        (dolist (row replay)
          (funcall djot-ranges--record (aref row 0) (aref row 1)
                   (aref row 2) (aref row 3) (aref row 4)))
      (djot-block-at-point))
    (pcase (car variant)
      ('side (nreverse djot-ranges--rows))
      ('tree djot-ranges--rows)
      ('flat (djot-ranges--index djot-ranges--rows)))))

;;;; Known ranges, independent of the instrumented parser

(defconst djot-ranges--unit "*bold* _em_ [a *b*](url) ")

(defun djot-ranges--fixture (shape n)
  "Return (TEXT INSERT-OFFSET EXPECTED) in character coordinates."
  (let (rows)
    (if (eq shape 'wide)
        (progn
          (dotimes (i n)
            (let ((b (+ 2 (* i (length djot-ranges--unit)))))
              (dolist (x '((0 6 1 5 strong) (7 11 8 10 emphasis)
                           (12 24 13 18 link) (15 18 16 17 strong)))
                (pcase-let ((`(,a ,z ,l ,r ,kind) x))
                  (push (vector (+ b a) (+ b z) (+ b l) (+ b r) kind)
                        rows)))))
          (list (concat "文 " (djot-bench--repeat n djot-ranges--unit) "尾")
                4 (nreverse rows)))
      (dotimes (i n)
        (let ((b (+ 2 (* 2 i))) (e (- (+ 3 (* 4 n)) (* 2 i))))
          (push (vector b e (+ b 2) (- e 2) 'strong) rows)))
      (list (concat "文 " (djot-bench--repeat n "{*") "字"
                    (djot-bench--repeat n "*}") "尾")
            (+ 2 (* 2 n)) (nreverse rows)))))

(defun djot-ranges--shift (rows at)
  "Expected bounds after inserting one character inside a word at AT."
  (mapcar (lambda (row)
            (let ((copy (copy-sequence row)))
              (dotimes (i 4)
                (when (> (aref row i) at)
                  (aset copy i (1+ (aref row i)))))
              copy))
          rows))

(defun djot-ranges--check-paths (lookup index expected)
  "Check every boundary, interior and gap against known source ranges."
  (let (stack)
    (dotimes (pos (1+ (buffer-size)))
      (while (and stack (= pos (aref (car stack) 1))) (pop stack))
      (when (and expected (= pos (aref (car expected) 0)))
        (push (pop expected) stack))
      (let ((path (nreverse (funcall lookup index pos))))
        (dolist (row stack)
          (let ((actual (pop path)))
            (unless (and actual
                         (eq (car (aref actual 4)) 'start)
                         (eq (cadr (aref actual 4)) (aref row 4)))
              (error "Wrong %s path at %d, expected %S" lookup pos row))
            (dotimes (i 4)
              (unless (= (aref actual i) (aref row i))
                (error "Wrong %s bound %d at %d" lookup i pos)))))
        (when path (error "Extra %s range at %d" lookup pos))))
    (when (or stack expected) (error "Incomplete fixture"))))

;;;; Measurement

(defun djot-ranges--check (variant rows at original changed)
  "Exercise a cold build and an insertion followed by deletion."
  (djot--edit-clear)
  (let* ((index (djot-ranges--refresh variant))
         (context (djot--cache-context djot--edit-cache))
         (lookup (nth 2 variant))
         (old (djot-buffer-events)))
    (unless (equal original old) (error "Cold events differ"))
    (when lookup (djot-ranges--check-paths lookup index rows))
    (insert "中")
    (let ((new (djot-ranges--refresh variant)))
      (unless (and (eq context (djot--cache-context djot--edit-cache))
                   (equal changed (djot-buffer-events)))
        (error "Insertion rebuilt the document or changed events"))
      (when lookup
        (djot-ranges--check-paths lookup new (djot-ranges--shift rows at))))
    (delete-char -1)
    (let ((again (djot-ranges--refresh variant)))
      (unless (and (eq context (djot--cache-context djot--edit-cache))
                   (equal original old) (equal original (djot-buffer-events)))
        (error "Deletion rebuilt the document or changed events"))
      (when lookup (djot-ranges--check-paths lookup again rows)))))

(defun djot-ranges--sample (name text nodes op kind count action round)
  "Measure COUNT calls to ACTION.  Subtract allocation counter overhead."
  (let ((base (djot-bench--event-allocations nil #'ignore)))
    (funcall action text)
    (let* ((ms (djot-bench--elapsed text count action nil))
           (alloc (djot-bench--event-allocations text action)))
      (princ (format "%s,%s,%d,%d,%s,%s,%d,%d,%.7f,%d,%d,%d\n"
                     emacs-version name (length text) nodes op kind round
                     count ms (- (car alloc) (car base))
                     (- (nth 1 alloc) (nth 1 base))
                     (- (nth 2 alloc) (nth 2 base)))))))

(defun djot-ranges--block (original-reader probe shape n)
  "Compare blocks of SHAPE and size N, reversing order on even rounds."
  (fset 'djot--push-inlines original-reader)
  (pcase-let* ((`(,text ,at ,rows) (djot-ranges--fixture shape n))
               (name (format "%s%d" shape n))
               (size (length rows))
               (count (max 1 (min 256 (/ 4096 size))))
               (original (djot-parse text))
               (changed (djot-parse (concat (substring text 0 at) "中"
                                            (substring text at))))
               (positions (make-vector 256 nil))
               (replay nil))
    (fset 'djot--push-inlines probe)
    ;; Avoid a stride of exactly two markup units on the widest fixture.
    (dotimes (i 256)
      (aset positions i (/ (* (1+ i) (length text)) 257)))
    (with-temp-buffer
      (insert text)
      (goto-char (1+ at))
      (djot-incremental-mode 1)
      (setq replay (djot-ranges--refresh (assq 'side djot-ranges--variants)))
      (unless (= size (length replay)) (error "Missing openers"))
      (dolist (variant djot-ranges--variants)
        (djot-ranges--check variant rows at original changed))
      (dotimes (r 12)
        (dolist (variant (if (zerop (% r 2)) djot-ranges--variants
                           (reverse djot-ranges--variants)))
          (let ((kind (car variant)) (lookup (nth 2 variant)) index)
            (djot-ranges--sample
             name text size 'replay kind (min 1024 (/ 16384 size))
             (lambda (_) (djot-ranges--refresh variant replay))
             (1+ r))
            (djot-ranges--sample
             name text size 'build kind count
             (lambda (_)
               (djot--edit-clear)
               (setq index (djot-ranges--refresh variant)))
             (1+ r))
            (when lookup
              (djot-ranges--sample
               name text size 'query256 kind (max 1 (min 128 (/ 2048 size)))
               (lambda (_)
                 (dotimes (i 256) (funcall lookup index (aref positions i))))
               (1+ r)))
            (djot-ranges--sample
             name text size 'edit-pair kind count
             (lambda (_)
               (insert "中")
               (setq index (djot-ranges--refresh variant))
               (delete-char -1)
               (setq index (djot-ranges--refresh variant)))
             (1+ r))))))))

(defun djot-ranges--disabled (name original probe)
  "Compare unmodified and dormant readers on the same document NAME."
  (let* ((text (djot-bench--event-input name))
         (count (if (eq name 'markup) 1 (if (equal name "syntax") 4 24))))
    (dolist (op '(djot-parse djot-render-html))
      (fset 'djot--push-inlines original)
      (let ((expected (funcall op text)))
        (fset 'djot--push-inlines probe)
        (unless (equal expected (funcall op text))
          (error "Disabled recording changed %s for %s" op name)))
      (dotimes (r 16)
        (dolist (kind (if (zerop (% r 2)) '(base off) '(off base)))
          (fset 'djot--push-inlines (if (eq kind 'base) original probe))
          (djot-ranges--sample name text 0 op kind count op (1+ r)))))))

(defun djot-ranges-run ()
  "Print raw timings for the temporary byte-compiled reader."
  (let ((gc-cons-threshold (* 64 1024 1024))
        (original (symbol-function 'djot--push-inlines))
        (probe (symbol-function 'djot-ranges--probe)))
    (unless (byte-code-function-p probe) (error "Run bench/ranges.py"))
    (princ (concat "emacs,input,chars,nodes,operation,variant,round,calls,"
                   "ms,conses,string_chars,vector_cells\n"))
    (unwind-protect
        (progn
          (dolist (shape '((wide 1) (wide 4) (wide 32) (wide 512)
                           (deep 128) (deep 512)))
            (apply #'djot-ranges--block original probe shape))
          (dolist (name '("quickstart-for-markdown-users" "cheatsheet"
                          "syntax" markup))
            (djot-ranges--disabled name original probe)))
      (fset 'djot--push-inlines original))))

;;; bench-ranges.el ends here
