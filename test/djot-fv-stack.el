;;; djot-fv-stack.el --- Check inline opener stacks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV2.  Exercise the real push and pop code.  An alist in opening order
;; (newest first) predicts each head without following predecessor links.
;; A bare ] can demote a bracket head independently of the parent chain.
;; Check that case on the full index, outside the ordinary stack model.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)

(defun djot-fv--stack-check (src heads top frames)
  "Check HEADS and TOP for SRC against the remaining alist FRAMES."
  (unless (eq top (cdar frames))
    (error "Wrong stack top in %S at depth %d" src (length frames)))
  (cl-loop for key from 1 below djot--head-count do
           (unless (eq (aref heads key) (cdr (assq key frames)))
             (error "Wrong head %d in %S at depth %d" key src (length frames))))
  ;; Every four-character token ends in one raw opening parenthesis.
  (unless (equal (aref heads (djot--paren-slot))
                 (cl-loop for i from (length frames) downto 1
                          collect (1- (* 4 i))))
    (error "Wrong parentheses in %S at depth %d" src (length frames)))
  (cl-loop for ((key . frame) . older) on frames
           unless (and (= (djot--opener-key frame) key)
                       (= (djot--opener-pos frame) (1+ (* 4 (length older))))
                       (eq (djot--opener-parent frame) (cdar older))
                       (eq (djot--opener-prev frame) (cdr (assq key older))))
           do (error "Wrong opener %S in %S" frame src)))

(defun djot-fv--stack-push (src heads frames)
  "Push the last opener of SRC onto HEADS and FRAMES and return the alist."
  (let* ((end (length src))
         (i (- end 3))
         (c (aref src i))
         (next (aref src (1+ i)))
         (key (if (= c ?\{) (1+ (aref djot--head-slots next))
                (aref djot--head-slots c)))
         (st (djot--make-pidx :heads heads :stack (cdar frames))))
    (if (= c ?\{)
        (djot--pair-open-brace st src i end next (1+ i))
      (djot--pair-delimiter st src 0 i end c next (1+ i)))
    (push (1- end) (aref heads (djot--paren-slot)))
    (cons (cons key (djot--pidx-stack st)) frames)))

(defun djot-fv--stack-counts (height)
  "Return counts of nonempty stacks and cuts checked through HEIGHT."
  (let ((stacks 0) (cuts 0))
    (cl-labels
        ((visit (src heads frames)
           (when (< (length frames) height)
             (dolist (token '(" *x(" " {*(" " 'x(" " \"x("))
               (let* ((input (concat src token))
                      (slots (copy-sequence heads))
                      (new (djot-fv--stack-push input slots frames))
                      (top (cdar new))
                      (rest new))
                 (djot-fv--stack-check input slots top new)
                 (cl-incf stacks)
                 ;; Include cuts below a younger opener of the same kind.
                 (while rest
                   (let* ((copy (copy-sequence slots))
                          (match (cdr (pop rest)))
                          (tail (djot--pop-through copy top match)))
                     (djot-fv--stack-check input copy tail rest)
                     (cl-incf cuts)))
                 (visit input slots new))))))
      (visit "" (make-vector djot--head-count nil) nil))
    (list stacks cuts)))

(ert-deftest djot-fv-stack-cuts ()
  "Restore every head and trim the raw parentheses on mixed stacks."
  (should (equal (djot-fv--stack-counts 3) '(84 228))))

(defun djot-fv-stack-check-full ()
  "Check all mixed opener stacks up to depth six."
  (let ((counts (djot-fv--stack-counts 6)))
    (should (equal counts '(5460 30948)))
    (message "FV2 (stacks cuts) = %S" counts)))

(ert-deftest djot-fv-stack-pairs ()
  "Check entire indexes after crossings, reopens and partial closes."
  (dolist (case
           '(;; Crossing a younger quote restores the earlier quote.
             ("'a *b 'c* d'" (0 . 11) (3 . 8) (11 . t))
             ;; Braced and plain stars have separate heads.
             ("{*a *b 'c* d*}" (0 . 12) (4 . 9))
             ;; The reinserted run discards the crossing underscore.
             ("**a* _b* c_" (0 . 7) (1 . 3))
             ;; A bare inner bracket gives way to the outer label.
             ("[a[b]c _x_](u)" (0 . 10) (7 . 9) (11 . ("u" . 14)))
             ;; Only parentheses inside the complete span disappear.
             ("[x](a*(b*c)" (0 . 2) (3 . ("a*(b*c" . 11)) (5 . 8))
             ("[x]((a*(b*c)" (6 . 9))))
    (let* ((src (car case))
           (pairs (djot--inline-pairs src 0 (length src))))
      (ert-info ((format "Input %S" src))
        (should (= (hash-table-count pairs) (length (cdr case))))
        (dolist (expected (cdr case))
          (should (equal (gethash (car expected) pairs) (cdr expected))))))))

(provide 'djot-fv-stack)
;;; djot-fv-stack.el ends here
