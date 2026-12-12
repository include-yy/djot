;;; djot-mode-tests.el --- Djot editing tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Code:

(require 'ert)
(require 'djot-mode)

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
            (should-not djot--edit-owner))
        (should-not (derived-mode-p 'djot-mode))))))

(ert-deftest djot-mode-test-commands ()
  "Keep block commands local and inherit ordinary text editing."
  (dolist (fn '(djot-mode djot-mark-block djot-narrow-to-block))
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
    (should (eq (key-binding (kbd "C-c C-n")) #'djot-narrow-to-block))
    (should (eq (key-binding (kbd "C-c C-p")) #'djot-render-buffer))))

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
  (should-not (or djot--edit-owner djot--edit-damage
                  djot--edit-blocks djot--edit-paths
                  djot--edit-groups
                  djot--edit-index djot--edit-context djot--edit-tick
                  djot--edit-result djot--edit-dirty djot--edit-pending)))

(ert-deftest djot-mode-test-switch ()
  "Build lazily, then leave the mode without affecting existing snapshots."
  (with-temp-buffer
    (insert "one")
    (djot-mode)
    (insert " two")
    (should-not djot--edit-index)
    (djot-mark-block)
    (should (eq djot--edit-owner (current-buffer)))
    (djot--edit-take-damage)
    (should-not djot--edit-paths)
    (djot-source-path-at-point)
    (should djot--edit-paths)
    (let ((snapshot (djot-buffer-events)))
      (insert "new ")
      (text-mode)
      (djot-mode-test--check-cleanup)
      (should-not (memq #'djot--mode-cleanup change-major-mode-hook))
      (should-not (memq #'djot--mode-cleanup kill-buffer-hook))
      (should (equal snapshot (djot-parse "one two")))
      (djot-mode)
      (should-not djot--edit-index)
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
          (should djot--edit-blocks)
          (djot--edit-take-damage)
          (djot-source-path-at-point)
          (should djot--edit-paths)
          (add-hook 'kill-buffer-hook
                    (lambda ()
                      (djot-mode-test--check-cleanup)
                      (setq checked t))
                    90 t))
      (kill-buffer buffer))
    (should checked)))

;;; djot-mode-tests.el ends here
