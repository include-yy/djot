;;; djot-mode-blocks.el --- Djot lists, tables, code -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Layer 2 block-level editing for `djot-mode': structure-aware
;; filling, list manipulation, smart indentation, pipe tables and
;; dedicated code block editing (`djot-src-edit-mode').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot-mode-base)
(require 'djot-mode-outline)

(defvar treesit-auto-install-grammar)

;;;; List indentation options

(defcustom djot-list-indent-width 2
  "Number of spaces used to indent or dedent Djot list items."
  :type '(restricted-sexp
          :tag "Positive integer"
          :match-alternatives ((lambda (n) (and (integerp n) (> n 0)))))
  :group 'djot)

;;;; Paragraph filling

(defvar enable-kinsoku)
(defvar word-wrap-by-category)

(defconst djot--paragraph-separate-re
  (concat
   "[ \t]*\\(?:"
   "\r?$"
   "\\|`\\{3,\\}\\|~\\{3,\\}\\|:\\{3,\\}"
   "\\|\\(?:[-*][ \t]*\\)\\{3,\\}\r?$"
   "\\|\\(?:{\\(?:[ \t]*\\(?:}\\|[#.A-Za-z0-9_]\\)\\|%\\)"
   "[^}\r\n]*}\\(?:[ \t]*\\)\\)+\r?$"
   "\\||.*|[ \t]*\r?$"
   "\\)")
  "Regexp matching lines that separate Djot paragraphs.")

(defconst djot--paragraph-start-re
  (concat
   djot--paragraph-separate-re
   "\\|[ \t]*\\(?:"
   "#+\\(?:[ \t]\\|\r?$\\)"
   "\\|\\^[ \t]"
   "\\|\\[[^]\n]+\\]:"
   "\\|>\\(?:[ \t]\\|\r?$\\)"
   "\\|\\(?:[-+*:]\\|\\(?:[0-9]+\\|[a-zA-Z]+\\)[.)]\\|"
   "(\\(?:[0-9]+\\|[a-zA-Z]+\\))\\)[ \t]"
   "\\)")
  "Regexp matching lines that start a new Djot paragraph or block.")

(defun djot--fill-cont-prefix (prefix has-quote)
  "Convert first-line PREFIX into a continuation prefix of equal display width.
When HAS-QUOTE is non-nil, keep genuine blockquote `>' markers intact."
  (let ((safe (and has-quote (djot--block-cont-prefix prefix)))
        parts)
    (dotimes (i (length prefix))
      (let ((ch (aref prefix i)))
        (push (if (or (eq ch ?\s) (eq ch ?\t)
                      (and safe (eq (aref safe i) ?>)))
                  (char-to-string ch)
                (make-string (max 1 (char-width ch)) ?\s))
              parts)))
    (apply #'concat (nreverse parts))))

(defun djot--fill-strip-prefix (line quote-depth)
  "Strip up to QUOTE-DEPTH blockquote prefixes and leading space from LINE."
  (let ((pos 0)
        (len (length line))
        (rem quote-depth))
    (while (and (> rem 0) (< pos len))
      (if-let* ((next (djot--quote-content-start line pos len)))
          (setq pos next rem (1- rem))
        (setq rem 0)))
    (while (and (< pos len) (djot--hspace-p (aref line pos)))
      (setq pos (1+ pos)))
    (if (zerop pos) line (substring line pos))))

(defun djot--fill-hardbreak-p (line)
  "Return non-nil if LINE ends with a Djot hard line break."
  (let ((i (1- (length line)))
        (slashes 0))
    (while (and (>= i 0) (djot--hspace-p (aref line i)))
      (setq i (1- i)))
    (while (and (>= i 0) (eq (aref line i) ?\\))
      (setq slashes (1+ slashes) i (1- i)))
    (= (logand slashes 1) 1)))

(defun djot--fill-span-protected-p (spans pos)
  "Return non-nil if character offset POS lies inside a span in SPANS."
  (cl-some (lambda (sp) (and (<= (car sp) pos) (< pos (cadr sp)))) spans))

(defun djot--fill-split-hardbreaks (text spans &optional trailing-nl)
  "Split TEXT into hardbreak-delimited `(SEG-TEXT SEG-SPANS TAIL)' items.
SPANS gives protected intervals inside TEXT.  When TRAILING-NL is non-nil,
preserve spaced trailing hardbreaks on the final line; at EOF without a
trailing newline, split unspaced or tab-followed hardbreaks."
  (let ((len (length text))
        (seg-start 0)
        (line-beg 0)
        segments)
    (while (or (< line-beg len) (and (= line-beg len) (null segments)))
      (let* ((line-end (or (string-search "\n" text line-beg) len))
             (j (djot--trim-end-hspace text line-beg line-end))
             (bs (1- j)))
        (when (and (> j line-beg)
                   (djot--escaped-p text line-beg j)
                   (or (< line-end len) trailing-nl
                       (= j line-end) (eq (aref text j) ?\t))
                   (not (djot--fill-span-protected-p spans bs))
                   (or (= line-end len)
                       (not (djot--fill-span-protected-p spans line-end))))
          (let ((run-beg bs))
            (while (and (> run-beg line-beg)
                        (eq (aref text (1- run-beg)) ?\\))
              (setq run-beg (1- run-beg)))
            (let ((ws-beg run-beg)
                  (min-ws (let ((floor line-beg))
                            (dolist (sp spans)
                              (when (and (< (car sp) run-beg)
                                         (<= run-beg (cadr sp)))
                                (setq floor (max floor (cadr sp)))))
                            floor)))
              (while (and (> ws-beg min-ws)
                          (djot--hspace-p (aref text (1- ws-beg))))
                (setq ws-beg (1- ws-beg)))
              (let* ((has-tail (< ws-beg run-beg))
                     (seg-end (if has-tail ws-beg line-end))
                     (tail (and has-tail (substring text ws-beg line-end)))
                     seg-spans)
                (dolist (sp spans)
                  (when (and (>= (car sp) seg-start) (<= (cadr sp) seg-end))
                    (push (list (- (car sp) seg-start)
                                (- (cadr sp) seg-start)
                                (nth 2 sp))
                          seg-spans)))
                (push (list (substring text seg-start seg-end)
                            (nreverse seg-spans)
                            tail)
                      segments)
                (setq seg-start (min len (1+ line-end)))))))
        (setq line-beg (if (< line-end len) (1+ line-end) (1+ len)))))
    (when (or (< seg-start len) (null segments))
      (let (seg-spans)
        (dolist (sp spans)
          (when (>= (car sp) seg-start)
            (push (list (- (car sp) seg-start)
                        (- (cadr sp) seg-start)
                        (nth 2 sp))
                  seg-spans)))
        (push (list (substring text seg-start len) (nreverse seg-spans) nil)
              segments)))
    (nreverse segments)))

(defun djot--fill-link-suffix-end (text to end)
  "Return exclusive end index past link/image suffix from TO in TEXT..END."
  (let ((after (1+ to)))
    (when (and (< after end)
               (eq (aref text to) ?\])
               (memq (aref text after) '(?\( ?\[)))
      (let ((want (if (eq (aref text after) ?\() ?\) ?\])))
        (if (and (>= (- end to) 3) (eq (aref text (1- end)) want))
            end
          (let* ((sub (concat "[" (substring text to end)))
                 (pairs (let ((case-fold-search nil))
                          (djot--inline-pairs sub 0 (length sub))))
                 (entry (gethash 2 pairs)))
            (cond
             ((and (eq (aref text after) ?\() (consp entry))
              (+ to (1- (cdr entry))))
             ((and (eq (aref text after) ?\[) (integerp entry))
              (+ to entry)))))))))

(defun djot--fill-inline-attr-start (kind text inner-end end)
  "Return start index of trailing `{...}' attrs for KIND inside TEXT.
INNER-END ends the inline body and END bounds the span."
  (when (and inner-end (< (1+ inner-end) end))
    (let ((p (cond
              ((memq kind '(mark insert delete)) (+ inner-end 2))
              ((memq kind '(link image))
               (or (djot--fill-link-suffix-end text inner-end end)
                   (1+ inner-end)))
              ((and (< (1+ inner-end) end)
                    (eq (aref text (1+ inner-end)) ?\}))
               (+ inner-end 2))
              (t (1+ inner-end)))))
      (and p (< p end) (eq (aref text p) ?\{) p))))

(defun djot--fill-attr-repl (orig)
  "Normalize non-escaped line breaks inside attribute string ORIG."
  (if (string-match-p "\\\\[ \t]*\r?\n" orig)
      orig
    (replace-regexp-in-string "[ \t]*\r?\n[ \t]*" " " orig t t)))

(defun djot--fill-protect-spans (text trailing-nl)
  "Return sorted disjoint `(BEG END REPL)' spans to protect while filling TEXT.
TRAILING-NL marks whether TEXT ends at a physical line break."
  (save-match-data
    (let ((case-fold-search nil))
      (when (string-match-p "[`$({\\\\]" text)
        (let* ((len (length text))
               (raw nil)
               (obs (djot--make-observer
                     nil
                     (lambda (kind _s _base beg end &optional _ibeg iend)
                       (let ((orig (substring text beg end)))
                         (cond
                          ((memq kind '(attributes comment))
                           (when (string-match-p "[ \t\r\n]" orig)
                             (push (list beg end (djot--fill-attr-repl orig))
                                   raw)))
                          ((memq kind '(code inline-math display-math
                                        raw-inline autolink))
                           (when (string-match-p "[ \t\r\n]" orig)
                             (push (list beg end orig) raw)))
                          (t
                           (when (and (memq kind '(link image))
                                      iend (< (1+ iend) end)
                                      (eq (aref text (1+ iend)) ?\())
                             (when-let* ((dbeg (1+ iend))
                                         (dend (djot--fill-link-suffix-end
                                                text iend end)))
                               (let* ((dorig (substring text dbeg dend))
                                      (drepl
                                       (if (string-match-p
                                            "\\\\[ \t]*\r?\n" dorig)
                                           dorig
                                         (replace-regexp-in-string
                                          "\r?\n" "" dorig t t))))
                                 (when (string-match-p "[ \t\r\n]" dorig)
                                   (push (list dbeg dend drepl) raw)))))
                           (when-let* ((abeg (djot--fill-inline-attr-start
                                              kind text iend end)))
                             (let ((aorig (substring text abeg end)))
                               (when (string-match-p "[ \t\r\n]" aorig)
                                 (push (list abeg end
                                             (djot--fill-attr-repl aorig))
                                       raw))))))))
                     nil nil))
               (ctx (djot--make-ctx
                     :links (make-hash-table :test #'equal)
                     :footnotes (make-hash-table :test #'equal)
                     :used-ids (make-hash-table :test #'equal)
                     :src text :no-final-lf (not trailing-nl)
                     :observer obs)))
          (djot--push-inlines text ctx nil trailing-nl 0 len nil 0)
          (setq raw (sort raw (lambda (a b)
                                (if (/= (car a) (car b))
                                    (< (car a) (car b))
                                  (> (cadr a) (cadr b))))))
          (let (kept (prev-end 0))
            (dolist (sp raw)
              (when (>= (car sp) prev-end)
                (push sp kept)
                (setq prev-end (cadr sp))))
            (setq kept (nreverse kept))
            (let ((tail kept)
                  (i 0)
                  (extra nil))
              (while (< i len)
                (while (and tail (<= (cadar tail) i))
                  (setq tail (cdr tail)))
                (if (and tail (>= i (caar tail)))
                    (setq i (cadar tail))
                  (if (eq (aref text i) ?\\)
                      (let ((s 1))
                        (while (and (< (+ i s) len)
                                    (eq (aref text (+ i s)) ?\\))
                          (setq s (1+ s)))
                        (let ((sp (+ i s)))
                          (if (and (= (logand s 1) 1)
                                   (< sp len)
                                   (eq (aref text sp) ?\s)
                                   (not (and tail (>= sp (caar tail)))))
                              (progn
                                (push (list sp (1+ sp) " ") extra)
                                (setq i (1+ sp)))
                            (setq i sp))))
                    (setq i (1+ i)))))
              (sort (nconc kept extra)
                    (lambda (a b) (< (car a) (car b)))))))))))

(defun djot--fill-segment
    (raw-text spans first-prefix cont-prefix justify opts)
  "Fill one logical segment RAW-TEXT protecting SPANS.
Prefix lines with FIRST-PREFIX and CONT-PREFIX, passing JUSTIFY to
`fill-region-as-paragraph'.  OPTS holds
`(FILL-COL SEDS WORD-WRAP KINSOKU NOBREAK TAB-W DIV-P)'."
  (pcase-let* ((`(,fill-col ,seds ,word-wrap ,kinsoku ,nobreak
                             ,tab-w ,div-p)
                opts)
               (prefix-w (let ((tab-width tab-w)) (string-width cont-prefix)))
               (body-col (max 1 (- fill-col prefix-w))))
    (with-temp-buffer
      (setq-local indent-tabs-mode nil
                  tab-width tab-w
                  fill-column body-col
                  fill-prefix ""
                  left-margin 0
                  sentence-end-double-space seds
                  word-wrap-by-category word-wrap
                  enable-kinsoku kinsoku
                  default-justification
                  (if (memq default-justification '(left full none))
                      default-justification
                    'left)
                  fill-nobreak-predicate
                  (append (when div-p
                            (list (lambda () (looking-at-p ":\\{3,\\}"))))
                          (if (functionp nobreak)
                              (list nobreak)
                            (copy-sequence nobreak)))
                  adaptive-fill-mode nil
                  comment-start nil
                  comment-start-skip nil)
      (insert raw-text)
      (when spans
        (let ((id 0))
          (dolist (sp (nreverse spans))
            (pcase-let ((`(,sb ,se ,repl) sp))
              (let ((w (if (string-search "\n" repl)
                           (apply #'max 1 (mapcar #'string-width
                                                  (split-string repl "\n")))
                         (max 1 (string-width repl)))))
                (setq id (1+ id))
                (goto-char (1+ sb))
                (delete-region (1+ sb) (1+ se))
                (insert (propertize (make-string w ?x)
                                    'djot--fill-orig repl
                                    'djot--fill-id id
                                    'rear-nonsticky t)))))))
      (fill-region-as-paragraph (point-min) (point-max) justify)
      (when spans
        (goto-char (point-min))
        (while (< (point) (point-max))
          (let ((next (next-single-property-change (point) 'djot--fill-id)))
            (if (not (get-text-property (point) 'djot--fill-id))
                (goto-char (or next (point-max)))
              (let ((orig (get-text-property (point) 'djot--fill-orig))
                    (rend (or next (point-max))))
                (delete-region (point) rend)
                (insert orig))))))
      (let ((end (point-max)))
        (when (and (> end (point-min)) (eq (char-before end) ?\n))
          (setq end (1- end)))
        (goto-char (point-min))
        (insert first-prefix)
        (setq end (+ end (length first-prefix)))
        (unless (string-empty-p cont-prefix)
          (while (search-forward "\n" end t)
            (insert cont-prefix)
            (setq end (+ end (length cont-prefix)))))
        (buffer-substring-no-properties (point-min) end)))))

(defun djot--fill-paragraph-bounds (path)
  "Return (BODY-BEG BODY-END QUOTE-DEPTH DIV-P) for fillable PATH, or nil."
  (let ((blocked nil)
        (para nil)
        (qdepth 0)
        (has-div nil))
    (dolist (entry path)
      (let ((type (plist-get entry :type)))
        (cond
         ((memq type '(code-block raw-block table heading
                       thematic-break link-definition caption term))
          (setq blocked t))
         ((eq type 'blockquote)
          (setq qdepth (1+ qdepth)))
         ((eq type 'div)
          (setq has-div t))
         ((eq type 'paragraph)
          (setq para entry)))))
    (when (and para (not blocked))
      (let ((beg (plist-get para :beg))
            (end (plist-get para :end)))
        (when (and (> end beg) (eq (char-before end) ?\n))
          (setq end (1- end))
          (when (and (> end beg) (eq (char-before end) ?\r))
            (setq end (1- end))))
        ;; Top-level attributed paragraphs include leading attribute lines
        ;; in their block bounds; advance BEG to the paragraph body start.
        (when (and (eq para (car path)) (< beg end))
          (save-excursion
            (goto-char beg)
            (skip-chars-forward " \t" end)
            (when (eq (char-after) ?\{)
              (let* ((case-fold-search nil)
                     (blocks (car (djot--block-parse
                                   (buffer-substring-no-properties beg end))))
                     (ir (and (> (length blocks) 0) (aref blocks 0))))
                (when (and ir (eq (djot--ir-kind ir) 'paragraph))
                  (setq beg (+ beg (djot--ir-beg ir))))))))
        (when (and (< beg end)
                   (>= (point) (save-excursion
                                 (goto-char beg)
                                 (line-beginning-position))))
          (list beg end qdepth has-div))))))

(defun djot--fill-replace (beg end new-text)
  "Replace BEG..END with NEW-TEXT using minimal diff inside one change group."
  (let* ((old-text (buffer-substring-no-properties beg end))
         (olen (length old-text))
         (nlen (length new-text))
         (common-max (min olen nlen))
         (pre 0)
         (suf 0))
    (unless (equal old-text new-text)
      (barf-if-buffer-read-only)
      (while (and (< pre common-max)
                  (eq (aref old-text pre) (aref new-text pre)))
        (setq pre (1+ pre)))
      (while (and (< (+ pre suf) common-max)
                  (eq (aref old-text (- olen 1 suf))
                      (aref new-text (- nlen 1 suf))))
        (setq suf (1+ suf)))
      (atomic-change-group
        (save-excursion
          (goto-char (+ beg pre))
          (delete-region (+ beg pre) (- end suf))
          (insert (substring new-text pre (- nlen suf)))))
      (djot--fold-reveal-range beg (+ beg (length new-text))))))

(defun djot--fill-paragraph (&optional justify)
  "Fill the Djot paragraph at point, preserving prefixes and non-prose blocks.
Passed to `fill-paragraph-function' with optional JUSTIFY."
  (save-match-data
    (let* ((orig (point))
           (path (save-excursion
                   (goto-char (djot--point-probe t))
                   (djot-source-path-at-point)))
           (info (and path (djot--fill-paragraph-bounds path))))
      (unless info
        (let ((bol (line-beginning-position))
              (leol (djot--logical-eol)))
          (when (save-excursion
                  (goto-char bol)
                  (skip-chars-forward " \t" leol)
                  (< (point) leol))
            (let* ((cprobe (djot--line-content-probe bol leol))
                   (cpath (save-excursion
                            (goto-char cprobe)
                            (djot-source-path-at-point)))
                   (cinfo (and cpath
                               (save-excursion
                                 (goto-char cprobe)
                                 (djot--fill-paragraph-bounds cpath)))))
              (when (and cinfo
                         (<= bol orig (cadr cinfo))
                         (<= (save-excursion
                               (goto-char (car cinfo))
                               (line-beginning-position))
                             orig))
                (setq info cinfo))))))
      (when info
        (pcase-let* ((`(,beg ,end ,qdepth ,has-div) info)
                     (p-bol (max (point-min)
                                 (save-excursion
                                   (goto-char beg)
                                   (line-beginning-position))))
                     (end (min (point-max) end))
                     (body (buffer-substring-no-properties beg end))
                     (first-prefix (buffer-substring-no-properties p-bol beg))
                     (cont-prefix (djot--fill-cont-prefix
                                   first-prefix (> qdepth 0)))
                     (raw-lines (split-string body "\r?\n"))
                     (logical-lines
                      (cons (car raw-lines)
                            (mapcar (lambda (l)
                                      (djot--fill-strip-prefix l qdepth))
                                    (cdr raw-lines))))
                     (trail-nl
                      (and (< end (point-max))
                           (or (eq (char-after end) ?\n)
                               (and (eq (char-after end) ?\r)
                                    (eq (char-after (1+ end)) ?\n)))))
                     (para-text (mapconcat #'identity logical-lines "\n"))
                     (all-spans (djot--fill-protect-spans para-text trail-nl))
                     (segments (djot--fill-split-hardbreaks
                                para-text all-spans trail-nl))
                     (nl (if (or (and (< end (point-max))
                                      (eq (char-after end) ?\r)
                                      (eq (char-after (1+ end)) ?\n))
                                 (string-search "\r\n" body)
                                 (and (= end (point-max))
                                      (string-search
                                       "\r\n"
                                       (buffer-substring-no-properties
                                        (point-min) p-bol))))
                             "\r\n"
                           "\n"))
                     (opts (list fill-column
                                 sentence-end-double-space
                                 (bound-and-true-p word-wrap-by-category)
                                 (bound-and-true-p enable-kinsoku)
                                 fill-nobreak-predicate
                                 tab-width
                                 has-div))
                     (first-seg t)
                     (rendered nil))
          (dolist (seg segments)
            (pcase-let ((`(,seg-text ,seg-spans ,seg-tail) seg))
              (let ((filled (djot--fill-segment
                             seg-text seg-spans
                             (if first-seg first-prefix cont-prefix)
                             cont-prefix justify opts)))
                (unless (equal nl "\n")
                  (setq filled (replace-regexp-in-string
                                "\n" nl filled t t)))
                (push (if seg-tail (concat filled seg-tail) filled) rendered)
                (setq first-seg nil))))
          (djot--fill-replace
           p-bol end (mapconcat #'identity (nreverse rendered) nl))))
      t)))

;;;; List structure and indentation commands

(defun djot--list-path-scan (probe allow-inline-code)
  "Scan `djot-source-path-at-point' at PROBE for list context.
Return `(LIST ITEM QDEPTH)', `blocked' inside code/raw spans, or nil.
Ignore inline code spans unless ALLOW-INLINE-CODE is non-nil."
  (let* ((blocked nil)
         (qdepth 0)
         (item-qdepth 0)
         (path (save-excursion
                 (goto-char probe)
                 (djot-source-path-at-point)))
         cur-list item-list item)
    (when (buffer-narrowed-p)
      (save-restriction
        (widen)
        (dolist (entry (save-excursion
                         (goto-char probe)
                         (djot-source-path-at-point)))
          (let ((type (plist-get entry :type)))
            (when (or (memq type '(code-block raw-block))
                      (and (not allow-inline-code)
                           (memq type '(code raw-inline))))
              (setq blocked t))))))
    (if blocked
        'blocked
      (dolist (entry path)
        (let ((type (plist-get entry :type)))
          (cond
           ((or (memq type '(code-block raw-block))
                (and (not allow-inline-code) (memq type '(code raw-inline))))
            (setq blocked t))
           ((eq type 'blockquote) (setq qdepth (1+ qdepth)))
           ((eq type 'list) (setq cur-list entry))
           ((eq type 'list-item)
            (setq item-list cur-list
                  item entry
                  item-qdepth qdepth)))))
      (cond
       (blocked 'blocked)
       (item (list item-list item item-qdepth))))))

(defun djot--innermost-list-context (&optional allow-inline-code)
  "Return (LIST ITEM QDEPTH) for the innermost list item at point, or nil.
Return nil inside code or raw blocks (and inside inline code unless
ALLOW-INLINE-CODE is non-nil)."
  (let* ((bol (line-beginning-position))
         (leol (djot--logical-eol))
         (lprobe (djot--line-probe-pos bol leol))
         (probe (if (<= (point) lprobe) lprobe (djot--point-probe t)))
         (res (djot--list-path-scan probe allow-inline-code)))
    (when (and (null res) (> probe lprobe)
               (let ((ch (char-after probe)))
                 (and ch (djot--hspace-p ch))))
      (let ((alt (save-excursion
                   (goto-char probe)
                   (skip-chars-backward " \t" bol)
                   (max bol (1- (point))))))
        (when (< alt probe)
          (setq res (djot--list-path-scan alt allow-inline-code)))))
    (and (consp res) (car res) res)))

(defun djot--innermost-list-item (&optional allow-inline-code)
  "Return the innermost `list-item' source-path entry at point, or nil.
Return nil inside code or raw blocks (and inside inline code unless
ALLOW-INLINE-CODE is non-nil)."
  (cadr (djot--innermost-list-context allow-inline-code)))

(defun djot--list-item-owns-line-p (item)
  "Return non-nil when only whitespace or `>' precedes ITEM on its line."
  (let ((ibeg (plist-get item :beg)))
    (save-restriction
      (widen)
      (save-excursion
        (goto-char ibeg)
        (string-match-p
         "\\`[ \t]*\\(?:>[ \t]+\\)*\\'"
         (buffer-substring-no-properties (line-beginning-position) ibeg))))))

(defun djot--list-item-continuable-p (item)
  "Return non-nil when ITEM permits inserting a sibling via `djot-insert-item'.
Own-line items are always continuable.  A nested item that shares its
line with a parent list marker is continuable unless a
`footnote-definition' opener occupies the same line."
  (or (djot--list-item-owns-line-p item)
      (let ((ibeg (plist-get item :beg)))
        (save-excursion
          (goto-char ibeg)
          (let ((bol (line-beginning-position)))
            (not (cl-some
                  (lambda (e)
                    (and (eq (plist-get e :type) 'footnote-definition)
                         (>= (djot--block-body-beg e) bol)))
                  (djot-source-path-at-point))))))))

(defun djot--list-item-line-bounds (item)
  "Return (START-BOL . END-EOL) for list ITEM."
  (let ((ibeg (plist-get item :beg))
        (iend (plist-get item :end)))
    (cons (save-excursion (goto-char ibeg) (line-beginning-position))
          (save-excursion
            (goto-char iend)
            (when (and (> iend ibeg) (bolp))
              (goto-char (1- iend)))
            (djot--logical-eol)))))

(defun djot--list-siblings (list-entry)
  "Return a list of direct child `list-item' entries inside LIST-ENTRY."
  (let ((lbeg (plist-get list-entry :beg))
        (lend (plist-get list-entry :end))
        items)
    (save-excursion
      (goto-char lbeg)
      (beginning-of-line)
      (while (< (point) lend)
        (let* ((bol (point))
               (leol (djot--logical-eol))
               found)
          (skip-chars-forward " \t>" leol)
          (when (< (point) leol)
            (let* ((probe (if (and (<= bol lbeg) (< lbeg leol))
                              (max lbeg (point))
                            (point)))
                   (path (save-excursion
                           (goto-char probe)
                           (djot-source-path-at-point))))
              (while path
                (let ((cur (pop path)))
                  (when (and (eq (plist-get cur :type) 'list)
                             (= (plist-get cur :beg) lbeg)
                             (= (plist-get cur :end) lend)
                             path
                             (eq (plist-get (car path) :type) 'list-item))
                    (setq found (car path)
                          path nil))))))
          (if found
              (progn
                (push found items)
                (goto-char (cdr (djot--list-item-line-bounds found)))
                (forward-line 1))
            (goto-char bol)
            (forward-line 1)))))
    (nreverse items)))

(defun djot--map-list-item-lines (start-bol end-eol qdepth fn)
  "Call FN with `(LEOL)' after skipping QDEPTH quotes on START-BOL..END-EOL."
  (let ((end-mark (copy-marker end-eol t)))
    (unwind-protect
        (save-excursion
          (goto-char start-bol)
          (let ((done nil))
            (while (and (not done) (<= (point) end-mark))
              (let ((lbol (point))
                    (leol (djot--logical-eol)))
                (djot--skip-quote-prefixes qdepth leol)
                (funcall fn leol)
                (setq done (>= (line-end-position) end-mark))
                (unless done
                  (goto-char lbol)
                  (forward-line 1))))))
      (set-marker end-mark nil))))

(defun djot--list-item-djot-col (item qdepth)
  "Return Djot indentation width of ITEM past QDEPTH quote prefixes."
  (save-restriction
    (widen)
    (save-excursion
      (let ((ibeg (plist-get item :beg)))
        (goto-char ibeg)
        (goto-char (line-beginning-position))
        (djot--skip-quote-prefixes qdepth ibeg)
        (- ibeg (point))))))

(defun djot--item-tail-open-prose-col (end-eol qdepth)
  "Return innermost `list-item' Djot col at END-EOL past QDEPTH quotes.
Return nil when END-EOL does not end in a `paragraph' or `term'."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char end-eol)
      (let* ((bol (line-beginning-position))
             (leol (djot--logical-eol))
             (probe (djot--line-content-probe bol leol))
             (path (save-excursion
                     (goto-char probe)
                     (djot-source-path-at-point)))
             (tail (car (last path)))
             (owner nil))
        (when (memq (plist-get tail :type) '(paragraph term))
          (dolist (e path)
            (when (eq (plist-get e :type) 'list-item)
              (setq owner e)))
          (when owner
            (djot--list-item-djot-col owner qdepth)))))))

(defun djot--require-owned-list-item (verb)
  "Return `(LIST-ENTRY ITEM QDEPTH START-BOL END-EOL)' for list item at point.
VERB names the editing operation in error messages."
  (let ((ctx (djot--innermost-list-context t)))
    (unless ctx
      (user-error "No Djot list item at point"))
    (pcase-let* ((`(,list-entry ,item ,qdepth) ctx)
                 (`(,start-bol . ,end-eol)
                  (djot--list-item-line-bounds item)))
      (unless (djot--list-item-owns-line-p item)
        (user-error "Cannot %s a same-line nested list item" verb))
      (when (buffer-narrowed-p)
        (let* ((lower (point-min))
               (upper (point-max))
               (ibeg (plist-get item :beg))
               (wbounds
                (save-restriction
                  (widen)
                  (when-let* ((witem (save-excursion
                                       (goto-char ibeg)
                                       (djot--innermost-list-item t))))
                    (and (= (plist-get witem :beg) ibeg)
                         (djot--list-item-line-bounds witem))))))
          (unless (and wbounds (<= lower (car wbounds) (cdr wbounds) upper))
            (user-error "List item extends outside the restriction"))))
      (unless (and (<= (point-min) start-bol) (<= end-eol (point-max)))
        (user-error "List item extends outside the restriction"))
      (list list-entry item qdepth start-bol end-eol))))

(defun djot-indent-item ()
  "Indent the current Djot list item and its children by one level.
When immediately following a sibling item ending in open prose without
a blank line, insert a blank line when needed to form a nested sublist."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (pcase-let* ((`(,list-entry ,item ,qdepth ,start-bol ,end-eol)
                  (djot--require-owned-list-item "indent"))
                 (siblings (djot--list-siblings list-entry))
                 (ibeg (plist-get item :beg))
                 (pad (make-string (max 1 djot-list-indent-width) ?\s))
                 (prev nil)
                 (need-blank nil))
      (dolist (sib siblings)
        (when (< (plist-get sib :beg) ibeg)
          (setq prev sib)))
      (when prev
        (let* ((prev-end (cdr (djot--list-item-line-bounds prev)))
               (gap (buffer-substring-no-properties prev-end start-bol)))
          (when (string-match-p "\\`\r?\n\\'" gap)
            (when-let* ((tcol (djot--item-tail-open-prose-col
                               prev-end qdepth)))
              (when (< tcol (+ (djot--list-item-djot-col item qdepth)
                               (length pad)))
                (setq need-blank t))))))
      (let ((pt-mark (copy-marker (point) t)))
        (unwind-protect
            (progn
              (atomic-change-group
                (djot--map-list-item-lines
                 start-bol end-eol qdepth
                 (lambda (leol)
                   (unless (save-excursion
                             (skip-chars-forward " \t" leol)
                             (= (point) leol))
                     (insert pad))))
                (when need-blank
                  (let ((nl (if (and (> start-bol (1+ (point-min)))
                                     (eq (char-before (1- start-bol)) ?\r))
                                "\r\n" "\n"))
                        (qpre (djot--quote-blank-prefix start-bol qdepth)))
                    (save-excursion
                      (goto-char start-bol)
                      (insert qpre nl)))))
              (goto-char pt-mark))
          (set-marker pt-mark nil))))))

(defun djot-dedent-item ()
  "Dedent the current Djot list item and its children by one level."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (pcase-let* ((`(,list-entry ,item ,qdepth ,start-bol ,end-eol)
                  (djot--require-owned-list-item "dedent"))
                 (lead-width
                  (save-excursion
                    (goto-char start-bol)
                    (djot--skip-quote-prefixes qdepth (djot--logical-eol))
                    (let ((p0 (point)))
                      (skip-chars-forward " \t" (djot--logical-eol))
                      (- (point) p0))))
                 (min-indent
                  (save-restriction
                    (widen)
                    (save-excursion
                      (goto-char (plist-get item :beg))
                      (let ((fn-entry nil))
                        (dolist (e (djot-source-path-at-point))
                          (pcase (plist-get e :type)
                            ('blockquote (setq fn-entry nil))
                            ('footnote-definition (setq fn-entry e))))
                        (if fn-entry
                            (let ((fbeg (djot--block-body-beg fn-entry)))
                              (1+ (- fbeg
                                     (cdr (djot--quote-prefix-info fbeg)))))
                          0)))))
                 (shift (min (max 1 djot-list-indent-width)
                             (max 0 (- lead-width min-indent)))))
      (when (zerop shift)
        (user-error
         (if (> min-indent 0)
             "Cannot dedent list item outside its footnote definition"
           "List item is already at the left margin")))
      (let* ((siblings (djot--list-siblings list-entry))
             (ibeg (plist-get item :beg))
             (next nil)
             (need-blank nil))
        (dolist (sib siblings)
          (when (and (not next) (> (plist-get sib :beg) ibeg))
            (setq next sib)))
        (when next
          (let* ((next-bol (car (djot--list-item-line-bounds next)))
                 (gap (buffer-substring-no-properties end-eol next-bol)))
            (when (string-match-p "\\`\r?\n\\'" gap)
              (when-let* ((tcol (djot--item-tail-open-prose-col
                                 end-eol qdepth)))
                (when (< (max 0 (- tcol shift))
                         (djot--list-item-djot-col next qdepth))
                  (setq need-blank t))))))
        (let ((pt-mark (copy-marker (point))))
          (unwind-protect
              (progn
                (atomic-change-group
                  (when need-blank
                    (let ((nl (djot--line-ending-at end-eol))
                          (qpre (djot--quote-blank-prefix start-bol qdepth)))
                      (save-excursion
                        (goto-char end-eol)
                        (insert nl qpre))))
                  (djot--map-list-item-lines
                   start-bol end-eol qdepth
                   (lambda (leol)
                     (let ((p0 (point)))
                       (skip-chars-forward " \t" leol)
                       (let ((w (- (point) p0)))
                         (when (and (> w 0) (< (point) leol))
                           (delete-region p0 (+ p0 (min shift w)))))))))
                (goto-char pt-mark))
            (set-marker pt-mark nil)))))))

;;;; List markers, checkboxes, renumbering and item motion

(defun djot--list-item-marker-info (&optional allow-inline-code)
  "Return `(OBEG OEND MARKER LM)' for the innermost list item at point, or nil.
ALLOW-INLINE-CODE is forwarded to `djot--innermost-list-item'."
  (when-let* ((item (djot--innermost-list-item allow-inline-code))
              (open (plist-get item :open))
              (obeg (car open))
              (oend (cdr open))
              ((<= (point-min) obeg oend (point-max))))
    (let* ((marker (buffer-substring-no-properties obeg oend))
           (lm (djot--list-marker-match (concat marker " "))))
      (list obeg oend marker lm))))

(defun djot--int-to-roman (n upper)
  "Return the Roman numeral for positive N, uppercased when UPPER."
  (when (< n 1)
    (user-error "Roman numeral must be at least one"))
  (let ((out (if (>= n 1000) (make-string (/ n 1000) ?m) ""))
        (rem (% n 1000)))
    (dolist (pair '((900 . "cm") (500 . "d") (400 . "cd")
                    (100 . "c") (90 . "xc") (50 . "l") (40 . "xl")
                    (10 . "x") (9 . "ix") (5 . "v") (4 . "iv") (1 . "i")))
      (while (>= rem (car pair))
        (setq out (concat out (cdr pair))
              rem (- rem (car pair)))))
    (if upper (upcase out) out)))

(defun djot--ordered-marker-spec (marker)
  "Return `(KIND VAL DELIM)' for ordered list MARKER, or nil.
KIND is `num', `alpha', `lower-roman' or `upper-roman', following the
parser's own marker classification.  VAL is the marker value: a number
for `num' and the roman kinds, a character for `alpha'.  DELIM is
`paren' or the trailing delimiter character of MARKER."
  (when-let* ((lm (djot--list-marker-match (concat marker " ")))
              ((eq (djot--lm-kind lm) 'ordered))
              (style (djot--lm-style lm))
              (start (djot--lm-start lm))
              (delim (pcase (djot--lm-marker lm) ("()" 'paren) (m m))))
    (pcase style
      ('decimal (list 'num start delim))
      ((or 'lower-roman 'upper-roman) (list style start delim))
      ('lower-alpha (list 'alpha (+ ?a (1- start)) delim))
      ('upper-alpha (list 'alpha (+ ?A (1- start)) delim)))))

(defun djot--resolve-ordered-list-spec (siblings)
  "Resolve ordered `(KIND VAL DELIM)' across SIBLINGS using Djot rules.
Disambiguate single-letter Roman markers using later siblings just like
`djot--pass1-list-compatible-p'."
  (when-let* ((open (plist-get (car siblings) :open))
              ((<= (point-min) (car open) (cdr open) (point-max)))
              (lm (djot--list-marker-match
                   (concat (buffer-substring-no-properties
                            (car open) (cdr open))
                           " ")))
              ((eq (djot--lm-kind lm) 'ordered)))
    (let* ((style (djot--lm-style lm))
           (start (djot--lm-start lm))
           (delim (pcase (djot--lm-marker lm) ("()" 'paren) (m m)))
           (inner (djot--lm-inner lm))
           (dchar (and (memq style '(lower-roman upper-roman))
                       (= (length inner) 1)
                       (aref inner 0))))
      (dolist (sib (cdr siblings))
        (when-let* ((sopen (plist-get sib :open))
                    ((<= (point-min) (car sopen) (cdr sopen) (point-max)))
                    (slm (djot--list-marker-match
                          (concat (buffer-substring-no-properties
                                   (car sopen) (cdr sopen))
                                  " ")))
                    ((eq (djot--lm-kind slm) 'ordered)))
          (let ((sstyle (djot--lm-style slm))
                (slen (length (djot--lm-inner slm))))
            (cond
             ((eq sstyle style)
              (when (> slen 1)
                (setq dchar nil)))
             ((and dchar
                   (memq style '(lower-roman upper-roman))
                   (eq sstyle (if (eq style 'lower-roman)
                                  'lower-alpha 'upper-alpha))
                   (= slen 1))
              (setq style (if (eq style 'lower-roman)
                              'lower-alpha 'upper-alpha)
                    start (1+ (- dchar (if (eq style 'lower-alpha) ?a ?A)))
                    dchar nil))))))
      (pcase style
        ('decimal (list 'num start delim))
        ((or 'lower-roman 'upper-roman) (list style start delim))
        ('lower-alpha (list 'alpha (+ ?a (1- start)) delim))
        ('upper-alpha (list 'alpha (+ ?A (1- start)) delim))))))

(defun djot--format-ordered-marker (kind val delim)
  "Format ordered list marker from KIND, VAL and DELIM.
KIND is `num', `alpha', `lower-roman' or `upper-roman'; VAL is a
number, or a character when KIND is `alpha'."
  (let ((body (pcase kind
                ('num (number-to-string val))
                ('alpha (char-to-string val))
                ('lower-roman (djot--int-to-roman val nil))
                ('upper-roman (djot--int-to-roman val t)))))
    (if (eq delim 'paren)
        (concat "(" body ")")
      (concat body delim))))

(defun djot-toggle-checkbox ()
  "Toggle the Djot task list checkbox of the innermost list item at point.
Switch between `[ ]' and `[x]' (clearing `[X]' to `[ ]').  Ignore code
fences, verbatim spans and non-task list items."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (pcase-let* ((info (djot--list-item-marker-info))
                 (`(,_obeg ,oend ,_marker ,lm) info)
                 (box (and lm (djot--lm-task lm) (- oend 2))))
      (unless (and box
                   (<= (point-min) (1- box))
                   (<= (+ box 2) (point-max))
                   (eq (char-after (1- box)) ?\[)
                   (eq (char-after (1+ box)) ?\]))
        (user-error "No Djot task list item at point"))
      (let ((replacement (if (eq (char-after box) ?\s) "x" " ")))
        (atomic-change-group
          (save-excursion
            (goto-char box)
            (insert replacement)
            (delete-char 1)))))))

(defun djot--next-list-marker (marker lm &optional list-entry)
  "Return the next item marker string following MARKER described by LM.
Decimal, letter and Roman ordered markers increment automatically.
When LIST-ENTRY is non-nil, resolve ambiguous single-letter Roman markers
against siblings.  Alphabetical markers at `z'/`Z' repeat unchanged."
  (if (and lm (djot--lm-task lm))
      (concat (substring marker 0 (- (length marker) 3)) "[ ] ")
    (if-let* ((spec (djot--ordered-marker-spec marker)))
        (pcase-let ((`(,kind ,val ,delim) spec))
          (when (and list-entry
                     (memq kind '(lower-roman upper-roman))
                     (= (length (djot--lm-inner lm)) 1))
            (when-let* ((resolved (djot--resolve-ordered-list-spec
                                   (djot--list-siblings list-entry))))
              (when (eq (car resolved) 'alpha)
                (setq kind 'alpha
                      val (aref (djot--lm-inner lm) 0)
                      delim (nth 2 resolved)))))
          (if (and (eq kind 'alpha) (memq val '(?z ?Z)))
              (concat marker " ")
            (concat (djot--format-ordered-marker kind (1+ val) delim) " ")))
      (concat marker " "))))

(defun djot--insert-list-item-line (next-fn)
  "Insert a new list item line after current line using NEXT-FN.
NEXT-FN receives `(MARKER LM &optional LIST-ENTRY)' and returns the new
marker with trailing space.  For a multi-line definition item, insert
after the item's full body so its definition paragraphs remain attached."
  (barf-if-buffer-read-only)
  (save-match-data
    (let* ((ctx (djot--innermost-list-context t))
           (list-entry (car ctx))
           (item (cadr ctx))
           (open (and item (plist-get item :open)))
           (obeg (car open))
           (oend (cdr open)))
      (unless (and obeg oend (<= (point-min) obeg oend (point-max)))
        (user-error "No Djot list item at point"))
      ;; Items behind a non-list container prefix (e.g. a footnote-definition
      ;; label) cannot reliably compute their continuation indent.
      (unless (djot--list-item-continuable-p item)
        (user-error "Cannot insert a sibling for this list item"))
      (let* ((lower (point-min))
             (upper (point-max))
             (is-def (let ((m (buffer-substring-no-properties obeg oend)))
                       (eq (djot--lm-kind
                            (djot--list-marker-match (concat m " ")))
                           'definition))))
        (when (buffer-narrowed-p)
          (unless (and (djot--line-inside-restriction-p obeg lower upper)
                       (djot--line-inside-restriction-p (point) lower upper))
            (user-error "List item extends outside the restriction")))
        (let* ((marker (buffer-substring-no-properties obeg oend))
               (lm (djot--list-marker-match (concat marker " ")))
               (obol (save-excursion
                       (goto-char obeg)
                       (line-beginning-position)))
               (oeol (save-excursion
                       (goto-char obeg)
                       (djot--logical-eol)))
               (lead (djot--block-cont-prefix
                      (buffer-substring-no-properties obol obeg)))
               (nl (djot--line-ending-at obeg))
               (next (condition-case nil
                         (funcall next-fn marker lm list-entry)
                       (wrong-number-of-arguments
                        (funcall next-fn marker lm)))))
          (if is-def
              (let ((end-eol (cdr (djot--list-item-line-bounds item))))
                (unless (<= lower end-eol upper)
                  (user-error "List item extends outside the restriction"))
                (when (buffer-narrowed-p)
                  (unless (djot--line-inside-restriction-p
                           end-eol lower upper)
                    (user-error "List item extends outside the restriction"))
                  (when (> end-eol oeol)
                    (let ((wb (save-restriction
                                (widen)
                                (when-let*
                                    ((wi (save-excursion
                                           (goto-char obeg)
                                           (djot--innermost-list-item t))))
                                  (djot--list-item-line-bounds wi)))))
                      (unless (and wb (<= lower (car wb) (cdr wb) upper))
                        (user-error
                         "List item extends outside the restriction")))))
                (when (djot--fold-reveal-point end-eol)
                  (setq djot--fold-global-state nil))
                (let ((sep (if (> end-eol oeol)
                               (concat nl (string-trim-right lead "[ \t]+") nl)
                             nl)))
                  (atomic-change-group
                    (goto-char end-eol)
                    (insert sep lead next))))
            (let* ((cur-eol (line-end-position))
                   (target-eol
                    (if (or (djot--fold-at-eol cur-eol)
                            (djot--outline-at-eol cur-eol))
                        (let ((end-eol
                               (cdr (djot--list-item-line-bounds item))))
                          (when (buffer-narrowed-p)
                            (let ((wb (save-restriction
                                        (widen)
                                        (when-let*
                                            ((wi (save-excursion
                                                   (goto-char obeg)
                                                   (djot--innermost-list-item
                                                    t))))
                                          (djot--list-item-line-bounds wi)))))
                              (unless (and wb (<= lower (car wb)
                                                  (cdr wb) upper))
                                (user-error
                                 "List item extends outside the restriction"))))
                          (unless (<= lower end-eol upper)
                            (user-error
                             "List item extends outside the restriction"))
                          (when (djot--fold-reveal-point end-eol)
                            (setq djot--fold-global-state nil))
                          end-eol)
                      (djot--logical-eol))))
              (atomic-change-group
                (goto-char target-eol)
                (insert nl lead next)))))))))

(defun djot-insert-item ()
  "Insert a new Djot list item after the current line matching the item here.
Task list items continue as unchecked `[ ]' items, and decimal,
single-letter and Roman ordered markers increment automatically."
  (interactive "*")
  (djot--insert-list-item-line #'djot--next-list-marker))

(defun djot-insert-todo-item ()
  "Insert a new unchecked Djot task list item (`- [ ] ') after current line."
  (interactive "*")
  (djot--insert-list-item-line
   (lambda (marker _lm)
     (concat (if (memq (aref marker 0) '(?- ?* ?+))
                 (substring marker 0 1)
               "-")
             " [ ] "))))

(defun djot--ordered-list-info ()
  "Return `(SIBLINGS . SPEC)' for the ordered list at point, or nil."
  (when-let* ((ctx (djot--innermost-list-context t))
              (item-open (plist-get (cadr ctx) :open))
              ((<= (point-min) (car item-open) (cdr item-open) (point-max)))
              (item-lm (djot--list-marker-match
                        (concat (buffer-substring-no-properties
                                 (car item-open) (cdr item-open))
                                " ")))
              ((eq (djot--lm-kind item-lm) 'ordered))
              (siblings (djot--list-siblings (car ctx)))
              (spec (djot--resolve-ordered-list-spec siblings)))
    (cons siblings spec)))

(defun djot--item-same-line-block-sync (sib obeg oend oeol)
  "Return `(L2-BOL SEOL QDEPTH ITEM-COL)' if SIB needs continuation sync.
OBEG, OEND and OEOL locate the item opener span and its line end."
  (let* ((bounds (djot--list-item-line-bounds sib))
         (seol (cdr bounds)))
    (when (> seol oeol)
      (let ((probe (save-excursion
                     (goto-char oend)
                     (skip-chars-forward " \t" oeol)
                     (when (< (point) oeol) (point)))))
        (when probe
          (let ((path (save-excursion
                        (goto-char probe)
                        (djot-source-path-at-point)))
                (sbeg (plist-get sib :beg))
                (qdepth 0)
                (seen nil)
                (nested nil))
            (dolist (e path)
              (let ((tp (plist-get e :type)))
                (cond
                 ((not seen)
                  (cond
                   ((and (eq tp 'list-item) (= (plist-get e :beg) sbeg))
                    (setq seen t))
                   ((eq tp 'blockquote)
                    (setq qdepth (1+ qdepth)))))
                 ((memq tp '(list code-block raw-block blockquote div
                               footnote-definition))
                  (setq nested t)))))
            (when nested
              (let ((l2bol (save-excursion
                             (goto-char obeg)
                             (forward-line 1)
                             (point)))
                    (icol (djot--list-item-djot-col sib qdepth)))
                (list l2bol seol qdepth icol)))))))))

(defun djot--shift-list-continuation (beg-bol end-eol qdepth item-col delta)
  "Shift continuation lines BEG-BOL..END-EOL by DELTA past QDEPTH quotes.
Preserve at least `(1+ ITEM-COL)' columns of indentation when DELTA < 0."
  (djot--map-list-item-lines
   beg-bol end-eol qdepth
   (lambda (leol)
     (let ((p0 (point)))
       (skip-chars-forward " \t" leol)
       (when (< (point) leol)
         (if (> delta 0)
             (insert (make-string delta ?\s))
           (let* ((w (- (point) p0))
                  (drop (min (- delta) (max 0 (- w (1+ item-col))))))
             (when (> drop 0)
               (delete-region p0 (+ p0 drop))))))))))

(defun djot--renumber-list-from (&optional start allow-alpha info force-spec)
  "Renumber the current ordered Djot list sequentially.
When START is non-nil, start numbering at START for numeric and Roman
lists (and for alphabetical lists when ALLOW-ALPHA is non-nil).  Use
precomputed INFO from `djot--ordered-list-info' when non-nil.  When
FORCE-SPEC is non-nil, preserve `(KIND BASE DELIM)' instead of re-reading
the first sibling's marker."
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((info (or info
                    (if force-spec
                        (when-let* ((ctx (djot--innermost-list-context t)))
                          (cons (djot--list-siblings (car ctx)) force-spec))
                      (djot--ordered-list-info)))))
      (unless info
        (user-error "No Djot ordered list at point"))
      (pcase-let* ((`(,siblings ,kind ,base ,delim) info)
                   (val (cond
                         ((and start (memq kind
                                           '(num lower-roman upper-roman)))
                          (prefix-numeric-value start))
                         ((and start allow-alpha (eq kind 'alpha)) start)
                         (t base)))
                   (max-alpha (and (eq kind 'alpha)
                                   (if (<= val ?Z) ?Z ?z)))
                   (edits nil))
        (when (and (buffer-narrowed-p) (not force-spec) siblings)
          (let* ((lower (point-min))
                 (upper (point-max))
                 (probe (car (plist-get (car siblings) :open)))
                 (wsibs (save-restriction
                          (widen)
                          (when-let* ((wctx (djot--list-path-scan probe t))
                                      ((consp wctx)))
                            (djot--list-siblings (car wctx))))))
            (unless (and (= (length wsibs) (length siblings))
                         (cl-every
                          (lambda (s)
                            (when-let* ((op (plist-get s :open)))
                              (<= lower (car op) (cdr op) upper)))
                          wsibs))
              (user-error "Ordered list extends outside the restriction"))))
        (cond
         ((and (eq kind 'num) (< val 0))
          (user-error "Ordered list start number must be non-negative"))
         ((and (memq kind '(lower-roman upper-roman)) (< val 1))
          (user-error "Roman numeral list start must be at least one")))
        (dolist (sib siblings)
          (let* ((open (plist-get sib :open))
                 (obeg (car open))
                 (oend (cdr open)))
            (unless (and obeg oend (<= (point-min) obeg oend (point-max)))
              (user-error "Ordered list extends outside the restriction"))
            (when (and max-alpha (> val max-alpha))
              (user-error "Alphabetical list exceeds Z"))
            (when (and (memq kind '(lower-roman upper-roman)) (> val 3999))
              (user-error "Roman numeral list exceeds 3999"))
            (let* ((old (buffer-substring-no-properties obeg oend))
                   (new (djot--format-ordered-marker kind val delim))
                   (delta (- (length new) (length old))))
              (unless (equal old new)
                (when (and (buffer-narrowed-p) (not (zerop delta)))
                  (let ((lower (point-min))
                        (upper (point-max)))
                    (save-restriction
                      (widen)
                      (when-let* ((wctx (djot--list-path-scan obeg t))
                                  ((consp wctx))
                                  (wsib (cadr wctx))
                                  (woeol (save-excursion
                                           (goto-char obeg)
                                           (djot--logical-eol)))
                                  ((djot--item-same-line-block-sync
                                    wsib obeg oend woeol))
                                  (wbounds (djot--list-item-line-bounds wsib)))
                        (unless (and (<= lower (car wbounds))
                                     (<= (cdr wbounds) upper))
                          (user-error
                           "Ordered list extends outside the restriction"))))))
                (let ((sync (when (not (zerop delta))
                              (let ((oeol (save-excursion
                                            (goto-char obeg)
                                            (djot--logical-eol))))
                                (when-let*
                                    ((s (djot--item-same-line-block-sync
                                         sib obeg oend oeol)))
                                  (append s (list delta)))))))
                  (push (list obeg oend new sync) edits))))
            (setq val (1+ val))))
        (when edits
          (atomic-change-group
            (save-excursion
              (dolist (ed edits)
                (when-let* ((sync (nth 3 ed)))
                  (pcase-let ((`(,l2bol ,seol ,qd ,icol ,delta) sync))
                    (djot--shift-list-continuation
                     l2bol seol qd icol delta)))
                (goto-char (car ed))
                (delete-region (car ed) (cadr ed))
                (insert (nth 2 ed))))))))))

(defun djot-renumber-list (&optional start)
  "Renumber the current ordered Djot list sequentially.
With numeric prefix START, begin numbering at START; otherwise preserve
the starting value of the first item."
  (interactive "*P")
  (djot--renumber-list-from start))

(defun djot--item-unclosed-tail-p (beg end)
  "Return non-nil if BEG..END ends inside an unclosed block container."
  (save-excursion
    (goto-char end)
    (skip-chars-backward " \t\r\n" beg)
    (when (> (point) beg)
      (let* ((bol (max beg (line-beginning-position)))
             (leol (min end (djot--logical-eol)))
             (probe (djot--line-content-probe bol leol)))
        (goto-char probe)
        (cl-some (lambda (e)
                   (and (memq (plist-get e :type)
                              '(code-block raw-block div))
                        (null (plist-get e :close))))
                 (djot-source-path-at-point))))))

(defun djot--move-item (direction)
  "Move the current Djot list item in DIRECTION (-1 up, 1 down)."
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((ctx (djot--innermost-list-context t)))
      (unless ctx
        (user-error "No Djot list item at point"))
      (pcase-let* ((`(,list-entry ,item ,qdepth) ctx)
                   (siblings (vconcat (djot--list-siblings list-entry)))
                   (n (length siblings))
                   (ibeg (plist-get item :beg))
                   (idx nil))
        (dotimes (i n)
          (when (= (plist-get (aref siblings i) :beg) ibeg)
            (setq idx i)))
        (unless idx
          (user-error "No Djot list item at point"))
        (let ((target (+ idx direction)))
          (when (or (< target 0) (>= target n))
            (user-error "Cannot move list item past %s of list"
                        (if (< direction 0) "beginning" "end")))
          (let* ((first (aref siblings (min idx target)))
                 (second (aref siblings (max idx target))))
            (unless (and (djot--list-item-owns-line-p first)
                         (djot--list-item-owns-line-p second))
              (user-error "Cannot move a same-line nested list item"))
            (unless (= (djot--list-item-djot-col first qdepth)
                       (djot--list-item-djot-col second qdepth))
              (user-error "Cannot move list items with differing indentation"))
            (pcase-let* ((`(,a-beg . ,a-end)
                          (djot--list-item-line-bounds first))
                         (`(,b-beg . ,b-end)
                          (djot--list-item-line-bounds second)))
              (unless (and (<= (point-min) a-beg) (<= b-end (point-max)))
                (user-error "List item extends outside the restriction"))
              (when (buffer-narrowed-p)
                (let* ((lower (point-min))
                       (upper (point-max))
                       (w-ok
                        (save-restriction
                          (widen)
                          (when-let*
                              ((wf (save-excursion
                                     (goto-char (plist-get first :beg))
                                     (djot--innermost-list-item t)))
                               (ws (save-excursion
                                     (goto-char (plist-get second :beg))
                                     (djot--innermost-list-item t)))
                               (wfb (djot--list-item-line-bounds wf))
                               (wsb (djot--list-item-line-bounds ws)))
                            (and (<= lower (car wfb) (cdr wfb) upper)
                                 (<= lower (car wsb) (cdr wsb) upper))))))
                  (unless w-ok
                    (user-error "List item extends outside the restriction"))))
              (when (djot--item-unclosed-tail-p b-beg b-end)
                (user-error
                 "Cannot move list item ending in an unclosed block"))
              (let* ((a-text (buffer-substring-no-properties a-beg a-end))
                     (sep (buffer-substring-no-properties a-end b-beg))
                     (b-text (buffer-substring-no-properties b-beg b-end))
                     (ord-spec
                      (when (cl-every
                             (lambda (sib)
                               (when-let* ((op (plist-get sib :open)))
                                 (<= (point-min) (car op)
                                     (cdr op) (point-max))))
                             siblings)
                        (djot--resolve-ordered-list-spec
                         (append siblings nil))))
                     (renumber-spec
                      (when (and ord-spec
                                 (pcase (car ord-spec)
                                   ('num t)
                                   ((or 'lower-roman 'upper-roman)
                                    (<= (+ (cadr ord-spec) (1- n)) 3999))
                                   ('alpha
                                    (<= (+ (cadr ord-spec) (1- n))
                                        (if (<= (cadr ord-spec) ?Z) ?Z ?z)))))
                        ord-spec))
                     (rel (- (point) (if (< direction 0) b-beg a-beg)))
                     (new-pos (+ (if (< direction 0)
                                     a-beg
                                   (+ a-beg (length b-text) (length sep)))
                                 rel))
                     (pt-mark (make-marker)))
                (unwind-protect
                    (progn
                      (atomic-change-group
                        (goto-char a-beg)
                        (delete-region a-beg b-end)
                        (insert b-text sep a-text)
                        (set-marker pt-mark new-pos)
                        (when renumber-spec
                          (goto-char pt-mark)
                          (djot--renumber-list-from
                           (cadr renumber-spec) t nil renumber-spec)))
                      (goto-char pt-mark))
                  (set-marker pt-mark nil))))))))))

(defun djot-move-item-up ()
  "Move the current Djot list item above its previous sibling.
When moving inside a visible ordered list, preserve sequential numbering."
  (interactive "*")
  (djot--move-item -1))

(defun djot-move-item-down ()
  "Move the current Djot list item below its next sibling.
When moving inside a visible ordered list, preserve sequential numbering."
  (interactive "*")
  (djot--move-item 1))

;;;; Smart line indentation

(defun djot--list-cont-prefix (item)
  "Compute the continuation line prefix for list ITEM."
  (let* ((open (plist-get item :open))
         (obeg (car open))
         (oend (cdr open)))
    (when (and obeg oend)
      (save-restriction
        (widen)
        (when (<= (point-min) obeg oend (point-max))
          (save-excursion
            (goto-char obeg)
            (let* ((ibol (line-beginning-position))
                   (ieol (djot--logical-eol))
                   (text-start
                    (progn
                      (goto-char oend)
                      (skip-chars-forward " \t" ieol)
                      (if (< (point) ieol)
                          (point)
                        nil)))
                   (first-prefix
                    (if text-start
                        (buffer-substring-no-properties ibol text-start)
                      (concat (buffer-substring-no-properties ibol oend)
                              " "))))
              (djot--block-cont-prefix first-prefix))))))))

(defun djot--blockquote-cont-prefix (bq)
  "Compute the continuation line prefix for blockquote node BQ."
  (save-restriction
    (widen)
    (save-excursion
      (let* ((body-beg (djot--block-body-beg bq))
             (bol (progn (goto-char body-beg) (line-beginning-position)))
             (leol (djot--logical-eol))
             (after-gt (min leol (1+ body-beg))))
        (when (and (< after-gt leol) (djot--hspace-p (char-after after-gt)))
          (setq after-gt (1+ after-gt)))
        (let ((pre (djot--block-cont-prefix
                    (buffer-substring-no-properties bol after-gt))))
          (if (string-suffix-p ">" pre)
              (concat pre " ")
            pre))))))

(defun djot--indent-path-info (pos)
  "Analyze `djot-source-path-at-point' at POS for indentation.
Return `(BLOCKED OWNER QDEPTH)' where OWNER is the innermost enclosing
`list-item' or `blockquote' container not reset by a `footnote-definition'."
  (save-restriction
    (widen)
    (let ((btype (plist-get (save-excursion
                              (goto-char pos)
                              (djot-block-at-point))
                            :type)))
      (if (not (memq btype '(list blockquote div footnote-definition)))
          '(t nil 0)
        (let ((path (save-excursion
                      (goto-char pos)
                      (djot-source-path-at-point)))
              blocked owner (qdepth 0))
          (dolist (entry path)
            (let ((type (plist-get entry :type)))
              (cond
               ((memq type '(code-block raw-block table heading
                             thematic-break link-definition
                             attributes comment))
                (setq blocked t))
               ((eq type 'blockquote)
                (setq qdepth (1+ qdepth)
                      owner entry))
               ((eq type 'list-item)
                (setq owner entry))
               ((eq type 'footnote-definition)
                (setq owner nil)))))
          (list blocked owner qdepth))))))

(defun djot--indent-from-path (info bol leol blank)
  "Compute `(PREFIX . QDEPTH)' from path INFO on line BOL..LEOL.
When BLANK is non-nil, INFO comes from the preceding line at BOL."
  (pcase-let ((`(,blocked ,owner ,qdepth) info))
    (unless blocked
      (pcase (plist-get owner :type)
        ('list-item
         (let ((obeg (car (plist-get owner :open))))
           (when (or blank (not (and obeg (<= bol obeg leol))))
             (when-let* ((pre (djot--list-cont-prefix owner)))
               (cons pre qdepth)))))
        ('blockquote
         (if blank
             (cons (djot--blockquote-cont-prefix owner) qdepth)
           (let ((bq-bol (save-restriction
                           (widen)
                           (save-excursion
                             (goto-char (djot--block-body-beg owner))
                             (line-beginning-position)))))
             (when (> bol bq-bol)
               (cons (djot--blockquote-cont-prefix owner) qdepth)))))))))

(defun djot--quote-only-line-p (bol leol)
  "Return non-nil when BOL..LEOL has only spaces/tabs and `>' markers."
  (save-excursion
    (goto-char (car (djot--skip-quote-prefix bol leol most-positive-fixnum t)))
    (skip-chars-forward " \t" leol)
    (= (point) leol)))

(defun djot--line-inside-restriction-p (pos lower upper)
  "Return non-nil when widened line containing POS fits in LOWER..UPPER."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char pos)
      (<= lower (line-beginning-position) (djot--logical-eol) upper))))

(defun djot--indent-target ()
  "Return `(PREFIX . QDEPTH)' for the current line's indentation, or nil."
  (let* ((bol (line-beginning-position))
         (leol (djot--logical-eol))
         (narrowed (buffer-narrowed-p))
         (lower (point-min))
         (upper (point-max)))
    (when (or (not narrowed)
              (djot--line-inside-restriction-p bol lower upper))
      (let ((blank (save-excursion
                     (goto-char bol)
                     (skip-chars-forward " \t" leol)
                     (= (point) leol))))
        (if blank
            (when (> bol lower)
              (save-excursion
                (goto-char bol)
                (forward-line -1)
                (let ((pbol (line-beginning-position))
                      (peol (djot--logical-eol)))
                  (when (and (or (not narrowed)
                                 (djot--line-inside-restriction-p
                                  pbol lower upper))
                             (not (djot--quote-only-line-p pbol peol)))
                    (djot--indent-from-path
                     (djot--indent-path-info
                      (djot--line-content-probe pbol peol))
                     pbol peol t)))))
          (unless (djot--quote-only-line-p bol leol)
            (djot--indent-from-path
             (djot--indent-path-info (djot--line-content-probe bol leol))
             bol leol nil)))))))

(defun djot--indent-line ()
  "Indent the current line for Djot list or blockquote continuations.
Return `noindent' on lines that do not continue a list item or
blockquote."
  (save-match-data
    (let ((target (djot--indent-target)))
      (if (null target)
          'noindent
        (pcase-let* ((`(,prefix . ,qdepth) target)
                     (bol (line-beginning-position))
                     (leol (djot--logical-eol))
                     (cur-end (save-excursion
                                (goto-char bol)
                                (djot--skip-quote-prefixes qdepth leol)
                                (skip-chars-forward " \t" leol)
                                (point)))
                     (cur (buffer-substring-no-properties bol cur-end)))
          (if (equal cur prefix)
              (when (< (point) cur-end)
                (goto-char cur-end))
            (barf-if-buffer-read-only)
            (let ((from-end (and (> (point) cur-end)
                                 (- (point-max) (point)))))
              (atomic-change-group
                (delete-region bol cur-end)
                (goto-char bol)
                (insert prefix))
              (if from-end
                  (goto-char (- (point-max) from-end))
                (goto-char (+ bol (length prefix))))))
          nil)))))

;;;; Pipe table editing

(cl-defstruct (djot--trow (:constructor djot--make-trow))
  "One physical pipe row in a Djot table."
  bol eol prefix kind pipes cells)

(cl-defstruct (djot--tctx (:constructor djot--make-tctx))
  "Parsed editing context for a Djot pipe table."
  rows cur-row cur-col ncols first-bol last-eol)

(defun djot--table-pipe-positions (line start end)
  "Return pipe offsets from opening pipe at (1- START) through END in LINE.
Skip escaped characters and verbatim backtick spans using
`djot--table-code-end'.  Return nil if the pipe at END is not visible."
  (let ((i start)
        (pipes (list (1- start))))
    (while (and i (<= i end))
      (let* ((hit (string-match-p "[\\`|]" line i))
             (ch (aref line hit)))
        (cond
         ((= ch ?|)
          (push hit pipes)
          (setq i (1+ hit)))
         ((= ch ?`)
          (setq i (djot--table-code-end line hit end)))
         ((= (1+ hit) end) (setq i nil))
         (t (setq i (+ hit 2))))))
    (and i (nreverse pipes))))

(defun djot--table-parse-line (start)
  "Read a physical pipe row starting at START after any container marker."
  (save-excursion
    (goto-char start)
    (let* ((bol (line-beginning-position))
           (end (line-end-position))
           (eol (if (and (> end bol)
                         (eq (char-before end) ?\r)
                         (save-restriction (widen) (eq (char-after end) ?\n)))
                    (1- end)
                  end)))
      (skip-chars-forward " \t>" eol)
      (when-let* ((beg (point))
                  (_ (and (< beg eol) (eq (char-after) ?|)))
                  (line (buffer-substring-no-properties beg eol))
                  (last (djot--table-final-pipe line 1 (length line)))
                  (pipes (djot--table-pipe-positions line 1 last)))
        (let ((sep (and (memq (aref line 1) '(?- ?:))
                        (djot--table-separator-alignments line 1 last)))
              (rest pipes) cells)
          (unless sep
            (while (cdr rest)
              (push (djot--slice-table-cell line (1+ (car rest)) (cadr rest))
                    cells)
              (setq rest (cdr rest))))
          (djot--make-trow
           :bol bol :eol eol :prefix (buffer-substring-no-properties bol beg)
           :kind (if sep 'sep 'row) :cells (or sep (nreverse cells))
           :pipes (mapcar (lambda (p) (+ beg p)) pipes)))))))

(defun djot--table-col-at (pos pipes ncols)
  "Return the 0-based column index of POS relative to PIPES within NCOLS."
  (let ((col 0)
        (p pipes))
    (while (and (cdr p) (> pos (cadr p)))
      (setq col (1+ col)
            p (cdr p)))
    (min col (max 0 (1- ncols)))))

(defun djot--table-rows (table)
  "Collect the contiguous physical rows of TABLE, including separators."
  (save-excursion
    (goto-char (djot--block-body-beg table))
    (let ((limit (plist-get table :end)) rows)
      ;; The table also owns its caption, which can continue with pipes.
      (while-let ((_ (< (point) limit))
                  (row (djot--table-parse-line (point))))
        (push row rows)
        (forward-line 1))
      (vconcat (nreverse rows)))))

(defun djot--table-on-line (row-only)
  "Find a table on this line, requiring a pipe by point for ROW-ONLY."
  (save-excursion
    (let* ((bol (line-beginning-position))
           (leol (djot--logical-eol))
           (probe (djot--line-probe-pos bol leol))
           (cprobe (djot--line-content-probe bol leol))
           (pos (max probe (min (point) (max bol (1- leol))))))
      ;; On a list or footnote opener, leave the marker prefix to those
      ;; commands and look inside the table only once point reaches `|'.
      (unless (and row-only (< (point) cprobe) (< probe cprobe))
        (when (or (not row-only) (eq (char-after cprobe) ?|))
          (goto-char (if (eq (char-after cprobe) ?|) cprobe pos))
          (cl-find 'table (djot-source-path-at-point)
                   :key (lambda (row) (plist-get row :type))))))))

(defvar-local djot--table-context-memo nil
  "Single-slot memo `[BUF TICK POS PMIN PMAX REQ TCTX]' for tables.")

(defun djot--table-context (&optional require-row)
  "Return a `djot--tctx' at point, or nil outside a complete Djot table.
With REQUIRE-ROW, return nil unless point lies on an actual pipe row."
  (let* ((tick (buffer-chars-modified-tick))
         (pt (point))
         (lo (point-min))
         (hi (point-max))
         (req (not (null require-row)))
         (memo djot--table-context-memo))
    (if (and (vectorp memo)
             (eq (aref memo 0) (current-buffer))
             (eql (aref memo 1) tick)
             (eql (aref memo 2) pt)
             (eql (aref memo 3) lo)
             (eql (aref memo 4) hi)
             (or (eq (aref memo 5) req)
                 (and (not req) (aref memo 6))))
        (aref memo 6)
      (let ((res
             (save-match-data
               (save-restriction
                 (widen)
                 (when-let* ((table (djot--table-on-line req))
                             (rows (djot--table-rows table))
                             (n (length rows))
                             (_ (> n 0))
                             (first (djot--trow-bol (aref rows 0)))
                             (last (djot--trow-eol (aref rows (1- n))))
                             (_ (<= lo first last hi)))
                   (let ((ncols 1) cur)
                     (dotimes (i n)
                       (let* ((row (aref rows i))
                              (eol (djot--trow-eol row))
                              (phys-eol (if (and (< eol (point-max))
                                                 (eq (char-after eol) ?\r)
                                                 (eq (char-after (1+ eol))
                                                     ?\n))
                                            (1+ eol)
                                          eol)))
                         (setq ncols
                               (max ncols (length (djot--trow-cells row))))
                         (when (<= (djot--trow-bol row) pt phys-eol)
                           (setq cur i))))
                     (when (or cur (not req))
                       (djot--make-tctx
                        :rows rows :cur-row cur :ncols ncols
                        :first-bol first :last-eol last
                        :cur-col (and cur
                                      (djot--table-col-at
                                       (min pt
                                            (djot--trow-eol (aref rows cur)))
                                       (djot--trow-pipes (aref rows cur))
                                       ncols))))))))))
        (setq djot--table-context-memo
              (vector (current-buffer) tick pt lo hi req res))
        res))))

(defun djot--table-row-at-point-p ()
  "Return non-nil when point is on a Djot pipe table row."
  (not (null (djot--table-context t))))

(defun djot--table-pad-cells (cells ncols fill)
  "Return a fresh list of length NCOLS from CELLS padded with FILL."
  (let ((tail cells)
        out)
    (dotimes (_ ncols)
      (if tail
          (progn
            (push (car tail) out)
            (setq tail (cdr tail)))
        (push fill out)))
    (nreverse out)))

(defun djot--table-format-sep-cell (align width)
  "Format a Djot separator cell for ALIGN and content display WIDTH."
  (pcase align
    ('left   (concat ":" (make-string (1+ width) ?-)))
    ('right  (concat (make-string (1+ width) ?-) ":"))
    ('center (concat ":" (make-string width ?-) ":"))
    (_       (make-string (+ width 2) ?-))))

(defun djot--odd-trailing-backslash-p (text)
  "Return non-nil when TEXT ends with an odd number of backslashes."
  (let ((i (1- (length text)))
        (cnt 0))
    (while (and (>= i 0) (eq (aref text i) ?\\))
      (setq cnt (1+ cnt)
            i (1- i)))
    (= (logand cnt 1) 1)))

(defun djot--table-format-data-cell (text align width)
  "Format a Djot data cell TEXT for ALIGN and column display WIDTH."
  (let* ((pad (max 0 (- width (string-width text))))
         (trail (if (djot--odd-trailing-backslash-p text) "\t" " ")))
    (pcase align
      ('right (concat " " (make-string pad ?\s) text trail))
      ('center (let* ((lp (/ pad 2))
                      (rp (- pad lp)))
                 (concat " " (make-string lp ?\s) text trail
                         (make-string rp ?\s))))
      (_ (concat " " text trail (make-string pad ?\s))))))

(defun djot--table-row-prefix (ctx i)
  "Keep container prefixes at physical row I of CTX when rows move."
  (let* ((old (djot--tctx-rows ctx))
         (len (length old)))
    (cond
     ((< i len) (djot--trow-prefix (aref old i)))
     ((> len 1) (djot--trow-prefix (aref old (1- len))))
     (t (djot--block-cont-prefix (djot--trow-prefix (aref old 0)))))))

(defun djot--table-render (rows ncols ctx newline)
  "Render ROWS with NCOLS using prefixes from CTX and separator NEWLINE."
  (let ((widths (make-vector ncols 1))
        (n (length rows)))
    (dotimes (i n)
      (let ((row (aref rows i)))
        (unless (eq (djot--trow-kind row) 'sep)
          (let ((cells (djot--trow-cells row))
                (c 0))
            (while (and cells (< c ncols))
              (let ((w (string-width (car cells))))
                (when (> w (aref widths c))
                  (setf (aref widths c) w)))
              (setq cells (cdr cells)
                    c (1+ c)))))))
    (let ((body-aligns (make-vector ncols 'default))
          lines)
      (dotimes (i n)
        (let* ((row (aref rows i))
               (kind (djot--trow-kind row))
               parts)
          (if (eq kind 'sep)
              (let ((cells (djot--trow-cells row)))
                (dotimes (c ncols)
                  (let ((a (if cells (car cells) 'default)))
                    (setf (aref body-aligns c) a)
                    (push (djot--table-format-sep-cell a (aref widths c))
                          parts)
                    (when cells (setq cells (cdr cells))))))
            (let ((aligns body-aligns))
              (when (and (< (1+ i) n)
                         (eq (djot--trow-kind (aref rows (1+ i))) 'sep))
                (let ((j (1+ i)))
                  (while (and (< (1+ j) n)
                              (eq (djot--trow-kind (aref rows (1+ j))) 'sep))
                    (setq j (1+ j)))
                  (setq aligns (make-vector ncols 'default))
                  (let ((scells (djot--trow-cells (aref rows j)))
                        (c 0))
                    (while (and scells (< c ncols))
                      (setf (aref aligns c) (car scells))
                      (setq scells (cdr scells)
                            c (1+ c))))))
              (let ((cells (djot--trow-cells row)))
                (dotimes (c ncols)
                  (push (djot--table-format-data-cell
                         (if cells (car cells) "")
                         (aref aligns c)
                         (aref widths c))
                        parts)
                  (when cells (setq cells (cdr cells)))))))
          (push (concat (djot--table-row-prefix ctx i) "|"
                        (mapconcat #'identity (nreverse parts) "|") "|")
                lines)))
      (mapconcat #'identity (nreverse lines) newline))))

(defun djot--table-cell-offset (row col pos)
  "Return POS's offset inside trimmed content of COL in ROW, or 0."
  (let ((pipes (djot--trow-pipes row)))
    (if (or (eq (djot--trow-kind row) 'sep)
            (>= (1+ col) (length pipes)))
        0
      (let* ((p0 (nth col pipes))
             (p1 (nth (1+ col) pipes))
             (text (or (nth col (djot--trow-cells row)) ""))
             (tbeg (save-excursion
                     (goto-char (1+ p0))
                     (skip-chars-forward " \t" p1)
                     (point))))
        (max 0 (min (length text) (- pos tbeg)))))))

(defun djot--table-goto-cell (ctx row-idx col-idx &optional offset)
  "Move point to cell (ROW-IDX, COL-IDX) of CTX.
When OFFSET is non-nil, advance OFFSET characters into the cell text."
  (save-match-data
    (goto-char (djot--tctx-first-bol ctx))
    (forward-line row-idx)
    (let* ((prefix (djot--table-row-prefix ctx row-idx))
           (row (djot--table-parse-line (+ (point) (length prefix)))))
      (when row
        (let* ((pipes (djot--trow-pipes row))
               (c (min col-idx (max 0 (- (length pipes) 2))))
               (p0 (nth c pipes))
               (p1 (nth (1+ c) pipes)))
          (if (eq (djot--trow-kind row) 'sep)
              (goto-char (1+ p0))
            (goto-char (1+ p0))
            (skip-chars-forward " \t" p1)
            (if (< (point) p1)
                (when (and offset (> offset 0))
                  (goto-char (min p1 (+ (point) offset))))
              (goto-char (min (+ p0 2) p1))))
          (when (djot--fold-reveal-point)
            (setq djot--fold-global-state nil)))))))

(defun djot--table-writable-p (beg end)
  "Return non-nil when BEG..END can be modified without read-only errors."
  (or inhibit-read-only
      (and (not buffer-read-only)
           (let ((pos beg)
                 (ok t))
             (when (and (> beg (point-min))
                        (get-text-property (1- beg) 'read-only)
                        (let ((rs (get-text-property
                                   (1- beg) 'rear-nonsticky)))
                          (not (or (eq rs t) (memq 'read-only rs)))))
               (setq ok nil))
             (while (and ok (< pos end))
               (if (get-text-property pos 'read-only)
                   (setq ok nil)
                 (setq pos (next-single-property-change
                            pos 'read-only nil end))))
             (and ok
                  (not (cl-some (lambda (ov) (overlay-get ov 'read-only))
                                (overlays-in beg end))))))))

(defun djot--table-apply (first-bol last-eol new-text)
  "Replace FIRST-BOL..LAST-EOL with NEW-TEXT when different."
  (let ((old-text (buffer-substring-no-properties first-bol last-eol)))
    (unless (equal old-text new-text)
      (barf-if-buffer-read-only)
      (save-excursion
        (atomic-change-group
          (goto-char first-bol)
          (delete-region first-bol last-eol)
          (insert new-text)))
      (when (djot--fold-reveal-range
             first-bol (+ first-bol (length new-text)))
        (setq djot--fold-global-state nil)))))

(defun djot--table-require-context (&optional require-row)
  "Return `djot--tctx' at point or signal a user error.
REQUIRE-ROW is forwarded to `djot--table-context'."
  (or (djot--table-context require-row)
      (user-error (if require-row
                      "Point is not on a Djot table row"
                    "No Djot pipe table at point"))))

(defun djot--table-commit
    (ctx rows ncols target-row target-col &optional offset)
  "Render ROWS (NCOLS) into CTX, apply edits, and move to TARGET-ROW/COL.
When TARGET-ROW or TARGET-COL is nil, skip moving point.  Pass OFFSET to
`djot--table-goto-cell'."
  (let* ((first-bol (djot--tctx-first-bol ctx))
         (last-eol (djot--tctx-last-eol ctx))
         (nl (save-restriction (widen) (djot--line-ending-at first-bol))))
    (djot--table-apply
     first-bol last-eol
     (djot--table-render rows ncols ctx nl))
    (when (and target-row target-col)
      (djot--table-goto-cell ctx target-row target-col offset))))

(defun djot--table-map-rows (rows ncols fn)
  "Transform each padded row in ROWS (width NCOLS) with FN.
FN receives `(PADDED FILL)' and returns the replacement cell list."
  (vconcat
   (mapcar
    (lambda (row)
      (let* ((fill (if (eq (djot--trow-kind row) 'sep) 'default ""))
             (padded (djot--table-pad-cells
                      (djot--trow-cells row) ncols fill)))
        (djot--make-trow :kind (djot--trow-kind row)
                         :cells (funcall fn padded fill))))
    rows)))

(defun djot-table-align ()
  "Align columns and separator rows of the Djot pipe table at point."
  (interactive "*")
  (barf-if-buffer-read-only)
  (let* ((ctx (djot--table-require-context))
         (rows (djot--tctx-rows ctx))
         (cur-row (djot--tctx-cur-row ctx))
         (cur-col (djot--tctx-cur-col ctx))
         (offset (and cur-row cur-col
                      (djot--table-cell-offset
                       (aref rows cur-row) cur-col (point)))))
    (djot--table-commit
     ctx rows (djot--tctx-ncols ctx) cur-row cur-col offset)))

(defun djot-table-next-cell ()
  "Move to the next data cell in the Djot pipe table at point.
Align the table first when writable, skip separator rows, and append a
new row when advancing past the last cell."
  (interactive)
  (let* ((ctx (djot--table-require-context t))
         (rows (djot--tctx-rows ctx))
         (ncols (djot--tctx-ncols ctx))
         (nrows (length rows))
         (writable (djot--table-writable-p
                    (djot--tctx-first-bol ctx)
                    (djot--tctx-last-eol ctx)))
         (nr (djot--tctx-cur-row ctx))
         (nc (1+ (djot--tctx-cur-col ctx)))
         (row-cols (if writable
                       ncols
                     (max 1 (1- (length (djot--trow-pipes
                                         (aref rows nr))))))))
    (when (>= nc row-cols)
      (setq nr (1+ nr) nc 0))
    (while (and (< nr nrows)
                (eq (djot--trow-kind (aref rows nr)) 'sep))
      (setq nr (1+ nr) nc 0))
    (if (< nr nrows)
        (if writable
            (djot--table-commit ctx rows ncols nr nc)
          (djot--table-goto-cell ctx nr nc))
      (unless writable
        (user-error "End of Djot table"))
      (let* ((blank (djot--make-trow
                     :kind 'row
                     :cells (make-list ncols "")))
             (extended (vconcat rows (vector blank))))
        (djot--table-commit ctx extended ncols nrows 0)))))

(defun djot-table-previous-cell ()
  "Move to the previous data cell in the Djot pipe table at point.
Align the table first when writable and skip separator rows."
  (interactive)
  (let* ((ctx (djot--table-require-context t))
         (rows (djot--tctx-rows ctx))
         (ncols (djot--tctx-ncols ctx))
         (writable (djot--table-writable-p
                    (djot--tctx-first-bol ctx)
                    (djot--tctx-last-eol ctx)))
         (pr (djot--tctx-cur-row ctx))
         (pc (1- (djot--tctx-cur-col ctx))))
    (when (< pc 0)
      (setq pr (1- pr))
      (while (and (>= pr 0)
                  (eq (djot--trow-kind (aref rows pr)) 'sep))
        (setq pr (1- pr)))
      (when (>= pr 0)
        (setq pc (if writable
                     (1- ncols)
                   (max 0 (- (length (djot--trow-pipes (aref rows pr)))
                             2))))))
    (while (and (>= pr 0)
                (eq (djot--trow-kind (aref rows pr)) 'sep))
      (setq pr (1- pr)))
    (when (< pr 0)
      (user-error "Beginning of Djot table"))
    (if writable
        (djot--table-commit ctx rows ncols pr pc)
      (djot--table-goto-cell ctx pr pc))))

(defun djot-table-insert-row (&optional above)
  "Insert an empty row below the current Djot pipe table row.
With prefix argument ABOVE, insert the new row above the current row.
Inserting below a header row skips its separator row; inserting above
a separator row signals a `user-error'."
  (interactive "*P")
  (barf-if-buffer-read-only)
  (let* ((ctx (djot--table-require-context t))
         (rows (djot--tctx-rows ctx))
         (nrows (length rows))
         (ncols (djot--tctx-ncols ctx))
         (cur (djot--tctx-cur-row ctx))
         (idx (if above cur (1+ cur))))
    (when (and above (eq (djot--trow-kind (aref rows cur)) 'sep))
      (user-error "Cannot insert a row above a table separator"))
    (unless above
      (while (and (< idx nrows)
                  (eq (djot--trow-kind (aref rows idx)) 'sep))
        (setq idx (1+ idx))))
    (let* ((blank (djot--make-trow
                   :kind 'row
                   :cells (make-list ncols "")))
           (new-rows (vconcat (cl-subseq rows 0 idx)
                              (vector blank)
                              (cl-subseq rows idx))))
      (djot--table-commit ctx new-rows ncols idx 0))))

(defun djot-table-delete-row ()
  "Delete the current data row of the Djot pipe table at point.
Refuse to delete separator rows, the sole header row above a separator,
or the only remaining data row."
  (interactive "*")
  (barf-if-buffer-read-only)
  (let* ((ctx (djot--table-require-context t))
         (rows (djot--tctx-rows ctx))
         (cur-row (djot--tctx-cur-row ctx))
         (nrows (length rows))
         (kind (djot--trow-kind (aref rows cur-row))))
    (when (eq kind 'sep)
      (user-error "Cannot delete a table separator row"))
    (when (and (< (1+ cur-row) nrows)
               (eq (djot--trow-kind (aref rows (1+ cur-row))) 'sep))
      (user-error "Cannot delete a table header row"))
    (when (or (= nrows 1)
              (= 1 (cl-count 'row rows :key #'djot--trow-kind)))
      (user-error "Cannot delete the only data row of a table"))
    (let* ((new-rows (vconcat (cl-subseq rows 0 cur-row)
                              (cl-subseq rows (1+ cur-row))))
           (new-n (length new-rows))
           (target (min cur-row (1- new-n))))
      (while (and (< target new-n)
                  (eq (djot--trow-kind (aref new-rows target)) 'sep))
        (setq target (1+ target)))
      (when (>= target new-n)
        (setq target (1- (min cur-row new-n)))
        (while (and (>= target 0)
                    (eq (djot--trow-kind (aref new-rows target)) 'sep))
          (setq target (1- target))))
      (djot--table-commit
       ctx new-rows (djot--tctx-ncols ctx)
       target (djot--tctx-cur-col ctx)))))

(defun djot-table-insert-column (&optional before)
  "Insert an empty column to the right of the current Djot table column.
With prefix argument BEFORE, insert the new column to the left."
  (interactive "*P")
  (barf-if-buffer-read-only)
  (let* ((ctx (djot--table-require-context t))
         (cur-col (djot--tctx-cur-col ctx))
         (ncols (djot--tctx-ncols ctx))
         (idx (if before cur-col (1+ cur-col)))
         (new-rows (djot--table-map-rows
                    (djot--tctx-rows ctx) ncols
                    (lambda (padded fill)
                      (append (cl-subseq padded 0 idx)
                              (list fill)
                              (cl-subseq padded idx))))))
    (djot--table-commit
     ctx new-rows (1+ ncols) (djot--tctx-cur-row ctx) idx)))

(defun djot-table-delete-column ()
  "Delete the current column from the Djot pipe table at point."
  (interactive "*")
  (barf-if-buffer-read-only)
  (let* ((ctx (djot--table-require-context t))
         (cur-col (djot--tctx-cur-col ctx))
         (ncols (djot--tctx-ncols ctx)))
    (when (<= ncols 1)
      (user-error "Cannot delete the only column of a table"))
    (let* ((new-ncols (1- ncols))
           (new-rows (djot--table-map-rows
                      (djot--tctx-rows ctx) ncols
                      (lambda (padded _fill)
                        (append (cl-subseq padded 0 cur-col)
                                (cl-subseq padded (1+ cur-col)))))))
      (djot--table-commit
       ctx new-rows new-ncols
       (djot--tctx-cur-row ctx) (min cur-col (1- new-ncols))))))

(defun djot--table-move-row (direction)
  "Move the current Djot pipe table row in DIRECTION (-1 up, 1 down)."
  (barf-if-buffer-read-only)
  (let* ((ctx (djot--table-require-context t))
         (rows (djot--tctx-rows ctx))
         (cur-row (djot--tctx-cur-row ctx))
         (cur-col (djot--tctx-cur-col ctx))
         (target (+ cur-row direction)))
    (when (eq (djot--trow-kind (aref rows cur-row)) 'sep)
      (user-error "Cannot move a table separator row"))
    (when (or (< target 0) (>= target (length rows))
              (eq (djot--trow-kind (aref rows target)) 'sep)
              (and (< (1+ cur-row) (length rows))
                   (eq (djot--trow-kind (aref rows (1+ cur-row))) 'sep))
              (and (< (1+ target) (length rows))
                   (eq (djot--trow-kind (aref rows (1+ target))) 'sep)))
      (user-error "Cannot move table row past header or boundary"))
    (let ((offset (djot--table-cell-offset
                   (aref rows cur-row) cur-col (point)))
          (swapped (copy-sequence rows)))
      (aset swapped cur-row (aref rows target))
      (aset swapped target (aref rows cur-row))
      (djot--table-commit
       ctx swapped (djot--tctx-ncols ctx) target cur-col offset))))

(defun djot-table-move-row-up ()
  "Move the current Djot pipe table row up one line."
  (interactive "*")
  (djot--table-move-row -1))

(defun djot-table-move-row-down ()
  "Move the current Djot pipe table row down one line."
  (interactive "*")
  (djot--table-move-row 1))

(defun djot--table-move-column (direction)
  "Move the current Djot pipe table column in DIRECTION (-1 left, 1 right)."
  (barf-if-buffer-read-only)
  (let* ((ctx (djot--table-require-context t))
         (rows (djot--tctx-rows ctx))
         (cur-row (djot--tctx-cur-row ctx))
         (cur-col (djot--tctx-cur-col ctx))
         (ncols (djot--tctx-ncols ctx))
         (target (+ cur-col direction)))
    (when (or (< target 0) (>= target ncols))
      (user-error "Cannot move table column past boundary"))
    (let ((offset (djot--table-cell-offset
                   (aref rows cur-row) cur-col (point)))
          (new-rows (djot--table-map-rows
                     rows ncols
                     (lambda (padded _fill)
                       (let* ((vec (vconcat padded))
                              (tmp (aref vec cur-col)))
                         (aset vec cur-col (aref vec target))
                         (aset vec target tmp)
                         (append vec nil))))))
      (djot--table-commit ctx new-rows ncols cur-row target offset))))

(defun djot-table-move-column-left ()
  "Move the current Djot pipe table column one position to the left."
  (interactive "*")
  (djot--table-move-column -1))

(defun djot-table-move-column-right ()
  "Move the current Djot pipe table column one position to the right."
  (interactive "*")
  (djot--table-move-column 1))

;;;; Dedicated code block editing

(cl-defstruct (djot--src-session (:constructor djot--make-src-session))
  "Active edit session linking a Djot code block and its edit buffer."
  source edit-buf overlay
  open-mark body-beg body-end close-mark
  fence-char fence-len close-len need-open-nl final-nl
  line-prefix ws-prefix quote-prefix qdepth indent newline body-text
  source-tick window-config)

(defvar-local djot--src-edit-sessions nil
  "List of active `djot--src-session' records owned by this Djot buffer.")

(defvar-local djot--src-edit-session nil
  "The `djot--src-session' associated with this dedicated edit buffer.")
(put 'djot--src-edit-session 'permanent-local t)

(defvar-keymap djot-src-edit-mode-map
  :doc "Keymap for `djot-src-edit-mode'."
  "C-c '"   #'djot-src-edit-exit
  "C-c C-c" #'djot-src-edit-exit
  "C-c C-k" #'djot-src-edit-abort
  "C-x C-s" #'djot-src-edit-save)

(define-minor-mode djot-src-edit-mode
  "Minor mode active in a dedicated Djot code block edit buffer."
  :lighter (:eval (and (djot--src-edit-owned-session) " Djot-Src"))
  :keymap djot-src-edit-mode-map)
(put 'djot-src-edit-mode 'permanent-local t)

(defun djot--src-edit-owned-session ()
  "Return the active edit session owned by the current edit buffer."
  (and djot--src-edit-session
       (eq (djot--src-session-edit-buf djot--src-edit-session)
           (current-buffer))
       djot--src-edit-session))

(defun djot--src-edit-clear-overlays ()
  "Delete all `djot-src-edit' overlays in the current buffer."
  (save-restriction
    (widen)
    (dolist (ov (overlays-in (point-min) (point-max)))
      (when (overlay-get ov 'djot-src-edit)
        (delete-overlay ov)))))

(defun djot--src-edit-detach (session)
  "Release overlays, markers and source registration for SESSION."
  (when-let* ((ov (djot--src-session-overlay session)))
    (delete-overlay ov)
    (setf (djot--src-session-overlay session) nil))
  (dolist (m (list (djot--src-session-open-mark session)
                   (djot--src-session-body-beg session)
                   (djot--src-session-body-end session)
                   (djot--src-session-close-mark session)))
    (when (markerp m) (set-marker m nil)))
  (let ((src (djot--src-session-source session)))
    (when (buffer-live-p src)
      (with-current-buffer src
        (setq djot--src-edit-sessions
              (delq session djot--src-edit-sessions))))))

(defun djot--src-edit-kill-hook ()
  "Clean up source markers and overlays when killing an edit buffer."
  (when-let* ((session (djot--src-edit-owned-session)))
    (djot--src-edit-detach session))
  (setq djot--src-edit-session nil))

(defun djot--src-edit-detach-clone ()
  "Detach copied edit-session state in a cloned edit buffer."
  (remove-hook 'kill-buffer-hook #'djot--src-edit-kill-hook t)
  (remove-hook 'clone-indirect-buffer-hook #'djot--src-edit-detach-clone t)
  (remove-hook 'clone-buffer-hook #'djot--src-edit-detach-clone t)
  (setq djot--src-edit-session nil)
  (when djot-src-edit-mode
    (djot-src-edit-mode -1))
  (kill-local-variable 'header-line-format))

(defun djot--src-edit-line-info (open-beg)
  "Return (CONTINUATION WS-PREFIX BLANK QDEPTH INDENT) for OPEN-BEG."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char open-beg)
      (let* ((bol (line-beginning-position))
             (prefix (djot--block-cont-prefix
                      (buffer-substring-no-properties bol open-beg)))
             (blank (string-trim-right prefix "[ \t]+"))
             (depth (cl-count ?> blank))
             (blen (length blank))
             (ws-prefix (if (and (> depth 0)
                                 (< blen (length prefix))
                                 (eq (aref prefix blen) ?\t))
                            (let ((copy (copy-sequence prefix)))
                              (aset copy blen ?\s)
                              copy)
                          prefix))
             (after (if (zerop depth) 0 (1+ blen))))
        (list prefix ws-prefix blank depth
              (max 0 (- (length prefix) after)))))))

(defun djot--src-edit-line-body-beg (bol leol qdepth indent)
  "Return position after QDEPTH quotes and INDENT hspaces on BOL..LEOL."
  (let ((cstart (car (djot--skip-quote-prefix bol leol qdepth t)))
        (rem indent))
    (while (and (> rem 0) (< cstart leol)
                (djot--hspace-p (char-after cstart)))
      (setq cstart (1+ cstart)
            rem (1- rem)))
    cstart))

(defun djot--src-edit-select-mode (lang)
  "Activate an appropriate major mode for LANG in the current edit buffer."
  (let ((modes (djot--code-block-modes lang))
        (treesit-auto-install-grammar nil)
        (activated nil))
    (while (and modes (not activated))
      (let ((mode (pop modes)))
        (setq buffer-read-only nil)
        (condition-case nil
            (progn
              (funcall mode)
              (setq buffer-read-only nil)
              (when (or (eq major-mode 'fundamental-mode)
                        (derived-mode-p 'djot-mode)
                        (not (djot--ts-mode-ready-p mode)))
                (error "Mode %s unsuitable for editing" mode))
              (setq activated t))
          (error nil))))
    (unless activated
      (setq buffer-read-only nil)
      (text-mode)
      (setq buffer-read-only nil))))

(defun djot--src-edit-max-fence-run
    (lines fence-char &optional lf-only had-nl)
  "Return the longest possible closing FENCE-CHAR run in LINES.
When LF-ONLY is non-nil, strip a trailing CR when followed by a line break
or when HAD-NL is non-nil."
  (let ((best 0)
        (rest lines))
    (while rest
      (let* ((raw (pop rest))
             (line (if (and lf-only
                            (or rest had-nl)
                            (string-suffix-p "\r" raw))
                       (substring raw 0 -1)
                     raw)))
        (when-let* ((fence (djot--code-fence-match line))
                    (_ (eq (car fence) fence-char))
                    (_ (string-empty-p (nth 2 fence))))
          (setq best (max best (cadr fence))))))
    best))

(defun djot--src-edit-format-body (text session)
  "Format edited TEXT with SESSION prefixes and return (FORMATTED . MAX-RUN)."
  (let* ((nl (djot--src-session-newline session))
         (lf-only (equal nl "\n"))
         (line-pre (djot--src-session-line-prefix session))
         (ws-pre (djot--src-session-ws-prefix session))
         (quote-pre (djot--src-session-quote-prefix session))
         (final-nl (djot--src-session-final-nl session))
         (fchar (djot--src-session-fence-char session)))
    (if (string-empty-p text)
        (cons "" 0)
      ;; Include any required newline before checking for CRLF closers.
      (let* ((terminated (if (and final-nl (not (string-suffix-p "\n" text)))
                             (concat text "\n")
                           text))
             (norm (if lf-only
                       (string-replace "\r\n" "\n" terminated)
                     terminated))
             (had-nl (string-suffix-p "\n" norm))
             (body (if had-nl (string-remove-suffix "\n" norm) norm))
             (lines (split-string body "\n"))
             (max-run (djot--src-edit-max-fence-run
                       lines fchar lf-only had-nl))
             (same-ws (equal ws-pre line-pre))
             (prefixed
              (mapcar (lambda (line)
                        (cond
                         ((string-empty-p line) quote-pre)
                         ((and (not same-ws)
                               (string-match-p "\\`[ \t]+\\'" line))
                          (concat ws-pre line))
                         (t (concat line-pre line))))
                      lines))
             (joined (mapconcat #'identity prefixed nl)))
        (cons (if had-nl (concat joined nl) joined)
              max-run)))))

(defun djot--src-edit-code-block-at-point ()
  "Find the actual code or raw block, even in a narrowed source buffer."
  (save-restriction
    (widen)
    (save-excursion
      (let* ((bol (line-beginning-position))
             (leol (djot--logical-eol))
             (probe (djot--line-content-probe bol leol))
             (trim-eol (save-excursion
                         (goto-char leol)
                         (skip-chars-backward " \t" probe)
                         (point)))
             (pos (if (> trim-eol probe)
                      (max probe (min (point) (1- trim-eol)))
                    probe)))
        (goto-char pos)
        (cl-find-if (lambda (row)
                      (memq (plist-get row :type) '(code-block raw-block)))
                    (djot-source-path-at-point))))))

(defun djot--src-edit-body-end (cb qdepth)
  "Return the body end of code block CB under QDEPTH quote markers."
  (save-restriction
    (widen)
    (save-excursion
      (if-let* ((close (plist-get cb :close)))
          (progn (goto-char (car close)) (line-beginning-position))
        ;; Child source ranges omit trailing whitespace.  Each quoted
        ;; line has a marker, but lists and notes retain bare blank lines.
        (goto-char (plist-get cb :end))
        (if (> qdepth 0)
            (forward-line 1)
          (let ((skip t))
            (while (and skip (not (eobp)))
              (let ((lstart (point))
                    (leol (djot--logical-eol)))
                (skip-chars-forward " \t" leol)
                (if (< (point) leol)
                    (progn
                      (goto-char lstart)
                      (setq skip nil))
                  (forward-line 1)
                  (when (= (point) lstart)
                    (setq skip nil))))))
          (unless (eobp) (beginning-of-line)))
        (point)))))

(defun djot--src-edit-find-existing (open-beg)
  "Return an active unmodified edit session for OPEN-BEG, or nil."
  (let ((tick (buffer-chars-modified-tick)))
    (cl-find-if
     (lambda (s)
       (and (eq (djot--src-session-source s) (current-buffer))
            (buffer-live-p (djot--src-session-edit-buf s))
            (eql (djot--src-session-source-tick s) tick)
            (let ((m (djot--src-session-open-mark s)))
              (and (markerp m) (eq (marker-position m) open-beg)))))
     djot--src-edit-sessions)))

(defun djot--src-edit-setup-buffer
    (edit-buf body-text lang session rel-line rel-char)
  "Initialize EDIT-BUF with BODY-TEXT, LANG mode, SESSION and cursor offset.
REL-LINE and REL-CHAR place point relative to the start of the code body."
  (with-current-buffer edit-buf
    (insert body-text)
    (djot--src-edit-select-mode lang)
    (djot-src-edit-mode 1)
    (setq djot--src-edit-session session)
    (setq-local header-line-format
                (substitute-command-keys
                 (concat
                  "Djot code block: \\[djot-src-edit-exit] finish,"
                  " \\[djot-src-edit-save] write back,"
                  " \\[djot-src-edit-abort] abort")))
    (add-hook 'kill-buffer-hook #'djot--src-edit-kill-hook nil t)
    (add-hook 'clone-indirect-buffer-hook #'djot--src-edit-detach-clone nil t)
    (add-hook 'clone-buffer-hook #'djot--src-edit-detach-clone nil t)
    (goto-char (point-min))
    (forward-line rel-line)
    (goto-char (min (line-end-position)
                    (+ (line-beginning-position) rel-char)))
    (setq buffer-undo-list nil)
    (set-buffer-modified-p nil)))

(defun djot-edit-code-block ()
  "Edit the Djot fenced code or raw block at point in a dedicated buffer.
\\<djot-src-edit-mode-map>Use \\[djot-src-edit-exit] to write changes back
and close, \\[djot-src-edit-save] to write back without closing, or
\\[djot-src-edit-abort] to discard changes."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (pcase-let* ((cb (or (djot--src-edit-code-block-at-point)
                         (user-error "No Djot code block at point")))
                 (open (plist-get cb :open))
                 (close (plist-get cb :close))
                 (open-beg (car open))
                 (open-end (cdr open))
                 (close-beg (car close))
                 (close-end (cdr close))
                 (`(,line-pre ,ws-pre ,quote-pre ,qdepth ,indent)
                  (djot--src-edit-line-info open-beg))
                 (body-end (djot--src-edit-body-end cb qdepth)))
      (unless (and (<= (point-min) open-beg)
                   (<= (or close-end body-end) (point-max)))
        (user-error "Code block extends outside the restriction"))
      (if-let* ((existing (djot--src-edit-find-existing open-beg)))
          (pop-to-buffer (djot--src-session-edit-buf existing))
        (let* ((open-eol (save-excursion
                           (goto-char open-end)
                           (line-end-position)))
               (need-open-nl (and (not close-beg) (>= open-eol (point-max))))
               (body-beg (if need-open-nl (point-max) (1+ open-eol)))
               (nl (save-restriction (widen) (djot--line-ending-at open-end)))
               (fence (djot--code-fence-match
                       (buffer-substring-no-properties open-beg open-end)))
               (raw-lang (or (nth 2 fence) ""))
               (lang (if (and (eq (plist-get cb :type) 'raw-block)
                              (string-prefix-p "=" raw-lang))
                         (substring raw-lang 1)
                       raw-lang))
               (body-text (djot--strip-code-body
                           body-beg body-end qdepth indent))
               (in-body (and (>= (point) body-beg)
                             (if close-beg
                                 (< (point) body-end)
                               (<= (point) body-end))))
               (rel-line (if in-body
                             (count-lines body-beg (line-beginning-position))
                           0))
               (rel-char (if in-body
                             (let* ((bol (line-beginning-position))
                                    (leol (djot--logical-eol))
                                    (cbeg (djot--src-edit-line-body-beg
                                           bol leol qdepth indent)))
                               (max 0 (- (min (point) leol) cbeg)))
                           0))
               (fence-char (or (nth 0 fence) ?\`))
               (close-len (and close-beg
                               (save-excursion
                                 (goto-char close-beg)
                                 (skip-chars-forward
                                  (char-to-string fence-char) close-end))))
               (src-buf (current-buffer))
               (final-nl (or close-beg
                             (save-restriction
                               (widen)
                               (< body-end (point-max)))))
               (ov (make-overlay open-beg (or close-end body-end)))
               (edit-buf (generate-new-buffer
                          (format "*Djot Src %s[%s]*"
                                  (buffer-name src-buf)
                                  (if (string-empty-p lang) "text" lang))))
               (session nil)
               (completed nil))
          (unwind-protect
              (progn
                (setq session
                      (djot--make-src-session
                       :source src-buf :edit-buf edit-buf :overlay ov
                       :open-mark (copy-marker open-beg nil)
                       :body-beg (copy-marker body-beg nil)
                       :body-end (copy-marker body-end t)
                       :close-mark (and close-beg (copy-marker close-beg t))
                       :fence-char fence-char
                       :fence-len (or (nth 1 fence) 3)
                       :close-len close-len
                       :need-open-nl need-open-nl
                       :final-nl final-nl
                       :line-prefix line-pre :ws-prefix ws-pre
                       :quote-prefix quote-pre
                       :qdepth qdepth :indent indent
                       :body-text body-text :newline nl
                       :source-tick (buffer-chars-modified-tick)
                       :window-config (current-window-configuration)))
                (overlay-put ov 'face 'secondary-selection)
                (overlay-put ov 'djot-src-edit t)
                (push session djot--src-edit-sessions)
                (djot--src-edit-setup-buffer
                 edit-buf body-text lang session rel-line rel-char)
                (pop-to-buffer edit-buf)
                (setq completed t))
            (unless completed
              (if session
                  (djot--src-edit-detach session)
                (delete-overlay ov))
              (when (buffer-live-p edit-buf)
                (with-current-buffer edit-buf
                  (setq djot--src-edit-session nil)
                  (set-buffer-modified-p nil))
                (kill-buffer edit-buf)))))))))

(defun djot--src-edit-replace (session text)
  "Apply changed TEXT atomically in the source buffer of SESSION."
  (pcase-let* ((`(,body . ,run) (djot--src-edit-format-body text session))
               (open (djot--src-session-open-mark session))
               (beg (djot--src-session-body-beg session))
               (end (djot--src-session-body-end session))
               (close (djot--src-session-close-mark session))
               (width (djot--src-session-fence-len session))
               (closing (djot--src-session-close-len session))
               (char (djot--src-session-fence-char session))
               (new-width (max width (1+ run)))
               (need-nl (and (djot--src-session-need-open-nl session)
                             (not (string-empty-p body))))
               (open-nl (and need-nl
                             (if (and (equal (djot--src-session-newline
                                              session)
                                             "\n")
                                      (eq (char-before beg) ?\r))
                                 "\r\n"
                               (djot--src-session-newline session))))
               (old-tick (djot--src-session-source-tick session))
               (end-pos (marker-position end))
               (adj-marks nil)
               (ok nil))
    (dolist (s djot--src-edit-sessions)
      (when (and (not (eq s session))
                 (eq (djot--src-session-source s) (current-buffer)))
        (let ((om (djot--src-session-open-mark s)))
          (when (and (markerp om) (eql (marker-position om) end-pos))
            (set-marker-insertion-type om t)
            (push s adj-marks)))))
    (unwind-protect
        (progn
          (atomic-change-group
            (save-excursion
              ;; Grow the closer at its far end.  END and CLOSE advance when
              ;; inserting the body, including when the old body was empty.
              (when (and close (< closing new-width))
                (goto-char (+ close closing))
                (insert (make-string (- new-width closing) char)))
              (when (> new-width width)
                (goto-char (1+ open))
                (insert (make-string (- new-width width) char)))
              (delete-region beg end)
              (goto-char beg)
              (when need-nl (insert open-nl))
              (insert body)))
          (setq ok t))
      (dolist (s adj-marks)
        (let ((om (djot--src-session-open-mark s)))
          (when (markerp om)
            (set-marker-insertion-type om nil)
            (when-let* ((sov (djot--src-session-overlay s)))
              (move-overlay sov (marker-position om) (overlay-end sov))))))
      (unless ok
        (let ((cur-tick (buffer-chars-modified-tick)))
          (dolist (s djot--src-edit-sessions)
            (when (and (eq (djot--src-session-source s) (current-buffer))
                       (eql (djot--src-session-source-tick s) old-tick))
              (setf (djot--src-session-source-tick s) cur-tick))))))
    (when need-nl
      (set-marker beg (+ beg (length open-nl)))
      (setf (djot--src-session-need-open-nl session) nil))
    (when close
      (setq closing (max closing new-width))
      (setf (djot--src-session-close-len session) closing))
    (let ((ov (djot--src-session-overlay session)))
      (move-overlay ov open (if close (+ close closing) end))
      (when (djot--fold-reveal-range (overlay-start ov) (overlay-end ov))
        (setq djot--fold-global-state nil)))
    (let ((new-tick (buffer-chars-modified-tick)))
      (setf (djot--src-session-fence-len session) new-width
            (djot--src-session-body-text session) text)
      (dolist (s djot--src-edit-sessions)
        (when (and (eq (djot--src-session-source s) (current-buffer))
                   (or (eq s session)
                       (eql (djot--src-session-source-tick s) old-tick)))
          (setf (djot--src-session-source-tick s) new-tick))))))

(defun djot--src-edit-write-back (session)
  "Write the full edit buffer back to SESSION and return its body start."
  (save-match-data
    (let ((src (djot--src-session-source session))
          (text (save-restriction
                  (widen)
                  (buffer-substring-no-properties (point-min) (point-max)))))
      (unless (buffer-live-p src)
        (user-error "The Djot source buffer has been killed"))
      (with-current-buffer src
        (barf-if-buffer-read-only)
        (unless (marker-buffer (djot--src-session-open-mark session))
          (user-error "Code edit session is no longer attached"))
        (unless (eq (buffer-chars-modified-tick)
                    (djot--src-session-source-tick session))
          (user-error "Source buffer was modified outside code edit"))
        (let ((ov (djot--src-session-overlay session)))
          (unless (and (<= (point-min) (overlay-start ov))
                       (<= (overlay-end ov) (point-max)))
            (user-error "Code block extends outside the restriction")))
        ;; Reformatting unchanged text could normalize indentation or EOLs.
        (unless (equal text (djot--src-session-body-text session))
          (djot--src-edit-replace session text))
        (marker-position (djot--src-session-body-beg session))))))

(defun djot-src-edit-save ()
  "Write the current code block edit buffer back to its Djot source buffer."
  (interactive)
  (let ((session (or (djot--src-edit-owned-session)
                     (user-error "Not in a Djot code block edit buffer"))))
    (djot--src-edit-write-back session)
    (set-buffer-modified-p nil)
    (message "Updated Djot code block")))

(defun djot--src-edit-finish (session write-back)
  "Close SESSION's edit buffer, writing back edits when WRITE-BACK is non-nil."
  (save-match-data
    (let ((src (djot--src-session-source session))
          (edit-buf (djot--src-session-edit-buf session))
          (wconfig (djot--src-session-window-config session))
          (rel-line (1- (line-number-at-pos nil t)))
          (rel-char (save-restriction
                      (widen)
                      (- (point) (line-beginning-position))))
          (qdepth (djot--src-session-qdepth session))
          (indent (djot--src-session-indent session))
          (ov-beg nil)
          (ov-end nil)
          (body-start nil))
      (when write-back
        (setq body-start (djot--src-edit-write-back session)))
      (when-let* ((ov (djot--src-session-overlay session))
                  ((overlay-buffer ov)))
        (setq ov-beg (overlay-start ov)
              ov-end (overlay-end ov)))
      (setq djot--src-edit-session nil)
      (djot--src-edit-detach session)
      (when (buffer-live-p edit-buf)
        (with-current-buffer edit-buf
          (set-buffer-modified-p nil))
        (kill-buffer edit-buf))
      (when (buffer-live-p src)
        (when (and wconfig (not noninteractive))
          (ignore-errors (set-window-configuration wconfig)))
        (pop-to-buffer src)
        (when (and write-back body-start
                   (<= (point-min) body-start (point-max)))
          (goto-char body-start)
          (forward-line rel-line)
          (let* ((bol (line-beginning-position))
                 (leol (djot--logical-eol))
                 (cbeg (djot--src-edit-line-body-beg
                        bol leol qdepth indent)))
            (goto-char (min leol (+ cbeg rel-char)))))
        (let ((r1 (djot--fold-reveal-point))
              (r2 (and ov-beg ov-end (djot--fold-reveal-range ov-beg ov-end))))
          (when (or r1 r2)
            (setq djot--fold-global-state nil)))))))

(defun djot-src-edit-exit ()
  "Write edits back to the Djot source buffer and close the edit buffer."
  (interactive)
  (let ((session (or (djot--src-edit-owned-session)
                     (user-error "Not in a Djot code block edit buffer"))))
    (djot--src-edit-finish session t)))

(defun djot-src-edit-abort ()
  "Discard edits and close the Djot code block edit buffer."
  (interactive)
  (let ((session (or (djot--src-edit-owned-session)
                     (user-error "Not in a Djot code block edit buffer"))))
    (djot--src-edit-finish session nil)))

(provide 'djot-mode-blocks)
;;; djot-mode-blocks.el ends here
