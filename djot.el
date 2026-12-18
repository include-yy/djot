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
  "Create a `djot--observer' oclosure with optional callbacks."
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
  "Report reference in TEXT[BEG..END) with SMAP and event CELL to REF-FN."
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
  "Lookup char-table for Djot attribute identifiers and bare values.")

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

(defsubst djot--trim-ws (str)
  "Trim leading and trailing ASCII whitespace from STR."
  (let ((len (length str)))
    (if (= len 0)
        str
      (let ((s 0)
            (e len))
        (while (and (< s len) (djot--ws-char-p (aref str s)))
          (setq s (1+ s)))
        (while (and (> e s) (djot--ws-char-p (aref str (1- e))))
          (setq e (1- e)))
        (if (and (= s 0) (= e len))
            str
          (substring str s e))))))

(defun djot--normalize-ref (str)
  "Normalize reference label STR (trim and collapse internal whitespace)."
  (let ((trimmed (djot--trim-ws str)))
    (if (or (string-search "  " trimmed)
            (string-search "\n" trimmed)
            (string-search "\t" trimmed)
            (string-search "\r" trimmed))
        (let* ((len (length trimmed))
               (parts nil) (pos 0) (start 0))
          (while (< pos len)
            (if (djot--ws-char-p (aref trimmed pos))
                (progn
                  (when (> pos start)
                    (push (substring trimmed start pos) parts))
                  (push " " parts)
                  (while (and (< pos len) (djot--ws-char-p (aref trimmed pos)))
                    (setq pos (1+ pos)))
                  (setq start pos))
              (setq pos (1+ pos))))
          (when (> pos start)
            (push (substring trimmed start pos) parts))
          (apply #'concat (nreverse parts)))
      trimmed)))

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
  "Replace the value in CELL, accumulating classes for a single join."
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

(defun djot--parse-attrs-at (str pos &optional lim source replay)
  "Parse one attribute group at POS in STR, bounded by LIM.
For block attributes SOURCE supplies continuation lines.  For inline
attributes REPLAY can record the region already scanned inside a
comment or quoted value.  If parsing fails, do not reinterpret braces
in that region as new attributes.
Return (ATTRS . END-POS) on success or nil on failure."
  (let ((len (or lim (length str))))
    (when (and (< pos len) (= (aref str pos) ?\{))
      (let ((i (1+ pos)) attrs comment done)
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
            (when replay (setcdr replay (min len (1+ i))))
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
                   (stop (djot--attr-ident-end str start len))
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
                      (when replay (setcdr replay (or (cdr quoted) len)))
                      (when quoted
                        (when source
                          (setq str (djot--attr-src-current-line source)
                                len (length str)))
                        (setq value (car quoted) i (cdr quoted))))
                  (setq i (djot--attr-ident-end str (1+ stop) len))
                  (when (> i (1+ stop))
                    (setq value (substring str (1+ stop) i))))))
              (if value
                  (setq attrs (djot--attrs-add attrs key value))
                (setq str nil))))))
        (when done
          (cons (djot--attrs-alist attrs) i))))))

