;;; djot-invariants.el --- Invariant tests for djot -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Property and invariant tests that check `djot.el', `djot-html.el', and
;; `djot-incremental.el' without an external reference parser:
;;   1. Event stream & Pass 1 IR structural well-formedness.
;;   2. Fast-path vs forced-slow-path equivalence (inline and block Pass 1).
;;   3. ASCII vs forced-multibyte equivalence.
;;   4. Full 4-callback observer non-interference, bounds, and `smap' raw
;;      source-offset & opening-character accuracy.
;;   5. Pull vs full parse, HTML pipeline equivalence, HTML tag balance,
;;      partial-pull HTML resume, and incremental buffer source paths.
;;   6. Metamorphic invariants (LF/CRLF, leading blanks, EOF newline,
;;      propertized input, determinism).
;;   7. Deep-nesting stack safety and pair-index call-count bounds.
;;   8. Randomized incremental edit equivalence (`djot-buffer-events',
;;      `djot-block-at-point', `djot-source-path-at-point', `djot--headings',
;;      `djot--link-at-point', snapshot immutability, undo, batching, and
;;      narrowing).

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'json)
(require 'djot)
(require 'djot-html)
(require 'djot-incremental)
(require 'djot-mode)

(defconst djot-inv--root
  (expand-file-name ".." (file-name-directory
                          (or load-file-name buffer-file-name)))
  "Repository root relative to this test file.")

(defconst djot-inv--container-kinds
  '(section heading paragraph blockquote div list list-item
    term definition
    code-block table caption table-row table-cell
    footnote-section footnote-item
    emphasis strong superscript subscript insert delete mark
    span code inline-math display-math link image)
  "Valid container kinds in `(start KIND META)' / `(end KIND)'.")

(defconst djot-inv--leaf-tags
  '(str softbreak hardbreak non-breaking-space thematic-break
    footnote-ref symbol raw-inline raw-block
    left-single-quote right-single-quote
    left-double-quote right-double-quote
    en-dash em-dash ellipses)
  "Valid non-container event tags.")

(defun djot-inv--has-text-props-p (str)
  "Return non-nil if STR carries any text properties."
  (and (> (length str) 0)
       (or (text-properties-at 0 str)
           (next-property-change 0 str))))

(defun djot-inv--check-attrs (attrs)
  "Return an error string if ATTRS alist is malformed, else nil."
  (if (not (listp attrs))
      (format "attrs not list: %S" attrs)
    (let ((seen nil)
          (err nil))
      (dolist (pair attrs)
        (unless err
          (cond
           ((not (and (consp pair) (stringp (car pair)) (stringp (cdr pair))))
            (setq err (format "bad attr pair: %S" pair)))
           ((or (djot-inv--has-text-props-p (car pair))
                (djot-inv--has-text-props-p (cdr pair)))
            (setq err (format "attr has text props: %S" pair)))
           ((member (car pair) seen)
            (setq err (format "duplicate attr key %S" (car pair))))
           (t (push (car pair) seen)))))
      err)))

(defun djot-inv--check-event-meta (meta)
  "Check container META plist or attribute alist; return error string or nil."
  (cond
   ((null meta) nil)
   ((and (consp meta) (keywordp (car meta)))
    (let ((attrs (plist-get meta :attrs)))
      (when attrs (djot-inv--check-attrs attrs))))
   (t (djot-inv--check-attrs meta))))

(defun djot-inv--check-events (events)
  "Check EVENTS well-formedness.
Return `(ok . FOOTNOTE-REF-COUNT)' on success, or an error string."
  (let ((stack nil)
        (err nil)
        (fn-refs 0))
    (dolist (ev events)
      (unless err
        (cond
         ((not (consp ev))
          (setq err (format "non-cons event: %S" ev)))
         ((eq (car ev) 'start)
          (let ((kind (nth 1 ev))
                (meta (nth 2 ev)))
            (cond
             ((not (= (length ev) 3))
              (setq err (format "bad start arity: %S" ev)))
             ((not (memq kind djot-inv--container-kinds))
              (setq err (format "unknown container kind: %S" kind)))
             ((setq err (djot-inv--check-event-meta meta)))
             (t (push kind stack)))))
         ((eq (car ev) 'end)
          (let ((kind (nth 1 ev)))
            (cond
             ((not (= (length ev) 2))
              (setq err (format "bad end arity: %S" ev)))
             ((null stack)
              (setq err (format "unexpected end %S on empty stack" kind)))
             ((not (eq (car stack) kind))
              (setq err (format "mismatched end %S (expected %S)"
                                kind (car stack))))
             (t (pop stack)))))
         ((eq (car ev) 'str)
          (let ((txt (nth 1 ev)))
            (cond
             ((not (and (= (length ev) 2) (stringp txt)))
              (setq err (format "bad str event: %S" ev)))
             ((djot-inv--has-text-props-p txt)
              (setq err (format "str has text props: %S" txt))))))
         ((eq (car ev) 'footnote-ref)
          (setq fn-refs (1+ fn-refs))
          (unless (and (<= 2 (length ev) 3) (stringp (nth 1 ev)))
            (setq err (format "bad footnote-ref: %S" ev)))
          (when (and (not err) (nth 2 ev))
            (setq err (djot-inv--check-attrs (nth 2 ev)))))
         ((memq (car ev) djot-inv--leaf-tags) nil)
         (t (setq err (format "unknown event tag: %S" ev))))))
    (cond
     (err err)
     (stack (format "unclosed containers at EOF: %S" stack))
     (t (cons 'ok fn-refs)))))

(defun djot-inv--check-ir (str)
  "Verify Pass 1 IR bounds and open/close pairing on STR.
Return nil on success or an error string."
  (let* ((res (djot--block-parse str))
         (blocks (car res))
         (len (length str))
         (n (length blocks))
         (stack nil)
         (err nil))
    (dotimes (i n)
      (unless err
        (let* ((ir (aref blocks i))
               (kind (djot--ir-kind ir))
               (beg (djot--ir-beg ir))
               (end (djot--ir-end ir))
               (eidx (djot--ir-end-idx ir)))
          (cond
           ((not (and (integerp beg) (integerp end)
                      (<= 0 beg) (<= beg end) (<= end len)))
            (setq err (format "IR[%d] %S bad bounds %S..%S (len=%d)"
                              i kind beg end len)))
           ((memq kind '(open-div open-blockquote open-list
                                  open-list-item open-definition))
            (let ((close-kind
                   (pcase kind
                     ('open-div 'close-div)
                     ('open-blockquote 'close-blockquote)
                     ('open-list 'close-list)
                     ('open-list-item 'close-list-item)
                     ('open-definition 'close-definition))))
              (if (not (and (integerp eidx) (< i eidx) (< eidx n)
                            (eq (djot--ir-kind (aref blocks eidx))
                                close-kind)))
                  (setq err (format "IR[%d] %S bad end-idx=%S"
                                    i kind eidx))
                (push (cons close-kind eidx) stack))))
           ((memq kind '(close-div close-blockquote close-list
                                   close-list-item close-definition))
            (if (or (null stack)
                    (not (eq (caar stack) kind))
                    (not (eq (cdar stack) i)))
                (setq err (format "IR[%d] unexpected %S (top %S)"
                                  i kind (car stack)))
              (pop stack)))))))
    (cond
     (err err)
     (stack (format "unclosed IR stack: %S" stack))
     (t nil))))

(defun djot-inv--parse-slow (str)
  "Parse STR with inline fast paths disabled.
Full `defsubst' interception applies when `djot.el' is interpreted."
  (let ((orig-make-istate (symbol-function 'djot--make-istate))
        (orig-read-verbatim (symbol-function 'djot--read-verbatim))
        (orig-read-math (symbol-function 'djot--read-math)))
    (cl-letf (((symbol-function 'djot--plain-delimiter-close)
               (lambda (&rest _) nil))
              ((symbol-function 'djot--plain-close)
               (lambda (&rest _) nil))
              ((symbol-function 'djot--plain-destination)
               (lambda (&rest _) nil))
              ((symbol-function 'djot--plain-label-suffix)
               (lambda (&rest _) nil))
              ((symbol-function 'djot--inline-unbraced-p)
               (lambda (&rest _) nil))
              ((symbol-function 'djot--make-istate)
               (lambda (s ctx beg len in-fn ref-fn smap)
                 (let ((st (funcall orig-make-istate
                                    s ctx beg len in-fn ref-fn smap)))
                   (setf (djot--istate-pairs st)
                         (djot--inline-pairs s beg len))
                   st)))
              ((symbol-function 'djot--read-verbatim)
               (lambda (s open limit events pairs &optional in-fn smap)
                 (funcall orig-read-verbatim
                          s open limit events
                          (or pairs (djot--inline-pairs s 0 limit))
                          in-fn smap)))
              ((symbol-function 'djot--read-math)
               (lambda (s pos end pairs &optional in-fn smap)
                 (funcall orig-read-math
                          s pos end
                          (or pairs (djot--inline-pairs s 0 end))
                          in-fn smap))))
      (djot-parse str))))

(defun djot-inv--block-parse-slow (src)
  "Mirror `djot--block-parse' on SRC bypassing the top-level fast path."
  (let* ((len (length src))
         (mb (> (string-bytes src) len))
         (no-lf (and (> len 0) (not (eq (aref src (1- len)) ?\n))))
         (links (make-hash-table :test #'equal :size 16))
         (notes (make-hash-table :test #'equal :size 8))
         (used-ids (make-hash-table :test #'equal :size 16))
         (out (cons 0 nil))
         (doc-scope (djot--make-fn-scope :direct notes :links links))
         (doc (djot--make-cframe :kind 'doc :out out :extra doc-scope))
         (cstack (make-vector 16 nil))
         (bs (djot--make-bstate
              :src src :len len :cstack cstack :cdepth 1
              :next-pos 0 :used-ids used-ids :note-depth 0
              :multibyte-p mb :no-lf no-lf :observer nil))
         (pos 0))
    (aset cstack 0 doc)
    (while (< pos len)
      (let* ((nl (string-search "\n" src pos))
             (raw-end (or nl len))
             (line-end (if (and nl (> raw-end pos)
                                (eq (aref src (1- raw-end)) ?\r))
                           (1- raw-end) raw-end))
             (next-pos (if nl (1+ nl) len)))
        (setf (djot--bstate-next-pos bs) next-pos)
        (djot--pass1-process-line bs pos line-end)
        (setq pos (djot--bstate-next-pos bs))))
    (djot--pass1-unwind-to bs 1)
    (when-let* ((nested (djot--fn-scope-nested doc-scope)))
      (djot--pass1-merge-notes nested notes nil))
    (let* ((ctx (djot--make-ctx :links links :footnotes notes
                                :used-ids used-ids :src src
                                :no-final-lf no-lf :observer nil))
           (blocks (vconcat (nreverse (cdr out)))))
      (when (djot--bstate-headings bs)
        (djot--resolve-pass1-headings (djot--bstate-headings bs) ctx))
      (cons blocks ctx))))

(defun djot-inv--expected-inline-chars (kind)
  "Return legal raw opening characters for inline observer KIND, or nil."
  (pcase kind
    ('emphasis '(?_ ?\{))
    ('strong '(?* ?\{))
    ('superscript '(?^ ?\{))
    ('subscript '(?~ ?\{))
    ((or 'insert 'delete 'mark 'attributes 'comment) '(?\{))
    ((or 'code 'raw-inline) '(?`))
    ((or 'inline-math 'display-math) '(?$))
    ('link '(?\[ ?<))
    ('image '(?!))
    ((or 'span 'footnote-ref) '(?\[))
    ('escape '(?\\))
    ('dashes '(?-))
    ('ellipses '(?.))
    ('symbol '(?:))
    ((or 'left-single-quote 'right-single-quote) '(?' ?\{))
    ((or 'left-double-quote 'right-double-quote) '(?\" ?\{))
    (_ nil)))

(defun djot-inv--expected-block-chars (kind)
  "Return legal raw opening characters for block observer KIND, or nil."
  (pcase kind
    ('heading '(?#))
    ('code '(?` ?~))
    ('div '(?:))
    ('blockquote '(?>))
    ((or 'link-def 'footnote-def) '(?\[))
    ('caption '(?^))
    ((or 'attributes 'orphan-attributes 'comment) '(?\{))
    ('table '(?|))
    (_ nil)))

(defun djot-inv--check-observer (str expected-events expected-fn-refs)
  "Verify 4-callback observer invariants and raw `smap' accuracy on STR.
EXPECTED-EVENTS and EXPECTED-FN-REFS come from plain `djot-parse'."
  (let* ((len (length str))
         (err nil)
         (refs nil)
         (obs-fn-refs 0)
         (on-block
          (lambda (kind beg end &optional body close)
            (unless err
              (let* ((start (djot--scan-hspace str beg end))
                     (finish (djot--source-trim-end str start end))
                     (chars (djot-inv--expected-block-chars kind)))
                (cond
                 ((not (and (symbolp kind) (integerp beg) (integerp end)
                            (<= 0 beg) (<= beg end) (<= end len)))
                  (setq err (format "on-block %S bad %S..%S (len=%d)"
                                    kind beg end len)))
                 ((and body (not (and (integerp body)
                                      (<= beg body) (<= body end))))
                  (setq err (format "on-block %S bad body=%S in %d..%d"
                                    kind body beg end)))
                 ((and close (not (and (integerp close)
                                       (<= beg close) (<= close end))))
                  (setq err (format "on-block %S bad close=%S in %d..%d"
                                    kind close beg end)))
                 ((and body close (> body close))
                  (setq err (format "on-block %S body=%d > close=%d"
                                    kind body close)))
                 ((and (> finish start) chars
                       (not (memq (aref str start) chars)))
                  (setq err (format "on-block %S char=%c expected %S"
                                    kind (aref str start) chars)))
                 ((and close (eq kind 'div) (< close len)
                       (not (eq (aref str (djot--scan-hspace str close end))
                                ?:)))
                  (setq err (format "on-block div close=%d not colon" close)))
                 ((and close (eq kind 'code) (< close len)
                       (not (memq (aref str (djot--scan-hspace str close end))
                                  '(?` ?~))))
                  (setq err (format "on-block code close=%d not fence"
                                    close))))))))
         (on-inline
          (lambda (kind text smap b e &optional from to)
            (when (eq kind 'footnote-ref)
              (setq obs-fn-refs (1+ obs-fn-refs)))
            (unless err
              (let* ((tlen (length text))
                     (start (and (< b e) (djot--slice-map-pos smap b)))
                     (finish (and (< b e) (djot--slice-map-end smap text e)))
                     (rfrom (and from (djot--slice-map-end smap text from)))
                     (rto (and to (djot--slice-map-pos smap to)))
                     (chars (djot-inv--expected-inline-chars kind)))
                (cond
                 ((not (and (symbolp kind) (stringp text)
                            (integerp b) (integerp e)
                            (<= 0 b) (<= b e) (<= e tlen)))
                  (setq err (format "on-inline %S bad %S..%S (tlen=%d)"
                                    kind b e tlen)))
                 ((and from (not (and (integerp from)
                                      (<= b from) (<= from e))))
                  (setq err (format "on-inline %S bad from=%S in %d..%d"
                                    kind from b e)))
                 ((and to (not (and (integerp to)
                                    (<= (or from b) to) (<= to e))))
                  (setq err (format "on-inline %S bad to=%S in %d..%d"
                                    kind to b e)))
                 ((and (< b e) (or (null start) (null finish)))
                  (setq err (format "on-inline %S null smap %d..%d" kind b e)))
                 ((and (< b e)
                       (not (and (<= 0 start) (< start finish)
                                 (<= finish len))))
                  (setq err (format "on-inline %S bad raw %d..%d (len=%d)"
                                    kind start finish len)))
                 ((and (< b e) rfrom
                       (not (and (<= start rfrom) (<= rfrom finish))))
                  (setq err (format "on-inline %S raw from=%d out of %d..%d"
                                    kind rfrom start finish)))
                 ((and (< b e) rto
                       (not (and (<= (or rfrom start) rto)
                                 (<= rto finish))))
                  (setq err (format "on-inline %S raw to=%d out of %d..%d"
                                    kind rto start finish)))
                 ((and (< b e) chars (not (memq (aref str start) chars)))
                  (setq err (format "on-inline %S raw[%d]=%c expected %S"
                                    kind start (aref str start) chars))))))))
         (on-def
          (lambda (table key source pos)
            (unless err
              (cond
               ((not (and (or (hash-table-p table) (eq table 'heading))
                          (stringp key)))
                (setq err (format "on-def bad table/key: %S %S" table key)))
               ((and (stringp source)
                     (not (and (integerp pos) (<= 0 pos) (<= pos len))))
                (setq err (format "on-def bad pos=%S (len=%d)" pos len)))
               ((and (not (stringp source)) (not (hash-table-p source)))
                (setq err (format "on-def bad source=%S" source)))))))
         (on-ref
          (lambda (text _smap beg end cell)
            (unless err
              (let ((tlen (length text)))
                (if (not (and (integerp beg) (integerp end)
                              (<= 0 beg) (<= beg end) (<= end tlen)
                              (consp cell)))
                    (setq err (format "on-ref bad args %S..%S" beg end))
                  (push cell refs))))))
         (obs (djot--make-observer on-block on-inline on-def on-ref))
         (parser (djot--make-parser str nil obs))
         (obs-events nil)
         ev)
    (while (setq ev (djot-parser-next parser))
      (push ev obs-events))
    (setq obs-events (nreverse obs-events))
    (unless err
      (dolist (cell refs)
        (unless (or err (and (consp (car cell))
                             (memq (caar cell) '(start footnote-ref))))
          (setq err (format "on-ref unresolved cell: %S" (car cell))))))
    (cond
     (err err)
     ((not (equal obs-events expected-events))
      "observer altered event stream")
     ((not (= obs-fn-refs expected-fn-refs))
      (format "observer footnote-ref count=%d != events=%d"
              obs-fn-refs expected-fn-refs))
     (t nil))))

(defun djot-inv--check-html-balance (html ev)
  "Check HTML tag nesting balance when EV has no raw HTML."
  (let ((has-raw nil))
    (dolist (e ev)
      (when (memq (car e) '(raw-block raw-inline))
        (setq has-raw t)))
    (unless has-raw
      (let ((pos 0)
            (len (length html))
            (stack nil)
            (void '("hr" "br" "img" "input"))
            (err nil))
        (while (and (not err) (< pos len)
                    (string-match
                     "<\\(/?\\)\\([a-z0-9]+\\)\\(?:[ \t\n][^>]*\\)?>"
                     html pos))
          (let ((closing (not (string-empty-p (match-string 1 html))))
                (tag (match-string 2 html)))
            (setq pos (match-end 0))
            (cond
             ((member tag void) nil)
             (closing
              (if (or (null stack) (not (equal (car stack) tag)))
                  (setq err (format "HTML mismatch </%s> stack=%S" tag stack))
                (pop stack)))
             (t (push tag stack)))))
        (cond
         (err err)
         (stack (format "HTML unclosed tags: %S" stack))
         (t nil))))))

(defun djot-inv--check-html-resume (str ev)
  "Check HTML resumption on STR after prefixes chosen by the length of EV."
  (let ((n (length ev))
        (err nil))
    (when (> n 1)
      (dolist (k (delete-dups (list 1 (min 3 (1- n)) (/ n 2) (1- n))))
        (unless err
          (condition-case exc
              (let ((p (djot-parser-create str)))
                (dotimes (_ k) (djot-parser-next p))
                (unless (stringp (djot-events-to-html p))
                  (setq err (format "resume k=%d returned non-string" k))))
            (error (setq err (format "resume k=%d signaled: %s"
                                     k (error-message-string exc))))))))
    err))

(defun djot-inv--check-incremental (str ev)
  "Compare cached events for STR with EV and check nested source paths."
  (with-temp-buffer
    (insert str)
    (let ((err nil))
      (condition-case exc
          (progn
            (unless (equal (djot-buffer-events) ev)
              (setq err "djot-buffer-events != djot-parse"))
            (unless err
              (let* ((pmax (point-max))
                     (step (max 1 (/ (max 1 pmax) 25)))
                     (pt (point-min)))
                (while (and (not err) (<= pt pmax))
                  (goto-char pt)
                  (let ((path (djot-source-path-at-point))
                        (prev-beg nil)
                        (prev-end nil))
                    (dolist (node path)
                      (unless err
                        (let ((b (plist-get node :beg))
                              (e (plist-get node :end)))
                          (cond
                           ((not (and (integerp b) (integerp e)
                                      (<= (point-min) b) (<= b e)
                                      (<= e pmax)))
                            (setq err (format "pt=%d bad span %S" pt node)))
                           ((and prev-beg
                                 (not (and (<= prev-beg b) (<= e prev-end))))
                            (setq err (format "pt=%d non-nested %S" pt node)))
                           (t (setq prev-beg b prev-end e)))))))
                  (setq pt (+ pt step))))))
        (error (setq err (format "incremental signaled: %s"
                                 (error-message-string exc)))))
      err)))

(defun djot-inv--eof-newline-exempt-p (str)
  "Return non-nil if adding a final LF to STR may affect its parse.
Unclosed code blocks omit the final newline without EOF LF, a trailing
backslash followed by spaces is a non-breaking space without LF vs a
hardbreak with LF, and a trailing bare CR becomes CRLF when LF is added."
  (or (eq (aref str (1- (length str))) ?\r)
      (string-match-p "\\\\[ \t]+\\'" str)
      (let ((ir (car (djot--block-parse str)))
            (unclosed nil))
        (dotimes (i (length ir))
          (let ((node (aref ir i)))
            (when (and (eq (djot--ir-kind node) 'code)
                       (not (djot--code-meta-closed-p (djot--ir-meta node))))
              (setq unclosed t))))
        unclosed)))

(defun djot-inv--check-document (str &optional check-slow check-inc)
  "Run all oracle-free invariants on STR.
When CHECK-SLOW is non-nil, compare against forced-slow inline parsing.
When CHECK-INC is non-nil, also check buffer cache and source paths.
Return nil on success or `(INVARIANT-NAME . DETAIL)'."
  (condition-case exc
      (let* ((ev (djot-parse str))
             (ev-chk (djot-inv--check-events ev)))
        (if (stringp ev-chk)
            (cons 'events-wf ev-chk)
          (let* ((fn-refs (cdr ev-chk))
                 (ir-err (djot-inv--check-ir str))
                 (html (and (not ir-err) (djot-render-html str))))
            (cond
             (ir-err (cons 'ir-wf ir-err))
             ((not (equal ev (djot-parse str)))
              (cons 'determinism "second djot-parse differed"))
             ((let* ((p (djot-parser-create str))
                     (pulled nil)
                     e)
                (while (setq e (djot-parser-next p))
                  (push e pulled))
                (or (not (equal (nreverse pulled) ev))
                    (not (null (djot-parser-next p)))))
              (cons 'pull-vs-full "pull parser differed or non-nil EOF"))
             ((let ((h2 (djot-events-to-html ev))
                    (h3 (djot-events-to-html (djot-parser-create str))))
                (not (and (stringp html) (equal html h2) (equal html h3))))
              (cons 'html-pipeline "render-html / events-to-html differed"))
             ((let ((herr (djot-inv--check-html-balance html ev)))
                (when herr (cons 'html-balance herr))))
             ((let ((rerr (djot-inv--check-html-resume str ev)))
                (when rerr (cons 'html-resume rerr))))
             ((and (> (length str) 0)
                   (not (equal (djot-parse (propertize (copy-sequence str)
                                                       'face 'bold))
                               ev)))
              (cons 'text-props "propertized input differed"))
             ((let ((oerr (djot-inv--check-observer str ev fn-refs)))
                (when oerr (cons 'observer oerr))))
             ((and (= (string-bytes str) (length str))
                   (not (equal (djot-parse (concat "{% \u4e2d %}\n\n" str))
                               ev)))
              (cons 'ascii-vs-multibyte "multibyte prefix changed events"))
             ((and (not (string-search "\r" str))
                   (string-search "\n" str)
                   (not (equal (djot-parse
                                (replace-regexp-in-string
                                 "\n" "\r\n" str t t))
                               ev)))
              (cons 'lf-vs-crlf "CRLF conversion changed events"))
             ((not (equal (djot-parse (concat "\n\n" str)) ev))
              (cons 'leading-blanks "leading blank lines changed events"))
             ((and (> (length str) 0)
                   (not (eq (aref str (1- (length str))) ?\n))
                   (not (djot-inv--eof-newline-exempt-p str))
                   (not (equal (djot-parse (concat str "\n")) ev)))
              (cons 'eof-newline "appending final LF changed events"))
             ((let* ((slow-parsed (djot-inv--block-parse-slow str))
                     (slow-p (djot--make-parser str slow-parsed))
                     (slow-ev nil)
                     e)
                (while (setq e (djot-parser-next slow-p))
                  (push e slow-ev))
                (not (equal (nreverse slow-ev) ev)))
              (cons 'block-fast-vs-slow "top-level block fast path differed"))
             ((and check-slow
                   (not (equal (djot-inv--parse-slow str) ev)))
              (cons 'fast-vs-slow "inline fast path differed from slow path"))
             ((and check-inc
                   (let ((ierr (djot-inv--check-incremental str ev)))
                     (when ierr (cons 'incremental ierr)))))
             (t nil)))))
    (error (cons 'signal (error-message-string exc)))))

(defun djot-inv--collect-spec-docs ()
  "Return all input documents from `spec/djot.js/test/*.test'."
  (let ((dir (expand-file-name "spec/djot.js/test" djot-inv--root))
        (docs nil))
    (dolist (file (sort (directory-files dir t "\\.test\\'") #'string<))
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8))
          (insert-file-contents file))
        (goto-char (point-min))
        (while (re-search-forward "^\\(`\\{3,\\}\\)\\([^`\n]*\\)\n" nil t)
          (let ((fence (match-string 1))
                (start (point)))
            (when (re-search-forward (concat "^" (regexp-quote fence) "$")
                                     nil t)
              (let* ((body (buffer-substring start (match-beginning 0)))
                     (sep (string-match "^\\.\n" body)))
                (when sep
                  (push (substring body 0 sep) docs))))))))
    (nreverse docs)))

(defun djot-inv--generate-fuzz (count seed)
  "Generate COUNT deterministic block+inline Djot documents from SEED."
  (let* ((state seed)
         (next-int (lambda (bound)
                     (setq state (logand (+ (* state 1103515245) 12345)
                                         #x7fffffff))
                     (% state bound)))
         (pick (lambda (vec) (aref vec (funcall next-int (length vec)))))
         (prefixes
          ["" " " "  " "   " "\t" "> " "> > " "- " "* " "+ " "1. " "a) "
           "- [x] " ": " "[^n]: " "[^m]: " "# " "## " "::: " "::: warn"
           "::::" "```" "``` lang" "~~~" "| " "^ " "[r]: " "[x]: "
           "{#a .b}" "{.c\n .d}" "{% c %}" "---" "***"])
         (inlines
          ["abc" "a b" "\u4e2d\u6587" "*a*" "_b_" "^c^" "~d~"
           "{_e_}" "{*f*}" "{+g+}" "{-h-}" "{=i=}"
           "`code`" "`` `x` ``" "`x`{_k=v}_}" "$`x`{_k=v}_}" "$$`y`"
           "*a*{_k=v} b _}" "[a]{_k=v} b _}" "[a](u)" "[a](u){.c}"
           "[a][r]" "[a][]" "![img](u)" "![[^n]](u)" "![^n](u)"
           "[^n]" "[^m]" "'q'" "\"dq\"" "{'q'}" "{\"dq\"}" "don't"
           "a--b" "a---b" "a...b" ":sym:" "<https://a.b>" "<a@b.c>"
           "\\*" "\\\\" "\\ " "\\\n" "a\\|" "|a\\|b|" "|a\\\\|b|"
           "|a\\`b | c\\`d|" "|a\\ |" "|a\\\\ |" "|---|---:|"
           "[[[[" "]]]]" "{{{{" "}}}}" "(*_[" "a{_x=1}" "a{-x=1}"
           "a{% c %}b" "" "   "])
         (seps [" " "" "|"])
         (blanks ["" " " "  "])
         (docs nil))
    (dotimes (_ count)
      (let ((nlines (1+ (funcall next-int 10)))
            (lines nil))
        (dotimes (_ nlines)
          (if (< (funcall next-int 10) 2)
              (push (funcall pick blanks) lines)
            (let ((p (funcall pick prefixes))
                  (sep (funcall pick seps))
                  (k (1+ (funcall next-int 4)))
                  (parts nil))
              (dotimes (_ k)
                (push (funcall pick inlines) parts))
              (push (concat p (mapconcat #'identity (nreverse parts) sep))
                    lines))))
        (let ((doc (mapconcat #'identity (nreverse lines) "\n")))
          (when (= (funcall next-int 2) 0)
            (setq doc (concat doc "\n")))
          (push doc docs))))
    (nreverse docs)))

(ert-deftest djot-invariants-spec ()
  "All upstream Djot spec examples satisfy every parser and HTML invariant."
  (let ((docs (djot-inv--collect-spec-docs))
        (idx 0))
    (should (> (length docs) 250))
    (dolist (doc docs)
      (setq idx (1+ idx))
      (let ((fail (djot-inv--check-document doc t t)))
        (ert-info ((format "spec #%d: %S" idx doc))
          (should-not fail))))))

(ert-deftest djot-invariants-fuzz ()
  "Seeded block+inline grammar fuzz inputs satisfy all parser invariants."
  (let ((docs (djot-inv--generate-fuzz 150 20261219))
        (idx 0))
    (dolist (doc docs)
      (setq idx (1+ idx))
      (let ((fail (djot-inv--check-document doc t (<= idx 50))))
        (ert-info ((format "fuzz #%d: %S" idx doc))
          (should-not fail))))))

(ert-deftest djot-invariants-stack-safety ()
  "Deep container, inline, and footnote nesting stays iterative."
  (let ((cases
         (list
          (cons "blockquotes-150"
                (concat (apply #'concat (make-list 150 "> ")) "hi\n"))
          (cons "lists-150"
                (let ((parts nil))
                  (dotimes (i 150)
                    (push (concat (make-string (* i 2) ?\s) "- a\n") parts))
                  (apply #'concat (nreverse parts))))
          (cons "divs-150"
                (concat (apply #'concat (make-list 150 ":::\n"))
                        "hi\n"
                        (apply #'concat (make-list 150 ":::\n"))))
          (cons "emph-150"
                (concat (make-string 150 ?_) "x" (make-string 150 ?_)))
          (cons "braced-emph-150"
                (concat (apply #'concat (make-list 150 "{_"))
                        "x"
                        (apply #'concat (make-list 150 "_}"))))
          (cons "brackets-150"
                (concat (make-string 150 ?\[) "x"
                        (apply #'concat (make-list 150 "](u)"))))
          (cons "parens-150"
                (concat "[a](" (make-string 150 ?\() "u"
                        (make-string 150 ?\)) ")"))
          (cons "footnotes-chain-80"
                (let ((parts (list "[^f0]\n\n")))
                  (dotimes (i 80)
                    (push (format "[^f%d]: see [^f%d]\n\n" i (1+ i)) parts))
                  (push "[^f80]: end\n" parts)
                  (apply #'concat (nreverse parts)))))))
    (dolist (case cases)
      (ert-info ((car case))
        (let ((max-lisp-eval-depth 250))
          (let ((ev (djot-parse (cdr case))))
            (should (consp (djot-inv--check-events ev)))
            (should (stringp (djot-events-to-html ev)))))))))

(ert-deftest djot-invariants-pair-index-bounds ()
  "Adversarial inline runs build `djot--inline-pairs' at most once."
  (let ((orig (symbol-function 'djot--inline-pairs))
        (cases
         (list
          (cons "ambig-verbatim"
                (cons 1 (apply #'concat (make-list 200 "`a`{_k=v} "))))
          (cons "ambig-math"
                (cons 1 (apply #'concat (make-list 200 "$`a`{_k=v} "))))
          (cons "ambig-delimiter"
                (cons 1 (apply #'concat (make-list 200 "*a*{_k=v} "))))
          (cons "unclosed-bracket"
                (cons 0 (apply #'concat (make-list 200 "[a "))))
          (cons "unclosed-brace"
                (cons 0 (apply #'concat (make-list 200 "{a "))))
          (cons "unclosed-star"
                (cons 1 (apply #'concat (make-list 200 "*a "))))
          (cons "unclosed-underscore"
                (cons 1 (apply #'concat (make-list 200 "_a ")))))))
    (dolist (entry cases)
      (let* ((name (car entry))
             (max-calls (cadr entry))
             (input (cddr entry))
             (calls 0))
        (cl-letf (((symbol-function 'djot--inline-pairs)
                   (lambda (str start end)
                     (setq calls (1+ calls))
                     (funcall orig str start end))))
          (let ((ev (djot-parse input)))
            (ert-info ((format "%s: calls=%d max=%d" name calls max-calls))
              (should (consp (djot-inv--check-events ev)))
              (should (<= calls max-calls)))))))))

(defconst djot-inv--inc-seeds
  (list
   (concat "# Title\n\nFirst *para* with [ref][r] and [^n].\n\n"
           "{.note\n #p2}\nSecond para.\n\n"
           "[r]: https://example.com\n\n[^n]: Footnote body.\n")
   (concat "- {.cls}\n  tight item\n-\ttab item\n- [ ]\ttask item\n\n"
           "1.\tfirst\n2.\tsecond\n")
   (concat ": term one\n\n  def para\n\n: - nested item\n: # Head\n"
           ": ```\n  code\n  ```\n")
   (concat "> quote line 1\n> quote line 2\n>\n> > nested\n\n"
           "::: warn\ninside div\n:::\n")
   (concat "| a | b |\n|---|---:|\n| 1 | 2 |\n^ table cap\n\n"
           "``` elisp\n(list 1 2)\n```\n\n~~~ py\nx = 1\n~~~\n")
   (concat "Alpha\n\nBeta\n\nGamma\n\nDelta\n")
   (concat "\u4e2d\u6587\u6bb5\u843d *emph* `code`\n\n"
           "- \u9879\u76ee\u4e00\n- \u9879\u76ee\u4e8c\n")
   (concat "[^a] and [^b]\n\n[^b]: second\n\n[^a]: first\n")
   (concat "# One\n\nP1 [u](https://ex.org) [h](#Two)\n\n"
           "- a\n- b\n\n> q1\n> q2\n\n## Two\n\n"
           "| x | y |\n|---|---|\n| 1 | 2 |\n\n"
           "``` elisp\n(+ 1 2)\n```\n\n: t\n\n  d\n\n"
           "P2 <https://a.b> [^n]\n\n[^n]: note\n")
   "")
  "Hand-crafted seed documents exercising all incremental cache rules.")

(defun djot-inv--fresh-queries (str points focus &optional check-nav)
  "Return fresh incremental results for POINTS and plain results at FOCUS.
Returns `(INC-LIST PLAIN-BLK PLAIN-PATH HEADS HEADS-END PLAIN-LINK)' for STR.
HEADS, HEADS-END, and PLAIN-LINK are populated when CHECK-NAV is non-nil."
  (let ((inc nil)
        (plain-blk nil)
        (plain-path nil)
        (heads nil)
        (heads-end nil)
        (plain-link nil))
    (with-temp-buffer
      (insert str)
      (djot-incremental-mode 1)
      (dolist (pt points)
        (goto-char pt)
        (push (cons (djot-block-at-point) (djot-source-path-at-point)) inc))
      (djot-incremental-mode -1)
      (goto-char focus)
      (setq plain-blk (djot-block-at-point)
            plain-path (djot-source-path-at-point))
      (when check-nav
        (setq heads (djot--headings nil)
              heads-end (djot--headings t)
              plain-link (djot--link-at-point))))
    (list (nreverse inc) plain-blk plain-path heads heads-end plain-link)))

(defun djot-inv--sample-points (focus pmax)
  "Return sorted unique buffer positions around FOCUS within 1..PMAX."
  (let ((raw (list 1
                   (max 1 (min pmax (1- focus)))
                   (max 1 (min pmax focus))
                   (max 1 (min pmax (1+ focus)))
                   (max 1 (min pmax (/ (1+ pmax) 2)))
                   pmax)))
    (delete-dups (sort raw #'<))))

(defun djot-inv--check-inc-edit-session (doc steps seed)
  "Check edits to DOC generated from SEED.
After each of STEPS edits, verify snapshots, `djot-buffer-events',
`djot-block-at-point', `djot-source-path-at-point' and `djot--edit-take-damage'.
Return `(ok . LOCAL-HITS)' on success or an error string."
  (let* ((state (logand seed #x7fffffff))
         (next-int (lambda (bound)
                     (setq state (logand (+ (* state 1103515245) 12345)
                                         #x7fffffff))
                     (% state bound)))
         (pick (lambda (vec) (aref vec (funcall next-int (length vec)))))
         (inline-ins
          ["a" "x" " " "\u4e2d" "word" " *e*" " _i_" " `c`" " [a][r]"
           " [^n]" " {.k}" "\\" "{" "}" "|" "\t"])
         (struct-ins
          ["\n" "\n\n" "\n- " "\n-\t" "\n1. " "\n: " "\n: - " "\n> "
           "\n# H\n" "\n:::\n" "\n```\n" "\n~~~\n" "\n| a | b |\n|---|---|\n"
           "\n^ cap\n" "\n{.cls\n #id}\n" "\n[r]: /u\n" "\n[^n]: fn\n"
           "- {.cls}\n  "])
         (rebuilds 0)
         (target-buf nil)
         (orig-rebuild (symbol-function 'djot--edit-rebuild))
         (err nil))
    (cl-letf (((symbol-function 'djot--edit-rebuild)
               (lambda ()
                 (when (eq (current-buffer) target-buf)
                   (setq rebuilds (1+ rebuilds)))
                 (funcall orig-rebuild))))
      (with-temp-buffer
        (setq target-buf (current-buffer))
        (insert doc)
        (setq buffer-undo-list nil)
        (undo-boundary)
        (djot-incremental-mode 1)
        (let* ((prev-ev (djot-buffer-events))
               (prev-copy (copy-tree prev-ev))
               (step 0))
          (unless (equal prev-ev (djot-parse (buffer-string)))
            (setq err "initial djot-buffer-events != djot-parse"))
          (while (and (not err) (< step steps))
            (setq step (1+ step))
            (let* ((op (funcall next-int 10))
                   (pmax (point-max))
                   (pos (1+ (funcall next-int pmax)))
                   (op-name nil))
              (condition-case exc
                  (progn
                    (cond
                     ;; 0-2: local inline edit (most likely local reparse).
                     ((< op 3)
                      (setq op-name 'insert-inline)
                      (goto-char pos)
                      (insert (funcall pick inline-ins)))
                     ;; 3-4: structural insertion.
                     ((< op 5)
                      (setq op-name 'insert-struct)
                      (goto-char pos)
                      (insert (funcall pick struct-ins)))
                     ;; 5: delete range.
                     ((= op 5)
                      (setq op-name 'delete)
                      (when (> pmax 1)
                        (let* ((beg (1+ (funcall next-int (1- pmax))))
                               (span (1+ (funcall next-int
                                                  (min 16 (- pmax beg))))))
                          (delete-region beg (+ beg span))
                          (setq pos beg))))
                     ;; 6: replace range.
                     ((= op 6)
                      (setq op-name 'replace)
                      (let* ((beg (1+ (funcall next-int pmax)))
                             (rem (- pmax beg))
                             (span (if (> rem 0)
                                       (1+ (funcall next-int (min 12 rem)))
                                     0)))
                        (when (> span 0)
                          (delete-region beg (+ beg span)))
                        (goto-char beg)
                        (insert (funcall pick (if (= (funcall next-int 2) 0)
                                                  inline-ins
                                                struct-ins)))
                        (setq pos beg)))
                     ;; 7: multi-edit batch before querying cache.
                     ((= op 7)
                      (setq op-name 'batch)
                      (dotimes (_ (+ 2 (funcall next-int 3)))
                        (let* ((cur-max (point-max))
                               (p (1+ (funcall next-int cur-max))))
                          (if (and (> cur-max 1) (= (funcall next-int 3) 0))
                              (let* ((b (1+ (funcall next-int (1- cur-max))))
                                     (d (1+ (funcall next-int
                                                     (min 8 (- cur-max b))))))
                                (delete-region b (+ b d))
                                (setq pos b))
                            (goto-char p)
                            (insert (funcall pick inline-ins))
                            (setq pos p)))))
                     ;; 8: undo previous boundary if available.
                     ((= op 8)
                      (setq op-name 'undo)
                      (when (consp buffer-undo-list)
                        (let ((undo-in-progress t))
                          (ignore-errors (primitive-undo 1 buffer-undo-list)))
                        (setq pos (point))))
                     ;; 9: narrowed query/edit then widen.
                     (t
                      (setq op-name 'narrow)
                      (if (< pmax 4)
                          (progn
                            (goto-char pos)
                            (insert (funcall pick inline-ins)))
                        (let* ((a (1+ (funcall next-int (1- pmax))))
                               (b (+ a 1 (funcall next-int (- pmax a)))))
                          (save-restriction
                            (narrow-to-region a b)
                            (let ((sub (buffer-substring-no-properties
                                        (point-min) (point-max))))
                              (unless (equal (djot-buffer-events)
                                             (djot-parse sub))
                                (setq err
                                      (format "step %d narrow events mismatch"
                                              step))))
                            (goto-char (point-min))
                            (insert (funcall pick inline-ins))
                            (setq pos (point)))))))
                    (undo-boundary)
                    (unless err
                      (let* ((cur (buffer-string))
                             (cur-max (point-max))
                             (focus (max 1 (min cur-max pos)))
                             (wake (% step 4))
                             (dmg nil))
                        ;; Interleave which reader wakes the cache first.
                        (pcase wake
                          (0 (setq dmg (djot--edit-take-damage)))
                          (1 (goto-char focus) (djot-block-at-point))
                          (2 (goto-char focus) (djot-source-path-at-point))
                          (_ (djot--headings t)))
                        (unless (= wake 0)
                          (setq dmg (djot--edit-take-damage)))
                        (when (and dmg
                                   (not (and (consp dmg)
                                             (integerp (car dmg))
                                             (integerp (cdr dmg))
                                             (<= 1 (car dmg))
                                             (<= (car dmg) (cdr dmg))
                                             (<= (cdr dmg) cur-max))))
                          (setq err (format "step %d (%S) bad damage %S"
                                            step op-name dmg)))
                        (unless err
                          (let ((ev (djot-buffer-events))
                                (exp (djot-parse cur)))
                            (cond
                             ((not (equal prev-ev prev-copy))
                              (setq err
                                    (format "step %d (%S) mutated old snapshot"
                                            step op-name)))
                             ((not (equal ev exp))
                              (setq err
                                    (format "step %d (%S) events mismatch\n%S"
                                            step op-name cur)))
                             (t
                              (setq prev-ev ev
                                    prev-copy (copy-tree ev))
                              (let* ((check-nav (= (% step 5) 0))
                                     (pts (djot-inv--sample-points
                                           focus cur-max))
                                     (fresh (djot-inv--fresh-queries
                                             cur pts focus check-nav))
                                     (inc-refs (nth 0 fresh))
                                     (plain-blk (nth 1 fresh))
                                     (plain-path (nth 2 fresh)))
                                (when check-nav
                                  (goto-char focus)
                                  (let ((h0 (djot--headings nil))
                                        (h1 (djot--headings t))
                                        (lk (djot--link-at-point)))
                                    (cond
                                     ((not (equal h0 (nth 3 fresh)))
                                      (setq err
                                            (format
                                             "step %d (%S) headings(nil)!=plain"
                                             step op-name)))
                                     ((not (equal h1 (nth 4 fresh)))
                                      (setq err
                                            (format
                                             "step %d (%S) headings(t)!=plain"
                                             step op-name)))
                                     ((not (equal lk (nth 5 fresh)))
                                      (setq err
                                            (format
                                             "step %d (%S) pt=%d link!=plain"
                                             step op-name focus))))))
                                (cl-mapc
                                 (lambda (pt ref)
                                   (unless err
                                     (goto-char pt)
                                     (let ((b (djot-block-at-point))
                                           (p (djot-source-path-at-point)))
                                       (cond
                                        ((not (equal b (car ref)))
                                         (setq err
                                               (format
                                                "step %d (%S) pt=%d blk!=inc"
                                                step op-name pt)))
                                        ((not (equal p (cdr ref)))
                                         (setq err
                                               (format
                                                "step %d (%S) pt=%d path!=inc"
                                                step op-name pt)))
                                        ((and (= pt focus)
                                              (not (equal b plain-blk)))
                                         (setq err
                                               (format
                                                "step %d (%S) pt=%d blk!=plain"
                                                step op-name pt)))
                                        ((and (= pt focus)
                                              (not (equal p plain-path)))
                                         (setq err
                                               (format
                                                "step %d (%S) pt=%d path!=plain"
                                                step op-name pt)))))))
                                 pts inc-refs)))))))))
                (error
                 (setq err (format "step %d (%S) signaled: %s"
                                   step op-name
                                   (error-message-string exc))))))))))
    (or err (cons 'ok (max 0 (- (1+ steps) rebuilds))))))

(ert-deftest djot-invariants-incremental-edits ()
  "Randomized incremental edits match full parse and fresh source paths."
  (let* ((docs (append djot-inv--inc-seeds
                       (djot-inv--generate-fuzz 8 20261220)))
         (idx 0)
         (local-hits 0))
    (dolist (doc docs)
      (setq idx (1+ idx))
      (let ((res (djot-inv--check-inc-edit-session
                  doc 25 (+ 9000 (* idx 131)))))
        (ert-info ((format "inc-doc #%d: %S" idx res))
          (should (consp res)))
        (setq local-hits (+ local-hits (cdr res)))))
    (should (> local-hits 0))))

(ert-deftest djot-invariants-heading-after-attribute-edit ()
  "Editing a continuation must keep distant heading IDs and links current."
  (dolist (doc '("# H\n\np\n{#H}"
                 "[H][]\n\np\n{#H}a\n\n# H"))
    (with-temp-buffer
      (insert doc)
      (djot-incremental-mode 1)
      (let* ((old (djot-buffer-events))
             (saved (prin1-to-string old)))
        (goto-char (point-min))
        (search-forward "}")
        (delete-char -1)
        (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
        (should (equal (prin1-to-string old) saved))))))

(ert-deftest djot-invariants-orphan-id-edit ()
  "A discarded attribute between paragraphs can still reserve a heading ID."
  (dolist (doc '("# H\n\nx\n\n{#H}\n\ny"
                 "[H][]\n\n{#H}\n\ny\n\n# H"
                 "# H\r\n\r\nx\r\n\r\n{#H\r\n .c}\r\n\r\ny"))
    (with-temp-buffer
      (insert doc)
      (djot-incremental-mode 1)
      (let* ((old (djot-buffer-events))
             (saved (prin1-to-string old)))
        (should (string-search "id=\"H-1\"" (djot-events-to-html old)))
        (goto-char (point-min))
        (search-forward "}")
        (delete-char -1)
        (let ((new (djot-buffer-events)))
          (should (equal new (djot-parse (buffer-string))))
          (should (string-search "id=\"H\"" (djot-events-to-html new))))
        (insert "}")
        (should (equal old (djot-buffer-events)))
        (should (equal saved (prin1-to-string old)))))))

(defun djot-inv--all-positions ()
  "Collect the block and source path at every position including EOF."
  (save-excursion
    (cl-loop for pos from (point-min) to (point-max)
             do (goto-char pos)
             collect (cons (djot-block-at-point)
                           (djot-source-path-at-point)))))

(defun djot-inv--edit-snapshot ()
  "Check a small document against a cold buffer and retain its events."
  (let* ((source (buffer-substring-no-properties (point-min) (point-max)))
         (events (djot-buffer-events))
         (print-level nil) (print-length nil)
         (saved (prin1-to-string events))
         (paths (djot-inv--all-positions)))
    (with-temp-buffer
      (insert source)
      (should (equal events (djot-parse source)))
      (should (equal (djot-events-to-html events) (djot-render-html source)))
      (djot-incremental-mode 1)
      (should (equal paths (djot-inv--all-positions))))
    (cons events saved)))

(defun djot-inv--check-snapshots (history)
  "Verify that later edits have not changed the event snapshots in HISTORY."
  (let ((print-level nil) (print-length nil))
    (dolist (old history)
      (should (equal (prin1-to-string (car old)) (cdr old))))))

(ert-deftest djot-invariants-heading-release-id ()
  "A unique heading ID may have been skipped by a different slug counter."
  (dolist (doc '("# a-1\n\n# a\n\n# a\n"
                 "# s-1\n\n# !\n\n# !\n"
                 "# a-2\n\n{#a-1}\n\n# a\n\n# a\n"
                 "# a-1\n\n{#a}\nBody\n\n# a\n"
                 "{#fixed}\n# a-1\n\n# a\n\n# a\n"
                 "# a-1\n\n{#a-1}\n\n# a\n\n# a\n"
                 "# Section-12\n\n# Other\n"))
    (with-temp-buffer
      (insert doc)
      (djot-incremental-mode 1)
      (let* ((old (djot-inv--edit-snapshot)) (cache djot--edit-cache))
        (goto-char 1)
        (search-forward "# ")
        (end-of-line)
        (insert "b")
        (djot-inv--check-snapshots (list old (djot-inv--edit-snapshot)))
        (when (string-prefix-p "# Section" doc)
          (should (eq cache djot--edit-cache)))))))

(ert-deftest djot-invariants-heading-join-reference ()
  "Introducing ][ across paragraphs must honor any earlier alias changes."
  (dolist (prefix '("" "{#fixed}\n"))
    (dolist (first '(join rename))
      (dolist (middle '(nil t))
        (with-temp-buffer
          (insert prefix "# A\n\n[A]\n\n[]")
          (djot-incremental-mode 1)
          (let ((history (list (djot-inv--edit-snapshot))))
            (dolist (step (if (eq first 'join) '(join rename) '(rename join)))
              (goto-char 1)
              (if (eq step 'join)
                  (progn (search-forward "[A]") (delete-char 2))
                (search-forward "# A")
                (insert "B"))
              ;; Do not refresh the pending edit on the delayed path.
              (when (or middle (not (eq step first)))
                (push (djot-inv--edit-snapshot) history)))
            (should (equal (buffer-string) (concat prefix "# AB\n\n[A][]")))
            (djot-inv--check-snapshots history)))))))

(ert-deftest djot-invariants-heading-line-end ()
  "A carriage return is heading text unless followed by a line feed."
  (dolist (suffix '("\r" "\n" "\r\n"))
    (with-temp-buffer
      (insert "# A")
      (djot-incremental-mode 1)
      (let ((history (list (djot-inv--edit-snapshot))))
        (insert suffix)
        (push (djot-inv--edit-snapshot) history)
        (delete-char -1)
        (push (djot-inv--edit-snapshot) history)
        (djot-inv--check-snapshots history)))))

(ert-deftest djot-invariants-edit-history ()
  "Compare a mixed edit history with independent fresh parses at each step."
  (with-temp-buffer
    (insert "A [link][r]\n\nsame\n\nsame\n\nB *end*\n\n[r]: /one\n")
    (buffer-enable-undo)
    (djot-incremental-mode 1)
    (let ((print-level nil) (print-length nil)
          (this-command nil) (last-command nil)
          history previous local rebuilt)
      (cl-labels
          ((check (step)
             (ert-info ((format "After %s: %S" step (buffer-string)))
               (push (djot-inv--edit-snapshot) history)
               (when previous
                 (if (eq previous djot--edit-cache)
                     (setq local t)
                   (setq rebuilt t)))
               (setq previous djot--edit-cache)
               (djot-inv--check-snapshots history)))
           (find-text (text)
             (goto-char (point-min))
             (search-forward text)))
        (check 'initial)
        (find-text "A")
        (insert " \u4e2d")
        (check 'insert)
        (find-text "same")
        (insert-for-yank "\n\nsame")
        (check 'paste)
        (find-text "same\n\nsame")
        (replace-match "other\n\nnew" t t)
        (check 'replace)
        (find-text "er\n\nnew\n\nsa")
        (delete-region (match-beginning 0) (match-end 0))
        (check 'delete)
        (find-text "oth")
        (insert "\n\n")
        (check 'split)
        (delete-char -2)
        (check 'join)
        (undo-boundary)
        (find-text "/one")
        (replace-match "/longer" t t)
        (check 'definition)
        (undo-boundary)
        (undo-only 1)
        (should (string-search "/one" (buffer-string)))
        (check 'undo)
        (undo-redo 1)
        (should (string-search "/longer" (buffer-string)))
        (check 'redo)
        (should (and local rebuilt))
        (djot-incremental-mode -1)
        (djot-inv--check-snapshots history)))))

(ert-deftest djot-invariants-heading-join-undo ()
  "Check a renamed heading and a newly joined reference across undo/redo."
  (dolist (eager '(nil t))
    (with-temp-buffer
      (insert "# A\n\n[A]\n\n[]\n\nTail *text*\n")
      (djot-mode)
      (buffer-enable-undo)
      (let ((this-command nil) (last-command nil)
            (history (list (djot-inv--edit-snapshot)))
            (split "# AB\n\n[A]\n\n[]\n\nTail *text*\n")
            (joined "# AB\n\n[A][]\n\nTail *text*\n"))
        (goto-char 4)
        (insert "B")
        (should (equal (buffer-string) split))
        (undo-boundary)
        (when eager (push (djot-inv--edit-snapshot) history))
        (search-forward "[A]")
        (delete-char 2)
        (should (equal (buffer-string) joined))
        (undo-boundary)
        (push (djot-inv--edit-snapshot) history)
        (undo-only 1)
        (should (equal (buffer-string) split))
        (when eager (push (djot-inv--edit-snapshot) history))
        (undo-redo 1)
        (should (equal (buffer-string) joined))
        (push (djot-inv--edit-snapshot) history)
        (djot-inv--check-snapshots history)))))

(ert-deftest djot-invariants-subtree-table-history ()
  "Preserve the caption when moving and then aligning its table."
  (with-temp-buffer
    (insert "# A\n## A1\n# B\n\n|a|b|\n^ title\n|x|y|\n")
    (djot-mode)
    (buffer-enable-undo)
    (let ((tail "\n^ title\n|x|y|\n\n# A\n## A1\n")
          (history (list (djot-inv--edit-snapshot))))
      (goto-char 1)
      (djot-move-subtree-down)
      (should (equal (buffer-string) (concat "# B\n\n|a|b|" tail)))
      (undo-boundary)
      (push (djot-inv--edit-snapshot) history)
      (goto-char 1)
      (search-forward "|a")
      (djot-table-align)
      (should (equal (buffer-string) (concat "# B\n\n| a | b |" tail)))
      (push (djot-inv--edit-snapshot) history)
      (undo-boundary)
      (undo-only 1)
      (should (equal (buffer-string) (concat "# B\n\n|a|b|" tail)))
      (push (djot-inv--edit-snapshot) history)
      (djot-inv--check-snapshots history))))

(ert-deftest djot-invariants-code-write-history ()
  "Save twice, exit with a changed fence, and undo the last write."
  (dolist (eager '(nil t))
    (with-temp-buffer
      (insert "- ~~~\n  a\n  ~~~\n\n# Tail\n")
      (djot-mode)
      (buffer-enable-undo)
      (let ((source (current-buffer))
            (history (list (djot-inv--edit-snapshot))))
        (goto-char 1)
        (search-forward "a")
        (djot-edit-code-block)
        (unwind-protect
            (progn
              (dolist (str '("b" "c"))
                (insert str)
                (djot-src-edit-save)
                (with-current-buffer source
                  (undo-boundary)
                  (let ((line (if (equal str "b") "ab" "abc")))
                    (should
                     (equal (buffer-string)
                            (concat "- ~~~\n  " line "\n  ~~~\n\n# Tail\n"))))
                  (when eager (push (djot-inv--edit-snapshot) history))))
              (goto-char (point-max))
              (insert "~~~\n")
              (djot-src-edit-exit))
          (when djot--src-edit-session (djot-src-edit-abort)))
        (should (eq (current-buffer) source))
        (should (equal (buffer-string)
                       "- ~~~~\n  abc\n  ~~~\n  ~~~~\n\n# Tail\n"))
        (push (djot-inv--edit-snapshot) history)
        (undo-boundary)
        (undo-only 1)
        (should (equal (buffer-string) "- ~~~\n  abc\n  ~~~\n\n# Tail\n"))
        (push (djot-inv--edit-snapshot) history)
        (djot-inv--check-snapshots history)))))

(ert-deftest djot-invariants-retained-endnotes ()
  "Keep shared references and queued note bodies stable after buffer death."
  (let ((source (concat "[x][r]{.a} [^a]\n\n"
                        "{.base}\n[r]: /old\n\n"
                        "[^a]: [y][r] [^b]\n\n[^b]: end"))
        (print-length nil) (print-level nil) snapshots)
    (with-temp-buffer
      (insert source)
      (djot-incremental-mode 1)
      (dolist (edit '((".a" ".new") ("/old" "/other")))
        (let ((events (djot-buffer-events)))
          (push (list events (prin1-to-string events)
                      (djot-export-html (buffer-string)))
                snapshots))
        (goto-char (point-min))
        (search-forward (car edit))
        (replace-match (cadr edit) t t)
        (should (equal (djot-buffer-events) (djot-parse (buffer-string))))))
    (dolist (entry snapshots)
      (pcase-let ((`(,events ,saved ,page) entry))
        (should (equal page (djot-export-html events)))
        (should (equal saved (prin1-to-string events)))))))

(defun djot-invariants-check-json ()
  "Batch entry point to verify a JSON array of Djot documents.
Reads FILE.json and optional INC-LIMIT from `command-line-args-left'."
  (let* ((file (or (pop command-line-args-left)
                   (error "Missing JSON input file")))
         (inc-arg (pop command-line-args-left))
         (inc-limit (if inc-arg (string-to-number inc-arg) 0))
         (docs (with-temp-buffer
                 (let ((coding-system-for-read 'utf-8))
                   (insert-file-contents file))
                 (json-parse-buffer :array-type 'list)))
         (total 0)
         (fails 0)
         (t0 (float-time)))
    (dolist (doc docs)
      (setq total (1+ total))
      (let ((res (djot-inv--check-document doc t (<= total inc-limit))))
        (when res
          (setq fails (1+ fails))
          (when (<= fails 20)
            (princ (format "FAIL #%d [%S] %s\n  input: %S\n"
                           total (car res) (cdr res) doc))))))
    (princ (format "Checked %d docs in %.2fs (%d failures)\n"
                   total (- (float-time) t0) fails))
    (when (> fails 0)
      (kill-emacs 1))))

(defvar native-comp-enable-subr-trampolines)

(ert-deftest djot-invariants-unclosed-label-search ()
  "A missing closer must not cause a full search at every opener."
  (let ((native-comp-enable-subr-trampolines nil)
        (orig (symbol-function 'string-search))
        (ctx (cdr (djot--block-parse ""))))
    (dolist (case '(("[[" "{" "") ("![" "{a" "") ("[" "" "]") ("{" "" "}")))
      (let* ((text (concat "p " (apply #'concat (make-list 64 (car case)))
                           (cadr case)))
             (str (concat text (nth 2 case)))
             (calls 0))
        (cl-letf (((symbol-function 'string-search)
                   (lambda (needle haystack &optional start)
                     (when (and (eq haystack str)
                                (member needle '("{" "]" "}")))
                       (setq calls (1+ calls)))
                     (funcall orig needle haystack start))))
          (let ((events (djot--push-inlines str ctx nil nil 0 (length text))))
            (should (equal (nreverse events) (list (list 'str text))))))
        (should (<= 1 calls 3))))))

(ert-deftest djot-invariants-inline-search-distance ()
  "Returning to outer slices must not rescan the same long suffix."
  ;; Byte compilation can inline `string-match-p'.  Probe its primitive
  ;; in both builds and require actual dispatch searches on every input.
  (let ((native-comp-enable-subr-trampolines nil)
        (search (symbol-function 'string-match))
        (ctx (cdr (djot--block-parse "")))
        (n 64))
    (dolist (pair '(("{-" " b-}") ("[" "](u) b") ("[" "]((a))")))
      (let* ((text (concat (apply #'concat (make-list n (car pair))) "x"
                           (apply #'concat (make-list n (cadr pair)))))
             (distance 0) (calls 0) (last -1) overlap)
        (cl-letf (((symbol-function 'string-match)
                   (lambda (re str &optional start inhibit)
                     (let ((hit (funcall search re str start inhibit)))
                       (when (eq str text)
                         (let ((from (or start 0)) (to (or hit (length str))))
                           (cl-incf distance (- to from))
                           (when (equal re djot--inline-special-re)
                             (cl-incf calls)
                             (when (<= from last)
                               (setq overlap (list from last)))
                             (setq last to))))
                       hit))))
          (djot--push-inlines text ctx nil))
        (ert-info ((format "Nested %S" pair))
          (should (> calls 0))
          (should-not overlap)
          (should (<= distance (* 4 (length text)))))))))

(ert-deftest djot-invariants-missing-attribute-closer ()
  "Stop trying attribute groups after ruling out a closing brace."
  (let ((ctx (cdr (djot--block-parse "")))
        (parse (symbol-function 'djot--parse-attrs-at)))
    (dolist (leaf '("" "*x*" "`x`" "$`x`"))
      (let ((doc (apply #'concat (make-list 64 (concat leaf "{a=x "))))
            (calls 0))
        (cl-letf (((symbol-function 'djot--parse-attrs-at)
                   (lambda (&rest args)
                     (cl-incf calls)
                     (apply parse args))))
          (let ((events (djot--push-inlines doc ctx nil)))
            (if (equal leaf "")
                (progn
                  (should (equal events (list (list 'str doc))))
                  (should (<= calls 1)))
              ;; The first brace can be tried as a suffix and on its own.
              (should (<= calls 2)))))))))

(ert-deftest djot-invariants-unused-label-text ()
  "Without lookup keys, an unresolved link needs no temporary label."
  (let* ((n 32)
         (s (concat "p " (apply #'concat (make-list n "[a  ")) "x"
                    (apply #'concat (make-list n "][]"))))
         (extract (symbol-function 'djot--label-content))
         (count 0))
    (cl-letf (((symbol-function 'djot--label-content)
               (lambda (&rest args)
                 (setq count (1+ count))
                 (apply extract args))))
      (let ((events (djot-parse s)))
        (should (= n (cl-count '(start link (:href nil :attrs nil))
                               events :test #'equal)))
        (should (zerop count))))))

(ert-deftest djot-invariants-nested-note-transfers ()
  "Do not recopy every descendant at each enclosing footnote."
  (let* ((n 32)
         (doc (concat "[^32]\n\n"
                      (mapconcat (lambda (i) (format "[^%d]: " i))
                                 (number-sequence 1 n) "")
                      "last"))
         (moves 0)
         (observer (djot--make-observer
                    nil nil (lambda (_table _key source _pos)
                              (when (hash-table-p source)
                                (cl-incf moves)))))
         (ctx (cdr (djot--block-parse doc observer))))
    (should (= (hash-table-count (djot--ctx-footnotes ctx)) n))
    (should (member '(str "last") (djot-parse doc)))
    (should (<= moves n))))

(ert-deftest djot-invariants-note-winners ()
  "Preserve definition priority and locations when flattening nested notes."
  (with-temp-buffer
    (insert "[^d] [^s] [^n]\n\n"
            "[^a]:\n  [^n]: first\n\n  [^deep]:\n    [^n]: inner\n\n"
            "    [^s]: early\n\n  [^n]: last\n\n"
            "[^b]:\n  [^s]: later\n\n  [^d]: hidden\n\n[^d]: root")
    ;; Direct definitions win.  Within one scope the last definition
    ;; wins, but distinct nested scopes are tried in opening order.
    (let ((defs (djot--xref-definitions-table))
          (events (djot-buffer-events)))
      (dolist (entry '(("[^d]" . "root") ("[^s]" . "early") ("[^n]" . "last")))
        (goto-char (gethash (car entry) defs))
        (should (equal (buffer-substring (point) (line-end-position))
                       (concat (car entry) ": " (cdr entry))))
        (should (member (list 'str (cdr entry)) events)))
      (dolist (loser '("first" "inner" "later" "hidden"))
        (should-not (member (list 'str loser) events))))))

(ert-deftest djot-invariants-nested-reference-work ()
  "Normalizing a chain of growing labels should not rescan each prefix."
  (let* ((n 64)
         (s (concat "p " (apply #'concat (make-list n "[a  ")) "x"
                    (apply #'concat (make-list n "][]")) "\n\n# H"))
         (normalize (symbol-function 'djot--normalize-ref))
         (chars 0))
    (cl-letf (((symbol-function 'djot--normalize-ref)
               (lambda (text &optional beg end raw)
                 (cl-incf chars (- (or end (length text)) (or beg 0)))
                 (funcall normalize text beg end raw))))
      (let ((events (djot-parse s)))
        (should (= n (cl-count '(start link (:href nil :attrs nil))
                               events :test #'equal)))
        (should (<= chars (length s)))))))

(ert-deftest djot-invariants-character-offsets ()
  "Count buffer characters across a joiner sequence or undecoded bytes."
  (dolist (multi '(t nil))
    (with-temp-buffer
      (set-buffer-multibyte multi)
      ;; The prefix has three characters, even when displayed as one glyph.
      (insert "p " (if multi "\U0001f469\u200d\U0001f4bb"
                     (unibyte-string 255 128 254))
              " *x*\r\n")
      (djot-incremental-mode 1)
      (goto-char 8)
      (should (member '(:type strong :beg 7 :end 10
                        :open (7 . 8) :close (9 . 10))
                      (djot-source-path-at-point)))
      (goto-char 3)
      (insert (if multi "e\u0301" (unibyte-string 192 128)))
      (goto-char 10)
      (should (member '(:type strong :beg 9 :end 12
                        :open (9 . 10) :close (11 . 12))
                      (djot-source-path-at-point)))
      (should (equal (djot-buffer-events) (djot-parse (buffer-string)))))))

(ert-deftest djot-invariants-gap-history ()
  "Revalidate a discarded attribute after merging and splitting paragraphs."
  (dolist (route '(cold eager deferred))
    (with-temp-buffer
      (insert "# H\n\nx\n\n{.a}\n\ny\n\n[H][]")
      (djot-incremental-mode 1)
      (let* ((old (djot-buffer-events))
             (saved (prin1-to-string old))
             (gap "\n\n{.a}\n\n"))
        (goto-char (point-min))
        (search-forward "x")
        (unless (eq route 'cold)
          (delete-char (length gap))
          (when (eq route 'eager) (djot-buffer-events))
          (save-excursion (insert gap)))
        (should (equal old (djot-buffer-events)))
        (search-forward ".a")
        (replace-match "#H" t t)
        (let ((new (djot-buffer-events)))
          (should (equal new (djot-parse (buffer-string))))
          (should (member '(start link (:href "#H-1" :attrs nil)) new)))
        (should (equal saved (prin1-to-string old)))))))

(ert-deftest djot-invariants-attribute-fence-threshold ()
  "A failure below a narrow fence need not hold below a wider one."
  ;; Retry the same cursor with fewer containers.  The first indented
  ;; line is shared.  Only the following fence distinguishes the suffix.
  (let* ((doc "{k=\"l\n middle\n :::\n r\"}\nbody")
         (end (string-search "\n" doc))
         (stack (vector (djot--make-cframe :kind 'doc)
                        (djot--make-cframe :kind 'div :extra 4)
                        (djot--make-cframe :kind 'div :extra 3)))
         (bs (djot--make-bstate :src doc :next-pos (1+ end) :cstack stack
                                :attr-misses (make-hash-table :test #'equal))))
    (should-not (djot--try-block-attrs-src bs 0 end 3))
    (should (= 1 (hash-table-count (djot--bstate-attr-misses bs))))
    (dolist (depth '(2 1))
      (should (equal (car (djot--try-block-attrs-src bs 0 end depth))
                     '(("k" . "l middle ::: r")))))))

(ert-deftest djot-invariants-attribute-prefix-identity ()
  "Reaching the same offset does not imply the same future prefixes."
  ;; Both prefixes reach the space before middle.  Only a quote without
  ;; a surrounding list item matches the final continuation too.
  (let* ((doc "{k=\"l\n  >  middle\n>  r\"}\nbody")
         (end (string-search "\n" doc))
         (root (djot--make-cframe :kind 'doc))
         (quote-frame (djot--make-cframe :kind 'blockquote))
         (stack (vector root (djot--make-cframe :kind 'list)
                        (djot--make-cframe :kind 'list-item :min-indent 2)
                        quote-frame))
         (bs (djot--make-bstate :src doc :next-pos (1+ end) :cstack stack
                                :attr-misses (make-hash-table :test #'equal))))
    (should-not (djot--try-block-attrs-src bs 0 end 4))
    (should (= 1 (hash-table-count (djot--bstate-attr-misses bs))))
    (setf (djot--bstate-cstack bs) (vector root quote-frame))
    (should (equal (car (djot--try-block-attrs-src bs 0 end 2))
                   '(("k" . "l middle r"))))))

(ert-deftest djot-invariants-block-attribute-lookahead ()
  "Bound repeated lookahead and cache size as container stacks change."
  (let* ((next (symbol-function 'djot--next-attr-line))
         (match (symbol-function 'djot--match-prefix-on-line))
         (n 32)
         (warm "# P\n {%\n x\n\n")
         (narrowing (mapconcat (lambda (i)
                                 (concat " " (make-string i ?:)
                                         " a\n # H\n {%}{%\n"))
                               (number-sequence 14 3 -1) "")))
    (dolist (parts
             (list '("# H\n" " {%}{%\n")
                   '("> x\n" " {%}{%\n")
                   '("> # H\n" " {%}{%\n >  {%}{%\n")
                   '("# H\n" " {%}{%\n ## H\n {%}{%\n # H\n")
                   '("  - x\n" " {%}{%\n  * x\n {%}{%\n  - x\n")
                   '("::: a\n# H\n {%}{%\n" " ::: a\n # H\n {%}{%\n")
                   '("::: a\n> x\n {%}{%\n" " ::: a\n > x\n {%}{%\n")
                   (list (concat warm narrowing) " {%}{%\n")
                   ;; A cache hit must also publish the path leading to it.
                   (list (concat warm "# H\n {k=\"\n")
                         " {%}{%\n" " \"}{%\n x\n")))
      (let* ((doc (concat (car parts)
                          (apply #'concat (make-list n (cadr parts)))
                          (nth 2 parts)))
             (lines (cl-count ?\n doc))
             (calls 0) (steps 0) bs)
        (cl-letf (((symbol-function 'djot--next-attr-line)
                   (lambda (source state)
                     (when source
                       (cl-incf calls)
                       (setq bs (djot--attr-src-bs source)))
                     (funcall next source state)))
                  ((symbol-function 'djot--match-prefix-on-line)
                   (lambda (src col end prefix)
                     (cl-incf steps (length prefix))
                     (funcall match src col end prefix))))
          (djot--block-parse doc))
        (ert-info ((format "Repeated lines %S" parts))
          (should (<= calls (* 3 lines)))
          (should (<= steps (* 3 lines)))
          (should (<= 1 (hash-table-count (djot--bstate-attr-misses bs))
                      (* 3 lines))))))))

(provide 'djot-invariants)
;;; djot-invariants.el ends here
