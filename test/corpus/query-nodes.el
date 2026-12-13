;;; query-nodes.el --- Scoped node experiment for Q1 -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Batch experiment only.  No runtime module requires this file.
;; A node is a query token and three slot numbers, never a cached row.
;; Missing block means document.  Missing row means public top-level block.
;; An item number selects storage, not another level of the logical tree.

;;; Code:

(require 'djot-incremental)
(require 'ert)

(defvar djot-q1--scope nil)

(defun djot-q1--node (&optional block item row)
  (list (plist-get djot-q1--scope :token) block item row))

(defun djot-q1--enter (index fn)
  "Use INDEX as the backing buffer while FN runs in the source buffer."
  (let ((djot-q1--scope
         (list :token (make-symbol "query") :index index
               :source (current-buffer) :tick (buffer-chars-modified-tick)
               :beg (point-min) :end (point-max) :mode djot-incremental-mode
               :context djot--edit-context)))
    (funcall fn (djot-q1--node))))

(defun djot-q1--call (fn)
  "Call FN once with the root of the accessible text."
  (save-match-data
    (let ((source (current-buffer)) (case-fold-search nil))
      (if (and djot-incremental-mode (not (buffer-narrowed-p)))
          (progn
            (djot--edit-refresh)
            (djot-q1--enter source fn))
        (with-temp-buffer
          (insert-buffer-substring-no-properties source)
          (djot--edit-rebuild)
          (let ((index (current-buffer)))
            (with-current-buffer source (djot-q1--enter index fn))))))))

(defun djot-q1--valid-p (node)
  (and node djot-q1--scope
       (eq (car node) (plist-get djot-q1--scope :token))
       (eq (current-buffer) (plist-get djot-q1--scope :source))
       (eq (buffer-chars-modified-tick) (plist-get djot-q1--scope :tick))
       (= (point-min) (plist-get djot-q1--scope :beg))
       (= (point-max) (plist-get djot-q1--scope :end))
       (eq djot-incremental-mode (plist-get djot-q1--scope :mode))
       (eq djot--edit-context (plist-get djot-q1--scope :context))))

(defun djot-q1--index (node)
  (unless (djot-q1--valid-p node) (error "Expired Djot query node"))
  (plist-get djot-q1--scope :index))

(defun djot-q1--bounds (index slot base)
  (let ((entry (aref index slot))
        (start (+ base (cdr (djot--edit-locate index slot t)))))
    (cons (+ start (aref entry 0)) (+ start (aref entry 1)))))

(defun djot-q1--items (block)
  (let ((key (aref djot--edit-blocks block)))
    (when (> (length key) 4) (aref key 4))))

(defun djot-q1--unit (block item)
  "Borrow (ABSOLUTE-BASE ROOT . ROWS) inside the backing buffer only."
  (let* ((bounds (djot-q1--bounds djot--edit-blocks block 0))
         (items (djot-q1--items block))
         (key (if item (aref items item) (aref djot--edit-blocks block)))
         (range (if item (djot-q1--bounds items item (car bounds)) bounds))
         (base (car range))
         (case-fold-search nil))
    (save-match-data
      (cons (+ base (1- (plist-get djot-q1--scope :beg)))
            (djot--source-data base (cdr range) (aref key 3) key)))))

(defun djot-q1--describe (node &optional markers)
  "Return fresh absolute bounds.  MARKERS may open a block's source index."
  (with-current-buffer (djot-q1--index node)
    (pcase-let ((`(,_ ,block ,item ,row) node))
      (cond
       ((not block)
        (list :type 'document :beg (plist-get djot-q1--scope :beg)
              :end (plist-get djot-q1--scope :end)))
       (row
        (let* ((unit (djot-q1--unit block item))
               (data (aref (cddr unit) row)))
          (if markers (djot--source-describe data (car unit))
            (list :type (aref data 2) :beg (+ (car unit) (aref data 0))
                  :end (+ (car unit) (aref data 1))))))
       (t
        (let* ((offset (1- (plist-get djot-q1--scope :beg)))
               (bounds (djot-q1--bounds djot--edit-blocks block offset))
               (result (list :type (aref (aref djot--edit-blocks block) 3)
                             :beg (car bounds) :end (cdr bounds))))
          (if (and markers (not (djot-q1--items block)))
              (let ((unit (djot-q1--unit block nil)))
                (djot--source-describe (cadr unit) (car unit) result))
            result)))))))

(defun djot-q1--parent (node)
  (with-current-buffer (djot-q1--index node)
    (pcase-let ((`(,_ ,block ,item ,row) node))
      (cond
       (row
        (let* ((rows (cddr (djot-q1--unit block item)))
               (parent (aref (aref rows row) 5)))
          (djot-q1--node block (and parent item) parent)))
       (block (djot-q1--node))))))

(defun djot-q1--item-edge (block item step)
  "Find the first or last direct child in adjacent storage units."
  (let ((items (djot-q1--items block)) found)
    (while (and (not found) (<= 0 item) (< item (length items)))
      (let ((rows (cddr (djot-q1--unit block item))))
        (when (> (length rows) 0)
          (let ((i (if (> step 0) 0 (1- (length rows)))))
            (while (aref (aref rows i) 5) (setq i (aref (aref rows i) 5)))
            (setq found (djot-q1--node block item i)))))
      (setq item (+ item step)))
    found))

(defun djot-q1--first (node)
  (with-current-buffer (djot-q1--index node)
    (pcase-let ((`(,_ ,block ,item ,row) node))
      (cond
       ((not block) (and (> (length djot--edit-blocks) 0) (djot-q1--node 0)))
       ((and (not row) (djot-q1--items block)) (djot-q1--item-edge block 0 1))
       (t
        (let ((rows (cddr (djot-q1--unit block item)))
              (next (if row (1+ row) 0)))
          (and (< next (length rows)) (eq (aref (aref rows next) 5) row)
               (djot-q1--node block item next))))))))

(defun djot-q1--sibling (node &optional previous)
  "Step to a sibling, skipping nested rows and private list roots."
  (with-current-buffer (djot-q1--index node)
    (pcase-let ((`(,_ ,block ,item ,row) node)
                (step (if previous -1 1)))
      (cond
       ((not block) nil)
       ((not row)
        (let ((i (+ block step)))
          (and (<= 0 i) (< i (length djot--edit-blocks)) (djot-q1--node i))))
       (t
        (let* ((rows (cddr (djot-q1--unit block item)))
               (here (aref rows row)) (parent (aref here 5))
               (i (if previous (1- row)
                    (djot--source-next rows (1- (aref here 1))))))
          (when previous
            (while (and (>= i 0) (not (eq i parent))
                        (not (eq (aref (aref rows i) 5) parent)))
              (setq i (aref (aref rows i) 5))))
          (cond
           ((and (<= 0 i) (< i (length rows))
                 (eq (aref (aref rows i) 5) parent))
            (djot-q1--node block item i))
           ((and item (not parent))
            (djot-q1--item-edge block (+ item step) step)))))))))

;;;; Checks against public paths and a separate flat traversal

(defun djot-q1--walk (root)
  "Return descriptions in preorder and check the inverse of every step."
  (let ((node (djot-q1--first root)) (parent root) stack result)
    (when (or (djot-q1--parent root) (djot-q1--sibling root)
              (djot-q1--sibling root t) (and node (djot-q1--sibling node t)))
      (error "Unexpected document or first-block neighbor"))
    (while node
      (unless (equal parent (djot-q1--parent node))
        (error "Wrong parent at %S" node))
      (push (djot-q1--describe node t) result)
      (let ((first (djot-q1--first node)) (next (djot-q1--sibling node)))
        (when (and next (not (equal (djot-q1--sibling next t) node)))
          (error "Wrong previous sibling for %S" next))
        (when (and first (djot-q1--sibling first t))
          (error "First child has a previous sibling at %S" node))
        (cond
         (first
          (when next (push (cons next parent) stack))
          (setq parent node node first))
         (next (setq node next))
         (t (setq node (caar stack) parent (cdar stack) stack (cdr stack))))))
    (nreverse result)))

(defun djot-q1--reference (text)
  "Read public block descriptions and flat descendants in a fresh buffer."
  (with-temp-buffer
    (insert text)
    (djot-incremental-mode 1)
    (djot--edit-refresh)
    (let (result)
      (mapc
       (lambda (entry)
         ;; Fresh indexes have no deferred shifts.
         (goto-char (aref entry 0))
         (push (car (djot-source-path-at-point)) result)
         (djot--map-source-blocks
          (aref entry 0) (aref entry 1)
          (lambda (base data)
            (mapc (lambda (row) (push (djot--source-describe row base) result))
                  (cdr data)))))
       djot--edit-blocks)
      (nreverse result))))

(ert-deftest djot-q1-identity ()
  (with-temp-buffer
    (insert "[hello *world*](url)")
    (djot-incremental-mode 1)
    (let (saved)
      (djot-q1--call
       (lambda (root)
         (let* ((p (djot-q1--first root)) (link (djot-q1--first p)))
           (should-not (equal p link))
           (should (equal p (djot-q1--parent link)))
           (should (equal (djot-q1--describe p)
                          '(:type paragraph :beg 1 :end 21)))
           (should (equal (djot-q1--describe link)
                          '(:type link :beg 1 :end 21)))
           (setq saved link)
           (let ((copy (djot-q1--describe link t)))
             (setcar (plist-get copy :open) 99))
           (should (= 1 (car (plist-get (djot-q1--describe link t) :open))))
           (should (= 1 (plist-get (djot-q1--describe saved) :beg))))))
      (should-not (djot-q1--valid-p saved))
      (djot-q1--call
       (lambda (root)
         (should-not (equal saved (djot-q1--first (djot-q1--first root))))
         (should-error (djot-q1--describe saved)))))))

(ert-deftest djot-q1-lifetime ()
  (with-temp-buffer
    (insert "one\n\ntwo")
    (djot-incremental-mode 1)
    (djot-q1--call
     (lambda (root)
       (let ((first (djot-q1--first root)))
         (put-text-property 1 2 'face 'bold)
         (should (djot-q1--valid-p first))
         (with-temp-buffer (should-error (djot-q1--first first)))
         (djot-q1--call (lambda (_) (should-error (djot-q1--parent first))))
         (should (djot-q1--valid-p first))
         (save-restriction
           (narrow-to-region 2 4)
           (should-error (djot-q1--describe first)))
         (insert "!")
         (delete-char -1)
         (should-error (djot-q1--sibling first)))))
    (djot-q1--call
     (lambda (root)
       (djot-incremental-mode -1)
       (should-error (djot-q1--first root))
       (djot-incremental-mode 1)
       (should-error (djot-q1--first root))))))

(ert-deftest djot-q1-next-code ()
  "Stop at the next top-level fence without opening any nested indexes."
  (with-temp-buffer
    (insert "intro text\n\n> ~~~\n> hidden\n> ~~~\n\n"
            "{.lisp}\n~~~\nvisible\n~~~\n\nlast")
    (djot-incremental-mode 1)
    (djot-buffer-events)
    (goto-char 4)
    (insert "++")
    (let ((pos (point)))
      (should
       (= (djot-q1--call
           (lambda (root)
             (let ((node (djot-q1--first root)) found)
               (while (and node (not found))
                 (let ((info (djot-q1--describe node)))
                   (if (and (eq (plist-get info :type) 'code-block)
                            (> (plist-get info :beg) pos))
                       (setq found (plist-get info :beg))
                     (setq node (djot-q1--sibling node)))))
               found)))
          (save-excursion (search-forward "{.lisp}") (match-beginning 0))))
      (should-not djot--edit-paths)
      (should (= (point) pos)))))

(ert-deftest djot-q1-restricted ()
  (dolist (cached '(nil t))
    (with-temp-buffer
      (insert "~~~\n# 标题\n~~~\n")
      (when cached (djot-incremental-mode 1))
      (let ((old (djot-buffer-events)))
        (save-restriction
          (narrow-to-region 5 9)
          (djot-q1--call
           (lambda (root)
             (should (equal (djot-q1--describe root)
                            '(:type document :beg 5 :end 9)))
             (should (equal (djot-q1--walk root)
                            '((:type heading :beg 5 :end 9 :open (5 . 6))))))))
        (should-not djot--edit-paths)
        (when cached (should (eq old (djot-buffer-events))))
        (should (eq (plist-get (car (djot-q1--call #'djot-q1--walk)) :type)
                    'code-block))
        (unless cached (should-not djot--edit-owner))))))

(ert-deftest djot-q1-items ()
  (with-temp-buffer
    (insert "intro text\n\n: one\n\n  first *word*\n\n: two\n\n  next _word_\n"
            "\n: three\n\n  last\n\n# After")
    (djot-incremental-mode 1)
    (djot-buffer-events)
    (goto-char 3)
    (insert "中文")
    (search-forward "first ")
    (insert "extra ")
    (djot-q1--call
     (lambda (root)
       (let* ((outer (djot-q1--sibling (djot-q1--first root)))
              (heading (djot-q1--sibling outer)))
         (should (eq (plist-get (djot-q1--describe heading) :type) 'heading))
         (should-not djot--edit-paths)
         (let ((one (djot-q1--first outer)))
           (should (= 1 (hash-table-count djot--edit-paths)))
           (let ((two (djot-q1--sibling one)))
             (should (= 2 (hash-table-count djot--edit-paths)))
             (should (equal outer (djot-q1--parent two)))
             (should (equal one (djot-q1--sibling two t)))))
         (should (equal (djot-q1--walk root)
                        (djot-q1--reference (buffer-string)))))))))

(defvar djot-audit--examples)

(ert-deftest djot-q1-public-paths ()
  "Check every character and separator in the Q0 examples."
  (dolist (sample (cons '(empty "") djot-audit--examples))
    (with-temp-buffer
      (insert (cadr sample))
      (djot-incremental-mode 1)
      (let ((walk (djot-q1--call #'djot-q1--walk)))
        (dotimes (i (1+ (buffer-size)))
          (goto-char (1+ i))
          (let (path)
            (dolist (row walk)
              (when (and (<= (plist-get row :beg) (point))
                         (< (point) (plist-get row :end)))
                (push row path)))
            (should (equal (nreverse path) (djot-source-path-at-point)))))))))

(defun djot-q1-check ()
  "Verify traversal on a JSON array of strings supplied on the command line."
  (let* ((gc-cons-threshold (* 64 1024 1024))
         (coding-system-for-read 'utf-8-unix)
         (docs (with-temp-buffer
                 (insert-file-contents (pop command-line-args-left))
                 (json-parse-buffer)))
         (n 0) (nodes 0))
    (mapc
     (lambda (doc)
       (setq n (1+ n))
       (with-temp-buffer
         (insert doc)
         (djot-incremental-mode 1)
         (let ((walk (djot-q1--call #'djot-q1--walk)))
           (unless (equal walk (djot-q1--reference doc))
             (error "Traversal mismatch in case %d" n))
           (setq nodes (+ nodes (length walk))))))
     docs)
    (message "%s: %d documents, %d nodes" emacs-version n nodes)))

;;; query-nodes.el ends here
