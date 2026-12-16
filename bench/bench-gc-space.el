;;; bench-gc-space.el --- Buffer memory checkpoints -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run via gc_space.py.  Load the same Djot bytecode after the empty worker
;; checkpoint.  A natural run does not walk the heap until the final check.

;;; Code:

(declare-function djot-incremental-mode "djot-incremental" (&optional arg))
(declare-function djot-buffer-events "djot-incremental" ())
(declare-function djot--map-source-blocks "djot-incremental"
                  (beg end function &optional items offset))
(declare-function djot-parse "djot" (text))
(declare-function igc-info "igc.c" ())
(declare-function igc--collect "igc.c" (&optional incremental))
(declare-function igc--process-messages "igc.c" ())
(declare-function igc--describe-arena "igc.c" ())
(defvar djot--edit-paths)

(defvar djot-space--buffers nil)
(defvar djot-space--weak nil)
(defvar djot-space--verify nil)
(defvar djot-space--quiet nil)
(defvar-local djot-space--digest nil)

(defun djot-space--open (start end)
  "Read the numbered articles [START, END) directly into fresh buffers."
  (while (< start end)
    (let ((buf (generate-new-buffer " *Djot memory*")))
      (push buf djot-space--buffers)
      (with-current-buffer buf
        (buffer-disable-undo)
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents (format "%d.dj" start)))
        (setq djot-space--digest (secure-hash 'sha256 buf))))
    (setq start (1+ start))))

(defun djot-space--close (n)
  "Close N articles without explicitly clearing their caches."
  (dotimes (_ n)
    (unless (kill-buffer (pop djot-space--buffers))
      (error "Failed to kill article"))))

(defun djot-space--index ()
  "Materialize the current snapshot and all lazy source indexes."
  (djot-buffer-events)
  (djot--map-source-blocks (point-min) (point-max) #'ignore)
  (unless (and djot--edit-paths (> (hash-table-count djot--edit-paths) 0))
    (error "Missing source indexes")))

(defun djot-space--edit (undo)
  "Run identical reversible edit bursts with and without UNDO."
  (let ((payload (make-string 512 ?x)))
    (dolist (buf djot-space--buffers)
      (with-current-buffer buf
        (when undo (buffer-enable-undo))
        (goto-char (point-max))
        (dotimes (_ 32)
          (insert payload)
          (when undo (undo-boundary))
          (delete-char -512)
          (when undo (undo-boundary)))
        (unless (equal djot-space--digest (secure-hash 'sha256 buf))
          (error "Changed article"))
        (djot-space--index)
        (when djot-space--verify
          (unless (equal (djot-buffer-events) (djot-parse (buffer-string)))
            (error "Incremental events differ from a fresh parse")))
        (when (and undo (not djot-space--quiet))
          (unless (consp buffer-undo-list) (error "Missing history"))
          ;; Only weakly observe the three roots at the high-water mark.
          (puthash (djot-buffer-events) t (aref djot-space--weak 0))
          (puthash djot--edit-paths t (aref djot-space--weak 1))
          (puthash buffer-undo-list t (aref djot-space--weak 2)))))))

(defun djot-space--objects (info)
  "Sum MPS object bytes, excluding padding, forwarding and subtype rows."
  (let ((total 0))
    (dolist (row info total)
      (when (and (string-prefix-p "IGC_OBJ_" (car row))
                 (not (member (car row) '("IGC_OBJ_PAD" "IGC_OBJ_FWD"))))
        (setq total (+ total (nth 2 row)))))))

(defun djot-space--sample (cycle phase force)
  "Report process and arena counters for CYCLE and PHASE after optional FORCE."
  (let* ((text 0) (gap 0) (undo 0)
         (mps (fboundp 'igc-info))
         (classic (when force
                    (if mps
                        (progn (igc--collect) (igc--process-messages) nil)
                      (garbage-collect))))
         (attrs (process-attributes (emacs-pid)))
         (info (and force mps (igc-info)))
         (conses (cond (info (nth 1 (assoc "IGC_OBJ_CONS" info)))
                       (classic (nth 2 (assq 'conses classic)))
                       (t :null))))
    ;; The Windows build writes numeric arena fields to stderr.  This
    ;; diagnostic does not park the arena as igc-info would.
    (when (and mps (not djot-space--quiet)) (igc--describe-arena))
    (dolist (buf djot-space--buffers)
      (with-current-buffer buf
        (setq text (+ text (1- (position-bytes (point-max))))
              gap (+ gap (gap-size)))
        (when (consp buffer-undo-list)
          (dolist (entry buffer-undo-list)
            (when (and (consp entry) (stringp (car entry)))
              (setq undo (+ undo (string-bytes (car entry)))))))))
    (let ((row
           (list :cycle cycle :phase phase :buffers (length djot-space--buffers)
                 :text_bytes text :gap_bytes gap :undo_bytes undo
                 :rss_kib (cdr (assq 'rss attrs))
                 :private_kib (cdr (assq 'vsize attrs))
                 :conses conses
                 :object_bytes (if info (djot-space--objects info) :null)
                 :weak_events (hash-table-count (aref djot-space--weak 0))
                 :weak_paths (hash-table-count (aref djot-space--weak 1))
                 :weak_undo (hash-table-count (aref djot-space--weak 2))
                 :classic_gcs (if mps :null gcs-done))))
      (when djot-space--verify
        (let ((sub (assoc "PVEC_SUB_CHAR_TABLE" info)))
          (setq row (nconc row (list :subtables (or (nth 1 sub) :null)
                                     :subtable_bytes (or (nth 2 sub) :null))))))
      (princ (json-serialize row)))
    (terpri)))

(defun djot-space--cycle (cycle force)
  "Measure one opening, editing and closing CYCLE."
  (djot-space--open 0 10)
  (djot-space--sample cycle "text10" force)
  (djot-space--open 10 50)
  (djot-space--sample cycle "text50" force)
  (dolist (buf djot-space--buffers)
    (with-current-buffer buf
      (djot-incremental-mode 1)
      (djot-buffer-events)))
  (djot-space--sample cycle "events" force)
  (dolist (buf djot-space--buffers)
    (with-current-buffer buf (djot-space--index)))
  (djot-space--sample cycle "source" force)
  (djot-space--edit nil)
  (djot-space--sample cycle "edited" force)
  (djot-space--edit t)
  (djot-space--sample cycle "undo" force)
  (dolist (buf djot-space--buffers)
    (with-current-buffer buf (buffer-disable-undo)))
  (djot-space--sample cycle "cleared" force)
  (djot-space--close 40)
  (djot-space--sample cycle "left10" force)
  (djot-space--close 10)
  (djot-space--sample cycle "closed" force))

(defun djot-space-run ()
  "Measure natural or forced GC in a fresh Windows batch worker."
  (unless (and noninteractive (eq system-type 'windows-nt)
               (not (featurep 'djot)))
    (error "Run via gc_space.py"))
  (let* ((policy (pop command-line-args-left))
         (cycles (string-to-number (pop command-line-args-left)))
         (force (equal policy "forced"))
         (djot-space--verify (equal policy "verify"))
         (messages (equal policy "messages"))
         (djot-space--quiet (or messages (equal policy "quiet")))
         (garbage-collection-messages nil)
         (gc-cons-percentage (if (fboundp 'igc-info) gc-cons-percentage 0.1))
         (djot-space--weak (make-vector 3 nil)))
    (dotimes (i 3)
      (aset djot-space--weak i (make-hash-table :weakness 'key :test 'eq)))
    (djot-space--sample 0 "empty" nil)
    (dolist (file '("./djot.elc" "./djot-incremental.elc" "./djot-mode.elc"))
      (load file nil t t))
    (djot-space--sample 0 "loaded" djot-space--verify)
    ;; Separate the first file reads from the marginal cost per article.
    (djot-space--open 0 10)
    (djot-space--close 10)
    (djot-space--sample 0 "warm" djot-space--verify)
    (djot-space--sample 0 "base" force)
    (when messages
      (igc--process-messages)
      (setq garbage-collection-messages t))
    (dotimes (i cycles)
      (when messages (message "Cycle %d" (1+ i)))
      (djot-space--cycle (1+ i) force)
      (when messages (igc--process-messages)))
    (setq garbage-collection-messages nil)
    (djot-space--sample cycles "final-gc" t)
    (when djot-space--verify
      ;; Check whether the last weak entries survive a new, unrelated edit.
      (with-temp-buffer
        (buffer-enable-undo)
        (insert "Next *document*.")
        (undo-boundary)
        (buffer-disable-undo)
        (djot-incremental-mode 1)
        (djot-space--index))
      (djot-space--sample cycles "next" t))))

(provide 'bench-gc-space)
;;; bench-gc-space.el ends here
