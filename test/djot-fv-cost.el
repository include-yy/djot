;;; djot-fv-cost.el --- Complexity & resource checks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV7 deterministic operation-count and resource checks corresponding to
;; `docs/complexity.md'.  Internal operations are observed directly on
;; compile/load-time source-instrumented clones (guarded by SHA-256 hashes
;; of `djot.el', `djot-html.el', and `djot-incremental.el') and cross-checked
;; for exact result/state equivalence against the live loaded modules:
;; - FV7.1: Real prefix loop steps (no probe re-entry), table lookups, cache
;;   vs fence rejections, path pushes/peaks (including successful scans),
;;   actual `puthash' writes/new/same-value/diff-value overwrites, context
;;   object sharing, 3N key cap, and both early-reject and full-continuation
;;   staircase controls.
;; - FV7.2: Real inline opener pushes, pops, parent-chain reads, bracket
;;   demotions, run reattaches, actual search distances in destination and
;;   backtick scans (including genuine backtick misses), both `]' and `}'
;;   negative caches, and linear vs spec-mandated quadratic regimes.
;; - FV7.3: Instrumented copies of the 8 interval-index routines tracking raw
;;   vector reads (`aref'/`elt'/`seq-elt'), writes, field reads/writes,
;;   copies, loops, higher-order scans (`mapc'/`mapcar'/etc.), recursion, and
;;   net slot changes across positive/negative/cancelling/zero deltas, query
;;   boundaries, exact witnesses, and clean-prefix `eq' object reuse.
;; - FV7.4: Real footnote `maphash' entry visits separated from transfers and
;;   observer callbacks, nested image single-pass cursor traversal steps,
;;   Pull batching, HTML flush thresholds, and deep cons/string identity
;;   preservation across repeated shared-event rendering.
;; - FV7.5: Real inline `frames' stack push/pop/peak/exhaustion separating
;;   physical frames from logical nesting, Pass 1 container stack peak, and
;;   fixed-slot index footprint (noting uncounted variable payloads).
;;
;; Recompile this test whenever any of the three core modules changes.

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

;;;; Core source-hash guard (djot.el, djot-html.el, djot-incremental.el)

(eval-and-compile
  (defun djot-fv-cost--core-hashes (file)
    "Return SHA-256 alist of the three core modules relative to test FILE."
    (let ((dir (file-name-directory file)))
      (mapcar
       (lambda (rel)
         (cons rel
               (with-temp-buffer
                 (insert-file-contents (expand-file-name rel dir))
                 (secure-hash 'sha256 (current-buffer)))))
       '("../djot.el" "../djot-html.el" "../djot-incremental.el")))))

(let ((built (eval-when-compile
               (when (bound-and-true-p byte-compile-current-file)
                 (djot-fv-cost--core-hashes byte-compile-current-file)))))
  (when (and built (not (equal built
                               (djot-fv-cost--core-hashes load-file-name))))
    (error "Core module changed.  Recompile djot-fv-cost.el")))

;;;; Shared compile/load-time AST instrumentation helpers

(eval-and-compile
  (defun djot-fv-cost--walk-binding (binding walk-fn)
    "Instrument initializer in let BINDING using WALK-FN."
    (if (consp binding)
        (cons (car binding) (mapcar walk-fn (cdr binding)))
      binding))

  (defun djot-fv-cost--bump (var slot &optional delta)
    "Return an increment form adding DELTA (default 1) to VAR[SLOT]."
    (if delta
        `(when ,var
           (aset ,var ,slot (+ (aref ,var ,slot) ,delta)))
      `(when ,var
         (aset ,var ,slot (1+ (aref ,var ,slot))))))

  (defun djot-fv-cost--read-defs (dir rel-file targets walk-fn &optional exempt)
    "Read TARGETS from REL-FILE in DIR and rewrite each body via WALK-FN.
EXEMPT lists original symbols allowed to have zero direct probe sites."
    (let ((src (expand-file-name rel-file dir))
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
                       (assq (cadr form) targets))
              (let* ((orig (cadr form))
                     (alias (cdr (assq orig targets)))
                     (args (nth 2 form))
                     (body (nthcdr 3 form))
                     (doc (when (and (stringp (car body)) (cdr body))
                            (pop body)))
                     (hits (vector 0))
                     (rewritten (mapcar (lambda (f)
                                          (funcall walk-fn f orig hits))
                                        body)))
                (when (and (not (memq orig exempt))
                           (zerop (aref hits 0)))
                  (error "FV7 zero probe sites in %S (%s)" orig rel-file))
                (puthash orig (aref hits 0) found)
                (push `(defun ,alias ,args
                         ,@(when doc (list doc))
                         ,@rewritten)
                      defs))))))
      (dolist (pair targets)
        (unless (gethash (car pair) found)
          (error "FV7 missing target %S in %s" (car pair) rel-file)))
      (nreverse defs))))

;;;; FV7.3 Interval index instrumentation (8 routines, 8 counters)

