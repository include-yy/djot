;;; djot-mode-base.el --- Shared djot-mode helpers -*- lexical-binding: t; -*-

;; Copyright (C) 2026-2027 include-yy <yy@egh0bww1.com>

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Layer 0 internal helpers shared across `djot-mode' submodules.
;; Contains block/quote/line prefix primitives, observer anchor
;; tracking and fenced code-block language mode resolution.
;;
;; Contract: depends only on `djot-incremental'; stateless (no
;; buffer-local state, hooks, overlays, timers or markers).  See
;; `docs/architecture.md' for the module DAG and cross-layer rules.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot-incremental)

;;;; Code block language mapping

(defcustom djot-code-block-mode-alist
  '(("elisp"      . emacs-lisp-mode)
    ("emacs-lisp" . emacs-lisp-mode)
    ("lisp"       . lisp-mode)
    ("sh"         . sh-mode)
    ("bash"       . sh-mode)
    ("zsh"        . sh-mode)
    ("shell"      . sh-mode)
    ("py"         . python-mode)
    ("python"     . python-mode)
    ("js"         . js-mode)
    ("javascript" . js-mode)
    ("json"       . js-json-mode)
    ("c"          . c-mode)
    ("c++"        . c++-mode)
    ("cpp"        . c++-mode)
    ("java"       . java-mode)
    ("html"       . html-mode)
    ("xml"        . xml-mode)
    ("css"        . css-mode)
    ("sql"        . sql-mode)
    ("make"       . makefile-mode)
    ("makefile"   . makefile-mode)
    ("diff"       . diff-mode)
    ("patch"      . diff-mode)
    ("tex"        . latex-mode)
    ("latex"      . latex-mode)
    ("org"        . org-mode))
  "Alist mapping Djot code block language tags to major mode functions.
Keys are matched case-insensitively.  Mapping a tag to nil disables
language-specific fontification for that tag.  For unlisted languages,
`djot-mode' also tries `<lang>-mode' when defined."
  :type '(alist :key-type string
                :value-type (choice (const :tag "Disable" nil) symbol))
  :group 'djot)

;;;; Shared block, line and prefix helpers

(defun djot--point-probe (&optional include-eol)
  "Return a probe position at point, stepping back from end of buffer.
When INCLUDE-EOL is non-nil, also step back at end of a non-empty line,
skipping before CR of a CRLF line terminator."
  (if (and (if include-eol (or (eolp) (eobp)) (eobp))
           (not (bolp)))
      (let ((p (1- (point))))
        (if (and include-eol
                 (eq (char-after p) ?\r)
                 (eq (char-after (point)) ?\n)
                 (> p (line-beginning-position)))
            (1- p)
          p))
    (point)))

(defun djot--line-ending-at (pos)
  "Return \"\\r\\n\" if the line containing POS ends with CR, else \"\\n\"."
  (save-excursion
    (goto-char pos)
    (let ((eol (line-end-position)))
      (if (and (> eol (line-beginning-position))
               (eq (char-before eol) ?\r)
               (eq (char-after eol) ?\n))
          "\r\n" "\n"))))

(defun djot--logical-eol (&optional pos)
  "Return line-end position at POS, stopping before any trailing CR of CRLF."
  (save-excursion
    (when pos (goto-char pos))
    (let ((eol (line-end-position)))
      (if (and (> eol (line-beginning-position))
               (eq (char-before eol) ?\r)
               (eq (char-after eol) ?\n))
          (1- eol)
        eol))))

(defun djot--line-inside-restriction-p (pos lower upper)
  "Return non-nil when widened line containing POS fits in LOWER..UPPER."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char pos)
      (<= lower (line-beginning-position) (djot--logical-eol) upper))))

(defun djot--remove-invisibility-spec (elem)
  "Remove ELEM from `buffer-invisibility-spec' without mutating shared conses."
  (when (consp buffer-invisibility-spec)
    (setq buffer-invisibility-spec
          (remove elem buffer-invisibility-spec))))

(defun djot--line-probe-pos (bol eol)
  "Return a source-path probe position on the line BOL..EOL."
  (save-excursion
    (goto-char bol)
    (skip-chars-forward " \t>" eol)
    (when (and (>= (point) eol) (> eol bol))
      (goto-char (1- eol)))
    (point)))

(defsubst djot--quote-marker-at-p (pos)
  "Return non-nil if POS is at a Djot `>' quote marker."
  (and (eq (char-after pos) ?>)
       (let ((next (char-after (1+ pos))))
         (or (null next)
             (djot--hspace-p next)
             (eq next ?\n)
             (and (eq next ?\r)
                  (eq (char-after (+ pos 2)) ?\n))))))

(defun djot--skip-quote-prefix (pos lim depth &optional partial)
  "Advance from POS up to LIM across DEPTH leading `>' quote markers.
Each marker consumes one optional following horizontal space (or the
rest of a tab-only blank quote line, matching `djot--quote-content-start').
When PARTIAL is nil, return the final position or nil if fewer than DEPTH
markers are present.  When PARTIAL is non-nil, return (FINAL-POS . SKIPPED)."
  (let ((stop (if (and (> lim pos)
                       (eq (char-before lim) ?\r)
                       (eq (char-after lim) ?\n))
                  (1- lim)
                lim))
        (p pos)
        (n 0)
        (done nil))
    (while (and (not done) (< n depth) (< p stop))
      (let ((start p))
        (while (and (< p stop) (djot--hspace-p (char-after p)))
          (setq p (1+ p)))
        (if (and (< p stop) (djot--quote-marker-at-p p))
            (progn
              (setq p (1+ p) n (1+ n))
              (cond
               ((>= p stop))
               ((eq (char-after p) ?\s)
                (setq p (1+ p)))
               ((eq (char-after p) ?\t)
                (let ((q (1+ p)))
                  (while (and (< q stop) (djot--hspace-p (char-after q)))
                    (setq q (1+ q)))
                  (setq p (if (= q stop) stop (1+ p)))))))
          (setq p start done t))))
    (if partial
        (cons p n)
      (and (= n depth) p))))

(defun djot--skip-quote-prefixes (qdepth limit)
  "Move forward past up to QDEPTH blockquote prefixes before LIMIT.
Return the number of prefixes skipped."
  (pcase-let ((`(,pos . ,skipped)
               (djot--skip-quote-prefix (point) limit qdepth t)))
    (goto-char pos)
    skipped))

