;;; bench-gc-gen.el --- Object and generation probes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Use gc_gen.py with the matched builds.  One process per workload.
;; Heap walks are restricted to calibration.  In the diagnostic replay,
;; get the most recent generation counters from the arena description.

;;; Code:

(require 'djot-incremental)
(declare-function igc-info "igc.c" ())
(declare-function igc--collect "igc.c" (&optional incremental))
(declare-function igc--process-messages "igc.c" ())
(declare-function igc--describe-arena "igc.c" ())
(declare-function djot-space--index "bench-gc-space" ())

(defvar djot-gen--roots nil)
(defvar djot-gen--docs nil)

(defmacro djot-gen--fill (expression)
  "Return a producer with EXPRESSION inlined in the allocation loop."
  `(lambda (start count mask shift)
     (let ((i start) (end (+ start count)) (roots djot-gen--roots))
       (while (< i end)
         (let ((object ,expression))
           (when (= (logand i mask) mask)
             (aset roots (ash i shift) object)))
         (setq i (1+ i))))))

(defun djot-gen--producer (kind)
  (pcase kind
    ('cons (djot-gen--fill (cons 42 nil)))
    ('string (djot-gen--fill (make-string 8 42)))
    ('vector (djot-gen--fill (make-vector 4 42)))
    ('hash (djot-gen--fill (let ((h (make-hash-table :test 'eq :size 4)))
                             (puthash 1 42 h)
                             h)))
    (_ (error "Unknown object kind"))))

(defmacro djot-gen--sum (expression)
  "Return a reader summing EXPRESSION over COUNT prebuilt objects."
  `(lambda (count)
     (let ((sum 0) (roots djot-gen--roots))
       (dotimes (i count)
         (let ((object (aref roots i)))
           (setq sum (+ sum ,expression))))
       sum)))

(defun djot-gen--reader (kind)
  (pcase kind
    ('cons (djot-gen--sum (car object)))
    ((or 'string 'vector) (djot-gen--sum (aref object 0)))
    ('hash (djot-gen--sum (gethash 1 object)))))

(defun djot-gen--full ()
  (igc--collect)
  (igc--process-messages))

(defun djot-gen-calibrate ()
  "Measure either zero or 4096 objects in a fresh worker."
  (let ((djot-gen--roots (make-vector 4096 nil))
        (kind (intern (pop command-line-args-left)))
        (n (string-to-number (pop command-line-args-left))))
    (funcall (djot-gen--producer kind) 0 n 0 0)
    (djot-gen--full)
    (princ (json-serialize (vconcat (mapcar #'vconcat (igc-info)))
                           :null-object nil))))

(defun djot-gen--article (step policy)
  "Parse one document, optionally keeping its index for a full rotation."
  (let* ((slot (% step (length djot-gen--docs)))
         (doc (aref djot-gen--docs slot)))
    (if (eq policy 'parse)
        (length (djot-parse doc))
      (when-let* ((old (aref djot-gen--roots slot))) (kill-buffer old))
      (let ((buf (generate-new-buffer " *Djot index*")) count)
        (with-current-buffer buf
          (buffer-disable-undo)
          (insert doc)
          (djot-incremental-mode 1)
          (djot-space--index)
          (setq count (length (djot-buffer-events)))
          (when (and (eq policy 'verify)
                     (not (equal (djot-buffer-events) (djot-parse doc))))
            (error "Changed events in article %d" slot)))
        (if (eq policy 'rolling)
            (aset djot-gen--roots slot buf)
          (kill-buffer buf))
        count))))

(defun djot-gen--arena ()
  "Drain the message queue before printing the corresponding arena state."
  (igc--process-messages)
  (igc--describe-arena))

(defun djot-gen--run (kind policy batch steps interval)
  "Run STEPS batches, observing every INTERVAL batches when positive."
  (let* ((real (eq kind 'articles))
         (readp (eq policy 'read))
         (producer (unless real (djot-gen--producer kind)))
         (reader (unless real (djot-gen--reader kind)))
         (mask (pcase policy ('drop -1) ('keep4 3) ('keep16 15) (_ 0)))
         (shift (if (eq policy 'keep4) -2 -4))
         (total (* batch steps))
         (djot-gen--roots (make-vector (if real (length djot-gen--docs)
                                        batch) nil))
         (samples (make-vector steps 0))
         (checksum 0) (held 0)
         (garbage-collection-messages nil))
    (cond
     (real (dotimes (i (length djot-gen--docs))
             (djot-gen--article i 'verify)))
     (t (funcall producer 0 batch 0 0)
        (unless (= (funcall reader batch) (* batch 42))
          (error "Invalid warmup"))
        ;; A recently touched holder can remain pinned in generation 0.
        ;; Allocate the real holder just before the initial collection.
        (unless readp (setq djot-gen--roots (make-vector (/ total 4) nil)))))
    ;; Establish the same starting state with the holder already allocated.
    (djot-gen--full)
    (djot-gen--arena)
    (let ((start (current-time)) (garbage-collection-messages (> interval 0)))
      (dotimes (i steps)
        (let ((now (current-time)))
          (cond (real (setq checksum (+ checksum (djot-gen--article i policy))))
                (readp (setq checksum (+ checksum (funcall reader batch))))
                (t (funcall producer (* batch i) batch mask shift)))
          (aset samples i (* 1000 (float-time (time-since now)))))
        (when (and (> interval 0) (zerop (% (1+ i) interval)) (< (1+ i) steps))
          (djot-gen--arena)))
      (let* ((wall (* 1000 (float-time (time-since start))))
             (attrs (process-attributes (emacs-pid))))
        (djot-gen--arena)
        (setq garbage-collection-messages nil)
        (dotimes (i (length djot-gen--roots))
          (when (aref djot-gen--roots i) (setq held (1+ held))))
        (unless real
          (unless (= (funcall reader held) (* held 42))
            (error "Invalid retained objects")))
        (princ (json-serialize
                (list :times samples :wall_ms wall :checksum checksum
                      :held held :rss_kib (cdr (assq 'rss attrs))
                      :private_kib (cdr (assq 'vsize attrs)))))))))

(defun djot-gen-run ()
  "Run a generation workload in an isolated MPS batch process."
  (unless (and noninteractive (fboundp 'igc-info))
    (error "Run via gc_gen.py"))
  (let* ((kind (intern (pop command-line-args-left)))
         (policy (intern (pop command-line-args-left)))
         (batch (string-to-number (pop command-line-args-left)))
         (steps (string-to-number (pop command-line-args-left)))
         (interval (string-to-number (pop command-line-args-left)))
         (djot-gen--docs
          (when (eq kind 'articles)
            (with-temp-buffer
              (let ((coding-system-for-read 'utf-8-unix))
                (insert-file-contents "articles.json"))
              (json-parse-buffer)))))
    (djot-gen--run kind policy batch steps interval)))

(provide 'bench-gc-gen)
;;; bench-gc-gen.el ends here
