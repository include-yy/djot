;;; bench-dependencies.el --- Djot dependency costs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; dependencies.py runs the production trace and an isolated experiment.
;; The reverse map is ONLY for the generated flat documents below.  Every
;; paragraph has at most one reference.  The sole definition is last, and
;; both edits keep all source positions stable.  No index escapes the test.

;;; Code:

(require 'djot-mode)
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-commands--warm "bench-commands" ())
(declare-function djot-commands--paint "bench-commands" ())
(declare-function djot-commands--check "bench-commands" (snapshot saved))
(declare-function djot-commands--trace "bench-commands" (name stage steps a b))

(defconst djot-deps--cases
  '((forward "See [x][r] ![y][r].\n\n[r]: /old" "old" "new")
    (shadowed "See [x][r].\n\n[r]: /old\n\n[r]: /last" "old" "new")
    (winner "See [x][r].\n\n[r]: /old\n\n[r]: /last" "last" "new")
    (rename "See [x][r].\n\n[r]: /old" "[r]:" "[s]:")
    (heading "See [x][Title].\n\n# Title" "Title" "Other" last)
    (alias "See [x][Title].\n\n# *Other*\n\nSee [y][Title]." "Other" "Title")
    (before-alias "See [x][Title].\n\n# *Title*\n\nLater" "See" "Read")
    (after-alias "# *Title*\n\nSee [x][Title]." "See" "Read")
    (duplicate "# Twin\n\n# Twin\n\n# Twin" "Twin" "Other")
    (reserved "See [x][Twin].\n\n# Twin\n\n{#Late}\n# End" "Late" "Twin")
    (repeat "A[^a] then B[^b].\n\n[^a]: One\n\n[^b]: Two" "." " again[^a].")
    (split "A[^a] then B[^b].\n\n[^a]: One\n\n[^b]: Two" " then " "\n\nThen ")
    (join "A[^a]\n\nB[^b].\n\n[^a]: One\n\n[^b]: Two" "\n\n" " ")
    (order "A[^a] B[^b].\n\n[^a]: One[^c]\n\n[^b]: Two\n\n[^c]: Three"
           "A[^a] B[^b]" "B[^b] A[^a]")
    (body "A[^a] B[^b].\n\n[^a]: One\n\n[^b]: Two" "One" "New")
    (unused "A[^a].\n\n[^a]: One\n\n[^b]: Two" "Two" "New")
    (nested "A[^a].\n\n[^a]: One[^b]\n\n[^b]: Two" "One[^b]" "One")
    (earlier "First[^a].\n\nLater here.\n\n[^a]: One" "here" "here[^a]")))

