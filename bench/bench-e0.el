;;; bench-e0.el --- Incremental editing experiment -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Run through bench/e0.py.  Never install the experimental indexes in a
;; user's buffer.  They support a single, controlled edit in a known body.
;; The regular parser remains the oracle for events, markup and positions.

;;; Code:

(require 'djot-mode)
(require 'djot-html nil t)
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
  (let* ((cache djot--edit-cache)
         (blocks (djot--cache-blocks cache))
         (paths (djot--cache-paths cache))
         (chunks (djot--cache-chunks cache))
         (base (plist-get block :beg))
         (hit (car (djot--edit-locate blocks (1+ base))))
         (key (aref blocks hit))
         (rows (and paths (cdr (gethash key paths))))
         (slot 0)
         items paragraphs ranges pieces piece parent)
    (unless (and rows (eq (aref key 3) 'list))
      (error "Expected a warm list"))
    (while (and (< slot (length chunks))
                (let ((ev (car (aref chunks slot))))
                  (not (and (eq (cadr ev) 'list)
                            (eq (plist-get (nth 2 ev) :kind) 'definition)))))
      (setq slot (1+ slot)))
    (unless (< slot (length chunks)) (error "No definition list"))
    (dotimes (i (length rows))
      (let* ((row (aref rows i)) (beg (+ base (aref row 0)))
             (end (+ base (aref row 1))))
        (pcase (aref row 2)
          ('list-item
           (unless (aref row 5)
             (push (vector beg end 0 'list) items)))
          ('paragraph (push (cons beg end) paragraphs)))))
    (setq paragraphs (nreverse paragraphs))
    (dolist (ev (aref chunks slot))
      (when (equal ev '(start paragraph nil))
        (when piece (push (nreverse piece) pieces) (setq piece nil)))
      (push ev piece)
      (when (equal ev '(end paragraph))
        (let* ((bounds (pop paragraphs))
               (beg (car bounds)) (end (cdr bounds))
               (cidx (+ slot (length pieces))))
          (push (nreverse piece) pieces)
          (setq piece nil)
          (unless bounds (error "Missing paragraph range"))
          (when (and (<= beg (point)) (< (point) end))
            (unless (equal (car pieces)
                           (djot--edit-paragraph (djot--cache-context cache)
                                                 beg end 0))
              (error "Body cannot reuse paragraph reader")))
          (push (djot--make-range beg end 0 cidx
                                  (djot--make-rule 'paragraph 0) nil)
                ranges))))
    (unless (and piece (not paragraphs)) (error "Unmatched event groups"))
    (push (nreverse piece) pieces)
    (let* ((new-chunks (vconcat (substring chunks 0 slot)
                                (nreverse pieces)
                                (substring chunks (1+ slot))))
           (delta (- (length new-chunks) (length chunks))))
      (mapc (lambda (r)
              (when (> (djot--range-chunk r) slot)
                (setf (djot--range-chunk r) (+ (djot--range-chunk r) delta))))
            (djot--cache-index cache))
      (setf (djot--cache-chunks cache) new-chunks))
    (setf (djot--cache-index cache)
          (vconcat (sort (append (djot--cache-index cache) ranges)
                         (lambda (a b) (< (aref a 0) (aref b 0))))))
    (when split
      ;; Retain the two boundary slots and the final line ending, which
      ;; belongs to the outer list but lies outside the final item.
      (setq parent (vector hit (+ hit (length items) -1)
                           (- (aref key 1) (aref (car items) 1))))
      (setf (djot--cache-blocks cache)
            (vconcat (substring blocks 0 hit)
                     (nreverse items)
                     (substring blocks (1+ hit))))
      (remhash key paths))
    (unless (djot--edit-containing (djot--cache-index cache) (point) (point))
      (error "No editable body at point"))
    parent))

(defun djot-e0--bound (slot side)
  (let* ((blocks (djot--cache-blocks djot--edit-cache))
         (hit (djot--edit-locate blocks slot t)))
    (+ (cdr hit) (aref (aref blocks slot) side))))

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
  (let* ((cache djot--edit-cache)
         (damage (and cache (djot--cache-damage cache))))
    (unless (and cache (djot--cache-tick cache) damage (aref damage 1)
                 (or (and (= length 1) (= beg end))
                     (and (= length 0) (= (1+ beg) end)
                          (eq (char-after beg) ?x))))
      (error "Not a local fixture edit"))
    (cons (aref damage 1) (aref damage 2))))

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
          (let* ((idx (djot--cache-index djot--edit-cache))
                 (slot (djot--edit-containing idx (point) (point)))
                 (row (and slot (aref idx slot))))
            ;; A local read includes the inserted x and the terminating LF.
            (let* ((unit (djot-block-at-point))
                   (read (if row (+ 2 (- (aref row 1) (aref row 0)))
                           (1+ (buffer-size))))
                   (source (1+ (- (plist-get unit :end)
                                  (plist-get unit :beg)))))
              (princ (format "ranges,%d,%d\n" read source))))
          (dotimes (round (1+ (if (>= size 1024) 3 7)))
            (let ((id (format "%s,%d" label round))
                  (ctx (djot--cache-context djot--edit-cache)))
              (dolist (step steps)
                (if (zerop round)
                    (princ (format "%s,%s,,,,%s\n" id (car step)
                                   (mapconcat #'number-to-string
                                              (djot-e0--alloc (cdr step)) ",")))
                  (djot-e0--sample id (car step) (cdr step))))
              (unless (eq (eq ctx (djot--cache-context djot--edit-cache)) local)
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
