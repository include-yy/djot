;;; bench-gc.el --- Latency under automatic GC -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run via gc_study.py in a new batch process per workload and policy.
;; Do not force a collection inside the workloads.  The MPS diagnostic
;; run enables messages separately, outside the latency comparison.

;;; Code:

(require 'djot-mode)
(require 'djot-html nil t)
(require 'jit-lock)
(declare-function igc--process-messages "igc.c" ())
(declare-function igc-info "igc.c" ())
(defvar igc-step-interval)
(defvar djot-gc-probe-interval nil
  "For gc_probe.py, sample IGC every N steps, or zero for the control.")
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--gc-sample "bench-scaling" (doc op count high))

(defun djot-gc-environment ()
  "Report build identity, initial policy and a counter sanity check."
  (let* ((mps (fboundp 'igc-info))
         (info (and mps (igc-info)))
         (counts (djot-bench--event-allocations
                  1000 (lambda (n)
                         (list (make-list n nil) (make-string n ?a)
                               (make-vector n nil))))))
    (princ
     (json-serialize
      (list :version emacs-version :build emacs-build-number
            :revision (or emacs-repository-version "")
            :options system-configuration-options
            :features system-configuration-features
            :collector (if mps "mps" "classic")
            :threshold gc-cons-threshold :percentage gc-cons-percentage
            :step (if mps igc-step-interval :null)
            :pause (if mps (nth 2 (assoc "pause-time" info)) :null)
            :counters (vconcat counts))))))

(defun djot-gc--sites (kind)
  "Return the two editing positions for KIND, without buffer markers."
  (save-excursion
    (goto-char 1)
    (pcase kind
      ('split (search-forward "Edit th" nil nil 501)
              (vector (point) (point)))
      ('heading (end-of-line) (vector (point) (point)))
      (_ (forward-line 2)
         (let ((intro (+ (point) 24)))
           (forward-line 79)
           (vector intro (+ (point) 26)))))))

(defun djot-gc--step (kind doc i)
  "Do step I.  Every 20 edits restore DOC, including at the two real sites."
  (if (eq kind 'render)
      (djot-render-html doc)
    (cond
     ((eq kind 'split)
      (if (zerop (% i 2)) (insert "\n\n") (delete-char -2)))
     ((< (% i 20) 10) (insert "x"))
     (t (delete-char -1)))
    (font-lock-ensure (1- (point)) (1+ (point)))
    (when (eq kind 'preview)
      (djot-events-to-html (djot-buffer-events)))))

(defun djot-gc--rss ()
  "Return resident size in KiB, or zero if unavailable."
  (or (cdr (assq 'rss (process-attributes (emacs-pid)))) 0))

(defun djot-gc--control (kind doc sites)
  "Run a short no-GC baseline using the existing scaling harness."
  (let* ((i 0)
         (op (lambda (text)
               (when (zerop (% i 20)) (goto-char (aref sites (/ i 20))))
               (djot-gc--step kind text i)
               (setq i (1+ i))))
         (result (djot-bench--gc-sample doc op 40 t)))
    (unless (equal doc (buffer-substring-no-properties 1 (point-max)))
      (error "Control did not restore input"))
    (princ (json-serialize (vconcat result)))))

(defun djot-gc-background ()
  "Keep real text, events and source indexes live in the batch worker.
Use no windows, redisplay timers or file visits for these buffers."
  (unless noninteractive (error "Run only in a disposable batch process"))
  (djot-gc--load-background (pop command-line-args-left)))

(defun djot-gc--load-background (file)
  "Load background documents from FILE in an isolated benchmark process."
  (let ((docs (with-temp-buffer
                (let ((coding-system-for-read 'utf-8-unix))
                  (insert-file-contents file))
                (json-parse-buffer))))
    (mapc (lambda (doc)
            (with-current-buffer (generate-new-buffer " *Djot GC*")
              (buffer-disable-undo)
              (insert doc)
              (djot-incremental-mode 1)
              (djot-buffer-events)
              (djot--map-source-blocks 1 (point-max) #'ignore)))
          docs)
    (length docs)))

(defun djot-gc--sample (kind doc count diagnostic)
  "Return samples for KIND with normal automatic GC in effect."
  (let ((sites (djot-gc--sites kind))
        (times (make-vector count 0))
        (mps (fboundp 'igc-info))
        (gc-steps 0) (peak 0) value)
    ;; Exercise both sites and let pending fontification timers run.
    (dotimes (i 40)
      (when (zerop (% i 20))
        (goto-char (aref sites (/ i 20)))
        (unless (eq kind 'render) (undo-boundary)))
      (let ((ctx (and djot--edit-cache
                      (djot--cache-context djot--edit-cache))))
        (djot-gc--step kind doc i)
        (unless (eq (eq kind 'heading)
                    (not (eq ctx (and djot--edit-cache
                                      (djot--cache-context
                                       djot--edit-cache)))))
          (error "Unexpected refresh in %s at %d" kind i))))
    (sleep-for 0.001)
    (when (or diagnostic djot-gc-probe-interval) (igc--process-messages))
    (let* ((rss (djot-gc--rss))
           (before (memory-use-counts))
           (n gcs-done) (gc-time gc-elapsed)
           (garbage-collection-messages diagnostic)
           (interval djot-gc-probe-interval)
           (start-window (and interval (current-time)))
           snapshots probe)
      (setq peak rss)
      (dotimes (i count)
        (when (zerop (% i 20))
          (goto-char (aref sites (% (/ i 20) 2)))
          (unless (eq kind 'render) (undo-boundary)))
        (let ((gcs gcs-done) (start (current-time)))
          (setq value (djot-gc--step kind doc i))
          (when (and interval (> interval 0) (zerop (% (1+ i) interval)))
            (let ((now (current-time)))
              (igc-info)
              (push (* 1000 (float-time (time-since now))) snapshots)))
          (aset times i (* 1000 (float-time (time-since start))))
          (unless (= gcs gcs-done) (setq gc-steps (1+ gc-steps))))
        ;; Keep redisplay timers from accumulating across bursts.  Sleep,
        ;; site selection and RSS probes are outside per-operation timing.
        (when (= (% i 20) 19)
          (unless (eq kind 'render) (sleep-for 0.001))
          (setq peak (max peak (djot-gc--rss)))))
      (let ((gcs (- gcs-done n)) (gc-ms (* 1000 (- gc-elapsed gc-time)))
            (after (memory-use-counts)))
        (when (or diagnostic interval) (igc--process-messages))
        (when interval
          ;; Keep raw counter readings separate from valid GC statistics.
          (setq probe
                (list :window_ms (* 1000 (float-time (time-since start-window)))
                      :raw_gcs gcs :raw_gc_ms gc-ms
                      :snapshots (vconcat (nreverse snapshots)))))
        (setq garbage-collection-messages nil)
        (unless (equal doc (buffer-substring-no-properties 1 (point-max)))
          (error "Edit sequence changed the document"))
        (let ((events (djot-parse doc)) (html (djot-render-html doc)))
          (unless (and (or (eq kind 'render)
                           (equal events (djot-buffer-events)))
                       (or (not (memq kind '(render preview)))
                           (equal value html)))
            (error "Changed events or HTML"))
          (princ
           (json-serialize
            (nconc
             (list :chars (length doc) :sha256 (secure-hash 'sha256 html)
                   :threshold gc-cons-threshold :percentage gc-cons-percentage
                   :gcs (if mps :null gcs) :gc_ms (if mps :null gc-ms)
                   :gc_steps (if mps :null gc-steps)
                   :rss_start rss :rss_high peak
                   :conses (- (car after) (car before))
                   :string_units (- (nth 4 after) (nth 4 before))
                   :vector_cells (- (nth 2 after) (nth 2 before))
                   :times times)
             probe))))))))

(defun djot-gc-run ()
  "Run a workload in a disposable process with a policy chosen by the driver."
  (let* ((kind (intern (pop command-line-args-left)))
         (count (string-to-number (pop command-line-args-left)))
         (policy (pop command-line-args-left))
         (diagnostic (equal policy "messages"))
         (doc (if (eq kind 'split)
                  (apply #'concat (make-list 1000 "Edit this *paragraph*.\n\n"))
                (with-temp-buffer
                  (let ((coding-system-for-read 'utf-8-unix))
                    (insert-file-contents (getenv "DJOT_COPY_ARTICLE")))
                  (buffer-string)))))
    (unless (and (> count 0) (zerop (% count 40))
                 (memq kind '(edit split heading preview render)))
      (error "Invalid GC workload"))
    (with-temp-buffer
      (insert doc)
      (unwind-protect
          (progn
            (unless (eq kind 'render)
              (djot-mode)
              (setq-local font-lock-mode t)
              (font-lock-mode-internal t)
              (font-lock-ensure)
              (buffer-enable-undo))
            (cond
             ((equal policy "control")
              (djot-gc--control kind doc (djot-gc--sites kind)))
             ((or (equal policy "default") diagnostic)
              (djot-gc--sample kind doc count diagnostic))
             ((fboundp 'igc-info) (error "Use only default MPS settings"))
             (t
              (let* ((pair (split-string policy ","))
                     (gc-cons-threshold (string-to-number (car pair)))
                     (gc-cons-percentage (string-to-number (cadr pair))))
                (djot-gc--sample kind doc count nil)))))
        (unless (eq kind 'render) (font-lock-mode -1))))))

(provide 'bench-gc)
;;; bench-gc.el ends here
