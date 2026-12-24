;;; djot-fv-stack.el --- Check inline opener stacks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV2.  Exercise the real push and pop code.  An alist in opening order
;; (newest first) predicts each head without following predecessor links.
;; A bare ] can demote a bracket head independently of the parent chain.
;; Model those transitions separately using only positions and eligibility.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-fv)

(defun djot-fv--stack-check (src heads top frames)
  "Check HEADS and TOP for SRC against the remaining alist FRAMES."
  (unless (eq top (cdar frames))
    (djot-fv-fail "Wrong stack top in %S at depth %d" src (length frames)))
  (cl-loop for key from 1 below djot--head-count do
           (unless (eq (aref heads key) (cdr (assq key frames)))
             (djot-fv-fail
              "Wrong head %d in %S at depth %d" key src (length frames))))
  ;; Every four-character token ends in one raw opening parenthesis.
  (unless (equal (aref heads (djot--paren-slot))
                 (cl-loop for i from (length frames) downto 1
                          collect (1- (* 4 i))))
    (djot-fv-fail "Wrong parentheses in %S at depth %d" src (length frames)))
  (cl-loop for ((key . frame) . older) on frames
           unless (and (= (djot--opener-key frame) key)
                       (= (djot--opener-pos frame) (1+ (* 4 (length older))))
                       (eq (djot--opener-parent frame) (cdar older))
                       (eq (djot--opener-prev frame) (cdr (assq key older))))
           do (djot-fv-fail "Wrong opener %S in %S" frame src)))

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

(defun djot-fv--stack-index (src expected)
  "Check the complete index for SRC against the alist EXPECTED."
  (let ((pairs (djot--inline-pairs src 0 (length src))))
    (unless (and (= (hash-table-count pairs) (length expected))
                 (cl-every (lambda (entry)
                             (equal (gethash (car entry) pairs) (cdr entry)))
                           expected))
      (djot-fv-fail "Input %S expected %S, got %S" src expected pairs))))

(defun djot-fv--bracket-counts (depth)
  "Check all continuations of [x through DEPTH tokens against a plain model.
RAW tracks literal balance.  LIVE holds only eligible bracket positions.
STARS holds individual offsets, even when the parser uses one run frame."
  (let ((checks 0) (demotions 0) (partial 0))
    (cl-labels
        ((visit (src left raw live stars pairs)
           (let ((pos (length src)))
             ;; The initial [x is always eligible.  Attach a suffix to
             ;; reveal whether a younger label still takes priority.
             (djot-fv--stack-index
              (concat src "](u)")
              (cons (cons (car live) pos)
                    (cons (cons (1+ pos) (cons "u" (+ pos 4))) pairs)))
             (cl-incf checks)
             (when (> left 0)
               ;; The x keeps ] bare and separates adjacent runs.
               (dolist (token '("[x" "]x" "*x" "**x"))
                 (let ((raw raw) (live live) (stars stars) (pairs pairs))
                   (pcase token
                     ("[x" (push pos raw) (push pos live))
                     ("]x"
                      ;; An inner bare pair becomes text only when both
                      ;; nested brackets are still eligible, in order.
                      (when (and (cadr raw) (equal (take 2 raw) (take 2 live)))
                        (pop live)
                        (cl-incf demotions))
                      (pop raw))
                     (_
                      (let* ((width (1- (length token)))
                             (close (min width (length stars))))
                        (when (> (length stars) width) (cl-incf partial))
                        (dotimes (i close)
                          (let ((open (pop stars)))
                            (push (cons open (+ pos i)) pairs)
                            ;; A crossing removes candidates permanently.
                            (while (and live (> (car live) open)) (pop live))))
                        (cl-loop for i from close below width
                                 do (push (+ pos i) stars)))))
                   (visit (concat src token) (1- left)
                          raw live stars pairs)))))))
      (visit "[x" depth '(0) '(0) nil nil))
    (list checks demotions partial)))

(ert-deftest djot-fv-stack-brackets ()
  "Retain the eligible bracket through demotions and crossing pops."
  (should (equal (djot-fv--bracket-counts 6) '(5461 347 255))))

(defun djot-fv-stack-check-full ()
  "Extend stack cuts through depth six and bracket tails through depth eight."
  (let ((counts (djot-fv--stack-counts 6))
        (brackets (djot-fv--bracket-counts 8)))
    (should (equal counts '(5460 30948)))
    (should (equal brackets '(87381 4990 3763)))
    (message "FV2 (stacks cuts) = %S, (indexes demotions partial) = %S"
             counts brackets)))

(ert-deftest djot-fv-stack-pairs ()
  "Check entire indexes after crossings, reopens and partial closes."
  (dolist (case
           '(;; Crossing a younger quote restores the earlier quote.
             ("'a *b 'c* d'" (0 . 11) (3 . 8) (11 . t))
             ;; Braced and plain stars have separate heads.
             ("{*a *b 'c* d*}" (0 . 12) (4 . 9))
             ;; The reinserted run discards the crossing underscore.
             ("**a* _b* c_" (0 . 7) (1 . 3))
             ;; The partial run must retain the older star as its predecessor.
             ("*a **b* c* d*" (0 . 12) (3 . 9) (4 . 6))
             ;; A bare inner bracket gives way to the outer label.
             ("[a[b]c _x_](u)" (0 . 10) (7 . 9) (11 . ("u" . 14)))
             ;; Popping an ineligible [ must not revive its predecessor.
             ("[[*[]]*]()" (0 . 7) (2 . 6) (8 . ("" . 10)))
             ("[[*x[]]*](u)" (0 . 8) (2 . 7) (9 . ("u" . 12)))
             ("[a [b *x [c] d] y* e](u)" (0 . 20) (6 . 17) (21 . ("u" . 24)))
             ("[[**x[]]*y*](u)" (0 . 11) (3 . 8) (2 . 10) (12 . ("u" . 15)))
             ;; Discarding a demoted bracket must preserve the underscore.
             ("_a [[*x[]]*] b_" (0 . 14) (5 . 10))
             ;; A pending target cannot close a marker outside the link.
             ("*a [b]((c* d)")
             ("*a [b]((c* d))" (3 . 5) (6 . ("(c* d)" . 14)))
             ;; A bare [ in the target blocks confirmation.  If a star
             ;; discards it, confirmation restores the saved bracket balance
             ;; so the later bare ] can demote the bracket at 3.
             ("[a]([b)")
             ("[a [b [c](*x [y*) d] e](u)"
              (0 . 22) (6 . 8) (9 . ("*x [y*" . 17)) (10 . 15)
              (23 . ("u" . 26)))
             ;; Only parentheses inside the complete span disappear.
             ("[x](a*(b*c)" (0 . 2) (3 . ("a*(b*c" . 11)) (5 . 8))
             ("[x]((a*(b*c)" (6 . 9))))
    (djot-fv--stack-index (car case) (cdr case))))

(provide 'djot-fv-stack)
;;; djot-fv-stack.el ends here
