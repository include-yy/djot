;;; djot-mode.el --- Major mode for Djot text -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Load this library to edit .dj and .djot files.  Block commands use
;; the same top-level source ranges as the incremental parser.

;;; Code:

(require 'djot-incremental)
(require 'font-lock)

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
  "C-c C-p"   #'djot-render-buffer)

;;;; Parser-driven Font Lock

(defgroup djot nil
  "Editing Djot documents."
  :group 'text)

(defface djot-heading
  '((t :inherit (bold font-lock-function-name-face)))
  "Heading text."
  :group 'djot)

(defface djot-markup
  '((t :inherit font-lock-comment-delimiter-face))
  "Visible formatting delimiters and block markers."
  :group 'djot)

(defface djot-code
  '((t :inherit (font-lock-string-face fixed-pitch)))
  "Inline code and fenced code bodies."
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

(defun djot--font-lock-row (row base start limit)
  "Apply the relative ROW at BASE within START..LIMIT.
The closing suffix includes the destination of a link or image."
  (pcase-let* ((`[,a ,z ,type ,open ,close ,_] row)
               (beg (+ base a)) (end (+ base z))
               (from (if open (+ base open) beg))
               (to (if close (+ base close) end)))
    (when (and (< beg limit) (> end start))
      (when open
        (djot--font-lock-paint beg from 'djot-markup start limit))
      (djot--font-lock-paint from to (djot--font-lock-face type) start limit)
      (when close
        (djot--font-lock-paint
         to end (if (memq type '(link image)) 'djot-link-target 'djot-markup)
         start limit)))))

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
        (when (> (+ base (aref row 1)) start) (push row parents))
        (setq slot (aref row 5))))
    (dolist (row parents)
      (djot--font-lock-row row base start limit))
    (while (and (< i (length rows)) (< (+ base (aref (aref rows i) 0)) limit))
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
            (let ((case-fold-search nil)) (djot--edit-rebuild t))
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
  "Extend a Font Lock request to cover pending source changes.
On the first request there are no old faces to repair.  Build only
the block indexes needed for the requested portion of the buffer."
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
  "Tell JIT Lock what to mark stale without parsing in a change hook.
The next fontification checks the actual extent after refreshing."
  (when (and (bound-and-true-p jit-lock-mode) djot--font-lock-tick)
    (save-excursion
      (save-restriction
        (widen)
        ;; The provisional block is safe for typing past the first word
        ;; of a paragraph on its first line.  Otherwise even a single
        ;; change can open a fence.  Let JIT revisit distant text before
        ;; the edited line is displayed, without eagerly painting it.
        (let ((kind (and djot--edit-tick djot--edit-damage djot--edit-dirty
                         (null (cdr djot--edit-dirty))
                         (car (aref (aref djot--edit-index
                                          (car djot--edit-dirty)) 4)))))
          ;; Definition edits have already passed both line checks.
          (if (or (eq kind 'definition)
                  (and (eq kind 'paragraph)
                       (progn (goto-char end)
                              (= (line-beginning-position)
                                 (aref djot--edit-damage 1)))
                       (progn (goto-char (aref djot--edit-damage 1))
                              (skip-chars-forward "^ \t\n" beg)
                              (< (point) beg))))
              (cons (aref djot--edit-damage 1) (aref djot--edit-damage 2))
            (cons (point-min) (point-max))))))))

(defun djot--mode-cleanup ()
  "Release the local Djot cache when leaving the mode."
  ;; The local kill hook survives a change of major mode.
  (remove-hook 'kill-buffer-hook #'djot--mode-cleanup t)
  (remove-hook 'change-major-mode-hook #'djot--mode-cleanup t)
  (when djot-incremental-mode
    (djot-incremental-mode -1)))

;;;###autoload
(define-derived-mode djot-mode text-mode "Djot"
  "Major mode for editing Djot documents.
Font Lock and block queries share the incremental cache.
\\{djot-mode-map}"
  (setq-local font-lock-defaults '(djot--font-lock-keywords t))
  (setq-local font-lock-extend-region-functions
              (cons #'djot--font-lock-extend font-lock-extend-region-functions))
  (setq-local font-lock-extend-after-change-region-function
              #'djot--font-lock-after-change)
  (add-hook 'change-major-mode-hook #'djot--mode-cleanup nil t)
  (add-hook 'kill-buffer-hook #'djot--mode-cleanup nil t)
  (djot-incremental-mode 1))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.dj\\(?:ot\\)?\\'" . djot-mode))

(provide 'djot-mode)
;;; djot-mode.el ends here
