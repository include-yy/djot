;;; djot-mode-tests.el --- Djot editing tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:

(require 'ert)
(require 'djot-mode)
(require 'djot-html)
(require 'outline)
(require 'xref)

(defvar add-log-current-defun-function)
(defvar which-func-functions)
(defvar eldoc-documentation-functions)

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

(ert-deftest djot-mode-test-r1-base-and-image-p0-fixes ()
  "Verify R1.5a P0 fixes for `djot-mode-base' and `djot-mode' images."
  ;; A-L0-1: attributed footnote indent steps and comment wrapping.
  (with-temp-buffer
    (insert "See[^1].\n\n{.a}\n   [^1]: body\n\n    p1\n    p2\n")
    (djot-mode)
    (search-backward "p1")
    (let ((p1 (point)))
      (should (equal (djot--container-attr-steps (djot-source-path-at-point))
                     '(4)))
      (let ((transient-mark-mode t))
        (goto-char p1)
        (push-mark (point-max) t t)
        (djot-insert-structure-template "comment")
        (let ((html (djot-render-html (buffer-string))))
          (should (string-search "<p>body<a " html))
          (should-not (string-search "{%" html))))))
  ;; A-L0-2: case-fold-search t safety on link close & unused-note parser.
  (with-temp-buffer
    (insert "x\n\n[^n]: See ſ [a](x) ſ\n")
    (djot-mode)
    (let ((case-fold-search t)
          (hits nil))
      (should (= (djot--link-close-delim-pos 18 22) 21))
      (let* ((p (djot--edit-parser (point-min) (point-max)))
             (obs (djot--make-observer
                   nil nil nil
                   (lambda (_ _ _ _ c) (push c hits)))))
        (djot--navigation-unused-notes p obs)
        (should hits))))
  ;; A-L4-1: unshadowed footnote images do 0 full scans; genuine fallbacks 1.
  (with-temp-buffer
    (insert "x[^1]\n\n[^1]: ![a](a.png)\n")
    (djot-mode)
    (djot--defs-snapshot)
    (let ((cnt 0)
          (links-cell (cons nil nil))
          (doc-cell (cons nil nil))
          (orig (symbol-function 'djot--scan-document)))
      (cl-letf (((symbol-function 'djot--scan-document)
                 (lambda (&rest args)
                   (setq cnt (1+ cnt))
                   (apply orig args))))
        (dolist (row (djot--image-collect-rows (point-min) (point-max)))
          (should (equal (djot--image-extract-target
                          (nth 0 row) (nth 1 row) (nth 2 row)
                          links-cell doc-cell (nth 3 row))
                         "a.png")))
        (should (= cnt 0)))))
  (with-temp-buffer
    (insert "x[^1] y[^2]\n\n[^1]: ![a](a.png)\n\n[^2]: ![b](b.png)\n")
    (djot-mode)
    (djot--defs-snapshot)
    (let ((cnt 0)
          (links-cell (cons nil nil))
          (doc-cell (cons nil nil))
          (orig (symbol-function 'djot--scan-document))
          got)
      (cl-letf (((symbol-function 'djot--image-block-targets)
                 (lambda (&rest _) 'fallback))
                ((symbol-function 'djot--scan-document)
                 (lambda (&rest args)
                   (setq cnt (1+ cnt))
                   (apply orig args))))
        (dolist (row (djot--image-collect-rows (point-min) (point-max)))
          (push (djot--image-extract-target
                 (nth 0 row) (nth 1 row) (nth 2 row)
                 links-cell doc-cell (nth 3 row))
                got))
        (should (equal (nreverse got) '("a.png" "b.png")))
        (should (= cnt 1)))))
  ;; A-L4-2: narrowed image prior-brace replay suppression.
  (with-temp-buffer
    (insert "{foo=\" ![a](a.png){src=\"b.png\"}\n")
    (djot-mode)
    (save-restriction
      (narrow-to-region 8 (point-max))
      (let* ((rows (djot--image-collect-rows (point-min) (point-max)))
             (row (car rows)))
        (should (= (length rows) 1))
        (should (equal (djot--image-extract-target
                        (nth 0 row) (nth 1 row) (nth 2 row)
                        (cons nil nil) (cons nil nil) (nth 3 row))
                       "a.png")))))
  ;; A-L4-3: clone-buffer pending markers detection vs empty reusable marker.
  (let ((b1 (generate-new-buffer "Djot r1 clean clone"))
        (b2 (generate-new-buffer "Djot r1 active clone"))
        c1 c2)
    (unwind-protect
        (cl-letf (((symbol-function 'djot--image-graphic-p) (lambda () t))
                  ((symbol-function 'run-with-idle-timer)
                   (lambda (&rest _) 'fake-timer)))
          (with-current-buffer b1
            (djot-mode)
            (setq djot--inline-images-active t
                  djot--image-pending-beg (let ((m (make-marker)))
                                            (set-marker m nil) m))
            (setq c1 (clone-buffer "Djot r1 clean clone-2"))
            (with-current-buffer c1
              (should-not djot--image-pending-full)
              (should-not djot--image-refresh-timer)))
          (with-current-buffer b2
            (insert "![a](a.png)\n")
            (djot-mode)
            (setq djot--inline-images-active t
                  djot--image-pending-beg (copy-marker 1)
                  djot--image-pending-end (copy-marker 5))
            (setq c2 (clone-buffer "Djot r1 active clone-2"))
            (with-current-buffer c2
              (should djot--image-pending-full)
              (should (eq djot--image-refresh-timer 'fake-timer)))))
      (dolist (b (list c2 c1 b2 b1))
        (when (buffer-live-p b) (kill-buffer b))))))

(provide 'djot-mode-tests)
;;; djot-mode-tests.el ends here
