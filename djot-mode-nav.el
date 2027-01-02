;;; djot-mode-nav.el --- Djot links, Xref and lint -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Layer 2 link resolution, `xref' backend, Eldoc hints, completion
;; at point and reference integrity diagnostics for `djot-mode'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot-mode-base)
(require 'djot-mode-outline)
(require 'xref)

;;;; Link resolution and navigation

(cl-defstruct (djot--defs (:type vector) (:copier nil)
                          (:constructor djot--make-defs
                           (owner tick ctx locations
                            &optional cache-ctx blocks def-gen anchors
                            with-anchors)))
  "Cached widened-buffer definitions for OWNER at character TICK."
  owner tick ctx locations all links cache-ctx blocks def-gen anchors
  with-anchors)

(defvar-local djot--defs-cache nil
  "Cached `djot--defs' snapshot for the current buffer modification tick.")

(defsubst djot--inline-span-contains-p (smap text beg end pos)
  "Return non-nil if mapped inline span BEG..END in TEXT via SMAP covers POS."
  (when-let* ((a (and (< beg end) (djot--slice-map-pos smap beg)))
              ((<= a pos))
              (b (djot--slice-map-end smap text end)))
    (< pos b)))

(defun djot--autolink-trailing-attrs (text end &optional pairs)
  "Return trailing `(ATTRS . AFTER)' after an autolink at END in TEXT.
Honor PAIRS (`direct' to parse at END without scanning TEXT, or a
`djot--inline-pairs' table) when an earlier `{' may suppress
attributes via a failed-attribute replay range."
  (when (and (< end (length text)) (eq (aref text end) ?{))
    (save-match-data
      (let* ((case-fold-search nil)
             (entry (if (or (eq pairs 'direct)
                            (and (null pairs)
                                 (eq (string-search "{" text) end)))
                        (djot--parse-consecutive-attrs
                         text end (length text))
                      (gethash end (or pairs
                                       (djot--inline-pairs
                                        text 0 (length text)))))))
        (when (and (consp entry) (car entry))
          entry)))))

(defun djot--inline-hit-end (type text beg end)
  "Return logical hit end for TYPE in TEXT[BEG..END).
Include valid trailing attributes attached to an autolink."
  (or (and (eq type 'link) (< beg end) (eq (aref text beg) ?<)
           (cdr (djot--autolink-trailing-attrs text end)))
      end))

(defun djot--link-extract-suffix (type text beg end from to &optional pairs)
  "Parse destination syntax for TYPE link in TEXT[BEG..END) (label FROM..TO).
Return `(inline URL ATTRS)', `(reference TARGET-OR-NIL ATTRS)', or nil.
Inline targets honor an explicit lowercase `href' or `src' attribute.
Optional PAIRS supplies precomputed inline pairing data for TEXT."
  (save-match-data
    (let ((case-fold-search nil))
      (if (eq (aref text beg) ?<)
          (let* ((raw (substring text from to))
                 (url (if (string-search ":" raw) raw (concat "mailto:" raw)))
                 (attrs (car (djot--autolink-trailing-attrs text end pairs)))
                 (over (assoc "href" attrs)))
            (list 'inline (if over (cdr over) url) attrs))
        (let* ((image (eq type 'image))
               (pairs (djot--inline-pairs text beg end))
               (suffix (djot--label-suffix text (1+ to) end pairs image)))
          (when (and suffix (= (djot--suffix-resume suffix) end))
            (let* ((kind (djot--suffix-kind suffix))
                   (attrs (djot--suffix-attrs suffix))
                   (raw (djot--suffix-target suffix))
                   (key (if image "src" "href"))
                   (over (assoc key attrs))
                   (target (if (eq kind 'inline)
                               (if over (cdr over) raw)
                             raw)))
              (list kind target attrs))))))))

(defun djot--navigation-target (ctx locations type text beg end from to)
  "Resolve TYPE link at TEXT[BEG..END) (label FROM..TO) via CTX and LOCATIONS.
Only the occurrence at point needs its suffix and implicit label read."
  (if (eq type 'footnote-ref)
      (djot--navigation-lookup locations (djot--ctx-footnotes ctx)
                               (djot--normalize-ref (substring text from to)))
    (pcase (djot--link-extract-suffix type text beg end from to)
      (`(inline ,target ,_) target)
      (`(reference ,target ,attrs)
       (let* ((label (or target (djot--heading-id-text
                                 (substring text from to) ctx)))
              (key (djot--normalize-ref label))
              (links (djot--ctx-links ctx))
              (entry (and (not (string-empty-p key)) (gethash key links)))
              (attr-key (if (eq type 'image) "src" "href")))
         (if entry
             (or (djot--navigation-lookup locations links key)
                 (cdr (assoc attr-key attrs))
                 (cdr (assoc attr-key (cdr entry)))
                 (car entry))
           (cdr (assoc attr-key attrs))))))))

(defun djot--build-def-anchors (locations blocks)
  "Index integer definition positions in LOCATIONS relative to BLOCKS.
Return a vector of `[POSITIONS KEY SLOT REL]', or nil if any position
lies outside BLOCKS."
  (let ((ok t)
        anchors)
    (maphash
     (lambda (_table positions)
       (when ok
         (maphash
          (lambda (key pos)
            (when (and ok (integerp pos))
              (if-let* ((hit (djot--edit-locate blocks (1+ pos)))
                        (slot (car hit))
                        (blk (aref blocks slot))
                        (bbeg (+ (cdr hit) (djot--block-beg blk)))
                        (bend (+ (cdr hit) (djot--block-end blk)))
                        ((and (<= bbeg pos) (< pos bend))))
                  (push (vector positions key slot (- pos bbeg)) anchors)
                (setq ok nil))))
          positions)))
     locations)
    (and ok (vconcat anchors))))

(defun djot--relocate-defs (snap blocks tick)
  "Shift SNAP's definition positions to current BLOCKS offsets at TICK."
  (let* ((n (length blocks))
         (offsets (make-vector n 0))
         (anchors (djot--defs-anchors snap)))
    (djot--edit-expand-offsets blocks offsets 0 n 0)
    (dotimes (i (length anchors))
      (let* ((a (aref anchors i))
             (slot (aref a 2))
             (blk (aref blocks slot)))
        (puthash (aref a 1)
                 (+ (aref offsets slot) (djot--block-beg blk) (aref a 3))
                 (aref a 0))))
    (setf (djot--defs-tick snap) tick
          (djot--defs-all snap) nil
          (djot--defs-links snap) nil)
    snap))

(defun djot--defs-snapshot (&optional force-anchors)
  "Return cached `djot--defs' snapshot for the widened buffer at this tick.
When FORCE-ANCHORS is non-nil, ensure non-heading/footnote anchors exist."
  (let ((tick (buffer-chars-modified-tick))
        (snap djot--defs-cache))
    (cond
     ((and snap
           (eq (djot--defs-owner snap) (current-buffer))
           (eql (djot--defs-tick snap) tick)
           (or (not force-anchors) (djot--defs-with-anchors snap)))
      snap)
     ((and (not force-anchors)
           djot-incremental-mode
           snap
           (eq (djot--defs-owner snap) (current-buffer))
           (vectorp (djot--defs-anchors snap))
           (save-restriction
             (widen)
             (and (not (djot--buffer-has-explicit-id-p))
                  (progn
                    (let ((case-fold-search nil))
                      (djot--edit-refresh))
                    (let ((cache djot--edit-cache))
                      (and cache
                           (eq (djot--cache-owner cache) (current-buffer))
                           (eq (djot--cache-context cache)
                               (djot--defs-cache-ctx snap))
                           (eq (djot--cache-blocks cache)
                               (djot--defs-blocks snap))
                           (eql (djot--cache-def-gen cache)
                                (djot--defs-def-gen snap))))))))
      (djot--relocate-defs snap (djot--defs-blocks snap) tick))
     (t
      ;; Keep the renderer's first-reference order for heading IDs.
      (let* ((explicit-ids (and (or force-anchors
                                    (djot--buffer-has-explicit-id-p))
                                t))
             (locations (make-hash-table :test #'eq))
             (ctx (djot--scan-document
                   :anchors (and explicit-ids locations)
                   :force-anchors explicit-ids
                   :on-def (lambda (table key source offset)
                             (djot--navigation-record
                              locations table key source offset))))
             cache blocks anchors)
        (setf (djot--ctx-observer ctx) nil)
        (when (and djot-incremental-mode (not explicit-ids))
          (save-restriction
            (widen)
            (let ((case-fold-search nil))
              (djot--edit-refresh))
            (setq cache djot--edit-cache)
            (when (and cache (eq (djot--cache-owner cache) (current-buffer)))
              (setq blocks (djot--cache-blocks cache)
                    anchors (djot--build-def-anchors locations blocks)))))
        (setq djot--defs-cache
              (djot--make-defs
               (current-buffer) tick ctx locations
               (and anchors (djot--cache-context cache))
               (and anchors blocks)
               (and anchors (djot--cache-def-gen cache))
               anchors explicit-ids)))))))

(defun djot--defs-snapshot-with-anchors ()
  "Return `djot--defs-snapshot', enabling anchor scan if footnotes exist."
  (djot--defs-snapshot (and (djot--buffer-has-footnote-ref-p) t)))

(defun djot--resolve-navigation-target (target locations &optional no-anchor)
  "Finalize raw navigation TARGET against heading LOCATIONS.
When NO-ANCHOR is non-nil (for images), return nil on `#fragment' targets."
  (cond
   ((integerp target) target)
   ((or (null target) (string-empty-p target)) nil)
   ((string-prefix-p "#" target)
    (unless no-anchor
      (djot--anchor-lookup locations (substring target 1))))
   (t (substring-no-properties target))))

(defun djot--link-local-target (type text beg end from to)
  "Resolve self-contained link TYPE in TEXT[BEG..END) (label FROM..TO).
Return a destination string, `fallback' when document-wide tables are
needed, or `none'."
  (if (eq type 'footnote-ref)
      'fallback
    (pcase (djot--link-extract-suffix type text beg end from to)
      (`(inline ,target ,_)
       (cond
        ((or (null target) (string-empty-p target)) 'none)
        ((string-prefix-p "#" target) (if (eq type 'image) 'none 'fallback))
        (t (substring-no-properties target))))
      (`(reference ,_ ,_) 'fallback)
      (_ 'none))))

(defun djot--prune-shadowed-local-notes (beg end local-ctx local-locs)
  "Remove shadowed footnote bodies from LOCAL-CTX in block BEG..END.
LOCAL-LOCS holds local note offsets.  Return non-nil when local note
bodies match the document-wide winners, or nil if an earlier shadowed
definition inside the same block actually won globally."
  (let* ((local-notes (djot--ctx-footnotes local-ctx))
         (snap (djot--defs-snapshot))
         (doc-notes (djot--ctx-footnotes (djot--defs-ctx snap)))
         (doc-locs (djot--defs-locations snap))
         (base (1- beg))
         (ok t)
         drop)
    (maphash
     (lambda (key _body)
       (when ok
         (let ((lpos (and local-locs
                          (djot--navigation-lookup
                           local-locs local-notes key)))
               (dpos (djot--navigation-lookup doc-locs doc-notes key)))
           (unless (and lpos dpos (= (+ base lpos) dpos))
             (if (and dpos (<= beg dpos) (< dpos end))
                 (setq ok nil)
               (push key drop))))))
     local-notes)
    (when ok
      (dolist (key drop)
        (remhash key local-notes)))
    ok))

(defun djot--block-inline-at-pos (pos &optional in-note)
  "Locate innermost link, image or footnote-ref at 0-based widened POS.
When IN-NOTE is `outside', skip footnote definition bodies in the block.
Return `(TYPE TEXT BEG END FROM TO)', `none', or `fallback'."
  (let* ((block (save-excursion
                  (goto-char (1+ pos))
                  (djot-block-at-point)))
         (btype (plist-get block :type)))
    (if (or (null block)
            (memq btype '(code-block raw-block thematic-break
                          link-definition caption attributes comment)))
        'none
      (let* ((beg (plist-get block :beg))
             (end (plist-get block :end))
             (local-pos (- pos (1- beg)))
             (local-locs nil)
             (hit nil)
             (on-inline
              (lambda (type text smap b e from to)
                ;; Outer labels are reported before their children.
                (when (and (memq type '(link image footnote-ref))
                           (djot--inline-span-contains-p
                            smap text b (djot--inline-hit-end type text b e)
                            local-pos))
                  (setq hit (list type text b e from to)))))
             (on-def
              (unless (eq in-note 'outside)
                (lambda (table key source offset)
                  (unless (eq table 'heading)
                    (unless local-locs
                      (setq local-locs (make-hash-table :test #'eq)))
                    (djot--navigation-record
                     local-locs table key source offset)))))
             (obs (djot--make-observer nil on-inline on-def nil))
             (parser (djot--edit-parser beg end obs))
             (local-ctx (djot-parser--ctx parser))
             (notes (djot--ctx-footnotes local-ctx))
             (has-notes (if (eq in-note 'outside)
                            (progn (clrhash notes) nil)
                          (> (hash-table-count notes) 0))))
        (if (and has-notes
                 (not (djot--prune-shadowed-local-notes
                       beg end local-ctx local-locs)))
            'fallback
          (while (djot-parser-next parser))
          (when (and (null hit) has-notes
                     (> (hash-table-count notes) 0))
            (djot--navigation-unused-notes
             parser (djot--make-observer nil on-inline nil nil)))
          (or hit 'none))))))

(defsubst djot--fn-anchor-name-p (name)
  "Return non-nil if NAME is an auto-generated `#fn<N>' or `#fnref<N>' ID."
  (and (stringp name)
       (let ((case-fold-search nil))
         (string-match-p "\\`fn\\(?:ref\\)?[0-9]+\\'" name))))

(defsubst djot--raw-fn-anchor-p (target)
  "Return non-nil if raw TARGET is an auto-generated `#fn<N>' or `#fnref<N>'."
  (and (stringp target)
       (string-prefix-p "#" target)
       (djot--fn-anchor-name-p (djot--decode-link (substring target 1)))))

(defun djot--link-scan-full (pos &optional force-anchors)
  "Resolve the link at 0-based POS via a full parse.
When FORCE-ANCHORS is non-nil, record footnote anchors on demand."
  (let* ((locations (make-hash-table :test #'eq))
         ctx
         hit-type
         (target 'unset)
         (on-inline
          (lambda (type text smap beg end from to)
            ;; Outer labels are reported before their children.
            (when (and (memq type '(link image footnote-ref))
                       (djot--inline-span-contains-p
                        smap text beg (djot--inline-hit-end type text beg end)
                        pos))
              (setq hit-type type
                    target (djot--navigation-target
                            ctx locations type text beg end from to))))))
    ;; Keep the renderer's first-reference order for heading IDs.
    (djot--scan-document
     :init-ctx (lambda (c) (setq ctx c))
     :anchors locations
     :force-anchors force-anchors
     :on-def (lambda (table key source offset)
               (djot--navigation-record locations table key source offset))
     :on-inline on-inline
     :unused-notes (lambda () (eq target 'unset))
     :unused-observer (djot--make-observer nil on-inline nil nil))
    (unless (eq target 'unset)
      (let ((no-anchor (eq hit-type 'image)))
        (or (djot--resolve-navigation-target target locations no-anchor)
            (when (and (not no-anchor) (not force-anchors)
                       (djot--raw-fn-anchor-p target))
              (djot--link-scan-full pos t)))))))

(defun djot--link-at-point (&optional fragment)
  "Return an absolute destination position or URL for the link at point.
With FRAGMENT, locate that heading ID instead of reading a link."
  (let ((probe (djot--point-probe)))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (let ((case-fold-search nil))
            (if fragment
                (let* ((snap (djot--defs-snapshot))
                       (pos (djot--navigation-lookup
                             (djot--defs-locations snap) 'heading fragment)))
                  (if (or pos
                          (djot--defs-with-anchors snap)
                          (not (djot--fn-anchor-name-p fragment)))
                      pos
                    (djot--navigation-lookup
                     (djot--defs-locations (djot--defs-snapshot t))
                     'heading fragment)))
              (goto-char probe)
              (when (and (eobp) (not (bolp))) (backward-char))
              (let ((pos (1- (point))))
                (if (not djot-incremental-mode)
                    (djot--link-scan-full pos)
                  (pcase (djot--block-inline-at-pos pos)
                    ('none nil)
                    ('fallback (djot--link-scan-full pos))
                    (`(,type ,text ,b ,e ,from ,to)
                     (let ((local (djot--link-local-target
                                   type text b e from to)))
                       (cond
                        ((eq local 'none) nil)
                        ((stringp local) local)
                        (t
                         (let* ((snap (djot--defs-snapshot))
                                (locs (djot--defs-locations snap))
                                (no-anchor (eq type 'image))
                                (raw (djot--navigation-target
                                      (djot--defs-ctx snap) locs
                                      type text b e from to)))
                           (or (djot--resolve-navigation-target
                                raw locs no-anchor)
                               (when (and (not no-anchor)
                                          (not (djot--defs-with-anchors snap))
                                          (djot--raw-fn-anchor-p raw))
                                 (djot--resolve-navigation-target
                                  raw
                                  (djot--defs-locations
                                   (djot--defs-snapshot t))))))))))))))))))))

(defun djot--visit-link (buffer pos)
  "Visit POS in BUFFER, saving the origin in the standard xref history."
  (xref-push-marker-stack)
  (unless (eq buffer (current-buffer)) (switch-to-buffer buffer))
  (when pos
    (unless (<= (point-min) pos (point-max)) (widen))
    (goto-char pos)
    (djot--fold-reveal-point pos)))

(defun djot--follow-file (target)
  "Visit local file TARGET, optionally jumping to a Djot heading fragment."
  (pcase-let* ((parsed (djot--parse-local-target target))
               (`(,file ,path ,fragment) parsed))
    (unless (and file
                 (not (file-remote-p file))
                 (file-regular-p file)
                 (file-readable-p file))
      (user-error "No readable local file: %s"
                  (if (and path (not (djot--raw-or-control-p path)))
                      path
                    target)))
    (let* ((existing (find-buffer-visiting file))
           (buffer (or existing (find-file-noselect file)))
           ok pos)
      (unwind-protect
          (progn
            (setq pos (when fragment
                        (with-current-buffer buffer
                          (and (derived-mode-p 'djot-mode)
                               (djot--link-at-point fragment)))))
            (when (and fragment (not pos))
              (user-error "No Djot anchor with ID %s" fragment))
            (setq ok t)
            (djot--visit-link buffer pos))
        (when (and (not ok) (not existing) (buffer-live-p buffer))
          (kill-buffer buffer))))))

(defun djot-follow-link ()
  "Follow the innermost Djot link, image or footnote at point.
Jump to a reference definition or heading, visit a local file, or
open a web or mail link with `browse-url'.  Use \\[xref-go-back] to
return after a jump.  Widen if the destination is outside narrowing."
  (interactive)
  (save-match-data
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
       (t (djot--follow-file target))))))

;;;; Xref backend

(defun djot--build-definitions-table (ctx locations links-only)
  "Build a definitions hash table from CTX and LOCATIONS.
With LINKS-ONLY, include only link labels and implicit heading aliases."
  (let ((defs (make-hash-table :test #'equal))
        (links-map (gethash (djot--ctx-links ctx) locations))
        (heads (gethash 'heading locations)))
    ;; Record heading aliases first so explicit link defs win on ties.
    (when heads
      (maphash (lambda (k entry)
                 (let ((url (car entry)))
                   (when (and (stringp url) (string-prefix-p "#" url))
                     (when-let* ((pos (gethash (substring url 1) heads)))
                       (puthash k pos defs)))))
               (djot--ctx-links ctx)))
    (when links-map
      (maphash (lambda (k pos)
                 (when (integerp pos)
                   (let ((key (if (and (not links-only)
                                       (or (string-prefix-p "#" k)
                                           (and (string-prefix-p "[^" k)
                                                (string-suffix-p "]" k))))
                                  (concat "[" k "]")
                                k)))
                     (puthash key pos defs))))
               links-map))
    ;; A reference label such as #A must keep its own definition.
    (unless links-only
      (when-let* ((notes (gethash (djot--ctx-footnotes ctx) locations)))
        (maphash (lambda (k pos)
                   (when (integerp pos)
                     (puthash (concat "[^" k "]") pos defs)))
                 notes))
      (when heads
        (maphash (lambda (k pos)
                   (when (and (integerp pos) (not (string-empty-p k)))
                     (puthash (concat "#" k) pos defs)))
                 heads)))
    defs))

(defun djot--xref-definitions-table (&optional links-only force-anchors)
  "Map definition identifiers to buffer positions.
With LINKS-ONLY, include just link labels and implicit heading aliases.
Otherwise also add footnotes as `[^name]' and heading anchors as `#id'.
When FORCE-ANCHORS is non-nil, ensure footnote anchors are indexed.
Callers must treat the returned hash table as read-only."
  (let ((snap (djot--defs-snapshot force-anchors)))
    (if links-only
        (or (djot--defs-links snap)
            (setf (djot--defs-links snap)
                  (djot--build-definitions-table
                   (djot--defs-ctx snap) (djot--defs-locations snap) t)))
      (or (djot--defs-all snap)
          (setf (djot--defs-all snap)
                (djot--build-definitions-table
                 (djot--defs-ctx snap) (djot--defs-locations snap) nil))))))

(defun djot--format-def-identifier (type key)
  "Format canonical xref identifier string for definition TYPE and KEY."
  (pcase type
    ('heading
     (unless (string-empty-p key)
       (propertize (concat "#" key) 'djot--xref-kind 'anchor)))
    ('footnote-definition (concat "[^" key "]"))
    (_ (propertize key 'djot--xref-kind 'reference))))

(defun djot--definition-at-point (node)
  "Return the canonical xref identifier for definition NODE, or nil.
NODE is a source-path entry of type `link-definition',
`footnote-definition' or `heading'."
  (when-let* ((type (plist-get node :type))
              (target (djot--block-body-beg node)))
    (let* ((snap (djot--defs-snapshot))
           (ctx (djot--defs-ctx snap))
           (locs (djot--defs-locations snap))
           (positions (gethash (pcase type
                                 ('heading 'heading)
                                 ('footnote-definition
                                  (djot--ctx-footnotes ctx))
                                 (_ (djot--ctx-links ctx)))
                               locs))
           found)
      (when positions
        (maphash (lambda (key pos)
                   (when (and (not found) (eql pos target))
                     (setq found (djot--format-def-identifier type key))))
                 positions))
      (unless found
        (djot--scan-document
         :on-def (lambda (table key _source offset)
                   (when (and offset (= (1+ offset) target)
                              (eq (eq table 'heading) (eq type 'heading)))
                     (setq found (djot--format-def-identifier type key))))
         :stop-fn (lambda () found)
         :unused-notes (not (eq type 'heading))))
      found)))

(defun djot--xref-ref-mode (identifier)
  "Return (MODE . WANT) describing a reference search for IDENTIFIER."
  (let ((kind (get-text-property 0 'djot--xref-kind identifier)))
    (cond
     ((eq kind 'reference) (cons 'link identifier))
     ((eq kind 'image-inline) (cons 'url identifier))
     ((and (eq kind 'anchor)
           (string-prefix-p "#" identifier)
           (> (length identifier) 1))
      (cons 'anchor (substring-no-properties identifier 1)))
     ((and (not (eq kind 'inline))
           (string-prefix-p "[^" identifier)
           (string-suffix-p "]" identifier)
           (> (length identifier) 3))
      (cons 'footnote (djot--normalize-ref (substring identifier 2 -1))))
     ((and (string-prefix-p "#" identifier) (> (length identifier) 1))
      (cons 'anchor (djot--decode-link (substring identifier 1))))
     ((eq kind 'inline) (cons 'url identifier))
     ((and (not kind)
           (or (string-prefix-p "[#" identifier)
               (string-prefix-p "[[^" identifier))
           (string-suffix-p "]" identifier)
           (> (length identifier) 2))
      (cons 'link (djot--normalize-ref (substring identifier 1 -1))))
     (t (cons 'link (djot--normalize-ref identifier))))))

(defun djot--xref-event-url (ev)
  "Return the effective link or image destination URL of opener event EV."
  (when (and (eq (car ev) 'start) (memq (cadr ev) '(link image)))
    (let* ((attrs (nth 2 ev))
           (props (nth 3 ev))
           (image (eq (cadr ev) 'image))
           (key (if image "src" "href")))
      (or (cdr (assoc key attrs))
          (plist-get props (if image :src :href))))))

(defun djot--xref-inline-name
    (type text beg end from to ctx &optional pairs doc-links)
  "Read an autolink or reference name from an inline observer callback.
TYPE spans BEG..END of TEXT with label FROM..TO.  CTX supplies the
visible text of a collapsed reference, or nil to skip reference keys.
Optional PAIRS supplies precomputed inline pairing data for TEXT.
Optional DOC-LINKS (or `snapshot') resolves explicit destination
overrides when a reference key has no definition.
Direct URLs and footnotes come from the reference observer."
  (when (memq type '(link image))
    (cond
     ((eq (aref text beg) ?<)
      (pcase-let ((`(,kind ,url ,_)
                   (djot--link-extract-suffix
                    type text beg end from to pairs)))
        (cons kind url)))
     ((and ctx (eq (aref text (1+ to)) ?\[))
      (pcase (djot--link-extract-suffix type text beg end from to)
        (`(reference ,target ,attrs)
         (let* ((label (or target (djot--heading-id-text
                                   (substring text from to) ctx)))
                (key (djot--normalize-ref label))
                (over (cdr (assoc (if (eq type 'image) "src" "href") attrs))))
           (if (and doc-links
                    (stringp over) (not (string-empty-p over))
                    (or (string-empty-p key)
                        (and (not (gethash key (djot--ctx-links ctx)))
                             (let ((table (if (eq doc-links 'snapshot)
                                              (djot--ctx-links
                                               (djot--defs-ctx
                                                (djot--defs-snapshot)))
                                            doc-links)))
                               (not (and table (gethash key table)))))))
               (cons (if (eq type 'image) 'image-inline 'inline)
                     (substring-no-properties over))
             (cons 'reference key)))))))))

(defun djot--xref-references (identifier)
  "Return sorted buffer positions referencing IDENTIFIER in the full buffer.
IDENTIFIER uses `[^name]' for footnotes, `#id' for document anchors, a
normalized label for reference links and images, or a direct URL."
  (when (and (stringp identifier) (not (string-empty-p identifier)))
    (pcase-let* ((`(,mode . ,want) (djot--xref-ref-mode identifier))
                 (kind (get-text-property 0 'djot--xref-kind identifier))
                 (ctx nil) (ref-hits nil) (url-hits nil) (pending nil)
                 (pair-text nil) (pair-brace nil) (pair-map nil)
                 (img-text nil) (img-beg -1) (img-end -1))
      (when (and (eq mode 'anchor) (not (eq kind 'anchor)))
        (let ((raw (substring-no-properties identifier 1)))
          (when (and (not (equal raw want)) (djot--link-at-point raw))
            (setq want raw))))
      (cl-labels
          ((record (pos ev)
             (pcase mode
               ('footnote
                (when (and (eq (car ev) 'footnote-ref) (equal (cadr ev) want))
                  (push pos ref-hits)))
               ('anchor
                (when-let* ((_ (and (eq (car ev) 'start)
                                    (eq (cadr ev) 'link)))
                            (url (djot--xref-event-url ev))
                            (_ (djot--anchor-frag-matches-p url want)))
                  (push pos ref-hits)))
               (_
                (when (equal (djot--xref-event-url ev) identifier)
                  (push pos url-hits))))))
        (djot--scan-document
         :init-ctx (when (eq mode 'link) (lambda (c) (setq ctx c)))
         :on-inline
         (when (memq mode '(link url anchor))
           (lambda (type text smap beg end from to)
             (let ((in-img (and (eq text img-text)
                                (<= img-beg beg) (< beg img-end))))
               (when (and (not in-img) (eq type 'image) from to (< from to))
                 (setq img-text text img-beg from img-end to))
               (unless in-img
                 (let ((pairs
                        (when (and (eq type 'link) (< beg end)
                                   (eq (aref text beg) ?<)
                                   (< end (length text))
                                   (eq (aref text end) ?{))
                          (unless (eq text pair-text)
                            (setq pair-text text
                                  pair-brace (string-search "{" text)
                                  pair-map nil))
                          (if (eq pair-brace end)
                              'direct
                            (or pair-map
                                (setq pair-map
                                      (djot--inline-pairs
                                       text 0 (length text))))))))
                   (pcase (djot--xref-inline-name
                           type text beg end from to ctx pairs
                           (and ctx (djot--ctx-links ctx)))
                     (`(reference . ,key)
                      (when (and (eq mode 'link) (equal key want))
                        (push (1+ (djot--slice-map-pos smap beg)) ref-hits)))
                     (`(image-inline . ,url)
                      (when (and (not (eq mode 'anchor))
                                 (equal url identifier))
                        (push (1+ (djot--slice-map-pos smap beg))
                              url-hits)))
                     (`(inline . ,url)
                      (if (eq mode 'anchor)
                          (when (djot--anchor-frag-matches-p url want)
                            (push (1+ (djot--slice-map-pos smap beg))
                                  ref-hits))
                        (when (equal url identifier)
                          (push (1+ (djot--slice-map-pos smap beg))
                                url-hits))))))))))
         :on-ref
         (lambda (text smap beg _end cell)
           (unless (and (eq text img-text)
                        (<= img-beg beg) (< beg img-end))
             (let ((pos (1+ (djot--slice-map-pos smap beg))))
               (if (car cell)
                   (record pos (car cell))
                 ;; A formatted implicit label fills its opener on exit.
                 (push (cons pos cell) pending)))))
         :unused-notes t)
        (dolist (item pending) (record (car item) (cadr item))))
      (let ((hits (cond
                   ((eq mode 'url) url-hits)
                   ((or (not (eq mode 'link))
                        (eq kind 'reference)
                        ref-hits
                        (gethash want (djot--ctx-links ctx)))
                    ref-hits)
                   (t url-hits))))
        (delete-consecutive-dups (sort hits #'<))))))

(defun djot--xref-backend ()
  "Return the Djot xref backend in `djot-mode' and derived modes."
  (and (derived-mode-p 'djot-mode) 'djot))

(defun djot--xref-summary (buffer pos)
  "Return a trimmed single-line summary at POS in BUFFER."
  (save-match-data
    (with-current-buffer buffer
      (save-excursion
        (save-restriction
          (widen)
          (goto-char pos)
          (string-trim
           (buffer-substring-no-properties
            (line-beginning-position) (line-end-position))))))))

(defun djot--xref-make-local (buffer pos)
  "Build an xref item pointing at POS in BUFFER."
  (xref-make (djot--xref-summary buffer pos)
             (xref-make-buffer-location buffer pos)))

(defun djot--xref-resolve-file (target)
  "Resolve local file TARGET (optionally `PATH#FRAGMENT') to an xref list."
  (save-match-data
    (when-let* ((parsed (djot--parse-local-target target)))
      (pcase-let ((`(,file ,_path ,fragment) parsed))
        (when (and (not (file-remote-p file))
                   (file-regular-p file)
                   (file-readable-p file))
          (if-let* ((buf (find-buffer-visiting file)))
              (let ((pos (if fragment
                             (with-current-buffer buf
                               (and (derived-mode-p 'djot-mode)
                                    (djot--link-at-point fragment)))
                           1)))
                (when pos (list (djot--xref-make-local buf pos))))
            (if (not fragment)
                (list (xref-make (file-name-nondirectory file)
                                 (xref-make-file-location file 1 0)))
              (when (let ((case-fold-search t))
                      (string-match-p "\\.dj\\(?:ot\\)?\\'" file))
                (with-temp-buffer
                  (insert-file-contents file)
                  (when-let* ((pos (djot--link-at-point fragment)))
                    (goto-char pos)
                    (let* ((line (line-number-at-pos pos t))
                           (col (- pos (line-beginning-position)))
                           (summary (string-trim
                                     (buffer-substring-no-properties
                                      (line-beginning-position)
                                      (line-end-position)))))
                      (list (xref-make
                             (if (string-empty-p summary)
                                 (file-name-nondirectory file)
                               summary)
                             (xref-make-file-location
                              file line col))))))))))))))

(defun djot--xref-identifier-from-node (node block)
  "Read the kind and identifier of NODE from its enclosing BLOCK.
Use the logical text and raw position map, including in a quoted
continuation or an escaped table cell."
  (let* ((case-fold-search nil)
         (base (plist-get block :beg))
         (end (plist-get block :end))
         (abs-pos (1- (plist-get node :beg)))
         (pos (- (plist-get node :beg) base))
         (type (plist-get node :type))
         local-locs ctx name)
    (cl-labels
        ((match-pos (smap beg target-pos)
           (= target-pos (djot--slice-map-pos smap beg)))
         (make-obs (target-pos with-defs)
           (djot--make-observer
            nil
            (lambda (kind text smap beg lend from to)
              (when (and (eq kind type) (match-pos smap beg target-pos))
                (setq name (djot--xref-inline-name
                            kind text beg lend from to ctx nil 'snapshot))))
            (when with-defs
              (lambda (table key source offset)
                (unless (eq table 'heading)
                  (unless local-locs
                    (setq local-locs (make-hash-table :test #'eq)))
                  (djot--navigation-record
                   local-locs table key source offset))))
            (lambda (_text smap beg _end cell)
              ;; An explicit or collapsed key takes priority over its URL.
              (when-let* (((not name))
                          ((match-pos smap beg target-pos))
                          (ev (car cell)))
                (setq name
                      (if (eq (car ev) 'footnote-ref)
                          (cons 'footnote (concat "[^" (cadr ev) "]"))
                        (cons (if (eq (cadr ev) 'image)
                                  'image-inline
                                'inline)
                              (djot--xref-event-url ev)))))))))
      (let* ((obs (make-obs pos t))
             (parser (djot--edit-parser base end obs))
             (local-ctx (djot-parser--ctx parser))
             (notes (djot--ctx-footnotes local-ctx))
             (has-notes (> (hash-table-count notes) 0)))
        (if (and has-notes
                 (not (djot--prune-shadowed-local-notes
                       base end local-ctx local-locs)))
            (djot--scan-document
             :init-ctx (lambda (c) (setq ctx c))
             :on-inline
             (lambda (kind text smap beg lend from to)
               (when (and (eq kind type) (match-pos smap beg abs-pos))
                 (setq name (djot--xref-inline-name
                             kind text beg lend from to ctx
                             nil (djot--ctx-links ctx)))))
             :on-ref
             (lambda (_text smap beg _end cell)
               (when-let* (((not name))
                           ((match-pos smap beg abs-pos))
                           (ev (car cell)))
                 (setq name
                       (if (eq (car ev) 'footnote-ref)
                           (cons 'footnote (concat "[^" (cadr ev) "]"))
                         (cons (if (eq (cadr ev) 'image)
                                   'image-inline
                                 'inline)
                               (djot--xref-event-url ev))))))
             :stop-fn (lambda () name)
             :unused-notes (lambda () (null name)))
          (setq ctx local-ctx)
          (while (and (not name) (djot-parser-next parser)))
          (when (and (not name) has-notes (> (hash-table-count notes) 0))
            (djot--navigation-unused-notes parser (make-obs pos nil)))))
      name)))

(defun djot--strip-attr-quote-cont (beg end &optional qdepth skip-first)
  "Return BEG..END text with continuation blockquote prefixes stripped.
When QDEPTH is non-nil, strip that many leading quote markers instead of
measuring from BEG.  When SKIP-FIRST is non-nil, leave BEG..FIRST-EOL
verbatim and strip quote prefixes only on continuation lines."
  (let ((qdepth (or qdepth (djot--quote-depth-before beg))))
    (if (<= qdepth 0)
        (buffer-substring-no-properties beg end)
      (save-excursion
        (goto-char beg)
        (let ((first-eol (min end (line-end-position)))
              parts)
          (let ((first-start (if skip-first
                                 beg
                               (or (djot--skip-quote-prefix
                                    beg first-eol qdepth)
                                   beg))))
            (push (buffer-substring-no-properties first-start first-eol)
                  parts))
          (goto-char first-eol)
          (while (< (point) end)
            (let ((nl-start (point)))
              (forward-line 1)
              (push (buffer-substring-no-properties nl-start (point)) parts))
            (when (< (point) end)
              (let* ((lend (min end (line-end-position)))
                     (cstart (or (djot--skip-quote-prefix
                                  (point) lend qdepth)
                                 (point))))
                (push (buffer-substring-no-properties cstart lend) parts)
                (goto-char lend))))
          (apply #'concat (nreverse parts)))))))

(defun djot--attrs-span-raw-id (beg end &optional qdepth)
  "Return raw non-empty `id' parsed from attributes in BEG..END, or nil.
Pass optional QDEPTH through to `djot--strip-attr-quote-cont'."
  (when (< beg end)
    (let ((str (djot--strip-attr-quote-cont beg end qdepth))
          (pos 0)
          id)
      (while (and (< pos (length str))
                  (setq pos (string-search "{" str pos)))
        (if-let* ((group (djot--parse-consecutive-attrs
                          str pos (length str))))
            (progn
              (when-let* ((gid (cdr (assoc "id" (car group))))
                          ((not (string-empty-p gid))))
                (setq id gid))
              (setq pos (cdr group)))
          (setq pos (1+ pos))))
      id)))

(defun djot--attrs-span-id (beg end &optional qdepth expected-pos)
  "Extract explicit `#id' from attribute syntax within BEG..END, or nil.
Pass optional QDEPTH through to `djot--strip-attr-quote-cont'.
When EXPECTED-POS is an integer or predicate, verify that the document's
published owner of that `#id' matches EXPECTED-POS."
  (save-restriction
    (widen)
    (when-let* ((id (djot--attrs-span-raw-id beg end qdepth))
                (owner (djot--navigation-lookup
                        (djot--defs-locations (djot--defs-snapshot))
                        'heading id))
                ((or (null expected-pos)
                     (if (functionp expected-pos)
                         (funcall expected-pos owner)
                       (eql owner expected-pos)))))
      (propertize (concat "#" id) 'djot--xref-kind 'anchor))))

(defun djot--paragraph-attr-id (item root-beg body-beg heads)
  "Return published block `#id' for paragraph ITEM at BODY-BEG in HEADS, or nil.
ROOT-BEG bounds preceding block-attribute lines in enclosing containers."
  (let ((abeg (plist-get item :beg)))
    (when (= abeg body-beg)
      (save-restriction
        (widen)
        (save-excursion
          (goto-char body-beg)
          (forward-line 0)
          (let ((searching t))
            (while (and searching (> (point) root-beg))
              (let ((prev-end (point)))
                (forward-line -1)
                (if (< (point) root-beg)
                    (setq searching nil)
                  (let ((p prev-end))
                    (while (and (> p (point))
                                (memq (char-before p) '(?\s ?\t ?\r ?\n)))
                      (setq p (1- p)))
                    (if (and (> p (point)) (eq (char-before p) ?\}))
                        (let* ((_ (goto-char (1- p)))
                               (node (car (last (djot-source-path-at-point))))
                               (nbeg (plist-get node :beg)))
                          (if (and (memq (plist-get node :type)
                                         '(attributes comment))
                                   nbeg (>= nbeg root-beg))
                              (progn
                                (setq abeg nbeg)
                                (goto-char abeg)
                                (forward-line 0))
                            (setq searching nil)))
                      (setq searching nil))))))))))
    (when (< abeg body-beg)
      (when-let* ((aid (djot--attrs-span-id
                        abeg body-beg (djot--quote-depth-before body-beg)
                        body-beg))
                  (_ (and heads
                          (eql (gethash (substring aid 1) heads) body-beg))))
        aid))))

(defun djot--next-decorated-block-beg (aend parent-end qdepth)
  "Return body start of the block following attribute AEND before PARENT-END.
Skip QDEPTH continuation `>' prefixes and stacked block attribute lines."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char aend)
      (forward-line 1)
      (let (found done)
        (while (and (not done) (< (point) parent-end))
          (let ((eol (min parent-end (line-end-position))))
            (when (> qdepth 0)
              (goto-char (or (djot--skip-quote-prefix (point) eol qdepth)
                             eol)))
            (skip-chars-forward " \t" eol)
            (when (and (< (point) eol)
                       (eq (char-after) ?\r)
                       (eq (char-after (1+ (point))) ?\n))
              (forward-char 1))
            (if (= (point) eol)
                (setq done t)
              (let* ((path (djot-source-path-at-point))
                     (sub (car (last path))))
                (if (and (memq (plist-get sub :type) '(attributes comment))
                         (<= (point) (plist-get sub :beg))
                         (< (plist-get sub :end) parent-end)
                         (djot--block-attr-cont-p
                          (plist-get sub :beg) (plist-get sub :end)
                          path (or (car (last (butlast path))) sub))
                         (save-excursion
                           (goto-char (plist-get sub :end))
                           (let ((seol (min parent-end (line-end-position))))
                             (skip-chars-forward " \t" seol)
                             (when (and (< (point) seol)
                                        (eq (char-after) ?\r)
                                        (eq (char-after (1+ (point))) ?\n))
                               (forward-char 1))
                             (= (point) seol))))
                    (progn
                      (goto-char (plist-get sub :end))
                      (forward-line 1))
                  (setq found (point) done t))))))
        found))))

(defun djot--inline-attr-owner-p (abeg body-beg owner)
  "Return non-nil if trailing attribute at ABEG after BODY-BEG owns OWNER."
  (and (integerp owner) (>= owner body-beg) (< owner abeg)
       (let ((prev (and (> abeg body-beg)
                        (save-excursion
                          (goto-char (1- abeg))
                          (car (last (djot-source-path-at-point)))))))
         (if (and prev
                  (eql (plist-get prev :end) abeg)
                  (memq (plist-get prev :type)
                        '(link image footnote-ref span strong emphasis mark
                          insert delete superscript subscript code
                          inline-math display-math symbol)))
             (eql owner (plist-get prev :beg))
           (let ((w abeg)
                 (stop nil))
             (while (and (not stop) (> w body-beg))
               (let ((ch (char-before w)))
                 (cond
                  ((aref djot--word-space-table ch) (setq stop t))
                  ((and (eq ch ?\})
                        (let ((n (save-excursion
                                   (goto-char (1- w))
                                   (car (last (djot-source-path-at-point))))))
                          (memq (plist-get n :type) '(attributes comment))))
                   (setq stop t))
                  (t (setq w (1- w))))))
             (<= w owner (1- abeg)))))))

(defun djot--word-trailing-anchor-at-point (tail pos)
  "Return published `#id' if POS in TAIL is on a word with trailing attr."
  (when (memq (plist-get tail :type)
              '(paragraph heading caption term table-cell))
    (save-restriction
      (widen)
      (save-excursion
        (let ((limit (min (plist-get tail :end)
                          (progn (goto-char pos) (line-end-position)))))
          (when (and (< pos limit)
                     (not (aref djot--word-space-table (char-after pos))))
            (let ((w pos))
              (while (and (< w limit)
                          (not (aref djot--word-space-table (char-after w)))
                          (not (eq (char-after w) ?\{)))
                (setq w (1+ w)))
              (when (and (< w limit) (eq (char-after w) ?\{))
                (goto-char w)
                (let ((sub (car (last (djot-source-path-at-point)))))
                  (when (and (eq (plist-get sub :type) 'attributes)
                             (eql (plist-get sub :beg) w))
                    (let ((p-body (djot--block-body-beg tail)))
                      (djot--attrs-span-id
                       w (plist-get sub :end) nil
                       (lambda (owner)
                         (and (<= owner pos)
                              (djot--inline-attr-owner-p
                               w p-body owner)))))))))))))))

(defun djot--explicit-anchor-at-point (path pos)
  "Return `#id' when PATH at POS denotes a published explicit anchor, or nil."
  (let ((root-beg (or (plist-get (car path) :beg) (point-min)))
        (rev (reverse path))
        found)
    (while (and rev (not found))
      (let* ((item (pop rev))
             (parent (car rev))
             (type (plist-get item :type)))
        (cond
         ((eq type 'attributes)
          (when parent
            (let* ((abeg (plist-get item :beg))
                   (aend (plist-get item :end))
                   (p-type (plist-get parent :type))
                   (p-body (djot--block-body-beg parent))
                   (expected
                    (cond
                     ((< abeg p-body) p-body)
                     ((memq p-type '(table list-item blockquote div
                                     footnote-definition))
                      (djot--next-decorated-block-beg
                       aend (plist-get parent :end)
                       (djot--quote-depth-before abeg)))
                     ((memq p-type '(paragraph heading caption term
                                     table-cell))
                      (lambda (owner)
                        (djot--inline-attr-owner-p abeg p-body owner)))
                     (t p-body))))
              (when expected
                (setq found (djot--attrs-span-id abeg aend nil expected))))))
         ((memq type '(span strong emphasis mark insert delete
                       superscript subscript code inline-math
                       display-math))
          (when-let* ((close (plist-get item :close)))
            (setq found (djot--attrs-span-id
                         (car close) (cdr close) nil (plist-get item :beg)))))
         ((memq type '(div blockquote list code-block table caption
                       thematic-break paragraph))
          (let* ((body-beg (djot--block-body-beg item))
                 (bounds (save-restriction
                           (widen)
                           (save-excursion
                             (goto-char pos)
                             (cons (line-beginning-position)
                                   (line-end-position)))))
                 (bol (car bounds))
                 (eol (cdr bounds)))
            (when (or (memq type '(thematic-break caption))
                      (<= bol body-beg eol))
              (let ((heads (gethash 'heading
                                    (djot--defs-locations
                                     (djot--defs-snapshot)))))
                (if (eq type 'paragraph)
                    (setq found
                          (djot--paragraph-attr-id
                           item root-beg body-beg heads))
                  (when heads
                    (maphash (lambda (k p)
                               (when (and (not found)
                                          (not (string-empty-p k))
                                          (eql p body-beg))
                                 (setq found (propertize
                                              (concat "#" k)
                                              'djot--xref-kind 'anchor))))
                             heads))))))))))
    (or found (djot--word-trailing-anchor-at-point (car (last path)) pos))))

(cl-defmethod xref-backend-identifier-at-point ((_backend (eql djot)))
  "Return the Djot link, footnote or definition identifier at point, or nil."
  (let ((probe (djot--point-probe)))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (goto-char probe)
          (when (and (eobp) (not (bolp))) (backward-char))
          (let ((pos (point))
                (path (djot-source-path-at-point))
                node def-node)
            (dolist (item path)
              (pcase (plist-get item :type)
                ((or 'link 'image 'footnote-ref) (setq node item))
                ((or 'link-definition 'heading) (setq def-node item))))
            (cond
             (node
              (when-let* ((name (djot--xref-identifier-from-node
                                 node (car path)))
                          (id (cdr name))
                          (_ (not (string-empty-p id))))
                (propertize id 'djot--xref-kind (car name)
                            'djot--xref (list (current-buffer) pos
                                              (buffer-chars-modified-tick)))))
             (t
              (let ((tail (car (last path))))
                (when (and (null def-node)
                           (eq (plist-get tail :type) 'footnote-definition))
                  (let* ((body (djot--block-body-beg tail))
                         (on-head
                          (or (< pos body)
                              (save-excursion
                                (goto-char body)
                                (let* ((eol (line-end-position))
                                       (m (djot--footnote-def-match
                                           (buffer-substring-no-properties
                                            body eol))))
                                  (and m (< pos (+ body (cdr m)))))))))
                    (when on-head (setq def-node tail)))))
              (or (and def-node (djot--definition-at-point def-node))
                  (and path (djot--explicit-anchor-at-point path pos)))))))))))

(cl-defmethod xref-backend-identifier-completion-table ((_backend (eql djot)))
  "Return all resolvable link, footnote and heading definitions in this buffer."
  (let ((defs (djot--xref-definitions-table
               nil (and (djot--buffer-has-footnote-ref-p) t)))
        keys)
    (maphash (lambda (k _v) (push k keys)) defs)
    (sort keys #'string<)))

(defun djot--xref-lookup-name (identifier)
  "Resolve IDENTIFIER by kind when no source position is needed or usable."
  (pcase-let* ((`(,mode . ,want) (djot--xref-ref-mode identifier))
               (kind (get-text-property 0 'djot--xref-kind identifier))
               (pos (pcase mode
                      ('anchor
                       (if (eq kind 'anchor)
                           (djot--link-at-point want)
                         (let ((raw (substring-no-properties identifier 1)))
                           (or (djot--link-at-point raw)
                               (and (not (equal raw want))
                                    (djot--link-at-point want))))))
                      ('footnote
                       (gethash (concat "[^" want "]")
                                (djot--xref-definitions-table)))
                      ('link
                       (gethash want (djot--xref-definitions-table t))))))
    (cond
     (pos (list (djot--xref-make-local (current-buffer) pos)))
     ;; Only a direct URL or an untyped name may denote a file.
     ((or (eq mode 'url) (and (eq mode 'link) (not kind)))
      (djot--xref-resolve-file (substring-no-properties identifier))))))

(cl-defmethod xref-backend-definitions ((_backend (eql djot)) identifier)
  "Find the Djot definition or anchor corresponding to IDENTIFIER."
  (let ((ctx (get-text-property 0 'djot--xref identifier))
        (kind (get-text-property 0 'djot--xref-kind identifier)))
    ;; Inline and inline-image identifiers already include any override.
    (if (and ctx (not (memq kind '(inline image-inline)))
             (eq (car ctx) (current-buffer))
             (eq (nth 2 ctx) (buffer-chars-modified-tick)))
        (let ((target (save-excursion
                        (save-restriction
                          (widen)
                          (goto-char (cadr ctx))
                          (djot--link-at-point)))))
          (cond
           ((integerp target)
            (list (djot--xref-make-local (current-buffer) target)))
           ((stringp target)
            (djot--xref-resolve-file target))
           (t nil)))
      (djot--xref-lookup-name identifier))))

(cl-defmethod xref-backend-references ((_backend (eql djot)) identifier)
  "Find all references to IDENTIFIER in the current Djot buffer."
  (let ((buf (current-buffer)))
    (mapcar (lambda (pos) (djot--xref-make-local buf pos))
            (djot--xref-references identifier))))

;;;; Eldoc and CAPF completion

(defun djot--eldoc-node-info (ctx locations type text beg end from to)
  "Describe TYPE link or footnote in TEXT[BEG..END) (label FROM..TO) for Eldoc.
Resolve definitions against CTX and recorded LOCATIONS."
  (if (eq type 'footnote-ref)
      (let ((key (djot--normalize-ref (substring text from to))))
        (list :kind 'footnote :key key
              :pos (djot--navigation-lookup
                    locations (djot--ctx-footnotes ctx) key)))
    (pcase (djot--link-extract-suffix type text beg end from to)
      (`(inline ,target ,_)
       (cond
        ((or (null target) (string-empty-p target)) nil)
        ((and (not (eq type 'image))
              (string-prefix-p "#" target)
              (> (length target) 1))
         (let* ((raw (substring target 1))
                (exact (djot--navigation-lookup locations 'heading raw))
                (dec (djot--decode-link raw))
                (pos (or exact
                         (unless (equal dec raw)
                           (djot--navigation-lookup
                            locations 'heading dec))))
                (frag (cond
                       (exact raw)
                       ((djot--raw-or-control-p dec) raw)
                       (t dec))))
           (list :kind 'anchor :frag frag :raw raw :pos pos)))
        (t (list :kind (if (eq type 'image) 'image 'link)
                 :url (substring-no-properties target)))))
      (`(reference ,target ,attrs)
       (let* ((image (eq type 'image))
              (attr-key (if image "src" "href"))
              (label (or target (djot--heading-id-text
                                 (substring text from to) ctx)))
              (key (djot--normalize-ref label))
              (links (djot--ctx-links ctx))
              (entry (and (not (string-empty-p key)) (gethash key links)))
              (over (cdr (assoc attr-key attrs)))
              (url (if entry
                       (or over (cdr (assoc attr-key (cdr entry))) (car entry))
                     (and (stringp over) (not (string-empty-p over)) over)))
              (pos (and entry (djot--navigation-lookup locations links key)))
              (apos (and (not image) (stringp url)
                         (string-prefix-p "#" url) (> (length url) 1)
                         (djot--anchor-lookup locations (substring url 1)))))
         (unless (string-empty-p key)
           (list :kind 'ref :image image :key key
                 :url (and (stringp url) (substring-no-properties url))
                 :pos pos :anchor-pos apos)))))))

(defun djot--eldoc-unresolved-fn-p (info)
  "Return non-nil if Eldoc INFO is an unresolved `#fn<N>' or `#fnref<N>'."
  (and info
       (or (and (eq (plist-get info :kind) 'anchor)
                (null (plist-get info :pos))
                (djot--fn-anchor-name-p (plist-get info :frag)))
           (and (eq (plist-get info :kind) 'ref)
                (not (plist-get info :image))
                (null (plist-get info :anchor-pos))
                (djot--raw-fn-anchor-p (plist-get info :url))))))

(defun djot--eldoc-scan-full (pos &optional force-anchors)
  "Resolve full-buffer Eldoc metadata for 0-based buffer offset POS.
When FORCE-ANCHORS is non-nil, record footnote anchors on demand."
  (let* ((locations (make-hash-table :test #'eq))
         ctx info
         (on-inline
          (lambda (type text smap beg end from to)
            (when (and (memq type '(link image footnote-ref))
                       (djot--inline-span-contains-p
                        smap text beg (djot--inline-hit-end type text beg end)
                        pos))
              (setq info (djot--eldoc-node-info
                          ctx locations type text beg end from to))))))
    (djot--scan-document
     :init-ctx (lambda (c) (setq ctx c))
     :anchors locations
     :force-anchors force-anchors
     :on-def (lambda (table key source offset)
               (djot--navigation-record locations table key source offset))
     :on-inline on-inline
     :unused-notes (lambda () (null info))
     :unused-observer (djot--make-observer nil on-inline nil nil))
    ;; Resolve heading anchors even when the link precedes it.
    (when (and info (eq (plist-get info :kind) 'anchor)
               (null (plist-get info :pos)))
      (let* ((raw (plist-get info :raw))
             (exact (djot--navigation-lookup locations 'heading raw)))
        (if exact
            (progn
              (plist-put info :frag raw)
              (plist-put info :pos exact))
          (plist-put info :pos (djot--anchor-lookup locations raw)))))
    (when (and info (eq (plist-get info :kind) 'ref)
               (not (plist-get info :image))
               (null (plist-get info :anchor-pos))
               (stringp (plist-get info :url))
               (string-prefix-p "#" (plist-get info :url))
               (> (length (plist-get info :url)) 1))
      (plist-put info :anchor-pos
                 (djot--anchor-lookup
                  locations (substring (plist-get info :url) 1))))
    (if (and (not force-anchors) (djot--eldoc-unresolved-fn-p info))
        (djot--eldoc-scan-full pos t)
      info)))

(defun djot--eldoc-at-point ()
  "Return a plist describing the Djot link, image or footnote at point, or nil."
  (let ((probe (djot--point-probe)))
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (goto-char probe)
          (when (and (eobp) (not (bolp))) (backward-char))
          (let* ((case-fold-search nil)
                 (path (djot-source-path-at-point))
                 (tail (car (last path)))
                 in-note node)
            (dolist (item path)
              (let ((itype (plist-get item :type)))
                (when (eq itype 'footnote-definition)
                  (setq in-note t))
                (when (memq itype '(link image footnote-ref))
                  (setq node item))))
            (when (and (null node)
                       (eq (plist-get tail :type) 'attributes))
              (let ((abeg (plist-get tail :beg)))
                (when (and (> abeg (point-min)) (eq (char-before abeg) ?>))
                  (setq node tail))))
            (when node
              (let ((pos (1- (point))))
                (if (not djot-incremental-mode)
                    (djot--eldoc-scan-full pos)
                  (pcase (djot--block-inline-at-pos
                          pos (if in-note 'inside 'outside))
                    ('none nil)
                    ('fallback (djot--eldoc-scan-full pos))
                    (`(,type ,text ,b ,e ,from ,to)
                     (let ((local (djot--link-local-target
                                   type text b e from to)))
                       (cond
                        ((eq local 'none) nil)
                        ((stringp local)
                         (list :kind (if (eq type 'image) 'image 'link)
                               :url local))
                        (t
                         (let* ((snap (djot--defs-snapshot))
                                (info (djot--eldoc-node-info
                                       (djot--defs-ctx snap)
                                       (djot--defs-locations snap)
                                       type text b e from to)))
                           (if (and (not (djot--defs-with-anchors snap))
                                    (djot--eldoc-unresolved-fn-p info))
                               (let ((full (djot--defs-snapshot t)))
                                 (djot--eldoc-node-info
                                  (djot--defs-ctx full)
                                  (djot--defs-locations full)
                                  type text b e from to))
                             info))))))))))))))))

(defun djot--eldoc-trim (text)
  "Collapse whitespace in TEXT and truncate it for a single-line Eldoc hint."
  (save-match-data
    (let ((clean (string-trim
                  (replace-regexp-in-string
                   "[\x00-\x20\x7f]+" " "
                   (substring-no-properties text)))))
      (if (> (length clean) 120)
          (concat (substring clean 0 117) "...")
        clean))))

(defun djot--eldoc-summary (pos &optional footnote)
  "Return a single-line Eldoc summary for target POS.
When FOOTNOTE is non-nil, strip the leading marker and fall back to the
first continuation line when the marker line has no body text."
  (save-excursion
    (save-match-data
      (save-restriction
        (widen)
        (goto-char pos)
        (let* ((start (if footnote pos (line-beginning-position)))
               (eol (line-end-position))
               (cend (if (and (> eol start) (eq (char-before eol) ?\r))
                         (1- eol)
                       eol))
               (line (buffer-substring-no-properties start cend)))
          (when footnote
            (when-let* ((m (djot--footnote-def-match line)))
              (setq line (substring line (cdr m))))
            (when (string-empty-p (string-trim line))
              (pcase-let* ((`(,qdepth . ,after-q) (djot--quote-prefix-info pos))
                           (need (1+ (- pos after-q)))
                           (fn-node (cl-find-if
                                     (lambda (n)
                                       (eq (plist-get n :type)
                                           'footnote-definition))
                                     (djot-source-path-at-point)
                                     :from-end t))
                           (fn-end (or (and fn-node (plist-get fn-node :end))
                                       (point-max)))
                           (done nil))
                (forward-line 1)
                (while (and (not done) (< (point) fn-end))
                  (let* ((lbol (line-beginning-position))
                         (leol (min fn-end (line-end-position)))
                         (lcend (if (and (> leol lbol)
                                         (eq (char-before leol) ?\r))
                                    (1- leol)
                                  leol))
                         (cstart (if (zerop qdepth)
                                     lbol
                                   (djot--skip-quote-prefix
                                    lbol lcend qdepth))))
                    (if (not cstart)
                        (setq done t)
                      (goto-char cstart)
                      (skip-chars-forward " \t" lcend)
                      (cond
                       ((= (point) lcend) (forward-line 1))
                       ((>= (- (point) cstart) need)
                        (setq line (buffer-substring-no-properties
                                    (point) lcend)
                              done t))
                       (t (setq done t)))))))))
          (djot--eldoc-trim line))))))

(defun djot--eldoc-function (&optional callback &rest _ignored)
  "Report an Eldoc summary for the Djot link, image or footnote at point.
Pass the formatted hint to CALLBACK when given; otherwise return it."
  (when-let* ((info (djot--eldoc-at-point))
              (hint
               (pcase (plist-get info :kind)
                 ('link
                  (format "Link: %s" (djot--eldoc-trim (plist-get info :url))))
                 ('image
                  (format "Image: %s" (djot--eldoc-trim (plist-get info :url))))
                 ('anchor
                  (let ((frag (djot--eldoc-trim (plist-get info :frag)))
                        (pos (plist-get info :pos)))
                    (if pos
                        (format "#%s -> %s" frag (djot--eldoc-summary pos))
                      (format "Unknown anchor: #%s" frag))))
                 ('footnote
                  (let ((key (djot--eldoc-trim (plist-get info :key)))
                        (pos (plist-get info :pos)))
                    (if pos
                        (let ((body (djot--eldoc-summary pos t)))
                          (if (string-empty-p body)
                              (format "[^%s]" key)
                            (format "[^%s]: %s" key body)))
                      (format "Undefined footnote: [^%s]" key))))
                 ('ref
                  (let ((key (djot--eldoc-trim (plist-get info :key)))
                        (url (plist-get info :url))
                        (apos (plist-get info :anchor-pos)))
                    (cond
                     ((null url)
                      (format "Undefined %s reference: [%s]"
                              (if (plist-get info :image) "image" "link") key))
                     (apos
                      (format "[%s] -> %s (%s)"
                              key (djot--eldoc-trim url)
                              (djot--eldoc-summary apos)))
                     (t
                      (format "[%s] -> %s"
                              key (djot--eldoc-trim url)))))))))
    (if callback (funcall callback hint) hint)))

(defun djot--escaped-at-p (str idx)
  "Return non-nil if character at IDX in STR is escaped by backslashes."
  (let ((i (1- idx)) (count 0))
    (while (and (>= i 0) (eq (aref str i) ?\\))
      (setq i (1- i) count (1+ count)))
    (cl-oddp count)))

(defun djot--capf-annotation (text)
  "Format TEXT as a compact completion annotation."
  (let ((clean (djot--eldoc-trim text)))
    (unless (string-empty-p clean)
      (concat "  "
              (if (> (length clean) 48)
                  (concat (substring clean 0 45) "...")
                clean)))))

(defun djot--capf-code-language (open-beg pos)
  "Return a CAPF table for a fenced code language between OPEN-BEG and POS."
  (unless (eq (char-after pos) (char-after open-beg))
    (let ((tail (buffer-substring-no-properties open-beg pos))
          (re (concat "\\`\\(?:`\\{3,\\}\\|~\\{3,\\}\\)"
                      "[ \t]*\\([A-Za-z0-9_+.#-]*\\)\\'")))
      (when (string-match re tail)
        (when-let* ((start (+ open-beg (match-beginning 1)))
                    (langs (djot--code-block-language-names)))
          (list start pos langs
                :exclusive 'no
                :annotation-function
                (lambda (lang)
                  (when-let* ((mode (djot--code-block-mode lang)))
                    (format " (%s)" mode)))))))))

(defun djot--capf-definitions (kind start end)
  "Return a CAPF table for KIND (`ref', `footnote' or `anchor') at START..END."
  (let ((table (pcase kind
                 ('ref (djot--xref-definitions-table t))
                 ('footnote
                  (let ((snap (djot--defs-snapshot)))
                    (gethash (djot--ctx-footnotes (djot--defs-ctx snap))
                             (djot--defs-locations snap))))
                 ('anchor
                  (gethash 'heading
                           (djot--defs-locations
                            (djot--defs-snapshot-with-anchors))))))
        (positions (make-hash-table :test #'equal))
        cands)
    (when table
      (maphash
       (lambda (key pos)
         (when (and (integerp pos) (not (string-empty-p key)))
           (push key cands)
           (puthash key pos positions)))
       table))
    (when cands
      (let ((buf (current-buffer)))
        (list start end (sort cands #'string<)
              :exclusive 'no
              :annotation-function
              (lambda (cand)
                (when-let* (((buffer-live-p buf))
                            (pos (gethash cand positions)))
                  (with-current-buffer buf
                    (save-restriction
                      (widen)
                      (when (<= (point-min) pos (point-max))
                        (djot--capf-annotation
                         (djot--eldoc-summary
                          pos (eq kind 'footnote)))))))))))))

(defun djot--capf-in-fn-marker-p (fn-def pos)
  "Return non-nil if POS lies inside FN-DEF's opening `[^...]:' marker."
  (when fn-def
    (let ((fbeg (plist-get fn-def :beg)))
      (when (<= fbeg pos)
        (let ((body (djot--block-body-beg fn-def)))
          (or (< pos body)
              (save-excursion
                (goto-char body)
                (let* ((eol (line-end-position))
                       (m (djot--footnote-def-match
                           (buffer-substring-no-properties body eol))))
                  (and m (<= pos (+ body (cdr m))))))))))))

(defun djot--capf-scan-context (limit pos &optional rbracket-pos)
  "Scan LIMIT..POS and return `(IN-URL-P . MATCHED-OPEN)'.
Track inline link destinations `](...)', balanced brackets and code spans.
When RBRACKET-POS is given, MATCHED-OPEN is `(OPEN-POS . IMAGE-P)' for
the unescaped `[' matching RBRACKET-POS."
  (let* ((str (buffer-substring-no-properties limit pos))
         (len (length str))
         (target (and rbracket-pos (- rbracket-pos limit)))
         (i 0)
         (url-depth 0)
         stack closed-at matched)
    (while (< i len)
      (let ((c (aref str i)))
        (pcase c
          (?\\ (setq i (+ i 2)))
          (?`
           (let* ((w (- (djot--run-end str i len ?`) i))
                  (close (djot--find-matching-backticks str (+ i w) w len)))
             (setq i (if close (+ close w) (+ i w)))))
          (?\(
           (when (> url-depth 0) (setq url-depth (1+ url-depth)))
           (setq i (1+ i)))
          (?\)
           (when (> url-depth 0) (setq url-depth (1- url-depth)))
           (setq i (1+ i)))
          (?<
           (let ((mend (and (= url-depth 0)
                            (save-match-data
                              (when (djot--match-autolink str i len)
                                (match-end 0))))))
             (setq i (or mend (1+ i)))))
          (?\[
           (when (= url-depth 0)
             (push (cons (+ limit i)
                         (and (> i 0)
                              (eq (aref str (1- i)) ?!)
                              (not (djot--escaped-at-p str (1- i)))))
                   stack))
           (setq i (1+ i)))
          (?\]
           (if (or (> url-depth 0) (null stack))
               (setq i (1+ i))
             (let* ((open (pop stack))
                    (valid (not (eql closed-at (1- (- (car open) limit))))))
               (when (and valid (eql i target))
                 (setq matched open))
               (setq closed-at i)
               (if (and (not (eql i target))
                        (< (1+ i) len)
                        (eq (aref str (1+ i)) ?\())
                   (progn
                     (when valid (setq url-depth 1))
                     (setq i (+ i 2)))
                 (setq i (1+ i))))))
          (_ (setq i (1+ i))))))
    (cons (> url-depth 0) matched)))

(defun djot--completion-at-point ()
  "Complete Djot references, footnotes, document anchors and code languages."
  (let* ((case-fold-search nil)
         (pos (point))
         (pmin (point-min))
         (lbeg (line-beginning-position)))
    (when (> pos lbeg)
      (save-match-data
        (save-restriction
          (widen)
          (let* ((probe (1- pos))
                 (path (save-excursion
                         (goto-char probe)
                         (djot-source-path-at-point)))
                 cb raw blocked fn-def leaf)
            (dolist (item path)
              (let ((type (plist-get item :type)))
                (cond
                 ((eq type 'code-block) (setq cb item))
                 ((eq type 'raw-block) (setq raw item))
                 ((eq type 'footnote-definition) (setq fn-def item))
                 ((memq type '(paragraph heading caption term table-cell))
                  (setq leaf item))
                 ((or (memq type '(code raw-inline inline-math display-math
                                   comment attributes link-definition))
                      (and (eq type 'link)
                           (when-let* ((open (plist-get item :open)))
                             (eq (char-after (car open)) ?<))))
                  (setq blocked t)))))
            (cond
             (raw nil)
             (cb
              (let ((open (plist-get cb :open)))
                (when (and open (<= lbeg (cdr open)) (<= (car open) pos)
                           (<= pmin (car open)))
                  (djot--capf-code-language (car open) pos))))
             (blocked nil)
             (t
              (let ((line (buffer-substring-no-properties lbeg pos))
                    (limit (or (and leaf (plist-get leaf :beg)) lbeg)))
                (cond
                 ((and (string-match "\\]\\[\\([^]\r\n]*\\)\\'" line)
                       (not (djot--escaped-at-p line (match-beginning 0)))
                       (let* ((rbeg (+ lbeg (match-beginning 0)))
                              (ctx (djot--capf-scan-context
                                    limit (1+ rbeg) rbeg)))
                         (and (not (car ctx)) (cdr ctx))))
                  (djot--capf-definitions
                   'ref (+ lbeg (match-beginning 1)) pos))
                 ((and (string-match "\\[\\^\\([^]\r\n]*\\)\\'" line)
                       (not (djot--escaped-at-p line (match-beginning 0)))
                       (not (djot--capf-in-fn-marker-p fn-def pos))
                       (not (car (djot--capf-scan-context
                                  limit (+ lbeg (match-beginning 0))))))
                  (djot--capf-definitions
                   'footnote (+ lbeg (match-beginning 1)) pos))
                 ((and (string-match "\\](#\\([^)\r\n]*\\)\\'" line)
                       (not (djot--escaped-at-p line (match-beginning 0)))
                       (let* ((rbeg (+ lbeg (match-beginning 0)))
                              (ctx (djot--capf-scan-context
                                    limit (1+ rbeg) rbeg))
                              (open (cdr ctx)))
                         (and (not (car ctx)) open (not (cdr open)))))
                  (djot--capf-definitions
                   'anchor (+ lbeg (match-beginning 1)) pos))))))))))))

;;;; Reference integrity lint

(defun djot--lint-add-ids (event ids)
  "Collect Djot anchors from published EVENT into IDS, including footnotes."
  (let* ((attrs
          (pcase (car event)
            ('start
             (when (eq (cadr event) 'footnote-item)
               (let ((number (plist-get (nth 3 event) :num)))
                 (puthash (format "fn%d" number) t ids)
                 (puthash (format "fnref%d" number) t ids)))
             (nth 2 event))
            ('thematic-break (cadr event))
            ('footnote-ref (nth 2 event))))
         (id (cdr (assoc "id" attrs))))
    (when id (puthash id t ids))))

(defun djot--lint-problem (event notes ids)
  "Return a diagnostic for EVENT against NOTES and IDS, or nil if resolved."
  (if (eq (car event) 'footnote-ref)
      (unless (gethash (cadr event) notes) "Undefined footnote")
    (let* ((image (eq (cadr event) 'image))
           (attrs (nth 2 event))
           (props (nth 3 event))
           (target (plist-get props (if image :src :href)))
           (url (and (not image)
                     (or (cdr (assoc "href" attrs))
                         target))))
      ;; An empty destination is a valid string.  Only nil means that
      ;; the reader failed to resolve a reference definition; keep flagging
      ;; undefined reference keys even when an explicit override is present.
      (cond
       ((not target) (if image "Undefined image reference"
                       "Undefined link reference"))
       ((and url (> (length url) 1) (eq (aref url 0) ?#)
             (let ((raw (substring url 1)))
               (not (or (gethash raw ids)
                        (gethash (djot--decode-link raw) ids)))))
        (format "Unknown document anchor %s"
                (string-truncate-left (substring-no-properties url) 60)))))))

(defun djot--lint-autolink-ref (type text smap beg end &optional pairs)
  "Return reference record for autolink TYPE in TEXT[BEG..END) via SMAP.
Optional PAIRS supplies precomputed inline pairing data for TEXT."
  (when (and (eq type 'link) (< beg end) (eq (aref text beg) ?<))
    (when-let* ((group (djot--autolink-trailing-attrs text end pairs))
                (url (cdr (assoc "href" (car group))))
                (a (djot--slice-map-pos smap beg))
                (b (djot--slice-map-end smap text (cdr group))))
      (list (1+ a) (1+ b)
            (list (list 'start 'link (car group) (list :href url)))))))

(defun djot--lint-collect ()
  "Read the widened buffer once and return (BEG END MESSAGE) in source order."
  (let* ((publishing t)
         (images 0)
         (ids (make-hash-table :test #'equal))
         refs problems table-beg table-end attr-beg attr-end
         para-head para-tail tight-stack pair-text pair-brace pair-map
         (img-text nil) (img-beg -1) (img-end -1)
         (ctx (djot--scan-document
               :on-block
               (lambda (type beg end _body _close)
                 (cond
                  ((eq type 'attributes)
                   (when publishing
                     (unless attr-beg (setq attr-beg beg))
                     (setq attr-end end)))
                  ((eq type 'comment)
                   nil)
                  (t
                   (when (and publishing (eq type 'paragraph))
                     (let ((cell (list (and attr-beg
                                            (cons (1+ attr-beg)
                                                  (1+ attr-end))))))
                       (if para-tail
                           (setcdr para-tail cell)
                         (setq para-head cell))
                       (setq para-tail cell)))
                   (setq attr-beg nil attr-end nil)
                   (cond
                    ((eq type 'table)
                     (setq table-beg beg table-end end))
                    ((and (eq type 'caption)
                          (not (and table-end
                                    (>= beg table-beg)
                                    (<= end table-end))))
                     (push (list (1+ beg) (1+ end)
                                 "Orphan caption (ignored without a table)")
                           problems))))))
               :on-inline
               (lambda (type text smap beg end from to)
                 (let ((in-img (and (eq text img-text)
                                    (<= img-beg beg) (< beg img-end))))
                   (when (and (not in-img) (eq type 'image)
                              from to (< from to))
                     (setq img-text text img-beg from img-end to))
                   (unless in-img
                     (let ((pairs
                            (when (and (eq type 'link) (< beg end)
                                       (eq (aref text beg) ?<)
                                       (< end (length text))
                                       (eq (aref text end) ?{))
                              (unless (eq text pair-text)
                                (setq pair-text text
                                      pair-brace (string-search "{" text)
                                      pair-map nil))
                              (if (eq pair-brace end)
                                  'direct
                                (or pair-map
                                    (setq pair-map
                                          (djot--inline-pairs
                                           text 0 (length text))))))))
                       (when-let* ((ref (djot--lint-autolink-ref
                                         type text smap beg end pairs)))
                         (push ref refs))))))
               :on-ref (lambda (text smap beg end cell)
                         (unless (and (eq text img-text)
                                      (<= img-beg beg) (< beg img-end))
                           (when-let* ((a (and (< beg end)
                                               (djot--slice-map-pos smap beg)))
                                       (b (djot--slice-map-end smap text end)))
                             (push (list (1+ a) (1+ b) cell) refs))))
               :on-event
               (lambda (event _ctx)
                 (let* ((tight (car tight-stack))
                        (para-p (and (eq (car event) 'start)
                                     (eq (cadr event) 'paragraph)))
                        (span (when para-p
                                (prog1 (car para-head)
                                  (unless (setq para-head (cdr para-head))
                                    (setq para-tail nil))))))
                   (cond
                    ((and para-p tight)
                     (when (and span (nth 2 event))
                       (push (list (car span) (cdr span)
                                   "Paragraph attributes omitted in tight list")
                             problems)))
                    ;; Image description markup yields alt text only.
                    ((zerop images)
                     (djot--lint-add-ids event ids)))
                   (setq tight-stack
                         (djot--tight-stack-update event tight-stack))
                   (when (eq (cadr event) 'image)
                     (setq images
                           (+ images (if (eq (car event) 'start) 1 -1))))))
               :unused-notes (lambda () (setq publishing nil) t)))
         (notes (djot--ctx-footnotes ctx)))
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
  (let* ((report (or (buffer-base-buffer) (current-buffer)))
         (source (buffer-local-value 'djot--lint-source report))
         (tick (buffer-local-value 'djot--lint-tick report)))
    (unless (buffer-live-p source)
      (user-error "The Djot source buffer has been killed"))
    (unless (with-current-buffer source (derived-mode-p 'djot-mode))
      (user-error "The Djot source buffer is no longer in `djot-mode'"))
    (unless (eq tick (buffer-chars-modified-tick source))
      (user-error "Source changed.  Press g to check again"))
    (djot--visit-link source (button-get button 'djot-beg))))

(defvar-keymap djot--lint-map
  :parent special-mode-map
  "g" #'djot-lint
  "TAB" #'forward-button
  "<backtab>" #'backward-button)

(defun djot--lint-display (problems)
  "List PROBLEMS in a read-only buffer belonging to the current buffer."
  (unless (and (buffer-live-p djot--lint-report)
               (not (buffer-base-buffer djot--lint-report))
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
      (widen)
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
  "Check the entire current Djot buffer for lint issues.
Check links, images, footnotes, local anchors, orphan captions and
tight-list omitted paragraph attributes without accessing external
resources.  In the report, press RET to visit a finding, \\[xref-go-back]
to return, g to refresh and q to quit."
  (interactive)
  (let* ((report (and djot--lint-source
                      (or (buffer-base-buffer) (current-buffer))))
         (from-report (and report
                           (not (buffer-local-value 'buffer-file-name report))
                           report))
         (source (if report
                     (buffer-local-value 'djot--lint-source report)
                   (current-buffer))))
    (unless (buffer-live-p source)
      (user-error "The Djot source buffer has been killed"))
    (unless (with-current-buffer source (derived-mode-p 'djot-mode))
      (if from-report
          (user-error "The Djot source buffer is no longer in `djot-mode'")
        (user-error "Current buffer is not in `djot-mode'")))
    (pop-to-buffer
     (with-current-buffer source
       (when (and from-report
                  (not (buffer-base-buffer from-report))
                  (not (buffer-local-value 'buffer-file-name from-report)))
         (setq djot--lint-report from-report))
       (save-excursion
         (save-match-data
           (save-restriction
             (widen)
             (djot--lint-display (djot--lint-collect)))))))))

(provide 'djot-mode-nav)
;;; djot-mode-nav.el ends here
