;;; djot-mode.el --- Major mode for Djot text -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Load this library to edit .dj and .djot files.  Block commands use
;; the same top-level source ranges as the incremental parser.

;;; Code:

(require 'djot-incremental)
(require 'font-lock)
(require 'imenu)

(defun djot--current-block ()
  "Return the top-level block at point or signal a user error.
At the end of an unterminated line, use its last character."
  (save-excursion
    (when (and (eobp) (not (bolp)))
      (backward-char))
    (or (djot-block-at-point)
        (user-error "No Djot block at point"))))

(defun djot-mark-block ()
  "Select the top-level Djot block at point, including its attributes.
Place point at the beginning and mark after the final newline, if any."
  (interactive)
  (let ((block (djot--current-block)))
    (goto-char (plist-get block :beg))
    (push-mark (plist-get block :end) nil t)))

(defun djot-narrow-to-block ()
  "Restrict editing to the top-level Djot block at point.
Use \\[widen] to restore access to the whole buffer."
  (interactive)
  (let ((block (djot--current-block)))
    (narrow-to-region (plist-get block :beg) (plist-get block :end))))

(defvar-keymap djot-mode-map
  :doc "Keymap for `djot-mode'."
  "C-c C-SPC" #'djot-mark-block
  "C-c C-@"   #'djot-mark-block
  "C-c C-n"   #'djot-narrow-to-block
  "C-c C-o"   #'djot-follow-link
  "C-c C-c"   #'djot-toggle-checkbox
  "M-RET"     #'djot-insert-item
  "C-c <"     #'djot-promote-heading
  "C-c >"     #'djot-demote-heading
  "C-c C-p"   #'djot-render-buffer)

;;;; Section navigation

(defun djot--imenu-label (title suffix)
  "Leave space for SUFFIX when Imenu limits the length of TITLE."
  (let ((room (and imenu-max-item-length
                   (max 0 (- imenu-max-item-length (length suffix))))))
    (concat (if (and room (> (length title) room))
                (substring title 0 room)
              title)
            suffix)))

(defun djot--imenu-siblings (items)
  "Distinguish sibling ITEMS even after Imenu truncates long titles."
  (let ((seen (make-hash-table :test #'equal)))
    (puthash "*Rescan*" 1 seen)
    (dolist (item items)
      (let* ((key (djot--imenu-label (car item) ""))
             (label key) (n (gethash key seen 1)))
        (while (gethash label seen)
          (setq n (1+ n)
                label (djot--imenu-label key (format " (%d)" n))))
        (puthash label 1 seen)
        (puthash key n seen)
        (setcar item label))))
  items)

(defun djot--imenu-tree (headings)
  "Group fresh HEADINGS under the closest preceding lower level.
Work backwards so children are complete when their parent is visited."
  (let (stack)
    (dolist (heading (nreverse headings))
      (pcase-let ((`(,level ,pos ,title) heading)
                  (children nil))
        (while (and stack (> (caar stack) level))
          (push (cdr (pop stack)) children))
        (when (string-empty-p title) (setq title "(untitled)"))
        (let ((target (if children
                          (djot--imenu-siblings
                           (cons (cons ".." pos) (nreverse children)))
                        pos)))
          (push (cons level (cons title target)) stack))))
    (djot--imenu-siblings (mapcar #'cdr stack))))

(defun djot--imenu-index ()
  "Build an Imenu index of the document's top-level section headings."
  (djot--imenu-tree (djot--headings)))

(defun djot--imenu-after-change (_beg _end _old-length)
  "Drop integer jump positions on edits, leaving the next scan to Imenu."
  (when (and imenu--index-alist
             (eq imenu-create-index-function #'djot--imenu-index))
    (setq imenu--index-alist nil)))

;;;; Parser-driven Font Lock

(defgroup djot nil
  "Editing Djot documents."
  :group 'text)

(defface djot-heading
  '((t :inherit (bold font-lock-function-name-face)))
  "Heading text."
  :group 'djot)

(defface djot-markup
  '((t :inherit font-lock-comment-delimiter-face))
  "Visible formatting delimiters and block markers."
  :group 'djot)

(defface djot-code
  '((t :inherit (font-lock-string-face fixed-pitch)))
  "Inline code and fenced code bodies."
  :group 'djot)

(defface djot-link
  '((t :inherit link))
  "Link labels, image descriptions and footnote references."
  :group 'djot)

(defface djot-link-target
  '((t :inherit font-lock-constant-face))
  "Link destinations and reference suffixes."
  :group 'djot)

(defface djot-deletion
  '((t :inherit error :strike-through t))
  "Text marked for deletion."
  :group 'djot)

(defun djot--font-lock-face (type)
  "Return the face for the contents of a source element of TYPE."
  (pcase type
    ('heading 'djot-heading)
    ('strong 'bold)
    ('emphasis 'italic)
    ('mark 'highlight)
    ('insert 'success)
    ('delete 'djot-deletion)
    ((or 'code 'raw-inline 'code-block 'raw-block) 'djot-code)
    ((or 'link 'image 'footnote-ref) 'djot-link)
    ('link-definition 'djot-link-target)
    ((or 'inline-math 'display-math 'symbol 'superscript 'subscript)
     'font-lock-constant-face)
    ('comment 'font-lock-comment-face)
    ((or 'attributes 'thematic-break) 'djot-markup)))

(defun djot--font-lock-paint (beg end face start limit)
  "Add FACE to BEG..END clipped to the current START..LIMIT request."
  (when (and face (< (max beg start) (min end limit)))
    (add-face-text-property (max beg start) (min end limit) face)))

(defun djot--font-lock-row (row base start limit)
  "Apply the relative ROW at BASE within START..LIMIT.
The closing suffix includes the destination of a link or image."
  (let* ((beg (+ base (djot--srow-beg row)))
         (end (+ base (djot--srow-end row)))
         (type (djot--srow-type row))
         (open (djot--srow-open-end row))
         (close (djot--srow-close-beg row))
         (from (if open (+ base open) beg))
         (to (if close (+ base close) end)))
    (when (and (< beg limit) (> end start))
      (when open
        (djot--font-lock-paint beg from 'djot-markup start limit))
      (djot--font-lock-paint from to (djot--font-lock-face type) start limit)
      (when close
        (djot--font-lock-paint
         to end (if (memq type '(link image)) 'djot-link-target 'djot-markup)
         start limit)))))

(defun djot--font-lock-block (base data start limit)
  "Paint DATA at BASE in source order so inner styles take precedence."
  (when (car data)
    (djot--font-lock-row (car data) base start limit))
  (let* ((rows (cdr data))
         (i (if (<= start base) 0
              (djot--source-next rows (- start base 1))))
         (slot (and (> i 0) (1- i)))
         parents)
    ;; Start in the middle of a block without scanning all earlier siblings.
    ;; Restore open ancestors first, including a link containing a child
    ;; that already ended on a previous line.
    (while slot
      (let ((row (aref rows slot)))
        (when (> (+ base (djot--srow-end row)) start) (push row parents))
        (setq slot (djot--srow-parent row))))
    (dolist (row parents)
      (djot--font-lock-row row base start limit))
    (while (and (< i (length rows))
                (< (+ base (djot--srow-beg (aref rows i))) limit))
      (djot--font-lock-row (aref rows i) base start limit)
      (setq i (1+ i)))))

(defun djot--font-lock-match (limit)
  "Fontify all Djot markup from point to LIMIT in one matcher pass."
  (let ((start (point)))
    (save-match-data
      (if (and djot-incremental-mode (not (buffer-narrowed-p)))
          (djot--map-source-blocks
           start limit (lambda (base data)
                         (djot--font-lock-block base data start limit)))
        ;; Use a disposable index when the user disabled caching.
        (let ((source (current-buffer)) (offset (1- (point-min))))
          (with-temp-buffer
            (insert-buffer-substring-no-properties source)
            (let ((case-fold-search nil)) (djot--edit-rebuild))
            (djot--map-source-blocks
             (- start offset) (- limit offset)
             (lambda (base data)
               (with-current-buffer source
                 (djot--font-lock-block
                  (+ base offset) data start limit)))))))))
  ;; Faces have already been applied.  Let Font Lock run other keywords.
  nil)

(defconst djot--font-lock-keywords '(djot--font-lock-match))
(defvar-local djot--font-lock-tick nil)
(defvar font-lock-beg)
(defvar font-lock-end)

(defun djot--font-lock-extend ()
  "Extend a Font Lock request to cover pending source changes.
On the first request there are no old faces to repair.  Read nested
positions only for the requested portion of the buffer."
  (let* ((tick (buffer-chars-modified-tick))
         (damage (djot--edit-take-damage))
         (changed (and djot--font-lock-tick
                       (not (eq tick djot--font-lock-tick)))))
    (setq djot--font-lock-tick tick)
    (when (and changed damage
               (or (< (car damage) font-lock-beg)
                   (> (cdr damage) font-lock-end)))
      (setq font-lock-beg (min font-lock-beg (car damage))
            font-lock-end (max font-lock-end (cdr damage)))
      t)))

(defun djot--font-lock-after-change (beg end _old-length)
  "Tell JIT Lock what to mark stale without parsing in a change hook.
The next fontification checks the actual extent after refreshing."
  (when (and (bound-and-true-p jit-lock-mode) djot--font-lock-tick)
    (save-restriction
      (widen)
      (or (djot--edit-provisional-damage beg end)
          (cons (point-min) (point-max))))))

;;;; Outline minor mode

(defvar outline-search-function)
(defvar outline-level)
(defvar-local djot--outline-index nil
  "Character modification tick and sorted heading prefix ranges.")

(defun djot--outline-prefixes ()
  "Return (LINE-START . MARKER-END) pairs for document headings.
Outline repeatedly searches one heading at a time.  Build its vector
once per text revision and retain neither titles nor buffer markers."
  (let ((tick (buffer-chars-modified-tick)))
    (unless (eq tick (car djot--outline-index))
      (save-excursion
        (save-restriction
          ;; A restriction may start inside a fence or a container.
          (widen)
          (let ((entries (vconcat (djot--headings))))
            (dotimes (i (length entries))
              (let ((heading (aref entries i)))
                (goto-char (cadr heading))
                (aset entries i (cons (line-beginning-position)
                                      (+ (point) (car heading))))))
            (setq djot--outline-index (cons tick entries))))))
    (cdr djot--outline-index)))

(defun djot--outline-search (&optional bound move backward looking-at)
  "Find a section heading as specified by `outline-search-function'.
Include indentation in the match so motion always lands at line start."
  (let* ((backward (and backward (not looking-at)))
         (index (djot--outline-prefixes))
         (pos (point)) (lo 0) (hi (length index))
         (limit (or bound (if backward (point-min) (point-max)))))
    ;; Forward matches must start at or after POS.  Backward matches
    ;; must end at or before POS, including the entire hash prefix.
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2)) (entry (aref index mid)))
        (if (if backward (<= (cdr entry) pos) (< (car entry) pos))
            (setq lo (1+ mid))
          (setq hi mid))))
    (let* ((i (if backward (1- lo) lo))
           (hit (and (<= 0 i) (< i (length index)) (aref index i))))
      (cond
       ((and hit (<= (point-min) (car hit)) (<= (cdr hit) (point-max))
             (cond (looking-at (= pos (car hit)))
                   (backward (>= (car hit) limit))
                   (t (<= (cdr hit) limit))))
        (set-match-data (list (car hit) (cdr hit) (current-buffer)))
        (unless looking-at (goto-char (if backward (car hit) (cdr hit))))
        t)
       (t (when (and move (not looking-at)) (goto-char limit))
          nil)))))

(defun djot--outline-level ()
  "Count hashes on the heading line, ignoring indentation."
  (save-excursion
    (forward-line 0)
    (skip-chars-forward " \t")
    (skip-chars-forward "#")))

;;;; Following links

(declare-function xref-push-marker-stack "xref" (&optional marker))
(declare-function outline-show-entry "outline" ())

(defun djot--visit-link (buffer pos)
  "Visit POS in BUFFER, saving the origin in the standard xref history."
  (require 'xref)
  (xref-push-marker-stack)
  (unless (eq buffer (current-buffer)) (switch-to-buffer buffer))
  (when pos
    (unless (<= (point-min) pos (point-max)) (widen))
    (goto-char pos)
    (when (and (bound-and-true-p outline-minor-mode)
               (eq (get-char-property pos 'invisible) 'outline))
      (save-restriction
        (widen)
        (outline-show-entry)))))

(defun djot--follow-file (target)
  "Visit an existing local file, optionally at a Djot heading."
  (let* ((hash (string-search "#" target))
         (path (djot--decode-link (substring target 0 hash)))
         (file (expand-file-name path))
         (fragment (and hash (djot--decode-link (substring target (1+ hash))))))
    (unless (and (not (file-remote-p file)) (file-regular-p file)
                 (file-readable-p file))
      (user-error "No readable local file: %s" path))
    (let* ((buffer (find-file-noselect file))
           (pos (when fragment
                  (with-current-buffer buffer
                    (and (derived-mode-p 'djot-mode)
                         (djot--link-at-point fragment))))))
      (when (and fragment (not pos))
        (user-error "No Djot heading with ID %s" fragment))
      (djot--visit-link buffer pos))))

(defun djot-follow-link ()
  "Follow the innermost Djot link, image or footnote at point.
Jump to a reference definition or heading, visit a local file, or
open a web or mail link with `browse-url'.  Use \\[xref-go-back] to
return after a jump.  Widen if the destination is outside narrowing."
  (interactive)
  (let ((target (djot--link-at-point))
        (case-fold-search t))
    (cond
     ((not target) (user-error "No resolved Djot link at point"))
     ((integerp target) (djot--visit-link (current-buffer) target))
     ((string-match-p "\\`\\(?:https?://\\|mailto:\\)" target)
      (browse-url target))
     ((and (string-match-p "\\`[a-z][a-z0-9+.-]*:" target)
           (not (file-name-absolute-p target)))
      (user-error "Unsupported link scheme"))
     (t (djot--follow-file target)))))

;;;; Heading level changes

(defun djot--heading-separator (left right delta)
  "Return an insertion if LEFT and RIGHT would become one heading.
DELTA is the change to LEFT's level relative to RIGHT's level."
  (when (and left right (= (+ (car left) delta) (car right)))
    (goto-char (cadr right))
    (let ((bol (line-beginning-position)))
      ;; Attributes or a blank line already separate the two titles.
      (when (= (nth 3 left) bol)
        (let ((newline (if (eq (char-before (1- bol)) ?\r) "\r\n" "\n")))
          (cons (- bol (length newline)) newline))))))

(defun djot--heading-prefix-edits (heading delta edits)
  "Prepend the marker edits for HEADING to EDITS, last line first."
  (pcase-let ((`(,depth ,beg ,_ ,end) heading))
    (goto-char beg)
    ;; A continuation may omit the prefix or start with literal #tag.
    (mapc (lambda (line)
            (when (djot--heading-match line)
              (let ((start (+ (point) (djot--first-nonblank-pos line))))
                (push (cons (+ start depth -1) (and (> delta 0) "#")) edits)))
            (forward-line 1))
          (djot--edit-read-lines beg end)))
  edits)

(defun djot--heading-edits (delta subtree)
  "Plan a one-level change at point in descending position order.
An edit is (POSITION . STRING) for insertion or (POSITION) to remove
one hash.  Inspect the full document but respect the editing restriction."
  (let ((lower (point-min)) (upper (point-max)) edits)
    (save-restriction
      (widen)
      (let ((pos (if (and (eobp) (not (bolp))) (1- (point)) (point)))
            (rest (djot--headings t)) previous last)
        (while (and rest (<= (nth 3 (car rest)) pos))
          (setq previous (pop rest)))
        (when rest (goto-char (cadar rest)))
        (unless (and rest (<= (line-beginning-position) pos))
          (user-error "Point is not on a Djot section heading"))
        (let ((level (caar rest)))
          (when (< (+ level delta) 1)
            (user-error "Cannot promote a level-one heading"))
          (when-let* ((gap (djot--heading-separator previous (car rest)
                                                   (- delta))))
            (push gap edits))
          (while (and rest (or (not last) (and subtree (> (caar rest) level))))
            (setq last (pop rest))
            (let ((end (nth 3 last)))
              (when (eq (char-before end) ?\n) (setq end (1- end)))
              (unless (<= lower (cadr last) end upper)
                (user-error "Heading extends outside the restriction")))
            (setq edits (djot--heading-prefix-edits last delta edits)))
          (when-let* ((gap (djot--heading-separator last (car rest) delta)))
            (push gap edits)))))
    (dolist (edit edits)
      (unless (<= lower (car edit) upper)
        (user-error "Separating the headings would edit outside narrowing")))
    edits))

(declare-function outline-flag-region "outline" (from to flag))

(defun djot--change-heading-level (delta subtree)
  "Shift the current heading by DELTA, including descendants with SUBTREE."
  (barf-if-buffer-read-only)
  (save-match-data
    (save-excursion
      (let ((folds (and (bound-and-true-p outline-minor-mode)
                        (overlays-at (line-end-position))))
            (edits (djot--heading-edits delta subtree)))
        (atomic-change-group
          (dolist (edit edits)
            (goto-char (car edit))
            (if (cdr edit) (insert (cdr edit)) (delete-char 1))))
        ;; The old fold can now hide peers.  Leave other folds alone.
        (dolist (fold folds)
          (when (and (overlay-buffer fold)
                     (eq (overlay-get fold 'invisible) 'outline))
            (outline-flag-region (overlay-start fold) (overlay-end fold)
                                 nil)))))))

(defun djot-promote-heading (&optional subtree)
  "Remove one hash from the current Djot section heading.
With a prefix argument, also promote all headings in its SUBTREE.
Insert a blank line if two adjacent headings would otherwise merge."
  (interactive "*P")
  (djot--change-heading-level -1 subtree))

(defun djot-demote-heading (&optional subtree)
  "Add one hash to the current Djot section heading.
With a prefix argument, also demote all headings in its SUBTREE.
Insert a blank line if two adjacent headings would otherwise merge."
  (interactive "*P")
  (djot--change-heading-level 1 subtree))

;;;; On-demand reference checks

(defun djot--lint-add-ids (event ids)
  "Collect Djot anchors from published EVENT, including footnote links."
  (let* ((attrs
          (pcase (car event)
            ('start
             (let ((meta (nth 2 event)))
               (when (eq (cadr event) 'footnote-item)
                 (let ((number (plist-get meta :num)))
                   (puthash (format "fn%d" number) t ids)
                   (puthash (format "fnref%d" number) t ids)))
               (if (keywordp (car-safe meta)) (plist-get meta :attrs) meta)))
            ('thematic-break (cadr event))
            ('footnote-ref (nth 2 event))))
         (id (cdr (assoc "id" attrs))))
    (when id (puthash id t ids))))

(defun djot--lint-problem (event notes ids)
  "Return a diagnostic for EVENT, or nil for a resolved reference."
  (if (eq (car event) 'footnote-ref)
      (unless (gethash (cadr event) notes) "Undefined footnote")
    (let* ((image (eq (cadr event) 'image))
           (meta (nth 2 event))
           (target (plist-get meta (if image :src :href)))
           (url (and (not image)
                     (or (cdr (assoc "href" (plist-get meta :attrs)))
                         target))))
      ;; An empty destination is a valid string.  Only nil means that
      ;; the reader failed to resolve a reference definition.
      (cond
       ((not target) (if image "Undefined image reference"
                       "Undefined link reference"))
       ((and url (> (length url) 1) (eq (aref url 0) ?#)
             (not (gethash (djot--decode-link (substring url 1)) ids)))
        (format "Unknown document anchor %s"
                (string-truncate-left (substring-no-properties url) 60)))))))

(defun djot--lint-collect ()
  "Read the widened buffer once and return (BEG END MESSAGE) in source order."
  (let* ((case-fold-search nil)
         refs
         (obs (djot--make-observer
               nil nil nil
               (lambda (text smap beg end cell)
                 (when-let* ((a (and (< beg end)
                                     (djot--slice-map-pos smap beg)))
                             (b (djot--slice-map-end smap text end)))
                   (push (list (1+ a) (1+ b) cell) refs)))))
         (parser (djot--edit-parser (point-min) (point-max) obs))
         (notes (djot--ctx-footnotes (djot--parser-ctx parser)))
         (ids (make-hash-table :test #'equal))
         (images 0) problems event)
    (while (setq event (djot-parser-next parser))
      ;; Markup within an image description contributes only alt text.
      (when (zerop images) (djot--lint-add-ids event ids))
      (when (eq (cadr event) 'image)
        (setq images (+ images (if (eq (car event) 'start) 1 -1)))))
    ;; Check the source of unused notes too, without publishing their IDs.
    (djot--navigation-unused-notes parser)
    (dolist (ref refs)
      (pcase-let ((`(,beg ,end ,cell) ref))
        (when-let* ((problem (djot--lint-problem (car cell) notes ids)))
          (push (list beg end problem) problems))))
    (sort problems (lambda (a b) (< (car a) (car b))))))

(defvar-local djot--lint-report nil)
(defvar-local djot--lint-source nil)
(defvar-local djot--lint-tick nil)

(defun djot--lint-visit (button)
  "Visit the source location of BUTTON if the report is still current."
  (unless (buffer-live-p djot--lint-source)
    (user-error "The Djot source buffer has been killed"))
  (unless (eq djot--lint-tick (buffer-chars-modified-tick djot--lint-source))
    (user-error "Source changed. Press g to check again"))
  (djot--visit-link djot--lint-source (button-get button 'djot-beg)))

(defvar-keymap djot--lint-map
  :parent special-mode-map
  "g" #'djot-lint
  "TAB" #'forward-button
  "<backtab>" #'backward-button)

(defun djot--lint-display (problems)
  "List PROBLEMS in a read-only buffer belonging to the current buffer."
  (unless (and (buffer-live-p djot--lint-report)
               (not (buffer-local-value 'buffer-file-name djot--lint-report))
               (eq (buffer-local-value 'djot--lint-source djot--lint-report)
                   (current-buffer)))
    (setq djot--lint-report (generate-new-buffer "*Djot Lint*"))
    (with-current-buffer djot--lint-report
      (special-mode)
      (buffer-disable-undo)
      (use-local-map djot--lint-map)))
  (let ((source (current-buffer)) (line 1) (previous (point-min)))
    (with-current-buffer djot--lint-report
      (setq djot--lint-source source
            djot--lint-tick (buffer-chars-modified-tick source))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Djot references in %s (%d unresolved)\n"
                        (buffer-name source) (length problems))
                "RET visit   M-, return   g refresh   q quit\n\n")
        (if (not problems)
            (insert "No unresolved references.\n")
          (dolist (problem problems)
            (pcase-let ((`(,beg ,end ,description) problem))
              (insert-text-button
               (with-current-buffer source
                 (goto-char beg)
                 (setq line (+ line (count-lines previous (pos-bol)))
                       previous (pos-bol))
                 (replace-regexp-in-string
                  "[\r\n\t]+" " "
                  (format "%d:%d  %s  %s" line (1+ (- beg previous)) description
                          (string-truncate-left
                           (buffer-substring-no-properties
                            (max beg (- end 81)) end) 80))))
               'djot-beg beg 'djot-end end 'action #'djot--lint-visit
               'follow-link t)
              (insert "\n"))))
        (goto-char (point-min))
        (forward-line 3)
        (set-buffer-modified-p nil))))
  djot--lint-report)

(defun djot-lint ()
  "Check the entire current Djot buffer for unresolved references.
Check links, images, footnotes and local anchors without accessing
external resources.  In the report, press RET to visit a reference,
\\[xref-go-back] to return, g to refresh and q to quit."
  (interactive)
  (let ((source (or djot--lint-source (current-buffer))))
    (unless (buffer-live-p source)
      (user-error "The Djot source buffer has been killed"))
    (pop-to-buffer
     (with-current-buffer source
       (save-excursion
         (save-match-data
           (save-restriction
             (widen)
             (djot--lint-display (djot--lint-collect)))))))))

;;;; Paragraph filling and comments

(defvar comment-padding)
(defvar comment-use-syntax)
(defvar enable-kinsoku)
(defvar word-wrap-by-category)

(defconst djot--paragraph-separate-re
  (concat
   "[ \t]*\\(?:"
   "$"
   "\\|`\\{3,\\}\\|~\\{3,\\}\\|:\\{3,\\}"
   "\\|\\(?:[-*_][ \t]*\\)\\{3,\\}$"
   "\\|{.*}$"
   "\\||.*|[ \t]*$"
   "\\)")
  "Regexp matching lines that separate Djot paragraphs.")

(defconst djot--paragraph-start-re
  (concat
   djot--paragraph-separate-re
   "\\|[ \t]*\\(?:"
   "#+\\(?:[ \t]\\|$\\)"
   "\\|\\^[ \t]"
   "\\|\\[[^]\n]+\\]:"
   "\\|>\\(?:[ \t]\\|$\\)"
   "\\|\\(?:[-+*:]\\|\\(?:[0-9]+\\|[a-zA-Z]+\\)[.)]\\|"
   "([0-9]+\\|[a-zA-Z]+)\\)[ \t]"
   "\\)")
  "Regexp matching lines that start a new Djot paragraph or block.")

(defun djot--fill-cont-prefix (prefix has-quote)
  "Convert first-line PREFIX into a continuation prefix of equal display width.
When HAS-QUOTE is non-nil, keep `>' blockquote markers intact."
  (let (parts)
    (dotimes (i (length prefix))
      (let ((ch (aref prefix i)))
        (push (if (or (eq ch ?\s) (eq ch ?\t) (and has-quote (eq ch ?>)))
                  (char-to-string ch)
                (make-string (max 1 (char-width ch)) ?\s))
              parts)))
    (apply #'concat (nreverse parts))))

(defun djot--fill-strip-prefix (line quote-depth)
  "Strip up to QUOTE-DEPTH blockquote prefixes and leading space from LINE."
  (let ((pos 0)
        (len (length line))
        (rem quote-depth))
    (while (and (> rem 0) (< pos len))
      (let ((p pos))
        (while (and (< p len) (djot--hspace-p (aref line p)))
          (setq p (1+ p)))
        (if (and (< p len) (eq (aref line p) ?>))
            (progn
              (setq p (1+ p))
              (when (and (< p len) (djot--hspace-p (aref line p)))
                (setq p (1+ p)))
              (setq pos p rem (1- rem)))
          (setq rem 0))))
    (while (and (< pos len) (djot--hspace-p (aref line pos)))
      (setq pos (1+ pos)))
    (if (zerop pos) line (substring line pos))))

(defun djot--fill-hardbreak-p (line)
  "Return non-nil if LINE ends with a Djot hard line break."
  (let ((i (1- (length line)))
        (slashes 0))
    (while (and (>= i 0) (memq (aref line i) '(?\s ?\t ?\r)))
      (setq i (1- i)))
    (while (and (>= i 0) (eq (aref line i) ?\\))
      (setq slashes (1+ slashes) i (1- i)))
    (= (logand slashes 1) 1)))

(defun djot--fill-split-hardbreaks (lines)
  "Split logical LINES into hardbreak-delimited segments of (LINES . TAIL)."
  (let (segments cur)
    (while lines
      (let ((line (pop lines)))
        (if (and lines (djot--fill-hardbreak-p line))
            ;; Keep spaced trailing backslash attached after refilling so
            ;; filling never strands a lone `\' on its own line.
            (let ((tail nil))
              (when (string-match "\\([ \t]+\\\\[ \t]*\\)\\'" line)
                (setq tail (match-string 1 line)
                      line (substring line 0 (match-beginning 1))))
              (push line cur)
              (push (cons (nreverse cur) tail) segments)
              (setq cur nil))
          (push line cur))))
    (when cur
      (push (cons (nreverse cur) nil) segments))
    (nreverse segments)))

(defun djot--fill-segment (lines first-prefix cont-prefix justify opts)
  "Fill one logical segment LINES with FIRST-PREFIX and CONT-PREFIX.
JUSTIFY is passed to `fill-region-as-paragraph'.  OPTS carries caller
buffer settings as (FILL-COL SEDS WORD-WRAP KINSOKU NOBREAK)."
  (pcase-let ((`(,fill-col ,seds ,word-wrap ,kinsoku ,nobreak) opts))
    (with-temp-buffer
      (setq-local fill-column fill-col
                  sentence-end-double-space seds
                  word-wrap-by-category word-wrap
                  enable-kinsoku kinsoku
                  fill-nobreak-predicate nobreak
                  fill-prefix cont-prefix
                  adaptive-fill-mode nil
                  comment-start nil
                  comment-start-skip nil)
      (let ((first t))
        (dolist (line lines)
          (unless first (insert "\n"))
          (insert cont-prefix line)
          (setq first nil)))
      (fill-region-as-paragraph (point-min) (point-max) justify)
      (goto-char (point-min))
      (unless (equal first-prefix cont-prefix)
        (when (and (<= (+ (point-min) (length cont-prefix)) (point-max))
                   (equal (buffer-substring-no-properties
                           (point-min) (+ (point-min) (length cont-prefix)))
                          cont-prefix))
          (delete-region (point-min) (+ (point-min) (length cont-prefix)))
          (insert first-prefix)))
      (let ((end (point-max)))
        (when (and (> end (point-min)) (eq (char-before end) ?\n))
          (setq end (1- end)))
        (buffer-substring-no-properties (point-min) end)))))

(defun djot--fill-paragraph-bounds (path)
  "Return (BODY-BEG BODY-END QUOTE-DEPTH) for fillable PATH, or nil."
  (let ((blocked nil)
        (para nil)
        (qdepth 0))
    (dolist (entry path)
      (let ((type (plist-get entry :type)))
        (cond
         ((memq type '(attributes code-block raw-block table heading
                       thematic-break link-definition caption term))
          (setq blocked t))
         ((eq type 'blockquote)
          (setq qdepth (1+ qdepth)))
         ((eq type 'paragraph)
          (setq para entry)))))
    (when (and para (not blocked))
      (let ((beg (plist-get para :beg))
            (end (plist-get para :end)))
        (when (and (> end beg) (eq (char-before end) ?\n))
          (setq end (1- end)))
        ;; Top-level attributed paragraphs include leading attribute lines
        ;; in their block bounds; advance BEG to the paragraph body start.
        (when (and (null (cdr path)) (< beg end))
          (save-excursion
            (goto-char beg)
            (skip-chars-forward " \t" end)
            (when (eq (char-after) ?\{)
              (let* ((case-fold-search nil)
                     (blocks (car (djot--block-parse
                                   (buffer-substring-no-properties beg end))))
                     (ir (and (> (length blocks) 0) (aref blocks 0))))
                (when (and ir (eq (djot--ir-kind ir) 'paragraph))
                  (setq beg (+ beg (djot--ir-beg ir))))))))
        (when (and (< beg end)
                   (>= (point) (save-excursion
                                 (goto-char beg)
                                 (line-beginning-position))))
          (list beg end qdepth))))))

(defun djot--fill-replace (beg end new-text)
  "Replace BEG..END with NEW-TEXT using minimal diff inside one change group."
  (let* ((old-text (buffer-substring-no-properties beg end))
         (olen (length old-text))
         (nlen (length new-text))
         (common-max (min olen nlen))
         (pre 0)
         (suf 0))
    (unless (equal old-text new-text)
      (barf-if-buffer-read-only)
      (while (and (< pre common-max)
                  (eq (aref old-text pre) (aref new-text pre)))
        (setq pre (1+ pre)))
      (while (and (< (+ pre suf) common-max)
                  (eq (aref old-text (- olen 1 suf))
                      (aref new-text (- nlen 1 suf))))
        (setq suf (1+ suf)))
      (atomic-change-group
        (save-excursion
          (goto-char (+ beg pre))
          (delete-region (+ beg pre) (- end suf))
          (insert (substring new-text pre (- nlen suf))))))))

(defun djot--fill-paragraph (&optional justify)
  "Fill the Djot paragraph at point, preserving prefixes and non-prose blocks.
Passed to `fill-paragraph-function' with optional JUSTIFY."
  (save-match-data
    (let* ((path (save-excursion
                   (when (and (or (eolp) (eobp)) (not (bolp)))
                     (backward-char))
                   (djot-source-path-at-point)))
           (info (and path (djot--fill-paragraph-bounds path))))
      (when info
        (pcase-let* ((`(,beg ,end ,qdepth) info)
                     (p-bol (max (point-min)
                                 (save-excursion
                                   (goto-char beg)
                                   (line-beginning-position))))
                     (end (min (point-max) end))
                     (first-prefix (buffer-substring-no-properties p-bol beg))
                     (cont-prefix (djot--fill-cont-prefix
                                   first-prefix (> qdepth 0)))
                     (raw-lines (split-string
                                 (buffer-substring-no-properties beg end)
                                 "\n"))
                     (logical-lines
                      (cons (car raw-lines)
                            (mapcar (lambda (l)
                                      (djot--fill-strip-prefix l qdepth))
                                    (cdr raw-lines))))
                     (segments (djot--fill-split-hardbreaks logical-lines))
                     (opts (list fill-column
                                 sentence-end-double-space
                                 (bound-and-true-p word-wrap-by-category)
                                 (bound-and-true-p enable-kinsoku)
                                 fill-nobreak-predicate))
                     (first-seg t)
                     (rendered nil))
          (dolist (seg segments)
            (let ((filled (djot--fill-segment
                           (car seg)
                           (if first-seg first-prefix cont-prefix)
                           cont-prefix justify opts)))
              (push (if (cdr seg) (concat filled (cdr seg)) filled) rendered)
              (setq first-seg nil)))
          (djot--fill-replace
           p-bol end (mapconcat #'identity (nreverse rendered) "\n"))))
      t)))

;;;; List and task helpers

(defun djot--innermost-list-item (&optional allow-inline-code)
  "Return the innermost `list-item' source-path entry at point, or nil.
Return nil inside code or raw blocks (and inside inline code unless
ALLOW-INLINE-CODE is non-nil)."
  (let ((path (save-excursion
                (when (and (or (eolp) (eobp)) (not (bolp)))
                  (backward-char))
                (djot-source-path-at-point)))
        (blocked nil)
        (item nil))
    (dolist (entry path)
      (let ((type (plist-get entry :type)))
        (cond
         ((or (memq type '(code-block raw-block))
              (and (not allow-inline-code) (memq type '(code raw-inline))))
          (setq blocked t))
         ((eq type 'list-item)
          (setq item entry)))))
    (and (not blocked) item)))

(defun djot-toggle-checkbox ()
  "Toggle the Djot task list checkbox of the innermost list item at point.
Switch between `[ ]' and `[x]' (clearing `[X]' to `[ ]').  Ignore code
fences, verbatim spans and non-task list items."
  (interactive "*")
  (save-match-data
    (let* ((item (djot--innermost-list-item))
           (open (and item (plist-get item :open)))
           (obeg (car open))
           (oend (cdr open))
           (marker (and obeg oend
                        (<= (point-min) obeg oend (point-max))
                        (buffer-substring-no-properties obeg oend)))
           (lm (and marker (djot--list-marker-match (concat marker " "))))
           (box (and lm (djot--lm-task lm) (- oend 2))))
      (unless (and box
                   (<= (point-min) (1- box))
                   (<= (+ box 2) (point-max))
                   (eq (char-after (1- box)) ?\[)
                   (eq (char-after (1+ box)) ?\]))
        (user-error "No Djot task list item at point"))
      (let ((replacement (if (eq (char-after box) ?\s) "x" " ")))
        (atomic-change-group
          (save-excursion
            (goto-char box)
            (delete-char 1)
            (insert replacement)))))))

(defun djot--next-list-marker (marker lm)
  "Return the next item marker string following MARKER described by LM."
  (cond
   ((and lm (djot--lm-task lm))
    (concat (substring marker 0 (- (length marker) 3)) "[ ] "))
   ((string-match "\\`(\\([0-9]+\\))\\'" marker)
    (format "(%d) " (1+ (string-to-number (match-string 1 marker)))))
   ((string-match "\\`\\([0-9]+\\)\\([.)]\\)\\'" marker)
    (format "%d%s "
            (1+ (string-to-number (match-string 1 marker)))
            (match-string 2 marker)))
   ((string-match "\\`(\\([a-yA-Y]\\))\\'" marker)
    (format "(%c) " (1+ (aref (match-string 1 marker) 0))))
   ((string-match "\\`\\([a-yA-Y]\\)\\([.)]\\)\\'" marker)
    (format "%c%s "
            (1+ (aref (match-string 1 marker) 0))
            (match-string 2 marker)))
   (t (concat marker " "))))

(defun djot-insert-item ()
  "Insert a new Djot list item after the current line matching the item here.
Task list items continue as unchecked `[ ]' items, and decimal or
single-letter ordered markers increment automatically."
  (interactive "*")
  (save-match-data
    (let* ((item (djot--innermost-list-item t))
           (open (and item (plist-get item :open)))
           (obeg (car open))
           (oend (cdr open)))
      (unless (and obeg oend (<= (point-min) obeg oend (point-max)))
        (user-error "No Djot list item at point"))
      (let* ((lead (save-excursion
                     (goto-char obeg)
                     (buffer-substring-no-properties
                      (line-beginning-position) obeg)))
             (marker (buffer-substring-no-properties obeg oend))
             (lm (djot--list-marker-match (concat marker " ")))
             (next (djot--next-list-marker marker lm)))
        (end-of-line)
        (insert "\n" lead next)))))

(defun djot--mode-cleanup ()
  "Release the local Djot cache when leaving the mode."
  ;; The local kill hook survives a change of major mode.
  (remove-hook 'kill-buffer-hook #'djot--mode-cleanup t)
  (remove-hook 'change-major-mode-hook #'djot--mode-cleanup t)
  (when djot-incremental-mode
    (djot-incremental-mode -1)))

;;;###autoload
(define-derived-mode djot-mode text-mode "Djot"
  "Major mode for editing Djot documents.
Imenu, Outline, Font Lock and block queries share the incremental cache.
Enable `outline-minor-mode' to fold sections.
\\{djot-mode-map}"
  (setq-local comment-start "{% ")
  (setq-local comment-end " %}")
  (setq-local comment-start-skip "{%+[ \t]*")
  (setq-local comment-end-skip "[ \t]*%}")
  (setq-local comment-padding "")
  (setq-local comment-use-syntax nil)
  (setq-local paragraph-start djot--paragraph-start-re)
  (setq-local paragraph-separate djot--paragraph-separate-re)
  (setq-local fill-paragraph-function #'djot--fill-paragraph)
  (setq-local imenu-create-index-function #'djot--imenu-index)
  (setq-local outline-search-function #'djot--outline-search)
  (setq-local outline-level #'djot--outline-level)
  (add-hook 'after-change-functions #'djot--imenu-after-change nil t)
  (setq-local font-lock-defaults '(djot--font-lock-keywords t))
  (setq-local font-lock-extend-region-functions
              (cons #'djot--font-lock-extend font-lock-extend-region-functions))
  (setq-local font-lock-extend-after-change-region-function
              #'djot--font-lock-after-change)
  (add-hook 'change-major-mode-hook #'djot--mode-cleanup nil t)
  (add-hook 'kill-buffer-hook #'djot--mode-cleanup nil t)
  (djot-incremental-mode 1))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.dj\\(?:ot\\)?\\'" . djot-mode))

(provide 'djot-mode)
;;; djot-mode.el ends here
