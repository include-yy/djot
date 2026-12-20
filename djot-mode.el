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

(defvar-keymap djot-mode-map
  :doc "Keymap for `djot-mode'."
  "C-c C-SPC" #'djot-mark-block
  "C-c C-@"   #'djot-mark-block
  "C-c C-n"   #'djot-narrow-to-block
  "C-c C-o"   #'djot-follow-link
  "C-c C-c"   #'djot-toggle-checkbox
  "M-RET"     #'djot-insert-item
  "C-c <"     #'djot-promote-heading
  "C-c >"     #'djot-demote-heading
  "C-c C-p"   #'djot-render-buffer
  "C-c C-e"   #'djot-export)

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

(defcustom djot-fontify-code-blocks t
  "When non-nil, fontify fenced code blocks using their language's major mode.
Set to nil to render all fenced code blocks uniformly with `djot-code'."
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

(defvar-local djot--code-fontify-cache nil
  "Per-tick cache `(TICK . TABLE)' of fontified runs for fenced code blocks.")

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

(defun djot--code-block-fontify-runs (mode text line-map body-beg)
  "Fontify TEXT in MODE and return face intervals or `fallback'.
Each run is `(BEG END . FACE)' in the source buffer's coordinates."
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
                  (idx 0)
                  (mlen (and line-map (length line-map)))
                  runs)
              (while (< pos end)
                (let* ((face (or (get-text-property pos 'face)
                                 (get-text-property pos 'font-lock-face)))
                       (next (min (next-single-property-change
                                   pos 'face nil end)
                                  (next-single-property-change
                                   pos 'font-lock-face nil end))))
                  (when face
                    (if (not line-map)
                        (push (cons (+ body-beg (1- pos))
                                    (cons (+ body-beg (1- next)) face))
                              runs)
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
                              (push (cons (+ b (- s (car seg)))
                                          (cons (+ b (- e (car seg))) face))
                                    runs)))
                          (setq j (1+ j))))))
                  (setq pos next)))
              (nreverse runs)))
        (error 'fallback)))))

(defun djot--code-block-cached-runs (mode beg from end close)
  "Return highlighting in MODE for BEG..END (opener to FROM, closer CLOSE).
Cache `(RUNS LINE-MAP BODY-BEG BODY-END)' or `fallback' per buffer tick."
  (let* ((tick (buffer-chars-modified-tick))
         (table (if (eq tick (car djot--code-fontify-cache))
                    (cdr djot--code-fontify-cache)
                  (let ((fresh (make-hash-table :test #'equal)))
                    (setq djot--code-fontify-cache (cons tick fresh))
                    fresh)))
         (key (list mode beg end))
         (cached (gethash key table 'miss)))
    (if (not (eq cached 'miss))
        cached
      (let* ((ext (djot--code-block-extract beg from end close))
             (result
              (if (or (null ext) (eq ext 'too-large))
                  'fallback
                (pcase-let ((`(,text ,line-map ,body-beg ,body-end) ext))
                  (let ((runs (djot--code-block-fontify-runs
                               mode text line-map body-beg)))
                    (if (eq runs 'fallback)
                        'fallback
                      (list runs line-map body-beg body-end)))))))
        (puthash key result table)
        result))))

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
                 (modes (and fence (djot--code-block-modes (nth 2 fence)))))
            (while (and modes (not handled))
              (let ((mode (pop modes)))
                (if (not (and (< body-start limit) (> body-stop start)))
                    ;; Request touches only fence lines; confirm the mode buffer
                    ;; is usable without running font-lock on the body.
                    (when (djot--fontify-buffer-for-mode mode)
                      (setq handled t))
                  (let ((entry (djot--code-block-cached-runs
                                mode beg from end close)))
                    (when (consp entry)
                      (pcase-let ((`(,runs ,line-map ,body-beg ,body-end)
                                   entry))
                        (if (not line-map)
                            (djot--font-lock-paint
                             body-beg body-end 'djot-code-block start limit)
                          (dotimes (i (length line-map))
                            (let* ((seg (aref line-map i))
                                   (b (nth 2 seg))
                                   (e (+ b (- (cadr seg) (car seg)))))
                              (djot--font-lock-paint
                               b e 'djot-code-block start limit))))
                        (dolist (run runs)
                          (djot--font-lock-paint
                           (car run) (cadr run) (cddr run) start limit))
                        (setq handled t)))))))))))
    (unless handled
      (djot--font-lock-paint (or from beg) (or close end)
                             'djot-code start limit)))
  (when close
    (djot--font-lock-paint close end 'djot-markup start limit)))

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

;;;; Following links and Xref backend

(defun djot--visit-link (buffer pos)
  "Visit POS in BUFFER, saving the origin in the standard xref history."
  (xref-push-marker-stack)
  (unless (eq buffer (current-buffer)) (switch-to-buffer buffer))
  (when pos
    (unless (<= (point-min) pos (point-max)) (widen))
    (goto-char pos)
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
                                 nil)))))))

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

;;;; List and task helpers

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

(defun djot--mode-cleanup ()
  "Release the local Djot cache when leaving the mode."
  ;; The local kill hook survives a change of major mode.
  (remove-hook 'kill-buffer-hook #'djot--mode-cleanup t)
  (remove-hook 'change-major-mode-hook #'djot--mode-cleanup t)
  (remove-hook 'xref-backend-functions #'djot--xref-backend t)
  (remove-hook 'which-func-functions #'djot--current-heading-path t)
  (remove-hook 'eldoc-documentation-functions #'djot--eldoc-function t)
  (remove-hook 'completion-at-point-functions #'djot--completion-at-point t)
  (setq djot--code-fontify-cache nil)
  (when djot-incremental-mode
    (djot-incremental-mode -1)))

;;;###autoload
(define-derived-mode djot-mode text-mode "Djot"
  "Major mode for editing Djot documents.
Imenu, Outline, Font Lock and block queries share the incremental cache.
Enable `outline-minor-mode' to fold sections.
\\{djot-mode-map}"
  (setq-local comment-start "{% ")
  (setq-local comment-end " %}")
  (setq-local comment-start-skip "{%+[ \t]*")
  (setq-local comment-end-skip "[ \t]*%}")
  (setq-local comment-padding "")
  (setq-local comment-use-syntax nil)
  (setq-local paragraph-start djot--paragraph-start-re)
  (setq-local paragraph-separate djot--paragraph-separate-re)
  (setq-local fill-paragraph-function #'djot--fill-paragraph)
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
  (djot-incremental-mode 1))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.dj\\(?:ot\\)?\\'" . djot-mode))

(provide 'djot-mode)
;;; djot-mode.el ends here
