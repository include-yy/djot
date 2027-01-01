;;; djot-fv-inline.el --- Check inline shortcuts -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV2.  Test the loaded parser against a probed copy, eager indexing,
;; fresh searches and a stand-alone copy of the same outer slice.
;; Insert probes before byte compilation, including at inlined searches.
;; Recompile this test whenever djot.el changes.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-fv)
(eval-when-compile (require 'macroexp))

(eval-and-compile
  (defun djot-fv--source-id (file)
    "Identify the parser source next to the test directory of FILE."
    (with-temp-buffer
      (insert-file-contents
       (expand-file-name "../djot.el" (file-name-directory file)))
      (secure-hash 'sha256 (current-buffer)))))

;; The expanded driver and its inlined helpers must be from this checkout.
(let ((built (eval-when-compile
               (when (bound-and-true-p byte-compile-current-file)
                 (djot-fv--source-id byte-compile-current-file)))))
  (when (and built (not (equal built (djot-fv--source-id load-file-name))))
    (error "Parser changed.  Recompile djot.el and djot-fv-inline.el")))

(defun djot-fv--trigger (s i)
  "Find the first trigger in S at or after I, or return its length.
Check starts one at a time, independently of the dispatch regexp."
  (let ((n (length s)))
    (cl-loop for p from i below n
             for c = (aref s p)
             for next = (and (< (1+ p) n) (aref s (1+ p)))
             when (or (memq c '(?\n ?\\ ?$ ?` ?< ?\[ ?\{ ?_ ?* ?^ ?~ ?' ?\"))
                      (and next
                           (pcase c
                             (?- (= next ?-))
                             (?! (= next ?\[))
                             (?. (and (= next ?.) (< (+ p 2) n)
                                      (= (aref s (+ p 2)) ?.)))
                             (?: (or (<= ?a next ?z) (<= ?A next ?Z)
                                     (<= ?0 next ?9)
                                     (memq next '(?_ ?+ ?-)))))))
             return p
             finally return n)))

(defun djot-fv--frame-step (st frames outer at base limit beg i len stats)
  "Check AT to I and OUTER to FRAMES inside BASE and LIMIT.
Compare ST with BEG and LEN.  Count child entries in STATS."
  (unless (and (< at i) (<= beg i len limit)
               (or (not st)
                   (and (= beg (djot--istate-beg st))
                        (= len (djot--istate-len st)))))
    (throw 'djot-fv-inline (list 'advance at limit beg i len)))
  (if (eq frames outer)
      (unless (and (= beg base) (= len limit))
        (throw 'djot-fv-inline (list 'bounds base limit beg len)))
    (let ((frame (car frames)))
      (unless (and (eq (cdr frames) outer) (= beg i)
                   (= (djot--iframe-beg frame) base)
                   (= (djot--iframe-len frame) limit)
                   (< len (djot--iframe-resume frame))
                   (<= (djot--iframe-resume frame) limit)
                   (djot--istate-pairs st))
        (throw 'djot-fv-inline (list 'child at limit beg i len)))
      (when stats (cl-incf (gethash 'child stats 0))))))

(defun djot-fv--frame-exit (st old limit frames beg i len stats)
  "Check ST and OLD at LIMIT against FRAMES, BEG, I and LEN.  Update STATS."
  (let ((parent (car old)))
    (unless (and (< limit i) (<= beg i len)
                 (= beg (djot--istate-beg st)) (= len (djot--istate-len st))
                 (if (eq old frames)
                     (and (= beg i) (< i len (djot--iframe-resume parent)))
                   (and (eq (cdr old) frames)
                        (= i (djot--iframe-resume parent))
                        (= beg (djot--iframe-beg parent))
                        (= len (djot--iframe-len parent)))))
      (throw 'djot-fv-inline (list 'resume limit beg i len)))
    (when stats (cl-incf (gethash (if (eq old frames) 'gap 'pop) stats 0)))))

(defmacro djot-fv--inline-body ()
  "Instrument the dispatch loop read from this checkout at expansion time."
  (let* ((dir (file-name-directory (macroexp-file-name)))
         (body (with-temp-buffer
                 (insert-file-contents (expand-file-name "../djot.el" dir))
                 (re-search-forward "^(defun djot--push-inlines ")
                 (beginning-of-line)
                 (pcase (read (current-buffer))
                   (`(defun djot--push-inlines ,_ ,_ ,loop) loop)
                   (_ (error "Review inline driver body")))))
         sites)
    (cl-labels
        ((walk (form)
           (pcase form
             (`(string-match-p special-re str ,pos)
              (push pos sites)
              ;; Include the hit itself in the charge.  Disjoint ranges
              ;; imply total cost <= (length str) - start.
              `(let ((hit ,form))
                 (when (<= ,pos last-hit)
                   (throw 'djot-fv-inline (list 'rescan ,pos last-hit)))
                 (setq last-hit (or hit full-len))
                 (unless (= last-hit (djot-fv--trigger str ,pos))
                   (throw 'djot-fv-inline (list 'trigger ,pos hit)))
                 (when stats
                   (cl-incf (gethash 'search stats 0))
                   (when (and hit (< hit end))
                     (let ((c (aref str hit)))
                       (when (and (memq c '(?! ?- ?. ?:))
                                  (> (+ hit (if (= c ?.) 3 2)) end))
                         (cl-incf (gethash c stats 0))))))
                 hit))
             ('(st nil)
              (push 'init sites)
              '(st (when (eq mode 'eager)
                     (let ((s (djot--make-istate str ctx beg len
                                                 in-fn ref-fn smap)))
                       (setf (djot--istate-pairs s)
                             (djot--inline-pairs str beg len))
                       s))))
             (`(while (< i len) . ,steps)
              (push 'loop sites)
              `(progn
                 (while (< i len)
                   (let ((at i) (base beg) (limit len) (outer frames))
                     (when (and (eq mode 'eager) (not (djot--istate-pairs st)))
                       (throw 'djot-fv-inline '(missing-index)))
                     ,@(mapcar #'walk steps)))
                 (when (or frames active-gaps (/= ref-depth 0) (/= i len))
                   (throw 'djot-fv-inline (list 'unfinished i len)))))
             (`(djot--inline-enter-child . ,_)
              (push 'enter sites)
              `(progn
                 ,form
                 (djot-fv--frame-step st frames outer at base limit
                                      beg i len stats)
                 (when (and st (not (djot--istate-pairs st)))
                   (djot-fv--missing st str at len mode stats))))
             (`(when (< i len) . ,steps)
              (push 'skip sites)
              `(when (< i len)
                 (let ((from i) (fresh (djot-fv--trigger str i)))
                   (when (and stats (<= i next-hit))
                     (cl-incf (gethash (if (= next-hit full-len)
                                           'reuse-eof 'reuse-hit)
                                       stats 0)))
                   (if (eq mode 'fresh)
                       (progn
                         (when (and (< i fresh) (not run-start))
                           (setq run-start i))
                         (setq i (min fresh len)))
                     ,@(mapcar #'walk steps)
                     (unless (and (= next-hit fresh) (= i (min fresh len)))
                       (throw 'djot-fv-inline
                              (list 'cursor from len next-hit fresh i)))))))
             (`(djot--inline-exit-frame . ,_)
              (push 'exit sites)
              `(let ((old frames) (stop len))
                 (unless (= i len)
                   (throw 'djot-fv-inline (list 'overshoot i len)))
                 ,form
                 (djot-fv--frame-exit st old stop frames beg i len stats)))
             ((pred consp) (mapcar #'walk form))
             (_ form))))
      (prog1 (walk body)
        (unless (equal (reverse sites) '(beg init loop enter skip i exit))
          (error "Review dispatch probes after source change: %S" sites))))))

(defun djot-fv--missing (st str at len mode stats)
  "Verify negative flags in ST against STR from AT to LEN for MODE and STATS."
  (when (djot--istate-no-rbracket st)
    (when (cl-position ?\] str :start at :end len)
      (throw 'djot-fv-inline (list 'false-bracket at len)))
    (when stats (cl-incf (gethash 'bracket stats 0))))
  (when (djot--istate-no-rbrace st)
    (when (cl-position ?\} str :start at :end len)
      (throw 'djot-fv-inline (list 'false-brace at len)))
    (when stats (cl-incf (gethash 'brace stats 0))))
  (when (eq mode 'fresh)
    (setf (djot--istate-no-rbracket st) nil
          (djot--istate-no-rbrace st) nil)))

(defun djot-fv--drive (mode str ctx start end stats)
  "Run MODE on STR in CTX from START to END with optional STATS."
  (let ((events nil) (terminated 'none) label-kind (smap 0) (last-hit -1))
    (djot-fv--inline-body)))

(defconst djot-fv--definitions
  '(("x" "/x" ("class" . "base")) ("a" "/a") ("b" "/b") ("r" "/r")
    ("a x" "/ax") ("b a x" "/bax"))
  "Reference keys, URLs and optional attributes for nested labels.")

(defun djot-fv--inline-output (mode str start end &optional stats definitions)
  "Run MODE on STR[START..END) with optional STATS and DEFINITIONS.
Return events and observer ranges normalized to the slice."
  (let* ((case-fold-search nil)
         log
         (offset (lambda (p) (and p (- p start))))
         (obs (djot--make-observer
               nil
               (lambda (kind _ _map a b x y)
                 (push (list kind (- a start) (- b start)
                             (funcall offset x) (funcall offset y)) log))
               nil
               (lambda (_ _map a b cell)
                 (push (list 'ref (- a start) (- b start) (car cell)) log))))
         (links (make-hash-table :test #'equal))
         (ctx (progn
                (dolist (entry definitions)
                  (puthash (car entry) (copy-tree (cdr entry)) links))
                (djot--make-ctx :links links :observer obs)))
         (result (if (eq mode 'loaded)
                     (djot--push-inlines str ctx nil 'none start end nil 0)
                   (djot-fv--drive mode str ctx start end stats))))
    (list (nreverse result) (nreverse log))))

(defun djot-fv--inline-index (doc str start end)
  "Compare the complete pair indexes of DOC and STR[START..END)."
  (let* ((case-fold-search nil)
         (copy (djot--inline-pairs doc 0 (length doc)))
         (outer (djot--inline-pairs str start end)))
    (unless (= (hash-table-count copy) (hash-table-count outer))
      (throw 'djot-fv-inline (list 'index-size copy outer)))
    (maphash
     (lambda (pos entry)
       (let ((want (cond ((integerp entry) (+ start entry))
                         ((consp entry) (cons (car entry)
                                              (+ start (cdr entry))))
                         (t entry)))
             (got (gethash (+ start pos) outer)))
         (unless (equal want got)
           (throw 'djot-fv-inline (list 'index pos want got)))))
     copy)))

(defun djot-fv-inline-check (doc &optional stats)
  "Check DOC against all dispatch variants.  Collect counts in STATS."
  (catch 'djot-fv-inline
    ;; Hostile surroundings put stray openers and closers just outside.
    ;; Never split a run of backticks when extracting the outer slice.
    (let* ((prefix (if (multibyte-string-p doc) "中[$\\" "x[$\\"))
           ;; Complete multi-character triggers across the right edge.
           (tail (pcase (and (> (length doc) 0) (aref doc (1- (length doc))))
                   (?! "[") (?- "-") (?. "..") (?: "a") (_ "")))
           (str (concat prefix doc tail "](u)}>"))
           (start (length prefix))
           (end (+ start (length doc))))
      ;; Only an adjacent ][ can introduce a reference suffix.
      (dolist (defs (if (string-search "][" doc)
                        (list nil djot-fv--definitions)
                      '(nil)))
        (when (and defs stats) (cl-incf (gethash 'with-links stats 0)))
        (let ((audit (djot-fv--inline-output 'audit str start end stats defs)))
          (dolist (mode '(loaded eager fresh copy))
            (let ((other
                   (if (eq mode 'copy)
                       (djot-fv--inline-output 'loaded doc 0 (length doc)
                                               nil defs)
                     (djot-fv--inline-output mode str start end nil defs))))
              (unless (equal audit other)
                (throw 'djot-fv-inline
                       (list mode (and defs 'links) audit other)))))))
      (djot-fv--inline-index doc str start end))))

(defvar native-comp-enable-subr-trampolines)

(defun djot-fv--inline-output-checked (mode str start end
                                            &optional stats definitions)
  "Call `djot-fv--inline-output' and signal `djot-fv-failure' on probe throw."
  (let ((res (catch 'djot-fv-inline
               (cons 'ok (djot-fv--inline-output
                          mode str start end stats definitions)))))
    (unless (eq (car-safe res) 'ok)
      (signal 'djot-fv-failure
              (list :mode mode :input str :start start :end end :failure res)))
    (cdr res)))

(defun djot-fv--inline-work (mode doc &optional end)
  "Count shortcuts and record output in MODE on DOC up to END."
  (let ((native-comp-enable-subr-trampolines nil)
        (scan (symbol-function 'string-search))
        (parse (symbol-function 'djot--parse-attrs-at))
        (index (symbol-function 'djot--inline-pairs))
        (brackets 0) (braces 0) (opens 0) (attrs 0) (builds 0))
    (cl-letf (((symbol-function 'string-search)
               (lambda (needle s &optional from)
                 (when (eq s doc)
                   (pcase needle
                     ("]" (cl-incf brackets))
                     ("}" (cl-incf braces))
                     ("{" (cl-incf opens))))
                 (funcall scan needle s from)))
              ((symbol-function 'djot--parse-attrs-at)
               (lambda (&rest args)
                 (cl-incf attrs)
                 (apply parse args)))
              ((symbol-function 'djot--inline-pairs)
               (lambda (&rest args)
                 (cl-incf builds)
                 (apply index args))))
      (list (djot-fv--inline-output-checked mode doc 0 (or end (length doc)))
            builds brackets braces opens attrs))))

(ert-deftest djot-fv-inline-shortcuts ()
  "Require real saved work as well as the same output."
  (let* ((doc "[[{a=x [ {q *x*{b=c `c`{d=e $`m`{f=g")
         (lazy (djot-fv--inline-work 'loaded doc))
         (cold (djot-fv--inline-work 'fresh doc)))
    (should (equal (car lazy) (car cold)))
    (should (equal (cdr lazy) '(0 1 1 1 1)))
    ;; Repeated openers now probe again, including attribute suffixes.
    (should (> (nth 2 cold) 1))
    (should (> (nth 3 cold) 1))
    (should (> (nth 5 cold) 1))
    (should (equal (mapcar #'car (cadar lazy)) '(strong code inline-math))))
  ;; Neither closer at the exclusive end can justify building an index.
  (dolist (tail '("]" "}"))
    (let* ((body "[[{a=x [{b=y")
           (doc (concat body tail))
           (result (djot-fv--inline-work 'loaded doc (length body))))
      (should (equal (cdr result) '(0 1 1 1 1)))
      (should (equal (caar result) (list (list 'str body))))))
  (dolist (case '(("[x](u) ![x][] *x*" . 0) ("don't `x`" . 0)
                  ("[[{a=x {q *_x_*" . 1) ("[*x*](u) [_x_](v)" . 1)))
    (let ((lazy (djot-fv--inline-work 'loaded (car case)))
          (eager (djot-fv--inline-work 'eager (car case))))
      (should (= (cadr lazy) (cdr case)))
      (should (= (cadr eager) 1))
      (should (equal (car lazy) (car eager))))))

(ert-deftest djot-fv-inline-unmatched-run ()
  "Skip an unmatched prefix in one call without skipping a paired tail."
  (let ((reader (symbol-function 'djot--inline-read-delimiter)))
    (dolist (n '(8 256))
      (let ((run (make-string n ?*)) (calls 0))
        (cl-letf (((symbol-function 'djot--inline-read-delimiter)
                   (lambda (&rest args)
                     (cl-incf calls)
                     (apply reader args))))
          (should (equal (car (djot-fv--inline-output 'loaded run 0 n))
                         (list (list 'str run))))
          (should (= calls 1))
          (setq calls 0)
          (let ((s (concat run "*x*")))
            (should (equal (car (djot-fv--inline-output 'loaded s 0 (+ n 3)))
                           `((str ,run) (start strong nil nil) (str "x")
                             (end strong))))
            (should (= calls 2))))))))

(ert-deftest djot-fv-inline-resolved-labels ()
  "Require grouped lookup of ordinary nested labels on a populated table."
  (let ((doc "[b [a [*x*][]{.d}][]{.c}][]{.b}")
        (resolve (symbol-function 'djot--resolve-labels))
        groups)
    (cl-letf (((symbol-function 'djot--resolve-labels)
               (lambda (links spans)
                 (push (length spans) groups)
                 (funcall resolve links spans))))
      (let ((result (djot-fv--inline-output 'loaded doc 0 (length doc)
                                            nil djot-fv--definitions)))
        (should (equal groups '(3)))
        (should
         (equal (car result)
                '((start link (("class" . "b")) (:href "/bax"))
                  (str "b ")
                  (start link (("class" . "c")) (:href "/ax"))
                  (str "a ")
                  (start link (("class" . "base d")) (:href "/x"))
                  (start strong nil nil) (str "x") (end strong)
                  (end link) (end link) (end link))))))))

(ert-deftest djot-fv-inline-boundaries ()
  "Separate trigger lookahead from slice-local and contextual decisions."
  (should-not (djot-fv-inline-check (unibyte-string 255 ?* 128 ?*)))
  (dolist (case '(("![" . 1) ("--" . 1) (":x" . 1) ("..." . 2)))
    (let ((text (car case)) (stop (cdr case)))
      (dolist (mode '(loaded audit eager fresh))
        (should (equal (djot-fv--inline-output-checked mode text 0 stop)
                       (list (list (list 'str (substring text 0 stop)))
                             nil))))))
  ;; A closer cannot use only part of a backtick run outside the slice.
  (cl-flet ((events (s &optional stop)
              (car (djot-fv--inline-output 'loaded s 0 (or stop (length s))))))
    (should (equal (cadr (events "`x``" 3)) '(str "x`")))
    (should (equal (cadr (events "`x`")) '(str "x")))
    ;; A child has left context and a nesting flag that a copy would lose.
    (should (equal (cadr (events "*'x'*")) '(right-single-quote)))
    (should (equal (car (events "'x'")) '(left-single-quote)))
    (should (equal (events "*{%a\nb%}*")
                   '((start strong nil nil) (end strong))))
    (should (equal (events "{%a\nb%}")
                   '((str "{%a") (softbreak) (str "b%}"))))))

(defconst djot-fv--inline-examples
  '("{-x-}*a*" "{-x-}z*a*" "{-x-}y" "{-{+a+}-}b" "***x*#y*zz*"
    "[a](b)" "![a][]" "[[[*x*][]][]][]" "![[[*x*][]][]][]"
    "[b [a [*x*][]{.d}][]{.c}][]{.b}" "[[*x[]]*](u)" "*a [b]((c* d)"
    "*[a *b*](u)*" "[a[b]c](x)" "[a]b](u)" "[x_y](x_" "[*'a'*][]"
    "![\"a\" [^n]](u)" "['x' <s:a>][k]" "[a](b){_k=v}_}"
    "don't `x`{_k=v}_}" "a{.x}{#y}" "{%a\nb%}" "*{%a\nb%}*" "*'x'*"
    "a{a=\"[x](u)" "{%[x](u)" "[<x:y](z)>" "x{a=v {*x*} {y"
    "[[{a=x {q *_x_*" "[](![" "a\\\n b" "a\\*" ":A_b+-9:...--"
    "[[{a=x *x* `c`{c=d $`m`{" "*中_😀_文*" "{'a'}{'b" "{*a*}{.x}"
    "{k=\"x\"}`x`{=html}" "[*x*]{.cls}" "**x*{.a} _z_*")
  "Targeted examples outside the exhaustive alphabets.")

(defun djot-fv-inline-generate (next _index)
  "Join up to 24 mixed tokens drawn with NEXT for sample _INDEX."
  (let ((tokens ["x" "中" "\n" " " "*" "_" "^" "~" "'" "\"" "[" "]"
                 "{" "}" "{_" "_}" "{+" "{%" "{a=\"" "{.b}" "\\"
                 "![x" "[^n]" "](" "](u)" "][" "][]" "(" ")" "`" "$`"
                 ":x:" "--" "..." "<s:u>" "{-" "-}" "**" "x*" "*x"])
        (doc ""))
    (dotimes (_ (1+ (funcall next 24)) doc)
      (setq doc (concat doc (aref tokens (funcall next (length tokens))))))))

(defun djot-fv--inline-batch (depth samples)
  "Check short words through DEPTH and SAMPLES generated inputs."
  (let ((stats (make-hash-table)) (words 0) (edges 0))
    (cl-labels ((test (doc)
                  (when-let* ((failure (djot-fv-inline-check doc stats)))
                    (signal 'djot-fv-failure
                            (list :input doc :failure failure))))
                (visit (doc alphabet)
                  (test doc)
                  (cl-incf words)
                  (when (< (length doc) depth)
                    (dolist (c alphabet)
                      (visit (concat doc (string c)) alphabet)))))
      (mapc #'test djot-fv--inline-examples)
      (dolist (base '("" "*x*" "[a](u)" "{-x-}" "文"))
        (dolist (edge '("!" "-" "." ".." ":"))
          (cl-incf edges)
          (test (concat base edge))))
      (dolist (alphabet '("x*_ '\"" "x[]{}*" "x`\\$[]"))
        (visit "" (string-to-list alphabet))))
    (djot-fv-check 'inline 270503 samples #'djot-fv-inline-generate
                   (lambda (doc) (djot-fv-inline-check doc stats)))
    (let ((required '(search child pop gap bracket brace reuse-hit reuse-eof
                             with-links ?! ?- ?. ?:)))
      (dolist (key required)
        (ert-info ((format "Missing dispatch probe %S" key))
          (should (> (gethash key stats 0) 0))))
      (should (= (gethash 'child stats) (gethash 'pop stats)))
      (list :words words :examples (length djot-fv--inline-examples)
            :edges edges :samples samples
            :counts (mapcar (lambda (k)
                              (cons (if (integerp k) (string k) k)
                                    (gethash k stats)))
                            required)))))

(ert-deftest djot-fv-inline-dispatch ()
  "Check bounded dispatch, cache reuse, frames and observer ranges."
  (djot-fv--inline-batch 3 128))

(defun djot-fv-inline-check-full ()
  "Extend the three FV2 alphabets to five characters per word."
  (princ (format "FV2 dispatch %S\n" (djot-fv--inline-batch 5 4096))))

(provide 'djot-fv-inline)
;;; djot-fv-inline.el ends here
