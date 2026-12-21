;;; djot.el --- Djot pull parser and HTML5 renderer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>

;; Author: include-yy <yy@egh0bww1.com>
;; Maintainer: include-yy <yy@egh0bww1.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: hypermedia, markup, text, tools
;; URL: https://github.com/include-yy/djot

;; SPDX-License-Identifier: MIT

;; Permission is hereby granted, free of charge, to any person obtaining a copy
;; of this software and associated documentation files (the "Software"), to deal
;; in the Software without restriction, including without limitation the rights
;; to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
;; copies of the Software, and to permit persons to whom the Software is
;; furnished to do so, subject to the following conditions:
;;
;; The above copyright notice and this permission notice shall be included in
;; all copies or substantial portions of the Software.
;;
;; THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
;; IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
;; FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE
;; AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
;; LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
;; OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
;; SOFTWARE.

;;; Commentary:

;; A pure Emacs Lisp, zero-dependency, pull-style Djot parser and HTML5
;; renderer inspired by `hellux/jotdown' and the official Djot
;; specification (https://djot.net/).
;;
;; Pass 1 parses blocks in a single open-container pass into a flat IR
;; vector while collecting definitions and reserving IDs.  Pass 2 lazily
;; expands IR blocks and inlines in reverse order.  Pull iteration
;; reverses one complete block at a time, and full parsing reverses the
;; entire body.  Footnote bodies follow in first-reference order.
;;
;; Quick start
;;
;;   (require 'djot)
;;   (djot-render-html "# Hello *Djot*")
;;   (djot-parse "Hello _world_!")

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup djot nil
  "Djot markup parsing, export, and editing."
  :group 'text)

;;;; Observer Hooks

;; Optional explicit parse observer passed via `djot--ctx' instead of
;; dynamic globals.  Normal parsing leaves the observer nil with zero
;; extra allocation.
(oclosure-define (djot--observer
                  (:predicate djot--observer-p))
  "Explicit parse observer for editor source indexing, lint and navigation.
Callable as (funcall OBS KIND &rest ARGS) for `block', `inline', `def'
or `ref', with direct typed slot accessors for fast nil checks."
  (on-block :mutable nil)
  (on-inline :mutable nil)
  (on-def :mutable nil)
  (on-ref :mutable nil))

(defun djot--make-observer (&optional on-block on-inline on-def on-ref)
  "Create a `djot--observer' oclosure for ON-BLOCK, ON-INLINE, ON-DEF, ON-REF."
  (oclosure-lambda (djot--observer
                    (on-block on-block)
                    (on-inline on-inline)
                    (on-def on-def)
                    (on-ref on-ref))
      (kind &rest args)
    (let ((fn (pcase kind
                ('block on-block)
                ('inline on-inline)
                ('def on-def)
                ('ref on-ref))))
      (when fn (apply fn args)))))

(defmacro djot--obs-def (obs table key source pos)
  "Report definition write of KEY in TABLE at POS to OBS when present."
  (let ((o (gensym "obs-"))
        (fn (gensym "fn-")))
    `(when-let* ((,o ,obs)
                 (,fn (djot--observer--on-def ,o)))
       (funcall ,fn ,table ,key ,source ,pos))))

(defmacro djot--obs-block (obs type beg end &optional body close)
  "Report block TYPE spanning BEG..END with BODY and CLOSE to OBS."
  (let ((o (gensym "obs-"))
        (fn (gensym "fn-")))
    `(when-let* ((,o ,obs)
                 (,fn (djot--observer--on-block ,o)))
       (funcall ,fn ,type ,beg ,end ,body ,close))))

(defmacro djot--obs-inline (in-fn smap type text beg end &optional from to)
  "Report inline TYPE in TEXT[BEG..END) with SMAP to IN-FN when active."
  (let ((fn (gensym "fn-")))
    `(when-let* ((,fn ,in-fn))
       (funcall ,fn ,type ,text ,smap ,beg ,end ,from ,to))))

(defmacro djot--obs-ref (ref-fn smap text beg end cell)
  "Report reference in TEXT[BEG..END) with SMAP and event CELL to REF-FN.
For deferred implicit references, (car CELL) starts nil and is filled
once the enclosing label finishes."
  (let ((fn (gensym "fn-")))
    `(when-let* ((,fn ,ref-fn))
       (funcall ,fn ,text ,smap ,beg ,end ,cell))))

(defsubst djot--obs-inline-active-p (obs)
  "Return non-nil when OBS observes inline spans or references."
  (and obs (or (djot--observer--on-inline obs)
               (djot--observer--on-ref obs))))

;;;; Character classes, whitespace and identifiers

(put 'djot--char-table 'char-table-extra-slots 0)

(defun djot--make-char-table (ranges chars &optional val)
  "Create a lookup char-table mapping RANGES and CHARS to VAL (default t)."
  (let ((ct (make-char-table 'djot--char-table nil))
        (v (or val t)))
    (dolist (r ranges)
      (set-char-table-range ct r v))
    (dolist (c chars)
      (aset ct c v))
    ct))

(defconst djot--ascii-punct-table
  (djot--make-char-table '((33 . 47) (58 . 64) (91 . 96) (123 . 126)) nil)
  "Lookup char-table for ASCII punctuation characters.")

(defconst djot--attr-ident-table
  (djot--make-char-table '((?a . ?z) (?A . ?Z) (?0 . ?9)) '(?- ?_ ?:))
  "Lookup char-table for Djot attribute keys, classes and bare values.")

(defconst djot--attr-id-table
  (let ((ct (make-char-table 'djot--char-table nil)))
    (dolist (r (list '(?a . ?z) '(?A . ?Z) '(?0 . ?9)
                     (cons #x80 (max-char))))
      (set-char-table-range ct r t))
    (dolist (c '(?- ?_ ?:))
      (aset ct c t))
    ;; Reject Unicode whitespace (Zs/Zl/Zp) and BOM in `#id' tokens.
    (set-char-table-range ct '(#x2000 . #x200A) nil)
    (dolist (c '(#x00A0 #x1680 #x2028 #x2029 #x202F #x205F #x3000 #xFEFF))
      (aset ct c nil))
    ct)
  "Lookup char-table for Djot `#id' attribute identifiers.")

(defconst djot--raw-format-table
  (djot--make-char-table '((?a . ?z) (?A . ?Z) (?0 . ?9)) '(?- ?_))
  "Characters allowed in raw inline format names.")

(defconst djot--symbol-char-table
  (djot--make-char-table '((?a . ?z) (?A . ?Z) (?0 . ?9)) '(?_ ?+ ?-))
  "Lookup char-table for valid Djot `:symbol:' name characters.")

(defconst djot--autolink-start-table
  (djot--make-char-table '((?a . ?z) (?A . ?Z) (?0 . ?9)) '(?. ?_ ?% ?+ ?-))
  "Lookup char-table for characters that may begin an autolink target.")

(defsubst djot--hspace-p (ch)
  "Return non-nil if CH is horizontal ASCII whitespace (space or tab)."
  (or (eq ch ?\s) (eq ch ?\t)))

(defsubst djot--ws-char-p (ch)
  "Return non-nil if CH is ASCII whitespace."
  (and (<= ch ?\s)
       (or (eq ch ?\s) (eq ch ?\n) (eq ch ?\t) (eq ch ?\r))))

(defsubst djot--ascii-punct-p (ch)
  "Return non-nil if CH is ASCII punctuation."
  (aref djot--ascii-punct-table ch))

(defsubst djot--attr-ident-char-p (ch)
  "Return non-nil if CH is valid in a Djot attribute identifier or bare value."
  (aref djot--attr-ident-table ch))

(defsubst djot--ref-fold-p (text)
  "Check TEXT for double spaces, a tab, CR or LF."
  (or (string-search "  " text) (string-search "\n" text)
      (string-search "\t" text) (string-search "\r" text)))

(defun djot--normalize-ref (str &optional beg end)
  "Trim and collapse ASCII whitespace in STR or its range BEG..END.
Scan a definition in place.  Indexing a multibyte copy would evict
the source string from Emacs's character-to-byte position cache."
  (let* ((start (or beg 0))
         (limit (or end (length str)))
         (scan (or beg end (djot--ref-fold-p str)))
         key parts)
    (when (or scan (string-search " " str))
      (while (and (< start limit) (djot--ws-char-p (aref str (1- limit))))
        (setq limit (1- limit)))
      (while (and (< start limit) (djot--ws-char-p (aref str start)))
        (setq start (1+ start))))
    ;; Short slices are cheaper to scan directly.  For a long one,
    ;; try the result string once and keep it if no folding is needed.
    (when (and (or beg end) (>= (- limit start) 12))
      (setq key (if (and (zerop start) (= limit (length str)))
                    str
                  (substring str start limit)))
      (setq scan
            (if (= (string-bytes key) (length key))
                (djot--ref-fold-p key)
              ;; Stay on STR.  Stop at the closing bracket, falling back
              ;; to the bounded loop if an escaped bracket comes first.
              (or (not end) (= end (length str)) (/= (aref str end) ?\])
                  (< (string-match-p "[]\t\n\r]\\|  " str start) limit)))))
    (when scan
      (let ((i start))
        (while (< i limit)
          (if (not (djot--ws-char-p (aref str i)))
              (setq i (1+ i))
            (let ((stop i))
              (while (and (< i limit) (djot--ws-char-p (aref str i)))
                (setq i (1+ i)))
              (when (or (> (- i stop) 1) (/= (aref str stop) ?\s))
                (push (substring str start stop) parts)
                (push " " parts)
                (setq start i)))))))
    (cond
     (parts (push (substring str start limit) parts)
            (apply #'concat (nreverse parts)))
     (key key)
     ((and (zerop start) (= limit (length str))) str)
     (t (substring str start limit)))))

(defsubst djot--raw-format-char-p (ch)
  "Return non-nil if CH is allowed in a raw format name."
  (aref djot--raw-format-table ch))

(defconst djot--id-separator-ascii
  (let ((v (make-vector 128 nil)))
    (dolist (ch (append "][~!@#$%^&*(){}`,.<>\\|=+/? \t\n\r\f\v" nil))
      (aset v ch t))
    v)
  "ASCII punctuation and whitespace collapsed by djot.js in generated IDs.")

(defsubst djot--id-sep-p (ch)
  "Return non-nil if CH is collapsed as an ID separator in `djot--slugify'."
  (if (< ch 128)
      (aref djot--id-separator-ascii ch)
    (and (<= ch #xfeff)
         (or (eq ch #x00a0) (eq ch #x1680)
             (and (>= ch #x2000) (<= ch #x200a))
             (eq ch #x2028) (eq ch #x2029)
             (eq ch #x202f) (eq ch #x205f)
             (eq ch #x3000) (eq ch #xfeff)))))

(defun djot--slugify (text used-ids)
  "Generate a unique Djot heading ID from plain TEXT, recording in USED-IDS."
  (let* ((len (length text))
         (s 0)
         (e len))
    (while (and (< s len) (djot--id-sep-p (aref text s)))
      (setq s (1+ s)))
    (while (and (> e s) (djot--id-sep-p (aref text (1- e))))
      (setq e (1- e)))
    (let* ((collapsed
            (if (>= s e)
                ""
              (let ((i s) (parts nil) (start s))
                (while (< i e)
                  (if (djot--id-sep-p (aref text i))
                      (progn
                        (when (> i start)
                          (push (substring text start i) parts))
                        (push "-" parts)
                        (setq i (1+ i))
                        (while (and (< i e) (djot--id-sep-p (aref text i)))
                          (setq i (1+ i)))
                        (setq start i))
                    (setq i (1+ i))))
                (if (null parts)
                    (if (and (eq s 0) (eq e len)) text (substring text s e))
                  (when (> i start)
                    (push (substring text start i) parts))
                  (apply #'concat (nreverse parts))))))
           (empty (string-empty-p collapsed))
           (n (gethash collapsed used-ids (and empty 1)))
           (candidate collapsed))
      ;; Resume at the next suffix, skipping any explicitly reserved IDs.
      ;; An empty slug starts at s-1 without reserving the bare ID "s".
      (when n
        (let ((base (if empty "s" collapsed)))
          (while (gethash (setq candidate (format "%s-%d" base n)) used-ids)
            (setq n (1+ n)))
          (puthash collapsed (1+ n) used-ids)))
      (puthash candidate 1 used-ids)
      candidate)))

;;;; Attributes Parser

;; Accumulate unique keys in reverse order.  Small sets need only an
;; alist.  At eight keys, add a hash index and keep both in [alist index].
;; Repeated classes use a reversed list of strings until finalization.

(cl-defstruct (djot--attrs (:type vector) (:constructor nil) (:copier nil))
  "Indexed attribute accumulator [PAIRS INDEX]."
  pairs index)

(cl-defstruct (djot--attr-src
               (:type vector) (:copier nil)
               (:constructor djot--make-attr-src
                             (src next-pos current-line stack-pair)))
  "Multi-line block attribute cursor [SRC NEXT-POS CURRENT-LINE STACK-PAIR]."
  src next-pos current-line stack-pair)

(defun djot--index-attrs (pairs)
  "Index the cells of the private alist PAIRS as it grows."
  (let ((index (make-hash-table :test #'equal :size 16)))
    (dolist (kv pairs)
      (puthash (car kv) kv index))
    (vector pairs index)))

(defun djot--attrs-update (cell value)
  "Replace CELL with VALUE, accumulating \"class\" tokens for a single join."
  (if (equal (car cell) "class")
      (unless (string-empty-p value)
        (let ((old (cdr cell)))
          (setcdr cell (cond
                        ((consp old) (cons value old))
                        ((string-empty-p old) value)
                        (t (list value old))))))
    (setcdr cell value)))

(defun djot--indexed-attrs-add (attrs key value)
  "Insert or update KEY with VALUE in the indexed accumulator ATTRS."
  (let* ((index (djot--attrs-index attrs))
         (cell (gethash key index)))
    (if cell
        (djot--attrs-update cell value)
      (let ((kv (cons key value)))
        (puthash key kv index)
        (setf (djot--attrs-pairs attrs) (cons kv (djot--attrs-pairs attrs))))))
  attrs)

(defsubst djot--attrs-add (attrs key value)
  "Add KEY and VALUE to the private accumulator ATTRS and return it."
  (cond
   ((null attrs) (list (cons key value)))
   ((consp attrs)
    (let ((cell (assoc key attrs)))
      (if cell
          (progn (djot--attrs-update cell value) attrs)
        (push (cons key value) attrs)
        (if (= (length attrs) 8) (djot--index-attrs attrs) attrs))))
   (t (djot--indexed-attrs-add attrs key value))))

(defsubst djot--attrs-alist (attrs)
  "Consume ATTRS, joining class values and restoring first-seen key order."
  (let ((pairs (if (listp attrs) attrs (djot--attrs-pairs attrs))))
    (when (and pairs (or (cdr pairs) (consp (cdar pairs))))
      (let* ((class (assoc "class" pairs))
             (parts (cdr class)))
        (when (consp parts)
          (setcdr class (if (cddr parts)
                            (mapconcat #'identity (nreverse parts) " ")
                          (concat (cadr parts) " " (car parts)))))))
    (nreverse pairs)))

(defun djot--collect-attrs (groups)
  "Merge attribute GROUPS in source order without modifying shared entries."
  (let (result)
    (dolist (group groups)
      (dolist (kv group)
        (setq result (djot--attrs-add result (car kv) (cdr kv)))))
    (djot--attrs-alist result)))

(defun djot--attrs-merge (a b)
  "Merge attribute alists A and B without changing either one."
  (cond
   ((null b) a)
   ((null a) b)
   ;; A renderer-supplied attribute such as href can share the entire
   ;; parsed alist when it introduces a new key.
   ((and (null (cdr a)) (not (assoc (caar a) b)))
    (cons (car a) b))
   ;; A single override is common for reference links and HTML defaults.
   ((null (cdr b))
    (let* ((key (caar b))
           (value (cdar b))
           (old (assoc key a)))
      (if (null old)
          (append a b)
        (when (and (equal key "class") (not (string-empty-p (cdr old))))
          (setq value (if (string-empty-p value)
                          (cdr old)
                        (concat (cdr old) " " value))))
        (let (result)
          (dolist (entry a (nreverse result))
            (push (if (eq entry old) (cons key value) entry) result))))))
   (t (djot--collect-attrs (list a b)))))

(defsubst djot--finish-attrs (groups)
  "Consume reversed GROUPS of parsed attributes, merging only if needed."
  (if (cdr groups)
      (djot--collect-attrs (nreverse groups))
    (car groups)))

(defun djot--quoted-attr (str start end source)
  "Read a quoted value in STR from START after the opening quote to END.
Continue on indented lines of SOURCE if present.  Return (VALUE . POS)
with POS after the closing quote in the final line, or nil on failure."
  (let ((i start) pieces value)
    (while (and str (not value))
      (while (and (< i end) (/= (aref str i) ?\") (/= (aref str i) ?\\))
        (setq i (1+ i)))
      (cond
       ((or (= i end) (and (= (1+ i) end) (= (aref str i) ?\\)))
        ;; A final backslash escapes the implicit newline between lines.
        (push (substring str start i) pieces)
        (when (= i end) (push "\n" pieces))
        (setq str (djot--next-attr-line source)
              start 0 i 0 end (length str)))
       ((= (aref str i) ?\")
        (setq value (substring str start i))
        (when pieces
          (push value pieces)
          (setq value (apply #'concat (nreverse pieces)))))
       (t
        (let ((next (aref str (1+ i))))
          (when (or (= next ?\n) (djot--ascii-punct-p next))
            (push (substring str start i) pieces)
            (setq start (if (= next ?\n) (+ i 2) (1+ i))))
          (setq i (+ i 2))))))
    (when value
      ;; Fold unescaped line breaks and their surrounding indentation.
      ;; Preserve spaces within a single line and explicit line joins.
      (when (string-search "\n" value)
        (setq value
              (replace-regexp-in-string
               "[ \t\n]+" (lambda (ws) (if (string-search "\n" ws) " " ws))
               value t t)))
      (cons value (1+ i)))))

(defsubst djot--attr-ident-end (str pos end)
  "Skip attribute identifier characters in STR from POS up to END."
  (while (and (< pos end) (djot--attr-ident-char-p (aref str pos)))
    (setq pos (1+ pos)))
  pos)

(defsubst djot--attr-id-end (str pos end)
  "Skip `#id' identifier characters in STR from POS up to END."
  (while (and (< pos end) (aref djot--attr-id-table (aref str pos)))
    (setq pos (1+ pos)))
  pos)

(defun djot--parse-attrs-at (str pos &optional lim source replay)
  "Parse one attribute group at POS in STR, bounded by LIM.
For block attributes SOURCE supplies continuation lines.  For inline
attributes REPLAY can record the region already scanned inside a
comment or quoted value.  If parsing fails, do not reinterpret braces
in that region as new attributes.
Return (ATTRS . END-POS) on success or nil on failure."
  (let ((len (or lim (length str))))
    (when (and (< pos len) (= (aref str pos) ?\{))
      (let ((i (1+ pos))
            (ambig (and replay (< (1+ pos) len)
                        (memq (aref str (1+ pos)) '(?_ ?-))))
            (scanned nil)
            attrs comment done)
        (while (and str (not done))
          (while (and (< i len) (djot--ws-char-p (aref str i)))
            (setq i (1+ i)))
          (cond
           ((= i len)
            (setq str (djot--next-attr-line source)
                  i 0 len (length str)))
           (comment
            (while (and (< i len) (/= (aref str i) ?%) (/= (aref str i) ?\}))
              (setq i (1+ i)))
            (when replay
              (setq scanned (max (or scanned 0) (min len (1+ i)))))
            (when (< i len)
              (setq comment nil)
              (when (= (aref str i) ?%) (setq i (1+ i)))))
           ((= (aref str i) ?\})
            (setq done t i (1+ i)))
           ((= (aref str i) ?%)
            (setq comment t i (1+ i)))
           (t
            (let* ((ch (aref str i))
                   (short (or (= ch ?#) (= ch ?.)))
                   (start (if short (1+ i) i))
                   (stop (if (= ch ?#)
                             (djot--attr-id-end str start len)
                           (djot--attr-ident-end str start len)))
                   key value)
              (cond
               ((= start stop) nil)
               (short
                (setq key (if (= ch ?#) "id" "class")
                      value (substring str start stop)
                      i stop))
               ;; A key, the equals sign and the start of its value must
               ;; be on the same line.  Only quoted values can continue.
               ((and (< (1+ stop) len) (= (aref str stop) ?=))
                (setq key (substring str start stop))
                (if (= (aref str (1+ stop)) ?\")
                    (let ((quoted
                           (djot--quoted-attr str (+ stop 2) len source)))
                      (when replay
                        (setq scanned (max (or scanned 0)
                                           (or (cdr quoted) len))))
                      (when quoted
                        (when source
                          (setq str (djot--attr-src-current-line source)
                                len (length str)))
                        (setq value (car quoted) i (cdr quoted))))
                  (setq i (djot--attr-ident-end str (1+ stop) len))
                  (when (> i (1+ stop))
                    (setq value (substring str (1+ stop) i))))))
              (if (and value
                       (or (= i len)
                           (djot--ws-char-p (aref str i))
                           (= (aref str i) ?\})
                           (= (aref str i) ?%)))
                  (setq attrs (djot--attrs-add attrs key value))
                (setq str nil))))))
        (if done
            (cons (djot--attrs-alist attrs) i)
          ;; Do not advance REPLAY when `{_' / `{-' falls back to an explicit
          ;; delimiter, unless an unclosed quote/comment scanned to LEN.
          (when (and replay scanned (or (= scanned len) (not ambig)))
            (setcdr replay (max (cdr replay) scanned)))
          nil)))))

(defsubst djot--ambiguous-brace-attr-p (str pos end)
  "Return non-nil when STR at POS begins `{_' or `{-' before END."
  (and (< (1+ pos) end)
       (= (aref str pos) ?\{)
       (memq (aref str (1+ pos)) '(?_ ?-))))

(defun djot--more-attrs (str first end &optional block)
  "Extend FIRST with adjacent attributes in STR up to END.
Only a BLOCK can take `{_' or `{-' as an attribute key opener."
  (let ((groups (list (car first)))
        (pos (cdr first))
        next)
    (while (and (< pos end) (= (aref str pos) ?\{)
                (or block (not (djot--ambiguous-brace-attr-p str pos end)))
                (setq next (djot--parse-attrs-at str pos end)))
      (push (car next) groups)
      (setq pos (cdr next)))
    (cons (djot--finish-attrs groups) pos)))

(defsubst djot--parse-consecutive-attrs (str pos &optional lim replay)
  "Parse adjacent inline attribute groups at POS in STR up to LIM.
Pass REPLAY to the first attempt.  Braced delimiter openers (`{_' and
`{-') are never parsed as inline attributes.  A later invalid group is
tried separately after the valid prefix has been consumed."
  (let ((end (or lim (length str))))
    (when (and (< pos end) (= (aref str pos) ?\{)
               (not (djot--ambiguous-brace-attr-p str pos end)))
      (let ((first (djot--parse-attrs-at str pos end nil replay)))
        (when first
          (if (and (< (cdr first) end) (= (aref str (cdr first)) ?\{))
              (djot--more-attrs str first end)
            first))))))

(defun djot--index-inline-attrs (str pos end pairs replay)
  "Try the groups at POS in STR up to END, storing a success in PAIRS.
REPLAY is the half-open region (START . LIMIT) of an earlier candidate.
During recovery the scanner still sees ordinary inline syntax but
cannot begin another attribute inside the failed comment or value."
  (when (>= pos (cdr replay))
    (setcar replay pos)
    (let ((group (djot--parse-consecutive-attrs str pos end replay)))
      (when group (puthash pos group pairs)))))

(defsubst djot--inline-attrs (str pos end pairs)
  "Read adjacent attributes at POS in STR before END.
If PAIRS exists, it already contains all valid groups in this slice."
  (when (and (< pos end) (= (aref str pos) ?\{))
    (if pairs
        (let ((entry (gethash pos pairs)))
          (and (consp entry) (<= (cdr entry) end) entry))
      (djot--parse-consecutive-attrs str pos end))))

;;;; Line & Block Helpers

(defun djot--split-lines (str)
  "Split STR at LF or CRLF, omitting the final empty line."
  ;; Collect lines in one pass, then build the random-access vector.
  (let ((pos 0) lines nl)
    (while (setq nl (string-search "\n" str pos))
      (push (if (= pos nl)
                ""
              (let ((end (if (= (aref str (1- nl)) ?\r) (1- nl) nl)))
                (substring str pos end)))
            lines)
      (setq pos (1+ nl)))
    (when (or (null lines) (< pos (length str)))
      (push (substring str pos) lines))
    (vconcat (nreverse lines))))

(defsubst djot--scan-hspace (str pos end)
  "Advance POS past horizontal ASCII whitespace in STR up to END."
  (while (and (< pos end) (djot--hspace-p (aref str pos)))
    (setq pos (1+ pos)))
  pos)

(defsubst djot--trim-end-hspace (str pos end)
  "Retreat END past trailing horizontal ASCII whitespace in STR down to POS."
  (while (and (> end pos) (djot--hspace-p (aref str (1- end))))
    (setq end (1- end)))
  end)

(defsubst djot--escaped-space-end (s start end lim)
  "Adjust trimmed END in S[START..LIM) to keep an escaped trailing space.
Preserve one space at END when preceded by an odd number of backslashes."
  (if (and (< end lim) (> end start)
           (= (aref s (1- end)) ?\\)
           (= (aref s end) ?\s))
      (let ((k (1- end)))
        (while (and (> k start) (= (aref s (1- k)) ?\\))
          (setq k (1- k)))
        (if (zerop (logand (- end k) 1)) end (1+ end)))
    end))

(defsubst djot--first-nonblank-pos (line)
  "Return index of the first non-space/tab character in LINE, or nil if blank."
  (when (> (length line) 0)
    (if (djot--hspace-p (aref line 0))
        (string-match-p "[^ \t]" line 1)
      0)))

(defsubst djot--trim-left-hws (str)
  "Strip leading spaces and tabs from STR without allocating when unindented."
  (let ((len (length str)))
    (if (and (> len 0) (djot--hspace-p (aref str 0)))
        (let ((i (djot--scan-hspace str 1 len)))
          (substring str i))
      str)))

(defsubst djot--paragraph-last-end (src beg end partial &optional item)
  "Return trimmed end offset in SRC[BEG..END) for a paragraph's last line.
Trim trailing ASCII spaces, leaving tabs to the inline reader.
If PARTIAL (or single-line ITEM), keep an escaped trailing space."
  (let ((stop end))
    (while (and (> stop beg) (eq (aref src (1- stop)) ?\s))
      (setq stop (1- stop)))
    (when (and partial (< stop end))
      (let ((pos stop))
        (while (and (> pos beg) (eq (aref src (1- pos)) ?\\))
          (setq pos (1- pos)))
        (when (eq (logand (- stop pos) 1) 1)
          (setq stop (if item (1+ stop) end)))))
    stop))

(defun djot--thematic-break-stop (line start end)
  "Return nil for a thematic break in LINE[START..END).
Otherwise return the first disallowed character's offset, or END
when there are fewer than three markers."
  (let ((i start) (count 0) stop)
    (while (and (not stop) (< i end))
      (let ((c (aref line i)))
        (cond ((or (= c ?-) (= c ?*)) (setq count (1+ count)))
              ((not (djot--hspace-p c)) (setq stop i))))
      (setq i (1+ i)))
    (or stop (and (< count 3) end))))

(defun djot--thematic-break-p (line &optional start end)
  "Return non-nil if LINE[START..END) is a Djot thematic break."
  (not (djot--thematic-break-stop line (or start 0) (or end (length line)))))

(defsubst djot--heading-or-term-end (str start end)
  "Trim STR from START to END while keeping an escaped final space."
  (djot--escaped-space-end str start (djot--trim-end-hspace str start end) end))

(defun djot--heading-bounds (str start end)
  "Match a Djot heading in STR[START..END) without allocating text.
Return (LEVEL TEXT-BEG . END) or nil.  Keep any trailing whitespace."
  (let ((i (djot--scan-hspace str start end)))
    (when (and (< i end) (eq (aref str i) ?#))
      (let ((hstart i))
        (while (and (< i end) (eq (aref str i) ?#))
          (setq i (1+ i)))
        (let ((level (- i hstart)))
          (when (or (eq i end) (djot--hspace-p (aref str i)))
            (setq i (djot--scan-hspace str i end))
            (cons level (cons i end))))))))

(defun djot--heading-match (line &optional start end)
  "Match a Djot heading on LINE[START..END).  Return (LEVEL . TEXT) or nil."
  (when-let* ((b (djot--heading-bounds line (or start 0)
                                       (or end (length line)))))
    (let* ((tb (cadr b))
           (te (djot--heading-or-term-end line tb (cddr b))))
      (cons (car b) (if (= tb te) "" (substring line tb te))))))

(defun djot--code-fence-match (line &optional start end)
  "Match a Djot code fence opener on LINE[START..END).
Return (CHAR COUNT INFO-STR INDENT) or nil."
  (let* ((base (or start 0))
         (len (or end (length line)))
         (i (djot--scan-hspace line base len)))
    (when (< (+ i 2) len)
      (let ((ch (aref line i)))
        (when (and (or (= ch ?`) (= ch ?~))
                   (= (aref line (1+ i)) ch)
                   (= (aref line (+ i 2)) ch))
          (let ((indent (- i base))
                (fstart i))
            (setq i (+ i 3))
            (while (and (< i len) (= (aref line i) ch))
              (setq i (1+ i)))
            (let ((cnt (- i fstart)))
              (setq i (djot--scan-hspace line i len))
              (let ((stop (djot--trim-end-hspace line i len))
                    (k i) (ok t))
                ;; Code fences exclude backticks from the info token.
                (while (and ok (< k stop))
                  (let ((c (aref line k)))
                    (if (or (djot--hspace-p c) (= c ?`))
                        (setq ok nil)
                      (setq k (1+ k)))))
                (when ok
                  (list ch cnt
                        (if (= i stop) "" (substring line i stop))
                        indent))))))))))

(defun djot--div-fence-match (line &optional start end)
  "Match a Djot fenced div opener on LINE[START..END).
Return (COUNT CLASS INDENT) or nil."
  (let* ((base (or start 0))
         (len (or end (length line)))
         (i (djot--scan-hspace line base len)))
    (when (and (< (+ i 2) len)
               (= (aref line i) ?:)
               (= (aref line (1+ i)) ?:)
               (= (aref line (+ i 2)) ?:))
      (let ((indent (- i base))
            (fstart i))
        (setq i (+ i 3))
        (while (and (< i len) (= (aref line i) ?:))
          (setq i (1+ i)))
        (let ((cnt (- i fstart)))
          (setq i (djot--scan-hspace line i len))
          (let ((cstart i))
            (while (and (< i len) (djot--attr-ident-char-p (aref line i)))
              (setq i (1+ i)))
            (let ((cend i))
              (setq i (djot--scan-hspace line i len))
              (when (= i len)
                (list cnt
                      (if (= cstart cend) "" (substring line cstart cend))
                      indent)))))))))

(defun djot--quote-content-start (line pos &optional end)
  "Return the body offset after a quote marker in LINE[POS..END), or nil."
  (let* ((stop (or end (length line)))
         (i (djot--scan-hspace line pos stop)))
    (when (and (< i stop) (= (aref line i) ?>))
      (setq i (1+ i))
      (cond
       ((= i stop) stop)
       ((= (aref line i) ?\s) (1+ i))
       ((= (aref line i) ?\t)
        ;; Preserve the empty line produced by a tab-only quote.
        (if (= (djot--scan-hspace line (1+ i) stop) stop) stop (1+ i)))))))

(defsubst djot--caption-start (line pos &optional end)
  "Return the content offset of a caption at POS in LINE up to END."
  (let ((stop (or end (length line))))
    (when (and (< (1+ pos) stop) (= (aref line pos) ?^)
               (djot--hspace-p (aref line (1+ pos))))
      (djot--scan-hspace line (+ pos 2) stop))))

(defconst djot--roman-val-table
  (let ((ct (make-char-table 'djot--char-table nil)))
    (dolist (pair '((?i . 1) (?I . 1) (?v . 5) (?V . 5) (?x . 10) (?X . 10)
                    (?l . 50) (?L . 50) (?c . 100) (?C . 100)
                    (?d . 500) (?D . 500) (?m . 1000) (?M . 1000)))
      (aset ct (car pair) (cdr pair)))
    ct)
  "Lookup char-table mapping Roman numeral characters to integer values.")

(defconst djot--list-fc-table
  (let ((ct (make-char-table 'djot--char-table nil)))
    (set-char-table-range ct '(?a . ?z) 'lower-alpha)
    (set-char-table-range ct '(?A . ?Z) 'upper-alpha)
    (set-char-table-range ct '(?0 . ?9) 'decimal)
    ;; A single Roman letter can be disambiguated by the next list item.
    (dolist (c '(?i ?v ?x ?l ?c ?d ?m)) (aset ct c 'lower-roman))
    (dolist (c '(?I ?V ?X ?L ?C ?D ?M)) (aset ct c 'upper-roman))
    (dolist (c '(?- ?* ?+ ?:)) (aset ct c 'bullet))
    (aset ct ?\( 'paren)
    ct)
  "Lookup char-table classifying first non-blank characters for list markers.")

(defconst djot--subblock-starter-table
  (djot--make-char-table nil '(?\{ ?\[ ?- ?* ?# ?` ?~ ?: ?> ?| ?^))
  "Lookup char-table for characters that can initiate a non-paragraph block.")

(defsubst djot--roman-char-val (ch)
  "Return integer value of Roman numeral character CH, or nil."
  (aref djot--roman-val-table ch))

(defun djot--roman-to-int (str)
  "Convert Roman numeral STR to integer, or nil if invalid.
Scan right-to-left over `[ivxlcdm]+' to match djot.js and jotdown."
  (let ((i (1- (length str)))
        (total 0)
        (prev 0)
        (ok (> (length str) 0)))
    (while (and ok (>= i 0))
      (let ((cur (djot--roman-char-val (aref str i))))
        (if (null cur)
            (setq ok nil)
          (setq total (if (< cur prev) (- total cur) (+ total cur))
                prev cur
                i (1- i)))))
    (when ok total)))

;; List marker match tuple:
;;   [0] kind (`bullet' | `task' | `definition' | `ordered')
;;   [1] marker ("-" | "*" | "+" | ":" | "." | ")" | "()")
;;   [2] style (decimal, lower/upper Roman, lower/upper alpha, or nil)
;;   [3] start (integer or nil)
;;   [4] indent (leading space count)
;;   [5] body start in the original line, after the marker and space
;;   [6] task (`checked' | `unchecked' | nil)
;;   [7] inner (ordered marker digits/letters or nil)

(cl-defstruct (djot--lm (:type vector) (:constructor nil) (:copier nil))
  "Matched list item marker tuple."
  kind marker style start indent body-start task inner)

(defsubst djot--list-plausible-p (line fpos &optional item end)
  "Can LINE[FPOS..END) start a list item at its first nonblank position FPOS?
In a single-line ITEM, keep possible numbers on the block path so
that escaped spaces at EOF retain their original trimming rule."
  (let ((cls (aref djot--list-fc-table (aref line fpos))))
    (when cls
      (let* ((limit (or end (length line)))
             (p1 (1+ fpos))
             (next (and (< p1 limit) (aref line p1))))
        (cond
         ((eq cls 'bullet) (or (null next) (djot--hspace-p next)))
         ((eq cls 'paren) t)
         ((or (eq next ?.) (eq next ?\))) t)
         ;; Reject words like "List" before scanning an ordered token.
         ((memq cls '(lower-roman upper-roman decimal))
          (or item (and next (eq (aref djot--list-fc-table next) cls)))))))))

(defsubst djot--ordered-marker-match (line pos indent pred-only &optional end)
  "Read an ordered list marker at POS in LINE up to END with INDENT.
Return t for a PRED-ONLY match, otherwise the list-marker vector."
  (let* ((limit (or end (length line)))
         (paren (eq (aref line pos) ?\())
         (beg (if paren (1+ pos) pos)))
    (when (< beg limit)
      (let* ((first (aref line beg))
             (style (aref djot--list-fc-table first))
             (stop (pcase style
                     ((or 'lower-alpha 'upper-alpha) (1+ beg))
                     ((or 'decimal 'lower-roman 'upper-roman)
                      (let ((i (1+ beg)))
                        (while (and (< i limit)
                                    (eq (aref djot--list-fc-table (aref line i))
                                        style))
                          (setq i (1+ i)))
                        i)))))
        (when (and stop (< stop limit))
          (let* ((ch (aref line stop))
                 (marker (cond (paren (and (eq ch ?\)) "()"))
                               ((eq ch ?.) ".")
                               ((eq ch ?\)) ")")))
                 (after (1+ stop)))
            (when (and marker
                       (or (eq after limit)
                           (djot--hspace-p (aref line after))))
              (if pred-only
                  t
                (let* ((token (substring line beg stop))
                       (number (pcase style
                                 ('decimal (string-to-number token))
                                 ((or 'lower-roman 'upper-roman)
                                  (djot--roman-to-int token))
                                 ('lower-alpha (1+ (- first ?a)))
                                 ('upper-alpha (1+ (- first ?A))))))
                  (vector 'ordered marker style number indent
                          (min limit (1+ after)) nil token))))))))))

(defun djot--list-marker-match (line &optional pred-only offset end)
  "Match a Djot list item marker on LINE[OFFSET..END).
When PRED-ONLY is non-nil, return t on match without allocating a tuple.
Otherwise return an 8-slot list-marker vector."
  (let* ((base (or offset 0))
         (len (or end (length line)))
         (pos (djot--scan-hspace line base len))
         (indent (- pos base)))
    (when (< pos len)
      (let ((fc (aref line pos))
            (p1 (1+ pos)))
        (cond
         ;; Bullet or task list: - / * / +
         ((or (eq fc ?-) (eq fc ?*) (eq fc ?+))
          (when (or (eq p1 len) (djot--hspace-p (aref line p1)))
            (if pred-only
                t
              (let ((marker (cond ((eq fc ?-) "-") ((eq fc ?*) "*") (t "+"))))
                (if (and (<= (+ pos 5) len)
                         (eq (aref line p1) ?\s)
                         (eq (aref line (+ pos 2)) ?\[)
                         (let ((tc (aref line (+ pos 3))))
                           (or (eq tc ?\s) (eq tc ?x) (eq tc ?X)))
                         (eq (aref line (+ pos 4)) ?\])
                         (or (eq (+ pos 5) len)
                             (djot--hspace-p (aref line (+ pos 5)))))
                    (vector 'task marker nil nil indent
                            (min len (+ pos 6))
                            (if (eq (aref line (+ pos 3)) ?\s)
                                'unchecked
                              'checked)
                            nil)
                  (vector 'bullet marker nil nil indent
                          (min len (1+ p1))
                          nil nil))))))
         ;; Definition list: :
         ((eq fc ?:)
          (when (or (eq p1 len) (djot--hspace-p (aref line p1)))
            (if pred-only
                t
              (vector 'definition ":" nil nil indent
                      (min len (+ pos 2))
                      nil nil))))
         (t (djot--ordered-marker-match line pos indent pred-only len)))))))

(defsubst djot--list-marker-at (src fpos col pred-only line-end)
  "Match a list marker in SRC[COL..LINE-END) with first nonblank at FPOS.
Exclude thematic breaks (`- - -`, `* * *'), which take precedence over lists.
Pass PRED-ONLY through to `djot--list-marker-match'."
  (and (< fpos line-end)
       (djot--list-plausible-p src fpos nil line-end)
       (not (and (memq (aref src fpos) '(?- ?*))
                 (djot--thematic-break-p src fpos line-end)))
       (djot--list-marker-match src pred-only col line-end)))

(defun djot--table-code-end (line hit end &optional literal)
  "Skip a verbatim span at HIT in LINE before END.
If unclosed, return nil or skip just the backtick run when LITERAL."
  (let ((i (1+ hit)))
    (while (and (< i end) (eq (aref line i) ?`))
      (setq i (1+ i)))
    (let* ((width (- i hit))
           (close (djot--find-matching-backticks line i width end)))
      (if close (+ close width) (and literal i)))))

(defsubst djot--find-char (str ch pos end)
  "Return first index of CH in STR[POS..END), or nil."
  (while (and (< pos end) (/= (aref str pos) ch))
    (setq pos (1+ pos)))
  (and (< pos end) pos))

(defun djot--table-end-visible-p (line start end)
  "Check that the pipe at END in LINE is unescaped and outside code.
Begin scanning at START."
  ;; LINE can be the entire document.  Stop at the physical newline
  ;; so repeated row checks never search through the following rows.
  (let ((pos start) hit)
    (while (and pos (< pos end)
                (setq hit (string-match-p "[\\`\n]" line pos))
                (< hit end))
      (setq pos (pcase (aref line hit)
                  (?\\ (and (< (1+ hit) end) (+ hit 2)))
                  (?` (djot--table-code-end line hit end))
                  (_ (1+ hit)))))
    (and pos t)))

(defun djot--table-separator-alignments (line start end)
  "Return alignments for the separator between START and END in LINE."
  (let ((i start) aligns (ok t))
    (while (and ok (< i end))
      (let* ((bar (string-search "|" line i))
             (cend (djot--trim-end-hspace line i bar))
             (left (and (< i cend) (= (aref line i) ?:)))
             (right (and (> cend i) (= (aref line (1- cend)) ?:)))
             (beg (if left (1+ i) i))
             (stop (if right (1- cend) cend)))
        (setq i beg)
        (while (and (< i stop) (= (aref line i) ?-))
          (setq i (1+ i)))
        (if (and (> i beg) (= i stop))
            (push (cond ((and left right) 'center)
                        (left 'left)
                        (right 'right)
                        (t 'default))
                  aligns)
          (setq ok nil))
        (setq i (1+ bar))))
    (and ok (= i (1+ end)) (nreverse aligns))))

(defsubst djot--table-cell-end (s start end lim)
  "Adjust trimmed cell END in S[START..LIM) to keep an escaped trailing space."
  (djot--escaped-space-end s start end lim))

(defsubst djot--slice-table-cell (s seg lim)
  "Extract trimmed table cell slice S[SEG..LIM), preserving trailing `\\ '."
  (let* ((start (djot--scan-hspace s seg lim))
         (end (djot--table-cell-end
               s start (djot--trim-end-hspace s start lim) lim)))
    (cond
     ((>= start end) "")
     ((and (= start 0) (= end (length s))) s)
     (t (substring s start end)))))

(defun djot--table-cell-with-map (line segs base)
  "Build (TEXT . SMAP) from reversed raw (BEG . END) SEGS in LINE at BASE."
  (let ((ordered (nreverse segs))
        (parts nil))
    (dolist (s ordered)
      (push (substring line (car s) (cdr s)) parts))
    (let* ((joined (apply #'concat (nreverse parts)))
           (jlen (length joined))
           (ts (djot--scan-hspace joined 0 jlen))
           (te (djot--table-cell-end
                joined ts (djot--trim-end-hspace joined ts jlen) jlen)))
      (if (>= ts te)
          (cons "" nil)
        (let ((text (if (and (= ts 0) (= te jlen))
                        joined
                      (substring joined ts te)))
              (lpos 0)
              (mapped nil))
          (dolist (s ordered)
            (let* ((rbeg (car s))
                   (slen (- (cdr s) rbeg))
                   (lend (+ lpos slen))
                   (cs (max lpos ts))
                   (ce (min lend te)))
              (when (< cs ce)
                (push (vector (- cs ts) (- ce ts)
                              (+ base rbeg (- cs lpos)))
                      mapped))
              (setq lpos lend)))
          (let ((vec (vconcat (nreverse mapped))))
            (cons text (if (= (length vec) 1)
                           (aref (aref vec 0) 2)
                         vec))))))))

(defun djot--split-table-cells (line start end &optional with-maps base)
  "Split LINE at unescaped pipes from START through the pipe at END.
Return nil if the last pipe is escaped or inside code.  When WITH-MAPS
is non-nil, return ((TEXT . SMAP) ...) offset by BASE."
  (let ((i start) (seg start) (base (or base 0)) cells parts)
    ;; The final pipe at END terminates the last cell just like any other.
    (while (and i (<= i end))
      (let* ((hit (string-match-p "[\\`|]" line i))
             (ch (aref line hit)))
        (cond
         ((= ch ?|)
          (if with-maps
              (if parts
                  (progn
                    (when (> hit seg) (push (cons seg hit) parts))
                    (push (djot--table-cell-with-map line parts base) cells)
                    (setq parts nil))
                (let* ((s (djot--scan-hspace line seg hit))
                       (e (djot--table-cell-end
                           line s (djot--trim-end-hspace line s hit) hit)))
                  (push (if (< s e)
                            (cons (substring line s e) (+ base s))
                          (cons "" nil))
                        cells)))
            (if parts
                (progn
                  (when (> hit seg) (push (substring line seg hit) parts))
                  (let ((joined (apply #'concat (nreverse parts))))
                    (push (djot--slice-table-cell joined 0 (length joined))
                          cells))
                  (setq parts nil))
              (push (djot--slice-table-cell line seg hit) cells)))
          (setq i (1+ hit) seg i))
         ((= ch ?`)
          (setq i (djot--table-code-end line hit end)))
         ;; A backslash quotes the next character.  Only a quoted pipe
         ;; needs to be unescaped here, before parsing the cell inlines.
         ((= (1+ hit) end) (setq i nil))
         ((= (aref line (1+ hit)) ?|)
          (if with-maps
              (progn
                (when (> hit seg) (push (cons seg hit) parts))
                (push (cons (1+ hit) (+ hit 2)) parts))
            (when (> hit seg) (push (substring line seg hit) parts))
            (push "|" parts))
          (setq i (+ hit 2) seg i))
         (t (setq i (+ hit 2))))))
    (and i (nreverse cells))))

(defsubst djot--table-final-pipe (line start &optional limit)
  "Return the last nonblank position in LINE before LIMIT if a pipe >= START."
  (let ((end (1- (or limit (length line)))))
    (while (and (>= end start) (djot--hspace-p (aref line end)))
      (setq end (1- end)))
    (and (>= end start) (= (aref line end) ?|) end)))

(defun djot--table-row-p (line first &optional limit)
  "Check the row opening at pipe FIRST in LINE up to LIMIT."
  (let* ((start (1+ first))
         (end (djot--table-final-pipe line start limit)))
    (and end (djot--table-end-visible-p line start end))))

(defun djot--table-row (line &optional first limit with-maps base)
  "Read LINE[FIRST..LIMIT) as (row . CELLS), (sep . ALIGNMENTS), or nil.
FIRST is the first nonblank position when already known.
When WITH-MAPS is non-nil, each cell is (TEXT . SMAP) offset by BASE."
  (let* ((lim (or limit (length line)))
         (first (or first
                    (let ((p (djot--scan-hspace line 0 lim)))
                      (and (< p lim) p)))))
    (when (and first (< first lim) (= (aref line first) ?|))
      (let* ((start (1+ first))
             (end (djot--table-final-pipe line start lim)))
        (when end
          (let ((sep (and (memq (aref line start) '(?- ?:))
                          (djot--table-separator-alignments line start end))))
            (if sep
                (cons 'sep sep)
              (when-let* ((cells (djot--split-table-cells
                                  line start end with-maps base)))
                (cons 'row cells)))))))))

(defun djot--find-unescaped-rbracket (line start end)
  "Return index of the first unescaped `]' in LINE[START..END), or nil."
  (let ((i start) found)
    (while (and (< i end) (not found))
      (let ((ch (aref line i)))
        (cond
         ((= ch ?\\) (setq i (+ i 2)))
         ((= ch ?\]) (setq found i))
         (t (setq i (1+ i))))))
    found))

(defun djot--link-def-match (line &optional start end)
  "Match a Djot link reference definition `[label]: url' in LINE[START..END).
Return (LABEL . URL) or nil."
  (let* ((len (or end (length line)))
         (i (djot--scan-hspace line (or start 0) len)))
    ;; Must start with `[', not `[^' (footnote definition)
    (when (and (< (+ i 2) len)
               (= (aref line i) ?\[)
               (/= (aref line (1+ i)) ?^))
      (let ((close (djot--find-unescaped-rbracket line (1+ i) len)))
        (when (and close
                   (> close (1+ i))
                   (< (1+ close) len)
                   (= (aref line (1+ close)) ?:)
                   (or (= (+ close 2) len)
                       (djot--hspace-p (aref line (+ close 2)))))
          (let ((ustart (djot--scan-hspace line (+ close 2) len)))
            (let ((uend ustart))
              (while (and (< uend len) (not (djot--hspace-p (aref line uend))))
                (setq uend (1+ uend)))
              (when (= (djot--scan-hspace line uend len) len)
                (cons (djot--normalize-ref line (1+ i) close)
                      (if (= ustart uend) ""
                        (substring line ustart uend)))))))))))

(defun djot--footnote-def-match (line &optional start end)
  "Match a footnote definition in LINE[START..END).
Return (LABEL . BODY-START) without copying the body, or nil."
  (let* ((len (or end (length line)))
         (i (djot--scan-hspace line (or start 0) len)))
    (when (and (< (+ i 3) len)
               (= (aref line i) ?\[)
               (= (aref line (1+ i)) ?^))
      (let ((close (djot--find-unescaped-rbracket line (+ i 2) len)))
        (when (and close (> close (+ i 2))
                   (< (1+ close) len) (= (aref line (1+ close)) ?:))
          (let ((body (+ close 2)))
            (when (or (= body len) (djot--hspace-p (aref line body)))
              (cons (djot--normalize-ref line (+ i 2) close)
                    (djot--scan-hspace line body len)))))))))

(defsubst djot--strip-indent-offset (str beg end n)
  "Advance BEG past up to N horizontal whitespace chars in STR[BEG..END)."
  (let ((limit (min end (+ beg n))))
    (while (and (< beg limit) (djot--hspace-p (aref str beg)))
      (setq beg (1+ beg)))
    beg))

(defsubst djot--code-fence-close-p (line ch cnt &optional start end)
  "Return non-nil if LINE[START..END) closes a fence of >= CNT copies of CH."
  (let* ((len (or end (length line)))
         (i (djot--scan-hspace line (or start 0) len)))
    (when (and (< i len) (= (aref line i) ch))
      (let ((fstart i))
        (while (and (< i len) (= (aref line i) ch))
          (setq i (1+ i)))
        (when (>= (- i fstart) cnt)
          (= (djot--scan-hspace line i len) len))))))

;;;; Single-Pass Open-Container Block Parser & Block IR

(cl-defstruct (djot--ctx (:type vector) (:copier nil)
                         (:constructor djot--make-ctx))
  "Document-wide parse context shared between Pass 1 and Pass 2."
  links footnotes used-ids src no-final-lf observer)

(cl-defstruct (djot--ir (:type vector) (:copier nil)
                        (:constructor djot--make-ir))
  "Flat block IR node with exact 0-based offsets in the source string."
  kind beg end body-beg close-beg attrs end-idx meta attr-beg attr-spans)

(cl-defstruct (djot--list-meta (:type vector) (:copier nil)
                               (:constructor djot--make-list-meta))
  "Mutable metadata for an `open-list' IR node, finalized during Pass 1."
  kind marker style start tight disambig-char)

(cl-defstruct (djot--heading-meta (:type vector) (:copier nil)
                                  (:constructor djot--make-heading-meta))
  "Metadata for a `heading' IR node."
  level slices id explicit-id nested-p multiline text)

(cl-defstruct (djot--code-meta (:type vector) (:copier nil)
                               (:constructor djot--make-code-meta))
  "Metadata for a `code' (or `raw-block') IR node."
  info indent slices closed-p text)

(cl-defstruct (djot--para-meta
               (:type vector) (:copier nil)
               (:constructor djot--make-para-meta
                             (slices single-item-p text)))
  "Metadata for a `paragraph' IR node."
  slices single-item-p text)

(cl-defstruct (djot--text-meta
               (:type vector) (:copier nil)
               (:constructor djot--make-text-meta (slices text)))
  "Metadata for a `term' or `caption' IR node."
  slices text)

(cl-defstruct (djot--table-meta
               (:type vector) (:copier nil)
               (:constructor djot--make-table-meta (rows &optional caption)))
  "Metadata for a `table' IR node."
  rows caption)

(cl-defstruct (djot--def-item
               (:type vector) (:copier nil)
               (:constructor djot--make-def-item (state item-beg body-beg)))
  "Definition list item state shared between `list-item' frame and IR."
  state item-beg body-beg)

(cl-defstruct (djot--code-leaf
               (:type vector) (:copier nil)
               (:constructor djot--make-code-leaf (char count info indent)))
  "Active fenced code block state stored in `djot--leaf-extra'."
  char count info indent)

(cl-defstruct (djot--heading-leaf
               (:type vector) (:copier nil)
               (:constructor djot--make-heading-leaf
                             (level nested-p &optional multiline)))
  "Active heading leaf state stored in `djot--leaf-extra'."
  level nested-p multiline)

(cl-defstruct (djot--link-def-leaf
               (:type vector) (:copier nil)
               (:constructor djot--make-link-def-leaf (label url0 indent)))
  "Active link-definition leaf state stored in `djot--leaf-extra'."
  label url0 indent)

(cl-defstruct (djot--fn-scope (:type vector) (:copier nil)
                              (:constructor djot--make-fn-scope))
  "Footnote and link-definition scope owned by `doc' and `footnote-def' frames."
  label direct nested links pos attr-beg attr-spans)

(cl-defstruct (djot--cframe (:type vector) (:copier nil)
                            (:constructor djot--make-cframe))
  "Open container frame on the Pass 1 stack.
EXTRA holds kind-specific data: div colon width, `djot--list-meta',
`djot--def-item' for definition items, or `djot--fn-scope'."
  kind ir indent min-indent same-line-col same-line-body
  pending-attrs pending-attrs-beg pending-attr-spans
  blank-seen ended-with-sublist prev-table out last-end extra)

(cl-defstruct (djot--leaf
               (:type vector) (:copier nil)
               (:constructor djot--make-leaf
                             (kind beg end &optional body-beg attrs slices
                                   extra single-item-p attr-beg attr-spans)))
  "Active leaf block accumulator at the tip of the Pass 1 stack."
  kind beg end body-beg attrs slices extra single-item-p attr-beg attr-spans)

(cl-defstruct (djot--fn (:type vector) (:copier nil)
                        (:constructor djot--make-fn))
  "Footnote reference queue and numbering state shared with HTML."
  queue numbers next-num tail)

(cl-defstruct (djot--pstate (:type vector) (:copier nil)
                            (:constructor djot--make-pstate))
  "Mutable Pull cursor state owned by a `djot-parser' oclosure."
  blocks cursor events ctx sections phase footnotes batch-head)

(cl-defstruct (djot--bstate (:type vector) (:copier nil)
                            (:constructor djot--make-bstate))
  "Mutable Pass 1 block-scanner state."
  src len cstack cdepth leaf free-leaf line-no next-pos headings used-ids
  same-line-frames note-depth multibyte-p no-lf observer)

(defsubst djot--bstate-alloc-leaf
    (bs kind beg end &optional body-beg attrs slices extra
        single-item-p attr-beg attr-spans)
  "Acquire BS's cached `djot--leaf' or allocate one for KIND at BEG..END.
Initializes BODY-BEG, ATTRS, SLICES, EXTRA, SINGLE-ITEM-P, ATTR-BEG,
and ATTR-SPANS."
  (let ((leaf (djot--bstate-free-leaf bs)))
    (if (not leaf)
        (djot--make-leaf kind beg end body-beg attrs slices extra
                         single-item-p attr-beg attr-spans)
      (setf (djot--bstate-free-leaf bs) nil
            (djot--leaf-kind leaf) kind
            (djot--leaf-beg leaf) beg
            (djot--leaf-end leaf) end
            (djot--leaf-body-beg leaf) body-beg
            (djot--leaf-attrs leaf) attrs
            (djot--leaf-slices leaf) slices
            (djot--leaf-extra leaf) extra
            (djot--leaf-single-item-p leaf) single-item-p
            (djot--leaf-attr-beg leaf) attr-beg
            (djot--leaf-attr-spans leaf) attr-spans)
      leaf)))

;;;; Pass 1 Helpers: Bounded Lookups, Attributes & IR Builders

(defsubst djot--ir-push (out node)
  "Push IR NODE onto OUT cell (COUNT . REVERSED-NODES) and return its index."
  (let ((idx (car out)))
    (setcar out (1+ idx))
    (setcdr out (cons node (cdr out)))
    idx))

(defsubst djot--cstack-push (bs frame)
  "Push container FRAME onto BS's growable stack."
  (let ((d (djot--bstate-cdepth bs))
        (vec (djot--bstate-cstack bs)))
    (when (= d (length vec))
      (let ((bigger (make-vector (* 2 d) nil)))
        (dotimes (k d) (aset bigger k (aref vec k)))
        (setq vec bigger)
        (setf (djot--bstate-cstack bs) vec)))
    (aset vec d frame)
    (setf (djot--bstate-cdepth bs) (1+ d))
    frame))

(defsubst djot--cstack-top (bs)
  "Return the innermost open container frame in BS."
  (aref (djot--bstate-cstack bs) (1- (djot--bstate-cdepth bs))))

(defsubst djot--div-closer-colons (str pos end)
  "Return closing div fence colon count at STR[POS..END), or nil."
  (when (and (< pos end) (eq (aref str pos) ?:))
    (let ((fence (djot--div-fence-match str pos end)))
      (and fence (string-empty-p (cadr fence)) (car fence)))))

(defun djot--cstack-matching-div (cstack depth colons)
  "Return `div' index in CSTACK[1..DEPTH) closed by COLONS, or -1.
Does not cross `blockquote' or `footnote-def'.  Closes one innermost div
per same-width fence, while a wider fence upgrades to an enclosing wider
div (e.g. `::::' closing an outer `::::' across an inner `:::')."
  (let ((k (1- depth))
        (found -1)
        (best-w 0))
    (while (> k 0)
      (let* ((cf (aref cstack k))
             (fk (djot--cframe-kind cf)))
        (cond
         ((eq fk 'div)
          (let ((w (djot--cframe-extra cf)))
            (when (and (<= w colons) (> w best-w))
              (setq found k best-w w))
            (when (= w colons)
              (setq k 0))))
         ((memq fk '(blockquote footnote-def))
          (setq k 0))))
      (setq k (1- k)))
    found))

(defsubst djot--cframe-touch-end (cf end)
  "Record END as the latest nonblank content end in CF."
  (when (and end (or (null (djot--cframe-last-end cf))
                     (> end (djot--cframe-last-end cf))))
    (setf (djot--cframe-last-end cf) end)))

(defsubst djot--cframe-same-line-base (cf)
  "Return the stripped base column for same-line content in CF, or nil."
  (when-let* ((sc (djot--cframe-same-line-col cf)))
    (+ sc (djot--cframe-min-indent cf))))

(defun djot--heading-without-notes (text)
  "Remove complete nonempty footnote labels from heading TEXT.
Each label extends to the first closing bracket.  If no bracket
remains, all subsequent openers belong to the literal suffix."
  (let ((start 0) (pos 0) open close parts)
    (while (and (setq open (string-search "[^" text pos))
                (setq close (string-search "]" text (+ open 2))))
      (setq pos (1+ close))
      (when (> close (+ open 2))
        (push (substring text start open) parts)
        (setq start pos)))
    (if (null parts)
        text
      (push (substring text start) parts)
      (apply #'concat (nreverse parts)))))

(defun djot--link-continuation-end (src col fpos end indent)
  "Return end of URL continuation in SRC[COL..END) if indented past INDENT.
FPOS is the first nonblank offset.  Continuation must be one nonblank chunk."
  (when (and (< fpos end) (> (- fpos col) indent))
    (let ((k fpos))
      (while (and (< k end) (not (djot--hspace-p (aref src k))))
        (setq k (1+ k)))
      (when (eq (djot--scan-hspace src k end) end) k))))

(defun djot--match-prefix-on-line (src line-beg line-end cstack cdepth)
  "Match CSTACK[1..CDEPTH) prefixes on SRC[LINE-BEG..LINE-END).
Return resulting column offset, or nil if any physical container mismatches."
  (let ((col line-beg) (ci 1) (ok t) fpos)
    (while (and ok (< ci cdepth))
      (let* ((cf (aref cstack ci))
             (k (djot--cframe-kind cf)))
        (cond
         ((or (eq k 'div) (eq k 'list)) nil)
         ((eq k 'blockquote)
          (let ((next (djot--quote-content-start src col line-end)))
            (if next (setq col next fpos nil) (setq ok nil))))
         (t
          (unless fpos (setq fpos (djot--scan-hspace src col line-end)))
          (let ((need (djot--cframe-min-indent cf)))
            (if (and (< fpos line-end) (>= (- fpos col) need))
                (setq col (+ col need))
              (setq ok nil))))))
      (setq ci (1+ ci)))
    (and ok col)))

(defun djot--next-attr-line (source)
  "Advance SOURCE to a nonblank continuation starting with a space."
  (when source
    (let* ((src (djot--attr-src-src source))
           (pos (djot--attr-src-next-pos source))
           (slen (length src))
           (sp (djot--attr-src-stack-pair source)))
      (when (< pos slen)
        (let* ((nl (string-search "\n" src pos))
               (raw-end (or nl slen))
               (lend (if (and nl (> raw-end pos)
                              (= (aref src (1- raw-end)) ?\r))
                         (1- raw-end) raw-end))
               (after (if nl (1+ nl) slen))
               (cstack (car sp))
               (cdepth (cdr sp))
               (col (djot--match-prefix-on-line
                     src pos lend cstack cdepth)))
          (when (and col (< col lend) (= (aref src col) ?\s))
            (let* ((fpos (djot--scan-hspace src col lend))
                   (dcol (and (< fpos lend)
                              (djot--div-closer-colons src fpos lend))))
              (when (and (< fpos lend)
                         (not (and dcol
                                   (>= (djot--cstack-matching-div
                                        cstack cdepth dcol)
                                       0))))
                (let ((line (substring src col lend)))
                  (setf (djot--attr-src-next-pos source) after
                        (djot--attr-src-current-line source)
                        line))))))))))

(defun djot--try-block-attrs-src (src fpos line-end next-pos cstack cdepth)
  "Read standalone block attribute groups at SRC[FPOS..LINE-END).
Advance NEXT-POS across space-indented continuations matching CSTACK[1..CDEPTH).
Return (ATTRS FINAL-NEXT-POS . FINAL-END) or nil."
  (let* ((slen (length src))
         (line (substring src fpos line-end))
         (source (and (< next-pos slen)
                      (djot--make-attr-src src next-pos line
                                           (cons cstack cdepth))))
         (res (djot--parse-attrs-at line 0 nil source)))
    (when res
      (let ((groups (list (car res)))
            (pos (cdr res))
            (more t))
        (when source
          (setq line (djot--attr-src-current-line source)))
        (while (and more (< pos (length line)) (= (aref line pos) ?\{))
          (let ((next (djot--parse-attrs-at line pos nil source)))
            (if next
                (progn
                  (push (car next) groups)
                  (setq pos (cdr next))
                  (when source
                    (setq line (djot--attr-src-current-line source))))
              (setq more nil))))
        (let ((end-ws (djot--trim-end-hspace line 0 (length line))))
          (when (= pos end-ws)
            (let ((final-next next-pos)
                  (final-end line-end))
              (when (and source
                         (/= (djot--attr-src-next-pos source) next-pos))
                (setq final-next (djot--attr-src-next-pos source)
                      final-end
                      (if (and (> final-next 0)
                               (= (aref src (1- final-next)) ?\n))
                          (let ((e (1- final-next)))
                            (if (and (> e 0) (= (aref src (1- e)) ?\r))
                                (1- e) e))
                        final-next)))
              (cons (djot--finish-attrs groups)
                    (cons final-next final-end)))))))))

(defun djot--block-line-kind (str pos end &optional next-pos cstack cdepth)
  "Classify nonblank STR[POS..END) for lazy or heading continuation.
When NEXT-POS, CSTACK and CDEPTH are given, recognize multiline block
attributes.  Return `paragraph', `caption', `container', a code fence
match, or nil."
  (let ((ch (aref str pos)) match)
    (cond
     ((and (memq ch '(?` ?~)) (setq match (djot--code-fence-match str pos end)))
      match)
     ((or (and (memq ch '(?- ?*)) (djot--thematic-break-p str pos end))
          (and (= ch ?:) (djot--div-fence-match str pos end))
          (and (= ch ?|) (djot--table-row-p str pos end))
          (and (= ch ?\{)
               (if next-pos
                   (djot--try-block-attrs-src
                    str pos end next-pos cstack cdepth)
                 (let* ((te (djot--trim-end-hspace str pos end))
                        (res (djot--parse-attrs-at str pos te)))
                   (when res
                     (when (< (cdr res) te)
                       (setq res (djot--more-attrs str res te t)))
                     (= (cdr res) te)))))
          (and (= ch ?\[) (djot--link-def-match str pos end)))
      nil)
     ((and (= ch ?^) (djot--caption-start str pos end)) 'caption)
     ((and (= ch ?#) (djot--heading-bounds str pos end)) 'container)
     ((and (= ch ?>) (setq match (djot--quote-content-start str pos end)))
      (and (< match end) 'container))
     ((and (= ch ?\[) (setq match (djot--footnote-def-match str pos end)))
      (and (< (cdr match) end) 'container))
     ((and (djot--list-plausible-p str pos nil end)
           (setq match (djot--list-marker-match str nil pos end)))
      (and (< (djot--lm-body-start match) end) 'container))
     (t 'paragraph))))

;;;; Slice Maps & Text Extraction

(defsubst djot--slices-contiguous-last (slices)
  "Return the final slice of non-empty SLICES if all are LF-contiguous, or nil."
  (let* ((prev (car slices))
         (tail (cdr slices))
         (ok t))
    (while (and ok tail)
      (let ((cur (car tail)))
        (if (eq (car cur) (1+ (cdr prev)))
            (setq prev cur tail (cdr tail))
          (setq ok nil))))
    (and ok prev)))

(defun djot--slices-text (src slices &optional sep)
  "Join SLICES of (BEG . END) in SRC with SEP (default \"\\n\")."
  (cond
   ((null slices) "")
   ((null (cdr slices))
    (let ((s (car slices)))
      (if (eq (car s) (cdr s)) "" (substring src (car s) (cdr s)))))
   (t
    (let ((last (and (or (null sep) (string= sep "\n"))
                     (djot--slices-contiguous-last slices))))
      (if last
          (substring src (caar slices) (cdr last))
        (let ((parts nil))
          (dolist (s slices)
            (push (if (= (car s) (cdr s)) "" (substring src (car s) (cdr s)))
                  parts))
          (mapconcat #'identity (nreverse parts) (or sep "\n"))))))))

(defun djot--ir-slices (ir)
  "Return the raw-source slice list ((BEG . END) ...) of block IR, or nil."
  (pcase (djot--ir-kind ir)
    ('paragraph (djot--para-meta-slices (djot--ir-meta ir)))
    ((or 'term 'caption)
     (when-let* ((tm (djot--ir-meta ir)))
       (djot--text-meta-slices tm)))
    ('orphan-caption (djot--ir-meta ir))
    ('heading (djot--heading-meta-slices (djot--ir-meta ir)))
    ('code (djot--code-meta-slices (djot--ir-meta ir)))))

(defun djot--slice-map-create (slices)
  "Build a lightweight logical-to-raw offset map for SLICES.
For a single slice (including coalesced contiguous lines), return its
integer raw start offset with zero allocation.  For multiple slices
joined by \"\\n\", return a vector of [LOGICAL-BEG LOGICAL-END RAW-BEG]
segments ordered by logical offset.  Return nil when SLICES is empty."
  (cond
   ((null slices) nil)
   ((null (cdr slices)) (caar slices))
   (t
    (let* ((count (length slices))
           (vec (make-vector count nil))
           (lpos 0)
           (i 0))
      (dolist (s slices)
        (let* ((rbeg (car s))
               (lend (+ lpos (- (cdr s) rbeg))))
          (aset vec i (vector lpos lend rbeg))
          (setq lpos (1+ lend)
                i (1+ i))))
      vec))))

(defun djot--slice-map-pos (smap pos &optional end-p)
  "Map 0-based logical offset POS through SMAP to a 0-based raw source offset.
SMAP is a value returned by `djot--slice-map-create' or table cell mapping.
When END-P is nil, zero-gap adjacent segments map boundary POS to the next
segment's start; when END-P is non-nil (exclusive range end), keep it at
the preceding segment's end."
  (cond
   ((integerp smap) (+ smap pos))
   ((vectorp smap)
    (let* ((n (length smap))
           (lo 0)
           (hi (1- n))
           (seg nil))
      (if end-p
          (if (<= n 8)
              (while (and (< lo n) (null seg))
                (let ((cur (aref smap lo)))
                  (if (<= pos (aref cur 1))
                      (setq seg cur)
                    (setq lo (1+ lo)))))
            (while (< lo hi)
              (let ((mid (ash (+ lo hi) -1)))
                (if (<= pos (aref (aref smap mid) 1))
                    (setq hi mid)
                  (setq lo (1+ mid)))))
            (setq seg (aref smap lo)))
        ;; Character start lookup: pick the last segment with lbeg <= pos.
        (if (<= n 8)
            (progn
              (while (and (< (1+ lo) n)
                          (<= (aref (aref smap (1+ lo)) 0) pos))
                (setq lo (1+ lo)))
              (setq seg (aref smap lo)))
          (while (< lo hi)
            (let ((mid (ash (+ lo hi 1) -1)))
              (if (<= (aref (aref smap mid) 0) pos)
                  (setq lo mid)
                (setq hi (1- mid)))))
          (setq seg (aref smap lo))))
      (let ((chosen (or seg (aref smap (1- n)))))
        (let ((lbeg (aref chosen 0))
              (lend (aref chosen 1))
              (rbeg (aref chosen 2)))
          (+ rbeg (max 0 (min (- pos lbeg) (- lend lbeg))))))))))

(defsubst djot--slice-map-span (smap beg end)
  "Map logical half-open range [BEG, END) through SMAP to (RAW-BEG . RAW-END)."
  (if (integerp smap)
      (cons (+ smap beg) (+ smap end))
    (cons (djot--slice-map-pos smap beg)
          (djot--slice-map-pos smap end t))))

(defun djot--slice-map-end (smap text end)
  "Map exclusive logical END in TEXT through SMAP after trailing whitespace."
  (while (and (> end 0) (djot--ws-char-p (aref text (1- end))))
    (setq end (1- end)))
  (and smap (> end 0) (1+ (djot--slice-map-pos smap (1- end)))))

(defconst djot--block-starter-table
  (let ((v (make-vector 128 nil)))
    (aset v ?` 'code)
    (aset v ?~ 'code)
    (aset v ?\{ 'attr)
    (aset v ?# 'heading)
    (aset v ?\[ 'bracket)
    (aset v ?: 'colon)
    (aset v ?^ 'caption)
    (aset v ?> 'quote)
    (aset v ?- 'rule-or-list)
    (aset v ?* 'rule-or-list)
    (aset v ?| 'table)
    (aset v ?+ 'list)
    (aset v ?\( 'list)
    (let ((c ?0))
      (while (<= c ?9) (aset v c 'list) (setq c (1+ c))))
    (let ((c ?a))
      (while (<= c ?z) (aset v c 'list) (setq c (1+ c))))
    (let ((c ?A))
      (while (<= c ?Z) (aset v c 'list) (setq c (1+ c))))
    v)
  "ASCII first-character dispatch table for Pass 1 block openers.")

;;;; Pass 1 State Machine: Closing Leaves

(defsubst djot--pass1-in-note-p (bs)
  "Return non-nil if Pass 1 state BS is inside a footnote definition."
  (> (djot--bstate-note-depth bs) 0))

(defun djot--pass1-note-owner (bs)
  "Return the innermost `footnote-def' or `doc' frame on BS's stack."
  (let ((cstack (djot--bstate-cstack bs))
        (i (1- (djot--bstate-cdepth bs))))
    (while (and (> i 0)
                (not (eq (djot--cframe-kind (aref cstack i)) 'footnote-def)))
      (setq i (1- i)))
    (aref cstack i)))

(defsubst djot--pass1-consume-attrs (cf)
  "Finalize and clear pending block attributes on CF.
Return nil when no attributes are pending, or (ATTRS ATTRS-BEG . ATTR-SPANS)."
  (when-let* ((groups (djot--cframe-pending-attrs cf)))
    (let ((abeg (djot--cframe-pending-attrs-beg cf))
          (spans (nreverse (djot--cframe-pending-attr-spans cf))))
      (setf (djot--cframe-pending-attrs cf) nil
            (djot--cframe-pending-attrs-beg cf) nil
            (djot--cframe-pending-attr-spans cf) nil)
      (cons (djot--finish-attrs groups) (cons abeg spans)))))

(defun djot--pass1-start-def-body (cf beg)
  "Emit `open-definition' for definition item CF starting at BEG."
  (let* ((dinfo (djot--cframe-extra cf))
         (ir (djot--make-ir :kind 'open-definition
                            :beg nil :end beg :body-beg nil :meta dinfo)))
    (djot--ir-push (djot--cframe-out cf) ir)
    (setf (djot--def-item-state dinfo) 'body
          (djot--cframe-ir cf) ir)))

(defsubst djot--pass1-note-def-beg (cf beg)
  "Record BEG as the start of CF's definition body if still unset."
  (let ((dinfo (and (eq (djot--cframe-kind cf) 'list-item)
                    (djot--cframe-extra cf))))
    (when (and dinfo (eq (djot--def-item-state dinfo) 'body))
      (let ((dir (djot--cframe-ir cf)))
        (when (and dir (null (djot--ir-beg dir)))
          (setf (djot--ir-beg dir) beg
                (djot--ir-body-beg dir) beg))))))

(defsubst djot--leaf-append-slice (leaf beg end &optional coalesce)
  "Append slice (BEG . END) to reversed slices of LEAF.
When COALESCE is non-nil and the new slice starts right after the
previous slice's LF, extend the previous slice in place."
  (let ((sl (djot--leaf-slices leaf)))
    (if (and coalesce sl (eq beg (1+ (cdar sl))))
        (setcdr (car sl) end)
      (setf (djot--leaf-slices leaf) (cons (cons beg end) sl)))))

(defun djot--paragraph-slices-text (src slices partial single-item-p)
  "Extract paragraph text for SLICES in SRC without touching sliced strings."
  (if (null (cdr slices))
      (let* ((s (car slices))
             (b (car s))
             (e (cdr s)))
        (substring src b (djot--paragraph-last-end
                          src b e partial single-item-p)))
    (let ((last (djot--slices-contiguous-last slices)))
      (if last
          (substring src (caar slices)
                     (djot--paragraph-last-end
                      src (car last) (cdr last) partial nil))
        (let ((rem slices) parts)
          (while (cdr rem)
            (let ((s (pop rem)))
              (push (substring src (car s) (cdr s)) parts)))
          (let* ((s (car rem))
                 (b (car s)) (e (cdr s)))
            (push (substring src b (djot--paragraph-last-end
                                    src b e partial nil))
                  parts))
          (mapconcat #'identity (nreverse parts) "\n"))))))

(defun djot--code-slices-text (src slices indent partial)
  "Extract code-block body for SLICES in SRC with INDENT and PARTIAL flag."
  (if (null slices)
      ""
    (let ((contig-last (and (zerop indent)
                            (djot--slices-contiguous-last slices))))
      (if contig-last
          (let ((b0 (caar slices)) (e1 (cdr contig-last)))
            (cond
             (partial (substring src b0 e1))
             ((and (< e1 (length src)) (eq (aref src e1) ?\n))
              (substring src b0 (1+ e1)))
             (t (concat (substring src b0 e1) "\n"))))
        (let (parts)
          (dolist (s slices)
            (let ((beg (if (zerop indent)
                           (car s)
                         (djot--strip-indent-offset
                          src (car s) (cdr s) indent))))
              (push (if (>= beg (cdr s)) "" (substring src beg (cdr s)))
                    parts)))
          (unless partial (push "" parts))
          (mapconcat #'identity (nreverse parts) "\n"))))))

(defun djot--pass1-close-leaf (bs &optional closed-code-p close-beg close-end)
  "Finalize and emit the active leaf in BS, clearing `leaf'.
CLOSED-CODE-P marks a closed code fence spanning CLOSE-BEG..CLOSE-END."
  (when-let* ((leaf (djot--bstate-leaf bs)))
    (setf (djot--bstate-leaf bs) nil)
    (let* ((cf (djot--cstack-top bs))
           (out (djot--cframe-out cf))
           (src (djot--bstate-src bs))
           (mb (djot--bstate-multibyte-p bs))
           (kind (djot--leaf-kind leaf))
           (beg (djot--leaf-beg leaf))
           (abeg (or (djot--leaf-attr-beg leaf) beg))
           (aspans (djot--leaf-attr-spans leaf))
           (end (or close-end (djot--leaf-end leaf)))
           (attrs (djot--leaf-attrs leaf))
           (slices (djot--leaf-slices leaf)))
      ;; Only trim the last content line.  Earlier spaces may be verbatim.
      (when (and slices (memq kind '(heading term)))
        (let ((tail (car slices)))
          (setcdr tail (djot--heading-or-term-end src (car tail) (cdr tail)))))
      (when (cdr slices) (setq slices (nreverse slices)))
      (unless (eq kind 'term) (djot--pass1-note-def-beg cf abeg))
      (pcase kind
        ('paragraph
         (let* ((single-p (djot--leaf-single-item-p leaf))
                (partial (and (djot--bstate-no-lf bs)
                              (= end (djot--bstate-len bs))))
                (pre (when mb
                       (djot--paragraph-slices-text
                        src slices partial single-p))))
           (djot--ir-push
            out (djot--make-ir
                 :kind 'paragraph :beg beg :end end :attrs attrs :attr-beg abeg
                 :attr-spans aspans
                 :meta (djot--make-para-meta slices single-p pre)))
           (djot--cframe-touch-end cf end)))
        ('term
         (let ((pre (when mb (djot--slices-text src slices "\n"))))
           (djot--ir-push
            out (djot--make-ir :kind 'term :beg beg :end end :attr-beg beg
                               :meta (djot--make-text-meta slices pre)))
           (djot--cframe-touch-end cf end)
           (djot--pass1-start-def-body cf end)))
        ('heading
         (let* ((hl (djot--leaf-extra leaf))
                (level (djot--heading-leaf-level hl))
                (nested-p (djot--heading-leaf-nested-p hl))
                (multiline (djot--heading-leaf-multiline hl))
                ;; Slice heading text monotonically without touching it here;
                ;; footnote stripping runs in `djot--resolve-pass1-headings'.
                (htext (djot--slices-text src slices "\n"))
                (explicit-id (cdr (assoc "id" attrs)))
                (hmeta (djot--make-heading-meta
                        :level level :slices slices :id nil
                        :explicit-id explicit-id :nested-p nested-p
                        :multiline multiline :text htext))
                (ir (djot--make-ir :kind 'heading :beg beg :end end
                                   :body-beg (djot--leaf-body-beg leaf)
                                   :attrs attrs :attr-beg abeg
                                   :attr-spans aspans :meta hmeta)))
           (djot--ir-push out ir)
           ;; Resolve IDs and implicit links in document order for all
           ;; headings (including those inside containers and footnotes).
           (push ir (djot--bstate-headings bs))
           (djot--cframe-touch-end cf end)))
        ('code
         (let* ((cl (djot--leaf-extra leaf))
                (info (djot--code-leaf-info cl))
                (indent (djot--code-leaf-indent cl))
                (partial (and (not closed-code-p) slices
                              (djot--bstate-no-lf bs)
                              (= end (djot--bstate-len bs))))
                (pre (when mb
                       (djot--code-slices-text src slices indent partial)))
                (cmeta (djot--make-code-meta
                        :info info :indent indent :slices slices
                        :closed-p closed-code-p :text pre)))
           (djot--ir-push
            out (djot--make-ir :kind 'code :beg beg :end end
                               :body-beg (djot--leaf-body-beg leaf)
                               :close-beg close-beg :attr-beg abeg
                               :attr-spans aspans :attrs attrs :meta cmeta))
           (djot--cframe-touch-end cf end)))
        ('table
         (let* ((rows (nreverse (djot--leaf-extra leaf)))
                (ir (djot--make-ir :kind 'table :beg beg :end end
                                   :attrs attrs :attr-beg abeg
                                   :attr-spans aspans
                                   :meta (djot--make-table-meta rows))))
           (djot--ir-push out ir)
           (setf (djot--cframe-prev-table cf) ir)
           (djot--cframe-touch-end cf end)))
        ('caption
         (let* ((tbl (djot--leaf-extra leaf))
                (partial (and slices (djot--bstate-no-lf bs)
                              (= end (djot--bstate-len bs))))
                (pre (when (and mb slices)
                       (djot--paragraph-slices-text src slices partial nil)))
                (cap (djot--make-ir :kind 'caption :beg beg :end end
                                    :body-beg (djot--leaf-body-beg leaf)
                                    :attrs attrs :attr-beg abeg
                                    :attr-spans aspans
                                    :meta (djot--make-text-meta slices pre))))
           (setf (djot--table-meta-caption (djot--ir-meta tbl)) cap
                 (djot--ir-end tbl) end)
           (djot--cframe-touch-end cf end)))
        ('orphan-caption
         (djot--ir-push
          out (djot--make-ir :kind 'orphan-caption :beg beg :end end
                             :body-beg (djot--leaf-body-beg leaf)
                             :attrs attrs :attr-beg abeg :attr-spans aspans
                             :meta slices))
         (djot--cframe-touch-end cf end))
        ('link-def
         (let* ((ld (djot--leaf-extra leaf))
                (label (djot--link-def-leaf-label ld)))
           (unless (djot--pass1-in-note-p bs)
             (let* ((root (aref (djot--bstate-cstack bs) 0))
                    (links (djot--fn-scope-links (djot--cframe-extra root)))
                    (url0 (djot--link-def-leaf-url0 ld))
                    (url (if slices
                             (concat url0 (djot--slices-text src slices ""))
                           url0)))
               (djot--obs-def (djot--bstate-observer bs) links label src beg)
               (puthash label (cons url attrs) links)))
           (djot--ir-push
            out (djot--make-ir :kind 'link-def :beg beg :end end
                               :body-beg (djot--leaf-body-beg leaf)
                               :attrs attrs :attr-beg abeg :attr-spans aspans
                               :meta label))
           (djot--cframe-touch-end cf end))))
      (setf (djot--leaf-attrs leaf) nil
            (djot--leaf-slices leaf) nil
            (djot--leaf-extra leaf) nil
            (djot--leaf-attr-spans leaf) nil
            (djot--bstate-free-leaf bs) leaf))))

;;;; Pass 1 State Machine: Closing & Unwinding Containers

(defun djot--pass1-merge-notes (tables notes obs)
  "Complete NOTES from reversed TABLES in scope opening order.
Report transfers to OBS.  Direct definitions already in NOTES win,
then the earliest enclosing scope that defines a given label."
  (dolist (table (nreverse tables))
    (maphash (lambda (key body)
               (unless (gethash key notes)
                 (djot--obs-def obs notes key table nil)
                 (puthash key body notes)))
             table)))

(defun djot--pass1-close-frame (bs &optional div-close-beg div-close-end)
  "Pop and finalize the innermost open container frame in BS.
DIV-CLOSE-BEG and DIV-CLOSE-END record the closing fence for a div."
  (djot--pass1-close-leaf bs)
  (let* ((d (1- (djot--bstate-cdepth bs)))
         (cstack (djot--bstate-cstack bs))
         (cf (aref cstack d))
         (parent (and (> d 0) (aref cstack (1- d))))
         (kind (djot--cframe-kind cf))
         (out (djot--cframe-out cf))
         (end (or div-close-end (djot--cframe-last-end cf)
                  (and (djot--cframe-ir cf) (djot--ir-beg (djot--cframe-ir cf)))
                  0)))
    (aset cstack d nil)
    (setf (djot--bstate-cdepth bs) d)
    (pcase kind
      ('div
       (let* ((ir (djot--cframe-ir cf))
              (cidx (djot--ir-push
                     out (djot--make-ir :kind 'close-div :beg end :end end))))
         (setf (djot--ir-end ir) end
               (djot--ir-close-beg ir) div-close-beg
               (djot--ir-end-idx ir) cidx)))
      ('blockquote
       (let* ((ir (djot--cframe-ir cf))
              (cidx (djot--ir-push
                     out (djot--make-ir :kind 'close-blockquote
                                        :beg end :end end))))
         (setf (djot--ir-end ir) end
               (djot--ir-end-idx ir) cidx)))
      ('list
       (let* ((ir (djot--cframe-ir cf))
              (cidx (djot--ir-push
                     out (djot--make-ir :kind 'close-list :beg end :end end))))
         (setf (djot--ir-end ir) end
               (djot--ir-end-idx ir) cidx)))
      ('list-item
       (let ((dinfo (djot--cframe-extra cf)))
         (if dinfo
             (progn
               (when (eq (djot--def-item-state dinfo) 'term)
                 (djot--ir-push
                  out (djot--make-ir :kind 'term :beg end :end end :meta nil))
                 (djot--pass1-start-def-body cf end))
               (let* ((dir (djot--cframe-ir cf))
                      (cidx (djot--ir-push
                             out (djot--make-ir :kind 'close-definition
                                                :beg end :end end))))
                 (unless (djot--ir-beg dir)
                   (setf (djot--ir-beg dir) end
                         (djot--ir-body-beg dir) end))
                 (setf (djot--ir-end dir) end
                       (djot--ir-end-idx dir) cidx)))
           (let* ((ir (djot--cframe-ir cf))
                  (cidx (djot--ir-push
                         out (djot--make-ir :kind 'close-list-item
                                            :beg end :end end))))
             (setf (djot--ir-end ir) end
                   (djot--ir-end-idx ir) cidx)))
         ;; Transfer blank and sublist-ending flags to the parent list.
         (when (djot--cframe-blank-seen cf)
           (setf (djot--cframe-blank-seen parent) t))
         (setf (djot--cframe-ended-with-sublist parent)
               (djot--cframe-ended-with-sublist cf))))
      ('footnote-def
       (setf (djot--bstate-note-depth bs) (1- (djot--bstate-note-depth bs)))
       (let* ((owner (djot--pass1-note-owner bs))
              (oscope (djot--cframe-extra owner))
              (cscope (djot--cframe-extra cf))
              (body (vconcat (nreverse (cdr out))))
              (label (djot--fn-scope-label cscope))
              (direct (djot--fn-scope-direct oscope))
              (obs (djot--bstate-observer bs)))
         (djot--obs-def obs direct label (djot--bstate-src bs)
                        (djot--fn-scope-pos cscope))
         (puthash label body direct)
         ;; Emit a source-only footnote-def marker in parent's output stream.
         (let ((pout (djot--cframe-out parent))
               (nbeg (djot--fn-scope-pos cscope))
               (sbody (djot--cframe-same-line-body cf)))
           (djot--ir-push
            pout (djot--make-ir :kind 'footnote-def
                                :beg nbeg :end end
                                :body-beg sbody
                                :attr-beg (djot--fn-scope-attr-beg cscope)
                                :attr-spans (djot--fn-scope-attr-spans cscope)
                                :meta label))))))
    (when parent
      (djot--cframe-touch-end parent end))))

(defun djot--pass1-unwind-to (bs target-depth)
  "Close active leaf and unwind BS's container stack down to TARGET-DEPTH."
  (djot--pass1-close-leaf bs)
  (while (> (djot--bstate-cdepth bs) target-depth)
    (djot--pass1-close-frame bs)))

(defun djot--pass1-clear-same-line (bs)
  "Clear same-line marker metadata in BS after finishing the current line."
  (when-let* ((frames (djot--bstate-same-line-frames bs)))
    (dolist (cf frames)
      (setf (djot--cframe-same-line-col cf) nil))
    (setf (djot--bstate-same-line-frames bs) nil)))

;;;; Pass 1 State Machine: Opening Containers & Leaves

(defun djot--pass1-open-list-item (bs list-cf lm fpos line-end col)
  "Open a `list-item' in BS under LIST-CF for LM at FPOS..LINE-END (COL)."
  (let* ((lmeta (djot--cframe-extra list-cf))
         (is-def (eq (djot--list-meta-kind lmeta) 'definition))
         (out (djot--cframe-out list-cf))
         (body (djot--lm-body-start lm))
         (indent (djot--lm-indent lm))
         (task (djot--lm-task lm))
         (item-ir (unless is-def
                    (djot--make-ir :kind 'open-list-item
                                   :beg fpos :end line-end
                                   :body-beg body :meta task)))
         (dinfo (when is-def (djot--make-def-item 'term fpos body)))
         (cf (djot--make-cframe
              :kind 'list-item
              :ir item-ir
              :indent indent
              :min-indent (1+ indent)
              :same-line-col col
              :same-line-body body
              :out out
              :last-end line-end
              :extra dinfo)))
    (when item-ir (djot--ir-push out item-ir))
    (djot--cstack-push bs cf)
    (push cf (djot--bstate-same-line-frames bs))
    body))

(defun djot--pass1-list-compatible-p (list-cf lm)
  "Return non-nil if list marker LM can continue open LIST-CF.
When single-letter Roman/alpha disambiguation triggers, update LIST-CF."
  (let* ((lmeta (djot--cframe-extra list-cf))
         (kind (djot--list-meta-kind lmeta))
         (style (djot--list-meta-style lmeta)))
    (when (and (eq (djot--lm-kind lm) kind)
               (<= (djot--lm-indent lm) (djot--cframe-indent list-cf))
               (string= (djot--lm-marker lm) (djot--list-meta-marker lmeta)))
      (cond
       ((not (eq kind 'ordered)) t)
       ((eq (djot--lm-style lm) style)
        (when (djot--list-meta-disambig-char lmeta)
          (setf (djot--list-meta-disambig-char lmeta) nil))
        t)
       ;; Single Roman letter continuing an alphabetic list (tight or loose).
       ((and (memq style '(lower-alpha upper-alpha))
             (eq (djot--lm-style lm)
                 (if (eq style 'lower-alpha) 'lower-roman 'upper-roman))
             (= (length (djot--lm-inner lm)) 1))
        t)
       ;; Single-letter Roman first item disambiguated by a later alpha item.
       ((and (djot--list-meta-disambig-char lmeta)
             (memq style '(lower-roman upper-roman))
             (eq (djot--lm-style lm)
                 (if (eq style 'lower-roman) 'lower-alpha 'upper-alpha))
             (= (length (djot--lm-inner lm)) 1))
        (let* ((new-style (if (eq style 'lower-roman)
                              'lower-alpha 'upper-alpha))
               (ch (djot--list-meta-disambig-char lmeta))
               (new-start (1+ (- ch (if (eq new-style 'lower-alpha) ?a ?A)))))
          (setf (djot--list-meta-style lmeta) new-style
                (djot--list-meta-start lmeta) new-start
                (djot--list-meta-disambig-char lmeta) nil)
          t))))))

(defun djot--pass1-open-list (bs cf match fpos col line-end)
  "Open a `list' and first item in BS/CF for MATCH at FPOS (COL..LINE-END).
Return the new column offset after the item marker."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (out (djot--cframe-out cf))
         ;; Same-line nested list uses the enclosing item/note stripped base.
         (eff-col (or (and (memq (djot--cframe-kind cf)
                                 '(list-item footnote-def))
                           (djot--cframe-same-line-base cf))
                      col))
         (eff-indent (- fpos eff-col))
         (lm-kind (djot--lm-kind match))
         (lm-marker (djot--lm-marker match))
         (lm-style (djot--lm-style match))
         (lm-start (djot--lm-start match))
         (inner (djot--lm-inner match))
         (roman1 (and (memq lm-style '(lower-roman upper-roman))
                      (= (length inner) 1)))
         (dchar (and roman1 (aref inner 0)))
         (lmeta (djot--make-list-meta
                 :kind lm-kind :marker lm-marker :style lm-style
                 :start lm-start :tight t :disambig-char dchar))
         (abeg (or (cadr ap) fpos))
         (aspans (cddr ap))
         (attrs (car ap))
         (lir (djot--make-ir :kind 'open-list :beg fpos :attr-beg abeg
                             :attr-spans aspans :end line-end
                             :attrs attrs :meta lmeta))
         (lcf (djot--make-cframe
               :kind 'list :ir lir :indent eff-indent :out out
               :last-end line-end :extra lmeta)))
    (djot--ir-push out lir)
    (setf (djot--lm-indent match) eff-indent)
    (djot--pass1-note-def-beg cf abeg)
    (setf (djot--cframe-prev-table cf) nil)
    (djot--cstack-push bs lcf)
    (djot--pass1-open-list-item bs lcf match fpos line-end eff-col)))

(defsubst djot--pass1-finish-empty-term (cf pos)
  "Emit an empty definition term at POS and open the definition body in CF."
  (djot--ir-push (djot--cframe-out cf)
                 (djot--make-ir :kind 'term :beg pos :end pos :meta nil))
  (djot--pass1-start-def-body cf pos))

(defsubst djot--pass1-try-open-list (bs cf src fpos col line-end
                                        &optional in-def-term)
  "Try opening a list in BS/CF at SRC[COL..LINE-END) (first nonblank FPOS).
When IN-DEF-TERM is non-nil, finalize an empty definition term first.
Return the new body column if a list opened, or nil."
  (when (djot--list-plausible-p src fpos nil line-end)
    (when-let* ((match (djot--list-marker-match src nil col line-end)))
      (when in-def-term (djot--pass1-finish-empty-term cf fpos))
      (djot--pass1-open-list bs cf match fpos col line-end))))

(defun djot--pass1-open-code (bs cf match fpos col line-end)
  "Open a fenced code leaf in BS/CF for MATCH at FPOS (COL..LINE-END)."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (sbase (or (and (memq (djot--cframe-kind cf)
                               '(list-item footnote-def))
                         (djot--cframe-same-line-base cf))
                    col))
         (findent (- fpos sbase)))
    (setf (djot--cframe-prev-table cf) nil
          (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs 'code fpos line-end line-end (car ap) nil
           (djot--make-code-leaf (nth 0 match) (nth 1 match) (nth 2 match)
                                 findent)
           nil (cadr ap) (cddr ap)))))

(defun djot--pass1-register-note-table (bs)
  "Register the enclosing note's definitions on its first child in BS.
The document collects the tables in reverse scope opening order."
  (let ((scope (djot--cframe-extra (djot--pass1-note-owner bs))))
    (unless (djot--fn-scope-direct scope)
      (let ((table (make-hash-table :test #'equal :size 4))
            (doc (djot--cframe-extra (aref (djot--bstate-cstack bs) 0))))
        (setf (djot--fn-scope-direct scope) table)
        (push table (djot--fn-scope-nested doc))))))

(defun djot--pass1-open-footnote (bs cf match fpos col line-end)
  "Open a `footnote-def' in BS/CF for MATCH at FPOS (COL..LINE-END).
Return the new body column offset."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (abeg (or (cadr ap) fpos))
         (sbase (or (and (memq (djot--cframe-kind cf)
                               '(list-item footnote-def))
                         (djot--cframe-same-line-base cf))
                    col))
         (indent (- fpos sbase))
         (body (cdr match))
         (scope (djot--make-fn-scope :label (car match) :pos fpos
                                     :attr-beg abeg :attr-spans (cddr ap)))
         (nf (djot--make-cframe
              :kind 'footnote-def :indent indent :min-indent (1+ indent)
              :same-line-col sbase :same-line-body body
              :out (cons 0 nil) :last-end line-end :extra scope)))
    (when (djot--pass1-in-note-p bs)
      (djot--pass1-register-note-table bs))
    (djot--pass1-note-def-beg cf abeg)
    (setf (djot--cframe-prev-table cf) nil)
    (djot--cstack-push bs nf)
    (setf (djot--bstate-note-depth bs) (1+ (djot--bstate-note-depth bs)))
    (push nf (djot--bstate-same-line-frames bs))
    body))

(defun djot--pass1-open-div (bs cf match fpos line-end)
  "Open a `div' container in BS/CF for fence MATCH at FPOS..LINE-END."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (cls (cadr match))
         (attrs (if (string-empty-p cls)
                    (car ap)
                  (djot--attrs-merge (car ap) (list (cons "class" cls)))))
         (abeg (or (cadr ap) fpos))
         (out (djot--cframe-out cf))
         (ir (djot--make-ir :kind 'open-div :beg fpos :attr-beg abeg
                            :attr-spans (cddr ap) :end line-end
                            :body-beg line-end :attrs attrs :meta cls)))
    (djot--ir-push out ir)
    (djot--pass1-note-def-beg cf abeg)
    (setf (djot--cframe-prev-table cf) nil)
    (djot--cstack-push
     bs (djot--make-cframe :kind 'div :ir ir :out out
                           :last-end line-end :extra (car match)))))

(defun djot--pass1-open-blockquote (bs cf body fpos line-end)
  "Open a `blockquote' in BS/CF at FPOS..LINE-END with BODY start."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (abeg (or (cadr ap) fpos))
         (out (djot--cframe-out cf))
         (ir (djot--make-ir :kind 'open-blockquote :beg fpos :attr-beg abeg
                            :attr-spans (cddr ap) :end line-end
                            :body-beg body :attrs (car ap))))
    (djot--ir-push out ir)
    (djot--pass1-note-def-beg cf abeg)
    (setf (djot--cframe-prev-table cf) nil)
    (djot--cstack-push
     bs (djot--make-cframe :kind 'blockquote :ir ir :out out
                           :last-end line-end))))

(defun djot--pass1-open-attr (bs cf match fpos)
  "Record parsed block attribute MATCH at FPOS onto CF and advance BS."
  (let ((attrs (car match))
        (new-next (cadr match))
        (final-end (cddr match)))
    ;; Block IDs share the document namespace, including inside footnotes.
    (when-let* ((id (cdr (assoc "id" attrs))))
      (puthash id 1 (djot--bstate-used-ids bs)))
    (unless (djot--cframe-pending-attrs-beg cf)
      (setf (djot--cframe-pending-attrs-beg cf) fpos))
    (push (cons fpos final-end) (djot--cframe-pending-attr-spans cf))
    (push attrs (djot--cframe-pending-attrs cf))
    (setf (djot--bstate-next-pos bs) new-next)))

(defun djot--pass1-open-heading (bs cf match fpos line-end)
  "Open a heading leaf from MATCH at FPOS..LINE-END in BS/CF."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (level (car match))
         (tb (cadr match))
         (te (cddr match))
         (nested-p (not (eq (djot--cframe-kind cf) 'doc))))
    (setf (djot--cframe-prev-table cf) nil
          (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs 'heading fpos line-end tb (car ap)
           (when (< tb te) (list (cons tb te)))
           (djot--make-heading-leaf level nested-p)
           nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-link-def (bs cf match fpos col line-end)
  "Open a link-definition leaf in BS/CF from MATCH at FPOS (COL..LINE-END)."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (sbase (or (and (memq (djot--cframe-kind cf)
                               '(list-item footnote-def))
                         (djot--cframe-same-line-base cf))
                    col)))
    (setf (djot--cframe-prev-table cf) nil
          (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs 'link-def fpos line-end fpos (car ap) nil
           (djot--make-link-def-leaf (car match) (cdr match) (- fpos sbase))
           nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-caption (bs cf body-beg fpos line-end)
  "Open a caption (or orphan caption) in BS/CF at FPOS..LINE-END from BODY-BEG."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (tbl (djot--cframe-prev-table cf)))
    (setf (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs (if tbl 'caption 'orphan-caption)
           fpos line-end body-beg (car ap)
           (when (< body-beg line-end) (list (cons body-beg line-end)))
           tbl nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-thematic-break (cf fpos line-end)
  "Emit a thematic-break IR node at FPOS..LINE-END onto CF."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (abeg (or (cadr ap) fpos)))
    (djot--pass1-note-def-beg cf abeg)
    (setf (djot--cframe-prev-table cf) nil)
    (djot--ir-push
     (djot--cframe-out cf)
     (djot--make-ir :kind 'thematic-break
                    :beg fpos :attr-beg abeg
                    :attr-spans (cddr ap)
                    :end line-end :attrs (car ap)))
    (djot--cframe-touch-end cf line-end)))

(defun djot--pass1-open-table (bs cf src fpos line-end)
  "Open a pipe table leaf in BS/CF at SRC[FPOS..LINE-END)."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (entry (cons (cons fpos line-end)
                      (when (djot--bstate-multibyte-p bs)
                        (substring src fpos line-end)))))
    (setf (djot--cframe-prev-table cf) nil
          (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs 'table fpos line-end nil (car ap) nil
           (list entry) nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-blocks (bs col line-end)
  "Open new containers and/or leaf blocks in BS starting at COL up to LINE-END."
  (let ((src (djot--bstate-src bs))
        (rule-stop -1)
        (done nil))
    (while (and (not done) (null (djot--bstate-leaf bs)))
      (let ((fpos (djot--scan-hspace src col line-end)))
        (if (>= fpos line-end)
            (setq done t)
          (let* ((cf (djot--cstack-top bs))
                 (fc (aref src fpos))
                 (dinfo (and (eq (djot--cframe-kind cf) 'list-item)
                             (djot--cframe-extra cf)))
                 (in-def-term (and dinfo
                                   (eq (djot--def-item-state dinfo) 'term)))
                 (tag (and (< fc 128) (aref djot--block-starter-table fc)))
                 (opened nil)
                 (list-opened nil)
                 match)
            (pcase tag
              ('code
               (when (setq match (djot--code-fence-match src col line-end))
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (djot--pass1-open-code bs cf match fpos col line-end)
                 (setq opened t done t)))
              ('attr
               (when (setq match (djot--try-block-attrs-src
                                  src fpos line-end
                                  (djot--bstate-next-pos bs)
                                  (djot--bstate-cstack bs)
                                  (djot--bstate-cdepth bs)))
                 (djot--pass1-open-attr bs cf match fpos)
                 (setq opened t done t)))
              ('heading
               (when (setq match (djot--heading-bounds src col line-end))
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (djot--pass1-open-heading bs cf match fpos line-end)
                 (setq opened t done t)))
              ('bracket
               (cond
                ((setq match (djot--link-def-match src col line-end))
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (djot--pass1-open-link-def bs cf match fpos col line-end)
                 (setq opened t done t))
                ((setq match (djot--footnote-def-match src col line-end))
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (setq col (djot--pass1-open-footnote
                            bs cf match fpos col line-end)
                       opened t))))
              ('colon
               (cond
                ((setq match (djot--div-fence-match src col line-end))
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (djot--pass1-open-div bs cf match fpos line-end)
                 (setq opened t done t))
                ((setq match (djot--pass1-try-open-list
                              bs cf src fpos col line-end in-def-term))
                 (setq col match opened t list-opened t))))
              ('caption
               (when (setq match (djot--caption-start src fpos line-end))
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (djot--pass1-open-caption bs cf match fpos line-end)
                 (setq opened t done t)))
              ('quote
               (when (setq match (djot--quote-content-start
                                  src col line-end))
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (djot--pass1-open-blockquote bs cf match fpos line-end)
                 (setq col match opened t)))
              ('rule-or-list
               (cond
                ;; A rejected suffix stays invalid through its first
                ;; disallowed character, even after stripping list markers.
                ((and (> fpos rule-stop)
                      (not (setq rule-stop
                                 (djot--thematic-break-stop
                                  src fpos line-end))))
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (djot--pass1-open-thematic-break cf fpos line-end)
                 (setq opened t done t))
                ((setq match (djot--pass1-try-open-list
                              bs cf src fpos col line-end in-def-term))
                 (setq col match opened t list-opened t))))
              ('table
               (when (djot--table-row-p src fpos line-end)
                 (when in-def-term (djot--pass1-finish-empty-term cf fpos))
                 (djot--pass1-open-table bs cf src fpos line-end)
                 (setq opened t done t)))
              ('list
               (when (setq match (djot--pass1-try-open-list
                                  bs cf src fpos col line-end in-def-term))
                 (setq col match opened t list-opened t))))
            (when (and (not list-opened)
                       (or (not opened) (not (eq tag 'attr))))
              (setf (djot--cframe-ended-with-sublist cf) nil))
            ;; Fallback: Definition term or Paragraph (kept inline).
            (unless opened
              (let ((ap (djot--pass1-consume-attrs cf)))
                (if in-def-term
                    (setf (djot--bstate-leaf bs)
                          (djot--bstate-alloc-leaf
                           bs 'term fpos line-end nil nil
                           (list (cons fpos line-end))))
                  (let ((single-p (and (eq (djot--cframe-kind cf) 'list-item)
                                       (djot--cframe-same-line-col cf)
                                       (not (djot--list-plausible-p
                                             src fpos t line-end)))))
                    (setf (djot--cframe-prev-table cf) nil
                          (djot--bstate-leaf bs)
                          (djot--bstate-alloc-leaf
                           bs 'paragraph fpos line-end nil (car ap)
                           (list (cons fpos line-end)) nil single-p
                           (cadr ap) (cddr ap))))))
              (setq done t))))))))

;;;; Pass 1 State Machine: Line Loop & Block Entry

(defun djot--pass1-handle-blank (bs)
  "Handle a blank line on the currently matched container stack in BS."
  (djot--pass1-close-leaf bs)
  (let* ((cstack (djot--bstate-cstack bs))
         (cdepth (djot--bstate-cdepth bs))
         (top (aref cstack (1- cdepth))))
    (setf (djot--cframe-pending-attrs top) nil
          (djot--cframe-pending-attrs-beg top) nil
          (djot--cframe-pending-attr-spans top) nil)
    ;; A blank line inside a definition item ends an empty term as well.
    (when (eq (djot--cframe-kind top) 'list-item)
      (let ((dinfo (djot--cframe-extra top)))
        (when (and dinfo (eq (djot--def-item-state dinfo) 'term))
          (let ((pos (or (djot--cframe-last-end top) 0)))
            (djot--ir-push (djot--cframe-out top)
                           (djot--make-ir :kind 'term :beg pos :end pos
                                          :meta nil))
            (djot--pass1-start-def-body top pos))))
      (setf (djot--cframe-blank-seen top) t))))

(defun djot--pass1-note-item-blanks (bs item-cols line-end &optional max-idx)
  "Update tightness in BS for `list-item' frames that saw a prior blank.
ITEM-COLS is a list of (ITEM-INDEX . COL-AFTER-ITEM) for the line ending
at LINE-END.  When MAX-IDX is non-nil, skip items at indices >= MAX-IDX."
  (let ((src (djot--bstate-src bs))
        (cstack (djot--bstate-cstack bs)))
    (dolist (pair item-cols)
      (let* ((idx (car pair))
             (icol (cdr pair))
             (item (and (or (null max-idx) (< idx max-idx))
                        (aref cstack idx))))
        (when (and item (djot--cframe-blank-seen item))
          (setf (djot--cframe-blank-seen item) nil)
          (let ((fpos (djot--scan-hspace src icol line-end)))
            (if (djot--list-marker-at src fpos icol t line-end)
                (setf (djot--cframe-ended-with-sublist item) t)
              (let ((parent (aref cstack (1- idx))))
                (setf (djot--list-meta-tight (djot--cframe-extra parent))
                      nil)))))))))

(defun djot--pass1-try-leaf-cont (bs col fpos line-end)
  "Try continuing the active leaf in BS at SRC[COL..LINE-END) (text at FPOS).
Return non-nil if the line was consumed by the active leaf."
  (when-let* ((leaf (djot--bstate-leaf bs)))
    (let ((src (djot--bstate-src bs))
          (cf (djot--cstack-top bs)))
      (pcase (djot--leaf-kind leaf)
        ((or 'paragraph 'caption 'orphan-caption 'term)
         (djot--leaf-append-slice leaf fpos line-end t)
         (setf (djot--leaf-end leaf) line-end
               (djot--leaf-single-item-p leaf) nil)
         (djot--cframe-touch-end cf line-end)
         t)
        ('heading
         (let* ((hl (djot--leaf-extra leaf))
                (level (djot--heading-leaf-level hl))
                (hm (and (= (aref src fpos) ?#)
                         (djot--heading-bounds src fpos line-end)))
                (slice
                 (cond
                  ((and hm (= (car hm) level)) (cdr hm))
                  ((and (not hm)
                        (eq (djot--block-line-kind
                             src fpos line-end
                             (djot--bstate-next-pos bs)
                             (djot--bstate-cstack bs)
                             (djot--bstate-cdepth bs))
                            'paragraph))
                   (cons fpos line-end)))))
           (if slice
               (progn
                 (when (< (car slice) (cdr slice))
                   (push slice (djot--leaf-slices leaf)))
                 (setf (djot--heading-leaf-multiline hl) t
                       (djot--leaf-end leaf) line-end)
                 (djot--cframe-touch-end cf line-end)
                 t)
             (djot--pass1-close-leaf bs)
             nil)))
        ('table
         (if (and (= (aref src fpos) ?|)
                  (djot--table-row-p src fpos line-end))
             (progn
               (push (cons (cons fpos line-end)
                           (when (djot--bstate-multibyte-p bs)
                             (substring src fpos line-end)))
                     (djot--leaf-extra leaf))
               (setf (djot--leaf-end leaf) line-end)
               (djot--cframe-touch-end cf line-end)
               t)
           (djot--pass1-close-leaf bs)
           nil))
        ('link-def
         (let* ((indent (djot--link-def-leaf-indent (djot--leaf-extra leaf)))
                (kend (djot--link-continuation-end src col fpos line-end
                                                   indent)))
           (if kend
               (progn
                 (push (cons fpos kend) (djot--leaf-slices leaf))
                 (setf (djot--leaf-end leaf) line-end)
                 (djot--cframe-touch-end cf line-end)
                 t)
             (djot--pass1-close-leaf bs)
             nil)))))))

(defun djot--pass1-try-list-sibling (bs src col fpos line-end)
  "Try opening a sibling item on BS's top `list' at SRC[COL..LINE-END).
FPOS is the first nonblank offset.  Return the new body column if a
sibling opened, `closed' if the list closed, or nil otherwise."
  (when (and (> (djot--bstate-cdepth bs) 1)
             (eq (djot--cframe-kind (djot--cstack-top bs)) 'list))
    (let* ((lcf (djot--cstack-top bs))
           (lm (djot--list-marker-at src fpos col nil line-end)))
      (if (and lm (djot--pass1-list-compatible-p lcf lm))
          (progn
            (when (and (djot--cframe-blank-seen lcf)
                       (not (djot--cframe-ended-with-sublist lcf)))
              (setf (djot--list-meta-tight (djot--cframe-extra lcf)) nil))
            (setf (djot--cframe-blank-seen lcf) nil
                  (djot--cframe-indent lcf) (djot--lm-indent lm))
            (djot--pass1-open-list-item bs lcf lm fpos line-end col))
        (djot--pass1-close-frame bs)
        'closed))))

(defun djot--pass1-process-line (bs line-beg line-end)
  "Advance Pass 1 state BS across one physical line SRC[LINE-BEG..LINE-END)."
  (let* ((src (djot--bstate-src bs))
         (cstack (djot--bstate-cstack bs))
         (cdepth (djot--bstate-cdepth bs))
         (col line-beg)
         (ci 1)
         (ok t)
         (has-div nil)
         (item-cols nil)
         ;; List and footnote prefixes consume the same whitespace run.
         ;; Only crossing a quote marker changes the first nonblank.
         fpos)
    ;; Step 1: Match open containers from outermost to innermost.
    (while (and ok (< ci cdepth))
      (let* ((cf (aref cstack ci))
             (k (djot--cframe-kind cf)))
        (cond
         ((eq k 'div)
          (setq has-div t ci (1+ ci)))
         ((eq k 'list)
          (setq ci (1+ ci)))
         ((eq k 'blockquote)
          (let ((next (djot--quote-content-start src col line-end)))
            (if next
                (progn
                  (djot--cframe-touch-end cf line-end)
                  (setq col next fpos nil has-div nil ci (1+ ci)))
              (setq ok nil))))
         (t ;; list-item or footnote-def
          (unless fpos (setq fpos (djot--scan-hspace src col line-end)))
          (let ((need (djot--cframe-min-indent cf)))
            (if (eq fpos line-end)
                (setq col (min line-end (+ col need))
                      ci (1+ ci))
              (if (>= (- fpos col) need)
                  (progn
                    (setq col (+ col need))
                    (if (eq k 'list-item)
                        (push (cons ci col) item-cols)
                      (setq has-div nil))
                    (setq ci (1+ ci)))
                (setq ok nil))))))))
    (unless fpos (setq fpos (djot--scan-hspace src col line-end)))
    (let* ((all-matched (eq ci cdepth))
           (leaf (djot--bstate-leaf bs))
           (blank-p (eq fpos line-end)))
      (cond
        ;; Case A: Inside an active code fence with all containers matched.
        ((and all-matched leaf (eq (djot--leaf-kind leaf) 'code))
         (let ((cl (djot--leaf-extra leaf)))
           (if (and (not blank-p)
                    (eq (aref src fpos) (djot--code-leaf-char cl))
                    (djot--code-fence-close-p
                     src (djot--code-leaf-char cl) (djot--code-leaf-count cl)
                     fpos line-end))
               (djot--pass1-close-leaf bs t fpos line-end)
             (djot--leaf-append-slice
              leaf col line-end (zerop (djot--code-leaf-indent cl)))
             (setf (djot--leaf-end leaf) line-end)
             (djot--cframe-touch-end (djot--cstack-top bs) line-end))))

        ;; Case B: Blank line with all containers matched.
        ((and all-matched blank-p)
         (djot--pass1-handle-blank bs))

        ;; Case C: Mismatched container on a blank line.
        (blank-p
         (djot--pass1-unwind-to bs ci)
         ;; A list frame cannot remain open without an active list-item.
         (while (and (> (djot--bstate-cdepth bs) 1)
                     (eq (djot--cframe-kind (djot--cstack-top bs)) 'list))
           (djot--pass1-close-frame bs))
         (djot--pass1-handle-blank bs))

        ;; Case D: Mismatched container on a nonblank line -- check lazy cont.
        ((and (not all-matched)
              leaf
              (memq (djot--leaf-kind leaf)
                    '(paragraph heading caption orphan-caption term))
              (not (and has-div
                        (when-let* ((dcol (djot--div-closer-colons
                                           src fpos line-end)))
                          (>= (djot--cstack-matching-div cstack ci dcol) 0))))
              (eq (djot--block-line-kind
                   src fpos line-end
                   (djot--bstate-next-pos bs) cstack ci)
                  'paragraph))
         (let ((k (djot--leaf-kind leaf)))
           (push (cons fpos line-end) (djot--leaf-slices leaf))
           (when (eq k 'heading)
             (setf (djot--heading-leaf-multiline (djot--leaf-extra leaf)) t))
           (setf (djot--leaf-end leaf) line-end
                 (djot--leaf-single-item-p leaf) nil)
           (djot--cframe-touch-end (djot--cstack-top bs) line-end)))

        ;; Case E: Normal nonblank processing (unwind mismatches first).
        (t
         (unless all-matched
           (djot--pass1-unwind-to bs ci))
         ;; If unwinding exposed an open `list', try matching a sibling item.
         (let ((res (and (> (djot--bstate-cdepth bs) 1)
                         (eq (djot--cframe-kind (djot--cstack-top bs)) 'list)
                         (djot--pass1-try-list-sibling
                          bs src col fpos line-end))))
           (if (integerp res)
               (progn
                 (when item-cols
                   (djot--pass1-note-item-blanks bs item-cols line-end))
                 (djot--pass1-open-blocks bs res line-end))
             ;; Match outermost open div closed by this fence (if any).
             (let* ((dcol (and has-div
                               (djot--div-closer-colons src fpos line-end)))
                    (top-div (if dcol
                                 (djot--cstack-matching-div
                                  cstack (djot--bstate-cdepth bs) dcol)
                               -1)))
               (if (>= top-div 0)
                   (progn
                     ;; Lists inside the closing div end here; keep them tight.
                     (when item-cols
                       (djot--pass1-note-item-blanks
                        bs item-cols line-end top-div))
                     (djot--pass1-unwind-to bs (1+ top-div))
                     (djot--pass1-close-frame bs fpos line-end))
                 (when item-cols
                   (djot--pass1-note-item-blanks bs item-cols line-end))
                 (unless (djot--pass1-try-leaf-cont bs col fpos line-end)
                   (djot--pass1-open-blocks bs col line-end)))))))))
    (when (djot--bstate-same-line-frames bs)
      (djot--pass1-clear-same-line bs))))

(defun djot--heading-plain-text (text ctx)
  "Extract plain text from heading TEXT using CTX for auto-ID and links.
Keep line breaks for inline parsing.  Both slug and label normalization
treat the resulting soft and hard breaks as whitespace."
  (if (string-match-p "[[*_`{}~^<\\'\":$]" text)
      (djot--heading-id-text text ctx)
    text))

(defun djot--resolve-pass1-headings (headings ctx)
  "Resolve reversed HEADINGS in CTX after Pass 1 reserves IDs and links."
  (let ((used-ids (djot--ctx-used-ids ctx))
        (links (djot--ctx-links ctx)))
    (dolist (ir (nreverse headings))
      (let* ((hm (djot--ir-meta ir))
             (htext (djot--heading-meta-text hm))
             (ml (not (null (cdr (djot--heading-meta-slices hm)))))
             (joined (if ml (string-replace "\n" " " htext) htext))
             (raw (djot--heading-without-notes joined))
             (explicit-id (djot--heading-meta-explicit-id hm))
             (title (unless explicit-id
                      (djot--heading-plain-text htext ctx)))
             (sec-id (or explicit-id (djot--slugify title used-ids)))
             (norm (djot--normalize-ref raw)))
        (setf (djot--heading-meta-id hm) sec-id)
        (unless (or (string-empty-p norm) (gethash norm links))
          (puthash norm (cons (concat "#" sec-id) nil) links))))))

(defun djot--block-parse (src &optional observer)
  "Run Pass 1 single-pass open-container block parse on plain string SRC.
Optional OBSERVER is a `djot--observer' oclosure stored in the context.
Return (BLOCKS-VECTOR . CTX)."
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
              :line-no 0 :next-pos 0 :used-ids used-ids :note-depth 0
              :multibyte-p mb :no-lf no-lf :observer observer))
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
        ;; Fast path for top-level (cdepth == 1) lines.
        (if (eq (djot--bstate-cdepth bs) 1)
            (let ((leaf (djot--bstate-leaf bs)))
              (if (eq pos line-end)
                  ;; Empty line at top level (mirrors Case A/B).
                  (if (and leaf (eq (djot--leaf-kind leaf) 'code))
                      (let ((cl (djot--leaf-extra leaf)))
                        (djot--leaf-append-slice
                         leaf pos pos (eq (djot--code-leaf-indent cl) 0))
                        (setf (djot--leaf-end leaf) pos
                              (djot--cframe-last-end doc) pos))
                    (when leaf (djot--pass1-close-leaf bs))
                    (when (djot--cframe-pending-attrs doc)
                      (setf (djot--cframe-pending-attrs doc) nil
                            (djot--cframe-pending-attrs-beg doc) nil
                            (djot--cframe-pending-attr-spans doc) nil)))
                (let ((c (aref src pos)))
                  (cond
                   ((or (eq c ?\s) (eq c ?\t))
                    (djot--pass1-process-line bs pos line-end))
                   ;; Unindented new block opener at top level (no active leaf).
                   ((null leaf)
                    (djot--pass1-open-blocks bs pos line-end)
                    (when (djot--bstate-same-line-frames bs)
                      (djot--pass1-clear-same-line bs)))
                   ;; A continuation cannot introduce block attributes.
                   ((eq (djot--leaf-kind leaf) 'paragraph)
                    (djot--leaf-append-slice leaf pos line-end t)
                    (setf (djot--leaf-end leaf) line-end
                          (djot--cframe-last-end doc) line-end))
                   ;; Unindented non-closing content line in top-level code.
                   ((and (eq (djot--leaf-kind leaf) 'code)
                         (not (eq c (djot--code-leaf-char
                                     (djot--leaf-extra leaf)))))
                    (let ((cl (djot--leaf-extra leaf)))
                      (djot--leaf-append-slice
                       leaf pos line-end (eq (djot--code-leaf-indent cl) 0))
                      (setf (djot--leaf-end leaf) line-end
                            (djot--cframe-last-end doc) line-end)))
                   (t
                    (djot--pass1-process-line bs pos line-end))))))
          (djot--pass1-process-line bs pos line-end))
        (setq pos (djot--bstate-next-pos bs))
        (setf (djot--bstate-line-no bs) (1+ (djot--bstate-line-no bs)))))
    ;; Close active leaf and all open containers down to `doc'.
    (djot--pass1-unwind-to bs 1)
    ;; Merge nested footnote definitions without overriding direct ones.
    (when-let* ((nested (djot--fn-scope-nested doc-scope)))
      (djot--pass1-merge-notes nested notes observer))
    (let* ((ctx (djot--make-ctx :links links :footnotes notes
                                :used-ids used-ids :src src
                                :no-final-lf no-lf :observer observer))
           (blocks (vconcat (nreverse (cdr out)))))
      (when (djot--bstate-headings bs)
        (djot--resolve-pass1-headings (djot--bstate-headings bs) ctx))
      (cons blocks ctx))))

;;;; Pass 2: Lazy Block IR Emitter -> Event Stream

(defconst djot--bare-heading-starts
  [nil
   (start heading (:level 1 :attrs nil))
   (start heading (:level 2 :attrs nil))
   (start heading (:level 3 :attrs nil))
   (start heading (:level 4 :attrs nil))
   (start heading (:level 5 :attrs nil))
   (start heading (:level 6 :attrs nil))]
  "Immutable bare heading start events for levels 1..6.")

(defsubst djot--list-item-start-event (task tight)
  "Return immutable `(start list-item ...)' event for TASK and TIGHT."
  (if tight
      (cond
       ((null task)         '(start list-item (:task nil :tight t)))
       ((eq task 'checked)  '(start list-item (:task checked :tight t)))
       (t                   '(start list-item (:task unchecked :tight t))))
    (cond
     ((null task)         '(start list-item (:task nil :tight nil)))
     ((eq task 'checked)  '(start list-item (:task checked :tight nil)))
     (t                   '(start list-item (:task unchecked :tight nil))))))

(defsubst djot--table-cell-start-event (head align)
  "Return immutable `(start table-cell ...)' event for HEAD and ALIGN."
  (if head
      (cond
       ((eq align 'default) '(start table-cell (:head t :align default)))
       ((eq align 'left)    '(start table-cell (:head t :align left)))
       ((eq align 'center)  '(start table-cell (:head t :align center)))
       (t                   '(start table-cell (:head t :align right))))
    (cond
     ((eq align 'default) '(start table-cell (:head nil :align default)))
     ((eq align 'left)    '(start table-cell (:head nil :align left)))
     ((eq align 'center)  '(start table-cell (:head nil :align center)))
     (t                   '(start table-cell (:head nil :align right))))))

(defun djot--list-start-event (lmeta attrs)
  "Return a list opener event for list metadata LMETA and ATTRS."
  (let ((kind (djot--list-meta-kind lmeta))
        (tight (djot--list-meta-tight lmeta)))
    (if (and (eq kind 'bullet) (null attrs))
        (if tight
            '(start list (:kind bullet :tight t
                                :style nil :start nil :attrs nil))
          '(start list (:kind bullet :tight nil
                              :style nil :start nil :attrs nil)))
      (list 'start 'list (list :kind kind :tight tight
                               :style (djot--list-meta-style lmeta)
                               :start (djot--list-meta-start lmeta)
                               :attrs attrs)))))

(defsubst djot--partial-slice-end-p (ctx end)
  "Return non-nil if END reaches EOF without a trailing LF in CTX."
  (and (djot--ctx-no-final-lf ctx) (= end (length (djot--ctx-src ctx)))))

(defun djot--push-paragraph-slices (src ir ctx events)
  "Emit paragraph IR node in SRC onto reversed EVENTS."
  (let* ((pm (djot--ir-meta ir))
         (slices (djot--para-meta-slices pm))
         (single-p (djot--para-meta-single-item-p pm))
         (pre (djot--para-meta-text pm))
         (attrs (djot--ir-attrs ir))
         (partial (djot--partial-slice-end-p ctx (djot--ir-end ir)))
         (text (or pre (djot--paragraph-slices-text
                        src slices partial single-p)))
         (smap (and (djot--obs-inline-active-p (djot--ctx-observer ctx))
                    (djot--slice-map-create slices))))
    (push (if attrs (list 'start 'paragraph attrs) '(start paragraph nil))
          events)
    (setq events (djot--push-inlines text ctx events (not partial)
                                     nil nil nil smap))
    (cons '(end paragraph) events)))

(defun djot--emit-code-ir (src ir ctx events)
  "Emit code-block or raw-block IR node in SRC onto reversed EVENTS."
  (let* ((cm (djot--ir-meta ir))
         (info (djot--code-meta-info cm))
         (attrs (djot--ir-attrs ir))
         (body (or (djot--code-meta-text cm)
                   (let* ((slices (djot--code-meta-slices cm))
                          (partial (and (not (djot--code-meta-closed-p cm))
                                        slices
                                        (djot--partial-slice-end-p
                                         ctx (djot--ir-end ir)))))
                     (djot--code-slices-text
                      src slices (djot--code-meta-indent cm) partial)))))
    (let ((raw-p (and (> (length info) 1) (= (aref info 0) ?=))))
      (djot--obs-block (djot--ctx-observer ctx)
                       (if raw-p 'raw-block 'code-block)
                       (djot--ir-beg ir) (djot--ir-end ir)
                       (djot--ir-body-beg ir) (djot--ir-close-beg ir))
      (if raw-p
          (cons (list 'raw-block (substring info 1) body) events)
        (push (if (and (null attrs) (string-empty-p info))
                  '(start code-block (:lang "" :attrs nil))
                (list 'start 'code-block (list :lang info :attrs attrs)))
              events)
        (unless (string-empty-p body)
          (push (list 'str body) events))
        (cons '(end code-block) events)))))

(defun djot--emit-heading-ir (src ir ctx events pstate)
  "Emit heading IR node in SRC onto reversed EVENTS, updating PSTATE sections."
  (let* ((hm (djot--ir-meta ir))
         (obs (djot--ctx-observer ctx))
         (nested (or (djot--heading-meta-nested-p hm) (null pstate)))
         (level (djot--heading-meta-level hm))
         (attrs (djot--ir-attrs ir))
         (slices (djot--heading-meta-slices hm))
         (text (or (djot--heading-meta-text hm)
                   (djot--slices-text src slices "\n")))
         (partial (djot--partial-slice-end-p ctx (djot--ir-end ir)))
         (smap (and (djot--obs-inline-active-p obs)
                    (djot--slice-map-create slices)))
         (explicit-id (cdr (assoc "id" attrs)))
         (known-id (and (not explicit-id) (djot--heading-meta-id hm)))
         (registered (and known-id (not (djot--heading-meta-multiline hm))
                          (not (string-match-p "[[*_`{}~^<\\'\":$]" text))))
         (plain (unless registered (djot--heading-plain-text text ctx)))
         (id (or explicit-id known-id
                 (djot--slugify plain (djot--ctx-used-ids ctx))))
         (heading-attrs
          (cond
           ((and nested (not explicit-id)) (cons (cons "id" id) attrs))
           ((or nested (not explicit-id)) attrs))))
    (djot--obs-block obs 'heading (djot--ir-beg ir) (djot--ir-end ir)
                     (djot--ir-body-beg ir))
    (djot--obs-def obs 'heading id src (djot--ir-beg ir))
    (unless registered
      (let ((links (djot--ctx-links ctx)) (label (djot--normalize-ref plain)))
        (unless (or (string-empty-p label) (gethash label links))
          (puthash label (cons (concat "#" id) nil) links))))
    (unless nested
      (let ((sections (djot--pstate-sections pstate)))
        (while (and sections (>= (car sections) level))
          (push '(end section) events)
          (pop sections))
        (push (list 'start 'section
                    (if explicit-id attrs (list (cons "id" id))))
              events)
        (setf (djot--pstate-sections pstate) (cons level sections))))
    (push (if (and (null heading-attrs) (<= level 6))
              (aref djot--bare-heading-starts level)
            (list 'start 'heading (list :level level :attrs heading-attrs)))
          events)
    (setq events (djot--push-inlines text ctx events (not partial)
                                     nil nil nil smap))
    (cons '(end heading) events)))

(defun djot--emit-table-ir (src ir ctx events)
  "Emit table IR from SRC using CTX (with optional caption) onto EVENTS."
  (let* ((tm (djot--ir-meta ir))
         (raw-rows (djot--table-meta-rows tm))
         (cap (djot--table-meta-caption tm))
         (attrs (djot--ir-attrs ir))
         (obs (djot--ctx-observer ctx))
         (need-map (djot--obs-inline-active-p obs))
         (in-fn (and obs (djot--observer--on-inline obs)))
         (rows nil)
         (aligns nil))
    (dolist (raw raw-rows)
      (let* ((bounds (car raw))
             (rstr (cdr raw))
             (parsed (if rstr
                         (djot--table-row rstr 0 nil need-map (car bounds))
                       (djot--table-row src (car bounds) (cdr bounds)
                                        need-map 0))))
        (when parsed
          (push (if (eq (car parsed) 'row)
                    (cons 'row (cons bounds (cdr parsed)))
                  parsed)
                rows))))
    (setq rows (nreverse rows))
    (djot--obs-block obs 'table (djot--ir-beg ir) (djot--ir-end ir))
    (push (if attrs (list 'start 'table attrs) '(start table nil)) events)
    (when cap
      (let* ((cmeta (djot--ir-meta cap))
             (cslices (djot--text-meta-slices cmeta)))
        (when cslices
          (dolist (span (djot--ir-attr-spans cap))
            (djot--obs-block obs 'attributes (car span) (cdr span)))
          (djot--obs-block obs 'caption (djot--ir-beg cap) (djot--ir-end cap)
                           (djot--ir-body-beg cap))
          (let* ((partial (djot--partial-slice-end-p ctx (djot--ir-end cap)))
                 (ctext (or (djot--text-meta-text cmeta)
                            (djot--paragraph-slices-text
                             src cslices partial nil)))
                 (cmap (and need-map (djot--slice-map-create cslices))))
            (push (list 'start 'caption (djot--ir-attrs cap)) events)
            (setq events (djot--push-inlines ctext ctx events (not partial)
                                             nil nil nil cmap))
            (push '(end caption) events)))))
    (while rows
      (let ((row (pop rows)))
        (if (eq (car row) 'sep)
            (setq aligns (cdr row))
          (let* ((bounds (cadr row))
                 (cells (cddr row))
                 (head (eq (caar rows) 'sep)))
            (when head (setq aligns (cdr (pop rows))))
            (djot--obs-block obs 'table-row (car bounds) (cdr bounds))
            (push (if head
                      '(start table-row (:head t))
                    '(start table-row (:head nil)))
                  events)
            (let ((al aligns))
              (dolist (cell cells)
                (let ((text (if need-map (car cell) cell))
                      (smap (and need-map (cdr cell))))
                  (push (djot--table-cell-start-event
                         head (or (pop al) 'default))
                        events)
                  (when (and in-fn smap (> (length text) 0))
                    (funcall in-fn 'table-cell text smap 0 (length text)
                             nil nil))
                  (setq events (djot--push-inlines text ctx events
                                                   'none nil nil nil smap))
                  (push '(end table-cell) events))))
            (push '(end table-row) events)))))
    (cons '(end table) events)))

(defun djot--emit-ir-range (blocks start limit ctx events &optional pstate)
  "Emit IR nodes BLOCKS[START..LIMIT) onto reversed EVENTS using CTX.
PSTATE is non-nil only for the root document stream (which owns sections)."
  (let* ((src (djot--ctx-src ctx))
         (obs (djot--ctx-observer ctx))
         (block-fn (and obs (djot--observer--on-block obs)))
         (in-fn (and obs (djot--observer--on-inline obs)))
         (need-map (djot--obs-inline-active-p obs))
         (i start)
         (tight-stack nil))
    (while (< i limit)
      (let* ((ir (aref blocks i))
             (kind (djot--ir-kind ir)))
        (when (and block-fn (djot--ir-attr-spans ir))
          (dolist (span (djot--ir-attr-spans ir))
            (funcall block-fn 'attributes (car span) (cdr span) nil nil)))
        (pcase kind
          ('paragraph
           (when block-fn
             (funcall block-fn 'paragraph (djot--ir-beg ir) (djot--ir-end ir)
                      nil nil))
           (setq events (djot--push-paragraph-slices src ir ctx events)))
          ('heading
           (setq events (djot--emit-heading-ir src ir ctx events pstate)))
          ('code
           (setq events (djot--emit-code-ir src ir ctx events)))
          ('thematic-break
           (when block-fn
             (funcall block-fn 'thematic-break
                      (djot--ir-beg ir) (djot--ir-end ir) nil nil))
           (let ((attrs (djot--ir-attrs ir)))
             (push (if attrs
                       (list 'thematic-break attrs)
                     '(thematic-break nil))
                   events)))
          ('table
           (setq events (djot--emit-table-ir src ir ctx events)))
          ('open-div
           (when block-fn
             (funcall block-fn 'div (djot--ir-beg ir) (djot--ir-end ir)
                      (djot--ir-body-beg ir) (djot--ir-close-beg ir)))
           (let ((attrs (djot--ir-attrs ir)))
             (push (if attrs (list 'start 'div attrs) '(start div nil))
                   events)))
          ('close-div
           (push '(end div) events))
          ('open-blockquote
           (when block-fn
             (funcall block-fn 'blockquote (djot--ir-beg ir) (djot--ir-end ir)
                      (djot--ir-body-beg ir) nil))
           (let ((attrs (djot--ir-attrs ir)))
             (push (if attrs
                       (list 'start 'blockquote attrs)
                     '(start blockquote nil))
                   events)))
          ('close-blockquote
           (push '(end blockquote) events))
          ('open-list
           (let ((lmeta (djot--ir-meta ir)))
             (when block-fn
               (funcall block-fn 'list (djot--ir-beg ir) (djot--ir-end ir)
                        nil nil))
             (push (djot--list-meta-tight lmeta) tight-stack)
             (push (djot--list-start-event lmeta (djot--ir-attrs ir)) events)))
          ('close-list
           (pop tight-stack)
           (push '(end list) events))
          ('open-list-item
           (when block-fn
             (funcall block-fn 'list-item (djot--ir-beg ir) (djot--ir-end ir)
                      (djot--ir-body-beg ir) nil))
           (push (djot--list-item-start-event (djot--ir-meta ir)
                                              (car tight-stack))
                 events))
          ('close-list-item
           (push '(end list-item) events))
          ('term
           (let* ((tmeta (djot--ir-meta ir))
                  (tslices (and tmeta (djot--text-meta-slices tmeta)))
                  (text (or (and tmeta (djot--text-meta-text tmeta))
                            (djot--slices-text src tslices "\n")))
                  (smap (and need-map (djot--slice-map-create tslices))))
             (push '(start term nil) events)
             (when (and in-fn smap (> (length text) 0))
               (funcall in-fn 'term text smap 0 (length text) nil nil))
             (setq events
                   (djot--push-inlines
                    text ctx events (not (djot--partial-slice-end-p
                                          ctx (djot--ir-end ir)))
                    nil nil nil smap))
             (push '(end term) events)))
          ('open-definition
           (let ((dinfo (djot--ir-meta ir)))
             (when block-fn
               (funcall block-fn 'list-item
                        (djot--def-item-item-beg dinfo) (djot--ir-end ir)
                        (djot--def-item-body-beg dinfo) nil))
             (push '(start definition nil) events)
             (when (and block-fn (> (djot--ir-end ir) (djot--ir-beg ir)))
               (funcall block-fn 'definition
                        (djot--ir-beg ir) (djot--ir-end ir) nil nil))))
          ('close-definition
           (push '(end definition) events))
          ('link-def
           (when block-fn
             (funcall block-fn 'link-definition
                      (djot--ir-beg ir) (djot--ir-end ir) nil nil)))
          ('footnote-def
           (when block-fn
             (funcall block-fn 'footnote-definition
                      (djot--ir-beg ir) (djot--ir-end ir) nil nil)))
          ('orphan-caption
           (when block-fn
             (funcall block-fn 'caption (djot--ir-beg ir) (djot--ir-end ir)
                      (djot--ir-body-beg ir) nil)))))
      (setq i (1+ i)))
    events))

(defsubst djot--ir-next-top (blocks idx)
  "Return the index in BLOCKS after the top-level IR block starting at IDX."
  (let ((eidx (djot--ir-end-idx (aref blocks idx))))
    (if eidx (1+ eidx) (1+ idx))))

(defun djot--close-sections (pstate)
  "Push closing events for open sections onto PSTATE's reversed events."
  (let ((events (djot--pstate-events pstate)))
    (dolist (_ (djot--pstate-sections pstate))
      (push '(end section) events))
    (setf (djot--pstate-sections pstate) nil
          (djot--pstate-events pstate) events)))

(defun djot--emit-top-batch (pstate &optional char-budget)
  "Emit one or more complete top-level blocks from PSTATE.
With CHAR-BUDGET, keep emitting complete top-level blocks until at least
CHAR-BUDGET source characters have been covered (or EOF)."
  (let* ((blocks (djot--pstate-blocks pstate))
         (total (length blocks))
         (cursor (djot--pstate-cursor pstate))
         (ctx (djot--pstate-ctx pstate))
         (events (djot--pstate-events pstate))
         (saved-sections (djot--pstate-sections pstate))
         (start-beg (and (< cursor total)
                         (djot--ir-beg (aref blocks cursor))))
         (emitted nil)
         (committed nil))
    (unwind-protect
        (progn
          (if (not char-budget)
              (while (and (< cursor total) (not emitted))
                (let* ((next (djot--ir-next-top blocks cursor))
                       (before events))
                  (setq events (djot--emit-ir-range blocks cursor next ctx
                                                    events pstate)
                        cursor next)
                  (if (eq events before)
                      (setf (djot--pstate-cursor pstate) cursor
                            saved-sections (djot--pstate-sections pstate))
                    (setq emitted t))))
            (let ((batch-start cursor))
              (while (and (< cursor total)
                          (or (= cursor batch-start)
                              (< (- (djot--ir-end (aref blocks (1- cursor)))
                                    start-beg)
                                 char-budget)))
                (setq cursor (djot--ir-next-top blocks cursor)))
              (when (> cursor batch-start)
                (setq events (djot--emit-ir-range blocks batch-start cursor ctx
                                                  events pstate)))))
          (setf (djot--pstate-cursor pstate) cursor
                (djot--pstate-events pstate) events
                committed t))
      (unless committed
        (setf (djot--pstate-sections pstate) saved-sections)))))

(defun djot--parse-blocks (pstate)
  "Emit all remaining body blocks of PSTATE and return reversed events."
  (let* ((blocks (djot--pstate-blocks pstate))
         (total (length blocks))
         (cursor (djot--pstate-cursor pstate)))
    (when (< cursor total)
      (setf (djot--pstate-events pstate)
            (djot--emit-ir-range blocks cursor total
                                 (djot--pstate-ctx pstate)
                                 (djot--pstate-events pstate) pstate)
            (djot--pstate-cursor pstate) total)))
  (djot--close-sections pstate))

;;;; Inline Parser: Leaf Elements (Verbatim, Math, Autolinks & Breaks)

(defun djot--find-matching-backticks (str pos count &optional lim)
  "Find matching run of exactly COUNT backticks in STR after POS (up to LIM).
Return index of closing run or nil."
  (let* ((full-len (length str))
         (len (or lim full-len))
         (i pos)
         (found nil)
         hit)
    (while (and (< i len) (not found)
                (setq hit (string-search "`" str i))
                (< hit len))
      (setq i (1+ hit))
      ;; Count the full run in STR so a slice boundary LIM cannot split one.
      (while (and (< i full-len) (eq (aref str i) ?`))
        (setq i (1+ i)))
      (when (and (eq (- i hit) count) (<= i len))
        (setq found hit)))
    found))

(defsubst djot--slice-verbatim (str start end)
  "Extract verbatim slice STR[START..END), stripping backtick-adjacent spaces."
  (when (and (>= (- end start) 2)
             (eq (aref str start) ?\s)
             (eq (aref str (1+ start)) ?`))
    (setq start (1+ start)))
  (when (and (>= (- end start) 2)
             (eq (aref str (1- end)) ?\s)
             (eq (aref str (- end 2)) ?`))
    (setq end (1- end)))
  (if (= start end) "" (substring str start end)))

(defsubst djot--raw-format-end (str pos limit)
  "Return the position after a {=format} suffix at POS in STR before LIMIT."
  (when (and (< (+ pos 3) limit)
             (= (aref str pos) ?\{) (= (aref str (1+ pos)) ?=))
    (let ((i (+ pos 2)))
      (while (and (< i limit) (djot--raw-format-char-p (aref str i)))
        (setq i (1+ i)))
      (and (> i (+ pos 2)) (< i limit) (= (aref str i) ?\}) (1+ i)))))

(defsubst djot--read-verbatim (str open limit events pairs
                                   &optional in-fn smap)
  "Read backticks at OPEN in STR using PAIRS and return (EVENTS . NEXT).
Only a closed run can carry a raw format or attributes.  An unmatched
opener consumes the remainder of the slice up to LIMIT.
Optional IN-FN and SMAP notify the inline observer."
  (let ((body (1+ open)))
    (while (and (< body limit) (= (aref str body) ?`))
      (setq body (1+ body)))
    (let* ((width (- body open))
           (close (djot--find-matching-backticks str body width limit))
           ;; A backslash cannot protect spaces in unclosed code.
           (stop (or close limit))
           (raw (progn
                  (unless close
                    (while (and (> stop body) (= (aref str (1- stop)) ?\s))
                      (setq stop (1- stop))))
                  (djot--slice-verbatim str body stop)))
           (next (if close (+ close width) limit))
           (format-end (djot--raw-format-end str next limit)))
      (if format-end
          (let ((name (substring str (+ next 2) (1- format-end))))
            (push (list 'raw-inline name raw) events)
            (setq next format-end))
        (let ((group (djot--inline-attrs str next limit pairs)))
          (push (if (car group) (list 'start 'code (car group))
                  '(start code nil))
                events)
          (push (list 'str raw) events)
          (push '(end code) events)
          (setq next (or (cdr group) next))))
      (djot--obs-inline in-fn smap (if format-end 'raw-inline 'code)
                        str open next body close)
      (cons events next))))

(defsubst djot--push-math (text display attrs events)
  "Push math TEXT and its delimiters onto reversed EVENTS.
DISPLAY selects display math.  Attach ATTRS to its opener."
  (let ((opener (if display
                    '(start display-math nil)
                  '(start inline-math nil))))
    (push (if attrs (list 'start (cadr opener) attrs) opener) events)
    (push (list 'str text) events)
    (cons (if display '(end display-math) '(end inline-math)) events)))

(defun djot--read-math (str pos end pairs &optional in-fn smap)
  "Read math at POS in STR before END, consulting PAIRS for attributes.
Return [text display attrs next].  An unmatched backtick run consumes
the remainder of the slice up to END, matching verbatim spans.
Optional IN-FN and SMAP notify the inline observer."
  (let* ((next (1+ pos))
         (display (and (< next end) (= (aref str next) ?$)))
         (open (if display (1+ next) next))
         (body open))
    (while (and (< body end) (= (aref str body) ?`))
      (setq body (1+ body)))
    (let ((width (- body open)))
      (when (> width 0)
        (let* ((close (djot--find-matching-backticks str body width end))
               (stop (or close end))
               (raw (progn
                      (unless close
                        (while (and (> stop body)
                                    (= (aref str (1- stop)) ?\s))
                          (setq stop (1- stop))))
                      (djot--slice-verbatim str body stop)))
               (after (if close (+ close width) end))
               (group (and close (djot--inline-attrs str after end pairs))))
          (djot--obs-inline in-fn smap (if display 'display-math 'inline-math)
                            str pos (or (cdr group) after) body close)
          (vector raw display (car group) (or (cdr group) after)))))))

(defconst djot--autolink-re
  (concat "<\\([a-zA-Z][a-zA-Z0-9+.-]*:[^ \t\r\n<>]+"
          "\\|[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]\\{2,\\}\\)>"
          "\\|<")
  "Match an autolink or just the opening angle bracket.
The fallback keeps a failed match from searching the rest of the paragraph.")

(defsubst djot--match-autolink (str pos end)
  "Match an autolink at the opening angle bracket POS in STR before END.
On success, match group 1 contains the destination."
  (and (< (1+ pos) end)
       (aref djot--autolink-start-table (aref str (1+ pos)))
       (string-match djot--autolink-re str pos)
       (match-beginning 1)
       (<= (match-end 0) end)))

(defun djot--hardbreak-chunks (str start end chunks)
  "Add STR[START..END) to reversed CHUNKS, trimming before a hard break.
Only the final source fragment touches the break.  Whitespace before
an intervening comment or empty attribute group stays in CHUNKS."
  (when start
    (while (and (> end start) (djot--hspace-p (aref str (1- end))))
      (setq end (1- end)))
    (when (< start end)
      (push (substring str start end) chunks)))
  chunks)

(defsubst djot--hardbreak-end (str pos end terminated)
  "Return the resume position for a hard break at POS in STR before END.
TERMINATED is t when a physical newline was stripped at END, nil at
EOF without a trailing newline, or `none' for interior slices and
table cells where END is not a line boundary."
  (let ((i (1+ pos)))
    (while (and (< i end) (djot--hspace-p (aref str i)))
      (setq i (1+ i)))
    (cond
     ((eq i end)
      (and (not (eq terminated 'none))
           (or terminated (eq i (1+ pos)) (eq (aref str (1+ pos)) ?\t))
           end))
     ((eq (aref str i) ?\n) (1+ i)))))

(defun djot--push-dashes (count events)
  "Push dashes for COUNT hyphens onto reversed EVENTS.
Prefer all em dashes, then all en dashes.  For mixed runs, leave two
or four hyphens for the final en dashes."
  (let ((ems (cond ((zerop (% count 3)) (/ count 3))
                   ((zerop (% count 2)) 0)
                   (t (/ (- count 2) 3)))))
    (dotimes (_ ems) (push '(em-dash) events))
    (dotimes (_ (/ (- count (* 3 ems)) 2)) (push '(en-dash) events))
    events))

(defsubst djot--dash-end (str pos end)
  "Find the end of a dash run at POS in STR before END.
Leave the final hyphen of -} for the closing brace."
  (let ((i (1+ pos)))
    (while (and (< i end) (eq (aref str i) ?-))
      (setq i (1+ i)))
    (if (and (< i end) (eq (aref str i) ?\})) (1- i) i)))

(defsubst djot--symbol-close (str pos end)
  "Return the closing colon of a symbol at POS in STR before END."
  (let ((i (1+ pos)))
    (while (and (< i end) (aref djot--symbol-char-table (aref str i)))
      (setq i (1+ i)))
    (and (> i (1+ pos)) (< i end) (eq (aref str i) ?:) i)))

(defconst djot--word-space-table
  (djot--make-char-table '((9 . 13) (#x2000 . #x200a))
                         '(?\s #xa0 #x1680 #x2028 #x2029
                               #x202f #x205f #x3000 #xfeff))
  "Whitespace that separates a bare word from preceding inline text.")

(defun djot--opening-cell (events tag)
  "Find the opener cell matching the leading (end TAG) in reversed EVENTS."
  (let ((cursor (cdr events)) (depth 1) found)
    (while (and cursor (not found))
      (let ((ev (car cursor)))
        (when (and (consp ev) (eq (cadr ev) tag))
          (pcase (car ev)
            ('end (setq depth (1+ depth)))
            ('start
             (setq depth (1- depth))
             (when (= depth 0) (setq found cursor))))))
      (setq cursor (cdr cursor)))
    found))

(defun djot--wrap-last-word (events attrs tail-length)
  "Wrap the final word of the leading text in reversed EVENTS with ATTRS.
TAIL-LENGTH, when given, limits the word to the last source fragment."
  (let* ((s (cadar events))
         (end (length s))
         (limit (if tail-length (- end tail-length) 0))
         (i end))
    (while (and (> i limit)
                (not (aref djot--word-space-table (aref s (1- i)))))
      (setq i (1- i)))
    (if (= i end)
        events
      (let ((rest (cdr events)))
        (when (> i 0)
          (push (list 'str (substring s 0 i)) rest))
        (push (list 'start 'span attrs) rest)
        (push (list 'str (if (= i 0) s (substring s i))) rest)
        (cons '(end span) rest)))))

(defun djot--attach-trailing-attrs (events attrs &optional tail-length)
  "Attach ATTRS to the last element or word in reversed EVENTS.
TAIL-LENGTH bounds the final source fragment of a combined text event."
  (if (null attrs)
      events
    (pcase (car-safe (car events))
      ('end
       (let* ((tag (cadar events))
              (cell (djot--opening-cell events tag)))
         (when cell
           (let* ((meta (nth 2 (car cell)))
                  (new-meta
                   (if (and (consp meta) (keywordp (car meta)))
                       (plist-put (copy-sequence meta) :attrs
                                  (djot--attrs-merge
                                   (plist-get meta :attrs) attrs))
                     (djot--attrs-merge meta attrs))))
             ;; The event itself may be shared with another occurrence.
             (setcar cell (list 'start tag new-meta)))))
       events)
      ('str (djot--wrap-last-word events attrs tail-length))
      ('footnote-ref
       (let* ((ev (car events))
              (merged (djot--attrs-merge (nth 2 ev) attrs)))
         (cons (list 'footnote-ref (cadr ev) merged) (cdr events))))
      (_ events))))

(defun djot--flush-chunks (run-start end-pos str chunks events)
  "Flush CHUNKS and optional STR[RUN-START..END-POS) onto EVENTS."
  (when (and run-start (< run-start end-pos))
    (push (substring str run-start end-pos) chunks))
  (cons (list 'str (if (cdr chunks)
                       (apply #'concat (nreverse chunks))
                     (car chunks)))
        events))

(defmacro djot--flush-text (run-start end-pos str chunks events)
  "Flush pending slice STR[RUN-START..END-POS) and CHUNKS into EVENTS."
  `(cond
    (,chunks
     (setq ,events (djot--flush-chunks ,run-start ,end-pos ,str ,chunks ,events)
           ,run-start nil
           ,chunks nil))
    (,run-start
     (when (< ,run-start ,end-pos)
       (push (list 'str (substring ,str ,run-start ,end-pos)) ,events))
     (setq ,run-start nil))))

;;;; Inline Parser: Plain Text, Labels & Links

(defun djot--events-plain-text (events)
  "Extract the visible text of EVENTS for heading IDs and implicit targets."
  (if (and events (null (cdr events)) (eq (caar events) 'str))
      (cadar events)
    (mapconcat
     (lambda (ev)
       (pcase ev
         (`(str ,s) s)
         (`(softbreak) " ")
         (`(hardbreak) " ")
         (`(non-breaking-space) "\u00a0")
         (`(left-single-quote . ,_) "\u2018")
         (`(right-single-quote . ,_) "\u2019")
         (`(left-double-quote . ,_) "\u201c")
         (`(right-double-quote . ,_) "\u201d")
         (`(ellipses) "\u2026")
         (`(en-dash) "\u2013")
         (`(em-dash) "\u2014")
         (`(symbol ,s) (concat ":" s ":"))
         (_ "")))
     events "")))

;; Body HTML renders "hi" as curly quotes.  For !["hi"](u), `djot--push-image'
;; uses hi as the alt text.  For ["hi"][], `djot--reference-start' looks
;; up hi while the link still displays curly quotes.  Both derive their plain
;; text with `djot--label-piece'.  Only lookup normalizes whitespace.
(defsubst djot--label-piece (event)
  "Return EVENT's literal contribution to label text, or nil to omit it."
  (pcase (car event)
    ('str (cadr event))
    ((or 'softbreak 'hardbreak) "\n")
    ((or 'left-single-quote 'right-single-quote)
     (unless (eq (cadr event) 'paired) "'"))
    ((or 'left-double-quote 'right-double-quote)
     (unless (eq (cadr event) 'paired) "\""))
    ('ellipses "...")
    ('en-dash "--")
    ('em-dash "---")
    ('raw-inline (nth 2 event))))

(defun djot--label-content (children &optional stop)
  "Collect literal text from reversed CHILDREN up to STOP."
  (let (parts)
    (while (not (eq children stop))
      (when-let* ((piece (djot--label-piece (pop children))))
        (push piece parts)))
    (if (cdr parts) (apply #'concat parts) (or (car parts) ""))))

(defun djot--heading-id-text (text ctx)
  "Read the visible characters of formatted heading TEXT using CTX."
  (djot--label-content
   (djot--push-inlines text ctx nil nil nil nil 'reference)))

(defconst djot--inline-special-re
  "[\n\\$`<\\[{_*^~'\"]\\|\\.\\.\\.\\|--\\|!\\[\\|:[a-zA-Z0-9_+-]"
  "Match inline triggers, skipping isolated dots, hyphens, colons and bangs.")

(defconst djot--plain-end-re
  (concat djot--inline-special-re "\\|]")
  "Stop at any inline trigger or possible end of a label.")

(defsubst djot--plain-close (str pos end marker)
  "Find MARKER before END in STR when the text from POS is plain."
  (let ((hit (string-match-p djot--plain-end-re str pos)))
    (and hit (< hit end) (eq (aref str hit) marker) hit)))

(defsubst djot--plain-delimiter-close (str pos end marker first)
  "Find a simple closing MARKER for text at POS in STR before END.
FIRST is the character at POS, or nil at the slice boundary.  Reject
whitespace at either edge and leave explicit closers to the index."
  (and first (not (djot--ws-char-p first)) (not (eq first ?\}))
       (let ((hit (djot--plain-close str pos end marker)))
         (and hit (> hit pos)
              (not (djot--ws-char-p (aref str (1- hit))))
              (or (eq (1+ hit) end) (not (eq (aref str (1+ hit)) ?\})))
              hit))))

(defsubst djot--label-suffix-p (str close end)
  "Does the bracket at CLOSE in STR begin a suffix before END?"
  (and (< (1+ close) end) (memq (aref str (1+ close)) '(?\( ?\[ ?\{))))

(defun djot--scan-destination (str start end pairs)
  "Decode the confirmed target in STR from START to END.
Use PAIRS to keep note labels literal, including their escapes.
Other inline markup stays in the URL and does not emit events."
  (let ((i start) parts hit)
    (while (and i (< i end)
                (setq hit (string-match-p "[\\`<{[]" str i))
                (< hit end))
      (setq i (1+ hit))
      (pcase (aref str hit)
        (?\[
         (when (and (< i end) (= (aref str i) ?^))
           ;; A reference key can also start with [^.  Only a
           ;; completed note protects escapes inside its label.
           (let ((note (gethash hit pairs)))
             (when (and note (< note end)
                        (eq (gethash note pairs) 'note-end))
               (setq i (1+ note))))))
        (?\\
         (when (< i end)
           (let ((ch (aref str i)))
             (when (or (djot--ascii-punct-p ch) (= ch ?\s)
                       ;; A backslash before a line break is also an escape.
                       ;; Preserve any intervening spaces or tabs.
                       (and (djot--ws-char-p ch)
                            (let ((j i))
                              (while (and (< j end)
                                          (djot--hspace-p (aref str j)))
                                (setq j (1+ j)))
                              (when (and (< j end)
                                         (= (aref str j) ?\r))
                                (setq j (1+ j)))
                              (and (< j end) (= (aref str j) ?\n)))))
               (push (substring str start hit) parts)
               (setq start i))
             (setq i (1+ i)))))
        (?`
         ;; Backslashes within verbatim spans are literal in destinations.
         (while (and (< i end) (= (aref str i) ?`)) (setq i (1+ i)))
         (let* ((width (- i hit))
                (close (djot--find-matching-backticks str i width end)))
           (setq i (and close (+ close width)))))
        (?< (when (djot--match-autolink str hit end) (setq i (match-end 0))))
        (?\{ (let ((attrs (djot--parse-attrs-at str hit end)))
               (when attrs (setq i (cdr attrs)))))))
    (when i
      (let ((url (substring str start end)))
        (when parts
          (push url parts)
          (setq url (apply #'concat (nreverse parts))))
        (if (string-match-p "[\r\n]" url)
            (replace-regexp-in-string "[\r\n]" "" url)
          url)))))

(defsubst djot--plain-destination (str start end)
  "Return the end of a plain target in STR from START up to END.
Leave escapes, nested parentheses and ambiguous labels to the stack."
  (let ((hit (string-match-p "[\\`()<{\r\n[]" str start)))
    (and hit (< hit end) (= (aref str hit) ?\)) hit)))

(defsubst djot--resolved-opener (image key entry attrs)
  "Make a link or IMAGE opener from KEY, its lookup ENTRY and ATTRS."
  (let* ((attrs (djot--attrs-merge (cdr entry) attrs))
         (meta (cond ((not image) (list :href (car entry) :attrs attrs))
                     (entry (list :src (car entry) :attrs attrs))
                     (t (list :src nil :reference key :attrs attrs)))))
    (list 'start (if image 'image 'link) meta)))

(defun djot--reference-start (ctx image label attrs)
  "Resolve LABEL in CTX and build a link or IMAGE opener with ATTRS.
LABEL can be nil for a link known to have no target."
  (let* ((key (and label (djot--normalize-ref label)))
         (entry (and key (not (string-empty-p key))
                     (gethash key (djot--ctx-links ctx)))))
    (djot--resolved-opener image key entry attrs)))

(defun djot--plain-label-suffix (str after end)
  "Read a simple link or reference AFTER a plain label in STR before END.
The caller has ruled out braces and competing openers."
  (when (< after end)
    (let ((start (1+ after)))
      (pcase (aref str after)
        (?\(
         (when-let* ((close (djot--plain-destination str start end)))
           (vector 'inline (substring str start close) nil (1+ close))))
        (?\[
         (when-let* ((close (djot--plain-close str start end ?\])))
           (vector 'reference (and (> close start) (substring str start close))
                   nil (1+ close))))))))

(defun djot--label-suffix (str after end pairs image)
  "Read the suffix AFTER a label in STR before END, using PAIRS.
Return [kind target attributes resume] or nil.  An empty reference has
a nil target until its label is parsed.  An IMAGE cannot be a span."
  (when (< after end)
    (pcase (aref str after)
      (?\(
       (when-let* ((dest (gethash after pairs)))
         (let* ((next (cdr dest))
                (group (djot--inline-attrs str next end pairs)))
           (vector 'inline (car dest) (car group) (or (cdr group) next)))))
      (?\[
       (when-let* ((close (gethash after pairs)))
         (let* ((next (1+ close))
                (group (djot--inline-attrs str next end pairs))
                (key (and (> close (1+ after))
                          (substring str (1+ after) close))))
           (vector 'reference key (car group) (or (cdr group) next)))))
      (?\{
       (unless image
         (let ((group (gethash after pairs)))
           (when (consp group)
             (vector 'span nil (car group) (cdr group)))))))))

(defsubst djot--label-start (kind target attrs image text ctx)
  "Return an opening event for KIND with TARGET and ATTRS in CTX.
IMAGE selects image metadata.  Plain TEXT can resolve an implicit
reference immediately.  Return nil to defer a formatted implicit label."
  (pcase kind
    ('span (list 'start 'span attrs))
    ('inline
     (if image
         (list 'start 'image (list :src target :attrs attrs))
       (list 'start 'link (list :href target :attrs attrs))))
    ('reference
     (when (or target text)
       (djot--reference-start ctx image (or target text) attrs)))))

(cl-defstruct (djot--label-span
               (:type vector) (:copier nil)
               (:constructor djot--make-label-span (close open)))
  "Private closing and opening cells with offsets from the right."
  close open left right)

(defun djot--label-text (spans)
  "Build one normalized string for SPANS, recording offsets from its end.
Walk the reversed events once.  Defer each separating space until a
nonempty piece to its left needs it.  That keeps empty labels empty."
  (let ((cursor (djot--label-span-close (car spans)))
        (stop (cdr (djot--label-span-open (car spans))))
        (width 0) stack parts space)
    (while (not (eq cursor stop))
      (cond
       ((and spans (eq cursor (djot--label-span-close (car spans))))
        (push (pop spans) stack)
        (setf (djot--label-span-right (car stack)) width))
       ((and stack (eq cursor (djot--label-span-open (car stack))))
        (setf (djot--label-span-left (car stack)) width)
        (pop stack))
       (t
        (when-let* ((s (djot--label-piece (car cursor)))
                    (_ (not (string-empty-p s))))
          (let ((piece (djot--normalize-ref s)))
            (if (string-empty-p piece)
                (setq space t)
              (when (and parts
                         (or space (djot--ws-char-p (aref s (1- (length s))))))
                (push " " parts)
                (setq width (1+ width)))
              (push piece parts)
              (setq width (+ width (length piece))
                    space (djot--ws-char-p (aref s 0))))))))
      (setq cursor (cdr cursor)))
    (apply #'concat parts)))

(defun djot--resolve-labels (links spans)
  "Resolve nested references in SPANS against the current LINKS.
In reverse closing order, identical nonempty ranges are consecutive
apart from empty siblings.  Reuse their lookup but merge each opener's
own attributes."
  (let* ((text (djot--label-text spans))
         (size (length text))
         (count (hash-table-count links))
         (budget (+ size count))
         lengths prev-beg prev-end key entry)
    (dolist (span spans)
      (let* ((cell (djot--label-span-open span))
             (attrs (nth 2 (car cell)))
             (image (eq (cadar cell) 'image))
             (beg (- size (djot--label-span-left span)))
             (end (- size (djot--label-span-right span))))
        ;; A space inserted at a boundary belongs to the parent.
        (when (and (< beg end) (eq (aref text (1- end)) ?\s))
          (setq end (1- end)))
        (if (= beg end)
            (setcar cell (djot--resolved-opener image "" nil attrs))
          (unless (and (eq beg prev-beg) (eq end prev-end))
            (setq key nil entry nil prev-beg beg prev-end end)
            (let ((len (- end beg)))
              ;; Index lengths once copying would cost more than a scan.
              (setq budget (- budget len))
              (when (and (> count 0) (not lengths) (< budget 0))
                (setq lengths (make-hash-table :test #'eql))
                (maphash (lambda (s _) (puthash (length s) t lengths)) links))
              (when (and (> count 0) (or (not lengths) (gethash len lengths)))
                (setq key (if (= len size) text (substring text beg end))
                      entry (gethash key links)))))
          ;; Unresolved images publish their reference name.
          (when (and image (not key))
            (setq key (if (= (- end beg) size)
                          text
                        (substring text beg end))))
          (setcar cell (djot--resolved-opener image key entry attrs)))))))

(defun djot--finish-reference (pending events ctx labels depth)
  "Resolve PENDING in CTX or collect its span with LABELS.
EVENTS starts at the closer.  DEPTH counts enclosing implicit labels.
With at most one ancestor, reading the child text again costs just one
extra pass.  Deeper chains share a single normalized string."
  (let* ((cell (car pending)) (attrs (cdr pending))
         (image (eq (cadar events) 'image)) (links (djot--ctx-links ctx))
         (needed (or image (> (hash-table-count links) 0))))
    (cond
     ((or labels (and (> depth 1) needed))
      ;; Keep the tag and its attribute alist available to the inline
      ;; reader.  Fill the final metadata before returning the events.
      (setcar cell (cond (attrs (list 'start (cadar events) attrs))
                         (image '(start image nil))
                         (t '(start link nil))))
      (push (djot--make-label-span events cell) labels)
      (if (> depth 0) labels
        (djot--resolve-labels links labels)
        nil))
     (t
      (let ((text (and needed (djot--label-content (cdr events) cell))))
        (setcar cell (djot--reference-start ctx image text attrs)))
      nil))))

;;;; Inline Parser: Delimiter & Quote Pairing Index

(defconst djot--delimiter-events
  '((?_ (start emphasis nil)    (end emphasis))
    (?* (start strong nil)      (end strong))
    (?= (start mark nil)        (end mark))
    (?+ (start insert nil)      (end insert))
    (?- (start delete nil)      (end delete))
    (?^ (start superscript nil) (end superscript))
    (?~ (start subscript nil)   (end subscript)))
  "Delimiter markers and their shared opening and closing events.")

(defconst djot--delimiter-events-table
  (let ((v (make-vector 128 nil)))
    (dolist (entry djot--delimiter-events)
      (aset v (car entry) (cdr entry)))
    v)
  "ASCII lookup table mapping delimiter markers to (OPENER CLOSER).")

(defsubst djot--delimiter-event-pair (ch)
  "Return (OPENER CLOSER) for inline delimiter marker CH, or nil."
  (and ch (< ch 128) (aref djot--delimiter-events-table ch)))

(defsubst djot--quote-can-open-p (quote-char prev next)
  "Whether QUOTE-CHAR between PREV and NEXT can open a smart quote pair.
A single quote after most punctuation is an apostrophe, even at the
start of a formatted slice."
  (and next (not (djot--ws-char-p next))
       (or (eq quote-char ?\")
           (null prev)
           (memq prev '(?\s ?\t ?\r ?\n ?\" ?' ?- ?\( ?\[)))))

(defun djot--open-run (str start close pairs opener events &optional in-fn smap)
  "Read inner pairs after START up to CLOSE in STR using PAIRS.
Reuse OPENER unless a pair has its own attributes.  Return the updated
EVENTS, child bounds and any gaps to parse between successive closers."
  (let ((marker (aref str (1- start))) gaps inner)
    (while (and (< start close) (= (aref str start) marker)
                (setq inner (gethash start pairs)))
      (let* ((after (1+ inner))
             (group (djot--inline-attrs str after close pairs))
             (gap (or (cdr group) after)))
        (push (if (car group) (list 'start (cadr opener) (car group)) opener)
              events)
        (djot--obs-inline in-fn smap (cadr opener)
                          str start gap (1+ start) inner)
        (push (and (< gap close) (cons gap close)) gaps)
        (setq start (1+ start) close inner)))
    (vector events start close gaps)))

(defconst djot--pair-re
  "[]\\`<[{_*^~'\"]\\|[=+-]}\\|:[a-zA-Z0-9_+-]"
  "Possible delimiters and starts of opaque inline tokens.")

(defconst djot--destination-pair-re (concat djot--pair-re "\\|[()]")
  "Include parentheses while checking a provisional destination.")

(defun djot--pair-code-end (str open end &optional start)
  "Skip the verbatim run at OPEN in STR, up to END.
Optional START bounds the slice when checking for a preceding `$' math marker."
  (let ((i (1+ open))
        (base (or start 0)))
    (while (and (< i end) (eq (aref str i) ?`)) (setq i (1+ i)))
    (let* ((width (- i open))
           (close (djot--find-matching-backticks str i width end)))
      (if close
          (let* ((next (+ close width))
                 (math-p
                  (let ((d (1- open)))
                    (when (and (>= d base) (eq (aref str d) ?$))
                      ;; Two `$' chars always leave at least the second
                      ;; unescaped as math regardless of leading backslashes.
                      (if (and (> d base) (eq (aref str (1- d)) ?$))
                          t
                        (let ((bs d))
                          (while (and (> bs base) (eq (aref str (1- bs)) ?\\))
                            (setq bs (1- bs)))
                          (zerop (logand (- d bs) 1))))))))
            (or (and (not math-p) (djot--raw-format-end str next end)) next))
        end))))

(defmacro djot--paren-slot ()
  "Compile-time slot index for parentheses in `djot--inline-pairs' heads."
  0)

(defmacro djot--bracket-slot ()
  "Compile-time slot index for brackets in `djot--inline-pairs' heads."
  1)

(defconst djot--head-slots
  (let ((slots (make-vector 128 nil))
        (slot 2))
    (dolist (c (cons ?' (cons ?\" (mapcar #'car djot--delimiter-events))))
      (aset slots c slot)
      (setq slot (+ slot 2)))
    slots)
  "Map ASCII markers to consecutive pairs of slots in a local head vector.
The next slot holds the explicit opener.  Slots 0 and 1 are reserved
for parentheses and brackets.")

(defconst djot--head-count (+ 6 (* 2 (length djot--delimiter-events)))
  "Two bracket stacks, four quote slots and two per delimiter.")

(cl-defstruct (djot--opener
               (:type vector) (:copier nil)
               (:constructor djot--make-opener
                             (key pos prev parent &optional extra)))
  "Inline delimiter opener frame on the pairing stack."
  key pos prev parent extra)

(cl-defstruct (djot--pending (:type vector) (:constructor nil) (:copier nil))
  "Provisional inline link target [OPENER CLOSE BRACKETS]."
  opener close brackets)

(cl-defstruct (djot--suffix (:type vector) (:constructor nil) (:copier nil))
  "Parsed link/image/span label suffix [KIND TARGET ATTRS RESUME]."
  kind target attrs resume)

(defsubst djot--pop-through (heads stack match)
  "Remove MATCH and all newer openers from STACK and update HEADS.
Frames hold [kind position previous-of-kind parent].  An optional
fifth slot is the first position of a run or the end of a link label.
Completed pairs have left the stack and cannot be invalidated here."
  ;; Parentheses inside a completed span no longer balance the URL.
  (let ((parens (aref heads (djot--paren-slot))))
    (when parens
      (while (and parens (> (car parens) (djot--opener-pos match)))
        (pop parens))
      (aset heads (djot--paren-slot) parens)))
  (let ((rest (djot--opener-parent match)))
    (while (not (eq stack rest))
      (let ((key (djot--opener-key stack)))
        (aset heads key (djot--opener-prev stack))
        (setq stack (djot--opener-parent stack))))
    rest))

(defun djot--pair-run (str pos end open pairs)
  "Match adjacent closers in STR at POS up to END against run OPEN.
Record each pair in PAIRS.  Return the first unconsumed position.
Keep any unclosed prefix on OPEN for later, staggered closers."
  (let ((first (djot--opener-extra open))
        (last (djot--opener-pos open))
        (c (aref str pos)))
    (while (and (>= last first) (< pos end) (eq (aref str pos) c)
                (or (eq (1+ pos) end) (not (eq (aref str (1+ pos)) ?\}))))
      (puthash last pos pairs)
      (setq last (1- last) pos (1+ pos)))
    (setf (djot--opener-pos open) last)
    pos))

(cl-defstruct (djot--pidx (:type vector) (:copier nil)
                         (:constructor djot--make-pidx))
  "Mutable delimiter-indexing state used by `djot--inline-pairs'."
  pairs heads stack brackets pending replay)

(defun djot--pair-close-paren (st str i after)
  "Handle closing `)' at I in STR (next pos AFTER) for delimiter index ST."
  (let ((heads (djot--pidx-heads st))
        (pending (djot--pidx-pending st)))
    (cond
     ((aref heads (djot--paren-slot))
      (pop (aref heads (djot--paren-slot))))
     ((eq (djot--pending-opener pending) (aref heads (djot--bracket-slot)))
      (pcase-let ((`[,open ,close ,balance] pending))
        (let* ((pairs (djot--pidx-pairs st))
               (url (djot--scan-destination str (+ close 2) i pairs)))
          (when url
            (puthash (djot--opener-pos open) close pairs)
            (puthash (1+ close) (cons url after) pairs)
            (setf (djot--pidx-stack st)
                  (djot--pop-through heads (djot--pidx-stack st) open)
                  (djot--pidx-brackets st) balance)))
        (setf (djot--pidx-pending st) nil))))))

(defun djot--pair-close-bracket (st str i end next after)
  "Handle closing `]' at I in STR up to END for state ST.
Return the updated scan position AFTER."
  (let* ((heads (djot--pidx-heads st))
         (pairs (djot--pidx-pairs st))
         (pending (djot--pidx-pending st))
         (replay (djot--pidx-replay st))
         (brackets (djot--pidx-brackets st))
         (raw (pop brackets))
         (open (aref heads (djot--bracket-slot)))
         (pos (and open (djot--opener-pos open)))
         (ref (and open (djot--opener-extra open)))
         (note (and pos (eq (aref str (1+ pos)) ?^))))
    (setf (djot--pidx-brackets st) brackets)
    (cond
     ((or note ref)
      (when (and pending note) (puthash i 'note-end pairs))
      (when ref (puthash (1+ ref) i pairs))
      (puthash pos (or ref i) pairs)
      (setf (djot--pidx-stack st)
            (djot--pop-through heads (djot--pidx-stack st) open)))
     ((and open (djot--label-suffix-p str i end)
           ;; A suffix inside an unfinished comment cannot
           ;; reach back to a label preceding the comment.
           (or (>= i (cdr replay)) (> pos (car replay))))
      ;; Reusing the pending label or starting a nested target
      ;; disqualifies the previous destination.
      (when (and pending (or (eq open (djot--pending-opener pending))
                             (eq next ?\()))
        (setf (djot--pidx-pending st) nil)
        (aset heads (djot--paren-slot) nil))
      (setf (djot--pidx-stack st)
            (djot--pop-through heads (djot--pidx-stack st) open))
      (cond
       ((eq next ?\[)
        ;; The reference is provisional.  A closer inside the
        ;; key can still match a delimiter outside the label.
        (setf (djot--opener-extra open) i)
        (aset heads (djot--bracket-slot) open)
        (push (1+ i) (djot--pidx-brackets st))
        (setf (djot--pidx-stack st) open)
        (setq after (+ i 2)))
       ((eq next ?\()
        ;; The innermost inline target takes precedence.
        (let* ((start (+ i 2))
               (tail (djot--plain-destination str start end)))
          (if tail
              (progn
                (puthash pos i pairs)
                (puthash after (cons (substring str start tail) (1+ tail))
                         pairs)
                (setq after (1+ tail)))
            ;; Keep the original [ eligible until a ) confirms
            ;; the target or a competing pair discards it.
            (setf (djot--pidx-pending st) (vector open i brackets)
                  (djot--pidx-stack st) open)
            (aset heads (djot--bracket-slot) open)
            (setq after start))))
       (t
        (when-let* ((group (djot--index-inline-attrs
                            str after end pairs replay)))
          (puthash pos i pairs)
          (setq after (cdr group))))))
     ;; [a[b]c](u) keeps its inner brackets as text, whereas
     ;; [a]b](u) can still acquire the later suffix.
     ;; A footnote key, unlike link text, cannot absorb a
     ;; bare bracket pair.  Leave the inner opener eligible.
     ((and open (eq raw pos) brackets (djot--opener-prev open)
           (eq (car brackets) (djot--opener-pos (djot--opener-prev open)))
           (not (eq (aref str (1+ (car brackets))) ?^)))
      (aset heads (djot--bracket-slot) (djot--opener-prev open))))
    after))

(defun djot--pair-open-brace (st str i end next after)
  "Handle opening `{' at I in STR up to END for state ST.
Return the updated scan position AFTER."
  ;; Inline `{' followed by a delimiter or quote opens a braced marker,
  ;; never an inline attribute group.
  (let* ((heads (djot--pidx-heads st))
         (marker (or (djot--delimiter-event-pair next)
                     (memq next '(?' ?\"))))
         (group (and (not marker)
                     (djot--index-inline-attrs
                      str i end (djot--pidx-pairs st) (djot--pidx-replay st)))))
    (when marker
      (let* ((key (1+ (aref djot--head-slots next)))
             (frame (djot--make-opener key i (aref heads key)
                                       (djot--pidx-stack st))))
        (setf (djot--pidx-stack st) frame)
        (aset heads key frame)
        (setq after (+ i 2))))
    (if group (cdr group) after)))

(defun djot--pair-delimiter (st str start i end c next after)
  "Handle inline delimiter or quote C at I in STR[START..END) for state ST.
Return the updated scan position AFTER."
  (let* ((heads (djot--pidx-heads st))
         (pairs (djot--pidx-pairs st))
         (pending (djot--pidx-pending st))
         (explicit (eq next ?\}))
         (slot (aref djot--head-slots c))
         (key (if explicit (1+ slot) slot))
         (open (aref heads key))
         (quote-p (memq c '(?' ?\")))
         (prev (and (> i start) (aref str (1- i)))))
    (cond
     ((and open pending
           (eq (djot--pending-opener pending)
               (aref heads (djot--bracket-slot)))
           (< (djot--opener-pos open) (djot--pending-close pending))
           (or explicit (not (djot--ws-char-p prev))))
      ;; A target cannot close a marker from outside the link.
      nil)
     ((and open
           (> i (+ (djot--opener-pos open) (if explicit 2 1)))
           (or explicit (not (djot--ws-char-p prev))))
      (let ((stack (djot--pop-through heads (djot--pidx-stack st) open)))
        (if (null (djot--opener-extra open))
            (progn
              (puthash (djot--opener-pos open) i pairs)
              (when quote-p (puthash i t pairs))
              (setf (djot--pidx-stack st) stack))
          (setq after (djot--pair-run str i end open pairs))
          (if (>= (djot--opener-pos open) (djot--opener-extra open))
              (progn
                (aset heads key open)
                (setf (djot--pidx-stack st) open))
            (setf (djot--pidx-stack st) stack)))))
     ((and (not explicit) next
           (if quote-p (djot--quote-can-open-p c prev next)
             (not (djot--ws-char-p next))))
      (let ((frame
             (if (or quote-p (not (eq next c)))
                 (djot--make-opener key i open (djot--pidx-stack st))
               ;; Adjacent identical markers cannot close one another.
               ;; Leave the last marker for an explicit closer or space.
               (while (and (< after end) (= (aref str after) c))
                 (setq after (1+ after)))
               (when (or (= after end) (= (aref str after) ?\})
                         (djot--ws-char-p (aref str after)))
                 (setq after (1- after)))
               (djot--make-opener key (1- after) open (djot--pidx-stack st)
                                  i))))
        (setf (djot--pidx-stack st) frame)
        (aset heads key frame))))
    after))

(defconst djot--delim-str-table
  (let ((tbl (make-vector 128 nil)))
    (dolist (pair '((?_ . "_") (?* . "*") (?^ . "^") (?~ . "~")
                    (?\" . "\"") (?' . "'")))
      (aset tbl (car pair) (cdr pair)))
    tbl)
  "Preallocated 1-character strings for inline delimiter/quote searches.")

(defun djot--inline-pairs (str start end)
  "Index competing openers in STR from START to END.
Each opener maps to its closer.  Quote closers also map to t since
they emit separate events.  No match means literal text.  A single
pass serves all child slices, including failed outer containers.
A suffix opener maps to the key end or the decoded destination.
An attribute opener maps to (ATTRS . END-POS), shared by all readers."
  (let* ((pairs (make-hash-table :test #'eql :size 8))
         (heads (make-vector djot--head-count nil))
         (replay (cons start start))
         (st (djot--make-pidx :pairs pairs :heads heads :replay replay))
         ;; Bracket balance is independent of opener eligibility.  A
         ;; quote can invalidate [ without deleting its literal ].
         ;; PENDING holds [label-opener label-end saved-brackets].
         ;; The ( slot in HEADS holds raw positions instead of frames.
         (i start))
    (while (and (< i end)
                (setq i (string-match-p
                         (if (djot--pidx-pending st)
                             djot--destination-pair-re
                           djot--pair-re)
                         str i))
                (< i end))
      (let* ((c (aref str i))
             (next (and (< (1+ i) end) (aref str (1+ i))))
             (after (1+ i)))
        (pcase c
          (?\\ (setq after (+ i 2)))
          (?` (setq after (djot--pair-code-end str i end start)))
          (?<
           (when (djot--match-autolink str i end)
             (let* ((tail (match-end 0))
                    (open (and (djot--pidx-brackets st)
                               (aref heads (djot--bracket-slot))))
                    (plain-close
                     (and open
                          (or (djot--opener-extra open)
                              (eq (aref str (1+ (djot--opener-pos open))) ?^))))
                    (hit nil))
               (when open
                 (let ((scan (1+ i))
                       (lim (1- tail)))
                   (while (and (not hit) (< scan lim)
                               (setq scan (string-search "]" str scan))
                               (< scan lim))
                     (if (or plain-close (djot--label-suffix-p str scan end))
                         (setq hit scan)
                       (setq scan (1+ scan))))))
               (unless hit
                 (setq after tail)))))
          (?:
           (let ((close (djot--symbol-close str i end)))
             (when close (setq after (1+ close)))))
          (?\( (push i (aref heads (djot--paren-slot))))
          (?\) (djot--pair-close-paren st str i after))
          (?\[
           (let ((frame (djot--make-opener (djot--bracket-slot) i
                                           (aref heads (djot--bracket-slot))
                                           (djot--pidx-stack st))))
             (setf (djot--pidx-stack st) frame)
             (push i (djot--pidx-brackets st))
             (aset heads (djot--bracket-slot) frame)))
          (?\]
           (setq after (djot--pair-close-bracket st str i end next after)))
          (?\{
           (setq after (djot--pair-open-brace st str i end next after)))
          (_
           (setq after (djot--pair-delimiter st str start i end c next after))))
        (setq i after)))
    pairs))

;;;; Inline Parser: Scanner State Machine & Main Loop

(defsubst djot--quote-event (double left paired)
  "Return a quote event for DOUBLE, LEFT and PAIRED label status."
  (if double
      (if left
          (if paired '(left-double-quote paired) '(left-double-quote))
        (if paired '(right-double-quote paired) '(right-double-quote)))
    (if left
        (if paired '(left-single-quote paired) '(left-single-quote))
      (if paired '(right-single-quote paired) '(right-single-quote)))))

(cl-defstruct (djot--istate
               (:type vector) (:copier nil)
               (:constructor djot--make-istate
                             (str ctx beg len in-fn ref-fn smap)))
  "Reusable scratch state shared between `djot--push-inlines' and readers."
  str ctx beg len pairs unbraced no-rbracket no-rbrace i run-start chunks events
  child-start child-end child-closer child-resume
  run-gaps deferred in-fn ref-fn smap)

(cl-defstruct (djot--iframe
               (:type vector) (:copier nil)
               (:constructor djot--make-iframe
                             (closer resume beg len
                                     label-kind deferred active-gaps)))
  "Saved enclosing inline slice frame on `djot--push-inlines' stack."
  closer resume beg len label-kind deferred active-gaps)

(defsubst djot--inline-set-child (st start end closer resume)
  "Record a pending nested inline child slice [START..END) in ST."
  (setf (djot--istate-child-start st) start
        (djot--istate-child-end st) end
        (djot--istate-child-closer st) closer
        (djot--istate-child-resume st) resume))

(defmacro djot--inline-save-state (st i run-start chunks events)
  "Store inline cursor state I, RUN-START, CHUNKS, EVENTS into ST."
  (let ((s (gensym "st-")))
    `(let ((,s ,st))
       (setf (djot--istate-i ,s) ,i
             (djot--istate-run-start ,s) ,run-start
             (djot--istate-chunks ,s) ,chunks
             (djot--istate-events ,s) ,events))))

(defmacro djot--inline-sync-state (st i run-start chunks events)
  "Load inline cursor state from ST back into I, RUN-START, CHUNKS, EVENTS."
  (let ((s (gensym "st-")))
    `(let ((,s ,st))
       (setq ,i (djot--istate-i ,s)
             ,run-start (djot--istate-run-start ,s)
             ,chunks (djot--istate-chunks ,s)
             ,events (djot--istate-events ,s)))))

(defsubst djot--inline-unbraced-p (st str)
  "Cache the absence of an opening brace in STR for ST.
After a hit the caller builds the index or rules out further labels."
  (or (djot--istate-unbraced st)
      (setf (djot--istate-unbraced st) (not (string-search "{" str)))))

(defsubst djot--inline-pair-at (st str pos beg end)
  "Look up POS, indexing STR[BEG..END) in ST on first use.
A simple leaf cannot have competing openers, so delay indexing
until a complex case."
  (gethash pos (or (djot--istate-pairs st)
                   (setf (djot--istate-pairs st)
                         (djot--inline-pairs str beg end)))))

(defun djot--inline-read-delimiter (st c i run-start chunks events)
  "Handle standard inline delimiter C (`_', `*', `^', `~') at I in ST."
  (let* ((str (djot--istate-str st))
         (beg (djot--istate-beg st))
         (len (djot--istate-len st))
         (next (1+ i))
         (after (and (< next len) (aref str next)))
         (can-open (and after (not (djot--ws-char-p after))
                        (not (eq after ?\}))))
         (plain (and can-open (not (djot--istate-pairs st))
                     (djot--plain-delimiter-close str next len c after)))
         (close (or plain
                    (and can-open
                         (or (djot--istate-pairs st)
                             (let ((hit (string-search
                                         (aref djot--delim-str-table c)
                                         str next)))
                               (and hit (< hit len))))
                         (djot--inline-pair-at st str i beg len)))))
    (if (not close)
        (let ((pairs (djot--istate-pairs st)))
          (unless run-start (setq run-start i))
          (setq i next)
          (when pairs
            (while (and (< i len) (eq (aref str i) c) (not (gethash i pairs)))
              (setq i (1+ i)))))
      (djot--flush-text run-start i str chunks events)
      (let* ((end-pos (1+ close))
             (pairs (djot--istate-pairs st))
             (group (djot--inline-attrs str end-pos len pairs))
             (resume (or (cdr group) end-pos))
             (pair (djot--delimiter-event-pair c))
             (opener (car pair))
             (closer (cadr pair))
             (in-fn (djot--istate-in-fn st))
             (smap (djot--istate-smap st)))
        (push (if (car group) (list 'start (cadr opener) (car group)) opener)
              events)
        (djot--obs-inline in-fn smap (cadr opener) str i resume next close)
        (cond
         (plain
          (push (list 'str (substring str next close)) events)
          (push closer events)
          (setq i resume))
         ((eq after c)
          (pcase-let ((`[,opened ,start ,limit ,gaps]
                       (djot--open-run str next close pairs opener events
                                       in-fn smap)))
            (setq events opened)
            (setf (djot--istate-run-gaps st) gaps)
            (djot--inline-set-child st start limit closer resume)))
         (t
          (djot--inline-set-child st (1+ i) close closer resume)))))
    (djot--inline-save-state st i run-start chunks events)))

(defun djot--inline-read-label (st c label-kind i run-start chunks events)
  "Handle link, image, span, or footnote reference for C (`[' or `!') in ST."
  ;; Images share label and suffix handling with links.
  ;; A literal ! leaves the following [ free to start a span.
  (let* ((str (djot--istate-str st))
         (ctx (djot--istate-ctx st))
         (beg (djot--istate-beg st))
         (len (djot--istate-len st))
         (image (eq c ?!))
         (open (if image (1+ i) i))
         (start (1+ open))
         ;; Without a closing bracket, even a plain label cannot match.
         ;; Skip the full-string brace check on subsequent openers.
         (may-close (not (djot--istate-no-rbracket st)))
         (simple (and may-close (not (djot--istate-pairs st))
                      (djot--inline-unbraced-p st str)
                      (djot--plain-close str start len ?\])))
         (leaf (and simple (djot--plain-label-suffix str (1+ simple) len)))
         ;; A later ] may still acquire a suffix.  Only commit once the
         ;; entire leaf is recognized.
         (close (cond
                 (leaf simple)
                 ((or (djot--istate-pairs st)
                      (and may-close
                           (let ((rb (string-search "]" str start)))
                             (if (and rb (< rb len)) t
                               (setf (djot--istate-no-rbracket st) t)
                               nil))))
                  (djot--inline-pair-at st str open beg len))))
         (plain (or leaf
                    (and close
                         (eq close (djot--plain-close str start len ?\])))))
         (after (and close (1+ close)))
         (note (and close (eq (aref str start) ?^)))
         (pairs (djot--istate-pairs st))
         (suffix (or leaf
                     (and after (not note)
                          (djot--label-suffix str after len pairs image))))
         (in-fn (djot--istate-in-fn st))
         (ref-fn (djot--istate-ref-fn st))
         (smap (djot--istate-smap st)))
    (cond
     ;; For `![^a](u)', skip this branch so `!' stays literal and `[^a]'
     ;; parses as a footnote reference on the next iteration.
     ((and note (not image))
      (djot--flush-text run-start i str chunks events)
      (let ((group (djot--inline-attrs str after len pairs)))
        (unless (eq label-kind 'image)
          (djot--obs-inline in-fn smap 'footnote-ref str i
                            (or (cdr group) after) (1+ start) close)
          (let ((key (djot--normalize-ref str (1+ start) close)))
            (push (if (car group)
                      (list 'footnote-ref key (car group))
                    (list 'footnote-ref key))
                  events)
            (djot--obs-ref ref-fn smap str i (or (cdr group) after) events)))
        (setq i (or (cdr group) after))))
     (suffix
      (djot--flush-text run-start i str chunks events)
      (pcase-let* ((`[,kind ,target ,attrs ,resume] suffix)
                   (text (and plain (substring str start close)))
                   (opener (djot--label-start kind target attrs image text ctx))
                   (closer (cond ((eq kind 'span) '(end span))
                                 (image '(end image))
                                 (t '(end link)))))
        ;; Reserve a cell for [formatted text][] so closing the label never
        ;; needs to splice its event list.
        (djot--obs-inline in-fn smap (cadr closer) str i resume start close)
        (push opener events)
        (unless (eq kind 'span)
          (djot--obs-ref ref-fn smap str i resume events))
        (unless opener
          (setf (djot--istate-deferred st) (cons events attrs)))
        (if plain
            (progn
              (when (< start close) (push (list 'str text) events))
              (push closer events)
              (setq i resume))
          (djot--inline-set-child st start close closer resume))))
     (t
      (unless run-start (setq run-start i))
      (setq i (1+ i))))
    (djot--inline-save-state st i run-start chunks events)))

(defun djot--inline-read-brace
    (st nested label-kind i run-start chunks events)
  "Handle braced delimiter, comment, or trailing attributes at I in ST.
NESTED, LABEL-KIND, RUN-START, CHUNKS, and EVENTS carry scanner state."
  (let* ((str (djot--istate-str st))
         (beg (djot--istate-beg st))
         (len (djot--istate-len st))
         (marker (and (< (1+ i) len) (aref str (1+ i))))
         (pair (djot--delimiter-event-pair marker))
         (entry (or (and (not (djot--istate-pairs st)) (not pair)
                         (djot--parse-consecutive-attrs str i len))
                    (and (or (djot--istate-pairs st)
                             (memq marker '(?' ?\"))
                             (and (not (djot--istate-no-rbrace st))
                                  (let ((rb (string-search "}" str (1+ i))))
                                    (if (and rb (< rb len)) t
                                      (setf (djot--istate-no-rbrace st) t)
                                      nil))))
                         (djot--inline-pair-at st str i beg len))))
         (braced-close (and pair (integerp entry) entry))
         (trailing-attrs (and (consp entry) entry))
         (in-fn (djot--istate-in-fn st))
         (smap (djot--istate-smap st)))
    (cond
     ;; A whole multiline comment without block indentation remains literal
     ;; only at top level, not inside nested inline slices.
     ((and trailing-attrs (eq marker ?%) (not nested)
           (eq i beg) (eq (cdr entry) len)
           (let ((nl (string-search "\n" str i)))
             (and nl (< nl len))))
      (setq run-start i i (1+ i)))
     ((and trailing-attrs (not (car entry)))
      (djot--obs-inline in-fn smap 'comment str i (cdr entry))
      ;; Join text across an empty group or comment.
      (when (and run-start (< run-start i))
        (push (substring str run-start i) chunks))
      (setq run-start nil i (cdr entry)))
     (braced-close
      (djot--flush-text run-start i str chunks events)
      (let* ((next (+ braced-close 2))
             (attr-res (djot--inline-attrs
                        str next len (djot--istate-pairs st)))
             (attrs (car attr-res))
             (opener (car pair)))
        (push (if attrs (list 'start (cadr opener) attrs) opener) events)
        (djot--obs-inline in-fn smap (cadr opener) str i
                          (or (cdr attr-res) next) (+ i 2) braced-close)
        (djot--inline-set-child st (+ i 2) braced-close (cadr pair)
                                (or (cdr attr-res) next))))
     ;; Braced smart quote opener: {' or {"
     ((memq marker '(?' ?\"))
      (djot--flush-text run-start i str chunks events)
      (push (djot--quote-event (eq marker ?\") t (and label-kind entry)) events)
      (djot--obs-inline in-fn smap (caar events) str i (+ i 2))
      (setq i (+ i 2)))
     (trailing-attrs
      (djot--obs-inline in-fn smap 'attributes str i (cdr entry))
      ;; Escapes leave a nonempty run.  A comment consumes adjacent
      ;; groups, so CHUNKS can reach new attributes only with a new run.
      (let ((tail (and chunks (- i run-start))))
        (djot--flush-text run-start i str chunks events)
        (setq events (djot--attach-trailing-attrs
                      events (car trailing-attrs) tail)
              i (cdr trailing-attrs))))
     (t
      (unless run-start (setq run-start i))
      ;; An unmatched explicit opener is a literal unit.
      (setq i (+ i (if pair 2 1)))))
    (djot--inline-save-state st i run-start chunks events)))

(defun djot--inline-read-quote (st c label-kind i run-start chunks events)
  "Handle ASCII smart quote C (`'' or `\"') at I in ST."
  (let ((str (djot--istate-str st))
        (beg (djot--istate-beg st))
        (len (djot--istate-len st)))
    (djot--flush-text run-start i str chunks events)
    ;; With no earlier competing opener, an apostrophe inside a word can only
    ;; be a right quote.
    (let* ((prev (and (> i beg) (aref str (1- i))))
           (next (and (< (1+ i) len) (aref str (1+ i))))
           (match (and (or (djot--istate-pairs st)
                           (not (djot--inline-unbraced-p st str))
                           (and (djot--quote-can-open-p c prev next)
                                (let ((hit (string-search
                                            (aref djot--delim-str-table c)
                                            str (1+ i))))
                                  (and hit (< hit len)))))
                       (djot--inline-pair-at st str i beg len)))
           (braced (and (< (1+ i) len) (eq (aref str (1+ i)) ?\})))
           (left (and (not braced) (not (eq match t)) (or match (eq c ?\")))))
      (push (djot--quote-event (eq c ?\") left (and label-kind match)) events)
      (djot--obs-inline (djot--istate-in-fn st) (djot--istate-smap st)
                        (caar events) str i (+ i (if braced 2 1)))
      (djot--inline-save-state st (+ i (if braced 2 1))
                               run-start chunks events))))

(defun djot--inline-read-autolink (st i run-start chunks events)
  "Handle autolink `<https://...>' or `<a@b.c>' at I in ST."
  (let ((str (djot--istate-str st))
        (len (djot--istate-len st)))
    (if (djot--match-autolink str i len)
        (let* ((target (match-string 1 str))
               (next-i (match-end 0))
               (is-email (not (string-search ":" target)))
               (href (if is-email (concat "mailto:" target) target)))
          (djot--flush-text run-start i str chunks events)
          (djot--obs-inline (djot--istate-in-fn st) (djot--istate-smap st)
                            'link str i next-i (1+ i) (1- next-i))
          (push (list 'start 'link (list :href href :attrs nil)) events)
          (push (list 'str target) events)
          (push '(end link) events)
          (setq i next-i))
      (unless run-start (setq run-start i))
      (setq i (1+ i)))
    (djot--inline-save-state st i run-start chunks events)))

(defmacro djot--inline-enter-child
    (st frames ref-depth label-kind beg i len active-gaps)
  "Push a pending child slice from ST onto FRAMES and enter it.
Updates REF-DEPTH, LABEL-KIND, BEG, I, LEN, and ACTIVE-GAPS."
  (let ((s (gensym "st-")))
    `(let ((,s ,st))
       (when-let* ((closer (and ,s (djot--istate-child-closer ,s))))
         (let ((cstart (djot--istate-child-start ,s))
               (cend (djot--istate-child-end ,s))
               (cresume (djot--istate-child-resume ,s))
               (deferred (djot--istate-deferred ,s))
               (run-gaps (djot--istate-run-gaps ,s)))
           (setf (djot--istate-child-closer ,s) nil
                 (djot--istate-deferred ,s) nil
                 (djot--istate-run-gaps ,s) nil)
           (push (djot--make-iframe closer cresume ,beg ,len
                                    ,label-kind deferred ,active-gaps)
                 ,frames)
           (when deferred (setq ,ref-depth (1+ ,ref-depth)))
           (cond ((eq (cadr closer) 'image) (setq ,label-kind 'image))
                 ((and deferred (not ,label-kind))
                  (setq ,label-kind 'reference)))
           (setq ,beg cstart ,i cstart ,len cend
                 ,active-gaps run-gaps)
           (setf (djot--istate-beg ,s) ,beg
                 (djot--istate-len ,s) ,len))))))

(defmacro djot--inline-exit-frame
    (st frames ctx ref-depth labels events beg i len
        active-gaps label-kind)
  "Close top frame of FRAMES in ST/CTX, advancing run-gaps or resuming parent.
Updates REF-DEPTH, LABELS, EVENTS, BEG, I, LEN, ACTIVE-GAPS, and LABEL-KIND."
  (let ((s (gensym "st-")))
    `(let* ((,s ,st)
            (fr (car ,frames))
            (closer (djot--iframe-closer fr))
            (reference (djot--iframe-deferred fr)))
       (push closer ,events)
       (when reference
         (setq ,ref-depth (1- ,ref-depth)
               ,labels (djot--finish-reference
                        reference ,events ,ctx ,labels ,ref-depth)))
       ;; A run stays on its frame until all inner pairs close.
       (while (and ,active-gaps (not (car ,active-gaps)))
         (push closer ,events)
         (pop ,active-gaps))
       (if ,active-gaps
           (let ((gap (pop ,active-gaps)))
             (setq ,beg (car gap) ,i ,beg ,len (cdr gap)))
         (pop ,frames)
         (setq ,i (djot--iframe-resume fr)
               ,beg (djot--iframe-beg fr)
               ,len (djot--iframe-len fr)
               ,label-kind (djot--iframe-label-kind fr)
               ,active-gaps (djot--iframe-active-gaps fr)))
       (when ,s
         (setf (djot--istate-beg ,s) ,beg
               (djot--istate-len ,s) ,len)))))

(defmacro djot--inline-call-reader (st init-form fn &rest args)
  "Ensure ST via INIT-FORM, invoke reader FN with ARGS, and sync cursor.
Last four items of ARGS must be the cursor variables I, RUN-START,
CHUNKS, EVENTS."
  (let* ((tail (last args 4))
         (i-var (nth 0 tail))
         (rs-var (nth 1 tail))
         (ch-var (nth 2 tail))
         (ev-var (nth 3 tail)))
    `(progn
       (unless ,st (setq ,st ,init-form))
       (,fn ,st ,@args)
       (djot--inline-sync-state ,st ,i-var ,rs-var ,ch-var ,ev-var))))

(defun djot--push-inlines (str ctx events &optional terminated start end
                               label-kind smap)
  "Push inline events for STR[START..END) onto reversed EVENTS using CTX.
TERMINATED marks a physical line ending beyond the outermost slice.
LABEL-KIND is nil for ordinary text.  Both `image' and `reference' mark
paired quotes so label text can omit them.  Images also suppress notes.
Optional SMAP enables observer reporting mapped to raw source offsets.
Nested slices share one delimiter index and an explicit stack of frames."
  (let* ((full-len (length str))
         (beg (or start 0))
         (len (or end full-len))
         (special-re djot--inline-special-re)
         first-hit)
    (cond
     ((>= beg len) events)
     ((or (null (setq first-hit (string-match-p special-re str beg)))
          (>= first-hit len))
      (cons (list 'str (if (and (eq beg 0) (eq len full-len))
                           str
                         (substring str beg len)))
            events))
     (t
      (let* ((i first-hit)
             (run-start (and (> first-hit beg) beg))
             (chunks nil)
             (obs (and smap (djot--ctx-observer ctx)))
             (in-fn (and obs (djot--observer--on-inline obs)))
             (ref-fn (and obs (djot--observer--on-ref obs)))
             (st nil)
             ;; Only the current slice owns these gaps between closers.
             active-gaps
             ;; Shared across slices.  REF-DEPTH counts only unresolved
             ;; implicit labels, not all links or images.
             frames (ref-depth 0) labels)
        (while (< i len)
          ;; At dispatch, i points to an inline trigger.  When set,
          ;; run-start begins the pending literal slice ending before i.
          ;; chunks holds earlier pieces of the same text, newest first.
          ;; Flushing pushes one (str ...) onto reversed events.
          (let ((c (aref str i)))
            (pcase c
              (?\n
               (djot--flush-text run-start i str chunks events)
               (push '(softbreak) events)
               (setq i (1+ i)))
              (?\\
               (let ((break-end (djot--hardbreak-end
                                 str i len (if frames 'none terminated)))
                     (next (and (< (1+ i) len) (aref str (1+ i)))))
                 (cond
                  (break-end
                   (setq chunks (djot--hardbreak-chunks str run-start i chunks)
                         run-start nil)
                   (djot--flush-text run-start i str chunks events)
                   (push '(hardbreak) events)
                   (setq i break-end))
                  ((eq next ?\s)
                   (djot--flush-text run-start i str chunks events)
                   (push '(non-breaking-space) events)
                   (setq i (+ i 2)))
                  ((and next (djot--ascii-punct-p next))
                   (djot--obs-inline in-fn smap 'escape str i (+ i 2) (1+ i))
                   (when (and run-start (< run-start i))
                     (push (substring str run-start i) chunks))
                   (setq run-start (1+ i) i (+ i 2)))
                  (t (unless run-start (setq run-start i))
                     (setq i (1+ i))))))
              (?`
               (djot--flush-text run-start i str chunks events)
               (let ((result (djot--read-verbatim
                              str i len events
                              (and st (djot--istate-pairs st))
                              in-fn smap)))
                 (setq events (car result)
                       i (cdr result))))
              ((or ?_ ?* ?^ ?~)
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                djot--inline-read-delimiter c i run-start chunks events))
              ((or ?\[ ?!)
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                djot--inline-read-label c label-kind i run-start chunks events))
              (?\{
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                djot--inline-read-brace (and frames t) label-kind
                i run-start chunks events))
              ((or ?' ?\")
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                djot--inline-read-quote c label-kind i run-start chunks events))
              (?-
               (let ((end (djot--dash-end str i len)))
                 (if (< (- end i) 2)
                     (progn (unless run-start (setq run-start i))
                            (setq i (1+ i)))
                   (djot--flush-text run-start i str chunks events)
                   (djot--obs-inline in-fn smap 'dashes str i end)
                   (setq events (djot--push-dashes (- end i) events) i end))))
              (?.
               (if (and (< (+ i 2) len)
                        (eq (aref str (1+ i)) ?.)
                        (eq (aref str (+ i 2)) ?.))
                   (progn (djot--flush-text run-start i str chunks events)
                          (push '(ellipses) events)
                          (djot--obs-inline in-fn smap 'ellipses str i (+ i 3))
                          (setq i (+ i 3)))
                 (unless run-start (setq run-start i))
                 (setq i (1+ i))))
              (?:
               (let ((close (djot--symbol-close str i len)))
                 (if close
                     (progn (djot--flush-text run-start i str chunks events)
                            (djot--obs-inline in-fn smap 'symbol
                                              str i (1+ close) (1+ i) close)
                            (push (list 'symbol (substring str (1+ i) close))
                                  events)
                            (setq i (1+ close)))
                   (unless run-start (setq run-start i))
                   (setq i (1+ i)))))
              (?$
               (let ((math (djot--read-math
                            str i len (and st (djot--istate-pairs st))
                            in-fn smap)))
                 (if math
                     (pcase-let ((`[,text ,display ,attrs ,resume] math))
                       (djot--flush-text run-start i str chunks events)
                       (setq events (djot--push-math text display attrs events)
                             i resume))
                   (unless run-start (setq run-start i))
                   (setq i (1+ i)))))
              (?<
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                djot--inline-read-autolink i run-start chunks events))
              (_
               (unless run-start (setq run-start i))
               (setq i (1+ i)))))
          ;; Push nested child frame when a delimiter or label opened one.
          (djot--inline-enter-child
           st frames ref-depth label-kind beg i len active-gaps)
          ;; Skip plain text, finishing as many enclosing slices as end here.
          (while (progn
                   (when (< i len)
                     (let ((hit (string-match-p special-re str i)))
                       (unless (and hit (eq hit i))
                         (unless run-start (setq run-start i))
                         (setq i (if (and hit (< hit len)) hit len)))))
                   (and frames (>= i len)))
            (djot--flush-text run-start len str chunks events)
            (djot--inline-exit-frame
             st frames ctx ref-depth labels events beg i len
             active-gaps label-kind)))
        (cond
         (chunks
          (setq events (djot--flush-chunks run-start len str chunks events)))
         ((and run-start (< run-start len))
          (push (list 'str (if (and (eq run-start 0) (eq len full-len))
                               str
                             (substring str run-start len)))
                events)))
        events)))))

(defun djot--parse-inlines (str ctx &optional start end smap)
  "Return inline events for STR[START..END) using CTX and optional SMAP."
  (nreverse (djot--push-inlines str ctx nil nil start end nil smap)))

;;;; Pull Parser API (Lazy Block-by-Block)

(oclosure-define (djot-parser (:predicate djot-parser-p))
  "Pull parser cursor for a Djot document.
Consume events with `djot-parser-next', `funcall', or `djot-events-to-html'."
  ctx blocks state)

(defsubst djot--plain-string (str)
  "Return STR without text properties, avoiding a copy when already plain."
  (if (and (> (length str) 0)
           (or (text-properties-at 0 str)
               (next-property-change 0 str)))
      (substring-no-properties str)
    str))

(defsubst djot--parser-ctx (parser)
  "Return the parse context of PARSER (oclosure or internal pstate)."
  (if (djot-parser-p parser)
      (djot-parser--ctx parser)
    (djot--pstate-ctx parser)))

(defsubst djot--parser-state (parser)
  "Return the internal mutable `djot--pstate' of PARSER."
  (if (djot-parser-p parser) (djot-parser--state parser) parser))

(defun djot--next-footnote (pstate state)
  "Return the next footnote batch for PSTATE and its footnote STATE."
  (let ((queue (djot--fn-queue state)))
    (if (null queue)
        (progn
          (setf (djot--pstate-phase pstate) 'done)
          (list '(end footnote-section)))
      (let* ((label (car queue))
             (num (djot--fn-next-num state))
             (ctx (djot--pstate-ctx pstate))
             (body (gethash label (djot--ctx-footnotes ctx)))
             (events nil))
        (when (= num 1)
          (push '(start footnote-section nil) events))
        (push (list 'start 'footnote-item (list :label label :num num)) events)
        (let ((before events))
          (when (and body (> (length body) 0))
            (setq events (djot--emit-ir-range
                          body 0 (length body) ctx events nil)))
          (when (eq before events)
            (push '(start paragraph nil) events)
            (push '(end paragraph) events)))
        (push '(end footnote-item) events)
        (setf (djot--fn-queue state) (cdr queue))
        (unless (cdr queue) (setf (djot--fn-tail state) nil))
        (setf (djot--fn-next-num state) (1+ num))
        (nreverse events)))))

(defun djot--parser-refill (parser &optional batch-lines)
  "Fill PARSER's empty event queue with one block or footnote item.
With BATCH-LINES, budget 64 characters per estimated line.  Always
finish the current top-level block, even if it exceeds the budget."
  (let ((pstate (djot--parser-state parser)))
    (while (and (null (djot--pstate-events pstate))
                (not (eq (djot--pstate-phase pstate) 'done)))
      (cond
       ((eq (djot--pstate-phase pstate) 'blocks)
        (if (< (djot--pstate-cursor pstate)
               (length (djot--pstate-blocks pstate)))
            (djot--emit-top-batch
             pstate (and batch-lines (* batch-lines 64)))
          (djot--close-sections pstate)
          (setf (djot--pstate-phase pstate) 'footnotes))
        (setf (djot--pstate-events pstate)
              (nreverse (djot--pstate-events pstate))))
       ((djot--pstate-footnotes pstate)
        (setf (djot--pstate-events pstate)
              (djot--next-footnote pstate (djot--pstate-footnotes pstate))))
       (t (setf (djot--pstate-phase pstate) 'done))))))

(defsubst djot--footnote-state (pstate)
  "Return PSTATE's footnote queue and numbering state, creating it on demand."
  (or (djot--pstate-footnotes pstate)
      (setf (djot--pstate-footnotes pstate)
            (djot--make-fn
             :queue nil :numbers (make-hash-table :test #'equal :size 8)
             :next-num 1 :tail nil))))

(defun djot--record-footnote-ref (parser label)
  "Record footnote reference LABEL in PARSER if not seen yet."
  (let* ((pstate (djot--parser-state parser))
         (fn-state (djot--footnote-state pstate))
         (seen (djot--fn-numbers fn-state)))
    (unless (gethash label seen)
      ;; HTML can take over after any number of references were pulled.
      (puthash label (1+ (hash-table-count seen)) seen)
      (let ((cell (list label))
            (tail (djot--fn-tail fn-state)))
        (if tail
            (setcdr tail cell)
          (setf (djot--fn-queue fn-state) cell))
        (setf (djot--fn-tail fn-state) cell)))))

(defun djot--pstate-next (pstate)
  "Consume one read-only event from internal PSTATE, or return nil at EOF."
  (let ((queue (djot--pstate-events pstate)))
    (unless queue
      (let ((case-fold-search nil))
        (djot--parser-refill pstate))
      ;; Keep only the current batch for on-demand HTML handoff resume.
      (setq queue (djot--pstate-events pstate))
      (setf (djot--pstate-batch-head pstate) queue))
    (when queue
      (let ((ev (car queue)) (next (cdr queue)))
        (setf (djot--pstate-events pstate) next)
        (unless next (setf (djot--pstate-batch-head pstate) nil))
        (when (eq (car ev) 'footnote-ref)
          (djot--record-footnote-ref pstate (cadr ev)))
        ev))))

(defun djot--make-parser (src &optional parsed observer)
  "Build a callable `djot-parser' oclosure for SRC.
Optional PARSED is an existing (BLOCKS . CTX) pair from `djot--block-parse'.
Optional OBSERVER is a `djot--observer' oclosure passed when parsing."
  (let* ((res (or parsed (djot--block-parse src observer)))
         (blocks (car res))
         (ctx (cdr res))
         (state (djot--make-pstate
                 :blocks blocks :cursor 0 :events nil
                 :ctx ctx :sections nil :phase 'blocks
                 :footnotes nil :batch-head nil)))
    (oclosure-lambda (djot-parser (ctx ctx) (blocks blocks) (state state))
        ()
      (djot--pstate-next state))))

;;;###autoload
(defun djot-parser-create (str)
  "Return a fresh callable Pull parser for the Djot source string STR.
Parse blocks, definitions and heading IDs now, then expand inlines on demand.
The parser may retain STR.  Keep it unchanged until the parser is exhausted.
Pass the parser to `djot-parser-next', `funcall', or `djot-events-to-html'."
  (let ((case-fold-search nil))
    (djot--make-parser (djot--plain-string str))))

;;;###autoload
(defun djot-parser-next (parser)
  "Consume one read-only event from PARSER, or return nil at EOF.
PARSER is a cursor returned by `djot-parser-create'.  At EOF, repeated
calls return nil.  Events and their payloads may share storage."
  (funcall parser))

;;;###autoload
(defun djot-parse (str)
  "Return the read-only events for Djot string STR in document order.
Container events have the forms (start KIND META) and (end KIND).
Text is (str TEXT).  Referenced notes follow the body in order of
first reference.  Return nil when the source produces no events."
  (let* ((case-fold-search nil)
         (parser (djot-parser-create str))
         (pstate (djot-parser--state parser))
         (events (nreverse (djot--parse-blocks pstate))))
    ;; Only references can add footnote batches.  Scan them in output
    ;; order, including references discovered inside earlier notes.
    (if (not (string-search "[^" str))
        events
      (let ((batches nil))
        (setf (djot--pstate-phase pstate) 'footnotes)
        (while events
          (push events batches)
          (dolist (ev events)
            (when (eq (car ev) 'footnote-ref)
              (djot--record-footnote-ref pstate (cadr ev))))
          (setf (djot--pstate-events pstate) nil)
          (djot--parser-refill pstate)
          (setq events (djot--pstate-events pstate)))
        (apply #'nconc (nreverse batches))))))

;;;; HTML Renderer Autoloads

;; Keep `djot-html' decoupled so parser-only callers and `djot-mode' avoid
;; loading the HTML backend until needed, while preserving the documented
;; `(require 'djot)' entry points.
(autoload 'djot-events-to-html "djot-html"
  "Return an HTML5 fragment for a Djot event list or Pull parser EVENTS.")
(autoload 'djot-render-html "djot-html"
  "Return the HTML5 fragment for Djot string STR.")
(autoload 'djot-render-region "djot-html"
  "Display the Djot region from BEG to END and return buffer `*djot-html*'."
  t)
(autoload 'djot-render-buffer "djot-html"
  "Display the accessible Djot text and return preview buffer `*djot-html*'."
  t)
(autoload 'djot-render-file "djot-html"
  "Render Djot INPUT-FILE to OUTPUT-FILE and return the output file name."
  t)
(autoload 'djot-export-html "djot-html"
  "Render Djot SOURCE into a standalone UTF-8 HTML5 document string.")
(autoload 'djot-export "djot-html"
  "Export the current buffer's accessible Djot text as a standalone HTML5 file."
  t)
(autoload 'djot-export-file "djot-html"
  "Export Djot INPUT-FILE to standalone HTML5 OUTPUT-FILE and return its name."
  t)

(provide 'djot)
;;; djot.el ends here
