;;; djot-html.el --- HTML5 renderer for Djot -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; HTML5 fragment renderer, standalone HTML5 page export, and interactive
;; rendering commands for `djot'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot)

(declare-function djot-buffer-events "djot-incremental" ())

;;;; Customization

(defcustom djot-export-language nil
  "Default language tag for the `<html lang=\"...\">' attribute in exports.
Plain text; escaped as an HTML attribute when non-nil and non-empty."
  :type '(choice (const :tag "None" nil)
                 (string :tag "Language tag"))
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

;;;; Element Helpers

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

(defun djot--push-link-open (meta out)
  "Push a link opener for META onto OUT."
  (let ((href (plist-get meta :href))
        (attrs (plist-get meta :attrs)))
    (cond
     (attrs
      (when href
        (setq attrs (djot--attrs-merge (list (cons "href" href)) attrs)))
      (cons ">" (djot--push-attrs attrs (cons "<a" out))))
     (href
      (cons "\">" (cons (djot--escape-attr-str href)
                        (cons "<a href=\"" out))))
     (t (cons "<a>" out)))))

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

(defun djot--push-note-reference (event numbers pstate out)
  "Push a footnote reference EVENT onto OUT, numbering in NUMBERS.
When rendering a live PSTATE, also enqueue the note for the footer.
Keep the first anchor's generated ID for backlinks.  A separate user
ID goes on its superscript.  Later anchors need no generated ID."
  (let* ((label (cadr event))
         (attrs (djot--html-attrs (caddr event)))
         (seen (gethash label numbers))
         (num (or seen (1+ (hash-table-count numbers))))
         (target (format "fnref%d" num))
         user-id)
    (push "<a" out)
    (unless seen
      (if pstate (djot--record-footnote-ref pstate label)
        (puthash label num numbers))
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

;;;; Pull Handoff and Core Render Loop

(defconst djot--html-batch-lines 32
  "Estimated lines per refill, at 64 characters per line.
The parser rounds up to complete blocks without counting newlines.")

(defconst djot--html-flush-threshold 1024
  "Event count before compacting the reversed output list into one chunk.")

(defmacro djot--next-html-event (cursor pstate)
  "Pop an event from CURSOR, drawing another batch from PSTATE if present."
  `(if ,cursor
       (pop ,cursor)
     (when ,pstate
       (djot--parser-refill ,pstate djot--html-batch-lines)
       (let ((queue (djot--pstate-events ,pstate)))
         (when queue
           (setf (djot--pstate-events ,pstate) nil)
           (setq ,cursor (cdr queue))
           (car queue))))))

(defun djot--push-image (meta cursor pstate out)
  "Push an img tag for META onto OUT and return (CURSOR . OUT).
Read children in document order, refilling from PSTATE as needed.
Nested images contribute their description to the outer alt text."
  (let ((depth 1) pieces event)
    (while (and (> depth 0) (setq event (djot--next-html-event cursor pstate)))
      (pcase (car event)
        ('start (when (eq (cadr event) 'image) (setq depth (1+ depth))))
        ('end (when (eq (cadr event) 'image) (setq depth (1- depth))))
        (_ (let ((piece (djot--label-piece event)))
             (when piece (push piece pieces))))))
    (let* ((src (plist-get meta :src))
           ;; An unresolved named reference gets only its explicit attrs.
           ;; A reference with an empty name still gets alt text.
           (defaults (when (or src (equal (plist-get meta :reference) ""))
                       (let ((alt
                              (cons "alt" (apply #'concat (nreverse pieces)))))
                         (if src (list alt (cons "src" src)) (list alt))))))
      (setq out (cons ">" (djot--push-attrs
                           (djot--attrs-merge defaults (plist-get meta :attrs))
                           (cons "<img" out))))))
  (cons cursor out))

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
              (push (and (plist-get meta :tight) t) tight))
             ((or 'blockquote 'div) (push nil tight))
             ('image (setq images (1+ images)))))
          ('end
           (pcase kind
             ((or 'heading 'footnote-item 'table-cell 'list) (pop closers))
             ((or 'list-item 'blockquote 'div) (pop tight))
             ('image (setq images (1- images))))))))
    ;; An image is emitted at its opener.  Its description contributes
    ;; only to alt text, including any nested images.
    (while (and cursor (> images 0))
      (pcase (pop cursor)
        (`(start image ,_) (setq images (1+ images)))
        ('(end image) (setq images (1- images)))))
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

(defun djot--render-html-string (events &optional titles)
  "Render EVENTS (a list or Pull parser) into an HTML5 fragment string.
When TITLES is a cons cell (FIRST-H1 . FALLBACK), record heading
candidates for automatic page titles."
  (let* ((case-fold-search nil)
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
    (while (setq ev (djot--next-html-event cursor pstate))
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
             ('link (setq out (djot--push-link-open meta out)))
             ('section (setq out (djot--push-section-open meta out)))
             ('heading
              (let ((lvl (plist-get meta :level)))
                (setq out (djot--push-heading-open
                           lvl (plist-get meta :attrs) out))
                (when titles
                  (djot--html-consider-title titles lvl cursor))
                (push lvl close-stack)))
             ('code-block (setq out (djot--push-code-block-open meta out)))
             ('list
              (let ((kind (plist-get meta :kind)))
                (setq out (djot--push-list-open meta kind out))
                (push (djot--html-list-tag kind) close-stack)))
             ('list-item
              (push (djot--list-item-open-string (plist-get meta :task)) out)
              (push (and (plist-get meta :tight) t) tight-stack))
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
             ('inline-math (setq out (djot--push-math-open meta nil out)))
             ('display-math (setq out (djot--push-math-open meta t out)))
             ('image
              (let ((res (djot--push-image meta cursor pstate out)))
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
         (setq out (cons ":" (cons (djot--escape-html-str (cadr ev))
                                   (cons ":" out)))))
        ((or 'raw-inline 'raw-block)
         (when (string= (cadr ev) "html") (push (caddr ev) out)))
        ('thematic-break
         (djot--push-open-tag out "<hr>\n" "<hr" (cadr ev) ">\n"))
        ('footnote-ref
         (unless fn-nums
           (setq fn-nums (if pstate
                             (djot--fn-numbers (djot--footnote-state pstate))
                           (make-hash-table :test #'equal :size 8))))
         (setq out (djot--push-note-reference ev fn-nums pstate out))))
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

(defun djot--insert-html (events)
  "Insert HTML for EVENTS, a list or a pull parser, at point."
  (insert (djot--render-html-string events)))

;;;; Fragment Public API

;;;###autoload
(defun djot-events-to-html (events)
  "Return an HTML5 fragment for a Djot event list or Pull parser EVENTS.
A list from `djot-parse' is reusable and remains unchanged.  A parser
from `djot-parser-create' is consumed from its current position to EOF.
Starting inside a block can produce unmatched closing tags.  An empty
list or exhausted parser yields the empty string."
  (djot--plain-string (djot--render-html-string events)))

;;;###autoload
(defun djot-render-html (str)
  "Return the HTML5 fragment for Djot string STR.
Raw HTML in the input passes through without sanitization."
  (djot-events-to-html (djot-parser-create str)))

;;;; Interactive Preview

(defun djot--buffer-incremental-p ()
  "Return non-nil when cached events apply to the accessible buffer."
  (and (bound-and-true-p djot-incremental-mode) (not (buffer-narrowed-p))))

(defun djot--replace-preview (events)
  "Replace the current preview with HTML from EVENTS as one undoable edit.
EVENTS is a list or a Pull parser.  The caller owns the change group."
  (let ((inhibit-modification-hooks t))
    (erase-buffer)
    (let ((modified (buffer-modified-p)))
      ;; Record only the final insertion, even on a nonlocal exit, so the
      ;; caller's change group can roll back cleanly.
      (unwind-protect
          (let ((buffer-undo-list t))
            (djot--insert-html events))
        (when (and (not (eq buffer-undo-list t)) (< (point-min) (point-max)))
          ;; Erasing an empty, unmodified preview creates no undo entry.
          (unless modified
            (push (cons t (visited-file-modtime)) buffer-undo-list))
          (push (cons (point-min) (point-max)) buffer-undo-list))))))

(defun djot--display-preview (events)
  "Render EVENTS, display the HTML preview and return its buffer."
  (let ((source (current-buffer))
        (buf (get-buffer-create "*djot-html*")))
    (when (eq (or (buffer-base-buffer source) source)
              (or (buffer-base-buffer buf) buf))
      (user-error "Cannot render the Djot preview into itself"))
    (with-current-buffer buf
      (when (or buffer-file-name (buffer-base-buffer))
        (user-error "Cannot replace a file-visiting or indirect Djot preview"))
      (barf-if-buffer-read-only)
      ;; A mode hook or display action can quit after a complete render.
      ;; Roll back before restoring the old restriction and point.
      (save-excursion
        (save-restriction
          (widen)
          (atomic-change-group
            (djot--replace-preview events)
            (goto-char (point-min))
            (when (fboundp 'html-mode) (html-mode))
            (with-current-buffer source (display-buffer buf)))))
      (widen)
      (goto-char (point-min)))
    buf))

;;;###autoload
(defun djot-render-region (beg end)
  "Display the Djot region from BEG to END and return buffer `*djot-html*'.
Parse the region as a separate document.  BEG is inclusive and END
exclusive.  The preview contains an HTML fragment.  The source can
be read-only.  Refuse to replace a read-only or file-visiting preview,
an indirect buffer, or the source itself."
  (interactive "r")
  (djot--display-preview
   (djot-parser-create
    (buffer-substring-no-properties beg end))))

;;;###autoload
(defun djot-render-buffer ()
  "Display the accessible Djot text and return preview buffer `*djot-html*'.
Render an HTML fragment, treating narrowed text as a separate document.
Use cached events when `djot-incremental-mode' is active in a full buffer.
The same preview restrictions apply as for `djot-render-region'."
  (interactive)
  (if (djot--buffer-incremental-p)
      (djot--display-preview (djot-buffer-events))
    (djot-render-region (point-min) (point-max))))

;;;; Atomic File Output

(defun djot--default-html-file (file)
  "Return FILE with its last extension replaced by `.html'."
  (concat (file-name-sans-extension file) ".html"))

(defun djot--read-utf8-file (file)
  "Read FILE as a UTF-8 string."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents file))
    (buffer-string)))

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
  (let* ((target (file-truename output))
         (exists (file-exists-p target))
         (coding-system-for-write 'utf-8-unix)
         dir temp)
    (when (and input exists (file-equal-p input target))
      (user-error "Djot output would overwrite input: %s" input))
    (unless (and (not (directory-name-p target))
                 (or (not exists) (file-regular-p target))
                 (file-writable-p target))
      (signal 'file-error (list "Not a writable output file" output)))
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
          (write-region nil nil temp nil 'silent)
          (when exists
            (set-file-modes temp (logand #o777 (file-modes target))))
          (djot--install-output temp target exists)
          (setq temp nil))
      (when temp (djot--cleanup-output temp))
      (when dir (djot--cleanup-output dir t)))))

(defun djot--write-output (parser input output)
  "Render PARSER from INPUT and replace OUTPUT only after a full write."
  (djot--write-file-atomically
   (lambda () (djot--insert-html parser)) input output))

;;;###autoload
(defun djot-render-file (input-file &optional output-file)
  "Render Djot INPUT-FILE to OUTPUT-FILE and return the output file name.
Read UTF-8 and write an HTML fragment as UTF-8 with LF line endings.
When OUTPUT-FILE is nil, replace the last extension of INPUT-FILE
with `.html', or append it if there is no extension.
Signal a `user-error' if the output would overwrite the input.
Write a temporary file beside the destination before replacing it."
  (interactive "fDjot file: ")
  (let* ((out (or output-file (djot--default-html-file input-file)))
         (parser (djot-parser-create (djot--read-utf8-file input-file))))
    (djot--write-output parser input-file out)
    (when (called-interactively-p 'interactive)
      (message "Wrote %s" out))
    out))

;;;; Standalone HTML5 Page Export

(defsubst djot--plist-default (plist prop default)
  "Return PROP from PLIST if explicitly present, else DEFAULT."
  (let ((cell (plist-member plist prop)))
    (if cell (cadr cell) default)))

(defun djot--export-with-default-title (options default-title)
  "Return OPTIONS with `:default-title' set to DEFAULT-TITLE if unset."
  (if (or (plist-member options :title)
          (plist-member options :default-title))
      options
    (cons :default-title (cons default-title options))))

(defun djot--export-append-raw (out raw)
  "Push RAW HTML onto reversed list OUT, adding a trailing newline if needed."
  (if (and (stringp raw) (not (string-empty-p raw)))
      (let ((out (cons raw out)))
        (if (eq (aref raw (1- (length raw))) ?\n)
            out
          (cons "\n" out)))
    out))

(defun djot--wrap-html-page (body title options)
  "Wrap HTML fragment BODY in a standalone UTF-8 HTML5 page with TITLE.
OPTIONS is an optional plist supporting `:lang', `:head', `:preamble'
and `:postamble', falling back to `djot-export-*' custom variables."
  (let* ((lang (djot--plist-default options :lang djot-export-language))
         (head (djot--plist-default options :head djot-export-head))
         (preamble (djot--plist-default options :preamble djot-export-preamble))
         (postamble (djot--plist-default options :postamble
                                         djot-export-postamble))
         (out (list "<!DOCTYPE html>\n")))
    (push (if (and (stringp lang) (not (string-empty-p lang)))
              (concat "<html lang=\"" (djot--escape-attr-str lang) "\">\n")
            "<html>\n")
          out)
    (push "<head>\n<meta charset=\"utf-8\">\n<title>" out)
    (push (djot--escape-html-str (or title "")) out)
    (push "</title>\n" out)
    (setq out (djot--export-append-raw out head))
    (push "</head>\n<body>\n" out)
    (setq out (djot--export-append-raw out preamble))
    (setq out (djot--export-append-raw out body))
    (setq out (djot--export-append-raw out postamble))
    (push "</body>\n</html>\n" out)
    (djot--plain-string (apply #'concat (nreverse out)))))

;;;###autoload
(defun djot-export-html (source &optional options)
  "Render Djot SOURCE into a standalone UTF-8 HTML5 document string.
SOURCE may be a Djot string, a reusable event list from `djot-parse',
or a Pull parser from `djot-parser-create'.  The body inside `<body>'
matches `djot-render-html' / `djot-events-to-html' verbatim.

OPTIONS is an optional plist supporting:
  :title     Plain-text document title (HTML-escaped).  When omitted,
             uses the first level-1 heading (or first heading), else
             `:default-title' or the empty string.
  :lang      Plain-text `<html lang=\"...\">' attribute (defaults to
             `djot-export-language').
  :head      Raw HTML inserted verbatim inside `<head>' after `<title>'
             (defaults to `djot-export-head').
  :preamble  Raw HTML inserted verbatim before the body HTML (defaults
             to `djot-export-preamble').
  :postamble Raw HTML inserted verbatim after the body HTML (defaults
             to `djot-export-postamble')."
  ;; Detaching the remaining events would discard a partially consumed
  ;; parser's open containers, image context and footnote numbering.
  (let* ((events (if (stringp source) (djot-parser-create source) source))
         (title-cell (plist-member options :title))
         (titles (unless title-cell (cons nil nil)))
         (body (djot--render-html-string events titles))
         (title (if title-cell (cadr title-cell)
                  (or (car titles) (cdr titles)
                      (plist-get options :default-title)))))
    (djot--wrap-html-page body title options)))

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
OPTIONS is passed to `djot-export-html'.  Return the output file name."
  (interactive
   (let* ((default (and buffer-file-name
                        (djot--default-html-file buffer-file-name)))
          (dir (and default (file-name-directory default)))
          (init (and default (file-name-nondirectory default))))
     (list (read-file-name "Export Djot HTML to: " dir default nil init))))
  (let ((out (or output-file
                 (and buffer-file-name
                      (djot--default-html-file buffer-file-name)))))
    (unless (and (stringp out) (not (string-empty-p out)))
      (user-error "Specify an output file for an unvisited buffer"))
    (let* ((input buffer-file-name)
           (source (if (djot--buffer-incremental-p)
                       (djot-buffer-events)
                     (buffer-substring-no-properties (point-min) (point-max))))
           (opts (djot--export-with-default-title
                  options (if input (file-name-base input) (buffer-name))))
           (page (djot-export-html source opts)))
      (djot--write-file-atomically
       (lambda () (insert page)) input out)
      (when (called-interactively-p 'interactive)
        (message "Exported %s" out))
      out)))

;;;###autoload
(defun djot-export-file (input-file &optional output-file options)
  "Export Djot INPUT-FILE to standalone HTML5 OUTPUT-FILE and return its name.
Read UTF-8 and write UTF-8 with LF line endings using the same atomic
replacement and input-overwrite protection as `djot-render-file'.
When OUTPUT-FILE is nil, replace the last extension of INPUT-FILE with
`.html', or append it if there is no extension.  OPTIONS is passed to
`djot-export-html'."
  (interactive "fDjot file: ")
  (let* ((out (or output-file (djot--default-html-file input-file)))
         (text (djot--read-utf8-file input-file))
         (opts (djot--export-with-default-title
                options (file-name-base input-file)))
         (page (djot-export-html text opts)))
    (djot--write-file-atomically
     (lambda () (insert page)) input-file out)
    (when (called-interactively-p 'interactive)
      (message "Exported %s" out))
    out))

(provide 'djot-html)
;;; djot-html.el ends here