(defun djot--skip-string-quote-prefix (line qdepth &optional start with-count)
  "Skip up to QDEPTH leading `>' quote markers in LINE from START.
Stop on the first missing marker and return the reached index, or
`(INDEX . SKIPPED)' when WITH-COUNT is non-nil."
  (let ((len (length line))
        (pos (or start 0))
        (n 0)
        (done nil))
    (while (and (not done) (< n qdepth) (< pos len))
      (if-let* ((next (djot--quote-content-start line pos len)))
          (setq pos next
                n (1+ n))
        (setq done t)))
    (if with-count (cons pos n) pos)))

(defun djot--quote-blank-prefix (bol qdepth)
  "Return a blank blockquote line prefix of QDEPTH markers based on BOL."
  (if (zerop qdepth)
      ""
    (save-excursion
      (goto-char bol)
      (let ((eol (line-end-position))
            (parts nil)
            (rem qdepth)
            (done nil))
        (while (and (not done) (> rem 0) (< (point) eol))
          (let ((p (point)))
            (skip-chars-forward " \t" eol)
            (if (and (< (point) eol) (djot--quote-marker-at-p (point)))
                (progn
                  (forward-char 1)
                  (push (buffer-substring-no-properties p (point)) parts)
                  (setq rem (1- rem))
                  (when (and (> rem 0)
                             (< (point) eol)
                             (djot--hspace-p (char-after)))
                    (push (char-to-string (char-after)) parts)
                    (forward-char 1)))
              (setq done t))))
        (string-trim-right (apply #'concat (nreverse parts)) "[ \t]+")))))

(defun djot--scan-container-prefix (raw)
  "Scan leading Djot container prefixes in RAW.
Return `(BODY-START . CONT-PREFIX)' where BODY-START is the index in
RAW past all leading whitespace and container markers, and CONT-PREFIX
replaces list and footnote markers with spaces while keeping tabs and
genuine blockquote `>' markers intact."
  (let* ((len (length raw))
         (prefix (make-string len ?\s))
         (i 0)
         (prefix-p t))
    (while (and prefix-p (< i len))
      (while (and (< i len) (djot--hspace-p (aref raw i)))
        (when (eq (aref raw i) ?\t)
          (aset prefix i ?\t))
        (setq i (1+ i)))
      (when (< i len)
        (let ((ch (aref raw i)))
          (cond
           ((and (eq ch ?>)
                 (or (= (1+ i) len)
                     (djot--hspace-p (aref raw (1+ i)))))
            (aset prefix i ?>)
            (setq i (1+ i))
            (when (and (< i len) (djot--hspace-p (aref raw i)))
              (when (eq (aref raw i) ?\t)
                (aset prefix i ?\t))
              (setq i (1+ i))))
           ((and (eq ch ?\[)
                 (when-let* ((note (djot--footnote-def-match raw i)))
                   (let ((stop (cdr note)))
                     (while (< i stop)
                       (when (eq (aref raw i) ?\t)
                         (aset prefix i ?\t))
                       (setq i (1+ i)))
                     t))))
           ((and (not (and (memq ch '(?- ?*))
                           (djot--thematic-break-p raw i len)))
                 (when-let* ((lm (djot--list-marker-match raw nil i len)))
                   (let ((stop (djot--lm-body-start lm)))
                     (while (< i stop)
                       (when (eq (aref raw i) ?\t)
                         (aset prefix i ?\t))
                       (setq i (1+ i)))
                     t))))
           (t
            (setq prefix-p nil))))))
    (let ((body-start i))
      (while (< i len)
        (when (eq (aref raw i) ?\t)
          (aset prefix i ?\t))
        (setq i (1+ i)))
      (cons body-start prefix))))

(defun djot--block-cont-prefix (raw)
  "Turn opening prefix RAW into a continuation with the same character count.
List and footnote markers become spaces.  Keep tabs and quote markers,
including those inside lists.  A `>' after body text or in a footnote
name is literal."
  (cdr (djot--scan-container-prefix raw)))

(defun djot--line-content-probe (bol leol)
  "Return a source-path probe on BOL..LEOL past leading container markers."
  (if (>= bol leol)
      bol
    (let* ((raw (buffer-substring-no-properties bol leol))
           (pos (+ bol (car (djot--scan-container-prefix raw)))))
      (if (< pos leol)
          pos
        (save-excursion
          (goto-char leol)
          (skip-chars-backward " \t" bol)
          (max bol (1- (point))))))))

(defun djot--quote-prefix-info (pos)
  "Return (QDEPTH . AFTER-Q) for block container prefixes before POS.
List and footnote opener markers on POS's line are treated as spaces."
  (save-excursion
    (goto-char pos)
    (let* ((bol (line-beginning-position))
           (cont (djot--block-cont-prefix
                  (buffer-substring-no-properties bol pos)))
           (len (length cont))
           (qdepth 0)
           (after-q 0)
           (i 0))
      (while (< i len)
        (if (and (eq (aref cont i) ?>)
                 (or (< (1+ i) len)
                     (djot--quote-marker-at-p (+ bol i))))
            (progn
              (setq qdepth (1+ qdepth) i (1+ i))
              (when (and (< i len) (djot--hspace-p (aref cont i)))
                (setq i (1+ i)))
              (setq after-q i))
          (setq i (1+ i))))
      (cons qdepth (+ bol after-q)))))

(defun djot--quote-depth-before (pos)
  "Count `>' quote markers in block container prefixes before POS."
  (car (djot--quote-prefix-info pos)))

