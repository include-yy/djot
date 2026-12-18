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
;; The prescan reserves IDs and resolves forward references.  Block and
;; inline readers push events in reverse order.  Pull iteration reverses
;; one complete block at a time, and full parsing reverses the entire body.
;; Footnote bodies follow the main document in first-reference order.
;;
;; Quick start
;;
;;   (require 'djot)
;;   (djot-render-html "# Hello *Djot*")
;;   (djot-parse "Hello _world_!")

;;; Code:

(require 'subr-x)

(defmacro djot--define-slots (prefix &rest slots)
  "Define inline vector getter and setter accessors for SLOTS under PREFIX.
Each non-nil slot name S creates `PREFIX-S' and `PREFIX-set-S' that expand
directly to `aref' and `aset' with zero runtime overhead or `cl-lib' use."
  (declare (indent 1))
  (let ((forms nil)
        (i 0))
    (dolist (slot slots)
      (when slot
        (let ((getter (intern (format "%s-%s" prefix slot)))
              (setter (intern (format "%s-set-%s" prefix slot))))
          (push `(defsubst ,getter (obj) (aref obj ,i)) forms)
          (push `(defsubst ,setter (obj val) (aset obj ,i val)) forms)))
      (setq i (1+ i)))
    (cons 'progn (nreverse forms))))

;; The optional editor binds these only while reading a private source
;; copy.  Do not allocate source records or change public event payloads
;; during ordinary parsing.  Evaluate coordinates only when requested.
(defvar djot--source-inline-function nil)
(defvar djot--source-block-function nil)
(defvar djot--definition-item-function nil
  "Optional observer of top-level definition items during editor indexing.")
(defvar djot--definition-function nil
  "Optional observer of definition writes during a navigation scan.
Called with TABLE, KEY, LINE and marker offset.  TABLE is the symbol
`heading' for an emitted ID.  When merging notes, LINE is the source
table and the offset is nil.")

(defmacro djot--record-definition (table key line pos)
  "Report the position of KEY to the optional definition observer."
  `(when djot--definition-function
     (funcall djot--definition-function ,table ,key ,line ,pos)))

(defmacro djot--source-inline (type text beg end &optional from to)
  "Report TEXT[BEG..END) of TYPE with optional body bounds FROM and TO."
  `(when djot--source-inline-function
     (funcall djot--source-inline-function ,type ,text ,beg ,end ,from ,to)))

(defmacro djot--source-block (type line pos lines end &optional body close)
  "Report a TYPE block from LINE at POS to just before LINES[END].
BODY is the offset after the first marker.  CLOSE is a closing line."
  `(when djot--source-block-function
     (funcall djot--source-block-function ,type ,line ,pos ,lines ,end
              ,body ,close)))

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

(defconst djot--hspace-table
  (djot--make-char-table nil '(?\s ?\t))
  "Lookup char-table for horizontal ASCII whitespace (` ' and `\\t').")

(defconst djot--ws-table
  (djot--make-char-table nil '(?\s ?\t ?\n ?\r))
  "Lookup char-table for ASCII whitespace (` ', `\\t', `\\n', `\\r').")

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
  (aref djot--hspace-table ch))

(defsubst djot--ws-char-p (ch)
  "Return non-nil if CH is ASCII whitespace."
  (aref djot--ws-table ch))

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
    (if (string-match-p "[ \t\r\n][ \t\r\n]\\|[\t\r\n]" trimmed)
        (replace-regexp-in-string "[ \t\r\n]+" " " trimmed)
      trimmed)))

(defsubst djot--raw-format-char-p (ch)
  "Return non-nil if CH is allowed in a raw format name."
  (aref djot--raw-format-table ch))

(defconst djot--id-separator-re
  (concat "[][~!@#$%^&*(){}`,.<>\\|=+/? \t\n\r\f\v"
          "\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]+")
  "Punctuation and whitespace collapsed by djot.js in generated IDs.")

(defun djot--slugify (text used-ids)
  "Generate a unique Djot heading ID from plain TEXT, recording in USED-IDS."
  (let* ((collapsed
          (cond
           ((not (string-match-p "[^a-zA-Z0-9_-]" text)) text)
           ((not (string-match-p "[^a-zA-Z0-9_ -]\\|  \\|\\` \\| \\'" text))
            (string-replace " " "-" text))
           (t
            (string-replace
             " " "-"
             (djot--trim-ws
              (replace-regexp-in-string djot--id-separator-re " " text))))))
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

;;;; Attributes Parser

;; Accumulate unique keys in reverse order.  Small sets need only an
;; alist.  At eight keys, add a hash index and keep both in [alist index].
;; Repeated classes use a reversed list of strings until finalization.

(djot--define-slots djot--attrs pairs index)
(djot--define-slots djot--attr-src lines next-line current-line limit)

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
        (djot--attrs-set-pairs attrs (cons kv (djot--attrs-pairs attrs))))))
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

(defsubst djot--first-nonblank-pos (line)
  "Return index of the first non-space/tab character in LINE, or nil if blank."
  (when (> (length line) 0)
    (if (djot--hspace-p (aref line 0))
        (string-match-p "[^ \t]" line 1)
      0)))

(defsubst djot--first-nonblank-char (line)
  "Return the first non-space/tab character in LINE, or nil if blank."
  (let ((pos (djot--first-nonblank-pos line)))
    (and pos (aref line pos))))

(defsubst djot--blank-line-p (line)
  "Return non-nil if LINE contains only whitespace."
  (null (djot--first-nonblank-char line)))

(defsubst djot--leading-spaces (line)
  "Count leading spaces in LINE."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (= (aref line i) ?\s))
      (setq i (1+ i)))
    i))

(defsubst djot--trim-left-hws (str)
  "Strip leading spaces and tabs from STR without allocating when unindented."
  (let ((len (length str)))
    (if (and (> len 0) (djot--hspace-p (aref str 0)))
        (let ((i 1))
          (while (and (< i len) (djot--hspace-p (aref str i)))
            (setq i (1+ i)))
          (substring str i))
      str)))

(defsubst djot--paragraph-last-line (line partial &optional item)
  "Trim ASCII spaces at the end of LINE, leaving tabs to the inline reader.
If PARTIAL, an odd run of backslashes escapes the first space at
EOF.  A single-line list ITEM retains just that space.  With a real
line ending, leave the backslash for the hard break reader."
  (let* ((len (length line)) (end len))
    (while (and (> end 0) (= (aref line (1- end)) ?\s))
      (setq end (1- end)))
    (when (and partial (< end len))
      (let ((pos end))
        (while (and (> pos 0) (= (aref line (1- pos)) ?\\))
          (setq pos (1- pos)))
        (when (= (logand (- end pos) 1) 1)
          (setq end (if item (1+ end) len)))))
    (if (= end len) line (substring line 0 end))))

(defun djot--thematic-break-p (line)
  "Return non-nil if LINE is a Djot thematic break (3+ `-' or `*')."
  (let ((len (length line))
        (i 0)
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

(defun djot--heading-match (line)
  "Match a Djot heading on LINE.  Return (LEVEL . TEXT) or nil."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (when (and (< i len) (= (aref line i) ?#))
      (let ((hstart i))
        (while (and (< i len) (= (aref line i) ?#))
          (setq i (1+ i)))
        (let ((level (- i hstart)))
          (when (or (= i len) (djot--hspace-p (aref line i)))
            (while (and (< i len) (djot--hspace-p (aref line i)))
              (setq i (1+ i)))
            (let ((end len))
              (while (and (> end i) (djot--hspace-p (aref line (1- end))))
                (setq end (1- end)))
              (cons level (if (= i end) "" (substring line i end))))))))))

(defun djot--code-fence-match (line)
  "Match a Djot code fence opener on LINE.
Return (CHAR COUNT INFO-STR INDENT) or nil."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (when (< (+ i 2) len)
      (let ((ch (aref line i)))
        (when (and (or (= ch ?`) (= ch ?~))
                   (= (aref line (1+ i)) ch)
                   (= (aref line (+ i 2)) ch))
          (let ((indent i)
                (fstart i))
            (setq i (+ i 3))
            (while (and (< i len) (= (aref line i) ch))
              (setq i (1+ i)))
            (let ((cnt (- i fstart)))
              (while (and (< i len) (djot--hspace-p (aref line i)))
                (setq i (1+ i)))
              (let ((end len))
                (while (and (> end i) (djot--hspace-p (aref line (1- end))))
                  (setq end (1- end)))
                ;; Backtick fences also exclude backticks from the info token.
                (let ((k i) (ok t))
                  (while (and ok (< k end))
                    (let ((c (aref line k)))
                      (if (or (djot--hspace-p c) (and (= ch ?`) (= c ?`)))
                          (setq ok nil)
                        (setq k (1+ k)))))
                  (when ok
                    (list ch cnt
                          (if (= i end) "" (substring line i end))
                          indent)))))))))))

(defun djot--div-fence-match (line)
  "Match a Djot fenced div opener on LINE.
Return (COUNT CLASS INDENT) or nil."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (when (and (< (+ i 2) len)
               (= (aref line i) ?:)
               (= (aref line (1+ i)) ?:)
               (= (aref line (+ i 2)) ?:))
      (let ((indent i)
            (fstart i))
        (setq i (+ i 3))
        (while (and (< i len) (= (aref line i) ?:))
          (setq i (1+ i)))
        (let ((cnt (- i fstart)))
          (while (and (< i len) (djot--hspace-p (aref line i)))
            (setq i (1+ i)))
          (let ((cstart i))
            (while (and (< i len) (djot--attr-ident-char-p (aref line i)))
              (setq i (1+ i)))
            (let ((cend i))
              (while (and (< i len) (djot--hspace-p (aref line i)))
                (setq i (1+ i)))
              (when (= i len)
                (list cnt
                      (if (= cstart cend) "" (substring line cstart cend))
                      indent)))))))))

(defun djot--quote-content-start (line pos)
  "Return the body offset after a quote marker in LINE from POS, or nil."
  (let ((end (length line)))
    (while (and (< pos end) (djot--hspace-p (aref line pos)))
      (setq pos (1+ pos)))
    (when (and (< pos end) (= (aref line pos) ?>))
      (setq pos (1+ pos))
      (cond
       ((= pos end) end)
       ((= (aref line pos) ?\s) (1+ pos))
       ((= (aref line pos) ?\t)
        ;; Preserve the empty line produced by a tab-only quote.
        (let ((i (1+ pos)))
          (while (and (< i end) (djot--hspace-p (aref line i)))
            (setq i (1+ i)))
          (if (= i end) end (1+ pos))))))))

(defun djot--strip-common-quotes (lines)
  "Strip shared quote prefixes from a private nonempty LINES vector.
Return the number of levels explicitly present on every line.  A shorter
prefix or lazy continuation goes through normal block parsing."
  (let ((depth (length (aref lines 0)))
        (i 0))
    (while (and (> depth 0) (< i (length lines)))
      (let ((line (aref lines i)) (pos 0) (count 0))
        (while (and (< count depth)
                    (setq pos (djot--quote-content-start line pos)))
          (setq count (1+ count)))
        (setq depth count i (1+ i))))
    (when (> depth 0)
      (dotimes (j (length lines))
        (let ((line (aref lines j)) (pos 0))
          (dotimes (_ depth)
            (when (and djot--source-block-function (zerop j))
              (djot--source-block 'blockquote line pos lines (length lines)
                                  (djot--quote-content-start line pos)))
            (setq pos (djot--quote-content-start line pos)))
          (aset lines j (substring line pos)))))
    depth))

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

(djot--define-slots djot--lm
  kind marker style start indent body-start task inner)

(defsubst djot--list-plausible-p (line fpos &optional item)
  "Can LINE start a list item at its first nonblank position FPOS?
In a single-line ITEM, keep possible numbers on the block path so
that escaped spaces at EOF retain their original trimming rule."
  (let ((cls (aref djot--list-fc-table (aref line fpos))))
    (when cls
      (let* ((p1 (1+ fpos))
             (next (and (< p1 (length line)) (aref line p1))))
        (cond
         ((eq cls 'bullet) (or (null next) (eq next ?\s)))
         ((eq cls 'paren) t)
         ((or (eq next ?.) (eq next ?\))) t)
         ;; Reject words like "List" before scanning an ordered token.
         ((memq cls '(lower-roman upper-roman decimal))
          (or item (and next (eq (aref djot--list-fc-table next) cls)))))))))

(defsubst djot--ordered-marker-match (line pos indent pred-only)
  "Read an ordered list marker at POS in LINE with indentation INDENT.
Return t for a PRED-ONLY match, otherwise the list-marker vector."
  (let* ((limit (length line))
         (paren (= (aref line pos) ?\())
         (beg (if paren (1+ pos) pos)))
    (when (< beg limit)
      (let* ((first (aref line beg))
             (style (aref djot--list-fc-table first))
             (end (pcase style
                    ((or 'lower-alpha 'upper-alpha) (1+ beg))
                    ((or 'decimal 'lower-roman 'upper-roman)
                     (let ((i (1+ beg)))
                       (while (and (< i limit)
                                   (eq (aref djot--list-fc-table (aref line i))
                                       style))
                         (setq i (1+ i)))
                       i)))))
        (when (and end (< end limit))
          (let* ((ch (aref line end))
                 (marker (cond (paren (and (= ch ?\)) "()"))
                               ((= ch ?.) ".")
                               ((= ch ?\)) ")")))
                 (after (1+ end)))
            (when (and marker (or (= after limit) (= (aref line after) ?\s)))
              (if pred-only
                  t
                (let* ((token (substring line beg end))
                       (number (pcase style
                                 ('decimal (string-to-number token))
                                 ((or 'lower-roman 'upper-roman)
                                  (djot--roman-to-int token))
                                 ('lower-alpha (1+ (- first ?a)))
                                 ('upper-alpha (1+ (- first ?A))))))
                  (vector 'ordered marker style number indent
                          (min limit (1+ after)) nil token))))))))))

(defun djot--list-marker-match (line &optional pred-only offset)
  "Match a Djot list item marker on LINE starting at OFFSET.
When PRED-ONLY is non-nil, return t on match without allocating a tuple.
Otherwise return an 8-slot list-marker vector."
  (let ((len (length line))
        (pos (or offset 0))
        (indent 0))
    (while (and (< pos len) (djot--hspace-p (aref line pos)))
      (setq pos (1+ pos)))
    (setq indent (- pos (or offset 0)))
    (when (< pos len)
      (let ((fc (aref line pos))
            (p1 (1+ pos)))
        (cond
         ;; Bullet or task list: - / * / +
         ((or (= fc ?-) (= fc ?*) (= fc ?+))
          (when (or (= p1 len) (= (aref line p1) ?\s))
            (if pred-only
                t
              (let ((marker (cond ((= fc ?-) "-") ((= fc ?*) "*") (t "+"))))
                (if (and (<= (+ pos 5) len)
                         (= (aref line p1) ?\s)
                         (= (aref line (+ pos 2)) ?\[)
                         (let ((tc (aref line (+ pos 3))))
                           (or (= tc ?\s) (= tc ?x) (= tc ?X)))
                         (= (aref line (+ pos 4)) ?\])
                         (or (= (+ pos 5) len) (= (aref line (+ pos 5)) ?\s)))
                    (vector 'task marker nil nil indent
                            (min len (+ pos 6))
                            (if (= (aref line (+ pos 3)) ?\s)
                                'unchecked
                              'checked)
                            nil)
                  (vector 'bullet marker nil nil indent
                          (min len (1+ p1))
                          nil nil))))))
         ;; Definition list: :
         ((= fc ?:)
          (when (or (= p1 len) (= (aref line p1) ?\s))
            (if pred-only
                t
              (vector 'definition ":" nil nil indent
                      (min len (+ pos 2))
                      nil nil))))
         (t (djot--ordered-marker-match line pos indent pred-only)))))))

(defun djot--table-code-end (line hit end &optional literal)
  "Skip a verbatim span at HIT in LINE before END.
If unclosed, return nil or skip just the backtick run when LITERAL."
  (let ((i (1+ hit)))
    (while (and (< i end) (= (aref line i) ?`))
      (setq i (1+ i)))
    (let* ((width (- i hit))
           (close (djot--find-matching-backticks line i width end)))
      (if close (+ close width) (and literal i)))))

(defun djot--table-end-visible-p (line start end)
  "Check that the pipe at END in LINE is unescaped and outside code.
Begin scanning at START."
  (let ((pos (string-match-p "[\\`]" line start)) (ok t))
    (while (and ok pos)
      (let ((next (if (= (aref line pos) ?\\)
                      (+ pos 2)
                    (djot--table-code-end line pos end))))
        (if (and next (<= next end))
            (setq pos (string-match-p "[\\`]" line next))
          (setq ok nil))))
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
  (let ((start seg)
        (end lim))
    (while (and (< start lim) (djot--hspace-p (aref s start)))
      (setq start (1+ start)))
    (while (and (> end start) (djot--hspace-p (aref s (1- end))))
      (setq end (1- end)))
    ;; Preserve a single trailing space when preceded by `\'
    (when (and (< end lim) (> end start)
               (= (aref s (1- end)) ?\\)
               (= (aref s end) ?\s))
      (setq end (1+ end)))
    (cond
     ((= start end) "")
     ((and (= start 0) (= end (length s))) s)
     (t (substring s start end)))))

(defun djot--split-table-cells (line start end escaped)
  "Split LINE between START and END at unescaped pipes.
ESCAPED means the row contains backslashes and has already been
checked for a visible closing pipe."
  (let ((i start) (seg start) cells parts)
    ;; The final pipe at END terminates the last cell just like any other.
    (while (and i (<= i end))
      (let* ((hit (string-match-p "[\\`|]" line i))
             (ch (aref line hit)))
        (cond
         ((= ch ?|)
          (if parts
              (progn
                (when (> hit seg) (push (substring line seg hit) parts))
                (let ((joined (apply #'concat (nreverse parts))))
                  (push
                   (djot--slice-table-cell joined 0 (length joined)) cells))
                (setq parts nil))
            (push (djot--slice-table-cell line seg hit) cells))
          (setq i (1+ hit) seg i))
         ((= ch ?`)
          (setq i (djot--table-code-end line hit end escaped)))
         ((and (< (1+ hit) end) (= (aref line (1+ hit)) ?|))
          (when (> hit seg) (push (substring line seg hit) parts))
          (push (if djot--source-inline-function
                    (substring line (1+ hit) (+ hit 2))
                  "|")
                parts)
          (setq i (+ hit 2) seg i))
         (t (setq i (1+ hit))))))
    (and i (nreverse cells))))

(defsubst djot--table-final-pipe (line start)
  "Return the last nonblank position in LINE if a pipe at or past START."
  (let ((end (1- (length line))))
    (while (and (>= end start) (djot--hspace-p (aref line end)))
      (setq end (1- end)))
    (and (>= end start) (= (aref line end) ?|) end)))

(defun djot--table-row-p (line first)
  "Check the row opening at pipe FIRST in LINE without building cells."
  (let* ((start (1+ first))
         (end (djot--table-final-pipe line start)))
    (and end (djot--table-end-visible-p line start end))))

(defun djot--table-row (line &optional first)
  "Read LINE as (row . CELLS), (sep . ALIGNMENTS), or nil.
FIRST is the first nonblank position when already known."
  (let ((first (or first (djot--first-nonblank-pos line))))
    (when (and first (= (aref line first) ?|))
      (let* ((start (1+ first))
             (end (djot--table-final-pipe line start)))
        (when end
          (let ((sep (and (memq (aref line start) '(?- ?:))
                          (djot--table-separator-alignments line start end)))
                (escaped (string-search "\\" line start)))
            (cond
             (sep (cons 'sep sep))
             ;; Validation skips every escaped character.  Cell splitting
             ;; unescapes only pipes, so backslashes need a separate check.
             ((or (not escaped) (djot--table-end-visible-p line start end))
              (let ((cells (djot--split-table-cells line start end escaped)))
                (and cells (cons 'row cells)))))))))))

(defun djot--link-def-match (line)
  "Match a Djot link reference definition `[label]: url' on LINE.
Return (LABEL . URL) or nil."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    ;; Must start with `[', not `[^' (footnote definition)
    (when (and (< (+ i 2) len)
               (= (aref line i) ?\[)
               (/= (aref line (1+ i)) ?^))
      (let ((close (string-search "]" line (1+ i))))
        (when (and close
                   (> close (1+ i))
                   (< (1+ close) len)
                   (= (aref line (1+ close)) ?:)
                   (or (= (+ close 2) len)
                       (djot--hspace-p (aref line (+ close 2)))))
          (let ((ustart (+ close 2)))
            (while (and (< ustart len) (djot--hspace-p (aref line ustart)))
              (setq ustart (1+ ustart)))
            (let ((uend ustart))
              (while (and (< uend len) (not (djot--hspace-p (aref line uend))))
                (setq uend (1+ uend)))
              (let ((k uend))
                (while (and (< k len) (djot--hspace-p (aref line k)))
                  (setq k (1+ k)))
                (when (= k len)
                  (cons (djot--normalize-ref (substring line (1+ i) close))
                        (if (= ustart uend) ""
                          (substring line ustart uend))))))))))))

(defun djot--footnote-def-match (line &optional start)
  "Match a footnote definition in LINE from START.
Return (LABEL . BODY-START) without copying the body, or nil."
  (let ((len (length line))
        (i (or start 0)))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (when (and (< (+ i 3) len)
               (= (aref line i) ?\[)
               (= (aref line (1+ i)) ?^))
      (let ((close (string-search "]" line (+ i 2))))
        (when (and close (> close (+ i 2))
                   (< (1+ close) len) (= (aref line (1+ close)) ?:))
          (let ((body (+ close 2)))
            (when (or (= body len) (djot--hspace-p (aref line body)))
              (while (and (< body len) (djot--hspace-p (aref line body)))
                (setq body (1+ body)))
              (cons (djot--normalize-ref (substring line (+ i 2) close))
                    body))))))))

(defun djot--register-note-line (line def notes &optional tail)
  "Register DEF and its nested definitions beginning on LINE in NOTES.
TAIL contains ordinary lazy lines belonging to the innermost paragraph.
A note containing only another definition has no visible body.  Direct
definitions replace earlier entries, nested ones only fill missing keys."
  (let ((direct t) (start 0) child)
    (while (and (< (cdr def) (length line))
                (= (aref line (cdr def)) ?\[)
                (setq child (djot--footnote-def-match line (cdr def))))
      (when (or direct (not (gethash (car def) notes)))
        (djot--record-definition notes (car def) line start)
        (puthash (car def) [] notes))
      (setq direct nil start (cdr def) def child))
    (when (or direct (not (gethash (car def) notes)))
      (djot--record-definition notes (car def) line start)
      (let ((first (substring line (cdr def))))
        (puthash (car def) (if tail (vconcat (cons first tail)) (vector first))
                 notes)))))

(defsubst djot--strip-indent (line n)
  "Strip up to N leading spaces or tabs from LINE."
  (let ((i 0) (len (length line)))
    (while (and (< i len) (< i n) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (if (= i 0) line (substring line i))))

(defsubst djot--code-fence-close-p (line ch cnt)
  "Return non-nil if LINE closes a code fence of at least CNT copies of CH."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (when (and (< i len) (= (aref line i) ch))
      (let ((start i))
        (while (and (< i len) (= (aref line i) ch))
          (setq i (1+ i)))
        (when (>= (- i start) cnt)
          (while (and (< i len) (djot--hspace-p (aref line i)))
            (setq i (1+ i)))
          (= i len))))))

;;;; Pre-pass: Reference Definitions, Footnotes, Heading IDs & Line Metadata

;; Parse context vector:
;;   [0] links hash-table (label -> (url . attrs))
;;   [1] footnotes hash-table (label -> body-lines-vector)
;;   [2] used-ids hash-table (id -> next suffix to try)
;;   [3] top-level lines vector (for pointer-identity check)
;;   [4] first text position by line (nil for blank, t until computed)
;;   [5] pre-vec: nil, a definition or caption skip index, an
;;       (attrs . next-index) pair, a tagged heading or code vector,
;;       or the symbols paragraph and single-item for known text blocks
;;   [6] source containing the unterminated final line, or nil

(djot--define-slots djot--ctx
  links footnotes used-ids lines fpos pre partial)

(djot--define-slots djot--heading
  tag level next text id explicit-id multiline)

(djot--define-slots djot--code-pre
  tag info close-line next-line indent)

(djot--define-slots djot--scan
  ctx next-line div-widths headings note-queue partial)

(defsubst djot--partial-end-p (ctx lines end)
  "Does END of LINES reach EOF without a final LF in CTX?"
  (and (eq lines (djot--ctx-partial ctx)) (= end (length lines))))

(defsubst djot--child-context (ctx lines end child)
  "Carry a missing final LF from LINES to CHILD only at the actual END.
Keep the parent CTX unchanged and share its definition tables."
  (if (djot--partial-end-p ctx lines end)
      (let ((copy (copy-sequence ctx)))
        (djot--ctx-set-partial copy child)
        copy)
    ctx))

(defsubst djot--line-fpos (lines fpos-vec idx)
  "Find the first nonblank in LINES[IDX], using FPOS-VEC if present."
  (if fpos-vec
      (let ((fp (aref fpos-vec idx)))
        (if (eq fp t)
            (aset fpos-vec idx (djot--first-nonblank-pos (aref lines idx)))
          fp))
    (djot--first-nonblank-pos (aref lines idx))))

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

(defun djot--note-before-lazy-tail (reversed)
  "Skip a final run of ordinary unindented lines in REVERSED.
Stop before a blank, a possible new block or an indented line."
  (while (and reversed
              (eq (djot--first-nonblank-pos (car reversed)) 0)
              (eq (djot--block-line-kind (car reversed) 0) 'paragraph))
    (setq reversed (cdr reversed)))
  reversed)

(defun djot--note-child-limits (reversed)
  "For each nonblank line of REVERSED, give the minimum indentation after it.
Return the limits in document order.  Blank lines do not end a note."
  (let* ((limit most-positive-fixnum)
         (head (djot--note-before-lazy-tail reversed))
         (def (and head (not (eq head reversed))
                   (djot--footnote-def-match (car head))))
         limits)
    ;; Lazy text after a child's paragraph belongs to that child.
    ;; It must not force a separate prescan at every earlier depth.
    (when (and def (< (cdr def) (length (car head)))
               (eq (djot--block-line-kind (substring (car head) (cdr def)) 0)
                   'paragraph))
      (setq reversed head))
    (dolist (line reversed limits)
      (unless (string-empty-p line)
        (push limit limits)
        (setq limit (min limit (djot--first-nonblank-pos line)))))))

(defun djot--note-content (lines)
  "Return the tail of LINES starting at the next nonblank continuation."
  (while (and lines (string-empty-p (car lines)))
    (setq lines (cdr lines)))
  lines)

(defun djot--plain-note-head-p (text)
  "Can TEXT stand alone before a nested definition without absorbing it?"
  (or (string-empty-p text)
      (and (not (aref djot--subblock-starter-table (aref text 0)))
           (not (and (djot--list-plausible-p text 0)
                     (djot--list-marker-match text t))))))

(defun djot--register-note-body (label first reversed notes indent column line)
  "Register LABEL with FIRST and its REVERSED continuation lines in NOTES.
INDENT is the minimum indentation of an explicit continuation.
COLUMN is the position of the first character after the marker on LINE.
Peel complete child definitions together.  Leave siblings, dedented
continuations and complex leading blocks to the ordinary prescan.
Return (BODY . NESTED) for the innermost body and its rescan flag."
  (let ((limits (and (djot--plain-note-head-p first)
                     (or (string-empty-p first)
                         (string-empty-p (car (last reversed))))
                     (djot--note-child-limits reversed)))
        (lines (nreverse reversed))
        (direct t)
        next child)
    ;; Each child must own every following line.  Otherwise the parent
    ;; has more content and cannot be reduced to its first line.
    (while (and limits (djot--plain-note-head-p first)
                (or (string-empty-p first) (string-empty-p (car lines)))
                (setq next (djot--note-content lines))
                (setq child (djot--footnote-def-match (car next) indent))
                (> (car limits) (djot--first-nonblank-pos (car next))))
      (when (or direct (not (gethash label notes)))
        (djot--record-definition notes label line 0)
        (puthash label (vector first) notes))
      (setq direct nil label (car child) line (car next)
            column (cdr child) first (substring (car next) column)
            lines (cdr next) limits (cdr limits)
            indent (1+ (djot--first-nonblank-pos (car next)))))
    ;; Preserve the marker-line column for indent-sensitive blocks.
    ;; Later lines have only the note's own indentation removed.
    (when (and (not (string-empty-p first))
               (or (djot--code-fence-match first)
                   (and (djot--list-plausible-p first 0)
                        (djot--list-marker-match first t))))
      (setq first (concat (make-string (- column indent) ?\s) first)))
    (let ((nested (eq (djot--first-nonblank-char first) ?\[))
          (body (vconcat (cons first lines))))
      (dotimes (i (1- (length body)))
        (let* ((line (aref body (1+ i)))
               (pos (djot--first-nonblank-pos line)))
          (when (and pos (= (aref line pos) ?\[)) (setq nested t))
          (when (and pos (> pos 0))
            (aset body (1+ i) (substring line (min pos indent))))))
      (when (or direct (not (gethash label notes)))
        (djot--record-definition notes label line 0)
        (puthash label body notes))
      (cons body nested))))

(defun djot--heading-continuation-text (line level)
  "Return the text of LINE if it continues a heading of LEVEL.
A matching prefix is optional.  Other block starts end the heading."
  (let ((pos (djot--first-nonblank-pos line)) match)
    (when pos
      (if (and (= (aref line pos) ?#) (setq match (djot--heading-match line)))
          (and (= (car match) level) (cdr match))
        (and (eq (djot--block-line-kind line pos) 'paragraph)
             (djot--trim-ws line))))))

(defun djot--read-heading (lines start limit match
                                 &optional positions explicit-id)
  "Read a heading in LINES at START before LIMIT, starting with MATCH.
Return [heading level next text id explicit-id multiline].  During
prescan, fill POSITIONS for continuation lines and put the provisional
reference label in the ID slot until all explicit IDs have been reserved."
  (let* ((level (car match))
         (first (cdr match))
         (parts (unless (string-empty-p first) (list first)))
         (i (1+ start))
         next)
    (while (and (< i limit) (not (string-empty-p (aref lines i)))
                (setq next
                      (djot--heading-continuation-text (aref lines i) level)))
      (when positions
        (aset positions i (djot--first-nonblank-pos (aref lines i))))
      (unless (string-empty-p next) (push next parts))
      (setq i (1+ i)))
    (setq parts (nreverse parts))
    (let ((text (if (cdr parts)
                    (mapconcat #'identity parts "\n")
                  (or (car parts) ""))))
      (vector 'heading level i text
              (and positions
                   (djot--heading-without-notes
                    (if (cdr parts) (mapconcat #'identity parts " ") text)))
              explicit-id (> i (1+ start))))))

(defsubst djot--link-continuation (line indent)
  "Return the first URL position in LINE beyond INDENT, or nil.
A continuation must consist of one uninterrupted chunk."
  (let ((pos (djot--first-nonblank-pos line)))
    (and pos (> pos indent) (not (string-match-p "[ \t]" line pos)) pos)))

(defun djot--prescan-link (lines start match links attr-groups fpos-vec)
  "Register the link MATCH at START in LINKS and return the next line.
Replace any earlier definition, including its ATTR-GROUPS.  For each URL
continuation in LINES, cache its first text position in FPOS-VEC."
  (let ((i (1+ start)) (n (length lines))
        (indent (djot--first-nonblank-pos (aref lines start)))
        (label (car match)) (url (cdr match)) parts text-start)
    (while (and (< i n)
                (setq text-start (djot--link-continuation (aref lines i)
                                                          indent)))
      (aset fpos-vec i text-start)
      (push (substring (aref lines i) text-start) parts)
      (setq i (1+ i)))
    (when parts (setq url (apply #'concat url (nreverse parts))))
    (djot--record-definition links label (aref lines start) indent)
    (puthash label (cons url (djot--finish-attrs attr-groups)) links)
    i))

(defsubst djot--caption-start (line pos)
  "Return the content offset of a caption beginning at POS in LINE."
  (when (and (< (1+ pos) (length line)) (= (aref line pos) ?^)
             (djot--hspace-p (aref line (1+ pos))))
    (setq pos (+ pos 2))
    (while (and (< pos (length line)) (djot--hspace-p (aref line pos)))
      (setq pos (1+ pos)))
    pos))

(defsubst djot--div-closer-p (line pos width)
  "Can LINE at POS close a containing div of WIDTH colons?"
  (and width pos (= (aref line pos) ?:)
       (let ((fence (djot--div-fence-match line)))
         (and fence (string-empty-p (cadr fence)) (>= (car fence) width)))))

(defun djot--text-end (lines start limit &optional width used-ids positions)
  "Return the end of a paragraph or caption at START in LINES.
Only a blank line, LIMIT or a closing div of sufficient WIDTH ends it.
Reserve IDs on attribute lines in USED-IDS without starting a block.
Cache indentation of continuation lines in POSITIONS when supplied."
  (let ((i (1+ start)) line pos)
    (while (and (< i limit)
                (setq line (aref lines i))
                (setq pos (djot--first-nonblank-pos line))
                (not (djot--div-closer-p line pos width)))
      (when positions (aset positions i pos))
      (when (and used-ids (= (aref line pos) ?\{))
        (when-let* ((group (djot--parse-consecutive-attrs line pos))
                    (id (cdr (assoc "id" (car group)))))
          (puthash id 1 used-ids)))
      (setq i (1+ i)))
    i))

(defun djot--block-line-kind (line pos)
  "Classify a nonblank LINE at POS for lazy continuation.
Only ordinary text may start an unindented continuation.  Headings,
lists and quotes can themselves contain text that continues lazily.
Return a fence match for code, nil for other non-text blocks."
  (let ((ch (aref line pos)) match)
    (cond
     ((and (memq ch '(?` ?~)) (setq match (djot--code-fence-match line)))
      match)
     ((or (and (memq ch '(?- ?*)) (djot--thematic-break-p line))
          (and (= ch ?:) (djot--div-fence-match line))
          (and (= ch ?|) (djot--table-row-p line pos))
          (and (= ch ?\{) (djot--try-block-attrs (vector line) 0))
          (and (= ch ?\[) (djot--link-def-match line)))
      nil)
     ((and (= ch ?^) (djot--caption-start line pos)) 'caption)
     ((and (= ch ?#) (djot--heading-match line)) 'container)
     ((and (= ch ?>) (setq match (djot--quote-content-start line pos)))
      (and (< match (length line)) 'container))
     ((and (= ch ?\[) (setq match (djot--footnote-def-match line pos)))
      (and (< (cdr match) (length line)) 'container))
     ((and (djot--list-plausible-p line pos)
           (setq match (djot--list-marker-match line)))
      (and (< (djot--lm-body-start match) (length line)) 'container))
     (t 'paragraph))))

(defsubst djot--lazy-line-p (state line pos)
  "Can a LINE at POS continue STATE without its container prefix?"
  (and pos (memq state '(paragraph container caption))
       (eq (djot--block-line-kind line pos) 'paragraph)))

(defun djot--container-state (state line pos)
  "Update STATE for an explicitly included LINE with first text at POS.
Keep a paragraph open across apparent block starts.  In a fence,
ignore even blank lines and only leave at a matching closer."
  (cond
   ((consp state)
    (unless (and pos (djot--code-fence-close-p line (car state) (cadr state)))
      state))
   ((not pos) nil)
   ((memq state '(paragraph caption)) state)
   (t (djot--block-line-kind line pos))))

(defun djot--indented-end (lines start limit first &optional width)
  "Find the end of the item or note at START in LINES before LIMIT.
FIRST is the text after the marker.  Include lazy continuations of
an open paragraph and exclude trailing separators.  WIDTH is the
enclosing div fence width when scanning a container inside a div."
  (let* ((base (djot--first-nonblank-pos (aref lines start)))
         (i (1+ start))
         (end i)
         (state (djot--container-state
                 nil first (djot--first-nonblank-pos first)))
         done)
    (while (and (< i limit) (not done))
      (let* ((line (aref lines i))
             (pos (djot--first-nonblank-pos line)))
        (cond
         ((and (not (consp state)) (djot--div-closer-p line pos width))
          (setq done t))
         ((and pos (<= pos base))
          (unless (djot--lazy-line-p state line pos) (setq done t)))
         (t (setq state (djot--container-state state line pos))))
        (setq i (1+ i))
        (when (and pos (not done)) (setq end i))))
    end))

;; Frames hold [context next-line div-widths headings note-queue partial].
;; Suspend only at a complete block boundary, after consuming its attributes.
(defun djot--scan-frame (lines partial &optional links queue)
  "Start a scan of LINES with optional shared LINKS or note QUEUE.
PARTIAL indicates an unterminated final line."
  (let* ((n (length lines))
         (ctx (vector (or links (make-hash-table :test #'equal :size 16))
                      (make-hash-table :test #'equal :size 8)
                      (make-hash-table :test #'equal :size 16)
                      lines (make-vector n t) (make-vector n nil)
                      (and partial lines))))
    (vector ctx 0 nil nil queue partial)))

(defun djot--prescan-footnote (lines start match ctx children width)
  "Register MATCH at START in CTX, bounded by div WIDTH in LINES.
Return the next index, or (INDEX . FRAME) for a note needing a scan.
Inside a note, queue nested bodies in CHILDREN instead."
  (let* ((line (aref lines start))
         (notes (djot--ctx-footnotes ctx))
         (first (and (< (1+ start) (length lines))
                     (substring line (cdr match))))
         (end (if first
                  (djot--indented-end lines start (length lines) first width)
                (1+ start)))
         tail body nested)
    (dotimes (offset (- end start 1))
      (let ((text (aref lines (+ start 1 offset))))
        (push (if (djot--blank-line-p text) "" text) tail)))
    (if (or (not tail)
            (and (string-prefix-p "[^" first)
                 (not (djot--note-before-lazy-tail tail))))
        (setq body (djot--register-note-line line match notes (nreverse tail)))
      (let* ((indent (1+ (djot--first-nonblank-pos line)))
             (result (djot--register-note-body
                      (car match) first tail notes indent (cdr match) line)))
        (setq body (car result) nested (cdr result))))
    ;; A definition chain may have peeled several labels.  Only the
    ;; final body owns the end of the physical input.
    (when (djot--partial-end-p ctx lines end) (djot--ctx-set-partial ctx body))
    (cond ((not nested) end)
          (children (push body (car children)) end)
          (t (cons end (djot--scan-frame body (eq body (djot--ctx-partial ctx))
                                         nil (list nil)))))))

(defun djot--container-definitions (lines ctx end)
  "Return a scan frame for unprefixed LINES ending at END in CTX.
Only scan a child with a potential definition.  Its own block reader
distinguishes a declaration from a continuation or fenced code."
  (let ((i 0) found)
    (while (and (< i (length lines)) (not found))
      (let ((line (aref lines i)))
        (when (eq (djot--first-nonblank-char line) ?\[)
          (setq found (or (djot--link-def-match line)
                          (djot--footnote-def-match line)))))
      (setq i (1+ i)))
    (when found
      (let* ((partial (djot--partial-end-p ctx (djot--ctx-lines ctx) end))
             (first (aref lines 0))
             (pos (djot--first-nonblank-pos first)))
        ;; A chain of single-child lists has no definitions of its own.
        ;; Only peel levels that include *every* following line by indent.
        (when (and pos (djot--list-plausible-p first pos))
          (let ((tail (djot--chain-continuations lines t)))
            (when (consp tail)
              (setq lines (djot--peel-container-chain lines tail)))))
        (djot--scan-frame lines partial (djot--ctx-links ctx))))))

(defsubst djot--item-ends-here-p (lines next limit indent)
  "Can the list item before NEXT end without inspecting its first line?
In LINES up to LIMIT, a marker outside the required INDENT cannot
continue lazily.  After a blank, no unindented line can continue."
  (or (= next limit)
      (let* ((line (aref lines next))
             (pos (djot--first-nonblank-pos line)))
        (if pos
            (and (< pos indent)
                 (djot--list-plausible-p line pos)
                 (djot--list-marker-match line t pos))
          (or (= (1+ next) limit)
              (let ((after (djot--first-nonblank-pos (aref lines (1+ next)))))
                (and after (< after indent))))))))

(defun djot--prescan-item (lines start limit marker ctx width)
  "Return the next index or (INDEX . FRAME) for an item at START before LIMIT.
MARKER supplies the indent and body offset in LINES.  Only allocate
a separate body for potential keys in CTX.  WIDTH bounds it in a div."
  (let* ((first (substring (aref lines start) (djot--lm-body-start marker)))
         (i (1+ start))
         (indent (1+ (djot--lm-indent marker)))
         (end (if (djot--item-ends-here-p lines i limit indent)
                  i
                (djot--indented-end lines start limit first width)))
         (ch (djot--first-nonblank-char first)) child)
    (while (and (< i end)
                (not (eq (djot--first-nonblank-char (aref lines i)) ?\[)))
      (setq i (1+ i)))
    ;; Keep only a one-line boundary in the existing metadata slot.
    ;; Div limits and first-line fence indentation need the full reader.
    (when (and (not width) (= end (1+ start))
               (not (memq ch '(?` ?~))))
      (aset (djot--ctx-pre ctx) start 'single-item))
    (when (or (< i end) (eq ch ?\[))
      (let ((body (make-vector (- end start) first)))
        (dotimes (j (1- (length body)))
          (aset body (1+ j)
                (djot--strip-indent (aref lines (+ 1 start j)) indent)))
        (setq child (djot--container-definitions body ctx end))))
    (if child (cons end child) end)))

(defun djot--scan-definitions (frame)
  "Advance FRAME until a child needs scanning or the source ends.
Return the child frame, or nil after resolving this source's headings."
  (let* ((ctx (djot--scan-ctx frame))
         (i (djot--scan-next-line frame))
         (widths (djot--scan-div-widths frame))
         (headings-found (djot--scan-headings frame))
         (children (djot--scan-note-queue frame))
         (lines (djot--ctx-lines ctx))
         (n (length lines))
         (links (djot--ctx-links ctx))
         (used-ids (djot--ctx-used-ids ctx))
         (fpos-vec (djot--ctx-fpos ctx))
         (pre-vec (djot--ctx-pre ctx))
         attr-groups child)
    (while (and (< i n) (not child))
      (let* ((line (aref lines i))
             (fpos (djot--first-nonblank-pos line)))
        (aset fpos-vec i fpos)
        (if (null fpos)
            (setq attr-groups nil i (1+ i))
          (let ((fc (aref line fpos)) match)
            (cond
             ((and (or (= fc ?`) (= fc ?~))
                   (setq match (djot--code-fence-match line)))
              (let ((opening-line i)
                    (ch (nth 0 match)) (width (nth 1 match))
                    (info (nth 2 match)) (indent (nth 3 match)))
                (setq i (1+ i) attr-groups nil)
                (while (and (< i n)
                            (not (djot--code-fence-close-p
                                  (aref lines i) ch width)))
                  (setq i (1+ i)))
                (let ((next-line (if (< i n) (1+ i) i)))
                  (aset pre-vec opening-line
                        (vector 'code info i next-line indent))
                  (setq i next-line))))
             ((and (= fc ?\{) (setq match (djot--try-block-attrs lines i n)))
              (aset pre-vec i match)
              (push (car match) attr-groups)
              ;; Reserve each explicit ID even if a later row overrides it.
              (when-let* ((id (cdr (assoc "id" (car match)))))
                (puthash id 1 used-ids))
              (setq i (cdr match)))
             ((and (= fc ?#) (setq match (djot--heading-match line)))
              (let* ((id (cdr (assoc "id" (djot--finish-attrs attr-groups))))
                     (heading (djot--read-heading lines i n match fpos-vec id)))
                (aset pre-vec i heading)
                (push heading headings-found)
                (setq i (djot--heading-next heading) attr-groups nil)))
             ((and (= fc ?\[) (setq match (djot--link-def-match line)))
              (let ((next (djot--prescan-link
                           lines i match links attr-groups fpos-vec)))
                (aset pre-vec i next)
                (setq i next attr-groups nil)))
             ((and (= fc ?\[) (setq match (djot--footnote-def-match line)))
              (let ((next (djot--prescan-footnote
                           lines i match ctx children (car widths))))
                (when (consp next) (setq child (cdr next) next (car next)))
                (aset pre-vec i next)
                (setq i next attr-groups nil)))
             ((and (= fc ?:) (setq match (djot--div-fence-match line)))
              (if (and widths (string-empty-p (cadr match)))
                  (when (>= (car match) (car widths)) (pop widths))
                (push (car match) widths))
              (setq attr-groups nil i (1+ i)))
             ((and (= fc ?^) (djot--caption-start line fpos))
              ;; A preceding table consumes its caption itself.  If
              ;; reached directly this is an invisible orphan block.
              (let ((end (djot--text-end lines i n (car widths))))
                (aset pre-vec i end)
                (setq attr-groups nil i end)))
             ((and (= fc ?>) (setq match (djot--quote-content-start line fpos)))
              (let ((quote (djot--quote-body lines i n match)))
                (setq i (cdr quote) attr-groups nil
                      child (djot--container-definitions (car quote) ctx i))))
             ;; Handle breaks before lists, then default to a paragraph.
             ;; All other block starts have already been tested.
             ((or (and (memq fc '(?- ?*)) (djot--thematic-break-p line))
                  (and (= fc ?|) (djot--table-row-p line fpos)))
              (setq i (1+ i) attr-groups nil))
             ((and (djot--list-plausible-p line fpos)
                   (setq match (djot--list-marker-match line)))
              (let ((next (djot--prescan-item
                           lines i n match ctx (car widths))))
                (when (consp next) (setq child (cdr next) next (car next)))
                (setq i next attr-groups nil)))
             (t
              ;; Only the scan consumes the empty separator here.  Pull
              ;; still stops exactly at the end of the paragraph.
              (aset pre-vec i 'paragraph)
              (setq attr-groups nil)
              (let ((next (1+ i)))
                (if (and (< next n) (string-empty-p (aref lines next)))
                    (progn (aset fpos-vec next nil) (setq i (1+ next)))
                  (setq i (djot--text-end
                           lines i n (car widths) used-ids fpos-vec))))))))))
    (if child
        (progn
          (djot--scan-set-next-line frame i)
          (djot--scan-set-div-widths frame widths)
          (djot--scan-set-headings frame headings-found))
      (djot--resolve-headings headings-found ctx))
    child))

(defun djot--resolve-headings (headings-found ctx)
  "Resolve reversed HEADINGS-FOUND after reserving IDs and links in CTX."
  (let ((used-ids (djot--ctx-used-ids ctx))
        (links (djot--ctx-links ctx)))
    ;; Markup delimiters have no width in an ID.  Use the label reader
    ;; for formatted titles, retaining literal punctuation in plain ones.
    (dolist (hf (nreverse headings-found))
      (let* ((raw-text (djot--heading-id hf))
             (explicit-id (djot--heading-explicit-id hf))
             (title (if (and (not explicit-id)
                             (string-match-p "[[*_`{}~^<\\'\"]" raw-text))
                        (djot--heading-id-text raw-text ctx)
                      raw-text))
             (sec-id (or explicit-id (djot--slugify title used-ids)))
             (norm (djot--normalize-ref raw-text)))
        (djot--heading-set-id hf sec-id)
        (unless (or (string-empty-p norm) (gethash norm links))
          (puthash norm (cons (concat "#" sec-id) nil) links))))))

(defun djot--finish-scan (frame parent)
  "Merge FRAME into PARENT and return the next note frame, if any.
Container declarations replace earlier notes.  Nested notes only fill
gaps, after all direct definitions in the current body are known."
  (let* ((local (djot--scan-ctx frame))
         (ctx (djot--scan-ctx parent))
         (notes (djot--ctx-footnotes ctx))
         (queue (djot--scan-note-queue frame))
         (owner (djot--ctx-partial local)))
    ;; Preserve the outer source unless EOF moved into a note body.
    (when (and (djot--scan-partial frame)
               (not (eq owner (djot--ctx-lines local))))
      (djot--ctx-set-partial ctx owner))
    (maphash (lambda (key value)
               (unless (and queue (gethash key notes))
                 (djot--record-definition notes key (djot--ctx-footnotes local)
                                          nil)
                 (puthash key value notes)))
             (djot--ctx-footnotes local))
    (when queue
      ;; The car collects children in reverse order, the cdr holds siblings.
      (let ((pending (nconc (nreverse (car queue)) (cdr queue))))
        (when pending
          (djot--scan-frame (car pending)
                            (eq (car pending) (djot--ctx-partial ctx))
                            nil (cons nil (cdr pending))))))))

(defun djot--prescan (lines &optional partial)
  "Scan LINES for definitions, IDs and block bounds in source order.
PARTIAL indicates a missing final LF.  Return the root context."
  (let ((case-fold-search nil)
        (frame (djot--scan-frame lines partial))
        parents result)
    (while frame
      (let ((child (djot--scan-definitions frame)))
        (cond
         (child (push frame parents) (setq frame child))
         (parents
          (setq frame (or (djot--finish-scan frame (car parents))
                          (pop parents))))
         (t (setq result (djot--scan-ctx frame) frame nil)))))
    result))

;; A block attribute source is [lines next-index current-line limit].  Inline
;; attributes use only their bounded string slice and have no source.
(defun djot--next-attr-line (source)
  "Advance SOURCE to a nonblank continuation starting with a space."
  (when source
    (let ((lines (djot--attr-src-lines source))
          (i (djot--attr-src-next-line source)))
      (when (< i (djot--attr-src-limit source))
        (let ((line (aref lines i)))
          (when (and (> (length line) 0) (= (aref line 0) ?\s)
                     (not (djot--blank-line-p line)))
            (djot--attr-src-set-next-line source (1+ i))
            (djot--attr-src-set-current-line source line)))))))

(defun djot--try-block-attrs (lines idx &optional limit)
  "Read standalone attribute groups in LINES starting at IDX before LIMIT.
Return (ATTRS . NEXT-IDX) when the final group ends at the line boundary."
  (let* ((limit (or limit (length lines)))
         (line (djot--trim-ws (aref lines idx)))
         (next (1+ idx))
         (source (and (< next limit)
                      (string-prefix-p " " (aref lines next))
                      (vector lines next line limit)))
         (res (djot--parse-attrs-at line 0 nil source)))
    (when res
      (when source
        (setq next (djot--attr-src-next-line source)
              line (djot--attr-src-current-line source)))
      ;; Once a group closes, all adjacent groups must fit on this line.
      (when (< (cdr res) (length line))
        (setq res (djot--more-attrs line res (length line) t)))
      (when (= (cdr res) (length line))
        ;; Reuse the fresh result pair, replacing its column with a line index.
        (setcdr res next)
        res))))

;;;; Block Parser -> Event List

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

;; Parser state vector:
;;   [0] tag 'djot-parser
;;   [1] events (reversed while building a batch, in order when ready to pull)
;;   [2] lines vector
;;   [3] current line index
;;   [4] prescan ctx vector
;;   [5] open heading section-stack
;;   [6] phase: 'blocks | 'footnotes | 'done
;;   [7] optional footnote state: [queue label-to-number next-number tail]
;;   [8] head of a partly consumed Pull batch, for HTML handoff

(djot--define-slots djot--parser
  tag events lines index ctx sections phase footnotes batch-head)

(djot--define-slots djot--fn
  queue numbers next-num tail)

(defsubst djot--frame-tag (frame)
  "Return the type tag of a block work-stack FRAME."
  (aref frame 0))

(djot--define-slots djot--bframe
  tag parser stop limit outer-limits div-ends lines index ctx)

(djot--define-slots djot--lframe
  tag items definition tight ctx opener)

(djot--define-slots djot--body-frame
  tag lines ctx)

(djot--define-slots djot--caption
  text attrs next)

(defun djot--make-parser (lines ctx)
  "Make a parser for LINES with context CTX."
  (vector 'djot-parser nil lines 0 ctx nil 'blocks nil nil))

(defun djot--scan-div (lines start limit width ends)
  "Find the end of a WIDTH-colon div in LINES at START before LIMIT.
Return (CLOSE . ENDS), indexing nested named divs in ENDS as we go.
An unclosed div ends at LIMIT.  A bare fence can close only the
innermost div, and only if it is at least as wide as its opener."
  (let ((i (1+ start)) stack close)
    (while (and (< i limit) (not close))
      (let* ((line (aref lines i))
             (pos (djot--first-nonblank-pos line))
             (ch (and pos (aref line pos)))
             (active (if stack (cdar stack) width))
             fence marker)
        (cond
         ((and (or (eq ch ?`) (eq ch ?~))
               (setq fence (djot--code-fence-match line)))
          ;; Colons inside verbatim blocks are literal text.
          (setq i (1+ i))
          (while (and (< i limit)
                      (not (djot--code-fence-close-p
                            (aref lines i) ch (cadr fence))))
            (setq i (1+ i))))
         ((and (eq ch ?:) (setq fence (djot--div-fence-match line)))
          (cond
           ((not (string-empty-p (cadr fence)))
            (unless ends (setq ends (make-hash-table :test #'eql :size 8)))
            (push (cons i (car fence)) stack))
           ((>= (car fence) (if stack (cdar stack) width))
            (if stack
                (puthash (car (pop stack)) i ends)
              (setq close i)))))
         ;; Do not mistake a literal fence in a continuing paragraph
         ;; or a code block within a child for a top-level opener.
         ((and pos (eq ch ?\[) (setq marker (djot--footnote-def-match line)))
          (setq i (1- (djot--indented-end
                       lines i limit (substring line (cdr marker)) active))))
         ((and pos (djot--list-plausible-p line pos)
               (not (and (memq ch '(?- ?*)) (djot--thematic-break-p line)))
               (setq marker (djot--list-marker-match line)))
          (let ((first (substring line (djot--lm-body-start marker))))
            (setq i (1- (djot--indented-end lines i limit first active)))))
         ((and ch (memq (djot--block-line-kind line pos) '(paragraph caption)))
          ;; Apparent opening fences in a paragraph are literal.
          (setq i (1- (djot--text-end lines i limit active)))))
        (setq i (1+ i))))
    (dolist (entry stack) (puthash (car entry) limit ends))
    (cons (or close limit) ends)))

(defsubst djot--push-paragraph-line (line start ctx events partial
                                          &optional item)
  "Push LINE from START onto EVENTS using CTX.  PARTIAL means no final LF.
ITEM selects the trimming rule for single-line list items."
  (djot--source-inline 'paragraph line start (length line))
  (push '(start paragraph nil) events)
  (setq events
        (djot--push-inlines
         (djot--paragraph-last-line line partial item) ctx events
         (not partial) start))
  (cons '(end paragraph) events))

(defsubst djot--push-paragraph (lines attrs ctx events partial)
  "Push a paragraph with ATTRS onto reversed EVENTS using CTX.
LINES is an owned list in reverse order.  PARTIAL means no final LF."
  (setcar lines (djot--paragraph-last-line (car lines) partial))
  (push (if attrs (list 'start 'paragraph attrs) '(start paragraph nil)) events)
  (setq events (if (cdr lines)
                   (djot--push-multiline-paragraph
                    (nreverse lines) ctx events (not partial))
                 (djot--push-inlines (car lines) ctx events (not partial))))
  (cons '(end paragraph) events))

(defun djot--push-code-block (lines start end indent info attrs events
                                     &optional ctx)
  "Emit code or raw text in LINES from START up to END onto EVENTS.
Strip INDENT spaces or tabs and use the fence INFO and block ATTRS.
CTX distinguishes an unterminated final line from a container boundary."
  (let* ((count (- end start))
         (partial (and ctx (djot--partial-end-p ctx lines end)))
         (parts (if (and (zerop indent) (< end (length lines)))
                    (let ((copy (substring lines start (1+ end))))
                      (aset copy count "")
                      copy)
                  (let ((copy (make-vector (if partial count (1+ count)) "")))
                    (dotimes (j count)
                      (aset copy j
                            (djot--strip-indent
                             (aref lines (+ start j)) indent)))
                    copy)))
         (body (mapconcat #'identity parts "\n")))
    (if (string-prefix-p "=" info)
        (cons (list 'raw-block (substring info 1) body) events)
      (push (if (and (null attrs) (string-empty-p info))
                '(start code-block (:lang "" :attrs nil))
              (list 'start 'code-block (list :lang info :attrs attrs)))
            events)
      (unless (string-empty-p body)
        (push (list 'str body) events))
      (cons '(end code-block) events))))

(defun djot--push-heading (ctx heading attrs events section-owner line pos)
  "Push HEADING with ATTRS onto reversed EVENTS using CTX.
Only top-level headings have a SECTION-OWNER parser.  Nested headings
carry their own ID instead of putting it on a section."
  (let* ((nested (not section-owner))
         (level (djot--heading-level heading))
         (inlines (djot--parse-inlines (djot--heading-text heading) ctx))
         (explicit-id (cdr (assoc "id" attrs)))
         (known-id (and (not explicit-id) (djot--heading-id heading)))
         (registered (and known-id (not (djot--heading-multiline heading))
                          (eq (caar inlines) 'str) (null (cdr inlines))))
         (plain (unless registered (djot--events-plain-text inlines)))
         (id (or explicit-id known-id
                 (djot--slugify plain (djot--ctx-used-ids ctx))))
         ;; An explicit ID moves the entire group to the section.
         ;; With an automatic ID, user attributes stay on the heading.
         (heading-attrs
          (cond
           ((and nested (not explicit-id)) (cons (cons "id" id) attrs))
           ((or nested (not explicit-id)) attrs))))
    (djot--record-definition 'heading id line pos)
    ;; Inline markup can give a heading a second, plain-text reference label.
    (unless registered
      (let ((links (djot--ctx-links ctx)) (label (djot--normalize-ref plain)))
        (unless (or (string-empty-p label) (gethash label links))
          (puthash label (cons (concat "#" id) nil) links))))
    (unless nested
      (let ((sections (djot--parser-sections section-owner)))
        (while (and sections (>= (car sections) level))
          (push '(end section) events)
          (pop sections))
        (push (list 'start 'section
                    (if explicit-id attrs (list (cons "id" id))))
              events)
        (djot--parser-set-sections section-owner (cons level sections))))
    (push (if (and (null heading-attrs) (<= level 6))
              (aref djot--bare-heading-starts level)
            (list 'start 'heading (list :level level :attrs heading-attrs)))
          events)
    (cons '(end heading) (nconc (nreverse inlines) events))))

(defun djot--quote-body (lines start limit offset)
  "Read a quote at START before LIMIT in LINES, starting at OFFSET.
Return its unprefixed lines and the next line index."
  (let* ((first (substring (aref lines start) offset))
         (state (djot--container-state
                 nil first (djot--first-nonblank-pos first)))
         (body (list first))
         (i (1+ start))
         done)
    (while (and (< i limit) (not done))
      (let* ((line (aref lines i))
             (pos (djot--first-nonblank-pos line))
             (marker (and pos (djot--quote-content-start line pos))))
        (cond
         (marker
          (let ((text (substring line marker)))
            (setq state (djot--container-state
                         state text (djot--first-nonblank-pos text)))
            (push text body)))
         ((djot--lazy-line-p state line pos)
          (push (if (zerop pos) line (substring line pos)) body))
         (t (setq done t))))
      (unless done (setq i (1+ i))))
    (cons (vconcat (nreverse body)) i)))

(defsubst djot--block-heading (lines index limit source-pre)
  "Read a heading at INDEX in LINES, bounded by LIMIT.
SOURCE-PRE holds the original prescan records, even inside a div.
Reuse a reserved ID only when the whole heading fits in this reader."
  (let ((row (and source-pre (aref source-pre index))))
    (if (and (vectorp row) (eq (djot--heading-tag row) 'heading)
             (<= (djot--heading-next row) limit))
        row
      (let ((match (djot--heading-match (aref lines index))))
        (and match (djot--read-heading lines index limit match))))))

(defun djot--parse-block-batch (parser stop)
  "Push complete blocks onto PARSER's reversed events until line STOP.
STOP is a soft, zero-based limit.  Use zero for the next block only."
  ;; Start without a work stack.  Most Pull batches finish in this call.
  (let ((stack (djot--read-blocks parser stop)))
    (when stack (djot--parser-set-events parser (djot--run-blocks stack)))))

;; The stack's car is the reversed event list.  Its cdr contains frames
;; and closing events in execution order.  Only the root has a soft stop.
(defun djot--run-blocks (stack)
  "Drain STACK iteratively and return the extended reversed events."
  (while (cdr stack)
    (let ((frame (pop (cdr stack))))
      (cond
       ((consp frame) (push frame (car stack)))
       ((eq (djot--frame-tag frame) 'blocks)
        (djot--read-blocks (djot--bframe-parser frame)
                           (djot--bframe-stop frame) stack frame))
       ((eq (djot--frame-tag frame) 'list) (djot--push-list frame stack))
       ((eq (djot--frame-tag frame) 'body)
        (djot--push-blocks (djot--body-frame-lines frame)
                           (djot--body-frame-ctx frame) stack))
       (t (error "Unknown block frame %S" (djot--frame-tag frame))))))
  (car stack))

(defun djot--read-blocks (parser stop &optional stack frame)
  "Read PARSER up to STOP or resume a suspended FRAME on STACK.
Return nil for a completed root batch, or the stack of pending work.
FRAME holds [blocks parser stop limit outer-limits div-ends].
The root cursor lives in PARSER, even during a suspension.  A child
has nil in both parser and stop slots and owns [lines index context]
at the end of its frame.  LIMIT bounds all reads, including lookahead."
  (let* ((lines (if parser (djot--parser-lines parser)
                  (djot--bframe-lines frame)))
         (i (if parser (djot--parser-index parser) (djot--bframe-index frame)))
         (ctx (if parser (djot--parser-ctx parser) (djot--bframe-ctx frame)))
         (stop (or stop (length lines)))
         (n (if frame (djot--bframe-limit frame) (length lines)))
         (outer-limits (and frame (djot--bframe-outer-limits frame)))
         (div-ends (and frame (djot--bframe-div-ends frame)))
         ;; BEFORE identifies an empty batch by tail identity.  While
         ;; suspended, the latest event head lives on STACK alone.
         (before (and parser (djot--parser-events parser)))
         (events (if stack (car stack) before))
         ;; A div keeps source coordinates but shortens the read limit.
         ;; General prescan shortcuts apply only outside all divs.
         (source-p (and parser (eq lines (djot--ctx-lines ctx))))
         (fpos-vec (and source-p (djot--ctx-fpos ctx)))
         (source-pre (and source-p (djot--ctx-pre ctx)))
         (pre-vec (and (not outer-limits) source-pre))
         attr-groups child)
    ;; Skip leading blanks and definitions even if we have reached STOP.
    ;; Keep attributes with their block and finish any open divs.
    (while (and (not child)
                (or outer-limits
                    (and (< i n) (or (< i stop) (eq events before)
                                     attr-groups))))
      (let* ((line (and (< i n) (aref lines i)))
             (pre (and pre-vec (aref pre-vec i)))
             (fpos (and line (djot--line-fpos lines fpos-vec i))))
        (cond
         ;; Close a div only after the final child has returned.  Multiple
         ;; levels can share an implicit end at the containing boundary.
         ((null line)
          (push '(end div) events)
          (setq n (pop outer-limits) i (min (1+ i) n) attr-groups nil)
          (unless outer-limits
            (setq pre-vec source-pre div-ends nil)))

         ;; Blank line
         ((null fpos)
          (setq attr-groups nil i (1+ i)))

         ;; An isolated paragraph needs no continuation scan or line list.
         ((and (not attr-groups)
               (or (= (1+ i) n)
                   (if fpos-vec
                       (null (aref fpos-vec (1+ i)))
                     ;; Child vectors lack prescan positions.  Pass the
                     ;; body start directly instead of copying a suffix.
                     (and (> fpos 0) (djot--blank-line-p (aref lines (1+ i))))))
               (or (eq pre 'paragraph)
                   (and (not pre)
                        (not (aref djot--subblock-starter-table
                                   (aref line fpos)))
                        (not (djot--list-plausible-p line fpos)))))
          (setq i (1+ i)
                events (djot--push-paragraph-line
                        line fpos ctx events (djot--partial-end-p ctx lines i)))
          ;; Leave the separator for the next refill on a single-block pull.
          (when (and (< i n) (< i stop)) (setq i (1+ i))))

         ;; Memoized top-level definition or orphan caption.
         ((integerp pre)
          (when djot--source-block-function
            (let ((note (djot--footnote-def-match line)))
              (djot--source-block
               (cond ((eq (aref line fpos) ?^) 'caption)
                     (note 'footnote-definition)
                     (t 'link-definition))
               line fpos lines pre (cdr note))))
          (setq i pre attr-groups nil))

         ;; Keep groups separate until the target block is known.
         ((let ((res (if pre-vec
                         (and (consp pre) pre)
                       (and (= (aref line fpos) ?\{)
                            (djot--try-block-attrs lines i n)))))
            (when res
              (djot--source-block 'attributes line fpos lines (cdr res))
              (push (car res) attr-groups)
              (setq i (cdr res))
              t)))

         ;; Memoized top-level fenced code block / raw block
         ((and (vectorp pre) (eq (djot--code-pre-tag pre) 'code))
          (let ((info (djot--code-pre-info pre))
                (close-line (djot--code-pre-close-line pre))
                (next-line (djot--code-pre-next-line pre)))
            (djot--source-block
             (if (string-prefix-p "=" info) 'raw-block 'code-block)
             line fpos lines next-line (length line)
             (and (< close-line next-line) close-line))
            (setq events
                  (djot--push-code-block
                   lines (1+ i) close-line (djot--code-pre-indent pre)
                   info (djot--finish-attrs attr-groups) events ctx)
                  i next-line
                  attr-groups nil)))

         (t
          (let ((fc (aref line fpos))
                (pending-attrs (djot--finish-attrs attr-groups))
                match heading)
            (setq attr-groups nil)
            (cond
             ;; Inside a container there may be no prescan record.
             ((and (= fc ?^) (djot--caption-start line fpos))
              (setq i (djot--text-end lines i n))
              (djot--source-block 'caption line fpos lines i))

             ;; Link reference definition (inside containers)
             ((and (= fc ?\[) (not pre-vec) (djot--link-def-match line))
              (setq i (1+ i))
              (while (and (< i n) (djot--link-continuation (aref lines i) fpos))
                (setq i (1+ i)))
              (djot--source-block 'link-definition line fpos lines i))

             ;; Footnote definition (inside containers)
             ((and (= fc ?\[) (not pre-vec)
                   (setq match (djot--footnote-def-match line)))
              (setq i (djot--indented-end
                       lines i n (substring line (cdr match))))
              (djot--source-block 'footnote-definition line fpos lines i
                                  (cdr match)))

             ;; Thematic break
             ((and (or (= fc ?-) (= fc ?*)) (djot--thematic-break-p line))
              (djot--source-block 'thematic-break line fpos lines (1+ i))
              (push (if pending-attrs
                        (list 'thematic-break pending-attrs)
                      '(thematic-break nil))
                    events)
              (setq i (1+ i)))

             ((and (= fc ?#)
                   (setq heading
                         (djot--block-heading lines i n source-pre)))
              (djot--source-block 'heading line fpos lines
                                  (djot--heading-next heading)
                                  (+ fpos (djot--heading-level heading)))
              (setq events
                    (djot--push-heading
                     ctx heading pending-attrs events
                     (unless outer-limits parser) line fpos)
                    i (djot--heading-next heading)))

             ;; Fenced code and raw blocks inside containers.
             ((and (not pre-vec) (memq fc '(?` ?~))
                   (setq match (djot--code-fence-match line)))
              (let ((ch (car match)) (width (cadr match)) (start (1+ i)))
                (setq i start)
                (while (and (< i n)
                            (not (djot--code-fence-close-p
                                  (aref lines i) ch width)))
                  (setq i (1+ i)))
                (setq events
                      (djot--push-code-block
                       lines start i (nth 3 match) (nth 2 match)
                       pending-attrs events ctx))
                (djot--source-block
                 (if (string-prefix-p "=" (nth 2 match)) 'raw-block 'code-block)
                 line fpos lines (min (1+ i) n) (length line) (and (< i n) i))
                (when (< i n) (setq i (1+ i)))))

             ;; The closing fence bounds every block reader inside the div.
             ((and (= fc ?:) (setq match (djot--div-fence-match line)))
              (let* ((cls (cadr match))
                     (attrs (if (string-empty-p cls) pending-attrs
                              (djot--attrs-merge
                               pending-attrs (list (cons "class" cls)))))
                     (close (and div-ends (gethash i div-ends))))
                (unless close
                  (let ((bounds
                         (djot--scan-div lines i n (car match) div-ends)))
                    (setq close (car bounds) div-ends (cdr bounds))))
                (djot--source-block 'div line fpos lines (min n (1+ close))
                                    (length line) (and (< close n) close))
                (push (if attrs (list 'start 'div attrs) '(start div nil))
                      events)
                (push n outer-limits)
                (setq n (min close n) i (1+ i) pre-vec nil)))

             ((and (= fc ?>) (setq match (djot--quote-content-start line fpos)))
              (let ((quote (djot--quote-body lines i n match)))
                (push (if pending-attrs
                          (list 'start 'blockquote pending-attrs)
                        '(start blockquote nil))
                      events)
                (djot--source-block 'blockquote line fpos lines (cdr quote)
                                    match)
                (setq i (cdr quote)
                      child (vector 'body (car quote)
                                    (djot--child-context
                                     ctx lines i (car quote))))))

             ((and (not (eq pre 'paragraph))
                   (djot--list-plausible-p line fpos)
                   (setq match (djot--list-marker-match line)))
              (let ((res (djot--parse-list lines i match pending-attrs ctx n)))
                (djot--source-block 'list line fpos lines (car res))
                (setq i (car res) child (cdr res))))

             ((and (= fc ?|) (setq match (djot--table-row line fpos)))
              (let ((res (djot--parse-table
                          lines i match pending-attrs ctx events n)))
                (djot--source-block 'table line fpos lines (cdr res))
                (setq events (car res) i (cdr res))))

             (t
              (let ((para-lines
                     (list (if (= fpos 0) line (substring line fpos))))
                    cfp)
                (setq i (1+ i))
                (while (and (< i n)
                            (setq cfp (djot--line-fpos lines fpos-vec i)))
                  (let ((cur (aref lines i)))
                    (push (if (= cfp 0) cur (substring cur cfp)) para-lines))
                  (setq i (1+ i)))
                (djot--source-block 'paragraph line fpos lines i)
                (setq events
                      (djot--push-paragraph
                       para-lines pending-attrs ctx events
                       (djot--partial-end-p ctx lines i)))
                ;; Decide whether the last line was terminated before
                ;; consuming the separator in a multi-block batch.
                (when (and (< i n) (< i stop)) (setq i (1+ i)))))))))))
    (when parser (djot--parser-set-index parser i))
    (cond (stack (setcar stack events))
          (child (setq stack (list events)))
          (t (djot--parser-set-events parser events)))
    (when child
      ;; Schedule in reverse order: resume here after the child and
      ;; its closer.  A list frame schedules its own closing event.
      (when (or outer-limits (and (< i n) (< i stop)))
        ;; Save the root only if it has work left after the child.
        (if (not frame)
            (setq frame (vector 'blocks parser stop n outer-limits div-ends))
          (unless parser (djot--bframe-set-index frame i))
          (djot--bframe-set-limit frame n)
          (djot--bframe-set-outer-limits frame outer-limits)
          (djot--bframe-set-div-ends frame div-ends))
        (push frame (cdr stack)))
      (when (eq (djot--frame-tag child) 'body)
        (push '(end blockquote) (cdr stack)))
      (push child (cdr stack)))
    stack))

(defun djot--close-sections (parser)
  "Push closing events for open sections onto PARSER's reversed events."
  (let ((events (djot--parser-events parser)))
    (dolist (_ (djot--parser-sections parser))
      (push '(end section) events))
    (djot--parser-set-sections parser nil)
    (djot--parser-set-events parser events)))

(defun djot--parse-blocks (parser)
  "Parse all remaining blocks of PARSER and return the reversed events."
  (djot--parse-block-batch parser (length (djot--parser-lines parser)))
  (djot--close-sections parser))

(defun djot--list-start-event (lm tight attrs)
  "Return a list opener for marker LM, tightness TIGHT and ATTRS."
  (let ((kind (djot--lm-kind lm)))
    (if (and (eq kind 'bullet) (null attrs))
        (if tight
            '(start list (:kind bullet :tight t
                                :style nil :start nil :attrs nil))
          '(start list (:kind bullet :tight nil
                              :style nil :start nil :attrs nil)))
      (list 'start 'list (list :kind kind :tight tight
                               :style (djot--lm-style lm)
                               :start (djot--lm-start lm)
                               :attrs attrs)))))

(defun djot--chain-continuations (lines list-p)
  "Classify the lines following a container prefix in LINES.
Return t for ordinary lazy continuations.  For a list (LIST-P), return
(INDENT . TIGHT) when all paragraphs share positive indentation.  Leave
ambiguous lines and potential sibling items to the full block reader."
  (let ((i 1) (n (length lines)) (tight t) indent special fence)
    (catch 'stop
      (while (< i n)
        (let* ((line (aref lines i)) (pos (djot--first-nonblank-pos line)))
          (cond
           ;; Blanks inside code do not loosen a list.  With block
           ;; starts, leave trailing separators to the full reader.
           ((not pos)
            (when (or fence (and special (= (1+ i) n)))
              (throw 'stop nil))
            (setq tight nil))
           ((or (and indent (not (eq (zerop indent) (zerop pos))))
                (and (djot--list-plausible-p line pos)
                     (djot--list-marker-match line t pos))
                (/= (djot--leading-spaces line) pos))
            (throw 'stop nil))
           (t
            ;; A definition or fence cannot interrupt a list ancestor
            ;; while the line is still indented under that marker.
            (let ((ch (aref line pos)))
              (when (aref djot--subblock-starter-table ch)
                (unless (and list-p (> pos 0)) (throw 'stop nil))
                (setq special t)
                (when (memq ch '(?` ?~)) (setq fence t))))
            (setq indent (if indent (min pos indent) pos)))))
        (setq i (1+ i)))
      (cond ((or (null indent) (zerop indent)) tight)
            (list-p (cons indent tight))))))

(defun djot--peel-container-chain (lines continuation &optional stack)
  "Return the inner body of LINES, wrapping it in events if STACK is given.
CONTINUATION is the result of `djot--chain-continuations'.  Each list
level consumes its own indent plus one space, regardless of marker width.
Keep the last marker for normal parsing, including item whitespace rules."
  (let* ((events (car stack))
         (line (aref lines 0))
         (limit (length line))
         (pos 0)
         (last-start 0)
         (indent (car-safe continuation))
         (tight (or (eq continuation t) (cdr continuation)))
         (consumed 0)
         pending next closers)
    ;; A suffix of stars, dashes and spaces may be a thematic break.
    ;; Locate it once instead of testing the rest of the line at each level.
    (while (and (> limit 0) (memq (aref line (1- limit)) '(?- ?* ?\s ?\t)))
      (setq limit (1- limit)))
    (while (and (< pos limit)
                (or (not indent) (not pending)
                    (< (+ consumed (djot--lm-indent pending)) indent))
                (setq next (or (and (not indent)
                                    (djot--quote-content-start line pos))
                               (djot--list-marker-match line nil pos)))
                (or (integerp next)
                    (not (eq (djot--lm-kind next) 'definition))))
      ;; A quote has only a body offset.  A list also carries task and
      ;; numbering metadata.  Neither can have siblings in this slice.
      (cond
       ((integerp pending)
        (djot--source-block 'blockquote line last-start lines
                            (length lines) pending)
        (push '(start blockquote nil) events)
        (push '(end blockquote) closers))
       (pending
        (when indent
          (setq consumed (+ consumed 1 (djot--lm-indent pending))))
        (when stack
          (djot--source-block 'list line last-start lines (length lines))
          (djot--source-block 'list-item line last-start lines (length lines)
                              (djot--lm-body-start pending))
          (push (djot--list-start-event pending tight nil) events)
          (push (djot--list-item-start-event (djot--lm-task pending) tight)
                events)
          (push '(end list) closers)
          (push '(end list-item) closers))))
      (setq pending next
            last-start pos
            pos (if (integerp next) next (djot--lm-body-start next))))
    (when (> last-start 0)
      (setq lines (copy-sequence lines))
      (aset lines 0 (substring line last-start))
      ;; Remove the shared indentation once, after counting all levels.
      (when (> consumed 0)
        (dotimes (i (1- (length lines)))
          (let ((text (aref lines (1+ i))))
            (aset lines (1+ i) (if (djot--blank-line-p text) ""
                                 (substring text consumed)))))))
    (when stack
      (setcar stack events)
      (setcdr stack (nconc closers (cdr stack))))
    lines))

(defun djot--schedule-blocks (lines ctx stack)
  "Schedule an entire child source LINES with CTX on STACK."
  (push (vector 'blocks nil nil (length lines) nil nil lines 0 ctx)
        (cdr stack)))

(defun djot--push-blocks (lines ctx stack)
  "Emit a simple body or schedule child blocks from LINES with CTX on STACK."
  (let* ((first (and (> (length lines) 0) (aref lines 0)))
         (pos (and first (djot--first-nonblank-pos first)))
         (quoted (and pos (= (aref first pos) ?>)))
         (depth (and quoted (djot--strip-common-quotes lines)))
         (list-p (and pos (not quoted) (djot--list-plausible-p first pos)))
         continuation)
    (cond
     ((and depth (> depth 0))
      (dotimes (_ depth)
        (push '(start blockquote nil) (car stack))
        (push '(end blockquote) (cdr stack)))
      (push (vector 'body lines ctx) (cdr stack)))
     ((and (or quoted list-p)
           (setq continuation (or (= (length lines) 1)
                                  (djot--chain-continuations lines list-p))))
      (let ((body (djot--peel-container-chain lines continuation stack)))
        (unless (eq body lines)
          (setq ctx (djot--child-context ctx lines (length lines) body)))
        (djot--schedule-blocks body ctx stack)))
     ((and pos (= (length lines) 1)
           (not (aref djot--subblock-starter-table (aref first pos))))
      (setcar stack (djot--push-paragraph-line
                     first pos ctx (car stack)
                     (eq lines (djot--ctx-partial ctx)))))
     (t (djot--schedule-blocks lines ctx stack)))))

(defun djot--disambiguate-roman-style (lines start-idx first-lm limit)
  "Resolve Roman or alpha FIRST-LM in LINES at START-IDX before LIMIT."
  (let ((style (djot--lm-style first-lm))
        (inner (djot--lm-inner first-lm))
        (delim (djot--lm-marker first-lm))
        (indent (djot--lm-indent first-lm)))
    (if (and (memq style '(lower-roman upper-roman))
             (= (length inner) 1)
             (< (1+ start-idx) limit))
        (let* ((nxt-lm (djot--list-marker-match (aref lines (1+ start-idx)))))
          (if (and nxt-lm
                   (eq (djot--lm-kind nxt-lm) 'ordered)
                   (string= (djot--lm-marker nxt-lm) delim)
                   (= (djot--lm-indent nxt-lm) indent)
                   (eq (djot--lm-style nxt-lm)
                       (if (eq style 'lower-roman) 'lower-alpha 'upper-alpha))
                   (= (length (djot--lm-inner nxt-lm)) 1)
                   (= (aref (djot--lm-inner nxt-lm) 0) (1+ (aref inner 0))))
              (let* ((new-style (if (eq style 'lower-roman)
                                    'lower-alpha
                                  'upper-alpha))
                     (new-start (if (eq new-style 'lower-alpha)
                                    (1+ (- (aref inner 0) ?a))
                                  (1+ (- (aref inner 0) ?A))))
                     (copy (copy-sequence first-lm)))
                (djot--lm-set-style copy new-style)
                (djot--lm-set-start copy new-start)
                copy)
            first-lm))
      first-lm)))

(defun djot--push-definition-item (item ctx stack)
  "Emit a term and schedule the definition from ITEM with CTX on STACK.
The car holds an optional source line, the cdr a string or line vector."
  (let* ((item-body (cdr item))
         (lines (if (stringp item-body)
                    (list item-body)
                  (append item-body nil)))
         (first-line (or (car lines) ""))
         term-lines)
    (if (djot--code-fence-match first-line)
        ;; A fence immediately after the list marker starts a definition
        ;; with an empty term.  Strip up to one more leading space per line.
        (setq lines (cons first-line
                          (mapcar (lambda (line) (djot--strip-indent line 1))
                                  (cdr lines))))
      ;; The first blank line separates the term from its block content.
      (while (and lines (not (djot--blank-line-p (car lines))))
        (push (djot--trim-ws (pop lines)) term-lines))
      (while (and lines (djot--blank-line-p (car lines)))
        (pop lines)))
    (push '(start term nil) (car stack))
    (let ((term (mapconcat #'identity (nreverse term-lines) "\n")))
      (djot--source-inline 'term term 0 (length term))
      (setcar stack (djot--push-inlines term ctx (car stack))))
    (push '(end term) (car stack))
    (push '(start definition nil) (car stack))
    (let* ((body (vconcat lines))
           (child (djot--child-context ctx item-body (length item-body) body)))
      ;; The body is a suffix of the item.  After the batch is reversed
      ;; the saved cons leads directly to the events for this definition.
      (when (car item)
        (let ((end (+ (car item)
                      (if (stringp item-body) 1 (length item-body)))))
          (funcall djot--definition-item-function
                   (car item) (- end (length body)) end (car stack))))
      (when (and djot--source-block-function (> (length body) 0))
        (djot--source-block 'definition (aref body 0) 0 body (length body)))
      (push '(end definition) (cdr stack))
      (push (vector 'body body child) (cdr stack)))))

(defsubst djot--push-list-line (line ctx stack)
  "Emit a simple item LINE with CTX on STACK, or return a child body."
  (let ((start (djot--first-nonblank-pos line)))
    (when start
      (if (or (aref djot--subblock-starter-table (aref line start))
              (djot--list-plausible-p line start t))
          (vector line)
        (setcar stack (djot--push-paragraph-line
                       line start ctx (car stack)
                       (eq line (djot--ctx-partial ctx)) t))
        nil))))

(defun djot--push-list (frame stack)
  "Emit items from FRAME until a child needs to run on STACK.
FRAME holds [list remaining-items definition tight context opener].
Consume the opener once and handle simple items without suspending."
  (let ((items (djot--lframe-items frame))
        (definition (djot--lframe-definition frame))
        (tight (djot--lframe-tight frame))
        (ctx (djot--lframe-ctx frame))
        pending)
    (when (djot--lframe-opener frame)
      (push (djot--lframe-opener frame) (car stack))
      (djot--lframe-set-opener frame nil))
    (while (and items (not pending))
      (let* ((item (pop items))
             (body (cdr item)))
        (if definition
            (setq pending item)
          (push (djot--list-item-start-event (car item) tight) (car stack))
          (if (vectorp body)
              (setq pending body)
            (setq pending (djot--push-list-line body ctx stack))
            (when pending
              (setq ctx (djot--child-context ctx body (length body) pending))))
          (unless pending (push '(end list-item) (car stack))))))
    (if (not pending)
        (push '(end list) (car stack))
      (if (null items)
          (push '(end list) (cdr stack))
        (djot--lframe-set-items frame items)
        (push frame (cdr stack)))
      (if definition
          (djot--push-definition-item pending ctx stack)
        (push '(end list-item) (cdr stack))
        (push (vector 'body pending ctx) (cdr stack))))))

(defun djot--parse-list (lines start-idx first-lm attrs ctx n)
  "Read a list in LINES from START-IDX before N, starting with FIRST-LM.
Return (NEXT-IDX . FRAME) with ATTRS and CTX for emission in source order."
  (let* ((first-lm (djot--disambiguate-roman-style lines start-idx first-lm n))
         (kind (djot--lm-kind first-lm))
         (marker (djot--lm-marker first-lm))
         (style (djot--lm-style first-lm))
         (base-indent (djot--lm-indent first-lm))
         (top-p (eq lines (djot--ctx-lines ctx)))
         (fpos-vec (and top-p (djot--ctx-fpos ctx)))
         (i start-idx)
         (items nil)
         (tight t)
         (saw-blank nil))
    (let ((prev-ended-with-sublist nil)
          (cur-lm first-lm))
      (while (and (< i n) cur-lm
                  (eq (djot--lm-kind cur-lm) kind)
                  (<= (djot--lm-indent cur-lm) base-indent)
                  (string= (djot--lm-marker cur-lm) marker)
                  (or (not (eq kind 'ordered))
                      (eq (djot--lm-style cur-lm) style)
                      ;; A single Roman letter can continue an alphabetic list
                      ;; across adjacent items.
                      (and (not saw-blank)
                           (memq style '(lower-alpha upper-alpha))
                           (eq (djot--lm-style cur-lm)
                               (if (eq style 'lower-alpha)
                                   'lower-roman 'upper-roman))
                           (= (length (djot--lm-inner cur-lm)) 1))))
        (setq base-indent (djot--lm-indent cur-lm))
        (when (and saw-blank (not prev-ended-with-sublist)) (setq tight nil))
        (let* ((line (aref lines i))
               (body (djot--lm-body-start cur-lm))
               (text (substring line body))
               (single (and top-p (= n (length lines))
                            (eq (aref (djot--ctx-pre ctx) i) 'single-item)))
               (state (unless single
                        (djot--container-state
                         nil text (djot--first-nonblank-pos text))))
               ;; A first-line fence begins at the body column.  Later
               ;; lines have already lost base-indent plus one space.
               (item-lines
                (list (if (consp state)
                          (concat (make-string (- body base-indent 1) ?\s) text)
                        text)))
               (item-saw-internal-blank nil)
               (ended-with-sublist nil)
               ;; Plain definition text will lose all indentation when
               ;; read as a term or paragraph.  Keep the original line
               ;; until a nested block might need the relative indent.
               (plain (and (eq kind 'definition) (not (consp state))))
               ;; Definition items have no task status.  During indexing
               ;; use that slot to carry the item's original line number.
               (item-task (if (and djot--definition-item-function top-p
                                   (eq kind 'definition))
                              i (djot--lm-task cur-lm))))
          (setq i (1+ i) saw-blank nil)
          ;; Consume trailing blank lines for list tightness even
          ;; when we already know the end of the body.
          (let ((cont (or (not single)
                          (and (< i n)
                               (null (djot--line-fpos lines fpos-vec i))))))
            (while (and cont (< i n))
              (let* ((cur (aref lines i))
                     (cfp (djot--line-fpos lines fpos-vec i)))
                (cond
                 ((null cfp)
                  (let ((j (1+ i)))
                    (while (and (< j n)
                                (null (djot--line-fpos lines fpos-vec j)))
                      (setq j (1+ j)))
                    (cond
                     ((and (< j n)
                           (> (djot--line-fpos lines fpos-vec j) base-indent))
                      ;; Keep all blank lines, including those inside code.
                      (setq item-lines
                            (nconc (make-list (- j i) "") item-lines))
                      ;; Blank lines inside a fence do not loosen the list.
                      (unless (consp state)
                        (if (let ((jfp (djot--line-fpos lines fpos-vec j)))
                              (and jfp
                                   (djot--list-plausible-p (aref lines j) jfp)
                                   (djot--list-marker-match
                                    (aref lines j) t jfp)))
                            (setq ended-with-sublist t)
                          (setq item-saw-internal-blank t)))
                      (setq state (djot--container-state state cur nil)
                            i j))
                     (t (setq saw-blank t i j cont nil)))))
                 ((> cfp base-indent)
                  (when (and plain
                             (or (aref djot--subblock-starter-table
                                       (aref cur cfp))
                                 (djot--list-plausible-p cur cfp)))
                    (setq plain nil))
                  (push (if plain cur (djot--strip-indent cur (1+ base-indent)))
                        item-lines)
                  (setq state (djot--container-state state cur cfp)
                        i (1+ i)))
                 ((djot--lazy-line-p state cur cfp)
                  (push (if (= cfp 0) cur (substring cur cfp)) item-lines)
                  (setq i (1+ i)))
                 (t (setq cont nil))))))
          (when item-saw-internal-blank (setq tight nil))
          (setq prev-ended-with-sublist ended-with-sublist)
          (djot--source-block 'list-item line base-indent lines i body)
          ;; A one-line item needs only its body string.
          (push (cons item-task
                      (if (cdr item-lines)
                          (vconcat (nreverse item-lines))
                        (car item-lines)))
                items)
          (setq cur-lm
                (and (< i n)
                     (let ((pos (djot--line-fpos lines fpos-vec i)))
                       (and pos (djot--list-plausible-p (aref lines i) pos)
                            (djot--list-marker-match (aref lines i)))))))))
    (unless saw-blank
      (setq ctx (djot--child-context ctx lines i (cdar items))))
    (cons i (vector 'list (nreverse items) (eq kind 'definition) tight ctx
                    (djot--list-start-event first-lm tight attrs)))))

(defun djot--table-caption (lines start limit ctx)
  "Find the final caption after a table at START in LINES before LIMIT.
Use CTX for line endings.  Return [TEXT ATTRS NEXT] or nil.
Leave separator lines and attributes for the next block unless
they belong to a caption."
  (let ((i start) groups result pos body group)
    (while (< i limit)
      (let ((line (aref lines i)))
        (setq pos (djot--first-nonblank-pos line))
        (cond
         ((not pos) (setq i (1+ i) groups nil))
         ((and (= (aref line pos) ?\{)
               (setq group (djot--try-block-attrs lines i limit)))
          (push (car group) groups)
          (setq i (cdr group)))
         ((setq body (djot--caption-start line pos))
          (let ((end (djot--text-end lines i limit))
                (parts (when (< body (length line))
                         (list (substring line body)))))
            (djot--source-block 'caption line pos lines end body)
            (setq i (1+ i))
            (while (< i end)
              (push (djot--trim-left-hws (aref lines i)) parts)
              (setq i (1+ i)))
            (when parts
              (setcar parts (djot--paragraph-last-line
                             (car parts) (djot--partial-end-p ctx lines end))))
            (let ((text (and parts (mapconcat #'identity (nreverse parts)
                                               "\n"))))
              (setq result (vector text (djot--finish-attrs groups) end)
                    groups nil))))
         (t (setq i limit)))))
    result))

(defun djot--parse-table (lines start-idx first-row attrs ctx events n)
  "Parse a table in LINES from START-IDX with FIRST-ROW already read.
Use ATTRS and CTX up to the exclusive limit N.  Push onto reversed
EVENTS and return (EVENTS . NEXT-IDX)."
  (let ((i (1+ start-idx))
        (rows (list first-row))
        caption row)
    (while (and (< i n) (setq row (djot--table-row (aref lines i))))
      (push row rows)
      (setq i (1+ i)))
    (when djot--source-block-function
      (let ((j i))
        (dolist (entry rows)
          (setq j (1- j))
          (when (eq (car entry) 'row)
            (djot--source-block 'table-row (aref lines j) 0 lines (1+ j))))))
    (setq caption (djot--table-caption lines i n ctx))
    (when caption (setq i (djot--caption-next caption)))
    (setq rows (nreverse rows))
    (let ((aligns nil))
      (push (if attrs (list 'start 'table attrs) '(start table nil)) events)
      (when (and caption (djot--caption-text caption))
        (push (list 'start 'caption (djot--caption-attrs caption)) events)
        (setq events
              (djot--push-inlines (djot--caption-text caption) ctx events
                                  (not (djot--partial-end-p ctx lines i))))
        (push '(end caption) events))
      (while rows
        (let ((row (pop rows)))
          (if (eq (car row) 'sep)
              (setq aligns (cdr row))
            ;; A separator immediately after this row makes it a header.
            (let ((head (eq (caar rows) 'sep)))
              (when head (setq aligns (cdr (pop rows))))
              (push (if head
                        '(start table-row (:head t))
                      '(start table-row (:head nil)))
                    events)
              (let ((al aligns))
                (dolist (cell (cdr row))
                  (push (djot--table-cell-start-event
                         head (or (pop al) 'default))
                        events)
                  (djot--source-inline 'table-cell cell 0 (length cell))
                  (setq events (djot--push-inlines cell ctx events))
                  (push '(end table-cell) events)))
              (push '(end table-row) events)))))
      (push '(end table) events)
      (cons events i))))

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

;; Body HTML renders "hi" as “hi”.  For !["hi"](u), `djot--insert-image'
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
      (while (and (< i len) (= (aref str i) ?`))
        (setq i (1+ i)))
      (when (= (- i hit) count)
        (setq found hit)))
    found))

(defsubst djot--slice-verbatim (str start end)
  "Extract verbatim slice STR[START..END), stripping backtick-adjacent spaces."
  (when (and (>= (- end start) 2)
             (= (aref str start) ?\s)
             (= (aref str (1+ start)) ?`))
    (setq start (1+ start)))
  (when (and (>= (- end start) 2)
             (= (aref str (1- end)) ?\s)
             (= (aref str (- end 2)) ?`))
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

(defconst djot--inline-special-re
  "[\n\\$`<\\[{_*^~'\"]\\|\\.\\.\\.\\|--\\|!\\[\\|:[a-zA-Z0-9_+-]"
  "Match inline triggers, skipping isolated dots, hyphens, colons and bangs.")

(defconst djot--plain-end-re
  (concat djot--inline-special-re "\\|]")
  "Stop at any inline trigger or possible end of a label.")

(defsubst djot--plain-close (str pos end marker)
  "Find MARKER before END in STR when the text from POS is plain."
  (let ((hit (string-match-p djot--plain-end-re str pos)))
    (and hit (< hit end) (= (aref str hit) marker) hit)))

(defsubst djot--plain-delimiter-close (str pos end marker first)
  "Find a simple closing MARKER for text at POS in STR before END.
FIRST is the character at POS, or nil at the slice boundary.  Reject
whitespace at either edge and leave explicit closers to the index."
  (and first (not (djot--ws-char-p first)) (/= first ?\})
       (let ((hit (djot--plain-close str pos end marker)))
         (and hit (> hit pos)
              (not (djot--ws-char-p (aref str (1- hit))))
              (or (= (1+ hit) end) (/= (aref str (1+ hit)) ?\}))
              hit))))

(defsubst djot--label-suffix-p (str close end)
  "Does the bracket at CLOSE in STR begin a suffix before END?"
  (and (< (1+ close) end) (memq (aref str (1+ close)) '(?\( ?\[ ?\{))))

(defsubst djot--quote-can-open-p (quote-char prev next)
  "Whether QUOTE-CHAR between PREV and NEXT can open a smart quote pair.
A single quote after most punctuation is an apostrophe, even at the
start of a formatted slice."
  (and next (not (djot--ws-char-p next))
       (or (= quote-char ?\")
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

(defun djot--push-multiline-paragraph (lines ctx events terminated)
  "Push paragraph LINES in document order onto reversed EVENTS using CTX.
TERMINATED indicates a physical newline after the final line.
Reuse whole lines up to the first inline trigger.  Markup can span any
number of subsequent lines, so parse the rest of the paragraph together."
  (let ((rest lines))
    (while (and rest (not (string-match-p djot--inline-special-re (car rest))))
      (unless (eq rest lines) (push '(softbreak) events))
      (push (list 'str (pop rest)) events))
    (cond
     ((null rest) events)
     ;; With only the last line left, emit the break without copying the line.
     ((null (cdr rest))
      (djot--push-inlines (car rest) ctx (cons '(softbreak) events) terminated))
     (t
      ;; Keep the boundary newline for a multiline comment that begins
      ;; here, so it is still treated as being inside the paragraph.
      (unless (eq rest lines) (push "" rest))
      (djot--push-inlines (mapconcat #'identity rest "\n") ctx events
                          terminated)))))

(defmacro djot--flush-text (run-start end-pos str full-len chunks events)
  "Flush pending literal slice RUN-START..END-POS and CHUNKS into EVENTS."
  `(if (null ,chunks)
       (when ,run-start
         (when (< ,run-start ,end-pos)
           (push (list 'str (if (and (= ,run-start 0) (= ,end-pos ,full-len))
                                ,str
                              (substring ,str ,run-start ,end-pos)))
                 ,events))
         (setq ,run-start nil))
     (when ,run-start
       (when (< ,run-start ,end-pos)
         (push (substring ,str ,run-start ,end-pos) ,chunks))
       (setq ,run-start nil))
     (push (list 'str (if (cdr ,chunks)
                          (apply #'concat (nreverse ,chunks))
                        (car ,chunks)))
           ,events)
     (setq ,chunks nil)))

(defun djot--parse-inlines (str ctx &optional start end)
  "Return inline events for STR[START..END) using CTX."
  (nreverse (djot--push-inlines str ctx nil nil start end)))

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

(defsubst djot--read-verbatim (str open limit events pairs)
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
      (djot--source-inline (if format-end 'raw-inline 'code)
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

(defun djot--open-run (str start close pairs opener events)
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
        (djot--source-inline (cadr opener) str start gap (1+ start) inner)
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
     ((= i end)
      (and (or terminated (= i (1+ pos)) (= (aref str (1+ pos)) ?\t)) end))
     ((= (aref str i) ?\n) (1+ i)))))

(defun djot--read-math (str pos end pairs)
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
          (djot--source-inline (if display 'display-math 'inline-math)
                               str pos (or (cdr group) after) body close)
          (vector (djot--slice-verbatim str body close) display
                  (car group) (or (cdr group) after)))))))

(defsubst djot--dash-end (str pos end)
  "Find the end of a dash run at POS in STR before END.
Leave the final hyphen of -} for the closing brace."
  (let ((i (1+ pos)))
    (while (and (< i end) (= (aref str i) ?-))
      (setq i (1+ i)))
    (if (and (< i end) (= (aref str i) ?\})) (1- i) i)))

(defsubst djot--symbol-close (str pos end)
  "Return the closing colon of a symbol at POS in STR before END."
  (let ((i (1+ pos)))
    (while (and (< i end) (aref djot--symbol-char-table (aref str i)))
      (setq i (1+ i)))
    (and (> i (1+ pos)) (< i end) (= (aref str i) ?:) i)))

(defconst djot--pair-re
  "[]\\`<[{_*^~'\"]\\|[=+-]}\\|:[a-zA-Z0-9_+-]"
  "Possible delimiters and starts of opaque inline tokens.")

(defconst djot--destination-pair-re (concat djot--pair-re "\\|[()]")
  "Include parentheses while checking a provisional destination.")

(defun djot--pair-code-end (str open end)
  "Skip the verbatim run at OPEN in STR, up to END."
  (let ((i (1+ open)))
    (while (and (< i end) (= (aref str i) ?`)) (setq i (1+ i)))
    (let* ((width (- i open))
           (close (djot--find-matching-backticks str i width end)))
      (if close
          (let ((next (+ close width)))
            (or (djot--raw-format-end str next end) next))
        end))))

(defconst djot--paren-slot 0)
(defconst djot--bracket-slot 1)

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

(djot--define-slots djot--opener
  key pos prev parent extra)

(djot--define-slots djot--pending
  opener close brackets)

(djot--define-slots djot--suffix
  kind target attrs resume)

(djot--define-slots djot--resume
  cursor closers tight)

(defsubst djot--pop-through (heads stack match)
  "Remove MATCH and all newer openers from STACK and update HEADS.
Frames hold [kind position previous-of-kind parent].  An optional
fifth slot is the first position of a run or the end of a link label.
Completed pairs have left the stack and cannot be invalidated here."
  ;; Parentheses inside a completed span no longer balance the URL.
  (let ((parens (aref heads djot--paren-slot)))
    (when parens
      (while (and parens (> (car parens) (djot--opener-pos match)))
        (pop parens))
      (aset heads djot--paren-slot parens)))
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
    (while (and (>= last first) (< pos end) (= (aref str pos) c)
                (or (= (1+ pos) end) (/= (aref str (1+ pos)) ?\})))
      (puthash last pos pairs)
      (setq last (1- last) pos (1+ pos)))
    (djot--opener-set-pos open last)
    pos))

(defun djot--inline-pairs (str start end)
  "Index competing openers in STR from START to END.
Each opener maps to its closer.  Quote closers also map to t since
they emit separate events.  No match means literal text.  A single
pass serves all child slices, including failed outer containers.
A suffix opener maps to the key end or the decoded destination.
An attribute opener maps to (ATTRS . END-POS), shared by all readers."
  (let ((pairs (make-hash-table :test #'eql :size 8))
        (heads (make-vector djot--head-count nil))
        (replay (cons start start))
        ;; Bracket balance is independent of opener eligibility.  A
        ;; quote can invalidate [ without deleting its literal ].
        ;; PENDING holds [label-opener label-end saved-brackets].
        ;; The ( slot in HEADS holds raw positions instead of frames.
        (i start) stack brackets pending)
    (while (and (< i end)
                (setq i (string-match-p
                         (if pending djot--destination-pair-re djot--pair-re)
                         str i))
                (< i end))
      (let* ((c (aref str i))
             (next (and (< (1+ i) end) (aref str (1+ i))))
             (after (1+ i)))
        (cond
         ((= c ?\\) (setq after (+ i 2)))
         ((= c ?`) (setq after (djot--pair-code-end str i end)))
         ((= c ?<)
          (when (djot--match-autolink str i end)
            (let* ((tail (match-end 0))
                   ;; Stop at the end of this autolink, even in a long
                   ;; series of URLs inside an unfinished label.
                   (close (and brackets (string-match-p "[]>]" str i))))
              (unless (and close (< (1+ close) tail)
                           (djot--label-suffix-p str close end))
                (setq after tail)))))
         ((= c ?:)
          (let ((close (djot--symbol-close str i end)))
            (when close (setq after (1+ close)))))
         ((= c ?\() (push i (aref heads djot--paren-slot)))
         ((= c ?\))
          ;; Commit only when no nested parenthesis or more recent
          ;; label still claims this closer.  All markup in the URL
          ;; stays local to the index and never emits child events.
          (cond
           ((aref heads djot--paren-slot)
            (pop (aref heads djot--paren-slot)))
           ((eq (djot--pending-opener pending) (aref heads djot--bracket-slot))
            (pcase-let ((`[,open ,close ,balance] pending))
              (let ((url (djot--scan-destination str (+ close 2) i pairs)))
                (when url
                  (puthash (djot--opener-pos open) close pairs)
                  (puthash (1+ close) (cons url after) pairs)
                  (setq stack (djot--pop-through heads stack open)
                        brackets balance)))
              (setq pending nil)))))
         ((= c ?\[)
          (setq stack (vector djot--bracket-slot i
                              (aref heads djot--bracket-slot) stack nil))
          (push i brackets)
          (aset heads djot--bracket-slot stack))
         ((= c ?\])
          (let* ((raw (pop brackets))
                 (open (aref heads djot--bracket-slot))
                 (pos (and open (djot--opener-pos open)))
                 (ref (and open (djot--opener-extra open)))
                 (note (and pos (= (aref str (1+ pos)) ?^))))
            (cond
             ((or note ref)
              (when (and pending note) (puthash i 'note-end pairs))
              (when ref (puthash (1+ ref) i pairs))
              (puthash pos (or ref i) pairs)
              (setq stack (djot--pop-through heads stack open)))
             ((and open (djot--label-suffix-p str i end)
                   ;; A suffix inside an unfinished comment cannot
                   ;; reach back to a label preceding the comment.
                   (or (>= i (cdr replay)) (> pos (car replay))))
              ;; Reusing the pending label or starting a nested target
              ;; disqualifies the previous destination.
              (when (and pending (or (eq open (djot--pending-opener pending))
                                     (eq next ?\()))
                (setq pending nil)
                (aset heads djot--paren-slot nil))
              (setq stack (djot--pop-through heads stack open))
              (cond
               ((eq next ?\[)
                ;; The reference is provisional.  A closer inside the
                ;; key can still match a delimiter outside the label.
                (djot--opener-set-extra open i)
                (aset heads djot--bracket-slot open)
                (push (1+ i) brackets)
                (setq stack open after (+ i 2)))
               ((eq next ?\()
                ;; The innermost inline target takes precedence.
                (let* ((start (+ i 2))
                       (tail (djot--plain-destination str start end)))
                  (if tail
                      (progn
                        (puthash pos i pairs)
                        (puthash after (cons (substring str start tail)
                                             (1+ tail)) pairs)
                        (setq after (1+ tail)))
                    ;; Keep the original [ eligible until a ) confirms
                    ;; the target or a competing pair discards it.
                    (setq pending (vector open i brackets)
                          stack open after start)
                    (aset heads djot--bracket-slot open))))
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
                   (eq (car brackets)
                       (djot--opener-pos (djot--opener-prev open)))
                   (/= (aref str (1+ (car brackets))) ?^))
              (aset heads djot--bracket-slot (djot--opener-prev open))))))
         ((= c ?\{)
          ;; _ and - can also begin keys, as in a{_lang=en}.  Keep
          ;; the marker pending, but skip the complete group once.
          (let* ((marker (or (assq next djot--delimiter-events)
                             (memq next '(?' ?\"))))
                 (group (and (or (not marker) (memq next '(?_ ?-)))
                             (djot--index-inline-attrs
                              str i end pairs replay))))
            (when marker
              (let ((key (1+ (aref djot--head-slots next))))
                (setq stack (vector key i (aref heads key) stack)
                      after (+ i 2))
                (aset heads key stack)))
            (when group (setq after (cdr group)))))
         (t
          (let* ((explicit (eq next ?\}))
                 (slot (aref djot--head-slots c))
                 (key (if explicit (1+ slot) slot))
                 (open (aref heads key))
                 (quote-p (memq c '(?' ?\")))
                 (prev (and (> i start) (aref str (1- i)))))
            (cond
             ((and open pending
                   (eq (djot--pending-opener pending)
                       (aref heads djot--bracket-slot))
                   (< (djot--opener-pos open) (djot--pending-close pending))
                   (or explicit (not (djot--ws-char-p prev))))
              ;; A target cannot close a marker from outside the link.
              nil)
             ((and open
                   (> i (+ (djot--opener-pos open) (if explicit 2 1)))
                   (or explicit (not (djot--ws-char-p prev))))
              (setq stack (djot--pop-through heads stack open))
              (if (= (length open) 4)
                  (progn
                    (puthash (djot--opener-pos open) i pairs)
                    (when quote-p (puthash i t pairs)))
                (setq after (djot--pair-run str i end open pairs))
                (when (>= (djot--opener-pos open) (djot--opener-extra open))
                  (aset heads key open)
                  (setq stack open))))
             ((and (not explicit) next
                   (if quote-p (djot--quote-can-open-p c prev next)
                     (not (djot--ws-char-p next))))
              (if (or quote-p (not (eq next c)))
                  (setq stack (vector key i open stack))
                ;; Adjacent identical markers cannot close one another.
                ;; Leave the last marker for an explicit closer or space.
                (while (and (< after end) (= (aref str after) c))
                  (setq after (1+ after)))
                (when (or (= after end) (= (aref str after) ?\})
                          (djot--ws-char-p (aref str after)))
                  (setq after (1- after)))
                (setq stack (vector key (1- after) open stack i)))
              (aset heads key stack))))))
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

(defmacro djot--unbraced-p (str checked)
  "Cache a successful brace check for STR in CHECKED.
On failure the caller builds the index, so neither path scans twice."
  `(or ,checked (setq ,checked (not (string-search "{" ,str)))))

(defmacro djot--pair-at (pairs str pos beg end)
  "Look up POS, indexing STR from BEG to END in PAIRS on first use.
A simple leaf cannot have competing openers, so delay indexing
until a complex case."
  `(gethash ,pos (or ,pairs
                     (setq ,pairs (djot--inline-pairs ,str ,beg ,end)))))

(defvar djot--reference-function nil
  "Optional observer of links, images and notes in a private source scan.
Called with the text, start, end and the event cell.  A formatted
implicit label fills the cell's car only when its closing event is read.")

(defun djot--push-inlines (str ctx events &optional terminated start end
                               label-kind)
  "Push inline events for STR[START..END) onto reversed EVENTS using CTX.
TERMINATED marks a physical line ending beyond the outermost slice.
LABEL-KIND is nil for ordinary text.  Both `image' and `reference' mark
paired quotes so label text can omit them.  Images also suppress notes.
Nested slices share one delimiter index and an explicit stack of frames."
  (let* ((full-len (length str))
         (beg (or start 0))
         (len (or end full-len))
         first-hit)
    (cond
     ((>= beg len) events)
     ((or (null (setq first-hit
                      (string-match-p djot--inline-special-re str beg)))
          (>= first-hit len))
      (cons (list 'str (if (and (= beg 0) (= len full-len))
                           str
                         (substring str beg len)))
            events))
     (t
      (let ((i first-hit)
            (run-start (and (> first-hit beg) beg))
            (chunks nil)
            ;; A later attribute can compete with an explicit opener
            ;; like {_k=v}_}.  Skip indexing links and apostrophes
            ;; only after ruling out braces once for the whole input.
            pairs unbraced
            ;; Only the current slice owns these gaps between closers.
            in-gap active-gaps
            ;; Dispatch sets CHILD to [start end closer resume] and
            ;; may supply gaps for a run or a deferred reference cell.
            child run-gaps deferred
            ;; Shared across slices.  REF-DEPTH counts only unresolved
            ;; implicit labels, not all links or images.
            frames (ref-depth 0) labels)
        (while (< i len)
          ;; At dispatch, i points to an inline trigger.  When set,
          ;; run-start begins the pending literal slice ending before i.
          ;; chunks holds earlier pieces of the same text, newest first.
          ;; For a\*b the escape saves "a" in chunks and starts the next
          ;; slice at "*".  Flushing pushes one (str "a*b") onto events,
          ;; which are also accumulated in reverse order.
          (let ((c (aref str i)))
            (pcase c
              ;; Newline -> softbreak
              (?\n
               (djot--flush-text run-start i str full-len chunks events)
               (push '(softbreak) events)
               (setq i (1+ i)))

              ;; Backslash escape, hard break or nonbreaking space.
              (?\\
               (let ((break-end (djot--hardbreak-end
                                 str i len (and terminated (not frames))))
                     (next (and (< (1+ i) len) (aref str (1+ i)))))
                 (cond
                  (break-end
                   (setq chunks (djot--hardbreak-chunks str run-start i chunks)
                         run-start nil)
                   (djot--flush-text run-start i str full-len chunks events)
                   (push '(hardbreak) events)
                   (setq i break-end))
                  ((eq next ?\s)
                   (djot--flush-text run-start i str full-len chunks events)
                   (push '(non-breaking-space) events)
                   (setq i (+ i 2)))
                  ((and next (djot--ascii-punct-p next))
                   (djot--source-inline 'escape str i (+ i 2) (1+ i))
                   (when (and run-start (< run-start i))
                     (push (substring str run-start i) chunks))
                   (setq run-start (1+ i)
                         i (+ i 2)))
                  (t
                   (unless run-start (setq run-start i))
                   (setq i (1+ i))))))

              (?`
               (djot--flush-text run-start i str full-len chunks events)
               (let ((result (djot--read-verbatim str i len events pairs)))
                 (setq events (car result) i (cdr result))))

              ;; Standard delimiters: _em_, *strong*, ^sup^, ~sub~
              ((or ?_ ?* ?^ ?~)
               (let* ((next (1+ i))
                      (after (and (< next len) (aref str next)))
                      (plain (and (not pairs)
                                  (djot--plain-delimiter-close
                                   str next len c after)))
                      (close (or plain
                                 (djot--pair-at pairs str i beg len))))
                 (unless close
                   (unless run-start (setq run-start i))
                   (setq i next)
                   (while (and (< i len) (= (aref str i) c)
                               (not (gethash i pairs)))
                     (setq i (1+ i))))
                 (when close
                   (djot--flush-text run-start i str full-len chunks events)
                   (let* ((end-pos (1+ close))
                          (group (djot--inline-attrs str end-pos len pairs))
                          (resume (or (cdr group) end-pos))
                          (pair (cdr (assq c djot--delimiter-events)))
                          (opener (car pair))
                          (closer (cadr pair)))
                     (push (if (car group)
                               (list 'start (cadr opener) (car group))
                             opener)
                           events)
                     (djot--source-inline (cadr opener) str i resume
                                          next close)
                     (cond
                      (plain
                       (push (list 'str (substring str next close)) events)
                       (push closer events)
                       (setq i resume))
                      ((eq after c)
                       (pcase-let ((`[,opened ,start ,limit ,gaps]
                                    (djot--open-run str next close pairs
                                                    opener events)))
                         (setq events opened run-gaps gaps
                               child (vector start limit closer resume))))
                      (t (setq child (vector (1+ i) close closer resume))))))))

              ;; Images share label and suffix handling with links.
              ;; A literal ! leaves the following [ free to start a span.
              ((or ?\[ ?!)
               (let* ((image (= c ?!))
                      (open (if image (1+ i) i))
                      (start (1+ open))
                      (simple (and (not pairs)
                                   (djot--unbraced-p str unbraced)
                                   (djot--plain-close str start len ?\])))
                      (leaf (and simple (djot--plain-label-suffix
                                         str (1+ simple) len)))
                      ;; A later ] may still acquire a suffix.  Only
                      ;; commit once the entire leaf is recognized.
                      (close (if leaf simple
                               (djot--pair-at pairs str open beg len)))
                      (plain (or leaf
                                 (and close
                                      (eq close (djot--plain-close
                                                 str start len ?\])))))
                      (after (and close (1+ close)))
                      (note (and close (= (aref str start) ?^)))
                      (suffix (or leaf
                                  (and after (not note)
                                       (djot--label-suffix
                                        str after len pairs image)))))
                 (cond
                  ((and note (not image))
                   (djot--flush-text run-start i str full-len chunks events)
                   (let ((group (djot--inline-attrs str after len pairs)))
                     (djot--source-inline 'footnote-ref str i
                                          (or (cdr group) after)
                                          (1+ start) close)
                     (unless (eq label-kind 'image)
                       (let ((key (djot--normalize-ref
                                   (substring str (1+ start) close))))
                         (push (if (car group)
                                   (list 'footnote-ref key (car group))
                                 (list 'footnote-ref key))
                               events)
                         (when djot--reference-function
                           (funcall djot--reference-function str i
                                    (or (cdr group) after) events))))
                     (setq i (or (cdr group) after))))
                  (suffix
                   (djot--flush-text run-start i str full-len chunks events)
                   (pcase-let* ((`[,kind ,target ,attrs ,resume] suffix)
                                (text (and plain (substring str start close)))
                                (opener (djot--label-start
                                         kind target attrs image text ctx))
                                (closer (cond ((eq kind 'span) '(end span))
                                              (image '(end image))
                                              (t '(end link)))))
                     ;; Reserve a cell for [formatted text][] so closing
                     ;; the label never needs to splice its event list.
                     (djot--source-inline (cadr closer) str i resume
                                          start close)
                     (push opener events)
                     (when (and djot--reference-function (not (eq kind 'span)))
                       (funcall djot--reference-function str i resume events))
                     (unless opener
                       (setq deferred (cons events attrs)))
                     (if plain
                         (progn
                           (when (< start close) (push (list 'str text) events))
                           (push closer events)
                           (setq i resume))
                       (setq child (vector start close closer resume)))))
                  (t
                   (unless run-start (setq run-start i))
                   (setq i (1+ i))))))

              ;; Braced delimiters, inline comments and trailing attributes.
              (?\{
               (let* ((marker (and (< (1+ i) len) (aref str (1+ i))))
                      (pair (cdr (assq marker djot--delimiter-events)))
                      (entry (or (and (not pairs) (not pair)
                                      (djot--parse-consecutive-attrs str i len))
                                 (djot--pair-at pairs str i beg len)))
                      (braced-close (and pair (integerp entry) entry))
                      (trailing-attrs (and (consp entry) entry)))
                 (cond
                  ;; A whole multiline comment without block indentation
                  ;; remains literal.  Other comments end at % or }.
                  ((and trailing-attrs (eq marker ?%) (not in-gap)
                        (= i beg) (= (cdr entry) len)
                        (let ((nl (string-search "\n" str i)))
                          (and nl (< nl len))))
                   (setq run-start i i (1+ i)))
                  ((and trailing-attrs (not (car entry)))
                   (djot--source-inline 'comment str i (cdr entry))
                   ;; Join text across an empty group or comment.
                   (when (and run-start (< run-start i))
                     (push (substring str run-start i) chunks))
                   (setq run-start nil i (cdr entry)))
                  (braced-close
                   (djot--flush-text run-start i str full-len chunks events)
                   (let* ((next (+ braced-close 2))
                          (attr-res (djot--inline-attrs str next len pairs))
                          (attrs (car attr-res))
                          (opener (car pair)))
                     (push (if attrs
                               (list 'start (cadr opener) attrs)
                             opener)
                           events)
                     (djot--source-inline (cadr opener) str i
                                          (or (cdr attr-res) next)
                                          (+ i 2) braced-close)
                     (setq child (vector (+ i 2) braced-close (cadr pair)
                                         (or (cdr attr-res) next)))))
                  ;; Braced smart quote opener: {' or {"
                  ((memq marker '(?' ?\"))
                   (djot--flush-text run-start i str full-len chunks events)
                   (push (djot--quote-event (= marker ?\") t
                                            (and label-kind entry))
                         events)
                   (djot--source-inline (caar events) str i (+ i 2))
                   (setq i (+ i 2)))
                  (trailing-attrs
                   (djot--source-inline 'attributes str i (cdr entry))
                   ;; Escapes and comments can join several fragments
                   ;; in one str event.  Only the last can own attributes.
                   (let ((tail
                          (when chunks
                            (if (and run-start (< run-start i))
                                (- i run-start)
                              (length (car chunks))))))
                     (djot--flush-text run-start i str full-len chunks events)
                     (setq events
                           (djot--attach-trailing-attrs
                            events (car trailing-attrs) tail)
                           i (cdr trailing-attrs))))
                  (t
                   (unless run-start (setq run-start i))
                   ;; An unmatched explicit opener is a literal unit.
                   (setq i (+ i (if pair 2 1)))))))

              ((or ?' ?\")
               (djot--flush-text run-start i str full-len chunks events)
               ;; With no earlier competing opener, an apostrophe
               ;; inside a word can only be a right quote.
               (let* ((match
                       (and (or pairs (= c ?\")
                                (not (djot--unbraced-p str unbraced))
                                (djot--quote-can-open-p
                                 c (and (> i beg) (aref str (1- i)))
                                 (and (< (1+ i) len) (aref str (1+ i)))))
                            (djot--pair-at pairs str i beg len)))
                      (braced (and (< (1+ i) len) (= (aref str (1+ i)) ?\})))
                      (left (and (not braced) (not (eq match t))
                                 (or match (= c ?\")))))
                 (push (djot--quote-event (= c ?\") left (and label-kind match))
                       events)
                 (djot--source-inline (caar events) str i
                                      (+ i (if braced 2 1)))
                 (setq i (+ i (if braced 2 1)))))

              (?-
               (let ((end (djot--dash-end str i len)))
                 (if (< (- end i) 2)
                     (progn
                       (unless run-start (setq run-start i))
                       (setq i (1+ i)))
                   (djot--flush-text run-start i str full-len chunks events)
                   (djot--source-inline 'dashes str i end)
                   (setq events (djot--push-dashes (- end i) events) i end))))

              ;; Ellipses: ...
              (?.
               (if (and (< (+ i 2) len)
                        (= (aref str (1+ i)) ?.)
                        (= (aref str (+ i 2)) ?.))
                   (progn
                     (djot--flush-text run-start i str full-len chunks events)
                     (push '(ellipses) events)
                     (djot--source-inline 'ellipses str i (+ i 3))
                     (setq i (+ i 3)))
                 (unless run-start (setq run-start i))
                 (setq i (1+ i))))

              (?:
               (let ((close (djot--symbol-close str i len)))
                 (if close
                     (progn
                       (djot--flush-text run-start i str full-len chunks events)
                       (djot--source-inline 'symbol str i (1+ close)
                                            (1+ i) close)
                       (push (list 'symbol (substring str (1+ i) close)) events)
                       (setq i (1+ close)))
                   (unless run-start (setq run-start i))
                   (setq i (1+ i)))))

              (?$
               (let ((math (djot--read-math str i len pairs)))
                 (if math
                     (pcase-let ((`[,text ,display ,attrs ,resume] math))
                       (djot--flush-text run-start i str full-len chunks events)
                       (setq events (djot--push-math text display attrs events)
                             i resume))
                   (unless run-start (setq run-start i))
                   (setq i (1+ i)))))

              ;; Autolink: <https://...> or <a@b.c>
              (?<
               (if (djot--match-autolink str i len)
                   (let* ((target (match-string 1 str))
                          (next-i (match-end 0))
                          (is-email (not (string-search ":" target)))
                          (href (if is-email (concat "mailto:" target) target)))
                     (djot--flush-text run-start i str full-len chunks events)
                     (djot--source-inline 'link str i next-i
                                          (1+ i) (1- next-i))
                     (push (list 'start 'link (list :href href :attrs nil))
                           events)
                     (push (list 'str target) events)
                     (push '(end link) events)
                     (setq i next-i))
                 (unless run-start (setq run-start i))
                 (setq i (1+ i))))

              (_
               (unless run-start (setq run-start i))
               (setq i (1+ i)))))
          ;; Text is already flushed.  The frame owns the child's
          ;; closer and deferred opener until exit.  Its other fields
          ;; restore the parent, including any unfinished outer run.
          (when child
            (pcase-let ((`[,start ,finish ,closer ,resume] child))
              (push (vector closer resume beg len in-gap
                            label-kind deferred active-gaps)
                    frames)
              (when deferred (setq ref-depth (1+ ref-depth)))
              (cond ((eq (cadr closer) 'image) (setq label-kind 'image))
                    ((and deferred (not label-kind))
                     (setq label-kind 'reference)))
              (setq beg start i start len finish child nil
                    active-gaps run-gaps run-gaps nil deferred nil
                    in-gap nil)))
          ;; Skip plain text, finishing as many enclosing slices as end
          ;; here.  The parent's next trigger can be past the child limit.
          (while (progn
                   (when (< i len)
                     (let ((hit (string-match-p djot--inline-special-re str i)))
                       (unless (and hit (= hit i))
                         (unless run-start (setq run-start i))
                         (setq i (if (and hit (< hit len)) hit len)))))
                   (and frames (>= i len)))
            (djot--flush-text run-start len str full-len chunks events)
            (pcase-let ((`[,closer ,resume ,from ,limit ,outer-in-gap
                           ,kind ,reference ,outer-gaps] (car frames)))
              (push closer events)
              (when reference
                (setq ref-depth (1- ref-depth)
                      labels (djot--finish-reference
                              reference events ctx labels (> ref-depth 0))))
              ;; A run stays on its frame until all inner pairs close.
              ;; Only nonempty gaps between closers need an inline scan.
              (while (and active-gaps (not (car active-gaps)))
                (push closer events)
                (pop active-gaps))
              (if active-gaps
                  (let ((gap (pop active-gaps)))
                    (setq beg (car gap) i beg len (cdr gap) in-gap t))
                (pop frames)
                (setq i resume beg from len limit in-gap outer-in-gap
                      label-kind kind active-gaps outer-gaps)))))
        (djot--flush-text run-start len str full-len chunks events)
        events)))))

;;;; Pull Parser API (Lazy Block-by-Block)

(defsubst djot--plain-string (str)
  "Return STR without text properties, avoiding a copy when already plain."
  (if (and (> (length str) 0)
           (or (text-properties-at 0 str)
               (next-property-change 0 str)))
      (substring-no-properties str)
    str))

;;;###autoload
(defun djot-parser-create (str)
  "Return a fresh Pull parser for the Djot source string STR.
Scan definitions and heading IDs now, then read whole blocks on demand.
Pass the parser to `djot-parser-next' or `djot-events-to-html'."
  (let* ((plain (djot--plain-string str))
         (lines (djot--split-lines plain)))
    (djot--make-parser
     lines (djot--prescan lines (not (string-suffix-p "\n" plain))))))

(defun djot--next-footnote (parser state)
  "Return the next footnote batch for PARSER and its footnote STATE."
  (let ((queue (djot--fn-queue state)))
    (if (null queue)
        (progn
          (djot--parser-set-phase parser 'done)
          (list '(end footnote-section)))
      (let* ((label (car queue))
             (num (djot--fn-next-num state))
             (ctx (djot--parser-ctx parser))
             (body (gethash label (djot--ctx-footnotes ctx)))
             (events nil))
        (djot--fn-set-queue state (cdr queue))
        (unless (cdr queue) (djot--fn-set-tail state nil))
        (djot--fn-set-next-num state (1+ num))
        (when (= num 1)
          (push '(start footnote-section nil) events))
        (push (list 'start 'footnote-item (list :label label :num num)) events)
        (let ((before events))
          (when body
            (setq events
                  (djot--run-blocks (list events (vector 'body body ctx)))))
          (when (eq before events)
            (push '(start paragraph nil) events)
            (push '(end paragraph) events)))
        (push '(end footnote-item) events)
        (nreverse events)))))

(defun djot--parser-refill (parser &optional batch-lines)
  "Fill PARSER's empty event queue with one block or footnote item.
With BATCH-LINES, read complete blocks covering at least that many
source lines, or up to the end of the body."
  (while (and (null (djot--parser-events parser))
              (not (eq (djot--parser-phase parser) 'done)))
    (cond
     ((eq (djot--parser-phase parser) 'blocks)
      (if (< (djot--parser-index parser) (length (djot--parser-lines parser)))
          (djot--parse-block-batch
           parser
           (if batch-lines (+ (djot--parser-index parser) batch-lines) 0))
        (djot--close-sections parser)
        (djot--parser-set-phase parser 'footnotes))
      (djot--parser-set-events parser (nreverse (djot--parser-events parser))))
     ((djot--parser-footnotes parser)
      (djot--parser-set-events
       parser (djot--next-footnote parser (djot--parser-footnotes parser))))
     (t (djot--parser-set-phase parser 'done)))))

(defsubst djot--footnote-state (parser)
  "Return PARSER's footnote queue and numbering state, creating it on demand."
  (or (djot--parser-footnotes parser)
      (djot--parser-set-footnotes
       parser (vector nil (make-hash-table :test #'equal :size 8) 1 nil))))

(defun djot--record-footnote-ref (parser label)
  "Record footnote reference LABEL in PARSER if not seen yet."
  (let* ((fn-state (djot--footnote-state parser))
         (seen (djot--fn-numbers fn-state)))
    (unless (gethash label seen)
      ;; HTML can take over after any number of references were pulled.
      (puthash label (1+ (hash-table-count seen)) seen)
      (let ((cell (list label))
            (tail (djot--fn-tail fn-state)))
        (if tail
            (setcdr tail cell)
          (djot--fn-set-queue fn-state cell))
        (djot--fn-set-tail fn-state cell)))))

;;;###autoload
(defun djot-parser-next (parser)
  "Consume one read-only event from PARSER, or return nil at EOF.
PARSER is a cursor returned by `djot-parser-create'.  At EOF, repeated
calls return nil.  Events and their payloads may share storage."
  (let ((queue (djot--parser-events parser)))
    (unless queue
      (let ((case-fold-search nil))
        (djot--parser-refill parser))
      ;; Keep only the current batch.  Reconstruct HTML state on demand
      ;; instead of maintaining a second stack for every Pull consumer.
      (setq queue (djot--parser-events parser))
      (djot--parser-set-batch-head parser queue))
    (when queue
      (let ((ev (car queue)) (next (cdr queue)))
        (djot--parser-set-events parser next)
        (unless next (djot--parser-set-batch-head parser nil))
        (when (eq (car ev) 'footnote-ref)
          (djot--record-footnote-ref parser (cadr ev)))
        ev))))

;;;###autoload
(defun djot-parse (str)
  "Return the read-only events for Djot string STR in document order.
Container events have the forms (start KIND META) and (end KIND).
Text is (str TEXT).  Referenced notes follow the body in order of
first reference.  Return nil when the source produces no events."
  (let* ((case-fold-search nil)
         (parser (djot-parser-create str))
         (events (nreverse (djot--parse-blocks parser))))
    ;; Only references can add footnote batches.  Scan them in output
    ;; order, including references discovered inside earlier notes.
    (if (not (string-search "[^" str))
        events
      (let ((batches nil))
        (djot--parser-set-phase parser 'footnotes)
        (while events
          (push events batches)
          (dolist (ev events)
            (when (eq (car ev) 'footnote-ref)
              (djot--record-footnote-ref parser (cadr ev))))
          (djot--parser-set-events parser nil)
          (djot--parser-refill parser)
          (setq events (djot--parser-events parser)))
        (apply #'nconc (nreverse batches))))))

;;;; HTML Renderer

(defconst djot--html-escapes
  (let ((table (make-char-table 'translation-table)))
    (aset table ?& (vconcat "&amp;"))
    (aset table ?< (vconcat "&lt;"))
    (aset table ?> (vconcat "&gt;"))
    table)
  "Character expansions for escaping HTML text in a single pass.")

(defun djot--escape-html-run ()
  "Escape a run beginning at point and return non-nil on success.
Limit the run to 512 characters so a pair of nearby escapes does
not force a full translation scan of a long plain suffix."
  (let ((start (point))
        (end (min (point-max) (+ (point) 512))))
    ;; Translation checks the whole region for writability.  Fall back
    ;; to editing individual characters around protected text.
    (unless (text-property-not-all start end 'read-only nil)
      (goto-char end)
      (translate-region start end djot--html-escapes)
      t)))

(defsubst djot--insert-escaped-html (str)
  "Insert HTML-escaped STR at point (end of output buffer)."
  (let ((beg (point)) last)
    (insert str)
    (goto-char beg)
    (while (progn (skip-chars-forward "^&<>") (not (eobp)))
      ;; Reuse literal entities for isolated escapes.  A second escape within
      ;; 64 characters makes bulk translation worthwhile on code blocks.
      (if (and last (< (- (point) last) 64) (djot--escape-html-run))
          (setq last nil)
        (let ((c (char-after)))
          (delete-char 1)
          (insert (cond ((= c ?&) "&amp;")
                        ((= c ?<) "&lt;")
                        (t "&gt;")))
          (setq last (point)))))))

(defsubst djot--insert-escaped-attr (str)
  "Insert HTML-attribute-escaped STR at point (end of output buffer)."
  (let ((beg (point)))
    (insert str)
    (goto-char beg)
    (while (progn (skip-chars-forward "^&<>\"") (not (eobp)))
      (let ((c (char-after)))
        (delete-char 1)
        (insert (cond ((= c ?&) "&amp;")
                      ((= c ?<) "&lt;")
                      ((= c ?>) "&gt;")
                      (t "&quot;")))))))

(defsubst djot--insert-attr (attr)
  "Insert one HTML attribute ATTR, escaping its value."
  (insert " " (car attr) "=\"")
  (djot--insert-escaped-attr (cdr attr))
  (insert "\""))

(defun djot--insert-attrs (attrs)
  "Insert attribute alist ATTRS as HTML attributes into the current buffer."
  (dolist (attr attrs) (djot--insert-attr attr)))

(defvar djot--html-work-buffer nil
  "Reusable hidden scratch buffer for `djot-events-to-html'.")

(defvar djot--html-work-buffer-busy nil
  "Non-nil while `djot--html-work-buffer' is actively rendering.")

(defconst djot--html-work-buffer-max-size (* 256 1024)
  "Release `djot--html-work-buffer' after renders larger than this many chars.")

(defmacro djot--with-html-buffer (&rest body)
  "Execute BODY in a clean output buffer, reusing `djot--html-work-buffer'."
  (declare (indent 0) (debug t))
  `(let ((inhibit-modification-hooks t)
         (inhibit-read-only t))
     (if djot--html-work-buffer-busy
         (with-temp-buffer ,@body)
       (let ((buf (if (buffer-live-p djot--html-work-buffer)
                      djot--html-work-buffer
                    (setq djot--html-work-buffer
                          (generate-new-buffer " *djot-html-work*" t))))
             (djot--html-work-buffer-busy t))
         (with-current-buffer buf
           (erase-buffer)
           (unwind-protect
               (progn ,@body)
             (when (buffer-live-p buf)
               (if (> (buffer-size) djot--html-work-buffer-max-size)
                   (progn
                     (when (eq djot--html-work-buffer buf)
                       (setq djot--html-work-buffer nil))
                     (kill-buffer buf))
                 (erase-buffer)))))))))

(defconst djot--heading-bare-open-tags
  ["" "<h1>" "<h2>" "<h3>" "<h4>" "<h5>" "<h6>"]
  "Pre-built bare opening heading tags indexed by level.")

(defconst djot--heading-open-tags
  ["" "<h1" "<h2" "<h3" "<h4" "<h5" "<h6"]
  "Pre-built opening heading tag prefixes indexed by level.")

(defconst djot--heading-close-tags
  ["" "</h1>\n" "</h2>\n" "</h3>\n" "</h4>\n" "</h5>\n" "</h6>\n"]
  "Pre-built closing heading tags indexed by level.")

(defmacro djot--insert-open-tag (bare-tag prefix attrs &optional suffix)
  "Insert BARE-TAG when ATTRS is nil, otherwise PREFIX + ATTRS + SUFFIX."
  `(if ,attrs
       (progn
         (insert ,prefix)
         (djot--insert-attrs ,attrs)
         (insert ,(or suffix ">")))
     (insert ,bare-tag)))

(defconst djot--html-batch-lines 32
  "Target lines per HTML refill, rounded up to a complete block.
Batches amortize setup across short blocks in a streaming render.")

(defmacro djot--next-html-event (cursor parser)
  "Pop an event from CURSOR, drawing another batch from PARSER if present."
  `(if ,cursor
       (pop ,cursor)
     (when ,parser
       (djot--parser-refill ,parser djot--html-batch-lines)
       (let ((queue (djot--parser-events ,parser)))
         (when queue
           (djot--parser-set-events ,parser nil)
           (setq ,cursor (cdr queue))
           (car queue))))))

(defun djot--insert-note-reference (event numbers parser)
  "Render a reference EVENT, numbering by first use in NUMBERS.
When rendering a live PARSER, also enqueue the note for the footer.
Keep the first anchor's generated ID for backlinks.  A separate user
ID goes on its superscript.  Later anchors need no generated ID."
  (let* ((label (cadr event))
         (attrs (nth 2 event))
         (seen (gethash label numbers))
         (num (or seen (1+ (hash-table-count numbers))))
         (target (format "fnref%d" num))
         user-id)
    (insert "<a")
    (unless seen
      (if parser (djot--record-footnote-ref parser label)
        (puthash label num numbers))
      (insert " id=\"" target "\""))
    (insert (format " href=\"#fn%d\" role=\"doc-noteref\"" num))
    (dolist (attr attrs)
      (pcase (downcase (car attr))
        ((or "href" "role") nil)
        ("id"
         (unless (or (equal (cdr attr) target)
                     (equal (cdr attr) (format "fn%d" num)))
           (if seen (djot--insert-attr attr) (setq user-id attr))))
        (_ (djot--insert-attr attr))))
    (insert "><sup")
    (when (and (not seen) user-id) (djot--insert-attr user-id))
    (insert ">" (number-to-string num) "</sup></a>")))

(defun djot--insert-image (meta cursor parser)
  "Insert an img tag for META and return CURSOR after its closing event.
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
      (insert "<img")
      (djot--insert-attrs (djot--attrs-merge defaults (plist-get meta :attrs)))
      (insert ">")))
  cursor)

(defsubst djot--html-list-tag (kind)
  "Return the HTML tag shared by list rendering and Pull resume for KIND."
  (pcase kind ('definition 'dl) ('ordered 'ol) (_ 'ul)))

(defun djot--insert-list-open (meta)
  "Insert the list opener for META and return its HTML tag for closing."
  (let* ((attrs (plist-get meta :attrs))
         (kind (plist-get meta :kind))
         (tag (djot--html-list-tag kind)))
    (pcase tag
      ('dl
       (djot--insert-open-tag "<dl>\n" "<dl" attrs ">\n"))
      ('ol
       (let ((start (plist-get meta :start))
             (type (pcase (plist-get meta :style)
                     ('lower-alpha '(("type" . "a")))
                     ('upper-alpha '(("type" . "A")))
                     ('lower-roman '(("type" . "i")))
                     ('upper-roman '(("type" . "I"))))))
         (when (and start (/= start 1))
           (setq attrs (djot--attrs-merge
                        attrs (list (cons "start" (number-to-string start))))))
         (when type (setq attrs (djot--attrs-merge attrs type)))
         (djot--insert-open-tag "<ol>\n" "<ol" attrs ">\n")))
      ((guard (eq kind 'task))
       (if attrs
           (progn
             (insert "<ul")
             (djot--insert-attrs
              (djot--attrs-merge (list (cons "class" "task-list")) attrs))
             (insert ">\n"))
         (insert "<ul class=\"task-list\">\n")))
      (_ (djot--insert-open-tag "<ul>\n" "<ul" attrs ">\n")))
    tag))

(defsubst djot--html-cell-tag (meta)
  "Return the HTML tag for a table cell with META."
  (if (plist-get meta :head) 'th 'td))

(defsubst djot--insert-cell-open (meta)
  "Insert the table cell opener for META and return its tag for closing."
  (let ((tag (djot--html-cell-tag meta))
        (align (plist-get meta :align)))
    (insert (if (eq tag 'th)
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
    tag))

(defun djot--insert-link-open (meta)
  "Insert a link opener, merging the destination with attributes in META."
  (let ((href (plist-get meta :href))
        (attrs (plist-get meta :attrs)))
    (cond
     (attrs
      (when href
        (setq attrs (djot--attrs-merge (list (cons "href" href)) attrs)))
      (djot--insert-open-tag "<a>" "<a" attrs))
     (href
      (insert "<a href=\"")
      (djot--insert-escaped-attr href)
      (insert "\">"))
     (t (insert "<a>")))))

(defun djot--insert-note-end (num)
  "Insert the backlink for NUM and close the footnote item.
Only the current render's narrowed output can supply a final paragraph."
  (let ((backlink (format (concat "<a href=\"#fnref%d\""
                                  " role=\"doc-backlink\">\u21a9\ufe0e</a>")
                          num)))
    (if (and (>= (- (point) (point-min)) 5)
             (string= (buffer-substring (- (point) 5) (point)) "</p>\n"))
        (progn
          (delete-region (- (point) 5) (point))
          (insert backlink "</p>\n</li>\n"))
      (insert "<p>" backlink "</p>\n</li>\n"))))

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

(defun djot--insert-html (events)
  "Insert HTML for EVENTS, a list or a pull parser, at point.
Restrict escaping and footnote edits to the newly inserted text."
  (save-restriction
    (narrow-to-region (point) (point))
    (let* ((inhibit-modification-hooks t)
           (case-fold-search nil)
           ;; Only openers that need data at close time push here.  Their
           ;; closers pop a heading level, list or cell tag, or footnote number.
           ;; Keep both directions in sync with `djot--html-resume'.
           (close-stack nil)
           (tight-item-depth 0)
           (parser (and (vectorp events) (> (length events) 0)
                        (eq (djot--parser-tag events) 'djot-parser) events))
           fn-nums
           ;; Take the parser's queue.  Advance a local list cursor
           ;; without changing any cells shared with the caller.
           (cursor (if parser
                       (prog1 (djot--parser-events parser)
                         (djot--parser-set-events parser nil))
                     events))
           (ev nil))
      (when (and parser (djot--parser-batch-head parser))
        (let ((state (djot--html-resume (djot--parser-batch-head parser)
                                        cursor)))
          (djot--parser-set-batch-head parser nil)
          (setq cursor (djot--resume-cursor state)
                close-stack (djot--resume-closers state)
                tight-item-depth (djot--resume-tight state))))
      (while (setq ev (djot--next-html-event cursor parser))
        (pcase (car ev)
          ('str (djot--insert-escaped-html (cadr ev)))
          ('softbreak (insert "\n"))
          ('hardbreak (insert "<br>\n"))
          ('non-breaking-space (insert "&nbsp;"))
          ('left-single-quote (insert "\u2018"))
          ('right-single-quote (insert "\u2019"))
          ('left-double-quote (insert "\u201c"))
          ('right-double-quote (insert "\u201d"))
          ('ellipses (insert "\u2026"))
          ('en-dash (insert "\u2013"))
          ('em-dash (insert "\u2014"))
          ('symbol
           (insert ":")
           (djot--insert-escaped-html (cadr ev))
           (insert ":"))
          ((or 'raw-inline 'raw-block)
           (when (string= (cadr ev) "html")
             (insert (car (cddr ev)))))
          ('thematic-break
           (djot--insert-open-tag "<hr>\n" "<hr" (cadr ev) ">\n"))
          ('footnote-ref
           (unless fn-nums
             (setq fn-nums (if parser
                               (djot--fn-numbers (djot--footnote-state parser))
                             (make-hash-table :test #'equal :size 8))))
           (djot--insert-note-reference ev fn-nums parser))

          ;; Container openers (compiled to O(1) Bswitch jump table)
          ('start
           (let ((meta (car (cddr ev))))
             (pcase (cadr ev)
               ('paragraph
                (unless (and (> tight-item-depth 0) (null meta))
                  (djot--insert-open-tag "<p>" "<p" meta)))
               ('emphasis (djot--insert-open-tag "<em>" "<em" meta))
               ('strong   (djot--insert-open-tag "<strong>" "<strong" meta))
               ('code     (djot--insert-open-tag "<code>" "<code" meta))
               ('span     (djot--insert-open-tag "<span>" "<span" meta))
               ('link (djot--insert-link-open meta))
               ('section
                (if (and meta (null (cdr meta)) (string= (caar meta) "id"))
                    (progn
                      (insert "<section id=\"")
                      (djot--insert-escaped-attr (cdar meta))
                      (insert "\">\n"))
                  (djot--insert-open-tag "<section>\n" "<section" meta ">\n")))
               ('heading
                (let ((lvl (plist-get meta :level))
                      (attrs (plist-get meta :attrs)))
                  (if (and (null attrs) (<= lvl 6))
                      (insert (aref djot--heading-bare-open-tags lvl))
                    (insert (if (<= lvl 6)
                                (aref djot--heading-open-tags lvl)
                              (format "<h%d" lvl)))
                    (when attrs (djot--insert-attrs attrs))
                    (insert ">"))
                  (push lvl close-stack)))
               ('blockquote
                (djot--insert-open-tag
                 "<blockquote>\n" "<blockquote" meta ">\n"))
               ('div
                (djot--insert-open-tag "<div>\n" "<div" meta ">\n"))
               ('code-block
                (let ((lang (plist-get meta :lang))
                      (attrs (plist-get meta :attrs)))
                  (if (and (null attrs) (or (null lang) (string-empty-p lang)))
                      (insert "<pre><code>")
                    (djot--insert-open-tag "<pre>" "<pre" attrs)
                    (if (and lang (not (string-empty-p lang)))
                        (progn
                          (insert "<code class=\"language-")
                          (djot--insert-escaped-attr lang)
                          (insert "\">"))
                      (insert "<code>")))))
               ('list (push (djot--insert-list-open meta) close-stack))
               ('list-item
                (let ((task (plist-get meta :task))
                      (tight (plist-get meta :tight)))
                  (when tight (setq tight-item-depth (1+ tight-item-depth)))
                  (insert (pcase task
                            ('checked
                             (concat "<li>\n<input disabled=\"\""
                                     " type=\"checkbox\" checked=\"\"/>\n"))
                            ('unchecked
                             "<li>\n<input disabled=\"\" type=\"checkbox\"/>\n")
                            (_ "<li>\n")))))
               ('term (insert "<dt>"))
               ('definition (insert "<dd>\n"))
               ('table
                (djot--insert-open-tag "<table>\n" "<table" meta ">\n"))
               ('caption
                (djot--insert-open-tag "<caption>" "<caption" meta))
               ('table-row (insert "<tr>\n"))
               ('table-cell (push (djot--insert-cell-open meta) close-stack))
               ('footnote-section
                (insert "<section role=\"doc-endnotes\">\n<hr>\n<ol>\n"))
               ('footnote-item
                (let ((num (plist-get meta :num)))
                  (insert (format "<li id=\"fn%d\">\n" num))
                  (push num close-stack)))
               ('mark        (djot--insert-open-tag "<mark>" "<mark" meta))
               ('insert      (djot--insert-open-tag "<ins>" "<ins" meta))
               ('delete      (djot--insert-open-tag "<del>" "<del" meta))
               ('superscript (djot--insert-open-tag "<sup>" "<sup" meta))
               ('subscript   (djot--insert-open-tag "<sub>" "<sub" meta))
               ('inline-math
                (if meta
                    (let ((a
                           (djot--attrs-merge
                            (list (cons "class" "math inline")) meta)))
                      (insert "<span") (djot--insert-attrs a) (insert ">\\("))
                  (insert "<span class=\"math inline\">\\(")))
               ('display-math
                (if meta
                    (let ((a
                           (djot--attrs-merge
                            (list (cons "class" "math display")) meta)))
                      (insert "<span") (djot--insert-attrs a) (insert ">\\["))
                  (insert "<span class=\"math display\">\\[")))
               ('image
                (setq cursor (djot--insert-image meta cursor parser))))))

          ;; Container closers (compiled to O(1) Bswitch jump table)
          ('end
           (pcase (cadr ev)
             ('paragraph
              (insert (if (> tight-item-depth 0) "\n" "</p>\n")))
             ('emphasis (insert "</em>"))
             ('strong (insert "</strong>"))
             ('code (insert "</code>"))
             ('span (insert "</span>"))
             ('link (insert "</a>"))
             ('section (insert "</section>\n"))
             ('heading
              (let ((lvl (pop close-stack)))
                (insert (if (<= lvl 6)
                            (aref djot--heading-close-tags lvl)
                          (format "</h%d>\n" lvl)))))
             ('blockquote (insert "</blockquote>\n"))
             ('div (insert "</div>\n"))
             ('code-block (insert "</code></pre>\n"))
             ('list
              (insert (pcase (pop close-stack)
                        ('ul "</ul>\n")
                        ('ol "</ol>\n")
                        (_ "</dl>\n"))))
             ('list-item
              (when (> tight-item-depth 0)
                (setq tight-item-depth (1- tight-item-depth)))
              (insert (if (eq (char-before) ?\n) "</li>\n" "\n</li>\n")))
             ('term (insert "</dt>\n"))
             ('definition (insert "</dd>\n"))
             ('table (insert "</table>\n"))
             ('caption (insert "</caption>\n"))
             ('table-row (insert "</tr>\n"))
             ('table-cell
              (insert (if (eq (pop close-stack) 'th) "</th>\n" "</td>\n")))
             ('footnote-section (insert "</ol>\n</section>\n"))
             ('footnote-item (djot--insert-note-end (pop close-stack)))
             ('mark (insert "</mark>"))
             ('insert (insert "</ins>"))
             ('delete (insert "</del>"))
             ('superscript (insert "</sup>"))
             ('subscript (insert "</sub>"))
             ('inline-math (insert "\\)</span>"))
             ('display-math (insert "\\]</span>")))))))))

;;;###autoload
(defun djot-events-to-html (events)
  "Return an HTML5 fragment for a Djot event list or Pull parser EVENTS.
A list from `djot-parse' is reusable and remains unchanged.  A parser
from `djot-parser-create' is consumed from its current position to EOF.
Starting inside a block can produce unmatched closing tags.  An empty
list or exhausted parser yields the empty string."
  (djot--with-html-buffer
    (djot--insert-html events)
    (buffer-substring-no-properties (point-min) (point-max))))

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
      ;; Escaping and footnote backlinks edit freshly inserted text.
      ;; Record only the resulting insertion, even on a nonlocal exit,
      ;; so the change group can roll back a partially rendered block.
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
