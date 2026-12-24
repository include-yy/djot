;;; djot-fv-events.el --- Event streams & handoff -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV6 checks for event stream consumption contracts:
;; - Exhaustive Pull-to-HTML mid-stream handoff at every event boundary
;;   0..N against an independent resume model (covering tight/loose
;;   lists, blockquote/div inside tight lists, headings, tables, nested
;;   images, multi-footnote backlinks and repeated references).
;; - Exhaustion of the cursor and automatic titles after handoff.
;; - Fragment and page equivalence when all five extensions decline.
;; - Real batch refills, output flushes and footnote backlink placement.
;; - Read-only reusability of `djot-parse' event lists and shared payloads.
;; - Observer non-interference on full and mid-stream Pull consumption.
;; - Multi-buffer / multi-version isolation and preview non-consumption of
;;   Font Lock damage ranges.
;; - Chunk-split invariance of `djot--html-ends-newline-p'.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-fv)
(require 'djot-html)
(require 'djot-incremental)

;;;; Reference model for state across handoff

;; Stateless tags and attribute serialization reuse production helpers.
;; Fixed HTML examples below also check the shared code independently.

(defun djot-fv--ev-escape (s)
  "Escape the HTML text in S one character at a time."
  (let ((out nil))
    (dotimes (i (length s))
      (let ((ch (aref s i)))
        (push (pcase ch
                (?& "&amp;")
                (?< "&lt;")
                (?> "&gt;")
                (_ (char-to-string ch)))
              out)))
    (apply #'concat (nreverse out))))

(defun djot-fv--ev-attrs (attrs)
  "Use the normal HTML serializer for the attribute list ATTRS."
  (apply #'concat (nreverse (djot--push-attrs attrs nil))))

(defun djot-fv--ev-alt (ev)
  "Return literal alt text for EV, ignoring formatting and paired quotes."
  (pcase ev
    (`(str ,text) text)
    (`(raw-inline ,_ ,text) text)
    ((or '(softbreak) '(hardbreak)) "\n")
    ((or '(left-single-quote) '(right-single-quote)) "'")
    ((or '(left-double-quote) '(right-double-quote)) "\"")
    ('(ellipses) "...")
    ('(en-dash) "--")
    ('(em-dash) "---")
    (_ "")))

(defun djot-fv--ev-image (meta children)
  "Build the outer image from META and the flat list of CHILDREN.
Nested descriptions contribute in order, never as separate tags."
  (let* ((src (plist-get meta :src))
         (defaults
          (when (or src (equal (plist-get meta :reference) ""))
            (cons (cons "alt" (mapconcat #'djot-fv--ev-alt children ""))
                  (when src (list (cons "src" src))))))
         (attrs (djot--attrs-merge defaults (plist-get meta :attrs))))
    (concat "<img" (djot-fv--ev-attrs attrs) ">")))

(defun djot-fv--ev-note (num seen attrs)
  "Render reference NUM with ATTRS, using SEEN for earlier occurrences."
  (let ((target (format "fnref%d" num))
        anchor sup)
    (dolist (attr (djot--html-attrs attrs))
      (pcase (downcase (car attr))
        ((or "href" "role") nil)
        ("id"
         (unless (member (cdr attr) (list target (format "fn%d" num)))
           (if seen (push attr anchor) (push attr sup))))
        (_ (push attr anchor))))
    (format (concat "<a%s href=\"#fn%d\" role=\"doc-noteref\"%s>"
                    "<sup%s>%d</sup></a>")
            (if seen "" (format " id=\"%s\"" target))
            num (djot-fv--ev-attrs (nreverse anchor))
            (djot-fv--ev-attrs sup) num)))

(defun djot-fv--ev-render-tail (events k &optional stream)
  "Model the remaining HTML after pulling K items of EVENTS.
Recovers enclosing close-stack, tight-stack, image-depth and footnote
numbers from the prefix EVENTS[0..K) without calling `djot--html-resume',
skips any remaining alt-text of an already-opened image, and renders
the unread tail starting from an empty output buffer.
When given STREAM at the same cut, also verify its snapshot and tail."
  (let* ((events (vconcat events))
         (n (length events))
         (tight nil)
         (openers nil)
         (closers nil)
         (images 0)
         (fn-nums (make-hash-table :test #'equal))
         (i 0))
    ;; Phase 1: track state across the K events already pulled by caller.
    (while (< i k)
      (let* ((ev (aref events i))
             (tag (car ev))
             (kind (cadr ev))
             (meta (caddr ev)))
        (pcase tag
          ('start
           (when (and (zerop images) (not (eq kind 'image)))
             (push (cons kind meta) openers))
           (pcase kind
             ('heading (push (plist-get meta :level) closers))
             ('footnote-item (push (plist-get meta :num) closers))
             ('table-cell
              (push (if (plist-get meta :head) 'th 'td) closers))
             ('list
              (push (pcase (plist-get meta :kind)
                      ('ordered 'ol)
                      ('definition 'dl)
                      (_ 'ul))
                    closers))
             ('list-item (push (and (plist-get meta :tight) t) tight))
             ((or 'blockquote 'div) (push nil tight))
             ('image (setq images (1+ images)))))
          ('end
           (when (zerop images) (pop openers))
           (pcase kind
             ((or 'heading 'footnote-item 'table-cell 'list) (pop closers))
             ((or 'list-item 'blockquote 'div) (pop tight))
             ('image (setq images (1- images)))))
          ('footnote-ref
           (let ((lbl (cadr ev)))
             (unless (gethash lbl fn-nums)
               (puthash lbl (1+ (hash-table-count fn-nums)) fn-nums))))))
      (setq i (1+ i)))
    ;; Phase 2: if handoff landed inside an image, skip to its matching end.
    (while (and (< i n) (> images 0))
      (let ((ev (aref events i)))
        (pcase ev
          (`(start image ,_) (setq images (1+ images)))
          ('(end image) (setq images (1- images)))))
      (setq i (1+ i)))
    (when stream
      (unless (and (equal (djot--stream-openers stream) openers)
                   (equal (djot--stream-tight-stack stream) tight))
        (djot-fv-fail "FV6 stream context at k=%d on %S" k events))
      (let ((j i))
        (while (< j n)
          (unless (equal (djot--stream-next stream) (aref events j))
            (djot-fv-fail "FV6 stream k=%d event %d on %S" k j events))
          (cl-incf j)))
      (when (djot--stream-next stream)
        (djot-fv-fail "FV6 stream left events at k=%d on %S" k events)))
    ;; Phase 3: render remaining events EVENTS[i..n) from fresh empty output.
    (let ((out ""))
      (cl-labels
          ((emit (s) (setq out (concat out s)))
           (render-single (ev)
             ;; Render one leaf/tag event via `djot-events-to-html' only where
             ;; no stack state matters; stateful tags are handled below.
             (djot-events-to-html (list ev))))
        (while (< i n)
          (let* ((ev (aref events i))
                 (tag (car ev))
                 (kind (cadr ev))
                 (meta (caddr ev)))
            (setq i (1+ i))
            (pcase tag
              ('str (emit (djot-fv--ev-escape (cadr ev))))
              ('start
               (pcase kind
                 ('paragraph
                  (unless (car tight)
                    (emit (if meta
                              (substring (djot-events-to-html
                                          (list ev '(end paragraph)))
                                         0 -5)
                            "<p>"))))
                 ('heading
                  (let ((lvl (plist-get meta :level)))
                    (push lvl closers)
                    (let ((pair (djot-events-to-html (list ev '(end heading)))))
                      (emit (substring pair 0 (- (length pair) 6))))))
                 ('list
                  (let ((ltag (pcase (plist-get meta :kind)
                                ('ordered 'ol)
                                ('definition 'dl)
                                (_ 'ul))))
                    (push ltag closers)
                    (let ((pair (djot-events-to-html (list ev '(end list)))))
                      (emit (substring pair 0 (- (length pair) 6))))))
                 ('list-item
                  (push (and (plist-get meta :tight) t) tight)
                  (emit (pcase (plist-get meta :task)
                          ('checked
                           (concat "<li>\n<input disabled=\"\""
                                   " type=\"checkbox\" checked=\"\"/>\n"))
                          ('unchecked
                           (concat "<li>\n<input disabled=\"\""
                                   " type=\"checkbox\"/>\n"))
                          (_ "<li>\n"))))
                 ('blockquote
                  (push nil tight)
                  (let ((pair (djot-events-to-html
                               (list ev '(end blockquote)))))
                    (emit (substring pair 0 (- (length pair) 14)))))
                 ('div
                  (push nil tight)
                  (let ((pair (djot-events-to-html (list ev '(end div)))))
                    (emit (substring pair 0 (- (length pair) 7)))))
                 ('table-cell
                  (let ((ctag (if (plist-get meta :head) 'th 'td)))
                    (push ctag closers)
                    (let ((pair (djot-events-to-html
                                 (list ev '(end table-cell)))))
                      (emit (substring pair 0 (- (length pair) 6))))))
                 ('footnote-item
                  (let ((num (plist-get meta :num)))
                    (push num closers)
                    (emit (format "<li id=\"fn%d\">\n" num))))
                 ('image
                  (let ((depth 1) children)
                    (while (and (< i n) (> depth 0))
                      (let ((child (aref events i)))
                        (cl-incf i)
                        (pcase child
                          (`(start image ,_) (cl-incf depth))
                          ('(end image) (cl-decf depth))
                          (_ (push child children)))))
                    (unless (zerop depth) (error "Unclosed image at %d" k))
                    (emit (djot-fv--ev-image meta (nreverse children)))))
                 (_
                  ;; Stateless opener: render via balanced pair.
                  (let* ((close-ev (list 'end kind))
                         (full (djot-events-to-html (list ev close-ev)))
                         (close-str (djot-events-to-html (list close-ev))))
                    (emit (substring full 0 (- (length full)
                                               (length close-str))))))))
              ('end
               (pcase kind
                 ('paragraph (emit (if (car tight) "\n" "</p>\n")))
                 ('heading (emit (format "</h%d>\n" (pop closers))))
                 ('list (emit (format "</%s>\n" (pop closers))))
                 ('list-item
                  (pop tight)
                  (emit (if (string-suffix-p "\n" out) "</li>\n" "\n</li>\n")))
                 ('blockquote
                  (pop tight)
                  (emit "</blockquote>\n"))
                 ('div
                  (pop tight)
                  (emit "</div>\n"))
                 ('table-cell
                  (emit (if (eq (pop closers) 'th) "</th>\n" "</td>\n")))
                 ('footnote-item
                  (let* ((num (pop closers))
                         (back (format (concat "<a href=\"#fnref%d\""
                                               " role=\"doc-backlink\">"
                                               "\u21a9\ufe0e</a>")
                                       num)))
                    (if (string-suffix-p "</p>\n" out)
                        (setq out (concat (substring out 0 -5)
                                          back "</p>\n</li>\n"))
                      (emit (concat "<p>" back "</p>\n</li>\n")))))
                 (_ (emit (render-single ev)))))
              ('footnote-ref
               (let* ((lbl (cadr ev))
                      (attrs (caddr ev))
                      (seen (gethash lbl fn-nums))
                      (num (or seen (1+ (hash-table-count fn-nums)))))
                 (unless seen (puthash lbl num fn-nums))
                 (emit (djot-fv--ev-note num seen attrs))))
              (_ (emit (render-single ev)))))))
      out)))

;;;; Short documents and literal HTML expectations

(defconst djot-fv--ev-literals
  (list
   (cons (concat "x{.a CLASS=b .c} y{DATA-x=first Data-X=second} "
                 "z{Data-x=first data-x=second} [x](u){HREF=v}")
         (concat "<p><span class=\"a c b\">x</span> "
                 "<span DATA-x=\"first\">y</span> "
                 "<span data-x=\"second\">z</span> <a href=\"u\">x</a></p>\n"))
   (cons "![a & \"x\" ![b <c>](v) `d` ...](u){.pic} after\n"
         (concat "<p><img alt=\"a &amp; x b &lt;c&gt; d ...\" "
                 "src=\"u\" class=\"pic\"> after</p>\n"))
   (cons "See [^n]{#one .c} [^n]{#two}.\n\n[^n]: end.\n"
         (concat "<p>See <a id=\"fnref1\" href=\"#fn1\" role=\"doc-noteref\""
                 " class=\"c\"><sup id=\"one\">1</sup></a> "
                 "<a href=\"#fn1\" role=\"doc-noteref\" id=\"two\">"
                 "<sup>1</sup></a>.</p>\n<section role=\"doc-endnotes\">\n"
                 "<hr>\n<ol>\n<li id=\"fn1\">\n<p>end."
                 "<a href=\"#fnref1\" role=\"doc-backlink\">"
                 "\u21a9\ufe0e</a></p>\n</li>\n</ol>\n</section>\n"))
   (cons "$`x`{CLASS=foo}\n\n{DATA-X=1}\n- [x] a\n"
         (concat "<p><span class=\"math inline foo\">\\(x\\)</span></p>\n"
                 "<ul class=\"task-list\" DATA-X=\"1\">\n<li>\n"
                 "<input disabled=\"\" type=\"checkbox\" checked=\"\"/>\n"
                 "a\n</li>\n</ul>\n"))
   (cons "###### H6\n"
         "<section id=\"H6\">\n<h6>H6</h6>\n</section>\n"))
  "Hand-written HTML for case folding, nested alt text, note IDs and H6.")

(defconst djot-fv--ev-handoff-docs
  (list
   ""
   "Plain *strong* and _emph_ & <tag>.\n"
   "# H1\n\n## H2\n\n### H3\n"
   "- tight 1\n- tight 2\n"
   "- loose 1\n\n- loose 2\n"
   "- outer tight\n  - inner loose 1\n\n  - inner loose 2\n"
   "- > quote in tight\n- ::: box\n  div in tight\n  :::\n"
   "1. ord 1\n2. ord 2\n\n- [x] done\n- [ ] todo\n"
   ": term *t*\n\n  def para\n"
   "| h1 | h2 |\n|---|---:|\n| c1 | c2 |\n^ cap\n"
   "![outer *alt* ![inner](i2) tail](i1){.pic} after\n"
   "![empty][] and ![miss][nope] and ![](ok)\n"
   (concat "See [^a] and [^b] and [^a]{#custom}.\n\n"
           "[^a]: first note.\n\n[^b]:\n  ```\n  code\n  ```\n")
   "Note [^x].\n\n[^x]: See [^y].\n\n[^y]:\n  - tight in note\n  - second\n"
   "- # Nested heading\n- | a | b |\n  |---|---|\n  | ![p](u) | *x* |\n"
   "`code` $`a+b` $$`c` :smile: ---\n\n``` =html\n<div>raw</div>\n```\n")
  "Short documents exercising the state recovered at handoff.")

;;;; Checks

(defun djot-fv--ev-check-fallback (doc k expected)
  "After K events of DOC, check nil callbacks against EXPECTED and a page."
  (let ((opts '(:symbol-handler ignore :math-handler ignore
                :code-highlighter ignore :raw-handler ignore
                :url-handler ignore))
        (fragment (djot-parser-create doc))
        (page (djot-parser-create doc))
        (plain (djot-parser-create doc)))
    (dolist (p (list fragment page plain))
      (dotimes (_ k) (djot-parser-next p)))
    (unless (equal (djot-events-to-html fragment opts) expected)
      (djot-fv-fail "FV6 fallback fragment at k=%d on %S" k doc))
    (unless (equal (djot-export-html page opts) (djot-export-html plain))
      (djot-fv-fail "FV6 fallback page at k=%d on %S" k doc))
    (when (or (djot-parser-next fragment) (djot-parser-next page)
              (djot-parser-next plain))
      (djot-fv-fail "FV6 fallback left events at k=%d on %S" k doc))))

(defun djot-fv--ev-check-handoff (docs)
  "Check every handoff point 0..N for each document in DOCS.
Return (DOCS-COUNT HANDOFFS-COUNT)."
  (let ((doc-n 0) (cuts 0))
    (dolist (doc docs)
      (setq doc-n (1+ doc-n))
      (let* ((full (djot-parse doc))
             (n (length full))
             (full-html (djot-render-html doc)))
        ;; Base list/pull/render equivalence.
        (unless (equal full-html (djot-events-to-html full))
          (djot-fv-fail "FV6 list vs render-html mismatch on %S" doc))
        (unless (equal full-html (djot-events-to-html (djot-parser-create doc)))
          (djot-fv-fail "FV6 fresh pull vs render-html mismatch on %S" doc))
        ;; Enumerate ALL handoff points 0..N inclusive.
        (dotimes (k (1+ n))
          (setq cuts (1+ cuts))
          (let ((p (djot-parser-create doc))
                (other (djot-parser-create doc))
                pulled)
            (dotimes (_ k)
              (djot-parser-next other)
              (push (djot-parser-next p) pulled))
            (setq pulled (nreverse pulled))
            (unless (equal pulled (take k full))
              (djot-fv-fail "FV6 pulled prefix mismatch at k=%d on %S" k doc))
            (let ((got (djot-events-to-html p))
                  (want (djot-fv--ev-render-tail
                         full k (djot--stream-create other))))
              (unless (equal got want)
                (djot-fv-fail
                 "FV6 handoff k=%d/%d mismatch on %S\nwant: %S\ngot:  %S"
                 k n doc want got))
              (djot-fv--ev-check-fallback doc k want)
              (when (= k 0)
                (unless (equal got full-html)
                  (djot-fv-fail
                   "FV6 handoff k=0 differed from full HTML on %S" doc)))
              (when (= k n)
                (unless (equal got "")
                  (djot-fv-fail
                   "FV6 exhausted parser did not yield empty on %S" doc)))
              ;; Cursor must be completely exhausted after handoff.
              (when (djot-parser-next p)
                (djot-fv-fail "FV6 parser not exhausted after handoff k=%d" k))
              (unless (equal (djot-events-to-html p) "")
                (djot-fv-fail
                 "FV6 second handoff did not yield empty string")))))))
    (list doc-n cuts)))

(defun djot-fv--ev-check-readonly-and-observer ()
  "Verify shared event immutability and observer non-interference."
  (let ((hits (vector 0 0 0 0)))
    (dolist (doc djot-fv--ev-handoff-docs)
      (let* ((events (djot-parse doc))
             (print-level nil) (print-length nil)
             (snap (prin1-to-string events))
             (cells (let (acc (p events))
                      (while p (push p acc) (setq p (cdr p)))
                      (nreverse acc)))
             (h1 (djot-events-to-html events))
             (h2 (djot-events-to-html events))
             (page (djot-export-html events '(:preamble nil :postamble nil))))
        (unless (and (equal h1 h2)
                     (string-suffix-p
                      (concat "<body>\n" h1 "</body>\n</html>\n") page))
          (djot-fv-fail "FV6 repeated consumption differed on %S" doc))
        (unless (equal (prin1-to-string events) snap)
          (djot-fv-fail
           "FV6 djot-events-to-html mutated event payload on %S" doc))
        ;; Verify top-level cons spine identities were not spliced or mutated.
        (let ((p events) (c cells))
          (while c
            (unless (eq p (car c))
              (djot-fv-fail "FV6 event list spine mutated on %S" doc))
            (setq p (cdr p) c (cdr c)))))
      ;; Observer non-interference on full pull AND mid-stream handoff.
      (let* ((obs (djot--make-observer
                   (lambda (&rest _) (aset hits 0 (1+ (aref hits 0))))
                   (lambda (&rest _) (aset hits 1 (1+ (aref hits 1))))
                   (lambda (&rest _) (aset hits 2 (1+ (aref hits 2))))
                   (lambda (&rest _) (aset hits 3 (1+ (aref hits 3))))))
             (plain (djot-parse doc))
             (p1 (djot--make-parser doc nil obs))
             obs-ev ev)
        (while (setq ev (djot-parser-next p1))
          (push ev obs-ev))
        (setq obs-ev (nreverse obs-ev))
        (unless (equal obs-ev plain)
          (djot-fv-fail "FV6 observer altered emitted events on %S" doc))
        (when (> (length plain) 2)
          (let* ((k (/ (length plain) 2))
                 (p-plain (djot-parser-create doc))
                 (p-obs (djot--make-parser doc nil obs)))
            (dotimes (_ k)
              (djot-parser-next p-plain)
              (djot-parser-next p-obs))
            (unless (equal (djot-events-to-html p-obs)
                           (djot-events-to-html p-plain))
              (djot-fv-fail
               "FV6 observer altered mid-stream handoff on %S" doc))))))
    (dotimes (i 4)
      (when (zerop (aref hits i))
        (error "FV6 observer callback %d never fired: %S" i hits)))
    (append hits nil)))

(defun djot-fv--ev-check-isolation-and-damage ()
  "Verify multi-buffer/version isolation and preview non-consumption of damage."
  (let ((buf-a (generate-new-buffer " *fv6-a*"))
        (buf-b (generate-new-buffer " *fv6-b*"))
        (print-level nil) (print-length nil))
    (unwind-protect
        (let (snap-a0 snap-a0-str snap-b0 snap-b0-str p-b)
          (with-current-buffer buf-a
            (insert "Alpha *one*.\n\nBeta _two_.\n")
            (djot-incremental-mode 1)
            (setq snap-a0 (djot-buffer-events)
                  snap-a0-str (prin1-to-string snap-a0))
            (djot--edit-take-damage))
          (with-current-buffer buf-b
            (insert "# Heading\n\nGamma `three`.\n")
            (djot-incremental-mode 1)
            (setq snap-b0 (djot-buffer-events)
                  snap-b0-str (prin1-to-string snap-b0)
                  p-b (djot-parser-create (buffer-string)))
            ;; Pull two events from B's parser and hold it across A's edits.
            (djot-parser-next p-b)
            (djot-parser-next p-b)
            (djot--edit-take-damage))
          ;; Edit buffer A: preview/events must NOT consume Font Lock damage.
          (with-current-buffer buf-a
            (goto-char 6)
            (insert "!")
            (let ((ev1 (djot-buffer-events))
                  (html1 (djot-events-to-html (djot-buffer-events))))
              (unless (equal html1 (djot-render-html (buffer-string)))
                (djot-fv-fail "FV6 buf-a html mismatch"))
              ;; Render preview buffer and verify damage is still pending!
              (let ((preview (djot-render-buffer)))
                (unwind-protect
                    (with-current-buffer preview
                      (unless (equal (buffer-string) html1)
                        (djot-fv-fail "FV6 preview buffer content mismatch")))
                  (when (buffer-live-p preview) (kill-buffer preview))))
              (let ((dmg (djot--edit-take-damage)))
                (unless (and (consp dmg) (< (car dmg) (cdr dmg)))
                  (djot-fv-fail
                   "FV6 preview/events consumed Font Lock damage: %S"
                   dmg)))
              ;; Previous snapshot A0 must remain intact.
              (unless (equal (prin1-to-string snap-a0) snap-a0-str)
                (djot-fv-fail "FV6 buf-a edit mutated old version snapshot"))
              (unless (not (equal ev1 snap-a0))
                (djot-fv-fail "FV6 buf-a did not reflect edit"))))
          ;; Buffer B and its mid-stream Pull parser must be unaffected.
          (with-current-buffer buf-b
            (unless (equal (djot-buffer-events) snap-b0)
              (djot-fv-fail "FV6 buf-a edit leaked into buf-b"))
            (unless (equal (prin1-to-string snap-b0) snap-b0-str)
              (djot-fv-fail "FV6 buf-b snapshot mutated"))
            (let ((want (djot-fv--ev-render-tail snap-b0 2))
                  (got (djot-events-to-html p-b)))
              (unless (equal got want)
                (djot-fv-fail
                 "FV6 buf-b pull parser corrupted: %S vs %S" got want))))
          ;; Killing buffer B must not disturb buffer A's cache or snapshots.
          (kill-buffer buf-b)
          (setq buf-b nil)
          (with-current-buffer buf-a
            (unless (equal (djot-buffer-events) (djot-parse (buffer-string)))
              (djot-fv-fail "FV6 killing buf-b disturbed buf-a"))
            (unless (equal (prin1-to-string snap-a0) snap-a0-str)
              (djot-fv-fail "FV6 killing buf-b mutated buf-a snapshot"))))
      (when (and buf-a (buffer-live-p buf-a)) (kill-buffer buf-a))
      (when (and buf-b (buffer-live-p buf-b)) (kill-buffer buf-b))))
  t)

(defun djot-fv--ev-check-ends-newline ()
  "Exhaustively check `djot--html-ends-newline-p' across chunk splits."
  (let ((pieces '("" "a" "\n" "x\n" "\ny"))
        (checked 0))
    ;; Enumerate each length exactly once: 1 + 5 + 25 alternatives per side.
    (let ((all (list nil)))
      (dolist (a pieces)
        (push (list a) all)
        (dolist (b pieces)
          (push (list a b) all)))
      (dolist (out all)
        (dolist (flushed all)
          (cl-incf checked)
          (let* ((joined (apply #'concat
                                (append (reverse flushed) (reverse out))))
                 (want (string-suffix-p "\n" joined))
                 (got (and (djot--html-ends-newline-p out flushed) t)))
            (unless (eq got want)
              (djot-fv-fail
               "FV6 ends-newline mismatch out=%S flushed=%S"
               out flushed))))))
    checked))

(defun djot-fv--ev-check-titles ()
  "Check every page title cut, including handoff inside each heading."
  (let* ((doc "# First *H1* & <x>\n\n## Second H2\n\nBody.\n")
         (events (djot-parse doc))
         (opts '(:default-title "Fallback & Co" :preamble nil :postamble nil)))
    ;; A title contributes exactly when its opener remains unread.
    (should (equal (take 2 (nth 1 events)) '(start heading)))
    (should (equal (take 2 (nth 9 events)) '(start heading)))
    (dotimes (k (1+ (length events)))
      (let ((parser (djot-parser-create doc))
            (title (cond ((<= k 1) "First H1 &amp; &lt;x&gt;")
                         ((<= k 9) "Second H2")
                         (t "Fallback &amp; Co"))))
        (dotimes (_ k) (djot-parser-next parser))
        (let ((page (djot-export-html parser opts))
              (tail (djot-fv--ev-render-tail events k)))
          (ert-info ((format "Page after %d events" k))
            (should (string-search (concat "<title>" title "</title>") page))
            (should (string-suffix-p
                     (concat "<body>\n" tail "</body>\n</html>\n") page))
            (should-not (djot-parser-next parser))))))
    (should (string-search "<title>Override</title>"
                           (djot-export-html doc '(:title "Override"))))
    (should (string-search "<title>First H1 &amp; &lt;x&gt;</title>"
                           (djot-export-html events opts)))
    (1+ (length events))))

(defun djot-fv--ev-check-long (doc expected)
  "Check DOC against EXPECTED HTML for fresh and partial consumption."
  (should (equal (djot-events-to-html (djot-parse doc)) expected))
  (should (equal (djot-render-html doc) expected))
  ;; Hand off inside a preceding paragraph and just after its end.
  (dolist (k '(1 3))
    (let ((cursor (djot-parser-create (concat "lead\n\n" doc))))
      (dotimes (_ k) (djot-parser-next cursor))
      (should (equal (djot-events-to-html cursor)
                     (if (= k 1) (concat "lead</p>\n" expected) expected)))
      (should-not (djot-parser-next cursor)))))

(defun djot-fv--ev-check-note-flush ()
  "Keep the backlink in the final paragraph when its end hits the threshold."
  (let* ((limit djot--html-flush-threshold)
         (n (/ (- limit 12) 4))
         (doc (concat "Ref *a* [^a].\n\n[^a]: "
                      (mapconcat #'identity (make-list n "*x*") " ") "\n"))
         (events (djot-parse doc))
         (expected
          (concat "<p>Ref <strong>a</strong> <a id=\"fnref1\" href=\"#fn1\""
                  " role=\"doc-noteref\"><sup>1</sup></a>.</p>\n"
                  "<section role=\"doc-endnotes\">\n<hr>\n<ol>\n"
                  "<li id=\"fn1\">\n<p>"
                  (mapconcat #'identity (make-list n "<strong>x</strong>") " ")
                  "<a href=\"#fnref1\" role=\"doc-backlink\">"
                  "\u21a9\ufe0e</a></p>\n</li>\n</ol>\n</section>\n")))
    (should (equal (nthcdr (1- limit) events)
                   '((end paragraph) (end footnote-item)
                     (end footnote-section))))
    (djot-fv--ev-check-long doc expected)
    (length events)))

(defun djot-fv--ev-check-flushes (blocks)
  "Force BLOCKS real output flushes and count budgeted top-level batches.
Every paragraph is longer than one input budget.  Each link opener
immediately follows an output flush, so its pending output must be empty."
  (let ((link (symbol-function 'djot--push-link-open))
        (batch (symbol-function 'djot--emit-top-batch))
        (limit djot--html-flush-threshold)
        (budget (* 64 djot--html-batch-lines))
        (marks 0) (batches 0) docs html)
    (dotimes (i blocks)
      ;; Each ellipsis is one event.  After the first flush, a link
      ;; (three events) and a paragraph end precede the next paragraph.
      (let ((n (- limit (if (zerop i) 1 5))))
        (should (> (* 3 n) budget))
        (push (concat (make-string (* 3 n) ?.) "[L](u)\n\n") docs)
        (push (concat "<p>" (make-string n ?\u2026)
                      "<a href=\"u\">L</a></p>\n") html)))
    (let ((doc (apply #'concat (nreverse docs)))
          (expected (apply #'concat (nreverse html))))
      (cl-letf (((symbol-function 'djot--emit-top-batch)
                 (lambda (state &optional size)
                   (when (equal size budget) (cl-incf batches))
                   (funcall batch state size)))
                ((symbol-function 'djot--push-link-open)
                 (lambda (meta out &optional url-fn)
                   (unless out (cl-incf marks))
                   (funcall link meta out url-fn))))
        (should (equal (djot-render-html doc) expected)))
      (should (= marks blocks))
      (should (= batches blocks))
      (djot-fv--ev-check-long doc expected)
      (list (length doc) (length (djot-parse doc)) marks batches))))

(defun djot-fv--ev-literal-cuts ()
  "Check hand-written fragments before enumerating their handoff points."
  (dolist (case djot-fv--ev-literals)
    (should (equal (djot-render-html (car case)) (cdr case))))
  (djot-fv--ev-check-handoff (mapcar #'car djot-fv--ev-literals)))

;;;; ERT entry points and extended sweep

(ert-deftest djot-fv-events-literal-fragments ()
  "Check shared HTML helpers against fixed outputs and every handoff."
  (should (equal (djot-fv--ev-literal-cuts) '(5 72))))

(ert-deftest djot-fv-events-page-title ()
  "Check the first unread heading, fallback and explicit titles."
  (should (= (djot-fv--ev-check-titles) 18)))

(ert-deftest djot-fv-events-flush-boundaries ()
  "Cross real refill and flush thresholds with and without footnotes."
  (djot-fv--ev-check-note-flush)
  (djot-fv--ev-check-flushes 2))

(ert-deftest djot-fv-events-pull-handoff ()
  "Check exact remaining HTML and cursor exhaustion at every handoff point."
  (should (equal (djot-fv--ev-check-handoff djot-fv--ev-handoff-docs)
                 '(16 280))))

(ert-deftest djot-fv-events-readonly-and-observer ()
  "Verify repeated consumption immutability and observer non-interference."
  (let ((hits (djot-fv--ev-check-readonly-and-observer)))
    (should (cl-every (lambda (n) (> n 0)) hits))))

(ert-deftest djot-fv-events-isolation-and-damage ()
  "Verify multi-buffer/version isolation and Font Lock damage preservation."
  (should (djot-fv--ev-check-isolation-and-damage)))

(ert-deftest djot-fv-events-ends-newline ()
  "Check `djot--html-ends-newline-p' over all short out/flushed chunkings."
  (should (= (djot-fv--ev-check-ends-newline) 961)))

(defun djot-fv-events-check-full ()
  "Extend FV6 handoff verification with multi-block and multi-flush documents."
  (let* ((big-para (mapconcat (lambda (i) (format "w%d *e%d* " i i))
                              (number-sequence 1 40) ""))
         (extra (list (concat "# T1\n\n" big-para "\n\n## T2\n\n- a\n- b\n")
                      (concat "Ref [^1] [^2] [^3].\n\n"
                              "[^1]: *n1*\n\n[^2]:\n  - i1\n  - i2\n\n"
                              "[^3]:\n  > q\n")))
         (r1 (djot-fv--ev-check-handoff
              (append djot-fv--ev-handoff-docs extra)))
         (r2 (djot-fv--ev-check-readonly-and-observer))
         (r3 (djot-fv--ev-check-ends-newline))
         (literal (djot-fv--ev-literal-cuts))
         (titles (djot-fv--ev-check-titles))
         (note (djot-fv--ev-check-note-flush))
         (large (djot-fv--ev-check-flushes 4)))
    (djot-fv--ev-check-isolation-and-damage)
    (princ (format (concat "FV6 docs=%d handoffs=%d obs=%S nl=%d titles=%d "
                           "note-events=%d (chars events flushes batches)=%S\n")
                   (+ (car r1) (car literal)) (+ (cadr r1) (cadr literal))
                   r2 r3 titles note large))))

(provide 'djot-fv-events)
;;; djot-fv-events.el ends here
