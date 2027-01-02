;;; djot-mode.el --- Major mode for Djot text -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Major mode for editing `.dj' and `.djot' documents, built on top of
;; `djot-incremental' so Font Lock, folding, navigation and structural
;; editing share one per-buffer block and source-path cache.
;;
;; Layered modules (DAG, bottom-up):
;;   `djot-mode-base'    - shared block/prefix/language/observer helpers
;;   `djot-mode-outline' - Imenu, Outline, native folding and headings
;;   `djot-mode-nav'     - links, `xref', Eldoc, CAPF and `djot-lint'
;;   `djot-mode-blocks'  - filling, lists, indent, tables and src-edit
;;   `djot-mode-edit'    - inline toggles, link/footnote and templates
;;   `djot-mode'         - faces, keymaps, Font Lock, images and lifecycle

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot-incremental)
(require 'font-lock)
(require 'djot-mode-base)
(require 'djot-mode-outline)
(require 'djot-mode-nav)
(require 'djot-mode-edit)
(require 'djot-mode-blocks)

(declare-function djot-render-buffer "djot-html" (&optional options))
(declare-function djot-export "djot-html" (&optional output-file options))

;;;; Customization and faces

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
                                (car (djot--skip-quote-prefix
                                      bol eol qdepth t)))))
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

(defvar djot--fontifying-code-block nil
  "Non-nil while fontifying an embedded code block to prevent recursion.")

(defconst djot--code-fontify-cache-limit 128
  "Maximum cached code-block fontification entries per buffer.")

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
        (djot--markup-clear-revealed-state)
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
                   (same-tick (eq (buffer-chars-modified-tick)
                                  (buffer-local-value 'djot--revealed-tick
                                                      owner)))
                   (has-old
                    (or (buffer-local-value 'djot--revealed-spans owner)
                        (with-current-buffer owner
                          (djot--local-marker-pos djot--reveal-beg)))))
              (when has-old
                (djot--markup-restore-revealed nil)
                (when same-tick
                  (djot--markup-clear-revealed-state))))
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
                  (when same-tick
                    (djot--markup-clear-revealed-state)))
              (let* ((target (djot--markup-target-at-point))
                     (outer-beg (nth 0 target))
                     (outer-end (nth 1 target))
                     (new-spans (nth 2 target)))
                (unless (and same-tick (equal new-spans old-spans))
                  (when has-old
                    (djot--markup-restore-revealed new-spans))
                  (if (not new-spans)
                      (when same-tick
                        (djot--markup-clear-revealed-state))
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
                (cond
                 ((and same-tick keep-spans)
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
                 (same-tick
                  (djot--markup-clear-revealed-state)))))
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
          (cond
           ((and mbeg mend (not covers-old) (not same-tick)
                 (or pt-in-req overlaps-old))
            (djot--markup-clear-revealed-state)
            (djot--font-lock-flush-outside mbeg mend start limit))
           ((or pt-in-req covers-old (and overlaps-old (not pt-in-old)))
            (if (and mbeg mend (not covers-old) (not pt-in-old) same-tick)
                (progn
                  (djot--markup-restore-revealed nil)
                  (djot--markup-clear-revealed-state))
              (djot--markup-clear-revealed-state))))))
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
                      (unless (eq table 'heading)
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
  (if (or (not djot-incremental-mode) (eq (car doc-cell) 'full))
      (progn
        (unless (eq (car doc-cell) 'full)
          (setcar doc-cell 'full)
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
                (if (eq tbl 'fallback)
                    (progn
                      (setq tbl (djot--image-doc-targets))
                      (setcar doc-cell 'full)
                      (setcdr doc-cell tbl)
                      (setq entry (cons t tbl)))
                  (setq entry (cons (and in-note t) tbl))
                  (puthash bbeg entry by-block))))
            (and (cdr entry) (gethash (cons beg end) (cdr entry)))))))))

(defun djot--image-prior-brace-p (beg end)
  "Return non-nil if BEG..END has `{' with an earlier `{' in this paragraph."
  (save-excursion
    (goto-char beg)
    (when (search-forward "{" end t)
      (save-restriction
        (widen)
        (goto-char beg)
        (let ((floor (if (re-search-backward "\n[ \t]*\r?\n" nil t)
                         (match-end 0)
                       (point-min))))
          (goto-char beg)
          (search-backward "{" floor t))))))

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
  (let ((had-pending
         (or djot--image-refresh-timer
             djot--image-pending-full
             (and (markerp djot--image-pending-beg)
                  (marker-position djot--image-pending-beg)
                  t)
             (and (markerp djot--image-pending-end)
                  (marker-position djot--image-pending-end)
                  t))))
    (unless (and (markerp djot--image-pending-beg)
                 (eq (marker-buffer djot--image-pending-beg) (current-buffer)))
      (setq djot--image-pending-beg nil))
    (unless (and (markerp djot--image-pending-end)
                 (eq (marker-buffer djot--image-pending-end) (current-buffer)))
      (setq djot--image-pending-end nil))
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
(unless (fboundp 'djot-render-buffer)
  (autoload 'djot-render-buffer "djot-html" nil t))
(unless (fboundp 'djot-export)
  (autoload 'djot-export "djot-html" nil t))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.dj\\(?:ot\\)?\\'" . djot-mode))

(provide 'djot-mode)
;;; djot-mode.el ends here
