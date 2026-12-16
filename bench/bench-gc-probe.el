;;; bench-gc-probe.el --- Calibrate Emacs GC data -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run in a disposable batch process via gc_probe.py.  Compare with N=0
;; to remove the counter reads and the fixed cost of the holder vector.

;;; Code:

(declare-function igc--collect "igc.c" (&optional incremental))
(declare-function igc--describe-arena "igc.c" ())
(declare-function igc--process-messages "igc.c" ())
(declare-function igc-info "igc.c" ())

(defvar djot-gc-probe--held nil)

(defun djot-gc-probe--allocate (n)
  "Hold N groups of objects, exercising all seven allocation counters."
  (let ((v (make-vector (1+ (* n 3)) nil)))
    (aset v 0 (make-list n nil))
    (dotimes (i n)
      (let ((s (make-string 8 ?a)))
        ;; Splitting the property interval also allocates a property list.
        (put-text-property 0 1 'p t s)
        (aset v (+ 1 (* i 3)) s)
        (aset v (+ 2 (* i 3)) (+ i 0.5))
        (aset v (+ 3 (* i 3)) (make-symbol "x"))))
    (setq djot-gc-probe--held v)))

(defun djot-gc-probe--phase (name op)
  "Measure OP and identify its messages by NAME on stderr."
  (message "Phase %s" name)
  (let* ((count gcs-done)
         (elapsed gc-elapsed)
         (start (current-time))
         (result (funcall op))
         (duration (* 1000 (float-time (time-since start)))))
    (when (fboundp 'igc-info) (igc--process-messages))
    (list :name name :ms duration :raw_gcs (- gcs-done count)
          :raw_gc_ms (* 1000 (- gc-elapsed elapsed))
          :rows (if (eq op #'igc-info)
                    (vconcat (mapcar #'vconcat result))
                  []))))

(defun djot-gc-probe ()
  "Check counter deltas, object retention and explicit GC requests."
  (unless noninteractive (error "Use an isolated batch process"))
  (let* ((n (string-to-number (pop command-line-args-left)))
         (mps (fboundp 'igc-info))
         (gc-cons-threshold (if mps gc-cons-threshold (* 64 1024 1024)))
         (garbage-collection-messages nil)
         phases delta)
    (if mps
        (progn (igc--collect) (igc--process-messages))
      (garbage-collect))
    (setq garbage-collection-messages mps)
    (message "Phase allocate")
    (let ((count gcs-done) (before (memory-use-counts)))
      (djot-gc-probe--allocate n)
      (setq delta (mapcar (lambda (x) (- x (pop before)))
                          (memory-use-counts)))
      (unless (= count gcs-done) (error "GC in allocation control")))
    (push (djot-gc-probe--phase "ordinary" #'garbage-collect) phases)
    (when mps
      (push (djot-gc-probe--phase "full" #'igc--collect) phases)
      (push (djot-gc-probe--phase "held" #'igc-info) phases)
      (unless (= n (length (aref djot-gc-probe--held 0)))
        (error "Lost retained objects"))
      (setq djot-gc-probe--held nil)
      (push (djot-gc-probe--phase "dropped" #'igc-info) phases)
      (push (djot-gc-probe--phase "reclaim" #'igc--collect) phases)
      (push (djot-gc-probe--phase "after" #'igc-info) phases)
      (push (djot-gc-probe--phase "request" (lambda () (igc--collect t)))
            phases)
      (push (djot-gc-probe--phase "park" #'igc-info) phases))
    (setq garbage-collection-messages nil)
    (princ (json-serialize (list :delta (vconcat delta)
                                 :phases (vconcat (nreverse phases)))
                           :null-object nil))))

(defun djot-gc-probe-arena ()
  "Bracket one allocation and one full collection with arena reports.
On builds without open_memstream the reports go directly to stderr."
  (unless noninteractive (error "Use an isolated batch process"))
  (let ((n (string-to-number (pop command-line-args-left))))
    (igc--collect)
    (igc--process-messages)
    (let ((before (igc--describe-arena)))
      (setq djot-gc-probe--held (make-list n nil))
      (let* ((held (igc--describe-arena))
             (start (current-time)))
        (igc--collect)
        (let ((ms (* 1000 (float-time (time-since start))))
              (after (igc--describe-arena)))
          (unless (= n (length djot-gc-probe--held))
            (error "Unexpected list length"))
          (princ (json-serialize
                  (list :reports (vector before held after) :ms ms))))))))

(provide 'bench-gc-probe)
;;; bench-gc-probe.el ends here
