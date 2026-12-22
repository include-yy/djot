;;; bench-scaling.el --- Djot growth benchmarks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run after compiling djot.el and djot-html.el.  Historical revisions
;; used by guide_history.py have both sets of entry points in djot.el.
;;   emacs -Q --batch -L . -l bench/bench-scaling.el -f djot-bench-scaling
;; For block scans, also load bench/bench-depth.el.  Run
;; djot-bench-block-scans on djot.elc and djot-bench-block-visits on
;; djot.el so advice can observe helpers inlined by the byte compiler.
;;
;; Each row doubles a count of tokens, keys, lines or nesting levels.
;; Compare successive ratios for the same family.  Allocation counters
;; report cumulative work per document, not live memory.  The last column
;; counts entries to the named parser helper in a separate untimed parse.
;; A single entry can still scan many characters.  Timing is diagnostic,
;; so this benchmark intentionally has no machine-specific pass threshold.

;;; Code:

(require 'djot)
(require 'djot-html nil t)

(declare-function djot-bench-depth-input "bench-depth" (family n))
(declare-function djot--pstate-events "djot" (state))

(defconst djot-bench--families
  '((literal-tags    160 djot--push-inlines)
    (autolinks       160 djot--push-inlines)
    (unicode-urls    512 djot--push-inlines)
    (unicode-words   512 djot--wrap-last-word)
    (unicode-refs    512 djot--reference-start)
    (unicode-pipes   512 djot--split-table-cells)
    (unicode-attrs   512 djot--try-block-attrs-src)
    (unicode-inline  512 djot--quoted-attr)
    (unicode-block   512 djot--quoted-attr)
    (unicode-target  512 djot--scan-destination)
    (unicode-label   512 djot--finish-reference)
    (unicode-nested  256 djot--resolve-labels)
    (div-attrs        64 djot--next-attr-line)
    (attr-lookahead  128 djot--next-attr-line)
    (lazy-attrs      128 djot--next-attr-line)
    (label-autolinks 2048 djot--inline-pairs)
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
    (nested-deletes  512 djot--push-inlines)
    (nested-links   1024 djot--push-inlines)
    (nested-urls    1024 djot--scan-destination)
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
    (braced-markup   100 djot--inline-read-brace)
    (heading-notes   160 djot--heading-bounds)
    (nested-divs      20 djot--div-fence-match)
    (flat-divs        20 djot--div-fence-match)
    (nested-quotes    20 djot--pass1-open-blockquote)
    (deep-quote-lines 20 djot--quote-content-start)
    (nested-lists     20 djot--pass1-open-list)
    (list-lazy        20 djot--pass1-open-list)
    (list-indented   250 djot--pass1-open-list)
    (list-paragraphs 250 djot--pass1-open-list)
    (mixed-prefixes   20 djot--pass1-close-frame)
    (caption-rows    100 djot--pass1-open-table)
    (list-fences     100 djot--pass1-open-code)
    (lazy-notes      100 djot--pass1-open-footnote)
    (nested-notes     20 djot--pass1-open-footnote)
    (nested-note-tail 20 djot--pass1-open-footnote)
    (indented-notes   20 djot--pass1-open-footnote)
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
    ('unicode-urls (djot-bench--repeat n "<https://中文测试> "))
    ('unicode-words (djot-bench--repeat n "中文{.c} "))
    ('unicode-refs (djot-bench--repeat n "[中 文][中 文] "))
    ('unicode-pipes (concat "|" (djot-bench--repeat n "中\\|文|")))
    ('unicode-attrs (djot-bench--repeat n "{title=\"中文\"}\ntext\n\n"))
    ('unicode-inline (djot-bench--repeat n "中文{title=\"中\n文\"} "))
    ('unicode-block (djot-bench--repeat n "{title=\"中\n 文\"}\ntext\n\n"))
    ('unicode-target (djot-bench--repeat n "[中](中\n文) "))
    ('unicode-label (concat (djot-bench--repeat n "[*中 文*][] ")
                            "\n\n[中 文]: /u"))
    ('unicode-nested (concat (djot-bench--repeat n "[[[*中 文*][]][]][] ")
                             "\n\n[中 文]: /u"))
    ('div-attrs (concat "::: a\n# H\n {%}{%\n"
                        (djot-bench--repeat n " ::: a\n # H\n {%}{%\n")))
    ('attr-lookahead (concat "# H\n" (djot-bench--repeat n " {%}{%\n")))
    ('lazy-attrs (concat "> x\n" (djot-bench--repeat n " {%}{%\n")))
    ('label-autolinks (concat "[" (djot-bench--repeat n "<s:a>") "](u)"))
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
    ('nested-deletes
     (concat (djot-bench--repeat n "{-") "a" (djot-bench--repeat n " b-}")))
    ('nested-links
     (concat (make-string n ?\[) "a" (djot-bench--repeat n "](u) b")))
    ('nested-urls
     (concat (make-string n ?\[) "x" (djot-bench--repeat n "]((a))")))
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

(defun djot-bench--elapsed (doc count operation prepare)
  "Time COUNT calls to OPERATION in milliseconds per call.
Apply PREPARE to DOC before timing when each call needs fresh state."
  (let (inputs)
    (dotimes (_ count)
      (push (if prepare (funcall prepare doc) doc) inputs))
    (garbage-collect)
    (let ((gcs gcs-done)
          (start (current-time)))
      (dolist (input inputs) (funcall operation input))
      (prog1 (/ (* 1000 (float-time (time-since start))) count)
        (unless (= gcs gcs-done)
          (error "GC during timed sample, reduce input size"))))))

(defun djot-bench--measure (doc helper &optional operation prepare)
  "Time OPERATION on DOC and measure allocation and HELPER calls separately.
OPERATION defaults to `djot-parse'.  Exclude PREPARE from all three passes."
  (let ((operation (or operation #'djot-parse))
        (gc-cons-threshold (* 64 1024 1024))
        (calls 0)
        times)
    ;; A definition-only document can be expensive to prepare but yield
    ;; no events.  Bound setup work without charging it to the Pull time.
    (let* ((setup (if prepare (djot-bench--elapsed doc 1 prepare nil) 0))
           (warm (djot-bench--elapsed doc 1 operation prepare))
           (count (max 1 (min 100 (floor 4.0 (max 0.01 setup warm))))))
      (dotimes (_ 5)
        (push (djot-bench--elapsed doc count operation prepare) times)))
    (let* ((input (if prepare (funcall prepare doc) doc))
           (before (memory-use-counts)))
      (funcall operation input)
      (let ((after (memory-use-counts))
            (fresh (if prepare (funcall prepare doc) doc))
            (counter (lambda (&rest _) (setq calls (1+ calls)))))
        (unwind-protect
            (progn
              (advice-add helper :before counter)
              (funcall operation fresh))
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
      (unless (fboundp helper) (error "Missing scaling probe: %s" helper))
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

;;;; Event payloads and output growth

(defun djot-bench--output-input (family n)
  "Build a document with N links or images for FAMILY."
  (if (eq family 'shared-url)
      (concat (djot-bench--repeat n "[x][r]") "\n\n[r]: /" (make-string n ?a))
    (concat (djot-bench--repeat n (if (eq family 'images) "![a " "[a "))
            "x" (djot-bench--repeat n "][]"))))

(defun djot-bench-output-sizes ()
  "Compare event counts, retained reference text and rendered characters.
Count distinct href strings by identity.  Check both readers and renderers
outside the timing and allocation samples."
  (princ (format "Emacs %s   %s\n" emacs-version (symbol-file 'djot-parse)))
  (princ (concat "Family N Bytes Events Ref-chars Hrefs HTML-chars Operation "
                 "ms Conses String-chars Vector-cells Pair-calls\n"))
  (dolist (family '(links images shared-url))
    (dolist (n '(128 256 512))
      (let* ((doc (djot-bench--output-input family n))
             (events (djot-parse doc))
             (parser (djot-parser-create doc))
             (html (djot-render-html doc))
             (urls (make-hash-table :test 'eq))
             (chars 0))
        (dolist (event events)
          (unless (equal event (djot-parser-next parser))
            (error "Pull mismatch in %s at %d" family n))
          (when (eq (car event) 'start)
            (let ((meta (nth 2 event)))
              (setq chars (+ chars (length (plist-get meta :reference))))
              (when-let* ((url (plist-get meta :href)))
                (puthash url t urls)))))
        (when (or (djot-parser-next parser)
                  (not (equal html (djot-events-to-html events))))
          (error "Unexpected output in %s at %d" family n))
        (dolist (op '(djot-parse djot-render-html))
          (princ (apply #'format "%s %d %d %d %d %d %d %s %.4f %d %d %d %d\n"
                        family n (string-bytes doc) (length events) chars
                        (hash-table-count urls) (length html) op
                        (djot-bench--measure doc 'djot--inline-pairs op))))))))

;;;; Scaled inputs from spec/djot.js/src/pathological.spec.ts

(defconst djot-bench--pathological
  '(("nested strong emph" ("_a *a " . 65) "b" (" a* a_" . 65))
    ("many emph closers with no openers" ("a_ " . 65))
    ("many emph openers with no closers" ("_a " . 65))
    ("many link closers with no openers" ("a]" . 65))
    ("many link openers with no closers" ("[a" . 65))
    ("mismatched openers and closers" ("*a_ " . 50))
    ("issue cmark#389" ("*a " . 20) ("_a*_ " . 20))
    ("openers and closers multiple of 3" "a**b" ("8* " . 50))
    ("link openers and emph closers" ("[ a_" . 50))
    ("pattern [ (]( repeated" ("[ (](" . 80))
    ("nested brackets" ("[" . 50) "a" ("]" . 50))
    ("nested block quotes" ("> " . 50) "a")
    ("deeply nested lists" lists)
    ("backticks" backticks)
    ("unclosed links" ("[a](<b" . 30))
    ("unclosed attributes" ("a{#id k=" . 30))
    ("unclosed link destinations" ("[label](blah  " . 30))
    ("unbalanced paren in link label" ("[label)](foo " . 30))
    ("balanced nested parens in destinations" ("[label](foo (bar (baz)) " . 30))
    ("footnote reference starts" ("[^" . 200)))
  "Upstream names and input pieces in order.  Upstream uses N = 500.")

(defun djot-bench--pathological-input (spec n)
  "Build SPEC at size N, preserving literal pieces and repeat factors."
  (mapconcat
   (lambda (part)
     (pcase part
       ('lists
        (mapconcat (lambda (i) (concat (make-string i ?\s) "* a\n"))
                   (number-sequence 1 n) ""))
       ('backticks
        (mapconcat (lambda (i) (concat "e" (make-string i ?`)))
                   (number-sequence 1 (* 5 n)) ""))
       ((pred stringp) part)
       (_ (djot-bench--repeat (* (cdr part) n) (car part)))))
   (cdr spec) ""))

(defun djot-bench-pathological ()
  "Measure scaled versions of all twenty pinned djot.js parse workloads."
  (princ (format "Emacs %s   %s\n" emacs-version (symbol-file 'djot-parse)))
  (princ "Family\tN\tBytes\tms\tConses\tString-chars\tVector-cells\tCalls\n")
  (dolist (spec djot-bench--pathological)
    (dolist (n '(16 32 64))
      (let* ((doc (djot-bench--pathological-input spec n))
             (sample (djot-bench--measure doc 'djot--push-inlines)))
        (princ (apply #'format "%s\t%d\t%d\t%.4f\t%d\t%d\t%d\t%d\n"
                      (car spec) n (string-bytes doc) sample))))))

;;;; Definition scans and block event generation

(defconst djot-bench--block-sizes
  '((scan-lists 64) (plain-tail 64) (list-code 64) (plain-code 64)
    (scan-quotes 16) (scan-note-lists 16) (mixed-lists 16) (definitions 16)
    (quotes 16) (mixed-blocks 16) (note-body 16)
    (scan-notes 64) (div-code 64) (mixed-prefixes 64))
  "Initial depths.  Multiline staircases have quadratic input size.")

(defun djot-bench--block-input (family n)
  "Build FAMILY at depth N, including equal-byte controls."
  (pcase family
    ('plain-tail
     (string-replace "[r]: /u" "plain x"
                     (djot-bench-depth-input 'scan-lists n)))
    ('plain-code
     (string-replace "~~~" "abc" (djot-bench-depth-input 'list-code n)))
    (_ (djot-bench-depth-input family n))))

(defun djot-bench--drain (parser)
  "Consume PARSER to EOF, including any referenced footnotes."
  (while (djot-parser-next parser)))

(defun djot-bench--each-block (columns report)
  "Print COLUMNS and call REPORT with family, depth and document."
  (princ (format "Emacs %s   %s\n" emacs-version (symbol-file 'djot-parse)))
  (princ (concat "Family N Phase " columns "\n"))
  (dolist (spec djot-bench--block-sizes)
    (let ((family (car spec)) (n (cadr spec)))
      (dotimes (_ 3)
        (funcall report family n (djot-bench--block-input family n))
        (setq n (* 2 n))))))

(defun djot-bench-block-scans ()
  "Time parser creation and subsequent Pull consumption independently.
Calls count block opening passes during creation and IR ranges during Pull."
  (djot-bench--each-block
   "Bytes ms Conses String-chars Vector-cells Calls"
   (lambda (family n doc)
     (dolist (phase '(scan pull))
       (let ((sample (if (eq phase 'scan)
                         (djot-bench--measure doc 'djot--pass1-open-blocks
                                              #'djot-parser-create)
                       (djot-bench--measure doc 'djot--emit-ir-range
                                            #'djot-bench--drain
                                            #'djot-parser-create))))
         (princ (apply #'format "%s %d %s %d %.4f %d %d %d %d\n"
                       family n phase (string-bytes doc) sample)))))))

(defun djot-bench--block-visits (doc phase)
  "Count prefix checks and characters processed for DOC during PHASE.
Observe the original helper results in a separate, untimed source run."
  (let* ((parser (when (eq phase 'pull) (djot-parser-create doc)))
         (calls 0) (spaces 0) (stripped 0) (quotes 0) (breaks 0)
         (position
          (lambda (fn line beg end)
            (let ((pos (funcall fn line beg end)))
              (setq calls (1+ calls)
                    spaces (+ spaces (- pos beg)))
              pos)))
         (strip
          (lambda (fn line beg end n)
            (let ((pos (funcall fn line beg end n)))
              (setq stripped (+ stripped (- pos beg)))
              pos)))
         (quote-prefix (lambda (&rest _) (setq quotes (1+ quotes))))
         (thematic (lambda (&rest _) (setq breaks (1+ breaks)))))
    (unwind-protect
        (progn
          (advice-add 'djot--scan-hspace :around position)
          (advice-add 'djot--strip-indent-offset :around strip)
          (advice-add 'djot--quote-content-start :before quote-prefix)
          (advice-add 'djot--thematic-break-stop :before thematic)
          (if parser (djot-bench--drain parser) (djot-parser-create doc)))
      (advice-remove 'djot--scan-hspace position)
      (advice-remove 'djot--strip-indent-offset strip)
      (advice-remove 'djot--quote-content-start quote-prefix)
      (advice-remove 'djot--thematic-break-stop thematic))
    (list calls spaces stripped quotes breaks)))

(defun djot-bench-block-visits ()
  "Count work hidden by the frame entry counts in the timing report."
  (unless (string-suffix-p ".el" (symbol-file 'djot-parse))
    (error "Load djot.el explicitly to count inlined helpers"))
  (djot-bench--each-block
   "Hspace-calls Spaces Stripped-indent Quote-calls Break-calls"
   (lambda (family n doc)
     (dolist (phase '(scan pull))
       (princ (apply #'format "%s %d %s %d %d %d %d %d\n"
                     family n phase (djot-bench--block-visits doc phase)))))))

;;;; Event batches, allocation and collection

(defconst djot-bench--event-cases
  '(("quickstart-for-markdown-users" 256) ("cheatsheet" 128) ("syntax" 32)
    (text 16) (paragraphs 16) (div 16) (markup 4))
  "Guide sources or synthetic workloads and calls per timed sample.")

(defun djot-bench--event-input (name)
  "Build the event workload NAME outside the measured region."
  (if (stringp name)
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents (concat "spec/djot/doc/" name ".md")))
        (buffer-string))
    (let ((line (make-string 30 ?a)))
      (pcase name
        ('text (make-string 65536 ?a))
        ('markup (djot-bench--repeat 2048 "*a* _b_ [c](u) [d]{.s} *e* _f_\n\n"))
        ('paragraphs (djot-bench--repeat 2048 (concat line "\n\n")))
        ('div (concat "::: box\n" (djot-bench--event-input 'paragraphs)
                      ":::\n"))))))

(defun djot-bench--pull-all (doc)
  "Read DOC to EOF without accumulating a second event list."
  (djot-bench--drain (djot-parser-create doc)))

(defun djot-bench--pull-first (doc)
  "Read through the first event of DOC, including parser creation."
  (djot-parser-next (djot-parser-create doc)))

(defun djot-bench--batches (doc operation)
  "Check OPERATION against full parsing of DOC, outside the measurements.
Count shared event objects at corresponding positions, nonempty batches,
largest batch and emitted IR ranges, including those yielding no events."
  (let* ((events (djot-parse doc))
         (remaining events)
         (shared 0) (batches 0) (peak 0) (reads 0)
         (count-read (lambda (&rest _) (setq reads (1+ reads))))
         (check
          (lambda (queue)
            (when queue
              (setq batches (1+ batches) peak (max peak (length queue)))
              (dolist (event queue)
                (unless (and remaining (equal event (car remaining)))
                  (error "Event mismatch in %s" operation))
                (when (eq event (pop remaining)) (setq shared (1+ shared)))))))
         (inspect (lambda (pstate &rest _)
                    (funcall check (djot--pstate-events pstate)))))
    (unwind-protect
        (progn
          (advice-add 'djot--emit-ir-range :before count-read)
          (if (eq operation 'djot-parse)
              (funcall check (djot-parse doc))
            (advice-add 'djot--parser-refill :after inspect)
            (let ((result (funcall operation doc)))
              (when (and (eq operation 'djot-render-html)
                         (not (equal result (djot-events-to-html events))))
                (error "HTML mismatch"))))
          (if (eq operation 'djot-bench--pull-first)
              (unless (= batches 1) (error "Expected one nonempty batch"))
            (when remaining (error "Missing events in %s" operation))))
      (advice-remove 'djot--parser-refill inspect)
      (advice-remove 'djot--emit-ir-range count-read))
    (list (length events) shared batches peak reads)))

(defun djot-bench--event-allocations (doc operation)
  "Count conses, string characters and vector cells in one OPERATION on DOC."
  (let ((before (memory-use-counts)))
    (funcall operation doc)
    (let ((after (memory-use-counts)))
      (list (- (car after) (car before))
            (- (nth 4 after) (nth 4 before))
            (- (nth 2 after) (nth 2 before))))))

(defun djot-bench-document-stream (&optional include-create)
  "Time individual guide operations requested by guide_history.py.
Read the document array once.  A job index selects a document and
operation.  INCLUDE-CREATE adds parser creation before parse and HTML.
A blank line ends the run."
  (let* ((ops (if include-create
                  [djot-parser-create djot-parse djot-render-html]
                [djot-parse djot-render-html]))
         (gc-cons-threshold (* 64 1024 1024))
         (coding-system-for-read 'utf-8-unix)
         (docs (with-temp-buffer
                 (insert-file-contents (pop command-line-args-left))
                 (json-parse-buffer)))
         line)
    (while (not (string-empty-p (setq line (read-string ""))))
      (let* ((job (aref (json-parse-string line) 0))
             (doc (aref docs (/ job (length ops))))
             (op (aref ops (% job (length ops))))
             (bytes (string-bytes doc))
             (count (max 2 (/ 300000 bytes)))
             (ms (djot-bench--elapsed doc count op nil))
             (alloc (djot-bench--event-allocations doc op))
             (html (djot-render-html doc)))
        (unless (equal html (djot-events-to-html (djot-parse doc)))
          (error "Rendering paths disagree for job %d" job))
        (princ (json-serialize
                (vector (vconcat (list ms emacs-version bytes) alloc
                                 (list (secure-hash 'sha256 html))))))
        (terpri)))))

(defun djot-bench--gc-sample (doc operation count high)
  "Measure COUNT calls to OPERATION on DOC, including automatic collections.
HIGH selects the local 64 MiB control.  Leave the percentage unchanged."
  (let ((gc-cons-threshold (if high (* 64 1024 1024) gc-cons-threshold)))
    (garbage-collect)
    (let ((collections gcs-done)
          (elapsed gc-elapsed)
          (start (current-time))
          first)
      (funcall operation doc)
      (setq first (- gcs-done collections))
      (dotimes (_ (1- count)) (funcall operation doc))
      (let ((ms (* 1000 (float-time (time-since start))))
            (gc-ms (* 1000 (- gc-elapsed elapsed)))
            (gcs (- gcs-done collections)))
        (when (and high (> gcs 0))
          (error "GC in 64 MiB control for %s, reduce repetitions" operation))
        (list ms first gcs gc-ms)))))

(defun djot-bench--event-rows (name doc count operation policies)
  "Print two rows for NAME, testing OPERATION on DOC COUNT times per policy.
POLICIES gives the order of the default and high threshold samples."
  (let* ((batches (djot-bench--batches doc operation))
         (allocation
          (let ((gc-cons-threshold (* 64 1024 1024)))
            (funcall operation doc)
            ;; Subtract the cost of reading the allocation counters.
            (let ((base (djot-bench--event-allocations doc #'ignore)))
              (mapcar (lambda (n) (- n (pop base)))
                      (djot-bench--event-allocations doc operation))))))
    (dolist (high policies)
      (let ((sample (djot-bench--gc-sample doc operation count high)))
        (princ
         (apply #'format (concat "%s %s %d %d %d %d %d %d %d %d %d "
                                 "%s %d %.4f %d %d %.4f\n")
                name operation (string-bytes doc)
                (append batches allocation
                        (list (if high "64MiB" "default") count) sample)))))))

(defun djot-bench-events (&optional reverse-order)
  "Compare full parsing, Pull and direct HTML from the same input.
Run in fresh batch processes, alternating REVERSE-ORDER for the GC policies.
Times and GC counts cover the whole sample.  Allocations are per call."
  (let ((threshold gc-cons-threshold)
        (percentage gc-cons-percentage)
        (policies (if reverse-order '(t nil) '(nil t))))
    (princ (format "Emacs %s %s threshold=%d percentage=%s\n"
                   emacs-version (symbol-file 'djot-parse)
                   threshold percentage))
    (princ (concat "Input Operation Bytes Events Shared Batches Peak "
                   "IR-ranges "
                   "Conses String-chars Vector-cells Policy Count Total-ms "
                   "First-GCs GCs GC-ms\n"))
    (unwind-protect
        (dolist (spec djot-bench--event-cases)
          (let ((doc (djot-bench--event-input (car spec))))
            (dolist (op '(djot-parse djot-bench--pull-all djot-render-html))
              (djot-bench--event-rows (car spec) doc (cadr spec) op policies))))
      ;; Recompute the next collection limit under the caller's settings.
      (garbage-collect))
    (unless (and (= gc-cons-threshold threshold)
                 (equal gc-cons-percentage percentage))
      (error "GC settings changed"))))

(defun djot-bench--frame-counts (doc op)
  "Count parser instances, block scans, closed containers and refills.
Measure OP on DOC outside timing.  The IR parser has no block reader stack."
  (let* ((parsers 0) (scans 0) (containers 0) (refills 0)
         (parser (lambda (&rest _) (setq parsers (1+ parsers))))
         (scan (lambda (&rest _) (setq scans (1+ scans))))
         (close (lambda (&rest _) (setq containers (1+ containers))))
         (refill (lambda (&rest _) (setq refills (1+ refills)))))
    (unwind-protect
        (progn
          (advice-add 'djot--make-parser :before parser)
          (advice-add 'djot--block-parse :before scan)
          (advice-add 'djot--pass1-close-frame :before close)
          (advice-add 'djot--parser-refill :before refill)
          (funcall op doc)
          (unless (> parsers 0) (error "Parser probe was bypassed"))
          (list parsers scans containers refills))
      (advice-remove 'djot--parser-refill refill)
      (advice-remove 'djot--pass1-close-frame close)
      (advice-remove 'djot--block-parse scan)
      (advice-remove 'djot--make-parser parser))))

(defun djot-bench-frames (&optional reverse-order)
  "Compare initial delivery, full Pull and full parse with frame counts.
Load bench-depth.el first.  REVERSE-ORDER swaps the two GC policies.
The first-event rows report the full document's event count but only
the first batch's peak, IR ranges and allocations."
  (let ((policies (if reverse-order '(t nil) '(nil t))))
    (princ (format "Emacs %s %s\n" emacs-version (symbol-file 'djot-parse)))
    (princ (concat "Input Operation Parsers Scans Containers Refills Bytes "
                   "Events Batches Peak IR-ranges Conses Chars Cells "
                   "Policy Count "
                   "Total-ms First-GCs GCs GC-ms\n"))
    ;; Warm the timer before recording even the first default-GC sample.
    (djot-bench--gc-sample "warm" #'djot-parse 1 t)
    (dolist (spec '((flat 8) (quoted 8) (nested 4) (paragraphs 4) (div 4)
                    ("syntax" 8) (markup 1)))
      (let* ((name (car spec))
             (count (cadr spec))
             (doc (pcase name
                    ('flat (djot-bench--repeat 256 "first\nsecond\n\n"))
                    ('quoted (djot-bench--repeat 256 "> first\n> second\n\n"))
                    ('nested (djot-bench-depth-input 'mixed-blocks 32))
                    (_ (djot-bench--event-input name)))))
        (dolist (op '(djot-parse djot-bench--pull-first djot-bench--pull-all
                      djot-render-html))
          (let* ((counts (djot-bench--frame-counts doc op))
                 (batches (djot-bench--batches doc op))
                 (alloc (let ((gc-cons-threshold (* 64 1024 1024)))
                          (djot-bench--event-allocations doc op))))
            (dolist (high policies)
              (princ
               (apply #'format
                      (concat "%s %s %d %d %d %d %d %d %d %d %d %d %d %d "
                              "%s %d %.5f %d %d %.5f\n")
                      name op
                      (append counts (list (string-bytes doc) (car batches))
                              (cddr batches) alloc
                              (list (if high "64MiB" "default") count)
                              (djot-bench--gc-sample doc op count high)))))))))
    (garbage-collect)))

;;; bench-scaling.el ends here
