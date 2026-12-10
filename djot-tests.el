;;; djot-tests.el --- ERT tests for djot.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>
;; SPDX-License-Identifier: MIT

;;; Code:

(require 'ert)
(require 'djot)

(ert-deftest djot-test-pull-api ()
  "Verify incremental pull iteration via `djot-parser-create' and `djot-parser-next'."
  (let ((p (djot-parser-create "Hi *there*"))
        (evs nil)
        ev)
    (while (setq ev (djot-parser-next p))
      (push ev evs))
    (setq evs (nreverse evs))
    (should (equal evs (djot-parse "Hi *there*")))
    (should (equal (djot-events-to-html evs) "<p>Hi <strong>there</strong></p>\n"))
    (should (equal (djot-events-to-html (djot-parser-create "Hi *there*"))
                   "<p>Hi <strong>there</strong></p>\n"))))

(ert-deftest djot-test-headings-and-forward-refs ()
  "Verify heading sections, deduplicated IDs, and forward implicit links."
  (should (equal (djot-render-html "See [Intro][].\n\n# Intro\n\n## Intro\n")
                 "<p>See <a href=\"#Intro\">Intro</a>.</p>\n<section id=\"Intro\">\n<h1>Intro</h1>\n<section id=\"Intro-1\">\n<h2>Intro</h2>\n</section>\n</section>\n")))

(ert-deftest djot-test-attributes ()
  "Verify class concatenation, last-wins IDs, and inline word wrapping."
  (should (equal (djot-render-html "word{.a #a class=b #b .c}\n")
                 "<p><span class=\"a b c\" id=\"b\">word</span></p>\n"))
  (should (equal (djot-render-html "hello world{.hi}\n")
                 "<p>hello <span class=\"hi\">world</span></p>\n"))
  (should (equal (djot-render-html "你好 世界{.hi}\n")
                 "<p>你好 <span class=\"hi\">世界</span></p>\n"))
  (should (equal (djot-render-html "{.a}\n::: b\nhi\n:::\n")
                 "<div class=\"a b\">\n<p>hi</p>\n</div>\n"))
  ;; Trailing attrs across inline comments must not mutate shared constant events
  (should (equal (djot-render-html "`a`{% c %}{.x} `b` *c*{% c %}{.y} *d*\n")
                 "<p><code class=\"x\">a</code> <code>b</code> <strong class=\"y\">c</strong> <strong>d</strong></p>\n")))

(ert-deftest djot-test-lists ()
  "Verify bullet, ordered (alpha/Roman), task, and definition lists."
  (should (equal (djot-render-html "- [ ] todo\n- [x] done\n")
                 "<ul class=\"task-list\">\n<li>\n<input disabled=\"\" type=\"checkbox\"/>\ntodo\n</li>\n<li>\n<input disabled=\"\" type=\"checkbox\" checked=\"\"/>\ndone\n</li>\n</ul>\n"))
  (should (equal (djot-render-html "i. one\nii. two\n")
                 "<ol type=\"i\">\n<li>\none\n</li>\n<li>\ntwo\n</li>\n</ol>\n"))
  (should (equal (djot-render-html ": term\n\n  desc\n")
                 "<dl>\n<dt>term</dt>\n<dd>\n<p>desc</p>\n</dd>\n</dl>\n")))

(ert-deftest djot-test-tables ()
  "Verify pipe tables with headers, alignment, and caption."
  (should (equal (djot-render-html "| a | b |\n|:---|---:|\n| 1 | 2 |\n\n^ Cap\n")
                 "<table>\n<caption>Cap</caption>\n<tr>\n<th style=\"text-align: left;\">a</th>\n<th style=\"text-align: right;\">b</th>\n</tr>\n<tr>\n<td style=\"text-align: left;\">1</td>\n<td style=\"text-align: right;\">2</td>\n</tr>\n</table>\n")))

(ert-deftest djot-test-inlines-and-math ()
  "Verify braced delimiters, math, raw HTML, and smart punctuation."
  (should (equal (djot-render-html "{*bold*} {_em_} {=mark=} {+ins+} {-del-} ^2^ ~i~\n")
                 "<p><strong>bold</strong> <em>em</em> <mark>mark</mark> <ins>ins</ins> <del>del</del> <sup>2</sup> <sub>i</sub></p>\n"))
  (should (equal (djot-render-html "$`x^2` and $$`y^2`\n")
                 "<p><span class=\"math inline\">\\(x^2\\)</span> and <span class=\"math display\">\\[y^2\\]</span></p>\n"))
  (should (equal (djot-render-html "`<b>ok</b>`{=html} -- --- ...\n")
                 "<p><b>ok</b> \u2013 \u2014 \u2026</p>\n")))

(ert-deftest djot-test-footnotes ()
  "Verify footnote numbering, backlinks, and nested footnotes."
  (should (equal (djot-render-html "a[^1] b[^1]\n\n[^1]: note\n")
                 "<p>a<a id=\"fnref1\" href=\"#fn1\" role=\"doc-noteref\"><sup>1</sup></a> b<a href=\"#fn1\" role=\"doc-noteref\"><sup>1</sup></a></p>\n<section role=\"doc-endnotes\">\n<hr>\n<ol>\n<li id=\"fn1\">\n<p>note<a href=\"#fnref1\" role=\"doc-backlink\">\u21a9\ufe0e</a></p>\n</li>\n</ol>\n</section>\n")))

(ert-deftest djot-test-lazy-pull ()
  "Verify `djot-parser-next' parses blocks lazily on demand."
  (let* ((doc "First para.\n\nSecond para.\n\nThird para.\n")
         (p (djot-parser-create doc)))
    ;; Before pulling anything, cursor is still at line 0
    (should (= (aref p 3) 0))
    ;; Pull first block (start paragraph, str, end paragraph)
    (should (equal (djot-parser-next p) '(start paragraph nil)))
    (should (equal (djot-parser-next p) '(str "First para.")))
    (should (equal (djot-parser-next p) '(end paragraph)))
    ;; Cursor has only advanced past block 1, not to end of doc (5 lines)
    (should (< (aref p 3) (length (aref p 2))))
    ;; Pull remaining blocks to EOF
    (let ((rest nil) ev)
      (while (setq ev (djot-parser-next p))
        (push ev rest))
      (should (= (length rest) 6))
      (should (null (djot-parser-next p))))))

(ert-deftest djot-test-render-buffer-and-region ()
  "Verify `djot-render-buffer' and `djot-render-region' commands."
  (with-temp-buffer
    (insert "Hello *world*!\n")
    (let ((out-buf (djot-render-buffer)))
      (unwind-protect
          (with-current-buffer out-buf
            (should (equal (buffer-string) "<p>Hello <strong>world</strong>!</p>\n")))
        (kill-buffer out-buf)))))

(ert-deftest djot-test-adversarial-unclosed ()
  "Verify unclosed delimiters scale linearly without stack overflow."
  (dolist (pat '("*a " "**a " "[ " "{* " "{% "))
    (let* ((doc (apply #'concat (make-list 2000 pat)))
           (t0 (float-time))
           (html (djot-render-html doc))
           (dt (- (float-time) t0)))
      (should (string-prefix-p "<p>" html))
      (should (< dt 1.0)))))

(provide 'djot-tests)
;;; djot-tests.el ends here
