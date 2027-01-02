;;; djot-mode-tests.el --- Djot editing tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:

(require 'ert)
(require 'djot-mode)
(require 'djot-html)

(defsubst djot-mt--owner ()
  (and djot--edit-cache (djot--cache-owner djot--edit-cache)))
(defsubst djot-mt--ctx ()
  (and djot--edit-cache (djot--cache-context djot--edit-cache)))
(defsubst djot-mt--blocks ()
  (and djot--edit-cache (djot--cache-blocks djot--edit-cache)))
(defsubst djot-mt--index ()
  (and djot--edit-cache (djot--cache-index djot--edit-cache)))
(defsubst djot-mt--paths ()
  (and djot--edit-cache (djot--cache-paths djot--edit-cache)))
(defsubst djot-mt--dirty ()
  (and djot--edit-cache (djot--cache-dirty djot--edit-cache)))

(ert-deftest djot-mode-test-files ()
  "Select Djot for both extensions without matching longer suffixes."
  (dolist (name '("doc.dj" "doc.djot" "doc.djots" "doc.dj.txt"))
    (with-temp-buffer
      (setq buffer-file-name (expand-file-name name))
      (set-auto-mode)
      (if (member name '("doc.dj" "doc.djot"))
          (progn
            (should (eq major-mode 'djot-mode))
            (should (derived-mode-p 'text-mode))
            (should djot-incremental-mode)
            (should-not
             (cadr (assq 'djot-incremental-mode minor-mode-alist)))
            (should-not (djot-mt--owner)))
        (should-not (derived-mode-p 'djot-mode))))))

(ert-deftest djot-mode-test-commands ()
  "Keep block commands local and inherit ordinary text editing."
  (dolist (fn '(djot-mode djot-mark-block djot-narrow-to-block
                djot-follow-link))
    (should (commandp fn))
    (should (equal (func-arity fn) '(0 . 0))))
  (with-temp-buffer
    (text-mode)
    (let ((ret (key-binding (kbd "RET")))
          (tab (key-binding (kbd "TAB"))))
      (djot-mode)
      (should (eq ret (key-binding (kbd "RET"))))
      (should (eq tab (key-binding (kbd "TAB")))))
    (should (eq (key-binding (kbd "C-c C-SPC")) #'djot-mark-block))
    (should (eq (key-binding (kbd "C-c C-@")) #'djot-mark-block))
    (should (eq (key-binding (kbd "C-c @")) #'djot-mark-subtree))
    (should (eq (key-binding (kbd "C-x n b")) #'djot-narrow-to-block))
    (should (eq (key-binding (kbd "C-x n s")) #'djot-narrow-to-subtree))
    (should (eq (key-binding (kbd "C-x n w")) #'widen))
    (should (eq (key-binding (kbd "C-c C-n")) #'djot-next-visible-heading))
    (should (eq (key-binding (kbd "C-c C-p")) #'djot-previous-visible-heading))
    (should (eq (key-binding (kbd "C-c C-f"))
                #'djot-forward-heading-same-level))
    (should (eq (key-binding (kbd "C-c C-b"))
                #'djot-backward-heading-same-level))
    (should (eq (key-binding (kbd "C-c C-u")) #'djot-up-heading))
    (should (eq (key-binding (kbd "C-c C-j")) #'djot-goto))
    (should (eq (key-binding (kbd "C-c C-,"))
                #'djot-insert-structure-template))
    (should (eq (key-binding (kbd "C-<return>"))
                #'djot-insert-heading-respect-content))
    (should (eq (key-binding (kbd "C-c C-o")) #'djot-follow-link))
    (should (eq (key-binding (kbd "C-c C-v")) #'djot-render-buffer))
    (should (eq (key-binding (kbd "C-c C-e")) #'djot-export))))

(ert-deftest djot-mode-test-mark-and-narrow ()
  "Select the whole attributed list, even after an edit above it."
  (with-temp-buffer
    (let ((items "{.items}\n- first\n- 第二项\n"))
      (insert "intro\n\n" items "\nlast")
      (djot-mode)
      (goto-char (point-min))
      (should (eq (plist-get (djot-block-at-point) :type) 'paragraph))
      (insert "前言 ")
      (search-forward "第二")
      (setq buffer-read-only t)
      (djot-mark-block)
      (should mark-active)
      (should (equal (buffer-substring (point) (mark)) items))
      (search-forward "first")
      (let ((pos (point)))
        (djot-narrow-to-block)
        (should (= (point) pos)))
      (should (equal (buffer-string) items))
      (should (equal (djot-buffer-events) (djot-parse items)))
      (widen)
      (should (equal (djot-buffer-events) (djot-parse (buffer-string)))))))

(ert-deftest djot-mode-test-block-edges ()
  "Handle separators, the last line and empty buffers without guessing."
  (with-temp-buffer
    (djot-mode)
    (should-error (djot-mark-block) :type 'user-error)
    (insert "one\n\ntwo\n")
    (should-error (djot-narrow-to-block) :type 'user-error)
    (goto-char 5)
    (set-mark 2)
    (should-error (djot-mark-block) :type 'user-error)
    (should-error (djot-narrow-to-block) :type 'user-error)
    (should (equal (list (point) (mark)) '(5 2)))
    (should-not (buffer-narrowed-p))
    (goto-char (point-max))
    (delete-char -1)
    (should-not (djot-block-at-point))
    (djot-mark-block)
    (should (equal (buffer-substring (point) (mark)) "two"))))

(defun djot-mode-test--check-cleanup ()
  "Check that the mode released its cache and editing hooks."
  (should-not djot-incremental-mode)
  (should-not (memq #'djot--edit-before before-change-functions))
  (should-not (memq #'djot--edit-after after-change-functions))
  (should-not djot--edit-cache))

(ert-deftest djot-mode-test-switch ()
  "Build lazily, then leave the mode without affecting existing snapshots."
  (with-temp-buffer
    (insert "one")
    (djot-mode)
    (insert " two")
    (should-not (djot-mt--index))
    (djot-mark-block)
    (should (eq (djot-mt--owner) (current-buffer)))
    (djot--edit-take-damage)
    (should-not (djot-mt--paths))
    (djot-source-path-at-point)
    (should (djot-mt--paths))
    (let ((snapshot (djot-buffer-events)))
      (insert "new ")
      (text-mode)
      (djot-mode-test--check-cleanup)
      (should-not (memq #'djot--mode-cleanup change-major-mode-hook))
      (should-not (memq #'djot--mode-cleanup kill-buffer-hook))
      (should (equal snapshot (djot-parse "one two")))
      (djot-mode)
      (should-not (djot-mt--index))
      (should (equal (djot-buffer-events) (djot-parse "new one two"))))))

(ert-deftest djot-mode-test-kill ()
  "Inspect cleanup during buffer death, before locals disappear."
  ;; Unlike a regular buffer, `with-temp-buffer' inhibits kill hooks.
  (let ((buffer (generate-new-buffer " *djot-kill*")) checked)
    (unwind-protect
        (with-current-buffer buffer
          (insert "body")
          (djot-mode)
          (djot-mark-block)
          (should (djot-mt--blocks))
          (djot--edit-take-damage)
          (djot-source-path-at-point)
          (should (djot-mt--paths))
          (add-hook 'kill-buffer-hook
                    (lambda ()
                      (djot-mode-test--check-cleanup)
                      (setq checked t))
                    90 t))
      (kill-buffer buffer))
    (should checked)))

;;;; Font Lock

(defun djot-mode-test--faces ()
  "Return one face value per character, ignoring JIT scheduling properties."
  (let ((result (make-vector (buffer-size) nil)))
    (dotimes (i (length result))
      (aset result i (get-text-property (1+ i) 'face)))
    result))

(defun djot-mode-test--fresh-faces ()
  "Fontify the full unpropertized source in a separate buffer."
  (let ((text (buffer-substring-no-properties (point-min) (point-max))))
    (with-temp-buffer
      (insert text)
      (djot-mode)
      (font-lock-ensure)
      (djot-mode-test--faces))))

(defun djot-mode-test--face (text)
  "Find TEXT from the start and report the faces on its first character."
  (save-excursion
    (goto-char (point-min))
    (search-forward text)
    (let ((value (get-text-property (match-beginning 0) 'face)))
      (if (listp value) value (list value)))))

(ert-deftest djot-mode-test-font-lock-faces ()
  "Compose nested faces, keeping code literal and markers visible."
  (with-temp-buffer
    (insert "# Title *bold*\n\n"
            "Text _italic_ [a *label*](url) ![alt](img) [^n]\n"
            "{=mark=} {+added+} {-gone-} {^sup^} {~sub~} $`math`\n"
            "\\*escaped* `*literal*` {%comment%}\n\n"
            "~~~elisp\n# fake *hidden*\n~~~\n\n"
            "> - *中文*\n\n[^n]: _note_\n")
    (djot-mode)
    (set-buffer-modified-p nil)
    (let ((buffer-read-only t)
          (tick (buffer-chars-modified-tick))
          (html (djot-render-html (buffer-string))))
      (font-lock-ensure)
      (should (= tick (buffer-chars-modified-tick)))
      (should-not (buffer-modified-p))
      (should (equal (djot-render-html (djot-buffer-events)) html)))
    (dolist (case '(("Title" djot-heading-1) ("#" djot-markup)
                    ("bold" bold djot-heading-1) ("italic" italic)
                    ("label" bold djot-link) ("url" djot-link-target)
                    ("alt" djot-link) ("[^n]" djot-markup) ("n]" djot-link)
                    ("mark" highlight) ("added" success) ("gone" djot-deletion)
                    ("sup" font-lock-constant-face)
                    ("sub" font-lock-constant-face)
                    ("math" font-lock-constant-face) ("escaped")
                    ("literal" djot-code) ("comment" font-lock-comment-face)
                    ("~~~" djot-markup) ("fake" djot-code-block)
                    ("hidden" djot-code-block)
                    ("中文" bold djot-blockquote) ("note" italic)))
      (ert-info ((car case))
        (should (equal (djot-mode-test--face (car case)) (cdr case)))))))

(ert-deftest djot-mode-test-font-lock-link-delimiters ()
  "Keep link and image delimiters in `djot-markup' and target in target face."
  (cl-labels ((face-at (pos)
                (let ((v (get-text-property pos 'face)))
                  (if (listp v) v (list v))))
              (assert-spans (text specs)
                (with-temp-buffer
                  (insert text "\n")
                  (djot-mode)
                  (font-lock-ensure)
                  (let ((pos 1))
                    (dolist (spec specs)
                      (let* ((part (car spec))
                             (want (cdr spec))
                             (end (+ pos (length part))))
                        (should (equal (buffer-substring-no-properties pos end)
                                       part))
                        (dotimes (i (length part))
                          (ert-info ((format "%s @ %S[%d]" text part i))
                            (should (equal (face-at (+ pos i)) want))))
                        (setq pos end)))))))
    (assert-spans "[djot](https://example.com)"
                  '(("[" djot-markup) ("djot" djot-link) ("](" djot-markup)
                    ("https://example.com" djot-link-target)
                    (")" djot-markup)))
    (assert-spans "![alt](pic.png)"
                  '(("![" djot-markup) ("alt" djot-link) ("](" djot-markup)
                    ("pic.png" djot-link-target) (")" djot-markup)))
    (assert-spans "[djot][ref]"
                  '(("[" djot-markup) ("djot" djot-link) ("][" djot-markup)
                    ("ref" djot-link-target) ("]" djot-markup)))
    (assert-spans "[djot][]"
                  '(("[" djot-markup) ("djot" djot-link) ("][]" djot-markup)))
    (assert-spans "[djot]()"
                  '(("[" djot-markup) ("djot" djot-link) ("]()" djot-markup)))
    (assert-spans "<https://example.com>"
                  '(("<" djot-markup) ("https://example.com" djot-link)
                    (">" djot-markup)))
    (assert-spans "<https://example.com>{.cls}"
                  '(("<" djot-markup) ("https://example.com" djot-link)
                    (">{.cls}" djot-markup)))
    (assert-spans "[djot](Foo_(bar)){.cls title=\"a)b\"}"
                  '(("[" djot-markup) ("djot" djot-link) ("](" djot-markup)
                    ("Foo_(bar)" djot-link-target)
                    ("){.cls title=\"a)b\"}" djot-markup)))
    (assert-spans "[djot][a\\]b]{.cls title=\"c]d\"}"
                  '(("[" djot-markup) ("djot" djot-link) ("][" djot-markup)
                    ("a\\]b" djot-link-target)
                    ("]{.cls title=\"c]d\"}" djot-markup)))
    (assert-spans "[djot](){.cls}"
                  '(("[" djot-markup) ("djot" djot-link)
                    ("](){.cls}" djot-markup))))
  ;; Narrowing across a link closing suffix stays in bounds and accurate.
  (with-temp-buffer
    (insert "[djot](https://example.com)\n")
    (djot-mode)
    (save-restriction
      (narrow-to-region 1 15)
      (font-lock-ensure)
      (should (eq (get-text-property 1 'face) 'djot-markup))
      (should (eq (get-text-property 6 'face) 'djot-markup))
      (should (eq (get-text-property 7 'face) 'djot-markup))
      (should (eq (get-text-property 8 'face) 'djot-link-target))
      (should (eq (get-text-property 14 'face) 'djot-link-target)))
    (save-restriction
      (narrow-to-region 15 28)
      (font-lock-ensure)
      (should (eq (get-text-property 26 'face) 'djot-link-target))
      (should (eq (get-text-property 27 'face) 'djot-markup)))))

(ert-deftest djot-mode-test-font-lock-block-comments ()
  "Highlight standalone, container, and attached block comments cleanly."
  (with-temp-buffer
    (insert "{% single %}\n\n"
            "{% line 1\n  line 2 %}\n\n"
            "{.orphan}\n\n"
            "{% attached %}\n{.real}\nPara\n\n"
            "> {% q1\n>   q2 %}\n\n"
            "::: note\n{% d1\n  d2 %}\n:::\n\n"
            "[^1]: {% fn %}\n\n"
            "{% eof %}")
    (djot-mode)
    (font-lock-ensure)
    (dolist (case '(("single" font-lock-comment-face)
                    ("line 1" font-lock-comment-face)
                    ("line 2" font-lock-comment-face)
                    (".orphan" djot-markup)
                    ("attached" font-lock-comment-face)
                    (".real" djot-markup)
                    ("q1" font-lock-comment-face djot-blockquote)
                    ("q2" font-lock-comment-face djot-blockquote)
                    ("d1" font-lock-comment-face)
                    ("d2" font-lock-comment-face)
                    ("fn" font-lock-comment-face)
                    ("eof" font-lock-comment-face)))
      (ert-info ((car case))
        (should (equal (djot-mode-test--face (car case)) (cdr case))))))
  ;; M-; comments across blank lines render empty and highlight as comments.
  (with-temp-buffer
    (insert "line 1\n\nline 2\n")
    (djot-mode)
    (comment-region (point-min) (point-max))
    (font-lock-ensure)
    (should (equal (djot-render-html (buffer-string)) ""))
    (should (equal (djot-mode-test--face "line 1") '(font-lock-comment-face)))
    (should (equal (djot-mode-test--face "line 2") '(font-lock-comment-face))))
  ;; Toggling continuation indent updates highlighting between prose & comment.
  (with-temp-buffer
    (insert "{% line 1\nline 2 %}\n\nAfter\n")
    (djot-mode)
    (font-lock-ensure)
    (should-not (memq 'font-lock-comment-face (djot-mode-test--face "line 1")))
    (goto-char 11)
    (insert "  ")
    (font-lock-ensure)
    (should (equal (djot-mode-test--face "line 1") '(font-lock-comment-face)))
    (should (equal (djot-mode-test--face "line 2") '(font-lock-comment-face))))
  ;; Leading block comment before a table does not break table commands.
  (with-temp-buffer
    (insert "{% tbl note %}\n| a | bb |\n|---|---|\n| 1 | 2 |\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "| 1 |")
    (djot-table-align)
    (should (string-search "| a | bb |" (buffer-string)))
    (should (string-search "| 1 | 2  |" (buffer-string))))
  ;; Lint keeps omitted tight-list attributes across comments and ignores
  ;; orphan attributes from closed nested blocks.
  (with-temp-buffer
    (insert "- {.cls}\n  {% note %}\n  item\n")
    (djot-mode)
    (let ((probs (djot--lint-collect)))
      (should (= (length probs) 1))
      (should (equal (buffer-substring-no-properties
                      (nth 0 (car probs)) (nth 1 (car probs)))
                     "{.cls}"))))
  (with-temp-buffer
    (insert "- {% note %}\n  item\n")
    (djot-mode)
    (should-not (djot--lint-collect)))
  (with-temp-buffer
    (insert "- - ```\n    c\n    ```\n    {.orphan}\n  {.real}\n  para\n")
    (djot-mode)
    (let ((probs (djot--lint-collect)))
      (should (= (length probs) 1))
      (should (equal (buffer-substring-no-properties
                      (nth 0 (car probs)) (nth 1 (car probs)))
                     "{.real}"))))
  ;; Moving a subtree ending in an orphan comment or attribute keeps a blank
  ;; separator so it never attaches to the following heading.
  (with-temp-buffer
    (insert "# A\n\n---\n# B\n\n{.orphan}\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "# B")
    (beginning-of-line)
    (djot-move-subtree-up)
    (should (equal (buffer-string) "# B\n\n{.orphan}\n\n# A\n\n---\n"))
    (should-not (string-search "orphan" (djot-render-html (buffer-string))))))

(ert-deftest djot-mode-test-preview-and-first-paint ()
  "Share the initial parse in either order and leave other blocks cold."
  (dolist (preview-first '(nil t))
    (with-temp-buffer
      (insert "text *bold*\n\nother _word_\n\n# Last\n")
      (djot-mode)
      (if preview-first
          (progn (djot-buffer-events) (should-not (djot-mt--paths)))
        (font-lock-ensure 1 2))
      (let ((ctx (djot-mt--ctx)) (blocks (djot-mt--blocks)))
        (when preview-first (font-lock-ensure 1 2))
        (should (equal (djot-render-html (djot-buffer-events))
                       (djot-render-html
                        (buffer-substring-no-properties 1 (point-max)))))
        (should (eq ctx (djot-mt--ctx)))
        (should (eq blocks (djot-mt--blocks)))
        (should (equal (djot-mode-test--face "bold") '(bold)))
        (should (= 1 (hash-table-count (djot-mt--paths))))
        (should (gethash (aref blocks 0) (djot-mt--paths)))
        (should-not (djot-mode-test--face "word"))))))

(ert-deftest djot-mode-test-font-lock-chunks ()
  "Paint from the middle of a block and in reverse order, with no stale faces."
  (with-temp-buffer
    (insert "# Title\n\n> - [a *中\r\n>   文🙂*](url)\n\n"
            "~~~\n# fake\n~~~\n\nlast _line_")
    (djot-mode)
    (let ((expected (djot-mode-test--fresh-faces)))
      (goto-char 1)
      (search-forward "文")
      (font-lock-ensure (1- (point)) (point))
      (should (equal (djot-mode-test--face "文")
                     '(bold djot-link djot-blockquote)))
      (should-not (djot-mode-test--face "Title"))
      (should-not (djot-mode-test--face "fake"))
      (should (= 1 (hash-table-count (djot-mt--paths))))
      (let ((end (point-max)))
        (while (> end 1)
          (font-lock-ensure (max 1 (- end 4)) end)
          (setq end (- end 4))))
      (should (equal expected (djot-mode-test--faces)))
      (font-lock-ensure)
      (should (equal expected (djot-mode-test--faces))))))

(defun djot-mode-test--repaint (jit)
  "Verify partial refresh against a fresh buffer, with JIT on or off."
  (with-temp-buffer
    (insert "before\n\np *one\ncontinued*\n\n~~~\n# fake\n"
            "~~~\n\n# Later\n\n*last*")
    (djot-mode)
    ;; Batch Emacs normally disables Font Lock in temporary buffers.
    (when jit
      (setq-local font-lock-mode t)
      (font-lock-mode-internal t))
    (unwind-protect
        (progn
          (font-lock-ensure)
          (goto-char 1)
          (search-forward "continued*")
          (delete-char -1)
          (djot-buffer-events)
          (font-lock-ensure (1- (point)) (point))
          (should-not (djot-mode-test--face "one"))
          (should (equal (djot-mode-test--faces)
                         (djot-mode-test--fresh-faces)))
          (insert "*")
          (font-lock-ensure (1- (point)) (point))
          (should (equal (djot-mode-test--face "one") '(bold)))
          (search-forward "fake\n~~~")
          (delete-char -1)
          (djot-source-path-at-point)
          (font-lock-ensure (1- (point)) (point))
          (should (equal (djot-mode-test--face "Later") '(djot-code)))
          (should (equal (djot-mode-test--faces)
                         (djot-mode-test--fresh-faces)))
          (insert "~")
          (font-lock-ensure (1- (point)) (point))
          (should (equal (djot-mode-test--face "Later") '(djot-heading-1)))
          (should (equal (djot-mode-test--face "last") '(bold)))
          (should (equal (djot-mode-test--faces)
                         (djot-mode-test--fresh-faces))))
      (when jit (font-lock-mode -1)))))

(ert-deftest djot-mode-test-font-lock-edits ()
  "Refresh both sides of multiline markup and remote fence changes."
  (djot-mode-test--repaint nil)
  (djot-mode-test--repaint t))

(ert-deftest djot-mode-test-font-lock-distant-first ()
  "Revisit already displayed text before the line that changed its syntax."
  (dolist (source '("ordinary" "~~~\n~~\n~~~"))
    (with-temp-buffer
      (insert "intro\n\n" source "\n\n# After\n")
      (djot-mode)
      (setq-local font-lock-mode t)
      (font-lock-mode-internal t)
      (unwind-protect
          (progn
            (font-lock-ensure)
            (goto-char 8)
            (if (looking-at "~")
                (progn (forward-line 1) (insert "~"))
              (insert "~~~\n"))
            (should (djot-mt--dirty))
            (font-lock-ensure (- (point-max) 3) (point-max))
            (should (equal (djot-mode-test--face "After") '(djot-code)))
            (should (equal (djot-mode-test--faces)
                           (djot-mode-test--fresh-faces))))
        (font-lock-mode -1)))))

(ert-deftest djot-mode-test-font-lock-no-cache ()
  "Honor disabled caching and preserve the user's restriction."
  (with-temp-buffer
    (insert "~~~\n# fake\n~~~\n\np *real*")
    (djot-mode)
    (djot-incremental-mode -1)
    (save-restriction
      (narrow-to-region 5 11)
      (font-lock-ensure)
      (should (buffer-narrowed-p))
      (should (equal (djot-mode-test--face "fake") '(djot-code))))
    (font-lock-ensure)
    (should-not (djot-mt--owner))
    (should-not (djot-mt--paths))
    (should (equal (djot-mode-test--face "real") '(bold)))
    (font-lock-unfontify-region 1 (point-max))
    (should-not (text-property-not-all 1 (point-max) 'face nil))))

(ert-deftest djot-mode-test-font-lock-lifecycle ()
  "Keep unrelated JIT text valid and leave no faces after a mode switch."
  (let ((buffer (generate-new-buffer "Djot fontification test")))
    (unwind-protect
        (with-current-buffer buffer
          (insert "first\n\np *word*\n\n# tail\n")
          (djot-mode)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (font-lock-ensure)
          (should (eq font-lock-ensure-function #'jit-lock-fontify-now))
          (goto-char 12)
          (insert "文")
          (should-not (get-text-property (point) 'fontified))
          (should (get-text-property (point-min) 'fontified))
          (should (get-text-property (1- (point-max)) 'fontified))
          (font-lock-ensure)
          (should (equal (djot-mode-test--face "文") '(bold)))
          (text-mode)
          (should-not (text-property-not-all 1 (point-max) 'face nil))
          (should-not (memq #'djot--font-lock-extend
                            font-lock-extend-region-functions))
          (djot-mode-test--check-cleanup))
      (kill-buffer buffer))))

(ert-deftest djot-mode-test-definition-jit ()
  "Keep sibling items warm and widen on structural edits."
  (with-temp-buffer
    (insert "intro\n\n: one\n\n  *first*\n\n: two\n\n  text *second*\n\n"
            ": three\n\n  *third*\n\n# After\n")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (font-lock-ensure)
          (let ((ctx (djot-mt--ctx)))
            (goto-char 1)
            (search-forward "second*")
            (delete-char -1)
            (should-not (get-text-property (1- (point)) 'fontified))
            (save-excursion
              (search-backward "first")
              (should (get-text-property (point) 'fontified))
              (search-forward "third")
              (should (get-text-property (point) 'fontified)))
            (font-lock-ensure (1- (point)) (point))
            (should-not (djot-mode-test--face "second"))
            (should (eq ctx (djot-mt--ctx)))
            (should (equal (djot-mode-test--faces)
                           (djot-mode-test--fresh-faces)))
            (beginning-of-line)
            (insert "~~~\n")
            (font-lock-ensure (- (point-max) 3) (point-max))
            (should-not (eq ctx (djot-mt--ctx)))
            (should (equal (djot-mode-test--face "After") '(djot-code)))
            (should (equal (djot-mode-test--faces)
                           (djot-mode-test--fresh-faces)))))
      (font-lock-mode -1))))

(ert-deftest djot-mode-test-definition-paragraph-jit ()
  "Repaint a multiline paragraph without visiting its sibling paragraphs."
  (with-temp-buffer
    (insert ": topic\n\n  lead *first*\n\n"
            "  check *multi\n  another line* end\n\n"
            "  final _third_\n\n# After\n")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (font-lock-ensure)
          (goto-char 1)
          (search-forward "line*")
          (dolist (add '(nil t))
            (if add (insert "*") (delete-char -1))
            (save-excursion
              (search-backward "multi")
              (should-not (get-text-property (point) 'fontified))
              (search-backward "first")
              (should (get-text-property (point) 'fontified))
              (search-forward "third")
              (should (get-text-property (point) 'fontified)))
            ;; A preview can consume the dirty queue before redisplay.
            (when add (djot-buffer-events))
            (font-lock-ensure (- (point-max) 3) (point-max))
            (font-lock-ensure (1- (point)) (point))
            (should (equal (djot-mode-test--face "multi") (and add '(bold))))
            (should (equal (djot-mode-test--faces)
                           (djot-mode-test--fresh-faces))))
          ;; Coalesce edits in reverse order, then visit the far end first.
          (search-forward "third_")
          (delete-char -1)
          (search-backward "first*")
          (delete-region (+ (point) 5) (+ (point) 6))
          (font-lock-ensure (- (point-max) 3) (point-max))
          (should (equal (djot-mode-test--faces)
                         (djot-mode-test--fresh-faces))))
      (font-lock-mode -1))))

(defun djot-mode-test-font-lock-replay ()
  "Compare partial and fresh face values after each insertion and deletion."
  (let ((gc-cons-threshold (* 64 1024 1024)) (edits 0))
    (dolist (jit '(nil t))
      (dolist (text '("a *b* _c_ [x](u)" "a *line\nnext*" "`a _y_` and _b_"
                      "> - *abc*\n>   d\n> - e" "one\n\ntwo"
                      "a b\n\n# Head\n\nbody"
                      "~~~\nx\n~~~\n\n*after*" "::: note\n*abc*\n:::"
                      "|a|b|\n|-|-|\n|x|y|\n\n^ cap" "note[^n]\n\n[^n]: *body*"
                      ": one\n\n  text *abc*\n\n: two\n\n  next"
                      "end\r\n\r\np *x*"))
        (with-temp-buffer
          (insert "start\n\n" text "\n\n# tail")
          (djot-mode)
          (when jit
            (setq-local font-lock-mode t)
            (font-lock-mode-internal t))
          (unwind-protect
              (progn
                (font-lock-ensure)
                (dotimes (i (1+ (length text)))
                  (goto-char (+ 8 i))
                  (dolist (piece '("z" "*" "`" "\n" "\n\n" "~~~\n"))
                    (dotimes (step 2)
                      (if (zerop step) (insert piece)
                        (delete-char (- (length piece))))
                      (font-lock-ensure (1- (point)) (1+ (point)))
                      (unless (equal (djot-mode-test--faces)
                                     (djot-mode-test--fresh-faces))
                        (error "Face mismatch JIT %S at %d in %S, %S step %d"
                               jit i text piece step))
                      (setq edits (1+ edits))))))
            (when jit (font-lock-mode -1))))))
    (message "Checked %d Font Lock edits against full fontification" edits)))

(ert-deftest djot-mode-test-provisional-damage ()
  "JIT notification neither refreshes the cache nor consumes the interval."
  (with-temp-buffer
    (insert "intro\n\ntext *word*\n\nother text\n")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (font-lock-ensure)
          (goto-char 1)
          (search-forward "word")
          (let ((fail (lambda (&rest _) (error "Eager refresh"))))
            (unwind-protect
                (progn
                  (advice-add 'djot--edit-refresh :before fail)
                  (insert "X")
                  (let* ((end (point)) (beg (1- end))
                         (bounds (cons (line-beginning-position)
                                       (1+ (line-end-position)))))
                    (should (equal bounds (djot--edit-provisional-damage
                                           beg end)))
                    (save-restriction
                      (narrow-to-region beg end)
                      (should (equal bounds
                                     (djot--font-lock-after-change beg end 0)))
                      (should (buffer-narrowed-p)))
                    (should (= end (point)))))
              (advice-remove 'djot--edit-refresh fail)))
          (djot-buffer-events)
          (should-not (djot--edit-provisional-damage (1- (point)) (point)))
          (should (equal (djot--edit-take-damage)
                         (cons (line-beginning-position)
                               (1+ (line-end-position)))))
          (should-not (djot--edit-take-damage)))
      (font-lock-mode -1)))
  ;; Multiline paragraph edits on line 2+ past the first word stay local,
  ;; while line-start or fence/div-opener lines remain conservative.
  (with-temp-buffer
    (insert "intro\n\nfirst line\nsecond *word*\n\n``` a ```\n\nother\n")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (font-lock-ensure)
          (goto-char 1)
          (search-forward "first line\n")
          (let ((p-beg (match-beginning 0)))
            (search-forward "word")
            (insert "X")
            (let* ((end (point)) (beg (1- end))
                   (p-end (1+ (line-end-position))))
              (should (equal (cons p-beg p-end)
                             (djot--edit-provisional-damage beg end)))))
          (font-lock-ensure)
          ;; Deleting the closing backticks on a ``` line must not stay local.
          (goto-char 1)
          (search-forward "``` a ```")
          (delete-char -3)
          (should-not (djot--edit-provisional-damage (point) (point))))
      (font-lock-mode -1))))

(ert-deftest djot-mode-test-imenu-tree ()
  "Keep source order, skipped levels and a jump to every parent."
  (with-temp-buffer
    (insert "### Root\n\n##### Child\n\n#### Peer\n\n#### Peer\n\n# End\n\n#")
    (djot-mode)
    (should (eq imenu-create-index-function #'djot--imenu-index))
    (should imenu-auto-rescan)
    (let ((imenu-use-markers nil))
      (should (equal (funcall imenu-create-index-function)
                     '(("Root" (".." . 1) ("Child" . 11)
                        ("Peer" . 24) ("Peer (2)" . 35))
                       ("End" . 46) ("(untitled)" . 53)))))
    (let* ((imenu-use-markers t)
           (menu (funcall imenu-create-index-function))
           (end-loc (cdr (assoc "End" menu))))
      (should (markerp end-loc))
      (should (= end-loc 46))
      (should (marker-insertion-type end-loc)))
    (should-not (djot-mt--paths))))

(ert-deftest djot-mode-test-imenu-sections ()
  "Skip nested headings and fake headings without locating inline syntax."
  (with-temp-buffer
    (insert "> # quoted\n\n::: box\n## inner\n:::\n\n- # item\n\n"
            "[^n]: # note\n\n~~~\n# fake\n~~~\n\nparagraph *body*\n")
    (djot-mode)
    (should-not (djot--imenu-index))
    (insert "\n{key=\"first\n # fake\n last\"}\n{.c}\n  ")
    (let ((pos (point)))
      (insert "## *中文*\r\n## next\r\n  last\r\n")
      (let ((end (point)))
        (string-match "a" "abc")
        (let ((imenu-use-markers nil))
          (should (equal (djot--imenu-index)
                         (list (cons "*中文* next last" pos)))))
        (let ((menu (djot--imenu-index)))
          (should (equal (caar menu) "*中文* next last"))
          (should (= (cdar menu) pos)))
        (should (equal (match-string 0 "abc") "a"))
        (should (= end (point)))
        (should-not (djot-mt--paths))))))

(ert-deftest djot-mode-test-imenu-names ()
  "Keep duplicate titles distinct within each submenu, even if truncated."
  (with-temp-buffer
    (insert "# Same\n\n## ..\n\n## abcdefg1\n\n## abcdefg2\n\n"
            "# Same (2)\n\n# Same\n\n## ..\n")
    (djot-mode)
    (let* ((imenu-max-item-length 8)
           (menu (djot--imenu-index)))
      (should (equal (mapcar #'car menu) '("Same" "Same (2)" "Same (3)")))
      (should (equal (mapcar #'car (cdar menu))
                     '(".." ".. (2)" "abcdefg1" "abcdefg2")))
      (should (equal (mapcar #'car (cdr (nth 2 menu))) '(".." ".. (2)"))))
    (let ((imenu-max-item-length 7))
      (should (equal (mapcar #'car (cdar (djot--imenu-index)))
                     '(".." ".. (2)" "abcdefg" "abc (2)"))))))

(ert-deftest djot-mode-test-imenu-refresh ()
  "Keep Imenu alive across edits via markers, auto-rescan and safe cleanup."
  (with-temp-buffer
    (insert "intro text\n\n{#s}\n# Start\n\n# Start")
    (djot-mode)
    ;; Under imenu-auto-rescan=nil, typing keeps imenu--index-alist populated
    ;; (no breadcrumb flicker) while markers track heading offsets live.
    (let ((imenu-auto-rescan nil))
      (imenu "Start (2)")
      (should (looking-at "# Start\\'"))
      (should imenu--index-alist)
      (let ((blocks (djot-mt--blocks))
            (alist imenu--index-alist))
        (goto-char 4)
        (insert "中文")
        (should (eq imenu--index-alist alist))
        (imenu "Start")
        (should (eq blocks (djot-mt--blocks)))
        (should (looking-at "# Start\n"))
        (should-not (djot-mt--paths))))
    ;; With djot-mode's default imenu-auto-rescan=t, renamed headings appear.
    (forward-char 2)
    (insert "New ")
    (imenu "Start")
    (should (looking-at "# Start\\'"))
    (imenu "New Start")
    (should (looking-at "# New Start\n"))
    ;; Killing a cloned indirect buffer preserves base Imenu markers, and
    ;; leaving djot-mode in the base buffer detaches them cleanly.
    (let* ((base (current-buffer))
           (marker (cdar imenu--index-alist))
           (ind (make-indirect-buffer base "*djot-imenu-ind*" t)))
      (should (markerp marker))
      (unwind-protect
          (kill-buffer ind)
        (when (buffer-live-p ind) (kill-buffer ind)))
      (should (eq (marker-buffer marker) base))
      (goto-char 1)
      (insert "~~~\n")
      (should-not (djot--imenu-index))
      (fundamental-mode)
      (should-not (marker-buffer marker))
      (should-not imenu--index-alist))))

(ert-deftest djot-mode-test-imenu-accessible ()
  "A direct restricted scan leaves the whole-buffer index undisturbed."
  (with-temp-buffer
    (insert "~~~\n# Hidden\n~~~\n\n# Visible")
    (djot-mode)
    (let ((snapshot (djot-buffer-events))
          (imenu-use-markers nil))
      (save-restriction
        (narrow-to-region 5 14)
        (should (equal (djot--imenu-index) '(("Hidden" . 5)))))
      (should (eq snapshot (djot-buffer-events))))
    (djot-incremental-mode -1)
    (let ((imenu-use-markers nil))
      (should (equal (djot--imenu-index) '(("Visible" . 19)))))
    (should-not (djot-mt--owner))))

;;;; Outline navigation and folding

(require 'outline)

(ert-deftest djot-mode-test-outline-search ()
  "Respect the full heading prefix, bounds and failed-search motion."
  (with-temp-buffer
    (insert "intro\n\n  ## A\n\n# B")
    (djot-mode)
    (should-not djot--outline-index)
    (should-not (djot-mt--owner))
    (goto-char 1)
    (should-not (funcall outline-search-function 11))
    (should (= (point) 1))
    (should (funcall outline-search-function (copy-marker 12)))
    (should (= (point) 12))
    (should (equal (match-string 0) "  ##"))
    (should (= (match-beginning 0) 8))
    (should-not (funcall outline-search-function 9 nil t))
    (should (= (point) 12))
    (should (funcall outline-search-function 8 nil t))
    (should (= (point) 8))
    (should (funcall outline-search-function nil nil nil t))
    (should (= (point) 8))
    (should (= (funcall outline-level) 2))
    (forward-char 1)
    (should-not (funcall outline-search-function nil nil nil t))
    (should-not (funcall outline-search-function 15 t))
    (should (= (point) 15))
    (should-not (funcall outline-search-function 13 t t))
    (should (= (point) 13))
    (should-not (djot-mt--paths))))

(ert-deftest djot-mode-test-outline-sections ()
  "Use section levels, not every hash line or every source heading."
  (with-temp-buffer
    (insert "{key=\"first\n # fake\n last\"}\n  # Top\n# continued\n\n"
            "~~~\n# code\n~~~\n\n``` =html\n# raw\n```\n\n"
            "::: box\n# inner\n:::\n\n> # quoted\n\n- # item\n\n"
            "[^n]: # note\n\n### Child\n\nbody\n\n# End")
    (djot-mode)
    (outline-minor-mode 1)
    (let (seen)
      (outline-map-region
       (lambda () (push (list (match-string 0) (funcall outline-level)) seen))
       (point-min) (point-max))
      (should (equal (nreverse seen) '(("  #" 1) ("###" 3) ("#" 1)))))
    (goto-char 1)
    (outline-next-heading)
    (should (looking-at "  # Top"))
    (outline-next-heading)
    (should (looking-at "### Child"))
    (outline-up-heading 1)
    (should (looking-at "  # Top"))
    (outline-forward-same-level 1)
    (should (looking-at "# End"))
    (outline-previous-heading)
    (should (looking-at "### Child"))
    (should-not (djot-mt--paths))))

(ert-deftest djot-mode-test-outline-fold ()
  "A subtree ends at its peer.  Body folding leaves real headings visible."
  (with-temp-buffer
    (insert "# Top\n\n~~~\n# fake\n~~~\n\n### Child\n\nbody\n\n# Next\n\nlast")
    (djot-mode)
    (outline-minor-mode 1)
    (goto-char 1)
    (let ((fake (search-forward "fake"))
          (child (search-forward "Child"))
          (body (search-forward "body"))
          (peer (search-forward "Next"))
          (last (1- (point-max)))
          (tick (buffer-chars-modified-tick)))
      (goto-char 1)
      (outline-hide-subtree)
      (should (invisible-p (1- fake)))
      (should (invisible-p (1- child)))
      (should (invisible-p (1- body)))
      (should-not (invisible-p (1- peer)))
      (should-not (invisible-p last))
      (outline-show-subtree)
      (should-not (invisible-p (1- child)))
      (should-not (invisible-p (1- body)))
      (outline-hide-body)
      (should (invisible-p (1- fake)))
      (should-not (invisible-p (1- child)))
      (should (invisible-p (1- body)))
      (should (invisible-p last))
      (outline-show-all)
      (should-not (invisible-p last))
      (outline-hide-subtree)
      (text-mode)
      (should-not (invisible-p (1- body)))
      (should-not djot--outline-index)
      (should (= tick (buffer-chars-modified-tick))))))

(ert-deftest djot-mode-test-outline-refresh ()
  "Recheck shifted headings and fence edits, even without the parser cache."
  (dolist (cached '(t nil))
    (with-temp-buffer
      (insert "intro text\n\n# Heading\n\nbody")
      (djot-mode)
      (unless cached (djot-incremental-mode -1))
      (outline-minor-mode 1)
      (outline-previous-heading)
      (should (looking-at "# Heading"))
      (let ((index djot--outline-index))
        (should (outline-on-heading-p))
        (should (eq index djot--outline-index))
        (goto-char 4)
        (insert "中文")
        (outline-next-heading)
        (should (looking-at "# Heading"))
        (should-not (eq index djot--outline-index)))
      (insert "~~~\n")
      (save-restriction
        (narrow-to-region (point) (line-end-position))
        (should-not (outline-on-heading-p))
        (outline-next-heading)
        (should (eobp))
        (should (buffer-narrowed-p)))
      (should-not (outline-on-heading-p))
      (goto-char 1)
      (search-forward "~~~\n")
      (delete-char -4)
      (should (outline-on-heading-p))
      (should-not (djot-mt--paths))
      (unless cached (should-not (djot-mt--owner))))))

;;;; Link navigation

(require 'xref)

(ert-deftest djot-mode-test-link-definition ()
  "Follow the parser's effective definition, including forward references."
  (dolist (case
           '(("[see *more*][ref]\n\n[ref]: old\n\n> [ref]: new"
              "more" "[ref]: new")
             ("![a *word*][]\n\n[a word]: photo.png" "word" "[a word]:")
             ("> [*two*\n> lines][]\n\n[two lines]: /ok" "lines" "[two lines]:")
             ("[a][key]{.c}\n\n[key]: #id\n\n{#id}\n# Name"
              ".c" "[key]:")
             ("[call][A]\n\n# A\n\n[A]: /explicit" "call" "[A]:")
             ("[A][]\n\n# A\n\n# A" "[A]" "# A")
             ("[go](#A-1)\n\n# A\n\n# A\n\nlast" "go" "# A\n\nlast")
             ("[go](#x)\n\n{#x}\n   ## 中文" "go" "## 中文")
             ("[go](#%E4%B8%AD)\n\n# 中" "go" "# 中")
             ("[go](#Title)\n\n> # Title" "go" "# Title")
             ("[^a]\n\n[^a]: old\n\n[^a]: new" "^a" "[^a]: new")
             ("[^b]\n\n[^a]: [^b]: nested" "^b" "[^b]: nested")
             ("[^b]\n\n[^a]: text\n\n  [^b]: nested" "^b" "[^b]: nested")
             ("[^b]\n\n[^b]: main\n\n[^a]: [^b]: nested" "^b" "[^b]: main")
             ("[^b]\n\n> [^b]: quoted" "^b" "[^b]: quoted")
             ("[^a]: [go][r]\n\n[r]: url" "go" "[r]:")))
    (pcase-let ((`(,source ,needle ,destination) case))
      (ert-info ((format "Source %S" source))
        (with-temp-buffer
          (insert source)
          (djot-mode)
          (goto-char 1)
          (search-forward needle)
          (backward-char)
          (let ((pos (point)) (target (djot--link-at-point)))
            (should (= (point) pos))
            (goto-char 1)
            (search-forward destination)
            (should (equal target (match-beginning 0)))))))))

(ert-deftest djot-mode-test-link-inline ()
  "Pass decoded inline links to the configured browser without opening it."
  (dolist (case '(("[*go*](https://a.org/a\\(b\\)){.c}" "go"
                   "https://a.org/a(b)")
                  ("<foo@example.org>" "foo" "mailto:foo@example.org")
                  ("[![x](https://a.org/i)](https://a.org/p)" "x"
                   "https://a.org/i")
                  ("[![x](https://a.org/i)](https://a.org/p)" "/p"
                   "https://a.org/p")))
    (with-temp-buffer
      (insert (car case))
      (djot-mode)
      (goto-char 1)
      (search-forward (cadr case))
      (let* ((pos (point)) seen
             (capture (lambda (url &rest _) (setq seen url))))
        (unwind-protect
            (progn
              (advice-add 'browse-url :override capture)
              (djot-follow-link))
          (advice-remove 'browse-url capture))
        (should (equal seen (nth 2 case)))
        (should (= pos (point)))))))

(ert-deftest djot-mode-test-link-return ()
  "Return twice, following edits, without polluting the user's history."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "[go](#Next)\n\n# Next\n\nnote[^n]\n\n[^n]: body")
      (djot-mode)
      (let* ((history (cons nil nil))
             (xref-history-storage (lambda () history)))
        (goto-char 2)
        (djot-follow-link)
        (should (looking-at "# Next"))
        (search-forward "[^n")
        (djot-follow-link)
        (should (looking-at "\\[\\^n\\]: body"))
        (save-excursion (goto-char 1) (insert "intro\n\n"))
        (xref-go-back)
        (should (looking-at "]\n\n"))
        (xref-go-back)
        (should (looking-at "go]"))
        (should-not (car history))))))

(ert-deftest djot-mode-test-link-invalid ()
  "Failure leaves point, the restriction and xref history alone."
  (dolist (text '("[x][missing]" "[x](#missing)" "[^missing]" "[x]()"
                  "~~~\n[x](url)\n~~~" "`[x](url)`" "[x](javascript:bad)"
                  "[x](no-such-djot-test-file.dj)" "[x](unfinished"
                  "[*a*][]\n\n# *b*" "[x](#Hidden)\n\n[^n]: # Hidden"))
    (with-temp-buffer
      (insert text)
      (djot-mode)
      (goto-char 1)
      (search-forward "[")
      (let* ((history (cons nil nil)) (pos (point))
             (xref-history-storage (lambda () history)))
        (should-error (djot-follow-link) :type 'user-error)
        (should (= pos (point)))
        (should-not (car history))))))

(ert-deftest djot-mode-test-link-updated ()
  "Use current coordinates, even with a narrowed or folded source."
  (with-temp-buffer
    (insert "# Top\n\n[go](#Top)")
    (should (equal 1 (djot--link-at-point)))
    (should (eobp)))
  (with-temp-buffer
    (insert "# Top\n\n[see][r]\n\n[r]: old\n")
    (djot-mode)
    (outline-minor-mode 1)
    (let* ((history (cons nil nil))
           (xref-history-storage (lambda () history))
           (events (djot-buffer-events)))
      (goto-char 9)
      (should (= 18 (djot--link-at-point)))
      (should (eq events (djot-buffer-events)))
      (save-excursion (goto-char (point-max)) (insert "\n[r]: new"))
      (narrow-to-region 8 16)
      (djot-follow-link)
      (should (looking-at "\\[r\\]: new"))
      (goto-char 1)
      (outline-hide-subtree)
      (goto-char 10)
      (djot-follow-link)
      (should-not (invisible-p (point)))
      (should (looking-at "\\[r\\]: new")))))

(ert-deftest djot-mode-test-link-file ()
  "Follow a relative file link to a heading and return to the source."
  (let* ((dir (make-temp-file "djot-follow-" t))
         (file (expand-file-name "my page.dj" dir))
         (history (cons nil nil))
         (xref-history-storage (lambda () history)))
    (unwind-protect
        (save-window-excursion
          (with-temp-file file (insert "# First\n\n# Second"))
          (with-temp-buffer
            (switch-to-buffer (current-buffer))
            (setq default-directory (file-name-as-directory dir))
            (insert "[go](my%20page.dj#Second) [bad](my%20page.dj#absent)")
            (djot-mode)
            (goto-char 2)
            (let ((origin (current-buffer)))
              (djot-follow-link)
              (should (file-equal-p buffer-file-name file))
              (should (looking-at "# Second"))
              (xref-go-back)
              (should (eq (current-buffer) origin))
              (should (= (point) 2))
              (search-forward "bad")
              (let ((pos (point)))
                (should-error (djot-follow-link) :type 'user-error)
                (should (eq (current-buffer) origin))
                (should (= (point) pos))
                (should-not (car history))))))
      (when-let* ((dest (find-buffer-visiting file))) (kill-buffer dest))
      (delete-directory dir t))))

(ert-deftest djot-mode-test-link-fast-path ()
  "Resolve local inline links without reparsing the entire buffer."
  (with-temp-buffer
    (insert
     (concat "# Top\n\n"
             "Plain text and [go](https://a.org/u) and <a@b.org>.\n\n"
             "[![x][ref]](https://a.org/p)\n\n"
             "[![y][missing]](https://a.org/q)\n\n"
             "~~~\n[fake](https://a.org/f)\n~~~\n\n"
             "[^a]: [old](https://a.org/old)\n\n"
             "[^a]: [new](https://a.org/new)\n\n"
             "[ref]: https://a.org/ref\n"))
    (djot-mode)
    (djot-buffer-events)
    (let* ((spans nil)
           (record (lambda (beg end &optional _obs)
                     (push (cons beg end) spans)))
           (full (cons 1 (point-max))))
      (unwind-protect
          (progn
            (advice-add 'djot--edit-parser :before record)
            ;; Inline URL stays in the single paragraph.
            (goto-char 1) (search-forward "go") (backward-char)
            (setq spans nil)
            (should (equal (djot--link-at-point) "https://a.org/u"))
            (should-not (member full spans))
            ;; Autolink stays local.
            (goto-char 1) (search-forward "a@b") (backward-char)
            (setq spans nil)
            (should (equal (djot--link-at-point) "mailto:a@b.org"))
            (should-not (member full spans))
            ;; Plain text inside a paragraph stays local.
            (goto-char 1) (search-forward "Plain") (backward-char)
            (setq spans nil)
            (should-not (djot--link-at-point))
            (should-not (member full spans))
            ;; Code block and blank separator skip parsing completely.
            (goto-char 1) (search-forward "fake") (backward-char)
            (setq spans nil)
            (should-not (djot--link-at-point))
            (should-not spans)
            ;; Outer inline link stays local; inner ref image falls back.
            (goto-char 1) (search-forward "/p") (backward-char)
            (setq spans nil)
            (should (equal (djot--link-at-point) "https://a.org/p"))
            (should-not (member full spans))
            (goto-char 1) (search-forward "[x]") (backward-char 2)
            (setq spans nil)
            (should (integerp (djot--link-at-point)))
            (should (member full spans))
            ;; Missing inner ref overrides outer inline link, matching full.
            (goto-char 1) (search-forward "[y]") (backward-char 2)
            (should-not (djot--link-at-point))
            ;; Shadowed footnote definition matches full-document semantics.
            (goto-char 1) (search-forward "old") (backward-char)
            (should-not (djot--link-at-point))
            (goto-char 1) (search-forward "new") (backward-char)
            (should (equal (djot--link-at-point) "https://a.org/new")))
        (advice-remove 'djot--edit-parser record)))))

;;;; Heading level changes

(ert-deftest djot-mode-test-heading-multiline ()
  "Change all repeated prefixes but leave attributes and raw text intact."
  (dolist (cached '(t nil))
    (with-temp-buffer
      (let* ((attrs "{key=\"start\n ## fake\n end\"}\n{#id}\n")
             (title "  ## *中文*\nplain\n\t## continued\n#tag\n##\n")
             (body "\ntext\n\n### Child\n\n~~~\n## fake\n~~~\n\n> ## quoted")
             (text (concat attrs title body)))
        (insert text)
        (djot-mode)
        (unless cached (djot-incremental-mode -1))
        (should (eq (key-binding (kbd "C-c <")) #'djot-promote-heading))
        (should (eq (key-binding (kbd "C-c >")) #'djot-demote-heading))
        (goto-char 1)
        (search-forward "plain")
        (call-interactively #'djot-promote-heading)
        (should (equal (buffer-string)
                       (concat attrs "  # *中文*\nplain\n"
                               "\t# continued\n#tag\n#\n" body)))
        (should (equal (buffer-substring (- (point) 5) (point)) "plain"))
        (should (equal (mapcar #'car (djot--headings)) '(1 3)))
        (call-interactively #'djot-demote-heading)
        (should (equal (buffer-string) text))
        (should-not (djot-mt--paths))
        (unless cached (should-not (djot-mt--owner)))))))

(ert-deftest djot-mode-test-heading-subtree ()
  "Shift only deeper sections, keeping skipped levels and nested syntax."
  (with-temp-buffer
    (let* ((inside "::: box\n# inner\n:::\n\n- # item\n\n[^n]: # note\n\n")
           (text (concat "## Start\n\n" inside
                         "##### Deep\n\n### Child\n### more\n\n"
                         "## Peer\n\n# End")))
      (insert text)
      (djot-mode)
      (goto-char 1)
      (let ((current-prefix-arg '(4)))
        (call-interactively #'djot-demote-heading))
      (should (equal (buffer-string)
                     (concat "### Start\n\n" inside
                             "###### Deep\n\n#### Child\n#### more\n\n"
                             "## Peer\n\n# End")))
      (should (equal (mapcar #'car (djot--headings)) '(3 6 4 2 1)))
      (djot-promote-heading t)
      (should (equal (buffer-string) text)))))

(ert-deftest djot-mode-test-heading-adjacent ()
  "Keep both neighbors separate and undo all insertions in one step."
  (dolist (newline '("\n" "\r\n"))
    (with-temp-buffer
      (let ((text (string-join '("# A" "## B" "## more" "# C") newline)))
        (insert text)
        (djot-mode)
        (buffer-enable-undo)
        (goto-char 1)
        (search-forward "B")
        (undo-boundary)
        (djot-promote-heading)
        (undo-boundary)
        (should (equal (buffer-string)
                       (string-join '("# A" "" "# B" "# more" "" "# C")
                                    newline)))
        (should (eq (char-before) ?B))
        (should (equal (mapcar #'car (djot--headings)) '(1 1 1)))
        (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
        (undo 1)
        (should (equal (buffer-string) text))
        (should (equal (djot-buffer-events) (djot-parse text))))))
  (with-temp-buffer
    (insert "## A\n### B\n## C")
    (djot-mode)
    (goto-char 1)
    (djot-promote-heading t)
    (should (equal (buffer-string) "# A\n## B\n\n## C"))))

(ert-deftest djot-mode-test-heading-navigation ()
  "Refresh Imenu and Outline after changing the first folded heading."
  (with-temp-buffer
    (insert "# A\n\n## B\n\nchild\n\n# C\n\nlast")
    (djot-mode)
    (outline-minor-mode 1)
    (goto-char 1)
    (let ((imenu-auto-rescan nil))
      (imenu--make-index-alist)
      (outline-hide-subtree)
      (should (invisible-p 7))
      (save-excursion
        (search-forward "# C")
        (outline-hide-subtree))
      (djot-demote-heading)
      (should-not (invisible-p 8))
      (should (invisible-p (1- (point-max))))
      (should (equal (mapcar #'car (djot--imenu-index)) '("A" "B" "C")))
      (imenu "B")
      (should (looking-at "## B"))
      (outline-previous-heading)
      (should (= (funcall outline-level) 2))
      (outline-hide-subtree)
      (should-not (invisible-p 8))
      (outline-show-subtree)
      (djot-promote-heading)
      (outline-hide-subtree)
      (should (invisible-p 7))
      (should-not (invisible-p (1- (save-excursion (search-forward "# C"))))))))

(ert-deftest djot-mode-test-heading-guards ()
  "Reject non-section text, partial edits and level zero without changes."
  (with-temp-buffer
    (let ((text (concat "{#id}\n# Top\n\nbody\n\n~~~\n## fake\n~~~\n\n"
                        "> ## quote\n\n::: box\n## inner\n:::\n\n"
                        "## Final\n## title\n\n### Child")))
      (insert text)
      (djot-mode)
      (goto-char 1)
      (dolist (word '("id" "Top" "body" "fake" "quote" "inner"))
        (search-forward word)
        (let ((pos (point)))
          (should-error (djot-promote-heading) :type 'user-error)
          (should (= (point) pos))))
      (save-restriction
        (goto-char 1)
        (search-forward "## fake")
        (narrow-to-region (line-beginning-position) (line-end-position))
        (goto-char (point-min))
        (should-error (djot-demote-heading) :type 'user-error))
      (search-forward "Final")
      (save-restriction
        (narrow-to-region (point-min) (line-end-position))
        (should-error (djot-demote-heading) :type 'user-error))
      (save-restriction
        (narrow-to-region (point-min) (line-end-position 2))
        (should-error (djot-demote-heading t) :type 'user-error))
      (should (equal (buffer-string) text))
      (goto-char (point-max))
      (djot-demote-heading)
      (should (string-suffix-p "#### Child" (buffer-string))))))

(ert-deftest djot-mode-test-heading-atomic ()
  "Roll back later lines when an earlier marker cannot be edited."
  (with-temp-buffer
    (insert "## A\n## B\n\n### C")
    (djot-mode)
    (put-text-property 1 3 'read-only t)
    (goto-char 1)
    (let ((old (djot-buffer-events)))
      (should-error (djot-promote-heading t) :type 'text-read-only)
      (should (equal (buffer-string) "## A\n## B\n\n### C"))
      (should (= (point) 1))
      (should (equal (djot-buffer-events) old)))))

;;;; On-demand reference checks

(defun djot-mode-test--lint-text ()
  "Return the exact source of each diagnostic, in order."
  (mapcar (lambda (item)
            (buffer-substring-no-properties (car item) (cadr item)))
          (djot--lint-collect)))

(ert-deftest djot-mode-test-lint-resolution ()
  "Check the actual resolution order, including plain-text aliases."
  (with-temp-buffer
    (insert "[plain][] [*plain*][] [see][forward] ![good][pic] [^note]\n\n"
            "# *plain*\n\n[plain][] [a *word*][] [*missing*][]\n\n"
            "[forward]: #gone\n\n> [forward]: #plain\n\n"
            "[a word]: /ok\n\n[pic]: image.png\n\n[^note]: OK")
    (let ((html (djot-render-html (buffer-string))))
      (should (string-search (concat "<a href=\"#plain\">plain</a> <a href="
                                     "\"#plain\"><strong>plain</strong></a>")
                             html))
      (should (string-match-p (regexp-quote "href=\"#plain\">see") html))
      (should (equal (djot-mode-test--lint-text)
                     '("[*missing*][]"))))))

(ert-deftest djot-mode-test-lint-empty-and-literal ()
  "An empty URL is defined.  Literal syntax and remote paths need no I/O."
  (with-temp-buffer
    (insert "[x]() ![y]() [x][empty] ![y][empty] [top](#)\n\n"
            "[empty]:\n\n[external](https://example.org/#missing) "
            "[local](absent.dj#missing) <x@example.org>\n\n"
            "`[a][b]` {% [x][bad] %} ![alt [^ignored]](photo)\n\n"
            "~~~\n[broken][x] [^lost]\n~~~\n\n"
            "``` =html\n[missing][y]\n```\n")
    (should-not (djot--lint-collect))))

(ert-deftest djot-mode-test-lint-fragments ()
  "Resolve local IDs after all headings and published notes are known."
  (with-temp-buffer
    (insert "[a](#A) [b](#A-1) [c](#id) [d](#%E4%B8%AD) [e](#span) "
            "[f](#fn1) [g](#fnref1) [h](#Note) [^n] [i](#Unused)\n\n"
            "# A\n\n# A\n\n{#id}\n# Other\n\n# 中\n\n[text]{#span}\n\n"
            "[^n]: # Note\n\n[^u]: # Unused\n\n"
            "[ok](#missing){href=\"#id\"} [bad](#id){href=\"#gone\"} "
            "[via][key]\n\n[key]: #missing")
    (should (equal (djot-mode-test--lint-text)
                   '("[i](#Unused)" "[bad](#id){href=\"#gone\"}"
                     "[via][key]")))))

(ert-deftest djot-mode-test-lint-order ()
  "Report every occurrence in physical order, including nested footnotes."
  (with-temp-buffer
    (insert "[^b] [^a] [^c] [^lost]\n\n"
            "[^a]: [first][oops]\n\n  [^c]: ![second][missing]\n\n"
            "[^b]: [^undefined]\n\n[^unused]: [a](#nowhere)\n\n"
            "> [*中*\r\n> 文][ref]{.x}\n\n"
            "| a\\|b [x][r] | [x][r] |\n|---|---|\n")
    (should (equal (djot-mode-test--lint-text)
                   '("[^lost]" "[first][oops]" "![second][missing]"
                     "[^undefined]" "[a](#nowhere)"
                     "[*中*\r\n> 文][ref]{.x}" "[x][r]" "[x][r]")))))

(ert-deftest djot-mode-test-lint-report ()
  "Follow a finding, return, reject stale positions and refresh in place."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "intro\n\n中 [x][bad] ![i][pic] [^n] [a](#End)")
      (djot-mode)
      (let* ((source (current-buffer)) (history (cons nil nil))
             (xref-history-storage (lambda () history))
             (old (djot-buffer-events))
             report)
        (unwind-protect
            (progn
              (narrow-to-region 1 6)
              (goto-char 3)
              (call-interactively #'djot-lint)
              (setq report (current-buffer))
              (should buffer-read-only)
              (should (looking-at "3:3  Undefined link reference"))
              (should (string-search "Undefined image reference"
                                     (buffer-string)))
              (should (string-search "Undefined footnote" (buffer-string)))
              (should (string-search "Unknown document anchor" (buffer-string)))
              (with-current-buffer source
                (should (= (point) 3))
                (should (buffer-narrowed-p))
                (save-restriction
                  (widen)
                  (should (eq old (djot-buffer-events)))
                  (should-not (djot-mt--paths))))
              (call-interactively (key-binding (kbd "RET")))
              (should (eq source (current-buffer)))
              (should (looking-at (regexp-quote "[x][bad]")))
              (xref-go-back)
              (should (eq report (current-buffer)))
              (with-current-buffer source (goto-char 1) (insert "new\n"))
              (should-error (push-button) :type 'user-error)
              (should-not (car history))
              (call-interactively (key-binding "g"))
              (should (eq report (current-buffer)))
              (should (looking-at "4:3  Undefined link reference"))
              (with-current-buffer source
                (goto-char (point-max))
                (insert "\n\n[bad]: url\n\n[pic]: img\n\n[^n]: note\n\n# End"))
              (djot-lint)
              (should (eq report (current-buffer)))
              (should (looking-at "No unresolved references"))
              (should-not (next-button (point-min))))
          (when (buffer-live-p report) (kill-buffer report)))))))

(ert-deftest djot-mode-test-lint-single-scan ()
  "Many diagnostics require just one private parser and no edit cache."
  (with-temp-buffer
    (djot-mode)
    (dotimes (_ 50) (insert "[*word*][] ![alt][ref] [^n] [a](#lost)\n\n"))
    (let* ((count 0) (observe (lambda (&rest _) (setq count (1+ count)))))
      (unwind-protect
          (progn
            (advice-add 'djot--edit-parser :before observe)
            (should (= 200 (length (djot--lint-collect))))
            (should (= 1 count)))
        (advice-remove 'djot--edit-parser observe)))
    (should-not (djot-mt--owner))))

(ert-deftest djot-mode-test-lint-ownership ()
  "Keep reports separate and refuse to visit a dead source."
  (save-window-excursion
    (let ((first (generate-new-buffer " *lint first*"))
          (second (generate-new-buffer " *lint second*"))
          one two)
      (unwind-protect
          (progn
            (switch-to-buffer first)
            (djot-mode)
            (insert "[^a]")
            (setq one (djot-lint))
            (switch-to-buffer second)
            (djot-mode)
            (insert "[ref][]")
            (setq two (djot-lint))
            (should-not (eq one two))
            (should (looking-at "1:1  Undefined link"))
            (kill-buffer first)
            (switch-to-buffer one)
            (should (looking-at "1:1  Undefined footnote"))
            (should-error (push-button) :type 'user-error)
            (should-error (djot-lint) :type 'user-error))
        (dolist (buffer (list first second one two))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(defun djot-mt--norm-fill-events (str)
  "Parse STR into events, normalizing `softbreak' to spaces for fill checks."
  (let (out)
    (dolist (ev (djot-parse str))
      (let ((cur (if (equal ev '(softbreak)) '(str " ") ev)))
        (if (and (eq (car cur) 'str) (eq (caar out) 'str))
            (setcar out (list 'str (concat (cadar out) (cadr cur))))
          (push cur out))))
    (nreverse out)))

(ert-deftest djot-mode-test-fill-plain-and-cjk ()
  "Fill plain, CJK-mixed and hardbreak paragraphs with single-step undo."
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 30)
    (let ((src "Alpha beta gamma delta epsilon zeta eta theta.\n"))
      (insert src)
      (buffer-enable-undo)
      (undo-boundary)
      (goto-char 10)
      (fill-paragraph)
      (undo-boundary)
      (should-not (equal (buffer-string) src))
      (should (equal (djot-mt--norm-fill-events (buffer-string))
                     (djot-mt--norm-fill-events src)))
      (dolist (line (split-string (string-trim-right (buffer-string)) "\n"))
        (should (<= (string-width line) 30)))
      (undo 1)
      (should (equal (buffer-string) src))))
  (with-temp-buffer                   ; Preserve spacing across CJK and ASCII.
    (djot-mode)
    (setq-local fill-column 24)
    (let ((src (concat "这是一段包含 English words 和中文标点"
                       "的长段落用于测试自动折行。\n")))
      (insert src)
      (goto-char 5)
      (fill-paragraph)
      (should (> (count-lines (point-min) (point-max)) 1))
      (setq-local fill-column 80)
      (fill-paragraph)
      (should (equal (buffer-string) src))))
  ;; Hard line breaks (trailing odd backslash) stay intact across refilling.
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 28)
    (let ((src (concat "First alpha beta gamma delta\\\n"
                       "Second epsilon zeta eta \\\n"
                       "Third line.\n")))
      (insert src)
      (goto-char 5)
      (fill-paragraph)
      (should (equal (djot-mt--norm-fill-events (buffer-string))
                     (djot-mt--norm-fill-events src)))
      (should (string-search "<br>\n" (djot-render-html (buffer-string)))))))

(ert-deftest djot-mode-test-fill-attributed-and-div ()
  "Protect attribute lines while filling attributed and div paragraphs."
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 24)
    (let ((src (concat "{.note\n #intro}\n"
                       "Alpha beta gamma delta epsilon zeta.\n\n"
                       "{*strong*} alpha beta gamma delta epsilon.\n\n"
                       "::: tip\n"
                       "Inside div alpha beta gamma delta.\n"
                       ":::\n")))
      (insert src)
      ;; Point on attribute line leaves the buffer unchanged.
      (goto-char 3)
      (fill-paragraph)
      (should (equal (buffer-string) src))
      ;; Point in attributed paragraph fills only the body.
      (goto-char 1)
      (search-forward "Alpha")
      (fill-paragraph)
      (should (string-prefix-p "{.note\n #intro}\n" (buffer-string)))
      ;; Point in paragraph starting with inline braced markup fills normally.
      (goto-char 1)
      (search-forward "strong")
      (fill-paragraph)
      ;; Point in div paragraph keeps fence delimiters untouched.
      (goto-char 1)
      (search-forward "Inside div")
      (fill-paragraph)
      (should (string-search "::: tip\n" (buffer-string)))
      (should (string-suffix-p "\n:::\n" (buffer-string)))
      (should (equal (djot-mt--norm-fill-events (buffer-string))
                     (djot-mt--norm-fill-events src))))))

(ert-deftest djot-mode-test-fill-lists-and-definitions ()
  "Preserve list, task, definition and footnote prefixes when filling."
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 28)
    (let ((src (concat "- Alpha beta gamma delta epsilon zeta.\n\n"
                       "  - Nested alpha beta gamma delta epsilon.\n\n"
                       "- [ ] Task alpha beta gamma delta epsilon.\n\n"
                       ": Term alpha beta gamma delta epsilon\n\n"
                       "  Definition alpha beta gamma delta epsilon.\n\n"
                       "See[^n].\n\n"
                       "[^n]: Note alpha beta gamma delta epsilon.\n")))
      (insert src)
      (dolist (needle '("Alpha" "Nested" "Task" "Definition" "Note"))
        (goto-char 1)
        (search-forward needle)
        (fill-paragraph))
      ;; Term line is left untouched.
      (let ((before (buffer-string)))
        (goto-char 1)
        (search-forward "Term")
        (fill-paragraph)
        (should (equal (buffer-string) before)))
      (should (string-search "\n    " (buffer-string)))
      (should (string-search "\n      " (buffer-string)))
      (should (equal (djot-mt--norm-fill-events (buffer-string))
                     (djot-mt--norm-fill-events src))))))

(ert-deftest djot-mode-test-fill-blockquotes ()
  "Preserve single, nested blockquote and quote-list prefixes when filling."
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 26)
    (let ((src (concat "> Alpha beta gamma delta epsilon zeta.\n\n"
                       "> > Deep alpha beta gamma delta epsilon.\n\n"
                       "> - Item alpha beta gamma delta epsilon.\n")))
      (insert src)
      (dolist (needle '("Alpha" "Deep" "Item"))
        (goto-char 1)
        (search-forward needle)
        (fill-paragraph))
      (should (string-search "\n> " (buffer-string)))
      (should (string-search "\n> > " (buffer-string)))
      (should (string-search "\n>   " (buffer-string)))
      (should (equal (djot-mt--norm-fill-events (buffer-string))
                     (djot-mt--norm-fill-events src))))))

(ert-deftest djot-mode-test-fill-protected-blocks ()
  "Leave non-prose blocks untouched and respect narrowing."
  (let ((src (concat "# Very long heading alpha beta gamma delta epsilon\n\n"
                     "```elisp\n(alpha beta gamma delta epsilon zeta)\n```\n\n"
                     "| Alpha beta gamma | Delta epsilon zeta |\n"
                     "|------------------|--------------------|\n"
                     "| One two three    | Four five six      |\n\n"
                     "^ Very long caption alpha beta gamma delta\n\n"
                     "[ref]: https://example.org/very/long/path/here\n\n"
                     "---\n")))
    (with-temp-buffer
      (djot-mode)
      (setq-local fill-column 20)
      (insert src)
      (setq buffer-read-only t)
      (dolist (needle '("heading" "epsilon zeta" "One two"
                        "caption" "example.org" "---"))
        (goto-char 1)
        (search-forward needle)
        (fill-paragraph)
        (should (equal (buffer-string) src)))))
  ;; Narrowing restricts filling to the visible region.
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 20)
    (insert "First alpha beta gamma delta.\n\nSecond alpha beta gamma delta.\n")
    (goto-char 1)
    (search-forward "Second")
    (save-restriction
      (narrow-to-region (line-beginning-position) (line-end-position))
      (fill-paragraph))
    (goto-char 1)
    (should (looking-at "First alpha beta gamma delta\\.\n"))))

(ert-deftest djot-mode-test-comments-and-paragraphs ()
  "Support Djot {% ... %} comments and paragraph motion."
  (with-temp-buffer
    (djot-mode)
    (insert "Alpha\n\nBeta\n")
    ;; Comment and uncomment a region spanning a blank line safely.
    (comment-region (point-min) (point-max))
    (should (equal (buffer-string) "{% Alpha %}\n\n{% Beta %}\n"))
    (should (equal (djot-render-html (buffer-string)) ""))
    (uncomment-region (point-min) (point-max))
    (should (equal (buffer-string) "Alpha\n\nBeta\n"))
    ;; `comment-dwim' on an empty line inserts {%  %} with point inside.
    (erase-buffer)
    (comment-dwim nil)
    (should (equal (buffer-string) "{%  %}"))
    (should (= (point) 4)))
  ;; Paragraph motion stops at Djot headings, fences and list boundaries.
  (with-temp-buffer
    (djot-mode)
    (insert "# Heading\nPara line 1\nPara line 2\n```\ncode\n```\n- item\n")
    (goto-char 1)
    (forward-paragraph)
    (should (looking-at "```\n"))))

(ert-deftest djot-mode-test-toggle-checkbox ()
  "Toggle checkboxes on plain, indented, nested, multiline and quoted items."
  (with-temp-buffer
    (djot-mode)
    (should (eq (key-binding (kbd "C-c C-c")) #'djot-ctrl-c-ctrl-c))
    (insert (concat "- [ ] plain\n"
                    "+ [X] upper\n"
                    "* [ ] multi\n  second line\n\n"
                    "- [ ] outer\n\n"
                    "  - [ ] inner\n\n"
                    "  - plain child\n\n"
                    "> - [ ] quoted\n\n"
                    "- [ ]\n"))
    ;; Plain unchecked -> checked -> unchecked, keeping point unchanged.
    (goto-char 1)
    (search-forward "pla")
    (let ((pt (point)))
      (djot-toggle-checkbox)
      (should (= (point) pt))
      (should (string-prefix-p "- [x] plain\n" (buffer-string)))
      (djot-toggle-checkbox)
      (should (string-prefix-p "- [ ] plain\n" (buffer-string))))
    ;; Uppercase [X] clears to [ ] then toggles to [x].
    (goto-char 1)
    (search-forward "upper")
    (djot-toggle-checkbox)
    (should (string-search "+ [ ] upper\n" (buffer-string)))
    (djot-toggle-checkbox)
    (should (string-search "+ [x] upper\n" (buffer-string)))
    ;; Point on continuation line toggles its item's checkbox.
    (goto-char 1)
    (search-forward "second")
    (djot-toggle-checkbox)
    (should (string-search "* [x] multi\n" (buffer-string)))
    ;; Nested inner task toggles without affecting outer task.
    (goto-char 1)
    (search-forward "inner")
    (djot-toggle-checkbox)
    (should (string-search "- [ ] outer\n\n  - [x] inner\n" (buffer-string)))
    ;; Plain child inside outer task refuses instead of toggling outer.
    (goto-char 1)
    (search-forward "plain child")
    (should-error (djot-toggle-checkbox) :type 'user-error)
    (should (string-search "- [ ] outer\n" (buffer-string)))
    ;; Quoted task item and empty task item at EOF both toggle cleanly.
    (goto-char 1)
    (search-forward "quoted")
    (djot-toggle-checkbox)
    (should (string-search "> - [x] quoted\n" (buffer-string)))
    (goto-char (1- (point-max)))
    (djot-toggle-checkbox)
    (should (string-suffix-p "- [x]\n" (buffer-string)))))

(ert-deftest djot-mode-test-toggle-checkbox-guards ()
  "Ignore fenced code, verbatim spans, read-only buffers and out-of-narrowing."
  (let ((src (concat "- [ ] task with `- [ ]` code\n\n"
                     "  ```\n  - [ ] fenced inside task\n  ```\n\n"
                     "```\n- [ ] top fence\n```\n\n"
                     "Plain `- [ ]` paragraph.\n\n"
                     "- plain bullet\n")))
    (with-temp-buffer
      (djot-mode)
      (insert src)
      (dolist (needle '("`- [ ]" "fenced inside" "top fence"
                        "Plain `- [ ]" "plain bullet"))
        (goto-char 1)
        (search-forward needle)
        (backward-char)
        (should-error (djot-toggle-checkbox) :type 'user-error)
        (should (equal (buffer-string) src)))))
  ;; Read-only buffer signals buffer-read-only on interactive call.
  (with-temp-buffer
    (djot-mode)
    (insert "- [ ] locked\n")
    (setq buffer-read-only t)
    (goto-char 7)
    (should-error (call-interactively #'djot-toggle-checkbox)
                  :type 'buffer-read-only)
    (should (equal (buffer-string) "- [ ] locked\n")))
  ;; Narrowing allows toggling inside the restriction and blocks outside it.
  (with-temp-buffer
    (djot-mode)
    (insert "- [ ] first\n  continuation\n\n- [ ] second\n")
    (goto-char 1)
    (search-forward "continuation")
    (save-restriction
      (narrow-to-region (line-beginning-position) (line-end-position))
      (should-error (djot-toggle-checkbox) :type 'user-error))
    (should (string-prefix-p "- [ ] first\n" (buffer-string)))
    (goto-char 1)
    (search-forward "second")
    (save-restriction
      (narrow-to-region (line-beginning-position) (line-end-position))
      (djot-toggle-checkbox))
    (should (string-suffix-p "- [x] second\n" (buffer-string)))))

(ert-deftest djot-mode-test-insert-item ()
  "Insert matching next items for bullet, task, ordered, definition and quotes."
  (with-temp-buffer
    (djot-mode)
    (should (eq (key-binding (kbd "M-RET")) #'djot-meta-return))
    (insert (concat "- [x] done\n\n"
                    "1. first\n\n"
                    "(3) paren\n\n"
                    "a) alpha\n\n"
                    ": term\n\n"
                    "> - quoted\n\n"
                    "```\n- code\n```\n"))
    (goto-char 1)
    (search-forward "done")
    (djot-insert-item)
    (insert "next")
    (should (string-prefix-p "- [x] done\n- [ ] next\n" (buffer-string)))
    (goto-char 1)
    (search-forward "first")
    (djot-insert-item)
    (insert "two")
    (should (string-search "1. first\n2. two\n" (buffer-string)))
    (goto-char 1)
    (search-forward "paren")
    (djot-insert-item)
    (insert "four")
    (should (string-search "(3) paren\n(4) four\n" (buffer-string)))
    (goto-char 1)
    (search-forward "alpha")
    (djot-insert-item)
    (insert "beta")
    (should (string-search "a) alpha\nb) beta\n" (buffer-string)))
    (goto-char 1)
    (search-forward "term")
    (djot-insert-item)
    (insert "second")
    (should (string-search ": term\n: second\n" (buffer-string)))
    (goto-char 1)
    (search-forward "quoted")
    (djot-insert-item)
    (insert "two")
    (should (string-search "> - quoted\n> - two\n" (buffer-string)))
    (goto-char 1)
    (search-forward "- code")
    (should-error (djot-insert-item) :type 'user-error)))

(ert-deftest djot-mode-test-font-lock-headings ()
  "Apply per-level heading faces, clamping deep levels with inheritance."
  (dotimes (i 6)
    (let* ((lvl (1+ i))
           (face (intern (format "djot-heading-%d" lvl)))
           (outline (intern (format "outline-%d" lvl)))
           (inh (face-attribute face :inherit nil)))
      (should (facep face))
      (should (memq 'djot-heading inh))
      (should (memq outline inh))))
  (with-temp-buffer
    (insert "# H1\n\n## H2\n\n### H3\n### cont\n\n"
            "#### H4\n\n##### H5\n\n###### H6\n\n####### H7\n")
    (djot-mode)
    (font-lock-ensure)
    (dolist (case '(("H1" djot-heading-1)
                    ("H2" djot-heading-2)
                    ("H3" djot-heading-3)
                    ("cont" djot-heading-3)
                    ("H4" djot-heading-4)
                    ("H5" djot-heading-5)
                    ("H6" djot-heading-6)
                    ("H7" djot-heading-6)))
      (ert-info ((car case))
        (should (equal (djot-mode-test--face (car case)) (cdr case)))))
    (goto-char 1)
    (search-forward "### cont")
    (should (memq 'djot-markup
                  (let ((v (get-text-property (match-beginning 0) 'face)))
                    (if (listp v) v (list v)))))))

(ert-deftest djot-mode-test-font-lock-structure ()
  "Distinguish blockquotes, list markers, definition terms and tables."
  (with-temp-buffer
    (insert "> outer\n>\n> > inner\n> > cont\n\n"
            "> ~~~\n> > inside-code\n> ~~~\n\n"
            "- bullet\n\n- [x] task\n\n1. ordered\n\n"
            ": Term\n\n  desc\n\n"
            "> | Head | H2 |\n"
            "> |---|---:|\n"
            "> | `a|b` | c\\|d |\n\n"
            "> ^ Table cap\n")
    (djot-mode)
    (font-lock-ensure)
    ;; Blockquote body and continuation markers; code body stays code.
    (should (equal (djot-mode-test--face "outer") '(djot-blockquote)))
    (should (memq 'djot-blockquote (djot-mode-test--face "inner")))
    (should (memq 'djot-markup (djot-mode-test--face "> cont")))
    (goto-char 1)
    (search-forward "> inside-code")
    (should (memq 'djot-code
                  (let ((v (get-text-property (match-beginning 0) 'face)))
                    (if (listp v) v (list v)))))
    (should-not (memq 'djot-markup
                      (let ((v (get-text-property (match-beginning 0) 'face)))
                        (if (listp v) v (list v)))))
    ;; List markers and definition terms.
    (dolist (marker '("- bullet" "- [x] task" "1. ordered" ": Term"))
      (ert-info (marker)
        (should (equal (djot-mode-test--face marker) '(djot-list-marker)))))
    (should (equal (djot-mode-test--face "Term") '(djot-term)))
    ;; Quoted table header, delimiters, escaped/code pipes and caption.
    (should (memq 'djot-table-header (djot-mode-test--face "Head")))
    (should (memq 'djot-table-delimiter (djot-mode-test--face "| Head")))
    (should (memq 'djot-table-delimiter (djot-mode-test--face "|---|")))
    (should-not (memq 'djot-table-header (djot-mode-test--face "c\\|d")))
    (should (memq 'djot-code (djot-mode-test--face "|b`")))
    (should-not (memq 'djot-table-delimiter (djot-mode-test--face "|b`")))
    (should-not (memq 'djot-table-delimiter (djot-mode-test--face "|d")))
    (should (memq 'djot-caption (djot-mode-test--face "Table cap")))
    ;; Chunked reverse fontification matches fresh full fontification.
    (let ((expected (djot-mode-test--fresh-faces))
          (end (point-max)))
      (font-lock-unfontify-region 1 (point-max))
      (while (> end 1)
        (font-lock-ensure (max 1 (- end 3)) end)
        (setq end (- end 3)))
      (should (equal expected (djot-mode-test--faces))))))

(ert-deftest djot-mode-test-code-block-font-lock-isolation ()
  "A reused language buffer must forget types learned in a previous pass."
  (let ((djot--fontify-buffers (make-hash-table :test #'eq))
        (djot-code-block-mode-alist '(("java" . java-mode)))
        (major-mode-remap-alist nil))
    (unwind-protect
        (with-temp-buffer
          ;; CC Mode learns T from the declaration after its ambiguous use.
          (insert "~~~java\nvoid f(a b T x y){T z;}\n~~~\n")
          (djot-mode)
          (let ((end (point-max)))
            (while (> end 1)
              (let ((beg (max 1 (- end 12))))
                (font-lock-ensure beg end)
                (setq end beg))))
          (should (buffer-live-p (gethash 'java-mode djot--fontify-buffers)))
          (should (equal (djot-mode-test--faces)
                         (djot-mode-test--fresh-faces))))
      (let ((buf (gethash 'java-mode djot--fontify-buffers)))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest djot-mode-test-font-lock-code-blocks ()
  "Fontify fenced code blocks by language with size and fallback guards."
  ;; 1. Language-specific fontification + container prefix stripping.
  (with-temp-buffer
    (insert "~~~elisp\n(defun foo (x)\n  \"doc\"\n  (+ x 1))\n~~~\n\n"
            "> ~~~elisp\n> (defun qfn () \"q\")\n> ~~~\n\n"
            "- ~~~python\n  def pyfn(n):\n      # note\n"
            "      return 'ok'\n  ~~~\n\n"
            "~~~unknownlang\nplain\n~~~\n\n"
            "~~~=html\n<b>raw</b>\n~~~\n\n"
            "~~~djot\n# nested\n~~~\n")
    (djot-mode)
    (font-lock-ensure)
    (should (equal (djot-mode-test--face "defun foo")
                   '(font-lock-keyword-face djot-code-block)))
    (should (equal (djot-mode-test--face "foo")
                   '(font-lock-function-name-face djot-code-block)))
    (should (equal (djot-mode-test--face "\"doc\"")
                   '(font-lock-doc-face djot-code-block)))
    ;; Quoted code block keeps quote marker separate from code faces.
    (should (memq 'font-lock-keyword-face (djot-mode-test--face "defun qfn")))
    (should (memq 'djot-code-block (djot-mode-test--face "defun qfn")))
    (should (memq 'djot-markup (djot-mode-test--face "> (defun qfn")))
    ;; Indented code block in list item.
    (should (equal (djot-mode-test--face "def pyfn")
                   '(font-lock-keyword-face djot-code-block)))
    (should (equal (djot-mode-test--face "'ok'")
                   '(font-lock-string-face djot-code-block)))
    ;; Unknown language, raw block and self-referential djot fall back cleanly.
    (should (equal (djot-mode-test--face "plain") '(djot-code)))
    (should (equal (djot-mode-test--face "<b>raw") '(djot-code)))
    (should (equal (djot-mode-test--face "# nested") '(djot-code)))
    ;; Chunked reverse repaint matches fresh full fontification.
    (let ((expected (djot-mode-test--fresh-faces))
          (end (point-max)))
      (font-lock-unfontify-region 1 (point-max))
      (while (> end 1)
        (font-lock-ensure (max 1 (- end 3)) end)
        (setq end (- end 3)))
      (should (equal expected (djot-mode-test--faces))))
    ;; Editing fence language invalidates cache and matches fresh faces.
    (goto-char 1)
    (search-forward "elisp")
    (replace-match "unknown")
    (font-lock-ensure)
    (should (equal (djot-mode-test--face "defun foo") '(djot-code)))
    (should (equal (djot-mode-test--faces) (djot-mode-test--fresh-faces)))
    ;; Leaving djot-mode clears local code-fontify cache.
    (text-mode)
    (should-not djot--code-fontify-cache))
  ;; 2. Disabling `djot-fontify-code-blocks' restores pure `djot-code'.
  (let ((djot-fontify-code-blocks nil))
    (with-temp-buffer
      (insert "~~~elisp\n(defun foo () \"doc\")\n~~~\n")
      (djot-mode)
      (font-lock-ensure)
      (should (equal (djot-mode-test--face "defun") '(djot-code)))
      (should (equal (djot-mode-test--face "\"doc\"") '(djot-code)))))
  ;; 3. Size guard falls back to `djot-code' for oversized blocks.
  (let ((djot-fontify-code-block-max-size 20))
    (with-temp-buffer
      (insert "~~~elisp\n(defun a () 1)\n~~~\n\n"
              "~~~elisp\n(defun too-long-body (x y z) (+ x y z))\n~~~\n")
      (djot-mode)
      (font-lock-ensure)
      (should (equal (djot-mode-test--face "defun a")
                     '(font-lock-keyword-face djot-code-block)))
      (should (equal (djot-mode-test--face "defun too-long")
                     '(djot-code)))))
  ;; 4. Buffer reuse does not leak syntax state from a longer earlier block.
  (with-temp-buffer
    (insert "~~~python\n\"\"\"long multiline\nstring\nbody\"\"\"\n"
            "return 1\n~~~\n\n"
            "~~~python\n# short\ndef ok(): return 'x'\n~~~\n")
    (djot-mode)
    (font-lock-ensure)
    (should (equal (djot-mode-test--face "def ok")
                   '(font-lock-keyword-face djot-code-block)))
    (should (equal (djot-mode-test--face "'x'")
                   '(font-lock-string-face djot-code-block)))))

;;;; Xref backend

(ert-deftest djot-mode-test-xref-definitions-and-return ()
  "Jump via standard xref across defs, overrides, forward refs and anchors."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "[see *more*][ref] ![a *word*][] [^a]\n\n"
              "[call][A] [dup](#A-1) [zh](#%E4%B8%AD) [id](#x)\n\n"
              "# A\n\n# A\n\n{#x}\n## Heading\n\n# 中\n\n"
              "[ref]: old\n\n> [ref]: new\n\n"
              "[a word]: photo.png\n\n[A]: /explicit\n\n"
              "[^a]: old\n\n[^a]: new\n")
      (djot-mode)
      (should (eq (xref-find-backend) 'djot))
      (let* ((history (cons nil nil))
             (xref-history-storage (lambda () history))
             (xref-after-jump-hook nil))
        (dolist (case '(("more" "\\[ref\\]: new")
                        ("word" "\\[a word\\]: photo\\.png")
                        ("^a" "\\[\\^a\\]: new")
                        ("call" "\\[A\\]: /explicit")
                        ("dup" "# A\n\n{#x}")
                        ("zh" "# 中")
                        ("id" "## Heading")))
          (goto-char 1)
          (search-forward (car case))
          (backward-char)
          (let* ((origin (point))
                 (ident (xref-backend-identifier-at-point 'djot)))
            (should (stringp ident))
            (xref-find-definitions ident)
            (should (looking-at (cadr case)))
            (xref-go-back)
            (should (= (point) origin))))
        (should-not (car history))
        ;; Narrowed jump widens to the target outside the restriction.
        (goto-char 1)
        (search-forward "more")
        (let ((origin (1- (point))))
          (narrow-to-region 1 (line-end-position))
          (goto-char origin)
          (xref-find-definitions (xref-backend-identifier-at-point 'djot))
          (should-not (buffer-narrowed-p))
          (should (looking-at "\\[ref\\]: new"))
          (xref-go-back)
          (should (= (point) origin)))))))

(ert-deftest djot-mode-test-xref-completion-and-missing ()
  "Support completion table lookups and fail cleanly on missing definitions."
  (with-temp-buffer
    (insert "Plain text\n\n"
            "[x][missing] [y](#missing) [^missing] [web](https://a.org)\n\n"
            "[bad](no-such-djot-xref-file.dj)\n\n"
            "~~~\n[in-code][ref]\n~~~\n\n"
            "# Intro\n\n[ref]: old\n\n[ref]: new\n\n[^n]: note\n")
    (djot-mode)
    ;; Completion table lists effective definitions without duplicates.
    (let ((table (xref-backend-identifier-completion-table 'djot)))
      (should (member "ref" table))
      (should (member "[^n]" table))
      (should (member "#Intro" table)))
    ;; Plain string lookup (without text properties) resolves overrides.
    (dolist (case '(("ref" "\\[ref\\]: new")
                    ("[^n]" "\\[\\^n\\]: note")
                    ("#Intro" "# Intro")))
      (let ((defs (xref-backend-definitions 'djot (car case))))
        (should (= (length defs) 1))
        (let ((marker (xref-location-marker (xref-item-location (car defs)))))
          (save-excursion
            (goto-char marker)
            (should (looking-at (cadr case)))))))
    ;; Plain text and fenced code report no identifier at point.
    (goto-char 1)
    (should-not (xref-backend-identifier-at-point 'djot))
    (search-forward "in-code")
    (should-not (xref-backend-identifier-at-point 'djot))
    ;; Unresolved references, external URLs and missing files return nil.
    (let* ((history (cons nil nil))
           (xref-history-storage (lambda () history)))
      (dolist (needle '("missing]" "#missing" "^missing" "web" "bad"))
        (goto-char 1)
        (search-forward needle)
        (backward-char)
        (let* ((pos (point))
               (ident (xref-backend-identifier-at-point 'djot)))
          (should (stringp ident))
          (should-not (xref-backend-definitions 'djot ident))
          (should-error (xref-find-definitions ident) :type 'user-error)
          (should (= (point) pos))))
      (should-not (car history)))))

(ert-deftest djot-mode-test-xref-cross-file ()
  "Resolve cross-file Djot anchors for both closed and unsaved buffers."
  (let* ((dir (make-temp-file "djot-xref-" t))
         (file (expand-file-name "my page.dj" dir))
         (txt (expand-file-name "note.txt" dir))
         (history (cons nil nil))
         (xref-history-storage (lambda () history))
         (xref-after-jump-hook nil))
    (unwind-protect
        (save-window-excursion
          (with-temp-file file (insert "# First\n\n# Second\n"))
          (with-temp-file txt (insert "# Not Djot\n"))
          (with-temp-buffer
            (switch-to-buffer (current-buffer))
            (setq default-directory (file-name-as-directory dir))
            (insert "[go](my%20page.dj#Second) "
                    "[top](my%20page.dj) "
                    "[unsaved](my%20page.dj#Unsaved) "
                    "[absent](my%20page.dj#Absent) "
                    "[txt](note.txt#Not-Djot)\n")
            (djot-mode)
            (let ((origin (current-buffer)))
              ;; Absent anchor and non-Djot fragment return nil without opening.
              (goto-char 1)
              (search-forward "absent")
              (should-not (xref-backend-definitions
                           'djot (xref-backend-identifier-at-point 'djot)))
              (should-not (find-buffer-visiting file))
              (search-forward "txt")
              (should-not (xref-backend-definitions
                           'djot (xref-backend-identifier-at-point 'djot)))
              (should-not (find-buffer-visiting txt))
              ;; Querying closed file leaves it unopened until jumping.
              (goto-char 2)
              (let ((ident (xref-backend-identifier-at-point 'djot)))
                (should (= 1 (length (xref-backend-definitions 'djot ident))))
                (should-not (find-buffer-visiting file))
                (xref-find-definitions ident))
              (should (file-equal-p buffer-file-name file))
              (should (looking-at "# Second"))
              ;; Unsaved edit in open target buffer is visible to xref.
              (goto-char (point-max))
              (insert "\n# Unsaved\n")
              (xref-go-back)
              (should (eq (current-buffer) origin))
              (should (= (point) 2))
              (search-forward "unsaved")
              (xref-find-definitions (xref-backend-identifier-at-point 'djot))
              (should (file-equal-p buffer-file-name file))
              (should (looking-at "# Unsaved"))
              (xref-go-back)
              (should (eq (current-buffer) origin))
              ;; Whole-file link without fragment jumps to start of file.
              (goto-char 1)
              (search-forward "top")
              (xref-find-definitions (xref-backend-identifier-at-point 'djot))
              (should (file-equal-p buffer-file-name file))
              (should (= (point) 1))
              (xref-go-back)
              (should (eq (current-buffer) origin))
              (should-not (car history)))))
      (dolist (f (list file txt))
        (when-let* ((buf (find-buffer-visiting f)))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf)))
      (delete-directory dir t))))

(ert-deftest djot-mode-test-xref-cleanup ()
  "Remove the local xref backend when leaving `djot-mode' or killing buffer."
  (with-temp-buffer
    (djot-mode)
    (should (memq #'djot--xref-backend xref-backend-functions))
    (should (eq (xref-find-backend) 'djot))
    (text-mode)
    (should-not (memq #'djot--xref-backend xref-backend-functions))
    (should-not (eq (xref-find-backend) 'djot)))
  (let ((buf (generate-new-buffer " *djot-xref-kill*"))
        cleaned)
    (unwind-protect
        (with-current-buffer buf
          (djot-mode)
          (should (memq #'djot--xref-backend xref-backend-functions))
          (add-hook 'kill-buffer-hook
                    (lambda ()
                      (setq cleaned
                            (not (memq #'djot--xref-backend
                                       xref-backend-functions))))
                    90 t))
      (kill-buffer buf))
    (should cleaned)))

(ert-deftest djot-mode-test-shared-buffer-edits-and-cleanup ()
  "Exercise JIT Lock, indirect buffers, narrowing, undo and cleanup together."
  (let ((base (generate-new-buffer "*djot-shared-edit*"))
        (last-command nil) (this-command nil)
        clone cleaned)
    (cl-flet ((check ()
                (font-lock-ensure)
                (should (equal (djot-buffer-events)
                               (djot-parse (buffer-string))))
                (should (eq (djot--cache-owner djot--edit-cache)
                            (current-buffer)))
                (should (equal (djot-mode-test--faces)
                               (djot-mode-test--fresh-faces)))))
      (unwind-protect
          (with-current-buffer base
            (insert "# H\n\n~~~\n*x*\n~~~\n\nmid *ab*.\n\nlast [link](x)\n")
            (buffer-enable-undo)
            (djot-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (should (eq font-lock-ensure-function #'jit-lock-fontify-now))
            (check)
            (let ((events (djot-buffer-events)))
              (put-text-property 3 4 'demo t)
              (should (eq events (djot-buffer-events))))
            (setq clone (clone-indirect-buffer nil nil))
            (with-current-buffer clone
              (check)
              (goto-char (point-min))
              (search-forward "*x*")
              (save-restriction
                (narrow-to-region (match-beginning 0) (match-end 0))
                (goto-char (1+ (point-min)))
                (let ((node (car (last (djot-source-path-at-point)))))
                  (should (eq (plist-get (djot-block-at-point) :type)
                              'paragraph))
                  (should (eq (plist-get node :type) 'strong))
                  (should (= (plist-get node :beg) (point-min))))
                (font-lock-flush)
                (font-lock-ensure)
                (should (eq (get-text-property (point) 'face) 'djot-code))
                (insert "y")
                (should (equal (djot-buffer-events) (djot-parse "*yx*"))))
              (check))
            (check)
            (with-current-buffer clone
              (goto-char (point-min))
              (search-forward "~~~")
              (undo-boundary)
              (combine-change-calls (match-beginning 0) (point)
                (delete-char -3)
                (insert "abc"))
              (check)
              (undo-boundary)
              (undo-only 1)
              (should (string-search "~~~\n*yx*" (buffer-string)))
              (check)
              (add-hook 'kill-buffer-hook
                        (lambda ()
                          (djot-mode-test--check-cleanup)
                          (setq cleaned t))
                        90 t))
            (kill-buffer clone)
            (should cleaned)
            (check)
            (text-mode)
            (djot-mode-test--check-cleanup)
            (djot-mode)
            (check))
        (when (buffer-live-p clone) (kill-buffer clone))
        (when (buffer-live-p base) (kill-buffer base))))))

;;;; M1: Xref references, heading breadcrumbs, and Eldoc

(defvar add-log-current-defun-function)
(defvar which-func-functions)
(defvar eldoc-documentation-functions)
(defvar eldoc-documentation-strategy)
(defvar eldoc-display-functions)
(declare-function add-log-current-defun "add-log" ())
(declare-function which-function "which-func" ())
(declare-function eldoc--invoke-strategy "eldoc" (interactive))

(defun djot-mode-test--xref-positions (items)
  "Return sorted buffer positions of xref ITEMS."
  (mapcar (lambda (item)
            (marker-position (xref-location-marker (xref-item-location item))))
          items))

(ert-deftest djot-mode-test-xref-references ()
  "Find all references from definitions, headings, footnotes and call sites."
  (with-temp-buffer
    (insert "[see *more*][ref] ![pic][ref] [inline](/new) ![a *word*][]\n\n"
            "[A][] [dup](#A-1) [zh](#%E4%B8%AD) [id](#x) [sh][Shadow]\n\n"
            "[u1][missing] [u2][missing] [^a] [w1](https://a.org) "
            "[w2](https://a.org)\n\n"
            "~~~\n[in-code][ref] [^a]\n~~~\n\n"
            "# A\n\n# A\n\n{#x}\n## Heading\n\n# 中\n\n# Shadow\n\n"
            "[ref]: /old\n\n> [ref]: /new\n\n[a word]: photo.png\n\n"
            "[Shadow]: /override\n\n"
            "[^a]: body text\n\n> [^q]: qbody\n\n"
            "[^unused]: refs [^a] and [^q] and [u3][ref]\n")
    (djot-mode)
    (let ((events (djot-buffer-events))
          (saved (copy-tree (djot-buffer-events) t)))
      ;; Standing on link definition finds reference links & images, not inline
      ;; or code-block occurrences; includes refs inside unused footnotes.
      (goto-char 1)
      (search-forward "> [ref]: /new")
      (goto-char (match-beginning 0))
      (search-forward "[ref]")
      (let* ((ident (xref-backend-identifier-at-point 'djot))
             (refs (xref-backend-references 'djot ident))
             (pos (djot-mode-test--xref-positions refs)))
        (should (equal ident "ref"))
        (should (= (length pos) 3))
        (dolist (p pos)
          (goto-char p)
          (should (looking-at "\\(?:\\[see \\|!\\[pic\\|\\[u3\\)"))))
      ;; Collapsed formatted reference ![a *word*][] normalizes to "a word".
      (goto-char 1)
      (search-forward "*word*")
      (let* ((ident (xref-backend-identifier-at-point 'djot))
             (refs (xref-backend-references 'djot ident)))
        (should (equal ident "a word"))
        (should (= (length refs) 1)))
      ;; Standing on footnote marker finds all footnote refs (incl. unused);
      ;; standing on footnote body prose reports no identifier.
      (goto-char 1)
      (search-forward "[^a]: ")
      (goto-char (match-beginning 0))
      (let* ((ident (xref-backend-identifier-at-point 'djot))
             (refs (xref-backend-references 'djot ident)))
        (should (equal ident "[^a]"))
        (should (= (length refs) 2)))
      (search-forward "body")
      (should-not (xref-backend-identifier-at-point 'djot))
      ;; Footnote inside blockquote.
      (goto-char 1)
      (search-forward "[^q]:")
      (goto-char (match-beginning 0))
      (let* ((ident (xref-backend-identifier-at-point 'djot))
             (refs (xref-backend-references 'djot ident)))
        (should (equal ident "[^q]"))
        (should (= (length refs) 1)))
      ;; Headings: implicit alias, duplicate ID, explicit {#x}, CJK, shadowed.
      (dolist (case '(("# A\n\n# A" "#A" 1)
                      ("# A\n\n{#x}" "#A-1" 1)
                      ("## Heading" "#x" 1)
                      ("# 中" "#中" 1)
                      ("# Shadow" "#Shadow" 0)))
        (goto-char 1)
        (search-forward (car case))
        (goto-char (match-beginning 0))
        (let* ((ident (xref-backend-identifier-at-point 'djot))
               (refs (xref-backend-references 'djot ident)))
          (should (equal ident (nth 1 case)))
          (should (= (length refs) (nth 2 case)))))
      ;; Undefined references still find every call site in order.
      (goto-char 1)
      (search-forward "u1")
      (let* ((ident (xref-backend-identifier-at-point 'djot))
             (refs (xref-backend-references 'djot ident)))
        (should (= (length refs) 2)))
      ;; Direct inline URL matches identical direct links.
      (goto-char 1)
      (search-forward "w1")
      (let* ((ident (xref-backend-identifier-at-point 'djot))
             (refs (xref-backend-references 'djot ident)))
        (should (= (length refs) 2)))
      ;; Narrowed buffer still resolves full-buffer references.
      (save-restriction
        (goto-char 1)
        (search-forward "[ref]: /old")
        (narrow-to-region (match-beginning 0) (match-end 0))
        (goto-char (point-min))
        (let* ((ident (xref-backend-identifier-at-point 'djot))
               (refs (xref-backend-references 'djot ident)))
          (should (equal ident "ref"))
          (should (= (length refs) 3))))
      (should (equal events saved)))))

(ert-deftest djot-mode-test-xref-target-syntax ()
  "Use the parsed name or destination from either end of a link."
  (dolist (case '(("[x](a(b)c)" "[y](a(b)c)" "a(b)c")
                  ("[x](a\\)b)" "![y](a\\)b)" "a)b")
                  ("[x](a\nb)" "[y](ab)" "ab")
                  ("[x][a\nb]" "[y][a b]" "a b")
                  ("> [x][a\n> b]" "[y][a b]" "a b")
                  ("> [a\n> *b*][]" "![y][a b]" "a b")
                  ("<user@example.org>" "<user@example.org>"
                   "mailto:user@example.org")
                  ("<https://e.org/a>" "[y](https://e.org/a)"
                   "https://e.org/a")
                  ("|[x](a\\|b)|" "[y](a|b)" "a|b")
                  ("[x](a){href=b}" "[y](b)" "b")))
    (with-temp-buffer
      (let* ((first (car case)) (second (cadr case)) (want (nth 2 case))
             (a (1+ (string-match-p "[<[]" first)))
             (b (+ (length first) 3)))
        (insert first "\n\n" second "\n\n`" second "`\n\n[a b]: /url\n")
        (djot-mode)
        (dolist (pos (list (1+ a) (1+ b) (+ b (length second) -1)))
          (goto-char pos)
          (string-match "a" "ab")
          (let ((id (xref-backend-identifier-at-point 'djot)))
            (should (equal (match-data) '(0 1)))
            (should (equal id want))
            (should (equal (djot-mode-test--xref-positions
                            (xref-backend-references 'djot id))
                           (list a b)))))))))

(ert-deftest djot-mode-test-xref-deferred-and-direct ()
  "Resolve deferred openers after the label and keep URL and key distinct."
  (with-temp-buffer
    (insert "# A\n\n[*A*][] [A][] [x](#A)\n\n"
            "[direct](target) [named][target]\n\n[target]: /u\n")
    (djot-mode)
    (goto-char 1)
    (let* ((heading (xref-backend-identifier-at-point 'djot))
           (refs (xref-backend-references 'djot heading)))
      (should (equal heading "#A"))
      (should (equal (djot-mode-test--xref-positions refs) '(6 14 20))))
    (dolist (word '("direct" "named"))
      (goto-char 1)
      (search-forward word)
      (let* ((beg (1- (match-beginning 0)))
             (id (xref-backend-identifier-at-point 'djot))
             (refs (xref-backend-references 'djot id)))
        (should (equal id "target"))
        (should (equal (djot-mode-test--xref-positions refs) (list beg)))))
    (goto-char 1)
    (search-forward "[named]")
    (let ((beg (match-beginning 0)))
      (should (equal (djot--xref-references "target") (list beg))))))

(ert-deftest djot-mode-test-xref-anchor-shaped-key ()
  "A link definition named #A and the heading anchor #A have distinct uses."
  (with-temp-buffer
    (insert "# A\n\n[x][#A] [y](#A) [z][A]\n\n[#A]: /url\n")
    (djot-mode)
    (dolist (case '(("# A" 14 22) ("[x]" 6) ("[y]" 14 22) ("[#A]:" 6)))
      (goto-char 1)
      (search-forward (car case))
      (backward-char)
      (let ((id (xref-backend-identifier-at-point 'djot)))
        (should (equal id "#A"))
        (should (equal (djot-mode-test--xref-positions
                        (xref-backend-references 'djot id))
                       (cdr case)))))))

(ert-deftest djot-mode-test-xref-target-overrides ()
  "Use explicit lowercase destinations for both references and file lookup."
  (dolist (case '(("![x](a.png){src=\"b.png\"}" "![y](b.png)" "![z](a.png)")
                  ("[x](a.png){href=\"b.png\"}" "[y](b.png)" "[z](a.png)")))
    (with-temp-buffer
      (insert (mapconcat #'identity case "\n"))
      (djot-mode)
      (let ((xy (list 1 (+ 2 (length (car case)))))
            (z (+ 3 (length (car case)) (length (cadr case))))
            files)
        (cl-letf (((symbol-function 'djot--xref-resolve-file)
                   (lambda (file) (push file files) nil)))
          (dolist (pos xy)
            (goto-char pos)
            (let ((id (xref-backend-identifier-at-point 'djot)))
              (should (equal id "b.png"))
              (should (equal (djot--xref-references id) xy))
              (xref-backend-definitions 'djot id)))
          (should (equal files '("b.png" "b.png")))
          (should (equal (djot--xref-references "a.png") (list z))))))))

(ert-deftest djot-mode-test-xref-stale-direct-target ()
  "A stale URL stays a URL in the original buffer and in other buffers."
  (with-temp-buffer
    (insert "[direct](target) [named][target]\n\n[target]: /u\n")
    (djot-mode)
    (goto-char 2)
    (let ((id (xref-backend-identifier-at-point 'djot)) files)
      (cl-letf (((symbol-function 'djot--xref-resolve-file)
                 (lambda (file) (push file files) nil)))
        (should-not (xref-backend-definitions 'djot id))
        (goto-char (point-max))
        (insert "changed\n")
        (should-not (xref-backend-definitions 'djot id))
        (with-temp-buffer
          (insert "[target]: /other\n")
          (djot-mode)
          (should-not (xref-backend-definitions 'djot id))
          (should (equal (djot-mode-test--xref-positions
                          (xref-backend-definitions 'djot "target"))
                         '(1))))
        (should (equal files '("target" "target" "target")))))))

(ert-deftest djot-mode-test-xref-stale-reference-key ()
  "Retain the reference namespace even when its label resembles an anchor."
  (with-temp-buffer
    (insert "# A\n\n[x][#A] [y](#A)\n\n[#A]: /url\n")
    (djot-mode)
    (cl-labels ((lookup (id)
                  (djot-mode-test--xref-positions
                   (xref-backend-definitions 'djot id))))
      (goto-char 6)
      (let ((key (xref-backend-identifier-at-point 'djot)))
        (should (equal (lookup key) '(23)))
        (goto-char 23)
        (should (equal (lookup (xref-backend-identifier-at-point 'djot))
                       '(23)))
        (insert "extra\n\n")
        (should (equal (lookup key) '(30)))
        (should (equal (lookup "#A") '(1)))
        (with-temp-buffer
          (insert "# A\n")
          (djot-mode)
          (should-not (lookup key))
          (should (equal (lookup "#A") '(1))))
        (with-temp-buffer
          (insert "[#A]: /other\n")
          (djot-mode)
          (should (equal (lookup key) '(1)))
          (should-not (lookup "#A")))))))

(ert-deftest djot-mode-test-heading-breadcrumbs ()
  "Report nested section paths via add-log and which-function."
  (require 'add-log)
  (require 'which-func)
  (with-temp-buffer
    (insert "Preamble\n\n# Intro\n\nBody\n\n## Setup\n\n### Windows\n\n"
            "## Next\n\n#### Deep\n\n# \n\nTail\n")
    (djot-mode)
    (goto-char 1)
    (should-not (add-log-current-defun))
    (should-not (which-function))
    (dolist (case '(("Body" "Intro")
                    ("### Windows" "Intro > Setup > Windows")
                    ("Deep" "Intro > Next > Deep")
                    ("Tail" "(untitled)")))
      (goto-char 1)
      (search-forward (car case))
      (should (equal (add-log-current-defun) (cadr case)))
      (should (equal (which-function) (cadr case))))
    ;; Narrowed region only considers accessible headings.
    (save-restriction
      (goto-char 1)
      (search-forward "## Setup")
      (narrow-to-region (match-beginning 0) (point-max))
      (search-forward "Windows")
      (should (equal (add-log-current-defun) "Setup > Windows"))
      (should (equal (which-function) "Setup > Windows")))
    ;; Edits refresh breadcrumbs.
    (goto-char 1)
    (search-forward "Setup")
    (replace-match "Install")
    (search-forward "Windows")
    (should (equal (add-log-current-defun) "Intro > Install > Windows"))))

(ert-deftest djot-mode-test-eldoc-hints ()
  "Show concise Eldoc hints on links/footnotes with zero-parse plain text."
  (with-temp-buffer
    (insert "Plain prose\n\n"
            "[web](https://example.org) <user@example.org> ![img](pic.png)\n\n"
            "[see][ref] [go][sec] [Intro][] [jump](#Intro) [zh](#%E4%B8%AD)\n\n"
            "[bad](#nope) [miss][no-ref] ![miss-img][no-img] [^miss]\n\n"
            "[^n] [^ml] [^qn] [^empty] [outer ![inner][pic]][ref]\n\n"
            "~~~\n[code](https://ignored.example)\n~~~\n\n"
            "# Intro\n\n# 中\n\n"
            "[ref]: https://example.org/docs\n\n"
            "[sec]: #Intro\n\n"
            "[pic]: /hero.png\n\n"
            "[^n]: First note line\n\n"
            "[^ml]:\n\n  Second line body\n\n"
            "> [^qn]: Quoted note\n\n"
            "[^empty]:\nUnindented next paragraph\n")
    (djot-mode)
    ;; Prime cache on plain text, then verify plain prose does not re-parse.
    (goto-char 1)
    (djot-source-path-at-point)
    (let ((parses 0)
          (orig (symbol-function 'djot--edit-parser)))
      (cl-letf (((symbol-function 'djot--edit-parser)
                 (lambda (&rest args)
                   (setq parses (1+ parses))
                   (apply orig args))))
        (goto-char 3)
        (should-not (djot--eldoc-function))
        (goto-char (point-max))
        (should-not (djot--eldoc-function))
        (should (= parses 0))))
    ;; Headings and fenced code report nil.
    (goto-char 1)
    (search-forward "ignored.example")
    (should-not (djot--eldoc-function))
    (search-forward "# Intro")
    (should-not (djot--eldoc-function))
    ;; Inline links, autolinks, images, references, anchors, footnotes.
    (dolist (case
             '(("web" "Link: https://example.org")
               ("user@example" "Link: mailto:user@example.org")
               ("img](" "Image: pic.png")
               ("see]" "[ref] -> https://example.org/docs")
               ("go][" "[sec] -> #Intro (# Intro)")
               ("Intro][]" "[Intro] -> #Intro (# Intro)")
               ("jump]" "#Intro -> # Intro")
               ("zh](" "#中 -> # 中")
               ("bad](" "Unknown anchor: #nope")
               ("miss][" "Undefined link reference: [no-ref]")
               ("miss-img" "Undefined image reference: [no-img]")
               ("^miss" "Undefined footnote: [^miss]")
               ("^n]" "[^n]: First note line")
               ("^ml]" "[^ml]: Second line body")
               ("^qn]" "[^qn]: Quoted note")
               ("^empty]" "[^empty]")
               ("inner]" "[pic] -> /hero.png")
               ("outer " "[ref] -> https://example.org/docs")))
      (goto-char 1)
      (search-forward (car case))
      (goto-char (match-beginning 0))
      (should (equal (djot--eldoc-function) (cadr case))))
    ;; Narrowed and read-only buffer resolves external definitions cleanly.
    (let ((inhibit-read-only nil))
      (setq buffer-read-only t)
      (save-restriction
        (goto-char 1)
        (search-forward "[see][ref]")
        (narrow-to-region (match-beginning 0) (match-end 0))
        (goto-char (point-min))
        (should (equal (djot--eldoc-function)
                       "[ref] -> https://example.org/docs"))))
    ;; Long targets truncate to a single line at 120 characters.
    (let ((inhibit-read-only t))
      (goto-char (point-max))
      (insert "\n[long](https://example.org/" (make-string 140 ?a) ")\n")
      (search-backward "[long]")
      (let ((hint (djot--eldoc-function)))
        (should (stringp hint))
        (should-not (string-search "\n" hint))
        (should (string-suffix-p "..." hint))
        (should (<= (length hint) 130))))
    ;; Verify real Eldoc strategies deliver the hint via display functions.
    (require 'eldoc)
    (goto-char 1)
    (search-forward "[see][ref]")
    (goto-char (match-beginning 0))
    (dolist (strategy '(eldoc-documentation-default
                        eldoc-documentation-compose))
      (let* ((seen nil)
             (eldoc-documentation-strategy strategy)
             (eldoc-display-functions
              (list (lambda (docs _interactive) (setq seen docs)))))
        (eldoc--invoke-strategy t)
        (should (= (length seen) 1))
        (should (equal (caar seen) "[ref] -> https://example.org/docs"))))))

(ert-deftest djot-mode-test-m1-cleanup ()
  "Remove local breadcrumb and Eldoc hooks on mode switch or buffer kill."
  (with-temp-buffer
    (djot-mode)
    (should (eq add-log-current-defun-function #'djot--current-heading-path))
    (should (memq #'djot--current-heading-path which-func-functions))
    (should (memq #'djot--eldoc-function eldoc-documentation-functions))
    (text-mode)
    (should-not (memq #'djot--current-heading-path which-func-functions))
    (should-not (memq #'djot--eldoc-function eldoc-documentation-functions)))
  (let ((buf (generate-new-buffer " *djot-m1-kill*"))
        (cleaned nil))
    (unwind-protect
        (with-current-buffer buf
          (djot-mode)
          (add-hook 'kill-buffer-hook
                    (lambda ()
                      (setq cleaned
                            (and (not (memq #'djot--current-heading-path
                                            which-func-functions))
                                 (not (memq #'djot--eldoc-function
                                            eldoc-documentation-functions)))))
                    90 t))
      (kill-buffer buf))
    (should cleaned)))

;;;; M2: CAPF completion and major-mode-remap code blocks

(define-derived-mode djot-mode-test--custom-ts-mode prog-mode "DjotTestTS"
  "Synthetic mode used to verify `major-mode-remap-alist' fontification."
  (setq-local font-lock-defaults '((("MARKER" . font-lock-warning-face)))))

(define-derived-mode djot-mode-test--missing-ts-mode fundamental-mode "MissTS"
  "Synthetic `-ts-mode' without grammar or `font-lock-defaults'.")

(defun djot-mode-test--broken-mode ()
  "Synthetic mode that signals an error on initialization."
  (error "Simulated broken mode"))

(ert-deftest djot-mode-test-code-block-remap ()
  "Follow `major-mode-remap-alist' and fall back cleanly on unavailable modes."
  (unwind-protect
      (progn
        ;; Remapping to a working mode uses its highlighting.
        (let ((major-mode-remap-alist
               '((python-mode . djot-mode-test--custom-ts-mode))))
          (should (eq (djot--code-block-mode "python")
                      'djot-mode-test--custom-ts-mode))
          (with-temp-buffer
            (insert "```python\nMARKER\n```\n")
            (djot-mode)
            (font-lock-ensure)
            (goto-char 1)
            (search-forward "MARKER")
            (should (equal (get-text-property (match-beginning 0) 'face)
                           '(font-lock-warning-face djot-code-block)))))
        ;; Remapping to a `-ts-mode' without grammar falls back to base mode
        ;; on the very first fontification pass.
        (let ((major-mode-remap-alist
               '((emacs-lisp-mode . djot-mode-test--missing-ts-mode))))
          (with-temp-buffer
            (insert "```elisp\n(defun foo () \"hi\")\n```\n")
            (djot-mode)
            (font-lock-ensure)
            (goto-char 1)
            (search-forward "defun")
            (should (equal (get-text-property (match-beginning 0) 'face)
                           '(font-lock-keyword-face djot-code-block)))))
        ;; Remapping to an erroring mode or `djot-mode' also falls back safely.
        (dolist (bad '(djot-mode-test--broken-mode djot-mode))
          (let ((major-mode-remap-alist `((emacs-lisp-mode . ,bad))))
            (with-temp-buffer
              (insert "```elisp\n(defun bar () nil)\n```\n")
              (djot-mode)
              (font-lock-ensure)
              (goto-char 1)
              (search-forward "defun")
              (should (equal (get-text-property (match-beginning 0) 'face)
                             '(font-lock-keyword-face djot-code-block)))))))
    (dolist (m '(djot-mode-test--custom-ts-mode
                 djot-mode-test--missing-ts-mode
                 djot-mode-test--broken-mode))
      (let ((entry (gethash m djot--fontify-buffers)))
        (when (and (bufferp entry) (buffer-live-p entry))
          (kill-buffer entry)))
      (remhash m djot--fontify-buffers))))

(ert-deftest djot-mode-test-capf-completions ()
  "Complete links, footnotes, anchors and code languages without false hits."
  (with-temp-buffer
    (insert "Plain prose\n\n"
            "[see][re\n\n"
            "![pic][\n\n"
            "Note [^fn\n\n"
            "[text][^r\n\n"
            "[jump](#In\n\n"
            "```py\n```\n\n"
            "> ~~~el\n> ~~~\n\n"
            "```=ht\n```\n\n"
            "```python\n[code][re\n```\n\n"
            "`[inline][re` {% [comment][re %}\n\n"
            "\\[^fn \\[a\\]\\[re\n\n"
            "# Intro\n\n# A\n\n# A\n\n{#x}\n## Sub\n\n# 中\n\n"
            "[ref-one]: https://example.org\n\n"
            "[^fn1]: First note\n\n```el")
    (djot-mode)
    ;; Reference link & image completion.
    (goto-char 1)
    (search-forward "[see][re")
    (let ((res (djot--completion-at-point)))
      (should res)
      (should (equal (buffer-substring-no-properties (nth 0 res) (nth 1 res))
                     "re"))
      (should (member "ref-one" (nth 2 res)))
      (should (member "Intro" (nth 2 res)))
      (should-not (member "#Intro" (nth 2 res)))
      (should-not (member "[^fn1]" (nth 2 res)))
      (should (eq (plist-get (nthcdr 3 res) :exclusive) 'no))
      (let ((ann (plist-get (nthcdr 3 res) :annotation-function)))
        (should (string-search "example.org" (funcall ann "ref-one")))))
    (goto-char 1)
    (search-forward "![pic][")
    (let ((res (djot--completion-at-point)))
      (should (member "ref-one" (nth 2 res))))
    ;; Footnote completion, and `[text][^` stays a link reference context.
    (goto-char 1)
    (search-forward "Note [^fn")
    (let ((res (djot--completion-at-point)))
      (should res)
      (should (equal (nth 2 res) '("fn1")))
      (let ((ann (plist-get (nthcdr 3 res) :annotation-function)))
        (should (string-search "First note" (funcall ann "fn1")))))
    (goto-char 1)
    (search-forward "[text][^r")
    (let ((res (djot--completion-at-point)))
      (should res)
      (should (member "ref-one" (nth 2 res)))
      (should-not (member "fn1" (nth 2 res))))
    ;; Document anchor completion (auto, duplicate, explicit, CJK).
    (goto-char 1)
    (search-forward "[jump](#In")
    (let ((res (djot--completion-at-point)))
      (should res)
      (should (equal (buffer-substring-no-properties (nth 0 res) (nth 1 res))
                     "In"))
      (dolist (id '("Intro" "A" "A-1" "x" "中"))
        (should (member id (nth 2 res)))))
    ;; Code block language completion (top-level and inside blockquote).
    (goto-char 1)
    (search-forward "```py")
    (let ((res (djot--completion-at-point)))
      (should res)
      (should (equal (buffer-substring-no-properties (nth 0 res) (nth 1 res))
                     "py"))
      (should (member "python" (nth 2 res)))
      (let ((ann (plist-get (nthcdr 3 res) :annotation-function)))
        (should (string-match-p "python" (funcall ann "python")))))
    (goto-char 1)
    (search-forward "> ~~~el")
    (let ((res (djot--completion-at-point)))
      (should res)
      (should (member "elisp" (nth 2 res))))
    ;; Unclosed code fence at EOF also offers language completion.
    (goto-char (point-max))
    (let ((res (djot--completion-at-point)))
      (should res)
      (should (equal (buffer-substring-no-properties (nth 0 res) (nth 1 res))
                     "el"))
      (should (member "elisp" (nth 2 res))))
    ;; Blocked contexts: plain text, raw block, code body, inline code,
    ;; comments, and escaped brackets.
    (dolist (needle '("Plain" "```=ht" "[code][re" "[inline][re"
                      "[comment][re" "\\[^fn" "\\[a\\]\\[re"))
      (goto-char 1)
      (search-forward needle)
      (should-not (djot--completion-at-point)))
    ;; Narrowed buffer still completes definitions outside narrowing, and
    ;; `completion-at-point' applies the unique completion.
    (save-restriction
      (goto-char 1)
      (search-forward "[see][re")
      (narrow-to-region (line-beginning-position) (line-end-position))
      (goto-char (point-max))
      (completion-at-point)
      (should (equal (buffer-string) "[see][ref-one")))
    ;; Mode switch and buffer kill remove the local CAPF hook.
    (should (memq #'djot--completion-at-point completion-at-point-functions))
    (text-mode)
    (should-not
     (memq #'djot--completion-at-point completion-at-point-functions)))
  (let ((buf (generate-new-buffer " *djot-m2-kill*"))
        (cleaned nil))
    (unwind-protect
        (with-current-buffer buf
          (djot-mode)
          (add-hook 'kill-buffer-hook
                    (lambda ()
                      (setq cleaned
                            (not (memq #'djot--completion-at-point
                                       completion-at-point-functions))))
                    90 t))
      (kill-buffer buf))
    (should cleaned)))

(ert-deftest djot-mode-test-inline-wrap-toggle ()
  "Wrap and toggle Djot inline markup on regions and at point."
  (with-temp-buffer
    (djot-mode)
    ;; Keybindings respect text-mode word motion and install M3 bindings.
    (should (eq (key-binding (kbd "C-c C-s b")) #'djot-toggle-strong))
    (should (eq (key-binding (kbd "C-c C-s e")) #'djot-toggle-emph))
    (should (eq (key-binding (kbd "C-c C-s c")) #'djot-toggle-code))
    (should (eq (key-binding (kbd "C-c C-s m")) #'djot-toggle-mark))
    (should (eq (key-binding (kbd "C-c C-s d")) #'djot-toggle-delete))
    (should (eq (key-binding (kbd "C-c C-s i")) #'djot-toggle-insert))
    (should (eq (key-binding (kbd "C-c C-s f")) #'djot-insert-footnote))
    (should (eq (key-binding (kbd "C-c C-s C")) #'djot-insert-code-block))
    (should (eq (key-binding (kbd "C-c C-l")) #'djot-insert-link))
    (should (eq (key-binding (kbd "C-c <left>")) #'djot-dedent-item))
    (should (eq (key-binding (kbd "C-c <right>")) #'djot-indent-item))
    (should (eq (key-binding (kbd "M-<up>")) #'djot-move-up))
    (should (eq (key-binding (kbd "M-<down>")) #'djot-move-down))
    (should-not (lookup-key djot-mode-map (kbd "M-<left>")))
    (should-not (lookup-key djot-mode-map (kbd "M-<right>")))
    ;; Wrap and toggle all six inline styles on an active region.
    (dolist (spec `((djot-toggle-strong "*hello*" 2 7)
                    (djot-toggle-emph "_hello_" 2 7)
                    (djot-toggle-code "`hello`" 2 7)
                    (djot-toggle-mark "{=hello=}" 3 8)
                    (djot-toggle-delete "{-hello-}" 3 8)
                    (djot-toggle-insert "{+hello+}" 3 8)))
      (pcase-let ((`(,fn ,wrapped ,ibeg ,iend) spec))
        (erase-buffer)
        (insert "hello")
        (let ((transient-mark-mode t))
          (push-mark 1 t t)
          (goto-char 6)
          (funcall fn)
          (should (equal (buffer-string) wrapped))
          ;; Selecting the full wrapped span unwraps it.
          (push-mark 1 t t)
          (goto-char (point-max))
          (funcall fn)
          (should (equal (buffer-string) "hello"))
          ;; Re-wrap, then select only the inner text to toggle off.
          (push-mark 1 t t)
          (goto-char 6)
          (funcall fn)
          (push-mark ibeg t t)
          (goto-char iend)
          (funcall fn)
          (should (equal (buffer-string) "hello")))))
    ;; Leading/trailing spaces stay outside non-code delimiters.
    (erase-buffer)
    (insert "  hello  ")
    (let ((transient-mark-mode t))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-toggle-strong)
      (should (equal (buffer-string) "  *hello*  ")))
    ;; Verbatim code chooses a safe backtick fence and pads boundary ticks.
    (erase-buffer)
    (insert "a `x`")
    (let ((transient-mark-mode t))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-toggle-code)
      (should (equal (buffer-string) "``a `x` ``"))
      (should (equal (djot-render-html (buffer-string))
                     "<p><code>a `x`</code></p>\n"))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-toggle-code)
      (should (equal (buffer-string) "a `x`")))
    (erase-buffer)
    (insert "`x` b")
    (let ((transient-mark-mode t))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-toggle-code)
      (should (equal (buffer-string) "`` `x` b``"))
      (should (equal (djot-render-html (buffer-string))
                     "<p><code>`x` b</code></p>\n"))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-toggle-code)
      (should (equal (buffer-string) "`x` b")))
    ;; Two separate spans in one region are not falsely unwrapped.
    (erase-buffer)
    (insert "*a* and *b*")
    (let ((transient-mark-mode t))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-toggle-strong)
      (should (equal (buffer-string) "**a* and *b**")))
    ;; Without a region: unwrap inside a span, or insert empty markers.
    (erase-buffer)
    (insert "say *bold* now")
    (goto-char 7)
    (djot-toggle-strong)
    (should (equal (buffer-string) "say bold now"))
    (should (= (point) 6))
    (goto-char (point-max))
    (insert " ")
    (djot-toggle-mark)
    (should (equal (buffer-string) "say bold now {==}"))
    (should (= (point) 16))
    ;; Atomic single-step undo and read-only guard.
    (erase-buffer)
    (buffer-enable-undo)
    (insert "word")
    (undo-boundary)
    (let ((transient-mark-mode t))
      (push-mark 1 t t)
      (goto-char 5)
      (djot-toggle-mark)
      (undo-boundary)
      (should (equal (buffer-string) "{=word=}")))
    (undo 1)
    (should (equal (buffer-string) "word"))
    (let ((buffer-read-only t))
      (should-error (djot-toggle-strong) :type 'buffer-read-only))))

(ert-deftest djot-mode-test-insert-templates ()
  "Insert Djot link, footnote and fenced code block templates."
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    ;; Link wrapping, URL update, unwrapping and empty-region templates.
    (insert "click")
    (undo-boundary)
    (let ((transient-mark-mode t))
      (push-mark 1 t t)
      (goto-char 6)
      (djot-insert-link "https://example.org")
      (should (equal (buffer-string) "[click](https://example.org)"))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-insert-link "https://djot.net")
      (should (equal (buffer-string) "[click](https://djot.net)"))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-insert-link "")
      (should (equal (buffer-string) "click"))
      (push-mark 1 t t)
      (goto-char 6)
      (djot-insert-link "")
      (should (equal (buffer-string) "[click]()"))
      (should (= (point) 9)))
    (erase-buffer)
    (djot-insert-link "" "")
    (should (equal (buffer-string) "[]()"))
    (should (= (point) 2))
    (erase-buffer)
    (djot-insert-link "https://example.org" "")
    (should (equal (buffer-string) "[](https://example.org)"))
    (should (= (point) 2))
    ;; Footnotes: unique labels, xref return, narrowing and undo.
    (erase-buffer)
    (insert "Alpha[^1] and beta.\n\n[^1]: First note.\n")
    (undo-boundary)
    (goto-char 1)
    (search-forward "beta")
    (let* ((ref-pos (point))
           (history (list nil))
           (xref-history-storage (lambda () history)))
      (djot-insert-footnote)
      (undo-boundary)
      (should (equal (buffer-string)
                     "Alpha[^1] and beta[^2].\n\n[^1]: First note.\n\n[^2]: "))
      (should (= (point) (point-max)))
      (xref-go-back)
      (should (= (point) (+ ref-pos 4))))
    (undo 1)
    (should (equal (buffer-string)
                   "Alpha[^1] and beta.\n\n[^1]: First note.\n"))
    (goto-char 1)
    (search-forward "beta")
    (djot-insert-footnote "1")
    (should (equal (buffer-string)
                   "Alpha[^1] and beta[^1].\n\n[^1]: First note.\n"))
    (should-error (djot-insert-footnote "bad]id") :type 'user-error)
    ;; Narrowed buffer appends inside narrowing without clobbering outer def.
    (erase-buffer)
    (insert "Body.\n\n[^1]: Outside.\n")
    (save-restriction
      (narrow-to-region 1 7)
      (goto-char 5)
      (djot-insert-footnote)
      (should (equal (buffer-string) "Body[^2].\n\n[^2]: ")))
    ;; Fenced code block template, blockquote prefix, and safe region wrap.
    (erase-buffer)
    (insert "> ")
    (djot-insert-code-block "elisp")
    (should (equal (buffer-string) "> ```elisp\n> \n> ```"))
    (should (= (point) 14))
    (erase-buffer)
    (insert "```djot\nhi\n```\n")
    (undo-boundary)
    (let ((transient-mark-mode t))
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-insert-code-block "djot")
      (undo-boundary)
      (should (equal (buffer-string)
                     "````djot\n```djot\nhi\n```\n````")))
    (undo 1)
    (should (equal (buffer-string) "```djot\nhi\n```\n"))
    (let ((buffer-read-only t))
      (should-error (djot-insert-link "u" "t") :type 'buffer-read-only)
      (should-error (djot-insert-footnote "x") :type 'buffer-read-only)
      (should-error (djot-insert-code-block "py") :type 'buffer-read-only))))

(ert-deftest djot-mode-test-list-indent-and-move ()
  "Indent, dedent and reorder Djot list items across layouts and guards."
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    ;; Indent tight sibling inserts blank line so Djot nests it cleanly.
    (insert "- a\n- b")
    (undo-boundary)
    (goto-char 5)
    (djot-indent-item)
    (undo-boundary)
    (should (equal (buffer-string) "- a\n\n  - b"))
    (should (string-search "<ul>\n<li>\nb" (djot-render-html (buffer-string))))
    ;; Single-step undo reverts both the blank line and the indentation.
    (undo 1)
    (should (equal (buffer-string) "- a\n- b"))
    ;; Re-indent and then dedent back to column 0.
    (goto-char 5)
    (djot-indent-item)
    (djot-dedent-item)
    (should (equal (buffer-string) "- a\n\n- b"))
    (should-error (djot-dedent-item) :type 'user-error)
    ;; Blockquoted list item indent/dedent preserves `>' prefixes.
    (erase-buffer)
    (insert "> - a\n> - b\n")
    (goto-char 7)
    (djot-indent-item)
    (should (equal (buffer-string) "> - a\n>\n>   - b\n"))
    (djot-dedent-item)
    (should (equal (buffer-string) "> - a\n>\n> - b\n"))
    ;; Reordering tight, loose, nested and blockquoted list items.
    (erase-buffer)
    (insert "- a\n  cont\n\n  - sub1\n  - sub2\n- b\n")
    (undo-boundary)
    (goto-char 3)
    (djot-move-down)
    (undo-boundary)
    (should (equal (buffer-string) "- b\n- a\n  cont\n\n  - sub1\n  - sub2\n"))
    (should (eq (char-after) ?a))
    ;; Move inner sublist item up without disturbing outer item.
    (search-forward "sub2")
    (backward-char 2)
    (djot-move-up)
    (undo-boundary)
    (should (equal (buffer-string) "- b\n- a\n  cont\n\n  - sub2\n  - sub1\n"))
    (should (looking-at "b2"))
    ;; Boundary refusal.
    (should-error (djot-move-item-up) :type 'user-error)
    (undo-only 2)
    (should (equal (buffer-string) "- a\n  cont\n\n  - sub1\n  - sub2\n- b\n"))
    ;; Loose list inside blockquote preserves blank quote separators.
    (erase-buffer)
    (insert "> - [ ] one\n>\n> - [x] two\n")
    (goto-char 1)
    (search-forward "two")
    (djot-move-item-up)
    (should (equal (buffer-string) "> - [x] two\n>\n> - [ ] one\n"))
    ;; Same-line nested marker and code blocks are refused safely.
    (erase-buffer)
    (insert "- * inner\n\n```\n- fake\n```\n")
    (goto-char 5)
    (should-error (djot-indent-item) :type 'user-error)
    (goto-char 1)
    (search-forward "fake")
    (should-error (djot-indent-item) :type 'user-error)
    (should-error (djot-move-up) :type 'user-error)
    ;; Read-only guard.
    (erase-buffer)
    (insert "- a\n- b\n")
    (goto-char 5)
    (let ((buffer-read-only t))
      (should-error (djot-indent-item) :type 'buffer-read-only)
      (should-error (djot-move-item-up) :type 'buffer-read-only))))

(ert-deftest djot-mode-test-move-subtree ()
  "Move Djot heading subtrees with children, attributes and separator guards."
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    (insert "{#a}\n# Alpha\n\n## Sub\n\nChild.\n\n{#b}\n# Beta\n\nBody B.")
    (undo-boundary)
    ;; Move Alpha subtree down past Beta, keeping attributes and no-EOF-LF.
    (goto-char 1)
    (search-forward "Alpha")
    (backward-char 2)
    (djot-move-down)
    (undo-boundary)
    (should (equal (buffer-string) (concat "{#b}\n# Beta\n\nBody B.\n\n{#a}\n"
                                           "# Alpha\n\n## Sub\n\nChild.")))
    (should (looking-at "ha"))
    ;; Single-step undo restores the original document.
    (undo 1)
    (should (equal (buffer-string) (concat "{#a}\n# Alpha\n\n## Sub\n\nChild."
                                           "\n\n{#b}\n# Beta\n\nBody B.")))
    ;; Moving from the attribute line of Beta works too.
    (goto-char 1)
    (search-forward "{#b}")
    (beginning-of-line)
    (djot-move-up)
    (should (string-prefix-p "{#b}\n# Beta" (buffer-string)))
    ;; Cannot move past parent or document boundary.
    (should-error (djot-move-subtree-up) :type 'user-error)
    (search-forward "## Sub")
    (should-error (djot-move-subtree-up) :type 'user-error)
    (should-error (djot-move-subtree-down) :type 'user-error)
    ;; Adjacent bodyless heading gets a blank line instead of merging.
    (erase-buffer)
    (insert "# One\n## Sub\n# Two\n")
    (goto-char 1)
    (djot-move-subtree-down)
    (should (equal (buffer-string) "# Two\n\n# One\n## Sub\n"))
    ;; Narrowed restriction refuses moves reaching outside the restriction.
    (erase-buffer)
    (insert "# A\n\nBody A.\n\n# B\n\nBody B.\n")
    (save-restriction
      (narrow-to-region 1 18)
      (goto-char 1)
      (should-error (djot-move-subtree-down) :type 'user-error))
    ;; Read-only guard.
    (let ((buffer-read-only t))
      (goto-char 1)
      (should-error (djot-move-subtree-down) :type 'buffer-read-only))))

(ert-deftest djot-mode-test-move-subtree-joins ()
  "Keep headings at all three joins, including siblings outside the move."
  (dolist (case
           '(("# A\n## A1\n# B\n\nB body\n"
              "# B\n\nB body\n\n# A\n## A1\n")
             ("# A\n\nA body\n\n# B\n## B1\n# C\n"
              "# B\n## B1\n\n# A\n\nA body\n\n# C\n")
             ("# P\n{#a}\n# A\n### A1\n# B\n\nB body"
              "# P\n\n# B\n\nB body\n\n{#a}\n# A\n### A1")
             ("# A\n## A1\n# B\n## B1\n"
              "# B\n## B1\n# A\n## A1\n")
             ("# A\r\n## A1\r\n# B\r\n\r\n|x|\r\n^ cap\r\n"
              "# B\r\n\r\n|x|\r\n^ cap\r\n\r\n# A\r\n## A1\r\n")
             ("# A\n## A1\n# B\n\n|x|\n"
              "# B\n\n|x|\n# A\n## A1\n")
             ("# A\n## A1\n# B\n\n{#unused}\n"
              "# B\n\n{#unused}\n\n# A\n## A1\n")))
    (dolist (up '(nil t))
      (with-temp-buffer
        (insert (car case))
        (djot-mode)
        (buffer-enable-undo)
        (let ((name (if up "B" "A")))
          (goto-char 1)
          (search-forward (concat "# " name))
          (backward-char)
          (if up (djot-move-subtree-up) (djot-move-subtree-down))
          (should (looking-at name)))
        (should (equal (buffer-string) (cadr case)))
        (let ((titles (mapcar #'caddr (djot--headings))))
          (should (equal titles
                         (with-temp-buffer
                           (insert (cadr case))
                           (mapcar #'caddr (djot--headings))))))
        (should (equal (djot-buffer-events) (djot-parse (cadr case))))
        (undo-boundary)
        (undo 1)
        (should (equal (buffer-string) (car case)))))))

(ert-deftest djot-mode-test-move-subtree-unclosed ()
  "Reject moves that would put a heading inside an open container."
  (dolist (doc '("# A\n\n# B\n\n~~~\ncode\n"
                 "# A\n\n# B\n\n::: warning\nbody\n"
                 "  # A\n## A1\n# B\n\n- item\n"
                 "  {.a}\n{#a}\n# A\n## A1\n# B\n\n- item\n"))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (goto-char 1)
      (search-forward "# A")
      (set-buffer-modified-p nil)
      (should-error (djot-move-subtree-down) :type 'user-error)
      (should-not (buffer-modified-p))
      (should (equal (buffer-string) doc)))))

(ert-deftest djot-mode-test-indent-line ()
  "Indent list and blockquote continuations without disturbing other blocks."
  (with-temp-buffer
    (djot-mode)
    (should (eq indent-line-function #'djot--indent-line))
    ;; Bullet, ordered, task and blockquoted list continuations.
    (insert "- first\ncont\n\n1. num\ncont\n\n"
            "- [ ] task\ncont\n\n> - qlist\ncont\n")
    (goto-char 1)
    (search-forward "cont")
    (beginning-of-line)
    (funcall indent-line-function)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   "  cont"))
    (should (= (point) (+ (line-beginning-position) 2)))
    (search-forward "1. num\n")
    (forward-char 2)
    (funcall indent-line-function)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   "   cont"))
    (should (looking-at "nt"))
    (search-forward "- [ ] task\n")
    (funcall indent-line-function)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   "      cont"))
    (search-forward "> - qlist\n")
    (funcall indent-line-function)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   ">   cont"))
    ;; Fresh blank line after list item indents; after double newline does not.
    (erase-buffer)
    (insert "- item\n")
    (goto-char (point-max))
    (funcall indent-line-function)
    (should (equal (buffer-string) "- item\n  "))
    (erase-buffer)
    (insert "- item\n\n")
    (goto-char (point-max))
    (should (eq (funcall indent-line-function) 'noindent))
    (should (equal (buffer-string) "- item\n\n"))
    ;; Blockquote continuations, normalization, nesting and double-RET exit.
    (erase-buffer)
    (insert "> quote\nlazy\n>   wide\n\n> > deep\nlazy\n")
    (goto-char 1)
    (search-forward "lazy")
    (funcall indent-line-function)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   "> lazy"))
    (forward-line 1)
    (funcall indent-line-function)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   "> wide"))
    (search-forward "> > deep\n")
    (funcall indent-line-function)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   "> > lazy"))
    (erase-buffer)
    (insert "> quote\n")
    (goto-char (point-max))
    (funcall indent-line-function)
    (should (equal (buffer-string) "> quote\n> "))
    (insert "\n")
    (should (eq (funcall indent-line-function) 'noindent))
    ;; Plain prose, headings, list markers and code blocks return `noindent'.
    (erase-buffer)
    (insert "# Heading\n\nPlain\nline\n\n- item\n\n  ```el\n  (a)\n  ```\n")
    (dolist (needle '("# Heading" "line" "- item" "(a)"))
      (goto-char 1)
      (search-forward needle)
      (should (eq (funcall indent-line-function) 'noindent)))
    ;; Read-only guard when modification is required.
    (erase-buffer)
    (insert "- item\ncont\n")
    (goto-char 8)
    (let ((buffer-read-only t))
      (should-error (funcall indent-line-function) :type 'buffer-read-only))))

(ert-deftest djot-mode-test-table-align ()
  "Align Djot pipe tables, preserving CJK widths, escapes and attributes."
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    ;; Keybindings on C-c C-t and conditional TAB/S-TAB.
    (should (eq (key-binding (kbd "C-c C-t a")) #'djot-table-align))
    (should (eq (key-binding (kbd "C-c C-t r")) #'djot-table-insert-row))
    (should (eq (key-binding (kbd "C-c C-t R")) #'djot-table-delete-row))
    (should (eq (key-binding (kbd "C-c C-t c")) #'djot-table-insert-column))
    (should (eq (key-binding (kbd "C-c C-t C")) #'djot-table-delete-column))
    (should (eq (key-binding (kbd "C-c C-t n")) #'djot-table-next-cell))
    (should (eq (key-binding (kbd "C-c C-t p")) #'djot-table-previous-cell))
    ;; CJK display width, all 4 alignments, code/escaped pipes, attrs & caption.
    (let ((src (concat "{.tbl}\n"
                       "| 名称 | 数值 | 说明 | 居中 |\n"
                       "|:---|---:|---|:-:|\n"
                       "| 甲 | 100 | `a|b` \\| c | x |\n\n"
                       "^ Table cap\n")))
      (insert src)
      (undo-boundary)
      (let ((html-before (djot-render-html (buffer-string))))
        (goto-char 1)
        (search-forward "10")
        (djot-table-align)
        (undo-boundary)
        (should (equal (djot-render-html (buffer-string)) html-before))
        (should (looking-at "0"))
        (should
         (equal (buffer-string)
                (concat "{.tbl}\n"
                        "| 名称 | 数值 | 说明       | 居中 |\n"
                        "|:-----|-----:|------------|:----:|\n"
                        "| 甲   |  100 | `a|b` \\| c |  x   |\n\n"
                        "^ Table cap\n")))
        ;; Single-step undo restores exact unaligned text.
        (undo 1)
        (should (equal (buffer-string) src))))
    ;; Ragged rows and blockquote prefix are normalized cleanly.
    (erase-buffer)
    (insert "> | a | b |\n> |---|\n> | 1 |\n")
    (goto-char 5)
    (djot-table-align)
    (should (equal (buffer-string)
                   "> | a | b |\n> |---|---|\n> | 1 |   |\n"))
    ;; Escaped trailing space stays valid and semantically unchanged.
    (erase-buffer)
    (insert "| long | x |\n|---|---|\n| a\\  | y |\n")
    (let ((html-before (djot-render-html (buffer-string))))
      (goto-char 3)
      (djot-table-align)
      (should (equal (djot-render-html (buffer-string)) html-before)))
    ;; Refuses outside tables and in read-only buffers.
    (erase-buffer)
    (insert "```\n| a | b |\n```\n")
    (goto-char 7)
    (should-error (djot-table-align) :type 'user-error)
    (erase-buffer)
    (insert "| a | b |\n")
    (goto-char 3)
    (let ((buffer-read-only t))
      (should-error (djot-table-align) :type 'buffer-read-only))))

(ert-deftest djot-mode-test-table-caption-boundaries ()
  "A pipe in a caption or an attribute value cannot be a table row."
  (let ((attrs "{.t\n  title=\"a\n  |attr|xx|\n  b\"}\n")
        (cap "^ title\n|x|y|\n"))
    (dolist (cmd '(djot-table-align djot-table-next-cell))
      (with-temp-buffer
        (insert attrs "|a|b|\n" cap)
        (djot-mode)
        (goto-char 1)
        (search-forward "|a|")
        (backward-char 2)
        (let ((html (djot-render-html (buffer-string))))
          (should (eq (key-binding (kbd "TAB")) #'djot-table-next-cell))
          (funcall cmd)
          (should (equal (buffer-string) (concat attrs "| a | b |\n" cap)))
          (should (equal (djot-render-html (buffer-string)) html))
          (when (eq cmd 'djot-table-next-cell) (should (looking-at "b")))
          (djot-table-align)
          (should (equal (buffer-string) (concat attrs "| a | b |\n" cap))))
        (dolist (needle '("|attr" "|x"))
          (goto-char 1)
          (search-forward needle)
          (should-not (eq (key-binding (kbd "TAB")) #'djot-table-next-cell))
          (should-error (djot-table-delete-row) :type 'user-error))))
    (with-temp-buffer
      (insert "|a|b|\n" cap)
      (djot-mode)
      (goto-char 2)
      (should-error (djot-table-delete-row) :type 'user-error)
      (should (equal (buffer-string) (concat "|a|b|\n" cap)))
      (djot-table-next-cell)
      (djot-table-next-cell)
      (should (equal (buffer-string) (concat "| a | b |\n|   |   |\n" cap)))
      (goto-char 3)
      (djot-table-delete-row)
      (should (equal (buffer-string) (concat "|   |   |\n" cap))))
    (with-temp-buffer
      (insert "|a|b|\n|--|--|\n" cap)
      (djot-mode)
      (goto-char 2)
      (should-error (djot-table-delete-row) :type 'user-error)
      (save-restriction
        (narrow-to-region 1 7)
        (should-error (djot-table-align) :type 'user-error))
      (should (equal (buffer-string) (concat "|a|b|\n|--|--|\n" cap))))))

(ert-deftest djot-mode-test-table-caption-operations ()
  "Keep the caption, row prefixes and alignment attached to the table."
  (with-temp-buffer
    (let ((cap "> {.caption}\n> ^ title\n> |x|y|\n"))
      (insert "> |a|b|\n> |:--|--:|\n> |c|d|\n> |e|f|\n" cap)
      (djot-mode)
      (goto-char 1)
      (search-forward "|c")
      (djot-table-move-row-down)
      (djot-table-move-column-right)
      (djot-table-insert-column)
      (djot-table-delete-column)
      (djot-table-insert-row)
      (djot-table-delete-row)
      (should (equal (buffer-string)
                     (concat "> | b | a |\n> |--:|:--|\n"
                             "> | f | e |\n> | d | c |\n" cap)))
      (should (equal (djot-buffer-events) (djot-parse (buffer-string))))))
  (with-temp-buffer
    (insert "- |a|b|\r\n  |c|d|\r\n  ^ title\r\n  |x|y|")
    (djot-mode)
    (goto-char 1)
    (should-not (eq (key-binding (kbd "TAB")) #'djot-table-next-cell))
    (search-forward "|a")
    (should (eq (key-binding (kbd "TAB")) #'djot-table-next-cell))
    (search-forward "|c")
    (backward-char)
    (djot-table-move-row-up)
    (should (looking-at "c"))
    (should (equal (buffer-string)
                   "- | c | d |\r\n  | a | b |\r\n  ^ title\r\n  |x|y|"))
    (djot-table-delete-row)
    (should (equal (buffer-string) "- | a | b |\r\n  ^ title\r\n  |x|y|"))))

(ert-deftest djot-mode-test-table-navigation ()
  "Navigate Djot table cells with TAB/S-TAB without hijacking other blocks."
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    (insert "Prose\n\n"
            "| a | bb |\n"
            "|---|---|\n"
            "| 1 | 2 |\n\n"
            "^ Cap\n\n"
            "```\n| code | pipe |\n```\n")
    (undo-boundary)
    ;; Outside table rows, TAB stays `indent-for-tab-command' and S-TAB cycles.
    (dolist (needle '("Prose" "^ Cap" "| code"))
      (goto-char 1)
      (search-forward needle)
      (should (eq (key-binding (kbd "TAB")) #'indent-for-tab-command))
      (should (eq (key-binding (kbd "<backtab>")) #'djot-global-cycle)))
    ;; On a table row, TAB and S-TAB bind to cell navigation.
    (goto-char 1)
    (search-forward "| a")
    (should (eq (key-binding (kbd "TAB")) #'djot-table-next-cell))
    (should (eq (key-binding (kbd "<backtab>")) #'djot-table-previous-cell))
    ;; TAB aligns, skips separator row, and appends a row past the last cell.
    (djot-table-next-cell)
    (should (looking-at "bb"))
    (djot-table-next-cell)
    (should (looking-at "1"))
    (djot-table-next-cell)
    (should (looking-at "2"))
    (undo-boundary)
    (djot-table-next-cell)
    (undo-boundary)
    (should (string-search "| 1 | 2  |\n|   |    |\n\n^ Cap" (buffer-string)))
    ;; S-TAB walks backward, skipping separator row, and stops at first cell.
    (djot-table-previous-cell)
    (should (looking-at "2"))
    (djot-table-previous-cell)
    (should (looking-at "1"))
    (djot-table-previous-cell)
    (should (looking-at "bb"))
    (djot-table-previous-cell)
    (should (looking-at "a"))
    (should-error (djot-table-previous-cell) :type 'user-error)
    ;; Single-step undo removes the auto-appended row.
    (undo 1)
    (should-not (string-search "|   |    |" (buffer-string)))
    ;; Read-only buffer still allows cell navigation without editing.
    (let ((buffer-read-only t))
      (goto-char 1)
      (search-forward "| a")
      (djot-table-next-cell)
      (should (looking-at "bb"))
      (djot-table-next-cell)
      (should (looking-at "1"))
      (djot-table-next-cell)
      (should (looking-at "2"))
      (should-error (djot-table-next-cell) :type 'user-error))))

(ert-deftest djot-mode-test-table-rows-and-columns ()
  "Insert and delete rows and columns in Djot pipe tables."
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    (insert "> | A | B |\n> |:---|---:|\n> | 1 | 22 |\n")
    (undo-boundary)
    ;; Insert row below, then above with prefix arg.
    (goto-char 1)
    (search-forward "1")
    (djot-table-insert-row)
    (undo-boundary)
    (should (equal (buffer-string)
                   (concat "> | A |  B |\n"
                           "> |:--|---:|\n"
                           "> | 1 | 22 |\n"
                           "> |   |    |\n")))
    (djot-table-insert-row t)
    (should (equal (buffer-string)
                   (concat "> | A |  B |\n"
                           "> |:--|---:|\n"
                           "> | 1 | 22 |\n"
                           "> |   |    |\n"
                           "> |   |    |\n")))
    ;; Delete the two blank rows and verify alignment shrinks cleanly.
    (djot-table-delete-row)
    (djot-table-delete-row)
    (should (equal (buffer-string)
                   "> | A |  B |\n> |:--|---:|\n> | 1 | 22 |\n"))
    ;; Insert column right, then left with prefix arg, then delete column.
    (goto-char 1)
    (search-forward "A")
    (djot-table-insert-column)
    (should (equal (buffer-string)
                   (concat "> | A |   |  B |\n"
                           "> |:--|---|---:|\n"
                           "> | 1 |   | 22 |\n")))
    (djot-table-insert-column t)
    (should (equal (buffer-string)
                   (concat "> | A |   |   |  B |\n"
                           "> |:--|---|---|---:|\n"
                           "> | 1 |   |   | 22 |\n")))
    (djot-table-delete-column)
    (djot-table-delete-column)
    (should (equal (buffer-string)
                   "> | A |  B |\n> |:--|---:|\n> | 1 | 22 |\n"))
    ;; Deleting last remaining row or column is refused.
    (erase-buffer)
    (insert "| only |\n")
    (goto-char 3)
    (should-error (djot-table-delete-row) :type 'user-error)
    (should-error (djot-table-delete-column) :type 'user-error)
    ;; Read-only guard.
    (erase-buffer)
    (insert "| a | b |\n| 1 | 2 |\n")
    (goto-char 3)
    (let ((buffer-read-only t))
      (should-error (djot-table-insert-row) :type 'buffer-read-only)
      (should-error (djot-table-delete-row) :type 'buffer-read-only)
      (should-error (djot-table-insert-column) :type 'buffer-read-only)
      (should-error (djot-table-delete-column) :type 'buffer-read-only))))

(ert-deftest djot-mode-test-src-edit-roundtrip ()
  "Edit Djot code and raw blocks in dedicated language buffers."
  (let ((src (generate-new-buffer " *djot-m5-src*")))
    (unwind-protect
        (with-current-buffer src
          (djot-mode)
          (buffer-enable-undo)
          (should (eq (key-binding (kbd "C-c '")) #'djot-edit-code-block))
          ;; Top-level elisp block: save, edit again, exit, single-step undo.
          (insert "{.demo}\n```elisp\n(setq x 1)\n```\n")
          (undo-boundary)
          (goto-char 1)
          (search-forward "x ")
          (djot-edit-code-block)
          (let ((edit-buf (current-buffer)))
            (should (derived-mode-p 'emacs-lisp-mode))
            (should djot-src-edit-mode)
            (should (eq (key-binding (kbd "C-c '")) #'djot-src-edit-exit))
            (should (eq (key-binding (kbd "C-c C-c")) #'djot-src-edit-exit))
            (should (eq (key-binding (kbd "C-c C-k")) #'djot-src-edit-abort))
            (should (eq (key-binding (kbd "C-x C-s")) #'djot-src-edit-save))
            (should (equal (buffer-string) "(setq x 1)\n"))
            (should (looking-at "1"))
            ;; Re-entering on the same block reuses the existing edit buffer.
            (with-current-buffer src
              (djot-edit-code-block)
              (should (eq (current-buffer) edit-buf)))
            (delete-char 1)
            (insert "2")
            (djot-src-edit-save)
            (should (buffer-live-p edit-buf))
            (should-not (buffer-modified-p edit-buf))
            (with-current-buffer src
              (should (equal (buffer-string)
                             "{.demo}\n```elisp\n(setq x 2)\n```\n")))
            (goto-char (point-max))
            (insert "(+ x 3)\n")
            (djot-src-edit-exit)
            (should-not (buffer-live-p edit-buf)))
          (should (eq (current-buffer) src))
          (should-not djot--src-edit-sessions)
          (should (equal (buffer-string)
                         "{.demo}\n```elisp\n(setq x 2)\n(+ x 3)\n```\n"))
          ;; Blockquoted and indented block restores `>' and indent cleanly.
          (erase-buffer)
          (insert "> - item\n>\n>   ```python\n"
                  ">   def f():\n>       return 1\n>\n>   f()\n>   ```\n")
          (undo-boundary)
          (goto-char 1)
          (search-forward "return")
          (djot-edit-code-block)
          (should (equal (buffer-string) "def f():\n    return 1\n\nf()\n"))
          (goto-char (point-min))
          (search-forward "1")
          (replace-match "42")
          (djot-src-edit-exit)
          (undo-boundary)
          (should (equal (buffer-string)
                         (concat "> - item\n>\n>   ```python\n"
                                 ">   def f():\n>       return 42\n>\n"
                                 ">   f()\n>   ```\n")))
          (undo 1)
          (should (string-search "return 1" (buffer-string)))
          ;; Empty block and raw HTML block work, and inner fences widen safely.
          (erase-buffer)
          (insert "```djot\n```\n\n```=html\n<b>hi</b>\n```\n")
          (goto-char 1)
          (djot-edit-code-block)
          (should (equal (buffer-string) ""))
          (insert "```py\n1\n```\n")
          (djot-src-edit-exit)
          (should (string-prefix-p "````djot\n```py\n1\n```\n````\n"
                                   (buffer-string)))
          (goto-char 1)
          (search-forward "<b>")
          (djot-edit-code-block)
          (should (derived-mode-p 'html-mode))
          (goto-char (point-min))
          (search-forward "hi")
          (replace-match "ok")
          (djot-src-edit-exit)
          (should (string-search "```=html\n<b>ok</b>\n```\n" (buffer-string)))
          ;; Unclosed fence at EOF without trailing newline.
          (erase-buffer)
          (insert "```elisp")
          (goto-char 3)
          (djot-edit-code-block)
          (insert "(+ 1 2)")
          (djot-src-edit-exit)
          (should (equal (buffer-string) "```elisp\n(+ 1 2)")))
      (when (buffer-live-p src)
        (with-current-buffer src
          (dolist (s (copy-sequence djot--src-edit-sessions))
            (when (buffer-live-p (djot--src-session-edit-buf s))
              (kill-buffer (djot--src-session-edit-buf s)))))
        (kill-buffer src)))))

(ert-deftest djot-mode-test-src-edit-narrowed ()
  "Write the whole edit buffer while respecting the source restriction."
  (dolist (save '(nil t))
    (with-temp-buffer
      (let ((src (current-buffer))
            (doc "```\none\ntwo\nthree\n```\n"))
        (insert doc)
        (djot-mode)
        (buffer-enable-undo)
        (goto-char 1)
        (search-forward "two")
        (djot-edit-code-block)
        (unwind-protect
            (progn
              (narrow-to-region 5 9)
              (let ((tick (buffer-chars-modified-tick src)))
                (djot-src-edit-save)
                (should (= tick (buffer-chars-modified-tick src))))
              (goto-char 5)
              (insert "x")
              (when save
                (djot-src-edit-save)
                (should (equal (buffer-string) "xtwo\n"))
                (should-not (buffer-modified-p))
                (with-current-buffer src
                  (should (equal (buffer-string)
                                 "```\none\nxtwo\nthree\n```\n"))))
              (djot-src-edit-exit)
              (should (eq (current-buffer) src))
              (should (equal (buffer-string) "```\none\nxtwo\nthree\n```\n"))
              (should (looking-at "two"))
              (undo-boundary)
              (undo 1)
              (should (equal (buffer-string) doc)))
          (when djot--src-edit-session (djot-src-edit-abort))))))
  (with-temp-buffer
    (let ((src (current-buffer)))
      (insert "```\none\ntwo\n```\n")
      (djot-mode)
      (goto-char 5)
      (save-restriction
        (narrow-to-region 1 9)
        (should-error (djot-edit-code-block) :type 'user-error))
      (djot-edit-code-block)
      (unwind-protect
          (progn
            (insert "edited ")
            (with-current-buffer src (narrow-to-region 1 14))
            (should-error (djot-src-edit-exit) :type 'user-error)
            (should (equal (buffer-string) "edited one\ntwo\n")))
        (djot-src-edit-abort))
      (should (buffer-narrowed-p))
      (widen)
      (should (equal (buffer-string) "```\none\ntwo\n```\n")))))

(ert-deftest djot-mode-test-src-edit-continuations ()
  "Keep list markers on the opener and preserve untouched source text."
  (dolist (pair '(("- ```\n  alpha\n  beta\n  ```\n" "  ")
                  ("12. ```\n    alpha\n    beta\n    ```" "    ")
                  ("> - ```\n>   alpha\n>   beta\n>   ```\n" ">   ")
                  ("- > ```\n  > alpha\n  > beta\n  > ```\n" "  > ")
                  ("x[^中>]\n\n[^中>]: ```\n       alpha\n       beta\n  ```"
                   "       ")))
    (with-temp-buffer
      (insert (car pair))
      (djot-mode)
      (set-buffer-modified-p nil)
      (goto-char 1)
      (search-forward "alpha")
      (djot-edit-code-block)
      (should (equal (buffer-string) "alpha\nbeta\n"))
      (djot-src-edit-exit)
      (should-not (buffer-modified-p))
      (should (equal (buffer-string) (car pair)))
      (djot-edit-code-block)
      (goto-char (point-max))
      (insert "\ngamma\n")
      (djot-src-edit-exit)
      (let* ((prefix (cadr pair))
             (extra (concat "beta\n" (string-trim-right prefix)
                            "\n" prefix "gamma")))
        (should (equal (buffer-string)
                       (string-replace "beta" extra (car pair)))))
      (should (member '(str "alpha\nbeta\n\ngamma\n") (djot-buffer-events))))))

(ert-deftest djot-mode-test-src-edit-fence-collisions ()
  "Widen only for real closers, including in an unclosed code block."
  (dolist (suffix '("" "`````\n"))
    (with-temp-buffer
      (insert "```elisp\n``` more\n(+ 1 2)\n" suffix)
      (djot-mode)
      (set-buffer-modified-p nil)
      (goto-char 1)
      (djot-edit-code-block)
      (djot-src-edit-save)
      (with-current-buffer (djot--src-session-source djot--src-edit-session)
        (should-not (buffer-modified-p)))
      (goto-char (point-max))
      (insert "end\n")
      (djot-src-edit-save)
      (with-current-buffer (djot--src-session-source djot--src-edit-session)
        (should (string-prefix-p "```elisp\n" (buffer-string))))
      (insert "  ``` \t\ntail\n")
      (djot-src-edit-save)
      (insert "last\n")
      (djot-src-edit-exit)
      (should (equal (buffer-string)
                     (concat "````elisp\n``` more\n(+ 1 2)\nend\n"
                             "  ``` \t\ntail\nlast\n" suffix)))
      (should (equal (djot-buffer-events) (djot-parse (buffer-string))))))
  (with-temp-buffer
    (insert "~~~\nx\n~~~\n")
    (djot-mode)
    (goto-char 1)
    (djot-edit-code-block)
    (erase-buffer)
    (insert "~~~\r")
    (djot-src-edit-exit)
    (should (equal (buffer-string) "~~~~\n~~~\n~~~~\n")))
  (with-temp-buffer
    (insert "  ```\n a\n  ```\n")
    (djot-mode)
    (goto-char 3)
    (set-buffer-modified-p nil)
    (djot-edit-code-block)
    (djot-src-edit-exit)
    (should-not (buffer-modified-p))
    (should (equal (buffer-string) "  ```\n a\n  ```\n"))))

(ert-deftest djot-mode-test-src-edit-open-end ()
  "Include a body's line break without consuming the following block."
  (dolist (case '(("- ~~~\n- next\n" "" "- ~~~\n  new\n- next\n")
                  ("> ~~~\r\n> a  \r\nout\n" "a  \n"
                   "> ~~~\r\n> a  \r\n> new\r\nout\n")
                  ("- ~~~\n  a\n\n- b" "a\n\n" "- ~~~\n  a\n\n  new\n- b")
                  ("~~~\na\r" "a\r" "~~~\na\rnew")))
    (with-temp-buffer
      (insert (car case))
      (djot-mode)
      (goto-char 1)
      (search-forward "~~")
      (djot-edit-code-block)
      (should (equal (buffer-string) (cadr case)))
      (goto-char (point-max))
      (insert "new")
      (djot-src-edit-exit)
      (should (equal (buffer-string) (caddr case))))))

(ert-deftest djot-mode-test-src-edit-guards-and-cleanup ()
  "Verify abort, concurrent edit guard, mode cleanup and read-only checks."
  (let ((src (generate-new-buffer " *djot-m5-guard*")))
    (unwind-protect
        (with-current-buffer src
          (djot-mode)
          (insert "Plain text\n\n```elisp\n(+ 1 2)\n```\n")
          ;; Refuses outside a code block.
          (goto-char 1)
          (should-error (djot-edit-code-block) :type 'user-error)
          ;; Abort discards edits and cleans up overlay & session.
          (search-forward "(+ 1 2)")
          (djot-edit-code-block)
          (let ((edit-buf (current-buffer)))
            (insert "; discarded\n")
            (djot-src-edit-abort)
            (should-not (buffer-live-p edit-buf)))
          (should (eq (current-buffer) src))
          (should-not djot--src-edit-sessions)
          (should (null (overlays-in (point-min) (point-max))))
          (should (equal (buffer-string)
                         "Plain text\n\n```elisp\n(+ 1 2)\n```\n"))
          ;; Concurrent edit to source rejects write-back without losing work.
          (goto-char 1)
          (search-forward "(+ 1 2)")
          (djot-edit-code-block)
          (let ((edit-buf (current-buffer)))
            (insert "; kept\n")
            (with-current-buffer src
              (goto-char 1)
              (insert "!"))
            (should-error (djot-src-edit-exit) :type 'user-error)
            (should (buffer-live-p edit-buf))
            (kill-buffer edit-buf))
          (with-current-buffer src
            (should-not djot--src-edit-sessions)
            (should (null (overlays-in (point-min) (point-max))))
            ;; Switching major mode detaches active sessions and overlays.
            (goto-char 1)
            (search-forward "(+ 1 2)")
            (djot-edit-code-block)
            (let ((edit-buf (current-buffer)))
              (with-current-buffer src
                (should (= (length djot--src-edit-sessions) 1))
                (text-mode)
                (should-not djot--src-edit-sessions)
                (should (null (overlays-in (point-min) (point-max)))))
              (with-current-buffer edit-buf
                (should-error (djot-src-edit-save) :type 'user-error))
              (kill-buffer edit-buf))
            ;; Read-only guard.
            (set-buffer src)
            (djot-mode)
            (goto-char 1)
            (search-forward "(+ 1 2)")
            (let ((buffer-read-only t))
              (should-error (djot-edit-code-block) :type 'buffer-read-only))))
      (when (buffer-live-p src)
        (with-current-buffer src
          (dolist (s (copy-sequence djot--src-edit-sessions))
            (when (buffer-live-p (djot--src-session-edit-buf s))
              (kill-buffer (djot--src-session-edit-buf s)))))
        (kill-buffer src)))))

(ert-deftest djot-mode-test-code-fence-local-repaint ()
  "Editing a code fence language stays local and reuses other blocks' cache."
  (with-temp-buffer
    (insert "intro\n\n"
            "```\n(defun first () 1)\n```\n\n"
            "middle\n\n"
            "> ~~~elisp\n> (defun second () \"keep\")\n> ~~~\n")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (font-lock-ensure)
          (let* ((src (current-buffer))
                 (index (djot-mt--index))
                 (first-beg (save-excursion
                              (goto-char 1)
                              (search-forward "```\n")
                              (match-beginning 0)))
                 (first-end (save-excursion
                              (goto-char first-beg)
                              (forward-line 3)
                              (point)))
                 (rebuilds 0)
                 (fontify-calls 0)
                 (count-rebuild
                  (lambda (&rest _)
                    (when (eq (current-buffer) src)
                      (setq rebuilds (1+ rebuilds)))))
                 (count-fontify
                  (lambda (&rest _)
                    (when (eq (current-buffer) src)
                      (setq fontify-calls (1+ fontify-calls))))))
            (unwind-protect
                (progn
                  (advice-add 'djot--edit-rebuild :before count-rebuild)
                  (advice-add 'djot--code-block-fontify-runs :before
                              count-fontify)
                  ;; 1. Typing language on the opener stays local in both
                  ;; incremental parsing and provisional JIT damage.
                  (goto-char (+ first-beg 3))
                  (insert "elisp")
                  (let* ((beg (+ first-beg 3))
                         (end (point))
                         (bounds (cons first-beg (+ first-end 5))))
                    (should (equal bounds
                                   (djot--edit-provisional-damage beg end)))
                    (should (equal bounds
                                   (djot--font-lock-after-change beg end 0))))
                  (font-lock-ensure)
                  (should (= rebuilds 0))
                  (should (eq index (djot-mt--index)))
                  ;; Only the newly-tagged first block needed fontification.
                  (should (= fontify-calls 1))
                  (should (equal (djot-mode-test--face "defun first")
                                 '(font-lock-keyword-face djot-code-block)))
                  (should (equal (djot-mode-test--faces)
                                 (djot-mode-test--fresh-faces)))
                  ;; 2. Full repaint after shifting offsets elsewhere reuses
                  ;; cached relative runs for unchanged blocks (incl. quoted).
                  (goto-char 1)
                  (insert "lead ")
                  (font-lock-unfontify-region (point-min) (point-max))
                  (font-lock-ensure)
                  (should (= fontify-calls 1))
                  (should (equal (djot-mode-test--faces)
                                 (djot-mode-test--fresh-faces)))
                  ;; 3. Safe body edit stays local; early closer or broken
                  ;; opener falls back conservatively to nil provisional damage.
                  (goto-char 1)
                  (search-forward "first")
                  (insert "2")
                  (should (consp (djot--edit-provisional-damage
                                  (1- (point)) (point))))
                  (font-lock-ensure)
                  (should (= rebuilds 0))
                  (goto-char 1)
                  (search-forward "first2 () 1)\n")
                  (insert "```\n")
                  (should-not (djot--edit-provisional-damage
                               (- (point) 4) (point)))
                  (font-lock-ensure)
                  (should (> rebuilds 0))
                  (should (equal (djot-mode-test--faces)
                                 (djot-mode-test--fresh-faces))))
              (advice-remove 'djot--edit-rebuild count-rebuild)
              (advice-remove 'djot--code-block-fontify-runs count-fontify))))
      (font-lock-mode -1))))

(defun djot-mode-test--hidden-p (needle)
  "Return non-nil if NEEDLE in the current buffer is hidden by `djot-fold'."
  (save-excursion
    (goto-char (point-min))
    (search-forward needle)
    (eq (get-char-property (match-beginning 0) 'invisible) 'djot-fold)))

(ert-deftest djot-mode-test-native-folding-headings ()
  "Cycle heading folds, reveal on jumps/edits/isearch, and clean up on exit."
  (with-temp-buffer
    (insert "# Root\n\n"
            "Intro [jump](#leaf).\n\n"
            "### Skipped\n\n"
            "Skip body.\n\n"
            "#### Deep\n\n"
            "Deep body.\n\n"
            "{#leaf}\n"
            "## Direct\n\n"
            "Direct body.\n\n"
            "{#peer}\n"
            "# Peer\n\n"
            "Peer [jump](#leaf) body.\n")
    (djot-mode)
    (should (member '(djot-fold . t) buffer-invisibility-spec))
    ;; On Root heading, TAB binds to `djot-cycle'.
    (goto-char 1)
    (should (eq (key-binding (kbd "TAB")) #'djot-cycle))
    ;; 1. FOLDED: hides Root body and children, keeps Peer attribute & heading.
    (djot-cycle)
    (should-not (djot-mode-test--hidden-p "# Root"))
    (should (djot-mode-test--hidden-p "Intro"))
    (should (djot-mode-test--hidden-p "### Skipped"))
    (should (djot-mode-test--hidden-p "## Direct"))
    (should-not (djot-mode-test--hidden-p "{#peer}"))
    (should-not (djot-mode-test--hidden-p "# Peer"))
    ;; 2. CHILDREN: shows direct children (Skipped and Direct), hides bodies.
    (djot-cycle)
    (should-not (djot-mode-test--hidden-p "Intro"))
    (should-not (djot-mode-test--hidden-p "### Skipped"))
    (should (djot-mode-test--hidden-p "Skip body"))
    (should (djot-mode-test--hidden-p "#### Deep"))
    (should-not (djot-mode-test--hidden-p "## Direct"))
    (should (djot-mode-test--hidden-p "Direct body"))
    ;; 3. SUBTREE: expands everything inside Root.
    (djot-cycle)
    (should-not (djot-mode-test--hidden-p "Skip body"))
    (should-not (djot-mode-test--hidden-p "Deep body"))
    (should-not (djot-mode-test--hidden-p "Direct body"))
    ;; Leaf heading toggles FOLDED -> SUBTREE directly.
    (goto-char 1)
    (search-forward "# Peer")
    (djot-cycle)
    (should (djot-mode-test--hidden-p "Peer [jump"))
    (djot-cycle)
    (should-not (djot-mode-test--hidden-p "Peer [jump"))
    ;; isearch temporary reveal/re-hide and permanent open callbacks.
    (djot-cycle)
    (let ((ov (car (djot--fold-overlays-in (point-min) (point-max)))))
      (should ov)
      (funcall (overlay-get ov 'isearch-open-invisible-temporary) ov nil)
      (should-not (djot-mode-test--hidden-p "Peer [jump"))
      (funcall (overlay-get ov 'isearch-open-invisible-temporary) ov t)
      (should (djot-mode-test--hidden-p "Peer [jump"))
      (funcall (overlay-get ov 'isearch-open-invisible) ov)
      (should-not (djot-mode-test--hidden-p "Peer [jump")))
    ;; Following a link into a folded subtree reveals the target heading.
    (goto-char 1)
    (djot-cycle)
    (should (djot-mode-test--hidden-p "## Direct"))
    (goto-char 1)
    (search-forward "Peer [jump")
    (djot-follow-link)
    (should-not (djot-mode-test--hidden-p "## Direct"))
    ;; Demoting and moving a folded subtree reveals affected folds.
    (goto-char 1)
    (djot-cycle)
    (should (djot-mode-test--hidden-p "Intro"))
    (djot-demote-heading)
    (should-not (djot-mode-test--hidden-p "Intro"))
    (djot-promote-heading)
    (goto-char 1)
    (djot-cycle)
    (should (djot-mode-test--hidden-p "Intro"))
    (djot-move-subtree-down)
    (should-not (djot-mode-test--hidden-p "Intro"))
    ;; Narrowing respects accessible bounds.
    (goto-char 1)
    (let ((p-beg (save-excursion (search-forward "# Peer")
                                 (line-beginning-position)))
          (p-end (save-excursion (search-forward "Peer [jump](#leaf) body.\n")
                                 (point))))
      (save-restriction
        (narrow-to-region p-beg p-end)
        (goto-char (point-min))
        (djot-cycle)
        (should (djot-mode-test--hidden-p "Peer [jump")))
      (should-not (djot-mode-test--hidden-p "Intro")))
    ;; Leaving djot-mode cleans folds and invisibility spec.
    (text-mode)
    (should-not (djot--fold-overlays-in (point-min) (point-max)))
    (should-not (and (listp buffer-invisibility-spec)
                     (member '(djot-fold . t) buffer-invisibility-spec)))))

(ert-deftest djot-mode-test-native-folding-blocks-and-global ()
  "Fold blocks on opener lines and cycle global visibility with S-TAB."
  (with-temp-buffer
    (insert "Plain prose.\n\n"
            "```elisp\n(defun f () 1)\n```\n\n"
            "::: note\nInside div.\n:::\n\n"
            "> ```elisp\n> (+ 1 2)\n> ```\n> After quote.\n\n"
            "- item one\n  cont line\n\n- single item\n\n"
            "[^fn]: first line\n  second line\n")
    (djot-mode)
    ;; Prose and single-line list item keep `indent-for-tab-command'.
    (dolist (needle '("Plain prose" "- single item"))
      (goto-char 1)
      (search-forward needle)
      (should (eq (key-binding (kbd "TAB")) #'indent-for-tab-command)))
    ;; Fenced code block, div, nested code inside quote, multi-line list
    ;; item (keeping blank separator visible) and footnote definition fold.
    (dolist (spec '(("```elisp" "(defun f () 1)" "::: note")
                    ("::: note" "Inside div." "> ```elisp")
                    ("> ```elisp" "(+ 1 2)" "After quote.")
                    ("- item one" "cont line" "- single item")
                    ("[^fn]:" "second line" nil)))
      (goto-char 1)
      (search-forward (car spec))
      (should (eq (key-binding (kbd "TAB")) #'djot-cycle))
      (djot-cycle)
      (should (djot-mode-test--hidden-p (nth 1 spec)))
      (when (nth 2 spec)
        (should-not (djot-mode-test--hidden-p (nth 2 spec))))
      (djot-cycle)
      (should-not (djot-mode-test--hidden-p (nth 1 spec))))
    ;; Global cycle on a heading-less document folds/unfolds top-level blocks.
    (djot-global-cycle)
    (should (djot-mode-test--hidden-p "(defun f () 1)"))
    (should (djot-mode-test--hidden-p "Inside div."))
    (djot-global-cycle)
    (should-not (djot-mode-test--hidden-p "(defun f () 1)"))
    (should-not (djot-mode-test--hidden-p "Inside div.")))
  ;; Cycle multiple heading levels through OVERVIEW -> CONTENTS -> ALL.
  (with-temp-buffer
    (insert "# One\n\nBody 1.\n\n## Sub\n\nBody sub.\n\n# Two\n\nBody 2.\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle '(4))
    (should (djot-mode-test--hidden-p "Body 1."))
    (should (djot-mode-test--hidden-p "## Sub"))
    (should (djot-mode-test--hidden-p "Body 2."))
    (djot-global-cycle)
    (should (djot-mode-test--hidden-p "Body 1."))
    (should-not (djot-mode-test--hidden-p "## Sub"))
    (should (djot-mode-test--hidden-p "Body sub."))
    (should (djot-mode-test--hidden-p "Body 2."))
    (djot-global-cycle)
    (should-not (djot-mode-test--hidden-p "Body 1."))
    (should-not (djot-mode-test--hidden-p "Body sub."))
    (should-not (djot-mode-test--hidden-p "Body 2."))
    ;; Single-level headings skip duplicate CONTENTS straight to SHOW ALL.
    (erase-buffer)
    (insert "# A\n\nAlpha.\n\n# B\n\nBeta.\n")
    (djot-global-cycle)
    (should (djot-mode-test--hidden-p "Alpha."))
    (djot-global-cycle)
    (should-not (djot-mode-test--hidden-p "Alpha."))
    ;; `djot-fold-show-all' clears partial folds.
    (goto-char 1)
    (djot-cycle)
    (should (djot-mode-test--hidden-p "Alpha."))
    (djot-fold-show-all)
    (should-not (djot-mode-test--hidden-p "Alpha."))))

(ert-deftest djot-mode-test-org-dwim-bindings ()
  "Support Org-aligned C-c C-c, M-<left>/<right> and M-RET without conflicts."
  (let (word-left word-right)
    (with-temp-buffer
      (text-mode)
      (setq word-left (key-binding (kbd "M-<left>"))
            word-right (key-binding (kbd "M-<right>"))))
    (with-temp-buffer
      (insert "Plain prose.\n\n"
              "## Heading\n\n"
              "- [ ] task\n\n"
              "|a|bb|\n"
              "|---|---|\n"
              "|1|2|\n")
      (djot-mode)
      ;; In prose, M-<left>/<right> keep text-mode word motion.
      (goto-char 1)
      (search-forward "Plain")
      (should (eq (key-binding (kbd "M-<left>")) word-left))
      (should (eq (key-binding (kbd "M-<right>")) word-right))
      ;; M-<left>/<right> change levels and M-RET inserts a sibling.
      (goto-char 1)
      (search-forward "## Heading")
      (should (eq (key-binding (kbd "M-<left>")) #'djot-promote-or-dedent))
      (should (eq (key-binding (kbd "M-<right>")) #'djot-demote-or-indent))
      (djot-demote-or-indent)
      (should (string-search "### Heading" (buffer-string)))
      (djot-promote-or-dedent)
      (should (string-search "## Heading" (buffer-string)))
      (djot-meta-return)
      (insert "Sibling")
      (should (string-search "## Heading\n\n## Sibling\n\n- [ ] task"
                             (buffer-string)))
      ;; On a list item, M-<right>/<left> indent/dedent, C-c C-c toggles box,
      ;; and M-RET inserts a matching unchecked item.
      (goto-char 1)
      (search-forward "- [ ] task")
      (should (eq (key-binding (kbd "M-<left>")) #'djot-promote-or-dedent))
      (should (eq (key-binding (kbd "M-<right>")) #'djot-demote-or-indent))
      (djot-ctrl-c-ctrl-c)
      (should (string-search "- [x] task" (buffer-string)))
      (djot-meta-return)
      (insert "next")
      (should (string-search "- [x] task\n- [ ] next" (buffer-string)))
      (djot-demote-or-indent)
      (should (string-search "- [x] task\n\n  - [ ] next" (buffer-string)))
      (djot-promote-or-dedent)
      (should (string-search "- [x] task\n\n- [ ] next" (buffer-string)))
      ;; On a pipe table row, C-c C-c aligns the table.
      (goto-char 1)
      (search-forward "|a|bb|")
      (djot-ctrl-c-ctrl-c)
      (should (string-search "| a | bb |\n|---|----|\n| 1 | 2  |"
                             (buffer-string)))
      ;; In prose, C-c C-c and M-RET signal user-error cleanly.
      (goto-char 1)
      (should-error (djot-ctrl-c-ctrl-c) :type 'user-error)
      (should-error (djot-meta-return) :type 'user-error))))

(ert-deftest djot-mode-test-heading-local-repaint ()
  "Editing a safe single-line heading stays local for incremental and JIT."
  (with-temp-buffer
    (insert "{#id-one}\n# Title One\n\n"
            "```elisp\n(defun keep () 1)\n```\n\n"
            "## Auto Heading\n\nBody.\n")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (font-lock-ensure)
          (let* ((src (current-buffer))
                 (index (djot-mt--index))
                 (rebuilds 0)
                 (fontify-calls 0)
                 (count-rebuild
                  (lambda (&rest _)
                    (when (eq (current-buffer) src)
                      (setq rebuilds (1+ rebuilds)))))
                 (count-fontify
                  (lambda (&rest _)
                    (when (eq (current-buffer) src)
                      (setq fontify-calls (1+ fontify-calls))))))
            (unwind-protect
                (progn
                  (advice-add 'djot--edit-rebuild :before count-rebuild)
                  (advice-add 'djot--code-block-fontify-runs :before
                              count-fontify)
                  ;; Editing explicit-ID and auto-ID headings stays local.
                  (goto-char 1)
                  (search-forward "Title One")
                  (insert " *bold*")
                  (let ((damage (djot--edit-provisional-damage
                                 (- (point) 7) (point))))
                    (should (consp damage))
                    (should (< (cdr damage) (point-max))))
                  (font-lock-ensure)
                  (should (= rebuilds 0))
                  (should (= fontify-calls 0))
                  (should (eq index (djot-mt--index)))
                  (should (equal (djot-mode-test--faces)
                                 (djot-mode-test--fresh-faces)))
                  (goto-char 1)
                  (search-forward "Auto Heading")
                  (insert " 2")
                  (should (consp (djot--edit-provisional-damage
                                  (- (point) 2) (point))))
                  (font-lock-ensure)
                  (should (= rebuilds 0))
                  (should (= fontify-calls 0))
                  (should (equal (djot-mode-test--faces)
                                 (djot-mode-test--fresh-faces)))
                  ;; Changing heading level falls back conservatively to nil.
                  (goto-char 1)
                  (search-forward "## Auto")
                  (goto-char (match-beginning 0))
                  (insert "#")
                  (should-not (djot--edit-provisional-damage
                               (1- (point)) (point)))
                  (font-lock-ensure)
                  (should (> rebuilds 0))
                  (should (equal (djot-mode-test--faces)
                                 (djot-mode-test--fresh-faces))))
              (advice-remove 'djot--edit-rebuild count-rebuild)
              (advice-remove 'djot--code-block-fontify-runs count-fontify))))
      (font-lock-mode -1))))

(ert-deftest djot-mode-test-markup-hiding-basic ()
  "Markup hiding conceals inline delimiters and targets while sparing edges."
  (let ((buf (generate-new-buffer " *djot-hide-basic*"))
        (other (generate-new-buffer " *djot-hide-other*")))
    (unwind-protect
        (progn
          (with-current-buffer other
            (insert "*other*\n")
            (djot-mode)
            (setq-local font-lock-mode t)
            (font-lock-mode-internal t)
            (font-lock-ensure))
          (with-current-buffer buf
            (insert "# Heading\n\n"
                    "Text *strong* _emph_ `setf`{.verbatim} `<b>`{=html} "
                    "{=mark=} {+ins+} {-del-} ^2^ ~0~ [note]{.cls}.\n\n"
                    "[label](https://example.com) [ref][r1] "
                    "<https://auto.test> ![alt](./a.png) "
                    "[*bold* and text](https://nest.test).\n\n"
                    "Keep ![](./2.png) [](https://empty.test) "
                    "[  ](https://ws.test) `[raw](url)` [^1] $`x+1` "
                    ":smile: \\*lit\\*.\n\n"
                    "```elisp\n*code-star*\n```\n\n"
                    "[r1]: https://ref.test\n\n"
                    "[^1]: note\n")
            (djot-mode)
            (setq-local font-lock-mode t)
            (font-lock-mode-internal t)
            (font-lock-ensure)
            ;; Disabled by default.
            (should-not djot-hide-markup)
            (should-not (and (listp buffer-invisibility-spec)
                             (member 'djot-markup buffer-invisibility-spec)))
            (should-not (memq #'djot--markup-reveal-update post-command-hook))
            (goto-char 1)
            (search-forward "*strong*")
            (should-not (get-text-property (match-beginning 0) 'invisible))
            ;; Enable in current buffer only.
            (goto-char 1)
            (djot-toggle-markup-hiding)
            (font-lock-ensure)
            (should djot-hide-markup)
            (should (member 'djot-markup buffer-invisibility-spec))
            (should (memq #'djot--markup-reveal-update post-command-hook))
            (with-current-buffer other
              (should-not djot-hide-markup)
              (should-not (get-text-property 1 'invisible)))
            ;; Inline formatting delimiters and trailing attributes hide.
            (dolist (sample '(("*strong*" 1 1)
                              ("_emph_" 1 1)
                              ("`setf`{.verbatim}" 1 12)
                              ("`<b>`{=html}" 1 8)
                              ("{=mark=}" 2 2)
                              ("{+ins+}" 2 2)
                              ("{-del-}" 2 2)
                              ("^2^" 1 1)
                              ("~0~" 1 1)
                              ("[note]{.cls}" 1 7)))
              (goto-char 1)
              (search-forward (nth 0 sample))
              (let ((b (match-beginning 0))
                    (e (match-end 0))
                    (ol (nth 1 sample))
                    (cl (nth 2 sample)))
                (should (eq (get-text-property b 'invisible) 'djot-markup))
                (should (eq (get-text-property (- e cl) 'invisible)
                            'djot-markup))
                (should (eq (get-text-property (1- e) 'invisible) 'djot-markup))
                (should-not (get-text-property (+ b ol) 'invisible))))
            ;; Links and images with non-empty labels hide brackets and targets.
            (dolist (sample '(("[label](https://example.com)" 1 22)
                              ("[ref][r1]" 1 5)
                              ("<https://auto.test>" 1 1)
                              ("![alt](./a.png)" 2 9)))
              (goto-char 1)
              (search-forward (nth 0 sample))
              (let ((b (match-beginning 0))
                    (e (match-end 0))
                    (ol (nth 1 sample))
                    (cl (nth 2 sample)))
                (should (eq (get-text-property b 'invisible) 'djot-markup))
                (should (eq (get-text-property (- e cl) 'invisible)
                            'djot-markup))
                (should-not (get-text-property (+ b ol) 'invisible))))
            ;; Nested link + strong hides both layers when point is outside.
            (goto-char 1)
            (search-forward "[*bold* and text](https://nest.test)")
            (let ((b (match-beginning 0))
                  (e (match-end 0)))
              (should (eq (get-text-property b 'invisible) 'djot-markup))
              (should (eq (get-text-property (1+ b) 'invisible) 'djot-markup))
              (should-not (get-text-property (+ b 2) 'invisible))
              (should (eq (get-text-property (+ b 6) 'invisible) 'djot-markup))
              (should (eq (get-text-property (- e 1) 'invisible) 'djot-markup)))
            ;; Empty/whitespace labels, headings, code blocks, math, footnotes,
            ;; symbols and escapes stay visible.
            (dolist (keep '("# Heading"
                            "![](./2.png)"
                            "[](https://empty.test)"
                            "[  ](https://ws.test)"
                            "[^1]"
                            "$`x+1`"
                            ":smile:"
                            "\\*lit\\*"
                            "*code-star*"))
              (goto-char 1)
              (search-forward keep)
              (let ((b (match-beginning 0))
                    (e (match-end 0)))
                (should-not (text-property-any b e 'invisible 'djot-markup))))
            ;; Inline code containing link syntax only hides its backticks.
            (goto-char 1)
            (search-forward "`[raw](url)`")
            (let ((b (match-beginning 0))
                  (e (match-end 0)))
              (should (eq (get-text-property b 'invisible) 'djot-markup))
              (should (eq (get-text-property (1- e) 'invisible) 'djot-markup))
              (should-not (text-property-any (1+ b) (1- e)
                                             'invisible 'djot-markup)))
            ;; Orthogonal to native folding.
            (goto-char 1)
            (djot-cycle)
            (should (cl-some (lambda (ov) (overlay-get ov 'djot-fold))
                             (overlays-in (point-min) (point-max))))
            (djot-toggle-markup-hiding -1)
            (should-not djot-hide-markup)
            (should-not (member 'djot-markup buffer-invisibility-spec))
            (should (member '(djot-fold . t) buffer-invisibility-spec))
            (should (cl-some (lambda (ov) (overlay-get ov 'djot-fold))
                             (overlays-in (point-min) (point-max))))
            (should-not (text-property-any (point-min) (point-max)
                                           'invisible 'djot-markup))
            (should-not (text-property-any (point-min) (point-max)
                                           'djot-conceal t))
            ;; Enabling again then switching major mode cleans up everything.
            (djot-toggle-markup-hiding 1)
            (should (member 'djot-markup buffer-invisibility-spec))
            (text-mode)
            (should-not (and (listp buffer-invisibility-spec)
                             (member 'djot-markup buffer-invisibility-spec)))
            (should-not (memq #'djot--markup-reveal-update post-command-hook))
            (should-not (text-property-any (point-min) (point-max)
                                           'invisible 'djot-markup))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (buffer-live-p other) (kill-buffer other)))))

(ert-deftest djot-mode-test-markup-hiding-follows-font-lock ()
  "Stop hiding while Font Lock is off so typed text stays visible."
  (let ((buffer (generate-new-buffer "Djot hiding font lock test")))
    (unwind-protect
        (with-current-buffer buffer
          (insert "a *bold* c\n")
          (djot-mode)
          (setq-local djot-hide-markup t)
          (djot--markup-apply-state t)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (font-lock-ensure)
          (should (eq (get-text-property 3 'invisible) 'djot-markup))
          (font-lock-mode -1)
          (should-not (get-text-property 3 'invisible))
          (should-not (invisible-p 3))
          (goto-char 9)
          (insert-and-inherit "x")
          (should-not (invisible-p 9))
          (should djot-hide-markup)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (font-lock-ensure)
          (should (memq #'djot--markup-reveal-update post-command-hook))
          (should (invisible-p 3))
          (should-not (get-text-property 9 'invisible))
          (text-mode)
          (should-not (memq #'djot--markup-font-lock-sync
                            font-lock-mode-hook)))
      (kill-buffer buffer))))

(ert-deftest djot-mode-test-markup-reveal-shared-text ()
  "Refontifying a sibling buffer keeps the selected cursor's reveal."
  (let* ((base (generate-new-buffer "Djot reveal base"))
         (window (selected-window))
         (old (window-buffer window))
         clone)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "x *a* y *b* z\n")
            (djot-mode)
            (setq-local djot-hide-markup t)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (font-lock-fontify-region 1 (point-max))
            (setq clone (clone-indirect-buffer "Djot reveal clone" nil)))
          (set-window-buffer window clone)
          (with-current-buffer clone
            (goto-char 4)
            (set-window-point window 4)
            (djot--markup-reveal-update)
            (should-not (invisible-p 3)))
          (with-current-buffer base
            (font-lock-fontify-region 1 (point-max)))
          (with-current-buffer clone
            (should-not (invisible-p 3))
            (should-not (invisible-p 5))
            (should (invisible-p 9))
            ;; A sibling that shows markup does not steer base hiding.
            (djot-toggle-markup-hiding -1))
          (with-current-buffer base
            (font-lock-fontify-region 1 (point-max))
            (should (invisible-p 3)))
          ;; A sibling with Font Lock off (`djot-hide-markup' still t,
          ;; `djot--markup-concealed-p' nil) neither steers reveal nor
          ;; traps `invisible' on shared text when base exits `djot-mode'.
          (with-current-buffer clone
            (djot-toggle-markup-hiding 1)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (font-lock-mode -1)
            (should djot-hide-markup)
            (should-not djot--markup-concealed-p))
          (with-current-buffer base
            (font-lock-fontify-region 1 (point-max))
            (should (invisible-p 3))
            (text-mode)
            (should-not (get-text-property 3 'invisible))
            (should-not (invisible-p 3))))
      (set-window-buffer window old)
      (when (buffer-live-p clone) (kill-buffer clone))
      (kill-buffer base)))
  ;; Lazy blockquote continuation `>literal' keeps `djot-blockquote' on `>'.
  (with-temp-buffer
    (insert "> > hello\n> >literal\n")
    (djot-mode)
    (font-lock-ensure)
    (goto-char (point-min))
    (search-forward ">literal")
    (let ((faces (get-text-property (match-beginning 0) 'face)))
      (should (eq faces 'djot-blockquote)))))

(ert-deftest djot-mode-test-markup-deep-reveal ()
  "Reveal a deep path, repaint it and leave it without growing the Lisp stack."
  (with-temp-buffer
    (let ((depth 600))
      (insert "x " (apply #'concat (make-list depth "{*"))
              "z" (apply #'concat (make-list depth "*}")) " y")
      (djot-mode)
      (setq-local font-lock-mode t)
      (font-lock-mode-internal t)
      (goto-char 1)
      (djot-toggle-markup-hiding 1)
      (font-lock-ensure)
      (let ((center (+ 3 (* 2 depth))))
        (should (eq (get-text-property 3 'invisible) 'djot-markup))
        (set-buffer-modified-p nil)
        (setq buffer-undo-list nil)
        (goto-char center)
        (djot--markup-reveal-update)
        (should-not (text-property-not-all 3 (- (point-max) 2)
                                           'invisible nil))
        (should (= (length djot--revealed-spans) (* 2 depth)))
        (save-excursion (font-lock-fontify-region (point-min) (point-max)))
        (should (equal djot--revealed-spans
                       (nth 2 (djot--markup-target-at-point))))
        (goto-char (- center 3))
        (djot--markup-reveal-update)
        (should-not (get-text-property 3 'invisible))
        (should (eq (get-text-property (1- center) 'invisible) 'djot-markup))
        (goto-char 1)
        (djot--markup-reveal-update)
        (should-not djot--revealed-spans)
        (should-not (text-property-not-all 3 center 'invisible 'djot-markup))
        (should-not (text-property-not-all (1+ center) (- (point-max) 2)
                                           'invisible 'djot-markup))
        (should-not (buffer-modified-p))
        (should-not buffer-undo-list)))))

(ert-deftest djot-mode-test-markup-foreign-delimiters ()
  "Keep another package's invisibility even on a Djot delimiter."
  (with-temp-buffer
    (insert "x {*z*} y")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (font-lock-ensure)
    (put-text-property 3 4 'invisible 'foreign)
    (goto-char 1)
    (djot-toggle-markup-hiding 1)
    (font-lock-ensure)
    (should (eq (get-text-property 3 'invisible) 'foreign))
    (should (eq (get-text-property 4 'invisible) 'djot-markup))
    (goto-char 5)
    (djot--markup-reveal-update)
    (should-not (get-text-property 4 'invisible))
    (put-text-property 7 8 'invisible 'another)
    (goto-char 1)
    (djot--markup-reveal-update)
    (should (eq (get-text-property 6 'invisible) 'djot-markup))
    (djot-toggle-markup-hiding -1)
    (should (eq (get-text-property 3 'invisible) 'foreign))
    (should (eq (get-text-property 7 'invisible) 'another))))

(ert-deftest djot-mode-test-markup-hiding-auto-reveal ()
  "Auto-reveal exposes markers at point cleanly across nesting, edits and RO."
  (with-temp-buffer
    (insert "Intro *world* and [*a* mid *b*](https://nest.test) tail.\n")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (font-lock-ensure)
    ;; Preserve third-party invisible properties on "Intro".
    (put-text-property 1 6 'invisible 'custom-hidden)
    (set-buffer-modified-p nil)
    (setq buffer-undo-list nil)
    (goto-char 1)
    (djot-toggle-markup-hiding 1)
    (font-lock-ensure)
    (should (eq (get-text-property 1 'invisible) 'custom-hidden))
    (should-not (buffer-modified-p))
    (should (null buffer-undo-list))
    ;; Enter *world*: markers reveal without dirtying buffer or undo list.
    (goto-char 1)
    (search-forward "*world*")
    (let ((wb (match-beginning 0))
          (we (match-end 0)))
      (should (eq (get-text-property wb 'invisible) 'djot-markup))
      (goto-char (+ wb 2))
      (djot--markup-reveal-update)
      (should-not (get-text-property wb 'invisible))
      (should-not (get-text-property (1- we) 'invisible))
      (should-not (buffer-modified-p))
      (should (null buffer-undo-list))
      ;; Leaving re-hides cleanly.
      (goto-char 1)
      (djot--markup-reveal-update)
      (should (eq (get-text-property wb 'invisible) 'djot-markup))
      (should (eq (get-text-property (1- we) 'invisible) 'djot-markup))
      ;; Auto-reveal disabled keeps markers hidden at point.
      (let ((djot-hide-markup-auto-reveal nil))
        (goto-char (+ wb 2))
        (djot--markup-reveal-update)
        (should (eq (get-text-property wb 'invisible) 'djot-markup)))
      ;; Read-only buffer still auto-reveals and re-hides.
      (setq buffer-read-only t)
      (goto-char (+ wb 2))
      (djot--markup-reveal-update)
      (should-not (get-text-property wb 'invisible))
      (goto-char 1)
      (djot--markup-reveal-update)
      (should (eq (get-text-property wb 'invisible) 'djot-markup))
      (setq buffer-read-only nil))
    ;; Nested link + two strong spans reveal per active ancestor path.
    (goto-char 1)
    (search-forward "[*a* mid *b*](https://nest.test)")
    (let* ((lb (match-beginning 0))
           (le (match-end 0))
           (ab (+ lb 1))
           (bb (+ lb 9)))
      ;; On "mid": only outer link markers open; *a* and *b* stay hidden.
      (goto-char (+ lb 6))
      (djot--markup-reveal-update)
      (should-not (get-text-property lb 'invisible))
      (should-not (get-text-property (1- le) 'invisible))
      (should (eq (get-text-property ab 'invisible) 'djot-markup))
      (should (eq (get-text-property bb 'invisible) 'djot-markup))
      ;; Move into *a*: both link and *a* open, *b* stays hidden.
      (goto-char (1+ ab))
      (djot--markup-reveal-update)
      (should-not (get-text-property lb 'invisible))
      (should-not (get-text-property ab 'invisible))
      (should-not (get-text-property (+ ab 2) 'invisible))
      (should (eq (get-text-property bb 'invisible) 'djot-markup))
      ;; Move back to "mid": *a* re-hides while link stays open.
      (goto-char (+ lb 6))
      (djot--markup-reveal-update)
      (should-not (get-text-property lb 'invisible))
      (should (eq (get-text-property ab 'invisible) 'djot-markup))
      ;; Leave link entirely: everything re-hides.
      (goto-char 1)
      (djot--markup-reveal-update)
      (should (eq (get-text-property lb 'invisible) 'djot-markup))
      (should (eq (get-text-property (1- le) 'invisible) 'djot-markup)))
    ;; Editing inside revealed *world* keeps it revealed across refontify,
    ;; and leaving re-hides the updated span.
    (goto-char 1)
    (search-forward "*world*")
    (let ((wb (match-beginning 0)))
      (goto-char (+ wb 2))
      (djot--markup-reveal-update)
      (insert "X")
      (djot--markup-reveal-update)
      (font-lock-fontify-region (point-min) (point-max))
      (should-not (get-text-property wb 'invisible))
      (should-not (get-text-property (+ wb 7) 'invisible))
      (goto-char 1)
      (djot--markup-reveal-update)
      (should (eq (get-text-property wb 'invisible) 'djot-markup))
      (should (eq (get-text-property (+ wb 7) 'invisible) 'djot-markup))
      ;; Breaking the delimiter cleans stale hiding properties.
      (goto-char wb)
      (delete-char 1)
      (djot--markup-reveal-update)
      (font-lock-ensure)
      (should-not (text-property-any wb (+ wb 8) 'invisible 'djot-markup)))
    ;; Editing elsewhere while a span is revealed still restores hiding via
    ;; tracked markers when leaving.
    (goto-char 1)
    (search-forward "[*a* mid *b*](https://nest.test)")
    (let ((lb (match-beginning 0))
          (le (match-end 0)))
      (goto-char (+ lb 6))
      (djot--markup-reveal-update)
      (should-not (get-text-property lb 'invisible))
      (save-excursion
        (goto-char (point-max))
        (insert "More.\n"))
      (goto-char 1)
      (djot--markup-reveal-update)
      (font-lock-ensure)
      (should (eq (get-text-property lb 'invisible) 'djot-markup))
      (should (eq (get-text-property (1- le) 'invisible) 'djot-markup)))
    ;; Narrowed region stays safe and disabling widens to clean all text.
    (narrow-to-region 7 (min 30 (point-max)))
    (goto-char (point-min))
    (djot--markup-reveal-update)
    (djot-toggle-markup-hiding -1)
    (widen)
    (should (eq (get-text-property 1 'invisible) 'custom-hidden))
    (should-not (text-property-any (point-min) (point-max)
                                   'invisible 'djot-markup))
    (font-lock-mode -1)))

(ert-deftest djot-mode-test-heading-motion-and-goto ()
  "Navigate visible, sibling, parent and breadcrumb Djot headings."
  (with-temp-buffer
    (insert "Preface.\n\n"
            "{#one}\n"
            "# One\n\n"
            "Body 1.\n\n"
            "## Child A\n\n"
            "### Deep\n\n"
            "Deep body.\n\n"
            "## Child B\n\n"
            "{#two}\n"
            "# Two\n\n"
            "## Child A\n\n"
            "Tail.\n")
    (djot-mode)
    ;; Visible next/previous navigation skips folded descendants.
    (goto-char 1)
    (djot-next-visible-heading 1)
    (should (looking-at-p "# One"))
    (djot-cycle)
    (djot-next-visible-heading 1)
    (should (looking-at-p "# Two"))
    (djot-previous-visible-heading 1)
    (should (looking-at-p "# One"))
    ;; Expand all and verify body -> own heading -> previous heading.
    (djot-fold-show-all)
    (search-forward "Deep body.")
    (djot-previous-visible-heading 1)
    (should (looking-at-p "### Deep"))
    (djot-previous-visible-heading 1)
    (should (looking-at-p "## Child A"))
    ;; Same-level forward/backward stays within parent section.
    (djot-forward-heading-same-level 1)
    (should (looking-at-p "## Child B"))
    (should-error (djot-forward-heading-same-level 1) :type 'user-error)
    (djot-backward-heading-same-level 1)
    (should (looking-at-p "## Child A"))
    (should-error (djot-backward-heading-same-level 1) :type 'user-error)
    ;; Up-heading climbs multiple levels and errors at top level.
    (search-forward "Deep body.")
    (djot-up-heading 2)
    (should (looking-at-p "# One"))
    (should-error (djot-up-heading 1) :type 'user-error)
    ;; Breadcrumb djot-goto reveals folded target and pushes xref history.
    (djot-cycle)
    (let* ((cands (djot--goto-candidates))
           (labels (mapcar #'car cands)))
      (should (member "### One > Child A > Deep" labels))
      (should (member "## Two > Child A" labels))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p _c &rest _) "### One > Child A > Deep")))
        (djot-goto)
        (should (looking-at-p "### Deep"))
        (should-not (invisible-p (point)))))
    ;; Before first heading errors cleanly on sibling/up commands.
    (goto-char 1)
    (should-error (djot-forward-heading-same-level 1) :type 'user-error)
    (should-error (djot-up-heading 1) :type 'user-error))
  ;; Headingless buffer errors cleanly in djot-goto.
  (with-temp-buffer
    (insert "Plain text.\n")
    (djot-mode)
    (should-error (djot-goto) :type 'user-error)))

(ert-deftest djot-mode-test-subtree-operations ()
  "Mark, narrow, promote/demote subtrees and insert headings respect content."
  (with-temp-buffer
    (insert "Preface.\n\n"
            "{#a}\n"
            "# Alpha\n\n"
            "Intro.\n\n"
            "## Sub\n\n"
            "Sub body.\n\n"
            "{#b}\n"
            "# Beta\n\n"
            "Beta body.\n")
    (djot-mode)
    ;; Before first heading rejects subtree mark/narrow.
    (goto-char 1)
    (should-error (djot-mark-subtree) :type 'user-error)
    (should-error (djot-narrow-to-subtree) :type 'user-error)
    ;; From inside Alpha's body, mark/narrow includes leading {#a} and Sub,
    ;; stopping right before {#b}.
    (search-forward "Intro.")
    (djot-mark-subtree)
    (should mark-active)
    (should (equal (buffer-substring (point) (mark))
                   "{#a}\n# Alpha\n\nIntro.\n\n## Sub\n\nSub body.\n\n"))
    (deactivate-mark)
    (djot-narrow-to-subtree)
    (should (equal (buffer-string)
                   "{#a}\n# Alpha\n\nIntro.\n\n## Sub\n\nSub body.\n\n"))
    (search-forward "Sub body.")
    (djot-narrow-to-subtree)
    (should (equal (buffer-string) "## Sub\n\nSub body.\n\n"))
    (widen)
    ;; M-S-<right> / M-S-<left> demote/promote whole subtree on headings,
    ;; and do not intercept prose.
    (goto-char 1)
    (should-not (eq (key-binding (kbd "M-S-<right>"))
                    #'djot-demote-subtree-or-indent))
    (search-forward "# Alpha")
    (should (eq (key-binding (kbd "M-S-<right>"))
                #'djot-demote-subtree-or-indent))
    (should (eq (key-binding (kbd "M-S-<left>"))
                #'djot-promote-subtree-or-dedent))
    (djot-demote-subtree-or-indent)
    (should (string-search "## Alpha\n\nIntro.\n\n### Sub" (buffer-string)))
    (djot-promote-subtree-or-dedent)
    (should (string-search "# Alpha\n\nIntro.\n\n## Sub" (buffer-string)))
    ;; C-RET from Alpha's Intro inserts a sibling # heading after Sub body,
    ;; even when Alpha is folded, and supports single-step undo.
    (goto-char 1)
    (search-forward "# Alpha")
    (djot-cycle)
    (let ((before (buffer-string)))
      (setq buffer-undo-list nil)
      (undo-boundary)
      (djot-insert-heading-respect-content)
      (insert "Inserted")
      (should (string-search "Sub body.\n\n# Inserted\n\n{#b}\n# Beta"
                             (buffer-string)))
      (should-not (invisible-p (line-beginning-position)))
      (undo-boundary)
      (undo)
      (should (equal (buffer-string) before))))
  ;; Headingless buffer inserts a level-1 heading at the end of content.
  (with-temp-buffer
    (insert "Only prose.\n")
    (djot-mode)
    (goto-char 1)
    (djot-insert-heading-respect-content)
    (insert "First")
    (should (equal (buffer-string) "Only prose.\n\n# First\n"))))

(ert-deftest djot-mode-test-structure-templates ()
  "Insert and region-wrap Djot block structure templates with single undo."
  ;; Empty-point templates: code, html, div, quote, comment, table.
  (with-temp-buffer
    (djot-mode)
    (djot-insert-structure-template ?s "elisp")
    (insert "(+ 1 2)")
    (should (equal (buffer-string) "```elisp\n(+ 1 2)\n```")))
  (with-temp-buffer
    (djot-mode)
    (djot-insert-structure-template "html")
    (insert "<hr>")
    (should (equal (buffer-string) "```=html\n<hr>\n```")))
  (with-temp-buffer
    (djot-mode)
    (djot-insert-structure-template "div" "note")
    (insert "hello")
    (should (equal (buffer-string) "::: note\nhello\n:::")))
  (with-temp-buffer
    (djot-mode)
    (djot-insert-structure-template "quote")
    (insert "quoted")
    (should (equal (buffer-string) "> quoted")))
  (with-temp-buffer
    (djot-mode)
    (djot-insert-structure-template "comment")
    (insert "todo")
    (should (equal (buffer-string) "{% todo %}")))
  (with-temp-buffer
    (djot-mode)
    (djot-insert-structure-template "table")
    (should (string-prefix-p "| Column 1 | Column 2 |\n|----------|----------|"
                             (buffer-string))))
  ;; Region wrapping: div widens fence past inner :::, quote omits space on
  ;; blank lines, table rejects region, and undo restores cleanly.
  (with-temp-buffer
    (insert "::: inner\nhi\n:::\n")
    (djot-mode)
    (let ((orig (buffer-string))
          (transient-mark-mode t))
      (setq buffer-undo-list nil)
      (undo-boundary)
      (goto-char (point-min))
      (push-mark (point-max) t t)
      (djot-insert-structure-template "div" "outer")
      (should (equal (buffer-string)
                     ":::: outer\n::: inner\nhi\n:::\n::::"))
      (undo-boundary)
      (undo)
      (should (equal (buffer-string) orig))))
  (with-temp-buffer
    (insert "a\n\nb")
    (djot-mode)
    (let ((transient-mark-mode t))
      (goto-char (point-min))
      (push-mark (point-max) t t)
      (djot-insert-structure-template "quote")
      (should (equal (buffer-string) "> a\n>\n> b"))))
  ;; Multiline comment wrapping indents continuations and splits blank lines.
  (with-temp-buffer
    (insert "line 1\nline 2\n\npara 2\nline 3\n")
    (djot-mode)
    (let ((orig (buffer-string))
          (transient-mark-mode t))
      (setq buffer-undo-list nil)
      (undo-boundary)
      (goto-char (point-min))
      (push-mark (point-max) t t)
      (djot-insert-structure-template "comment")
      (should (equal (buffer-string)
                     "{% line 1\n  line 2 %}\n\n{% para 2\n  line 3 %}\n"))
      (should (equal (djot-render-html (buffer-string)) ""))
      (font-lock-ensure)
      (should (equal (djot-mode-test--face "line 1")
                     '(font-lock-comment-face)))
      (should (equal (djot-mode-test--face "line 3")
                     '(font-lock-comment-face)))
      (undo-boundary)
      (undo)
      (should (equal (buffer-string) orig))))
  (with-temp-buffer
    (insert "pre foo\nbar post\n")
    (djot-mode)
    (let ((transient-mark-mode t))
      (goto-char 5)
      (push-mark 12 t t)
      (djot-insert-structure-template "comment")
      (should (equal (buffer-string) "pre {% foo\nbar %} post\n"))
      (should (equal (djot-render-html (buffer-string)) "<p>pre  post</p>\n"))))
  (with-temp-buffer
    (insert "- item\n\n  sub 1\n  sub 2\n")
    (djot-mode)
    (let ((transient-mark-mode t))
      (goto-char 9)
      (push-mark (point-max) t t)
      (djot-insert-structure-template "comment")
      (should (equal (buffer-string)
                     "- item\n\n  {% sub 1\n    sub 2 %}\n"))
      (should (equal (djot-render-html (buffer-string))
                     "<ul>\n<li>\n<p>item</p>\n</li>\n</ul>\n"))))
  (with-temp-buffer
    (insert "text")
    (djot-mode)
    (let ((transient-mark-mode t))
      (goto-char (point-min))
      (push-mark (point-max) t t)
      (should-error (djot-insert-structure-template "table")
                    :type 'user-error)
      (setq buffer-read-only t)
      (should-error (djot-insert-structure-template "comment")
                    :type 'buffer-read-only))))

(ert-deftest djot-mode-test-table-motion-and-keys ()
  "Move, insert and delete pipe table rows and columns via Org-style keys."
  (with-temp-buffer
    (insert "Prose.\n\n"
            "| A | B | C |\n"
            "|:--|---:|:-:|\n"
            "| 1 | 2 | 3 |\n"
            "| 4 | 5 | 6 |\n")
    (djot-mode)
    ;; Outside tables, M-S-<up>/<down> are not intercepted.
    (goto-char 1)
    (should-not (eq (key-binding (kbd "M-S-<up>")) #'djot-table-delete-row))
    (should-not (eq (key-binding (kbd "M-S-<down>")) #'djot-table-insert-row))
    ;; On data row 1 ("| 1 | 2 | 3 |"), verify bindings and move row down/up.
    (search-forward "| 1 |")
    (goto-char (+ (match-beginning 0) 2))
    (should (eq (key-binding (kbd "M-<left>")) #'djot-promote-or-dedent))
    (should (eq (key-binding (kbd "M-<right>")) #'djot-demote-or-indent))
    (should (eq (key-binding (kbd "M-S-<left>"))
                #'djot-promote-subtree-or-dedent))
    (should (eq (key-binding (kbd "M-S-<right>"))
                #'djot-demote-subtree-or-indent))
    (should (eq (key-binding (kbd "M-S-<up>")) #'djot-table-delete-row))
    (should (eq (key-binding (kbd "M-S-<down>")) #'djot-table-insert-row))
    ;; Cannot cross separator row upward.
    (should-error (djot-move-up) :type 'user-error)
    (djot-move-down)
    (should (string-search "| 4 | 5 | 6 |\n| 1 | 2 | 3 |" (buffer-string)))
    (should-error (djot-move-down) :type 'user-error)
    (djot-move-up)
    (should (string-search "| 1 | 2 | 3 |\n| 4 | 5 | 6 |" (buffer-string)))
    ;; Move column 0 right and verify alignment separator moves with it.
    (djot-demote-or-indent)
    (should (string-search "| B | A | C |\n|--:|:--|:-:|\n| 2 | 1 | 3 |"
                           (buffer-string)))
    ;; M-S-<right> inserts a column to the left; M-S-<left> deletes it back.
    (let ((before (buffer-string)))
      (setq buffer-undo-list nil)
      (undo-boundary)
      (djot-demote-subtree-or-indent)
      (should (string-search "| B |   | A | C |" (buffer-string)))
      (djot-promote-subtree-or-dedent)
      (should (equal (buffer-string) before)))
    ;; Move column back left and check read-only guard.
    (djot-promote-or-dedent)
    (should (string-search "| A | B | C |" (buffer-string)))
    (setq buffer-read-only t)
    (should-error (djot-table-move-column-right) :type 'buffer-read-only)))

(ert-deftest djot-mode-test-renumber-footnote-labels ()
  "Edit only numeric label digits, with the same reference-to-body mapping."
  (dolist (pair
           '(("x[^2]\n\n[^ 2 ]: note\n" "x[^1]\n\n[^ 1 ]: note\n")
             ("x[^ 2 ]\n\n[^2]: note\n" "x[^ 1 ]\n\n[^1]: note\n")
             ("x[^2\n] y[^3] z[^4]\n\n[^4]: four\n\n[^2]: two\n\n[^3]: three\n"
              "x[^1\n] y[^2] z[^3]\n\n[^3]: four\n\n[^1]: two\n\n[^2]: three\n")
             ("> x[^\n> 20]{.n} y[^2\n> 3]\n\n[^ 20 ]: two\n\n[^2 3]: named\n"
              "> x[^\n> 1]{.n} y[^2\n> 3]\n\n[^ 1 ]: two\n\n[^2 3]: named\n")
             ("x[^007] [^ 007\t] [^n] `[^007]`\n\n[^n]: name\n\n[^007]: seven"
              "x[^1] [^ 1\t] [^n] `[^007]`\n\n[^n]: name\n\n[^1]: seven")
             ("[2]: /u\n\n|甲\\|乙[^ 9 ]|\n\n[^9]: [x][2]\n"
              "[2]: /u\n\n|甲\\|乙[^ 1 ]|\n\n[^1]: [x][2]\n")))
    (with-temp-buffer
      (insert (car pair))
      (djot-mode)
      (buffer-enable-undo)
      (let ((before (djot-render-html (buffer-string))))
        (djot-renumber-footnotes)
        (should (equal (buffer-string) (cadr pair)))
        (should (equal (djot-render-html (buffer-string)) before))
        (should (equal (djot-buffer-events) (djot-parse (cadr pair))))
        (let ((tick (buffer-chars-modified-tick)))
          (djot-renumber-footnotes)
          (should (= tick (buffer-chars-modified-tick))))
        (undo-boundary)
        (undo 1)
        (should (equal (buffer-string) (car pair)))))))

(ert-deftest djot-mode-test-renumber-footnote-indent ()
  "Keep same-line fence and list indentation stable as labels change width."
  (dolist (start '("~~~" "~~~=html" "- ~~~" "- item"))
    (with-temp-buffer
      (let* ((rest (if (equal start "- item")
                       "\n       - next\n"
                     "\n         body\n         ~~~\n"))
             (doc (concat "x[^20]\n\n[^20]: " start rest)))
        (insert doc)
        (djot-mode)
        (buffer-enable-undo)
        (djot-renumber-footnotes)
        (should (equal (buffer-string)
                       (concat "x[^1]\n\n[^1]:  " start rest)))
        (should (equal (djot-render-html (buffer-string))
                       (djot-render-html doc)))
        (undo-boundary)
        (undo 1)
        (should (equal (buffer-string) doc)))))
  ;; The tenth label grows.  Keep at least one space after its colon.
  (dolist (space '("  " " "))
    (with-temp-buffer
      (let* ((refs "[^2][^3][^4][^5][^6][^7][^8][^9][^10][^1]")
             (body "~~~\n       code\n       ~~~\n")
             (doc (concat refs "\n\n[^1]:" space body)))
        (insert doc)
        (djot-mode)
        (set-buffer-modified-p nil)
        (if (equal space "  ")
            (progn
              (djot-renumber-footnotes)
              (should (string-suffix-p (concat "[^10]: " body) (buffer-string)))
              (should (equal (djot-render-html (buffer-string))
                             (djot-render-html doc))))
          (should-error (djot-renumber-footnotes) :type 'user-error)
          (should-not (buffer-modified-p))
          (should (equal doc (buffer-string))))))))

(ert-deftest djot-mode-test-renumber-footnote-restriction ()
  "A narrowed edit must not leave the definition or another reference behind."
  (with-temp-buffer
    (let ((doc "x[^2]\n\n[^ 2 ]: note\n\n> y[^\n> 2]\n"))
      (insert doc)
      (djot-mode)
      (set-buffer-modified-p nil)
      (dolist (end '(6 21))
        (save-restriction
          (narrow-to-region 1 end)
          (should-error (djot-renumber-footnotes) :type 'user-error))
        (should-not (buffer-modified-p))
        (should (equal (buffer-string) doc))))))

(ert-deftest djot-mode-test-footnotes-and-ordered-list-dwim ()
  "Jump and renumber footnotes, renumber ordered lists and insert todo items."
  (with-temp-buffer
    (insert "Second[^5] then first[^2] again[^5] named[^note] `[^5]`.\n\n"
            "```text\n[^5]\n```\n\n"
            "3. alpha\n"
            "9. beta\n"
            "1. gamma\n\n"
            "[^2]: def two\n\n"
            "[^5]: def five\n\n"
            "  - [ ] sub task\n\n"
            "[^9]: unused\n\n"
            "[^note]: keep\n")
    (djot-mode)
    (should (eq (key-binding (kbd "C-c C-x f")) #'djot-footnote-action))
    (should (eq (key-binding (kbd "M-S-<return>")) #'djot-insert-todo-item))
    ;; C-c C-c on footnote ref jumps to definition even when read-only.
    (setq buffer-read-only t)
    (goto-char 1)
    (search-forward "[^2]")
    (goto-char (match-beginning 0))
    (djot-ctrl-c-ctrl-c)
    (should (looking-at-p "\\[\\^2\\]: def two"))
    ;; C-c C-c on single-ref footnote definition jumps back to ref.
    (djot-ctrl-c-ctrl-c)
    (should (looking-at-p "\\[\\^2\\]"))
    ;; Multi-ref footnote definition prompts via completing-read.
    (goto-char 1)
    (search-forward "[^5]:")
    (goto-char (match-beginning 0))
    (let ((called nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p cands &rest _)
                   (setq called (length cands))
                   (caar cands))))
        (djot-footnote-action)
        (should (= called 2))
        (should (looking-at-p "\\[\\^5\\]"))))
    ;; Unreferenced footnote definition signals user-error.
    (goto-char 1)
    (search-forward "[^9]:")
    (goto-char (match-beginning 0))
    (should-error (djot-ctrl-c-ctrl-c) :type 'user-error)
    (setq buffer-read-only nil)
    ;; Task checkbox inside footnote definition still toggles via C-c C-c.
    (goto-char 1)
    (search-forward "- [ ] sub task")
    (djot-ctrl-c-ctrl-c)
    (should (string-search "- [x] sub task" (buffer-string)))
    ;; M-S-RET inserts an unchecked task item matching current bullet/indent.
    (djot-insert-todo-item)
    (insert "second task")
    (should (string-search "  - [x] sub task\n  - [ ] second task"
                           (buffer-string)))
    ;; C-c C-c on ordered list renumbers preserving first item's start value.
    (goto-char 1)
    (search-forward "9. beta")
    (djot-ctrl-c-ctrl-c)
    (should (string-search "3. alpha\n4. beta\n5. gamma" (buffer-string)))
    ;; Prefix argument resets starting number.
    (djot-renumber-list 1)
    (should (string-search "1. alpha\n2. beta\n3. gamma" (buffer-string)))
    ;; C-u C-c C-x f renumbers numeric footnotes by first-reference order,
    ;; preserving named footnotes and code literals, with single-step undo.
    (let ((before (buffer-string)))
      (setq buffer-undo-list nil)
      (undo-boundary)
      (djot-footnote-action '(4))
      (should (string-search
               "Second[^1] then first[^2] again[^1] named[^note] `[^5]`."
               (buffer-string)))
      (should (string-search "```text\n[^5]\n```" (buffer-string)))
      (should (string-search "[^1]: def five" (buffer-string)))
      (should (string-search "[^2]: def two" (buffer-string)))
      (should (string-search "[^3]: unused" (buffer-string)))
      (should (string-search "[^note]: keep" (buffer-string)))
      (undo-boundary)
      (undo)
      (should (equal (buffer-string) before)))))

(ert-deftest djot-mode-test-link-completion-and-extra-styles ()
  "Support #id/[ref] link completion, clipboard URLs, and sup/sub/span styles."
  (with-temp-buffer
    (insert "{#intro}\n# Intro\n\n[guide]: https://djot.net\n\n"
            "[^1]: note\n\nword")
    (djot-mode)
    (should (eq (key-binding (kbd "C-c C-s ^")) #'djot-toggle-superscript))
    (should (eq (key-binding (kbd "C-c C-s ~")) #'djot-toggle-subscript))
    (should (eq (key-binding (kbd "C-c C-s s")) #'djot-toggle-span))
    ;; Completion candidates include #id and [ref], excluding [^1].
    (let ((cands (djot--link-url-candidates)))
      (should (member "#intro" cands))
      (should (member "[guide]" cands))
      (should-not (member "[^1]" cands)))
    ;; Clipboard URL detection picks HTTP(S) URLs and ignores plain text.
    (let ((kill-ring '("  https://example.org/post  ")))
      (should (equal (djot--clipboard-url) "https://example.org/post")))
    (let ((kill-ring '("not a url")))
      (should-not (djot--clipboard-url)))
    ;; Reference syntax [guide] and fragment #intro formatting.
    (goto-char (point-max))
    (insert "\n")
    (djot-insert-link "[guide]" "Docs")
    (should (string-suffix-p "[Docs][guide]" (buffer-string)))
    (insert " ")
    (djot-insert-link "#intro" "Top")
    (should (string-suffix-p "[Top](#intro)" (buffer-string)))
    ;; Superscript, subscript and span toggle on active region.
    (let ((transient-mark-mode t))
      (goto-char 1)
      (search-forward "word")
      (push-mark (match-beginning 0) t t)
      (djot-toggle-superscript)
      (should (string-search "^word^" (buffer-string)))
      (search-backward "^word^")
      (push-mark (match-beginning 0) t t)
      (goto-char (match-end 0))
      (djot-toggle-superscript)
      (should-not (string-search "^word^" (buffer-string)))
      (search-backward "word")
      (push-mark (match-beginning 0) t t)
      (goto-char (match-end 0))
      (djot-toggle-subscript)
      (should (string-search "~word~" (buffer-string)))
      (search-backward "~word~")
      (push-mark (match-beginning 0) t t)
      (goto-char (match-end 0))
      (djot-toggle-subscript)
      (search-backward "word")
      (push-mark (match-beginning 0) t t)
      (goto-char (match-end 0))
      (djot-toggle-span)
      (should (string-search "[word]{}" (buffer-string))))))

(ert-deftest djot-mode-test-inline-images-basic-and-fallback ()
  "Display local inline images, skip pseudo-images, and degrade without GUI."
  (let* ((dir (make-temp-file "djot-img-test-" t))
         (f-two (expand-file-name "2.png" dir))
         (f-ref (expand-file-name "ref.png" dir))
         (f-zh (expand-file-name "图 片.png" dir)))
    (unwind-protect
        (progn
          (dolist (f (list f-two f-ref f-zh))
            (with-temp-file f (insert "png")))
          (with-temp-buffer
            (setq default-directory (file-name-as-directory dir))
            (insert
             "![](./2.png)\n\n"
             "![pic](./2.png?v=1#top) and "
             "![zh](./%E5%9B%BE%20%E7%89%87.png)\n\n"
             "![logo][ref] and ![*ref*][]\n\n"
             "> ![bq](\n> ./2.png)\n\n"
             "[![in-link](./2.png)](https://example.org)\n\n"
             "Skip `![](./2.png)` and {% ![](./2.png) %}.\n\n"
             "![remote](https://example.org/a.png) "
             "![missing](./no-such.png)\n\n"
             "``` text\n![](./2.png)\n```\n\n"
             "``` =html\n![](./2.png)\n```\n\n"
             "[ref]: ./ref.png\n")
            (djot-mode)
            ;; Verify unified C-c C-x prefix bindings.
            (should (eq (key-binding (kbd "C-c C-x C-v"))
                        #'djot-toggle-inline-images))
            (should (eq (key-binding (kbd "C-c C-x C-m"))
                        #'djot-toggle-markup-hiding))
            (should (eq (key-binding (kbd "C-c C-x f"))
                        #'djot-footnote-action))
            ;; Non-graphic fallback degrades cleanly without overlays.
            (cl-letf (((symbol-function 'display-graphic-p)
                       (lambda (&rest _) nil)))
              (djot-toggle-inline-images)
              (should-not djot--inline-images-active)
              (should (null (djot--image-overlays-in (point-min)
                                                     (point-max)))))
            ;; Graphic display with mocked create-image.
            (let ((calls nil)
                  (djot-inline-image-max-width 480))
              (cl-letf (((symbol-function 'display-graphic-p)
                         (lambda (&rest _) t))
                        ((symbol-function 'create-image)
                         (lambda (file &optional _type _data-p &rest props)
                           (push (cons file props) calls)
                           (append (list 'image :file file) props))))
                (djot-toggle-inline-images)
                (should djot--inline-images-active)
                (let ((ovs (djot--image-overlays-in (point-min) (point-max))))
                  (should (= (length ovs) 7))
                  (should (= (length calls) 7))
                  (dolist (ov ovs)
                    (let ((disp (overlay-get ov 'display)))
                      (should (eq (car disp) 'image))
                      (should (= (plist-get (cdr disp) :max-width) 480))))
                  ;; Verify empty-label and percent-encoded paths resolved.
                  (let ((files (mapcar (lambda (ov)
                                         (overlay-get ov 'djot-image-file))
                                       ovs)))
                    (should (member f-two files))
                    (should (member f-ref files))
                    (should (member f-zh files))))
                ;; Positive prefix forces reload with updated width setting.
                (setq calls nil
                      djot-inline-image-max-width 'original)
                (djot-toggle-inline-images '(4))
                (should (= (length calls) 7))
                (dolist (call calls)
                  (should-not (plist-member (cdr call) :max-width)))
                ;; Toggling off removes all overlays and local hook.
                (djot-toggle-inline-images)
                (should-not djot--inline-images-active)
                (should (null (djot--image-overlays-in (point-min)
                                                       (point-max))))
                (should-not (memq #'djot--image-after-change
                                  after-change-functions))))))
      (delete-directory dir t))))

(ert-deftest djot-mode-test-inline-images-local-only ()
  "Reject network targets before testing for a local file."
  (let ((real-expand (symbol-function 'expand-file-name)) checked)
    (cl-letf (((symbol-function 'file-regular-p)
               (lambda (file) (push file checked) t))
              ((symbol-function 'file-readable-p) (lambda (_) t))
              ((symbol-function 'expand-file-name)
               (lambda (path &optional dir)
                 (cond
                  ((equal path "shared.png") "//host/share/p.png")
                  ((equal path "remote.png") "/ssh:host:/p.png")
                  ((string-match-p "\\`[/\\\\][/\\\\]" path) path)
                  (t (funcall real-expand path dir))))))
      (dolist (target '("//host/share/p.png" "\\\\host\\share\\p.png"
                        "%2f%2Fhost/share/p.png" "%5C%5Chost%5Cshare%5Cp.png"
                        "file:////host/share/p.png" "file://host/share/p.png"
                        "https://example.invalid/p.png" "shared.png"))
        (should-not (djot--image-resolve-file target)))
      (cl-letf (((symbol-function 'file-remote-p) (lambda (_) t)))
        (should-not (djot--image-resolve-file "remote.png")))
      (should-not checked)
      (let* ((default-directory (expand-file-name "/"))
             (buffer-file-name nil)
             (abs (expand-file-name "photo.png"))
             (url (if (string-prefix-p "/" abs) abs (concat "/" abs))))
        (dolist (target (list "photo.png" abs (concat "file://" url)
                              (concat "file://localhost" url)))
          (should (equal (djot--image-resolve-file target) abs)))))))

(ert-deftest djot-mode-test-inline-images-pending ()
  "Keep repaint bounds for Font Lock and cancel idle work on every exit."
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
            ((symbol-function 'djot--image-resolve-file) #'identity)
            ((symbol-function 'djot--image-create)
             (lambda (file _) (list 'image :file file))))
    (dolist (exit '(disable switch kill))
      ;; Temporary buffers suppress kill hooks.  Use an ordinary buffer.
      (let ((buffer (generate-new-buffer " *djot-image*")) timer overlay)
        (unwind-protect
            (with-current-buffer buffer
              (insert "Word here ![](pic.png)\n\nOther.\n")
              (djot-mode)
              (djot-toggle-inline-images)
              (setq overlay (car (djot--image-overlays-in 1 (point-max))))
              (should (overlayp overlay))
              (djot--edit-take-damage)
              (goto-char 6)
              (insert "a")
              (let ((pending djot--image-refresh-timer))
                (insert "b")
                (should (eq pending djot--image-refresh-timer))
                (timer-event-handler pending)
                (should-not djot--image-refresh-timer)
                (should-not (memq pending timer-idle-list)))
              (should (equal (djot--edit-take-damage)
                             (cons 1 (1+ (line-end-position)))))
              (should (overlay-buffer overlay))
              (insert "c")
              (setq timer djot--image-refresh-timer)
              (should (memq timer timer-idle-list))
              (narrow-to-region 1 4)
              (pcase exit
                ('disable (djot-toggle-inline-images))
                ('switch (text-mode)))
              (unless (eq exit 'kill)
                (should-not (overlay-buffer overlay))
                (should-not (memq timer timer-idle-list))))
          (kill-buffer buffer))
        (should-not (overlay-buffer overlay))
        (should-not (memq timer timer-idle-list))))))

(ert-deftest djot-mode-test-inline-images-lifecycle ()
  "Verify read-only, narrowing, incremental refresh, and mode cleanup."
  (let* ((dir (make-temp-file "djot-img-life-" t))
         (f-one (expand-file-name "one.png" dir))
         (f-two (expand-file-name "two.png" dir))
         (f-ref (expand-file-name "ref.png" dir)))
    (unwind-protect
        (progn
          (dolist (f (list f-one f-two f-ref))
            (with-temp-file f (insert "png")))
          (let ((created 0))
            (cl-letf (((symbol-function 'display-graphic-p)
                       (lambda (&rest _) t))
                      ((symbol-function 'create-image)
                       (lambda (file &optional _type _data-p &rest props)
                         (setq created (1+ created))
                         (append (list 'image :file file) props))))
              ;; Startup option enables inline images automatically.
              (let ((djot-startup-with-inline-images t))
                (with-temp-buffer
                  (setq default-directory (file-name-as-directory dir))
                  (insert "![](./one.png)\n")
                  (djot-mode)
                  (should djot--inline-images-active)
                  (should (= (length (djot--image-overlays-in
                                      (point-min) (point-max)))
                             1))))
              (with-temp-buffer
                (setq default-directory (file-name-as-directory dir)
                      created 0)
                (insert "# One\n\nIntro text.\n\n![a][r]\n\n"
                        "# Two\n\n![](./two.png)\n\n"
                        "[r]: ./ref.png\n")
                (djot-mode)
                ;; Narrow to section One in read-only mode.
                (goto-char 1)
                (search-forward "# Two")
                (let ((sec2 (match-beginning 0)))
                  (narrow-to-region 1 sec2)
                  (setq buffer-read-only t)
                  (djot-toggle-inline-images)
                  (should (= (length (djot--image-overlays-in
                                      (point-min) (point-max)))
                             1))
                  (save-restriction
                    (widen)
                    (should (= (length (djot--image-overlays-in
                                        (point-min) (point-max)))
                               1)))
                  ;; Toggle off while still read-only clears overlays.
                  (djot-toggle-inline-images)
                  (should (null (djot--image-overlays-in
                                 (point-min) (point-max))))
                  (setq buffer-read-only nil)
                  (widen))
                ;; Full buffer display + edit reuse & invalidation.
                (setq created 0)
                (djot-toggle-inline-images)
                (should (= created 2))
                ;; Unrelated prose edit reuses unchanged overlays.
                (goto-char 1)
                (search-forward "Intro")
                (insert " more")
                (timer-event-handler djot--image-refresh-timer)
                (should (= created 2))
                (should (= (length (djot--image-overlays-in
                                    (point-min) (point-max)))
                           2))
                ;; Wrapping image in a code fence removes its overlay.
                (goto-char 1)
                (search-forward "![](./two.png)")
                (beginning-of-line)
                (insert "```\n")
                (end-of-line)
                (insert "\n```")
                (timer-event-handler djot--image-refresh-timer)
                (should (= (length (djot--image-overlays-in
                                    (point-min) (point-max)))
                           1))
                ;; Changing link definition invalidates reference image.
                (goto-char 1)
                (search-forward "./ref.png")
                (replace-match "./missing.png" t t)
                (timer-event-handler djot--image-refresh-timer)
                (should (null (djot--image-overlays-in
                               (point-min) (point-max))))
                ;; Restore definition and verify major-mode cleanup.
                (goto-char 1)
                (search-forward "./missing.png")
                (replace-match "./ref.png" t t)
                (timer-event-handler djot--image-refresh-timer)
                (should (= (length (djot--image-overlays-in
                                    (point-min) (point-max)))
                           1))
                (text-mode)
                (should-not djot--inline-images-active)
                (should-not djot--image-refresh-timer)
                (should-not (memq #'djot--image-after-change
                                  after-change-functions))
                (should (null (djot--image-overlays-in
                               (point-min) (point-max))))))))
      (delete-directory dir t))))

(ert-deftest djot-mode-test-lint-orphan-caption ()
  "Report orphan captions in `djot-lint' while sparing table captions."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "intro\n\n^ lost\n\n|a|\n|-|\n^ kept\n\n[r]: /u\n\n"
              "^ detached\n\n> ^ quoted\n\n[^u]: ^ unused\n")
      (djot-mode)
      (let (report)
        (unwind-protect
            (progn
              (should (equal (mapcar
                              (lambda (item)
                                (list (nth 2 item)
                                      (buffer-substring-no-properties
                                       (car item) (cadr item))))
                              (djot--lint-collect))
                             '(("Orphan caption (ignored without a table)"
                                "^ lost")
                               ("Orphan caption (ignored without a table)"
                                "^ detached")
                               ("Orphan caption (ignored without a table)"
                                "^ quoted")
                               ("Orphan caption (ignored without a table)"
                                "^ unused"))))
              (setq report (djot-lint))
              (should (string-search "Orphan caption" (buffer-string))))
          (when (buffer-live-p report) (kill-buffer report)))))))

(ert-deftest djot-mode-test-navigation-overrides-and-readonly-prompts ()
  "Verify migrated link lookups, href/src overrides, and read-only prompts."
  ;; 1. Migrated link-at-point edge cases (image note, autolinks, CRLF, breaks).
  (with-temp-buffer
    (insert "![[^n]](img.png)\n\n[^n]: note\n")
    (djot-mode)
    (goto-char 4)
    (should (equal (djot--link-at-point) "img.png")))
  (dolist (inc '(nil t))
    (with-temp-buffer
      (insert "> See <https://example.com> and <user@example.com> and "
              "[site](https://a.test) and [^n].\n>\n> [^n]: note\n")
      (djot-mode)
      (unless inc (djot-incremental-mode -1))
      (goto-char (+ 2 (string-search "https://example.com" (buffer-string))))
      (should (equal (djot--link-at-point) "https://example.com"))
      (goto-char (+ 2 (string-search "user@example.com" (buffer-string))))
      (should (equal (djot--link-at-point) "mailto:user@example.com"))
      (goto-char (+ 2 (string-search "site" (buffer-string))))
      (should (equal (djot--link-at-point) "https://a.test"))
      (goto-char (+ 2 (string-search "[^n]" (buffer-string))))
      (should (integerp (djot--link-at-point)))))
  (with-temp-buffer
    (insert "[a](u)[b](v)!")
    (djot-mode)
    (goto-char 1)
    (should (equal (djot--link-at-point) "u"))
    (goto-char 7)
    (should (equal (djot--link-at-point) "v"))
    (goto-char 13)
    (should-not (djot--link-at-point)))
  (with-temp-buffer
    (insert "> [a *中*\r\n> ![\"b\"](p) `c`{%x%}][]\r\n\r\n[a 中 b c]: /t")
    (djot-mode)
    (goto-char 16)
    (should (equal (djot--link-at-point) "p"))
    (goto-char 24)
    (should (equal (djot--link-at-point) 38)))
  (with-temp-buffer
    (insert "[a b][]\n\n# a\nb\n\n[a b][]")
    (djot-mode)
    (dolist (op '(initial hard soft))
      (goto-char (point-min))
      (search-forward "# a")
      (let ((heading (line-beginning-position)))
        (pcase op
          ('hard (insert "\\"))
          ('soft (delete-char 1)))
        (goto-char (point-min))
        (should (equal (djot--link-at-point) heading))
        (goto-char (point-max))
        (should (equal (djot--link-at-point) heading)))))
  ;; 2. Explicit lowercase `href' / `src' overrides across navigation, Eldoc,
  ;;    and inline image target extraction.
  (with-temp-buffer
    (insert "# Target\n\n# Other\n\n"
            "[go](wrong.dj){href=\"right.dj\"}\n"
            "[anc](#missing){href=\"#Target\"}\n"
            "[Target][]{href=\"#Other\"}\n"
            "[r1][ref]{href=\"over.dj\"}\n"
            "![i1](wrong.png){src=\"right.png\"}\n"
            "![i2][imgref]{src=\"over.png\"}\n"
            "![i3\ncont](wrong.png){src=\"multi.png\"}\n\n"
            "{href=\"def.dj\"}\n[ref]: raw.dj\n\n"
            "{src=\"def.png\"}\n[imgref]: raw.png\n")
    (djot-mode)
    (let ((target-pos (save-excursion
                        (goto-char 1) (search-forward "# Target")
                        (match-beginning 0)))
          (other-pos (save-excursion
                       (goto-char 1) (search-forward "# Other")
                       (match-beginning 0))))
      (goto-char 1) (search-forward "go")
      (should (equal (djot--link-at-point) "right.dj"))
      (should (equal (djot--eldoc-function) "Link: right.dj"))
      (goto-char 1) (search-forward "anc")
      (should (equal (djot--link-at-point) target-pos))
      (should (equal (djot--eldoc-function) "#Target -> # Target"))
      (goto-char 1) (search-forward "[Target][]") (backward-char 4)
      (should (equal (djot--link-at-point) other-pos))
      (should (equal (djot--eldoc-function)
                     "[Target] -> #Other (# Other)"))
      (goto-char 1) (search-forward "r1")
      (should (equal (djot--eldoc-function) "[ref] -> over.dj"))
      (let ((links-cell (cons nil nil))
            (doc-cell (cons nil nil))
            (rows (djot--image-collect-rows (point-min) (point-max))))
        (should (equal (mapcar (lambda (r)
                                 (djot--image-extract-target
                                  (nth 0 r) (nth 1 r) (nth 2 r)
                                  links-cell doc-cell))
                               rows)
                       '("right.png" "over.png" "multi.png"))))))
  ;; 3. Read-only rejection precedes prompts; interactive footnote scans once.
  (with-temp-buffer
    (insert "Body.\n\n[^1]: first\n")
    (djot-mode)
    (setq buffer-read-only t)
    (let ((prompts 0))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (setq prompts (1+ prompts)) ""))
                ((symbol-function 'read-string)
                 (lambda (&rest _) (setq prompts (1+ prompts)) ""))
                ((symbol-function 'read-char-choice)
                 (lambda (&rest _) (setq prompts (1+ prompts)) ?s)))
        (dolist (cmd '(djot-insert-link
                       djot-insert-footnote
                       djot-insert-code-block
                       djot-insert-structure-template))
          (should-error (call-interactively cmd) :type 'buffer-read-only))
        (should (= prompts 0))))
    (setq buffer-read-only nil)
    (goto-char 5)
    (let ((scans 0)
          (orig (symbol-function 'djot--edit-parser)))
      (cl-letf (((symbol-function 'djot--edit-parser)
                 (lambda (&rest args)
                   (setq scans (1+ scans))
                   (apply orig args)))
                ((symbol-function 'read-string)
                 (lambda (_prompt &optional _init _hist default) default)))
        (call-interactively #'djot-insert-footnote)
        (should (= scans 1))
        (should (vectorp djot--defs-cache))
        (should (string-search "[^2]" (buffer-string)))))))

(ert-deftest djot-mode-test-autolink-clone-and-command-edges ()
  "Verify autolink overrides, cloned indirect cleanup, and command guards."
  ;; 1. Autolink `{href=...}' overrides and unresolved ref `{href/src=...}'.
  (with-temp-buffer
    (insert "<https://a.test>{href=\"#Sec\"}\n"
            "<a@b.test>{%c%}{href=\"https://b.test\"}\n"
            "<https://c.test>{HREF=\"#Sec\"}\n"
            "<https://d.test>{href=\"\"}\n"
            "[u][missing]{href=\"b.dj\"}\n"
            "![i][missing]{src=\"b.png\"}\n\n"
            "# Sec\n")
    (djot-mode)
    (let ((sec-pos (save-excursion
                     (goto-char 1) (search-forward "# Sec")
                     (match-beginning 0))))
      (goto-char 3)
      (should (equal (djot--link-at-point) sec-pos))
      (should (equal (djot--eldoc-function) "#Sec -> # Sec"))
      (should (equal (substring-no-properties
                      (xref-backend-identifier-at-point 'djot))
                     "#Sec"))
      (should (equal (djot--xref-references "#Sec") '(1)))
      (should-not (djot--xref-references "https://a.test"))
      (goto-char 1) (search-forward "a@b.test")
      (should (equal (djot--link-at-point) "https://b.test"))
      (should (equal (djot--eldoc-function) "Link: https://b.test"))
      (should (equal (djot--xref-references "https://b.test") '(31)))
      (goto-char 1) (search-forward "c.test")
      (should (equal (djot--link-at-point) "https://c.test"))
      (goto-char 1) (search-forward "d.test")
      (should-not (djot--link-at-point))
      (should-not (djot--eldoc-function))
      (should-not (xref-backend-identifier-at-point 'djot))
      (goto-char 1) (search-forward "[u]") (backward-char 1)
      (should (equal (djot--link-at-point) "b.dj"))
      (goto-char 1) (search-forward "![i]") (backward-char 1)
      (should (equal (djot--link-at-point) "b.png"))))
  (with-temp-buffer
    (insert "<https://a.test>{href=\"#missing\"}\n")
    (djot-mode)
    (should (equal (djot--lint-collect)
                   '((1 34 "Unknown document anchor #missing")))))
  ;; 2. `fill-paragraph' inside inline markup of a top-level attributed block.
  (with-temp-buffer
    (insert "{.note}\n"
            "This is a *very long attributed paragraph* that exceeds column.\n")
    (djot-mode)
    (setq fill-column 40)
    (goto-char 22)
    (fill-paragraph)
    (should (string-prefix-p "{.note}\nThis is a *very long" (buffer-string))))
  ;; 3. Killing a cloned indirect buffer keeps base sessions, markup & timers.
  (let ((base (generate-new-buffer "djot-clone-base"))
        ind edit-buf)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "# H\n\n*bold*\n\n```elisp\n(+ 1 2)\n```\n")
            (djot-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (djot-toggle-markup-hiding 1)
            (font-lock-ensure)
            (goto-char (1+ (string-search "(+ 1 2)" (buffer-string))))
            (djot-edit-code-block))
          (with-current-buffer base
            (setq edit-buf
                  (djot--src-session-edit-buf (car djot--src-edit-sessions))
                  djot--inline-images-active t
                  djot--image-refresh-timer
                  (run-with-idle-timer 30 nil #'ignore)))
          (setq ind (make-indirect-buffer base "djot-clone-ind" t))
          (kill-buffer ind)
          (with-current-buffer base
            (should (= (length djot--src-edit-sessions) 1))
            (should (eq (get-text-property 6 'invisible) 'djot-markup))
            (should (memq djot--image-refresh-timer timer-idle-list)))
          (with-current-buffer edit-buf
            (goto-char (point-max))
            (insert "3\n")
            (djot-src-edit-save))
          (with-current-buffer base
            (should (string-search "(+ 1 2)\n3\n" (buffer-string)))))
      (when (buffer-live-p edit-buf) (kill-buffer edit-buf))
      (when (buffer-live-p ind) (kill-buffer ind))
      (when (buffer-live-p base)
        (with-current-buffer base
          (when (timerp djot--image-refresh-timer)
            (cancel-timer djot--image-refresh-timer)))
        (kill-buffer base))))
  ;; 4. Narrowed `djot-meta-return', read-only fold safety, nested list M-RET.
  (with-temp-buffer
    (insert "{.cls}\n# Heading\n\nBody\n")
    (djot-mode)
    (narrow-to-region 1 6)
    (goto-char 2)
    (should-error (djot-meta-return) :type 'user-error)
    (widen)
    (should (equal (buffer-string) "{.cls}\n# Heading\n\nBody\n"))
    (goto-char 9)
    (djot-cycle)
    (should (djot--fold-overlays-in (point-min) (point-max)))
    (let ((buffer-read-only t))
      (should-error (djot-meta-return) :type 'buffer-read-only)
      (should-error (djot-insert-heading-respect-content)
                    :type 'buffer-read-only))
    (should (djot--fold-overlays-in (point-min) (point-max))))
  (with-temp-buffer
    (insert "1. - a\n")
    (djot-mode)
    (goto-char 6)
    (djot-meta-return)
    (should (equal (buffer-string) "1. - a\n   - \n")))
  ;; 5. Footnote whitespace normalization, bracket validation & list renumber.
  (with-temp-buffer
    (insert "Body.\n\n[^a b]: original\n")
    (djot-mode)
    (goto-char 5)
    (djot-insert-footnote "a  b")
    (should (equal (buffer-string) "Body[^a  b].\n\n[^a b]: original\n"))
    (dolist (bad '("a[b" "a]b" "a\\" "   "))
      (should-error (djot-insert-footnote bad) :type 'user-error)))
  (with-temp-buffer
    (insert "3. a\n4. b\n")
    (djot-mode)
    (goto-char 1)
    (should-error (djot-renumber-list -1) :type 'user-error)
    (djot-renumber-list 0)
    (should (equal (buffer-string) "0. a\n1. b\n"))))

(ert-deftest djot-mode-test-defs-cache-and-local-resolution ()
  "Verify per-tick definitions snapshot reuse, invalidation and note parity."
  ;; 1. One full scan serves repeated defs, Eldoc, link, fragment & CAPF calls.
  (with-temp-buffer
    (insert "# Sec\n\n"
            "See [ext](https://ext.test), [ref][r1], [Sec][], "
            "[anc](#Sec), and [^fn1].\n\n"
            "[r1]: https://one.test\n\n"
            "[^fn1]: Note with [ back ][r1].\n\n"
            "Tail [lbl][r")
    (djot-mode)
    (djot-buffer-events)
    (let ((full-scans 0)
          (orig (symbol-function 'djot--scan-document)))
      (cl-letf (((symbol-function 'djot--scan-document)
                 (lambda (&rest args)
                   (setq full-scans (1+ full-scans))
                   (apply orig args))))
        ;; Plain external inline link needs zero full-document scans.
        (goto-char 1) (search-forward "ext")
        (should (equal (djot--link-at-point) "https://ext.test"))
        (should (equal (djot--eldoc-function) "Link: https://ext.test"))
        (should (= full-scans 0))
        ;; First document-wide lookup populates `djot--defs-cache'; all
        ;; subsequent queries at the same tick reuse it with 0 extra scans.
        (goto-char 1) (search-forward "[ref]")
        (let ((r1-pos (save-excursion
                        (goto-char 1) (search-forward "[r1]:")
                        (match-beginning 0)))
              (fn-pos (save-excursion
                        (goto-char 1) (search-forward "[^fn1]:")
                        (match-beginning 0))))
          (should (equal (djot--eldoc-function) "[r1] -> https://one.test"))
          (should (= full-scans 1))
          (should (equal (djot--link-at-point) r1-pos))
          (goto-char 1) (search-forward "[Sec][]") (backward-char 3)
          (should (equal (djot--eldoc-function) "[Sec] -> #Sec (# Sec)"))
          (should (equal (djot--link-at-point) 1))
          (goto-char 1) (search-forward "#Sec")
          (should (equal (djot--eldoc-function) "#Sec -> # Sec"))
          (should (equal (djot--link-at-point) 1))
          (should (equal (djot--link-at-point "Sec") 1))
          (goto-char 1) (search-forward "[^fn1].") (backward-char 3)
          (should (equal (djot--eldoc-function)
                         "[^fn1]: Note with [ back ][r1]."))
          (should (equal (djot--link-at-point) fn-pos))
          (goto-char 1) (search-forward "back")
          (should (equal (djot--eldoc-function) "[r1] -> https://one.test"))
          (should (equal (djot--link-at-point) r1-pos))
          (should (hash-table-p (djot--xref-definitions-table)))
          (should (hash-table-p (djot--xref-definitions-table t)))
          (goto-char (point-max))
          (should (djot--completion-at-point))
          ;; Narrowed queries at the same tick also hit the cached snapshot.
          (save-restriction
            (goto-char 1) (search-forward "See ")
            (narrow-to-region (line-beginning-position) (line-end-position))
            (search-forward "[ref]")
            (should (equal (djot--eldoc-function) "[r1] -> https://one.test"))
            (should (equal (djot--link-at-point) r1-pos)))
          (should (= full-scans 1)))
        ;; Editing invalidates the snapshot cleanly on the next lookup.
        (goto-char 1) (search-forward "https://one.test")
        (replace-match "https://two.test" t t)
        (goto-char 1) (search-forward "[ref]")
        (should (equal (djot--eldoc-function) "[r1] -> https://two.test"))
        (should (= full-scans 2)))))
  ;; 2. Incremental vs non-incremental parity on shadowed & nested footnotes,
  ;; mid-escape narrowing, cloned indirect buffers, and mode cleanup.
  (with-temp-buffer
    (insert "[^dup]:\n  Shadowed [s][r1]\n  [^inner]: [in][r1]\n\n"
            "::: box\nSee [^dup].\n\n[^dup]:\n  Boxed [b][r1]\n:::\n\n"
            "[^dup]:\n  Winning [w][r1]\n\n"
            "\\[esc](https://esc.test)\n\n"
            "[r1]: https://ok.test\n")
    (djot-mode)
    (let ((probes nil))
      (dolist (needle '("[s]" "[in]" "[b]" "[w]"))
        (goto-char 1) (search-forward needle) (backward-char 1)
        (push (point) probes))
      (dolist (p (nreverse probes))
        (goto-char p)
        (let ((inc-link (djot--link-at-point))
              (inc-eldoc (djot--eldoc-function)))
          (djot-incremental-mode -1)
          (should (equal (djot--link-at-point) inc-link))
          (should (equal (djot--eldoc-function) inc-eldoc))
          (djot-incremental-mode 1))))
    ;; Narrowing right after `\' must not turn `\[esc](...)' into a live link.
    (goto-char 1) (search-forward "\\[esc]")
    (save-restriction
      (narrow-to-region (1+ (match-beginning 0)) (line-end-position))
      (goto-char (point-min)) (forward-char 1)
      (should-not (djot--link-at-point))
      (should-not (djot--eldoc-function)))
    (should (vectorp djot--defs-cache))
    (let ((ind (make-indirect-buffer (current-buffer) "*djot-defs-ind*" t)))
      (unwind-protect
          (progn
            (with-current-buffer ind
              (should-not djot--defs-cache)
              (should (hash-table-p (djot--xref-definitions-table)))
              (should (eq (aref djot--defs-cache 0) ind)))
            (kill-buffer ind)
            (should (eq (aref djot--defs-cache 0) (current-buffer))))
        (when (buffer-live-p ind) (kill-buffer ind))))
    (fundamental-mode)
    (should-not djot--defs-cache)))

(ert-deftest djot-mode-test-lint-tight-list-paragraph-attrs ()
  "Report omitted tight-list paragraph attributes and exclude dead anchors."
  ;; 1. Omitted tight-list paragraph attrs + dead `#H' anchor + Lint jump.
  (with-temp-buffer
    (insert "- {#H .note}\n  b\n- c\n\nSee [jump](#H).\n")
    (djot-mode)
    (should (equal (djot--lint-collect)
                   '((3 13 "Paragraph attributes omitted in tight list")
                     (27 37 "Unknown document anchor #H"))))
    (let ((src (current-buffer))
          report)
      (unwind-protect
          (progn
            (setq report (djot-lint))
            (push-button)
            (should (eq (current-buffer) src))
            (should (= (point) 3)))
        (when (buffer-live-p report) (kill-buffer report)))))
  ;; 2. Stacked multi-line attrs, referenced footnote, and nested tight `<dd>'.
  (with-temp-buffer
    (insert "- {.a}\n  {#b}\n  body\n- next\n")
    (djot-mode)
    (should (equal (djot--lint-collect)
                   '((3 14 "Paragraph attributes omitted in tight list")))))
  (with-temp-buffer
    (insert "Ref [^1] and [fn](#FN).\n\n"
            "[^1]:\n  - {#FN}\n    note\n  - two\n")
    (djot-mode)
    (should (equal (mapcar #'caddr (djot--lint-collect))
                   '("Unknown document anchor #FN"
                     "Paragraph attributes omitted in tight list"))))
  (with-temp-buffer
    (insert "- : term\n\n    {#DL}\n    def\n- next\n\n[dl](#DL)\n")
    (djot-mode)
    (should (equal (mapcar #'caddr (djot--lint-collect))
                   '("Paragraph attributes omitted in tight list"
                     "Unknown document anchor #DL"))))
  ;; 3. Comment/empty braces, inline span, loose list, and LIST-05 quote/div.
  (with-temp-buffer
    (insert "- {% only comment %}\n  a\n"
            "- {}\n  b\n"
            "- [c]{#S .note}\n"
            "- > {#Q .note}\n  > quoted\n"
            "- ::: box\n  {#D .note}\n  boxed\n  :::\n\n"
            "- {#L .note}\n  loose\n\n- two\n\n"
            "Jump [s](#S), [q](#Q), [d](#D), [l](#L).\n")
    (djot-mode)
    (should-not (djot--lint-collect))))

(ert-deftest djot-mode-test-interactive-usability-guards ()
  "Verify definition/folded M-RET, table guards, ordered move and inline span."
  ;; 1. Multi-line definition item M-RET keeps its body attached to the term.
  (with-temp-buffer
    (insert ": Term 1\n\n  Body 1.\n\n: Term 2\n\n  Body 2.\n")
    (djot-mode)
    (buffer-enable-undo)
    (undo-boundary)
    (goto-char 1)
    (search-forward "Term 1")
    (djot-meta-return)
    (insert "Term new")
    (undo-boundary)
    (should (equal (buffer-string)
                   (concat ": Term 1\n\n  Body 1.\n\n: Term new\n\n"
                           ": Term 2\n\n  Body 2.\n")))
    (undo 1)
    (should (equal (buffer-string)
                   ": Term 1\n\n  Body 1.\n\n: Term 2\n\n  Body 2.\n"))
    (goto-char 1)
    (search-forward "Body 1")
    (djot-meta-return)
    (insert "After body")
    (should (equal (buffer-string)
                   (concat ": Term 1\n\n  Body 1.\n\n: After body\n\n"
                           ": Term 2\n\n  Body 2.\n"))))
  (with-temp-buffer
    (insert "> : Quoted\n>\n>   Def body.\n")
    (djot-mode)
    (goto-char 1)
    (search-forward "Quoted")
    (djot-meta-return)
    (insert "Next")
    (should (equal (buffer-string)
                   "> : Quoted\n>\n>   Def body.\n>\n> : Next\n")))
  (with-temp-buffer
    (insert ": Term 1\n\n  Body 1.\n")
    (djot-mode)
    (narrow-to-region 1 10)
    (goto-char 5)
    ;; Body is outside narrowing, so only ": Term 1\n" is visible here.
    (djot-meta-return)
    (should (equal (buffer-string) ": Term 1\n: \n")))
  ;; 2. M-RET on a folded section heading inserts after the full subtree.
  (with-temp-buffer
    (insert "## One\n\nBody one.\n\n### Child\n\nChild body.\n\n## Two\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (end-of-line)
    (djot-meta-return)
    (insert "Inserted")
    (should (equal (buffer-string)
                   (concat "## One\n\nBody one.\n\n### Child\n\n"
                           "Child body.\n\n## Inserted\n\n## Two\n"))))
  ;; 3. Table delete/insert row guards protect separator and header rows.
  (with-temp-buffer
    (insert "| H1 | H2 |\n|---|:---:|\n| a | b |\n| c | d |\n")
    (djot-mode)
    (goto-char 1)
    (search-forward "H1")
    (should-error (djot-table-delete-row) :type 'user-error)
    (djot-table-insert-row)
    (should (equal (buffer-string)
                   (concat "| H1 | H2 |\n"
                           "|----|:--:|\n"
                           "|    |    |\n"
                           "| a  | b  |\n"
                           "| c  | d  |\n")))
    (goto-char 1)
    (search-forward ":--:")
    (should-error (djot-table-delete-row) :type 'user-error)
    (should-error (djot-table-insert-row t) :type 'user-error))
  ;; 4. Ordered list moves renumber sequentially and C-c C-c forwards prefix.
  (with-temp-buffer
    (insert "9. nine\n10. ten\n11. eleven\n")
    (djot-mode)
    (buffer-enable-undo)
    (undo-boundary)
    (goto-char 1)
    (search-forward "10. ")
    (djot-move-up)
    (undo-boundary)
    (should (equal (buffer-string) "9. ten\n10. nine\n11. eleven\n"))
    (should (looking-at-p "ten"))
    (undo 1)
    (should (equal (buffer-string) "9. nine\n10. ten\n11. eleven\n"))
    (goto-char 1)
    (let ((current-prefix-arg 1))
      (call-interactively #'djot-ctrl-c-ctrl-c))
    (should (equal (buffer-string) "1. nine\n2. ten\n3. eleven\n"))
    (let ((current-prefix-arg -1))
      (should-error (call-interactively #'djot-ctrl-c-ctrl-c)
                    :type 'user-error)))
  (with-temp-buffer
    (insert "a) alpha\nb) beta\n")
    (djot-mode)
    (goto-char 1)
    (search-forward "beta")
    (djot-move-up)
    (should (equal (buffer-string) "a) beta\nb) alpha\n")))
  ;; 5. Inline markup toggle rejects regions spanning blank lines.
  (with-temp-buffer
    (insert "Para one\n\nPara two\n")
    (djot-mode)
    (let ((transient-mark-mode t))
      (push-mark 1 t t)
      (goto-char (point-max))
      (should-error (djot-toggle-strong) :type 'user-error)
      (should-error (djot-toggle-code) :type 'user-error)
      (should (use-region-p))
      (should (equal (buffer-string) "Para one\n\nPara two\n"))
      ;; Trailing newline without interior blank line stays outside non-code.
      (erase-buffer)
      (insert "hello\n")
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-toggle-strong)
      (should (equal (buffer-string) "*hello*\n")))))

(ert-deftest djot-mode-test-short-fence-local-edits ()
  "Keep 1-2 leading backticks/tildes local while guarding 3+ fences."
  (let* ((rebuilds 0)
         (target nil)
         (count-rebuild (lambda (&rest _)
                          (when (eq (current-buffer) target)
                            (setq rebuilds (1+ rebuilds))))))
    (advice-add 'djot--edit-rebuild :before count-rebuild)
    (unwind-protect
        (dolist (case '(("`code` tail\n\n# End\n" "`code`")
                        ("> `code` tail\n\n# End\n" "`code`")
                        ("- `code` tail\n\n# End\n" "`code`")
                        (": term\n\n  ~sub~ tail\n\n# End\n" "~sub~")))
          (with-temp-buffer
            (setq target (current-buffer))
            (insert (car case))
            (djot-mode)
            (setq-local font-lock-mode t)
            (font-lock-mode-internal t)
            (unwind-protect
                (progn
                  (font-lock-ensure)
                  (setq rebuilds 0)
                  (goto-char 1)
                  (search-forward (cadr case))
                  ;; Delete back to the single leading delimiter.
                  (dotimes (_ (1- (length (cadr case))))
                    (delete-char -1)
                    (should (consp (djot--edit-provisional-damage
                                    (point) (point))))
                    (font-lock-ensure (line-beginning-position)
                                      (line-end-position))
                    (should (= rebuilds 0))
                    (should (equal (djot-buffer-events)
                                   (djot-parse (buffer-string))))
                    (should (equal (djot-mode-test--faces)
                                   (djot-mode-test--fresh-faces)))))
              (font-lock-mode -1))))
      (advice-remove 'djot--edit-rebuild count-rebuild)))
  ;; Counterexamples: joining into 3 backticks or deleting leading ` must
  ;; fall back safely and match a fresh parse and fontification.
  (dolist (src '("`a``\n\n# End\n" "> `a``\n\n# End\n"))
    (with-temp-buffer
      (insert src)
      (djot-mode)
      (setq-local font-lock-mode t)
      (font-lock-mode-internal t)
      (unwind-protect
          (progn
            (font-lock-ensure)
            (goto-char 1)
            (search-forward "a")
            (delete-char -1)
            (should-not (djot--edit-provisional-damage (point) (point)))
            (font-lock-ensure)
            (should (equal (djot-buffer-events)
                           (djot-parse (buffer-string))))
            (should (equal (djot-mode-test--faces)
                           (djot-mode-test--fresh-faces))))
        (font-lock-mode -1))))
  ;; Removing a leading ` that exposes a heading must rebuild cleanly.
  (with-temp-buffer
    (insert "`# Title\n\nBody\n")
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (font-lock-ensure)
          (goto-char 1)
          (delete-char 1)
          (should-not (djot--edit-provisional-damage 1 1))
          (font-lock-ensure)
          (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
          (should (equal (djot-mode-test--faces)
                         (djot-mode-test--fresh-faces))))
      (font-lock-mode -1))))

(ert-deftest djot-mode-test-jit-lock-lazy-large-damage ()
  "Keep large damage off-screen under JIT Lock without stale faces."
  (let* ((filler (apply #'concat (make-list 300 "Plain filler paragraph.\n\n")))
         (buf (generate-new-buffer "Djot large JIT test"))
         (code-calls 0)
         (count-code (lambda (&rest _) (setq code-calls (1+ code-calls)))))
    (advice-add 'djot--font-lock-code-block :before count-code)
    (unwind-protect
        (with-current-buffer buf
          (insert "Intro para.\n\n``\n\n" filler
                  "~~~elisp\n(+ 1 2)\n~~~\n\n# Tail\n\n[^n]: *note*\n")
          (djot-mode)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (font-lock-ensure 1 300)
          ;; 1. Opening and closing a 3-backtick fence stays lazy off-screen.
          (goto-char 16)
          (setq code-calls 0)
          (insert "`")
          (font-lock-ensure 1 300)
          (should-not (get-text-property (- (point-max) 20) 'fontified))
          (setq code-calls 0)
          (delete-char -1)
          (font-lock-ensure 1 300)
          (should (= code-calls 0))
          (should-not (get-text-property (- (point-max) 20) 'fontified))
          (font-lock-ensure)
          (should (equal (djot-mode-test--faces)
                         (djot-mode-test--fresh-faces)))
          ;; 2. When off-screen regions still carry `fontified' t while actual
          ;; damage extends past `djot--font-lock-extend-limit', mark them nil.
          (goto-char 16)
          (insert "`")
          (with-silent-modifications
            (put-text-property (- (point-max) 30) (point-max) 'fontified t))
          (font-lock-ensure 1 300)
          (should-not (get-text-property (- (point-max) 5) 'fontified))
          (font-lock-ensure)
          (should (equal (djot-mode-test--faces)
                         (djot-mode-test--fresh-faces))))
      (advice-remove 'djot--font-lock-code-block count-code)
      (kill-buffer buf))))

(ert-deftest djot-mode-test-narrowed-hooks-and-folding-no-rebuild ()
  "Reuse widened cache in narrowed passive hooks and folding cycles."
  (let* ((rebuilds 0)
         (target nil)
         (on-rebuild (lambda (&rest _)
                       (when (eq (current-buffer) target)
                         (setq rebuilds (1+ rebuilds))))))
    (advice-add 'djot--edit-rebuild :before on-rebuild)
    (unwind-protect
        (with-temp-buffer
          (setq target (current-buffer))
          (insert "# Before\n\n"
                  "# Main\n\n"
                  "## Child 1\n\n"
                  "Text with *bold* and [see][r1].\n\n"
                  "## Child 2\n\n"
                  "- item one\n  cont line\n\n"
                  "```python\n# fake\n[code][r1]\n*fake*\n```\n\n"
                  "# After\n\n"
                  "[r1]: https://example.org/ok\n")
          (djot-mode)
          (let ((inhibit-message t)) (djot-toggle-markup-hiding 1))
          (setq-local font-lock-mode t)
          (font-lock-mode-internal t)
          (unwind-protect
              (progn
                (font-lock-ensure)
                (goto-char 1)
                (search-forward "# Main")
                (beginning-of-line)
                (djot-narrow-to-subtree)
                (setq rebuilds 0)
                (goto-char (point-min))
                (search-forward "bold")
                (djot--markup-reveal-update)
                (should-not (djot--eldoc-function))
                (should (equal (djot--current-heading-path)
                               "Main > Child 1"))
                (should (eq (djot--indent-line) 'noindent))
                (search-forward "[see]")
                (backward-char 2)
                (should (equal (djot--eldoc-function)
                               "[r1] -> https://example.org/ok"))
                (goto-char (point-min))
                (search-forward "cont line")
                (beginning-of-line)
                (djot--indent-line)
                (should (djot--meta-lr-key-filter 'cmd))
                (let ((inhibit-message t))
                  (djot-global-cycle)
                  (should (djot-mode-test--hidden-p "## Child 1"))
                  (djot-global-cycle)
                  (should-not (djot-mode-test--hidden-p "## Child 1"))
                  (should (djot-mode-test--hidden-p "Text with"))
                  (djot-global-cycle)
                  (should-not (djot-mode-test--hidden-p "Text with")))
                (goto-char (point-min))
                (search-forward "- item one")
                (beginning-of-line)
                (should (eq (djot--tab-key-filter nil) #'djot-cycle))
                (let ((inhibit-message t))
                  (djot-cycle)
                  (should (djot-mode-test--hidden-p "cont line"))
                  (djot-cycle)
                  (should-not (djot-mode-test--hidden-p "cont line")))
                ;; Zero temporary-buffer rebuilds across all narrowed actions.
                (should (= rebuilds 0))
                ;; Narrowing inside the fenced code block keeps `# fake' out
                ;; of breadcrumbs and blocks Eldoc/CAPF inside code.
                (widen)
                (goto-char 1)
                (search-forward "# fake")
                (let ((cbeg (line-beginning-position)))
                  (search-forward "*fake*")
                  (narrow-to-region cbeg (line-end-position)))
                (setq rebuilds 0)
                (goto-char (point-min))
                (should-not (djot--current-heading-path))
                (search-forward "[code][r1]")
                (backward-char 2)
                (should-not (djot--eldoc-function))
                (should-not (djot--completion-at-point))
                (should (= rebuilds 0)))
            (font-lock-mode -1)))
      (advice-remove 'djot--edit-rebuild on-rebuild))))

(ert-deftest djot-mode-test-defs-relocation-and-footnote-headings ()
  "Relocate definitions across local edits and honor footnote heading order."
  ;; 1. Without headings in footnotes, `djot--defs-snapshot' skips Pass 2,
  ;; and local non-heading edits shift definition positions with 0 scans.
  (let* ((scans 0)
         (nexts 0)
         (on-scan (lambda (&rest _) (setq scans (1+ scans))))
         (on-next (lambda (&rest _) (setq nexts (1+ nexts)))))
    (advice-add 'djot--scan-document :before on-scan)
    (advice-add 'djot-parser-next :before on-next)
    (unwind-protect
        (with-temp-buffer
          (insert "Editable intro words here.\n\n"
                  "See [go][ref], [sec](#Target), [^fn], and [try][r\n\n"
                  "# Target\n\n"
                  "[ref]: https://example.org/dest\n"
                  "[^fn]: Footnote body text\n")
          (djot-mode)
          (djot-block-at-point)
          (setq scans 0 nexts 0)
          (let ((snap (djot--defs-snapshot)))
            (should snap)
            (should (= scans 1))
            (should (= nexts 0)))
          ;; Local edits before definitions relocate all target offsets
          ;; without calling `djot--scan-document'.
          (setq scans 0)
          (goto-char 1)
          (insert "Added prefix ")
          (goto-char 1)
          (search-forward "[try][r")
          (dolist (ch '("e" "f"))
            (insert ch)
            (let ((capf (djot--completion-at-point)))
              (should capf)
              (should (member "ref" (nth 2 capf)))
              (should (member "Target" (nth 2 capf)))))
          (goto-char 1)
          (search-forward "[go][ref]")
          (backward-char 2)
          (should (equal (djot--eldoc-function)
                         "[ref] -> https://example.org/dest"))
          (should (= (djot--link-at-point)
                     (save-excursion
                       (goto-char 1)
                       (search-forward "[ref]:")
                       (match-beginning 0))))
          (goto-char 1)
          (search-forward "(#Target)")
          (backward-char 3)
          (should (= (djot--link-at-point)
                     (save-excursion
                       (goto-char 1)
                       (search-forward "# Target")
                       (match-beginning 0))))
          (should (= scans 0))
          ;; Renaming a single-line heading bumps `def-gen' and rescans.
          (goto-char 1)
          (search-forward "# Target")
          (replace-match "# Renamed" t t)
          (should (= (djot--link-at-point "Renamed")
                     (save-excursion
                       (goto-char 1)
                       (search-forward "# Renamed")
                       (match-beginning 0))))
          (should-not (djot--link-at-point "Target"))
          (should (= scans 1)))
      (advice-remove 'djot--scan-document on-scan)
      (advice-remove 'djot-parser-next on-next)))
  ;; 2. Headings inside footnotes keep published first-reference priority,
  ;; and unused footnote headings do not supply page anchors.
  (with-temp-buffer
    (insert "Ref [^b] then [^a].\n\n"
            "[^a]:\n  {#dup}\n  # From A\n\n"
            "[^b]:\n  {#dup}\n  # From B\n\n"
            "[^unused]:\n  {#dead}\n  # Hidden\n")
    (djot-mode)
    (let ((b-pos (save-excursion
                   (goto-char 1)
                   (search-forward "# From B")
                   (match-beginning 0))))
      (should (= (djot--link-at-point "dup") b-pos))
      (should-not (djot--link-at-point "dead")))))

(ert-deftest djot-mode-test-shadowed-notes-and-xref-reuse ()
  "Avoid fallback full scans on shadowed notes and definition xref lookups."
  (let ((scans 0))
    (let ((count-scan (lambda (&rest _) (setq scans (1+ scans)))))
      (advice-add 'djot--scan-document :before count-scan)
      (unwind-protect
          (with-temp-buffer
            (insert "# Intro\n\n"
                    "::: box\n"
                    "Plain [ext](https://example.org) and [ref][k].\n\n"
                    "[^dup]: Shadowed [dead][k]\n"
                    ":::\n\n"
                    "[^dup]: Winning [live][k]\n\n"
                    "[k]: /first\n"
                    "[k]: /second\n\n"
                    "## Tail Heading\n")
            (djot-mode)
            (djot-block-at-point)
            ;; Plain inline link in a block with a shadowed footnote needs
            ;; zero full-document scans under Eldoc.
            (setq scans 0)
            (goto-char 1)
            (search-forward "ext")
            (should (equal (djot--eldoc-function)
                           "Link: https://example.org"))
            (backward-char 1)
            (should (equal (djot--eldoc-function)
                           "Link: https://example.org"))
            (should (= scans 0))
            ;; Reference link and shadowed note body populate snapshot once
            ;; and never fall back on repeated cursor motion.
            (goto-char 1)
            (search-forward "[ref][k]")
            (backward-char 2)
            (should (equal (djot--eldoc-function) "[k] -> /second"))
            (goto-char 1)
            (search-forward "[dead][k]")
            (backward-char 2)
            (should-not (djot--eldoc-function))
            (should-not (djot--link-at-point))
            (should (= scans 1))
            ;; Xref identifier + definitions on active definitions reuse the
            ;; existing snapshot with 0 extra scans; shadowed defs still work.
            (setq scans 0)
            (goto-char 1)
            (search-forward "## Tail Heading")
            (beginning-of-line)
            (let ((id (xref-backend-identifier-at-point 'djot)))
              (should (equal id "#Tail-Heading"))
              (should (xref-backend-definitions 'djot id)))
            (should (= scans 0))
            (goto-char 1)
            (search-forward "[k]: /first")
            (beginning-of-line)
            (let ((id (xref-backend-identifier-at-point 'djot)))
              (should (equal (substring-no-properties id) "k"))))
        (advice-remove 'djot--scan-document count-scan)))))

(ert-deftest djot-mode-test-provisional-damage-and-lazy-images ()
  "Keep attributed/table/word1 edits local and skip off-screen image blocks."
  (with-temp-buffer
    (insert "{.lead}\nAttributed first\nsecondLine\n\n"
            "| A | B |\n|---|---|\n| 1 | 2 |\n\n"
            "_ _ \n")
    (djot-mode)
    (djot--edit-take-damage)
    ;; Attributed paragraph edit and multiline stable word-1 edit stay local.
    (goto-char 1)
    (search-forward "first")
    (insert "X")
    (should (consp (djot--edit-provisional-damage (1- (point)) (point))))
    (djot--edit-take-damage)
    (search-forward "second")
    (insert "Y")
    (should (consp (djot--edit-provisional-damage (1- (point)) (point))))
    (djot--edit-take-damage)
    ;; Table cell edit stays local, while breaking pipe visibility does not.
    (search-forward "1")
    (insert "0")
    (should (consp (djot--edit-provisional-damage (1- (point)) (point))))
    (djot--edit-take-damage)
    (insert "`")
    (should-not (djot--edit-provisional-damage (1- (point)) (point)))
    (djot--edit-take-damage)
    (delete-char -1)
    (djot--edit-take-damage)
    ;; Completing `_ _ _' into a thematic break must not report local damage.
    (goto-char (point-max))
    (backward-char 1)
    (insert "_")
    (should-not (djot--edit-provisional-damage (1- (point)) (point))))
  ;; Inline images keep off-screen non-image blocks lazy and avoid full scans.
  (let ((scans 0)
        (sindexes 0))
    (let ((on-scan (lambda (&rest _) (setq scans (1+ scans))))
          (on-sidx (lambda (&rest _) (setq sindexes (1+ sindexes)))))
      (advice-add 'djot--scan-document :before on-scan)
      (advice-add 'djot--source-index :before on-sidx)
      (unwind-protect
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                    ((symbol-function 'djot--image-resolve-file) #'identity)
                    ((symbol-function 'djot--image-create)
                     (lambda (f _) (list 'image :file f))))
            (with-temp-buffer
              (insert "![logo][pic] and ![Overview][]\n\n"
                      "[pic]: ./a.png\n"
                      "[Overview]: ./b.png\n\n")
              (dotimes (i 25)
                (insert (format "Off-screen prose %d with *markup*.\n\n" i)))
              (insert "{.lead}\nSummary words.\n\n"
                      "| C1 | C2 |\n|---|---|\n| v1 | v2 |\n")
              (djot-mode)
              (djot--edit-take-damage)
              (setq scans 0 sindexes 0)
              (let ((inhibit-message t)) (djot-toggle-inline-images))
              ;; Initial full enable indexes only the single image block.
              (should (= sindexes 1))
              (should (= scans 0))
              (should (= (length (djot--image-overlays-in
                                  (point-min) (point-max)))
                         2))
              ;; Editing table cell, attributed para, and image line does zero
              ;; full scans and zero source-index builds on the 25 prose paras.
              (setq scans 0 sindexes 0)
              (goto-char (point-max))
              (search-backward "v1")
              (insert "x")
              (timer-event-handler djot--image-refresh-timer)
              (search-backward "Summary")
              (end-of-line)
              (insert "!")
              (timer-event-handler djot--image-refresh-timer)
              (goto-char 1)
              (end-of-line)
              (insert " tail")
              (timer-event-handler djot--image-refresh-timer)
              (should (= scans 0))
              (should (<= sindexes 2))
              (should (= (length (djot--image-overlays-in
                                  (point-min) (point-max)))
                         2))))
        (advice-remove 'djot--scan-document on-scan)
        (advice-remove 'djot--source-index on-sidx)))))

(ert-deftest djot-mode-test-hmeta-indirect-sync-and-fast-filters ()
  "Verify cached heading metadata, indirect cache sync, and fast filters."
  (let ((rebuilds 0)
        (bparses 0)
        (sindexes 0))
    (let ((on-reb (lambda (&rest _) (setq rebuilds (1+ rebuilds))))
          (on-blk (lambda (&rest _) (setq bparses (1+ bparses))))
          (on-sid (lambda (&rest _) (setq sindexes (1+ sindexes)))))
      (advice-add 'djot--edit-rebuild :before on-reb)
      (advice-add 'djot--block-parse :before on-blk)
      (advice-add 'djot--source-index :before on-sid)
      (unwind-protect
          (let ((base (generate-new-buffer " *djot-sync-base*"))
                ind)
            (unwind-protect
                (progn
                  (with-current-buffer base
                    (dotimes (i 10)
                      (insert (format "## Sec %d\n\nDr. Smith prose %d.\n\n"
                                      i i)))
                    (dotimes (i 15)
                      (insert (format "- bullet %d\n\n" i)))
                    (insert "i. one\nii. two\n\nTail words here.\n")
                    (djot-mode)
                    (should (equal (djot--current-heading-path) "Sec 9"))
                    ;; Active Imenu refresh detaches old markers cleanly.
                    (setq imenu--index-alist (djot--imenu-index))
                    (let ((old-marker (cdar imenu--index-alist))
                          (inhibit-message t))
                      (should (marker-buffer old-marker))
                      (goto-char 1)
                      (djot-demote-heading)
                      (should-not (marker-buffer old-marker))
                      (djot-promote-heading))
                    (setq ind (clone-indirect-buffer " *djot-sync-ind*" nil)))
                  (with-current-buffer ind
                    (djot-block-at-point))
                  ;; Local prose edit in base: 0 heading reparses for
                  ;; breadcrumbs, and 0 rebuilds when indirect buffer syncs.
                  (setq rebuilds 0 bparses 0 sindexes 0)
                  (with-current-buffer base
                    (goto-char (point-max))
                    (search-backward "here")
                    (insert " now")
                    (should (equal (djot--current-heading-path) "Sec 9")))
                  (with-current-buffer ind
                    (let ((evs (djot-buffer-events)))
                      (should (= rebuilds 0))
                      (should (= bparses 1))
                      (should (equal evs (djot-parse (buffer-string)))))
                    (should (eq (djot--cache-owner djot--edit-cache) ind)))
                  ;; Reverse edit from indirect buffer back to base also syncs.
                  (with-current-buffer ind
                    (goto-char (point-max))
                    (search-backward "now")
                    (delete-char 3))
                  (setq rebuilds 0)
                  (with-current-buffer base
                    (should (equal (djot-buffer-events)
                                   (djot-parse (buffer-string))))
                    (should (eq (djot--cache-owner djot--edit-cache) base)))
                  (should (= rebuilds 0))
                  ;; Fast filters: `Dr. Smith' TAB, prose indent, and bullet
                  ;; list ordered-check build 0 extra source-index trees.
                  (with-current-buffer base
                    (when-let* ((p (djot--cache-paths djot--edit-cache)))
                      (clrhash p))
                    (goto-char 1)
                    (search-forward "Dr. Smith")
                    (setq sindexes 0)
                    (should-not (djot--tab-key-filter nil))
                    (should (eq (djot--indent-line) 'noindent))
                    (should (= sindexes 0))
                    (search-forward "- bullet 7")
                    (setq sindexes 0)
                    (should-not (djot--ordered-list-info))
                    (should (= sindexes 1))
                    ;; Roman numeral second item `ii. two' renumbers in roman.
                    (search-forward "ii. two")
                    (should (djot--ordered-list-info))
                    (djot-ctrl-c-ctrl-c)
                    (should (string-search "i. one\nii. two\n"
                                           (buffer-string)))))
              (when (buffer-live-p ind) (kill-buffer ind))
              (when (buffer-live-p base) (kill-buffer base))))
        (advice-remove 'djot--edit-rebuild on-reb)
        (advice-remove 'djot--block-parse on-blk)
        (advice-remove 'djot--source-index on-sid)))))

(ert-deftest djot-mode-test-explicit-non-heading-anchors ()
  "Non-heading `{#id}' anchors resolve consistently with `djot-lint'."
  (let ((dir (make-temp-file "djot-anchor-xref-" t)))
    (unwind-protect
        (let ((main (expand-file-name "main.dj" dir))
              (other (expand-file-name "other.dj" dir)))
          (with-temp-file other
            (insert "Intro\n\n{#remote-box}\n::: note\nRemote body\n:::\n"))
          (with-temp-buffer
            (setq buffer-file-name main
                  default-directory (file-name-as-directory dir))
            (insert "{#warn-box}\n::: warning\nAlert\n:::\n\n"
                    "Math $$`x=1`{#eq-1} and [span]{#s1} and word{#w1} "
                    "and <https://example.org>{#auto-1}.\n\n"
                    "{#tbl-1}\n| a |\n|---|\n| 1 |\n{#cap-1}\n^ Table cap\n\n"
                    "{#hr-1}\n---\n\n"
                    "Note ref[^pub].\n\n"
                    "[^pub]: Published{#in-pub}\n\n"
                    "[^unused]: Hidden{#unused-omit}\n\n"
                    "- {#tight-omit}\n  tight item\n\n"
                    "![[alt]{#alt-omit}](pic.png){#img-1}\n\n"
                    "{#orphan-cap}\n^ Not a table\n\n"
                    "Links: [w](#warn-box) [e](#eq-1) [s](#s1) [wd](#w1) "
                    "[au](#auto-1) [tb](#tbl-1) [cp](#cap-1) [hr](#hr-1) "
                    "[f1](#fn1) [fr](#fnref1) [ip](#in-pub) [im](#img-1) "
                    "[rem](other.dj#remote-box)\n"
                    "Bad: [b1](#tight-omit) [b2](#alt-omit) "
                    "[b3](#unused-omit) [b4](#orphan-cap)\n")
            (djot-mode)
            ;; Lint accepts all valid anchors and flags the 4 excluded IDs.
            (let ((msgs (mapcar #'cl-third (djot--lint-collect))))
              (dolist (bad '("#tight-omit" "#alt-omit"
                             "#unused-omit" "#orphan-cap"))
                (should (cl-some (lambda (m) (string-search bad m)) msgs)))
              (dolist (ok '("#warn-box" "#eq-1" "#s1" "#w1" "#auto-1"
                            "#tbl-1" "#cap-1" "#hr-1" "#fn1" "#fnref1"
                            "#in-pub" "#img-1"))
                (should-not (cl-some (lambda (m) (string-search ok m)) msgs))))
            ;; CAPF `[#` and `C-c C-l` candidates include valid IDs only.
            (let ((url-cands (djot--link-url-candidates)))
              (dolist (ok '("#warn-box" "#eq-1" "#s1" "#w1" "#auto-1"
                            "#tbl-1" "#cap-1" "#hr-1" "#fn1" "#fnref1"
                            "#in-pub" "#img-1"))
                (should (member ok url-cands)))
              (dolist (bad '("#tight-omit" "#alt-omit"
                             "#unused-omit" "#orphan-cap"))
                (should-not (member bad url-cands))))
            (save-excursion
              (goto-char (point-max))
              (insert "[go](#")
              (let* ((capf (djot--completion-at-point))
                     (cands (nth 2 capf)))
                (should (member "warn-box" cands))
                (should (member "eq-1" cands))
                (should-not (member "tight-omit" cands))
                (should-not (member "alt-omit" cands)))
              (delete-region (line-beginning-position) (point)))
            ;; Follow-link and Eldoc resolve valid non-heading anchors.
            (dolist (spec '(("[w](#warn-box)" . "::: warning")
                            ("[e](#eq-1)" . "$$`x=1`{#eq-1}")
                            ("[s](#s1)" . "[span]{#s1}")
                            ("[wd](#w1)" . "word{#w1}")
                            ("[au](#auto-1)" . "<https://example.org>")
                            ("[tb](#tbl-1)" . "| a |")
                            ("[cp](#cap-1)" . "^ Table cap")
                            ("[hr](#hr-1)" . "---")
                            ("[f1](#fn1)" . "[^pub]:")
                            ("[fr](#fnref1)" . "[^pub].")
                            ("[ip](#in-pub)" . "Published{#in-pub}")
                            ("[im](#img-1)" . "![[alt]{#alt-omit}]")))
              (goto-char (point-min))
              (search-forward (car spec))
              (goto-char (1+ (match-beginning 0)))
              (let ((hint (djot--eldoc-function)))
                (should (stringp hint))
                (should-not (string-prefix-p "Unknown anchor" hint)))
              (djot-follow-link)
              (should (looking-at-p (regexp-quote (cdr spec)))))
            ;; Excluded anchors fail follow-link and report Unknown anchor.
            (dolist (bad '("[b1](#tight-omit)" "[b2](#alt-omit)"
                           "[b3](#unused-omit)" "[b4](#orphan-cap)"))
              (goto-char (point-min))
              (search-forward bad)
              (goto-char (1+ (match-beginning 0)))
              (should (string-prefix-p "Unknown anchor:"
                                       (djot--eldoc-function)))
              (should-error (djot-follow-link) :type 'user-error))
            ;; Xref works directly on `{#warn-box}`, `::: warning` and math.
            (dolist (spot '(("{#warn-box}" . "#warn-box")
                            ("::: warning" . "#warn-box")
                            ("$$`x=1`{#eq-1}" . "#eq-1")))
              (goto-char (point-min))
              (search-forward (car spot))
              (goto-char (1+ (match-beginning 0)))
              (let* ((id (xref-backend-identifier-at-point 'djot))
                     (refs (xref-backend-references 'djot id)))
                (should (equal (substring-no-properties id) (cdr spot)))
                (should (= (length refs) 1))))
            ;; Cross-file `other.dj#remote-box` jumps to `::: note`.
            (goto-char (point-min))
            (search-forward "[rem](other.dj#remote-box)")
            (goto-char (1+ (match-beginning 0)))
            (let ((defs (xref-backend-definitions
                         'djot (xref-backend-identifier-at-point 'djot))))
              (should (= (length defs) 1)))
            (save-window-excursion
              (djot-follow-link)
              (unwind-protect
                  (progn
                    (should (equal (expand-file-name buffer-file-name)
                                   (expand-file-name other)))
                    (should (looking-at-p "::: note")))
                (kill-buffer (current-buffer))))
            ;; Local edit renaming `{#eq-1}` -> `{#eq-2}` invalidates anchors.
            (goto-char (point-min))
            (search-forward "{#eq-1}")
            (replace-match "{#eq-2}" t t)
            (goto-char (point-min))
            (search-forward "[e](#eq-1)")
            (goto-char (1+ (match-beginning 0)))
            (should (string-prefix-p "Unknown anchor:" (djot--eldoc-function)))
            (should (member "#eq-2" (djot--link-url-candidates)))
            (should-not (member "#eq-1" (djot--link-url-candidates)))))
      (ignore-errors (delete-directory dir t)))))

(ert-deftest djot-mode-test-attributed-blocks-and-escaped-footnotes ()
  "Attributed definitions/blocks and escaped `\\]' footnotes stay aligned."
  ;; 1. Leading attributes (including multiline) on link/footnote defs & quotes.
  (with-temp-buffer
    (insert "Use [guide][] and [^1] and [^a\\]b].\n\n"
            "{k=\"a\n [fake]: b\"}\n[guide]: https://example.org/guide\n\n"
            "{.note}\n[^1]: Attributed footnote\n\n"
            "[^a\\]b]: Escaped bracket body\n\n"
            "{.callout}\n> quote one\n> quote two\n")
    (djot-mode)
    ;; Xref identifier at point on attributed `[guide]:` and `[^1]:`.
    (goto-char (point-min))
    (search-forward "[guide]:")
    (goto-char (match-beginning 0))
    (let ((id (xref-backend-identifier-at-point 'djot)))
      (should (equal (substring-no-properties id) "guide"))
      (should (= (length (xref-backend-references 'djot id)) 1)))
    (goto-char (point-min))
    (search-forward "[^1]:")
    (goto-char (match-beginning 0))
    (let ((id (xref-backend-identifier-at-point 'djot)))
      (should (equal (substring-no-properties id) "[^1]"))
      (should (= (length (xref-backend-references 'djot id)) 1)))
    ;; `C-c C-c` and `C-c C-x f` on attributed `[^1]:` jump back to `[^1]`.
    (should (equal (djot--footnote-context-at-point) '(def . "1")))
    (djot-ctrl-c-ctrl-c)
    (should (looking-at-p "\\[\\^1\\]"))
    (djot-footnote-action)
    (should (looking-at-p "\\[\\^1\\]:"))
    (djot-footnote-action)
    (should (looking-at-p "\\[\\^1\\]"))
    ;; Escaped `\]` footnote label in Eldoc and bidirectional jump.
    (goto-char (point-min))
    (search-forward "[^a\\]b].")
    (goto-char (1+ (match-beginning 0)))
    (should (equal (djot--eldoc-function)
                   "[^a\\]b]: Escaped bracket body"))
    (djot-ctrl-c-ctrl-c)
    (should (looking-at-p "\\[\\^a\\\\\\]b\\]:"))
    (should (equal (djot--footnote-context-at-point) '(def . "a\\]b")))
    (djot-ctrl-c-ctrl-c)
    (should (looking-at-p "\\[\\^a\\\\\\]b\\]"))
    ;; `TAB` (`djot-cycle`) folds attributed blockquote on `> quote one`.
    (goto-char (point-min))
    (search-forward "> quote one")
    (goto-char (match-beginning 0))
    (let ((inhibit-message t)
          (first-eol (line-end-position)))
      (djot-cycle)
      (let ((ovs (djot--fold-overlays-in (point-min) (point-max) 'block)))
        (should (= (length ovs) 1))
        (should (= (overlay-start (car ovs)) first-eol)))))
  ;; 2. Heading-less `S-TAB` keeps opener visible after multiline block attrs.
  (with-temp-buffer
    (insert "{k=\"a\n b\"}\n::: note\nBody line\n:::\n")
    (djot-mode)
    (let ((inhibit-message t)
          (opener-eol (save-excursion
                        (goto-char (point-min))
                        (search-forward "::: note")
                        (line-end-position))))
      (djot-global-cycle)
      (let ((ovs (djot--fold-overlays-in (point-min) (point-max) 'block)))
        (should (= (length ovs) 1))
        (should (= (overlay-start (car ovs)) opener-eol))))))

(ert-deftest djot-mode-test-link-edit-at-point-hooks-and-memos ()
  "Edit/unwrap link at point, preserve hook match-data, and memoize tables."
  ;; 1. `djot-insert-link` edits or unwraps bracketed links at point.
  (with-temp-buffer
    (insert "Read [click](https://old.org){.btn} and <https://auto.org>.")
    (djot-mode)
    (buffer-enable-undo)
    (undo-boundary)
    (goto-char (point-min))
    (search-forward "cl")
    (djot-insert-link "https://new.org")
    (should (equal
             (buffer-string)
             "Read [click](https://new.org){.btn} and <https://auto.org>."))
    (should (looking-at-p "ick\\]"))
    (undo-boundary)
    (undo 1)
    (should (equal
             (buffer-string)
             "Read [click](https://old.org){.btn} and <https://auto.org>."))
    ;; Empty input unwraps interactively even with an HTTP URL in `kill-ring'.
    (goto-char (point-min))
    (search-forward "cl")
    (let ((kill-ring '("https://clipboard.org"))
          (text-prompts 0))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt _coll &optional _pred _req _init _hist def)
                   (or (if (listp def) (car def) def) "")))
                ((symbol-function 'read-string)
                 (lambda (&rest _)
                   (setq text-prompts (1+ text-prompts))
                   "unexpected")))
        (call-interactively #'djot-insert-link)
        (should (= text-prompts 0))))
    (should (equal (buffer-string) "Read click and <https://auto.org>."))
    (should (looking-at-p "ick "))
    ;; Autolinks are not treated as bracketed links; 2-arg call still inserts.
    (search-forward "auto.org")
    (djot-insert-link "https://ins.org" "")
    (should (string-search "[](https://ins.org)" (buffer-string))))
  ;; 2. Image change hook and heading path preserve caller `match-data'.
  (with-temp-buffer
    (insert "# Intro  \n\nBody\n")
    (djot-mode)
    (unwind-protect
        (let ((sample "item-42"))
          (setq djot--inline-images-active t)
          (add-hook 'after-change-functions #'djot--image-after-change nil t)
          (goto-char (point-max))
          (should (string-match "\\([a-z]+\\)-\\([0-9]+\\)" sample))
          (let ((saved (match-data)))
            (insert "[img]: pic.png\n")
            (should (equal (djot--current-heading-path) "Intro"))
            (should (equal (match-data) saved))
            (should (equal (match-string 1 sample) "item"))
            (should (equal (match-string 2 sample) "42"))))
      (djot--mode-cleanup)))
  ;; 3. Single-slot table memo and single ordered-list scan in `C-c C-c`.
  (with-temp-buffer
    (insert "| a | b |\n|---|---|\n| 1 | 22 |\n\n1. one\n9. two\n")
    (djot-mode)
    (let ((trows 0)
          (oinfos 0))
      (let ((on-rows (lambda (&rest _) (setq trows (1+ trows))))
            (on-ord (lambda (&rest _) (setq oinfos (1+ oinfos)))))
        (advice-add 'djot--table-rows :before on-rows)
        (advice-add 'djot--ordered-list-info :before on-ord)
        (unwind-protect
            (progn
              (goto-char (point-min))
              (search-forward "1")
              (should (eq (djot--tab-key-filter nil) #'djot-table-next-cell))
              (should (djot--table-context t))
              (should (djot--table-context nil))
              (should (= trows 1))
              (let ((inhibit-message t))
                (djot-ctrl-c-ctrl-c))
              (should (= trows 1))
              (goto-char (point-min))
              (search-forward "9. two")
              (djot-ctrl-c-ctrl-c)
              (should (= oinfos 1))
              (should (string-search "1. one\n2. two\n" (buffer-string))))
          (advice-remove 'djot--table-rows on-rows)
          (advice-remove 'djot--ordered-list-info on-ord))))))

(ert-deftest djot-mode-test-ra1-prefix-anchor-and-target-boundaries ()
  "Verify Djot quote markers, escaped word anchors, and local target edges."
  ;; 1. Djot `>' requires following hspace/EOL; lazy `>text' stays literal,
  ;; missing quote prefixes synthesize cleanly, and tabs survive cont-prefix.
  (with-temp-buffer
    (insert "> > - item 1\n> > - item 2\n> >literal\n")
    (djot-mode)
    (buffer-enable-undo)
    (undo-boundary)
    (goto-char (point-min))
    (search-forward "item 2")
    (djot-indent-item)
    (should (equal (buffer-string)
                   "> > - item 1\n> >\n> >   - item 2\n>   >literal\n"))
    (should (string-search "&gt;literal" (djot-render-html (buffer-string))))
    (undo-boundary)
    (undo 1)
    (should (equal (buffer-string)
                   "> > - item 1\n> > - item 2\n> >literal\n")))
  (with-temp-buffer
    (insert "> > hello\n> >literal\n")
    (djot-mode)
    (goto-char (point-min))
    (forward-line 1)
    (should (equal (djot--quote-cont-prefix (point) 2) "> > "))
    (djot--indent-line)
    (should (equal (buffer-string) "> > hello\n> > >literal\n")))
  (should (equal (djot--block-cont-prefix "> - [^a\tb>c]:\t")
                 ">      \t     \t"))
  ;; 2. Quoted `}' / comment `"' before `#id' and escaped-word `{#id}' offsets.
  (with-temp-buffer
    (insert "{data-x=\"}\" #qid}\n::: note\nBody\n:::\n\n"
            "word1\\*word2{#w1} [link](https://example.org)\\*{#w2} "
            "[s]{k=\"a\\\"}\" #sqid} [c]{% a \" quote % #cid}\n\n"
            "[g1](#qid) [g2](#w1) [g3](#w2) [g4](#sqid) [g5](#cid)\n")
    (djot-mode)
    (should-not (djot--lint-collect))
    (dolist (id '("#qid" "#w1" "#w2" "#sqid" "#cid"))
      (should (member id (djot--link-url-candidates))))
    (dolist (spec '(("[g1](#qid)" . "::: note")
                    ("[g2](#w1)" . "*word2{#w1}")
                    ("[g3](#w2)" . "*{#w2}")
                    ("[g4](#sqid)" . "[s]{k=\"a\\\"}\" #sqid}")
                    ("[g5](#cid)" . "[c]{% a \" quote % #cid}")))
      (goto-char (point-min))
      (search-forward (car spec))
      (goto-char (1+ (match-beginning 0)))
      (djot-follow-link)
      (should (looking-at-p (regexp-quote (cdr spec))))))
  ;; 3. Indirect buffer visited-file base dir & `match-data' preservation.
  (let* ((root (make-temp-file "djot-ra1-" t))
         (sub (expand-file-name "sub" root))
         (other-dir (expand-file-name "other" root))
         (main-file (expand-file-name "main.dj" sub))
         (peer-file (expand-file-name "peer.dj" sub))
         base ind)
    (unwind-protect
        (progn
          (make-directory sub t)
          (make-directory other-dir t)
          (with-temp-file peer-file (insert "# Peer\n"))
          (with-temp-file main-file (insert "[go](peer.dj#Peer)\n"))
          (setq base (find-file-noselect main-file))
          (with-current-buffer base
            (djot-mode)
            (setq ind (clone-indirect-buffer " *djot-ra1-ind*" nil)))
          (with-current-buffer ind
            (setq-local default-directory (file-name-as-directory other-dir))
            (let ((sample "tok-99"))
              (should (string-match "\\([a-z]+\\)-\\([0-9]+\\)" sample))
              (let ((saved (match-data)))
                (should (not (djot--buffer-has-explicit-id-p)))
                (should (equal (djot--decode-link "a%20b") "a b"))
                (pcase-let ((`(,file ,path ,frag)
                             (djot--parse-local-target "peer.dj#Peer")))
                  (should (equal (expand-file-name file)
                                 (expand-file-name peer-file)))
                  (should (equal path "peer.dj"))
                  (should (equal frag "Peer")))
                (should (equal (match-data) saved)))
              (goto-char (point-min))
              (let ((defs (xref-backend-definitions
                           'djot (xref-backend-identifier-at-point 'djot))))
                (should (= (length defs) 1))))))
      (when (buffer-live-p ind) (kill-buffer ind))
      (when (buffer-live-p base) (kill-buffer base))
      (let ((peer-buf (find-buffer-visiting peer-file)))
        (when (buffer-live-p peer-buf) (kill-buffer peer-buf)))
      (ignore-errors (delete-directory root t)))))

(ert-deftest djot-mode-test-explicit-id-hint-long-unclosed-braces ()
  "Avoid regexp stack overflow when scanning long `{...' runs for `#id'."
  (let ((words (mapconcat #'identity (make-list 20000 "word word\n") "")))
    (dolist (text (list (concat "{" (make-string 150000 ?a))
                        (concat "{\"" (make-string 200000 ?a))
                        (concat "{" words)
                        "{title=\"#1\"}"
                        "{% #id %}"))
      (with-temp-buffer
        (insert text)
        (should-not (djot--buffer-has-explicit-id-p))))
    (dolist (text (list (concat "{" (make-string 200000 ?a) " #x}")
                        (concat "{" words "#x}")
                        "{\"{#x}\"}"
                        (concat "{\"" (make-string 200000 ?a) "\n#fn1")))
      (with-temp-buffer
        (insert text)
        (should (djot--buffer-has-explicit-id-p))))))

(ert-deftest djot-mode-test-ra2-code-block-and-font-lock-edges ()
  "Verify RA.2 code-block filtering, prefix/table faces, narrow and peer tick."
  ;; Minor modes and djot-mode derivatives are rejected as code-block modes,
  ;; while `bibtex-mode' and `defalias' major modes remain usable.
  (let ((saved-tm transient-mark-mode)
        (saved-gfl global-font-lock-mode)
        (saved-cua (bound-and-true-p cua-mode))
        (bad-alias 'djot-test-bad-minor-alias-mode))
    (unwind-protect
        (progn
          (defalias bad-alias 'transient-mark-mode)
          (should-not (djot--code-block-modes "global-font-lock"))
          (should-not (djot--code-block-modes "transient-mark"))
          (should-not (djot--code-block-modes "read-only"))
          (should-not (djot--code-block-modes "cua"))
          (should-not (djot--code-block-modes "server"))
          (should-not (djot--code-block-modes "djot-test-bad-minor-alias"))
          (should (equal (djot--code-block-modes "bibtex") '(bibtex-mode)))
          (should (equal (djot--code-block-modes "common-lisp")
                         '(common-lisp-mode)))
          (should (equal (djot--code-block-modes "shell-script")
                         '(shell-script-mode)))
          (with-temp-buffer
            (insert "```global-font-lock\nx\n```\n\n```cua\ny\n```\n")
            (djot-mode)
            (font-lock-ensure)))
      (fmakunbound bad-alias))
    (should (eq transient-mark-mode saved-tm))
    (should (eq global-font-lock-mode saved-gfl))
    (should (eq (bound-and-true-p cua-mode) saved-cua)))
  ;; Read-only major modes still fontify code blocks instead of failing.
  (let ((mode 'djot-test-ro-code-mode))
    (unwind-protect
        (progn
          (eval `(define-derived-mode ,mode prog-mode "DjotTestRO"
                   (setq-local font-lock-defaults
                               '((("HIT" . font-lock-keyword-face)) t))
                   (setq buffer-read-only t)))
          (let ((djot-code-block-mode-alist (list (cons "rotest" mode))))
            (with-temp-buffer
              (insert "```rotest\nHIT\n```\n")
              (djot-mode)
              (font-lock-ensure)
              (goto-char (point-min))
              (search-forward "HIT")
              (let ((face (get-text-property (match-beginning 0) 'face)))
                (should (memq 'font-lock-keyword-face
                              (if (listp face) face (list face))))))))
      (let ((buf (gethash mode djot--fontify-buffers)))
        (when (buffer-live-p buf) (kill-buffer buf)))
      (remhash mode djot--fontify-buffers)
      (fmakunbound mode)))
  ;; Code block in blockquote nested inside a list item strips inner `> '.
  (with-temp-buffer
    (insert "- > ```emacs-lisp\n  > (defun foo () 1)\n  > ```\n")
    (djot-mode)
    (font-lock-ensure)
    (goto-char (point-min))
    (search-forward "  > (")
    (let ((qface (get-text-property (- (point) 3) 'face))
          (dface (get-text-property (point) 'face)))
      (should-not (memq 'djot-code-block
                        (if (listp qface) qface (list qface))))
      (should (memq 'font-lock-keyword-face
                    (if (listp dface) dface (list dface))))))
  ;; Blockquote continuation `>' keeps `djot-markup' ahead of child faces,
  ;; including nested quotes, list-nested quotes, and sub-line matcher chunks.
  (with-temp-buffer
    (insert "> ```\n> plain\n> ```\n\n> # H1\n> H2\n\n"
            "- > # LH1\n  > # LH2\n\n- > > q1\n  > > q2\n")
    (djot-mode)
    (font-lock-ensure)
    (goto-char (point-min))
    (dolist (needle '("> plain" "> H2" "> # LH2" "# LH2"
                      "> > q2" "> q2"))
      (search-forward needle)
      (let ((f (get-text-property (match-beginning 0) 'face)))
        (should (eq (if (listp f) (car f) f) 'djot-markup)))
      (goto-char (1+ (match-beginning 0)))))
  (let ((doc "> > # H1\n> > H2\n") full sub)
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (goto-char (point-min))
      (djot--font-lock-match (point-max))
      (setq full (djot-mode-test--faces)))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (let ((p (point-min)))
        (while (< p (point-max))
          (let ((e (min (point-max) (+ p 2))))
            (goto-char p)
            (djot--font-lock-match e)
            (setq p e))))
      (setq sub (djot-mode-test--faces)))
    (should (equal full sub)))
  ;; Multiline table caption line shaped like `|---|' is not a table separator,
  ;; while list-, footnote-, and list-quote-nested table bodies still paint.
  (with-temp-buffer
    (insert "| a | b |\n|---|---|\n| 1 | 2 |\n\n^ Cap\n|---|---|\n\n"
            "- | c | d |\n  |---|---|\n\n"
            "[^1]: | e | f |\n      |---|---|\n\n"
            "- > | g | h |\n  > |---|---|\n\n  > ^ Cap2\n  > |---|---|\n")
    (djot-mode)
    (font-lock-ensure)
    (goto-char (point-min))
    (search-forward "|---|")
    (should (eq (get-text-property (match-beginning 0) 'face)
                'djot-table-delimiter))
    (search-forward "|---|")
    (let ((face (get-text-property (match-beginning 0) 'face)))
      (should-not (memq 'djot-table-delimiter
                        (if (listp face) face (list face)))))
    (dotimes (_ 2)
      (search-forward "|---|")
      (should (eq (get-text-property (match-beginning 0) 'face)
                  'djot-table-delimiter)))
    (search-forward "| g |")
    (let ((hface (get-text-property (1+ (match-beginning 0)) 'face)))
      (should (memq 'djot-table-header
                    (if (listp hface) hface (list hface)))))
    (search-forward "|---|")
    (let ((sface (get-text-property (match-beginning 0) 'face)))
      (should (memq 'djot-table-delimiter
                    (if (listp sface) sface (list sface)))))
    (search-forward "|---|")
    (let ((cface (get-text-property (match-beginning 0) 'face)))
      (should-not (memq 'djot-table-delimiter
                        (if (listp cface) cface (list cface))))))
  ;; Narrowed fontify must not swallow whole-buffer damage before `widen'.
  (let ((buf (generate-new-buffer "Djot narrow damage test")))
    (unwind-protect
        (with-current-buffer buf
          (insert "para\n\n# Heading\n")
          (djot-mode)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (font-lock-fontify-region (point-min) (point-max))
          (should (eq (get-text-property 9 'face) 'djot-heading-1))
          (save-restriction
            (narrow-to-region 1 6)
            (goto-char 1)
            (insert "```\n")
            (let ((font-lock-dont-widen t))
              (font-lock-fontify-region (point-min) (point-max))))
          (font-lock-fontify-region 1 5)
          (should (eq (get-text-property 14 'face) 'djot-code)))
      (kill-buffer buf)))
  ;; Indirect buffer shares font-lock tick and avoids whole-buffer wipe.
  (let ((base (generate-new-buffer "Djot tick base"))
        clone)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "alpha\n\n" (make-string 5000 ?x) "\n")
            (djot-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (font-lock-fontify-region (point-min) (point-max))
            (with-silent-modifications
              (put-text-property (point-min) (point-max) 'fontified t))
            (setq clone (clone-indirect-buffer "Djot tick clone" nil))
            (goto-char 1)
            (insert "z")
            (font-lock-fontify-region 1 10)
            (with-silent-modifications
              (put-text-property (point-min) (point-max) 'fontified t)))
          (with-current-buffer clone
            (font-lock-fontify-region 1 10)
            (should (get-text-property 4000 'fontified))))
      (when (buffer-live-p clone) (kill-buffer clone))
      (kill-buffer base))))

(ert-deftest djot-mode-test-ra2-markup-hiding-and-shared-edges ()
  "Verify RA.2 rear-nonsticky, narrow restore, Font Lock gating and peers."
  ;; Typing right after a concealed closing delimiter does not inherit hidden.
  (let ((buf (generate-new-buffer "Djot rear-nonsticky test")))
    (unwind-protect
        (with-current-buffer buf
          (insert "*foo*")
          (djot-mode)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (djot-toggle-markup-hiding 1)
          (font-lock-ensure)
          (should (invisible-p 1))
          (should (invisible-p 5))
          (goto-char (point-max))
          (insert-and-inherit "x")
          (should-not (get-text-property (1- (point)) 'invisible))
          (should-not (get-text-property (1- (point)) 'djot-conceal)))
      (kill-buffer buf)))
  ;; Narrowed restore still re-hides spans outside the narrowed region.
  (let ((buf (generate-new-buffer "Djot narrow restore test")))
    (unwind-protect
        (with-current-buffer buf
          (insert "*line1\nline2* tail\n")
          (djot-mode)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (djot-toggle-markup-hiding 1)
          (font-lock-ensure)
          (should (invisible-p 1))
          (should (invisible-p 13))
          (goto-char 2)
          (djot--markup-reveal-update)
          (should-not (invisible-p 1))
          (should-not (invisible-p 13))
          (save-restriction
            (narrow-to-region 8 (point-max))
            (goto-char 15)
            (djot--markup-reveal-update))
          (should (invisible-p 1))
          (should (invisible-p 13)))
      (kill-buffer buf)))
  ;; Markup hiding stays dormant while `font-lock-mode' is off.
  (let ((buf (generate-new-buffer "Djot dormant hiding test")))
    (unwind-protect
        (with-current-buffer buf
          (insert "*hi*\n")
          (let ((djot-hide-markup t))
            (djot-mode)
            (should-not djot--markup-concealed-p)
            (should-not (memq 'djot-markup buffer-invisibility-spec))
            (djot-toggle-markup-hiding 1)
            (should-not djot--markup-concealed-p)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (should djot--markup-concealed-p)
            (should (memq 'djot-markup buffer-invisibility-spec))))
      (kill-buffer buf)))
  ;; Shared buffers stay in sync for reveal, peer disable, and auto-reveal.
  (let* ((base (generate-new-buffer "Djot shared hide base"))
         (win (selected-window))
         (old (window-buffer win))
         clone)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "x *a* y\n")
            (djot-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (djot-toggle-markup-hiding 1)
            (font-lock-fontify-region (point-min) (point-max))
            (setq clone (clone-indirect-buffer "Djot shared hide clone" nil)))
          ;; Base reveals `*a*'; clone hides it; returning to base re-reveals.
          (set-window-buffer win base)
          (with-current-buffer base
            (goto-char 4)
            (set-window-point win 4)
            (djot--markup-reveal-update)
            (should-not (invisible-p 3)))
          (set-window-buffer win clone)
          (with-current-buffer clone
            (goto-char 1)
            (set-window-point win 1)
            (djot--markup-reveal-update)
            (should (invisible-p 3)))
          (set-window-buffer win base)
          (with-current-buffer base
            (goto-char 4)
            (set-window-point win 4)
            (djot--markup-reveal-update)
            (should-not (invisible-p 3)))
          ;; Both on `*a*': disabling hiding in base keeps clone's reveal.
          (set-window-buffer win clone)
          (with-current-buffer clone
            (goto-char 4)
            (set-window-point win 4)
            (djot--markup-reveal-update)
            (should-not (invisible-p 3)))
          (with-current-buffer base
            (djot-toggle-markup-hiding -1))
          (with-current-buffer clone
            (should-not (invisible-p 3))
            ;; Respect clone's own `djot-hide-markup-auto-reveal' when base
            ;; refontifies with clone selected.
            (setq-local djot-hide-markup-auto-reveal nil))
          (with-current-buffer base
            (djot-toggle-markup-hiding 1)
            (setq-local djot-hide-markup-auto-reveal t)
            (font-lock-fontify-region (point-min) (point-max)))
          (with-current-buffer clone
            (should (invisible-p 3))
            ;; Switching base out of `djot-mode' hands reveal ownership to
            ;; clone so moving away in clone still re-hides `*a*'.
            (setq-local djot-hide-markup-auto-reveal t)
            (goto-char 4)
            (set-window-point win 4)
            (djot--markup-reveal-update)
            (should-not (invisible-p 3)))
          (with-current-buffer base
            (text-mode)
            (should-not (local-variable-p 'djot--revealed-spans))
            (should-not (local-variable-p 'djot--reveal-beg))
            (should-not (local-variable-p 'djot--font-lock-tick)))
          (with-current-buffer clone
            (goto-char 1)
            (set-window-point win 1)
            (djot--markup-reveal-update)
            (should (invisible-p 3))
            (goto-char 4)
            (set-window-point win 4)
            (djot--markup-reveal-update)
            (should-not (invisible-p 3)))
          (with-current-buffer base
            (djot-mode)
            (should djot--revealed-spans)
            (should-not (buffer-local-value 'djot--revealed-spans clone))))
      (set-window-buffer win old)
      (when (buffer-live-p clone) (kill-buffer clone))
      (kill-buffer base))))

(ert-deftest djot-mode-test-ra1-cross-review-edges ()
  "Verify RA.1 O(N) ID scan, `id=', cross-file `#fn', attrs, quotes and keys."
  ;; 1. Linear-time O(N) scan on dense unclosed `{' runs, `id=' vs `data-id=',
  ;; and percent-encoded `#%66n1' / escaped `a\*{#id}' offsets.
  (dolist (text (list (concat (make-string 40000 ?{) (make-string 120000 ?a))
                      (concat (apply #'concat (make-list 15000 "{\""))
                              (make-string 100000 ?a))
                      "{data-id=foo valid=\"bar\"}"))
    (with-temp-buffer
      (insert text)
      (should-not (djot--buffer-has-explicit-id-p))))
  (with-temp-buffer
    (insert "{id=b1}\n::: note\nBody\n:::\n\n"
            "[span]{.c id=\"s1\"} a\\*{#esc1} text[^n]\n\n"
            "[^n]: Footnote body.\n\n"
            "[jb](#b1) [js](#s1) [je](#esc1) [jf](#%66n1)\n")
    (djot-mode)
    (should (djot--buffer-has-explicit-id-p))
    (dolist (spec '(("[jb](#b1)" . "::: note")
                    ("[js](#s1)" . "[span]{.c id=\"s1\"}")
                    ("[je](#esc1)" . "*{#esc1}")
                    ("[jf](#%66n1)" . "[^n]: Footnote body.")))
      (goto-char (point-min))
      (search-forward (car spec))
      (goto-char (1+ (match-beginning 0)))
      (djot-follow-link)
      (should (looking-at-p (regexp-quote (cdr spec))))))
  ;; 2. Cross-file `peer.dj#fn1' (without explicit IDs in peer.dj) and
  ;; empty-fragment `peer.dj#' + `file:///C%3A/...' target parsing.
  (let* ((root (make-temp-file "djot-ra1-fn-" t))
         (main-file (expand-file-name "main.dj" root))
         (peer-file (expand-file-name "peer.dj" root))
         main-buf peer-buf)
    (unwind-protect
        (progn
          (with-temp-file peer-file
            (insert "# Peer\n\nRef[^alpha] here.\n\n[^alpha]: Target note.\n"))
          (with-temp-file main-file
            (insert "[n](peer.dj#fn1) [r](peer.dj#fnref1) [e](peer.dj#)\n"))
          (setq main-buf (find-file-noselect main-file))
          (with-current-buffer main-buf
            (djot-mode)
            (pcase-let ((`(,_f ,path ,frag)
                         (djot--parse-local-target "peer.dj#")))
              (should (equal path "peer.dj"))
              (should-not frag))
            (pcase-let ((`(,_f ,path ,frag)
                         (djot--parse-local-target
                          "file:///C%3A/dir/doc.dj#" t)))
              (should (equal path "C:/dir/doc.dj"))
              (should-not frag))
            ;; Unvisited peer.dj resolves via xref temp buffer too.
            (goto-char (point-min))
            (let ((defs (xref-backend-definitions
                         'djot (xref-backend-identifier-at-point 'djot))))
              (should (= (length defs) 1)))
            ;; Visited peer.dj resolves `#fn1', `#fnref1', and `peer.dj#'.
            (djot-follow-link)
            (setq peer-buf (current-buffer))
            (should (looking-at-p (regexp-quote "[^alpha]: Target note."))))
          (with-current-buffer main-buf
            (goto-char (point-min))
            (search-forward "[r]")
            (goto-char (1+ (match-beginning 0)))
            (djot-follow-link)
            (should (looking-at-p (regexp-quote "[^alpha] here."))))
          (with-current-buffer main-buf
            (goto-char (point-min))
            (search-forward "[e]")
            (goto-char (1+ (match-beginning 0)))
            (djot-follow-link)
            (should (eq (current-buffer) peer-buf))))
      (when (buffer-live-p main-buf) (kill-buffer main-buf))
      (when (buffer-live-p peer-buf) (kill-buffer peer-buf))
      (ignore-errors (delete-directory root t))))
  ;; 3. `djot--block-body-beg' keeps inline leading comments and narrowed
  ;; tables inside outer code blocks; `djot--explicit-anchor-at-point'
  ;; distinguishes inline first-word `{#id}', quoted multiline attrs & narrow.
  (with-temp-buffer
    (insert "{#p1}\n{% inline %} hello\n\n"
            "foo{#w1} bar\n\n"
            "{.cls}\nbaz{#w2} qux\n\n"
            "> {.box\n>   #qid}\n> ::: note\n> Body\n> :::\n\n"
            "```djot\n{.tbl}\n| x |\n|---|\n```\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "hello")
    (should (equal (xref-backend-identifier-at-point 'djot) "#p1"))
    (search-forward "bar")
    (should-not (xref-backend-identifier-at-point 'djot))
    (search-forward "qux")
    (should-not (xref-backend-identifier-at-point 'djot))
    (search-forward "> {.box")
    (let ((qbeg (match-beginning 0)))
      (search-forward "#qid")
      (should (equal (xref-backend-identifier-at-point 'djot) "#qid"))
      (search-forward "::: note")
      (should (equal (xref-backend-identifier-at-point 'djot) "#qid"))
      (let ((mid (- (point) 2))
            (qend (save-excursion (search-forward "> :::\n") (point))))
        (save-restriction
          (narrow-to-region qbeg qend)
          (goto-char mid)
          (should (equal (djot--explicit-anchor-at-point
                          (djot-source-path-at-point) mid)
                         "#qid")))))
    (search-forward "{.tbl}")
    (let ((nbeg (match-beginning 0))
          (nend (save-excursion (search-forward "|---|\n") (point))))
      (save-restriction
        (narrow-to-region nbeg nend)
        (goto-char (point-min))
        (search-forward "| x |")
        (let ((tbl (car (djot-source-path-at-point))))
          (should (= (length (djot--table-rows tbl)) 2))))))
  ;; 4. Quote prefix edges (`blank-p' trim, bare `>\r' at EOF, tab-only `>\t').
  (with-temp-buffer
    (insert "> lazy\n>\t   \n>\r")
    (should (equal (djot--quote-blank-prefix 1 2) ">"))
    (goto-char (point-min))
    (forward-line 1)
    (should (= (djot--skip-quote-prefix (point) (line-end-position) 1)
               (line-end-position)))
    (forward-line 1)
    (should-not (djot--quote-marker-at-p (point))))
  ;; 5. `C-u TAB' global cycle filter, case-insensitive mode alist, empty
  ;; template guard, positive-int/template widgets, auto-reveal off & M-arrows.
  (require 'wid-edit)
  (let ((w-ind (widget-convert (get 'djot-list-indent-width 'custom-type)))
        (w-img (widget-convert (get 'djot-inline-image-max-width 'custom-type)))
        (w-tpl (widget-convert
                (get 'djot-structure-template-alist 'custom-type))))
    (should-not (widget-apply w-ind :match 0))
    (should (widget-apply w-ind :match 2))
    (should-not (widget-apply w-img :match 0))
    (should (widget-apply w-img :match 320))
    (should (widget-apply w-tpl :match djot-structure-template-alist))
    (should-not (widget-apply w-tpl :match '((?x "bogus" "Bad")))))
  (let ((djot-code-block-mode-alist '(("ELISP" . emacs-lisp-mode))))
    (should (equal (djot--code-block-modes "elisp") '(emacs-lisp-mode))))
  (with-temp-buffer
    (djot-mode)
    (let ((djot-structure-template-alist nil))
      (should-error (djot-insert-structure-template) :type 'user-error)))
  (with-temp-buffer
    (insert "# H\n\nPara\n\n| a |\n|---|\n\n- item\n  cont\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "Para")
    (let ((current-prefix-arg '(4)))
      (should (eq (key-binding (kbd "TAB")) #'djot-cycle)))
    (search-forward "| a |")
    (let ((current-prefix-arg '(4)))
      (should (eq (key-binding (kbd "TAB")) #'djot-cycle)))
    (save-restriction
      (narrow-to-region (point) (point))
      (should-not (djot--meta-lr-key-filter #'djot-promote-or-dedent)))
    (search-forward "cont")
    (save-restriction
      (narrow-to-region (line-beginning-position) (line-end-position))
      (should-not (djot--meta-lr-key-filter #'djot-promote-or-dedent))))
  (let ((buf (generate-new-buffer "Djot auto-reveal off test")))
    (unwind-protect
        (with-current-buffer buf
          (insert "x *foo* y\n")
          (djot-mode)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (djot-toggle-markup-hiding 1)
          (font-lock-ensure)
          (goto-char 4)
          (djot--markup-reveal-update)
          (should-not (invisible-p 3))
          (setq-local djot-hide-markup-auto-reveal nil)
          (djot--markup-reveal-update)
          (should (invisible-p 3)))
      (kill-buffer buf))))

(ert-deftest djot-mode-test-ra1-audit-fixes ()
  "Verify RA.1 audit fixes for attrs, `#fn', targets, quotes and keys."
  ;; 1. Multiline block attrs inside blockquotes and `- > ' containers.
  (dolist (doc '("> {#a\n>   .cls}\n> para\n"
                 "> {#a\n>   data-x=\"1\n>   2\"}\n> para\n"
                 "> {#a % c\n>   d %}\n> para\n"
                 "> {#a}\n> {data-x=\"1\n>   2\"}\n> para\n"
                 "- > {#a\n  >   .cls}\n  > para\n"))
    (with-temp-buffer
      (djot-mode)
      (insert doc)
      (goto-char (point-min))
      (search-forward "para")
      (goto-char (match-beginning 0))
      (should (equal (djot--explicit-anchor-at-point
                      (djot-source-path-at-point) (point))
                     "#a"))
      (should (equal (xref-backend-identifier-at-point 'djot) "#a"))))
  ;; 2. Percent-encoded and line-wrapped `#fn<N>' / `#fnref<N>' targets.
  (dolist (inc '(t nil))
    (dolist (frag '("#fn%31" "#f%6e1" "#fnref%31" "#fn\n1"))
      (with-temp-buffer
        (insert (format "[x](%s)\n\n[^a]\n\n[^a]: hi\n" frag))
        (djot-mode)
        (unless inc (djot-incremental-mode -1))
        (goto-char 2)
        (let ((pos (djot--link-at-point))
              (info (djot--eldoc-at-point)))
          (should (integerp pos))
          (should (eql (or (plist-get info :pos)
                           (plist-get info :anchor-pos))
                       pos))
          (djot-follow-link)
          (should (= (point) pos)))))
    (with-temp-buffer
      (insert "[x][r]\n\n[r]: #fn\n 1\n\n[^a]\n\n[^a]: hi\n")
      (djot-mode)
      (unless inc (djot-incremental-mode -1))
      (goto-char 2)
      (let ((pos (djot--link-at-point))
            (info (djot--eldoc-at-point)))
        (should (integerp pos))
        (should (eql (plist-get info :pos) pos))
        (should (integerp (plist-get info :anchor-pos)))
        (should (> (plist-get info :anchor-pos) pos)))))
  ;; 3. Self-colliding `footnote-ref' IDs (`{#fn1}' / `{#fnref1}') are dropped.
  (with-temp-buffer
    (insert "[^a]{#fn1}\n\n[^a]: hi\n\n[x](#fn1)\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "[x]")
    (goto-char (1+ (match-beginning 0)))
    (djot-follow-link)
    (should (looking-at-p (regexp-quote "[^a]: hi"))))
  (with-temp-buffer
    (insert "[^a] [^a]{#fnref1}\n\n[^a]: hi\n\n[x](#fnref1)\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "[x]")
    (goto-char (1+ (match-beginning 0)))
    (djot-follow-link)
    (should (= (point) 1)))
  (with-temp-buffer
    (insert "[^a] [^b]{#fn1}\n\n[^a]: one\n\n[^b]: two\n\n[x](#fn1)\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "[x]")
    (goto-char (1+ (match-beginning 0)))
    (djot-follow-link)
    (should (looking-at-p (regexp-quote "[^b]{#fn1}"))))
  ;; 4. Reject NUL, UNC shares, and malformed drive `file:' targets.
  (dolist (bad '("foo%00bar.dj" "file:///%00" "file:///C:/foo%00bar.dj"
                 "//server/share/x.dj" "\\\\server\\share\\x.dj"
                 "file:////server/share/x.dj" "file:///%2Fserver/share/x.dj"
                 "file:///%5Cserver/share/x.dj"
                 "file:///\\\\server\\share\\x.dj"
                 "file:///C:" "file:///c:foo.dj"))
    (should-not (djot--parse-local-target bad t t)))
  ;; 5. Container prefix boundaries, bare CR, clamped code-body, scan guards.
  (should (equal (djot--block-cont-prefix ">> ") "   "))
  (should (equal (djot--block-cont-prefix "foo> ") "     "))
  (should (equal (djot--block-cont-prefix "foo > ") "      "))
  (should (equal (djot--block-cont-prefix "- > ") "  > "))
  (should (equal (djot--block-cont-prefix "- [x] > ") "      > "))
  (should (equal (djot--block-cont-prefix "10. > ") "    > "))
  (should (equal (djot--block-cont-prefix "[^a>b]: > ") "        > "))
  (with-temp-buffer
    (insert ">foo")
    (should (equal (djot--quote-prefix-info 2) '(0 . 1))))
  (with-temp-buffer
    (insert "abc\r")
    (should (equal (djot--line-ending-at 1) "\n")))
  (with-temp-buffer
    (insert "ab\ncd")
    (narrow-to-region 1 5)
    (should (equal (djot--strip-code-body 1 7 0 0 nil) "ab\nc"))
    (should (equal (car (djot--strip-code-body 1 7 0 0 t)) "ab\nc")))
  (with-temp-buffer
    (insert "body\n\n[^u]:\n  # Ghost\n\n  {#ghost-p}\n  hi\n")
    (let ((locs (make-hash-table :test #'eq))
          (called-unused nil))
      (djot--scan-document
       :anchors locs :force-anchors t
       :on-def (lambda (tb k s o) (djot--navigation-record locs tb k s o))
       :unused-notes t)
      (should-not (djot--navigation-lookup locs 'heading "Ghost"))
      (djot--scan-document
       :stop-fn (lambda () t)
       :unused-notes (lambda () (setq called-unused t) t))
      (should-not called-unused)))
  ;; 6. CRLF empty fold openers and `M-<left>'/`M-<right>' on heading attrs.
  (dolist (txt '("#\r\n\r\nBody\r\n" ">\r\n> Body\r\n" "-\r\n\r\n  Body\r\n"))
    (with-temp-buffer
      (djot-mode)
      (insert txt)
      (goto-char 1)
      (should (eq (key-binding (kbd "TAB")) #'djot-cycle))))
  (with-temp-buffer
    (djot-mode)
    (insert "{.cls}\n# Title\n")
    (goto-char 3)
    (call-interactively (key-binding (kbd "M-<right>")))
    (should (equal (buffer-string) "{.cls}\n## Title\n"))
    (goto-char 3)
    (call-interactively (key-binding (kbd "M-<left>")))
    (should (equal (buffer-string) "{.cls}\n# Title\n"))))

(ert-deftest djot-mode-test-ra2-audit-fixes ()
  "Verify RA.2 audit fixes for Font Lock point, peer handoff and code modes."
  ;; 1. Selected-window cursor survives Font Lock's internal `save-excursion'.
  (let* ((buf (generate-new-buffer "Djot fl point test"))
         (win (selected-window))
         (old (window-buffer win)))
    (unwind-protect
        (with-current-buffer buf
          (insert "*hello* world *second* end\n")
          (djot-mode)
          (let ((noninteractive nil))
            (font-lock-mode 1)
            (jit-lock-mode 1))
          (djot-toggle-markup-hiding 1)
          (set-window-buffer win buf)
          (goto-char 25)
          (set-window-point win 25)
          (font-lock-ensure)
          (should (eq (get-text-property 1 'invisible) 'djot-markup))
          (should (eq (get-text-property 7 'invisible) 'djot-markup))
          (should (eq (get-text-property 15 'invisible) 'djot-markup))
          (should-not djot--revealed-spans)
          (erase-buffer)
          (insert "plain *hello* world *second* end\n")
          (goto-char 24)
          (set-window-point win 24)
          (font-lock-ensure)
          (should (eq (get-text-property 7 'invisible) 'djot-markup))
          (should-not (get-text-property 21 'invisible))
          (should-not (get-text-property 28 'invisible))
          (should (equal djot--revealed-spans '((21 . 22) (28 . 29)))))
      (set-window-buffer win old)
      (kill-buffer buf)))
  ;; 2. Peer handoff reveals `keep-spans' cleanly and clears stale hiding.
  (let* ((base (generate-new-buffer "Djot peer handoff base"))
         (win (selected-window))
         (old (window-buffer win))
         clone)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "*foo* and *bar*\n")
            (djot-mode)
            (let ((noninteractive nil))
              (font-lock-mode 1)
              (jit-lock-mode 1))
            (djot-toggle-markup-hiding 1)
            (font-lock-ensure)
            (setq clone (make-indirect-buffer
                         base "Djot peer handoff clone" t)))
          (set-window-buffer win base)
          (with-current-buffer base
            (goto-char 2)
            (set-window-point win 2)
            (djot--markup-reveal-update))
          (with-current-buffer clone (goto-char 12))
          (with-current-buffer base (text-mode))
          (set-window-buffer win clone)
          (with-current-buffer clone
            (goto-char 12)
            (set-window-point win 12)
            (djot--markup-reveal-update)
            (should-not (get-text-property 11 'invisible))
            (should-not (get-text-property 15 'invisible))
            (should (eq (get-text-property 1 'invisible) 'djot-markup))
            (should (equal djot--revealed-spans '((11 . 12) (15 . 16)))))
          ;; Unhidden base clears stale peer invisibility on edit + refontify.
          (with-current-buffer base
            (djot-mode)
            (let ((noninteractive nil))
              (font-lock-mode 1)
              (jit-lock-mode 1)))
          (with-current-buffer clone (setq-local djot-hide-markup t))
          (with-current-buffer base
            (goto-char 2)
            (insert " ")
            (let ((noninteractive nil)) (jit-lock-fontify-now))
            (should-not djot--markup-concealed-p)
            (should-not (get-text-property 1 'invisible))
            (should-not (get-text-property 6 'invisible))
            (should (get-text-property 1 'fontified))))
      (set-window-buffer win old)
      (when (buffer-live-p clone) (kill-buffer clone))
      (kill-buffer base)))
  ;; 3. Narrowed reveal widens, partial match overlap, and `:set' peer guards.
  (let* ((buf (generate-new-buffer "Djot narrow/partial hide"))
         (win (selected-window))
         (old (window-buffer win))
         (saved-ar (default-value 'djot-hide-markup-auto-reveal))
         clone)
    (unwind-protect
        (progn
          (with-current-buffer buf
            (insert "*hello world* {=foo=}\n")
            (djot-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (djot-toggle-markup-hiding 1)
            (font-lock-ensure)
            (set-window-buffer win buf)
            (goto-char 22)
            (set-window-point win 22)
            (djot--markup-reveal-update)
            (narrow-to-region 2 13)
            (goto-char 5)
            (set-window-point win 5)
            (djot--markup-reveal-update)
            (widen)
            (djot--markup-reveal-update)
            (should-not (get-text-property 1 'invisible))
            (should-not (get-text-property 13 'invisible))
            ;; Partial overlap on `{=foo=}' with `auto-reveal' off re-hides `{'.
            (goto-char 17)
            (set-window-point win 17)
            (djot--markup-reveal-update)
            (should-not (get-text-property 15 'invisible))
            (setq-local djot-hide-markup-auto-reveal nil)
            (save-excursion
              (goto-char 16)
              (djot--font-lock-match 19))
            (should (eq (get-text-property 15 'invisible) 'djot-markup))
            (should-not djot--revealed-spans)
            ;; Selected clone with `auto-reveal' nil isn't clobbered by `:set'.
            (kill-local-variable 'djot-hide-markup-auto-reveal)
            (goto-char 5)
            (set-window-point win 5)
            (djot--markup-reveal-update)
            (setq clone (make-indirect-buffer buf "Djot ar clone" t)))
          (with-current-buffer clone (goto-char 17))
          (funcall (get 'djot-hide-markup-auto-reveal 'custom-set)
                   'djot-hide-markup-auto-reveal t)
          (with-current-buffer buf
            (should-not (get-text-property 1 'invisible))
            (should (eq (get-text-property 15 'invisible) 'djot-markup)))
          ;; Selected clone with `auto-reveal' t on plain text doesn't block
          ;; base `:set' nil from re-hiding.
          (set-window-buffer win clone)
          (with-current-buffer clone
            (setq-local djot-hide-markup-auto-reveal t)
            (goto-char 22)
            (set-window-point win 22))
          (funcall (get 'djot-hide-markup-auto-reveal 'custom-set)
                   'djot-hide-markup-auto-reveal nil)
          (with-current-buffer buf
            (should (eq (get-text-property 1 'invisible) 'djot-markup))
            (should-not djot--revealed-spans)))
      (set-default 'djot-hide-markup-auto-reveal saved-ar)
      (set-window-buffer win old)
      (when (buffer-live-p clone) (kill-buffer clone))
      (kill-buffer buf)))
  ;; 4. Code-block allowlist, `nil' opt-out, quit cleanup, alias ts & CRLF C.
  (dolist (bad '(describe-mode grep-mode eshell-mode which-key-show-major-mode
                 turn-on-gnus-dired-mode wdired-change-to-wdired-mode
                 rmail-mode doc-view-mode so-long-mode))
    (should-not (djot--code-block-mode-usable-p bad)))
  (dolist (good '(bibtex-mode conf-mode diff-mode common-lisp-mode
                  shell-script-mode yaml-ts-mode))
    (should (djot--code-block-mode-usable-p good)))
  (let ((dmode 'djot-test-lazy-doc-mode))
    (unwind-protect
        (progn
          (autoload dmode "djot-nonexistent-mode-file" nil t)
          (put dmode 'function-documentation "Major mode for Foo.")
          (let ((auto-mode-alist (cons (cons "\\.foo\\'" dmode)
                                       auto-mode-alist)))
            (should (djot--code-block-mode-usable-p dmode))))
      (setplist dmode nil)
      (fmakunbound dmode)))
  (let ((djot-code-block-mode-alist '(("python" . nil))))
    (should-not (djot--code-block-modes "python")))
  (let ((qmode 'djot-test-quit-init-mode))
    (unwind-protect
        (progn
          (defalias qmode (lambda () (interactive) (signal 'quit nil)))
          (let ((before (length (buffer-list))))
            (should
             (eq (condition-case nil
                     (let ((djot-code-block-mode-alist
                            (list (cons "qmode" qmode))))
                       (djot--fontify-buffer-for-mode qmode))
                   (quit 'caught-quit))
                 'caught-quit))
            (should (= (length (buffer-list)) before))
            (should-not (eq (gethash qmode djot--fontify-buffers) 'failed))))
      (remhash qmode djot--fontify-buffers)
      (fmakunbound qmode)))
  (let ((fmode 'djot-test-fake-ts-mode)
        (amode 'djot-test-fake-ts-alias))
    (unwind-protect
        (progn
          (eval `(define-derived-mode ,fmode prog-mode "FakeTS"
                   (setq-local font-lock-defaults nil)))
          (defalias amode fmode)
          (with-temp-buffer
            (funcall (symbol-function amode))
            (should-not (djot--ts-mode-ready-p amode))))
      (fmakunbound amode)
      (fmakunbound fmode)))
  (dlet ((treesit-auto-install-grammar 'ask))
    (let ((called nil)
          (prompted nil)
          (gmode 'djot-test-ts-prompt-mode))
      (unwind-protect
          (progn
            (defalias gmode
              (lambda ()
                (interactive)
                (setq major-mode gmode
                      called t)
                (when (eq (symbol-value 'treesit-auto-install-grammar) 'ask)
                  (setq prompted (y-or-n-p "Install grammar? ")))))
            (djot--fontify-buffer-for-mode gmode)
            (should called)
            (should-not prompted))
        (let ((buf (gethash gmode djot--fontify-buffers)))
          (when (buffer-live-p buf) (kill-buffer buf)))
        (remhash gmode djot--fontify-buffers)
        (fmakunbound gmode))))
  (with-temp-buffer
    (insert "```c\r\n// cmt\r\nint main() { return 0; }\r\n```\r\n")
    (djot-mode)
    (font-lock-ensure)
    (goto-char (point-min))
    (search-forward "main")
    (let ((face (get-text-property (match-beginning 0) 'face)))
      (should (memq 'font-lock-function-name-face
                    (if (listp face) face (list face))))))
  (with-temp-buffer
    (insert ">   ```unknown\n>   hello\n>   ```\n")
    (djot-mode)
    (font-lock-ensure)
    (goto-char (point-min))
    (search-forward ">   ```unknown\n>   hello\n> ")
    (should-not (memq 'djot-code
                      (let ((f (get-text-property (point) 'face)))
                        (if (listp f) f (list f))))))
  ;; 5. Transient fontification error isn't cached; table & link `match-data'.
  (let ((tmode 'djot-test-flaky-code-mode)
        (orig (symbol-function 'font-lock-fontify-region))
        (calls 0))
    (unwind-protect
        (progn
          (eval `(define-derived-mode ,tmode prog-mode "DjotFlaky"
                   (setq-local font-lock-defaults
                               '((("HIT" . font-lock-keyword-face)) t))))
          (cl-letf (((symbol-function 'font-lock-fontify-region)
                     (lambda (&rest args)
                       (setq calls (1+ calls))
                       (if (= calls 1)
                           (error "Transient")
                         (apply orig args)))))
            (with-temp-buffer
              (djot-mode)
              (should (eq (djot--code-block-cached-runs tmode "HIT")
                          'fallback))
              (should (consp (djot--code-block-cached-runs tmode "HIT"))))))
      (let ((buf (gethash tmode djot--fontify-buffers)))
        (when (buffer-live-p buf) (kill-buffer buf)))
      (remhash tmode djot--fontify-buffers)
      (fmakunbound tmode)))
  (with-temp-buffer
    (insert "| a | b |\n|---|---|\n| c | d |\n|---|---|\n| 1 | 2 |\n")
    (djot-mode)
    (font-lock-ensure)
    (goto-char (point-min))
    (dotimes (_ 2)
      (search-forward "|---|")
      (should (eq (get-text-property (match-beginning 0) 'face)
                  'djot-table-delimiter))))
  (with-temp-buffer
    (insert "[a](http://x/<http://a>){.z}\n")
    (should (string-match "\\(sentinel\\)" "sentinel!"))
    (let ((saved (match-data)))
      (should (= (djot--link-close-delim-pos 3 29) 24))
      (should (equal (match-data) saved))))
  ;; 6. Dormant `font-lock-ensure' with `font-lock-mode' off & partial `pt'.
  (let ((djot-hide-markup t)
        (buf (generate-new-buffer "Djot dormant ensure test")))
    (unwind-protect
        (with-current-buffer buf
          (insert "Hello *world*!\n")
          (djot-mode)
          (font-lock-ensure)
          (should-not djot--markup-concealed-p)
          (should-not (get-text-property 7 'invisible)))
      (kill-buffer buf)))
  (let* ((base (generate-new-buffer "Djot partial pt base"))
         (win (selected-window))
         (old (window-buffer win))
         clone)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "*foo\nbar\nbaz* and *qux*\n")
            (djot-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (djot-toggle-markup-hiding 1)
            (font-lock-ensure)
            (setq clone (make-indirect-buffer base "Djot partial pt clone" t)))
          (set-window-buffer win clone)
          (with-current-buffer clone
            (goto-char 2)
            (set-window-point win 2)
            (djot--markup-reveal-update)
            (should-not (get-text-property 1 'invisible))
            (goto-char 20)
            (set-window-point win 20))
          (with-current-buffer base
            (save-excursion
              (goto-char 1)
              (djot--font-lock-match 5))
            (should-not djot--revealed-spans))
          (with-current-buffer clone
            (goto-char 2)
            (set-window-point win 2)
            (djot--markup-reveal-update)
            (should-not (get-text-property 1 'invisible))))
      (set-window-buffer win old)
      (when (buffer-live-p clone) (kill-buffer clone))
      (kill-buffer base)))
  ;; 7. Re-entrant `font-lock-fontify-region' keeps saved real cursor,
  ;; split-window unhidden `base' preserves visible hiding `clone' cursor,
  ;; and `fundamental-mode' / `elisp-byte-code-mode' are rejected upfront.
  (should-not (djot--code-block-mode-usable-p 'fundamental-mode))
  (should-not (djot--code-block-mode-usable-p 'elisp-byte-code-mode))
  (let* ((buf (generate-new-buffer "Djot reentrant fl cursor"))
         (win (selected-window))
         (old (window-buffer win)))
    (unwind-protect
        (with-current-buffer buf
          (insert "*first\nsecond*\n\n*other*\n")
          (djot-mode)
          (let ((noninteractive nil))
            (font-lock-mode 1)
            (jit-lock-mode nil))
          (djot-toggle-markup-hiding 1)
          (set-window-buffer win buf)
          (goto-char 3)
          (set-window-point win 3)
          (font-lock-fontify-region (point-min) (point-max))
          (djot--markup-reveal-update)
          (goto-char 23)
          (insert "!")
          (goto-char 20)
          (set-window-point win 20)
          (font-lock-fontify-region 17 (point-max))
          (font-lock-fontify-region 8 16)
          (should (eq (get-text-property 1 'invisible) 'djot-markup))
          (should-not (get-text-property 17 'invisible)))
      (set-window-buffer win old)
      (kill-buffer buf)))
  (let* ((base (generate-new-buffer "Djot split base"))
         (win (selected-window))
         (old (window-buffer win))
         clone win2)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "*bold* and *tail*\n")
            (djot-mode)
            (let ((noninteractive nil))
              (font-lock-mode 1)
              (jit-lock-mode 1))
            (font-lock-ensure)
            (setq clone (clone-indirect-buffer "Djot split clone" nil)))
          (with-current-buffer clone
            (djot-toggle-markup-hiding 1))
          (with-current-buffer base
            (let ((noninteractive nil)) (jit-lock-fontify-now)))
          (set-window-buffer win base)
          (setq win2 (split-window win 5))
          (set-window-buffer win2 clone)
          (set-window-point win2 3)
          (with-current-buffer clone
            (goto-char 3)
            (djot--markup-reveal-update))
          (with-current-buffer base
            (goto-char 16)
            (insert "!")
            (set-window-point win (point))
            (let ((noninteractive nil)) (jit-lock-fontify-now)))
          (should-not (get-text-property 1 'invisible base))
          (should (eq (get-text-property 12 'invisible base) 'djot-markup)))
      (when (and win2 (window-live-p win2)) (delete-window win2))
      (set-window-buffer win old)
      (when (buffer-live-p clone) (kill-buffer clone))
      (kill-buffer base))))

(ert-deftest djot-mode-test-ra3-outline-folding-and-subtree-edges ()
  "Verify RA.3 Imenu, Outline, folding coexistence, and heading edit edges."
  ;; 1. Imenu: non-numeric `imenu-max-item-length', auto-rescan marker
  ;; detachment, indirect buffer owned markers, and fold reveal on jump.
  (with-temp-buffer
    (insert "# Root\n\n## Child\n\nBody.\n\n# Peer\n")
    (djot-mode)
    (dolist (lim '(t Unlimited 0))
      (let ((imenu-max-item-length lim)
            (imenu-use-markers nil))
        (should (equal (mapcar #'car (djot--imenu-index)) '("Root" "Peer")))))
    (imenu "Peer")
    (let ((old-m (cdr (assoc "Peer" imenu--index-alist))))
      (should (markerp old-m))
      (should (marker-buffer old-m))
      ;; Auto-rescan detaches the previous Imenu markers before rebuilding.
      (imenu "Peer")
      (should-not (marker-buffer old-m)))
    ;; Jumping via `imenu' into a folded section reveals it.
    (goto-char 1)
    (djot-cycle)
    (should (djot-mode-test--hidden-p "## Child"))
    (let ((sub (cdr (assoc "Root" (imenu--make-index-alist)))))
      (imenu (assoc "Child" sub)))
    (should (looking-at-p "## Child"))
    (should-not (invisible-p (point)))
    ;; An indirect buffer with `CLONE=t' detaches its own Imenu markers on
    ;; mode exit without disturbing the base buffer's Imenu markers.
    (imenu "Peer")
    (let* ((base (current-buffer))
           (base-m (cdr (assoc "Peer" imenu--index-alist)))
           (ind (make-indirect-buffer base "*djot-ra3-imenu-ind*" t)))
      (unwind-protect
          (with-current-buffer ind
            (imenu "Peer")
            (let ((ind-m (cdr (assoc "Peer" imenu--index-alist))))
              (should (eq (marker-buffer ind-m) ind))
              (should (eq (marker-buffer base-m) base))
              (fundamental-mode)
              (should-not (marker-buffer ind-m))
              (should (eq (marker-buffer base-m) base))))
        (when (buffer-live-p ind) (kill-buffer ind)))))
  ;; 2. Breadcrumbs at indented heading BOL / leading attrs & Outline narrowing.
  (with-temp-buffer
    (insert "~~~\n# fake\n~~~\n\n# Intro\n\n{#s}\n  ## Setup\n\nBody.\n")
    (djot-mode)
    (goto-char 1)
    (search-forward "{#s}")
    (beginning-of-line)
    (should (equal (djot--current-heading-path) "Intro > Setup"))
    (djot-next-visible-heading 1)
    (should (looking-at-p "  ## Setup"))
    (should (equal (djot--current-heading-path) "Intro > Setup"))
    ;; Narrowed right to the first `#' of an indented heading stays searchable
    ;; in Outline, while cutting `##' in half excludes the partial marker.
    (let ((hbeg (+ (point) 2)))
      (save-restriction
        (narrow-to-region hbeg (point-max))
        (goto-char (point-min))
        (should (outline-on-heading-p))
        (goto-char (point-max))
        (outline-previous-heading)
        (should (= (point) hbeg)))
      (save-restriction
        (narrow-to-region (1+ hbeg) (point-max))
        (goto-char (point-min))
        (should-not (outline-on-heading-p))
        (should-not (djot--current-heading-path)))
      (save-restriction
        (narrow-to-region 1 (1+ hbeg))
        (goto-char hbeg)
        (should (equal (djot--current-heading-path) "Intro"))))
    ;; Narrowed inside a code block with incremental mode off stays nil.
    (djot-incremental-mode -1)
    (save-restriction
      (goto-char 1)
      (search-forward "# fake")
      (narrow-to-region (line-beginning-position) (line-end-position))
      (goto-char (point-min))
      (should-not (djot--current-heading-path))))
  ;; 3. `outline-minor-mode' + `djot-fold' coexistence, CRLF empty openers,
  ;; and global OVERVIEW/CONTENTS on skipped-level root headings.
  (with-temp-buffer
    (insert "# Top\n\nIntro.\n\n## Sub\n\nSub body.\n\n# Next\n\nTail.\n")
    (djot-mode)
    (outline-minor-mode 1)
    (goto-char 1)
    (outline-hide-subtree)
    (should (invisible-p (save-excursion (goto-char 1)
                                         (search-forward "## Sub")
                                         (match-beginning 0))))
    ;; TAB on an `outline'-folded heading advances to CHILDREN -> SUBTREE.
    (djot-cycle)
    (should-not (invisible-p (save-excursion (goto-char 1)
                                             (search-forward "## Sub")
                                             (match-beginning 0))))
    (should (djot-mode-test--hidden-p "Sub body."))
    (djot-cycle)
    (should-not (invisible-p (save-excursion (goto-char 1)
                                             (search-forward "Sub body.")
                                             (match-beginning 0))))
    ;; `djot-goto' and `djot-fold-show-all' reveal `outline' folds too.
    (goto-char 1)
    (outline-hide-subtree)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_p _c &rest _) "## Top > Sub")))
      (djot-goto)
      (should-not (invisible-p (point))))
    (goto-char 1)
    (outline-hide-subtree)
    (djot-fold-show-all)
    (should-not (invisible-p (save-excursion (goto-char 1)
                                             (search-forward "## Sub")
                                             (match-beginning 0)))))
  (dolist (doc '("#\r\n\r\nBody\r\n"
                 ">\r\n> second\r\n"
                 "-\r\n  second\r\n"
                 ":\r\n  second\r\n"))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (goto-char 1)
      (should (eq (key-binding (kbd "TAB")) #'djot-cycle))))
  (with-temp-buffer
    (insert "## Preface\n\nPre body.\n\n# Chapter\n")
    (djot-mode)
    (djot-global-cycle)
    (should (djot-mode-test--hidden-p "Pre body."))
    ;; Both headings are roots, so second S-TAB goes straight to SHOW ALL.
    (djot-global-cycle)
    (should-not (djot-mode-test--hidden-p "Pre body.")))
  (with-temp-buffer
    (insert "# One\n## Sub\n")
    (djot-mode)
    (djot-global-cycle)
    (should (djot-mode-test--hidden-p "## Sub"))
    (djot-global-cycle)
    (should-not (djot-mode-test--hidden-p "## Sub"))
    (should (eq djot--fold-global-state 'all)))
  (with-temp-buffer
    (insert "{#code}\n```elisp\n(+ 1 2)\n```\n")
    (djot-mode)
    (goto-char 1)
    (forward-line 1)
    (save-restriction
      (narrow-to-region (point) (point-max))
      (djot-global-cycle)
      (should (djot-mode-test--hidden-p "(+ 1 2)"))))
  ;; 4. `djot-goto' collision, CRLF subtree move point clamp, C-RET & M-RET.
  (with-temp-buffer
    (insert "# Same\n\n# Same (2)\n\n# Same\n")
    (djot-mode)
    (should (equal (djot--goto-candidates)
                   '(("# Same" . 1)
                     ("# Same (2)" . 9)
                     ("# Same (3)" . 21)))))
  (with-temp-buffer
    (insert "# A\r\n\r\n# B\n\n# C\n")
    (djot-mode)
    (goto-char 1)
    (end-of-line)
    (djot-move-subtree-down)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   "# A")))
  (with-temp-buffer
    (insert "\n\n# First\n")
    (djot-mode)
    (goto-char 1)
    (djot-insert-heading-respect-content)
    (should (equal (buffer-string) "# \n\n# First\n")))
  (with-temp-buffer
    (insert "   ")
    (djot-mode)
    (goto-char 1)
    (djot-insert-heading-respect-content)
    (should (string-prefix-p "# " (buffer-string))))
  (with-temp-buffer
    (insert "## Part 1\n## Part 2\n\nBody.\n")
    (djot-mode)
    (goto-char 1)
    (djot-meta-return)
    (insert "Next")
    (should (equal (buffer-string)
                   "## Part 1\n## Part 2\n\n## Next\n\nBody.\n")))
  ;; 5. Demoting from `{.cls}' or with a leading separator insert reveals folds.
  (with-temp-buffer
    (insert "{.cls}\n# Title\n\n## Child\n\nBody.\n")
    (djot-mode)
    (outline-minor-mode 1)
    (goto-char 1)
    (search-forward "# Title")
    (outline-hide-subtree)
    (goto-char 3)
    (call-interactively (key-binding (kbd "M-<right>")))
    (should-not (invisible-p (save-excursion (goto-char 1)
                                             (search-forward "## Child")
                                             (match-beginning 0)))))
  (with-temp-buffer
    (insert "### Prev\n## Cur\n\n### Child\n\nBody.\n")
    (djot-mode)
    (goto-char 1)
    (search-forward "## Cur")
    (djot-cycle)
    (djot-demote-heading)
    (should-not (invisible-p (save-excursion (goto-char 1)
                                             (search-forward "### Child")
                                             (match-beginning 0))))))

(ert-deftest djot-mode-test-ra3-audit-fixes ()
  "Verify fixes from the 6-way RA.3 audit in `djot-mode.el'."
  ;; 1. H1: Subtree move rejects unterminated EOF whitespace after containers.
  (dolist (doc '("# A\n\n- a\n\n# B\n\n:::\ndiv\n   "
                 "  # A\n\n- a\n\n# B\n\n- i\n   "
                 "  # A\n\n- a\n\n# B\n\n- i\n\t"
                 "  # A\r\n\r\n- a\r\n\r\n# B\r\n\r\n- i\r\n   "
                 "  # A\n\n- a\n\n# B\n\n: t\n\n  d\n   "
                 "  # A\n\n- a\n\n# B\n\n[^1]: x\n   "))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (goto-char (1+ (string-search "# B" (buffer-string))))
      (should-error (djot-move-subtree-up) :type 'user-error)
      (should (equal (buffer-string) doc))))
  (dolist (doc '("# A\n\n- a\n\n# B\n\npara\n   "
                 "# A\n\n- a\n\n# B\n\n- i\n   "))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (goto-char (1+ (string-search "# B" (buffer-string))))
      (djot-move-subtree-up)
      (should (= (length (djot--headings)) 2))))
  ;; 2. H2: Narrowed C-RET / folded M-RET rejects incomplete restrictions,
  ;; while subtree-exact narrowing works and keeps tight sibling separation.
  (dolist (spec '(("# A\n\n::: note\nbody\n:::\n" 1 9 1)
                  ("# A\n\nHello world\n" 1 11 1)
                  ("Hello world\n\n# A\n" 1 6 1)
                  ("# A\n\nBody\n" 6 11 6)))
    (with-temp-buffer
      (insert (nth 0 spec))
      (djot-mode)
      (narrow-to-region (nth 1 spec) (nth 2 spec))
      (goto-char (nth 3 spec))
      (should-error (djot-insert-heading-respect-content) :type 'user-error)
      (widen)
      (should (equal (buffer-string) (nth 0 spec)))))
  (with-temp-buffer
    (insert "# A\n\nBody\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (narrow-to-region 1 5)
    (goto-char 1)
    (should-error (djot-meta-return) :type 'user-error)
    (should (= (length (djot--fold-overlays-in (point-min) (point-max))) 1))
    (widen)
    (should (equal (buffer-string) "# A\n\nBody\n")))
  (with-temp-buffer
    (insert "# A\n## Sub\n# B\n")
    (djot-mode)
    (goto-char 1)
    (djot-narrow-to-subtree)
    (djot-insert-heading-respect-content)
    (insert "New")
    (widen)
    (should (equal (buffer-string) "# A\n## Sub\n\n# New\n\n# B\n")))
  ;; 3. M1: C-RET rejects unclosed blocks & drops indent after list/footnote.
  (dolist (doc '("# A\n```py\nx = 1\n"
                 "# A\n::: note\nx\n"
                 "```py\nx = 1\n"))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (goto-char 1)
      (should-error (djot-insert-heading-respect-content) :type 'user-error)))
  (dolist (doc '("  # A\n\n- item\n"
                 "  # A\n\n1. ord\n"
                 "  # A\n\n[^1]: note\n"))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (goto-char 1)
      (djot-insert-heading-respect-content)
      (insert "B")
      (should (equal (mapcar #'caddr (djot--headings)) '("A" "B")))))
  (with-temp-buffer
    (insert "  # A\n\n- item\n\n  ## Sub\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (djot-meta-return)
    (insert "B")
    (should (equal (mapcar #'caddr (djot--headings)) '("A" "B"))))
  (with-temp-buffer
    (insert "  # A\n\n> quote\n")
    (djot-mode)
    (goto-char 1)
    (djot-insert-heading-respect-content)
    (insert "B")
    (should (equal (buffer-string) "  # A\n\n> quote\n\n  # B\n")))
  ;; 4. M2: Promoting/demoting last child reveals enclosing parent fold.
  (dolist (doc '("# P\n\n## A\n" "# P\n## A\n" "#\n##\n"))
    (dolist (mode '(djot outline))
      (dolist (cmd '(djot-promote-heading djot-demote-heading))
        (with-temp-buffer
          (insert doc)
          (djot-mode)
          (when (eq mode 'outline) (outline-minor-mode 1))
          (goto-char 1)
          (if (eq mode 'outline) (outline-hide-subtree) (djot-cycle))
          (goto-char (1+ (string-search "##" doc)))
          (funcall cmd)
          (should-not (invisible-p (point)))))))
  ;; 5. M3 & M4: Imenu cleanup handles deep trees & colliding stems in O(N).
  (with-temp-buffer
    (dotimes (i 250)
      (insert (make-string (1+ i) ?#) " H" (number-to-string i) "\n\n"))
    (djot-mode)
    (imenu--make-index-alist t)
    (text-mode)
    (should-not djot--mode-owner)
    (should-not djot-incremental-mode)
    (should-not imenu--index-alist))
  (let ((imenu-max-item-length 60)
        items)
    (dotimes (i 200)
      (let ((s (format "%s%04d" (make-string 56 ?x) i)))
        (push (cons s 1) items)
        (push (cons s 2) items)))
    (setq items (nreverse items))
    (djot--imenu-siblings items)
    (let ((seen (make-hash-table :test #'equal)))
      (dolist (it items)
        (should (<= (length (car it)) 60))
        (should-not (gethash (car it) seen))
        (puthash (car it) t seen))))
  (let ((imenu-max-item-length 1.0e+INF))
    (should (equal (djot--imenu-label "alpha" " (2)") "alpha (2)")))
  ;; 6. M5 & M6: C-RET / M-RET fold preservation & CRLF line endings.
  (dolist (doc '("# A\nBody\n" "# A\n\nBody\n\n# B\n"))
    (dolist (mode '(djot outline))
      (with-temp-buffer
        (insert doc)
        (djot-mode)
        (when (eq mode 'outline) (outline-minor-mode 1))
        (goto-char 1)
        (if (eq mode 'outline) (outline-hide-subtree) (djot-cycle))
        (djot-insert-heading-respect-content)
        (insert "New")
        (should-not (invisible-p (point)))
        (should (invisible-p (1+ (string-search "Body" (buffer-string)))))
        (should-not djot--fold-global-state))))
  (with-temp-buffer
    (insert "# A\n\n# B\n")
    (djot-mode)
    (goto-char 1)
    (djot-global-cycle)
    (djot-insert-heading-respect-content)
    (should-not (djot--fold-overlays-in (point-min) (point-max)))
    (should-not djot--fold-global-state))
  (dolist (spec '(("# A\r\n\r\nBody\r\n\r\n# B\r\n" cret)
                  ("# A\r\n```\r\nx\r\n```\r\n# B\r\n" cret)
                  ("intro\r\n\r\n# A\r\n" cret)
                  ("# A\r\n\r\nBody\r\n" mret)))
    (with-temp-buffer
      (insert (car spec))
      (djot-mode)
      (goto-char 1)
      (if (eq (cadr spec) 'cret)
          (djot-insert-heading-respect-content)
        (djot-meta-return))
      (should-not (string-match-p "\\(?:\\`\\|[^\r]\\)\n" (buffer-string)))))
  ;; 7. M7, M8, L4: Outline button sync, single clear call, overlap & match.
  (with-temp-buffer
    (dlet ((outline-minor-mode-use-buttons t))
      (insert "# H1\n\nbody1\n\n## H2\n\nbody2\n")
      (djot-mode)
      (outline-minor-mode 1)
      (goto-char 1)
      (outline-hide-subtree)
      (let ((fix (and (fboundp 'outline--fix-buttons)
                      (symbol-function 'outline--fix-buttons)))
            (flag-calls nil))
        (when fix
          (funcall fix (point-min) (point-max)))
        (cl-letf* ((orig (symbol-function 'outline-flag-region))
                   ((symbol-function 'outline-flag-region)
                    (lambda (from to flag)
                      (push (list from to flag) flag-calls)
                      (funcall orig from to flag))))
          (narrow-to-region 18 24)
          (djot-fold-show-all))
        (widen)
        (should (cl-some (lambda (call)
                           (and (< (nth 0 call) 18) (not (nth 2 call))))
                         flag-calls))
        (should-not (djot--outline-overlays-in (point-min) (point-max)))
        (when fix
          (let* ((ov (car (cl-remove-if-not
                           (lambda (o) (overlay-get o 'outline-button))
                           (overlays-at 1))))
                 (bs (and ov (overlay-get ov 'before-string))))
            (should (equal (get-text-property 0 'help-echo bs)
                           "Close this section")))))))
  (with-temp-buffer
    (insert (mapconcat (lambda (i) (format "# H%d\n\nbody\n\n" i))
                       (number-sequence 1 20) ""))
    (djot-mode)
    (outline-minor-mode 1)
    (goto-char 1)
    (outline-hide-body)
    (let ((calls 0))
      (cl-letf* ((orig (symbol-function 'outline-flag-region))
                 ((symbol-function 'outline-flag-region)
                  (lambda (&rest args)
                    (setq calls (1+ calls))
                    (apply orig args))))
        (djot-fold-show-all))
      (should (= calls 1))))
  (with-temp-buffer
    (insert "# H1\n\nbody1\n\n## H2\n\nbody2\n")
    (djot-mode)
    (outline-minor-mode 1)
    (with-suppressed-warnings ((obsolete outline-view-change-hook))
      (let ((o1 (make-overlay 5 26))
            (o2 (make-overlay 12 22))
            (outline-view-change-hook
             (list (lambda () (string-match "xyz" "xyz")))))
        (overlay-put o1 'invisible 'outline)
        (overlay-put o2 'invisible 'outline)
        (should (string-match "bc" "abcd"))
        (let ((saved (match-data)))
          (djot--outline-clear 14 16)
          (should (equal (match-data) saved)))
        (should-not (djot--outline-overlays-in (point-min) (point-max))))))
  ;; 8. M9, L1-L8: Container narrowing global fold, Imenu, field, inner cycle,
  ;; mid-CRLF narrow trim, text-read-only move, same-level overshoot, L9 edit.
  (with-temp-buffer
    (insert "::: outer\n\n```py\nx\ny\n```\n\n> q1\n> q2\n\n:::\n")
    (djot-mode)
    (narrow-to-region 12 37)
    (djot-global-cycle)
    (should (= (length (djot--fold-overlays-in (point-min) (point-max))) 2)))
  (with-temp-buffer
    (insert "# A\n\n## B\n")
    (djot-mode)
    (imenu--make-index-alist t)
    (let ((m (cdr (assoc ".." (cdr (assoc "A" imenu--index-alist))))))
      (should (marker-buffer m))
      (let ((imenu-use-markers nil))
        (imenu--make-index-alist t))
      (should-not (marker-buffer m))))
  (with-temp-buffer
    (insert "# Alpha\n\n# Alpha\n")
    (djot-mode)
    (let ((imenu-max-item-length 3)
          (imenu-use-markers nil))
      (imenu--make-index-alist t)
      (let ((expected (copy-tree imenu--index-alist)))
        (djot--imenu-refresh-if-active)
        (should (equal imenu--index-alist expected)))))
  (with-temp-buffer
    (insert (propertize "  " 'field 'prompt 'rear-nonsticky t)
            "## H2\n\nbody\n")
    (djot-mode)
    (outline-minor-mode 1)
    (goto-char 1)
    (should (equal (djot--outline-prefixes) [[1 3 5]]))
    (should (outline-on-heading-p t)))
  (with-temp-buffer
    (insert "# A\n\n```py\nx\n```\n\nEnd\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (goto-char 6)
    (should (equal (djot-cycle) "Already folded"))
    (let ((ovs (djot--fold-overlays-in (point-min) (point-max))))
      (should (= (length ovs) 1))
      (should (eq (overlay-get (car ovs) 'djot-fold) 'heading))))
  (with-temp-buffer
    (insert "# A\r\nbodyA\r\n# B\r\nbodyB\r\n")
    (djot-mode)
    (narrow-to-region 1 12)
    (goto-char 1)
    (djot-cycle)
    (let ((ov (car (djot--fold-overlays-in (point-min) (point-max)))))
      (should (= (overlay-end ov) 11))))
  (with-temp-buffer
    (insert "# A\n\nbodyA\n\n# B\n\nbodyB\n")
    (djot-mode)
    (goto-char 1)
    (djot-global-cycle)
    (put-text-property 6 10 'read-only t)
    (should-error (djot-move-subtree-down) :type 'text-read-only)
    (should (= (length (djot--fold-overlays-in (point-min) (point-max))) 2))
    (should (eq djot--fold-global-state 'overview)))
  (with-temp-buffer
    (insert "# A\n\n# B\n")
    (djot-mode)
    (goto-char 1)
    (should-error (djot-forward-heading-same-level 2) :type 'user-error)
    (should (= (point) 6)))
  (with-temp-buffer
    (insert "```elisp\n(+ 1 2)\n```\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (djot-edit-code-block)
    (insert ";; a\n")
    (djot-src-edit-exit)
    (should-not (invisible-p (point))))
  (with-temp-buffer
    (insert "# H\n\n```elisp\n(+ 1 2)\n```\n")
    (djot-mode)
    (outline-minor-mode 1)
    (goto-char 1)
    (search-forward "```elisp")
    (djot-edit-code-block)
    (let ((edit-buf (current-buffer))
          (src (djot--src-session-source djot--src-edit-session)))
      (with-current-buffer src
        (goto-char 1)
        (outline-hide-subtree))
      (with-current-buffer edit-buf
        (djot-src-edit-exit))
      (with-current-buffer src
        (should-not (invisible-p (point)))))))

(ert-deftest djot-mode-test-ra4-links-xref-eldoc-capf-and-lint ()
  "Verify RA.4 links, snapshot cache, xref, Eldoc, CAPF and lint fixes."
  ;; 1. Replay-range autolinks ignore suppressed `{...}' attributes.
  (with-temp-buffer
    (insert "{a=\" <https://a.org>{href=\"#bad\"}\n")
    (djot-mode)
    (goto-char 8)
    (should (equal (djot--link-at-point) "https://a.org"))
    (should (equal (djot--eldoc-function) "Link: https://a.org"))
    (should (equal (xref-backend-identifier-at-point 'djot) "https://a.org"))
    (should-not (djot--xref-references "#bad"))
    (should (equal (djot--xref-references "https://a.org") '(6)))
    (should-not (djot--lint-collect)))
  (with-temp-buffer
    (insert "<https://a.org>{% c %}{href=\"#Bad\"}\n")
    (djot-mode)
    (let ((issues (djot--lint-collect)))
      (should (= (length issues) 1))
      (should (string-search "Unknown document anchor #Bad"
                             (nth 2 (car issues))))))
  ;; 2. `djot--defs-snapshot' relocation vs explicit-ID & heading invalidation.
  (let ((scans 0))
    (cl-letf* ((orig (symbol-function 'djot--scan-document))
               ((symbol-function 'djot--scan-document)
                (lambda (&rest args)
                  (setq scans (1+ scans))
                  (apply orig args))))
      (with-temp-buffer
        (insert "Para one.\n\n# Heading\n\n[r]: /url\n")
        (djot-mode)
        (djot-block-at-point)
        (setq scans 0)
        (let* ((s1 (djot--defs-snapshot))
               (p1 (djot--link-at-point "Heading")))
          (should (= scans 1))
          (goto-char 5)
          (insert "XXXXX")
          (let* ((s2 (djot--defs-snapshot))
                 (p2 (djot--link-at-point "Heading")))
            (should (= scans 1))
            (should (eq s1 s2))
            (should (= p2 (+ p1 5)))
            (goto-char 1)
            (insert "w{#x} ")
            (let ((s3 (djot--defs-snapshot)))
              (should-not (eq s2 s3))
              (should (= (djot--link-at-point "x") 1))
              (delete-region 1 7)
              (should-not (djot--link-at-point "x"))
              (should (= (djot--link-at-point "Heading") p2)))
            (goto-char 1)
            (insert "{id=\"y\"}\n")
            (let ((s4 (djot--defs-snapshot)))
              (should (= (djot--link-at-point "y") 10))
              (delete-region 1 10)
              (should-not (eq s4 (djot--defs-snapshot)))
              (should-not (djot--link-at-point "y"))
              (should (= (djot--link-at-point "Heading") p2)))
            (goto-char 1)
            (search-forward "# Heading")
            (insert "2")
            (should-not (djot--link-at-point "Heading"))
            (should (= (djot--link-at-point "Heading2") p2)))))))
  ;; 3. `djot--follow-file' cleanup on missing fragment & `match-data' safety.
  (let* ((dir (make-temp-file "djot-ra4-follow-" t))
         (peer (expand-file-name "peer.dj" dir))
         (sample "tok-42"))
    (unwind-protect
        (progn
          (with-temp-file peer (insert "# Peer\n"))
          (with-temp-buffer
            (setq default-directory (file-name-as-directory dir))
            (insert "[bad](peer.dj#absent) [ok](peer.dj#Peer) "
                    "[web](https://a.org) [loc](#Top)\n\n# Top\n")
            (djot-mode)
            (goto-char 2)
            (should-error (djot-follow-link) :type 'user-error)
            (should-not (find-buffer-visiting peer))
            (cl-letf (((symbol-function 'browse-url) #'ignore))
              (dolist (needle '("[web]" "[loc]" "[ok]"))
                (let ((src (current-buffer)))
                  (save-window-excursion
                    (goto-char 1)
                    (search-forward needle)
                    (let ((pos (1+ (match-beginning 0))))
                      (should (string-match "\\([a-z]+\\)-\\([0-9]+\\)"
                                            sample))
                      (let ((saved (match-data)))
                        (goto-char pos)
                        (djot-follow-link)
                        (should (equal (match-data) saved))))
                    (set-buffer src)))))))
      (when-let* ((buf (find-buffer-visiting peer)))
        (kill-buffer buf))
      (delete-directory dir t)))
  ;; 4. Xref narrowing, shadowed notes, quoted `%' IDs, ref isolation & files.
  (with-temp-buffer
    (insert "~~~\n[fake][ref]\n~~~\n\n[see\nmore][ref]\n\n[ref]: /u\n")
    (djot-mode)
    (save-restriction
      (narrow-to-region 5 16)
      (goto-char 7)
      (should-not (xref-backend-identifier-at-point 'djot)))
    (save-restriction
      (goto-char 1)
      (search-forward "[see")
      (narrow-to-region (match-beginning 0) (line-end-position))
      (goto-char (1+ (point-min)))
      (should (equal (xref-backend-identifier-at-point 'djot) "ref"))))
  (with-temp-buffer
    (insert "[^a]: [old](t.dj#Target) [oldref][r]\n\n"
            "[^a]: [new](https://new.org) [actref][r]\n\n"
            "[r]: /u\n")
    (djot-mode)
    (dolist (dead '("old" "oldref"))
      (goto-char 1)
      (search-forward dead)
      (backward-char)
      (should-not (xref-backend-identifier-at-point 'djot)))
    (goto-char 1)
    (search-forward "new")
    (backward-char)
    (should (equal (xref-backend-identifier-at-point 'djot)
                   "https://new.org"))
    (search-forward "actref")
    (backward-char)
    (should (equal (xref-backend-identifier-at-point 'djot) "r")))
  (with-temp-buffer
    (insert "{id=\"a%20b\"}\n# H\n\n[go](#a%2520b) [zh](#%E4%B8%AD)\n\n# 中\n")
    (djot-mode)
    (goto-char 1)
    (search-forward "# H")
    (goto-char (match-beginning 0))
    (let ((tagged (xref-backend-identifier-at-point 'djot)))
      (should (equal tagged "#a%20b"))
      (should (= (length (xref-backend-definitions 'djot tagged)) 1))
      (should (= (length (xref-backend-references 'djot tagged)) 1))
      (should (= (length (xref-backend-definitions 'djot "#a%20b")) 1))
      (should (= (length (xref-backend-references 'djot "#a%20b")) 1))
      (should (= (length (xref-backend-definitions 'djot "#%E4%B8%AD")) 1))
      (should (= (length (xref-backend-references 'djot "#%E4%B8%AD")) 1))))
  (with-temp-buffer
    (insert "> {.cls}\n> [^n]: body\n\n::: box\n{#t1}\n| a |\n|---|\n:::\n")
    (djot-mode)
    (goto-char 1)
    (search-forward "{.cls}")
    (let ((node (list :type 'footnote-definition
                      :beg (match-beginning 0)
                      :end (save-excursion (search-forward "body") (point)))))
      (should (= (djot--block-body-beg node)
                 (save-excursion (search-forward "[^n]:")
                                 (match-beginning 0)))))
    (goto-char 1)
    (search-forward "{#t1}")
    (let ((node (list :type 'table
                      :beg (match-beginning 0)
                      :end (save-excursion (search-forward "|---|") (point)))))
      (should (= (djot--block-body-beg node)
                 (save-excursion (search-forward "| a |")
                                 (match-beginning 0))))))
  (let (ref-id)
    (with-temp-buffer
      (insert "[x][target]\n\n[target]: /u\n")
      (djot-mode)
      (goto-char 5)
      (setq ref-id (xref-backend-identifier-at-point 'djot)))
    (with-temp-buffer
      (insert "[direct](target)\n")
      (djot-mode)
      (should-not (djot--xref-references ref-id))))
  (let* ((dir (make-temp-file "djot-ra4-up-" t))
         (upper (expand-file-name "UPPER.DJ" dir))
         (whole (expand-file-name "WHOLE.DJ" dir))
         (inserts 0)
         (count-insert (lambda (&rest _) (setq inserts (1+ inserts)))))
    (unwind-protect
        (progn
          (with-temp-file upper (insert "# Top\n"))
          (with-temp-file whole (insert "body\n"))
          (with-temp-buffer
            (setq default-directory (file-name-as-directory dir))
            (djot-mode)
            (advice-add 'insert-file-contents :before count-insert)
            (unwind-protect
                (progn
                  (should (= (length (djot--xref-resolve-file "WHOLE.DJ")) 1))
                  (should (= inserts 0))
                  (should (string-match "\\(sentinel\\)" "sentinel"))
                  (let ((saved (match-data))
                        (case-fold-search nil))
                    (should (= (length (djot--xref-resolve-file
                                        "UPPER.DJ#Top"))
                               1))
                    (should (= inserts 1))
                    (should (equal (match-data) saved))))
              (advice-remove 'insert-file-contents count-insert))))
      (delete-directory dir t)))
  ;; 5. Namespace separation (`[#ghost]' vs `{#ghost}') and `#fn<N>' cands.
  (with-temp-buffer
    (insert "[#ghost]: https://example.org\n\n"
            "- {#ghost}\n  tight\n\n"
            "Text[^a].\n\n[^a]: Note.\n\n"
            "[x](#")
    (djot-mode)
    (goto-char 1)
    (search-forward "{#ghost}")
    (goto-char (match-beginning 0))
    (should-not (xref-backend-identifier-at-point 'djot))
    (goto-char (point-max))
    (let ((anchor-cands (nth 2 (djot--completion-at-point))))
      (should (member "fn1" anchor-cands))
      (should (member "fnref1" anchor-cands))
      (should-not (member "ghost" anchor-cands)))
    (insert ") [y][")
    (let ((ref-cands (nth 2 (djot--completion-at-point))))
      (should (member "#ghost" ref-cands)))
    (let ((table (xref-backend-identifier-completion-table 'djot))
          (urls (djot--link-url-candidates)))
      (should (member "#fn1" table))
      (should (member "#fnref1" table))
      (should (member "#fn1" urls))
      (should (member "#fnref1" urls))
      (should (member "[#ghost]" urls))
      (should-not (member "#ghost" urls))))
  ;; 6. Eldoc: image ref to `#Intro' and CRLF / container-scoped footnotes.
  (dolist (inc '(t nil))
    (with-temp-buffer
      (insert "# Intro\n\n![alt][pic]\n\n[pic]: #Intro\n")
      (djot-mode)
      (unless inc (djot-incremental-mode -1))
      (goto-char 1)
      (search-forward "alt")
      (should (equal (djot--eldoc-function) "[pic] -> #Intro"))))
  (dolist (case '(("[^e]\r\n\r\n[^e]:\r\n\r\n  Body\r\n" "[^e]: Body")
                  ("[^e]\n\n> [^e]:\n>\n> Next\n" "[^e]")
                  ("[^e]\n\n[^e]:\n\n> Quote\n" "[^e]")
                  ("[^e]\n\n- [^e]:\n\n  Next\n" "[^e]")
                  ("[^e]\n\n- [^e]:\n\n   Inside\n" "[^e]: Inside")
                  ("[^e]\n\n> [^e]:\n>\n>   Inside\n" "[^e]: Inside")))
    (with-temp-buffer
      (insert (car case))
      (djot-mode)
      (goto-char 2)
      (should (equal (djot--eldoc-function) (cadr case)))))
  ;; 7. CAPF mid-line before code, inside attrs, and narrowed annotation.
  (with-temp-buffer
    (insert "[see][`code`\n\n"
            "{title=\"[see][re\"}\npara\n\n"
            "[ref]: https://a.org\n")
    (djot-mode)
    (goto-char 7)
    (should (member "ref" (nth 2 (djot--completion-at-point))))
    (goto-char 1)
    (search-forward "[see][re")
    (should-not (djot--completion-at-point))
    (save-restriction
      (narrow-to-region 1 9)
      (goto-char 7)
      (let* ((res (djot--completion-at-point))
             (ann (plist-get (nthcdr 3 res) :annotation-function)))
        (should (string-search "https://a.org" (funcall ann "ref"))))))
  ;; 8. `djot-lint' narrowing, mode-switch guard, and report re-adoption.
  (save-window-excursion
    (let ((src (generate-new-buffer " *djot-ra4-lint*"))
          rep rep2)
      (unwind-protect
          (progn
            (with-current-buffer src
              (insert "[x][bad]\n")
              (djot-mode)
              (setq rep (djot-lint)))
            (with-current-buffer rep
              (narrow-to-region 1 10)
              (setq rep2 (djot-lint))
              (should (eq rep rep2))
              (should-not (buffer-narrowed-p))
              (should (string-search "Undefined link reference"
                                     (buffer-string))))
            (with-current-buffer src
              (text-mode))
            (with-current-buffer rep
              (should-error (djot-lint) :type 'user-error))
            (should-not (buffer-local-value 'djot--lint-report src))
            (with-current-buffer src
              (djot-mode)
              (setq djot--lint-report nil))
            (with-current-buffer rep
              (setq rep2 (djot-lint))
              (should (eq rep rep2))))
        (dolist (b (list src rep rep2))
          (when (buffer-live-p b) (kill-buffer b)))))))

(ert-deftest djot-mode-test-ra4-audit-fixes ()
  "Verify all confirmed RA.4 audit fixes across links, xref, eldoc, CAPF, lint."
  ;; M17: whole-multiline-comment parity in mode autolink resolution & lint.
  (with-temp-buffer
    (insert "{% a\n<https://a.org>{href=\"https://X.org\"}")
    (djot-mode)
    (goto-char 8)
    (should (equal (djot--link-at-point) "https://X.org"))
    (should (equal (djot--eldoc-function) "Link: https://X.org"))
    (should (equal (substring-no-properties
                    (xref-backend-identifier-at-point 'djot))
                   "https://X.org")))
  (with-temp-buffer
    (insert "{% a\n<https://a.org>{href=\"#missing\"}\n")
    (djot-mode)
    (should (equal (djot--lint-collect)
                   '((6 38 "Unknown document anchor #missing")))))
  ;; L10: `djot--defs-snapshot' preserves `match-data' across container builds.
  (with-temp-buffer
    (insert "Para\n\n> quoted [a]: https://example.com\n\n# Head\n")
    (djot-mode)
    (string-match "\\(345\\)" "0123456789")
    (let ((before (match-data)))
      (djot--defs-snapshot nil)
      (should (equal (match-data) before))))
  ;; M1: `xref-backend-definitions' widens before seeking saved link position.
  (with-temp-buffer
    (insert "# foo\n\n# bar\n\n[to-bar](#bar)\n[to-foo][r]\n\n[r]: #foo\n")
    (djot-mode)
    (search-backward "[to-foo]")
    (let ((id (xref-backend-identifier-at-point 'djot)))
      (goto-char (point-min))
      (search-forward "[to-bar]")
      (narrow-to-region (match-beginning 0) (match-end 0))
      (should (equal (mapcar #'xref-item-summary
                             (xref-backend-definitions 'djot id))
                     '("[r]: #foo")))))
  ;; M2: `djot--attrs-span-id' requires matching ownership on attrs & spans.
  (dolist (doc '("{#foo}\nFirst\n\n- {#foo}\n  bar\n"
                 "{#dup}\nFirst\n\n{#dup}\nSecond\n"
                 "{#foo}\nFirst\n\n{#foo}\n\nbar\n"
                 "a[^1]\n\n[^1]: note\n\n[^u]: *a*{#fn1}\n"
                 "{#tbl}\n| x |\n|---|\n| 1 |\n\n{#tbl}\n^ cap\n"
                 "[a]{#dup} [b]{#dup}\n"))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (goto-char (point-max))
      (search-backward "{#")
      (forward-char 1)
      (should-not (xref-backend-identifier-at-point 'djot))))
  (with-temp-buffer
    (insert "| x |\n|---|\n| 1 |\n\n{#cap}\n^ cap\n")
    (djot-mode)
    (goto-char 21)
    (should (equal (xref-backend-identifier-at-point 'djot) "#cap")))
  ;; M3: unused footnote headings never synthesize phantom `#id' anchors.
  (with-temp-buffer
    (insert "[^u]: # Ghost\n")
    (djot-mode)
    (goto-char 10)
    (should-not (xref-backend-identifier-at-point 'djot)))
  ;; M4: empty `{id=""}' neither creates `#` anchors nor collides with `[#]:'.
  (with-temp-buffer
    (insert "[#]: https://a.example\n\n{id=\"\"}\npara\n\n[x](#)\n[y][#]\n")
    (djot-mode)
    (goto-char 27)
    (should-not (xref-backend-identifier-at-point 'djot))
    (should-not (member "#" (djot--link-url-candidates))))
  ;; M5: `[#foo]' survives plain-string xref round-trips without clobbering.
  (with-temp-buffer
    (insert "[#foo]: https://example.com\n\n[x][#foo]\n")
    (djot-mode)
    (let ((table (xref-backend-identifier-completion-table 'djot)))
      (should (member "[#foo]" table))
      (should (= (length (xref-backend-definitions 'djot "[#foo]")) 1))
      (should (= (length (xref-backend-references 'djot "[#foo]")) 1))
      (should-not (xref-backend-definitions 'djot "#foo"))))
  (with-temp-buffer
    (insert "# foo\n\n[#foo]: https://example.com\n\n[h](#foo)\n[r][#foo]\n")
    (djot-mode)
    (let ((table (xref-backend-identifier-completion-table 'djot)))
      (should (member "#foo" table))
      (should (member "[#foo]" table))
      (should (equal (djot-mode-test--xref-positions
                      (xref-backend-definitions 'djot "#foo"))
                     '(1)))
      (should (equal (djot-mode-test--xref-positions
                      (xref-backend-definitions 'djot "[#foo]"))
                     '(8)))))
  ;; M6: `djot--block-body-beg' keeps multiline inline spans as body start.
  (dolist (doc '("{#p1}\n{% a\nb %}\npara\n" "{#p1}\n{#p2\n.c}\npara\n"))
    (with-temp-buffer
      (insert doc)
      (djot-mode)
      (dolist (pos '(2 8))
        (goto-char pos)
        (should (equal (xref-backend-identifier-at-point 'djot) "#p1")))))
  (with-temp-buffer
    (insert "- a\n\n  {#p1}\n  {#p2\n .c}\n  para\n")
    (djot-mode)
    (goto-char 16)
    (should (equal (xref-backend-identifier-at-point 'djot) "#p1")))
  (with-temp-buffer
    (insert "- a\n\n  {#p1}\n  {#p2\n  .c}\n  para\n")
    (djot-mode)
    (goto-char 29)
    (should (equal (xref-backend-identifier-at-point 'djot) "#p2")))
  ;; M7: unresolved refs with overrides work in Eldoc/Xref, warn in lint.
  (with-temp-buffer
    (insert "# H\n\n[^f]\n\n[^f]: note\n\n"
            "[x][undef]{href=\"#H\"} [y][undef]{href=\"#fn1\"} "
            "![i][undef]{src=\"x.png\"}\n")
    (djot-mode)
    (goto-char 1)
    (search-forward "[x]")
    (backward-char 2)
    (let ((id (xref-backend-identifier-at-point 'djot)))
      (should (equal (djot--eldoc-function) "[undef] -> #H (# H)"))
      (should (equal (substring-no-properties id) "#H"))
      (should (equal (djot-mode-test--xref-positions
                      (xref-backend-definitions
                       'djot (substring-no-properties id)))
                     '(1))))
    (search-forward "[y]")
    (backward-char 2)
    (should (equal (djot--eldoc-function) "[undef] -> #fn1 ([^f]: note)"))
    (search-forward "![i]")
    (backward-char 2)
    (should (equal (djot--eldoc-function) "[undef] -> x.png"))
    (should (= (length (djot--lint-collect)) 3)))
  ;; M8: empty-first-line footnote summary never leaks past `fn-node' `:end'.
  (dolist (case '(("[^1]\n\n- > [^1]:\n>\n>  body\n" "[^1]")
                  ("[^1]\n\n- > [^1]:\n  >\n  >  body\n" "[^1]: body")
                  ("[^a]\n\n[^a]: > [^b]:\n      >\n>  body\n\n  [^b]\n"
                   "[^b]")
                  ("[^1]\n\n::: box\n[^1]:\n:::\n  outside\n" "[^1]")))
    (with-temp-buffer
      (insert (car case))
      (djot-mode)
      (goto-char (if (string-search "[^b]" (car case)) (- (point-max) 3) 2))
      (should (equal (djot--eldoc-function) (cadr case)))))
  ;; M9: image alt inner links yield no lint or xref-reference positives.
  (with-temp-buffer
    (insert "![alt [x](#bad) <https://a.ex>{href=\"#bad\"} "
            "[y][missing]](img.png)\n[![img][missing]](u)\n")
    (djot-mode)
    (should (equal (mapcar #'cl-third (djot--lint-collect))
                   '("Undefined image reference")))
    (should-not (djot--xref-references "#bad")))
  ;; M11: exact-first anchor lookup matches raw `{id="a%20b"}' via `#a%20b'.
  (with-temp-buffer
    (insert "{id=\"a%20b\"}\nPara\n\n[a](#a%20b)\n")
    (djot-mode)
    (should-not (djot--lint-collect))
    (goto-char 21)
    (should (= (djot--link-at-point) 14))
    (should (equal (djot--eldoc-function) "#a%20b -> Para"))
    (should (equal (djot--xref-references "#a%20b") '(20))))
  ;; M12: `'direct' autolink attr mode avoids rescanning leading text.
  (with-temp-buffer
    (let ((text (concat (make-string 1000 ?a)
                        "<https://e.x>{href=\"#a\"}")))
      (insert text "\n")
      (djot-mode)
      (should (equal (car (djot--autolink-trailing-attrs text 1013 'direct))
                     '(("href" . "#a"))))))
  ;; M13 + L6: link, Eldoc & Xref agree at EOB & narrowed `point-max'.
  (with-temp-buffer
    (insert "[a](https://x.ex)")
    (djot-mode)
    (goto-char (point-max))
    (should (equal (djot--link-at-point) "https://x.ex"))
    (should (equal (djot--eldoc-function) "Link: https://x.ex"))
    (should (equal (xref-backend-identifier-at-point 'djot)
                   "https://x.ex")))
  (with-temp-buffer
    (insert "[go](https://e.org) rest\n")
    (djot-mode)
    (narrow-to-region 1 20)
    (goto-char (point-max))
    (should (equal (djot--link-at-point) "https://e.org"))
    (should (equal (djot--eldoc-function) "Link: https://e.org"))
    (should (equal (xref-backend-identifier-at-point 'djot) "https://e.org")))
  (with-temp-buffer
    (insert "{#a}\n# H")
    (djot-mode)
    (narrow-to-region 9 9)
    (goto-char 9)
    (should (equal (xref-backend-identifier-at-point 'djot) "#a")))
  ;; M14-M16 + L7-L9: CAPF fence/URL/autolink/unmatched guards & `) '/space IDs.
  (with-temp-buffer
    (insert "````el\ncode\n````\n")
    (djot-mode)
    (goto-char 4)
    (should-not (djot--completion-at-point)))
  (with-temp-buffer
    (let ((djot-code-block-mode-alist nil))
      (insert "```el\ncode\n```\n")
      (djot-mode)
      (goto-char 6)
      (should-not (djot--completion-at-point))))
  (with-temp-buffer
    (insert "# Heading\n\n[ref]: https://e.org\n\n[^fn1]: note\n\n"
            "<https://a.com/[^fn>\n\n[x](https://a.com/[^fn)\n\n"
            "foo][^fn\n\n![alt](#He\n\n\\[a][re\n\nfoo][re\n\n[a][ref][\n\n"
            "[a](b)](#He\n\n[a][r\r\n")
    (djot-mode)
    (dolist (pat '("[^fn>" "[^fn)" "![alt](#He" "\\[a][re" "foo][re"
                   "[a][ref][" "[a](b)](#He" "[a][r\r"))
      (goto-char 1)
      (search-forward pat)
      (when (member pat '("[^fn>" "[^fn)")) (backward-char 1))
      (should-not (djot--completion-at-point)))
    (goto-char 1)
    (search-forward "[^fn1]:")
    (backward-char 3)
    (should-not (djot--completion-at-point))
    (goto-char 1)
    (search-forward "foo][^fn")
    (should (equal (nth 2 (djot--completion-at-point)) '("fn1")))
    (goto-char 1)
    (search-forward "[a][r\r")
    (backward-char 1)
    (should (equal (nth 2 (djot--completion-at-point)) '("Heading" "ref"))))
  (with-temp-buffer
    (insert "{id=\"a)b\"}\nPara1\n\n{id=\"a b\"}\nPara2\n\n[j](#a ")
    (djot-mode)
    (should (equal (djot--format-link "txt" "#a)b") "[txt](#a%29b)"))
    (goto-char (point-max))
    (let ((capf (djot--completion-at-point)))
      (should (equal (buffer-substring-no-properties
                      (nth 0 capf) (nth 1 capf))
                     "a "))
      (should (member "a b" (nth 2 capf)))))
  ;; L1-L5: `djot--follow-file' cleanup, autolink attr Eldoc/link, image `#`,
  ;; bare word + comment `{#id}', and blockquote-shadowed footnote dead link.
  (let* ((dir (make-temp-file "djot-ra4-l1-" t))
         (target (expand-file-name "sub.dj" dir)))
    (unwind-protect
        (progn
          (with-temp-file target (insert "# Top\n"))
          (with-temp-buffer
            (insert "[go](sub.dj#Top)\n")
            (djot-mode)
            (setq default-directory (file-name-as-directory dir))
            (goto-char 2)
            (let ((orig (symbol-function 'djot--link-at-point)))
              (cl-letf (((symbol-function 'djot--link-at-point)
                         (lambda (&optional frag)
                           (if frag
                               (error "Simulated quit")
                             (funcall orig frag)))))
                (should-error (djot-follow-link))))
            (should-not (find-buffer-visiting target))))
      (when-let* ((b (find-buffer-visiting target))) (kill-buffer b))
      (delete-directory dir t)))
  (with-temp-buffer
    (insert "# Sec\n\n<https://a.org>{href=\"#Sec\"}\n\n"
            "![pic](#Sec)\n![alt][p]\n\n[p]: #Sec\n")
    (djot-mode)
    (let ((p-def (save-excursion
                   (goto-char 1)
                   (search-forward "[p]:")
                   (match-beginning 0))))
      (goto-char 25)
      (should (= (djot--link-at-point) 1))
      (should (equal (djot--eldoc-function) "#Sec -> # Sec"))
      (goto-char 44)
      (should-not (djot--link-at-point))
      (goto-char 56)
      (should (= (djot--link-at-point) p-def))))
  (with-temp-buffer
    (insert "word{% c %}{#w3}\na\\*b{#e}\nfoo{#id} bar\n")
    (djot-mode)
    (goto-char 2)
    (should (equal (xref-backend-identifier-at-point 'djot) "#w3"))
    (goto-char 18)
    (should-not (xref-backend-identifier-at-point 'djot))
    (goto-char 21)
    (should (equal (xref-backend-identifier-at-point 'djot) "#e"))
    (goto-char 36)
    (should-not (xref-backend-identifier-at-point 'djot)))
  (with-temp-buffer
    (insert "See [^a].\n\n> [^a]: [old](https://old.org)\n>\n"
            "> [^a]: [new](https://new.org)\n")
    (djot-mode)
    (goto-char 22)
    (should-not (xref-backend-identifier-at-point 'djot)))
  ;; L11: Eldoc `[x](#)', invalid `%FF'/'%00', control chars & long fragments.
  (with-temp-buffer
    (let ((long-id (make-string 140 ?a)))
      (insert (format "[x](#) [y](#%%FF) [z](#%%00) [w](#%s)\n\n" long-id)
              "[^a]\n\n[^a]: hi\x0cthere\n")
      (djot-mode)
      (goto-char 2)
      (should (equal (djot--eldoc-function) "Link: #"))
      (goto-char 9)
      (should (equal (djot--eldoc-function) "Unknown anchor: #%FF"))
      (goto-char 19)
      (should (equal (djot--eldoc-function) "Unknown anchor: #%00"))
      (goto-char 29)
      (should (equal (djot--eldoc-function)
                     (format "Unknown anchor: #%s..." (make-string 117 ?a))))
      (search-forward "[^a]")
      (backward-char 1)
      (should (equal (djot--eldoc-function) "[^a]: hi there"))))
  ;; L12: `djot-lint' rejects non-djot buffers; orphaned report refreshes R1.
  (with-temp-buffer
    (text-mode)
    (insert "[x](#bad)\n")
    (should-error (djot-lint) :type 'user-error))
  (save-window-excursion
    (let ((src (generate-new-buffer " *djot-l12-src*"))
          rep1 rep2)
      (unwind-protect
          (progn
            (with-current-buffer src
              (insert "[x](#bad)\n")
              (djot-mode)
              (setq rep1 (djot-lint)))
            (with-current-buffer src
              (text-mode))
            (with-current-buffer rep1
              (goto-char (point-min))
              (forward-line 3)
              (should-error (push-button) :type 'user-error))
            (with-current-buffer src
              (djot-mode)
              (setq djot--lint-report nil)
              (setq rep2 (djot-lint)))
            (with-current-buffer src
              (insert "\n[y](#also-bad)\n"))
            (with-current-buffer rep1
              (let ((refreshed (djot-lint)))
                (should (eq refreshed rep1))
                (should (string-search "#also-bad" (buffer-string))))))
        (dolist (b (list src rep1 rep2))
          (when (buffer-live-p b) (kill-buffer b)))))))

(ert-deftest djot-mode-test-ra5-inline-links-footnotes-and-templates ()
  "Verify RA.5 inline toggles, link formatting, footnotes, and templates."
  ;; 1. Whole-line/padded unwrap, whitespace-only rules, blockquote blanks.
  (with-temp-buffer
    (djot-mode)
    (let ((transient-mark-mode t))
      (dolist (sample '("*hello*\n" "  *hello*  "))
        (erase-buffer)
        (insert sample)
        (push-mark 1 t t)
        (goto-char (point-max))
        (djot-toggle-strong)
        (should-not (string-search "*" (buffer-string)))
        (should (string-search "hello" (buffer-string))))
      (erase-buffer)
      (insert "{=  hello  =}")
      (push-mark 3 t t)
      (goto-char 12)
      (djot-toggle-mark)
      (should (equal (buffer-string) "  hello  "))
      (dolist (fn '(djot-toggle-strong djot-toggle-emph
                    djot-toggle-superscript djot-toggle-subscript))
        (erase-buffer)
        (insert "   ")
        (push-mark 1 t t)
        (goto-char (point-max))
        (should-error (funcall fn) :type 'user-error)
        (should (use-region-p))
        (should (equal (buffer-string) "   ")))
      (dolist (pair '((djot-toggle-code "`   `")
                      (djot-toggle-mark "{=   =}")
                      (djot-toggle-delete "{-   -}")
                      (djot-toggle-insert "{+   +}")
                      (djot-toggle-span "[   ]{}")))
        (erase-buffer)
        (insert "   ")
        (push-mark 1 t t)
        (goto-char (point-max))
        (funcall (car pair))
        (should (equal (buffer-string) (cadr pair))))
      (erase-buffer)
      (insert "> a\n>\n> b")
      (push-mark 3 t t)
      (goto-char (point-max))
      (should-error (djot-toggle-strong) :type 'user-error)
      (erase-buffer)
      (insert "a\n>\nb")
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-toggle-strong)
      (should (equal (buffer-string) "*a\n>\nb*"))))
  ;; 2. Link formatting, blank-line rejection, and clipboard match-data.
  (should (equal (djot--format-link "Intro" "[]") "[Intro][]"))
  (should (equal (djot--format-link "Esc" "[a\\]b]") "[Esc][a\\]b]"))
  (should-not (djot--ref-target-p "[a][b]"))
  (should-not (djot--ref-target-p "[a [b]]"))
  (should (equal (djot-render-html (djot--format-link "Bad" "[a][b]"))
                 "<p><a href=\"[a][b]\">Bad</a></p>\n"))
  (should (equal (djot-render-html (djot--format-link "Nested" "[a [b]]"))
                 "<p><a href=\"[a [b]]\">Nested</a></p>\n"))
  (with-temp-buffer
    (djot-mode)
    (let ((transient-mark-mode t)
          (prompts 0))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _)
                   (setq prompts (1+ prompts))
                   "https://a.org")))
        (insert "Para 1\n\nPara 2")
        (push-mark 1 t t)
        (goto-char (point-max))
        (should-error (djot-insert-link "https://a.org") :type 'user-error)
        (should (use-region-p))
        (should-error (call-interactively #'djot-insert-link) :type 'user-error)
        (should (= prompts 0))
        (erase-buffer)
        (insert "> a\n>\n> b")
        (push-mark 3 t t)
        (goto-char (point-max))
        (should-error (djot-insert-link "https://a.org") :type 'user-error))))
  (let ((sample "k-9")
        (kill-ring '("  https://example.org/p  ")))
    (should (string-match "\\([a-z]+\\)-\\([0-9]+\\)" sample))
    (let ((saved (match-data)))
      (should (equal (djot--clipboard-url) "https://example.org/p"))
      (should (equal (match-data) saved))))
  ;; 3. Footnotes: CRLF, narrowed/CRLF/blockquote context, same-line jump,
  ;;    and same-line link-definition renumbering indentation.
  (dolist (spec '(("Body.\r\n\r\n" "Body[^1].\r\n\r\n[^1]: ")
                  ("Body.\r\n" "Body[^1].\r\n\r\n[^1]: ")
                  ("Body.\r\nTail" "Body[^1].\r\nTail\r\n\r\n[^1]: ")))
    (with-temp-buffer
      (insert (car spec))
      (djot-mode)
      (goto-char 5)
      (djot-insert-footnote)
      (should (equal (buffer-string) (cadr spec)))))
  (with-temp-buffer
    (djot-mode)
    (djot-insert-footnote)
    (should (equal (buffer-string) "[^1]\n\n[^1]: ")))
  (with-temp-buffer
    (insert "x[^1]\r\n\r\n[^1]:\r\n  body\r\n")
    (djot-mode)
    (goto-char 12)
    (should (equal (djot--footnote-context-at-point) '(def . "1")))
    (save-restriction
      (narrow-to-region 16 (point-max))
      (goto-char 19)
      (should (equal (djot--footnote-context-at-point) '(def . "1")))))
  (with-temp-buffer
    (insert "```djot\n[^1]: fake\n```\n\n> See [^my\n> note].\n\n"
            "[^my note]: ok\n")
    (djot-mode)
    (save-restriction
      (narrow-to-region 9 19)
      (goto-char 11)
      (should-not (djot--footnote-context-at-point)))
    (goto-char 1)
    (search-forward "[^my")
    (should (equal (djot--footnote-context-at-point) '(ref . "my note"))))
  (with-temp-buffer
    (insert "A[^5] and B[^5].\n\n[^5]: note\n")
    (djot-mode)
    (let ((second-pos (save-excursion
                        (goto-char 1)
                        (search-forward "B[^5]")
                        (match-beginning 0)))
          (seen nil))
      (goto-char 1)
      (search-forward "[^5]:")
      (backward-char 2)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p cands &rest _)
                   (setq seen (mapcar #'car cands))
                   (nth 1 seen))))
        (djot-footnote-action)
        (should (= (length seen) 2))
        (should-not (equal (nth 0 seen) (nth 1 seen)))
        (should (= (point) (1+ second-pos))))))
  (let ((ok-doc (concat "[^2][^3][^4][^5][^6][^7][^8][^9][^10][^1]\n\n"
                        "[^1]:  [foo]: https://example.org/\n"
                        "        bar\n\n[foo][]\n"))
        (tight-doc (concat "[^2][^3][^4][^5][^6][^7][^8][^9][^10][^1]\n\n"
                           "[^1]: [foo]: https://example.org/\n"
                           "       bar\n\n[foo][]\n"))
        (shrink-doc (concat "x[^20]\n\n[^20]: [foo]: https://example.org/\n"
                            "        bar\n\n[foo][]\n")))
    (with-temp-buffer
      (insert tight-doc)
      (djot-mode)
      (should-error (djot-renumber-footnotes) :type 'user-error)
      (should (equal (buffer-string) tight-doc)))
    (with-temp-buffer
      (insert ok-doc)
      (djot-mode)
      (let ((before (djot-render-html (buffer-string))))
        (djot-renumber-footnotes)
        (should (equal (djot-render-html (buffer-string)) before))
        (should (string-search "[^10]: [foo]:" (buffer-string)))))
    (with-temp-buffer
      (insert shrink-doc)
      (djot-mode)
      (let ((before (djot-render-html (buffer-string))))
        (djot-renumber-footnotes)
        (should (equal (djot-render-html (buffer-string)) before))
        (should (string-search "[^1]:  [foo]:" (buffer-string))))))
  ;; 4. Structure templates: fences, quotes, comments, tables, errors, CRLF.
  (with-temp-buffer
    (insert ">")
    (djot-mode)
    (djot-insert-code-block "elisp")
    (insert "(+ 1 2)")
    (should (equal (buffer-string) "> ```elisp\n> (+ 1 2)\n> ```"))
    (should (string-prefix-p "<blockquote>\n<pre>"
                             (djot-render-html (buffer-string)))))
  (with-temp-buffer
    (insert ">   > ")
    (djot-mode)
    (djot-insert-code-block "elisp")
    (should (equal (buffer-string) ">   > ```elisp\n>   > \n>   > ```"))
    (should (string-prefix-p "<blockquote>\n<blockquote>\n<pre>"
                             (djot-render-html (buffer-string)))))
  (with-temp-buffer
    (insert ">>")
    (djot-mode)
    (djot-insert-code-block "elisp")
    (should (equal (buffer-string) ">>\n\n```elisp\n\n```"))
    (should (string-search "<pre><code class=\"language-elisp\">"
                           (djot-render-html (buffer-string))))
    (should-error (djot-insert-code-block "python extra") :type 'user-error)
    (should-error (djot-insert-code-block "a`b") :type 'user-error)
    (should-error (djot-insert-structure-template "div" "foo bar")
                  :type 'user-error))
  (with-temp-buffer
    (insert "foo bar\r\n")
    (djot-mode)
    (let ((transient-mark-mode t))
      (push-mark 5 t t)
      (goto-char 8)
      (djot-insert-code-block "elisp")
      (should (equal (buffer-string) "foo \r\n\r\n```elisp\r\nbar\r\n```\r\n"))
      (should (string-search "<pre><code class=\"language-elisp\">bar\n"
                             (djot-render-html (buffer-string)))))
    (erase-buffer)
    (insert "foo\r\n")
    (goto-char 4)
    (djot-insert-code-block "elisp")
    (should (equal (buffer-string) "foo\r\n\r\n```elisp\r\n\r\n```\r\n"))
    (should (string-search "<pre><code class=\"language-elisp\">"
                           (djot-render-html (buffer-string)))))
  (with-temp-buffer
    (djot-mode)
    (let ((transient-mark-mode t))
      (insert "a\nb\nNext\n")
      (push-mark 1 t t)
      (goto-char 5)
      (djot-insert-structure-template "quote")
      (should (equal (buffer-string) "> a\n> b\n\nNext\n"))
      (should (equal (djot-render-html (buffer-string))
                     "<blockquote>\n<p>a\nb</p>\n</blockquote>\n<p>Next</p>\n"))
      (erase-buffer)
      (insert "foo bar baz")
      (push-mark 5 t t)
      (goto-char 8)
      (djot-insert-structure-template "quote")
      (should (equal (buffer-string) "foo \n\n> bar\n\n baz"))
      (should (string-search "<blockquote>\n<p>bar</p>\n</blockquote>"
                             (djot-render-html (buffer-string))))
      (erase-buffer)
      (insert "a\r\n\r\nb\r\n")
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-insert-structure-template "quote")
      (should (equal (buffer-string) "> a\r\n>\r\n> b\r\n"))))
  (with-temp-buffer
    (djot-mode)
    (let ((transient-mark-mode t))
      (dolist (bad '("100% ok" "foo } bar"))
        (erase-buffer)
        (insert bad)
        (push-mark 1 t t)
        (goto-char (point-max))
        (should-error (djot-insert-structure-template "comment")
                      :type 'user-error)
        (should (use-region-p))
        (should (equal (buffer-string) bad)))
      (erase-buffer)
      (insert "\n\n")
      (push-mark 1 t t)
      (goto-char (point-max))
      (should-error (djot-insert-structure-template "comment")
                    :type 'user-error)
      (should (use-region-p))
      (erase-buffer)
      (insert "line 1\r\n\r\nline 2\r\n")
      (push-mark 1 t t)
      (goto-char (point-max))
      (djot-insert-structure-template "comment")
      (should (equal (buffer-string) "{% line 1 %}\r\n\r\n{% line 2 %}\r\n"))
      (should (equal (djot-render-html (buffer-string)) ""))
      (erase-buffer)
      (insert "> line 1\n>\n> line 2\n> line 3\n")
      (push-mark 3 t t)
      (goto-char (point-max))
      (djot-insert-structure-template "comment")
      (should (equal (buffer-string)
                     "> {% line 1 %}\n>\n> {% line 2\n>   line 3 %}\n"))
      (should (equal (djot-render-html (buffer-string))
                     "<blockquote>\n</blockquote>\n"))))
  (dolist (prefix '("> " ">"))
    (with-temp-buffer
      (insert prefix)
      (djot-mode)
      (djot-insert-structure-template "table")
      (should (equal (buffer-string)
                     (concat "> | Column 1 | Column 2 |\n"
                             "> |----------|----------|\n"
                             "> |          |          |")))
      (should (string-prefix-p "<blockquote>\n<table>"
                               (djot-render-html (buffer-string))))))
  (with-temp-buffer
    (insert "foo\r\n")
    (djot-mode)
    (goto-char 4)
    (djot-insert-structure-template "table")
    (should (equal (buffer-string)
                   (concat "foo\r\n\r\n"
                           "| Column 1 | Column 2 |\r\n"
                           "|----------|----------|\r\n"
                           "|          |          |\r\n")))
    (should (string-search "<table>" (djot-render-html (buffer-string))))
    (let ((sample "k-9"))
      (should (string-match "\\([a-z]+\\)-\\([0-9]+\\)" sample))
      (let ((saved (match-data)))
        (let ((err (should-error (djot-insert-structure-template ?z)
                                 :type 'user-error)))
          (should (string-search "z" (error-message-string err)))
          (should-not (string-search "nil" (error-message-string err))))
        (should (equal (match-data) saved))))))

(ert-deftest djot-mode-test-ra5-audit-fixes ()
  "Verify all confirmed RA.5 audit fixes with HTML oracle checks."
  ;; 1. Inline toggles: fence opener hazard, math/raw adjacency, attributes,
  ;;    delimiters, blocked contexts, col-0/narrowed quotes, and mark safety.
  (with-temp-buffer
    (djot-mode)
    (let ((transient-mark-mode t))
      (dolist (pair '(("a\n``\nb" 1 5) ("  a\n``\nb" 3 7)
                      ("> a\n> ``\n> b" 3 9)))
        (erase-buffer)
        (insert (car pair))
        (push-mark (nth 1 pair) t t)
        (goto-char (nth 2 pair))
        (should-error (djot-toggle-code) :type 'user-error))
      (dolist (pair '(("$foo" 2 5) ("$$foo" 3 6) ("\\\\$foo" 4 7)
                      ("<b>{=html}" 1 4) ("\\bf{=latex}" 1 4)))
        (erase-buffer)
        (insert (car pair))
        (push-mark (nth 1 pair) t t)
        (goto-char (nth 2 pair))
        (should-error (djot-toggle-code) :type 'user-error))
      (dolist (pair '(("foo` bar" 1 4) ("x `foo" 4 7)))
        (erase-buffer)
        (insert (car pair))
        (push-mark (nth 1 pair) t t)
        (goto-char (nth 2 pair))
        (should-error (djot-toggle-code) :type 'user-error))
      ;; Selecting unpadded inner text of a padded code span unwraps cleanly.
      (erase-buffer)
      (insert "`` `foo` ``")
      (push-mark 4 t t)
      (goto-char 9)
      (djot-toggle-code)
      (should (equal (buffer-string) "`foo`"))
      ;; Preserve trailing attrs/comments; keep non-empty span attrs safe.
      (erase-buffer)
      (insert "*foo*{.cls}")
      (goto-char 3)
      (djot-toggle-strong)
      (should (equal (buffer-string) "foo{.cls}"))
      (erase-buffer)
      (insert "*foo*{.cls}")
      (push-mark 1 t t)
      (goto-char 6)
      (djot-toggle-strong)
      (should (equal (buffer-string) "foo{.cls}"))
      (erase-buffer)
      (insert "`foo`{%note%}")
      (goto-char 3)
      (djot-toggle-code)
      (should (equal (buffer-string) "foo{%note%}"))
      (erase-buffer)
      (insert "[foo]{.cls}")
      (goto-char 3)
      (should-error (djot-toggle-span) :type 'user-error)
      (erase-buffer)
      (insert "[foo]{}")
      (goto-char 3)
      (djot-toggle-span)
      (should (equal (buffer-string) "foo"))
      ;; Delimiter hazards: trailing \, brace boundaries, internal closers.
      (erase-buffer)
      (insert "foo\\")
      (push-mark 1 t t)
      (goto-char 5)
      (should-error (djot-toggle-strong) :type 'user-error)
      (erase-buffer)
      (insert "foo} bar")
      (push-mark 1 t t)
      (goto-char 4)
      (djot-toggle-strong)
      (should (equal (buffer-string) "{*foo*}} bar"))
      (should (equal (djot-render-html (buffer-string))
                     "<p><strong>foo</strong>} bar</p>\n"))
      (erase-buffer)
      (insert "}foo")
      (push-mark 1 t t)
      (goto-char 5)
      (djot-toggle-strong)
      (should (equal (buffer-string) "{*}foo*}"))
      (dolist (bad '("a{" "{foo}"))
        (erase-buffer)
        (insert bad)
        (push-mark (if (string-prefix-p "{" bad) 2 1) t t)
        (goto-char (if (string-prefix-p "{" bad) 5 3))
        (should-error (djot-toggle-strong) :type 'user-error))
      (dolist (pair '((djot-toggle-mark "a=}b")
                      (djot-toggle-delete "a-}b")
                      (djot-toggle-insert "a+}b")
                      (djot-toggle-span "^foo")
                      (djot-toggle-span "a[b")
                      (djot-toggle-strong "a*b")))
        (erase-buffer)
        (insert (cadr pair))
        (push-mark 1 t t)
        (goto-char (point-max))
        (should-error (funcall (car pair)) :type 'user-error))
      (erase-buffer)
      (insert "foo{.x}")
      (push-mark 1 t t)
      (goto-char 4)
      (should-error (djot-toggle-span) :type 'user-error)
      ;; Blocked contexts and multi-block selections.
      (erase-buffer)
      (insert "`<b>`{=html}")
      (goto-char 3)
      (should-error (djot-toggle-strong) :type 'user-error)
      (erase-buffer)
      (insert "[a](https://x.org)")
      (goto-char 8)
      (should-error (djot-toggle-strong) :type 'user-error)
      (erase-buffer)
      (insert "- one\n- two")
      (push-mark 3 t t)
      (goto-char 12)
      (should-error (djot-toggle-strong) :type 'user-error)
      ;; Col-0, narrowed, and lazy blockquote blank-line guards.
      (erase-buffer)
      (insert "> a\n>\n> b")
      (push-mark 1 t t)
      (goto-char 10)
      (should-error (djot-toggle-strong) :type 'user-error)
      (save-restriction
        (narrow-to-region 3 10)
        (push-mark 3 t t)
        (goto-char 10)
        (should-error (djot-toggle-strong) :type 'user-error))
      (erase-buffer)
      (insert "- > a\n  b\n  >\n  > c")
      (push-mark 9 t t)
      (goto-char (point-max))
      (should-error (djot-toggle-strong) :type 'user-error)
      ;; Empty active mark + double code toggle at bolp.
      (erase-buffer)
      (insert "*foo*")
      (push-mark 3 t t)
      (goto-char 3)
      (djot-toggle-strong)
      (should-not mark-active)
      (erase-buffer)
      (insert "hello")
      (goto-char 1)
      (djot-toggle-code)
      (should-error (djot-toggle-code) :type 'user-error)
      (should (equal (buffer-string) "``hello"))
      ;; Keep active mark on text-read-only failure.
      (erase-buffer)
      (insert "hello")
      (put-text-property 1 6 'read-only t)
      (push-mark 1 t t)
      (goto-char 6)
      (should-error (djot-toggle-strong) :type 'text-read-only)
      (should (use-region-p))))
  ;; 2. Links: candidates, URL encoding, clipboard properties/paste, and href.
  (with-temp-buffer
    (insert "# Section [1]\n\n# a\\]b\n\n[ ]: /u\n")
    (djot-mode)
    (let ((cands (djot--link-url-candidates)))
      (should-not (member "[]" cands))
      (should-not (member "[Section [1]]" cands))
      (should (member "[a\\]b]" cands))
      (should (member "#Section-1" cands))))
  (dolist (spec `((,(concat "https://en.wikipedia.org/wiki/"
                            "C_(programming_language)")
                   ,(concat "<a href=\"https://en.wikipedia.org/wiki/"
                            "C_(programming_language)\">"))
                  ("https://example.com/a)b"
                   "<a href=\"https://example.com/a)b\">")
                  ("http://[::1]/"
                   "<a href=\"http://[::1]/\">")
                  ("#a(b" "<a href=\"#a%28b\">")
                  ("#a[b]" "<a href=\"#a%5Bb%5D\">")
                  ("#a\\" "<a href=\"#a%5C\">")))
    (should (string-search
             (cadr spec)
             (djot-render-html (djot--format-link "x" (car spec))))))
  (should-error (djot--format-link "a\\" "https://x.org") :type 'user-error)
  (let ((kill-ring (list (propertize "  https://prop.org  " 'read-only t)))
        (kill-ring-yank-pointer nil))
    (let ((got (djot--clipboard-url)))
      (should (equal got "https://prop.org"))
      (should-not (get-text-property 0 'read-only got))))
  (let ((kill-ring nil)
        (kill-ring-yank-pointer nil)
        (interprogram-paste-function (lambda () "https://sys.org")))
    (should (equal (djot--clipboard-url) "https://sys.org")))
  (let ((kill-ring '("https://bad.org/a\u00a0b"))
        (kill-ring-yank-pointer nil))
    (should-not (djot--clipboard-url)))
  (with-temp-buffer
    (insert "[a](https://old.org){.cls href=\"https://override.org\" #id}")
    (djot-mode)
    (goto-char 2)
    (djot-insert-link "https://new.org")
    (should (equal (buffer-string)
                   "[a](https://new.org){.cls #id}"))
    (should (equal (djot-render-html (buffer-string))
                   (concat "<p><a href=\"https://new.org\""
                           " class=\"cls\" id=\"id\">a</a></p>\n"))))
  (with-temp-buffer
    (djot-mode)
    (let ((transient-mark-mode t))
      (insert "> a\n>\n> b")
      (push-mark 1 t t)
      (goto-char 10)
      (should-error (djot-insert-link "https://x.org") :type 'user-error)
      (erase-buffer)
      (should-error (djot-insert-link "https://x.org" "p\n\nq")
                    :type 'user-error)))
  ;; 3. Footnotes: label trim/guards, unclosed EOF fence, shadowed gaps/refs.
  (with-temp-buffer
    (insert "> [^> a]\n\n[^> a]: note\n")
    (djot-mode)
    (goto-char 5)
    (should (equal (djot--footnote-context-at-point) '(ref . "> a"))))
  (with-temp-buffer
    (insert "Para.\n\n```\ncode\n")
    (djot-mode)
    (goto-char 5)
    (should-error (djot-insert-footnote) :type 'user-error))
  (with-temp-buffer
    (insert "x[^1]\n\n[sic]\n\n| a |\n| - |\n| 1 |\n")
    (djot-mode)
    (dolist (bad '("a`b" "a$`b" "a{%b" "a\r\n"))
      (should-error (djot-insert-footnote bad) :type 'user-error))
    (goto-char 13)
    (should-error (djot-insert-footnote) :type 'user-error)
    (goto-char 30)
    (should-error (djot-insert-footnote "x|y") :type 'user-error)
    (goto-char 2)
    (djot-insert-footnote "a\\ ")
    (should (string-search "[^a\\ ]: " (buffer-string))))
  (with-temp-buffer
    (insert "line one\n  line two\n")
    (djot-mode)
    (save-restriction
      (narrow-to-region 1 9)
      (goto-char 9)
      (djot-insert-footnote))
    (should (equal (buffer-string) "line one[^1]\n\n[^1]: \n\n  line two\n")))
  (let ((shadow-doc (concat "[^2][^3][^4][^5][^6][^7][^8][^9][^10][^1]"
                            " [r][]\n\n"
                            "[^1]:  [r]: /a\n        /b\n\n"
                            "[^1]: final [^4]\n\n"
                            "[^2]: [^3]: n\n\n"
                            "[^2]: override\n"))
        (unused-doc "[^1]: a [^2]\n\n[^2]: b\n"))
    (with-temp-buffer
      (insert shadow-doc)
      (djot-mode)
      (let ((before (djot-render-html (buffer-string))))
        (djot-renumber-footnotes)
        (should (equal (djot-render-html (buffer-string)) before))
        (should (string-search "[^10]: [r]: /a" (buffer-string)))
        (should-not (string-search "[^4]: final" (buffer-string)))))
    (with-temp-buffer
      (insert unused-doc)
      (djot-mode)
      (djot-renumber-footnotes)
      (should (equal (buffer-string) unused-doc))))
  ;; 4. Templates: H1 full-line close, H2 mid-CRLF, M1-M4 containers/blanks,
  ;;    H8-H11 & M19 comment blocks, narrowing, and L6-L8.
  (with-temp-buffer
    (djot-mode)
    (let ((transient-mark-mode t))
      (insert "a\nb\n")
      (push-mark 1 t t)
      (goto-char 3)
      (djot-insert-code-block "elisp")
      (should (equal (buffer-string) "```elisp\na\n```\nb\n"))
      (should (equal (djot-render-html (buffer-string))
                     (concat "<pre><code class=\"language-elisp\">"
                             "a\n</code></pre>\n<p>b</p>\n")))
      (erase-buffer)
      (insert "line 1\r\nline 2\r\n")
      (push-mark 1 t t)
      (goto-char 16)
      (djot-insert-code-block "elisp")
      (should-not (string-search "\r\r" (buffer-string)))
      (should (string-search
               "<pre><code class=\"language-elisp\">line 1\nline 2"
               (djot-render-html (buffer-string))))
      (erase-buffer)
      (insert "> \r\n")
      (goto-char 4)
      (djot-insert-structure-template "table")
      (should-not (string-search "\r\r" (buffer-string)))
      (should (string-prefix-p "<blockquote>\n<table>"
                               (djot-render-html (buffer-string))))
      (erase-buffer)
      (insert "> line 1\n> line 2\n")
      (push-mark 3 t t)
      (goto-char (point-max))
      (djot-insert-code-block "elisp")
      (should (equal (djot-render-html (buffer-string))
                     (concat "<blockquote>\n"
                             "<pre><code class=\"language-elisp\">"
                             "line 1\nline 2\n</code></pre>\n"
                             "</blockquote>\n")))
      (erase-buffer)
      (insert "> foo bar\n> baz\n")
      (goto-char 7)
      (djot-insert-code-block "elisp")
      (insert "x")
      (should (equal (djot-render-html (buffer-string))
                     (concat "<blockquote>\n<p>foo</p>\n"
                             "<pre><code class=\"language-elisp\">"
                             "x\n</code></pre>\n<p>bar\nbaz</p>\n"
                             "</blockquote>\n")))
      (erase-buffer)
      (insert "> > a\n> > b\n")
      (push-mark 3 t t)
      (goto-char 13)
      (djot-insert-structure-template "comment")
      (should (equal (djot-render-html (buffer-string))
                     "<blockquote>\n</blockquote>\n"))
      (erase-buffer)
      (insert "> line 1\nline 2\n")
      (push-mark 3 t t)
      (goto-char 17)
      (djot-insert-structure-template "comment")
      (should (equal (djot-render-html (buffer-string))
                     "<blockquote>\n</blockquote>\n"))
      (erase-buffer)
      (insert "- > a\n  > b\n")
      (push-mark 5 t t)
      (goto-char 12)
      (djot-insert-structure-template "comment")
      (should (equal (djot-render-html (buffer-string))
                     "<ul>\n<li>\n<blockquote>\n</blockquote>\n</li>\n</ul>\n"))
      (erase-buffer)
      (insert "::: note\na\n:::\nb\n:::\n")
      (push-mark 10 t t)
      (goto-char 17)
      (should-error (djot-insert-structure-template "comment")
                    :type 'user-error)
      (erase-buffer)
      (insert "# a\nb\n")
      (push-mark 3 t t)
      (goto-char 7)
      (djot-insert-structure-template "comment")
      (should-not (string-search "{%" (djot-render-html (buffer-string))))
      (erase-buffer)
      (insert "> line 1\n> line 2\n")
      (save-restriction
        (narrow-to-region 3 19)
        (push-mark 3 t t)
        (goto-char 19)
        (djot-insert-structure-template "comment"))
      (should (equal (djot-render-html (buffer-string))
                     "<blockquote>\n</blockquote>\n"))
      (erase-buffer)
      (insert "prefix middle suffix\n")
      (save-restriction
        (narrow-to-region 8 14)
        (push-mark 8 t t)
        (goto-char 14)
        (should-error (djot-insert-code-block "elisp") :type 'user-error)))))


(ert-deftest djot-mode-test-ra6-fill-and-crlf ()
  "RA.6: CRLF paragraphs fill cleanly across single-line, multi-line and LF."
  ;; Single-line, EOF, and multi-line CRLF paragraphs preserve `\r\n'.
  (dolist (case
           (list
            (cons (concat "Alpha beta gamma delta epsilon zeta eta"
                          " theta iota\r\nkappa lambda mu nu xi omicron"
                          " pi rho sigma\r\n")
                  5)
            (cons "Alpha beta gamma delta epsilon zeta eta theta iota.\r\n" 5)
            (cons "> Alpha beta gamma delta epsilon zeta eta theta.\r\n" 25)
            (cons "Prev.\r\n\r\nAlpha beta gamma delta epsilon zeta eta." 25)))
    (with-temp-buffer
      (djot-mode)
      (setq-local fill-column 28)
      (insert (car case))
      (let ((orig (buffer-string)))
        (goto-char (cdr case))
        (fill-paragraph)
        (let ((s (buffer-string)))
          (should-not (string-match-p "\r[^\n]" s))
          (should-not (string-match-p "[^\r]\n" s))
          (should (equal (djot-mt--norm-fill-events s)
                         (djot-mt--norm-fill-events orig)))))))
  ;; Exact-width multi-line and C-e in CRLF containers, plus trailing trim.
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 20)
    (let ((exact "aaaaa bbbbb ccccc dd\r\neeeee fffff ggggg hh\r\n"))
      (insert exact)
      (goto-char 5)
      (fill-paragraph)
      (should (equal (buffer-string) exact))))
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 25)
    (insert "Alpha beta\r\ngamma delta   \r\n")
    (goto-char 5)
    (fill-paragraph)
    (should (equal (buffer-string) "Alpha beta gamma delta\r\n")))
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 22)
    (insert "> Alpha beta gamma delta epsilon.\r\n")
    (goto-char 1)
    (end-of-line)
    (fill-paragraph)
    (should-not (string-match-p "[^\r]\n" (buffer-string)))
    (should (string-search "\r\n> " (buffer-string))))
  ;; LF buffer: filled result has no \r at all.
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 30)
    (insert "Alpha beta gamma delta epsilon zeta eta.\n")
    (goto-char 5)
    (fill-paragraph)
    (should-not (string-match-p "\r" (buffer-string)))))

(ert-deftest djot-mode-test-ra6-roman-ordered-renumber ()
  "RA.6: Roman numeral ordered lists renumber in roman, not alpha."
  ;; lower-roman: C-c C-c on scrambled list renumbers i./ii./iii.
  (with-temp-buffer
    (djot-mode)
    (insert "i. one\niii. two\nii. three\n")
    (goto-char 1)
    (search-forward "iii. two")
    (djot-ctrl-c-ctrl-c)
    (should (string-search "i. one\nii. two\niii. three\n"
                           (buffer-string))))
  ;; upper-roman: renumber preserves roman style.
  (with-temp-buffer
    (djot-mode)
    (insert "I. one\nIII. two\n")
    (goto-char 1)
    (search-forward "III. two")
    (djot-ctrl-c-ctrl-c)
    (should (string-search "I. one\nII. two\n" (buffer-string))))
  ;; paren-roman: renumber keeps paren form.
  (with-temp-buffer
    (djot-mode)
    (insert "(i) one\n(iii) two\n")
    (goto-char 1)
    (search-forward "(iii) two")
    (djot-ctrl-c-ctrl-c)
    (should (string-search "(i) one\n(ii) two\n" (buffer-string))))
  ;; Insert after roman item advances in roman.
  (with-temp-buffer
    (djot-mode)
    (insert "i. one\nii. two\n")
    (goto-char 1)
    (search-forward "ii. two")
    (djot-insert-item)
    (should (string-search "i. one\nii. two\niii. " (buffer-string))))
  ;; Move roman items preserves sequential renumber.
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    (insert "i. one\nii. two\niii. three\n")
    (undo-boundary)
    (goto-char 1)
    (search-forward "ii. two")
    (djot-move-item-down)
    (undo-boundary)
    (should (string-search "i. one\nii. three\niii. two\n"
                           (buffer-string)))
    (undo 1)
    (should (string-search "i. one\nii. two\niii. three\n"
                           (buffer-string))))
  ;; roman) form starting scrambled.
  (with-temp-buffer
    (djot-mode)
    (insert "i) one\niii) two\n")
    (goto-char 1)
    (search-forward "iii) two")
    (djot-ctrl-c-ctrl-c)
    (should (string-search "i) one\nii) two\n" (buffer-string))))
  ;; Roman upper bound (> 3999) refuses cleanly and O(N) formatting holds.
  (should (equal (djot--int-to-roman 3999 t) "MMMCMXCIX"))
  (should-error (djot--int-to-roman 0 nil) :type 'user-error)
  (with-temp-buffer
    (djot-mode)
    (insert "i. one\nii. two\n")
    (goto-char 1)
    (should-error (djot-renumber-list 0) :type 'user-error)
    (should-error (djot-renumber-list 3999) :type 'user-error)))

(ert-deftest djot-mode-test-ra6-alpha-boundary ()
  "RA.6: Alpha lists at z/Z boundary: insert repeats, overflow errors."
  ;; Insert after z/Z keeps z/Z instead of wrapping.
  (dolist (case '(("y. one\nz. two\n" "z. two" "z. two\nz. " "{.")
                  ("Y. one\nZ. two\n" "Z. two" "Z. two\nZ. " "[.")))
    (with-temp-buffer
      (djot-mode)
      (insert (nth 0 case))
      (goto-char 1)
      (search-forward (nth 1 case))
      (djot-insert-item)
      (should (string-search (nth 2 case) (buffer-string)))
      (should-not (string-search (nth 3 case) (buffer-string)))))
  ;; Exceeding z/Z during renumbering signals user-error.
  (dolist (doc '("z. one\nz. two\n" "Z. one\nZ. two\n"))
    (with-temp-buffer
      (djot-mode)
      (insert doc)
      (goto-char 1)
      (should-error (djot-renumber-list) :type 'user-error)
      (should (equal (buffer-string) doc))))
  ;; Move at y/z stays within Z and renumbers safely.
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    (insert "y. one\nz. two\n")
    (undo-boundary)
    (goto-char 1)
    (search-forward "y. one")
    (djot-move-item-down)
    (undo-boundary)
    (should (string-search "y. two\nz. one\n" (buffer-string)))
    (undo 1)
    (should (string-search "y. one\nz. two\n" (buffer-string)))))

(ert-deftest djot-mode-test-ra6-footnote-sibling-scan ()
  "RA.6: `djot--list-siblings' handles footnotes in O(N) and keeps match-data."
  ;; Two items in a footnote body are found as siblings without match-data loss.
  (with-temp-buffer
    (djot-mode)
    (insert "See[^1].\n\n[^1]: 1. item\n    2. item2\n\nBody.\n")
    (goto-char 1)
    (search-forward "2. item2")
    (should (string-match "\\(keep\\)-\\(me\\)" "keep-me"))
    (let ((saved (match-data))
          (info (djot--ordered-list-info)))
      (should (equal (match-data) saved))
      (should info)
      (should (= (length (car info)) 2))
      (should (equal (cadr info) 'num))))
  ;; Non-item lines with many spaces do not amplify `djot-source-path-at-point'.
  (let ((calls 0)
        (orig (symbol-function 'djot-source-path-at-point)))
    (cl-letf (((symbol-function 'djot-source-path-at-point)
               (lambda ()
                 (setq calls (1+ calls))
                 (funcall orig))))
      (with-temp-buffer
        (insert "{.c" (apply #'concat (make-list 80 " .x")) "}\n"
                "1. first\n3. second\n")
        (djot-mode)
        (djot-incremental-mode -1)
        (goto-char (point-min))
        (search-forward "3. second")
        (setq calls 0)
        (djot-renumber-list)
        (should (<= calls 10))
        (should (string-search "1. first\n2. second\n" (buffer-string))))))
  ;; Direct `djot-renumber-list' inside footnote body normalises markers.
  (with-temp-buffer
    (djot-mode)
    (insert "See[^1].\n\n[^1]: 1. item\n    5. item2\n\nBody.\n")
    (goto-char 1)
    (search-forward "5. item2")
    (let ((before-html (djot-render-html (buffer-string))))
      (djot-renumber-list)
      (should (string-search "    2. item2" (buffer-string)))
      (should (equal (djot-render-html (buffer-string)) before-html)))))

(ert-deftest djot-mode-test-ra6-ctrl-c-footnote-def-precedence ()
  "RA.6: C-c C-c preserves innermost-first precedence inside footnotes."
  ;; On [^1]: label, C-c C-c jumps to [^1]; inside ordered items, it renumbers.
  (with-temp-buffer
    (djot-mode)
    (insert "See[^1].\n\n[^1]: 1. item\n    3. item2\n\nBody.\n")
    (goto-char 1)
    (search-forward "[^1]:")
    (goto-char (match-beginning 0))
    (djot-ctrl-c-ctrl-c)
    (should (looking-at-p "\\[\\^1\\]\\."))
    (search-forward "3. item2")
    (djot-ctrl-c-ctrl-c)
    (should (string-search "1. item\n    2. item2\n" (buffer-string))))
  ;; Separate-line ordered list inside footnote renumbers with C-u prefix too.
  (with-temp-buffer
    (djot-mode)
    (insert "See[^1].\n\n[^1]:\n\n  1. item\n  3. item2\n")
    (goto-char 1)
    (search-forward "3. item2")
    (djot-ctrl-c-ctrl-c 5)
    (should (string-search "  5. item\n  6. item2\n" (buffer-string)))
    (djot-footnote-action)
    (should (looking-at-p "\\[\\^1\\]\\."))))

(ert-deftest djot-mode-test-ra6-same-line-item-guards ()
  "RA.6: Commands guard same-line footnote items while keeping separate nested."
  ;; djot-insert-item on the footnote-def label line errors; M-<left>/<right>
  ;; filter passes through to word motion instead of failing on edit commands.
  (with-temp-buffer
    (djot-mode)
    (insert "[^1]: 1. item\n    2. item2\n\nBody.\n")
    (goto-char 7)
    (should-error (djot-insert-item) :type 'user-error)
    (should-not (djot--meta-lr-key-filter #'djot-indent-item)))
  ;; Separate-line nested list inside footnote remains continuable.
  (with-temp-buffer
    (djot-mode)
    (insert "See[^1].\n\n[^1]:\n\n  1. - a\n")
    (goto-char (point-min))
    (search-forward "- a")
    (djot-meta-return)
    (insert "b")
    (should (equal (buffer-string)
                   "See[^1].\n\n[^1]:\n\n  1. - a\n     - b\n")))
  ;; djot-meta-return falls back to clean newline (including CRLF & folds).
  (with-temp-buffer
    (djot-mode)
    (buffer-enable-undo)
    (insert "[^1]: 1. item\n    2. item2\n\nBody.\n")
    (undo-boundary)
    (goto-char 7)
    (djot-meta-return)
    (undo-boundary)
    (should (equal (buffer-string)
                   "[^1]: 1. item\n\n    2. item2\n\nBody.\n"))
    (undo 1)
    (should (equal (buffer-string)
                   "[^1]: 1. item\n    2. item2\n\nBody.\n")))
  (with-temp-buffer
    (djot-mode)
    (insert "[^1]: 1. item\r\n    2. item2\r\n")
    (goto-char 7)
    (djot-meta-return)
    (should (equal (buffer-string)
                   "[^1]: 1. item\r\n\r\n    2. item2\r\n")))
  ;; djot-indent-item on a same-line item errors.
  (with-temp-buffer
    (djot-mode)
    (insert "[^1]: - item\n    - two\n")
    (goto-char 7)
    (should-error (djot-indent-item) :type 'user-error)))

(ert-deftest djot-mode-test-ra6-audit-fixes ()
  "Verify all RA.6 audit fixes across filling, lists, motion and indentation."
  ;; 1. Ambiguous single-letter Roman/alpha lists (`i./j.', `x./y.', `h./i.').
  (dolist (spec '(("i. one\nj. two\n" "i. one" down "i. two\nj. one\n")
                  ("x. one\ny. two\n" "x. one" down "x. two\ny. one\n")
                  ("I. one\nJ. two\n" "I. one" down "I. two\nJ. one\n")
                  ("h. one\ni. two\n" "i. two" up "h. two\ni. one\n")))
    (with-temp-buffer
      (djot-mode)
      (insert (nth 0 spec))
      (goto-char (point-min))
      (search-forward (nth 1 spec))
      (if (eq (nth 2 spec) 'down)
          (djot-move-item-down)
        (djot-move-item-up))
      (should (equal (buffer-string) (nth 3 spec)))
      (should (equal (djot-render-html (buffer-string))
                     (djot-render-html (nth 3 spec))))))
  (with-temp-buffer
    (djot-mode)
    (insert "i. one\nj. two\n")
    (goto-char 1)
    (let ((before (djot-render-html (buffer-string))))
      (djot-renumber-list)
      (should (equal (buffer-string) "i. one\nj. two\n"))
      (should (equal (djot-render-html (buffer-string)) before)))
    (search-forward "i. one")
    (djot-insert-item)
    (insert "mid")
    (should (equal (buffer-string) "i. one\nj. mid\nj. two\n")))
  ;; 2. Paragraph filling semantics & regexes: lazy `>', `[^a>b]:', justify,
  ;; `\ ', `:::', URLs, inline code/math/attrs, bare CR, `(1)' & `C-a M-q'.
  (dolist (case
           (list
            (cons 20 "> First line alpha beta\n>notquote gamma delta.\n")
            (cons 25
                  "See[^a>b].\n\n> [^a>b]: Alpha beta gamma delta epsilon.\n")
            (cons 18 "Alpha beta gamma\\ delta epsilon zeta.\n")
            (cons 18 "Alpha beta gamma\\\\\\ \nSecond line.\n")
            (cons 18 "::: tip\nAlpha beta gamma :::\n:::\n")
            (cons 24 "Alpha beta `foo    bar` gamma delta.\n")
            (cons 18 "Alpha beta `` `a` `` gamma delta.\n")
            (cons 24 "Alpha beta $`a   b` gamma delta.\n")
            (cons 28 "Alpha beta [click](http://e.com/foo bar) gamma.\n")
            (cons 80 "Alpha beta [click](http://e.com/\npath/to/page) gamma.\n")
            (cons 24 "Alpha word{title=\"a   b\"} beta gamma.\n")
            (cons 40 "Alpha\\\r x\nBeta gamma delta.\n")))
    (with-temp-buffer
      (djot-mode)
      (setq-local fill-column (car case))
      (insert (cdr case))
      (let ((orig-events (djot-mt--norm-fill-events (buffer-string))))
        (goto-char (+ (point-min) (/ (- (point-max) (point-min)) 2)))
        (fill-paragraph)
        (should (equal (djot-mt--norm-fill-events (buffer-string))
                       orig-events)))))
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 40)
    (insert "Alpha\\\r \nBeta gamma delta.\n")
    (goto-char 1)
    (fill-paragraph)
    (should-not (string-search "<br>" (djot-render-html (buffer-string))))
    (should (string-search "Alpha\\\r" (buffer-string))))
  ;; Center/right/default justification preserves list/footnote markers, no TAB.
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 25)
    (dlet ((default-justification 'center))
      (insert "- Alpha beta gamma delta epsilon.\n")
      (goto-char 5)
      (fill-paragraph)
      (should (string-prefix-p "- " (buffer-string)))
      (should-not (string-match-p "\t" (buffer-string)))))
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 25)
    (insert "See[^1].\n\n[^1]: Alpha beta gamma delta epsilon.\n")
    (goto-char 20)
    (fill-paragraph 'right)
    (should (string-search "\n[^1]: " (buffer-string)))
    (should-not (string-match-p "\t" (buffer-string))))
  ;; `(1) ', `{*strong*}', `___', `C-a M-q' on prefix, and `word{.cls}'.
  (with-temp-buffer
    (djot-mode)
    (insert "(1) item\n{*strong*}\n___\n")
    (goto-char 1)
    (should (looking-at-p djot--paragraph-start-re))
    (forward-line 1)
    (should-not (looking-at-p djot--paragraph-separate-re))
    (forward-line 1)
    (should-not (looking-at-p djot--paragraph-separate-re)))
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 22)
    (insert "- Alpha beta gamma delta epsilon.\n")
    (goto-char 1)
    (fill-paragraph)
    (should (string-search "\n  " (buffer-string))))
  (with-temp-buffer
    (djot-mode)
    (setq-local fill-column 22)
    (insert "Alpha beta word{.cls} gamma delta epsilon zeta.\n")
    (goto-char 18)
    (fill-paragraph)
    (should (> (count-lines (point-min) (point-max)) 2)))
  ;; 3. List dedent/indent: tight sibling guard, TABs, footnote boundary,
  ;; tight sublist preservation, CRLF blank lines, col 0 probe, and EOL empty.
  (dolist (spec
           (list
            (list "- a\n\n  - b\n  - c\n" "  - b" #'djot-dedent-item
                  "- a\n\n- b\n\n  - c\n" nil)
            (list "- outer\n\n\t- inner\n\t  p2\n" "\t- inner"
                  #'djot-dedent-item "- outer\n\n- inner\n  p2\n" nil)
            (list "  - a\n\n    ```\n    all:\n    \techo hi\n    ```\n"
                  "- a" #'djot-dedent-item
                  "- a\n\n  ```\n  all:\n  \techo hi\n  ```\n" t)))
    (with-temp-buffer
      (djot-mode)
      (insert (nth 0 spec))
      (let ((orig-html (djot-render-html (buffer-string))))
        (goto-char 1)
        (search-forward (nth 1 spec))
        (funcall (nth 2 spec))
        (should (equal (buffer-string) (nth 3 spec)))
        (when (nth 4 spec)
          (should (equal (djot-render-html (buffer-string)) orig-html))))))
  (with-temp-buffer
    (djot-mode)
    (insert "See[^1].\n\n[^1]:\n\n  - a\n  - b\n")
    (goto-char 1)
    (search-forward "  - a")
    (djot-dedent-item)
    (should (string-search "[^1]:\n\n - a\n\n  - b\n" (buffer-string)))
    (should-error (djot-dedent-item) :type 'user-error))
  (with-temp-buffer
    (djot-mode)
    (insert "- a\n\n  - b\n- c\n")
    (goto-char 1)
    (search-forward "- c")
    (djot-indent-item)
    (should (equal (buffer-string) "- a\n\n  - b\n  - c\n")))
  (with-temp-buffer
    (djot-mode)
    (insert "> - a\r\n> - b\r\n>\r\n>   p2\r\n")
    (goto-char 1)
    (search-forward "> - b")
    (djot-indent-item)
    (should (equal (buffer-string)
                   "> - a\r\n>\r\n>   - b\r\n>\r\n>     p2\r\n")))
  (with-temp-buffer
    (djot-mode)
    (insert "- [ ] parent\n\n  - [ ] child\n")
    (goto-char 1)
    (forward-line 2)
    (djot-toggle-checkbox)
    (should (equal (buffer-string) "- [ ] parent\n\n  - [x] child\n"))
    (goto-char (point-max))
    (insert "- ")
    (djot-insert-item)
    (should (string-suffix-p "- \n- " (buffer-string))))
  ;; 4. Renumber width-change sync, CRLF EOF move, differing indent/unclosed
  ;; guards, narrowed code/item boundaries, `- > : term', folded insert & box.
  (dolist (spec
           (list
            (list "1. x\n10. - a\n    - b\n" "10." #'djot-renumber-list
                  "1. x\n2. - a\n   - b\n")
            (list "9. a\n10. ```\n    code\n    ```\n" "10."
                  #'djot-move-item-up
                  "9. ```\n   code\n   ```\n10. a\n")))
    (with-temp-buffer
      (djot-mode)
      (insert (nth 0 spec))
      (goto-char 1)
      (search-forward (nth 1 spec))
      (funcall (nth 2 spec))
      (should (equal (buffer-string) (nth 3 spec)))))
  (with-temp-buffer
    (djot-mode)
    (insert "- a\r\n- b")
    (goto-char 3)
    (djot-move-item-down)
    (should (equal (buffer-string) "- b\r\n- a")))
  (with-temp-buffer
    (djot-mode)
    (insert "  - a\n- b\n")
    (goto-char 3)
    (should-error (djot-move-item-down) :type 'user-error))
  (with-temp-buffer
    (djot-mode)
    (insert "- a\n- b\n\n  ```\n  code\n")
    (goto-char 7)
    (should-error (djot-move-item-up) :type 'user-error))
  (with-temp-buffer
    (djot-mode)
    (insert "```\n- [ ] a\n```\n")
    (narrow-to-region 5 12)
    (goto-char 6)
    (should-error (djot-ctrl-c-ctrl-c) :type 'user-error))
  (with-temp-buffer
    (djot-mode)
    (insert ": term\n\n  body1\n  body2\n")
    (narrow-to-region 1 16)
    (goto-char 5)
    (should-error (djot-insert-item) :type 'user-error))
  (with-temp-buffer
    (djot-mode)
    (insert "- > : term\n  >\n  >   body\n")
    (goto-char 7)
    (djot-insert-item)
    (insert "term2")
    (should (equal (buffer-string)
                   "- > : term\n  >\n  >   body\n  >\n  > : term2\n")))
  (with-temp-buffer
    (djot-mode)
    (insert "- parent\n\n  - child1\n")
    (goto-char 5)
    (djot-cycle)
    (djot-insert-item)
    (insert "sibling")
    (should (equal (buffer-string) "- parent\n\n  - child1\n- sibling\n")))
  ;; 5. Smart indentation: quote-in-list, footnote-in-quote/list, attrs,
  ;; `[^a>b]:', mid-line narrowing, CRLF blank/empty, same-line openers & `>>'.
  (with-temp-buffer
    (djot-mode)
    (electric-indent-local-mode 1)
    (insert "- item\n\n  > quote")
    (newline nil t)
    (should (equal (buffer-string) "- item\n\n  > quote\n  > ")))
  (dolist (spec
           (list
            (list "ref[^1]\n\n> [^1]: p1\n>\n>   p2\n" ">   p2"
                  "ref[^1]\n\n> [^1]: p1\n>\n>   p2\n")
            (list "ref[^1]\n\n[^1]: > p1\n      >\n      > p2\n" "> p2"
                  "ref[^1]\n\n[^1]: > p1\n      >\n      > p2\n")
            (list "> {.a\n>  .b}\n> para\n" ">  .b}"
                  "> {.a\n>  .b}\n> para\n")
            (list "ref[^a>b]\n\n> [^a>b]: - p1\n>           cont\n" "cont"
                  "ref[^a>b]\n\n> [^a>b]: - p1\n>           cont\n")
            (list "> quote\n>>\n" ">>" "> quote\n> >>\n")))
    (with-temp-buffer
      (djot-mode)
      (insert (nth 0 spec))
      (goto-char 1)
      (search-forward (nth 1 spec))
      (funcall indent-line-function)
      (should (equal (buffer-string) (nth 2 spec)))))
  (with-temp-buffer
    (djot-mode)
    (insert "> quote\n")
    (narrow-to-region 3 9)
    (goto-char 3)
    (should (eq (funcall indent-line-function) 'noindent))
    (widen)
    (should (equal (buffer-string) "> quote\n")))
  (with-temp-buffer
    (djot-mode)
    (insert "- ```el\n")
    (goto-char (point-max))
    (should (eq (funcall indent-line-function) 'noindent)))
  (with-temp-buffer
    (djot-mode)
    (insert "- > quote\n")
    (goto-char (point-max))
    (funcall indent-line-function)
    (should (equal (buffer-string) "- > quote\n  > ")))
  (with-temp-buffer
    (djot-mode)
    (insert "-\r\n")
    (goto-char (point-max))
    (funcall indent-line-function)
    (should (equal (buffer-string) "-\r\n  "))))

(ert-deftest djot-mode-test-ra7-table-and-src-edit-audit-fixes ()
  "Verify all RA.7 audit fixes across pipe tables and code block editing."
  ;; 1. Odd trailing backslashes before TAB keep <th>a\</th> semantics.
  (dolist (sep '("|---|---|\n" "|:---|---|\n" "|---:|---|\n" "|:---:|---|\n"))
    (with-temp-buffer
      (djot-mode)
      (insert "| a\\\t| b |\n" sep "| 1 | 2 |\n")
      (let ((html (djot-render-html (buffer-string))))
        (goto-char 3)
        (djot-table-align)
        (should (equal (djot-render-html (buffer-string)) html)))))
  ;; 2. delete-row & move-row protect mid-table/pre-header headers and
  ;; avoid landing on separator rows.
  (with-temp-buffer
    (djot-mode)
    (insert "| h1 |\n|----|\n| b1 |\n| h2 |\n|----|\n| b2 |\n")
    (goto-char 1)
    (search-forward "h2")
    (should-error (djot-table-delete-row) :type 'user-error)
    (should-error (djot-table-move-row-up) :type 'user-error)
    (goto-char 1)
    (search-forward "b1")
    (should-error (djot-table-move-row-down) :type 'user-error)
    (goto-char 1)
    (search-forward "b2")
    (djot-table-delete-row)
    (should (looking-at "h2")))
  (with-temp-buffer
    (djot-mode)
    (insert "| h1 |\n|----|\n| b1 |\n")
    (goto-char 1)
    (search-forward "b1")
    (djot-table-delete-row)
    (should (looking-at "h1")))
  (with-temp-buffer
    (djot-mode)
    (insert "| pre |\n| hdr |\n|-----|\n| b1  |\n")
    (goto-char 1)
    (search-forward "hdr")
    (should-error (djot-table-delete-row) :type 'user-error)
    (should-error (djot-table-move-row-up) :type 'user-error)
    (goto-char 1)
    (search-forward "pre")
    (should-error (djot-table-move-row-down) :type 'user-error))
  ;; 3. CRLF C-e, 1-row container-prefixed EOL, and narrowed CRLF tables.
  (with-temp-buffer
    (djot-mode)
    (insert "| a | b |\r\n|---|---|\r\n| 1 | 2 |\r\n")
    (goto-char 1)
    (end-of-line)
    (should (djot--table-row-at-point-p))
    (djot-table-next-cell)
    (should (looking-at "1")))
  (dolist (doc '("- |a|b|  \n" "[^1]: |a|b|\r\n" "[^a|b]: |c|d|  \r\n"))
    (with-temp-buffer
      (djot-mode)
      (insert doc)
      (when (string-prefix-p "[^" doc)
        (goto-char 3)
        (should-not (djot--table-row-at-point-p)))
      (goto-char 1)
      (end-of-line)
      (should (djot--table-row-at-point-p))
      (djot-table-align)
      (should (string-search " | " (buffer-string)))))
  (with-temp-buffer
    (djot-mode)
    (insert "| a | b |\r\n| 1 | 2 |\r\n")
    (narrow-to-region 1 22)
    (goto-char 3)
    (djot-table-next-cell)
    (djot-table-next-cell)
    (should (looking-at "1")))
  (with-temp-buffer
    (djot-mode)
    (insert "| a | b |\r\n")
    (narrow-to-region 1 10)
    (goto-char 3)
    (djot-table-insert-row)
    (widen)
    (should (equal (buffer-string) "| a | b |\r\n|   |   |\r\n")))
  ;; 4. read-only text properties, ragged read-only nav, align point save.
  (with-temp-buffer
    (djot-mode)
    (insert "{.cls}\n|a|bb|\n|---|---|\n|1|2|\n\n^ Cap\n")
    (goto-char 3)
    (djot-table-align)
    (should (= (point) 3))
    (goto-char 1)
    (search-forward "Cap")
    (let ((p (point)))
      (djot-table-align)
      (should (= (point) p))))
  (with-temp-buffer
    (djot-mode)
    (insert "|a|bb|\n|---|---|\n|1|2|\n")
    (put-text-property 1 3 'read-only t)
    (goto-char 2)
    (djot-table-next-cell)
    (should (looking-at "bb"))
    (djot-table-next-cell)
    (should (looking-at "1"))
    (djot-table-previous-cell)
    (should (looking-at "bb"))
    (should-error (djot-table-insert-row) :type 'text-read-only)
    (should (looking-at "bb")))
  (with-temp-buffer
    (djot-mode)
    (insert "| a | b | c |\n| 1 |\n| x | y | z |\n")
    (setq buffer-read-only t)
    (goto-char 17)
    (djot-table-next-cell)
    (should (looking-at "x"))
    (djot-table-previous-cell)
    (should (looking-at "1"))
    (djot-table-next-cell)
    (djot-table-next-cell)
    (djot-table-next-cell)
    (should (looking-at "z"))
    (should-error (djot-table-next-cell) :type 'user-error))
  ;; 5. Fold reveal on table navigation & edit; TABLE-04/mid-header alignment
  ;; & footnote short-indent continuation + match-data preservation.
  (with-temp-buffer
    (djot-mode)
    (insert "> |a|bb|\n> |---|---|\n> |1|2|\n>\n> tail\n")
    (goto-char 1)
    (djot-global-cycle)
    (goto-char 4)
    (djot-table-next-cell)
    (should-not (invisible-p (point)))
    (djot-global-cycle)
    (goto-char 4)
    (djot-table-insert-row)
    (should-not (cl-some (lambda (ov) (overlay-get ov 'djot-fold))
                         (overlays-in (point-min) (point-max)))))
  (with-temp-buffer
    (djot-mode)
    (insert "# H\n\n|a|bb|\n|---|---|\n|1|2|\n")
    (outline-minor-mode 1)
    (goto-char 1)
    (outline-hide-subtree)
    (goto-char 8)
    (djot-table-next-cell)
    (should-not (invisible-p (point))))
  (with-temp-buffer
    (djot-mode)
    (insert "| pre |\n| h1  |\n|-----|\n|----:|\n| xxxxxx |\n"
            "| h2  |\n|----:|\n| yyy |\n")
    (goto-char 3)
    (should (string-match "\\(keep\\)" "keep"))
    (let ((md (match-data)))
      (djot-table-align)
      (should (equal (match-data) md)))
    (should (string-search "| pre    |\n|     h1 |" (buffer-string)))
    (should (string-search "|     h2 |\n|-------:|" (buffer-string))))
  (with-temp-buffer
    (djot-mode)
    (insert "Ref[^note].\n\n[^note]: | a | b |\n  |---|---|\n  | 1 | 2 |\n")
    (goto-char 1)
    (search-forward "| 1")
    (djot-table-insert-row)
    (should (string-search "\n  | 1 | 2 |\n  |   |   |\n" (buffer-string))))
  ;; 6. Src-edit CR/double-CR fence collision, literal `\r', EOF `\r' opener,
  ;; `>\t' whitespace-only lines, unclosed bare `\r' body end & entry points.
  (with-temp-buffer
    (djot-mode)
    (insert "```el\na\n```\n\nAfter.\n")
    (goto-char 3)
    (djot-edit-code-block)
    (erase-buffer)
    (insert "```\r\r\nb\n")
    (djot-src-edit-exit)
    (should (string-prefix-p "````el\n" (buffer-string)))
    (should (string-search "<p>After.</p>" (djot-render-html (buffer-string)))))
  (with-temp-buffer
    (djot-mode)
    (insert "```el\r\na\r\r\nb\r\n```\r\n")
    (goto-char 3)
    (djot-edit-code-block)
    (goto-char (point-max))
    (insert "c\n")
    (djot-src-edit-exit)
    (should (equal (buffer-string) "```el\r\na\r\r\nb\r\nc\r\n```\r\n")))
  (with-temp-buffer
    (djot-mode)
    (insert "```el\r")
    (goto-char 3)
    (djot-edit-code-block)
    (insert "a")
    (djot-src-edit-exit)
    (should (equal (djot-parse (buffer-string))
                   '((start code-block nil (:lang "el\r"))
                     (str "a")
                     (end code-block)))))
  (dolist (doc '(">\t```el\n>\ta\n>\t```\n"
                 "> >\t```el\n> >\ta\n> >\t```\n"
                 ">\t- ```el\n>\t  a\n>\t  ```\n"))
    (with-temp-buffer
      (djot-mode)
      (insert doc)
      (goto-char 1)
      (search-forward "```el")
      (djot-edit-code-block)
      (erase-buffer)
      (insert "a\n   \nb\n")
      (djot-src-edit-exit)
      (should (string-search "a\n   \nb\n"
                             (djot-render-html (buffer-string))))))
  (with-temp-buffer
    (djot-mode)
    (insert "- ```el\n  a\n\r\r\nOutside\n")
    (goto-char 3)
    (djot-edit-code-block)
    (should (equal (buffer-string) "a\n"))
    (erase-buffer)
    (insert "x\n")
    (djot-src-edit-exit)
    (should (equal (buffer-string) "- ```el\n  x\n\r\r\nOutside\n")))
  (dolist (spec '(("> ```el\r\n> a\r\n> ```\r\n" end)
                  ("> ```el   \n> a\n> ```   \n" end)
                  ("- ```el\n  a\n  ```\n" 1)
                  ("x[^1]\n\n[^1]: ```el\n      a\n      ```\n" 8)))
    (with-temp-buffer
      (djot-mode)
      (insert (car spec))
      (goto-char (if (eq (cadr spec) 'end)
                     (progn (goto-char (point-max))
                            (forward-line -1)
                            (line-end-position))
                   (cadr spec)))
      (djot-edit-code-block)
      (should (equal (buffer-string) "a\n"))
      (djot-src-edit-abort)))
  ;; 7. Hook error cleanup, concurrent sessions, mode switch & clone isolation,
  ;; text-read-only rollback tick, select-mode safety, cursors, folds & undo.
  (with-temp-buffer
    (insert "```\na\n```\n")
    (djot-mode)
    (goto-char 5)
    (let ((before (buffer-list))
          (djot-src-edit-mode-hook (list (lambda () (error "boom")))))
      (should-error (djot-edit-code-block))
      (should-not djot--src-edit-sessions)
      (should-not (overlays-in (point-min) (point-max)))
      (should (equal (buffer-list) before))))
  (with-temp-buffer
    (let ((src (current-buffer)))
      (insert "> ```el\n```el\n(+ 1 2)\n```\n")
      (djot-mode)
      (goto-char 3)
      (djot-edit-code-block)
      (let ((e1 (current-buffer))
            e2)
        (unwind-protect
            (progn
              (with-current-buffer src
                (goto-char 1)
                (search-forward "1 2")
                (djot-edit-code-block)
                (setq e2 (current-buffer)))
              (unwind-protect
                  (progn
                    (with-current-buffer e1
                      (insert "(setq a 1)\n")
                      (djot-src-edit-save))
                    (with-current-buffer e2
                      (goto-char (point-min))
                      (search-forward "2")
                      (replace-match "9")
                      (djot-src-edit-exit)
                      (setq e2 nil)))
                (when (buffer-live-p e2) (kill-buffer e2)))
              (with-current-buffer src
                (should (string-search "> (setq a 1)" (buffer-string)))
                (should (string-search "(+ 1 9)" (buffer-string)))))
          (when (buffer-live-p e1) (kill-buffer e1))))))
  (with-temp-buffer
    (let ((src (current-buffer)))
      (insert "```\nhello\n```\n")
      (djot-mode)
      (goto-char 5)
      (djot-edit-code-block)
      (let ((e1 (current-buffer))
            c1 c2)
        (unwind-protect
            (progn
              (setq c1 (clone-indirect-buffer " *ra7-edit-clone*" nil))
              (setq c2 (make-indirect-buffer e1 " *ra7-edit-mk*" t))
              (with-current-buffer c1
                (should-not djot--src-edit-session)
                (should-not djot-src-edit-mode))
              (with-current-buffer c2
                (should-error (djot-src-edit-save) :type 'user-error))
              (kill-buffer c1)
              (setq c1 nil)
              (kill-buffer c2)
              (setq c2 nil)
              (with-current-buffer e1
                (emacs-lisp-mode)
                (should djot-src-edit-mode)
                (should djot--src-edit-session)
                (erase-buffer)
                (insert "world\n")
                (djot-src-edit-exit)
                (setq e1 nil))
              (with-current-buffer src
                (should (equal (buffer-string) "```\nworld\n```\n"))
                (should-not djot--src-edit-sessions)
                (should-not (overlays-in (point-min) (point-max)))))
          (dolist (b (list c1 c2 e1))
            (when (buffer-live-p b) (kill-buffer b)))))))
  (with-temp-buffer
    (let ((src (current-buffer))
          clone edit)
      (insert "```el\n(+ 1 2)\n```\n")
      (djot-mode)
      (goto-char 7)
      (djot-edit-code-block)
      (setq edit (current-buffer))
      (unwind-protect
          (with-current-buffer src
            (setq clone (clone-indirect-buffer " *ra7-src-clone*" nil))
            (with-current-buffer clone
              (should-not (overlays-in (point-min) (point-max)))))
        (when (buffer-live-p clone) (kill-buffer clone))
        (when (buffer-live-p edit) (kill-buffer edit)))))
  (with-temp-buffer
    (insert "```el\nx = 1\n```\n")
    (djot-mode)
    (put-text-property 7 12 'read-only t)
    (goto-char 7)
    (djot-edit-code-block)
    (unwind-protect
        (progn
          (erase-buffer)
          (insert "```\nx = 2\n")
          (should-error (djot-src-edit-save) :type 'text-read-only)
          (erase-buffer)
          (insert "x = 1\n")
          (djot-src-edit-exit))
      (when djot--src-edit-session
        (djot-src-edit-abort))))
  (with-temp-buffer
    (dlet ((treesit-auto-install-grammar 'ask))
      (let ((djot-code-block-mode-alist '(("fakero" . special-mode)
                                          ("fakedjot" . djot-mode))))
        (insert "```fakero\na\n```\n")
        (djot-mode)
        (goto-char 11)
        (djot-edit-code-block)
        (unwind-protect
            (progn
              (should-not buffer-read-only)
              (djot-src-edit-abort))
          (when djot--src-edit-session (djot-src-edit-abort)))
        (erase-buffer)
        (insert "```fakedjot\na\n```\n")
        (djot-mode)
        (goto-char 13)
        (djot-edit-code-block)
        (unwind-protect
            (progn
              (should-not (derived-mode-p 'djot-mode))
              (djot-src-edit-abort))
          (when djot--src-edit-session (djot-src-edit-abort))))))
  ;; Exact cursors, folded unclosed/widened blocks, match-data, undo, doc.
  (dolist (spec `((">\t```el\n>\tx = 1\n>\t```\n" "1" "2")
                  ("    ```el\n abcdef\n    ```\n" "d" "Z")
                  (,(concat "> ```el\n> s = \"中文e\u0301X\"\n> ```\n")
                   "X" "Y")))
    (with-temp-buffer
      (insert (nth 0 spec))
      (djot-mode)
      (goto-char 1)
      (search-forward (nth 1 spec))
      (backward-char)
      (djot-edit-code-block)
      (should (looking-at (regexp-quote (nth 1 spec))))
      (delete-char 1)
      (insert (nth 2 spec))
      (backward-char)
      (djot-src-edit-exit)
      (should (looking-at (regexp-quote (nth 2 spec))))))
  (with-temp-buffer
    (insert ">   ```el\r\n>   a = 1\r\n>\r\n>   b = 2\r\n>   ```\r\n")
    (djot-mode)
    (goto-char 1)
    (forward-line 2)
    (djot-edit-code-block)
    (goto-char (point-min))
    (forward-line 1)
    (djot-src-edit-exit)
    (should (= (point) (1+ (line-beginning-position))))
    (should (eq (char-after) ?\r)))
  (with-temp-buffer
    (insert "```el\na\nb\n```\n")
    (djot-mode)
    (goto-char 1)
    (forward-line 3)
    (djot-edit-code-block)
    (should (= (point) (point-min)))
    (djot-src-edit-abort))
  (with-temp-buffer
    (insert "```el\nx = 1\ny = 2")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (goto-char 1)
    (djot-edit-code-block)
    (goto-char (point-max))
    (djot-src-edit-exit)
    (should-not (overlays-in (point-min) (point-max))))
  (with-temp-buffer
    (insert "```el\nx = 1\ny = 2\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (goto-char 1)
    (djot-edit-code-block)
    (erase-buffer)
    (djot-src-edit-exit)
    (should-not (overlays-in (point-min) (point-max))))
  (with-temp-buffer
    (insert "```el\nx = 1\n```\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (goto-char 1)
    (djot-edit-code-block)
    (erase-buffer)
    (insert "```\nx = 2\n")
    (djot-src-edit-save)
    (with-current-buffer (djot--src-session-source djot--src-edit-session)
      (should-not (cl-some (lambda (ov) (overlay-get ov 'djot-fold))
                           (overlays-in (point-min) (point-max)))))
    (djot-src-edit-exit))
  (with-temp-buffer
    (insert "```el\na\n```\n")
    (djot-mode)
    (goto-char 7)
    (djot-edit-code-block)
    (unwind-protect
        (progn
          (should-error (undo))
          (should (equal (buffer-string) "a\n"))
          (should (string-match "\\(SENTINEL\\)" "xxSENTINELyy"))
          (let ((md (match-data)))
            (insert "b\n")
            (djot-src-edit-save)
            (should (equal (match-data) md))
            (insert "c\n")
            (djot-src-edit-exit)
            (should (equal (match-data) md))))
      (when djot--src-edit-session (djot-src-edit-abort))))
  (with-temp-buffer
    (let ((src (current-buffer)))
      (insert "```el\na\n```\n")
      (djot-mode)
      (goto-char 7)
      (djot-edit-code-block)
      (let ((e1 (current-buffer)))
        (unwind-protect
            (progn
              (with-current-buffer src
                (goto-char 1)
                (insert "\n")
                (goto-char 8)
                (djot-edit-code-block)
                (should-not (eq (current-buffer) e1))
                (djot-src-edit-abort)))
          (when (buffer-live-p e1) (kill-buffer e1))))
      (let ((doc (substitute-command-keys
                  (documentation 'djot-edit-code-block t))))
        (should (string-search "C-c C-c" doc))
        (should (string-search "C-x C-s" doc))
        (should (string-search "C-c C-k" doc))))))

(ert-deftest djot-mode-test-ra8-images-dispatch-and-lifecycle ()
  "Verify RA.8 image previews, dispatch filters, comments and lifecycle."
  ;; 1. TRAMP rejection before expand-file-name; replay, table pipe, empty ref.
  (let* ((remote-ops nil)
         (handler (lambda (op &rest _args)
                    (push op remote-ops)
                    (when (eq op 'file-remote-p) "/ssh:evil.example.com:")))
         (file-name-handler-alist
          (cons (cons "\\`/ssh:" handler) file-name-handler-alist)))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t)))
      (with-temp-buffer
        (dolist (bad '("/ssh:evil.example.com:~/a.png"
                       "file:///ssh:evil.example.com:~/a.png"
                       "%2fssh:evil.example.com:~/a.png"))
          (should-not (djot--image-resolve-file bad)))
        (let ((default-directory "/ssh:evil.example.com:/dir/"))
          (should-not (djot--image-resolve-file "a.png"))
          (should-not (djot--image-resolve-file "/nonexistent-local-ra8.png")))
        (should-not (memq 'expand-file-name remote-ops))
        (should-not (memq 'file-regular-p remote-ops))
        (should-not (memq 'file-readable-p remote-ops)))))
  (let ((dir (make-temp-file "djot-ra8-img-" t)))
    (unwind-protect
        (let ((fa (expand-file-name "a.png" dir))
              (fb (expand-file-name "b.png" dir))
              (fp (expand-file-name "pic.png" dir)))
          (dolist (f (list fa fb fp))
            (with-temp-file f (insert "png")))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                    ((symbol-function 'create-image)
                     (lambda (file &optional _type _data-p &rest props)
                       (append (list 'image :file file) props))))
            ;; Replay bug (single/multi-line & ref), table `\|', `[ ]: a.png'.
            (dolist (inc '(t nil))
              (with-temp-buffer
                (setq default-directory (file-name-as-directory dir))
                (insert "{% ![a](a.png {% ( %} ){src=\"b.png\"} c)\n\n"
                        "{%\n![a](a.png {% ( %} ){src=\"b.png\"} c)\n\n"
                        "{% ![a][{% [ %} ]{src=\"b.png\"} k]\n\n"
                        "| ![alt][a\\|b] | ![c](a[^x\\|y].png) |\n|---|---|\n\n"
                        "[a|b]: pic.png\n\n"
                        "[ ]: a.png\n\n![alt][ ]\n")
                (djot-mode)
                (unless inc (djot-incremental-mode -1))
                (let ((inhibit-message t)) (djot-toggle-inline-images 1))
                (let* ((ovs (sort (djot--image-overlays-in
                                   (point-min) (point-max))
                                  (lambda (x y)
                                    (< (overlay-start x) (overlay-start y)))))
                       (files (mapcar (lambda (o)
                                        (file-name-nondirectory
                                         (overlay-get o 'djot-image-file)))
                                      ovs)))
                  (should (equal files '("pic.png"))))
                (let* ((rows (djot--image-collect-rows
                              (point-min) (point-max)))
                       (lc (cons nil nil))
                       (dc (cons nil nil))
                       (targets (mapcar
                                 (lambda (r)
                                   (djot--image-extract-target
                                    (nth 0 r) (nth 1 r) (nth 2 r)
                                    lc dc (nth 3 r)))
                                 rows)))
                  (should (equal (nth 3 targets) "pic.png"))
                  (should (equal (nth 4 targets) "a[^x|y].png"))
                  (should-not (equal (nth 0 targets) "b.png"))
                  (should-not (equal (nth 1 targets) "b.png"))
                  (should-not (equal (nth 2 targets) "b.png")))))
            ;; Shadowed footnote definitions hide images under both modes.
            (dolist (inc '(t nil))
              (with-temp-buffer
                (setq default-directory (file-name-as-directory dir))
                (insert "See[^1].\n\n[^1]: ![a](a.png)\n\n"
                        "[^1]: ![b](b.png)\n\n"
                        "And[^2].\n\n[^2]: ![x][r1]\n\n[^2]: ![y][r2]\n\n"
                        "[r1]: a.png\n[r2]: b.png\n")
                (djot-mode)
                (unless inc (djot-incremental-mode -1))
                (let ((inhibit-message t)) (djot-toggle-inline-images 1))
                (let* ((ovs (sort (djot--image-overlays-in
                                   (point-min) (point-max))
                                  (lambda (x y)
                                    (< (overlay-start x) (overlay-start y)))))
                       (files (mapcar (lambda (o)
                                        (file-name-nondirectory
                                         (overlay-get o 'djot-image-file)))
                                      ovs)))
                  (should (equal files '("b.png" "b.png"))))))
            ;; Non-incremental lifecycle + match-data preservation.
            (with-temp-buffer
              (setq default-directory (file-name-as-directory dir))
              (insert "![alt](a.png)\n")
              (djot-mode)
              (djot-incremental-mode -1)
              (should (string-match "\\(SENT\\)" "xSENTy"))
              (let ((md (match-data))
                    (inhibit-message t))
                (djot-toggle-inline-images 1)
                (should (equal (match-data) md))
                (should (= (length (djot--image-overlays-in
                                    (point-min) (point-max)))
                           1))
                (goto-char 8)
                (delete-char 5)
                (insert "b.png")
                (should (string-match "\\(KEEP\\)" "aKEEPb"))
                (let ((md2 (match-data)))
                  (timer-event-handler djot--image-refresh-timer)
                  (should (equal (match-data) md2)))
                (let ((ov (car (djot--image-overlays-in
                                (point-min) (point-max)))))
                  (should (equal (file-name-nondirectory
                                  (overlay-get ov 'djot-image-file))
                                 "b.png")))
                (djot-toggle-inline-images 0)
                (should-not (djot--image-overlays-in
                             (point-min) (point-max)))))
            ;; Narrowing: leading blanks, outer alt crossing, cross-boundary.
            (with-temp-buffer
              (setq default-directory (file-name-as-directory dir))
              (insert "\n\n![![inner](b.png)](a.png)\n")
              (djot-mode)
              (narrow-to-region 1 2)
              (should-not (djot--image-collect-rows (point-min) (point-max)))
              (narrow-to-region 5 22)
              (should-not (djot--image-collect-rows (point-min) (point-max))))
            (with-temp-buffer
              (setq default-directory (file-name-as-directory dir))
              (insert "Before ![alt](a.png) after.\n\n[r]: ./a.png\n\n"
                      "![ref][r]\n")
              (djot-mode)
              (let ((inhibit-message t)) (djot-toggle-inline-images 1))
              (narrow-to-region 1 16)
              (let ((inhibit-message t)) (djot-toggle-inline-images 1))
              (widen)
              (should (= (length (djot--image-overlays-in
                                  (point-min) (point-max)))
                         2))
              ;; Narrowed link-def edit updates out-of-restriction ref image.
              (goto-char 1)
              (search-forward "./a.png")
              (narrow-to-region (line-beginning-position) (line-end-position))
              (replace-match "./b.png" t t)
              (timer-event-handler djot--image-refresh-timer)
              (widen)
              (goto-char (point-max))
              (search-backward "![ref]")
              (let ((ov (car (djot--image-overlays-in
                              (point) (point-max)))))
                (should (equal (file-name-nondirectory
                                (overlay-get ov 'djot-image-file))
                               "b.png"))))
            ;; Paragraph -> table activates orphan caption `^ ![pic](...)'.
            (with-temp-buffer
              (setq default-directory (file-name-as-directory dir))
              (insert "| a | b\n\n^ ![pic](./a.png)\n")
              (djot-mode)
              (djot--edit-take-damage)
              (let ((inhibit-message t)) (djot-toggle-inline-images 1))
              (should-not (djot--image-overlays-in (point-min) (point-max)))
              (goto-char 8)
              (insert "|")
              (should-not (djot--edit-provisional-damage 8 9))
              (timer-event-handler djot--image-refresh-timer)
              (should (= (length (djot--image-overlays-in
                                  (point-min) (point-max)))
                         1)))
            ;; Quit/error rollback preserves old overlay & pending state.
            (with-temp-buffer
              (setq default-directory (file-name-as-directory dir))
              (insert "![1](a.png) ![2](b.png)\n")
              (djot-mode)
              (let ((inhibit-message t)) (djot-toggle-inline-images 1))
              (let ((orig-ov (car (djot--image-overlays-in 1 12)))
                    (n 0))
                (cl-letf (((symbol-function 'create-image)
                           (lambda (file &optional _type _data-p &rest props)
                             (setq n (1+ n))
                             (when (= n 2) (signal 'quit nil))
                             (append (list 'image :file file) props))))
                  (goto-char 1)
                  (search-forward "a.png")
                  (replace-match "b.png" t t)
                  (search-forward "b.png")
                  (replace-match "a.png" t t)
                  (should (eq (condition-case nil
                                  (djot--image-run-pending (current-buffer))
                                (quit 'quitted))
                              'quitted))
                  (should (or djot--image-pending-full
                              djot--image-pending-beg))
                  (let ((post-ovs (djot--image-overlays-in
                                   (point-min) (point-max))))
                    (should (= (length post-ovs) 2))
                    (should (memq orig-ov post-ovs))))))
            ;; Multi-frame GUI+TTY safety: ignore TTY cols, keep GUI refresh.
            (with-temp-buffer
              (setq default-directory (file-name-as-directory dir))
              (insert "![1](a.png)\n")
              (djot-mode)
              (let ((djot-inline-image-max-width nil)
                    (tty-win 'tty-w)
                    (gui-win 'gui-w))
                (cl-letf (((symbol-function 'get-buffer-window-list)
                           (lambda (&rest _) (list tty-win)))
                          ((symbol-function 'window-frame)
                           (lambda (w) (if (eq w gui-win) 'gui-f 'tty-f)))
                          ((symbol-function 'display-graphic-p)
                           (lambda (&optional f) (eq f 'gui-f)))
                          ((symbol-function 'window-body-width)
                           (lambda (w &optional _px)
                             (if (eq w gui-win) 640 80))))
                  (should-not (djot--image-max-width))
                  (let ((inhibit-message t)) (djot-toggle-inline-images 1))
                  (should-not djot--inline-images-active))
                (cl-letf (((symbol-function 'get-buffer-window-list)
                           (lambda (&rest _) (list tty-win gui-win)))
                          ((symbol-function 'window-frame)
                           (lambda (w) (if (eq w gui-win) 'gui-f 'tty-f)))
                          ((symbol-function 'display-graphic-p)
                           (lambda (&optional f) (eq f 'gui-f)))
                          ((symbol-function 'window-body-width)
                           (lambda (w &optional _px)
                             (if (eq w gui-win) 640 80))))
                  (should (= (djot--image-max-width) 608))
                  (let ((inhibit-message t)) (djot-toggle-inline-images 1))
                  (goto-char 1)
                  (insert " ")
                  (timer-event-handler djot--image-refresh-timer)
                  (should (= (length (djot--image-overlays-in
                                      (point-min) (point-max)))
                             1)))))
            ;; Cross-peer indirect buffer edits notify image-active sibling.
            (let ((base (generate-new-buffer "Djot ra8 peer img base"))
                  clone1 clone2)
              (unwind-protect
                  (progn
                    (with-current-buffer base
                      (setq default-directory (file-name-as-directory dir))
                      (insert "![ref][r]\n\n[r]: ./a.png\n")
                      (djot-mode)
                      (let ((inhibit-message t)) (djot-toggle-inline-images 1))
                      (setq clone2
                            (clone-indirect-buffer "Djot ra8 peer img c2" nil))
                      (setq clone1
                            (make-indirect-buffer
                             base "Djot ra8 peer img edit" nil))
                      (with-current-buffer clone1
                        (djot-mode)
                        (goto-char 1)
                        (search-forward "./a.png")
                        (replace-match "./b.png" t t)))
                    (dolist (b (list base clone2))
                      (with-current-buffer b
                        (should (timerp djot--image-refresh-timer))
                        (timer-event-handler djot--image-refresh-timer)
                        (let ((ov (car (djot--image-overlays-in 1 12))))
                          (should (equal (file-name-nondirectory
                                          (overlay-get ov 'djot-image-file))
                                         "b.png")))))
                    ;; Edits in base also refresh image-active clone2.
                    (with-current-buffer base
                      (goto-char 1)
                      (search-forward "./b.png")
                      (replace-match "./a.png" t t))
                    (with-current-buffer clone2
                      (should (timerp djot--image-refresh-timer))
                      (timer-event-handler djot--image-refresh-timer)
                      (let ((ov (car (djot--image-overlays-in 1 12))))
                        (should (equal (file-name-nondirectory
                                        (overlay-get ov 'djot-image-file))
                                       "a.png"))))
                    (with-current-buffer clone2 (text-mode))
                    (with-current-buffer base (text-mode))
                    (should-not (memq base djot--inline-image-buffers))
                    (should-not (memq clone2 djot--inline-image-buffers)))
                (when (buffer-live-p clone2) (kill-buffer clone2))
                (when (buffer-live-p clone1) (kill-buffer clone1))
                (when (buffer-live-p base) (kill-buffer base))))
            ;; Visual layers: folding, markup hiding, and src-edit interaction.
            (with-temp-buffer
              (setq default-directory (file-name-as-directory dir))
              (insert "# Sec\n\n![ok](a.png) ![miss](no.png)\n\n"
                      "[![wrap](a.png)](https://example.org)\n\n"
                      "```md\n![lit](a.png)\n```\n\n![tail](b.png)\n")
              (djot-mode)
              (let ((noninteractive nil))
                (font-lock-mode 1)
                (jit-lock-mode 1))
              (let ((inhibit-message t))
                (djot-toggle-markup-hiding 1)
                (djot-toggle-inline-images 1))
              (goto-char 1)
              (djot-cycle)
              (let ((fold-ov (car (djot--fold-overlays-in
                                   (point-min) (point-max)))))
                (should fold-ov)
                ;; Images exist for ok, wrap, tail; never inside code block.
                (should (= (length (djot--image-overlays-in
                                    (point-min) (point-max)))
                           3))
                ;; src-edit write-back refreshes downstream image cleanly.
                (djot-cycle)
                (search-forward "![lit]")
                (djot-edit-code-block)
                (insert "![lit2](b.png)\n")
                (let ((inhibit-message t)) (djot-src-edit-exit))
                (when (timerp djot--image-refresh-timer)
                  (timer-event-handler djot--image-refresh-timer))
                (should (= (length (djot--image-overlays-in
                                    (point-min) (point-max)))
                           3))))))
      (delete-directory dir t)))
  ;; 2. Context-sensitive dispatch & key filter fixes.
  ;; M-RET gap after unfolded heading, indent clamp, CRLF, RO rollback, O(1).
  (with-temp-buffer
    (insert "# H1\n## H2\n")
    (djot-mode)
    (goto-char 2)
    (djot-meta-return)
    (should (equal (buffer-string) "# H1\n\n# \n\n## H2\n")))
  (with-temp-buffer
    (insert "  ## H1\n\nBody\n")
    (djot-mode)
    (narrow-to-region 3 (point-max))
    (goto-char 3)
    (djot-meta-return)
    (widen)
    (should (equal (buffer-string) "  ## H1\n\n## \n\nBody\n")))
  (with-temp-buffer
    (insert "# H1\r\n\r\nBody\r\n")
    (djot-mode)
    (narrow-to-region 1 5)
    (goto-char 2)
    (djot-meta-return)
    (widen)
    (should (equal (buffer-string) "# H1\r\n\r\n# \r\n\r\nBody\r\n")))
  (with-temp-buffer
    (insert "[^1]: - a\r\n  b\r\n")
    (djot-mode)
    (narrow-to-region 1 10)
    (goto-char 9)
    (djot-meta-return)
    (widen)
    (should (equal (buffer-string) "[^1]: - a\r\n\r\n  b\r\n")))
  ;; Read-only text property on insert target must preserve fold & point.
  (with-temp-buffer
    (insert "# Parent\n## Child\n\nBody\n")
    (djot-mode)
    (goto-char 1)
    (let ((inhibit-message t)) (djot-global-cycle))
    (should djot--fold-global-state)
    (put-text-property 10 19 'read-only t)
    (goto-char 12)
    (should-error (djot-meta-return) :type 'text-read-only)
    (should (= (point) 12))
    (should djot--fold-global-state)
    (should (djot--fold-overlays-in (point-min) (point-max))))
  ;; Non-incremental M-RET calls djot--heading-block-beg at most once.
  (let ((calls 0))
    (let ((on-beg (lambda (&rest _) (setq calls (1+ calls)))))
      (advice-add 'djot--heading-block-beg :before on-beg)
      (unwind-protect
          (with-temp-buffer
            (dotimes (i 12)
              (insert (format "# H%d\n\nPara %d.\n\n" i i)))
            (djot-mode)
            (djot-incremental-mode -1)
            (goto-char (point-max))
            (search-backward "# H11")
            (setq calls 0)
            (djot-meta-return)
            (should (<= calls 1)))
        (advice-remove 'djot--heading-block-beg on-beg))))
  ;; Folded container table prioritizes folding on TAB/S-TAB; C-c C-c ref.
  (with-temp-buffer
    (insert "> | see[^1] | b |\n> |---|---|\n> | 1 | 2 |\n\n[^1]: note\n")
    (djot-mode)
    (let ((inhibit-message t)) (djot-global-cycle))
    (goto-char 5)
    (should (eq (djot--tab-key-filter nil) #'djot-cycle))
    (should (eq (djot--backtab-key-filter nil) #'djot-global-cycle))
    (djot-cycle)
    (should (eq (djot--tab-key-filter nil) #'djot-table-next-cell))
    (should (eq (djot--backtab-key-filter nil) #'djot-table-previous-cell))
    (search-forward "[^1]")
    (goto-char (match-beginning 0))
    (setq buffer-read-only t)
    (djot-ctrl-c-ctrl-c)
    (should (looking-at-p "\\[\\^1\\]: note")))
  ;; `# comment' inside code block does not call `djot--fold-visible-headings'.
  (let ((vis 0))
    (let ((on-vis (lambda (&rest _) (setq vis (1+ vis)))))
      (advice-add 'djot--fold-visible-headings :before on-vis)
      (unwind-protect
          (with-temp-buffer
            (insert "```py\n# comment\n```\n")
            (djot-mode)
            (goto-char 7)
            (setq vis 0)
            (should-not (djot--tab-key-filter nil))
            (should (= vis 0)))
        (advice-remove 'djot--fold-visible-headings on-vis))))
  ;; Narrowed `djot--list-item-owns-line-p' & read-only dispatch guard.
  (with-temp-buffer
    (insert "[^1]: - a\n\nPlain.\n")
    (djot-mode)
    (narrow-to-region 7 (point-max))
    (goto-char 9)
    (should-not (djot--meta-lr-key-filter #'djot-indent-item))
    (widen)
    (goto-char (point-max))
    (search-backward "Plain")
    (setq buffer-read-only t)
    (should-error (djot-move-up) :type 'buffer-read-only))
  ;; 3. Lifecycle, cloning, invisibility-spec, comments, Lint & Src clones.
  ;; Pure clone roundtrip + invisibility-spec preservation.
  (save-window-excursion
    (let ((base (generate-new-buffer "Djot ra8 clone base"))
          clone)
      (unwind-protect
          (with-current-buffer base
            (switch-to-buffer base)
            (insert "*bold* and *more*\n\n# H1\n\nBody\n")
            (djot-mode)
            (let ((noninteractive nil))
              (font-lock-mode 1)
              (jit-lock-mode 1))
            (let ((inhibit-message t)) (djot-toggle-markup-hiding 1))
            (font-lock-ensure)
            (goto-char 2)
            (djot--markup-reveal-update)
            (setq clone (clone-indirect-buffer "Djot ra8 clone c1" nil))
            (text-mode)
            (let ((djot-hide-markup t))
              (djot-mode)
              (let ((noninteractive nil))
                (font-lock-mode 1))
              (kill-buffer clone)
              (setq clone nil)
              (should djot--font-lock-tick)
              (should djot--revealed-spans)
              (should (djot--local-marker-pos djot--reveal-beg)))
            (should (member '(djot-fold . t) buffer-invisibility-spec))
            (should (memq 'djot-markup buffer-invisibility-spec)))
        (when (buffer-live-p clone) (kill-buffer clone))
        (when (buffer-live-p base) (kill-buffer base)))))
  ;; Simulated Emacs 30.1 undetached `make-indirect-buffer(..., t)' + src-edit.
  (let ((base (generate-new-buffer "Djot ra8 ind30 base"))
        ind edit1 edit2)
    (unwind-protect
        (with-current-buffer base
          (insert "*bold* and *more*\n\n```el\nx\n```\n")
          (djot-mode)
          (let ((noninteractive nil))
            (font-lock-mode 1)
            (jit-lock-mode 1))
          (let ((inhibit-message t)) (djot-toggle-markup-hiding 1))
          (font-lock-ensure)
          (goto-char 13)
          (djot--markup-reveal-update)
          (setq ind (let ((clone-indirect-buffer-hook nil))
                      (make-indirect-buffer base "Djot ra8 ind30 child" t)))
          (kill-buffer ind)
          (setq ind nil)
          (should (equal djot--revealed-spans '((12 . 13) (17 . 18))))
          (should (djot--local-marker-pos djot--reveal-beg))
          ;; Undetached clone inheriting when base leaves `djot-mode'.
          (setq ind (let ((clone-indirect-buffer-hook nil))
                      (make-indirect-buffer base "Djot ra8 ind30 child2" t)))
          (with-current-buffer ind
            (goto-char 13)
            (text-mode))
          ;; Re-test base -> text-mode handoff to undetached ind2.
          (with-current-buffer base
            (setq ind (let ((clone-indirect-buffer-hook nil))
                        (make-indirect-buffer base "Djot ra8 ind30 c3" t)))
            (text-mode))
          (with-current-buffer ind
            (should (eq djot--mode-owner ind))
            (should djot--font-lock-tick)
            (goto-char 2)
            (djot--markup-reveal-update)
            (should (eq (get-text-property 12 'invisible) 'djot-markup)))
          (kill-buffer ind)
          (setq ind nil)
          ;; Undetached clone + src-edit + image-after-change isolation.
          (djot-mode)
          (goto-char 26)
          (djot-edit-code-block)
          (setq edit1 (current-buffer))
          (let ((tick1 (djot--src-session-source-tick djot--src-edit-session)))
            (with-current-buffer base
              (setq ind (let ((clone-indirect-buffer-hook nil))
                          (make-indirect-buffer base "Djot ra8 ind30 src" t))))
            (with-current-buffer ind
              (setq djot--inline-images-active t)
              (add-hook 'after-change-functions
                        #'djot--image-after-change nil t)
              (goto-char 26)
              (djot-edit-code-block)
              (setq edit2 (current-buffer))
              (insert "y")
              (let ((inhibit-message t)) (djot-src-edit-save))
              (should (= (length (with-current-buffer ind
                                   djot--src-edit-sessions))
                         1))
              (insert "z")
              (let ((inhibit-message t)) (djot-src-edit-save)))
            (should (= (djot--src-session-source-tick
                        (buffer-local-value 'djot--src-edit-session edit1))
                       tick1))))
      (when (buffer-live-p edit2) (kill-buffer edit2))
      (when (buffer-live-p edit1) (kill-buffer edit1))
      (when (buffer-live-p ind) (kill-buffer ind))
      (when (buffer-live-p base) (kill-buffer base))))
  ;; `clone-buffer', `make-indirect-buffer(..., nil)', 3-buffer relay & cleanup.
  (let ((base (generate-new-buffer "Djot ra8 relay base"))
        cloned ind1 ind2)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "*bold* and *more*\n")
            (djot-mode)
            (let ((noninteractive nil))
              (font-lock-mode 1)
              (jit-lock-mode 1))
            (let ((inhibit-message t)) (djot-toggle-markup-hiding 1))
            (font-lock-ensure)
            (goto-char 2)
            (djot--markup-reveal-update)
            (setq cloned (clone-buffer "Djot ra8 cloned buf" nil))
            (should (eq (buffer-local-value 'djot--mode-owner cloned) cloned))
            (setq ind1 (make-indirect-buffer base "Djot ra8 relay ind1" nil)
                  ind2 (make-indirect-buffer base "Djot ra8 relay ind2" nil)))
          (with-current-buffer ind1
            (djot-mode)
            (let ((noninteractive nil)
                  (font-lock-support-mode nil))
              (font-lock-mode 1)))
          (with-current-buffer ind2
            (djot-mode)
            (let ((noninteractive nil)
                  (font-lock-support-mode nil))
              (font-lock-mode 1)))
          (with-current-buffer base (text-mode))
          (with-current-buffer ind1
            (should djot--font-lock-tick)
            (text-mode))
          (with-current-buffer ind2
            (should djot--font-lock-tick)
            ;; Re-enter `djot-mode' and exit cleanly verifying hook removal.
            (djot-mode)
            (text-mode)
            (should-not (memq #'djot--image-peer-after-change
                              after-change-functions))
            (dolist (hook '(imenu-after-jump-hook
                            xref-after-jump-hook
                            clone-indirect-buffer-hook
                            clone-buffer-hook
                            font-lock-mode-hook
                            change-major-mode-hook
                            kill-buffer-hook
                            which-func-functions
                            eldoc-documentation-functions
                            completion-at-point-functions
                            xref-backend-functions))
              (should-not (memq #'djot--fold-reveal-point
                                (symbol-value hook)))
              (should-not (memq #'djot--detach-cloned-locals
                                (symbol-value hook)))
              (should-not (memq #'djot--mode-cleanup (symbol-value hook)))
              (should-not (memq #'djot--markup-font-lock-sync
                                (symbol-value hook))))))
      (when (buffer-live-p cloned) (kill-buffer cloned))
      (when (buffer-live-p ind2) (kill-buffer ind2))
      (when (buffer-live-p ind1) (kill-buffer ind1))
      (when (buffer-live-p base) (kill-buffer base))))
  ;; Djot comments guard `%'/`}' and spare `{%% foo %}' / `{.cls % note %}'.
  (with-temp-buffer
    (djot-mode)
    (dolist (bad '("50% off\n" "a {.cls} b\n"))
      (erase-buffer)
      (insert bad)
      (should-error (comment-region (point-min) (point-max)) :type 'user-error))
    (dolist (pair '(("{%% foo %}\n" . "{%% foo %}\n")
                    ("{.cls % note %}\n" . "{.cls % note %}\n")
                    ("{% foo }\n" . "foo\n")
                    ("{%%}\n" . "\n")
                    ("{ % foo % }\n" . "foo\n")
                    ("{%Alpha%}\n" . "Alpha\n")))
      (erase-buffer)
      (insert (car pair))
      (uncomment-region (point-min) (point-max))
      (should (equal (buffer-string) (cdr pair)))))
  ;; Cloned `*Djot Lint*' report & switched `*Djot Src*' clone lighter.
  (save-window-excursion
    (let ((src (generate-new-buffer "Djot ra8 lint src"))
          report rep-clone)
      (unwind-protect
          (progn
            (with-current-buffer src
              (insert "[bad][missing]\n")
              (djot-mode)
              (setq report (djot-lint))
              (with-current-buffer report
                (setq rep-clone
                      (clone-indirect-buffer "Djot ra8 lint clone" nil))))
            (with-current-buffer src
              (goto-char 1)
              (insert "\n"))
            (with-current-buffer rep-clone
              (djot-lint)
              (goto-char (point-min))
              (forward-button 1)
              (push-button)
              (should (eq (current-buffer) src))))
        (when (buffer-live-p rep-clone) (kill-buffer rep-clone))
        (when (buffer-live-p report) (kill-buffer report))
        (when (buffer-live-p src) (kill-buffer src)))))
  (let ((src (generate-new-buffer "Djot ra8 src lighter"))
        edit eclone)
    (unwind-protect
        (with-current-buffer src
          (insert "```text\nhello\n```\n")
          (djot-mode)
          (goto-char 9)
          (djot-edit-code-block)
          (setq edit (current-buffer))
          (with-current-buffer edit
            (prog-mode)
            (setq eclone (clone-indirect-buffer "Djot ra8 src eclone" nil))
            (with-current-buffer eclone
              (should (equal (format-mode-line
                              (cdr (assq 'djot-src-edit-mode
                                         minor-mode-alist)))
                             "")))))
      (when (buffer-live-p eclone) (kill-buffer eclone))
      (when (buffer-live-p edit) (kill-buffer edit))
      (when (buffer-live-p src) (kill-buffer src)))))

;;; djot-mode-tests.el ends here
