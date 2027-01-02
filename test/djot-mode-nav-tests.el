;;; djot-mode-nav-tests.el --- Djot nav & lint tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'subr-x)
(require 'outline)
(require 'xref)
(require 'djot-mode-tests)

(defvar eldoc-documentation-functions)
(defvar eldoc-documentation-strategy)
(defvar eldoc-display-functions)
(declare-function eldoc--invoke-strategy "eldoc" (interactive))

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

(ert-deftest djot-mode-test-link-edge-cases-and-overrides ()
  "Verify link-at-point boundaries, CRLF, breaks, and href overrides."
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
  ;; 2. Explicit lowercase `href' overrides across navigation and Eldoc.
  (with-temp-buffer
    (insert "# Target\n\n# Other\n\n"
            "[go](wrong.dj){href=\"right.dj\"}\n"
            "[anc](#missing){href=\"#Target\"}\n"
            "[Target][]{href=\"#Other\"}\n"
            "[r1][ref]{href=\"over.dj\"}\n\n"
            "{href=\"def.dj\"}\n[ref]: raw.dj\n")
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
      (should (equal (djot--eldoc-function) "[ref] -> over.dj")))))

(ert-deftest djot-mode-test-autolink-and-unresolved-overrides ()
  "Verify autolink `{href=...}' and unresolved ref `{href/src=...}' overrides."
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
                   '((1 34 "Unknown document anchor #missing"))))))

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
    (should-not (djot--lint-collect)))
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
                     "{.real}")))))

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

(ert-deftest djot-mode-test-ra4-autolink-attr-suppression-and-direct ()
  "Verify autolink attr suppression, direct mode, and EOB boundaries."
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
    (should (equal (xref-backend-identifier-at-point 'djot) "#a"))))

(ert-deftest djot-mode-test-ra4-defs-snapshot-relocation-and-invalidation ()
  "Verify `djot--defs-snapshot' relocation, invalidation, and `match-data'."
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
  ;; L10: `djot--defs-snapshot' preserves `match-data' across container builds.
  (with-temp-buffer
    (insert "Para\n\n> quoted [a]: https://example.com\n\n# Head\n")
    (djot-mode)
    (string-match "\\(345\\)" "0123456789")
    (let ((before (match-data)))
      (djot--defs-snapshot nil)
      (should (equal (match-data) before)))))

(ert-deftest djot-mode-test-ra4-follow-file-cleanup-and-link-boundaries ()
  "Verify `djot--follow-file' buffer cleanup and `match-data' safety."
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
  ;; L1: `djot--follow-file' cleanup on error during fragment resolution.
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
      (delete-directory dir t))))

(ert-deftest djot-mode-test-ra4-xref-narrowing-shadowed-and-files ()
  "Verify Xref narrowing, shadowed footnotes, file resolution, and widen."
  ;; 4. Xref narrowing, shadowed notes, and `.DJ' whole/fragment files.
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
  ;; L5: blockquote-shadowed footnote dead link yields no Xref identifier.
  (with-temp-buffer
    (insert "See [^a].\n\n> [^a]: [old](https://old.org)\n>\n"
            "> [^a]: [new](https://new.org)\n")
    (djot-mode)
    (goto-char 22)
    (should-not (xref-backend-identifier-at-point 'djot)))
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
                     '("[r]: #foo"))))))

(ert-deftest djot-mode-test-ra4-xref-percent-anchors-and-namespaces ()
  "Verify Xref percent-encoded anchors and ref/`#id'/`#fn' namespaces."
  ;; 4b. Quoted `%' IDs vs percent-encoded anchors, and ref/direct isolation.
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
  ;; M11: exact-first anchor lookup matches raw `{id="a%20b"}' via `#a%20b'.
  (with-temp-buffer
    (insert "{id=\"a%20b\"}\nPara\n\n[a](#a%20b)\n")
    (djot-mode)
    (should-not (djot--lint-collect))
    (goto-char 21)
    (should (= (djot--link-at-point) 14))
    (should (equal (djot--eldoc-function) "#a%20b -> Para"))
    (should (equal (djot--xref-references "#a%20b") '(20))))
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
      (should-not (member "#ghost" urls)))))

(ert-deftest djot-mode-test-ra4-xref-explicit-anchor-ownership ()
  "Verify explicit anchor ownership on blocks, spans, comments, and empty IDs."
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
  ;; L4: bare word + comment `{#id}' ownership.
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
    (should-not (xref-backend-identifier-at-point 'djot))))

(ert-deftest djot-mode-test-ra4-unresolved-override-and-image-alt-refs ()
  "Verify unresolved attribute overrides and image alt/ref exclusion."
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
  ;; M9: image alt inner links yield no lint or xref-reference positives.
  (with-temp-buffer
    (insert "![alt [x](#bad) <https://a.ex>{href=\"#bad\"} "
            "[y][missing]](img.png)\n[![img][missing]](u)\n")
    (djot-mode)
    (should (equal (mapcar #'cl-third (djot--lint-collect))
                   '("Undefined image reference")))
    (should-not (djot--xref-references "#bad")))
  ;; L2+L3: autolink attr Eldoc/link and image `#` vs image ref `[p]'.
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
      (should (= (djot--link-at-point) p-def)))))

(ert-deftest djot-mode-test-ra4-eldoc-footnotes-and-edge-fragments ()
  "Verify Eldoc image refs, container-scoped footnotes, and edge fragments."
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
      (should (equal (djot--eldoc-function) "[^a]: hi there")))))

(ert-deftest djot-mode-test-ra4-capf-context-and-delimiter-guards ()
  "Verify CAPF mid-line/fence/URL/delimiter guards and narrowed annotations."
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
  ;; M14-M16 + L7-L9: CAPF fence/URL/autolink/unmatched guards & space IDs.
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
    (goto-char (point-max))
    (let ((capf (djot--completion-at-point)))
      (should (equal (buffer-substring-no-properties
                      (nth 0 capf) (nth 1 capf))
                     "a "))
      (should (member "a b" (nth 2 capf))))))

(ert-deftest djot-mode-test-ra4-lint-report-lifecycle-and-guards ()
  "Verify `djot-lint' narrowing, mode-switch guard, and report re-adoption."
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
          (when (buffer-live-p b) (kill-buffer b))))))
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

(ert-deftest djot-mode-test-nav-cross-file-fn-and-empty-frag ()
  "Verify cross-file `#fn<N>'/`#fnref<N>' and empty-fragment local targets."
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
      (ignore-errors (delete-directory root t)))))

