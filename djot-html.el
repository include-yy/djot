;;; djot-html.el --- HTML5 renderer for Djot -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Single-pass streaming HTML5 renderer, standalone HTML5 page exporter,
;; and interactive preview/export commands for `djot'.
;;
;; All entry points accept per-call `options' plists merged key by key
;; over `djot-html-options' (with page-level fallback to `djot-export-*').
;; Rendering consumes read-only event lists or live Pull parsers without
;; mutating shared cells, and recovers open containers on mid-stream Pull
;; handoff.  Buffer previews roll back atomically on failure; file commands
;; stage output beside the destination before atomic replacement.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot)

(declare-function djot-buffer-events "djot-incremental" ())

;;;; Customization

;; Global default rendering options (`djot-html-options') and standalone
;; page defaults (`djot-export-*').  Effective precedence for each key is:
;; explicit per-call `options' > `djot-html-options' > `djot-export-*'.

(defcustom djot-html-options nil
  "Default rendering options plist shared by Djot HTML entry points.
Per-call OPTIONS arguments override individual keys (including explicit
nil to disable an inherited callback or export option).  Page-specific
keys (`:title', `:default-title', `:lang', `:viewport', `:head',
`:preamble', `:postamble') affect standalone exports only and take
precedence over the `djot-export-*' custom variables.  Bind with `let'
or pass explicit OPTIONS to vary settings per command or project."
  :type 'plist
  :group 'djot)

(defcustom djot-export-language nil
  "Default language tag for the `<html lang=\"...\">' attribute in exports.
Plain text; escaped as an HTML attribute when non-nil and non-empty."
  :type '(choice (const :tag "None" nil)
                 (string :tag "Language tag"))
  :group 'djot)

(defcustom djot-export-viewport "width=device-width, initial-scale=1"
  "Default content for `<meta name=\"viewport\" content=\"...\">' in exports.
Plain text; escaped as an HTML attribute when non-nil and non-empty.
When nil or empty, omit the viewport meta tag."
  :type '(choice (const :tag "None" nil)
                 (string :tag "Viewport content"))
  :group 'djot)

(defcustom djot-export-head nil
  "Raw HTML inserted verbatim inside `<head>' after `<title>' on export."
  :type '(choice (const :tag "None" nil)
                 (string :tag "Raw HTML"))
  :group 'djot)

(defcustom djot-export-preamble nil
  "Raw HTML inserted verbatim at the start of `<body>' before document HTML."
  :type '(choice (const :tag "None" nil)
                 (string :tag "Raw HTML"))
  :group 'djot)

(defcustom djot-export-postamble nil
  "Raw HTML inserted verbatim at the end of `<body>' after document HTML."
  :type '(choice (const :tag "None" nil)
                 (string :tag "Raw HTML"))
  :group 'djot)

;;;; Escaping and Attributes

;; Byte-level HTML text/attribute escaping and `HTML-02' ASCII
;; case-insensitive attribute folding.  Input event alists are read-only;
;; case folding mutates only freshly allocated list cells.

(defsubst djot--escape-html-str (str)
  "Return STR with `&', `<', and `>' escaped as HTML entities."
  ;; Three 1-byte `string-search' calls hit C `memchr' directly on UTF-8 bytes
  ;; without decoding multibyte characters in the regex engine.
  (when (string-search "&" str)
    (setq str (string-replace "&" "&amp;" str)))
  (when (string-search "<" str)
    (setq str (string-replace "<" "&lt;" str)))
  (when (string-search ">" str)
    (setq str (string-replace ">" "&gt;" str)))
  str)

(defsubst djot--escape-attr-str (str)
  "Return STR with `&', `<', `>', and `\"' escaped for HTML attributes."
  (setq str (djot--escape-html-str str))
  (when (string-search "\"" str)
    (setq str (string-replace "\"" "&quot;" str)))
  str)

(defsubst djot--push-attr (attr out)
  "Push one escaped HTML attribute ATTR onto reversed list OUT."
  (cons "\"" (cons (djot--escape-attr-str (cdr attr))
                   (cons "=\"" (cons (car attr) (cons " " out))))))

(defun djot--html-attr-key (name)
  "Fold ASCII capitals in NAME independently of buffer-local case tables."
  (let ((key (copy-sequence name)))
    (dotimes (i (length key))
      (let ((ch (aref key i)))
        (when (<= ?A ch ?Z)
          (aset key i (+ ch (- ?a ?A))))))
    key))

(defun djot--html-fold-attrs (attrs)
  "Merge case variants in ATTRS for one HTML tag, preserving the events.
Prefer a lowercase spelling, then the first occurrence.  Join classes
in event order, including any generated class before user classes."
  (let ((slots (make-hash-table :test #'equal))
        classes result)
    (dolist (attr attrs)
      (let* ((key (djot--html-attr-key (car attr)))
             (slot (gethash key slots)))
        ;; Only the new list spine is mutable.  Each slot points at one
        ;; of its cells, so replacing a winner keeps the initial order.
        (cond ((not slot)
               (push attr result)
               (puthash key result slots))
              ((equal key (car attr))
               (setcar slot attr)))
        (when (and (equal key "class") (not (string-empty-p (cdr attr))))
          (push (cdr attr) classes))))
    (when classes
      (let ((slot (gethash "class" slots)))
        (setcar slot (cons (caar slot) (string-join (nreverse classes) " ")))))
    (nreverse result)))

(defun djot--html-attrs (attrs &optional class)
  "Return unique HTML attributes for ATTRS with optional generated CLASS."
  ;; The parser already merges identical names, so case collisions require
  ;; either a generated CLASS or at least two entries in ATTRS.
  (let ((case-fold-search nil)
        (tail (and (or class (cdr attrs)) attrs)))
    (while (and tail (not (string-match-p "[A-Z]" (caar tail))))
      (setq tail (cdr tail)))
    (cond
     (tail (djot--html-fold-attrs
            (if class (cons (cons "class" class) attrs) attrs)))
     (class (djot--attrs-merge (list (cons "class" class)) attrs))
     (t attrs))))

(defun djot--push-attrs (attrs out &optional class)
  "Push HTML attributes ATTRS onto reversed OUT with optional CLASS."
  (dolist (attr (djot--html-attrs attrs class) out)
    (setq out (djot--push-attr attr out))))

(defmacro djot--push-open-tag (out bare-tag prefix attrs &optional suffix)
  "Push BARE-TAG when ATTRS is nil, else PREFIX + ATTRS + SUFFIX onto OUT."
  `(if ,attrs
       (setq ,out (cons ,(or suffix ">")
                        (djot--push-attrs ,attrs (cons ,prefix ,out))))
     (push ,bare-tag ,out)))

;;;; Shared Event Consumption

;; Batch refill, tight-list stack updates, literal/image-alt readers, and
;; footnote numbering shared by the HTML render loop and `djot--stream'
;; (the general-purpose handoff cursor for external streaming consumers).

(defconst djot--html-batch-lines 32
  "Estimated lines per refill, at 64 characters per line.
The parser rounds up to complete blocks without counting newlines.")

(defmacro djot--next-stream-event (cursor pstate)
  "Pop an event from CURSOR, drawing another batch from PSTATE if present."
  `(if ,cursor
       (pop ,cursor)
     (when ,pstate
       (let ((case-fold-search nil))
         (djot--parser-refill ,pstate djot--html-batch-lines))
       (let ((queue (djot--pstate-events ,pstate)))
         (when queue
           (setf (djot--pstate-events ,pstate) nil)
           (setq ,cursor (cdr queue))
           (car queue))))))

(defsubst djot--list-item-tight-p (meta)
  "Return non-nil when `list-item' plist META suppresses paragraph wrappers."
  (and (plist-get meta :tight) t))

(defsubst djot--tight-stack-update (event tight-stack)
  "Return TIGHT-STACK updated after observing container EVENT."
  (pcase (car event)
    ('start
     (pcase (cadr event)
       ('list-item
        (cons (djot--list-item-tight-p (caddr event)) tight-stack))
       ((or 'blockquote 'div) (cons nil tight-stack))
       (_ tight-stack)))
    ('end
     (if (memq (cadr event) '(list-item blockquote div))
         (cdr tight-stack)
       tight-stack))
    (_ tight-stack)))

(defsubst djot--image-has-alt-p (meta)
  "Return non-nil if image plist META should emit its collected alt text.
Unresolved named references omit alt text; empty references keep it."
  (or (plist-get meta :src) (equal (plist-get meta :reference) "")))

(defun djot--consume-image-alt (cursor pstate &optional omit)
  "Consume image description events from CURSOR and PSTATE to `(end image)'.
Nested images contribute their description to the outer alt text.
Keep symbols and non-breaking spaces in alt text without changing
heading IDs or reference keys.
Return a fresh (NEXT-CURSOR . ALT) pair.  When OMIT is non-nil, skip
all children without building text and return nil for ALT."
  (let ((depth 1) pieces event)
    (while (and (> depth 0)
                (setq event (djot--next-stream-event cursor pstate)))
      (pcase (car event)
        ('start (when (eq (cadr event) 'image) (setq depth (1+ depth))))
        ('end (when (eq (cadr event) 'image) (setq depth (1- depth))))
        (_ (unless omit
             (when-let* ((piece (pcase (car event)
                                  ('symbol (concat ":" (cadr event) ":"))
                                  ('non-breaking-space "\u00a0")
                                  (_ (djot--label-piece event)))))
               (push piece pieces))))))
    (cons cursor (unless omit (apply #'concat (nreverse pieces))))))

(defun djot--consume-text-until-end (kind cursor pstate)
  "Consume literal `str' events from CURSOR and PSTATE up to `(end KIND)'.
Return a fresh (NEXT-CURSOR . TEXT) pair."
  (let ((first (car cursor)))
    (cond
     ((and (eq (car-safe first) 'end) (eq (cadr first) kind))
      (cons (cdr cursor) ""))
     ((and (eq (car-safe first) 'str)
           (let ((second (cadr cursor)))
             (and (eq (car-safe second) 'end) (eq (cadr second) kind))))
      (cons (cddr cursor) (cadr first)))
     (t
      (let (pieces ev)
        (while (and (setq ev (djot--next-stream-event cursor pstate))
                    (not (and (eq (car ev) 'end) (eq (cadr ev) kind))))
          (when (eq (car ev) 'str)
            (push (cadr ev) pieces)))
        (cons cursor (apply #'concat (nreverse pieces))))))))

(defsubst djot--ensure-footnote-numbers (numbers pstate)
  "Return footnote table NUMBERS, initializing from PSTATE when nil."
  (or numbers
      (if pstate
          (djot--fn-numbers (djot--footnote-state pstate))
        (make-hash-table :test #'equal :size 8))))

(defun djot--number-footnote-ref (label numbers pstate)
  "Assign or look up 1-based footnote number for LABEL in NUMBERS.
When PSTATE is non-nil, enqueue unseen notes for endnote expansion.
Return negative -NUM on first sight of LABEL, or positive NUM later."
  (let ((seen (gethash label numbers)))
    (if seen
        seen
      (let ((num (1+ (hash-table-count numbers))))
        (if pstate
            (djot--record-footnote-ref pstate label)
          (puthash label num numbers))
        (- num)))))

(defun djot--stream-skip-images (cursor depth)
  "Skip DEPTH already-open images at CURSOR within a complete batch."
  (while (and cursor (> depth 0))
    (pcase (pop cursor)
      (`(start image ,_) (setq depth (1+ depth)))
      ('(end image) (setq depth (1- depth)))))
  cursor)

(defun djot--stream-sections (pstate limit)
  "Recover open sections before LIMIT in PSTATE's flat block vector.
Only an explicit handoff to a full stream needs the attributes.  Scan
back to the nearest top-level heading at each strictly smaller level."
  (let ((blocks (djot--pstate-blocks pstate)) level sections)
    (while (and (> limit 0) (not (eq level 1)))
      (setq limit (1- limit))
      (let ((ir (aref blocks limit)))
        (when (eq (djot--ir-kind ir) 'heading)
          (let* ((hm (djot--ir-meta ir))
                 (next (djot--heading-meta-level hm)))
            (when (and (not (djot--heading-meta-nested-p hm))
                       (or (null level) (< next level)))
              (setq level next)
              (push (cons 'section
                          (if (djot--heading-meta-explicit-id hm)
                              (djot--ir-attrs ir)
                            (list (cons "id" (djot--heading-meta-id hm)))))
                    sections))))))
    (nreverse sections)))

(defun djot--stream-outer-openers (pstate batch)
  "Recover containers opened before PSTATE's current Pull BATCH."
  (let ((index (djot--pstate-cursor pstate))
        (notes (djot--pstate-footnotes pstate)))
    (pcase (djot--pstate-phase pstate)
      ('blocks
       ;; A public Pull refill produces a single complete top-level block.
       ;; A heading occupies one IR slot; replay its events below instead.
       (when (djot--pstate-sections pstate)
         (djot--stream-sections pstate (if batch (1- index) index))))
      ('footnotes
       (cond
        ;; The final section closers form a batch after the last block.
        ((equal (car batch) '(end section))
         (djot--stream-sections pstate index))
        ((and notes (> (djot--fn-next-num notes) 1)
              (not (eq (cadar batch) 'footnote-section)))
         '((footnote-section))))))))

(cl-defstruct (djot--stream
               (:type vector) (:copier nil)
               (:constructor djot--make-stream
                   (cursor pstate openers tight-stack fn-nums)))
  "Consumer with a snapshot of OPENERS at handoff, innermost first."
  cursor pstate openers tight-stack fn-nums first-label)

(defun djot--stream-create (source)
  "Take over a string, event list or Pull parser SOURCE exclusively.
OPENERS records (KIND . META) at handoff.  An image already entered
by the caller is skipped as a unit, including any nested images."
  (let* ((events (if (stringp source) (djot-parser-create source) source))
         (pstate (and (djot-parser-p events) (djot-parser--state events)))
         (cursor (if pstate (djot--pstate-events pstate) events))
         (batch (and pstate (djot--pstate-batch-head pstate)))
         (openers (and pstate (djot--stream-outer-openers pstate batch)))
         (images 0) tight)
    (while (and batch (not (eq batch cursor)))
      (let* ((ev (pop batch)) (kind (cadr ev)))
        (cond
         ((eq kind 'image)
          (setq images (if (eq (car ev) 'start) (1+ images) (1- images))))
         ((zerop images)
          (setq tight (djot--tight-stack-update ev tight))
          (pcase (car ev)
            ('start (push (cons kind (caddr ev)) openers))
            ('end (pop openers)))))))
    (when pstate
      (setf (djot--pstate-batch-head pstate) nil
            (djot--pstate-events pstate) nil))
    (when (> images 0)
      (setq cursor (djot--stream-skip-images cursor images)))
    (let ((notes (and pstate (djot--pstate-footnotes pstate))))
      (djot--make-stream cursor pstate openers tight
                         (and notes (djot--fn-numbers notes))))))

(defsubst djot--stream-tight-p (stream)
  "Return non-nil if STREAM suppresses paragraph wrappers here."
  (car (djot--stream-tight-stack stream)))

(defun djot--stream-next (stream)
  "Read one event from STREAM and register any footnote automatically."
  (let* ((cursor (djot--stream-cursor stream))
         (pstate (djot--stream-pstate stream))
         (ev (djot--next-stream-event cursor pstate)))
    (setf (djot--stream-cursor stream) cursor
          (djot--stream-first-label stream) nil)
    (pcase (car ev)
      ((or 'start 'end)
       (setf (djot--stream-tight-stack stream)
             (djot--tight-stack-update ev (djot--stream-tight-stack stream))))
      ('footnote-ref
       (let* ((nums (djot--ensure-footnote-numbers
                     (djot--stream-fn-nums stream) pstate))
              (label (cadr ev)))
         (setf (djot--stream-fn-nums stream) nums)
         (when (< (djot--number-footnote-ref label nums pstate) 0)
           (setf (djot--stream-first-label stream) label)))))
    ev))

(defun djot--stream-footnote-ref (stream label)
  "Look up a previously read footnote LABEL in STREAM.
Return -NUM immediately after its first reference and +NUM thereafter."
  (when-let* ((nums (djot--stream-fn-nums stream))
              (num (gethash label nums)))
    (if (equal label (djot--stream-first-label stream)) (- num) num)))

(defun djot--stream-image-alt (stream)
  "Consume an opened image in STREAM and return its plain alt text."
  (let ((res (djot--consume-image-alt (djot--stream-cursor stream)
                                      (djot--stream-pstate stream))))
    (setf (djot--stream-cursor stream) (car res))
    (cdr res)))

(defun djot--stream-read-text (stream end-kind)
  "Consume literal text in STREAM through the matching END-KIND."
  (let ((res (djot--consume-text-until-end end-kind
                                           (djot--stream-cursor stream)
                                           (djot--stream-pstate stream))))
    (setf (djot--stream-cursor stream) (car res))
    (cdr res)))

;;;; Options and Extension Callbacks

;; Upfront option validation, non-mutating two-layer plist merging, and
;; isolated callback dispatch.  Callbacks receive private copies of strings
;; and attribute alists, run with buffer/restriction/match-data restored,
;; and return plain strings stripped of Emacs text properties.

(defsubst djot--check-options-plist (options)
  "Validate that OPTIONS is a proper even-length plist and return it."
  (unless (plistp options)
    (signal 'wrong-type-argument (list 'plistp options)))
  options)

(defsubst djot--check-optional-string (value)
  "Validate that VALUE is nil or a string and return it."
  (when (and value (not (stringp value)))
    (signal 'wrong-type-argument (list 'stringp value)))
  value)

(defsubst djot--plist-default (plist prop default)
  "Return PROP from PLIST if explicitly present, else DEFAULT."
  (let ((cell (plist-member plist prop)))
    (if cell (cadr cell) default)))

(defsubst djot--html-handler (options key)
  "Return the optional function for KEY in rendering OPTIONS."
  (let ((fn (and options (plist-get options key))))
    (when (and fn (not (functionp fn)))
      (signal 'wrong-type-argument (list 'functionp fn)))
    fn))

(defun djot--merge-html-options (options)
  "Validate and merge per-call OPTIONS over `djot-html-options'."
  (djot--check-options-plist options)
  (let* ((defaults (djot--check-options-plist djot-html-options))
         (merged (cond
                  ((null defaults) options)
                  ((null options) defaults)
                  (t (append options defaults)))))
    (when merged
      (djot--html-handler merged :symbol-handler)
      (djot--html-handler merged :math-handler)
      (djot--html-handler merged :code-highlighter)
      (djot--html-handler merged :raw-handler)
      (djot--html-handler merged :url-handler))
    merged))

(defsubst djot--resolve-html-options (options)
  "Return effective rendering options for OPTIONS and `djot-html-options'."
  (if (and (null options) (null djot-html-options))
      nil
    (djot--merge-html-options options)))

(defsubst djot--export-option-string (options prop default)
  "Resolve page option PROP from OPTIONS or DEFAULT and check its type."
  (djot--check-optional-string (djot--plist-default options prop default)))

(defun djot--resolve-export-options (options &optional fallback-title)
  "Resolve and validate export OPTIONS with optional FALLBACK-TITLE."
  (let ((opts (djot--resolve-html-options options)))
    (when (and fallback-title
               (not (or (plist-member opts :title)
                        (plist-member opts :default-title))))
      (setq opts (cons :default-title (cons fallback-title opts))))
    (djot--check-optional-string (plist-get opts :title))
    (djot--check-optional-string (plist-get opts :default-title))
    (djot--export-option-string opts :lang djot-export-language)
    (djot--export-option-string opts :viewport djot-export-viewport)
    (djot--export-option-string opts :head djot-export-head)
    (djot--export-option-string opts :preamble djot-export-preamble)
    (djot--export-option-string opts :postamble djot-export-postamble)
    opts))

(defun djot--html-copy-argument (arg)
  "Copy a string or attribute alist ARG before calling an extension."
  (cond
   ((stringp arg) (copy-sequence arg))
   ((consp arg)
    (mapcar (lambda (attr)
              (cons (copy-sequence (car attr))
                    (copy-sequence (cdr attr))))
            arg))
   (t arg)))

(defun djot--html-call (fn &rest args)
  "Call FN on private copies of ARGS, restoring the rendering context."
  (save-excursion
    (save-restriction
      (save-match-data
        (apply fn (mapcar #'djot--html-copy-argument args))))))

(defun djot--html-string (value)
  "Validate an extension VALUE and discard its text properties."
  (when (djot--check-optional-string value)
    (djot--plain-string value)))

(defun djot--html-rewrite-url (fn url kind attrs)
  "Rewrite the derived URL of KIND with FN, before merging ATTRS."
  (or (djot--html-string (djot--html-call fn url kind attrs)) url))

;;;; Element Helpers

;; Per-construct tag builders that push reversed HTML chunks onto `out'.
;; Grouped by construct: sections/headings, lists, table cells, links and
;; images, code/math literals, and footnote references/backlinks.

(defconst djot--heading-bare-open-tags
  ["" "<h1>" "<h2>" "<h3>" "<h4>" "<h5>" "<h6>"]
  "Pre-built bare opening heading tags indexed by level.")

(defconst djot--heading-open-tags
  ["" "<h1" "<h2" "<h3" "<h4" "<h5" "<h6"]
  "Pre-built opening heading tag prefixes indexed by level.")

(defconst djot--heading-close-tags
  ["" "</h1>\n" "</h2>\n" "</h3>\n" "</h4>\n" "</h5>\n" "</h6>\n"]
  "Pre-built closing heading tags indexed by level.")

(defun djot--push-section-open (meta out)
  "Push a `<section>' opener for attribute alist META onto OUT."
  (if (and meta (null (cdr meta)) (string= (caar meta) "id"))
      (cons "\">\n" (cons (djot--escape-attr-str (cdar meta))
                          (cons "<section id=\"" out)))
    (djot--push-open-tag out "<section>\n" "<section" meta ">\n")
    out))

(defun djot--push-heading-open (lvl attrs out)
  "Push a level LVL heading opener with ATTRS onto OUT."
  (if (and (null attrs) (<= lvl 6))
      (cons (aref djot--heading-bare-open-tags lvl) out)
    (push (if (<= lvl 6)
              (aref djot--heading-open-tags lvl)
            (format "<h%d" lvl))
          out)
    (when attrs (setq out (djot--push-attrs attrs out)))
    (cons ">" out)))

(defsubst djot--heading-close-string (lvl)
  "Return the closing heading tag string for level LVL."
  (if (<= lvl 6)
      (aref djot--heading-close-tags lvl)
    (format "</h%d>\n" lvl)))

(defsubst djot--html-list-tag (kind)
  "Return the HTML tag shared by list rendering and Pull resume for KIND."
  (pcase kind ('definition 'dl) ('ordered 'ol) (_ 'ul)))

(defun djot--push-list-open (meta kind out)
  "Push the list opener for plist META and list KIND onto OUT."
  (let ((attrs (plist-get meta :attrs)))
    (pcase kind
      ('definition
       (djot--push-open-tag out "<dl>\n" "<dl" attrs ">\n"))
      ('ordered
       (let ((start (plist-get meta :start))
             (type (pcase (plist-get meta :style)
                     ('lower-alpha "a")
                     ('upper-alpha "A")
                     ('lower-roman "i")
                     ('upper-roman "I")))
             defaults)
         (when type (push (cons "type" type) defaults))
         (when (and start (not (eq start 1)))
           (push (cons "start" (number-to-string start)) defaults))
         (when defaults
           (setq attrs (djot--attrs-merge defaults attrs)))
         (djot--push-open-tag out "<ol>\n" "<ol" attrs ">\n")))
      ('task
       (if attrs
           (setq out (cons ">\n"
                           (djot--push-attrs attrs (cons "<ul" out)
                                             "task-list")))
         (push "<ul class=\"task-list\">\n" out)))
      (_ (djot--push-open-tag out "<ul>\n" "<ul" attrs ">\n")))
    out))

(defsubst djot--list-item-open-string (task)
  "Return the opening `<li>' string for TASK."
  (pcase task
    ('checked
     "<li>\n<input disabled=\"\" type=\"checkbox\" checked=\"\"/>\n")
    ('unchecked
     "<li>\n<input disabled=\"\" type=\"checkbox\"/>\n")
    (_ "<li>\n")))

(defsubst djot--list-close-string (tag)
  "Return the closing list tag string for TAG (`ul', `ol', or `dl')."
  (pcase tag
    ('ul "</ul>\n")
    ('ol "</ol>\n")
    (_ "</dl>\n")))

(defsubst djot--html-ends-newline-p (out &optional flushed)
  "Return non-nil if reversed output list OUT (or FLUSHED) ends with a newline."
  (let ((p (or out flushed))
        (second (and out flushed))
        (res nil))
    (while p
      (let* ((s (car p)) (n (length s)))
        (if (> n 0)
            (setq res (eq (aref s (1- n)) ?\n) p nil)
          (setq p (or (cdr p)
                      (prog1 second (setq second nil)))))))
    res))

(defsubst djot--html-cell-tag (meta)
  "Return the HTML tag for a table cell with META."
  (if (plist-get meta :head) 'th 'td))

(defsubst djot--cell-open-string (tag align)
  "Return the opening HTML string for table cell TAG and ALIGN."
  (if (eq tag 'th)
      (pcase align
        ('left "<th style=\"text-align: left;\">")
        ('center "<th style=\"text-align: center;\">")
        ('right "<th style=\"text-align: right;\">")
        (_ "<th>"))
    (pcase align
      ('left "<td style=\"text-align: left;\">")
      ('center "<td style=\"text-align: center;\">")
      ('right "<td style=\"text-align: right;\">")
      (_ "<td>"))))

(defun djot--push-link-open (meta out &optional url-fn)
  "Push a link opener for META onto OUT, rewriting `:href' via URL-FN."
  (let ((href (plist-get meta :href))
        (attrs (plist-get meta :attrs)))
    (when (and url-fn href)
      (setq href (djot--html-rewrite-url url-fn href 'link attrs)))
    (cond
     (attrs
      (when href
        (setq attrs (djot--attrs-merge (list (cons "href" href)) attrs)))
      (cons ">" (djot--push-attrs attrs (cons "<a" out))))
     (href
      (cons "\">" (cons (djot--escape-attr-str href)
                        (cons "<a href=\"" out))))
     (t (cons "<a>" out)))))

(defun djot--push-image (meta cursor pstate out &optional url-fn)
  "Push an image for META onto OUT, consuming CURSOR and PSTATE.
Apply URL-FN to the derived source and return (NEXT-CURSOR . OUT)."
  (let* ((has-alt (djot--image-has-alt-p meta))
         (res (djot--consume-image-alt cursor pstate (not has-alt)))
         (src (plist-get meta :src))
         (attrs (plist-get meta :attrs)))
    (when (and url-fn src)
      (setq src (djot--html-rewrite-url url-fn src 'image attrs)))
    (when has-alt
      (let* ((alt (cons "alt" (cdr res)))
             (defaults (if src (list alt (cons "src" src)) (list alt))))
        (setq attrs (djot--attrs-merge defaults attrs))))
    ;; Reuse our own result pair.  Never modify a cell of the input.
    (setcdr res (cons ">" (djot--push-attrs attrs (cons "<img" out))))
    res))

(defun djot--push-code-block-open (meta out)
  "Push `<pre><code>' opener for code-block plist META onto OUT."
  (let* ((lang (plist-get meta :lang))
         (attrs (plist-get meta :attrs))
         (has-lang (and lang (not (string-empty-p lang)))))
    (if (and (null attrs) (not has-lang))
        (cons "<pre><code>" out)
      (djot--push-open-tag out "<pre>" "<pre" attrs)
      (if has-lang
          (cons "\">" (cons (djot--escape-attr-str lang)
                            (cons "<code class=\"language-" out)))
        (cons "<code>" out)))))

(defun djot--push-math-open (meta display-p out)
  "Push a math opener for META onto OUT, using display math if DISPLAY-P."
  (if meta
      (let* ((cls (if display-p "math display" "math inline"))
             (delim (if display-p ">\\[" ">\\(")))
        (cons delim (djot--push-attrs meta (cons "<span" out) cls)))
    (cons (if display-p
              "<span class=\"math display\">\\["
            "<span class=\"math inline\">\\(")
          out)))

(defun djot--push-custom-literal (kind meta cursor pstate escape fn out)
  "Render a code or math KIND with META using FN, CURSOR and PSTATE.
Apply ESCAPE on fallback.  Return (NEXT-CURSOR . OUT)."
  (let* ((res (djot--consume-text-until-end kind cursor pstate))
         (text (cdr res))
         (code (eq kind 'code-block))
         (display (eq kind 'display-math))
         (value (if code
                    (djot--html-call fn text (or (plist-get meta :lang) "")
                                     (plist-get meta :attrs))
                  (djot--html-call fn text display meta)))
         (inner (and code (eq (car-safe value) 'code)
                     (stringp (cdr value)))))
    (cond
     ((and value (not inner))
      (let ((html (djot--html-string value)))
        (unless (string-empty-p html) (push html out))))
     (t
      (setq out (if code (djot--push-code-block-open meta out)
                  (djot--push-math-open meta display out)))
      (let ((body (cond (inner (djot--plain-string (cdr value)))
                        (escape (djot--escape-html-str text))
                        (t text))))
        (unless (string-empty-p body) (push body out)))
      (push (if code "</code></pre>\n"
              (if display "\\]</span>" "\\)</span>"))
            out)))
    (setcdr res out)
    res))

(defun djot--push-note-reference (event numbers pstate out)
  "Push a footnote reference EVENT onto OUT, numbering in NUMBERS.
When rendering a live PSTATE, also enqueue the note for the footer.
Keep the first anchor's generated ID for backlinks.  A separate user
ID goes on its superscript.  Later anchors need no generated ID."
  (let* ((label (cadr event))
         (attrs (djot--html-attrs (caddr event)))
         (code (djot--number-footnote-ref label numbers pstate))
         (seen (> code 0))
         (num (abs code))
         (target (format "fnref%d" num))
         user-id)
    (push "<a" out)
    (unless seen
      (push " id=\"" out)
      (push target out)
      (push "\"" out))
    (push (format " href=\"#fn%d\" role=\"doc-noteref\"" num) out)
    (dolist (attr attrs)
      (pcase (djot--html-attr-key (car attr))
        ((or "href" "role") nil)
        ("id"
         (unless (or (equal (cdr attr) target)
                     (equal (cdr attr) (format "fn%d" num)))
           (if seen (setq out (djot--push-attr attr out))
             (setq user-id attr))))
        (_ (setq out (djot--push-attr attr out)))))
    (push "><sup" out)
    (when user-id
      (setq out (djot--push-attr user-id out)))
    (cons "</sup></a>" (cons (number-to-string num) (cons ">" out)))))

(defun djot--push-note-end (num out)
  "Push the backlink for NUM and close the footnote item onto OUT."
  (let ((backlink (format (concat "<a href=\"#fnref%d\""
                                  " role=\"doc-backlink\">\u21a9\ufe0e</a>")
                          num))
        (base out)
        (in-para nil))
    (cond
     ((equal (car out) "</p>\n")
      (setq base (cdr out) in-para t))
     (out
      ;; Collect at most 5 trailing characters across pieces (for raw HTML).
      (let ((p out) (need 5) taken)
        (while (and p (> need 0))
          (let ((s (car p)))
            (push s taken)
            (setq need (- need (length s)) p (cdr p))))
        (when (<= need 0)
          (let* ((joined (apply #'concat taken))
                 (len (length joined)))
            (when (string-suffix-p "</p>\n" joined)
              (setq base (if (> len 5)
                             (cons (substring joined 0 (- len 5)) p)
                           p)
                    in-para t)))))))
    (unless in-para
      (push "<p>" base))
    (cons "</p>\n</li>\n" (cons backlink base))))

;;;; Pull Handoff and Core Render Loop

;; Mid-stream Pull batch state recovery, non-destructive heading `<title>'
;; lookahead, compile-time `pcase' tag tables, and bounded-chunk HTML5
;; streaming serialization.

(defconst djot--html-flush-threshold 1024
  "Event count before compacting the reversed output list into one chunk.")

(cl-defstruct (djot--resume
               (:type vector) (:copier nil)
               (:constructor djot--make-resume (cursor closers tight)))
  "Recovered HTML render state [CURSOR CLOSERS TIGHT]."
  cursor closers tight)

(defun djot--html-resume (batch cursor)
  "Recover HTML state for the unread tail CURSOR of Pull BATCH.
Return [cursor close-stack tight-stack].  Whole blocks fit in
one batch, so the openers needed here all belong to this batch."
  (let ((tight nil) (images 0) closers)
    (while (and batch (not (eq batch cursor)))
      (let* ((ev (pop batch)) (kind (cadr ev)) (meta (caddr ev)))
        (pcase (car ev)
          ('start
           (pcase kind
             ('heading (push (plist-get meta :level) closers))
             ('footnote-item (push (plist-get meta :num) closers))
             ('table-cell (push (djot--html-cell-tag meta) closers))
             ('list (push (djot--html-list-tag (plist-get meta :kind)) closers))
             ('list-item
              (push (djot--list-item-tight-p meta) tight))
             ((or 'blockquote 'div) (push nil tight))
             ('image (setq images (1+ images)))))
          ('end
           (pcase kind
             ((or 'heading 'footnote-item 'table-cell 'list) (pop closers))
             ((or 'list-item 'blockquote 'div) (pop tight))
             ('image (setq images (1- images))))))))
    ;; An image is emitted at its opener.  Its description contributes
    ;; only to alt text, including any nested images.
    (when (> images 0)
      (setq cursor (djot--stream-skip-images cursor images)))
    (djot--make-resume cursor closers tight)))

(defun djot--events-plain-text (events)
  "Extract typographic text from EVENTS for the HTML page title."
  (if (and events (null (cdr events)) (eq (caar events) 'str))
      (cadar events)
    (mapconcat
     (lambda (ev)
       (pcase ev
         (`(str ,s) s)
         ((or `(softbreak) `(hardbreak)) " ")
         (`(non-breaking-space) "\u00a0")
         (`(left-single-quote . ,_) "\u2018")
         (`(right-single-quote . ,_) "\u2019")
         (`(left-double-quote . ,_) "\u201c")
         (`(right-double-quote . ,_) "\u201d")
         (`(ellipses) "\u2026")
         (`(en-dash) "\u2013")
         (`(em-dash) "\u2014")
         (`(symbol ,s) (concat ":" s ":"))
         (_ "")))
     events "")))

(defun djot--html-consider-title (titles level cursor)
  "Update TITLES (FIRST-H1 . FALLBACK) from a LEVEL heading at CURSOR.
Each Pull batch contains a whole block, including the heading end.
Read ahead locally without moving the renderer's cursor."
  (when (and (not (car titles)) (or (= level 1) (not (cdr titles))))
    (let (inner)
      (while (and cursor (not (equal (car cursor) '(end heading))))
        (push (pop cursor) inner))
      (let ((text (string-trim (djot--events-plain-text (nreverse inner)))))
        (unless (string-empty-p text)
          (if (= level 1) (setcar titles text) (setcdr titles text)))))))

(eval-and-compile
  (defconst djot--html-simple-tags
    '((emphasis    "<em>"           "<em"         nil   "</em>")
      (strong      "<strong>"       "<strong"     nil   "</strong>")
      (code        "<code>"         "<code"       nil   "</code>")
      (span        "<span>"         "<span"       nil   "</span>")
      (table       "<table>\n"      "<table"      ">\n" "</table>\n")
      (caption     "<caption>"      "<caption"    nil   "</caption>\n")
      (mark        "<mark>"         "<mark"       nil   "</mark>")
      (insert      "<ins>"          "<ins"        nil   "</ins>")
      (delete      "<del>"          "<del"        nil   "</del>")
      (superscript "<sup>"          "<sup"        nil   "</sup>")
      (subscript   "<sub>"          "<sub"        nil   "</sub>"))
    "Simple HTML tags: (TAG BARE-OPEN ATTR-PREFIX SUFFIX CLOSE).")

  (defconst djot--html-fixed-opens
    '((term             . "<dt>")
      (definition       . "<dd>\n")
      (table-row        . "<tr>\n")
      (footnote-section . "<section role=\"doc-endnotes\">\n<hr>\n<ol>\n"))
    "Fixed HTML opening strings for attribute-free containers.")

  (defconst djot--html-fixed-closes
    '((link             . "</a>")
      (section          . "</section>\n")
      (code-block       . "</code></pre>\n")
      (term             . "</dt>\n")
      (definition       . "</dd>\n")
      (table-row        . "</tr>\n")
      (footnote-section . "</ol>\n</section>\n")
      (inline-math      . "\\)</span>")
      (display-math     . "\\]</span>"))
    "Fixed HTML closing strings for containers with custom openers.")

  (defconst djot--html-leaf-strings
    '((softbreak          . "\n")
      (hardbreak          . "<br>\n")
      (non-breaking-space . "&nbsp;")
      (left-single-quote  . "\u2018")
      (right-single-quote . "\u2019")
      (left-double-quote  . "\u201c")
      (right-double-quote . "\u201d")
      (ellipses           . "\u2026")
      (en-dash            . "\u2013")
      (em-dash            . "\u2014"))
    "Fixed HTML strings for stateless inline leaf events."))

(defmacro djot--html-pcase-start (tag-expr out-var meta-var &rest custom)
  "Compile-time `pcase' over `start' TAG-EXPR pushing into OUT-VAR.
Uses META-VAR for attribute alists.  CUSTOM clauses precede
`djot--html-simple-tags' and `djot--html-fixed-opens'."
  `(pcase ,tag-expr
     ,@custom
     ,@(mapcar (lambda (row)
                 (let ((tag (nth 0 row))
                       (bare (nth 1 row))
                       (prefix (nth 2 row))
                       (suffix (nth 3 row)))
                   `(',tag (djot--push-open-tag
                            ,out-var ,bare ,prefix ,meta-var
                            ,@(when suffix (list suffix))))))
               djot--html-simple-tags)
     ,@(mapcar (lambda (pair)
                 `(',(car pair) (push ,(cdr pair) ,out-var)))
               djot--html-fixed-opens)))

(defmacro djot--html-pcase-end (tag-expr out-var &rest custom)
  "Compile-time `pcase' over `end' TAG-EXPR pushing into OUT-VAR.
CUSTOM clauses precede `djot--html-simple-tags' and
`djot--html-fixed-closes'."
  `(pcase ,tag-expr
     ,@custom
     ,@(mapcar (lambda (row)
                 `(',(nth 0 row) (push ,(nth 4 row) ,out-var)))
               djot--html-simple-tags)
     ,@(mapcar (lambda (pair)
                 `(',(car pair) (push ,(cdr pair) ,out-var)))
               djot--html-fixed-closes)))

(defmacro djot--html-pcase-event (kind-expr out-var &rest custom)
  "Compile-time `pcase' over KIND-EXPR pushing leaf strings into OUT-VAR.
CUSTOM clauses precede `djot--html-leaf-strings'."
  `(pcase ,kind-expr
     ,@custom
     ,@(mapcar (lambda (pair)
                 `(',(car pair) (push ,(cdr pair) ,out-var)))
               djot--html-leaf-strings)))

(defun djot--render-html-string (events &optional titles options)
  "Render EVENTS (a list or Pull parser) into an HTML5 fragment string.
When TITLES is a cons cell `(FIRST-H1 . FALLBACK)', record heading
candidates for automatic page titles.  Optional plist OPTIONS enables
rendering callbacks (see `djot-events-to-html')."
  (let* ((case-fold-search nil)
         ;; Resolve and validate before taking ownership of a Pull queue.
         (symbol-fn (djot--html-handler options :symbol-handler))
         (math-fn (djot--html-handler options :math-handler))
         (code-fn (djot--html-handler options :code-highlighter))
         (raw-fn (djot--html-handler options :raw-handler))
         (url-fn (djot--html-handler options :url-handler))
         ;; Only openers that need data at close time push here.  Their
         ;; closers pop a heading level, list or cell tag, or footnote number.
         ;; Keep both directions in sync with `djot--html-resume'.
         (close-stack nil)
         (tight-stack nil)
         (pstate (and (djot-parser-p events) (djot-parser--state events)))
         (need-escape
          (or (null pstate)
              (let ((s (djot--ctx-src (djot--pstate-ctx pstate))))
                (or (string-search "&" s)
                    (string-search "<" s)
                    (string-search ">" s)))))
         fn-nums
         ;; Take the parser's queue.  Advance a local list cursor
         ;; without changing any cells shared with the caller.
         (cursor (if pstate
                     (prog1 (djot--pstate-events pstate)
                       (setf (djot--pstate-events pstate) nil))
                   events))
         (out nil)
         (flushed nil)
         (chunk-n 0)
         (ev nil))
    (when (and pstate (djot--pstate-batch-head pstate))
      (let ((state (djot--html-resume (djot--pstate-batch-head pstate)
                                      cursor)))
        (setf (djot--pstate-batch-head pstate) nil)
        (setq cursor (djot--resume-cursor state)
              close-stack (djot--resume-closers state)
              tight-stack (djot--resume-tight state))))
    (while (setq ev (djot--next-stream-event cursor pstate))
      (djot--html-pcase-event (car ev) out
        ('str
         (push (if need-escape
                   (djot--escape-html-str (cadr ev))
                 (cadr ev))
               out))
        ('start
         (let ((meta (caddr ev)))
           (djot--html-pcase-start (cadr ev) out meta
             ('paragraph
              (unless (car tight-stack)
                (djot--push-open-tag out "<p>" "<p" meta)))
             ('link (setq out (djot--push-link-open meta out url-fn)))
             ('section (setq out (djot--push-section-open meta out)))
             ('heading
              (let ((lvl (plist-get meta :level)))
                (setq out (djot--push-heading-open
                           lvl (plist-get meta :attrs) out))
                (when titles
                  (djot--html-consider-title titles lvl cursor))
                (push lvl close-stack)))
             ('code-block
              (if code-fn
                  (let ((res (djot--push-custom-literal
                              'code-block meta cursor pstate
                              need-escape code-fn out)))
                    (setq cursor (car res) out (cdr res)))
                (setq out (djot--push-code-block-open meta out))))
             ('list
              (let ((kind (plist-get meta :kind)))
                (setq out (djot--push-list-open meta kind out))
                (push (djot--html-list-tag kind) close-stack)))
             ('list-item
              (push (djot--list-item-open-string (plist-get meta :task)) out)
              (push (djot--list-item-tight-p meta) tight-stack))
             ('blockquote
              (djot--push-open-tag out "<blockquote>\n" "<blockquote"
                                   meta ">\n")
              (push nil tight-stack))
             ('div
              (djot--push-open-tag out "<div>\n" "<div" meta ">\n")
              (push nil tight-stack))
             ('table-cell
              (let ((tag (djot--html-cell-tag meta)))
                (push (djot--cell-open-string tag (plist-get meta :align)) out)
                (push tag close-stack)))
             ('footnote-item
              (let ((num (plist-get meta :num)))
                (push (format "<li id=\"fn%d\">\n" num) out)
                (push num close-stack)))
             ((or 'inline-math 'display-math)
              (if math-fn
                  (let ((res (djot--push-custom-literal
                              (cadr ev) meta cursor pstate
                              need-escape math-fn out)))
                    (setq cursor (car res) out (cdr res)))
                (setq out (djot--push-math-open
                           meta (eq (cadr ev) 'display-math) out))))
             ('image
              (let ((res (djot--push-image meta cursor pstate out url-fn)))
                (setq cursor (car res) out (cdr res)))))))
        ('end
         (djot--html-pcase-end (cadr ev) out
           ('paragraph
            (push (if (car tight-stack) "\n" "</p>\n") out))
           ('heading
            (push (djot--heading-close-string (pop close-stack)) out))
           ('list
            (push (djot--list-close-string (pop close-stack)) out))
           ('list-item
            (pop tight-stack)
            (push (if (djot--html-ends-newline-p out flushed)
                      "</li>\n" "\n</li>\n")
                  out))
           ('blockquote
            (pop tight-stack)
            (push "</blockquote>\n" out))
           ('div
            (pop tight-stack)
            (push "</div>\n" out))
           ('table-cell
            (push (if (eq (pop close-stack) 'th) "</th>\n" "</td>\n") out))
           ('footnote-item
            (setq out (djot--push-note-end (pop close-stack) out)))))
        ('symbol
         (if-let* (symbol-fn
                   (html (djot--html-string
                          (djot--html-call symbol-fn (cadr ev)))))
             (unless (string-empty-p html) (push html out))
           (setq out (cons ":" (cons (djot--escape-html-str (cadr ev))
                                     (cons ":" out))))))
        ((or 'raw-inline 'raw-block)
         (if-let* (raw-fn
                   (html (djot--html-string
                          (djot--html-call raw-fn (cadr ev) (caddr ev)
                                           (eq (car ev) 'raw-block)))))
             (unless (string-empty-p html) (push html out))
           (when (string= (cadr ev) "html") (push (caddr ev) out))))
        ('thematic-break
         (djot--push-open-tag out "<hr>\n" "<hr" (cadr ev) ">\n"))
        ('footnote-ref
         (setq fn-nums (djot--ensure-footnote-numbers fn-nums pstate)
               out (djot--push-note-reference ev fn-nums pstate out))))
      ;; Bound peak `out' list and `apply #'concat' argument vector on large
      ;; documents.  Keep the last paragraph for `djot--push-note-end'.
      ;; Integer stack entries include both footnote numbers and heading
      ;; levels, so we also defer flushing until a heading closes.
      (setq chunk-n (1+ chunk-n))
      (when (and (>= chunk-n djot--html-flush-threshold)
                 out
                 (or (null close-stack)
                     (not (integerp (car close-stack)))))
        (push (apply #'concat (nreverse out)) flushed)
        (setq out nil chunk-n 0)))
    (cond
     (flushed
      (when out (push (apply #'concat (nreverse out)) flushed))
      (apply #'concat (nreverse flushed)))
     (out (apply #'concat (nreverse out)))
     (t ""))))

(defun djot--insert-html (events &optional options source-buffer)
  "Insert HTML for EVENTS (a list or Pull parser) at point using OPTIONS.
When SOURCE-BUFFER is live, evaluate rendering callbacks there."
  (insert (if (buffer-live-p source-buffer)
              (with-current-buffer source-buffer
                (djot--render-html-string events nil options))
            (djot--render-html-string events nil options))))

;;;; In-Memory Fragment and Page API

;; Pure rendering entry points returning HTML5 fragment strings
;; (`djot-events-to-html', `djot-render-html') or standalone UTF-8 HTML5
;; page strings (`djot-export-html') without buffer or file side effects.

;;;###autoload
(defun djot-events-to-html (events &optional options)
  "Return an HTML5 fragment for a Djot event list or Pull parser EVENTS.
A list from `djot-parse' is reusable and remains unchanged.  A parser
from `djot-parser-create' is consumed from its current position to EOF.
Starting inside a block can produce unmatched closing tags.  An empty
list or exhausted parser yields the empty string.

Optional plist OPTIONS merges over `djot-html-options' key by key
\(explicit nil disables an inherited callback) and supports custom
rendering callbacks (returning nil from any callback falls back to
default HTML rendering):
  :symbol-handler   `(lambda (name) ...)' returning raw HTML for `:name:'.
  :math-handler     `(lambda (tex display-p attrs) ...)' returning raw HTML
                    for inline (`DISPLAY-P' nil) or display (`DISPLAY-P' t)
                    math with attribute alist ATTRS.
  :code-highlighter `(lambda (code lang attrs) ...)' returning raw HTML for
                    the entire block, or `(code . INNER-HTML)' to keep
                    Djot's `<pre>' / `<code>' wrapper and ATTRS.
  :raw-handler      `(lambda (format content block-p) ...)' returning raw
                    HTML (including \"\" to suppress `=html').
  :url-handler      `(lambda (url kind attrs) ...)' rewriting resolved
                    `link' `:href' or `image' `:src' URL strings.

Callbacks receive copies of strings and attributes.  Text properties on
returned strings are discarded.  Escape custom HTML as appropriate.
Rewritten URLs are attribute-escaped; explicit lowercase href or src
attributes take precedence.  During Pull handoff, only unread opening
events can trigger a code, math or URL callback."
  (let ((opts (djot--resolve-html-options options)))
    (djot--plain-string (djot--render-html-string events nil opts))))

;;;###autoload
(defun djot-render-html (str &optional options)
  "Return the HTML5 fragment for Djot string STR with optional OPTIONS.
OPTIONS merges over `djot-html-options' (see `djot-events-to-html').
Raw HTML in the input passes through without sanitization unless
overridden via `:raw-handler'."
  (let ((opts (djot--resolve-html-options options)))
    (djot--plain-string
     (djot--render-html-string (djot-parser-create str) nil opts))))

(defun djot--export-append-raw (out raw)
  "Push RAW HTML onto reversed list OUT, adding a trailing newline if needed."
  (if (and raw (not (string-empty-p raw)))
      (let ((out (cons raw out)))
        (if (eq (aref raw (1- (length raw))) ?\n)
            out
          (cons "\n" out)))
    out))

(defun djot--wrap-html-page (body title options)
  "Wrap HTML fragment BODY in a standalone UTF-8 HTML5 page with TITLE.
OPTIONS is an optional plist supporting `:lang', `:viewport', `:head',
`:preamble' and `:postamble', falling back to `djot-export-*' custom
variables."
  (let* ((lang (djot--export-option-string
                options :lang djot-export-language))
         (viewport (djot--export-option-string
                    options :viewport djot-export-viewport))
         (head (djot--export-option-string options :head djot-export-head))
         (preamble (djot--export-option-string
                    options :preamble djot-export-preamble))
         (postamble (djot--export-option-string
                     options :postamble djot-export-postamble))
         (out (list "<!DOCTYPE html>\n")))
    (push (if (and lang (not (string-empty-p lang)))
              (concat "<html lang=\"" (djot--escape-attr-str lang) "\">\n")
            "<html>\n")
          out)
    (push "<head>\n<meta charset=\"utf-8\">\n" out)
    (when (and viewport (not (string-empty-p viewport)))
      (push (concat "<meta name=\"viewport\" content=\""
                    (djot--escape-attr-str viewport) "\">\n")
            out))
    (push "<title>" out)
    (push (djot--escape-html-str (or title "")) out)
    (push "</title>\n" out)
    (setq out (djot--export-append-raw out head))
    (push "</head>\n<body>\n" out)
    (setq out (djot--export-append-raw out preamble))
    (setq out (djot--export-append-raw out body))
    (setq out (djot--export-append-raw out postamble))
    (push "</body>\n</html>\n" out)
    (djot--plain-string (apply #'concat (nreverse out)))))

(defun djot--export-html-resolved (source options)
  "Render Djot SOURCE to a standalone HTML5 page using validated OPTIONS."
  ;; Detaching the remaining events would discard a partially consumed
  ;; parser's open containers, image context and footnote numbering.
  (let* ((events (if (stringp source) (djot-parser-create source) source))
         (title-cell (plist-member options :title))
         (titles (unless title-cell (cons nil nil)))
         (body (djot--render-html-string events titles options))
         (title (if title-cell (cadr title-cell)
                  (or (car titles) (cdr titles)
                      (plist-get options :default-title)))))
    (djot--wrap-html-page body title options)))

;;;###autoload
(defun djot-export-html (source &optional options)
  "Render Djot SOURCE into a standalone UTF-8 HTML5 document string.
SOURCE may be a Djot string, a reusable event list from `djot-parse',
or a Pull parser from `djot-parser-create'.  The body inside `<body>'
matches `djot-render-html' / `djot-events-to-html' with OPTIONS.

OPTIONS merges over `djot-html-options' key by key (explicit nil
overrides inherited values) and supports all fragment rendering
callbacks from `djot-events-to-html' (`:symbol-handler',
`:math-handler', `:code-highlighter', `:raw-handler', `:url-handler') in
addition to:
  :title         Plain-text document title (HTML-escaped; explicit nil
                 yields an empty `<title>').  When omitted, uses the
                 first non-empty level-1 heading (or first non-empty
                 heading), else `:default-title' or the empty string.
  :default-title Fallback plain-text title used when `:title' is omitted
                 and SOURCE has no non-empty heading (`djot-export' and
                 `djot-export-file' default this to the file or buffer
                 base name).
  :lang          Plain-text `<html lang=\"...\">' attribute (defaults to
                 `djot-export-language'; nil or \"\" omits `lang').
  :viewport      Plain-text `<meta name=\"viewport\" content=\"...\">'
                 value (defaults to `djot-export-viewport'; nil or \"\"
                 omits the tag).
  :head          Raw HTML inserted verbatim inside `<head>' after
                 `<title>' (defaults to `djot-export-head').
  :preamble      Raw HTML inserted verbatim before the body HTML
                 (defaults to `djot-export-preamble').
  :postamble     Raw HTML inserted verbatim after the body HTML
                 (defaults to `djot-export-postamble')."
  (djot--export-html-resolved source (djot--resolve-export-options options)))

;;;; Interactive Buffer Preview

;; On-demand `*djot-html*' HTML source preview.  Reuses cached snapshots
;; when `djot-incremental-mode' is active in an unnarrowed buffer, refuses
;; unsafe preview targets, and rolls back content/point/narrowing on error.

(defun djot--buffer-incremental-p ()
  "Return non-nil when cached events apply to the accessible buffer."
  (and (bound-and-true-p djot-incremental-mode) (not (buffer-narrowed-p))))

(defun djot--check-preview-buffer (source buf)
  "Verify that preview buffer BUF can safely display HTML for SOURCE."
  (when (eq (or (buffer-base-buffer source) source)
            (or (buffer-base-buffer buf) buf))
    (user-error "Cannot render the Djot preview into itself"))
  (with-current-buffer buf
    (when (or buffer-file-name (buffer-base-buffer))
      (user-error "Cannot replace a file-visiting or indirect Djot preview"))
    (barf-if-buffer-read-only)))

(defun djot--replace-preview-fn (insert-fn)
  "Replace current preview buffer via INSERT-FN as one undoable edit.
The caller owns the change group."
  (let ((inhibit-modification-hooks t))
    (erase-buffer)
    (let ((modified (buffer-modified-p)))
      ;; Record only the final insertion, even on a nonlocal exit, so the
      ;; caller's change group can roll back cleanly.
      (unwind-protect
          (let ((buffer-undo-list t))
            (funcall insert-fn))
        (when (and (not (eq buffer-undo-list t)) (< (point-min) (point-max)))
          ;; Erasing an empty, unmodified preview creates no undo entry.
          (unless modified
            (push (cons t (visited-file-modtime)) buffer-undo-list))
          (push (cons (point-min) (point-max)) buffer-undo-list))))))

(defun djot--replace-preview (events &optional options)
  "Replace the current preview with HTML from EVENTS as one undoable edit.
EVENTS is a list or a Pull parser; OPTIONS is passed to `djot--insert-html'.
The caller owns the change group."
  (djot--replace-preview-fn (lambda () (djot--insert-html events options))))

(defun djot--display-preview (events &optional options)
  "Render EVENTS with OPTIONS, display HTML preview and return its buffer."
  (let ((source (current-buffer)))
    (when-let* ((existing (get-buffer "*djot-html*")))
      (djot--check-preview-buffer source existing))
    ;; Render in SOURCE so callbacks see the source buffer and directory,
    ;; and any render failure exits before creating `*djot-html*'.
    (let* ((html (djot--plain-string
                  (djot--render-html-string events nil options)))
           (fresh (null (get-buffer "*djot-html*")))
           (buf (get-buffer-create "*djot-html*"))
           (ok nil))
      (unwind-protect
          (progn
            (djot--check-preview-buffer source buf)
            (with-current-buffer buf
              ;; A mode hook or display action can quit after a complete
              ;; render.  Roll back before restoring restriction and point.
              (save-excursion
                (save-restriction
                  (widen)
                  (atomic-change-group
                    (djot--replace-preview-fn (lambda () (insert html)))
                    (goto-char (point-min))
                    (when (fboundp 'html-mode) (html-mode))
                    (with-current-buffer source (display-buffer buf)))))
              (widen)
              (goto-char (point-min)))
            (setq ok t)
            buf)
        (when (and fresh (not ok) (buffer-live-p buf))
          (kill-buffer buf))))))

;;;###autoload
(defun djot-render-region (beg end &optional options)
  "Display the Djot region from BEG to END and return buffer `*djot-html*'.
Parse the region as a separate document and render with OPTIONS merged
over `djot-html-options' (see `djot-events-to-html').  BEG is inclusive
and END exclusive.  The preview contains an HTML fragment.  The source
can be read-only.  Refuse to replace a read-only or file-visiting
preview, an indirect buffer, or the source itself."
  (interactive "r")
  (let ((opts (djot--resolve-html-options options)))
    (djot--display-preview
     (djot-parser-create
      (buffer-substring-no-properties beg end))
     opts)))

;;;###autoload
(defun djot-render-buffer (&optional options)
  "Display the accessible Djot text and return preview buffer `*djot-html*'.
Render an HTML fragment with OPTIONS merged over `djot-html-options'
\(see `djot-events-to-html'), treating narrowed text as a separate
document.  Use cached events when `djot-incremental-mode' is active in a
full buffer.  The same preview restrictions apply as for
`djot-render-region'."
  (interactive)
  (if (djot--buffer-incremental-p)
      (let ((opts (djot--resolve-html-options options)))
        (djot--display-preview (djot-buffer-events) opts))
    (djot-render-region (point-min) (point-max) options)))

;;;; Atomic File Output and Export Commands

;; UTF-8 file reading and atomic sibling-directory replacement (refusing to
;; overwrite the input file, with Windows backup restoration) shared by
;; fragment file output (`djot-render-file') and standalone HTML5 page
;; exports (`djot-export', `djot-export-file').

(defun djot--default-html-file (file)
  "Return FILE with its last extension replaced by `.html'."
  (concat (file-name-sans-extension file) ".html"))

(defun djot--read-utf8-file (file)
  "Read FILE as a UTF-8 string without converting lone CR characters."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents file))
    (buffer-string)))

(defun djot--same-file-target-p (input target exists)
  "Return non-nil if INPUT and TARGET (present when EXISTS) are the same."
  (and input
       (or (and exists (file-equal-p input target))
           (let ((in-true (file-truename input)))
             (if (file-name-case-insensitive-p in-true)
                 (eq t (compare-strings in-true nil nil target nil nil t))
               (equal in-true target))))))

(defun djot--check-output-target (input output)
  "Validate OUTPUT against INPUT and return `(TARGET . EXISTS)'."
  (let* ((target (file-truename output))
         (exists (file-exists-p target)))
    (when (djot--same-file-target-p input target exists)
      (user-error "Djot output would overwrite input: %s" input))
    (unless (and (not (directory-name-p target))
                 (or (not exists) (file-regular-p target))
                 (file-writable-p target))
      (signal 'file-error (list "Not a writable output file" output)))
    (cons target exists)))

(defun djot--cleanup-output (path &optional directory)
  "Remove temporary PATH without masking a write error or a completed save.
When DIRECTORY is non-nil, leave any recovery copy inside it intact."
  (condition-case err
      (if directory
          (when (directory-empty-p path) (delete-directory path))
        (when (file-exists-p path) (delete-file path)))
    (file-error (message "Djot cleanup: %s" (error-message-string err)))))

(defun djot--install-output (temp target exists)
  "Install completed TEMP at TARGET, replacing it if EXISTS is non-nil."
  (if (not (and exists (eq system-type 'windows-nt)))
      (rename-file temp target exists)
    ;; On Windows a replacing rename can unlink TARGET before it fails.
    ;; Move the old file aside first.  Keep it if restoration also fails.
    (let ((backup (concat temp "~"))
          (inhibit-quit t)
          installed)
      (rename-file target backup)
      (unwind-protect
          (progn
            (rename-file temp target)
            (setq installed t))
        (if installed
            (djot--cleanup-output backup)
          (condition-case err
              (rename-file backup target)
            (file-error
             (signal 'file-error
                     (list "Cannot restore Djot output, original saved at"
                           backup (error-message-string err))))))))))

(defun djot--write-file-atomically (write-fn input output)
  "Write content produced by WRITE-FN to OUTPUT atomically.
When INPUT is non-nil, refuse to overwrite INPUT (including hard links)."
  (let* ((pair (djot--check-output-target input output))
         (target (car pair)) (exists (cdr pair)) dir temp)
    (unwind-protect
        (with-temp-buffer
          (funcall write-fn)
          ;; A private directory keeps even a failed first write
          ;; recoverable.  Keep the basename for file name handlers.
          (let ((inhibit-quit t))
            (setq dir (make-temp-file
                       (expand-file-name ".djot-" (file-name-directory target))
                       t)
                  temp (expand-file-name (file-name-nondirectory target) dir)))
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region nil nil temp nil 'silent))
          (when-let* ((_ exists)
                      (modes (file-modes target)))
            (set-file-modes temp (logand #o777 modes)))
          (djot--install-output temp target exists)
          (setq temp nil))
      (when temp (djot--cleanup-output temp))
      (when dir (djot--cleanup-output dir t)))))

(defun djot--write-output (parser input output &optional options)
  "Render PARSER from INPUT with OPTIONS and replace OUTPUT atomically."
  (let ((caller (current-buffer)))
    (djot--write-file-atomically
     (lambda () (djot--insert-html parser options caller))
     input output)))

;;;###autoload
(defun djot-render-file (input-file &optional output-file options)
  "Render Djot INPUT-FILE to OUTPUT-FILE and return the output file name.
Read UTF-8 and write an HTML fragment as UTF-8 with LF line endings,
applying OPTIONS merged over `djot-html-options' (`djot-events-to-html').
When OUTPUT-FILE is nil, replace the last extension of INPUT-FILE
with `.html', or append it if there is no extension.
Signal a `user-error' if the output would overwrite the input.
Write a temporary file beside the destination before replacing it."
  (interactive "fDjot file: ")
  (let* ((opts (djot--resolve-html-options options))
         (out (or output-file (djot--default-html-file input-file))))
    (djot--check-output-target input-file out)
    (let ((parser (djot-parser-create (djot--read-utf8-file input-file))))
      (djot--write-output parser input-file out opts)
      (when (called-interactively-p 'interactive)
        (message "Wrote %s" out))
      out)))

;;;###autoload
(defun djot-export (&optional output-file options)
  "Export the current buffer's accessible Djot text as a standalone HTML5 file.
Includes unsaved edits and works on read-only buffers.  Narrowed text is
exported as an independent document; a full buffer with
`djot-incremental-mode' reuses cached events.

When OUTPUT-FILE is nil, default to the visited file's name with its
last extension replaced by `.html' (or appended if absent), signaling a
`user-error' for unvisited buffers.  Refuse to overwrite the visited
input file and write atomically via a temporary file beside OUTPUT-FILE.
OPTIONS merges over `djot-html-options' as in `djot-export-html'.
Return the output file name."
  (interactive
   (let* ((default (and buffer-file-name
                        (djot--default-html-file buffer-file-name)))
          (dir (and default (file-name-directory default)))
          (init (and default (file-name-nondirectory default))))
     (list (read-file-name "Export Djot HTML to: " dir default nil init))))
  (when (and output-file (not (stringp output-file)))
    (signal 'wrong-type-argument (list 'stringp output-file)))
  (let ((out (or output-file
                 (and buffer-file-name
                      (djot--default-html-file buffer-file-name)))))
    (unless out
      (user-error "Specify an output file for an unvisited buffer"))
    (let* ((input (or buffer-file-name
                      (when-let* ((base (buffer-base-buffer)))
                        (buffer-file-name base))))
           (opts (djot--resolve-export-options
                  options
                  (if buffer-file-name
                      (file-name-base buffer-file-name)
                    (buffer-name)))))
      (djot--check-output-target input out)
      (let* ((source (if (djot--buffer-incremental-p)
                         (djot-buffer-events)
                       (buffer-substring-no-properties
                        (point-min) (point-max))))
             (page (djot--export-html-resolved source opts)))
        (djot--write-file-atomically
         (lambda () (insert page)) input out)
        (when (called-interactively-p 'interactive)
          (message "Exported %s" out))
        out))))

;;;###autoload
(defun djot-export-file (input-file &optional output-file options)
  "Export Djot INPUT-FILE to standalone HTML5 OUTPUT-FILE and return its name.
Read UTF-8 and write UTF-8 with LF line endings using the same atomic
replacement and input-overwrite protection as `djot-render-file'.
When OUTPUT-FILE is nil, replace the last extension of INPUT-FILE with
`.html', or append it if there is no extension.  OPTIONS merges over
`djot-html-options' as in `djot-export-html'."
  (interactive "fDjot file: ")
  (let* ((opts (djot--resolve-export-options
                options (file-name-base input-file)))
         (out (or output-file (djot--default-html-file input-file))))
    (djot--check-output-target input-file out)
    (let* ((text (djot--read-utf8-file input-file))
           (page (djot--export-html-resolved text opts)))
      (djot--write-file-atomically
       (lambda () (insert page)) input-file out)
      (when (called-interactively-p 'interactive)
        (message "Exported %s" out))
      out)))

(provide 'djot-html)
;;; djot-html.el ends here
