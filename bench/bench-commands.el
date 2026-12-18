;;; bench-commands.el --- Djot edit replay -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Use commands.py to compare a checkout with the E7 baseline.  Keep the
;; trace, correctness checks, allocation pass and timing samples separate.

;;; Code:

(require 'djot-mode)
(require 'jit-lock)
(require 'rect)
(declare-function djot-bench--event-allocations "bench-scaling" (doc op))
(declare-function djot-bench--elapsed "bench-scaling" (doc count op prepare))
(declare-function djot-bench--repeat "bench-scaling" (n s))
(declare-function djot-copy--prepare "bench-copies" (name))
(declare-function djot-structure--measure "bench-structure" (site op text))
(declare-function djot-e3--check "bench-e3" (snapshot saved))
(declare-function djot-mode-test--faces "djot-mode-tests" ())
(declare-function djot-mode-test--fresh-faces "djot-mode-tests" ())

(defconst djot-commands--cases
  '((end-newline "A plain word.^" ret)
    (end-newline2 "A plain word.^" split)
    (end-newpara "A plain word.^" "\n\nmore text")
    (end-newpara2 "A plain word.^" ret ret "more text")
    (end-newpara3 "A plain word.^" ret block ret block "more text")
    (mid-two-RET "A plain ^word." ret block ret)
    (delete-blank "A plain word.\n^\nNext paragraph." delete)
    (yank-blank "A plain word.\n^\nNext paragraph."
                (yank "another paragraph\n"))
    (upper-part "A ^word~ stays." upper)
    (upper-word "A ^word.~ More text." upper)
    (upper-range "A ^word stays.~" upper)
    (upper-whole "^A plain word stays.~" upper)
    (up-two "A ^word.\n\nNext word~ stays." upper-left upper-right)
    (upper-tight "A ^word.\n\nNext word~ stays." upper-left upper-tight)
    (copy-yank "A ^word~ stays." copy go-end yank)
    (replace-all "^A plain word stays.~" erase (yank "Other text."))
    (kill-line "A plain ^word stays." kill-line)
    (kill-eol "A plain word.^\n\nMore words." kill-line)
    (kill-para "^A plain word.\n\n~More words." cut)
    (type "A plain ^word stays." type)
    (backspace "A plain w^ord stays." backspace)
    (delete "A plain ^word stays." delete)
    (copy "A plain ^word~ stays." copy)
    (copy-cross "A plain ^word.\n\nNext word~ stays." copy)
    (cut "A plain ^word~ stays." cut)
    (cut-cross "A plain ^word.\n\nNext word~ stays." cut)
    (delete-region "A plain ^word~ stays." erase)
    (yank "A plain ^word stays." (yank "new *bold* "))
    (yank-line "A plain ^word stays." (yank "new\nline "))
    (yank-two "A plain ^word stays." (yank "first\n\nsecond "))
    (yank-three "A plain ^word stays." (yank "first\n\nsecond\n\nthird "))
    (yank-block "A plain ^word stays." (yank "first\n\n# Title\n\nlast "))
    (paste-replace "A plain ^word~ stays." erase (yank "replacement"))
    (replace "A plain ^word~ stays." replace)
    (replace-cross "A plain ^word.\n\nNext word~ stays." replace)
    (upcase "A plain ^word~ stays." upper)
    (upcase-cross "A plain ^word.\n\nNext word~ stays." upper)
    (delete-rect "Some ^words\nsome more~ here." rectangle)
    (fill "A ^very long single paragraph that wraps onto several lines \
with ordinary words.~" fill)
    (two-edits "A plain ^word.\n\nNext word~ stays." go-end "y" go-start "x")
    (newline "A plain ^word stays." ret)
    (split "A plain ^word stays." split)
    (join "A plain word.^\n\n~Next word stays." erase)
    (whole-para "Before.\n\n^Plain text.~\n\nAfter." cut)
    (blank "Before.\n^\nAfter." "new paragraph\n")
    (heading "## A ^word" "x")
    (quote "> A plain ^word." "x")
    (bullet "- A plain ^word." "x")
    (definition ": term\n\n  A plain ^word." "x")
    (code "```\nA ^word\n```" "x")
    (table "| a | b |\n|---|---|\n| ^x | y |" "a")
    (note "A plain ^word." "[^n]")
    (inline "A plain ^word." "[link](url)")
    (attr "{.foo}\nA plain ^word." "x")
    ;; Additional controls for notifications and container boundaries.
    (upper-single "A ^word.\n\nNext word~ stays." upper)
    (rect-cross "Some ^words\n\nsome more~ here." rectangle)
    (fill-cross "^First paragraph with many words to wrap.\n\nSecond \
paragraph with many words to wrap.~" fill)
    (cut-blank "A plain word.\n^\n~Next word." cut)
    (copy-blank "A plain word.\n^\n~Next word." copy)
    (copy-quote "> A plain ^word~." copy)
    (cut-quote "> A plain ^word~." cut)
    (paste-list "- A plain ^word." (yank "new "))
    (replace-def ": term\n\n  A plain ^word~." replace)
    (delete-code "```\nA ^word\n```" delete)
    (backspace-blank "A plain word.\n\n^Next word." backspace))
  "Scenarios with ^ at point and optional ~ at region end.")

(defun djot-commands--act (step a b)
  "Execute STEP with the initial region A..B."
  (pcase step
    ('type (self-insert-command 1 ?x))
    ('backspace (call-interactively #'delete-backward-char))
    ('delete (call-interactively #'delete-forward-char))
    ('ret (newline))
    ('split (newline 2))
    ('kill-line (kill-line))
    ('copy (kill-ring-save a b))
    ('cut (kill-region a b))
    ('erase (delete-region a b))
    ('yank (yank))
    ('replace (replace-region-contents a b (lambda () "replacement")))
    ('upper (upcase-region a b))
    ('upper-left (upcase-region a (1- (line-end-position))))
    ('upper-right (upcase-region (+ 2 (line-end-position)) b))
    ('upper-tight (upcase-region (+ 3 (line-end-position)) b))
    ('rectangle (delete-rectangle a b))
    ('fill (let ((fill-column 25)) (fill-region a b)))
    ('go-end (goto-char b))
    ('go-start (goto-char a))
    ('block (djot-block-at-point))
    ('undo (undo-boundary) (undo-only 1))
    ((pred stringp) (insert step))
    (`(yank ,text) (kill-new text) (yank))
    (_ (error "Unknown action %S" step))))

(defun djot-commands--paint ()
  (font-lock-ensure (max (point-min) (1- (point)))
                    (min (point-max) (1+ (point)))))

(defun djot-commands--check (snapshot saved)
  (djot-e3--check snapshot saved)
  (unless (equal (djot-mode-test--faces) (djot-mode-test--fresh-faces))
    (error "Stale faces at %d" (point))))

(defun djot-commands--trace (name stage steps a b)
  "Trace one refresh interval, then compare with a fresh parse."
  (let* ((snapshot (djot-buffer-events)) (saved (copy-tree snapshot t))
         (old (buffer-chars-modified-tick))
         (context (djot--cache-context djot--edit-cache))
         (phase 'command) (count 0) before after reads paints triggers ticks
         failure reasons structure
         (probes
          (list
           (list 'djot--edit-before :after
                 (lambda (beg end)
                   (push (format "b%d" (buffer-chars-modified-tick)) ticks)
                   (push (format "%d:%d" beg end) before)))
           (list 'djot--edit-after :before
                 (lambda (beg end len)
                   (push (format "a%d" (buffer-chars-modified-tick)) ticks)
                   (push (format "%d:%d:%d" beg end len) after)
                   ;; Inspect pending data before the hook consumes it.
                   (let ((p (and djot--edit-cache
                                 (djot--cache-pending djot--edit-cache))))
                     (unless failure
                       (setq failure
                             (cond
                              ((not p) 'no-slot)
                              ((or (/= beg (nth 2 p)) (/= len (nth 3 p))
                                   (/= (buffer-size)
                                       (+ (nth 4 p) (- end beg len))))
                               'mismatch)
                              ((not (car p)) 'no-slot)))))))
           (list 'djot--edit-refresh :before
                 (lambda ()
                   (let ((c djot--edit-cache))
                     (when (or (not c) (djot--cache-dirty c)
                               (not (eq (buffer-chars-modified-tick)
                                        (djot--cache-tick c))))
                       (push phase triggers)))))
           (list 'djot--edit-rebuild :before
                 (lambda ()
                   (let ((c djot--edit-cache))
                     (setq count (1+ count))
                     (push (cond ((and c (djot--cache-span c))
                                  'span-rejected)
                                 ((not (and c (djot--cache-tick c)))
                                  (or failure 'invalid))
                                 ((djot--cache-dirty c) 'reparse-rejected)
                                 (t 'stale))
                           reasons)
                     (setq failure nil))))
           (list 'djot--edit-commit-prose :before
                 (lambda (_cache change)
                   (when change
                     (let ((n (length (aref change 3)))
                           (old-n (length (djot--cache-index
                                           djot--edit-cache))))
                       (push (cond ((< n old-n) 'join)
                                   ((> n old-n) 'split)
                                   (t 'replace))
                             structure))
                     (setq failure nil))))
           (list 'djot--edit-lines :before
                 (lambda (beg end &optional purpose)
                   (push (format "%s:%d:%d" (or purpose 'lines) beg end)
                         reads)))
           (list 'djot--font-lock-match :before
                 (lambda (end) (push (format "%d:%d" (point) end) paints))))))
    (unwind-protect
        (progn
          (dolist (probe probes) (apply #'advice-add probe))
          (dolist (step steps)
            (setq phase (if (eq step 'block) 'block 'command))
            (djot-commands--act step a b))
          (setq phase 'paint)
          (djot-commands--paint)
          ;; If JIT did no work, the first reader may be a snapshot.
          (setq phase 'events)
          (djot-buffer-events))
      (dolist (probe probes) (advice-remove (car probe) (nth 2 probe))))
    (unless (eq (zerop count)
                (eq context (djot--cache-context djot--edit-cache)))
      (error "Rebuild count disagrees with cache identity"))
    (djot-commands--check snapshot saved)
    (let ((kind (cond ((> count 0) 'full)
                      (structure 'structure)
                      ((eq old (buffer-chars-modified-tick)) 'none)
                      (t 'local))))
      (princ (format "%s,%s,%s,%d,%s,%d" emacs-version name stage
                     (buffer-size) kind count))
      (dolist (items (list reasons structure triggers before after
                           reads paints ticks))
        (princ ",")
        (princ (mapconcat (lambda (x) (format "%s" x)) (nreverse items) " ")))
      (princ (format ",%s\n" (secure-hash 'sha256 (current-buffer))))
      kind)))

(defun djot-commands--prepare (sample prefix suffix)
  "Insert SAMPLE between PREFIX and SUFFIX and return its region end."
  (let* ((base (1+ (length prefix)))
         (end (string-search "~" sample)))
    (insert prefix (replace-regexp-in-string "[~^]" "" sample) suffix)
    (goto-char (+ base (string-search "^" sample)))
    (and end (+ base end -1))))

(defun djot-commands--warm ()
  (djot-mode)
  (setq-local font-lock-mode t)
  (font-lock-mode-internal t)
  (font-lock-ensure))

(defun djot-commands--replay (name sample steps &optional schedule)
  "Warm the buffer, run STEPS and undo the entire edit."
  (with-temp-buffer
    (let ((kill-ring nil) (kill-ring-yank-pointer nil)
          (last-command nil) (this-command nil))
      (let* ((b (djot-commands--prepare
                 sample (if schedule "" "prefix text\n\n")
                 (if schedule "" "\n\nsuffix text\n")))
             (a (point)))
        (unwind-protect
            (progn
              (djot-commands--warm)
              (buffer-enable-undo)
              (let ((original (buffer-substring-no-properties 1 (point-max)))
                    (first (djot-buffer-events))
                    (saved (copy-tree (djot-buffer-events) t))
                    (i 0))
                (if (eq schedule 'each)
                    (dolist (step steps)
                      (djot-commands--trace name (setq i (1+ i)) (list step)
                                            a b))
                  (djot-commands--trace name (or schedule 'edit) steps a b))
                (when buffer-undo-list
                  (djot-commands--trace name
                                        (if schedule
                                            (format "%s-undo" schedule)
                                          'undo)
                                        '(undo) a b))
                (unless (and (equal original (buffer-string))
                             (equal-including-properties first saved))
                  (error "%s: undo or snapshot mismatch" name))))
          (font-lock-mode -1))))))

(defconst djot-commands--tails
  '((eof "") (lf "\n") (between "\n\nMore text.")))

(defun djot-commands-run ()
  "Replay the original probes, controls and three paragraph endings."
  (let ((interprogram-cut-function nil) (interprogram-paste-function nil)
        (inhibit-message t))
    (dolist (case djot-commands--cases)
      (djot-commands--replay (car case) (cadr case) (cddr case)))
    (dolist (tail djot-commands--tails)
      (dolist (schedule '(each burst))
        (djot-commands--replay
         (car tail) (concat "Before.\n\nText here.^" (cadr tail))
         '(ret ret type type) schedule)))))

(defun djot-commands-endings ()
  "Paste the same text in one command, then test deletion separately."
  (let ((interprogram-cut-function nil) (interprogram-paste-function nil)
        (inhibit-message t))
    (dolist (tail djot-commands--tails)
      (djot-commands--replay
       (car tail) (concat "Before.\n\nText here.^" (cadr tail))
       '((yank "\n\nxx")) 'paste)
      (djot-commands--replay
       (format "%s-back" (car tail))
       (concat "Before.\n\nText here.\n\nxx^" (cadr tail))
       '(backspace backspace backspace backspace) 'each))))

(defconst djot-commands--selections
  '((upper-bare "A ^word~. More text." upper)
    (upper-expand "A ^Straße.~ More text." upper)))

(defun djot-commands-selections ()
  "Compare a tight selection with unchanged edges and Unicode expansion."
  (let ((inhibit-message t))
    (dolist (case djot-commands--selections)
      (djot-commands--replay (car case) (cadr case) (cddr case)))))

(defconst djot-commands--spans
  '((cut-three "First ^word.\n\nMiddle.\n\nLast word~ here." cut)
    (cut-whole "^First.\n\nMiddle.\n\nLast.~" cut)
    (replace-many "First ^word.\n\nMiddle.\n\nLast word~ here."
                  erase (yank "a\n\nb\n\nc\n\nd"))
    (redefine "First ^word.\n\nMiddle.\n\nLast word~ here."
              erase (yank "a\n\n[r]: /link\n\nb"))
    (refence "First ^word.\n\nMiddle.\n\nLast word~ here."
             erase (yank "a\n\n~~~\nbody\n~~~\n\nb"))))

(defun djot-commands-spans ()
  "Replay edits across three ordinary paragraphs, including fallbacks."
  (let ((interprogram-cut-function nil) (interprogram-paste-function nil)
        (inhibit-message t))
    (dolist (case djot-commands--spans)
      (djot-commands--replay (car case) (cadr case) (cddr case)))))

(defun djot-commands-counters ()
  "Probe all three counters before interpreting zero as no allocation."
  (let ((counts (djot-bench--event-allocations
                 1000 (lambda (n)
                        (list (make-list n nil) (make-string n ?a)
                              (make-vector n nil))))))
    (princ (format "%s,%d,%s\n" emacs-version emacs-build-number
                   (mapconcat #'number-to-string counts ",")))))

(defun djot-commands-article ()
  "Repeat the E6 insertion control at both locations in Why Not Rust?."
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (dolist (site '(intro body))
      (with-temp-buffer
        (djot-copy--prepare site)
        (unwind-protect
            (progn
              (djot-commands--warm)
              (djot-structure--measure site 'type "x"))
          (font-lock-mode -1))))))

(defun djot-commands--dense-edit (args)
  (dolist (step (car args))
    (if (eq step 'paint) (djot-commands--paint)
      (djot-commands--act step (nth 1 args) (nth 2 args))))
  (djot-commands--paint))

(defun djot-commands--dense (case pad)
  "Measure CASE between equal runs of PAD paragraphs."
  (let (times alloc full size)
    ;; One warm-up, one allocation sample and seven timed trials.
    (dotimes (i 9)
      ;; Service pending JIT timers from earlier buffers outside the trial.
      (sleep-for 0.001)
      (with-temp-buffer
        (let* ((kill-ring nil) (kill-ring-yank-pointer nil)
               (last-command nil) (this-command nil)
               (end (djot-commands--prepare (cadr case) pad
                                            (concat "\n\n" pad)))
               (args (list (cddr case) (point) end)))
          (setq size (buffer-size))
          (unwind-protect
              (progn
                (djot-commands--warm)
                (let ((context (djot--cache-context djot--edit-cache)))
                  (cond
                   ((zerop i)
                    (djot-commands--dense-edit args)
                    (setq full (not (eq context
                                        (djot--cache-context
                                         djot--edit-cache))))
                    (unless (equal (djot-buffer-events)
                                   (djot-parse (buffer-string)))
                      (error "Event mismatch for %s" (car case))))
                   ((= i 1)
                    (let ((base (djot-bench--event-allocations nil #'ignore)))
                      (setq alloc (seq-mapn
                                   #'- (djot-bench--event-allocations
                                        args #'djot-commands--dense-edit)
                                   base))))
                   (t
                    (push (djot-bench--elapsed
                           args 1 #'djot-commands--dense-edit nil)
                          times)))
                  (unless (eq full
                              (not (eq context
                                       (djot--cache-context
                                        djot--edit-cache))))
                    (error "Unstable rebuild for %s" (car case)))))
            (font-lock-mode -1)))))
    (princ (format "%s,%s,%d,%d,%.6f,%s\n" emacs-version (car case)
                   size (if full 1 0) (nth 3 (sort times #'<))
                   (mapconcat #'number-to-string alloc ",")))))

(defun djot-commands-time ()
  "Compare local and full reads with a thousand surrounding paragraphs."
  (let ((gc-cons-threshold (* 64 1024 1024))
        (interprogram-cut-function nil) (interprogram-paste-function nil)
        (inhibit-message t)
        (pad (djot-bench--repeat 500 "Edit sample *paragraph*.\n\n")))
    (dolist (name '(type delete copy-cross cut yank split yank-three
                    cut-cross upper-single up-two upper-tight upper-word))
      (djot-commands--dense (assq name djot-commands--cases) pad))
    (dolist (case djot-commands--selections)
      (djot-commands--dense case pad))
    (dolist (case djot-commands--spans)
      (djot-commands--dense case pad))
    (dolist (case '((each "Text here.^" ret paint ret paint type paint type)
                    (burst "Text here.^" ret ret type type)
                    (paste "Text here.^" (yank "\n\nxx"))
                    (back "Text here.\n\nxx^" backspace paint backspace
                          paint backspace paint backspace)))
      (djot-commands--dense case pad))))

(defun djot-commands--phases (case pad)
  "Time paragraph reads and vector resizing within refresh, then paint.
Run instrumented trials separately from the end-to-end measurements."
  (let ((times (make-vector 4 nil)))
    (dotimes (_ 7)
      (sleep-for 0.001)
      (with-temp-buffer
        (let* ((kill-ring nil) (kill-ring-yank-pointer nil)
               (last-command nil) (this-command nil)
               (end (djot-commands--prepare (cadr case) pad
                                            (concat "\n\n" pad)))
               (start (point))
               (cost (make-vector 4 0.0))
               (updates (if (fboundp 'djot--edit-overwrite)
                            '(djot--edit-localize djot--edit-overwrite
                              djot--edit-resize)
                          '(djot--edit-resize)))
               (timer (lambda (slot)
                        (lambda (fn &rest args)
                          (let ((t0 (current-time)))
                            (prog1 (apply fn args)
                              (aset cost slot
                                    (+ (aref cost slot)
                                       (float-time (time-since t0)))))))))
               (read (funcall timer 0)) (resize (funcall timer 1)))
          (unwind-protect
              (progn
                (djot-commands--warm)
                (dolist (step (cddr case))
                  (djot-commands--act step start end))
                (advice-add 'djot--edit-paragraph :around read)
                (dolist (fn updates) (advice-add fn :around resize))
                (garbage-collect)
                (let ((gc gcs-done) (t0 (current-time)) (case-fold-search nil))
                  (djot--edit-refresh)
                  (aset cost 2 (float-time (time-since t0)))
                  (setq t0 (current-time))
                  (djot-commands--paint)
                  (aset cost 3 (float-time (time-since t0)))
                  (unless (= gc gcs-done) (error "GC during phase sample")))
                (dotimes (i 4)
                  (aset times i (cons (* 1000 (aref cost i))
                                      (aref times i)))))
            (advice-remove 'djot--edit-paragraph read)
            (dolist (fn updates) (advice-remove fn resize))
            (font-lock-mode -1)))))
    (princ (format "%s,%s" emacs-version (car case)))
    (mapc (lambda (samples)
            (princ (format ",%.6f" (nth 3 (sort samples #'<)))))
          times)
    (terpri)))

(defun djot-commands-phases ()
  "Break down a structural command in a warm thousand-paragraph buffer."
  (let ((gc-cons-threshold (* 64 1024 1024))
        (interprogram-cut-function nil) (interprogram-paste-function nil)
        (inhibit-message t)
        (pad (djot-bench--repeat 500 "Edit sample *paragraph*.\n\n")))
    (dolist (name '(yank-three cut-cross kill-para upper-single replace-many))
      (djot-commands--phases (or (assq name djot-commands--cases)
                                 (assq name djot-commands--spans))
                             pad))))

(provide 'bench-commands)
;;; bench-commands.el ends here
