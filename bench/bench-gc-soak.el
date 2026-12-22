;;; bench-gc-soak.el --- Exercise editor lifetimes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Only run via gc_soak.py in a disposable GUI process.  Each private
;; command performs a burst of edits, then returns to the real idle loop.
;; Validation runs between timed operations and can affect subsequent GC.

;;; Code:

(require 'djot-mode)
(require 'djot-html nil t)
(require 'jit-lock)
(declare-function igc--collect "igc.c" (&optional incremental))
(declare-function igc--process-messages "igc.c" ())
(declare-function djot-gc--sites "bench-gc" (kind))
(declare-function djot-e3--check "bench-e3" (snapshot saved))
(declare-function djot-mode-test--check-cleanup "djot-mode-tests" ())
(declare-function djot-mode-test--faces "djot-mode-tests" ())
(declare-function djot-mode-test--fresh-faces "djot-mode-tests" ())

(defvar djot-soak--cycle 0)
(defvar djot-soak--limit nil)
(defvar djot-soak--main nil)
(defvar djot-soak--text nil)
(defvar djot-soak--docs nil)
(defvar djot-soak--buffers nil)
(defvar djot-soak--original nil)
(defvar djot-soak--saved nil)
(defvar djot-soak--times nil)
(defvar djot-soak--step 0)
(defvar djot-soak--idle nil)
(defvar djot-soak--posted nil)
(defvar djot-soak--out nil)
(defvar djot-soak--seen nil)
(defvar djot-soak--gcs nil)
(defvar djot-soak--digest nil)
(defvar djot-soak--log nil)

(defun djot-soak--write (row)
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (concat (json-serialize row) "\n") nil
                  djot-soak--out t 'silent)))

(defun djot-soak--fail (err)
  (djot-soak--write
   (list :cycle djot-soak--cycle :step djot-soak--step
         :error (error-message-string err)))
  (kill-emacs 1))

(defun djot-soak--memory ()
  (let ((attrs (process-attributes (emacs-pid))))
    (list :rss (cdr (assq 'rss attrs)) :private (cdr (assq 'vsize attrs))
          :weak (hash-table-count djot-soak--seen)
          :gcs (if (fboundp 'igc-info) :null (- gcs-done djot-soak--gcs)))))

(defmacro djot-soak--time (&rest body)
  "Time BODY in microseconds.  Return its value."
  (declare (indent 0))
  (let ((start (make-symbol "start")))
    `(let ((,start (current-time)))
       (prog1 (progn ,@body)
         (aset djot-soak--times djot-soak--step
               (car (time-convert (time-subtract nil ,start) 1000000)))
         (setq djot-soak--step (1+ djot-soak--step))))))

(defun djot-soak--mode ()
  (djot-mode)
  (unless font-lock-mode
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t))
  (font-lock-ensure))

(defun djot-soak--open (i)
  "Open article I with a full event and source cache."
  (let ((buf (generate-new-buffer " *Djot soak*")))
    (with-current-buffer buf
      (buffer-disable-undo)
      (insert (aref djot-soak--docs i))
      (djot-soak--mode)
      (djot-buffer-events)
      (djot--map-source-blocks (point-min) (point-max) #'ignore)
      (add-hook 'kill-buffer-hook #'djot-mode-test--check-cleanup 90 t))
    buf))

(defun djot-soak--rotate ()
  "Replace five of fifty buffers and check the old snapshots after death."
  (dotimes (j 5)
    (let* ((i (% (+ (* 5 djot-soak--cycle) j) 50))
           (old (aref djot-soak--buffers i))
           (events (with-current-buffer old (djot-buffer-events))))
      (puthash events t djot-soak--seen)
      (unless (djot-soak--time (kill-buffer old)) (error "Kill failed"))
      (let ((new (djot-soak--time (djot-soak--open i))))
        (aset djot-soak--buffers i new)
        (unless (and (not (buffer-live-p old))
                     (equal events (with-current-buffer new
                                     (djot-buffer-events))))
          (error "Changed closed snapshot %d" i))))))

(defun djot-soak--check (snapshot saved)
  "Compare the main buffer with independent fresh reads."
  (djot-e3--check snapshot saved)
  (unless (equal (djot-mode-test--faces) (djot-mode-test--fresh-faces))
    (error "Changed faces at %d" (point)))
  (unless (equal-including-properties djot-soak--original djot-soak--saved)
    (error "Initial snapshot changed")))

(defun djot-soak--paint ()
  (font-lock-ensure (max 1 (1- (point))) (min (point-max) (1+ (point)))))

(defun djot-soak--edits ()
  "Replay 100 undo groups in the main document."
  (let ((sites (djot-gc--sites 'edit))
        (heading (save-excursion (goto-char 1) (line-end-position)))
        snapshot saved)
    (dotimes (i 100)
      (goto-char (if (= (% i 20) 19) heading
                   (aref sites (% (+ i djot-soak--cycle) 2))))
      (undo-boundary)
      (dotimes (j 7)
        (djot-soak--time
          (self-insert-command 1 (aref "x*a界*b_" j))
          (djot-soak--paint)))
      (djot-soak--time
        (delete-char -1)
        (djot-soak--paint))
      (let ((preview (djot-soak--time
                       (djot-events-to-html (djot-buffer-events)))))
        (when (= i (aref [0 1 19] (% djot-soak--cycle 3)))
          (setq snapshot (djot-buffer-events)
                saved (djot-parse (buffer-substring-no-properties
                                   (point-min) (point-max))))
          (unless (equal preview (djot-events-to-html saved))
            (error "Stale preview"))
          (setq djot-soak--digest (secure-hash 'sha256 preview))
          (djot-soak--check snapshot saved)))
      (djot-soak--time
        (undo-boundary)
        (let ((last-command 'self-insert-command)
              (inhibit-message t)
              (message-log-max (and djot-soak--log message-log-max)))
          (undo-only 1))
        (djot-soak--paint))
      (unless (= (buffer-size) (length djot-soak--text))
        (error "Undo did not restore length")))
    (unless (equal djot-soak--text (buffer-substring-no-properties
                                   (point-min) (point-max)))
      (error "Undo did not restore text"))
    (djot-soak--check snapshot saved)
    (djot-soak--time
      (text-mode)
      (djot-mode-test--check-cleanup)
      (djot-soak--mode)
      (buffer-enable-undo))
    (djot-soak--check snapshot saved)))

(defun djot-soak--finish ()
  (when djot-soak--log
    (igc--process-messages)
    (setq garbage-collection-messages nil)
    (with-current-buffer (messages-buffer)
      (djot-soak--write
       (list :starts (how-many "GC start:" djot-soak--log (point-max))
             :ends (how-many "GC end:" djot-soak--log (point-max))
             :minor (how-many "start a minor collection" djot-soak--log
                              (point-max))))))
  (mapc #'kill-buffer djot-soak--buffers)
  (unless (kill-buffer djot-soak--main) (error "Cannot close main buffer"))
  (when (seq-some #'buffer-live-p djot-soak--buffers)
    (error "Live background buffers"))
  (unless (equal-including-properties djot-soak--original djot-soak--saved)
    (error "Closed main snapshot changed"))
  (let ((closed (djot-soak--memory)))
    (if (fboundp 'igc-info)
        (progn (igc--collect) (igc--process-messages))
      (garbage-collect))
    (djot-soak--write (list :closed closed :collected (djot-soak--memory))))
  (kill-emacs 0))

(defun djot-soak--wake ()
  (setq djot-soak--idle (float-time (current-idle-time))
        djot-soak--posted (current-time)
        unread-command-events (list 'djot-soak)))

(defun djot-soak--burst ()
  "Run one burst and return to the command loop for a real idle period."
  (interactive)
  (condition-case err
      (let ((wait (car (time-convert (time-subtract nil djot-soak--posted)
                                     1000000))))
        (setq djot-soak--step 0)
        (with-current-buffer djot-soak--main
          (djot-soak--edits))
        (djot-soak--rotate)
        (unless (= djot-soak--step 1011) (error "Wrong step count"))
        (djot-soak--write
         (list :cycle djot-soak--cycle :idle djot-soak--idle :wait wait
               :preview djot-soak--digest :threshold gc-cons-threshold
               :percentage gc-cons-percentage
               :memory (djot-soak--memory) :times djot-soak--times))
        (when (and (zerop djot-soak--cycle) (getenv "DJOT_SOAK_LOG"))
          (igc--process-messages)
          (setq djot-soak--log (with-current-buffer (messages-buffer)
                                 (point-max))
                inhibit-message t message-log-max 10000
                garbage-collection-messages t))
        (if (= djot-soak--cycle djot-soak--limit)
            (djot-soak--finish)
          (setq djot-soak--cycle (1+ djot-soak--cycle))
          (run-with-idle-timer (if (zerop (% djot-soak--cycle 6)) 1.2 0.05)
                               nil #'djot-soak--wake)))
    (error (djot-soak--fail err))))

(defun djot-soak--setup ()
  (condition-case err
      (progn
        (setq djot-soak--times (make-vector 1011 0)
              djot-soak--seen (make-hash-table :test 'eq :weakness 'key)
              djot-soak--gcs gcs-done
              djot-soak--buffers (make-vector 50 nil)
              djot-soak--docs
              (with-temp-buffer
                (let ((coding-system-for-read 'utf-8-unix))
                  (insert-file-contents "articles.json"))
                (json-parse-buffer)))
        (dotimes (i 50)
          (aset djot-soak--buffers i (djot-soak--open i)))
        (setq djot-soak--main (generate-new-buffer " *Djot main*"))
        (with-current-buffer djot-soak--main
          (let ((coding-system-for-read 'utf-8-unix))
            (insert-file-contents "why.dj"))
          (setq djot-soak--text (buffer-string)
                djot-soak--saved (djot-parse djot-soak--text))
          (djot-soak--mode)
          (buffer-enable-undo)
          (setq djot-soak--original (djot-buffer-events))
          (add-hook 'kill-buffer-hook #'djot-mode-test--check-cleanup 90 t))
        (global-set-key [djot-soak] #'djot-soak--burst)
        (run-with-idle-timer 0.05 nil #'djot-soak--wake))
    (error (djot-soak--fail err))))

(defun djot-soak-start ()
  "Start a disposable worker only when launched by gc_soak.py."
  (unless (and (eq window-system 'w32) (getenv "DJOT_SOAK_OUT")
               (file-equal-p default-directory (getenv "DJOT_SOAK_DIR")))
    (error "Use gc_soak.py"))
  (setq djot-soak--limit (string-to-number (getenv "DJOT_SOAK_CYCLES"))
        djot-soak--out (getenv "DJOT_SOAK_OUT"))
  (add-hook 'emacs-startup-hook #'djot-soak--setup))

(provide 'bench-gc-soak)
;;; bench-gc-soak.el ends here
