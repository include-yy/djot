;;; djot-fv-events.el --- Event streams & handoff -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV6 checks for event stream consumption contracts:
;; - Exhaustive Pull-to-HTML mid-stream handoff at every event boundary
;;   0..N against an independent tail renderer (covering tight/loose
;;   lists, blockquote/div inside tight lists, headings, tables, nested
;;   images, multi-footnote backlinks and repeated references).
;; - Exhaustion of the parser cursor after handoff.
;; - Read-only reusability of `djot-parse' event lists and shared payloads.
;; - Observer non-interference on full and mid-stream Pull consumption.
;; - Multi-buffer / multi-version isolation and preview non-consumption of
;;   Font Lock damage ranges.
;; - Chunk-split invariance of `djot--html-ends-newline-p'.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-html)
(require 'djot-incremental)

;;;; Independent tail HTML reference renderer

(defun djot-fv--ev-escape (s)
  "Independent HTML text escaper for S."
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

(defun djot-fv--ev-render-tail (events k)
  "Independently render the remaining HTML after pulling K items of EVENTS.
Recovers enclosing close-stack, tight-stack, image-depth and footnote
numbers from the prefix EVENTS[0..K) without calling `djot--html-resume',
skips any remaining alt-text of an already-opened image, and renders
the unread tail starting from an empty output buffer."
  (let* ((n (length events))
         (tight nil)
         (closers nil)
         (images 0)
         (fn-nums (make-hash-table :test #'equal))
         (i 0))
    ;; Phase 1: track state across the K events already pulled by caller.
    (while (< i k)
      (let* ((ev (nth i events))
             (tag (car ev))
             (kind (cadr ev))
             (meta (caddr ev)))
        (pcase tag
          ('start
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
      (let ((ev (nth i events)))
        (pcase ev
          (`(start image ,_) (setq images (1+ images)))
          ('(end image) (setq images (1- images)))))
      (setq i (1+ i)))
    ;; Phase 3: render remaining events EVENTS[i..n) from fresh empty output.
    (let ((out ""))
      (cl-labels
          ((emit (s) (setq out (concat out s)))
           (render-single (ev)
             ;; Render one leaf/tag event via `djot-events-to-html' only where
             ;; no stack state matters; stateful tags are handled below.
             (djot-events-to-html (list ev))))
        (while (< i n)
          (let* ((ev (nth i events))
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
                  ;; Collect all nested image events up to matching (end image).
                  (let ((depth 1) (sub (list ev)))
                    (while (and (< i n) (> depth 0))
                      (let ((cev (nth i events)))
                        (setq i (1+ i))
                        (push cev sub)
                        (pcase cev
                          (`(start image ,_) (setq depth (1+ depth)))
                          ('(end image) (setq depth (1- depth))))))
                    (emit (djot-events-to-html (nreverse sub)))))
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
                 (let ((id-part (if seen "" (format " id=\"fnref%d\"" num))))
                   ;; Only bare or simple-attr refs appear in corpus;
                   ;; delegate attr serialization when attrs are non-nil.
                   (if attrs
                       ;; Force `seen' state by prepending dummy refs.
                       (let (prefix)
                         (dotimes (m (1- num))
                           (push (list 'footnote-ref (format "__fv6_%d" m))
                                 prefix))
                         (when seen (push (list 'footnote-ref lbl) prefix))
                         (let* ((pre (nreverse prefix))
                                (pre-html (djot-events-to-html pre))
                                (both (djot-events-to-html
                                       (append pre (list ev)))))
                           (emit (substring both (length pre-html)))))
                     (emit (format
                            (concat "<a%s href=\"#fn%d\""
                                    " role=\"doc-noteref\"><sup>%d</sup></a>")
                            id-part num num))))))
              (_ (emit (render-single ev)))))))
      out)))

;;;; Test documents covering every stateful resume branch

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
  "Documents exercising every `djot--html-resume' and render branch.")

;;;; Checks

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
          (error "FV6 list vs render-html mismatch on %S" doc))
        (unless (equal full-html (djot-events-to-html (djot-parser-create doc)))
          (error "FV6 fresh pull vs render-html mismatch on %S" doc))
        ;; Enumerate ALL handoff points 0..N inclusive.
        (dotimes (k (1+ n))
          (setq cuts (1+ cuts))
          (let ((p (djot-parser-create doc))
                pulled)
            (dotimes (_ k)
              (push (djot-parser-next p) pulled))
            (setq pulled (nreverse pulled))
            (unless (equal pulled (take k full))
              (error "FV6 pulled prefix mismatch at k=%d on %S" k doc))
            (let ((got (djot-events-to-html p))
                  (want (djot-fv--ev-render-tail full k)))
              (unless (equal got want)
                (error "FV6 handoff k=%d/%d mismatch on %S\nwant: %S\ngot:  %S"
                       k n doc want got))
              (when (= k 0)
                (unless (equal got full-html)
                  (error "FV6 handoff k=0 differed from full HTML on %S" doc)))
              (when (= k n)
                (unless (equal got "")
                  (error "FV6 exhausted parser did not yield empty on %S" doc)))
              ;; Cursor must be completely exhausted after handoff.
              (when (djot-parser-next p)
                (error "FV6 parser not exhausted after handoff k=%d" k))
              (unless (equal (djot-events-to-html p) "")
                (error "FV6 second handoff did not yield empty string")))))))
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
             (page (djot-export-html events)))
        (unless (and (equal h1 h2) (stringp page))
          (error "FV6 repeated consumption differed on %S" doc))
        (unless (equal (prin1-to-string events) snap)
          (error "FV6 djot-events-to-html mutated event payload on %S" doc))
        ;; Verify top-level cons spine identities were not spliced or mutated.
        (let ((p events) (c cells))
          (while c
            (unless (eq p (car c))
              (error "FV6 event list spine mutated on %S" doc))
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
          (error "FV6 observer altered emitted events on %S" doc))
        (when (> (length plain) 2)
          (let* ((k (/ (length plain) 2))
                 (p-plain (djot-parser-create doc))
                 (p-obs (djot--make-parser doc nil obs)))
            (dotimes (_ k)
              (djot-parser-next p-plain)
              (djot-parser-next p-obs))
            (unless (equal (djot-events-to-html p-obs)
                           (djot-events-to-html p-plain))
              (error "FV6 observer altered mid-stream handoff on %S" doc))))))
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
                (error "FV6 buf-a html mismatch"))
              ;; Render preview buffer and verify damage is still pending!
              (let ((preview (djot-render-buffer)))
                (unwind-protect
                    (with-current-buffer preview
                      (unless (equal (buffer-string) html1)
                        (error "FV6 preview buffer content mismatch")))
                  (when (buffer-live-p preview) (kill-buffer preview))))
              (let ((dmg (djot--edit-take-damage)))
                (unless (and (consp dmg) (< (car dmg) (cdr dmg)))
                  (error "FV6 preview/events consumed Font Lock damage: %S"
                         dmg)))
              ;; Previous snapshot A0 must remain intact.
              (unless (equal (prin1-to-string snap-a0) snap-a0-str)
                (error "FV6 buf-a edit mutated old version snapshot"))
              (unless (not (equal ev1 snap-a0))
                (error "FV6 buf-a did not reflect edit"))))
          ;; Buffer B and its mid-stream Pull parser must be unaffected.
          (with-current-buffer buf-b
            (unless (equal (djot-buffer-events) snap-b0)
              (error "FV6 buf-a edit leaked into buf-b"))
            (unless (equal (prin1-to-string snap-b0) snap-b0-str)
              (error "FV6 buf-b snapshot mutated"))
            (let ((want (djot-fv--ev-render-tail snap-b0 2))
                  (got (djot-events-to-html p-b)))
              (unless (equal got want)
                (error "FV6 buf-b pull parser corrupted: %S vs %S" got want))))
          ;; Killing buffer B must not disturb buffer A's cache or snapshots.
          (kill-buffer buf-b)
          (setq buf-b nil)
          (with-current-buffer buf-a
            (unless (equal (djot-buffer-events) (djot-parse (buffer-string)))
              (error "FV6 killing buf-b disturbed buf-a"))
            (unless (equal (prin1-to-string snap-a0) snap-a0-str)
              (error "FV6 killing buf-b mutated buf-a snapshot"))))
      (when (and buf-a (buffer-live-p buf-a)) (kill-buffer buf-a))
      (when (and buf-b (buffer-live-p buf-b)) (kill-buffer buf-b))))
  t)

