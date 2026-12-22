;;; djot-mode.el --- Major mode for Djot text -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Load this library to edit .dj and .djot files.  Block commands use
;; the same top-level source ranges as the incremental parser.

;;; Code:

(require 'cl-lib)
(require 'djot-incremental)
(require 'font-lock)
(require 'imenu)
(require 'outline)
(require 'xref)

(defun djot--current-block ()
  "Return the top-level block at point or signal a user error.
At the end of an unterminated line, use its last character."
  (save-excursion
    (when (and (eobp) (not (bolp)))
      (backward-char))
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

;;;; Section navigation

(defun djot--imenu-label (title suffix)
  "Leave space for SUFFIX when Imenu limits the length of TITLE."
  (let ((room (and imenu-max-item-length
                   (max 0 (- imenu-max-item-length (length suffix))))))
    (concat (if (and room (> (length title) room))
                (substring title 0 room)
              title)
            suffix)))

(defun djot--imenu-siblings (items)
  "Distinguish sibling ITEMS even after Imenu truncates long titles."
  (let ((seen (make-hash-table :test #'equal)))
    (puthash "*Rescan*" 1 seen)
    (dolist (item items)
      (let* ((key (djot--imenu-label (car item) ""))
             (label key) (n (gethash key seen 1)))
        (while (gethash label seen)
          (setq n (1+ n)
                label (djot--imenu-label key (format " (%d)" n))))
        (puthash label 1 seen)
        (puthash key n seen)
        (setcar item label))))
  items)

(defun djot--imenu-tree (headings)
  "Group fresh HEADINGS under the closest preceding lower level.
Work backwards so children are complete when their parent is visited."
  (let (stack)
    (dolist (heading (nreverse headings))
      (pcase-let ((`(,level ,pos ,title) heading)
                  (children nil))
        (while (and stack (> (caar stack) level))
          (push (cdr (pop stack)) children))
        (when (string-empty-p title) (setq title "(untitled)"))
        (let ((target (if children
                          (djot--imenu-siblings
                           (cons (cons ".." pos) (nreverse children)))
                        pos)))
          (push (cons level (cons title target)) stack))))
    (djot--imenu-siblings (mapcar #'cdr stack))))

(defun djot--imenu-index ()
  "Build an Imenu index of the document's top-level section headings."
  (djot--imenu-tree (djot--headings)))

(defun djot--imenu-after-change (_beg _end _old-length)
  "Drop integer jump positions on edits, leaving the next scan to Imenu."
  (when (and imenu--index-alist
             (eq imenu-create-index-function #'djot--imenu-index))
    (setq imenu--index-alist nil)))

(defvar add-log-current-defun-function)
(defvar which-func-functions)
(defvar eldoc-documentation-functions)

(defun djot--current-heading-path ()
  "Return the section heading path at point, or nil before the first heading."
  (let ((pos (point))
        stack)
    (cl-loop for heading in (djot--headings)
             while (<= (nth 1 heading) pos)
             do (let ((level (car heading))
                      (title (string-trim (nth 2 heading))))
                  (when (string-empty-p title) (setq title "(untitled)"))
                  (while (and stack (>= (caar stack) level))
                    (pop stack))
                  (push (cons level title) stack)))
    (when stack
      (mapconcat #'cdr (nreverse stack) " > "))))

;;;; Parser-driven Font Lock

(defcustom djot-list-indent-width 2
  "Number of spaces used to indent or dedent Djot list items."
  :type 'natnum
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
  :group 'djot)

(defcustom djot-hide-markup-auto-reveal t
  "When non-nil, reveal concealed inline markup while point is inside it.
This takes effect only when `djot-hide-markup' is enabled."
  :type 'boolean
  :group 'djot)

(defcustom djot-inline-image-max-width nil
  "Maximum pixel width for inline image previews in `djot-mode'.
When nil, fit images to the displaying window width (or keep natural
size when not displayed).  When a positive integer, scale wider images
down to at most that many pixels without enlarging smaller ones.  When
`original', display images at their natural size."
  :type '(choice (const :tag "Fit window width" nil)
                 (integer :tag "Max pixels")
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
  :type '(choice (integer :tag "Max characters")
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
Keys are matched case-insensitively.  For unlisted languages,
`djot-mode' also tries `<lang>-mode' when defined."
  :type '(alist :key-type string :value-type symbol)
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
  "Link destinations and reference suffixes."
  :group 'djot)

(defface djot-deletion
  '((t :inherit error :strike-through t))
  "Text marked for deletion."
  :group 'djot)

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

(defun djot--quote-depth-before (pos)
  "Count `>' quote markers on POS's line strictly before POS."
  (save-excursion
    (goto-char pos)
    (let ((p (line-beginning-position)) (depth 0))
      (while (< p pos)
        (while (and (< p pos) (djot--hspace-p (char-after p)))
          (setq p (1+ p)))
        (if (and (< p pos) (eq (char-after p) ?>))
            (setq depth (1+ depth) p (1+ p))
          (setq p pos)))
      depth)))

(defun djot--skip-quote-prefix (pos lim depth)
  "Advance from POS up to LIM across DEPTH leading `>' quote markers.
Return the position after the markers (and one optional space each),
or nil if fewer than DEPTH markers are present."
  (let ((p pos) (n 0))
    (while (and (< n depth) (< p lim))
      (while (and (< p lim) (djot--hspace-p (char-after p)))
        (setq p (1+ p)))
      (if (and (< p lim) (eq (char-after p) ?>))
          (progn
            (setq p (1+ p) n (1+ n))
            (when (and (< p lim) (djot--hspace-p (char-after p)))
              (setq p (1+ p))))
        (setq p nil n depth)))
    (and (= n depth) p)))

(defun djot--font-lock-heading (beg end from start limit)
  "Paint a heading spanning BEG..END with marker BEG..FROM within START..LIMIT."
  (let* ((p beg) (level 0)
         (stop (or from end)))
    (while (and (< p stop) (eq (char-after p) ?#))
      (setq p (1+ p) level (1+ level)))
    (let ((face (if (> level 0)
                    (aref djot--heading-faces (min 5 (1- level)))
                  'djot-heading)))
      (when from
        (djot--font-lock-paint beg from 'djot-markup start limit))
      (djot--font-lock-paint (or from beg) end face start limit)
      ;; Paint matching continuation `#...' markers on multiline headings.
      (when (and (> level 0) (< (max beg start) (min end limit)))
        (save-excursion
          (goto-char beg)
          (let ((first-end (line-end-position))
                (qdepth (djot--quote-depth-before beg)))
            (when (< first-end (min end limit))
              (goto-char (max (1+ first-end) start))
              (forward-line 0)
              (when (<= (point) first-end) (forward-line 1))
              (while (< (point) (min end limit))
                (let* ((lend (min (line-end-position) end))
                       (q (djot--skip-quote-prefix (point) lend qdepth)))
                  (when q
                    (while (and (< q lend) (djot--hspace-p (char-after q)))
                      (setq q (1+ q)))
                    (let ((h q))
                      (while (and (< h lend) (eq (char-after h) ?#))
                        (setq h (1+ h)))
                      (when (and (= (- h q) level)
                                 (or (= h lend)
                                     (djot--hspace-p (char-after h))
                                     (eq (char-after h) ?\r)))
                        (djot--font-lock-paint q h 'djot-markup start limit)))))
                (forward-line 1)))))))))

(defun djot--font-lock-blockquote (beg end from start limit)
  "Paint blockquote BEG..END (first `>' BEG..FROM) within START..LIMIT."
  (when from
    (djot--font-lock-paint beg from 'djot-markup start limit))
  (djot--font-lock-paint (or from beg) end 'djot-blockquote start limit)
  (save-excursion
    (goto-char beg)
    (let ((first-end (line-end-position))
          (qdepth (djot--quote-depth-before beg)))
      (when (< first-end (min end limit))
        (goto-char (max (1+ first-end) start))
        (forward-line 0)
        (when (<= (point) first-end) (forward-line 1))
        (while (< (point) (min end limit))
          (let* ((lend (min (line-end-position) end))
                 (q (djot--skip-quote-prefix (point) lend qdepth)))
            (when q
              (while (and (< q lend) (djot--hspace-p (char-after q)))
                (setq q (1+ q)))
              (when (and (< q lend) (eq (char-after q) ?>))
                (djot--font-lock-paint q (1+ q) 'djot-markup start limit))))
          (forward-line 1))))))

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

(defun djot--font-lock-table (beg end start limit)
  "Paint separator rows inside table BEG..END within START..LIMIT."
  (let ((qdepth (djot--quote-depth-before beg)))
    (save-excursion
      (goto-char (max beg start))
      (forward-line 0)
      (while (< (point) (min end limit))
        (let* ((lbeg (point))
               (lend (min (line-end-position) end))
               (span (djot--table-sep-span lbeg lend qdepth)))
          (when span
            (djot--font-lock-paint
             (car span) (cdr span) 'djot-table-delimiter start limit)))
        (forward-line 1)))))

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
         (escaped (djot--find-char line ?\\ 1 len))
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
              (setq i (djot--table-code-end line hit (1- len) escaped)))
             (t
              (setq i (+ hit 2))))))))))

(defvar djot--fontify-buffers (make-hash-table :test #'eq)
  "Reusable hidden buffers keyed by major mode for code block fontification.
A value of `failed' caches a mode that errored during initialization.")

(defvar djot--fontifying-code-block nil
  "Non-nil while fontifying an embedded code block to prevent recursion.")

(defconst djot--code-fontify-cache-limit 128
  "Maximum cached code-block fontification entries per buffer.")

(defvar-local djot--code-fontify-cache nil
  "Hash table mapping `(MODE . TEXT)' to relative fontified runs.")

(defun djot--code-block-mode-usable-p (mode)
  "Return non-nil when MODE is a safe, usable code-block major mode."
  (and mode
       (not (eq mode 'djot-mode))
       (fboundp mode)
       (not (eq (gethash mode djot--fontify-buffers) 'failed))))

(defun djot--code-block-modes (lang)
  "Return candidate major modes for code block language LANG.
Prefer any `major-mode-remap' target, keeping the base mode as fallback."
  (when (and (stringp lang) (not (string-empty-p lang)))
    (let* ((key (downcase lang))
           (base (or (cdr (assoc key djot-code-block-mode-alist))
                     (intern-soft (concat key "-mode"))))
           (remapped (and base (fboundp 'major-mode-remap)
                          (major-mode-remap base)))
           modes)
      (when (and remapped (not (eq remapped base))
                 (djot--code-block-mode-usable-p remapped))
        (push remapped modes))
      (when (djot--code-block-mode-usable-p base)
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
      (let ((buf (generate-new-buffer (format " *djot-fontify:%s*" mode))))
        (condition-case nil
            (with-current-buffer buf
              (buffer-disable-undo)
              (let ((inhibit-message t)
                    (message-log-max nil)
                    (enable-local-variables nil)
                    (buffer-file-name nil)
                    (vc-handled-backends nil)
                    (font-lock-verbose nil))
                (delay-mode-hooks (funcall mode))
                (when (and (string-suffix-p "-ts-mode" (symbol-name mode))
                           (null font-lock-defaults)
                           (or (not (fboundp 'treesit-parser-list))
                               (null (treesit-parser-list))))
                  (error "Tree-sitter grammar unavailable for %s" mode))
                (font-lock-set-defaults))
              (puthash mode buf djot--fontify-buffers)
              buf)
          (error
           (when (buffer-live-p buf) (kill-buffer buf))
           (puthash mode 'failed djot--fontify-buffers)
           nil)))))))

(defun djot--code-block-extract (beg from end close)
  "Extract code body for fence BEG..END (opener BEG..FROM, closer at CLOSE).
Return nil if empty, `too-large' if over `djot-fontify-code-block-max-size',
or (TEXT LINE-MAP BODY-BEG BODY-END)."
  (save-excursion
    (goto-char from)
    (let* ((body-beg (1+ (line-end-position)))
           (body-end (if close
                         (progn (goto-char close) (line-beginning-position))
                       end)))
      (cond
       ((>= body-beg body-end) nil)
       ((and djot-fontify-code-block-max-size
             (> (- body-end body-beg) djot-fontify-code-block-max-size))
        'too-large)
       (t
        (goto-char beg)
        (let* ((lbeg (line-beginning-position))
               (qdepth 0)
               (p lbeg)
               (after-q lbeg))
          (while (< p beg)
            (while (and (< p beg) (djot--hspace-p (char-after p)))
              (setq p (1+ p)))
            (if (and (< p beg) (eq (char-after p) ?>))
                (progn
                  (setq qdepth (1+ qdepth) p (1+ p))
                  (when (and (< p beg) (djot--hspace-p (char-after p)))
                    (setq p (1+ p)))
                  (setq after-q p))
              (setq p beg)))
          (let ((indent (- beg after-q)))
            (if (and (= qdepth 0) (= indent 0))
                (list (buffer-substring-no-properties body-beg body-end)
                      nil body-beg body-end)
              ;; Strip container quote prefixes and fence indentation per line.
              (let (lines map (clean-pos 1))
                (goto-char body-beg)
                (while (< (point) body-end)
                  (let* ((lstart (point))
                         (lend (min (line-end-position) body-end))
                         (cr (and (> lend lstart) (eq (char-before lend) ?\r)))
                         (content-end (if cr (1- lend) lend))
                         (cstart (or (djot--skip-quote-prefix
                                      lstart content-end qdepth)
                                     lstart))
                         (rem indent))
                    (while (and (> rem 0) (< cstart content-end)
                                (djot--hspace-p (char-after cstart)))
                      (setq cstart (1+ cstart) rem (1- rem)))
                    (let* ((len (- content-end cstart))
                           (cend (+ clean-pos len)))
                      (push (buffer-substring-no-properties cstart content-end)
                            lines)
                      (push (list clean-pos cend cstart) map)
                      (setq clean-pos (1+ cend)))
                    (forward-line 1)))
                (list (mapconcat #'identity (nreverse lines) "\n")
                      (vconcat (nreverse map))
                      body-beg body-end))))))))))

(defun djot--code-block-fontify-runs (mode text)
  "Fontify TEXT in MODE and return relative face spans or `fallback'.
Each span is `(BEG END . FACE)' using 1-based positions in TEXT."
  (let ((buf (djot--fontify-buffer-for-mode mode))
        (djot--fontifying-code-block t))
    (if (not buf)
        'fallback
      (condition-case nil
          (with-current-buffer buf
            (save-match-data
              (let ((inhibit-message t)
                    (message-log-max nil)
                    (font-lock-verbose nil))
                (widen)
                (erase-buffer)
                (setq font-lock-syntactically-fontified 0)
                (insert text)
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
        (puthash key runs djot--code-fontify-cache)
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
  (let ((handled nil))
    (when (and djot-fontify-code-blocks
               (not djot--fontifying-code-block)
               from)
      (let* ((body-start (save-excursion (goto-char from)
                                         (1+ (line-end-position))))
             (body-stop (if close
                            (save-excursion (goto-char close)
                                            (line-beginning-position))
                          end)))
        (when (and (< body-start body-stop)
                   (or (null djot-fontify-code-block-max-size)
                       (<= (- body-stop body-start)
                           djot-fontify-code-block-max-size)))
          (let* ((fence (djot--code-fence-match
                         (buffer-substring-no-properties beg from)))
                 (modes (and fence (djot--code-block-modes (nth 2 fence))))
                 (need-body (and (< body-start limit) (> body-stop start)))
                 (ext (and modes need-body
                           (djot--code-block-extract beg from end close))))
            (while (and modes (not handled))
              (let ((mode (pop modes)))
                (if (not need-body)
                    ;; Request touches only fence lines; confirm the mode buffer
                    ;; is usable without running font-lock on the body.
                    (when (djot--fontify-buffer-for-mode mode)
                      (setq handled t))
                  (when (consp ext)
                    (pcase-let* ((`(,text ,line-map ,body-beg ,body-end) ext)
                                 (runs (djot--code-block-cached-runs
                                        mode text)))
                      (unless (eq runs 'fallback)
                        (if (not line-map)
                            (djot--font-lock-paint
                             body-beg body-end 'djot-code-block start limit)
                          (dotimes (i (length line-map))
                            (let* ((seg (aref line-map i))
                                   (b (nth 2 seg))
                                   (e (+ b (- (cadr seg) (car seg)))))
                              (djot--font-lock-paint
                               b e 'djot-code-block start limit))))
                        (djot--paint-code-runs
                         runs line-map body-beg start limit)
                        (setq handled t)))))))))))
    (unless handled
      (djot--font-lock-paint (or from beg) (or close end)
                             'djot-code start limit)))
  (when close
    (djot--font-lock-paint close end 'djot-markup start limit)))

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

(defun djot--markup-has-visible-content-p (from to)
  "Return non-nil if FROM..TO has at least one non-whitespace char."
  (and (< from to)
       (save-excursion
         (goto-char from)
         (< (skip-chars-forward " \t\r\n" to) (- to from)))))

(defun djot--markup-concealable-p (type open close from to)
  "Return non-nil when element TYPE with OPEN/CLOSE and body FROM..TO hides."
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

(defun djot--markup-hide-span (beg end start limit)
  "Hide BEG..END clipped to START..LIMIT with `djot-markup' invisibility."
  (let ((a (max beg start))
        (b (min end limit)))
    (when (< a b)
      (put-text-property a b 'invisible 'djot-markup))))

(defun djot--markup-set-bounds (beg end)
  "Track revealed outer bounds BEG..END with reusable markers."
  (if (and beg end (< beg end))
      (progn
        (unless (markerp djot--reveal-beg)
          (setq djot--reveal-beg (make-marker)))
        (unless (markerp djot--reveal-end)
          (setq djot--reveal-end (make-marker)))
        (set-marker djot--reveal-beg beg)
        (set-marker djot--reveal-end end))
    (when (markerp djot--reveal-beg) (set-marker djot--reveal-beg nil))
    (when (markerp djot--reveal-end) (set-marker djot--reveal-end nil))))

(defun djot--markup-insert-span (span spans)
  "Return SPANS with SPAN inserted in ascending start order without duplicates."
  (cond
   ((null spans) (list span))
   ((equal span (car spans)) spans)
   ((or (< (car span) (caar spans))
        (and (= (car span) (caar spans))
             (< (cdr span) (cdar spans))))
    (cons span spans))
   (t (cons (car spans) (djot--markup-insert-span span (cdr spans))))))

(defun djot--markup-note-revealed (beg end open-span close-span)
  "Record BEG..END and its OPEN-SPAN / CLOSE-SPAN as currently revealed."
  (let ((tick (buffer-chars-modified-tick)))
    (unless (eq tick djot--revealed-tick)
      (setq djot--revealed-spans nil
            djot--revealed-tick tick)
      (djot--markup-set-bounds nil nil))
    (when open-span
      (setq djot--revealed-spans
            (djot--markup-insert-span open-span djot--revealed-spans)))
    (when close-span
      (setq djot--revealed-spans
            (djot--markup-insert-span close-span djot--revealed-spans)))
    (let* ((old-beg (and (markerp djot--reveal-beg)
                         (marker-position djot--reveal-beg)))
           (old-end (and (markerp djot--reveal-end)
                         (marker-position djot--reveal-end)))
           (nbeg (if old-beg (min old-beg beg) beg))
           (nend (if old-end (max old-end end) end)))
      (djot--markup-set-bounds nbeg nend))))

(defun djot--markup-active-point ()
  "Return the active cursor position for markup auto-reveal, or nil."
  (let ((win (if (eq (current-buffer) (window-buffer (selected-window)))
                 (selected-window)
               (get-buffer-window (current-buffer) t))))
    (cond
     (win (window-point win))
     ((and (markerp djot--reveal-point)
           (eq (marker-buffer djot--reveal-point) (current-buffer)))
      (marker-position djot--reveal-point)))))

(defun djot--font-lock-conceal (beg end from to start limit)
  "Hide markers BEG..FROM and TO..END of BEG..END within START..LIMIT."
  (let ((a (max beg start))
        (b (min end limit))
        (pt (and djot-hide-markup-auto-reveal (djot--markup-active-point))))
    (setq djot--markup-concealed-p t)
    (when (< a b)
      (put-text-property a b 'djot-conceal t))
    (if (and pt (<= beg pt) (< pt end))
        (djot--markup-note-revealed
         beg end
         (and from (< beg from) (cons beg from))
         (and to (< to end) (cons to end)))
      (when from
        (djot--markup-hide-span beg from start limit))
      (when to
        (djot--markup-hide-span to end start limit)))))

(defun djot--markup-target-at-point ()
  "Return (OUTER-BEG OUTER-END SPANS) for concealable markup at point, or nil."
  (when (and (not (eobp)) (get-text-property (point) 'djot-conceal))
    (let (outer-beg outer-end spans)
      (dolist (node (djot-source-path-at-point))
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
              (setq spans (djot--markup-insert-span open spans)))
            (when (and close (< (car close) (cdr close)))
              (setq spans (djot--markup-insert-span close spans))))))
      (when spans
        (list outer-beg outer-end spans)))))

(defun djot--markup-restore-revealed (keep)
  "Re-hide previously revealed spans except those present in KEEP."
  (if (eq djot--revealed-tick (buffer-chars-modified-tick))
      (with-silent-modifications
        (let ((pmin (point-min))
              (pmax (point-max)))
          (dolist (span djot--revealed-spans)
            (unless (member span keep)
              (let ((a (max pmin (car span)))
                    (b (min pmax (cdr span))))
                (when (and (< a b) (get-text-property a 'djot-conceal))
                  (put-text-property a b 'invisible 'djot-markup)))))))
    (let ((mbeg (and (markerp djot--reveal-beg)
                     (marker-position djot--reveal-beg)))
          (mend (and (markerp djot--reveal-end)
                     (marker-position djot--reveal-end))))
      (when (and mbeg mend (< mbeg mend) font-lock-mode)
        (save-restriction
          (widen)
          (let ((a (max (point-min) mbeg))
                (b (min (point-max) mend)))
            (when (< a b)
              (if (bound-and-true-p jit-lock-mode)
                  (font-lock-flush a b)
                (font-lock-fontify-region a b)))))))))

(defun djot--markup-reveal-update ()
  "Reveal concealed inline markup around point and re-hide left spans."
  (when (and djot-hide-markup djot-hide-markup-auto-reveal)
    (unless (or (eq (current-buffer) (window-buffer (selected-window)))
                (get-buffer-window (current-buffer) t))
      (unless (markerp djot--reveal-point)
        (setq djot--reveal-point (make-marker)))
      (set-marker djot--reveal-point (point)))
    (let* ((tick (buffer-chars-modified-tick))
           (same-tick (eq tick djot--revealed-tick))
           (has-old (or djot--revealed-spans
                        (and (markerp djot--reveal-beg)
                             (marker-position djot--reveal-beg))))
           (at-conceal (and (not (eobp))
                            (get-text-property (point) 'djot-conceal))))
      (if (not at-conceal)
          (when has-old
            (djot--markup-restore-revealed nil)
            (setq djot--revealed-spans nil
                  djot--revealed-tick nil)
            (djot--markup-set-bounds nil nil))
        (let* ((target (djot--markup-target-at-point))
               (outer-beg (nth 0 target))
               (outer-end (nth 1 target))
               (new-spans (nth 2 target)))
          (unless (and same-tick (equal new-spans djot--revealed-spans))
            (when has-old
              (djot--markup-restore-revealed new-spans))
            (if (not new-spans)
                (progn
                  (setq djot--revealed-spans nil
                        djot--revealed-tick nil)
                  (djot--markup-set-bounds nil nil))
              (with-silent-modifications
                (let ((pmin (point-min))
                      (pmax (point-max)))
                  (dolist (span new-spans)
                    (let ((a (max pmin (car span)))
                          (b (min pmax (cdr span))))
                      (when (< a b)
                        (djot--markup-clear-invisible a b))))))
              (setq djot--revealed-spans new-spans
                    djot--revealed-tick tick)
              (djot--markup-set-bounds outer-beg outer-end))))))))

(defun djot--markup-apply-state (enable &optional flush)
  "Configure buffer-local markup hiding according to ENABLE.
When FLUSH is non-nil and ENABLE is non-nil, refontify the buffer."
  (if enable
      (progn
        (add-to-invisibility-spec 'djot-markup)
        (setq djot--markup-concealed-p t)
        (add-hook 'post-command-hook #'djot--markup-reveal-update nil t)
        (when (and flush font-lock-mode)
          (save-restriction
            (widen)
            (font-lock-flush)
            (unless (bound-and-true-p jit-lock-mode)
              (font-lock-ensure)))))
    (remove-hook 'post-command-hook #'djot--markup-reveal-update t)
    (when djot--markup-concealed-p
      (save-restriction
        (widen)
        (with-silent-modifications
          (djot--markup-clear-range (point-min) (point-max))))
      (setq djot--markup-concealed-p nil))
    (remove-from-invisibility-spec 'djot-markup)
    (setq djot--revealed-spans nil
          djot--revealed-tick nil)
    (djot--markup-set-bounds nil nil)
    (when (markerp djot--reveal-point)
      (set-marker djot--reveal-point nil))))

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
    (when enable
      (djot--markup-reveal-update))
    (message "Djot markup hiding %s" (if enable "enabled" "disabled"))))

;;;; Inline image previews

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

(defun djot--image-overlays-in (beg end)
  "Return `djot-image' overlays overlapping BEG..END."
  (let (result)
    (dolist (ov (overlays-in beg end))
      (when (overlay-get ov 'djot-image)
        (push ov result)))
    result))

(defun djot--image-clear (beg end &optional flush)
  "Delete `djot-image' overlays overlapping BEG..END.
When FLUSH is non-nil, also clear cached image data via `image-flush'."
  (dolist (ov (djot--image-overlays-in beg end))
    (when (and flush (fboundp 'image-flush))
      (let ((disp (overlay-get ov 'display)))
        (when (and (consp disp) (eq (car disp) 'image))
          (ignore-errors (image-flush disp)))))
    (delete-overlay ov)))

(defun djot--image-reset-pending ()
  "Cancel any scheduled inline image refresh and clear pending markers."
  (when (timerp djot--image-refresh-timer)
    (cancel-timer djot--image-refresh-timer))
  (setq djot--image-refresh-timer nil
        djot--image-pending-full nil)
  (when (markerp djot--image-pending-beg)
    (set-marker djot--image-pending-beg nil))
  (when (markerp djot--image-pending-end)
    (set-marker djot--image-pending-end nil)))

(defun djot--image-link-table ()
  "Return the document link definition table from a Pass 1 block parse."
  (save-restriction
    (widen)
    (let* ((case-fold-search nil)
           (src (buffer-substring-no-properties (point-min) (point-max)))
           (ctx (cdr (djot--block-parse src))))
      (djot--ctx-links ctx))))

(defun djot--image-doc-targets ()
  "Build a hash table mapping image (BEG . END) positions to resolved `:src'."
  (save-restriction
    (widen)
    (let* ((case-fold-search nil)
           (targets (make-hash-table :test #'equal))
           (pending nil)
           (on-ref
            (lambda (text smap beg end events)
              (when (and (< beg end) (consp events))
                (let ((ev (car events)))
                  (when (or (null ev)
                            (and (eq (car ev) 'start)
                                 (eq (cadr ev) 'image)))
                    (let ((a (djot--slice-map-pos smap beg))
                          (b (djot--slice-map-end smap text end)))
                      (when (and a b (< a b))
                        (push (list (1+ a) (1+ b) events) pending))))))))
           (obs (djot--make-observer nil nil nil on-ref))
           (parser (djot--edit-parser (point-min) (point-max) obs)))
      (while (djot-parser-next parser))
      (djot--navigation-unused-notes parser obs)
      (dolist (item pending)
        (let ((ev (car (nth 2 item))))
          (when (and (consp ev) (eq (car ev) 'start) (eq (cadr ev) 'image))
            (when-let* ((src (plist-get (caddr ev) :src)))
              (when (and (stringp src) (not (string-empty-p src)))
                (puthash (cons (nth 0 item) (nth 1 item)) src targets))))))
      targets)))

(defun djot--image-doc-target (beg end doc-cell)
  "Look up resolved image target for BEG..END using lazy cache DOC-CELL."
  (unless (car doc-cell)
    (setcar doc-cell t)
    (setcdr doc-cell (djot--image-doc-targets)))
  (when-let* ((table (cdr doc-cell)))
    (gethash (cons beg end) table)))

(defun djot--image-extract-target (beg end close-pos links-cell doc-cell)
  "Return the resolved destination string for image BEG..END at CLOSE-POS.
LINKS-CELL and DOC-CELL lazily cache Pass 1 links and full `:src' targets."
  (let ((suffix-beg (1+ close-pos)))
    (if (and (< suffix-beg end)
             (memq (char-after suffix-beg) '(?\( ?\[))
             (not (save-excursion
                    (goto-char beg)
                    (search-forward "\n" end t))))
        (let* ((str (buffer-substring-no-properties beg end))
               (len (length str))
               (pairs (djot--inline-pairs str 0 len))
               (suffix (djot--label-suffix str (- suffix-beg beg) len pairs t))
               (kind (and suffix (djot--suffix-kind suffix)))
               (target (and suffix (djot--suffix-target suffix))))
          (cond
           ((eq kind 'inline) target)
           ((and (eq kind 'reference) target)
            (unless (car links-cell)
              (setcar links-cell t)
              (setcdr links-cell (djot--image-link-table)))
            (let* ((table (cdr links-cell))
                   (entry (and table
                               (gethash (djot--normalize-ref target) table))))
              (and (consp entry) (stringp (car entry)) (car entry))))
           (t (djot--image-doc-target beg end doc-cell))))
      (djot--image-doc-target beg end doc-cell))))

(defun djot--image-resolve-file (target)
  "Resolve local image TARGET to a readable local file path, or nil.
Remote URLs, TRAMP paths, and missing or unreadable files return nil."
  (when (and (stringp target) (not (string-empty-p target)))
    (let* ((case-fold-search t)
           (trimmed (string-trim target))
           (raw
            (cond
             ((string-prefix-p "file://" trimmed t)
              (let ((rest (substring trimmed 7)))
                (when (string-prefix-p "localhost/" rest t)
                  (setq rest (substring rest 9)))
                (if (string-match-p "\\`/[a-zA-Z]:/" rest)
                    (substring rest 1)
                  rest)))
             ((file-name-absolute-p trimmed) trimmed)
             ((string-match-p "\\`[a-z][a-z0-9+.-]*:" trimmed) nil)
             (t trimmed))))
      (when (and raw (not (string-empty-p raw)))
        (let* ((hcut (string-search "#" raw))
               (qcut (string-search "?" raw))
               (cut (cond ((and hcut qcut) (min hcut qcut))
                          (t (or hcut qcut))))
               (path (djot--decode-link (substring raw 0 cut)))
               (base (or (and buffer-file-name
                              (file-name-directory buffer-file-name))
                         default-directory))
               (file (and (not (string-empty-p path))
                          (expand-file-name path base))))
          (when (and file
                     (not (file-remote-p file))
                     (file-regular-p file)
                     (file-readable-p file))
            file))))))

(defun djot--image-max-width ()
  "Return the pixel `:max-width' limit for inline images, or nil."
  (cond
   ((eq djot-inline-image-max-width 'original) nil)
   ((and (integerp djot-inline-image-max-width)
         (> djot-inline-image-max-width 0))
    djot-inline-image-max-width)
   ((null djot-inline-image-max-width)
    (when-let* ((win (get-buffer-window (current-buffer) t))
                (w (window-body-width win t)))
      (max 100 (- w 32))))
   (t nil)))

(defun djot--image-create (file max-width)
  "Create an image descriptor for local FILE with optional MAX-WIDTH.
Return nil when graphical display or image decoding is unavailable."
  (when (display-graphic-p)
    (condition-case nil
        (if max-width
            (create-image file nil nil :max-width max-width)
          (create-image file))
      (error nil))))

(defun djot--image-collect-block (base data start limit acc)
  "Append image rows in source index DATA at BASE touching START..LIMIT to ACC."
  (let* ((rows (cdr data))
         (len (length rows))
         (i 0))
    (while (< i len)
      (let ((row (aref rows i)))
        (when (eq (djot--srow-type row) 'image)
          (let ((rbeg (+ base (djot--srow-beg row)))
                (rend (+ base (djot--srow-end row)))
                (close (djot--srow-close-beg row)))
            (when (and close (< rbeg limit) (> rend start))
              (push (list rbeg rend (+ base close)) acc)))))
      (setq i (1+ i))))
  acc)

(defun djot--image-collect-rows (beg end)
  "Return sorted (BEG END CLOSE-POS) entries for images in BEG..END."
  (let ((acc nil)
        (pmin (point-min))
        (pmax (point-max)))
    (save-match-data
      (let ((case-fold-search nil))
        (if djot-incremental-mode
            (save-restriction
              (widen)
              (djot--edit-refresh)
              (djot--map-source-blocks
               beg end
               (lambda (base data)
                 (setq acc (djot--image-collect-block
                            base data beg end acc)))))
          (let ((source (current-buffer)))
            (save-restriction
              (widen)
              (with-temp-buffer
                (insert-buffer-substring-no-properties source)
                (djot--edit-rebuild)
                (djot--map-source-blocks
                 beg end
                 (lambda (base data)
                   (setq acc (djot--image-collect-block
                              base data beg end acc))))))))))
    (let ((ordered (nreverse acc))
          (last-end 0)
          result)
      ;; Keep non-overlapping outermost images fully inside the restriction.
      (dolist (item ordered)
        (let ((rbeg (nth 0 item))
              (rend (nth 1 item)))
          (when (and (<= pmin rbeg) (<= rend pmax) (>= rbeg last-end))
            (push item result)
            (setq last-end rend))))
      (nreverse result))))

(defun djot--image-find-reusable (existing beg end file max-width)
  "Return a matching overlay from EXISTING for BEG..END, FILE and MAX-WIDTH."
  (let (match)
    (dolist (ov existing)
      (when (and (not match)
                 (= (overlay-start ov) beg)
                 (= (overlay-end ov) end)
                 (equal (overlay-get ov 'djot-image-file) file)
                 (equal (overlay-get ov 'djot-image-width) max-width))
        (setq match ov)))
    match))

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
  (if (not (display-graphic-p))
      0
    (let* ((existing (if force
                         (progn (djot--image-clear beg end t) nil)
                       (djot--image-overlays-in beg end)))
           (rows (djot--image-collect-rows beg end))
           (max-width (djot--image-max-width))
           (links-cell (cons nil nil))
           (doc-cell (cons nil nil))
           (count 0))
      (dolist (row rows)
        (pcase-let* ((`(,rbeg ,rend ,close-pos) row)
                     (target (djot--image-extract-target
                              rbeg rend close-pos links-cell doc-cell))
                     (file (djot--image-resolve-file target)))
          (when file
            (let ((reused (and existing
                               (djot--image-find-reusable
                                existing rbeg rend file max-width))))
              (if reused
                  (progn
                    (setq existing (delq reused existing)
                          count (1+ count)))
                (when-let* ((img (djot--image-create file max-width)))
                  (djot--image-put rbeg rend file max-width img)
                  (setq count (1+ count))))))))
      (dolist (stale existing)
        (delete-overlay stale))
      count)))

(defun djot--image-note-pending (beg end)
  "Expand pending inline image refresh markers to include BEG..END."
  (unless (markerp djot--image-pending-beg)
    (setq djot--image-pending-beg (make-marker)))
  (unless (markerp djot--image-pending-end)
    (setq djot--image-pending-end (make-marker))
    (set-marker-insertion-type djot--image-pending-end t))
  (let ((cur-beg (marker-position djot--image-pending-beg))
        (cur-end (marker-position djot--image-pending-end)))
    (set-marker djot--image-pending-beg (if cur-beg (min cur-beg beg) beg))
    (set-marker djot--image-pending-end (if cur-end (max cur-end end) end))))

(defun djot--image-run-pending (buffer)
  "Apply coalesced inline image updates in BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq djot--image-refresh-timer nil)
      (let ((full djot--image-pending-full)
            (pbeg (and (markerp djot--image-pending-beg)
                       (marker-position djot--image-pending-beg)))
            (pend (and (markerp djot--image-pending-end)
                       (marker-position djot--image-pending-end))))
        (djot--image-reset-pending)
        (when (and djot--inline-images-active (display-graphic-p))
          (if (or full (null pbeg) (null pend))
              (djot--image-refresh-range (point-min) (point-max))
            (let ((a (max (point-min) (min pbeg (point-max))))
                  (b (min (point-max) (max pend (point-min)))))
              (save-excursion
                (goto-char a)
                (setq a (line-beginning-position))
                (goto-char b)
                (setq b (min (point-max) (1+ (line-end-position)))))
              (when (< a b)
                (djot--image-refresh-range a b)))))))))

(defun djot--image-after-change (beg end _old-len)
  "Schedule an inline image refresh after editing BEG..END."
  (when djot--inline-images-active
    (unless djot--image-pending-full
      (let* ((local
              (and djot-incremental-mode
                   (save-restriction
                     (widen)
                     (djot--edit-provisional-damage beg end))))
             (def-like
              (save-excursion
                (goto-char beg)
                (let ((lbeg (line-beginning-position)))
                  (goto-char end)
                  (let ((lend (line-end-position)))
                    (goto-char lbeg)
                    (search-forward "]:" lend t))))))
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
        (add-hook 'after-change-functions #'djot--image-after-change nil t)
        (djot--image-refresh-range (point-min) (point-max) force))
    (remove-hook 'after-change-functions #'djot--image-after-change t)
    (setq djot--inline-images-active nil)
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
     ((not (display-graphic-p))
      (djot--image-apply-state nil)
      (message "Inline images require a graphical display"))
     (t
      (let ((count (djot--image-apply-state t force)))
        (message (if (= count 0)
                     "Djot inline images enabled (no local images found)"
                   (format "Djot inline images enabled (%d displayed)"
                           count))))))))

(defun djot--font-lock-row (row base start limit)
  "Apply the relative ROW at BASE within START..LIMIT.
The closing suffix includes the destination of a link or image."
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
           (djot--font-lock-paint
            to end (if (memq type '(link image)) 'djot-link-target 'djot-markup)
            start limit))
         (when (and djot-hide-markup
                    (djot--markup-concealable-p type open close from to))
           (djot--font-lock-conceal beg end (and open from) (and close to)
                                    start limit)))))))

(defun djot--font-lock-block (base data start limit)
  "Paint DATA at BASE in source order so inner styles take precedence."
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

(defun djot--font-lock-match (limit)
  "Fontify all Djot markup from point to LIMIT in one matcher pass."
  (let ((start (point)))
    (when (or djot-hide-markup djot--markup-concealed-p)
      (djot--markup-clear-range start limit)
      (when-let* ((_ (and djot-hide-markup djot-hide-markup-auto-reveal))
                  (pt (djot--markup-active-point))
                  (_ (and (<= start pt) (< pt limit))))
        (setq djot--revealed-spans nil
              djot--revealed-tick nil)
        (djot--markup-set-bounds nil nil)))
    (save-match-data
      (if (and djot-incremental-mode (not (buffer-narrowed-p)))
          (djot--map-source-blocks
           start limit (lambda (base data)
                         (djot--font-lock-block base data start limit)))
        ;; Use a disposable index when the user disabled caching.
        (let ((source (current-buffer)) (offset (1- (point-min))))
          (with-temp-buffer
            (insert-buffer-substring-no-properties source)
            (let ((case-fold-search nil)) (djot--edit-rebuild))
            (djot--map-source-blocks
             (- start offset) (- limit offset)
             (lambda (base data)
               (with-current-buffer source
                 (djot--font-lock-block
                  (+ base offset) data start limit)))))))))
  ;; Faces have already been applied.  Let Font Lock run other keywords.
  nil)

(defconst djot--font-lock-keywords '(djot--font-lock-match))
(defvar-local djot--font-lock-tick nil)
(defvar font-lock-beg)
(defvar font-lock-end)

(defun djot--font-lock-extend ()
  "Extend the Font Lock region to include text awaiting repaint.
On the first request there are no old faces to repair.  Read nested
positions only for the requested portion of the buffer."
  (let* ((tick (buffer-chars-modified-tick))
         (damage (djot--edit-take-damage))
         (changed (and djot--font-lock-tick
                       (not (eq tick djot--font-lock-tick)))))
    (setq djot--font-lock-tick tick)
    (when (and changed damage
               (or (< (car damage) font-lock-beg)
                   (> (cdr damage) font-lock-end)))
      (setq font-lock-beg (min font-lock-beg (car damage))
            font-lock-end (max font-lock-end (cdr damage)))
      t)))

(defun djot--font-lock-after-change (beg end _old-length)
  "Tell JIT Lock what to mark stale for BEG..END without parsing in a hook.
The next fontification checks the actual extent after refreshing."
  (when (and (bound-and-true-p jit-lock-mode) djot--font-lock-tick)
    (save-restriction
      (widen)
      (or (djot--edit-provisional-damage beg end)
          (cons (point-min) (point-max))))))

;;;; Outline minor mode

(defvar-local djot--outline-index nil
  "Character modification tick and sorted heading prefix ranges.")

(defun djot--outline-prefixes ()
  "Return (LINE-START . MARKER-END) pairs for document headings.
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
              (let ((heading (aref entries i)))
                (goto-char (cadr heading))
                (aset entries i (cons (line-beginning-position)
                                      (+ (point) (car heading))))))
            (setq djot--outline-index (cons tick entries))))))
    (cdr djot--outline-index)))

(defun djot--outline-search (&optional bound move backward looking-at)
  "Find a section heading as specified by `outline-search-function'.
BOUND, MOVE, BACKWARD, and LOOKING-AT follow that protocol.  Include
indentation in the match so motion always lands at line start."
  (let* ((backward (and backward (not looking-at)))
         (index (djot--outline-prefixes))
         (pos (point)) (lo 0) (hi (length index))
         (limit (or bound (if backward (point-min) (point-max)))))
    ;; Forward matches must start at or after POS.  Backward matches
    ;; must end at or before POS, including the entire hash prefix.
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2)) (entry (aref index mid)))
        (if (if backward (<= (cdr entry) pos) (< (car entry) pos))
            (setq lo (1+ mid))
          (setq hi mid))))
    (let* ((i (if backward (1- lo) lo))
           (hit (and (<= 0 i) (< i (length index)) (aref index i))))
      (cond
       ((and hit (<= (point-min) (car hit)) (<= (cdr hit) (point-max))
             (cond (looking-at (= pos (car hit)))
                   (backward (>= (car hit) limit))
                   (t (<= (cdr hit) limit))))
        (set-match-data (list (car hit) (cdr hit) (current-buffer)))
        (unless looking-at (goto-char (if backward (car hit) (cdr hit))))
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
          "\\|(?[0-9A-Za-z]+[.)]\\(?:[ \t]\\|$\\)"
          "\\)")
  "Fast regexp matching lines that may open a foldable Djot element.")

(defvar-local djot--fold-global-state nil
  "Last global folding cycle state (`overview', `contents', or `all').")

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

(defun djot--fold-make (beg end kind)
  "Create a `djot-fold' overlay of KIND covering BEG..END."
  (when (< beg end)
    (djot--fold-clear beg end)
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

(defun djot--fold-reveal-point (&optional pos)
  "Remove any `djot-fold' overlays hiding POS (default point)."
  (let ((p (or pos (point))))
    (dolist (ov (overlays-at p))
      (when (overlay-get ov 'djot-fold)
        (delete-overlay ov)))
    (when (> p (point-min))
      (dolist (ov (overlays-at (1- p)))
        (when (and (overlay-get ov 'djot-fold)
                   (< (overlay-start ov) p (overlay-end ov)))
          (delete-overlay ov))))))

(defun djot--fold-trim-end (beg end &optional trim-blanks)
  "Trim trailing newline from BEG..END, optionally skipping trailing blanks.
When TRIM-BLANKS is non-nil, stop at the end of the last non-blank line."
  (let ((e (min end (point-max))))
    (when (and (> e beg) (eq (char-before e) ?\n))
      (setq e (1- e))
      (when (and (> e beg) (eq (char-before e) ?\r))
        (setq e (1- e))))
    (when (and trim-blanks (> e beg))
      (save-excursion
        (goto-char e)
        (while (and (> (point) beg)
                    (progn
                      (beginning-of-line)
                      (skip-chars-forward " \t\r" e)
                      (>= (point) e)))
          (beginning-of-line)
          (when (> (point) beg)
            (setq e (1- (point)))
            (when (and (> e beg) (eq (char-before e) ?\r))
              (setq e (1- e)))
            (goto-char e)))))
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
          (when (and (<= lower hbeg) (< hbeg upper))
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

(defun djot--fold-heading-sub-end (headings idx eol)
  "Return the fold end position for HEADINGS[IDX] whose line ends at EOL."
  (let* ((end-idx (djot--fold-subtree-end-idx headings idx))
         (n (length headings))
         (limit (if (< end-idx n)
                    (djot--heading-block-beg (aref headings end-idx))
                  (point-max))))
    (djot--fold-trim-end eol (min limit (point-max)))))

(defun djot--fold-direct-children (headings idx end-idx)
  "Return direct child indices in HEADINGS[IDX+1..END-IDX)."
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
        (eol (line-end-position)))
    (when (save-excursion
            (goto-char bol)
            (skip-chars-forward " \t" eol)
            (and (< (point) eol) (eq (char-after) ?#)))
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
              (list 'heading headings found eol sub-end))))))))

(defun djot--fold-block-target ()
  "Return `(block EOL FOLD-END)' when point is on a foldable block opener."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (upper (point-max))
         (probe (djot--line-probe-pos bol eol))
         (path (nreverse (copy-sequence
                          (save-excursion
                            (goto-char probe)
                            (djot-source-path-at-point)))))
         found)
    (while (and path (not found))
      (let* ((node (pop path))
             (type (plist-get node :type)))
        (when (memq type '(code-block raw-block div blockquote
                                      list-item footnote-definition))
          (let* ((open (plist-get node :open))
                 (start (if (memq type '(code-block raw-block div list-item))
                            (or (car open) (plist-get node :beg))
                          (plist-get node :beg))))
            (when (and start (<= bol start eol))
              (let ((fend (djot--fold-trim-end
                           eol (min upper (plist-get node :end))
                           (eq type 'list-item))))
                (when (< eol fend)
                  (setq found (list 'block eol fend)))))))))
    found))

(defun djot--fold-target-at-point ()
  "Return the foldable heading or block descriptor at point, or nil."
  (or (djot--fold-heading-target)
      (djot--fold-block-target)))

(defun djot--fold-maybe-p ()
  "Return non-nil when point is on a foldable Djot heading or block opener."
  (let ((bol (line-beginning-position))
        (eol (line-end-position)))
    (when (< bol eol)
      (let ((line (buffer-substring-no-properties bol eol)))
        (and (let ((case-fold-search nil))
               (string-match-p djot--fold-line-re line))
             (not (null (djot--fold-target-at-point))))))))

(defun djot--fold-cycle-heading (headings idx eol sub-end)
  "Cycle visibility for HEADINGS[IDX] across EOL..SUB-END."
  (let* ((end-idx (djot--fold-subtree-end-idx headings idx))
         (children (djot--fold-direct-children headings idx end-idx))
         (at-eol (djot--fold-at-eol eol))
         (has-child-fold (and (not at-eol)
                              (djot--fold-overlays-in eol sub-end 'heading))))
    (cond
     (at-eol
      (djot--fold-clear eol sub-end)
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
      (message "SUBTREE"))
     (t
      (djot--fold-make eol sub-end 'heading)
      (message "FOLDED")))))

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
         (setq djot--fold-global-state nil)
         (djot--fold-cycle-heading headings idx eol sub-end))
        (`(block ,eol ,fend)
         (setq djot--fold-global-state nil)
         (if-let* ((ov (djot--fold-at-eol eol)))
             (progn
               (delete-overlay ov)
               (message "OPEN"))
           (djot--fold-make eol fend 'block)
           (message "FOLDED")))
        (_ (message "Nothing to fold at point"))))))

(defun djot-fold-show-all ()
  "Expand all Djot folds in the accessible portion of the buffer."
  (interactive)
  (djot--fold-clear (point-min) (point-max))
  (setq djot--fold-global-state 'all)
  (message "SHOW ALL"))

(defun djot--fold-global-blocks ()
  "Fold all multi-line foldable top-level blocks in the accessible region."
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
          (let* ((block (djot-block-at-point))
                 (type (plist-get block :type))
                 (beg (plist-get block :beg))
                 (end (plist-get block :end)))
            (if (not (and beg end (< beg end)))
                (progn (forward-line 1) (setq pos (max (1+ pos) (point))))
              (when (and (memq type '(code-block raw-block div blockquote
                                                 footnote-definition))
                         (<= lower beg) (< beg upper))
                (goto-char beg)
                ;; Skip leading attribute lines to land on the actual opener.
                (while (and (< (point) end)
                            (eq (char-after (progn
                                              (skip-chars-forward " \t")
                                              (point)))
                                ?{))
                  (forward-line 1))
                (when (< (point) end)
                  (let* ((eol (line-end-position))
                         (fend (djot--fold-trim-end eol (min upper end))))
                    (when (djot--fold-make eol fend 'block)
                      (setq folded t)))))
              (setq pos (max (1+ pos) end)))))))
    folded))

(defun djot-global-cycle ()
  "Cycle global Djot visibility through OVERVIEW, CONTENTS and SHOW ALL."
  (interactive)
  (let* ((lower (point-min))
         (upper (point-max))
         (headings (djot--fold-visible-headings))
         (n (length headings))
         (has-folds (djot--fold-overlays-in lower upper)))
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
      ;; Enter OVERVIEW: fold every top-level (minimum-level) heading.
      (let ((top-level (car (aref headings 0)))
            (folded nil))
        (dotimes (i n)
          (setq top-level (min top-level (car (aref headings i)))))
        (dotimes (i n)
          (when (= (car (aref headings i)) top-level)
            (let* ((eol (djot--fold-heading-eol (aref headings i)))
                   (sub-end (djot--fold-heading-sub-end headings i eol)))
              (when (djot--fold-make eol sub-end 'heading)
                (setq folded t)))))
        (if folded
            (progn
              (setq djot--fold-global-state 'overview)
              (message "OVERVIEW"))
          (setq djot--fold-global-state 'all)
          (message "SHOW ALL"))))
     ((eq djot--fold-global-state 'overview)
      ;; Enter CONTENTS when multiple heading levels exist, else SHOW ALL.
      (let ((top-level (car (aref headings 0)))
            (multi nil))
        (dotimes (i n)
          (let ((lvl (car (aref headings i))))
            (when (/= lvl top-level) (setq multi t))))
        (if (not multi)
            (djot-fold-show-all)
          (djot--fold-clear lower upper)
          (dotimes (i n)
            (let* ((eol (djot--fold-heading-eol (aref headings i)))
                   (next-beg (if (< (1+ i) n)
                                 (djot--heading-block-beg
                                  (aref headings (1+ i)))
                               upper))
                   (fend (djot--fold-trim-end eol (min next-beg upper))))
              (djot--fold-make eol fend 'heading)))
          (setq djot--fold-global-state 'contents)
          (message "CONTENTS"))))
     (t
      (djot-fold-show-all)))))

;;;; Following links and Xref backend

(defun djot--visit-link (buffer pos)
  "Visit POS in BUFFER, saving the origin in the standard xref history."
  (xref-push-marker-stack)
  (unless (eq buffer (current-buffer)) (switch-to-buffer buffer))
  (when pos
    (unless (<= (point-min) pos (point-max)) (widen))
    (goto-char pos)
    (djot--fold-reveal-point pos)
    (when (and (bound-and-true-p outline-minor-mode)
               (eq (get-char-property pos 'invisible) 'outline))
      (save-restriction
        (widen)
        (outline-show-entry)))))

(defun djot--follow-file (target)
  "Visit local file TARGET, optionally jumping to a Djot heading fragment."
  (let* ((hash (string-search "#" target))
         (path (djot--decode-link (substring target 0 hash)))
         (file (expand-file-name path))
         (fragment (and hash (djot--decode-link (substring target (1+ hash))))))
    (unless (and (not (file-remote-p file)) (file-regular-p file)
                 (file-readable-p file))
      (user-error "No readable local file: %s" path))
    (let* ((buffer (find-file-noselect file))
           (pos (when fragment
                  (with-current-buffer buffer
                    (and (derived-mode-p 'djot-mode)
                         (djot--link-at-point fragment))))))
      (when (and fragment (not pos))
        (user-error "No Djot heading with ID %s" fragment))
      (djot--visit-link buffer pos))))

(defun djot-follow-link ()
  "Follow the innermost Djot link, image or footnote at point.
Jump to a reference definition or heading, visit a local file, or
open a web or mail link with `browse-url'.  Use \\[xref-go-back] to
return after a jump.  Widen if the destination is outside narrowing."
  (interactive)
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
     (t (djot--follow-file target)))))

(defun djot--xref-definitions-table ()
  "Return a hash table mapping definition identifiers to buffer positions.
Keys are normalized link labels, `[^name]' for footnotes, and `#id' for
heading anchors, following the parser's effective definition rules."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (let* ((case-fold-search nil)
               (locations (make-hash-table :test #'eq))
               (on-def
                (lambda (table key source offset)
                  (djot--navigation-record
                   locations table key source offset)))
               (obs (djot--make-observer nil nil on-def nil))
               (parser (djot--edit-parser 1 (point-max) obs))
               (ctx (djot--parser-ctx parser))
               (defs (make-hash-table :test #'equal)))
          (while (djot-parser-next parser))
          (let ((links-map (gethash (djot--ctx-links ctx) locations))
                (heads (gethash 'heading locations)))
            ;; Record heading aliases first so explicit link defs win on ties.
            (when heads
              (maphash (lambda (k entry)
                         (let ((url (car entry)))
                           (when (and (stringp url) (string-prefix-p "#" url))
                             (when-let* ((pos (gethash (substring url 1)
                                                       heads)))
                               (puthash k pos defs)))))
                       (djot--ctx-links ctx)))
            (when links-map
              (maphash (lambda (k pos)
                         (when (integerp pos) (puthash k pos defs)))
                       links-map))
            (when-let* ((notes (gethash (djot--ctx-footnotes ctx) locations)))
              (maphash (lambda (k pos)
                         (when (integerp pos)
                           (puthash (concat "[^" k "]") pos defs)))
                       notes))
            (when heads
              (maphash (lambda (k pos)
                         (when (integerp pos)
                           (puthash (concat "#" k) pos defs)))
                       heads)))
          defs)))))

(defun djot--definition-at-point (node)
  "Return the canonical xref identifier for definition NODE, or nil.
NODE is a source-path entry of type `link-definition',
`footnote-definition' or `heading'."
  (when-let* ((type (plist-get node :type))
              (target (if (eq type 'heading)
                          (car (plist-get node :open))
                        (plist-get node :beg))))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (let* ((case-fold-search nil)
                 found
                 (on-def
                  (lambda (table key _source offset)
                    (when (and offset (= (1+ offset) target)
                               (eq (eq table 'heading) (eq type 'heading)))
                      (setq found
                            (pcase type
                              ('heading (concat "#" key))
                              ('footnote-definition (concat "[^" key "]"))
                              (_ key))))))
                 (obs (djot--make-observer nil nil on-def nil))
                 (parser (djot--edit-parser 1 (point-max) obs)))
            (while (and (not found) (djot-parser-next parser)))
            (unless found
              (djot--navigation-unused-notes parser))
            found))))))

(defun djot--xref-ref-mode (identifier)
  "Return `(MODE . WANT)' describing xref reference search for IDENTIFIER."
  (cond
   ((and (string-prefix-p "[^" identifier)
         (string-suffix-p "]" identifier)
         (> (length identifier) 3))
    (cons 'footnote (djot--normalize-ref (substring identifier 2 -1))))
   ((and (string-prefix-p "#" identifier)
         (> (length identifier) 1))
    (cons 'anchor (djot--decode-link (substring identifier 1))))
   (t
    (cons 'link (djot--normalize-ref identifier)))))

(defun djot--xref-event-url (ev)
  "Return the effective link or image destination URL of opener event EV."
  (when (and (eq (car ev) 'start) (memq (cadr ev) '(link image)))
    (let ((meta (nth 2 ev)))
      (if (eq (cadr ev) 'image)
          (plist-get meta :src)
        (or (cdr (assoc "href" (plist-get meta :attrs)))
            (plist-get meta :href))))))

(defun djot--xref-inline-key (type text beg end from to ctx)
  "Return normalized reference key for TYPE in TEXT[BEG..END) or nil.
FROM..TO bounds the label text; CTX supplies heading-ID normalization."
  (when (and (memq type '(link image)) (< beg end) (/= (aref text beg) ?<))
    (let* ((pairs (djot--inline-pairs text beg end))
           (suffix (djot--label-suffix text (1+ to) end pairs
                                       (eq type 'image))))
      (when (and suffix (eq (djot--suffix-kind suffix) 'reference))
        (let* ((label (or (djot--suffix-target suffix)
                          (djot--heading-id-text
                           (substring text from to) ctx)))
               (key (djot--normalize-ref label)))
          (unless (string-empty-p key) key))))))

(defun djot--xref-references (identifier)
  "Return sorted buffer positions referencing IDENTIFIER in the full buffer.
IDENTIFIER uses `[^name]' for footnotes, `#id' for document anchors, a
normalized label for reference links and images, or a direct URL."
  (when (and (stringp identifier) (not (string-empty-p identifier)))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (pcase-let* ((case-fold-search nil)
                       (`(,mode . ,want) (djot--xref-ref-mode identifier))
                       (ctx nil)
                       (ref-hits nil)
                       (url-hits nil)
                       (on-inline
                        (when (eq mode 'link)
                          (lambda (type text smap beg end from to)
                            (when (equal (djot--xref-inline-key
                                          type text beg end from to ctx)
                                         want)
                              (when-let* ((a (djot--slice-map-pos smap beg)))
                                (push (1+ a) ref-hits))))))
                       (on-ref
                        (lambda (_text smap beg end cell)
                          (when-let* ((a (and (< beg end)
                                              (djot--slice-map-pos smap beg)))
                                      (ev (car cell)))
                            (pcase mode
                              ('footnote
                               (when (and (eq (car ev) 'footnote-ref)
                                          (equal (cadr ev) want))
                                 (push (1+ a) ref-hits)))
                              ('anchor
                               (when-let* (((eq (cadr ev) 'link))
                                           (url (djot--xref-event-url ev))
                                           ((stringp url))
                                           ((> (length url) 1))
                                           ((eq (aref url 0) ?#))
                                           ((equal (djot--decode-link
                                                    (substring url 1))
                                                   want)))
                                 (push (1+ a) ref-hits)))
                              ('link
                               (when (equal (djot--xref-event-url ev)
                                            identifier)
                                 (push (1+ a) url-hits)))))))
                       (obs (djot--make-observer nil on-inline nil on-ref))
                       (parser (djot--edit-parser 1 (point-max) obs)))
            (setq ctx (djot--parser-ctx parser))
            (while (djot-parser-next parser))
            (djot--navigation-unused-notes parser obs)
            (let ((hits (if (or (not (eq mode 'link))
                                ref-hits
                                (gethash want (djot--ctx-links ctx)))
                            ref-hits
                          url-hits)))
              (cl-delete-duplicates (sort hits #'<)))))))))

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
  (when (and (stringp target)
             (not (string-empty-p target))
             (or (file-name-absolute-p target)
                 (not (let ((case-fold-search t))
                        (string-match-p "\\`[a-z][a-z0-9+.-]*:" target)))))
    (let* ((hash (string-search "#" target))
           (path (djot--decode-link (substring target 0 hash)))
           (file (and (not (string-empty-p path)) (expand-file-name path)))
           (fragment (and hash
                          (djot--decode-link (substring target (1+ hash))))))
      (when (and file (not (file-remote-p file))
                 (file-regular-p file) (file-readable-p file))
        (if-let* ((buf (find-buffer-visiting file)))
            (let ((pos (if fragment
                           (with-current-buffer buf
                             (and (derived-mode-p 'djot-mode)
                                  (djot--link-at-point fragment)))
                         1)))
              (when pos (list (djot--xref-make-local buf pos))))
          (when (or (not fragment)
                    (string-match-p "\\.dj\\(?:ot\\)?\\'" file))
            (with-temp-buffer
              (insert-file-contents file)
              (let ((pos (if fragment (djot--link-at-point fragment) 1)))
                (when pos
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
                           (xref-make-file-location file line col)))))))))))))

(defun djot--xref-identifier-from-node (node)
  "Extract a readable identifier string for link/image/footnote NODE."
  (save-match-data
    (let* ((type (plist-get node :type))
           (beg (plist-get node :beg))
           (end (plist-get node :end))
           (open (plist-get node :open))
           (close (plist-get node :close))
           (label (and open close (<= (cdr open) (car close))
                       (buffer-substring-no-properties (cdr open) (car close))))
           (suffix (and close (buffer-substring-no-properties
                               (car close) (cdr close)))))
      (cond
       ((and (eq type 'footnote-ref) label)
        (concat "[^" label "]"))
       ((and open (eq (char-after beg) ?<) label)
        label)
       ((and suffix
             (string-match "\\`\\](\\(\\(?:\\\\.\\|[^)\n]\\)*\\))" suffix)
             (not (string-empty-p (match-string 1 suffix))))
        (match-string 1 suffix))
       ((and suffix (string-match "\\`\\]\\[\\([^]\n]+\\)\\]" suffix))
        (match-string 1 suffix))
       ((and suffix (string-prefix-p "][]" suffix) label)
        (let* ((ctx (djot--make-ctx :links (make-hash-table :test #'equal)))
               (plain (djot--normalize-ref (djot--heading-id-text label ctx))))
          (if (string-empty-p plain) (string-trim label) plain)))
       ((and label (not (string-empty-p (string-trim label))))
        (string-trim label))
       (t (buffer-substring-no-properties beg end))))))

(cl-defmethod xref-backend-identifier-at-point ((_backend (eql djot)))
  "Return the Djot link, footnote or definition identifier at point, or nil."
  (save-excursion
    (when (and (eobp) (not (bolp))) (backward-char))
    (let ((pos (point))
          (path (djot-source-path-at-point))
          node def-node)
      (dolist (item path)
        (let ((type (plist-get item :type)))
          (cond
           ((memq type '(link image footnote-ref)) (setq node item))
           ((memq type '(link-definition heading)) (setq def-node item)))))
      (cond
       (node
        (let ((id (djot--xref-identifier-from-node node)))
          (when (and id (not (string-empty-p id)))
            (propertize id 'djot--xref
                        (list (current-buffer) pos
                              (buffer-chars-modified-tick))))))
       (t
        (let ((tail (car (last path))))
          (when (and (null def-node)
                     (eq (plist-get tail :type) 'footnote-definition))
            (setq def-node tail)))
        (when def-node
          (djot--definition-at-point def-node)))))))

(cl-defmethod xref-backend-identifier-completion-table ((_backend (eql djot)))
  "Return all resolvable link, footnote and heading definitions in this buffer."
  (let ((defs (djot--xref-definitions-table))
        keys)
    (maphash (lambda (k _v) (push k keys)) defs)
    (sort keys #'string<)))

(defun djot--xref-lookup-name (identifier)
  "Resolve plain IDENTIFIER string against definitions in the current buffer."
  (let* ((defs (djot--xref-definitions-table))
         (pos (or (gethash identifier defs)
                  (cond
                   ((and (string-prefix-p "[^" identifier)
                         (string-suffix-p "]" identifier)
                         (> (length identifier) 3))
                    (gethash (concat "[^"
                                     (djot--normalize-ref
                                      (substring identifier 2 -1))
                                     "]")
                             defs))
                   ((string-prefix-p "#" identifier)
                    (gethash (concat "#"
                                     (djot--decode-link
                                      (substring identifier 1)))
                             defs))
                   (t
                    (gethash (djot--normalize-ref identifier) defs))))))
    (if pos
        (list (djot--xref-make-local (current-buffer) pos))
      (djot--xref-resolve-file identifier))))

(cl-defmethod xref-backend-definitions ((_backend (eql djot)) identifier)
  "Find the Djot definition or anchor corresponding to IDENTIFIER."
  (let ((ctx (get-text-property 0 'djot--xref identifier)))
    (if (and ctx
             (eq (car ctx) (current-buffer))
             (eq (nth 2 ctx) (buffer-chars-modified-tick)))
        (let ((target (save-excursion
                        (goto-char (cadr ctx))
                        (djot--link-at-point))))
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

;;;; Eldoc context hints

(defun djot--eldoc-node-info (ctx locations type text beg end from to)
  "Describe TYPE link or footnote in TEXT[BEG..END) (label FROM..TO) for Eldoc.
Resolve definitions against CTX and recorded LOCATIONS."
  (cond
   ((eq type 'footnote-ref)
    (let ((key (djot--normalize-ref (substring text from to))))
      (list :kind 'footnote :key key
            :pos (djot--navigation-lookup
                  locations (djot--ctx-footnotes ctx) key))))
   ((eq (aref text beg) ?<)
    (let ((url (substring text from to)))
      (list :kind 'link
            :url (if (string-search ":" url) url (concat "mailto:" url)))))
   (t
    (let* ((pairs (djot--inline-pairs text beg end))
           (suffix (djot--label-suffix text (1+ to) end pairs
                                       (eq type 'image)))
           (target (and suffix (djot--suffix-target suffix))))
      (pcase (and suffix (djot--suffix-kind suffix))
        ('inline
         (cond
          ((or (null target) (string-empty-p target)) nil)
          ((and (not (eq type 'image)) (string-prefix-p "#" target))
           (let ((frag (djot--decode-link (substring target 1))))
             (list :kind 'anchor :frag frag
                   :pos (djot--navigation-lookup locations 'heading frag))))
          (t (list :kind (if (eq type 'image) 'image 'link)
                   :url (substring-no-properties target)))))
        ('reference
         (let* ((label (or target (djot--heading-id-text
                                   (substring text from to) ctx)))
                (key (djot--normalize-ref label))
                (links (djot--ctx-links ctx))
                (entry (and (not (string-empty-p key)) (gethash key links)))
                (url (and entry (car entry)))
                (pos (and entry (djot--navigation-lookup locations links key)))
                (apos (and (stringp url) (string-prefix-p "#" url)
                           (djot--navigation-lookup
                            locations 'heading
                            (djot--decode-link (substring url 1))))))
           (unless (string-empty-p key)
             (list :kind 'ref :image (eq type 'image) :key key
                   :url (and (stringp url) (substring-no-properties url))
                   :pos pos :anchor-pos apos)))))))))

(defun djot--eldoc-scan-full (pos)
  "Resolve full-buffer Eldoc metadata for 0-based buffer offset POS."
  (save-restriction
    (widen)
    (let* ((locations (make-hash-table :test #'eq))
           ctx info
           (on-def
            (lambda (table key source offset)
              (djot--navigation-record locations table key source offset)))
           (on-inline
            (lambda (type text smap beg end from to)
              (when-let* (((memq type '(link image footnote-ref)))
                          (a (and (< beg end) (djot--slice-map-pos smap beg)))
                          ((<= a pos))
                          (b (djot--slice-map-end smap text end))
                          ((< pos b)))
                (setq info (djot--eldoc-node-info
                            ctx locations type text beg end from to)))))
           (obs (djot--make-observer nil on-inline on-def nil))
           (parser (djot--edit-parser 1 (point-max) obs)))
      (setq ctx (djot--parser-ctx parser))
      (while (djot-parser-next parser))
      (unless info
        (djot--navigation-unused-notes
         parser (djot--make-observer nil on-inline nil nil)))
      ;; Resolve heading anchors even when the link precedes it.
      (when (and info (eq (plist-get info :kind) 'anchor)
                 (null (plist-get info :pos)))
        (plist-put info :pos
                   (djot--navigation-lookup
                    locations 'heading (plist-get info :frag))))
      (when (and info (eq (plist-get info :kind) 'ref)
                 (null (plist-get info :anchor-pos))
                 (stringp (plist-get info :url))
                 (string-prefix-p "#" (plist-get info :url)))
        (plist-put info :anchor-pos
                   (djot--navigation-lookup
                    locations 'heading
                    (djot--decode-link (substring (plist-get info :url) 1)))))
      info)))

(defun djot--eldoc-at-point ()
  "Return a plist describing the Djot link, image or footnote at point, or nil."
  (save-excursion
    (save-match-data
      (let ((case-fold-search nil)
            node)
        (dolist (item (djot-source-path-at-point))
          (when (memq (plist-get item :type) '(link image footnote-ref))
            (setq node item)))
        (when node
          (let* ((pos (1- (point)))
                 (fast (and djot-incremental-mode (not (buffer-narrowed-p))
                            (djot--link-at-point-local pos))))
            (cond
             ((eq fast 'none) nil)
             ((stringp fast)
              (list :kind (if (eq (plist-get node :type) 'image) 'image 'link)
                    :url fast))
             (t (djot--eldoc-scan-full pos)))))))))

(defun djot--eldoc-trim (text)
  "Collapse whitespace in TEXT and truncate it for a single-line Eldoc hint."
  (let ((clean (replace-regexp-in-string
                "[ \t\r\n]+" " "
                (string-trim (substring-no-properties text)))))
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
        (let ((line (buffer-substring-no-properties
                     (if footnote pos (line-beginning-position))
                     (line-end-position))))
          (when footnote
            (when (string-match "\\`\\[\\^[^]\n]+\\]:[ \t]*" line)
              (setq line (substring line (match-end 0))))
            (when (string-empty-p (string-trim line))
              (forward-line 1)
              (while (and (not (eobp))
                          (looking-at "[ \t>]*$"))
                (forward-line 1))
              (when (and (not (eobp))
                         (looking-at "[ \t>]*[ \t]+\\([^ \t\n].*\\)"))
                (setq line (match-string-no-properties 1)))))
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
                  (let ((frag (plist-get info :frag))
                        (pos (plist-get info :pos)))
                    (if pos
                        (format "#%s -> %s" frag (djot--eldoc-summary pos))
                      (format "Unknown anchor: #%s" frag))))
                 ('footnote
                  (let ((key (plist-get info :key))
                        (pos (plist-get info :pos)))
                    (if pos
                        (let ((body (djot--eldoc-summary pos t)))
                          (if (string-empty-p body)
                              (format "[^%s]" key)
                            (format "[^%s]: %s" key body)))
                      (format "Undefined footnote: [^%s]" key))))
                 ('ref
                  (let ((key (plist-get info :key))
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

;;;; Completion at point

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
  (let ((tail (buffer-substring-no-properties open-beg pos))
        (re (concat "\\`\\(?:`\\{3,\\}\\|~\\{3,\\}\\)"
                    "[ \t]*\\([A-Za-z0-9_+.#-]*\\)\\'")))
    (when (string-match re tail)
      (let* ((start (+ open-beg (match-beginning 1)))
             (langs (delete-dups
                     (sort (mapcar #'car djot-code-block-mode-alist)
                           #'string<))))
        (list start pos langs
              :exclusive 'no
              :annotation-function
              (lambda (lang)
                (when-let* ((mode (djot--code-block-mode lang)))
                  (format " (%s)" mode))))))))

(defun djot--capf-definitions (kind start end)
  "Return a CAPF table for KIND (`ref', `footnote' or `anchor') at START..END."
  (let ((defs (djot--xref-definitions-table))
        (positions (make-hash-table :test #'equal))
        cands)
    (maphash
     (lambda (key pos)
       (pcase kind
         ('footnote
          (when (and (string-prefix-p "[^" key) (string-suffix-p "]" key)
                     (> (length key) 3))
            (let ((name (substring key 2 -1)))
              (push name cands)
              (puthash name pos positions))))
         ('anchor
          (when (and (string-prefix-p "#" key) (> (length key) 1))
            (let ((id (substring key 1)))
              (push id cands)
              (puthash id pos positions))))
         ('ref
          (unless (or (string-prefix-p "#" key)
                      (and (string-prefix-p "[^" key)
                           (string-suffix-p "]" key)))
            (push key cands)
            (puthash key pos positions)))))
     defs)
    (when cands
      (let ((buf (current-buffer)))
        (list start end (sort cands #'string<)
              :exclusive 'no
              :annotation-function
              (lambda (cand)
                (when-let* (((buffer-live-p buf))
                            (pos (gethash cand positions)))
                  (with-current-buffer buf
                    (when (<= 1 pos (point-max))
                      (djot--capf-annotation
                       (djot--eldoc-summary pos (eq kind 'footnote))))))))))))

(defun djot--completion-at-point ()
  "Complete Djot references, footnotes, document anchors and code languages."
  (let* ((case-fold-search nil)
         (pos (point))
         (lbeg (line-beginning-position)))
    (when (> pos lbeg)
      (save-match-data
        (let* ((probe (if (and (> pos (point-min)) (or (eobp) (eolp)))
                          (1- pos)
                        pos))
               (path (save-excursion
                       (goto-char probe)
                       (djot-source-path-at-point)))
               cb raw blocked)
          (dolist (item path)
            (let ((type (plist-get item :type)))
              (cond
               ((eq type 'code-block) (setq cb item))
               ((eq type 'raw-block) (setq raw item))
               ((memq type '(code raw-inline inline-math
                                  display-math comment))
                (setq blocked t)))))
          (cond
           (raw nil)
           (cb
            (let ((open (plist-get cb :open)))
              (when (and open (<= lbeg (cdr open)) (<= (car open) pos))
                (djot--capf-code-language (car open) pos))))
           (blocked nil)
           (t
            (let ((line (buffer-substring-no-properties lbeg pos)))
              (cond
               ((and (string-match "\\]\\[\\([^]\n]*\\)\\'" line)
                     (not (djot--escaped-at-p line (match-beginning 0))))
                (djot--capf-definitions
                 'ref (+ lbeg (match-beginning 1)) pos))
               ((and (string-match "\\[\\^\\([^]\n]*\\)\\'" line)
                     (not (djot--escaped-at-p line (match-beginning 0))))
                (djot--capf-definitions
                 'footnote (+ lbeg (match-beginning 1)) pos))
               ((and (string-match "\\](#\\([^) \t\n]*\\)\\'" line)
                     (not (djot--escaped-at-p line (match-beginning 0))))
                (djot--capf-definitions
                 'anchor (+ lbeg (match-beginning 1)) pos)))))))))))

;;;; Heading level changes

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

(defun djot--heading-prefix-edits (heading delta edits)
  "Prepend marker edits for HEADING shifted by DELTA to EDITS, last line first."
  (pcase-let ((`(,depth ,beg ,_ ,end) heading))
    (goto-char beg)
    ;; A continuation may omit the prefix or start with literal #tag.
    (mapc (lambda (line)
            (when (djot--heading-match line)
              (let ((start (+ (point) (djot--first-nonblank-pos line))))
                (push (cons (+ start depth -1) (and (> delta 0) "#")) edits)))
            (forward-line 1))
          (djot--edit-read-lines beg end)))
  edits)

(defun djot--heading-edits (delta subtree)
  "Plan heading edits for DELTA (and SUBTREE) in descending position order.
An edit is (POSITION . STRING) for insertion or (POSITION) to remove
one hash.  Inspect the full document but respect the editing restriction."
  (let ((lower (point-min)) (upper (point-max)) edits)
    (save-restriction
      (widen)
      (let ((pos (if (and (eobp) (not (bolp))) (1- (point)) (point)))
            (rest (djot--headings t)) previous last)
        (while (and rest (<= (nth 3 (car rest)) pos))
          (setq previous (pop rest)))
        (when rest (goto-char (cadar rest)))
        (unless (and rest (<= (line-beginning-position) pos))
          (user-error "Point is not on a Djot section heading"))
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
              (unless (<= lower (cadr last) end upper)
                (user-error "Heading extends outside the restriction")))
            (setq edits (djot--heading-prefix-edits last delta edits)))
          (when-let* ((gap (djot--heading-separator last (car rest) delta)))
            (push gap edits)))))
    (dolist (edit edits)
      (unless (<= lower (car edit) upper)
        (user-error "Separating the headings would edit outside narrowing")))
    edits))

(defun djot--change-heading-level (delta subtree)
  "Shift the current heading by DELTA, including descendants with SUBTREE."
  (barf-if-buffer-read-only)
  (save-match-data
    (save-excursion
      (let ((folds (and (bound-and-true-p outline-minor-mode)
                        (overlays-at (line-end-position))))
            (edits (djot--heading-edits delta subtree)))
        (atomic-change-group
          (dolist (edit edits)
            (goto-char (car edit))
            (if (cdr edit) (insert (cdr edit)) (delete-char 1))))
        ;; The old fold can now hide peers.  Leave other folds alone.
        (dolist (fold folds)
          (when (and (overlay-buffer fold)
                     (eq (overlay-get fold 'invisible) 'outline))
            (outline-flag-region (overlay-start fold) (overlay-end fold)
                                 nil)))
        (djot--fold-reveal-point (line-end-position))))))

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

(defun djot--heading-block-beg (heading)
  "Return the start position of HEADING, including leading attributes."
  (save-excursion
    (goto-char (cadr heading))
    (or (plist-get (djot-block-at-point) :beg)
        (line-beginning-position))))

(defun djot--split-trailing-blanks (text)
  "Split TEXT into (CONTENT . TRAILING) at trailing newlines and blank lines."
  (if (string-match "\\(\r?\n\\(?:[ \t]*\r?\n\\)*\\)\\'" text)
      (cons (substring text 0 (match-beginning 1))
            (match-string 1 text))
    (cons text "")))

(defun djot--ensure-heading-gap (sep end-heading next-heading)
  "Return SEP, adding a blank line if END-HEADING and NEXT-HEADING would merge."
  (if (and end-heading next-heading
           (= (car end-heading) (car next-heading))
           (string-match-p "\\`\r?\n\\'" sep)
           (= (djot--heading-block-beg next-heading)
              (save-excursion
                (goto-char (cadr next-heading))
                (line-beginning-position))))
      (concat sep sep)
    sep))

(defun djot--subtree-last-heading (headings idx end-idx content-end)
  "Return the heading in HEADINGS[IDX..END-IDX) ending at CONTENT-END, or nil."
  (when (> end-idx idx)
    (let* ((last (aref headings (1- end-idx)))
           (hend (nth 3 last)))
      (when (and (> hend 1) (eq (char-before hend) ?\n))
        (setq hend (1- hend))
        (when (and (> hend 1) (eq (char-before hend) ?\r))
          (setq hend (1- hend))))
      (and (= hend content-end) last))))

(defun djot--move-subtree (direction)
  "Move the current Djot section subtree in DIRECTION (-1 up, 1 down)."
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((lower (point-min))
          (upper (point-max))
          (orig (point))
          plan)
      (save-restriction
        (widen)
        (let* ((pos (if (and (eobp) (not (bolp))) (1- orig) orig))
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
            (let ((cur-end-idx (1+ idx)))
              (while (and (< cur-end-idx n)
                          (> (car (aref headings cur-end-idx)) level))
                (setq cur-end-idx (1+ cur-end-idx)))
              (let (first-idx first-end-idx second-idx second-end-idx)
                (if (< direction 0)
                    (let ((p (1- idx)))
                      (while (and (>= p 0) (> (car (aref headings p)) level))
                        (setq p (1- p)))
                      (unless (and (>= p 0) (= (car (aref headings p)) level))
                        (user-error
                         "Cannot move subtree past parent or top of document"))
                      (setq first-idx p
                            first-end-idx idx
                            second-idx idx
                            second-end-idx cur-end-idx))
                  (unless (and (< cur-end-idx n)
                               (= (car (aref headings cur-end-idx)) level))
                    (user-error
                     "Cannot move subtree past parent or end of document"))
                  (let ((q (1+ cur-end-idx)))
                    (while (and (< q n) (> (car (aref headings q)) level))
                      (setq q (1+ q)))
                    (setq first-idx idx
                          first-end-idx cur-end-idx
                          second-idx cur-end-idx
                          second-end-idx q)))
                (let* ((a-beg (djot--heading-block-beg
                               (aref headings first-idx)))
                       (b-beg (djot--heading-block-beg
                               (aref headings second-idx)))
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
                       (a-last (djot--subtree-last-heading
                                headings first-idx first-end-idx
                                (+ a-beg (length a-body))))
                       (b-last (djot--subtree-last-heading
                                headings second-idx second-end-idx
                                (+ b-beg (length b-body))))
                       (sep (djot--ensure-heading-gap
                             (cdr a-parts) b-last (aref headings first-idx)))
                       (tail (djot--ensure-heading-gap
                              (cdr b-parts) a-last next-h))
                       (rel (- orig (if (< direction 0) b-beg a-beg)))
                       (new-pos (+ (if (< direction 0)
                                       a-beg
                                     (+ a-beg (length b-body) (length sep)))
                                   rel)))
                  (unless (and (<= lower a-beg) (<= b-end upper))
                    (user-error "Subtree extends outside the restriction"))
                  (setq plan (list a-beg b-end
                                   (concat b-body sep a-body tail)
                                   new-pos))))))))
      (pcase-let ((`(,a-beg ,b-end ,replacement ,new-pos) plan))
        (when (bound-and-true-p outline-minor-mode)
          (dolist (ov (overlays-in a-beg b-end))
            (when (eq (overlay-get ov 'invisible) 'outline)
              (outline-flag-region (overlay-start ov) (overlay-end ov) nil))))
        (djot--fold-clear a-beg b-end)
        (atomic-change-group
          (goto-char a-beg)
          (delete-region a-beg b-end)
          (insert replacement))
        (goto-char new-pos)))))

(defun djot-move-subtree-up ()
  "Move the current Djot section subtree above its previous sibling."
  (interactive "*")
  (djot--move-subtree -1))

(defun djot-move-subtree-down ()
  "Move the current Djot section subtree below its next sibling."
  (interactive "*")
  (djot--move-subtree 1))

;;;; Heading navigation and subtree commands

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

(defun djot-next-visible-heading (&optional arg)
  "Move forward to the ARG-th next visible Djot section heading."
  (interactive "p")
  (let ((count (or arg 1)))
    (cond
     ((< count 0) (djot-previous-visible-heading (- count)))
     ((> count 0)
      (let* ((headings (djot--fold-visible-headings))
             (n (length headings))
             (eol (line-end-position))
             (i 0)
             (rem count)
             target)
        (while (and (< i n) (> rem 0))
          (let* ((h (aref headings i))
                 (hbeg (cadr h)))
            (when (and (> hbeg eol) (djot--heading-visible-p hbeg))
              (setq target h
                    rem (1- rem))))
          (setq i (1+ i)))
        (if target
            (goto-char (djot--heading-line-beg target))
          (message "No next visible Djot heading")))))))

(defun djot-previous-visible-heading (&optional arg)
  "Move backward to the ARG-th previous visible Djot section heading."
  (interactive "p")
  (let ((count (or arg 1)))
    (cond
     ((< count 0) (djot-next-visible-heading (- count)))
     ((> count 0)
      (let* ((headings (djot--fold-visible-headings))
             (bol (line-beginning-position))
             (i (1- (length headings)))
             (rem count)
             target)
        (while (and (>= i 0) (> rem 0))
          (let* ((h (aref headings i))
                 (hbeg (cadr h)))
            (when (and (< hbeg bol) (djot--heading-visible-p hbeg))
              (setq target h
                    rem (1- rem))))
          (setq i (1- i)))
        (if target
            (goto-char (djot--heading-line-beg target))
          (message "No previous visible Djot heading")))))))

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
      (unless target
        (user-error (if (< direction 0)
                        "No previous same-level Djot heading"
                      "No following same-level Djot heading")))
      (goto-char (djot--heading-line-beg target)))))

(defun djot-forward-heading-same-level (&optional arg)
  "Move forward to the ARG-th sibling Djot heading at the same level."
  (interactive "p")
  (let ((count (or arg 1)))
    (cond
     ((< count 0) (djot-backward-heading-same-level (- count)))
     ((> count 0) (djot--move-heading-same-level 1 count)))))

(defun djot-backward-heading-same-level (&optional arg)
  "Move backward to the ARG-th sibling Djot heading at the same level."
  (interactive "p")
  (let ((count (or arg 1)))
    (cond
     ((< count 0) (djot-forward-heading-same-level (- count)))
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
               (n (gethash base seen 0))
               (label (if (= n 0) base (format "%s (%d)" base (1+ n)))))
          (puthash base (1+ n) seen)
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

(defun djot-insert-heading-respect-content ()
  "Insert a sibling Djot heading at the end of the current section subtree."
  (interactive "*")
  (let ((bounds (djot--subtree-bounds)))
    (if bounds
        (pcase-let* ((`(,_beg ,end ,heading ,_hs ,_idx ,_eidx) bounds)
                     (hbeg (cadr heading))
                     (level (car heading))
                     (indent (save-excursion
                               (goto-char hbeg)
                               (buffer-substring-no-properties
                                (line-beginning-position) hbeg)))
                     (content-end (djot--fold-trim-end hbeg end t))
                     (trail (buffer-substring-no-properties content-end end))
                     (extra (if (and (< end (point-max))
                                     (string-match-p "\\`\r?\n\\'" trail))
                                "\n" ""))
                     (prefix (concat "\n\n" indent (make-string level ?#) " "))
                     (target nil))
          (djot--fold-reveal-point content-end)
          (atomic-change-group
            (goto-char content-end)
            (insert prefix)
            (setq target (point))
            (unless (string-empty-p extra)
              (insert extra)))
          (goto-char target))
      (let* ((headings (djot--fold-visible-headings))
             (limit (if (> (length headings) 0)
                        (max (point-min)
                             (djot--heading-block-beg (aref headings 0)))
                      (point-max)))
             (content-end (djot--fold-trim-end (point-min) limit t))
             (empty (= content-end (point-min)))
             (trail (buffer-substring-no-properties content-end limit))
             (need-after (and (< limit (point-max))
                              (or empty
                                  (string-match-p "\\`\r?\n\\'" trail))))
             target)
        (djot--fold-reveal-point content-end)
        (atomic-change-group
          (goto-char content-end)
          (insert (if empty "# " "\n\n# "))
          (setq target (point))
          (when need-after
            (insert (if empty "\n\n" "\n"))))
        (goto-char target)))))

;;;; On-demand reference checks

(defun djot--lint-add-ids (event ids)
  "Collect Djot anchors from published EVENT into IDS, including footnotes."
  (let* ((attrs
          (pcase (car event)
            ('start
             (let ((meta (nth 2 event)))
               (when (eq (cadr event) 'footnote-item)
                 (let ((number (plist-get meta :num)))
                   (puthash (format "fn%d" number) t ids)
                   (puthash (format "fnref%d" number) t ids)))
               (if (keywordp (car-safe meta)) (plist-get meta :attrs) meta)))
            ('thematic-break (cadr event))
            ('footnote-ref (nth 2 event))))
         (id (cdr (assoc "id" attrs))))
    (when id (puthash id t ids))))

(defun djot--lint-problem (event notes ids)
  "Return a diagnostic for EVENT against NOTES and IDS, or nil if resolved."
  (if (eq (car event) 'footnote-ref)
      (unless (gethash (cadr event) notes) "Undefined footnote")
    (let* ((image (eq (cadr event) 'image))
           (meta (nth 2 event))
           (target (plist-get meta (if image :src :href)))
           (url (and (not image)
                     (or (cdr (assoc "href" (plist-get meta :attrs)))
                         target))))
      ;; An empty destination is a valid string.  Only nil means that
      ;; the reader failed to resolve a reference definition.
      (cond
       ((not target) (if image "Undefined image reference"
                       "Undefined link reference"))
       ((and url (> (length url) 1) (eq (aref url 0) ?#)
             (not (gethash (djot--decode-link (substring url 1)) ids)))
        (format "Unknown document anchor %s"
                (string-truncate-left (substring-no-properties url) 60)))))))

(defun djot--lint-collect ()
  "Read the widened buffer once and return (BEG END MESSAGE) in source order."
  (let* ((case-fold-search nil)
         refs
         (obs (djot--make-observer
               nil nil nil
               (lambda (text smap beg end cell)
                 (when-let* ((a (and (< beg end)
                                     (djot--slice-map-pos smap beg)))
                             (b (djot--slice-map-end smap text end)))
                   (push (list (1+ a) (1+ b) cell) refs)))))
         (parser (djot--edit-parser (point-min) (point-max) obs))
         (notes (djot--ctx-footnotes (djot--parser-ctx parser)))
         (ids (make-hash-table :test #'equal))
         (images 0) problems event)
    (while (setq event (djot-parser-next parser))
      ;; Markup within an image description contributes only alt text.
      (when (zerop images) (djot--lint-add-ids event ids))
      (when (eq (cadr event) 'image)
        (setq images (+ images (if (eq (car event) 'start) 1 -1)))))
    ;; Check the source of unused notes too, without publishing their IDs.
    (djot--navigation-unused-notes parser)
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
  (unless (buffer-live-p djot--lint-source)
    (user-error "The Djot source buffer has been killed"))
  (unless (eq djot--lint-tick (buffer-chars-modified-tick djot--lint-source))
    (user-error "Source changed.  Press g to check again"))
  (djot--visit-link djot--lint-source (button-get button 'djot-beg)))

(defvar-keymap djot--lint-map
  :parent special-mode-map
  "g" #'djot-lint
  "TAB" #'forward-button
  "<backtab>" #'backward-button)

(defun djot--lint-display (problems)
  "List PROBLEMS in a read-only buffer belonging to the current buffer."
  (unless (and (buffer-live-p djot--lint-report)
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
  "Check the entire current Djot buffer for unresolved references.
Check links, images, footnotes and local anchors without accessing
external resources.  In the report, press RET to visit a reference,
\\[xref-go-back] to return, g to refresh and q to quit."
  (interactive)
  (let ((source (or djot--lint-source (current-buffer))))
    (unless (buffer-live-p source)
      (user-error "The Djot source buffer has been killed"))
    (pop-to-buffer
     (with-current-buffer source
       (save-excursion
         (save-match-data
           (save-restriction
             (widen)
             (djot--lint-display (djot--lint-collect)))))))))

;;;; Paragraph filling and comments

(defvar comment-padding)
(defvar comment-use-syntax)
(defvar enable-kinsoku)
(defvar word-wrap-by-category)

(defconst djot--paragraph-separate-re
  (concat
   "[ \t]*\\(?:"
   "$"
   "\\|`\\{3,\\}\\|~\\{3,\\}\\|:\\{3,\\}"
   "\\|\\(?:[-*_][ \t]*\\)\\{3,\\}$"
   "\\|{.*}$"
   "\\||.*|[ \t]*$"
   "\\)")
  "Regexp matching lines that separate Djot paragraphs.")

(defconst djot--paragraph-start-re
  (concat
   djot--paragraph-separate-re
   "\\|[ \t]*\\(?:"
   "#+\\(?:[ \t]\\|$\\)"
   "\\|\\^[ \t]"
   "\\|\\[[^]\n]+\\]:"
   "\\|>\\(?:[ \t]\\|$\\)"
   "\\|\\(?:[-+*:]\\|\\(?:[0-9]+\\|[a-zA-Z]+\\)[.)]\\|"
   "([0-9]+\\|[a-zA-Z]+)\\)[ \t]"
   "\\)")
  "Regexp matching lines that start a new Djot paragraph or block.")

(defun djot--fill-cont-prefix (prefix has-quote)
  "Convert first-line PREFIX into a continuation prefix of equal display width.
When HAS-QUOTE is non-nil, keep `>' blockquote markers intact."
  (let (parts)
    (dotimes (i (length prefix))
      (let ((ch (aref prefix i)))
        (push (if (or (eq ch ?\s) (eq ch ?\t) (and has-quote (eq ch ?>)))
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
      (let ((p pos))
        (while (and (< p len) (djot--hspace-p (aref line p)))
          (setq p (1+ p)))
        (if (and (< p len) (eq (aref line p) ?>))
            (progn
              (setq p (1+ p))
              (when (and (< p len) (djot--hspace-p (aref line p)))
                (setq p (1+ p)))
              (setq pos p rem (1- rem)))
          (setq rem 0))))
    (while (and (< pos len) (djot--hspace-p (aref line pos)))
      (setq pos (1+ pos)))
    (if (zerop pos) line (substring line pos))))

(defun djot--fill-hardbreak-p (line)
  "Return non-nil if LINE ends with a Djot hard line break."
  (let ((i (1- (length line)))
        (slashes 0))
    (while (and (>= i 0) (memq (aref line i) '(?\s ?\t ?\r)))
      (setq i (1- i)))
    (while (and (>= i 0) (eq (aref line i) ?\\))
      (setq slashes (1+ slashes) i (1- i)))
    (= (logand slashes 1) 1)))

(defun djot--fill-split-hardbreaks (lines)
  "Split logical LINES into hardbreak-delimited segments of (LINES . TAIL)."
  (let (segments cur)
    (while lines
      (let ((line (pop lines)))
        (if (and lines (djot--fill-hardbreak-p line))
            ;; Keep spaced trailing backslash attached after refilling so
            ;; filling never strands a lone `\' on its own line.
            (let ((tail nil))
              (when (string-match "\\([ \t]+\\\\[ \t]*\\)\\'" line)
                (setq tail (match-string 1 line)
                      line (substring line 0 (match-beginning 1))))
              (push line cur)
              (push (cons (nreverse cur) tail) segments)
              (setq cur nil))
          (push line cur))))
    (when cur
      (push (cons (nreverse cur) nil) segments))
    (nreverse segments)))

(defun djot--fill-segment (lines first-prefix cont-prefix justify opts)
  "Fill one logical segment LINES with FIRST-PREFIX and CONT-PREFIX.
JUSTIFY is passed to `fill-region-as-paragraph'.  OPTS carries caller
buffer settings as (FILL-COL SEDS WORD-WRAP KINSOKU NOBREAK)."
  (pcase-let ((`(,fill-col ,seds ,word-wrap ,kinsoku ,nobreak) opts))
    (with-temp-buffer
      (setq-local fill-column fill-col
                  sentence-end-double-space seds
                  word-wrap-by-category word-wrap
                  enable-kinsoku kinsoku
                  fill-nobreak-predicate nobreak
                  fill-prefix cont-prefix
                  adaptive-fill-mode nil
                  comment-start nil
                  comment-start-skip nil)
      (let ((first t))
        (dolist (line lines)
          (unless first (insert "\n"))
          (insert cont-prefix line)
          (setq first nil)))
      (fill-region-as-paragraph (point-min) (point-max) justify)
      (goto-char (point-min))
      (unless (equal first-prefix cont-prefix)
        (when (and (<= (+ (point-min) (length cont-prefix)) (point-max))
                   (equal (buffer-substring-no-properties
                           (point-min) (+ (point-min) (length cont-prefix)))
                          cont-prefix))
          (delete-region (point-min) (+ (point-min) (length cont-prefix)))
          (insert first-prefix)))
      (let ((end (point-max)))
        (when (and (> end (point-min)) (eq (char-before end) ?\n))
          (setq end (1- end)))
        (buffer-substring-no-properties (point-min) end)))))

(defun djot--fill-paragraph-bounds (path)
  "Return (BODY-BEG BODY-END QUOTE-DEPTH) for fillable PATH, or nil."
  (let ((blocked nil)
        (para nil)
        (qdepth 0))
    (dolist (entry path)
      (let ((type (plist-get entry :type)))
        (cond
         ((memq type '(attributes code-block raw-block table heading
                       thematic-break link-definition caption term))
          (setq blocked t))
         ((eq type 'blockquote)
          (setq qdepth (1+ qdepth)))
         ((eq type 'paragraph)
          (setq para entry)))))
    (when (and para (not blocked))
      (let ((beg (plist-get para :beg))
            (end (plist-get para :end)))
        (when (and (> end beg) (eq (char-before end) ?\n))
          (setq end (1- end)))
        ;; Top-level attributed paragraphs include leading attribute lines
        ;; in their block bounds; advance BEG to the paragraph body start.
        (when (and (null (cdr path)) (< beg end))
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
          (list beg end qdepth))))))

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
    (let* ((path (save-excursion
                   (when (and (or (eolp) (eobp)) (not (bolp)))
                     (backward-char))
                   (djot-source-path-at-point)))
           (info (and path (djot--fill-paragraph-bounds path))))
      (when info
        (pcase-let* ((`(,beg ,end ,qdepth) info)
                     (p-bol (max (point-min)
                                 (save-excursion
                                   (goto-char beg)
                                   (line-beginning-position))))
                     (end (min (point-max) end))
                     (first-prefix (buffer-substring-no-properties p-bol beg))
                     (cont-prefix (djot--fill-cont-prefix
                                   first-prefix (> qdepth 0)))
                     (raw-lines (split-string
                                 (buffer-substring-no-properties beg end)
                                 "\n"))
                     (logical-lines
                      (cons (car raw-lines)
                            (mapcar (lambda (l)
                                      (djot--fill-strip-prefix l qdepth))
                                    (cdr raw-lines))))
                     (segments (djot--fill-split-hardbreaks logical-lines))
                     (opts (list fill-column
                                 sentence-end-double-space
                                 (bound-and-true-p word-wrap-by-category)
                                 (bound-and-true-p enable-kinsoku)
                                 fill-nobreak-predicate))
                     (first-seg t)
                     (rendered nil))
          (dolist (seg segments)
            (let ((filled (djot--fill-segment
                           (car seg)
                           (if first-seg first-prefix cont-prefix)
                           cont-prefix justify opts)))
              (push (if (cdr seg) (concat filled (cdr seg)) filled) rendered)
              (setq first-seg nil)))
          (djot--fill-replace
           p-bol end (mapconcat #'identity (nreverse rendered) "\n"))))
      t)))

;;;; Inline markup and template insertion

(defun djot--max-backtick-run (text)
  "Return the longest contiguous run of backticks in TEXT."
  (let ((best 0) (cur 0))
    (dotimes (i (length text))
      (if (eq (aref text i) ?\`)
          (setq cur (1+ cur)
                best (max best cur))
        (setq cur 0)))
    best))

(defun djot--wrap-code-string (text)
  "Wrap TEXT in Djot verbatim backticks, padding around boundary backticks."
  (let* ((fence (make-string (1+ (djot--max-backtick-run text)) ?\`))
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

(defun djot--unwrap-inline-node (node &optional keep-pos)
  "Remove the delimiters of inline NODE.
When KEEP-POS is non-nil, keep point at the corresponding content offset."
  (let* ((open (plist-get node :open))
         (close (plist-get node :close))
         (obeg (car open))
         (oend (cdr open))
         (cbeg (car close))
         (cend (cdr close))
         (is-code (eq (plist-get node :type) 'code)))
    (when (and obeg oend cbeg cend
               (<= (point-min) obeg oend cbeg cend (point-max)))
      (let* ((inner (buffer-substring-no-properties oend cbeg))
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
          (insert clean))
        (goto-char (if rel (+ obeg rel) (+ obeg (length clean))))
        t))))

(defun djot--toggle-inline (kind open close)
  "Toggle Djot inline markup KIND using OPEN and CLOSE delimiters.
When the region is active, unwrap KIND if it matches the selection or
wrap the selected text.  Without an active region, unwrap KIND around
point if present, or insert OPEN and CLOSE with point between them."
  (barf-if-buffer-read-only)
  (save-match-data
    (if (and (use-region-p) (> (region-end) (region-beginning)))
        (let* ((beg (region-beginning))
               (end (region-end))
               (node (djot--inline-node-at beg kind))
               (nopen (and node (plist-get node :open)))
               (nclose (and node (plist-get node :close))))
          (deactivate-mark)
          (if (and nopen nclose
                   (or (and (= (car nopen) beg) (= (cdr nclose) end))
                       (and (= (cdr nopen) beg) (= (car nclose) end))))
              (djot--unwrap-inline-node node)
            (let ((wbeg beg)
                  (wend end))
              (unless (eq kind 'code)
                (save-excursion
                  (goto-char beg)
                  (skip-chars-forward " \t" end)
                  (let ((tb (point)))
                    (goto-char end)
                    (skip-chars-backward " \t" tb)
                    (when (< tb (point))
                      (setq wbeg tb wend (point))))))
              (let* ((text (buffer-substring-no-properties wbeg wend))
                     (wrapped (if (eq kind 'code)
                                  (djot--wrap-code-string text)
                                (concat open text close))))
                (atomic-change-group
                  (delete-region wbeg wend)
                  (goto-char wbeg)
                  (insert wrapped))
                (goto-char (+ wbeg (length wrapped)))))))
      (let* ((pos (point))
             (node (djot--inline-node-at pos kind))
             (nopen (and node (plist-get node :open)))
             (nclose (and node (plist-get node :close))))
        (if (and nopen nclose (<= (car nopen) pos) (< pos (cdr nclose)))
            (djot--unwrap-inline-node node pos)
          (atomic-change-group
            (insert open close))
          (backward-char (length close)))))))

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
  (let ((defs (djot--xref-definitions-table))
        cands)
    (maphash (lambda (k _pos)
               (cond
                ((string-prefix-p "#" k) (push k cands))
                ((not (string-prefix-p "[^" k))
                 (push (concat "[" k "]") cands))))
             defs)
    (sort cands #'string<)))

(defun djot--clipboard-url ()
  "Return a trimmed HTTP(S) URL from the top of `kill-ring', or nil."
  (when-let* ((top (or (and kill-ring-yank-pointer (current-kill 0 t))
                       (car kill-ring)))
              (_ (stringp top))
              (trimmed (string-trim top))
              (_ (let ((case-fold-search t))
                   (string-match-p "\\`https?://[^ \t\r\n]+\\'" trimmed))))
    trimmed))

(defun djot--format-link (text url)
  "Format Djot link from TEXT and URL, using reference syntax for `[ref]'."
  (if (and (> (length url) 2)
           (eq (aref url 0) ?\[)
           (eq (aref url (1- (length url))) ?\]))
      (concat "[" text "]" url)
    (concat "[" text "](" url ")")))

(defun djot-insert-link (&optional url text)
  "Insert a Djot link `[TEXT](URL)' (or `[TEXT][ref]') or wrap the region.
Interactively, offer completion for `#id' anchors and `[ref]' definitions
and default to any HTTP(S) URL at the top of `kill-ring'.  When the
region is active, use it as the link text; if the region is already an
inline link, an empty URL unwraps it and a non-empty URL replaces its
destination.  When URL or TEXT is empty, place point inside the empty
brackets or parentheses."
  (interactive
   (let* ((has-region (and (use-region-p)
                           (> (region-end) (region-beginning))))
          (default-url (djot--clipboard-url))
          (cands (djot--link-url-candidates))
          (prompt (if default-url
                      (format "URL or #id (default %s): " default-url)
                    "URL or #id: "))
          (u (completing-read prompt cands nil nil nil nil default-url))
          (lbl (unless has-region (read-string "Text: "))))
     (list u lbl)))
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((url (or url ""))
          (text (or text "")))
      (if (and (use-region-p) (> (region-end) (region-beginning)))
          (let* ((beg (region-beginning))
                 (end (region-end))
                 (node (djot--inline-node-at beg 'link))
                 (nopen (and node (plist-get node :open)))
                 (nclose (and node (plist-get node :close))))
            (deactivate-mark)
            (if (and nopen nclose
                     (= (car nopen) beg) (= (cdr nclose) end))
                (let ((inner (buffer-substring-no-properties
                              (cdr nopen) (car nclose))))
                  (atomic-change-group
                    (delete-region beg end)
                    (goto-char beg)
                    (if (string-empty-p url)
                        (insert inner)
                      (insert (djot--format-link inner url)))))
              (let ((inner (buffer-substring-no-properties beg end)))
                (atomic-change-group
                  (delete-region beg end)
                  (goto-char beg)
                  (insert (djot--format-link inner url)))
                (when (string-empty-p url)
                  (backward-char 1)))))
        (let ((start (point)))
          (atomic-change-group
            (insert (djot--format-link text url)))
          (cond
           ((string-empty-p text) (goto-char (1+ start)))
           ((string-empty-p url) (backward-char 1))))))))

(defun djot--next-footnote-label (defs)
  "Return the smallest positive numeric footnote label not present in DEFS."
  (let ((n 1))
    (while (gethash (format "[^%d]" n) defs)
      (setq n (1+ n)))
    (number-to-string n)))

(defun djot-insert-footnote (&optional label)
  "Insert a Djot footnote reference `[^LABEL]' at point.
If no definition for LABEL exists, append `[^LABEL]: ' at the end of the
accessible buffer, push a jump marker for \\[xref-go-back], and move
point to the new definition."
  (interactive
   (let* ((defs (djot--xref-definitions-table))
          (default (djot--next-footnote-label defs))
          (input (read-string
                  (format "Footnote label (default %s): " default)
                  nil nil default)))
     (list input)))
  (barf-if-buffer-read-only)
  (save-match-data
    (let* ((defs (djot--xref-definitions-table))
           (name (string-trim (or label (djot--next-footnote-label defs)))))
      (when (or (string-empty-p name)
                (string-match-p "[]\r\n]" name))
        (user-error "Invalid Djot footnote label"))
      (let ((exists (gethash (concat "[^" name "]") defs))
            (ref-pos (point)))
        (atomic-change-group
          (insert "[^" name "]")
          (unless exists
            (setq ref-pos (point))
            (goto-char (point-max))
            (let ((sep (cond
                        ((= (point-min) (point-max)) "")
                        ((and (>= (- (point-max) (point-min)) 2)
                              (eq (char-before) ?\n)
                              (eq (char-before (1- (point))) ?\n))
                         "")
                        ((eq (char-before) ?\n) "\n")
                        (t "\n\n"))))
              (insert sep "[^" name "]: "))))
        (unless exists
          (save-excursion
            (goto-char ref-pos)
            (xref-push-marker-stack)))))))

(defun djot--footnote-context-at-point ()
  "Return `(ref . NAME)' or `(def . NAME)' for footnote at point, or nil."
  (let* ((pos (if (and (eobp) (not (bolp))) (1- (point)) (point)))
         (path (save-excursion (goto-char pos) (djot-source-path-at-point)))
         found)
    (dolist (node (reverse path))
      (unless found
        (pcase (plist-get node :type)
          ('footnote-ref
           (when-let* ((open (plist-get node :open))
                       (close (plist-get node :close)))
             (setq found (cons 'ref (djot--normalize-ref
                                     (buffer-substring-no-properties
                                      (cdr open) (car close)))))))
          ('footnote-definition
           (let ((beg (plist-get node :beg)))
             (save-excursion
               (goto-char beg)
               (when (looking-at "[ \t]*\\[\\^\\([^]\r\n]+\\)\\]:")
                 (let ((raw (match-string-no-properties 1)))
                   (setq found (cons 'def (djot--normalize-ref raw)))))))))))
    found))

(defun djot--footnote-jump-to-ref (name)
  "Jump from footnote definition NAME to its reference in the buffer."
  (let ((refs (djot--xref-references (concat "[^" name "]"))))
    (cond
     ((null refs)
      (user-error "Footnote [^%s] is not referenced" name))
     ((null (cdr refs))
      (djot--visit-link (current-buffer) (car refs)))
     (t
      (let* ((cands
              (mapcar (lambda (p)
                        (cons (format "L%d: %s"
                                      (save-restriction
                                        (widen) (line-number-at-pos p))
                                      (djot--xref-summary (current-buffer) p))
                              p))
                      refs))
             (choice (completing-read
                      (format "Jump to reference of [^%s]: " name)
                      cands nil t))
             (pos (cdr (assoc choice cands))))
        (when pos (djot--visit-link (current-buffer) pos)))))))

(defun djot-renumber-footnotes ()
  "Renumber numeric Djot footnotes sequentially by first reference order.
Named non-numeric footnotes remain unchanged."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((lower (point-min))
          (upper (point-max))
          ref-order def-order edits seen-pos)
      (save-restriction
        (widen)
        (let* ((case-fold-search nil)
               (on-block
                (lambda (kind b _e _body _close)
                  (when (eq kind 'footnote-definition)
                    (save-excursion
                      (goto-char (1+ b))
                      (skip-chars-forward " \t")
                      (when (looking-at "\\[\\^\\([0-9]+\\)\\]:")
                        (let ((key (match-string-no-properties 1))
                              (mb (match-beginning 1))
                              (me (match-end 1)))
                          (unless (member mb seen-pos)
                            (push mb seen-pos)
                            (push key def-order)
                            (push (list mb me key) edits))))))))
               (on-ref
                (lambda (text smap beg end cell)
                  (let ((ev (car cell)))
                    (when (and (eq (car ev) 'footnote-ref)
                               (string-match-p "\\`[0-9]+\\'" (cadr ev)))
                      (when-let* ((a (and (< beg end)
                                          (djot--slice-map-pos smap beg)))
                                  (z (djot--slice-map-end smap text end)))
                        (let ((mb (+ a 3))
                              (me z))
                          (when (and (< mb me)
                                     (not (member mb seen-pos))
                                     (save-excursion
                                       (goto-char (1+ a))
                                       (looking-at "\\[\\^\\([0-9]+\\)\\]")))
                            (push (match-beginning 1) seen-pos)
                            (push (cadr ev) ref-order)
                            (push (list (match-beginning 1)
                                        (match-end 1)
                                        (cadr ev))
                                  edits))))))))
               (obs (djot--make-observer on-block nil nil on-ref))
               (parser (djot--edit-parser 1 (point-max) obs)))
          (while (djot-parser-next parser))
          (djot--navigation-unused-notes parser obs)))
      (let ((mapping (make-hash-table :test #'equal))
            (next 1)
            changes)
        (dolist (key (nreverse ref-order))
          (unless (gethash key mapping)
            (puthash key (number-to-string next) mapping)
            (setq next (1+ next))))
        (dolist (key (nreverse def-order))
          (unless (gethash key mapping)
            (puthash key (number-to-string next) mapping)
            (setq next (1+ next))))
        (dolist (ed edits)
          (pcase-let* ((`(,mb ,me ,old) ed)
                       (new (gethash old mapping)))
            (when (and new (not (equal old new)))
              (unless (and (<= lower mb) (<= me upper))
                (user-error "Footnote extends outside the restriction"))
              (push (list mb me new) changes))))
        (when changes
          (setq changes (sort changes (lambda (a b) (> (car a) (car b)))))
          (atomic-change-group
            (save-excursion
              (dolist (c changes)
                (goto-char (car c))
                (delete-region (car c) (cadr c))
                (insert (nth 2 c))))))
        (message (if changes
                     (format "Renumbered %d numeric footnote occurrence(s)"
                             (length changes))
                   "Numeric footnotes are already in order"))))))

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

(defun djot-insert-code-block (&optional lang)
  "Insert a Djot fenced code block for optional LANG, or wrap the region."
  (interactive
   (list (completing-read
          "Code language (optional): "
          (delete-dups
           (sort (mapcar #'car djot-code-block-mode-alist) #'string<))
          nil nil)))
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((lang (string-trim (or lang ""))))
      (if (and (use-region-p) (> (region-end) (region-beginning)))
          (let* ((beg (region-beginning))
                 (end (region-end))
                 (body (buffer-substring-no-properties beg end))
                 (fence (make-string (max 3 (1+ (djot--max-backtick-run body)))
                                     ?\`))
                 (need-lead (save-excursion (goto-char beg) (not (bolp))))
                 (need-mid (not (eq (char-before end) ?\n)))
                 (need-trail (save-excursion
                               (goto-char end)
                               (and (not (bolp)) (not (eolp)))))
                 (open-str (concat (if need-lead "\n" "")
                                   fence lang "\n"))
                 (close-str (concat (if need-mid "\n" "")
                                    fence
                                    (if need-trail "\n" ""))))
            (deactivate-mark)
            (atomic-change-group
              (goto-char end)
              (insert close-str)
              (goto-char beg)
              (insert open-str))
            (goto-char (+ beg (length open-str))))
        (let* ((bol (line-beginning-position))
               (eol (line-end-position))
               (before (buffer-substring-no-properties bol (point)))
               (blank-before (string-match-p
                              "\\`[ \t]*\\(?:>[ \t]?\\)*[ \t]*\\'" before))
               (prefix (if blank-before before ""))
               (fence "```")
               (need-trail (< (point) eol))
               body-pos)
          (atomic-change-group
            (unless blank-before
              (insert "\n"))
            (insert fence lang "\n" prefix)
            (setq body-pos (point))
            (insert "\n" prefix fence)
            (when need-trail (insert "\n")))
          (goto-char body-pos))))))

(defcustom djot-structure-template-alist
  '((?s "code" "Code block")
    (?d "div" "Fenced div")
    (?q "quote" "Blockquote")
    (?h "html" "Raw HTML block")
    (?c "comment" "Comment block")
    (?t "table" "Pipe table"))
  "Single-key structure templates for `djot-insert-structure-template'.
Each entry has the form (KEY TYPE DESCRIPTION)."
  :type '(repeat (list character string string))
  :group 'djot)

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

(defun djot--insert-div-template (&optional class)
  "Insert a Djot fenced div with optional CLASS, or wrap the active region."
  (let ((cls (string-trim (or class ""))))
    (if (and (use-region-p) (> (region-end) (region-beginning)))
        (let* ((beg (region-beginning))
               (end (region-end))
               (body (buffer-substring-no-properties beg end))
               (fence (make-string (max 3 (1+ (djot--max-char-run body ?:)))
                                   ?:))
               (need-lead (save-excursion (goto-char beg) (not (bolp))))
               (need-mid (not (eq (char-before end) ?\n)))
               (need-trail (save-excursion
                             (goto-char end)
                             (and (not (bolp)) (not (eolp)))))
               (head (if (string-empty-p cls) fence (concat fence " " cls)))
               (open-str (concat (if need-lead "\n" "") head "\n"))
               (close-str (concat (if need-mid "\n" "") fence
                                  (if need-trail "\n" ""))))
          (deactivate-mark)
          (atomic-change-group
            (goto-char end)
            (insert close-str)
            (goto-char beg)
            (insert open-str))
          (goto-char (+ beg (length open-str))))
      (let* ((bol (line-beginning-position))
             (eol (line-end-position))
             (before (buffer-substring-no-properties bol (point)))
             (blank-before (string-match-p
                            "\\`[ \t]*\\(?:>[ \t]?\\)*[ \t]*\\'" before))
             (prefix (if blank-before before ""))
             (head (if (string-empty-p cls) ":::" (concat "::: " cls)))
             (need-trail (< (point) eol))
             body-pos)
        (atomic-change-group
          (unless blank-before (insert "\n"))
          (insert head "\n" prefix)
          (setq body-pos (point))
          (insert "\n" prefix ":::")
          (when need-trail (insert "\n")))
        (goto-char body-pos)))))

(defun djot--insert-quote-template ()
  "Insert a Djot blockquote prefix or quote every line in the active region."
  (if (and (use-region-p) (> (region-end) (region-beginning)))
      (let* ((beg (region-beginning))
             (end (region-end))
             (text (buffer-substring-no-properties beg end))
             (lines (split-string text "\n"))
             (quoted (mapconcat (lambda (ln)
                                  (if (string-match-p "\\`[ \t]*\\'" ln)
                                      ">"
                                    (concat "> " ln)))
                                lines "\n"))
             (need-lead (save-excursion (goto-char beg) (not (bolp)))))
        (deactivate-mark)
        (atomic-change-group
          (goto-char beg)
          (delete-region beg end)
          (when need-lead (insert "\n"))
          (insert quoted))
        (goto-char (+ beg (if need-lead 1 0))))
    (atomic-change-group
      (unless (bolp) (insert "\n"))
      (insert "> "))))

(defun djot--insert-comment-template ()
  "Insert a Djot comment block or wrap the active region in `{% ... %}'."
  (if (and (use-region-p) (> (region-end) (region-beginning)))
      (let ((beg (region-beginning))
            (end (region-end)))
        (deactivate-mark)
        (atomic-change-group
          (goto-char end)
          (insert " %}")
          (goto-char beg)
          (insert "{% "))
        (goto-char (+ beg 3)))
    (let (pos)
      (atomic-change-group
        (insert "{% ")
        (setq pos (point))
        (insert " %}"))
      (goto-char pos))))

(defun djot--insert-table-template ()
  "Insert a two-column Djot pipe table skeleton at point."
  (when (and (use-region-p) (> (region-end) (region-beginning)))
    (user-error "Table template cannot wrap a region"))
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (before (buffer-substring-no-properties bol (point)))
         (blank-before (string-match-p "\\`[ \t]*\\'" before))
         (indent (if blank-before before ""))
         (need-trail (< (point) eol))
         pos)
    (atomic-change-group
      (unless blank-before (insert "\n"))
      (insert "| ")
      (setq pos (point))
      (insert "Column 1 | Column 2 |\n"
              indent "|----------|----------|\n"
              indent "|          |          |")
      (when need-trail (insert "\n")))
    (goto-char pos)))

(defun djot-insert-structure-template (&optional type extra)
  "Insert a Djot block structure template or wrap the active region.
TYPE is a template name or key from `djot-structure-template-alist'.
EXTRA supplies an optional language or div class without prompting."
  (interactive)
  (barf-if-buffer-read-only)
  (let* ((spec
          (cond
           ((null type)
            (let* ((prompt
                    (concat "Template ("
                            (mapconcat
                             (lambda (e)
                               (format "[%c]%s" (car e) (nth 1 e)))
                             djot-structure-template-alist " ")
                            "): "))
                   (ch (read-char-choice
                        prompt (mapcar #'car djot-structure-template-alist))))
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
      (_ (user-error "Unknown Djot structure template: %s" spec)))))

;;;; List and task helpers

(defun djot--line-probe-pos (bol eol)
  "Return a source-path probe position on the line BOL..EOL."
  (save-excursion
    (goto-char bol)
    (skip-chars-forward " \t>" eol)
    (when (and (>= (point) eol) (> eol bol))
      (goto-char (1- eol)))
    (point)))

(defun djot--innermost-list-context (&optional allow-inline-code)
  "Return (LIST ITEM QDEPTH) for the innermost list item at point, or nil.
Return nil inside code or raw blocks (and inside inline code unless
ALLOW-INLINE-CODE is non-nil)."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (probe (if (<= (point) (djot--line-probe-pos bol eol))
                    (djot--line-probe-pos bol eol)
                  (if (and (or (eolp) (eobp)) (not (bolp)))
                      (1- (point))
                    (point))))
         (path (save-excursion
                 (goto-char probe)
                 (djot-source-path-at-point)))
         (blocked nil)
         (qdepth 0)
         cur-list item-list item)
    (dolist (entry path)
      (let ((type (plist-get entry :type)))
        (cond
         ((or (memq type '(code-block raw-block))
              (and (not allow-inline-code) (memq type '(code raw-inline))))
          (setq blocked t))
         ((eq type 'blockquote)
          (setq qdepth (1+ qdepth)))
         ((eq type 'list)
          (setq cur-list entry))
         ((eq type 'list-item)
          (setq item-list cur-list
                item entry)))))
    (and (not blocked) item-list item (list item-list item qdepth))))

(defun djot--innermost-list-item (&optional allow-inline-code)
  "Return the innermost `list-item' source-path entry at point, or nil.
Return nil inside code or raw blocks (and inside inline code unless
ALLOW-INLINE-CODE is non-nil)."
  (let ((path (save-excursion
                (when (and (or (eolp) (eobp)) (not (bolp)))
                  (backward-char))
                (djot-source-path-at-point)))
        (blocked nil)
        (item nil))
    (dolist (entry path)
      (let ((type (plist-get entry :type)))
        (cond
         ((or (memq type '(code-block raw-block))
              (and (not allow-inline-code) (memq type '(code raw-inline))))
          (setq blocked t))
         ((eq type 'list-item)
          (setq item entry)))))
    (and (not blocked) item)))

(defun djot--list-item-owns-line-p (item)
  "Return non-nil when only whitespace or `>' precedes ITEM on its line."
  (let ((ibeg (plist-get item :beg)))
    (save-excursion
      (goto-char ibeg)
      (string-match-p
       "\\`[ \t]*\\(?:>[ \t]?\\)*[ \t]*\\'"
       (buffer-substring-no-properties (line-beginning-position) ibeg)))))

(defun djot--list-item-line-bounds (item)
  "Return (START-BOL . END-EOL) for list ITEM."
  (let ((ibeg (plist-get item :beg))
        (iend (plist-get item :end)))
    (cons (save-excursion (goto-char ibeg) (line-beginning-position))
          (save-excursion
            (goto-char iend)
            (when (and (> iend ibeg) (bolp))
              (goto-char (1- iend)))
            (line-end-position)))))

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
               (eol (line-end-position))
               (probe (djot--line-probe-pos bol eol))
               (path (save-excursion
                       (goto-char probe)
                       (djot-source-path-at-point)))
               found)
          (while path
            (let ((cur (pop path)))
              (when (and (eq (plist-get cur :type) 'list)
                         (= (plist-get cur :beg) lbeg)
                         (= (plist-get cur :end) lend)
                         path
                         (eq (plist-get (car path) :type) 'list-item))
                (setq found (car path)
                      path nil))))
          (if found
              (progn
                (push found items)
                (goto-char (cdr (djot--list-item-line-bounds found)))
                (forward-line 1))
            (forward-line 1)))))
    (nreverse items)))

(defun djot--skip-quote-prefixes (qdepth limit)
  "Move forward past up to QDEPTH blockquote prefixes before LIMIT.
Return the number of prefixes skipped."
  (let ((rem qdepth)
        (skipped 0))
    (while (and (> rem 0) (< (point) limit))
      (let ((p (point)))
        (skip-chars-forward " \t" limit)
        (if (and (< (point) limit) (eq (char-after) ?>))
            (progn
              (forward-char 1)
              (when (and (< (point) limit)
                         (memq (char-after) '(?\s ?\t)))
                (forward-char 1))
              (setq rem (1- rem)
                    skipped (1+ skipped)))
          (goto-char p)
          (setq rem 0))))
    skipped))

(defun djot--quote-blank-prefix (bol qdepth)
  "Return a blank blockquote line prefix of QDEPTH markers based on BOL."
  (if (zerop qdepth)
      ""
    (save-excursion
      (goto-char bol)
      (let ((eol (line-end-position))
            (parts nil)
            (rem qdepth))
        (while (and (> rem 0) (< (point) eol))
          (let ((p (point)))
            (skip-chars-forward " \t" eol)
            (if (and (< (point) eol) (eq (char-after) ?>))
                (progn
                  (forward-char 1)
                  (push (buffer-substring-no-properties p (point)) parts)
                  (setq rem (1- rem))
                  (when (and (> rem 0) (< (point) eol)
                             (memq (char-after) '(?\s ?\t)))
                    (push (char-to-string (char-after)) parts)
                    (forward-char 1)))
              (setq rem 0))))
        (apply #'concat (nreverse parts))))))

(defun djot-indent-item ()
  "Indent the current Djot list item and its children by one level.
When immediately following a sibling item without a blank line, insert a
blank line so Djot parses the indented item as a nested sublist."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((ctx (djot--innermost-list-context t)))
      (unless ctx
        (user-error "No Djot list item at point"))
      (pcase-let* ((`(,list-entry ,item ,qdepth) ctx)
                   (`(,start-bol . ,end-eol)
                    (djot--list-item-line-bounds item)))
        (unless (djot--list-item-owns-line-p item)
          (user-error "Cannot indent a same-line nested list item"))
        (unless (and (<= (point-min) start-bol) (<= end-eol (point-max)))
          (user-error "List item extends outside the restriction"))
        (let* ((siblings (djot--list-siblings list-entry))
               (prev nil)
               (ibeg (plist-get item :beg))
               (need-blank nil))
          (dolist (sib siblings)
            (when (< (plist-get sib :beg) ibeg)
              (setq prev sib)))
          (when prev
            (let* ((prev-end (cdr (djot--list-item-line-bounds prev)))
                   (gap (buffer-substring-no-properties prev-end start-bol)))
              (when (string-match-p "\\`\r?\n\\'" gap)
                (setq need-blank t))))
          (let* ((pad (make-string (max 1 djot-list-indent-width) ?\s))
                 (orig-line (line-number-at-pos))
                 (orig-col (current-column))
                 (start-line (line-number-at-pos start-bol))
                 (end-mark (copy-marker end-eol t)))
            (unwind-protect
                (atomic-change-group
                  (save-excursion
                    (goto-char start-bol)
                    (let ((done nil))
                      (while (and (not done) (<= (point) end-mark))
                        (let ((lbol (point))
                              (leol (line-end-position)))
                          (djot--skip-quote-prefixes qdepth leol)
                          (unless (save-excursion
                                    (skip-chars-forward " \t" leol)
                                    (= (point) leol))
                            (insert pad))
                          (setq done (>= (line-end-position) end-mark))
                          (unless done
                            (goto-char lbol)
                            (forward-line 1)))))
                    (when need-blank
                      (let ((nl (if (and (> start-bol (1+ (point-min)))
                                         (eq (char-before (1- start-bol)) ?\r))
                                    "\r\n" "\n"))
                            (qpre (djot--quote-blank-prefix start-bol qdepth)))
                        (goto-char start-bol)
                        (insert qpre nl)))))
              (set-marker end-mark nil))
            (goto-char (point-min))
            (forward-line (+ (1- orig-line) (if need-blank 1 0)))
            (move-to-column (+ orig-col (length pad)))
            (when (< (line-number-at-pos) start-line)
              (goto-char start-bol))))))))

(defun djot-dedent-item ()
  "Dedent the current Djot list item and its children by one level."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((ctx (djot--innermost-list-context t)))
      (unless ctx
        (user-error "No Djot list item at point"))
      (pcase-let* ((`(,_list-entry ,item ,qdepth) ctx)
                   (`(,start-bol . ,end-eol)
                    (djot--list-item-line-bounds item)))
        (unless (djot--list-item-owns-line-p item)
          (user-error "Cannot dedent a same-line nested list item"))
        (unless (and (<= (point-min) start-bol) (<= end-eol (point-max)))
          (user-error "List item extends outside the restriction"))
        (let* ((lead-width
                (save-excursion
                  (goto-char start-bol)
                  (djot--skip-quote-prefixes qdepth (line-end-position))
                  (let ((c0 (current-column)))
                    (skip-chars-forward " \t" (line-end-position))
                    (- (current-column) c0))))
               (shift (min (max 1 djot-list-indent-width) lead-width)))
          (when (zerop shift)
            (user-error "List item is already at the left margin"))
          (let ((orig-line (line-number-at-pos))
                (orig-col (current-column))
                (end-mark (copy-marker end-eol t)))
            (unwind-protect
                (atomic-change-group
                  (save-excursion
                    (goto-char start-bol)
                    (let ((done nil))
                      (while (and (not done) (<= (point) end-mark))
                        (let ((lbol (point))
                              (leol (line-end-position)))
                          (djot--skip-quote-prefixes qdepth leol)
                          (let* ((p0 (point))
                                 (c0 (current-column)))
                            (skip-chars-forward " \t" leol)
                            (let ((w (- (current-column) c0)))
                              (when (and (> w 0) (< (point) leol))
                                (let ((new-w (max 0 (- w shift))))
                                  (delete-region p0 (point))
                                  (when (> new-w 0)
                                    (insert (make-string new-w ?\s)))))))
                          (setq done (>= (line-end-position) end-mark))
                          (unless done
                            (goto-char lbol)
                            (forward-line 1)))))))
              (set-marker end-mark nil))
            (goto-char (point-min))
            (forward-line (1- orig-line))
            (move-to-column (max 0 (- orig-col shift)))))))))

(defun djot--move-item (direction)
  "Move the current Djot list item in DIRECTION (-1 up, 1 down)."
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((ctx (djot--innermost-list-context t)))
      (unless ctx
        (user-error "No Djot list item at point"))
      (pcase-let* ((`(,list-entry ,item ,_qdepth) ctx)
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
            (pcase-let* ((`(,a-beg . ,a-end)
                          (djot--list-item-line-bounds first))
                         (`(,b-beg . ,b-end)
                          (djot--list-item-line-bounds second)))
              (unless (and (<= (point-min) a-beg) (<= b-end (point-max)))
                (user-error "List item extends outside the restriction"))
              (let* ((a-text (buffer-substring-no-properties a-beg a-end))
                     (sep (buffer-substring-no-properties a-end b-beg))
                     (b-text (buffer-substring-no-properties b-beg b-end))
                     (rel (- (point) (if (< direction 0) b-beg a-beg)))
                     (new-pos (+ (if (< direction 0)
                                     a-beg
                                   (+ a-beg (length b-text) (length sep)))
                                 rel)))
                (atomic-change-group
                  (goto-char a-beg)
                  (delete-region a-beg b-end)
                  (insert b-text sep a-text))
                (goto-char new-pos)))))))))

(defun djot-move-item-up ()
  "Move the current Djot list item above its previous sibling."
  (interactive "*")
  (djot--move-item -1))

(defun djot-move-item-down ()
  "Move the current Djot list item below its next sibling."
  (interactive "*")
  (djot--move-item 1))

(defun djot--on-section-heading-p ()
  "Return non-nil if point is on a top-level Djot section heading."
  (let ((pos (if (and (eobp) (not (bolp))) (1- (point)) (point))))
    (save-restriction
      (widen)
      (let ((block (save-excursion (goto-char pos) (djot-block-at-point))))
        (eq (plist-get block :type) 'heading)))))

(defun djot-move-up ()
  "Move the current Djot section subtree, list item or table row up."
  (interactive "*")
  (cond
   ((djot--on-section-heading-p) (djot-move-subtree-up))
   ((djot--table-row-at-point-p) (djot-table-move-row-up))
   ((djot--innermost-list-context t) (djot-move-item-up))
   (t (user-error "Point is not on a Djot heading, list item or table row"))))

(defun djot-move-down ()
  "Move the current Djot section subtree, list item or table row down."
  (interactive "*")
  (cond
   ((djot--on-section-heading-p) (djot-move-subtree-down))
   ((djot--table-row-at-point-p) (djot-table-move-row-down))
   ((djot--innermost-list-context t) (djot-move-item-down))
   (t (user-error "Point is not on a Djot heading, list item or table row"))))

(defun djot--meta-lr-key-filter (cmd)
  "Return CMD on a Djot section heading, list item or table row, else nil."
  (when (> (buffer-size) 0)
    (let* ((pos (if (and (eobp) (not (bolp))) (1- (point)) (point)))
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
             (djot--innermost-list-context t))
        cmd)))))

(defun djot--table-row-key-filter (cmd)
  "Return CMD when point is on a Djot pipe table row, else nil."
  (and (djot--table-row-at-point-p) cmd))

(defun djot-promote-or-dedent (&optional arg)
  "Promote heading, dedent list item, or move table column left at point.
Pass prefix ARG to `djot-promote-heading' on a heading."
  (interactive "*P")
  (cond
   ((djot--on-section-heading-p) (djot-promote-heading arg))
   ((djot--table-row-at-point-p) (djot-table-move-column-left))
   ((djot--innermost-list-context t) (djot-dedent-item))
   (t (user-error "Point is not on a Djot heading, list item or table row"))))

(defun djot-demote-or-indent (&optional arg)
  "Demote heading, indent list item, or move table column right at point.
Pass prefix ARG to `djot-demote-heading' on a heading."
  (interactive "*P")
  (cond
   ((djot--on-section-heading-p) (djot-demote-heading arg))
   ((djot--table-row-at-point-p) (djot-table-move-column-right))
   ((djot--innermost-list-context t) (djot-indent-item))
   (t (user-error "Point is not on a Djot heading, list item or table row"))))

(defun djot-promote-subtree-or-dedent ()
  "Promote heading subtree, dedent list item, or delete table column."
  (interactive "*")
  (cond
   ((djot--on-section-heading-p) (djot-promote-heading t))
   ((djot--table-row-at-point-p) (djot-table-delete-column))
   ((djot--innermost-list-context t) (djot-dedent-item))
   (t (user-error "Point is not on a Djot heading, list item or table row"))))

(defun djot-demote-subtree-or-indent ()
  "Demote heading subtree, indent list item, or insert table column left."
  (interactive "*")
  (cond
   ((djot--on-section-heading-p) (djot-demote-heading t))
   ((djot--table-row-at-point-p) (djot-table-insert-column t))
   ((djot--innermost-list-context t) (djot-indent-item))
   (t (user-error "Point is not on a Djot heading, list item or table row"))))

;;;; Smart indentation for list and blockquote continuations

(defun djot--list-cont-prefix (item has-quote)
  "Compute the continuation line prefix for list ITEM.
When HAS-QUOTE is non-nil, keep blockquote `>' markers intact."
  (let* ((open (plist-get item :open))
         (obeg (car open))
         (oend (cdr open)))
    (when (and obeg oend (<= (point-min) obeg oend (point-max)))
      (save-excursion
        (goto-char obeg)
        (let* ((ibol (line-beginning-position))
               (ieol (line-end-position))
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
                  (concat (buffer-substring-no-properties ibol oend) " "))))
          (djot--fill-cont-prefix first-prefix has-quote))))))

(defun djot--quote-cont-prefix (bol qdepth)
  "Extract a QDEPTH blockquote continuation prefix from the line at BOL."
  (save-excursion
    (goto-char bol)
    (let ((eol (line-end-position))
          (parts nil)
          (rem qdepth))
      (while (and (> rem 0) (< (point) eol))
        (let ((p (point)))
          (skip-chars-forward " \t" eol)
          (if (and (< (point) eol) (eq (char-after) ?>))
              (progn
                (forward-char 1)
                (push (buffer-substring-no-properties p (point)) parts)
                (if (and (< (point) eol) (memq (char-after) '(?\s ?\t)))
                    (progn
                      (push (char-to-string (char-after)) parts)
                      (forward-char 1))
                  (push " " parts))
                (setq rem (1- rem)))
            (setq rem 0))))
      (while (> rem 0)
        (push "> " parts)
        (setq rem (1- rem)))
      (apply #'concat (nreverse parts)))))

(defun djot--indent-path-info (pos)
  "Analyze `djot-source-path-at-point' at POS for indentation.
Return (BLOCKED ITEM BQ QDEPTH) or nil."
  (let ((path (save-excursion
                (goto-char pos)
                (djot-source-path-at-point)))
        blocked item bq (qdepth 0))
    (dolist (entry path)
      (let ((type (plist-get entry :type)))
        (cond
         ((memq type '(code-block raw-block table heading
                       thematic-break link-definition))
          (setq blocked t))
         ((eq type 'blockquote)
          (setq qdepth (1+ qdepth)
                bq entry))
         ((eq type 'list-item)
          (setq item entry)))))
    (list blocked item bq qdepth)))

(defun djot--indent-target ()
  "Return (PREFIX . QDEPTH) for the current line's indentation, or nil."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (blank (save-excursion
                  (goto-char bol)
                  (skip-chars-forward " \t" eol)
                  (= (point) eol))))
    (if blank
        (when (> bol (point-min))
          (save-excursion
            (goto-char bol)
            (forward-line -1)
            (let* ((pbol (line-beginning-position))
                   (peol (line-end-position))
                   (has-text
                    (save-excursion
                      (goto-char pbol)
                      (skip-chars-forward " \t>" peol)
                      (< (point) peol))))
              (when has-text
                (pcase-let ((`(,blocked ,item ,bq ,qdepth)
                             (djot--indent-path-info
                              (djot--line-probe-pos pbol peol))))
                  (unless blocked
                    (cond
                     (item
                      (when-let* ((pre (djot--list-cont-prefix
                                        item (> qdepth 0))))
                        (cons pre qdepth)))
                     (bq
                      (cons (djot--quote-cont-prefix pbol qdepth)
                            qdepth)))))))))
      ;; Non-blank line.
      (let ((quote-only (save-excursion
                          (goto-char bol)
                          (skip-chars-forward " \t>" eol)
                          (= (point) eol))))
        (unless quote-only
          (pcase-let ((`(,blocked ,item ,bq ,qdepth)
                       (djot--indent-path-info
                        (djot--line-probe-pos bol eol))))
            (unless blocked
              (cond
               (item
                (let ((obeg (car (plist-get item :open))))
                  (unless (and obeg (<= bol obeg eol))
                    (when-let* ((pre (djot--list-cont-prefix
                                      item (> qdepth 0))))
                      (cons pre qdepth)))))
               (bq
                (let ((bq-bol (save-excursion
                                (goto-char (plist-get bq :beg))
                                (line-beginning-position))))
                  (when (> bol bq-bol)
                    (cons (djot--quote-cont-prefix bq-bol qdepth)
                          qdepth))))))))))))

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
                     (eol (line-end-position))
                     (cur-end (save-excursion
                                (goto-char bol)
                                (djot--skip-quote-prefixes qdepth eol)
                                (skip-chars-forward " \t" eol)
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

(defun djot-toggle-checkbox ()
  "Toggle the Djot task list checkbox of the innermost list item at point.
Switch between `[ ]' and `[x]' (clearing `[X]' to `[ ]').  Ignore code
fences, verbatim spans and non-task list items."
  (interactive "*")
  (save-match-data
    (let* ((item (djot--innermost-list-item))
           (open (and item (plist-get item :open)))
           (obeg (car open))
           (oend (cdr open))
           (marker (and obeg oend
                        (<= (point-min) obeg oend (point-max))
                        (buffer-substring-no-properties obeg oend)))
           (lm (and marker (djot--list-marker-match (concat marker " "))))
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
            (delete-char 1)
            (insert replacement)))))))

(defun djot--next-list-marker (marker lm)
  "Return the next item marker string following MARKER described by LM."
  (cond
   ((and lm (djot--lm-task lm))
    (concat (substring marker 0 (- (length marker) 3)) "[ ] "))
   ((string-match "\\`(\\([0-9]+\\))\\'" marker)
    (format "(%d) " (1+ (string-to-number (match-string 1 marker)))))
   ((string-match "\\`\\([0-9]+\\)\\([.)]\\)\\'" marker)
    (format "%d%s "
            (1+ (string-to-number (match-string 1 marker)))
            (match-string 2 marker)))
   ((string-match "\\`(\\([a-yA-Y]\\))\\'" marker)
    (format "(%c) " (1+ (aref (match-string 1 marker) 0))))
   ((string-match "\\`\\([a-yA-Y]\\)\\([.)]\\)\\'" marker)
    (format "%c%s "
            (1+ (aref (match-string 1 marker) 0))
            (match-string 2 marker)))
   (t (concat marker " "))))

(defun djot-insert-item ()
  "Insert a new Djot list item after the current line matching the item here.
Task list items continue as unchecked `[ ]' items, and decimal or
single-letter ordered markers increment automatically."
  (interactive "*")
  (save-match-data
    (let* ((item (djot--innermost-list-item t))
           (open (and item (plist-get item :open)))
           (obeg (car open))
           (oend (cdr open)))
      (unless (and obeg oend (<= (point-min) obeg oend (point-max)))
        (user-error "No Djot list item at point"))
      (let* ((lead (save-excursion
                     (goto-char obeg)
                     (buffer-substring-no-properties
                      (line-beginning-position) obeg)))
             (marker (buffer-substring-no-properties obeg oend))
             (lm (djot--list-marker-match (concat marker " ")))
             (next (djot--next-list-marker marker lm)))
        (end-of-line)
        (insert "\n" lead next)))))

(defun djot-insert-todo-item ()
  "Insert a new unchecked Djot task list item (`- [ ] ') after current line."
  (interactive "*")
  (save-match-data
    (let* ((item (djot--innermost-list-item t))
           (open (and item (plist-get item :open)))
           (obeg (car open))
           (oend (cdr open)))
      (unless (and obeg oend (<= (point-min) obeg oend (point-max)))
        (user-error "No Djot list item at point"))
      (let* ((lead (save-excursion
                     (goto-char obeg)
                     (buffer-substring-no-properties
                      (line-beginning-position) obeg)))
             (marker (buffer-substring-no-properties obeg oend))
             (bullet (if (memq (aref marker 0) '(?- ?* ?+))
                         (substring marker 0 1)
                       "-")))
        (end-of-line)
        (insert "\n" lead bullet " [ ] ")))))

(defun djot--ordered-marker-spec (marker)
  "Return `(KIND START DELIM)' for ordered list MARKER, or nil."
  (cond
   ((string-match "\\`(\\([0-9]+\\))\\'" marker)
    (list 'num (string-to-number (match-string 1 marker)) 'paren))
   ((string-match "\\`\\([0-9]+\\)\\([.)]\\)\\'" marker)
    (list 'num (string-to-number (match-string 1 marker))
          (match-string 2 marker)))
   ((string-match "\\`(\\([a-zA-Z]\\))\\'" marker)
    (list 'alpha (aref (match-string 1 marker) 0) 'paren))
   ((string-match "\\`\\([a-zA-Z]\\)\\([.)]\\)\\'" marker)
    (list 'alpha (aref (match-string 1 marker) 0) (match-string 2 marker)))))

(defun djot--format-ordered-marker (kind val delim)
  "Format ordered list marker from KIND (`num'/`alpha'), VAL and DELIM."
  (let ((body (if (eq kind 'num)
                  (number-to-string val)
                (char-to-string val))))
    (if (eq delim 'paren)
        (concat "(" body ")")
      (concat body delim))))

(defun djot-renumber-list (&optional start)
  "Renumber the current ordered Djot list sequentially.
With numeric prefix START, begin numbering at START; otherwise preserve
the starting value of the first item."
  (interactive "*P")
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((ctx (djot--innermost-list-context t)))
      (unless ctx
        (user-error "No Djot ordered list at point"))
      (let* ((siblings (djot--list-siblings (car ctx)))
             (first-open (and siblings (plist-get (car siblings) :open)))
             (first-mark (and first-open
                              (<= (point-min) (car first-open)
                                  (cdr first-open) (point-max))
                              (buffer-substring-no-properties
                               (car first-open) (cdr first-open))))
             (spec (and first-mark (djot--ordered-marker-spec first-mark))))
        (unless spec
          (user-error "No Djot ordered list at point"))
        (pcase-let* ((`(,kind ,base ,delim) spec)
                     (val (if (and start (eq kind 'num))
                              (prefix-numeric-value start)
                            base))
                     (max-alpha (and (eq kind 'alpha)
                                     (if (<= base ?Z) ?Z ?z)))
                     (edits nil))
          (dolist (sib siblings)
            (let* ((open (plist-get sib :open))
                   (obeg (car open))
                   (oend (cdr open)))
              (unless (and obeg oend (<= (point-min) obeg oend (point-max)))
                (user-error "Ordered list extends outside the restriction"))
              (when (and max-alpha (> val max-alpha))
                (user-error "Alphabetical list exceeds Z"))
              (let ((old (buffer-substring-no-properties obeg oend))
                    (new (djot--format-ordered-marker kind val delim)))
                (unless (equal old new)
                  (push (list obeg oend new) edits)))
              (setq val (1+ val))))
          (when edits
            (atomic-change-group
              (save-excursion
                (dolist (ed edits)
                  (goto-char (car ed))
                  (delete-region (car ed) (cadr ed))
                  (insert (nth 2 ed)))))))))))

(defun djot-meta-return ()
  "Insert a new Djot list item or sibling heading at point."
  (interactive "*")
  (cond
   ((djot--innermost-list-item t) (djot-insert-item))
   ((djot--on-section-heading-p)
    (let* ((pos (if (and (eobp) (not (bolp))) (1- (point)) (point)))
           (lower (point-min))
           (upper (point-max))
           (heading
            (save-restriction
              (widen)
              (let ((rest (djot--headings t)) found)
                (while (and rest (not found))
                  (let ((h (pop rest)))
                    (when (and (<= (djot--heading-block-beg h) pos)
                               (< pos (nth 3 h)))
                      (setq found h))))
                found))))
      (unless heading
        (user-error "Point is not on a Djot heading or list item"))
      (let* ((hbeg (cadr heading))
             (level (car heading))
             (indent (save-restriction
                       (widen)
                       (save-excursion
                         (goto-char hbeg)
                         (buffer-substring-no-properties
                          (line-beginning-position) hbeg))))
             (eol (save-excursion
                    (when (< (point) hbeg) (goto-char hbeg))
                    (line-end-position))))
        (unless (<= lower eol upper)
          (user-error "Heading extends outside the restriction"))
        (djot--fold-reveal-point eol)
        (goto-char eol)
        (insert "\n\n" indent (make-string level ?#) " "))))
   (t (user-error "Point is not on a Djot heading or list item"))))

;;;; Pipe table editing

(cl-defstruct (djot--trow (:constructor djot--make-trow))
  "One physical pipe row in a Djot table."
  bol eol prefix kind pipes cells)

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

(defun djot--table-parse-line (bol eol qdepth)
  "Parse physical line BOL..EOL under QDEPTH blockquotes as a `djot--trow'."
  (save-excursion
    (goto-char bol)
    (djot--skip-quote-prefixes qdepth eol)
    (skip-chars-forward " \t" eol)
    (when (and (< (point) eol) (eq (char-after) ?|))
      (let* ((pipe-beg (point))
             (prefix (buffer-substring-no-properties bol pipe-beg))
             (line (buffer-substring-no-properties pipe-beg eol))
             (len (length line))
             (end (djot--table-final-pipe line 1 len)))
        (when end
          (let ((sep (and (< 1 end)
                          (memq (aref line 1) '(?- ?:))
                          (djot--table-separator-alignments line 1 end)))
                (rel-pipes (djot--table-pipe-positions line 1 end)))
            (when rel-pipes
              (let ((abs-pipes (mapcar (lambda (p) (+ pipe-beg p)) rel-pipes)))
                (if sep
                    (djot--make-trow :bol bol :eol eol :prefix prefix
                                     :kind 'sep :pipes abs-pipes :cells sep)
                  (let ((p rel-pipes) cells)
                    (while (cdr p)
                      (push (djot--slice-table-cell line (1+ (car p)) (cadr p))
                            cells)
                      (setq p (cdr p)))
                    (djot--make-trow :bol bol :eol eol :prefix prefix
                                     :kind 'row :pipes abs-pipes
                                     :cells (nreverse cells))))))))))))

(defun djot--table-col-at (pos pipes ncols)
  "Return the 0-based column index of POS relative to PIPES within NCOLS."
  (let ((col 0)
        (p pipes))
    (while (and (cdr p) (> pos (cadr p)))
      (setq col (1+ col)
            p (cdr p)))
    (min col (max 0 (1- ncols)))))

(defun djot--table-context (&optional require-row)
  "Return table context at point, or nil if not inside a Djot pipe table.
With REQUIRE-ROW, return nil unless point lies on an actual pipe row.
Return (ROWS CUR-ROW CUR-COL NCOLS FIRST-BOL LAST-EOL PREFIX)."
  (save-match-data
    (let* ((bol (line-beginning-position))
           (eol (line-end-position))
           (path (save-excursion
                   (goto-char (djot--line-probe-pos bol eol))
                   (djot-source-path-at-point)))
           blocked tbl (qdepth 0))
      (dolist (entry path)
        (let ((type (plist-get entry :type)))
          (cond
           ((memq type '(code-block raw-block)) (setq blocked t))
           ((eq type 'blockquote) (setq qdepth (1+ qdepth)))
           ((eq type 'table) (setq tbl entry)))))
      (when (and tbl (not blocked))
        (let ((tbeg (plist-get tbl :beg))
              (tend (plist-get tbl :end))
              (pt (point))
              rows cur-idx)
          (save-excursion
            (goto-char tbeg)
            (beginning-of-line)
            (let ((done nil))
              (while (and (not done) (< (point) tend))
                (let* ((lbol (point))
                       (leol (line-end-position))
                       (row (djot--table-parse-line lbol leol qdepth)))
                  (when row
                    (when (and (<= lbol pt) (<= pt leol))
                      (setq cur-idx (length rows)))
                    (push row rows))
                  (setq done (>= leol (1- tend)))
                  (unless done
                    (forward-line 1)
                    (when (= (point) lbol) (setq done t)))))))
          (when (and rows (or (not require-row) cur-idx))
            (let* ((vec (vconcat (nreverse rows)))
                   (n (length vec))
                   (ncols 1))
              (dotimes (i n)
                (setq ncols (max ncols (length (djot--trow-cells
                                                (aref vec i))))))
              (let* ((cur-row (and cur-idx (aref vec cur-idx)))
                     (cur-col (and cur-row
                                   (djot--table-col-at
                                    pt (djot--trow-pipes cur-row) ncols)))
                     (first-bol (djot--trow-bol (aref vec 0)))
                     (last-eol (djot--trow-eol (aref vec (1- n))))
                     (prefix (djot--trow-prefix (aref vec 0))))
                (list vec cur-idx cur-col ncols
                      first-bol last-eol prefix)))))))))

(defun djot--table-row-at-point-p ()
  "Return non-nil when point is on a Djot pipe table row."
  (save-excursion
    (let ((eol (line-end-position)))
      (beginning-of-line)
      (skip-chars-forward " \t>" eol)
      (and (< (point) eol)
           (eq (char-after) ?|)
           (not (null (djot--table-context t)))))))

(defun djot--tab-key-filter (_cmd)
  "Select a table or folding command for TAB when applicable, else nil."
  (cond
   ((djot--table-row-at-point-p) #'djot-table-next-cell)
   ((djot--fold-maybe-p) #'djot-cycle)))

(defun djot--backtab-key-filter (_cmd)
  "Select table cell navigation or global folding for S-TAB."
  (if (djot--table-row-at-point-p)
      #'djot-table-previous-cell
    #'djot-global-cycle))

(defun djot--task-item-at-point-p ()
  "Return non-nil if point is inside a Djot task list item."
  (save-match-data
    (let* ((item (djot--innermost-list-item))
           (open (and item (plist-get item :open)))
           (obeg (car open))
           (oend (cdr open))
           (marker (and obeg oend
                        (<= (point-min) obeg oend (point-max))
                        (buffer-substring-no-properties obeg oend)))
           (lm (and marker (djot--list-marker-match (concat marker " ")))))
      (and lm (djot--lm-task lm)))))

(defun djot--ordered-list-at-point-p ()
  "Return non-nil if point is inside an ordered Djot list item."
  (save-match-data
    (when-let* ((ctx (djot--innermost-list-context t))
                (siblings (djot--list-siblings (car ctx)))
                (open (plist-get (car siblings) :open))
                (_ (<= (point-min) (car open) (cdr open) (point-max))))
      (djot--ordered-marker-spec
       (buffer-substring-no-properties (car open) (cdr open))))))

(defun djot-ctrl-c-ctrl-c ()
  "Run context-sensitive `C-c C-c' action in `djot-mode'.
Align pipe tables, jump between footnote references and definitions,
toggle task checkboxes, or renumber ordered lists."
  (interactive)
  (let ((fn-ctx (djot--footnote-context-at-point)))
    (cond
     ((djot--table-row-at-point-p) (djot-table-align))
     ((eq (car fn-ctx) 'ref) (djot-follow-link))
     ((djot--task-item-at-point-p) (djot-toggle-checkbox))
     ((djot--ordered-list-at-point-p) (djot-renumber-list))
     ((eq (car fn-ctx) 'def) (djot--footnote-jump-to-ref (cdr fn-ctx)))
     (t (user-error "Nothing to act on at point")))))

(defun djot--table-pad-cells (cells ncols fill)
  "Return a fresh list of length NCOLS from CELLS padded with FILL."
  (let (out)
    (dotimes (c ncols)
      (push (if (< c (length cells)) (nth c cells) fill) out))
    (nreverse out)))

(defun djot--table-format-sep-cell (align width)
  "Format a Djot separator cell for ALIGN and content display WIDTH."
  (pcase align
    ('left   (concat ":" (make-string (1+ width) ?-)))
    ('right  (concat (make-string (1+ width) ?-) ":"))
    ('center (concat ":" (make-string width ?-) ":"))
    (_       (make-string (+ width 2) ?-))))

(defun djot--table-format-data-cell (text align width)
  "Format a Djot data cell TEXT for ALIGN and column display WIDTH."
  (let ((pad (max 0 (- width (string-width text)))))
    (pcase align
      ('right (concat " " (make-string pad ?\s) text " "))
      ('center (let* ((lp (/ pad 2))
                      (rp (- pad lp)))
                 (concat " " (make-string lp ?\s) text
                         (make-string rp ?\s) " ")))
      (_ (concat " " text (make-string pad ?\s) " ")))))

(defun djot--table-render (rows ncols prefix newline)
  "Render table ROWS with NCOLS, line PREFIX and NEWLINE separator."
  (let ((widths (make-vector ncols 1))
        (first-sep nil)
        (n (length rows)))
    (dotimes (i n)
      (let ((row (aref rows i)))
        (if (eq (djot--trow-kind row) 'sep)
            (unless first-sep
              (setq first-sep (djot--table-pad-cells
                               (djot--trow-cells row) ncols 'default)))
          (let ((cells (djot--trow-cells row))
                (c 0))
            (while (and cells (< c ncols))
              (let ((w (string-width (car cells))))
                (when (> w (aref widths c))
                  (setf (aref widths c) w)))
              (setq cells (cdr cells)
                    c (1+ c)))))))
    (let ((aligns (or first-sep (make-list ncols 'default)))
          lines)
      (dotimes (i n)
        (let* ((row (aref rows i))
               (kind (djot--trow-kind row))
               parts)
          (if (eq kind 'sep)
              (progn
                (setq aligns (djot--table-pad-cells
                              (djot--trow-cells row) ncols 'default))
                (dotimes (c ncols)
                  (push (djot--table-format-sep-cell
                         (nth c aligns) (aref widths c))
                        parts)))
            (let ((cells (djot--table-pad-cells
                          (djot--trow-cells row) ncols "")))
              (dotimes (c ncols)
                (push (djot--table-format-data-cell
                       (nth c cells) (nth c aligns) (aref widths c))
                      parts))))
          (push (concat prefix "|" (mapconcat #'identity (nreverse parts) "|")
                        "|")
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

(defun djot--table-goto-cell (first-bol row-idx col-idx &optional offset)
  "Move point to cell (ROW-IDX, COL-IDX) starting from table FIRST-BOL.
When OFFSET is non-nil, advance OFFSET characters into the cell text."
  (goto-char first-bol)
  (forward-line row-idx)
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (qdepth (save-excursion
                   (goto-char bol)
                   (let ((n 0))
                     (while (and (< (point) eol)
                                 (progn (skip-chars-forward " \t" eol)
                                        (and (< (point) eol)
                                             (eq (char-after) ?>))))
                       (forward-char 1)
                       (setq n (1+ n)))
                     n)))
         (row (djot--table-parse-line bol eol qdepth)))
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
            (goto-char (min (+ p0 2) p1))))))))

(defun djot--table-newline (first-bol last-eol)
  "Return the line ending style used in FIRST-BOL..LAST-EOL."
  (save-excursion
    (goto-char first-bol)
    (end-of-line)
    (if (and (< (point) last-eol) (eq (char-before) ?\r))
        "\r\n" "\n")))

(defun djot--table-apply (first-bol last-eol new-text)
  "Replace FIRST-BOL..LAST-EOL with NEW-TEXT when different."
  (let ((old-text (buffer-substring-no-properties first-bol last-eol)))
    (unless (equal old-text new-text)
      (barf-if-buffer-read-only)
      (atomic-change-group
        (goto-char first-bol)
        (delete-region first-bol last-eol)
        (insert new-text)))))

(defun djot-table-align ()
  "Align columns and separator rows of the Djot pipe table at point."
  (interactive "*")
  (barf-if-buffer-read-only)
  (let ((ctx (djot--table-context)))
    (unless ctx
      (user-error "No Djot pipe table at point"))
    (pcase-let* ((`(,rows ,cur-row ,cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx)
                 (nl (djot--table-newline first-bol last-eol))
                 (offset (and cur-row cur-col
                              (djot--table-cell-offset
                               (aref rows cur-row) cur-col (point))))
                 (rendered (djot--table-render rows ncols prefix nl)))
      (djot--table-apply first-bol last-eol rendered)
      (when (and cur-row cur-col)
        (djot--table-goto-cell first-bol cur-row cur-col offset)))))

(defun djot-table-next-cell ()
  "Move to the next data cell in the Djot pipe table at point.
Align the table first when writable, skip separator rows, and append a
new row when advancing past the last cell."
  (interactive)
  (let ((ctx (djot--table-context t)))
    (unless ctx
      (user-error "Point is not on a Djot table row"))
    (pcase-let* ((`(,rows ,cur-row ,cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx)
                 (nrows (length rows))
                 (nr cur-row)
                 (nc (1+ cur-col))
                 (nl (djot--table-newline first-bol last-eol)))
      (when (>= nc ncols)
        (setq nr (1+ nr) nc 0))
      (while (and (< nr nrows)
                  (eq (djot--trow-kind (aref rows nr)) 'sep))
        (setq nr (1+ nr) nc 0))
      (if (< nr nrows)
          (progn
            (unless buffer-read-only
              (djot--table-apply
               first-bol last-eol
               (djot--table-render rows ncols prefix nl)))
            (djot--table-goto-cell first-bol nr nc))
        (when buffer-read-only
          (user-error "End of Djot table"))
        (let* ((blank (djot--make-trow
                       :prefix prefix :kind 'row
                       :cells (make-list ncols "")))
               (extended (vconcat rows (vector blank)))
               (rendered (djot--table-render extended ncols prefix nl)))
          (djot--table-apply first-bol last-eol rendered)
          (djot--table-goto-cell first-bol nrows 0))))))

(defun djot-table-previous-cell ()
  "Move to the previous data cell in the Djot pipe table at point.
Align the table first when writable and skip separator rows."
  (interactive)
  (let ((ctx (djot--table-context t)))
    (unless ctx
      (user-error "Point is not on a Djot table row"))
    (pcase-let* ((`(,rows ,cur-row ,cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx)
                 (pr cur-row)
                 (pc (1- cur-col))
                 (nl (djot--table-newline first-bol last-eol)))
      (when (< pc 0)
        (setq pr (1- pr) pc (1- ncols)))
      (while (and (>= pr 0)
                  (eq (djot--trow-kind (aref rows pr)) 'sep))
        (setq pr (1- pr) pc (1- ncols)))
      (when (< pr 0)
        (user-error "Beginning of Djot table"))
      (unless buffer-read-only
        (djot--table-apply
         first-bol last-eol
         (djot--table-render rows ncols prefix nl)))
      (djot--table-goto-cell first-bol pr pc))))

(defun djot-table-insert-row (&optional above)
  "Insert an empty row below the current Djot pipe table row.
With prefix argument ABOVE, insert the new row above the current row."
  (interactive "*P")
  (barf-if-buffer-read-only)
  (let ((ctx (djot--table-context t)))
    (unless ctx
      (user-error "Point is not on a Djot table row"))
    (pcase-let* ((`(,rows ,cur-row ,_cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx)
                 (idx (if above cur-row (1+ cur-row)))
                 (blank (djot--make-trow
                         :prefix prefix :kind 'row
                         :cells (make-list ncols "")))
                 (new-rows (vconcat (cl-subseq rows 0 idx)
                                    (vector blank)
                                    (cl-subseq rows idx)))
                 (nl (djot--table-newline first-bol last-eol)))
      (djot--table-apply
       first-bol last-eol
       (djot--table-render new-rows ncols prefix nl))
      (djot--table-goto-cell first-bol idx 0))))

(defun djot-table-delete-row ()
  "Delete the current row of the Djot pipe table at point."
  (interactive "*")
  (barf-if-buffer-read-only)
  (let ((ctx (djot--table-context t)))
    (unless ctx
      (user-error "Point is not on a Djot table row"))
    (pcase-let* ((`(,rows ,cur-row ,cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx)
                 (nrows (length rows)))
      (when (<= nrows 1)
        (user-error "Cannot delete the only row of a table"))
      (let* ((new-rows (vconcat (cl-subseq rows 0 cur-row)
                                (cl-subseq rows (1+ cur-row))))
             (nl (djot--table-newline first-bol last-eol))
             (target-row (min cur-row (- nrows 2))))
        (djot--table-apply
         first-bol last-eol
         (djot--table-render new-rows ncols prefix nl))
        (djot--table-goto-cell first-bol target-row cur-col)))))

(defun djot-table-insert-column (&optional before)
  "Insert an empty column to the right of the current Djot table column.
With prefix argument BEFORE, insert the new column to the left."
  (interactive "*P")
  (barf-if-buffer-read-only)
  (let ((ctx (djot--table-context t)))
    (unless ctx
      (user-error "Point is not on a Djot table row"))
    (pcase-let* ((`(,rows ,cur-row ,cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx)
                 (idx (if before cur-col (1+ cur-col)))
                 (new-ncols (1+ ncols))
                 (new-rows
                  (vconcat
                   (mapcar
                    (lambda (row)
                      (let* ((sep (eq (djot--trow-kind row) 'sep))
                             (fill (if sep 'default ""))
                             (padded (djot--table-pad-cells
                                      (djot--trow-cells row) ncols fill))
                             (spliced (append (cl-subseq padded 0 idx)
                                              (list fill)
                                              (cl-subseq padded idx))))
                        (djot--make-trow :prefix (djot--trow-prefix row)
                                         :kind (djot--trow-kind row)
                                         :cells spliced)))
                    rows)))
                 (nl (djot--table-newline first-bol last-eol)))
      (djot--table-apply
       first-bol last-eol
       (djot--table-render new-rows new-ncols prefix nl))
      (djot--table-goto-cell first-bol cur-row idx))))

(defun djot-table-delete-column ()
  "Delete the current column from the Djot pipe table at point."
  (interactive "*")
  (barf-if-buffer-read-only)
  (let ((ctx (djot--table-context t)))
    (unless ctx
      (user-error "Point is not on a Djot table row"))
    (pcase-let* ((`(,rows ,cur-row ,cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx))
      (when (<= ncols 1)
        (user-error "Cannot delete the only column of a table"))
      (let* ((new-ncols (1- ncols))
             (new-rows
              (vconcat
               (mapcar
                (lambda (row)
                  (let* ((sep (eq (djot--trow-kind row) 'sep))
                         (fill (if sep 'default ""))
                         (padded (djot--table-pad-cells
                                  (djot--trow-cells row) ncols fill))
                         (trimmed (append (cl-subseq padded 0 cur-col)
                                          (cl-subseq padded (1+ cur-col)))))
                    (djot--make-trow :prefix (djot--trow-prefix row)
                                     :kind (djot--trow-kind row)
                                     :cells trimmed)))
                rows)))
             (nl (djot--table-newline first-bol last-eol))
             (target-col (min cur-col (1- new-ncols))))
        (djot--table-apply
         first-bol last-eol
         (djot--table-render new-rows new-ncols prefix nl))
        (djot--table-goto-cell first-bol cur-row target-col)))))

(defun djot--table-move-row (direction)
  "Move the current Djot pipe table row in DIRECTION (-1 up, 1 down)."
  (barf-if-buffer-read-only)
  (let ((ctx (djot--table-context t)))
    (unless ctx
      (user-error "Point is not on a Djot table row"))
    (pcase-let* ((`(,rows ,cur-row ,cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx)
                 (target (+ cur-row direction)))
      (when (eq (djot--trow-kind (aref rows cur-row)) 'sep)
        (user-error "Cannot move a table separator row"))
      (when (or (< target 0) (>= target (length rows))
                (eq (djot--trow-kind (aref rows target)) 'sep))
        (user-error "Cannot move table row past header or boundary"))
      (let* ((offset (djot--table-cell-offset
                      (aref rows cur-row) cur-col (point)))
             (swapped (copy-sequence rows))
             (nl (djot--table-newline first-bol last-eol)))
        (aset swapped cur-row (aref rows target))
        (aset swapped target (aref rows cur-row))
        (djot--table-apply
         first-bol last-eol
         (djot--table-render swapped ncols prefix nl))
        (djot--table-goto-cell first-bol target cur-col offset)))))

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
  (let ((ctx (djot--table-context t)))
    (unless ctx
      (user-error "Point is not on a Djot table row"))
    (pcase-let* ((`(,rows ,cur-row ,cur-col ,ncols
                    ,first-bol ,last-eol ,prefix) ctx)
                 (target (+ cur-col direction)))
      (when (or (< target 0) (>= target ncols))
        (user-error "Cannot move table column past boundary"))
      (let* ((offset (djot--table-cell-offset
                      (aref rows cur-row) cur-col (point)))
             (new-rows
              (vconcat
               (mapcar
                (lambda (row)
                  (let* ((sep (eq (djot--trow-kind row) 'sep))
                         (fill (if sep 'default ""))
                         (vec (vconcat (djot--table-pad-cells
                                        (djot--trow-cells row) ncols fill)))
                         (tmp (aref vec cur-col)))
                    (aset vec cur-col (aref vec target))
                    (aset vec target tmp)
                    (djot--make-trow :prefix (djot--trow-prefix row)
                                     :kind (djot--trow-kind row)
                                     :cells (append vec nil))))
                rows)))
             (nl (djot--table-newline first-bol last-eol)))
        (djot--table-apply
         first-bol last-eol
         (djot--table-render new-rows ncols prefix nl))
        (djot--table-goto-cell first-bol cur-row target offset)))))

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
  fence-char fence-len closed-p need-open-nl
  line-prefix quote-prefix qdepth indent newline
  source-tick window-config)

(defvar-local djot--src-edit-sessions nil
  "List of active `djot--src-session' records owned by this Djot buffer.")

(defvar-local djot--src-edit-session nil
  "The `djot--src-session' associated with this dedicated edit buffer.")

(defvar-keymap djot-src-edit-mode-map
  :doc "Keymap for `djot-src-edit-mode'."
  "C-c '"   #'djot-src-edit-exit
  "C-c C-c" #'djot-src-edit-exit
  "C-c C-k" #'djot-src-edit-abort
  "C-x C-s" #'djot-src-edit-save)

(define-minor-mode djot-src-edit-mode
  "Minor mode active in a dedicated Djot code block edit buffer."
  :lighter " Djot-Src"
  :keymap djot-src-edit-mode-map)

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
  (when djot--src-edit-session
    (djot--src-edit-detach djot--src-edit-session)
    (setq djot--src-edit-session nil)))

(defun djot--src-edit-line-info (open-beg)
  "Return (LINE-PREFIX QUOTE-PREFIX QDEPTH INDENT) for fence at OPEN-BEG."
  (save-excursion
    (goto-char open-beg)
    (let* ((bol (line-beginning-position))
           (qdepth 0)
           (p bol)
           (after-q bol))
      (while (< p open-beg)
        (while (and (< p open-beg) (djot--hspace-p (char-after p)))
          (setq p (1+ p)))
        (if (and (< p open-beg) (eq (char-after p) ?>))
            (progn
              (setq qdepth (1+ qdepth) p (1+ p))
              (when (and (< p open-beg) (djot--hspace-p (char-after p)))
                (setq p (1+ p)))
              (setq after-q p))
          (setq p open-beg)))
      (let* ((line-prefix (buffer-substring-no-properties bol open-beg))
             (quote-prefix (djot--quote-blank-prefix bol qdepth))
             (indent (- open-beg after-q)))
        (list line-prefix quote-prefix qdepth indent)))))

(defun djot--src-edit-extract-body (body-beg body-end qdepth indent)
  "Extract code lines from BODY-BEG..BODY-END stripping QDEPTH and INDENT."
  (if (>= body-beg body-end)
      ""
    (let (lines
          (ended-nl (eq (char-before body-end) ?\n)))
      (save-excursion
        (goto-char body-beg)
        (let ((done nil))
          (while (and (not done) (< (point) body-end))
            (let* ((lstart (point))
                   (lend (min (line-end-position) body-end))
                   (cr (and (> lend lstart) (eq (char-before lend) ?\r)))
                   (cend (if cr (1- lend) lend))
                   (cstart (progn
                             (goto-char lstart)
                             (djot--skip-quote-prefixes qdepth cend)
                             (point)))
                   (rem indent))
              (while (and (> rem 0) (< cstart cend)
                          (djot--hspace-p (char-after cstart)))
                (setq cstart (1+ cstart) rem (1- rem)))
              (push (buffer-substring-no-properties cstart cend) lines)
              (goto-char lstart)
              (forward-line 1)
              (when (or (= (point) lstart) (>= (point) body-end))
                (setq done t))))))
      (concat (mapconcat #'identity (nreverse lines) "\n")
              (if ended-nl "\n" "")))))

(defun djot--src-edit-select-mode (lang)
  "Activate an appropriate major mode for LANG in the current edit buffer."
  (let ((modes (djot--code-block-modes lang))
        (activated nil))
    (while (and modes (not activated))
      (let ((mode (pop modes)))
        (condition-case nil
            (progn
              (funcall mode)
              (when (and (string-suffix-p "-ts-mode" (symbol-name mode))
                         (null font-lock-defaults)
                         (or (not (fboundp 'treesit-parser-list))
                             (null (treesit-parser-list))))
                (error "Tree-sitter grammar unavailable for %s" mode))
              (setq activated t))
          (error nil))))
    (unless activated
      (text-mode))))

(defun djot--src-edit-max-fence-run (lines fence-char)
  "Return the longest leading FENCE-CHAR run across LINES."
  (let ((best 0))
    (dolist (line lines)
      (let ((i 0)
            (len (length line)))
        (while (and (< i len) (djot--hspace-p (aref line i)))
          (setq i (1+ i)))
        (let ((start i))
          (while (and (< i len) (eq (aref line i) fence-char))
            (setq i (1+ i)))
          (when (> (- i start) best)
            (setq best (- i start))))))
    best))

(defun djot--src-edit-format-body (text session)
  "Format edited TEXT with SESSION prefixes and return (FORMATTED . MAX-RUN)."
  (let* ((nl (djot--src-session-newline session))
         (line-pre (djot--src-session-line-prefix session))
         (quote-pre (djot--src-session-quote-prefix session))
         (qdepth (djot--src-session-qdepth session))
         (closed (djot--src-session-closed-p session))
         (fchar (djot--src-session-fence-char session)))
    (if (string-empty-p text)
        (cons "" 0)
      (let* ((had-nl (string-suffix-p "\n" text))
             (trimmed (if had-nl (substring text 0 -1) text))
             (lines (split-string trimmed "\n"))
             (max-run (djot--src-edit-max-fence-run lines fchar))
             (prefixed
              (mapcar (lambda (line)
                        (cond
                         ((not (string-empty-p line))
                          (concat line-pre line))
                         ((> qdepth 0) quote-pre)
                         (t "")))
                      lines))
             (joined (mapconcat #'identity prefixed nl)))
        (cons (if (or closed had-nl) (concat joined nl) joined)
              max-run)))))

(defun djot--src-edit-code-block-at-point ()
  "Return the fenced `code-block' or `raw-block' entry at point, or nil."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (path (save-excursion
                 (goto-char (djot--line-probe-pos bol eol))
                 (djot-source-path-at-point)))
         found)
    (dolist (entry path)
      (when (memq (plist-get entry :type) '(code-block raw-block))
        (setq found entry)))
    found))

(defun djot--src-edit-find-existing (open-beg)
  "Return an existing live edit session in this buffer for OPEN-BEG, or nil."
  (cl-find-if
   (lambda (s)
     (and (buffer-live-p (djot--src-session-edit-buf s))
          (let ((m (djot--src-session-open-mark s)))
            (and (markerp m) (eq (marker-position m) open-beg)))))
   djot--src-edit-sessions))

(defun djot-edit-code-block ()
  "Edit the Djot fenced code or raw block at point in a dedicated buffer.
Use \\[djot-src-edit-exit] to write changes back and close,
\\[djot-src-edit-save] to write back without closing, or
\\[djot-src-edit-abort] to discard changes."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((cb (djot--src-edit-code-block-at-point)))
      (unless cb
        (user-error "No Djot code block at point"))
      (let* ((open (plist-get cb :open))
             (close (plist-get cb :close))
             (open-beg (car open))
             (open-end (cdr open))
             (close-beg (car close))
             (close-end (cdr close)))
        (unless (and open-beg open-end)
          (user-error "No Djot code block at point"))
        (if-let* ((existing (djot--src-edit-find-existing open-beg)))
            (pop-to-buffer (djot--src-session-edit-buf existing))
          (let* ((open-eol (save-excursion
                             (goto-char open-end)
                             (line-end-position)))
                 (need-open-nl (and (not close-beg) (>= open-eol (point-max))))
                 (body-beg (if need-open-nl (point-max) (1+ open-eol)))
                 (body-end (if close-beg
                               (save-excursion
                                 (goto-char close-beg)
                                 (line-beginning-position))
                             (plist-get cb :end)))
                 (nl (if (and (> open-eol open-beg)
                              (eq (char-before open-eol) ?\r))
                         "\r\n" "\n"))
                 (fence-str (buffer-substring-no-properties open-beg open-end))
                 (fence (djot--code-fence-match fence-str))
                 (fchar (or (nth 0 fence) ?\`))
                 (flen (or (nth 1 fence) 3))
                 (raw-lang (or (nth 2 fence) ""))
                 (lang (if (and (eq (plist-get cb :type) 'raw-block)
                                (string-prefix-p "=" raw-lang))
                           (substring raw-lang 1)
                         raw-lang)))
            (unless (and (<= (point-min) open-beg)
                         (<= (or close-end body-end) (point-max)))
              (user-error "Code block extends outside the restriction"))
            (pcase-let*
                ((`(,line-pre ,quote-pre ,qdepth ,indent)
                  (djot--src-edit-line-info open-beg))
                 (body-text (djot--src-edit-extract-body
                             body-beg body-end qdepth indent))
                 (rel-line (if (and (>= (point) body-beg) (<= (point) body-end))
                               (count-lines body-beg (line-beginning-position))
                             0))
                 (rel-col (if (and (>= (point) body-beg) (<= (point) body-end))
                              (max 0 (- (current-column)
                                        (string-width line-pre)))
                            0))
                 (src-buf (current-buffer))
                 (wconfig (current-window-configuration))
                 (ov (make-overlay open-beg (or close-end body-end)))
                 (edit-name (format "*Djot Src %s[%s]*"
                                    (buffer-name src-buf)
                                    (if (string-empty-p lang) "text" lang)))
                 (edit-buf (generate-new-buffer edit-name))
                 (session (djot--make-src-session
                           :source src-buf
                           :edit-buf edit-buf
                           :overlay ov
                           :open-mark (copy-marker open-beg nil)
                           :body-beg (copy-marker body-beg nil)
                           :body-end (copy-marker body-end t)
                           :close-mark (and close-beg
                                            (copy-marker close-beg t))
                           :fence-char fchar
                           :fence-len flen
                           :closed-p (not (null close-beg))
                           :need-open-nl need-open-nl
                           :line-prefix line-pre
                           :quote-prefix quote-pre
                           :qdepth qdepth
                           :indent indent
                           :newline nl
                           :source-tick (buffer-chars-modified-tick)
                           :window-config wconfig)))
              (overlay-put ov 'face 'secondary-selection)
              (push session djot--src-edit-sessions)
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
                (goto-char (point-min))
                (forward-line rel-line)
                (move-to-column rel-col)
                (set-buffer-modified-p nil))
              (pop-to-buffer edit-buf))))))))

(defun djot--src-edit-write-back (session)
  "Write current edit buffer contents back into SESSION's Djot source buffer.
Return the updated body start position in the source buffer."
  (let* ((src (djot--src-session-source session))
         (text (buffer-substring-no-properties (point-min) (point-max))))
    (unless (buffer-live-p src)
      (user-error "The Djot source buffer has been killed"))
    (pcase-let ((`(,formatted . ,max-run)
                 (djot--src-edit-format-body text session)))
      (with-current-buffer src
        (barf-if-buffer-read-only)
        (unless (and (marker-buffer (djot--src-session-open-mark session))
                     (marker-buffer (djot--src-session-body-beg session))
                     (marker-buffer (djot--src-session-body-end session)))
          (user-error "Code edit session is no longer attached"))
        (unless (eq (buffer-chars-modified-tick)
                    (djot--src-session-source-tick session))
          (user-error "Source buffer was modified outside code edit"))
        (let* ((open-pos (marker-position
                          (djot--src-session-open-mark session)))
               (bstart (marker-position (djot--src-session-body-beg session)))
               (bend (marker-position (djot--src-session-body-end session)))
               (cm (djot--src-session-close-mark session))
               (close-pos (and cm (marker-position cm)))
               (close-off (and close-pos (- close-pos bend)))
               (need-nl (and (djot--src-session-need-open-nl session)
                             (not (string-empty-p formatted))))
               (nl (djot--src-session-newline session))
               (payload (if need-nl (concat nl formatted) formatted))
               (flen (djot--src-session-fence-len session))
               (fchar (djot--src-session-fence-char session))
               (delta (if (>= max-run flen) (1+ (- max-run flen)) 0))
               (extra (and (> delta 0) (make-string delta fchar)))
               (old-body (buffer-substring-no-properties bstart bend)))
          (unless (and (<= (point-min) open-pos)
                       (<= (or close-pos bend) (point-max)))
            (user-error "Code block extends outside the restriction"))
          (when (or (not (equal old-body payload)) (> delta 0))
            (atomic-change-group
              (save-excursion
                (unless (equal old-body payload)
                  (goto-char bstart)
                  (delete-region bstart bend)
                  (insert payload))
                (let ((new-bend (+ bstart (length payload))))
                  (when (> delta 0)
                    (when close-off
                      (goto-char (+ new-bend close-off))
                      (insert extra))
                    (goto-char open-pos)
                    (insert extra)
                    (setf (djot--src-session-fence-len session)
                          (+ flen delta)))
                  (let* ((new-bstart (+ bstart delta
                                        (if need-nl (length nl) 0)))
                         (final-bend (+ bstart delta (length payload))))
                    (set-marker (djot--src-session-body-beg session)
                                new-bstart)
                    (set-marker (djot--src-session-body-end session)
                                final-bend)
                    (when cm
                      (set-marker cm (+ final-bend close-off)))
                    (when-let* ((ov (djot--src-session-overlay session)))
                      (move-overlay ov open-pos
                                    (if cm
                                        (+ final-bend close-off
                                           (djot--src-session-fence-len
                                            session))
                                      final-bend))))))))
          (when need-nl
            (setf (djot--src-session-need-open-nl session) nil))
          (setf (djot--src-session-source-tick session)
                (buffer-chars-modified-tick))
          (marker-position (djot--src-session-body-beg session)))))))

(defun djot-src-edit-save ()
  "Write the current code block edit buffer back to its Djot source buffer."
  (interactive)
  (unless djot--src-edit-session
    (user-error "Not in a Djot code block edit buffer"))
  (djot--src-edit-write-back djot--src-edit-session)
  (set-buffer-modified-p nil)
  (message "Updated Djot code block"))

(defun djot--src-edit-finish (session write-back)
  "Close SESSION's edit buffer, writing back edits when WRITE-BACK is non-nil."
  (let ((src (djot--src-session-source session))
        (edit-buf (djot--src-session-edit-buf session))
        (wconfig (djot--src-session-window-config session))
        (rel-line (1- (line-number-at-pos)))
        (rel-col (current-column))
        (line-pre (djot--src-session-line-prefix session))
        (body-start nil))
    (when write-back
      (setq body-start (djot--src-edit-write-back session)))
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
        (move-to-column (+ (string-width line-pre) rel-col))))))

(defun djot-src-edit-exit ()
  "Write edits back to the Djot source buffer and close the edit buffer."
  (interactive)
  (unless djot--src-edit-session
    (user-error "Not in a Djot code block edit buffer"))
  (djot--src-edit-finish djot--src-edit-session t))

(defun djot-src-edit-abort ()
  "Discard edits and close the Djot code block edit buffer."
  (interactive)
  (unless djot--src-edit-session
    (user-error "Not in a Djot code block edit buffer"))
  (djot--src-edit-finish djot--src-edit-session nil))

(defun djot--mode-cleanup ()
  "Release the local Djot cache when leaving the mode."
  ;; The local kill hook survives a change of major mode.
  (remove-hook 'kill-buffer-hook #'djot--mode-cleanup t)
  (remove-hook 'change-major-mode-hook #'djot--mode-cleanup t)
  (remove-hook 'xref-backend-functions #'djot--xref-backend t)
  (remove-hook 'which-func-functions #'djot--current-heading-path t)
  (remove-hook 'eldoc-documentation-functions #'djot--eldoc-function t)
  (remove-hook 'completion-at-point-functions #'djot--completion-at-point t)
  (dolist (session (copy-sequence djot--src-edit-sessions))
    (djot--src-edit-detach session))
  (setq djot--src-edit-sessions nil)
  (setq djot--code-fontify-cache nil)
  (save-restriction
    (widen)
    (djot--fold-clear (point-min) (point-max)))
  (remove-from-invisibility-spec '(djot-fold . t))
  (setq djot--fold-global-state nil)
  (djot--markup-apply-state nil)
  (djot--image-apply-state nil)
  (when djot-incremental-mode
    (djot-incremental-mode -1)))

;;;###autoload
(define-derived-mode djot-mode text-mode "Djot"
  "Major mode for editing Djot documents.
Imenu, Outline, Font Lock, folding and block queries share the incremental
cache.  Use \\[djot-cycle] and \\[djot-global-cycle] to fold sections and
blocks; `outline-minor-mode' also remains supported.  Use
\\[djot-toggle-markup-hiding] and \\[djot-toggle-inline-images] to toggle
inline markup hiding and local image previews.
\\{djot-mode-map}"
  (add-to-invisibility-spec '(djot-fold . t))
  (setq-local comment-start "{% ")
  (setq-local comment-end " %}")
  (setq-local comment-start-skip "{%+[ \t]*")
  (setq-local comment-end-skip "[ \t]*%}")
  (setq-local comment-padding "")
  (setq-local comment-use-syntax nil)
  (setq-local paragraph-start djot--paragraph-start-re)
  (setq-local paragraph-separate djot--paragraph-separate-re)
  (setq-local fill-paragraph-function #'djot--fill-paragraph)
  (setq-local indent-line-function #'djot--indent-line)
  (setq-local imenu-create-index-function #'djot--imenu-index)
  (setq-local add-log-current-defun-function #'djot--current-heading-path)
  (add-hook 'which-func-functions #'djot--current-heading-path nil t)
  (add-hook 'eldoc-documentation-functions #'djot--eldoc-function nil t)
  (add-hook 'completion-at-point-functions #'djot--completion-at-point nil t)
  (setq-local outline-search-function #'djot--outline-search)
  (setq-local outline-level #'djot--outline-level)
  (add-hook 'after-change-functions #'djot--imenu-after-change nil t)
  (setq-local font-lock-defaults '(djot--font-lock-keywords t))
  (setq-local font-lock-extend-region-functions
              (cons #'djot--font-lock-extend font-lock-extend-region-functions))
  (setq-local font-lock-extend-after-change-region-function
              #'djot--font-lock-after-change)
  (add-hook 'xref-backend-functions #'djot--xref-backend nil t)
  (add-hook 'change-major-mode-hook #'djot--mode-cleanup nil t)
  (add-hook 'kill-buffer-hook #'djot--mode-cleanup nil t)
  (when djot-hide-markup
    (djot--markup-apply-state t))
  (djot-incremental-mode 1)
  (when (and djot-startup-with-inline-images (display-graphic-p))
    (djot--image-apply-state t)))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.dj\\(?:ot\\)?\\'" . djot-mode))

(provide 'djot-mode)
;;; djot-mode.el ends here
