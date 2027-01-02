;;; djot-package.el --- Offline package checks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run by test/release.py in separate batch processes outside the checkout.

;;; Code:

(require 'package)
(require 'ert)

;; Let the installed autoloads resolve these functions at run time.
(declare-function djot-render-html "djot-html" (source &optional options))
(declare-function djot-export-html "djot-html" (source &optional options))
(declare-function djot-parser-create "djot" (str))
(declare-function djot-parser-next "djot" (parser))
(declare-function djot-parse "djot" (str))
(declare-function djot-incremental-mode "djot-incremental" (&optional arg))
(declare-function djot-block-at-point "djot-incremental" ())
(declare-function djot-source-path-at-point "djot-incremental" ())
(declare-function djot-buffer-events "djot-incremental" ())
(defvar imenu-create-index-function)
(defvar djot-html-options)
(declare-function outline-hide-subtree "outline" (&optional event))
(declare-function outline-show-subtree "outline" (&optional event))
(declare-function djot-mode "djot-mode" ())
(declare-function djot-follow-link "djot-mode-nav" ())
(declare-function djot-promote-heading "djot-mode-outline" (&optional subtree))
(declare-function djot-demote-heading "djot-mode-outline" (&optional subtree))
(declare-function djot-lint "djot-mode-nav" ())

(defun djot-package-describe ()
  "Write the package descriptor from the core library's headers."
  (with-temp-buffer
    (insert-file-contents "djot.el")
    (let* ((desc (package-buffer-info))
           (extras (package-desc-extras desc))
           (coding-system-for-write 'utf-8-unix))
      (should (equal (package-desc-full-name desc) (getenv "DJOT_PACKAGE")))
      (should (equal (package-desc-reqs desc) '((emacs (30 1)))))
      (should (equal (package-desc-summary desc) "Pull parser for Djot"))
      (should (equal (alist-get :url extras)
                     "https://github.com/include-yy/djot"))
      (should (equal (alist-get :keywords extras)
                     '("hypermedia" "markup" "text" "tools")))
      (should (equal (alist-get :maintainer extras)
                     '("include-yy" . "yy@egh0bww1.com")))
      (package-generate-description-file desc "djot-pkg.el"))))

(defun djot-package-initialize ()
  "Use only the temporary installation and disable archive access."
  (setq user-emacs-directory default-directory
        custom-file (expand-file-name "custom.el")
        package-user-dir (expand-file-name "elpa")
        package-directory-list nil
        package-archives nil
        native-comp-jit-compilation nil
        package-native-compile nil)
  (package-initialize))

(defun djot-package-install ()
  "Install the candidate tar into an empty package directory."
  (djot-package-initialize)
  (should-not (locate-library "djot"))
  (package-install-file (pop command-line-args-left)))

(defun djot-package--activate ()
  "Check that activating the installed copy loads no Djot modules."
  (djot-package-initialize)
  (let ((dir (expand-file-name (getenv "DJOT_PACKAGE") package-user-dir)))
    (dolist (module '(djot djot-html djot-incremental djot-mode-base
                           djot-mode-outline djot-mode-nav djot-mode-edit
                           djot-mode-blocks djot-mode))
      (let ((lib (symbol-name module)))
        (should-not (featurep module))
        (should (file-equal-p (locate-library lib)
                              (expand-file-name (concat lib ".elc") dir)))))
    (should (file-exists-p (expand-file-name "LICENSE" dir)))))

(defconst djot-package--html-entries
  '(djot-render-html djot-render-buffer djot-render-region djot-render-file
    djot-export-html djot-export djot-export-file))

(defun djot-package--check-html-keys ()
  "Check lazy HTML commands in a Djot buffer before the first render."
  (should-not (featurep 'djot-html))
  (dolist (binding '(("C-c C-v" . djot-render-buffer)
                     ("C-c C-e" . djot-export)))
    (let* ((command (key-binding (kbd (car binding))))
           (definition (symbol-function command)))
      (should (eq command (cdr binding)))
      (should (commandp command))
      (should (autoloadp definition))
      (should (equal (cadr definition) "djot-html")))))

(defun djot-package-check-source ()
  "Check a source checkout without package activation or generated autoloads."
  (require 'djot)
  (should (equal (djot-parse "Hi") '((start paragraph nil nil) (str "Hi")
                                     (end paragraph))))
  (should-not (featurep 'djot-incremental))
  (dolist (fn djot-package--html-entries)
    (should-not (fboundp fn)))
  (require 'djot-mode)
  (let ((dir (make-temp-file "djot-pkg-src-" t)))
    (unwind-protect
        (with-temp-buffer
          (djot-mode)
          (insert "Hi :ok:")
          (djot-package--check-html-keys)
          (dolist (fn djot-package--html-entries)
            (unless (memq fn '(djot-render-buffer djot-export))
              (should-not (fboundp fn))))
          ;; Pre-load global options apply on the first lazy command call.
          (setq djot-html-options
                (list :symbol-handler (lambda (s) (and (equal s "ok") "OK"))
                      :lang "zh-CN"))
          (let ((preview (call-interactively (key-binding (kbd "C-c C-v"))))
                (out (expand-file-name "out.html" dir)))
            (unwind-protect
                (progn
                  (with-current-buffer preview
                    (should (equal (buffer-string) "<p>Hi OK</p>\n")))
                  (funcall (key-binding (kbd "C-c C-e")) out)
                  (with-temp-buffer
                    (insert-file-contents out)
                    (should (string-search "<html lang=\"zh-CN\">\n"
                                           (buffer-string)))
                    (should (string-search "<p>Hi OK</p>\n" (buffer-string)))))
              (kill-buffer preview))))
      (setq djot-html-options nil)
      (delete-directory dir t)))
  (should (featurep 'djot-html)))

(defun djot-package-check ()
  "Verify the installed core and buffer APIs without loading the mode."
  (djot-package--activate)
  (dolist (group `(("djot" djot-parse djot-parser-create djot-parser-next)
                   ("djot-html" ,@djot-package--html-entries)
                   ("djot-incremental" djot-incremental-mode djot-buffer-events
                    djot-block-at-point djot-source-path-at-point)
                   ("djot-mode" djot-mode)))
    (dolist (fn (cdr group))
      (let ((definition (symbol-function fn)))
        (should (autoloadp definition))
        (should (equal (cadr definition) (car group))))))
  ;; Global options configured before autoload apply on first HTML call.
  (unwind-protect
      (progn
        (setq djot-html-options (list :symbol-handler #'upcase))
        (should (equal (djot-render-html "Hi :wave:!")
                       "<p>Hi WAVE!</p>\n"))
        (should (equal (djot-render-html "Hi :wave:!" '(:symbol-handler nil))
                       "<p>Hi :wave:!</p>\n")))
    (setq djot-html-options nil))
  (should (equal (djot-render-html "Hi :wave:!"
                                   (list :symbol-handler #'upcase))
                 "<p>Hi WAVE!</p>\n"))
  (should (equal (djot-render-html "Hello *world*!")
                 "<p>Hello <strong>world</strong>!</p>\n"))
  (should (string-search "<title>Hi</title>"
                         (djot-export-html "# Hi\n\nBody.\n")))
  (should (equal (djot-render-html (djot-parse "Hello *world*!"))
                 "<p>Hello <strong>world</strong>!</p>\n"))
  (let ((parser (djot-parser-create "One\n\nTwo")))
    (dotimes (_ 3) (djot-parser-next parser))
    (should (equal (djot-render-html parser) "<p>Two</p>\n"))
    (should-not (djot-parser-next parser)))
  (should (equal (should-error (djot-parser-create nil)
                               :type 'wrong-type-argument)
                 '(wrong-type-argument stringp nil)))
  (should (equal (should-error (djot-parse 42)
                               :type 'wrong-type-argument)
                 '(wrong-type-argument stringp 42)))
  (should (equal (should-error (djot-parser-next "not-a-parser")
                               :type 'wrong-type-argument)
                 '(wrong-type-argument djot-parser-p "not-a-parser")))
  (should-not (fboundp 'djot-events-to-html))
  (should (featurep 'djot))
  (should (featurep 'djot-html))
  (should-not (featurep 'djot-incremental))
  (should-not (featurep 'djot-mode))
  (with-temp-buffer
    (insert "# A\n\nBody\n")
    (goto-char 6)
    (djot-incremental-mode 1)
    (should (equal (djot-block-at-point) '(:type paragraph :beg 6 :end 11)))
    (should (equal (djot-source-path-at-point) (list (djot-block-at-point))))
    (let ((before (djot-buffer-events)))
      (insert "New ")
      (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
      (should (equal before (djot-parse "# A\n\nBody\n")))))
  (should (featurep 'djot-incremental))
  (should-not (featurep 'djot-mode)))

(defun djot-package-check-mode ()
  "Visit a Djot file before any parser or editing call can load a module."
  (djot-package--activate)
  (dolist (file '("example.dj" "example.djot"))
    (let ((buffer (find-file-noselect file)))
      (unwind-protect
          (with-current-buffer buffer
            (should (eq major-mode 'djot-mode))
            (djot-package--check-html-keys)
            (should (featurep 'djot))
            (should (featurep 'djot-incremental))
            (should (featurep 'djot-mode-base))
            (should (featurep 'djot-mode-outline))
            (should (featurep 'djot-mode-nav))
            (should (featurep 'djot-mode-edit))
            (should (featurep 'djot-mode-blocks))
            (should (featurep 'djot-mode))
            (should (stringp (documentation 'djot-render-buffer)))
            (should (stringp (documentation 'djot-export)))
            (should (bound-and-true-p djot-incremental-mode))
            (should (commandp 'djot-mark-block))
            (should (commandp 'djot-narrow-to-block))
            (should (commandp 'djot-follow-link))
            (should (commandp 'djot-promote-heading))
            (should (commandp 'djot-demote-heading))
            (insert "# Title\n\n`code`\n")
            (let ((index (funcall imenu-create-index-function)))
              (should (= (length index) 1))
              (should (equal (caar index) "Title"))
              (should (markerp (cdar index)))
              (should (= (cdar index) 1)))
            (font-lock-ensure)
            (should (eq (get-text-property 3 'face) 'djot-heading-1))
            (should (eq (get-text-property 11 'face) 'djot-code))
            (goto-char 1)
            (outline-minor-mode 1)
            (outline-hide-subtree)
            (should (invisible-p 11))
            (outline-show-subtree)
            (should-not (invisible-p 11))
            (goto-char (point-max))
            (insert "\n[back](#Title)")
            (backward-char)
            (call-interactively #'djot-follow-link)
            (should (= 1 (point)))
            (call-interactively #'djot-demote-heading)
            (should (looking-at "## Title"))
            (call-interactively #'djot-promote-heading)
            (should (looking-at "# Title"))
            (goto-char (point-max))
            (insert "\n\nMissing [^note]")
            (save-current-buffer
              (save-window-excursion
                (let ((report (call-interactively #'djot-lint)))
                  (unwind-protect
                      (should (looking-at "[0-9]+:9  Undefined footnote"))
                    (kill-buffer report)))))
            (set-buffer-modified-p nil))
        (kill-buffer buffer))))
  ;; Cold-start `C-c C-e' triggers `djot-html' autoload and global options.
  (should-not (featurep 'djot-html))
  (let ((dir (make-temp-file "djot-pkg-exp-" t)))
    (unwind-protect
        (with-temp-buffer
          (djot-mode)
          (insert "Hi :ok:")
          (setq djot-html-options
                (list :symbol-handler (lambda (s) (and (equal s "ok") "OK"))
                      :lang "en"))
          (let ((out (expand-file-name "cold.html" dir)))
            (funcall (key-binding (kbd "C-c C-e")) out)
            (with-temp-buffer
              (insert-file-contents out)
              (should (string-search "<html lang=\"en\">\n" (buffer-string)))
              (should (string-search "<p>Hi OK</p>\n" (buffer-string))))))
      (setq djot-html-options nil)
      (delete-directory dir t)))
  (should (featurep 'djot-html))
  (message "Emacs %s verified %s" emacs-version (getenv "DJOT_PACKAGE")))

;;; djot-package.el ends here
