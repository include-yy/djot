;;; djot-mode-blocks-tests.el --- Block edit tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'subr-x)
(require 'outline)
(require 'djot-mode-tests)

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
                     (djot-mt--norm-fill-events src)))))
  ;; `fill-paragraph' inside inline markup of a top-level attributed block.
  (with-temp-buffer
    (insert "{.note}\n"
            "This is a *very long attributed paragraph* that exceeds column.\n")
    (djot-mode)
    (setq fill-column 40)
    (goto-char 22)
    (fill-paragraph)
    (should (string-prefix-p "{.note}\nThis is a *very long" (buffer-string)))))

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
    (should (string-suffix-p "- [x]\n" (buffer-string))))
  ;; Indented child task toggled at column 0.
  (with-temp-buffer
    (djot-mode)
    (insert "- [ ] parent\n\n  - [ ] child\n")
    (goto-char 1)
    (forward-line 2)
    (djot-toggle-checkbox)
    (should (equal (buffer-string) "- [ ] parent\n\n  - [x] child\n"))))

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
    (should (string-suffix-p "- [x] second\n" (buffer-string))))
  ;; Narrowed fenced code block inside item guards against `C-c C-c'.
  (with-temp-buffer
    (djot-mode)
    (insert "```\n- [ ] a\n```\n")
    (narrow-to-region 5 12)
    (goto-char 6)
    (should-error (djot-ctrl-c-ctrl-c) :type 'user-error)))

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
    (should-error (djot-insert-item) :type 'user-error))
  ;; Empty item before EOF, narrowed definition guard, `- > : term', folded.
  (with-temp-buffer
    (djot-mode)
    (insert "- [ ] parent\n\n  - [x] child\n")
    (goto-char (point-max))
    (insert "- ")
    (djot-insert-item)
    (should (string-suffix-p "- \n- " (buffer-string))))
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
    (should (equal (buffer-string) "- parent\n\n  - child1\n- sibling\n"))))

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
      (should-error (djot-table-align) :type 'buffer-read-only)))
  ;; Leading block comment before a table does not break table commands.
  (with-temp-buffer
    (insert "{% tbl note %}\n| a | bb |\n|---|---|\n| 1 | 2 |\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "| 1 |")
    (djot-table-align)
    (should (string-search "| a | bb |" (buffer-string)))
    (should (string-search "| 1 | 2  |" (buffer-string)))))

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

(ert-deftest djot-mode-test-ordered-list-roman-alpha-disambiguation ()
  "Disambiguate single-letter Roman and alpha list markers on move and insert."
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
    (should (equal (buffer-string) "i. one\nj. mid\nj. two\n"))))

(ert-deftest djot-mode-test-fill-protected-spans-and-cr ()
  "Keep protected spans and bare CR semantics intact during `fill-paragraph'."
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
    (should (string-search "Alpha\\\r" (buffer-string)))))

(ert-deftest djot-mode-test-fill-justify-and-paragraph-bounds ()
  "Preserve marker justification, paragraph boundaries, and `C-a M-q' fill."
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
    (should (> (count-lines (point-min) (point-max)) 2))))

(ert-deftest djot-mode-test-list-indent-dedent-edges ()
  "Verify tight sibling, TAB, footnote indent bounds, sublists, and CRLF."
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
                   "> - a\r\n>\r\n>   - b\r\n>\r\n>     p2\r\n"))))

