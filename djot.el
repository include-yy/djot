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
;; Quick start:
;;
;;   (require 'djot)
;;   (djot-render-html "# Hello *Djot*")
;;   (djot-parse "Hello _world_!")

;;; Code:

(require 'subr-x)

;;;; Utilities & HTML Escaping

(defsubst djot--hspace-p (ch)
  "Return non-nil if CH is horizontal ASCII whitespace (space or tab)."
  (or (= ch ?\s) (= ch ?\t)))

(defsubst djot--ws-char-p (ch)
  "Return non-nil if CH is ASCII whitespace."
  (or (= ch ?\s) (= ch ?\t) (= ch ?\n) (= ch ?\r)))

(defsubst djot--ascii-punct-p (ch)
  "Return non-nil if CH is ASCII punctuation."
  (and (>= ch 33) (<= ch 126)
       (not (and (>= ch ?a) (<= ch ?z)))
       (not (and (>= ch ?A) (<= ch ?Z)))
       (not (and (>= ch ?0) (<= ch ?9)))))

(defsubst djot--attr-ident-char-p (ch)
  "Return non-nil if CH is valid in a Djot attribute identifier or bare value."
  (or (and (>= ch ?a) (<= ch ?z))
      (and (>= ch ?A) (<= ch ?Z))
      (and (>= ch ?0) (<= ch ?9))
      (= ch ?-) (= ch ?_) (= ch ?:)))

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

(defsubst djot--insert-escaped-html (str)
  "Insert HTML-escaped STR at point (end of output buffer)."
  (let ((beg (point)))
    (insert str)
    (goto-char beg)
    (while (progn (skip-chars-forward "^&<>") (not (eobp)))
      (let ((c (char-after)))
        (delete-char 1)
        (insert (cond ((= c ?&) "&amp;")
                      ((= c ?<) "&lt;")
                      (t "&gt;")))))))

(defsubst djot--insert-escaped-attr (str)
  "Insert HTML-attribute-escaped STR at point (end of output buffer)."
  (let ((beg (point)))
    (insert str)
    (goto-char beg)
    (while (progn (skip-chars-forward "^&<>\"\n") (not (eobp)))
      (let ((c (char-after)))
        (delete-char 1)
        (insert (cond ((= c ?&) "&amp;")
                      ((= c ?<) "&lt;")
                      ((= c ?>) "&gt;")
                      ((= c ?\") "&quot;")
                      (t "&#10;")))))))

(defun djot--normalize-ref (str)
  "Normalize reference label STR (trim and collapse internal whitespace)."
  (let ((trimmed (djot--trim-ws str)))
    (if (string-match-p "[ \t\r\n][ \t\r\n]\\|[\t\r\n]" trimmed)
        (replace-regexp-in-string "[ \t\r\n]+" " " trimmed)
      trimmed)))

(defsubst djot--slug-keep-ascii-p (ch)
  "Return non-nil if ASCII CH is kept verbatim in a Djot heading slug."
  (or (and (>= ch ?a) (<= ch ?z))
      (and (>= ch ?A) (<= ch ?Z))
      (and (>= ch ?0) (<= ch ?9))
      (= ch ?_) (= ch ?-)))

(defun djot--slugify (text used-ids)
  "Generate a unique Djot heading ID from plain TEXT, recording in USED-IDS."
  (let* ((len (length text))
         (k 0)
         (clean-slug t)
         (simple-space t)
         (prev-space t)
         (non-ascii nil))
    (while (and (< k len) (not non-ascii))
      (let ((c (aref text k)))
        (cond
         ((>= c 128)
          (setq non-ascii t))
         ((djot--slug-keep-ascii-p c)
          (setq prev-space nil))
         ((= c ?\s)
          (setq clean-slug nil)
          (if (or prev-space (= (1+ k) len))
              (setq simple-space nil)
            (setq prev-space t)))
         (t
          (setq clean-slug nil
                simple-space nil))))
      (setq k (1+ k)))
    (let* ((collapsed
            (cond
             (non-ascii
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
             (clean-slug text)
             (simple-space (string-replace " " "-" text))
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
           (empty (= (length collapsed) 0))
           (base (if empty "s" collapsed))
           (n (if empty 2 1))
           (candidate (if empty "s-1" base)))
      (while (gethash candidate used-ids)
        (setq candidate (format "%s-%d" base n)
              n (1+ n)))
      (puthash candidate t used-ids)
      candidate)))

;;;; Attributes Parser

;; Attributes are represented as an alist of (KEY . VALUE) strings.
;; Multiple `class' values are space-concatenated; duplicate `id' or
;; other keys take the last value, preserving first-seen key order.

(defun djot--attrs-add (attrs key val)
  "Destructively add or merge (KEY . VAL) into fresh alist ATTRS."
  (let ((existing (assoc key attrs)))
    (cond
     ((and existing (string= key "class"))
      (unless (string-empty-p val)
        (setcdr existing
                (if (string-empty-p (cdr existing))
                    val
                  (concat (cdr existing) " " val))))
      attrs)
     (existing
      (setcdr existing val)
      attrs)
     (t
      (nconc attrs (list (cons key val)))))))

(defun djot--attrs-merge (a b)
  "Merge attribute alists A and B according to Djot rules."
  (cond
   ((null b) a)
   ((null a) b)
   (t
    (let ((result (mapcar (lambda (kv) (cons (car kv) (cdr kv))) a)))
      (dolist (kv b result)
        (setq result (djot--attrs-add result (car kv) (cdr kv))))))))

(defun djot--parse-attrs-at (str pos &optional lim)
  "Parse a Djot `{...}' attribute block in STR starting at POS (up to LIM).
Return (ATTRS . END-POS) on success, or nil if invalid."
  (let ((len (or lim (length str))))
    (when (and (< pos len) (= (aref str pos) ?\{))
      (let ((i (1+ pos))
            (attrs nil)
            (ok t)
            (done nil))
        (while (and ok (not done) (< i len))
          ;; Skip whitespace
          (while (and (< i len) (djot--ws-char-p (aref str i)))
            (setq i (1+ i)))
          (if (>= i len)
              (setq ok nil)
            (let ((ch (aref str i)))
              (cond
               ((= ch ?\})
                (setq i (1+ i) done t))
               ;; Comment inside attributes: % ... %
               ((= ch ?%)
                (setq i (1+ i))
                (while (and (< i len) (let ((c (aref str i))) (and (/= c ?%) (/= c ?\}))))
                  (setq i (1+ i)))
                (when (and (< i len) (= (aref str i) ?%))
                  (setq i (1+ i))))
               ;; ID: #ident
               ((= ch ?#)
                (setq i (1+ i))
                (let ((start i))
                  (while (and (< i len) (djot--attr-ident-char-p (aref str i)))
                    (setq i (1+ i)))
                  (if (= i start)
                      (setq ok nil)
                    (setq attrs (djot--attrs-add attrs "id" (substring str start i))))))
               ;; Class: .ident
               ((= ch ?.)
                (setq i (1+ i))
                (let ((start i))
                  (while (and (< i len) (djot--attr-ident-char-p (aref str i)))
                    (setq i (1+ i)))
                  (if (= i start)
                      (setq ok nil)
                    (setq attrs (djot--attrs-add attrs "class" (substring str start i))))))
               ;; Key=Value
               ((djot--attr-ident-char-p ch)
                (let ((kstart i))
                  (while (and (< i len) (djot--attr-ident-char-p (aref str i)))
                    (setq i (1+ i)))
                  (let ((key (substring str kstart i)))
                    (if (or (>= i len) (/= (aref str i) ?=))
                        (setq ok nil)
                      (setq i (1+ i))
                      (if (>= i len)
                          (setq ok nil)
                        (if (= (aref str i) ?\")
                            ;; Quoted value (fast-path when unescaped)
                            (let ((vstart (1+ i))
                                  (has-esc nil)
                                  (closed nil))
                              (setq i (1+ i))
                              (while (and (< i len) (not closed))
                                (let ((c (aref str i)))
                                  (cond
                                   ((= c ?\\)
                                    (setq has-esc t
                                          i (min len (+ i 2))))
                                   ((= c ?\")
                                    (setq closed t i (1+ i)))
                                   (t
                                    (setq i (1+ i))))))
                              (if (not closed)
                                  (setq ok nil)
                                (let ((val (if (not has-esc)
                                               (substring str vstart (1- i))
                                             (let ((j vstart)
                                                   (vend (1- i))
                                                   (buf nil))
                                               (while (< j vend)
                                                 (let ((c (aref str j)))
                                                   (if (and (= c ?\\) (< (1+ j) vend))
                                                       (let ((nxt (aref str (1+ j))))
                                                         (if (or (= nxt ?\n) (djot--ascii-punct-p nxt))
                                                             (progn
                                                               (unless (= nxt ?\n) (push nxt buf))
                                                               (setq j (+ j 2)))
                                                           (push c buf)
                                                           (setq j (1+ j))))
                                                     (push c buf)
                                                     (setq j (1+ j)))))
                                               (apply #'string (nreverse buf))))))
                                  (setq attrs (djot--attrs-add attrs key val)))))
                          ;; Bare value
                          (let ((vstart i))
                            (while (and (< i len) (djot--attr-ident-char-p (aref str i)))
                              (setq i (1+ i)))
                            (if (= i vstart)
                                (setq ok nil)
                              (setq attrs (djot--attrs-add attrs key (substring str vstart i)))))))))))
               (t (setq ok nil))))))
        (when (and ok done)
          (cons attrs i))))))

(defsubst djot--parse-consecutive-attrs (str pos &optional lim)
  "Parse one or more consecutive `{...}' attribute blocks starting at POS.
Return (ATTRS . END-POS) or nil."
  (let ((len (or lim (length str))))
    (when (and (< pos len) (= (aref str pos) ?\{))
      (let ((first (djot--parse-attrs-at str pos len)))
        (when first
          (let ((attrs (car first))
                (end (cdr first))
                (next nil))
            (while (and (< end len) (= (aref str end) ?\{)
                        (setq next (djot--parse-attrs-at str end len)))
              (setq attrs (djot--attrs-merge attrs (car next))
                    end (cdr next)))
            (cons attrs end)))))))

(defun djot--insert-attrs (attrs)
  "Insert attribute alist ATTRS as HTML attributes into the current buffer."
  (while attrs
    (let ((kv (car attrs)))
      (insert " " (car kv) "=\"")
      (djot--insert-escaped-attr (cdr kv))
      (insert "\""))
    (setq attrs (cdr attrs))))

;;;; Line & Block Helpers

(defun djot--split-lines (str)
  "Split STR into a vector of lines (normalizing CRLF to LF)."
  (let* ((normalized (if (string-search "\r\n" str)
                         (string-replace "\r\n" "\n" str)
                       str))
         (len (length normalized)))
    (if (= len 0)
        (vector "")
      ;; Count lines first so we fill the result vector directly without consing
      (let ((count 0)
            (pos 0)
            nl)
        (while (setq nl (string-search "\n" normalized pos))
          (setq count (1+ count)
                pos (1+ nl)))
        (when (< pos len)
          (setq count (1+ count)))
        (let ((vec (make-vector count ""))
              (idx 0))
          (setq pos 0)
          (while (setq nl (string-search "\n" normalized pos))
            (when (> nl pos)
              (aset vec idx (substring normalized pos nl)))
            (setq idx (1+ idx)
                  pos (1+ nl)))
          (when (< pos len)
            (aset vec idx (substring normalized pos len)))
          vec)))))

(defsubst djot--first-nonblank-char (line)
  "Return the first non-space/tab character in LINE, or nil if blank."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (and (< i len) (aref line i))))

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

(defun djot--blockquote-line-p (line)
  "Return non-nil if LINE starts a Djot block quote (`>' + space/tab/EOL)."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (and (< i len)
         (= (aref line i) ?>)
         (or (= (1+ i) len) (djot--hspace-p (aref line (1+ i)))))))

(defun djot--strip-blockquote-marker (line)
  "Match a Djot `>' prefix on LINE and return stripped content string, or nil."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (when (and (< i len) (= (aref line i) ?>))
      (let ((p (1+ i)))
        (cond
         ((= p len) "")
         ((= (aref line p) ?\s)
          (if (< (1+ p) len) (substring line (1+ p)) ""))
         (t
          (let ((k p))
            (while (and (< k len) (djot--hspace-p (aref line k)))
              (setq k (1+ k)))
            (when (= k len) ""))))))))

(defsubst djot--lower-roman-char-p (ch)
  "Return non-nil if CH is a lowercase Roman numeral character."
  (or (= ch ?i) (= ch ?v) (= ch ?x) (= ch ?l) (= ch ?c) (= ch ?d) (= ch ?m)))

(defsubst djot--upper-roman-char-p (ch)
  "Return non-nil if CH is an uppercase Roman numeral character."
  (or (= ch ?I) (= ch ?V) (= ch ?X) (= ch ?L) (= ch ?C) (= ch ?D) (= ch ?M)))

(defsubst djot--roman-char-val (ch)
  "Return integer value of Roman numeral character CH, or nil."
  (pcase ch
    ((or ?i ?I) 1)
    ((or ?v ?V) 5)
    ((or ?x ?X) 10)
    ((or ?l ?L) 50)
    ((or ?c ?C) 100)
    ((or ?d ?D) 500)
    ((or ?m ?M) 1000)))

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

(defun djot--list-marker-match (line &optional pred-only)
  "Match a Djot list item marker on LINE.
When PRED-ONLY is non-nil, return t on match without allocating a plist.
Otherwise return plist with :kind, :marker, :start, :style, :indent,
:first-text, :task."
  (let ((len (length line))
        (pos 0)
        (indent 0))
    (while (and (< pos len) (= (aref line pos) ?\s))
      (setq pos (1+ pos)))
    (setq indent pos)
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
                    (list :kind 'task
                          :marker marker
                          :task (if (= (aref line (+ pos 3)) ?\s) 'unchecked 'checked)
                          :indent indent
                          :first-text (if (< (+ pos 6) len)
                                          (substring line (+ pos 6))
                                        ""))
                  (list :kind 'bullet
                        :marker marker
                        :indent indent
                        :first-text (if (< (1+ p1) len)
                                        (substring line (1+ p1))
                                      "")))))))
         ;; Definition list: :
         ((= fc ?:)
          (when (or (= p1 len) (= (aref line p1) ?\s))
            (if pred-only
                t
              (list :kind 'definition
                    :marker ":"
                    :indent indent
                    :first-text (if (< (+ pos 2) len)
                                    (substring line (+ pos 2))
                                  "")))))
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
                          (list :kind 'ordered
                                :marker delim
                                :delim delim
                                :inner inner
                                :style style
                                :start start
                                :indent indent
                                :first-text (if (< (1+ mend) len)
                                                (substring line (1+ mend))
                                              ""))))))))))))))))

