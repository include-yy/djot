;;; bench-e3.el --- Count Djot reader calls -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run via e3.py, separately for tracing, timing and default-GC bursts.

;;; Code:

(require 'djot-mode)
(require 'djot-html nil t)
(require 'jit-lock)
(defvar djot-e3--hits 0)
(declare-function djot-copy--prepare "bench-copies" (name))
(declare-function djot-copy--insert "bench-copies" (name))
(declare-function djot-copy--undo "bench-copies" ())
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))

(defvar djot-e3--counts nil)
(defvar djot-e3--doc nil)

(defun djot-e3--hit (_beg _end _old _rule saved)
  (when-let* ((cache djot--edit-cache)
              (paths (djot--cache-paths cache)))
    (when (gethash (aref saved 0) paths)
      (setq djot-e3--hits (1+ djot-e3--hits)))))

(defun djot-e3--trace-reuse ()
  "Count successful replacements only in verification and trace runs."
  (when (fboundp 'djot--edit-with-path)
    (advice-add 'djot--edit-with-path :after #'djot-e3--hit)))

(defun djot-e3--count (beg end &optional purpose)
  "Count the input ranges actually read, including their physical LFs."
  (when djot-e3--counts
    (let ((i (pcase purpose ('paragraph 1) ('source 2) (_ 0))))
      (dolist (k (list i (+ 3 i)))
        (aset djot-e3--counts k
              (+ (aref djot-e3--counts k) (if (< k 3) 1 (- end beg))))))))

(defun djot-e3--cache ()
  "Count cached keys, root and child rows, and occupied vector slots."
  (let ((keys 0) (rows 0) (slots 0)
        (paths (and djot--edit-cache (djot--cache-paths djot--edit-cache))))
    (when paths
      (maphash
       (lambda (_ data)
         (let* ((children (length (cdr data)))
                (n (+ children (if (car data) 1 0))))
           (setq keys (1+ keys) rows (+ rows n)
                 slots (+ slots children (* n 6)))))
       paths))
    (list keys rows slots)))

(defun djot-e3--preview ()
  (djot-events-to-html (djot-buffer-events)))

(defun djot-e3--ensure ()
  (font-lock-ensure (1- (point)) (point)))

(defun djot-e3--run (op)
  (pcase op
    ('parse (djot-parse djot-e3--doc))
    ('pull (djot-parser-next (djot-parser-create djot-e3--doc)))
    ('preview (djot-e3--preview))
    ('path (djot-source-path-at-point))
    ('first (font-lock-ensure 1 1025))
    ('scroll
     (let ((i 1))
       (while (< i (point-max))
         (font-lock-ensure i (min (point-max) (+ i 1024)))
         (setq i (+ i 1024)))))
    ('preview-path (djot-e3--preview) (djot-source-path-at-point)
                   (djot-e3--ensure))
    ('edit (djot-copy--insert 'body))
    ('edit-only (insert "x") (djot-buffer-events))
    ('path-first (insert "x") (djot-source-path-at-point)
                 (djot-e3--ensure) (djot-e3--preview))
    ('preview-first (insert "x") (djot-e3--preview)
                    (djot-source-path-at-point) (djot-e3--ensure))
    ('burst (dotimes (_ 10) (djot-copy--insert 'body)) (djot-e3--preview))))

(defun djot-e3--setup (site op)
  (djot-copy--prepare site)
  (djot-mode)
  (setq-local font-lock-mode t)
  (font-lock-mode-internal t)
  (pcase op
    ('edit-only (djot-buffer-events))
    ((or 'edit 'path-first 'preview-first 'burst)
     (font-lock-ensure)
     (djot-copy--insert site)
     (djot-copy--undo))))

(defun djot-e3--rows ()
  (let (result)
    (djot--map-source-blocks
     1 (point-max) (lambda (base data) (push (cons base data) result)))
    result))

(defun djot-e3--check (snapshot saved)
  "Compare every source row with an independent full read."
  (let ((doc (buffer-substring-no-properties 1 (point-max)))
        (path (djot-source-path-at-point)) (pos (point))
        (rows (djot-e3--rows)))
    (unless (and (equal-including-properties snapshot saved)
                 (equal-including-properties (djot-parse doc)
                                             (djot-buffer-events))
                 (equal (djot-render-html doc) (djot-e3--preview))
                 (with-temp-buffer
                   (insert doc)
                   (goto-char pos)
                   (djot-incremental-mode 1)
                   (and (equal path (djot-source-path-at-point))
                        (equal rows (djot-e3--rows)))))
      (error "Changed events, HTML, paths or snapshot at %d" pos))))

(defun djot-e3-verify ()
  "Edit the first eligible paragraph of each kind in each article."
  (djot-e3--trace-reuse)
  (let ((docs (with-temp-buffer
                (let ((coding-system-for-read 'utf-8-unix))
                  (insert-file-contents (pop command-line-args-left)))
                (json-parse-buffer)))
        (edits 0) (djot-e3--hits 0) (gc-cons-threshold (* 64 1024 1024)))
    (mapc
     (lambda (doc)
       (with-temp-buffer
         (insert doc)
         (djot-incremental-mode 1)
         (djot-block-at-point)
         (let (sites seen)
           (mapc
            (lambda (range)
              (let ((kind (car (aref range 4))))
                (when (and (memq kind '(paragraph definition))
                           (not (memq kind seen)))
                  (goto-char (aref range 0))
                  (when (re-search-forward "[[:alpha:]]\\{3\\}"
                                           (aref range 1) t)
                    (push (point) sites)
                    (push kind seen)))))
            (djot--cache-index djot--edit-cache))
           (dolist (pos sites)
             (goto-char pos)
             (djot-source-path-at-point)
             (dolist (add '(t nil))
               (let* ((old (djot-buffer-events)) (saved (copy-tree old t)))
                 (if add (insert "x") (delete-char -1))
                 (djot-source-path-at-point)
                 (djot-e3--check old saved)
                 (setq edits (1+ edits))))))))
     docs)
    (unless (> djot-e3--hits 0) (error "No shared reads"))
    (message "Checked %d documents, %d edits, %d shared reads"
             (length docs) edits djot-e3--hits)))

(defun djot-e3--case (site op trace)
  (let ((gc-cons-threshold (* 64 1024 1024))
        (base (djot-bench--event-allocations nil #'ignore))
        alloc times)
    (dotimes (i (if trace 1 12))
      (with-temp-buffer
        (djot-e3--setup site op)
        (unwind-protect
            (cond
             (trace
              (let* ((old (and djot--edit-cache
                               (djot--cache-tick djot--edit-cache)
                               (djot-buffer-events)))
                     (saved (copy-tree old t))
                     (djot-e3--counts (make-vector 6 0))
                     (djot-e3--hits 0))
                (djot-e3--run op)
                (princ (mapconcat
                        #'number-to-string
                        (append djot-e3--counts (list djot-e3--hits)
                                (djot-e3--cache)) ","))
                (setq djot-e3--counts nil)
                (when old (djot-e3--check old saved))))
             ((zerop i)
              (setq alloc (djot-bench--event-allocations op #'djot-e3--run)))
             (t
              (push (djot-bench--elapsed op 1 #'djot-e3--run nil) times)))
          (font-lock-mode -1))))
    (unless trace
      (princ (mapconcat (lambda (n) (number-to-string (- n (pop base))))
                        alloc ","))
      (princ (format ",%.6f" (nth 5 (sort times #'<)))))
    (terpri)))

(defun djot-e3-run ()
  "Measure the same article with and without shared paragraph reads."
  (let ((trace (equal (pop command-line-args-left) "trace"))
        (djot-e3--doc (with-temp-buffer
                        (djot-copy--prepare 'body) (buffer-string))))
    (when trace
      (djot-e3--trace-reuse)
      (advice-add 'djot--edit-lines :before #'djot-e3--count))
    (dolist (site '(intro body))
      (dolist (op '(parse pull preview path first scroll preview-path
                    edit-only edit path-first preview-first burst))
        (unless (and (eq site 'body) (memq op '(parse pull preview first
                                                scroll)))
          (princ (format "%s,%s,%s,%d," emacs-version site op
                         (length djot-e3--doc)))
          (djot-e3--case site op trace))))))

(defun djot-e3-long ()
  "Vary paragraphs within one definition, holding edit length fixed."
  (let ((gc-cons-threshold (* 64 1024 1024))
        (base (djot-bench--event-allocations nil #'ignore)))
    (dolist (n '(10 100 1000 3000))
      (dolist (site '(first last))
        (with-temp-buffer
          (insert ": topic\n")
          (dotimes (_ n)
            (insert "\n  Edit *this* text with a [link](url).\n"))
          (goto-char 1)
          (search-forward "Edit " nil nil (if (eq site 'first) 1 n))
          (djot-mode)
          (setq-local font-lock-mode t)
          (font-lock-mode-internal t)
          (unwind-protect
              (progn
                (font-lock-ensure)
                (unless (= n (length (djot--cache-index djot--edit-cache)))
                  (error "Expected %d local ranges" n))
                (let* ((old (djot-buffer-events)) (saved (copy-tree old t))
                       (size (buffer-size))
                       (alloc (djot-bench--event-allocations
                               'body #'djot-copy--insert))
                       (empty base) times)
                  (djot-e3--check old saved)
                  (dotimes (_ 5)
                    (djot-copy--undo)
                    (push (djot-bench--elapsed
                           'body 1 #'djot-copy--insert nil) times))
                  (princ (format "%s,%d,%s,%d,%s,%.6f\n"
                                 emacs-version n site size
                                 (mapconcat
                                  (lambda (x)
                                    (number-to-string (- x (pop empty))))
                                  alloc ",")
                                 (nth 2 (sort times #'<))))))
            (font-lock-mode -1)))))))

(provide 'bench-e3)
;;; bench-e3.el ends here