(ert-deftest djot-mode-test-list-renumber-sync-and-move-guards ()
  "Sync continuation width on renumber/move and guard unequal/unclosed lists."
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
    (should-error (djot-move-item-up) :type 'user-error)))

(ert-deftest djot-mode-test-indent-line-edges ()
  "Indent container continuations cleanly across quotes, lists, notes, CRLF."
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

(ert-deftest djot-mode-test-table-header-guards-and-alignment ()
  "Protect mid/pre-header table rows, trailing backslashes, and multi-seps."
  (dolist (sep '("|---|---|\n" "|:---|---|\n" "|---:|---|\n" "|:---:|---|\n"))
    (with-temp-buffer
      (djot-mode)
      (insert "| a\\\t| b |\n" sep "| 1 | 2 |\n")
      (let ((html (djot-render-html (buffer-string))))
        (goto-char 3)
        (djot-table-align)
        (should (equal (djot-render-html (buffer-string)) html)))))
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
  ;; TABLE-04/mid-header alignment and `match-data' preservation.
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
    (should (string-search "|     h2 |\n|-------:|" (buffer-string)))))

(ert-deftest djot-mode-test-table-crlf-containers-and-narrowing ()
  "Handle CRLF, 1-row containers, footnote indent, and narrowed tables."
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
  (with-temp-buffer
    (djot-mode)
    (insert "Ref[^note].\n\n[^note]: | a | b |\n  |---|---|\n  | 1 | 2 |\n")
    (goto-char 1)
    (search-forward "| 1")
    (djot-table-insert-row)
    (should (string-search "\n  | 1 | 2 |\n  |   |   |\n" (buffer-string)))))

(ert-deftest djot-mode-test-table-readonly-point-and-folds ()
  "Preserve point on align, respect read-only, and reveal table folds."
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
  ;; Fold reveal on table navigation & edit (native `djot-fold' & `outline').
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
    (should-not (invisible-p (point)))))

(ert-deftest djot-mode-test-src-edit-crlf-fences-and-entry-points ()
  "Handle CR/EOF fence collisions, tab quotes, and src-edit entry points."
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
      (djot-src-edit-abort))))

(ert-deftest djot-mode-test-src-edit-sessions-clones-and-modes ()
  "Isolate src-edit sessions, clones, hooks, read-only, and mode selection."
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
          (when djot--src-edit-session (djot-src-edit-abort)))))))

