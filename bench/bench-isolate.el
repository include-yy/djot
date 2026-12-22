;;; bench-isolate.el --- Guide cost isolation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Use djot-bench-recovery with an unmodified parser of any P5 stage.
;; The earlier isolation experiments target 3dc0b1f.  Some substitutes
;; deliberately omit work or replay saved answers for a fixed input.
;; Never install them in a user session.  No parser source is written.
;; See docs/history/parser/guide-isolation.md for the controls.

;;; Code:

(require 'bytecomp)
(require 'djot)
(require 'djot-html nil t)

(declare-function djot-bench--elapsed "bench-scaling"
                  (doc count operation prepare))
(declare-function djot-bench--event-allocations "bench-scaling" (doc operation))

(declare-function djot-bench--gc-sample "bench-scaling"
                  (doc operation count high))
(declare-function djot-bench--event-input "bench-scaling" (name))
(defvar djot-bench--event-cases)

(defun djot-isolate--compile (name &rest edits)
  "Byte-compile a private copy of NAME with unique literal EDITS."
  (with-temp-buffer
    (insert-file-contents
     (concat (file-name-sans-extension (symbol-file name)) ".el"))
    (search-forward (concat "(defun " (symbol-name name) " "))
    (beginning-of-line)
    (let ((beg (point)))
      (read (current-buffer))
      (narrow-to-region beg (point)))
    (let ((case-fold-search nil) (lexical-binding t))
      (dolist (edit edits)
        (goto-char (point-min))
        (unless (search-forward (car edit) nil t)
          (error "Missing edit in %s.  Load the 3dc0b1f parser" name))
        (when (save-excursion (search-forward (car edit) nil t))
          (error "Ambiguous edit in %s" name))
        (replace-match (cdr edit) t t))
      (goto-char (point-min))
      (let* ((form (read (current-buffer)))
             (code (byte-compile (cons 'lambda (cddr form)))))
        (when (and (null edits)
                   (not (equal (aref code 1) (aref (symbol-function name) 1))))
          (error "Recompiled instructions differ for %s" name))
        code))))

(defun djot-isolate--row-p (line pos)
  "Check LINE at POS for a visible closing pipe without slicing cells."
  (let ((end (1- (length line))))
    (while (and (> end pos) (djot--hspace-p (aref line end)))
      (setq end (1- end)))
    (and (> end pos) (= (aref line end) ?|)
         (djot--table-end-visible-p line (1+ pos) end))))

(defvar djot-isolate--heads nil)
(defvar djot-isolate--answers)
(defvar djot-isolate--cursor)

(defun djot-isolate--replay (_a _b _c &optional _d _e _f)
  "Return the next precomputed answer.  Valid only for one recorded input."
  (prog1 (aref djot-isolate--answers djot-isolate--cursor)
    (setq djot-isolate--cursor (1+ djot-isolate--cursor))))

(defun djot-isolate--record (helper doc operation)
  "Capture HELPER's results during one OPERATION on DOC, outside timing."
  (let* (answers
         (save (lambda (result) (push result answers) result)))
    (unwind-protect
        (progn
          (advice-add helper :filter-return save)
          (funcall operation doc))
      (advice-remove helper save))
    (when (eq helper 'djot--prescan-item)
      (dolist (answer answers)
        (unless (integerp answer)
          (error "Cannot replay a mutable child scan frame"))))
    (vconcat (nreverse answers))))

(defun djot-isolate--classify (_line _pos)
  "Placeholder for the private classifier without the second list test."
  (error "No classifier installed"))

(defun djot-isolate--variants ()
  "Return named lists of temporary function replacements."
  (let* ((kind 'djot--block-line-kind)
         (scan 'djot--scan-definitions)
         (pairs 'djot--inline-pairs)
         (row "(and (= ch ?|) (djot--table-row line pos))")
         (test (cons row "(and (= ch ?|) (djot-isolate--row-p line pos))"))
         (again "(eq (djot--block-line-kind line fpos) 'paragraph)")
         (minimal
          (concat "(not (or (and (memq fc '(?- ?*)) "
                  "(djot--thematic-break-p line)) "
                  "(and (= fc ?|) (djot--table-row line fpos))))"))
         (no-list (cons (concat "((and (djot--list-plausible-p line pos)\n"
                                "           (setq match "
                                "(djot--list-marker-match line)))\n"
                                "      (and (< (djot--lm-body-start match)"
                                " (length line)) 'container))")
                        ""))
         (fast (djot-isolate--compile kind test)))
    (dolist (name (list kind scan pairs)) (djot-isolate--compile name))
    (list
     '(control)
     (list 'table-skip
           (cons kind (djot-isolate--compile kind (cons row "(= ch ?|)"))))
     (list 'table-test (cons kind fast))
     (list 'no-retry
           (cons 'djot-isolate--classify (djot-isolate--compile kind no-list))
           (cons scan (djot-isolate--compile
                       scan (cons again
                                  (string-replace "djot--block-line-kind"
                                                  "djot-isolate--classify"
                                                  again)))))
     (list 'fallback
           (cons scan (djot-isolate--compile scan (cons again minimal))))
     (list 'combined
           (cons kind fast)
           (cons scan (djot-isolate--compile
                       scan (cons again
                                  (string-replace "djot--table-row"
                                                  "djot-isolate--row-p"
                                                  minimal)))))
     (list 'heads
           (cons pairs (djot-isolate--compile
                        pairs (cons "(make-vector 256 nil)"
                                    "(fillarray djot-isolate--heads nil)"))))
     '(items (djot--prescan-item . djot-isolate--replay))
     '(pairs (djot--inline-pairs . djot-isolate--replay)))))

(defun djot-bench-isolate-check ()
  "Verify short pipe rows and a negative control on a malformed row."
  (unless noninteractive (error "Use a disposable batch process"))
  (let ((alphabet "x| -:\\`")
        (doc "|oops\n[r]: /u\n\n[x][r]"))
    ;; Enumerate the empty body and all bodies up to five characters.
    (dotimes (i 19608)
      (let ((v i) (body ""))
        (while (> v 0)
          (setq v (1- v)
                body (concat body (string (aref alphabet (% v 7))))
                v (/ v 7)))
        (let ((line (concat "|" body "|")))
          (unless (eq (not (djot--table-row line))
                      (not (djot-isolate--row-p line 0)))
            (error "Row mismatch: %S" line)))))
    (let ((expected (djot-render-html doc)))
      (dolist (variant (djot-isolate--variants))
        (unless (memq (car variant) '(items pairs))
          (let ((result (djot-isolate--run variant doc #'djot-render-html
                                          1 'check)))
            (unless (eq (equal expected result)
                        (not (eq (car variant) 'table-skip)))
              (error "Unexpected negative control for %s" (car variant)))))))
    (princ "Checked 19608 rows and the malformed-row control\n")))

(defun djot-isolate--run (variant doc op count mode)
  "Run VARIANT with DOC and OP in validation, timing or allocation MODE.
COUNT operations are run only during timing.  Restore all definitions."
  (let* ((helper (pcase (car variant)
                   ('pairs 'djot--inline-pairs)
                   ('items 'djot--prescan-item)))
         (answers (when helper (djot-isolate--record helper doc op)))
         (djot-isolate--answers
          (if (eq mode 'time) (apply #'vconcat (make-list count answers))
            answers))
         (djot-isolate--cursor 0)
         (djot-isolate--heads (make-vector 256 nil))
         originals)
    (unwind-protect
        (progn
          (dolist (edit (cdr variant))
            (push (cons (car edit) (symbol-function (car edit))) originals)
            (fset (car edit) (cdr edit)))
          (prog1 (pcase mode
                   ('time (djot-bench--elapsed doc count op nil))
                   ('alloc (djot-bench--event-allocations doc op))
                   ('gc (djot-bench--gc-sample doc op count nil))
                   ('check (funcall op doc)))
            (when (and helper
                       (/= djot-isolate--cursor (length djot-isolate--answers)))
              (error "Replay count changed for %s" helper))))
      (dolist (old originals) (fset (car old) (cdr old))))))

(defun djot-isolate--pull (doc)
  "Read all events for DOC in order."
  (let ((parser (djot-parser-create doc)) events event)
    (while (setq event (djot-parser-next parser)) (push event events))
    (nreverse events)))

(defun djot-isolate--check (variant doc events html)
  "Check VARIANT on DOC against the baseline EVENTS and HTML."
  (unless (and (equal events (djot-isolate--run variant doc #'djot-parse
                                                1 'check))
               (equal events (djot-isolate--run variant doc #'djot-isolate--pull
                                                1 'check))
               (equal html (djot-isolate--run variant doc #'djot-render-html
                                              1 'check)))
    (error "Guide mismatch for %s" (car variant))))

(defun djot-isolate--measure (variant name doc op reverse-order)
  "Measure OP on DOC named NAME, bracketing VARIANT by the original.
REVERSE-ORDER swaps the two roles."
  (let* ((base '(control))
         (count (max 6 (/ 160000 (string-bytes doc))))
         (order (if reverse-order (list variant base base variant)
                  (list base variant variant base)))
         (original (djot-isolate--run base doc op 1 'alloc))
         (changed (djot-isolate--run variant doc op 1 'alloc))
         (times (make-vector 4 nil))
         (indices (if reverse-order '(1 0 3 2) '(0 1 2 3))))
    ;; Store both execution orders in the same CSV columns.
    (dolist (run order)
      (aset times (pop indices) (djot-isolate--run run doc op count 'time)))
    (princ (apply #'format
                  (concat "%s,%s,%s,%d,%d,%.7f,%.7f,%.7f,%.7f,"
                          "%d,%d,%d,%d,%d,%d\n")
                  name (car variant) op (string-bytes doc) count
                  (append times original changed)))))

(defun djot-bench-isolate (&optional reverse-order)
  "Run diagnostic variants on three guides, optionally in REVERSE-ORDER."
  (unless noninteractive (error "Use a disposable batch process"))
  (let ((gc-cons-threshold (* 64 1024 1024))
        (variants (djot-isolate--variants)))
    (princ (concat "guide,variant,operation,bytes,repeats,base1,variant1,"
                   "variant2,base2,cons,chars,cells,new_cons,new_chars,"
                   "new_cells\n"))
    (dolist (name '("quickstart-for-markdown-users" "cheatsheet" "syntax"))
      (let* ((doc (with-temp-buffer
                    (let ((coding-system-for-read 'utf-8-unix))
                      (insert-file-contents
                       (concat "spec/djot/doc/" name ".md")))
                    (buffer-string)))
             (events (djot-parse doc))
             (html (djot-events-to-html events)))
        ;; Load timer dependencies and warm every public entry before
        ;; measuring even the unchanged control.
        (dolist (op '(djot-parser-create djot-parse djot-render-html))
          (djot-bench--elapsed doc 5 op nil))
        (dolist (variant (if reverse-order (reverse variants) variants))
          (djot-isolate--check variant doc events html)
          (dolist (op '(djot-parser-create djot-parse djot-render-html))
            (djot-isolate--measure variant name doc op reverse-order)))))))

(defun djot-bench-isolate-gc (&optional reverse-order)
  "Test ordinary guide and dense markup rendering under the caller's GC policy.
Use the same repetition counts as the event benchmark.  REVERSE-ORDER
reverses the order of variants, not the order of documents."
  (unless noninteractive (error "Use a disposable batch process"))
  (let* ((all (djot-isolate--variants))
         (cases (list (assq 'control all) (assq 'heads all)
                      (assq 'combined all))))
    (princ (concat "guide,variant,bytes,count,threshold,percentage,"
                   "total_ms,first_gcs,gcs,gc_ms,cons,chars,cells\n"))
    (dolist (spec djot-bench--event-cases)
      (let ((name (car spec)) (n (cadr spec)))
        (when (or (stringp name) (eq name 'markup))
          (let* ((doc (djot-bench--event-input name))
                 (events (djot-parse doc))
                 (html (djot-events-to-html events))
                 (op #'djot-render-html))
            (dolist (variant (if reverse-order (reverse cases) cases))
              (djot-isolate--check variant doc events html)
              (let ((alloc (djot-isolate--run variant doc op 1 'alloc))
                    (sample (djot-isolate--run variant doc op n 'gc)))
                (princ (apply #'format
                              (concat "%s,%s,%d,%d,%d,%s,%.4f,%d,%d,%.4f,"
                                      "%d,%d,%d\n")
                              name (car variant) (string-bytes doc) n
                              gc-cons-threshold gc-cons-percentage
                              (append sample alloc)))))))))))

;;;; Whole-parser measurements without function replacements

(defun djot-bench-recovery ()
  "Measure one complete parser revision in a fresh batch process.
Report median milliseconds per call with no GC, then one group of
direct renders under the default GC settings.  See guide-recovery."
  (dolist (spec djot-bench--event-cases)
    (let ((name (car spec)) (n (cadr spec)))
      (when (or (stringp name) (eq name 'markup))
        (let* ((doc (djot-bench--event-input name))
               (events (djot-parse doc))
               (html (djot-events-to-html events))
               (hash (secure-hash 'sha256 (prin1-to-string (list events html))))
               (bytes (string-bytes doc))
               (count (max 2 (/ 300000 bytes))))
          (unless (and (equal events (djot-isolate--pull doc))
                       (equal html (djot-render-html doc)))
            (error "Inconsistent output for %s" name))
          (let ((gc-cons-threshold (* 64 1024 1024)))
            (dolist (op (if (stringp name)
                            '(djot-parser-create djot-parse djot-render-html)
                          '(djot-render-html)))
              (djot-bench--elapsed doc 2 op nil)
              (let ((alloc (djot-bench--event-allocations doc op)) times)
                (dotimes (_ 3)
                  (push (djot-bench--elapsed doc count op nil) times))
                (princ (apply #'format "%s %s %s %d %d %.7f %d %d %d\n"
                              name op hash bytes count
                              (cadr (sort times #'<)) alloc)))))
          (princ (apply #'format "%s gc %s %d %d %.5f %d %d %.4f\n"
                        name hash bytes n
                        (djot-bench--gc-sample doc #'djot-render-html
                                               n nil))))))))

;;; bench-isolate.el ends here