(defun djot-deps-replay ()
  "Check global effects, including undo and independently painted faces."
  (let ((inhibit-message t))
    (dolist (case djot-deps--cases)
      (pcase-let ((`(,name ,doc ,old ,new ,last) case))
        (with-temp-buffer
          (insert doc)
          (if last
              (search-backward old)
            (goto-char 1)
            (search-forward old))
          (let ((beg (match-beginning 0)) (end (match-end 0)))
            (goto-char beg)
            (unwind-protect
                (progn
                  (djot-commands--warm)
                  (buffer-enable-undo)
                  (djot-commands--trace name 'edit (list 'erase new) beg end)
                  (djot-commands--trace name 'undo '(undo) beg end)
                  (unless (equal doc (buffer-string)) (error "Undo %s" name)))
              (font-lock-mode -1))))))))

;;;; Isolated reverse map

(defvar djot-deps--capture nil)
(defvar-local djot-deps--uses nil)

(defun djot-deps--resolve (fn ctx image label attrs)
  "Associate each reference opener with its requested key, even on misses."
  (let ((event (funcall fn ctx image label attrs)))
    (when djot-deps--capture
      (puthash event (djot--normalize-ref label) djot-deps--capture))
    event))

(defun djot-deps--record (slot)
  "Index the reference, if any, in the generated paragraph at SLOT."
  (let* ((cache djot--edit-cache)
         (chunk (djot--range-chunk (aref (djot--cache-index cache) slot)))
         (events (aref (djot--cache-chunks cache) chunk)))
    (dolist (event events)
      (when-let* ((key (gethash event djot-deps--capture)))
        (puthash key (cons slot (gethash key djot-deps--uses))
                 djot-deps--uses)))))

(defun djot-deps--build (indexed)
  "Build the normal cache, optionally retaining a label-to-slot map."
  (let ((djot-deps--capture (and indexed (make-hash-table :test #'eq))))
    (djot-block-at-point)
    (when indexed
      (setq djot-deps--uses (make-hash-table :test #'equal))
      (dotimes (i (length (djot--cache-index djot--edit-cache)))
        (djot-deps--record i)))))

(defun djot-deps--update-url ()
  "Refresh just the users of the known final, fixed-width URL definition."
  (let* ((cache djot--edit-cache)
         (def (djot--link-def-match
               (buffer-substring-no-properties
                (line-beginning-position) (point-max))))
         (ctx (copy-sequence (djot--cache-context cache)))
         (links (copy-hash-table (djot--ctx-links ctx)))
         (span (djot--cache-span cache))
         (case-fold-search nil))
    (unless (and (equal def '("r" . "/OLD"))
                 span (zerop (djot--span-delta span)))
      (error "Unexpected definition or length change"))
    (puthash "r" (cons (cdr def) nil) links)
    (setf (djot--ctx-links ctx) links
          (djot--cache-context cache) ctx
          (djot--cache-dirty cache) (gethash "r" djot-deps--uses))
    (when-let* ((paths (djot--cache-paths cache))
                (blocks (djot--cache-blocks cache)))
      (dolist (slot (djot--cache-dirty cache))
        (remhash (aref blocks slot) paths)))
    (unless (djot--edit-refresh-ranges cache)
      (error "Not an independent reference paragraph"))
    (setf (djot--cache-span cache) nil
          (djot--cache-tick cache) (buffer-chars-modified-tick))))

(defun djot-deps--run (op)
  "Time a cache build, a definition edit or changing the first reference."
  (pcase op
    ((or 'plain 'indexed) (djot-deps--build (eq op 'indexed)))
    ('url
     (goto-char (point-max))
     (upcase-region (- (point) 3) (point))
     (when djot-deps--uses (djot-deps--update-url))
     (djot-block-at-point))
    ('label
     (let ((djot-deps--capture
            (and djot-deps--uses (make-hash-table :test #'eq :size 1))))
       (goto-char 9)
       (upcase-region 9 10)
       (djot-block-at-point)
       (when djot-deps--uses
         (let ((others (delq 0 (gethash "r" djot-deps--uses))))
           (if others (puthash "r" others djot-deps--uses)
             (remhash "r" djot-deps--uses)))
         (djot-deps--record 0))))))

(defun djot-deps--note (op)
  "Edit the marked paragraph, then request a repaint near point."
  (insert (pcase op ('repeat " again[^a]") ('split "\n\n") ('order "[^b]")))
  (djot-commands--paint))

(defun djot-deps--measure (doc kind op indexed &optional pos)
  "Measure OP on a fresh DOC.  POS selects the footnote edit tests."
  (let* ((build (memq op '(plain indexed)))
         (run (if pos #'djot-deps--note #'djot-deps--run))
         alloc times (keys 0) (edges 0) (slots 0))
    (dotimes (i 9)
      (sleep-for 0.001)
      (with-temp-buffer
        (insert doc)
        (goto-char (or pos 1))
        (unwind-protect
            (progn
              (if pos
                  (djot-commands--warm)
                (djot-incremental-mode 1)
                (unless build (djot-deps--build indexed)))
              (cond
               ((zerop i)
                (let* ((old (unless build (djot-buffer-events)))
                       (saved (copy-tree old t)))
                  (funcall run op)
                  (when djot-deps--uses
                    (setq keys (hash-table-count djot-deps--uses)
                          slots (hash-table-size djot-deps--uses))
                    (maphash (lambda (_ uses)
                               (setq edges (+ edges (length uses))))
                             djot-deps--uses))
                  (unless (and (equal old saved)
                               (equal (djot-buffer-events)
                                      (djot-parse (buffer-string))))
                    (error "Invalid trial %s/%s" kind op))))
               ((= i 1)
                (let ((base (djot-bench--event-allocations nil #'ignore)))
                  (setq alloc (seq-mapn
                               #'- (djot-bench--event-allocations op run)
                               base))))
               (t (push (djot-bench--elapsed op 1 run nil) times))))
          (when pos (font-lock-mode -1)))))
    (princ (format "%s,%s,%d,%s,%d,%d,%d,%d,%.6f,%s\n"
                   emacs-version kind (length doc) op (if indexed 1 0)
                   keys edges slots (nth 3 (sort times #'<))
                   (mapconcat #'number-to-string alloc ",")))))

(defun djot-deps-notes ()
  "Time three first-use patterns in a thousand-paragraph document."
  (let* ((gc-cons-threshold (* 64 1024 1024))
         (pad (apply #'concat (make-list 500 "Edit sample *paragraph*.\n\n")))
         (doc (concat pad "A[^a] then B[^b].\n\n" pad
                      "[^a]: One\n\n[^b]: Two")))
    (dolist (op '(repeat split order))
      (djot-deps--measure doc 'notes op nil
                          (+ 1 (length pad)
                             (pcase op ('repeat 16) ('split 6) ('order 1)))))))

(defun djot-deps--verify (doc hits)
  "Verify indexed edits and the reverse edges after relabeling a user."
  (with-temp-buffer
    (insert doc)
    (goto-char 1)
    (djot-mode)
    (setq-local font-lock-mode t)
    (font-lock-mode-internal t)
    (unwind-protect
        (progn
          (djot-deps--build t)
          (font-lock-ensure)
          (unless (= hits (length (gethash "r" djot-deps--uses)))
            (error "Wrong initial reverse edges"))
          (dolist (op (if (zerop hits) '(url) '(label url)))
            (let* ((old (djot-buffer-events)) (saved (copy-tree old t)))
              (djot-deps--run op)
              (djot-commands--paint)
              (djot-commands--check old saved)
              (unless (= (max 0 (1- hits))
                         (length (gethash "r" djot-deps--uses)))
                (error "Stale reverse edges")))))
      (font-lock-mode -1))))

(defun djot-deps-graph ()
  "Compare rebuilding with a limited reverse map for one final definition."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (dolist (kind '(none one hundred all distinct))
      (let ((hits (pcase kind ('none 0) ('hundred 100) ('all 1000) (_ 1)))
            pieces)
        (dotimes (i 1000)
          (push (cond ((< i hits) "See [x][r].\n\n")
                      ((eq kind 'distinct) (format "See [x][q%d].\n\n" i))
                      (t "Plain text.\n\n"))
                pieces))
        (let ((doc (concat (apply #'concat (nreverse pieces)) "[r]: /old")))
          (dolist (indexed '(nil t))
            (unwind-protect
                (progn
                  (when indexed
                    (advice-add 'djot--reference-start :around
                                #'djot-deps--resolve)
                    (djot-deps--verify doc hits))
                  (djot-deps--measure doc kind (if indexed 'indexed 'plain)
                                      indexed)
                  (djot-deps--measure doc kind 'url indexed)
                  (unless (zerop hits)
                    (djot-deps--measure doc kind 'label indexed)))
              (when indexed
                (advice-remove 'djot--reference-start
                               #'djot-deps--resolve)))))))))

(defun djot-deps--survey (doc number)
  "Count published reference openers and document-wide definitions in DOC."
  (let* ((writes (make-hash-table :test #'eq))
         (djot-deps--capture (make-hash-table :test #'eq))
         (observer
          (djot--make-observer
           nil nil
           (lambda (table key _line _pos)
             (when (hash-table-p table)
               (puthash table (cons key (gethash table writes)) writes)))))
         (parser (djot--make-parser doc nil observer))
         (links (djot--ctx-links (djot--parser-ctx parser)))
         (initial (hash-table-count links))
         (counts (make-hash-table :test #'equal))
         (notes (make-hash-table :test #'equal))
         (refs 0) (uses 0) (peak 0) (mentions 0) event)
    (while (setq event (djot-parser-next parser))
      (when-let* ((key (gethash event djot-deps--capture)))
        (puthash key (1+ (gethash key counts 0)) counts)
        (setq refs (1+ refs)))
      (when (eq (car event) 'footnote-ref)
        (puthash (cadr event) t notes)
        (setq mentions (1+ mentions))))
    (let ((keys (delete-dups (gethash links writes))))
      (dolist (key keys)
        (let ((n (gethash key counts 0)))
          (setq uses (+ uses n) peak (max peak n))))
      (princ (format "%d,%d,%d,%d,%d,%d,%d,%d,%d\n"
                     number (length doc) (length keys) refs uses peak
                     (- (hash-table-count links) initial)
                     mentions (hash-table-count notes))))))

(defun djot-deps-survey ()
  "Report aggregate counts per article, in pinned corpus order."
  (let ((docs (with-temp-buffer
                (let ((coding-system-for-read 'utf-8-unix))
                  (insert-file-contents (pop command-line-args-left)))
                (json-parse-buffer))))
    (unwind-protect
        (progn
          (advice-add 'djot--reference-start :around #'djot-deps--resolve)
          (dotimes (i (length docs))
            (djot-deps--survey (aref docs i) (1+ i))))
      (advice-remove 'djot--reference-start #'djot-deps--resolve))))

(provide 'bench-dependencies)
;;; bench-dependencies.el ends here
