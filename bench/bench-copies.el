;;; bench-copies.el --- Editing allocation probes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Invoke via bench/copies.py, which builds private bytecode copies.

;;; Code:

(require 'djot-mode)
(require 'djot-html nil t)
(require 'jit-lock)
(defvar djot-copy--counts nil)
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--repeat "bench-scaling" (n s))

(defun djot-copy--prepare (name)
  "Build NAME and position point at a repeatable insertion site."
  (pcase name
    ((or 'intro 'body 'split)
     (let ((coding-system-for-read 'utf-8-unix))
       (insert-file-contents (getenv "DJOT_COPY_ARTICLE")))
     (goto-char 1)
     (forward-line (if (eq name 'intro) 2 81))
     (forward-char (if (eq name 'intro) 24 26)))
    (_
     (let* ((pad (make-string 90 ?x))
            (line (pcase name
                    ('quote (concat "> > Text *bold* " pad "\n"))
                    ('table (concat "| a\\|b | *bold* | " pad " |\r\n"))
                    ('list (concat "- Text *bold* " pad "\n"))
                    ('wrap (concat "  text *word* " pad "\r\n")))))
       (if (eq name 'single)
           (insert "Text *bold* " (make-string 4096 ?x) "\n")
         (when (eq name 'wrap) (insert "First *word*\r\n"))
         (insert (djot-bench--repeat 40 line)))
       (goto-char (/ (point-max) 2))
       (search-forward "xxxxx")))))

(defun djot-copy--insert (name)
  (insert (if (eq name 'split) "\n" "x"))
  (font-lock-ensure (1- (point)) (point)))

(defun djot-copy--undo ()
  (delete-char -1)
  (font-lock-ensure (1- (point)) (point))
  (sleep-for 0.001))

(defun djot-copy--case (name profile)
  (with-temp-buffer
    (djot-copy--prepare name)
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (font-lock-ensure)
          (djot-copy--insert name)
          (djot-copy--undo)
          (let* ((gc-cons-threshold (* 64 1024 1024))
                 (size (buffer-size))
                 (base (djot-bench--event-allocations nil #'ignore))
                 (djot-copy--counts (and profile (make-vector 5 0)))
                 (alloc (djot-bench--event-allocations
                         name #'djot-copy--insert))
                 (copies djot-copy--counts)
                 times)
            (setq djot-copy--counts nil)
            (unless (equal (djot-buffer-events)
                           (djot-parse (buffer-substring-no-properties
                                        (point-min) (point-max))))
              (error "Changed events for %s" name))
            (djot-copy--undo)
            (unless profile
              (dotimes (_ 11)
                (push (djot-bench--elapsed name 1 #'djot-copy--insert nil)
                      times)
                (djot-copy--undo)))
            (princ (format "%s,%s,%d,%s,%s\n" emacs-version name size
                           (mapconcat
                            (lambda (x) (number-to-string (- x (pop base))))
                            alloc ",")
                           (if profile
                               (mapconcat #'number-to-string copies ",")
                             (format "%.5f" (nth 5 (sort times #'<))))))))
      (font-lock-mode -1))))

(defun djot-copy-run ()
  "Trace selected copy sites or measure the uninstrumented edit."
  (let ((profile (equal (pop command-line-args-left) "trace")))
    (dolist (name '(intro body split single wrap quote list table))
      (djot-copy--case name profile))))

(defun djot-copy--pair (name)
  "Insert and remove one character, servicing outstanding JIT work."
  (insert (if (eq name 'split) "\n" "x"))
  (font-lock-ensure)
  (delete-char -1)
  (font-lock-ensure))

(defun djot-copy-paired ()
  "Alternate libraries in one process.  Report milliseconds per edit."
  (let ((gc-cons-threshold (* 64 1024 1024))
        (base (pop command-line-args-left))
        (current (pop command-line-args-left)))
    (dotimes (round 12)
      (dolist (dir (if (zerop (% round 2)) (list base current)
                     (list current base)))
        (dolist (lib '("djot.elc" "djot-incremental.elc"))
          (load (expand-file-name lib dir) nil t t))
        (dolist (name '(intro body split))
          (with-temp-buffer
            (djot-copy--prepare name)
            (djot-mode)
            (setq-local font-lock-mode t)
            (font-lock-mode-internal t)
            (unwind-protect
                (progn
                  (font-lock-ensure)
                  (djot-copy--pair name)
                  (let* ((count (if (eq name 'split) 4 24))
                         (ms (djot-bench--elapsed
                              name count #'djot-copy--pair nil)))
                    (princ (format "%s,%d,%s,%s,%.6f\n" emacs-version
                                   (1+ round) (file-name-nondirectory dir)
                                   name (/ ms 2)))))
              (font-lock-mode -1))))))))

(defun djot-copy-signatures ()
  "Compare event, HTML and position data across private library builds."
  (let* ((gc-cons-threshold (* 64 1024 1024))
         (coding-system-for-read 'utf-8-unix)
         (docs (with-temp-buffer
                 (insert-file-contents (pop command-line-args-left))
                 (json-parse-buffer))))
    (mapc
     (lambda (doc)
       (let ((events (djot-parse doc)) (html (djot-render-html doc))
             (print-level nil) (print-length nil) rows)
         (with-temp-buffer
           (insert doc)
           (djot-incremental-mode 1)
           (djot-block-at-point)
           (unless (and (equal events (djot-buffer-events))
                        (equal html (djot-events-to-html events)))
             (error "Buffer and parser disagree"))
           (djot--map-source-blocks
            1 (point-max) (lambda (base data) (push (cons base data) rows)))
           (let ((s (prin1-to-string
                     (list events html
                           (djot--cache-blocks djot--edit-cache) rows))))
             (princ (secure-hash 'sha256 (encode-coding-string s 'utf-8-unix)))
             (terpri)))))
     docs)))

(defun djot-copy-burst ()
  "Observe automatic collections under the batch process's own settings."
  (dolist (name '(intro body))
    (with-temp-buffer
      (djot-copy--prepare name)
      (djot-mode)
      (setq-local font-lock-mode t)
      (font-lock-mode-internal t)
      (unwind-protect
          (progn
            (font-lock-ensure)
            (garbage-collect)
            (let ((n gcs-done) (elapsed gc-elapsed) times)
              (dotimes (i 200)
                (let ((start (current-time)))
                  (if (< (% i 20) 10) (insert "x") (delete-char -1))
                  (font-lock-ensure (1- (point)) (point))
                  (push (* 1000 (float-time (time-since start))) times))
                ;; Run JIT redisplay timers between simulated keystrokes.
                (sleep-for 0.001))
              (setq times (sort times #'<))
              (princ (format "%s,%s,%d,%.1f,%d,%.4f,%.4f,%.4f\n"
                             emacs-version name gc-cons-threshold
                             gc-cons-percentage (- gcs-done n)
                             (* 1000 (- gc-elapsed elapsed))
                             (nth 99 times) (nth 189 times)))))
        (font-lock-mode -1)))))

;;;; Lifetime of a small result after its input goes out of scope

(defvar djot-copy--held nil)

(defun djot-copy--retain (kind weak)
  "Keep only the result of reading the final 16 characters of each input."
  ;; End on an untracked small input.  Conservative stack scanning can
  ;; otherwise retain the last temporary string even after its frame exits.
  (dotimes (i 5)
    (let* ((text (make-string (if (= i 4) 32 (* 1024 1024)) (+ ?a i)))
           (end (length text)) (beg (- end 16)))
      (puthash text i weak)
      (when (= i 4) (remhash text weak))
      (push (pcase kind
              ('copy (substring text beg end))
              ('view (vector text beg end))
              ('inline (djot--push-inlines text nil nil nil beg end)))
            djot-copy--held)))
  (pop djot-copy--held))

(defun djot-copy--live-bytes ()
  (garbage-collect)
  (nth 2 (assq 'string-bytes (garbage-collect))))

(defun djot-copy-lifetime ()
  "Report live source objects and GC string bytes for four small results."
  (dolist (kind '(copy view inline))
    (let* ((weak (make-hash-table :test 'eq :weakness 'key))
           (djot-copy--held nil)
           (before (djot-copy--live-bytes))
           (counts (djot-bench--event-allocations
                    kind (lambda (k) (djot-copy--retain k weak))))
           (held (djot-copy--live-bytes))
           (live (hash-table-count weak)))
      (setq djot-copy--held nil)
      (let ((after (djot-copy--live-bytes)))
        (princ (format "%s,%s,%d,%d,%d,%d,%d\n" emacs-version kind
                       (nth 1 counts) live (hash-table-count weak)
                       (- held before) (- after before)))))))

(defun djot-copy--read-slice (text)
  (djot--push-inlines text nil nil t 2 (length text)))

(defun djot-copy--strip-indent (text indent)
  "Strip up to INDENT leading spaces or one tab from TEXT."
  (let ((i 0) (len (length text)))
    (while (and (< i len) (< i indent) (eq (aref text i) ?\s))
      (setq i (1+ i)))
    (when (and (zerop i) (> indent 0) (< i len) (eq (aref text i) ?\t))
      (setq i 1))
    (if (zerop i) text (substring text i))))

(defsubst djot-copy--trim-left-hws (str)
  "Strip leading spaces and tabs from STR for the second prefix copy."
  (let ((i 0) (len (length str)))
    (while (and (< i len) (djot--hspace-p (aref str i)))
      (setq i (1+ i)))
    (if (zerop i) str (substring str i))))

(defun djot-copy--read-trimmed (text)
  (let ((body (djot-copy--strip-indent text 1)))
    (djot--push-inlines (djot-copy--trim-left-hws body) nil nil t)))

(defun djot-copy-slices ()
  "Compare two successive prefix copies with a bounded inline read."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (dolist (size '(64 1024 16384))
      (let ((text (concat "  A *word* " (make-string size ?文))))
        (unless (equal (djot-copy--read-trimmed text)
                       (djot-copy--read-slice text))
          (error "Different events with a nonzero inline start"))
        (dolist (op '(djot-copy--read-trimmed djot-copy--read-slice))
          (funcall op text)
          (let ((zero (djot-bench--event-allocations nil #'ignore))
                (alloc (djot-bench--event-allocations text op))
                times)
            (dotimes (_ 7)
              (push (djot-bench--elapsed text 40 op nil) times))
            (princ (format "%s,%d,%s,%.6f,%s\n" emacs-version
                           (length text) op (nth 3 (sort times #'<))
                           (mapconcat
                            (lambda (x) (number-to-string (- x (pop zero))))
                            alloc ",")))))))))

;;; bench-copies.el ends here