(ert-deftest djot-mode-test-src-edit-cursors-folds-and-undo ()
  "Preserve cursors, unfold overlays, `match-data', and undo in src-edit."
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

(ert-deftest djot-mode-test-table-header-and-separator-guards ()
  "Protect table separator and header rows during delete and insert."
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
    (should-error (djot-table-insert-row t) :type 'user-error)))

(ert-deftest djot-mode-test-src-edit-clone-lighter ()
  "Clear `djot-src-edit-mode' lighter on mode-switched clone buffers."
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

(ert-deftest djot-mode-test-src-edit-fold-reveal ()
  "Reveal native and outline folds on `djot-src-edit-exit'."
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

(ert-deftest djot-mode-test-list-nested-mret-and-renumber-edges ()
  "Handle nested list `M-RET' and `djot-renumber-list' edge arguments."
  (with-temp-buffer
    (insert "1. - a\n")
    (djot-mode)
    (goto-char 6)
    (djot-meta-return)
    (should (equal (buffer-string) "1. - a\n   - \n")))
  (with-temp-buffer
    (insert "3. a\n4. b\n")
    (djot-mode)
    (goto-char 1)
    (should-error (djot-renumber-list -1) :type 'user-error)
    (djot-renumber-list 0)
    (should (equal (buffer-string) "0. a\n1. b\n"))))

(ert-deftest djot-mode-test-table-memo-and-ordered-list-scan ()
  "Reuse single-slot table memo and single ordered-list scan in `C-c C-c'."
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

(ert-deftest djot-mode-test-r1-blocks-p0-fixes ()
  "Verify R1.5a P0 fixes for fill, lists, and `djot-src-edit-mode'."
  ;; A-L2b-1..6: protected fill links, hardbreaks, nbsp/folded attrs, fold.
  (dolist (pair
           '(("Alpha beta [click](http://e.com/`a)b` foo bar) gamma.\n" . 24)
             ("Alpha beta [click][a `]` b]{title=\"a   b\"} gamma.\n" . 24)
             ("Alpha beta gamma `foo   \\\nbar   baz` delta epsilon.\n" . 20)
             ("Alpha [click](http://e.com/foo\\\nbar) beta gamma.\n" . 24)
             ("Alpha word{title=\"foo\\\nbar\"} beta gamma.\n" . 24)
             ("Alpha word{title=\"foo  \n  bar\"} beta gamma.\n" . 24)
             ("Alpha beta gamma delta \\" . 22)
             ("Alpha beta gamma delta \\\t" . 22)
             ("Alpha beta gamma delta \\ " . 22)))
    (with-temp-buffer
      (insert (car pair))
      (djot-mode)
      (setq-local fill-column (cdr pair))
      (goto-char 3)
      (fill-paragraph)
      (should (equal (djot-mt--norm-fill-events (buffer-string))
                     (djot-mt--norm-fill-events (car pair))))))
  (with-temp-buffer
    (insert "Alpha `foo   bar`\nbeta.\n")
    (djot-mode)
    (setq-local fill-column 40)
    (goto-char 3)
    (fill-paragraph)
    (should (equal (buffer-string) "Alpha `foo   bar` beta.\n")))
  (with-temp-buffer
    (insert "- a b\n  c d\n")
    (djot-mode)
    (setq-local fill-column 80)
    (goto-char 5)
    (djot-cycle)
    (should (djot--fold-at-eol (pos-eol) 'block))
    (goto-char 9)
    (fill-paragraph)
    (should-not (djot--fold-overlays-in (point-min) (point-max))))
  ;; A-L2b-7..10: nested quote item, blocked fallback, dedent EOL, renumber.
  (with-temp-buffer
    (insert "- a\n- b\n\n  > quote\n")
    (djot-mode)
    (goto-char 14)
    (djot-indent-item)
    (should (string-search "  - b\n\n    > quote\n" (buffer-string))))
  (with-temp-buffer
    (insert "- [ ] task with `- [ ]` code\n")
    (djot-mode)
    (goto-char 17)
    (should-error (djot-toggle-checkbox) :type 'user-error))
  (with-temp-buffer
    (insert "- [ ] a\n\n  ```\n  - [ ] fenced\n  ```\n")
    (djot-mode)
    (goto-char 10)
    (should-error (djot-toggle-checkbox) :type 'user-error)
    (should-error (djot-insert-item) :type 'user-error))
  (with-temp-buffer
    (insert "- a\n\n  - b\n  x\n")
    (djot-mode)
    (goto-char 12)
    (djot-dedent-item)
    (should (= (point) 10))
    (should (eq (char-after) ?x)))
  (with-temp-buffer
    (insert "1. x\n10. - a\n\n p2\n")
    (djot-mode)
    (goto-char 7)
    (djot-renumber-list)
    (should (string-suffix-p "\n\n p2\n" (buffer-string))))
  (with-temp-buffer
    (insert "1. x\n10. - a\n    - b\n")
    (djot-mode)
    (save-restriction
      (narrow-to-region 1 15)
      (goto-char 7)
      (should-error (djot-renumber-list) :type 'user-error)))
  ;; A-L2b-11..13: close-len spaces, adjacent opener widen, clone-buffer.
  (with-temp-buffer
    (insert "```el\nhi\n```   \n")
    (djot-mode)
    (goto-char 7)
    (djot-edit-code-block)
    (let ((eb (current-buffer)))
      (unwind-protect
          (progn
            (erase-buffer)
            (insert "``````\nx\n")
            (djot-src-edit-exit))
        (when (buffer-live-p eb) (kill-buffer eb))))
    (should (equal (buffer-string) "```````el\n``````\nx\n```````   \n")))
  (with-temp-buffer
    (let ((src (current-buffer))
          e1 e2)
      (insert "> ```el\n```el\n(+ 1 2)\n```\n")
      (djot-mode)
      (unwind-protect
          (progn
            (goto-char 8)
            (djot-edit-code-block)
            (setq e1 (current-buffer))
            (with-current-buffer src
              (goto-char 15)
              (djot-edit-code-block)
              (setq e2 (current-buffer)))
            (with-current-buffer e2
              (erase-buffer)
              (insert "```\n(+ 1 2)\n")
              (djot-src-edit-save))
            (with-current-buffer e1
              (insert "x\n")
              (djot-src-edit-exit))
            (with-current-buffer src
              (should (string-search "````el\n```\n(+ 1 2)\n````\n"
                                     (buffer-string)))))
        (when (buffer-live-p e1) (kill-buffer e1))
        (when (buffer-live-p e2) (kill-buffer e2)))))
  (with-temp-buffer
    (insert "```text\nhello\n```\n")
    (djot-mode)
    (goto-char 9)
    (djot-edit-code-block)
    (let ((eb (current-buffer))
          cb)
      (unwind-protect
          (progn
            (setq cb (clone-buffer "Djot r1 src clone"))
            (with-current-buffer cb
              (should-not djot-src-edit-mode)
              (should-not djot--src-edit-session)
              (should-not header-line-format)))
        (when (buffer-live-p cb) (kill-buffer cb))
        (when (buffer-live-p eb) (kill-buffer eb))))))

(provide 'djot-mode-blocks-tests)
;;; djot-mode-blocks-tests.el ends here
