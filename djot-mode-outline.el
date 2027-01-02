;;; djot-mode-outline.el --- Djot outline & folding -*- lexical-binding: t; -*-

;; Copyright (C) 2026-2027 include-yy <yy@egh0bww1.com>

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Layer 1 outline, Imenu, native folding and heading subtree
;; navigation and editing helpers for `djot-mode'.
;;
;; Contract: depends on `djot-mode-base'; owns folding overlays,
;; outline cache and Imenu/Which-Func hooks via the lifecycle
;; triple `djot--outline-{setup,detach-clone,cleanup}'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot-mode-base)
(require 'imenu)
(require 'outline)
(require 'xref)

(defvar add-log-current-defun-function)
(defvar which-func-functions)

;;;; Section navigation and Outline

(defun djot--heading-block-beg (heading)
  "Return the start position of HEADING, including leading attributes."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char (cadr heading))
      (or (plist-get (djot-block-at-point) :beg)
          (line-beginning-position)))))

(defun djot--imenu-label (title suffix)
  "Leave space for SUFFIX when Imenu limits the length of TITLE."
  (let ((room (and (integerp imenu-max-item-length)
                   (> imenu-max-item-length 0)
                   (max 0 (- imenu-max-item-length (length suffix))))))
    (concat (if (and room (> (length title) room))
                (substring title 0 room)
              title)
            suffix)))

(defun djot--imenu-siblings (items)
  "Distinguish sibling ITEMS even after Imenu truncates long titles."
  (let ((seen (make-hash-table :test #'equal))
        (next (make-hash-table :test #'equal))
        (lim (and (integerp imenu-max-item-length)
                  (> imenu-max-item-length 0)
                  imenu-max-item-length)))
    (puthash "*Rescan*" t seen)
    (dolist (item items)
      (let* ((key (djot--imenu-label (car item) ""))
             (label key)
             (n (gethash key next 1))
             (stem key))
        (while (gethash label seen)
          (let* ((suf (format " (%d)" (1+ n)))
                 (room (and lim (max 0 (- lim (length suf)))))
                 (s (if (and room (> (length key) room))
                        (substring key 0 room)
                      key))
                 (m (max (1+ n) (1+ (gethash s next 1)))))
            (unless (= m (1+ n))
              (setq suf (format " (%d)" m)
                    room (and lim (max 0 (- lim (length suf))))
                    s (if (and room (> (length key) room))
                          (substring key 0 room)
                        key)))
            (setq n m
                  stem s
                  label (concat s suf))))
        (puthash label t seen)
        (puthash key n next)
        (unless (equal stem key)
          (puthash stem n next))
        (setcar item label))))
  items)

(defun djot--imenu-tree (headings &optional use-markers)
  "Group fresh HEADINGS under the closest preceding lower level.
Work backwards so children are complete when their parent is visited.
When USE-MARKERS is non-nil, wrap heading positions in buffer markers."
  (let (stack)
    (dolist (heading (nreverse headings))
      (pcase-let ((`(,level ,pos ,title) heading)
                  (children nil))
        (while (and stack (> (caar stack) level))
          (push (cdr (pop stack)) children))
        (setq title (string-trim title))
        (when (string-empty-p title) (setq title "(untitled)"))
        (let* ((loc (if use-markers (copy-marker pos t) pos))
               (target (if children
                           (djot--imenu-siblings
                            (cons (cons ".." loc) (nreverse children)))
                         loc)))
          (push (cons level (cons title target)) stack))))
    (djot--imenu-siblings (mapcar #'cdr stack))))

(defun djot--imenu-cleanup (&optional alist)
  "Detach markers in ALIST owned by the current buffer."
  (let ((root (or alist imenu--index-alist)))
    (when (consp root)
      (let ((stack (list root))
            (seen (make-hash-table :test #'eq))
            (buf (current-buffer)))
        (while stack
          (let ((cur (pop stack)))
            (when (and (consp cur) (not (gethash cur seen)))
              (puthash cur t seen)
              (dolist (item cur)
                (when (consp item)
                  (let ((val (cdr item)))
                    (cond
                     ((markerp val)
                      (when (eq (marker-buffer val) buf)
                        (set-marker val nil)))
                     ((consp val)
                      (push val stack)))))))))))))

(defun djot--imenu-index ()
  "Build an Imenu index of the document's top-level section headings."
  (when (and imenu--index-alist
             imenu-auto-rescan
             (<= (buffer-size) imenu-auto-rescan-maxout))
    (djot--imenu-cleanup)
    (setq imenu--index-alist nil))
  (djot--imenu-tree (djot--headings) imenu-use-markers))

(defun djot--imenu-refresh-if-active ()
  "Refresh an active Djot Imenu index without clearing it to nil."
  (when (and imenu--index-alist
             (eq imenu-create-index-function #'djot--imenu-index))
    (let ((fresh (save-restriction
                   (widen)
                   (let ((imenu-auto-rescan nil))
                     (djot--imenu-index)))))
      (when (and (integerp imenu-max-item-length)
                 (> imenu-max-item-length 0)
                 (fboundp 'imenu--truncate-items))
        (imenu--truncate-items fresh))
      (djot--imenu-cleanup)
      (setq imenu--index-alist fresh))))

(defun djot--current-heading-path ()
  "Return the section heading path at point, or nil before the first heading."
  (save-match-data
    (let ((pos (point))
          (lower (point-min))
          (upper (point-max))
          (rest (save-restriction (widen) (djot--headings)))
          stack)
      (while (and rest
                  (let* ((h (car rest))
                         (hpos (nth 1 h))
                         (lvl (car h)))
                    (or (<= hpos pos)
                        (and (<= lower hpos)
                             (<= (+ hpos lvl) upper)
                             (<= (max lower (djot--heading-block-beg h))
                                 pos)))))
        (let* ((heading (pop rest))
               (level (car heading))
               (hpos (nth 1 heading)))
          (when (and (<= lower hpos) (<= (+ hpos level) upper))
            (let ((title (string-trim (nth 2 heading))))
              (when (string-empty-p title) (setq title "(untitled)"))
              (while (and stack (>= (caar stack) level))
                (pop stack))
              (push (cons level title) stack)))))
      (when stack
        (mapconcat #'cdr (nreverse stack) " > ")))))

(defvar-local djot--outline-index nil
  "Character modification tick and sorted heading prefix ranges.")

(defun djot--outline-prefixes ()
  "Return `[LINE-START HASH-START MARKER-END]' records for headings.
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
              (let* ((heading (aref entries i))
                     (hbeg (cadr heading)))
                (goto-char hbeg)
                (aset entries i (vector (pos-bol)
                                        hbeg
                                        (+ hbeg (car heading))))))
            (setq djot--outline-index (cons tick entries))))))
    (cdr djot--outline-index)))

(defun djot--outline-search (&optional bound move backward looking-at)
  "Find a section heading as specified by `outline-search-function'.
BOUND, MOVE, BACKWARD, and LOOKING-AT follow that protocol.  Include
indentation in the match so motion always lands at line start."
  (let* ((backward (and backward (not looking-at)))
         (index (djot--outline-prefixes))
         (pmin (point-min)) (pmax (point-max))
         (pos (point)) (lo 0) (hi (length index))
         (limit (or bound (if backward pmin pmax))))
    ;; Forward matches must start at or after POS.  Backward matches
    ;; must end at or before POS, including the entire hash prefix.
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2))
             (entry (aref index mid))
             (ebeg (if (<= pmin (aref entry 1))
                       (max pmin (aref entry 0))
                     (aref entry 0))))
        (if (if backward (<= (aref entry 2) pos) (< ebeg pos))
            (setq lo (1+ mid))
          (setq hi mid))))
    (let* ((i (if backward (1- lo) lo))
           (hit (and (<= 0 i) (< i (length index)) (aref index i)))
           (ebeg (and hit (max pmin (aref hit 0))))
           (mend (and hit (aref hit 2))))
      (cond
       ((and hit (<= pmin (aref hit 1)) (<= mend pmax)
             (cond (looking-at (= pos ebeg))
                   (backward (>= ebeg limit))
                   (t (<= mend limit))))
        (set-match-data (list ebeg mend (current-buffer)))
        (unless looking-at (goto-char (if backward ebeg mend)))
        t)
       (t (when (and move (not looking-at)) (goto-char limit))
          nil)))))

(defun djot--outline-level ()
  "Count hashes on the heading line, ignoring indentation."
  (save-excursion
    (forward-line 0)
    (skip-chars-forward " \t")
    (skip-chars-forward "#")))

;;;; Native folding

(defconst djot--fold-line-re
  (concat "\\`[ \t]*\\(?:"
          "#+\\(?:[ \t]\\|$\\)"
          "\\|>\\(?:[ \t]\\|$\\)"
          "\\|```\\|~~~\\|:::"
          "\\|\\[\\^"
          "\\|[-+*:]\\(?:[ \t]\\|$\\)"
          "\\|(?\\(?:[0-9]+\\|[ivxlcdm]+\\|[IVXLCDM]+\\|[A-Za-z]\\)"
          "[.)]\\(?:[ \t]\\|$\\)"
          "\\)")
  "Fast regexp matching lines that may open a foldable Djot element.")

(defvar-local djot--fold-global-state nil
  "Last global folding cycle state (`overview', `contents', or `all').")

(defvar-local djot--fold-target-memo nil
  "Single-slot memo `[BUFFER TICK POS PMIN PMAX TARGET]' for TAB lookup.")

(defun djot--fold-isearch-open (ov)
  "Open folded Djot overlay OV permanently when isearch stops inside it."
  (let ((buf (overlay-buffer ov)))
    (delete-overlay ov)
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq djot--fold-global-state nil)))))