(defun djot--container-attr-steps (path &optional stop-node before-pos)
  "Return attribute continuation list from source PATH.
If STOP-NODE is non-nil, stop before that node.  If BEFORE-POS is
non-nil, exclude containers opening at or after BEFORE-POS."
  (let (steps stopping)
    (dolist (item path)
      (unless stopping
        (cond
         ((and stop-node
               (or (eq item stop-node)
                   (and (eq (plist-get item :type)
                            (plist-get stop-node :type))
                        (eql (plist-get item :beg)
                             (plist-get stop-node :beg)))))
          (setq stopping t))
         ((and before-pos (>= (plist-get item :beg) before-pos))
          (setq stopping t))
         (t
          (let ((type (plist-get item :type)))
            (pcase type
              ('blockquote (push 'blockquote steps))
              ((or 'list-item 'footnote-definition)
               (let* ((ibeg (if (eq type 'footnote-definition)
                                (djot--block-body-beg item)
                              (plist-get item :beg)))
                      (after-q
                       (save-restriction
                         (when (or (< ibeg (point-min)) (> ibeg (point-max)))
                           (widen))
                         (cdr (djot--quote-prefix-info ibeg))))
                      (need (1+ (- ibeg after-q))))
                 (if (integerp (car steps))
                     (setcar steps need)
                   (push need steps))))))))))
    (nreverse steps)))