(defun djot-fv--ev-check-ends-newline ()
  "Exhaustively check `djot--html-ends-newline-p' across chunk splits."
  (let ((pieces '("" "a" "\n" "x\n" "\ny"))
        (checked 0))
    (cl-labels ((lists (limit)
                  (let ((res (list nil)))
                    (dotimes (_ limit)
                      (let (next)
                        (dolist (lst res)
                          (dolist (p pieces)
                            (push (cons p lst) next)))
                        (setq res (append res next))))
                    res)))
      (let ((all (lists 2)))
        (dolist (out all)
          (dolist (flushed all)
            (setq checked (1+ checked))
            (let* ((joined (apply #'concat
                                  (append (reverse flushed) (reverse out))))
                   (want (string-suffix-p "\n" joined))
                   (got (and (djot--html-ends-newline-p out flushed) t)))
              (unless (eq got want)
                (error "FV6 ends-newline mismatch out=%S flushed=%S"
                       out flushed)))))))
    checked))

;;;; ERT entry points and extended sweep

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
  (should (= (djot-fv--ev-check-ends-newline) 1296)))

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
         (r3 (djot-fv--ev-check-ends-newline)))
    (djot-fv--ev-check-isolation-and-damage)
    (princ (format "FV6 docs=%d handoffs=%d obs=%S nl=%d\n"
                   (car r1) (cadr r1) r2 r3))))

(provide 'djot-fv-events)
;;; djot-fv-events.el ends here