(defun djot--fold-isearch-open-temporary (ov hide-p)
  "Reveal or re-hide folded Djot overlay OV according to HIDE-P in isearch."
  (overlay-put ov 'invisible (and hide-p 'djot-fold)))

(defun djot--fold-overlays-in (beg end &optional kind)
  "Return `djot-fold' overlays overlapping BEG..END, optionally of KIND."
  (let (res)
    (dolist (ov (overlays-in beg end))
      (let ((k (overlay-get ov 'djot-fold)))
        (when (and k (or (null kind) (eq k kind)))
          (push ov res))))
    res))

(defun djot--fold-clear (beg end &optional kind)
  "Delete `djot-fold' overlays overlapping BEG..END, optionally of KIND."
  (dolist (ov (djot--fold-overlays-in beg end kind))
    (delete-overlay ov)))

(defun djot--outline-overlays-in (beg end)
  "Return `outline' fold overlays overlapping BEG..END when active."
  (when (bound-and-true-p outline-minor-mode)
    (let (res)
      (dolist (ov (overlays-in beg end))
        (when (eq (overlay-get ov 'invisible) 'outline)
          (push ov res)))
      res)))

(defun djot--outline-at-eol (eol)
  "Return the `outline' fold overlay starting at EOL when active, or nil."
  (when (bound-and-true-p outline-minor-mode)
    (let (found)
      (dolist (ov (overlays-at eol))
        (when (and (not found)
                   (= (overlay-start ov) eol)
                   (eq (overlay-get ov 'invisible) 'outline))
          (setq found ov)))
      found)))

(defun djot--outline-clear (beg end)
  "Unflag `outline' fold overlays overlapping BEG..END when active."
  (let (lo hi)
    (dolist (ov (djot--outline-overlays-in beg end))
      (when (overlay-buffer ov)
        (let ((s (overlay-start ov))
              (e (overlay-end ov)))
          (setq lo (if lo (min lo s) s)
                hi (if hi (max hi e) e)))))
    (when lo
      (save-match-data
        (save-restriction
          (widen)
          (outline-flag-region lo hi nil))))))

(defun djot--fold-enclosed-p (pos)
  "Return non-nil if POS lies strictly inside an active fold overlay."
  (let ((outline-p (bound-and-true-p outline-minor-mode))
        found)
    (dolist (ov (overlays-at pos))
      (when (and (not found)
                 (< (overlay-start ov) pos)
                 (or (overlay-get ov 'djot-fold)
                     (and outline-p
                          (eq (overlay-get ov 'invisible) 'outline))))
        (setq found t)))
    found))

(defun djot--fold-make (beg end kind)
  "Create a `djot-fold' overlay of KIND covering BEG..END."
  (when (and (< beg end) (not (djot--fold-enclosed-p beg)))
    (djot--fold-clear beg end)
    (djot--outline-clear beg end)
    (let ((ov (make-overlay beg end nil t nil)))
      (overlay-put ov 'djot-fold kind)
      (overlay-put ov 'invisible 'djot-fold)
      (overlay-put ov 'evaporate t)
      (overlay-put ov 'isearch-open-invisible #'djot--fold-isearch-open)
      (overlay-put ov 'isearch-open-invisible-temporary
                   #'djot--fold-isearch-open-temporary)
      ov)))

(defun djot--fold-at-eol (eol &optional kind)
  "Return the `djot-fold' overlay starting at EOL (of KIND), or nil."
  (let ((found nil))
    (dolist (ov (overlays-at eol))
      (when (and (not found)
                 (= (overlay-start ov) eol)
                 (let ((k (overlay-get ov 'djot-fold)))
                   (and k (or (null kind) (eq k kind)))))
        (setq found ov)))
    found))

(defun djot--fold-reveal-overlays (ovs)
  "Remove `djot-fold' or active `outline' overlays in OVS.
Return non-nil if any fold overlay was removed."
  (let ((outline-p (bound-and-true-p outline-minor-mode))
        lo hi removed)
    (dolist (ov ovs)
      (cond
       ((overlay-get ov 'djot-fold)
        (delete-overlay ov)
        (setq removed t))
       ((and outline-p
             (overlay-buffer ov)
             (eq (overlay-get ov 'invisible) 'outline))
        (let ((s (overlay-start ov))
              (e (overlay-end ov)))
          (setq lo (if lo (min lo s) s)
                hi (if hi (max hi e) e)
                removed t)))))
    (when lo
      (save-match-data
        (save-restriction
          (widen)
          (outline-flag-region lo hi nil))))
    (when removed
      (setq djot--fold-global-state nil))
    removed))

(defun djot--fold-reveal-point (&optional pos)
  "Remove any `djot-fold' or active `outline' overlays hiding POS.
Return non-nil if any fold overlay was removed."
  (djot--fold-reveal-overlays (overlays-at (or pos (point)))))

(defun djot--fold-reveal-range (beg end)
  "Remove `djot-fold' or active `outline' overlays intersecting BEG..END.
Return non-nil if any fold overlay was removed."
  (let ((from (max (point-min) (min beg end)))
        (to (min (point-max) (max beg end))))
    (djot--fold-reveal-overlays
     (overlays-in from (min (point-max) (1+ to))))))

(defun djot--fold-trim-end (beg end &optional trim-blanks)
  "Trim trailing newline from BEG..END, optionally skipping trailing blanks.
When TRIM-BLANKS is non-nil, stop at the end of the last non-blank line."
  (let ((e (min end (point-max))))
    (when (and (> e beg) (eq (char-before e) ?\n))
      (setq e (1- e))
      (when (and (> e beg) (eq (char-before e) ?\r))
        (setq e (1- e))))
    (when (and (> e beg)
               (= e (point-max))
               (eq (char-before e) ?\r)
               (save-restriction (widen) (eq (char-after e) ?\n)))
      (setq e (1- e)))
    (when (and trim-blanks (> e beg))
      (save-excursion
        (let ((trimming t))
          (while (and trimming (> e beg))
            (goto-char e)
            (let ((lstart (max beg (line-beginning-position))))
              (goto-char lstart)
              (skip-chars-forward " \t\r" e)
              (if (< (point) e)
                  (setq trimming nil)
                (setq e (if (> lstart beg) (1- lstart) beg))
                (when (and (> e beg) (eq (char-before e) ?\r))
                  (setq e (1- e)))))))))
    (max beg e)))

(defun djot--fold-visible-headings ()
  "Return a vector of Djot section headings inside the accessible region."
  (let ((lower (point-min))
        (upper (point-max))
        res)
    (save-restriction
      (widen)
      (dolist (h (djot--headings t))
        (let ((hbeg (cadr h)))
          (when (and (<= lower hbeg) (<= (+ hbeg (car h)) upper))
            (push h res)))))
    (vconcat (nreverse res))))

(defun djot--fold-heading-eol (heading)
  "Return the line-end position of HEADING's first line."
  (save-excursion
    (goto-char (cadr heading))
    (line-end-position)))

(defun djot--fold-subtree-end-idx (headings idx)
  "Return the exclusive end index in HEADINGS for subtree starting at IDX."
  (let ((level (car (aref headings idx)))
        (n (length headings))
        (end-idx (1+ idx)))
    (while (and (< end-idx n) (> (car (aref headings end-idx)) level))
      (setq end-idx (1+ end-idx)))
    end-idx))

(defun djot--fold-heading-sub-end (headings idx eol)
  "Return the fold end position for HEADINGS[IDX] whose line ends at EOL."
  (let* ((end-idx (djot--fold-subtree-end-idx headings idx))
         (n (length headings))
         (limit (if (< end-idx n)
                    (djot--heading-block-beg (aref headings end-idx))
                  (point-max))))
    (djot--fold-trim-end eol (min limit (point-max)))))

(defun djot--fold-direct-children (headings idx end-idx)
  "Return direct child indices after IDX up to END-IDX in HEADINGS."
  (let ((j (1+ idx))
        min-lvl
        children)
    (while (< j end-idx)
      (let ((lvl (car (aref headings j))))
        (when (or (null min-lvl) (<= lvl min-lvl))
          (push j children)
          (setq min-lvl lvl)))
      (setq j (1+ j)))
    (nreverse children)))

(defun djot--fold-heading-target ()
  "Return `(heading HEADINGS IDX EOL SUB-END)' on a foldable heading line."
  (let ((bol (line-beginning-position))
        (eol (line-end-position))
        hash-pos)
    (when (save-excursion
            (goto-char bol)
            (skip-chars-forward " \t" eol)
            (when (and (< (point) eol) (eq (char-after) ?#))
              (setq hash-pos (point))))
      (when (eq (plist-get (save-restriction
                             (widen)
                             (save-excursion
                               (goto-char hash-pos)
                               (djot-block-at-point)))
                           :type)
                'heading)
        (let* ((headings (djot--fold-visible-headings))
               (n (length headings))
               (i 0)
               found)
          (while (and (< i n) (not found))
            (let ((hbeg (cadr (aref headings i))))
              (cond
               ((< hbeg bol) (setq i (1+ i)))
               ((<= hbeg eol) (setq found i))
               (t (setq i n)))))
          (when found
            (let ((sub-end (djot--fold-heading-sub-end headings found eol)))
              (when (< eol sub-end)
                (list 'heading headings found eol sub-end)))))))))

(defun djot--fold-block-target ()
  "Return `(block EOL FOLD-END)' when point is on a foldable block opener."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (upper (point-max))
         (probe (djot--line-probe-pos bol eol))
         (path (nreverse (copy-sequence
                          (save-restriction
                            (widen)
                            (save-excursion
                              (goto-char probe)
                              (djot-source-path-at-point))))))
         found)
    (while (and path (not found))
      (let* ((node (pop path))
             (type (plist-get node :type)))
        (when (memq type '(code-block raw-block div blockquote
                                      list-item footnote-definition))
          (let ((start (save-restriction
                         (widen)
                         (djot--block-body-beg node))))
            (when (and start (<= bol start eol))
              (let ((fend (djot--fold-trim-end
                           eol (min upper (plist-get node :end))
                           (eq type 'list-item))))
                (when (< eol fend)
                  (setq found (list 'block eol fend)))))))))
    found))

(defun djot--fold-target-at-point ()
  "Return the foldable heading or block descriptor at point, or nil."
  (let ((tick (buffer-chars-modified-tick))
        (pos (point))
        (pmin (point-min))
        (pmax (point-max))
        (memo djot--fold-target-memo))
    (if (and (vectorp memo)
             (eq (aref memo 0) (current-buffer))
             (eql (aref memo 1) tick)
             (= (aref memo 2) pos)
             (= (aref memo 3) pmin)
             (= (aref memo 4) pmax))
        (aref memo 5)
      (let ((target (or (djot--fold-heading-target)
                        (djot--fold-block-target))))
        (setq djot--fold-target-memo
              (vector (current-buffer) tick pos pmin pmax target))
        target))))

(defun djot--fold-maybe-p ()
  "Return non-nil when point is on a foldable Djot heading or block opener."
  (let ((bol (line-beginning-position))
        (eol (line-end-position)))
    (when (and (> eol bol)
               (eq (char-before eol) ?\r)
               (eq (char-after eol) ?\n))
      (setq eol (1- eol)))
    (when (< bol eol)
      (let ((line (buffer-substring-no-properties bol eol)))
        (and (let ((case-fold-search nil))
               (string-match-p djot--fold-line-re line))
             (not (null (djot--fold-target-at-point))))))))

(defun djot--fold-cycle-heading (headings idx eol sub-end)
  "Cycle visibility for HEADINGS[IDX] across EOL..SUB-END."
  (let* ((end-idx (djot--fold-subtree-end-idx headings idx))
         (children (djot--fold-direct-children headings idx end-idx))
         (at-eol (or (djot--fold-at-eol eol)
                     (djot--outline-at-eol eol)))
         (has-child-fold (and (not at-eol)
                              (or (djot--fold-overlays-in eol sub-end 'heading)
                                  (djot--outline-overlays-in eol sub-end)))))
    (cond
     (at-eol
      (djot--fold-clear eol sub-end)
      (djot--outline-clear eol sub-end)
      (setq djot--fold-global-state nil)
      (if (not children)
          (message "SUBTREE")
        (let ((folded-any nil))
          (dolist (c children)
            (let* ((ceol (djot--fold-heading-eol (aref headings c)))
                   (cend (djot--fold-heading-sub-end headings c ceol)))
              (when (djot--fold-make ceol cend 'heading)
                (setq folded-any t))))
          (message (if folded-any "CHILDREN" "SUBTREE")))))
     (has-child-fold
      (djot--fold-clear eol sub-end)
      (djot--outline-clear eol sub-end)
      (setq djot--fold-global-state nil)
      (message "SUBTREE"))
     (t
      (if (djot--fold-make eol sub-end 'heading)
          (progn
            (setq djot--fold-global-state nil)
            (message "FOLDED"))
        (message "Already folded"))))))

(defun djot-fold-show-all ()
  "Expand all Djot folds in the accessible portion of the buffer."
  (interactive)
  (djot--fold-clear (point-min) (point-max))
  (djot--outline-clear (point-min) (point-max))
  (setq djot--fold-global-state 'all)
  (message "SHOW ALL"))

(defun djot--fold-global-blocks ()
  "Fold all multi-line foldable blocks in the accessible region."
  (let ((lower (point-min))
        (upper (point-max))
        (pos (point-min))
        (folded nil))
    (save-excursion
      (while (< pos upper)
        (goto-char pos)
        (skip-chars-forward " \t\r\n" upper)
        (setq pos (point))
        (when (< pos upper)
          (let* ((probe (djot--line-probe-pos
                         (line-beginning-position) (line-end-position)))
                 node body-beg)
            (save-restriction
              (widen)
              (let ((path (save-excursion
                            (goto-char probe)
                            (djot-source-path-at-point))))
                (while (and path (not node))
                  (let* ((cand (pop path))
                         (cbeg (djot--block-body-beg cand)))
                    (when (and cbeg (<= lower cbeg) (< cbeg upper))
                      (setq node cand body-beg cbeg))))))
            (let ((type (plist-get node :type))
                  (end (plist-get node :end)))
              (if (not (and node end (< body-beg end)))
                  (progn (forward-line 1)
                         (setq pos (max (1+ pos) (point))))
                (when (memq type '(code-block raw-block div blockquote
                                              footnote-definition))
                  (let ((stop (min upper end)))
                    (goto-char body-beg)
                    (let* ((leol (line-end-position))
                           (fend (djot--fold-trim-end leol stop)))
                      (when (djot--fold-make leol fend 'block)
                        (setq folded t)))))
                (setq pos (max (1+ pos) (min upper end)))))))))
    folded))

(defun djot--fold-global-overview (headings)
  "Fold every root heading in HEADINGS and report the new global state."
  (let ((roots (djot--fold-direct-children headings -1 (length headings)))
        (folded nil))
    (dolist (i roots)
      (let* ((eol (djot--fold-heading-eol (aref headings i)))
             (sub-end (djot--fold-heading-sub-end headings i eol)))
        (when (djot--fold-make eol sub-end 'heading)
          (setq folded t))))
    (if folded
        (progn
          (setq djot--fold-global-state 'overview)
          (message "OVERVIEW"))
      (setq djot--fold-global-state 'all)
      (message "SHOW ALL"))))

(defun djot--fold-global-contents (headings lower upper)
  "Show all heading lines in HEADINGS within LOWER..UPPER, folding bodies."
  (let ((n (length headings)))
    (if (= (length (djot--fold-direct-children headings -1 n)) n)
        (djot-fold-show-all)
      (let ((folded nil))
        (djot--fold-clear lower upper)
        (djot--outline-clear lower upper)
        (dotimes (i n)
          (let* ((eol (djot--fold-heading-eol (aref headings i)))
                 (next-beg (if (< (1+ i) n)
                               (djot--heading-block-beg
                                (aref headings (1+ i)))
                             upper))
                 (fend (djot--fold-trim-end eol (min next-beg upper))))
            (when (djot--fold-make eol fend 'heading)
              (setq folded t))))
        (if folded
            (progn
              (setq djot--fold-global-state 'contents)
              (message "CONTENTS"))
          (setq djot--fold-global-state 'all)
          (message "SHOW ALL"))))))

(defun djot-global-cycle ()
  "Cycle global Djot visibility through OVERVIEW, CONTENTS and SHOW ALL."
  (interactive)
  (let* ((lower (point-min))
         (upper (point-max))
         (headings (djot--fold-visible-headings))
         (n (length headings))
         (has-folds (or (djot--fold-overlays-in lower upper)
                        (djot--outline-overlays-in lower upper))))
    (cond
     ((= n 0)
      (if has-folds
          (djot-fold-show-all)
        (if (djot--fold-global-blocks)
            (progn
              (setq djot--fold-global-state 'overview)
              (message "OVERVIEW"))
          (setq djot--fold-global-state 'all)
          (message "Nothing to fold"))))
     ((not has-folds)
      (djot--fold-global-overview headings))
     ((eq djot--fold-global-state 'overview)
      (djot--fold-global-contents headings lower upper))
     (t
      (djot-fold-show-all)))))

(defun djot-cycle (&optional arg)
  "Cycle visibility of the Djot heading or block at point.
On a heading line, cycle through FOLDED, CHILDREN and SUBTREE.
On a fenced code block, raw block, fenced div, blockquote, multi-line
list item or footnote definition opener, toggle folding of that block.
With prefix ARG, run `djot-global-cycle' instead."
  (interactive "P")
  (if arg
      (djot-global-cycle)
    (let ((target (djot--fold-target-at-point)))
      (pcase target
        (`(heading ,headings ,idx ,eol ,sub-end)
         (djot--fold-cycle-heading headings idx eol sub-end))
        (`(block ,eol ,fend)
         (if-let* ((ov (djot--fold-at-eol eol)))
             (progn
               (setq djot--fold-global-state nil)
               (delete-overlay ov)
               (message "OPEN"))
           (if (djot--fold-make eol fend 'block)
               (progn
                 (setq djot--fold-global-state nil)
                 (message "FOLDED"))
             (message "Already folded"))))
        (_ (message "Nothing to fold at point"))))))

;;;; Heading level changes and subtree reordering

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

(defsubst djot--first-nonblank-pos (line)
  "Return index of the first non-space/tab character in LINE, or nil if blank."
  (when (> (length line) 0)
    (if (djot--hspace-p (aref line 0))
        (string-match-p "[^ \t]" line 1)
      0)))

(defun djot--heading-prefix-edits (heading delta edits)
  "Prepend marker edits for HEADING shifted by DELTA to EDITS, last line first."
  (pcase-let ((`(,depth ,beg ,_ ,end) heading))
    (goto-char beg)
    ;; A continuation may omit the prefix or start with literal #tag.
    (while (< (point) end)
      (let* ((lbeg (point))
             (raw-end (min (line-end-position) end))
             (lend (if (and (< raw-end end)
                            (> raw-end lbeg)
                            (eq (char-before raw-end) ?\r))
                       (1- raw-end)
                     raw-end))
             (line (buffer-substring-no-properties lbeg lend)))
        (when (djot--heading-bounds line 0 (length line))
          (let ((start (+ lbeg (djot--first-nonblank-pos line))))
            (push (cons (+ start depth -1) (and (> delta 0) "#")) edits))))
      (forward-line 1)))
  edits)

(defun djot--heading-edits (delta subtree)
  "Return `(HEAD-BEG HEAD-EOL EDITS)' for shifting by DELTA (and SUBTREE).
EDITS are in descending position order: `(POSITION . STRING)' to insert
or `(POSITION)' to remove one hash.  Inspect the full document while
respecting the active editing restriction."
  (let ((lower (point-min)) (upper (point-max)) head-beg head-eol edits)
    (save-restriction
      (widen)
      (let ((pos (djot--point-probe))
            (rest (djot--headings t)) previous last)
        (while (and rest (<= (nth 3 (car rest)) pos))
          (setq previous (pop rest)))
        (unless (and rest (<= (djot--heading-block-beg (car rest)) pos))
          (user-error "Point is not on a Djot section heading"))
        (setq head-beg (cadr (car rest))
              head-eol (djot--fold-heading-eol (car rest)))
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
              (when (eq (char-before end) ?\r) (setq end (1- end)))
              (unless (<= lower (cadr last) end upper)
                (user-error "Heading extends outside the restriction")))
            (setq edits (djot--heading-prefix-edits last delta edits)))
          (when-let* ((gap (djot--heading-separator last (car rest) delta)))
            (push gap edits)))))
    (dolist (edit edits)
      (unless (<= lower (car edit) upper)
        (user-error "Separating the headings would edit outside narrowing")))
    (list head-beg head-eol edits)))

(defun djot--change-heading-level (delta subtree)
  "Shift the current heading by DELTA, including descendants with SUBTREE."
  (barf-if-buffer-read-only)
  (save-match-data
    (save-excursion
      (pcase-let* ((`(,head-beg ,head-eol ,edits)
                    (djot--heading-edits delta subtree))
                   (beg-marker (copy-marker head-beg nil))
                   (eol-marker (copy-marker head-eol t)))
        (unwind-protect
            (progn
              (atomic-change-group
                (dolist (edit edits)
                  (goto-char (car edit))
                  (if (cdr edit) (insert (cdr edit)) (delete-char 1))))
              ;; Reveal both parent folds ending at EOL and own folds from EOL.
              (djot--fold-reveal-point beg-marker)
              (djot--fold-reveal-point eol-marker)
              (setq djot--fold-global-state nil)
              (djot--imenu-refresh-if-active))
          (set-marker beg-marker nil)
          (set-marker eol-marker nil))))))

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

(defun djot--split-trailing-blanks (text)
  "Split TEXT into (CONTENT . TRAILING) at trailing newlines and blank lines."
  (if (string-match "\\(\r?\n\\(?:[ \t]*\r?\n\\)*[ \t]*\\)\\'" text)
      (cons (substring text 0 (match-beginning 1))
            (match-string 1 text))
    (cons text "")))

(defun djot--separate-heading-p (left sep right)
  "Can RIGHT still open its own section after LEFT and SEP?
Ask Pass 1 about just the two adjacent blocks.  The final IR must be
a top-level heading owning its original attributes, if any."
  (save-match-data
    (let* ((case-fold-search nil)
           (text (concat left sep right))
           (start (+ (length left) (length sep)))
           (blocks (car (djot--block-parse text)))
           (last (and (> (length blocks) 0)
                      (aref blocks (1- (length blocks))))))
      (and last (eq (djot--ir-kind last) 'heading)
           (= (djot--ir-attr-beg last)
              (djot--scan-hspace text start (length text)))))))

(defun djot--extra-heading-gap (end sep next)
  "Return the extra line break, if any, between END and NEXT after SEP."
  (if-let* ((probe (and next (> end (point-min))
                        (save-excursion
                          (goto-char end)
                          (skip-chars-backward " \t\r\n")
                          (and (> (point) (point-min)) (1- (point)))))))
      (let* ((block (save-excursion
                      (goto-char probe) (djot-block-at-point)))
             (nl (if (string-suffix-p "\r\n" sep) "\r\n" "\n"))
             (extra (if (string-match-p "\n.*\n" sep) "" nl)))
        (if (memq (plist-get block :type)
                  '(paragraph caption attributes comment nil))
            ;; A paragraph absorbs any nonblank line.  A discarded attribute
            ;; or comment block would attach to the following heading.
            extra
          (let ((left (buffer-substring-no-properties
                       (plist-get block :beg) end))
                (right (buffer-substring-no-properties
                        (djot--heading-block-beg next) (nth 3 next))))
            (cond
             ((djot--separate-heading-p left sep right) "")
             ((and (not (string-empty-p extra))
                   (djot--separate-heading-p
                    left (concat sep extra) right))
              extra)
             (t (user-error "Moving would put a heading inside a block"))))))
    ""))

(defun djot--subtree-leading-gap (beg next)
  "Check the join just before BEG when NEXT becomes the first subtree."
  (save-excursion
    (goto-char beg)
    (skip-chars-backward " \t\r\n")
    (djot--extra-heading-gap
     (point) (buffer-substring-no-properties (point) beg) next)))

(defun djot--subtree-swap-indices (headings pos direction)
  "Locate section indices `(FIRST SECOND SECOND-END)' in HEADINGS at POS.
DIRECTION is -1 for up or 1 for down."
  (let ((n (length headings))
        (idx 0))
    (while (and (< idx n) (<= (nth 3 (aref headings idx)) pos))
      (setq idx (1+ idx)))
    (unless (< idx n)
      (user-error "Point is not on a Djot section heading"))
    (let* ((cur (aref headings idx))
           (cur-beg (djot--heading-block-beg cur))
           (level (car cur)))
      (unless (<= cur-beg pos)
        (user-error "Point is not on a Djot section heading"))
      (let ((cur-end-idx (djot--fold-subtree-end-idx headings idx)))
        (if (< direction 0)
            (let ((p (1- idx)))
              (while (and (>= p 0) (> (car (aref headings p)) level))
                (setq p (1- p)))
              (unless (and (>= p 0) (= (car (aref headings p)) level))
                (user-error
                 "Cannot move subtree past parent or top of document"))
              (list p idx cur-end-idx))
          (unless (and (< cur-end-idx n)
                       (= (car (aref headings cur-end-idx)) level))
            (user-error
             "Cannot move subtree past parent or end of document"))
          (list idx cur-end-idx
                (djot--fold-subtree-end-idx headings cur-end-idx)))))))

(defun djot--subtree-swap-plan (direction orig lower upper)
  "Compute `(A-BEG B-END REPLACEMENT NEW-POS)' to move subtree in DIRECTION.
ORIG is original point; LOWER..UPPER is the active buffer restriction."
  (save-restriction
    (widen)
    (let* ((headings (vconcat (djot--headings t)))
           (n (length headings)))
      (pcase-let* ((`(,first-idx ,second-idx ,second-end-idx)
                    (djot--subtree-swap-indices
                     headings (djot--point-probe) direction))
                   (a (aref headings first-idx))
                   (b (aref headings second-idx))
                   (a-beg (djot--heading-block-beg a))
                   (b-beg (djot--heading-block-beg b))
                   (next-h (and (< second-end-idx n)
                                (aref headings second-end-idx)))
                   (b-end (if next-h
                              (djot--heading-block-beg next-h)
                            (point-max)))
                   (a-parts (djot--split-trailing-blanks
                             (buffer-substring-no-properties a-beg b-beg)))
                   (b-parts (djot--split-trailing-blanks
                             (buffer-substring-no-properties b-beg b-end)))
                   (a-body (car a-parts))
                   (b-body (car b-parts))
                   (lead (djot--subtree-leading-gap a-beg b))
                   (sep (concat (cdr a-parts)
                                (djot--extra-heading-gap
                                 (+ b-beg (length b-body))
                                 (cdr a-parts) a)))
                   (tail (concat (cdr b-parts)
                                 (djot--extra-heading-gap
                                  (+ a-beg (length a-body))
                                  (cdr b-parts) next-h)))
                   (moved-len (length (if (< direction 0) b-body a-body)))
                   (rel (min moved-len
                             (- orig (if (< direction 0) b-beg a-beg))))
                   (new-pos (+ a-beg (length lead) rel
                               (if (< direction 0) 0
                                 (+ (length b-body) (length sep))))))
        (unless (and (<= lower a-beg) (<= b-end upper))
          (user-error "Subtree extends outside the restriction"))
        (list a-beg b-end
              (concat lead b-body sep a-body tail) new-pos)))))

(defun djot--move-subtree (direction)
  "Move the current Djot section subtree in DIRECTION (-1 up, 1 down)."
  (barf-if-buffer-read-only)
  (save-match-data
    (pcase-let* ((`(,a-beg ,b-end ,replacement ,new-pos)
                  (djot--subtree-swap-plan
                   direction (point) (point-min) (point-max)))
                 (end-marker (copy-marker b-end t)))
      (unwind-protect
          (progn
            (atomic-change-group
              (save-excursion
                (goto-char a-beg)
                (delete-region a-beg b-end)
                (insert replacement)))
            (djot--outline-clear a-beg end-marker)
            (djot--fold-clear a-beg end-marker)
            (setq djot--fold-global-state nil)
            (goto-char new-pos)
            (djot--imenu-refresh-if-active))
        (set-marker end-marker nil)))))

(defun djot-move-subtree-up ()
  "Move the current Djot section subtree above its previous sibling."
  (interactive "*")
  (djot--move-subtree -1))

(defun djot-move-subtree-down ()
  "Move the current Djot section subtree below its next sibling."
  (interactive "*")
  (djot--move-subtree 1))

;;;; Heading motion, goto and subtree selection

(defun djot--heading-visible-p (pos)
  "Return non-nil if the Djot heading starting at POS is not folded."
  (not (invisible-p pos)))

(defun djot--heading-line-beg (heading)
  "Return the line-beginning position of HEADING's first hash."
  (save-excursion
    (goto-char (cadr heading))
    (line-beginning-position)))

(defun djot--heading-index-at (headings pos)
  "Return the index in HEADINGS of the section covering POS, or nil."
  (let ((lo 0)
        (hi (length headings)))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (<= (cadr (aref headings mid)) pos)
            (setq lo (1+ mid))
          (setq hi mid))))
    (cond
     ((and (< lo (length headings))
           (<= (djot--heading-block-beg (aref headings lo)) pos))
      lo)
     ((> lo 0) (1- lo)))))

(defun djot--subtree-bounds (&optional pos)
  "Return `(BEG END HEADING HEADINGS IDX END-IDX)' for subtree at POS, or nil."
  (let* ((headings (djot--fold-visible-headings))
         (idx (djot--heading-index-at headings (or pos (point)))))
    (when idx
      (let* ((n (length headings))
             (heading (aref headings idx))
             (beg (max (point-min) (djot--heading-block-beg heading)))
             (end-idx (djot--fold-subtree-end-idx headings idx))
             (end (if (< end-idx n)
                      (min (point-max)
                           (djot--heading-block-beg (aref headings end-idx)))
                    (point-max))))
        (list beg end heading headings idx end-idx)))))

(defun djot--move-visible-heading (direction count)
  "Move COUNT visible Djot headings in DIRECTION (-1 backward, 1 forward)."
  (when (> count 0)
    (let* ((headings (djot--fold-visible-headings))
           (n (length headings))
           (bound (if (> direction 0)
                      (line-end-position)
                    (line-beginning-position)))
           (i (if (> direction 0) 0 (1- n)))
           (rem count)
           target)
      (while (and (<= 0 i) (< i n) (> rem 0))
        (let* ((h (aref headings i))
               (hbeg (cadr h)))
          (when (and (if (> direction 0) (> hbeg bound) (< hbeg bound))
                     (djot--heading-visible-p hbeg))
            (setq target h
                  rem (1- rem))))
        (setq i (+ i direction)))
      (if target
          (goto-char (djot--heading-line-beg target))
        (message (if (> direction 0)
                     "No next visible Djot heading"
                   "No previous visible Djot heading"))))))

(defun djot-next-visible-heading (&optional arg)
  "Move forward ARG visible Djot section headings."
  (interactive "p")
  (let ((count (or arg 1)))
    (if (< count 0)
        (djot--move-visible-heading -1 (- count))
      (djot--move-visible-heading 1 count))))

(defun djot-previous-visible-heading (&optional arg)
  "Move backward ARG visible Djot section headings."
  (interactive "p")
  (let ((count (or arg 1)))
    (if (< count 0)
        (djot--move-visible-heading 1 (- count))
      (djot--move-visible-heading -1 count))))

(defun djot--move-heading-same-level (direction count)
  "Move COUNT sibling headings in DIRECTION (-1 backward, 1 forward)."
  (let* ((headings (djot--fold-visible-headings))
         (idx (djot--heading-index-at headings (point))))
    (unless idx
      (user-error "Before first Djot section heading"))
    (let* ((level (car (aref headings idx)))
           (n (length headings))
           (i (+ idx direction))
           (rem count)
           target)
      (while (and (<= 0 i) (< i n) (> rem 0))
        (let* ((h (aref headings i))
               (lvl (car h)))
          (cond
           ((< lvl level) (setq i (if (< direction 0) -1 n)))
           ((and (= lvl level) (djot--heading-visible-p (cadr h)))
            (setq target h
                  rem (1- rem)
                  i (+ i direction)))
           (t (setq i (+ i direction))))))
      (when target
        (goto-char (djot--heading-line-beg target)))
      (when (> rem 0)
        (user-error (if (< direction 0)
                        "No previous same-level Djot heading"
                      "No following same-level Djot heading"))))))

(defun djot-forward-heading-same-level (&optional arg)
  "Move forward ARG sibling Djot headings at the same level."
  (interactive "p")
  (let ((count (or arg 1)))
    (cond
     ((< count 0) (djot--move-heading-same-level -1 (- count)))
     ((> count 0) (djot--move-heading-same-level 1 count)))))

(defun djot-backward-heading-same-level (&optional arg)
  "Move backward ARG sibling Djot headings at the same level."
  (interactive "p")
  (let ((count (or arg 1)))
    (cond
     ((< count 0) (djot--move-heading-same-level 1 (- count)))
     ((> count 0) (djot--move-heading-same-level -1 count)))))

(defun djot-up-heading (&optional arg)
  "Move up ARG parent Djot section heading levels."
  (interactive "p")
  (let ((count (or arg 1)))
    (when (> count 0)
      (let* ((headings (djot--fold-visible-headings))
             (idx (djot--heading-index-at headings (point))))
        (unless idx
          (user-error "Before first Djot section heading"))
        (let ((cur idx)
              (rem count)
              moved)
          (while (> rem 0)
            (let ((level (car (aref headings cur)))
                  (p (1- cur))
                  found)
              (while (and (>= p 0) (not found))
                (if (< (car (aref headings p)) level)
                    (setq found p)
                  (setq p (1- p))))
              (if found
                  (setq cur found
                        moved t
                        rem (1- rem))
                (setq rem 0))))
          (unless moved
            (user-error "Already at top-level Djot heading"))
          (goto-char (djot--heading-line-beg (aref headings cur)))
          (djot--fold-reveal-point))))))

(defun djot--goto-candidates ()
  "Return an alist of `(LABEL . POS)' breadcrumb candidates for `djot-goto'."
  (let ((headings (djot--fold-visible-headings))
        (seen (make-hash-table :test #'equal))
        stack
        result)
    (dotimes (i (length headings))
      (let* ((h (aref headings i))
             (level (car h))
             (title (string-trim (nth 2 h)))
             (pos (djot--heading-line-beg h)))
        (when (string-empty-p title) (setq title "(untitled)"))
        (while (and stack (>= (caar stack) level))
          (pop stack))
        (push (cons level title) stack)
        (let* ((base (concat (make-string level ?#) " "
                             (mapconcat #'cdr (reverse stack) " > ")))
               (label base)
               (n (gethash base seen 1)))
          (while (gethash label seen)
            (setq n (1+ n)
                  label (format "%s (%d)" base n)))
          (puthash label 1 seen)
          (puthash base n seen)
          (push (cons label pos) result))))
    (nreverse result)))

(defun djot-goto ()
  "Jump interactively to a Djot section heading with breadcrumb completion."
  (interactive)
  (let ((candidates (djot--goto-candidates)))
    (unless candidates
      (user-error "No Djot section headings in buffer"))
    (let* ((choice (completing-read "Jump to heading: " candidates nil t))
           (pos (cdr (assoc choice candidates))))
      (when pos
        (xref-push-marker-stack)
        (goto-char pos)
        (djot--fold-reveal-point)))))

(defun djot-narrow-to-subtree ()
  "Restrict editing to the Djot section subtree at point.
Use \\[widen] to restore access to the whole buffer."
  (interactive)
  (let ((bounds (djot--subtree-bounds)))
    (unless bounds
      (user-error "Before first Djot section heading"))
    (narrow-to-region (nth 0 bounds) (nth 1 bounds))))

(defun djot-mark-subtree ()
  "Select the Djot section subtree at point, including leading attributes."
  (interactive)
  (let ((bounds (djot--subtree-bounds)))
    (unless bounds
      (user-error "Before first Djot section heading"))
    (goto-char (nth 0 bounds))
    (push-mark (nth 1 bounds) nil t)))

(defun djot--heading-gap-after (trail end &optional nl)
  "Return extra trailing line breaks needed for TRAIL before END.
Use NL as the line-ending string, defaulting to \"\\n\"."
  (let ((eol (or nl "\n")))
    (cond
     ((>= end (save-restriction (widen) (point-max))) "")
     ((string-match-p "\n.*\n" trail) "")
     ((string-search "\n" trail) eol)
     (t (concat eol eol)))))

(defun djot--fold-prepare-insert (ins-beg ins-end limit)
  "Keep folds within LIMIT closed while exposing INS-BEG..INS-END."
  (let ((outline-p (bound-and-true-p outline-minor-mode))
        lo hi)
    (dolist (ov (overlays-in ins-beg (min (point-max) (1+ ins-end))))
      (cond
       ((overlay-get ov 'djot-fold)
        (let ((s (overlay-start ov))
              (e (overlay-end ov)))
          (if (and (<= e limit) (< s ins-beg))
              (move-overlay ov s ins-beg)
            (delete-overlay ov))))
       ((and outline-p
             (overlay-buffer ov)
             (eq (overlay-get ov 'invisible) 'outline))
        (let* ((s (overlay-start ov))
               (e (overlay-end ov))
               (from (if (and (<= e limit) (< s ins-beg)) ins-beg s)))
          (setq lo (if lo (min lo from) from)
                hi (if hi (max hi e) e))))))
    (when lo
      (save-match-data
        (save-restriction
          (widen)
          (outline-flag-region lo hi nil))))))

(defun djot--insert-heading-indent (content-end nl level indent)
  "Validate heading insertion at CONTENT-END after NL and return indent.
Fall back to column 0 when INDENT would nest the LEVEL heading inside a
preceding block, and signal a user error inside an unclosed block."
  (save-restriction
    (widen)
    (let ((probe (save-excursion
                   (goto-char content-end)
                   (skip-chars-backward " \t\r\n")
                   (and (> (point) (point-min)) (1- (point))))))
      (if (not probe)
          indent
        (let* ((block (save-excursion
                        (goto-char probe)
                        (djot-block-at-point)))
               (type (plist-get block :type)))
          (if (memq type '(paragraph caption attributes comment nil))
              indent
            (let* ((left (buffer-substring-no-properties
                          (plist-get block :beg) content-end))
                   (sep (concat nl nl))
                   (hashes (concat (make-string level ?#) " ")))
              (cond
               ((djot--separate-heading-p
                 left sep (concat indent hashes))
                indent)
               ((and (not (string-empty-p indent))
                     (djot--separate-heading-p left sep hashes))
                "")
               (t (user-error
                   "Cannot insert heading inside an unclosed block"))))))))))

(defun djot--insert-heading-at (content-end limit prefix extra)
  "Insert heading PREFIX and optional EXTRA at CONTENT-END within LIMIT."
  (let (ins-end target)
    (atomic-change-group
      (save-excursion
        (goto-char content-end)
        (insert prefix)
        (setq target (point))
        (unless (string-empty-p extra)
          (insert extra))
        (setq ins-end (point))))
    (djot--fold-prepare-insert
     content-end ins-end (+ limit (- ins-end content-end)))
    (setq djot--fold-global-state nil)
    (goto-char target)))

(defun djot-insert-heading-respect-content ()
  "Insert a sibling Djot heading at the end of the current section subtree."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (let* ((lower (point-min))
           (upper (point-max))
           (probe (if (and (> (point) lower) (= (point) upper))
                      (1- (point))
                    (point)))
           (all (save-restriction (widen) (vconcat (djot--headings t))))
           (n (length all))
           (idx (save-restriction (widen) (djot--heading-index-at all probe))))
      (if idx
          (let* ((heading (aref all idx))
                 (block-beg (djot--heading-block-beg heading))
                 (end-idx (djot--fold-subtree-end-idx all idx))
                 (end (if (< end-idx n)
                          (djot--heading-block-beg (aref all end-idx))
                        (save-restriction (widen) (point-max))))
                 (hbeg (cadr heading))
                 (level (car heading)))
            (unless (and (<= lower block-beg) (<= end upper))
              (user-error "Subtree extends outside the restriction"))
            (let* ((nl (djot--line-ending-at hbeg))
                   (raw-indent (save-excursion
                                 (goto-char hbeg)
                                 (buffer-substring-no-properties
                                  (max lower (pos-bol)) hbeg)))
                   (content-end (djot--fold-trim-end hbeg end t))
                   (indent (djot--insert-heading-indent
                            content-end nl level raw-indent))
                   (trail (buffer-substring-no-properties content-end end))
                   (extra (djot--heading-gap-after trail end nl))
                   (prefix (concat nl nl indent (make-string level ?#) " ")))
              (djot--insert-heading-at content-end end prefix extra)))
        (let ((limit (if (> n 0)
                         (djot--heading-block-beg (aref all 0))
                       (save-restriction (widen) (point-max)))))
          (unless (<= limit upper)
            (user-error "Preamble extends outside the restriction"))
          (let* ((nl (djot--line-ending-at lower))
                 (content-end (djot--fold-trim-end lower limit t))
                 (empty (= content-end lower))
                 (trail (buffer-substring-no-properties content-end limit))
                 (after (djot--heading-gap-after trail limit nl))
                 (prefix (if empty "# " (concat nl nl "# "))))
            (unless empty
              (djot--insert-heading-indent content-end nl 1 ""))
            (djot--insert-heading-at content-end limit prefix after)))))))

(defun djot--insert-sibling-heading ()
  "Insert a sibling heading below the current heading or folded subtree."
  (save-match-data
    (let* ((pos (djot--point-probe))
           (lower (point-min))
           (upper (point-max))
           (heading
            (save-restriction
              (widen)
              (let ((rest (djot--headings t)) found)
                (while (and rest (not found))
                  (let ((h (pop rest)))
                    (when (and (< pos (nth 3 h))
                               (<= (djot--heading-block-beg h) pos))
                      (setq found h))))
                found))))
      (unless heading
        (user-error "Point is not on a Djot heading or list item"))
      (let* ((hbeg (cadr heading))
             (hend-raw (nth 3 heading))
             (level (car heading))
             (info (save-restriction
                     (widen)
                     (save-excursion
                       (goto-char hbeg)
                       (list (buffer-substring-no-properties
                              (max lower (pos-bol)) hbeg)
                             (line-end-position)
                             (djot--fold-trim-end hbeg hend-raw)))))
             (indent (nth 0 info))
             (first-eol (nth 1 info))
             (hend (nth 2 info)))
        (unless (<= lower hbeg hend upper)
          (user-error "Heading extends outside the restriction"))
        (if (or (djot--fold-at-eol first-eol 'heading)
                (djot--outline-at-eol first-eol))
            (djot-insert-heading-respect-content)
          (let* ((nl (save-restriction (widen) (djot--line-ending-at hbeg)))
                 (extra (save-restriction
                          (widen)
                          (save-excursion
                            (goto-char hend)
                            (skip-chars-forward " \t\r\n")
                            (djot--heading-gap-after
                             (buffer-substring-no-properties hend (point))
                             (point) nl))))
                 (prefix (concat nl nl indent (make-string level ?#) " "))
                 (target nil))
            (atomic-change-group
              (save-excursion
                (goto-char hend)
                (insert prefix)
                (setq target (point))
                (unless (string-empty-p extra)
                  (insert extra))))
            (goto-char target)
            (djot--fold-reveal-point hend)))))))

;;;; Outline lifecycle

(defun djot--outline-setup ()
  "Install buffer-local Imenu, Outline, breadcrumb and folding settings."
  (add-to-invisibility-spec '(djot-fold . t))
  (setq-local imenu-create-index-function #'djot--imenu-index)
  (setq-local imenu-auto-rescan t)
  (add-hook 'imenu-after-jump-hook #'djot--fold-reveal-point nil t)
  (setq-local add-log-current-defun-function #'djot--current-heading-path)
  (add-hook 'which-func-functions #'djot--current-heading-path nil t)
  (setq-local outline-search-function #'djot--outline-search)
  (setq-local outline-level #'djot--outline-level))

(defun djot--outline-detach-clone ()
  "Detach outline caches and Imenu markers in a cloned indirect buffer."
  (when (eq imenu-create-index-function #'djot--imenu-index)
    (djot--imenu-cleanup))
  (setq djot--outline-index nil
        djot--fold-target-memo nil
        imenu--index-alist nil))

(defun djot--outline-cleanup ()
  "Release buffer-local outline hooks, Imenu markers and folding state."
  (remove-hook 'imenu-after-jump-hook #'djot--fold-reveal-point t)
  (remove-hook 'which-func-functions #'djot--current-heading-path t)
  (when (eq imenu-create-index-function #'djot--imenu-index)
    (djot--imenu-cleanup)
    (setq imenu--index-alist nil))
  (setq djot--outline-index nil
        djot--fold-target-memo nil
        djot--fold-global-state nil)
  (save-restriction
    (widen)
    (djot--fold-clear (point-min) (point-max)))
  (djot--remove-invisibility-spec '(djot-fold . t)))

(provide 'djot-mode-outline)
;;; djot-mode-outline.el ends here
