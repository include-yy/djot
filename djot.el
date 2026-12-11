;;; djot.el --- Pull-style Djot parser and HTML5 renderer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>

;; Author: include-yy <yy@egh0bww1.com>
;; Maintainer: include-yy <yy@egh0bww1.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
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

(defconst djot--slug-keep-table
  (djot--make-char-table '((?a . ?z) (?A . ?Z) (?0 . ?9)) '(?- ?_))
  "Lookup char-table for ASCII characters kept verbatim in heading slugs.")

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

(defsubst djot--slug-keep-ascii-p (ch)
  "Return non-nil if ASCII CH is kept verbatim in a Djot heading slug."
  (aref djot--slug-keep-table ch))

(defun djot--slugify (text used-ids)
  "Generate a unique Djot heading ID from plain TEXT, recording in USED-IDS."
  (let ((len (length text)))
    ;; Most ASCII headings are already valid IDs or need only single
    ;; interior spaces replaced.  Use the full cleanup for punctuation,
    ;; runs of whitespace and non-ASCII text.
    (let* ((collapsed
            (cond
             ((not (string-match-p "[^a-zA-Z0-9_-]" text)) text)
             ((not (string-match-p "[^a-zA-Z0-9_ -]\\|  \\|\\` \\| \\'" text))
              (string-replace " " "-" text))
             ((string-match-p "[^\0-\177]" text)
              (let* ((stripped (if (string-match-p "[^[:alnum:]_ \t-]" text)
                                   (replace-regexp-in-string "[^[:alnum:]_ \t-]" "" text)
                                 text))
                     (cleaned (djot--trim-ws stripped)))
                (cond
                 ((not (string-match-p "[ \t\r\n]" cleaned))
                  cleaned)
                 ((not (string-match-p "  \\|[\t\r\n]" cleaned))
                  (string-replace " " "-" cleaned))
                 (t
                  (replace-regexp-in-string "[ \t\r\n]+" "-" cleaned)))))
             (t
              (let ((i 0)
                    (chars nil)
                    (pending-ws nil))
                (while (< i len)
                  (let ((c (aref text i)))
                    (cond
                     ((djot--slug-keep-ascii-p c)
                      (when pending-ws
                        (push ?- chars)
                        (setq pending-ws nil))
                      (push c chars))
                     ((or (= c ?\s) (= c ?\t))
                      (when chars
                        (setq pending-ws t)))))
                  (setq i (1+ i)))
                (if chars
                    (apply #'string (nreverse chars))
                  "")))))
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
  (let* ((index (aref attrs 1))
         (cell (gethash key index)))
    (if cell
        (djot--attrs-update cell value)
      (let ((kv (cons key value)))
        (puthash key kv index)
        (aset attrs 0 (cons kv (aref attrs 0))))))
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
  (let ((pairs (if (listp attrs) attrs (aref attrs 0))))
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
    (when value (cons value (1+ i)))))

(defsubst djot--attr-ident-end (str pos end)
  "Skip attribute identifier characters in STR from POS up to END."
  (while (and (< pos end) (djot--attr-ident-char-p (aref str pos)))
    (setq pos (1+ pos)))
  pos)

(defun djot--parse-attrs-at (str pos &optional lim source)
  "Parse one attribute group at POS in STR, bounded by LIM.
For block attributes SOURCE supplies continuation lines.  Return
(ATTRS . END-POS) on success, or nil for an incomplete or invalid group."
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
                    (let ((quoted (djot--quoted-attr str (+ stop 2) len source)))
                      (when quoted
                        (when source
                          (setq str (aref source 2) len (length str)))
                        (setq value (car quoted) i (cdr quoted))))
                  (setq i (djot--attr-ident-end str (1+ stop) len))
                  (when (> i (1+ stop))
                    (setq value (substring str (1+ stop) i))))))
              (if value
                  (setq attrs (djot--attrs-add attrs key value))
                (setq str nil))))))
        (when done
          (cons (djot--attrs-alist attrs) i))))))

(defun djot--more-attrs (str first end)
  "Extend FIRST with complete adjacent attribute groups in STR up to END."
  (let ((groups (list (car first)))
        (pos (cdr first))
        next)
    (while (and (< pos end) (= (aref str pos) ?\{)
                (setq next (djot--parse-attrs-at str pos end)))
      (push (car next) groups)
      (setq pos (cdr next)))
    (cons (djot--finish-attrs groups) pos)))

(defsubst djot--parse-consecutive-attrs (str pos &optional lim)
  "Parse adjacent attribute groups at POS in STR up to LIM."
  (let ((end (or lim (length str))))
    (when (and (< pos end) (= (aref str pos) ?\{))
      (let ((first (djot--parse-attrs-at str pos end)))
        (if (and first (< (cdr first) end) (= (aref str (cdr first)) ?\{))
            (djot--more-attrs str first end)
          first)))))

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
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (and (< i len) i)))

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

(defsubst djot--trim-right-hws (str)
  "Strip trailing spaces and tabs from STR without allocating when clean."
  (let ((len (length str)))
    (if (and (> len 0) (djot--hspace-p (aref str (1- len))))
        (let ((e (1- len)))
          (while (and (> e 0) (djot--hspace-p (aref str (1- e))))
            (setq e (1- e)))
          (substring str 0 e))
      str)))

(defsubst djot--paragraph-last-line (line)
  "Remove trailing horizontal whitespace from LINE unless a space is escaped."
  (let* ((len (length line)) (end len))
    (while (and (> end 0) (djot--hspace-p (aref line (1- end))))
      (setq end (1- end)))
    (if (or (= end len)
            (and (> end 0) (= (aref line (1- end)) ?\\) (= (aref line end) ?\s)))
        line
      (substring line 0 end))))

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
                ;; Info string must be a single token and lack ` when fence uses `
                (let ((k i) (ok t))
                  (while (and ok (< k end))
                    (let ((c (aref line k)))
                      (if (or (djot--hspace-p c) (and (= ch ?`) (= c ?`)))
                          (setq ok nil)
                        (setq k (1+ k)))))
                  (when ok
                    (list ch cnt (if (= i end) "" (substring line i end)) indent)))))))))))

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
                (list cnt (if (= cstart cend) "" (substring line cstart cend)) indent)))))))))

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
        (while (and (< count depth) (setq pos (djot--quote-content-start line pos)))
          (setq count (1+ count)))
        (setq depth count i (1+ i))))
    (when (> depth 0)
      (dotimes (j (length lines))
        (let ((line (aref lines j)) (pos 0))
          (dotimes (_ depth)
            (setq pos (djot--quote-content-start line pos)))
          (aset lines j (substring line pos)))))
    depth))