(defvar djot-fv-cost--idx-ops nil
  "Active counter vector for FV7.3 interval index probes.
Slots: [0:VEC-R 1:VEC-W 2:FIELD-R 3:FIELD-W 4:COPIES
        5:LOOP-STEPS 6:REC-CALLS 7:INDIRECT-SCANS].")

(eval-and-compile
  (defconst djot-fv-cost--idx-targets
    '((djot--edit-locate         . djot-fv-clone--edit-locate)
      (djot--edit-slot-offset    . djot-fv-clone--edit-slot-offset)
      (djot--edit-shift          . djot-fv-clone--edit-shift)
      (djot--edit-containing     . djot-fv-clone--edit-containing)
      (djot--edit-expand-offsets . djot-fv-clone--edit-expand-offsets)
      (djot--edit-resize         . djot-fv-clone--edit-resize)
      (djot--edit-localize       . djot-fv-clone--edit-localize)
      (djot--edit-overwrite      . djot-fv-clone--edit-overwrite))
    "Interval index routines cloned and instrumented at compile/load time.")

  (defconst djot-fv-cost--idx-field-accessors
    '(djot--node-beg djot--node-end djot--node-shift
      djot--range-beg djot--range-end djot--range-shift djot--range-chunk
      djot--block-beg djot--block-end djot--block-shift)
    "Node field accessors counted as field reads or field writes.")

  (defconst djot-fv-cost--idx-hof-seq
    '(mapc mapcar mapconcat seq-map seq-filter seq-some seq-every-p
           cl-some cl-every cl-find cl-find-if cl-count cl-count-if
           cl-position cl-position-if)
    "Higher-order sequence scanners counted as indirect linear scans.")

  (defun djot-fv-cost--idx-bump (slot &optional delta)
    "Increment FV7.3 counter SLOT by DELTA."
    (djot-fv-cost--bump 'djot-fv-cost--idx-ops slot delta))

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
                (cl-incf (aref hits 0))
                (push `(progn ,(djot-fv-cost--idx-bump 3)
                              (setf (,(car place)
                                     ,@(mapcar walk-fn (cdr place)))
                                    ,(funcall walk-fn val)))
                      out))
            (push `(setf ,(funcall walk-fn place) ,(funcall walk-fn val))
                  out))))
      (if (null (cdr out)) (car out) (cons 'progn (nreverse out)))))

  (defun djot-fv-cost--walk-idx (form fn-name hits)
    "Walk FORM in index routine FN-NAME, recording site count in HITS."
    (cl-labels
        ((walk (x)
           (if (not (consp x))
               x
             (let ((head (car x))
                   (tail (cdr x)))
               (cond
                ((memq head '(quote function declare)) x)
                ((memq head '(aref elt seq-elt))
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--idx-bump 0)
                         (,head ,@(mapcar #'walk tail))))
                ((eq head 'aset)
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--idx-bump 1)
                         (aset ,@(mapcar #'walk tail))))
                ((memq head djot-fv-cost--idx-field-accessors)
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--idx-bump 2)
                         (,head ,@(mapcar #'walk tail))))
                ((eq head 'setf)
                 (djot-fv-cost--walk-setf tail #'walk hits))
                ((memq head '(copy-sequence copy-tree vconcat))
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--idx-bump 4)
                         (,head ,@(mapcar #'walk tail))))
                ((eq head 'while)
                 (cl-incf (aref hits 0))
                 `(while ,(walk (car tail))
                    ,(djot-fv-cost--idx-bump 5)
                    ,@(mapcar #'walk (cdr tail))))
                ((memq head '(dotimes dolist))
                 (cl-incf (aref hits 0))
                 (let ((spec (car tail)))
                   `(,head (,(car spec) ,@(mapcar #'walk (cdr spec)))
                           ,(djot-fv-cost--idx-bump 5)
                           ,@(mapcar #'walk (cdr tail)))))
                ((eq head 'seq-doseq)
                 (cl-incf (aref hits 0))
                 (let ((spec (car tail)))
                   `(progn
                      ,(djot-fv-cost--idx-bump 7)
                      (seq-doseq (,(car spec) ,@(mapcar #'walk (cdr spec)))
                        ,(djot-fv-cost--idx-bump 5)
                        ,(djot-fv-cost--idx-bump 0)
                        ,@(mapcar #'walk (cdr tail))))))
                ((memq head djot-fv-cost--idx-hof-seq)
                 (cl-incf (aref hits 0))
                 (let ((fn-arg (walk (car tail)))
                       (seq-arg (walk (cadr tail)))
                       (rest-args (mapcar #'walk (cddr tail)))
                       (s-var (gensym "seq-"))
                       (n-var (gensym "len-")))
                   `(let* ((,s-var ,seq-arg)
                           (,n-var (if (sequencep ,s-var) (length ,s-var) 0)))
                      ,(djot-fv-cost--idx-bump 7)
                      ,(djot-fv-cost--idx-bump 5 n-var)
                      ,(djot-fv-cost--idx-bump 0 n-var)
                      (,head ,fn-arg ,s-var ,@rest-args))))
                ((eq head 'lambda)
                 `(lambda ,(car tail) ,@(mapcar #'walk (cdr tail))))
                ((and (eq fn-name 'djot--edit-expand-offsets)
                      (eq head 'when)
                      (equal (car tail) '(< lo hi)))
                 (cl-incf (aref hits 0))
                 `(when ,(walk (car tail))
                    ,(djot-fv-cost--idx-bump 6)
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
      (walk form))))

;;;; FV7.1 Attribute cache & prefix instrumentation (zero probe re-entry)

(defvar djot-fv-cost--attr-ops nil
  "Active counter vector for FV7.1 attribute cache probes.
Slots: [0:PREFIX-STEPS 1:LOOKUPS 2:CACHE-REJECTS 3:FENCE-REJECTS
        4:PATH-PUSHES 5:MAX-PATH 6:PUTHASH-WRITES 7:PUTHASH-NEW
        8:PUTHASH-SAME 9:PUTHASH-DIFF].")

(eval-and-compile
  (defconst djot-fv-cost--attr-targets
    '((djot--match-prefix-on-line . djot-fv-clone--match-prefix-on-line)
      (djot--next-attr-line       . djot-fv-clone--next-attr-line)
      (djot--try-block-attrs-src  . djot-fv-clone--try-block-attrs-src))
    "Block-attribute cache routines cloned for FV7.1 instrumentation.")

  (defun djot-fv-cost--attr-bump (slot &optional delta)
    "Increment FV7.1 counter SLOT by DELTA."
    (djot-fv-cost--bump 'djot-fv-cost--attr-ops slot delta))

  (defun djot-fv-cost--walk-attr (form fn-name hits)
    "Instrument FORM inside attribute cache routine FN-NAME."
    (cl-labels
        ((walk (x)
           (if (not (consp x))
               x
             (let ((head (car x))
                   (tail (cdr x)))
               (cond
                ((memq head '(quote function declare)) x)
                ;; Exact prefix-matching loop iteration count.
                ((and (eq fn-name 'djot--match-prefix-on-line)
                      (eq head 'while))
                 (cl-incf (aref hits 0))
                 `(while ,(walk (car tail))
                    ,(djot-fv-cost--attr-bump 0)
                    ,@(mapcar #'walk (cdr tail))))
                ;; Real table lookup count.
                ((and (eq fn-name 'djot--next-attr-line)
                      (eq head 'gethash))
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--attr-bump 1)
                         (gethash ,@(mapcar #'walk tail))))
                ;; Separate fence rejection vs cache-hit rejection without
                ;; ever re-invoking prefix matching.
                ((and (eq fn-name 'djot--next-attr-line)
                      (eq head 'unless)
                      (eq (car-safe (car tail)) 'or)
                      (= (length (cdar tail)) 2))
                 (cl-incf (aref hits 0))
                 (let ((fence-test (walk (nth 1 (car tail))))
                       (cache-test (walk (nth 2 (car tail))))
                       (body (mapcar #'walk (cdr tail))))
                   `(cond
                     (,fence-test ,(djot-fv-cost--attr-bump 3) nil)
                     (,cache-test ,(djot-fv-cost--attr-bump 2) nil)
                     (t ,@body))))
                ;; Real path push and peak path length (even on success!).
                ((and (eq fn-name 'djot--next-attr-line)
                      (eq head 'push)
                      (equal (cadr tail) '(djot--attr-src-path source)))
                 (cl-incf (aref hits 0))
                 `(progn
                    (push ,(walk (car tail)) (djot--attr-src-path source))
                    ,(djot-fv-cost--attr-bump 4)
                    (when djot-fv-cost--attr-ops
                      (let ((len (length (djot--attr-src-path source))))
                        (when (> len (aref djot-fv-cost--attr-ops 5))
                          (aset djot-fv-cost--attr-ops 5 len))))))
                ;; Record non-zero site on attr-misses access so a mutant
                ;; removing `puthash' still compiles and fails at runtime.
                ((and (eq fn-name 'djot--try-block-attrs-src)
                      (eq head 'djot--bstate-attr-misses))
                 (cl-incf (aref hits 0))
                 `(djot--bstate-attr-misses ,@(mapcar #'walk tail)))
                ;; Real puthash writes, distinguishing new / same / diff.
                ((and (eq fn-name 'djot--try-block-attrs-src)
                      (eq head 'puthash))
                 (cl-incf (aref hits 0))
                 (let ((kv (gensym "k-"))
                       (vv (gensym "v-"))
                       (tv (gensym "t-"))
                       (ov (gensym "old-")))
                   `(let* ((,kv ,(walk (nth 0 tail)))
                           (,vv ,(walk (nth 1 tail)))
                           (,tv ,(walk (nth 2 tail)))
                           (,ov (gethash ,kv ,tv 'djot-fv-cost--absent)))
                      ,(djot-fv-cost--attr-bump 6)
                      (cond
                       ((eq ,ov 'djot-fv-cost--absent)
                        ,(djot-fv-cost--attr-bump 7))
                       ((equal ,ov ,vv)
                        ,(djot-fv-cost--attr-bump 8))
                       (t ,(djot-fv-cost--attr-bump 9)))
                      (puthash ,kv ,vv ,tv))))
                ((memq head '(let let* when-let* if-let*))
                 `(,head ,(mapcar (lambda (b)
                                    (djot-fv-cost--walk-binding b #'walk))
                                  (car tail))
                         ,@(mapcar #'walk (cdr tail))))
                ((assq head djot-fv-cost--attr-targets)
                 `(,(cdr (assq head djot-fv-cost--attr-targets))
                   ,@(mapcar #'walk tail)))
                (t (cons head (mapcar #'walk tail))))))))
      (walk form))))

;;;; FV7.2 / FV7.4 / FV7.5 Core internal work instrumentation

(defvar djot-fv-cost--inl-ops nil
  "Active counter vector for FV7.2/FV7.5 inline probes.
Slots: [0:PUSHES 1:POP-CALLS 2:POPS 3:PARENT-READS 4:DEMOTES
        5:REATTACHES 6:DEST-SEARCHES 7:DEST-CHARS 8:BT-CALLS
        9:BT-HITS 10:BT-MISSES 11:BT-CHARS 12:FRAME-PUSHES
        13:FRAME-POPS 14:FRAME-PEAK 15:FRAME-FINAL].")

(defvar djot-fv-cost--stream-ops nil
  "Active counter vector for FV7.4 footnote & image probes.
Slots: [0:NOTE-TABLES 1:NOTE-ENTRIES 2:NOTE-TRANSFERS 3:NOTE-OBS
        4:IMG-OUTER 5:IMG-EVENTS 6:IMG-EXTRA-STEPS].")

(eval-and-compile
  (defconst djot-fv-cost--inl-targets
    '((djot--pop-through           . djot-fv-clone--pop-through)
      (djot--pair-run              . djot-fv-clone--pair-run)
      (djot--pair-close-paren      . djot-fv-clone--pair-close-paren)
      (djot--pair-close-bracket    . djot-fv-clone--pair-close-bracket)
      (djot--pair-open-brace       . djot-fv-clone--pair-open-brace)
      (djot--pair-delimiter        . djot-fv-clone--pair-delimiter)
      (djot--inline-pairs          . djot-fv-clone--inline-pairs)
      (djot--scan-destination      . djot-fv-clone--scan-destination)
      (djot--find-matching-backticks . djot-fv-clone--find-matching-backticks)
      (djot--push-inlines          . djot-fv-clone--push-inlines))
    "Inline pairing, scan and frame routines cloned for FV7.2/FV7.5.")

  (defconst djot-fv-cost--note-targets
    '((djot--pass1-merge-notes . djot-fv-clone--pass1-merge-notes))
    "Footnote merge routine cloned for FV7.4.")

  (defconst djot-fv-cost--img-targets
    '((djot--push-image . djot-fv-clone--push-image))
    "Image renderer routine cloned for FV7.4.")

  (defun djot-fv-cost--inl-bump (slot &optional delta)
    "Increment FV7.2/FV7.5 counter SLOT by DELTA."
    (djot-fv-cost--bump 'djot-fv-cost--inl-ops slot delta))

  (defun djot-fv-cost--stm-bump (slot &optional delta)
    "Increment FV7.4 counter SLOT by DELTA."
    (djot-fv-cost--bump 'djot-fv-cost--stream-ops slot delta))

  (defun djot-fv-cost--walk-inl (form fn-name hits)
    "Instrument FORM inside inline routine FN-NAME."
    (cl-labels
        ((walk (x)
           (if (not (consp x))
               x
             (let ((head (car x))
                   (tail (cdr x)))
               (cond
                ((memq head '(quote function declare)) x)
                ;; Opener frame pushes.
                ((eq head 'djot--make-opener)
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--inl-bump 0)
                         (djot--make-opener ,@(mapcar #'walk tail))))
                ;; Parent chain reads inside pairing stack helpers.
                ((eq head 'djot--opener-parent)
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--inl-bump 3)
                         (djot--opener-parent ,@(mapcar #'walk tail))))
                ;; Pop-through loop count.
                ((and (eq fn-name 'djot--pop-through)
                      (eq head 'while)
                      (equal (car tail) '(not (eq stack rest))))
                 (cl-incf (aref hits 0))
                 `(progn
                    ,(djot-fv-cost--inl-bump 1)
                    (while ,(walk (car tail))
                      ,(djot-fv-cost--inl-bump 2)
                      ,@(mapcar #'walk (cdr tail)))))
                ;; Bracket demotion in djot--pair-close-bracket.
                ((and (eq fn-name 'djot--pair-close-bracket)
                      (eq head 'aset)
                      (equal (nth 2 tail) '(djot--opener-prev open)))
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--inl-bump 4)
                         (aset ,@(mapcar #'walk tail))))
                ;; Partial-close run reattach in djot--pair-delimiter.
                ((and (eq fn-name 'djot--pair-delimiter)
                      (eq head 'aset)
                      (equal tail '(heads key open)))
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--inl-bump 5)
                         (aset heads key open)))
                ;; Actual search distance in djot--scan-destination.
                ((and (eq fn-name 'djot--scan-destination)
                      (memq head '(string-match-p string-match string-search)))
                 (cl-incf (aref hits 0))
                 (let ((a0 (walk (nth 0 tail)))
                       (a1 (walk (nth 1 tail)))
                       (a2 (when (nth 2 tail) (walk (nth 2 tail))))
                       (sv (gensym "str-"))
                       (pv (gensym "pos-"))
                       (hv (gensym "hit-")))
                   `(let* ((,sv ,a1)
                           (,pv (or ,a2 0))
                           (,hv (,head ,a0 ,sv ,pv)))
                      ,(djot-fv-cost--inl-bump 6)
                      ,(djot-fv-cost--inl-bump
                        7 `(if ,hv (1+ (- ,hv ,pv)) (- (length ,sv) ,pv)))
                      ,hv)))
                ;; Actual search distance in djot--find-matching-backticks.
                ((and (eq fn-name 'djot--find-matching-backticks)
                      (memq head '(string-search string-match-p string-match)))
                 (cl-incf (aref hits 0))
                 (let ((a0 (walk (nth 0 tail)))
                       (a1 (walk (nth 1 tail)))
                       (a2 (when (nth 2 tail) (walk (nth 2 tail))))
                       (sv (gensym "str-"))
                       (pv (gensym "pos-"))
                       (hv (gensym "hit-")))
                   `(let* ((,sv ,a1)
                           (,pv (or ,a2 0))
                           (,hv (,head ,a0 ,sv ,pv)))
                      ,(djot-fv-cost--inl-bump
                        11 `(if ,hv (1+ (- ,hv ,pv)) (- (length ,sv) ,pv)))
                      ,hv)))
                ;; Inline physical frame stack pushes/pops/peak in push-inlines.
                ((and (eq fn-name 'djot--push-inlines)
                      (eq head 'djot--inline-enter-child))
                 (cl-incf (aref hits 0))
                 (let ((prev (gensym "fr-")))
                   `(let ((,prev frames))
                      ,x
                      (when (and djot-fv-cost--inl-ops (not (eq frames ,prev)))
                        (aset djot-fv-cost--inl-ops 12
                              (1+ (aref djot-fv-cost--inl-ops 12)))
                        (let ((d (length frames)))
                          (when (> d (aref djot-fv-cost--inl-ops 14))
                            (aset djot-fv-cost--inl-ops 14 d)))))))
                ((and (eq fn-name 'djot--push-inlines)
                      (eq head 'djot--inline-exit-frame))
                 (cl-incf (aref hits 0))
                 (let ((prev (gensym "fr-")))
                   `(let ((,prev frames))
                      ,x
                      (when (and djot-fv-cost--inl-ops (not (eq frames ,prev)))
                        (aset djot-fv-cost--inl-ops 13
                              (1+ (aref djot-fv-cost--inl-ops 13))))
                      (when djot-fv-cost--inl-ops
                        (aset djot-fv-cost--inl-ops 15 (length frames))))))
                ((memq head '(let let* when-let* if-let*))
                 `(,head ,(mapcar (lambda (b)
                                    (djot-fv-cost--walk-binding b #'walk))
                                  (car tail))
                         ,@(mapcar #'walk (cdr tail))))
                ((assq head djot-fv-cost--inl-targets)
                 `(,(cdr (assq head djot-fv-cost--inl-targets))
                   ,@(mapcar #'walk tail)))
                (t (cons head (mapcar #'walk tail))))))))
      (let ((res (walk form)))
        ;; Wrap top-level return of djot--find-matching-backticks to record
        ;; calls, hits and genuine misses.
        (if (and (eq fn-name 'djot--find-matching-backticks)
                 (eq (car-safe form) 'let*))
            (let ((rv (gensym "bt-")))
              `(let ((,rv ,res))
                 ,(djot-fv-cost--inl-bump 8)
                 (if ,rv ,(djot-fv-cost--inl-bump 9)
                   ,(djot-fv-cost--inl-bump 10))
                 ,rv))
          res))))

  (defun djot-fv-cost--walk-notes (form _fn-name hits)
    "Instrument `djot--pass1-merge-notes' to count table/entry/transfer ops."
    (cl-labels
        ((walk (x)
           (if (not (consp x))
               x
             (let ((head (car x))
                   (tail (cdr x)))
               (cond
                ((memq head '(quote function declare)) x)
                ((eq head 'maphash)
                 (cl-incf (aref hits 0))
                 (let ((fn-arg (walk (car tail)))
                       (tb-arg (walk (cadr tail)))
                       (fv (gensym "fn-")))
                   `(let ((,fv ,fn-arg))
                      ,(djot-fv-cost--stm-bump 0)
                      (maphash (lambda (k v)
                                 ,(djot-fv-cost--stm-bump 1)
                                 (funcall ,fv k v))
                               ,tb-arg))))
                ((eq head 'puthash)
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--stm-bump 2)
                         (puthash ,@(mapcar #'walk tail))))
                ((eq head 'djot--obs-def)
                 (cl-incf (aref hits 0))
                 `(progn ,(djot-fv-cost--stm-bump 3)
                         (djot--obs-def ,@(mapcar #'walk tail))))
                ((eq head 'lambda)
                 `(lambda ,(car tail) ,@(mapcar #'walk (cdr tail))))
                ((memq head '(let let* when-let* if-let*))
                 `(,head ,(mapcar (lambda (b)
                                    (djot-fv-cost--walk-binding b #'walk))
                                  (car tail))
                         ,@(mapcar #'walk (cdr tail))))
                (t (cons head (mapcar #'walk tail))))))))
      (walk form)))

  (defun djot-fv-cost--walk-img (form _fn-name hits)
    "Instrument `djot--push-image' to count events and extra list walks."
    (cl-labels
        ((walk (x)
           (if (not (consp x))
               x
             (let ((head (car x))
                   (tail (cdr x)))
               (cond
                ((memq head '(quote function declare)) x)
                ((eq head 'djot--next-html-event)
                 (cl-incf (aref hits 0))
                 (let ((evv (gensym "ev-")))
                   `(let ((,evv (djot--next-html-event ,@(mapcar #'walk tail))))
                      (when ,evv ,(djot-fv-cost--stm-bump 5))
                      ,evv)))
                ;; Detect extra O(remaining) scans over cursor/lists!
                ((memq head '(length safe-length last copy-sequence copy-alist
                                     nthcdr reverse))
                 (cl-incf (aref hits 0))
                 (let ((arg (walk (car tail)))
                       (rest (mapcar #'walk (cdr tail)))
                       (lv (gensym "lst-")))
                   `(let ((,lv ,arg))
                      (when (listp ,lv)
                        ,(djot-fv-cost--stm-bump 6 `(length ,lv)))
                      (,head ,lv ,@rest))))
                ((memq head '(mapc mapcar seq-doseq))
                 (cl-incf (aref hits 0))
                 (let ((fn-a (walk (car tail)))
                       (sq-a (walk (cadr tail)))
                       (sv (gensym "seq-")))
                   `(let ((,sv ,sq-a))
                      (when (sequencep ,sv)
                        ,(djot-fv-cost--stm-bump 6 `(length ,sv)))
                      (,head ,fn-a ,sv))))
                ((eq head 'lambda)
                 `(lambda ,(car tail) ,@(mapcar #'walk (cdr tail))))
                ((memq head '(let let* when-let* if-let*))
                 `(,head ,(mapcar (lambda (b)
                                    (djot-fv-cost--walk-binding b #'walk))
                                  (car tail))
                         ,@(mapcar #'walk (cdr tail))))
                (t (cons head (mapcar #'walk tail))))))))
      (let ((res (walk form)))
        (if (eq (car-safe form) 'let)
            `(progn ,(djot-fv-cost--stm-bump 4) ,res)
          res)))))

(defmacro djot-fv-cost--define-probes ()
  "Expand all FV7 source-instrumented probe routines."
  (let ((dir (file-name-directory (macroexp-file-name))))
    `(progn
       ,@(djot-fv-cost--read-defs
          dir "../djot-incremental.el" djot-fv-cost--idx-targets
          #'djot-fv-cost--walk-idx '(djot--edit-slot-offset))
       ,@(djot-fv-cost--read-defs
          dir "../djot.el" djot-fv-cost--attr-targets
          #'djot-fv-cost--walk-attr)
       ,@(djot-fv-cost--read-defs
          dir "../djot.el" djot-fv-cost--inl-targets
          #'djot-fv-cost--walk-inl
          '(djot--pair-run djot--pair-close-paren))
       ,@(djot-fv-cost--read-defs
          dir "../djot.el" djot-fv-cost--note-targets
          #'djot-fv-cost--walk-notes)
       ,@(djot-fv-cost--read-defs
          dir "../djot-html.el" djot-fv-cost--img-targets
          #'djot-fv-cost--walk-img))))

(djot-fv-cost--define-probes)

;;;; FV7.3 Interval index checks (full branch, sign, boundary & reuse matrix)

(defun djot-fv-cost--log2-cap (n)
  "Return floor(log2 N) + 1 for positive integer N."
  (let ((k 0) (v n))
    (while (> v 1)
      (setq v (ash v -1) k (1+ k)))
    (1+ k)))

(defun djot-fv-cost--make-ranges (n)
  "Build a clean range vector of length N with separated intervals."
  (let ((rule (djot--make-rule 'paragraph 0))
        (vec (make-vector n nil)))
    (dotimes (i n)
      (aset vec i (djot--make-range (+ 1 (* 10 i)) (+ 9 (* 10 i))
                                    0 i rule nil)))
    vec))

(defun djot-fv-cost--measure-idx (fn)
  "Call FN with a fresh 8-slot FV7.3 counter vector; return (RES . OPS)."
  (let* ((ops (make-vector 8 0))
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

(defun djot-fv-cost--check-shift-case (r-probe r-real n slot delta cap)
  "Verify `djot--edit-shift' on size N R-PROBE vs R-REAL at SLOT by DELTA.
Enforce logarithmic bound CAP on steps, reads and writes."
  (let* ((before (copy-tree r-probe t))
         (m (djot-fv-cost--measure-idx
             (lambda () (djot-fv-clone--edit-shift r-probe slot delta))))
         (ops (cdr m))
         (net (djot-fv-cost--net-mutated before r-probe))
         (vr (aref ops 0)) (vw (aref ops 1))
         (fr (aref ops 2)) (fw (aref ops 3))
         (cp (aref ops 4)) (lp (aref ops 5))
         (ind (aref ops 7)))
    (djot--edit-shift r-real slot delta)
    (unless (equal r-probe r-real)
      (error "FV7.3 shift probe diverged from live at n=%d slot=%d d=%d"
             n slot delta))
    (unless (and (> lp 0) (<= lp cap))
      (error "FV7.3 shift(%d,%d,%d) loop-steps=%d cap=%d" n slot delta lp cap))
    (unless (and (> vr 0) (<= vr lp))
      (error "FV7.3 shift(%d,%d,%d) vec-reads=%d loop=%d" n slot delta vr lp))
    (unless (and (= vw 0) (= cp 0) (= ind 0))
      (error "FV7.3 shift(%d,%d,%d) unexpected vw=%d cp=%d ind=%d"
             n slot delta vw cp ind))
    (unless (and (> fr 0) (<= fr (* 3 lp)))
      (error "FV7.3 shift(%d,%d,%d) field-reads=%d > 3*loop (%d)"
             n slot delta fr (* 3 lp)))
    (unless (and (> fw 0) (<= fw (* 3 lp)))
      (error "FV7.3 shift(%d,%d,%d) field-writes=%d > 3*loop (%d)"
             n slot delta fw (* 3 lp)))
    (unless (<= net lp)
      (error "FV7.3 shift(%d,%d,%d) net-mutated=%d > loop=%d"
             n slot delta net lp))
    ops))

(defun djot-fv-cost--check-index-ops (sizes)
  "Verify FV7.3 read/write/copy/step bounds across SIZES vs live code."
  (let ((summary nil))
    (dolist (n sizes)
      (let* ((cap (djot-fv-cost--log2-cap n))
             (r-probe (djot-fv-cost--make-ranges n))
             (r-real (djot-fv-cost--make-ranges n))
             (max-shift-steps 0) (max-shift-fr 0)
             (max-loc-steps 0) (max-cnt-vr 0))
        ;; 1. Exact step witnesses on n=16 matching Lean editLocateSteps_16_*.
        (when (= n 16)
          (let* ((m0 (djot-fv-cost--measure-idx
                      (lambda () (djot-fv-clone--edit-locate r-probe 0 t))))
                 (m15 (djot-fv-cost--measure-idx
                       (lambda ()
                         (djot-fv-clone--edit-locate r-probe 15 t)))))
            (unless (and (= (aref (cdr m0) 5) 5) (= (aref (cdr m0) 0) 5))
              (error "FV7.3 locate(16,0,t) expected 5 steps/reads, got %S"
                     (cdr m0)))
            (unless (and (= (aref (cdr m15) 5) 4) (= (aref (cdr m15) 0) 4))
              (error "FV7.3 locate(16,15,t) expected 4 steps/reads, got %S"
                     (cdr m15)))))
        ;; 2. djot--edit-shift: positive, negative, cancelling & zero deltas.
        (dolist (slot (list 0 1 (/ n 3) (/ n 2) (- n 2) (1- n)))
          (dolist (delta '(7 -3 0 -4))
            (let ((ops (djot-fv-cost--check-shift-case
                        r-probe r-real n slot delta cap)))
              (setq max-shift-steps (max max-shift-steps (aref ops 5))
                    max-shift-fr (max max-shift-fr (aref ops 2))))))
        ;; After +7, -3, 0, -4 at every tested slot, net delta = 0: verify
        ;; all expanded offsets cancelled back to 0!
        (let ((offs (make-vector n 0)))
          (djot--edit-expand-offsets r-real offs 0 n 0)
          (dotimes (i n)
            (unless (= (aref offs i) 0)
              (error "FV7.3 cancelling shifts left nonzero offset at %d: %d"
                     i (aref offs i)))))
        ;; Apply one positive + one negative shift so locate/containing see
        ;; real non-zero mixed deferred shifts.
        (djot-fv-cost--check-shift-case r-probe r-real n 1 11 cap)
        (djot-fv-cost--check-shift-case r-probe r-real n (/ n 2) -5 cap)
        ;; 3. djot--edit-locate (by-slot, by-pos, out-of-bounds) & containing.
        (dolist (slot (list 0 (/ n 4) (/ n 2) (1- n) n))
          (let* ((ms (djot-fv-cost--measure-idx
                      (lambda () (djot-fv-clone--edit-locate r-probe slot t))))
                 (rs (djot--edit-locate r-real slot t))
                 (ops (cdr ms))
                 (vr (aref ops 0)) (vw (aref ops 1))
                 (fr (aref ops 2)) (fw (aref ops 3))
                 (cp (aref ops 4)) (lp (aref ops 5)) (ind (aref ops 7)))
            (unless (equal (car ms) rs)
              (error "FV7.3 locate-slot mismatch at n=%d slot=%d" n slot))
            ;; Exact equality: each loop step reads exactly 1 vector slot.
            (unless (and (> lp 0) (<= lp cap) (= vr lp) (= vw 0) (= fw 0)
                         (= cp 0) (= ind 0) (<= fr lp))
              (error "FV7.3 locate-slot(%d,%d) bad ops=%S cap=%d"
                     n slot ops cap))
            (setq max-loc-steps (max max-loc-steps lp))))
        (dolist (slot (list 0 (/ n 4) (/ n 2) (1- n)))
          (let* ((off (cdr (djot--edit-locate r-real slot t)))
                 (entry (aref r-real slot))
                 (b (+ off (djot--node-beg entry)))
                 (e (+ off (djot--node-end entry))))
            ;; Test interior, edges, before-first, gap, and past-end.
            (dolist (pos (list b (+ b 2) e (1+ e) 0 (+ e 50000)))
              (let* ((mp (djot-fv-cost--measure-idx
                          (lambda () (djot-fv-clone--edit-locate r-probe pos))))
                     (rp (djot--edit-locate r-real pos))
                     (ops (cdr mp))
                     (vr (aref ops 0)) (vw (aref ops 1))
                     (fr (aref ops 2)) (fw (aref ops 3))
                     (cp (aref ops 4)) (lp (aref ops 5)) (ind (aref ops 7)))
                (unless (equal (car mp) rp)
                  (error "FV7.3 locate-pos mismatch at n=%d pos=%d" n pos))
                (unless (and (> lp 0) (<= lp cap) (= vr lp) (= vw 0)
                             (<= lp fr) (<= fr (* 2 lp)) (= fw 0)
                             (= cp 0) (= ind 0))
                  (error "FV7.3 locate-pos(%d,%d) bad ops=%S cap=%d"
                         n pos ops cap))))
            (dolist (pair (list (cons b e) (cons b b) (cons e e)
                                (cons 0 0) (cons (1+ e) (1+ e))
                                (cons (+ e 50000) (+ e 50001))))
              (let* ((mc (djot-fv-cost--measure-idx
                          (lambda ()
                            (djot-fv-clone--edit-containing
                             r-probe (car pair) (cdr pair)))))
                     (rc (djot--edit-containing r-real (car pair) (cdr pair)))
                     (ops (cdr mc))
                     (vr (aref ops 0)) (vw (aref ops 1))
                     (fr (aref ops 2)) (fw (aref ops 3))
                     (cp (aref ops 4)) (lp (aref ops 5)) (ind (aref ops 7)))
                (unless (equal (car mc) rc)
                  (error "FV7.3 containing mismatch at n=%d %S" n pair))
                (unless (and (> lp 0) (<= lp cap) (<= vr (1+ lp))
                             (= vw 0) (<= fr (+ 2 (* 2 lp))) (= fw 0)
                             (= cp 0) (= ind 0))
                  (error "FV7.3 containing(%d,%S) bad ops=%S cap=%d"
                         n pair ops cap))
                (setq max-cnt-vr (max max-cnt-vr vr))))))
        ;; 4. djot--edit-expand-offsets: exact n visits, reads & writes.
        (let* ((o-probe (make-vector n 0))
               (o-real (make-vector n 0))
               (me (djot-fv-cost--measure-idx
                    (lambda ()
                      (djot-fv-clone--edit-expand-offsets
                       r-probe o-probe 0 n 0))))
               (ops (cdr me)))
          (djot--edit-expand-offsets r-real o-real 0 n 0)
          (unless (equal o-probe o-real)
            (error "FV7.3 expand-offsets mismatch at n=%d" n))
          (unless (and (= (aref ops 6) n) (= (aref ops 0) n)
                       (= (aref ops 1) n) (= (aref ops 2) n)
                       (= (aref ops 3) 0) (= (aref ops 4) 0)
                       (= (aref ops 7) 0))
            (error "FV7.3 expand-offsets(%d) expected exact n ops, got %S"
                   n ops)))
        ;; 5. djot--edit-localize & djot--edit-overwrite (delta +3, -2, 0).
        (let* ((slot (/ n 3))
               (rule (djot--make-rule 'paragraph 0)))
          (dolist (delta '(3 -2 0))
            (let* ((e-probe (list (djot--make-range 100 105 0 slot rule nil)
                                  (djot--make-range 106 112 0 (1+ slot)
                                                    rule nil)))
                   (e-real (copy-tree e-probe t))
                   (ml (djot-fv-cost--measure-idx
                        (lambda ()
                          (djot-fv-clone--edit-localize r-probe slot e-probe))))
                   (ops-l (cdr ml)))
              (djot--edit-localize r-real slot e-real)
              (unless (equal e-probe e-real)
                (error "FV7.3 localize mismatch at n=%d" n))
              (unless (and (<= (aref ops-l 5) (+ 2 (* 2 cap)))
                           (<= (aref ops-l 0) (* 2 cap))
                           (<= (aref ops-l 2) (+ 4 (* 2 cap)))
                           (= (aref ops-l 3) 4)
                           (= (aref ops-l 4) 0) (= (aref ops-l 7) 0))
                (error "FV7.3 localize(%d) bad ops=%S" n ops-l))
              (let* ((mo (djot-fv-cost--measure-idx
                          (lambda ()
                            (djot-fv-clone--edit-overwrite
                             r-probe slot e-probe delta))))
                     (ops-o (cdr mo)))
                (djot--edit-overwrite r-real slot e-real delta)
                (unless (equal r-probe r-real)
                  (error "FV7.3 overwrite mismatch at n=%d d=%d" n delta))
                (unless (and (<= (aref ops-o 5) (+ 2 (if (zerop delta) 0 cap)))
                             (<= (aref ops-o 0) (+ 2 (if (zerop delta) 0 cap)))
                             (= (aref ops-o 1) 2)
                             (<= (aref ops-o 2) (+ 2 (* 3 cap)))
                             (= (aref ops-o 4) 0) (= (aref ops-o 7) 0))
                  (error "FV7.3 overwrite(%d,%d) bad ops=%S"
                         n delta ops-o))))))
        ;; 6. djot--edit-resize:
        ;; (a) 1 -> 2 split at slot 0 with cdelta=1 (positive & negative delta).
        (let* ((rule (djot--make-rule 'paragraph 0))
               (split-p (list (djot--make-range 1 4 0 0 rule nil)
                              (djot--make-range 5 9 0 1 rule nil)))
               (split-r (copy-tree split-p t))
               (mr (djot-fv-cost--measure-idx
                    (lambda ()
                      (djot-fv-clone--edit-resize
                       r-probe 0 1 split-p 0 nil 1))))
               (rr (djot--edit-resize r-real 0 1 split-r 0 nil 1))
               (ops-r (cdr mr)))
          (unless (equal (car mr) rr)
            (error "FV7.3 resize split mismatch at n=%d" n))
          (unless (and (= (aref ops-r 6) n)
                       (= (aref ops-r 5) (+ n 2))
                       (<= (aref ops-r 0) (* 3 n))
                       (= (aref ops-r 1) (+ n (1+ n)))
                       (= (aref ops-r 4) (1- n))
                       (= (aref ops-r 7) 0))
            (error "FV7.3 resize split(%d) bad ops=%S" n ops-r)))
        ;; (b) Clean-prefix resize at last slot with valid in-range coords,
        ;;     delta=0, cdelta=0: ZERO copies, ZERO field writes, exact `eq'
        ;;     object reuse on every prefix slot 0..n-2!
        (let* ((clean-p (djot-fv-cost--make-ranges n))
               (clean-r (copy-tree clean-p t))
               (base (+ 1 (* 10 (1- n))))
               (rule (djot--make-rule 'paragraph 0))
               (ins-p (list (djot--make-range base (+ base 3) 0 (1- n)
                                              rule nil)
                            (djot--make-range (+ base 4) (+ base 8) 0 n
                                              rule nil)))
               (ins-r (copy-tree ins-p t))
               (mr0 (djot-fv-cost--measure-idx
                     (lambda ()
                       (djot-fv-clone--edit-resize
                        clean-p (1- n) 1 ins-p 0 nil 0))))
               (rr0 (djot--edit-resize clean-r (1- n) 1 ins-r 0 nil 0))
               (res0 (car mr0))
               (ops0 (cdr mr0)))
          (unless (equal res0 rr0)
            (error "FV7.3 clean-prefix resize(%d) diverged from live" n))
          (unless (and (= (aref ops0 3) 0) (= (aref ops0 4) 0)
                       (= (aref ops0 7) 0))
            (error "FV7.3 clean-prefix resize(%d) expected 0 copies/fw, got %S"
                   n ops0))
          (dotimes (i (1- n))
            (unless (eq (aref res0 i) (aref clean-p i))
              (error "FV7.3 clean-prefix resize(%d) failed eq reuse at slot %d"
                     n i))))
        ;; (c) 2 -> 1 join with dirty shifts, negative delta & paths migration.
        (let* ((src-p (djot-fv-cost--make-ranges n))
               (src-r (copy-tree src-p t))
               (paths-p (make-hash-table :test #'eq))
               (paths-r (make-hash-table :test #'eq))
               (rule (djot--make-rule 'paragraph 0))
               (merged-p (list (djot--make-range 11 26 0 1 rule nil)))
               (merged-r (copy-tree merged-p t)))
          (djot--edit-shift src-p 1 -3)
          (djot--edit-shift src-r 1 -3)
          (puthash (aref src-p 0) 'p0 paths-p)
          (puthash (aref src-p (1- n)) 'plast paths-p)
          (puthash (aref src-r 0) 'p0 paths-r)
          (puthash (aref src-r (1- n)) 'plast paths-r)
          (let* ((mj (djot-fv-cost--measure-idx
                      (lambda ()
                        (djot-fv-clone--edit-resize
                         src-p 1 2 merged-p -2 paths-p -1))))
                 (rj (djot--edit-resize src-r 1 2 merged-r -2 paths-r -1))
                 (res-j (car mj))
                 (ops-j (cdr mj)))
            (unless (equal res-j rj)
              (error "FV7.3 resize join(%d) diverged from live" n))
            ;; Slot 0 is clean -> reused eq; last slot copied & migrated.
            (unless (and (eq (aref res-j 0) (aref src-p 0))
                         (eq (gethash (aref res-j 0) paths-p) 'p0)
                         (not (eq (aref res-j (- n 2)) (aref src-p (1- n))))
                         (eq (gethash (aref res-j (- n 2)) paths-p) 'plast)
                         (null (gethash (aref src-p (1- n)) paths-p)))
              (error "FV7.3 resize join(%d) paths/reuse mismatch" n))
            (unless (and (= (aref ops-j 6) n) (<= (aref ops-j 4) (- n 2))
                         (= (aref ops-j 7) 0))
              (error "FV7.3 resize join(%d) bad ops=%S" n ops-j))))
        (push (list n cap max-shift-steps max-shift-fr
                    max-loc-steps max-cnt-vr)
              summary)))
    (nreverse summary)))

;;;; FV7.1 Block-attribute failure cache work and space bounds

(defun djot-fv-cost--measure-attrs (doc)
  "Parse DOC with instrumented cache routines and cross-check live parse."
  (let* ((ops (make-vector 10 0))
         (djot-fv-cost--attr-ops ops)
         (orig-next (symbol-function 'djot--next-attr-line))
         (orig-try (symbol-function 'djot--try-block-attrs-src))
         (orig-match (symbol-function 'djot--match-prefix-on-line))
         (next-calls 0) (try-calls 0)
         (first-fail-empty nil) (table-ever-created nil)
         bs probe-res live-res)
    ;; Live reference parse without any probes.
    (setq live-res (djot--block-parse doc))
    (cl-letf (((symbol-function 'djot--match-prefix-on-line)
               #'djot-fv-clone--match-prefix-on-line)
              ((symbol-function 'djot--next-attr-line)
               (lambda (source state)
                 (when source
                   (cl-incf next-calls)
                   (setq bs (djot--attr-src-bs source)))
                 (djot-fv-clone--next-attr-line source state)))
              ((symbol-function 'djot--try-block-attrs-src)
               (lambda (state fpos line-end cdepth)
                 (setq bs state)
                 (cl-incf try-calls)
                 (let ((had (and (djot--bstate-attr-misses state) t))
                       (res (djot-fv-clone--try-block-attrs-src
                             state fpos line-end cdepth)))
                   (when-let* ((misses (djot--bstate-attr-misses state)))
                     (setq table-ever-created t)
                     (unless had
                       (setq first-fail-empty
                             (zerop (hash-table-count misses)))))
                   res))))
      (setq probe-res (djot--block-parse doc)))
    (ignore orig-next orig-try orig-match)
    (unless (equal (car probe-res) (car live-res))
      (error "FV7.1 instrumented attr parse diverged from live"))
    (let* ((misses (and bs (djot--bstate-attr-misses bs)))
           (keys (if misses (hash-table-count misses) 0))
           (ctx-ids (make-hash-table :test #'eq))
           (nonempty-ctxs 0)
           (per-col (make-hash-table :test #'eql))
           (max-per-col 0))
      (when misses
        (maphash (lambda (k v)
                   (unless (gethash v ctx-ids)
                     (puthash v t ctx-ids)
                     (when (cdr v) (cl-incf nonempty-ctxs)))
                   (let ((c (1+ (gethash (car k) per-col 0))))
                     (puthash (car k) c per-col)
                     (when (> c max-per-col) (setq max-per-col c))))
                 misses))
      (list :len (length doc)
            :lines (cl-count ?\n doc)
            :try-calls try-calls
            :next-calls next-calls
            :prefix-steps (aref ops 0)
            :lookups (aref ops 1)
            :cache-rejects (aref ops 2)
            :fence-rejects (aref ops 3)
            :path-pushes (aref ops 4)
            :max-path (aref ops 5)
            :writes (aref ops 6)
            :writes-new (aref ops 7)
            :writes-same (aref ops 8)
            :writes-diff (aref ops 9)
            :table table-ever-created
            :first-fail-empty first-fail-empty
            :keys keys
            :unique-ctxs (hash-table-count ctx-ids)
            :nonempty-ctxs nonempty-ctxs
            :max-per-col max-per-col))))

(defun djot-fv-cost--check-attrs (n)
  "Check FV7.1 cache bounds, real writes, peaks and staircases at scale N."
  (let ((out nil))
    ;; 1. Lazy allocation: valid multiline attrs never create `attr-misses'.
    (let* ((valid (concat "{.a\n"
                          (apply #'concat (make-list n " .b\n"))
                          " .c}\nbody\n"))
           (mv (djot-fv-cost--measure-attrs valid)))
      (when (or (plist-get mv :table) (/= (plist-get mv :writes) 0))
        (error "FV7.1 valid multiline attrs allocated/wrote: %S" mv)))
    ;; 2. Successful multiline scan AFTER table exists: real max-path > 0,
    ;;    zero writes back to table (covers 16 vs 0 path-peak check).
    (let* ((succ-doc (concat "# P\n {%\n x\n\n# H\n{.a\n"
                             (apply #'concat (make-list 15 " .b\n"))
                             " .c}\nbody\n"))
           (ms (djot-fv-cost--measure-attrs succ-doc)))
      (unless (and (plist-get ms :table)
                   (= (plist-get ms :max-path) 16)
                   (>= (plist-get ms :path-pushes) 16)
                   (= (plist-get ms :writes) 0)
                   (= (plist-get ms :keys) 0))
        (error "FV7.1 success-path peak mismatch: %S" ms))
      (push (list 'success-path-peak (plist-get ms :max-path)
                  (plist-get ms :writes))
            out))
    ;; 3. Exact non-empty prefix sharing & unpolluted prefix loop steps:
    ;;    `> # H\n' + 32 x `>  {%}{%\n' has 90 real prefix steps (not 120!).
    (let* ((q32 (concat "> # H\n" (apply #'concat (make-list 32 ">  {%}{%\n"))))
           (mq (djot-fv-cost--measure-attrs q32)))
      (unless (and (= (plist-get mq :prefix-steps) 90)
                   (> (plist-get mq :cache-rejects) 0)
                   (> (plist-get mq :keys) 2)
                   (> (plist-get mq :nonempty-ctxs) 0)
                   (< (plist-get mq :unique-ctxs) (plist-get mq :keys))
                   (= (plist-get mq :writes-same) 0)
                   (= (plist-get mq :writes) (plist-get mq :keys)))
        (error "FV7.1 quote non-empty prefix check failed: %S" mq))
      (push (list 'quote-shared-32 (plist-get mq :prefix-steps)
                  (plist-get mq :keys) (plist-get mq :unique-ctxs))
            out))
    ;; 4. Threshold widening overwrite check (direct call on one bstate):
    ;;    narrower min-div=3 writes key, wider min-div=4 overwrites with
    ;;    different value (writes-diff > 0, writes-same = 0).
    (let* ((doc (concat ":::: a\n::: b\n{k=\"\n .x\n :::\n y\n"))
           (misses (make-hash-table :test #'equal))
           (c0 (djot--make-cframe :kind 'doc))
           (c1 (djot--make-cframe :kind 'div :extra 4))
           (c2 (djot--make-cframe :kind 'div :extra 3))
           (cstack (vector c0 c1 c2))
           (line1-end (string-search "\n" doc 13))
           (bs (djot--make-bstate
                :src doc :len (length doc) :cstack cstack :cdepth 3
                :next-pos (1+ line1-end) :attr-misses misses))
           (ops (make-vector 10 0))
           (djot-fv-cost--attr-ops ops))
      (cl-letf (((symbol-function 'djot--next-attr-line)
                 #'djot-fv-clone--next-attr-line))
        ;; First scan at cdepth=3 (min-div=3): stops at `:::', writes `.x'.
        (djot-fv-clone--try-block-attrs-src bs 13 line1-end 3)
        ;; Second scan at cdepth=2 (min-div=4): passes `:::', fails at EOF,
        ;; overwrites `.x' with wider min-div=4.
        (setf (djot--bstate-next-pos bs) (1+ line1-end))
        (djot-fv-clone--try-block-attrs-src bs 13 line1-end 2))
      (unless (and (> (aref ops 3) 0)     ; fence-reject on :::
                   (= (aref ops 8) 0)     ; zero same-value rewrites
                   (> (aref ops 9) 0)     ; genuine diff-value overwrite
                   (= (aref ops 6) (+ (aref ops 7) (aref ops 9))))
        (error "FV7.1 widening overwrite check failed: ops=%S" ops))
      (push (list 'widening-overwrite (aref ops 3) (aref ops 7) (aref ops 9))
            out))
    ;; 5. Linear-bounded failure families: heading, quote, narrowing divs,
    ;;    and path-backfill before cache hit.
    (let* ((narrowing (mapconcat (lambda (i)
                                   (concat " " (make-string i ?:)
                                           " a\n # H\n {%}{%\n"))
                                 (number-sequence 14 3 -1) ""))
           (families
            (list
             (cons 'heading
                   (concat "# H\n" (apply #'concat (make-list n " {%}{%\n"))))
             (cons 'quote
                   (concat "> # H\n"
                           (apply #'concat (make-list n ">  {%}{%\n"))))
             (cons 'narrow-div
                   (concat "# P\n {%\n x\n\n" narrowing
                           (apply #'concat (make-list n " {%}{%\n"))))
             (cons 'backfill-hit
                   (concat "# P\n {%\n x\n\n# H\n {k=\"\n"
                           (apply #'concat (make-list n " {%}{%\n"))
                           " \"}{%\n x\n")))))
      (dolist (fam families)
        (let* ((name (car fam))
               (m (djot-fv-cost--measure-attrs (cdr fam)))
               (lines (plist-get m :lines))
               (len (plist-get m :len))
               (keys (plist-get m :keys))
               (writes (plist-get m :writes))
               (wnew (plist-get m :writes-new))
               (wsame (plist-get m :writes-same))
               (wdiff (plist-get m :writes-diff))
               (ctxs (plist-get m :unique-ctxs)))
          (unless (plist-get m :table)
            (error "FV7.1 %S never created attr-misses" name))
          (unless (plist-get m :first-fail-empty)
            (error "FV7.1 %S first failure did not leave empty table: %S"
                   name m))
          (unless (and (> (plist-get m :lookups) 0)
                       (> (plist-get m :cache-rejects) 0))
            (error "FV7.1 %S zero lookups/cache-rejects (degraded): %S" name m))
          ;; Real write accounting catches redundant same-key writes (e.g.
          ;; 15,876 writes leaving 126 final keys).
          (unless (and (= writes (+ wnew wsame wdiff))
                       (= wsame 0)
                       (= wnew keys)
                       (<= writes (+ keys wdiff)))
            (error "FV7.1 %S write mismatch w=%d new=%d same=%d diff=%d keys=%d"
                   name writes wnew wsame wdiff keys))
          (unless (<= (plist-get m :next-calls) (* 3 lines))
            (error "FV7.1 %S next-calls=%d > 3*lines (%d)"
                   name (plist-get m :next-calls) (* 3 lines)))
          (unless (<= keys (* 3 len))
            (error "FV7.1 %S keys=%d > 3*N (%d)" name keys (* 3 len)))
          (unless (<= (plist-get m :max-per-col) 3)
            (error "FV7.1 %S >3 states at one offset: %S" name m))
          (unless (and (> keys 2) (< ctxs keys))
            (error "FV7.1 %S contexts not shared: keys=%d unique-ctxs=%d"
                   name keys ctxs))
          (when (eq name 'quote)
            (unless (> (plist-get m :nonempty-ctxs) 0)
              (error "FV7.1 quote did not share non-empty physical prefix")))
          (unless (<= (plist-get m :max-path) lines)
            (error "FV7.1 %S max-path %d > lines %d"
                   name (plist-get m :max-path) lines))
          (push (list name keys writes (plist-get m :cache-rejects)
                      (plist-get m :prefix-steps) (plist-get m :max-path))
                out))))
    ;; 6. Both staircase controls:
    ;; (a) Early-reject staircase (cont repeats `- > '): exact 2 steps.
    (let* ((early (lambda (d)
                    (let ((pre (apply #'concat (make-list d "- > "))))
                      (concat pre "{k=\"x\n" pre " {%}{%\n" pre " {%}{%\n"))))
           (e8 (djot-fv-cost--measure-attrs (funcall early 8)))
           (e16 (djot-fv-cost--measure-attrs (funcall early 16))))
      (unless (and (= (plist-get e8 :prefix-steps) 2)
                   (= (plist-get e16 :prefix-steps) 2)
                   (not (plist-get e8 :table))
                   (not (plist-get e16 :table)))
        (error "FV7.1 early-reject staircase expected 2/2 steps, got %S / %S"
               e8 e16))
      (push (list 'stair-early-reject
                  (plist-get e8 :prefix-steps) (plist-get e16 :prefix-steps))
            out))
    ;; (b) Full-continuation staircase (head `- > ', cont `  > '):
    ;;     varies depth (8 vs 16 -> exact 32 vs 64 steps) and line count
    ;;     (2 vs 6 continuations at depth 8 -> linear in lines * depth).
    (let* ((full-stair
            (lambda (d cont-lines)
              (let ((head (apply #'concat (make-list d "- > ")))
                    (cont (apply #'concat (make-list d "  > "))))
                (concat head "{k=\"x\n"
                        (apply #'concat
                               (make-list cont-lines
                                          (concat cont " {%}{%\n")))))))
           (f8-2 (djot-fv-cost--measure-attrs (funcall full-stair 8 2)))
           (f16-2 (djot-fv-cost--measure-attrs (funcall full-stair 16 2)))
           (f8-6 (djot-fv-cost--measure-attrs (funcall full-stair 8 6))))
      (unless (and (= (plist-get f8-2 :prefix-steps) 32)
                   (= (plist-get f16-2 :prefix-steps) 64)
                   (> (plist-get f8-6 :prefix-steps)
                      (* 2 (plist-get f8-2 :prefix-steps))))
        (error "FV7.1 full staircase mismatch: 8x2=%S 16x2=%S 8x6=%S"
               f8-2 f16-2 f8-6))
      (push (list 'stair-full
                  (list 'd8-l2 (plist-get f8-2 :prefix-steps)
                        (plist-get f8-2 :len))
                  (list 'd16-l2 (plist-get f16-2 :prefix-steps)
                        (plist-get f16-2 :len))
                  (list 'd8-l6 (plist-get f8-6 :prefix-steps)
                        (plist-get f8-6 :len)))
            out))
    (nreverse out)))

;;;; FV7.2 Inline cursor, pairing stack, search distance & negative caches

(defun djot-fv-cost--run-pairs-probed (str)
  "Run instrumented `djot--inline-pairs' on STR and cross-check live output."
  (let* ((ops (make-vector 16 0))
         (djot-fv-cost--inl-ops ops)
         (live (djot--inline-pairs str 0 (length str)))
         (probed (djot-fv-clone--inline-pairs str 0 (length str))))
    (unless (= (hash-table-count live) (hash-table-count probed))
      (error "FV7.2 probed pairs count diverged on len=%d" (length str)))
    (maphash (lambda (k v)
               (unless (equal v (gethash k probed 'missing))
                 (error "FV7.2 probed pairs value diverged at %S" k)))
             live)
    (cons probed ops)))

(defun djot-fv-cost--check-inline (n)
  "Check FV7.2 inline cursor, stack, real search distance & caches at N."
  (let ((native-comp-enable-subr-trampolines nil)
        (ctx (cdr (djot--block-parse "")))
        (orig-match (symbol-function 'string-match))
        (orig-search (symbol-function 'string-search))
        (orig-pairs (symbol-function 'djot--inline-pairs))
        (orig-delim (symbol-function 'djot--pair-delimiter))
        (orig-ltxt (symbol-function 'djot--label-text))
        (orig-norm (symbol-function 'djot--normalize-ref))
        (report nil))
    ;; 1. Lazy pair indexing: simple inline inputs build ZERO pair tables.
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
    ;; 3. Direct internal pairing-stack work: pushes, pops, parent-chain reads,
    ;;    demotions, reattaches & unmatched run collapsing.
    (let* ((quotes (apply #'concat (make-list n " \"a b's")))
           (unmatched-run (concat "a" (make-string n ?*) "b"))
           (staggered (apply #'concat (make-list (/ n 2) "****a**b** ")))
           (demoted (apply #'concat (make-list (/ n 2) "[[*[]]*](u) ")))
           (cross-stack (concat (apply #'concat (make-list n "_a "))
                                "*x*")))
      ;; Mixed quotes: linear pushes/pops, exact parent-read accounting.
      (let* ((res (djot-fv-cost--run-pairs-probed quotes))
             (pairs (car res)) (ops (cdr res))
             (pushes (aref ops 0)) (pcalls (aref ops 1))
             (pops (aref ops 2)) (preads (aref ops 3)))
        (unless (and (> pushes 0) (<= pushes (* 2 n))
                     (<= pops pushes) (= preads (+ pops pcalls))
                     (<= (hash-table-count pairs) (* 2 n)))
          (error "FV7.2 mixed-quotes ops=%S pairs=%d"
                 ops (hash-table-count pairs)))
        (push (list 'mixed-quotes pushes pops preads) report))
      ;; Unmatched run of N asterisks: collapsed into ONE opener push!
      (let* ((dcalls 0)
             (res (cl-letf (((symbol-function 'djot--pair-delimiter)
                             (lambda (&rest args)
                               (cl-incf dcalls) (apply orig-delim args))))
                    (djot--inline-pairs unmatched-run 0
                                        (length unmatched-run))))
             (pr (djot-fv-cost--run-pairs-probed unmatched-run))
             (ops (cdr pr)))
        (unless (and (= dcalls 1) (= (aref ops 0) 1)
                     (zerop (hash-table-count res)))
          (error "FV7.2 unmatched run dcalls=%d pushes=%d pairs=%d"
                 dcalls (aref ops 0) (hash-table-count res)))
        (push (list 'unmatched-run dcalls (aref ops 0)) report))
      ;; Staggered partial closes: real reattaches > 0, exact parent reads.
      (let* ((pr (djot-fv-cost--run-pairs-probed staggered))
             (ops (cdr pr))
             (pushes (aref ops 0)) (pcalls (aref ops 1))
             (pops (aref ops 2)) (preads (aref ops 3))
             (reatt (aref ops 5)))
        (unless (and (> reatt 0) (> pops 0) (<= pushes (* 2 n))
                     (= preads (+ pops pcalls)))
          (error "FV7.2 staggered ops=%S" ops))
        (push (list 'staggered pushes pops reatt preads) report))
      ;; Demoted bracket chain: real demotes > 0, linear pushes/pops/parents.
      (let* ((pr (djot-fv-cost--run-pairs-probed demoted))
             (pairs (car pr)) (ops (cdr pr))
             (pushes (aref ops 0)) (pcalls (aref ops 1))
             (pops (aref ops 2)) (preads (aref ops 3))
             (demotes (aref ops 4)))
        (unless (and (> demotes 0) (> pops 0) (<= pushes (* 4 n))
                     (= preads (+ pops pcalls))
                     (<= (hash-table-count pairs) (* 3 n)))
          (error "FV7.2 demoted ops=%S pairs=%d" ops (hash-table-count pairs)))
        (push (list 'demoted pushes pops demotes preads) report))
      ;; Deep open stack + inner close: catches extra full parent-chain walk!
      (let* ((pr (djot-fv-cost--run-pairs-probed cross-stack))
             (ops (cdr pr))
             (pcalls (aref ops 1)) (pops (aref ops 2)) (preads (aref ops 3)))
        (unless (and (= pcalls 1) (= pops 1) (= preads 2))
          (error "FV7.2 deep-stack expected pops=1 preads=2, got %S" ops))
        (push (list 'deep-close pcalls pops preads) report)))
    ;; 4. Real destination scan distance (actual string-match-p positions,
    ;;    NOT end-start parameter span).
    (let* ((dest-doc (concat (apply #'concat (make-list n "[")) "x"
                             (apply #'concat (make-list n "]((a))"))))
           (pr (djot-fv-cost--run-pairs-probed dest-doc))
           (ops (cdr pr))
           (dsearches (aref ops 6))
           (dchars (aref ops 7)))
      (unless (and (>= dsearches n) (<= dchars (* 2 (length dest-doc))))
        (error "FV7.2 dest real scan searches=%d chars=%d len=%d"
               dsearches dchars (length dest-doc)))
      (push (list 'destinations dsearches dchars (length dest-doc)) report))
    ;; 5. Real backtick scan distance with BOTH genuine hits AND genuine misses!
    (let* ((ops (make-vector 16 0))
           (djot-fv-cost--inl-ops ops)
           (closed-doc (apply #'concat
                              (mapcar (lambda (i)
                                        (let ((tks (make-string
                                                    (1+ (mod i 3)) ?`)))
                                          (concat tks "x" tks " ")))
                                      (number-sequence 1 n))))
           (unclosed-docs
            (mapcar (lambda (i)
                      (concat (make-string (1+ (mod i 3)) ?`)
                              "unclosed-text-" (number-to-string i)))
                    (number-sequence 1 (min n 16)))))
      (cl-letf (((symbol-function 'djot--find-matching-backticks)
                 #'djot-fv-clone--find-matching-backticks))
        (djot--push-inlines closed-doc ctx nil)
        (dolist (ud unclosed-docs)
          (djot--push-inlines ud ctx nil)))
      (let ((calls (aref ops 8)) (hits (aref ops 9))
            (misses (aref ops 10)) (chars (aref ops 11))
            (total-len (+ (length closed-doc)
                          (cl-reduce #'+ unclosed-docs :key #'length))))
        (unless (and (> calls 0) (>= hits n) (= misses (length unclosed-docs))
                     (<= chars (* 3 total-len)))
          (error "FV7.2 backticks calls=%d hits=%d misses=%d chars=%d len=%d"
                 calls hits misses chars total-len))
        (push (list 'backticks calls hits misses chars) report)))
    ;; 6. Both `]' and `}' missing-closer negative caches: <= 2 full scans each.
    (let* ((miss-rb (concat "p " (apply #'concat (make-list n "[")) "x"))
           (miss-rc (concat "p " (apply #'concat (make-list n "*a*{k=v ")) "x"))
           (rb-searches 0) (rc-searches 0))
      (cl-letf (((symbol-function 'string-search)
                 (lambda (needle hay &optional start)
                   (when (and (eq hay miss-rb) (equal needle "]"))
                     (cl-incf rb-searches))
                   (when (and (eq hay miss-rc) (equal needle "}"))
                     (cl-incf rc-searches))
                   (funcall orig-search needle hay start))))
        (djot--push-inlines miss-rb ctx nil)
        (djot--push-inlines miss-rc ctx nil))
      (unless (and (<= 1 rb-searches 2) (<= 1 rc-searches 2))
        (error "FV7.2 negative caches ]=%d }=%d" rb-searches rc-searches))
      (push (list 'neg-caches rb-searches rc-searches) report))
    ;; 7. Implicit nested references (linear) vs explicit quadratic regimes.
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

;;;; FV7.4 Footnotes, Pull batching, HTML flushes, images & shared events

(defun djot-fv-cost--collect-identities (obj)
  "Collect all cons cells and string objects reachable from OBJ in order."
  (let (cells strs)
    (cl-labels ((walk (x)
                  (cond
                   ((consp x)
                    (push x cells)
                    (walk (car x))
                    (walk (cdr x)))
                   ((stringp x) (push x strs))
                   ((vectorp x)
                    (dotimes (i (length x)) (walk (aref x i)))))))
      (walk obj))
    (cons (nreverse cells) (nreverse strs))))

(defun djot-fv-cost--check-stream (n)
  "Check FV7.4 footnote visits, Pull batching, images, flushes & reuse at N."
  (let ((report nil))
    ;; 1. Nested footnote merges: separate table visits, maphash entries,
    ;;    actual puthash transfers, and observer callbacks (all exact F - 1).
    (let* ((doc (concat "[^" (number-to-string n) "]\n\n"
                        (mapconcat (lambda (i) (format "[^%d]: " i))
                                   (number-sequence 1 n) "")
                        "leaf"))
           (ops (make-vector 7 0))
           (djot-fv-cost--stream-ops ops)
           (obs-moves 0)
           (obs (djot--make-observer
                 nil nil (lambda (_table _key source _pos)
                           (when (hash-table-p source)
                             (cl-incf obs-moves)))))
           (live-ctx (cdr (djot--block-parse doc)))
           probe-ctx)
      (cl-letf (((symbol-function 'djot--pass1-merge-notes)
                 #'djot-fv-clone--pass1-merge-notes))
        (setq probe-ctx (cdr (djot--block-parse doc obs))))
      (unless (and (= (hash-table-count (djot--ctx-footnotes probe-ctx)) n)
                   (= (hash-table-count (djot--ctx-footnotes live-ctx)) n)
                   (= (aref ops 0) (1- n))   ; table visits
                   (= (aref ops 1) (1- n))   ; maphash entry visits
                   (= (aref ops 2) (1- n))   ; puthash transfers
                   (= (aref ops 3) (1- n))   ; djot--obs-def calls
                   (= obs-moves (1- n)))     ; observer callbacks
        (error "FV7.4 nested-notes(%d) ops=%S obs=%d expected=%d"
               n ops obs-moves (1- n)))
      (push (list 'note-merge n (aref ops 0) (aref ops 1)
                  (aref ops 2) obs-moves)
            report))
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
      (unless (and (= rec-calls 2)
                   (string-search "id=\"fn1\"" html)
                   (string-search "id=\"fn2\"" html)
                   (not (string-search "id=\"fn3\"" html)))
        (error "FV7.4 cyclic/repeated notes rec-calls=%d" rec-calls))
      (push (list 'note-queue-calls n rec-calls) report))
    ;; 3. Pull batching: independent paragraphs bounded vs enclosing div.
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
    ;; 4. HTML flush threshold + multi-depth nested image single-pass cursor
    ;;    consumption (catches per-child `(length cursor)' O(d^2) walks).
    (let* ((orig-link (symbol-function 'djot--push-link-open))
           (limit djot--html-flush-threshold)
           (doc (concat (make-string (* 3 (1- limit)) ?.) "[L](u)\n\n"
                        (make-string (* 3 (- limit 5)) ?.) "[L](u)\n\n"))
           (flushes 0)
           (depths (if (>= n 256) '(4 16 48) '(4 16)))
           (img-rep nil))
      (cl-letf (((symbol-function 'djot--push-link-open)
                 (lambda (meta out)
                   (unless out (cl-incf flushes))
                   (funcall orig-link meta out))))
        (djot-render-html doc))
      (unless (= flushes 2)
        (error "FV7.4 expected 2 HTML flushes, got %d" flushes))
      (dolist (d depths)
        (let* ((img-doc (concat (apply #'concat (make-list d "![a "))
                                "leaf" (apply #'concat (make-list d "](u)"))))
               (live-html (djot-render-html img-doc))
               (ops (make-vector 7 0))
               (djot-fv-cost--stream-ops ops)
               probe-html)
          (cl-letf (((symbol-function 'djot--push-image)
                     #'djot-fv-clone--push-image))
            (setq probe-html (djot-render-html img-doc)))
          (unless (and (equal probe-html live-html)
                       (string-search "leaf" probe-html)
                       (= (aref ops 4) 1)           ; single outer image call
                       (= (aref ops 5) (1- (* 3 d))) ; exact 3d-1 child events
                       (= (aref ops 6) 0))          ; zero extra cursor walks
            (error "FV7.4 nested image(d=%d) ops=%S" d ops))
          (push (list d (aref ops 4) (aref ops 5) (aref ops 6)) img-rep)))
      (push (list 'html-flush-img flushes (nreverse img-rep)) report))
    ;; 5. Shared event reuse: zero reparses + deep cons & string `eq'.
    (let* ((doc (concat "# H\n\n"
                        (apply #'concat (make-list 16 "a *b* [l](u).\n\n"))))
           (events (djot-parse doc))
           (print-level nil) (print-length nil)
           (snap (prin1-to-string events))
           (ids-before (djot-fv-cost--collect-identities events))
           (orig-parse (symbol-function 'djot--block-parse))
           (reparses 0) h1 h2 page)
      (cl-letf (((symbol-function 'djot--block-parse)
                 (lambda (&rest args)
                   (cl-incf reparses) (apply orig-parse args))))
        (setq h1 (djot-events-to-html events)
              h2 (djot-events-to-html events)
              page (djot-export-html events '(:preamble nil :postamble nil))))
      (let ((ids-after (djot-fv-cost--collect-identities events)))
        (unless (and (zerop reparses)
                     (equal h1 h2)
                     (string-search h1 page)
                     (equal (prin1-to-string events) snap)
                     (= (length (car ids-before)) (length (car ids-after)))
                     (= (length (cdr ids-before)) (length (cdr ids-after)))
                     (cl-every #'eq (car ids-before) (car ids-after))
                     (cl-every #'eq (cdr ids-before) (cdr ids-after)))
          (error "FV7.4 shared event identity/immutability failed")))
      (push (list 'event-reuse reparses (length (car ids-before))
                  (length (cdr ids-before)))
            report))
    (nreverse report)))

;;;; FV7.5 Real inline & container stack peaks, index footprint & allocation

(defun djot-fv-cost--check-depth-and-space (depth)
  "Verify bounded recursion, real stack peaks at DEPTH and index slots."
  (let ((report nil)
        (ctx (cdr (djot--block-parse ""))))
    ;; 1. Direct physical inline frame peak vs logical nesting & event count:
    ;; (a) Braced nesting `{*...*}': physical peak == logical depth == DEPTH.
    (let* ((doc (concat (apply #'concat (make-list depth "{*")) "x"
                        (apply #'concat (make-list depth "*}"))))
           (ops (make-vector 16 0))
           (djot-fv-cost--inl-ops ops)
           (max-lisp-eval-depth 400)
           (live (djot--push-inlines doc ctx nil))
           (probed (djot-fv-clone--push-inlines doc ctx nil)))
      (unless (equal probed live)
        (error "FV7.5 probed push-inlines diverged at depth=%d" depth))
      (let ((strongs (cl-count '(start strong nil) probed :test #'equal))
            (fpush (aref ops 12)) (fpop (aref ops 13))
            (fpeak (aref ops 14)) (ffinal (aref ops 15)))
        (unless (and (= strongs depth) (= fpush depth) (= fpop depth)
                     (= fpeak depth) (= ffinal 0))
          (error "FV7.5 inline braced(d=%d) strongs=%d ops=%S"
                 depth strongs ops))
        (push (list 'inline-braced depth (length probed) strongs fpeak ffinal)
              report)))
    ;; (b) Run nesting `***...x...***': logical depth=16, physical frame peak=1!
    (let* ((k 16)
           (doc (concat (make-string k ?*) "x" (make-string k ?*)))
           (ops (make-vector 16 0))
           (djot-fv-cost--inl-ops ops)
           (live (djot--push-inlines doc ctx nil))
           (probed (djot-fv-clone--push-inlines doc ctx nil))
           (strongs (cl-count '(start strong nil) probed :test #'equal)))
      (unless (and (equal probed live)
                   (= strongs k)
                   (= (aref ops 12) 1) (= (aref ops 13) 1)
                   (= (aref ops 14) 1) (= (aref ops 15) 0))
        (error "FV7.5 inline run(k=%d) strongs=%d ops=%S" k strongs ops))
      (push (list 'inline-run k (length probed) strongs (aref ops 14)
                  (aref ops 15))
            report))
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
      (unless (and (= peak (1+ depth)) (eq final-depth 1))
        (error "FV7.5 unexpected cstack peak=%d final=%S for depth=%d"
               peak final-depth depth))
      (push (list 'cstack-peak depth peak final-depth) report))
    ;; 3. Fixed incremental index slot layout: 6 per range, 5 per block
    ;;    (total 7R + 6B vector slots including both outer vectors; excludes
    ;;    variable payloads: rules, events, chunks, paths, optional items).
    (with-temp-buffer
      (dotimes (i 16)
        (insert (format "Para %d.\n\n" i)))
      (djot-incremental-mode 1)
      (djot-buffer-events)
      (let* ((cache djot--edit-cache)
             (rvec (djot--cache-index cache))
             (bvec (djot--cache-blocks cache))
             (rlen (length (aref rvec 0)))
             (blen (length (aref bvec 0)))
             (total-slots (+ (length rvec) (* (length rvec) rlen)
                             (length bvec) (* (length bvec) blen))))
        (unless (and (= (length rvec) 16) (= (length bvec) 16)
                     (= rlen 6) (= blen 5)
                     (= total-slots (+ (* 7 16) (* 6 16))))
          (error "FV7.5 unexpected index layout r=%d/%d b=%d/%d"
                 (length rvec) rlen (length bvec) blen))
        (push (list 'index-fixed-slots (length rvec) rlen
                    (length bvec) blen total-slots)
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
  "Verify FV7.1 real prefix loops, writes, peaks, sharing and staircases."
  (should (djot-fv-cost--check-attrs 32)))

(ert-deftest djot-fv-cost-inline-work ()
  "Verify FV7.2 real stack ops, search distances, misses and negative caches."
  (should (djot-fv-cost--check-inline 32)))

(ert-deftest djot-fv-cost-index-ops ()
  "Verify FV7.3 real reads/writes/copies/steps across deltas and reuse."
  (should (djot-fv-cost--check-index-ops '(16 64 256))))

(ert-deftest djot-fv-cost-stream-and-html ()
  "Verify FV7.4 footnote visits, image cursor passes, flushes and reuse."
  (should (djot-fv-cost--check-stream 64)))

(ert-deftest djot-fv-cost-depth-and-space ()
  "Verify FV7.5 real inline/container stack peaks and fixed index slots."
  (should (djot-fv-cost--check-depth-and-space 128)))

(defun djot-fv-cost-check-full ()
  "Run extended FV7 suite, ordinary-doc controls and allocation check."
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
    (princ (format "FV7.1 attrs(128)=%S\n" attrs))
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
