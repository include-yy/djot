;;; bench-gc-allocator.el --- Windows heaps -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run only in gc_allocator.py workers.  Measure the optional mimalloc
;; purge after the replay, without requesting any additional Lisp GC.

;;; Code:

(declare-function igc-info "igc.c" ())
(declare-function mimalloc-collect "alloc.c" (&optional force))
(declare-function djot-gc-run "bench-gc" ())
(declare-function djot-gen-run "bench-gc-gen" ())

(defun djot-allocator--code (fn)
  (let ((code (symbol-function fn)))
    (cond ((byte-code-function-p code) "byte")
          ((native-comp-function-p code) "native")
          (t "other"))))

(defun djot-allocator-environment ()
  "Check the loaded code, including library differences between installs."
  (dolist (fn '(djot-parse djot-buffer-events djot-mode djot-gc-run
                djot-gen-run djot-allocator-run))
    (unless (byte-code-function-p (symbol-function fn))
      (error "Expected bytecode for %s" fn)))
  (time-since (current-time))
  (princ
   (json-serialize
    (list :mi (if (subrp (symbol-function 'mimalloc-collect)) 1 0)
          :idle (if (bound-and-true-p mi-idle-mode) 1 0)
          :units (nth 1 (assoc "PVEC_NATIVE_COMP_UNIT" (igc-info)))
          :jit (djot-allocator--code 'jit-lock-fontify-now)
          :timer (djot-allocator--code 'time-since)))))

(defun djot-allocator--memory ()
  "Return working set and private commit in KiB on Windows."
  (let ((attrs (process-attributes (emacs-pid))))
    (vector (cdr (assq 'rss attrs)) (cdr (assq 'vsize attrs)))))

(defun djot-allocator--pool (n)
  "Keep N small buffers alive, then destroy them in a permuted order."
  (let ((bufs (make-vector n nil))
        (times (make-vector n 0))
        (chunk (make-string 1024 ?x))
        live)
    (dotimes (_ 40) (with-temp-buffer (insert chunk)))
    (dotimes (i n)
      (let ((name (format " *Djot pool %d*" i))
            (start (current-time)))
        (with-current-buffer (aset bufs i (generate-new-buffer name))
          (buffer-disable-undo)
          (insert chunk))
        (aset times i (* 1000 (float-time (time-subtract nil start))))))
    (setq live (djot-allocator--memory))
    (dotimes (i n)
      (let* ((j (% (* 37 i) n)) (buf (aref bufs j)))
        (unless (and (buffer-live-p buf) (= (buffer-size buf) 1024))
          (error "Damaged buffer %d" j))
        (let ((start (current-time)))
          (unless (kill-buffer buf) (error "Cannot release buffer"))
          (aset times j (+ (aref times j)
                           (* 1000 (float-time (time-subtract nil start))))))))
    (princ (json-serialize (list :times times :live live)))))

(defun djot-allocator--buffers (kind n)
  "Replay short-lived buffers or incremental appends, measuring N steps."
  (let* ((grow (not (eq kind 'temp)))
         (capacity (when (eq kind 'ramp) (make-vector n 0)))
         (chunk (make-string (if grow 65536 1024) ?x))
         (times (make-vector n 0))
         live)
    (dotimes (_ 40) (with-temp-buffer (insert chunk)))
    (with-temp-buffer
      (dotimes (i n)
        (let ((start (current-time)))
          (if grow (insert chunk) (with-temp-buffer (insert chunk)))
          (aset times i (* 1000 (float-time (time-subtract nil start))))
          (when capacity
            ;; Same unibyte payload and anchor as enlarge_buffer_text.
            (aset capacity i (+ (buffer-size) (gap-size) 1)))))
      (unless (= (buffer-size) (if grow (* n 65536) 0))
        (error "Unexpected final buffer size"))
      (when capacity
        (goto-char (point-min))
        (unless (= (skip-chars-forward "x") (buffer-size))
          (error "Changed buffer contents")))
      (setq live (djot-allocator--memory)))
    (princ (json-serialize (list :times times :live live
                                 :capacity (or capacity :null))))))

(defun djot-allocator-run ()
  "Write workload data followed by untimed memory checkpoints."
  (unless (and noninteractive (eq system-type 'windows-nt)
               (fboundp 'igc-info))
    (error "Expected Windows batch Emacs with MPS"))
  ;; Loading time-date on the first sample can cost milliseconds.
  (time-since (current-time))
  (let ((kind (intern (pop command-line-args-left))))
    (princ "[")
    (pcase kind
      ('pool (djot-allocator--pool
              (string-to-number (pop command-line-args-left))))
      ((or 'temp 'grow 'ramp)
       (djot-allocator--buffers
        kind (string-to-number (pop command-line-args-left))))
      ('index (djot-gen-run))
      ('djot (djot-gc-run))
      (_ (error "Unknown workload %s" kind)))
    (let ((end (djot-allocator--memory)) (ms :null) (after :null))
      (when (fboundp 'mimalloc-collect)
        (let ((start (current-time)))
          (mimalloc-collect t)
          (setq ms (* 1000 (float-time (time-subtract nil start)))))
        (setq after (djot-allocator--memory)))
      (princ ",")
      (princ (json-serialize (list :end end :purge_ms ms :after after)))
      (princ "]"))))

(provide 'bench-gc-allocator)
;;; bench-gc-allocator.el ends here
