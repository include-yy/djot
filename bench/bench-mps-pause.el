;;; bench-mps-pause.el --- MPS latency probe -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run in fresh processes, without Djot or any other packages:
;; emacs -Q --batch -l bench/bench-mps-pause.el -f djot-mps-pause 256
;; Repeat with 1 instead of 256 to shorten object lifetimes.  For a
;; separate diagnostic pass, set garbage-collection-messages to t
;; immediately before calling the function.  Do not force a GC.

;;; Code:

(declare-function igc--process-messages "igc.c" ())

(defun djot-mps-pause ()
  "Time equal-sized list allocations with a bounded set of live lists."
  (unless (and noninteractive (fboundp 'igc--process-messages))
    (error "Run with an MPS build in batch mode"))
  (let* ((n (string-to-number (pop command-line-args-left)))
         (count 4096)
         (samples (make-vector count 0))
         (roots (and (memq n '(1 256)) (make-vector n nil)))
         (log garbage-collection-messages))
    (unless roots (error "Expected 1 or 256 slots"))
    (let ((garbage-collection-messages nil))
      (igc--process-messages))
    (dotimes (i count)
      (when log (message "Step %d" i))
      (let ((start (current-time)))
        (aset roots (% i n) (make-list 4096 i))
        (aset samples i (car (time-convert (time-subtract nil start) 1000000))))
      (when log (igc--process-messages)))
    (dotimes (i n)
      (let ((x (aref roots i)))
        (unless (and (= (length x) 4096) (= (car x) (+ (- count n) i)))
          (error "Invalid list in slot %d" i))))
    (princ (json-serialize samples))))

(provide 'bench-mps-pause)
;;; bench-mps-pause.el ends here
