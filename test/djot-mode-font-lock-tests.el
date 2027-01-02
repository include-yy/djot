;;; djot-mode-font-lock-tests.el --- Font Lock tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot-mode-tests)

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

(ert-deftest djot-mode-test-r1-font-lock-p0-fixes ()
  "Verify R1.5a P0 fixes for markup reveal tracking and blockquote faces."
  ;; A-L4-4: non-JIT stale-tick restore preserves fresh revealed spans.
  (let* ((buf (generate-new-buffer "Djot r1 nonjit reveal"))
         (win (selected-window))
         (old (window-buffer win)))
    (unwind-protect
        (progn
          (set-window-buffer win buf)
          (with-current-buffer buf
            (insert "*bold* plain\n")
            (djot-mode)
            (let ((noninteractive nil)
                  (font-lock-support-mode nil))
              (font-lock-mode 1)
              (djot-toggle-markup-hiding 1)
              (font-lock-fontify-region (point-min) (point-max)))
            (goto-char 3)
            (set-window-point win 3)
            (djot--markup-reveal-update)
            (should djot--revealed-spans)
            (let ((after-change-functions
                   (remq #'font-lock-after-change-function
                         after-change-functions)))
              (goto-char 3)
              (insert "x"))
            (goto-char 3)
            (set-window-point win 3)
            (djot--markup-reveal-update)
            (should (djot--local-marker-pos djot--reveal-beg))
            (goto-char 10)
            (set-window-point win 10)
            (djot--markup-reveal-update)
            (should (eq (get-text-property 1 'invisible) 'djot-markup))))
      (set-window-buffer win old)
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; A-L4-5: partial stale-tick fontify flushes rest of multiline revealed span.
  (let* ((buf (generate-new-buffer "Djot r1 partial reveal"))
         (win (selected-window))
         (old (window-buffer win)))
    (unwind-protect
        (progn
          (set-window-buffer win buf)
          (with-current-buffer buf
            (insert "*first\n_second_* end\n")
            (djot-mode)
            (let ((noninteractive nil)
                  (font-lock-support-mode nil))
              (font-lock-mode 1)
              (djot-toggle-markup-hiding 1)
              (font-lock-fontify-region (point-min) (point-max)))
            (goto-char 10)
            (set-window-point win 10)
            (djot--markup-reveal-update)
            (let ((after-change-functions
                   (remq #'font-lock-after-change-function
                         after-change-functions)))
              (goto-char 4)
              (insert "x"))
            (goto-char 11)
            (set-window-point win 11)
            (goto-char 1)
            (djot--font-lock-match 7)
            (goto-char 19)
            (set-window-point win 19)
            (djot--markup-reveal-update)
            (should (eq (get-text-property 1 'invisible) 'djot-markup))
            (should (eq (get-text-property 9 'invisible) 'djot-markup))
            (should (eq (get-text-property 16 'invisible) 'djot-markup))
            (should (eq (get-text-property 17 'invisible) 'djot-markup))))
      (set-window-buffer win old)
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; A-L4-6: lazy nested blockquote keeps `djot-markup' outer `>' face.
  (with-temp-buffer
    (insert "> > > a\n> b\n")
    (djot-mode)
    (font-lock-ensure)
    (let ((f (get-text-property 9 'face)))
      (should (eq (car (if (listp f) f (list f))) 'djot-markup)))))

(provide 'djot-mode-font-lock-tests)
;;; djot-mode-font-lock-tests.el ends here
