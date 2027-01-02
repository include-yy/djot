;;; djot-mode-outline-tests.el --- Outline tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'subr-x)
(require 'imenu)
(require 'outline)
(require 'djot-mode-tests)

(defvar add-log-current-defun-function)
(defvar which-func-functions)
(declare-function add-log-current-defun "add-log" ())
(declare-function which-function "which-func" ())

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
        (should (equal (buffer-string) (car case))))))
  ;; Moving a subtree ending in an orphan attribute keeps a blank separator
  ;; so it never attaches to the following heading.
  (with-temp-buffer
    (insert "# A\n\n---\n# B\n\n{.orphan}\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "# B")
    (beginning-of-line)
    (djot-move-subtree-up)
    (should (equal (buffer-string) "# B\n\n{.orphan}\n\n# A\n\n---\n"))
    (should-not (string-search "orphan" (djot-render-html (buffer-string))))))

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

(ert-deftest djot-mode-test-imenu-markers-and-scaling ()
  "Verify Imenu limits, marker cleanup, jump reveal, and O(N) stem scaling."
  ;; Imenu: non-numeric `imenu-max-item-length', auto-rescan marker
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
  ;; M3 & M4: Imenu cleanup handles deep trees & colliding stems in O(N).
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
  ;; L1 & L2: marker detachment on `imenu-use-markers' nil and refresh parity.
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
        (should (equal imenu--index-alist expected))))))

(ert-deftest djot-mode-test-outline-breadcrumbs-and-motion ()
  "Verify breadcrumbs, goto candidates, field prompts, and heading motion."
  ;; Breadcrumbs at indented heading BOL / leading attrs & Outline narrowing.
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
  ;; `djot-goto' duplicate suffix collision.
  (with-temp-buffer
    (insert "# Same\n\n# Same (2)\n\n# Same\n")
    (djot-mode)
    (should (equal (djot--goto-candidates)
                   '(("# Same" . 1)
                     ("# Same (2)" . 9)
                     ("# Same (3)" . 21)))))
  ;; L3: `'field' property on leading whitespace & L8 same-level overshoot.
  (with-temp-buffer
    (insert (propertize "  " 'field 'prompt 'rear-nonsticky t)
            "## H2\n\nbody\n")
    (djot-mode)
    (outline-minor-mode 1)
    (goto-char 1)
    (should (equal (djot--outline-prefixes) [[1 3 5]]))
    (should (outline-on-heading-p t)))
  (with-temp-buffer
    (insert "# A\n\n# B\n")
    (djot-mode)
    (goto-char 1)
    (should-error (djot-forward-heading-same-level 2) :type 'user-error)
    (should (= (point) 6))))

(ert-deftest djot-mode-test-outline-coexistence-and-clear ()
  "Verify `outline-minor-mode' coexistence, button sync, and clear edges."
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
  ;; M7, M8, L4: Outline button sync, single clear call, overlap & match.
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
        (should-not (djot--outline-overlays-in (point-min) (point-max)))))))

(ert-deftest djot-mode-test-folding-global-and-narrow-edges ()
  "Verify global fold cycling, CRLF openers, inner cycle, and narrowing."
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
  ;; M9, L5, L6: container narrowing global fold, inner cycle, mid-CRLF trim.
  (with-temp-buffer
    (insert "::: outer\n\n```py\nx\ny\n```\n\n> q1\n> q2\n\n:::\n")
    (djot-mode)
    (narrow-to-region 12 37)
    (djot-global-cycle)
    (should (= (length (djot--fold-overlays-in (point-min) (point-max))) 2)))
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
      (should (= (overlay-end ov) 11)))))