(defun djot--strip-attr-quote-cont (beg end &optional qdepth skip-first)
  "Return BEG..END text with continuation blockquote prefixes stripped.
When QDEPTH is non-nil, strip that many leading quote markers instead of
measuring from BEG.  When SKIP-FIRST is non-nil, leave BEG..FIRST-EOL
verbatim and strip quote prefixes only on continuation lines."
  (let ((qdepth (or qdepth (djot--quote-depth-before beg))))
    (if (<= qdepth 0)
        (buffer-substring-no-properties beg end)
      (save-excursion
        (goto-char beg)
        (let ((first-eol (min end (line-end-position)))
              parts)
          (let ((first-start (if skip-first
                                 beg
                               (or (djot--skip-quote-prefix
                                    beg first-eol qdepth)
                                   beg))))
            (push (buffer-substring-no-properties first-start first-eol)
                  parts))
          (goto-char first-eol)
          (while (< (point) end)
            (let ((nl-start (point)))
              (forward-line 1)
              (push (buffer-substring-no-properties nl-start (point)) parts))
            (when (< (point) end)
              (let* ((lend (min end (line-end-position)))
                     (cstart (or (djot--skip-quote-prefix
                                  (point) lend qdepth)
                                 (point))))
                (push (buffer-substring-no-properties cstart lend) parts)
                (goto-char lend))))
          (apply #'concat (nreverse parts)))))))

(defun djot--block-attr-cont-p (sub-beg sub-end path node)
  "Return non-nil if attribute/comment SUB-BEG..SUB-END is block-continued.
PATH gives the source tree enclosing NODE.  Multi-line groups require each
continuation line after SUB-BEG to match the enclosing container prefix
followed by at least one space and non-blank content."
  (save-excursion
    (goto-char sub-beg)
    (let ((first-eol (djot--logical-eol)))
      (if (<= sub-end first-eol)
          t
        (let ((step-list (djot--container-attr-steps path node))
              (ok t))
          (forward-line 1)
          (while (and ok (< (point) sub-end))
            (let ((eol (min sub-end (djot--logical-eol))))
              (dolist (step step-list)
                (when ok
                  (if (eq step 'blockquote)
                      (if-let* ((after (djot--skip-quote-prefix
                                        (point) eol 1)))
                          (goto-char after)
                        (setq ok nil))
                    (let ((stop (+ (point) step)))
                      (if (and (< stop eol)
                               (progn
                                 (skip-chars-forward " \t" stop)
                                 (= (point) stop)))
                          nil
                        (setq ok nil))))))
              (when ok
                (if (and (< (point) eol) (eq (char-after) ?\s))
                    (progn
                      (skip-chars-forward " \t" eol)
                      (when (= (point) eol)
                        (setq ok nil)))
                  (setq ok nil)))
              (when ok (forward-line 1))))
          ok)))))

(defun djot--block-body-beg (node)
  "Return the body start position of block NODE past leading attributes.
Skip any attached `attributes' or `comment' spans (including multi-line
quoted values) and leading horizontal whitespace on the opener line."
  (if-let* ((open (plist-get node :open)))
      (car open)
    (save-restriction
      (let ((beg (plist-get node :beg))
            (limit (plist-get node :end)))
        (when (or (< beg (point-min)) (> limit (point-max)))
          (widen))
        (save-excursion
          (let ((qdepth (djot--quote-depth-before beg))
                (cont t))
            (goto-char beg)
            (skip-chars-forward " \t" limit)
            (while (and cont (eq (char-after) ?{))
              (let* ((path (djot-source-path-at-point))
                     (sub (car (last path))))
                (if (and (memq (plist-get sub :type) '(attributes comment))
                         (<= beg (plist-get sub :beg))
                         (< (plist-get sub :end) limit)
                         (djot--block-attr-cont-p
                          (plist-get sub :beg) (plist-get sub :end) path node)
                         (save-excursion
                           (goto-char (plist-get sub :end))
                           (let ((eol (min limit (djot--logical-eol))))
                             (skip-chars-forward " \t" eol)
                             (= (point) eol))))
                    (progn
                      (goto-char (plist-get sub :end))
                      (forward-line 1)
                      (when (> qdepth 0)
                        (goto-char
                         (or (djot--skip-quote-prefix
                              (point) (min limit (djot--logical-eol)) qdepth)
                             (point))))
                      (skip-chars-forward " \t" limit))
                  (setq cont nil))))
            (point)))))))

(defun djot--strip-code-body
    (body-beg body-end qdepth indent &optional with-map)
  "Extract code lines in BODY-BEG..BODY-END stripping QDEPTH and INDENT.
When WITH-MAP is non-nil, require exact QDEPTH prefixes and return
`(TEXT . LINE-MAP)'.  Otherwise allow partial quote prefixes, preserve a
trailing newline if BODY-END follows one, and return TEXT."
  (setq body-end (min body-end (point-max)))
  (let ((ended-nl (and (not with-map)
                       (> body-end body-beg)
                       (eq (char-before body-end) ?\n)))
        lines map (clean-pos 1) (done nil))
    (save-excursion
      (goto-char body-beg)
      (while (and (not done) (< (point) body-end))
        (let* ((lstart (point))
               (lend (min (line-end-position) body-end))
               (cend (if (and (> lend lstart) (eq (char-before lend) ?\r)
                              (eq (char-after lend) ?\n))
                         (1- lend)
                       lend))
               (cstart (if with-map
                           (or (djot--skip-quote-prefix
                                lstart cend qdepth)
                               lstart)
                         (car (djot--skip-quote-prefix
                               lstart cend qdepth t))))
               (rem indent))
          (while (and (> rem 0) (< cstart cend)
                      (djot--hspace-p (char-after cstart)))
            (setq cstart (1+ cstart) rem (1- rem)))
          (push (buffer-substring-no-properties cstart cend) lines)
          (when with-map
            (let ((next-clean (+ clean-pos (- cend cstart))))
              (push (list clean-pos next-clean cstart) map)
              (setq clean-pos (1+ next-clean))))
          (goto-char lstart)
          (forward-line 1)
          (when (or (= (point) lstart) (>= (point) body-end))
            (setq done t)))))
    (let ((text (mapconcat #'identity (nreverse lines) "\n")))
      (if with-map
          (cons text (vconcat (nreverse map)))
        (if ended-nl (concat text "\n") text)))))

(defun djot--link-close-delim-pos (to end)
  "Return buffer position of `)' or `]' closing link suffix TO..END, or nil."
  (save-restriction
    (widen)
    (let* ((ch0 (char-after to))
           (ch1 (and (< (1+ to) end) (char-after (1+ to)))))
      (when (and (eq ch0 ?\]) (memq ch1 '(?\( ?\[)))
        (let ((want (if (eq ch1 ?\() ?\) ?\])))
          (if (and (>= (- end to) 3) (eq (char-before end) want))
              (1- end)
            (let* ((text (concat "["
                                 (buffer-substring-no-properties to end)))
                   (pairs (save-match-data
                            (let ((case-fold-search nil))
                              (djot--inline-pairs text 0 (length text)))))
                   (entry (gethash 2 pairs)))
              (cond
               ((and (eq ch1 ?\() (consp entry))
                (+ to (- (cdr entry) 2)))
               ((and (eq ch1 ?\[) (integerp entry))
                (+ to (1- entry)))))))))))

;;;; Code block mode resolution

(defconst djot--code-block-excluded-modes
  '(fundamental-mode elisp-byte-code-mode rmail-mode image-mode
    tar-mode archive-mode doc-view-mode compilation-mode grep-mode
    eshell-mode help-mode so-long-mode zone-mode ses-mode
    ebrowse-tree-mode)
  "Viewer, application or interactive modes excluded from code blocks.")

(defun djot--code-block-language-names ()
  "Return sorted unique language names from `djot-code-block-mode-alist'."
  (delete-dups
   (sort (mapcar #'car djot-code-block-mode-alist) #'string<)))

(defun djot--ts-mode-ready-p (mode)
  "Return non-nil when MODE is ready after activation in the current buffer."
  (not (and (or (string-suffix-p "-ts-mode" (symbol-name mode))
                (string-suffix-p "-ts-mode" (symbol-name major-mode)))
            (null font-lock-defaults)
            (or (not (fboundp 'treesit-parser-list))
                (null (treesit-parser-list))))))

(defun djot--code-block-mode-ready-p (mode)
  "Return non-nil when MODE is an active, ready code-block major mode."
  (and (not (eq major-mode 'fundamental-mode))
       (not (derived-mode-p 'djot-mode))
       (djot--ts-mode-ready-p mode)))

(defun djot--resolve-mode-symbol (sym)
  "Follow symbol function aliases from SYM and return target symbol, or nil."
  (let ((cur sym)
        (steps 0))
    (while (and (symbolp cur) (fboundp cur)
                (symbolp (symbol-function cur))
                (< steps 16))
      (setq cur (symbol-function cur)
            steps (1+ steps)))
    (and (symbolp cur) (fboundp cur)
         (not (symbolp (symbol-function cur)))
         cur)))

(defun djot--minor-mode-symbol-p (sym)
  "Return non-nil if SYM is registered or named as a minor mode."
  (let ((name (symbol-name sym)))
    (or (memq sym minor-mode-list)
        (assq sym minor-mode-alist)
        (get sym 'globalized-minor-mode)
        (string-prefix-p "global-" name)
        (string-suffix-p "-minor-mode" name))))

(defun djot--ts-mode-name-p (sym)
  "Return non-nil when SYM names a concrete tree-sitter major mode."
  (string-suffix-p "-ts-mode" (symbol-name sym)))

(defun djot--auto-mode-p (mode target)
  "Return non-nil when MODE or TARGET is registered for file/interpreter use."
  (let ((match-fn
         (lambda (fn)
           (when (consp fn) (setq fn (car fn)))
           (when (symbolp fn)
             (or (eq fn mode) (eq fn target)
                 (let ((res (djot--resolve-mode-symbol fn)))
                   (and res (or (eq res mode) (eq res target)))))))))
    (or (cl-some (lambda (pair) (funcall match-fn (cdr pair)))
                 auto-mode-alist)
        (cl-some (lambda (pair) (funcall match-fn (cdr pair)))
                 interpreter-mode-alist))))

(defun djot--code-block-mode-usable-p (mode &optional from-alist)
  "Return non-nil when MODE is a safe, usable code-block major mode.
When FROM-ALIST is nil, reject minor modes and non-language commands."
  (when-let* ((_ (and mode (symbolp mode)))
              (target (djot--resolve-mode-symbol mode)))
    (and (not (memq mode '(djot-mode fundamental-mode)))
         (not (memq target '(djot-mode fundamental-mode)))
         (not (provided-mode-derived-p mode 'djot-mode))
         (not (provided-mode-derived-p target 'djot-mode))
         (not (djot--minor-mode-symbol-p mode))
         (not (djot--minor-mode-symbol-p target))
         (or from-alist
             (and (not (memq mode djot--code-block-excluded-modes))
                  (not (memq target djot--code-block-excluded-modes))
                  (commandp target)
                  (let ((fn (symbol-function target)))
                    (if (autoloadp fn)
                        (let* ((doc (save-match-data
                                      (ignore-errors
                                        (documentation target t))))
                               (nl (and (stringp doc)
                                        (string-search "\n" doc)))
                               (l1 (and (stringp doc)
                                        (if nl (substring doc 0 nl) doc))))
                          (and l1
                               (not (save-match-data
                                      (let ((case-fold-search t))
                                        (string-match-p
                                         (concat "\\bminor[- ]mode\\b"
                                                 "\\|\\`\\(?:Toggle"
                                                 "\\|Turn on\\) ")
                                         l1))))
                               (or (djot--auto-mode-p mode target)
                                   (djot--ts-mode-name-p target))))
                      (and (not (provided-mode-derived-p
                                 target 'special-mode))
                           (or (provided-mode-derived-p target 'prog-mode)
                               (provided-mode-derived-p target 'text-mode)
                               (djot--auto-mode-p mode target)
                               (djot--ts-mode-name-p target))))))))))

(defun djot--code-block-modes (lang)
  "Return candidate major modes for code block language LANG.
Prefer any `major-mode-remap' target, keeping the base mode as fallback."
  (when (and (stringp lang) (not (string-empty-p lang)))
    (let* ((key (downcase lang))
           (entry (assoc-string key djot-code-block-mode-alist t))
           (mapped (cdr entry))
           (base (if entry mapped (intern-soft (concat key "-mode"))))
           (remapped (and base (fboundp 'major-mode-remap)
                          (major-mode-remap base)))
           modes)
      (when (and remapped (not (eq remapped base))
                 (djot--code-block-mode-usable-p remapped t))
        (push remapped modes))
      (when (djot--code-block-mode-usable-p base entry)
        (push base modes))
      (nreverse modes))))

(defun djot--code-block-mode (lang)
  "Return the preferred major mode function for code block language LANG."
  (car (djot--code-block-modes lang)))

;;;; Observer scan and anchor tracking

(defun djot--decode-link (text)
  "Decode percent escapes in local path or fragment TEXT as UTF-8."
  (save-match-data
    (decode-coding-string
     (url-unhex-string (encode-coding-string text 'utf-8))
     'utf-8)))

(defun djot--raw-or-control-p (str)
  "Return non-nil when any char in STR is control or raw eight-bit."
  (let ((i 0)
        (len (length str))
        hit)
    (while (and (< i len) (not hit))
      (let ((c (aref str i)))
        (when (or (< c 32) (= c 127) (> c #x10ffff))
          (setq hit t)))
      (setq i (1+ i)))
    hit))

(defun djot--edit-parser (beg end &optional observer)
  "Build a parser for BEG..END with optional `djot--observer' OBSERVER."
  (let ((case-fold-search nil))
    (djot--make-parser (buffer-substring-no-properties beg end) nil observer)))

(defun djot--navigation-unused-notes (parser &optional observer)
  "Read links inside definitions not reached by PARSER using OBSERVER."
  ;; Unpublished notes can contain links but cannot supply HTML anchors.
  (let* ((case-fold-search nil)
         (ctx (djot-parser--ctx parser))
         (saved (djot--ctx-observer ctx))
         (fn-state (djot--pstate-footnotes (djot-parser--state parser)))
         (seen (and fn-state (djot--fn-numbers fn-state))))
    (unwind-protect
        (progn
          (when observer (setf (djot--ctx-observer ctx) observer))
          (maphash (lambda (key body)
                     (unless (and seen (gethash key seen))
                       (when (> (length body) 0)
                         (djot--emit-ir-range body 0 (length body)
                                              ctx nil nil))))
                   (djot--ctx-footnotes ctx)))
      (setf (djot--ctx-observer ctx) saved))))

(defun djot--notes-have-heading-p (notes)
  "Return non-nil if any footnote IR vector in NOTES has a heading."
  (let ((found nil))
    (maphash
     (lambda (_key body)
       (when (and (not found) (vectorp body))
         (let ((i 0)
               (n (length body)))
           (while (< i n)
             (if (eq (djot--ir-kind (aref body i)) 'heading)
                 (setq found t i n)
               (setq i (1+ i)))))))
     notes)
    found))

(defun djot--navigation-record (locations table key source offset)
  "Record KEY in TABLE from SOURCE at OFFSET inside LOCATIONS.
Each parser table has its own map from normalized names to positions."
  (let* ((positions (or (gethash table locations)
                        (puthash table (make-hash-table :test #'equal)
                                 locations)))
         (pos (if offset
                  (1+ offset)
                (when-let* ((child (gethash source locations)))
                  (gethash key child)))))
    ;; An explicit ID can be repeated.  A fragment selects its first use.
    ;; Skip empty explicit IDs so `{id=""}' never acts as a live anchor.
    (unless (and (eq table 'heading)
                 (or (string-empty-p key) (gethash key positions)))
      (puthash key pos positions))))

(defun djot--navigation-lookup (locations table key)
  "Look up recorded position for KEY in TABLE within LOCATIONS."
  (when-let* ((positions (gethash table locations)))
    (gethash key positions)))

(defun djot--xref-event-url (ev)
  "Return the effective link or image destination URL of opener event EV."
  (when (and (eq (car ev) 'start) (memq (cadr ev) '(link image)))
    (let* ((attrs (nth 2 ev))
           (props (nth 3 ev))
           (image (eq (cadr ev) 'image))
           (key (if image "src" "href")))
      (or (cdr (assoc key attrs))
          (plist-get props (if image :src :href))))))

(defsubst djot--tight-stack-update (event tight-stack)
  "Update TIGHT-STACK for container EVENT matching HTML `<p>' suppression."
  (pcase (car event)
    ('start
     (pcase (cadr event)
       ('list-item (cons (and (plist-get (nth 3 event) :tight) t)
                         tight-stack))
       ((or 'blockquote 'div) (cons nil tight-stack))
       (_ tight-stack)))
    ('end
     (if (memq (cadr event) '(list-item blockquote div))
         (cdr tight-stack)
       tight-stack))
    (_ tight-stack)))

(defconst djot--explicit-fn-or-pct-re
  "#\\(?:fn\\(?:ref\\)?[0-9]\\|%[0-9A-Fa-f][0-9A-Fa-f]\\)"
  "Regexp matching `#fn<N>', `#fnref<N>', or `#%XX' anchor hints.
Mid-token percent escapes or line-wrapped footnote fragments such as
`#fn%31' or `#fn\\n1' are upgraded on demand with FORCE-ANCHORS.")

(defun djot--attr-id-key-before-p (floor)
  "Return non-nil if an `id' attribute key precedes point after FLOOR."
  (let ((p (point)))
    (and (>= (- p floor) 2)
         (eq (char-before p) ?d)
         (eq (char-before (1- p)) ?i)
         (or (= (- p floor) 2)
             (not (djot--attr-ident-char-p (char-before (- p 2))))))))

(defun djot--attr-hint-scan-nested (skip-chars escape-p state)
  "Scan a quoted string or inline `%...%' comment advancing STATE.
SKIP-CHARS selects characters to skip over inside the delimited segment;
when ESCAPE-P is non-nil, honor backslash escapes.  STATE uses bits 1, 2
and 4 for brace, `#/=' and direct hit."
  (while (and (zerop (logand state 4))
              (progn
                (skip-chars-forward skip-chars)
                (not (eobp)))
              (not (memq (char-after) (if escape-p '(?\") '(?% ?\})))))
    (pcase (char-after)
      (?\\
       (forward-char (if (memq (char-after (1+ (point))) '(?\" ?\\)) 2 1)))
      (?{ (setq state (logior state 1)) (forward-char 1))
      (?#
       (setq state (logior state 2))
       (if (looking-at-p djot--explicit-fn-or-pct-re)
           (setq state (logior state 4))
         (forward-char 1)))
      (?= (setq state (logior state 2)) (forward-char 1))))
  state)

(defun djot--attr-hint-at-p ()
  "Scan forward from after `{' and return non-nil if an ID hint may exist.
Recognize unquoted `#', `id=', and nested hints inside quotes or comments
while advancing point monotonically in O(N) time."
  (let ((floor (point))
        (state 0)
        (done nil))
    (while (not done)
      (skip-chars-forward "^}%\"#=")
      (pcase (char-after)
        (?# (setq state (logior state 4) done t))
        (?=
         (if (djot--attr-id-key-before-p floor)
             (setq state (logior state 4) done t)
           (forward-char 1)))
        (?\"
         (forward-char 1)
         (setq state (djot--attr-hint-scan-nested "^\"\\\\{#=" t state))
         (cond
          ((not (zerop (logand state 4))) (setq done t))
          ((eobp) (setq done t))
          (t
           (forward-char 1)
           (when (= (logand state 3) 3)
             (setq state (logior state 4) done t)))))
        (?%
         (forward-char 1)
         (setq state (djot--attr-hint-scan-nested "^%}{#=" nil state))
         (cond
          ((not (zerop (logand state 4))) (setq done t))
          ((eq (char-after) ?%)
           (forward-char 1)
           (when (= (logand state 3) 3)
             (setq state (logior state 4) done t)))
          (t
           (when (eq (char-after) ?})
             (forward-char 1))
           (setq done t))))
        (?}
         (forward-char 1)
         (setq done t))
        (_ (setq done t))))
    (or (not (zerop (logand state 4)))
        (= (logand state 3) 3))))

(defun djot--buffer-has-explicit-id-p ()
  "Return non-nil if widened buffer may carry `{...#id}' or `#fn' anchors.
Callers needing auto-generated footnote anchors for split or partially
encoded targets such as `#fn%31' must pass FORCE-ANCHORS on demand."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (goto-char (point-min))
        (let ((case-fold-search nil)
              (re (concat "{\\|" djot--explicit-fn-or-pct-re))
              found)
          (while (and (not found)
                      (re-search-forward re nil t))
            (setq found (if (eq (char-before) ?{)
                            (djot--attr-hint-at-p)
                          t)))
          found)))))

(defconst djot--anchor-block-types
  '(paragraph code-block thematic-break table caption div blockquote list)
  "Block types tracked by anchor observer queues.")

(defconst djot--anchor-inline-types
  '(strong emphasis mark insert delete superscript subscript code
    inline-math display-math span link image footnote-ref)
  "Inline types pushed onto anchor observer queues.")

(defconst djot--anchor-leaf-inline-types
  '(code inline-math display-math footnote-ref)
  "Inline types that do not nest child inline spans.")

(defconst djot--anchor-event-block-types
  '(paragraph code-block table caption div blockquote list)
  "Start event block types consuming from the block anchor queue.")

(defconst djot--anchor-event-inline-types
  '(strong emphasis mark insert delete superscript subscript code
    inline-math display-math span link image)
  "Start event inline types consuming from the inline anchor queue.")

(cl-defstruct (djot--anchor-state (:type vector) (:copier nil)
                                  (:constructor djot--make-anchor-state
                                   (anchors)))
  "Mutable state shared across wrapped anchor observer callbacks."
  anchors
  (publishing t)
  (images 0)
  (fnref-pos (make-hash-table :test #'equal))
  (fn-nums (make-hash-table :test #'equal))
  (fn-count 0)
  table-beg table-end
  blk-head blk-tail inl-head inl-tail
  last-text (last-end -1) frames tight-stack)

(defun djot--anchor-q-push (st kind pos block-p)
  "Enqueue (KIND . POS) into ST's block queue if BLOCK-P, else inline queue."
  (let ((cell (list (cons kind pos))))
    (if block-p
        (progn
          (if-let* ((tail (djot--anchor-state-blk-tail st)))
              (setcdr tail cell)
            (setf (djot--anchor-state-blk-head st) cell))
          (setf (djot--anchor-state-blk-tail st) cell))
      (if-let* ((tail (djot--anchor-state-inl-tail st)))
          (setcdr tail cell)
        (setf (djot--anchor-state-inl-head st) cell))
      (setf (djot--anchor-state-inl-tail st) cell))))

(defun djot--anchor-q-pop (st kind block-p)
  "Pop and return position for KIND from ST's block or inline queue."
  (let ((head (if block-p
                  (djot--anchor-state-blk-head st)
                (djot--anchor-state-inl-head st))))
    (when (and head (eq (caar head) kind))
      (prog1 (cdar head)
        (if block-p
            (unless (setf (djot--anchor-state-blk-head st) (cdr head))
              (setf (djot--anchor-state-blk-tail st) nil))
          (unless (setf (djot--anchor-state-inl-head st) (cdr head))
            (setf (djot--anchor-state-inl-tail st) nil)))))))

(defun djot--anchor-on-block (st type beg end)
  "Record publishable block TYPE spanning BEG..END into ST."
  (when (djot--anchor-state-publishing st)
    (when (eq type 'table)
      (setf (djot--anchor-state-table-beg st) beg
            (djot--anchor-state-table-end st) end))
    (when (and (memq type djot--anchor-block-types)
               (or (not (eq type 'caption))
                   (let ((tend (djot--anchor-state-table-end st)))
                     (and tend
                          (>= beg (djot--anchor-state-table-beg st))
                          (<= end tend)))))
      (djot--anchor-q-push st type (1+ beg) t))))

(defun djot--anchor-on-inline (st type text smap beg end from to)
  "Record publishable inline TYPE spanning BEG..END in TEXT into ST."
  (when (djot--anchor-state-publishing st)
    (unless (eq text (djot--anchor-state-last-text st))
      (setf (djot--anchor-state-last-text st) text
            (djot--anchor-state-last-end st) -1
            (djot--anchor-state-frames st) nil))
    (let ((frames (djot--anchor-state-frames st)))
      (while (and frames (>= beg (cadar frames)))
        (setf (djot--anchor-state-last-end st) (cddr (pop frames))))
      (let ((min-pos (if frames (caar frames) 0)))
        (cond
         ((memq type djot--anchor-inline-types)
          (djot--anchor-q-push
           st type (and smap (1+ (djot--slice-map-pos smap beg))) nil)
          (if (and from to (< from to)
                   (not (memq type djot--anchor-leaf-inline-types))
                   (not (and (eq type 'link) (eq (aref text beg) ?<))))
              (progn
                (push (cons from (cons to end)) frames)
                (setf (djot--anchor-state-last-end st) -1))
            (setf (djot--anchor-state-last-end st) end)))
         ((eq type 'attributes)
          (let ((floor (max (djot--anchor-state-last-end st) min-pos)))
            (when (> beg floor)
              (let ((w beg))
                (while (and (> w floor)
                            (not (aref djot--word-space-table
                                       (aref text (1- w)))))
                  (setq w (1- w)))
                (when (< w beg)
                  (djot--anchor-q-push
                   st 'span
                   (and smap (1+ (djot--slice-map-pos smap w)))
                   nil)))))
          (setf (djot--anchor-state-last-end st) end))
         ((eq type 'escape)
          (setf (djot--anchor-state-last-end st) (1+ beg)))
         ((not (memq type '(table-cell term)))
          (setf (djot--anchor-state-last-end st) end))))
      (setf (djot--anchor-state-frames st) frames))))

(defun djot--anchor-on-event (st ev ctx)
  "Consume event EV under CTX and record published explicit anchors in ST."
  (let ((anchors (djot--anchor-state-anchors st))
        (head (car ev))
        (images (djot--anchor-state-images st))
        (tight-stack (djot--anchor-state-tight-stack st)))
    (cond
     ((eq head 'start)
      (let* ((kind (cadr ev))
             (id (cdr (assoc "id" (nth 2 ev))))
             (pos (cond
                   ((memq kind djot--anchor-event-block-types)
                    (djot--anchor-q-pop st kind t))
                   ((memq kind djot--anchor-event-inline-types)
                    (djot--anchor-q-pop st kind nil)))))
        (when (eq kind 'footnote-item)
          (let* ((meta (nth 3 ev))
                 (num (plist-get meta :num))
                 (label (plist-get meta :label))
                 (rpos (and label (gethash label
                                           (djot--anchor-state-fnref-pos st))))
                 (dpos (or (and label
                                (djot--navigation-lookup
                                 anchors (djot--ctx-footnotes ctx) label))
                           rpos)))
            (when (and num dpos)
              (djot--navigation-record
               anchors 'heading (format "fn%d" num) nil (1- dpos)))
            (when (and num rpos)
              (djot--navigation-record
               anchors 'heading (format "fnref%d" num) nil (1- rpos)))))
        (when (and id pos (zerop images)
                   (not (string-empty-p id))
                   (not (and (eq kind 'paragraph) (car tight-stack)))
                   (not (memq kind '(section heading))))
          (djot--navigation-record anchors 'heading id nil (1- pos)))))
     ((eq head 'thematic-break)
      (let ((pos (djot--anchor-q-pop st 'thematic-break t))
            (id (cdr (assoc "id" (cadr ev)))))
        (when (and id pos (zerop images) (not (string-empty-p id)))
          (djot--navigation-record anchors 'heading id nil (1- pos)))))
     ((eq head 'footnote-ref)
      (let* ((pos (djot--anchor-q-pop st 'footnote-ref nil))
             (label (cadr ev))
             (id (cdr (assoc "id" (nth 2 ev))))
             (fn-nums (djot--anchor-state-fn-nums st))
             (num (or (gethash label fn-nums)
                      (puthash label
                               (setf (djot--anchor-state-fn-count st)
                                     (1+ (djot--anchor-state-fn-count st)))
                               fn-nums)))
             (fnref-pos (djot--anchor-state-fnref-pos st)))
        (when pos
          (unless (gethash label fnref-pos)
            (puthash label pos fnref-pos))
          (when (and id (zerop images)
                     (not (string-empty-p id))
                     (not (equal id (format "fn%d" num)))
                     (not (equal id (format "fnref%d" num))))
            (djot--navigation-record anchors 'heading id nil (1- pos)))))))
    (setf (djot--anchor-state-tight-stack st)
          (djot--tight-stack-update ev tight-stack))
    (when (eq (cadr ev) 'image)
      (setf (djot--anchor-state-images st)
            (+ images (if (eq head 'start) 1 -1))))))

(defun djot--wrap-anchor-observers
    (anchors on-block on-inline on-event unused-notes)
  "Wrap ON-BLOCK, ON-INLINE, ON-EVENT and UNUSED-NOTES to fill ANCHORS.
Record published non-heading explicit `{#id}' positions into the
`heading' table of ANCHORS in document order."
  (let ((st (djot--make-anchor-state anchors)))
    (list
     (lambda (type beg end body close)
       (djot--anchor-on-block st type beg end)
       (when on-block
         (funcall on-block type beg end body close)))
     (lambda (type text smap beg end from to)
       (djot--anchor-on-inline st type text smap beg end from to)
       (when on-inline
         (funcall on-inline type text smap beg end from to)))
     (lambda (ev ctx)
       (djot--anchor-on-event st ev ctx)
       (when on-event
         (funcall on-event ev ctx)))
     (lambda ()
       (setf (djot--anchor-state-publishing st) nil)
       (if (functionp unused-notes)
           (funcall unused-notes)
         unused-notes)))))

(cl-defun djot--scan-document
    (&key on-block on-inline on-def on-ref on-event
          anchors force-anchors unused-notes unused-observer stop-fn init-ctx)
  "Scan the widened buffer once with a parser observer and return its context.
ON-BLOCK, ON-INLINE, ON-DEF and ON-REF populate the observer.  When
ON-EVENT is non-nil, call it with `(EVENT CTX)' for each emitted event.
When ANCHORS is a locations table, also record published non-heading
explicit `{#id}' anchors when `{...#...}' syntax is present or
FORCE-ANCHORS is non-nil.
When INIT-CTX is non-nil, call it with `CTX' before stepping the parser.
Stop early when STOP-FN returns non-nil.  When UNUSED-NOTES (a boolean
or zero-argument predicate) is non-nil and scanning did not stop early,
also inspect unused footnote definitions with UNUSED-OBSERVER (or the
primary observer)."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (when (and anchors (or force-anchors (djot--buffer-has-explicit-id-p)))
          (pcase-setq `(,on-block ,on-inline ,on-event ,unused-notes)
                      (djot--wrap-anchor-observers
                       anchors on-block on-inline on-event unused-notes)))
        (let* ((case-fold-search nil)
               (obs (djot--make-observer on-block on-inline on-def on-ref))
               (parser (djot--edit-parser (point-min) (point-max) obs))
               (ctx (djot-parser--ctx parser))
               ev)
          (when init-ctx
            (funcall init-ctx ctx))
          (if (and on-def
                   (not on-block) (not on-inline)
                   (not on-ref) (not on-event)
                   (not (djot--notes-have-heading-p
                         (djot--ctx-footnotes ctx))))
              ;; Link and footnote definitions were reported in Pass 1.
              ;; Without headings inside footnotes, Pass 1 heading IR order
              ;; matches published output order without inline Pass 2 work.
              (let ((blocks (djot-parser--blocks parser))
                    (src (djot--ctx-src ctx))
                    (i 0))
                (while (and (< i (length blocks))
                            (or (null stop-fn) (not (funcall stop-fn))))
                  (let ((ir (aref blocks i)))
                    (when (eq (djot--ir-kind ir) 'heading)
                      (funcall on-def 'heading
                               (djot--heading-meta-id (djot--ir-meta ir))
                               src (djot--ir-beg ir))))
                  (setq i (1+ i))))
            (while (and (or (null stop-fn) (not (funcall stop-fn)))
                        (setq ev (djot-parser-next parser)))
              (when on-event
                (funcall on-event ev ctx)))
            (when (and (or (null stop-fn) (not (funcall stop-fn)))
                       (if (functionp unused-notes)
                           (funcall unused-notes)
                         unused-notes))
              (djot--navigation-unused-notes
               parser (or unused-observer
                          (if (and anchors on-def)
                              (djot--make-observer
                               on-block on-inline nil on-ref)
                            obs)))))
          ctx)))))

(defun djot--strip-file-url (trimmed)
  "Extract a local file path from `file://' URL TRIMMED, or nil if remote."
  (let ((rest (substring trimmed 7)))
    (when (string-prefix-p "localhost/" rest t)
      (setq rest (substring rest 9)))
    ;; A remote authority or UNC share is not a local file name.
    (cond
     ((string-match-p "\\`[/\\\\][/\\\\]" rest) nil)
     ((string-match-p
       "\\`/[a-z]\\(?::\\|%3a\\)\\(?:[^/\\\\]\\|\\'\\)" rest)
      nil)
     ((string-match-p "\\`/[a-z]\\(?::\\|%3a\\)[/\\\\]" rest)
      (substring rest 1))
     ((or (string-prefix-p "/" rest)
          (string-match-p "\\`[a-z]\\(?::\\|%3a\\)[/\\\\]" rest))
      rest))))

(defun djot--parse-local-target
    (target &optional allow-file-url strip-query no-remote)
  "Resolve local TARGET into `(FILE PATH FRAGMENT)' or nil.
Return nil for non-local URI schemes or empty paths.  When ALLOW-FILE-URL
is non-nil, accept `file://' URLs.  When STRIP-QUERY is non-nil, strip a
`?query' suffix before decoding.  When NO-REMOTE is non-nil, reject
remote TRAMP names before expansion.  Resolve relative paths against the
visited file's directory (including indirect buffers) or `default-directory'."
  (when (and (stringp target) (not (string-empty-p target)))
    (save-match-data
      (let* ((case-fold-search t)
             (trimmed (if allow-file-url (string-trim target) target))
             (raw
              (cond
               ((and allow-file-url (string-prefix-p "file://" trimmed t))
                (djot--strip-file-url trimmed))
               ((file-name-absolute-p trimmed) trimmed)
               ((string-match-p "\\`[a-z][a-z0-9+.-]*:" trimmed) nil)
               (t trimmed))))
        (when (and raw (not (string-empty-p raw)))
          (let* ((hcut (string-search "#" raw))
                 (qcut (and strip-query (string-search "?" raw)))
                 (cut (if (and hcut qcut) (min hcut qcut) (or hcut qcut)))
                 (path (djot--decode-link (substring raw 0 cut)))
                 (raw-frag (and hcut
                                (djot--decode-link (substring raw (1+ hcut)))))
                 (fragment (and raw-frag
                                (not (string-empty-p raw-frag))
                                raw-frag))
                 (visited (or buffer-file-name
                              (and (buffer-base-buffer)
                                   (buffer-file-name (buffer-base-buffer)))))
                 (base (or (and visited (file-name-directory visited))
                           default-directory))
                 (share "\\`[/\\\\][/\\\\]")
                 (remote-base (and no-remote base (file-remote-p base)))
                 (abs-path (and no-remote (file-name-absolute-p path)))
                 (file (and (not (string-empty-p path))
                            (not (string-search "\0" path))
                            (not (string-match-p share path))
                            (not (and no-remote
                                      (or (file-remote-p path)
                                          (and (not abs-path) remote-base))))
                            (if (and no-remote abs-path remote-base)
                                (let ((default-directory "/"))
                                  (expand-file-name path "/"))
                              (expand-file-name path base)))))
            (when (and file
                       (not (string-match-p share file))
                       (not (and no-remote (file-remote-p file))))
              (list file path fragment))))))))

(provide 'djot-mode-base)
;;; djot-mode-base.el ends here
