;;; djot-mode-base.el --- Shared djot-mode helpers -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Layer 0 internal helpers shared across `djot-mode' submodules.
;; Contains block/quote/line prefix primitives, observer anchor
;; tracking and fenced code-block language mode resolution.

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

(defvar-local djot--mode-owner nil
  "Buffer owning local `djot-mode' timers, sessions and markers.")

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

(defun djot--active-region-bounds ()
  "Return (BEG . END) for an active non-empty region, or nil."
  (when (and (use-region-p) (> (region-end) (region-beginning)))
    (cons (region-beginning) (region-end))))

(defun djot--line-ending-at (pos)
  "Return \"\\r\\n\" if the line containing POS ends with CR, else \"\\n\"."
  (save-excursion
    (goto-char pos)
    (let ((eol (line-end-position)))
      (if (and (> eol (line-beginning-position))
               (eq (char-before eol) ?\r)
               (eq (char-after eol) ?\n))
          "\r\n" "\n"))))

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

(defun djot--current-block ()
  "Return the top-level block at point or signal a user error.
At the end of an unterminated line, use its last character."
  (save-excursion
    (goto-char (djot--point-probe))
    (or (djot-block-at-point)
        (user-error "No Djot block at point"))))

(defun djot-mark-block ()
  "Select the top-level Djot block at point, including its attributes.
Place point at the beginning and mark after the final newline, if any."
  (interactive)
  (let ((block (djot--current-block)))
    (goto-char (plist-get block :beg))
    (push-mark (plist-get block :end) nil t)))

(defun djot-narrow-to-block ()
  "Restrict editing to the top-level Djot block at point.
Use \\[widen] to restore access to the whole buffer."
  (interactive)
  (let ((block (djot--current-block)))
    (narrow-to-region (plist-get block :beg) (plist-get block :end))))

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

(defun djot--quote-prefix-string (bol qdepth &optional blank-p)
  "Build a QDEPTH blockquote line prefix copied from BOL.
When BLANK-P is non-nil, omit a trailing space after the final `>' and
do not synthesize missing markers."
  (if (and blank-p (zerop qdepth))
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
                  (cond
                   ((and (or (not blank-p) (> rem 0))
                         (< (point) eol)
                         (djot--hspace-p (char-after)))
                    (push (char-to-string (char-after)) parts)
                    (forward-char 1))
                   ((not blank-p)
                    (push " " parts))))
              (setq done t))))
        (unless blank-p
          (while (> rem 0)
            (push "> " parts)
            (setq rem (1- rem))))
        (let ((res (apply #'concat (nreverse parts))))
          (if blank-p (string-trim-right res "[ \t]+") res))))))

(defun djot--quote-blank-prefix (bol qdepth)
  "Return a blank blockquote line prefix of QDEPTH markers based on BOL."
  (djot--quote-prefix-string bol qdepth t))

(defun djot--quote-cont-prefix (bol qdepth)
  "Extract a QDEPTH blockquote continuation prefix from the line at BOL."
  (djot--quote-prefix-string bol qdepth nil))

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
                   (let ((stop (aref lm 5)))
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

(defun djot--block-attr-cont-p (sub-beg sub-end path node)
  "Return non-nil if attribute/comment SUB-BEG..SUB-END is block-continued.
PATH gives the source tree enclosing NODE.  Multi-line groups require each
continuation line after SUB-BEG to match the enclosing container prefix
followed by at least one space and non-blank content."
  (save-excursion
    (goto-char sub-beg)
    (let ((first-eol (line-end-position)))
      (if (<= sub-end first-eol)
          t
        (let ((step-list (djot--container-attr-steps path node))
              (ok t))
          (forward-line 1)
          (while (and ok (< (point) sub-end))
            (let ((eol (min sub-end (line-end-position))))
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
                           (let ((eol (min limit (line-end-position))))
                             (skip-chars-forward " \t" eol)
                             (when (and (< (point) eol)
                                        (eq (char-after) ?\r)
                                        (eq (char-after (1+ (point))) ?\n))
                               (forward-char 1))
                             (= (point) eol))))
                    (progn
                      (goto-char (plist-get sub :end))
                      (forward-line 1)
                      (when (> qdepth 0)
                        (goto-char
                         (or (djot--skip-quote-prefix
                              (point) (min limit (line-end-position)) qdepth)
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

(defvar djot--fontify-buffers (make-hash-table :test #'eq)
  "Reusable hidden buffers keyed by major mode for code block fontification.
A value of `failed' caches a mode that errored during initialization.")

(defconst djot--code-block-excluded-modes
  '(fundamental-mode elisp-byte-code-mode rmail-mode image-mode
    tar-mode archive-mode doc-view-mode compilation-mode grep-mode
    eshell-mode help-mode so-long-mode zone-mode ses-mode
    ebrowse-tree-mode)
  "Viewer, application or interactive modes excluded from code blocks.")

