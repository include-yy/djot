;;; bench-scaling.el --- Djot growth benchmarks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run from a checkout after byte-compiling djot.el.
;;   emacs -Q --batch -L . -l bench/bench-scaling.el -f djot-bench-scaling
;;
;; Each row doubles a count of tokens, keys, lines or nesting levels.
;; Compare successive ratios for the same family.  Allocation counters
;; report cumulative work per document, not live memory.  The last column
;; counts entries to the named parser helper in a separate untimed parse.
;; A single entry can still scan many characters.  Timing is diagnostic,
;; so this benchmark intentionally has no machine-specific pass threshold.

;;; Code:

(require 'djot)

(defconst djot-bench--families
  '((literal-tags    160 djot--push-inlines)
    (autolinks       160 djot--push-inlines)
    (comparisons     160 djot--push-inlines)
    (wrapped-lines   160 djot--push-inlines)
    (late-markup     160 djot--push-inlines)
    (attribute-keys  200 djot--parse-attrs-at)
    (attribute-sets  200 djot--parse-attrs-at)
    (note-attrs      100 djot--parse-attrs-at)
    (bad-comments    100 djot--parse-attrs-at)
    (attribute-rows  100 djot--parse-attrs-at)
    (classes         400 djot--parse-attrs-at)
    (quoted-lines     60 djot--parse-attrs-at)
    (keys-on-lines    60 djot--parse-attrs-at)
    (brackets         80 djot--inline-pairs)
    (link-drafts      80 djot--inline-pairs)
    (nested-targets  500 djot--inline-pairs)
    (target-labels   250 djot--scan-destination)
    (target-parens   500 djot--scan-destination)
    (nested-spans    250 djot--inline-pairs)
    (nested-braces   250 djot--inline-pairs)
    (nested-images   250 djot--push-inlines)
    (implicit-labels 250 djot--label-content)
    (strong-spans    100 djot--inline-pairs)
    (mixed-spans     100 djot--inline-pairs)
    (broken-spans    100 djot--inline-pairs)
    (label-openers   250 djot--inline-pairs)
    (delayed-label   250 djot--inline-pairs)
    (quoted-pairs    100 djot--inline-pairs)
    (crossing-pairs  100 djot--inline-pairs)
    (quote-labels    100 djot--inline-pairs)
    (nested-simple   100 djot--inline-pairs)
    (trailing-slashes 250 djot--push-inlines)
    (draft-labels     100 djot--inline-pairs)
    (unclosed-code   100 djot--find-matching-backticks)
    (delimiter-run    40 djot--inline-pairs)
    (paired-run      500 djot--inline-pairs)
    (staggered-run   500 djot--inline-pairs)
    (braced-markup   100 djot--inline-pairs)
    (heading-notes   160 djot--heading-match)
    (nested-divs      20 djot--div-fence-match)
    (flat-divs        20 djot--div-fence-match)
    (nested-quotes    20 djot--parse-block-batch)
    (deep-quote-lines 20 djot--parse-block-batch)
    (nested-lists     20 djot--parse-block-batch)
    (list-lazy        20 djot--parse-block-batch)
    (list-indented   250 djot--parse-block-batch)
    (list-paragraphs 250 djot--parse-block-batch)
    (mixed-prefixes   20 djot--parse-block-batch)
    (caption-rows    100 djot--parse-table)
    (list-fences     100 djot--parse-block-batch)
    (lazy-notes      100 djot--indented-end)
    (nested-notes     20 djot--prescan)
    (nested-note-tail 20 djot--prescan)
    (indented-notes   20 djot--prescan)
    (mixed-quotes    160 djot--push-inlines))
  "Each case gives a family, a starting size, and a helper to count.")

