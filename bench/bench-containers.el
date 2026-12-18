;;; bench-containers.el --- Container edits -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run via containers.py.  Only the whole-block control changes the
;; granularity of source lookup, after the ordinary event refresh.

;;; Code:

(require 'djot-mode)
(declare-function djot-commands--replay "bench-commands"
                  (name sample steps &optional schedule))
(declare-function djot-commands--warm "bench-commands" ())
(declare-function djot-commands--paint "bench-commands" ())
(declare-function djot-commands--check "bench-commands" (snapshot saved))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))

(defun djot-containers-replay ()
  "Check edits and their undo against independent full reads."
  (let ((inhibit-message t))
    (dolist (case '(("tight" "- First\n- Other ^word here\n- Last" "x")
                    ("loose" "- First\n\n- Other ^word here" "x")
                    ("task" "- [x] Other ^word here" "x")
                    ("ordered" "1. Other ^word\n2. Next" "x")
                    ("multi" "- First\n\n  Other ^word\n\n  Last" "*b* ")
                    ("quote-lines" "> A *word\n> Other ^word*\n>\n> Last" "x")
                    ("quote-lazy" "> First\nOther ^word" "x")
                    ("item-lazy" "- First\nOther ^word" "x")
                    ("indent" "- First\n^  Other word" delete)
                    ("loosen" "- First\n^- Other word" ret)
                    ("tighten" "- First\n^\n- Other word" delete)
                    ("nested" "- First\n\n  - Other ^word" "x")
                    ("fence" "- First\n\n  ```\n  Other ^word\n  ```" "x")
                    ("close" "> First\n^> Other word" delete)
                    ("open" "First\n\n^Other word" "> ")
                    ("attr-body" "{.foo}\nOther ^word" "x")
                    ("attr-key" "{.fo^o}\nOther word" "x")
                    ("attr-list" "{.foo}\n- Other ^word" "x")
                    ("definition" ": name\n\n  Other ^word" "x")
                    ("note" "- Other ^word" "[^n]")))
      (djot-commands--replay (car case) (cadr case) (cddr case)))))

(defun djot-containers--edit (mode)
  "Insert a character and request paint, varying only source reuse."
  (if (eq mode 'first)
      (djot-commands--warm)
    (insert "x")
    (if (eq mode 'warm)
        (djot-commands--paint)
      (let ((case-fold-search nil)) (djot--edit-refresh))
      ;; Both cold cases discard the previous source index before the
      ;; edit.  Use the same damage interval for both.  Ignore the item
      ;; vector only while locating positions in the whole-list control.
      (let* ((cache djot--edit-cache)
             (orig (djot--cache-blocks cache)))
        (unwind-protect
            (progn
              (when (eq mode 'whole)
                (setf (djot--cache-blocks cache)
                      (vector (substring (aref orig 0) 0 4))))
              (djot-commands--paint))
          (setf (djot--cache-blocks cache) orig))))))

(defun djot-containers--trace (mode)
  "Check text, source indexes and faces outside the timed operation."
  (let* ((old (djot-buffer-events)) (saved (copy-tree old t))
         (ctx (djot--cache-context djot--edit-cache)) (paint 0) (body 0)
         (source 0)
         (read (lambda (beg end &optional kind)
                 (if (eq kind 'source)
                     (setq source (+ source (- end beg)))
                   (setq body (+ body (- end beg))))))
         (match (lambda (end) (setq paint (+ paint (- end (point)))))))
    (unwind-protect
        (progn
          (advice-add 'djot--edit-lines :before read)
          (advice-add 'djot--font-lock-match :before match)
          (djot-containers--edit mode))
      (advice-remove 'djot--edit-lines read)
      (advice-remove 'djot--font-lock-match match))
    (djot-commands--check old saved)
    (list (if (eq ctx (djot--cache-context djot--edit-cache)) 0 1)
          body source paint)))

(defun djot-containers--measure (name text n mode)
  "Measure the middle of N repeated units in TEXT."
  (let (trace times alloc)
    (dotimes (i 9)
      (sleep-for 0.001)
      (with-temp-buffer
        (insert text)
        (goto-char 1)
        (search-forward "Edit " nil nil (1+ (/ n 2)))
        (unwind-protect
            (progn
              (unless (eq mode 'first)
                (djot-commands--warm)
                (unless (= 1 (length (djot--cache-blocks djot--edit-cache)))
                  (error "Expected one container for %s" name))
                (unless (eq mode 'warm)
                  (setf (djot--cache-paths djot--edit-cache) nil)))
              (cond
               ((zerop i)
                (if (eq mode 'first)
                    (progn
                      (djot-containers--edit mode)
                      (setq trace '(nil nil nil nil)))
                  (setq trace (djot-containers--trace mode))))
               ((= i 1)
                (let ((base (djot-bench--event-allocations nil #'ignore)))
                  (setq alloc (seq-mapn
                               #'- (djot-bench--event-allocations
                                    mode #'djot-containers--edit)
                               base))))
               (t
                (push (djot-bench--elapsed
                       mode 1 #'djot-containers--edit nil)
                      times))))
          (font-lock-mode -1))))
    (princ (format "%s,%s,%d,%d,%s,%s,%.6f,%s\n"
                   emacs-version name n (length text) mode
                   (mapconcat (lambda (x) (if x (number-to-string x) ""))
                              trace ",")
                   (nth 3 (sort times #'<))
                   (mapconcat #'number-to-string alloc ",")))))

(defun djot-containers-run ()
  "Compare warm paragraph, cold item and cold whole-container lookup."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (dolist (unit '((list "- First *line*.\n\n  Edit *word* here.\n\n")
                    (quote "> First *line*.\n>\n> Edit *word* here.\n>\n")
                    (definition ": Term\n\n  Edit *word* here.\n\n")))
      (dolist (n '(10 500))
        (let ((text (apply #'concat (make-list n (cadr unit)))))
          (dolist (mode (if (eq (car unit) 'quote)
                            '(first warm cold)
                          '(first warm cold whole)))
            (djot-containers--measure (car unit) text n mode)))))))

(provide 'bench-containers)
;;; bench-containers.el ends here
