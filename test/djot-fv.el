;;; djot-fv.el --- Reproducible property checks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Generate a document independently at each index.  Only failures pay
;; for shrinking.  Generators and properties must be deterministic, and
;; each property invocation must start from fresh state.

;;; Code:

(require 'cl-lib)
(require 'ert)

(define-error 'djot-fv-failure "Djot counterexample")

(defun djot-fv-fail (format-string &rest args)
  "Report a violated property with FORMAT-STRING and ARGS.
Keep ordinary errors distinct so FV8 can reject unexpected failures
even when ERT or a generator re-signals them without the original stack."
  (signal 'djot-fv-failure
          (list :assertion (apply #'format format-string args))))

(defun djot-fv-sample (seed index generator)
  "Replay GENERATOR at zero-based INDEX from SEED.
GENERATOR takes a local function NEXT and INDEX.  Call NEXT with a
positive integer bound to draw a number from zero up to that bound,
exclusive.  Return the document as a string."
  (unless (natnump index) (error "Invalid sample index %S" index))
  ;; A separate Park-Miller stream per sample keeps random access cheap.
  (let* ((state (1+ (mod (+ seed (* 104729 index)) 2147483646)))
         (next (lambda (bound)
                 (unless (and (integerp bound) (> bound 0))
                   (error "Invalid sample bound %S" bound))
                 (setq state (mod (* 48271 state) 2147483647))
                 (mod state bound)))
         (doc (funcall generator next index)))
    (unless (stringp doc) (error "Expected a document, got %S" doc))
    doc))

(defun djot-fv--skip-lines (doc from count)
  "Advance FROM over at most COUNT physical lines of DOC."
  (let (nl)
    (while (and (> count 0) (setq nl (string-search "\n" doc from)))
      (setq from (1+ nl) count (1- count)))
    (if (zerop count) from (length doc))))

(defun djot-fv--shrink (doc reproduces by-line)
  "Shrink DOC by character or BY-LINE, keeping trials accepted by REPRODUCES.
Restart each pass after a deletion.  The final pass tries every
one-unit deletion, without claiming a globally shortest witness."
  (let ((width (if by-line (1+ (cl-count ?\n doc)) (length doc))))
    (while (> width 0)
      (let ((beg 0))
        (while (< beg (length doc))
          (let* ((end (if by-line (djot-fv--skip-lines doc beg width)
                        (min (+ beg width) (length doc))))
                 (trial (concat (substring doc 0 beg) (substring doc end))))
            (if (funcall reproduces trial)
                (setq doc trial beg 0)
              (setq beg end)))))
      (setq width (/ width 2)))
    doc))

(defun djot-fv--counterexample (doc check)
  "Return the original and reduced failure for DOC under CHECK, or nil."
  (let* ((first (funcall check doc))
         (last first))
    (when first
      (let* ((same (lambda (trial)
                     (let ((fail (funcall check trial)))
                       (when (equal (car fail) (car first))
                         (setq last fail)))))
             (lines (djot-fv--shrink doc same t))
             (reduced (djot-fv--shrink lines same nil)))
        (list :input doc :failure first
              :reduced reduced :reduced-failure last)))))

(defun djot-fv-check (property seed count generator check)
  "Test PROPERTY on COUNT documents from SEED and GENERATOR.
CHECK takes a string and returns nil or (CATEGORY . DETAILS).  Use
a distinct non-nil category per failure mode.  Stop at the first
failure and signal `djot-fv-failure' with replay data and a smaller
input failing in the same category.  Other errors keep their type.
Return COUNT if every sample passes.  See `djot-fv-sample' for replay."
  (unless (and (integerp count) (> count 0))
    (error "Expected a positive sample count, got %S" count))
  (dotimes (index count)
    (let* ((where (list :property property :seed seed :index index))
           doc candidate
           (run (lambda (text)
                  (setq candidate text)
                  (let ((fail (funcall check text)))
                    (unless (or (null fail) (and (consp fail) (car fail)))
                      (error "Invalid failure report %S" fail))
                    fail)))
           (report
            (condition-case err
                (progn
                  (setq doc (djot-fv-sample seed index generator))
                  (djot-fv--counterexample doc run))
              (error
               (signal (car err)
                       (append (cdr err) where
                               (list :input doc :candidate candidate)))))))
      (when report (signal 'djot-fv-failure (append where report)))))
  count)

(ert-deftest djot-fv-replay ()
  "Replay out of order without advancing another sample's stream."
  (let* ((draw (lambda (next _) (make-string 1 (+ ?a (funcall next 26)))))
         (plain (lambda (next i)
                  (concat (funcall draw next i) (funcall draw next i))))
         (nested (lambda (next i)
                   (let ((a (funcall draw next i)))
                     (djot-fv-sample 99 i plain)
                     (concat a (funcall draw next i)))))
         (seen nil))
    (should (= 8 (djot-fv-check 'local 11 8 nested
                               (lambda (doc) (push doc seen) nil))))
    (should (equal seen '("vm" "af" "cv" "ho" "mh" "ox" "tq" "yj")))
    (dotimes (i 8)
      (should (equal (pop seen) (djot-fv-sample 11 (- 7 i) plain))))))

(ert-deftest djot-fv-counterexample ()
  "Keep the original failure category when a smaller different bug exists."
  (let* ((gen (lambda (_ i) (if (zerop i) "ok" "a\r\n中!\n\n文b\n")))
         (check (lambda (doc)
                  (cond ((equal doc "ok") nil)
                        ((and (string-search "中" doc) (string-search "文" doc))
                         (cons 'both (length doc)))
                        (t '(other)))))
         (err (should-error (djot-fv-check 'example 7 4 gen check)
                            :type 'djot-fv-failure))
         (data (cdr err)))
    (should (eq (plist-get data :property) 'example))
    (should (= (plist-get data :index) 1))
    (should (= (plist-get data :seed) 7))
    (should (equal (plist-get data :input) (djot-fv-sample 7 1 gen)))
    (should (equal (plist-get data :failure) '(both . 10)))
    (should (equal (plist-get data :reduced) "中文"))
    (should (equal (plist-get data :reduced-failure) '(both . 2)))))

(ert-deftest djot-fv-check-errors ()
  "Report errors during reduction with their original type and inputs."
  (let* ((gen (lambda (_ _) "x"))
         (check (lambda (doc)
                  (if (equal doc "") (signal 'args-out-of-range '(1 2))
                    '(broken))))
         (err (should-error (djot-fv-check 'fault 2 1 gen check)
                            :type 'args-out-of-range)))
    (should (equal (cdr err) '(1 2 :property fault :seed 2 :index 0
                                  :input "x" :candidate "")))
    (should-error (djot-fv-check 'fault 2 0 gen check))
    (let ((failure (should-error
                    (djot-fv-check 'empty 2 1 gen (lambda (_) '(broken)))
                    :type 'djot-fv-failure)))
      (should (equal (plist-get (cdr failure) :reduced) "")))))

(provide 'djot-fv)
;;; djot-fv.el ends here