(ert-deftest djot-mode-test-fold-crlf-empty-openers ()
  "Bind TAB to `djot-cycle' on CRLF empty heading, quote, and list openers."
  (dolist (txt '("#\r\n\r\nBody\r\n" ">\r\n> Body\r\n" "-\r\n\r\n  Body\r\n"))
    (with-temp-buffer
      (djot-mode)
      (insert txt)
      (goto-char 1)
      (should (eq (key-binding (kbd "TAB")) #'djot-cycle)))))

(ert-deftest djot-mode-test-folding-attributed-blocks ()
  "Fold attributed quotes and keep div openers visible after multiline attrs."
  (with-temp-buffer
    (insert "{.callout}\n> quote one\n> quote two\n")
    (djot-mode)
    (goto-char (point-min))
    (search-forward "> quote one")
    (goto-char (match-beginning 0))
    (let ((inhibit-message t)
          (first-eol (line-end-position)))
      (djot-cycle)
      (let ((ovs (djot--fold-overlays-in (point-min) (point-max) 'block)))
        (should (= (length ovs) 1))
        (should (= (overlay-start (car ovs)) first-eol)))))
  ;; Heading-less `S-TAB' keeps opener visible after multiline block attrs.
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

(ert-deftest djot-mode-test-heading-level-fold-reveal ()
  "Reveal native and outline folds when promoting or demoting headings."
  ;; Demoting from `{.cls}' or with a leading separator insert reveals folds.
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
                                             (match-beginning 0)))))
  ;; M2: Promoting/demoting last child reveals enclosing parent fold.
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
          (should-not (invisible-p (point))))))))

(ert-deftest djot-mode-test-move-subtree-eof-and-guards ()
  "Clamp CRLF point and reject unsafe EOF whitespace or read-only moves."
  (with-temp-buffer
    (insert "# A\r\n\r\n# B\n\n# C\n")
    (djot-mode)
    (goto-char 1)
    (end-of-line)
    (djot-move-subtree-down)
    (should (equal (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))
                   "# A")))
  ;; H1: Subtree move rejects unterminated EOF whitespace after containers.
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
  ;; L7: `text-read-only' failure preserves fold overlays & global state.
  (with-temp-buffer
    (insert "# A\n\nbodyA\n\n# B\n\nbodyB\n")
    (djot-mode)
    (goto-char 1)
    (djot-global-cycle)
    (put-text-property 6 10 'read-only t)
    (should-error (djot-move-subtree-down) :type 'text-read-only)
    (should (= (length (djot--fold-overlays-in (point-min) (point-max))) 2))
    (should (eq djot--fold-global-state 'overview))))

(ert-deftest djot-mode-test-insert-heading-edges ()
  "Handle leading whitespace, folds, narrowing, containers, and CRLF inserts."
  ;; Leading blank lines, whitespace-only buffer, multiline heading M-RET.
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
  ;; H2: Narrowed C-RET / folded M-RET rejects incomplete restrictions,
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
  ;; M1: C-RET rejects unclosed blocks & drops indent after list/footnote.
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
  ;; M5 & M6: C-RET / M-RET fold preservation & CRLF line endings.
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
      (should-not (string-match-p "\\(?:\\`\\|[^\r]\\)\n" (buffer-string))))))

(ert-deftest djot-mode-test-r1-outline-p0-fixes ()
  "Verify R1.5a P0 fixes for `djot-mode-outline'."
  ;; A-L1-1: `djot--separate-heading-p' preserves match-data & case-fold.
  (let ((case-fold-search t))
    (string-match "abc" "abc")
    (let ((md (match-data)))
      (should (djot--separate-heading-p "para\n\n" "" "# H\n"))
      (should (equal (match-data) md))))
  ;; A-L1-2: narrowed attributed block folds cleanly inside restriction.
  (with-temp-buffer
    (insert "# H\n\n{.note}\n```elisp\n(+ 1 2)\n```\n")
    (djot-mode)
    (save-restriction
      (narrow-to-region 6 (point-max))
      (goto-char 14)
      (djot-cycle)
      (should (djot--fold-at-eol 22 'block))
      (djot-cycle)
      (djot-global-cycle)
      (should (eq djot--fold-global-state 'overview))
      (should (djot--fold-at-eol 22 'block))))
  ;; A-L1-3: failed read-only insert preserves fold, state, and point;
  ;; valid insert keeps subtree fold closed while exposing new heading.
  (with-temp-buffer
    (insert "# H\n\nbody\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (setq djot--fold-global-state 'overview)
    (put-text-property 6 11 'read-only t)
    (goto-char 2)
    (should-error (djot-insert-heading-respect-content) :type 'text-read-only)
    (should (= (point) 2))
    (should (eq djot--fold-global-state 'overview))
    (should (djot--fold-at-eol 4 'heading)))
  (with-temp-buffer
    (insert "# H\n\nbody\n\nmore\n")
    (djot-mode)
    (goto-char 1)
    (djot-cycle)
    (goto-char 2)
    (djot-insert-heading-respect-content)
    (insert "Next")
    (should-not (invisible-p (point)))
    (should (invisible-p 6)))
  ;; A-L1-4: read-only move-subtree point, isearch open state, imenu len 0/-1.
  (with-temp-buffer
    (insert "# A\n\na\n\n# B\n\nb\n")
    (djot-mode)
    (put-text-property 1 16 'read-only t)
    (goto-char 11)
    (should-error (djot-move-subtree-up) :type 'text-read-only)
    (should (= (point) 11)))
  (with-temp-buffer
    (insert "# H\n\nbody\n")
    (djot-mode)
    (djot-global-cycle)
    (let ((ov (djot--fold-at-eol 4 'heading)))
      (should ov)
      (djot--fold-isearch-open ov)
      (should-not djot--fold-global-state))
    (imenu--make-index-alist)
    (dolist (lim '(0 -1))
      (let ((imenu-max-item-length lim))
        (djot--imenu-refresh-if-active)
        (should imenu--index-alist)))))

(provide 'djot-mode-outline-tests)
;;; djot-mode-outline-tests.el ends here
