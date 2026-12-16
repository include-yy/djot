;;; bench-gc-idle.el --- Isolated GUI MPS settings -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run only via gc_idle.py.  The C step setting and the Lisp idle timer
;; are independent.  Apply one change before warmup in each new process.

;;; Code:

(declare-function igc-info "igc.c" ())
(declare-function igc--collect "igc.c" (&optional incremental))
(declare-function igc--process-messages "igc.c" ())
(declare-function igc--set-pause-time "igc.c" (seconds))
(declare-function igc-start-idle-timer "igc" ())
(declare-function djot-gui--write "bench-gc-gui" (file data))
(declare-function djot-gui--fail "bench-gc-gui" (err))
(defvar igc-step-interval)
(defvar igc--idle-timer)
(defvar igc--idle-delay)
(defvar igc--step-interval)

(defun djot-idle-setup ()
  "Select and verify the requested policy in the disposable GUI child."
  (unless (and (eq window-system 'w32) (fboundp 'igc-info)
               (getenv "DJOT_GUI_DIR")
               (file-equal-p default-directory (getenv "DJOT_GUI_DIR")))
    (error "Run via gc_idle.py"))
  (require 'igc)
  (let ((policy (getenv "DJOT_IDLE_POLICY")))
    (pcase policy
      ("default" nil)
      ("step" (setq igc-step-interval 0.002))
      ("timer" (igc-start-idle-timer))
      ("pause" (igc--set-pause-time 0.002))
      (_ (error "Unknown MPS policy")))
    ;; Never walk the arena in a timed replay.
    (unless (and (equal igc-step-interval (if (equal policy "step") 0.002 0))
                 (eq (timerp igc--idle-timer) (equal policy "timer"))
                 (= igc--idle-delay 1.0) (= igc--step-interval 0.01)
                 (= (nth 2 (assoc "pause-time" (igc-info)))
                    (if (equal policy "pause") 0.002 0.01)))
      (error "Unexpected IGC settings for %s" policy))))

;; Positive control only.  No forced collection or advice in latency runs.
(defvar djot-idle--from nil)
(defvar djot-idle--readings nil)
(defvar djot-idle--steps nil)

(defun djot-idle--trace (fn interval multiplier)
  "Record when the optional Lisp timer asks MPS for work."
  (let* ((idle (float-time (current-idle-time)))
         (start (current-time))
         (work (funcall fn interval multiplier)))
    (push (vector idle interval multiplier (if work 1 0)
                  (float-time (time-since start)))
          djot-idle--steps)
    work))

(defun djot-idle--read (target)
  "Count messages seen by TARGET seconds of idleness."
  (condition-case err
      (progn
        (igc--process-messages)
        (with-current-buffer (messages-buffer)
          (push (vector target (float-time (current-idle-time))
                        (how-many "GC start:" djot-idle--from (point-max))
                        (how-many "GC end:" djot-idle--from (point-max))
                        (length djot-idle--steps))
                djot-idle--readings))
        (when (= target 1.2)
          (djot-gui--write
           "probe.json"
           (list :readings (vconcat (nreverse djot-idle--readings))
                 :steps (vconcat (nreverse djot-idle--steps))))
          (kill-emacs 0)))
    (error (djot-gui--fail err))))

(defun djot-idle--request ()
  (condition-case err
      (progn
        (igc--process-messages)
        (setq djot-idle--from (with-current-buffer (messages-buffer)
                                (point-max))
              garbage-collection-messages t inhibit-message t)
        (igc--collect t)
        (djot-idle--read 0.05))
    (error (djot-gui--fail err))))

(defun djot-idle-probe ()
  "Start a known incremental collection early in one GUI idle period."
  (djot-idle-setup)
  (advice-add 'igc--arena-step :around #'djot-idle--trace)
  (run-with-idle-timer 0.05 nil #'djot-idle--request)
  (dolist (target '(0.25 0.9 1.2))
    (run-with-idle-timer target nil #'djot-idle--read target)))

(provide 'bench-gc-idle)
;;; bench-gc-idle.el ends here