(defvar-local djot--code-fontify-cache nil
  "Hash table mapping `(MODE . TEXT)' to relative fontified runs.")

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
  (let ((name (symbol-name sym)))
    (and (string-suffix-p "-ts-mode" name)
         (not (string-suffix-p "-base-mode" name))
         (not (string-suffix-p "-view-mode" name)))))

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
         (not (eq (gethash mode djot--fontify-buffers) 'failed))
         (not (eq (gethash target djot--fontify-buffers) 'failed))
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

(defun djot--anchor-lookup (locations raw-frag)
  "Resolve RAW-FRAG in heading LOCATIONS, trying exact then decoded IDs."
  (when (and (stringp raw-frag) (not (string-empty-p raw-frag)))
    (or (djot--navigation-lookup locations 'heading raw-frag)
        (let ((dec (djot--decode-link raw-frag)))
          (unless (equal dec raw-frag)
            (djot--navigation-lookup locations 'heading dec))))))

(defun djot--anchor-frag-matches-p (url want)
  "Return non-nil if `#fragment' URL matches heading ID WANT raw or decoded."
  (when (and (stringp url) (> (length url) 1) (eq (aref url 0) ?#))
    (let ((raw (substring url 1)))
      (or (equal raw want)
          (equal (djot--decode-link raw) want)))))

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

(defun djot--attr-hint-at-p ()
  "Scan forward from after `{' and return non-nil if an ID hint may exist.
Recognize unquoted `#', `id=', and nested hints inside quotes or comments
while advancing point monotonically in O(N) time."
  (let ((floor (point))
        has-brace has-id-ch result done)
    (while (not done)
      (skip-chars-forward "^}%\"#=")
      (pcase (char-after)
        (?# (setq result t done t))
        (?=
         (if (djot--attr-id-key-before-p floor)
             (setq result t done t)
           (forward-char 1)))
        (?\"
         (forward-char 1)
         (while (and (not result)
                     (progn
                       (skip-chars-forward "^\"\\\\{#=")
                       (and (not (eobp)) (not (eq (char-after) ?\")))))
           (pcase (char-after)
             (?\\
              (forward-char
               (if (memq (char-after (1+ (point))) '(?\" ?\\)) 2 1)))
             (?{ (setq has-brace t) (forward-char 1))
             (?#
              (setq has-id-ch t)
              (if (looking-at-p djot--explicit-fn-or-pct-re)
                  (setq result t)
                (forward-char 1)))
             (?= (setq has-id-ch t) (forward-char 1))))
         (cond
          (result (setq done t))
          ((eobp)
           (when (and has-brace has-id-ch)
             (setq result t))
           (setq done t))
          (t
           (forward-char 1)
           (when (and has-brace has-id-ch)
             (setq result t done t)))))
        (?%
         (forward-char 1)
         (while (and (not result)
                     (progn
                       (skip-chars-forward "^%}{#=")
                       (memq (char-after) '(?{ ?# ?=))))
           (pcase (char-after)
             (?{ (setq has-brace t) (forward-char 1))
             (?#
              (setq has-id-ch t)
              (if (looking-at-p djot--explicit-fn-or-pct-re)
                  (setq result t)
                (forward-char 1)))
             (?= (setq has-id-ch t) (forward-char 1))))
         (cond
          (result (setq done t))
          ((eq (char-after) ?%)
           (forward-char 1)
           (when (and has-brace has-id-ch)
             (setq result t done t)))
          (t
           (when (eq (char-after) ?})
             (forward-char 1))
           (when (and has-brace has-id-ch)
             (setq result t))
           (setq done t))))
        (?}
         (forward-char 1)
         (when (and has-brace has-id-ch)
           (setq result t))
         (setq done t))
        (_ (setq done t))))
    result))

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

(defun djot--buffer-has-footnote-ref-p ()
  "Return non-nil if the widened buffer has a `[^' footnote token."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (goto-char (point-min))
        (search-forward "[^" nil t)))))

(defun djot--wrap-anchor-observers
    (anchors on-block on-inline on-event unused-notes)
  "Wrap ON-BLOCK, ON-INLINE, ON-EVENT and UNUSED-NOTES to fill ANCHORS.
Record published non-heading explicit `{#id}' positions into the
`heading' table of ANCHORS in document order."
  (let ((publishing t)
        (images 0)
        (fnref-pos (make-hash-table :test #'equal))
        (fn-nums (make-hash-table :test #'equal))
        (fn-count 0)
        table-beg table-end
        blk-head blk-tail inl-head inl-tail
        last-text (last-end -1) frames tight-stack)
    (cl-labels
        ((q-push (kind pos block-p)
           (let ((cell (list (cons kind pos))))
             (if block-p
                 (progn
                   (if blk-tail (setcdr blk-tail cell) (setq blk-head cell))
                   (setq blk-tail cell))
               (if inl-tail (setcdr inl-tail cell) (setq inl-head cell))
               (setq inl-tail cell))))
         (q-pop (kind block-p)
           (let ((head (if block-p blk-head inl-head)))
             (when (and head (eq (caar head) kind))
               (prog1 (cdar head)
                 (if block-p
                     (unless (setq blk-head (cdr blk-head))
                       (setq blk-tail nil))
                   (unless (setq inl-head (cdr inl-head))
                     (setq inl-tail nil))))))))
      (list
       (lambda (type beg end body close)
         (when publishing
           (when (eq type 'table)
             (setq table-beg beg table-end end))
           (when (and (memq type '(paragraph code-block thematic-break
                                   table caption div blockquote list))
                      (or (not (eq type 'caption))
                          (and table-end
                               (>= beg table-beg)
                               (<= end table-end))))
             (q-push type (1+ beg) t)))
         (when on-block
           (funcall on-block type beg end body close)))
       (lambda (type text smap beg end from to)
         (when publishing
           (unless (eq text last-text)
             (setq last-text text last-end -1 frames nil))
           (while (and frames (>= beg (cadar frames)))
             (setq last-end (cddr (pop frames))))
           (let ((min-pos (if frames (caar frames) 0)))
             (cond
              ((memq type '(strong emphasis mark insert delete superscript
                            subscript code inline-math display-math
                            span link image footnote-ref))
               (q-push type
                       (and smap (1+ (djot--slice-map-pos smap beg)))
                       nil)
               (if (and from to (< from to)
                        (not (memq type '(code inline-math display-math
                                          footnote-ref)))
                        (not (and (eq type 'link)
                                  (eq (aref text beg) ?<))))
                   (progn
                     (push (cons from (cons to end)) frames)
                     (setq last-end -1))
                 (setq last-end end)))
              ((eq type 'attributes)
               (let ((floor (max last-end min-pos)))
                 (when (> beg floor)
                   (let ((w beg))
                     (while (and (> w floor)
                                 (not (aref djot--word-space-table
                                            (aref text (1- w)))))
                       (setq w (1- w)))
                     (when (< w beg)
                       (q-push 'span
                               (and smap (1+ (djot--slice-map-pos smap w)))
                               nil)))))
               (setq last-end end))
              ((eq type 'escape)
               (setq last-end (1+ beg)))
              ((not (memq type '(table-cell term)))
               (setq last-end end)))))
         (when on-inline
           (funcall on-inline type text smap beg end from to)))
       (lambda (ev ctx)
         (let ((head (car ev)))
           (cond
            ((eq head 'start)
             (let* ((kind (cadr ev))
                    (id (cdr (assoc "id" (nth 2 ev))))
                    (pos
                     (cond
                      ((memq kind '(paragraph code-block table caption
                                    div blockquote list))
                       (q-pop kind t))
                      ((memq kind '(strong emphasis mark insert delete
                                    superscript subscript code inline-math
                                    display-math span link image))
                       (q-pop kind nil)))))
               (when (eq kind 'footnote-item)
                 (let* ((meta (nth 3 ev))
                        (num (plist-get meta :num))
                        (label (plist-get meta :label))
                        (rpos (and label (gethash label fnref-pos)))
                        (dpos (or (and label
                                       (djot--navigation-lookup
                                        anchors (djot--ctx-footnotes ctx)
                                        label))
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
                 (djot--navigation-record
                  anchors 'heading id nil (1- pos)))))
            ((eq head 'thematic-break)
             (let ((pos (q-pop 'thematic-break t))
                   (id (cdr (assoc "id" (cadr ev)))))
               (when (and id pos (zerop images) (not (string-empty-p id)))
                 (djot--navigation-record
                  anchors 'heading id nil (1- pos)))))
            ((eq head 'footnote-ref)
             (let* ((pos (q-pop 'footnote-ref nil))
                    (label (cadr ev))
                    (id (cdr (assoc "id" (nth 2 ev))))
                    (num (or (gethash label fn-nums)
                             (puthash label (setq fn-count (1+ fn-count))
                                      fn-nums))))
               (when pos
                 (unless (gethash label fnref-pos)
                   (puthash label pos fnref-pos))
                 (when (and id (zerop images)
                            (not (string-empty-p id))
                            (not (equal id (format "fn%d" num)))
                            (not (equal id (format "fnref%d" num))))
                   (djot--navigation-record
                    anchors 'heading id nil (1- pos)))))))
           (setq tight-stack (djot--tight-stack-update ev tight-stack))
           (when (eq (cadr ev) 'image)
             (setq images (+ images (if (eq head 'start) 1 -1)))))
         (when on-event
           (funcall on-event ev ctx)))
       (lambda ()
         (setq publishing nil)
         (if (functionp unused-notes)
             (funcall unused-notes)
           unused-notes))))))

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