(defun djot-bench--repeat (n s)
  "Return N copies of S joined together."
  (apply #'concat (make-list n s)))

(defun djot-bench--keys (n pattern)
  "Generate N distinct keys using format string PATTERN."
  (mapconcat (lambda (i) (format pattern i)) (number-sequence 1 n) ""))

(defun djot-bench--input (family n)
  "Build a document of size N for FAMILY."
  (pcase family
    ('literal-tags (djot-bench--repeat n "<span>note</span> "))
    ('autolinks (djot-bench--repeat n "<https://example.net> "))
    ('comparisons (djot-bench--repeat n "i<n and "))
    ((or 'wrapped-lines 'late-markup)
     (concat (djot-bench--repeat n "An ordinary line of text.\n")
             (if (eq family 'late-markup) "Last *line*." "Last line.")))
    ('attribute-keys (concat "x{" (djot-bench--keys n " k%04d=x") "}"))
    ('attribute-sets (concat "x" (djot-bench--keys n "{k%04d=x}")))
    ('note-attrs (djot-bench--repeat n "x[^n]{.a}{.b} "))
    ('bad-comments (djot-bench--repeat n "x{%{%[a](u)} "))
    ('attribute-rows (concat (djot-bench--keys n "{k%04d=x}\n") "text\n"))
    ('classes (concat "x{" (djot-bench--repeat n " .chapter") "}"))
    ('quoted-lines
     (concat "{title=\"note\n" (djot-bench--repeat n "  more notes\n")
             "  end\"}\ntext\n"))
    ('keys-on-lines
     (concat "{\n" (djot-bench--keys n "  k%04d=ok\n") "  }\ntext\n"))
    ('brackets (concat (make-string n ?\[) "math" (make-string n ?\])))
    ('link-drafts (djot-bench--repeat n "see [ref](draft "))
    ('target-labels (concat "[x](" (djot-bench--repeat n "[a][][^n]") ")"))
    ('target-parens
     (concat "[x](" (make-string n ?\() "[a][]" (make-string (1+ n) ?\))))
    ('nested-targets
     (concat (djot-bench--repeat n "[a](") "b" (make-string n ?\))))
    ('nested-spans
     (concat (make-string n ?\[) "text" (djot-bench--repeat n "]{.note}")))
    ('nested-braces
     (concat (djot-bench--repeat n "{*a ") "x" (djot-bench--repeat n "*}")))
    ('nested-images
     (concat (djot-bench--repeat n "![a ") "x"
             (djot-bench--repeat n "](img)")))
    ('implicit-labels
     (concat (make-string n ?\[) "x" (djot-bench--repeat n "][]")
             "\n\n[x]: /doc"))
    ('strong-spans
     (concat (djot-bench--repeat n "*[a ") "x"
             (djot-bench--repeat n "]{.x}*")))
    ('mixed-spans
     (concat (djot-bench--repeat n "*[a _[a ") "x"
             (djot-bench--repeat n "]{.s}_]{.s}*")))
    ('broken-spans (djot-bench--repeat n "*[a "))
    ('label-openers
     (concat "*[a " (djot-bench--repeat n "*x ") "tail](u)*"))
    ('delayed-label (concat "[a" (djot-bench--repeat n "]b") "](url)"))
    ('quoted-pairs (djot-bench--repeat n " \"a *b\" c*"))
    ('crossing-pairs (djot-bench--repeat n " {+_a{+b_c+}"))
    ('quote-labels (djot-bench--repeat n " '['](u)'"))
    ('nested-simple
     (concat (djot-bench--repeat n "*a ") "x" (make-string n ?*)))
    ('trailing-slashes (concat "x" (make-string n ?\\) " "))
    ('draft-labels (concat (djot-bench--repeat n "[*x*](") "draft\\ \n"))
    ('unclosed-code
     (concat (djot-bench--repeat n "![a ") "`" (djot-bench--repeat n "][]")))
    ('delimiter-run (concat "word " (make-string n ?_) " tail"))
    ('paired-run (let ((run (make-string n ?_))) (concat run "text" run)))
    ('staggered-run (concat (make-string n ?_) (djot-bench--repeat n "x_")))
    ('braced-markup (concat "x " (djot-bench--repeat n "{*x ") "end"))
    ('heading-notes (concat "# heading " (djot-bench--repeat n "[^a ")))
    ('nested-divs (concat (djot-bench--repeat n "::: note\n") "text\n"
                          (djot-bench--repeat n ":::\n")))
    ('flat-divs (djot-bench--repeat n "::: note\ntext\n:::\n\n"))
    ('nested-quotes (concat (djot-bench--repeat n "> ") "text"))
    ('deep-quote-lines
     (let ((prefix (djot-bench--repeat n "> ")))
       (concat prefix "x\n" prefix "y")))
    ('nested-lists (concat (djot-bench--repeat n "- ") "text"))
    ('list-lazy (concat (djot-bench--repeat n "- ") "text\nsecond line"))
    ((or 'list-indented 'list-paragraphs)
     (concat (djot-bench--repeat n "- ") "text\n"
             (when (eq family 'list-paragraphs) "\n")
             (make-string (* 2 n) ?\s) "continued"))
    ('mixed-prefixes (concat (djot-bench--repeat n "- > ") "text"))
    ('caption-rows (djot-bench--repeat n "|a|\n|:-|\n\n^ caption\n\n"))
    ('list-fences (djot-bench--repeat n "- ~~~\n  x\n  ~~~\nnext\n\n"))
    ('lazy-notes
     (concat "A[^n]\n\n[^n]: first\n"
             (djot-bench--repeat n "continued\n\n next\n")))
    ('nested-note-tail
     (concat "A[^n0001]\n\n" (djot-bench--keys n "[^n%04d]: ") "text\nlazy"))
    ('nested-notes
     (concat "A[^n0001]\n\n" (djot-bench--keys n "[^n%04d]: ") "text"))
    ('indented-notes
     (concat "A[^n0001]\n\n"
             (mapconcat (lambda (i)
                          (concat (make-string (* 2 (1- i)) ?\s)
                                  (format "[^n%04d]: text" i)))
                        (number-sequence 1 n) "\n\n")))
    ('mixed-quotes (djot-bench--repeat n " \"a b's"))))

(defun djot-bench--elapsed (doc count operation)
  "Return milliseconds per call for COUNT repetitions of OPERATION on DOC."
  (let ((gcs gcs-done)
        (start (current-time)))
    (dotimes (_ count) (funcall operation doc))
    (prog1 (/ (* 1000 (float-time (time-since start))) count)
      (unless (= gcs gcs-done)
        (error "GC during timed sample, reduce input size")))))

(defun djot-bench--measure (doc helper &optional operation)
  "Time OPERATION on DOC and measure allocation and HELPER calls separately.
OPERATION defaults to `djot-parse'."
  (let ((operation (or operation #'djot-parse))
        (gc-cons-threshold (* 64 1024 1024))
        (calls 0)
        times)
    (garbage-collect)
    (let* ((warm (djot-bench--elapsed doc 1 operation))
           (count (max 1 (min 100 (floor 4.0 (max 0.01 warm))))))
      (dotimes (_ 5)
        (garbage-collect)
        (push (djot-bench--elapsed doc count operation) times)))
    (let ((before (memory-use-counts)))
      (funcall operation doc)
      (let ((after (memory-use-counts))
            (counter (lambda (&rest _) (setq calls (1+ calls)))))
        (unwind-protect
            (progn
              (advice-add helper :before counter)
              (funcall operation doc))
          (advice-remove helper counter))
        (list (nth 2 (sort times #'<))
              (- (car after) (car before))
              (- (nth 4 after) (nth 4 before))
              (- (nth 2 after) (nth 2 before))
              calls)))))

(defun djot-bench-documents ()
  "Measure parsing and end-to-end HTML on the three pinned guide sources.
Run from the repository root.  File reading is outside timed regions."
  (princ (format "Emacs %s   %s\n" emacs-version (symbol-file 'djot-parse)))
  (princ "Document Operation Bytes ms Conses String-chars Vector-cells\n")
  (dolist (name '("quickstart-for-markdown-users" "cheatsheet" "syntax"))
    (let ((doc (with-temp-buffer
                 (let ((coding-system-for-read 'utf-8-unix))
                   (insert-file-contents (concat "spec/djot/doc/" name ".md")))
                 (buffer-string))))
      (dolist (op '(djot-parse djot-render-html))
        (let ((sample (djot-bench--measure doc 'djot--push-inlines op)))
          (princ (format "%s %s %d %.4f %d %d %d\n"
                         name op (string-bytes doc) (car sample)
                         (nth 1 sample) (nth 2 sample) (nth 3 sample))))))))

(defun djot-bench-scaling ()
  "Print median parse times, doubling ratios, allocations and scan counts."
  (princ (format "Emacs %s   %s\n" emacs-version (symbol-file 'djot-parse)))
  (princ (concat "Family               N    Bytes       ms   Ratio   Conses"
                 "   String chars    Vector cells    Calls  Helper\n"))
  (dolist (spec djot-bench--families)
    (let ((n (cadr spec)) (helper (nth 2 spec)) previous)
      (dotimes (_ 3)
        (let* ((doc (djot-bench--input (car spec) n))
               (sample (djot-bench--measure doc helper))
               (ms (car sample)))
          (princ (format "%-17s %4d %8d %8.4f %7s %8d %14d %15d %8d  %s\n"
                         (car spec) n (string-bytes doc) ms
                         (if previous (format "%.2fx" (/ ms previous)) "-")
                         (nth 1 sample) (nth 2 sample)
                         (nth 3 sample) (nth 4 sample) helper))
          (setq previous ms n (* 2 n)))))))

;;; bench-scaling.el ends here