(defsubst djot--explicit-group-p (str pos group)
  "Does attribute candidate GROUP at POS in STR form an explicit pair?
A key may start with _ or -, but {_a=b_} and {-a=b-} are markup."
  (let ((first (aref str (1+ pos))))
    (and (memq first '(?_ ?-))
         (= first (aref str (- (cdr group) 2))))))

(defun djot--more-attrs (str first end &optional block)
  "Extend FIRST with adjacent attributes in STR up to END.
Only a BLOCK can take an explicit delimiter pair as attributes."
  (let ((groups (list (car first)))
        (pos (cdr first))
        next)
    (while (and (< pos end) (= (aref str pos) ?\{)
                (setq next (djot--parse-attrs-at str pos end))
                (or block (not (djot--explicit-group-p str pos next))))
      (push (car next) groups)
      (setq pos (cdr next)))
    (cons (djot--finish-attrs groups) pos)))

(defsubst djot--parse-consecutive-attrs (str pos &optional lim replay)
  "Parse adjacent groups at POS in STR up to LIM.
Pass REPLAY to the first attempt.  A later invalid group is tried
separately after the valid prefix has been consumed."
  (let ((end (or lim (length str))))
    (when (and (< pos end) (= (aref str pos) ?\{))
      (let ((first (djot--parse-attrs-at str pos end nil replay)))
        (when (and first (not (djot--explicit-group-p str pos first)))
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
If PARTIAL, an odd run of backslashes escapes the first space at EOF."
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

(defun djot--thematic-break-p (line &optional start end)
  "Return non-nil if LINE[START..END) is a Djot thematic break (3+ `-' or `*')."
  (let ((len (or end (length line)))
        (i (or start 0))
        (cnt 0)
        (ok t))
    (while (and ok (< i len))
      (let ((c (aref line i)))
        (cond
         ((or (= c ?-) (= c ?*))
          (setq cnt (1+ cnt) i (1+ i)))
         ((djot--hspace-p c)
          (setq i (1+ i)))
         (t
          (setq ok nil)))))
    (and ok (>= cnt 3))))

(defun djot--heading-bounds (str start end)
  "Match a Djot heading in STR[START..END) without allocating text.
Return (LEVEL TEXT-BEG . TEXT-END) or nil."
  (let ((i (djot--scan-hspace str start end)))
    (when (and (< i end) (eq (aref str i) ?#))
      (let ((hstart i))
        (while (and (< i end) (eq (aref str i) ?#))
          (setq i (1+ i)))
        (let ((level (- i hstart)))
          (when (or (eq i end) (djot--hspace-p (aref str i)))
            (setq i (djot--scan-hspace str i end))
            (cons level (cons i (djot--trim-end-hspace str i end)))))))))

(defun djot--heading-match (line &optional start end)
  "Match a Djot heading on LINE[START..END).  Return (LEVEL . TEXT) or nil."
  (when-let* ((b (djot--heading-bounds line (or start 0)
                                       (or end (length line)))))
    (let ((tb (cadr b)) (te (cddr b)))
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
                ;; Backtick fences exclude backticks from the info token.
                (while (and ok (< k stop))
                  (let ((c (aref line k)))
                    (if (or (djot--hspace-p c) (and (= ch ?`) (= c ?`)))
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
         ((eq cls 'bullet) (or (null next) (eq next ?\s)))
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
                       (or (eq after limit) (eq (aref line after) ?\s)))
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
          (when (or (eq p1 len) (eq (aref line p1) ?\s))
            (if pred-only
                t
              (let ((marker (cond ((eq fc ?-) "-") ((eq fc ?*) "*") (t "+"))))
                (if (and (<= (+ pos 5) len)
                         (eq (aref line p1) ?\s)
                         (eq (aref line (+ pos 2)) ?\[)
                         (let ((tc (aref line (+ pos 3))))
                           (or (eq tc ?\s) (eq tc ?x) (eq tc ?X)))
                         (eq (aref line (+ pos 4)) ?\])
                         (or (eq (+ pos 5) len) (eq (aref line (+ pos 5)) ?\s)))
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
          (when (or (eq p1 len) (eq (aref line p1) ?\s))
            (if pred-only
                t
              (vector 'definition ":" nil nil indent
                      (min len (+ pos 2))
                      nil nil))))
         (t (djot--ordered-marker-match line pos indent pred-only len)))))))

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
  (let ((pos start) (ok t))
    (while (and ok (< pos end))
      (let ((c (aref line pos)))
        (cond
         ((= c ?\\)
          (setq pos (+ pos 2))
          (when (> pos end) (setq ok nil)))
         ((= c ?`)
          (let ((next (djot--table-code-end line pos end)))
            (if (and next (<= next end))
                (setq pos next)
              (setq ok nil))))
         (t (setq pos (1+ pos))))))
    ok))

(defun djot--table-separator-alignments (line start end)
  "Return alignments for the separator between START and END in LINE."
  (let ((i start) aligns (ok t))
    (while (and ok (< i end))
      (let* ((bar (string-search "|" line i))
             (left (= (aref line i) ?:))
             (right (and (> bar i) (= (aref line (1- bar)) ?:)))
             (beg (if left (1+ i) i))
             (stop (if right (1- bar) bar)))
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
    (and ok (nreverse aligns))))

(defsubst djot--slice-table-cell (s seg lim)
  "Extract trimmed table cell slice S[SEG..LIM), preserving trailing `\\ '."
  (let ((start (djot--scan-hspace s seg lim))
        (end (djot--trim-end-hspace s seg lim)))
    ;; Preserve a single trailing space when preceded by `\'
    (when (and (< end lim) (> end start)
               (= (aref s (1- end)) ?\\)
               (= (aref s end) ?\s))
      (setq end (1+ end)))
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
           (te (djot--trim-end-hspace joined ts jlen)))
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

(defun djot--split-table-cells (line start end escaped
                                     &optional with-maps base)
  "Split LINE between START and END at unescaped pipes.
ESCAPED means the row contains backslashes and has already been
checked for a visible closing pipe.  When WITH-MAPS is non-nil,
return ((TEXT . SMAP) ...) offset by BASE."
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
                       (e (djot--trim-end-hspace line s hit)))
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
          (setq i (djot--table-code-end line hit end escaped)))
         ((and (< (1+ hit) end) (= (aref line (1+ hit)) ?|))
          (if with-maps
              (progn
                (when (> hit seg) (push (cons seg hit) parts))
                (push (cons (1+ hit) (+ hit 2)) parts))
            (when (> hit seg) (push (substring line seg hit) parts))
            (push "|" parts))
          (setq i (+ hit 2) seg i))
         (t (setq i (1+ hit))))))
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
          (let* ((sep (and (memq (aref line start) '(?- ?:))
                           (djot--table-separator-alignments line start end)))
                 (escaped (djot--find-char line ?\\ start (1+ end))))
            (cond
             (sep (cons 'sep sep))
             ;; Validation skips every escaped character.  Cell splitting
             ;; unescapes only pipes, so backslashes need a separate check.
             ((or (not escaped) (djot--table-end-visible-p line start end))
              (let ((cells (djot--split-table-cells
                            line start end escaped with-maps base)))
                (and cells (cons 'row cells)))))))))))

(defun djot--link-def-match (line &optional start end)
  "Match a Djot link reference definition `[label]: url' in LINE[START..END).
Return (LABEL . URL) or nil."
  (let* ((len (or end (length line)))
         (i (djot--scan-hspace line (or start 0) len)))
    ;; Must start with `[', not `[^' (footnote definition)
    (when (and (< (+ i 2) len)
               (= (aref line i) ?\[)
               (/= (aref line (1+ i)) ?^))
      (let ((close (djot--find-char line ?\] (1+ i) len)))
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
                (cons (djot--normalize-ref (substring line (1+ i) close))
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
      (let ((close (djot--find-char line ?\] (+ i 2) len)))
        (when (and close (> close (+ i 2))
                   (< (1+ close) len) (= (aref line (1+ close)) ?:))
          (let ((body (+ close 2)))
            (when (or (= body len) (djot--hspace-p (aref line body)))
              (cons (djot--normalize-ref (substring line (+ i 2) close))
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
  kind marker style start tight disambig-line disambig-char)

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
  label direct nested links pos)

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
  src len cstack cdepth leaf line-no next-pos headings used-ids
  same-line-frames note-depth multibyte-p no-lf observer)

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

(defsubst djot--cstack-active-div (cstack depth)
  "Return the innermost `div' index in CSTACK[1..DEPTH) without crossing quotes.
Return -1 when no such `div' is active."
  (let ((k (1- depth))
        (found -1))
    (while (and (> k 0) (< found 0))
      (let ((fk (djot--cframe-kind (aref cstack k))))
        (cond ((eq fk 'div) (setq found k))
              ((eq fk 'blockquote) (setq k 0))))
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

(defsubst djot--div-closer-p (str pos end width)
  "Can STR[POS..END) close a containing div of WIDTH colons?"
  (and width (< pos end) (= (aref str pos) ?:)
       (let ((fence (djot--div-fence-match str pos end)))
         (and fence (string-empty-p (cadr fence)) (>= (car fence) width)))))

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
      (when (= k end) k))))

(defun djot--match-prefix-on-line (src line-beg line-end cstack cdepth)
  "Match CSTACK[1..CDEPTH) prefixes on SRC[LINE-BEG..LINE-END).
Return resulting column offset, or nil if any physical container mismatches."
  (let ((col line-beg) (ci 1) (ok t))
    (while (and ok (< ci cdepth))
      (let* ((cf (aref cstack ci))
             (k (djot--cframe-kind cf)))
        (cond
         ((or (eq k 'div) (eq k 'list)) nil)
         ((eq k 'blockquote)
          (let ((next (djot--quote-content-start src col line-end)))
            (if next (setq col next) (setq ok nil))))
         (t
          (let ((fpos (djot--scan-hspace src col line-end))
                (need (djot--cframe-min-indent cf)))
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
                     src pos lend cstack cdepth))
               (div-idx (djot--cstack-active-div cstack cdepth))
               (div-width (and (>= div-idx 0)
                               (djot--cframe-extra (aref cstack div-idx)))))
          (when (and col (< col lend) (= (aref src col) ?\s))
            (let ((fpos (djot--scan-hspace src col lend)))
              (when (and (< fpos lend)
                         (not (and div-width
                                   (djot--div-closer-p
                                    src fpos lend div-width))))
                (let ((line (substring src col lend)))
                  (setf (djot--attr-src-next-pos source) after
                        (djot--attr-src-current-line source)
                        line))))))))))

(defun djot--try-block-attrs-src (src fpos line-end next-pos cstack cdepth)
  "Read standalone block attribute groups at SRC[FPOS..LINE-END).
Advance NEXT-POS across space-indented continuations matching CSTACK[1..CDEPTH).
Return (ATTRS FINAL-NEXT-POS . FINAL-END) or nil."
  (let* ((trimmed-end (djot--trim-end-hspace src fpos line-end))
         (slen (length src))
         (line (substring src fpos trimmed-end))
         (source (and (< next-pos slen)
                      (djot--make-attr-src src next-pos line
                                           (cons cstack cdepth))))
         (res (djot--parse-attrs-at line 0 nil source)))
    (when res
      (let ((final-next next-pos)
            (final-end line-end))
        (when (and source (/= (djot--attr-src-next-pos source) next-pos))
          (setq final-next (djot--attr-src-next-pos source)
                line (djot--attr-src-current-line source)
                final-end (if (and (> final-next 0)
                                   (= (aref src (1- final-next)) ?\n))
                              (let ((e (1- final-next)))
                                (if (and (> e 0) (= (aref src (1- e)) ?\r))
                                    (1- e) e))
                            final-next)))
        (let ((end-ws (djot--trim-end-hspace line 0 (length line))))
          (when (< (cdr res) end-ws)
            (setq res (djot--more-attrs line res end-ws t)))
          (when (= (cdr res) end-ws)
            (cons (car res) (cons final-next final-end))))))))

(defun djot--block-line-kind (str pos end)
  "Classify nonblank STR[POS..END) for lazy continuation and heading checks.
Return `paragraph', `caption', `container', a code fence match, or nil."
  (let ((ch (aref str pos)) match)
    (cond
     ((and (memq ch '(?` ?~)) (setq match (djot--code-fence-match str pos end)))
      match)
     ((or (and (memq ch '(?- ?*)) (djot--thematic-break-p str pos end))
          (and (= ch ?:) (djot--div-fence-match str pos end))
          (and (= ch ?|) (djot--table-row-p str pos end))
          (and (= ch ?\{)
               (let* ((te (djot--trim-end-hspace str pos end))
                      (res (djot--parse-attrs-at str pos te)))
                 (when res
                   (when (< (cdr res) te)
                     (setq res (djot--more-attrs str res te t)))
                   (= (cdr res) te))))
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

(defun djot--slice-map-pos (smap pos)
  "Map 0-based logical offset POS through SMAP to a 0-based raw source offset.
SMAP is a value returned by `djot--slice-map-create'."
  (cond
   ((integerp smap) (+ smap pos))
   ((vectorp smap)
    (let* ((n (length smap))
           (lo 0)
           (hi (1- n))
           (seg nil))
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
          (djot--slice-map-pos smap end))))

(defun djot--slice-map-end (smap text end)
  "Map exclusive logical END in TEXT through SMAP after trailing whitespace."
  (while (and (> end 0) (djot--ws-char-p (aref text (1- end))))
    (setq end (1- end)))
  (and (> end 0) (1+ (djot--slice-map-pos smap (1- end)))))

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

;;;; Pass 1 State Machine: Open/Close Leaves & Containers

(defsubst djot--pass1-in-note-p (bs)
  "Return non-nil if the current Pass 1 stack is inside a footnote definition."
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

(defun djot--pass1-reserve-id (bs attrs)
  "Reserve explicit ID from ATTRS in BS's used-ids when in document scope."
  (when (and attrs (not (djot--pass1-in-note-p bs)))
    (when-let* ((id (cdr (assoc "id" attrs))))
      (puthash id 1 (djot--bstate-used-ids bs)))))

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
  "Finalize and emit the active leaf in BS, clearing `leaf'."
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
           (raw-sl (djot--leaf-slices leaf))
           (slices (if (cdr raw-sl) (nreverse raw-sl) raw-sl)))
      (unless (eq kind 'term)
        (djot--pass1-note-def-beg cf abeg))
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
           (unless (djot--pass1-in-note-p bs)
             ;; Match historical scoping: top-level and div headings resolve
             ;; IDs and implicit forward links in Pass 1; blockquote/list
             ;; headings resolve in Pass 2 unless nested under a definition.
             (let ((in-doc-or-div t)
                   (cs (djot--bstate-cstack bs))
                   (k (1- (djot--bstate-cdepth bs))))
               (while (and in-doc-or-div (> k 0))
                 (unless (eq (djot--cframe-kind (aref cs k)) 'div)
                   (setq in-doc-or-div nil))
                 (setq k (1- k)))
               (when in-doc-or-div
                 (push ir (djot--bstate-headings bs)))))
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
         (let* ((owner (djot--pass1-note-owner bs))
                (scope (djot--cframe-extra owner))
                (links (or (djot--fn-scope-links scope)
                           (setf (djot--fn-scope-links scope)
                                 (make-hash-table :test #'equal :size 4))))
                (ld (djot--leaf-extra leaf))
                (label (djot--link-def-leaf-label ld))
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
                               :meta label))
           (djot--cframe-touch-end cf end)))))))

(defun djot--pass1-merge-notes (src-table dst-table &optional overwrite obs)
  "Merge footnote entries from SRC-TABLE into DST-TABLE.
When OVERWRITE is nil, only fill missing keys."
  (when src-table
    (maphash (lambda (key val)
               (when (or overwrite (not (gethash key dst-table)))
                 (djot--obs-def obs dst-table key src-table nil)
                 (puthash key val dst-table)))
             src-table)))

(defun djot--pass1-bubble-notes (oscope table obs)
  "Bubble nested footnote TABLE into OSCOPE's nested bucket in O(1) if empty."
  (when table
    (let ((nested (djot--fn-scope-nested oscope)))
      (if (or (null nested) (zerop (hash-table-count nested)))
          (setf (djot--fn-scope-nested oscope) table)
        (djot--pass1-merge-notes table nested nil obs)))))

(defun djot--pass1-close-frame (bs &optional div-close-beg div-close-end)
  "Pop and finalize the innermost open container frame in BS."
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
              (direct (or (djot--fn-scope-direct oscope)
                          (setf (djot--fn-scope-direct oscope)
                                (make-hash-table :test #'equal :size 4))))
              (obs (djot--bstate-observer bs)))
         (djot--obs-def obs direct label (djot--bstate-src bs)
                        (djot--fn-scope-pos cscope))
         (puthash label body direct)
         (djot--pass1-bubble-notes
          oscope (djot--fn-scope-direct cscope) obs)
         (djot--pass1-bubble-notes
          oscope (djot--fn-scope-nested cscope) obs)
         ;; Emit a source-only footnote-def marker in parent's output stream.
         (let ((pout (djot--cframe-out parent))
               (nbeg (djot--fn-scope-pos cscope))
               (sbody (djot--cframe-same-line-body cf)))
           (djot--ir-push
            pout (djot--make-ir :kind 'footnote-def
                                :beg nbeg :end end
                                :body-beg sbody
                                :meta label))))))
    (when parent
      (djot--cframe-touch-end parent end))))

(defun djot--pass1-unwind-to (bs target-depth)
  "Close active leaf and unwind BS's container stack down to TARGET-DEPTH."
  (djot--pass1-close-leaf bs)
  (while (> (djot--bstate-cdepth bs) target-depth)
    (djot--pass1-close-frame bs)))

(defun djot--pass1-clear-same-line (bs)
  "Clear same-line marker metadata after finishing the current input line."
  (when-let* ((frames (djot--bstate-same-line-frames bs)))
    (dolist (cf frames)
      (setf (djot--cframe-same-line-col cf) nil))
    (setf (djot--bstate-same-line-frames bs) nil)))

(defun djot--pass1-open-list-item (bs list-cf lm fpos line-end col)
  "Open a new `list-item' inside LIST-CF for marker LM at FPOS..LINE-END."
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

(defun djot--pass1-list-compatible-p (list-cf lm line-no)
  "Return non-nil if list marker LM can continue open LIST-CF on LINE-NO.
When single-letter Roman/alpha disambiguation triggers, update LIST-CF."
  (let* ((lmeta (djot--cframe-extra list-cf))
         (kind (djot--list-meta-kind lmeta))
         (style (djot--list-meta-style lmeta))
         (saw-blank (djot--cframe-blank-seen list-cf)))
    (when (and (eq (djot--lm-kind lm) kind)
               (<= (djot--lm-indent lm) (djot--cframe-indent list-cf))
               (string= (djot--lm-marker lm) (djot--list-meta-marker lmeta)))
      (cond
       ((not (eq kind 'ordered)) t)
       ((eq (djot--lm-style lm) style) t)
       ;; Single Roman letter continuing an alphabetic list without blank.
       ((and (not saw-blank)
             (memq style '(lower-alpha upper-alpha))
             (eq (djot--lm-style lm)
                 (if (eq style 'lower-alpha) 'lower-roman 'upper-roman))
             (= (length (djot--lm-inner lm)) 1))
        t)
       ;; Single-letter Roman first item disambiguated by consecutive alpha
       ;; on the immediately following line with identical indent.
       ((and (eql line-no (djot--list-meta-disambig-line lmeta))
             (not saw-blank)
             (= (djot--lm-indent lm) (djot--cframe-indent list-cf))
             (memq style '(lower-roman upper-roman))
             (eq (djot--lm-style lm)
                 (if (eq style 'lower-roman) 'lower-alpha 'upper-alpha))
             (= (length (djot--lm-inner lm)) 1)
             (= (aref (djot--lm-inner lm) 0)
                (1+ (djot--list-meta-disambig-char lmeta))))
        (let* ((new-style (if (eq style 'lower-roman)
                              'lower-alpha 'upper-alpha))
               (ch (djot--list-meta-disambig-char lmeta))
               (new-start (1+ (- ch (if (eq new-style 'lower-alpha) ?a ?A)))))
          (setf (djot--list-meta-style lmeta) new-style
                (djot--list-meta-start lmeta) new-start
                (djot--list-meta-disambig-line lmeta) nil)
          t))))))

(defun djot--pass1-open-list (bs cf match fpos col line-end)
  "Open a new `list' container and first item for MATCH in CF.
Return the new column offset after the item marker."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (out (djot--cframe-out cf))
         ;; Same-line list inside a footnote-def uses the note's stripped base.
         (eff-col (or (and (eq (djot--cframe-kind cf) 'footnote-def)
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
         (dline (and roman1 (1+ (djot--bstate-line-no bs))))
         (dchar (and roman1 (aref inner 0)))
         (lmeta (djot--make-list-meta
                 :kind lm-kind :marker lm-marker :style lm-style
                 :start lm-start :tight t
                 :disambig-line dline :disambig-char dchar))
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

(defsubst djot--pass1-try-open-list (bs cf src fpos col line-end)
  "Try opening a new list at SRC[COL..LINE-END) (first nonblank at FPOS).
Return the new body column if a list opened, or nil."
  (when (djot--list-plausible-p src fpos nil line-end)
    (when-let* ((match (djot--list-marker-match src nil col line-end)))
      (djot--pass1-open-list bs cf match fpos col line-end))))

(defun djot--pass1-open-code (bs cf match fpos col line-end
                                 &optional def-term-p)
  "Open a fenced code leaf in BS for MATCH at FPOS..LINE-END.
When DEF-TERM-P is non-nil, open directly as a definition body without
consuming pending attributes and add one column of base indent."
  (let* ((ap (unless def-term-p (djot--pass1-consume-attrs cf)))
         (sbase (or (and (memq (djot--cframe-kind cf)
                               '(list-item footnote-def))
                         (djot--cframe-same-line-base cf))
                    col))
         (findent (+ (- fpos sbase) (if def-term-p 1 0))))
    (unless def-term-p
      (setf (djot--cframe-prev-table cf) nil))
    (setf (djot--bstate-leaf bs)
          (djot--make-leaf
           'code fpos line-end line-end (car ap) nil
           (djot--make-code-leaf (nth 0 match) (nth 1 match) (nth 2 match)
                                 findent)
           nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-footnote (bs cf match fpos col line-end)
  "Open a `footnote-def' container in BS for MATCH and return its body column."
  (djot--pass1-consume-attrs cf)
  (setf (djot--cframe-prev-table cf) nil)
  (let* ((indent (- fpos col))
         (body (cdr match))
         (scope (djot--make-fn-scope :label (car match) :pos fpos))
         (nf (djot--make-cframe
              :kind 'footnote-def :indent indent :min-indent (1+ indent)
              :same-line-col col :same-line-body body
              :out (cons 0 nil) :last-end line-end :extra scope)))
    (djot--cstack-push bs nf)
    (setf (djot--bstate-note-depth bs) (1+ (djot--bstate-note-depth bs)))
    (push nf (djot--bstate-same-line-frames bs))
    body))

(defun djot--pass1-open-div (bs cf match fpos line-end)
  "Open a `div' container in BS for fence MATCH at FPOS..LINE-END."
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
  "Open a `blockquote' container in BS at FPOS..LINE-END with BODY start."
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

(defun djot--pass1-open-def-term (bs cf src fpos col line-end)
  "Open a definition list term (or empty term + code fence) at FPOS in BS."
  (let ((fc (aref src fpos))
        match)
    (if (and (or (eq fc ?`) (eq fc ?~))
             (setq match (djot--code-fence-match src col line-end)))
        (progn
          (djot--ir-push
           (djot--cframe-out cf)
           (djot--make-ir :kind 'term :beg fpos :end fpos :meta nil))
          (djot--pass1-start-def-body cf fpos)
          (djot--pass1-open-code bs cf match fpos col line-end t))
      (let ((te (djot--trim-end-hspace src fpos line-end)))
        (setf (djot--bstate-leaf bs)
              (djot--make-leaf
               'term fpos line-end nil nil (list (cons fpos te))))))))

(defun djot--pass1-open-attr (bs cf match fpos)
  "Record parsed block attribute MATCH at FPOS onto CF and advance BS."
  (let ((attrs (car match))
        (new-next (cadr match))
        (final-end (cddr match)))
    (djot--pass1-reserve-id bs attrs)
    (unless (djot--cframe-pending-attrs-beg cf)
      (setf (djot--cframe-pending-attrs-beg cf) fpos))
    (push (cons fpos final-end) (djot--cframe-pending-attr-spans cf))
    (push attrs (djot--cframe-pending-attrs cf))
    (setf (djot--bstate-next-pos bs) new-next)))

(defun djot--pass1-open-heading (bs cf match fpos line-end)
  "Open a heading leaf from MATCH at FPOS..LINE-END in BS."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (level (car match))
         (tb (cadr match))
         (te (cddr match))
         (nested-p (not (eq (djot--cframe-kind cf) 'doc))))
    (setf (djot--cframe-prev-table cf) nil
          (djot--bstate-leaf bs)
          (djot--make-leaf
           'heading fpos line-end tb (car ap)
           (when (< tb te) (list (cons tb te)))
           (djot--make-heading-leaf level nested-p)
           nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-link-def (bs cf match fpos col line-end)
  "Open a link-definition leaf from MATCH at FPOS..LINE-END in BS."
  (let ((ap (djot--pass1-consume-attrs cf)))
    (setf (djot--cframe-prev-table cf) nil
          (djot--bstate-leaf bs)
          (djot--make-leaf
           'link-def fpos line-end fpos (car ap) nil
           (djot--make-link-def-leaf (car match) (cdr match) (- fpos col))
           nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-caption (bs cf body-beg fpos line-end)
  "Open a table caption (or orphan caption) leaf at FPOS..LINE-END in BS."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (tbl (djot--cframe-prev-table cf)))
    (setf (djot--bstate-leaf bs)
          (djot--make-leaf
           (if tbl 'caption 'orphan-caption)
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
  "Open a pipe table leaf starting at FPOS..LINE-END in BS."
  (let* ((ap (djot--pass1-consume-attrs cf))
         (entry (cons (cons fpos line-end)
                      (when (djot--bstate-multibyte-p bs)
                        (substring src fpos line-end)))))
    (setf (djot--cframe-prev-table cf) nil
          (djot--bstate-leaf bs)
          (djot--make-leaf
           'table fpos line-end nil (car ap) nil
           (list entry) nil (cadr ap) (cddr ap)))))

(defun djot--pass1-open-blocks (bs col line-end)
  "Open new containers and/or leaf blocks in BS starting at COL up to LINE-END."
  (let ((src (djot--bstate-src bs))
        (done nil))
    (while (and (not done) (null (djot--bstate-leaf bs)))
      (let ((fpos (djot--scan-hspace src col line-end)))
        (if (>= fpos line-end)
            (setq done t)
          (let* ((cf (djot--cstack-top bs))
                 (fc (aref src fpos))
                 (dinfo (and (eq (djot--cframe-kind cf) 'list-item)
                             (djot--cframe-extra cf)))
                 match)
            (if (and dinfo (eq (djot--def-item-state dinfo) 'term))
                (progn
                  (djot--pass1-open-def-term bs cf src fpos col line-end)
                  (setq done t))
              (let ((tag (and (< fc 128) (aref djot--block-starter-table fc)))
                    (opened nil))
                (pcase tag
                  ('code
                   (when (setq match (djot--code-fence-match src col line-end))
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
                     (djot--pass1-open-heading bs cf match fpos line-end)
                     (setq opened t done t)))
                  ('bracket
                   (cond
                    ((setq match (djot--link-def-match src col line-end))
                     (djot--pass1-open-link-def bs cf match fpos col line-end)
                     (setq opened t done t))
                    ((setq match (djot--footnote-def-match src col line-end))
                     (setq col (djot--pass1-open-footnote
                                bs cf match fpos col line-end)
                           opened t))))
                  ('colon
                   (cond
                    ((setq match (djot--div-fence-match src col line-end))
                     (djot--pass1-open-div bs cf match fpos line-end)
                     (setq opened t done t))
                    ((setq match (djot--pass1-try-open-list
                                  bs cf src fpos col line-end))
                     (setq col match opened t))))
                  ('caption
                   (when (setq match (djot--caption-start src fpos line-end))
                     (djot--pass1-open-caption bs cf match fpos line-end)
                     (setq opened t done t)))
                  ('quote
                   (when (setq match (djot--quote-content-start
                                      src col line-end))
                     (djot--pass1-open-blockquote bs cf match fpos line-end)
                     (setq col match opened t)))
                  ('rule-or-list
                   (cond
                    ((djot--thematic-break-p src col line-end)
                     (djot--pass1-open-thematic-break cf fpos line-end)
                     (setq opened t done t))
                    ((setq match (djot--pass1-try-open-list
                                  bs cf src fpos col line-end))
                     (setq col match opened t))))
                  ('table
                   (when (djot--table-row-p src fpos line-end)
                     (djot--pass1-open-table bs cf src fpos line-end)
                     (setq opened t done t)))
                  ('list
                   (when (setq match (djot--pass1-try-open-list
                                      bs cf src fpos col line-end))
                     (setq col match opened t))))
                ;; Fallback: Paragraph (kept inline on the hot path).
                (unless opened
                  (let* ((ap (djot--pass1-consume-attrs cf))
                         (single-p (and (eq (djot--cframe-kind cf) 'list-item)
                                        (djot--cframe-same-line-col cf)
                                        (not (djot--list-plausible-p
                                              src fpos t line-end)))))
                    (setf (djot--cframe-prev-table cf) nil
                          (djot--bstate-leaf bs)
                          (djot--make-leaf
                           'paragraph fpos line-end nil (car ap)
                           (list (cons fpos line-end)) nil single-p
                           (cadr ap) (cddr ap)))
                    (setq done t)))))))))))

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
            (djot--pass1-start-def-body top pos)))))
    (let ((i 1))
      (while (< i cdepth)
        (let ((cf (aref cstack i)))
          (when (eq (djot--cframe-kind cf) 'list-item)
            (setf (djot--cframe-blank-seen cf) t)))
        (setq i (1+ i))))))

(defun djot--pass1-note-item-blanks (bs item-cols line-end)
  "Update tightness for matched `list-item' frames that saw a prior blank.
ITEM-COLS is a list of (ITEM-INDEX . COL-AFTER-ITEM) recorded during Step 1."
  (let ((src (djot--bstate-src bs))
        (cstack (djot--bstate-cstack bs)))
    (dolist (pair item-cols)
      (let* ((idx (car pair))
             (icol (cdr pair))
             (item (aref cstack idx)))
        (when (djot--cframe-blank-seen item)
          (setf (djot--cframe-blank-seen item) nil)
          (let ((fpos (djot--scan-hspace src icol line-end)))
            (if (and (< fpos line-end)
                     (djot--list-plausible-p src fpos nil line-end)
                     (djot--list-marker-match src t icol line-end))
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
        ((or 'paragraph 'caption 'orphan-caption)
         ;; Reserve explicit IDs on attribute-shaped lines inside paragraphs.
         (when (and (= (aref src fpos) ?\{) (not (djot--pass1-in-note-p bs)))
           (when-let* ((group (djot--parse-consecutive-attrs
                               src fpos line-end)))
             (djot--pass1-reserve-id bs (car group))))
         (djot--leaf-append-slice leaf fpos line-end t)
         (setf (djot--leaf-end leaf) line-end
               (djot--leaf-single-item-p leaf) nil)
         (djot--cframe-touch-end cf line-end)
         t)
        ('term
         (let ((te (djot--trim-end-hspace src fpos line-end)))
           (djot--leaf-append-slice leaf fpos te t)
           (setf (djot--leaf-end leaf) line-end)
           (djot--cframe-touch-end cf line-end)
           t))
        ('heading
         (let* ((hl (djot--leaf-extra leaf))
                (level (djot--heading-leaf-level hl))
                (hm (and (= (aref src fpos) ?#)
                         (djot--heading-bounds src fpos line-end)))
                (slice
                 (cond
                  ((and hm (= (car hm) level)) (cdr hm))
                  ((and (not hm)
                        (eq (djot--block-line-kind src fpos line-end)
                            'paragraph))
                   (cons fpos (djot--trim-end-hspace src fpos line-end))))))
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
  "If stack top in BS is an open `list', try opening a sibling item.
Return the new body column if a sibling opened, `closed' if the list
closed, or nil if the stack top is not a `list'."
  (when (and (> (djot--bstate-cdepth bs) 1)
             (eq (djot--cframe-kind (djot--cstack-top bs)) 'list))
    (let* ((lcf (djot--cstack-top bs))
           (lm (and (djot--list-plausible-p src fpos nil line-end)
                    (djot--list-marker-match src nil col line-end))))
      (if (and lm (djot--pass1-list-compatible-p
                   lcf lm (djot--bstate-line-no bs)))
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
         (active-div -1)
         (item-cols nil)
         (hit-indented-blank nil))
    ;; Step 1: Match open containers from outermost to innermost.
    (while (and ok (< ci cdepth))
      (let* ((cf (aref cstack ci))
             (k (djot--cframe-kind cf)))
        (cond
         ((eq k 'div)
          (setq active-div ci ci (1+ ci)))
         ((eq k 'list)
          (setq ci (1+ ci)))
         ((eq k 'blockquote)
          (let ((next (djot--quote-content-start src col line-end)))
            (if next
                (setq col next active-div -1 ci (1+ ci))
              (setq ok nil))))
         (t ;; list-item or footnote-def
          (let ((fpos (djot--scan-hspace src col line-end)))
            (if (eq fpos line-end)
                (setq col line-end hit-indented-blank t
                      ci (1+ ci))
              (let ((need (djot--cframe-min-indent cf)))
                (if (>= (- fpos col) need)
                    (progn
                      (setq col (+ col need))
                      (when (eq k 'list-item)
                        (push (cons ci col) item-cols))
                      (setq ci (1+ ci)))
                  (setq ok nil)))))))))
    (let* ((all-matched (eq ci cdepth))
           (leaf (djot--bstate-leaf bs))
           (fpos (djot--scan-hspace src col line-end))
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
             (let ((sb (if hit-indented-blank line-end col)))
               (djot--leaf-append-slice
                leaf sb line-end (zerop (djot--code-leaf-indent cl)))
               (setf (djot--leaf-end leaf) line-end)
               (djot--cframe-touch-end (djot--cstack-top bs) line-end)))))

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

        ;; Case D: Mismatched container on a nonblank line — check lazy cont.
        ((and (not all-matched)
              leaf
              (memq (djot--leaf-kind leaf)
                    '(paragraph heading caption orphan-caption term))
              (not (and (>= active-div 0)
                        (djot--div-closer-p
                         src fpos line-end
                         (djot--cframe-extra (aref cstack active-div)))))
              (eq (djot--block-line-kind src fpos line-end) 'paragraph))
         (let ((k (djot--leaf-kind leaf)))
           (push (cons fpos (if (memq k '(heading term))
                                (djot--trim-end-hspace src fpos line-end)
                              line-end))
                 (djot--leaf-slices leaf))
           (when (eq k 'heading)
             (setf (djot--heading-leaf-multiline (djot--leaf-extra leaf)) t))
           (setf (djot--leaf-end leaf) line-end
                 (djot--leaf-single-item-p leaf) nil)
           (djot--cframe-touch-end (djot--cstack-top bs) line-end)))

        ;; Case E: Normal nonblank processing (unwind mismatches first).
        (t
         (unless all-matched
           (djot--pass1-unwind-to bs ci))
         ;; Update tightness on surviving matched list-items that saw blanks.
         (when item-cols
           (djot--pass1-note-item-blanks bs item-cols line-end))
         ;; If unwinding exposed an open `list', try matching a sibling item.
         (let ((res (and (> (djot--bstate-cdepth bs) 1)
                         (eq (djot--cframe-kind (djot--cstack-top bs)) 'list)
                         (djot--pass1-try-list-sibling
                          bs src col fpos line-end))))
           (if (integerp res)
               (djot--pass1-open-blocks bs res line-end)
             ;; Reuse active-div from Step 1 unless a list frame just closed.
             (let ((top-div (if (eq res 'closed)
                                (djot--cstack-active-div
                                 cstack (djot--bstate-cdepth bs))
                              active-div)))
               (if (and (>= top-div 0)
                        (eq (aref src fpos) ?:)
                        (djot--div-closer-p
                         src fpos line-end
                         (djot--cframe-extra (aref cstack top-div))))
                   (progn
                     (djot--pass1-unwind-to bs (1+ top-div))
                     (djot--pass1-close-frame bs fpos line-end))
                 (unless (djot--pass1-try-leaf-cont bs col fpos line-end)
                   (djot--pass1-open-blocks bs col line-end)))))))))
    (when (djot--bstate-same-line-frames bs)
      (djot--pass1-clear-same-line bs))))

(defun djot--resolve-pass1-headings (headings ctx)
  "Resolve reversed HEADINGS after Pass 1 reserves all IDs and explicit links."
  (let ((used-ids (djot--ctx-used-ids ctx))
        (links (djot--ctx-links ctx)))
    (dolist (ir (nreverse headings))
      (let* ((hm (djot--ir-meta ir))
             (htext (djot--heading-meta-text hm))
             (joined (if (cdr (djot--heading-meta-slices hm))
                         (string-replace "\n" " " htext)
                       htext))
             (raw (djot--heading-without-notes joined))
             (explicit-id (djot--heading-meta-explicit-id hm))
             (title (if (and (not explicit-id)
                             (string-match-p "[[*_`{}~^<\\'\"]" raw))
                        (djot--heading-id-text raw ctx)
                      raw))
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
                   ;; Unindented non-attr continuation of top-level paragraph.
                   ((and (eq (djot--leaf-kind leaf) 'paragraph)
                         (not (eq c ?\{)))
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
      (when (> (hash-table-count nested) 0)
        (djot--pass1-merge-notes nested notes nil observer)))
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
    (djot--obs-block (djot--ctx-observer ctx)
                     (if (string-prefix-p "=" info) 'raw-block 'code-block)
                     (djot--ir-beg ir) (djot--ir-end ir)
                     (djot--ir-body-beg ir) (djot--ir-close-beg ir))
    (if (string-prefix-p "=" info)
        (cons (list 'raw-block (substring info 1) body) events)
      (push (if (and (null attrs) (string-empty-p info))
                '(start code-block (:lang "" :attrs nil))
              (list 'start 'code-block (list :lang info :attrs attrs)))
            events)
      (unless (string-empty-p body)
        (push (list 'str body) events))
      (cons '(end code-block) events))))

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
         (smap (and (djot--obs-inline-active-p obs)
                    (djot--slice-map-create slices)))
         (inlines (djot--parse-inlines text ctx nil nil smap))
         (explicit-id (cdr (assoc "id" attrs)))
         (known-id (and (not explicit-id) (djot--heading-meta-id hm)))
         (registered (and known-id (not (djot--heading-meta-multiline hm))
                          (eq (caar inlines) 'str) (null (cdr inlines))))
         (plain (unless registered (djot--events-plain-text inlines)))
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
    (cons '(end heading) (nconc (nreverse inlines) events))))

(defun djot--emit-table-ir (src ir ctx events)
  "Emit table IR node (with optional caption) onto reversed EVENTS."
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
      (when (and obs (djot--observer--on-block obs))
        (dolist (span (djot--ir-attr-spans cap))
          (djot--obs-block obs 'attributes (car span) (cdr span))))
      (djot--obs-block obs 'caption (djot--ir-beg cap) (djot--ir-end cap)
                       (djot--ir-body-beg cap))
      (let* ((cmeta (djot--ir-meta cap))
             (cslices (djot--text-meta-slices cmeta)))
        (when cslices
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
                                                   nil nil nil nil smap))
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
             (setq events (djot--push-inlines text ctx events
                                              nil nil nil nil smap))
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
  "Return the index after the complete top-level IR block starting at IDX."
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
         (start-beg (and (< cursor total)
                         (djot--ir-beg (aref blocks cursor))))
         (emitted nil))
    (if (not char-budget)
        (while (and (< cursor total) (not emitted))
          (let* ((next (djot--ir-next-top blocks cursor))
                 (before events))
            (setq events (djot--emit-ir-range blocks cursor next ctx events
                                              pstate)
                  cursor next)
            (unless (eq events before) (setq emitted t))))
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
          (djot--pstate-events pstate) events)))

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

;;;; Inline Parser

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
         (`(left-single-quote) "\u2018")
         (`(right-single-quote) "\u2019")
         (`(left-double-quote) "\u201c")
         (`(right-double-quote) "\u201d")
         (`(ellipses) "\u2026")
         (`(en-dash) "\u2013")
         (`(em-dash) "\u2014")
         (_ "")))
     events "")))

;; Body HTML renders "hi" as “hi”.  For !["hi"](u), `djot--push-image'
;; uses hi as the alt text.  For ["hi"][], `djot--reference-start' looks
;; up hi while the link still displays “hi”.  Both derive their plain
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

(defun djot--label-content (children &optional stop labels)
  "Read reversed CHILDREN up to STOP, reusing nested text from LABELS.
A cached end cell maps to (TEXT . REST), skipping the entire nested
reference.  Consume only entries inside this label."
  (let (parts)
    (while (not (eq children stop))
      (let ((cached (and labels (gethash children labels))))
        (if cached
            (progn
              ;; The parent will cache its own text for the next level.
              ;; Siblings outside this slice still need their entries.
              (remhash children labels)
              (push (car cached) parts)
              (setq children (cdr cached)))
          (let ((piece (djot--label-piece (pop children))))
            (when piece (push piece parts))))))
    (if (cdr parts) (apply #'concat parts) (or (car parts) ""))))

(defun djot--heading-id-text (text ctx)
  "Read the visible characters of formatted heading TEXT using CTX."
  (djot--label-content
   (djot--push-inlines text ctx nil nil nil nil 'reference)))

(defun djot--find-matching-backticks (str pos count &optional lim)
  "Find matching run of exactly COUNT backticks in STR after POS (up to LIM).
Return index of closing run or nil."
  (let ((len (or lim (length str)))
        (i pos)
        (found nil)
        hit)
    (while (and (< i len) (not found)
                (setq hit (string-search "`" str i))
                (< hit len))
      (setq i (1+ hit))
      (while (and (< i len) (eq (aref str i) ?`))
        (setq i (1+ i)))
      (when (eq (- i hit) count)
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

(defconst djot--autolink-re
  (concat "<\\([a-zA-Z][a-zA-Z0-9+.-]*:[^ \t\n<>]+"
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

(defsubst djot--quote-can-open-p (quote-char prev next)
  "Whether QUOTE-CHAR between PREV and NEXT can open a smart quote pair.
A single quote after most punctuation is an apostrophe, even at the
start of a formatted slice."
  (and next (not (djot--ws-char-p next))
       (or (eq quote-char ?\")
           (null prev)
           (memq prev '(?\s ?\t ?\r ?\n ?\" ?' ?- ?\( ?\[)))))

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
      (_ events))))

(defun djot--flush-chunks (run-start end-pos str chunks events)
  "Flush non-empty CHUNKS and optional RUN-START..END-POS onto EVENTS."
  (when (and run-start (< run-start end-pos))
    (push (substring str run-start end-pos) chunks))
  (cons (list 'str (if (cdr chunks)
                       (apply #'concat (nreverse chunks))
                     (car chunks)))
        events))

(defmacro djot--flush-text (run-start end-pos str chunks events)
  "Flush pending literal slice RUN-START..END-POS and CHUNKS into EVENTS."
  `(cond
    (,chunks
     (setq ,events (djot--flush-chunks ,run-start ,end-pos ,str ,chunks ,events)
           ,run-start nil
           ,chunks nil))
    (,run-start
     (when (< ,run-start ,end-pos)
       (push (list 'str (substring ,str ,run-start ,end-pos)) ,events))
     (setq ,run-start nil))))

(defun djot--parse-inlines (str ctx &optional start end smap)
  "Return inline events for STR[START..END) using CTX and optional SMAP."
  (nreverse (djot--push-inlines str ctx nil nil start end nil smap)))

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

(defun djot--reference-start (ctx image label attrs)
  "Resolve LABEL in CTX and return a link or IMAGE opener with ATTRS."
  (let* ((key (djot--normalize-ref label))
         (entry (and (not (string-empty-p key))
                     (gethash key (djot--ctx-links ctx))))
         (attrs (djot--attrs-merge (cdr entry) attrs))
         (meta (cond ((not image) (list :href (car entry) :attrs attrs))
                     (entry (list :src (car entry) :attrs attrs))
                     (t (list :src nil :reference key :attrs attrs)))))
    (list 'start (if image 'image 'link) meta)))

(defsubst djot--push-math (text display attrs events)
  "Push math TEXT and its delimiters onto reversed EVENTS.
DISPLAY selects display math.  Attach ATTRS to its opener."
  (let ((opener (if display
                    '(start display-math nil)
                  '(start inline-math nil))))
    (push (if attrs (list 'start (cadr opener) attrs) opener) events)
    (push (list 'str text) events)
    (cons (if display '(end display-math) '(end inline-math)) events)))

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

(defsubst djot--raw-format-end (str pos limit)
  "Return the position after a {=format} suffix at POS in STR before LIMIT."
  (when (and (< (+ pos 3) limit)
             (= (aref str pos) ?\{) (= (aref str (1+ pos)) ?=))
    (let ((i (+ pos 2)))
      (while (and (< i limit) (djot--raw-format-char-p (aref str i)))
        (setq i (1+ i)))
      (and (> i (+ pos 2)) (< i limit) (= (aref str i) ?\}) (1+ i)))))

(defsubst djot--read-verbatim (str open limit events pairs &optional in-fn smap)
  "Read backticks at OPEN in STR using PAIRS and return (EVENTS . NEXT).
Only a closed run can carry a raw format or attributes.  An unmatched
opener consumes the remainder of the slice up to LIMIT."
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
         (when-let* ((group (gethash after pairs)))
           (vector 'span nil (car group) (cdr group))))))))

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

(defun djot--finish-reference (pending events ctx labels nested)
  "Resolve PENDING after pushing its closing event onto EVENTS.
PENDING is (CELL . ATTRS).  CELL is the private list tail reserved
for the opener.  Replace its car using CTX, leaving shared events
intact.  When NESTED in another implicit reference, cache the raw
text and return the updated LABELS."
  (let* ((cell (car pending))
         (text (djot--label-content (cdr events) cell labels))
         (image (eq (cadar events) 'image)))
    (setcar cell (djot--reference-start ctx image text (cdr pending)))
    (when nested
      (unless labels (setq labels (make-hash-table :test #'eq)))
      (puthash events (cons text (cdr cell)) labels)
      labels)))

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

(defsubst djot--hardbreak-end (str pos end terminated)
  "Return the resume position for a hard break at POS in STR before END.
TERMINATED means a physical newline was stripped while splitting lines.
Keep the EOF break for a bare backslash or one followed by a tab."
  (let ((i (1+ pos)))
    (while (and (< i end) (djot--hspace-p (aref str i)))
      (setq i (1+ i)))
    (cond
     ((eq i end)
      (and (or terminated (eq i (1+ pos)) (eq (aref str (1+ pos)) ?\t)) end))
     ((eq (aref str i) ?\n) (1+ i)))))

(defun djot--read-math (str pos end pairs &optional in-fn smap)
  "Read math at POS in STR before END, consulting PAIRS for attributes.
Return [text display attrs next].
An unmatched run leaves the dollar sign literal and the backticks free
to start a separate verbatim span."
  (let* ((next (1+ pos))
         (display (and (< next end) (= (aref str next) ?$)))
         (open (if display (1+ next) next))
         (body open))
    (while (and (< body end) (= (aref str body) ?`))
      (setq body (1+ body)))
    (let* ((width (- body open))
           (close (and (> width 0)
                       (djot--find-matching-backticks str body width end))))
      (when close
        (let* ((after (+ close width))
               (group (djot--inline-attrs str after end pairs)))
          (djot--obs-inline in-fn smap (if display 'display-math 'inline-math)
                            str pos (or (cdr group) after) body close)
          (vector (djot--slice-verbatim str body close) display
                  (car group) (or (cdr group) after)))))))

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

(defconst djot--pair-re
  "[]\\`<[{_*^~'\"]\\|[=+-]}\\|:[a-zA-Z0-9_+-]"
  "Possible delimiters and starts of opaque inline tokens.")

(defconst djot--destination-pair-re (concat djot--pair-re "\\|[()]")
  "Include parentheses while checking a provisional destination.")

(defun djot--pair-code-end (str open end)
  "Skip the verbatim run at OPEN in STR, up to END."
  (let ((i (1+ open)))
    (while (and (< i end) (eq (aref str i) ?`)) (setq i (1+ i)))
    (let* ((width (- i open))
           (close (djot--find-matching-backticks str i width end)))
      (if close
          (let ((next (+ close width)))
            (or (djot--raw-format-end str next end) next))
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

(cl-defstruct (djot--resume (:type vector) (:constructor nil) (:copier nil))
  "Recovered HTML render state [CURSOR CLOSERS TIGHT]."
  cursor closers tight)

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
  "Handle closing `)' at I in STR for delimiter index state ST."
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
  ;; _ and - can also begin keys, as in a{_lang=en}.  Keep
  ;; the marker pending, but skip the complete group once.
  (let* ((heads (djot--pidx-heads st))
         (marker (or (djot--delimiter-event-pair next)
                     (memq next '(?' ?\"))))
         (group (and (or (not marker) (memq next '(?_ ?-)))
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
          (?` (setq after (djot--pair-code-end str i end)))
          (?<
           (when (djot--match-autolink str i end)
             (let* ((tail (match-end 0))
                    ;; Stop at the end of this autolink, even in a long
                    ;; series of URLs inside an unfinished label.
                    (close (and (djot--pidx-brackets st)
                                (string-match-p "[]>]" str i))))
               (unless (and close (< (1+ close) tail)
                            (djot--label-suffix-p str close end))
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
  str ctx beg len pairs unbraced i run-start chunks events
  child-start child-end child-closer child-resume
  run-gaps deferred in-fn ref-fn smap)

(cl-defstruct (djot--iframe
               (:type vector) (:copier nil)
               (:constructor djot--make-iframe
                             (closer resume beg len in-gap
                                     label-kind deferred active-gaps)))
  "Saved enclosing inline slice frame on `djot--push-inlines' stack."
  closer resume beg len in-gap label-kind deferred active-gaps)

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
  "Cache a successful brace check for STR in ST.
On failure the caller builds the index, so neither path scans twice."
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
      (let* ((pairs (djot--istate-pairs st))
             (end-pos (1+ close))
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
         (simple (and (not (djot--istate-pairs st))
                      (djot--inline-unbraced-p st str)
                      (djot--plain-close str start len ?\])))
         (leaf (and simple (djot--plain-label-suffix str (1+ simple) len)))
         ;; A later ] may still acquire a suffix.  Only commit once the
         ;; entire leaf is recognized.
         (close (cond
                 (leaf simple)
                 ((or (djot--istate-pairs st)
                      (let ((rb (string-search "]" str start)))
                        (and rb (< rb len))))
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
     ((and note (not image))
      (djot--flush-text run-start i str chunks events)
      (let ((group (djot--inline-attrs str after len pairs)))
        (djot--obs-inline in-fn smap 'footnote-ref str i (or (cdr group) after)
                          (1+ start) close)
        (unless (eq label-kind 'image)
          (let ((key (djot--normalize-ref (substring str (1+ start) close))))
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

(defun djot--inline-read-brace (st in-gap label-kind i run-start chunks events)
  "Handle braced delimiter, inline comment, or trailing attributes in ST."
  (let* ((str (djot--istate-str st))
         (beg (djot--istate-beg st))
         (len (djot--istate-len st))
         (marker (and (< (1+ i) len) (aref str (1+ i))))
         (pair (djot--delimiter-event-pair marker))
         (entry (or (and (not (djot--istate-pairs st)) (not pair)
                         (djot--parse-consecutive-attrs str i len))
                    (and (or (djot--istate-pairs st)
                             (memq marker '(?' ?\"))
                             (let ((rb (string-search "}" str (1+ i))))
                               (and rb (< rb len))))
                         (djot--inline-pair-at st str i beg len))))
         (braced-close (and pair (integerp entry) entry))
         (trailing-attrs (and (consp entry) entry))
         (in-fn (djot--istate-in-fn st))
         (smap (djot--istate-smap st)))
    (cond
     ;; A whole multiline comment without block indentation remains literal.
     ((and trailing-attrs (eq marker ?%) (not in-gap)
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
      ;; Escapes and comments can join several fragments in one str event.
      ;; Only the last can own attributes.
      (let ((tail (when chunks
                    (if (and run-start (< run-start i))
                        (- i run-start)
                      (length (car chunks))))))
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
    (st frames ref-depth label-kind beg i len active-gaps in-gap)
  "Push a pending child slice from ST onto FRAMES and enter it."
  `(when-let* ((closer (and ,st (djot--istate-child-closer ,st))))
     (let ((cstart (djot--istate-child-start ,st))
           (cend (djot--istate-child-end ,st))
           (cresume (djot--istate-child-resume ,st))
           (deferred (djot--istate-deferred ,st))
           (run-gaps (djot--istate-run-gaps ,st)))
       (setf (djot--istate-child-closer ,st) nil
             (djot--istate-deferred ,st) nil
             (djot--istate-run-gaps ,st) nil)
       (push (djot--make-iframe closer cresume ,beg ,len ,in-gap
                                ,label-kind deferred ,active-gaps)
             ,frames)
       (when deferred (setq ,ref-depth (1+ ,ref-depth)))
       (cond ((eq (cadr closer) 'image) (setq ,label-kind 'image))
             ((and deferred (not ,label-kind))
              (setq ,label-kind 'reference)))
       (setq ,beg cstart ,i cstart ,len cend
             ,active-gaps run-gaps ,in-gap nil)
       (setf (djot--istate-beg ,st) ,beg
             (djot--istate-len ,st) ,len))))

(defmacro djot--inline-exit-frame
    (st frames ctx ref-depth labels events beg i len
        active-gaps in-gap label-kind)
  "Close the top frame of FRAMES, advancing to the next run-gap or resuming."
  `(let* ((fr (car ,frames))
          (closer (djot--iframe-closer fr))
          (reference (djot--iframe-deferred fr)))
     (push closer ,events)
     (when reference
       (setq ,ref-depth (1- ,ref-depth)
             ,labels (djot--finish-reference
                      reference ,events ,ctx ,labels (> ,ref-depth 0))))
     ;; A run stays on its frame until all inner pairs close.
     (while (and ,active-gaps (not (car ,active-gaps)))
       (push closer ,events)
       (pop ,active-gaps))
     (if ,active-gaps
         (let ((gap (pop ,active-gaps)))
           (setq ,beg (car gap) ,i ,beg ,len (cdr gap) ,in-gap t))
       (pop ,frames)
       (setq ,i (djot--iframe-resume fr)
             ,beg (djot--iframe-beg fr)
             ,len (djot--iframe-len fr)
             ,in-gap (djot--iframe-in-gap fr)
             ,label-kind (djot--iframe-label-kind fr)
             ,active-gaps (djot--iframe-active-gaps fr)))
     (when ,st
       (setf (djot--istate-beg ,st) ,beg
             (djot--istate-len ,st) ,len))))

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
             in-gap active-gaps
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
                                 str i len (and terminated (not frames))))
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
                              str i len events (and st (djot--istate-pairs st))
                              in-fn smap)))
                 (setq events (car result) i (cdr result))))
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
                djot--inline-read-brace in-gap label-kind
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
           st frames ref-depth label-kind beg i len active-gaps in-gap)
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
             active-gaps in-gap label-kind)))
        (cond
         (chunks
          (setq events (djot--flush-chunks run-start len str chunks events)))
         ((and run-start (< run-start len))
          (push (list 'str (if (and (eq run-start 0) (eq len full-len))
                               str
                             (substring str run-start len)))
                events)))
        events)))))

;;;; Pull Parser API (Lazy Block-by-Block)

(oclosure-define (djot-parser (:predicate djot-parser-p))
  "Pull parser cursor for a Djot document.
Consume events with `djot-parser-next', `funcall', or `djot-events-to-html'."
  src ctx blocks state)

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
        (setf (djot--fn-queue state) (cdr queue))
        (unless (cdr queue) (setf (djot--fn-tail state) nil))
        (setf (djot--fn-next-num state) (1+ num))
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
        (nreverse events)))))

(defun djot--parser-refill (parser &optional batch-lines)
  "Fill PARSER's empty event queue with one block or footnote item.
With BATCH-LINES, read complete blocks covering roughly that many lines."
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
    (oclosure-lambda (djot-parser (src src) (ctx ctx) (blocks blocks)
                                  (state state))
        ()
      (djot--pstate-next state))))

;;;###autoload
(defun djot-parser-create (str)
  "Return a fresh callable Pull parser for the Djot source string STR.
Parse blocks, definitions and heading IDs now, then expand inlines on demand.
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

;;;; HTML Renderer

(defsubst djot--escape-html-str (str)
  "Return STR with `&', `<', and `>' escaped as HTML entities."
  ;; Three 1-byte `string-search' calls hit C `memchr' directly on UTF-8 bytes
  ;; without decoding multibyte characters in the regex engine.
  (when (string-search "&" str)
    (setq str (string-replace "&" "&amp;" str)))
  (when (string-search "<" str)
    (setq str (string-replace "<" "&lt;" str)))
  (when (string-search ">" str)
    (setq str (string-replace ">" "&gt;" str)))
  str)

(defsubst djot--escape-attr-str (str)
  "Return STR with `&', `<', `>', and `\"' escaped for HTML attributes."
  (when (string-search "&" str)
    (setq str (string-replace "&" "&amp;" str)))
  (when (string-search "<" str)
    (setq str (string-replace "<" "&lt;" str)))
  (when (string-search ">" str)
    (setq str (string-replace ">" "&gt;" str)))
  (when (string-search "\"" str)
    (setq str (string-replace "\"" "&quot;" str)))
  str)

(defsubst djot--push-attr (attr out)
  "Push one escaped HTML attribute ATTR onto reversed list OUT."
  (cons "\"" (cons (djot--escape-attr-str (cdr attr))
                   (cons "=\"" (cons (car attr) (cons " " out))))))

(defun djot--push-attrs (attrs out)
  "Push attribute alist ATTRS as HTML attributes onto reversed list OUT."
  (dolist (attr attrs out)
    (setq out (djot--push-attr attr out))))

(defconst djot--heading-bare-open-tags
  ["" "<h1>" "<h2>" "<h3>" "<h4>" "<h5>" "<h6>"]
  "Pre-built bare opening heading tags indexed by level.")

(defconst djot--heading-open-tags
  ["" "<h1" "<h2" "<h3" "<h4" "<h5" "<h6"]
  "Pre-built opening heading tag prefixes indexed by level.")

(defconst djot--heading-close-tags
  ["" "</h1>\n" "</h2>\n" "</h3>\n" "</h4>\n" "</h5>\n" "</h6>\n"]
  "Pre-built closing heading tags indexed by level.")

(defmacro djot--push-open-tag (out bare-tag prefix attrs &optional suffix)
  "Push BARE-TAG when ATTRS is nil, else PREFIX + ATTRS + SUFFIX onto OUT."
  `(if ,attrs
       (setq ,out (cons ,(or suffix ">")
                        (djot--push-attrs ,attrs (cons ,prefix ,out))))
     (push ,bare-tag ,out)))

(defconst djot--html-batch-lines 32
  "Target lines per HTML refill, rounded up to a complete block.
Batches amortize setup across short blocks in a streaming render.")

(defmacro djot--next-html-event (cursor parser)
  "Pop an event from CURSOR, drawing another batch from PARSER if present."
  `(if ,cursor
       (pop ,cursor)
     (when ,parser
       (djot--parser-refill ,parser djot--html-batch-lines)
       (let ((queue (djot--pstate-events ,parser)))
         (when queue
           (setf (djot--pstate-events ,parser) nil)
           (setq ,cursor (cdr queue))
           (car queue))))))

(defun djot--push-note-reference (event numbers parser out)
  "Push a footnote reference EVENT onto OUT, numbering in NUMBERS.
When rendering a live PARSER, also enqueue the note for the footer.
Keep the first anchor's generated ID for backlinks.  A separate user
ID goes on its superscript.  Later anchors need no generated ID."
  (let* ((label (cadr event))
         (attrs (nth 2 event))
         (seen (gethash label numbers))
         (num (or seen (1+ (hash-table-count numbers))))
         (target (format "fnref%d" num))
         user-id)
    (push "<a" out)
    (unless seen
      (if parser (djot--record-footnote-ref parser label)
        (puthash label num numbers))
      (push " id=\"" out)
      (push target out)
      (push "\"" out))
    (push (format " href=\"#fn%d\" role=\"doc-noteref\"" num) out)
    (dolist (attr attrs)
      (pcase (downcase (car attr))
        ((or "href" "role") nil)
        ("id"
         (unless (or (equal (cdr attr) target)
                     (equal (cdr attr) (format "fn%d" num)))
           (if seen (setq out (djot--push-attr attr out))
             (setq user-id attr))))
        (_ (setq out (djot--push-attr attr out)))))
    (push "><sup" out)
    (when (and (not seen) user-id)
      (setq out (djot--push-attr user-id out)))
    (cons "</sup></a>" (cons (number-to-string num) (cons ">" out)))))

(defun djot--push-image (meta cursor parser out)
  "Push an img tag for META onto OUT and return (CURSOR . OUT).
Read children in document order, refilling from PARSER as needed.
Nested images contribute their description to the outer alt text."
  (let ((depth 1) pieces event)
    (while (and (> depth 0) (setq event (djot--next-html-event cursor parser)))
      (pcase (car event)
        ('start (when (eq (cadr event) 'image) (setq depth (1+ depth))))
        ('end (when (eq (cadr event) 'image) (setq depth (1- depth))))
        (_ (let ((piece (djot--label-piece event)))
             (when piece (push piece pieces))))))
    (let* ((src (plist-get meta :src))
           ;; An unresolved named reference gets only its explicit attrs.
           ;; A reference with an empty name still gets alt text.
           (defaults (when (or src (equal (plist-get meta :reference) ""))
                       (let ((alt
                              (cons "alt" (apply #'concat (nreverse pieces)))))
                         (if src (list alt (cons "src" src)) (list alt))))))
      (setq out (cons ">" (djot--push-attrs
                           (djot--attrs-merge defaults (plist-get meta :attrs))
                           (cons "<img" out))))))
  (cons cursor out))

(defsubst djot--html-list-tag (kind)
  "Return the HTML tag shared by list rendering and Pull resume for KIND."
  (pcase kind ('definition 'dl) ('ordered 'ol) (_ 'ul)))

(defun djot--push-list-open (meta out)
  "Push the list opener for META onto OUT and return (TAG . OUT)."
  (let* ((attrs (plist-get meta :attrs))
         (kind (plist-get meta :kind))
         (tag (djot--html-list-tag kind)))
    (pcase tag
      ('dl
       (djot--push-open-tag out "<dl>\n" "<dl" attrs ">\n"))
      ('ol
       (let ((start (plist-get meta :start))
             (type (pcase (plist-get meta :style)
                     ('lower-alpha '(("type" . "a")))
                     ('upper-alpha '(("type" . "A")))
                     ('lower-roman '(("type" . "i")))
                     ('upper-roman '(("type" . "I"))))))
         (when (and start (not (eq start 1)))
           (setq attrs (djot--attrs-merge
                        attrs (list (cons "start" (number-to-string start))))))
         (when type (setq attrs (djot--attrs-merge attrs type)))
         (djot--push-open-tag out "<ol>\n" "<ol" attrs ">\n")))
      ((guard (eq kind 'task))
       (if attrs
           (setq out (cons ">\n"
                           (djot--push-attrs
                            (djot--attrs-merge
                             (list (cons "class" "task-list")) attrs)
                            (cons "<ul" out))))
         (push "<ul class=\"task-list\">\n" out)))
      (_ (djot--push-open-tag out "<ul>\n" "<ul" attrs ">\n")))
    (cons tag out)))

(defsubst djot--html-cell-tag (meta)
  "Return the HTML tag for a table cell with META."
  (if (plist-get meta :head) 'th 'td))

(defsubst djot--cell-open-string (tag align)
  "Return the opening HTML string for table cell TAG and ALIGN."
  (if (eq tag 'th)
      (pcase align
        ('left "<th style=\"text-align: left;\">")
        ('center "<th style=\"text-align: center;\">")
        ('right "<th style=\"text-align: right;\">")
        (_ "<th>"))
    (pcase align
      ('left "<td style=\"text-align: left;\">")
      ('center "<td style=\"text-align: center;\">")
      ('right "<td style=\"text-align: right;\">")
      (_ "<td>"))))

(defun djot--push-link-open (meta out)
  "Push a link opener for META onto OUT."
  (let ((href (plist-get meta :href))
        (attrs (plist-get meta :attrs)))
    (cond
     (attrs
      (when href
        (setq attrs (djot--attrs-merge (list (cons "href" href)) attrs)))
      (djot--push-open-tag out "<a>" "<a" attrs)
      out)
     (href
      (cons "\">" (cons (djot--escape-attr-str href) (cons "<a href=\"" out))))
     (t (cons "<a>" out)))))

(defun djot--push-note-end (num out)
  "Push the backlink for NUM and close the footnote item onto OUT."
  (let ((backlink (format (concat "<a href=\"#fnref%d\""
                                  " role=\"doc-backlink\">\u21a9\ufe0e</a>")
                          num)))
    (cond
     ((null out)
      (list "</p>\n</li>\n" backlink "<p>"))
     ((equal (car out) "</p>\n")
      (cons "</p>\n</li>\n" (cons backlink (cdr out))))
     (t
      ;; Collect at most 5 trailing characters across pieces (for raw HTML).
      (let ((p out) (need 5) taken matched)
        (while (and p (> need 0))
          (let* ((s (car p)) (n (length s)))
            (push s taken)
            (setq need (- need n) p (cdr p))))
        (when (<= need 0)
          (let* ((joined (apply #'concat taken))
                 (len (length joined)))
            (when (string-suffix-p "</p>\n" joined)
              (setq out (if (> len 5)
                            (cons (substring joined 0 (- len 5)) p)
                          p)
                    matched t))))
        (if matched
            (cons "</p>\n</li>\n" (cons backlink out))
          (cons "</p>\n</li>\n" (cons backlink (cons "<p>" out)))))))))

(defsubst djot--html-ends-newline-p (out)
  "Return non-nil if reversed output list OUT ends with a newline."
  (let ((p out) found)
    (while (and p (not found))
      (let* ((s (car p)) (n (length s)))
        (if (> n 0)
            (setq found (if (eq (aref s (1- n)) ?\n) 'yes 'no))
          (setq p (cdr p)))))
    (eq found 'yes)))

(defun djot--html-resume (batch cursor)
  "Recover HTML state for the unread tail CURSOR of Pull BATCH.
Return [cursor close-stack tight-item-depth].  Whole blocks fit in
one batch, so the openers needed here all belong to this batch."
  (let ((tight 0) (images 0) closers)
    (while (and batch (not (eq batch cursor)))
      (let* ((ev (pop batch)) (kind (cadr ev)) (meta (nth 2 ev)))
        (pcase (car ev)
          ('start
           (pcase kind
             ('heading (push (plist-get meta :level) closers))
             ('footnote-item (push (plist-get meta :num) closers))
             ('table-cell (push (djot--html-cell-tag meta) closers))
             ('list (push (djot--html-list-tag (plist-get meta :kind)) closers))
             ('list-item
              (when (plist-get meta :tight) (setq tight (1+ tight))))
             ('image (setq images (1+ images)))))
          ('end
           (pcase kind
             ((or 'heading 'footnote-item 'table-cell 'list) (pop closers))
             ('list-item (when (> tight 0) (setq tight (1- tight))))
             ('image (setq images (1- images))))))))
    ;; An image is emitted at its opener.  Its description contributes
    ;; only to alt text, including any nested images.
    (while (and cursor (> images 0))
      (pcase (pop cursor)
        (`(start image ,_) (setq images (1+ images)))
        ('(end image) (setq images (1- images)))))
    (vector cursor closers tight)))

(defun djot--push-section-open (meta out)
  "Push a `<section>' opener for attribute alist META onto OUT."
  (if (and meta (null (cdr meta)) (string= (caar meta) "id"))
      (cons "\">\n" (cons (djot--escape-attr-str (cdar meta))
                          (cons "<section id=\"" out)))
    (djot--push-open-tag out "<section>\n" "<section" meta ">\n")
    out))

(defun djot--push-heading-open (meta out)
  "Push a heading opener for plist META onto OUT; return (LEVEL . OUT)."
  (let ((lvl (plist-get meta :level))
        (attrs (plist-get meta :attrs)))
    (if (and (null attrs) (<= lvl 6))
        (push (aref djot--heading-bare-open-tags lvl) out)
      (push (if (<= lvl 6)
                (aref djot--heading-open-tags lvl)
              (format "<h%d" lvl))
            out)
      (when attrs (setq out (djot--push-attrs attrs out)))
      (push ">" out))
    (cons lvl out)))

(defsubst djot--heading-close-string (lvl)
  "Return the closing heading tag string for level LVL."
  (if (<= lvl 6)
      (aref djot--heading-close-tags lvl)
    (format "</h%d>\n" lvl)))

(defun djot--push-code-block-open (meta out)
  "Push `<pre><code>' opener for code-block plist META onto OUT."
  (let ((lang (plist-get meta :lang))
        (attrs (plist-get meta :attrs)))
    (if (and (null attrs) (or (null lang) (string-empty-p lang)))
        (cons "<pre><code>" out)
      (djot--push-open-tag out "<pre>" "<pre" attrs)
      (if (and lang (not (string-empty-p lang)))
          (cons "\">" (cons (djot--escape-attr-str lang)
                            (cons "<code class=\"language-" out)))
        (cons "<code>" out)))))

(defsubst djot--list-item-open-string (task)
  "Return the opening `<li>' string for TASK."
  (pcase task
    ('checked
     "<li>\n<input disabled=\"\" type=\"checkbox\" checked=\"\"/>\n")
    ('unchecked
     "<li>\n<input disabled=\"\" type=\"checkbox\"/>\n")
    (_ "<li>\n")))

(defsubst djot--list-close-string (tag)
  "Return the closing list tag string for TAG (`ul', `ol', or `dl')."
  (pcase tag
    ('ul "</ul>\n")
    ('ol "</ol>\n")
    (_ "</dl>\n")))

(defun djot--push-math-open (meta display-p out)
  "Push an inline or display math opener for attribute alist META onto OUT."
  (if meta
      (let* ((cls (if display-p "math display" "math inline"))
             (delim (if display-p ">\\[" ">\\("))
             (a (djot--attrs-merge (list (cons "class" cls)) meta)))
        (cons delim (djot--push-attrs a (cons "<span" out))))
    (cons (if display-p
              "<span class=\"math display\">\\["
            "<span class=\"math inline\">\\(")
          out)))

(eval-and-compile
  (defconst djot--html-simple-tags
    '((emphasis    "<em>"           "<em"         nil   "</em>")
      (strong      "<strong>"       "<strong"     nil   "</strong>")
      (code        "<code>"         "<code"       nil   "</code>")
      (span        "<span>"         "<span"       nil   "</span>")
      (blockquote  "<blockquote>\n" "<blockquote" ">\n" "</blockquote>\n")
      (div         "<div>\n"        "<div"        ">\n" "</div>\n")
      (table       "<table>\n"      "<table"      ">\n" "</table>\n")
      (caption     "<caption>"      "<caption"    nil   "</caption>\n")
      (mark        "<mark>"         "<mark"       nil   "</mark>")
      (insert      "<ins>"          "<ins"        nil   "</ins>")
      (delete      "<del>"          "<del"        nil   "</del>")
      (superscript "<sup>"          "<sup"        nil   "</sup>")
      (subscript   "<sub>"          "<sub"        nil   "</sub>"))
    "Simple HTML tags: (TAG BARE-OPEN ATTR-PREFIX SUFFIX CLOSE).")

  (defconst djot--html-fixed-opens
    '((term             . "<dt>")
      (definition       . "<dd>\n")
      (table-row        . "<tr>\n")
      (footnote-section . "<section role=\"doc-endnotes\">\n<hr>\n<ol>\n"))
    "Fixed HTML opening strings for attribute-free containers.")

  (defconst djot--html-fixed-closes
    '((link             . "</a>")
      (section          . "</section>\n")
      (code-block       . "</code></pre>\n")
      (term             . "</dt>\n")
      (definition       . "</dd>\n")
      (table-row        . "</tr>\n")
      (footnote-section . "</ol>\n</section>\n")
      (inline-math      . "\\)</span>")
      (display-math     . "\\]</span>"))
    "Fixed HTML closing strings for containers with custom openers.")

  (defconst djot--html-leaf-strings
    '((softbreak          . "\n")
      (hardbreak          . "<br>\n")
      (non-breaking-space . "&nbsp;")
      (left-single-quote  . "\u2018")
      (right-single-quote . "\u2019")
      (left-double-quote  . "\u201c")
      (right-double-quote . "\u201d")
      (ellipses           . "\u2026")
      (en-dash            . "\u2013")
      (em-dash            . "\u2014"))
    "Fixed HTML strings for stateless inline leaf events."))

(defmacro djot--html-pcase-start (tag-expr out-var meta-var first-clause
                                           &rest rest-custom)
  "Compile-time `pcase' over `start' TAG-EXPR with hot tags ordered first.
FIRST-CLAUSE (paragraph) precedes `djot--html-simple-tags', then
REST-CUSTOM and `djot--html-fixed-opens'."
  `(pcase ,tag-expr
     ,first-clause
     ,@(mapcar (lambda (row)
                 (let ((tag (nth 0 row))
                       (bare (nth 1 row))
                       (prefix (nth 2 row))
                       (suffix (nth 3 row)))
                   `(',tag (djot--push-open-tag ,out-var ,bare ,prefix
                                                ,meta-var ,@(when suffix
                                                              (list suffix))))))
               djot--html-simple-tags)
     ,@rest-custom
     ,@(mapcar (lambda (pair)
                 `(',(car pair) (push ,(cdr pair) ,out-var)))
               djot--html-fixed-opens)))

(defmacro djot--html-pcase-end (tag-expr out-var first-clause &rest rest-custom)
  "Compile-time `pcase' over `end' TAG-EXPR with hot tags ordered first.
FIRST-CLAUSE (paragraph) precedes `djot--html-simple-tags' and
`djot--html-fixed-closes', then REST-CUSTOM."
  `(pcase ,tag-expr
     ,first-clause
     ,@(mapcar (lambda (row)
                 `(',(nth 0 row) (push ,(nth 4 row) ,out-var)))
               djot--html-simple-tags)
     ,@(mapcar (lambda (pair)
                 `(',(car pair) (push ,(cdr pair) ,out-var)))
               djot--html-fixed-closes)
     ,@rest-custom))

(defmacro djot--html-pcase-event (kind-expr out-var hot-clauses &rest cold)
  "Compile-time `pcase' over top-level KIND-EXPR with hot clauses first.
HOT-CLAUSES precede `djot--html-leaf-strings', then COLD clauses."
  `(pcase ,kind-expr
     ,@hot-clauses
     ,@(mapcar (lambda (pair)
                 `(',(car pair) (push ,(cdr pair) ,out-var)))
               djot--html-leaf-strings)
     ,@cold))

(defun djot--render-html-string (events)
  "Render EVENTS (a list or Pull parser) into an HTML5 fragment string."
  (let* ((case-fold-search nil)
         ;; Only openers that need data at close time push here.  Their
         ;; closers pop a heading level, list or cell tag, or footnote number.
         ;; Keep both directions in sync with `djot--html-resume'.
         (close-stack nil)
         (tight-item-depth 0)
         (parser (and (djot-parser-p events) (djot-parser--state events)))
         (need-escape
          (or (null parser)
              (let ((s (djot--ctx-src (djot--pstate-ctx parser))))
                (or (string-search "&" s)
                    (string-search "<" s)
                    (string-search ">" s)))))
         fn-nums
         ;; Take the parser's queue.  Advance a local list cursor
         ;; without changing any cells shared with the caller.
         (cursor (if parser
                     (prog1 (djot--pstate-events parser)
                       (setf (djot--pstate-events parser) nil))
                   events))
         (out nil)
         (ev nil))
    (when (and parser (djot--pstate-batch-head parser))
      (let ((state (djot--html-resume (djot--pstate-batch-head parser)
                                      cursor)))
        (setf (djot--pstate-batch-head parser) nil)
        (setq cursor (djot--resume-cursor state)
              close-stack (djot--resume-closers state)
              tight-item-depth (djot--resume-tight state))))
    (while (setq ev (djot--next-html-event cursor parser))
      (djot--html-pcase-event (car ev) out
        (('str (push (if need-escape
                         (djot--escape-html-str (cadr ev))
                       (cadr ev))
                     out))
         ('start
          (let ((meta (car (cddr ev))))
            (djot--html-pcase-start (cadr ev) out meta
              ('paragraph
               (unless (and (> tight-item-depth 0) (null meta))
                 (djot--push-open-tag out "<p>" "<p" meta)))
              ('link (setq out (djot--push-link-open meta out)))
              ('section (setq out (djot--push-section-open meta out)))
              ('heading
               (let ((res (djot--push-heading-open meta out)))
                 (push (car res) close-stack)
                 (setq out (cdr res))))
              ('code-block (setq out (djot--push-code-block-open meta out)))
              ('list
               (let ((res (djot--push-list-open meta out)))
                 (push (car res) close-stack)
                 (setq out (cdr res))))
              ('list-item
               (push (djot--list-item-open-string (plist-get meta :task)) out)
               (when (plist-get meta :tight)
                 (setq tight-item-depth (1+ tight-item-depth))))
              ('table-cell
               (let ((tag (djot--html-cell-tag meta)))
                 (push (djot--cell-open-string tag (plist-get meta :align)) out)
                 (push tag close-stack)))
              ('footnote-item
               (let ((num (plist-get meta :num)))
                 (push (format "<li id=\"fn%d\">\n" num) out)
                 (push num close-stack)))
              ('inline-math (setq out (djot--push-math-open meta nil out)))
              ('display-math (setq out (djot--push-math-open meta t out)))
              ('image
               (let ((res (djot--push-image meta cursor parser out)))
                 (setq cursor (car res) out (cdr res)))))))
         ('end
          (djot--html-pcase-end (cadr ev) out
            ('paragraph
             (push (if (> tight-item-depth 0) "\n" "</p>\n") out))
            ('heading
             (push (djot--heading-close-string (pop close-stack)) out))
            ('list
             (push (djot--list-close-string (pop close-stack)) out))
            ('list-item
             (when (> tight-item-depth 0)
               (setq tight-item-depth (1- tight-item-depth)))
             (push (if (djot--html-ends-newline-p out) "</li>\n" "\n</li>\n")
                   out))
            ('table-cell
             (push (if (eq (pop close-stack) 'th) "</th>\n" "</td>\n") out))
            ('footnote-item
             (setq out (djot--push-note-end (pop close-stack) out))))))
        ('symbol
         (setq out (cons ":" (cons (djot--escape-html-str (cadr ev))
                                   (cons ":" out)))))
        ((or 'raw-inline 'raw-block)
         (when (string= (cadr ev) "html") (push (car (cddr ev)) out)))
        ('thematic-break
         (djot--push-open-tag out "<hr>\n" "<hr" (cadr ev) ">\n"))
        ('footnote-ref
         (unless fn-nums
           (setq fn-nums (if parser
                             (djot--fn-numbers (djot--footnote-state parser))
                           (make-hash-table :test #'equal :size 8))))
         (setq out (djot--push-note-reference ev fn-nums parser out)))))
    (if out (apply #'concat (nreverse out)) "")))

(defun djot--insert-html (events)
  "Insert HTML for EVENTS, a list or a pull parser, at point."
  (insert (djot--render-html-string events)))

;;;###autoload
(defun djot-events-to-html (events)
  "Return an HTML5 fragment for a Djot event list or Pull parser EVENTS.
A list from `djot-parse' is reusable and remains unchanged.  A parser
from `djot-parser-create' is consumed from its current position to EOF.
Starting inside a block can produce unmatched closing tags.  An empty
list or exhausted parser yields the empty string."
  (djot--plain-string (djot--render-html-string events)))

;;;###autoload
(defun djot-render-html (str)
  "Return the HTML5 fragment for Djot string STR.
Raw HTML in the input passes through without sanitization."
  (djot-events-to-html (djot-parser-create str)))

;;;; Interactive Commands

(defun djot--replace-preview (events)
  "Replace the current preview with HTML from EVENTS as one undoable edit.
EVENTS is a list or a Pull parser.  The caller owns the change group."
  (let ((inhibit-modification-hooks t))
    (erase-buffer)
    (let ((modified (buffer-modified-p)))
      ;; Record only the final insertion, even on a nonlocal exit, so the
      ;; caller's change group can roll back cleanly.
      (unwind-protect
          (let ((buffer-undo-list t))
            (djot--insert-html events))
        (when (and (not (eq buffer-undo-list t)) (< (point-min) (point-max)))
          ;; Erasing an empty, unmodified preview creates no undo entry.
          (unless modified
            (push (cons t (visited-file-modtime)) buffer-undo-list))
          (push (cons (point-min) (point-max)) buffer-undo-list))))))

(defun djot--display-preview (events)
  "Render EVENTS, display the HTML preview and return its buffer."
  (let ((source (current-buffer))
        (buf (get-buffer-create "*djot-html*")))
    (when (eq (or (buffer-base-buffer source) source)
              (or (buffer-base-buffer buf) buf))
      (user-error "Cannot render the Djot preview into itself"))
    (with-current-buffer buf
      (when (or buffer-file-name (buffer-base-buffer))
        (user-error "Cannot replace a file-visiting or indirect Djot preview"))
      (barf-if-buffer-read-only)
      ;; A mode hook or display action can quit after a complete render.
      ;; Roll back before restoring the old restriction and point.
      (save-excursion
        (save-restriction
          (widen)
          (atomic-change-group
            (djot--replace-preview events)
            (goto-char (point-min))
            (when (fboundp 'html-mode) (html-mode))
            (with-current-buffer source (display-buffer buf)))))
      (widen)
      (goto-char (point-min)))
    buf))

;;;###autoload
(defun djot-render-region (beg end)
  "Display the Djot region from BEG to END and return buffer `*djot-html*'.
Parse the region as a separate document.  BEG is inclusive and END
exclusive.  The preview contains an HTML fragment.  The source can
be read-only.  Refuse to replace a read-only or file-visiting preview,
an indirect buffer, or the source itself."
  (interactive "r")
  (djot--display-preview
   (djot-parser-create
    (buffer-substring-no-properties beg end))))

(declare-function djot-buffer-events "djot-incremental" ())

;;;###autoload
(defun djot-render-buffer ()
  "Display the accessible Djot text and return preview buffer `*djot-html*'.
Render an HTML fragment, treating narrowed text as a separate document.
Use cached events when `djot-incremental-mode' is active in a full buffer.
The same preview restrictions apply as for `djot-render-region'."
  (interactive)
  (if (and (bound-and-true-p djot-incremental-mode) (not (buffer-narrowed-p)))
      (djot--display-preview (djot-buffer-events))
    (djot-render-region (point-min) (point-max))))

(defun djot--cleanup-output (path &optional directory)
  "Remove temporary PATH without masking a write error or a completed save.
When DIRECTORY is non-nil, leave any recovery copy inside it intact."
  (condition-case err
      (if directory
          (when (directory-empty-p path) (delete-directory path))
        (when (file-exists-p path) (delete-file path)))
    (file-error (message "Djot cleanup: %s" (error-message-string err)))))

(defun djot--install-output (temp target exists)
  "Install completed TEMP at TARGET, replacing it if EXISTS is non-nil."
  (if (not (and exists (eq system-type 'windows-nt)))
      (rename-file temp target exists)
    ;; On Windows a replacing rename can unlink TARGET before it fails.
    ;; Move the old file aside first.  Keep it if restoration also fails.
    (let ((backup (concat temp "~"))
          (inhibit-quit t)
          installed)
      (rename-file target backup)
      (unwind-protect
          (progn
            (rename-file temp target)
            (setq installed t))
        (if installed
            (djot--cleanup-output backup)
          (condition-case err
              (rename-file backup target)
            (file-error
             (signal 'file-error
                     (list "Cannot restore Djot output, original saved at"
                           backup (error-message-string err))))))))))

(defun djot--write-output (parser input output)
  "Render PARSER from INPUT and replace OUTPUT only after a full write."
  (let* ((target (file-truename output))
         (exists (file-exists-p target))
         (coding-system-for-write 'utf-8-unix)
         dir temp)
    (when (and exists (file-equal-p input target))
      (user-error "Djot output would overwrite input: %s" input))
    (unless (and (not (directory-name-p target))
                 (or (not exists) (file-regular-p target))
                 (file-writable-p target))
      (signal 'file-error (list "Not a writable output file" output)))
    (unwind-protect
        (with-temp-buffer
          (djot--insert-html parser)
          ;; A private directory keeps even a failed first write
          ;; recoverable.  Keep the basename for file name handlers.
          (let ((inhibit-quit t))
            (setq dir (make-temp-file
                       (expand-file-name ".djot-" (file-name-directory target))
                       t)
                  temp (expand-file-name (file-name-nondirectory target) dir)))
          (write-region nil nil temp nil 'silent)
          (when exists
            (set-file-modes temp (logand #o777 (file-modes target))))
          (djot--install-output temp target exists)
          (setq temp nil))
      (when temp (djot--cleanup-output temp))
      (when dir (djot--cleanup-output dir t)))))

;;;###autoload
(defun djot-render-file (input-file &optional output-file)
  "Render Djot INPUT-FILE to OUTPUT-FILE and return the output file name.
Read UTF-8 and write an HTML fragment as UTF-8 with LF line endings.
When OUTPUT-FILE is nil, replace the last extension of INPUT-FILE
with `.html', or append it if there is no extension.
Signal a `user-error' if the output would overwrite the input.
Write a temporary file beside the destination before replacing it."
  (interactive "fDjot file: ")
  (let* ((out (or output-file
                  (concat (file-name-sans-extension input-file) ".html")))
         (parser (djot-parser-create
                  (with-temp-buffer
                    (let ((coding-system-for-read 'utf-8))
                      (insert-file-contents input-file))
                    (buffer-string)))))
    (djot--write-output parser input-file out)
    (when (called-interactively-p 'interactive)
      (message "Wrote %s" out))
    out))

(provide 'djot)
;;; djot.el ends here
