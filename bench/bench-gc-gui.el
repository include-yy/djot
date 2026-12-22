;;; bench-gc-gui.el --- Windows GUI edit replay -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Only for the disposable -Q processes started by gc_gui.py.  The driver
;; addresses private character events to this frame without taking focus.
;; Leave fontification to redisplay.  Do not inspect the heap while timing.

;;; Code:

(require 'djot-mode)
(require 'djot-html nil t)
(declare-function djot-gc--sites "bench-gc" (kind))
(declare-function djot-gc--load-background "bench-gc" (file))
(declare-function djot-gc--rss "bench-gc" ())
(declare-function igc--process-messages "igc.c" ())

(defvar djot-gui--jobs nil)
(defvar djot-gui--kind nil)
(defvar djot-gui--doc nil)
(defvar djot-gui--sites nil)
(defvar djot-gui--rows nil)
(defvar djot-gui--index 0)
(defvar djot-gui--peak 0)
(defvar djot-gui--html nil)
(defvar djot-gui--pending nil)
(defvar djot-gui--background 0)
(defvar djot-gui--log-start nil)

(defun djot-gui--write (file data)
  "Publish DATA atomically to the parent process."
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (json-serialize data) nil "writing.tmp" nil 'silent)
    (rename-file "writing.tmp" file)))

(defun djot-gui--fail (err)
  (djot-gui--write "failed.json" (list :error (error-message-string err)))
  (kill-emacs 1))

(defun djot-gui--display ()
  "Record the actual frame after asynchronous size changes have settled."
  (unless (and (eq (frame-visible-p (selected-frame)) t) font-lock-mode
               (eq (window-buffer) (current-buffer)))
    (error "Expected a visible font-locked Djot buffer"))
  (vector (frame-parameter nil 'font) (frame-width) (frame-height)
          (frame-pixel-width) (frame-pixel-height)
          (display-pixel-width) (display-pixel-height)))

(defun djot-gui--position ()
  "Restore the next editing site outside the timed command."
  (goto-char (aref djot-gui--sites (% (/ djot-gui--index 20) 2)))
  (recenter)
  (redisplay))

(defun djot-gui--log ()
  "Enable messages after warmup, only in the separate diagnostic replay."
  (when (and (= djot-gui--index 40) (eq this-command 'djot-gui--edit))
    (igc--process-messages)
    (setq djot-gui--log-start (with-current-buffer (messages-buffer)
                                (point-max))
          inhibit-message t garbage-collection-messages t)
    (remove-hook 'pre-command-hook #'djot-gui--log t)))

(defun djot-gui--save-log ()
  (igc--process-messages)
  (setq garbage-collection-messages nil inhibit-message nil)
  (let ((lines (with-current-buffer (messages-buffer)
                 (buffer-substring-no-properties djot-gui--log-start
                                                 (point-max)))))
    (djot-gui--write (format "%s-log.json" djot-gui--kind)
                     (list :messages lines))
    (setq djot-gui--log-start nil)))

(defun djot-gui--ready ()
  (condition-case err
      (with-current-buffer (window-buffer)
        (djot-gui--position)
        (setq djot-gui--peak (djot-gc--rss))
        (djot-gui--write
         (format "%s-ready.json" djot-gui--kind)
         (list :pid (emacs-pid) :hwnd (frame-parameter nil 'window-id)
               :display (djot-gui--display) :background djot-gui--background
               :threshold gc-cons-threshold :percentage gc-cons-percentage
               :collector (if (fboundp 'igc-info) "mps" "classic"))))
    (error (djot-gui--fail err))))

(defun djot-gui--next ()
  (if (null djot-gui--jobs)
      (kill-emacs 0)
    (let ((job (pop djot-gui--jobs)))
      (setq djot-gui--kind (intern (car job))
            djot-gui--rows (make-vector (+ 40 (cadr job)) nil)
            djot-gui--index 0 djot-gui--html nil
            djot-gui--doc
            (if (eq djot-gui--kind 'split)
                (apply #'concat (make-list 1000 "Edit this *paragraph*.\n\n"))
              (with-temp-buffer
                (let ((coding-system-for-read 'utf-8-unix))
                  (insert-file-contents (getenv "DJOT_COPY_ARTICLE")))
                (buffer-string))))
      (dotimes (i (length djot-gui--rows))
        (aset djot-gui--rows i (make-vector 6 0)))
      (switch-to-buffer (generate-new-buffer "*Djot GUI replay*"))
      (insert djot-gui--doc)
      (djot-mode)
      (buffer-enable-undo)
      (setq djot-gui--sites (djot-gc--sites djot-gui--kind))
      (let ((map (make-sparse-keymap)))
        (set-keymap-parent map (current-local-map))
        (dotimes (i 16)
          (define-key map (vector (+ #xe000 i)) #'djot-gui--edit))
        (use-local-map map))
      (add-hook 'post-command-hook #'djot-gui--post 95 t)
      (when (equal (getenv "DJOT_GUI_MESSAGES") "1")
        (add-hook 'pre-command-hook #'djot-gui--log nil t))
      (run-at-time 0.15 nil #'djot-gui--ready))))

(defun djot-gui--finish ()
  (condition-case err
      (with-current-buffer (window-buffer)
        (when djot-gui--log-start (djot-gui--save-log))
        (let ((html (djot-render-html djot-gui--doc)))
          (unless (and (equal djot-gui--doc (buffer-substring-no-properties
                                            (point-min) (point-max)))
                       (equal (djot-parse djot-gui--doc) (djot-buffer-events))
                       (or (not (eq djot-gui--kind 'preview))
                           (equal html djot-gui--html)))
            (error "Text, events or HTML changed"))
          (djot-gui--write
           (format "%s.json" djot-gui--kind)
           (list :display (djot-gui--display) :rows djot-gui--rows
                 :sha256 (secure-hash 'sha256 html) :rss djot-gui--peak)))
        (kill-buffer (current-buffer))
        (djot-gui--next))
    (error (djot-gui--fail err))))

(defun djot-gui--edit ()
  "Execute one edit in the normal command loop."
  (interactive)
  (let ((now (car (time-convert nil 1000000))))
    (condition-case err
        (let* ((i djot-gui--index)
               (row (aref djot-gui--rows i)))
          (unless (and (= last-command-event (+ #xe000 (% i 16)))
                       (not djot-gui--pending))
            (error "Step %d received %S (keys %S, pending %S)"
                   i last-command-event (this-command-keys-vector)
                   djot-gui--pending))
          (setq djot-gui--pending row)
          (aset row 0 now)
          (aset row 3 gcs-done)
          (cond
           ((eq djot-gui--kind 'split)
            (if (zerop (% i 2)) (insert "\n\n") (delete-char -2)))
           ((< (% i 20) 10)
            (let ((last-command-event ?x)) (self-insert-command 1)))
           (t (delete-char -1)))
          (when (eq djot-gui--kind 'preview)
            (setq djot-gui--html (djot-events-to-html (djot-buffer-events)))))
      (error (djot-gui--fail err)))))

(defun djot-gui--post ()
  "Finish the sample late in post-command-hook, before returning to input."
  (when djot-gui--pending
    (condition-case err
        (let* ((row djot-gui--pending)
               (before (car (time-convert nil 1000000)))
               (drawn (redisplay))
               (end (car (time-convert nil 1000000))))
          (aset row 1 before)
          (aset row 2 end)
          (aset row 4 gcs-done)
          (aset row 5 (if (get-text-property (1- (point)) 'fontified) 1 0))
          (unless (and drawn (eq (frame-visible-p (selected-frame)) t)
                       (pos-visible-in-window-p (point)))
            (error "Point outside the visible frame at %d" djot-gui--index))
          (setq djot-gui--pending nil djot-gui--index (1+ djot-gui--index))
          (when (zerop (% djot-gui--index 20))
            (setq djot-gui--peak (max djot-gui--peak (djot-gc--rss)))
            (cond
             ((= djot-gui--index (length djot-gui--rows))
              (run-at-time 0.01 nil #'djot-gui--finish))
             ((not (memq djot-gui--kind '(split heading)))
              (djot-gui--position)))))
      (error (djot-gui--fail err)))))

(defun djot-gui--init ()
  (condition-case err
      (progn
        (make-frame-invisible nil t)
        (modify-frame-parameters
         nil '((no-focus-on-map . t) (no-accept-focus . t)
               (title . "Djot GUI benchmark") (font . "Consolas-11")))
        (make-frame-visible)
        (set-frame-size nil 84 24)
        (set-frame-position nil 22 22)
        (setq djot-gui--jobs
              (json-parse-string (getenv "DJOT_GUI_JOBS") :array-type 'list))
        (when (file-exists-p "background.json")
          (setq djot-gui--background
                (djot-gc--load-background "background.json")))
        (djot-gui--next))
    (error (djot-gui--fail err))))

(defun djot-gui-start ()
  "Start only in the GUI child launched by gc_gui.py."
  (unless (and (eq window-system 'w32) (getenv "DJOT_GUI_JOBS")
               (file-equal-p default-directory (getenv "DJOT_GUI_DIR")))
    (error "Run via gc_gui.py"))
  (add-hook 'emacs-startup-hook
            (lambda () (run-at-time 0.1 nil #'djot-gui--init))))

(provide 'bench-gc-gui)
;;; bench-gc-gui.el ends here
