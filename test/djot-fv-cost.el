;;; djot-fv-cost.el --- Complexity & resource checks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV7 deterministic operation-count and resource checks corresponding to
;; `docs/complexity.md':
;; - FV7.1: Block-attribute failure cache lookups, hits, writes, lazy
;;   allocation, shared context object identity, 3N key cap, and known
;;   superlinear staircase control.
;; - FV7.2: Inline cursor disjoint scan distance (including hits), lazy
;;   pair-index count, opener push/pop/run counts, negative closer caches,
;;   autolink/verbatim/destination scan bounds, and explicit linear vs
;;   specification-mandated quadratic label/HTML regimes.
;; - FV7.3: Low-intrusion source-instrumented copies of the seven interval
;;   index routines in `djot-incremental.el' (plus `djot--edit-slot-offset'),
;;   counting raw vector reads/writes, node field reads/writes, loop/node
;;   steps, and net mutated slots.  Catches hand-written O(n) read-only
;;   scans that leave no modified slots and bypass `djot--edit-expand-offsets'.
;; - FV7.4: Nested footnote table merge transfer count, repeated/cyclic
;;   footnote queuing, Pull batch queue bounds, HTML flush thresholds,
;;   image alt single-pass consumption, and zero-reparse shared-event reuse.
;; - FV7.5: Explicit container/inline stack peaks under bounded
;;   `max-lisp-eval-depth', index slot footprint, ordinary-document controls,
;;   and calibrated optional allocation reporting in `djot-fv-cost-check-full'.
;;
;; Recompile this test whenever `djot-incremental.el' changes.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-html)
(require 'djot-incremental)
(eval-when-compile (require 'macroexp))

(defvar native-comp-enable-subr-trampolines)

(defconst djot-fv-cost--root
  (expand-file-name ".." (file-name-directory
                          (or load-file-name buffer-file-name)))
  "Repository root directory captured when loading `djot-fv-cost'.")

;;;; Source-hash guard and FV7.3 low-intrusion index instrumentation

(eval-and-compile
  (defun djot-fv-cost--inc-hash (file)
    "Return SHA-256 of `djot-incremental.el' relative to test FILE."
    (with-temp-buffer
      (insert-file-contents
       (expand-file-name "../djot-incremental.el" (file-name-directory file)))
      (secure-hash 'sha256 (current-buffer)))))

;; Keep the instrumented index copies synchronized with the checkout.
(let ((built (eval-when-compile
               (when (bound-and-true-p byte-compile-current-file)
                 (djot-fv-cost--inc-hash byte-compile-current-file)))))
  (when (and built (not (equal built (djot-fv-cost--inc-hash load-file-name))))
    (error "Incremental module changed.  Recompile djot-fv-cost.el")))

(defvar djot-fv-cost--idx-ops nil
  "Active counter vector [VEC-R VEC-W FIELD-R FIELD-W LOOP-STEPS].")

(eval-and-compile
  (defconst djot-fv-cost--idx-targets
    '((djot--edit-locate         . djot-fv-cost--edit-locate)
      (djot--edit-slot-offset    . djot-fv-cost--edit-slot-offset)
      (djot--edit-shift          . djot-fv-cost--edit-shift)
      (djot--edit-containing     . djot-fv-cost--edit-containing)
      (djot--edit-expand-offsets . djot-fv-cost--edit-expand-offsets)
      (djot--edit-resize         . djot-fv-cost--edit-resize)
      (djot--edit-localize       . djot-fv-cost--edit-localize)
      (djot--edit-overwrite      . djot-fv-cost--edit-overwrite))
    "Interval index routines cloned and instrumented at compile/load time.")

  (defconst djot-fv-cost--idx-field-accessors
    '(djot--node-beg djot--node-end djot--node-shift
      djot--range-beg djot--range-end djot--range-shift djot--range-chunk
      djot--block-beg djot--block-end djot--block-shift)
    "Node field accessors counted as field reads or field writes.")

  (defun djot-fv-cost--bump (slot)
    "Return an increment form for counter SLOT in `djot-fv-cost--idx-ops'."
    `(when djot-fv-cost--idx-ops
       (aset djot-fv-cost--idx-ops ,slot
             (1+ (aref djot-fv-cost--idx-ops ,slot)))))

  (defun djot-fv-cost--walk-binding (binding walk-fn)
    "Instrument initializer in let BINDING using WALK-FN."
    (if (consp binding)
        (cons (car binding) (mapcar walk-fn (cdr binding)))
      binding))

  (defun djot-fv-cost--walk-setf (pairs walk-fn hits)
    "Instrument `setf' PAIRS with WALK-FN, recording field writes in HITS."
    (let (out)
      (while pairs
        (let ((place (car pairs))
              (val (cadr pairs)))
          (setq pairs (cddr pairs))
          (if (and (consp place)
                   (memq (car place) djot-fv-cost--idx-field-accessors))
              (progn
                (cl-incf (aref hits 3))
                (push `(progn ,(djot-fv-cost--bump 3)
                              (setf (, (car place)
                                       ,@(mapcar walk-fn (cdr place)))
                                    ,(funcall walk-fn val)))
                      out))
            (push `(setf ,(funcall walk-fn place) ,(funcall walk-fn val))
                  out))))
      (if (null (cdr out)) (car out) (cons 'progn (nreverse out)))))

  (defun djot-fv-cost--instrument-form (form fn-name hits)
    "Walk FORM inside FN-NAME, inserting counters and tallying sites in HITS."
    (cl-labels
        ((walk (x)
           (if (not (consp x))
               x
             (let ((head (car x))
                   (tail (cdr x)))
               (cond
                ((memq head '(quote function declare)) x)
                ((eq head 'aref)
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--bump 0)
                         (aref ,@(mapcar #'walk tail))))
                ((eq head 'aset)
                 (cl-incf (aref hits 1))
                 `(progn ,(djot-fv-cost--bump 1)
                         (aset ,@(mapcar #'walk tail))))
                ((memq head djot-fv-cost--idx-field-accessors)
                 (cl-incf (aref hits 2))
                 `(progn ,(djot-fv-cost--bump 2)
                         (,head ,@(mapcar #'walk tail))))
                ((eq head 'setf)
                 (djot-fv-cost--walk-setf tail #'walk hits))
                ((eq head 'while)
                 (cl-incf (aref hits 4))
                 `(while ,(walk (car tail))
                    ,(djot-fv-cost--bump 4)
                    ,@(mapcar #'walk (cdr tail))))
                ((memq head '(dotimes dolist))
                 (cl-incf (aref hits 4))
                 (let ((spec (car tail)))
                   `(,head (,(car spec) ,@(mapcar #'walk (cdr spec)))
                           ,(djot-fv-cost--bump 4)
                           ,@(mapcar #'walk (cdr tail)))))
                ((and (eq fn-name 'djot--edit-expand-offsets)
                      (eq head 'when)
                      (equal (car tail) '(< lo hi)))
                 (cl-incf (aref hits 4))
                 `(when ,(walk (car tail))
                    ,(djot-fv-cost--bump 4)
                    ,@(mapcar #'walk (cdr tail))))
                ((memq head '(let let* when-let* if-let*))
                 `(,head ,(mapcar (lambda (b)
                                    (djot-fv-cost--walk-binding b #'walk))
                                  (car tail))
                         ,@(mapcar #'walk (cdr tail))))
                ((assq head djot-fv-cost--idx-targets)
                 `(,(cdr (assq head djot-fv-cost--idx-targets))
                   ,@(mapcar #'walk tail)))
                (t (cons head (mapcar #'walk tail))))))))
      (walk form)))

  (defun djot-fv-cost--read-index-defs (dir)
    "Read and instrument target definitions from `djot-incremental.el' in DIR."
    (let ((src (expand-file-name "../djot-incremental.el" dir))
          (found (make-hash-table :test #'eq))
          (defs nil))
      (with-temp-buffer
        (insert-file-contents src)
        (goto-char (point-min))
        (while (progn
                 (skip-chars-forward " \t\n\r")
                 (while (looking-at-p ";")
                   (forward-line 1)
                   (skip-chars-forward " \t\n\r"))
                 (not (eobp)))
          (let ((form (read (current-buffer))))
            (when (and (memq (car-safe form) '(defun defsubst))
                       (assq (cadr form) djot-fv-cost--idx-targets))
              (let* ((orig (cadr form))
                     (alias (cdr (assq orig djot-fv-cost--idx-targets)))
                     (args (nth 2 form))
                     (body (nthcdr 3 form))
                     (doc (when (and (stringp (car body)) (cdr body))
                            (pop body)))
                     (hits (make-vector 5 0))
                     (rewritten (mapcar (lambda (f)
                                          (djot-fv-cost--instrument-form
                                           f orig hits))
                                        body)))
                (when (and (not (eq orig 'djot--edit-slot-offset))
                           (zerop (+ (aref hits 0) (aref hits 1) (aref hits 2)
                                     (aref hits 3) (aref hits 4))))
                  (error "FV7.3 zero probe sites in %S" orig))
                (puthash orig hits found)
                (push `(defun ,alias ,args
                         ,@(when doc (list doc))
                         ,@rewritten)
                      defs))))))
      (dolist (pair djot-fv-cost--idx-targets)
        (unless (gethash (car pair) found)
          (error "FV7.3 missing target %S in djot-incremental.el" (car pair))))
      (nreverse defs))))

(defmacro djot-fv-cost--define-index-probes ()
  "Expand instrumented copies of the interval index helpers."
  (let ((dir (file-name-directory (macroexp-file-name))))
    `(progn ,@(djot-fv-cost--read-index-defs dir))))

(djot-fv-cost--define-index-probes)

(defun djot-fv-cost--log2-cap (n)
  "Return floor(log2 N) + 1 for positive integer N."
  (let ((k 0) (v n))
    (while (> v 1)
      (setq v (ash v -1) k (1+ k)))
    (1+ k)))

(defun djot-fv-cost--make-ranges (n)
  "Build a clean N-element range vector with separated intervals."
  (let ((rule (djot--make-rule 'paragraph 0))
        (vec (make-vector n nil)))
    (dotimes (i n)
      (aset vec i (djot--make-range (+ 1 (* 10 i)) (+ 9 (* 10 i))
                                    0 i rule nil)))
    vec))

(defun djot-fv-cost--measure-idx (fn)
  "Call FN with a fresh counter vector and return (RESULT . COUNTS)."
  (let* ((ops (make-vector 5 0))
         (djot-fv-cost--idx-ops ops)
         (res (funcall fn)))
    (cons res ops)))

(defun djot-fv-cost--net-mutated (before after)
  "Count vector slots whose deep contents differ between BEFORE and AFTER."
  (let ((n (length before)) (changed 0))
    (dotimes (i n)
      (unless (equal (aref before i) (aref after i))
        (setq changed (1+ changed))))
    changed))

(defun djot-fv-cost--check-index-ops (sizes)
  "Verify FV7.3 read/write/step bounds across SIZES and cross-check live code."
  (let ((summary nil))
    (dolist (n sizes)
      (let* ((cap (djot-fv-cost--log2-cap n))
             (r-probe (djot-fv-cost--make-ranges n))
             (r-real (djot-fv-cost--make-ranges n))
             (max-shift-steps 0) (max-shift-vr 0)
             (max-shift-fw 0) (max-shift-net 0)
             (max-loc-steps 0) (max-loc-vr 0)
             (max-cnt-steps 0) (max-cnt-vr 0))
        ;; 1. djot--edit-shift across representative slots (0, mid, last).
        (dolist (slot (list 0 1 (/ n 3) (/ n 2) (- n 2) (1- n)))
          (let* ((before (copy-tree r-probe t))
                 (m (djot-fv-cost--measure-idx
                     (lambda () (djot-fv-cost--edit-shift r-probe slot 7))))
                 (ops (cdr m))
                 (net (djot-fv-cost--net-mutated before r-probe)))
            (djot--edit-shift r-real slot 7)
            (unless (equal r-probe r-real)
              (error "FV7.3 shift probe diverged from live at n=%d slot=%d"
                     n slot))
            ;; Strict logarithmic bounds on steps, raw reads, writes & net.
            (unless (and (> (aref ops 4) 0) (<= (aref ops 4) cap))
              (error "FV7.3 shift(%d,%d) steps=%d > cap=%d"
                     n slot (aref ops 4) cap))
            (unless (and (> (aref ops 0) 0) (<= (aref ops 0) cap))
              (error "FV7.3 shift(%d,%d) vec-reads=%d > cap=%d"
                     n slot (aref ops 0) cap))
            (unless (= (aref ops 1) 0)
              (error "FV7.3 shift(%d,%d) unexpected vec-writes=%d"
                     n slot (aref ops 1)))
            (unless (<= (aref ops 3) (* 3 cap))
              (error "FV7.3 shift(%d,%d) field-writes=%d > 3*cap"
                     n slot (aref ops 3)))
            (unless (<= net cap)
              (error "FV7.3 shift(%d,%d) net-mutated=%d > cap=%d"
                     n slot net cap))
            (setq max-shift-steps (max max-shift-steps (aref ops 4))
                  max-shift-vr (max max-shift-vr (aref ops 0))
                  max-shift-fw (max max-shift-fw (aref ops 3))
                  max-shift-net (max max-shift-net net))))
        ;; 2. djot--edit-locate (by-slot and by-pos) and djot--edit-containing.
        (dolist (slot (list 0 (/ n 4) (/ n 2) (1- n)))
          (let* ((ms (djot-fv-cost--measure-idx
                      (lambda () (djot-fv-cost--edit-locate r-probe slot t))))
                 (rs (djot--edit-locate r-real slot t))
                 (ops (cdr ms)))
            (unless (equal (car ms) rs)
              (error "FV7.3 locate-slot mismatch at n=%d slot=%d" n slot))
            (unless (and (> (aref ops 4) 0) (<= (aref ops 4) cap)
                         (<= (aref ops 0) cap) (= (aref ops 1) 0)
                         (= (aref ops 3) 0))
              (error "FV7.3 locate-slot(%d,%d) bad ops=%S cap=%d"
                     n slot ops cap))
            (setq max-loc-steps (max max-loc-steps (aref ops 4))
                  max-loc-vr (max max-loc-vr (aref ops 0))))
          (let* ((off (cdr (djot--edit-locate r-real slot t)))
                 (entry (aref r-real slot))
                 (pos (+ off (djot--node-beg entry) 2))
                 (mp (djot-fv-cost--measure-idx
                      (lambda () (djot-fv-cost--edit-locate r-probe pos))))
                 (rp (djot--edit-locate r-real pos))
                 (ops (cdr mp)))
            (unless (equal (car mp) rp)
              (error "FV7.3 locate-pos mismatch at n=%d pos=%d" n pos))
            (unless (and (> (aref ops 4) 0) (<= (aref ops 4) cap)
                         (<= (aref ops 0) cap) (= (aref ops 3) 0))
              (error "FV7.3 locate-pos(%d,%d) bad ops=%S cap=%d"
                     n pos ops cap)))
          (let* ((off (cdr (djot--edit-locate r-real slot t)))
                 (entry (aref r-real slot))
                 (b (+ off (djot--node-beg entry)))
                 (e (+ off (djot--node-end entry)))
                 (mc (djot-fv-cost--measure-idx
                      (lambda ()
                        (djot-fv-cost--edit-containing r-probe b e))))
                 (rc (djot--edit-containing r-real b e))
                 (ops (cdr mc)))
            (unless (equal (car mc) rc)
              (error "FV7.3 containing mismatch at n=%d slot=%d" n slot))
            (unless (and (> (aref ops 4) 0) (<= (aref ops 4) cap)
                         (<= (aref ops 0) (1+ cap)) (= (aref ops 3) 0))
              (error "FV7.3 containing(%d,%d) bad ops=%S cap=%d"
                     n slot ops cap))
            (setq max-cnt-steps (max max-cnt-steps (aref ops 4))
                  max-cnt-vr (max max-cnt-vr (aref ops 0)))))
        ;; 3. djot--edit-expand-offsets: exact n nodes visited & written.
        (let* ((o-probe (make-vector n 0))
               (o-real (make-vector n 0))
               (me (djot-fv-cost--measure-idx
                    (lambda ()
                      (djot-fv-cost--edit-expand-offsets
                       r-probe o-probe 0 n 0))))
               (ops (cdr me)))
          (djot--edit-expand-offsets r-real o-real 0 n 0)
          (unless (equal o-probe o-real)
            (error "FV7.3 expand-offsets mismatch at n=%d" n))
          (unless (and (= (aref ops 4) n) (= (aref ops 0) n)
                       (= (aref ops 1) n) (= (aref ops 2) n)
                       (= (aref ops 3) 0))
            (error "FV7.3 expand-offsets(%d) expected exact n ops, got %S"
                   n ops)))
        ;; 4. djot--edit-localize & djot--edit-overwrite (k = 2 entries).
        (let* ((slot (/ n 3))
               (rule (djot--make-rule 'paragraph 0))
               (e-probe (list (djot--make-range 100 105 0 slot rule nil)
                              (djot--make-range 106 112 0 (1+ slot) rule nil)))
               (e-real (copy-tree e-probe t))
               (ml (djot-fv-cost--measure-idx
                    (lambda ()
                      (djot-fv-cost--edit-localize r-probe slot e-probe))))
               (ops-l (cdr ml)))
          (djot--edit-localize r-real slot e-real)
          (unless (equal e-probe e-real)
            (error "FV7.3 localize mismatch at n=%d" n))
          (unless (and (<= (aref ops-l 4) (+ 2 (* 2 cap)))
                       (<= (aref ops-l 0) (* 2 cap))
                       (= (aref ops-l 3) 4))
            (error "FV7.3 localize(%d) bad ops=%S" n ops-l))
          (let* ((mo (djot-fv-cost--measure-idx
                      (lambda ()
                        (djot-fv-cost--edit-overwrite
                         r-probe slot e-probe 3))))
                 (ops-o (cdr mo)))
            (djot--edit-overwrite r-real slot e-real 3)
            (unless (equal r-probe r-real)
              (error "FV7.3 overwrite mismatch at n=%d" n))
            (unless (and (<= (aref ops-o 4) (+ 2 cap))
                         (<= (aref ops-o 0) (+ 2 cap))
                         (= (aref ops-o 1) 2))
              (error "FV7.3 overwrite(%d) bad ops=%S" n ops-o))))
        ;; 5. djot--edit-resize (1 -> 2 split at slot 0): linear in n, and
        ;;    clean prefix entries incur zero field writes.
        (let* ((rule (djot--make-rule 'paragraph 0))
               (split-p (list (djot--make-range 1 4 0 0 rule nil)
                              (djot--make-range 5 9 0 1 rule nil)))
               (split-r (copy-tree split-p t))
               (mr (djot-fv-cost--measure-idx
                    (lambda ()
                      (djot-fv-cost--edit-resize
                       r-probe 0 1 split-p 0 nil 1))))
               (rr (djot--edit-resize r-real 0 1 split-r 0 nil 1))
               (ops-r (cdr mr)))
          (unless (equal (car mr) rr)
            (error "FV7.3 resize mismatch at n=%d" n))
          (unless (and (= (aref ops-r 4) (+ (* 2 n) 2))
                       (<= (aref ops-r 0) (* 3 n))
                       (= (aref ops-r 1) (+ n (1+ n))))
            (error "FV7.3 resize(%d) bad ops=%S" n ops-r)))
        ;; Clean-prefix resize at last slot with delta=0, cdelta=0: zero copies.
        (let* ((clean-p (djot-fv-cost--make-ranges n))
               (rule (djot--make-rule 'paragraph 0))
               (ins (list (djot--make-range 1 2 0 (1- n) rule nil)
                          (djot--make-range 3 4 0 n rule nil)))
               (mr0 (djot-fv-cost--measure-idx
                     (lambda ()
                       (djot-fv-cost--edit-resize
                        clean-p (1- n) 1 ins 0 nil 0))))
               (ops0 (cdr mr0)))
          (unless (= (aref ops0 3) 0)
            (error "FV7.3 clean-prefix resize(%d) had field-writes=%d"
                   n (aref ops0 3))))
        (push (list n cap max-shift-steps max-shift-vr
                    max-shift-fw max-shift-net
                    max-loc-steps max-cnt-vr)
              summary)))
    (nreverse summary)))

;;;; FV7.1 Block-attribute failure cache work and space bounds

(defun djot-fv-cost--measure-attrs (doc)
  "Parse DOC and return plist of attribute-cache work and space metrics."
  (let* ((orig-next (symbol-function 'djot--next-attr-line))
         (orig-try (symbol-function 'djot--try-block-attrs-src))
         (orig-match (symbol-function 'djot--match-prefix-on-line))
         (next-calls 0) (hits 0) (writes 0) (overwrites 0)
         (prefix-steps 0) (max-path 0) (try-calls 0)
         (first-fail-empty nil) (table-ever-created nil)
         bs)
    (cl-letf (((symbol-function 'djot--match-prefix-on-line)
               (lambda (src col end prefix)
                 (cl-incf prefix-steps (length prefix))
                 (funcall orig-match src col end prefix)))
              ((symbol-function 'djot--next-attr-line)
               (lambda (source state)
                 (when source
                   (cl-incf next-calls)
                   (setq bs (djot--attr-src-bs source)))
                 (let* ((before-next (and source
                                          (djot--attr-src-next-pos source)))
                        (misses (and bs (djot--bstate-attr-misses bs)))
                        (res (funcall orig-next source state)))
                   (when (and source (not res) misses
                              (= before-next (djot--attr-src-next-pos source)))
                     ;; Detect whether rejection came from a cache hit.
                     (let* ((src (djot--bstate-src bs))
                            (nl (string-search "\n" src before-next))
                            (end (djot--line-end src before-next nl))
                            (ctx (djot--attr-src-context source))
                            (col (and ctx
                                      (djot--match-prefix-on-line
                                       src before-next end (cdr ctx))))
                            (key (and col (cons col state)))
                            (old (and key (gethash key misses))))
                       (when (and old (equal (cdr ctx) (cdr old))
                                  (or (not (car old))
                                      (and (car ctx)
                                           (<= (car ctx) (car old)))))
                         (cl-incf hits))))
                   res)))
              ((symbol-function 'djot--try-block-attrs-src)
               (lambda (state fpos line-end cdepth)
                 (setq bs state)
                 (cl-incf try-calls)
                 (let* ((had-table (and (djot--bstate-attr-misses state) t))
                        (before-snap
                         (when had-table
                           (let ((h (make-hash-table :test #'equal)))
                             (maphash (lambda (k v) (puthash k v h))
                                      (djot--bstate-attr-misses state))
                             h)))
                        (res (funcall orig-try state fpos line-end cdepth))
                        (misses (djot--bstate-attr-misses state)))
                   (when misses
                     (setq table-ever-created t)
                     (when (not had-table)
                       (setq first-fail-empty
                             (zerop (hash-table-count misses))))
                     (let ((added 0))
                       (maphash
                        (lambda (k v)
                          (let ((old (and before-snap
                                          (gethash k before-snap 'missing))))
                            (cond
                             ((eq old 'missing)
                              (cl-incf writes)
                              (cl-incf added))
                             ((not (eq old v))
                              (cl-incf overwrites)
                              (cl-incf added)))))
                        misses)
                       (setq max-path (max max-path added))))
                   res))))
      (djot--block-parse doc))
    (let* ((misses (and bs (djot--bstate-attr-misses bs)))
           (keys (if misses (hash-table-count misses) 0))
           (ctx-ids (make-hash-table :test #'eq))
           (per-col (make-hash-table :test #'eql))
           (max-per-col 0))
      (when misses
        (maphash (lambda (k v)
                   (puthash v t ctx-ids)
                   (let ((c (1+ (gethash (car k) per-col 0))))
                     (puthash (car k) c per-col)
                     (when (> c max-per-col) (setq max-per-col c))))
                 misses))
      (list :len (length doc)
            :lines (cl-count ?\n doc)
            :try-calls try-calls
            :next-calls next-calls
            :hits hits
            :writes writes
            :overwrites overwrites
            :prefix-steps prefix-steps
            :max-path max-path
            :table table-ever-created
            :first-fail-empty first-fail-empty
            :keys keys
            :unique-ctxs (hash-table-count ctx-ids)
            :max-per-col max-per-col))))

(defun djot-fv-cost--check-attrs (n)
  "Check FV7.1 cache bounds at scale N and return metric summaries."
  ;; 1. Lazy allocation: valid multiline attributes never create `attr-misses'.
  (let* ((valid (concat "{.a\n"
                        (apply #'concat (make-list n " .b\n"))
                        " .c}\nbody\n"))
         (mv (djot-fv-cost--measure-attrs valid)))
    (when (plist-get mv :table)
      (error "FV7.1 valid multiline attrs allocated attr-misses: %S" mv)))
  ;; 2. Linear-bounded failure families: heading, quote, narrowing divs,
  ;;    and path-backfill before a cache hit.
  (let* ((narrowing (mapconcat (lambda (i)
                                 (concat " " (make-string i ?:)
                                         " a\n # H\n {%}{%\n"))
                               (number-sequence 14 3 -1) ""))
         (families
          (list
           (cons 'heading
                 (concat "# H\n" (apply #'concat (make-list n " {%}{%\n"))))
           (cons 'quote
                 (concat "> x\n" (apply #'concat (make-list n " {%}{%\n"))))
           (cons 'narrow-div
                 (concat "# P\n {%\n x\n\n" narrowing
                         (apply #'concat (make-list n " {%}{%\n"))))
           (cons 'backfill-hit
                 (concat "# P\n {%\n x\n\n# H\n {k=\"\n"
                         (apply #'concat (make-list n " {%}{%\n"))
                         " \"}{%\n x\n"))))
         (out nil))
    (dolist (fam families)
      (let* ((name (car fam))
             (m (djot-fv-cost--measure-attrs (cdr fam)))
             (lines (plist-get m :lines))
             (len (plist-get m :len))
             (keys (plist-get m :keys))
             (ctxs (plist-get m :unique-ctxs)))
        (unless (plist-get m :table)
          (error "FV7.1 %S never created attr-misses" name))
        (unless (plist-get m :first-fail-empty)
          (error "FV7.1 %S first failure did not leave empty table: %S" name m))
        (unless (> (plist-get m :hits) 0)
          (error "FV7.1 %S had zero cache hits (degraded): %S" name m))
        (unless (<= (plist-get m :next-calls) (* 3 lines))
          (error "FV7.1 %S next-calls=%d > 3*lines (%d)"
                 name (plist-get m :next-calls) (* 3 lines)))
        (unless (<= keys (* 3 len))
          (error "FV7.1 %S keys=%d > 3*N (%d)" name keys (* 3 len)))
        (unless (<= (plist-get m :max-per-col) 3)
          (error "FV7.1 %S >3 states at one offset: %S" name m))
        ;; Shared context identity: multiple cached keys reuse one context cons.
        (unless (and (> keys 2) (< ctxs keys))
          (error "FV7.1 %S contexts not shared: keys=%d unique-ctxs=%d"
                 name keys ctxs))
        (unless (<= (plist-get m :max-path) lines)
          (error "FV7.1 %S temp path %d > lines %d"
                 name (plist-get m :max-path) lines))
        (push (cons name m) out)))
    ;; 3. Known superlinear control: alternating quotes and list items
    ;;    cannot coalesce physical prefixes, so prefix steps grow with depth.
    (let* ((stair
            (lambda (d)
              (let ((pre (apply #'concat (make-list d "- > "))))
                (concat pre "{k=\"x\n" pre " {%}{%\n" pre " {%}{%\n"))))
           (m1 (djot-fv-cost--measure-attrs (funcall stair 8)))
           (m2 (djot-fv-cost--measure-attrs (funcall stair 16))))
      (unless (> (plist-get m2 :prefix-steps) (plist-get m1 :prefix-steps))
        (error "FV7.1 staircase control did not reflect deeper prefix work"))
      (push (list 'stair-control
                  (plist-get m1 :prefix-steps) (plist-get m2 :prefix-steps))
            out))
    (nreverse out)))

;;;; FV7.2 Inline cursor, pairing, labels and known quadratic regimes

(defun djot-fv-cost--check-inline (n)
  "Check FV7.2 inline cursor, stack, cache and label bounds at scale N."
  (let ((native-comp-enable-subr-trampolines nil)
        (ctx (cdr (djot--block-parse "")))
        (orig-match (symbol-function 'string-match))
        (orig-search (symbol-function 'string-search))
        (orig-pairs (symbol-function 'djot--inline-pairs))
        (orig-delim (symbol-function 'djot--pair-delimiter))
        (orig-closeb (symbol-function 'djot--pair-close-bracket))
        (orig-run (symbol-function 'djot--pair-run))
        (orig-dest (symbol-function 'djot--scan-destination))
        (orig-ltxt (symbol-function 'djot--label-text))
        (orig-norm (symbol-function 'djot--normalize-ref))
        (orig-bt (symbol-function 'djot--find-matching-backticks))
        (report nil))
    ;; 1. Lazy pair indexing: simple inline inputs must build ZERO pair tables.
    (let* ((simple (apply #'concat
                          (make-list n "*a* _b_ `c` [d](u) <http://e> ")))
           (pair-builds 0))
      (cl-letf (((symbol-function 'djot--inline-pairs)
                 (lambda (&rest args)
                   (cl-incf pair-builds)
                   (apply orig-pairs args))))
        (djot--push-inlines simple ctx nil))
      (unless (zerop pair-builds)
        (error "FV7.2 simple inline built %d pair tables (expected 0)"
               pair-builds))
      (push (cons 'simple-pair-builds pair-builds) report))
    ;; 2. Cursor scan positions (including hit char) <= len, disjoint ranges,
    ;;    and pair table built at most once per inline call.
    (dolist (spec (list (cons 'nested-delims
                              (concat (apply #'concat (make-list n "{-")) "x"
                                      (apply #'concat (make-list n " b-}"))))
                        (cons 'nested-links
                              (concat (apply #'concat (make-list n "[")) "x"
                                      (apply #'concat (make-list n "]((a))"))))
                        (cons 'nested-gaps
                              (concat (apply #'concat (make-list n "{*")) "x"
                                      (apply #'concat (make-list n "*}y"))))
                        (cons 'label-autolinks
                              (concat "[" (apply #'concat
                                                 (make-list n "<s:a>"))
                                      "](u)"))))
      (let* ((name (car spec))
             (text (cdr spec))
             (len (length text))
             (disp-pos 0) (disp-calls 0) (last-hit -1)
             (pair-builds 0) (total-dist 0) overlap)
        (cl-letf (((symbol-function 'string-match)
                   (lambda (re str &optional start inhibit)
                     (let ((hit (funcall orig-match re str start inhibit)))
                       (when (eq str text)
                         (let ((from (or start 0))
                               (to (or hit len)))
                           (cl-incf total-dist (- to from))
                           (when (equal re djot--inline-special-re)
                             (cl-incf disp-calls)
                             (when (<= from last-hit)
                               (setq overlap (list from last-hit)))
                             ;; Include the hit character itself (+1 when hit).
                             (cl-incf disp-pos
                                      (if hit (1+ (- hit from)) (- len from)))
                             (setq last-hit to))))
                       hit)))
                  ((symbol-function 'djot--inline-pairs)
                   (lambda (&rest args)
                     (cl-incf pair-builds)
                     (apply orig-pairs args))))
          (djot--push-inlines text ctx nil))
        (when overlap
          (error "FV7.2 %S overlapping dispatch search %S" name overlap))
        (unless (> disp-calls 0)
          (error "FV7.2 %S zero dispatch searches" name))
        (unless (<= disp-pos len)
          (error "FV7.2 %S dispatch scanned %d > len %d" name disp-pos len))
        (unless (<= pair-builds 1)
          (error "FV7.2 %S built %d pair tables" name pair-builds))
        (unless (<= total-dist (* 5 len))
          (error "FV7.2 %S total search dist %d > 5*len (%d)"
                 name total-dist (* 5 len)))
        (push (list name disp-pos len pair-builds total-dist) report)))
    ;; 3. Pairing operations via non-inlined defuns (work in both .el/.elc):
    ;;    mixed quotes, unmatched run fast-forward, staggered runs & demotion.
    (let* ((quotes (apply #'concat (make-list n " \"a b's")))
           (unmatched-run (concat "a" (make-string n ?*) "b"))
           (staggered (apply #'concat (make-list (/ n 2) "****a**b** ")))
           (demoted (apply #'concat (make-list (/ n 2) "[[*[]]*](u) "))))
      ;; Mixed quotes: linear delimiter calls, no quadratic rescanning.
      (let ((dcalls 0) pairs)
        (cl-letf (((symbol-function 'djot--pair-delimiter)
                   (lambda (&rest args)
                     (cl-incf dcalls) (apply orig-delim args))))
          (setq pairs (djot--inline-pairs quotes 0 (length quotes))))
        (unless (and (> dcalls 0) (<= dcalls (* 2 n))
                     (<= (hash-table-count pairs) (* 2 n)))
          (error "FV7.2 mixed-quotes dcalls=%d pairs=%d for n=%d"
                 dcalls (hash-table-count pairs) n))
        (push (list 'mixed-quotes dcalls (hash-table-count pairs)) report))
      ;; Unmatched run of N asterisks: fast-forwarded in ONE delimiter call!
      (let ((dcalls 0) pairs)
        (cl-letf (((symbol-function 'djot--pair-delimiter)
                   (lambda (&rest args)
                     (cl-incf dcalls) (apply orig-delim args))))
          (setq pairs (djot--inline-pairs unmatched-run 0
                                          (length unmatched-run))))
        (unless (and (= dcalls 1) (zerop (hash-table-count pairs)))
          (error "FV7.2 unmatched run dcalls=%d pairs=%d (expected 1/0)"
                 dcalls (hash-table-count pairs)))
        (push (cons 'unmatched-run-calls dcalls) report))
      ;; Staggered partial closes: pair-run invoked linearly.
      (let ((runs 0) (dcalls 0))
        (cl-letf (((symbol-function 'djot--pair-delimiter)
                   (lambda (&rest args)
                     (cl-incf dcalls) (apply orig-delim args)))
                  ((symbol-function 'djot--pair-run)
                   (lambda (&rest args)
                     (cl-incf runs) (apply orig-run args))))
          (djot--inline-pairs staggered 0 (length staggered)))
        (unless (and (> runs 0) (<= runs n) (<= dcalls (* 2 n)))
          (error "FV7.2 staggered runs=%d dcalls=%d" runs dcalls))
        (push (list 'staggered runs dcalls) report))
      ;; Demoted bracket chain: linear bracket/delimiter calls & table size.
      (let ((dcalls 0) (bcalls 0) pairs)
        (cl-letf (((symbol-function 'djot--pair-delimiter)
                   (lambda (&rest args)
                     (cl-incf dcalls) (apply orig-delim args)))
                  ((symbol-function 'djot--pair-close-bracket)
                   (lambda (&rest args)
                     (cl-incf bcalls) (apply orig-closeb args))))
          (setq pairs (djot--inline-pairs demoted 0 (length demoted))))
        (unless (and (> bcalls 0) (<= bcalls (* 2 n))
                     (> dcalls 0) (<= dcalls (* 2 n))
                     (<= (hash-table-count pairs) (* 3 n)))
          (error "FV7.2 demoted dcalls=%d bcalls=%d pairs=%d"
                 dcalls bcalls (hash-table-count pairs)))
        (push (list 'demoted dcalls bcalls (hash-table-count pairs)) report)))
    ;; 4. Unclosed backticks & complex destinations: linear scan distance.
    (let* ((bt-doc (apply #'concat
                          (mapcar (lambda (i)
                                    (concat (make-string (1+ (mod i 3)) ?`)
                                            "x "))
                                  (number-sequence 1 n))))
           (bt-dist 0) (bt-calls 0))
      (cl-letf (((symbol-function 'djot--find-matching-backticks)
                 (lambda (s pos cnt &optional lim)
                   (cl-incf bt-calls)
                   (let ((res (funcall orig-bt s pos cnt lim)))
                     (cl-incf bt-dist (- (or res (or lim (length s))) pos))
                     res))))
        (djot--push-inlines bt-doc ctx nil))
      (unless (and (> bt-calls 0) (<= bt-dist (* 4 (length bt-doc))))
        (error "FV7.2 backticks calls=%d dist=%d len=%d"
               bt-calls bt-dist (length bt-doc)))
      (push (list 'backticks bt-calls bt-dist) report))
    (let* ((dest-doc (concat (apply #'concat (make-list n "[")) "x"
                             (apply #'concat (make-list n "]((a))"))))
           (dest-calls 0) (dest-dist 0))
      (cl-letf (((symbol-function 'djot--scan-destination)
                 (lambda (s start end pairs)
                   (cl-incf dest-calls)
                   (cl-incf dest-dist (- end start))
                   (funcall orig-dest s start end pairs))))
        (djot--inline-pairs dest-doc 0 (length dest-doc)))
      (unless (and (= dest-calls n) (<= dest-dist (length dest-doc)))
        (error "FV7.2 destinations calls=%d dist=%d" dest-calls dest-dist))
      (push (list 'destinations dest-calls dest-dist) report))
    ;; 5. Missing ] / } negative cache: O(1) full searches.
    (let* ((miss-doc (concat "p " (apply #'concat (make-list n "[")) "x"))
           (searches 0))
      (cl-letf (((symbol-function 'string-search)
                 (lambda (needle hay &optional start)
                   (when (and (eq hay miss-doc) (equal needle "]"))
                     (cl-incf searches))
                   (funcall orig-search needle hay start))))
        (djot--push-inlines miss-doc ctx nil))
      (unless (<= 1 searches 2)
        (error "FV7.2 missing-] searches=%d" searches))
      (push (cons 'missing-rbracket-searches searches) report))
    ;; 6. Implicit nested references (linear) vs explicit quadratic regimes.
    (let* ((nest-links (concat "p " (apply #'concat (make-list n "[a  ")) "x"
                               (apply #'concat (make-list n "][]")) "\n\n# H"))
           (ltxt-calls 0) (norm-chars 0))
      (cl-letf (((symbol-function 'djot--label-text)
                 (lambda (&rest args)
                   (cl-incf ltxt-calls) (apply orig-ltxt args)))
                ((symbol-function 'djot--normalize-ref)
                 (lambda (text &optional beg end raw)
                   (cl-incf norm-chars (- (or end (length text)) (or beg 0)))
                   (funcall orig-norm text beg end raw))))
        (djot-parse nest-links))
      (unless (and (= ltxt-calls 1) (<= norm-chars (length nest-links)))
        (error "FV7.2 nested-links ltxt=%d norm-chars=%d len=%d"
               ltxt-calls norm-chars (length nest-links)))
      (push (list 'nested-ref-links ltxt-calls norm-chars) report))
    ;; Known spec-mandated quadratic regimes:
    ;; (a) Unresolved nested images carry n^2 + 2n reference-name chars.
    ;; (b) Shared long href: 1 unique href string in events, quadratic HTML.
    (let* ((m (/ n 2))
           (img-doc (concat (apply #'concat (make-list m "![a ")) "x"
                            (apply #'concat (make-list m "][]"))))
           (img-ev (djot-parse img-doc))
           (ref-chars 0))
      (dolist (ev img-ev)
        (when (and (eq (car ev) 'start) (eq (cadr ev) 'image))
          (let ((ref (or (plist-get (caddr ev) :reference) "")))
            (cl-incf ref-chars (length ref)))))
      (unless (= ref-chars (+ (* m m) (* 2 m)))
        (error "FV7.2 nested-images ref-chars=%d expected=%d"
               ref-chars (+ (* m m) (* 2 m))))
      (push (list 'quadratic-image-refs m ref-chars) report))
    (let* ((m (/ n 2))
           (url-doc (concat (apply #'concat (make-list m "[x][r]"))
                            "\n\n[r]: /" (make-string m ?a)))
           (ev (djot-parse url-doc))
           (hrefs (make-hash-table :test #'eq))
           (html (djot-events-to-html ev)))
      (dolist (e ev)
        (when (and (eq (car e) 'start) (eq (cadr e) 'link))
          (puthash (plist-get (caddr e) :href) t hrefs)))
      (unless (and (= (hash-table-count hrefs) 1)
                   (= (length html) (+ (* m (+ m 17)) 8)))
        (error "FV7.2 shared-url unique=%d html=%d expected=%d"
               (hash-table-count hrefs) (length html) (+ (* m (+ m 17)) 8)))
      (push (list 'shared-url-html m (hash-table-count hrefs) (length html))
            report))
    (nreverse report)))

;;;; FV7.4 Footnotes, Pull batching, HTML flushes and event reuse

(defun djot-fv-cost--check-stream (n)
  "Check FV7.4 footnote transfer, Pull batching, HTML flush and reuse at N."
  (let ((report nil))
    ;; 1. Nested footnote definition merges: O(F) transfers, not O(F^2).
    (let* ((doc (concat "[^" (number-to-string n) "]\n\n"
                        (mapconcat (lambda (i) (format "[^%d]: " i))
                                   (number-sequence 1 n) "")
                        "leaf"))
           (moves 0)
           (obs (djot--make-observer
                 nil nil (lambda (_table _key source _pos)
                           (when (hash-table-p source)
                             (cl-incf moves)))))
           (ctx (cdr (djot--block-parse doc obs))))
      (unless (and (= (hash-table-count (djot--ctx-footnotes ctx)) n)
                   (= moves (1- n)))
        (error "FV7.4 nested-notes defs=%d moves=%d expected=%d"
               (hash-table-count (djot--ctx-footnotes ctx)) moves (1- n)))
      (push (list 'note-moves n moves) report))
    ;; 2. Repeated and cyclic footnote references: each label queued once.
    (let* ((orig-rec (symbol-function 'djot--record-footnote-ref))
           (doc (concat (apply #'concat (make-list n "[^a] "))
                        "[^b]\n\n[^a]: see [^b].\n\n[^b]: back [^a].\n"))
           (rec-calls 0)
           (html nil))
      (cl-letf (((symbol-function 'djot--record-footnote-ref)
                 (lambda (p lbl)
                   (cl-incf rec-calls)
                   (funcall orig-rec p lbl))))
        (setq html (djot-render-html doc)))
      ;; Direct HTML path records each distinct label exactly once.
      (unless (and (= rec-calls 2)
                   (string-search "id=\"fn1\"" html)
                   (string-search "id=\"fn2\"" html)
                   (not (string-search "id=\"fn3\"" html)))
        (error "FV7.4 cyclic/repeated notes rec-calls=%d" rec-calls))
      (push (list 'note-queue-calls n rec-calls) report))
    ;; 3. Pull batching: independent paragraphs stay bounded per batch,
    ;;    while one enclosing div forces a single large batch.
    (let* ((paras (apply #'concat (make-list n "Para.\n\n")))
           (in-div (concat "::: box\n" paras ":::\n"))
           (max-q-paras 0) (refills-paras 0)
           (max-q-div 0) (refills-div 0)
           (orig-refill (symbol-function 'djot--parser-refill)))
      (cl-letf (((symbol-function 'djot--parser-refill)
                 (lambda (p &optional lines)
                   (cl-incf refills-paras)
                   (funcall orig-refill p lines)
                   (setq max-q-paras
                         (max max-q-paras
                              (length (djot--pstate-events p)))))))
        (let ((p (djot-parser-create paras)))
          (while (djot-parser-next p))))
      (cl-letf (((symbol-function 'djot--parser-refill)
                 (lambda (p &optional lines)
                   (cl-incf refills-div)
                   (funcall orig-refill p lines)
                   (setq max-q-div
                         (max max-q-div
                              (length (djot--pstate-events p)))))))
        (let ((p (djot-parser-create in-div)))
          (while (djot-parser-next p))))
      (unless (and (<= max-q-paras 4) (>= refills-paras n)
                   (> max-q-div (* 3 n)))
        (error "FV7.4 pull batching paras=(%d,%d) div=(%d,%d)"
               max-q-paras refills-paras max-q-div refills-div))
      (push (list 'pull-batch max-q-paras refills-paras max-q-div refills-div)
            report))
    ;; 4. Real HTML flush threshold & nested image single-pass alt extraction.
    (let* ((orig-link (symbol-function 'djot--push-link-open))
           (orig-img (symbol-function 'djot--push-image))
           (limit djot--html-flush-threshold)
           (doc (concat (make-string (* 3 (1- limit)) ?.) "[L](u)\n\n"
                        (make-string (* 3 (- limit 5)) ?.) "[L](u)\n\n"))
           (flushes 0)
           (img-doc (concat (apply #'concat (make-list 16 "![a "))
                            "leaf" (apply #'concat (make-list 16 "](u)"))))
           (img-calls 0))
      (cl-letf (((symbol-function 'djot--push-link-open)
                 (lambda (meta out)
                   (unless out (cl-incf flushes))
                   (funcall orig-link meta out))))
        (djot-render-html doc))
      (cl-letf (((symbol-function 'djot--push-image)
                 (lambda (&rest args)
                   (cl-incf img-calls)
                   (apply orig-img args))))
        (let ((html (djot-render-html img-doc)))
          (unless (string-search "leaf" html)
            (error "FV7.4 nested image alt missing leaf"))))
      ;; Only the outermost image calls djot--push-image; inner images are
      ;; consumed in the same linear pass without recursive re-entry.
      (unless (and (= flushes 2) (= img-calls 1))
        (error "FV7.4 flushes=%d img-calls=%d" flushes img-calls))
      (push (list 'html-flush-img flushes img-calls) report))
    ;; 5. Shared event list reuse: zero re-parses and untouched spine.
    (let* ((doc (concat "# H\n\n" (apply #'concat (make-list 16 "a *b*.\n\n"))))
           (events (djot-parse doc))
           (snap (copy-tree events t))
           (orig-parse (symbol-function 'djot--block-parse))
           (reparses 0) h1 h2)
      (cl-letf (((symbol-function 'djot--block-parse)
                 (lambda (&rest args)
                   (cl-incf reparses) (apply orig-parse args))))
        (setq h1 (djot-events-to-html events)
              h2 (djot-events-to-html events)))
      (unless (and (zerop reparses) (equal h1 h2) (equal events snap))
        (error "FV7.4 event reuse reparses=%d equal=%S"
               reparses (equal events snap)))
      (push (cons 'event-reuse-reparses reparses) report))
    (nreverse report)))

;;;; FV7.5 Stack peaks, index footprint and calibrated allocation probe

(defun djot-fv-cost--check-depth-and-space (depth)
  "Verify bounded Lisp recursion, explicit stack peaks and index slot size."
  (let ((report nil))
    ;; 1. Deep inline nesting under max-lisp-eval-depth = 400.
    (let* ((doc (concat (apply #'concat (make-list depth "{*")) "x"
                        (apply #'concat (make-list depth "*}"))))
           (max-lisp-eval-depth 400)
           (ev (djot-parse doc)))
      (unless (= (cl-count '(start strong nil) ev :test #'equal) depth)
        (error "FV7.5 inline depth=%d strong count mismatch" depth))
      (push (cons 'inline-depth depth) report))
    ;; 2. Deep Pass 1 container stack peak & return to root depth 1.
    (let* ((pre (apply #'concat (make-list depth "> ")))
           (doc (concat pre "x\n" pre "y\n"))
           (orig-open (symbol-function 'djot--pass1-open-blocks))
           (orig-unwind (symbol-function 'djot--pass1-unwind-to))
           (peak 0) (final-depth nil)
           (max-lisp-eval-depth 400))
      (cl-letf (((symbol-function 'djot--pass1-open-blocks)
                 (lambda (bs pos end)
                   (prog1 (funcall orig-open bs pos end)
                     (setq peak (max peak (djot--bstate-cdepth bs))))))
                ((symbol-function 'djot--pass1-unwind-to)
                 (lambda (bs target)
                   (prog1 (funcall orig-unwind bs target)
                     (setq final-depth (djot--bstate-cdepth bs))))))
        (let ((ev (djot-parse doc)))
          (unless (= (cl-count '(start blockquote nil) ev :test #'equal) depth)
            (error "FV7.5 blockquote depth=%d mismatch" depth))))
      ;; Root doc + DEPTH blockquotes = DEPTH + 1.
      (unless (and (= peak (1+ depth)) (eq final-depth 1))
        (error "FV7.5 unexpected cstack peak=%d final=%S for depth=%d"
               peak final-depth depth))
      (push (list 'cstack-peak depth peak final-depth) report))
    ;; 3. Incremental index slot footprint: 6 per range, 5 per block.
    (with-temp-buffer
      (dotimes (i 16)
        (insert (format "Para %d.\n\n" i)))
      (djot-incremental-mode 1)
      (djot-buffer-events)
      (let* ((cache djot--edit-cache)
             (rvec (djot--cache-index cache))
             (bvec (djot--cache-blocks cache))
             (rlen (length (aref rvec 0)))
             (blen (length (aref bvec 0))))
        (unless (and (= (length rvec) 16) (= (length bvec) 16)
                     (= rlen 6) (= blen 5))
          (error "FV7.5 unexpected index layout r=%d/%d b=%d/%d"
                 (length rvec) rlen (length bvec) blen))
        (push (list 'index-slots (length rvec) rlen (length bvec) blen)
              report)))
    (nreverse report)))

(defun djot-fv-cost--calibrate-alloc ()
  "Return non-nil if `memory-use-counts' detects known allocations."
  (when (fboundp 'memory-use-counts)
    (let* ((a (memory-use-counts))
           (c (make-list 256 nil))
           (v (make-vector 256 nil))
           (s (make-string 1024 ?a))
           (b (memory-use-counts)))
      (ignore c v s)
      ;; (CONSES FLOATS VECTOR-CELLS SYMBOLS STRING-CHARS INTERVALS STRINGS)
      (and (> (- (nth 0 b) (nth 0 a)) 200)
           (> (- (nth 2 b) (nth 2 a)) 200)
           (> (- (nth 4 b) (nth 4 a)) 500)))))

;;;; ERT entry points and extended sweep

(ert-deftest djot-fv-cost-attr-cache ()
  "Verify FV7.1 block-attribute failure cache work, sharing and 3N cap."
  (should (djot-fv-cost--check-attrs 32)))

(ert-deftest djot-fv-cost-inline-work ()
  "Verify FV7.2 inline cursor distance, lazy indexing, runs and labels."
  (should (djot-fv-cost--check-inline 32)))

(ert-deftest djot-fv-cost-index-ops ()
  "Verify FV7.3 raw vector/field read-write counts and logarithmic bounds."
  (should (djot-fv-cost--check-index-ops '(16 64 256))))

(ert-deftest djot-fv-cost-stream-and-html ()
  "Verify FV7.4 footnote transfers, Pull batching, HTML flushes and reuse."
  (should (djot-fv-cost--check-stream 64)))

(ert-deftest djot-fv-cost-depth-and-space ()
  "Verify FV7.5 bounded recursion, explicit stack peaks and index slots."
  (should (djot-fv-cost--check-depth-and-space 128)))

(defun djot-fv-cost-check-full ()
  "Run extended FV7 checks, ordinary-doc controls and allocation check."
  (let* ((attrs (djot-fv-cost--check-attrs 128))
         (inline (djot-fv-cost--check-inline 128))
         (index (djot-fv-cost--check-index-ops '(16 64 256 1024)))
         (stream (djot-fv-cost--check-stream 256))
         (depth (djot-fv-cost--check-depth-and-space 256))
         (root djot-fv-cost--root)
         (docs '("spec/djot/doc/quickstart-for-markdown-users.md"
                 "spec/djot/doc/cheatsheet.md"
                 "spec/djot/doc/syntax.md"))
         (alloc-ok (djot-fv-cost--calibrate-alloc)))
    (princ (format "FV7.1 attrs(128)=%d families\n" (length attrs)))
    (princ (format "FV7.2 inline(128)=%S\n" inline))
    (princ (format "FV7.3 index(16..1024)=%S\n" index))
    (princ (format "FV7.4 stream(256)=%S\n" stream))
    (princ (format "FV7.5 depth(256)=%S\n" depth))
    (dolist (rel docs)
      (let* ((path (expand-file-name rel root))
             (txt (with-temp-buffer
                    (insert-file-contents path)
                    (buffer-string)))
             (a (and alloc-ok (memory-use-counts)))
             (ev (djot-parse txt))
             (b (and alloc-ok (memory-use-counts)))
             (html (djot-events-to-html ev)))
        (princ (format "FV7 control %s chars=%d events=%d html=%d alloc=%s\n"
                       rel (length txt) (length ev) (length html)
                       (if alloc-ok
                           (format "cons=%d str-chars=%d vec=%d"
                                   (- (nth 0 b) (nth 0 a))
                                   (- (nth 4 b) (nth 4 a))
                                   (- (nth 2 b) (nth 2 a)))
                         "NA (unmeasurable)")))))))

(provide 'djot-fv-cost)
;;; djot-fv-cost.el ends here
