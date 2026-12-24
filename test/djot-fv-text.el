;;; djot-fv-text.el --- Check multibyte text & maps -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV3 checks for character slicing, line joining, reference label
;; normalization, logical-to-raw slice maps and table cell mappings.
;; Each helper is checked against an independent specification over
;; unibyte, explicit multibyte ASCII, raw eight-bit, CJK, combining,
;; non-BMP, ZWJ and CRLF inputs.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-fv)

;;;; Independent specifications

(defun djot-fv--text-build (chars multibyte)
  "Construct a string from codepoint list CHARS with MULTIBYTE representation."
  (if multibyte
      (concat (make-string 0 0 t) (vconcat chars))
    (apply #'unibyte-string chars)))

(defun djot-fv--text-same-p (got want)
  "Return non-nil if strings GOT and WANT match in chars, bytes and coding."
  (and (stringp got)
       (stringp want)
       (equal (append got nil) (append want nil))
       (= (string-bytes got) (string-bytes want))
       (eq (multibyte-string-p got) (multibyte-string-p want))))

(defun djot-fv--text-assert-same (tag input got want)
  "Signal an error when GOT differs from WANT for TAG on INPUT."
  (unless (djot-fv--text-same-p got want)
    (djot-fv-fail
     "FV3 %s input=%S want=(%S bytes=%d mb=%S) got=(%S bytes=%d mb=%S)"
     tag input want (string-bytes want) (multibyte-string-p want)
     got (string-bytes got) (multibyte-string-p got))))

(defun djot-fv--text-words (alphabet limit visit)
  "Call VISIT on every list of up to LIMIT elements drawn from ALPHABET."
  (cl-labels ((walk (acc n)
                (funcall visit acc)
                (when (> n 0)
                  (dolist (item alphabet)
                    (walk (cons item acc) (1- n))))))
    (walk nil limit)))

(defun djot-fv--text-join-model (text fold)
  "Model line joining for TEXT as lists, using FOLD for quoted values."
  (let ((mb (multibyte-string-p text))
        (chars (append text nil))
        out ws saw-nl)
    (if (not fold)
        (dolist (ch chars)
          (unless (memq ch '(?\r ?\n))
            (push ch out)))
      (dolist (ch chars)
        (cond
         ((memq ch '(?\s ?\t))
          (unless saw-nl (push ch ws)))
         ((= ch ?\n)
          (setq ws nil saw-nl t))
         (t
          (if saw-nl
              (progn (push ?\s out) (setq saw-nl nil))
            (dolist (w (nreverse ws)) (push w out))
            (setq ws nil))
          (push ch out))))
      (if saw-nl
          (push ?\s out)
        (dolist (w (nreverse ws)) (push w out))))
    (djot-fv--text-build (nreverse out) mb)))

(defun djot-fv--text-ref-model (text)
  "Independent ASCII whitespace trim-and-collapse specification on TEXT."
  (let* ((mb (multibyte-string-p text))
         (ws '(?\s ?\t ?\n ?\r))
         (chars (append text nil))
         out in-ws)
    (while (and chars (memq (car chars) ws))
      (pop chars))
    (setq chars (nreverse chars))
    (while (and chars (memq (car chars) ws))
      (pop chars))
    (setq chars (nreverse chars))
    (dolist (ch chars)
      (if (memq ch ws)
          (setq in-ws t)
        (when in-ws
          (push ?\s out)
          (setq in-ws nil))
        (push ch out)))
    (djot-fv--text-build (nreverse out) mb)))

(defun djot-fv--text-smap-valid-p (smap)
  "Return non-nil if SMAP satisfies the slice-map structural preconditions."
  (cond
   ((integerp smap) (>= smap 0))
   ((and (vectorp smap) (> (length smap) 0))
    (let ((n (length smap)) (ok t))
      (unless (= 0 (djot--sseg-lbeg (aref smap 0)))
        (setq ok nil))
      (dotimes (i n)
        (let* ((seg (aref smap i))
               (lb (djot--sseg-lbeg seg))
               (le (djot--sseg-lend seg))
               (rb (djot--sseg-rbeg seg)))
          (unless (and (<= lb le) (>= rb 0))
            (setq ok nil))
          (when (< (1+ i) n)
            (let* ((next (aref smap (1+ i)))
                   (nlb (djot--sseg-lbeg next))
                   (nrb (djot--sseg-rbeg next))
                   (gap (- nlb le)))
              (unless (and (or (= gap 0) (= gap 1))
                           (<= (+ rb (- le lb)) nrb))
                (setq ok nil))))))
      ok))
   (t nil)))

(defun djot-fv--text-smap-model (smap pos &optional end-p)
  "Independent linear lookup for POS in SMAP with optional END-P."
  (cond
   ((integerp smap) (+ smap pos))
   ((vectorp smap)
    (let* ((n (length smap))
           (chosen
            (if end-p
                ;; First segment with lend >= pos, else last segment.
                (let ((i 0) found)
                  (while (and (< i n) (not found))
                    (when (>= (djot--sseg-lend (aref smap i)) pos)
                      (setq found i))
                    (setq i (1+ i)))
                  (or found (1- n)))
              ;; Last segment with lbeg <= pos, else first segment.
              (let ((i (1- n)) found)
                (while (and (>= i 0) (not found))
                  (when (<= (djot--sseg-lbeg (aref smap i)) pos)
                    (setq found i))
                  (setq i (1- i)))
                (or found 0))))
           (seg (aref smap chosen))
           (lb (djot--sseg-lbeg seg))
           (le (djot--sseg-lend seg))
           (rb (djot--sseg-rbeg seg)))
      (+ rb (max 0 (min (- pos lb) (- le lb))))))))

(defun djot-fv--text-smap-end-model (smap text end)
  "Independent specification for `djot--slice-map-end' on SMAP, TEXT, END."
  (let ((ws '(?\s ?\t ?\n ?\r))
        (pos end))
    (while (and (> pos 0) (memq (aref text (1- pos)) ws))
      (setq pos (1- pos)))
    (and smap (> pos 0)
         (1+ (djot-fv--text-smap-model smap (1- pos) nil)))))

;;;; Character slicing checks

(defconst djot-fv--text-unibyte-alphabet
  '(?a ?\s 240 ?\r ?\n)
  "Unibyte byte alphabet covering ASCII, whitespace, raw 0xF0 and line ends.")

(defconst djot-fv--text-multibyte-alphabet
  (list "a" "\u4e2d" "\u0301" "\U0001f600" "\u200d" (string #x3ffff0) "\r" "\n")
  "Multibyte pieces covering ASCII, CJK, combining, non-BMP, ZWJ, raw8.")

(defconst djot-fv--text-slice-directed
  (list ""
        "abc"
        (make-string 0 0 t)
        (string-to-multibyte "abc")
        (unibyte-string 128 240 255)
        (unibyte-string ?a 240 ?\r ?\n ?b 128)
        (string #x3ffff0)
        (concat (string #x3fff80) (string #x3ffff0) (string #x3fffff))
        (concat "a" (string #x3ffff0) "b")
        (concat "e\u0301\u4e2d\u6587\U0001f600\U0001f469\u200d\U0001f680")
        (concat "a\r\n\u4e2d\\\n\u6587\\\r\n" (string #x3ffff0))
        (concat "\u00a0\u3000\f\v\t \r\n" (string #x3ffff0)))
  "Directed inputs spanning all valid Emacs string representations.")

(defun djot-fv--text-check-one-slice (s counts)
  "Check `djot--text-chars' and `djot--chars-slice' on every subinterval of S.
Update COUNTS vector [STRINGS INTERVALS FAST-STR SLOW-VEC WHOLE-REUSE]."
  (let* ((n (length s))
         (single (= n (string-bytes s)))
         (chars (djot--text-chars s)))
    (aset counts 0 (1+ (aref counts 0)))
    (if single
        (progn
          (unless (and (stringp chars) (eq chars s))
            (djot-fv-fail
             "FV3 text-chars expected eq string for %S, got %S" s chars))
          (aset counts 2 (1+ (aref counts 2))))
      (unless (and (vectorp chars) (= (length chars) n))
        (djot-fv-fail
         "FV3 text-chars expected vector len %d for %S, got %S"
         n s chars))
      (aset counts 3 (1+ (aref counts 3))))
    (dotimes (i n)
      (unless (= (aref chars i) (aref s i))
        (djot-fv-fail "FV3 text-chars mismatch at %d in %S" i s)))
    (dotimes (beg (1+ n))
      (dotimes (span (1+ (- n beg)))
        (let* ((end (+ beg span))
               (want (substring s beg end))
               (got0 (djot--chars-slice chars beg end))
               (got1 (djot--chars-slice chars beg end s)))
          (aset counts 1 (1+ (aref counts 1)))
          (djot-fv--text-assert-same 'chars-slice-no-whole
                                     (list s beg end) got0 want)
          (djot-fv--text-assert-same 'chars-slice-whole
                                     (list s beg end) got1 want)
          (when (and (zerop beg) (= end n))
            (unless (eq got1 s)
              (djot-fv-fail
               "FV3 chars-slice did not reuse whole string for %S" s))
            (aset counts 4 (1+ (aref counts 4)))))))))

(defun djot-fv--text-check-slices (uni-limit mb-limit)
  "Exhaustively check slicing up to UNI-LIMIT unibyte and MB-LIMIT multibyte."
  (let ((counts (vector 0 0 0 0 0)))
    (dolist (s djot-fv--text-slice-directed)
      (djot-fv--text-check-one-slice s counts))
    (djot-fv--text-words
     djot-fv--text-unibyte-alphabet uni-limit
     (lambda (bytes)
       (let ((s (apply #'unibyte-string bytes)))
         (when (multibyte-string-p s)
           (error "FV3 generator corrupted unibyte input %S" bytes))
         (djot-fv--text-check-one-slice s counts))))
    (djot-fv--text-words
     djot-fv--text-multibyte-alphabet mb-limit
     (lambda (pieces)
       (djot-fv--text-check-one-slice (apply #'concat pieces) counts)))
    ;; Explicitly verify raw8 vs unibyte stay distinct after slicing.
    (let* ((u (unibyte-string 240))
           (r (string #x3ffff0))
           (su (djot--chars-slice (djot--text-chars u) 0 1))
           (sr (djot--chars-slice (djot--text-chars r) 0 1)))
      (unless (and (not (multibyte-string-p su)) (multibyte-string-p sr)
                   (= (aref su 0) 240) (= (aref sr 0) #x3ffff0)
                   (= (string-bytes su) 1) (= (string-bytes sr) 2))
        (djot-fv-fail
         "FV3 raw8/unibyte representation collapsed: %S vs %S" su sr)))
    (unless (and (> (aref counts 2) 0) (> (aref counts 3) 0)
                 (> (aref counts 4) 0))
      (error "FV3 slice paths not all exercised: %S" counts))
    (append counts nil)))

;;;; Line joining checks

(defun djot-fv--text-check-one-join (s counts)
  "Compare `djot--join-lines' with its independent model on S.
COUNTS is [TESTS UNCHANGED-REUSE CHANGED-RAW FOLD-CHANGED]."
  (dolist (fold '(nil t))
    (let ((want (djot-fv--text-join-model s fold))
          (got (djot--join-lines s fold)))
      (aset counts 0 (1+ (aref counts 0)))
      (djot-fv--text-assert-same (if fold 'join-fold 'join-raw) s got want)
      (cond
       ((and (not fold) (not (string-match-p "[\r\n]" s)))
        (unless (eq got s)
          (djot-fv-fail "FV3 join-lines copied unchanged raw input %S" s))
        (aset counts 1 (1+ (aref counts 1))))
       ((and fold (not (string-search "\n" s)))
        (unless (eq got s)
          (djot-fv-fail "FV3 join-lines copied unchanged fold input %S" s))
        (aset counts 1 (1+ (aref counts 1))))
       ((not fold) (aset counts 2 (1+ (aref counts 2))))
       (t (aset counts 3 (1+ (aref counts 3))))))))

(defun djot-fv--text-check-joins (limit)
  "Check `djot--join-lines' across unibyte and multibyte words up to LIMIT."
  (let ((counts (vector 0 0 0 0))
        (uni '(?\s ?\t ?\r ?\n ?a 240))
        (mb (list " " "\t" "\r" "\n" "\u4e2d" (string #x3ffff0))))
    (dolist (s (append djot-fv--text-slice-directed
                       (list " \t\n \t" "a \t\n\tb \t\n" "a \t\r\n b"
                             "\n\r\n" "a   b" "a\t\tb"
                             (string-to-multibyte "a \t\n b")
                             (string-to-multibyte "\n")
                             (string-to-multibyte " \t\n \t")
                             (string-to-multibyte " ")
                             (concat "\u4e2d \t\n  \u6587\r\n\U0001f600")
                             (concat (string #x3ffff0) " \t\n \n"
                                     (string #x3ffff0))
                             (unibyte-string 240 ?\s ?\t ?\n ?\t 240))))
      (djot-fv--text-check-one-join s counts))
    (djot-fv--text-words
     uni limit
     (lambda (bytes)
       (let ((s (apply #'unibyte-string bytes)))
         (when (multibyte-string-p s)
           (error "FV3 join generator corrupted unibyte %S" bytes))
         (djot-fv--text-check-one-join s counts))))
    (djot-fv--text-words
     mb limit
     (lambda (pieces)
       (djot-fv--text-check-one-join (apply #'concat pieces) counts)))
    (unless (and (> (aref counts 1) 0) (> (aref counts 2) 0)
                 (> (aref counts 3) 0))
      (error "FV3 join paths not all exercised: %S" counts))
    (append counts nil)))

;;;; Reference normalization checks

(defconst djot-fv--text-parser
  (expand-file-name "../djot.el"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Parser source used for a fresh, test-only reference path probe.")

(defun djot-fv--text-ref-probe (counts)
  "Return a source probe counting bounded reference decisions in COUNTS.
Use only on calls without RAW.  KEY is set only by the long-slice path.
Observe SCAN after trimming and the optimized search, before the loop.
Compare the result to the separately loaded .el or .elc implementation."
  (with-temp-buffer
    (insert-file-contents djot-fv--text-parser)
    (re-search-forward "^(defun djot--normalize-ref ")
    (beginning-of-line)
    (pcase (read (current-buffer))
      (`(defun djot--normalize-ref ,args ,_ (let* ,bindings . ,body))
       (let ((site (cl-find-if (lambda (form)
                                 (and (eq (car-safe form) 'when)
                                      (eq (cadr form) 'scan)))
                               body)))
         (unless site (error "Review the FV3 reference probe"))
         (setcar (cdr site)
                 '(progn
                    (cl-incf (aref fv3-paths
                                   (cond ((not key) 2)
                                         ((= (length key) (string-bytes key)) 3)
                                         (scan 5)
                                         (t 4))))
                    scan))
         (eval `(lambda ,args (let* ,bindings ,@body))
               (list (cons 'fv3-paths counts)))))
      (_ (error "Unexpected reference implementation")))))

(defun djot-fv--text-check-one-ref (s counts probe)
  "Check `djot--normalize-ref' on S, using PROBE for slice branch counts.
COUNTS is [CALLS VEC-CALLS SHORT-SLICE LONG-SINGLE LONG-MB-FAST
           LONG-MB-FALLBACK RAW-REUSE]."
  (let* ((want (djot-fv--text-ref-model s))
         (got-str (djot--normalize-ref s))
         (chars (djot--text-chars s))
         ;; Vector interface requires complete RAW and omitted bounds.
         (got-vec (djot--normalize-ref chars nil nil s))
         (idemp-str (djot--normalize-ref got-str))
         (idemp-vec (djot--normalize-ref (djot--text-chars got-str)
                                         nil nil got-str)))
    (aset counts 0 (+ 4 (aref counts 0)))
    (when (vectorp chars) (aset counts 1 (1+ (aref counts 1))))
    (djot-fv--text-assert-same 'ref-str s got-str want)
    (djot-fv--text-assert-same 'ref-vec s got-vec want)
    (djot-fv--text-assert-same 'ref-idemp-str s idemp-str want)
    (djot-fv--text-assert-same 'ref-idemp-vec s idemp-vec want)
    (unless (eq idemp-str got-str)
      (djot-fv-fail
       "FV3 normalize-ref reallocated already-normalized %S" got-str))
    ;; Test bounded slices in three wrapper contexts without altering S coding.
    (let* ((mb (multibyte-string-p s))
           (wrappers (if mb
                         (list (cons "\u4e2d[" "]\u6587")
                               (cons "\u4e2d(" ")\u6587")
                               (cons "\u4e2d[" ""))
                       (list (cons "[" "]")
                             (cons "(" ")")
                             (cons "[" "")))))
      (dolist (wrap wrappers)
        (let* ((pre (car wrap))
               (suf (cdr wrap))
               (whole (concat pre s suf))
               (beg (length pre))
               (end (+ beg (length s)))
               (sub (substring whole beg end))
               (sub-want (djot-fv--text-ref-model sub))
               (got-slice (djot--normalize-ref whole beg end))
               (got-raw (djot--normalize-ref whole beg end sub)))
          (when (and (not mb) (multibyte-string-p whole))
            (error "FV3 ref wrapper corrupted unibyte input %S" s))
          (aset counts 0 (+ 2 (aref counts 0)))
          (djot-fv--text-assert-same 'ref-slice (list whole beg end)
                                     got-slice sub-want)
          (djot-fv--text-assert-same 'ref-slice-raw (list whole beg end)
                                     got-raw sub-want)
          (when (equal sub sub-want)
            (unless (eq got-raw sub)
              (djot-fv-fail "FV3 normalize-ref did not reuse raw %S" sub))
            (aset counts 6 (1+ (aref counts 6))))
          (djot-fv--text-assert-same 'ref-probe (list whole beg end)
                                     (funcall probe whole beg end)
                                     got-slice))))))

(defun djot-fv--text-check-refs (limit)
  "Check short labels up to LIMIT and long normalization thresholds."
  (let* ((counts (vector 0 0 0 0 0 0 0))
         (probe (djot-fv--text-ref-probe counts))
         (uni '(?a ?\s ?\t ?\n 240))
         (mb (list "a" " " "\t" "\r" "\u4e2d" (string #x3ffff0)))
         (long-cases
          (list
           ;; Length 11, 12, 13 around the fast-path cutoff, ASCII and Unicode.
           "abcdefghijk"
           "abcdefghijkl"
           "abcdefghijklm"
           "  abcdefghijkl  "
           "abcdef  ghijkl"
           "abcdef\tghijkl"
           "abcdef\r\nghijkl"
           (string-to-multibyte " ")
           (string-to-multibyte "\n")
           (string-to-multibyte " \t\n \t")
           (string-to-multibyte "abcdefghijkl")
           (string-to-multibyte "abcdef  ghijkl")
           (unibyte-string 240 ?a ?b ?c ?d ?e ?f ?g ?h ?i ?j ?k ?l)
           (unibyte-string ?\s 240 ?a ?b ?c ?d ?e ?f ?\t ?g ?h ?i ?j ?k ?\r)
           (concat "\u4e2d" "abcdefghijk")
           (concat "\u4e2d" "abcdefghijkl")
           (concat " " "\u4e2d" "abcdefghijkl ")
           (concat "  " "\u4e2d" "abcdefghijkl\t ")
           ;; Before a closing ], a search hit at the trimmed LIMIT
           ;; is outside the label.  An embedded ] still forces fallback.
           "\u4e2dabcdefghijkl  "
           "\u4e2dabcdefghijkl  ]"
           (concat "\u4e2d" "abcdef]ghijkl")
           (concat "\u4e2d" "abcdef]  ghijkl")
           (concat "\u4e2d" "abcdef  ghijkl")
           (concat "\u4e2d" "abcdef\tghijkl")
           (concat (string #x3ffff0) "abcdefghijkl")
           (concat (string #x3ffff0) "abcdef  ghijkl")
           (concat "\U0001f469\u200d\U0001f680" "e\u0301" "abcdefghij")
           (concat "a\u00a0b\fb\vb\u3000c"))))
    (dolist (s (append djot-fv--text-slice-directed long-cases))
      (djot-fv--text-check-one-ref s counts probe))
    (djot-fv--text-words
     uni limit
     (lambda (bytes)
       (let ((s (apply #'unibyte-string bytes)))
         (when (multibyte-string-p s)
           (error "FV3 ref generator corrupted unibyte %S" bytes))
         (djot-fv--text-check-one-ref s counts probe))))
    (djot-fv--text-words
     mb limit
     (lambda (pieces)
       (djot-fv--text-check-one-ref (apply #'concat pieces) counts probe)))
    (dotimes (i (length counts))
      (when (zerop (aref counts i))
        (error "FV3 normalize-ref path %d not exercised: %S" i counts)))
    (append counts nil)))

;;;; Slice-map and table-row mapping checks

(defun djot-fv--text-check-smap (smap text src base counts)
  "Verify SMAP against linear model and algebraic laws.
When TEXT and SRC are non-nil, verify character identity offset by BASE
and check `djot--slice-map-end' at every endpoint.
COUNTS is [MAPS POS INT-MAPS LIN-MAPS BIN-MAPS SHARED-BOUNDS END-CHECKS]."
  (unless (djot-fv--text-smap-valid-p smap)
    (error "FV3 invalid slice map %S" smap))
  (aset counts 0 (1+ (aref counts 0)))
  (cond
   ((integerp smap) (aset counts 2 (1+ (aref counts 2))))
   ((<= (length smap) 8) (aset counts 3 (1+ (aref counts 3))))
   (t (aset counts 4 (1+ (aref counts 4)))))
  (let* ((total (cond
                 (text (length text))
                 ((vectorp smap)
                  (djot--sseg-lend (aref smap (1- (length smap)))))
                 (t 8)))
         prev-start prev-end)
    ;; Check out-of-range edges (-1 and total+1) as well as all in-range pos.
    (cl-loop for pos from -1 to (1+ total) do
             (let ((got-s (djot--slice-map-pos smap pos nil))
                   (got-e (djot--slice-map-pos smap pos t))
                   (want-s (djot-fv--text-smap-model smap pos nil))
                   (want-e (djot-fv--text-smap-model smap pos t)))
               (aset counts 1 (+ 2 (aref counts 1)))
               (unless (= got-s want-s)
                 (djot-fv-fail
                  "FV3 smap start pos=%d want=%d got=%d smap=%S"
                  pos want-s got-s smap))
               (unless (= got-e want-e)
                 (djot-fv-fail
                  "FV3 smap end pos=%d want=%d got=%d smap=%S"
                  pos want-e got-e smap))
               (when (and (>= pos 0) (<= pos total))
                 (unless (<= got-e got-s)
                   (djot-fv-fail
                    "FV3 smap end(%d)=%d > start(%d)=%d smap=%S"
                    pos got-e pos got-s smap))
                 (when prev-start
                   (unless (and (<= prev-start got-s)
                                (<= prev-end got-e)
                                (<= prev-start got-e))
                     (djot-fv-fail
                      "FV3 smap order violated at pos=%d smap=%S"
                      pos smap)))
                 (setq prev-start got-s prev-end got-e))))
    ;; Explicitly verify zero-gap shared boundaries pick right vs left.
    (when (vectorp smap)
      (dotimes (i (1- (length smap)))
        (let* ((a (aref smap i))
               (b (aref smap (1+ i)))
               (alend (djot--sseg-lend a))
               (blbeg (djot--sseg-lbeg b)))
          (when (= alend blbeg)
            (let ((left-raw (+ (djot--sseg-rbeg a)
                               (- alend (djot--sseg-lbeg a))))
                  (right-raw (djot--sseg-rbeg b))
                  (got-s (djot--slice-map-pos smap alend nil))
                  (got-e (djot--slice-map-pos smap alend t)))
              (aset counts 5 (1+ (aref counts 5)))
              (when (< left-raw right-raw)
                (unless (and (>= got-s right-raw) (<= got-e left-raw))
                  (djot-fv-fail
                   "FV3 shared boundary pos=%d left=%d right=%d s=%d e=%d"
                   alend left-raw right-raw got-s got-e))))))))
    ;; Verify every mapped character matches SRC and check slice-map-end.
    (when (and text src)
      (if (integerp smap)
          (dotimes (p (length text))
            (let ((r (- (djot--slice-map-pos smap p) base)))
              (unless (= (aref src r) (aref text p))
                (djot-fv-fail
                 "FV3 char mismatch pos=%d raw=%d text=%S src=%S"
                 p r text src))))
        (dotimes (i (length smap))
          (let* ((seg (aref smap i))
                 (lb (djot--sseg-lbeg seg))
                 (le (djot--sseg-lend seg)))
            (cl-loop for p from lb below le do
                     (let ((r (- (djot--slice-map-pos smap p) base))
                           (re (- (djot--slice-map-pos smap (1+ p) t) base)))
                       (unless (and (= (aref src r) (aref text p))
                                    (= re (1+ r)))
                         (djot-fv-fail
                          "FV3 seg char mismatch p=%d r=%d re=%d"
                          p r re)))))))
      (dotimes (end (1+ (length text)))
        (let ((got (djot--slice-map-end smap text end))
              (want (djot-fv--text-smap-end-model smap text end)))
          (aset counts 6 (1+ (aref counts 6)))
          (unless (equal got want)
            (djot-fv-fail
             "FV3 slice-map-end end=%d want=%S got=%S text=%S smap=%S"
             end want got text smap))
          (when got
            (let ((raw-last (- (1- got) base)))
              (unless (and (>= raw-last 0) (< raw-last (length src))
                           (not (djot--ws-char-p (aref src raw-last))))
                (djot-fv-fail
                 "FV3 slice-map-end landed on blank/oob %d in %S"
                 raw-last src)))))))))

(defun djot-fv--text-build-smap (specs base)
  "Build a segment vector from SPECS of (WIDTH LGAP RGAP) starting at BASE."
  (let ((lpos 0) (rpos base) segs)
    (dolist (spec specs)
      (let* ((w (nth 0 spec))
             (lgap (nth 1 spec))
             (rgap (nth 2 spec))
             (lend (+ lpos w)))
        (push (djot--make-sseg lpos lend rpos) segs)
        (setq lpos (+ lend lgap)
              rpos (+ rpos w rgap))))
    (vconcat (nreverse segs))))

(defun djot-fv--text-check-smaps (enum-max)
  "Check slice maps over synthetic segments, slices and escaped-pipe tables.
ENUM-MAX bounds segment count for exhaustive zero-width/gap patterns."
  (let ((counts (vector 0 0 0 0 0 0 0))
        (missing '(7 8 9)))
    ;; Empty slice list yields nil, and slice-map-end with nil yields nil.
    (when (djot--slice-map-create nil)
      (djot-fv-fail "FV3 empty slices did not yield nil"))
    (when (djot--slice-map-end nil "abc" 3)
      (djot-fv-fail "FV3 slice-map-end with nil map did not return nil"))
    (when (djot--slice-map-end 5 " \t\r\n" 4)
      (djot-fv-fail "FV3 slice-map-end on all-blank did not return nil"))
    (when (djot--slice-map-end 5 "abc" 0)
      (djot-fv-fail "FV3 slice-map-end at 0 did not return nil"))
    ;; Non-ASCII spaces must NOT be trimmed by slice-map-end.
    (dolist (ch '("\u00a0" "\u3000" "\f" "\v"))
      (let ((txt (concat "a" ch " ")))
        (unless (= (djot--slice-map-end 10 txt (length txt)) 12)
          (djot-fv-fail "FV3 slice-map-end trimmed non-ASCII space %S" ch))))
    ;; Exhaustive small segment shapes: widths 0/1/2, logical gaps 0/1,
    ;; physical gaps 0/2.  Covers zero-width segments and shared boundaries.
    (let ((shapes '((0 0 2) (0 1 2) (1 0 2) (1 1 2) (2 0 0) (2 1 3))))
      (cl-labels ((walk (acc n)
                    (when acc
                      (djot-fv--text-check-smap
                       (djot-fv--text-build-smap (nreverse (copy-sequence acc))
                                                 7)
                       nil nil 0 counts))
                    (when (< (length acc) n)
                      (dolist (sh shapes)
                        (walk (cons sh acc) n)))))
        (walk nil enum-max)))
    ;; Explicit segment counts around the n=8 binary-search threshold.
    (dolist (n '(1 2 3 7 8 9 10 15 16 17))
      (dolist (pattern '(zero-gap one-gap mixed-zero-width))
        (let (specs)
          (dotimes (i n)
            (let ((w (pcase pattern
                       ('mixed-zero-width
                        (if (zerop (mod i 3)) 0 (1+ (mod i 2))))
                       (_ (1+ (mod i 3)))))
                  (lg (pcase pattern
                        ('zero-gap 0)
                        ('one-gap 1)
                        ('mixed-zero-width (mod i 2))))
                  (rg (1+ (mod (+ i 2) 4))))
              (push (list w lg rg) specs)))
          (djot-fv--text-check-smap
           (djot-fv--text-build-smap (nreverse specs) 13)
           nil nil 0 counts))))
    ;; Real slice-map-create on multibyte/CRLF/empty-line slices.
    (dolist (case
             (append
              (list
               (list "hello\n" '((0 . 5)))
               (list "\u4e2d\u6587\r\n\U0001f600e\u0301\r\n"
                     '((0 . 2) (4 . 7)))
               (list "> \n> \n> \u4e2d\n> \U0001f469\u200d\U0001f680\n"
                     '((2 . 2) (5 . 5) (8 . 9) (12 . 15))))
              (let ((cases nil))
                (dolist (count '(7 8 9 10))
                  (let ((src "") (pos 0) slices)
                    (dotimes (k count)
                      (let* ((prefix (if (zerop (mod k 3)) "> " ">  "))
                             (body (if (= k 4) ""
                                     (format "\u4e2d%d\U0001f600" k)))
                             (eol (if (zerop (mod k 2)) "\r\n" "\n"))
                             (beg (+ pos (length prefix)))
                             (end (+ beg (length body))))
                        (push (cons beg end) slices)
                        (setq src (concat src prefix body eol)
                              pos (length src))))
                    (push (list src (nreverse slices)) cases)))
                (nreverse cases))))
      (let* ((src (nth 0 case))
             (slices (nth 1 case))
             (text (djot--slices-text src slices "\n"))
             (smap (djot--slice-map-create slices)))
        (djot-fv--text-check-smap smap text src 0 counts)))
    ;; Escaped-pipe table rows with edge trims and 7/8/9 segment maps.
    (let ((rows
           (list "|a|b|"
                 "|  \\|  | \u4e2d\\|\u6587\\  |"
                 "| \\|\\| | \\|a\\| | \\\\\\| | \\\\| |"
                 "| `a\\|b`\\|\u4e2d |  | \u00a0\\|\u3000 |"
                 (concat "| " (string #x3ffff0) "\\|" (string #x3ffff0) " |")
                 (unibyte-string ?| ?\s 240 ?\\ ?| 240 ?\s ?|)
                 ;; 7, 8, 9 segments in one cell via escaped pipes.
                 "| a\\|b\\|c\\|d |"
                 "| a\\|b\\|c\\|d\\| |"
                 "| a\\|b\\|c\\|d\\|e |"
                 "| a\\|b\\|c\\|d\\|e\\|f |"
                 "| \u4e2d\\|\u6587\\|e\u0301\\|\U0001f600\\|\u200d\\|x |"
                 "  | \u4e2d\\|\u6587 |  ")))
      (dolist (row rows)
        (dolist (base '(0 17))
          (let ((plain (djot--table-row row nil nil nil 0))
                (mapped (djot--table-row row nil nil t base)))
            (unless (and (eq (car plain) 'row) (eq (car mapped) 'row))
              (djot-fv-fail "FV3 expected table row for %S" row))
            (unless (equal (cdr plain) (mapcar #'car (cdr mapped)))
              (djot-fv-fail
               "FV3 table text mismatch with/without maps on %S" row))
            (dolist (cell (cdr mapped))
              (let ((txt (car cell))
                    (smap (cdr cell)))
                (when (vectorp smap)
                  (setq missing (remq (length smap) missing)))
                (if (string-empty-p txt)
                    (when smap
                      (djot-fv-fail
                       "FV3 empty table cell had non-nil map %S" smap))
                  (djot-fv--text-check-smap smap txt row base counts))))))))
    (when missing (djot-fv-fail "FV3 missing table segment counts %S" missing))
    (dotimes (i (length counts))
      (when (zerop (aref counts i))
        (error "FV3 smap category %d not exercised: %S" i counts)))
    (append counts nil)))

(defun djot-fv--text-cell-offsets (tokens)
  "Return lists of retained source offsets for cells built from TOKENS.
Every token has a known role.  Paired backslashes are literal, a quoted
pipe drops only its slash, and a code span preserves its internal pipe."
  (let ((pos 1) (trailing 0) offsets cells)
    (dolist (token (append tokens '("|")))
      (cond
       ((equal token "|")
        (push (nreverse (nthcdr trailing offsets)) cells)
        (setq offsets nil))
       ((equal token "\\|") (push (1+ pos) offsets))
       ((equal token " ")
        (when offsets (push pos offsets) (cl-incf trailing)))
       (t (dotimes (k (length token)) (push (+ pos k) offsets))))
      (unless (equal token " ") (setq trailing 0))
      (cl-incf pos (length token)))
    (nreverse cells)))

(defun djot-fv--text-check-pipes (limit)
  "Check token-generated table rows up to LIMIT, including empty cells."
  (let ((rows 0) (cells 0) (chars 0) (base 17))
    (djot-fv--text-words
     '("a" "\\|" "\\\\" "`|`" " " "|") limit
     (lambda (tokens)
       (let* ((line (concat "|" (apply #'concat tokens) "|"))
              (offsets (djot-fv--text-cell-offsets tokens))
              (plain (djot--table-row line))
              (mapped (djot--table-row line nil nil t base)))
         (cl-incf rows)
         (unless (and (eq (car plain) 'row) (eq (car mapped) 'row)
                      (= (length offsets) (length (cdr plain))
                         (length (cdr mapped))))
           (djot-fv-fail "FV3 table split for %S: %S %S" line plain mapped))
         (cl-loop for raw in offsets
                  for text in (cdr plain)
                  for (value . map) in (cdr mapped) do
                  (cl-incf cells)
                  (unless (and (equal text value)
                               (= (length text) (length raw))
                               (eq (null map) (null raw)))
                    (djot-fv-fail "FV3 table cell for %S: %S %S" line raw text))
                  (cl-loop for r in raw for i from 0 do
                           (cl-incf chars)
                           (unless (and (= (aref text i) (aref line r))
                                        (= (djot--slice-map-pos map i)
                                           (+ base r))
                                        (= (djot--slice-map-pos map (1+ i) t)
                                           (+ base r 1)))
                             (djot-fv-fail
                              "FV3 table offset %d in %S" r line)))))))
    (unless (and (> rows 0) (> cells rows) (> chars 0))
      (error "FV3 incomplete table enumeration: %d/%d/%d" rows cells chars))
    (list rows cells chars)))

;;;; Seeded property checks via FV0

(defun djot-fv--text-generate-mb (next _index)
  "Use NEXT to generate multibyte Unicode, raw8 and line continuations."
  (let* ((atoms (vector "a" "b" " " "\t" "\r" "\n" "\r\n" "\\\n" "\\\r\n"
                        "\\" "|" "]" "[" "\u4e2d" "\u6587" "e\u0301"
                        "\U0001f600" "\U0001f469\u200d\U0001f680"
                        "\u00a0" "\u3000" (string #x3ffff0)))
         (n (1+ (funcall next 24)))
         parts)
    (dotimes (_ n)
      (push (aref atoms (funcall next (length atoms))) parts))
    ;; A draw of ASCII-only pieces would otherwise produce a unibyte string.
    (let ((s (apply #'concat (make-string 0 0 t) (nreverse parts))))
      (unless (multibyte-string-p s)
        (error "FV3 expected multibyte sample %S" s))
      s)))

(defun djot-fv--text-generate-unibyte (next _index)
  "Use NEXT to generate a unibyte string with ASCII and high bytes."
  (let* ((bytes (vector ?a ?b ?\s ?\t ?\r ?\n ?\\ ?| ?\] 128 240 255))
         (n (1+ (funcall next 24)))
         out)
    (dotimes (_ n)
      (push (aref bytes (funcall next (length bytes))) out))
    (let ((s (apply #'unibyte-string (nreverse out))))
      (when (multibyte-string-p s)
        (error "FV3 expected unibyte sample %S" s))
      s)))

(defun djot-fv-text-check-string (s)
  "FV0 property checking slice, join and ref-normalization invariants on S."
  (catch 'fv3-fail
    (let ((chars (djot--text-chars s))
          (n (length s)))
      ;; Check representative subintervals (all if short, boundaries if long).
      (if (<= n 12)
          (dotimes (b (1+ n))
            (dotimes (k (1+ (- n b)))
              (let* ((e (+ b k))
                     (want (substring s b e))
                     (g0 (djot--chars-slice chars b e))
                     (g1 (djot--chars-slice chars b e s)))
                (unless (and (djot-fv--text-same-p g0 want)
                             (djot-fv--text-same-p g1 want))
                  (throw 'fv3-fail (cons 'slice (list b e)))))))
        (dolist (pair (list (cons 0 n) (cons 0 0) (cons n n)
                            (cons 0 1) (cons (1- n) n)
                            (cons 1 (1- n)) (cons (/ n 2) n)))
          (let* ((b (car pair)) (e (cdr pair))
                 (want (substring s b e))
                 (g0 (djot--chars-slice chars b e))
                 (g1 (djot--chars-slice chars b e s)))
            (unless (and (djot-fv--text-same-p g0 want)
                         (djot-fv--text-same-p g1 want))
              (throw 'fv3-fail (cons 'slice (list b e)))))))
      (dolist (fold '(nil t))
        (let ((want (djot-fv--text-join-model s fold))
              (got (djot--join-lines s fold)))
          (unless (djot-fv--text-same-p got want)
            (throw 'fv3-fail (cons (if fold 'join-fold 'join-raw) got)))))
      (let* ((want (djot-fv--text-ref-model s))
             (g-str (djot--normalize-ref s))
             (g-vec (djot--normalize-ref chars nil nil s))
             (wrap (concat "[" s "]"))
             (g-sl (djot--normalize-ref wrap 1 (1+ n)))
             (g-raw (djot--normalize-ref wrap 1 (1+ n) s)))
        (unless (djot-fv--text-same-p g-str want)
          (throw 'fv3-fail (cons 'ref-str g-str)))
        (unless (djot-fv--text-same-p g-vec want)
          (throw 'fv3-fail (cons 'ref-vec g-vec)))
        (unless (djot-fv--text-same-p g-sl want)
          (throw 'fv3-fail (cons 'ref-slice g-sl)))
        (unless (djot-fv--text-same-p g-raw want)
          (throw 'fv3-fail (cons 'ref-slice-raw g-raw)))
        (unless (djot-fv--text-same-p (djot--normalize-ref g-str) want)
          (throw 'fv3-fail (cons 'ref-idempotent g-str))))
      nil)))

;;;; End-to-end parser checks for continuations and multibyte source maps

(defun djot-fv--text-check-end-to-end ()
  "Check source mapping and line continuation during a full parse."
  (let* ((raw8 (string #x3ffff0))
         (uni240 (unibyte-string 240))
         (doc (concat
               "> # \u4e2d*e\u0301*\U0001f600\r\n"
               "> \r\n"
               "> [\U0001f469\u200d\U0001f680 _\u6587_](\u4e2d\\\r\n"
               "> \u6587) " raw8 "\r\n"
               "\r\n"
               "| \u4e2d\\|*e\u0301*\\|\U0001f600 | a\\|b\\|c\\|d\\|e\\|f |\r\n"
               "|---|---|\r\n"
               "| \u6587\\|  | " raw8 "\\|x\\  |\r\n"
               "\r\n"
               "{k=\"\u4e2d \t\r\n  \u6587\\\r\n   \u672b\"}\r\n"
               "\u7532{k=\"\u4e2d \t\r\n  \u6587\\\r\n   \u672b\"}\r\n"))
         (inlines 0)
         (obs (djot--make-observer
               nil
               (lambda (_type text smap beg end _from _to)
                 (cl-incf inlines)
                 (when (and smap (< beg end))
                   (let* ((rbeg (djot--slice-map-pos smap beg))
                          (rend (djot--slice-map-end smap text end))
                          (want-beg (djot-fv--text-smap-model smap beg nil))
                          (want-end
                           (djot-fv--text-smap-end-model smap text end)))
                     (unless (= rbeg want-beg)
                       (djot-fv-fail
                        "FV3 obs rbeg mismatch %d vs %d" rbeg want-beg))
                     (unless (equal rend want-end)
                       (djot-fv-fail
                        "FV3 obs rend mismatch %S vs %S" rend want-end))
                     (unless (and (>= rbeg 0) (< rbeg (length doc))
                                  (= (aref doc rbeg) (aref text beg)))
                       (djot-fv-fail "FV3 obs start char mismatch at %d" rbeg))
                     (when rend
                       (unless (and (> rend rbeg) (<= rend (length doc)))
                         (djot-fv-fail
                          "FV3 obs span order %d..%d" rbeg rend))))))))
         (parser (djot--make-parser doc nil obs))
         events ev)
    (while (setq ev (djot-parser-next parser))
      (push ev events))
    (setq events (nreverse events))
    (unless (> inlines 8)
      (error "FV3 observer saw too few inline spans: %d" inlines))
    ;; Quoted block attribute preserves continuation indent; inline strips it.
    (unless (member '(start paragraph (("k" . "\u4e2d \u6587   \u672b")))
                    events)
      (djot-fv-fail "FV3 block continuation attr mismatch: %S" events))
    (unless (member '(start span (("k" . "\u4e2d \u6587\u672b"))) events)
      (djot-fv-fail "FV3 inline continuation attr mismatch: %S" events))
    ;; Unibyte 240 and multibyte raw8 stay distinct through full parsing.
    (let* ((u-doc (concat "[" uni240 "  " uni240 "][]\n\n[" uni240 " " uni240
                          "]: /u\n"))
           (r-doc (concat "[" raw8 "  " raw8 "][]\n\n[" raw8 " " raw8
                          "]: /r\n"))
           (u-ev (djot-parse u-doc))
           (r-ev (djot-parse r-doc)))
      (unless (and (not (multibyte-string-p u-doc))
                   (multibyte-string-p r-doc)
                   (member '(start link (:href "/u" :attrs nil)) u-ev)
                   (member '(start link (:href "/r" :attrs nil)) r-ev))
        (djot-fv-fail "FV3 unibyte/raw8 reference resolution failed")))
    inlines))

;;;; ERT entry points and extended sweep

(ert-deftest djot-fv-text-slices ()
  "Verify `djot--text-chars' and `djot--chars-slice' on all subintervals."
  (should (equal (djot-fv--text-check-slices 4 3)
                 '(1378 16581 827 551 1378))))

(ert-deftest djot-fv-text-joins ()
  "Verify `djot--join-lines' raw and folded modes against independent model."
  (should (equal (djot-fv--text-check-joins 3)
                 '(1086 506 361 219))))

(ert-deftest djot-fv-text-refs ()
  "Verify `djot--normalize-ref' across string, vector, slice and long paths."
  (should (equal (djot-fv--text-check-refs 3)
                 '(4550 194 1296 30 7 32 264))))

(ert-deftest djot-fv-text-smaps ()
  "Verify slice maps, zero-gap shared boundaries, binary search and tables."
  (should (equal (djot-fv--text-check-pipes 2) '(43 56 91)))
  (should (equal (djot-fv--text-check-smaps 3)
                 '(331 5594 9 299 23 467 351))))

(ert-deftest djot-fv-text-random-and-e2e ()
  "Run seeded FV0 checks on multibyte/unibyte strings and end-to-end parses."
  (should (= 128 (djot-fv-check 'fv3-mb 301301 128
                                #'djot-fv--text-generate-mb
                                #'djot-fv-text-check-string)))
  (should (= 128 (djot-fv-check 'fv3-unibyte 301302 128
                                #'djot-fv--text-generate-unibyte
                                #'djot-fv-text-check-string)))
  (should (> (djot-fv--text-check-end-to-end) 8)))

(defun djot-fv-text-check-full ()
  "Run extended FV3 enumerations and 4,096 seeded samples per coding domain."
  (let ((slices (djot-fv--text-check-slices 5 4))
        (joins (djot-fv--text-check-joins 4))
        (refs (djot-fv--text-check-refs 4))
        (smaps (djot-fv--text-check-smaps 4))
        (pipes (djot-fv--text-check-pipes 4))
        (mb-n (djot-fv-check 'fv3-mb-full 301301 4096
                             #'djot-fv--text-generate-mb
                             #'djot-fv-text-check-string))
        (uni-n (djot-fv-check 'fv3-unibyte-full 301302 4096
                              #'djot-fv--text-generate-unibyte
                              #'djot-fv-text-check-string))
        (e2e (djot-fv--text-check-end-to-end)))
    (princ (format "FV3 pipes=(rows cells chars) %S\n" pipes))
    (princ (format
            "FV3 slices=%S joins=%S refs=%S smaps=%S mb=%d uni=%d e2e=%d\n"
            slices joins refs smaps mb-n uni-n e2e))))

(provide 'djot-fv-text)
;;; djot-fv-text.el ends here
