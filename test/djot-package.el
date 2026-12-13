;;; djot-package.el --- Offline package checks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run by test/release.py in separate batch processes outside the checkout.

;;; Code:

(require 'package)
(require 'ert)

;; Let the installed autoloads resolve these functions at run time.
(declare-function djot-render-html "djot" (str))
(declare-function djot-parser-create "djot" (str))
(declare-function djot-parser-next "djot" (parser))
(declare-function djot-events-to-html "djot" (events))
(declare-function djot-parse "djot" (str))
(declare-function djot-incremental-mode "djot-incremental" (&optional arg))
(declare-function djot-block-at-point "djot-incremental" ())
(declare-function djot-source-path-at-point "djot-incremental" ())
(declare-function djot-buffer-events "djot-incremental" ())
(defvar imenu-create-index-function)

(defun djot-package-describe ()
  "Write the package descriptor from the core library's headers."
  (with-temp-buffer
    (insert-file-contents "djot.el")
    (let ((desc (package-buffer-info))
          (coding-system-for-write 'utf-8-unix))
      (should (equal (package-desc-full-name desc) (getenv "DJOT_PACKAGE")))
      (should (equal (package-desc-reqs desc) '((emacs (30 1)))))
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

(defun djot-package-check ()
  "Verify autoloads and examples in a new process using the installed copy."
  (djot-package-initialize)
  (let ((dir (expand-file-name (getenv "DJOT_PACKAGE") package-user-dir)))
    (dolist (lib '("djot" "djot-incremental" "djot-mode"))
      (should (file-equal-p (locate-library lib)
                            (expand-file-name (concat lib ".elc") dir))))
    (should (file-exists-p (expand-file-name "LICENSE" dir))))
  (dolist (fn '(djot-parse djot-parser-create djot-parser-next
                djot-events-to-html djot-render-html djot-render-buffer
                djot-render-region djot-render-file djot-incremental-mode
                djot-buffer-events djot-block-at-point djot-source-path-at-point
                djot-mode))
    (should (autoloadp (symbol-function fn))))
  (should (equal (djot-render-html "Hello *world*!")
                 "<p>Hello <strong>world</strong>!</p>\n"))
  (should-not (featurep 'djot-incremental))
  (let ((parser (djot-parser-create "One\n\nTwo")))
    (dotimes (_ 3) (djot-parser-next parser))
    (should (equal (djot-events-to-html parser) "<p>Two</p>\n"))
    (should-not (djot-parser-next parser)))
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
  (should-not (featurep 'djot-mode))
  (dolist (file '("example.dj" "example.djot"))
    (let ((buffer (find-file-noselect file)))
      (unwind-protect
          (with-current-buffer buffer
            (should (eq major-mode 'djot-mode))
            (should (bound-and-true-p djot-incremental-mode))
            (insert "# Title\n\n`code`\n")
            (should (equal (funcall imenu-create-index-function)
                           '(("Title" . 1))))
            (font-lock-ensure)
            (should (eq (get-text-property 3 'face) 'djot-heading))
            (should (eq (get-text-property 11 'face) 'djot-code))
            (set-buffer-modified-p nil))
        (kill-buffer buffer))))
  (message "Emacs %s verified %s" emacs-version (getenv "DJOT_PACKAGE")))

;;; djot-package.el ends here
