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
  '((nil "{" "{.a}{" "{x=v}{#a .b " "{.a\n .b}{"
         "{k=\"x\"" "{k=\"x\n y\"" "{%c%" "{%c\n d%" "{.a\r" "{#中文")
    (t "{%" "{.a}{%before" "{#a}{.b %中" "{%\n more"
       "{%a% %b" "{k=\"%\" %")
    (quoted "{k=\"" "{.a}{k=\"text" "{x=v}{.b k=\"中\\"
            "{k=\"中\\\\" "{k=\"a\\\"b" "{k=\"x\n y"))
  "State and histories reaching it before the shared suffix.")

(defconst djot-fv--attr-boundary 48
  "Absolute offset of the first shared continuation in history tests.")

(defun djot-fv--attr-outcome (head tail width eol nested)
  "Read HEAD and TAIL under WIDTH with EOL and optional NESTED frames.
Return just the final offsets.  Prior values need not be identical."
  (let* ((prefix (if nested ">  " ""))
         (sep (concat eol prefix))
         (intro (concat prefix (string-replace "\n" sep head) eol))
         (pad (- djot-fv--attr-boundary (length intro)))
         (pos (+ pad (length prefix)))
         (doc (concat (make-string pad ?\s) intro tail))
         (nl (string-search "\n" doc))
         (stack (vector (djot--make-cframe :kind 'doc)
                        (djot--make-cframe :kind 'blockquote)
                        (djot--make-cframe :kind 'list)
                        (djot--make-cframe :kind 'list-item :min-indent 1)
                        (djot--make-cframe :kind 'div :extra width)))
         (depth (if nested 4 1)))
    (when width
      (aset stack depth (aref stack 4))
      (cl-incf depth))
    (let ((bs (djot--make-bstate :src doc :next-pos (1+ nl)
                                 :cstack stack :cdepth depth)))
      (cdr (djot--try-block-attrs-src
            bs pos (djot--line-end doc 0 nl) depth)))))

(ert-deftest djot-fv-attribute-modes ()
  "Match the two distinguishing EOF suffixes used by Lean mode_separation."
  (dolist (group djot-fv--attr-heads)
    (dolist (head (cdr group))
      (let ((mode (car group)))
        (should (eq (not (djot-fv--attr-outcome head " }" nil "\n" nil))
                    (eq mode 'quoted)))
        (should (eq (not (djot-fv--attr-outcome head " x%}" nil "\n" nil))
                    (not (eq mode t))))))))

(defun djot-fv--attr-histories (limit)
  "Compare decisions and suffix traces on words of up to LIMIT lines."
  (let ((calls 0) (cutoffs 0) (successes (make-hash-table))
        (next (symbol-function 'djot--next-attr-line))
        trace)
    (cl-labels
        ((trial (head tail width eol nested mode)
           (cl-incf calls)
           (setq trace nil)
           (let* ((end (djot-fv--attr-outcome head tail width eol nested))
                  (steps (nreverse trace)))
             ;; A one-line candidate at EOF has no continuation cursor.
             (if (equal tail "")
                 (when end (djot-fv-fail "Unclosed head at EOF: %S" head))
               (unless (and (eq (caar steps) djot-fv--attr-boundary)
                            (eq (cadar steps) mode))
                 (djot-fv-fail
                  "Wrong entry state %S for %S: %S" mode head steps))
               (cons end steps))))
         (check (tail eol nested)
           (dolist (group djot-fv--attr-heads)
             (let ((mode (car group)) previous)
               ;; From permissive to strict.  Failure must persist.
               (dolist (width '(nil 5 4 3))
                 (let* ((reference (trial (cadr group) tail width eol
                                          nested mode))
                        (end (car reference)))
                   (dolist (head (cddr group))
                     (let ((actual (trial head tail width eol nested mode)))
                       (unless (equal reference actual)
                         (djot-fv-fail
                          "History %S %S %S %S %S: %S vs %S"
                          head tail width eol nested reference actual))))
                   (when end
                     (puthash mode t successes)
                     (when (and width (not (equal previous end)))
                       (djot-fv-fail
                        "Looser limit disagrees: %S %S %S %S %S"
                        mode tail width previous end)))
                   (when (and previous (not end)) (cl-incf cutoffs))
                   (setq previous end))))))
         (visit (tail left)
           (check tail "\n" nil)
           (when (> left 0)
             (dolist (line '(" .b" " }" " x" " \"" " \"}" " %}" " :::"
                             " ::::" " ::: a" " }{% " " .a}{" " 文\\"
                             " \\\"" " } x" " \t:::"))
               (visit (concat line "\n" tail) (1- left))))))
      (cl-letf (((symbol-function 'djot--next-attr-line)
                 (lambda (source state)
                   (let* ((pos (and source (djot--attr-src-next-pos source)))
                          (col (funcall next source state)))
                     (when (and pos (>= pos djot-fv--attr-boundary))
                       (push (list pos state col) trace))
                     col))))
        (visit "" limit)
        ;; Include literal CR before CRLF and a physical quote + item.
        (dolist (eol '("\n" "\r\n"))
          (dolist (nested '(nil t))
            (dolist (line '(" \t:::" " :::\r" " \r" " \\\"" " .a}{" " %}"))
              (dolist (last '(" }" " \"}" " } x"))
                (let ((p (if nested ">  " "")))
                  (check (concat p line eol p last eol) eol nested))))))))
    (should (= (hash-table-count successes) 3))
    (should (> cutoffs 0))
    (list calls cutoffs)))

(ert-deftest djot-fv-attribute-histories ()
  "Compare prior text at fixed suffixes, including early fence cutoffs."
  (should (= 27544 (car (djot-fv--attr-histories 2)))))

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
               ;; The outer closer must not be published as a read line.
               (concat
                (apply #'concat
                       (cl-loop for i downfrom n to 1
                                collect (concat " " (make-string (+ 2 i) ?:)
                                                " a\n " head " {%}{%\n")))
                " \t" (make-string (+ n 2) ?:) "\n\n"
                ;; Success must preserve every earlier failure.
                "{.a\n .b}\np\n"))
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

(defun djot-fv--attr-snapshot (table)
  "Copy TABLE keys, retaining each value's identity and prior contents."
  (let ((copy (make-hash-table :test #'equal)))
    (when table
      (maphash (lambda (key value)
                 (puthash (copy-tree key) (cons value (copy-tree value)) copy))
               table))
    copy))

(defun djot-fv--attr-lookup (before key now admitted path stats)
  "Check the decision for KEY in NOW against BEFORE.
ADMITTED means the reader advanced.  Count hits with a pending PATH
and distinguish both reasons for declining an existing entry in STATS."
  (let* ((old (cdr (gethash key before)))
         (reason (cond ((not old) 'absent)
                       ((not (equal (cdr now) (cdr old))) 'other-prefix)
                       ((and (car old)
                             (or (not (car now)) (> (car now) (car old))))
                        'wider))))
    (unless (if admitted reason (not reason))
      (throw 'djot-fv-attr (list 'lookup key old now admitted)))
    (cond
     (reason (cl-incf (gethash reason stats 0)))
     (t
      (cl-incf (gethash (cdr key) stats 0))
      (unless (equal (car now) (car old))
        (cl-incf (gethash 'narrower stats 0)))
      (when path (cl-incf (gethash 'backfill stats 0)))))))

(defun djot-fv--attr-audit (try bs pos end depth stats)
  "Check a single TRY from POS to END in BS at DEPTH and update STATS."
  (let* ((next (symbol-function 'djot--next-attr-line))
         (old (djot--bstate-attr-misses bs))
         (expected (djot-fv--attr-snapshot old))
         (doc (djot--bstate-src bs))
         (caller (djot-fv--attr-cold bs))
         ;; Case D can leave unmatched but still live frames above DEPTH.
         (stack (djot--bstate-cstack bs))
         (frames (cl-loop for i below (djot--bstate-cdepth bs)
                          collect (copy-sequence (aref stack i))))
         path context frozen result)
    (cl-letf
        (((symbol-function 'djot--next-attr-line)
          (lambda (source state)
            (let* ((from (and source (djot--attr-src-next-pos source)))
                   (col (funcall next source state)))
              (when source
                (let ((to (djot--attr-src-next-pos source)))
                  (unless (if col (and (<= from col) (< col to)
                                       (<= to (length doc)))
                            (= from to))
                    (throw 'djot-fv-attr (list 'cursor from col to))))
                ;; Replay only refusals.  If even an uncached cursor
                ;; stops here, there was no eligible key to consult.
                (when-let* ((offset
                             (or col
                                 (let ((probe (copy-sequence source)))
                                   (setf (djot--attr-src-bs probe)
                                         (djot-fv--attr-cold bs))
                                   (funcall next probe state))))
                            (key (cons offset state)))
                  (unless (and (eq (aref doc offset) ?\s)
                               (memq state '(nil t quoted)))
                    (throw 'djot-fv-attr (list 'key key)))
                  ;; Freeze the value before the reader can publish it.
                  (let ((now (djot--attr-src-context source)))
                    (unless context
                      (setq context now frozen (copy-tree now))
                      (unless (equal frozen (djot--attr-context stack depth))
                        (throw 'djot-fv-attr (list 'context pos frozen))))
                    (unless (and (eq now context) (equal now frozen))
                      (throw 'djot-fv-attr (list 'changed pos now frozen))))
                  (when old
                    (djot-fv--attr-lookup expected key frozen col path stats))
                  ;; Reconstruct the path from advances, never from
                  ;; the reader's own pending list.
                  (when col (push key path))))
              col))))
      (setq result (funcall try bs pos end depth)))
    ;; The driver may observe the answer but not a speculative change
    ;; to its own cursor or any active container slot.
    (unless (and (equal caller (djot-fv--attr-cold bs))
                 (cl-loop for frame in frames for i from 0
                          always (equal frame (aref (djot--bstate-cstack bs)
                                                    i))))
      (throw 'djot-fv-attr (list 'caller pos)))
    (unless (equal context frozen)
      (throw 'djot-fv-attr (list 'changed pos context frozen)))
    (let ((after (djot--bstate-attr-misses bs)))
      ;; The first failure that crossed a line creates only an empty
      ;; table.  Success and one-line failure leave tracking disabled.
      (unless (cond (old (eq after old))
                    ((and path (not result)) (hash-table-p after))
                    (t (null after)))
        (throw 'djot-fv-attr (list 'activation pos)))
      (when (and old path)
        (if result
            (progn
              (cl-incf (gethash 'success stats 0))
              (when (> (hash-table-count expected) 0)
                (cl-incf (gethash 'nonempty-success stats 0))))
          (dolist (key path)
            (when (gethash key expected)
              (cl-incf (gethash 'overwrites stats 0)))
            (puthash key (cons context frozen) expected)
            (cl-incf (gethash 'writes stats 0)))))
      ;; Size plus pointwise equality excludes all extra or deleted
      ;; keys, even valid space offsets, and protects every hit.
      (when after
        (unless (= (hash-table-count expected) (hash-table-count after))
          (throw 'djot-fv-attr (list 'size pos (hash-table-count expected)
                                     (hash-table-count after))))
        (maphash
         (lambda (key entry)
           (let ((got (gethash key after)))
             (unless (and (eq got (car entry)) (equal got (cdr entry)))
               (throw 'djot-fv-attr (list 'publish pos key entry got)))))
         expected)))
    result))

(defun djot-fv--attr-run (doc stats)
  "Return results for DOC.  Non-nil STATS enables caching and its probes."
  (let ((try (symbol-function 'djot--try-block-attrs-src))
        (bound (* 3 (cl-count ?\s doc)))
        attempts)
    (cl-letf
        (((symbol-function 'djot--try-block-attrs-src)
          (lambda (bs pos end depth)
            (let ((result
                   (if stats
                       (djot-fv--attr-audit try bs pos end depth stats)
                     ;; A fresh copy per attempt discards even a table
                     ;; created on failure.  Source and frames are shared.
                     (funcall try (djot-fv--attr-cold bs) pos end depth))))
              (when-let* ((table (djot--bstate-attr-misses bs))
                          ((> (hash-table-count table) bound)))
                (throw 'djot-fv-attr (list 'bound pos bound)))
              (push (list pos end depth result) attempts)
              result))))
      (let ((output (djot-fv--attr-output doc)))
        (cons (cons 'attempts (nreverse attempts)) output)))))

(ert-deftest djot-fv-attribute-reuse-guards ()
  "Exercise wider and different-prefix misses on a shared table."
  ;; The same first continuation can be reached with a bare quote or
  ;; a list item followed by a quote.  The last line forces a failure
  ;; even if a wider limit bypasses the intermediate fence.
  (let* ((doc "{k=\"l\n  >  middle\n  >  \t:::\n  >  r\"} x\n")
         (end (string-search "\n" doc))
         (root (djot--make-cframe :kind 'doc))
         (quote-frame (djot--make-cframe :kind 'blockquote))
         (item (djot--make-cframe :kind 'list-item :min-indent 1))
         (bs (djot--make-bstate :src doc :next-pos (1+ end)
                                :attr-misses (make-hash-table :test #'equal)))
         (try (symbol-function 'djot--try-block-attrs-src))
         (stats (make-hash-table)))
    (should-not
     (catch 'djot-fv-attr
       (dolist (width '(3 4 3 nil item))
         (let* ((frames (if (eq width 'item)
                            (vector root (djot--make-cframe :kind 'list)
                                    item quote-frame)
                          (vector root quote-frame)))
                (stack (if (integerp width)
                           (vconcat frames
                                    (list (djot--make-cframe
                                           :kind 'div :extra width)))
                         frames))
                (depth (length stack)))
           (setf (djot--bstate-cstack bs) stack
                 (djot--bstate-cdepth bs) depth)
           (should-not (djot-fv--attr-audit try bs 0 end depth stats))))))
    (dolist (kind '(wider other-prefix overwrites narrower))
      (ert-info ((format "Missing direct case %S" kind))
        (should (> (gethash kind stats 0) 0))))))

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
    (let ((required '(nil t quoted narrower backfill success
                          nonempty-success writes)))
      (dolist (kind required)
        (ert-info ((format "No %S in %d documents" kind count))
          (should (> (gethash kind stats 0) 0))))
      ;; Real documents may never request a wider or different prefix.
      (mapcar (lambda (kind) (cons kind (gethash kind stats 0)))
              (append required '(wider other-prefix overwrites))))))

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
