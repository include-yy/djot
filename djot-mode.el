;;; djot-mode.el --- Major mode for Djot text -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Major mode for editing `.dj' and `.djot' documents, built on top of
;; `djot-incremental' so Font Lock, folding, navigation and structural
;; editing share one per-buffer block and source-path cache.
;;
;; File layout (bottom-up):
;;   1. Customization and faces
;;   2. Keymaps
;;   3. Shared block, prefix and observer-scan helpers
;;   4. Parser-driven Font Lock, language code blocks and markup hiding
;;   5. Section navigation, Imenu, Outline, folding and subtree commands
;;   6. Link navigation, Xref, Eldoc, CAPF completion and Lint
;;   7. Inline markup, links, footnotes and block structure templates
;;   8. Paragraph filling, list commands and smart line indentation
;;   9. Pipe table editing
;;  10. Dedicated code block editing (`djot-src-edit-mode')
;;  11. Inline image previews
;;  12. Context-sensitive dispatch, lifecycle hooks and major mode entry

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot-incremental)
(require 'font-lock)
(require 'imenu)
(require 'outline)
(require 'xref)

;;;; Customization and faces

(defcustom djot-list-indent-width 2
  "Number of spaces used to indent or dedent Djot list items."
  :type '(restricted-sexp
          :tag "Positive integer"
          :match-alternatives ((lambda (n) (and (integerp n) (> n 0)))))
  :group 'djot)

(defcustom djot-fontify-code-blocks t
  "When non-nil, fontify fenced code blocks using their language's major mode.
Set to nil to render all fenced code blocks uniformly with `djot-code'."
  :type 'boolean
  :group 'djot)

(defcustom djot-hide-markup nil
  "When non-nil, hide inline Djot delimiters and link destination suffixes.
Links and images with empty or whitespace-only labels stay visible.
Use `djot-toggle-markup-hiding' to toggle this in the current buffer."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'djot--markup-apply-state)
           (dolist (buf (buffer-list))
             (with-current-buffer buf
               (when (and (derived-mode-p 'djot-mode)
                          (not (local-variable-p sym)))
                 (djot--markup-apply-state val t)
                 (when (and val font-lock-mode)
                   (djot--markup-reveal-update)))))))
  :group 'djot)

(defcustom djot-hide-markup-auto-reveal t
  "When non-nil, reveal concealed inline markup while point is inside it.
This takes effect only when `djot-hide-markup' is enabled."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'djot--markup-reveal-update)
           (dolist (buf (buffer-list))
             (with-current-buffer buf
               (when (and (derived-mode-p 'djot-mode)
                          (not (local-variable-p sym)))
                 (djot--markup-reveal-update))))))
  :group 'djot)

(defcustom djot-inline-image-max-width nil
  "Maximum pixel width for inline image previews in `djot-mode'.
When nil, fit images to the displaying window width (or keep natural
size when not displayed).  When a positive integer, scale wider images
down to at most that many pixels without enlarging smaller ones.  When
`original', display images at their natural size."
  :type '(choice (const :tag "Fit window width" nil)
                 (restricted-sexp
                  :tag "Max pixels"
                  :match-alternatives
                  ((lambda (n) (and (integerp n) (> n 0)))))
                 (const :tag "Original size" original))
  :group 'djot)

(defcustom djot-startup-with-inline-images nil
  "When non-nil, display local inline images when enabling `djot-mode'."
  :type 'boolean
  :group 'djot)

(defcustom djot-fontify-code-block-max-size 8192
  "Maximum body size in characters for language-specific code fontification.
Fenced code blocks larger than this fall back to `djot-code'.
Set to nil for no limit."
  :type '(choice (natnum :tag "Max characters")
                 (const :tag "Unlimited" nil))
  :group 'djot)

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

(defcustom djot-structure-template-alist
  '((?s "code" "Code block")
    (?d "div" "Fenced div")
    (?q "quote" "Blockquote")
    (?h "html" "Raw HTML block")
    (?c "comment" "Comment block")
    (?t "table" "Pipe table"))
  "Single-key structure templates for `djot-insert-structure-template'.
Each entry has the form (KEY TYPE DESCRIPTION)."
  :type '(repeat (list character
                       (choice (const "code")
                               (const "div")
                               (const "quote")
                               (const "html")
                               (const "comment")
                               (const "table"))
                       string))
  :group 'djot)

(defface djot-heading
  '((t :inherit (bold font-lock-function-name-face)))
  "Base face for heading text."
  :group 'djot)

(defface djot-heading-1
  '((t :inherit (outline-1 djot-heading)))
  "Level 1 heading text."
  :group 'djot)

(defface djot-heading-2
  '((t :inherit (outline-2 djot-heading)))
  "Level 2 heading text."
  :group 'djot)

(defface djot-heading-3
  '((t :inherit (outline-3 djot-heading)))
  "Level 3 heading text."
  :group 'djot)

(defface djot-heading-4
  '((t :inherit (outline-4 djot-heading)))
  "Level 4 heading text."
  :group 'djot)

(defface djot-heading-5
  '((t :inherit (outline-5 djot-heading)))
  "Level 5 heading text."
  :group 'djot)

(defface djot-heading-6
  '((t :inherit (outline-6 djot-heading)))
  "Level 6 (and deeper) heading text."
  :group 'djot)

(defconst djot--heading-faces
  [djot-heading-1 djot-heading-2 djot-heading-3
   djot-heading-4 djot-heading-5 djot-heading-6]
  "Faces for heading levels 1 through 6.")

(defface djot-markup
  '((t :inherit font-lock-comment-delimiter-face))
  "Visible formatting delimiters and block markers."
  :group 'djot)

(defface djot-blockquote
  '((t :inherit font-lock-doc-face))
  "Blockquote body text."
  :group 'djot)

(defface djot-list-marker
  '((t :inherit font-lock-builtin-face))
  "List, task and definition list markers."
  :group 'djot)

(defface djot-term
  '((t :inherit bold))
  "Definition list term text."
  :group 'djot)

(defface djot-table-delimiter
  '((t :inherit djot-markup))
  "Table column pipes and separator rows."
  :group 'djot)

(defface djot-table-header
  '((t :inherit bold))
  "Table header row cells."
  :group 'djot)

(defface djot-caption
  '((t :inherit font-lock-doc-face))
  "Table caption text."
  :group 'djot)

(defface djot-code
  '((t :inherit (font-lock-string-face fixed-pitch)))
  "Inline code, raw spans and fallback fenced code bodies."
  :group 'djot)

(defface djot-code-block
  '((t :inherit fixed-pitch))
  "Base face for language-fontified fenced code bodies."
  :group 'djot)

(defface djot-link
  '((t :inherit link))
  "Link labels, image descriptions and footnote references."
  :group 'djot)

(defface djot-link-target
  '((t :inherit font-lock-constant-face))
  "Link destinations, reference labels and link definitions."
  :group 'djot)

(defface djot-deletion
  '((t :inherit error :strike-through t))
  "Text marked for deletion."
  :group 'djot)

;;;; Keymaps

(defvar-keymap djot-style-map
  :doc "Keymap for Djot inline markup and template insertion."
  "b" #'djot-toggle-strong
  "e" #'djot-toggle-emph
  "c" #'djot-toggle-code
  "m" #'djot-toggle-mark
  "d" #'djot-toggle-delete
  "i" #'djot-toggle-insert
  "^" #'djot-toggle-superscript
  "~" #'djot-toggle-subscript
  "s" #'djot-toggle-span
  "f" #'djot-insert-footnote
  "C" #'djot-insert-code-block)

(defvar-keymap djot-table-map
  :doc "Keymap for Djot pipe table editing."
  "a" #'djot-table-align
  "r" #'djot-table-insert-row
  "R" #'djot-table-delete-row
  "c" #'djot-table-insert-column
  "C" #'djot-table-delete-column
  "n" #'djot-table-next-cell
  "p" #'djot-table-previous-cell)

(defvar-keymap djot-mode-map
  :doc "Keymap for `djot-mode'."
  "C-c C-SPC"   #'djot-mark-block
  "C-c C-@"     #'djot-mark-block
  "C-c @"       #'djot-mark-subtree
  "C-x n b"     #'djot-narrow-to-block
  "C-x n s"     #'djot-narrow-to-subtree
  "C-c C-n"     #'djot-next-visible-heading
  "C-c C-p"     #'djot-previous-visible-heading
  "C-c C-f"     #'djot-forward-heading-same-level
  "C-c C-b"     #'djot-backward-heading-same-level
  "C-c C-u"     #'djot-up-heading
  "C-c C-j"     #'djot-goto
  "C-c C-o"     #'djot-follow-link
  "C-c C-l"     #'djot-insert-link
  "C-c '"       #'djot-edit-code-block
  "C-c C-,"     #'djot-insert-structure-template
  "C-c C-s"     djot-style-map
  "C-c C-t"     djot-table-map
  "C-c C-c"     #'djot-ctrl-c-ctrl-c
  "C-c C-x C-v" #'djot-toggle-inline-images
  "C-c C-x C-m" #'djot-toggle-markup-hiding
  "C-c C-x f"   #'djot-footnote-action
  "M-RET"       #'djot-meta-return
  "M-S-<return>" #'djot-insert-todo-item
  "C-<return>"  #'djot-insert-heading-respect-content
  "C-c <left>"  #'djot-dedent-item
  "C-c <right>" #'djot-indent-item
  "M-<left>"    '(menu-item "" djot-promote-or-dedent
                            :filter djot--meta-lr-key-filter)
  "M-<right>"   '(menu-item "" djot-demote-or-indent
                            :filter djot--meta-lr-key-filter)
  "M-S-<left>"  '(menu-item "" djot-promote-subtree-or-dedent
                            :filter djot--meta-lr-key-filter)
  "M-S-<right>" '(menu-item "" djot-demote-subtree-or-indent
                            :filter djot--meta-lr-key-filter)
  "M-S-<up>"    '(menu-item "" djot-table-delete-row
                            :filter djot--table-row-key-filter)
  "M-S-<down>"  '(menu-item "" djot-table-insert-row
                            :filter djot--table-row-key-filter)
  "M-<up>"      #'djot-move-up
  "M-<down>"    #'djot-move-down
  "C-c <"       #'djot-promote-heading
  "C-c >"       #'djot-demote-heading
  "C-c C-v"     #'djot-render-buffer
  "C-c C-e"     #'djot-export
  "TAB"         '(menu-item "" djot-cycle
                            :filter djot--tab-key-filter)
  "<backtab>"   '(menu-item "" djot-global-cycle
                            :filter djot--backtab-key-filter))

;;;; Shared block and prefix helpers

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
          (pcase (plist-get item :type)
            ('blockquote (push 'blockquote steps))
            ((or 'list-item 'footnote-definition)
             (let* ((ibeg (plist-get item :beg))
                    (need (1+ (- ibeg (cdr (djot--quote-prefix-info ibeg))))))
               (if (integerp (car steps))
                   (setcar steps need)
                 (push need steps)))))))))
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
  (djot--make-parser (buffer-substring-no-properties beg end) nil observer))

(defun djot--navigation-unused-notes (parser &optional observer)
  "Read links inside definitions not reached by PARSER using OBSERVER."
  ;; Unpublished notes can contain links but cannot supply HTML anchors.
  (let* ((ctx (djot-parser--ctx parser))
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

;;;; Parser-driven Font Lock

(defun djot--font-lock-face (type)
  "Return the face for the contents of a source element of TYPE."
  (pcase type
    ('heading 'djot-heading)
    ('blockquote 'djot-blockquote)
    ('term 'djot-term)
    ('caption 'djot-caption)
    ('strong 'bold)
    ('emphasis 'italic)
    ('mark 'highlight)
    ('insert 'success)
    ('delete 'djot-deletion)
    ((or 'code 'raw-inline 'code-block 'raw-block) 'djot-code)
    ((or 'link 'image 'footnote-ref) 'djot-link)
    ('link-definition 'djot-link-target)
    ((or 'inline-math 'display-math 'symbol 'superscript 'subscript)
     'font-lock-constant-face)
    ('comment 'font-lock-comment-face)
    ((or 'attributes 'thematic-break) 'djot-markup)))

(defun djot--font-lock-paint (beg end face start limit)
  "Add FACE to BEG..END clipped to the current START..LIMIT request."
  (when (and face (< (max beg start) (min end limit)))
    (add-face-text-property (max beg start) (min end limit) face)))

(defun djot--font-lock-paint-lines (beg end qdepth face start limit)
  "Add FACE to BEG..END within START..LIMIT, skipping QDEPTH quote markers."
  (if (<= qdepth 0)
      (djot--font-lock-paint beg end face start limit)
    (let ((a (max beg start))
          (b (min end limit)))
      (when (and face (< a b))
        (save-excursion
          (goto-char a)
          (while (< (point) b)
            (let* ((lstart (point))
                   (eol (line-end-position))
                   (lend (min eol b))
                   (bol (line-beginning-position))
                   (cstart (max lstart
                                (or (djot--skip-quote-prefix bol eol qdepth)
                                    bol))))
              (djot--font-lock-paint cstart lend face start limit)
              (goto-char lend)
              (when (< (point) b)
                (forward-char 1)))))))))

(defun djot--font-lock-cont-lines (beg end start limit fn)
  "Call FN with `(POS LEND)' on continuation lines of BEG..END in START..LIMIT.
POS is the first non-horizontal-space position after matching quote markers."
  (save-excursion
    (goto-char beg)
    (let ((first-end (line-end-position))
          (qdepth (djot--quote-depth-before beg))
          (stop (min end limit)))
      (when (< first-end stop)
        (goto-char (max (1+ first-end) start))
        (forward-line 0)
        (when (<= (point) first-end)
          (forward-line 1))
        (while (< (point) stop)
          (let* ((lend (min (line-end-position) end))
                 (q (djot--skip-quote-prefix (point) lend qdepth)))
            (when q
              (while (and (< q lend) (djot--hspace-p (char-after q)))
                (setq q (1+ q)))
              (funcall fn q lend)))
          (forward-line 1))))))

(defun djot--font-lock-heading (beg end from start limit)
  "Paint a heading spanning BEG..END with marker BEG..FROM within START..LIMIT."
  (let ((p beg)
        (level 0)
        (qdepth (djot--quote-depth-before beg))
        (stop (or from end)))
    (while (and (< p stop) (eq (char-after p) ?#))
      (setq p (1+ p) level (1+ level)))
    (let ((face (if (> level 0)
                    (aref djot--heading-faces (min 5 (1- level)))
                  'djot-heading)))
      (when from
        (djot--font-lock-paint beg from 'djot-markup start limit))
      (djot--font-lock-paint-lines (or from beg) end qdepth face start limit)
      ;; Paint matching continuation `#...' markers on multiline headings.
      (when (and (> level 0) (< (max beg start) (min end limit)))
        (djot--font-lock-cont-lines
         beg end start limit
         (lambda (q lend)
           (let ((h q))
             (while (and (< h lend) (eq (char-after h) ?#))
               (setq h (1+ h)))
             (when (and (= (- h q) level)
                        (or (= h lend)
                            (djot--hspace-p (char-after h))
                            (eq (char-after h) ?\r)))
               (djot--font-lock-paint q h 'djot-markup start limit)))))))))

(defun djot--font-lock-blockquote (beg end from start limit)
  "Paint blockquote BEG..END (first `>' BEG..FROM) within START..LIMIT."
  (let ((qdepth (djot--quote-depth-before beg)))
    (when from
      (djot--font-lock-paint beg from 'djot-markup start limit))
    (djot--font-lock-paint-lines
     (or from beg) end qdepth 'djot-blockquote start limit)
    (djot--font-lock-cont-lines
     beg end start limit
     (lambda (q lend)
       (when (and (< q lend) (djot--quote-marker-at-p q))
         (djot--font-lock-paint q (1+ q) 'djot-markup start limit))))))

(defun djot--table-sep-span (lbeg lend qdepth)
  "Return (PIPE-BEG . PIPE-END) if LBEG..LEND is a table separator row.
QDEPTH leading `>' quote markers are stripped first."
  (when (and (> lend lbeg) (eq (char-before lend) ?\r))
    (setq lend (1- lend)))
  (when-let* ((q (djot--skip-quote-prefix lbeg lend qdepth)))
    (while (and (< q lend) (djot--hspace-p (char-after q)))
      (setq q (1+ q)))
    (when (and (< q lend) (eq (char-after q) ?|))
      (let* ((line (buffer-substring-no-properties q lend))
             (parsed (djot--table-row line 0 (length line))))
        (when (eq (car parsed) 'sep)
          (let ((e lend))
            (while (and (> e q) (djot--hspace-p (char-before e)))
              (setq e (1- e)))
            (cons q e)))))))

(defun djot--table-body-line-p (lbeg lend qdepth)
  "Return non-nil if LBEG..LEND has a leading `|' after QDEPTH quote markers."
  (when-let* ((q (djot--skip-quote-prefix lbeg lend qdepth)))
    (while (and (< q lend) (djot--hspace-p (char-after q)))
      (setq q (1+ q)))
    (and (< q lend) (eq (char-after q) ?|))))

(defun djot--table-in-body-p (beg lbeg qdepth)
  "Return non-nil when LBEG lies in the pipe-table body starting at BEG.
QDEPTH is the blockquote depth of BEG.  A table body consists solely of
contiguous `|' lines, whereas a caption follows a non-pipe or blank line."
  (save-excursion
    (goto-char lbeg)
    (let ((ok t))
      (while (and ok (> (point) beg))
        (forward-line -1)
        (when (> (point) beg)
          (let ((p (point))
                (e (line-end-position)))
            (when (and (> e p) (eq (char-before e) ?\r))
              (setq e (1- e)))
            (unless (djot--table-body-line-p p e qdepth)
              (setq ok nil)))))
      ok)))

(defun djot--font-lock-table (beg end start limit)
  "Paint separator rows inside table BEG..END within START..LIMIT."
  (let ((qdepth (djot--quote-depth-before beg))
        (stop (min end limit)))
    (save-excursion
      (goto-char (max beg start))
      (forward-line 0)
      (let ((in-body (djot--table-in-body-p beg (point) qdepth)))
        (while (and in-body (< (point) stop))
          (let* ((lbeg (point))
                 (lend (min (line-end-position) end))
                 (tlim (if (and (> lend lbeg)
                                (eq (char-before lend) ?\r))
                           (1- lend)
                         lend)))
            (if (and (> lbeg beg)
                     (not (djot--table-body-line-p lbeg tlim qdepth)))
                (setq in-body nil)
              (when-let* ((span (djot--table-sep-span lbeg lend qdepth)))
                (djot--font-lock-paint
                 (car span) (cdr span) 'djot-table-delimiter start limit))))
          (forward-line 1))))))

(defun djot--font-lock-table-row (beg end start limit)
  "Paint column pipes and header cells in BEG..END clipped to START..LIMIT."
  (let* ((qdepth (djot--quote-depth-before beg))
         (head (save-excursion
                 (goto-char end)
                 (let ((next-beg (1+ (line-end-position))))
                   (and (< next-beg (point-max))
                        (progn (goto-char next-beg) t)
                        (djot--table-sep-span
                         next-beg (line-end-position) qdepth)))))
         (line (buffer-substring-no-properties beg end))
         (len (length line))
         (i 1)
         (seg 1))
    (when (and (> len 0) (eq (aref line 0) ?|))
      (djot--font-lock-paint beg (1+ beg) 'djot-table-delimiter start limit))
    (while (and i (< i len))
      (let ((hit (string-match-p "[\\`|]" line i)))
        (if (not hit)
            (setq i len)
          (let ((ch (aref line hit)))
            (cond
             ((eq ch ?|)
              (when (and head (> hit seg))
                (djot--font-lock-paint
                 (+ beg seg) (+ beg hit) 'djot-table-header start limit))
              (djot--font-lock-paint
               (+ beg hit) (+ beg hit 1) 'djot-table-delimiter start limit)
              (setq i (1+ hit) seg i))
             ((eq ch ?`)
              (setq i (djot--table-code-end line hit (1- len) nil)))
             (t
              (setq i (+ hit 2))))))))))

;;;; Code block language fontification

(defvar treesit-auto-install-grammar)

(defvar djot--fontify-buffers (make-hash-table :test #'eq)
  "Reusable hidden buffers keyed by major mode for code block fontification.
A value of `failed' caches a mode that errored during initialization.")

(defvar djot--fontifying-code-block nil
  "Non-nil while fontifying an embedded code block to prevent recursion.")

(defconst djot--code-fontify-cache-limit 128
  "Maximum cached code-block fontification entries per buffer.")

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

(defun djot--fontify-buffer-for-mode (mode)
  "Return a reusable hidden fontification buffer initialized in MODE, or nil."
  (let ((entry (gethash mode djot--fontify-buffers)))
    (cond
     ((eq entry 'failed) nil)
     ((and (bufferp entry) (buffer-live-p entry)) entry)
     (t
      (let ((buf (generate-new-buffer (format " *djot-fontify:%s*" mode)))
            kept)
        (unwind-protect
            (condition-case nil
                (with-current-buffer buf
                  (save-match-data
                    (buffer-disable-undo)
                    (let ((djot--fontifying-code-block t)
                          (inhibit-message t)
                          (message-log-max nil)
                          (enable-local-variables nil)
                          (buffer-file-name nil)
                          (vc-handled-backends nil)
                          (font-lock-verbose nil)
                          (treesit-auto-install-grammar nil))
                      (delay-mode-hooks (funcall mode))
                      (when (or (eq major-mode 'fundamental-mode)
                                (derived-mode-p 'djot-mode))
                        (error "Not a usable code-block major mode: %s" mode))
                      (setq buffer-read-only nil)
                      (unless (djot--ts-mode-ready-p mode)
                        (error "Tree-sitter grammar unavailable for %s" mode))
                      (font-lock-set-defaults)))
                  (puthash mode buf djot--fontify-buffers)
                  (setq kept t)
                  buf)
              (error
               (puthash mode 'failed djot--fontify-buffers)
               nil))
          (unless kept
            (when (buffer-live-p buf) (kill-buffer buf)))))))))

(defun djot--code-block-extract (beg body-beg body-end)
  "Extract code body BODY-BEG..BODY-END for fence starting at BEG.
Return `(TEXT . LINE-MAP)', where LINE-MAP is nil when unprefixed."
  (pcase-let* ((`(,qdepth . ,after-q) (djot--quote-prefix-info beg))
               (indent (- beg after-q)))
    (if (and (= qdepth 0) (= indent 0)
             (not (save-match-data
                    (save-excursion
                      (goto-char body-beg)
                      (search-forward "\r\n" body-end t)))))
        (cons (buffer-substring-no-properties body-beg body-end) nil)
      (djot--strip-code-body body-beg body-end qdepth indent t))))

(defun djot--code-block-fontify-runs (mode text)
  "Fontify TEXT in MODE and return relative face spans or `fallback'.
Each span is `(BEG END . FACE)' using 1-based positions in TEXT."
  (let* ((djot--fontifying-code-block t)
         (buf (djot--fontify-buffer-for-mode mode)))
    (if (not buf)
        'fallback
      (condition-case nil
          (with-current-buffer buf
            (save-match-data
              (let ((inhibit-read-only t)
                    (inhibit-message t)
                    (message-log-max nil)
                    (font-lock-verbose nil))
                (widen)
                ;; Only the source buffer is being silently fontified.
                ;; Let the language mode invalidate its own syntax state.
                (let ((inhibit-modification-hooks nil))
                  (erase-buffer)
                  (setq font-lock-syntactically-fontified 0)
                  (insert text))
                (when (fboundp 'syntax-ppss-flush-cache)
                  (syntax-ppss-flush-cache (point-min)))
                (font-lock-fontify-region (point-min) (point-max))))
            (let ((pos (point-min))
                  (end (point-max))
                  runs)
              (while (< pos end)
                (let* ((face (or (get-text-property pos 'face)
                                 (get-text-property pos 'font-lock-face)))
                       (next (min (next-single-property-change
                                   pos 'face nil end)
                                  (next-single-property-change
                                   pos 'font-lock-face nil end))))
                  (when face
                    (push (cons pos (cons next face)) runs))
                  (setq pos next)))
              (nreverse runs)))
        (error 'fallback)))))

(defun djot--code-block-cached-runs (mode text)
  "Return cached relative fontification spans for MODE and TEXT, or `fallback'."
  (unless (hash-table-p djot--code-fontify-cache)
    (setq djot--code-fontify-cache (make-hash-table :test #'equal)))
  (let* ((key (cons mode text))
         (cached (gethash key djot--code-fontify-cache 'miss)))
    (if (not (eq cached 'miss))
        cached
      (when (>= (hash-table-count djot--code-fontify-cache)
                djot--code-fontify-cache-limit)
        (clrhash djot--code-fontify-cache))
      (let ((runs (djot--code-block-fontify-runs mode text)))
        (when (or (not (eq runs 'fallback))
                  (eq (gethash mode djot--fontify-buffers) 'failed))
          (puthash key runs djot--code-fontify-cache))
        runs))))

(defun djot--paint-code-runs (spans line-map body-beg start limit)
  "Paint relative SPANS at BODY-BEG (or via LINE-MAP) within START..LIMIT."
  (if (not line-map)
      (let ((delta (1- body-beg)))
        (dolist (span spans)
          (djot--font-lock-paint
           (+ delta (car span)) (+ delta (cadr span)) (cddr span)
           start limit)))
    (let ((idx 0)
          (mlen (length line-map)))
      (dolist (span spans)
        (let ((pos (car span))
              (next (cadr span))
              (face (cddr span)))
          (while (and (< idx mlen)
                      (<= (cadr (aref line-map idx)) pos))
            (setq idx (1+ idx)))
          (let ((j idx))
            (while (and (< j mlen)
                        (< (car (aref line-map j)) next))
              (let* ((seg (aref line-map j))
                     (s (max pos (car seg)))
                     (e (min next (cadr seg)))
                     (b (nth 2 seg)))
                (when (< s e)
                  (djot--font-lock-paint
                   (+ b (- s (car seg))) (+ b (- e (car seg))) face
                   start limit)))
              (setq j (1+ j)))))))))

(defun djot--font-lock-code-block (beg end from close start limit)
  "Paint code block BEG..END within START..LIMIT.
FROM ends the opener.  CLOSE starts the closing fence after any
container prefix or indentation, or is nil for an unclosed block."
  (when from
    (djot--font-lock-paint beg from 'djot-markup start limit))
  (let ((handled nil)
        (body-stop (if close
                       (save-excursion (goto-char close)
                                       (line-beginning-position))
                     end)))
    (when (and djot-fontify-code-blocks
               (not djot--fontifying-code-block)
               from)
      (let ((body-start (save-excursion (goto-char from)
                                        (1+ (line-end-position)))))
        (when (and (< body-start body-stop)
                   (or (null djot-fontify-code-block-max-size)
                       (<= (- body-stop body-start)
                           djot-fontify-code-block-max-size)))
          (let* ((fence (djot--code-fence-match
                         (buffer-substring-no-properties beg from)))
                 (modes (and fence (djot--code-block-modes (nth 2 fence))))
                 (need-body (and (< body-start limit) (> body-stop start)))
                 (ext (and modes need-body
                           (djot--code-block-extract
                            beg body-start body-stop))))
            (while (and modes (not handled))
              (let ((mode (pop modes)))
                (if (not need-body)
                    ;; Request touches only fence lines; confirm the mode buffer
                    ;; is usable without running font-lock on the body.
                    (when (djot--fontify-buffer-for-mode mode)
                      (setq handled t))
                  (when (consp ext)
                    (pcase-let* ((`(,text . ,line-map) ext)
                                 (runs (djot--code-block-cached-runs
                                        mode text)))
                      (unless (eq runs 'fallback)
                        (if (not line-map)
                            (djot--font-lock-paint
                             body-start body-stop 'djot-code-block start limit)
                          (dotimes (i (length line-map))
                            (let* ((seg (aref line-map i))
                                   (b (nth 2 seg))
                                   (e (+ b (- (cadr seg) (car seg)))))
                              (djot--font-lock-paint
                               b e 'djot-code-block start limit))))
                        (djot--paint-code-runs
                         runs line-map body-start start limit)
                        (setq handled t)))))))))))
    (unless handled
      (let ((body-beg (or from beg)))
        (djot--font-lock-paint-lines
         body-beg (max body-beg body-stop) (djot--quote-depth-before beg)
         'djot-code start limit))))
  (when close
    (djot--font-lock-paint close end 'djot-markup start limit)))

;;;; Inline markup hiding

(defconst djot--concealable-types
  '(strong emphasis code raw-inline mark insert delete
    superscript subscript span link image)
  "Inline element types whose opening and closing markers can be hidden.")

(defvar-local djot--markup-concealed-p nil
  "Non-nil when `djot-markup' invisibility has been applied in this buffer.")

(defvar-local djot--revealed-spans nil
  "Sorted list of (BEG . END) marker spans temporarily revealed around point.")

(defvar-local djot--revealed-tick nil
  "Buffer modification tick when `djot--revealed-spans' was recorded.")

(defvar-local djot--reveal-beg nil
  "Reusable start marker bounding the currently revealed markup range.")

(defvar-local djot--reveal-end nil
  "Reusable end marker bounding the currently revealed markup range.")

(defvar-local djot--reveal-point nil
  "Reusable marker holding point for non-windowed reveal updates.")

(defvar-local djot--font-lock-tick nil
  "Last `buffer-chars-modified-tick' seen by widened Djot Font Lock.")

(defun djot--markup-has-visible-content-p (from to)
  "Return non-nil if FROM..TO has at least one non-whitespace char."
  (and (< from to)
       (save-excursion
         (goto-char from)
         (< (skip-chars-forward " \t\r\n" to) (- to from)))))

(defun djot--markup-concealable-p (type open close from to)
  "Return non-nil when TYPE with OPEN or CLOSE and body FROM..TO hides."
  (and (memq type djot--concealable-types)
       (or open close)
       (djot--markup-has-visible-content-p from to)))

(defun djot--markup-clear-invisible (beg end)
  "Remove `djot-markup' invisibility in BEG..END without touching others."
  (let ((pos beg))
    (while (< pos end)
      (let ((next (next-single-property-change pos 'invisible nil end)))
        (when (eq (get-text-property pos 'invisible) 'djot-markup)
          (remove-text-properties pos next '(invisible nil)))
        (setq pos next)))))

(defun djot--markup-clear-range (beg end)
  "Clear Djot markup hiding properties in BEG..END."
  (when (< beg end)
    (djot--markup-clear-invisible beg end)
    (remove-text-properties beg end '(djot-conceal nil))))

(defun djot--markup-hide-span (beg end)
  "Hide BEG..END without replacing another owner's invisibility."
  (while (< beg end)
    (let ((next (next-single-property-change beg 'invisible nil end)))
      (unless (get-text-property beg 'invisible)
        (put-text-property beg next 'invisible 'djot-markup))
      (setq beg next))))

(defsubst djot--markup-base-buffer ()
  "Return the base buffer owning shared text properties."
  (or (buffer-base-buffer) (current-buffer)))

(defsubst djot--local-marker-pos (m)
  "Return M's position when M belongs to the current buffer, else nil."
  (and (markerp m) (eq (marker-buffer m) (current-buffer))
       (marker-position m)))

(defun djot--remove-invisibility-spec (elem)
  "Remove ELEM from `buffer-invisibility-spec' without mutating shared conses."
  (when (consp buffer-invisibility-spec)
    (setq buffer-invisibility-spec
          (remove elem buffer-invisibility-spec))))

(defun djot--has-shared-text-state-p (buf)
  "Return non-nil when BUF has live shared Font Lock or reveal state."
  (with-current-buffer buf
    (or djot--font-lock-tick
        djot--revealed-spans
        (djot--local-marker-pos djot--reveal-beg))))

(defun djot--shared-text-owner (&optional exclude)
  "Return the live `djot-mode' buffer owning shared Font Lock/reveal state.
Prefer the base buffer when it is active in `djot-mode'; otherwise pick
a consistent live `djot-mode' indirect buffer sharing the same text.
Ignore EXCLUDE when selecting a fallback owner."
  (let ((base (djot--markup-base-buffer)))
    (if (and (not (eq base exclude))
             (eq (buffer-local-value 'djot--mode-owner base) base))
        base
      (let (owner owned-fb live-fb)
        (dolist (buf (buffer-list)
                     (or owner owned-fb live-fb (current-buffer)))
          (when (and (buffer-live-p buf)
                     (not (eq buf exclude))
                     (eq (buffer-base-buffer buf) base))
            (cond
             ((eq (buffer-local-value 'djot--mode-owner buf) buf)
              (when (or (not owned-fb)
                        (string< (buffer-name buf) (buffer-name owned-fb)))
                (setq owned-fb buf))
              (when (and (not owner) (djot--has-shared-text-state-p buf))
                (setq owner buf)))
             ((with-current-buffer buf (derived-mode-p 'djot-mode))
              (when (or (not live-fb)
                        (string< (buffer-name buf) (buffer-name live-fb)))
                (setq live-fb buf))))))))))

(defun djot--markup-set-bounds-on (buf beg end)
  "Set revealed outer bounds BEG..END on BUF's reusable markers."
  (with-current-buffer buf
    (if (and beg end (< beg end))
        (progn
          (unless (and (markerp djot--reveal-beg)
                       (eq (marker-buffer djot--reveal-beg) buf))
            (setq djot--reveal-beg (make-marker)))
          (unless (and (markerp djot--reveal-end)
                       (eq (marker-buffer djot--reveal-end) buf))
            (setq djot--reveal-end (make-marker)))
          (set-marker djot--reveal-beg beg)
          (set-marker djot--reveal-end end))
      (when (and (markerp djot--reveal-beg)
                 (eq (marker-buffer djot--reveal-beg) buf))
        (set-marker djot--reveal-beg nil))
      (when (and (markerp djot--reveal-end)
                 (eq (marker-buffer djot--reveal-end) buf))
        (set-marker djot--reveal-end nil))
      (setq djot--reveal-beg nil
            djot--reveal-end nil))))

(defun djot--markup-clear-revealed-state ()
  "Reset shared revealed-markup state on the shared owner buffer."
  (let ((owner (djot--shared-text-owner)))
    (with-current-buffer owner
      (setq djot--revealed-spans nil
            djot--revealed-tick nil))
    (djot--markup-set-bounds-on owner nil nil)))

(defun djot--handoff-shared-text-state (from to)
  "Move shared Font Lock tick and revealed-markup state from FROM to TO."
  (when (and (buffer-live-p from) (buffer-live-p to) (not (eq from to)))
    (with-current-buffer to
      (unless (eq djot--mode-owner to)
        (djot--detach-cloned-locals)))
    (let (ftick spans rtick rbeg rend)
      (with-current-buffer from
        (setq ftick djot--font-lock-tick
              spans djot--revealed-spans
              rtick djot--revealed-tick
              rbeg (djot--local-marker-pos djot--reveal-beg)
              rend (djot--local-marker-pos djot--reveal-end)
              djot--font-lock-tick nil
              djot--revealed-spans nil
              djot--revealed-tick nil))
      (djot--markup-set-bounds-on from nil nil)
      (with-current-buffer to
        (setq djot--font-lock-tick ftick
              djot--revealed-spans spans
              djot--revealed-tick rtick))
      (djot--markup-set-bounds-on to rbeg rend))))

(defun djot--markup-span-before-p (a b)
  "Return non-nil when span A precedes B by start and then end."
  (or (< (car a) (car b))
      (and (= (car a) (car b)) (< (cdr a) (cdr b)))))

(defun djot--markup-note-revealed (beg end open-span close-span)
  "Record BEG..END and its OPEN-SPAN / CLOSE-SPAN as currently revealed."
  (let ((owner (djot--shared-text-owner)))
    (with-current-buffer owner
      (let ((tick (buffer-chars-modified-tick)))
        (unless (eq tick djot--revealed-tick)
          (setq djot--revealed-spans nil
                djot--revealed-tick tick)
          (djot--markup-set-bounds-on owner nil nil))
        ;; Font Lock can revisit ancestors in multiple chunks.  Order and
        ;; deduplicate the shared list once at the end of the matcher pass.
        (when open-span (push open-span djot--revealed-spans))
        (when close-span (push close-span djot--revealed-spans))
        (let* ((old-beg (djot--local-marker-pos djot--reveal-beg))
               (old-end (djot--local-marker-pos djot--reveal-end))
               (nbeg (if old-beg (min old-beg beg) beg))
               (nend (if old-end (max old-end end) end)))
          (djot--markup-set-bounds-on owner nbeg nend))))))

(defun djot--markup-shares-text-p (buf)
  "Return non-nil if BUF shares text with the current buffer and hides markup."
  (and (buffer-live-p buf)
       (eq (or (buffer-base-buffer buf) buf)
           (djot--markup-base-buffer))
       (with-current-buffer buf
         (and (derived-mode-p 'djot-mode)
              djot-hide-markup
              djot--markup-concealed-p))))

(defvar djot--font-lock-saved-point nil
  "Cons `(BUFFER . POS)' saving `selected-window' point during Font Lock.")

(defvar djot--font-lock-conceal-p nil
  "Non-nil while `djot--font-lock-match' should maintain markup hiding.")

(defun djot--markup-active-point ()
  "Return the active cursor position for markup auto-reveal, or nil.
A selected window on a buffer sharing this text that hides markup wins,
since hiding properties are shared and that cursor is being edited."
  (let* ((sel (selected-window))
         (sel-buf (window-buffer sel))
         (hide-here (and djot-hide-markup djot--markup-concealed-p))
         (target-buf (if hide-here
                         (current-buffer)
                       (djot--markup-shared-active-p)))
         (win (cond
               ((djot--markup-shares-text-p sel-buf) sel)
               (target-buf (get-buffer-window target-buf t)))))
    (cond
     (win
      (with-current-buffer (window-buffer win)
        (when (and djot-hide-markup djot-hide-markup-auto-reveal)
          (if (and (eq (current-buffer) sel-buf)
                   (eq (car-safe djot--font-lock-saved-point)
                       (current-buffer)))
              (cdr djot--font-lock-saved-point)
            (window-point win)))))
     (target-buf
      (with-current-buffer target-buf
        (and djot-hide-markup djot-hide-markup-auto-reveal
             (djot--local-marker-pos djot--reveal-point)))))))

(defun djot--font-lock-conceal (beg end from to start limit)
  "Hide markers BEG..FROM and TO..END of BEG..END within START..LIMIT."
  (when (and djot-hide-markup font-lock-mode)
    (setq djot--markup-concealed-p t))
  (let ((a (max beg start))
        (b (min end limit))
        (pt (djot--markup-active-point)))
    (when (< a b)
      (put-text-property a b 'djot-conceal t))
    (if (and pt (<= beg pt) (< pt end))
        (djot--markup-note-revealed
         beg end
         (and from (< beg from) (cons beg from))
         (and to (< to end) (cons to end)))
      (when from
        (djot--markup-hide-span a (min from limit)))
      (when to
        (djot--markup-hide-span (max to start) b)))))

(defun djot--markup-target-at-point ()
  "Return (OUTER-BEG OUTER-END SPANS) for concealable markup at point, or nil."
  (when (and (not (eobp)) (get-text-property (point) 'djot-conceal))
    (let (outer-beg outer-end opens closes)
      (dolist (node (save-restriction (widen) (djot-source-path-at-point)))
        (let* ((type (plist-get node :type))
               (beg (plist-get node :beg))
               (end (plist-get node :end))
               (open (plist-get node :open))
               (close (plist-get node :close))
               (from (if open (cdr open) beg))
               (to (if close (car close) end)))
          (when (djot--markup-concealable-p type open close from to)
            (setq outer-beg (if outer-beg (min outer-beg beg) beg)
                  outer-end (if outer-end (max outer-end end) end))
            (when (and open (< (car open) (cdr open)))
              (push open opens))
            (when (and close (< (car close) (cdr close)))
              (push close closes)))))
      ;; The path is outermost first: openers are in source order,
      ;; closers in reverse order.  Only our list spines are mutable.
      (when (or opens closes)
        (list outer-beg outer-end (nconc (nreverse opens) closes))))))

(defun djot--markup-restore-revealed (keep &optional flush-buf)
  "Re-hide previously revealed spans except those present in KEEP.
When the buffer changed since recording and `font-lock-mode' is off here,
flush the stale range via FLUSH-BUF if it is live and has Font Lock on."
  (let* ((owner (djot--shared-text-owner))
         (old-tick (buffer-local-value 'djot--revealed-tick owner))
         (old-spans (buffer-local-value 'djot--revealed-spans owner)))
    (if (eq old-tick (buffer-chars-modified-tick))
        (save-restriction
          (widen)
          (with-silent-modifications
            (let ((pmin (point-min))
                  (pmax (point-max)))
              (dolist (span old-spans)
                (while (and keep (djot--markup-span-before-p (car keep) span))
                  (setq keep (cdr keep)))
                (unless (equal span (car keep))
                  (let ((a (max pmin (car span)))
                        (b (min pmax (cdr span))))
                    (when (and (< a b) (get-text-property a 'djot-conceal))
                      (djot--markup-hide-span a b))))))))
      (let* ((mbeg (with-current-buffer owner
                     (djot--local-marker-pos djot--reveal-beg)))
             (mend (with-current-buffer owner
                     (djot--local-marker-pos djot--reveal-end)))
             (target (cond
                      (font-lock-mode (current-buffer))
                      ((and (buffer-live-p flush-buf)
                            (buffer-local-value 'font-lock-mode flush-buf))
                       flush-buf))))
        (when (and mbeg mend (< mbeg mend) target)
          (with-current-buffer target
            (save-restriction
              (widen)
              (let ((a (max (point-min) mbeg))
                    (b (min (point-max) mend)))
                (when (< a b)
                  (if (bound-and-true-p jit-lock-mode)
                      (font-lock-flush a b)
                    (font-lock-fontify-region a b)))))))))))

(defun djot--markup-reveal-update ()
  "Reveal concealed inline markup around point and re-hide left spans."
  (when (and djot-hide-markup djot--markup-concealed-p)
    (let ((sel-buf (window-buffer (selected-window))))
      (if (and (not (eq (current-buffer) sel-buf))
               (djot--markup-shares-text-p sel-buf))
          (with-current-buffer sel-buf
            (djot--markup-reveal-update))
        (if (not djot-hide-markup-auto-reveal)
            (let* ((owner (djot--shared-text-owner))
                   (has-old
                    (or (buffer-local-value 'djot--revealed-spans owner)
                        (with-current-buffer owner
                          (djot--local-marker-pos djot--reveal-beg)))))
              (when has-old
                (djot--markup-restore-revealed nil)
                (djot--markup-clear-revealed-state)))
          (if (or (eq (current-buffer) sel-buf)
                  (get-buffer-window (current-buffer) t))
              (when (and (markerp djot--reveal-point)
                         (eq (marker-buffer djot--reveal-point)
                             (current-buffer)))
                (set-marker djot--reveal-point nil))
            (unless (and (markerp djot--reveal-point)
                         (eq (marker-buffer djot--reveal-point)
                             (current-buffer)))
              (setq djot--reveal-point (make-marker)))
            (set-marker djot--reveal-point (point)))
          (let* ((owner (djot--shared-text-owner))
                 (tick (buffer-chars-modified-tick))
                 (old-spans (buffer-local-value 'djot--revealed-spans owner))
                 (old-tick (buffer-local-value 'djot--revealed-tick owner))
                 (same-tick (eq tick old-tick))
                 (has-old
                  (or old-spans
                      (with-current-buffer owner
                        (djot--local-marker-pos djot--reveal-beg))))
                 (at-conceal (and (not (eobp))
                                  (get-text-property (point) 'djot-conceal))))
            (if (not at-conceal)
                (when has-old
                  (djot--markup-restore-revealed nil)
                  (djot--markup-clear-revealed-state))
              (let* ((target (djot--markup-target-at-point))
                     (outer-beg (nth 0 target))
                     (outer-end (nth 1 target))
                     (new-spans (nth 2 target)))
                (unless (and same-tick (equal new-spans old-spans))
                  (when has-old
                    (djot--markup-restore-revealed new-spans))
                  (if (not new-spans)
                      (djot--markup-clear-revealed-state)
                    (save-restriction
                      (widen)
                      (with-silent-modifications
                        (let ((pmin (point-min))
                              (pmax (point-max)))
                          (dolist (span new-spans)
                            (let ((a (max pmin (car span)))
                                  (b (min pmax (cdr span))))
                              (when (< a b)
                                (djot--markup-clear-invisible a b)))))))
                    (with-current-buffer owner
                      (setq djot--revealed-spans new-spans
                            djot--revealed-tick tick))
                    (djot--markup-set-bounds-on
                     owner outer-beg outer-end)))))))))))

(defun djot--markup-shared-active-p ()
  "Return another live buffer sharing this text that hides markup, or nil."
  (let ((self (current-buffer))
        (sel-buf (window-buffer (selected-window)))
        found)
    (if (and (not (eq sel-buf self)) (djot--markup-shares-text-p sel-buf))
        sel-buf
      (dolist (buf (buffer-list) found)
        (when (and (not found) (not (eq buf self))
                   (djot--markup-shares-text-p buf))
          (setq found buf))))))

(defun djot--markup-peer-target (peer)
  "Return `(OUTER-BEG OUTER-END SPANS)' at PEER's active point, or nil."
  (with-current-buffer peer
    (when (and djot-hide-markup djot-hide-markup-auto-reveal)
      (let* ((win (get-buffer-window peer t))
             (pt (if win
                     (window-point win)
                   (or (djot--local-marker-pos djot--reveal-point)
                       (point)))))
        (save-excursion
          (goto-char pt)
          (djot--markup-target-at-point))))))

(defun djot--markup-apply-state (enable &optional flush)
  "Configure buffer-local markup hiding according to ENABLE.
When FLUSH is non-nil and ENABLE is non-nil, refontify the buffer.
Markup hiding stays dormant while `font-lock-mode' is disabled."
  (if enable
      (when font-lock-mode
        (add-to-invisibility-spec 'djot-markup)
        (setq djot--markup-concealed-p t)
        (add-hook 'post-command-hook #'djot--markup-reveal-update nil t)
        (when flush
          (save-restriction
            (widen)
            (font-lock-flush)
            (unless (bound-and-true-p jit-lock-mode)
              (font-lock-ensure)))))
    (remove-hook 'post-command-hook #'djot--markup-reveal-update t)
    (when djot--markup-concealed-p
      (let ((peer (djot--markup-shared-active-p)))
        (if peer
            (let* ((owner (djot--shared-text-owner))
                   (tick (buffer-chars-modified-tick))
                   (same-tick
                    (eq tick (buffer-local-value 'djot--revealed-tick owner)))
                   (has-old
                    (or (buffer-local-value 'djot--revealed-spans owner)
                        (with-current-buffer owner
                          (djot--local-marker-pos djot--reveal-beg))))
                   (keep-target (and has-old same-tick
                                     (djot--markup-peer-target peer)))
                   (keep-spans (nth 2 keep-target)))
              (when has-old
                (djot--markup-restore-revealed
                 (and same-tick keep-spans) peer)
                (if (and same-tick keep-spans)
                    (progn
                      (save-restriction
                        (widen)
                        (with-silent-modifications
                          (let ((pmin (point-min))
                                (pmax (point-max)))
                            (dolist (span keep-spans)
                              (let ((a (max pmin (car span)))
                                    (b (min pmax (cdr span))))
                                (when (< a b)
                                  (djot--markup-clear-invisible a b)))))))
                      (with-current-buffer owner
                        (setq djot--revealed-spans keep-spans
                              djot--revealed-tick tick))
                      (djot--markup-set-bounds-on
                       owner (nth 0 keep-target) (nth 1 keep-target)))
                  (djot--markup-clear-revealed-state))))
          (save-restriction
            (widen)
            (with-silent-modifications
              (djot--markup-clear-range (point-min) (point-max))))
          (djot--markup-clear-revealed-state)))
      (setq djot--markup-concealed-p nil))
    (djot--remove-invisibility-spec 'djot-markup)
    (if (and (markerp djot--reveal-point)
             (eq (marker-buffer djot--reveal-point) (current-buffer)))
        (set-marker djot--reveal-point nil)
      (setq djot--reveal-point nil))))

(defun djot--markup-font-lock-sync ()
  "Keep markup hiding in step with `font-lock-mode'.
Only fontification maintains hidden delimiters, so stop hiding while
Font Lock is off and resume when it is turned back on."
  (cond
   ((not font-lock-mode)
    (when (or djot-hide-markup djot--markup-concealed-p)
      (djot--markup-apply-state nil)))
   ((and djot-hide-markup
         (not (memq #'djot--markup-reveal-update post-command-hook)))
    (djot--markup-apply-state t)
    (djot--markup-reveal-update))))

(defun djot-toggle-markup-hiding (&optional arg)
  "Toggle hiding of inline Djot delimiters and link targets in this buffer.
With prefix ARG, enable hiding when positive and disable otherwise."
  (interactive "P")
  (unless (derived-mode-p 'djot-mode)
    (user-error "Not in a Djot buffer"))
  (let ((enable (if arg
                    (> (prefix-numeric-value arg) 0)
                  (not djot-hide-markup))))
    (setq-local djot-hide-markup enable)
    (djot--markup-apply-state enable t)
    (when (and enable font-lock-mode)
      (djot--markup-reveal-update))
    (message "Djot markup hiding %s" (if enable "enabled" "disabled"))))

;;;; Font Lock dispatcher and JIT Lock region extension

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
                            (djot--inline-pairs text 0 (length text))))
                   (entry (gethash 2 pairs)))
              (cond
               ((and (eq ch1 ?\() (consp entry))
                (+ to (- (cdr entry) 2)))
               ((and (eq ch1 ?\[) (integerp entry))
                (+ to (1- entry)))))))))))

(defun djot--font-lock-link-close (to end start limit)
  "Paint link or image closing suffix TO..END within START..LIMIT.
Keep syntax delimiters and trailing attributes in `djot-markup',
highlighting only the inner destination or reference label with
`djot-link-target'."
  (when (< (max to start) (min end limit))
    (let ((close-pos (djot--link-close-delim-pos to end)))
      (if (and close-pos (<= (+ to 2) close-pos) (< close-pos end))
          (progn
            (djot--font-lock-paint to (+ to 2) 'djot-markup start limit)
            (djot--font-lock-paint
             (+ to 2) close-pos 'djot-link-target start limit)
            (djot--font-lock-paint close-pos end 'djot-markup start limit))
        (djot--font-lock-paint to end 'djot-markup start limit)))))

(defun djot--font-lock-row (row base start limit)
  "Apply the relative ROW at BASE within START..LIMIT.
The closing suffix of a link or image splits delimiters from its target."
  (let* ((beg (+ base (djot--srow-beg row)))
         (end (+ base (djot--srow-end row)))
         (type (djot--srow-type row))
         (open (djot--srow-open-end row))
         (close (djot--srow-close-beg row))
         (from (if open (+ base open) beg))
         (to (if close (+ base close) end)))
    (when (and (< beg limit) (> end start))
      (pcase type
        ('heading
         (djot--font-lock-heading beg end (and open from) start limit))
        ('blockquote
         (djot--font-lock-blockquote beg end (and open from) start limit))
        ('list-item
         (when open
           (djot--font-lock-paint beg from 'djot-list-marker start limit)))
        ('table
         (djot--font-lock-table beg end start limit))
        ('table-row
         (djot--font-lock-table-row beg end start limit))
        ('code-block
         (djot--font-lock-code-block
          beg end (and open from) (and close to) start limit))
        (_
         (when open
           (djot--font-lock-paint beg from 'djot-markup start limit))
         (djot--font-lock-paint from to (djot--font-lock-face type) start limit)
         (when close
           (if (memq type '(link image))
               (djot--font-lock-link-close to end start limit)
             (djot--font-lock-paint to end 'djot-markup start limit)))
         (when (and (or djot--font-lock-conceal-p
                        (and djot-hide-markup font-lock-mode))
                    (djot--markup-concealable-p type open close from to))
           (djot--font-lock-conceal beg end (and open from) (and close to)
                                    start limit)))))))

(defun djot--font-lock-block (base data start limit)
  "Paint DATA at BASE within START..LIMIT in source order."
  (when (car data)
    (djot--font-lock-row (car data) base start limit))
  (let* ((rows (cdr data))
         (i (if (<= start base) 0
              (djot--source-next rows (- start base 1))))
         (slot (and (> i 0) (1- i)))
         parents)
    ;; Start in the middle of a block without scanning all earlier siblings.
    ;; Restore open ancestors first, including a link containing a child
    ;; that already ended on a previous line.
    (while slot
      (let ((row (aref rows slot)))
        (when (> (+ base (djot--srow-end row)) start) (push row parents))
        (setq slot (djot--srow-parent row))))
    (dolist (row parents)
      (djot--font-lock-row row base start limit))
    (while (and (< i (length rows))
                (< (+ base (djot--srow-beg (aref rows i))) limit))
      (djot--font-lock-row (aref rows i) base start limit)
      (setq i (1+ i)))))

(defun djot--font-lock-flush-outside (mbeg mend start limit)
  "Refontify non-empty portions of MBEG..MEND outside START..LIMIT."
  (save-restriction
    (widen)
    (let ((pmin (point-min))
          (pmax (point-max)))
      (dolist (seg (list (cons (max pmin mbeg) (min pmax mend start))
                         (cons (max pmin mbeg limit) (min pmax mend))))
        (let ((a (car seg))
              (b (cdr seg)))
          (when (< a b)
            (if (bound-and-true-p jit-lock-mode)
                (font-lock-flush a b)
              (font-lock-fontify-region a b))))))))

(defun djot--font-lock-match (limit)
  "Fontify all Djot markup from point to LIMIT in one matcher pass."
  (let* ((start (point))
         (owner (djot--shared-text-owner))
         (hide-here (and djot-hide-markup font-lock-mode))
         (hide-active (or hide-here
                          (not (null (djot--markup-shared-active-p))))))
    (when (or hide-active djot--markup-concealed-p)
      (when hide-active
        (let* ((pt (djot--markup-active-point))
               (mbeg (with-current-buffer owner
                       (djot--local-marker-pos djot--reveal-beg)))
               (mend (with-current-buffer owner
                       (djot--local-marker-pos djot--reveal-end)))
               (same-tick
                (eq (buffer-local-value 'djot--revealed-tick owner)
                    (buffer-chars-modified-tick)))
               (pt-in-old (and pt mbeg mend (<= mbeg pt) (< pt mend)))
               (pt-in-req (and pt (<= start pt) (< pt limit)))
               (covers-old (and mbeg mend (<= start mbeg) (<= mend limit)))
               (overlaps-old (and mbeg mend (< start mend) (> limit mbeg))))
          (when (or pt-in-req covers-old (and overlaps-old (not pt-in-old)))
            (if (and mbeg mend (not covers-old) (not pt-in-old))
                (if same-tick
                    (progn
                      (djot--markup-restore-revealed nil)
                      (djot--markup-clear-revealed-state))
                  (djot--markup-clear-revealed-state)
                  (djot--font-lock-flush-outside mbeg mend start limit))
              (djot--markup-clear-revealed-state)))))
      (djot--markup-clear-range start limit))
    (let ((djot--font-lock-conceal-p hide-active)
          (previous (buffer-local-value 'djot--revealed-spans owner)))
      (djot--map-buffer-source-blocks
       start limit
       (lambda (bpos data)
         (djot--font-lock-block bpos data start limit)))
      (with-current-buffer owner
        (unless (eq previous djot--revealed-spans)
          (setq djot--revealed-spans
                (delete-consecutive-dups
                 (sort djot--revealed-spans #'djot--markup-span-before-p)))))))
  ;; Faces have already been applied.  Let Font Lock run other keywords.
  nil)

(defun djot--font-lock-fontify-region (beg end &optional loudly)
  "Fontify BEG..END while keeping the selected window's real cursor.
Pass LOUDLY to `font-lock-default-fontify-region'."
  (let ((djot--font-lock-saved-point
         (if (and (eq (current-buffer) (window-buffer (selected-window)))
                  (not (eq (car-safe djot--font-lock-saved-point)
                           (current-buffer))))
             (cons (current-buffer) (window-point (selected-window)))
           djot--font-lock-saved-point)))
    (font-lock-default-fontify-region beg end loudly)))

(defconst djot--font-lock-keywords '(djot--font-lock-match))
(defvar font-lock-beg)
(defvar font-lock-end)

(defsubst djot--shared-font-lock-tick ()
  "Return the last fontified modification tick for this buffer's text."
  (buffer-local-value 'djot--font-lock-tick (djot--shared-text-owner)))

(defsubst djot--set-shared-font-lock-tick (tick)
  "Record TICK as the last fontified modification tick for shared text."
  (with-current-buffer (djot--shared-text-owner)
    (setq djot--font-lock-tick tick)))

(defconst djot--font-lock-extend-limit 4096
  "Max span to extend synchronously when `jit-lock-mode' is active.
Wider damage intervals are marked unfontified for lazy JIT Lock repainting.")

(defun djot--font-lock-extend ()
  "Extend the Font Lock region to include text awaiting repaint.
On the first request there are no old faces to repair.  Under
`jit-lock-mode', keep synchronous extension bounded and mark any
wider damage unfontified so off-screen blocks repaint lazily."
  (let* ((tick (buffer-chars-modified-tick))
         (narrowed (buffer-narrowed-p))
         (damage (djot--edit-take-damage))
         (last-tick (djot--shared-font-lock-tick))
         (changed (and last-tick (not (eq tick last-tick)))))
    (unless narrowed
      (djot--set-shared-font-lock-tick tick))
    (when (and changed damage
               (or (< (car damage) font-lock-beg)
                   (> (cdr damage) font-lock-end)))
      (let* ((dbeg (max (point-min) (car damage)))
             (dend (min (point-max) (cdr damage)))
             (new-beg (min font-lock-beg dbeg))
             (new-end (max font-lock-end dend)))
        (if (or (not (bound-and-true-p jit-lock-mode))
                (<= (- new-end new-beg) djot--font-lock-extend-limit))
            (progn
              (setq font-lock-beg new-beg
                    font-lock-end new-end)
              t)
          (let ((pre-end (min dend font-lock-beg))
                (post-beg (max dbeg font-lock-end)))
            (with-silent-modifications
              (when (and (< dbeg pre-end)
                         (text-property-any dbeg pre-end 'fontified t))
                (put-text-property dbeg pre-end 'fontified nil))
              (when (and (< post-beg dend)
                         (text-property-any post-beg dend 'fontified t))
                (put-text-property post-beg dend 'fontified nil))))
          nil)))))

(defun djot--font-lock-after-change (beg end _old-length)
  "Tell JIT Lock what to mark stale for BEG..END without parsing in a hook.
The next fontification checks the actual extent after refreshing."
  (when (and (bound-and-true-p jit-lock-mode) (djot--shared-font-lock-tick))
    (save-restriction
      (widen)
      (or (djot--edit-provisional-damage beg end)
          (cons (point-min) (point-max))))))

;;;; Section navigation and Outline

(defun djot--imenu-label (title suffix)
  "Leave space for SUFFIX when Imenu limits the length of TITLE."
  (let ((room (and (integerp imenu-max-item-length)
                   (> imenu-max-item-length 0)
                   (max 0 (- imenu-max-item-length (length suffix))))))
    (concat (if (and room (> (length title) room))
                (substring title 0 room)
              title)
            suffix)))

(defun djot--imenu-siblings (items)
  "Distinguish sibling ITEMS even after Imenu truncates long titles."
  (let ((seen (make-hash-table :test #'equal))
        (next (make-hash-table :test #'equal))
        (lim (and (integerp imenu-max-item-length)
                  (> imenu-max-item-length 0)
                  imenu-max-item-length)))
    (puthash "*Rescan*" t seen)
    (dolist (item items)
      (let* ((key (djot--imenu-label (car item) ""))
             (label key)
             (n (gethash key next 1))
             (stem key))
        (while (gethash label seen)
          (let* ((suf (format " (%d)" (1+ n)))
                 (room (and lim (max 0 (- lim (length suf)))))
                 (s (if (and room (> (length key) room))
                        (substring key 0 room)
                      key))
                 (m (max (1+ n) (1+ (gethash s next 1)))))
            (unless (= m (1+ n))
              (setq suf (format " (%d)" m)
                    room (and lim (max 0 (- lim (length suf))))
                    s (if (and room (> (length key) room))
                          (substring key 0 room)
                        key)))
            (setq n m
                  stem s
                  label (concat s suf))))
        (puthash label t seen)
        (puthash key n next)
        (unless (equal stem key)
          (puthash stem n next))
        (setcar item label))))
  items)

(defun djot--imenu-tree (headings &optional use-markers)
  "Group fresh HEADINGS under the closest preceding lower level.
Work backwards so children are complete when their parent is visited.
When USE-MARKERS is non-nil, wrap heading positions in buffer markers."
  (let (stack)
    (dolist (heading (nreverse headings))
      (pcase-let ((`(,level ,pos ,title) heading)
                  (children nil))
        (while (and stack (> (caar stack) level))
          (push (cdr (pop stack)) children))
        (setq title (string-trim title))
        (when (string-empty-p title) (setq title "(untitled)"))
        (let* ((loc (if use-markers (copy-marker pos t) pos))
               (target (if children
                           (djot--imenu-siblings
                            (cons (cons ".." loc) (nreverse children)))
                         loc)))
          (push (cons level (cons title target)) stack))))
    (djot--imenu-siblings (mapcar #'cdr stack))))

(defun djot--imenu-cleanup (&optional alist)
  "Detach markers in ALIST owned by the current buffer."
  (let ((root (or alist imenu--index-alist)))
    (when (consp root)
      (let ((stack (list root))
            (seen (make-hash-table :test #'eq))
            (buf (current-buffer)))
        (while stack
          (let ((cur (pop stack)))
            (when (and (consp cur) (not (gethash cur seen)))
              (puthash cur t seen)
              (dolist (item cur)
                (when (consp item)
                  (let ((val (cdr item)))
                    (cond
                     ((markerp val)
                      (when (eq (marker-buffer val) buf)
                        (set-marker val nil)))
                     ((consp val)
                      (push val stack)))))))))))))

(defun djot--imenu-index ()
  "Build an Imenu index of the document's top-level section headings."
  (when (and imenu--index-alist
             imenu-auto-rescan
             (<= (buffer-size) imenu-auto-rescan-maxout))
    (djot--imenu-cleanup)
    (setq imenu--index-alist nil))
  (djot--imenu-tree (djot--headings) imenu-use-markers))

(defun djot--imenu-refresh-if-active ()
  "Refresh an active Djot Imenu index without clearing it to nil."
  (when (and imenu--index-alist
             (eq imenu-create-index-function #'djot--imenu-index))
    (let ((fresh (save-restriction
                   (widen)
                   (let ((imenu-auto-rescan nil))
                     (djot--imenu-index)))))
      (when (and (integerp imenu-max-item-length)
                 (fboundp 'imenu--truncate-items))
        (imenu--truncate-items fresh))
      (djot--imenu-cleanup)
      (setq imenu--index-alist fresh))))

(defun djot--current-heading-path ()
  "Return the section heading path at point, or nil before the first heading."
  (save-match-data
    (let ((pos (point))
          (lower (point-min))
          (upper (point-max))
          (rest (save-restriction (widen) (djot--headings)))
          stack)
      (while (and rest
                  (let* ((h (car rest))
                         (hpos (nth 1 h))
                         (lvl (car h)))
                    (or (<= hpos pos)
                        (and (<= lower hpos)
                             (<= (+ hpos lvl) upper)
                             (<= (max lower (djot--heading-block-beg h))
                                 pos)))))
        (let* ((heading (pop rest))
               (level (car heading))
               (hpos (nth 1 heading)))
          (when (and (<= lower hpos) (<= (+ hpos level) upper))
            (let ((title (string-trim (nth 2 heading))))
              (when (string-empty-p title) (setq title "(untitled)"))
              (while (and stack (>= (caar stack) level))
                (pop stack))
              (push (cons level title) stack)))))
      (when stack
        (mapconcat #'cdr (nreverse stack) " > ")))))

(defvar-local djot--outline-index nil
  "Character modification tick and sorted heading prefix ranges.")

(defun djot--outline-prefixes ()
  "Return `[LINE-START HASH-START MARKER-END]' records for headings.
Outline repeatedly searches one heading at a time.  Build its vector
once per text revision and retain neither titles nor buffer markers."
  (let ((tick (buffer-chars-modified-tick)))
    (unless (eq tick (car djot--outline-index))
      (save-excursion
        (save-restriction
          ;; A restriction may start inside a fence or a container.
          (widen)
          (let ((entries (vconcat (djot--headings))))
            (dotimes (i (length entries))
              (let* ((heading (aref entries i))
                     (hbeg (cadr heading)))
                (goto-char hbeg)
                (aset entries i (vector (pos-bol)
                                        hbeg
                                        (+ hbeg (car heading))))))
            (setq djot--outline-index (cons tick entries))))))
    (cdr djot--outline-index)))

(defun djot--outline-search (&optional bound move backward looking-at)
  "Find a section heading as specified by `outline-search-function'.
BOUND, MOVE, BACKWARD, and LOOKING-AT follow that protocol.  Include
indentation in the match so motion always lands at line start."
  (let* ((backward (and backward (not looking-at)))
         (index (djot--outline-prefixes))
         (pmin (point-min)) (pmax (point-max))
         (pos (point)) (lo 0) (hi (length index))
         (limit (or bound (if backward pmin pmax))))
    ;; Forward matches must start at or after POS.  Backward matches
    ;; must end at or before POS, including the entire hash prefix.
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2))
             (entry (aref index mid))
             (ebeg (if (<= pmin (aref entry 1))
                       (max pmin (aref entry 0))
                     (aref entry 0))))
        (if (if backward (<= (aref entry 2) pos) (< ebeg pos))
            (setq lo (1+ mid))
          (setq hi mid))))
    (let* ((i (if backward (1- lo) lo))
           (hit (and (<= 0 i) (< i (length index)) (aref index i)))
           (ebeg (and hit (max pmin (aref hit 0))))
           (mend (and hit (aref hit 2))))
      (cond
       ((and hit (<= pmin (aref hit 1)) (<= mend pmax)
             (cond (looking-at (= pos ebeg))
                   (backward (>= ebeg limit))
                   (t (<= mend limit))))
        (set-match-data (list ebeg mend (current-buffer)))
        (unless looking-at (goto-char (if backward ebeg mend)))
        t)
       (t (when (and move (not looking-at)) (goto-char limit))
          nil)))))

(defun djot--outline-level ()
  "Count hashes on the heading line, ignoring indentation."
  (save-excursion
    (forward-line 0)
    (skip-chars-forward " \t")
    (skip-chars-forward "#")))

;;;; Native folding

(defconst djot--fold-line-re
  (concat "\\`[ \t]*\\(?:"
          "#+\\(?:[ \t]\\|$\\)"
          "\\|>\\(?:[ \t]\\|$\\)"
          "\\|```\\|~~~\\|:::"
          "\\|\\[\\^"
          "\\|[-+*:]\\(?:[ \t]\\|$\\)"
          "\\|(?\\(?:[0-9]+\\|[ivxlcdm]+\\|[IVXLCDM]+\\|[A-Za-z]\\)"
          "[.)]\\(?:[ \t]\\|$\\)"
          "\\)")
  "Fast regexp matching lines that may open a foldable Djot element.")

(defvar-local djot--fold-global-state nil
  "Last global folding cycle state (`overview', `contents', or `all').")

(defvar-local djot--fold-target-memo nil
  "Single-slot memo `[BUFFER TICK POS PMIN PMAX TARGET]' for TAB lookup.")

(defun djot--fold-isearch-open (ov)
  "Open folded Djot overlay OV permanently when isearch stops inside it."
  (delete-overlay ov))

(defun djot--fold-isearch-open-temporary (ov hide-p)
  "Reveal or re-hide folded Djot overlay OV according to HIDE-P in isearch."
  (overlay-put ov 'invisible (and hide-p 'djot-fold)))

(defun djot--fold-overlays-in (beg end &optional kind)
  "Return `djot-fold' overlays overlapping BEG..END, optionally of KIND."
  (let (res)
    (dolist (ov (overlays-in beg end))
      (let ((k (overlay-get ov 'djot-fold)))
        (when (and k (or (null kind) (eq k kind)))
          (push ov res))))
    res))

(defun djot--fold-clear (beg end &optional kind)
  "Delete `djot-fold' overlays overlapping BEG..END, optionally of KIND."
  (dolist (ov (djot--fold-overlays-in beg end kind))
    (delete-overlay ov)))

(defun djot--outline-overlays-in (beg end)
  "Return `outline' fold overlays overlapping BEG..END when active."
  (when (bound-and-true-p outline-minor-mode)
    (let (res)
      (dolist (ov (overlays-in beg end))
        (when (eq (overlay-get ov 'invisible) 'outline)
          (push ov res)))
      res)))

(defun djot--outline-at-eol (eol)
  "Return the `outline' fold overlay starting at EOL when active, or nil."
  (when (bound-and-true-p outline-minor-mode)
    (let (found)
      (dolist (ov (overlays-at eol))
        (when (and (not found)
                   (= (overlay-start ov) eol)
                   (eq (overlay-get ov 'invisible) 'outline))
          (setq found ov)))
      found)))

(defun djot--outline-clear (beg end)
  "Unflag `outline' fold overlays overlapping BEG..END when active."
  (let (lo hi)
    (dolist (ov (djot--outline-overlays-in beg end))
      (when (overlay-buffer ov)
        (let ((s (overlay-start ov))
              (e (overlay-end ov)))
          (setq lo (if lo (min lo s) s)
                hi (if hi (max hi e) e)))))
    (when lo
      (save-match-data
        (save-restriction
          (widen)
          (outline-flag-region lo hi nil))))))

(defun djot--fold-enclosed-p (pos)
  "Return non-nil if POS lies strictly inside an active fold overlay."
  (let ((outline-p (bound-and-true-p outline-minor-mode))
        found)
    (dolist (ov (overlays-at pos))
      (when (and (not found)
                 (< (overlay-start ov) pos)
                 (or (overlay-get ov 'djot-fold)
                     (and outline-p
                          (eq (overlay-get ov 'invisible) 'outline))))
        (setq found t)))
    found))

(defun djot--fold-make (beg end kind)
  "Create a `djot-fold' overlay of KIND covering BEG..END."
  (when (and (< beg end) (not (djot--fold-enclosed-p beg)))
    (djot--fold-clear beg end)
    (djot--outline-clear beg end)
    (let ((ov (make-overlay beg end nil t nil)))
      (overlay-put ov 'djot-fold kind)
      (overlay-put ov 'invisible 'djot-fold)
      (overlay-put ov 'evaporate t)
      (overlay-put ov 'isearch-open-invisible #'djot--fold-isearch-open)
      (overlay-put ov 'isearch-open-invisible-temporary
                   #'djot--fold-isearch-open-temporary)
      ov)))

(defun djot--fold-at-eol (eol &optional kind)
  "Return the `djot-fold' overlay starting at EOL (of KIND), or nil."
  (let ((found nil))
    (dolist (ov (overlays-at eol))
      (when (and (not found)
                 (= (overlay-start ov) eol)
                 (let ((k (overlay-get ov 'djot-fold)))
                   (and k (or (null kind) (eq k kind)))))
        (setq found ov)))
    found))

(defun djot--fold-reveal-overlays (ovs)
  "Remove `djot-fold' or active `outline' overlays in OVS.
Return non-nil if any fold overlay was removed."
  (let ((outline-p (bound-and-true-p outline-minor-mode))
        lo hi removed)
    (dolist (ov ovs)
      (cond
       ((overlay-get ov 'djot-fold)
        (delete-overlay ov)
        (setq removed t))
       ((and outline-p
             (overlay-buffer ov)
             (eq (overlay-get ov 'invisible) 'outline))
        (let ((s (overlay-start ov))
              (e (overlay-end ov)))
          (setq lo (if lo (min lo s) s)
                hi (if hi (max hi e) e)
                removed t)))))
    (when lo
      (save-match-data
        (save-restriction
          (widen)
          (outline-flag-region lo hi nil))))
    (when removed
      (setq djot--fold-global-state nil))
    removed))

(defun djot--fold-reveal-point (&optional pos)
  "Remove any `djot-fold' or active `outline' overlays hiding POS.
Return non-nil if any fold overlay was removed."
  (djot--fold-reveal-overlays (overlays-at (or pos (point)))))

(defun djot--fold-reveal-range (beg end)
  "Remove `djot-fold' or active `outline' overlays intersecting BEG..END.
Return non-nil if any fold overlay was removed."
  (let ((from (max (point-min) (min beg end)))
        (to (min (point-max) (max beg end))))
    (djot--fold-reveal-overlays
     (overlays-in from (min (point-max) (1+ to))))))

(defun djot--fold-trim-end (beg end &optional trim-blanks)
  "Trim trailing newline from BEG..END, optionally skipping trailing blanks.
When TRIM-BLANKS is non-nil, stop at the end of the last non-blank line."
  (let ((e (min end (point-max))))
    (when (and (> e beg) (eq (char-before e) ?\n))
      (setq e (1- e))
      (when (and (> e beg) (eq (char-before e) ?\r))
        (setq e (1- e))))
    (when (and (> e beg)
               (= e (point-max))
               (eq (char-before e) ?\r)
               (save-restriction (widen) (eq (char-after e) ?\n)))
      (setq e (1- e)))
    (when (and trim-blanks (> e beg))
      (save-excursion
        (let ((trimming t))
          (while (and trimming (> e beg))
            (goto-char e)
            (let ((lstart (max beg (line-beginning-position))))
              (goto-char lstart)
              (skip-chars-forward " \t\r" e)
              (if (< (point) e)
                  (setq trimming nil)
                (setq e (if (> lstart beg) (1- lstart) beg))
                (when (and (> e beg) (eq (char-before e) ?\r))
                  (setq e (1- e)))))))))
    (max beg e)))

(defun djot--fold-visible-headings ()
  "Return a vector of Djot section headings inside the accessible region."
  (let ((lower (point-min))
        (upper (point-max))
        res)
    (save-restriction
      (widen)
      (dolist (h (djot--headings t))
        (let ((hbeg (cadr h)))
          (when (and (<= lower hbeg) (<= (+ hbeg (car h)) upper))
            (push h res)))))
    (vconcat (nreverse res))))

(defun djot--fold-heading-eol (heading)
  "Return the line-end position of HEADING's first line."
  (save-excursion
    (goto-char (cadr heading))
    (line-end-position)))

(defun djot--fold-subtree-end-idx (headings idx)
  "Return the exclusive end index in HEADINGS for subtree starting at IDX."
  (let ((level (car (aref headings idx)))
        (n (length headings))
        (end-idx (1+ idx)))
    (while (and (< end-idx n) (> (car (aref headings end-idx)) level))
      (setq end-idx (1+ end-idx)))
    end-idx))

(defun djot--heading-block-beg (heading)
  "Return the start position of HEADING, including leading attributes."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char (cadr heading))
      (or (plist-get (djot-block-at-point) :beg)
          (line-beginning-position)))))

(defun djot--fold-heading-sub-end (headings idx eol)
  "Return the fold end position for HEADINGS[IDX] whose line ends at EOL."
  (let* ((end-idx (djot--fold-subtree-end-idx headings idx))
         (n (length headings))
         (limit (if (< end-idx n)
                    (djot--heading-block-beg (aref headings end-idx))
                  (point-max))))
    (djot--fold-trim-end eol (min limit (point-max)))))

(defun djot--fold-direct-children (headings idx end-idx)
  "Return direct child indices after IDX up to END-IDX in HEADINGS."
  (let ((j (1+ idx))
        min-lvl
        children)
    (while (< j end-idx)
      (let ((lvl (car (aref headings j))))
        (when (or (null min-lvl) (<= lvl min-lvl))
          (push j children)
          (setq min-lvl lvl)))
      (setq j (1+ j)))
    (nreverse children)))

(defun djot--fold-heading-target ()
  "Return `(heading HEADINGS IDX EOL SUB-END)' on a foldable heading line."
  (let ((bol (line-beginning-position))
        (eol (line-end-position))
        hash-pos)
    (when (save-excursion
            (goto-char bol)
            (skip-chars-forward " \t" eol)
            (when (and (< (point) eol) (eq (char-after) ?#))
              (setq hash-pos (point))))
      (when (eq (plist-get (save-restriction
                             (widen)
                             (save-excursion
                               (goto-char hash-pos)
                               (djot-block-at-point)))
                           :type)
                'heading)
        (let* ((headings (djot--fold-visible-headings))
               (n (length headings))
               (i 0)
               found)
          (while (and (< i n) (not found))
            (let ((hbeg (cadr (aref headings i))))
              (cond
               ((< hbeg bol) (setq i (1+ i)))
               ((<= hbeg eol) (setq found i))
               (t (setq i n)))))
          (when found
            (let ((sub-end (djot--fold-heading-sub-end headings found eol)))
              (when (< eol sub-end)
                (list 'heading headings found eol sub-end)))))))))

(defun djot--fold-block-target ()
  "Return `(block EOL FOLD-END)' when point is on a foldable block opener."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (upper (point-max))
         (probe (djot--line-probe-pos bol eol))
         (path (nreverse (copy-sequence
                          (save-restriction
                            (widen)
                            (save-excursion
                              (goto-char probe)
                              (djot-source-path-at-point))))))
         found)
    (while (and path (not found))
      (let* ((node (pop path))
             (type (plist-get node :type)))
        (when (memq type '(code-block raw-block div blockquote
                                      list-item footnote-definition))
          (let ((start (djot--block-body-beg node)))
            (when (and start (<= bol start eol))
              (let ((fend (djot--fold-trim-end
                           eol (min upper (plist-get node :end))
                           (eq type 'list-item))))
                (when (< eol fend)
                  (setq found (list 'block eol fend)))))))))
    found))

(defun djot--fold-target-at-point ()
  "Return the foldable heading or block descriptor at point, or nil."
  (let ((tick (buffer-chars-modified-tick))
        (pos (point))
        (pmin (point-min))
        (pmax (point-max))
        (memo djot--fold-target-memo))
    (if (and (vectorp memo)
             (eq (aref memo 0) (current-buffer))
             (eql (aref memo 1) tick)
             (= (aref memo 2) pos)
             (= (aref memo 3) pmin)
             (= (aref memo 4) pmax))
        (aref memo 5)
      (let ((target (or (djot--fold-heading-target)
                        (djot--fold-block-target))))
        (setq djot--fold-target-memo
              (vector (current-buffer) tick pos pmin pmax target))
        target))))

(defun djot--fold-maybe-p ()
  "Return non-nil when point is on a foldable Djot heading or block opener."
  (let ((bol (line-beginning-position))
        (eol (line-end-position)))
    (when (and (> eol bol)
               (eq (char-before eol) ?\r)
               (eq (char-after eol) ?\n))
      (setq eol (1- eol)))
    (when (< bol eol)
      (let ((line (buffer-substring-no-properties bol eol)))
        (and (let ((case-fold-search nil))
               (string-match-p djot--fold-line-re line))
             (not (null (djot--fold-target-at-point))))))))

(defun djot--fold-cycle-heading (headings idx eol sub-end)
  "Cycle visibility for HEADINGS[IDX] across EOL..SUB-END."
  (let* ((end-idx (djot--fold-subtree-end-idx headings idx))
         (children (djot--fold-direct-children headings idx end-idx))
         (at-eol (or (djot--fold-at-eol eol)
                     (djot--outline-at-eol eol)))
         (has-child-fold (and (not at-eol)
                              (or (djot--fold-overlays-in eol sub-end 'heading)
                                  (djot--outline-overlays-in eol sub-end)))))
    (cond
     (at-eol
      (djot--fold-clear eol sub-end)
      (djot--outline-clear eol sub-end)
      (setq djot--fold-global-state nil)
      (if (not children)
          (message "SUBTREE")
        (let ((folded-any nil))
          (dolist (c children)
            (let* ((ceol (djot--fold-heading-eol (aref headings c)))
                   (cend (djot--fold-heading-sub-end headings c ceol)))
              (when (djot--fold-make ceol cend 'heading)
                (setq folded-any t))))
          (message (if folded-any "CHILDREN" "SUBTREE")))))
     (has-child-fold
      (djot--fold-clear eol sub-end)
      (djot--outline-clear eol sub-end)
      (setq djot--fold-global-state nil)
      (message "SUBTREE"))
     (t
      (if (djot--fold-make eol sub-end 'heading)
          (progn
            (setq djot--fold-global-state nil)
            (message "FOLDED"))
        (message "Already folded"))))))

(defun djot-fold-show-all ()
  "Expand all Djot folds in the accessible portion of the buffer."
  (interactive)
  (djot--fold-clear (point-min) (point-max))
  (djot--outline-clear (point-min) (point-max))
  (setq djot--fold-global-state 'all)
  (message "SHOW ALL"))

(defun djot--fold-global-blocks ()
  "Fold all multi-line foldable blocks in the accessible region."
  (let ((lower (point-min))
        (upper (point-max))
        (pos (point-min))
        (folded nil))
    (save-excursion
      (while (< pos upper)
        (goto-char pos)
        (skip-chars-forward " \t\r\n" upper)
        (setq pos (point))
        (when (< pos upper)
          (let* ((probe (djot--line-probe-pos
                         (line-beginning-position) (line-end-position)))
                 (path (save-restriction
                         (widen)
                         (save-excursion
                           (goto-char probe)
                           (djot-source-path-at-point))))
                 node body-beg)
            (while (and path (not node))
              (let* ((cand (pop path))
                     (cbeg (djot--block-body-beg cand)))
                (when (and cbeg (<= lower cbeg) (< cbeg upper))
                  (setq node cand body-beg cbeg))))
            (let ((type (plist-get node :type))
                  (end (plist-get node :end)))
              (if (not (and node end (< body-beg end)))
                  (progn (forward-line 1)
                         (setq pos (max (1+ pos) (point))))
                (when (memq type '(code-block raw-block div blockquote
                                              footnote-definition))
                  (let ((stop (min upper end)))
                    (goto-char body-beg)
                    (let* ((leol (line-end-position))
                           (fend (djot--fold-trim-end leol stop)))
                      (when (djot--fold-make leol fend 'block)
                        (setq folded t)))))
                (setq pos (max (1+ pos) (min upper end)))))))))
    folded))

(defun djot--fold-global-overview (headings)
  "Fold every root heading in HEADINGS and report the new global state."
  (let ((roots (djot--fold-direct-children headings -1 (length headings)))
        (folded nil))
    (dolist (i roots)
      (let* ((eol (djot--fold-heading-eol (aref headings i)))
             (sub-end (djot--fold-heading-sub-end headings i eol)))
        (when (djot--fold-make eol sub-end 'heading)
          (setq folded t))))
    (if folded
        (progn
          (setq djot--fold-global-state 'overview)
          (message "OVERVIEW"))
      (setq djot--fold-global-state 'all)
      (message "SHOW ALL"))))

(defun djot--fold-global-contents (headings lower upper)
  "Show all heading lines in HEADINGS within LOWER..UPPER, folding bodies."
  (let ((n (length headings)))
    (if (= (length (djot--fold-direct-children headings -1 n)) n)
        (djot-fold-show-all)
      (let ((folded nil))
        (djot--fold-clear lower upper)
        (djot--outline-clear lower upper)
        (dotimes (i n)
          (let* ((eol (djot--fold-heading-eol (aref headings i)))
                 (next-beg (if (< (1+ i) n)
                               (djot--heading-block-beg
                                (aref headings (1+ i)))
                             upper))
                 (fend (djot--fold-trim-end eol (min next-beg upper))))
            (when (djot--fold-make eol fend 'heading)
              (setq folded t))))
        (if folded
            (progn
              (setq djot--fold-global-state 'contents)
              (message "CONTENTS"))
          (setq djot--fold-global-state 'all)
          (message "SHOW ALL"))))))

(defun djot-global-cycle ()
  "Cycle global Djot visibility through OVERVIEW, CONTENTS and SHOW ALL."
  (interactive)
  (let* ((lower (point-min))
         (upper (point-max))
         (headings (djot--fold-visible-headings))
         (n (length headings))
         (has-folds (or (djot--fold-overlays-in lower upper)
                        (djot--outline-overlays-in lower upper))))
    (cond
     ((= n 0)
      (if has-folds
          (djot-fold-show-all)
        (if (djot--fold-global-blocks)
            (progn
              (setq djot--fold-global-state 'overview)
              (message "OVERVIEW"))
          (setq djot--fold-global-state 'all)
          (message "Nothing to fold"))))
     ((not has-folds)
      (djot--fold-global-overview headings))
     ((eq djot--fold-global-state 'overview)
      (djot--fold-global-contents headings lower upper))
     (t
      (djot-fold-show-all)))))

(defun djot-cycle (&optional arg)
  "Cycle visibility of the Djot heading or block at point.
On a heading line, cycle through FOLDED, CHILDREN and SUBTREE.
On a fenced code block, raw block, fenced div, blockquote, multi-line
list item or footnote definition opener, toggle folding of that block.
With prefix ARG, run `djot-global-cycle' instead."
  (interactive "P")
  (if arg
      (djot-global-cycle)
    (let ((target (djot--fold-target-at-point)))
      (pcase target
        (`(heading ,headings ,idx ,eol ,sub-end)
         (djot--fold-cycle-heading headings idx eol sub-end))
        (`(block ,eol ,fend)
         (if-let* ((ov (djot--fold-at-eol eol)))
             (progn
               (setq djot--fold-global-state nil)
               (delete-overlay ov)
               (message "OPEN"))
           (if (djot--fold-make eol fend 'block)
               (progn
                 (setq djot--fold-global-state nil)
                 (message "FOLDED"))
             (message "Already folded"))))
        (_ (message "Nothing to fold at point"))))))

;;;; Heading level changes and subtree reordering

(defun djot--heading-separator (left right delta)
  "Return an insertion if LEFT and RIGHT would become one heading.
DELTA is the change to LEFT's level relative to RIGHT's level."
  (when (and left right (= (+ (car left) delta) (car right)))
    (goto-char (cadr right))
    (let ((bol (line-beginning-position)))
      ;; Attributes or a blank line already separate the two titles.
      (when (= (nth 3 left) bol)
        (let ((newline (if (eq (char-before (1- bol)) ?\r) "\r\n" "\n")))
          (cons (- bol (length newline)) newline))))))

(defsubst djot--first-nonblank-pos (line)
  "Return index of the first non-space/tab character in LINE, or nil if blank."
  (when (> (length line) 0)
    (if (djot--hspace-p (aref line 0))
        (string-match-p "[^ \t]" line 1)
      0)))

(defun djot--heading-prefix-edits (heading delta edits)
  "Prepend marker edits for HEADING shifted by DELTA to EDITS, last line first."
  (pcase-let ((`(,depth ,beg ,_ ,end) heading))
    (goto-char beg)
    ;; A continuation may omit the prefix or start with literal #tag.
    (while (< (point) end)
      (let* ((lbeg (point))
             (raw-end (min (line-end-position) end))
             (lend (if (and (< raw-end end)
                            (> raw-end lbeg)
                            (eq (char-before raw-end) ?\r))
                       (1- raw-end)
                     raw-end))
             (line (buffer-substring-no-properties lbeg lend)))
        (when (djot--heading-bounds line 0 (length line))
          (let ((start (+ lbeg (djot--first-nonblank-pos line))))
            (push (cons (+ start depth -1) (and (> delta 0) "#")) edits))))
      (forward-line 1)))
  edits)

(defun djot--heading-edits (delta subtree)
  "Return `(HEAD-BEG HEAD-EOL EDITS)' for shifting by DELTA (and SUBTREE).
EDITS are in descending position order: `(POSITION . STRING)' to insert
or `(POSITION)' to remove one hash.  Inspect the full document while
respecting the active editing restriction."
  (let ((lower (point-min)) (upper (point-max)) head-beg head-eol edits)
    (save-restriction
      (widen)
      (let ((pos (djot--point-probe))
            (rest (djot--headings t)) previous last)
        (while (and rest (<= (nth 3 (car rest)) pos))
          (setq previous (pop rest)))
        (unless (and rest (<= (djot--heading-block-beg (car rest)) pos))
          (user-error "Point is not on a Djot section heading"))
        (setq head-beg (cadr (car rest))
              head-eol (djot--fold-heading-eol (car rest)))
        (let ((level (caar rest)))
          (when (< (+ level delta) 1)
            (user-error "Cannot promote a level-one heading"))
          (when-let* ((gap (djot--heading-separator previous (car rest)
                                                   (- delta))))
            (push gap edits))
          (while (and rest (or (not last) (and subtree (> (caar rest) level))))
            (setq last (pop rest))
            (let ((end (nth 3 last)))
              (when (eq (char-before end) ?\n) (setq end (1- end)))
              (when (eq (char-before end) ?\r) (setq end (1- end)))
              (unless (<= lower (cadr last) end upper)
                (user-error "Heading extends outside the restriction")))
            (setq edits (djot--heading-prefix-edits last delta edits)))
          (when-let* ((gap (djot--heading-separator last (car rest) delta)))
            (push gap edits)))))
    (dolist (edit edits)
      (unless (<= lower (car edit) upper)
        (user-error "Separating the headings would edit outside narrowing")))
    (list head-beg head-eol edits)))

(defun djot--change-heading-level (delta subtree)
  "Shift the current heading by DELTA, including descendants with SUBTREE."
  (barf-if-buffer-read-only)
  (save-match-data
    (save-excursion
      (pcase-let* ((`(,head-beg ,head-eol ,edits)
                    (djot--heading-edits delta subtree))
                   (beg-marker (copy-marker head-beg nil))
                   (eol-marker (copy-marker head-eol t)))
        (unwind-protect
            (progn
              (atomic-change-group
                (dolist (edit edits)
                  (goto-char (car edit))
                  (if (cdr edit) (insert (cdr edit)) (delete-char 1))))
              ;; Reveal both parent folds ending at EOL and own folds from EOL.
              (djot--fold-reveal-point beg-marker)
              (djot--fold-reveal-point eol-marker)
              (setq djot--fold-global-state nil)
              (djot--imenu-refresh-if-active))
          (set-marker beg-marker nil)
          (set-marker eol-marker nil))))))

(defun djot-promote-heading (&optional subtree)
  "Remove one hash from the current Djot section heading.
With a prefix argument, also promote all headings in its SUBTREE.
Insert a blank line if two adjacent headings would otherwise merge."
  (interactive "*P")
  (djot--change-heading-level -1 subtree))

(defun djot-demote-heading (&optional subtree)
  "Add one hash to the current Djot section heading.
With a prefix argument, also demote all headings in its SUBTREE.
Insert a blank line if two adjacent headings would otherwise merge."
  (interactive "*P")
  (djot--change-heading-level 1 subtree))

(defun djot--split-trailing-blanks (text)
  "Split TEXT into (CONTENT . TRAILING) at trailing newlines and blank lines."
  (if (string-match "\\(\r?\n\\(?:[ \t]*\r?\n\\)*[ \t]*\\)\\'" text)
      (cons (substring text 0 (match-beginning 1))
            (match-string 1 text))
    (cons text "")))

(defun djot--separate-heading-p (left sep right)
  "Can RIGHT still open its own section after LEFT and SEP?
Ask Pass 1 about just the two adjacent blocks.  The final IR must be
a top-level heading owning its original attributes, if any."
  (let* ((text (concat left sep right))
         (start (+ (length left) (length sep)))
         (blocks (car (djot--block-parse text)))
         (last (and (> (length blocks) 0) (aref blocks (1- (length blocks))))))
    (and last (eq (djot--ir-kind last) 'heading)
         (= (djot--ir-attr-beg last)
            (djot--scan-hspace text start (length text))))))

(defun djot--extra-heading-gap (end sep next)
  "Return the extra line break, if any, between END and NEXT after SEP."
  (if-let* ((probe (and next (> end (point-min))
                        (save-excursion
                          (goto-char end)
                          (skip-chars-backward " \t\r\n")
                          (and (> (point) (point-min)) (1- (point)))))))
      (let* ((block (save-excursion
                      (goto-char probe) (djot-block-at-point)))
             (nl (if (string-suffix-p "\r\n" sep) "\r\n" "\n"))
             (extra (if (string-match-p "\n.*\n" sep) "" nl)))
        (if (memq (plist-get block :type)
                  '(paragraph caption attributes comment nil))
            ;; A paragraph absorbs any nonblank line.  A discarded attribute
            ;; or comment block would attach to the following heading.
            extra
          (let ((left (buffer-substring-no-properties
                       (plist-get block :beg) end))
                (right (buffer-substring-no-properties
                        (djot--heading-block-beg next) (nth 3 next))))
            (cond
             ((djot--separate-heading-p left sep right) "")
             ((and (not (string-empty-p extra))
                   (djot--separate-heading-p
                    left (concat sep extra) right))
              extra)
             (t (user-error "Moving would put a heading inside a block"))))))
    ""))

(defun djot--subtree-leading-gap (beg next)
  "Check the join just before BEG when NEXT becomes the first subtree."
  (save-excursion
    (goto-char beg)
    (skip-chars-backward " \t\r\n")
    (djot--extra-heading-gap
     (point) (buffer-substring-no-properties (point) beg) next)))

(defun djot--subtree-swap-plan (direction orig lower upper)
  "Compute `(A-BEG B-END REPLACEMENT NEW-POS)' to move subtree in DIRECTION.
ORIG is original point; LOWER..UPPER is the active buffer restriction."
  (save-restriction
    (widen)
    (let* ((pos (djot--point-probe))
           (headings (vconcat (djot--headings t)))
           (n (length headings))
           (idx 0))
      (while (and (< idx n) (<= (nth 3 (aref headings idx)) pos))
        (setq idx (1+ idx)))
      (unless (< idx n)
        (user-error "Point is not on a Djot section heading"))
      (let* ((cur (aref headings idx))
             (cur-beg (djot--heading-block-beg cur))
             (level (car cur)))
        (unless (<= cur-beg pos)
          (user-error "Point is not on a Djot section heading"))
        (let* ((cur-end-idx (djot--fold-subtree-end-idx headings idx))
               (pair
                (if (< direction 0)
                    (let ((p (1- idx)))
                      (while (and (>= p 0) (> (car (aref headings p)) level))
                        (setq p (1- p)))
                      (unless (and (>= p 0) (= (car (aref headings p)) level))
                        (user-error
                         "Cannot move subtree past parent or top of document"))
                      (list p idx cur-end-idx))
                  (unless (and (< cur-end-idx n)
                               (= (car (aref headings cur-end-idx)) level))
                    (user-error
                     "Cannot move subtree past parent or end of document"))
                  (list idx cur-end-idx
                        (djot--fold-subtree-end-idx headings cur-end-idx)))))
          (pcase-let* ((`(,first-idx ,second-idx ,second-end-idx) pair)
                       (a (aref headings first-idx))
                       (b (aref headings second-idx))
                       (a-beg (djot--heading-block-beg a))
                       (b-beg (djot--heading-block-beg b))
                       (next-h (and (< second-end-idx n)
                                    (aref headings second-end-idx)))
                       (b-end (if next-h
                                  (djot--heading-block-beg next-h)
                                (point-max)))
                       (a-parts (djot--split-trailing-blanks
                                 (buffer-substring-no-properties a-beg b-beg)))
                       (b-parts (djot--split-trailing-blanks
                                 (buffer-substring-no-properties b-beg b-end)))
                       (a-body (car a-parts))
                       (b-body (car b-parts))
                       (lead (djot--subtree-leading-gap a-beg b))
                       (sep (concat (cdr a-parts)
                                    (djot--extra-heading-gap
                                     (+ b-beg (length b-body))
                                     (cdr a-parts) a)))
                       (tail (concat (cdr b-parts)
                                     (djot--extra-heading-gap
                                      (+ a-beg (length a-body))
                                      (cdr b-parts) next-h)))
                       (moved-len (length (if (< direction 0) b-body a-body)))
                       (rel (min moved-len
                                 (- orig (if (< direction 0) b-beg a-beg))))
                       (new-pos (+ a-beg (length lead) rel
                                   (if (< direction 0) 0
                                     (+ (length b-body) (length sep))))))
            (unless (and (<= lower a-beg) (<= b-end upper))
              (user-error "Subtree extends outside the restriction"))
            (list a-beg b-end
                  (concat lead b-body sep a-body tail) new-pos)))))))

(defun djot--move-subtree (direction)
  "Move the current Djot section subtree in DIRECTION (-1 up, 1 down)."
  (barf-if-buffer-read-only)
  (save-match-data
    (pcase-let* ((`(,a-beg ,b-end ,replacement ,new-pos)
                  (djot--subtree-swap-plan
                   direction (point) (point-min) (point-max)))
                 (end-marker (copy-marker b-end t)))
      (unwind-protect
          (progn
            (atomic-change-group
              (goto-char a-beg)
              (delete-region a-beg b-end)
              (insert replacement))
            (djot--outline-clear a-beg end-marker)
            (djot--fold-clear a-beg end-marker)
            (setq djot--fold-global-state nil)
            (goto-char new-pos)
            (djot--imenu-refresh-if-active))
        (set-marker end-marker nil)))))

(defun djot-move-subtree-up ()
  "Move the current Djot section subtree above its previous sibling."
  (interactive "*")
  (djot--move-subtree -1))

(defun djot-move-subtree-down ()
  "Move the current Djot section subtree below its next sibling."
  (interactive "*")
  (djot--move-subtree 1))

;;;; Heading motion, goto and subtree selection

(defun djot--heading-visible-p (pos)
  "Return non-nil if the Djot heading starting at POS is not folded."
  (not (invisible-p pos)))

(defun djot--heading-line-beg (heading)
  "Return the line-beginning position of HEADING's first hash."
  (save-excursion
    (goto-char (cadr heading))
    (line-beginning-position)))

(defun djot--heading-index-at (headings pos)
  "Return the index in HEADINGS of the section covering POS, or nil."
  (let ((lo 0)
        (hi (length headings)))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (<= (cadr (aref headings mid)) pos)
            (setq lo (1+ mid))
          (setq hi mid))))
    (cond
     ((and (< lo (length headings))
           (<= (djot--heading-block-beg (aref headings lo)) pos))
      lo)
     ((> lo 0) (1- lo)))))

(defun djot--subtree-bounds (&optional pos)
  "Return `(BEG END HEADING HEADINGS IDX END-IDX)' for subtree at POS, or nil."
  (let* ((headings (djot--fold-visible-headings))
         (idx (djot--heading-index-at headings (or pos (point)))))
    (when idx
      (let* ((n (length headings))
             (heading (aref headings idx))
             (beg (max (point-min) (djot--heading-block-beg heading)))
             (end-idx (djot--fold-subtree-end-idx headings idx))
             (end (if (< end-idx n)
                      (min (point-max)
                           (djot--heading-block-beg (aref headings end-idx)))
                    (point-max))))
        (list beg end heading headings idx end-idx)))))

(defun djot--move-visible-heading (direction count)
  "Move COUNT visible Djot headings in DIRECTION (-1 backward, 1 forward)."
  (when (> count 0)
    (let* ((headings (djot--fold-visible-headings))
           (n (length headings))
           (bound (if (> direction 0)
                      (line-end-position)
                    (line-beginning-position)))
           (i (if (> direction 0) 0 (1- n)))
           (rem count)
           target)
      (while (and (<= 0 i) (< i n) (> rem 0))
        (let* ((h (aref headings i))
               (hbeg (cadr h)))
          (when (and (if (> direction 0) (> hbeg bound) (< hbeg bound))
                     (djot--heading-visible-p hbeg))
            (setq target h
                  rem (1- rem))))
        (setq i (+ i direction)))
      (if target
          (goto-char (djot--heading-line-beg target))
        (message (if (> direction 0)
                     "No next visible Djot heading"
                   "No previous visible Djot heading"))))))

(defun djot-next-visible-heading (&optional arg)
  "Move forward ARG visible Djot section headings."
  (interactive "p")
  (let ((count (or arg 1)))
    (if (< count 0)
        (djot--move-visible-heading -1 (- count))
      (djot--move-visible-heading 1 count))))

(defun djot-previous-visible-heading (&optional arg)
  "Move backward ARG visible Djot section headings."
  (interactive "p")
  (let ((count (or arg 1)))
    (if (< count 0)
        (djot--move-visible-heading 1 (- count))
      (djot--move-visible-heading -1 count))))

(defun djot--move-heading-same-level (direction count)
  "Move COUNT sibling headings in DIRECTION (-1 backward, 1 forward)."
  (let* ((headings (djot--fold-visible-headings))
         (idx (djot--heading-index-at headings (point))))
    (unless idx
      (user-error "Before first Djot section heading"))
    (let* ((level (car (aref headings idx)))
           (n (length headings))
           (i (+ idx direction))
           (rem count)
           target)
      (while (and (<= 0 i) (< i n) (> rem 0))
        (let* ((h (aref headings i))
               (lvl (car h)))
          (cond
           ((< lvl level) (setq i (if (< direction 0) -1 n)))
           ((and (= lvl level) (djot--heading-visible-p (cadr h)))
            (setq target h
                  rem (1- rem)
                  i (+ i direction)))
           (t (setq i (+ i direction))))))
      (when target
        (goto-char (djot--heading-line-beg target)))
      (when (> rem 0)
        (user-error (if (< direction 0)
                        "No previous same-level Djot heading"
                      "No following same-level Djot heading"))))))

(defun djot-forward-heading-same-level (&optional arg)
  "Move forward ARG sibling Djot headings at the same level."
  (interactive "p")
  (let ((count (or arg 1)))
    (cond
     ((< count 0) (djot--move-heading-same-level -1 (- count)))
     ((> count 0) (djot--move-heading-same-level 1 count)))))

(defun djot-backward-heading-same-level (&optional arg)
  "Move backward ARG sibling Djot headings at the same level."
  (interactive "p")
  (let ((count (or arg 1)))
    (cond
     ((< count 0) (djot--move-heading-same-level 1 (- count)))
     ((> count 0) (djot--move-heading-same-level -1 count)))))

(defun djot-up-heading (&optional arg)
  "Move up ARG parent Djot section heading levels."
  (interactive "p")
  (let ((count (or arg 1)))
    (when (> count 0)
      (let* ((headings (djot--fold-visible-headings))
             (idx (djot--heading-index-at headings (point))))
        (unless idx
          (user-error "Before first Djot section heading"))
        (let ((cur idx)
              (rem count)
              moved)
          (while (> rem 0)
            (let ((level (car (aref headings cur)))
                  (p (1- cur))
                  found)
              (while (and (>= p 0) (not found))
                (if (< (car (aref headings p)) level)
                    (setq found p)
                  (setq p (1- p))))
              (if found
                  (setq cur found
                        moved t
                        rem (1- rem))
                (setq rem 0))))
          (unless moved
            (user-error "Already at top-level Djot heading"))
          (goto-char (djot--heading-line-beg (aref headings cur)))
          (djot--fold-reveal-point))))))

(defun djot--goto-candidates ()
  "Return an alist of `(LABEL . POS)' breadcrumb candidates for `djot-goto'."
  (let ((headings (djot--fold-visible-headings))
        (seen (make-hash-table :test #'equal))
        stack
        result)
    (dotimes (i (length headings))
      (let* ((h (aref headings i))
             (level (car h))
             (title (string-trim (nth 2 h)))
             (pos (djot--heading-line-beg h)))
        (when (string-empty-p title) (setq title "(untitled)"))
        (while (and stack (>= (caar stack) level))
          (pop stack))
        (push (cons level title) stack)
        (let* ((base (concat (make-string level ?#) " "
                             (mapconcat #'cdr (reverse stack) " > ")))
               (label base)
               (n (gethash base seen 1)))
          (while (gethash label seen)
            (setq n (1+ n)
                  label (format "%s (%d)" base n)))
          (puthash label 1 seen)
          (puthash base n seen)
          (push (cons label pos) result))))
    (nreverse result)))

(defun djot-goto ()
  "Jump interactively to a Djot section heading with breadcrumb completion."
  (interactive)
  (let ((candidates (djot--goto-candidates)))
    (unless candidates
      (user-error "No Djot section headings in buffer"))
    (let* ((choice (completing-read "Jump to heading: " candidates nil t))
           (pos (cdr (assoc choice candidates))))
      (when pos
        (xref-push-marker-stack)
        (goto-char pos)
        (djot--fold-reveal-point)))))

(defun djot-narrow-to-subtree ()
  "Restrict editing to the Djot section subtree at point.
Use \\[widen] to restore access to the whole buffer."
  (interactive)
  (let ((bounds (djot--subtree-bounds)))
    (unless bounds
      (user-error "Before first Djot section heading"))
    (narrow-to-region (nth 0 bounds) (nth 1 bounds))))

(defun djot-mark-subtree ()
  "Select the Djot section subtree at point, including leading attributes."
  (interactive)
  (let ((bounds (djot--subtree-bounds)))
    (unless bounds
      (user-error "Before first Djot section heading"))
    (goto-char (nth 0 bounds))
    (push-mark (nth 1 bounds) nil t)))

(defun djot--heading-gap-after (trail end &optional nl)
  "Return extra trailing line breaks needed for TRAIL before END.
Use NL as the line-ending string, defaulting to \"\\n\"."
  (let ((eol (or nl "\n")))
    (cond
     ((>= end (save-restriction (widen) (point-max))) "")
     ((string-match-p "\n.*\n" trail) "")
     ((string-search "\n" trail) eol)
     (t (concat eol eol)))))

(defun djot--fold-prepare-insert (pos limit)
  "Keep folds within LIMIT closed while exposing insertions at POS."
  (let ((outline-p (bound-and-true-p outline-minor-mode))
        lo hi)
    (dolist (ov (overlays-at pos))
      (cond
       ((overlay-get ov 'djot-fold)
        (let ((s (overlay-start ov))
              (e (overlay-end ov)))
          (if (and (<= e limit) (< s pos))
              (move-overlay ov s pos)
            (delete-overlay ov))))
       ((and outline-p
             (overlay-buffer ov)
             (eq (overlay-get ov 'invisible) 'outline))
        (let* ((s (overlay-start ov))
               (e (overlay-end ov))
               (from (if (and (<= e limit) (< s pos)) pos s)))
          (setq lo (if lo (min lo from) from)
                hi (if hi (max hi e) e))))))
    (when lo
      (save-match-data
        (save-restriction
          (widen)
          (outline-flag-region lo hi nil))))))

(defun djot--insert-heading-indent (content-end nl level indent)
  "Validate heading insertion at CONTENT-END after NL and return indent.
Fall back to column 0 when INDENT would nest the LEVEL heading inside a
preceding block, and signal a user error inside an unclosed block."
  (save-restriction
    (widen)
    (let ((probe (save-excursion
                   (goto-char content-end)
                   (skip-chars-backward " \t\r\n")
                   (and (> (point) (point-min)) (1- (point))))))
      (if (not probe)
          indent
        (let* ((block (save-excursion
                        (goto-char probe)
                        (djot-block-at-point)))
               (type (plist-get block :type)))
          (if (memq type '(paragraph caption attributes comment nil))
              indent
            (let* ((left (buffer-substring-no-properties
                          (plist-get block :beg) content-end))
                   (sep (concat nl nl))
                   (hashes (concat (make-string level ?#) " ")))
              (cond
               ((djot--separate-heading-p
                 left sep (concat indent hashes))
                indent)
               ((and (not (string-empty-p indent))
                     (djot--separate-heading-p left sep hashes))
                "")
               (t (user-error
                   "Cannot insert heading inside an unclosed block"))))))))))

(defun djot-insert-heading-respect-content ()
  "Insert a sibling Djot heading at the end of the current section subtree."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (let* ((lower (point-min))
           (upper (point-max))
           (probe (if (and (> (point) lower) (= (point) upper))
                      (1- (point))
                    (point)))
           (all (save-restriction (widen) (vconcat (djot--headings t))))
           (n (length all))
           (idx (save-restriction (widen) (djot--heading-index-at all probe))))
      (if idx
          (let* ((heading (aref all idx))
                 (block-beg (djot--heading-block-beg heading))
                 (end-idx (djot--fold-subtree-end-idx all idx))
                 (end (if (< end-idx n)
                          (djot--heading-block-beg (aref all end-idx))
                        (save-restriction (widen) (point-max))))
                 (hbeg (cadr heading))
                 (level (car heading)))
            (unless (and (<= lower block-beg) (<= end upper))
              (user-error "Subtree extends outside the restriction"))
            (let* ((nl (djot--line-ending-at hbeg))
                   (raw-indent (save-excursion
                                 (goto-char hbeg)
                                 (buffer-substring-no-properties
                                  (max lower (pos-bol)) hbeg)))
                   (content-end (djot--fold-trim-end hbeg end t))
                   (indent (djot--insert-heading-indent
                            content-end nl level raw-indent))
                   (trail (buffer-substring-no-properties content-end end))
                   (extra (djot--heading-gap-after trail end nl))
                   (prefix (concat nl nl indent (make-string level ?#) " "))
                   (target nil))
              (djot--fold-prepare-insert content-end end)
              (setq djot--fold-global-state nil)
              (atomic-change-group
                (goto-char content-end)
                (insert prefix)
                (setq target (point))
                (unless (string-empty-p extra)
                  (insert extra)))
              (goto-char target)))
        (let ((limit (if (> n 0)
                         (djot--heading-block-beg (aref all 0))
                       (save-restriction (widen) (point-max)))))
          (unless (<= limit upper)
            (user-error "Preamble extends outside the restriction"))
          (let* ((nl (djot--line-ending-at lower))
                 (content-end (djot--fold-trim-end lower limit t))
                 (empty (= content-end lower))
                 (trail (buffer-substring-no-properties content-end limit))
                 (after (djot--heading-gap-after trail limit nl))
                 target)
            (unless empty
              (djot--insert-heading-indent content-end nl 1 ""))
            (djot--fold-prepare-insert content-end limit)
            (setq djot--fold-global-state nil)
            (atomic-change-group
              (goto-char content-end)
              (insert (if empty "# " (concat nl nl "# ")))
              (setq target (point))
              (unless (string-empty-p after)
                (insert after)))
            (goto-char target)))))))

;;;; Link resolution and navigation

(cl-defstruct (djot--defs (:type vector) (:copier nil)
                          (:constructor djot--make-defs
                           (owner tick ctx locations
                            &optional cache-ctx blocks def-gen anchors
                            with-anchors)))
  "Cached widened-buffer definitions for OWNER at character TICK."
  owner tick ctx locations all links cache-ctx blocks def-gen anchors
  with-anchors)

(defvar-local djot--defs-cache nil
  "Cached `djot--defs' snapshot for the current buffer modification tick.")

(defsubst djot--inline-span-contains-p (smap text beg end pos)
  "Return non-nil if mapped inline span BEG..END in TEXT via SMAP covers POS."
  (when-let* ((a (and (< beg end) (djot--slice-map-pos smap beg)))
              ((<= a pos))
              (b (djot--slice-map-end smap text end)))
    (< pos b)))

(defun djot--autolink-trailing-attrs (text end &optional pairs)
  "Return trailing `(ATTRS . AFTER)' after an autolink at END in TEXT.
Honor PAIRS (`direct' to parse at END without scanning TEXT, or a
`djot--inline-pairs' table) when an earlier `{' may suppress
attributes via a failed-attribute replay range."
  (when (and (< end (length text)) (eq (aref text end) ?{))
    (let ((entry (if (or (eq pairs 'direct)
                         (and (null pairs) (eq (string-search "{" text) end)))
                     (djot--parse-consecutive-attrs
                      text end (length text))
                   (gethash end (or pairs
                                    (djot--inline-pairs
                                     text 0 (length text)))))))
      (when (and (consp entry) (car entry))
        entry))))

(defun djot--inline-hit-end (type text beg end)
  "Return logical hit end for TYPE in TEXT[BEG..END).
Include valid trailing attributes attached to an autolink."
  (or (and (eq type 'link) (< beg end) (eq (aref text beg) ?<)
           (cdr (djot--autolink-trailing-attrs text end)))
      end))

(defun djot--link-extract-suffix (type text beg end from to &optional pairs)
  "Parse destination syntax for TYPE link in TEXT[BEG..END) (label FROM..TO).
Return `(inline URL ATTRS)', `(reference TARGET-OR-NIL ATTRS)', or nil.
Inline targets honor an explicit lowercase `href' or `src' attribute.
Optional PAIRS supplies precomputed inline pairing data for TEXT."
  (if (eq (aref text beg) ?<)
      (let* ((raw (substring text from to))
             (url (if (string-search ":" raw) raw (concat "mailto:" raw)))
             (attrs (car (djot--autolink-trailing-attrs text end pairs)))
             (over (assoc "href" attrs)))
        (list 'inline (if over (cdr over) url) attrs))
    (let* ((image (eq type 'image))
           (pairs (djot--inline-pairs text beg end))
           (suffix (djot--label-suffix text (1+ to) end pairs image)))
      (when (and suffix (= (djot--suffix-resume suffix) end))
        (let* ((kind (djot--suffix-kind suffix))
               (attrs (djot--suffix-attrs suffix))
               (raw (djot--suffix-target suffix))
               (key (if image "src" "href"))
               (over (assoc key attrs))
               (target (if (eq kind 'inline)
                           (if over (cdr over) raw)
                         raw)))
          (list kind target attrs))))))

(defun djot--navigation-target (ctx locations type text beg end from to)
  "Resolve TYPE link at TEXT[BEG..END) (label FROM..TO) via CTX and LOCATIONS.
Only the occurrence at point needs its suffix and implicit label read."
  (if (eq type 'footnote-ref)
      (djot--navigation-lookup locations (djot--ctx-footnotes ctx)
                               (djot--normalize-ref (substring text from to)))
    (pcase (djot--link-extract-suffix type text beg end from to)
      (`(inline ,target ,_) target)
      (`(reference ,target ,attrs)
       (let* ((label (or target (djot--heading-id-text
                                 (substring text from to) ctx)))
              (key (djot--normalize-ref label))
              (links (djot--ctx-links ctx))
              (entry (and (not (string-empty-p key)) (gethash key links)))
              (attr-key (if (eq type 'image) "src" "href")))
         (if entry
             (or (djot--navigation-lookup locations links key)
                 (cdr (assoc attr-key attrs))
                 (cdr (assoc attr-key (cdr entry)))
                 (car entry))
           (cdr (assoc attr-key attrs))))))))

(defun djot--build-def-anchors (locations blocks)
  "Index integer definition positions in LOCATIONS relative to BLOCKS.
Return a vector of `[POSITIONS KEY SLOT REL]', or nil if any position
lies outside BLOCKS."
  (let ((ok t)
        anchors)
    (maphash
     (lambda (_table positions)
       (when ok
         (maphash
          (lambda (key pos)
            (when (and ok (integerp pos))
              (if-let* ((hit (djot--edit-locate blocks (1+ pos)))
                        (slot (car hit))
                        (blk (aref blocks slot))
                        (bbeg (+ (cdr hit) (djot--block-beg blk)))
                        (bend (+ (cdr hit) (djot--block-end blk)))
                        ((and (<= bbeg pos) (< pos bend))))
                  (push (vector positions key slot (- pos bbeg)) anchors)
                (setq ok nil))))
          positions)))
     locations)
    (and ok (vconcat anchors))))

(defun djot--relocate-defs (snap blocks tick)
  "Shift SNAP's definition positions to current BLOCKS offsets at TICK."
  (let* ((n (length blocks))
         (offsets (make-vector n 0))
         (anchors (djot--defs-anchors snap)))
    (djot--edit-expand-offsets blocks offsets 0 n 0)
    (dotimes (i (length anchors))
      (let* ((a (aref anchors i))
             (slot (aref a 2))
             (blk (aref blocks slot)))
        (puthash (aref a 1)
                 (+ (aref offsets slot) (djot--block-beg blk) (aref a 3))
                 (aref a 0))))
    (setf (djot--defs-tick snap) tick
          (djot--defs-all snap) nil
          (djot--defs-links snap) nil)
    snap))

(defun djot--defs-snapshot (&optional force-anchors)
  "Return cached `djot--defs' snapshot for the widened buffer at this tick.
When FORCE-ANCHORS is non-nil, ensure non-heading/footnote anchors exist."
  (let ((tick (buffer-chars-modified-tick))
        (snap djot--defs-cache))
    (cond
     ((and snap
           (eq (djot--defs-owner snap) (current-buffer))
           (eql (djot--defs-tick snap) tick)
           (or (not force-anchors) (djot--defs-with-anchors snap)))
      snap)
     ((and (not force-anchors)
           djot-incremental-mode
           snap
           (eq (djot--defs-owner snap) (current-buffer))
           (vectorp (djot--defs-anchors snap))
           (save-restriction
             (widen)
             (and (not (djot--buffer-has-explicit-id-p))
                  (progn
                    (let ((case-fold-search nil))
                      (djot--edit-refresh))
                    (let ((cache djot--edit-cache))
                      (and cache
                           (eq (djot--cache-owner cache) (current-buffer))
                           (eq (djot--cache-context cache)
                               (djot--defs-cache-ctx snap))
                           (eq (djot--cache-blocks cache)
                               (djot--defs-blocks snap))
                           (eql (djot--cache-def-gen cache)
                                (djot--defs-def-gen snap))))))))
      (djot--relocate-defs snap (djot--defs-blocks snap) tick))
     (t
      ;; Keep the renderer's first-reference order for heading IDs.
      (let* ((explicit-ids (and (or force-anchors
                                    (djot--buffer-has-explicit-id-p))
                                t))
             (locations (make-hash-table :test #'eq))
             (ctx (djot--scan-document
                   :anchors (and explicit-ids locations)
                   :force-anchors explicit-ids
                   :on-def (lambda (table key source offset)
                             (djot--navigation-record
                              locations table key source offset))))
             cache blocks anchors)
        (setf (djot--ctx-observer ctx) nil)
        (when (and djot-incremental-mode (not explicit-ids))
          (save-restriction
            (widen)
            (let ((case-fold-search nil))
              (djot--edit-refresh))
            (setq cache djot--edit-cache)
            (when (and cache (eq (djot--cache-owner cache) (current-buffer)))
              (setq blocks (djot--cache-blocks cache)
                    anchors (djot--build-def-anchors locations blocks)))))
        (setq djot--defs-cache
              (djot--make-defs
               (current-buffer) tick ctx locations
               (and anchors (djot--cache-context cache))
               (and anchors blocks)
               (and anchors (djot--cache-def-gen cache))
               anchors explicit-ids)))))))

(defun djot--defs-snapshot-with-anchors ()
  "Return `djot--defs-snapshot', enabling anchor scan if footnotes exist."
  (djot--defs-snapshot (and (djot--buffer-has-footnote-ref-p) t)))

(defun djot--resolve-navigation-target (target locations &optional no-anchor)
  "Finalize raw navigation TARGET against heading LOCATIONS.
When NO-ANCHOR is non-nil (for images), return nil on `#fragment' targets."
  (cond
   ((integerp target) target)
   ((or (null target) (string-empty-p target)) nil)
   ((string-prefix-p "#" target)
    (unless no-anchor
      (djot--anchor-lookup locations (substring target 1))))
   (t (substring-no-properties target))))

(defun djot--link-local-target (type text beg end from to)
  "Resolve self-contained link TYPE in TEXT[BEG..END) (label FROM..TO).
Return a destination string, `fallback' when document-wide tables are
needed, or `none'."
  (if (eq type 'footnote-ref)
      'fallback
    (pcase (djot--link-extract-suffix type text beg end from to)
      (`(inline ,target ,_)
       (cond
        ((or (null target) (string-empty-p target)) 'none)
        ((string-prefix-p "#" target) (if (eq type 'image) 'none 'fallback))
        (t (substring-no-properties target))))
      (`(reference ,_ ,_) 'fallback)
      (_ 'none))))

(defun djot--prune-shadowed-local-notes (beg end local-ctx local-locs)
  "Remove shadowed footnote bodies from LOCAL-CTX in block BEG..END.
LOCAL-LOCS holds local note offsets.  Return non-nil when local note
bodies match the document-wide winners, or nil if an earlier shadowed
definition inside the same block actually won globally."
  (let* ((local-notes (djot--ctx-footnotes local-ctx))
         (snap (djot--defs-snapshot))
         (doc-notes (djot--ctx-footnotes (djot--defs-ctx snap)))
         (doc-locs (djot--defs-locations snap))
         (base (1- beg))
         (ok t)
         drop)
    (maphash
     (lambda (key _body)
       (when ok
         (let ((lpos (and local-locs
                          (djot--navigation-lookup
                           local-locs local-notes key)))
               (dpos (djot--navigation-lookup doc-locs doc-notes key)))
           (unless (and lpos dpos (= (+ base lpos) dpos))
             (if (and dpos (<= beg dpos) (< dpos end))
                 (setq ok nil)
               (push key drop))))))
     local-notes)
    (when ok
      (dolist (key drop)
        (remhash key local-notes)))
    ok))

(defun djot--block-inline-at-pos (pos &optional in-note)
  "Locate innermost link, image or footnote-ref at 0-based widened POS.
When IN-NOTE is `outside', skip footnote definition bodies in the block.
Return `(TYPE TEXT BEG END FROM TO)', `none', or `fallback'."
  (let* ((block (save-excursion
                  (goto-char (1+ pos))
                  (djot-block-at-point)))
         (btype (plist-get block :type)))
    (if (or (null block)
            (memq btype '(code-block raw-block thematic-break
                          link-definition caption attributes comment)))
        'none
      (let* ((beg (plist-get block :beg))
             (end (plist-get block :end))
             (local-pos (- pos (1- beg)))
             (local-locs nil)
             (hit nil)
             (on-inline
              (lambda (type text smap b e from to)
                ;; Outer labels are reported before their children.
                (when (and (memq type '(link image footnote-ref))
                           (djot--inline-span-contains-p
                            smap text b (djot--inline-hit-end type text b e)
                            local-pos))
                  (setq hit (list type text b e from to)))))
             (on-def
              (unless (eq in-note 'outside)
                (lambda (table key source offset)
                  (unless (eq table 'heading)
                    (unless local-locs
                      (setq local-locs (make-hash-table :test #'eq)))
                    (djot--navigation-record
                     local-locs table key source offset)))))
             (obs (djot--make-observer nil on-inline on-def nil))
             (parser (djot--edit-parser beg end obs))
             (local-ctx (djot-parser--ctx parser))
             (notes (djot--ctx-footnotes local-ctx))
             (has-notes (if (eq in-note 'outside)
                            (progn (clrhash notes) nil)
                          (> (hash-table-count notes) 0))))
        (if (and has-notes
                 (not (djot--prune-shadowed-local-notes
                       beg end local-ctx local-locs)))
            'fallback
          (while (djot-parser-next parser))
          (when (and (null hit) has-notes
                     (> (hash-table-count notes) 0))
            (djot--navigation-unused-notes
             parser (djot--make-observer nil on-inline nil nil)))
          (or hit 'none))))))

(defsubst djot--fn-anchor-name-p (name)
  "Return non-nil if NAME is an auto-generated `#fn<N>' or `#fnref<N>' ID."
  (and (stringp name)
       (let ((case-fold-search nil))
         (string-match-p "\\`fn\\(?:ref\\)?[0-9]+\\'" name))))

(defsubst djot--raw-fn-anchor-p (target)
  "Return non-nil if raw TARGET is an auto-generated `#fn<N>' or `#fnref<N>'."
  (and (stringp target)
       (string-prefix-p "#" target)
       (djot--fn-anchor-name-p (djot--decode-link (substring target 1)))))

(defun djot--link-scan-full (pos &optional force-anchors)
  "Resolve the link at 0-based POS via a full parse.
When FORCE-ANCHORS is non-nil, record footnote anchors on demand."
  (let* ((locations (make-hash-table :test #'eq))
         ctx
         hit-type
         (target 'unset)
         (on-inline
          (lambda (type text smap beg end from to)
            ;; Outer labels are reported before their children.
            (when (and (memq type '(link image footnote-ref))
                       (djot--inline-span-contains-p
                        smap text beg (djot--inline-hit-end type text beg end)
                        pos))
              (setq hit-type type
                    target (djot--navigation-target
                            ctx locations type text beg end from to))))))
    ;; Keep the renderer's first-reference order for heading IDs.
    (djot--scan-document
     :init-ctx (lambda (c) (setq ctx c))
     :anchors locations
     :force-anchors force-anchors
     :on-def (lambda (table key source offset)
               (djot--navigation-record locations table key source offset))
     :on-inline on-inline
     :unused-notes (lambda () (eq target 'unset))
     :unused-observer (djot--make-observer nil on-inline nil nil))
    (unless (eq target 'unset)
      (let ((no-anchor (eq hit-type 'image)))
        (or (djot--resolve-navigation-target target locations no-anchor)
            (when (and (not no-anchor) (not force-anchors)
                       (djot--raw-fn-anchor-p target))
              (djot--link-scan-full pos t)))))))

(defun djot--link-at-point (&optional fragment)
  "Return an absolute destination position or URL for the link at point.
With FRAGMENT, locate that heading ID instead of reading a link."
  (let ((probe (djot--point-probe)))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (let ((case-fold-search nil))
            (if fragment
                (let* ((snap (djot--defs-snapshot))
                       (pos (djot--navigation-lookup
                             (djot--defs-locations snap) 'heading fragment)))
                  (if (or pos
                          (djot--defs-with-anchors snap)
                          (not (djot--fn-anchor-name-p fragment)))
                      pos
                    (djot--navigation-lookup
                     (djot--defs-locations (djot--defs-snapshot t))
                     'heading fragment)))
              (goto-char probe)
              (when (and (eobp) (not (bolp))) (backward-char))
              (let ((pos (1- (point))))
                (if (not djot-incremental-mode)
                    (djot--link-scan-full pos)
                  (pcase (djot--block-inline-at-pos pos)
                    ('none nil)
                    ('fallback (djot--link-scan-full pos))
                    (`(,type ,text ,b ,e ,from ,to)
                     (let ((local (djot--link-local-target
                                   type text b e from to)))
                       (cond
                        ((eq local 'none) nil)
                        ((stringp local) local)
                        (t
                         (let* ((snap (djot--defs-snapshot))
                                (locs (djot--defs-locations snap))
                                (no-anchor (eq type 'image))
                                (raw (djot--navigation-target
                                      (djot--defs-ctx snap) locs
                                      type text b e from to)))
                           (or (djot--resolve-navigation-target
                                raw locs no-anchor)
                               (when (and (not no-anchor)
                                          (not (djot--defs-with-anchors snap))
                                          (djot--raw-fn-anchor-p raw))
                                 (djot--resolve-navigation-target
                                  raw
                                  (djot--defs-locations
                                   (djot--defs-snapshot t))))))))))))))))))))

(defun djot--visit-link (buffer pos)
  "Visit POS in BUFFER, saving the origin in the standard xref history."
  (xref-push-marker-stack)
  (unless (eq buffer (current-buffer)) (switch-to-buffer buffer))
  (when pos
    (unless (<= (point-min) pos (point-max)) (widen))
    (goto-char pos)
    (djot--fold-reveal-point pos)))

(defun djot--follow-file (target)
  "Visit local file TARGET, optionally jumping to a Djot heading fragment."
  (pcase-let* ((parsed (djot--parse-local-target target))
               (`(,file ,path ,fragment) parsed))
    (unless (and file
                 (not (file-remote-p file))
                 (file-regular-p file)
                 (file-readable-p file))
      (user-error "No readable local file: %s"
                  (if (and path (not (djot--raw-or-control-p path)))
                      path
                    target)))
    (let* ((existing (find-buffer-visiting file))
           (buffer (or existing (find-file-noselect file)))
           ok pos)
      (unwind-protect
          (progn
            (setq pos (when fragment
                        (with-current-buffer buffer
                          (and (derived-mode-p 'djot-mode)
                               (djot--link-at-point fragment)))))
            (when (and fragment (not pos))
              (user-error "No Djot anchor with ID %s" fragment))
            (setq ok t)
            (djot--visit-link buffer pos))
        (when (and (not ok) (not existing) (buffer-live-p buffer))
          (kill-buffer buffer))))))

(defun djot-follow-link ()
  "Follow the innermost Djot link, image or footnote at point.
Jump to a reference definition or heading, visit a local file, or
open a web or mail link with `browse-url'.  Use \\[xref-go-back] to
return after a jump.  Widen if the destination is outside narrowing."
  (interactive)
  (save-match-data
    (let ((target (djot--link-at-point))
          (case-fold-search t))
      (cond
       ((not target) (user-error "No resolved Djot link at point"))
       ((integerp target) (djot--visit-link (current-buffer) target))
       ((string-match-p "\\`\\(?:https?://\\|mailto:\\)" target)
        (browse-url target))
       ((and (string-match-p "\\`[a-z][a-z0-9+.-]*:" target)
             (not (file-name-absolute-p target)))
        (user-error "Unsupported link scheme"))
       (t (djot--follow-file target))))))

;;;; Xref backend

(defun djot--build-definitions-table (ctx locations links-only)
  "Build a definitions hash table from CTX and LOCATIONS.
With LINKS-ONLY, include only link labels and implicit heading aliases."
  (let ((defs (make-hash-table :test #'equal))
        (links-map (gethash (djot--ctx-links ctx) locations))
        (heads (gethash 'heading locations)))
    ;; Record heading aliases first so explicit link defs win on ties.
    (when heads
      (maphash (lambda (k entry)
                 (let ((url (car entry)))
                   (when (and (stringp url) (string-prefix-p "#" url))
                     (when-let* ((pos (gethash (substring url 1) heads)))
                       (puthash k pos defs)))))
               (djot--ctx-links ctx)))
    (when links-map
      (maphash (lambda (k pos)
                 (when (integerp pos)
                   (let ((key (if (and (not links-only)
                                       (or (string-prefix-p "#" k)
                                           (and (string-prefix-p "[^" k)
                                                (string-suffix-p "]" k))))
                                  (concat "[" k "]")
                                k)))
                     (puthash key pos defs))))
               links-map))
    ;; A reference label such as #A must keep its own definition.
    (unless links-only
      (when-let* ((notes (gethash (djot--ctx-footnotes ctx) locations)))
        (maphash (lambda (k pos)
                   (when (integerp pos)
                     (puthash (concat "[^" k "]") pos defs)))
                 notes))
      (when heads
        (maphash (lambda (k pos)
                   (when (and (integerp pos) (not (string-empty-p k)))
                     (puthash (concat "#" k) pos defs)))
                 heads)))
    defs))

(defun djot--xref-definitions-table (&optional links-only force-anchors)
  "Map definition identifiers to buffer positions.
With LINKS-ONLY, include just link labels and implicit heading aliases.
Otherwise also add footnotes as `[^name]' and heading anchors as `#id'.
When FORCE-ANCHORS is non-nil, ensure footnote anchors are indexed.
Callers must treat the returned hash table as read-only."
  (let ((snap (djot--defs-snapshot force-anchors)))
    (if links-only
        (or (djot--defs-links snap)
            (setf (djot--defs-links snap)
                  (djot--build-definitions-table
                   (djot--defs-ctx snap) (djot--defs-locations snap) t)))
      (or (djot--defs-all snap)
          (setf (djot--defs-all snap)
                (djot--build-definitions-table
                 (djot--defs-ctx snap) (djot--defs-locations snap) nil))))))

(defun djot--format-def-identifier (type key)
  "Format canonical xref identifier string for definition TYPE and KEY."
  (pcase type
    ('heading
     (unless (string-empty-p key)
       (propertize (concat "#" key) 'djot--xref-kind 'anchor)))
    ('footnote-definition (concat "[^" key "]"))
    (_ (propertize key 'djot--xref-kind 'reference))))

(defun djot--definition-at-point (node)
  "Return the canonical xref identifier for definition NODE, or nil.
NODE is a source-path entry of type `link-definition',
`footnote-definition' or `heading'."
  (when-let* ((type (plist-get node :type))
              (target (djot--block-body-beg node)))
    (let* ((snap (djot--defs-snapshot))
           (ctx (djot--defs-ctx snap))
           (locs (djot--defs-locations snap))
           (positions (gethash (pcase type
                                 ('heading 'heading)
                                 ('footnote-definition
                                  (djot--ctx-footnotes ctx))
                                 (_ (djot--ctx-links ctx)))
                               locs))
           found)
      (when positions
        (maphash (lambda (key pos)
                   (when (and (not found) (eql pos target))
                     (setq found (djot--format-def-identifier type key))))
                 positions))
      (unless found
        (djot--scan-document
         :on-def (lambda (table key _source offset)
                   (when (and offset (= (1+ offset) target)
                              (eq (eq table 'heading) (eq type 'heading)))
                     (setq found (djot--format-def-identifier type key))))
         :stop-fn (lambda () found)
         :unused-notes (not (eq type 'heading))))
      found)))

(defun djot--xref-ref-mode (identifier)
  "Return (MODE . WANT) describing a reference search for IDENTIFIER."
  (let ((kind (get-text-property 0 'djot--xref-kind identifier)))
    (cond
     ((eq kind 'reference) (cons 'link identifier))
     ((and (eq kind 'anchor)
           (string-prefix-p "#" identifier)
           (> (length identifier) 1))
      (cons 'anchor (substring-no-properties identifier 1)))
     ((and (not (eq kind 'inline))
           (string-prefix-p "[^" identifier)
           (string-suffix-p "]" identifier)
           (> (length identifier) 3))
      (cons 'footnote (djot--normalize-ref (substring identifier 2 -1))))
     ((and (string-prefix-p "#" identifier) (> (length identifier) 1))
      (cons 'anchor (djot--decode-link (substring identifier 1))))
     ((eq kind 'inline) (cons 'url identifier))
     ((and (not kind)
           (or (string-prefix-p "[#" identifier)
               (string-prefix-p "[[^" identifier))
           (string-suffix-p "]" identifier)
           (> (length identifier) 2))
      (cons 'link (djot--normalize-ref (substring identifier 1 -1))))
     (t (cons 'link (djot--normalize-ref identifier))))))

(defun djot--xref-event-url (ev)
  "Return the effective link or image destination URL of opener event EV."
  (when (and (eq (car ev) 'start) (memq (cadr ev) '(link image)))
    (let* ((attrs (nth 2 ev))
           (props (nth 3 ev))
           (image (eq (cadr ev) 'image))
           (key (if image "src" "href")))
      (or (cdr (assoc key attrs))
          (plist-get props (if image :src :href))))))

(defun djot--xref-inline-name
    (type text beg end from to ctx &optional pairs doc-links)
  "Read an autolink or reference name from an inline observer callback.
TYPE spans BEG..END of TEXT with label FROM..TO.  CTX supplies the
visible text of a collapsed reference, or nil to skip reference keys.
Optional PAIRS supplies precomputed inline pairing data for TEXT.
Optional DOC-LINKS (or `snapshot') resolves explicit destination
overrides when a reference key has no definition.
Direct URLs and footnotes come from the reference observer."
  (when (memq type '(link image))
    (cond
     ((eq (aref text beg) ?<)
      (pcase-let ((`(,kind ,url ,_)
                   (djot--link-extract-suffix
                    type text beg end from to pairs)))
        (cons kind url)))
     ((and ctx (eq (aref text (1+ to)) ?\[))
      (pcase (djot--link-extract-suffix type text beg end from to)
        (`(reference ,target ,attrs)
         (let* ((label (or target (djot--heading-id-text
                                   (substring text from to) ctx)))
                (key (djot--normalize-ref label))
                (over (cdr (assoc (if (eq type 'image) "src" "href") attrs))))
           (if (and doc-links
                    (stringp over) (not (string-empty-p over))
                    (or (string-empty-p key)
                        (and (not (gethash key (djot--ctx-links ctx)))
                             (let ((table (if (eq doc-links 'snapshot)
                                              (djot--ctx-links
                                               (djot--defs-ctx
                                                (djot--defs-snapshot)))
                                            doc-links)))
                               (not (and table (gethash key table)))))))
               (cons 'inline (substring-no-properties over))
             (cons 'reference key)))))))))

(defun djot--xref-references (identifier)
  "Return sorted buffer positions referencing IDENTIFIER in the full buffer.
IDENTIFIER uses `[^name]' for footnotes, `#id' for document anchors, a
normalized label for reference links and images, or a direct URL."
  (when (and (stringp identifier) (not (string-empty-p identifier)))
    (pcase-let* ((`(,mode . ,want) (djot--xref-ref-mode identifier))
                 (kind (get-text-property 0 'djot--xref-kind identifier))
                 (ctx nil) (ref-hits nil) (url-hits nil) (pending nil)
                 (pair-text nil) (pair-brace nil) (pair-map nil)
                 (img-text nil) (img-beg -1) (img-end -1))
      (when (and (eq mode 'anchor) (null kind))
        (let ((raw (substring-no-properties identifier 1)))
          (when (and (not (equal raw want)) (djot--link-at-point raw))
            (setq want raw))))
      (cl-labels
          ((record (pos ev)
             (pcase mode
               ('footnote
                (when (and (eq (car ev) 'footnote-ref) (equal (cadr ev) want))
                  (push pos ref-hits)))
               ('anchor
                (when-let* ((_ (and (eq (car ev) 'start)
                                    (eq (cadr ev) 'link)))
                            (url (djot--xref-event-url ev))
                            (_ (djot--anchor-frag-matches-p url want)))
                  (push pos ref-hits)))
               (_
                (when (equal (djot--xref-event-url ev) identifier)
                  (push pos url-hits))))))
        (djot--scan-document
         :init-ctx (when (eq mode 'link) (lambda (c) (setq ctx c)))
         :on-inline
         (when (memq mode '(link url anchor))
           (lambda (type text smap beg end from to)
             (let ((in-img (and (eq text img-text)
                                (<= img-beg beg) (< beg img-end))))
               (when (and (not in-img) (eq type 'image) from to (< from to))
                 (setq img-text text img-beg from img-end to))
               (unless in-img
                 (let ((pairs
                        (when (and (eq type 'link) (< beg end)
                                   (eq (aref text beg) ?<)
                                   (< end (length text))
                                   (eq (aref text end) ?{))
                          (unless (eq text pair-text)
                            (setq pair-text text
                                  pair-brace (string-search "{" text)
                                  pair-map nil))
                          (if (eq pair-brace end)
                              'direct
                            (or pair-map
                                (setq pair-map
                                      (djot--inline-pairs
                                       text 0 (length text))))))))
                   (pcase (djot--xref-inline-name
                           type text beg end from to ctx pairs
                           (and ctx (djot--ctx-links ctx)))
                     (`(reference . ,key)
                      (when (and (eq mode 'link) (equal key want))
                        (push (1+ (djot--slice-map-pos smap beg)) ref-hits)))
                     (`(inline . ,url)
                      (if (eq mode 'anchor)
                          (when (djot--anchor-frag-matches-p url want)
                            (push (1+ (djot--slice-map-pos smap beg))
                                  ref-hits))
                        (when (equal url identifier)
                          (push (1+ (djot--slice-map-pos smap beg))
                                url-hits))))))))))
         :on-ref
         (lambda (text smap beg _end cell)
           (unless (and (eq text img-text)
                        (<= img-beg beg) (< beg img-end))
             (let ((pos (1+ (djot--slice-map-pos smap beg))))
               (if (car cell)
                   (record pos (car cell))
                 ;; A formatted implicit label fills its opener on exit.
                 (push (cons pos cell) pending)))))
         :unused-notes t)
        (dolist (item pending) (record (car item) (cadr item))))
      (let ((hits (cond
                   ((eq mode 'url) url-hits)
                   ((or (not (eq mode 'link))
                        (eq kind 'reference)
                        ref-hits
                        (gethash want (djot--ctx-links ctx)))
                    ref-hits)
                   (t url-hits))))
        (delete-consecutive-dups (sort hits #'<))))))

(defun djot--xref-backend ()
  "Return the Djot xref backend in `djot-mode' and derived modes."
  (and (derived-mode-p 'djot-mode) 'djot))

(defun djot--xref-summary (buffer pos)
  "Return a trimmed single-line summary at POS in BUFFER."
  (with-current-buffer buffer
    (save-excursion
      (save-restriction
        (widen)
        (goto-char pos)
        (string-trim
         (buffer-substring-no-properties
          (line-beginning-position) (line-end-position)))))))

(defun djot--xref-make-local (buffer pos)
  "Build an xref item pointing at POS in BUFFER."
  (xref-make (djot--xref-summary buffer pos)
             (xref-make-buffer-location buffer pos)))

(defun djot--xref-resolve-file (target)
  "Resolve local file TARGET (optionally `PATH#FRAGMENT') to an xref list."
  (when-let* ((parsed (djot--parse-local-target target)))
    (pcase-let ((`(,file ,_path ,fragment) parsed))
      (when (and (not (file-remote-p file))
                 (file-regular-p file)
                 (file-readable-p file))
        (if-let* ((buf (find-buffer-visiting file)))
            (let ((pos (if fragment
                           (with-current-buffer buf
                             (and (derived-mode-p 'djot-mode)
                                  (djot--link-at-point fragment)))
                         1)))
              (when pos (list (djot--xref-make-local buf pos))))
          (if (not fragment)
              (list (xref-make (file-name-nondirectory file)
                               (xref-make-file-location file 1 0)))
            (when (save-match-data
                    (let ((case-fold-search t))
                      (string-match-p "\\.dj\\(?:ot\\)?\\'" file)))
              (with-temp-buffer
                (insert-file-contents file)
                (when-let* ((pos (djot--link-at-point fragment)))
                  (goto-char pos)
                  (let* ((line (line-number-at-pos pos t))
                         (col (- pos (line-beginning-position)))
                         (summary (string-trim
                                   (buffer-substring-no-properties
                                    (line-beginning-position)
                                    (line-end-position)))))
                    (list (xref-make
                           (if (string-empty-p summary)
                               (file-name-nondirectory file)
                             summary)
                           (xref-make-file-location
                            file line col)))))))))))))

(defun djot--xref-identifier-from-node (node block)
  "Read the kind and identifier of NODE from its enclosing BLOCK.
Use the logical text and raw position map, including in a quoted
continuation or an escaped table cell."
  (let* ((base (plist-get block :beg))
         (end (plist-get block :end))
         (abs-pos (1- (plist-get node :beg)))
         (pos (- (plist-get node :beg) base))
         (type (plist-get node :type))
         local-locs ctx name)
    (cl-labels
        ((match-pos (smap beg target-pos)
           (= target-pos (djot--slice-map-pos smap beg)))
         (make-obs (target-pos with-defs)
           (djot--make-observer
            nil
            (lambda (kind text smap beg lend from to)
              (when (and (eq kind type) (match-pos smap beg target-pos))
                (setq name (djot--xref-inline-name
                            kind text beg lend from to ctx nil 'snapshot))))
            (when with-defs
              (lambda (table key source offset)
                (unless (eq table 'heading)
                  (unless local-locs
                    (setq local-locs (make-hash-table :test #'eq)))
                  (djot--navigation-record
                   local-locs table key source offset))))
            (lambda (_text smap beg _end cell)
              ;; An explicit or collapsed key takes priority over its URL.
              (when-let* (((not name))
                          ((match-pos smap beg target-pos))
                          (ev (car cell)))
                (setq name
                      (if (eq (car ev) 'footnote-ref)
                          (cons 'footnote (concat "[^" (cadr ev) "]"))
                        (cons 'inline (djot--xref-event-url ev)))))))))
      (let* ((obs (make-obs pos t))
             (parser (djot--edit-parser base end obs))
             (local-ctx (djot-parser--ctx parser))
             (notes (djot--ctx-footnotes local-ctx))
             (has-notes (> (hash-table-count notes) 0)))
        (if (and has-notes
                 (not (djot--prune-shadowed-local-notes
                       base end local-ctx local-locs)))
            (djot--scan-document
             :init-ctx (lambda (c) (setq ctx c))
             :on-inline
             (lambda (kind text smap beg lend from to)
               (when (and (eq kind type) (match-pos smap beg abs-pos))
                 (setq name (djot--xref-inline-name
                             kind text beg lend from to ctx
                             nil (djot--ctx-links ctx)))))
             :on-ref
             (lambda (_text smap beg _end cell)
               (when-let* (((not name))
                           ((match-pos smap beg abs-pos))
                           (ev (car cell)))
                 (setq name
                       (if (eq (car ev) 'footnote-ref)
                           (cons 'footnote (concat "[^" (cadr ev) "]"))
                         (cons 'inline (djot--xref-event-url ev))))))
             :stop-fn (lambda () name)
             :unused-notes (lambda () (null name)))
          (setq ctx local-ctx)
          (while (and (not name) (djot-parser-next parser)))
          (when (and (not name) has-notes (> (hash-table-count notes) 0))
            (djot--navigation-unused-notes parser (make-obs pos nil)))))
      name)))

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

(defun djot--attrs-span-raw-id (beg end &optional qdepth)
  "Return raw non-empty `id' parsed from attributes in BEG..END, or nil.
Pass optional QDEPTH through to `djot--strip-attr-quote-cont'."
  (when (< beg end)
    (let ((str (djot--strip-attr-quote-cont beg end qdepth))
          (pos 0)
          id)
      (while (and (< pos (length str))
                  (setq pos (string-search "{" str pos)))
        (if-let* ((group (djot--parse-consecutive-attrs
                          str pos (length str))))
            (progn
              (when-let* ((gid (cdr (assoc "id" (car group))))
                          ((not (string-empty-p gid))))
                (setq id gid))
              (setq pos (cdr group)))
          (setq pos (1+ pos))))
      id)))

(defun djot--attrs-span-id (beg end &optional qdepth expected-pos)
  "Extract explicit `#id' from attribute syntax within BEG..END, or nil.
Pass optional QDEPTH through to `djot--strip-attr-quote-cont'.
When EXPECTED-POS is an integer or predicate, verify that the document's
published owner of that `#id' matches EXPECTED-POS."
  (save-restriction
    (widen)
    (when-let* ((id (djot--attrs-span-raw-id beg end qdepth))
                (owner (djot--navigation-lookup
                        (djot--defs-locations (djot--defs-snapshot))
                        'heading id))
                ((or (null expected-pos)
                     (if (functionp expected-pos)
                         (funcall expected-pos owner)
                       (eql owner expected-pos)))))
      (propertize (concat "#" id) 'djot--xref-kind 'anchor))))

(defun djot--paragraph-attr-id (item root-beg body-beg heads)
  "Return published block `#id' for paragraph ITEM at BODY-BEG in HEADS, or nil.
ROOT-BEG bounds preceding block-attribute lines in enclosing containers."
  (let ((abeg (plist-get item :beg)))
    (when (= abeg body-beg)
      (save-restriction
        (widen)
        (save-excursion
          (goto-char body-beg)
          (forward-line 0)
          (let ((searching t))
            (while (and searching (> (point) root-beg))
              (let ((prev-end (point)))
                (forward-line -1)
                (if (< (point) root-beg)
                    (setq searching nil)
                  (let ((p prev-end))
                    (while (and (> p (point))
                                (memq (char-before p) '(?\s ?\t ?\r ?\n)))
                      (setq p (1- p)))
                    (if (and (> p (point)) (eq (char-before p) ?\}))
                        (let* ((_ (goto-char (1- p)))
                               (node (car (last (djot-source-path-at-point))))
                               (nbeg (plist-get node :beg)))
                          (if (and (memq (plist-get node :type)
                                         '(attributes comment))
                                   nbeg (>= nbeg root-beg))
                              (progn
                                (setq abeg nbeg)
                                (goto-char abeg)
                                (forward-line 0))
                            (setq searching nil)))
                      (setq searching nil))))))))))
    (when (< abeg body-beg)
      (when-let* ((aid (djot--attrs-span-id
                        abeg body-beg (djot--quote-depth-before body-beg)
                        body-beg))
                  (_ (and heads
                          (eql (gethash (substring aid 1) heads) body-beg))))
        aid))))

(defun djot--next-decorated-block-beg (aend parent-end qdepth)
  "Return body start of the block following attribute AEND before PARENT-END.
Skip QDEPTH continuation `>' prefixes and stacked block attribute lines."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char aend)
      (forward-line 1)
      (let (found done)
        (while (and (not done) (< (point) parent-end))
          (let ((eol (min parent-end (line-end-position))))
            (when (> qdepth 0)
              (goto-char (or (djot--skip-quote-prefix (point) eol qdepth)
                             eol)))
            (skip-chars-forward " \t" eol)
            (when (and (< (point) eol)
                       (eq (char-after) ?\r)
                       (eq (char-after (1+ (point))) ?\n))
              (forward-char 1))
            (if (= (point) eol)
                (setq done t)
              (let* ((path (djot-source-path-at-point))
                     (sub (car (last path))))
                (if (and (memq (plist-get sub :type) '(attributes comment))
                         (<= (point) (plist-get sub :beg))
                         (< (plist-get sub :end) parent-end)
                         (djot--block-attr-cont-p
                          (plist-get sub :beg) (plist-get sub :end)
                          path (or (car (last (butlast path))) sub))
                         (save-excursion
                           (goto-char (plist-get sub :end))
                           (let ((seol (min parent-end (line-end-position))))
                             (skip-chars-forward " \t" seol)
                             (when (and (< (point) seol)
                                        (eq (char-after) ?\r)
                                        (eq (char-after (1+ (point))) ?\n))
                               (forward-char 1))
                             (= (point) seol))))
                    (progn
                      (goto-char (plist-get sub :end))
                      (forward-line 1))
                  (setq found (point) done t))))))
        found))))

(defun djot--inline-attr-owner-p (abeg body-beg owner)
  "Return non-nil if trailing attribute at ABEG after BODY-BEG owns OWNER."
  (and (integerp owner) (>= owner body-beg) (< owner abeg)
       (let ((prev (and (> abeg body-beg)
                        (save-excursion
                          (goto-char (1- abeg))
                          (car (last (djot-source-path-at-point)))))))
         (if (and prev
                  (eql (plist-get prev :end) abeg)
                  (memq (plist-get prev :type)
                        '(link image footnote-ref span strong emphasis mark
                          insert delete superscript subscript code
                          inline-math display-math symbol)))
             (eql owner (plist-get prev :beg))
           (let ((w abeg)
                 (stop nil))
             (while (and (not stop) (> w body-beg))
               (let ((ch (char-before w)))
                 (cond
                  ((aref djot--word-space-table ch) (setq stop t))
                  ((and (eq ch ?\})
                        (let ((n (save-excursion
                                   (goto-char (1- w))
                                   (car (last (djot-source-path-at-point))))))
                          (memq (plist-get n :type) '(attributes comment))))
                   (setq stop t))
                  (t (setq w (1- w))))))
             (<= w owner (1- abeg)))))))

(defun djot--word-trailing-anchor-at-point (tail pos)
  "Return published `#id' if POS in TAIL is on a word with trailing attr."
  (when (memq (plist-get tail :type)
              '(paragraph heading caption term table-cell))
    (save-restriction
      (widen)
      (save-excursion
        (let ((limit (min (plist-get tail :end)
                          (progn (goto-char pos) (line-end-position)))))
          (when (and (< pos limit)
                     (not (aref djot--word-space-table (char-after pos))))
            (let ((w pos))
              (while (and (< w limit)
                          (not (aref djot--word-space-table (char-after w)))
                          (not (eq (char-after w) ?\{)))
                (setq w (1+ w)))
              (when (and (< w limit) (eq (char-after w) ?\{))
                (goto-char w)
                (let ((sub (car (last (djot-source-path-at-point)))))
                  (when (and (eq (plist-get sub :type) 'attributes)
                             (eql (plist-get sub :beg) w))
                    (let ((p-body (djot--block-body-beg tail)))
                      (djot--attrs-span-id
                       w (plist-get sub :end) nil
                       (lambda (owner)
                         (and (<= owner pos)
                              (djot--inline-attr-owner-p
                               w p-body owner)))))))))))))))

(defun djot--explicit-anchor-at-point (path pos)
  "Return `#id' when PATH at POS denotes a published explicit anchor, or nil."
  (let ((root-beg (or (plist-get (car path) :beg) (point-min)))
        (rev (reverse path))
        found)
    (while (and rev (not found))
      (let* ((item (pop rev))
             (parent (car rev))
             (type (plist-get item :type)))
        (cond
         ((eq type 'attributes)
          (when parent
            (let* ((abeg (plist-get item :beg))
                   (aend (plist-get item :end))
                   (p-type (plist-get parent :type))
                   (p-body (djot--block-body-beg parent))
                   (expected
                    (cond
                     ((< abeg p-body) p-body)
                     ((memq p-type '(table list-item blockquote div
                                     footnote-definition))
                      (djot--next-decorated-block-beg
                       aend (plist-get parent :end)
                       (djot--quote-depth-before abeg)))
                     ((memq p-type '(paragraph heading caption term
                                     table-cell))
                      (lambda (owner)
                        (djot--inline-attr-owner-p abeg p-body owner)))
                     (t p-body))))
              (when expected
                (setq found (djot--attrs-span-id abeg aend nil expected))))))
         ((memq type '(span strong emphasis mark insert delete
                       superscript subscript code inline-math
                       display-math))
          (when-let* ((close (plist-get item :close)))
            (setq found (djot--attrs-span-id
                         (car close) (cdr close) nil (plist-get item :beg)))))
         ((memq type '(div blockquote list code-block table caption
                       thematic-break paragraph))
          (let* ((body-beg (djot--block-body-beg item))
                 (bounds (save-restriction
                           (widen)
                           (save-excursion
                             (goto-char pos)
                             (cons (line-beginning-position)
                                   (line-end-position)))))
                 (bol (car bounds))
                 (eol (cdr bounds)))
            (when (or (memq type '(thematic-break caption))
                      (<= bol body-beg eol))
              (let ((heads (gethash 'heading
                                    (djot--defs-locations
                                     (djot--defs-snapshot)))))
                (if (eq type 'paragraph)
                    (setq found
                          (djot--paragraph-attr-id
                           item root-beg body-beg heads))
                  (when heads
                    (maphash (lambda (k p)
                               (when (and (not found)
                                          (not (string-empty-p k))
                                          (eql p body-beg))
                                 (setq found (propertize
                                              (concat "#" k)
                                              'djot--xref-kind 'anchor))))
                             heads))))))))))
    (or found (djot--word-trailing-anchor-at-point (car (last path)) pos))))

(cl-defmethod xref-backend-identifier-at-point ((_backend (eql djot)))
  "Return the Djot link, footnote or definition identifier at point, or nil."
  (let ((probe (djot--point-probe)))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (goto-char probe)
          (when (and (eobp) (not (bolp))) (backward-char))
          (let ((pos (point))
                (path (djot-source-path-at-point))
                node def-node)
            (dolist (item path)
              (pcase (plist-get item :type)
                ((or 'link 'image 'footnote-ref) (setq node item))
                ((or 'link-definition 'heading) (setq def-node item))))
            (cond
             (node
              (when-let* ((name (djot--xref-identifier-from-node
                                 node (car path)))
                          (id (cdr name))
                          (_ (not (string-empty-p id))))
                (propertize id 'djot--xref-kind (car name)
                            'djot--xref (list (current-buffer) pos
                                              (buffer-chars-modified-tick)))))
             (t
              (let ((tail (car (last path))))
                (when (and (null def-node)
                           (eq (plist-get tail :type) 'footnote-definition))
                  (let* ((body (djot--block-body-beg tail))
                         (on-head
                          (or (< pos body)
                              (save-excursion
                                (goto-char body)
                                (let* ((eol (line-end-position))
                                       (m (djot--footnote-def-match
                                           (buffer-substring-no-properties
                                            body eol))))
                                  (and m (< pos (+ body (cdr m)))))))))
                    (when on-head (setq def-node tail)))))
              (or (and def-node (djot--definition-at-point def-node))
                  (and path (djot--explicit-anchor-at-point path pos)))))))))))

(cl-defmethod xref-backend-identifier-completion-table ((_backend (eql djot)))
  "Return all resolvable link, footnote and heading definitions in this buffer."
  (let ((defs (djot--xref-definitions-table
               nil (and (djot--buffer-has-footnote-ref-p) t)))
        keys)
    (maphash (lambda (k _v) (push k keys)) defs)
    (sort keys #'string<)))

(defun djot--xref-lookup-name (identifier)
  "Resolve IDENTIFIER by kind when no source position is needed or usable."
  (pcase-let* ((`(,mode . ,want) (djot--xref-ref-mode identifier))
               (kind (get-text-property 0 'djot--xref-kind identifier))
               (pos (pcase mode
                      ('anchor
                       (if kind
                           (djot--link-at-point want)
                         (let ((raw (substring-no-properties identifier 1)))
                           (or (djot--link-at-point raw)
                               (and (not (equal raw want))
                                    (djot--link-at-point want))))))
                      ('footnote
                       (gethash (concat "[^" want "]")
                                (djot--xref-definitions-table)))
                      ('link
                       (gethash want (djot--xref-definitions-table t))))))
    (cond
     (pos (list (djot--xref-make-local (current-buffer) pos)))
     ;; Only a direct URL or an untyped name may denote a file.
     ((or (eq mode 'url) (and (eq mode 'link) (not kind)))
      (djot--xref-resolve-file (substring-no-properties identifier))))))

(cl-defmethod xref-backend-definitions ((_backend (eql djot)) identifier)
  "Find the Djot definition or anchor corresponding to IDENTIFIER."
  (let ((ctx (get-text-property 0 'djot--xref identifier))
        (kind (get-text-property 0 'djot--xref-kind identifier)))
    ;; An inline identifier already includes any href or src override.
    (if (and ctx (not (eq kind 'inline))
             (eq (car ctx) (current-buffer))
             (eq (nth 2 ctx) (buffer-chars-modified-tick)))
        (let ((target (save-excursion
                        (save-restriction
                          (widen)
                          (goto-char (cadr ctx))
                          (djot--link-at-point)))))
          (cond
           ((integerp target)
            (list (djot--xref-make-local (current-buffer) target)))
           ((stringp target)
            (djot--xref-resolve-file target))
           (t nil)))
      (djot--xref-lookup-name identifier))))

(cl-defmethod xref-backend-references ((_backend (eql djot)) identifier)
  "Find all references to IDENTIFIER in the current Djot buffer."
  (let ((buf (current-buffer)))
    (mapcar (lambda (pos) (djot--xref-make-local buf pos))
            (djot--xref-references identifier))))

;;;; Eldoc and CAPF completion

(defun djot--eldoc-node-info (ctx locations type text beg end from to)
  "Describe TYPE link or footnote in TEXT[BEG..END) (label FROM..TO) for Eldoc.
Resolve definitions against CTX and recorded LOCATIONS."
  (if (eq type 'footnote-ref)
      (let ((key (djot--normalize-ref (substring text from to))))
        (list :kind 'footnote :key key
              :pos (djot--navigation-lookup
                    locations (djot--ctx-footnotes ctx) key)))
    (pcase (djot--link-extract-suffix type text beg end from to)
      (`(inline ,target ,_)
       (cond
        ((or (null target) (string-empty-p target)) nil)
        ((and (not (eq type 'image))
              (string-prefix-p "#" target)
              (> (length target) 1))
         (let* ((raw (substring target 1))
                (exact (djot--navigation-lookup locations 'heading raw))
                (dec (djot--decode-link raw))
                (pos (or exact
                         (unless (equal dec raw)
                           (djot--navigation-lookup
                            locations 'heading dec))))
                (frag (cond
                       (exact raw)
                       ((djot--raw-or-control-p dec) raw)
                       (t dec))))
           (list :kind 'anchor :frag frag :raw raw :pos pos)))
        (t (list :kind (if (eq type 'image) 'image 'link)
                 :url (substring-no-properties target)))))
      (`(reference ,target ,attrs)
       (let* ((image (eq type 'image))
              (attr-key (if image "src" "href"))
              (label (or target (djot--heading-id-text
                                 (substring text from to) ctx)))
              (key (djot--normalize-ref label))
              (links (djot--ctx-links ctx))
              (entry (and (not (string-empty-p key)) (gethash key links)))
              (over (cdr (assoc attr-key attrs)))
              (url (if entry
                       (or over (cdr (assoc attr-key (cdr entry))) (car entry))
                     (and (stringp over) (not (string-empty-p over)) over)))
              (pos (and entry (djot--navigation-lookup locations links key)))
              (apos (and (not image) (stringp url)
                         (string-prefix-p "#" url) (> (length url) 1)
                         (djot--anchor-lookup locations (substring url 1)))))
         (unless (string-empty-p key)
           (list :kind 'ref :image image :key key
                 :url (and (stringp url) (substring-no-properties url))
                 :pos pos :anchor-pos apos)))))))

(defun djot--eldoc-unresolved-fn-p (info)
  "Return non-nil if Eldoc INFO is an unresolved `#fn<N>' or `#fnref<N>'."
  (and info
       (or (and (eq (plist-get info :kind) 'anchor)
                (null (plist-get info :pos))
                (djot--fn-anchor-name-p (plist-get info :frag)))
           (and (eq (plist-get info :kind) 'ref)
                (not (plist-get info :image))
                (null (plist-get info :anchor-pos))
                (djot--raw-fn-anchor-p (plist-get info :url))))))

(defun djot--eldoc-scan-full (pos &optional force-anchors)
  "Resolve full-buffer Eldoc metadata for 0-based buffer offset POS.
When FORCE-ANCHORS is non-nil, record footnote anchors on demand."
  (let* ((locations (make-hash-table :test #'eq))
         ctx info
         (on-inline
          (lambda (type text smap beg end from to)
            (when (and (memq type '(link image footnote-ref))
                       (djot--inline-span-contains-p
                        smap text beg (djot--inline-hit-end type text beg end)
                        pos))
              (setq info (djot--eldoc-node-info
                          ctx locations type text beg end from to))))))
    (djot--scan-document
     :init-ctx (lambda (c) (setq ctx c))
     :anchors locations
     :force-anchors force-anchors
     :on-def (lambda (table key source offset)
               (djot--navigation-record locations table key source offset))
     :on-inline on-inline
     :unused-notes (lambda () (null info))
     :unused-observer (djot--make-observer nil on-inline nil nil))
    ;; Resolve heading anchors even when the link precedes it.
    (when (and info (eq (plist-get info :kind) 'anchor)
               (null (plist-get info :pos)))
      (let* ((raw (plist-get info :raw))
             (exact (djot--navigation-lookup locations 'heading raw)))
        (if exact
            (progn
              (plist-put info :frag raw)
              (plist-put info :pos exact))
          (plist-put info :pos (djot--anchor-lookup locations raw)))))
    (when (and info (eq (plist-get info :kind) 'ref)
               (not (plist-get info :image))
               (null (plist-get info :anchor-pos))
               (stringp (plist-get info :url))
               (string-prefix-p "#" (plist-get info :url))
               (> (length (plist-get info :url)) 1))
      (plist-put info :anchor-pos
                 (djot--anchor-lookup
                  locations (substring (plist-get info :url) 1))))
    (if (and (not force-anchors) (djot--eldoc-unresolved-fn-p info))
        (djot--eldoc-scan-full pos t)
      info)))

(defun djot--eldoc-at-point ()
  "Return a plist describing the Djot link, image or footnote at point, or nil."
  (let ((probe (djot--point-probe)))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (goto-char probe)
          (when (and (eobp) (not (bolp))) (backward-char))
          (let* ((case-fold-search nil)
                 (path (djot-source-path-at-point))
                 (tail (car (last path)))
                 in-note node)
            (dolist (item path)
              (let ((itype (plist-get item :type)))
                (when (eq itype 'footnote-definition)
                  (setq in-note t))
                (when (memq itype '(link image footnote-ref))
                  (setq node item))))
            (when (and (null node)
                       (eq (plist-get tail :type) 'attributes))
              (let ((abeg (plist-get tail :beg)))
                (when (and (> abeg (point-min)) (eq (char-before abeg) ?>))
                  (setq node tail))))
            (when node
              (let ((pos (1- (point))))
                (if (not djot-incremental-mode)
                    (djot--eldoc-scan-full pos)
                  (pcase (djot--block-inline-at-pos
                          pos (if in-note 'inside 'outside))
                    ('none nil)
                    ('fallback (djot--eldoc-scan-full pos))
                    (`(,type ,text ,b ,e ,from ,to)
                     (let ((local (djot--link-local-target
                                   type text b e from to)))
                       (cond
                        ((eq local 'none) nil)
                        ((stringp local)
                         (list :kind (if (eq type 'image) 'image 'link)
                               :url local))
                        (t
                         (let* ((snap (djot--defs-snapshot))
                                (info (djot--eldoc-node-info
                                       (djot--defs-ctx snap)
                                       (djot--defs-locations snap)
                                       type text b e from to)))
                           (if (and (not (djot--defs-with-anchors snap))
                                    (djot--eldoc-unresolved-fn-p info))
                               (let ((full (djot--defs-snapshot t)))
                                 (djot--eldoc-node-info
                                  (djot--defs-ctx full)
                                  (djot--defs-locations full)
                                  type text b e from to))
                             info))))))))))))))))

(defun djot--eldoc-trim (text)
  "Collapse whitespace in TEXT and truncate it for a single-line Eldoc hint."
  (let ((clean (string-trim
                (replace-regexp-in-string
                 "[\x00-\x20\x7f]+" " "
                 (substring-no-properties text)))))
    (if (> (length clean) 120)
        (concat (substring clean 0 117) "...")
      clean)))

(defun djot--eldoc-summary (pos &optional footnote)
  "Return a single-line Eldoc summary for target POS.
When FOOTNOTE is non-nil, strip the leading marker and fall back to the
first continuation line when the marker line has no body text."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (goto-char pos)
        (let* ((start (if footnote pos (line-beginning-position)))
               (eol (line-end-position))
               (cend (if (and (> eol start) (eq (char-before eol) ?\r))
                         (1- eol)
                       eol))
               (line (buffer-substring-no-properties start cend)))
          (when footnote
            (when-let* ((m (djot--footnote-def-match line)))
              (setq line (substring line (cdr m))))
            (when (string-empty-p (string-trim line))
              (pcase-let* ((`(,qdepth . ,after-q) (djot--quote-prefix-info pos))
                           (need (1+ (- pos after-q)))
                           (fn-node (cl-find-if
                                     (lambda (n)
                                       (eq (plist-get n :type)
                                           'footnote-definition))
                                     (djot-source-path-at-point)
                                     :from-end t))
                           (fn-end (or (and fn-node (plist-get fn-node :end))
                                       (point-max)))
                           (done nil))
                (forward-line 1)
                (while (and (not done) (< (point) fn-end))
                  (let* ((lbol (line-beginning-position))
                         (leol (min fn-end (line-end-position)))
                         (lcend (if (and (> leol lbol)
                                         (eq (char-before leol) ?\r))
                                    (1- leol)
                                  leol))
                         (cstart (if (zerop qdepth)
                                     lbol
                                   (djot--skip-quote-prefix
                                    lbol lcend qdepth))))
                    (if (not cstart)
                        (setq done t)
                      (goto-char cstart)
                      (skip-chars-forward " \t" lcend)
                      (cond
                       ((= (point) lcend) (forward-line 1))
                       ((>= (- (point) cstart) need)
                        (setq line (buffer-substring-no-properties
                                    (point) lcend)
                              done t))
                       (t (setq done t)))))))))
          (djot--eldoc-trim line))))))

(defun djot--eldoc-function (&optional callback &rest _ignored)
  "Report an Eldoc summary for the Djot link, image or footnote at point.
Pass the formatted hint to CALLBACK when given; otherwise return it."
  (when-let* ((info (djot--eldoc-at-point))
              (hint
               (pcase (plist-get info :kind)
                 ('link
                  (format "Link: %s" (djot--eldoc-trim (plist-get info :url))))
                 ('image
                  (format "Image: %s" (djot--eldoc-trim (plist-get info :url))))
                 ('anchor
                  (let ((frag (djot--eldoc-trim (plist-get info :frag)))
                        (pos (plist-get info :pos)))
                    (if pos
                        (format "#%s -> %s" frag (djot--eldoc-summary pos))
                      (format "Unknown anchor: #%s" frag))))
                 ('footnote
                  (let ((key (djot--eldoc-trim (plist-get info :key)))
                        (pos (plist-get info :pos)))
                    (if pos
                        (let ((body (djot--eldoc-summary pos t)))
                          (if (string-empty-p body)
                              (format "[^%s]" key)
                            (format "[^%s]: %s" key body)))
                      (format "Undefined footnote: [^%s]" key))))
                 ('ref
                  (let ((key (djot--eldoc-trim (plist-get info :key)))
                        (url (plist-get info :url))
                        (apos (plist-get info :anchor-pos)))
                    (cond
                     ((null url)
                      (format "Undefined %s reference: [%s]"
                              (if (plist-get info :image) "image" "link") key))
                     (apos
                      (format "[%s] -> %s (%s)"
                              key (djot--eldoc-trim url)
                              (djot--eldoc-summary apos)))
                     (t
                      (format "[%s] -> %s"
                              key (djot--eldoc-trim url)))))))))
    (if callback (funcall callback hint) hint)))

(defun djot--escaped-at-p (str idx)
  "Return non-nil if character at IDX in STR is escaped by backslashes."
  (let ((i (1- idx)) (count 0))
    (while (and (>= i 0) (eq (aref str i) ?\\))
      (setq i (1- i) count (1+ count)))
    (cl-oddp count)))

(defun djot--capf-annotation (text)
  "Format TEXT as a compact completion annotation."
  (let ((clean (djot--eldoc-trim text)))
    (unless (string-empty-p clean)
      (concat "  "
              (if (> (length clean) 48)
                  (concat (substring clean 0 45) "...")
                clean)))))

(defun djot--capf-code-language (open-beg pos)
  "Return a CAPF table for a fenced code language between OPEN-BEG and POS."
  (unless (eq (char-after pos) (char-after open-beg))
    (let ((tail (buffer-substring-no-properties open-beg pos))
          (re (concat "\\`\\(?:`\\{3,\\}\\|~\\{3,\\}\\)"
                      "[ \t]*\\([A-Za-z0-9_+.#-]*\\)\\'")))
      (when (string-match re tail)
        (when-let* ((start (+ open-beg (match-beginning 1)))
                    (langs (djot--code-block-language-names)))
          (list start pos langs
                :exclusive 'no
                :annotation-function
                (lambda (lang)
                  (when-let* ((mode (djot--code-block-mode lang)))
                    (format " (%s)" mode)))))))))

(defun djot--capf-definitions (kind start end)
  "Return a CAPF table for KIND (`ref', `footnote' or `anchor') at START..END."
  (let ((table (pcase kind
                 ('ref (djot--xref-definitions-table t))
                 ('footnote
                  (let ((snap (djot--defs-snapshot)))
                    (gethash (djot--ctx-footnotes (djot--defs-ctx snap))
                             (djot--defs-locations snap))))
                 ('anchor
                  (gethash 'heading
                           (djot--defs-locations
                            (djot--defs-snapshot-with-anchors))))))
        (positions (make-hash-table :test #'equal))
        cands)
    (when table
      (maphash
       (lambda (key pos)
         (when (and (integerp pos) (not (string-empty-p key)))
           (push key cands)
           (puthash key pos positions)))
       table))
    (when cands
      (let ((buf (current-buffer)))
        (list start end (sort cands #'string<)
              :exclusive 'no
              :annotation-function
              (lambda (cand)
                (when-let* (((buffer-live-p buf))
                            (pos (gethash cand positions)))
                  (with-current-buffer buf
                    (save-restriction
                      (widen)
                      (when (<= (point-min) pos (point-max))
                        (djot--capf-annotation
                         (djot--eldoc-summary
                          pos (eq kind 'footnote)))))))))))))

(defun djot--capf-in-fn-marker-p (fn-def pos)
  "Return non-nil if POS lies inside FN-DEF's opening `[^...]:' marker."
  (when fn-def
    (let ((fbeg (plist-get fn-def :beg)))
      (when (<= fbeg pos)
        (let ((body (djot--block-body-beg fn-def)))
          (or (< pos body)
              (save-excursion
                (goto-char body)
                (let* ((eol (line-end-position))
                       (m (djot--footnote-def-match
                           (buffer-substring-no-properties body eol))))
                  (and m (<= pos (+ body (cdr m))))))))))))

(defun djot--capf-scan-context (limit pos &optional rbracket-pos)
  "Scan LIMIT..POS and return `(IN-URL-P . MATCHED-OPEN)'.
Track inline link destinations `](...)', balanced brackets and code spans.
When RBRACKET-POS is given, MATCHED-OPEN is `(OPEN-POS . IMAGE-P)' for
the unescaped `[' matching RBRACKET-POS."
  (let* ((str (buffer-substring-no-properties limit pos))
         (len (length str))
         (target (and rbracket-pos (- rbracket-pos limit)))
         (i 0)
         (url-depth 0)
         stack closed-at matched)
    (while (< i len)
      (let ((c (aref str i)))
        (pcase c
          (?\\ (setq i (+ i 2)))
          (?`
           (let* ((w (- (djot--run-end str i len ?`) i))
                  (close (djot--find-matching-backticks str (+ i w) w len)))
             (setq i (if close (+ close w) (+ i w)))))
          (?\(
           (when (> url-depth 0) (setq url-depth (1+ url-depth)))
           (setq i (1+ i)))
          (?\)
           (when (> url-depth 0) (setq url-depth (1- url-depth)))
           (setq i (1+ i)))
          (?<
           (let ((mend (and (= url-depth 0)
                            (save-match-data
                              (when (djot--match-autolink str i len)
                                (match-end 0))))))
             (setq i (or mend (1+ i)))))
          (?\[
           (when (= url-depth 0)
             (push (cons (+ limit i)
                         (and (> i 0)
                              (eq (aref str (1- i)) ?!)
                              (not (djot--escaped-at-p str (1- i)))))
                   stack))
           (setq i (1+ i)))
          (?\]
           (if (or (> url-depth 0) (null stack))
               (setq i (1+ i))
             (let* ((open (pop stack))
                    (valid (not (eql closed-at (1- (- (car open) limit))))))
               (when (and valid (eql i target))
                 (setq matched open))
               (setq closed-at i)
               (if (and (not (eql i target))
                        (< (1+ i) len)
                        (eq (aref str (1+ i)) ?\())
                   (progn
                     (when valid (setq url-depth 1))
                     (setq i (+ i 2)))
                 (setq i (1+ i))))))
          (_ (setq i (1+ i))))))
    (cons (> url-depth 0) matched)))

(defun djot--completion-at-point ()
  "Complete Djot references, footnotes, document anchors and code languages."
  (let* ((case-fold-search nil)
         (pos (point))
         (lbeg (line-beginning-position)))
    (when (> pos lbeg)
      (save-match-data
        (save-restriction
          (widen)
          (let* ((probe (1- pos))
                 (path (save-excursion
                         (goto-char probe)
                         (djot-source-path-at-point)))
                 cb raw blocked fn-def leaf)
            (dolist (item path)
              (let ((type (plist-get item :type)))
                (cond
                 ((eq type 'code-block) (setq cb item))
                 ((eq type 'raw-block) (setq raw item))
                 ((eq type 'footnote-definition) (setq fn-def item))
                 ((memq type '(paragraph heading caption term table-cell))
                  (setq leaf item))
                 ((or (memq type '(code raw-inline inline-math display-math
                                   comment attributes link-definition))
                      (and (eq type 'link)
                           (when-let* ((open (plist-get item :open)))
                             (eq (char-after (car open)) ?<))))
                  (setq blocked t)))))
            (cond
             (raw nil)
             (cb
              (let ((open (plist-get cb :open)))
                (when (and open (<= lbeg (cdr open)) (<= (car open) pos)
                           (<= (point-min) (car open)))
                  (djot--capf-code-language (car open) pos))))
             (blocked nil)
             (t
              (let ((line (buffer-substring-no-properties lbeg pos))
                    (limit (or (and leaf (plist-get leaf :beg)) lbeg)))
                (cond
                 ((and (string-match "\\]\\[\\([^]\r\n]*\\)\\'" line)
                       (not (djot--escaped-at-p line (match-beginning 0)))
                       (let* ((rbeg (+ lbeg (match-beginning 0)))
                              (ctx (djot--capf-scan-context
                                    limit (1+ rbeg) rbeg)))
                         (and (not (car ctx)) (cdr ctx))))
                  (djot--capf-definitions
                   'ref (+ lbeg (match-beginning 1)) pos))
                 ((and (string-match "\\[\\^\\([^]\r\n]*\\)\\'" line)
                       (not (djot--escaped-at-p line (match-beginning 0)))
                       (not (djot--capf-in-fn-marker-p fn-def pos))
                       (not (car (djot--capf-scan-context
                                  limit (+ lbeg (match-beginning 0))))))
                  (djot--capf-definitions
                   'footnote (+ lbeg (match-beginning 1)) pos))
                 ((and (string-match "\\](#\\([^)\r\n]*\\)\\'" line)
                       (not (djot--escaped-at-p line (match-beginning 0)))
                       (let* ((rbeg (+ lbeg (match-beginning 0)))
                              (ctx (djot--capf-scan-context
                                    limit (1+ rbeg) rbeg))
                              (open (cdr ctx)))
                         (and (not (car ctx)) open (not (cdr open)))))
                  (djot--capf-definitions
                   'anchor (+ lbeg (match-beginning 1)) pos))))))))))))

;;;; Reference integrity lint

(defun djot--lint-add-ids (event ids)
  "Collect Djot anchors from published EVENT into IDS, including footnotes."
  (let* ((attrs
          (pcase (car event)
            ('start
             (when (eq (cadr event) 'footnote-item)
               (let ((number (plist-get (nth 3 event) :num)))
                 (puthash (format "fn%d" number) t ids)
                 (puthash (format "fnref%d" number) t ids)))
             (nth 2 event))
            ('thematic-break (cadr event))
            ('footnote-ref (nth 2 event))))
         (id (cdr (assoc "id" attrs))))
    (when id (puthash id t ids))))

(defun djot--lint-problem (event notes ids)
  "Return a diagnostic for EVENT against NOTES and IDS, or nil if resolved."
  (if (eq (car event) 'footnote-ref)
      (unless (gethash (cadr event) notes) "Undefined footnote")
    (let* ((image (eq (cadr event) 'image))
           (attrs (nth 2 event))
           (props (nth 3 event))
           (target (plist-get props (if image :src :href)))
           (url (and (not image)
                     (or (cdr (assoc "href" attrs))
                         target))))
      ;; An empty destination is a valid string.  Only nil means that
      ;; the reader failed to resolve a reference definition; keep flagging
      ;; undefined reference keys even when an explicit override is present.
      (cond
       ((not target) (if image "Undefined image reference"
                       "Undefined link reference"))
       ((and url (> (length url) 1) (eq (aref url 0) ?#)
             (let ((raw (substring url 1)))
               (not (or (gethash raw ids)
                        (gethash (djot--decode-link raw) ids)))))
        (format "Unknown document anchor %s"
                (string-truncate-left (substring-no-properties url) 60)))))))

(defun djot--lint-autolink-ref (type text smap beg end &optional pairs)
  "Return reference record for autolink TYPE in TEXT[BEG..END) via SMAP.
Optional PAIRS supplies precomputed inline pairing data for TEXT."
  (when (and (eq type 'link) (< beg end) (eq (aref text beg) ?<))
    (when-let* ((group (djot--autolink-trailing-attrs text end pairs))
                (url (cdr (assoc "href" (car group))))
                (a (djot--slice-map-pos smap beg))
                (b (djot--slice-map-end smap text (cdr group))))
      (list (1+ a) (1+ b)
            (list (list 'start 'link (car group) (list :href url)))))))

(defun djot--lint-collect ()
  "Read the widened buffer once and return (BEG END MESSAGE) in source order."
  (let* ((publishing t)
         (images 0)
         (ids (make-hash-table :test #'equal))
         refs problems table-beg table-end attr-beg attr-end
         para-head para-tail tight-stack pair-text pair-brace pair-map
         (img-text nil) (img-beg -1) (img-end -1)
         (ctx (djot--scan-document
               :on-block
               (lambda (type beg end _body _close)
                 (cond
                  ((eq type 'attributes)
                   (when publishing
                     (unless attr-beg (setq attr-beg beg))
                     (setq attr-end end)))
                  ((eq type 'comment)
                   nil)
                  (t
                   (when (and publishing (eq type 'paragraph))
                     (let ((cell (list (and attr-beg
                                            (cons (1+ attr-beg)
                                                  (1+ attr-end))))))
                       (if para-tail
                           (setcdr para-tail cell)
                         (setq para-head cell))
                       (setq para-tail cell)))
                   (setq attr-beg nil attr-end nil)
                   (cond
                    ((eq type 'table)
                     (setq table-beg beg table-end end))
                    ((and (eq type 'caption)
                          (not (and table-end
                                    (>= beg table-beg)
                                    (<= end table-end))))
                     (push (list (1+ beg) (1+ end)
                                 "Orphan caption (ignored without a table)")
                           problems))))))
               :on-inline
               (lambda (type text smap beg end from to)
                 (let ((in-img (and (eq text img-text)
                                    (<= img-beg beg) (< beg img-end))))
                   (when (and (not in-img) (eq type 'image)
                              from to (< from to))
                     (setq img-text text img-beg from img-end to))
                   (unless in-img
                     (let ((pairs
                            (when (and (eq type 'link) (< beg end)
                                       (eq (aref text beg) ?<)
                                       (< end (length text))
                                       (eq (aref text end) ?{))
                              (unless (eq text pair-text)
                                (setq pair-text text
                                      pair-brace (string-search "{" text)
                                      pair-map nil))
                              (if (eq pair-brace end)
                                  'direct
                                (or pair-map
                                    (setq pair-map
                                          (djot--inline-pairs
                                           text 0 (length text))))))))
                       (when-let* ((ref (djot--lint-autolink-ref
                                         type text smap beg end pairs)))
                         (push ref refs))))))
               :on-ref (lambda (text smap beg end cell)
                         (unless (and (eq text img-text)
                                      (<= img-beg beg) (< beg img-end))
                           (when-let* ((a (and (< beg end)
                                               (djot--slice-map-pos smap beg)))
                                       (b (djot--slice-map-end smap text end)))
                             (push (list (1+ a) (1+ b) cell) refs))))
               :on-event
               (lambda (event _ctx)
                 (let* ((tight (car tight-stack))
                        (para-p (and (eq (car event) 'start)
                                     (eq (cadr event) 'paragraph)))
                        (span (when para-p
                                (prog1 (car para-head)
                                  (unless (setq para-head (cdr para-head))
                                    (setq para-tail nil))))))
                   (cond
                    ((and para-p tight)
                     (when (and span (nth 2 event))
                       (push (list (car span) (cdr span)
                                   "Paragraph attributes omitted in tight list")
                             problems)))
                    ;; Image description markup yields alt text only.
                    ((zerop images)
                     (djot--lint-add-ids event ids)))
                   (setq tight-stack
                         (djot--tight-stack-update event tight-stack))
                   (when (eq (cadr event) 'image)
                     (setq images
                           (+ images (if (eq (car event) 'start) 1 -1))))))
               :unused-notes (lambda () (setq publishing nil) t)))
         (notes (djot--ctx-footnotes ctx)))
    (dolist (ref refs)
      (pcase-let ((`(,beg ,end ,cell) ref))
        (when-let* ((problem (djot--lint-problem (car cell) notes ids)))
          (push (list beg end problem) problems))))
    (sort problems (lambda (a b) (< (car a) (car b))))))

(defvar-local djot--lint-report nil)
(defvar-local djot--lint-source nil)
(defvar-local djot--lint-tick nil)

(defun djot--lint-visit (button)
  "Visit the source location of BUTTON if the report is still current."
  (let* ((report (or (buffer-base-buffer) (current-buffer)))
         (source (buffer-local-value 'djot--lint-source report))
         (tick (buffer-local-value 'djot--lint-tick report)))
    (unless (buffer-live-p source)
      (user-error "The Djot source buffer has been killed"))
    (unless (with-current-buffer source (derived-mode-p 'djot-mode))
      (user-error "The Djot source buffer is no longer in `djot-mode'"))
    (unless (eq tick (buffer-chars-modified-tick source))
      (user-error "Source changed.  Press g to check again"))
    (djot--visit-link source (button-get button 'djot-beg))))

(defvar-keymap djot--lint-map
  :parent special-mode-map
  "g" #'djot-lint
  "TAB" #'forward-button
  "<backtab>" #'backward-button)

(defun djot--lint-display (problems)
  "List PROBLEMS in a read-only buffer belonging to the current buffer."
  (unless (and (buffer-live-p djot--lint-report)
               (not (buffer-base-buffer djot--lint-report))
               (not (buffer-local-value 'buffer-file-name djot--lint-report))
               (eq (buffer-local-value 'djot--lint-source djot--lint-report)
                   (current-buffer)))
    (setq djot--lint-report (generate-new-buffer "*Djot Lint*"))
    (with-current-buffer djot--lint-report
      (special-mode)
      (buffer-disable-undo)
      (use-local-map djot--lint-map)))
  (let ((source (current-buffer)) (line 1) (previous (point-min)))
    (with-current-buffer djot--lint-report
      (widen)
      (setq djot--lint-source source
            djot--lint-tick (buffer-chars-modified-tick source))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Djot references in %s (%d unresolved)\n"
                        (buffer-name source) (length problems))
                "RET visit   M-, return   g refresh   q quit\n\n")
        (if (not problems)
            (insert "No unresolved references.\n")
          (dolist (problem problems)
            (pcase-let ((`(,beg ,end ,description) problem))
              (insert-text-button
               (with-current-buffer source
                 (goto-char beg)
                 (setq line (+ line (count-lines previous (pos-bol)))
                       previous (pos-bol))
                 (replace-regexp-in-string
                  "[\r\n\t]+" " "
                  (format "%d:%d  %s  %s" line (1+ (- beg previous)) description
                          (string-truncate-left
                           (buffer-substring-no-properties
                            (max beg (- end 81)) end) 80))))
               'djot-beg beg 'djot-end end 'action #'djot--lint-visit
               'follow-link t)
              (insert "\n"))))
        (goto-char (point-min))
        (forward-line 3)
        (set-buffer-modified-p nil))))
  djot--lint-report)

(defun djot-lint ()
  "Check the entire current Djot buffer for lint issues.
Check links, images, footnotes, local anchors, orphan captions and
tight-list omitted paragraph attributes without accessing external
resources.  In the report, press RET to visit a finding, \\[xref-go-back]
to return, g to refresh and q to quit."
  (interactive)
  (let* ((report (and djot--lint-source
                      (or (buffer-base-buffer) (current-buffer))))
         (from-report (and report
                           (not (buffer-local-value 'buffer-file-name report))
                           report))
         (source (if report
                     (buffer-local-value 'djot--lint-source report)
                   (current-buffer))))
    (unless (buffer-live-p source)
      (user-error "The Djot source buffer has been killed"))
    (unless (with-current-buffer source (derived-mode-p 'djot-mode))
      (if from-report
          (user-error "The Djot source buffer is no longer in `djot-mode'")
        (user-error "Current buffer is not in `djot-mode'")))
    (pop-to-buffer
     (with-current-buffer source
       (when (and from-report
                  (not (buffer-base-buffer from-report))
                  (not (buffer-local-value 'buffer-file-name from-report)))
         (setq djot--lint-report from-report))
       (save-excursion
         (save-match-data
           (save-restriction
             (widen)
             (djot--lint-display (djot--lint-collect)))))))))

;;;; Inline markup and link commands

(defun djot--max-char-run (text char)
  "Return the longest contiguous run of CHAR in TEXT."
  (let ((best 0)
        (cur 0)
        (len (length text))
        (i 0))
    (while (< i len)
      (if (eq (aref text i) char)
          (setq cur (1+ cur)
                best (max best cur))
        (setq cur 0))
      (setq i (1+ i)))
    best))

(defun djot--wrap-code-string (text)
  "Wrap TEXT in Djot verbatim backticks, padding around boundary backticks."
  (let* ((fence (make-string (1+ (djot--max-char-run text ?\`)) ?\`))
         (len (length text))
         (pad-left (if (and (> len 0) (eq (aref text 0) ?\`)) " " ""))
         (pad-right (if (and (> len 0) (eq (aref text (1- len)) ?\`))
                        " " "")))
    (concat fence pad-left text pad-right fence)))

(defun djot--unwrap-code-string (text)
  "Remove Djot verbatim boundary space padding from inner code TEXT."
  (let ((len (length text))
        (beg 0)
        (end (length text)))
    (when (and (>= len 2) (eq (aref text 0) ?\s) (eq (aref text 1) ?\`))
      (setq beg 1))
    (when (and (>= (- end beg) 2)
               (eq (aref text (1- end)) ?\s)
               (eq (aref text (- end 2)) ?\`))
      (setq end (1- end)))
    (if (and (= beg 0) (= end len))
        text
      (substring text beg end))))

(defun djot--inline-node-at (pos kind)
  "Return the innermost source-path entry of KIND at POS, or nil."
  (when (< pos (point-max))
    (let ((path (save-excursion (goto-char pos) (djot-source-path-at-point)))
          found)
      (dolist (entry path)
        (when (eq (plist-get entry :type) kind)
          (setq found entry)))
      found)))

(defun djot--inline-close-delim-end (node)
  "Return buffer position right after the closing delimiter of inline NODE."
  (let* ((type (plist-get node :type))
         (close (plist-get node :close))
         (cbeg (car close))
         (cend (cdr close)))
    (pcase type
      ('code
       (let ((p cbeg))
         (while (and (< p cend) (eq (char-after p) ?\`))
           (setq p (1+ p)))
         p))
      ('span (1+ cbeg))
      ((or 'strong 'emphasis 'superscript 'subscript)
       (if (and (< (1+ cbeg) cend) (eq (char-after (1+ cbeg)) ?\}))
           (+ cbeg 2)
         (1+ cbeg)))
      (_ (min cend (+ cbeg 2))))))

(defun djot--unwrap-inline-node (node &optional keep-pos)
  "Remove the delimiters of inline NODE.
Preserve trailing attributes and comments on non-span nodes; refuse to
unwrap `span' nodes that carry non-empty attributes.  When KEEP-POS is
non-nil, keep point at the corresponding content offset."
  (let* ((open (plist-get node :open))
         (close (plist-get node :close))
         (obeg (car open))
         (oend (cdr open))
         (cbeg (car close))
         (cend (cdr close))
         (type (plist-get node :type))
         (is-code (eq type 'code)))
    (when (and obeg oend cbeg cend
               (<= (point-min) obeg oend cbeg cend (point-max)))
      (let* ((delim-end (djot--inline-close-delim-end node))
             (tail (if (< delim-end cend)
                       (buffer-substring-no-properties delim-end cend)
                     "")))
        (when (and (eq type 'span) (not (equal tail "{}")))
          (user-error "Cannot unwrap span with attributes"))
        (let* ((keep-tail (if (eq type 'span) "" tail))
               (inner (buffer-substring-no-properties oend cbeg))
               (clean (if is-code (djot--unwrap-code-string inner) inner))
               (lead-trim (if (and is-code
                                   (>= (length inner) 2)
                                   (eq (aref inner 0) ?\s)
                                   (eq (aref inner 1) ?\`))
                              1 0))
               (rel (and keep-pos
                         (max 0 (min (length clean)
                                     (- keep-pos oend lead-trim))))))
          (atomic-change-group
            (delete-region obeg cend)
            (goto-char obeg)
            (insert clean keep-tail))
          (goto-char (if rel (+ obeg rel) (+ obeg (length clean))))
          t)))))

(defun djot--inline-node-matching (beg end kind &optional node)
  "Return inline node of KIND matching span BEG..END, or nil.
When NODE is non-nil, inspect it instead of rescanning at BEG."
  (let* ((node (or node (djot--inline-node-at beg kind)))
         (open (and node (plist-get node :open)))
         (close (and node (plist-get node :close))))
    (when (and open close)
      (let* ((obeg (car open))
             (oend (cdr open))
             (cbeg (car close))
             (cend (cdr close))
             (delim-end (djot--inline-close-delim-end node))
             (code-match
              (and (eq kind 'code)
                   (<= oend beg end cbeg)
                   (let* ((inner (buffer-substring-no-properties oend cbeg))
                          (len (length inner))
                          (ltrim (if (and (>= len 2)
                                          (eq (aref inner 0) ?\s)
                                          (eq (aref inner 1) ?\`))
                                     1 0))
                          (rtrim (if (and (>= (- len ltrim) 2)
                                          (eq (aref inner (1- len)) ?\s)
                                          (eq (aref inner (- len 2)) ?\`))
                                     1 0)))
                     (and (= (+ oend ltrim) beg)
                          (= (- cbeg rtrim) end))))))
        (when (or (and (= obeg beg) (or (= cend end) (= delim-end end)))
                  (and (= oend beg) (= cbeg end))
                  code-match)
          node)))))

(defun djot--effective-quote-depth (pos)
  "Return effective blockquote depth at POS in the widened buffer."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char pos)
      (let ((before-q (djot--quote-depth-before pos))
            (path-q 0))
        (dolist (entry (djot-source-path-at-point))
          (when (eq (plist-get entry :type) 'blockquote)
            (setq path-q (1+ path-q))))
        (max before-q path-q)))))

(defun djot--inline-has-blank-line-p (text qdepth)
  "Return non-nil if TEXT has a blank line at quote depth QDEPTH."
  (or (string-match-p "\n[ \t]*\r?\n" text)
      (and (> qdepth 0)
           (string-match-p "\n[ \t]*\\(?:>[ \t]+\\)*>[ \t]*\r?\n" text))))

(defun djot--trailing-backslashes (str)
  "Return the number of trailing backslashes at the end of STR."
  (let ((i (1- (length str)))
        (n 0))
    (while (and (>= i 0) (eq (aref str i) ?\\))
      (setq n (1+ n) i (1- i)))
    n))

(defconst djot--leaf-or-container-types
  '(paragraph heading caption table-cell term code-block raw-block
    thematic-break link-definition footnote-definition list-item
    blockquote div table)
  "Source-path node types representing block structure rather than inline.")

(defun djot--inline-block-signature (path)
  "Return `(TYPE BEG END)' for the innermost block entry in PATH, or nil."
  (let (found)
    (dolist (entry path)
      (when (memq (plist-get entry :type) djot--leaf-or-container-types)
        (setq found (list (plist-get entry :type)
                          (plist-get entry :beg)
                          (plist-get entry :end)))))
    found))

(defun djot--inline-edit-reason (beg &optional end)
  "Return an error reason if BEG..END cannot safely hold inline markup."
  (save-restriction
    (widen)
    (cl-labels
        ((check-pos (pos)
           (let ((path (save-excursion
                         (goto-char pos)
                         (djot-source-path-at-point)))
                 reason)
             (dolist (entry path)
               (let ((tp (plist-get entry :type)))
                 (cond
                  ((memq tp '(code-block raw-block raw-inline inline-math
                              display-math attributes comment))
                   (setq reason
                         (format "Cannot toggle markup inside `%s'" tp)))
                  ((memq tp '(link image))
                   (when-let* ((close (plist-get entry :close)))
                     (when (<= (car close) pos)
                       (setq reason
                             "Cannot toggle inside link destination")))))))
             (cons reason path))))
      (let* ((res-a (check-pos beg))
             (reason (car res-a))
             (path-a (cdr res-a)))
        (when (and (not reason) end (> end beg))
          (let* ((res-b (check-pos (1- end)))
                 (path-b (cdr res-b)))
            (setq reason (car res-b))
            (unless (or reason
                        (equal (djot--inline-block-signature path-a)
                               (djot--inline-block-signature path-b)))
              (setq reason
                    "Inline markup cannot span multiple blocks"))))
        reason))))

(defun djot--unescaped-dollar-before-p (pos)
  "Return non-nil if widened POS immediately follows unescaped `$' or `$$'."
  (save-restriction
    (widen)
    (when (and (> pos (point-min)) (eq (char-before pos) ?$))
      (let ((p (1- pos)))
        (when (and (> p (point-min)) (eq (char-before p) ?$))
          (setq p (1- p)))
        (let ((bs 0))
          (while (and (> p (point-min)) (eq (char-before p) ?\\))
            (setq bs (1+ bs) p (1- p)))
          (cl-evenp bs))))))

(defun djot--raw-format-after-p (pos)
  "Return non-nil if widened POS is followed by `{=FORMAT}'."
  (save-restriction
    (widen)
    (when (and (< pos (point-max)) (eq (char-after pos) ?\{))
      (save-excursion
        (goto-char pos)
        (let ((line (buffer-substring-no-properties
                     pos (djot--logical-eol))))
          (and (djot--raw-format-end line 0 (length line)) t))))))

(defun djot--container-prefix-end (str &optional limit)
  "Return index past leading container prefixes in STR up to LIMIT."
  (let ((len (or limit (length str)))
        (i 0)
        (pref-end 0)
        (done nil))
    (while (and (not done) (< i len))
      (while (and (< i len) (djot--hspace-p (aref str i)))
        (setq i (1+ i)))
      (if (>= i len)
          (setq pref-end len done t)
        (let ((ch (aref str i)))
          (cond
           ((and (eq ch ?>)
                 (or (= (1+ i) len) (djot--hspace-p (aref str (1+ i)))))
            (setq i (1+ i))
            (when (and (< i len) (djot--hspace-p (aref str i)))
              (setq i (1+ i)))
            (setq pref-end i))
           ((and (eq ch ?\[)
                 (when-let* ((note (djot--footnote-def-match str i len)))
                   (let ((stop (cdr note)))
                     (when (and (> stop i)
                                (or (< stop len)
                                    (djot--hspace-p (aref str (1- stop)))))
                       (setq i stop pref-end stop)
                       t)))))
           ((when-let* ((lm (djot--list-marker-match str nil i len)))
              (let ((stop (aref lm 5)))
                (when (and (> stop i)
                           (or (< stop len)
                               (djot--hspace-p (aref str (1- stop)))))
                  (while (and (< stop len) (djot--hspace-p (aref str stop)))
                    (setq stop (1+ stop)))
                  (setq i stop pref-end stop)
                  t))))
           (t (setq done t))))))
    pref-end))

(defun djot--code-wrap-starts-fence-p (wbeg wend wrapped)
  "Return non-nil if WRAPPED in WBEG..WEND opens a Djot code fence."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char wbeg)
      (let* ((bol (line-beginning-position))
             (before (buffer-substring-no-properties bol wbeg))
             (nl (string-search "\n" wrapped))
             (first (if nl (substring wrapped 0 nl) wrapped))
             (after (if nl
                        ""
                      (save-excursion
                        (goto-char wend)
                        (buffer-substring-no-properties
                         wend (djot--logical-eol)))))
             (line (concat before first after))
             (len (length line))
             (i (djot--container-prefix-end line len))
             (m (djot--code-fence-match line i len)))
        (and m (or nl (>= (nth 1 m) 3)))))))

(defun djot--inline-balanced-span-p (text)
  "Return non-nil if TEXT has balanced unescaped `[' and `]'."
  (let ((i 0)
        (len (length text))
        (depth 0)
        (ok t))
    (while (and ok (< i len))
      (let ((ch (aref text i)))
        (cond
         ((eq ch ?\\)
          (if (< (1+ i) len)
              (setq i (+ i 2))
            (setq ok nil)))
         ((eq ch ?\[) (setq depth (1+ depth) i (1+ i)))
         ((eq ch ?\])
          (setq depth (1- depth) i (1+ i))
          (when (< depth 0) (setq ok nil)))
         (t (setq i (1+ i))))))
    (and ok (= depth 0))))

(defun djot--single-spanning-inline-p (kind str)
  "Return non-nil if parsing STR produces one KIND spanning the sole paragraph."
  (let* ((evs (djot-parse str))
         (first (car evs))
         (second (cadr evs))
         (tail (cdr (cdr evs)))
         (depth 1)
         (done nil)
         (ok (and (eq (car first) 'start) (eq (cadr first) 'paragraph)
                  (eq (car second) 'start) (eq (cadr second) kind))))
    (while (and ok tail (not done))
      (let ((ev (car tail)))
        (cond
         ((and (eq (car ev) 'start) (eq (cadr ev) kind))
          (setq depth (1+ depth)))
         ((and (eq (car ev) 'end) (eq (cadr ev) kind))
          (setq depth (1- depth))
          (when (= depth 0)
            (setq done t)
            (setq ok (equal (cdr tail) '((end paragraph))))))))
      (setq tail (cdr tail)))
    (and ok done)))

(defun djot--prepare-inline-wrap (kind open close wbeg wend text)
  "Validate wrapping TEXT at WBEG..WEND in KIND, returning wrapped string.
OPEN and CLOSE are the default delimiter strings for KIND."
  (if (eq kind 'code)
      (progn
        (when (djot--unescaped-dollar-before-p wbeg)
          (user-error "Code span immediately after `$' would parse as math"))
        (when (djot--raw-format-after-p wend)
          (user-error
           "Code span directly before `{=format}' would parse as raw inline"))
        (save-restriction
          (widen)
          (when (or (and (> wbeg (point-min)) (eq (char-before wbeg) ?\`))
                    (and (< wend (point-max)) (eq (char-after wend) ?\`)))
            (user-error "Code wrap cannot abut existing backticks")))
        (let ((wrapped (djot--wrap-code-string text)))
          (when (djot--code-wrap-starts-fence-p wbeg wend wrapped)
            (user-error "Multi-line code wrap would start a code block"))
          wrapped))
    (when (cl-oddp (djot--trailing-backslashes text))
      (user-error "Text ending with unescaped `\\' escapes closing delimiter"))
    (pcase kind
      ((or 'mark 'delete 'insert)
       (when (string-search close text)
         (user-error "Text cannot contain closing `%s' delimiter" close))
       (concat open text close))
      ('span
       (when (string-prefix-p "^" text)
         (user-error "Span text starting with `^' would parse as a footnote"))
       (unless (djot--inline-balanced-span-p text)
         (user-error "Span text has unbalanced `[' or `]'"))
       (save-restriction
         (widen)
         (when (and (< wend (point-max)) (eq (char-after wend) ?\{))
           (user-error "Span wrap cannot abut `{...}' attributes")))
       (concat open text close))
      (_
       (let* ((ch (aref open 0))
              (len (length text))
              (prev (save-restriction
                      (widen)
                      (and (> wbeg (point-min)) (char-before wbeg))))
              (next (save-restriction
                      (widen)
                      (and (< wend (point-max)) (char-after wend))))
              (brace (or (and (> len 0) (eq (aref text 0) ?\}))
                         (and (> len 0) (eq (aref text (1- len)) ?\}))
                         (eq prev ?\{)
                         (eq next ?\}))))
         (when (and (> len 0) (eq (aref text (1- len)) ?\{))
           (user-error "Cannot wrap text ending with `{' in `%c' markup" ch))
         (when (and (eq prev ?\{) (eq next ?\}))
           (user-error "Cannot wrap text enclosed in `{...}' braces"))
         (let* ((op (if brace (concat "{" open) open))
                (cl (if brace (concat close "}") close))
                (res (concat op text cl)))
           (when (string-search (char-to-string ch) text)
             (unless (djot--single-spanning-inline-p kind res)
               (user-error
                "Text contains unmatched `%c' delimiter" ch)))
           res))))))

(defun djot--toggle-inline (kind open close)
  "Toggle Djot inline markup KIND using OPEN and CLOSE delimiters.
When the region is active, unwrap KIND if it matches the selection or
wrap the selected text.  Without an active region, unwrap KIND around
point if present, or insert OPEN and CLOSE with point between them."
  (barf-if-buffer-read-only)
  (save-match-data
    (if-let* ((bounds (djot--active-region-bounds)))
        (let* ((beg (car bounds))
               (end (cdr bounds))
               (wbeg beg)
               (wend end)
               (blank-only nil))
          (unless (eq kind 'code)
            (save-excursion
              (goto-char beg)
              (skip-chars-forward " \t\r\n" end)
              (let ((tb (point)))
                (goto-char end)
                (skip-chars-backward " \t\r\n" tb)
                (if (< tb (point))
                    (setq wbeg tb wend (point))
                  (setq blank-only t)))))
          (let ((node-beg (djot--inline-node-at beg kind)))
            (if-let* ((node (or (djot--inline-node-matching
                                 beg end kind node-beg)
                                (and (not blank-only)
                                     (or (/= wbeg beg) (/= wend end))
                                     (djot--inline-node-matching
                                      wbeg wend kind
                                      (and (= wbeg beg) node-beg))))))
                (progn
                  (djot--unwrap-inline-node node)
                  (deactivate-mark))
              (when (and blank-only
                         (memq kind '(strong emphasis superscript subscript)))
                (user-error "Cannot wrap whitespace-only text in %s markup"
                            kind))
              (when-let* ((reason (djot--inline-edit-reason wbeg wend)))
                (user-error "%s" reason))
              (let ((text (buffer-substring-no-properties wbeg wend)))
                (when (djot--inline-has-blank-line-p
                       text (djot--effective-quote-depth wbeg))
                  (user-error "Inline markup cannot span blank lines"))
                (let ((wrapped (djot--prepare-inline-wrap
                                kind open close wbeg wend text)))
                  (atomic-change-group
                    (delete-region wbeg wend)
                    (goto-char wbeg)
                    (insert wrapped))
                  (deactivate-mark)
                  (goto-char (+ wbeg (length wrapped))))))))
      (let* ((pos (point))
             (node (djot--inline-node-at pos kind))
             (nopen (and node (plist-get node :open)))
             (nclose (and node (plist-get node :close))))
        (if (and nopen nclose (<= (car nopen) pos) (< pos (cdr nclose)))
            (progn
              (djot--unwrap-inline-node node pos)
              (when mark-active (deactivate-mark)))
          (when-let* ((reason (djot--inline-edit-reason pos)))
            (user-error "%s" reason))
          (let ((pair (concat open close)))
            (when (eq kind 'code)
              (when (djot--unescaped-dollar-before-p pos)
                (user-error
                 "Code span immediately after `$' would parse as math"))
              (when (djot--raw-format-after-p pos)
                (user-error
                 "Code span before `{=format}' would parse as raw inline"))
              (when (djot--code-wrap-starts-fence-p pos pos pair)
                (user-error "Code span here would start a code fence")))
            (atomic-change-group
              (insert pair))
            (when mark-active (deactivate-mark))
            (backward-char (length close))))))))

(defun djot-toggle-strong ()
  "Toggle Djot `*strong*' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'strong "*" "*"))

(defun djot-toggle-emph ()
  "Toggle Djot `_emph_' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'emphasis "_" "_"))

(defun djot-toggle-code ()
  "Toggle Djot verbatim code markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'code "`" "`"))

(defun djot-toggle-mark ()
  "Toggle Djot `{=mark=}' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'mark "{=" "=}" ))

(defun djot-toggle-delete ()
  "Toggle Djot `{-delete-}' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'delete "{-" "-}"))

(defun djot-toggle-insert ()
  "Toggle Djot `{+insert+}' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'insert "{+" "+}"))

(defun djot-toggle-superscript ()
  "Toggle Djot `^superscript^' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'superscript "^" "^"))

(defun djot-toggle-subscript ()
  "Toggle Djot `~subscript~' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'subscript "~" "~"))

(defun djot-toggle-span ()
  "Toggle Djot `[span]{}' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'span "[" "]{}"))

(defun djot--link-url-candidates ()
  "Return completion candidates for `djot-insert-link': `#id' and `[ref]'."
  (let ((heads (gethash 'heading
                        (djot--defs-locations
                         (djot--defs-snapshot-with-anchors))))
        (refs (djot--xref-definitions-table t))
        cands)
    (when heads
      (maphash (lambda (k pos)
                 (when (and (integerp pos) (not (string-empty-p k)))
                   (push (concat "#" k) cands)))
               heads))
    (maphash (lambda (k pos)
               (let ((cand (concat "[" k "]")))
                 (when (and (integerp pos)
                            (not (string-empty-p k))
                            (djot--ref-target-p cand))
                   (push cand cands))))
             refs)
    (sort cands #'string<)))

(defun djot--clipboard-url ()
  "Return a trimmed HTTP(S) URL from the top of `kill-ring', or nil."
  (save-match-data
    (when-let* ((top
                 (or (cond
                      ((and kill-ring-yank-pointer
                            (memq (car kill-ring-yank-pointer) kill-ring))
                       (condition-case nil (current-kill 0 t) (error nil)))
                      ((null kill-ring)
                       (condition-case nil (current-kill 0 t) (error nil))))
                     (car kill-ring)))
                (_ (stringp top))
                (trimmed (substring-no-properties (string-trim top)))
                (_ (not (djot--raw-or-control-p trimmed)))
                (_ (let ((case-fold-search t))
                     (string-match-p
                      "\\`https?://[^ \t\r\n\f\v\u00a0]+\\'" trimmed))))
      trimmed)))

(defun djot--ref-target-p (url)
  "Return non-nil if URL has Djot `[ref]' or `[]' reference syntax."
  (let ((len (length url)))
    (when (and (>= len 2)
               (eq (aref url 0) ?\[)
               (eq (aref url (1- len)) ?\])
               (not (string-match-p "\n[ \t]*\r?\n" url)))
      (let ((i 1)
            (limit (1- len))
            (ok t))
        (while (and ok (< i limit))
          (let ((ch (aref url i)))
            (cond
             ((eq ch ?\\)
              (if (< (1+ i) limit)
                  (setq i (+ i 2))
                (setq ok nil)))
             ((memq ch '(?\[ ?\]))
              (setq ok nil))
             (t (setq i (1+ i))))))
        ok))))

(defun djot--encode-anchor-dest (url)
  "Percent-encode Djot link-syntax delimiters inside local fragment URL."
  (let ((i 0)
        (len (length url))
        parts)
    (while (< i len)
      (let ((ch (aref url i)))
        (push (pcase ch
                (?\( "%28")
                (?\) "%29")
                (?\[ "%5B")
                (?\] "%5D")
                (?\\ "%5C")
                (_ (char-to-string ch)))
              parts))
      (setq i (1+ i)))
    (apply #'concat (nreverse parts))))

(defun djot--encode-link-dest (url)
  "Escape Djot delimiter hazards in inline link destination URL."
  (if (string-prefix-p "#" url)
      (djot--encode-anchor-dest url)
    (let* ((len (length url))
           (escape (make-bool-vector len nil))
           (stack nil)
           (i 0)
           (bs 0))
      (while (< i len)
        (let ((ch (aref url i)))
          (cond
           ((eq ch ?\\) (setq bs (1+ bs)))
           ((cl-oddp bs) (setq bs 0))
           (t
            (setq bs 0)
            (cond
             ((eq ch ?\[) (aset escape i t))
             ((eq ch ?\() (push i stack))
             ((eq ch ?\))
              (if (null stack)
                  (aset escape i t)
                (let* ((open-i (pop stack))
                       (inner (substring url (1+ open-i) i)))
                  (when (string-match-p "[_*^~]" inner)
                    (aset escape open-i t)
                    (aset escape i t)))))))))
        (setq i (1+ i)))
      (dolist (open-i stack)
        (aset escape open-i t))
      (let (parts)
        (dotimes (j len)
          (when (aref escape j) (push "\\" parts))
          (push (char-to-string (aref url j)) parts))
        (when (cl-oddp bs) (push "\\" parts))
        (apply #'concat (nreverse parts))))))

(defun djot--format-link (text url)
  "Format Djot link from TEXT and URL, using reference syntax for `[ref]'."
  (when (djot--inline-has-blank-line-p url 0)
    (user-error "Link target cannot span blank lines"))
  (when (cl-oddp (djot--trailing-backslashes text))
    (user-error "Link text cannot end with an unescaped backslash"))
  (if (djot--ref-target-p url)
      (concat "[" text "]" url)
    (concat "[" text "](" (djot--encode-link-dest url) ")")))

(defun djot--strip-attr-group-key (group key)
  "Remove KEY=... entries from single `{...}' GROUP string."
  (let ((i 1)
        (limit (1- (length group)))
        tokens)
    (while (< i limit)
      (while (and (< i limit) (djot--ws-char-p (aref group i)))
        (setq i (1+ i)))
      (when (< i limit)
        (let ((start i)
              (ch (aref group i))
              (drop nil))
          (cond
           ((eq ch ?%)
            (setq i (1+ i))
            (while (and (< i limit) (not (eq (aref group i) ?%)))
              (setq i (1+ i)))
            (when (< i limit) (setq i (1+ i))))
           ((memq ch '(?. ?#))
            (while (and (< i limit) (not (djot--ws-char-p (aref group i))))
              (setq i (1+ i))))
           (t
            (while (and (< i limit)
                        (not (memq (aref group i) '(?= ?\s ?\t ?\r ?\n))))
              (setq i (1+ i)))
            (let ((kname (substring group start i)))
              (when (and (< i limit) (eq (aref group i) ?=))
                (setq i (1+ i))
                (if (and (< i limit) (eq (aref group i) ?\"))
                    (progn
                      (setq i (1+ i))
                      (while (and (< i limit)
                                  (not (eq (aref group i) ?\")))
                        (setq i (if (and (eq (aref group i) ?\\)
                                         (< (1+ i) limit))
                                    (+ i 2)
                                  (1+ i))))
                      (when (< i limit) (setq i (1+ i))))
                  (while (and (< i limit)
                              (not (djot--ws-char-p (aref group i))))
                    (setq i (1+ i))))
                (setq drop (string= kname key))))))
          (unless drop
            (push (substring group start i) tokens)))))
    (if tokens
        (concat "{" (mapconcat #'identity (nreverse tokens) " ") "}")
      "")))

(defun djot--strip-attr-key (tail key)
  "Remove KEY=... attributes across `{...}' groups in attribute string TAIL."
  (if (or (string-empty-p tail) (not (string-search key tail)))
      tail
    (let ((pos 0)
          (len (length tail))
          parts)
      (while (< pos len)
        (if (and (eq (aref tail pos) ?\{)
                 (when-let* ((_ (djot--parse-consecutive-attrs tail pos len)))
                   ;; Strip only from one single `{...}' group at a time.
                   (let ((end (let ((j (1+ pos))
                                    (in-q nil)
                                    (in-c nil))
                                (while (and (< j len)
                                            (or in-q in-c
                                                (not (eq (aref tail j) ?\}))))
                                  (let ((c (aref tail j)))
                                    (cond
                                     (in-c (when (eq c ?%) (setq in-c nil))
                                           (setq j (1+ j)))
                                     (in-q (if (and (eq c ?\\) (< (1+ j) len))
                                               (setq j (+ j 2))
                                             (when (eq c ?\") (setq in-q nil))
                                             (setq j (1+ j))))
                                     ((eq c ?%) (setq in-c t j (1+ j)))
                                     ((eq c ?\") (setq in-q t j (1+ j)))
                                     (t (setq j (1+ j)))))
                                  )
                                (min len (1+ j)))))
                     (push (djot--strip-attr-group-key
                            (substring tail pos end) key)
                           parts)
                     (setq pos end)
                     t)))
            nil
          (push (char-to-string (aref tail pos)) parts)
          (setq pos (1+ pos))))
      (apply #'concat (nreverse parts)))))

(defun djot--bracket-link-at-point (&optional bounds)
  "Return bracketed `link' source-path node for BOUNDS or containing point.
When BOUNDS `(BEG . END)' is given, require an exact `OBEG..CEND' match;
otherwise require `OBEG <= point < CEND' within the accessible buffer."
  (let* ((pos (if bounds (car bounds) (point)))
         (node (djot--inline-node-at pos 'link))
         (open (and node (plist-get node :open)))
         (close (and node (plist-get node :close))))
    (when (and open close
               (<= (point-min) (car open) (cdr open)
                   (car close) (cdr close) (point-max))
               (eq (char-after (car open)) ?\[)
               (if bounds
                   (and (= (car open) (car bounds))
                        (= (cdr close) (cdr bounds)))
                 (and (<= (car open) pos) (< pos (cdr close)))))
      node)))

(defun djot--replace-or-unwrap-link (node url &optional keep-pos)
  "Update destination of bracketed link NODE to URL, or unwrap when empty.
Preserve trailing attributes on NODE when replacing URL, removing any
overriding lowercase `href' attribute.  When KEEP-POS is non-nil, keep
point at the corresponding label offset."
  (let* ((open (plist-get node :open))
         (close (plist-get node :close))
         (obeg (car open))
         (oend (cdr open))
         (cbeg (car close))
         (cend (cdr close))
         (inner (buffer-substring-no-properties oend cbeg))
         (rel (and keep-pos
                   (max 0 (min (length inner) (- keep-pos oend))))))
    (if (string-empty-p url)
        (progn
          (atomic-change-group
            (delete-region obeg cend)
            (goto-char obeg)
            (insert inner))
          (when rel
            (goto-char (+ obeg rel))))
      (let* ((cpos (djot--link-close-delim-pos cbeg cend))
             (raw-tail (if (and cpos (< (1+ cpos) cend))
                           (buffer-substring-no-properties (1+ cpos) cend)
                         ""))
             (tail (djot--strip-attr-key raw-tail "href"))
             (rep (concat (djot--format-link inner url) tail)))
        (atomic-change-group
          (delete-region obeg cend)
          (goto-char obeg)
          (insert rep))
        (when (and rel (<= keep-pos cbeg))
          (goto-char (+ obeg 1 rel)))))))

(defun djot-insert-link (&optional url text)
  "Insert a Djot link `[TEXT](URL)' (or `[TEXT][ref]') or edit one at point.
Interactively, offer completion for `#id' anchors and `[ref]' definitions
and default to any HTTP(S) URL at the top of `kill-ring' when creating a
new link.  When the region is active, use it as the link text (or update
or unwrap a selected bracketed link).  Without an active region, when
TEXT is nil and point is inside an existing bracketed link, replace its
destination with URL or unwrap it when URL is empty; otherwise insert a
new link and place point inside any empty brackets or parentheses."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (let* ((bounds (djot--active-region-bounds))
            (editing (djot--bracket-link-at-point bounds))
            (_ (when (and bounds (not editing)
                          (djot--inline-has-blank-line-p
                           (buffer-substring-no-properties
                            (car bounds) (cdr bounds))
                           (djot--effective-quote-depth (car bounds))))
                 (user-error "Link text cannot span blank lines")))
            (default-url (unless editing (djot--clipboard-url)))
            (cands (djot--link-url-candidates))
            (prompt (cond
                     (editing "URL or #id (empty to unwrap): ")
                     (default-url
                      (format "URL or #id (default %s): " default-url))
                     (t "URL or #id: ")))
            (u (completing-read prompt cands nil nil nil nil default-url))
            (lbl (unless (or bounds editing) (read-string "Text: "))))
       (list u lbl))))
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((url (substring-no-properties (or url ""))))
      (if-let* ((bounds (djot--active-region-bounds)))
          (let ((beg (car bounds))
                (end (cdr bounds))
                (node (djot--bracket-link-at-point bounds)))
            (unless node
              (when (djot--inline-has-blank-line-p
                     (buffer-substring-no-properties beg end)
                     (djot--effective-quote-depth beg))
                (user-error "Link text cannot span blank lines")))
            (if node
                (djot--replace-or-unwrap-link node url)
              (let* ((inner (buffer-substring-no-properties beg end))
                     (formatted (djot--format-link inner url)))
                (atomic-change-group
                  (delete-region beg end)
                  (goto-char beg)
                  (insert formatted))
                (when (string-empty-p url)
                  (backward-char 1))))
            (deactivate-mark))
        (if-let* ((_ (null text))
                  (node (djot--bracket-link-at-point)))
            (djot--replace-or-unwrap-link node url (point))
          (let ((lbl (or text ""))
                (start (point)))
            (when (djot--inline-has-blank-line-p
                   lbl (djot--effective-quote-depth start))
              (user-error "Link text cannot span blank lines"))
            (let ((formatted (djot--format-link lbl url)))
              (atomic-change-group
                (insert formatted))
              (cond
               ((string-empty-p lbl) (goto-char (1+ start)))
               ((string-empty-p url) (backward-char 1))))))))))

;;;; Footnote commands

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

(defun djot--template-newline (pos)
  "Return CRLF or LF appropriate for template insertion near POS."
  (let ((nl (djot--line-ending-at pos)))
    (if (equal nl "\r\n")
        nl
      (djot--line-ending-at (point-min)))))

(defun djot--next-footnote-label (defs)
  "Return the smallest positive numeric footnote label not present in DEFS."
  (let ((n 1))
    (while (gethash (format "[^%d]" n) defs)
      (setq n (1+ n)))
    (number-to-string n)))

(defun djot--trim-footnote-label (raw)
  "Trim unescaped outer spaces/tabs from footnote label RAW, or nil on CR/LF."
  (when (and (stringp raw) (not (string-match-p "[\r\n]" raw)))
    (let* ((len (length raw))
           (beg 0)
           (end len))
      (while (and (< beg end) (djot--hspace-p (aref raw beg)))
        (setq beg (1+ beg)))
      (while (and (> end beg)
                  (djot--hspace-p (aref raw (1- end)))
                  (cl-evenp (djot--trailing-backslashes
                             (substring raw beg (1- end)))))
        (setq end (1- end)))
      (substring raw beg end))))

(defun djot--valid-footnote-label-p (name)
  "Return non-nil when NAME can form a valid single-line Djot footnote label."
  (let ((len (length name))
        (i 0)
        (ok (and (not (string-empty-p name))
                 (not (string-match-p "[\r\n]" name)))))
    (while (and ok (< i len))
      (let ((ch (aref name i)))
        (cond
         ((eq ch ?\\)
          (if (< (1+ i) len)
              (setq i (+ i 2))
            (setq ok nil)))
         ((memq ch '(?\[ ?\]))
          (setq ok nil))
         (t (setq i (1+ i))))))
    (when ok
      (let* ((norm (djot--normalize-ref name))
             (evs (djot-parse (concat "x[^" name "] `z` %}"))))
        (cl-some (lambda (ev)
                   (and (eq (car ev) 'footnote-ref)
                        (equal (cadr ev) norm)))
                 evs)))))

(defun djot--footnote-append-blocked-p (pos)
  "Return non-nil if appending at POS lies inside an unclosed code/raw block."
  (when (> pos (point-min))
    (save-excursion
      (goto-char (1- pos))
      (cl-some (lambda (entry)
                 (and (memq (plist-get entry :type) '(code-block raw-block))
                      (null (plist-get entry :close))))
               (djot-source-path-at-point)))))

(defun djot--footnote-insert-guard (pos name)
  "Signal a `user-error' if footnote NAME cannot safely be inserted at POS."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char pos)
      (when (and (> pos (point-min))
                 (eq (char-before pos) ?\])
                 (let ((p (1- pos))
                       (bs 0))
                   (while (and (> p (point-min)) (eq (char-before p) ?\\))
                     (setq bs (1+ bs) p (1- p)))
                   (cl-evenp bs)))
        (user-error
         "Cannot insert footnote directly after `]' (parses as link)"))
      (let ((path (djot-source-path-at-point))
            (in-cell nil))
        (dolist (entry path)
          (let ((tp (plist-get entry :type)))
            (when (memq tp '(code-block raw-block raw-inline inline-math
                             display-math attributes comment))
              (user-error "Cannot insert footnote inside `%s'" tp))
            (when (memq tp '(table-cell table-row table))
              (setq in-cell t))))
        (when (and in-cell
                   (string-match-p "\\(?:\\`\\|[^\\]\\)\\(?:\\\\\\\\\\)*|"
                                   name))
          (user-error
           "Footnote label in table cell cannot contain unescaped `|'"))))))

(defun djot-insert-footnote (&optional label)
  "Insert a Djot footnote reference `[^LABEL]' at point.
If no definition for LABEL exists, append `[^LABEL]: ' at the end of the
accessible buffer, push a jump marker for \\[xref-go-back], and move
point to the new definition."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (let* ((defs (djot--xref-definitions-table))
            (default (djot--next-footnote-label defs)))
       (list (read-string
              (format "Footnote label (default %s): " default)
              nil nil default)))))
  (barf-if-buffer-read-only)
  (save-match-data
    (let* ((defs (djot--xref-definitions-table))
           (raw (or label (djot--next-footnote-label defs)))
           (name (djot--trim-footnote-label raw))
           (key (and name (djot--normalize-ref name))))
      (unless (and name (djot--valid-footnote-label-p name)
                   (not (string-empty-p key)))
        (user-error "Invalid Djot footnote label"))
      (djot--footnote-insert-guard (point) name)
      (let ((exists (gethash (concat "[^" key "]") defs))
            (ref-pos (point))
            (narrowed-tail-nl nil))
        (when (not exists)
          (when (djot--footnote-append-blocked-p (point-max))
            (user-error
             "Cannot append footnote inside an unclosed code or raw block"))
          (when (buffer-narrowed-p)
            (let ((pmax (point-max)))
              (save-restriction
                (widen)
                (when (< pmax (point-max))
                  (save-excursion
                    (goto-char pmax)
                    (unless (and (bolp) (looking-at-p "[ \t]*\r?$"))
                      (setq narrowed-tail-nl
                            (let ((nl (djot--template-newline pmax)))
                              (if (looking-at-p "\r?\n")
                                  nl
                                (concat nl nl)))))))))))
        (atomic-change-group
          (insert "[^" name "]")
          (unless exists
            (setq ref-pos (point))
            (goto-char (point-max))
            (let* ((nl (djot--template-newline (point)))
                   (prev-blank
                    (and (bolp) (> (point) (point-min))
                         (save-excursion
                           (forward-line -1)
                           (looking-at-p "[ \t]*\r?$"))))
                   (sep (cond
                         (prev-blank "")
                         ((eq (char-before) ?\n) nl)
                         (t (concat nl nl))))
                   (def-pos nil))
              (insert sep "[^" name "]: ")
              (setq def-pos (point))
              (when narrowed-tail-nl
                (insert narrowed-tail-nl)
                (goto-char def-pos)))))
        (unless exists
          (when (djot--fold-reveal-point (point))
            (setq djot--fold-global-state nil))
          (save-excursion
            (goto-char ref-pos)
            (xref-push-marker-stack)))))))

(defun djot--footnote-context-at-point ()
  "Return `(ref . NAME)' or `(def . NAME)' for footnote at point, or nil."
  (let ((pos (djot--point-probe)))
    (save-restriction
      (widen)
      (save-excursion
        (goto-char pos)
        (let ((path (djot-source-path-at-point))
              found)
          (dolist (node (reverse path))
            (unless found
              (pcase (plist-get node :type)
                ('footnote-ref
                 (when-let* ((open (plist-get node :open))
                             (close (plist-get node :close)))
                   (setq found
                         (cons 'ref
                               (djot--normalize-ref
                                (djot--strip-attr-quote-cont
                                 (cdr open) (car close) nil t))))))
                ('footnote-definition
                 (save-excursion
                   (goto-char (djot--block-body-beg node))
                   (let ((line (buffer-substring-no-properties
                                (point) (djot--logical-eol))))
                     (when-let* ((m (djot--footnote-def-match line)))
                       (setq found (cons 'def (car m))))))))))
          found)))))

(defun djot--footnote-jump-to-ref (name)
  "Jump from footnote definition NAME to its reference in the buffer."
  (save-match-data
    (let ((refs (djot--xref-references (concat "[^" name "]"))))
      (cond
       ((null refs)
        (user-error "Footnote [^%s] is not referenced" name))
       ((null (cdr refs))
        (djot--visit-link (current-buffer) (car refs)))
       (t
        (let* ((cands
                (mapcar
                 (lambda (p)
                   (cons (save-restriction
                           (widen)
                           (save-excursion
                             (goto-char p)
                             (format
                              "L%d:%d: %s"
                              (line-number-at-pos p t)
                              (1+ (- p (line-beginning-position)))
                              (djot--xref-summary (current-buffer) p))))
                         p))
                 refs))
               (choice (completing-read
                        (format "Jump to reference of [^%s]: " name)
                        cands nil t))
               (pos (cdr (assoc choice cands))))
          (when pos (djot--visit-link (current-buffer) pos))))))))

(defun djot--footnote-digits (key text beg)
  "Locate the digits of numeric KEY in TEXT starting at BEG.
The parser normalizes whitespace, so an all-digit key is one contiguous
run even if the brackets span several lines with container prefixes."
  (when (string-match-p "\\`[0-9]+\\'" key)
    (string-search key text (+ beg 2))))

(defun djot--record-shadowed-gap (gap gaps)
  "Record indentation-sensitive end position after colon GAP in GAPS."
  (unless (gethash gap gaps)
    (save-excursion
      (goto-char gap)
      (let ((eol (djot--logical-eol)))
        (skip-chars-forward " \t" eol)
        (when (< (point) eol)
          (let ((tail (buffer-substring-no-properties (point) eol)))
            (when (or (djot--code-fence-match tail)
                      (djot--list-marker-match tail t)
                      (djot--footnote-def-match tail)
                      (djot--link-def-match tail))
              (puthash gap (point) gaps))))))))

(defun djot--collect-numeric-footnotes ()
  "Collect (POSITION KEY AFTER-COLON) records and indentation-sensitive gaps.
Live references come first in event order, followed by definitions in
source order, then unreferenced/shadowed-body references."
  (let ((gaps (make-hash-table :test #'eql))
        (all-tables nil)
        (shadowed-bodies nil)
        (def-pos (make-hash-table :test #'equal))
        live-refs unused-refs shadowed-refs defs target-list)
    (let* ((ref-cb
            (lambda (text smap beg _end cell)
              (when-let* ((event (car cell))
                          (_ (eq (car event) 'footnote-ref))
                          (key (cadr event))
                          (digits (djot--footnote-digits key text beg)))
                (push (list (1+ (djot--slice-map-pos smap digits)) key nil)
                      target-list))))
           (obs
            (djot--make-observer
             (lambda (kind beg _end _body _close)
               (when (memq kind '(code-block raw-block list footnote-definition
                                  link-definition))
                 (save-excursion
                   (goto-char (1+ beg))
                   (skip-chars-backward " \t")
                   (when (eq (char-before) ?:)
                     (puthash (point) (1+ beg) gaps)))))
             nil
             (lambda (table key src pos)
               (when (and pos (stringp src) (eq (aref src (1+ pos)) ?^))
                 (unless (memq table all-tables)
                   (push table all-tables))
                 (when-let* ((old (gethash key table)))
                   (push old shadowed-bodies))
                 (puthash key pos def-pos)
                 (when-let* ((digits (djot--footnote-digits key src pos))
                             (colon (string-search "]:" src digits)))
                   (push (list (1+ digits) key (+ colon 3)) defs))))
             ref-cb))
           (parser (save-restriction
                     (widen)
                     (djot--edit-parser (point-min) (point-max) obs)))
           (ctx (djot-parser--ctx parser)))
      (while (djot-parser-next parser))
      (setq live-refs (nreverse target-list)
            target-list nil)
      ;; Collect unreferenced footnote bodies in source definition order.
      (let* ((fn-state (djot--pstate-footnotes (djot-parser--state parser)))
             (seen (and fn-state (djot--fn-numbers fn-state)))
             (notes (djot--ctx-footnotes ctx))
             unused-list)
        (maphash (lambda (key body)
                   (unless (and seen (gethash key seen))
                     (when (> (length body) 0)
                       (push (cons (or (gethash key def-pos) 0) body)
                             unused-list))))
                 notes)
        (dolist (pair (sort unused-list :key #'car :lessp #'<))
          (djot--emit-ir-range (cdr pair) 0 (length (cdr pair)) ctx nil nil))
        (setq unused-refs (nreverse target-list)
              target-list nil)
        ;; Collect shadowed nested table entries not winning in NOTES, and emit
        ;; all shadowed definition IR bodies solely for reference rewriting.
        (dolist (table all-tables)
          (unless (eq table notes)
            (maphash (lambda (key body)
                       (when (and (vectorp body)
                                  (> (length body) 0)
                                  (not (eq body (gethash key notes))))
                         (push body shadowed-bodies)))
                     table)))
        (when shadowed-bodies
          (let ((saved (djot--ctx-observer ctx))
                (sh-obs (djot--make-observer nil nil nil ref-cb)))
            (unwind-protect
                (progn
                  (setf (djot--ctx-observer ctx) sh-obs)
                  (dolist (body (nreverse shadowed-bodies))
                    (when (> (length body) 0)
                      (djot--emit-ir-range body 0 (length body) ctx nil nil))))
              (setf (djot--ctx-observer ctx) saved))
            (setq shadowed-refs (nreverse target-list)))))
      ;; Populate same-line gaps for shadowed definitions skipped by Pass 2.
      (save-restriction
        (widen)
        (dolist (d defs)
          (djot--record-shadowed-gap (nth 2 d) gaps)))
      (let ((seen-pos (make-hash-table :test #'eql))
            (ordered nil))
        (dolist (item (nconc live-refs
                             (sort defs :key #'car :lessp #'<)
                             unused-refs
                             shadowed-refs))
          (unless (gethash (car item) seen-pos)
            (puthash (car item) t seen-pos)
            (push item ordered)))
        (cons (nreverse ordered) gaps)))))

(defun djot--footnote-gap-edit (start end delta)
  "Offset label growth DELTA in the gap START..END after the colon."
  (cond
   ((>= delta (- end start))
    (user-error "Add space after the footnote colon to preserve indentation"))
   ((> delta 0) (list start (+ start delta) ""))
   (t (list start start (make-string (- delta) ?\s)))))

(defun djot-renumber-footnotes ()
  "Renumber numeric Djot footnotes sequentially by first reference order.
Keep same-line container indentation by adjusting space after the colon.
Refuse the edit if there is too little space.  Leave named notes alone."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (pcase-let* ((`(,items . ,gaps) (djot--collect-numeric-footnotes))
                 (mapping (make-hash-table :test #'equal))
                 (count 0)
                 (changes nil))
      (pcase-dolist (`(,beg ,key ,gap) items)
        (let ((new (or (gethash key mapping)
                       (puthash key (number-to-string
                                     (1+ (hash-table-count mapping)))
                                mapping))))
          (unless (equal key new)
            (push (list beg (+ beg (length key)) new) changes)
            (cl-incf count)
            (when-let* ((end (gethash gap gaps))
                        (delta (- (length new) (length key)))
                        (_ (/= delta 0)))
              (push (djot--footnote-gap-edit gap end delta) changes)))))
      (dolist (edit changes)
        (unless (<= (point-min) (car edit) (cadr edit) (point-max))
          (user-error "Footnote extends outside the restriction")))
      (when changes
        (atomic-change-group
          (save-excursion
            (pcase-dolist (`(,beg ,end ,text)
                           (sort changes :key #'car :lessp #'>))
              (goto-char beg)
              (delete-region beg end)
              (insert text)))))
      (if changes
          (message "Renumbered %d numeric footnote occurrence(s)" count)
        (message "Numeric footnotes are already in order")))))

(defun djot-footnote-action (&optional arg)
  "Perform a context-sensitive Djot footnote action at point.
With prefix ARG, renumber numeric footnotes in reference order.
On a footnote reference, jump to its definition; on a footnote
definition, jump back to its reference; elsewhere, insert a new footnote."
  (interactive "P")
  (if arg
      (djot-renumber-footnotes)
    (pcase (djot--footnote-context-at-point)
      (`(ref . ,_name) (djot-follow-link))
      (`(def . ,name) (djot--footnote-jump-to-ref name))
      (_ (call-interactively #'djot-insert-footnote)))))

;;;; Structure templates

(defun djot--snap-crlf-pos (pos &optional forward)
  "Adjust POS if it falls between CR and LF of a CRLF pair.
When FORWARD is non-nil, snap past LF; otherwise snap before CR."
  (if (and (> pos (point-min)) (< pos (point-max))
           (eq (char-before pos) ?\r)
           (eq (char-after pos) ?\n))
      (if forward (1+ pos) (1- pos))
    pos))

(defun djot--check-narrowed-block-bounds (beg end)
  "Signal `user-error' if BEG..END abuts a mid-line narrowing boundary."
  (when (buffer-narrowed-p)
    (let ((pmin (point-min))
          (pmax (point-max)))
      (save-restriction
        (widen)
        (when (or (and (= beg pmin)
                       (save-excursion (goto-char beg) (not (bolp))))
                  (and (= end pmax)
                       (save-excursion
                         (goto-char end)
                         (and (not (bolp)) (< end (djot--logical-eol))))))
          (user-error
           "Cannot insert block template across a mid-line restriction"))))))

(defun djot--template-line-prefix (bol pos eol)
  "Analyze prefix BOL..POS before EOL for template insertion.
Return `(CONT-PREFIX NEED-SPACE QDEPTH)' when BOL..POS has only
whitespace and valid Djot `>' quote markers, or nil otherwise."
  (let ((p bol)
        (qdepth 0)
        (last-gt nil)
        (ok t))
    (while (and ok (< p pos))
      (let ((ch (char-after p)))
        (cond
         ((memq ch '(?\s ?\t))
          (setq p (1+ p) last-gt nil))
         ((and (djot--quote-marker-at-p p)
               (or (< (1+ p) pos) (= pos eol)
                   (and (< (1+ p) eol)
                        (djot--hspace-p (char-after (1+ p))))))
          (setq qdepth (1+ qdepth) p (1+ p) last-gt t))
         (t (setq ok nil)))))
    (when ok
      (let ((before (buffer-substring-no-properties bol pos)))
        (list (if last-gt (concat before " ") before) last-gt qdepth)))))

(defun djot--template-container-info (pos)
  "Inspect line prefix before POS on its physical line.
Return `(CONT-PREFIX NEED-SPACE QDEPTH AT-START)' where AT-START is t for
quote/whitespace prefixes, `after-opener' when ending at a list/footnote
opener, or nil when non-prefix prose precedes POS."
  (save-excursion
    (goto-char pos)
    (let ((bol (line-beginning-position))
          (eol (djot--logical-eol)))
      (if-let* ((info (djot--template-line-prefix bol pos eol)))
          (list (car info) (cadr info) (nth 2 info) t)
        (let* ((before (buffer-substring-no-properties bol pos))
               (len (length before))
               (cont (djot--block-cont-prefix before))
               (pref-end (djot--container-prefix-end before len))
               (qdepth 0))
          (dotimes (i pref-end)
            (when (eq (aref cont i) ?>)
              (setq qdepth (1+ qdepth))))
          (list (substring cont 0 pref-end)
                nil
                qdepth
                (and (= pref-end len) 'after-opener)))))))

(defun djot--template-blank-line (prefix qdepth)
  "Return blank separator line for container PREFIX at quote depth QDEPTH."
  (if (> qdepth 0) (string-trim-right prefix) ""))

(defun djot--comment-quote-prefix-info (line qdepth &optional start)
  "Match up to QDEPTH leading `>' quote markers in LINE from START.
Return `(END-INDEX . MATCHED-COUNT)'."
  (let ((len (length line))
        (i (or start 0))
        (n 0)
        (done nil))
    (while (and (not done) (< n qdepth) (< i len))
      (let ((beg i))
        (while (and (< i len) (djot--hspace-p (aref line i)))
          (setq i (1+ i)))
        (if (and (< i len) (eq (aref line i) ?>)
                 (or (= (1+ i) len)
                     (djot--hspace-p (aref line (1+ i)))))
            (progn
              (setq i (1+ i) n (1+ n))
              (cond
               ((>= i len))
               ((eq (aref line i) ?\s)
                (setq i (1+ i)))
               ((eq (aref line i) ?\t)
                (let ((q (1+ i)))
                  (while (and (< q len) (djot--hspace-p (aref line q)))
                    (setq q (1+ q)))
                  (setq i (if (= q len) len (1+ i)))))))
          (setq i beg done t))))
    (cons i n)))

(defun djot--comment-quote-prefix-end (line qdepth)
  "Return index in LINE past up to QDEPTH leading Djot `>' quote markers."
  (car (djot--comment-quote-prefix-info line qdepth)))

(defun djot--line-blank-in-container-p (pos qdepth)
  "Return non-nil if physical line at POS is blank within QDEPTH."
  (save-excursion
    (goto-char pos)
    (let* ((ln (buffer-substring-no-properties
                (line-beginning-position) (djot--logical-eol)))
           (q (djot--comment-quote-prefix-end ln qdepth)))
      (string-match-p "\\`[ \t]*\\'" (substring ln q)))))

(defun djot--prev-line-nonblank-p (pos qdepth)
  "Return non-nil if the preceding line before POS is non-blank in QDEPTH."
  (save-excursion
    (goto-char pos)
    (let ((bol (line-beginning-position)))
      (when (> bol (point-min))
        (goto-char (1- bol))
        (not (djot--line-blank-in-container-p (point) qdepth))))))

(defun djot--next-line-nonblank-p (pos qdepth)
  "Return non-nil if the following line after POS is non-blank in QDEPTH."
  (save-excursion
    (goto-char pos)
    (forward-line 1)
    (when (and (bolp) (< (point) (point-max)))
      (not (djot--line-blank-in-container-p (point) qdepth)))))

(defun djot--prefix-wrapped-lines (text nl prefix qdepth)
  "Re-prefix continuation lines of TEXT separated by NL for PREFIX/QDEPTH."
  (let* ((trail (cond
                 ((string-suffix-p "\r\n" text) "\r\n")
                 ((string-suffix-p "\n" text) "\n")
                 (t "")))
         (core (if (string-empty-p trail)
                   text
                 (substring text 0 (- (length trail)))))
         (lines (split-string core "\r?\n"))
         (plen (length prefix))
         (first (car lines))
         (rest (cdr lines)))
    (concat
     (if (null rest)
         first
       (mapconcat
        #'identity
        (cons first
              (mapcar
               (lambda (ln)
                 (cond
                  ((> qdepth 0)
                   (let ((q (djot--comment-quote-prefix-end ln qdepth)))
                     (if (string-match-p "\\`[ \t]*\\'" (substring ln q))
                         (djot--template-blank-line prefix qdepth)
                       (concat prefix (substring ln q)))))
                  ((and (> plen 0) (not (string-empty-p ln)))
                   (let ((i 0)
                         (lim (min plen (length ln))))
                     (while (and (< i lim) (djot--hspace-p (aref ln i)))
                       (setq i (1+ i)))
                     (if (string-match-p "\\`[ \t]*\\'" ln)
                         ""
                       (concat prefix (substring ln i)))))
                  (t ln)))
               rest))
        nl))
     trail)))

(defun djot--insert-fenced-template (fence-char make-opener)
  "Insert a fenced block using FENCE-CHAR and MAKE-OPENER, or wrap region.
MAKE-OPENER receives the fence string and returns the opening header line."
  (if-let* ((bounds (djot--active-region-bounds)))
      (let* ((beg (djot--snap-crlf-pos (car bounds) t))
             (end (djot--snap-crlf-pos (cdr bounds) nil)))
        (when (>= beg end)
          (user-error "Cannot wrap empty selection in fenced block"))
        (djot--check-narrowed-block-bounds beg end)
        (let* ((raw-body (buffer-substring-no-properties beg end))
               (nl (if (string-search "\r\n" raw-body)
                       "\r\n"
                     (djot--template-newline beg)))
               (info (djot--template-container-info beg))
               (prefix (car info))
               (need-space (cadr info))
               (qdepth (nth 2 info))
               (at-start (nth 3 info))
               (body (djot--prefix-wrapped-lines raw-body nl prefix qdepth))
               (fence (make-string
                       (max 3 (1+ (djot--max-char-run body fence-char)))
                       fence-char))
               (blank (djot--template-blank-line prefix qdepth))
               (need-lead-blank
                (or (null at-start)
                    (and (eq at-start t)
                         (djot--prev-line-nonblank-p beg qdepth))))
               (open-prefix
                (cond
                 ((null at-start) (concat nl blank nl prefix))
                 (need-lead-blank (concat blank nl prefix))
                 (need-space " ")
                 (t "")))
               (open-str (concat open-prefix
                                 (funcall make-opener fence)
                                 nl prefix))
               (end-bol (save-excursion (goto-char end) (bolp)))
               (end-eob (save-excursion (goto-char end) (eobp)))
               (end-mid (save-excursion
                          (goto-char end)
                          (and (not (bolp)) (< end (djot--logical-eol)))))
               (need-mid (not end-bol))
               (close-str (concat (if need-mid nl "")
                                  prefix fence
                                  (cond
                                   ((and end-bol (not end-eob)) nl)
                                   (end-mid (concat nl prefix))
                                   (t "")))))
          (atomic-change-group
            (goto-char end)
            (insert close-str)
            (goto-char beg)
            (delete-region beg end)
            (insert open-str body))
          (deactivate-mark)
          (goto-char (+ beg (length open-str)))))
    (let ((pt (djot--snap-crlf-pos (point) nil)))
      (goto-char pt)
      (djot--check-narrowed-block-bounds pt pt)
      (let* ((eol (djot--logical-eol))
             (nl (djot--template-newline pt))
             (info (djot--template-container-info pt))
             (prefix (car info))
             (need-space (cadr info))
             (qdepth (nth 2 info))
             (at-start (nth 3 info))
             (blank (djot--template-blank-line prefix qdepth))
             (lead (cond
                    ((null at-start) (concat nl blank nl prefix))
                    ((and (eq at-start t)
                          (djot--prev-line-nonblank-p pt qdepth))
                     (concat blank nl prefix))
                    (need-space " ")
                    (t "")))
             (fence (make-string 3 fence-char))
             (need-trail (< pt eol))
             body-pos)
        (atomic-change-group
          (insert lead (funcall make-opener fence) nl prefix)
          (setq body-pos (point))
          (insert nl prefix fence)
          (when need-trail (insert nl prefix)))
        (goto-char body-pos)))))

(defun djot-insert-code-block (&optional lang)
  "Insert a Djot fenced code block for optional LANG, or wrap the region."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (list (completing-read
            "Code language (optional): "
            (djot--code-block-language-names)
            nil nil))))
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((lang (string-trim (or lang ""))))
      (when (and (not (string-empty-p lang))
                 (string-match-p "[ \t\r\n`]" lang))
        (user-error "Invalid Djot code block language: %s" lang))
      (djot--insert-fenced-template
       ?\` (lambda (fence) (concat fence lang))))))

(defun djot--insert-div-template (&optional class)
  "Insert a Djot fenced div with optional CLASS, or wrap the active region."
  (save-match-data
    (let ((cls (string-trim (or class ""))))
      (when (and (not (string-empty-p cls))
                 (not (string-match-p "\\`[A-Za-z0-9_:-]+\\'" cls)))
        (user-error "Invalid Djot div class: %s" cls))
      (djot--insert-fenced-template
       ?: (lambda (fence)
            (if (string-empty-p cls) fence (concat fence " " cls)))))))

(defun djot--quote-region-lines (core nl prefix qdepth)
  "Quote lines of CORE separated by NL inside container PREFIX/QDEPTH."
  (let* ((lines (split-string core "\r?\n"))
         (plen (length prefix))
         (first (car lines))
         (rest (cdr lines))
         (fmt-rest
          (lambda (ln)
            (let ((inner
                   (cond
                    ((> qdepth 0)
                     (substring ln (djot--comment-quote-prefix-end
                                    ln qdepth)))
                    ((> plen 0)
                     (let ((i 0)
                           (lim (min plen (length ln))))
                       (while (and (< i lim) (djot--hspace-p (aref ln i)))
                         (setq i (1+ i)))
                       (substring ln i)))
                    (t ln))))
              (if (string-match-p "\\`[ \t]*\\'" inner)
                  (concat prefix ">")
                (concat prefix "> " inner)))))
         (first-q (if (string-match-p "\\`[ \t]*\\'" first)
                      ">"
                    (concat "> " first))))
    (mapconcat #'identity (cons first-q (mapcar fmt-rest rest)) nl)))

(defun djot--insert-quote-template ()
  "Insert a Djot blockquote prefix or quote every line in the active region."
  (save-match-data
    (if-let* ((bounds (djot--active-region-bounds)))
        (let* ((beg (djot--snap-crlf-pos (car bounds) t))
               (end (djot--snap-crlf-pos (cdr bounds) nil)))
          (when (>= beg end)
            (user-error "Cannot quote empty selection"))
          (djot--check-narrowed-block-bounds beg end)
          (let* ((text (buffer-substring-no-properties beg end))
                 (trail-nl (cond
                            ((string-suffix-p "\r\n" text) "\r\n")
                            ((string-suffix-p "\n" text) "\n")))
                 (core (if trail-nl
                           (substring text 0 (- (length trail-nl)))
                         text))
                 (nl (if (string-search "\r\n" text)
                         "\r\n"
                       (or trail-nl (djot--template-newline beg))))
                 (info (djot--template-container-info beg))
                 (prefix (car info))
                 (need-space (cadr info))
                 (qdepth (nth 2 info))
                 (at-start (nth 3 info))
                 (blank (djot--template-blank-line prefix qdepth))
                 (need-lead-blank
                  (or (null at-start)
                      (and (eq at-start t)
                           (djot--prev-line-nonblank-p beg qdepth))))
                 (lead (cond
                        ((null at-start) (concat nl blank nl prefix))
                        (need-lead-blank (concat blank nl prefix))
                        (need-space " ")
                        (t "")))
                 (end-bol (save-excursion (goto-char end) (bolp)))
                 (end-eob (save-excursion (goto-char end) (eobp)))
                 (end-mid (save-excursion
                            (goto-char end)
                            (and (not (bolp)) (< end (djot--logical-eol)))))
                 (next-nonblank (and (not end-mid) (not end-eob)
                                     (if end-bol
                                         (not (djot--line-blank-in-container-p
                                               end qdepth))
                                       (djot--next-line-nonblank-p
                                        end qdepth))))
                 (tail (cond
                        (end-mid (concat nl blank nl prefix))
                        ((and trail-nl next-nonblank)
                         (concat trail-nl blank nl))
                        (trail-nl trail-nl)
                        (next-nonblank (concat nl blank nl))
                        (t "")))
                 (quoted (concat lead
                                 (djot--quote-region-lines
                                  core nl prefix qdepth)
                                 tail)))
            (atomic-change-group
              (goto-char beg)
              (delete-region beg end)
              (insert quoted))
            (deactivate-mark)
            (goto-char (+ beg (length lead)))))
      (let ((pt (djot--snap-crlf-pos (point) nil)))
        (goto-char pt)
        (djot--check-narrowed-block-bounds pt pt)
        (let* ((eol (djot--logical-eol))
               (nl (djot--template-newline pt))
               (info (djot--template-container-info pt))
               (prefix (car info))
               (need-space (cadr info))
               (qdepth (nth 2 info))
               (at-start (nth 3 info))
               (blank (djot--template-blank-line prefix qdepth))
               (lead (cond
                      ((null at-start) (concat nl blank nl prefix "> "))
                      ((and (eq at-start t)
                            (djot--prev-line-nonblank-p pt qdepth))
                       (concat blank nl prefix "> "))
                      (need-space " > ")
                      (t "> ")))
               (need-trail (< pt eol))
               qpos)
          (atomic-change-group
            (insert lead)
            (setq qpos (point))
            (when need-trail
              (insert nl blank nl prefix)))
          (goto-char qpos))))))

(defun djot--comment-advance-steps (line rules &optional cont)
  "Advance LINE past container RULES, adding markers when CONT is non-nil.
Return `(FINAL-LINE . CONTENT-INDEX)'."
  (let ((ln line)
        (pos 0))
    (dolist (step rules)
      (if (eq step 'blockquote)
          (pcase-let* ((`(,end . ,matched)
                        (djot--comment-quote-prefix-info ln 1 pos)))
            (if (> matched 0)
                (setq pos end)
              (if cont
                  (setq ln (concat (substring ln 0 pos) "> "
                                   (substring ln pos))
                        pos (+ pos 2))
                (setq pos end))))
        (let ((have 0))
          (while (and (< have step)
                      (< pos (length ln))
                      (djot--hspace-p (aref ln pos)))
            (setq have (1+ have) pos (1+ pos)))
          (when (and cont (< have step))
            (let ((pad (make-string (- step have) ?\s)))
              (setq ln (concat (substring ln 0 pos) pad (substring ln pos))
                    pos (+ pos (- step have))))))))
    (cons ln pos)))

(defun djot--comment-wrap-chunk
    (lines standalone nl &optional qdepth steps first-has-prefix)
  "Wrap non-blank LINES into a valid Djot `{% ... %}' comment using NL.
When STANDALONE is non-nil and LINES has multiple lines, indent
continuation lines past QDEPTH/STEPS container prefixes so Djot parses the
block as a comment.  FIRST-HAS-PREFIX is non-nil when the first line still
carries its enclosing container prefix."
  (let* ((first (car lines))
         (rest (cdr lines))
         (qd (or qdepth 0))
         (st (or steps (make-list qd 'blockquote)))
         (fpair (if (and standalone first-has-prefix)
                    (djot--comment-advance-steps first st t)
                  (cons first 0)))
         (fline (car fpair))
         (qend (cdr fpair))
         (split qend)
         (head (progn
                 (when (and standalone
                            (string-match "[ \t]+" fline qend)
                            (= (match-beginning 0) qend))
                   (setq split (match-end 0)))
                 (concat (substring fline 0 split)
                         "{% "
                         (substring fline split)))))
    (if (null rest)
        (concat head " %}")
      (let ((body (if standalone
                      (mapcar
                       (lambda (ln)
                         (let* ((pair (djot--comment-advance-steps ln st t))
                                (s (car pair))
                                (q (cdr pair)))
                           (concat (substring s 0 q) "  " (substring s q))))
                       rest)
                    rest)))
        (concat (mapconcat #'identity (cons head body) nl) " %}")))))

(defun djot--comment-chunk-hits-div-closer-p (lines min-div &optional qdepth)
  "Return non-nil if continuation LINES closes an enclosing div of MIN-DIV.
Optional QDEPTH gives the enclosing blockquote depth to skip per line."
  (when (and min-div (cdr lines))
    (let ((inner 0)
          (qd (or qdepth 0))
          (hit nil))
      (dolist (ln (cdr lines))
        (unless hit
          (let* ((q (djot--comment-quote-prefix-end ln qd))
                 (m (djot--div-fence-match ln q)))
            (when m
              (if (string-empty-p (nth 1 m))
                  (if (> inner 0)
                      (setq inner (1- inner))
                    (when (>= (car m) min-div)
                      (setq hit t)))
                (setq inner (1+ inner)))))))
      hit)))

(defun djot--insert-comment-template ()
  "Insert a Djot comment block or wrap the active region in `{% ... %}'."
  (if-let* ((bounds (djot--active-region-bounds)))
      (let* ((beg (djot--snap-crlf-pos (car bounds) t))
             (end (djot--snap-crlf-pos (cdr bounds) nil)))
        (when (>= beg end)
          (user-error "Cannot wrap empty selection in comment"))
        (let ((text (buffer-substring-no-properties beg end)))
          (when (string-match-p "[%}]" text)
            (user-error "Djot comments cannot contain `%%' or `}'"))
          (if (not (string-search "\n" text))
              (progn
                (atomic-change-group
                  (goto-char end)
                  (insert " %}")
                  (goto-char beg)
                  (insert "{% "))
                (deactivate-mark)
                (goto-char (+ beg 3)))
            (let* ((trail-nl (cond
                              ((string-suffix-p "\r\n" text) "\r\n")
                              ((string-suffix-p "\n" text) "\n")))
                   (core (if trail-nl
                             (substring text 0 (- (length trail-nl)))
                           text))
                   (nl (if (string-search "\r\n" core)
                           "\r\n"
                         (or trail-nl (djot--template-newline beg))))
                   (wctx
                    (save-restriction
                      (widen)
                      (save-excursion
                        (goto-char beg)
                        (let* ((cinfo (djot--template-container-info beg))
                               (b-ok (and (not (cadr cinfo)) (nth 3 cinfo)))
                               (path (djot-source-path-at-point))
                               (steps (djot--container-attr-steps path nil beg))
                               (qd (cl-count 'blockquote steps))
                               (in-head nil)
                               (min-div nil))
                          (dolist (entry path)
                            (pcase (plist-get entry :type)
                              ('heading (setq in-head t))
                              ('div
                               (save-excursion
                                 (goto-char (plist-get entry :beg))
                                 (when-let* ((m (djot--div-fence-match
                                                 (buffer-substring-no-properties
                                                  (point)
                                                  (djot--logical-eol)))))
                                   (setq min-div
                                         (if min-div
                                             (min min-div (car m))
                                           (car m))))))))
                          (goto-char end)
                          (let ((e-ok
                                 (or trail-nl
                                     (let ((eol (djot--logical-eol)))
                                       (or (>= end eol)
                                           (string-match-p
                                            "\\`[ \t]*\\'"
                                            (buffer-substring-no-properties
                                             end eol)))))))
                            (list b-ok e-ok qd steps in-head min-div
                                  (djot--quote-depth-before beg)))))))
                   (bol-ok (nth 0 wctx))
                   (eol-ok (nth 1 wctx))
                   (qdepth (nth 2 wctx))
                   (steps (nth 3 wctx))
                   (in-heading (nth 4 wctx))
                   (min-div (nth 5 wctx))
                   (split-qdepth (nth 6 wctx))
                   (lines (split-string core "\r?\n"))
                   (first-chunk t)
                   (wrapped-any nil)
                   out chunk)
              (dolist (ln lines)
                (let ((q (djot--comment-quote-prefix-end ln split-qdepth)))
                  (if (string-match-p "\\`[ \t]*\\'" (substring ln q))
                      (progn
                        (when chunk
                          (let ((rev (nreverse chunk)))
                            (when (djot--comment-chunk-hits-div-closer-p
                                   rev min-div split-qdepth)
                              (user-error
                               "Comment cannot span a closing div fence"))
                            (push (djot--comment-wrap-chunk
                                   rev
                                   (and (not in-heading)
                                        (or (not first-chunk)
                                            (and bol-ok eol-ok)))
                                   nl qdepth steps (not first-chunk))
                                  out))
                          (setq chunk nil first-chunk nil wrapped-any t))
                        (push ln out))
                    (push ln chunk))))
              (when chunk
                (let ((rev (nreverse chunk)))
                  (when (djot--comment-chunk-hits-div-closer-p
                         rev min-div split-qdepth)
                    (user-error "Comment cannot span a closing div fence"))
                  (if in-heading
                      (dolist (line rev)
                        (push (djot--comment-wrap-chunk
                               (list line) nil nl qdepth steps nil)
                              out))
                    (push (djot--comment-wrap-chunk
                           rev
                           (and (not in-heading)
                                (or (not first-chunk) (and bol-ok eol-ok)))
                           nl qdepth steps (not first-chunk))
                          out)))
                (setq wrapped-any t))
              (unless wrapped-any
                (user-error "Comment cannot wrap blank lines"))
              (let ((wrapped (concat (mapconcat #'identity (nreverse out) nl)
                                     (or trail-nl ""))))
                (atomic-change-group
                  (goto-char beg)
                  (delete-region beg end)
                  (insert wrapped))
                (deactivate-mark)
                (goto-char beg)
                (search-forward "{% " (+ beg (length wrapped)) t))))))
    (let (pos)
      (atomic-change-group
        (insert "{% ")
        (setq pos (point))
        (insert " %}"))
      (goto-char pos))))

(defun djot--insert-table-template ()
  "Insert a two-column Djot pipe table skeleton at point."
  (when (djot--active-region-bounds)
    (user-error "Table template cannot wrap a region"))
  (let ((pt (djot--snap-crlf-pos (point) nil)))
    (goto-char pt)
    (djot--check-narrowed-block-bounds pt pt)
    (let* ((eol (djot--logical-eol))
           (nl (djot--template-newline pt))
           (info (djot--template-container-info pt))
           (prefix (car info))
           (need-space (cadr info))
           (qdepth (nth 2 info))
           (at-start (nth 3 info))
           (blank (djot--template-blank-line prefix qdepth))
           (lead (cond
                  ((null at-start) (concat nl blank nl prefix))
                  ((and (eq at-start t)
                        (djot--prev-line-nonblank-p pt qdepth))
                   (concat blank nl prefix))
                  (need-space " ")
                  (t "")))
           (need-trail (< pt eol))
           (next-nonblank (and (not need-trail)
                               (djot--next-line-nonblank-p pt qdepth)))
           pos)
      (atomic-change-group
        (insert lead "| ")
        (setq pos (point))
        (insert "Column 1 | Column 2 |" nl
                prefix "|----------|----------|" nl
                prefix "|          |          |")
        (cond
         (need-trail (insert nl blank nl prefix))
         (next-nonblank (insert nl blank))))
      (goto-char pos))))

(defun djot-insert-structure-template (&optional type extra)
  "Insert a Djot block structure template or wrap the active region.
TYPE is a template name or key from `djot-structure-template-alist'.
EXTRA supplies an optional language or div class without prompting."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (let* ((spec
            (cond
             ((null type)
              (unless djot-structure-template-alist
                (user-error "No Djot structure templates configured"))
              (let* ((prompt
                      (concat "Template ("
                              (mapconcat
                               (lambda (e)
                                 (format "[%c]%s" (car e) (nth 1 e)))
                               djot-structure-template-alist " ")
                              "): "))
                     (ch (read-char-choice
                          prompt
                          (mapcar #'car djot-structure-template-alist))))
                (nth 1 (assq ch djot-structure-template-alist))))
             ((characterp type)
              (nth 1 (assq type djot-structure-template-alist)))
             (t type))))
      (pcase spec
        ("code"
         (if (and (null extra) (called-interactively-p 'any))
             (call-interactively #'djot-insert-code-block)
           (djot-insert-code-block (or extra ""))))
        ("html"
         (djot-insert-code-block "=html"))
        ("div"
         (let ((cls (or extra
                        (and (called-interactively-p 'any)
                             (read-string "Div class (optional): "))
                        "")))
           (djot--insert-div-template cls)))
        ("quote" (djot--insert-quote-template))
        ("comment" (djot--insert-comment-template))
        ("table" (djot--insert-table-template))
        (_ (user-error
            "Unknown Djot structure template: %s"
            (or spec (if (characterp type) (char-to-string type) type))))))))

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

(defun djot--fill-split-hardbreaks (lines &optional trailing-nl)
  "Split logical LINES into hardbreak-delimited segments of (LINES . TAIL).
When TRAILING-NL is non-nil, also preserve trailing spaced hardbreaks on
the final line."
  (let (segments cur)
    (while lines
      (let ((line (pop lines)))
        (if (and (or lines trailing-nl) (djot--fill-hardbreak-p line))
            ;; Keep spaced trailing backslash attached after refilling so
            ;; filling never strands a lone `\' on its own line.
            (let ((tail nil))
              (when (string-match "\\([ \t]+\\\\\\(?:\\\\\\\\\\)*[ \t]*\\)\\'"
                                  line)
                (setq tail (match-string 1 line)
                      line (substring line 0 (match-beginning 1))))
              (push line cur)
              (push (cons (nreverse cur) tail) segments)
              (setq cur nil))
          (push line cur))))
    (when cur
      (push (cons (nreverse cur) nil) segments))
    (nreverse segments)))

(defun djot--fill-close-paren (text start end)
  "Find exclusive end past matching `)' from `(' at START up to END in TEXT."
  (let ((i (1+ start))
        (depth 1)
        (len (min end (length text))))
    (while (and (< i len) (> depth 0))
      (let ((ch (aref text i)))
        (cond
         ((eq ch ?\\) (setq i (+ i 2)))
         ((eq ch ?\() (setq depth (1+ depth) i (1+ i)))
         ((eq ch ?\)) (setq depth (1- depth) i (1+ i)))
         (t (setq i (1+ i))))))
    (and (zerop depth) i)))

(defun djot--fill-close-bracket (text start end)
  "Find exclusive end past matching `]' from `[' at START up to END in TEXT."
  (let ((i (1+ start))
        (depth 1)
        (len (min end (length text))))
    (while (and (< i len) (> depth 0))
      (let ((ch (aref text i)))
        (cond
         ((eq ch ?\\) (setq i (+ i 2)))
         ((eq ch ?\[) (setq depth (1+ depth) i (1+ i)))
         ((eq ch ?\]) (setq depth (1- depth) i (1+ i)))
         (t (setq i (1+ i))))))
    (and (zerop depth) i)))

(defun djot--fill-inline-attr-start (kind text inner-end end)
  "Return start index of trailing `{...}' attrs for KIND inside TEXT.
INNER-END ends the inline body and END bounds the span."
  (when (and inner-end (< (1+ inner-end) end))
    (let ((p (cond
              ((memq kind '(mark insert delete)) (+ inner-end 2))
              ((memq kind '(link image))
               (let ((after (1+ inner-end)))
                 (cond
                  ((>= after end) end)
                  ((eq (aref text after) ?\()
                   (or (djot--fill-close-paren text after end) end))
                  ((eq (aref text after) ?\[)
                   (or (djot--fill-close-bracket text after end) end))
                  (t after))))
              ((and (< (1+ inner-end) end)
                    (eq (aref text (1+ inner-end)) ?\}))
               (+ inner-end 2))
              (t (1+ inner-end)))))
      (and p (< p end) (eq (aref text p) ?\{) p))))

(defun djot--fill-protect-spans (text trailing-nl)
  "Return sorted disjoint `(BEG END REPL)' spans to protect while filling TEXT.
TRAILING-NL marks whether TEXT ends at a physical line break."
  (save-match-data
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
                           (push (list beg end
                                       (replace-regexp-in-string
                                        "\r?\n" " " orig t t))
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
                                       (dend (djot--fill-close-paren
                                              text dbeg end)))
                             (let* ((dorig (substring text dbeg dend))
                                    (drepl (replace-regexp-in-string
                                            "\r?\n" "" dorig t t)))
                               (when (or (not (equal drepl dorig))
                                         (string-match-p "[ \t]" dorig))
                                 (push (list dbeg dend drepl) raw)))))
                         (when-let* ((abeg (djot--fill-inline-attr-start
                                            kind text iend end)))
                           (let ((aorig (substring text abeg end)))
                             (when (string-match-p "[ \t\r\n]" aorig)
                               (push (list abeg end
                                           (replace-regexp-in-string
                                            "\r?\n" " " aorig t t))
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
                  (lambda (a b) (< (car a) (car b))))))))))

(defun djot--fill-segment (lines first-prefix cont-prefix justify opts)
  "Fill one logical segment LINES with FIRST-PREFIX and CONT-PREFIX.
JUSTIFY is passed to `fill-region-as-paragraph'.  OPTS carries
`(FILL-COL SEDS WORD-WRAP KINSOKU NOBREAK TAB-W DIV-P TRAIL-P)'."
  (pcase-let* ((`(,fill-col ,seds ,word-wrap ,kinsoku ,nobreak
                             ,tab-w ,div-p ,trail-p)
                opts)
               (prefix-w (let ((tab-width tab-w)) (string-width cont-prefix)))
               (body-col (max 1 (- fill-col prefix-w)))
               (raw-text (mapconcat #'identity lines "\n"))
               (spans (djot--fill-protect-spans raw-text trail-p)))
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
                                    'djot--fill-id id)))))))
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
          (insert (substring new-text pre (- nlen suf))))))))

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
                     (segments (djot--fill-split-hardbreaks
                                logical-lines trail-nl))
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
                                 has-div
                                 trail-nl))
                     (first-seg t)
                     (rendered nil))
          (dolist (seg segments)
            (let ((filled (djot--fill-segment
                           (car seg)
                           (if first-seg first-prefix cont-prefix)
                           cont-prefix justify opts)))
              (unless (equal nl "\n")
                (setq filled (replace-regexp-in-string
                              "\n" nl filled t t)))
              (push (if (cdr seg) (concat filled (cdr seg)) filled) rendered)
              (setq first-seg nil)))
          (djot--fill-replace
           p-bol end (mapconcat #'identity (nreverse rendered) nl))))
      t)))

;;;; List structure and indentation commands

(defun djot--list-path-scan (probe allow-inline-code)
  "Scan `djot-source-path-at-point' at PROBE for list context.
Return `(LIST ITEM QDEPTH)' or nil when blocked or not in a list item.
Ignore inline code spans unless ALLOW-INLINE-CODE is non-nil."
  (let* ((blocked nil)
         (qdepth 0)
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
    (unless blocked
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
                  item entry)))))
      (and (not blocked) item (list item-list item qdepth)))))

(defun djot--innermost-list-context (&optional allow-inline-code)
  "Return (LIST ITEM QDEPTH) for the innermost list item at point, or nil.
Return nil inside code or raw blocks (and inside inline code unless
ALLOW-INLINE-CODE is non-nil)."
  (let* ((bol (line-beginning-position))
         (leol (djot--logical-eol))
         (lprobe (djot--line-probe-pos bol leol))
         (probe (if (<= (point) lprobe) lprobe (djot--point-probe t)))
         (res (djot--list-path-scan probe allow-inline-code)))
    (unless (or res (<= probe bol))
      (let ((alt (save-excursion
                   (goto-char probe)
                   (skip-chars-backward " \t" bol)
                   (max bol (1- (point))))))
        (when (< alt probe)
          (setq res (djot--list-path-scan alt allow-inline-code)))))
    (and res (car res) res)))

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
        (let ((pt-mark (copy-marker (point)))
              (orig-bol (line-beginning-position)))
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
                (goto-char pt-mark)
                (when (< (point) orig-bol)
                  (goto-char orig-bol)))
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
Preserve at least ITEM-COL columns of indentation when DELTA is negative."
  (djot--map-list-item-lines
   beg-bol end-eol qdepth
   (lambda (leol)
     (let ((p0 (point)))
       (skip-chars-forward " \t" leol)
       (when (< (point) leol)
         (if (> delta 0)
             (insert (make-string delta ?\s))
           (let* ((w (- (point) p0))
                  (drop (min (- delta) (max 0 (- w item-col)))))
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
                          (when-let* ((wctx (djot--list-path-scan probe t)))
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
                       :fence-char (or (nth 0 fence) ?\`)
                       :fence-len (or (nth 1 fence) 3)
                       :close-len (and close-beg (- close-end close-beg))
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
                (goto-char open)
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

;;;; Inline image previews

(defvar djot--inline-image-buffers nil
  "Live buffers with local inline image previews enabled.")

(defvar-local djot--inline-images-active nil
  "Non-nil when inline local image overlays are active in this buffer.")

(defvar-local djot--image-refresh-timer nil
  "Idle timer coalescing local inline image refreshes after edits.")

(defvar-local djot--image-pending-beg nil
  "Reusable start marker for the pending inline image refresh range.")

(defvar-local djot--image-pending-end nil
  "Reusable end marker for the pending inline image refresh range.")

(defvar-local djot--image-pending-full nil
  "Non-nil when the next pending inline image refresh should scan all text.")

(defun djot--image-graphic-window (&optional buf)
  "Return a visible graphical window displaying BUF, or nil."
  (let (found)
    (dolist (win (get-buffer-window-list (or buf (current-buffer)) nil t) found)
      (when (and (not found) (display-graphic-p (window-frame win)))
        (setq found win)))))

(defun djot--image-graphic-p (&optional buf)
  "Return non-nil when BUF can display images on a graphical frame."
  (or (not (null (djot--image-graphic-window buf)))
      (display-graphic-p)))

(defun djot--image-overlays-in (beg end)
  "Return `djot-image' overlays overlapping BEG..END."
  (let (result)
    (dolist (ov (overlays-in beg end))
      (when (overlay-get ov 'djot-image)
        (push ov result)))
    result))

(defun djot--image-clear (beg end &optional flush strict)
  "Delete `djot-image' overlays overlapping BEG..END.
When FLUSH is non-nil, also clear cached image data via `image-flush'.
When STRICT is non-nil, keep overlays extending outside the restriction."
  (let ((pmin (point-min))
        (pmax (point-max)))
    (dolist (ov (djot--image-overlays-in beg end))
      (when (or (not strict)
                (and (<= pmin (overlay-start ov))
                     (<= (overlay-end ov) pmax)))
        (when (and flush (fboundp 'image-flush))
          (let ((disp (overlay-get ov 'display)))
            (when (and (consp disp) (eq (car disp) 'image))
              (ignore-errors (image-flush disp)))))
        (delete-overlay ov)))))

(defun djot--image-reset-pending ()
  "Cancel any local inline image refresh and clear pending markers."
  (when (and (timerp djot--image-refresh-timer)
             (eq djot--mode-owner (current-buffer)))
    (cancel-timer djot--image-refresh-timer))
  (setq djot--image-refresh-timer nil
        djot--image-pending-full nil)
  (if (and (markerp djot--image-pending-beg)
           (eq (marker-buffer djot--image-pending-beg) (current-buffer)))
      (set-marker djot--image-pending-beg nil)
    (setq djot--image-pending-beg nil))
  (if (and (markerp djot--image-pending-end)
           (eq (marker-buffer djot--image-pending-end) (current-buffer)))
      (set-marker djot--image-pending-end nil)
    (setq djot--image-pending-end nil)))

(defun djot--image-link-table ()
  "Return the document link definition table from cache or Pass 1 parse."
  (save-match-data
    (save-restriction
      (widen)
      (let ((case-fold-search nil))
        (if djot-incremental-mode
            (progn
              (djot--edit-refresh)
              (let ((cache djot--edit-cache))
                (if (and cache
                         (not (eq (djot--cache-refs cache) 'stale-links)))
                    (djot--ctx-links (djot--cache-context cache))
                  (djot--ctx-links
                   (cdr (djot--block-parse
                         (buffer-substring-no-properties
                          (point-min) (point-max))))))))
          (djot--ctx-links
           (cdr (djot--block-parse
                 (buffer-substring-no-properties
                  (point-min) (point-max))))))))))

(defun djot--image-ensure-links (links-cell)
  "Populate and return the document link table in lazy cell LINKS-CELL."
  (unless (car links-cell)
    (setcar links-cell t)
    (setcdr links-cell (djot--image-link-table)))
  (cdr links-cell))

(defun djot--image-doc-targets ()
  "Build a hash table mapping image (BEG . END) positions to resolved `:src'."
  (let ((targets (make-hash-table :test #'equal))
        (pending nil))
    (djot--scan-document
     :on-ref
     (lambda (text smap beg end events)
       (when (and (< beg end) (consp events))
         (let ((ev (car events)))
           (when (or (null ev)
                     (and (eq (car ev) 'start) (eq (cadr ev) 'image)))
             (let ((a (djot--slice-map-pos smap beg))
                   (b (djot--slice-map-end smap text end)))
               (when (and a b (< a b))
                 (push (list (1+ a) (1+ b) events) pending)))))))
     :unused-notes t)
    (dolist (item pending)
      (let ((ev (car (nth 2 item))))
        (when (and (consp ev) (eq (car ev) 'start) (eq (cadr ev) 'image))
          (when-let* ((src (djot--xref-event-url ev)))
            (when (and (stringp src) (not (string-empty-p src)))
              (puthash (cons (nth 0 item) (nth 1 item)) src targets))))))
    targets))

(defun djot--image-block-targets
    (blk-beg blk-end links &optional check-notes)
  "Build `(BEG . END) -> :src' table for images in BLK-BEG..BLK-END.
Resolve reference images against document link table LINKS.  When
CHECK-NOTES is non-nil, prune shadowed footnote definitions and return
`fallback' if an earlier definition inside this block won globally."
  (let* ((case-fold-search nil)
         (targets (make-hash-table :test #'equal))
         (base (1- blk-beg))
         (pending nil)
         (local-locs (and check-notes (make-hash-table :test #'eq)))
         (obs (djot--make-observer
               nil nil
               (and check-notes
                    (lambda (table key source offset)
                      (when (eq table 'footnote-definition)
                        (djot--navigation-record
                         local-locs table key source offset))))
               (lambda (text smap beg end events)
                 (when (and (< beg end) (consp events))
                   (let ((ev (car events)))
                     (when (or (null ev)
                               (and (eq (car ev) 'start)
                                    (eq (cadr ev) 'image)))
                       (let ((a (djot--slice-map-pos smap beg))
                             (b (djot--slice-map-end smap text end)))
                         (when (and a b (< a b))
                           (push (list (+ base 1 a) (+ base 1 b) events)
                                 pending)))))))))
         (parser (djot--edit-parser blk-beg blk-end obs))
         (ctx (djot-parser--ctx parser)))
    (if (and check-notes
             (> (hash-table-count (djot--ctx-footnotes ctx)) 0)
             (not (djot--prune-shadowed-local-notes
                   blk-beg blk-end ctx local-locs)))
        'fallback
      (when links
        (setf (djot--ctx-links ctx) links))
      (while (djot-parser-next parser))
      (djot--navigation-unused-notes parser obs)
      (dolist (item pending)
        (let ((ev (car (nth 2 item))))
          (when (and (consp ev) (eq (car ev) 'start) (eq (cadr ev) 'image))
            (when-let* ((src (djot--xref-event-url ev)))
              (when (and (stringp src) (not (string-empty-p src)))
                (puthash (cons (nth 0 item) (nth 1 item)) src targets))))))
      targets)))

(defun djot--image-doc-target (beg end links-cell doc-cell &optional in-note)
  "Look up resolved image target for BEG..END via LINKS-CELL and DOC-CELL.
When IN-NOTE is non-nil, validate local footnote definitions against
document-wide footnote precedence."
  (if (not djot-incremental-mode)
      (progn
        (unless (car doc-cell)
          (setcar doc-cell t)
          (setcdr doc-cell (djot--image-doc-targets)))
        (when-let* ((table (cdr doc-cell)))
          (gethash (cons beg end) table)))
    (save-restriction
      (widen)
      (when-let* ((block (save-excursion
                           (goto-char beg)
                           (djot-block-at-point)))
                  (bbeg (plist-get block :beg))
                  (bend (plist-get block :end)))
        (let ((by-block (cdr doc-cell)))
          (unless (hash-table-p by-block)
            (setq by-block (make-hash-table :test #'eql))
            (setcar doc-cell 'blocks)
            (setcdr doc-cell by-block))
          (let ((entry (gethash bbeg by-block)))
            (unless (and entry (or (not in-note) (car entry)))
              (let ((tbl (djot--image-block-targets
                          bbeg bend (djot--image-ensure-links links-cell)
                          in-note)))
                (when (eq tbl 'fallback)
                  (setq tbl (djot--image-doc-targets)))
                (setq entry (cons (and in-note t) tbl))
                (puthash bbeg entry by-block)))
            (and (cdr entry) (gethash (cons beg end) (cdr entry)))))))))

(defun djot--image-prior-brace-p (beg end)
  "Return non-nil if BEG..END has `{' with an earlier `{' in this paragraph."
  (save-excursion
    (goto-char beg)
    (when (search-forward "{" end t)
      (goto-char beg)
      (let ((floor (save-restriction
                     (widen)
                     (save-excursion
                       (if (re-search-backward "\n[ \t]*\r?\n" nil t)
                           (match-end 0)
                         (point-min))))))
        (search-backward "{" floor t)))))

(defun djot--image-extract-target
    (beg end close-pos links-cell doc-cell &optional in-note)
  "Return the resolved destination string for image BEG..END at CLOSE-POS.
LINKS-CELL and DOC-CELL lazily cache Pass 1 links and block `:src' targets.
When IN-NOTE is non-nil, delegate to document-wide footnote resolution."
  (let ((suffix-beg (1+ close-pos)))
    (if (and (not in-note)
             (< suffix-beg end)
             (memq (char-after suffix-beg) '(?\( ?\[))
             (not (save-excursion
                    (goto-char beg)
                    (re-search-forward "\n\\|\\\\|" end t)))
             (not (djot--image-prior-brace-p beg end)))
        (let ((str (buffer-substring-no-properties beg end)))
          (pcase (djot--link-extract-suffix
                  'image str 0 (length str) 2 (- close-pos beg))
            (`(inline ,target ,_) target)
            (`(reference ,target ,attrs)
             (if (not target)
                 (djot--image-doc-target beg end links-cell doc-cell nil)
               (let* ((key (djot--normalize-ref target))
                      (table (and (not (string-empty-p key))
                                  (djot--image-ensure-links links-cell)))
                      (entry (and table (gethash key table))))
                 (or (cdr (assoc "src" attrs))
                     (and (consp entry)
                          (or (cdr (assoc "src" (cdr entry)))
                              (and (stringp (car entry))
                                   (car entry))))))))
            (_ (djot--image-doc-target beg end links-cell doc-cell nil))))
      (djot--image-doc-target beg end links-cell doc-cell in-note))))

(defun djot--image-resolve-file (target)
  "Resolve local image TARGET to a readable local file path, or nil.
Skip remote URLs, network shares, TRAMP and inaccessible files."
  ;; Expansion can normalize a double slash or inherit a UNC directory.
  (let ((share "\\`[/\\\\][/\\\\]"))
    (when-let* ((parsed (djot--parse-local-target target t t t))
                (file (car parsed))
                (_ (not (or (string-match-p share (cadr parsed))
                            (string-match-p share file)
                            (file-remote-p file))))
                (default-directory (if (and default-directory
                                            (file-remote-p default-directory))
                                       "/"
                                     default-directory))
                (_ (file-regular-p file))
                (_ (file-readable-p file)))
      file)))

(defun djot--image-max-width ()
  "Return the pixel `:max-width' limit for inline images, or nil."
  (cond
   ((eq djot-inline-image-max-width 'original) nil)
   ((and (integerp djot-inline-image-max-width)
         (> djot-inline-image-max-width 0))
    djot-inline-image-max-width)
   ((null djot-inline-image-max-width)
    (when-let* ((win (djot--image-graphic-window))
                (w (window-body-width win t)))
      (max 100 (- w 32))))
   (t nil)))

(defun djot--image-create (file max-width)
  "Create an image descriptor for local FILE with optional MAX-WIDTH.
Return nil when graphical display or image decoding is unavailable."
  (when (djot--image-graphic-p)
    (condition-case nil
        (if max-width
            (create-image file nil nil :max-width max-width)
          (create-image file))
      (error nil))))

(defun djot--image-in-footnote-p (root rows parent)
  "Return non-nil if PARENT in ROWS under ROOT lies in a footnote."
  (let ((found (eq (djot--srow-type root) 'footnote-definition)))
    (while (and parent (not found))
      (let ((p (aref rows parent)))
        (when (eq (djot--srow-type p) 'footnote-definition)
          (setq found t))
        (setq parent (djot--srow-parent p))))
    found))

(defun djot--image-collect-block (base data start limit acc)
  "Append image rows in source index DATA at BASE touching START..LIMIT to ACC."
  (let* ((root (car data))
         (rows (cdr data))
         (len (length rows))
         (i 0))
    (while (< i len)
      (let ((row (aref rows i)))
        (when (eq (djot--srow-type row) 'image)
          (let ((rbeg (+ base (djot--srow-beg row)))
                (rend (+ base (djot--srow-end row)))
                (close (djot--srow-close-beg row)))
            (when (and close (< rbeg limit) (> rend start))
              (push (list rbeg rend (+ base close)
                          (djot--image-in-footnote-p
                           root rows (djot--srow-parent row)))
                    acc)))))
      (setq i (1+ i))))
  acc)

(defun djot--image-collect-rows (beg end)
  "Return sorted (BEG END CLOSE-POS IN-NOTE) entries for images in BEG..END."
  (let ((acc nil)
        (pmin (point-min))
        (pmax (point-max)))
    (if (not djot-incremental-mode)
        (djot--map-buffer-source-blocks
         beg end
         (lambda (base data)
           (setq acc (djot--image-collect-block base data beg end acc)))
         t)
      ;; Index only top-level blocks that actually contain `![', leaving
      ;; off-screen prose blocks lazy even during a full-buffer refresh.
      (save-excursion
        (save-match-data
          (save-restriction
            (widen)
            (let ((case-fold-search nil))
              (djot--edit-refresh)
              (let* ((blocks (djot--cache-blocks djot--edit-cache))
                     (first (and (< beg end)
                                 (djot--edit-locate blocks (1+ beg)))))
                (when first
                  (let* ((fb (aref blocks (car first)))
                         (scan-pos (max (point-min)
                                        (+ (cdr first)
                                           (djot--block-beg fb))))
                         (last (djot--edit-locate blocks end))
                         (scan-end
                          (if last
                              (let ((lb (aref blocks (car last))))
                                (if (< (+ (cdr last) (djot--block-beg lb))
                                       end)
                                    (+ (cdr last) (djot--block-end lb))
                                  end))
                            (point-max))))
                    (when (< scan-pos scan-end)
                      (goto-char scan-pos)
                      (while (search-forward "![" scan-end t)
                        (let* ((mpos (match-beginning 0))
                               (hit (djot--edit-locate blocks (1+ mpos))))
                          (if (not hit)
                              (goto-char scan-end)
                            (let* ((blk (aref blocks (car hit)))
                                   (bbeg (+ (cdr hit) (djot--block-beg blk)))
                                   (bend (+ (cdr hit) (djot--block-end blk))))
                              (if (< mpos bbeg)
                                  (goto-char (max (1+ mpos) bbeg))
                                (let ((sb (max beg bbeg))
                                      (se (min end bend)))
                                  (when (< sb se)
                                    (djot--map-source-blocks
                                     sb se
                                     (lambda (base data)
                                       (setq acc (djot--image-collect-block
                                                  base data beg end acc))))))
                                (goto-char (max (point) bend))))))))))))))))
    (let ((ordered (nreverse acc))
          (last-end 0)
          result)
      ;; Advance last-end across outermost images before filtering to pmin..pmax
      ;; so an image in alt text never leaks when its parent crosses a boundary.
      (dolist (item ordered)
        (let ((rbeg (nth 0 item))
              (rend (nth 1 item)))
          (when (>= rbeg last-end)
            (setq last-end rend)
            (when (and (<= pmin rbeg) (<= rend pmax))
              (push item result)))))
      (nreverse result))))

(defun djot--image-put (beg end file max-width img)
  "Attach a `djot-image' overlay displaying IMG over BEG..END.
Record FILE and MAX-WIDTH for incremental reuse."
  (let ((ov (make-overlay beg end nil t nil)))
    (overlay-put ov 'djot-image t)
    (overlay-put ov 'djot-image-file file)
    (overlay-put ov 'djot-image-width max-width)
    (overlay-put ov 'display img)
    (overlay-put ov 'evaporate t)
    (overlay-put ov 'help-echo file)
    ov))

(defun djot--image-refresh-range (beg end &optional force)
  "Display inline local images in BEG..END and return the number displayed.
When FORCE is non-nil, recreate existing overlays and flush cached images."
  (if (not (djot--image-graphic-p))
      0
    (save-match-data
      (let* ((pmin (point-min))
             (pmax (point-max))
             (by-span (unless force (make-hash-table :test #'equal)))
             (rows (djot--image-collect-rows beg end))
             (max-width (djot--image-max-width))
             (links-cell (cons nil nil))
             (doc-cell (cons nil nil))
             (count 0)
             (created nil)
             (done nil))
        (if force
            (djot--image-clear beg end t t)
          (dolist (ov (djot--image-overlays-in beg end))
            (let ((s (overlay-start ov))
                  (e (overlay-end ov)))
              (when (and (<= pmin s) (<= e pmax))
                (push ov (gethash (cons s e) by-span))))))
        (unwind-protect
            (progn
              (dolist (row rows)
                (pcase-let* ((`(,rbeg ,rend ,close-pos ,in-note) row)
                             (target (djot--image-extract-target
                                      rbeg rend close-pos links-cell
                                      doc-cell in-note))
                             (file (djot--image-resolve-file target)))
                  (when file
                    (let* ((key (cons rbeg rend))
                           (bucket (and by-span (gethash key by-span)))
                           reused)
                      (dolist (ov bucket)
                        (when (and (not reused)
                                   (equal (overlay-get ov 'djot-image-file)
                                          file)
                                   (equal (overlay-get ov 'djot-image-width)
                                          max-width))
                          (setq reused ov)))
                      (if reused
                          (progn
                            (let ((rest (delq reused bucket)))
                              (if rest
                                  (puthash key rest by-span)
                                (remhash key by-span)))
                            (setq count (1+ count)))
                        (when-let* ((img (djot--image-create file max-width)))
                          (push (djot--image-put
                                 rbeg rend file max-width img)
                                created)
                          (setq count (1+ count))))))))
              (when by-span
                (maphash
                 (lambda (_key ovs)
                   (dolist (stale ovs)
                     (delete-overlay stale)))
                 by-span))
              (setq done t)
              count)
          (unless done
            (dolist (ov created)
              (delete-overlay ov))))))))

(defun djot--image-note-pending (beg end)
  "Expand pending inline image refresh markers to include BEG..END."
  (unless (and (markerp djot--image-pending-beg)
               (eq (marker-buffer djot--image-pending-beg) (current-buffer)))
    (setq djot--image-pending-beg (make-marker)))
  (unless (and (markerp djot--image-pending-end)
               (eq (marker-buffer djot--image-pending-end) (current-buffer)))
    (setq djot--image-pending-end (make-marker))
    (set-marker-insertion-type djot--image-pending-end t))
  (let ((cur-beg (marker-position djot--image-pending-beg))
        (cur-end (marker-position djot--image-pending-end)))
    (set-marker djot--image-pending-beg (if cur-beg (min cur-beg beg) beg))
    (set-marker djot--image-pending-end (if cur-end (max cur-end end) end))))

(defun djot--image-restore-pending (full pbeg pend)
  "Restore pending refresh range from FULL, PBEG and PEND after interruption."
  (if (or full (null pbeg) (null pend))
      (setq djot--image-pending-full t)
    (djot--image-note-pending pbeg pend)))

(defun djot--image-run-pending (buffer)
  "Apply coalesced inline image refreshes in BUFFER."
  (when (and (buffer-live-p buffer)
             (with-current-buffer buffer (derived-mode-p 'djot-mode)))
    (save-match-data
      (with-current-buffer buffer
        (setq djot--image-refresh-timer nil)
        (let ((full djot--image-pending-full)
              (pbeg (djot--local-marker-pos djot--image-pending-beg))
              (pend (djot--local-marker-pos djot--image-pending-end)))
          (djot--image-reset-pending)
          (when djot--inline-images-active
            (if (not (djot--image-graphic-p))
                (djot--image-restore-pending full pbeg pend)
              (let ((done nil))
                (unwind-protect
                    (progn
                      (save-restriction
                        (widen)
                        (if (or full (null pbeg) (null pend))
                            (djot--image-refresh-range (point-min) (point-max))
                          (let ((a (max (point-min) (min pbeg (point-max))))
                                (b (min (point-max) (max pend (point-min)))))
                            (save-excursion
                              (goto-char a)
                              (setq a (line-beginning-position))
                              (goto-char b)
                              (setq b (min (point-max)
                                           (1+ (line-end-position)))))
                            (when (< a b)
                              (djot--image-refresh-range a b)))))
                      (setq done t))
                  (unless done
                    (djot--image-restore-pending full pbeg pend)))))))))))

(defun djot--image-notify-peers (beg end)
  "Schedule inline image refreshes on peers sharing this buffer's text.
BEG and END delimit the edited range in the current buffer."
  (when djot--inline-image-buffers
    (let ((self (current-buffer))
          (base (djot--markup-base-buffer))
          keep)
      (dolist (buf djot--inline-image-buffers)
        (when (and (buffer-live-p buf)
                   (buffer-local-value 'djot--inline-images-active buf))
          (push buf keep)
          (when (and (not (eq buf self))
                     (eq (or (buffer-base-buffer buf) buf) base))
            (with-current-buffer buf
              (unless (eq djot--mode-owner buf)
                (djot--detach-cloned-locals))
              (setq djot--image-pending-full t)
              (ignore beg end)
              (unless (timerp djot--image-refresh-timer)
                (setq djot--image-refresh-timer
                      (run-with-idle-timer
                       0.1 nil #'djot--image-run-pending buf)))))))
      (setq djot--inline-image-buffers (nreverse keep)))))

(defun djot--image-peer-after-change (beg end _old-len)
  "Notify peer Djot buffers showing inline images after BEG..END edits."
  (when djot--inline-image-buffers
    (djot--image-notify-peers beg end)))

(defun djot--image-after-change (beg end _old-len)
  "Schedule an inline image refresh after editing BEG..END."
  (when djot--inline-images-active
    (unless (eq djot--mode-owner (current-buffer))
      (djot--detach-cloned-locals))
    (unless djot--image-pending-full
      (let* ((local
              (and djot-incremental-mode
                   (save-restriction
                     (widen)
                     (djot--edit-provisional-damage beg end))))
             (def-like
              (save-match-data
                (save-restriction
                  (widen)
                  (let ((case-fold-search nil))
                    (save-excursion
                      (goto-char beg)
                      (let ((lbeg (line-beginning-position)))
                        (goto-char end)
                        (let ((lend (line-end-position)))
                          (goto-char lbeg)
                          (search-forward "]:" lend t)))))))))
        (if (and local (not def-like))
            (djot--image-note-pending (car local) (cdr local))
          (setq djot--image-pending-full t))))
    (unless (timerp djot--image-refresh-timer)
      (setq djot--image-refresh-timer
            (run-with-idle-timer
             0.1 nil #'djot--image-run-pending (current-buffer))))))

(defun djot--image-apply-state (enable &optional force)
  "Enable or disable buffer-local inline images according to ENABLE.
When ENABLE is non-nil, refresh visible images (forcing reload when FORCE
is non-nil) and return the number of displayed images."
  (djot--image-reset-pending)
  (if enable
      (progn
        (setq djot--inline-images-active t)
        (cl-pushnew (current-buffer) djot--inline-image-buffers)
        (add-hook 'after-change-functions #'djot--image-after-change nil t)
        (djot--image-refresh-range (point-min) (point-max) force))
    (remove-hook 'after-change-functions #'djot--image-after-change t)
    (setq djot--inline-images-active nil
          djot--inline-image-buffers
          (delq (current-buffer) djot--inline-image-buffers))
    (save-restriction
      (widen)
      (djot--image-clear (point-min) (point-max)))
    0))

(defun djot-toggle-inline-images (&optional arg)
  "Toggle inline display of local Djot images in this buffer.
With positive prefix ARG, enable and refresh inline images (reloading
modified files from disk).  With zero or negative ARG, disable inline
images."
  (interactive "P")
  (unless (derived-mode-p 'djot-mode)
    (user-error "Not in a Djot buffer"))
  (let* ((force (and arg (> (prefix-numeric-value arg) 0)))
         (enable (if arg force (not djot--inline-images-active))))
    (cond
     ((not enable)
      (djot--image-apply-state nil)
      (message "Djot inline images disabled"))
     ((not (djot--image-graphic-p))
      (djot--image-apply-state nil)
      (message "Inline images require a graphical display"))
     (t
      (let ((count (djot--image-apply-state t force)))
        (if (= count 0)
            (message "Djot inline images enabled (no local images found)")
          (message "Djot inline images enabled (%d displayed)"
                   count)))))))

;;;; Context-sensitive dispatch

(defun djot--on-section-heading-p ()
  "Return non-nil if point is on a top-level Djot section heading."
  (let ((pos (djot--point-probe)))
    (save-restriction
      (widen)
      (let ((block (save-excursion (goto-char pos) (djot-block-at-point))))
        (eq (plist-get block :type) 'heading)))))

(defun djot--dispatch-structure (heading-fn table-fn list-fn)
  "Dispatch to HEADING-FN, TABLE-FN or LIST-FN based on context at point."
  (barf-if-buffer-read-only)
  (cond
   ((djot--on-section-heading-p) (funcall heading-fn))
   ((djot--table-row-at-point-p) (funcall table-fn))
   ((djot--innermost-list-context t) (funcall list-fn))
   (t (user-error "Point is not on a Djot heading, list item or table row"))))

(defun djot-move-up ()
  "Move the current Djot section subtree, list item or table row up."
  (interactive "*")
  (djot--dispatch-structure
   #'djot-move-subtree-up #'djot-table-move-row-up #'djot-move-item-up))

(defun djot-move-down ()
  "Move the current Djot section subtree, list item or table row down."
  (interactive "*")
  (djot--dispatch-structure
   #'djot-move-subtree-down #'djot-table-move-row-down #'djot-move-item-down))

(defun djot--meta-lr-key-filter (cmd)
  "Return CMD on a Djot section heading, list item or table row, else nil."
  (when (> (point-max) (point-min))
    (let* ((pos (djot--point-probe))
           (type (save-restriction
                   (widen)
                   (plist-get (save-excursion
                                (goto-char pos)
                                (djot-block-at-point))
                              :type))))
      (cond
       ((eq type 'heading) cmd)
       ((and (memq type '(table blockquote list div footnote-definition))
             (djot--table-row-at-point-p))
        cmd)
       ((and (memq type '(list blockquote div footnote-definition))
             (when-let* ((ctx (djot--innermost-list-context t)))
               (djot--list-item-owns-line-p (cadr ctx))))
        cmd)))))

(defun djot--table-row-key-filter (cmd)
  "Return CMD when point is on a Djot pipe table row, else nil."
  (and (djot--table-row-at-point-p) cmd))

(defun djot-promote-or-dedent (&optional arg)
  "Promote heading, dedent list item, or move table column left at point.
Pass prefix ARG to `djot-promote-heading' on a heading."
  (interactive "*P")
  (djot--dispatch-structure
   (lambda () (djot-promote-heading arg))
   #'djot-table-move-column-left
   #'djot-dedent-item))

(defun djot-demote-or-indent (&optional arg)
  "Demote heading, indent list item, or move table column right at point.
Pass prefix ARG to `djot-demote-heading' on a heading."
  (interactive "*P")
  (djot--dispatch-structure
   (lambda () (djot-demote-heading arg))
   #'djot-table-move-column-right
   #'djot-indent-item))

(defun djot-promote-subtree-or-dedent ()
  "Promote heading subtree, dedent list item, or delete table column."
  (interactive "*")
  (djot--dispatch-structure
   (lambda () (djot-promote-heading t))
   #'djot-table-delete-column
   #'djot-dedent-item))

(defun djot-demote-subtree-or-indent ()
  "Demote heading subtree, indent list item, or insert table column left."
  (interactive "*")
  (djot--dispatch-structure
   (lambda () (djot-demote-heading t))
   (lambda () (djot-table-insert-column t))
   #'djot-indent-item))

(defun djot-meta-return ()
  "Insert a new Djot list item or sibling heading at point.
On a folded section heading, insert after the full subtree like
`djot-insert-heading-respect-content'.  A list item that shares its
line with an ancestor list marker (for example a nested item in
`1. - a') still inserts a sibling.  When the innermost list item
shares its line only with a non-list container prefix such as a
footnote definition label, fall back to a newline after the current line."
  (interactive "*")
  (barf-if-buffer-read-only)
  (let ((item (djot--innermost-list-item t)))
    (cond
     ((and item (djot--list-item-continuable-p item))
      (djot-insert-item))
     (item
      (save-match-data
        (let ((lower (point-min))
              (upper (point-max))
              (cur-eol (line-end-position))
              (leol (djot--logical-eol)))
          (when (buffer-narrowed-p)
            (unless (djot--line-inside-restriction-p (point) lower upper)
              (user-error "List item extends outside the restriction")))
          (let ((nl (save-restriction (widen) (djot--line-ending-at (point))))
                (target nil))
            (atomic-change-group
              (save-excursion
                (goto-char leol)
                (insert nl)
                (setq target (point))))
            (goto-char target)
            (djot--fold-reveal-range cur-eol target)))))
     ((djot--on-section-heading-p)
      (save-match-data
        (let* ((pos (djot--point-probe))
               (lower (point-min))
               (upper (point-max))
               (heading
                (save-restriction
                  (widen)
                  (let ((rest (djot--headings t)) found)
                    (while (and rest (not found))
                      (let ((h (pop rest)))
                        (when (and (< pos (nth 3 h))
                                   (<= (djot--heading-block-beg h) pos))
                          (setq found h))))
                    found))))
          (unless heading
            (user-error "Point is not on a Djot heading or list item"))
          (let* ((hbeg (cadr heading))
                 (hend-raw (nth 3 heading))
                 (level (car heading))
                 (info (save-restriction
                         (widen)
                         (save-excursion
                           (goto-char hbeg)
                           (list (buffer-substring-no-properties
                                  (max lower (pos-bol)) hbeg)
                                 (line-end-position)
                                 (djot--fold-trim-end hbeg hend-raw)))))
                 (indent (nth 0 info))
                 (first-eol (nth 1 info))
                 (hend (nth 2 info)))
            (unless (<= lower hbeg hend upper)
              (user-error "Heading extends outside the restriction"))
            (if (or (djot--fold-at-eol first-eol 'heading)
                    (djot--outline-at-eol first-eol))
                (djot-insert-heading-respect-content)
              (let* ((nl (save-restriction
                           (widen)
                           (djot--line-ending-at hbeg)))
                     (extra (save-restriction
                              (widen)
                              (save-excursion
                                (goto-char hend)
                                (skip-chars-forward " \t\r\n")
                                (djot--heading-gap-after
                                 (buffer-substring-no-properties hend (point))
                                 (point) nl))))
                     (prefix (concat nl nl indent (make-string level ?#) " "))
                     (target nil))
                (atomic-change-group
                  (save-excursion
                    (goto-char hend)
                    (insert prefix)
                    (setq target (point))
                    (unless (string-empty-p extra)
                      (insert extra))))
                (goto-char target)
                (djot--fold-reveal-point hend)))))))
     (t (user-error "Point is not on a Djot heading or list item")))))

(defsubst djot--line-folded-p ()
  "Return non-nil if the current line carries a fold overlay."
  (let ((eol (line-end-position)))
    (or (djot--fold-at-eol eol)
        (djot--outline-at-eol eol))))

(defun djot--tab-key-filter (_cmd)
  "Select a table or folding command for TAB when applicable, else nil."
  (cond
   (current-prefix-arg #'djot-cycle)
   ((djot--line-folded-p) #'djot-cycle)
   ((djot--table-row-at-point-p) #'djot-table-next-cell)
   ((djot--fold-maybe-p) #'djot-cycle)))

(defun djot--backtab-key-filter (_cmd)
  "Select table cell navigation or global folding for S-TAB."
  (if (and (not (djot--line-folded-p)) (djot--table-row-at-point-p))
      #'djot-table-previous-cell
    #'djot-global-cycle))

(defun djot--task-item-at-point-p ()
  "Return non-nil if point is inside a Djot task list item."
  (save-match-data
    (when-let* ((info (djot--list-item-marker-info))
                (lm (nth 3 info)))
      (djot--lm-task lm))))

(defun djot-ctrl-c-ctrl-c (&optional arg)
  "Run context-sensitive action at point in `djot-mode'.
Jump from footnote references, align pipe tables, toggle task
checkboxes, renumber ordered lists (forwarding prefix ARG as the
starting number), or jump from footnote definitions."
  (interactive "P")
  (let ((fn-ctx (djot--footnote-context-at-point))
        ord-info)
    (cond
     ((eq (car fn-ctx) 'ref) (djot-follow-link))
     ((djot--table-row-at-point-p) (djot-table-align))
     ((djot--task-item-at-point-p) (djot-toggle-checkbox))
     ((setq ord-info (save-match-data (djot--ordered-list-info)))
      (djot--renumber-list-from arg nil ord-info))
     ((eq (car fn-ctx) 'def) (djot--footnote-jump-to-ref (cdr fn-ctx)))
     (t (user-error "Nothing to act on at point")))))

;;;; Mode lifecycle and major mode entry

(defvar add-log-current-defun-function)
(defvar which-func-functions)
(defvar eldoc-documentation-functions)
(defvar comment-padding)
(defvar comment-use-syntax)
(defvar comment-quote-nested)
(defvar comment-region-function)
(defvar uncomment-region-function)

(defun djot--uncomment-region (beg end &optional _arg)
  "Uncomment Djot `{% ... %}' comments inside BEG..END."
  (save-excursion
    (save-match-data
      (save-restriction
        (narrow-to-region beg end)
        (goto-char (point-min))
        (while (re-search-forward "{[ \t]*%\\([^%}]*\\)%?[ \t]*}" nil t)
          (let* ((inner (match-string 1))
                 (start-nl (string-match-p "\\`[\r\n]" inner))
                 (end-nl (string-match-p "[\r\n]\\'" inner)))
            (when (and (not start-nl) (string-prefix-p " " inner))
              (setq inner (substring inner 1)))
            (when (and (not end-nl) (string-suffix-p " " inner))
              (setq inner (substring inner 0 -1)))
            (replace-match inner t t)))))))

(defun djot--comment-region (beg end &optional arg)
  "Comment or uncomment Djot text in BEG..END according to ARG."
  (if (and arg (< (prefix-numeric-value arg) 0))
      (djot--uncomment-region beg end (and (numberp arg) (- arg)))
    (let ((from (min beg end))
          (to (max beg end)))
      (save-excursion
        (save-match-data
          (goto-char from)
          (when (re-search-forward "[%}]" to t)
            (user-error "Djot comments cannot contain `%%' or `}'"))
          (comment-region-default from to arg))))))

(defun djot--detach-cloned-locals ()
  "Drop shallow-copied foreign references in a cloned indirect buffer."
  (when (consp buffer-invisibility-spec)
    (setq buffer-invisibility-spec (copy-sequence buffer-invisibility-spec)))
  (let ((kept nil)
        (kept-ovs nil))
    (dolist (session djot--src-edit-sessions)
      (when (eq (djot--src-session-source session) (current-buffer))
        (push session kept)
        (when-let* ((ov (djot--src-session-overlay session)))
          (push ov kept-ovs))))
    (setq djot--src-edit-sessions (nreverse kept))
    (save-restriction
      (widen)
      (dolist (ov (overlays-in (point-min) (point-max)))
        (when (and (overlay-get ov 'djot-src-edit)
                   (not (memq ov kept-ovs)))
          (delete-overlay ov)))))
  (when (eq imenu-create-index-function #'djot--imenu-index)
    (djot--imenu-cleanup))
  (unless (and (markerp djot--reveal-beg)
               (eq (marker-buffer djot--reveal-beg) (current-buffer)))
    (setq djot--reveal-beg nil))
  (unless (and (markerp djot--reveal-end)
               (eq (marker-buffer djot--reveal-end) (current-buffer)))
    (setq djot--reveal-end nil))
  (unless (and (markerp djot--reveal-point)
               (eq (marker-buffer djot--reveal-point) (current-buffer)))
    (setq djot--reveal-point nil))
  (unless (and (markerp djot--image-pending-beg)
               (eq (marker-buffer djot--image-pending-beg) (current-buffer)))
    (setq djot--image-pending-beg nil))
  (unless (and (markerp djot--image-pending-end)
               (eq (marker-buffer djot--image-pending-end) (current-buffer)))
    (setq djot--image-pending-end nil))
  (let ((had-pending (or djot--image-refresh-timer
                         djot--image-pending-full
                         djot--image-pending-beg
                         djot--image-pending-end)))
    (setq djot--mode-owner (current-buffer)
          djot--defs-cache nil
          djot--code-fontify-cache nil
          djot--outline-index nil
          djot--fold-target-memo nil
          djot--table-context-memo nil
          djot--lint-report nil
          imenu--index-alist nil
          djot--revealed-spans nil
          djot--revealed-tick nil
          djot--font-lock-tick nil
          djot--image-refresh-timer nil
          djot--image-pending-full nil)
    (when djot--inline-images-active
      (cl-pushnew (current-buffer) djot--inline-image-buffers)
      (when (and (djot--image-graphic-p)
                 (or had-pending
                     (and (null (save-restriction
                                  (widen)
                                  (djot--image-overlays-in
                                   (point-min) (point-max))))
                          (when-let* ((base (buffer-base-buffer)))
                            (with-current-buffer base
                              (save-restriction
                                (widen)
                                (djot--image-overlays-in
                                 (point-min) (point-max))))))))
        (setq djot--image-pending-full t
              djot--image-refresh-timer
              (run-with-idle-timer
               0.1 nil #'djot--image-run-pending (current-buffer)))))))

(defun djot--mode-cleanup ()
  "Release local Djot hooks, caches, overlays, timers and shared state."
  ;; The local kill hook survives a change of major mode.
  (remove-hook 'kill-buffer-hook #'djot--mode-cleanup t)
  (remove-hook 'change-major-mode-hook #'djot--mode-cleanup t)
  (remove-hook 'clone-indirect-buffer-hook #'djot--detach-cloned-locals t)
  (remove-hook 'clone-buffer-hook #'djot--detach-cloned-locals t)
  (remove-hook 'xref-backend-functions #'djot--xref-backend t)
  (remove-hook 'xref-after-jump-hook #'djot--fold-reveal-point t)
  (remove-hook 'imenu-after-jump-hook #'djot--fold-reveal-point t)
  (remove-hook 'which-func-functions #'djot--current-heading-path t)
  (remove-hook 'eldoc-documentation-functions #'djot--eldoc-function t)
  (remove-hook 'completion-at-point-functions #'djot--completion-at-point t)
  (remove-hook 'font-lock-mode-hook #'djot--markup-font-lock-sync t)
  (remove-hook 'after-change-functions #'djot--image-peer-after-change t)
  (when (eq imenu-create-index-function #'djot--imenu-index)
    (djot--imenu-cleanup)
    (setq imenu--index-alist nil))
  (dolist (session (copy-sequence djot--src-edit-sessions))
    (when (eq (djot--src-session-source session) (current-buffer))
      (djot--src-edit-detach session)))
  (djot--src-edit-clear-overlays)
  (setq djot--src-edit-sessions nil
        djot--defs-cache nil
        djot--code-fontify-cache nil
        djot--outline-index nil
        djot--fold-target-memo nil
        djot--table-context-memo nil
        djot--lint-report nil)
  (save-restriction
    (widen)
    (djot--fold-clear (point-min) (point-max)))
  (djot--remove-invisibility-spec '(djot-fold . t))
  (setq djot--fold-global-state nil)
  (let ((owned (eq djot--mode-owner (current-buffer))))
    (djot--image-apply-state nil)
    (setq djot--mode-owner nil)
    (if owned
        (when (djot--has-shared-text-state-p (current-buffer))
          (let ((next (djot--shared-text-owner (current-buffer))))
            (if (and next (not (eq next (current-buffer))))
                (djot--handoff-shared-text-state (current-buffer) next)
              (setq djot--font-lock-tick nil
                    djot--revealed-spans nil
                    djot--revealed-tick nil)
              (djot--markup-set-bounds-on (current-buffer) nil nil))))
      (setq djot--font-lock-tick nil
            djot--revealed-spans nil
            djot--revealed-tick nil)
      (when (and (markerp djot--reveal-beg)
                 (eq (marker-buffer djot--reveal-beg) (current-buffer)))
        (set-marker djot--reveal-beg nil))
      (when (and (markerp djot--reveal-end)
                 (eq (marker-buffer djot--reveal-end) (current-buffer)))
        (set-marker djot--reveal-end nil))
      (setq djot--reveal-beg nil
            djot--reveal-end nil))
    (djot--markup-apply-state nil)
    (when djot-incremental-mode
      (djot-incremental-mode -1))))

;;;###autoload
(define-derived-mode djot-mode text-mode "Djot"
  "Major mode for editing Djot documents.
Imenu, Outline, Font Lock, folding and block queries share the incremental
cache.  Use \\[djot-cycle] and \\[djot-global-cycle] to fold sections and
blocks; `outline-minor-mode' also remains supported.  Use
\\[djot-toggle-markup-hiding] and \\[djot-toggle-inline-images] to toggle
inline markup hiding and local image previews.
\\{djot-mode-map}"
  (setq djot--mode-owner (current-buffer))
  (when (null (buffer-base-buffer))
    (let ((self (current-buffer))
          (handed nil))
      (dolist (buf (buffer-list))
        (when (and (not handed)
                   (buffer-live-p buf)
                   (eq (buffer-base-buffer buf) self)
                   (eq (buffer-local-value 'djot--mode-owner buf) buf)
                   (djot--has-shared-text-state-p buf))
          (djot--handoff-shared-text-state buf self)
          (setq handed t)))))
  (setq-local text-property-default-nonsticky
              (append '((invisible . t) (djot-conceal . t))
                      text-property-default-nonsticky))
  (add-to-invisibility-spec '(djot-fold . t))
  (setq-local comment-start "{% ")
  (setq-local comment-end " %}")
  (setq-local comment-start-skip "{[ \t]*%[ \t]*")
  (setq-local comment-end-skip "[ \t]*%?[ \t]*}")
  (setq-local comment-padding "")
  (setq-local comment-use-syntax nil)
  (setq-local comment-quote-nested nil)
  (setq-local comment-region-function #'djot--comment-region)
  (setq-local uncomment-region-function #'djot--uncomment-region)
  (setq-local paragraph-start djot--paragraph-start-re)
  (setq-local paragraph-separate djot--paragraph-separate-re)
  (setq-local fill-paragraph-function #'djot--fill-paragraph)
  (setq-local indent-line-function #'djot--indent-line)
  (setq-local imenu-create-index-function #'djot--imenu-index)
  (setq-local imenu-auto-rescan t)
  (add-hook 'imenu-after-jump-hook #'djot--fold-reveal-point nil t)
  (setq-local add-log-current-defun-function #'djot--current-heading-path)
  (add-hook 'which-func-functions #'djot--current-heading-path nil t)
  (add-hook 'eldoc-documentation-functions #'djot--eldoc-function nil t)
  (add-hook 'completion-at-point-functions #'djot--completion-at-point nil t)
  (setq-local outline-search-function #'djot--outline-search)
  (setq-local outline-level #'djot--outline-level)
  (setq-local font-lock-defaults '(djot--font-lock-keywords t))
  (setq-local font-lock-fontify-region-function
              #'djot--font-lock-fontify-region)
  (setq-local font-lock-extend-region-functions
              (cons #'djot--font-lock-extend font-lock-extend-region-functions))
  (setq-local font-lock-extend-after-change-region-function
              #'djot--font-lock-after-change)
  (add-hook 'xref-backend-functions #'djot--xref-backend nil t)
  (add-hook 'xref-after-jump-hook #'djot--fold-reveal-point nil t)
  (add-hook 'font-lock-mode-hook #'djot--markup-font-lock-sync nil t)
  (add-hook 'after-change-functions #'djot--image-peer-after-change nil t)
  (add-hook 'clone-indirect-buffer-hook #'djot--detach-cloned-locals nil t)
  (add-hook 'clone-buffer-hook #'djot--detach-cloned-locals nil t)
  (add-hook 'change-major-mode-hook #'djot--mode-cleanup nil t)
  (add-hook 'kill-buffer-hook #'djot--mode-cleanup nil t)
  (when (and djot-hide-markup font-lock-mode)
    (djot--markup-apply-state t))
  (djot-incremental-mode 1)
  (when (and djot-startup-with-inline-images (djot--image-graphic-p))
    (djot--image-apply-state t)))

;; Source checkouts have no generated package autoloads.  Keep the two
;; key bindings usable without loading the renderer on entry to the mode.
(autoload 'djot-render-buffer "djot-html" nil t)
(autoload 'djot-export "djot-html" nil t)

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.dj\\(?:ot\\)?\\'" . djot-mode))

(provide 'djot-mode)
;;; djot-mode.el ends here
