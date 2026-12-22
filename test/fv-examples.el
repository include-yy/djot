;;; fv-examples.el --- Check FV audit examples -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run in a fresh process.  Use one suffix throughout, e.g.:
;; "$EMACS" -Q --batch -L . -l ./djot.el -l ./djot-html.el \
;;   -l ./djot-incremental.el -l ./djot-mode.el \
;;   -l ./test/fv-examples.el -f djot-fv-examples-run
;; These finite checks calibrate three candidate properties.  A wrapper
;; collision is expected and rules out an unrestricted round trip.

;;; Code:

(require 'cl-lib)
(require 'imenu)
(require 'djot)
(require 'djot-html)
(require 'djot-incremental)
(require 'djot-mode)

(defun djot-fv-ex--words (alphabet limit check)
  "Call CHECK on each word over ALPHABET through length LIMIT."
  (cl-labels ((walk (xs n)
                (funcall check xs)
                (when (> n 0)
                  (dolist (x alphabet) (walk (cons x xs) (1- n))))))
    (walk nil limit)))

(defun djot-fv-ex--parents (menu)
  "Read the preorder (POSITION . PARENT) pairs from MENU."
  (let (order)
    (cl-labels ((walk (items parent)
                  (dolist (item items)
                    ;; Internal nodes store their jump in the first child.
                    (let* ((sub (and (consp (cdr item)) (cdr item)))
                           (pos (if sub (cdar sub) (cdr item))))
                      (push (cons pos parent) order)
                      (when sub (walk (cdr sub) pos))))))
      (walk menu nil))
    (nreverse order)))

(defun djot-fv-ex--headings ()
  "Compare Imenu and folding with linear scans at levels 1, 3 and 4."
  (let ((cases 0) (slots 0) (imenu-max-item-length 80))
    (djot-fv-ex--words
     '(1 3 4) 7
     (lambda (levels)
       (cl-incf cases)
       (let* ((n (length levels))
              (heads (vconcat (cl-loop for l in levels for i from 0
                                       collect (list l i "h"))))
              (kids (make-vector n nil))
              expected)
         (dotimes (i n)
           (cl-incf slots)
           (let* ((level (nth i levels))
                  (p (cl-loop for j downfrom (1- i) to 0
                              when (< (nth j levels) level) return j))
                  (end (or (cl-loop for j from (1+ i) below n
                                    when (<= (nth j levels) level) return j)
                           n)))
             (push (cons i p) expected)
             (when p (push i (aref kids p)))
             (unless (= end (djot--fold-subtree-end-idx heads i))
               (error "Wrong subtree end in %S at %d" levels i))))
         (dotimes (i n)
           (let ((end (djot--fold-subtree-end-idx heads i)))
             (unless (equal (reverse (aref kids i))
                            (djot--fold-direct-children heads i end))
               (error "Wrong direct children in %S at %d" levels i))))
         (let ((menu (djot--imenu-tree (append heads nil))))
           (unless (equal (nreverse expected) (djot-fv-ex--parents menu))
             (error "Wrong Imenu tree for %S" levels))))))
    (unless (and (= cases 3280) (= slots 21324))
      (error "Incomplete heading enumeration"))
    (princ (format "headings sequences=%d slots=%d\n" cases slots))))

(defun djot-fv-ex--toggle (s)
  "Wrap S in a paragraph, then toggle the full span."
  (with-temp-buffer
    (insert "p " s " ok")
    (djot-mode)
    (let ((transient-mark-mode t) (deactivate-mark nil))
      (push-mark 3 t t)
      (goto-char (+ 3 (length s)))
      (djot-toggle-code)
      (let ((wrapped (buffer-substring-no-properties 3 (point))))
        (push-mark 3 t t)
        (djot-toggle-code)
        (list wrapped (buffer-substring-no-properties 3 (- (point-max) 3)))))))

(defun djot-fv-ex--hex (s)
  "Show each character in S as a hexadecimal code point."
  (mapconcat (lambda (c) (format "U+%04X" c)) s " "))

(defun djot-fv-ex--code ()
  "Check closed spans over the letter a, space and backtick, lengths 1 to 7."
  (let ((exact 0) (lost 0))
    (djot-fv-ex--words
     '(?a ?\s ?`) 7
     (lambda (word)
       (when word
         (let* ((s (concat word))
                (wrapped (djot--wrap-code-string s))
                (runs (split-string s "[^`]+" nil))
                (n (1+ (apply #'max 0 (mapcar #'length runs))))
                (fence (make-string n ?`))
                (end (- (length wrapped) n))
                (back (djot--unwrap-code-string (substring wrapped n end)))
                (l (if (string-prefix-p " `" s) 1 0))
                (r (if (string-suffix-p "` " s) 1 0)))
           (unless (and (string-prefix-p fence wrapped)
                        (string-suffix-p fence wrapped)
                        (equal back (substring s l (- (length s) r)))
                        (equal back (djot--slice-verbatim
                                     wrapped n end (length wrapped))))
             (error "Wrong code span for %S" s))
           (if (equal s back) (cl-incf exact) (cl-incf lost))))))
    (unless (and (= exact 2592) (= lost 687))
      (error "Incomplete code enumeration"))
    (princ (format "code total=%d exact=%d normalized-only=%d\n"
                   (+ exact lost) exact lost)))
  ;; Exercise the actual command on two pairs of distinct inputs.
  (dolist (pair '((" `x" "`x") ("x` " "x`")))
    (pcase-let ((`(,w ,back) (djot-fv-ex--toggle (car pair))))
      (unless (and (equal back (cadr pair))
                   (equal (list w back) (djot-fv-ex--toggle back)))
        (error "Revisit the boundary-space counterexample for %S" pair))
      (princ (format "collision [%s] / [%s] => [%s] => [%s]\n"
                     (djot-fv-ex--hex (car pair)) (djot-fv-ex--hex back)
                     (djot-fv-ex--hex w) (djot-fv-ex--hex back))))))

(defun djot-fv-ex--group (attrs name)
  "Select the attribute for ASCII key NAME from ATTRS."
  (let* ((group (cl-remove-if-not
                 (lambda (kv) (equal (downcase (car kv)) name)) attrs))
         (winner (or (assoc name group) (car group))))
    (if (equal name "class")
        (cons (car winner) (string-join (delete "" (mapcar #'cdr group)) " "))
      winner)))

(defun djot-fv-ex--attrs ()
  "Check distinct exact keys, lengths 0 to 4, two values and two class modes."
  (let ((cases 0))
    (cl-labels
        ((visit (input keys left)
           (dolist (gen '(nil "g"))
             (cl-incf cases)
             (let* ((before (mapcar (lambda (kv)
                                      (cons (copy-sequence (car kv))
                                            (copy-sequence (cdr kv)))) input))
                    (attrs (if gen (cons (cons "class" gen) before) before))
                    (names (mapcar (lambda (kv) (downcase (car kv))) attrs))
                    (want (mapcar (lambda (s) (djot-fv-ex--group attrs s))
                                  (delete-dups names)))
                    (got (djot--html-attrs input gen)))
               (unless (and (equal got want) (equal got (djot--html-attrs got))
                            (equal before input))
                 (error "HTML attributes %S + %S yielded %S" before gen got))))
           (when (> left 0)
             (dolist (key keys)
               (dolist (value (list "" (concat key "v")))
                 (visit (cons (cons key value) input)
                        (remove key keys) (1- left)))))))
      (visit nil '("ID" "Id" "id" "CLASS" "Class" "class") 4))
    (unless (= cases 13706) (error "Incomplete HTML enumeration"))
    (princ (format "html-attrs cases=%d\n" cases))))

(defun djot-fv-examples-run ()
  "Run the three bounded FV audit examples in batch Emacs."
  (unless noninteractive (error "Use a fresh batch Emacs"))
  (let ((coding-system-for-write 'utf-8-unix))
    (save-match-data
      (princ (format "Emacs %s\n" emacs-version))
      (djot-fv-ex--headings)
      (djot-fv-ex--code)
      (djot-fv-ex--attrs))))

(provide 'djot-fv-examples)
;;; fv-examples.el ends here
