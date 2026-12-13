;;; bench-e0.el --- Incremental editing experiment -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run through bench/e0.py.  Never install the experimental indexes in a
;; user's buffer.  They support a single, controlled edit in a known body.
;; The regular parser remains the oracle for events, markup and positions.

;;; Code:

(require 'djot-mode)
(require 'jit-lock)

(declare-function djot-bench--repeat "bench-scaling" (n s))
(declare-function djot-bench--gc-sample "bench-scaling" (doc op count high))
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))

(defun djot-e0--unit (listp)
  "Make a 1024-byte paragraph or definition item."
  (let* ((prefix (if listp ": topic\n\n  " ""))
         (start "Edit *some* text ")
         (len (- 1022 (length prefix) (length start)))
         (body (concat start (make-string len ?a))))
    (concat prefix body "\n\n")))

(defun djot-e0--fixture (shape size)
  "Insert SIZE KiB for SHAPE and leave point at the edit site."
  (if (memq shape '(article intro))
      (progn
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents (getenv "DJOT_E0_ARTICLE")))
        (goto-char 1)
        (forward-line (if (eq shape 'intro) 2 81))
        (forward-char (if (eq shape 'intro) 24 26)))
    (let* ((items (pcase shape ('prose 0) ('outside 10) ('siblings size)))
           (left (/ (- size items) 2))
           (plain (djot-e0--unit nil)))
      (insert (djot-bench--repeat left plain)
              (djot-bench--repeat items (djot-e0--unit t))
              (djot-bench--repeat (- size left items) plain))
      (unless (= (buffer-size) (* 1024 size)) (error "Wrong fixture size"))
      (goto-char (1+ (* 1024 (+ left (/ items 2)))))
      (search-forward "Edit *so"))))

(defun djot-e0--partition (block split)
  "Split one known definition list into editable paragraphs and paint units.
Only called on a fresh index, before any shifts.  Use the real parser's
source ranges and events.  Reject unsupported fixtures rather than guessing
a correspondence between inline output and input by text search."
  (let* ((base (plist-get block :beg))
         (hit (car (djot--edit-locate djot--edit-blocks (1+ base))))
         (key (aref djot--edit-blocks hit))
         (rows (cdr (gethash key djot--edit-paths)))
         (cell djot--edit-groups)
         items paragraphs ranges piece parent)
    (unless (and rows (eq (aref key 3) 'list))
      (error "Expected a warm list"))
    (while (and cell (not (and (eq (cadr (caar cell)) 'list)
                               (eq (plist-get (nth 2 (caar cell)) :kind)
                                   'definition))))
      (setq cell (cdr cell)))
    (unless cell (error "No definition list"))
    (dotimes (i (length rows))
      (let* ((row (aref rows i)) (beg (+ base (aref row 0)))
             (end (+ base (aref row 1))))
        (pcase (aref row 2)
          ('list-item
           (unless (aref row 5)
             (push (vector beg end 0 'list) items)))
          ('paragraph (push (cons beg end) paragraphs)))))
    (setq paragraphs (nreverse paragraphs))
    ;; Preserve the original event objects and every published list spine.
    ;; The reversed group chain is private and only the group cells change.
    (let ((groups (cdr cell)))
      (dolist (ev (car cell))
        (when (equal ev '(start paragraph nil))
          (when piece (push (nreverse piece) groups) (setq piece nil)))
        (push ev piece)
        (when (equal ev '(end paragraph))
          (let* ((bounds (pop paragraphs))
                 (beg (car bounds)) (end (cdr bounds)))
            (push (nreverse piece) groups)
            (setq piece nil)
            (unless bounds (error "Missing paragraph range"))
            (when (and (<= beg (point)) (< (point) end))
              (unless (equal (car groups) (djot--edit-paragraph beg end 0))
                (error "Body cannot reuse paragraph reader")))
            (push (vector beg end 0 groups '(paragraph . 0) nil) ranges))))
      (unless (and piece (not paragraphs)) (error "Unmatched event groups"))
      (setcar cell (nreverse piece))
      (setcdr cell groups))
    (setq djot--edit-index
          (vconcat (sort (append djot--edit-index ranges)
                         (lambda (a b) (< (aref a 0) (aref b 0))))))
    (when split
      ;; Retain the two boundary slots and the final line ending, which
      ;; belongs to the outer list but lies outside the final item.
      (setq parent (vector hit (+ hit (length items) -1)
                           (- (aref key 1) (aref (car items) 1))))
      (setq djot--edit-blocks
            (vconcat (substring djot--edit-blocks 0 hit)
                     (nreverse items)
                     (substring djot--edit-blocks (1+ hit))))
      (remhash key djot--edit-paths))
    (unless (djot--edit-containing djot--edit-index (point) (point))
      (error "No editable body at point"))
    parent))

(defun djot-e0--bound (slot side)
  (let ((hit (djot--edit-locate djot--edit-blocks slot t)))
    (+ (cdr hit) (aref (aref djot--edit-blocks slot) side))))

(defun djot-e0--path (parent)
  "Restore the public outer list from PARENT around the edited item."
  (let ((path (djot-source-path-at-point)))
    (when parent
      (setf (plist-get (car path) :beg) (djot-e0--bound (aref parent 0) 0)
            (plist-get (car path) :end) (+ (djot-e0--bound (aref parent 1) 1)
                                           (aref parent 2))))
    path))

(defun djot-e0--faces (beg end)
  "Return face runs in BEG..END, without copying text."
  (let (result)
    (while (< beg end)
      (let ((next (next-single-property-change beg 'face nil end)))
        (push (cons next (get-text-property beg 'face)) result)
        (setq beg next)))
    result))

(defun djot-e0--check (old block parent)
  "Validate the edited point and complete public output outside timing."
  (let ((doc (buffer-substring-no-properties 1 (point-max)))
        (pos (point))
        (path (djot-e0--path parent))
        (events (djot-buffer-events))
        (beg (plist-get block :beg)) (end (1+ (plist-get block :end))))
    (unless (and (equal events (djot-parse doc))
                 (equal (djot-events-to-html events) (djot-render-html doc))
                 (equal old (djot-parse (concat (substring doc 0 (- pos 2))
                                                (substring doc (1- pos))))))
      (error "Event, HTML or old snapshot mismatch"))
    (let ((faces (djot-e0--faces beg end)))
      (with-temp-buffer
        (insert doc)
        (goto-char pos)
        (djot-mode)
        (font-lock-ensure beg end)
        (unless (and (equal path (djot-source-path-at-point))
                     (equal faces (djot-e0--faces beg end)))
          (error "Path or highlighting mismatch"))))))

(defun djot-e0--sample (id phase action)
  "Print a timing under the caller's GC policy, including GC counts."
  (let ((result (djot-bench--gc-sample nil action 1 nil)))
    (princ (format "%s,%s,%.5f,%d,%.5f,,,\n" id phase
                   (car result) (nth 2 result) (nth 3 result)))))

(defun djot-e0--alloc (action)
  (let ((zero (djot-bench--event-allocations nil #'ignore)))
    (mapcar (lambda (v) (- v (pop zero)))
            (djot-bench--event-allocations nil action))))

(defun djot-e0--local-jit (beg end length)
  "Limit JIT invalidation for the fixture's known plain letter edits.
This is a cost control.  It cannot classify arbitrary user edits."
  (unless (and djot--edit-tick djot--edit-damage (aref djot--edit-damage 1)
               (or (and (= length 1) (= beg end))
                   (and (= length 0) (= (1+ beg) end)
                        (eq (char-after beg) ?x))))
    (error "Not a local fixture edit"))
  (cons (aref djot--edit-damage 1) (aref djot--edit-damage 2)))

(defun djot-e0--burst (label action)
  "Observe 200 edits under the batch process's own GC settings."
  (garbage-collect)
  (let ((n gcs-done) (elapsed gc-elapsed) (t0 (current-time)))
    (dotimes (i 200)
      (if (< (% i 20) 10) (insert "x") (delete-char -1))
      (funcall action nil))
    (princ (format "%s,burst,%.5f,%d,%.5f,,,\n" label
                   (* 1000 (float-time (time-since t0))) (- gcs-done n)
                   (* 1000 (- gc-elapsed elapsed))))))

(defun djot-e0--trial (shape size variant)
  "Run identical insertions at one warm location in the selected fixture."
  (with-temp-buffer
    (djot-e0--fixture shape size)
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (let* ((normal-gc gc-cons-threshold)
               (gc-cons-threshold (* 64 1024 1024))
               (prototype (not (eq variant 'main)))
               (split (memq variant '(item bounded)))
               (local (or prototype (and (memq shape '(prose intro)) t)))
               (label (format "%s,%s,%d,%s" emacs-version shape
                              (buffer-size) variant))
               (refresh (lambda (_) (insert "x") (djot-block-at-point)))
               parent
               (path (lambda (_) (djot-e0--path parent)))
               (paint (lambda (_) (font-lock-ensure (1- (point)) (point))))
               (edit (lambda (_) (insert "x") (funcall paint nil)))
               (steps (list (cons 'refresh refresh) (cons 'path path)
                            (cons 'paint paint)))
               (cold (concat label ",0"))
               block old)
          (djot-e0--sample cold 'index
                           (lambda (_) (setq block (djot-block-at-point))))
          (djot-e0--sample cold 'source path)
          (setq old (djot-buffer-events))
          (font-lock-ensure (plist-get block :beg) (plist-get block :end))
          (when prototype
            (djot-e0--sample
             cold 'partition
             (lambda (_) (setq parent (djot-e0--partition block split)))))
          (when (eq variant 'bounded)
            (setq-local font-lock-extend-after-change-region-function
                        #'djot-e0--local-jit))
          (let* ((slot (djot--edit-containing djot--edit-index (point) (point)))
                 (row (and slot (aref djot--edit-index slot))))
            ;; A local read includes the inserted x and the terminating LF.
            (let* ((unit (djot-block-at-point))
                   (read (if row (+ 2 (- (aref row 1) (aref row 0)))
                           (1+ (buffer-size))))
                   (source (1+ (- (plist-get unit :end)
                                  (plist-get unit :beg)))))
              (princ (format "ranges,%d,%d\n" read source))))
          (dotimes (round (1+ (if (>= size 1024) 3 7)))
            (let ((id (format "%s,%d" label round))
                  (ctx djot--edit-context))
              (dolist (step steps)
                (if (zerop round)
                    (princ (format "%s,%s,,,,%s\n" id (car step)
                                   (mapconcat #'number-to-string
                                              (djot-e0--alloc (cdr step)) ",")))
                  (djot-e0--sample id (car step) (cdr step))))
              (unless (eq (eq ctx djot--edit-context) local)
                (error "Unexpected refresh in %s" label))
              (when (zerop round)
                (djot-e0--sample cold 'snapshot
                                 (lambda (_) (djot-buffer-events)))
                (djot-e0--sample cold 'html
                                 (lambda (_)
                                   (djot-events-to-html (djot-buffer-events))))
                (djot-e0--check old block parent))
              (delete-char -1)
              (funcall paint nil)
              ;; Independent end-to-end pass, with no intermediate queries.
              (if (zerop round)
                  (progn
                    (princ (format "%s,edit,,,,%s\n" id
                                   (mapconcat #'number-to-string
                                              (djot-e0--alloc edit) ",")))
                    (djot-e0--check old block parent))
                (djot-e0--sample id 'edit edit))
              (delete-char -1)
              (funcall paint nil)))
          (when (memq shape '(article intro))
            (let ((gc-cons-threshold normal-gc))
              (djot-e0--burst cold paint))
            (unless (equal old (djot-buffer-events))
              (error "Original events changed after the burst"))))
      (font-lock-mode -1))))

(defun djot-e0-run ()
  "Run one case in a private batch process."
  ;; Exclude lazy loading of compiled functions from the cold document.
  (djot-bench--gc-sample nil #'ignore 1 t)
  (with-temp-buffer
    (insert ": term\n\n  an *example*\n\n")
    (djot-mode)
    (font-lock-ensure)
    (djot-events-to-html (djot-buffer-events)))
  (djot-e0--trial (intern (pop command-line-args-left))
                  (string-to-number (pop command-line-args-left))
                  (intern (pop command-line-args-left))))

;;; bench-e0.el ends here