(ert-deftest djot-mode-test-nav-encoded-and-wrapped-fn-targets ()
  "Verify percent-encoded and line-wrapped `#fn<N>'/`#fnref<N>' targets."
  ;; Percent-encoded and line-wrapped `#fn<N>' / `#fnref<N>' targets.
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
        (should (> (plist-get info :anchor-pos) pos))))))

(ert-deftest djot-mode-test-lint-report-clone ()
  "Verify cloned `*Djot Lint*' report refreshes and jumps to source."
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
        (when (buffer-live-p src) (kill-buffer src))))))

(ert-deftest djot-mode-test-attributed-defs-and-escaped-eldoc ()
  "Verify Xref and Eldoc alignment on attributed defs and escaped notes."
  (with-temp-buffer
    (insert "Use [guide][] and [^1] and [^a\\]b].\n\n"
            "{k=\"a\n [fake]: b\"}\n[guide]: https://example.org/guide\n\n"
            "{.note}\n[^1]: Attributed footnote\n\n"
            "[^a\\]b]: Escaped bracket body\n")
    (djot-mode)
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
    (goto-char (point-min))
    (search-forward "[^a\\]b].")
    (goto-char (1+ (match-beginning 0)))
    (should (equal (djot--eldoc-function)
                   "[^a\\]b]: Escaped bracket body"))))

(ert-deftest djot-mode-test-r1-nav-p0-fixes ()
  "Verify R1.5a P0 fixes for `djot-mode-nav'."
  ;; A-L2a-1 & A-L2a-5: match-data and case-fold-search safety.
  (let ((case-fold-search t))
    (string-match "foo" "foo")
    (let ((md (match-data)))
      (should (equal (caar (djot--autolink-trailing-attrs
                            "<https://a.org>{title=\"ſ\"}" 15))
                     '("title" . "ſ")))
      (should (equal (car (djot--link-extract-suffix
                           'link "[a](x)" 0 6 1 2))
                     'inline))
      (should (equal (djot--eldoc-trim "a  b") "a b"))
      (should (equal (match-data) md)))
    (let ((tmp (make-temp-file "djot-r1-xref-" nil ".dj" "# Anchor\n")))
      (unwind-protect
          (with-temp-buffer
            (insert "[doc](" (file-name-nondirectory tmp) "#Anchor)\n")
            (setq buffer-file-name
                  (expand-file-name "main.dj" (file-name-directory tmp)))
            (djot-mode)
            (string-match "bar" "bar")
            (let ((md (match-data)))
              (should (= (length (djot--xref-resolve-file
                                  (concat (file-name-nondirectory tmp)
                                          "#Anchor")))
                         1))
              (should (string= (djot--xref-summary (current-buffer) 1)
                               (string-trim (buffer-string))))
              (should (equal (match-data) md)))
            (setq buffer-file-name nil))
        (delete-file tmp))))
  ;; A-L2a-2: raw %-encoded explicit anchors in xref defs & refs.
  (with-temp-buffer
    (insert "{id=\"a%20b\"}\n# H\n\n[a](#a%20b)\n[b](#a%2520b)\n")
    (djot-mode)
    (goto-char 22)
    (let* ((id (xref-backend-identifier-at-point 'djot))
           (defs (xref-backend-definitions 'djot id))
           (refs (xref-backend-references 'djot id)))
      (should (= (length defs) 1))
      (should (= (marker-position (xref-location-marker
                                   (xref-item-location (car defs))))
                 14))
      (should (= (length refs) 2))))
  ;; A-L2a-3: inline image #fragment never resolves as heading anchor.
  (with-temp-buffer
    (insert "# Sec\n\n![pic](#Sec)\n")
    (djot-mode)
    (goto-char 10)
    (let ((id (xref-backend-identifier-at-point 'djot)))
      (should (eq (get-text-property 0 'djot--xref-kind id) 'image-inline))
      (should-not (xref-backend-definitions 'djot id))
      (should (= (length (xref-backend-references 'djot id)) 1))))
  ;; A-L2a-4: narrowed mid-fence CAPF returns nil without error.
  (with-temp-buffer
    (insert "```el\nhello\n```\n")
    (djot-mode)
    (save-restriction
      (narrow-to-region 7 (point-max))
      (goto-char 9)
      (should-not (djot--completion-at-point)))))

(provide 'djot-mode-nav-tests)
;;; djot-mode-nav-tests.el ends here