(defconst djot--lower-roman-table
  (djot--make-char-table nil '(?i ?v ?x ?l ?c ?d ?m))
  "Lookup char-table for lowercase Roman numeral characters.")

(defconst djot--upper-roman-table
  (djot--make-char-table nil '(?I ?V ?X ?L ?C ?D ?M))
  "Lookup char-table for uppercase Roman numeral characters.")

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
    (set-char-table-range ct '(?a . ?z) 'lalpha)
    (set-char-table-range ct '(?A . ?Z) 'ualpha)
    (set-char-table-range ct '(?0 . ?9) 'digit)
    (dolist (c '(?i ?v ?x ?l ?c ?d ?m)) (aset ct c 'lroman))
    (dolist (c '(?I ?V ?X ?L ?C ?D ?M)) (aset ct c 'uroman))
    (dolist (c '(?- ?* ?+ ?:)) (aset ct c 'bullet))
    (aset ct ?\( 'paren)
    ct)
  "Lookup char-table classifying first non-blank characters for list markers.")

(defconst djot--subblock-starter-table
  (djot--make-char-table nil '(?\{ ?\[ ?- ?* ?# ?` ?~ ?: ?> ?|))
  "Lookup char-table for characters that can initiate a non-paragraph block.")

(defsubst djot--lower-roman-char-p (ch)
  "Return non-nil if CH is a lowercase Roman numeral character."
  (aref djot--lower-roman-table ch))

(defsubst djot--upper-roman-char-p (ch)
  "Return non-nil if CH is an uppercase Roman numeral character."
  (aref djot--upper-roman-table ch))

(defsubst djot--roman-char-val (ch)
  "Return integer value of Roman numeral character CH, or nil."
  (aref djot--roman-val-table ch))

(defun djot--roman-to-int (str)
  "Convert Roman numeral STR to integer, or nil if invalid."
  (let ((len (length str))
        (i 0)
        (total 0)
        (ok (> (length str) 0)))
    (while (and ok (< i len))
      (let ((cur (djot--roman-char-val (aref str i)))
            (nxt (and (< (1+ i) len) (djot--roman-char-val (aref str (1+ i))))))
        (if (null cur)
            (setq ok nil)
          (if (and nxt (< cur nxt))
              (setq total (+ total (- nxt cur)) i (+ i 2))
            (setq total (+ total cur) i (1+ i))))))
    (when ok total)))

;; List marker match tuple:
;;   [0] kind (`bullet' | `task' | `definition' | `ordered')
;;   [1] marker ("-" | "*" | "+" | ":" | "." | ")" | "()")
;;   [2] style (`decimal' | `lower-roman' | `upper-roman' | `lower-alpha' | `upper-alpha' | nil)
;;   [3] start (integer or nil)
;;   [4] indent (leading space count)
;;   [5] body start in the original line, after the marker and space
;;   [6] task (`checked' | `unchecked' | nil)
;;   [7] inner (ordered marker digits/letters or nil)

(defsubst djot--lm-kind (lm)       (aref lm 0))
(defsubst djot--lm-marker (lm)     (aref lm 1))
(defsubst djot--lm-style (lm)      (aref lm 2))
(defsubst djot--lm-start (lm)      (aref lm 3))
(defsubst djot--lm-indent (lm)     (aref lm 4))
(defsubst djot--lm-body-start (lm) (aref lm 5))
(defsubst djot--lm-task (lm)       (aref lm 6))
(defsubst djot--lm-inner (lm)      (aref lm 7))

(defsubst djot--list-plausible-p (line fpos)
  "Return non-nil if LINE with first non-blank index FPOS may start a list item."
  (let* ((fc (aref line fpos))
         (cls (aref djot--list-fc-table fc)))
    (when cls
      (let ((len (length line))
            (p1 (1+ fpos)))
        (cond
         ((eq cls 'bullet)
          (or (= p1 len) (= (aref line p1) ?\s)))
         ((or (eq cls 'lalpha) (eq cls 'ualpha))
          (and (< p1 len)
               (let ((c1 (aref line p1)))
                 (or (= c1 ?.) (= c1 ?\))))))
         (t t))))))

(defun djot--list-marker-match (line &optional pred-only offset)
  "Match a Djot list item marker on LINE starting at OFFSET.
When PRED-ONLY is non-nil, return t on match without allocating a tuple.
Otherwise return an 8-slot list-marker vector."
  (let ((len (length line))
        (pos (or offset 0))
        (indent 0))
    (while (and (< pos len) (= (aref line pos) ?\s))
      (setq pos (1+ pos)))
    (setq indent (- pos (or offset 0)))
    (while (and (< pos len) (djot--hspace-p (aref line pos)))
      (setq pos (1+ pos)))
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
                            (if (= (aref line (+ pos 3)) ?\s) 'unchecked 'checked)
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
         ;; Ordered list: 1. / 1) / (1) / a. / A. / roman numerals
         (t
          (let* ((paren (= fc ?\())
                 (istart (if paren p1 pos)))
            (when (< istart len)
              (let ((c0 (aref line istart))
                    (iend istart)
                    (style nil))
                (cond
                 ((and (>= c0 ?0) (<= c0 ?9))
                  (setq iend (1+ istart) style 'decimal)
                  (while (and (< iend len)
                              (let ((c (aref line iend))) (and (>= c ?0) (<= c ?9))))
                    (setq iend (1+ iend))))
                 ((djot--lower-roman-char-p c0)
                  (setq iend (1+ istart) style 'lower-roman)
                  (while (and (< iend len) (djot--lower-roman-char-p (aref line iend)))
                    (setq iend (1+ iend))))
                 ((djot--upper-roman-char-p c0)
                  (setq iend (1+ istart) style 'upper-roman)
                  (while (and (< iend len) (djot--upper-roman-char-p (aref line iend)))
                    (setq iend (1+ iend))))
                 ((and (>= c0 ?a) (<= c0 ?z))
                  (setq iend (1+ istart) style 'lower-alpha))
                 ((and (>= c0 ?A) (<= c0 ?Z))
                  (setq iend (1+ istart) style 'upper-alpha)))
                (when (and style (< iend len))
                  (let* ((dc (aref line iend))
                         (delim (if paren
                                    (and (= dc ?\)) "()")
                                  (cond ((= dc ?.) ".")
                                        ((= dc ?\)) ")")
                                        (t nil))))
                         (mend (1+ iend)))
                    (when (and delim (or (= mend len) (= (aref line mend) ?\s)))
                      (if pred-only
                          t
                        (let* ((inner (substring line istart iend))
                               (start (pcase style
                                        ('decimal (string-to-number inner))
                                        ('lower-roman (djot--roman-to-int inner))
                                        ('upper-roman (djot--roman-to-int inner))
                                        ('lower-alpha (1+ (- c0 ?a)))
                                        ('upper-alpha (1+ (- c0 ?A))))))
                          (vector 'ordered delim style start indent
                                  (min len (1+ mend))
                                  nil inner)))))))))))))))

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
             (right (= (aref line (1- bar)) ?:))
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
                  (push (djot--slice-table-cell joined 0 (length joined)) cells))
                (setq parts nil))
            (push (djot--slice-table-cell line seg hit) cells))
          (setq i (1+ hit) seg i))
         ((= ch ?`)
          (setq i (djot--table-code-end line hit end escaped)))
         ((and (< (1+ hit) end) (= (aref line (1+ hit)) ?|))
          (when (> hit seg) (push (substring line seg hit) parts))
          (push "|" parts)
          (setq i (+ hit 2) seg i))
         (t (setq i (1+ hit))))))
    (and i (nreverse cells))))

(defun djot--table-row (line &optional first)
  "Read LINE as (row . CELLS), (sep . ALIGNMENTS), or nil.
FIRST is the first nonblank position when already known."
  (let ((first (or first (djot--first-nonblank-pos line))))
    (when (and first (= (aref line first) ?|))
      (let ((start (1+ first)) (end (1- (length line))))
        (while (and (>= end start) (djot--hspace-p (aref line end)))
          (setq end (1- end)))
        (when (and (>= end start) (= (aref line end) ?|))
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
                   (= (aref line (1+ close)) ?:))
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
                        (if (= ustart uend) "" (substring line ustart uend))))))))))))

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
              (cons (djot--normalize-ref (substring line (+ i 2) close)) body))))))))

(defun djot--register-note-line (line def notes)
  "Register DEF and any nested definitions on a single LINE in NOTES.
A note containing only another definition has no visible body.  Direct
definitions replace earlier entries, nested ones only fill missing keys."
  (let ((direct t) child)
    (while (and (< (cdr def) (length line))
                (= (aref line (cdr def)) ?\[)
                (setq child (djot--footnote-def-match line (cdr def))))
      (when (or direct (not (gethash (car def) notes)))
        (puthash (car def) [] notes))
      (setq direct nil def child))
    (when (or direct (not (gethash (car def) notes)))
      (puthash (car def) (vector (substring line (cdr def))) notes))))

(defsubst djot--strip-indent (line n)
  "Strip up to N leading spaces from LINE without allocating when unindented."
  (let ((i 0) (len (length line)))
    (while (and (< i len) (< i n) (= (aref line i) ?\s))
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
;;   [4] fpos-vec: per-line first non-blank char index (nil = blank, t = uncomputed)
;;   [5] pre-vec: nil, a definition skip index, an (attrs . next-index)
;;       pair, or a tagged heading or code vector

(defsubst djot--ctx-links (ctx)     (aref ctx 0))
(defsubst djot--ctx-footnotes (ctx) (aref ctx 1))
(defsubst djot--ctx-used-ids (ctx)  (aref ctx 2))
(defsubst djot--ctx-lines (ctx)     (aref ctx 3))
(defsubst djot--ctx-fpos (ctx)      (aref ctx 4))
(defsubst djot--ctx-pre (ctx)       (aref ctx 5))

(defsubst djot--line-fpos (lines fpos-vec idx)
  "Return first non-blank index of LINES[IDX], caching in FPOS-VEC when non-nil."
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

(defun djot--note-child-limits (reversed)
  "For each nonblank line of REVERSED, give the minimum indentation after it.
Return the limits in document order.  Blank lines do not end a note."
  (let ((limit most-positive-fixnum) limits)
    (dolist (line reversed limits)
      (unless (string-empty-p line)
        (push limit limits)
        (setq limit (min limit (djot--leading-spaces line)))))))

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

(defun djot--register-note-body (label first reversed notes)
  "Register LABEL with FIRST and its REVERSED continuation lines in NOTES.
Peel complete child definitions together.  Leave siblings, dedented
continuations and complex leading blocks to the ordinary prescan."
  (let ((limits (djot--note-child-limits reversed))
        (lines (nreverse reversed))
        (indent 2)
        (direct t)
        next child)
    ;; Each child must own every following line.  Otherwise the parent
    ;; has more content and cannot be reduced to its first line.
    (while (and limits (>= (car limits) (+ indent 2))
                (djot--plain-note-head-p first)
                (setq next (djot--note-content lines))
                (setq child (djot--footnote-def-match (car next) indent)))
      (when (or direct (not (gethash label notes)))
        (puthash label (vector first) notes))
      (setq direct nil label (car child)
            first (substring (car next) (cdr child)) lines (cdr next)
            limits (cdr limits) indent (+ indent 2)))
    (let ((nested (eq (djot--first-nonblank-char first) ?\[))
          (body (vconcat (cons first lines))))
      (dotimes (i (1- (length body)))
        (let ((text (djot--strip-indent (aref body (1+ i)) indent)))
          (when (eq (djot--first-nonblank-char text) ?\[) (setq nested t))
          (aset body (1+ i) text)))
      (when (or direct (not (gethash label notes)))
        (puthash label body notes))
      (when nested
        (maphash (lambda (k v)
                   (unless (gethash k notes) (puthash k v notes)))
                 (djot--ctx-footnotes (djot--prescan body)))))))

(defun djot--heading-continuation-text (line level)
  "If LINE continues a heading of LEVEL, return its trimmed text; else nil."
  (let ((cfc (djot--first-nonblank-char line)))
    (when cfc
      (cond
       ((= cfc ?#)
        (let ((nhd (djot--heading-match line)))
          (if nhd
              (and (= (car nhd) level) (cdr nhd))
            (djot--trim-ws line))))
       ((or (= cfc ?-) (= cfc ?*))
        (unless (djot--thematic-break-p line)
          (djot--trim-ws line)))
       ((or (= cfc ?`) (= cfc ?~))
        (unless (djot--code-fence-match line)
          (djot--trim-ws line)))
       ((= cfc ?:)
        (unless (djot--div-fence-match line)
          (djot--trim-ws line)))
       ((= cfc ?>)
        (unless (djot--quote-content-start line 0)
          (djot--trim-ws line)))
       (t
        (djot--trim-ws line))))))

(defun djot--read-heading (lines start limit match &optional positions explicit-id)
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
                (setq next (djot--heading-continuation-text (aref lines i) level)))
      (when positions (aset positions i (djot--first-nonblank-pos (aref lines i))))
      (unless (string-empty-p next) (push next parts))
      (setq i (1+ i)))
    (setq parts (nreverse parts))
    (let ((text (if (cdr parts) (mapconcat #'identity parts "\n") (or (car parts) ""))))
      (vector 'heading level i text
              (and positions
                   (djot--heading-without-notes
                    (if (cdr parts) (mapconcat #'identity parts " ") text)))
              explicit-id (> i (1+ start))))))

(defun djot--prescan (lines)
  "Pre-scan LINES for defs, footnotes, heading IDs, and top-level block bounds.
Return a 6-slot context vector."
  (let* ((case-fold-search nil)
         (n (length lines))
         (links (make-hash-table :test #'equal :size 16))
         (footnotes (make-hash-table :test #'equal :size 8))
         (used-ids (make-hash-table :test #'equal :size 16))
         (fpos-vec (make-vector n t))
         (pre-vec (make-vector n nil))
         (headings-found nil)
         (i 0)
         (attr-groups nil))
    (while (< i n)
      (let* ((line (aref lines i))
             (fpos (djot--first-nonblank-pos line)))
        (aset fpos-vec i fpos)
        (if (null fpos)
            (setq attr-groups nil i (1+ i))
          (let ((fc (aref line fpos)))
            (cond
             ;; Fenced code block: memoize [code info close-i next-i indent]
             ((and (or (= fc ?`) (= fc ?~))
                   (let ((fence (djot--code-fence-match line)))
                     (when fence
                       (let ((f-idx i)
                             (ch (nth 0 fence))
                             (cnt (nth 1 fence))
                             (info (nth 2 fence))
                             (indent (nth 3 fence)))
                         (setq i (1+ i) attr-groups nil)
                         (while (and (< i n)
                                     (not (djot--code-fence-close-p (aref lines i) ch cnt)))
                           (setq i (1+ i)))
                         (let ((next-i (if (< i n) (1+ i) i)))
                           (aset pre-vec f-idx (vector 'code info i next-i indent))
                           (setq i next-i)))
                       t))))
             ;; Standalone block attributes are the only cons records.
             ((and (= fc ?\{)
                   (let ((res (djot--try-block-attrs lines i n)))
                     (when res
                       (aset pre-vec i res)
                       (push (car res) attr-groups)
                       (setq i (cdr res))
                       ;; Reserve each explicit ID even if a later row overrides it.
                       (when-let* ((eid (cdr (assoc "id" (car res)))))
                         (puthash eid 1 used-ids))
                       t))))
             ;; Heading: collect for forward references & direct pre-vec reuse
             ((and (= fc ?#)
                   (let ((hd (djot--heading-match line)))
                     (when hd
                       (let* ((id (cdr (assoc "id" (djot--finish-attrs attr-groups))))
                              (heading (djot--read-heading lines i n hd fpos-vec id)))
                         (aset pre-vec i heading)
                         (push heading headings-found)
                         (setq i (aref heading 2) attr-groups nil))
                       t))))
             ;; Link reference definition: memoize integer skip target `next-i'
             ((and (= fc ?\[)
                   (let ((ldef (djot--link-def-match line)))
                     (when ldef
                       (let ((l-idx i)
                             (label (car ldef))
                             (url (cdr ldef))
                             (parts nil))
                         (setq i (1+ i))
                         (while (and (< i n)
                                     (let ((fp (djot--first-nonblank-pos (aref lines i))))
                                       (aset fpos-vec i fp)
                                       (and fp (> (djot--leading-spaces (aref lines i)) 0))))
                           (push (djot--trim-ws (aref lines i)) parts)
                           (setq i (1+ i)))
                         (aset pre-vec l-idx i)
                         (unless (gethash label links)
                           (when parts
                             (setq url (apply #'concat url (nreverse parts))))
                           (puthash label (cons url (djot--finish-attrs attr-groups)) links))
                         (setq attr-groups nil))
                       t))))
             ;; Footnote definition: memoize integer skip target `next-i'
             ((and (= fc ?\[)
                   (let ((fdef (djot--footnote-def-match line)))
                     (when fdef
                       (let ((fn-idx i)
                             (label (car fdef))
                             (body-lines nil))
                         (setq i (1+ i))
                         (while (and (< i n)
                                     (or (djot--blank-line-p (aref lines i))
                                         (>= (djot--leading-spaces (aref lines i)) 2)))
                           (if (djot--blank-line-p (aref lines i))
                               (let ((j (1+ i)))
                                 (while (and (< j n) (djot--blank-line-p (aref lines j)))
                                   (setq j (1+ j)))
                                 (when (and (< j n) (>= (djot--leading-spaces (aref lines j)) 2))
                                   (setq body-lines (nconc (make-list (- j i) "") body-lines)))
                                 (setq i j))
                             (push (aref lines i) body-lines)
                             (setq i (1+ i))))
                         (aset pre-vec fn-idx i)
                         (if (null body-lines)
                             (djot--register-note-line line fdef footnotes)
                           (djot--register-note-body label (substring line (cdr fdef))
                                                     body-lines footnotes))
                         (setq attr-groups nil))
                       t))))
             (t
              (setq attr-groups nil i (1+ i))))))))
    ;; Assign deduplicated IDs to headings and register implicit link targets
    (dolist (hf (nreverse headings-found))
      (let* ((raw-text (aref hf 4))
             (explicit-id (aref hf 5))
             (sec-id (or explicit-id (djot--slugify raw-text used-ids)))
             (norm (djot--normalize-ref raw-text)))
        (aset hf 4 sec-id)
        (unless (or (string-empty-p norm) (gethash norm links))
          (puthash norm (cons (concat "#" sec-id) nil) links))))
    (vector links footnotes used-ids lines fpos-vec pre-vec)))

;; A block attribute source is [lines next-index current-line limit].  Inline
;; attributes use only their bounded string slice and have no source.
(defun djot--next-attr-line (source)
  "Advance SOURCE to a nonblank continuation starting with a space."
  (when source
    (let ((lines (aref source 0))
          (i (aref source 1)))
      (when (< i (aref source 3))
        (let ((line (aref lines i)))
          (when (and (> (length line) 0) (= (aref line 0) ?\s)
                     (not (djot--blank-line-p line)))
            (aset source 1 (1+ i))
            (aset source 2 line)))))))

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
        (setq next (aref source 1) line (aref source 2)))
      ;; Once a group closes, all adjacent groups must fit on this line.
      (when (< (cdr res) (length line))
        (setq res (djot--more-attrs line res (length line))))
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
;;   [7] optional footnote state: [queue seen next-number tail]

(defun djot--make-parser (lines ctx &optional events)
  "Make a parser for LINES with context CTX and initial reversed EVENTS."
  (vector 'djot-parser events lines 0 ctx nil 'blocks nil))

(defun djot--scan-div (lines start limit width ends)
  "Find the end of a WIDTH-colon div in LINES at START before LIMIT.
Return (CLOSE . ENDS), indexing nested named divs in ENDS as we go.
An unclosed div ends at LIMIT.  A bare fence can close only the
innermost div, and only if it is at least as wide as its opener."
  (let ((i (1+ start)) stack close)
    (while (and (< i limit) (not close))
      (let* ((line (aref lines i))
             (ch (djot--first-nonblank-char line))
             fence)
        (cond
         ((and (or (eq ch ?`) (eq ch ?~))
               (setq fence (djot--code-fence-match line)))
          ;; Colons inside verbatim blocks are literal text.
          (setq i (1+ i))
          (while (and (< i limit)
                      (not (djot--code-fence-close-p (aref lines i) ch (cadr fence))))
            (setq i (1+ i))))
         ((and (eq ch ?:) (setq fence (djot--div-fence-match line)))
          (cond
           ((not (string-empty-p (cadr fence)))
            (unless ends (setq ends (make-hash-table :test #'eql :size 8)))
            (push (cons i (car fence)) stack))
           ((>= (car fence) (if stack (cdar stack) width))
            (if stack
                (puthash (car (pop stack)) i ends)
              (setq close i))))))
        (setq i (1+ i))))
    (dolist (entry stack) (puthash (car entry) limit ends))
    (cons (or close limit) ends)))

(defsubst djot--push-paragraph-line (line start ctx events)
  "Push a single paragraph from LINE at START onto EVENTS using CTX."
  (push '(start paragraph nil) events)
  (setq events (djot--push-inlines (djot--paragraph-last-line line) ctx events start))
  (cons '(end paragraph) events))

(defsubst djot--push-paragraph (lines attrs ctx events)
  "Push a paragraph with ATTRS onto reversed EVENTS using CTX.
LINES is an owned list of left-trimmed lines in reverse order."
  (setcar lines (djot--paragraph-last-line (car lines)))
  (push (if attrs (list 'start 'paragraph attrs) '(start paragraph nil)) events)
  (setq events (if (cdr lines)
                   (djot--push-multiline-paragraph (nreverse lines) ctx events)
                 (djot--push-inlines (car lines) ctx events)))
  (cons '(end paragraph) events))

(defun djot--push-code-block (lines start end indent info attrs events)
  "Emit code or raw text in LINES from START up to END onto EVENTS.
Strip INDENT spaces and use the fence INFO and block ATTRS."
  ;; Use an extra empty element to give every code line a final LF.
  (let* ((count (- end start))
         (parts (if (and (zerop indent) (< end (length lines)))
                    (let ((copy (substring lines start (1+ end))))
                      (aset copy count "")
                      copy)
                  (let ((copy (make-vector (1+ count) "")))
                    (dotimes (j count)
                      (aset copy j (djot--strip-indent (aref lines (+ start j)) indent)))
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

(defun djot--push-heading (parser heading attrs events nested)
  "Push HEADING and its section boundaries onto reversed EVENTS.
Use PARSER's reference and section state.  A NESTED heading carries
its own ID, while a top-level heading puts the ID on its section."
  (let* ((ctx (aref parser 4))
         (level (aref heading 1))
         (inlines (djot--parse-inlines (aref heading 3) ctx))
         (explicit-id (cdr (assoc "id" attrs)))
         (known-id (and (not explicit-id) (aref heading 4)))
         (registered (and known-id (not (aref heading 6))
                          (eq (caar inlines) 'str) (null (cdr inlines))))
         (plain (unless registered (djot--events-plain-text inlines)))
         (id (or explicit-id known-id (djot--slugify plain (djot--ctx-used-ids ctx))))
         (heading-attrs
          (cond
           (nested (djot--attrs-merge (list (cons "id" id)) attrs))
           (explicit-id
            (let (filtered)
              (dolist (kv attrs (nreverse filtered))
                (unless (string= (car kv) "id") (push kv filtered)))))
           (t attrs))))
    ;; Inline markup can give a heading a second, plain-text reference label.
    (unless registered
      (let ((links (djot--ctx-links ctx)) (label (djot--normalize-ref plain)))
        (unless (or (string-empty-p label) (gethash label links))
          (puthash label (cons (concat "#" id) nil) links))))
    (unless nested
      (let ((sections (aref parser 5)))
        (while (and sections (>= (car sections) level))
          (push '(end section) events)
          (pop sections))
        (push (list 'start 'section (list (cons "id" id))) events)
        (aset parser 5 (cons level sections))))
    (push (if (and (null heading-attrs) (<= level 6))
              (aref djot--bare-heading-starts level)
            (list 'start 'heading (list :level level :attrs heading-attrs)))
          events)
    (cons '(end heading) (nconc (nreverse inlines) events))))

(defun djot--parse-block-batch (parser stop &optional in-container)
  "Push complete blocks onto PARSER's reversed events until line STOP.
STOP is a soft, zero-based limit.  Use zero for the next block only.
IN-CONTAINER suppresses section wrappers around headings."
  (let* ((events (aref parser 1))
         (before events)
         (lines (aref parser 2))
         (i (aref parser 3))
         (ctx (aref parser 4))
         (n (length lines))
         (div-ends nil)
         (outer-limits nil)
         (attr-groups nil)
         (top-p (and (not in-container) (eq lines (djot--ctx-lines ctx))))
         (fpos-vec (and top-p (djot--ctx-fpos ctx)))
         (pre-vec (and top-p (djot--ctx-pre ctx))))
    ;; Skip leading blanks and definitions even if we have reached STOP.
    ;; Keep attributes with their block and finish any open divs.
    (while (and (< i n)
                (or (< i stop) (eq events before) attr-groups outer-limits))
      (let* ((line (aref lines i))
             (pre (and pre-vec (aref pre-vec i)))
             (fpos (djot--line-fpos lines fpos-vec i)))
        (cond
         ;; Blank line
         ((null fpos)
          (setq attr-groups nil i (1+ i)))

         ;; An isolated paragraph needs no continuation scan or line list.
         ((and (not pre) (not attr-groups)
               (or (= (1+ i) n) (and fpos-vec (null (aref fpos-vec (1+ i)))))
               (not (aref djot--subblock-starter-table (aref line fpos)))
               (not (djot--list-plausible-p line fpos)))
          (setq events (djot--push-paragraph-line line fpos ctx events)
                i (1+ i))
          ;; Leave the separator for the next refill on a single-block pull.
          (when (and (< i n) (< i stop)) (setq i (1+ i))))

         ;; Memoized top-level link/footnote definition skip target
         ((integerp pre)
          (setq i pre attr-groups nil))

         ;; Keep groups separate until the target block is known.
         ((let ((res (if pre-vec
                         (and (consp pre) pre)
                       (and (= (aref line fpos) ?\{)
                            (djot--try-block-attrs lines i n)))))
            (when res
              (push (car res) attr-groups)
              (setq i (cdr res))
              t)))

         ;; Memoized top-level fenced code block / raw block
         ((and (vectorp pre) (eq (aref pre 0) 'code))
          (setq events (djot--push-code-block lines (1+ i) (aref pre 2) (aref pre 4)
                                               (aref pre 1) (djot--finish-attrs attr-groups) events)
                i (aref pre 3)
                attr-groups nil))

         (t
          (let ((fc (aref line fpos))
                (pending-attrs (djot--finish-attrs attr-groups))
                quote-start first-row heading)
            (setq attr-groups nil)
            (cond
             ;; Link reference definition (inside containers)
             ((and (= fc ?\[) (not pre-vec) (djot--link-def-match line))
              (setq i (1+ i))
              (while (and (< i n)
                          (not (djot--blank-line-p (aref lines i)))
                          (> (djot--leading-spaces (aref lines i)) 0))
                (setq i (1+ i))))

             ;; Footnote definition (inside containers)
             ((and (= fc ?\[) (not pre-vec) (djot--footnote-def-match line))
              (setq i (1+ i))
              (let ((cont t))
                (while (and cont (< i n))
                  (cond
                   ((>= (djot--leading-spaces (aref lines i)) 2)
                    (setq i (1+ i)))
                   ((djot--blank-line-p (aref lines i))
                    (let ((j (1+ i)))
                      (while (and (< j n) (djot--blank-line-p (aref lines j)))
                        (setq j (1+ j)))
                      (if (and (< j n) (>= (djot--leading-spaces (aref lines j)) 2))
                          (setq i j)
                        (setq cont nil))))
                   (t (setq cont nil))))))

             ;; Thematic break
             ((and (or (= fc ?-) (= fc ?*)) (djot--thematic-break-p line))
              (push (if pending-attrs
                        (list 'thematic-break pending-attrs)
                      '(thematic-break nil))
                    events)
              (setq i (1+ i)))

             ((and (= fc ?#)
                   (setq heading
                         (or (and (vectorp pre) (eq (aref pre 0) 'heading) pre)
                             (let ((match (djot--heading-match line)))
                               (and match (djot--read-heading lines i n match))))))
              (setq events (djot--push-heading parser heading pending-attrs events
                                               (or in-container outer-limits))
                    i (aref heading 2)))

             ;; Fenced code block / Raw block (inside containers)
             ((and (not pre-vec) (or (= fc ?`) (= fc ?~))
                   (let ((fence (djot--code-fence-match line)))
                     (when fence
                       (let ((ch (nth 0 fence))
                             (cnt (nth 1 fence))
                             (info (nth 2 fence))
                             (indent (nth 3 fence))
                             (start (1+ i)))
                         (setq i start)
                         (while (and (< i n)
                                     (not (djot--code-fence-close-p (aref lines i) ch cnt)))
                           (setq i (1+ i)))
                         (setq events (djot--push-code-block lines start i indent info pending-attrs events))
                         (when (< i n) (setq i (1+ i))))
                       t))))

             ;; Enter the div in the same vector.  Its closing fence is
             ;; the exclusive limit for every block reader inside it.
             ((and (= fc ?:)
                   (let ((div (djot--div-fence-match line)))
                     (when div
                       (let* ((cls (cadr div))
                              (attrs (if (string-empty-p cls)
                                         pending-attrs
                                       (djot--attrs-merge pending-attrs (list (cons "class" cls)))))
                              (close (and div-ends (gethash i div-ends))))
                         (unless close
                           (let ((bounds (djot--scan-div lines i n (car div) div-ends)))
                             (setq close (car bounds) div-ends (cdr bounds))))
                         (push (if attrs (list 'start 'div attrs) '(start div nil)) events)
                         (push n outer-limits)
                         (setq n (min close n) i (1+ i) pre-vec nil))
                       t))))

             ;; Block quote > (must be followed by space/tab or EOL)
             ((and (= fc ?>) (setq quote-start (djot--quote-content-start line fpos)))
              (let ((attrs pending-attrs)
                    (bq-lines (list (substring line quote-start)))
                    (cont t))
                (setq i (1+ i))
                (while (and cont (< i n))
                  (let ((cur (aref lines i)))
                    (cond
                     ((let ((pos (djot--quote-content-start cur 0)))
                        (when pos
                          (push (substring cur pos) bq-lines)
                          (setq i (1+ i))
                          t)))
                     ((and (not (djot--blank-line-p (car bq-lines)))
                           (let ((cfc (djot--first-nonblank-char cur)))
                             (and cfc
                                  (not (and (= cfc ?#) (djot--heading-match cur)))
                                  (not (and (or (= cfc ?-) (= cfc ?*)) (djot--thematic-break-p cur)))
                                  (not (and (or (= cfc ?`) (= cfc ?~)) (djot--code-fence-match cur)))
                                  (not (and (= cfc ?:) (djot--div-fence-match cur)))
                                  (not (and (= cfc ?|) (djot--table-row cur)))
                                  (not (djot--list-marker-match cur t)))))
                      (push (djot--trim-left-hws cur) bq-lines)
                      (setq i (1+ i)))
                     (t (setq cont nil)))))
                (push (if attrs (list 'start 'blockquote attrs) '(start blockquote nil)) events)
                (setq events (djot--push-blocks (vconcat (nreverse bq-lines)) ctx events t))
                (push '(end blockquote) events)))

             ;; List (bullet, ordered, task, definition) with O(1) plausibility guard
             ((and (djot--list-plausible-p line fpos)
                   (let ((lm (djot--list-marker-match line)))
                     (when lm
                       (let ((res (djot--parse-list lines i lm pending-attrs ctx events n)))
                         (setq events (car res)
                               i (cdr res)))
                       t))))

             ;; Pipe table
             ((and (= fc ?|) (setq first-row (djot--table-row line fpos)))
              (let ((res (djot--parse-table lines i first-row pending-attrs ctx events n)))
                (setq events (car res)
                      i (cdr res))))

             ;; Paragraph (in Djot, blank line terminates a paragraph)
             (t
              (let ((para-lines (list (if (= fpos 0) line (substring line fpos)))))
                (setq i (1+ i))
                (while (and (< i n)
                            (let* ((cur (aref lines i))
                                   (cfp (djot--line-fpos lines fpos-vec i)))
                              (cond
                               ((null cfp)
                                (when (< i stop) (setq i (1+ i)))
                                nil)
                               ((if pre-vec
                                    (integerp (aref pre-vec i))
                                  (and (= (aref cur cfp) ?\[)
                                       (or (djot--link-def-match cur)
                                           (djot--footnote-def-match cur))))
                                nil)
                               (t
                                (push (if (= cfp 0) cur (substring cur cfp)) para-lines)
                                (setq i (1+ i))
                                t)))))
                (setq events (djot--push-paragraph para-lines pending-attrs ctx events)))))))))
      (when outer-limits
        ;; Finish all levels sharing an implicit end.  An explicit fence
        ;; consumes one line, never a line belonging to the parent.
        (while (and outer-limits (= i n))
          (push '(end div) events)
          (setq n (pop outer-limits)
                i (min (1+ i) n)
                attr-groups nil))
        ;; The next sibling may use top-level prescan records again.
        (unless outer-limits
          (setq pre-vec (and top-p (djot--ctx-pre ctx))
                div-ends nil))))
    (aset parser 1 events)
    (aset parser 3 i)))

(defun djot--close-sections (parser)
  "Push closing events for open sections onto PARSER's reversed events."
  (let ((events (aref parser 1)))
    (dolist (_ (aref parser 5))
      (push '(end section) events))
    (aset parser 5 nil)
    (aset parser 1 events)))

(defun djot--parse-blocks (parser &optional in-container)
  "Parse all remaining blocks of PARSER and return the reversed events.
When IN-CONTAINER is non-nil, headings do not wrap in `<section>'."
  (djot--parse-block-batch parser (length (aref parser 2)) in-container)
  (djot--close-sections parser))

(defun djot--list-start-event (lm tight attrs)
  "Return a list opener for marker LM, tightness TIGHT and ATTRS."
  (let ((kind (djot--lm-kind lm)))
    (if (and (eq kind 'bullet) (null attrs))
        (if tight
            '(start list (:kind bullet :tight t :style nil :start nil :attrs nil))
          '(start list (:kind bullet :tight nil :style nil :start nil :attrs nil)))
      (list 'start 'list (list :kind kind :tight tight
                               :style (djot--lm-style lm)
                               :start (djot--lm-start lm)
                               :attrs attrs)))))

(defun djot--plain-continuations-p (lines)
  "Can all but the first of LINES pass unchanged through quotes and lists?
Leave blanks, indentation and markers to the full block parser."
  (let ((i 1) (n (length lines)))
    (while (and (< i n)
                (let ((line (aref lines i)))
                  (and (eq (djot--first-nonblank-pos line) 0)
                       (not (aref djot--subblock-starter-table (aref line 0)))
                       (not (and (djot--list-plausible-p line 0)
                                 (djot--list-marker-match line t))))))
      (setq i (1+ i)))
    (= i n)))

(defun djot--push-container-chain (lines ctx events)
  "Parse a container prefix in LINES with CTX and reversed EVENTS.
Consecutive quote and list markers form a chain of single-child blocks.
Keep the last marker for normal parsing, including item whitespace rules."
  (let* ((line (aref lines 0))
         (limit (length line))
         (pos 0)
         (last-start 0)
         pending next closers)
    ;; A suffix of stars, dashes and spaces may be a thematic break.
    ;; Locate it once instead of testing the rest of the line at each level.
    (while (and (> limit 0) (memq (aref line (1- limit)) '(?- ?* ?\s ?\t)))
      (setq limit (1- limit)))
    (while (and (< pos limit)
                (setq next (or (djot--quote-content-start line pos)
                               (djot--list-marker-match line nil pos)))
                (or (integerp next) (not (eq (djot--lm-kind next) 'definition))))
      ;; A quote has only a body offset.  A list also carries task and
      ;; numbering metadata.  Neither can have siblings in this slice.
      (cond
       ((integerp pending)
        (push '(start blockquote nil) events)
        (push '(end blockquote) closers))
       (pending
        (push (djot--list-start-event pending t nil) events)
        (push (djot--list-item-start-event (djot--lm-task pending) t) events)
        (push '(end list) closers)
        (push '(end list-item) closers)))
      (setq pending next
            last-start pos
            pos (if (integerp next) next (djot--lm-body-start next))))
    (when (> last-start 0)
      (setq lines (copy-sequence lines))
      (aset lines 0 (substring line last-start)))
    (setq events (djot--parse-blocks (djot--make-parser lines ctx events) t))
    (dolist (ev closers) (push ev events))
    events))

(defun djot--push-blocks (lines ctx events &optional in-container)
  "Push blocks from LINES onto reversed EVENTS using CTX.
IN-CONTAINER supplies a private line vector and suppresses sections."
  (let* ((first (and in-container (> (length lines) 0) (aref lines 0)))
         (pos (and first (djot--first-nonblank-pos first)))
         (quoted (and pos (= (aref first pos) ?>)))
         (depth (and quoted (djot--strip-common-quotes lines)))
         (list-p (and pos (not quoted) (djot--list-plausible-p first pos))))
    (cond
     ((and depth (> depth 0))
      (dotimes (_ depth) (push '(start blockquote nil) events))
      (setq events (djot--push-blocks lines ctx events t))
      (dotimes (_ depth) (push '(end blockquote) events))
      events)
     ((and (or quoted list-p)
           (or (= (length lines) 1) (djot--plain-continuations-p lines)))
      (djot--push-container-chain lines ctx events))
     ;; The first-line checks already rule out every other block kind.
     ;; Avoid a second block parser for a one-line paragraph in a container.
     ((and pos (= (length lines) 1)
           (not (aref djot--subblock-starter-table (aref first pos))))
      (djot--push-paragraph-line first pos ctx events))
     (t (djot--parse-blocks (djot--make-parser lines ctx events) in-container)))))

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
              (let* ((new-style (if (eq style 'lower-roman) 'lower-alpha 'upper-alpha))
                     (new-start (if (eq new-style 'lower-alpha)
                                    (1+ (- (aref inner 0) ?a))
                                  (1+ (- (aref inner 0) ?A))))
                     (copy (copy-sequence first-lm)))
                (aset copy 2 new-style)
                (aset copy 3 new-start)
                copy)
            first-lm))
      first-lm)))

(defsubst djot--push-definition-item (item-body ctx events)
  "Push the term and definition from ITEM-BODY onto reversed EVENTS using CTX.
ITEM-BODY is a single line or a vector of lines in source order."
  (let* ((lines (if (stringp item-body) (list item-body) (append item-body nil)))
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
    (push '(start term nil) events)
    (setq events (djot--push-inlines
                  (mapconcat #'identity (nreverse term-lines) "\n") ctx events))
    (push '(end term) events)
    (push '(start definition nil) events)
    (setq events (djot--push-blocks (vconcat lines) ctx events t))
    (cons '(end definition) events)))

(defun djot--parse-list (lines start-idx first-lm attrs ctx events n)
  "Parse a Djot list in LINES from START-IDX up to the exclusive limit N.
Push onto reversed EVENTS and return (EVENTS . NEXT-IDX)."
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
                  (= (djot--lm-indent cur-lm) base-indent)
                  (string= (djot--lm-marker cur-lm) marker)
                  (or (not (eq kind 'ordered))
                      (eq (djot--lm-style cur-lm) style)
                      ;; Allow single-letter roman inside alpha list only when not separated by blank line
                      (and (not saw-blank)
                           (memq style '(lower-alpha upper-alpha))
                           (eq (djot--lm-style cur-lm)
                               (if (eq style 'lower-alpha)
                                   'lower-roman 'upper-roman))
                           (= (length (djot--lm-inner cur-lm)) 1))))
        (when (and saw-blank (not prev-ended-with-sublist)) (setq tight nil))
        (let* ((line (aref lines i))
               (body (djot--lm-body-start cur-lm))
               (item-lines (list (if (= body (length line)) "" (substring line body))))
               (item-saw-internal-blank nil)
               (ended-with-sublist nil)
               (item-task (djot--lm-task cur-lm))
               (next-lm nil)
               (next-lm-known nil))
          (setq i (1+ i) saw-blank nil)
          (let ((cont t))
            (while (and cont (< i n))
              (let* ((cur (aref lines i))
                     (cfp (djot--line-fpos lines fpos-vec i)))
                (cond
                 ((null cfp)
                  (let ((j (1+ i)))
                    (while (and (< j n) (null (djot--line-fpos lines fpos-vec j)))
                      (setq j (1+ j)))
                    (cond
                     ((and (< j n) (> (djot--leading-spaces (aref lines j)) base-indent))
                      ;; Preserve the whole run, including blank lines inside code.
                      (setq item-lines (nconc (make-list (- j i) "") item-lines))
                      ;; Only mark loose if the indented block is NOT a sublist
                      (if (let ((jfp (djot--line-fpos lines fpos-vec j)))
                            (and jfp
                                 (djot--list-plausible-p (aref lines j) jfp)
                                 (djot--list-marker-match (aref lines j) t)))
                          (setq ended-with-sublist t)
                        (setq item-saw-internal-blank t))
                      (setq i j))
                     (t
                      (setq saw-blank t i j cont nil)))))
                 ((> (djot--leading-spaces cur) base-indent)
                  (push (djot--strip-indent cur (1+ base-indent))
                        item-lines)
                  (setq i (1+ i)))
                 ;; Lazy continuation if no blank line preceded and not a new block
                 ((let ((cfc (aref cur cfp)))
                    (and (not item-saw-internal-blank)
                         (not (and (= cfc ?#) (djot--heading-match cur)))
                         (not (and (or (= cfc ?-) (= cfc ?*)) (djot--thematic-break-p cur)))
                         (not (and (or (= cfc ?`) (= cfc ?~)) (djot--code-fence-match cur)))
                         (not (and (= cfc ?:) (djot--div-fence-match cur)))
                         (not (and (= cfc ?>) (djot--quote-content-start cur 0)))
                         (progn
                           (setq next-lm (and (djot--list-plausible-p cur cfp)
                                              (djot--list-marker-match cur))
                                 next-lm-known t)
                           (null next-lm))))
                  (setq next-lm-known nil)
                  (push (if (= cfp 0) cur (substring cur cfp)) item-lines)
                  (setq i (1+ i)))
                 (t (setq cont nil))))))
          (when item-saw-internal-blank (setq tight nil))
          (setq prev-ended-with-sublist ended-with-sublist)
          ;; Keep single-line items as bare strings to avoid allocating 1-slot vectors
          (push (cons item-task
                      (if (cdr item-lines)
                          (vconcat (nreverse item-lines))
                        (car item-lines)))
                items)
          (setq cur-lm (if next-lm-known
                           next-lm
                         (and (< i n)
                              (let ((ifp (djot--line-fpos lines fpos-vec i)))
                                (and ifp
                                     (djot--list-plausible-p (aref lines i) ifp)
                                     (djot--list-marker-match (aref lines i))))))))))
    (setq items (nreverse items))
    (push (djot--list-start-event first-lm tight attrs) events)
    (dolist (item items)
      (let ((item-task (car item))
            (item-body (cdr item)))
        (cond
         ((eq kind 'definition)
          (setq events (djot--push-definition-item item-body ctx events)))

         ;; Fast path for single-line list items (skips `vconcat' & recursive block parser)
         ((stringp item-body)
          (push (djot--list-item-start-event item-task tight) events)
          (let ((cfp (djot--first-nonblank-pos item-body)))
            (when cfp
              (let ((cfc (aref item-body cfp)))
                (if (or (aref djot--subblock-starter-table cfc)
                        (djot--list-plausible-p item-body cfp))
                    (setq events (djot--push-blocks (vector item-body) ctx events t))
                  (let* ((llen (length item-body))
                         (e llen))
                    (while (and (> e cfp) (djot--hspace-p (aref item-body (1- e))))
                      (setq e (1- e)))
                    (when (and (< e llen)
                               (> e cfp)
                               (= (aref item-body (1- e)) ?\\)
                               (= (aref item-body e) ?\s))
                      (setq e (1+ e)))
                    (let ((trimmed (if (and (= cfp 0) (= e llen))
                                       item-body
                                     (substring item-body cfp e))))
                      (push '(start paragraph nil) events)
                      (setq events (djot--push-inlines trimmed ctx events))
                      (push '(end paragraph) events)))))))
          (push '(end list-item) events))

         (t
          (push (djot--list-item-start-event item-task tight) events)
          (setq events (djot--push-blocks item-body ctx events t))
          (push '(end list-item) events)))))
    (push '(end list) events)
    (cons events i)))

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
    ;; Optional caption: blank line(s) followed by ^ caption
    (let ((j i))
      (while (and (< j n) (djot--blank-line-p (aref lines j)))
        (setq j (1+ j)))
      (when (and (< j n)
                 (eq (djot--first-nonblank-char (aref lines j)) ?^)
                 (string-match "\\`[ \t]*\\^[ \t]+\\(.*\\)\\'" (aref lines j)))
        (let ((cap-lines (list (match-string 1 (aref lines j)))))
          (setq j (1+ j))
          (while (and (< j n) (not (djot--blank-line-p (aref lines j))))
            (push (djot--trim-ws (aref lines j)) cap-lines)
            (setq j (1+ j)))
          (setq caption (mapconcat #'identity (nreverse cap-lines) "\n")
                i j))))
    (setq rows (nreverse rows))
    (let ((aligns nil))
      (push (if attrs (list 'start 'table attrs) '(start table nil)) events)
      (when caption
        (push '(start caption nil) events)
        (setq events (djot--push-inlines caption ctx events))
        (push '(end caption) events))
      (while rows
        (let ((row (pop rows)))
          (if (eq (car row) 'sep)
              (setq aligns (cdr row))
            ;; A separator immediately after this row makes it a header.
            (let ((head (eq (caar rows) 'sep)))
              (when head (setq aligns (cdr (pop rows))))
              (push (if head '(start table-row (:head t)) '(start table-row (:head nil))) events)
              (let ((al aligns))
                (dolist (cell (cdr row))
                  (push (djot--table-cell-start-event head (or (pop al) 'default)) events)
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
;; uses hi as the alt text.  For ["hi"][], `djot--push-reference' looks
;; up hi while the link still displays “hi”.  Both derive their plain
;; text with `djot--label-piece'.  Only lookup normalizes whitespace.
(defvar djot--label-kind nil
  "How to parse inlines whose text will be used as a label.
With nil, emit ordinary inline events.  Both `image' and `reference'
mark paired quotes so label text can omit their delimiters.  Inside an
image, also suppress footnote references so they cannot number a note.
Nested inline slices inherit the binding.")

(defsubst djot--label-piece (event)
  "Return EVENT's literal contribution to label text, or nil to omit it."
  (pcase (car event)
    ('str (cadr event))
    ((or 'softbreak 'hardbreak) "\n")
    ((or 'left-single-quote 'right-single-quote) (unless (eq (cadr event) 'paired) "'"))
    ((or 'left-double-quote 'right-double-quote) (unless (eq (cadr event) 'paired) "\""))
    ('ellipses "...")
    ('en-dash "--")
    ('em-dash "---")
    ('raw-inline (nth 2 event))))

(defun djot--mark-label-quote-pair (open close)
  "Mark both delimiters of a label quote pair.
OPEN and CLOSE are cells of the reversed event list.  Replace their
events in place because the event literals themselves may be shared."
  (if (eq (caar open) 'left-double-quote)
      (progn (setcar open '(left-double-quote paired))
             (setcar close '(right-double-quote paired)))
    (setcar open '(left-single-quote paired))
    (setcar close '(right-single-quote paired))))

(defun djot--label-content (children)
  "Extract plain label text from reversed CHILDREN."
  (let (parts)
    (dolist (event children)
      (let ((piece (djot--label-piece event)))
        (when piece (push piece parts))))
    (apply #'concat parts)))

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

;; Each inline string owns one memo shared by its recursive slices.
;; The car is a lazily allocated bracket table.  The cdr holds the
;; latest suffix (MARKER FROM . END) known to contain no literal closer.
(defsubst djot--known-miss-p (memo marker pos end)
  "Check whether MEMO rules out a MARKER closer between POS and END."
  (let ((miss (assq marker (cdr memo))))
    (and miss (>= pos (cadr miss)) (<= end (cddr miss)))))

(defun djot--missing-closer-p (str pos end marker closer memo)
  "Record in MEMO if STR[POS..END) contains no literal CLOSER for MARKER."
  (let ((raw (string-search closer str pos)))
    (unless (and raw (<= (+ raw (length closer)) end))
      (let ((miss (assq marker (cdr memo)))
            (range (cons pos (if raw end (length str)))))
        (if miss
            (setcdr miss range)
          (push (cons marker range) (cdr memo))))
      t)))

(defconst djot--balanced-bracket-re "[]\\`[]"
  "Fast-skip regexp for balanced bracket scanning.")

(defconst djot--balanced-paren-re "[\\`()]"
  "Fast-skip regexp for balanced parenthesis scanning.")

(defun djot--find-balanced (str start end memo)
  "Match the bracket or parenthesis at START in STR before END.
Record nested pairs in MEMO, skipping escaped and verbatim characters.
A negative entry records the bound of an unsuccessful search."
  (let* ((open (aref str start))
         (re (if (= open ?\[) djot--balanced-bracket-re djot--balanced-paren-re))
         (i (1+ start))
         (pairs (car memo))
         stack hit found unmatched-tick)
    (while (and (< i end) (not found)
                (setq hit (string-match-p re str i))
                (< hit end))
      (let ((c (aref str hit)))
        (cond
         ((= c ?\\)
          (setq i (+ hit 2)))
         ((= c ?`)
          (let ((j (1+ hit)))
            (while (and (< j end) (= (aref str j) ?`))
              (setq j (1+ j)))
            (let ((close (djot--find-matching-backticks str j (- j hit) end)))
              (if close
                  (setq i (+ close (- j hit)))
                (setq unmatched-tick hit i j)))))
         ((= c open)
          ;; One level of nesting needs no index.  Before allocating
          ;; one, rule out the common case of a wholly unfinished label.
          (if (and stack (not pairs)
                   (djot--missing-closer-p str start end open (if (= open ?\[) "]" ")") memo))
              (setq i end)
            (when (and stack (not pairs))
              (setq pairs (make-hash-table :test #'eql :size 8))
              (setcar memo pairs))
            (push hit stack)
            (setq i (1+ hit))))
         (stack
          ;; A longer slice could close an unmatched backtick and hide
          ;; the bracket that currently appears to close this pair.
          (when (and pairs (or (not unmatched-tick) (> (car stack) unmatched-tick)))
            (puthash (car stack) hit pairs))
          (pop stack)
          (setq i (1+ hit)))
         (t (setq found hit)))))
    (when (and pairs (not found))
      ;; If the outer opener failed, its matched children are still valid.
      (dolist (pos stack) (puthash pos (- end) pairs))
      (puthash start (- end) pairs))
    found))

(defsubst djot--balanced-close (str start end memo)
  "Look up the close for START in STR, scanning on a miss in MEMO.
Never consume a closer outside END or propagate a miss to a different slice."
  (let* ((pairs (car memo))
         (hit (and pairs (gethash start pairs))))
    (cond
     ((and hit (>= hit 0) (< hit end)) hit)
     ((and hit (= hit (- end))) nil)
     ((and (cdr memo) (djot--known-miss-p memo (aref str start) start end)) nil)
     (t (djot--find-balanced str start end memo)))))

(defconst djot--braced-delim-res
  '((?_ . "[\\`_]") (?* . "[\\`*]") (?= . "[\\`=]")
    (?+ . "[\\`+]") (?- . "[\\`-]") (?^ . "[\\`^]") (?~ . "[\\`~]"))
  "Pre-compiled fast-skip regexes for `djot--find-braced-delim-close'.")

(defun djot--find-braced-delim-close (str pos delim-ch &optional end)
  "Find closing `DELIM-CH}' in STR from POS (up to END); return index or nil."
  (let* ((len (or end (length str)))
         (lim (1- len))
         (re (or (cdr (assq delim-ch djot--braced-delim-res))
                 (format "[\\`%c]" delim-ch)))
         (i pos)
         (found nil)
         hit)
    (while (and (< i lim) (not found)
                (setq hit (string-match-p re str i))
                (< hit lim))
      (let ((c (aref str hit)))
        (cond
         ((= c ?\\)
          (setq i (+ hit 2)))
         ((= c ?`)
          (let ((j (1+ hit)))
            (while (and (< j len) (= (aref str j) ?`))
              (setq j (1+ j)))
            (let ((close (djot--find-matching-backticks str j (- j hit) len)))
              (setq i (if close (+ close (- j hit)) j)))))
         ((and (= c delim-ch) (= (aref str (1+ hit)) ?\}))
          (setq found hit))
         (t (setq i (1+ hit))))))
    found))

(defun djot--braced-close (str pos marker end memo)
  "Find a braced MARKER closer in STR between POS and END.
Share failed suffix searches in MEMO with simple delimiter lookahead."
  (unless (djot--known-miss-p memo marker pos end)
    (let ((close (djot--find-braced-delim-close str pos marker end)))
      (unless close
        ;; Backticks in comments or attributes can hide a closer from
        ;; one scan but leave it visible to a different caller.
        (djot--missing-closer-p str pos end marker (string marker ?\}) memo))
      close)))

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

(defconst djot--delim-scan-res
  '((?_ . "[]\\`<{[_]")
    (?* . "[]\\`<{[*]")
    (?^ . "[]\\`<{[^]")
    (?~ . "[]\\`<{[~]"))
  "Pre-compiled fast-skip regexes for `djot--find-simple-delim-close'.")

(defun djot--run-depth (str start end limit)
  "Count open levels in a delimiter run at START..END in STR before LIMIT.
The final marker before a closing brace cannot open or close.  Before
whitespace it cannot open, but it can offset one earlier opener.
At least one opener remains because an empty pair cannot close."
  (let ((width (- end start)))
    (cond
     ((or (= end limit) (djot--ws-char-p (aref str end))) (max 1 (- width 2)))
     ((= (aref str end) ?\}) (1- width))
     (t width))))

(defsubst djot--can-close-delim-p (str pos hit end)
  "Can the delimiter at HIT close text starting at POS in STR before END?"
  (and (> hit pos)
       (not (djot--ws-char-p (aref str (1- hit))))
       (or (= (1+ hit) end) (/= (aref str (1+ hit)) ?\}))))

(defun djot--find-simple-delim-close (str pos delim-ch len memo &optional run)
  "Find a closer for DELIM-CH in STR starting at POS, up to LEN.
POS follows the first opener.  Share MEMO with nested link searches.
For repeated openers, optional RUN is an output pair (START . INNER).
Allow unmatched leading markers in this mode.  START is the first paired
opener, or the position after the run if none match.  INNER holds the
reusable closing positions, from the outermost to the innermost."
  (let ((re (cdr (assq delim-ch djot--delim-scan-res)))
        (i pos)
        (bracket-depth 0)
        (remaining 1)
        (collect run)
        (close nil))
    ;; All candidate suffixes of the opening run see the same closers.
    ;; Search once for the longest match instead of retrying each suffix.
    (when (and (< i len) (= (aref str i) delim-ch))
      (while (and (< i len) (= (aref str i) delim-ch))
        (setq i (1+ i)))
      (setq remaining (djot--run-depth str (1- pos) i len))
      (when run (setcar run i)))
    (while (and (< i len) (> remaining 0))
      (let ((hit (string-match-p re str i)))
        (if (or (null hit) (>= hit len))
            (setq i len)
          (setq i hit)
          (let ((c (aref str i)))
            (cond
             ((and (= c ?\\) (< (1+ i) len))
              (setq i (+ i 2)))
             ((= c ?`)
              (let ((start i))
                (while (and (< i len) (= (aref str i) ?`))
                  (setq i (1+ i)))
                (let* ((cnt (- i start))
                       (close (djot--find-matching-backticks str i cnt len)))
                  (setq i (if close (+ close cnt) len)))))
             ;; Skip autolinks `<https://...>'
             ((and (= c ?<) (djot--match-autolink str i len))
              (setq i (match-end 0)))
             ;; Skip braced delimiters `{_ ... _}'
             ((and (= c ?\{) (< (1+ i) len)
                   (memq (aref str (1+ i)) '(?_ ?* ?= ?+ ?- ?^ ?~))
                   (let ((close (djot--braced-close str (+ i 2) (aref str (1+ i)) len memo)))
                     (when close
                       (setq i (+ close 2))
                       t))))
             ;; Skip valid `{...}' attribute blocks so `*` inside quotes doesn't close
             ((and (= c ?\{)
                   (let ((attr-res (djot--parse-attrs-at str i len)))
                     (when attr-res
                       (setq i (cdr attr-res))
                       t))))
             ;; Track bracket depth so delimiter inside `[...]` doesn't escape `]`
             ((= c ?\[)
              (setq bracket-depth (1+ bracket-depth) i (1+ i)))
             ((= c ?\])
              (if (= bracket-depth 0)
                  (setq i len)
                (setq bracket-depth (1- bracket-depth))
                (if (and (< (1+ i) len) (= (aref str (1+ i)) ?\()
                         (let ((close-p (djot--balanced-close str (1+ i) len memo)))
                           (when close-p
                             (setq i (1+ close-p))
                             t)))
                    nil
                  (setq i (1+ i)))))
             ((= c delim-ch)
              (let ((can-close (djot--can-close-delim-p str pos i len))
                    (can-open (and (< (1+ i) len)
                                   (not (djot--ws-char-p (aref str (1+ i))))
                                   (not (= (aref str (1+ i)) ?\})))))
                (cond
                 ;; Pure opener after whitespace (e.g. `*not strong *strong*`):
                 ;; at bracket-depth 0, a real inner opener (run followed by non-ws)
                 ;; either steals the closer or both fail, so abort without recursion.
                 ((and can-open (not can-close))
                  ;; A nested opener may win in a shorter slice even when
                  ;; it fails here.  Reparse inner levels in that case.
                  (when collect
                    (setcdr collect nil)
                    (setq collect nil))
                  (let ((abort nil))
                    (if (= bracket-depth 0)
                        (let ((j (1+ i)))
                          (while (and (< j len) (= (aref str j) delim-ch))
                            (setq j (1+ j)))
                          (if (and (< j len)
                                   (not (djot--ws-char-p (aref str j)))
                                   (not (= (aref str j) ?\})))
                              (setq abort t)
                            (setq abort (djot--find-simple-delim-close str (1+ i) delim-ch len memo))))
                      (setq abort (djot--find-simple-delim-close str (1+ i) delim-ch len memo)))
                    (if abort
                        (setq i len)
                      (setq i (1+ i)))))
                 (can-close
                  (when (and collect close) (push close (cdr collect)))
                  (setq remaining (1- remaining)
                        close i
                        i (1+ i)))
                 (t (setq i (1+ i))))))
             (t (setq i (1+ i))))))))
    (cond
     ((and run close)
      (setcar run (+ (1- pos) remaining))
      close)
     ((zerop remaining) close))))

(defconst djot--word-space-table
  (djot--make-char-table '((9 . 13) (#x2000 . #x200a))
                         '(?\s #xa0 #x1680 #x2028 #x2029 #x202f #x205f #x3000 #xfeff))
  "Whitespace that separates a bare word from preceding inline text.")

(defun djot--attach-trailing-attrs (events attrs &optional tail-length)
  "Attach ATTRS to the last element in reversed EVENTS, or wrap its last word.
TAIL-LENGTH bounds the final source fragment of a combined text event."
  (if (null attrs)
      events
    (let ((top (car events)))
      (cond
       ;; Last event is `(end TAG)': replace matching `(start TAG ...)' spine slot
       ((and (consp top) (eq (car top) 'end))
        (let ((tag (cadr top))
              (depth 0)
              (cursor events)
              (done nil))
          (while (and cursor (not done))
            (let ((ev (car cursor)))
              (cond
               ((and (consp ev) (eq (car ev) 'end) (eq (cadr ev) tag))
                (setq depth (1+ depth)))
               ((and (consp ev) (eq (car ev) 'start) (eq (cadr ev) tag))
                (setq depth (1- depth))
                (when (= depth 0)
                  (let* ((meta (nth 2 ev))
                         (new-meta
                          (if (and (consp meta) (keywordp (car meta)))
                              (plist-put (copy-sequence meta) :attrs
                                         (djot--attrs-merge (plist-get meta :attrs) attrs))
                            (djot--attrs-merge meta attrs))))
                    (setcar cursor (list 'start tag new-meta)))
                  (setq done t)))))
            (setq cursor (cdr cursor)))
          events))
       ;; Last event is `(str S)': wrap trailing non-whitespace token in `<span ...>'
       ((and (consp top) (eq (car top) 'str))
        (let* ((s (cadr top))
               (len (length s))
               (limit (if tail-length (- len tail-length) 0)))
          (if (and (> len limit) (not (aref djot--word-space-table (aref s (1- len)))))
              (let ((i (1- len))
                    (rest (cdr events)))
                (while (and (> i limit) (not (aref djot--word-space-table (aref s (1- i)))))
                  (setq i (1- i)))
                (when (> i 0)
                  (push (list 'str (substring s 0 i)) rest))
                (push (list 'start 'span attrs) rest)
                (push (list 'str (if (> i 0) (substring s i) s)) rest)
                (push '(end span) rest)
                rest)
            events)))
       (t events)))))

(defconst djot--inline-special-re
  "[\n\\$`<\\[{_*^~'\"]\\|\\.\\.\\.\\|--\\|!\\[\\|:[a-zA-Z0-9_+-]"
  "Regexp matching inline triggers while skipping isolated `.', `-', `:', `!' in C.")

(defconst djot--plain-end-re
  (concat djot--inline-special-re "\\|]")
  "Stop at any inline trigger or closing bracket.
A bare ] also ends delimiter lookahead, even outside a link.")

(defsubst djot--plain-close (str pos end marker)
  "Find MARKER at or after POS in STR before END with only plain text before it."
  (let ((hit (string-match-p djot--plain-end-re str pos)))
    (and hit (< hit end) (= (aref str hit) marker) hit)))

(defun djot--push-multiline-paragraph (lines ctx events)
  "Push paragraph LINES in document order onto reversed EVENTS using CTX.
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
      (djot--push-inlines (car rest) ctx (cons '(softbreak) events)))
     (t
      ;; Keep the boundary newline for a multiline comment that begins
      ;; here, so it is still treated as being inside the paragraph.
      (unless (eq rest lines) (push "" rest))
      (djot--push-inlines (mapconcat #'identity rest "\n") ctx events)))))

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

(defun djot--parse-inlines (str ctx &optional start end memo)
  "Return inline events for STR[START..END) using CTX and optional MEMO."
  (nreverse (djot--push-inlines str ctx nil start end memo)))

(defsubst djot--push-label (str ctx events start end memo plain)
  "Push the label STR[START..END) onto EVENTS using CTX and MEMO.
PLAIN means we found the closing bracket before any inline markup."
  (cond
   ((= start end) events)
   (plain (cons (list 'str (substring str start end)) events))
   (t (djot--push-inlines str ctx events start end memo))))

(defun djot--decode-destination (url)
  "Decode escapes and line endings in the literal destination URL.
Return nil if an unclosed verbatim span hides the closing parenthesis."
  (let ((end (length url)) (i 0) (start 0) parts hit)
    (while (and i (< i end) (setq hit (string-match-p "[\\`<{]" url i)))
      (setq i (1+ hit))
      (pcase (aref url hit)
        (?\\
         (when (< i end)
           (let ((ch (aref url i)))
             (when (or (djot--ascii-punct-p ch) (= ch ?\s)
                       ;; A backslash before a line break is also an escape.
                       ;; Preserve any intervening spaces or tabs.
                       (and (djot--ws-char-p ch)
                            (let ((j i))
                              (while (and (< j end) (djot--hspace-p (aref url j)))
                                (setq j (1+ j)))
                              (when (and (< j end) (= (aref url j) ?\r)) (setq j (1+ j)))
                              (and (< j end) (= (aref url j) ?\n)))))
               (push (substring url start hit) parts)
               (setq start i))
             (setq i (1+ i)))))
        (?`
         ;; Backslashes within verbatim spans are literal in destinations.
         (while (and (< i end) (= (aref url i) ?`)) (setq i (1+ i)))
         (let* ((width (- i hit)) (close (djot--find-matching-backticks url i width end)))
           (setq i (and close (+ close width)))))
        (?< (when (djot--match-autolink url hit end) (setq i (match-end 0))))
        (?\{ (let ((attrs (djot--parse-attrs-at url hit end)))
               (when attrs (setq i (cdr attrs)))))))
    (when i
      (when parts
        (push (substring url start) parts)
        (setq url (apply #'concat (nreverse parts))))
      (if (string-match-p "[\r\n]" url) (replace-regexp-in-string "[\r\n]" "" url) url))))

(defun djot--link-destination (str open end memo)
  "Read the destination at OPEN in STR before END using MEMO.
Return (URL . NEXT) or nil for an incomplete destination."
  (let* ((start (1+ open))
         (hit (string-match-p "[\\`()\r\n]" str start))
         (plain (and hit (< hit end) (= (aref str hit) ?\))))
         (close (if plain hit (djot--balanced-close str open end memo))))
    (when close
      (let ((url (substring str start close)))
        (unless plain (setq url (djot--decode-destination url)))
        (and url (cons url (1+ close)))))))

(defun djot--push-reference (str open close ref-close ctx events memo plain attrs)
  "Push a complete reference link or image from STR onto reversed EVENTS.
OPEN points to the link bracket or image exclamation mark.  CLOSE and
REF-CLOSE end the label and reference.  Resolve the key in CTX and use
MEMO and PLAIN when parsing the label.  ATTRS belong to this occurrence."
  (let* ((image (= (aref str open) ?!))
         (start (+ open (if image 2 1)))
         (implicit (= (+ close 2) ref-close))
         (text (and plain (substring str start close)))
         (children
          (unless plain
            (let ((djot--label-kind (or (and image 'image) djot--label-kind
                                        (and implicit 'reference))))
              (djot--push-inlines str ctx nil start close memo))))
         (key (djot--normalize-ref
               (cond ((not implicit) (substring str (+ close 2) ref-close))
                     (text text)
                     (t (djot--label-content children)))))
         (entry (and (not (string-empty-p key)) (gethash key (djot--ctx-links ctx))))
         (attrs (djot--attrs-merge (cdr entry) attrs))
         (meta (cond ((not image) (list :href (car entry) :attrs attrs))
                     (entry (list :src (car entry) :attrs attrs))
                     (t (list :src nil :reference key :attrs attrs)))))
    (push (list 'start (if image 'image 'link) meta) events)
    (cond (children (setq events (nconc children events)))
          ((and text (< start close)) (push (list 'str text) events)))
    (cons (if image '(end image) '(end link)) events)))

(defun djot--push-inner-run (str ctx events memo run end opener closer)
  "Emit nested pairs from RUN inside an outer pair ending at END.
Use OPENER and CLOSER for each level.  Parse the intervening slices of
STR with CTX and MEMO, accumulating reversed EVENTS."
  (let ((start (1+ (car run))) gaps)
    ;; Open from outside in, attaching attributes after each closer to
    ;; its own level.  Only the innermost text and the gaps need parsing.
    (dolist (close (cdr run))
      (let* ((after (1+ close))
             (res (djot--parse-consecutive-attrs str after end))
             (gap (or (cdr res) after)))
        (push (if (car res) (list 'start (cadr opener) (car res)) opener) events)
        (push (and (< gap end) (cons gap end)) gaps)
        (setq start (1+ start) end close)))
    (setq events (djot--push-inlines str ctx events start end memo))
    (dolist (gap gaps)
      (push closer events)
      (when gap
        (setq events (djot--push-inlines str ctx events (car gap) (cdr gap) memo t))))
    events))

(defsubst djot--quote-can-open-p (quote-char prev next)
  "Whether QUOTE-CHAR between PREV and NEXT can open a smart quote pair.
Either neighbor can be nil at a slice boundary."
  (and next (not (djot--ws-char-p next))
       (or (= quote-char ?\")
           (null prev)
           (djot--ws-char-p prev)
           (and (djot--ascii-punct-p prev)
                (not (memq prev '(?\] ?\) ?\})))))))

(defsubst djot--quote-frame (events single-open double-open braced)
  "Save the opener's EVENTS cell and the quote stacks active before it.
Restoring SINGLE-OPEN, DOUBLE-OPEN and BRACED when this opener closes
discards any crossing openers in constant time.  Only labels track
braced openers, so the usual frame has three cells."
  (if braced
      (list events single-open double-open braced)
    (list events single-open double-open)))

(defun djot--push-inlines (str ctx events &optional start end memo continuation)
  "Push inline events for STR[START..END) onto reversed EVENTS using CTX.
The caller has already pushed the opening tag, or supplied nil.
Recursive parses of the same string share MEMO for bracket matching.
CONTINUATION means the slice follows an already parsed nested pair."
  (let* ((full-len (length str))
         (beg (or start 0))
         (len (or end full-len)))
    (if (>= beg len)
        events
      (let ((first-hit (string-match-p djot--inline-special-re str beg)))
        (if (or (null first-hit) (>= first-hit len))
            (cons (list 'str (if (and (= beg 0) (= len full-len))
                                 str
                               (substring str beg len)))
                  events)
          (let ((i first-hit)
                (run-start (and (> first-hit beg) beg))
                (chunks nil)
                (single-open nil)
                (double-open nil)
                ;; (SINGLE . DOUBLE) opener stacks for braced quotes in labels.
                (label-braces nil)
                (memo (or memo (list nil)))
                (fail-comment nil)
                ;; Context-dependent misses stay local to this inline slice.
                (fail-braced nil))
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

                  ;; Backslash escapes, hardbreak (\ + spaces/tabs + \n, or bare \ at EOL), nbsp
                  (?\\
                   (let ((j (1+ i)))
                     (while (and (< j len) (djot--hspace-p (aref str j)))
                       (setq j (1+ j)))
                     (cond
                      ((or (and (< j len) (= (aref str j) ?\n))
                           (= (1+ i) len))
                       ;; Strip trailing spaces/tabs before backslash
                       (let ((hend i))
                         (while (and run-start (> hend run-start)
                                     (djot--hspace-p (aref str (1- hend))))
                           (setq hend (1- hend)))
                         (when (and run-start (< run-start hend))
                           (push (substring str run-start hend) chunks))
                         (when (or (null run-start) (= hend run-start))
                           (while (and chunks
                                       (let ((trimmed (djot--trim-right-hws (car chunks))))
                                         (if (string-empty-p trimmed)
                                             (progn (pop chunks) t)
                                           (setcar chunks trimmed)
                                           nil)))))
                         (setq run-start nil))
                       (djot--flush-text run-start i str full-len chunks events)
                       (push '(hardbreak) events)
                       (setq i (if (< j len) (1+ j) j)))
                      ((= (aref str (1+ i)) ?\s)
                       (djot--flush-text run-start i str full-len chunks events)
                       (push '(non-breaking-space) events)
                       (setq i (+ i 2)))
                      ((djot--ascii-punct-p (aref str (1+ i)))
                       (when (and run-start (< run-start i))
                         (push (substring str run-start i) chunks))
                       (setq run-start (1+ i)
                             i (+ i 2)))
                      (t
                       (unless run-start (setq run-start i))
                       (setq i (1+ i))))))

                  ;; Verbatim / Raw inline: `...` or `...`{=fmt} (unclosed runs to end of block)
                  (?`
                   (let ((vstart i))
                     (djot--flush-text run-start vstart str full-len chunks events)
                     (setq i (1+ i))
                     (while (and (< i len) (= (aref str i) ?`))
                       (setq i (1+ i)))
                     (let* ((cnt (- i vstart))
                            (close (djot--find-matching-backticks str i cnt len)))
                       (if (not close)
                           (let ((raw (djot--slice-verbatim str i len)))
                             (push '(start code nil) events)
                             (push (list 'str raw) events)
                             (push '(end code) events)
                             (setq i len))
                         (let* ((raw (djot--slice-verbatim str i close))
                                (end-pos (+ close cnt))
                                (fstart (+ end-pos 2))
                                (fend nil))
                           (when (and (< (+ end-pos 3) len)
                                      (= (aref str end-pos) ?\{)
                                      (= (aref str (1+ end-pos)) ?=))
                             (let ((k fstart))
                               (while (and (< k len) (djot--slug-keep-ascii-p (aref str k)))
                                 (setq k (1+ k)))
                               (when (and (> k fstart) (< k len) (= (aref str k) ?\}))
                                 (setq fend k))))
                           (if fend
                               (progn
                                 (push (list 'raw-inline (substring str fstart fend) raw) events)
                                 (setq i (1+ fend)))
                             (let* ((attr-res (djot--parse-consecutive-attrs str end-pos len))
                                    (attrs (car attr-res))
                                    (next-i (if attr-res (cdr attr-res) end-pos)))
                               (push (if attrs (list 'start 'code attrs) '(start code nil)) events)
                               (push (list 'str raw) events)
                               (push '(end code) events)
                               (setq i next-i))))))))

                  ;; Standard delimiters: _em_, *strong*, ^sup^, ~sub~
                  ((or ?_ ?* ?^ ?~)
                   (let* ((next (1+ i))
                          (after (and (< next len) (aref str next)))
                          (run (and (eq after c) (cons nil nil)))
                          (can-open (and after (not (djot--ws-char-p after)) (/= after ?\})))
                          (plain (and can-open (not run)
                                      (let ((hit (djot--plain-close str next len c)))
                                        (and hit (djot--can-close-delim-p str next hit len) hit))))
                          (close (or plain
                                     (and can-open
                                          (djot--find-simple-delim-close str next c len memo run)))))
                     (when (or (not close) (and run (> (car run) i)))
                       (unless run-start (setq run-start i))
                       (setq i (if run (car run) next)))
                     (when close
                       (djot--flush-text run-start i str full-len chunks events)
                       (let* ((end-pos (1+ close))
                              (attr-res (djot--parse-consecutive-attrs str end-pos len))
                              (attrs (car attr-res))
                              (opener (cond ((= c ?_) '(start emphasis nil))
                                            ((= c ?*) '(start strong nil))
                                            ((= c ?^) '(start superscript nil))
                                            (t '(start subscript nil))))
                              (closer (cond ((= c ?_) '(end emphasis))
                                            ((= c ?*) '(end strong))
                                            ((= c ?^) '(end superscript))
                                            (t '(end subscript)))))
                         ;; Attributes following a closing run belong to its outermost pair.
                         (push (if attrs (list 'start (cadr opener) attrs) opener) events)
                         (cond
                          (plain (push (list 'str (substring str next close)) events))
                          ((cdr run)
                           (setq events (djot--push-inner-run str ctx events memo run close opener closer)))
                          (t (setq events (djot--push-inlines str ctx events (1+ i) close memo))))
                         (push closer events)
                         (setq i (if attr-res (cdr attr-res) end-pos))))))

                  ;; Footnote, link or attributed span.  The caret in a
                  ;; footnote label has no effect on bracket balancing.
                  (?\[
                   (let* ((plain (djot--plain-close str (1+ i) len ?\]))
                          (close-b (or plain (djot--balanced-close str i len memo))))
                     (cond
                      ((and close-b (= (aref str (1+ i)) ?^))
                       (let ((label (djot--normalize-ref (substring str (+ i 2) close-b))))
                         (djot--flush-text run-start i str full-len chunks events)
                         (unless (eq djot--label-kind 'image)
                           (push (list 'footnote-ref label) events))
                         (setq i (1+ close-b))))
                      ((and close-b (< (1+ close-b) len)
                            (let* ((after (1+ close-b))
                                   (ac (aref str after)))
                              (cond
                               ;; Inline link [text](url)
                               ((= ac ?\()
                                (let ((dest (djot--link-destination str after len memo)))
                                  (when dest
                                    (djot--flush-text run-start i str full-len chunks events)
                                    (let* ((url (car dest))
                                           (end-pos (cdr dest))
                                           (attr-res (djot--parse-consecutive-attrs str end-pos len))
                                           (attrs (car attr-res))
                                           (next-i (if attr-res (cdr attr-res) end-pos)))
                                      (push (list 'start 'link (list :href url :attrs attrs)) events)
                                      (setq events (djot--push-label str ctx events (1+ i) close-b memo plain))
                                      (push '(end link) events)
                                      (setq i next-i))
                                    t)))
                               ;; Reference link [text][ref] or [text][]
                               ((= ac ?\[)
                                (let ((close-r (djot--balanced-close str after len memo)))
                                  (when close-r
                                    (djot--flush-text run-start i str full-len chunks events)
                                    (let* ((next (1+ close-r))
                                           (attrs (djot--parse-consecutive-attrs str next len)))
                                      (setq events (djot--push-reference str i close-b close-r ctx events
                                                                         memo plain (car attrs))
                                            i (or (cdr attrs) next)))
                                    t)))
                               ;; Span [text]{attrs}
                               ((= ac ?\{)
                                (let ((attr-res (djot--parse-consecutive-attrs str after len)))
                                  (when attr-res
                                    (djot--flush-text run-start i str full-len chunks events)
                                    (push (list 'start 'span (car attr-res)) events)
                                    (setq events (djot--push-label str ctx events (1+ i) close-b memo plain))
                                    (push '(end span) events)
                                    (setq i (cdr attr-res))
                                    t)))
                               (t nil)))))
                      (t
                       (unless run-start (setq run-start i))
                       (setq i (1+ i))))))

                  ;; Braced inline delimiters & inline comments & trailing attributes: {...}
                  (?\{
                   (cond
                    ;; Inline comment {% ... %} (reject unindented block-like `{%' at start of paragraph)
                    ((and (< (1+ i) len) (= (aref str (1+ i)) ?%))
                     (let ((close (unless (and fail-comment (>= (+ i 2) fail-comment))
                                    (let ((h (string-search "%}" str (+ i 2))))
                                      (if (and h (<= (+ h 2) len))
                                          h
                                        (setq fail-comment (+ i 2))
                                        nil)))))
                       (if (and close
                                (not (and (not continuation) (= i beg)
                                          (= (+ close 2) len)
                                          (let ((nl (string-search "\n" str (+ i 2))))
                                            (and nl (< nl close))))))
                           (progn
                             ;; Comment deletes itself from text flow, so flush active run before it
                             (when (and run-start (< run-start i))
                               (push (substring str run-start i) chunks))
                             (setq run-start nil
                                   i (+ close 2)))
                         (unless run-start (setq run-start i))
                         (setq i (1+ i)))))
                    ;; Braced delimiters: {_ _} {* *} {= =} {+ +} {- -} {^ ^} {~ ~}
                    ((and (< (1+ i) len)
                          (memq (aref str (1+ i)) '(?_ ?* ?= ?+ ?- ?^ ?~))
                          (let* ((dch (aref str (1+ i)))
                                 (close (unless (memq dch fail-braced)
                                          (or (djot--braced-close str (+ i 2) dch len memo)
                                              (progn (push dch fail-braced) nil)))))
                            (when close
                              (djot--flush-text run-start i str full-len chunks events)
                              (let* ((end-pos (+ close 2))
                                     (attr-res (djot--parse-consecutive-attrs str end-pos len))
                                     (attrs (car attr-res))
                                     (next-i (if attr-res (cdr attr-res) end-pos))
                                     (start-ev
                                      (if attrs
                                          (list 'start
                                                (pcase dch
                                                  (?_ 'emphasis) (?* 'strong) (?= 'mark)
                                                  (?+ 'insert) (?- 'delete) (?^ 'superscript)
                                                  (?~ 'subscript))
                                                attrs)
                                        (pcase dch
                                          (?_ '(start emphasis nil))
                                          (?* '(start strong nil))
                                          (?= '(start mark nil))
                                          (?+ '(start insert nil))
                                          (?- '(start delete nil))
                                          (?^ '(start superscript nil))
                                          (?~ '(start subscript nil)))))
                                     (end-ev (pcase dch
                                               (?_ '(end emphasis))
                                               (?* '(end strong))
                                               (?= '(end mark))
                                               (?+ '(end insert))
                                               (?- '(end delete))
                                               (?^ '(end superscript))
                                               (?~ '(end subscript)))))
                                (push start-ev events)
                                (setq events (djot--push-inlines str ctx events (+ i 2) close memo))
                                (push end-ev events)
                                (setq i next-i))
                              t))))
                    ;; Braced smart quote opener: {' or {"
                    ((and (< (1+ i) len)
                          (let ((q (aref str (1+ i)))) (or (= q ?\") (= q ?'))))
                     (djot--flush-text run-start i str full-len chunks events)
                     (push (if (= (aref str (1+ i)) ?\") '(left-double-quote) '(left-single-quote)) events)
                     (when djot--label-kind
                       (let ((opener (djot--quote-frame events single-open double-open label-braces)))
                         (setq label-braces (if (= (aref str (1+ i)) ?\")
                                               (cons (car label-braces) opener)
                                             (cons opener (cdr label-braces))))))
                     (setq i (+ i 2)))
                    ;; Inline attributes attached to preceding word/element
                    ((let ((attr-res (djot--parse-consecutive-attrs str i len)))
                       (when attr-res
                         ;; Escapes and comments can join several fragments
                         ;; in one str event.  Only the last can own attributes.
                         (let ((tail (and chunks (if (and run-start (< run-start i))
                                                     (- i run-start)
                                                   (length (car chunks))))))
                           (djot--flush-text run-start i str full-len chunks events)
                           (setq events (djot--attach-trailing-attrs events (car attr-res) tail)
                                 i (cdr attr-res)))
                         t)))
                    (t
                     (unless run-start (setq run-start i))
                     (setq i (1+ i)))))

                  ;; Smart quotes: ' "
                  ((or ?' ?\")
                   (djot--flush-text run-start i str full-len chunks events)
                   (if (and (< (1+ i) len) (= (aref str (1+ i)) ?\}))
                       ;; Braced closing smart quote: '} or "}
                       (progn
                         (push (if (= c ?\") '(right-double-quote) '(right-single-quote)) events)
                         (let ((match (if (= c ?\") (cdr label-braces) (car label-braces))))
                           (when (and match (not (eq (car match) (cdr events))))
                             (djot--mark-label-quote-pair (car match) events)
                             (setq single-open (cadr match) double-open (caddr match)
                                   label-braces (nth 3 match))))
                         (setq i (+ i 2)))
                     (let* ((prev (and (or continuation (> i beg)) (aref str (1- i))))
                            (next (and (< (1+ i) len) (aref str (1+ i))))
                            (can-close (and prev (not (djot--ws-char-p prev))))
                            (double-p (= c ?\"))
                            (top (if double-p double-open single-open))
                            ;; Adjacent quotes have no intervening content.
                            (match (and can-close top
                                        (if (eq (car top) events)
                                            (if double-p (caddr top) (cadr top))
                                          top))))
                       (if match
                           (progn
                             ;; A single quote starts as an apostrophe until paired.
                             (unless double-p
                               (setcar (car match) '(left-single-quote)))
                             (push (if double-p '(right-double-quote) '(right-single-quote)) events)
                             (when djot--label-kind (djot--mark-label-quote-pair (car match) events))
                             (setq single-open (cadr match)
                                   double-open (caddr match)
                                   label-braces (nth 3 match)))
                         (push (if double-p '(left-double-quote) '(right-single-quote)) events)
                         (when (djot--quote-can-open-p c prev next)
                           (let ((opener (djot--quote-frame events single-open double-open label-braces)))
                             (if double-p
                                 (setq double-open opener)
                               (setq single-open opener)))))
                       (setq i (1+ i)))))

                  ;; En/em dashes: -- / ---
                  (?-
                   (if (and (< (1+ i) len) (= (aref str (1+ i)) ?-))
                       (let ((dstart i))
                         (while (and (< i len) (= (aref str i) ?-))
                           (setq i (1+ i)))
                         ;; If `-' run is followed by `}', the final `-' belongs to `-}'
                         (let ((trailing-brace (and (< i len) (= (aref str i) ?\})))
                               (cnt (- i dstart)))
                           (when trailing-brace
                             (setq cnt (1- cnt) i (1- i)))
                           (if (< cnt 2)
                               (progn
                                 (unless run-start (setq run-start dstart))
                                 (setq i (1+ dstart)))
                             (djot--flush-text run-start dstart str full-len chunks events)
                             (cond
                              ((= cnt 2) (push '(en-dash) events))
                              ((= cnt 3) (push '(em-dash) events))
                              ((= (% cnt 3) 0)
                               (dotimes (_ (/ cnt 3)) (push '(em-dash) events)))
                              ((= (% cnt 2) 0)
                               (dotimes (_ (/ cnt 2)) (push '(en-dash) events)))
                              (t
                               (let ((ems (/ cnt 3))
                                     (rem (% cnt 3)))
                                 (when (= rem 1)
                                   (setq ems (1- ems) rem 4))
                                 (dotimes (_ ems) (push '(em-dash) events))
                                 (dotimes (_ (/ rem 2)) (push '(en-dash) events))))))))
                     (unless run-start (setq run-start i))
                     (setq i (1+ i))))

                  ;; Ellipses: ...
                  (?.
                   (if (and (< (+ i 2) len)
                            (= (aref str (1+ i)) ?.)
                            (= (aref str (+ i 2)) ?.))
                       (progn
                         (djot--flush-text run-start i str full-len chunks events)
                         (push '(ellipses) events)
                         (setq i (+ i 3)))
                     (unless run-start (setq run-start i))
                     (setq i (1+ i))))

                  ;; Symbol: :name:
                  (?:
                   (let ((k (1+ i)))
                     (while (and (< k len) (aref djot--symbol-char-table (aref str k)))
                       (setq k (1+ k)))
                     (if (and (> k (1+ i)) (< k len) (= (aref str k) ?:))
                         (progn
                           (djot--flush-text run-start i str full-len chunks events)
                           (push (list 'symbol (substring str (1+ i) k)) events)
                           (setq i (1+ k)))
                       (unless run-start (setq run-start i))
                       (setq i (1+ i)))))

                  ;; A complete reference suffix identifies an image even when
                  ;; its destination is missing.  On an incomplete suffix, leave
                  ;; the literal ! and let the bracket start its own construct.
                  (?!
                   (let* ((start (+ i 2))
                          (plain (and (<= start len) (djot--plain-close str start len ?\])))
                          (close (and (<= start len)
                                      (or plain (djot--balanced-close str (1+ i) len memo))))
                          (after (and close (1+ close)))
                          (suffix (and after (< after len) (/= (aref str start) ?^) (aref str after)))
                          dest ref-close)
                     (cond
                      ((and (eq suffix ?\() (setq dest (djot--link-destination str after len memo)))
                       (djot--flush-text run-start i str full-len chunks events)
                       (let* ((next (cdr dest))
                              (attrs (djot--parse-consecutive-attrs str next len))
                              (djot--label-kind 'image))
                         (push (list 'start 'image (list :src (car dest) :attrs (car attrs))) events)
                         (setq events (djot--push-label str ctx events start close memo plain))
                         (push '(end image) events)
                         (setq i (or (cdr attrs) next))))
                      ((and (eq suffix ?\[) (setq ref-close (djot--balanced-close str after len memo)))
                       (djot--flush-text run-start i str full-len chunks events)
                       (let* ((next (1+ ref-close))
                              (attrs (djot--parse-consecutive-attrs str next len)))
                         (setq events (djot--push-reference str i close ref-close ctx events
                                                            memo plain (car attrs))
                               i (or (cdr attrs) next))))
                      (t
                       (unless run-start (setq run-start i))
                       (setq i (1+ i))))))

                  ;; Math: $`...` or $$`...`
                  (?$
                   (let ((display (and (< (1+ i) len) (= (aref str (1+ i)) ?$)))
                         (tick-pos (if (and (< (1+ i) len) (= (aref str (1+ i)) ?$))
                                       (+ i 2)
                                     (1+ i))))
                     (if (and (< tick-pos len) (= (aref str tick-pos) ?`)
                              (let ((tstart tick-pos) (j tick-pos))
                                (while (and (< j len) (= (aref str j) ?`))
                                  (setq j (1+ j)))
                                (let* ((cnt (- j tstart))
                                       (close (djot--find-matching-backticks str j cnt len)))
                                  (when close
                                    (djot--flush-text run-start i str full-len chunks events)
                                    (let* ((raw (djot--slice-verbatim str j close))
                                           (end-pos (+ close cnt))
                                           (attr-res (djot--parse-consecutive-attrs str end-pos len))
                                           (attrs (car attr-res))
                                           (next-i (if attr-res (cdr attr-res) end-pos)))
                                      (push (if attrs
                                                (list 'start (if display 'display-math 'inline-math) attrs)
                                              (if display '(start display-math nil) '(start inline-math nil)))
                                            events)
                                      (push (list 'str raw) events)
                                      (push (if display '(end display-math) '(end inline-math)) events)
                                      (setq i next-i))
                                    t))))
                         nil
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
                         (push (list 'start 'link (list :href href :attrs nil)) events)
                         (push (list 'str target) events)
                         (push '(end link) events)
                         (setq i next-i))
                     (unless run-start (setq run-start i))
                     (setq i (1+ i))))

                  (_
                   (unless run-start (setq run-start i))
                   (setq i (1+ i)))))
              ;; Advance directly in C to the next inline trigger hit
              (when (< i len)
                (let ((nxt (string-match-p djot--inline-special-re str i)))
                  (if (and nxt (< nxt len))
                      (progn
                        (when (and (> nxt i) (null run-start))
                          (setq run-start i))
                        (setq i nxt))
                    (when (null run-start)
                      (setq run-start i))
                    (setq i len)))))
            (djot--flush-text run-start len str full-len chunks events)
            events))))))

;;;; Pull Parser API (Lazy Block-by-Block)

;;;###autoload
(defun djot-parser-create (str)
  "Create a lazy pull-style Djot parser over STR.
Blocks are parsed on demand as events are pulled via `djot-parser-next'."
  (let ((lines (djot--split-lines str)))
    (djot--make-parser lines (djot--prescan lines))))

(defun djot--next-footnote (parser state)
  "Return the next footnote batch for PARSER and its footnote STATE."
  (let ((queue (aref state 0)))
    (if (null queue)
        (progn
          (aset parser 6 'done)
          (list '(end footnote-section)))
      (let* ((label (car queue))
             (num (aref state 2))
             (ctx (aref parser 4))
             (body (gethash label (djot--ctx-footnotes ctx)))
             (events nil))
        (aset state 0 (cdr queue))
        (unless (cdr queue) (aset state 3 nil))
        (aset state 2 (1+ num))
        (when (= num 1)
          (push '(start footnote-section nil) events))
        (push (list 'start 'footnote-item (list :label label :num num)) events)
        (let ((before events))
          (when body
            (setq events (djot--push-blocks body ctx events)))
          (when (eq before events)
            (push '(start paragraph nil) events)
            (push '(end paragraph) events)))
        (push '(end footnote-item) events)
        (nreverse events)))))

(defun djot--parser-refill (parser &optional batch-lines)
  "Fill PARSER's empty event queue with one block or footnote item.
With BATCH-LINES, read complete blocks covering at least that many
source lines, or up to the end of the body."
  (while (and (null (aref parser 1))
              (not (eq (aref parser 6) 'done)))
    (cond
     ((eq (aref parser 6) 'blocks)
      (if (< (aref parser 3) (length (aref parser 2)))
          (djot--parse-block-batch parser (if batch-lines (+ (aref parser 3) batch-lines) 0))
        (djot--close-sections parser)
        (aset parser 6 'footnotes))
      (aset parser 1 (nreverse (aref parser 1))))
     ((aref parser 7)
      (aset parser 1 (djot--next-footnote parser (aref parser 7))))
     (t (aset parser 6 'done)))))

(defun djot--record-footnote-ref (parser label)
  "Record footnote reference LABEL in PARSER if not seen yet."
  (let* ((fn-state (or (aref parser 7)
                       (aset parser 7 (vector nil (make-hash-table :test #'equal :size 8)
                                              1 nil))))
         (seen (aref fn-state 1)))
    (unless (gethash label seen)
      (puthash label t seen)
      (let ((cell (list label))
            (tail (aref fn-state 3)))
        (if tail
            (setcdr tail cell)
          (aset fn-state 0 cell))
        (aset fn-state 3 cell)))))

(defun djot-parser-next (parser)
  "Consume the next event from PARSER, returning nil at end of stream.
Treat event payloads as read-only.  Common events share literal lists."
  (unless (aref parser 1)
    (let ((case-fold-search nil))
      (djot--parser-refill parser)))
  (let ((queue (aref parser 1)))
    (when queue
      (let ((ev (car queue)))
        (aset parser 1 (cdr queue))
        (when (and (consp ev) (eq (car ev) 'footnote-ref))
          (djot--record-footnote-ref parser (cadr ev)))
        ev))))

;;;###autoload
(defun djot-parse (str)
  "Parse Djot STR into a list of events in document order.
Container events have the forms (start KIND META) and (end KIND).
Text is (str TEXT).  Referenced footnotes follow the body."
  (let* ((case-fold-search nil)
         (parser (djot-parser-create str))
         (events (nreverse (djot--parse-blocks parser))))
    ;; Only references can add footnote batches.  Scan them in output
    ;; order, including references discovered inside earlier notes.
    (if (not (string-search "[^" str))
        events
      (let ((batches nil))
        (aset parser 6 'footnotes)
        (while events
          (push events batches)
          (dolist (ev events)
            (when (eq (car ev) 'footnote-ref)
              (djot--record-footnote-ref parser (cadr ev))))
          (aset parser 1 nil)
          (djot--parser-refill parser)
          (setq events (aref parser 1)))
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

(defun djot--insert-attrs (attrs)
  "Insert attribute alist ATTRS as HTML attributes into the current buffer."
  (while attrs
    (let ((kv (car attrs)))
      (insert " " (car kv) "=\"")
      (djot--insert-escaped-attr (cdr kv))
      (insert "\""))
    (setq attrs (cdr attrs))))

(defvar djot--html-work-buffer nil
  "Reusable hidden scratch buffer for `djot-events-to-html'.")

(defvar djot--html-work-buffer-busy nil
  "Non-nil while `djot--html-work-buffer' is actively rendering.")

(defmacro djot--with-html-buffer (&rest body)
  "Execute BODY in a clean output buffer, reusing `djot--html-work-buffer'."
  (declare (indent 0) (debug t))
  `(let ((inhibit-modification-hooks t))
     (if djot--html-work-buffer-busy
         (with-temp-buffer ,@body)
       (let ((buf (if (buffer-live-p djot--html-work-buffer)
                      djot--html-work-buffer
                    (setq djot--html-work-buffer
                          (generate-new-buffer " *djot-html-work*" t))))
             (djot--html-work-buffer-busy t))
         (with-current-buffer buf
           (erase-buffer)
           ,@body)))))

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
This amortizes parser setup across short blocks while streaming long documents.")

(defmacro djot--next-html-event (cursor parser)
  "Pop an event from CURSOR, drawing another batch from PARSER if present."
  `(if ,cursor
       (pop ,cursor)
     (when ,parser
       (djot--parser-refill ,parser djot--html-batch-lines)
       (let ((queue (aref ,parser 1)))
         (when queue
           (aset ,parser 1 nil)
           (setq ,cursor (cdr queue))
           (car queue))))))

(defun djot--html-note-reference (label numbers parser)
  "Format the reference to LABEL using the first-use order in NUMBERS.
When rendering a live PARSER, also enqueue the note for the footer."
  (when parser (djot--record-footnote-ref parser label))
  (let ((num (gethash label numbers)))
    (if num
        (format "<a href=\"#fn%d\" role=\"doc-noteref\"><sup>%d</sup></a>" num num)
      (setq num (1+ (hash-table-count numbers)))
      (puthash label num numbers)
      (format "<a id=\"fnref%d\" href=\"#fn%d\" role=\"doc-noteref\"><sup>%d</sup></a>"
              num num num))))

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
                       (let ((alt (cons "alt" (apply #'concat (nreverse pieces)))))
                         (if src (list alt (cons "src" src)) (list alt))))))
      (insert "<img")
      (djot--insert-attrs (djot--attrs-merge defaults (plist-get meta :attrs)))
      (insert ">")))
  cursor)

(defun djot--insert-html (events)
  "Insert HTML for EVENTS, a list or a pull parser, at point.
Restrict escaping and footnote edits to the newly inserted text."
  (save-restriction
    (narrow-to-region (point) (point))
    (let* ((inhibit-modification-hooks t)
           (case-fold-search nil)
           ;; Only openers that need data at close time push here.  Their
           ;; closers pop a heading level, list or cell tag, or footnote number.
           (close-stack nil)
           (tight-item-depth 0)
           (fn-nums nil)
           (parser (and (vectorp events) (> (length events) 0)
                        (eq (aref events 0) 'djot-parser) events))
           (cursor (if parser
                       (prog1 (aref events 1) (aset events 1 nil))
                     events))
           (ev nil))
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
          ('raw-inline
           (when (string= (cadr ev) "html")
             (insert (car (cddr ev)))))
          ('raw-block
           (when (string= (cadr ev) "html")
             (insert (car (cddr ev)))))
          ('thematic-break
           (djot--insert-open-tag "<hr>\n" "<hr" (cadr ev) ">\n"))
          ('footnote-ref
           (unless fn-nums (setq fn-nums (make-hash-table :test #'equal :size 8)))
           (insert (djot--html-note-reference (cadr ev) fn-nums parser)))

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
               ('link
                (let ((href (plist-get meta :href))
                      (attrs (plist-get meta :attrs)))
                  (if attrs
                      (let ((full (if href
                                      (djot--attrs-merge (list (cons "href" href)) attrs)
                                    attrs)))
                        (djot--insert-open-tag "<a>" "<a" full))
                    (if (not href)
                        (insert "<a>")
                      (insert "<a href=\"")
                      (djot--insert-escaped-attr href)
                      (insert "\">")))))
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
                (djot--insert-open-tag "<blockquote>\n" "<blockquote" meta ">\n"))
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
               ('list
                (let ((kind (plist-get meta :kind))
                      (attrs (plist-get meta :attrs)))
                  (pcase kind
                    ('definition
                     (djot--insert-open-tag "<dl>\n" "<dl" attrs ">\n")
                     (push 'dl close-stack))
                    ('ordered
                     (let ((style (plist-get meta :style))
                           (start (plist-get meta :start))
                           (ol-attrs attrs))
                       (when (and start (/= start 1))
                         (setq ol-attrs (djot--attrs-merge ol-attrs (list (cons "start" (number-to-string start))))))
                       (when (eq style 'lower-alpha)
                         (setq ol-attrs (djot--attrs-merge ol-attrs '(("type" . "a")))))
                       (when (eq style 'upper-alpha)
                         (setq ol-attrs (djot--attrs-merge ol-attrs '(("type" . "A")))))
                       (when (eq style 'lower-roman)
                         (setq ol-attrs (djot--attrs-merge ol-attrs '(("type" . "i")))))
                       (when (eq style 'upper-roman)
                         (setq ol-attrs (djot--attrs-merge ol-attrs '(("type" . "I")))))
                       (djot--insert-open-tag "<ol>\n" "<ol" ol-attrs ">\n")
                       (push 'ol close-stack)))
                    ('task
                     (if attrs
                         (let ((ul-attrs (djot--attrs-merge (list (cons "class" "task-list")) attrs)))
                           (insert "<ul")
                           (djot--insert-attrs ul-attrs)
                           (insert ">\n"))
                       (insert "<ul class=\"task-list\">\n"))
                     (push 'ul close-stack))
                    (_
                     (djot--insert-open-tag "<ul>\n" "<ul" attrs ">\n")
                     (push 'ul close-stack)))))
               ('list-item
                (let ((task (plist-get meta :task))
                      (tight (plist-get meta :tight)))
                  (when tight (setq tight-item-depth (1+ tight-item-depth)))
                  (insert (pcase task
                            ('checked "<li>\n<input disabled=\"\" type=\"checkbox\" checked=\"\"/>\n")
                            ('unchecked "<li>\n<input disabled=\"\" type=\"checkbox\"/>\n")
                            (_ "<li>\n")))))
               ('term (insert "<dt>"))
               ('definition (insert "<dd>\n"))
               ('table
                (djot--insert-open-tag "<table>\n" "<table" meta ">\n"))
               ('caption (insert "<caption>"))
               ('table-row (insert "<tr>\n"))
               ('table-cell
                (let ((head (plist-get meta :head))
                      (align (plist-get meta :align)))
                  (push (if head 'th 'td) close-stack)
                  (insert (if head
                              (pcase align
                                ('left "<th style=\"text-align: left;\">")
                                ('center "<th style=\"text-align: center;\">")
                                ('right "<th style=\"text-align: right;\">")
                                (_ "<th>"))
                            (pcase align
                              ('left "<td style=\"text-align: left;\">")
                              ('center "<td style=\"text-align: center;\">")
                              ('right "<td style=\"text-align: right;\">")
                              (_ "<td>"))))))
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
                    (let ((a (djot--attrs-merge (list (cons "class" "math inline")) meta)))
                      (insert "<span") (djot--insert-attrs a) (insert ">\\("))
                  (insert "<span class=\"math inline\">\\(")))
               ('display-math
                (if meta
                    (let ((a (djot--attrs-merge (list (cons "class" "math display")) meta)))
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
             ('footnote-item
              (let* ((num (pop close-stack))
                     (backlink (format "<a href=\"#fnref%d\" role=\"doc-backlink\">\u21a9\ufe0e</a>" num)))
                (if (and (>= (- (point) (point-min)) 5)
                         (string= (buffer-substring (- (point) 5) (point)) "</p>\n"))
                    (progn
                      (delete-region (- (point) 5) (point))
                      (insert backlink "</p>\n</li>\n"))
                  (insert "<p>" backlink "</p>\n</li>\n"))))
             ('mark (insert "</mark>"))
             ('insert (insert "</ins>"))
             ('delete (insert "</del>"))
             ('superscript (insert "</sup>"))
             ('subscript (insert "</sub>"))
             ('inline-math (insert "\\)</span>"))
             ('display-math (insert "\\]</span>")))))))))

;;;###autoload
(defun djot-events-to-html (events)
  "Render Djot EVENTS (an event list or `djot-parser') into an HTML5 string."
  (djot--with-html-buffer
    (djot--insert-html events)
    (buffer-string)))

;;;###autoload
(defun djot-render-html (str)
  "Parse Djot STR and render it to HTML5."
  (djot-events-to-html (djot-parser-create str)))

;;;; Interactive Commands

(defun djot--replace-preview (events)
  "Replace the current preview with HTML from EVENTS as one undoable edit.
EVENTS is a list or a pull parser."
  (let ((inhibit-modification-hooks t))
    (atomic-change-group
      (erase-buffer)
      (let ((modified (buffer-modified-p)))
        ;; Escaping and footnote backlinks edit freshly inserted text.
        ;; Record only the resulting insertion, even on a nonlocal exit,
        ;; so the change group can roll back a partially rendered block.
        (unwind-protect
            (let ((buffer-undo-list t))
              (djot--insert-html events))
          (when (< (point-min) (point-max))
            ;; Erasing an empty, unmodified preview creates no undo entry.
            (unless modified
              (push (cons t (visited-file-modtime)) buffer-undo-list))
            (push (cons (point-min) (point-max)) buffer-undo-list)))))))

(defun djot--display-preview (events)
  "Render EVENTS, display the HTML preview and return its buffer."
  (let ((buf (get-buffer-create "*djot-html*")))
    (with-current-buffer buf
      ;; On failure keep the previous view as well as its contents.
      (save-excursion
        (save-restriction
          (widen)
          (djot--replace-preview events)))
      (widen)
      (goto-char (point-min))
      (when (fboundp 'html-mode) (html-mode)))
    (display-buffer buf)
    buf))

;;;###autoload
(defun djot-render-region (beg end)
  "Render Djot markup in region BEG..END to HTML in `*djot-html*'."
  (interactive "r")
  (djot--display-preview (djot-parser-create (buffer-substring-no-properties beg end))))

(declare-function djot-buffer-events "djot-incremental" ())

;;;###autoload
(defun djot-render-buffer ()
  "Render accessible Djot markup to HTML in `*djot-html*'.
Use cached events when `djot-incremental-mode' is active in a full buffer."
  (interactive)
  (if (and (bound-and-true-p djot-incremental-mode) (not (buffer-narrowed-p)))
      (djot--display-preview (djot-buffer-events))
    (djot-render-region (point-min) (point-max))))

;;;###autoload
(defun djot-render-file (input-file &optional output-file)
  "Render Djot INPUT-FILE to HTML and write to OUTPUT-FILE.
When OUTPUT-FILE is nil, default to INPUT-FILE with an `.html' extension."
  (interactive "fDjot file: ")
  (let* ((out (or output-file
                  (concat (file-name-sans-extension input-file) ".html")))
         (parser (djot-parser-create
                  (with-temp-buffer
                    (let ((coding-system-for-read 'utf-8))
                      (insert-file-contents input-file))
                    (buffer-string))))
         (coding-system-for-write 'utf-8-unix))
    (with-temp-file out
      (djot--insert-html parser))
    (when (called-interactively-p 'interactive)
      (message "Wrote %s" out))
    out))

(provide 'djot)
;;; djot.el ends here
