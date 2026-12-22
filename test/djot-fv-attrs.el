;;; djot-fv-attrs.el --- Check attribute caching -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV1.1 and FV1.4--6.  Compare whole attempts as well as their effects
;; on the document.  Count a hit only when the same cursor would have
;; advanced without the table.  Neither probe relies on advising an
;; inlined accessor or on intercepting byte-code instructions for gethash.

;;; Code:

(require 'cl-lib)
(require 'djot)
(require 'djot-html)
(require 'djot-fv)

(defconst djot-fv--attr-heads
  '(("{" "{.a}{" "{x=v}{#a .b ")
    ("{%" "{.a}{%before" "{#a}{.b %中")
    ("{k=\"" "{.a}{k=\"text" "{x=v}{.b k=\"中\\"))
  "Different histories reaching each of the three continuation states.")

(defun djot-fv--attr-outcome (head tail width)
  "Return end offsets or nil for HEAD and TAIL under visible WIDTH."
  ;; Align every continuation at the same absolute offset.  Attribute
  ;; values can differ even when the decisions and cursor agree.
  (let* ((end 24)
         (start (- end (length head)))
         (doc (concat (make-string start ?\s) head "\n" tail))
         (stack (vector (djot--make-cframe :kind 'doc)
                        (djot--make-cframe :kind 'div :extra width)))
         (depth (if width 2 1))
         (bs (djot--make-bstate :src doc :next-pos (1+ end)
                                :cstack stack :cdepth depth)))
    (cdr (djot--try-block-attrs-src bs start end depth))))

(defun djot-fv--attr-histories (limit)
  "Check histories and monotonicity on words of up to LIMIT lines."
  (let ((calls 0) (cutoffs 0) (successes (make-hash-table)))
    (cl-labels
        ((visit (tail left)
           (dolist (heads djot-fv--attr-heads)
             (let (previous)
               ;; From permissive to strict.  Failure must persist.
               (dolist (width '(nil 5 4 3))
                 (let ((ends
                        (mapcar (lambda (head)
                                  (cl-incf calls)
                                  (djot-fv--attr-outcome head tail width))
                                heads)))
                   (unless (cl-every (lambda (v) (equal v (car ends)))
                                     (cdr ends))
                     (error "History %S tail=%S width=%S: %S"
                            heads tail width ends))
                   (when (car ends)
                     (puthash (car heads) t successes)
                     (when (and width (not (equal previous (car ends))))
                       (error "Looser limit disagrees: %S %S %S %S %S"
                              heads tail width previous ends)))
                   (when (and previous (not (car ends))) (cl-incf cutoffs))
                   (setq previous (car ends))))))
           (when (> left 0)
             (dolist (line '(" .b" " }" " x" " \"" " \"}" " %}" " :::"
                             " ::::" " ::: a" " }{% " " .a}{" " 文\\"))
               (visit (concat line "\n" tail) (1- left))))))
      (visit "" limit))
    (should (= (hash-table-count successes) 3))
    (should (> cutoffs 0))
    (list calls cutoffs)))

(ert-deftest djot-fv-attribute-histories ()
  "Compare prior text at fixed suffixes, including early fence cutoffs."
  (should (= 5652 (car (djot-fv--attr-histories 2)))))

(defconst djot-fv-attr-seed 832701
  "Seed for the short and extended block attribute checks.")

(defun djot-fv-attr-generate (next index)
  "Build a document at INDEX using the local random stream NEXT."
  (cl-flet ((pick (v) (aref v (funcall next (length v)))))
    (let* ((eol (pick ["\n" "\r\n"]))
           (warm "# P\n {%\n x\n\n")
           (head (pick ["# H\n" "> body\n" "## 中\n" "- x\n"]))
           (n (+ 2 (funcall next 6)))
           (body
            (pcase (mod index 8)
              ;; An earlier comment can reach the later candidate's
              ;; second group in each of the three continuation states.
              ((or 0 1 2)
               (concat head " {%\n {%}{"
                       (aref ["" "%" "k=\""] (mod index 8))
                       "\n .a\n" (pick [" x\n" " %}\n" " \"}\n" " .b}\n"])))
              (3
               (apply #'concat
                      (cl-loop for i downfrom n to 1
                               collect (concat " " (make-string (+ 2 i) ?:)
                                               " a\n " head " {%}{%\n"))))
              (4
               (concat "# H\n {k=\"\n"
                       (apply #'concat (make-list n " {%}{%\n"))
                       " \"}{%\n x\n"))
              (5
               (let ((start (pick ["- - " "> " "[^n]: " "> - " ": "])))
                 (concat "::: outer\n" start "{k=\"中"
                         (pick ["" "\\"]) "\n"
                         (pick ["   " ">  " "\t " "    " ">   "])
                         (pick [":::" "::::" " ::: a" " 文"]) "\n"
                         (pick [">  " "    " "\t "]) " 文\"}{.ok}\nbody\n")))
              (_
               (concat head
                       (mapconcat
                        (lambda (_)
                          (concat (pick [" " "  " "\t " ">  " " >  " ""])
                                  (pick ["{" "{.x}{" "{%" "{%}{%" "{k=\""
                                         " %}" "}" "x\"}" "x\\" "中" ""
                                         "::: a" "::::" "# H" "- > x"
                                         "[^n]: " "{.x %"])))
                        (number-sequence 1 (* n 3)) "\n")))))
           (doc (concat (if (and (>= (% index 8) 5) (zerop (funcall next 2)))
                            "" warm)
                        body (pick ["" "\n" "\n\np" "\n\n[x][r] [^n]\n\n"
                                    "\n\n[r]: /u\n\n[^n]: note\n"]))))
      (if (equal eol "\n") doc (string-replace "\n" eol doc)))))

(defun djot-fv--attr-entries (table)
  "Return the entries of TABLE sorted by key for comparison."
  (let (entries)
    (maphash (lambda (k v) (push (cons k v) entries)) table)
    (sort entries (lambda (a b) (string< (car a) (car b))))))

(defun djot-fv--attr-output (doc)
  "Read DOC once, capturing the block IR, definitions and observer output."
  (let* ((case-fold-search nil)
         log events event
         (obs (djot--make-observer
               (lambda (&rest args) (push (cons 'block args) log))
               (lambda (&rest args) (push (cons 'inline args) log))
               (lambda (table key src pos)
                 (push (list 'def (if (hash-table-p table)
                                      (djot-fv--attr-entries table) table)
                             key (if (hash-table-p src)
                                     (djot-fv--attr-entries src) src)
                             pos) log))
               (lambda (text map beg end cell)
                 (push (list 'ref text map beg end cell) log))))
         (parsed (djot--block-parse doc obs))
         (ctx (cdr parsed))
         ;; Copy the tables before Pull adds formatted heading aliases.
         (defs (mapcar #'djot-fv--attr-entries
                       (list (djot--ctx-links ctx)
                             (djot--ctx-footnotes ctx)
                             (djot--ctx-used-ids ctx))))
         (parser (djot--make-parser doc parsed)))
    (while (setq event (djot-parser-next parser)) (push event events))
    (setq events (nreverse events))
    (list (cons 'ir (car parsed)) (cons 'definitions defs)
          (cons 'events events) (cons 'observer (nreverse log))
          (cons 'html (djot-events-to-html events)))))

(defun djot-fv--attr-cold (bs)
  "Copy pass state BS without any shared failure table."
  (let ((copy (copy-sequence bs)))
    (setf (djot--bstate-attr-misses copy) nil)
    copy))

(defun djot-fv--attr-hit (next source state stats)
  "Replay a refused step of NEXT from SOURCE in STATE and record STATS."
  (let* ((bs (djot--attr-src-bs source))
         (table (djot--bstate-attr-misses bs)))
    (when table
      (let ((probe (copy-sequence source)))
        (setf (djot--attr-src-bs probe) (djot-fv--attr-cold bs))
        (when-let* ((col (funcall next probe state)))
          (let* ((old (gethash (cons col state) table))
                 (now (djot--attr-src-context source))
                 (m (car now)))
            (unless (and old (equal (cdr old) (cdr now))
                         (or (null (car old)) (and m (<= m (car old)))))
              (throw 'djot-fv-attr (list 'bad-hit col state old now)))
            (cl-incf (gethash state stats 0))
            (when (not (equal m (car old)))
              (cl-incf (gethash 'narrower stats 0)))
            (when (djot--attr-src-path source)
              (cl-incf (gethash 'backfill stats 0)))))))))

(defun djot-fv--attr-run (doc stats)
  "Return results for DOC.  Non-nil STATS enables caching and its probes."
  (let ((try (symbol-function 'djot--try-block-attrs-src))
        (next (symbol-function 'djot--next-attr-line))
        (bound (* 3 (cl-count ?\s doc)))
        attempts path context final-table)
    (cl-letf
        (((symbol-function 'djot--next-attr-line)
          (lambda (source state)
            (let ((col (funcall next source state)))
              (when (and stats source)
                (if (not col)
                    (djot-fv--attr-hit next source state stats)
                  (when (djot--bstate-attr-misses (djot--attr-src-bs source))
                    (unless (and (eq (aref doc col) ?\s)
                                 (memq state '(nil t quoted)))
                      (throw 'djot-fv-attr (list 'key col state)))
                    (push (cons col state) path)
                    (setq context (djot--attr-src-context source)))))
              col)))
         ((symbol-function 'djot--try-block-attrs-src)
          (lambda (bs pos end depth)
            (setq path nil context nil)
            ;; A fresh shallow copy per attempt discards even a table
            ;; created on failure.  Container and source data stay shared.
            (let* ((state (if stats bs (djot-fv--attr-cold bs)))
                   (result (funcall try state pos end depth))
                   (table (djot--bstate-attr-misses state)))
              (push (list pos end depth result) attempts)
              (when (and stats table)
                (setq final-table table)
                (when (> (hash-table-count table) bound)
                  (throw 'djot-fv-attr (list 'size pos bound)))
                ;; Reconstruct the path from actual advances, independent
                ;; of the path the cache collected for publication.
                (when (and result path)
                  (cl-incf (gethash 'success stats 0)))
                (dolist (key path)
                  (let ((stored (gethash key table)))
                    (when (if result (eq stored context)
                            (not (eq stored context)))
                      (throw 'djot-fv-attr (list 'publish pos key result)))
                    (unless result (cl-incf (gethash 'writes stats 0))))))
              result))))
      (let ((output (djot-fv--attr-output doc)))
        (when final-table
          (maphash
           (lambda (key _)
             (unless (and (consp key) (natnump (car key))
                          (< (car key) (length doc))
                          (eq (aref doc (car key)) ?\s)
                          (memq (cdr key) '(nil t quoted)))
               (throw 'djot-fv-attr (list 'table-domain key))))
           final-table))
        (cons (cons 'attempts (nreverse attempts)) output)))))

(defun djot-fv-attr-check (doc &optional stats)
  "Check DOC with and without caching.  Accumulate coverage in STATS."
  (catch 'djot-fv-attr
    (let ((cached (djot-fv--attr-run doc (or stats (make-hash-table))))
          (cold (djot-fv--attr-run doc nil)))
      (dolist (part cached)
        (let ((expected (assq (car part) cold)))
          (unless (equal expected part)
            (throw 'djot-fv-attr (list (car part) expected part))))))))

(defun djot-fv--attr-batch (count)
  "Compare COUNT documents and require effective coverage of each branch."
  (let ((stats (make-hash-table)))
    (djot-fv-check 'block-attribute-cache djot-fv-attr-seed count
                   #'djot-fv-attr-generate
                   (lambda (doc) (djot-fv-attr-check doc stats)))
    (mapcar (lambda (kind)
              (let ((n (gethash kind stats 0)))
                (ert-info ((format "No %S in %d documents" kind count))
                  (should (> n 0)))
                (cons kind n)))
            '(nil t quoted narrower backfill success writes))))

(ert-deftest djot-fv-attribute-cache ()
  "Compare cold and cached attempts, including all three kinds of hit."
  (djot-fv--attr-batch 128))

(defun djot-fv-attr-check-full ()
  "Extend the deterministic FV1 cache check to 4,096 documents."
  (princ (format "FV1 history (calls cutoffs)=%S\n"
                 (djot-fv--attr-histories 3)))
  (princ (format "FV1 documents=4096 seed=%d counts=%S\n"
                 djot-fv-attr-seed (djot-fv--attr-batch 4096))))

(provide 'djot-fv-attrs)
;;; djot-fv-attrs.el ends here