(defun djot--table-row-p (line)
  "Return non-nil if LINE looks like a Djot pipe table row."
  (let ((len (length line))
        (s 0))
    (while (and (< s len) (djot--hspace-p (aref line s)))
      (setq s (1+ s)))
    (when (and (< s len) (= (aref line s) ?|))
      (let ((e len))
        (while (and (> e s) (djot--hspace-p (aref line (1- e))))
          (setq e (1- e)))
        (and (>= (- e s) 2)
             (= (aref line (1- e)) ?|)
             ;; Final `|' must not be escaped by an odd number of backslashes
             (let ((k (- e 2)) (bs 0))
               (while (and (>= k s) (= (aref line k) ?\\))
                 (setq bs (1+ bs) k (1- k)))
               (= (% bs 2) 0))
             ;; Final `|' must not be inside a backtick span
             (let ((lim (1- e))
                   (i (1+ s))
                   (ok t)
                   hit)
               (while (and ok (< i lim)
                           (setq hit (string-match-p "[\\`]" line i))
                           (< hit lim))
                 (if (= (aref line hit) ?\\)
                     (setq i (+ hit 2))
                   (let ((j (1+ hit)))
                     (while (and (< j lim) (= (aref line j) ?`))
                       (setq j (1+ j)))
                     (let ((close (djot--find-matching-backticks line j (- j hit))))
                       (if (and close (< close lim))
                           (setq i (+ close (- j hit)))
                         ;; Unclosed backtick swallows the trailing `|'
                         (setq ok nil))))))
               ok))))))

(defun djot--table-separator-alignments (line)
  "Parse a Djot table separator LINE.
Return list of alignments (`default', `left', `center', `right') or nil."
  (let ((len (length line))
        (s 0))
    (while (and (< s len) (djot--hspace-p (aref line s)))
      (setq s (1+ s)))
    (when (and (< s len) (= (aref line s) ?|))
      (let ((e len))
        (while (and (> e s) (djot--hspace-p (aref line (1- e))))
          (setq e (1- e)))
        (when (and (>= (- e s) 3) (= (aref line (1- e)) ?|))
          (let ((i (1+ s))
                (lim (1- e))
                (aligns nil)
                (ok t))
            (while (and ok (< i lim))
              (let* ((bar (let ((h (string-search "|" line i)))
                            (if (and h (< h lim)) h lim)))
                     (cs i)
                     (ce bar))
                (if (<= ce cs)
                    (setq ok nil)
                  (let* ((lcol (= (aref line cs) ?:))
                         (rcol (= (aref line (1- ce)) ?:))
                         (ds (if lcol (1+ cs) cs))
                         (de (if rcol (1- ce) ce)))
                    (if (<= de ds)
                        (setq ok nil)
                      (let ((k ds))
                        (while (and (< k de) (= (aref line k) ?-))
                          (setq k (1+ k)))
                        (if (/= k de)
                            (setq ok nil)
                          (push (cond ((and lcol rcol) 'center)
                                      (lcol 'left)
                                      (rcol 'right)
                                      (t 'default))
                                aligns))))))
                (setq i (1+ bar))))
            (when (and ok aligns)
              (nreverse aligns))))))))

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

(defun djot--split-table-cells (line)
  "Split pipe table row LINE into cell strings (respecting `\\|' and backticks)."
  (let ((len (length line))
        (s 0))
    (while (and (< s len) (djot--hspace-p (aref line s)))
      (setq s (1+ s)))
    (let ((e len))
      (while (and (> e s) (djot--hspace-p (aref line (1- e))))
        (setq e (1- e)))
      (let ((i (1+ s))
            (lim (1- e))
            (seg (1+ s))
            (cells nil)
            (parts nil)
            hit)
        (while (< i lim)
          (setq hit (string-match-p "[\\`|]" line i))
          (if (or (null hit) (>= hit lim))
              (setq i lim)
            (let ((c (aref line hit)))
              (cond
               ((and (= c ?\\) (< (1+ hit) lim) (= (aref line (1+ hit)) ?|))
                (when (> hit seg)
                  (push (substring line seg hit) parts))
                (push "|" parts)
                (setq i (+ hit 2) seg i))
               ((= c ?\\)
                (setq i (1+ hit)))
               ((= c ?`)
                (let ((j (1+ hit)))
                  (while (and (< j lim) (= (aref line j) ?`))
                    (setq j (1+ j)))
                  (let* ((cnt (- j hit))
                         (close (djot--find-matching-backticks line j cnt)))
                    (setq i (if (and close (< close lim)) (+ close cnt) j)))))
               (t
                (push (if parts
                          (let ((joined (progn
                                          (when (> hit seg)
                                            (push (substring line seg hit) parts))
                                          (prog1 (apply #'concat (nreverse parts))
                                            (setq parts nil)))))
                            (djot--slice-table-cell joined 0 (length joined)))
                        (djot--slice-table-cell line seg hit))
                      cells)
                (setq i (1+ hit) seg i))))))
        (push (if parts
                  (let ((joined (progn
                                  (when (> lim seg)
                                    (push (substring line seg lim) parts))
                                  (apply #'concat (nreverse parts)))))
                    (djot--slice-table-cell joined 0 (length joined)))
                (djot--slice-table-cell line seg lim))
              cells)
        (nreverse cells)))))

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

(defun djot--footnote-def-match (line)
  "Match a Djot footnote definition `[^label]: ...' on LINE.
Return (LABEL . FIRST-LINE) or nil."
  (let ((len (length line))
        (i 0))
    (while (and (< i len) (djot--hspace-p (aref line i)))
      (setq i (1+ i)))
    (when (and (< (+ i 3) len)
               (= (aref line i) ?\[)
               (= (aref line (1+ i)) ?^))
      (let ((close (string-search "]" line (+ i 2))))
        (when (and close
                   (> close (+ i 2))
                   (< (1+ close) len)
                   (= (aref line (1+ close)) ?:))
          (let ((after (+ close 2)))
            (cond
             ((= after len)
              (cons (djot--normalize-ref (substring line (+ i 2) close)) ""))
             ((djot--hspace-p (aref line after))
              (let ((tstart (1+ after)))
                (while (and (< tstart len) (djot--hspace-p (aref line tstart)))
                  (setq tstart (1+ tstart)))
                (cons (djot--normalize-ref (substring line (+ i 2) close))
                      (if (< tstart len) (substring line tstart) "")))))))))))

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

;;;; Pre-pass: Reference Definitions, Footnotes, and Heading IDs

(defun djot--prescan (lines)
  "Pre-scan LINES for link defs, footnotes, and explicit/heading IDs.
Return plist (:links HASH :footnotes HASH :used-ids HASH :heading-ids HASH)."
  (let ((case-fold-search nil)
        (links (make-hash-table :test #'equal :size 16))
        (footnotes (make-hash-table :test #'equal :size 8))
        (used-ids (make-hash-table :test #'equal :size 16))
        (heading-ids (make-hash-table :test #'eql :size 16))
        (headings-found nil)
        (n (length lines))
        (i 0)
        (pending-attrs nil))
    (while (< i n)
      (let* ((line (aref lines i))
             (fc (djot--first-nonblank-char line)))
        (cond
         ;; Blank line clears pending attrs
         ((null fc)
          (setq pending-attrs nil i (1+ i)))
         ;; Skip fenced code blocks
         ((and (or (eq fc ?`) (eq fc ?~))
               (let ((fence (djot--code-fence-match line)))
                 (when fence
                   (let ((ch (nth 0 fence))
                         (cnt (nth 1 fence)))
                     (setq i (1+ i) pending-attrs nil)
                     (while (and (< i n)
                                 (not (djot--code-fence-close-p (aref lines i) ch cnt)))
                       (setq i (1+ i)))
                     (setq i (1+ i)))
                   t))))
         ;; Standalone block attribute line
         ((and (eq fc ?\{)
               (let ((res (djot--try-block-attrs lines i)))
                 (when res
                   (setq pending-attrs (djot--attrs-merge pending-attrs (car res))
                         i (cdr res))
                   (when-let* ((eid (cdr (assoc "id" pending-attrs))))
                     (puthash eid t used-ids))
                   t))))
         ;; Heading: collect for forward reference resolution & block-pass reuse
         ((and (eq fc ?#)
               (let ((hd (djot--heading-match line)))
                 (when hd
                   (let ((h-idx i)
                         (level (car hd))
                         (text-lines (list (cdr hd)))
                         (explicit-id (cdr (assoc "id" pending-attrs)))
                         (cont-text nil))
                     (setq i (1+ i) pending-attrs nil)
                     (while (and (< i n)
                                 (setq cont-text
                                       (djot--heading-continuation-text (aref lines i) level)))
                       (push cont-text text-lines)
                       (setq i (1+ i)))
                     (let* ((multi-p (and (cdr text-lines) t))
                            (cleaned (when multi-p
                                       (delq nil (mapcar (lambda (s) (unless (string-empty-p s) s))
                                                         (nreverse text-lines)))))
                            (joined (if multi-p
                                        (if (cdr cleaned)
                                            (mapconcat #'identity cleaned " ")
                                          (or (car cleaned) ""))
                                      (car text-lines)))
                            (full-text (if multi-p
                                           (if (cdr cleaned)
                                               (mapconcat #'identity cleaned "\n")
                                             (or (car cleaned) ""))
                                         joined))
                            (plain-heading (if (string-search "[^" joined)
                                               (replace-regexp-in-string "\\[\\^[^]]+\\]" "" joined)
                                             joined)))
                       (push (vector h-idx level i full-text plain-heading explicit-id multi-p)
                             headings-found)))
                   t))))
         ;; Link reference definition
         ((and (eq fc ?\[)
               (let ((ldef (djot--link-def-match line)))
                 (when ldef
                   (let ((label (car ldef))
                         (url (cdr ldef)))
                     (setq i (1+ i))
                     ;; Continuation lines (indented)
                     (while (and (< i n)
                                 (not (djot--blank-line-p (aref lines i)))
                                 (> (djot--leading-spaces (aref lines i)) 0))
                       (setq url (concat url (djot--trim-ws (aref lines i)))
                             i (1+ i)))
                     (unless (gethash label links)
                       (puthash label (cons url pending-attrs) links))
                     (setq pending-attrs nil))
                   t))))
         ;; Footnote definition
         ((and (eq fc ?\[)
               (let ((fdef (djot--footnote-def-match line)))
                 (when fdef
                   (let ((label (car fdef))
                         (body-lines (list (cdr fdef))))
                     (setq i (1+ i))
                     (while (and (< i n)
                                 (or (djot--blank-line-p (aref lines i))
                                     (>= (djot--leading-spaces (aref lines i)) 2)))
                       (if (djot--blank-line-p (aref lines i))
                           (let ((j (1+ i)))
                             (while (and (< j n) (djot--blank-line-p (aref lines j)))
                               (setq j (1+ j)))
                             (if (and (< j n) (>= (djot--leading-spaces (aref lines j)) 2))
                                 (progn (push "" body-lines) (setq i (1+ i)))
                               (setq i j)))
                         (push (djot--strip-indent (aref lines i) 2) body-lines)
                         (setq i (1+ i))))
                     ;; Register nested footnote defs only if `[` starts any line in body
                     (let ((body-vec (vconcat (nreverse body-lines)))
                           (has-bracket nil))
                       (dotimes (bi (length body-vec))
                         (when (eq (djot--first-nonblank-char (aref body-vec bi)) ?\[)
                           (setq has-bracket t)))
                       (when has-bracket
                         (let ((sub-ctx (djot--prescan body-vec)))
                           (maphash (lambda (k v)
                                      (unless (gethash k footnotes)
                                        (puthash k v footnotes)))
                                    (plist-get sub-ctx :footnotes))))
                       (puthash label body-vec footnotes))
                     (setq pending-attrs nil))
                   t))))
         (t
          (setq pending-attrs nil i (1+ i))))))
    ;; Assign deduplicated IDs to headings and register implicit link targets
    (dolist (hf (nreverse headings-found))
      (let* ((h-idx (aref hf 0))
             (raw-text (aref hf 4))
             (explicit-id (aref hf 5))
             (sec-id (or explicit-id (djot--slugify raw-text used-ids)))
             (norm (djot--normalize-ref raw-text)))
        (aset hf 4 sec-id)
        (puthash h-idx hf heading-ids)
        (unless (or (string-empty-p norm) (gethash norm links))
          (puthash norm (cons (concat "#" sec-id) nil) links))))
    (list :links links :footnotes footnotes :used-ids used-ids :heading-ids heading-ids)))

(defun djot--try-block-attrs (lines idx)
  "Try to parse block attribute lines starting at IDX in LINES.
Continuation lines must be indented.  Return (ATTRS . NEXT-IDX) or nil."
  (let ((line (aref lines idx)))
    (when (eq (djot--first-nonblank-char line) ?\{)
      (let ((n (length lines))
            (acc (djot--trim-ws line))
            (j (1+ idx))
            (res nil))
        (setq res (djot--parse-consecutive-attrs acc 0))
        (while (and (not res) (< j n)
                    (not (djot--blank-line-p (aref lines j)))
                    (> (djot--leading-spaces (aref lines j)) 0))
          (setq acc (concat acc "\n" (aref lines j))
                j (1+ j)
                res (djot--parse-consecutive-attrs acc 0)))
        (when (and res (= (cdr res) (length acc)))
          (cons (car res) j))))))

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
        (unless (djot--blockquote-line-p line)
          (djot--trim-ws line)))
       (t
        (djot--trim-ws line))))))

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

(defun djot--parse-next-block (lines start-idx ctx section-stack in-container &optional out)
  "Parse the next single block from LINES starting at START-IDX.
When OUT (a 3-slot vector) is given, store [EVENTS NEXT-IDX NEW-SECTION-STACK]
in OUT and return it; otherwise return a fresh 3-element list."
  (let ((n (length lines))
        (i start-idx)
        (events nil)
        (pending-attrs nil)
        (done nil))
    (while (and (< i n) (not done))
      (let* ((line (aref lines i))
             (fc (djot--first-nonblank-char line)))
        (cond
         ;; Blank line
         ((null fc)
          (setq pending-attrs nil i (1+ i)))

         ;; Block attributes
         ((and (eq fc ?\{)
               (let ((res (djot--try-block-attrs lines i)))
                 (when res
                   (setq pending-attrs (djot--attrs-merge pending-attrs (car res))
                         i (cdr res))
                   t))))

         ;; Link reference definition (already collected in prescan; skip)
         ((and (eq fc ?\[) (djot--link-def-match line))
          (setq i (1+ i) pending-attrs nil)
          (while (and (< i n)
                      (not (djot--blank-line-p (aref lines i)))
                      (> (djot--leading-spaces (aref lines i)) 0))
            (setq i (1+ i))))

         ;; Footnote definition (already collected in prescan; skip)
         ((and (eq fc ?\[) (djot--footnote-def-match line))
          (setq i (1+ i) pending-attrs nil)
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
         ((and (or (eq fc ?-) (eq fc ?*)) (djot--thematic-break-p line))
          (push (if pending-attrs
                    (list 'thematic-break pending-attrs)
                  '(thematic-break nil))
                events)
          (setq pending-attrs nil i (1+ i) done t))

         ;; Heading (reuses prescanned top-level heading record when available)
         ((and (eq fc ?#)
               (let* ((pre (and (not in-container)
                                (gethash i (plist-get ctx :heading-ids))))
                      (hd (unless pre (djot--heading-match line))))
                 (when (or pre hd)
                   (let ((level nil)
                         (full-text nil)
                         (multi-p nil)
                         (prescanned-id nil)
                         (attrs pending-attrs))
                     (setq pending-attrs nil done t)
                     (if pre
                         (setq level (aref pre 1)
                               i (aref pre 2)
                               full-text (aref pre 3)
                               prescanned-id (unless (and attrs (cdr (assoc "id" attrs)))
                                               (aref pre 4))
                               multi-p (aref pre 6))
                       (let ((text-lines (list (cdr hd)))
                             (cont-text nil))
                         (setq level (car hd)
                               i (1+ i))
                         (while (and (< i n)
                                     (setq cont-text
                                           (djot--heading-continuation-text (aref lines i) level)))
                           (push cont-text text-lines)
                           (setq i (1+ i)))
                         (setq multi-p (and (cdr text-lines) t)
                               full-text (if multi-p
                                             (mapconcat #'identity
                                                        (delq nil (mapcar (lambda (s) (unless (string-empty-p s) s))
                                                                          (nreverse text-lines)))
                                                        "\n")
                                           (car text-lines)))))
                     (let* ((inline-evs (djot--parse-inlines full-text ctx))
                            (plain-same-p (and (not multi-p)
                                               inline-evs
                                               (null (cdr inline-evs))
                                               (eq (caar inline-evs) 'str)))
                            (explicit-id (and attrs (cdr (assoc "id" attrs))))
                            (plain (unless (and prescanned-id plain-same-p)
                                     (djot--events-plain-text inline-evs)))
                            (sec-id (or explicit-id
                                        prescanned-id
                                        (djot--slugify plain (plist-get ctx :used-ids))))
                            (heading-attrs (if (and explicit-id (not in-container))
                                               (let (filtered)
                                                 (dolist (kv attrs)
                                                   (unless (string= (car kv) "id")
                                                     (push kv filtered)))
                                                 (nreverse filtered))
                                             (if in-container
                                                 (djot--attrs-merge (list (cons "id" sec-id)) attrs)
                                               attrs))))
                       ;; Register implicit heading reference if not already set in prescan
                       (unless (and prescanned-id plain-same-p)
                         (let ((links (plist-get ctx :links))
                               (norm (djot--normalize-ref plain)))
                           (unless (or (string-empty-p norm) (gethash norm links))
                             (puthash norm (cons (concat "#" sec-id) nil) links))))
                       (unless in-container
                         ;; Close deeper or equal sections
                         (while (and section-stack (>= (car section-stack) level))
                           (push '(end section) events)
                           (pop section-stack))
                         (push (list 'start 'section (list (cons "id" sec-id))) events)
                         (push level section-stack))
                       (push (if (and (null heading-attrs) (<= level 6))
                                 (aref djot--bare-heading-starts level)
                               (list 'start 'heading (list :level level :attrs heading-attrs)))
                             events)
                       (setq events (nconc (nreverse inline-evs) events))
                       (push '(end heading) events)))
                   t))))

         ;; Fenced code block / Raw block
         ((and (or (eq fc ?`) (eq fc ?~))
               (let ((fence (djot--code-fence-match line)))
                 (when fence
                   (let ((ch (nth 0 fence))
                         (cnt (nth 1 fence))
                         (info (nth 2 fence))
                         (indent (nth 3 fence))
                         (attrs pending-attrs)
                         (code-lines nil))
                     (setq i (1+ i) pending-attrs nil done t)
                     (while (and (< i n)
                                 (not (djot--code-fence-close-p (aref lines i) ch cnt)))
                       (push (djot--strip-indent (aref lines i) indent) code-lines)
                       (setq i (1+ i)))
                     (when (< i n) (setq i (1+ i)))
                     (let ((body (if code-lines
                                     (progn
                                       (push "" code-lines)
                                       (mapconcat #'identity (nreverse code-lines) "\n"))
                                   "")))
                       (if (string-prefix-p "=" info)
                           (push (list 'raw-block (substring info 1) body) events)
                         (push (if (and (null attrs) (string-empty-p info))
                                   '(start code-block (:lang "" :attrs nil))
                                 (list 'start 'code-block (list :lang info :attrs attrs)))
                               events)
                         (unless (string-empty-p body)
                           (push (list 'str body) events))
                         (push '(end code-block) events))))
                   t))))

         ;; Fenced div :::
         ((and (eq fc ?:)
               (let ((div (djot--div-fence-match line)))
                 (when div
                   (let ((cls (nth 1 div))
                         (attrs pending-attrs)
                         (inner-lines nil)
                         (div-stack (list (nth 0 div)))
                         (in-code nil))
                     (setq i (1+ i) pending-attrs nil done t)
                     (while (and (< i n) div-stack)
                       (let ((cur (aref lines i)))
                         (cond
                          (in-code
                           (push cur inner-lines)
                           (when (djot--code-fence-close-p cur (car in-code) (cdr in-code))
                             (setq in-code nil))
                           (setq i (1+ i)))
                          ((let ((cf (djot--code-fence-match cur)))
                             (when cf
                               (setq in-code (cons (nth 0 cf) (nth 1 cf)))
                               (push cur inner-lines)
                               (setq i (1+ i))
                               t)))
                          ((let ((sub (djot--div-fence-match cur)))
                             (when sub
                               (cond
                                ((and (string-empty-p (nth 1 sub))
                                      (>= (nth 0 sub) (car div-stack)))
                                 (pop div-stack)
                                 (when div-stack (push cur inner-lines))
                                 (setq i (1+ i))
                                 t)
                                ((not (string-empty-p (nth 1 sub)))
                                 (push (nth 0 sub) div-stack)
                                 (push cur inner-lines)
                                 (setq i (1+ i))
                                 t)))))
                          (t
                           (push cur inner-lines)
                           (setq i (1+ i))))))
                     (let ((merged (if (string-empty-p cls)
                                       attrs
                                     (djot--attrs-merge attrs (list (cons "class" cls))))))
                       (push (if merged (list 'start 'div merged) '(start div nil)) events)
                       (setq events (nconc (nreverse (djot--parse-blocks (vconcat (nreverse inner-lines)) ctx t)) events))
                       (push '(end div) events)))
                   t))))

         ;; Block quote > (must be followed by space/tab or EOL)
         ((and (eq fc ?>) (djot--blockquote-line-p line))
          (let ((attrs pending-attrs)
                (bq-lines nil)
                (cont t))
            (setq pending-attrs nil done t)
            (while (and cont (< i n))
              (let ((cur (aref lines i)))
                (cond
                 ((let ((stripped (djot--strip-blockquote-marker cur)))
                    (when stripped
                      (push stripped bq-lines)
                      (setq i (1+ i))
                      t)))
                 ((and bq-lines
                       (not (djot--blank-line-p (car bq-lines)))
                       (let ((cfc (djot--first-nonblank-char cur)))
                         (and cfc
                              (not (and (= cfc ?#) (djot--heading-match cur)))
                              (not (and (or (= cfc ?-) (= cfc ?*)) (djot--thematic-break-p cur)))
                              (not (and (or (= cfc ?`) (= cfc ?~)) (djot--code-fence-match cur)))
                              (not (and (= cfc ?:) (djot--div-fence-match cur)))
                              (not (and (= cfc ?|) (djot--table-row-p cur)))
                              (not (djot--list-marker-match cur t)))))
                  (push (djot--trim-left-hws cur) bq-lines)
                  (setq i (1+ i)))
                 (t (setq cont nil)))))
            (push (if attrs (list 'start 'blockquote attrs) '(start blockquote nil)) events)
            (setq events (nconc (nreverse (djot--parse-blocks (vconcat (nreverse bq-lines)) ctx t)) events))
            (push '(end blockquote) events)))

         ;; List (bullet, ordered, task, definition)
         ((let ((lm (djot--list-marker-match line)))
            (when lm
              (let ((res (djot--parse-list lines i lm pending-attrs ctx)))
                (setq events (nconc (nreverse (car res)) events)
                      i (cdr res) pending-attrs nil done t))
              t)))

         ;; Pipe table
         ((and (eq fc ?|) (djot--table-row-p line))
          (let ((res (djot--parse-table lines i pending-attrs ctx)))
            (setq events (nconc (nreverse (car res)) events)
                  i (cdr res) pending-attrs nil done t)))

         ;; Paragraph (in Djot, blank line terminates a paragraph)
         (t
          (let ((attrs pending-attrs)
                (para-lines (list (djot--trim-left-hws line))))
            (setq i (1+ i) pending-attrs nil done t)
            (while (and (< i n)
                        (let* ((cur (aref lines i))
                               (cfc (djot--first-nonblank-char cur)))
                          (and cfc
                               (not (and (= cfc ?\[)
                                         (or (djot--link-def-match cur)
                                             (djot--footnote-def-match cur)))))))
              (push (djot--trim-left-hws (aref lines i)) para-lines)
              (setq i (1+ i)))
            (when para-lines
              (let* ((last-l (car para-lines))
                     (llen (length last-l))
                     (e llen))
                (while (and (> e 0) (djot--hspace-p (aref last-l (1- e))))
                  (setq e (1- e)))
                (when (< e llen)
                  ;; Keep trailing `\ ' intact
                  (unless (and (> e 0) (= (aref last-l (1- e)) ?\\) (= (aref last-l e) ?\s))
                    (setcar para-lines (substring last-l 0 e))))))
            (let ((text (if (cdr para-lines)
                            (mapconcat #'identity (nreverse para-lines) "\n")
                          (car para-lines))))
              (push (if attrs (list 'start 'paragraph attrs) '(start paragraph nil)) events)
              (setq events (nconc (nreverse (djot--parse-inlines text ctx)) events))
              (push '(end paragraph) events)))))))
    (if out
        (progn
          (aset out 0 (nreverse events))
          (aset out 1 i)
          (aset out 2 section-stack)
          out)
      (list (nreverse events) i section-stack))))

(defun djot--parse-blocks (lines ctx &optional in-container)
  "Parse LINES vector into a list of Djot events using context CTX.
When IN-CONTAINER is non-nil, headings do not wrap in `<section>'."
  (let ((n (length lines))
        (i 0)
        (events nil)
        (section-stack nil)
        (step (vector nil 0 nil)))
    (while (< i n)
      (djot--parse-next-block lines i ctx section-stack in-container step)
      (setq events (nconc (nreverse (aref step 0)) events)
            i (aref step 1)
            section-stack (aref step 2)))
    (while section-stack
      (push '(end section) events)
      (pop section-stack))
    (nreverse events)))

(defun djot--disambiguate-roman-style (lines start-idx first-lm)
  "Disambiguate single-letter Roman vs alpha list marker (e.g. `i. a\\nj. b')."
  (let ((style (plist-get first-lm :style))
        (inner (plist-get first-lm :inner))
        (delim (plist-get first-lm :delim))
        (indent (plist-get first-lm :indent)))
    (if (and (memq style '(lower-roman upper-roman))
             (= (length inner) 1)
             (< (1+ start-idx) (length lines)))
        (let* ((nxt-lm (djot--list-marker-match (aref lines (1+ start-idx)))))
          (if (and nxt-lm
                   (eq (plist-get nxt-lm :kind) 'ordered)
                   (string= (plist-get nxt-lm :delim) delim)
                   (= (plist-get nxt-lm :indent) indent)
                   (eq (plist-get nxt-lm :style)
                       (if (eq style 'lower-roman) 'lower-alpha 'upper-alpha))
                   (= (length (plist-get nxt-lm :inner)) 1)
                   (= (aref (plist-get nxt-lm :inner) 0) (1+ (aref inner 0))))
              (let* ((new-style (if (eq style 'lower-roman) 'lower-alpha 'upper-alpha))
                     (new-start (if (eq new-style 'lower-alpha)
                                    (1+ (- (aref inner 0) ?a))
                                  (1+ (- (aref inner 0) ?A))))
                     (copy (copy-sequence first-lm)))
                (plist-put copy :style new-style)
                (plist-put copy :start new-start)
                copy)
            first-lm))
      first-lm)))

(defun djot--parse-list (lines start-idx first-lm attrs ctx)
  "Parse a Djot list starting at START-IDX in LINES.
Return (EVENTS . NEXT-IDX)."
  (let* ((first-lm (djot--disambiguate-roman-style lines start-idx first-lm))
         (n (length lines))
         (kind (plist-get first-lm :kind))
         (marker (plist-get first-lm :marker))
         (style (plist-get first-lm :style))
         (base-indent (plist-get first-lm :indent))
         (i start-idx)
         (items nil)
         (tight t)
         (saw-blank nil))
    (let ((prev-ended-with-sublist nil)
          (cur-lm first-lm))
      (while (and (< i n) cur-lm
                  (eq (plist-get cur-lm :kind) kind)
                  (= (plist-get cur-lm :indent) base-indent)
                  (string= (plist-get cur-lm :marker) marker)
                  (or (not (eq kind 'ordered))
                      (eq (plist-get cur-lm :style) style)
                      ;; Allow single-letter roman inside alpha list only when not separated by blank line
                      (and (not saw-blank)
                           (memq style '(lower-alpha upper-alpha))
                           (eq (plist-get cur-lm :style)
                               (if (eq style 'lower-alpha)
                                   'lower-roman 'upper-roman))
                           (= (length (plist-get cur-lm :inner)) 1))))
        (when (and saw-blank (not prev-ended-with-sublist)) (setq tight nil))
        (let ((item-lines (list (plist-get cur-lm :first-text)))
              (item-saw-internal-blank nil)
              (ended-with-sublist nil)
              (item-task (plist-get cur-lm :task))
              (next-lm nil)
              (next-lm-known nil))
          (setq i (1+ i) saw-blank nil)
          (let ((cont t))
            (while (and cont (< i n))
              (let* ((cur (aref lines i))
                     (cfc (djot--first-nonblank-char cur)))
                (cond
                 ((null cfc)
                  (let ((j (1+ i)))
                    (while (and (< j n) (djot--blank-line-p (aref lines j)))
                      (setq j (1+ j)))
                    (cond
                     ((and (< j n) (> (djot--leading-spaces (aref lines j)) base-indent))
                      (push "" item-lines)
                      ;; Only mark loose if the indented block is NOT a sublist
                      (if (djot--list-marker-match (aref lines j) t)
                          (setq ended-with-sublist t)
                        (setq item-saw-internal-blank t))
                      (setq i (1+ i)))
                     (t
                      (setq saw-blank t i j cont nil)))))
                 ((> (djot--leading-spaces cur) base-indent)
                  (push (djot--strip-indent cur (1+ base-indent))
                        item-lines)
                  (setq i (1+ i)))
                 ;; Lazy continuation if no blank line preceded and not a new block
                 ((and (not item-saw-internal-blank)
                       (not (and (= cfc ?#) (djot--heading-match cur)))
                       (not (and (or (= cfc ?-) (= cfc ?*)) (djot--thematic-break-p cur)))
                       (not (and (or (= cfc ?`) (= cfc ?~)) (djot--code-fence-match cur)))
                       (not (and (= cfc ?:) (djot--div-fence-match cur)))
                       (not (and (= cfc ?>) (djot--blockquote-line-p cur)))
                       (progn
                         (setq next-lm (djot--list-marker-match cur)
                               next-lm-known t)
                         (null next-lm)))
                  (setq next-lm-known nil)
                  (push (djot--trim-left-hws cur) item-lines)
                  (setq i (1+ i)))
                 (t (setq cont nil))))))
          (when item-saw-internal-blank (setq tight nil))
          (setq prev-ended-with-sublist ended-with-sublist)
          (push (cons item-task (vconcat (nreverse item-lines))) items)
          (setq cur-lm (if next-lm-known
                           next-lm
                         (and (< i n) (djot--list-marker-match (aref lines i))))))))
    (setq items (nreverse items))
    (let ((events nil)
          (list-start-ev
           (cond
            ((and (eq kind 'bullet) (null attrs))
             (if tight
                 '(start list (:kind bullet :tight t :style nil :start nil :attrs nil))
               '(start list (:kind bullet :tight nil :style nil :start nil :attrs nil))))
            (t
             (list 'start 'list (list :kind kind
                                      :tight tight
                                      :style (plist-get first-lm :style)
                                      :start (plist-get first-lm :start)
                                      :attrs attrs))))))
      (push list-start-ev events)
      (dolist (item items)
        (let ((item-task (car item))
              (item-lines (cdr item)))
          (if (eq kind 'definition)
              (let* ((raw-list (append item-lines nil))
                     (first-line (or (car raw-list) ""))
                     (term-lines nil)
                     (def-lines nil))
                (if (djot--code-fence-match first-line)
                    ;; `: ```' -> empty term, strip 1 extra space from continuation lines
                    (setq def-lines
                          (cons first-line
                                (mapcar (lambda (l) (djot--strip-indent l 1))
                                        (cdr raw-list))))
                  (while (and raw-list (not (djot--blank-line-p (car raw-list))))
                    (push (djot--trim-ws (pop raw-list)) term-lines))
                  (while (and raw-list (djot--blank-line-p (car raw-list)))
                    (pop raw-list))
                  (setq def-lines raw-list))
                (push '(start term nil) events)
                (setq events (nconc (nreverse (djot--parse-inlines
                                               (mapconcat #'identity (nreverse term-lines) "\n") ctx))
                                    events))
                (push '(end term) events)
                (push '(start definition nil) events)
                (setq events (nconc (nreverse (djot--parse-blocks (vconcat def-lines) ctx t)) events))
                (push '(end definition) events))
            (let ((item-evs (djot--parse-blocks item-lines ctx t)))
              (push (djot--list-item-start-event item-task tight) events)
              (setq events (nconc (nreverse item-evs) events))
              (push '(end list-item) events)))))
      (push '(end list) events)
      (cons (nreverse events) i))))

(defun djot--parse-table (lines start-idx attrs ctx)
  "Parse a Djot pipe table starting at START-IDX in LINES.
Return (EVENTS . NEXT-IDX)."
  (let ((n (length lines))
        (i start-idx)
        (rows nil)
        (caption nil))
    (while (and (< i n) (djot--table-row-p (aref lines i)))
      (let* ((cur (aref lines i))
             (sep (djot--table-separator-alignments cur)))
        (if sep
            (push (cons 'sep sep) rows)
          (push (cons 'row (djot--split-table-cells cur)) rows)))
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
    (let ((events nil)
          (aligns nil))
      (push (if attrs (list 'start 'table attrs) '(start table nil)) events)
      (when caption
        (push '(start caption nil) events)
        (setq events (nconc (nreverse (djot--parse-inlines caption ctx)) events))
        (push '(end caption) events))
      (while rows
        (let ((cur (car rows))
              (nxt (cadr rows)))
          (cond
           ((eq (car cur) 'sep)
            (setq aligns (cdr cur)
                  rows (cdr rows)))
           ((and nxt (eq (car nxt) 'sep))
            ;; Header row!
            (setq aligns (cdr nxt))
            (push '(start table-row (:head t)) events)
            (let ((al aligns))
              (dolist (cell (cdr cur))
                (push (djot--table-cell-start-event t (or (pop al) 'default)) events)
                (setq events (nconc (nreverse (djot--parse-inlines cell ctx)) events))
                (push '(end table-cell) events)))
            (push '(end table-row) events)
            (setq rows (cddr rows)))
           (t
            (push '(start table-row (:head nil)) events)
            (let ((al aligns))
              (dolist (cell (cdr cur))
                (push (djot--table-cell-start-event nil (or (pop al) 'default)) events)
                (setq events (nconc (nreverse (djot--parse-inlines cell ctx)) events))
                (push '(end table-cell) events)))
            (push '(end table-row) events)
            (setq rows (cdr rows))))))
      (push '(end table) events)
      (cons (nreverse events) i))))

;;;; Inline Parser

(defun djot--events-plain-text (events)
  "Extract plain text from EVENTS (used for heading IDs and image alt)."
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
      (let ((j (1+ hit)))
        (while (and (< j len) (= (aref str j) ?`))
          (setq j (1+ j)))
        (if (= (- j hit) count)
            (setq found hit)
          (setq i j))))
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

(defconst djot--balanced-bracket-re "[]\\`[]"
  "Fast-skip regexp for balanced bracket scanning.")

(defconst djot--balanced-paren-re "[\\`()]"
  "Fast-skip regexp for balanced parenthesis scanning.")

(defun djot--find-balanced (str pos open-ch close-ch &optional lim)
  "Find matching CLOSE-CH for OPEN-CH in STR starting at POS (up to LIM).
Respects backslash escapes and backtick spans.  Return index of CLOSE-CH or nil."
  (let ((len (or lim (length str)))
        (re (cond ((= open-ch ?\[) djot--balanced-bracket-re)
                  ((= open-ch ?\() djot--balanced-paren-re)
                  (t (format "[\\`%c%c]" open-ch close-ch))))
        (i pos)
        (depth 1)
        (found nil)
        hit)
    (while (and (< i len) (not found)
                (setq hit (string-match-p re str i))
                (< hit len))
      (let ((c (aref str hit)))
        (cond
         ((and (= c ?\\) (< (1+ hit) len))
          (setq i (+ hit 2)))
         ((= c ?`)
          (let ((j (1+ hit)))
            (while (and (< j len) (= (aref str j) ?`))
              (setq j (1+ j)))
            (let ((close (djot--find-matching-backticks str j (- j hit) len)))
              (setq i (if close (+ close (- j hit)) j)))))
         ((= c open-ch)
          (setq depth (1+ depth) i (1+ hit)))
         ((= c close-ch)
          (setq depth (1- depth))
          (if (= depth 0)
              (setq found hit)
            (setq i (1+ hit))))
         (t (setq i (1+ hit))))))
    found))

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

(defsubst djot--has-other-char-p (str start end ch)
  "Return non-nil if STR[START..END) contains any character other than CH."
  (let ((k start) (found nil))
    (while (and (< k end) (not found))
      (if (/= (aref str k) ch)
          (setq found t)
        (setq k (1+ k))))
    found))

(defsubst djot--autolink-start-p (str pos &optional lim)
  "Return non-nil if STR at POS (below LIM) may start an autolink scheme or email."
  (and (< pos (or lim (length str)))
       (let ((c (aref str pos)))
         (or (and (>= c ?a) (<= c ?z))
             (and (>= c ?A) (<= c ?Z))
             (and (>= c ?0) (<= c ?9))
             (= c ?.) (= c ?_) (= c ?%) (= c ?+) (= c ?-)))))

(defconst djot--delim-scan-res
  '((?_ . "[]\\`<{[_]")
    (?* . "[]\\`<{[*]")
    (?^ . "[]\\`<{[^]")
    (?~ . "[]\\`<{[~]"))
  "Pre-compiled fast-skip regexes for `djot--find-simple-delim-close'.")

(defun djot--find-simple-delim-close (str pos delim-ch &optional lim)
  "Find closing DELIM-CH in STR starting from POS (up to LIM).
Skips verbatim spans, autolinks, braced pairs, inline links, and attributes.
Respects nested same-delimiter openers and unbalanced brackets."
  (let ((len (or lim (length str)))
        (re (or (cdr (assq delim-ch djot--delim-scan-res))
                (format "[\\`<{[\\]%c]" delim-ch)))
        (i pos)
        (bracket-depth 0)
        (delim-depth 0)
        (found nil))
    (while (and (< i len) (not found))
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
             ((and (= c ?<)
                   (djot--autolink-start-p str (1+ i) len)
                   (string-match "<\\([a-zA-Z][a-zA-Z0-9+.-]*:[^ \t\n<>]+\\|[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]\\{2,\\}\\)>"
                                 str i)
                   (= (match-beginning 0) i)
                   (<= (match-end 0) len))
              (setq i (match-end 0)))
             ;; Skip braced delimiters `{_ ... _}'
             ((and (= c ?\{) (< (1+ i) len)
                   (memq (aref str (1+ i)) '(?_ ?* ?= ?+ ?- ?^ ?~))
                   (let ((close (djot--find-braced-delim-close str (+ i 2) (aref str (1+ i)) len)))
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
                         (let ((close-p (djot--find-balanced str (+ i 2) ?\( ?\) len)))
                           (when close-p
                             (setq i (1+ close-p))
                             t)))
                    nil
                  (setq i (1+ i)))))
             ((= c delim-ch)
              (let ((can-close (and (> i pos)
                                    (not (djot--ws-char-p (aref str (1- i))))
                                    (not (and (< (1+ i) len) (= (aref str (1+ i)) ?\})))))
                    (can-open (and (< (1+ i) len)
                                   (not (djot--ws-char-p (aref str (1+ i))))
                                   (not (= (aref str (1+ i)) ?\}))))
                    (in-leading-run (and (= (aref str (1- i)) delim-ch)
                                         (not (djot--has-other-char-p str pos i delim-ch)))))
                (cond
                 ;; Leading run of identical delimiters (e.g. `*****a*****` or `__em_ em_`)
                 ((and can-open in-leading-run)
                  (setq delim-depth (1+ delim-depth) i (1+ i)))
                 ;; Pure opener after whitespace (e.g. `*not strong *strong*`):
                 ;; at bracket-depth 0, a real inner opener (run followed by non-ws)
                 ;; either steals the closer or both fail, so abort without recursion.
                 ((and can-open (not can-close))
                  (let ((abort nil))
                    (if (= bracket-depth 0)
                        (let ((j (1+ i)))
                          (while (and (< j len) (= (aref str j) delim-ch))
                            (setq j (1+ j)))
                          (if (and (< j len)
                                   (not (djot--ws-char-p (aref str j)))
                                   (not (= (aref str j) ?\})))
                              (setq abort t)
                            (setq abort (djot--find-simple-delim-close str (1+ i) delim-ch len))))
                      (setq abort (djot--find-simple-delim-close str (1+ i) delim-ch len)))
                    (if abort
                        (setq i len)
                      (setq i (1+ i)))))
                 (can-close
                  (if (> delim-depth 0)
                      (setq delim-depth (1- delim-depth) i (1+ i))
                    ;; Reject all-same-delimiter content like `___`
                    (if (djot--has-other-char-p str pos i delim-ch)
                        (setq found i)
                      (setq i len))))
                 (t (setq i (1+ i))))))
             (t (setq i (1+ i))))))))
    found))

(defun djot--attach-trailing-attrs (events attrs)
  "Attach ATTRS to the last element in reversed EVENTS, or wrap preceding word."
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
               (len (length s)))
          (if (and (> len 0) (not (djot--ws-char-p (aref s (1- len)))))
              (let ((i (1- len))
                    (rest (cdr events)))
                (while (and (> i 0) (not (djot--ws-char-p (aref s (1- i)))))
                  (setq i (1- i)))
                (when (> i 0)
                  (push (list 'str (substring s 0 i)) rest))
                (push (list 'start 'span attrs) rest)
                (push (list 'str (if (> i 0) (substring s i) s)) rest)
                (push '(end span) rest)
                rest)
            events)))
       (t events)))))

(defconst djot--inline-special-re "[\n\\$`<!\\[{_*^~:.'\"-]"
  "Regexp matching any character that may start a Djot inline construct.")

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
  "Parse inline Djot markup in STR[START..END) using context CTX.
Return list of events."
  (let* ((full-len (length str))
         (beg (or start 0))
         (len (or end full-len)))
    (if (>= beg len)
        nil
      (let ((first-hit (string-match-p djot--inline-special-re str beg)))
        (if (or (null first-hit) (>= first-hit len))
            (list (list 'str (if (and (= beg 0) (= len full-len))
                                 str
                               (substring str beg len))))
          (let ((i first-hit)
                (run-start (and (> first-hit beg) beg))
                (events nil)
                (chunks nil)
                (has-quotes nil)
                (has-open-quote nil)
                ;; Lazy failure frontiers to keep unclosed delimiters O(n)
                (fail-bracket nil)
                (fail-comment nil)
                (fail-braced nil))
            (while (< i len)
              (let ((c (aref str i)))
                (cond
                 ;; Newline -> softbreak
                 ((= c ?\n)
                  (djot--flush-text run-start i str full-len chunks events)
                  (push '(softbreak) events)
                  (setq i (1+ i)))

                 ;; Backslash escapes, hardbreak (\ + spaces/tabs + \n, or bare \ at EOL), nbsp
                 ((= c ?\\)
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

                 ;; Math: $`...` or $$`...`
                 ((and (= c ?$)
                       (let ((display (and (< (1+ i) len) (= (aref str (1+ i)) ?$)))
                             (tick-pos (if (and (< (1+ i) len) (= (aref str (1+ i)) ?$))
                                           (+ i 2)
                                         (1+ i))))
                         (when (and (< tick-pos len) (= (aref str tick-pos) ?`))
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
                                 t)))))))

                 ;; Verbatim / Raw inline: `...` or `...`{=fmt} (unclosed runs to end of block)
                 ((= c ?`)
                  (let ((vstart i))
                    (djot--flush-text run-start vstart str full-len chunks events)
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
                              (while (and (< k len)
                                          (let ((fc (aref str k)))
                                            (or (and (>= fc ?a) (<= fc ?z))
                                                (and (>= fc ?A) (<= fc ?Z))
                                                (and (>= fc ?0) (<= fc ?9))
                                                (= fc ?_) (= fc ?-))))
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

                 ;; Autolink: <https://...> or <a@b.c>
                 ((and (= c ?<)
                       (djot--autolink-start-p str (1+ i) len)
                       (string-match "<\\([a-zA-Z][a-zA-Z0-9+.-]*:[^ \t\n<>]+\\|[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]\\{2,\\}\\)>"
                                     str i)
                       (= (match-beginning 0) i)
                       (<= (match-end 0) len))
                  (let* ((target (match-string 1 str))
                         (next-i (match-end 0))
                         (is-email (not (string-search ":" target)))
                         (href (if is-email (concat "mailto:" target) target)))
                    (djot--flush-text run-start i str full-len chunks events)
                    (push (list 'start 'link (list :href href :attrs nil)) events)
                    (push (list 'str target) events)
                    (push '(end link) events)
                    (setq i next-i)))

                 ;; Image: ![alt](url) or ![alt][ref]
                 ((and (= c ?!) (< (1+ i) len) (= (aref str (1+ i)) ?\[)
                       (not (and fail-bracket (>= (+ i 2) fail-bracket)))
                       (let ((close-b (djot--find-balanced str (+ i 2) ?\[ ?\] len)))
                         (unless close-b
                           (let ((rb (string-search "]" str (+ i 2))))
                             (unless (and rb (< rb len))
                               (setq fail-bracket (+ i 2)))))
                         (when close-b
                           (let ((after (1+ close-b))
                                 (url nil)
                                 (ref-attrs nil)
                                 (end-pos nil))
                             (cond
                              ((and (< after len) (= (aref str after) ?\())
                               (let ((close-p (djot--find-balanced str (1+ after) ?\( ?\) len)))
                                 (when close-p
                                   (let ((raw-u (substring str (1+ after) close-p)))
                                     (setq url (if (or (string-search "\n" raw-u)
                                                       (string-search "\r" raw-u))
                                                   (replace-regexp-in-string "[\r\n]" "" raw-u)
                                                 raw-u)
                                           end-pos (1+ close-p))))))
                              ((and (< after len) (= (aref str after) ?\[))
                               (let ((close-r (djot--find-balanced str (1+ after) ?\[ ?\] len)))
                                 (when close-r
                                   (let* ((rlab (if (= (1+ after) close-r)
                                                    (substring str (+ i 2) close-b)
                                                  (substring str (1+ after) close-r)))
                                          (key (djot--normalize-ref rlab))
                                          (entry (gethash key (plist-get ctx :links))))
                                     (when entry
                                       (setq url (car entry)
                                             ref-attrs (cdr entry)
                                             end-pos (1+ close-r))))))))
                             (when end-pos
                               (djot--flush-text run-start i str full-len chunks events)
                               (let* ((attr-res (djot--parse-consecutive-attrs str end-pos len))
                                      (attrs (djot--attrs-merge ref-attrs (car attr-res)))
                                      (next-i (if attr-res (cdr attr-res) end-pos))
                                      (alt-evs (djot--parse-inlines str ctx (+ i 2) close-b)))
                                 (push (list 'start 'image (list :src url :attrs attrs)) events)
                                 (setq events (nconc (nreverse alt-evs) events))
                                 (push '(end image) events)
                                 (setq i next-i))
                               t))))))

                 ;; Footnote ref: [^label]
                 ((and (= c ?\[) (< (1+ i) len) (= (aref str (1+ i)) ?^)
                       (not (and fail-bracket (>= (+ i 2) fail-bracket)))
                       (let ((close-b (djot--find-balanced str (+ i 2) ?\[ ?\] len)))
                         (unless close-b
                           (let ((rb (string-search "]" str (+ i 2))))
                             (unless (and rb (< rb len))
                               (setq fail-bracket (+ i 2)))))
                         (when close-b
                           (let ((label (djot--normalize-ref (substring str (+ i 2) close-b))))
                             (djot--flush-text run-start i str full-len chunks events)
                             (push (list 'footnote-ref label) events)
                             (setq i (1+ close-b))
                             t)))))

                 ;; Link [text](url) / [text][ref] OR Span [text]{attrs}
                 ((and (= c ?\[)
                       (not (and fail-bracket (>= (1+ i) fail-bracket)))
                       (let ((close-b (djot--find-balanced str (1+ i) ?\[ ?\] len)))
                         (unless close-b
                           (let ((rb (string-search "]" str (1+ i))))
                             (unless (and rb (< rb len))
                               (setq fail-bracket (1+ i)))))
                         (when close-b
                           (let ((after (1+ close-b)))
                             (when (< after len)
                               (let ((ac (aref str after)))
                                 (cond
                                  ;; Inline link [text](url)
                                  ((= ac ?\()
                                   (let ((close-p (djot--find-balanced str (1+ after) ?\( ?\) len)))
                                     (when close-p
                                       (djot--flush-text run-start i str full-len chunks events)
                                       (let* ((raw-u (substring str (1+ after) close-p))
                                              (no-nl (if (or (string-search "\n" raw-u)
                                                             (string-search "\r" raw-u))
                                                         (replace-regexp-in-string "[\r\n]" "" raw-u)
                                                       raw-u))
                                              (url (if (string-search "\\" no-nl)
                                                       (replace-regexp-in-string "\\\\\\([!-~]\\)" "\\1" no-nl)
                                                     no-nl))
                                              (end-pos (1+ close-p))
                                              (attr-res (djot--parse-consecutive-attrs str end-pos len))
                                              (attrs (car attr-res))
                                              (next-i (if attr-res (cdr attr-res) end-pos)))
                                         (push (list 'start 'link (list :href url :attrs attrs)) events)
                                         (setq events (nconc (nreverse (djot--parse-inlines str ctx (1+ i) close-b)) events))
                                         (push '(end link) events)
                                         (setq i next-i))
                                       t)))
                                  ;; Reference link [text][ref] or [text][]
                                  ((= ac ?\[)
                                   (let ((close-r (djot--find-balanced str (1+ after) ?\[ ?\] len)))
                                     (when close-r
                                       (djot--flush-text run-start i str full-len chunks events)
                                       (let* ((inner-evs (djot--parse-inlines str ctx (1+ i) close-b))
                                              (key (djot--normalize-ref
                                                    (if (= (1+ after) close-r)
                                                        (djot--events-plain-text inner-evs)
                                                      (substring str (1+ after) close-r))))
                                              (entry (gethash key (plist-get ctx :links)))
                                              (end-pos (1+ close-r))
                                              (attr-res (djot--parse-consecutive-attrs str end-pos len))
                                              (attrs (djot--attrs-merge (cdr entry) (car attr-res)))
                                              (next-i (if attr-res (cdr attr-res) end-pos)))
                                         (push (list 'start 'link (list :href (car entry) :attrs attrs)) events)
                                         (setq events (nconc (nreverse inner-evs) events))
                                         (push '(end link) events)
                                         (setq i next-i))
                                       t)))
                                  ;; Span [text]{attrs}
                                  ((= ac ?\{)
                                   (let ((attr-res (djot--parse-consecutive-attrs str after len)))
                                     (when attr-res
                                       (djot--flush-text run-start i str full-len chunks events)
                                       (push (list 'start 'span (car attr-res)) events)
                                       (setq events (nconc (nreverse (djot--parse-inlines str ctx (1+ i) close-b)) events))
                                       (push '(end span) events)
                                       (setq i (cdr attr-res))
                                       t)))
                                  (t nil)))))))))

                 ;; Braced inline delimiters & inline comments & trailing attributes: {...}
                 ((= c ?\{)
                  (cond
                   ;; Inline comment {% ... %} (reject unindented block-like `{%` at start of paragraph)
                   ((and (< (1+ i) len) (= (aref str (1+ i)) ?%))
                    (let ((close (unless (and fail-comment (>= (+ i 2) fail-comment))
                                   (let ((h (string-search "%}" str (+ i 2))))
                                     (if (and h (<= (+ h 2) len))
                                         h
                                       (setq fail-comment (+ i 2))
                                       nil)))))
                      (if (and close
                               (not (and (= i beg)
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
                                (fpos (cdr (assq dch fail-braced)))
                                (close (unless (and fpos (>= (+ i 2) fpos))
                                         (or (djot--find-braced-delim-close str (+ i 2) dch len)
                                             (progn (push (cons dch (+ i 2)) fail-braced) nil)))))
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
                               (setq events (nconc (nreverse (djot--parse-inlines str ctx (+ i 2) close)) events))
                               (push end-ev events)
                               (setq i next-i))
                             t))))
                   ;; Braced smart quote opener: {' or {"
                   ((and (< (1+ i) len)
                         (let ((q (aref str (1+ i)))) (or (= q ?\") (= q ?'))))
                    (djot--flush-text run-start i str full-len chunks events)
                    (push (if (= (aref str (1+ i)) ?\") '(left-double-quote) '(left-single-quote)) events)
                    (setq i (+ i 2)))
                   ;; Inline attributes attached to preceding word/element
                   ((let ((attr-res (djot--parse-consecutive-attrs str i len)))
                      (when attr-res
                        (djot--flush-text run-start i str full-len chunks events)
                        (setq events (djot--attach-trailing-attrs events (car attr-res))
                              i (cdr attr-res))
                        t)))
                   (t
                    (unless run-start (setq run-start i))
                    (let ((nxt (string-match-p djot--inline-special-re str (1+ i))))
                      (setq i (if (and nxt (< nxt len)) nxt len))))))

                 ;; Standard delimiters: _em_, *strong*, ^sup^, ~sub~
                 ((and (or (= c ?_) (= c ?*) (= c ?^) (= c ?~))
                       (< (1+ i) len)
                       (not (djot--ws-char-p (aref str (1+ i))))
                       (not (= (aref str (1+ i)) ?\}))
                       (let ((close (djot--find-simple-delim-close str (1+ i) c len)))
                         (when close
                           (djot--flush-text run-start i str full-len chunks events)
                           (let* ((end-pos (1+ close))
                                  (attr-res (djot--parse-consecutive-attrs str end-pos len))
                                  (attrs (car attr-res))
                                  (next-i (if attr-res (cdr attr-res) end-pos))
                                  (start-ev
                                   (if attrs
                                       (list 'start
                                             (cond ((= c ?_) 'emphasis)
                                                   ((= c ?*) 'strong)
                                                   ((= c ?^) 'superscript)
                                                   (t 'subscript))
                                             attrs)
                                     (cond ((= c ?_) '(start emphasis nil))
                                           ((= c ?*) '(start strong nil))
                                           ((= c ?^) '(start superscript nil))
                                           (t '(start subscript nil)))))
                                  (end-ev (cond ((= c ?_) '(end emphasis))
                                                ((= c ?*) '(end strong))
                                                ((= c ?^) '(end superscript))
                                                (t '(end subscript)))))
                             (push start-ev events)
                             (setq events (nconc (nreverse (djot--parse-inlines str ctx (1+ i) close)) events))
                             (push end-ev events)
                             (setq i next-i))
                           t))))

                 ;; Symbol: :name:
                 ((and (= c ?:)
                       (< (+ i 2) len)
                       (let ((k (1+ i)))
                         (while (and (< k len)
                                     (let ((sc (aref str k)))
                                       (or (and (>= sc ?a) (<= sc ?z))
                                           (and (>= sc ?A) (<= sc ?Z))
                                           (and (>= sc ?0) (<= sc ?9))
                                           (= sc ?_) (= sc ?+) (= sc ?-))))
                           (setq k (1+ k)))
                         (when (and (> k (1+ i)) (< k len) (= (aref str k) ?:))
                           (djot--flush-text run-start i str full-len chunks events)
                           (push (list 'symbol (substring str (1+ i) k)) events)
                           (setq i (1+ k))
                           t))))

                 ;; Smart punctuation: ... --- -- ' "
                 ((and (= c ?.)
                       (< (+ i 2) len)
                       (= (aref str (1+ i)) ?.)
                       (= (aref str (+ i 2)) ?.))
                  (djot--flush-text run-start i str full-len chunks events)
                  (push '(ellipses) events)
                  (setq i (+ i 3)))

                 ((and (= c ?-)
                       (< (1+ i) len)
                       (= (aref str (1+ i)) ?-))
                  (let ((dstart i))
                    (while (and (< i len) (= (aref str i) ?-))
                      (setq i (1+ i)))
                    ;; If `-' run is followed by `}', the final `-' belongs to `-}'
                    (let ((trailing-brace (and (< i len) (= (aref str i) ?\})))
                          (cnt (- i dstart)))
                      (when trailing-brace
                        (setq cnt (1- cnt) i (1- i)))
                      (if (< cnt 2)
                          (unless run-start (setq run-start dstart))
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
                            (dotimes (_ (/ rem 2)) (push '(en-dash) events)))))))))

                 ((or (= c ?') (= c ?\"))
                  (djot--flush-text run-start i str full-len chunks events)
                  (if (and (< (1+ i) len) (= (aref str (1+ i)) ?\}))
                      ;; Braced closing smart quote: '} or "}
                      (progn
                        (push (if (= c ?\") '(right-double-quote) '(right-single-quote)) events)
                        (setq i (+ i 2)))
                    (let* ((prev (and (> i beg) (aref str (1- i))))
                           (next (and (< (1+ i) len) (aref str (1+ i))))
                           (can-open (and next (not (djot--ws-char-p next))
                                          (or (= c ?\")
                                              (null prev)
                                              (djot--ws-char-p prev)
                                              (and (djot--ascii-punct-p prev)
                                                   (not (or (= prev ?\]) (= prev ?\)) (= prev ?\})))))))
                           (can-close (and prev (not (djot--ws-char-p prev)))))
                      (if (and (not can-open) (not has-open-quote))
                          (push (if (= c ?\") '(left-double-quote) '(right-single-quote)) events)
                        (when can-open (setq has-open-quote t))
                        (setq has-quotes t)
                        (push (list 'quote-raw c can-open can-close) events))
                      (setq i (1+ i)))))

                 (t
                  ;; Fast-skip plain text run in C via `string-match-p'
                  (unless run-start (setq run-start i))
                  (let ((nxt (string-match-p djot--inline-special-re str (1+ i))))
                    (setq i (if (and nxt (< nxt len)) nxt len)))))))
            (djot--flush-text run-start len str full-len chunks events)
            (let ((ordered (nreverse events)))
              (if has-quotes (djot--resolve-quotes ordered) ordered))))))))

(defun djot--resolve-quotes (events)
  "Resolve `(quote-raw CH CAN-OPEN CAN-CLOSE)' cells in EVENTS in place."
  (let ((cell events)
        (idx 0)
        (stack nil))
    (while cell
      (let ((ev (car cell)))
        (when (and (consp ev) (eq (car ev) 'quote-raw))
          (let ((ch (nth 1 ev))
                (can-open (nth 2 ev))
                (can-close (nth 3 ev))
                (match nil)
                (cur stack))
            ;; Try to match most recent open quote of same type with non-empty content between
            (when can-close
              (while (and cur (not match))
                (let ((entry (car cur)))
                  (if (and (= (nth 0 entry) ch)
                           (> (- idx (nth 1 entry)) 1))
                      (setq match cur)
                    (setq cur (cdr cur))))))
            (if match
                (let ((open-cell (nth 2 (car match))))
                  (setcar open-cell
                          (if (= ch ?\") '(left-double-quote) '(left-single-quote)))
                  (setcar cell
                          (if (= ch ?\") '(right-double-quote) '(right-single-quote)))
                  ;; Pop matched opener (and any unclosed inner quotes)
                  (setq stack (cdr match)))
              (when can-open
                (push (list ch idx cell) stack))))))
      (setq cell (cdr cell)
            idx (1+ idx)))
    ;; Resolve any remaining unmatched quotes: " -> left, ' -> right (apostrophe)
    (setq cell events)
    (while cell
      (let ((ev (car cell)))
        (when (and (consp ev) (eq (car ev) 'quote-raw))
          (setcar cell
                  (if (= (nth 1 ev) ?\") '(left-double-quote) '(right-single-quote)))))
      (setq cell (cdr cell)))
    events))

;;;; Pull Parser API (Lazy Block-by-Block)

;; Parser state vector:
;;   [0] tag 'djot-parser
;;   [1] queue of ready events
;;   [2] lines vector
;;   [3] current line index
;;   [4] prescan ctx plist
;;   [5] open heading section-stack
;;   [6] phase: 'blocks | 'footnotes | 'done
;;   [7] fn-state vector: [fn-queue fn-seen fn-num section-started-p step-buf]

;;;###autoload
(defun djot-parser-create (str)
  "Create a lazy pull-style Djot parser over STR.
Blocks are parsed on demand as events are pulled via `djot-parser-next'."
  (let* ((lines (djot--split-lines str))
         (ctx (djot--prescan lines))
         (fn-state (vector nil (make-hash-table :test #'equal :size 8) 1 nil
                           (vector nil 0 nil))))
    (vector 'djot-parser nil lines 0 ctx nil 'blocks fn-state)))

(defun djot--parser-refill (parser)
  "Lazily parse the next block or footnote item into PARSER's event queue."
  (let ((case-fold-search nil))
    (while (and (null (aref parser 1))
                (not (eq (aref parser 6) 'done)))
      (pcase (aref parser 6)
        ('blocks
         (let ((lines (aref parser 2))
               (idx (aref parser 3)))
           (if (< idx (length lines))
               (let ((step (djot--parse-next-block
                            lines idx (aref parser 4) (aref parser 5) nil
                            (aref (aref parser 7) 4))))
                 (aset parser 1 (aref step 0))
                 (aset parser 3 (aref step 1))
                 (aset parser 5 (aref step 2)))
             ;; End of blocks: close any remaining open sections
             (let ((stack (aref parser 5))
                   (closers nil))
               (while stack
                 (push '(end section) closers)
                 (pop stack))
               (aset parser 5 nil)
               (aset parser 1 (nreverse closers))
               (aset parser 6 'footnotes)))))
        ('footnotes
         (let* ((fn-state (aref parser 7))
                (fn-queue (aref fn-state 0))
                (started (aref fn-state 3)))
           (cond
            (fn-queue
             (let* ((label (car fn-queue))
                    (num (aref fn-state 2))
                    (ctx (aref parser 4))
                    (body-lines (gethash label (plist-get ctx :footnotes)))
                    (body-evs (and body-lines (djot--parse-blocks body-lines ctx)))
                    (chunk nil))
               (aset fn-state 0 (cdr fn-queue))
               (aset fn-state 2 (1+ num))
               (unless started
                 (aset fn-state 3 t)
                 (push '(start footnote-section nil) chunk))
               (push (list 'start 'footnote-item (list :label label :num num)) chunk)
               (if body-evs
                   (setq chunk (nconc (nreverse body-evs) chunk))
                 (push '(start paragraph nil) chunk)
                 (push '(end paragraph) chunk))
               (push '(end footnote-item) chunk)
               (aset parser 1 (nreverse chunk))))
            (started
             (aset fn-state 3 nil)
             (aset parser 1 '((end footnote-section)))
             (aset parser 6 'done))
            (t
             (aset parser 6 'done)))))))))

(defsubst djot--record-footnote-ref (parser label)
  "Record footnote reference LABEL in PARSER if not seen yet."
  (let* ((fn-state (aref parser 7))
         (seen (aref fn-state 1)))
    (unless (gethash label seen)
      (puthash label t seen)
      (aset fn-state 0 (nconc (aref fn-state 0) (list label))))))

(defun djot-parser-next (parser)
  "Pull the next event from PARSER lazily, or return nil at end of stream."
  (unless (aref parser 1)
    (djot--parser-refill parser))
  (let ((queue (aref parser 1)))
    (when queue
      (let ((ev (car queue)))
        (aset parser 1 (cdr queue))
        (when (and (consp ev) (eq (car ev) 'footnote-ref))
          (djot--record-footnote-ref parser (cadr ev)))
        ev))))

;;;###autoload
(defun djot-parse (str)
  "Parse Djot STR into a list of events using the pull parser."
  (let ((parser (djot-parser-create str))
        (acc nil)
        (cursor nil))
    (while (progn
             (unless cursor
               (djot--parser-refill parser)
               (setq cursor (aref parser 1))
               (aset parser 1 nil))
             cursor)
      (let ((ev (car cursor)))
        (setq cursor (cdr cursor))
        (when (eq (car ev) 'footnote-ref)
          (djot--record-footnote-ref parser (cadr ev)))
        (push ev acc)))
    (nreverse acc)))

;;;; HTML Renderer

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

(defmacro djot--emit-html (str in-image image-alt-buf)
  "Emit STR into current buffer, or push onto IMAGE-ALT-BUF when IN-IMAGE > 0."
  `(if (> ,in-image 0)
       (push ,str ,image-alt-buf)
     (insert ,str)))

(defmacro djot--insert-open-tag (bare-tag prefix attrs &optional suffix)
  "Insert BARE-TAG when ATTRS is nil, otherwise PREFIX + ATTRS + SUFFIX."
  `(if ,attrs
       (progn
         (insert ,prefix)
         (djot--insert-attrs ,attrs)
         (insert ,(or suffix ">")))
     (insert ,bare-tag)))

;;;###autoload
(defun djot-events-to-html (events)
  "Render Djot EVENTS (an event list or `djot-parser') into an HTML5 string."
  (djot--with-html-buffer
    (let* ((case-fold-search nil)
           (list-stack nil)
           (tight-item-depth 0)
           (in-image 0)
           (image-alt-buf nil)
           (image-meta nil)
           (fn-nums nil)
           (fn-counter 0)
           (is-parser (and (vectorp events)
                           (> (length events) 0)
                           (eq (aref events 0) 'djot-parser)))
           (cursor (if is-parser
                       (prog1 (aref events 1) (aset events 1 nil))
                     events))
           (ev nil))
      (while (setq ev (if cursor
                          (prog1 (car cursor) (setq cursor (cdr cursor)))
                        (when is-parser
                          (djot--parser-refill events)
                          (let ((q (aref events 1)))
                            (when q
                              (aset events 1 nil)
                              (setq cursor (cdr q))
                              (car q))))))
        (pcase (car ev)
          ('str
           (let ((s (cadr ev)))
             (if (> in-image 0)
                 (push s image-alt-buf)
               (djot--insert-escaped-html s))))
          ('softbreak
           (djot--emit-html "\n" in-image image-alt-buf))
          ('hardbreak
           (djot--emit-html (if (> in-image 0) " " "<br>\n") in-image image-alt-buf))
          ('non-breaking-space
           (djot--emit-html (if (> in-image 0) "\u00a0" "&nbsp;") in-image image-alt-buf))
          ('left-single-quote (djot--emit-html "\u2018" in-image image-alt-buf))
          ('right-single-quote (djot--emit-html "\u2019" in-image image-alt-buf))
          ('left-double-quote (djot--emit-html "\u201c" in-image image-alt-buf))
          ('right-double-quote (djot--emit-html "\u201d" in-image image-alt-buf))
          ('ellipses (djot--emit-html "\u2026" in-image image-alt-buf))
          ('en-dash (djot--emit-html "\u2013" in-image image-alt-buf))
          ('em-dash (djot--emit-html "\u2014" in-image image-alt-buf))
          ('symbol
           (let ((name (cadr ev)))
             (if (> in-image 0)
                 (push (concat ":" name ":") image-alt-buf)
               (insert ":")
               (djot--insert-escaped-html name)
               (insert ":"))))
          ('raw-inline
           (when (string= (cadr ev) "html")
             (djot--emit-html (nth 2 ev) in-image image-alt-buf)))
          ('raw-block
           (when (string= (cadr ev) "html")
             (insert (nth 2 ev))))
          ('thematic-break
           (djot--insert-open-tag "<hr>\n" "<hr" (cadr ev) ">\n"))
          ('footnote-ref
           (let ((label (cadr ev)))
             (when is-parser
               (djot--record-footnote-ref events label))
             (unless fn-nums
               (setq fn-nums (make-hash-table :test #'equal :size 8)))
             (let* ((existing (gethash label fn-nums))
                    (num (or existing
                             (progn
                               (setq fn-counter (1+ fn-counter))
                               (puthash label fn-counter fn-nums)
                               fn-counter))))
               (djot--emit-html
                (if existing
                    (format "<a href=\"#fn%d\" role=\"doc-noteref\"><sup>%d</sup></a>"
                            num num)
                  (format "<a id=\"fnref%d\" href=\"#fn%d\" role=\"doc-noteref\"><sup>%d</sup></a>"
                          num num num))
                in-image image-alt-buf))))

          ;; Container openers (compiled to O(1) Bswitch jump table)
          ('start
           (let ((meta (nth 2 ev)))
             (pcase (cadr ev)
               ('paragraph
                (unless (and (> tight-item-depth 0) (null meta))
                  (djot--insert-open-tag "<p>" "<p" meta)))
               ('emphasis (when (= in-image 0) (djot--insert-open-tag "<em>" "<em" meta)))
               ('strong   (when (= in-image 0) (djot--insert-open-tag "<strong>" "<strong" meta)))
               ('code     (when (= in-image 0) (djot--insert-open-tag "<code>" "<code" meta)))
               ('span     (when (= in-image 0) (djot--insert-open-tag "<span>" "<span" meta)))
               ('link
                (when (= in-image 0)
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
                        (insert "\">"))))))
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
                  (push lvl list-stack)))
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
                     (push 'dl list-stack))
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
                       (push 'ol list-stack)))
                    ('task
                     (if attrs
                         (let ((ul-attrs (djot--attrs-merge (list (cons "class" "task-list")) attrs)))
                           (insert "<ul")
                           (djot--insert-attrs ul-attrs)
                           (insert ">\n"))
                       (insert "<ul class=\"task-list\">\n"))
                     (push 'ul list-stack))
                    (_
                     (djot--insert-open-tag "<ul>\n" "<ul" attrs ">\n")
                     (push 'ul list-stack)))))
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
                  (push (if head 'th 'td) list-stack)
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
                  (push num list-stack)))
               ('mark        (when (= in-image 0) (djot--insert-open-tag "<mark>" "<mark" meta)))
               ('insert      (when (= in-image 0) (djot--insert-open-tag "<ins>" "<ins" meta)))
               ('delete      (when (= in-image 0) (djot--insert-open-tag "<del>" "<del" meta)))
               ('superscript (when (= in-image 0) (djot--insert-open-tag "<sup>" "<sup" meta)))
               ('subscript   (when (= in-image 0) (djot--insert-open-tag "<sub>" "<sub" meta)))
               ('inline-math
                (when (= in-image 0)
                  (if meta
                      (let ((a (djot--attrs-merge (list (cons "class" "math inline")) meta)))
                        (insert "<span") (djot--insert-attrs a) (insert ">\\("))
                    (insert "<span class=\"math inline\">\\("))))
               ('display-math
                (when (= in-image 0)
                  (if meta
                      (let ((a (djot--attrs-merge (list (cons "class" "math display")) meta)))
                        (insert "<span") (djot--insert-attrs a) (insert ">\\["))
                    (insert "<span class=\"math display\">\\["))))
               ('image
                (setq in-image (1+ in-image))
                (when (= in-image 1)
                  (setq image-meta meta image-alt-buf nil))))))

          ;; Container closers (compiled to O(1) Bswitch jump table)
          ('end
           (pcase (cadr ev)
             ('paragraph
              (insert (if (> tight-item-depth 0) "\n" "</p>\n")))
             ('emphasis (when (= in-image 0) (insert "</em>")))
             ('strong (when (= in-image 0) (insert "</strong>")))
             ('code (when (= in-image 0) (insert "</code>")))
             ('span (when (= in-image 0) (insert "</span>")))
             ('link (when (= in-image 0) (insert "</a>")))
             ('section (insert "</section>\n"))
             ('heading
              (let ((lvl (pop list-stack)))
                (insert (if (<= lvl 6)
                            (aref djot--heading-close-tags lvl)
                          (format "</h%d>\n" lvl)))))
             ('blockquote (insert "</blockquote>\n"))
             ('div (insert "</div>\n"))
             ('code-block (insert "</code></pre>\n"))
             ('list
              (insert (pcase (pop list-stack)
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
              (insert (if (eq (pop list-stack) 'th) "</th>\n" "</td>\n")))
             ('footnote-section (insert "</ol>\n</section>\n"))
             ('footnote-item
              (let* ((num (pop list-stack))
                     (backlink (format "<a href=\"#fnref%d\" role=\"doc-backlink\">\u21a9\ufe0e</a>" num)))
                (if (and (>= (point) 6)
                         (string= (buffer-substring (- (point) 5) (point)) "</p>\n"))
                    (progn
                      (delete-region (- (point) 5) (point))
                      (insert backlink "</p>\n</li>\n"))
                  (insert "<p>" backlink "</p>\n</li>\n"))))
             ('mark (when (= in-image 0) (insert "</mark>")))
             ('insert (when (= in-image 0) (insert "</ins>")))
             ('delete (when (= in-image 0) (insert "</del>")))
             ('superscript (when (= in-image 0) (insert "</sup>")))
             ('subscript (when (= in-image 0) (insert "</sub>")))
             ('inline-math (when (= in-image 0) (insert "\\)</span>")))
             ('display-math (when (= in-image 0) (insert "\\]</span>")))
             ('image
              (setq in-image (1- in-image))
              (when (= in-image 0)
                (let* ((alt (apply #'concat (nreverse image-alt-buf)))
                       (src (plist-get image-meta :src))
                       (attrs (plist-get image-meta :attrs))
                       (full (djot--attrs-merge
                              (list (cons "alt" alt) (cons "src" src))
                              attrs)))
                  (insert "<img") (djot--insert-attrs full) (insert ">"))))))))
      (buffer-string))))

;;;###autoload
(defun djot-render-html (str)
  "Parse Djot STR and render it to HTML5."
  (djot-events-to-html (djot-parser-create str)))

;;;; Interactive Commands

;;;###autoload
(defun djot-render-region (beg end)
  "Render Djot markup in region BEG..END to HTML in `*djot-html*'."
  (interactive "r")
  (let ((html (djot-render-html (buffer-substring-no-properties beg end)))
        (buf (get-buffer-create "*djot-html*")))
    (with-current-buffer buf
      (let ((inhibit-modification-hooks t))
        (erase-buffer)
        (insert html))
      (goto-char (point-min))
      (when (fboundp 'html-mode) (html-mode)))
    (display-buffer buf)
    buf))

;;;###autoload
(defun djot-render-buffer ()
  "Render the current buffer's Djot markup to HTML in `*djot-html*'."
  (interactive)
  (djot-render-region (point-min) (point-max)))

;;;###autoload
(defun djot-render-file (input-file &optional output-file)
  "Render Djot INPUT-FILE to HTML and write to OUTPUT-FILE.
When OUTPUT-FILE is nil, default to INPUT-FILE with an `.html' extension."
  (interactive "fDjot file: ")
  (let* ((out (or output-file
                  (concat (file-name-sans-extension input-file) ".html")))
         (src (with-temp-buffer
                (let ((coding-system-for-read 'utf-8))
                  (insert-file-contents input-file))
                (buffer-string)))
         (html (djot-render-html src)))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file out
        (insert html)))
    (when (called-interactively-p 'interactive)
      (message "Wrote %s" out))
    out))

(provide 'djot)
;;; djot.el ends here
