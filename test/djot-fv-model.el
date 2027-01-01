;;; djot-fv-model.el --- Replay reference models -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; The Lean proofs describe hand-written copies of a few functions.
;; Replay vectors printed by those definitions, so that a change to
;; either side is noticed without Lean.  The vectors record how the
;; index is laid out, not only its meaning.  A correct refactoring may
;; therefore fail here: the proof then describes code that is gone.
;; Regenerate with `python -B test/test_fv_vectors.py --write'.
;;
;; Attribute merging, heading IDs and footnote order have no proof in the
;; tree.  Compare them with short models that omit the index, the suffix
;; counters and the incremental collection of notes.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-incremental)
(require 'djot-fv)

(defconst djot-fv--model-file
  (expand-file-name "fixtures/lean-vectors.json"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Vectors printed by test/lean/Vectors.lean.")

(defun djot-fv--model-same (what input want got)
  "Require WANT and GOT to agree when WHAT is applied to INPUT."
  (unless (equal want got)
    (djot-fv-fail
     "Lean model and code differ in %s: input=%S model=%S code=%S.  \
Review the proof before regenerating the vectors"
     what input want got)))

(defun djot-fv--model-stack (names)
  "Build a container stack from frame NAMES, innermost first."
  (let (stack)
    (dolist (name (split-string names))
      (let ((n (string-to-number (substring name 1))))
        (push (pcase (aref name 0)
                (?d (djot--make-cframe :kind 'div :extra n))
                (?l (djot--make-cframe :kind 'list))
                (?i (djot--make-cframe :kind 'list-item :min-indent n))
                (?q (djot--make-cframe :kind 'blockquote))
                (?f (djot--make-cframe :kind 'footnote-def :min-indent n)))
              stack)))
    (vconcat (list (djot--make-cframe :kind 'doc)) stack)))

(defun djot-fv--model-state (index)
  "Flatten the stored bounds and shifts of INDEX."
  (mapcan (lambda (e)
            (list (djot--node-beg e) (djot--node-end e) (djot--node-shift e)))
          index))

(defun djot-fv--model-update (index op args)
  "Apply OP with ARGS to INDEX and return the index after it."
  (pcase-let* ((`(,slot ,count ,new ,beg ,delta) args)
               (fresh (lambda (n)
                        (cl-loop for b from beg by 3 repeat n collect
                                 (djot--make-block b (+ b 2) 0 'paragraph)))))
    (pcase op
      ("start" (vconcat (cl-loop for b from 1 by 10 repeat args collect
                                 (djot--make-block b (+ b 6) 0 'paragraph))))
      ("shift" (djot--edit-shift index slot delta) index)
      ("overwrite" (let ((entries (funcall fresh count)))
                     (djot--edit-localize index slot entries)
                     (djot--edit-overwrite index slot entries delta)
                     index))
      ("resize" (djot--edit-resize index slot count (funcall fresh new)
                                   delta)))))

(ert-deftest djot-fv-model-lean-vectors ()
  "Compare the code with values computed by the proved Lean definitions."
  (let ((data (with-temp-buffer
                (insert-file-contents djot-fv--model-file)
                (json-parse-buffer :object-type 'alist :array-type 'list)))
        index)
    (pcase-dolist (`(,names (,limit . ,steps) ,found) (alist-get 'stacks data))
      (let* ((stack (djot-fv--model-stack names)) (depth (length stack)))
        (djot-fv--model-same
         'djot--attr-context names
         (cons (and (> limit 0) limit)
               (mapcar (lambda (n) (if (zerop n) 'blockquote n)) steps))
         (djot--attr-context stack depth))
        (djot-fv--model-same
         'djot--cstack-matching-div names found
         (mapcar (lambda (w) (djot--cstack-matching-div stack depth w))
                 '(3 4 5 6)))))
    (pcase-dolist (`(,op ,args ,state ,offsets ,queries)
                   (alist-get 'index data))
      (let ((before (and index (djot-fv--model-state index))))
        (setq index (djot-fv--model-update index op args))
        (unless (equal op "start")
          (djot-fv--model-same (concat "djot--edit-" op) (list args before)
                               state (djot-fv--model-state index))
          (let ((got (make-vector (length index) nil)))
            (djot--edit-expand-offsets index got 0 (length index) 0)
            (djot-fv--model-same 'djot--edit-expand-offsets state
                                 offsets (append got nil)))
          (dolist (query queries)
            (let* ((key (car query))
                   (hit (or (djot--edit-locate index key) '(-1 . 0)))
                   (slot (or (djot--edit-locate index key t) '(-1 . 0))))
              (djot-fv--model-same
               "djot--edit-locate or djot--edit-containing" state query
               (list key (car hit) (cdr hit) (car slot) (cdr slot)
                     (or (djot--edit-containing index key (+ key 2))
                         -1))))))))
    (should (= 400 (length (alist-get 'stacks data))))
    (should (= 108 (length (alist-get 'index data))))))

(defun djot-fv--model-merge (a b)
  "Fold the entries of B into a copy of A, one key at a time."
  (let ((result (copy-tree a)))
    (pcase-dolist (`(,key . ,value) b result)
      (let ((old (assoc key result)))
        (cond ((null old) (setq result (append result (list (cons key value)))))
              ((equal key "class")
               (setcdr old (string-join
                            (remove "" (list (cdr old) value)) " ")))
              (t (setcdr old value)))))))

(ert-deftest djot-fv-model-attrs-merge ()
  "Compare attribute merging with a naive fold on both sides of 8 keys."
  (let ((cases 0))
    (dolist (n '(0 1 2 4 7 8 9))
      (dolist (m '(0 1 2 4 7 8 9))
        ;; Overlap from none to all, with B in the opposite key order.
        (dolist (from (delete-dups (list 0 (/ n 2) (max 0 (1- n)) n)))
          ;; Position 12 is past both ends, so neither side has a class.
          (dolist (class (delete-dups (list 0 from (/ (+ from n) 2) n 12)))
            (dolist (values '(("x" . "y") ("" . "y") ("x" . "") ("" . "")))
              (let* ((entries
                      (lambda (beg count class-value side)
                        (cl-loop for i from beg repeat count collect
                                 (if (= i class) (cons "class" class-value)
                                   (cons (format "k%d" i) side)))))
                     (a (funcall entries 0 n (car values) "a"))
                     (b (nreverse
                         (funcall entries from m (cdr values) "b")))
                     (inputs (copy-tree (cons a b)))
                     (want (djot-fv--model-merge a b))
                     (got (djot--attrs-merge a b)))
                (cl-incf cases)
                (unless (equal got want)
                  (djot-fv-fail "Merge a=%S b=%S expected=%S got=%S"
                                a b want got))
                (unless (equal inputs (cons a b))
                  (djot-fv-fail "Merge changed its input %S" inputs))))))))
    (should (= cases 2324))))

(defun djot-fv--model-id (slug used)
  "Return SLUG or its smallest free suffix from 1, avoiding USED."
  (if (not (or (equal slug "") (member slug used))) slug
    (let ((stem (if (equal slug "") "s" slug)) (n 1))
      (while (member (format "%s-%d" stem n) used) (cl-incf n))
      (format "%s-%d" stem n))))

(defun djot-fv--model-check-ids (limit reserved)
  "Allocate IDs for up to LIMIT headings under each subset of RESERVED.
Return the number of allocation sequences."
  (let ((cases 0))
    (dotimes (mask (ash 1 (length reserved)))
      (let ((taken (cl-loop for id in reserved for i from 0
                            unless (zerop (logand mask (ash 1 i)))
                            collect id)))
        (cl-labels
            ((walk (texts n)
               (let ((table (make-hash-table :test #'equal)) (used taken))
                 (dolist (id taken) (puthash id 1 table))
                 (dolist (text texts)
                   (let ((want (djot-fv--model-id (djot--slug-base text) used))
                         (got (djot--slugify text table)))
                     (unless (equal got want)
                       (djot-fv-fail
                        "Slug reserved=%S texts=%S expected=%S got=%S"
                        taken texts want got))
                     (push got used))))
               (cl-incf cases)
               (when (> n 0)
                 (dolist (text '("a" "a-1" "a-1-1" "a-2" "s" "s-1" "!"))
                   (walk (cons text texts) (1- n))))))
          (walk nil limit))))
    cases))

(ert-deftest djot-fv-model-heading-ids ()
  "Compare ID allocation with a search that keeps no suffix counters."
  (should (= (djot-fv--model-check-ids 3 '("a" "a-1" "s-1" "")) 6400)))

(defun djot-fv--model-check-retitle (count titles)
  "Retitle one of COUNT headings drawn from TITLES in a live buffer.
Compare with a cold parse.  Return counts of edits and kept caches."
  (let ((edits 0) (kept 0))
    (cl-labels
        ((walk (old n)
           (if (> n 0) (dolist (title titles) (walk (cons title old) (1- n)))
             (dotimes (i count)
               (dolist (new (remove (nth i old) titles))
                 (with-temp-buffer
                   (dolist (title old) (insert "# " title "\n\n"))
                   (djot-incremental-mode 1)
                   (djot-buffer-events)
                   (let ((cache djot--edit-cache))
                     (goto-char (point-min))
                     (forward-line (* 2 i))
                     (delete-region (+ 2 (point)) (line-end-position))
                     (goto-char (+ 2 (point)))
                     (insert new)
                     (unless (equal (djot-buffer-events)
                                    (djot-parse (buffer-string)))
                       (djot-fv-fail "Retitle %S at %d to %S" old i new))
                     (cl-incf edits)
                     (when (eq cache djot--edit-cache) (cl-incf kept)))))))))
      (walk nil count))
    (list edits kept)))

(ert-deftest djot-fv-model-retitle ()
  "Compare a changed heading ID with a cold allocation."
  (pcase-let ((`(,edits ,kept)
               (djot-fv--model-check-retitle 3 '("a" "a-1" "b" "!"))))
    (should (= edits 576))
    ;; A rebuild allocates afresh, so some edits must avoid it.
    (should (> kept 0))))

(defun djot-fv--model-notes (body notes)
  "Return the notes reachable from BODY, in the order they are found.
NOTES maps each label to the labels its definition refers to.  Return
a list of entries (LABEL NUMBER . REFERENCES)."
  (let ((queue (delete-dups (copy-sequence body))) (result nil) (n 0))
    (while queue
      (let* ((label (pop queue)) (refs (cdr (assoc label notes))))
        (push (cons label (cons (cl-incf n) refs)) result)
        (dolist (ref refs)
          (unless (or (assoc ref result) (member ref queue))
            (setq queue (append queue (list ref)))))))
    (nreverse result)))

(defun djot-fv--model-endnotes (events)
  "Return the endnotes in EVENTS, as in `djot-fv--model-notes'."
  (let ((notes nil))
    (dolist (event events)
      (pcase event
        (`(start footnote-item ,_ ,plist)
         (push (list (plist-get plist :num) (plist-get plist :label)) notes))
        (`(footnote-ref ,label ,_)
         (when notes (push label (car notes))))))
    ;; Each entry was collected backward, as (REF... NUMBER LABEL).
    (nreverse (mapcar #'nreverse notes))))

(defun djot-fv--model-check-notes (labels)
  "Check every document whose body and notes hold up to two references.
Each of LABELS names one note.  Return the number of documents."
  (let* ((singles (mapcar #'list labels))
         (bodies (append '(nil) singles
                         (cl-loop for a in labels nconc
                                  (cl-loop for b in labels
                                           collect (list a b)))))
         (cases 0))
    (cl-labels
        ((text (refs) (concat "t" (mapconcat (lambda (ref)
                                               (format "[^%s]" ref))
                                             refs "")))
         (walk (rest notes)
           (if rest
               (dolist (refs bodies)
                 (walk (cdr rest) (cons (cons (car rest) refs) notes)))
             (dolist (body bodies)
               (let* ((source
                       (concat (text body) "\n\n"
                               (mapconcat (lambda (note)
                                            (format "[^%s]: %s\n\n" (car note)
                                                    (text (cdr note))))
                                          notes "")))
                      (want (djot-fv--model-notes body notes))
                      (got (djot-fv--model-endnotes (djot-parse source))))
                 (cl-incf cases)
                 (unless (equal got want)
                   (djot-fv-fail "Notes in %S expected=%S got=%S"
                                 source want got)))))))
      (walk labels nil))
    cases))

(ert-deftest djot-fv-model-footnotes ()
  "Number exactly the reachable notes, once each, in breadth-first order."
  (should (equal (djot-fv--model-notes
                  '("a") '(("a" "c" "b") ("b") ("c" "a") ("d" "a")))
                 '(("a" 1 "c" "b") ("c" 2 "a") ("b" 3))))
  (should (= (djot-fv--model-check-notes '("a" "b")) 343)))

(defun djot-fv-model-check-full ()
  "Extend the enumerations of IDs, retitled headings and footnotes."
  (princ (format "FV ids=%d retitles=%S notes=%d\n"
                 (djot-fv--model-check-ids
                  4 '("a" "a-1" "a-2" "s" "s-1" "s-2" ""))
                 (djot-fv--model-check-retitle
                  4 '("a" "a-1" "a-2" "s-1" "!"))
                 (djot-fv--model-check-notes '("a" "b" "c")))))

(provide 'djot-fv-model)
;;; djot-fv-model.el ends here
