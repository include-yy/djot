;;; djot.el --- Pull parser for Djot -*- lexical-binding: t; -*-

;; Copyright (C) 2026-2027 include-yy <yy@egh0bww1.com>

;; Author: include-yy <yy@egh0bww1.com>
;; Maintainer: include-yy <yy@egh0bww1.com>
;; Version: 0.2.0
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

;; A pure Emacs Lisp pull parser inspired by `hellux/jotdown' and the
;; official Djot specification (https://djot.net/).  Load `djot-html'
;; separately for HTML rendering and export.
;;
;; Pass 1 parses blocks in a single open-container pass into a flat IR
;; vector while collecting definitions and reserving IDs.  Pass 2 visits
;; blocks in source order and pushes events onto a reversed list.
;; Pull iteration reverses each batch.  Full parsing reverses the entire
;; body at once.  Footnotes follow in order of first reference.
;;
;; Quick start
;;
;;   (require 'djot)
;;   (djot-parse "Hello _world_!")
;;   (funcall (djot-parser-create "Hello _world_!"))

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup djot nil
  "Djot markup parsing, export, and editing."
  :group 'text :prefix "djot-")

;;;; Observer hooks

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
  "Report a write of KEY into TABLE at POS to OBS when present.
SOURCE is the document string, or the nested table that a transferred
definition came from, in which case POS is nil."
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
  "Report inline TYPE in TEXT[BEG..END) with SMAP to IN-FN when active.
Optional FROM and TO delimit its content."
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

;;;; Character classes and whitespace

(put 'djot--char-table 'char-table-extra-slots 0)

(defun djot--make-char-table (ranges chars)
  "Return a table marking character RANGES and individual CHARS with t."
  (let ((table (make-char-table 'djot--char-table nil)))
    (dolist (range ranges)
      (set-char-table-range table range t))
    (dolist (ch chars)
      (aset table ch t))
    table))

(defconst djot--ascii-punct-table
  (djot--make-char-table '((33 . 47) (58 . 64) (91 . 96) (123 . 126)) nil)
  "Lookup char-table for ASCII punctuation characters.")

(defsubst djot--ascii-punct-p (ch)
  "Return non-nil if CH is ASCII punctuation."
  (aref djot--ascii-punct-table ch))

(defconst djot--unicode-spaces
  '(#xa0 #x1680 (#x2000 . #x200a) #x2028 #x2029 #x202f #x205f #x3000 #xfeff)
  "Non-ASCII separators (Zs, Zl, Zp and BOM) in words and identifiers.")

(defconst djot--word-space-table
  (djot--make-char-table (cons '(9 . 13) djot--unicode-spaces) '(?\s))
  "Whitespace that separates a bare word from preceding inline text.")

(defsubst djot--hspace-p (ch)
  "Return non-nil if CH is horizontal ASCII whitespace (space or tab)."
  (or (eq ch ?\s) (eq ch ?\t)))

(defsubst djot--ws-char-p (ch)
  "Return non-nil if CH is ASCII whitespace."
  (and (<= ch ?\s)
       (or (eq ch ?\s) (eq ch ?\n) (eq ch ?\t) (eq ch ?\r))))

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

(defsubst djot--escaped-p (str beg pos)
  "Return non-nil if an odd run of backslashes precedes POS in STR from BEG."
  (when (and (> pos beg) (eq (aref str (1- pos)) ?\\))
    (let ((i (1- pos)))
      (while (and (> i beg) (eq (aref str (1- i)) ?\\))
        (setq i (1- i)))
      (not (zerop (logand (- pos i) 1))))))

(defsubst djot--trim-content-end (str start end)
  "Trim horizontal whitespace in STR[START..END), keeping an escaped space.
Headings, definition terms and table cells use the same trailing-space rule."
  (let ((stop (djot--trim-end-hspace str start end)))
    (if (and (< stop end) (djot--escaped-p str start stop)
             (eq (aref str stop) ?\s))
        (1+ stop)
      stop)))

(defsubst djot--text-chars (text)
  "Return indexable characters of TEXT without evicting the source position.
Use this for assembled text while still scanning a large multibyte source."
  (if (= (length text) (string-bytes text)) text (vconcat text)))

(defsubst djot--chars-slice (chars start end &optional whole)
  "Return CHARS from START up to END, reusing the WHOLE string if possible."
  (if (and whole (zerop start) (= end (length chars)))
      whole
    (let ((part (substring chars start end)))
      ;; A vector of raw eight-bit characters alone would become unibyte.
      (if (vectorp part) (concat (make-string 0 0 t) part) part))))

(defun djot--join-lines (text &optional fold)
  "Remove CR and LF in a link target TEXT.
With FOLD, replace LF and adjacent horizontal spaces in a quoted
attribute with one space.  Preserve other spaces and literal CR."
  (let ((chars (djot--text-chars text)) (end (length text))
        (start 0) (i 0) parts)
    (when (or fold (vectorp chars) (string-match-p "[\r\n]" text))
      (while (< i end)
        (let ((ch (aref chars i)))
          (if (or (= ch ?\n) (and (not fold) (= ch ?\r)))
              (let ((stop (if fold (djot--trim-end-hspace chars start i) i)))
                (push (djot--chars-slice chars start stop) parts)
                (setq i (1+ i))
                (when fold
                  (push " " parts)
                  (while (and (< i end) (memq (aref chars i) '(?\s ?\t ?\n)))
                    (setq i (1+ i))))
                (setq start i))
            (setq i (1+ i))))))
    (if (not parts) text
      (push (djot--chars-slice chars start end) parts)
      (apply #'concat (nreverse parts)))))

;;;; Reference labels and heading IDs

(defsubst djot--ref-fold-p (text)
  "Check TEXT for double spaces, a tab, CR or LF."
  (or (string-search "  " text) (string-search "\n" text)
      (string-search "\t" text) (string-search "\r" text)))

(defun djot--normalize-ref (str &optional beg end raw)
  "Trim and collapse ASCII whitespace in STR or its range BEG..END.
RAW is an existing copy to reuse when unchanged.  For a character vector
STR, supply its complete string as RAW and omit both bounds.
Scan a definition in place.  Indexing a multibyte copy would evict
the source string from Emacs's character-to-byte position cache."
  (let* ((start (or beg 0))
         (limit (or end (length str)))
         (scan (or beg end (vectorp str) (djot--ref-fold-p str)))
         key parts)
    (when (or scan (string-search " " str))
      (while (and (< start limit) (djot--ws-char-p (aref str (1- limit))))
        (setq limit (1- limit)))
      (while (and (< start limit) (djot--ws-char-p (aref str start)))
        (setq start (1+ start))))
    (when (and raw beg (= start beg) (= limit end)) (setq key raw))
    ;; Short slices are cheaper to scan directly.  For a long one,
    ;; try the result string once and keep it if no folding is needed.
    (when (and (or beg end) (>= (- limit start) 12))
      (unless key
        (setq key (if (and (zerop start) (= limit (length str)))
                      str
                    (substring str start limit))))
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
                (push (djot--chars-slice str start stop) parts)
                (push " " parts)
                (setq start i)))))))
    (cond
     (parts (push (djot--chars-slice str start limit) parts)
            (apply #'concat (nreverse parts)))
     (key key)
     (t (djot--chars-slice str start limit (or raw str))))))

(defconst djot--id-separator-table
  (let ((table (copy-sequence djot--word-space-table)))
    (mapc (lambda (ch) (aset table ch t)) "][~!@#$%^&*(){}`,.<>\\|=+/?")
    table)
  "Punctuation and whitespace collapsed by djot.js in generated IDs.")

(defsubst djot--id-sep-p (ch)
  "Return non-nil if CH separates words in a generated ID."
  (aref djot--id-separator-table ch))

(defun djot--slug-base (text)
  "Collapse separator spans in plain heading TEXT into a base slug."
  (let* ((len (length text))
         (s 0)
         (e len))
    (while (and (< s len) (djot--id-sep-p (aref text s)))
      (setq s (1+ s)))
    (while (and (> e s) (djot--id-sep-p (aref text (1- e))))
      (setq e (1- e)))
    (if (>= s e)
        ""
      (let ((i s) (parts nil) (start s))
        (while (< i e)
          (if (djot--id-sep-p (aref text i))
              (progn
                (push (substring text start i) parts)
                (push "-" parts)
                (setq i (1+ i))
                (while (and (< i e) (djot--id-sep-p (aref text i)))
                  (setq i (1+ i)))
                (setq start i))
            (setq i (1+ i))))
        (if (null parts)
            (if (and (eq s 0) (eq e len)) text (substring text s e))
          (push (substring text start e) parts)
          (apply #'concat (nreverse parts)))))))

(defun djot--slugify (text used-ids)
  "Generate a unique Djot heading ID from plain TEXT, recording in USED-IDS."
  (let* ((collapsed (djot--slug-base text))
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
    candidate))

;;;; Attribute groups

;; Accumulate unique keys in reverse order.  Small sets need only an
;; alist.  At eight keys, add a hash index and keep both in [alist index].
;; Repeated classes use a reversed list of strings until finalization.

(cl-defstruct (djot--attrs (:type vector) (:constructor nil) (:copier nil))
  "Indexed attribute accumulator [PAIRS INDEX]."
  pairs index)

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

(cl-defstruct (djot--attr-src
               (:type vector) (:copier nil)
               (:constructor djot--make-attr-src (bs next-pos line-end depth)))
  "Cursor for a multiline block attribute in Pass 1 state BS.
NEXT-POS and LINE-END are absolute offsets in the original string.
DEPTH counts the matching container prefix, including the root.
CONTEXT summarizes that prefix on the first continuation.
PATH holds the continuation keys while tracking failed lookahead."
  bs next-pos line-end depth context path)

(defun djot--quoted-attr (str start end source)
  "Read a quoted value in STR from START after the opening quote to END.
Continue on indented lines of SOURCE if present.  Return (VALUE . POS)
with POS after the closing quote in the final line, or nil on failure."
  (let ((i start) pieces value fold)
    (while (and i (not value))
      (while (and (< i end) (not (memq (aref str i) '(?\" ?\\ ?\n))))
        (setq i (1+ i)))
      (cond
       ((or (= i end) (and (= (1+ i) end) (= (aref str i) ?\\)))
        ;; A final backslash escapes the implicit newline between lines.
        (push (substring str start i) pieces)
        (when (= i end) (push "\n" pieces) (setq fold t))
        (setq i (djot--next-attr-line source 'quoted)
              start i end (and i (djot--attr-src-line-end source))))
       ((= (aref str i) ?\n) (setq fold t i (1+ i)))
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
      (cons (if fold (djot--join-lines value t) value) (1+ i)))))

(defconst djot--attr-ident-table
  (djot--make-char-table '((?a . ?z) (?A . ?Z) (?0 . ?9)) '(?- ?_ ?:))
  "Lookup char-table for Djot attribute keys, classes and bare values.")

(defconst djot--attr-id-table
  (let ((table (copy-sequence djot--attr-ident-table)))
    (set-char-table-range table (cons #x80 (max-char)) t)
    (dolist (range djot--unicode-spaces)
      (set-char-table-range table range nil))
    table)
  "Characters allowed in a `#id' but not necessarily a class or key.")

(defsubst djot--attr-ident-char-p (ch)
  "Return non-nil if CH is valid in a Djot attribute identifier or bare value."
  (aref djot--attr-ident-table ch))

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
            attrs comment scanned done)
        (while (and i (not done))
          (while (and (< i len) (djot--ws-char-p (aref str i)))
            (setq i (1+ i)))
          (cond
           ((= i len)
            (setq i (djot--next-attr-line source comment)
                  len (and i (djot--attr-src-line-end source))))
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
               ;; Key, `=' and value start stay on one line; quoted values may
               ;; continue onto later lines via SOURCE.
               ((and (< (1+ stop) len) (= (aref str stop) ?=)
                     (= (aref str (1+ stop)) ?\"))
                (let ((quoted (djot--quoted-attr str (+ stop 2) len source)))
                  (when replay
                    (setq scanned (max (or scanned 0) (or (cdr quoted) len))))
                  (when quoted
                    (setq key (substring str start stop)
                          value (car quoted)
                          i (cdr quoted))
                    (when source
                      (setq len (djot--attr-src-line-end source))))))
               ((and (< (1+ stop) len) (= (aref str stop) ?=))
                (setq i (djot--attr-ident-end str (1+ stop) len))
                (when (> i (1+ stop))
                  (setq key (substring str start stop)
                        value (substring str (1+ stop) i)))))
              (if (and value
                       (or (= i len)
                           (djot--ws-char-p (aref str i))
                           (= (aref str i) ?\})
                           (= (aref str i) ?%)))
                  (setq attrs (djot--attrs-add attrs key value))
                (setq i nil))))))
        (if done
            (cons (djot--attrs-alist attrs) i)
          (when scanned
            (setcdr replay (max (cdr replay) scanned)))
          nil)))))

(defsubst djot--inline-attr-start-p (str pos end)
  "Can STR at POS start an inline attribute group before END?
Reserve `{_' and `{-' for explicit delimiters, even after a valid group."
  (and (< (1+ pos) end) (eq (aref str pos) ?\{)
       (not (memq (aref str (1+ pos)) '(?_ ?-)))))

(defun djot--more-attrs (str first end)
  "Extend FIRST with adjacent inline attributes in STR up to END."
  (let ((groups (list (car first)))
        (pos (cdr first))
        next)
    (while (and (djot--inline-attr-start-p str pos end)
                (setq next (djot--parse-attrs-at str pos end)))
      (push (car next) groups)
      (setq pos (cdr next)))
    (cons (djot--finish-attrs groups) pos)))

(defsubst djot--parse-consecutive-attrs (str pos end &optional replay)
  "Parse adjacent inline attribute groups at POS in STR up to END.
Pass REPLAY to the first attempt.  A later invalid group is tried
separately after the valid prefix has been consumed."
  (when-let* ((_ (djot--inline-attr-start-p str pos end))
              (first (djot--parse-attrs-at str pos end nil replay)))
    (if (and (< (cdr first) end) (= (aref str (cdr first)) ?\{))
        (djot--more-attrs str first end)
      first)))

(defun djot--index-inline-attrs (str pos end pairs replay)
  "Try the groups at POS in STR up to END, storing a success in PAIRS.
REPLAY is the half-open region (START . LIMIT) of an earlier candidate.
During recovery the scanner still sees ordinary inline syntax but
cannot begin another attribute inside the failed comment or value."
  (when (>= pos (cdr replay))
    (setcar replay pos)
    (when-let* ((group (djot--parse-consecutive-attrs str pos end replay)))
      (puthash pos group pairs))))

(defsubst djot--inline-attrs (str pos end pairs)
  "Read adjacent attributes at POS in STR before END.
PAIRS is the index, nil to parse directly, or `none' if no brace can close."
  (when (and (< pos end) (= (aref str pos) ?\{) (not (eq pairs 'none)))
    (if pairs
        (let ((entry (gethash pos pairs)))
          (and (consp entry) (<= (cdr entry) end) entry))
      (djot--parse-consecutive-attrs str pos end))))

;;;; Line boundaries and block markers

(defsubst djot--line-end (src beg nl)
  "Return the end of the line at BEG in SRC, excluding LF or CRLF.
NL is the position of the next LF, or nil at the end of SRC."
  (cond ((null nl) (length src))
        ((and (> nl beg) (eq (aref src (1- nl)) ?\r)) (1- nl))
        (t nl)))

(defsubst djot--run-end (str pos end ch)
  "Skip consecutive copies of CH in STR[POS..END)."
  (while (and (< pos end) (eq (aref str pos) ch))
    (setq pos (1+ pos)))
  pos)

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

(defun djot--heading-bounds (str start end)
  "Match a Djot heading in STR[START..END) without allocating text.
Return (LEVEL TEXT-BEG . END) or nil.  Keep any trailing whitespace."
  (let* ((beg (djot--scan-hspace str start end))
         (stop (djot--run-end str beg end ?#)))
    (when (and (> stop beg) (or (= stop end) (djot--hspace-p (aref str stop))))
      (cons (- stop beg) (cons (djot--scan-hspace str stop end) end)))))

(defsubst djot--fence-end (line beg end ch)
  "Return the end of a fence of at least three CH in LINE[BEG..END)."
  (when (<= (+ beg 3) end)
    (let ((stop (djot--run-end line beg end ch)))
      (and (>= (- stop beg) 3) stop))))

(defun djot--code-fence-match (line &optional start end)
  "Match a Djot code fence opener on LINE[START..END).
Return (CHAR COUNT INFO-STR INDENT) or nil."
  (let* ((base (or start 0))
         (len (or end (length line)))
         (beg (djot--scan-hspace line base len)))
    (when-let* ((_ (< beg len))
                (ch (aref line beg))
                (_ (memq ch '(?` ?~)))
                (after (djot--fence-end line beg len ch)))
      ;; The optional info token may contain neither spaces nor backticks.
      (let* ((from (djot--scan-hspace line after len))
             (to (djot--trim-end-hspace line from len))
             (i from))
        (while (and (< i to) (not (memq (aref line i) '(?\s ?\t ?`))))
          (setq i (1+ i)))
        (when (= i to)
          (list ch (- after beg) (if (= from to) "" (substring line from to))
                (- beg base)))))))

(defsubst djot--code-fence-close-p (line ch cnt &optional start end)
  "Return non-nil if LINE[START..END) closes a fence of >= CNT copies of CH."
  (let* ((len (or end (length line)))
         (beg (djot--scan-hspace line (or start 0) len))
         (stop (djot--run-end line beg len ch)))
    (and (>= (- stop beg) cnt) (= (djot--scan-hspace line stop len) len))))

(defun djot--div-fence-match (line &optional start end)
  "Match a Djot fenced div opener on LINE[START..END).
Return (COUNT CLASS INDENT) or nil."
  (let* ((base (or start 0))
         (len (or end (length line)))
         (beg (djot--scan-hspace line base len)))
    (when-let* ((after (djot--fence-end line beg len ?:)))
      (let* ((from (djot--scan-hspace line after len))
             (to (djot--attr-ident-end line from len)))
        (when (= (djot--scan-hspace line to len) len)
          (list (- after beg) (if (= from to) "" (substring line from to))
                (- beg base)))))))

(defsubst djot--div-closer-colons (str pos end)
  "Return the width of a closing div fence at nonblank POS in STR before END."
  (when-let* ((_ (< pos end))
              (_ (eq (aref str pos) ?:))
              (after (djot--fence-end str pos end ?:))
              (_ (= (djot--scan-hspace str after end) end)))
    (- after pos)))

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

;;;; List markers

(defconst djot--roman-val-table
  (let ((ct (make-char-table 'djot--char-table nil)))
    (dolist (pair '((?i . 1) (?I . 1) (?v . 5) (?V . 5) (?x . 10) (?X . 10)
                    (?l . 50) (?L . 50) (?c . 100) (?C . 100)
                    (?d . 500) (?D . 500) (?m . 1000) (?M . 1000)))
      (aset ct (car pair) (cdr pair)))
    ct)
  "Lookup char-table mapping Roman numeral characters to integer values.")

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

(defsubst djot--list-plausible-p (line fpos &optional item end)
  "Can LINE[FPOS..END) start a list item at its first nonblank position FPOS?
In a single-line ITEM, keep possible numbers on the block path so
that escaped spaces at EOF retain their original trimming rule."
  (when-let* ((cls (aref djot--list-fc-table (aref line fpos))))
    (let ((next (and (< (1+ fpos) (or end (length line)))
                     (aref line (1+ fpos)))))
      (cond
       ((eq cls 'bullet) (or (null next) (djot--hspace-p next)))
       ((or (eq cls 'paren) (memq next '(?. ?\)))) t)
       ;; Reject words like "List" before scanning an ordered token.
       ((memq cls '(lower-roman upper-roman decimal))
        (or item (and next (eq (aref djot--list-fc-table next) cls))))))))

(defsubst djot--ordered-token-end (line beg end style)
  "Return the end of an ordered marker token in LINE[BEG..END) for STYLE."
  (pcase style
    ((or 'lower-alpha 'upper-alpha) (1+ beg))
    ((or 'decimal 'lower-roman 'upper-roman)
     (let ((i (1+ beg)))
       (while (and (< i end)
                   (eq (aref djot--list-fc-table (aref line i)) style))
         (setq i (1+ i)))
       i))))

(defsubst djot--ordered-marker-match (line pos indent pred-only end)
  "Read an ordered list marker at POS in LINE up to END with INDENT.
Return t for a PRED-ONLY match, otherwise the list-marker vector."
  (let* ((paren (eq (aref line pos) ?\())
         (beg (if paren (1+ pos) pos)))
    (when-let* ((_ (< beg end))
                (first (aref line beg))
                (style (aref djot--list-fc-table first))
                (stop (djot--ordered-token-end line beg end style))
                (_ (< stop end))
                (ch (aref line stop))
                (marker (cond (paren (and (eq ch ?\)) "()"))
                              ((eq ch ?.) ".")
                              ((eq ch ?\)) ")")))
                (_ (or (= (1+ stop) end)
                       (djot--hspace-p (aref line (1+ stop))))))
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
                  (min end (+ stop 2)) nil token))))))

(defsubst djot--task-state (line pos end)
  "Return the task state of the optional checkbox after LINE's bullet at POS.
END is the exclusive line boundary.  Require one literal space before `['."
  (when (and (<= (+ pos 5) end)
             (eq (aref line (1+ pos)) ?\s)
             (eq (aref line (+ pos 2)) ?\[)
             (eq (aref line (+ pos 4)) ?\])
             (or (= (+ pos 5) end) (djot--hspace-p (aref line (+ pos 5)))))
    (pcase (aref line (+ pos 3))
      (?\s 'unchecked)
      ((or ?x ?X) 'checked))))

(defun djot--list-marker-match (line &optional pred-only offset end)
  "Match a Djot list item marker on LINE[OFFSET..END).
When PRED-ONLY is non-nil, return t on match without allocating a tuple.
Otherwise return an 8-slot list-marker vector."
  (let* ((base (or offset 0))
         (len (or end (length line)))
         (pos (djot--scan-hspace line base len))
         (indent (- pos base)))
    (when (< pos len)
      (let ((fc (aref line pos)))
        (if (not (memq fc '(?- ?* ?+ ?:)))
            (djot--ordered-marker-match line pos indent pred-only len)
          (when (or (= (1+ pos) len) (djot--hspace-p (aref line (1+ pos))))
            (cond
             (pred-only t)
             ((eq fc ?:)
              (vector 'definition ":" nil nil indent (min len (+ pos 2))
                      nil nil))
             (t
              (let ((marker (pcase fc (?- "-") (?* "*") (?+ "+")))
                    (task (djot--task-state line pos len)))
                (vector (if task 'task 'bullet) marker nil nil indent
                        (min len (+ pos (if task 6 2))) task nil))))))))))

(defsubst djot--list-marker-at (src fpos col pred-only line-end)
  "Match a list marker in SRC[COL..LINE-END) with first nonblank at FPOS.
Exclude thematic breaks (`- - -', `* * *'), which take precedence over lists.
Pass PRED-ONLY through to `djot--list-marker-match'."
  (and (< fpos line-end)
       (djot--list-plausible-p src fpos nil line-end)
       (not (and (memq (aref src fpos) '(?- ?*))
                 (djot--thematic-break-p src fpos line-end)))
       (djot--list-marker-match src pred-only col line-end)))

;;;; Pipe tables and verbatim spans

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
      ;; Count the full run in STR so a slice boundary LIM cannot split one.
      (setq i (djot--run-end str (1+ hit) full-len ?`))
      (when (and (eq (- i hit) count) (<= i len))
        (setq found hit)))
    found))

(defun djot--table-code-end (line hit end &optional literal)
  "Skip a verbatim span at HIT in LINE before END.
If unclosed, return nil or skip just the backtick run when LITERAL."
  (let* ((i (djot--run-end line (1+ hit) end ?`))
         (width (- i hit))
         (close (djot--find-matching-backticks line i width end)))
    (if close (+ close width) (and literal i))))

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

(defsubst djot--slice-table-cell (s seg lim)
  "Extract trimmed table cell slice S[SEG..LIM), preserving trailing `\\ '."
  (let* ((start (djot--scan-hspace s seg lim))
         (end (djot--trim-content-end s start lim)))
    (cond
     ((>= start end) "")
     ((and (= start 0) (= end (length s))) s)
     (t (substring s start end)))))

(cl-defstruct (djot--sseg (:type vector) (:copier nil)
                          (:constructor djot--make-sseg (lbeg lend rbeg)))
  "Logical-to-raw slice-map segment [LBEG LEND RBEG]."
  lbeg lend rbeg)

(defun djot--table-cell-with-map (line segs base)
  "Join trimmed, nonempty SEGS in LINE and map them to offsets from BASE.
SEGS are in reverse order and include at least one escaped pipe."
  (let ((pos 0) parts mapped)
    (dolist (seg (nreverse segs))
      (let* ((beg (car seg))
             (end (cdr seg))
             (next (+ pos (- end beg))))
        (push (substring line beg end) parts)
        (push (djot--make-sseg pos next (+ base beg)) mapped)
        (setq pos next)))
    (cons (apply #'concat (nreverse parts))
          (if (cdr mapped) (vconcat (nreverse mapped))
            (djot--sseg-rbeg (car mapped))))))

(defun djot--split-table-cell-mapped (line seg hit parts base)
  "Build one `(TEXT . SMAP)' table cell from LINE[SEG..HIT) using PARTS/BASE."
  (if parts
      (progn
        (when (> hit seg) (push (cons seg hit) parts))
        (djot--table-cell-with-map line parts base))
    (let* ((s (djot--scan-hspace line seg hit))
           (e (djot--trim-content-end line s hit)))
      (if (< s e)
          (cons (substring line s e) (+ base s))
        (cons "" nil)))))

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
          (setq i (1+ hit))
          ;; Escaped pipes are nonblank.  Only the first and last
          ;; fragments need trimming, before joining a multibyte copy.
          (when parts (setq hit (djot--trim-content-end line seg hit)))
          (cond
           (with-maps
            (push (djot--split-table-cell-mapped line seg hit parts base)
                  cells)
            (setq parts nil))
           (parts
            (when (> hit seg) (push (substring line seg hit) parts))
            (push (apply #'concat (nreverse parts)) cells)
            (setq parts nil))
           (t (push (djot--slice-table-cell line seg hit) cells)))
          (setq seg i))
         ((= ch ?`)
          (setq i (djot--table-code-end line hit end)))
         ;; A backslash quotes the next character.  Only a quoted pipe
         ;; needs to be unescaped here, before parsing the cell inlines.
         ((= (1+ hit) end) (setq i nil))
         ((= (aref line (1+ hit)) ?|)
          (unless parts (setq seg (djot--scan-hspace line seg hit)))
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
  (let ((end (1- (djot--trim-end-hspace line start (or limit (length line))))))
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
         (first (or first (djot--scan-hspace line 0 lim)))
         (start (1+ first)))
    (when-let* ((_ (and (< first lim) (eq (aref line first) ?|)))
                (end (djot--table-final-pipe line start lim)))
      (if-let* ((_ (memq (aref line start) '(?- ?:)))
                (sep (djot--table-separator-alignments line start end)))
          (cons 'sep sep)
        (when-let* ((cells (djot--split-table-cells
                            line start end with-maps base)))
          (cons 'row cells))))))

;;;; Link and footnote definitions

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

(defsubst djot--definition-close (line beg end)
  "Return the closing bracket of a nonempty label in LINE[BEG..END).
Require a colon followed by horizontal whitespace or the line boundary."
  (when-let* ((close (djot--find-unescaped-rbracket line beg end))
              (_ (> close beg))
              (_ (< (1+ close) end))
              (_ (eq (aref line (1+ close)) ?:))
              (_ (or (= (+ close 2) end)
                     (djot--hspace-p (aref line (+ close 2))))))
    close))

(defsubst djot--link-url-end (line start end)
  "Find the end of a single URL token in LINE[START..END).
Allow trailing horizontal whitespace but no second token."
  (let ((i start))
    (while (and (< i end) (not (djot--hspace-p (aref line i))))
      (setq i (1+ i)))
    (and (= (djot--scan-hspace line i end) end) i)))

(defun djot--link-def-match (line &optional start end)
  "Match a Djot link reference definition `[label]: url' in LINE[START..END).
Return (LABEL . URL) or nil."
  (let* ((len (or end (length line)))
         (i (djot--scan-hspace line (or start 0) len))
         (beg (1+ i)))
    (when-let* ((_ (< (+ i 2) len))
                (_ (eq (aref line i) ?\[))
                (_ (not (eq (aref line beg) ?^)))
                (close (djot--definition-close line beg len))
                (from (djot--scan-hspace line (+ close 2) len))
                (to (djot--link-url-end line from len)))
      (cons (djot--normalize-ref line beg close)
            (if (= from to) "" (substring line from to))))))

(defun djot--link-continuation-end (src col fpos end indent)
  "Return end of URL continuation in SRC[COL..END) if indented past INDENT.
FPOS is the first nonblank offset."
  (and (< fpos end) (> (- fpos col) indent)
       (djot--link-url-end src fpos end)))

(defun djot--footnote-def-match (line &optional start end)
  "Match a footnote definition in LINE[START..END).
Return (LABEL . BODY-START) without copying the body, or nil."
  (let* ((len (or end (length line)))
         (i (djot--scan-hspace line (or start 0) len))
         (beg (+ i 2)))
    (when-let* ((_ (< (+ i 3) len))
                (_ (eq (aref line i) ?\[))
                (_ (eq (aref line (1+ i)) ?^))
                (close (djot--definition-close line beg len)))
      (cons (djot--normalize-ref line beg close)
            (djot--scan-hspace line (+ close 2) len)))))

;;;; Block IR and Pass 1 state

(cl-defstruct (djot--ctx (:type vector) (:copier nil)
                         (:constructor djot--make-ctx))
  "Document-wide parse context shared between Pass 1 and Pass 2."
  links footnotes used-ids src no-final-lf observer)

(cl-defstruct (djot--ir (:type vector) (:copier nil)
                        (:constructor djot--make-ir))
  "Flat block IR node with exact 0-based offsets in the source string.
META holds kind-specific payload: `djot--list-meta', `djot--heading-meta',
`djot--code-meta', `djot--para-meta', `djot--text-meta', `djot--table-meta',
`djot--def-item', div class string, list-item task state, label string,
or raw slices for `orphan-caption'."
  kind beg end body-beg close-beg attrs end-idx meta attr-beg attr-spans)

(cl-defstruct (djot--list-meta (:type vector) (:copier nil)
                               (:constructor djot--make-list-meta))
  "Mutable metadata for an `open-list' IR node, finalized during Pass 1."
  kind marker style start tight disambig-char)

(cl-defstruct (djot--heading-meta (:type vector) (:copier nil)
                                  (:constructor djot--make-heading-meta))
  "Metadata for a `heading' IR node."
  level slices id explicit-id nested-p text)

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
                             (level nested-p)))
  "Active heading leaf state stored in `djot--leaf-extra'."
  level nested-p)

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
  "Active leaf block accumulator at the tip of the Pass 1 stack.
EXTRA holds `djot--code-leaf', `djot--heading-leaf', `djot--link-def-leaf',
reversed raw table rows for `table', or the target table IR for `caption'."
  kind beg end body-beg attrs slices extra single-item-p attr-beg attr-spans)

(cl-defstruct (djot--bstate (:type vector) (:copier nil)
                            (:constructor djot--make-bstate))
  "Mutable Pass 1 block-scanner state."
  src len cstack cdepth leaf free-leaf next-pos headings used-ids
  same-line-frames note-depth multibyte-p no-lf observer attr-misses)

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

;;;; Pass 1: IR output and container stack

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
  (when (or (null (djot--cframe-last-end cf))
            (> end (djot--cframe-last-end cf)))
    (setf (djot--cframe-last-end cf) end)))

(defsubst djot--cframe-eff-col (cf col)
  "Return the effective indentation baseline for CF at COL.
Same-line list items and footnotes consume their minimum indent."
  (if-let* ((start (djot--cframe-same-line-col cf)))
      (+ start (djot--cframe-min-indent cf))
    col))

;;;; Pass 1: Multiline block attributes

(defun djot--attr-context (stack depth)
  "Summarize STACK up to DEPTH as (MIN-DIV . PREFIX) for attribute lines.
MIN-DIV is the narrowest visible div fence, or nil if none can close.
PREFIX lists quote markers and required indentation in source order.
A list without a matching item consumes no prefix.  Only a quote or a
footnote definition hides enclosing divs."
  (let (prefix min-div barrier)
    (while (> depth 1)
      (let* ((frame (aref stack (cl-decf depth)))
             (kind (djot--cframe-kind frame)))
        (pcase kind
          ('div
           (unless barrier
             (let ((w (djot--cframe-extra frame)))
               (setq min-div (if min-div (min min-div w) w)))))
          ('blockquote (push kind prefix) (setq barrier t))
          ((or 'list-item 'footnote-def)
           (when (eq kind 'footnote-def) (setq barrier t))
           ;; Consecutive indents consume the same run of spaces and tabs.
           (let ((need (djot--cframe-min-indent frame)))
             (if (integerp (car prefix))
                 (cl-incf (car prefix) need)
               (push need prefix)))))))
    (cons min-div prefix)))

(defun djot--match-prefix-on-line (src col end prefix)
  "Match physical PREFIX on SRC[COL..END), returning the body offset or nil."
  (while (and col prefix)
    (let ((step (pop prefix)))
      (setq col
            (if (eq step 'blockquote)
                (djot--quote-content-start src col end)
              (let ((stop (+ col step)))
                (and (< stop end)
                     (= (djot--scan-hspace src col stop) stop) stop))))))
  col)

(defun djot--next-attr-line (source state)
  "Advance SOURCE and return the next content offset or nil.
STATE is nil between attributes, t in a comment, or `quoted' in a value."
  (when-let* ((_ source)
              (bs (djot--attr-src-bs source))
              (src (djot--bstate-src bs))
              (pos (djot--attr-src-next-pos source))
              (_ (< pos (length src))))
    (let* ((nl (string-search "\n" src pos))
           (end (djot--line-end src pos nl))
           (context (or (djot--attr-src-context source)
                        (setf (djot--attr-src-context source)
                              (djot--attr-context
                               (djot--bstate-cstack bs)
                               (djot--attr-src-depth source)))))
           (min-div (car context)))
      (when-let* ((col (djot--match-prefix-on-line src pos end (cdr context)))
                  (_ (and (< col end) (eq (aref src col) ?\s)))
                  (fpos (djot--scan-hspace src col end))
                  (_ (< fpos end)))
        (let* ((misses (djot--bstate-attr-misses bs))
               (key (and misses (cons col state)))
               (hit (and key (gethash key misses)))
               (width (and min-div (djot--div-closer-colons src fpos end))))
          ;; A narrower fence can only interrupt an unfinished group
          ;; sooner.  A wider fence may allow a previously blocked line.
          (unless (or (and width (<= min-div width))
                      (and hit (equal (cdr context) (cdr hit))
                           (or (not (car hit))
                               (and min-div (<= min-div (car hit))))))
            (when key (push key (djot--attr-src-path source)))
            (setf (djot--attr-src-next-pos source) (if nl (1+ nl) (length src))
                  (djot--attr-src-line-end source) end)
            ;; Quoted values can preserve indentation after a line join.
            col))))))

(defun djot--try-block-attrs-src (bs fpos line-end cdepth)
  "Read standalone attribute groups in BS from FPOS to LINE-END.
Allow indented continuations matching the first CDEPTH containers.
Return (ATTRS FINAL-NEXT-POS . FINAL-END) or nil."
  (let* ((src (djot--bstate-src bs))
         (next-pos (djot--bstate-next-pos bs))
         (source (when (< next-pos (length src))
                   (djot--make-attr-src bs next-pos line-end cdepth)))
         (pos fpos)
         groups group)
    (while (and (< pos line-end) (eq (aref src pos) ?\{)
                (setq group (djot--parse-attrs-at src pos line-end source)))
      (push (car group) groups)
      (setq pos (cdr group))
      (when source (setq line-end (djot--attr-src-line-end source))))
    ;; A malformed later group leaves its opening brace at POS.
    (if (and groups (= (djot--scan-hspace src pos line-end) line-end))
        (cons (djot--finish-attrs groups)
              (cons (if source (djot--attr-src-next-pos source) next-pos)
                    line-end))
      ;; Start tracking paths only after the first multiline failure.
      ;; Cache the state at each line boundary, never the entire range.
      ;; Earlier values cannot affect whether the suffix closes.
      (when (and source (> (djot--attr-src-next-pos source) next-pos))
        (let ((misses (or (djot--bstate-attr-misses bs)
                          (setf (djot--bstate-attr-misses bs)
                                (make-hash-table :test #'equal :size 8))))
              (context (djot--attr-src-context source)))
          (dolist (key (djot--attr-src-path source))
            (puthash key context misses)))))))

;;;; Source slices and offset maps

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
          (aset vec i (djot--make-sseg lpos lend rbeg))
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
           (hi (1- n)))
      (if end-p
          ;; First segment ending at or after POS.
          (if (<= n 8)
              (while (and (< lo hi) (< (djot--sseg-lend (aref smap lo)) pos))
                (setq lo (1+ lo)))
            (while (< lo hi)
              (let ((mid (ash (+ lo hi) -1)))
                (if (<= pos (djot--sseg-lend (aref smap mid)))
                    (setq hi mid)
                  (setq lo (1+ mid))))))
        ;; Last segment starting at or before POS.
        (if (<= n 8)
            (while (and (< lo hi)
                        (<= (djot--sseg-lbeg (aref smap (1+ lo))) pos))
              (setq lo (1+ lo)))
          (while (< lo hi)
            (let ((mid (ash (+ lo hi 1) -1)))
              (if (<= (djot--sseg-lbeg (aref smap mid)) pos)
                  (setq lo mid)
                (setq hi (1- mid)))))))
      (let* ((seg (aref smap lo))
             (lbeg (djot--sseg-lbeg seg))
             (lend (djot--sseg-lend seg))
             (rbeg (djot--sseg-rbeg seg)))
        (+ rbeg (max 0 (min (- pos lbeg) (- lend lbeg)))))))))

(defun djot--slice-map-end (smap text end)
  "Map exclusive END in TEXT through SMAP for editors, trimming whitespace."
  (while (and (> end 0) (djot--ws-char-p (aref text (1- end))))
    (setq end (1- end)))
  (and smap (> end 0) (1+ (djot--slice-map-pos smap (1- end)))))

;;;; Pass 1: Leaf and definition helpers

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

(defsubst djot--cframe-clear-pending-attrs (cf)
  "Discard any pending block attributes attached to CF."
  (setf (djot--cframe-pending-attrs cf) nil
        (djot--cframe-pending-attrs-beg cf) nil
        (djot--cframe-pending-attr-spans cf) nil))

(defun djot--cframe-flush-orphan-attrs (cf)
  "Emit discarded pending attributes on CF as `orphan-attr' IR nodes."
  (when-let* ((spans (djot--cframe-pending-attr-spans cf)))
    (let ((out (djot--cframe-out cf)))
      (dolist (span (nreverse spans))
        (djot--ir-push
         out (djot--make-ir :kind 'orphan-attr
                            :beg (cadr span) :end (cddr span)
                            :meta (car span)))))
    (djot--cframe-clear-pending-attrs cf)))

(defsubst djot--pass1-consume-attrs (cf)
  "Finalize and clear pending block attributes on CF.
Return nil when no attributes are pending, or (ATTRS ATTRS-BEG . ATTR-SPANS)."
  (when-let* ((groups (djot--cframe-pending-attrs cf)))
    (let ((abeg (djot--cframe-pending-attrs-beg cf))
          (spans (nreverse (djot--cframe-pending-attr-spans cf))))
      (djot--cframe-clear-pending-attrs cf)
      (cons (djot--finish-attrs groups) (cons abeg spans)))))

(defun djot--pass1-start-def-body (cf beg)
  "Emit `open-definition' for definition item CF starting at BEG."
  (let* ((dinfo (djot--cframe-extra cf))
         (ir (djot--make-ir :kind 'open-definition
                            :beg nil :end beg :body-beg nil :meta dinfo)))
    (djot--ir-push (djot--cframe-out cf) ir)
    (setf (djot--def-item-state dinfo) 'body
          (djot--cframe-ir cf) ir)))

(defsubst djot--pass1-finish-empty-term (cf pos)
  "Emit an empty definition term at POS and open the definition body in CF."
  (djot--ir-push (djot--cframe-out cf)
                 (djot--make-ir :kind 'term :beg pos :end pos :meta nil))
  (djot--pass1-start-def-body cf pos))

(defsubst djot--pass1-in-term-p (cf)
  "Return non-nil if CF still expects its definition term."
  (when-let* ((_ (eq (djot--cframe-kind cf) 'list-item))
              (item (djot--cframe-extra cf)))
    (eq (djot--def-item-state item) 'term)))

(defsubst djot--pass1-note-def-beg (cf beg)
  "Record BEG as the start of CF's definition body if still unset."
  (when-let* ((_ (eq (djot--cframe-kind cf) 'list-item))
              (item (djot--cframe-extra cf))
              (_ (eq (djot--def-item-state item) 'body))
              (ir (djot--cframe-ir cf))
              (_ (null (djot--ir-beg ir))))
    (setf (djot--ir-beg ir) beg
          (djot--ir-body-beg ir) beg)))

(defsubst djot--leaf-append-slice (leaf beg end &optional coalesce)
  "Append slice (BEG . END) to reversed slices of LEAF.
When COALESCE is non-nil and the new slice starts right after the
previous slice's LF, extend the previous slice in place."
  (let ((sl (djot--leaf-slices leaf)))
    (if (and coalesce sl (eq beg (1+ (cdar sl))))
        (setcdr (car sl) end)
      (setf (djot--leaf-slices leaf) (cons (cons beg end) sl)))))

(defsubst djot--paragraph-last-end (src beg end partial &optional item)
  "Return trimmed end offset in SRC[BEG..END) for a paragraph's last line.
Trim trailing ASCII spaces, leaving tabs to the inline reader.
At a PARTIAL end, preserve escaped spaces, just one for a single-line ITEM."
  (let ((stop end))
    (while (and (> stop beg) (eq (aref src (1- stop)) ?\s))
      (setq stop (1- stop)))
    (if (and partial (< stop end) (djot--escaped-p src beg stop))
        (if item (1+ stop) end)
      stop)))

(defun djot--paragraph-slices-text (src slices partial single-item-p)
  "Extract paragraph text for SLICES in SRC without touching sliced strings.
PARTIAL and SINGLE-ITEM-P select the final-line trimming rule of
`djot--paragraph-last-end'."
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

(defsubst djot--strip-indent-offset (str beg end n)
  "Advance BEG past up to N horizontal whitespace chars in STR[BEG..END)."
  (let ((limit (min end (+ beg n))))
    (while (and (< beg limit) (djot--hspace-p (aref str beg)))
      (setq beg (1+ beg)))
    beg))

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

;;;; Pass 1: Closing a leaf

(defun djot--pass1-close-leaf (bs &optional closed-code-p close-beg close-end)
  "Finalize and emit the active leaf in BS, clearing its leaf slot.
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
          (setcdr tail (djot--trim-content-end src (car tail) (cdr tail)))))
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
                 :meta (djot--make-para-meta slices single-p pre)))))
        ('term
         (let ((pre (when mb (djot--slices-text src slices "\n"))))
           (djot--ir-push
            out (djot--make-ir :kind 'term :beg beg :end end :attr-beg beg
                               :meta (djot--make-text-meta slices pre)))
           (djot--pass1-start-def-body cf end)))
        ('heading
         (let* ((hl (djot--leaf-extra leaf))
                (level (djot--heading-leaf-level hl))
                (nested-p (djot--heading-leaf-nested-p hl))
                ;; Slice heading text monotonically without touching it here;
                ;; footnote stripping runs in `djot--resolve-pass1-headings'.
                (htext (djot--slices-text src slices "\n"))
                (explicit-id (cdr (assoc "id" attrs)))
                (hmeta (djot--make-heading-meta
                        :level level :slices slices :text htext
                        :explicit-id explicit-id :nested-p nested-p))
                (ir (djot--make-ir :kind 'heading :beg beg :end end
                                   :body-beg (djot--leaf-body-beg leaf)
                                   :attrs attrs :attr-beg abeg
                                   :attr-spans aspans :meta hmeta)))
           (djot--ir-push out ir)
           ;; Resolve IDs and implicit links in document order for all
           ;; headings (including those inside containers and footnotes).
           (push ir (djot--bstate-headings bs))))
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
                               :attr-spans aspans :attrs attrs :meta cmeta))))
        ('table
         (let* ((rows (nreverse (djot--leaf-extra leaf)))
                (ir (djot--make-ir :kind 'table :beg beg :end end
                                   :attrs attrs :attr-beg abeg
                                   :attr-spans aspans
                                   :meta (djot--make-table-meta rows))))
           (djot--ir-push out ir)
           (setf (djot--cframe-prev-table cf) ir)))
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
                 (djot--ir-end tbl) end)))
        ('orphan-caption
         (djot--ir-push
          out (djot--make-ir :kind 'orphan-caption :beg beg :end end
                             :body-beg (djot--leaf-body-beg leaf)
                             :attrs attrs :attr-beg abeg :attr-spans aspans
                             :meta slices)))
        ('link-def
         (let* ((ld (djot--leaf-extra leaf))
                (label (djot--link-def-leaf-label ld))
                (root (aref (djot--bstate-cstack bs) 0))
                (links (djot--fn-scope-links (djot--cframe-extra root)))
                (url0 (djot--link-def-leaf-url0 ld))
                (url (if slices
                         (concat url0 (djot--slices-text src slices ""))
                       url0)))
           (djot--obs-def (djot--bstate-observer bs) links label src beg)
           (puthash label (cons url attrs) links)
           (djot--ir-push
            out (djot--make-ir :kind 'link-def :beg beg :end end
                               :body-beg (djot--leaf-body-beg leaf)
                               :attrs attrs :attr-beg abeg :attr-spans aspans
                               :meta label)))))
      ;; Until this point the leaf alone tracks its continuation lines.
      (djot--cframe-touch-end cf end)
      (setf (djot--leaf-attrs leaf) nil
            (djot--leaf-slices leaf) nil
            (djot--leaf-extra leaf) nil
            (djot--leaf-attr-spans leaf) nil
            (djot--bstate-free-leaf bs) leaf))))

;;;; Pass 1: Closing containers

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

(defsubst djot--pass1-emit-close (out ir close-kind end)
  "Emit a CLOSE-KIND IR node at END onto OUT and backpatch opening IR."
  (let ((cidx (djot--ir-push out (djot--make-ir :kind close-kind
                                                :beg end :end end))))
    (setf (djot--ir-end ir) end
          (djot--ir-end-idx ir) cidx)))

(defun djot--pass1-close-frame (bs &optional div-close-beg div-close-end)
  "Pop the innermost non-root frame in BS after its leaf has closed.
DIV-CLOSE-BEG and DIV-CLOSE-END record the closing fence for a div."
  (let* ((d (1- (djot--bstate-cdepth bs)))
         (cstack (djot--bstate-cstack bs))
         (cf (aref cstack d))
         (parent (aref cstack (1- d)))
         (kind (djot--cframe-kind cf))
         (out (djot--cframe-out cf))
         (end (or div-close-end (djot--cframe-last-end cf))))
    (djot--cframe-flush-orphan-attrs cf)
    (aset cstack d nil)
    (setf (djot--bstate-cdepth bs) d)
    (pcase kind
      ('div
       (let ((ir (djot--cframe-ir cf)))
         (djot--pass1-emit-close out ir 'close-div end)
         (setf (djot--ir-close-beg ir) div-close-beg)))
      ('blockquote
       (djot--pass1-emit-close out (djot--cframe-ir cf) 'close-blockquote end))
      ('list
       (djot--pass1-emit-close out (djot--cframe-ir cf) 'close-list end))
      ('list-item
       (let ((dinfo (djot--cframe-extra cf)))
         (if dinfo
             (progn
               (when (eq (djot--def-item-state dinfo) 'term)
                 (djot--pass1-finish-empty-term cf end))
               (let ((dir (djot--cframe-ir cf)))
                 (unless (djot--ir-beg dir)
                   (setf (djot--ir-beg dir) end
                         (djot--ir-body-beg dir) end))
                 (djot--pass1-emit-close out dir 'close-definition end)))
           (djot--pass1-emit-close out (djot--cframe-ir cf)
                                   'close-list-item end))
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
    (djot--cframe-touch-end parent end)))

(defun djot--pass1-unwind-to (bs target-depth)
  "Close active leaf and unwind BS's container stack down to TARGET-DEPTH."
  (djot--pass1-close-leaf bs)
  (while (> (djot--bstate-cdepth bs) target-depth)
    (djot--pass1-close-frame bs)))

(defsubst djot--pass1-clear-same-line (bs)
  "Clear same-line marker metadata in BS after finishing the current line."
  (when-let* ((frames (djot--bstate-same-line-frames bs)))
    (dolist (cf frames)
      (setf (djot--cframe-same-line-col cf) nil))
    (setf (djot--bstate-same-line-frames bs) nil)))

;;;; Pass 1: Opening containers and leaf blocks

(defsubst djot--pass1-start-block (cf fpos &optional caption)
  "Prepare CF for a confirmed block at FPOS and return its pending attributes.
A block in place of a definition term implies an empty term.  Only a
CAPTION can keep the previous table available for a later caption."
  (when (djot--pass1-in-term-p cf)
    (djot--pass1-finish-empty-term cf fpos))
  (unless caption (setf (djot--cframe-prev-table cf) nil))
  (djot--pass1-consume-attrs cf))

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

(defun djot--pass1-open-list (bs cf match fpos col line-end)
  "Open a `list' and first item in BS/CF for MATCH at FPOS (COL..LINE-END).
Return the new column offset after the item marker."
  (let* ((ap (djot--pass1-start-block cf fpos))
         (out (djot--cframe-out cf))
         ;; Same-line nested list uses the enclosing item/note stripped base.
         (eff-col (djot--cframe-eff-col cf col))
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
    (djot--cstack-push bs lcf)
    (djot--pass1-open-list-item bs lcf match fpos line-end eff-col)))

(defun djot--pass1-open-code (bs cf match fpos col line-end)
  "Open a fenced code leaf in BS/CF for MATCH at FPOS (COL..LINE-END)."
  (let* ((ap (djot--pass1-start-block cf fpos))
         (findent (- fpos (djot--cframe-eff-col cf col))))
    (setf (djot--bstate-leaf bs)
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
  (let* ((ap (djot--pass1-start-block cf fpos))
         (abeg (or (cadr ap) fpos))
         (sbase (djot--cframe-eff-col cf col))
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
    (djot--cstack-push bs nf)
    (setf (djot--bstate-note-depth bs) (1+ (djot--bstate-note-depth bs)))
    (push nf (djot--bstate-same-line-frames bs))
    body))

(defun djot--pass1-open-div (bs cf match fpos line-end)
  "Open a `div' container in BS/CF for fence MATCH at FPOS..LINE-END."
  (let* ((ap (djot--pass1-start-block cf fpos))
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
    (djot--cstack-push
     bs (djot--make-cframe :kind 'div :ir ir :out out
                           :last-end line-end :extra (car match)))))

(defun djot--pass1-open-blockquote (bs cf body fpos line-end)
  "Open a `blockquote' in BS/CF at FPOS..LINE-END with BODY start."
  (let* ((ap (djot--pass1-start-block cf fpos))
         (abeg (or (cadr ap) fpos))
         (out (djot--cframe-out cf))
         (ir (djot--make-ir :kind 'open-blockquote :beg fpos :attr-beg abeg
                            :attr-spans (cddr ap) :end line-end
                            :body-beg body :attrs (car ap))))
    (djot--ir-push out ir)
    (djot--pass1-note-def-beg cf abeg)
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
    (push (cons (if attrs 'attributes 'comment) (cons fpos final-end))
          (djot--cframe-pending-attr-spans cf))
    (push attrs (djot--cframe-pending-attrs cf))
    (djot--cframe-touch-end cf final-end)
    (setf (djot--bstate-next-pos bs) new-next)))

(defun djot--pass1-open-heading (bs cf match fpos line-end)
  "Open a heading leaf from MATCH at FPOS..LINE-END in BS/CF."
  (let* ((ap (djot--pass1-start-block cf fpos))
         (level (car match))
         (tb (cadr match))
         (te (cddr match))
         (nested-p (not (eq (djot--cframe-kind cf) 'doc))))
    (setf (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs 'heading fpos line-end tb (car ap)
           (when (< tb te) (list (cons tb te)))
           (djot--make-heading-leaf level nested-p)
           nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-link-def (bs cf match fpos col line-end)
  "Open a link-definition leaf in BS/CF from MATCH at FPOS (COL..LINE-END)."
  (let* ((ap (djot--pass1-start-block cf fpos))
         (sbase (djot--cframe-eff-col cf col)))
    (setf (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs 'link-def fpos line-end fpos (car ap) nil
           (djot--make-link-def-leaf (car match) (cdr match) (- fpos sbase))
           nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-caption (bs cf body-beg fpos line-end)
  "Open a caption (or orphan caption) in BS/CF at FPOS..LINE-END from BODY-BEG."
  (let* ((ap (djot--pass1-start-block cf fpos t))
         (tbl (djot--cframe-prev-table cf)))
    (setf (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs (if tbl 'caption 'orphan-caption)
           fpos line-end body-beg (car ap)
           (when (< body-beg line-end) (list (cons body-beg line-end)))
           tbl nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-thematic-break (cf fpos line-end)
  "Emit a thematic-break IR node at FPOS..LINE-END onto CF."
  (let* ((ap (djot--pass1-start-block cf fpos))
         (abeg (or (cadr ap) fpos)))
    (djot--pass1-note-def-beg cf abeg)
    (djot--ir-push
     (djot--cframe-out cf)
     (djot--make-ir :kind 'thematic-break
                    :beg fpos :attr-beg abeg
                    :attr-spans (cddr ap)
                    :end line-end :attrs (car ap)))
    (djot--cframe-touch-end cf line-end)))

(defsubst djot--pass1-table-row (bs src beg end)
  "Record bounds of a table row in BS, copying SRC[BEG..END) if multibyte."
  (cons (cons beg end)
        (when (djot--bstate-multibyte-p bs) (substring src beg end))))

(defun djot--pass1-open-table (bs cf src fpos line-end)
  "Open a pipe table leaf in BS/CF at SRC[FPOS..LINE-END)."
  (let ((ap (djot--pass1-start-block cf fpos))
        (entry (djot--pass1-table-row bs src fpos line-end)))
    (setf (djot--bstate-leaf bs)
          (djot--bstate-alloc-leaf
           bs 'table fpos line-end nil (car ap) nil
           (list entry) nil (cadr ap) (cddr ap)))))

(defsubst djot--pass1-open-text (bs cf src fpos line-end)
  "Open a paragraph or definition term in BS/CF at SRC[FPOS..LINE-END)."
  (let ((ap (djot--pass1-consume-attrs cf))
        (slices (list (cons fpos line-end))))
    (if (djot--pass1-in-term-p cf)
        (setf (djot--bstate-leaf bs)
              (djot--bstate-alloc-leaf bs 'term fpos line-end nil nil slices))
      (let ((single (and (eq (djot--cframe-kind cf) 'list-item)
                         (djot--cframe-same-line-col cf)
                         (not (djot--list-plausible-p src fpos t line-end)))))
        (setf (djot--cframe-prev-table cf) nil
              (djot--bstate-leaf bs)
              (djot--bstate-alloc-leaf bs 'paragraph fpos line-end nil
                                       (car ap) slices nil single
                                       (cadr ap) (cddr ap)))))))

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
    (dolist (range '((?0 . ?9) (?a . ?z) (?A . ?Z)))
      (cl-loop for c from (car range) to (cdr range) do (aset v c 'list)))
    v)
  "ASCII first-character dispatch table for Pass 1 block openers.")

(defun djot--pass1-open-blocks (bs col line-end)
  "Open containers and leaf blocks in BS from COL up to LINE-END.
Only list items, quotes and footnotes can open another block on this line."
  (let ((src (djot--bstate-src bs))
        (rule-stop -1)
        fpos)
    (while (and col
                (< (setq fpos (djot--scan-hspace src col line-end)) line-end))
      (let* ((cf (djot--cstack-top bs))
             (fc (aref src fpos))
             (tag (and (< fc 128) (aref djot--block-starter-table fc)))
             match opened next-col)
        (pcase tag
          ('code
           (when-let* ((fence (djot--code-fence-match src col line-end)))
             (djot--pass1-open-code bs cf fence fpos col line-end)
             (setq opened 'code)))
          ('attr
           (when-let* ((attrs (djot--try-block-attrs-src
                               bs fpos line-end (djot--bstate-cdepth bs))))
             (djot--pass1-open-attr bs cf attrs fpos)
             (setq opened 'attr)))
          ('heading
           (when-let* ((bounds (djot--heading-bounds src col line-end)))
             (djot--pass1-open-heading bs cf bounds fpos line-end)
             (setq opened 'heading)))
          ('bracket
           (cond
            ((setq match (djot--link-def-match src col line-end))
             (djot--pass1-open-link-def bs cf match fpos col line-end)
             (setq opened 'link-def))
            ((setq match (djot--footnote-def-match src col line-end))
             (setq next-col (djot--pass1-open-footnote
                             bs cf match fpos col line-end)
                   opened 'footnote-def))))
          ((or 'colon 'rule-or-list 'list)
           (cond
            ((and (eq tag 'colon)
                  (setq match (djot--div-fence-match src col line-end)))
             (djot--pass1-open-div bs cf match fpos line-end)
             (setq opened 'div))
            ;; A rejected suffix stays invalid through its first
            ;; disallowed character, even after stripping list markers.
            ((and (eq tag 'rule-or-list) (> fpos rule-stop)
                  (not (setq rule-stop
                             (djot--thematic-break-stop src fpos line-end))))
             (djot--pass1-open-thematic-break cf fpos line-end)
             (setq opened 'thematic-break))
            ((and (djot--list-plausible-p src fpos nil line-end)
                  (setq match (djot--list-marker-match src nil col line-end)))
             (setq next-col (djot--pass1-open-list
                             bs cf match fpos col line-end)
                   opened 'list))))
          ('caption
           (when-let* ((body (djot--caption-start src fpos line-end)))
             (djot--pass1-open-caption bs cf body fpos line-end)
             (setq opened 'caption)))
          ('quote
           (when-let* ((body (djot--quote-content-start src col line-end)))
             (djot--pass1-open-blockquote bs cf body fpos line-end)
             (setq next-col body opened 'quote)))
          ('table
           (when (djot--table-row-p src fpos line-end)
             (djot--pass1-open-table bs cf src fpos line-end)
             (setq opened 'table))))
        (unless (memq opened '(list attr))
          (setf (djot--cframe-ended-with-sublist cf) nil))
        (unless opened
          (djot--pass1-open-text bs cf src fpos line-end))
        (setq col next-col)))))

;;;; Pass 1: Continuations and line processing

(defun djot--pass1-handle-blank (bs)
  "Handle a blank line on the currently matched container stack in BS."
  (djot--pass1-close-leaf bs)
  (let ((top (djot--cstack-top bs)))
    (djot--cframe-flush-orphan-attrs top)
    ;; A blank line inside a definition item ends an empty term as well.
    (when (eq (djot--cframe-kind top) 'list-item)
      (when (djot--pass1-in-term-p top)
        (djot--pass1-finish-empty-term top (djot--cframe-last-end top)))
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

(defun djot--block-line-kind (bs pos end depth)
  "Return `paragraph' if BS can continue a leaf lazily at POS before END.
Test multiline attributes against the first DEPTH matching containers."
  (let* ((str (djot--bstate-src bs))
         (ch (aref str pos)))
    (unless (or (and (memq ch '(?` ?~)) (djot--code-fence-match str pos end))
                (and (memq ch '(?- ?*)) (djot--thematic-break-p str pos end))
                (and (= ch ?:) (djot--div-fence-match str pos end))
                (and (= ch ?|) (djot--table-row-p str pos end))
                (and (= ch ?\{) (djot--try-block-attrs-src bs pos end depth))
                (and (= ch ?\[)
                     (or (djot--link-def-match str pos end)
                         (djot--footnote-def-match str pos end)))
                (and (= ch ?^) (djot--caption-start str pos end))
                (and (= ch ?#) (djot--heading-bounds str pos end))
                (and (= ch ?>) (djot--quote-content-start str pos end))
                (and (djot--list-plausible-p str pos nil end)
                     (djot--list-marker-match str t pos end)))
      'paragraph)))

(defun djot--pass1-heading-slice (bs leaf src fpos end)
  "Return a continuation slice for heading LEAF in BS at SRC[FPOS..END)."
  (let ((match (and (eq (aref src fpos) ?#)
                    (djot--heading-bounds src fpos end))))
    (cond
     (match
      (when (= (car match) (djot--heading-leaf-level (djot--leaf-extra leaf)))
        (cdr match)))
     ((eq (djot--block-line-kind bs fpos end (djot--bstate-cdepth bs))
          'paragraph)
      (cons fpos end)))))

(defun djot--pass1-try-leaf-cont (bs col fpos line-end)
  "Try continuing the active leaf in BS at COL..LINE-END (text at FPOS).
Return non-nil if the line was consumed, otherwise close the leaf."
  (when-let* ((leaf (djot--bstate-leaf bs)))
    (let ((src (djot--bstate-src bs)))
      (if (pcase (djot--leaf-kind leaf)
            ((or 'paragraph 'caption 'orphan-caption 'term)
             (djot--leaf-append-slice leaf fpos line-end t)
             (setf (djot--leaf-single-item-p leaf) nil)
             t)
            ('heading
             (when-let* ((slice (djot--pass1-heading-slice
                                 bs leaf src fpos line-end)))
               ;; An empty continuation still belongs to this heading.
               (when (< (car slice) (cdr slice))
                 (push slice (djot--leaf-slices leaf)))
               t))
            ('table
             (when (and (eq (aref src fpos) ?|)
                        (djot--table-row-p src fpos line-end))
               (push (djot--pass1-table-row bs src fpos line-end)
                     (djot--leaf-extra leaf))))
            ('link-def
             (when-let* ((indent (djot--link-def-leaf-indent
                                  (djot--leaf-extra leaf)))
                         (stop (djot--link-continuation-end
                                src col fpos line-end indent)))
               (push (cons fpos stop) (djot--leaf-slices leaf)))))
          (setf (djot--leaf-end leaf) line-end)
        (djot--pass1-close-leaf bs)
        nil))))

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
        ;; In `c. d. e.' only the third item rules out Roman numerals.
        (when (> (length (djot--lm-inner lm)) 1)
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

(defun djot--pass1-try-list-sibling (bs lcf src col fpos line-end)
  "Try opening a sibling item on BS's top list frame LCF at SRC[COL..LINE-END).
FPOS is the first nonblank offset.  Return the new body column if a
sibling opened, or nil after closing LCF."
  (let ((lm (djot--list-marker-at src fpos col nil line-end)))
    (if (and lm (djot--pass1-list-compatible-p lcf lm))
        (progn
          (when (and (djot--cframe-blank-seen lcf)
                     (not (djot--cframe-ended-with-sublist lcf)))
            (setf (djot--list-meta-tight (djot--cframe-extra lcf)) nil))
          (setf (djot--cframe-blank-seen lcf) nil
                (djot--cframe-indent lcf) (djot--lm-indent lm))
          (djot--pass1-open-list-item bs lcf lm fpos line-end col))
      (djot--pass1-close-frame bs)
      nil)))

(defsubst djot--pass1-append-code (leaf col end)
  "Append COL..END to code LEAF, keeping indented lines separate."
  (let ((indent (djot--code-leaf-indent (djot--leaf-extra leaf))))
    (djot--leaf-append-slice leaf col end (zerop indent))
    (setf (djot--leaf-end leaf) end)))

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
         ((eq k 'div) (setq has-div t))
         ((eq k 'list) nil)
         ((eq k 'blockquote)
          (let ((next (djot--quote-content-start src col line-end)))
            (if next
                (progn
                  (djot--cframe-touch-end cf line-end)
                  (setq col next fpos nil has-div nil))
              (setq ok nil))))
         (t ;; list-item or footnote-def
          (unless fpos (setq fpos (djot--scan-hspace src col line-end)))
          (let ((need (djot--cframe-min-indent cf)))
            (cond
             ((eq fpos line-end)
              (setq col (min line-end (+ col need))))
             ((>= (- fpos col) need)
              (setq col (+ col need))
              (if (eq k 'list-item)
                  (push (cons ci col) item-cols)
                (setq has-div nil)))
             (t (setq ok nil))))))
        (when ok (setq ci (1+ ci)))))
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
            (djot--pass1-append-code leaf col line-end))))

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
             ;; Any div fence rules out lazy text.  Case E decides
             ;; whether the fence closes a container or opens one.
             (eq (djot--block-line-kind bs fpos line-end ci) 'paragraph))
        (push (cons fpos line-end) (djot--leaf-slices leaf))
        (setf (djot--leaf-end leaf) line-end
              (djot--leaf-single-item-p leaf) nil))

       ;; Case E: Normal nonblank processing (unwind mismatches first).
       (t
        (unless all-matched
          (djot--pass1-unwind-to bs ci))
        ;; If unwinding exposed an open `list', try matching a sibling item.
        (let* ((top (djot--cstack-top bs))
               (sibling-col
                (and (eq (djot--cframe-kind top) 'list)
                     (djot--pass1-try-list-sibling
                      bs top src col fpos line-end)))
               (dcol (and (not sibling-col) has-div
                          (djot--div-closer-colons src fpos line-end)))
               (top-div (if dcol
                            (djot--cstack-matching-div
                             cstack (djot--bstate-cdepth bs) dcol)
                          -1)))
          ;; Lists inside a closing div end here.  Keep them tight.
          (when item-cols
            (djot--pass1-note-item-blanks
             bs item-cols line-end (and (>= top-div 0) top-div)))
          (cond
           (sibling-col (djot--pass1-open-blocks bs sibling-col line-end))
           ((>= top-div 0)
            (djot--pass1-unwind-to bs (1+ top-div))
            (djot--pass1-close-frame bs fpos line-end))
           ((not (djot--pass1-try-leaf-cont bs col fpos line-end))
            (djot--pass1-open-blocks bs col line-end)))))))
    (djot--pass1-clear-same-line bs)))

;;;; Pass 1: Heading IDs and reference labels

(defconst djot--heading-inline-re "[[*_`{}~^<\\'\":$]"
  "Regexp matching characters that may trigger inline markup in headings.")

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

(defun djot--heading-id-text (text ctx)
  "Read the visible characters of formatted heading TEXT using CTX."
  (djot--label-content
   (djot--push-inlines text ctx nil nil nil nil 'reference)))

(defun djot--heading-plain-text (text ctx)
  "Extract plain text from heading TEXT using CTX for auto-ID and links.
Keep line breaks for inline parsing.  Both slug and label normalization
treat the resulting soft and hard breaks as whitespace."
  (if (string-match-p djot--heading-inline-re text)
      (djot--heading-id-text text ctx)
    text))

(defsubst djot--register-heading-link (links text id)
  "Register TEXT as an implicit reference to ID if absent from LINKS."
  (let ((key (djot--normalize-ref text)))
    (unless (or (string-empty-p key) (gethash key links))
      (puthash key (cons (concat "#" id) nil) links))))

(defun djot--resolve-pass1-headings (headings ctx)
  "Resolve reversed HEADINGS in CTX after Pass 1 reserves IDs and links.
Every raw label takes precedence over the plain text of formatted ones."
  (let ((used-ids (djot--ctx-used-ids ctx))
        (links (djot--ctx-links ctx))
        aliases)
    (dolist (ir (nreverse headings))
      (let* ((hm (djot--ir-meta ir))
             (text (djot--heading-meta-text hm))
             (plain (djot--heading-plain-text text ctx))
             (id (or (djot--heading-meta-explicit-id hm)
                     (djot--slugify plain used-ids))))
        (setf (djot--heading-meta-id hm) id)
        ;; Reference normalization folds line breaks, including in raw labels.
        (djot--register-heading-link links (djot--heading-without-notes text)
                                     id)
        (unless (eq plain text)
          (push (cons plain id) aliases))))
    (dolist (alias (nreverse aliases))
      (djot--register-heading-link links (car alias) (cdr alias)))))

;;;; Pass 1: Document scan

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
              :next-pos 0 :used-ids used-ids :note-depth 0
              :multibyte-p mb :no-lf no-lf :observer observer))
         (pos 0))
    (aset cstack 0 doc)
    (while (< pos len)
      (let* ((nl (string-search "\n" src pos))
             (line-end (djot--line-end src pos nl)))
        ;; Multiline block attributes may advance `next-pos' past later lines.
        (setf (djot--bstate-next-pos bs) (if nl (1+ nl) len))
        (if (> (djot--bstate-cdepth bs) 1)
            (djot--pass1-process-line bs pos line-end)
          (let* ((leaf (djot--bstate-leaf bs))
                 (first (and (< pos line-end) (aref src pos))))
            (cond
             ((not first)
              (if (and leaf (eq (djot--leaf-kind leaf) 'code))
                  (djot--pass1-append-code leaf pos line-end)
                (when leaf (djot--pass1-close-leaf bs))
                (when (djot--cframe-pending-attrs doc)
                  (djot--cframe-flush-orphan-attrs doc))))
             ((djot--hspace-p first)
              (djot--pass1-process-line bs pos line-end))
             ((null leaf)
              (djot--pass1-open-blocks bs pos line-end)
              (djot--pass1-clear-same-line bs))
             ((eq (djot--leaf-kind leaf) 'paragraph)
              (djot--leaf-append-slice leaf pos line-end t)
              (setf (djot--leaf-end leaf) line-end))
             ((and (eq (djot--leaf-kind leaf) 'code)
                   (not (eq first (djot--code-leaf-char
                                   (djot--leaf-extra leaf)))))
              (djot--pass1-append-code leaf pos line-end))
             (t (djot--pass1-process-line bs pos line-end)))))
        (setq pos (djot--bstate-next-pos bs))))
    ;; Close active leaf and all open containers down to `doc'.
    (djot--pass1-unwind-to bs 1)
    (djot--cframe-flush-orphan-attrs doc)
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

;;;; Pass 2: Block events

(cl-defstruct (djot--pstate (:type vector) (:copier nil)
                            (:constructor djot--make-pstate))
  "Mutable Pull cursor state owned by a `djot-parser' oclosure."
  blocks cursor events ctx sections phase footnotes batch-head)

(defconst djot--bare-heading-starts
  [nil
   (start heading nil (:level 1))
   (start heading nil (:level 2))
   (start heading nil (:level 3))
   (start heading nil (:level 4))
   (start heading nil (:level 5))
   (start heading nil (:level 6))]
  "Immutable bare heading start events for levels 1..6.")

(defconst djot--heading-level-props
  [nil (:level 1) (:level 2) (:level 3) (:level 4) (:level 5) (:level 6)]
  "Immutable heading property plists for levels 1..6.")

(defsubst djot--start-with-attrs (opener attrs)
  "Return the shared bare OPENER, or a fresh copy of it carrying ATTRS.
OPENER is an immutable (start KIND nil PROPS) event."
  (if attrs (list 'start (cadr opener) attrs (nth 3 opener)) opener))

(defsubst djot--list-item-start-event (task tight)
  "Return immutable `(start list-item ...)' event for TASK and TIGHT."
  (if tight
      (cond
       ((null task)         '(start list-item nil (:task nil :tight t)))
       ((eq task 'checked)  '(start list-item nil (:task checked :tight t)))
       (t                   '(start list-item nil (:task unchecked :tight t))))
    (cond
     ((null task)        '(start list-item nil (:task nil :tight nil)))
     ((eq task 'checked) '(start list-item nil (:task checked :tight nil)))
     (t                  '(start list-item nil (:task unchecked :tight nil))))))

(defsubst djot--table-cell-start-event (head align)
  "Return immutable `(start table-cell ...)' event for HEAD and ALIGN."
  (if head
      (cond
       ((eq align 'default) '(start table-cell nil (:head t :align default)))
       ((eq align 'left)    '(start table-cell nil (:head t :align left)))
       ((eq align 'center)  '(start table-cell nil (:head t :align center)))
       (t                   '(start table-cell nil (:head t :align right))))
    (cond
     ((eq align 'default) '(start table-cell nil (:head nil :align default)))
     ((eq align 'left)    '(start table-cell nil (:head nil :align left)))
     ((eq align 'center)  '(start table-cell nil (:head nil :align center)))
     (t                   '(start table-cell nil (:head nil :align right))))))

(defun djot--list-start-event (lmeta attrs)
  "Return a list opener event for list metadata LMETA and ATTRS."
  (let ((kind (djot--list-meta-kind lmeta))
        (tight (djot--list-meta-tight lmeta)))
    (if (and (eq kind 'bullet) (null attrs))
        (if tight
            '(start list nil (:kind bullet :tight t :style nil :start nil))
          '(start list nil (:kind bullet :tight nil :style nil :start nil)))
      (list 'start 'list attrs
            (list :kind kind :tight tight
                  :style (djot--list-meta-style lmeta)
                  :start (djot--list-meta-start lmeta))))))

(defsubst djot--partial-slice-end-p (ctx end)
  "Return non-nil if END reaches EOF without a trailing LF in CTX."
  (and (djot--ctx-no-final-lf ctx) (= end (length (djot--ctx-src ctx)))))

(defun djot--emit-paragraph-ir (src ir ctx events)
  "Emit paragraph IR in SRC with CTX onto reversed EVENTS."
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
    (push (djot--start-with-attrs '(start paragraph nil nil) attrs) events)
    (setq events (djot--push-inlines text ctx events (not partial)
                                     nil nil nil smap))
    (cons '(end paragraph) events)))

(defun djot--emit-code-ir (src ir ctx events)
  "Emit code-block or raw-block IR in SRC with CTX onto reversed EVENTS."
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
                  '(start code-block nil (:lang ""))
                (list 'start 'code-block attrs
                      (if (string-empty-p info) '(:lang "")
                        (list :lang info))))
              events)
        (unless (string-empty-p body)
          (push (list 'str body) events))
        (cons '(end code-block) events)))))

(defun djot--emit-heading-ir (src ir ctx events pstate)
  "Emit heading IR in SRC with CTX onto reversed EVENTS.
Update the open sections in PSTATE.  Without PSTATE, treat the heading
as nested."
  (let* ((hm (djot--ir-meta ir))
         (obs (djot--ctx-observer ctx))
         (nested (or (djot--heading-meta-nested-p hm) (null pstate)))
         (level (djot--heading-meta-level hm))
         (attrs (djot--ir-attrs ir))
         (slices (djot--heading-meta-slices hm))
         (text (djot--heading-meta-text hm))
         (partial (djot--partial-slice-end-p ctx (djot--ir-end ir)))
         (smap (and (djot--obs-inline-active-p obs)
                    (djot--slice-map-create slices)))
         (explicit-id (djot--heading-meta-explicit-id hm))
         (id (djot--heading-meta-id hm))
         ;; Top-level explicit-id headings move all attrs onto the <section>;
         ;; nested headings carry their own id directly on the heading event.
         (heading-attrs
          (cond
           ((and nested (not explicit-id)) (cons (cons "id" id) attrs))
           ((or nested (not explicit-id)) attrs))))
    (djot--obs-block obs 'heading (djot--ir-beg ir) (djot--ir-end ir)
                     (djot--ir-body-beg ir))
    (djot--obs-def obs 'heading id src (djot--ir-beg ir))
    (unless nested
      (let ((sections (djot--pstate-sections pstate)))
        (while (and sections (>= (car sections) level))
          (push '(end section) events)
          (pop sections))
        (push (list 'start 'section
                    (if explicit-id attrs (list (cons "id" id)))
                    nil)
              events)
        (setf (djot--pstate-sections pstate) (cons level sections))))
    (push (if (and (null heading-attrs) (<= level 6))
              (aref djot--bare-heading-starts level)
            (list 'start 'heading heading-attrs
                  (if (<= level 6)
                      (aref djot--heading-level-props level)
                    (list :level level))))
          events)
    (setq events (djot--push-inlines text ctx events (not partial)
                                     nil nil nil smap))
    (cons '(end heading) events)))

(defun djot--emit-table-caption (src cap ctx events obs need-map)
  "Emit table caption IR CAP from SRC using CTX onto reversed EVENTS.
OBS and NEED-MAP control observer notifications."
  (let* ((cmeta (djot--ir-meta cap))
         (cslices (djot--text-meta-slices cmeta)))
    (when cslices
      (dolist (span (djot--ir-attr-spans cap))
        (djot--obs-block obs (car span) (cadr span) (cddr span)))
      (djot--obs-block obs 'caption (djot--ir-beg cap) (djot--ir-end cap)
                       (djot--ir-body-beg cap))
      (let* ((partial (djot--partial-slice-end-p ctx (djot--ir-end cap)))
             (ctext (or (djot--text-meta-text cmeta)
                        (djot--paragraph-slices-text src cslices partial nil)))
             (cmap (and need-map (djot--slice-map-create cslices))))
        (push (djot--start-with-attrs '(start caption nil nil)
                                      (djot--ir-attrs cap))
              events)
        (setq events (djot--push-inlines ctext ctx events (not partial)
                                         nil nil nil cmap))
        (push '(end caption) events)))
    events))

(defun djot--emit-table-row (bounds cells head aligns ctx events
                                    obs in-fn need-map)
  "Emit one table row at BOUNDS with CELLS, HEAD flag and ALIGNS onto EVENTS.
CTX, OBS, IN-FN and NEED-MAP carry inline parsing and observer state."
  (djot--obs-block obs 'table-row (car bounds) (cdr bounds))
  (push (if head '(start table-row nil (:head t))
          '(start table-row nil (:head nil)))
        events)
  (let ((al aligns))
    (dolist (cell cells)
      (let ((text (if need-map (car cell) cell))
            (smap (and need-map (cdr cell))))
        (push (djot--table-cell-start-event head (or (pop al) 'default))
              events)
        (when (and in-fn smap (> (length text) 0))
          (funcall in-fn 'table-cell text smap 0 (length text) nil nil))
        (setq events (djot--push-inlines text ctx events 'none
                                         nil nil nil smap))
        (push '(end table-cell) events))))
  (cons '(end table-row) events))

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
    (push (djot--start-with-attrs '(start table nil nil) attrs) events)
    (when cap
      (setq events (djot--emit-table-caption
                    src cap ctx events obs need-map)))
    (while rows
      (let ((row (pop rows)))
        (if (eq (car row) 'sep)
            (setq aligns (cdr row))
          (let ((head (eq (caar rows) 'sep)))
            ;; The last of several consecutive separators sets the alignment.
            (while (eq (caar rows) 'sep)
              (setq aligns (cdr (pop rows))))
            (setq events (djot--emit-table-row
                          (cadr row) (cddr row) head aligns ctx events
                          obs in-fn need-map))))))
    (cons '(end table) events)))

;;;; Pass 2: Emit an IR range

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
            (funcall block-fn (car span) (cadr span) (cddr span) nil nil)))
        (pcase kind
          ('paragraph
           (when block-fn
             (funcall block-fn 'paragraph (djot--ir-beg ir) (djot--ir-end ir)
                      nil nil))
           (setq events (djot--emit-paragraph-ir src ir ctx events)))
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
           (push (djot--start-with-attrs '(start div nil nil)
                                         (djot--ir-attrs ir))
                 events))
          ('close-div
           (push '(end div) events))
          ('open-blockquote
           (when block-fn
             (funcall block-fn 'blockquote (djot--ir-beg ir) (djot--ir-end ir)
                      (djot--ir-body-beg ir) nil))
           (push (djot--start-with-attrs '(start blockquote nil nil)
                                         (djot--ir-attrs ir))
                 events))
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
             (push '(start term nil nil) events)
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
             (push '(start definition nil nil) events)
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
                      (djot--ir-body-beg ir) nil)))
          ('orphan-attr
           (when block-fn
             (funcall block-fn
                      (if (eq (djot--ir-meta ir) 'comment)
                          'comment
                        'orphan-attributes)
                      (djot--ir-beg ir) (djot--ir-end ir) nil nil)))))
      (setq i (1+ i)))
    events))

;;;; Inline parser: Code, math, autolinks and punctuation

(defsubst djot--slice-verbatim (str start close end)
  "Extract code or math in STR from START to CLOSE or the slice END.
When CLOSE is nil, even a backslash cannot protect trailing spaces."
  (if close
      (setq end close)
    (while (and (> end start) (eq (aref str (1- end)) ?\s))
      (setq end (1- end))))
  (when (and (>= (- end start) 2)
             (eq (aref str start) ?\s)
             (eq (aref str (1+ start)) ?`))
    (setq start (1+ start)))
  (when (and (>= (- end start) 2)
             (eq (aref str (1- end)) ?\s)
             (eq (aref str (- end 2)) ?`))
    (setq end (1- end)))
  (if (= start end) "" (substring str start end)))

(defconst djot--raw-format-table
  (let ((table (djot--make-char-table '((?! . ?~)) nil)))
    (dolist (ch '(?= ?` ?\{ ?\}))
      (aset table ch nil))
    table)
  "Characters allowed in raw inline format names.")

(defsubst djot--raw-format-end (str pos limit)
  "Return the position after a {=format} suffix at POS in STR before LIMIT."
  (when (and (< (+ pos 3) limit)
             (= (aref str pos) ?\{) (= (aref str (1+ pos)) ?=))
    (let ((i (+ pos 2)))
      (while (and (< i limit) (aref djot--raw-format-table (aref str i)))
        (setq i (1+ i)))
      (and (> i (+ pos 2)) (< i limit) (= (aref str i) ?\}) (1+ i)))))

(defsubst djot--read-verbatim (str open limit events pairs
                                   &optional in-fn smap)
  "Read backticks at OPEN in STR using PAIRS and return (EVENTS . NEXT).
Only a closed run can carry a raw format or attributes.  An unmatched
opener consumes the remainder of the slice up to LIMIT.
Optional IN-FN and SMAP notify the inline observer."
  (let* ((body (djot--run-end str (1+ open) limit ?`))
         (width (- body open))
         (close (djot--find-matching-backticks str body width limit))
         (raw (djot--slice-verbatim str body close limit))
         (next (if close (+ close width) limit))
         (format-end (djot--raw-format-end str next limit)))
    (if format-end
        (let ((name (substring str (+ next 2) (1- format-end))))
          (push (list 'raw-inline name raw) events)
          (setq next format-end))
      (let ((group (djot--inline-attrs str next limit pairs)))
        (push (djot--start-with-attrs '(start code nil nil) (car group))
              events)
        (push (list 'str raw) events)
        (push '(end code) events)
        (setq next (or (cdr group) next))))
    (djot--obs-inline in-fn smap (if format-end 'raw-inline 'code)
                      str open next body close)
    (cons events next)))

(defsubst djot--push-math (text display attrs events)
  "Push math TEXT and its delimiters onto reversed EVENTS.
DISPLAY selects display math.  Attach ATTRS to its opener."
  (let ((opener (if display
                    '(start display-math nil nil)
                  '(start inline-math nil nil))))
    (push (djot--start-with-attrs opener attrs) events)
    (push (list 'str text) events)
    (cons (if display '(end display-math) '(end inline-math)) events)))

(defun djot--read-math (str pos end pairs &optional in-fn smap)
  "Read math at POS in STR before END, consulting PAIRS for attributes.
Return [text display attrs next].  An unmatched backtick run consumes
the remainder of the slice up to END, matching verbatim spans.
Optional IN-FN and SMAP notify the inline observer."
  (let* ((next (1+ pos))
         (display (and (< next end) (eq (aref str next) ?$)))
         (open (if display (1+ next) next))
         (body (djot--run-end str open end ?`))
         (width (- body open)))
    (when (> width 0)
      (let* ((close (djot--find-matching-backticks str body width end))
             (raw (djot--slice-verbatim str body close end))
             (after (if close (+ close width) end))
             (group (and close (djot--inline-attrs str after end pairs)))
             (resume (or (cdr group) after)))
        (djot--obs-inline in-fn smap (if display 'display-math 'inline-math)
                          str pos resume body close)
        (vector raw display (car group) resume)))))

(defconst djot--autolink-re
  (concat "<\\([a-zA-Z][a-zA-Z0-9+.-]*\\(:\\)[^ \t\r\n\f\v<>]*"
          "\\|[^ \t\r\n\f\v<>:@]+@[^ \t\r\n\f\v<>:@]+\\)>"
          "\\|<")
  "Match an autolink or just the opening angle bracket.
A URI is a scheme, a colon and any text.  An email address is one `@'
with text on both sides.  Neither contains whitespace or angle brackets.
The fallback keeps a failed match from searching the rest of the paragraph.")

(defsubst djot--match-autolink (str pos end)
  "Match an autolink at the opening angle bracket POS in STR before END.
Group 1 holds the destination.  Group 2 marks a URI's colon so the
caller need not index a multibyte copy to distinguish it from email."
  (and (string-match djot--autolink-re str pos)
       (match-beginning 1)
       (<= (match-end 0) end)))

(defun djot--hardbreak-chunks (str start end chunks)
  "Add STR[START..END) to reversed CHUNKS, trimming before a hard break.
Only the final source fragment touches the break.  Whitespace before
an intervening comment or empty attribute group stays in CHUNKS."
  (when start
    (setq end (djot--trim-end-hspace str start end))
    (when (< start end)
      (push (substring str start end) chunks)))
  chunks)

(defsubst djot--hardbreak-end (str pos end terminated)
  "Return the resume position for a hard break at POS in STR before END.
TERMINATED is t when a physical newline was stripped at END, nil at
EOF without a trailing newline, or `none' for interior slices and
table cells where END is not a line boundary."
  (let ((i (djot--scan-hspace str (1+ pos) end)))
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
  (let ((i (djot--run-end str (1+ pos) end ?-)))
    (if (and (< i end) (eq (aref str i) ?\})) (1- i) i)))

(defconst djot--symbol-char-table
  (djot--make-char-table '((?a . ?z) (?A . ?Z) (?0 . ?9)) '(?_ ?+ ?-))
  "Lookup char-table for valid Djot `:symbol:' name characters.")

(defsubst djot--symbol-close (str pos end)
  "Return the closing colon of a symbol at POS in STR before END."
  (let ((i (1+ pos)))
    (while (and (< i end) (aref djot--symbol-char-table (aref str i)))
      (setq i (1+ i)))
    (and (> i (1+ pos)) (< i end) (eq (aref str i) ?:) i)))

;;;; Inline parser: Trailing attributes and text fragments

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

(defun djot--wrap-last-word (str beg end attrs events &optional chunks)
  "Push STR[BEG..END) onto reversed EVENTS, wrapping its last word in ATTRS.
Earlier CHUNKS precede the word even when they end in nonblank text."
  ;; Find the word in the original string before copying any multibyte text.
  (let ((word end))
    (while (and (> word beg)
                (not (aref djot--word-space-table (aref str (1- word)))))
      (setq word (1- word)))
    (djot--flush-text beg word str chunks events)
    (when (< word end)
      (push (list 'start 'span attrs nil) events)
      (push (list 'str (substring str word end)) events)
      (push '(end span) events))
    events))

(defun djot--attach-trailing-attrs (events attrs)
  "Attach ATTRS to the last element or word in reversed EVENTS."
  (if (null attrs)
      events
    (pcase (car-safe (car events))
      ('end
       (let* ((tag (cadar events))
              (cell (djot--opening-cell events tag)))
         (when cell
           (let* ((ev (car cell))
                  (merged (djot--attrs-merge (nth 2 ev) attrs)))
             ;; The event itself may be shared with another occurrence.
             (setcar cell (list 'start tag merged (nth 3 ev))))))
       events)
      ('str
       (let ((s (cadar events)))
         (djot--wrap-last-word s 0 (length s) attrs (cdr events))))
      ('footnote-ref
       (let* ((ev (car events))
              (merged (djot--attrs-merge (nth 2 ev) attrs)))
         (cons (list 'footnote-ref (cadr ev) merged) (cdr events))))
      (_ events))))

;;;; Inline parser: Label text and links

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

(defsubst djot--plain-delimiter-close (str pos end marker)
  "Find a simple closing MARKER in STR[POS..END) after a valid opener.
Reject trailing whitespace and leave explicit closers to the index."
  (when-let* ((hit (djot--plain-close str pos end marker))
              (_ (> hit pos))
              (_ (not (djot--ws-char-p (aref str (1- hit)))))
              (_ (or (= (1+ hit) end) (not (eq (aref str (1+ hit)) ?\})))))
    hit))

(defsubst djot--label-suffix-p (str close end)
  "Does the bracket at CLOSE in STR begin a suffix before END?"
  (and (< (1+ close) end) (memq (aref str (1+ close)) '(?\( ?\[ ?\{))))

(defun djot--scan-destination (str start end pairs)
  "Decode the confirmed target in STR from START to END.
Use PAIRS to keep note labels literal, including their escapes.
Other inline markup stays in the URL and does not emit events."
  (let ((i start) parts hit)
    ;; The confirmed closing ) at END bounds the search.  Inner
    ;; parentheses stay in the target like any other literal character.
    (while (and i (< i end)
                (setq hit (string-match-p "[\\`)<{[]" str i))
                (< hit end))
      (setq i (1+ hit))
      (pcase (aref str hit)
        (?\) (setq i (djot--run-end str i end ?\))))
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
                            (let ((j (djot--scan-hspace str i end)))
                              (when (and (< j end)
                                         (= (aref str j) ?\r))
                                (setq j (1+ j)))
                              (and (< j end) (= (aref str j) ?\n)))))
               (push (substring str start hit) parts)
               (setq start i))
             (setq i (1+ i)))))
        (?`
         ;; Backslashes within verbatim spans are literal in destinations.
         (setq i (djot--run-end str i end ?`))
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
        (djot--join-lines url)))))

(defsubst djot--plain-destination (str start end)
  "Return the end of a plain target in STR from START up to END.
Leave escapes, nested parentheses and ambiguous labels to the stack."
  (let ((hit (string-match-p "[\\`()<{\r\n[]" str start)))
    (and hit (< hit end) (= (aref str hit) ?\)) hit)))

(defsubst djot--resolved-opener (image key entry attrs)
  "Make a link or IMAGE opener from KEY, its lookup ENTRY and ATTRS."
  (let* ((attrs (djot--attrs-merge (cdr entry) attrs))
         (props (cond ((not image) (list :href (car entry)))
                      (entry (list :src (car entry)))
                      (t (list :src nil :reference key)))))
    (list 'start (if image 'image 'link) attrs props)))

(defun djot--reference-start (ctx image key attrs)
  "Resolve normalized KEY in CTX and build a link or IMAGE opener with ATTRS.
KEY can be nil for a link known to have no target."
  (let ((entry (and key (not (string-empty-p key))
                    (gethash key (djot--ctx-links ctx)))))
    (djot--resolved-opener image key entry attrs)))

(cl-defstruct (djot--suffix (:type vector) (:constructor nil) (:copier nil))
  "Parsed link/image/span label suffix [KIND TARGET ATTRS RESUME]."
  kind target attrs resume)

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

(defsubst djot--label-start (kind target attrs image ctx)
  "Return the opener for KIND with TARGET and ATTRS in CTX.
IMAGE selects image metadata.  A nil reference TARGET defers lookup."
  (pcase kind
    ('span (list 'start 'span attrs nil))
    ('inline (if image
                 (list 'start 'image attrs (list :src target))
               (list 'start 'link attrs (list :href target))))
    ('reference (when target (djot--reference-start ctx image target attrs)))))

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
          (let* ((chars (djot--text-chars s))
                 (piece (djot--normalize-ref chars nil nil s)))
            (if (string-empty-p piece)
                (setq space t)
              (when (and parts
                         (or space
                             (djot--ws-char-p (aref chars (1- (length s))))))
                (push " " parts)
                (setq width (1+ width)))
              (push piece parts)
              (setq width (+ width (length piece))
                    space (djot--ws-char-p (aref chars 0))))))))
      (setq cursor (cdr cursor)))
    (apply #'concat parts)))

(defun djot--resolve-labels (links spans)
  "Resolve nested references in SPANS against the current LINKS.
In reverse closing order, identical nonempty ranges are consecutive
apart from empty siblings.  Reuse their lookup but merge each opener's
own attributes."
  (let* ((text (djot--label-text spans))
         (chars (djot--text-chars text))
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
        (when (and (< beg end) (eq (aref chars (1- end)) ?\s))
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
                (setq key (djot--chars-slice chars beg end text)
                      entry (gethash key links)))))
          ;; Unresolved images publish their reference name.
          (when (and image (not key))
            (setq key (djot--chars-slice chars beg end text)))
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
      (setcar cell (djot--start-with-attrs
                    (if image '(start image nil nil) '(start link nil nil))
                    attrs))
      (push (djot--make-label-span events cell) labels)
      (if (> depth 0) labels
        (djot--resolve-labels links labels)
        nil))
     (t
      (let* ((text (and needed (djot--label-content (cdr events) cell)))
             (key (and text (djot--normalize-ref
                             (djot--text-chars text) nil nil text))))
        (setcar cell (djot--reference-start ctx image key attrs)))
      nil))))

;;;; Inline parser: Delimiter and quote pairing

(defconst djot--delimiter-events
  '((?_ (start emphasis nil nil)    (end emphasis))
    (?* (start strong nil nil)      (end strong))
    (?= (start mark nil nil)        (end mark))
    (?+ (start insert nil nil)      (end insert))
    (?- (start delete nil nil)      (end delete))
    (?^ (start superscript nil nil) (end superscript))
    (?~ (start subscript nil nil)   (end subscript)))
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

(defconst djot--pair-re
  "[]\\`<[{_*^~'\"]\\|[=+-]}\\|:[a-zA-Z0-9_+-]"
  "Possible delimiters and starts of opaque inline tokens.")

(defconst djot--destination-pair-re (concat djot--pair-re "\\|[()]")
  "Include parentheses while checking a provisional destination.")

(defun djot--pair-code-end (str open end &optional start)
  "Skip the verbatim run at OPEN in STR, up to END.
Optional START bounds the slice when checking for a preceding `$' math marker."
  (let* ((body (djot--run-end str (1+ open) end ?`))
         (width (- body open))
         (close (djot--find-matching-backticks str body width end)))
    (if (not close)
        end
      (let* ((next (+ close width))
             (d (1- open))
             (base (or start 0))
             ;; In $$ the second dollar is always unescaped.
             (math (and (>= d base) (eq (aref str d) ?$)
                        (not (djot--escaped-p str base d)))))
        (or (and (not math) (djot--raw-format-end str next end)) next)))))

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
  "Inline delimiter opener frame on the pairing stack.
EXTRA holds the run start for repeated delimiter runs, or the first `]'
position for provisional reference links."
  key pos prev parent extra)

(cl-defstruct (djot--pending (:type vector) (:constructor nil) (:copier nil))
  "Provisional inline link target [OPENER CLOSE BRACKETS]."
  opener close brackets)

(cl-defstruct (djot--pidx (:type vector) (:copier nil)
                          (:constructor djot--make-pidx))
  "Mutable delimiter-indexing state used by `djot--inline-pairs'."
  pairs heads stack brackets pending replay)

(defsubst djot--pop-through (heads stack match)
  "Remove MATCH and all newer openers from STACK and update HEADS.
A bare ] can demote a bracket without popping it.  Only restore
the predecessor of a frame that is still the head of its kind."
  ;; Parentheses inside a completed span no longer balance the URL.
  (let ((parens (aref heads (djot--paren-slot))))
    (when parens
      (while (and parens (> (car parens) (djot--opener-pos match)))
        (pop parens))
      (aset heads (djot--paren-slot) parens)))
  (let ((rest (djot--opener-parent match)))
    (while (not (eq stack rest))
      (let ((key (djot--opener-key stack)))
        (when (eq (aref heads key) stack)
          (aset heads key (djot--opener-prev stack)))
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

(defun djot--pair-close-paren (st str i after)
  "Handle closing `)' at I in STR (next pos AFTER) for delimiter index ST."
  (let ((heads (djot--pidx-heads st))
        (pending (djot--pidx-pending st)))
    (cond
     ((aref heads (djot--paren-slot))
      (pop (aref heads (djot--paren-slot))))
     ((eq (djot--pending-opener pending) (aref heads (djot--bracket-slot)))
      (pcase-let ((`[,open ,close ,saved-brackets] pending))
        (let* ((pairs (djot--pidx-pairs st))
               (url (djot--scan-destination str (+ close 2) i pairs)))
          (when url
            (puthash (djot--opener-pos open) close pairs)
            (puthash (1+ close) (cons url after) pairs)
            (setf (djot--pidx-stack st)
                  (djot--pop-through heads (djot--pidx-stack st) open)
                  (djot--pidx-brackets st) saved-brackets)))
        (setf (djot--pidx-pending st) nil))))))

(defun djot--pair-close-bracket (st str i end next after)
  "Handle closing `]' at I in STR up to END for state ST.
NEXT is the following character.  Return the updated scan position AFTER."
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

(defun djot--pair-open-brace (st str i end next after &optional start)
  "Handle opening `{' at I in STR[0..END) for state ST from optional START.
NEXT is the following character.  Return the updated scan position AFTER."
  ;; A braced marker and an attribute group are mutually exclusive.
  (if (or (djot--delimiter-event-pair next) (memq next '(?' ?\")))
      (let* ((heads (djot--pidx-heads st))
             (key (1+ (aref djot--head-slots next)))
             (frame (djot--make-opener key i (aref heads key)
                                       (djot--pidx-stack st))))
        (setf (djot--pidx-stack st) frame)
        (aset heads key frame)
        (+ i 2))
    (let* ((replay (djot--pidx-replay st))
           (saved-car (car replay))
           (saved-cdr (cdr replay))
           (pairs (djot--pidx-pairs st))
           (group (djot--index-inline-attrs str i end pairs replay)))
      (if (and group (eq next ?%) (null (car group))
               (= i (or start 0)) (= (cdr group) end)
               (let ((nl (string-search "\n" str i)))
                 (and nl (< nl end))))
          (progn
            ;; Match `djot--inline-read-brace' literal comment fallback.
            (remhash i pairs)
            (setcar replay saved-car)
            (setcdr replay saved-cdr)
            after)
        (or (cdr group) after)))))

(defun djot--pair-delimiter (st str start i end c next after)
  "Handle inline delimiter or quote C at I in STR[START..END) for state ST.
NEXT is the following character.  Return the updated scan position AFTER."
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
               (setq after (djot--run-end str after end c))
               (when (or (= after end) (= (aref str after) ?\})
                         (djot--ws-char-p (aref str after)))
                 (setq after (1- after)))
               (djot--make-opener key (1- after) open (djot--pidx-stack st)
                                  i))))
        (setf (djot--pidx-stack st) frame)
        (aset heads key frame))))
    after))

(defun djot--inline-pairs (str start end)
  "Index competing openers in STR from START to END.
All child slices share one table keyed by character position.
The character's role determines the value stored at its position.
  Delimiter, quote or label opener  -> closing marker position
  Reference key opener             -> closing bracket position
  Closing quote                    -> t (emits its own event)
  Note closer in a pending target  -> `note-end'
  Destination opener               -> (URL . AFTER)
  Attribute group opener           -> (ATTRS . AFTER)
AFTER is the first position past the destination or attribute groups."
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
             (setq after (match-end 0))))
          (?:
           (when-let* ((close (djot--symbol-close str i end)))
             (setq after (1+ close))))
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
           (setq after (djot--pair-open-brace st str i end next after start)))
          (_
           (setq after (djot--pair-delimiter st str start i end c next after))))
        (setq i after)))
    pairs))

;;;; Inline parser: Scanner state and readers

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
  str ctx beg len
  pairs unbraced no-rbracket no-rbrace
  i run-start chunks events
  child-start child-end child-closer child-resume run-gaps deferred
  in-fn ref-fn smap)

(cl-defstruct (djot--iframe
               (:type vector) (:copier nil)
               (:constructor djot--make-iframe
                             (closer resume beg len
                                     label-kind deferred active-gaps)))
  "Saved enclosing inline slice frame on `djot--push-inlines' stack."
  closer resume beg len label-kind deferred active-gaps)

(defsubst djot--inline-set-child (st start end closer resume)
  "Record a pending nested inline child slice [START..END) in ST.
CLOSER is its closing event.  RESUME is the position after the parent."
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
until a complex case.  Read the cached table after this lookup."
  (gethash pos (or (djot--istate-pairs st)
                   (setf (djot--istate-pairs st)
                         (djot--inline-pairs str beg end)))))

(defconst djot--delim-str-table
  (let ((tbl (make-vector 128 nil)))
    (dolist (pair '((?_ . "_") (?* . "*") (?^ . "^") (?~ . "~")
                    (?\" . "\"") (?' . "'")))
      (aset tbl (car pair) (cdr pair)))
    tbl)
  "Preallocated 1-character strings for inline delimiter/quote searches.")

(defsubst djot--inline-has-rbracket-p (st str pos len)
  "Return non-nil if a `]' appears in STR[POS..LEN), caching absence in ST."
  (unless (djot--istate-no-rbracket st)
    (let ((hit (string-search "]" str pos)))
      (if (and hit (< hit len)) t
        (setf (djot--istate-no-rbracket st) t)
        nil))))

(defsubst djot--inline-has-rbrace-p (st str pos len)
  "Return non-nil if a `}' appears in STR[POS..LEN), caching absence in ST."
  (unless (djot--istate-no-rbrace st)
    (let ((hit (string-search "}" str pos)))
      (if (and hit (< hit len)) t
        (setf (djot--istate-no-rbrace st) t)
        nil))))

(defsubst djot--inline-attr-index (st)
  "Select the attribute index or reuse a missing closer recorded in ST."
  (and st (or (djot--istate-pairs st)
              (and (djot--istate-no-rbrace st) 'none))))

(defun djot--open-run (str start close pairs opener events &optional in-fn smap)
  "Read inner pairs after START up to CLOSE in STR using PAIRS.
Reuse OPENER unless a pair has its own attributes.  Return the updated
EVENTS, child bounds and any gaps to parse between successive closers.
Optional IN-FN and SMAP notify the inline observer."
  (let ((marker (aref str (1- start))) gaps inner)
    (while (and (< start close) (= (aref str start) marker)
                (setq inner (gethash start pairs)))
      (let* ((after (1+ inner))
             (group (djot--inline-attrs str after close pairs))
             (gap (or (cdr group) after)))
        (push (djot--start-with-attrs opener (car group)) events)
        (djot--obs-inline in-fn smap (cadr opener)
                          str start gap (1+ start) inner)
        (push (and (< gap close) (cons gap close)) gaps)
        (setq start (1+ start) close inner)))
    (vector events start close gaps)))

(defun djot--inline-read-delimiter (st c i run-start chunks events)
  "Handle standard inline delimiter C (`_', `*', `^', `~') at I in ST.
RUN-START, CHUNKS, and EVENTS carry scanner state."
  (let* ((str (djot--istate-str st))
         (beg (djot--istate-beg st))
         (len (djot--istate-len st))
         (next (1+ i))
         (after (and (< next len) (aref str next)))
         (can-open (and after (not (djot--ws-char-p after))
                        (not (eq after ?\}))))
         (plain (and can-open (not (djot--istate-pairs st))
                     (djot--plain-delimiter-close str next len c)))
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
             (group (djot--inline-attrs str end-pos len
                                        (djot--inline-attr-index st)))
             (resume (or (cdr group) end-pos))
             (pair (djot--delimiter-event-pair c))
             (opener (car pair))
             (closer (cadr pair))
             (in-fn (djot--istate-in-fn st))
             (smap (djot--istate-smap st)))
        (push (djot--start-with-attrs opener (car group)) events)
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
          (djot--inline-set-child st next close closer resume)))))
    (djot--inline-save-state st i run-start chunks events)))

(defun djot--inline-read-label (st c label-kind i run-start chunks events)
  "Handle link, image, span, or footnote reference for C at I in ST.
C is `[' or `!'.  LABEL-KIND, RUN-START, CHUNKS, and EVENTS carry
scanner state."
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
                      (djot--inline-has-rbracket-p st str start len))
                  (djot--inline-pair-at st str open beg len))))
         ;; Resolving CLOSE can build the index needed by the suffix.
         (pairs (djot--istate-pairs st))
         (after (and close (1+ close)))
         (note (and close (eq (aref str start) ?^)))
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
      (let* ((group (djot--inline-attrs str after len pairs))
             (resume (or (cdr group) after)))
        (unless (eq label-kind 'image)
          (djot--obs-inline in-fn smap 'footnote-ref str i resume
                            (1+ start) close)
          (let ((key (djot--normalize-ref str (1+ start) close)))
            (push (list 'footnote-ref key (car group)) events)
            (djot--obs-ref ref-fn smap str i resume events)))
        (setq i resume)))
     (suffix
      (djot--flush-text run-start i str chunks events)
      (pcase-let* ((`[,kind ,target ,attrs ,resume] suffix)
                   (plain (or leaf
                              (eq close (djot--plain-close str start len ?\]))))
                   (text (and plain (substring str start close)))
                   ;; Explicit keys start past the second [.  Empty keys
                   ;; use the plain label or wait for the child events.
                   (value (if (eq kind 'reference)
                              (when-let* ((raw (or target text))
                                          (pos (if target (1+ after) start)))
                                (djot--normalize-ref
                                 str pos (+ pos (length raw)) raw))
                            target))
                   (opener (djot--label-start kind value attrs image ctx))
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
                         (not (djot--istate-no-rbrace st))
                         (djot--parse-consecutive-attrs str i len))
                    (and (or (djot--istate-pairs st)
                             (memq marker '(?' ?\"))
                             (djot--inline-has-rbrace-p st str (1+ i) len))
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
             (resume (or (cdr attr-res) next))
             (opener (car pair)))
        (push (djot--start-with-attrs opener attrs) events)
        (djot--obs-inline in-fn smap (cadr opener) str i resume
                          (+ i 2) braced-close)
        (djot--inline-set-child st (+ i 2) braced-close (cadr pair) resume)))
     ;; Braced smart quote opener: {' or {"
     ((memq marker '(?' ?\"))
      (djot--flush-text run-start i str chunks events)
      (push (djot--quote-event (eq marker ?\") t (and label-kind entry)) events)
      (djot--obs-inline in-fn smap (caar events) str i (+ i 2))
      (setq i (+ i 2)))
     (trailing-attrs
      (djot--obs-inline in-fn smap 'attributes str i (cdr entry))
      ;; A comment consumes adjacent groups, so CHUNKS can reach new
      ;; attributes only with a new run.
      (let ((attrs (car trailing-attrs)))
        (setq events (if run-start
                         (djot--wrap-last-word str run-start i attrs
                                               events chunks)
                       (djot--attach-trailing-attrs events attrs))
              run-start nil chunks nil i (cdr trailing-attrs))))
     (t
      (unless run-start (setq run-start i))
      ;; An unmatched explicit opener is a literal unit.
      (setq i (+ i (if pair 2 1)))))
    (djot--inline-save-state st i run-start chunks events)))

(defun djot--inline-read-quote (st c label-kind i run-start chunks events)
  "Handle ASCII smart quote C (`'' or `\"') at I in ST.
LABEL-KIND, RUN-START, CHUNKS, and EVENTS carry scanner state."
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
           (braced (eq next ?\}))
           (resume (+ i (if braced 2 1)))
           (left (and (not braced) (not (eq match t)) (or match (eq c ?\")))))
      (push (djot--quote-event (eq c ?\") left (and label-kind match)) events)
      (djot--obs-inline (djot--istate-in-fn st) (djot--istate-smap st)
                        (caar events) str i resume)
      (djot--inline-save-state st resume run-start chunks events))))

;;;; Inline parser: Nested slices and dispatch

(defmacro djot--inline-enter-child
    (st frames ref-depth label-kind beg i len active-gaps)
  "Push a pending child slice from ST onto FRAMES and enter it.
Updates REF-DEPTH, LABEL-KIND, BEG, I, LEN, and ACTIVE-GAPS."
  (let ((s (gensym "st-")))
    `(let ((,s ,st))
       (when-let* ((_ ,s)
                   (closer (djot--istate-child-closer ,s)))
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
       (setf (djot--istate-beg ,s) ,beg
             (djot--istate-len ,s) ,len))))

(defmacro djot--inline-call-reader (st init-form cursor fn &rest args)
  "Ensure ST via INIT-FORM, call FN with ARGS and sync CURSOR variables."
  `(progn
     (unless ,st (setq ,st ,init-form))
     (,fn ,st ,@args ,@cursor)
     (djot--inline-sync-state ,st ,@cursor)))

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
         ;; Each frame uses absolute offsets in STR for [beg, len).
         (len (or end full-len))
         (special-re djot--inline-special-re)
         next-hit)
    (cond
     ((>= beg len) events)
     ((or (null (setq next-hit (string-match-p special-re str beg)))
          (>= next-hit len))
      (cons (list 'str (if (and (eq beg 0) (eq len full-len))
                           str
                         (substring str beg len)))
            events))
     (t
      (let* ((i next-hit)
             (run-start (and (> next-hit beg) beg))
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
                              (djot--inline-attr-index st)
                              in-fn smap)))
                 (setq events (car result)
                       i (cdr result))))
              ((or ?_ ?* ?^ ?~)
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                (i run-start chunks events)
                djot--inline-read-delimiter c))
              ((or ?\[ ?!)
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                (i run-start chunks events)
                djot--inline-read-label c label-kind))
              (?\{
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                (i run-start chunks events)
                djot--inline-read-brace (and frames t) label-kind))
              ((or ?' ?\")
               (djot--inline-call-reader
                st (djot--make-istate str ctx beg len in-fn ref-fn smap)
                (i run-start chunks events)
                djot--inline-read-quote c label-kind))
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
                            str i len (djot--inline-attr-index st)
                            in-fn smap)))
                 (if math
                     (pcase-let ((`[,text ,display ,attrs ,resume] math))
                       (djot--flush-text run-start i str chunks events)
                       (setq events (djot--push-math text display attrs events)
                             i resume))
                   (unless run-start (setq run-start i))
                   (setq i (1+ i)))))
              (?<
               (if (djot--match-autolink str i len)
                   (let* ((target (match-string 1 str))
                          (after (match-end 0))
                          (href (if (match-beginning 2) target
                                  (concat "mailto:" target))))
                     (djot--flush-text run-start i str chunks events)
                     (djot--obs-inline in-fn smap 'link str i after
                                       (1+ i) (1- after))
                     (push (list 'start 'link nil (list :href href))
                           events)
                     (push (list 'str target) events)
                     (push '(end link) events)
                     (setq i after))
                 (unless run-start (setq run-start i))
                 (setq i (1+ i))))
              (_
               (unless run-start (setq run-start i))
               (setq i (1+ i)))))
          ;; Push nested child frame when a delimiter or label opened one.
          (djot--inline-enter-child
           st frames ref-depth label-kind beg i len active-gaps)
          ;; Skip plain text, finishing as many enclosing slices as end here.
          (while (progn
                   (when (< i len)
                     ;; The cursor only moves forward.  Reuse a hit beyond
                     ;; this slice when resuming its parent or a run gap.
                     (when (< next-hit i)
                       (setq next-hit (or (string-match-p special-re str i)
                                          full-len)))
                     (when (< i next-hit)
                       (unless run-start (setq run-start i))
                       (setq i (min next-hit len))))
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

;;;; Pull parser: Cursor and block batches

(oclosure-define (djot-parser (:predicate djot-parser-p))
  "Pull parser cursor for a Djot document.
Consume events with `djot-parser-next', `funcall', or `djot-render-html'."
  ctx blocks state)

(defsubst djot--ir-next-top (blocks idx)
  "Return the index in BLOCKS after the top-level IR block starting at IDX."
  (1+ (or (djot--ir-end-idx (aref blocks idx)) idx)))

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

(defun djot--emit-remaining-blocks (pstate)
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

;;;; Pull parser: Footnote queue and event delivery

(cl-defstruct (djot--fn (:type vector) (:copier nil)
                        (:constructor djot--make-fn))
  "Footnote reference queue and numbering state shared with HTML."
  queue numbers next-num tail)

(defsubst djot--footnote-state (pstate)
  "Return PSTATE's footnote queue and numbering state, creating it on demand."
  (or (djot--pstate-footnotes pstate)
      (setf (djot--pstate-footnotes pstate)
            (djot--make-fn
             :queue nil :numbers (make-hash-table :test #'equal :size 8)
             :next-num 1 :tail nil))))

(defun djot--record-footnote-ref (pstate label)
  "Record footnote reference LABEL in cursor state PSTATE if not seen yet."
  (let* ((fn-state (djot--footnote-state pstate))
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
          (push '(start footnote-section nil nil) events))
        (push (list 'start 'footnote-item nil (list :label label :num num))
              events)
        (let ((before events))
          (when (and body (> (length body) 0))
            (setq events (djot--emit-ir-range
                          body 0 (length body) ctx events nil)))
          (when (eq before events)
            (push '(start paragraph nil nil) events)
            (push '(end paragraph) events)))
        (push '(end footnote-item) events)
        (setf (djot--fn-queue state) (cdr queue))
        (unless (cdr queue) (setf (djot--fn-tail state) nil))
        (setf (djot--fn-next-num state) (1+ num))
        (nreverse events)))))

(defun djot--parser-refill (pstate &optional batch-lines)
  "Fill the empty event queue of cursor state PSTATE with one batch.
A batch holds top-level blocks or one footnote item.
With BATCH-LINES, budget 64 characters per estimated line.  Always
finish the current top-level block, even if it exceeds the budget."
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
     (t (setf (djot--pstate-phase pstate) 'done)))))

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

;;;; Public parsing API

(defsubst djot--plain-string (str)
  "Return STR without text properties, avoiding a copy when already plain."
  (if (and (> (length str) 0)
           (or (text-properties-at 0 str)
               (next-property-change 0 str)))
      (substring-no-properties str)
    str))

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
Pass the parser to `djot-parser-next', `funcall', or `djot-render-html'."
  (unless (stringp str)
    (signal 'wrong-type-argument (list 'stringp str)))
  (let ((case-fold-search nil))
    (djot--make-parser (djot--plain-string str))))

;;;###autoload
(defun djot-parser-next (parser)
  "Consume one read-only event from PARSER, or return nil at EOF.
PARSER is a cursor returned by `djot-parser-create'.  At EOF, repeated
calls return nil.  Events and their payloads may share storage."
  (unless (djot-parser-p parser)
    (signal 'wrong-type-argument (list 'djot-parser-p parser)))
  (funcall parser))

;;;###autoload
(defun djot-parse (str)
  "Return the read-only events for Djot string STR in document order.
Container events have the forms (start KIND ATTRS PROPS) and (end KIND).
Text is (str TEXT).  Referenced notes follow the body in order of
first reference.  Return nil when the source produces no events."
  (let* ((case-fold-search nil)
         (parser (djot-parser-create str))
         (pstate (djot-parser--state parser))
         (events (nreverse (djot--emit-remaining-blocks pstate))))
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

(provide 'djot)
;;; djot.el ends here
