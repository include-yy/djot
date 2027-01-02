;;; djot-tests.el --- ERT tests for djot.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>
;; SPDX-License-Identifier: MIT

;;; Code:

(require 'ert)
(require 'djot)
(require 'djot-html)
(require 'djot-incremental)

(defsubst djot-t--owner ()
  (and djot--edit-cache (djot--cache-owner djot--edit-cache)))
(defsubst djot-t--ctx ()
  (and djot--edit-cache (djot--cache-context djot--edit-cache)))
(defsubst djot-t--blocks ()
  (and djot--edit-cache (djot--cache-blocks djot--edit-cache)))
(defsubst djot-t--index ()
  (and djot--edit-cache (djot--cache-index djot--edit-cache)))
(defsubst djot-t--groups ()
  (and djot--edit-cache (djot--cache-chunks djot--edit-cache)))
(defsubst djot-t--paths ()
  (and djot--edit-cache (djot--cache-paths djot--edit-cache)))
(defsubst djot-t--dirty ()
  (and djot--edit-cache (djot--cache-dirty djot--edit-cache)))
(defsubst djot-t--damage ()
  (and djot--edit-cache (djot--cache-damage djot--edit-cache)))
(defsubst djot-t--span ()
  (and djot--edit-cache (djot--cache-span djot--edit-cache)))

(ert-deftest djot-test-pull-api ()
  "Pull all events through the parser's public iteration API."
  (let ((p (djot-parser-create "Hi *there*"))
        (evs nil)
        ev)
    (while (setq ev (djot-parser-next p))
      (push ev evs))
    (setq evs (nreverse evs))
    (should (equal evs (djot-parse "Hi *there*")))
    (should (equal (djot-render-html evs)
                   "<p>Hi <strong>there</strong></p>\n"))
    (should (equal (djot-render-html (djot-parser-create "Hi *there*"))
                   "<p>Hi <strong>there</strong></p>\n"))))

(ert-deftest djot-test-headings-and-forward-refs ()
  "Verify heading sections, deduplicated IDs, and forward implicit links."
  (should (equal (djot-render-html "See [Intro][].\n\n# Intro\n\n## Intro\n")
                 (concat
                  "<p>See <a href=\"#Intro\">Intro</a>.</p>\n"
                  "<section id=\"Intro\">\n<h1>Intro</h1>\n"
                  "<section id=\"Intro-1\">\n<h2>Intro</h2>\n"
                  "</section>\n</section>\n"))))

(ert-deftest djot-test-heading-footnote-labels ()
  "Omit complete note labels from IDs and implicit references only."
  (let ((events (djot-parse "See [ABC][].\n\n# A[^x]B[^y]C")))
    (should (member '(start link nil (:href "#ABC")) events))
    (should (member '(start section (("id" . "ABC")) nil) events))
    (should (member '(footnote-ref "y" nil) events)))
  (should (equal (djot--heading-without-notes "a[^]b[^ok]c[^open[^more")
                 "a[^]bc[^open[^more"))
  (should (equal (djot--heading-without-notes "a[^x[^y]b") "ab"))
  (should (equal (car (djot-parse "# Hi [^a\nthere] *z*"))
                 '(start section (("id" . "Hi-z")) nil))))

(ert-deftest djot-test-heading-id-cleanup ()
  "Normalize heading IDs consistently across simple and complex titles."
  (let ((ids (make-hash-table :test #'equal)))
    (should (equal (djot--slugify "One_two-3" ids) "One_two-3"))
    (should (equal (djot--slugify "A - b" ids) "A---b"))
    (should (equal (djot--slugify " a \t b! " ids) "a-b"))
    (should (equal (djot--slugify "a b" ids) "a-b-1"))
    (should (equal (djot--slugify "x/y" ids) "x-y"))
    (should (equal (djot--slugify "中文 标题" ids) "中文-标题"))))

(ert-deftest djot-test-heading-punctuation ()
  "Generated anchors and forward links share the same separator rules."
  (let ((events (djot-parse "See [A/B][].\n\n# A/B\n\n# A...B")))
    (should (member '(start link nil (:href "#A-B")) events))
    (should (member '(start section (("id" . "A-B-1")) nil) events)))
  (dolist (pair '(("That's all!" . "That's-all") ("中/文！" . "中-文！")
                  ("ab*cd*ef" . "abcdef") ("A/B & C" . "A-B-C")))
    (let ((first (car (djot-parse (concat "# " (car pair))))))
      (should (equal (cdar (nth 2 first)) (cdr pair))))))

(ert-deftest djot-test-list-second-paragraph ()
  "Continue only an open paragraph after an internal item separator."
  (should (equal (djot-render-html "- a\n\n  b\nc\n- d")
                 (concat "<ul>\n<li>\n<p>a</p>\n<p>b\nc</p>\n</li>\n"
                         "<li>\n<p>d</p>\n</li>\n</ul>\n")))
  (dolist (text '("- a\n\n  b\n\nc" "- a\n\n  ~~~\n  x\n  ~~~\nc"))
    (should (string-suffix-p "</ul>\n<p>c</p>\n" (djot-render-html text)))))

(ert-deftest djot-test-nested-braced-delimiters ()
  "Pair identical markers inside out, preserving escapes and attributes."
  (dolist (tag '(("*" . "strong") ("_" . "em") ("=" . "mark")
                 ("+" . "ins") ("-" . "del") ("^" . "sup") ("~" . "sub")))
    (let* ((m (car tag)) (name (cdr tag))
           (doc (concat "{" m "a {" m "b" m "}{.i} c" m "}")))
      (should (equal (djot-render-html doc)
                     (format "<p><%s>a <%s class=\"i\">b</%s> c</%s></p>\n"
                             name name name name)))))
  (should (equal (djot-render-html "{*a {*b*}")
                 "<p>{*a <strong>b</strong></p>\n"))
  (should (equal (djot-render-html "{*a \\{* b `*}`*}")
                 "<p><strong>a {* b <code>*}</code></strong></p>\n")))

(ert-deftest djot-test-deep-inline-frames ()
  "Nested spans and braced pairs use bounded Lisp evaluation depth."
  (let ((max-lisp-eval-depth 400) (n 2048))
    (dolist (pair '(("[a " . "]{.s}") ("{*a " . "*}")))
      (let* ((text (concat (apply #'concat (make-list n (car pair))) "x"
                           (apply #'concat (make-list n (cdr pair)))))
             (events (djot-parse text)))
        (should (= (length events) (+ 2 (* 3 n))))
        (let* ((span (equal (car pair) "[a "))
               (open (if span "<span class=\"s\">a " "<strong>a "))
               (close (if span "</span>" "</strong>")))
          (should (equal (djot-render-html text)
                         (concat "<p>" (apply #'concat (make-list n open))
                                 "x" (apply #'concat (make-list n close))
                                 "</p>\n"))))
        (should (equal (djot-render-html events)
                       (djot-render-html text))))))
  (should (equal (djot-render-html "\"a [b {*'c'*} d]{.s} e\"")
                 (concat "<p>“a <span class=\"s\">b <strong>’c’</strong>"
                         " d</span> e”</p>\n"))))

(ert-deftest djot-test-alternating-inline-markers ()
  "Restore every inline frame, including a run with an attributed gap."
  (let ((max-lisp-eval-depth 400) (n 512))
    (dolist (case '(("*[a _[a " "]{.s}_]{.s}*"
                     "<strong><span class=\"s\">a <em><span class=\"s\">a "
                     "</span></em></span></strong>")
                    ("**[a " "](u)*{.i} z*"
                     "<strong><strong class=\"i\"><a href=\"u\">a "
                     "</a></strong> z</strong>")))
      (let* ((s (concat (apply #'concat (make-list n (nth 0 case))) "x"
                        (apply #'concat (make-list n (nth 1 case)))))
             (html (concat "<p>" (apply #'concat (make-list n (nth 2 case)))
                           "x" (apply #'concat (make-list n (nth 3 case)))
                           "</p>\n")))
        (should (equal (djot-render-html s) html))
        (should (equal (djot-render-html (djot-parse s)) html))))
    (let ((broken (concat (apply #'concat (make-list n "*[a ")) "end")))
      (should (equal (djot-render-html broken)
                     (concat "<p>" broken "</p>\n"))))))

(ert-deftest djot-test-delimiters-inside-labels ()
  "An inner pair consumes its closer, but a lone closer can reach outside."
  (should (equal (djot-render-html "*[a *b*](u)*")
                 (concat "<p><strong><a href=\"u\">a <strong>b</strong>"
                         "</a></strong></p>\n")))
  (should (equal (djot-render-html "*[a *b](u)*")
                 "<p><strong><a href=\"u\">a *b</a></strong></p>\n"))
  (should (equal (djot-render-html "_[bar_](url)")
                 "<p><em>[bar</em>](url)</p>\n"))
  (should (equal (djot-render-html "'*'![a *x*](img) y*")
                 "<p>‘*’<img alt=\"a x\" src=\"img\"> y*</p>\n")))

(ert-deftest djot-test-deep-labels ()
  "Parse nested image and link labels without growing the Lisp call stack."
  (let ((max-lisp-eval-depth 400) (n 1024))
    (dolist (pair '(("![" . "](img)") ("[" . "](url)")
                    ("![" . "][r]") ("[" . "][r]")
                    ("![" . "][]") ("[" . "][]")))
      (let* ((image (equal (car pair) "!["))
             (text (concat (apply #'concat (make-list n (car pair))) "x"
                           (apply #'concat (make-list n (cdr pair)))
                           "\n\n[r]: /r\n[x]: /x"))
             (events (djot-parse text))
             (target (pcase (cdr pair)
                       ("][]" "/x") ("][r]" "/r")
                       ("](url)" "url") (_ "img"))))
        (should (= (length events) (+ 3 (* 2 n))))
        (should (equal (djot-render-html events) (djot-render-html text)))
        (should (equal (djot-render-html text)
                       (if image
                           (format "<p><img alt=\"x\" src=\"%s\"></p>\n"
                                   target)
                         (concat "<p>"
                                 (apply #'concat
                                        (make-list n (format "<a href=\"%s\">"
                                                             target)))
                                 "x" (apply #'concat (make-list n "</a>"))
                                 "</p>\n"))))))))

(ert-deftest djot-test-nested-implicit-labels ()
  "Resolve each implicit key once and preserve the surrounding label mode."
  (let* ((source (concat "![a [\"b\"][] [c][][^n]][]{.out} [^n]\n\n"
                         "[a b c]: /img\n[b]: /b\n[c]: /c\n[^n]: note"))
         (events (djot-parse source)))
    (should (member '(start link nil (:href "/b")) events))
    (should (member '(start link nil (:href "/c")) events))
    (should (string-prefix-p
             (concat "<p><img alt=\"a b c\" src=\"/img\" class=\"out\"> "
                     "<a id=\"fnref1\"")
             (djot-render-html events)))
    (should (equal (djot-render-html events) (djot-render-html source))))
  (should (equal (djot-render-html
                  "[a ![b](x) c][] \"d\"\n\n[a b c]: /label")
                 (concat "<p><a href=\"/label\">a <img alt=\"b\" src=\"x\">"
                         " c</a> “d”</p>\n"))))

(ert-deftest djot-test-destination-brackets ()
  "A raw bracket can start another label in an unfinished destination."
  (dolist (s '("[x](a[b)" "![x](a[b])" "[x](http://[::1]/)"))
    (should (equal (djot-render-html s) (concat "<p>" s "</p>\n"))))
  (let* ((n 1000)
         (text (concat (apply #'concat (make-list n "[a]("))
                       "b" (make-string n ?\)))))
    (should (equal (djot-render-html text)
                   (concat "<p>" (apply #'concat (make-list (1- n) "[a]("))
                           "<a href=\"b\">a</a>" (make-string (1- n) ?\))
                           "</p>\n"))))
  (should (equal (djot-render-html "[x](a[b](u))")
                 "<p>[x](a<a href=\"u\">b</a>)</p>\n"))
  (should (equal (djot-render-html "[x](http://\\[::1\\]/)")
                 "<p><a href=\"http://[::1]/\">x</a></p>\n"))
  (should (equal (djot-render-html "[x](a`[b`)")
                 "<p><a href=\"a`[b`\">x</a></p>\n")))

(ert-deftest djot-test-destination-labels ()
  "Completed labels in a destination supply text, never child events."
  (dolist (url '("[^]" "[^n][^n]" "![a][]" "[a][b]" "[a]{.s}"
                 "a(b[^n])c" " [^!![[a][][^n]a*}-^" "[[a][]][]"))
    (dolist (image '(nil t))
      (let* ((text (concat (if image "!" "") "[x](" url ")"))
             (kind (if image 'image 'link))
             (props (list (if image :src :href) url))
             (events (djot-parse text)))
        (ert-info ((format "Input %S" text))
          (should (equal events
                         (list '(start paragraph nil nil)
                               (list 'start kind nil props)
                               '(str "x") (list 'end kind) '(end paragraph))))
          (should (equal (djot-render-html text)
                         (djot-render-html events)))))))
  (let* ((doc "![x[^a]]([^b]) [y]([^c])[^n]\n\n[^n]: visible")
         (events (djot-parse doc)))
    (should (equal (seq-filter (lambda (ev) (eq (car ev) 'footnote-ref))
                               events)
                   '((footnote-ref "n" nil))))
    (should (string-prefix-p
             (concat "<p><img alt=\"x\" src=\"[^b]\"> <a href=\"[^c]\">y</a>"
                     "<a id=\"fnref1\" href=\"#fn1\"")
             (djot-render-html doc)))))

(ert-deftest djot-test-destination-precedence ()
  "Preserve the nearest live opener when a target has a second suffix."
  (dolist (pair '(("[x](a[b](u))" . "[x](a<a href=\"u\">b</a>)")
                  ("[x](][b)" . "[x](][b)")
                  ("[x](a[b] [c][])" . "[x](a[b] <a>c</a>)")
                  ("[x]([a][b)" . "[x]([a][b)")
                  ("[x](a\\[b\\][^n])" . "<a href=\"a[b][^n]\">x</a>")
                  ("[x]([^a\\]b])" . "<a href=\"[^a\\]b]\">x</a>")
                  ("[x]([a][^a\\*b])" . "<a href=\"[a][^a*b]\">x</a>")
                  ("[x]([a)b][])" . "<a href=\"[a)b][]\">x</a>")
                  ("[x]([^a(b])" . "<a href=\"[^a(b]\">x</a>")))
    (should (equal (djot-render-html (car pair))
                   (concat "<p>" (cdr pair) "</p>\n"))))
  ;; Parentheses and reference-shaped text stay inside the destination
  ;; even under a deliberately small evaluation-depth limit.
  (let* ((max-lisp-eval-depth 400)
         (n 2048)
         (url (concat (make-string n ?\() "[a][]" (make-string n ?\)))))
    (should (equal (djot-render-html (concat "[x](" url ")"))
                   (concat "<p><a href=\"" url "\">x</a></p>\n")))))

(ert-deftest djot-test-nested-label-ownership ()
  "Keep balanced literal brackets and resolve inner references locally."
  (should (equal (djot-parse "[a[b]c](u)")
                 '((start paragraph nil nil) (start link nil (:href "u"))
                   (str "a[b]c") (end link) (end paragraph))))
  (should (equal (djot-parse "![a [b](u) c][]\n\n[a b c]: /img")
                 '((start paragraph nil nil) (start image nil (:src "/img"))
                   (str "a ") (start link nil (:href "u"))
                   (str "b") (end link) (str " c") (end image)
                   (end paragraph))))
  (let ((events (djot-parse "![a [b](u) c][missing]")))
    (should (member '(start image nil (:src nil :reference "missing"))
                    events))
    (should (member '(start link nil (:href "u")) events))
    (should (equal (djot-render-html events) "<p><img></p>\n"))))

(ert-deftest djot-test-heading-id-collisions ()
  "Skip reserved suffixes and keep empty headings distinct from a literal s."
  (let ((doc (concat "# A\n\n# A\n\n{#A-1}\n# Fixed\n\n# A\n\n# A-2\n\n"
                     "# !\n\n# s\n\n# s\n\n# ?\n"))
        ids)
    (dolist (ev (djot-parse doc))
      (when (and (eq (car ev) 'start) (eq (cadr ev) 'section))
        (push (cdr (assoc "id" (nth 2 ev))) ids)))
    (should (equal (nreverse ids)
                   '("A" "A-2" "A-1" "A-3" "A-2-1" "s-1" "s" "s-2" "s-3")))))

(defun djot-t--split-lines (str)
  "Split STR at LF or CRLF, omitting the final empty line."
  ;; Collect lines in one pass, then build the random-access vector.
  (let ((pos 0) lines nl)
    (while (setq nl (string-search "\n" str pos))
      (push (if (= pos nl)
                ""
              (substring str pos (djot--line-end str pos nl)))
            lines)
      (setq pos (1+ nl)))
    (when (or (null lines) (< pos (length str)))
      (push (substring str pos) lines))
    (vconcat (nreverse lines))))

(ert-deftest djot-test-line-endings-and-link-continuations ()
  "Normalize mixed line endings, keeping a bare CR and a final partial line."
  (should (equal (djot-t--split-lines "") [""]))
  (should (equal (djot-t--split-lines "\n\r\n中\r\n\n") ["" "" "中" ""]))
  (should (equal (djot-t--split-lines "a\r\r\n\r") ["a\r" "\r"]))
  (should (equal (djot-parse "a\r\nb\n\r\nc\rd")
                 (djot-parse "a\nb\n\nc\rd")))
  (should (equal (djot-render-html
                  "[go][a]\r\n\r\n[a]: /one\r\n  /two\n    /three")
                 "<p><a href=\"/one/two/three\">go</a></p>\n")))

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
  ;; Attaching attributes across a comment must preserve shared events.
  (should (equal (djot-render-html "`a`{% c %}{.x} `b` *c*{% c %}{.y} *d*\n")
                 (concat
                  "<p><code class=\"x\">a</code> <code>b</code>"
                  " <strong class=\"y\">c</strong> <strong>d</strong></p>\n"))))

(ert-deftest djot-test-attribute-text-fragments ()
  "Wrap only the final word in the last source fragment."
  (dolist (pair '(("abc\\*def{.x}" . "abc<span class=\"x\">*def</span>")
                  ("abc\\*def\\#ghi{.x}"
                   . "abc*def<span class=\"x\">#ghi</span>")
                  ("![x\\*y][r{.x}" . "![x<span class=\"x\">*y][r</span>")
                  ("a{%c%}b{.x}" . "a<span class=\"x\">b</span>")
                  ("a\\*{%c%}{.x}" . "a<span class=\"x\">*</span>")
                  ("a\\* b{.x}" . "a* <span class=\"x\">b</span>")
                  ("a　b{.x}" . "a　<span class=\"x\">b</span>")
                  ("a\u00a0{.x}" . "a\u00a0")))
    (should (equal (djot-render-html (car pair))
                   (concat "<p>" (cdr pair) "</p>\n")))))

(ert-deftest djot-test-inline-attribute-ownership ()
  "Only valid adjacent groups establish spans.  Preserve earlier groups."
  (dolist (pair '(("[a]{*b*}" . "[a]<strong>b</strong>")
                  ("[a]{*b*}{bad}" . "[a]<strong>b</strong>{bad}")
                  ("[a]{*b*}{.x}" . "[a]<strong class=\"x\">b</strong>")
                  ("[a]{.x}{bad}" . "<span class=\"x\">a</span>{bad}")
                  ("!{*{.x}" . "<span class=\"x\">!{*</span>")
                  ("x{*a*}{.x}" . "x<strong class=\"x\">a</strong>")
                  ("[a]{_k=v_}" . "[a]<em>k=v</em>")
                  ("[a]{-a=b-}" . "[a]<del>a=b</del>")
                  ("[a]{#}" . "[a]{#}")
                  ("[a]{.}" . "[a]{.}")
                  ("[a]{}" . "<span>a</span>")))
    (should (equal (djot-render-html (car pair))
                   (concat "<p>" (cdr pair) "</p>\n")))))

(ert-deftest djot-test-inline-attribute-recovery ()
  "A failed group must not consume subsequent links, notes or symbols."
  (should (equal (djot-render-html "a{%a}b{%c%}d") "<p>abd</p>\n"))
  (should (equal (djot-render-html "x{%{%[x](u)}")
                 "<p>x{%{%<a href=\"u\">x</a>}</p>\n"))
  (should (member '(footnote-ref "n" nil) (djot-parse "x{%a{%[^n]}")))
  (should (equal (djot-render-html "![a] b{%x](u)")
                 "<p>![a] b{%x](u)</p>\n"))
  (dolist (prefix '("_a " "_a { " "_a {%"))
    (should (equal (djot-parse (concat prefix ":x_y:"))
                   (list '(start paragraph nil nil) (list 'str prefix)
                         '(symbol "x_y") '(end paragraph)))))
  (should (equal (djot-render-html "_a {%:x_y:}z_")
                 "<p><em>a z</em></p>\n")))

(ert-deftest djot-test-note-reference-attrs ()
  "Keep attributes local to one reference and preserve backlink identity."
  (let* ((doc (concat "a[^n]{.x}{.y title=\"a&b\"} b[^n]{.z} c[^n]"
                      "\n\n[^n]: hello"))
         (events (djot-parse doc))
         (html (djot-render-html doc)))
    (should (member '(footnote-ref "n" (("class" . "x y") ("title" . "a&b")))
                    events))
    (should (member '(footnote-ref "n" (("class" . "z"))) events))
    (should (member '(footnote-ref "n" nil) events))
    (should (equal (djot-render-html events) html))
    (should (equal (djot-render-html (djot-parser-create doc)) html))
    (should (string-prefix-p
             (concat "<p>a<a id=\"fnref1\" href=\"#fn1\" role=\"doc-noteref\""
                     " class=\"x y\" title=\"a&amp;b\"><sup>1</sup></a>"
                     " b<a href=\"#fn1\" role=\"doc-noteref\" class=\"z\">"
                     "<sup>1</sup></a> c<a href=\"#fn1\" role=\"doc-noteref\">"
                     "<sup>1</sup></a></p>\n")
             html)))
  (let* ((doc "[^n]{#user HREF=bad role=bad .x} [^n]{#again}\n\n[^n]: note")
         (html (djot-render-html doc)))
    (should (string-prefix-p
             (concat "<p><a id=\"fnref1\" href=\"#fn1\" role=\"doc-noteref\""
                     " class=\"x\"><sup id=\"user\">1</sup></a> "
                     "<a href=\"#fn1\" role=\"doc-noteref\" id=\"again\">"
                     "<sup>1</sup></a></p>")
             html))
    (should (string-search "href=\"#fnref1\"" html)))
  (should (equal (djot-render-html "![x[^n]{.x}](u)")
                 "<p><img alt=\"x\" src=\"u\"></p>\n")))

(ert-deftest djot-test-note-attribute-edits ()
  "An edit changes its own reference without mutating prior snapshots."
  (with-temp-buffer
    (insert "a[^n]{.old} b[^n]\n\n[^n]: Note.\n")
    (djot-incremental-mode 1)
    (let* ((before (djot-buffer-events))
           (html (djot-render-html before)))
      (goto-char (point-min))
      (search-forward "old")
      (replace-match "new")
      (let ((after (djot-buffer-events)))
        (should (equal after (djot-parse (buffer-string))))
        (should (member '(footnote-ref "n" (("class" . "new"))) after))
        (should (member '(footnote-ref "n" nil) after))
        (should (equal (djot-render-html before) html))
        (should (string-search "class=\"old\"" html))))))

(ert-deftest djot-test-attribute-order-and-overrides ()
  "Preserve order and duplicates when the alist gains a hash index."
  (let* ((keys (mapconcat (lambda (i) (format "k%d=old" i))
                          (number-sequence 1 40) "\n  "))
         (doc (concat "{.a #first\n  " keys "\n  k1=new .b class=\"\"}\n"
                      "{#last}{k40=end .c}\ntext\n"))
         (attrs (nth 2 (car (djot-parse doc)))))
    (should (equal (mapcar #'car attrs)
                   (append '("class" "id")
                           (mapcar (lambda (i) (format "k%d" i))
                                   (number-sequence 1 40)))))
    (should (equal (cdr (assoc "class" attrs)) "a b c"))
    (should (equal (cdr (assoc "id" attrs)) "last"))
    (should (equal (cdr (assoc "k1" attrs)) "new"))
    (should (equal (cdr (assoc "k40" attrs)) "end")))
  (should (equal (djot-render-html "word{class=\"\"}{.a}{class=\"\"}{.b}")
                 "<p><span class=\"a b\">word</span></p>\n")))

(ert-deftest djot-test-multiline-attribute-state ()
  "Carry comments, escapes and quoted values across indented lines."
  (let ((doc (concat "{#id x=y\n  % note\n  end % .z title=\"first\n"
                     "  second\\\n  tail \\\"ok\\\"\"}{#bye}\nbody")))
    (should (equal (car (djot-parse doc))
                   '(start paragraph (("id" . "bye") ("x" . "y") ("class" . "z")
                                      ("title"
                                       . "first second  tail \"ok\"")) nil))))
  (should (equal (djot-render-html "{key=\"a\\a\\*b\\\\z\"}\nx")
                 "<p key=\"a\\a*b\\z\">x</p>\n"))
  (should (equal (djot-render-html "> {.a}\n> {.b}\n> body")
                 "<blockquote>\n<p class=\"a b\">body</p>\n</blockquote>\n")))

(ert-deftest djot-test-invalid-attribute-continuations ()
  "Reject partial groups without losing preceding attributes or later text."
  (should (equal (djot-render-html "word{.a}{#x bad}")
                 "<p><span class=\"a\">word</span>{#x bad}</p>\n"))
  (dolist (doc '("{.a\nunindented}\nbody" "{.a\n\n  .b}\nbody"
                 "{.a\n  .b} trailing\nbody" "{.a key=\n  x}\nbody"
                 "{title=\"open\n  still open\nbody"))
    (should (equal (car (djot-parse doc)) '(start paragraph nil nil)))))

(ert-deftest djot-test-div-indented-fences ()
  "Respect the open block of a list item or footnote during div lookahead."
  (dolist (body '("[^n]: note\n  ~~~" "- item\n  ~~~"
                  "[^n]: note\n  ::: inner" "- item\n  ::: inner"
                  "[^n]: ~~~\n  :::\n  ~~~" "- ~~~\n  :::\n  ~~~"))
    (let* ((doc (concat "::: box\n" body "\n:::\nafter"))
           (html (djot-render-html doc)))
      (ert-info ((format "Body %S" body))
        (should (string-suffix-p "</div>\n<p>after</p>\n" html))
        (should (equal html (djot-render-html (djot-parse doc)))))))
  (should (equal (djot-render-html "::: box\n- text\n  :::\nafter")
                 (concat "<div class=\"box\">\n<ul>\n<li>\ntext\n</li>\n"
                         "</ul>\n</div>\n<p>after</p>\n"))))

(ert-deftest djot-test-heading-attribute-owner ()
  "Keep an explicit heading ID and its accompanying attributes together."
  (let ((text "{.class}\n{#id}\n{attr=value}\n# heading"))
    (should (equal (djot-render-html text)
                   (concat "<section class=\"class\" id=\"id\""
                           " attr=\"value\">\n"
                           "<h1>heading</h1>\n</section>\n")))
    (should (equal (cadr (djot-parse text))
                   '(start heading nil (:level 1)))))
  (should (equal (djot-render-html "{.blue}\n# H")
                 "<section id=\"H\">\n<h1 class=\"blue\">H</h1>\n</section>\n"))
  (should (equal (djot-render-html "::: box\n{.blue #id}\n# H\n:::")
                 (concat "<div class=\"box\">\n"
                         "<h1 class=\"blue\" id=\"id\">H</h1>\n</div>\n"))))

(ert-deftest djot-test-quoted-attribute-lines ()
  "Fold physical newlines in quoted values without trimming other spaces."
  (should (equal (djot-render-html "x{title=\"a\nb\"}")
                 "<p><span title=\"a b\">x</span></p>\n"))
  (should (equal (djot-render-html "{title=\"a\n   b\"}\nx")
                 "<p title=\"a b\">x</p>\n"))
  (should (equal (djot-render-html "x{title=\"a  b\"}")
                 "<p><span title=\"a  b\">x</span></p>\n")))

(ert-deftest djot-test-redefined-links ()
  "The last explicit definition replaces the URL and attribute set."
  (dolist (definitions '("{.old}\n[x]: /one\n\n[x]: /two"
                         "[x]: /one\n\n> [x]: /two"
                         "> [x]: /one\n\n[x]: /two"
                         "[x]: /one\n\n- [x]: /two"))
    (let ((doc (concat "[x][] ![a][x]\n\n" definitions)))
      (should (string-prefix-p
               "<p><a href=\"/two\">x</a> <img alt=\"a\" src=\"/two\"></p>\n"
               (djot-render-html doc)))))
  ;; An implicit heading target cannot override an explicit reference.
  (should (string-match-p "href=\"/one\""
                          (djot-render-html "[x]: /one\n\n# x\n\n[x][]"))))

(ert-deftest djot-test-retained-boundaries ()
  "Accept non-ASCII IDs, keep non-ASCII classes literal, close one div."
  (should (equal (djot-render-html "word{#中文}")
                 "<p><span id=\"中文\">word</span></p>\n"))
  (should (equal (djot-render-html "word{.中文}") "<p>word{.中文}</p>\n"))
  (should (equal (djot-render-html "::: a\n::: b\nx\n:::\ny")
                 (concat "<div class=\"a\">\n<div class=\"b\">\n"
                         "<p>x</p>\n</div>\n<p>y</p>\n</div>\n")))
  (should (equal (djot-render-html "# H\n\n{#H}\nbody")
                 (concat "<section id=\"H-1\">\n<h1>H</h1>\n"
                         "<p id=\"H\">body</p>\n</section>\n"))))

(ert-deftest djot-test-attribute-sharing ()
  "Keep per-link overrides local and reserve IDs from earlier attribute rows."
  (should (equal (djot-render-html
                  "{a=x}\n{.b}\n[ref]: /x\n\n[one][ref]{.z} [two][ref]")
                 (concat "<p><a href=\"/x\" a=\"x\" class=\"b z\">one</a> "
                         "<a href=\"/x\" a=\"x\" class=\"b\">two</a></p>\n")))
  (should (equal (djot-render-html "{#first}\n{#final}\n# Intro\n\n# first")
                 (concat
                  "<section id=\"final\">\n<h1>Intro</h1>\n</section>\n"
                  "<section id=\"first-1\">\n<h1>first</h1>\n</section>\n"))))

(ert-deftest djot-test-lists ()
  "Verify bullet, ordered (alpha/Roman), task, and definition lists."
  (dolist (case '(("- a\n\n  b" . nil) ("- a\n\n  - b" . t)))
    (let ((opener (car (djot-parse (car case)))))
      (should (eq (plist-get (nth 3 opener) :tight) (cdr case)))))
  (should (equal (djot-render-html "- [ ] todo\n- [x] done\n")
                 (concat
                  "<ul class=\"task-list\">\n<li>\n"
                  "<input disabled=\"\" type=\"checkbox\"/>\n"
                  "todo\n</li>\n<li>\n"
                  "<input disabled=\"\" type=\"checkbox\" checked=\"\"/>\n"
                  "done\n</li>\n</ul>\n")))
  (should (equal (djot-render-html "i. one\nii. two\n")
                 (concat "<ol type=\"i\">\n<li>\none\n</li>\n"
                         "<li>\ntwo\n</li>\n</ol>\n")))
  (should (equal (djot-render-html ": term\n\n  desc\n")
                 "<dl>\n<dt>term</dt>\n<dd>\n<p>desc</p>\n</dd>\n</dl>\n")))

(ert-deftest djot-test-mixed-container-prefixes ()
  "Keep marker metadata, thematic breaks and list-item whitespace intact."
  (should (equal (djot-render-html "- > 3. - [x] done")
                 (concat "<ul>\n<li>\n<blockquote>\n<ol start=\"3\">\n<li>\n"
                         "<ul class=\"task-list\">\n<li>\n"
                         "<input disabled=\"\" type=\"checkbox\""
                         " checked=\"\"/>\n"
                         "done\n</li>\n</ul>\n</li>\n</ol>\n"
                         "</blockquote>\n</li>\n</ul>\n")))
  (should (equal (djot-render-html "- > - - -")
                 (concat
                  "<ul>\n<li>\n<blockquote>\n"
                  "<hr>\n</blockquote>\n</li>\n</ul>\n")))
  (should (equal (djot-render-html "- - 2. end\\   ")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n<ol start=\"2\">\n<li>\n"
                         "end&nbsp;\n</li>\n"
                         "</ol>\n</li>\n</ul>\n</li>\n</ul>\n")))
  ;; Keep siblings at the depth determined by the indentation rules:
  ;; 2 spaces align with the second list marker; 4 spaces align with the third.
  (should (equal (djot-render-html "- - - a\n  - next")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n<ul>\n<li>\na\n</li>\n"
                         "</ul>\n</li>\n<li>\nnext\n"
                         "</li>\n</ul>\n</li>\n</ul>\n")))
  (should (equal (djot-render-html "- - - a\n    - next")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n<ul>\n<li>\na\n</li>\n"
                         "<li>\nnext\n"
                         "</li>\n</ul>\n</li>\n</ul>\n</li>\n</ul>\n"))))

(ert-deftest djot-test-indented-list-prefixes ()
  "Dedent shared continuation lines once, preserving loose paragraphs."
  (let* ((max-lisp-eval-depth 400)
         (n 1000) (prefix (apply #'concat (make-list n "- ")))
         (indent (make-string (* 2 n) ?\s))
         (open (apply #'concat (make-list n "<ul>\n<li>\n")))
         (close (apply #'concat (make-list n "</li>\n</ul>\n"))))
    (dolist (sep '("\n" "\n\n"))
      (let ((doc (concat prefix "a" sep indent "b\n" indent "c"))
            (body (if (equal sep "\n") "a\nb\nc\n" "<p>a</p>\n<p>b\nc</p>\n")))
        (should (equal (djot-render-html doc) (concat open body close)))
        (should (equal (djot-render-html (djot-parse doc))
                       (concat open body close))))))
  ;; 2 spaces belong to the first item; 3 spaces reach the second item.
  (should (equal (djot-render-html "- - - a\n\n  b")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n<ul>\n<li>\na\n"
                         "</li>\n</ul>\n</li>\n</ul>\nb\n</li>\n"
                         "</ul>\n")))
  (should (equal (djot-render-html "- - - a\n\n   b")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n<ul>\n<li>\na\n"
                         "</li>\n</ul>\nb\n</li>\n</ul>\n</li>\n"
                         "</ul>\n"))))

(ert-deftest djot-test-deep-list-prefixes ()
  "Parse deep list prefixes with and without an ordinary lazy continuation."
  (let* ((n 1500)
         (prefix (apply #'concat (make-list n "- ")))
         (open (apply #'concat (make-list n "<ul>\n<li>\n")))
         (close (apply #'concat (make-list n "</li>\n</ul>\n"))))
    (dolist (body '("text" "text\ncontinued"))
      (should (equal (djot-render-html (concat prefix body))
                     (concat open body "\n" close))))))

(ert-deftest djot-test-quote-prefixes ()
  "Respect lazy continuations and consume the separator after a quote marker."
  (should (equal (djot-render-html ">     hi *there*  ")
                 (concat
                  "<blockquote>\n<p>hi <strong>there</strong></p>\n"
                  "</blockquote>\n")))
  (should (equal (djot-render-html ">     hi\\   ")
                 "<blockquote>\n<p>hi&nbsp;  </p>\n</blockquote>\n"))
  (should (equal (djot-render-html ">    >x")
                 "<blockquote>\n<p>&gt;x</p>\n</blockquote>\n"))
  (should (equal (djot-render-html "> > a\n> > b\n> c\n>\n> d\n")
                 (concat "<blockquote>\n<blockquote>\n<p>a\nb\nc</p>\n"
                         "</blockquote>\n<p>d</p>\n</blockquote>\n")))
  (should (equal (djot-render-html "{.outer}\n> > text\nlazy\n\nend")
                 (concat
                  "<blockquote class=\"outer\">\n<blockquote>\n"
                  "<p>text\nlazy</p>\n"
                  "</blockquote>\n</blockquote>\n<p>end</p>\n")))
  ;; Check cursor progress before asking for the rest of the document.
  (let* ((p (djot-parser-create ">\ttext\n>\tmore\n\nend"))
         (pstate (djot-parser--state p)))
    (should (equal (djot-parser-next p) '(start blockquote nil nil)))
    (should (= (djot--pstate-cursor pstate)
               (1- (length (djot--pstate-blocks pstate)))))
    (should (equal (djot-render-html p)
                   "<p>text\nmore</p>\n</blockquote>\n<p>end</p>\n"))))

(ert-deftest djot-test-deep-multiline-quotes ()
  "Share the quote depth across lines and preserve the body of nested code."
  (let* ((n 1500)
         (prefix (apply #'concat (make-list n "> ")))
         (doc (concat prefix "~~~\n" prefix " a\n" prefix "~~~")))
    (should (equal (djot-render-html doc)
                   (concat (apply #'concat (make-list n "<blockquote>\n"))
                           "<pre><code> a\n</code></pre>\n"
                           (apply #'concat (make-list n "</blockquote>\n")))))))

(ert-deftest djot-test-div-bounds ()
  "Keep child blocks inside their fences and preserve literal colons in code."
  (should (equal (djot-render-html
                  (concat ":::: outer\n::: inner\n~~~\n::::\n~~~\n"
                          ":::\n- item\n::::\nNext"))
                 (concat "<div class=\"outer\">\n<div class=\"inner\">\n"
                         "<pre><code>::::\n</code></pre>\n</div>\n"
                         "<ul>\n<li>\nitem\n</li>\n</ul>\n"
                         "</div>\n<p>Next</p>\n")))
  (should (equal (djot-render-html "::: box\n|a|b|\n\n^ Cap\n:::\nTail")
                 (concat
                  "<div class=\"box\">\n<table>\n<caption>Cap</caption>\n"
                  "<tr>\n<td>a</td>\n<td>b</td>\n</tr>\n"
                  "</table>\n</div>\n<p>Tail</p>\n")))
  (should (equal (djot-render-html "::: a\n::: b\ntext")
                 (concat
                  "<div class=\"a\">\n<div class=\"b\">\n"
                  "<p>text</p>\n</div>\n</div>\n")))
  (should (equal (djot-render-html
                  (concat
                   ":::: outer\n::: inner\n"
                   "{key=\"value\n  :::\n  more\"}\n::::\nend"))
                 (concat "<div class=\"outer\">\n<div class=\"inner\">\n"
                         "<p>{key=“value</p>\n</div>\n"
                         "<p>more”</p>\n</div>\n<p>end</p>\n"))))

(ert-deftest djot-test-deep-divs ()
  "Pull one deeply nested div without traversing the following block."
  (let* ((n 1500)
         (doc (concat (apply #'concat (make-list n "::: box\n"))
                      "text\n" (apply #'concat (make-list n ":::\n")) "next"))
         (parser (djot-parser-create doc)))
    (dotimes (_ n)
      (should (equal (djot-parser-next parser)
                     '(start div (("class" . "box")) nil))))
    (should (equal (djot-parser-next parser) '(start paragraph nil nil)))
    (should (equal (djot-parser-next parser) '(str "text")))
    (should (equal (djot-parser-next parser) '(end paragraph)))
    (dotimes (_ n)
      (should (equal (djot-parser-next parser) '(end div))))
    (let ((pstate (djot-parser--state parser)))
      (should (= (djot--pstate-cursor pstate)
                 (1- (length (djot--pstate-blocks pstate))))))
    (should (equal (djot-render-html parser) "<p>next</p>\n"))))

(ert-deftest djot-test-tables ()
  "Verify pipe tables with headers, alignment, and caption."
  (should (equal (djot-render-html
                  "| a | b |\n|:---|---:|\n| 1 | 2 |\n\n^ Cap\n")
                 (concat
                  "<table>\n<caption>Cap</caption>\n"
                  "<tr>\n<th style=\"text-align: left;\">a</th>\n"
                  "<th style=\"text-align: right;\">b</th>\n</tr>\n"
                  "<tr>\n<td style=\"text-align: left;\">1</td>\n"
                  "<td style=\"text-align: right;\">2</td>\n</tr>\n"
                  "</table>\n"))))

(ert-deftest djot-test-caption-ownership ()
  "Drop orphan captions without resolving their inlines or definitions."
  (dolist (text '("^ caption" "  ^ caption\nmore" "^\tcaption" "^ "
                  "^ ignored[^n]\n\n[^n]: unused"))
    (should-not (djot-parse text))
    (should (equal (djot-render-html text) "")))
  (dolist (text '("^" "^word" "a\n^ caption"))
    (should (equal (djot-render-html text) (concat "<p>" text "</p>\n"))))
  (should (equal (djot-render-html "^ cap\n[r]: /hidden\n\n[r][]")
                 "<p><a>r</a></p>\n"))
  (should (equal (djot-render-html "|x|\n^ one[^n]\n\n{.s}\n^ two\n  *more*")
                 (concat "<table>\n<caption class=\"s\">two\n"
                         "<strong>more</strong></caption>\n"
                         "<tr>\n<td>x</td>\n</tr>\n</table>\n")))
  (should (equal (djot-render-html "|x|\n^ \n\nend")
                 "<table>\n<tr>\n<td>x</td>\n</tr>\n</table>\n<p>end</p>\n")))

(ert-deftest djot-test-paragraph-definition-boundaries ()
  "Continuation lines cannot populate the forward reference namespace."
  (should (equal (djot-render-html "[r][]\n\ntext\n[r]: /hidden")
                 "<p><a>r</a></p>\n<p>text\n[r]: /hidden</p>\n"))
  (should (equal (djot-render-html "text\n\n[r]: /ok\n\n[r][]")
                 "<p>text</p>\n<p><a href=\"/ok\">r</a></p>\n"))
  (should (equal (djot-render-html "text\n# Heading\n\n[Heading][]")
                 "<p>text\n# Heading</p>\n<p><a>Heading</a></p>\n"))
  (should (equal (djot-render-html "text\n~~~\n\n[r]: /ok\n\n[r][]")
                 "<p>text\n~~~</p>\n<p><a href=\"/ok\">r</a></p>\n"))
  (let ((doc "text\n[^n]: inline\n\n[^n]"))
    (should (member '(str ": inline") (djot-parse doc)))
    (should (string-search "<li id=\"fn1\">\n<p><a" (djot-render-html doc)))))

(ert-deftest djot-test-container-lazy-boundaries ()
  "Only an open text block may take a line without a container prefix."
  (dolist (head '("> ---" "> |a|" "> ~~~\n> x\n> ~~~"
                  "- |a|" "- ~~~\n  x\n  ~~~" "-"))
    (should (string-suffix-p "<p>end</p>\n"
                             (djot-render-html (concat head "\nend")))))
  (should (equal (djot-render-html "- item\n|a|")
                 (concat "<ul>\n<li>\nitem\n</li>\n</ul>\n"
                         "<table>\n<tr>\n<td>a</td>\n</tr>\n</table>\n")))
  (should (equal (djot-render-html "- first\n  - second")
                 "<ul>\n<li>\nfirst\n- second\n</li>\n</ul>\n"))
  (should (equal (djot-render-html "::: x\nline\n~~~\n:::\nnext")
                 "<div class=\"x\">\n<p>line\n~~~</p>\n</div>\n<p>next</p>\n")))

(ert-deftest djot-test-container-definitions ()
  "Register actual definitions, including ones following container fences."
  (dolist (prefix '("- text\n  " "> text\n> " "::: box\ntext\n"))
    (let* ((close (if (string-prefix-p ":::" prefix) "\n:::" ""))
           (doc (concat prefix "[r]: /hidden" close "\n\n[r][]")))
      (should (string-suffix-p "<p><a>r</a></p>\n" (djot-render-html doc)))))
  (dolist (prefix '("> " "- " "- text\n\n  " "> text\n>\n> "
                    "- ~~~\n  [r]: /hidden\n  ~~~\n"))
    (let ((doc (concat "[r][]\n\n" prefix "[r]: /url")))
      (should (string-prefix-p "<p><a href=\"/url\">r</a></p>\n"
                               (djot-render-html doc)))))
  (should (member '(str "note")
                  (djot-parse "> [^a]: note\n> more\n\nref[^a]"))))

(ert-deftest djot-test-table-alignment-changes ()
  "A separator sets alignment for its header and following rows."
  (let* ((doc "|a|b|\n|:-|-:|\n|c|d|\n|-:|:-:|\n|e|f|")
         (events (djot-parse doc))
         cells)
    (dolist (ev events)
      (when (and (eq (car ev) 'start) (eq (cadr ev) 'table-cell))
        (push (nth 3 ev) cells)))
    (should (equal (nreverse cells)
                   '((:head t :align left) (:head t :align right)
                     (:head t :align right) (:head t :align center)
                     (:head nil :align right) (:head nil :align center))))
    (should (equal (djot-render-html doc) (djot-render-html events))))
  (should (equal (djot-render-html "| :-: |\n|a|")
                 (concat "<table>\n<tr>\n<td>:-:</td>\n</tr>\n"
                         "<tr>\n<td>a</td>\n</tr>\n</table>\n"))))

(ert-deftest djot-test-table-row-boundaries ()
  "Respect escaped pipes, code spans, trailing blanks and separator syntax."
  (should (equal (djot--table-row "  | a\\|b | `c|d` |  ")
                 '(row "a|b" "`c|d`")))
  (should (equal (djot--table-row "|||") '(row "" "")))
  (should (equal (djot--table-row "|:-|-:|:-:|-|")
                 '(sep left right center default)))
  (should (equal (djot--table-row "| :-: |") '(row ":-:")))
  (should (equal (djot--table-row "|x\\\\|") '(row "x\\\\")))
  (should (equal (djot--table-row "|a\\`|b|") '(row "a\\`" "b")))
  (should-not (djot--table-row "|x\\|"))
  (should-not (djot--table-row "|x\\\\\\|"))
  (should-not (djot--table-row "|`oops|"))
  (should-not (djot--table-row "|\\``|z|"))
  ;; Whole-document slices stop at the row's physical newline.
  (let ((doc "pre\n|a|b|\npost\\|`tail"))
    (should (djot--table-row-p doc 4 9))
    (should (equal (djot--table-row doc 4 9) '(row "a" "b")))
    (should (equal (djot--table-row doc 4 9 t 0)
                   '(row ("a" . 5) ("b" . 7)))))
  (should (djot--table-end-visible-p "|\n|" 1 2)))

(ert-deftest djot-test-code-block-bodies ()
  "Preserve code lines at closed, indented and implicit fence boundaries."
  (should (equal (djot-parse "~~~\n~~~")
                 '((start code-block nil (:lang ""))
                   (end code-block))))
  (should (member '(str "\n") (djot-parse "~~~\n\n~~~\n\ntail")))
  (should (member '(str "  a\n\nb\n")
                  (djot-parse "  ~~~ foo\n    a\n\n b\n  ~~~\nafter")))
  (should (equal (djot-parse "~~~ =html\n<p>a</p>")
                 '((raw-block "html" "<p>a</p>"))))
  (should (equal (djot-parse "~~~ =html\n<p>a</p>\n")
                 '((raw-block "html" "<p>a</p>\n"))))
  (dolist (prefix '("" "> " "- "))
    (let* ((indent (if (equal prefix "- ") "  " prefix))
           (text (concat prefix "~~~\n" indent "x")))
      (should (member '(str "x") (djot-parse text)))
      (should (member '(str "x\n") (djot-parse (concat text "\n"))))
      (should (member '(str "x\n")
                      (djot-parse (concat text "\n" indent "~~~"))))))
  (should (member '(str "x\n") (djot-parse "::: block\n~~~\nx\n~~~\n:::\n"))))

(ert-deftest djot-test-inlines-and-math ()
  "Verify braced delimiters, math, raw HTML, and smart punctuation."
  (should (equal (djot-render-html
                  "{*bold*} {_em_} {=mark=} {+ins+} {-del-} ^2^ ~i~\n")
                 (concat
                  "<p><strong>bold</strong> <em>em</em>"
                  " <mark>mark</mark> <ins>ins</ins> <del>del</del>"
                  " <sup>2</sup> <sub>i</sub></p>\n")))
  (should (equal (djot-render-html "$`x^2` and $$`y^2`\n")
                 (concat
                  "<p><span class=\"math inline\">\\(x^2\\)</span> and "
                  "<span class=\"math display\">\\[y^2\\]</span></p>\n")))
  (should (equal (djot-render-html "`<b>ok</b>`{=html} -- --- ...\n")
                 "<p><b>ok</b> \u2013 \u2014 \u2026</p>\n")))

(ert-deftest djot-test-math-backtick-boundaries ()
  "Match the opening backtick width before taking math attributes."
  (should (equal (djot-parse "$``a`b``{.m} and $$`x`")
                 '((start paragraph nil nil)
                   (start inline-math (("class" . "m")) nil) (str "a`b")
                   (end inline-math) (str " and ")
                   (start display-math nil nil) (str "x") (end display-math)
                   (end paragraph))))
  (should (equal (djot-parse "$3 $$x $`open")
                 '((start paragraph nil nil) (str "$3 $$x ")
                   (start inline-math nil nil) (str "open") (end inline-math)
                   (end paragraph)))))

(ert-deftest djot-test-braced-delimiter-attributes ()
  "Keep each delimiter pair's attributes local and allow attribute-only braces."
  (should (equal (djot-render-html
                  "{=one=}{.a} {=two=} {=three=}{% c %}{.b} {=four=}")
                 (concat "<p><mark class=\"a\">one</mark> <mark>two</mark> "
                         "<mark class=\"b\">three</mark>"
                         " <mark>four</mark></p>\n")))
  ;; A complete pair overrides an apparent attribute key.
  (should (equal (djot-render-html "a{_k=v}z_}") "<p>a<em>k=v}z</em></p>\n"))
  ;; Inline `{_' / `{-' always start braced delimiters, not attributes;
  ;; leading whitespace allows `_'-prefixed keys explicitly.
  (should (equal (djot-render-html "a{_k=v} b{-k=w}")
                 "<p>a{_k=v} b{-k=w}</p>\n"))
  (should (equal (djot-render-html "a{ _k=v} b{ -k=w}")
                 "<p><span _k=\"v\">a</span> <span -k=\"w\">b</span></p>\n")))

(ert-deftest djot-test-crossing-quote-boundaries ()
  "An outer quote wins over an unfinished pair, even across a literal ]."
  (dolist (pair '(("\"*]\"*" . "“*]”*") ("'*]'*" . "‘*]’*")
                  ("\"~x\"]~" . "“~x”]~") ("\"_]\"_" . "“_]”_")
                  ("\"a *b\" c*" . "“a *b” c*")
                  ("\"a *`\"` x*\""
                   . "“a <strong><code>\"</code> x</strong>”")
                  ("'a *b 'c' d* e'" . "‘a <strong>b ‘c’ d</strong> e’")
                  ("\"a *\"}x* b\"" . "“a <strong>”x</strong> b”")))
    (should (equal (djot-render-html (car pair))
                   (concat "<p>" (cdr pair) "</p>\n")))))

(ert-deftest djot-test-later-label-suffix ()
  "Select the bracket introducing a suffix without losing intervening text."
  (dolist (pair '(("[a]b](x)" . "<a href=\"x\">a]b</a>")
                  ("[a]b][x]" . "<a>a]b</a>")
                  ("[a]b]{.s}" . "<span class=\"s\">a]b</span>")
                  ("[]~]{a~" . "[]~]{a~") ("[]^][^" . "[]^][^")
                  ("[\\[^]](^" . "[[^]](^")))
    (should (equal (djot-render-html (car pair))
                   (concat "<p>" (cdr pair) "</p>\n")))))

(ert-deftest djot-test-crossing-explicit-markers ()
  "Preserve unmatched opener text and avoid reusing a consumed closer."
  (dolist (pair '(("_[]([{*)_*}" . "<em>[]([{*)</em>*}")
                  ("_a{*b_c*}" . "<em>a{*b</em>c*}")
                  ("{*a `x*}" . "{*a <code>x*}</code>")
                  ("{*~{*~{*a*}" . "{*<sub>{*</sub><strong>a</strong>")))
    (should (equal (djot-render-html (car pair))
                   (concat "<p>" (cdr pair) "</p>\n")))))

(ert-deftest djot-test-label-scope ()
  "Distinguish a literal bracket from a label with an unfinished suffix."
  (dolist (s '("[x_y](x_" "[x_y]{x_" "[x_y][x_" "*[a](x*"))
    (should (equal (djot-render-html s) (concat "<p>" s "</p>\n"))))
  (should (equal (djot-render-html "*[a](x\\[y*") "<p>*[a](x[y*</p>\n"))
  (should (equal (djot-render-html "[x_y]x_")
                 "<p>[x<em>y]x</em></p>\n"))
  (should (equal (djot-render-html "*[a](x[y*z")
                 "<p><strong>[a](x[y</strong>z</p>\n"))
  (should (equal (djot-render-html "p x*^{*")
                 "<p>p x*^{*</p>\n")))

(ert-deftest djot-test-plain-inline-boundaries ()
  "Use plain text only up to an eligible closing marker."
  (should (equal (djot-render-html "*汉字*{.b} _one two_ ^sup^ ~sub~")
                 (concat
                  "<p><strong class=\"b\">汉字</strong> <em>one two</em> "
                  "<sup>sup</sup> <sub>sub</sub></p>\n")))
  (should (equal (djot-render-html "*a]b* *c*} *d *")
                 "<p><strong>a]b</strong> *c*} *d *</p>\n"))
  (should (equal (djot-render-html "p *a\\*b* [a\\]b](u)")
                 "<p>p <strong>a*b</strong> <a href=\"u\">a]b</a></p>\n"))
  (should (equal (djot-render-html "*a -- b* [a -- b](a-b)")
                 (concat
                  "<p><strong>a \u2013 b</strong>"
                  " <a href=\"a-b\">a \u2013 b</a></p>\n")))
  (should (equal (djot-render-html "`a``b` and ``a`b``")
                 "<p><code>a``b</code> and <code>a`b</code></p>\n")))

(ert-deftest djot-test-inline-labels-and-destinations ()
  "Preserve empty labels, nested parentheses and escaped destinations."
  (should (equal (djot-render-html
                  "[]() ![](img) [t...]{.x} [中][r]\n\n[r]: /go")
                 (concat "<p><a href=\"\"></a> <img alt=\"\" src=\"img\"> "
                         "<span class=\"x\">t\u2026</span>"
                         " <a href=\"/go\">中</a></p>\n")))
  (should (equal (djot-render-html "[t](a\\)b) ![x](a\\)b)")
                 "<p><a href=\"a)b\">t</a> <img alt=\"x\" src=\"a)b\"></p>\n"))
  (should (equal (djot-render-html "[x](a(b)c) [y](a\nb)")
                 "<p><a href=\"a(b)c\">x</a> <a href=\"ab\">y</a></p>\n")))

(ert-deftest djot-test-destination-escapes ()
  "Links and images decode the same destination in events and HTML."
  (dolist (pair '(("a\\)b" . "a)b") ("a\\(b" . "a(b") ("a\\\\b" . "a\\b")
                  ("a\\qb" . "a\\qb") ("a\\1b" . "a\\1b") ("a\\中" . "a\\中")
                  ("a\\ b" . "a b") ("a\\\tb" . "a\\\tb")
                  ("a\\\n!b" . "a!b")
                  ("a\\\t \nb" . "a\t b") ("a\\\r!b" . "a\\!b")
                  ("a\\\\\\)b" . "a\\)b") ("p(a\\)b)c" . "p(a)b)c")
                  ("`a\\*b`" . "`a\\*b`") ("<x:a\\*b>" . "<x:a\\*b>")
                  ("{k=\"a\\*b\"}" . "{k=\"a\\*b\"}")
                  ("{% a\\*b %}" . "{% a\\*b %}")
                  ("{.x\\*}" . "{.x*}")))
    (let* ((s (concat "[x](" (car pair) ") ![x](" (car pair) ")"))
           (events (djot-parse s)) (url (cdr pair)))
      (should (member (list 'start 'link nil (list :href url)) events))
      (should (member (list 'start 'image nil (list :src url)) events))
      (should (equal (djot-render-html events) (djot-render-html s))))))

(ert-deftest djot-test-unresolved-reference-images ()
  "A complete reference keeps its element kind even when lookup fails."
  (dolist (case '(("[text][missing]" "<a>text</a>")
                  ("![alt][missing]" "<img>")
                  ("![alt][]" "<img>")
                  ("![alt][missing]{#photo .small}"
                   "<img id=\"photo\" class=\"small\">")
                  ("![alt][missing]{src=fallback alt=caption}"
                   "<img src=\"fallback\" alt=\"caption\">")
                  ("![alt]()" "<img alt=\"alt\" src=\"\">")
                  ("![][]" "<img alt=\"\">")
                  ("![alt][  ]" "<img alt=\"alt\">")
                  ("![alt][ ]\n\n[ ]: /unused" "<img alt=\"alt\">")
                  ("[text][ ]\n\n[ ]: /unused" "<a>text</a>")
                  ("![alt][unfinished" "![alt][unfinished")
                  ("![alt]{.pic}" "!<span class=\"pic\">alt</span>")
                  ("![*alt*][]\n\n[alt]: photo"
                   "<img alt=\"alt\" src=\"photo\">")
                  ("![*alt*][]\n\n[*alt*]: photo" "<img>")
                  ("![alt][r]\n\n[r]:" "<img alt=\"alt\" src=\"\">")))
    (let* ((source (car case)) (html (concat "<p>" (cadr case) "</p>\n"))
           (events (djot-parse source))
           (parser (djot-parser-create source))
           pulled ev)
      (should (equal (djot-render-html source) html))
      (should (equal (djot-render-html events) html))
      (while (setq ev (djot-parser-next parser)) (push ev pulled))
      (should (equal (nreverse pulled) events))))
  (should (equal (djot-parse "![alt][not\n found]")
                 '((start paragraph nil nil)
                   (start image nil (:src nil :reference "not found"))
                   (str "alt") (end image) (end paragraph))))
  (let ((doc "![foo[^x]][missing]\n\n[^x]: Hidden."))
    (should (equal (djot-render-html doc) "<p><img></p>\n"))
    (should (equal (djot-render-html (djot-parse doc)) "<p><img></p>\n")))
  (let* ((doc "![foo[^x]][missing] then[^x]\n\n[^x]: One.")
         (html (djot-render-html doc)))
    (should (string-prefix-p "<p><img> then<a id=\"fnref1\"" html))
    (should (equal (djot-render-html (djot-parse doc)) html)))
  (should (equal (djot-render-html "![outer ![inner][missing] text](u)")
                 "<p><img alt=\"outer inner text\" src=\"u\"></p>\n")))

(ert-deftest djot-test-incremental-image-reference-resolution ()
  "Adding or removing a forward definition refreshes an earlier image."
  (with-temp-buffer
    (insert "See ![alt][r].")
    (djot-incremental-mode 1)
    (let ((first (djot-buffer-events)) (end (point-max)))
      (should (equal (djot-render-html first) "<p>See <img>.</p>\n"))
      (insert "\n\n[r]: /photo")
      (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
      (should (equal (djot-render-html (djot-buffer-events))
                     "<p>See <img alt=\"alt\" src=\"/photo\">.</p>\n"))
      (delete-region end (point-max))
      (should (equal (djot-buffer-events) first)))))

(ert-deftest djot-test-delimiter-runs ()
  "Preserve literal prefixes and staggered or attributed closing delimiters."
  (dolist (pair '(("_____a__" . "___<em><em>a</em></em>")
                  ("____ a_" . "__<em>_ a</em>")
                  ("___}a_" . "_<em>_}a</em>")
                  ("___a__ b_" . "<em><em><em>a</em></em> b</em>")
                  ("___a_b_c_" . "<em><em><em>a</em>b</em>c</em>")
                  ("__a_{.x} b_{.y}"
                   . "<em class=\"y\"><em class=\"x\">a</em> b</em>")
                  ;; A dangling bracket cannot shelter a competing opener.
                  ;; As in djot.js, the entire sequence remains literal.
                  ("^^[ ^_ ^^^e" . "^^[ ^_ ^^^e")
                  ("*a ** b*" . "*a <strong>* b</strong>")
                  ("__a_{.x}_" . "<em><em class=\"x\">a</em></em>")
                  ("**a**{.x}"
                   . "<strong class=\"x\"><strong>a</strong></strong>")
                  ("^^a^^" . "<sup><sup>a</sup></sup>")
                  ("~~a~~" . "<sub><sub>a</sub></sub>")))
    (should (equal (djot-render-html (concat "p " (car pair)))
                   (concat "<p>p " (cdr pair) "</p>\n")))))

(ert-deftest djot-test-inline-pair-invalidation ()
  "A closer drops younger candidates, keeping completed inner pairs."
  (should (equal (djot-parse "'['](u)'")
                 '((start paragraph nil nil)
                   (left-single-quote) (str "[") (right-single-quote)
                   (str "](u)") (right-single-quote) (end paragraph))))
  (should (equal (djot-parse "'[a](u)'")
                 '((start paragraph nil nil) (left-single-quote)
                   (start link nil (:href "u")) (str "a") (end link)
                   (right-single-quote) (end paragraph))))
  (should (equal (djot-parse "*a *b**")
                 '((start paragraph nil nil) (start strong nil nil) (str "a ")
                   (start strong nil nil) (str "b") (end strong)
                   (end strong) (end paragraph))))
  (should (equal (djot-parse "![`][]")
                 '((start paragraph nil nil) (str "![") (start code nil nil)
                   (str "][]") (end code) (end paragraph)))))

(ert-deftest djot-test-inline-index-reuse ()
  "Index all children once, including deep nonconsecutive openers."
  (let* ((max-lisp-eval-depth 400) (n 2048) (calls 0)
         (count (lambda (&rest _) (setq calls (1+ calls))))
         (doc (concat (apply #'concat (make-list n "*a "))
                      "x" (make-string n ?*))))
    (unwind-protect
        (progn
          (advice-add 'djot--inline-pairs :before count)
          (should (equal (djot-render-html "*plain*")
                         "<p><strong>plain</strong></p>\n"))
          (should (zerop calls))
          (let ((events (djot-parse doc)))
            (should (= (length events) (+ 2 (* n 3))))
            (should (equal (nth (* 2 n) events) '(str "a x"))))
          (should (= calls 1)))
      (advice-remove 'djot--inline-pairs count))))

(ert-deftest djot-test-long-delimiter-runs ()
  "Parse long literal and paired runs without recursing once per marker."
  (let* ((n 2000)
         (run (make-string n ?_))
         (literal (concat "p " run " end")))
    (should (equal (djot-parse literal)
                   (list '(start paragraph nil nil)
                         (list 'str literal) '(end paragraph))))
    (should (equal (djot-render-html (concat run "x" run))
                   (concat "<p>" (apply #'concat (make-list n "<em>"))
                           "x"
                           (apply #'concat (make-list n "</em>")) "</p>\n")))
    (should (equal (djot-render-html
                    (concat run (apply #'concat (make-list n "x_"))))
                   (concat "<p>" (apply #'concat (make-list n "<em>"))
                           (apply #'concat (make-list n "x</em>")) "</p>\n")))))

(ert-deftest djot-test-balanced-inline-pairs ()
  "Keep inner pairs usable after failed outer brackets and destinations."
  (should (equal (djot-render-html "[outer [inner](dest)")
                 "<p>[outer <a href=\"dest\">inner</a></p>\n"))
  (should (equal (djot-render-html "[a](draft [b](x(y)z)")
                 "<p>[a](draft <a href=\"x(y)z\">b</a></p>\n"))
  (should (equal (djot-render-html "[a [b\\]c]{.inner}](go) ![a [b]](img)")
                 (concat
                  "<p><a href=\"go\">a <span class=\"inner\">b]c</span></a> "
                  "<img alt=\"a [b]\" src=\"img\"></p>\n")))
  (should (equal (djot-render-html
                  "[see [a `]` b]{.note}][ref]\n\n[ref]: /doc")
                 (concat "<p><a href=\"/doc\">see <span class=\"note\">"
                         "a <code>]</code> b</span></a></p>\n"))))

(ert-deftest djot-test-destination-slice-bounds ()
  "A shorter slice cannot consume a later parenthesis or backtick."
  (dolist (url '("a(b)c" "a`b)c`d" "[^n]" "[a][]" "[a]{k=\"b)\"}"))
    (let* ((doc (concat "p [x](" url ")"))
           (end (length doc))
           (short (djot--inline-pairs doc 2 (1- end)))
           (full (djot--inline-pairs doc 2 end)))
      (should-not (gethash 2 short))
      (should (= (gethash 2 full) 4))
      (should (equal (gethash 5 full) (cons url end)))
      (should-not (gethash 2 short))))
  (let* ((doc "[x](a`b)c`d)")
         (short (djot--inline-pairs doc 0 8))
         (full (djot--inline-pairs doc 0 (length doc))))
    (should-not (gethash 0 short))
    (should (equal (gethash 3 full) (cons "a`b)c`d" (length doc)))))
  (let* ((n 2000)
         (doc (concat (make-string n ?\[) "math" (make-string n ?\]))))
    (should (equal (djot-parse doc)
                   (list '(start paragraph nil nil)
                         (list 'str doc) '(end paragraph))))))

(ert-deftest djot-test-braced-search-context ()
  "Preserve escapes, opaque attributes and crossings in explicit pairs."
  ;; Backticks in an attribute or comment are literal.  In the second
  ;; case the underscore pair consumes the nested insertion opener.
  (should (equal (djot-render-html "{*{t=\"`\"}\\\\{**}`")
                 "<p><span t=\"`\">{*</span>\\{**}<code></code></p>\n"))
  (should (equal (djot-render-html "{+{%`%}_{+_+}`")
                 "<p><ins><em>{+</em></ins><code></code></p>\n"))
  (should (equal (djot-render-html "[{*foo](x) {*bar*}")
                 "<p><a href=\"x\">{*foo</a> <strong>bar</strong></p>\n"))
  (should (equal (djot-render-html "a {+x `+}` y+} z")
                 "<p>a <ins>x <code>+}</code> y</ins> z</p>\n"))
  (should (equal (djot-render-html "{*a \\*} b*}")
                 "<p><strong>a *} b</strong></p>\n")))

(ert-deftest djot-test-local-autolinks ()
  "Distinguish literal angle brackets from autolinks inside the current slice."
  (should (equal (djot-render-html
                  "<span>i<n</span> <https://example.net> <bad> <a@b.co>")
                 (concat
                  "<p>&lt;span&gt;i&lt;n&lt;/span&gt; "
                  "<a href=\"https://example.net\">https://example.net</a> "
                  "&lt;bad&gt; <a href=\"mailto:a@b.co\">a@b.co</a></p>\n")))
  (should (equal (djot-render-html
                  "*see <em>i<n</em> <https://example.net/a*b> end*")
                 (concat
                  "<p><strong>see &lt;em&gt;i&lt;n&lt;/em&gt; "
                  "<a href=\"https://example.net/a*b\">"
                  "https://example.net/a*b</a> end</strong></p>\n")))
  ;; An autolink is an atomic literal token; inner brackets do not close `[`.
  (should (equal (djot-render-html "[<https://example.net](u)>")
                 (concat "<p>[<a href=\"https://example.net](u)\">"
                         "https://example.net](u)</a></p>\n")))
  (should (equal (djot-render-html "[<https://example.net](u)")
                 "<p><a href=\"u\">&lt;https://example.net</a></p>\n")))

(ert-deftest djot-test-plain-paragraph-prefix ()
  "Keep line boundaries and whitespace when reusing plain paragraph lines."
  (should (equal (djot-parse "  中文\r\nsecond  \n  third  \n")
                 '((start paragraph nil nil) (str "中文") (softbreak)
                   (str "second  ") (softbreak) (str "third") (end paragraph))))
  (should (equal (djot-render-html "one\ntwo\n*open\nclose*")
                 "<p>one\ntwo\n<strong>open\nclose</strong></p>\n"))
  (should (equal (djot-parse "one  \n   *last*")
                 '((start paragraph nil nil) (str "one  ") (softbreak)
                   (start strong nil nil) (str "last") (end strong)
                   (end paragraph))))
  (should (equal (djot-render-html "one\ntwo\n'last' and [链接](url)")
                 "<p>one\ntwo\n‘last’ and <a href=\"url\">链接</a></p>\n"))
  (should (equal (djot-render-html "one\n{% note %}") "<p>one\n</p>\n"))
  (should (equal (djot-render-html "plain\n[next\nline](url)")
                 "<p>plain\n<a href=\"url\">next\nline</a></p>\n"))
  (should (equal (djot-render-html "line\n  next\\\nlast")
                 "<p>line\nnext<br>\nlast</p>\n"))
  (should (equal (djot-render-html "one\ntwo\n{% note\nmore %}")
                 "<p>one\ntwo\n</p>\n")))

(ert-deftest djot-test-smart-quote-pairs ()
  "Match nested quotes across inlines and leave unmatched quotes alone."
  (should (equal (djot-render-html
                  "\"a 'b' c\" \"*inner*\" can't \"unclosed 'x")
                 (concat
                  "<p>“a ‘b’ c” “<strong>inner</strong>”"
                  " can’t “unclosed ’x</p>\n"))))

(ert-deftest djot-test-quote-stack-restoration ()
  "Closing an outer quote discards inner openers.  Never skip an adjacent one."
  (should (equal (djot-render-html "'a \"b' c\"")
                 "<p>‘a “b’ c“</p>\n"))
  (should (equal (djot-render-html "\"a 'b\" c'")
                 "<p>“a ’b” c’</p>\n"))
  (should (equal (djot-render-html "\"a \"\" b\"")
                 "<p>“a ““ b”</p>\n"))
  (should (equal (djot-render-html "''a'' and \"\"b\"\"")
                 "<p>‘‘a’’ and ““b””</p>\n")))

(ert-deftest djot-test-many-unmatched-double-quotes ()
  "Apostrophes must remain literal closers even with many open double quotes."
  (let* ((n 4000)
         (doc (mapconcat #'identity (make-list n "\"a b's") " "))
         (text (mapconcat #'identity (make-list n "“a b’s") " ")))
    (should (equal (djot-render-html doc) (concat "<p>" text "</p>\n")))))

(ert-deftest djot-test-footnotes ()
  "Verify footnote numbering, backlinks, and nested footnotes."
  (should (equal (djot-render-html "a[^1] b[^1]\n\n[^1]: note\n")
                 (concat
                  "<p>a<a id=\"fnref1\" href=\"#fn1\""
                  " role=\"doc-noteref\"><sup>1</sup></a>"
                  " b<a href=\"#fn1\" role=\"doc-noteref\">"
                  "<sup>1</sup></a></p>\n"
                  "<section role=\"doc-endnotes\">\n<hr>\n<ol>\n"
                  "<li id=\"fn1\">\n<p>note<a href=\"#fnref1\""
                  " role=\"doc-backlink\">\u21a9\ufe0e</a></p>\n"
                  "</li>\n</ol>\n</section>\n"))))

(ert-deftest djot-test-footnote-lazy-continuations ()
  "Only the first line of a later paragraph needs explicit indentation."
  (dolist (indent '(" " "  " "\t"))
    (let* ((doc (concat "t[^a]\n\n[^a]: *first*\nmore\n\n"
                        indent "second\n[link](u)\n\noutside"))
           (events (djot-parse doc)))
      (should (equal (nthcdr 5 events)
                     '((str "outside") (end paragraph)
                       (start footnote-section nil nil)
                       (start footnote-item nil (:label "a" :num 1))
                       (start paragraph nil nil)
                       (start strong nil nil) (str "first") (end strong)
                       (softbreak) (str "more") (end paragraph)
                       (start paragraph nil nil) (str "second") (softbreak)
                       (start link nil (:href "u")) (str "link")
                       (end link) (end paragraph) (end footnote-item)
                       (end footnote-section))))))
  (let ((html (djot-render-html
               "t[^a]\n\n  [^a]: first\n\n   second\nmore\n\n  outside")))
    (should (string-search "<p>outside</p>\n<section" html))
    (should (string-search "<p>second\nmore<a" html))))

(ert-deftest djot-test-footnote-block-boundaries ()
  "New blocks, blank lines and closed fences end lazy continuation."
  (dolist (next '("# head" "- item" "1. item" "> quote" "---" "|a|"
                  "~~~\ncode\n~~~" "::: box\ninside\n:::" "{.x}\ntext"
                  "[^b]: sibling" "[r]: /url"))
    (let* ((doc (concat "t[^a]\n\n[^a]: text\n" next))
           (html (djot-render-html doc)))
      (ert-info ((format "Next block: %S" next))
        (should (string-search "<li id=\"fn1\">\n<p>text<a" html)))))
  (dolist (body '("" "first\n" "---" "|a|" "~~~\n  a\n  ~~~"
                  "first\n\n  ~~~\n  a\n\n  b\n  ~~~"))
    (let ((html (djot-render-html (concat "t[^a]\n\n[^a]: " body "\nbody"))))
      (should (string-search "<p>body</p>\n<section" html))))
  (should (string-search
           "<blockquote>\n<p>a\ncontinued</p>\n</blockquote>\n<p><a"
           (djot-render-html "t[^a]\n\n[^a]: text\n\n  > a\ncontinued"))))

(ert-deftest djot-test-footnote-queue-and-backlinks ()
  "Skip image notes, number missing notes and stop cycles in all readers."
  (let* ((doc (concat "![x[^b]](u) [^a] [^a] [^m]\n\n"
                      "[^a]: A[^b]\nmore\n\n[^b]: B[^a]"))
         (events (djot-parse doc))
         (parser (djot-parser-create doc))
         (html (djot-render-html doc))
         pulled ev refs items)
    (while (setq ev (djot-parser-next parser))
      (push ev pulled)
      (when (eq (car ev) 'footnote-ref) (push (cadr ev) refs))
      (when (and (eq (car ev) 'start) (eq (cadr ev) 'footnote-item))
        (push (nth 3 ev) items)))
    (should (equal (nreverse refs) '("a" "a" "m" "b" "a")))
    (should (equal (nreverse items)
                   '((:label "a" :num 1) (:label "m" :num 2)
                     (:label "b" :num 3))))
    (should (equal (nreverse pulled) events))
    (should (equal (djot-render-html events) html))
    (should (equal (djot-render-html (djot-parser-create doc)) html))
    (dolist (n '(1 2 3))
      (dolist (key '("id=\"fnref%d\"" "id=\"fn%d\"" "href=\"#fnref%d\""))
        (let* ((part (format key n)) (pos (string-search part html)))
          (should pos)
          (should-not (string-search part html (1+ pos))))))
    (should (string-search "<li id=\"fn2\">\n<p><a href=\"#fnref2\"" html))
    (should (string-search "\nmore<a href=\"#fnref1\"" html))))

(ert-deftest djot-test-image-note-numbering ()
  "Only visible footnote references start or advance numbering."
  (let* ((doc "![alt[^b]](x) then [^a] and [^b].\n\n[^a]: One\n[^b]: Two")
         (html (djot-render-html doc)))
    (should (equal html (djot-render-html (djot-parse doc))))
    (should (string-prefix-p
             "<p><img alt=\"alt\" src=\"x\"> then <a id=\"fnref1\"" html))
    (should (string-match-p (regexp-quote "and <a id=\"fnref2\"") html))
    (should (string-match-p (regexp-quote "<li id=\"fn2\">\n<p>Two") html))))

(ert-deftest djot-test-label-quote-events ()
  "Mark paired delimiters only in labels that need their plain text."
  (should
   (equal (djot-parse "\"hi\" ![\"hi\"](u) [\"hi\"][] \"hi\"\n\n[hi]: /ref")
          '((start paragraph nil nil)
            (left-double-quote) (str "hi") (right-double-quote) (str " ")
            (start image nil (:src "u"))
            (left-double-quote paired) (str "hi") (right-double-quote paired)
            (end image) (str " ")
            (start link nil (:href "/ref"))
            (left-double-quote paired) (str "hi") (right-double-quote paired)
            (end link) (str " ")
            (left-double-quote) (str "hi") (right-double-quote)
            (end paragraph)))))

(ert-deftest djot-test-image-string-content ()
  "Extract the same label content for image alt text and implicit references."
  (dolist (pair '(("a -- b... ---" . "a -- b... ---") ("don't" . "don't")
                  ("a \"quoted\" word" . "a quoted word")
                  ("a {\"quoted\"} word" . "a quoted word")
                  ("\"open" . "&quot;open") ("{“hi”}" . "{“hi”}")
                  ("{\"one 'two\"} three'" . "one 'two three'")
                  ("*bold* [label](x)" . "bold label")
                  ("a:smile:b\\ c" . "a:smile:b\u00a0c")
                  ("``a`b``" . "a`b") ("a`raw`{=latex}b" . "arawb")
                  ("first\\\nsecond" . "first\nsecond")
                  ("first\nsecond" . "first\nsecond")
                  ("a ![\"inner\"](inside) b" . "a inner b")))
    (let* ((doc (concat "![" (car pair) "](u)"))
           (expected
            (concat "<p><img alt=\"" (cdr pair) "\" src=\"u\"></p>\n")))
      (should (equal (djot-render-html doc) expected))
      (should (equal (djot-render-html (djot-parse doc)) expected))))
  (dolist (source '("![\"hi\"][]\n\n[hi]: /ok" "![{\"hi\"}][]\n\n[hi]: /ok"))
    (should (equal (djot-render-html source)
                   "<p><img alt=\"hi\" src=\"/ok\"></p>\n")))
  (should (equal (djot-render-html "[\"hi\"][]\n\n[hi]: /ok")
                 "<p><a href=\"/ok\">“hi”</a></p>\n"))
  (should (equal (djot-render-html "[a -- b][]\n\n[a -- b]: /ok")
                 "<p><a href=\"/ok\">a – b</a></p>\n")))

(ert-deftest djot-test-note-definition-chains ()
  "Register all children but never render their definitions in the parent."
  (let ((events (djot-parse (concat "See[^a][^b][^c]\n\n[^b]: first\n\n"
                                    "[^a]: [^b]: [^c]: last\n"))))
    (should (equal (nthcdr 6 events)
                   '((start footnote-section nil nil)
                     (start footnote-item nil (:label "a" :num 1))
                     (start paragraph nil nil) (end paragraph)
                     (end footnote-item)
                     (start footnote-item nil (:label "b" :num 2))
                     (start paragraph nil nil) (str "first")
                     (end paragraph) (end footnote-item)
                     (start footnote-item nil (:label "c" :num 3))
                     (start paragraph nil nil) (str "last")
                     (end paragraph) (end footnote-item)
                     (end footnote-section)))))
  (let ((events (djot-parse "See[^a][^b]\n\n[^a]: [^b]: child\n  parent")))
    (should (member '(str "parent") events))
    (should (member '(str "child") events)))
  (should-not (member '(str "hidden")
                      (djot-parse "See[^a]\n\n[^a]: [^a]: hidden"))))

(ert-deftest djot-test-indented-note-definitions ()
  "Distinguish a child owning the remaining lines from siblings and dedents."
  (dolist (case '(("outer\n\n  [^b]: middle\n\n    [^c]: inner\n      more"
                   "outer" "middle" "inner" "more")
                  ("outer\n\n  [^b]: middle\n  [^c]: inner\n\n  final"
                   "outer" "final" "middle" "inner")
                  ("outer\n\n  [^b]: middle\n  [^c]: inner\n  final"
                   "outer" "middle" "inner" "final")
                  ;; Without the blank, the first paragraph is still open.
                  ("outer\n  [^b]: middle\n  [^c]: inner\n  final"
                   "outer" ": middle" ": inner" "final")
                  ("outer\n\n  [^b]: middle\n    [^c]: inner\n      more"
                   "outer" "middle" ": inner" "more")
                  ("~~~\n  [^b]: code\n  ~~~" "[^b]: code\n")))
    (let ((doc (concat "[^a][^b][^c]\n\n[^a]: " (car case))) text)
      (dolist (ev (djot-parse doc))
        (when (eq (car ev) 'str) (push (cadr ev) text)))
      (should (equal (nreverse text) (cdr case))))))

(ert-deftest djot-test-deep-note-definitions ()
  "Find the innermost definition without copying every intermediate body."
  (let ((doc (concat "See[^last]\n\n"
                     (apply #'concat (make-list 2000 "[^a]: "))
                     "[^last]: final")))
    (should (member '(str "final") (djot-parse doc)))))

(ert-deftest djot-test-deep-lazy-notes ()
  "Deep definitions with lazy final text must not recurse per level."
  (let* ((max-lisp-eval-depth 400)
         (prefix "t[^last]\n\n")
         (chain (mapconcat (lambda (i)
                             (concat (make-string i ?\s) "[^a]: text"))
                           (number-sequence 0 99) "\n\n")))
    (dolist (head (list (apply #'concat (make-list 100 "[^a]: "))
                        (concat chain "\n\n" (make-string 100 ?\s))))
      (let ((events (djot-parse (concat prefix head "[^last]: last\nlazy"))))
        (should (member '(str "last") events))
        (should (member '(str "lazy") events))))
    ;; Indented text exercises the worklist instead of the lazy shortcut.
    (let* ((head (apply #'concat (make-list 100 "[^a]: ")))
           (events (djot-parse (concat prefix head "[^last]: last\n other"))))
      (should (member '(str "other") events)))))

(ert-deftest djot-test-note-label-brackets ()
  "A bare inner bracket is not part of the footnote key."
  (dolist (text '("x[^a[b]c]" "x[^a[b"))
    (should (equal (djot-parse text)
                   (list '(start paragraph nil nil) (list 'str text)
                         '(end paragraph)))))
  (let ((events (djot-parse "x[^a\\[b]\n\n[^a\\[b]: note")))
    (should (member '(footnote-ref "a\\[b" nil) events))
    (should (member '(str "note") events))))

(ert-deftest djot-test-nested-footnote-order ()
  "Keep first-reference order when draining notes enqueues more notes."
  (let* ((doc (concat "# Notes\n\nN[^a] [^b] [^a]\n\n"
                      "[^a]: x[^c]\n\n[^b]: y[^a]\n\n[^c]: z[^d]\n"))
         (parser (djot-parser-create doc))
         (events (djot-parse doc))
         ev pulled labels)
    (while (setq ev (djot-parser-next parser))
      (push ev pulled)
      (when (and (eq (car ev) 'start) (eq (cadr ev) 'footnote-item))
        (push (plist-get (nth 3 ev) :label) labels)))
    (should (equal (nreverse labels) '("a" "b" "c" "d")))
    (should (equal (nreverse pulled) events))
    (should (equal (djot-render-html events) (djot-render-html doc)))))

(ert-deftest djot-test-blank-lines-in-containers ()
  "Retain consecutive blank lines within code in a list and a footnote."
  (should (member '(str "a\n\n\nb\n")
                  (djot-parse "- ~~~\n a\n\n\n b\n ~~~\n")))
  (should (member '(str "a\n\n\nb\n")
                  (djot-parse "N[^n]\n\n[^n]: ~~~\n  a\n\n\n  b\n  ~~~\n"))))

(ert-deftest djot-test-lazy-pull ()
  "Verify `djot-parser-next' and `funcall' expand blocks lazily on demand."
  (let* ((doc "First para.\n\nSecond para.\n\nThird para.\n")
         (p (djot-parser-create doc))
         (pstate (djot-parser--state p)))
    (should (djot-parser-p p))
    (should (eq (oclosure-type p) 'djot-parser))
    ;; Before pulling anything, IR cursor is still at block 0.
    (should (= (djot--pstate-cursor pstate) 0))
    ;; Pull first block via both `djot-parser-next' and direct `funcall'.
    (should (equal (djot-parser-next p) '(start paragraph nil nil)))
    (should (equal (funcall p) '(str "First para.")))
    (should (equal (djot-parser-next p) '(end paragraph)))
    ;; Cursor has only advanced past block 1, not to end of IR stream.
    (should (= (djot--pstate-cursor pstate) 1))
    (should (< (djot--pstate-cursor pstate)
               (length (djot--pstate-blocks pstate))))
    ;; Pull remaining blocks to EOF.
    (let ((rest nil) ev)
      (while (setq ev (funcall p))
        (push ev rest))
      (should (= (length rest) 6))
      (should (null (djot-parser-next p)))
      (should (null (funcall p))))))

(ert-deftest djot-test-escaped-final-space ()
  "Distinguish a final escaped space from a physical line ending."
  (dolist (end '("\n" "\r\n" "\n\n" "\n \t"))
    (dolist (space '(" " "   " "\t" " \t" "\t "))
      (should (equal (djot-parse (concat "x \t\\" space end))
                     '((start paragraph nil nil) (str "x") (hardbreak)
                       (end paragraph))))))
  (dolist (end '("" "\n" "\r\n"))
    (should (equal (djot-render-html (concat "x\\" end))
                   "<p>x<br>\n</p>\n"))
    (should (equal (djot-render-html (concat "x\\\\ " end))
                   "<p>x\\</p>\n")))
  (should (equal (djot-parse "x\\ ")
                 '((start paragraph nil nil) (str "x") (non-breaking-space)
                   (end paragraph))))
  (should (equal (djot-render-html "x\\\\\\ ") "<p>x\\&nbsp;</p>\n"))
  (should (equal (djot-render-html "x\\\\\\ \n") "<p>x\\<br>\n</p>\n"))
  (should (equal (djot-render-html "x\\\\ \ny") "<p>x\\ \ny</p>\n"))
  (should (equal (djot-render-html "x\\ \ny") "<p>x<br>\ny</p>\n"))
  (should (equal (djot-render-html "x\\ \r") "<p>x&nbsp;\r</p>\n"))
  (should (equal (djot-render-html "x\\\\ \t\n") "<p>x\\ \t</p>\n"))
  (should (equal (djot-render-html "x\\ \t") "<p>x&nbsp;\t</p>\n"))
  (should (equal (djot-render-html "x`a\\ \t\n")
                 "<p>x<code>a\\ \t</code></p>\n")))

(ert-deftest djot-test-incomplete-inline-endings ()
  "Apply final-line rules to drafts and containers without leaking markup."
  (dolist (start '("x" "a\nb" "x *a" "x [a](b" "x [a][b" "x {+draft"
                   "x [a]{.open" "x [^n" "x <https://example"))
    (should (string-suffix-p "&nbsp;</p>\n"
                             (djot-render-html (concat start "\\ "))))
    (should (string-suffix-p "<br>\n</p>\n"
                             (djot-render-html (concat start "\\ \n")))))
  (dolist (prefix '("> x" "- x" "- - x" "> - x" "::: box\nx" "|t|\n^ x"
                    "x[^n]\n\n[^n]: x" "{.red}\nx"
                    "t[^b]\n\n[^a]: [^b]: x" "t[^b]\n\n[^a]: a\n\n  [^b]: x"
                    "t[^b]\n\n> [^b]: x" "t[^b]\n\n- [^b]: x"
                    "t[^b]\n\n[^a]: a\n\n  [^b]: b\n  more\n  x"))
    (ert-info ((format "Prefix %S" prefix))
      (should (string-search "x&nbsp;"
                             (djot-render-html (concat prefix "\\ "))))
      (should (string-search "x<br>"
                             (djot-render-html (concat prefix "\\ \n"))))))
  (should (equal (djot-render-html "x `a\\ \n") "<p>x <code>a\\</code></p>\n"))
  (should (equal (djot-render-html "x [a](u\\") "<p>x [a](u<br>\n</p>\n")))

(ert-deftest djot-test-incomplete-label-ownership ()
  "Balanced inner brackets survive a later suffix, even if it fails."
  (dolist (pair '(("[[x]][r]" . "<a>[x]</a>")
                  ("[[x]][r" . "[[x]][r")
                  ("[*[a]]{x*" . "[*[a]]{x*")
                  ("[*[a]]{.x}*" . "<span class=\"x\">*[a]</span>*")
                  ("[*^[]]{]^" . "[*^[]]{]^")
                  ("[x_y](x_" . "[x_y](x_")
                  ("[x_y]x_" . "[x<em>y]x</em>")))
    (should (equal (djot-render-html (car pair))
                   (concat "<p>" (cdr pair) "</p>\n")))))

(ert-deftest djot-test-paragraph-separators ()
  "Preserve the pull cursor and keep following block attributes separate."
  (let* ((doc "   text\\ \n\n{.x}\n next\nline two\n\nlast")
         (parser (djot-parser-create doc))
         (pstate (djot-parser--state parser)))
    (should (equal (djot-parser-next parser) '(start paragraph nil nil)))
    (should (= (djot--pstate-cursor pstate) 1))
    (should (equal (djot-render-html parser)
                   (concat "text<br>\n</p>\n"
                           "<p class=\"x\">next\nline two</p>\n"
                           "<p>last</p>\n")))
    (should (equal (djot-render-html (djot-parse doc))
                   (djot-render-html doc)))))

(ert-deftest djot-test-block-batches ()
  "Keep attributes and divs intact and restore the outer heading context."
  (let* ((doc (concat "first\n\n{.a}\n~~~\nx\n~~~\nafter\n\n"
                      "::: box\n# In\n:::\n# Out\n\nx[^n]\n\n[^n]: end"))
         (expected (djot-parse doc)))
    (should (member '(start section (("id" . "Out")) nil) expected))
    (should (string-match-p "</code></pre>\n<p>after</p>"
                            (djot-render-html doc)))
    (should (equal (djot-render-html doc) (djot-render-html expected)))
    ;; Move the first refill batch budget across the document.
    (dotimes (i 12)
      (let ((parser (djot-parser-create doc)) events ev)
        (djot--parser-refill (djot-parser--state parser) (1+ i))
        (while (setq ev (djot-parser-next parser)) (push ev events))
        (should (equal (nreverse events) expected))))))

(ert-deftest djot-test-render-buffer-and-region ()
  "Verify `djot-render-buffer' and `djot-render-region' commands."
  (skip-unless (not (get-buffer "*djot-html*")))
  (with-temp-buffer
    (insert "Before\n\nHello *world* & 世界!\n\nAfter")
    (let* ((source (buffer-string))
           (expected (djot-render-html source))
           (out-buf (djot-render-buffer)))
      (unwind-protect
          (progn
            (should (equal (with-current-buffer out-buf (buffer-string))
                           expected))
            (goto-char (point-min))
            (search-forward "Hello")
            (let ((beg (match-beginning 0)) (end (line-end-position)))
              (should (eq (djot-render-region beg end) out-buf)))
            (should (equal source (buffer-string)))
            (with-current-buffer out-buf
              (should (= (point) (point-min)))
              (should (equal (buffer-string)
                             (concat
                              "<p>Hello <strong>world</strong>"
                              " &amp; 世界!</p>\n")))))
        (kill-buffer out-buf)))))

(ert-deftest djot-test-insert-html-boundaries ()
  "Render partial event lists and Pull parsers accurately."
  (let* ((doc "a & b [link](x&y)[^a]\n\n[^a]: <tag>")
         (events (djot-parse doc))
         (parser (djot-parser-create doc)))
    (djot-parser-next parser)
    (let ((expected (djot-render-html (cdr events))))
      (should (equal (djot-render-html parser) expected)))
    (should-not (djot-parser-next parser))))

(ert-deftest djot-test-dense-html-escapes ()
  "Expand adjacent escapes once, including at the edges of translation runs."
  (dolist (n '(0 1 63 64 511 512 513 1025))
    (let* ((src (concat (make-string n ?&) "<中>\"&amp;"))
           (out (concat (apply #'concat (make-list n "&amp;"))
                        "&lt;中&gt;\"&amp;amp;")))
      (should (equal (djot-render-html (concat "~~~\n" src "\n~~~"))
                     (concat "<pre><code>" out "\n</code></pre>\n")))
      (should (equal (djot-render-html
                      (list (list 'str src) '(raw-inline "html" "<br>")))
                     (concat out "<br>"))))))

(ert-deftest djot-test-escape-around-read-only-text ()
  "Escape propertized text and return a plain HTML string without mutating it."
  (let* ((text (concat "&&before "
                       (propertize "fixed" 'read-only t) " after"))
         (html (djot-render-html (list (list 'str text)))))
    (should (equal html "&amp;&amp;before fixed after"))
    (should-not (text-property-any 0 (length html) 'read-only t html))
    (should (get-text-property 9 'read-only text))))

(ert-deftest djot-test-preview-undo ()
  "Keep undo compact even when rendered HTML needs many escapes."
  (with-temp-buffer
    (buffer-enable-undo)
    (djot--replace-preview (djot-render-html "first"))
    (undo-boundary)
    (undo 1)
    (should (zerop (buffer-size)))
    (should-not (buffer-modified-p)))
  (with-temp-buffer
    (insert "old preview")
    (set-buffer-modified-p nil)
    (buffer-enable-undo)
    (let* ((text (make-string 200 ?&))
           (html (djot-render-html text)))
      (djot--replace-preview html)
      (should (equal (buffer-string) html))
      (should (< (length buffer-undo-list) 10))
      (undo-boundary)
      (undo 1)
      (should (equal (buffer-string) "old preview"))
      (should-not (buffer-modified-p)))))

(ert-deftest djot-test-preview-rollback ()
  "Restore the previous preview on a nonlocal exit during a later block."
  (skip-unless (not (get-buffer "*djot-html*")))
  (let* ((buf (get-buffer-create "*djot-html*"))
         (calls 0)
         (abort (lambda (&rest _)
                  (when (= (setq calls (1+ calls)) 2) (throw 'aborted t)))))
    (unwind-protect
        (progn
          (advice-add 'djot--parser-refill :before abort)
          (dolist (undo '(nil t))
            (setq calls 0)
            (with-current-buffer buf
              (erase-buffer)
              (insert "old preview!")
              (narrow-to-region 3 9)
              (goto-char 5)
              (set-buffer-modified-p nil)
              (setq buffer-undo-list undo))
            (with-temp-buffer
              (insert "First & second."
                      (make-string djot--html-batch-lines ?\n) "Last.")
              (should (eq t (catch 'aborted (djot-render-buffer)))))
            (with-current-buffer buf
              (should (eq undo buffer-undo-list))
              (should-not (buffer-modified-p))
              (should (equal (list (point-min) (point-max) (point)) '(3 9 5)))
              (widen)
              (should (equal (buffer-string) "old preview!")))))
      (advice-remove 'djot--parser-refill abort)
      (kill-buffer buf))))

(ert-deftest djot-test-render-file ()
  "Write UTF-8 HTML only after a complete render, without a scratch buffer."
  (let* ((dir (make-temp-file "djot-test-" t))
         (src (expand-file-name "in.dj" dir))
         (dst (expand-file-name "in.html" dir))
         (text "中文 & *text*[^x]\n\n[^x]: <tag>\n")
         (expected (encode-coding-string (djot-render-html text) 'utf-8-unix))
         (fail (lambda (&rest _) (error "Test rendering failure"))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-dos))
            (with-temp-file src (insert text)))
          (should (equal (djot-render-file src) dst))
          ;; If a failed render writes anything, it will differ from the
          ;; HTML already on disk.
          (with-temp-file src (insert "different content"))
          (advice-add 'djot--render-html-string :after fail)
          (should-error (djot-render-file src dst))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally dst)
            (should (equal (buffer-string) expected))))
      (advice-remove 'djot--render-html-string fail)
      (dolist (file (list src dst))
        (when (file-exists-p file) (delete-file file)))
      (delete-directory dir))))

(ert-deftest djot-test-adversarial-unclosed ()
  "Verify unclosed delimiters scale linearly without stack overflow."
  (dolist (pat '("*a " "**a " "[ " "{* " "{% "))
    (let* ((doc (apply #'concat (make-list 2000 pat)))
           (t0 (float-time))
           (html (djot-render-html doc))
           (dt (- (float-time) t0)))
      (should (string-prefix-p "<p>" html))
      (should (< dt 1.0)))))

;;;; Incremental buffer parsing

(defun djot-test--check-buffer-events ()
  "Check the buffer snapshot against full parsing and return the snapshot."
  (let ((events (djot-buffer-events))
        (source (buffer-substring-no-properties (point-min) (point-max))))
    (should (equal events (djot-parse source)))
    (should (equal (djot-render-html events) (djot-render-html source)))
    events))

(defun djot-test--check-draft ()
  "Compare every reader and the current editing snapshot for a draft."
  (let ((doc (buffer-string)) (snapshot (djot-test--check-buffer-events))
        pulled ev)
    (let ((p (djot-parser-create doc)))
      (while (setq ev (djot-parser-next p)) (push ev pulled)))
    (should (equal (nreverse pulled) snapshot))
    snapshot))

(defun djot-test--exercise-draft (text)
  "Type TEXT, remove and restore each character, then backspace to empty."
  (with-temp-buffer
    (djot-incremental-mode 1)
    (djot-test--check-draft)
    (dotimes (i (length text))
      (insert (aref text i))
      (ert-info ((format "Prefix %S" (buffer-string)))
        (djot-test--check-draft)))
    (let* ((snapshot (djot-buffer-events))
           (saved (copy-tree snapshot)))
      (dotimes (i (length text))
        (goto-char (1+ i))
        (delete-char 1)
        (ert-info ((format "Deletion %d from %S" i text))
          (djot-test--check-draft))
        (insert (aref text i))
        (should (equal (djot-test--check-draft) saved)))
      (goto-char (point-max))
      (while (> (point) (point-min))
        (delete-char -1)
        (djot-test--check-draft))
      (should (equal saved snapshot)))))

(ert-deftest djot-test-incremental-drafts ()
  "Check insertion, deletion and undo-like restoration at every boundary."
  (dolist (text '("a [*b*](u(v)){.x}" "a ![alt][r]\n\n[r]: /u"
                  "x\\ \n" "x\\\\ \r\ny" "x\\  \n\nnext" "a\nb\\ \r\n"
                  "x `open\\ `{=html}" "a {+[*b*]{.s}+}" "~~~\nabc\n~~~"
                  "中 [文](u) 🙂" "x[^a]\n\n[^a]: body\ncontinued"
                  "x [*^[]]{]^" "x [[x]][r]" "x {%draft%} *end*"))
    (djot-test--exercise-draft text)))

(defun djot-test-draft-batch ()
  "Read a JSON array of source strings for the full draft stress test."
  (let* ((gc-cons-threshold (* 64 1024 1024))
         (file (pop command-line-args-left))
         (coding-system-for-read 'utf-8-unix)
         (texts (with-temp-buffer
                  (insert-file-contents file)
                  (json-parse-buffer :array-type 'list)))
         (edits 0))
    (dolist (text texts)
      (djot-test--exercise-draft text)
      (setq edits (+ edits (* 4 (length text)))))
    (message "Checked %d edits to %d documents" edits (length texts))))

(ert-deftest djot-test-block-at-point ()
  "Report top-level ranges, including definitions and attached attributes."
  (with-temp-buffer
    (let ((parts '((heading . "# A\n") (nil . "\n")
                   (heading . "{#b}\n# B\n") (nil . "\n")
                   (list . "- a\n- b\n") (nil . "\n")
                   (footnote-definition . "[^x]: note\n") (nil . "\n")
                   (link-definition . "[r]: /u\n  /v\n") (nil . "\n")
                   (paragraph . "正文 *p*\r\n") (nil . "\n")
                   (code-block . "~~~\nabc\n~~~\n")
                   (thematic-break . "---\n") (nil . "\n")
                   (div . "::: box\ninside\n:::\n") (nil . "\n")
                   (table . "|x|\n\n^ cap\n") (nil . "\n")
                   (paragraph . "last"))))
      (dolist (part parts) (insert (cdr part)))
      (dolist (mode '(-1 1))
        (djot-incremental-mode mode)
        (goto-char (point-min))
        (dolist (part parts)
          (let* ((beg (point)) (end (+ beg (length (cdr part))))
                 (expected (and (car part)
                                (list :type (car part) :beg beg :end end))))
            (should (equal (djot-block-at-point) expected))
            (goto-char (1- end))
            (should (equal (djot-block-at-point) expected))
            (goto-char end)))
        (should-not (djot-block-at-point))))))

(ert-deftest djot-test-lazy-note-edits ()
  "Reclassify the continuation after a separator or indentation edit."
  (with-temp-buffer
    (insert "t[^a]\n\n[^a]: first\nmore\n\n second\nlast\n\noutside")
    (djot-incremental-mode 1)
    (goto-char (point-min))
    (search-forward "first\n")
    (let* ((snapshot (djot-test--check-buffer-events))
           (html (djot-render-html snapshot)))
      (should (eq (plist-get (djot-block-at-point) :type)
                  'footnote-definition))
      (insert "\n")
      (should (eq (plist-get (djot-block-at-point) :type) 'paragraph))
      (djot-test--check-buffer-events)
      (delete-char -1)
      (search-forward " second")
      (beginning-of-line)
      (delete-char 1)
      (should (eq (plist-get (djot-block-at-point) :type) 'paragraph))
      (djot-test--check-buffer-events)
      (insert " ")
      (search-forward "last")
      (should (eq (plist-get (djot-block-at-point) :type)
                  'footnote-definition))
      (should (equal (djot-test--check-buffer-events) snapshot))
      (should (equal (djot-render-html snapshot) html)))))

(ert-deftest djot-test-caption-block-edits ()
  "Keep invisible orphan captions addressable and attach them after edits."
  (with-temp-buffer
    (insert "p\n\n^ cap\n  more\n\nend")
    (djot-incremental-mode 1)
    (goto-char (point-min))
    (search-forward "cap")
    (let ((old (djot-test--check-buffer-events)))
      (should (equal (djot-block-at-point) '(:type caption :beg 4 :end 17)))
      (goto-char (point-min))
      (delete-char 1)
      (insert "|x|")
      (search-forward "more")
      (should (eq (plist-get (djot-block-at-point) :type) 'table))
      (should (member '(start caption nil nil)
                      (djot-test--check-buffer-events)))
      (should (equal (djot-render-html old) "<p>p</p>\n<p>end</p>\n"))
      (goto-char (point-min))
      (delete-char 5)
      (should (eq (plist-get (djot-block-at-point) :type) 'caption))
      (djot-test--check-buffer-events))))

(ert-deftest djot-test-definition-block-edits ()
  "Adding a separator activates a definition and updates earlier links."
  (with-temp-buffer
    (insert "[x][]\n\ntext\n[x]: /url")
    (djot-incremental-mode 1)
    (goto-char (point-min))
    (search-forward "text\n")
    (let ((old (djot-test--check-buffer-events)))
      (should (eq (plist-get (djot-block-at-point) :type) 'paragraph))
      (insert "\n")
      (should (eq (plist-get (djot-block-at-point) :type) 'link-definition))
      (should (member '(start link nil (:href "/url"))
                      (djot-test--check-buffer-events)))
      (delete-char -1)
      (should (equal (djot-test--check-buffer-events) old)))))

(ert-deftest djot-test-block-index-edits ()
  "Shift ranges on local edits and reclassify after structural edits."
  (with-temp-buffer
    (insert "Alpha\n\nBeta\n\n~~~\nfoo\n~~~\n")
    (djot-incremental-mode 1)
    (goto-char 2)
    (should (eq (plist-get (djot-block-at-point) :type) 'paragraph))
    (let ((index (djot-t--blocks)))
      (insert "中文")
      (search-forward "Beta")
      (should (equal (djot-block-at-point) '(:type paragraph :beg 10 :end 15)))
      (search-forward "foo")
      (insert "!")
      (should (equal (djot-block-at-point)
                     '(:type code-block :beg 16 :end 29)))
      (should (eq index (djot-t--blocks)))
      (save-restriction
        (narrow-to-region 20 24)
        (goto-char 21)
        (should (equal (djot-block-at-point)
                       '(:type paragraph :beg 20 :end 24))))
      (should (eq index (djot-t--blocks)))
      (goto-char 10)
      (insert "# ")
      (should (equal (djot-block-at-point) '(:type heading :beg 10 :end 17)))
      (should-not (eq index (djot-t--blocks)))
      (djot-test--check-buffer-events))
    (djot-incremental-mode -1)
    (should-not (djot-t--blocks))))

(ert-deftest djot-test-incremental-local-edits ()
  "Refresh several source ranges while previous snapshots retain their values."
  (with-temp-buffer
    (insert "# Title\n\nFirst *paragraph*.\n\nSecond line\nand [x][r].\n\n"
            "~~~ html\n<a>\n~~~\n\nLast[^n].\n\n[r]: /target\n[^n]: Note.\n")
    (djot-incremental-mode 1)
    (let* ((original (buffer-string)) (first (djot-test--check-buffer-events))
           (index (djot-t--index)))
      (should (eq first (djot-buffer-events)))
      (goto-char (point-min))
      (search-forward "First")
      (insert "中文")
      (search-forward "Second")
      (insert "\nnew *line*")
      (search-forward "<a>")
      (replace-match "<b>\n[^literal]: code" t t)
      (search-forward "Last")
      (insert " note")
      (should (= (length (djot-t--dirty)) 4))
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      (should (equal first (djot-parse original)))
      (should-not (djot-t--dirty)))))

(ert-deftest djot-test-incremental-structural-edits ()
  "Rebuild for ambiguous splits, definitions, headings and note order."
  (dolist (case '(("First text\n\nLast" "text" "a\n\n# Title")
                  ("First text\n\nLast" "text" "a\n\n  - nested")
                  ("First text\n\nLast" "text" "a\n\n[ref]: /target")
                  ("First text\n\nLast" "text" "a\n\nbody[^note]")
                  ("First[^n]\n\nLast\n\n[^n]: note" "\n\n" " [^missing] ")
                  ("See [Name][].\n\n# Name" "# Name" "# New name")
                  ("See [x][r].\n\n[r]: /old" "/old" "/new")
                  ("First[^a]\n\n[^a]: A\n[^b]: B" "[^a]" "[^b]")
                  ("|a|\n\nCaption" "Caption" "^ Actual caption")
                  ("[^n]: note\n\nBody" "Body" "  continuation")
                  ("~~~\nbody\n~~~\n\nLast" "body" "~~~\n# New")
                  ("Opening\n\nBody\nline\n\nEnd" "line" "\n[r]: /new")))
    (with-temp-buffer
      (insert (nth 0 case))
      (djot-incremental-mode 1)
      (djot-test--check-buffer-events)
      (let ((context (djot-t--ctx)))
        (goto-char (point-min))
        (search-forward (nth 1 case))
        (replace-match (nth 2 case) t t)
        (djot-test--check-buffer-events)
        (should-not (eq context (djot-t--ctx)))))))

(ert-deftest djot-test-incremental-heading-alias-order ()
  "References added on both sides of a formatted heading resolve alike."
  (with-temp-buffer
    (insert "First plain paragraph.\n\n# *Formatted*\n\nLater paragraph.")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (goto-char (point-min))
    (search-forward "First")
    (insert " [x][Formatted]")
    (goto-char (point-max))
    (insert " [x][Formatted]")
    (djot-test--check-buffer-events)))

(ert-deftest djot-test-incremental-code-and-line-endings ()
  "Track Unicode character positions, CRLF and empty fenced bodies."
  (with-temp-buffer
    (insert "标题\r\n\r\n~~~~ =html\r\n~~~~\r\n\r\nEnd")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((index (djot-t--index)))
      (goto-char (point-min))
      (search-forward "=html\r\n")
      (insert "~~~\r\n中文 & <b>\r\n")
      (goto-char (point-max))
      (insert " emoji 😀\r")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index))))
    (goto-char (point-min))
    (search-forward "中文")
    (delete-region (point) (point-max))
    (djot-test--check-buffer-events)))

(ert-deftest djot-test-incremental-closing-fence-boundary ()
  "An edit at the body end can preserve the fence or turn it into body text."
  (with-temp-buffer
    (insert "~~~\nbody\n~~~\n\nNext")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((index (djot-t--index)))
      (goto-char (point-min))
      (forward-line 2)
      (insert "tail\n")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      ;; At the same boundary, a word joins the fence to the body text.
      (insert "word")
      (djot-test--check-buffer-events)
      (should-not (eq index (djot-t--index))))))

(ert-deftest djot-test-incremental-code-opener-edits ()
  "Editing a code fence language stays local; structural changes rebuild."
  ;; 1. Typing/replacing language on empty, attributed, indented & CRLF fences.
  (dolist (case '(("```\n```\n\nAfter" "```" "elisp")
                  ("{.cls}\n```\n(+ 1 2)\n```\n\nAfter" "```" "elisp")
                  ("  ```\n  (+ 1 2)\n  ```\n\nAfter" "```" "python")
                  ("```\r\nx\r\n```\r\n\r\nAfter" "```" "rust")))
    (with-temp-buffer
      (insert (car case))
      (djot-incremental-mode 1)
      (djot-test--check-buffer-events)
      (let ((index (djot-t--index)))
        (goto-char (point-min))
        (search-forward (nth 1 case))
        (dolist (ch (string-to-list (nth 2 case)))
          (insert ch)
          (djot-test--check-buffer-events)
          (should (eq index (djot-t--index))))
        ;; Subsequent body edit keeps the updated language without rebuilding.
        (forward-line 1)
        (insert "  y\n")
        (djot-test--check-buffer-events)
        (should (eq index (djot-t--index)))
        ;; Clearing language back to empty or "=" stays local.
        (goto-char (point-min))
        (search-forward (nth 1 case))
        (delete-region (point) (+ (point) (length (nth 2 case))))
        (djot-test--check-buffer-events)
        (should (eq index (djot-t--index)))
        (insert "=")
        (djot-test--check-buffer-events)
        (should (eq index (djot-t--index))))))
  ;; 2. Editing raw-block format stays local.
  (with-temp-buffer
    (insert "~~~ =html\n<b>x</b>\n~~~\n\nAfter")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((index (djot-t--index)))
      (goto-char (point-min))
      (search-forward "=html")
      (replace-match "=tex")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))))
  ;; 3. Structural changes on opener fall back to full rebuild accurately.
  (dolist (edit
           (list
            ;; Longer fence changes closing condition.
            (cons "```\na\n```\n\nNext"
                  (lambda () (goto-char 4) (insert "`")))
            ;; Shorter fence stops being a fence.
            (cons "```\na\n```\n\nNext"
                  (lambda () (goto-char 4) (delete-char -1)))
            ;; Space in info string invalidates fence opener.
            (cons "```py\na\n```\n\nNext"
                  (lambda () (goto-char 6) (insert " extra")))
            ;; Switching code-block <-> raw-block changes block type.
            (cons "{.cls}\n```\na\n```\n\nNext"
                  (lambda () (goto-char 11) (insert "=html")))
            (cons "~~~ =html\na\n~~~\n\nNext"
                  (lambda () (goto-char 5) (delete-char 1)))
            ;; Indenting a fence after a list absorbs it into the list item.
            (cons "- item\n```\na\n```\n\nNext"
                  (lambda () (goto-char 8) (insert "  ")))
            ;; Blank line between attributes and fence detaches attributes.
            (cons "{.cls}\n```\na\n```\n\nNext"
                  (lambda () (goto-char 8) (insert "\n")))))
    (with-temp-buffer
      (insert (car edit))
      (djot-incremental-mode 1)
      (djot-test--check-buffer-events)
      (let ((index (djot-t--index)))
        (funcall (cdr edit))
        (djot-test--check-buffer-events)
        (should-not (eq index (djot-t--index)))))))

(ert-deftest djot-test-incremental-heading-edits ()
  "Safe single-line heading edits stay local; conflicts rebuild cleanly."
  ;; 1. Auto-ID, explicit-ID (incl. CJK), attributed, indented, CRLF & EOF.
  (with-temp-buffer
    (insert "{#什么是-gv}\n# 什么是 `setq`\n\n"
            "{.cls}\n## Alpha\n\n"
            "  ## Indented\r\n\r\n"
            "Body.\n\n"
            "# Tail")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((index (djot-t--index)))
      ;; Explicit CJK ID heading keeps section ID across edits.
      (goto-char 1)
      (search-forward "setq`")
      (insert " 到 `setf`")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      ;; Auto-ID heading updates ID, supports formatting, and recycles old ID.
      (goto-char 1)
      (search-forward "## Alpha")
      (insert " *Beta*")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      (delete-char -7)
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      ;; Indented CRLF heading stays local.
      (goto-char 1)
      (search-forward "Indented")
      (insert "2")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      ;; EOF heading without trailing LF (including trailing backslash).
      (goto-char (point-max))
      (insert "\\")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))))
  ;; 2. Structural, ID collision, footnote and reference-link fallbacks.
  (dolist (edit
           (list
            ;; Changing heading level alters section nesting.
            (cons "# One\n\n## Two\n\nBody\n"
                  (lambda () (goto-char 8) (insert "#")))
            ;; Adding indentation can absorb into preceding list.
            (cons "- item\n# Title\n\nBody\n"
                  (lambda () (goto-char 8) (insert "  ")))
            ;; Inserting a newline turns it into multiline or splits block.
            (cons "# Title\n\nBody\n"
                  (lambda () (goto-char 5) (insert "\n")))
            ;; Auto-ID colliding with an existing heading ID.
            (cons "# Alpha\n\n# Beta\n\nBody\n"
                  (lambda () (goto-char 3) (delete-char 5) (insert "Beta")))
            ;; Auto-ID colliding with an explicit block ID.
            (cons "{#Taken}\nBody\n\n# Alpha\n"
                  (lambda () (goto-char 18) (delete-char 5) (insert "Taken")))
            ;; Editing a heading that already has a `-1' duplicate.
            (cons "# Dup\n\n# Dup\n"
                  (lambda () (goto-char 6) (insert "2")))
            ;; Editing the `-1' duplicate itself.
            (cons "# Dup\n\n# Dup\n"
                  (lambda () (goto-char 13) (insert "2")))
            ;; Turning heading text into punctuation-only (empty slug -> s-1).
            (cons "# Alpha\n\nBody\n"
                  (lambda () (goto-char 3) (delete-char 5) (insert "!!!")))
            ;; Adding a footnote reference inside the heading.
            (cons "# Alpha\n\n[^n]: note\n"
                  (lambda () (goto-char 8) (insert "[^n]")))
            ;; Document already contains reference links `]['.
            (cons "# Alpha\n\nSee [Alpha][].\n"
                  (lambda () (goto-char 8) (insert "2")))
            ;; Editing two distinct auto-ID headings in one batch.
            (cons "# One\n\n# Two\n"
                  (lambda ()
                    (goto-char 6) (insert "X")
                    (goto-char 14) (insert "Y")))))
    (with-temp-buffer
      (insert (car edit))
      (djot-incremental-mode 1)
      (djot-test--check-buffer-events)
      (let ((index (djot-t--index)))
        (funcall (cdr edit))
        (djot-test--check-buffer-events)
        (should-not (eq index (djot-t--index))))))
  ;; 3. Cross-block `][' introduction guards both orderings.
  ;; (a) Paragraph introduces `][' first, then heading edit must rebuild.
  (with-temp-buffer
    (insert "# Intro\n\nBody.\n")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((index (djot-t--index)))
      (goto-char 14)
      (insert " [Intro][]")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      (goto-char 8)
      (insert "2")
      (djot-test--check-buffer-events)
      (should-not (eq index (djot-t--index)))))
  ;; (b) Heading edits locally first, then paragraph introduces `][' -> rebuild.
  (with-temp-buffer
    (insert "# Intro\n\nBody.\n")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((index (djot-t--index)))
      (goto-char 8)
      (insert "2")
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      (goto-char (point-max))
      (backward-char 1)
      (insert " [Intro2][]")
      (djot-test--check-buffer-events)
      (should-not (eq index (djot-t--index)))
      (should (string-search "href=\"#Intro2\""
                             (djot-render-html (djot-buffer-events)))))))

(ert-deftest djot-test-incremental-undo-and-narrowing ()
  "Handle undo, narrowing, missed notifications and disabling the mode."
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "First.\n\nSecond.")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (undo-boundary)
    (insert " *text*")
    (undo-boundary)
    (djot-test--check-buffer-events)
    (undo 1)
    (should (equal (buffer-string) "First.\n\nSecond."))
    (djot-test--check-buffer-events)
    (save-restriction
      (narrow-to-region 4 (point-max))
      (djot-test--check-buffer-events)
      (goto-char (point-max))
      (insert " extra"))
    (djot-test--check-buffer-events)
    (let ((inhibit-modification-hooks t)) (insert " unseen"))
    (djot-test--check-buffer-events)
    (djot-incremental-mode -1)
    (should-not (djot-t--index))
    (djot-test--check-buffer-events)))

(ert-deftest djot-test-contained-change ()
  "Reparse the whole slot when case conversion omits unchanged edges."
  (dolist (case '(("abc" "ABC") ("abc." "ABC.") ("Abc" "ABC")
                  ("Abc." "ABC.") ("Straße." "STRASSE.")))
    (with-temp-buffer
      (insert "lead\n\nA *" (car case) "* here.\n\nlast [link](u)")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let ((ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward "*")
        (let ((pos (point)))
          (djot-test--source-edit
           (lambda () (upcase-region pos (+ pos (length (car case))))))
          (should (equal (buffer-substring pos (+ pos (length (cadr case))))
                         (cadr case))))
        (search-forward "link")
        (djot-test--source-edit (lambda () (insert "s")))
        (should (eq ctx (djot-t--ctx)))))))

(ert-deftest djot-test-contained-change-batches ()
  "Compare one spanning change and two contained changes with equal output."
  (let (results)
    (dolist (separate '(nil t))
      (with-temp-buffer
        (insert "A word.\n\nNext word stays.\n\nlast")
        (djot-incremental-mode 1)
        (djot--edit-take-damage)
        (let ((ctx (djot-t--ctx)))
          (djot-test--source-edit
           (lambda ()
             (if separate
                 (progn (upcase-region 3 8) (upcase-region 10 19))
               (upcase-region 3 19))))
          (push (buffer-string) results)
          (should (eq ctx (djot-t--ctx))))))
    (should (equal (car results) (cadr results)))))

(ert-deftest djot-test-contained-change-containers ()
  "Keep normal validation for a definition, table cell and code body."
  (dolist (body '(": term\n\n  first Straße." "| first Straße. |"
                  "~~~\nfirst Straße.\n~~~"))
    (with-temp-buffer
      (insert "lead\n\n" body "\n\nlast *word*")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let ((ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward "first ")
        (djot-test--source-edit
         (lambda () (upcase-region (point) (+ (point) 7))))
        (should (eq ctx (djot-t--ctx)))))))

(ert-deftest djot-test-property-only-change ()
  "Do not dirty text or consume earlier damage for paired property edits."
  (with-temp-buffer
    (insert "before\n\nfirst text\n\nsecond text\n")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (let ((snapshot (djot-buffer-events)) (ctx (djot-t--ctx)))
      (put-text-property 10 12 'djot-test t)
      (should-not (djot-t--dirty))
      (should-not (djot--edit-take-damage))
      (should (eq snapshot (djot-buffer-events)))
      (goto-char 10)
      (insert "x")
      (let ((dirty (djot-t--dirty))
            (damage (copy-sequence (djot-t--damage))))
        (put-text-property 22 25 'djot-test t)
        (should dirty)
        (should (eq dirty (djot-t--dirty)))
        (should (equal damage (djot-t--damage))))
      (djot-test--check-buffer-events)
      (should (eq ctx (djot-t--ctx))))))

(ert-deftest djot-test-untrusted-change ()
  "Reject missing or contradictory notifications, even inside a slot."
  (dolist (kind '(left right length missing-before missing-after stale))
    (with-temp-buffer
      (insert "before\n\nA word here.\n\nlast")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let ((ctx (djot-t--ctx)))
        (djot-test--source-edit
         (lambda ()
           (let ((inhibit-modification-hooks t))
             (when (eq kind 'stale) (goto-char 3) (insert "z"))
             (unless (eq kind 'missing-before) (djot--edit-before 11 15))
             (let ((pos (pcase kind ('left 10) ('right 15) (_ 12))))
               (goto-char pos)
               (delete-char 1)
               (insert "X")
               (unless (eq kind 'missing-after)
                 (djot--edit-after pos (1+ pos) (if (eq kind 'length) 0 1)))))))
        (should-not (eq ctx (djot-t--ctx)))))))

(ert-deftest djot-test-incremental-indirect-buffer ()
  "Independent indices in two buffers must follow shared text changes."
  (with-temp-buffer
    (insert "First.\n\nSecond.")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((base (current-buffer)) (clone (clone-indirect-buffer nil nil)))
      (unwind-protect
          (progn
            (with-current-buffer clone
              (djot-test--check-buffer-events)
              (should (eq (djot-t--owner) clone))
              (goto-char (point-max))
              (insert " from clone"))
            (djot-test--check-buffer-events)
            (should (eq (djot-t--owner) base))
            (goto-char (point-min))
            (insert "New ")
            (with-current-buffer clone (djot-test--check-buffer-events)))
        (kill-buffer clone)))))

(ert-deftest djot-test-incremental-marker-boundary ()
  "Recognize structural insertions even with insert-before-markers."
  (with-temp-buffer
    (insert "First.\n\nSecond.")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((context (djot-t--ctx)))
      (goto-char (point-min))
      (insert-before-markers "# Heading\n\n")
      (djot-test--check-buffer-events)
      (should-not (eq context (djot-t--ctx))))))

(ert-deftest djot-test-snapshot-before-lookup ()
  "Index skipped definitions and blank documents without a second parse."
  (dolist (text '("" "\n\n" "[ref]: /dest\n\n[^n]: note\n\n^ caption\n"
                  "{.a}\n# A\n\ntext [ref][]\n\n[ref]: /url\n"))
    (with-temp-buffer
      (insert text)
      (djot-incremental-mode 1)
      (let ((events (djot-buffer-events))
            (context (djot-t--ctx)))
        (should (vectorp (djot-t--blocks)))
        (dotimes (i (1+ (length text)))
          (goto-char (1+ i))
          (should (equal (djot-block-at-point)
                         (let ((djot-incremental-mode nil))
                           (djot-block-at-point)))))
        (should (eq context (djot-t--ctx)))
        (should (eq events (djot-buffer-events)))
        (should-not (djot-t--paths))))))

(ert-deftest djot-test-snapshot-before-list-edit ()
  "Shift an unseen list and its items before the first path lookup."
  (with-temp-buffer
    (insert "intro text\n\n: one\n\n  alpha *first*\n\n"
            ": two\n\n  beta *last*\n")
    (djot-incremental-mode 1)
    (let* ((text (buffer-string)) (old (djot-buffer-events))
           (ctx (djot-t--ctx)))
      (goto-char 4)
      (insert "中")
      (search-forward "alpha ")
      (insert "new ")
      (search-forward "last")
      (should-not (djot-t--paths))
      (let ((leaf (car (last (djot-source-path-at-point)))))
        (should (eq (plist-get leaf :type) 'strong))
        (should (= (plist-get leaf :beg) (- (point) 5))))
      (should (= 1 (hash-table-count (djot-t--paths))))
      (should (eq ctx (djot-t--ctx)))
      (should (equal-including-properties old (djot-parse text)))
      (djot-test--check-buffer-events)
      (beginning-of-line)
      (insert "~~~\n")
      (should (eq (plist-get (djot-block-at-point) :type) 'code-block))
      (should-not (eq ctx (djot-t--ctx)))
      (djot-test--check-buffer-events))))

(ert-deftest djot-test-incremental-preview ()
  "Render the refreshed snapshot through the interactive preview command."
  (skip-unless (not (get-buffer "*djot-html*")))
  (with-temp-buffer
    (insert "First\n\nSecond *marked*.")
    (djot-incremental-mode 1)
    (let ((preview (djot-render-buffer)))
      (unwind-protect
          (progn
            (let ((ctx (djot-t--ctx)))
              (should ctx)
              (should-not (djot-t--paths))
              (goto-char 1)
              (search-forward "marked")
              (djot-source-path-at-point)
              (should (eq ctx (djot-t--ctx)))
              (should (= 1 (hash-table-count (djot-t--paths)))))
            (goto-char (point-max))
            (insert " & more")
            (should (eq preview (djot-render-buffer)))
            (let ((html (djot-render-html (buffer-string))))
              (should (equal html
                             (with-current-buffer preview (buffer-string))))))
        (kill-buffer preview)))))

;;;; Syntax reference examples

(ert-deftest djot-test-spec-symbols ()
  "Keep symbol events distinct even when HTML looks like ordinary text."
  (should (equal (djot-parse ":+1: :scream:")
                 '((start paragraph nil nil) (symbol "+1") (str " ")
                   (symbol "scream") (end paragraph))))
  (should (equal (djot-parse ":ice:scream:")
                 '((start paragraph nil nil) (symbol "ice") (str "scream:")
                   (end paragraph))))
  (should (equal (djot-render-html ":+1: :scream:")
                 "<p>:+1: :scream:</p>\n")))

(ert-deftest djot-test-spec-line-breaks ()
  "Distinguish soft breaks, escaped spaces and hard breaks."
  (should (equal (djot-parse "A\nB\\\nC\\ D")
                 '((start paragraph nil nil) (str "A") (softbreak)
                   (str "B") (hardbreak) (str "C")
                   (non-breaking-space) (str "D") (end paragraph))))
  (should (equal (djot-render-html "A\nB  \\\t\nC\\ D")
                 "<p>A\nB<br>\nC&nbsp;D</p>\n")))

(ert-deftest djot-test-spec-comments ()
  "Ignore an inline comment without losing spaces on either side."
  (should (equal (djot-render-html "Foo {% comment\ncontinued %} bar.")
                 "<p>Foo  bar.</p>\n")))

(ert-deftest djot-test-spec-raw-content ()
  "Escape ordinary code and pass through only raw HTML."
  (should (equal (djot-render-html "`<b>` `<b>`{=html}")
                 "<p><code>&lt;b&gt;</code> <b></p>\n"))
  (should (equal (djot-render-html "~~~ =html\n<em>ok</em>\n~~~")
                 "<em>ok</em>\n"))
  (should (equal (djot-render-html "~~~ =latex\ntext\n~~~") "")))

(ert-deftest djot-test-spec-thematic-break ()
  "Three spaced markers start a break instead of a list."
  (should (equal (djot-parse "* * *") '((thematic-break nil))))
  (should (equal (djot-render-html "- - -") "<hr>\n")))

(ert-deftest djot-test-container-scan-order ()
  "Merge nested notes after direct definitions and transfer the final line."
  (let* ((doc (concat "[r][] a[^x] b[^y]\n\n"
                      "> [r]: /one\n> > [r]: /two\n\n[r]: /last\n\n"
                      "[^x]: root\n\n[^a]:\n - a\n\n"
                      "  [^x]: inner\n\n  [^y]: last\\ "))
         (events (djot-parse doc)))
    (should (member '(start link nil (:href "/last")) events))
    (should (member '(str "root") events))
    (should-not (member '(str "inner") events))
    (should (equal (member '(str "last") events)
                   '((str "last") (non-breaking-space) (end paragraph)
                     (end footnote-item) (end footnote-section))))
    (should (equal (djot-render-html events) (djot-render-html doc)))))

(ert-deftest djot-test-block-resume-order ()
  "Close the child, item, list and div before pulling the next block."
  (let* ((doc (concat "::: box\n- a\n\n  > : t\n  >\n  >   b\n"
                      "- c\n:::\n\nafter"))
         (parser (djot-parser-create doc))
         (expected
          '((start div (("class" . "box")) nil)
            (start list nil (:kind bullet :tight nil :style nil :start nil))
            (start list-item nil (:task nil :tight nil))
            (start paragraph nil nil) (str "a") (end paragraph)
            (start blockquote nil nil)
            (start list nil (:kind definition :tight nil :style nil :start nil))
            (start term nil nil) (str "t") (end term)
            (start definition nil nil)
            (start paragraph nil nil) (str "b") (end paragraph)
            (end definition) (end list) (end blockquote) (end list-item)
            (start list-item nil (:task nil :tight nil))
            (start paragraph nil nil) (str "c") (end paragraph)
            (end list-item) (end list) (end div)
            (start paragraph nil nil) (str "after") (end paragraph))))
    (should (equal (djot-parse doc) expected))
    (let ((pstate (djot-parser--state parser)))
      (dolist (event expected)
        (should (equal (djot-parser-next parser) event))
        (when (equal event '(end div))
          (should (= (djot--pstate-cursor pstate)
                     (1- (length (djot--pstate-blocks pstate)))))
          (should-not (djot--pstate-events pstate)))))
    (should-not (djot-parser-next parser))
    (should (equal (djot-render-html expected) (djot-render-html doc)))))

(ert-deftest djot-test-deep-block-containers ()
  "Read a link definition and a fenced block under deep list prefixes."
  (let* ((max-lisp-eval-depth 400)
         (n 160)
         (prefix (apply #'concat (make-list n "- ")))
         (pad (make-string (* 2 n) ?\s))
         (doc (concat "[r][]\n\n" prefix "~~~\n" pad "x\n" pad "~~~\n\n"
                      pad "[r]: /deep"))
         (events (djot-parse doc))
         (parser (djot-parser-create doc))
         (closed 0))
    (should (member '(start link nil (:href "/deep")) events))
    (should (member '(str "x\n") events))
    (dolist (ev events)
      (when (equal ev '(end list)) (setq closed (1+ closed)))
      (should (equal (djot-parser-next parser) ev)))
    (should (= closed n))
    (should-not (djot-parser-next parser))
    (should (equal (djot-render-html events) (djot-render-html doc)))))

(ert-deftest djot-test-index-shifts ()
  "Compare deferred suffix shifts with eagerly adjusted integer bounds."
  (dolist (n '(1 2 7 8 9 31 32 33))
    (let ((index (make-vector n nil)) (expected (make-vector n nil)))
      (dotimes (i n)
        (let ((start (1+ (* 10 i))))
          (aset index i (vector start (+ start 8) 0))
          (aset expected i (cons start (+ start 8)))))
      ;; Visit every slot in a non-monotone order, growing and shrinking.
      (dotimes (step (* 2 n))
        (let ((slot (% (+ 5 (* 13 step)) n))
              (delta (if (zerop (% step 3)) 3 -1)))
          (djot--edit-shift index slot delta)
          (dotimes (i n)
            (let* ((bounds (aref expected i))
                   (entry (aref index i))
                   (hit (djot--edit-locate index i t))
                   (offset (cdr hit)))
              (when (> i slot) (setcar bounds (+ delta (car bounds))))
              (when (>= i slot) (setcdr bounds (+ delta (cdr bounds))))
              (should (= (car hit) i))
              (should (= (+ offset (aref entry 0)) (car bounds)))
              (should (= (+ offset (aref entry 1)) (cdr bounds)))
              (should (equal (djot--edit-locate index (cdr bounds)) hit))
              (should (= (djot--edit-containing index (car bounds)
                                                (cdr bounds)) i)))))))))

(ert-deftest djot-test-deferred-edit-positions ()
  "Resolve dirty slots after later edits to earlier blocks and both edges."
  (with-temp-buffer
    (insert "First.\n\n- item\n\nSecond.\n\n~~~\n~~~\n\nLast.")
    (djot-incremental-mode 1)
    (djot-block-at-point)
    (let* ((original (buffer-string))
           (snapshot (djot-buffer-events))
           (ranges (djot-t--index))
           (blocks (djot-t--blocks)))
      (dolist (index (list ranges blocks))
        (mapc (lambda (entry)
                (dotimes (i 3) (should (integerp (aref entry i)))))
              index))
      (insert " 中文")
      (goto-char (point-min))
      (insert-before-markers "前")
      (search-forward "~~~\n")
      (insert "😀\n")
      (goto-char (point-min))
      (search-forward "Second")
      (delete-char -3)
      (goto-char (point-max))
      (insert "!")
      (should (= 4 (length (djot-t--dirty))))
      (djot-test--check-buffer-events)
      (should (eq ranges (djot-t--index)))
      (should (eq blocks (djot-t--blocks)))
      (should (equal snapshot (djot-parse original)))
      ;; Compare every position, including blank separators and point-max.
      (let ((text (buffer-string)) (source (current-buffer)))
        (with-temp-buffer
          (insert text)
          (djot-incremental-mode 1)
          (dotimes (i (point-max))
            (goto-char (1+ i))
            (should (equal (djot-block-at-point)
                           (with-current-buffer source
                             (goto-char (1+ i))
                             (djot-block-at-point))))))))))

(ert-deftest djot-test-incremental-table-cells ()
  "Refresh a whole table, preserving captions, attributes and later positions."
  (with-temp-buffer
    (insert "Intro\n\n{.grid}\n| Head | More |\n|:--|--:|\n"
            "| a\\|b | `p|q` |\n\n{.note}\n^ Caption\n\nAfter")
    (djot-incremental-mode 1)
    (goto-char (point-min))
    (search-forward "Head")
    (let* ((original (buffer-string))
           (table (djot-block-at-point))
           (blocks (djot-t--blocks))
           (index (djot-t--index))
           (old (djot-test--check-draft)))
      (should (eq (plist-get table :type) 'table))
      (insert "中文")
      (search-forward "a\\|b")
      (insert " *bold*")
      (should (= (length (djot-t--dirty)) 1))
      (let ((current (djot-test--check-draft)))
        (should (eq (nth 1 old) (nth 1 current)))
        (should (member '(start strong nil nil) current))
        (should (= (plist-get (djot-block-at-point) :end)
                   (+ 9 (plist-get table :end)))))
      (search-forward "p|q")
      (insert "|r")
      (search-forward "After")
      (let ((cached (djot-block-at-point)))
        (should (equal cached (let ((djot-incremental-mode nil))
                                (djot-block-at-point)))))
      (djot-test--check-draft)
      (should (eq blocks (djot-t--blocks)))
      (should (eq index (djot-t--index)))
      (should (equal old (djot-parse original))))))

(ert-deftest djot-test-incremental-table-context ()
  "Respect references, footnote ordering, CRLF and an unterminated caption."
  (with-temp-buffer
    (insert "Before\r\n\r\n| [a][r] | old[^n] |\r\n\r\n"
            "[r]: /url\r\n[^n]: body\r\n\r\nTail\r\n\r\n"
            "| last |\r\n^ final\\ ")
    (djot-incremental-mode 1)
    (let* ((original (buffer-string))
           (old (djot-test--check-draft))
           (ctx (djot-t--ctx)))
      (goto-char (point-min))
      (search-forward "last")
      (insert " row")
      (goto-char (point-min))
      (search-forward "old")
      (insert " edit")
      (goto-char (point-min))
      (insert "new ")
      (should (= 3 (length (djot-t--dirty))))
      (let ((events (djot-test--check-draft)))
        (should (member '(start link nil (:href "/url")) events))
        (should (member '(non-breaking-space) events)))
      (should (eq ctx (djot-t--ctx)))
      (should (equal old (djot-parse original))))))

(ert-deftest djot-test-incremental-table-rebuild ()
  "Rebuild on changed table boundaries, separators and document dependencies."
  (dolist (case '(("| a | b |" "a | b" "a b")
                  ("|a|" "|a|" "  |a|")
                  ("| a | b |" "a | b" "a \\| b")
                  ("| a | b |" "b |" "b")
                  ("|a|\n|---|\n|b|" "---" ":--")
                  ("|a|\n|b|" "b" "---")
                  ("|a|\n|b|" "a" "a|\n|new")
                  ("|a|\n\n^ cap" "cap" "new")
                  ("|a|\n^ cap\n|more|" "more" "extra")
                  ("{.grid}\n|a|" ".grid" ".other")
                  ("|a|\n\nAfter" "a|\n\nA" "b")
                  ("|a[^x][^y]|\n\n[^x]: X\n[^y]: Y" "[^x][^y]" "[^y][^x]")
                  ("|[a][r]|\n\n[r]: /old" "/old" "/new")))
    (with-temp-buffer
      (insert (car case))
      (djot-incremental-mode 1)
      (goto-char (point-min))
      (should (eq (plist-get (djot-block-at-point) :type) 'table))
      (let ((old (djot-test--check-draft)) (ctx (djot-t--ctx)))
        (search-forward (nth 1 case))
        (replace-match (nth 2 case) t t)
        (djot-test--check-draft)
        (should-not (eq ctx (djot-t--ctx)))
        (should (equal (djot-block-at-point)
                       (let ((djot-incremental-mode nil))
                         (djot-block-at-point))))
        (should (equal old (djot-parse (car case))))))))

(ert-deftest djot-test-incremental-table-batch-fallback ()
  "Discard staged changes if a second dirty table introduces a footnote."
  (with-temp-buffer
    (insert "| one |\n\n| two |\n\n[^n]: note")
    (djot-incremental-mode 1)
    (let* ((original (buffer-string))
           (snapshot (djot-buffer-events))
           (ctx (djot-t--ctx))
           (chunks (djot-t--groups))
           (cid (djot--range-chunk (aref (djot-t--index) 1)))
           (old (aref chunks cid)))
      (goto-char (point-min))
      (search-forward "one")
      (insert "[^n]")
      ;; The latest dirty range is checked first.
      (search-forward "two")
      (insert " more")
      (should (= 2 (length (djot-t--dirty))))
      (let ((events (djot-test--check-draft)))
        (should (member '(str "two more") events))
        (should (member '(str "note") events)))
      (should-not (eq ctx (djot-t--ctx)))
      (should (eq (aref chunks cid) old))
      (should (equal snapshot (djot-parse original))))))

(ert-deftest djot-test-table-classification ()
  "Check the lightweight row test against the reader at a known pipe."
  (dolist (row '("|" "|  " "||" "| a | b |  " "|:-|-:|:-:|-|\t"
                 "|x\\|" "|x\\\\|" "|x\\|y|" "|`x|" "|``x`|y``|"
                 "|\\``|z|" "|`a|b`|``x|y``|" "|a|b" "|a| tail"))
    (let ((line (concat "  " row)))
      (should (eq (not (djot--table-row-p line 2))
                  (not (djot--table-row line))))))
  ;; A false positive would expose the definition inside this paragraph.
  (should (equal (djot-render-html "|oops\n[r]: /u\n\n[x][r]")
                 "<p>|oops\n[r]: /u</p>\n<p><a>x</a></p>\n"))
  (should (string-match-p "<caption>Title</caption>"
                          (djot-render-html "|`a|b`|\n|:-:|\n\n^ Title"))))

(ert-deftest djot-test-prescan-paragraph-fallback ()
  "Distinguish breaks from list-like text before a possible definition."
  (dolist (first '("---" "* * *" "  - - -" "|a|" "- item" "1. item"))
    (should (string-search "href=\"/u\""
                           (djot-render-html
                            (concat first "\n[r]: /u\n\n[x][r]")))))
  (dolist (first '("--" "*text" "1.foo" "a)word" "|bad\\|" "``word"))
    (should-not (string-search "href=\"/u\""
                               (djot-render-html
                                (concat first "\n[r]: /u\n\n[x][r]"))))))

(ert-deftest djot-test-private-pair-heads ()
  "A nested parse or nonlocal exit cannot disturb another opener stack."
  (let* ((doc "*[a `x` _b_](u)*")
         (expected (djot-parse doc))
         (nested (djot-parse "_[b *c*](v)_"))
         (interrupt nil) (calls 0)
         (probe (lambda (&rest _)
                  (setq calls (1+ calls))
                  (should (equal (djot-parse "_[b *c*](v)_") nested))
                  (when interrupt (throw 'stop 'stopped)))))
    (unwind-protect
        (progn
          (advice-add 'djot--pair-code-end :before probe)
          (should (equal (djot-parse doc) expected))
          (setq interrupt t)
          (should (eq (catch 'stop (djot-parse doc)) 'stopped))
          (setq interrupt nil)
          (should (equal (djot-parse doc) expected))
          (should (= calls 3)))
      (advice-remove 'djot--pair-code-end probe))))

(ert-deftest djot-test-plain-labels-and-apostrophes ()
  "Skip indexing complete leaves, retaining competition elsewhere."
  (let* ((calls 0) (count (lambda (&rest _) (setq calls (1+ calls)))))
    (unwind-protect
        (progn
          (advice-add 'djot--inline-pairs :before count)
          (should (equal (djot-render-html "don't [a](b) ![c][d] [e][]")
                         (concat "<p>don’t <a href=\"b\">a</a> "
                                 "<img> <a>e</a></p>\n")))
          (should (zerop calls)))
      (advice-remove 'djot--inline-pairs count)))
  (should (equal (djot-render-html "[a](b){_k=v}_}")
                 "<p><a href=\"b\">a</a><em>k=v}</em></p>\n"))
  (should (equal (djot-render-html "don't `x`{_k=v}_}")
                 "<p>don’t <code>x</code><em>k=v}</em></p>\n"))
  (should (equal (djot-render-html "[a]b](x) [x](u")
                 "<p><a href=\"x\">a]b</a> [x](u</p>\n")))

(ert-deftest djot-test-single-item-boundaries ()
  "Pull and full parse agree on single-line and nested list items."
  (dolist (doc '("- one\n- two\n\n- three\n"
                 "- [r]: /u\n- [x][r]\n"
                 "- a\nlazy\n- b\n\n  child\n- c"
                 "- `open\n- ~~~\n- next"
                 "- ```\n  code\n  ```\n- after\n"
                 "- a\n- b\n  - x\n  continuation\n- c"
                 "> - inner\n> lazy\n\n- outer\n- last"
                 "::: box\n- a\n- b\n:::\n\n- after"))
    (let* ((parser (djot-parser-create doc))
           events event)
      (while (setq event (djot-parser-next parser)) (push event events))
      (should (equal (djot-parse doc) (nreverse events))))))

(ert-deftest djot-test-consume-nested-labels ()
  "Keep siblings separate and preserve whitespace in visible text."
  (let ((doc "[ [ [*x*][] ][] [{%c%}][] ][]\n\n[x]: /t"))
    (should (equal (djot-render-html doc)
                   (concat "<p><a href=\"/t\"> <a href=\"/t\"> "
                           "<a href=\"/t\"><strong>x</strong></a> "
                           "</a> <a></a> </a></p>\n"))))
  (let ((doc (concat "[left [*a*][] and ![_b_][]][]\n\n"
                     "[left a and b]: /all\n[a]: /a\n[b]: /b")))
    (should (equal (djot-render-html doc)
                   (concat "<p><a href=\"/all\">left <a href=\"/a\">"
                           "<strong>a</strong></a> and "
                           "<img alt=\"b\" src=\"/b\"></a></p>\n"))))
  (let ((events (djot-parse "![x ![a *b*][] [c *d*][]][]")))
    (should (equal (plist-get (nth 3 (nth 1 events)) :reference) "x a b c d"))
    (should (equal (plist-get (nth 3 (nth 3 events)) :reference) "a b"))))

(ert-deftest djot-test-shared-list-prefix ()
  "Peel only markers whose item contains the full continuation."
  (let* ((n 64)
         (prefix (apply #'concat (make-list n "- ")))
         (pad (make-string (* 2 n) ?\s))
         (text (concat prefix "a\n\n" pad "[r]: /u\n\n[x][r]"))
         (events (djot-parse text))
         (parser (djot-parser-create text))
         (lists 0))
    (dolist (event events)
      (when (and (eq (cadr event) 'list) (eq (car event) 'start))
        (setq lists (1+ lists))
        ;; Only the innermost list directly contains the blank line.
        (if (= lists n)
            (should-not (plist-get (nth 3 event) :tight))
          (should (plist-get (nth 3 event) :tight))))
      (should (equal (djot-parser-next parser) event)))
    (should (= lists n))
    (should-not (djot-parser-next parser))
    (should (member '(start link nil (:href "/u")) events))
    (dolist (tail '("x\n" "x\n\n" "[r]: /u\n"))
      (let ((doc (concat prefix "~~~\n" pad tail pad "~~~")))
        (should (member (list 'str tail) (djot-parse doc)))))
    (should (member '(str "x")
                    (djot-parse (concat prefix "~~~\n" pad "x")))))
  (should (string-search "a\nlazy\n</li>"
                         (djot-render-html "- - - a\nlazy\n- sibling")))
  (should (string-search
           "</div>\n<p><a href=\"/u\">x</a></p>"
           (djot-render-html
            "::: box\n- - - a\n\n      [r]: /u\n:::\n\n[x][r]")))
  ;; A trailing blank line inside a blockquote does not loosen a single-item
  ;; nested list with no second block or sibling item.
  (let* ((doc "> 1. - - + abc\n>             x\n>              ")
         (first (cadr (djot-parse doc))))
    (should (eq (cadr first) 'list))
    (should (plist-get (nth 3 first) :tight))))

(ert-deftest djot-test-prescan-paragraph-positions ()
  "Keep paragraph continuations intact and advance one block per pull."
  (let* ((doc "List\n\t second\n[r]: /hidden\n\nLast\n\n[x][r]")
         (parser (djot-parser-create doc))
         (pstate (djot-parser--state parser))
         (blocks (djot-parser--blocks parser)))
    (should (eq (djot--ir-kind (aref blocks 0)) 'paragraph))
    (should (equal (djot-parser-next parser) '(start paragraph nil nil)))
    (should (= (djot--pstate-cursor pstate) 1))
    (should (equal (djot-render-html doc)
                   (concat "<p>List\nsecond\n[r]: /hidden</p>\n"
                           "<p>Last</p>\n<p><a>x</a></p>\n")))))

(ert-deftest djot-test-ordered-marker-lookahead ()
  "Reject ordinary words without changing list styles or EOF trimming."
  (dolist (line '("List" "Mark" "1st" "C" "v"))
    (should-not (djot--list-plausible-p line 0)))
  (dolist (line '("IX. item" "vi) item" "12. item" "m. item" "(iii) item"))
    (should (djot--list-plausible-p line 0))
    (should (eq (djot--lm-kind (djot--list-marker-match line)) 'ordered)))
  (dolist (line '("Line" "1st"))
    (should (string-search (concat line "&nbsp; \n")
                           (djot-render-html (concat "- " line "\\  "))))))

(ert-deftest djot-test-single-item-lookahead ()
  "Preserve first-line link definitions and sibling/continuation boundaries."
  (should (string-search
           "href=\"/u\""
           (djot-render-html "- [r]: /u\n- second\n\n[x][r]")))
  (should (equal (djot-render-html "- a\n- b\n")
                 "<ul>\n<li>\na\n</li>\n<li>\nb\n</li>\n</ul>\n"))
  (should (equal (djot-render-html "- a\nlazy\n")
                 "<ul>\n<li>\na\nlazy\n</li>\n</ul>\n"))
  (should (equal (djot-render-html "- a\n\n  body\n")
                 "<ul>\n<li>\n<p>a</p>\n<p>body</p>\n</li>\n</ul>\n")))

(ert-deftest djot-test-resume-child-heading-context ()
  "Resume an outer div and an inner quote without sharing section state."
  (let* ((doc (concat "# Root\n\n::: box\n> # Inner\n>\n> - first\n"
                      "> - second\n>\n> ## Last\n:::\n\n## Tail\n\n"
                      "x[^a] y[^b]\n\n[^a]: See [^c]\n[^b]: B\n[^c]: C"))
         (events (djot-parse doc))
         (p (djot-parser-create doc))
         (pstate (djot-parser--state p))
         (other (djot-parser-create doc))
         (rest events)
         delivered frozen notes)
    (should (member '(start heading (("id" . "Last")) (:level 2))
                    events))
    (should (equal (cadr (member '(end div) events))
                   '(start section (("id" . "Tail")) nil)))
    ;; Pull one complete top-level block or footnote item per batch.
    (dolist (batch-len '(4 22 4 6 2 7 5 5 1))
      (should-not (djot--pstate-events pstate))
      (let ((event (djot-parser-next p)))
        (should (= batch-len (1+ (length (djot--pstate-events pstate)))))
        (while event
          (should (equal event (pop rest)))
          (when (and (eq (car event) 'start) (eq (cadr event) 'footnote-item))
            (push (plist-get (nth 3 event) :label) notes))
          (push event delivered)
          (push (copy-tree event t) frozen)
          (setq event (and (djot--pstate-events pstate)
                           (djot-parser-next p)))))
      (when (= batch-len 22)
        (should (equal (djot-render-html other)
                       (djot-render-html events)))))
    (should-not rest)
    (should-not (djot-parser-next p))
    (should-not (djot-parser-next other))
    (should (equal (nreverse notes) '("a" "b" "c")))
    (should (equal delivered frozen))))

(ert-deftest djot-test-flat-batches-skip-work-stack ()
  "Pulling the first paragraph advances only one block before HTML handoff."
  (let* ((p (djot-parser-create "one\n\ntwo\n\n::: box\nthree\n:::\n"))
         (pstate (djot-parser--state p)))
    (should (equal (djot-parser-next p) '(start paragraph nil nil)))
    (should (= (djot--pstate-cursor pstate) 1))
    (should (equal (djot-render-html p)
                   (concat "one</p>\n<p>two</p>\n"
                           "<div class=\"box\">\n<p>three</p>\n"
                           "</div>\n")))))

(defun djot-test--render-rest (source count)
  "Pull COUNT events from SOURCE and render the rest exactly once."
  (let ((parser (djot-parser-create source))
        prefix saved)
    (dotimes (_ count)
      (let ((event (djot-parser-next parser)))
        (should event)
        (push event prefix)
        (push (copy-tree event t) saved)))
    (prog1 (djot-render-html parser)
      (should (equal prefix saved))
      (should-not (djot-parser-next parser))
      (should (equal (djot-render-html parser) "")))))

(ert-deftest djot-test-render-partial-containers ()
  "Keep closing metadata when handing a partially read parser to HTML."
  (should (equal (djot-test--render-rest "# Title" 2)
                 "Title</h1>\n</section>\n"))
  (should (equal (djot-test--render-rest "1. x" 2)
                 "x\n</li>\n</ol>\n"))
  (should (equal (djot-test--render-rest "1. x\n\n   - y" 1)
                 "<li>\nx\n<ul>\n<li>\ny\n</li>\n</ul>\n</li>\n</ol>\n"))
  (should (equal (djot-test--render-rest "| a |\n|-|" 3)
                 "a</th>\n</tr>\n</table>\n"))
  (should (equal (djot-test--render-rest "![a ![b](u) c](v) after" 4)
                 " after</p>\n")))

(ert-deftest djot-test-render-partial-notes ()
  "Preserve reference numbering across batches, even inside a note."
  (let* ((doc (concat "A[^a]\n\nB[^b] again[^a]\n\n"
                      "[^a]: first[^c]\n[^b]: second\n[^c]: third"))
         (full (djot-render-html doc)))
    (should (equal (djot-test--render-rest doc 4)
                   (substring full (string-search "<p>B" full))))
    (should (equal (djot-test--render-rest doc 12)
                   (substring full (string-search "<p>first" full))))
    ;; A closing paragraph already delivered to the caller cannot be
    ;; rewritten to insert a backlink.
    (should (string-prefix-p "<p><a href=\"#fnref1\" role=\"doc-backlink\">"
                             (djot-test--render-rest doc 16)))))

(ert-deftest djot-test-handoff-at-every-event ()
  "A parser may be handed off at any event in these complete blocks."
  (dolist (doc '("# Hi\n\nA *b* c\n\n## After\n\nB\n"
                 "1. first\n2. next\n\n   - item\n   - item\n"
                 ": term\n\n  definition\n\n: other\n\n  d"
                 "::: box\n> # heading\n>\n> |a|b|\n> |-|-|\n> |x|y|\n:::\n"
                 "a ![x *hi* ![no](pic2)](pic) after"))
    (let ((full (djot-render-html doc)))
      (dotimes (n (1+ (length (djot-parse doc))))
        (should (string-suffix-p (djot-test--render-rest doc n) full))))))

(ert-deftest djot-test-handoff-footnote-close-p ()
  "Strip a sole trailing `</p>\\n' on Pull handoff inside a footnote."
  (let* ((doc "Hi[^a]\n\n[^a]: note\n")
         (backlink "<a href=\"#fnref1\" role=\"doc-backlink\">\u21a9\ufe0e</a>")
         (expected (concat backlink "</p>\n</li>\n</ol>\n</section>\n")))
    (should (equal (djot-test--render-rest doc 8) expected))
    ;; Multi-piece exact 5-char \"</p>\\n\" with empty remainder also strips.
    (should (equal (apply #'concat
                          (nreverse (djot--push-note-end 1 '("\n" "</p>"))))
                   (concat backlink "</p>\n</li>\n")))))

(ert-deftest djot-test-public-entry-points ()
  "Check the arity and interactive status of each documented entry point."
  (dolist (entry '((djot-parser-create 1 1)
                   (djot-parser-next 1 1)
                   (djot-parse 1 1)
                   (djot-render-html 1 2)
                   (djot-export-html 1 2)
                   (djot-render-region 2 3 t)
                   (djot-render-buffer 0 1 t) (djot-export 0 2 t)
                   (djot-render-file 1 3 t) (djot-export-file 1 3 t)
                   (djot-incremental-mode 0 1 t)
                   (djot-buffer-events 0 0)
                   (djot-block-at-point 0 0)
                   (djot-source-path-at-point 0 0)))
    (let ((fn (car entry)))
      (should (equal (func-arity fn) (cons (nth 1 entry) (nth 2 entry))))
      (if (nth 3 entry)
          (should (commandp fn))
        (should-not (commandp fn))))))

(ert-deftest djot-test-empty-stream ()
  "Eventless input and repeated reads at EOF produce empty fragments."
  (dolist (source '("" " \t\n" "[r]: /unused" "^ orphan"))
    (let ((p (djot-parser-create source)))
      (should-not (djot-parse source))
      (should (equal (djot-render-html source) ""))
      (dotimes (_ 2)
        (should-not (djot-parser-next p))
        (should (equal (djot-render-html p) "")))))
  (should (equal (djot-render-html nil) "")))

(ert-deftest djot-test-reusable-events ()
  "Rendering a list twice must not change its structure or metadata."
  (let* ((text "[x](u){.a} & `<b>raw</b>`{=html} <x>")
         (events (djot-parse text))
         (saved (copy-tree events t))
         (html (concat "<p><a href=\"u\" class=\"a\">x</a> &amp; "
                       "<b>raw</b> &lt;x&gt;</p>\n")))
    (dotimes (_ 2)
      (should (equal (djot-render-html events) html))
      (should (equal events saved)))
    (should (equal (djot-render-html text) html))))

(ert-deftest djot-test-narrowed-api ()
  "Use absolute positions and only accessible definitions, cached or not."
  (skip-unless (not (get-buffer "*djot-html*")))
  (with-temp-buffer
    (insert "[r]: /outside\n\n中[x][r]\n\nAfter")
    (let* ((beg (progn (goto-char (point-min)) (search-forward "\n\n")))
           (end (1+ (line-end-position)))
           (range (list :type 'paragraph :beg beg :end end))
           (expected "<p>中<a>x</a></p>\n")
           preview)
      (unwind-protect
          (dolist (mode '(-1 1))
            (djot-incremental-mode mode)
            (goto-char beg)
            (let ((snapshot (djot-buffer-events)))
              (should (string-search "/outside" (djot-render-html snapshot)))
              (setq preview (djot-render-region beg end))
              (should (equal (with-current-buffer preview (buffer-string))
                             expected))
              (save-restriction
                (narrow-to-region beg end)
                (should (equal (djot-block-at-point) range))
                (goto-char (1- end))
                (should (equal (djot-block-at-point) range))
                (goto-char end)
                (should-not (djot-block-at-point))
                (should (equal (djot-render-html (djot-buffer-events))
                               expected))
                (should (eq preview (djot-render-buffer)))
                (should (equal (with-current-buffer preview (buffer-string))
                               expected))
                (should (equal (list (point-min) (point-max) (point))
                               (list beg end end))))
              (should (equal snapshot (djot-buffer-events)))
              (djot-incremental-mode -1)
              (should-not djot-incremental-mode)
              (should (equal snapshot (djot-parse (buffer-string))))))
        (when (buffer-live-p preview) (kill-buffer preview))))))

(ert-deftest djot-test-render-file-names ()
  "Keep relative names and use only the last extension for default output."
  (let* ((dir (make-temp-file "djot-path-" t))
         (default-directory (file-name-as-directory dir)))
    (unwind-protect
        (dolist (case '(("draft" nil "draft.html")
                        ("draft.en.dj" nil "draft.en.html")
                        ("page.dj" "custom.htm" "custom.htm")))
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file (car case) (insert "世界 & x")))
          (should (equal (djot-render-file (car case) (cadr case))
                         (nth 2 case)))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally (nth 2 case))
            (should (equal (buffer-string)
                           (encode-coding-string
                            "<p>世界 &amp; x</p>\n" 'utf-8-unix)))))
      (delete-directory dir t))))

(ert-deftest djot-test-preview-protected-buffers ()
  "Allow read-only input, but never erase the source or a locked preview."
  (skip-unless (not (get-buffer "*djot-html*")))
  (let ((buf (get-buffer-create "*djot-html*")))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (insert "old preview")
            (should-error (djot-render-buffer) :type 'user-error)
            (should (equal (buffer-string) "old preview"))
            (setq buffer-read-only t))
          (with-temp-buffer
            (insert "prefix *ok* suffix")
            (narrow-to-region 8 12)
            (goto-char 10)
            (setq buffer-read-only t)
            (should-error (djot-render-buffer) :type 'buffer-read-only)
            (should-error (djot-render-region 1 12) :type 'args-out-of-range)
            (with-current-buffer buf
              (should (equal (buffer-string) "old preview"))
              (setq buffer-read-only nil)
              (setq buffer-file-name (expand-file-name "preview.html")))
            (should-error (djot-render-buffer) :type 'user-error)
            (with-current-buffer buf
              (setq buffer-file-name nil)
              (should (equal (buffer-string) "old preview")))
            (should (eq (djot-render-buffer) buf))
            (should (equal (with-current-buffer buf (buffer-string))
                           "<p><strong>ok</strong></p>\n"))
            (should buffer-read-only)
            (should (equal (list (point-min) (point-max) (point)) '(8 12 10)))
            (widen)
            (should (equal (buffer-string) "prefix *ok* suffix"))))
      (with-current-buffer buf (setq buffer-file-name nil))
      (kill-buffer buf))))

(ert-deftest djot-test-preview-display-abort ()
  "Keep the previous preview if display quits after rendering succeeds."
  (skip-unless (not (get-buffer "*djot-html*")))
  (let* ((buf (get-buffer-create "*djot-html*"))
         (display-buffer-alist
          '(("\\`\\*djot-html\\*\\'" (djot-test--interrupt-display)))))
    (unwind-protect
        (dolist (undo '(nil t))
          (with-current-buffer buf
            (erase-buffer)
            (insert "old preview")
            (narrow-to-region 2 7)
            (goto-char 4)
            (set-buffer-modified-p nil)
            (setq buffer-undo-list undo))
          (with-temp-buffer
            (insert "new")
            (should (eq 'quit (condition-case nil (djot-render-buffer)
                                (quit 'quit)))))
          (with-current-buffer buf
            (should (eq undo buffer-undo-list))
            (should-not (buffer-modified-p))
            (should (equal (list (point-min) (point-max) (point)) '(2 7 4)))
            (widen)
            (should (equal (buffer-string) "old preview"))))
      (kill-buffer buf))))

(defun djot-test--interrupt-display (_buffer _alist)
  "Simulate C-g during preview display."
  (signal 'quit nil))

(ert-deftest djot-test-render-file-protected-paths ()
  "Preserve the source, previous output and directory on invalid paths."
  (let* ((dir (make-temp-file "djot-path-" t))
         (default-directory (file-name-as-directory dir)))
    (unwind-protect
        (progn
          (with-temp-file "page.html" (insert "original"))
          (should-error (djot-render-file "missing.dj" "page.html")
                        :type 'file-error)
          (should-error (djot-render-file "page.html") :type 'user-error)
          (should-error (djot-render-file "page.html" "./page.html")
                        :type 'user-error)
          (with-temp-file "source.dj" (insert "new"))
          (unwind-protect
              (progn
                (set-file-modes "page.html" #o444)
                ;; A privileged test process may still have write access.
                (unless (file-writable-p "page.html")
                  (should-error (djot-render-file "source.dj" "page.html")
                                :type 'file-error)))
            (set-file-modes "page.html" #o600))
          (should-error (djot-render-file "page.html" default-directory)
                        :type 'file-error)
          (should-error (djot-render-file "page.html" "absent/out.html")
                        :type 'file-error)
          (should (equal (directory-files
                          dir nil directory-files-no-dot-files-regexp)
                         '("page.html" "source.dj")))
          (with-temp-buffer
            (insert-file-contents "page.html")
            (should (equal (buffer-string) "original"))))
      (delete-directory dir t))))

(ert-deftest djot-test-render-file-links ()
  "Protect a hard-linked input and keep a symlink to a distinct output."
  (let* ((dir (make-temp-file "djot-links-" t))
         (default-directory (file-name-as-directory dir)))
    (unwind-protect
        (progn
          (with-temp-file "in.dj" (insert "source"))
          (with-temp-file "out.html" (insert "old"))
          ;; Link creation can be unavailable on the test filesystem.
          (when (ignore-errors (add-name-to-file "in.dj" "alias.dj") t)
            (should-error (djot-render-file "in.dj" "alias.dj")
                          :type 'user-error)
            (should (file-equal-p "in.dj" "alias.dj")))
          (when (ignore-errors (make-symbolic-link "out.html" "link.html") t)
            (should (equal (djot-render-file "in.dj" "link.html") "link.html"))
            (should (file-symlink-p "link.html"))
            (with-temp-buffer
              (insert-file-contents "out.html")
              (should (equal (buffer-string) "<p>source</p>\n")))))
      (delete-directory dir t))))

(ert-deftest djot-test-render-file-interrupted-write ()
  "Simulate read, write and rename failures for an existing output."
  (let* ((dir (file-truename (make-temp-file "djot-write-" t)))
         (default-directory (file-name-as-directory dir))
         (dst (expand-file-name "out.html"))
         (handlers file-name-handler-alist)
         failure
         (handler
          (lambda (op &rest args)
            (let ((file-name-handler-alist handlers))
              (cond
               ((and (eq failure 'read) (eq op 'insert-file-contents))
                (setq failure nil)
                (signal 'file-error '("Cannot read input")))
               ((and (eq failure 'write) (eq op 'write-region))
                (setq failure nil)
                (write-region "partial" nil (nth 2 args) nil 'silent)
                (signal 'file-error '("Short write")))
               ((and (memq failure '(rename restore)) (eq op 'rename-file)
                     (equal (expand-file-name (nth 1 args)) dst))
                (when (eq failure 'rename) (setq failure nil))
                (signal 'file-error '("Rename failed")))
               (t (apply op args)))))))
    (unwind-protect
        (progn
          (with-temp-file "in.dj" (insert "new"))
          (with-temp-file dst (insert "old"))
          (dolist (stage '(read write rename))
            (setq failure stage)
            (let ((file-name-handler-alist
                   (cons (cons (regexp-quote default-directory) handler)
                         handlers)))
              (should-error (djot-render-file "in.dj" dst) :type 'file-error))
            (should-not failure)
            (with-temp-buffer
              (insert-file-contents dst)
              (should (equal (buffer-string) "old")))
            (should (equal (directory-files
                            dir nil directory-files-no-dot-files-regexp)
                           '("in.dj" "out.html"))))
          (should (equal (djot-render-file "in.dj" dst) dst))
          (with-temp-buffer
            (insert-file-contents dst)
            (should (equal (buffer-string) "<p>new</p>\n")))
          ;; Windows moves the old file aside first.  If neither rename
          ;; back to DST succeeds, the error must locate the original.
          (when (eq system-type 'windows-nt)
            (with-temp-file "in.dj" (insert "changed"))
            (setq failure 'restore)
            (let* ((file-name-handler-alist
                    (cons (cons (regexp-quote default-directory) handler)
                          handlers))
                   (err (should-error (djot-render-file "in.dj" dst)
                                      :type 'file-error))
                   (backup (nth 2 err)))
              (should (file-in-directory-p backup dir))
              (with-temp-buffer
                (insert-file-contents backup)
                (should (equal (buffer-string) "<p>new</p>\n"))))))
      (delete-directory dir t))))

;;;; Source paths

(defun djot-test--path-types (path)
  (mapcar (lambda (entry) (plist-get entry :type)) path))

(defun djot-test--path-markers (path)
  "Return the opening and closing source strings for each entry."
  (mapcar (lambda (entry)
            (mapcar (lambda (key)
                      (when-let* ((pair (plist-get entry key)))
                        (buffer-substring-no-properties (car pair) (cdr pair))))
                    '(:open :close)))
          path))

(ert-deftest djot-test-source-containers ()
  "Resolve repeated text, list indentation, quote markers and CRLF."
  (with-temp-buffer
    (insert "before\n\n::: box\r\n> - *中*\r\n"
            "> - [*中\r\n>   文🙂*](url)\r\n:::\n")
    (goto-char 1)
    (search-forward "文")
    (let ((pos (point)) (buffer-read-only t))
      (dolist (mode '(-1 1))
        (djot-incremental-mode mode)
        (let* ((path (djot-source-path-at-point)) (leaf (car (last path))))
          (should (= pos (point)))
          (should (equal (djot-test--path-types path)
                         '(div blockquote list list-item
                               paragraph link strong)))
          (should (equal (djot-test--path-markers path)
                         '(("::: box" ":::") (">" nil) (nil nil) ("-" nil)
                           (nil nil) ("[" "](url)") ("*" "*"))))
          (should (equal (buffer-substring (plist-get leaf :beg)
                                           (plist-get leaf :end))
                         "*中\r\n>   文🙂*"))))
      (search-forward "url")
      (should (eq (plist-get (car (last (djot-source-path-at-point))) :type)
                  'link))
      (should-not (text-property-not-all 1 (point-max) 'djot--origin nil)))))

(ert-deftest djot-test-source-chains ()
  "Keep optimized container chains and adjacent inline pairs distinct."
  (dolist (case '(("- - - **x**" (list list-item list list-item list
                                       list-item paragraph strong strong))
                  ("> > > x\n> > > y" (blockquote blockquote blockquote
                                                   paragraph))
                  ("- > - x" (list list-item blockquote list list-item
                                   paragraph))
                  ("- [x] *word*" (list list-item))
                  ("[^n]: *x*" (footnote-definition paragraph strong))
                  (": *x*\n\n  body" (list list-item term strong))
                  ("::: note\n~~~\nx\n~~~\n:::" (div code-block))))
    (with-temp-buffer
      (insert (car case))
      (goto-char 1)
      (search-forward "x")
      (backward-char)
      (should (equal (djot-test--path-types (djot-source-path-at-point))
                     (cadr case))))))

(ert-deftest djot-test-source-inline-markers ()
  "Use confirmed pair boundaries, including suffixes and unclosed code."
  (dolist (case '(("x {+word+}" insert "{+" "+}")
                  ("x _word_{.a}" emphasis "_" "_{.a}")
                  ("x ![word](pic)" image "![" "](pic)")
                  ("x [word]{.s}" span "[" "]{.s}")
                  ("x [a *b* word][]" link "[" "][]")
                  ("x [^word]" footnote-ref "[^" "]")
                  ("x ``word``" code "``" "``")
                  ("x `word`{=fmt}" raw-inline "`" "`{=fmt}")
                  ("x `word" code "`" nil)
                  ("x $`word`" inline-math "$`" "`")
                  ("x $$`word`" display-math "$$`" "`")
                  ("x <https://word.org>" link "<" ">")
                  ("x :word:" symbol ":" ":")))
    (with-temp-buffer
      (insert (car case))
      (goto-char 1)
      (search-forward "wor")
      (let ((path (djot-source-path-at-point)))
        (should (equal (djot-test--path-types path)
                       (list 'paragraph (cadr case))))
        (should (equal (cadr (djot-test--path-markers path)) (cddr case))))))
  (with-temp-buffer
    (insert "\\*word* `*word*` *word*.")
    (goto-char 1)
    (dolist (expected '((paragraph) (paragraph code) (paragraph strong)))
      (search-forward "word")
      (should (equal expected
                     (djot-test--path-types (djot-source-path-at-point)))))
    (forward-char)
    (should (equal (djot-test--path-types (djot-source-path-at-point))
                   '(paragraph)))))

(ert-deftest djot-test-source-table ()
  "Map escaped pipes to physical columns and restore caption source order."
  (with-temp-buffer
    (insert "| a\\|*字* | *字* |\n|-|-|\n|x|y|\n\n^ *字*\n")
    (djot-incremental-mode 1)
    (goto-char 1)
    (dolist (middle '((table-row table-cell) (table-row table-cell) (caption)))
      (search-forward "字")
      (let ((path (djot-source-path-at-point)))
        (should (equal (djot-test--path-types path)
                       (append '(table) middle '(strong))))
        (should (= (plist-get (car (last path)) :beg) (- (point) 2)))))
    (beginning-of-line)
    (should (equal (djot-test--path-markers (djot-source-path-at-point))
                   '((nil nil) ("^" nil))))))

(ert-deftest djot-test-source-bounds ()
  "Return absolute half-open positions without leaking across narrowing."
  (with-temp-buffer
    (insert "{#id}\n## *标题*\n\nmore")
    (djot-incremental-mode 1)
    (goto-char 1)
    (let ((path (djot-source-path-at-point)))
      (should (equal (djot-test--path-types path) '(heading attributes)))
      (should (equal (plist-get (car path) :open) '(7 . 9))))
    (search-forward "标")
    (let ((pos (point)))
      (save-restriction
        (narrow-to-region (- pos 2) (+ pos 2))
        (let ((path (djot-source-path-at-point)))
          (should (equal (djot-test--path-types path) '(paragraph strong)))
          (should (= (plist-get (cadr path) :beg) (point-min)))
          (should (= (plist-get (cadr path) :end) (point-max))))
        (goto-char (point-max))
        (should-not (djot-source-path-at-point)))
      (goto-char pos)
      (should (equal (djot-test--path-types (djot-source-path-at-point))
                     '(heading strong))))
    (search-forward "\n")
    (should-not (djot-source-path-at-point))
    (goto-char (point-max))
    (should-not (djot-source-path-at-point))))

(ert-deftest djot-test-source-cache ()
  "Reuse only unchanged blocks, even across edits with zero net shift."
  (with-temp-buffer
    (insert "first\n\ntext *word*\n")
    (djot-incremental-mode 1)
    (goto-char 1)
    (djot-block-at-point)
    (should-not (djot-t--paths))
    (search-forward "word")
    (let* ((before (djot-source-path-at-point))
           (block (aref (djot-t--blocks) 1))
           (index (gethash block (djot-t--paths))))
      (should index)
      (should (= 1 (hash-table-count (djot-t--paths))))
      (goto-char 2)
      (insert "中")
      (search-forward "word")
      (let ((after (djot-source-path-at-point)))
        (should (eq index (gethash block (djot-t--paths))))
        (should (= 13 (plist-get (cadr before) :beg)))
        (should (= 14 (plist-get (cadr after) :beg)))
        (setcar (plist-get (cadr after) :open) 0)
        (should (= 14 (car (plist-get (cadr (djot-source-path-at-point))
                                     :open)))))
      (subst-char-in-region 14 15 ?* ?!)
      (should (equal (djot-test--path-types (djot-source-path-at-point))
                     '(paragraph)))
      (should-not (eq index (gethash block (djot-t--paths)))))
    (djot-incremental-mode -1)
    (should-not (djot-t--paths))))

(ert-deftest djot-test-source-deep ()
  "Follow interval parents iteratively even in long delimiter runs."
  (with-temp-buffer
    (insert "p " (make-string 512 ?_) "x" (make-string 512 ?_))
    (goto-char 515)
    (let ((max-lisp-eval-depth 160))
      (should (= 513 (length (djot-source-path-at-point)))))))

(defun djot-test--check-item-paths (block)
  "Compare every position with the unsplit list, including separators."
  (let* ((beg (plist-get block :beg)) (end (plist-get block :end))
         (whole (djot--source-index beg end 'list)))
    (save-excursion
      (goto-char beg)
      (while (< (point) end)
        (unless (and (equal block (djot-block-at-point))
                     (equal (djot--source-path block whole)
                            (djot-source-path-at-point)))
          (error "List path differs from unsplit source at %d" (point)))
        (forward-char)))
    whole))

(defun djot-test--source-check (source)
  "Compare recording with ordinary parsing and check every indexed block."
  (let* ((events (djot-parse source))
         (html (djot-render-html source))
         (obs (djot--make-observer (lambda (&rest _)) (lambda (&rest _))
                                   (lambda (&rest _)) (lambda (&rest _))))
         (p1 (djot--make-parser source nil obs))
         (p2 (djot--make-parser source nil obs))
         recorded ev)
    (while (setq ev (djot-parser-next p1)) (push ev recorded))
    (unless (and (equal events (nreverse recorded))
                 (equal html (djot-render-html p2)))
      (error "Recording changed events or HTML"))
    (with-temp-buffer
      (insert source)
      (djot-incremental-mode 1)
      (djot-block-at-point)
      (dotimes (i (length (djot-t--blocks)))
        (let* ((key (aref (djot-t--blocks) i))
               (size (- (aref key 1) (aref key 0))))
          (goto-char (aref key 0))
          (djot-source-path-at-point)
          (let ((data (if (djot--block-items key)
                          (djot-test--check-item-paths (djot-block-at-point))
                        (gethash key (djot-t--paths)))))
            (unless (car data) (error "No source root for %S" key))
            (dolist (row (cons (car data) (append (cdr data) nil)))
              (pcase-let ((`[,a ,z ,_ ,open ,close ,parent] row))
                (unless (and (<= 0 a (or open a) (or close z) z size)
                             (< a z)
                             (or (not parent)
                                 (<= z (aref (aref (cdr data) parent) 1))))
                  (error "Invalid source row %S in %S" row key)))))))
      (unless (and (equal-including-properties events (djot-buffer-events))
                   (equal-including-properties source (buffer-string)))
        (error "Source positions leaked into the buffer or snapshot"))
      (length (djot-t--blocks)))))

(ert-deftest djot-test-source-output ()
  "Exercise recording with prescan, repeated events and forward references."
  (dolist (text '("" "\n" "a *b* *b* [x][r]\n\n[r]: /u"
                  "# A *title*\n\n> - *bold*\n>   _next_"
                  "see [^n]\n\n[^n]: [x](url)" "![a *b*][]"
                  "~~~\n[not](url)\n~~~\n" "x \\* :name: ... -- 'a'"
                  "|a\\|b|*z*|\n|-|-|\n\n^ caption"))
    (djot-test--source-check text)))

(defun djot-test-source-batch ()
  "Check source paths for a JSON array of documents and the pinned guides."
  (let* ((gc-cons-threshold (* 64 1024 1024))
         (coding-system-for-read 'utf-8-unix)
         (docs (with-temp-buffer
                 (insert-file-contents (pop command-line-args-left))
                 (json-parse-buffer :array-type 'list)))
         (blocks 0) (number 0))
    (dolist (file (directory-files "spec/djot/doc" t "\\.md\\'"))
      (push (with-temp-buffer (insert-file-contents file) (buffer-string))
            docs))
    (dolist (source docs)
      (setq number (1+ number))
      (condition-case err
          (setq blocks (+ blocks (djot-test--source-check source)))
        (error (error "Source check %d: %S" number err))))
    (message "Checked %d source blocks in %d documents" blocks number)))

;;;; Source invalidation after edits

(defun djot-test--source-state ()
  "Read every path, including separators and the end of the buffer."
  (save-excursion
    (let ((paths (make-vector (1+ (buffer-size)) nil)))
      (dotimes (i (length paths))
        (goto-char (1+ i))
        (aset paths i (djot-source-path-at-point)))
      (cons (djot-buffer-events) paths))))

(defun djot-test--same-bound-p (old new shift damage delta)
  "Compare a boundary before and after edits at a point shifted by SHIFT.
For a container spanning DAMAGE, check each endpoint on its own side.
Between coalesced edits the total DELTA cannot predict a partial shift.
The independent full parse checks the exact coordinates there."
  (cond ((not damage) (= (+ old shift) new))
        ((< old (car damage)) (= old new))
        ((> (+ old delta) (cdr damage)) (= (+ old delta) new))
        (t (<= (car damage) new (cdr damage)))))

(defun djot-test--check-shifted-path (before after shift damage delta)
  "Compare all bounds in BEFORE and AFTER outside a repaint interval."
  (unless (= (length before) (length after))
    (error "Changed path outside invalidation: %S -> %S" before after))
  (while before
    (let* ((old (pop before)) (new (pop after))
           (span (and (memq (plist-get new :type)
                            '(list list-item definition blockquote))
                      (< (plist-get new :beg) (cdr damage))
                      (> (plist-get new :end) (car damage))
                      damage)))
      (unless (eq (plist-get old :type) (plist-get new :type))
        (error "Changed type outside invalidation: %S -> %S" old new))
      (dolist (key '(:beg :end))
        (unless (djot-test--same-bound-p
                 (plist-get old key) (plist-get new key) shift span delta)
          (error "Changed %s outside invalidation: %S -> %S" key old new)))
      (dolist (key '(:open :close))
        (let ((a (plist-get old key)) (b (plist-get new key)))
          (unless (or (not (or a b))
                      (and a b
                           (djot-test--same-bound-p (car a) (car b)
                                                    shift span delta)
                           (djot-test--same-bound-p (cdr a) (cdr b)
                                                    shift span delta)))
            (error "Changed %s outside invalidation: %S -> %S" key a b)))))))

(defun djot-test--source-edit (action)
  "Run ACTION and check the new state against a separate full parse.
Every character left outside the reported interval must retain its text
and complete source path, allowing for the shift of the suffix."
  (let* ((text (buffer-string))
         (before (djot-test--source-state))
         (saved (copy-tree before t)))
    (funcall action)
    ;; An unrelated query is allowed to refresh before the consumer reads.
    (let* ((after (djot-test--source-state))
           (damage (djot--edit-take-damage))
           (now (buffer-string))
           (delta (- (length now) (length text)))
           (fresh (with-temp-buffer
                    (insert now)
                    (djot-incremental-mode 1)
                    (djot-test--source-state))))
      (unless (and (equal (car after) (djot-parse now)) (equal after fresh))
        (error "Incremental result differs for %S -> %S" text now))
      (unless (equal before saved) (error "Changed a previous snapshot"))
      (unless (and damage (<= 1 (car damage) (cdr damage) (point-max))
                   (not (djot--edit-take-damage)))
        (error "Invalid or repeated repaint interval %S" damage))
      (dotimes (i (length now))
        (unless (<= (car damage) (1+ i) (1- (cdr damage)))
          (let* ((shift (if (< i (1- (car damage))) 0 delta))
                 (j (- i shift)))
            (unless (= (aref text j) (aref now i))
              (error "Changed text outside %S at %d" damage (1+ i)))
            (djot-test--check-shifted-path
             (aref (cdr before) j) (aref (cdr after) i) shift damage delta))))
      damage)))

(ert-deftest djot-test-source-local-damage ()
  "A closing delimiter affects earlier text but not adjacent paragraphs."
  (with-temp-buffer
    (insert "before\n\np *word*\n\nafter")
    (djot-incremental-mode 1)
    (should (equal (djot--edit-take-damage) (cons 1 (point-max))))
    (should-not (djot--edit-take-damage))
    (goto-char 9)
    (search-forward "word")
    (should (equal (djot-test--source-edit (lambda () (delete-char 1)))
                   '(9 . 17)))
    (should (equal (djot-test--source-edit (lambda () (insert "*")))
                   '(9 . 18)))
    (should (equal (djot-test--source-edit
                    (lambda () (subst-char-in-region 11 12 ?* ?!)))
                   '(9 . 18)))))

(ert-deftest djot-test-source-structural-damage ()
  "Invalidate the old extent on splits, joins and changes to code fences."
  (dolist (body '("a *one two*" "~~~\na\n~~~\n\n# Heading\n\n*word*"
                  "p\n\n~~~\n*text*\n~~~\n\n# After"))
    (with-temp-buffer
      (insert "before\n\n" body "\n\nend")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 9)
      (cond
       ((string-prefix-p "a " body)
        (search-forward "one")
        (let ((region (djot-test--source-edit (lambda () (insert "\n\n")))))
          (should (<= 7 (car region) 9))
          (should (<= (- (point-max) 5) (cdr region) (- (point-max) 3))))
        (djot-test--source-edit (lambda () (delete-char -2))))
       (t
        (search-forward "~~~\n")
        (when (string-prefix-p "~~~" body) (search-forward "a\n"))
        (let ((region (djot-test--source-edit (lambda () (insert "~\n")))))
          (should (> (car region) 1)))
        (djot-test--source-edit (lambda () (delete-char -2)))
        (search-forward "~~~")
        (let ((region (djot-test--source-edit (lambda () (delete-char -1)))))
          (should (> (car region) 1))
          (should (= (cdr region) (point-max))))
        (should (= (cdr (djot-test--source-edit (lambda () (insert "~"))))
                   (point-max))))))))

(ert-deftest djot-test-source-pending-damage ()
  "Coalesce disjoint changes and keep pending work past preview and narrowing."
  (with-temp-buffer
    (insert "intro\n\nfirst\n\nmiddle\n\nlast\n\nend")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (let ((region
           (djot-test--source-edit
            (lambda ()
              (goto-char 1)
              (search-forward "last")
              (insert "🙂")
              (djot-buffer-events)
              (goto-char 8)
              (insert "中")
              (save-restriction
                (narrow-to-region 1 6)
                (should (equal (djot--edit-take-damage) '(1 . 6))))
              (search-forward "middle")
              (insert "\n\n# New")
              (djot-block-at-point)
              (insert " text")))))
      (should (> (car region) 1))
      (should (< (cdr region) (point-max))))
    (let ((inhibit-modification-hooks t)) (insert "?"))
    (should (equal (djot--edit-take-damage) (cons 1 (point-max))))
    (djot-incremental-mode -1)
    (should-not (djot-t--damage))))

(ert-deftest djot-test-source-damage-first-reader ()
  "Consume a batch before any path query, then recheck the affected text."
  (with-temp-buffer
    (insert "lead\n\n~~~\nx\n~~~\n\n# B\n\nend")
    (djot-incremental-mode 1)
    (djot-buffer-events)
    (should-not (djot-t--damage))
    (djot--edit-take-damage)
    (goto-char 1)
    (search-forward "x\n~~~")
    (let ((old (djot-t--ctx)))
      (delete-char -1)
      (should (eq old (djot-t--ctx)))
      (should (equal (djot--edit-take-damage) (cons 6 (point-max))))
      (should-not (eq old (djot-t--ctx))))
    (save-excursion
      (search-forward "#")
      (should (eq (plist-get (djot-block-at-point) :type) 'code-block)))
    (insert "~")
    (should (equal (djot--edit-take-damage) (cons 6 (point-max))))
    (search-forward "#")
    (should (eq (plist-get (djot-block-at-point) :type) 'heading))
    (should-not (djot--edit-take-damage))))

(defun djot-test--source-bursts (individual)
  "Check the same stream after INDIVIDUAL edits or at batch boundaries."
  (let* ((seed 1729) (total 0)
         (pick (lambda (limit)
                 (setq seed (% (* seed 48271) 2147483647))
                 (% seed limit)))
         (docs ["first\n\nL *xy*\n\n~~~\nabc\n~~~\n\nlast"
                "x\n\ny\n\nz\n\nq\n\ns\n\nt\n\nu\n\nv\n\nw"
                "[abc][x]\n\n[x]: /t\n\n# Head\n\nbody\n"
                "x\n\n|t|\n|-|\n|c|\n\n^ title\n\nend"
                "q\n\n# A\n\n- x\n- y\n\nend" ""])
         (pieces ["x" "*" "[" "]" "\n" " " "~~~\n" "\n\n"
                  "🙂" "## " "\r" "\t"])
         (edit
          (lambda ()
            (goto-char (1+ (funcall pick (point-max))))
            (if (and (not (eobp)) (< (funcall pick 10) 4))
                (delete-char (min (- (point-max) (point))
                                  (1+ (funcall pick 4))))
              (insert (aref pieces (funcall pick (length pieces)))))
            (setq total (1+ total))
            (pcase (funcall pick 4)
              (1 (djot-buffer-events))
              (2 (djot-source-path-at-point))))))
    (dotimes (trial 80)
      (with-temp-buffer
        (insert (aref docs (% trial (length docs))))
        (djot-incremental-mode 1)
        (djot--edit-take-damage)
        (dotimes (batch 35)
          (ert-info ((format "Trial %d batch %d seed %d" trial batch seed))
            (let ((count (1+ (funcall pick 5))))
              (if individual
                  (dotimes (_ count) (djot-test--source-edit edit))
                (djot-test--source-edit
                 (lambda () (dotimes (_ count) (funcall edit))))))))))
    (message "Checked %d source edits %s" total
             (if individual "individually" "in 2800 batches"))))

(defun djot-test-source-selections ()
  "Compare every nonempty case conversion with a fresh source index."
  (let ((edits 0) (local 0) (gc-cons-threshold (* 64 1024 1024))
        (prefix "lead\n\n"))
    (dolist (body '("A *Straße.* Z!" ": x\n\n  A Straße. text"
                    "| A Straße. |" "~~~\nx Straße.\n~~~"
                    "a.b.\n\nNext ß" "Hi.\n\n# Next *ß*"))
      (dolist (op '(upcase-region downcase-region capitalize-region))
        (dotimes (i (length body))
          (dotimes (j (- (length body) i))
            (with-temp-buffer
              (insert prefix body "\n\nlast *word*")
              (djot-incremental-mode 1)
              (djot--edit-take-damage)
              (let ((ctx (djot-t--ctx))
                    (beg (+ 1 (length prefix) i)))
                (djot-test--source-edit
                 (lambda () (funcall op beg (+ beg j 1))))
                (unless (equal (djot-render-html (buffer-string))
                               (djot-render-html (djot-buffer-events)))
                  (error "HTML differs for %s on %S at %d+%d" op body
                         i (1+ j)))
                (when (eq ctx (djot-t--ctx)) (setq local (1+ local)))
                (setq edits (1+ edits))))))))
    (princ (format "Checked %d selections, %d local\n" edits local))))

(defun djot-test-source-edits ()
  "Replay edits at all boundaries of representative Djot fragments."
  (let ((gc-cons-threshold (* 64 1024 1024)) (edits 0))
    (dolist (fragment '("a *中文* [x _y_](u) 🙂" "a *line\nnext*"
                        "x ``a`` and _b_" "> - *abc*\n>   d\n> - e"
                        "one\n\ntwo" "x\n\n# Head\n\nbody"
                        "~~~\nx\n~~~\n\n*after*" "::: note\n*abc*\n:::"
                        "|a|b|\n|-|-|\n|x|y|\n\n^ cap"
                        ": one\n\n  text *abc*\n\n: two\n\n  next"
                        ": t\n\n  a word\n  more\n\n  last\n\n: b\n\n  second"
                        "note[^n]\n\n[^n]: *body*" "end\r\n\r\np *x*"))
      (with-temp-buffer
        (insert "start\n\n" fragment "\n\ntail")
        (djot-incremental-mode 1)
        (djot--edit-take-damage)
        (dotimes (i (1+ (length fragment)))
          (goto-char (+ 8 i))
          (dolist (piece '("中" "*" "`" "\n" "\n\n" "~~~\n"))
            (djot-test--source-edit (lambda () (insert piece)))
            (djot-test--source-edit
             (lambda () (delete-char (- (length piece)))))
            (setq edits (+ edits 2)))
          (when (< i (length fragment))
            (let ((ch (char-after)))
              (djot-test--source-edit (lambda () (delete-char 1)))
              (djot-test--source-edit (lambda () (insert ch)))
              (setq edits (+ edits 2)))))))
    (message "Checked %d source path edits and repaint intervals" edits)
    (djot-test--source-bursts t)
    (djot-test--source-bursts nil)))

(ert-deftest djot-test-source-right-edge ()
  "Native slice maps trim trailing whitespace without extending markers."
  (let* ((raw "> - 中 文 *x y*  \t\r\n")
         (text (substring raw 4 16))
         (smap (djot--slice-map-create (list (cons 4 16)))))
    (should (integerp smap))
    (should (= 4 (djot--slice-map-pos smap 0)))
    (should (= 12 (djot--slice-map-pos smap 8)))
    (should (= 13 (djot--slice-map-end smap text (length text))))
    ;; Whitespace inside the slice must not extend an opening marker.
    (should (= 5 (djot--slice-map-end smap text 2)))
    (should (= 7 (djot--slice-map-end smap text 4)))))

(ert-deftest djot-test-source-trimmed-slices ()
  "Keep raw positions through multiple trims, joins and escaped pipes."
  (dolist (case '(("> - first few *x y*  \t\r\n" "*" "*")
                  ("## words before _x y_\t \n" "_" "_")
                  ("| a \\| b |  aa \\| *x y*   | end |\n" "*" "*")
                  ("| a | a *x y*\\|last |\n" "*" "*")
                  ("[a *x y*](url) \\\nnext\n" "*" "*")
                  ("[^n]: first words *x y*  \n" "*" "*")))
    (with-temp-buffer
      (insert (car case))
      (goto-char 1)
      (search-forward "x y")
      (let* ((leaf (car (last (djot-source-path-at-point))))
             (beg (- (point) 4)) (end (1+ (point))))
        (should (= (plist-get leaf :beg) beg))
        (should (= (plist-get leaf :end) end))
        (should (equal (car (djot-test--path-markers (list leaf)))
                       (cdr case)))))))

;;;; Local edits in definition lists

(ert-deftest djot-test-source-definition-items ()
  "Update one paragraph without changing the public list or sibling paths."
  (with-temp-buffer
    (let ((item ": same\n\n  First *word*\n  more words\n\n  Last words\n")
          (prefix "intro\n\n"))
      (insert prefix item "\n" item "\n" item "\nafter")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let* ((block (aref (djot-t--blocks) 1))
             (items (aref block 4))
             (ctx (djot-t--ctx)))
        (should (= (length items) 3))
        (dotimes (i 3)
          (goto-char 1)
          (search-forward "more " nil nil (1+ i))
          (let* ((first (save-excursion (search-backward "First")))
                 (other (aref items (% (1+ i) 3)))
                 (_ (djot-test--check-item-paths (djot-block-at-point)))
                 (data (gethash other (djot-t--paths)))
                 (region (djot-test--source-edit (lambda () (insert "中文")))))
            (should data)
            (should (eq data (gethash other (djot-t--paths))))
            (should (equal region (cons first (line-end-position))))
            (should (eq ctx (djot-t--ctx)))
            (should (equal (djot-block-at-point)
                           (list :type 'list :beg (1+ (length prefix))
                                 :end (- (point-max) 6))))
            (djot-test--check-item-paths (djot-block-at-point))))))))

(ert-deftest djot-test-source-definition-paragraph-damage ()
  "Use shifted paragraph bounds even when the enclosing item changes size."
  (with-temp-buffer
    (insert "before\n\n: topic\n\n  alpha text\n\n  middle *word*\n\n"
            "  final text   \n\nafter")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (goto-char 3)
    (djot-test--source-edit (lambda () (insert "abc")))
    (search-forward "final text")
    (let ((start (- (point) (length "final text"))))
      (should (equal (djot-test--source-edit (lambda () (insert " ")))
                     (cons start (line-end-position)))))
    (insert "中文")
    (search-backward "middle")
    (let ((start (point)))
      (search-forward "word*")
      (delete-char -1)
      (djot-buffer-events)
      (search-forward "final")
      (should (equal (djot--edit-take-damage)
                     (cons start (line-end-position))))
      (should-not (djot--edit-take-damage))
      (djot-test--check-item-paths (djot-block-at-point)))))

(ert-deftest djot-test-source-definition-damage-across-items ()
  "An item between two edits can move by only part of the total shift."
  (with-temp-buffer
    (insert ": one\n\n  first word\n\n  next line\n\n"
            ": two\n\n  more words\n\n  final end\n")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (goto-char 1)
    (let ((damage (djot-test--source-edit
                   (lambda ()
                     (search-forward "first ")
                     (insert "x")
                     (search-forward "more ")
                     (insert "x")))))
      (should (equal damage (cons (save-excursion (search-backward "first"))
                                  (line-end-position)))))))

(ert-deftest djot-test-source-definition-batch ()
  "Move two lists with pending edits in different and repeated items."
  (dolist (paths '(nil t))
    (with-temp-buffer
      (insert "intro\n\n: A\n\n  alpha beta\n\n: B\n\n  gamma delta\n\n"
              "break\n\n: C\n\n  hello world\n\n: D\n\n  another line")
      (djot-incremental-mode 1)
      (when paths (djot--edit-take-damage))
      (let ((src (buffer-string)) (old (djot-buffer-events))
            (ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward "world")
        (insert "!")
        (search-backward "delta")
        (insert "文")
        (search-backward "beta")
        (insert "a")
        (insert "b")
        (goto-char 3)
        (insert "new")
        (should (= (length (djot-t--dirty)) 4))
        (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
        (should (eq ctx (djot-t--ctx)))
        (should (equal old (djot-parse src)))
        (should (equal (djot-render-html (djot-buffer-events))
                       (djot-render-html (buffer-string))))
        (dolist (term '(": A" ": C"))
          (search-forward term)
          (djot-test--check-item-paths (djot-block-at-point)))))))

(ert-deftest djot-test-source-definition-fallback ()
  "Reject edits affecting structural boundaries or shared note order."
  (dolist (step '(("  target" 8 "target") ("other" 0 "\n\n: new\n\n  ")
                  ("target" 0 "\n\n  - nested") ("other" 0 "\n\n  ~~~\n")
                  ("other" 0 "[^n]") ("target" 6 "~~~")
                  ("other" 5 "\nnot indented")))
    (with-temp-buffer
      (insert ": A\n\n  first text\n\n: B\n\n  target other\n\n"
              ": C\n\n  third text\n\n[^n]: note")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let ((ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward (car step))
        (djot-test--source-edit
         (lambda ()
           (delete-char (- (nth 1 step)))
           (insert (nth 2 step))))
        (should-not (eq ctx (djot-t--ctx)))
        (should (equal (djot-render-html (djot-buffer-events))
                       (djot-render-html (buffer-string))))))))

(ert-deftest djot-test-source-definition-complex ()
  "Keep lazy text, nested blocks and shadowed note definitions intact."
  (dolist (doc '(": A\n\n  first line\nlazy text\n\n: B\n\n  ok text"
                 ": A\n\n  - first text\n  - end\n\n: B\n\n  ok text"
                 ": A\n\n  [^x]: text\n\n: B\n\n  [^x]: b\n\n: C\n\n  ok"
                 "{.special}\n: A\n\n  first text\n\n: B\n\n  ok text"))
    (with-temp-buffer
      (insert doc)
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 1)
      (search-forward "text")
      (let ((ctx (djot-t--ctx)))
        (djot-test--check-item-paths (djot-block-at-point))
        (djot-test--source-edit (lambda () (insert "x")))
        (should-not (eq ctx (djot-t--ctx)))))))

(ert-deftest djot-test-headings-cache-and-map-refresh ()
  "Reuse cached headings across unedited reads and self-refresh block maps."
  (with-temp-buffer
    (insert "# Intro\n\nBody.\n\n## Sub\n\nTail.\n")
    (djot-incremental-mode 1)
    ;; `djot--map-buffer-source-blocks' builds and refreshes cache on demand.
    (let (types)
      (djot--map-buffer-source-blocks
       (point-min) (point-max)
       (lambda (_base data)
         (when (car data) (push (djot--srow-type (car data)) types))))
      (should (equal (nreverse types) '(heading paragraph heading paragraph))))
    (let ((parses 0)
          (orig (symbol-function 'djot--edit-heading)))
      (cl-letf (((symbol-function 'djot--edit-heading)
                 (lambda (&rest args)
                   (setq parses (1+ parses))
                   (apply orig args))))
        (let ((h0 (djot--headings))
              (h1 (djot--headings t)))
          (should (= parses 2))
          (should (equal h0 '((1 1 "Intro") (2 17 "Sub"))))
          (should (equal h1 '((1 1 "Intro" 9) (2 17 "Sub" 24))))
          ;; Caller list mutation must not corrupt cached heading vector.
          (setcar (car h0) 99)
          (setcdr h0 nil)
          (ignore (nreverse h1))
          (should (equal (djot--headings) '((1 1 "Intro") (2 17 "Sub"))))
          (should (equal (djot--headings t)
                         '((1 1 "Intro" 9) (2 17 "Sub" 24))))
          (should (= parses 2)))
        ;; Local edit before second heading invalidates and shifts positions.
        (goto-char 10)
        (insert "More ")
        (let ((pt (point))
              bases)
          (djot--map-buffer-source-blocks
           20 (point-max)
           (lambda (base _data)
             (goto-char (point-max))
             (push base bases)))
          (should (= (point) pt))
          (should (equal (nreverse bases) '(10 22 30))))
        (should (equal (djot--headings t)
                       '((1 1 "Intro" 9) (2 22 "Sub" 29))))
        (should (= parses 4))
        (should (equal (djot--headings) '((1 1 "Intro") (2 22 "Sub"))))
        (should (= parses 4))
        ;; Local heading edit invalidates cached heading titles.
        (goto-char 28)
        (insert "topic")
        (should (equal (djot--headings) '((1 1 "Intro") (2 22 "Subtopic"))))
        (should (= parses 6)))))
  ;; Narrowed/widen matrix for `djot--map-buffer-source-blocks'.
  (dolist (inc '(nil t))
    (dolist (widen '(nil t))
      (with-temp-buffer
        (insert "# H1\n\nPara.\n\n## H2\n")
        (when inc (djot-incremental-mode 1))
        (narrow-to-region 7 (point-max))
        (goto-char 9)
        (insert "X")
        (let ((pt (point))
              got)
          (djot--map-buffer-source-blocks
           1 (point-max)
           (lambda (base data)
             (goto-char (point-min))
             (push (cons base (and (car data) (djot--srow-type (car data))))
                   got))
           widen)
          (should (= (point) pt))
          (should (equal (nreverse got)
                         (if widen
                             '((1 . heading) (7 . paragraph) (15 . heading))
                           '((7 . paragraph) (15 . heading)))))))))
  ;; Mixed multi-dirty refresh (heading auto-ID + paragraph + table path)
  ;; stays atomic on mid-batch `quit' and publishes cleanly on retry.
  (with-temp-buffer
    (insert "# Old\n\nBody.\n\n| a | b |\n| 1 | 2 |\n")
    (djot-incremental-mode 1)
    (let ((snap0 (copy-tree (djot-buffer-events))))
      (goto-char 3) (delete-char 3) (insert "New")
      (search-forward "Body") (insert "!")
      (search-forward "1") (backward-char 1) (delete-char 1) (insert "9")
      (backward-char 1)
      (let* ((cache djot--edit-cache)
             (chunks0 (copy-sequence (djot--cache-chunks cache)))
             (dirty0 (copy-sequence (djot--cache-dirty cache)))
             (orig (symbol-function 'djot--edit-reparse))
             (calls 0))
        (cl-letf (((symbol-function 'djot--edit-reparse)
                   (lambda (&rest args)
                     (setq calls (1+ calls))
                     (when (= calls 2) (signal 'quit nil))
                     (apply orig args))))
          (should (condition-case nil
                      (progn (djot-source-path-at-point) nil)
                    (quit t))))
        (should (equal (djot--cache-chunks cache) chunks0))
        (should (equal (djot--cache-dirty cache) dirty0))
        (let ((used (djot--ctx-used-ids (djot--cache-context cache))))
          (should (gethash "Old" used))
          (should-not (gethash "New" used)))
        (let ((path (djot-source-path-at-point)))
          (should (eq (plist-get (car path) :type) 'table))
          (should (eq (plist-get (car (last path)) :type) 'table-cell)))
        (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
        (should (equal snap0
                       (djot-parse
                        "# Old\n\nBody.\n\n| a | b |\n| 1 | 2 |\n")))))))

(ert-deftest djot-test-definition-prefix-slices ()
  "Preserve body offsets and relative indentation in later nested blocks."
  (dolist (prefix '("  " "\t " "    "))
    (let* ((plain "中 [link *x y*](u)  ")
           (first (concat ": term\r\n\r\n" prefix plain "\r\n\r\n"))
           (tail "  - outer\n    - inner\n\n  ~~~\n    text\n  ~~~\n")
           (doc (concat first tail)))
      (should (equal (djot-parse doc)
                     (djot-parse (concat ": term\n\n " plain "\n\n" tail))))
      (with-temp-buffer
        (insert doc)
        (goto-char 1)
        (search-forward "x y")
        (let ((path (djot-source-path-at-point)))
          (should (equal (djot-test--path-types path)
                         '(list list-item definition paragraph link strong)))
          (should (= (plist-get (car (last path)) :beg) (- (point) 4)))
          (should (equal (car (last (djot-test--path-markers path)))
                         '("*" "*"))))))))

(ert-deftest djot-test-edit-slice-continuations ()
  "Keep original positions when joining indented lines or escaped cells."
  (dolist (doc '("前 *word\r\n \t 中🙂文* end\r\n"
                 ": term\n\n  first *word\r\n    中🙂文* end\n"
                 "| a\\|b | *中🙂文* |\r\n|-----|-----|\r\n| x | y |\r\n"))
    (with-temp-buffer
      (insert doc)
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 1)
      (search-forward "中🙂")
      (djot-test--source-edit (lambda () (insert "新")))
      (let* ((leaf (car (last (djot-source-path-at-point))))
             (close (plist-get leaf :close)))
        (should (eq (plist-get leaf :type) 'strong))
        (should (= (car close) (1+ (point))))
        (should (equal (djot-render-html (djot-buffer-events))
                       (djot-render-html (buffer-string))))))))

;;;; On-demand source index eviction and recovery

(ert-deftest djot-test-edit-warm-positions ()
  "Evict edited blocks and rebuild accurate source paths on demand."
  (dolist (doc '("plain first\n  next *line\n\t  here* and _more_\n"
                 "plain first\n  next `open\t \n"
                 ": topic\n\n  plain first\n   next *line\n  here*\n\n  last\n"
                 ": topic\n\n  next word\n\n  last [a *b*](u)\n"
                 ": topic\n\n  first\n\n  next word   \n"))
    (with-temp-buffer
      (insert doc)
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let* ((old (djot-test--source-state))
             (saved (copy-tree old t)))
        (goto-char 1)
        (search-forward "next ")
        (dolist (step '(add delete))
          (if (eq step 'add)
              (progn (insert "中") (insert "*bold* "))
            (delete-char -8))
          (should (= 0 (hash-table-count (djot-t--paths))))
          (djot--edit-take-damage)
          (let ((text (buffer-string)))
            (should (equal-including-properties (djot-parse text)
                                                (djot-buffer-events)))
            (should (equal (djot-test--source-state)
                           (with-temp-buffer
                             (insert text)
                             (djot-incremental-mode 1)
                             (djot-test--source-state)))))
          (should (equal-including-properties old saved)))
        (should (equal (buffer-string) doc))))))

(ert-deftest djot-test-edit-position-demand ()
  "Keep cold and preview-only reads lazy, including after a warm edit."
  (with-temp-buffer
    (insert "first *word*\n\nlast _word_\n")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (goto-char 3)
    (insert "a")
    (djot--edit-take-damage)
    (should-not (djot-t--paths))
    (djot-source-path-at-point)
    (insert "b")
    (should (equal (djot-render-html (buffer-string))
                   (djot-render-html (djot-buffer-events))))
    (should (zerop (hash-table-count (djot-t--paths))))
    (djot-source-path-at-point)
    (insert "c")
    (search-forward "last")
    (djot-source-path-at-point)
    (should (= 1 (hash-table-count (djot-t--paths))))
    (should (gethash (aref (djot-t--blocks) 1) (djot-t--paths)))))

(ert-deftest djot-test-edit-position-retry ()
  "An interrupted source-index build leaves no partial entry on retry."
  (with-temp-buffer
    (insert ": topic\n\n  first *word*\n\n  last [a *b*](u)\n")
    (djot-incremental-mode 1)
    (goto-char 1)
    (search-forward "first ")
    (djot-source-path-at-point)
    (insert "_new_ ")
    (let ((fail (lambda (&rest _) (error "Interrupted"))))
      (unwind-protect
          (progn
            (advice-add 'djot--source-index :after fail)
            (should-error (djot-source-path-at-point)))
        (advice-remove 'djot--source-index fail)))
    (should (zerop (hash-table-count (djot-t--paths))))
    (djot-test--check-item-paths (djot-block-at-point))
    (should (equal (djot-parse (buffer-string)) (djot-buffer-events)))))

;;;; Local structural changes

(ert-deftest djot-test-paragraph-split-and-join ()
  "Repartition private groups without shifting unrelated public snapshots."
  (dolist (case '(("First line\nanother\n\nLast" "line" "line\n\nsplit")
                  ("First\n\nLast" "\n\n" "\n")
                  ("First\n\nLast" "\n\n" "")
                  ("a *oneTwo*\n\nlast" "Two" "\n\nTwo")))
    (with-temp-buffer
      (insert (car case))
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let ((ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward (nth 1 case))
        (djot-test--source-edit (lambda () (replace-match (nth 2 case) t t)))
        (should (eq ctx (djot-t--ctx)))))))

(ert-deftest djot-test-paragraph-repartition-offsets ()
  "Keep shifted blocks, list items and table rules valid after repartition."
  (with-temp-buffer
    (insert "intro text\n\n# Title\n\nfirst *oneTwo*\n\n"
            ": term\n\n  plain *body*\n\n| cell |\n\nlast text\n")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (let ((ctx (djot-t--ctx)))
      (goto-char 4)
      (djot-test--source-edit (lambda () (insert "文")))
      (search-forward "one")
      (dotimes (_ 3)
        (djot-test--source-edit (lambda () (insert "\n\n")))
        (djot-test--source-edit (lambda () (delete-char -2))))
      (search-forward "plain ")
      (djot-test--source-edit (lambda () (insert "new ")))
      (search-forward "cell")
      (djot-test--source-edit (lambda () (insert "x")))
      (should (eq ctx (djot-t--ctx)))
      (should (equal (djot-render-html (djot-buffer-events))
                     (djot-render-html (buffer-string)))))))

(ert-deftest djot-test-paragraph-split-undo ()
  "Undo a split and reject stale separator information after a second edit."
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "first second\n\nlast")
    (djot-incremental-mode 1)
    (let ((old (djot-buffer-events)) (ctx (djot-t--ctx)))
      (goto-char 7)
      (undo-boundary)
      (insert "\n\n")
      (undo-boundary)
      (djot-test--check-buffer-events)
      (undo 1)
      (should (equal old (djot-test--check-buffer-events)))
      (should (eq ctx (djot-t--ctx)))
      (goto-char 1)
      (search-forward "\n\n")
      (delete-char -1)
      (should (djot-t--span))
      (insert "\n# New\n")
      (djot-test--check-buffer-events)
      (should-not (eq ctx (djot-t--ctx)))
      (should-not (djot-t--span)))))

(ert-deftest djot-test-attributed-code-edit ()
  "Only the body can reuse a fence's language and attribute groups."
  (dolist (block '("{.lisp}\n```\n(+ 1 2)\n```"
                   "{}\n\n{.lisp}\n{#a key=\"v\"}\n~~~ elisp\n(+ 1 2)\n~~~"
                   "{.lisp}\r\n  ~~~ elisp\r\n  (+ 1 2)\r\n  ~~~"
                   "{.lisp}\n~~~ =html\n(+ 1 2)\n~~~"))
    (with-temp-buffer
      (insert "lead\n\n" block "\n\n# After\n")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let ((ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward "(+ 1")
        (djot-test--source-edit (lambda () (insert "2")))
        (should (eq ctx (djot-t--ctx)))
        (should (equal (djot-render-html (djot-buffer-events))
                       (djot-render-html (buffer-string))))
        (search-backward ".lisp")
        (forward-char 1)
        (djot-test--source-edit (lambda () (insert "new-")))
        (should-not (eq ctx (djot-t--ctx)))))))

(defun djot-test--interrupt-refresh (fn call)
  "Interrupt after CALL returns from FN, before publishing the replacement."
  (let* ((count 0)
         (stop (lambda (&rest _)
                 (when (= (setq count (1+ count)) call)
                   (throw 'interrupted t)))))
    (unwind-protect
        (progn
          (advice-add fn :after stop)
          (should (catch 'interrupted (djot-source-path-at-point) nil)))
      (advice-remove fn stop))))

(ert-deftest djot-test-paragraph-tail-steps ()
  "Keep block ends and every separator path exact through typing and undo."
  (dolist (tail '("" "\n" "\n\nnext *word*\n\n# Title\n"))
    (with-temp-buffer
      (insert "intro\n\ntext *here*\\" tail)
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 3)
      (djot-test--source-edit (lambda () (insert "字")))
      (search-forward "\\")
      (buffer-enable-undo)
      (let ((ctx (djot-t--ctx))
            (before (buffer-string)))
        (dolist (step '("\n" "\n" "新" "x"))
          (djot-test--source-edit (lambda () (insert step)))
          (should (eq ctx (djot-t--ctx)))
          (should (equal (djot-render-html (djot-buffer-events))
                         (djot-render-html (buffer-string)))))
        (undo-boundary)
        (djot-test--source-edit (lambda () (undo-only 1)))
        (should (equal before (buffer-string)))
        (should (eq ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward "\\")
        (djot-test--source-edit (lambda () (insert "\n\n新x")))
        (dotimes (_ 4)
          (djot-test--source-edit (lambda () (delete-char -1)))
          (should (eq ctx (djot-t--ctx))))
        (should (equal before (buffer-string)))))))

(ert-deftest djot-test-paragraph-tail-boundaries ()
  "Require an isolated suffix and ordinary prose before reusing the tail."
  (dolist (case '(("text\n\n" "# Title")
                  ("text\n\n" "body[^n]")
                  ("text\n\n" "  - list")
                  ("text\n\n" "[ref]: /target")
                  ("text\n\n" "~~~")
                  ("text\n\n\n" "* item")
                  ("- text\n\n" "inserted")
                  ("{.a}\ntext\n\n" "inserted")))
    (with-temp-buffer
      (insert (car case))
      (let ((pos (point)))
        (insert "\n\nnext *word*")
        (goto-char pos)
        (djot-incremental-mode 1)
        (djot--edit-take-damage)
        (let ((ctx (djot-t--ctx)))
          (djot-test--source-edit (lambda () (insert (cadr case))))
          (should-not (eq ctx (djot-t--ctx))))))))

(ert-deftest djot-test-incremental-b2-local-accuracy ()
  "Keep non-interrupting lines and strong paragraphs local with B2 reparse."
  (dolist (case '(("Opening\n\nBody\nline\n\nEnd" "line" "[r]: /new")
                  ("Opening\n\nBody\nline\n\nEnd" "line" "# literal")
                  ("text\n\n\n\n\nnext *word*" "\n\n\n" "\n\n\n*new*")))
    (with-temp-buffer
      (insert (nth 0 case))
      (djot-incremental-mode 1)
      (let* ((before (buffer-string))
             (snap (djot-buffer-events))
             (ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward (nth 1 case))
        (replace-match (nth 2 case) t t)
        (djot-test--check-buffer-events)
        (should (eq ctx (djot-t--ctx)))
        (should (equal snap (djot-parse before)))))))

(ert-deftest djot-test-paragraph-tail-retry ()
  "A retry after trimming LFs must not shift the suffix a second time."
  (with-temp-buffer
    (insert "before\n\ntext\n\nlast *word*\n")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (goto-char 1)
    (search-forward "text")
    (let ((ctx (djot-t--ctx)))
      (djot-test--source-edit
       (lambda ()
         (insert "\n\n")
         (djot-test--interrupt-refresh 'djot--edit-trim-tail 1)))
      (djot-test--source-edit (lambda () (insert "new")))
      (search-forward "last")
      (djot-test--source-edit (lambda () (insert " line")))
      (should (eq ctx (djot-t--ctx))))))

(ert-deftest djot-test-paragraph-repartition-retry ()
  "Retry interrupted splits and joins with both indexes still unpublished."
  (dolist (split '(t nil))
    (dolist (call '(1 2))
      (with-temp-buffer
        (insert "lead text\n\nword *one" (if split "" "\n\n")
                "Two*\n\n: term\n\n  last *word*\n")
        (djot-incremental-mode 1)
        (djot--edit-take-damage)
        (goto-char 4)
        (djot-test--source-edit (lambda () (insert "文")))
        (search-forward "one")
        (let ((ctx (djot-t--ctx)))
          (djot-test--source-edit
           (lambda ()
             (if split (insert "\n\n") (delete-char 2))
             (let ((ranges (djot-t--index)) (blocks (djot-t--blocks))
                   (paths (djot-t--paths))
                   (groups (copy-tree (djot-t--groups) t)))
               (djot-test--interrupt-refresh 'djot--edit-resize call)
               (should (eq ranges (djot-t--index)))
               (should (eq blocks (djot-t--blocks)))
               (should (eq paths (djot-t--paths)))
               (should (equal groups (djot-t--groups))))))
          (should (eq ctx (djot-t--ctx)))
          (should (equal (djot-render-html (djot-buffer-events))
                         (djot-render-html (buffer-string)))))))))

(ert-deftest djot-test-edit-refresh-retry ()
  "Retry a dirty batch or a rebuild after a nonlocal exit."
  (dolist (case '(1 2 rebuild))
    (with-temp-buffer
      (insert "first *one*\n\nthen *two*\n\n~~~\nbody\n~~~\n\n# Last\n")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 1)
      (let ((ctx (djot-t--ctx)))
        (djot-test--source-edit
         (lambda ()
           (if (eq case 'rebuild)
               (progn
                 (search-forward "body\n~~~")
                 (delete-char -1)
                 (djot-test--interrupt-refresh 'djot--edit-rebuilt-damage 1))
             (search-forward "one")
             (insert "中")
             (search-forward "two")
             (insert "!")
             (let ((groups (copy-tree (djot-t--groups) t)))
               (djot-test--interrupt-refresh 'djot--edit-reparse case)
               (should (equal groups (djot-t--groups)))
               (should (= 2 (length (djot-t--dirty))))))))
        (should (eq (eq ctx (djot-t--ctx)) (not (eq case 'rebuild))))))))

(ert-deftest djot-test-prose-span ()
  "Check deletion, replacement and reinsertion with shifted indexes."
  (dolist (case '(("a\n\nb\n\nc" "" t)
                  ("a\n\nb\n\nc\n\n" "" t)
                  ("a\n\nb\n\nc" "new\n\ntext" t)
                  ("b\n\nc" "more\n\nmiddle\n\nlast\n\nend" t)
                  ("b\n\nc" "first\n \nsecond\n\n\nthird" t)
                  ("b\n\nc" "foo\r\n\r\nbar" t)
                  ("b\n\nc" "one\n\n# Heading\n\ntwo" nil)
                  ("b\n\nc" "one\n\n[r]: /link\n\ntwo" nil)
                  ("b\n\nc" "one\n\n~~~\nbody\n~~~\n\ntwo" nil)
                  ("b\n\nc" "one\n\nnote[^n]\n\ntwo" nil)))
    (with-temp-buffer
      (insert "first *word*\n\na\n\nb\n\nc\n\nd\n\n"
              ": term\n\n  last *word*\n\n| cell |\n")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 3)
      (djot-test--source-edit (lambda () (insert "中")))
      (let ((ctx (djot-t--ctx)))
        (search-forward (car case))
        (let ((beg (match-beginning 0)) (end (point)))
          (djot-test--source-edit
           (lambda ()
             (delete-region beg end)
             (insert (cadr case)))))
        (should (eq (nth 2 case) (eq ctx (djot-t--ctx))))
        (search-forward "last")
        (djot-test--source-edit (lambda () (insert " updated")))
        (search-forward "cell")
        (djot-test--source-edit (lambda () (insert " text")))
        (should (equal (djot-render-html (buffer-string))
                       (djot-render-html (djot-buffer-events))))))))

(ert-deftest djot-test-prose-neighbors ()
  "Absorb two ordinary neighbors but never cross hidden dependencies."
  (dolist (next '("next *word*" "# Title" "[r]: /dest" "- list"))
    (with-temp-buffer
      (insert "text\n\n" next)
      (goto-char 6)
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let ((ctx (djot-t--ctx)))
        (djot-test--source-edit (lambda () (insert "inserted")))
        (should (eq (equal next "next *word*") (eq ctx (djot-t--ctx)))))))
  (dolist (middle '("# Title" "[r]: /dest" "~~~\nx\n~~~" "text[^n]"
                    "- item" "{.a}\nattached"))
    (with-temp-buffer
      (insert "start\n\n" middle "\n\nlast\n\nend\n\n[^n]: body")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (let ((ctx (djot-t--ctx)))
        (goto-char 1)
        (search-forward "la")
        (let ((end (point)))
          (djot-test--source-edit (lambda () (delete-region 4 end))))
        (should-not (eq ctx (djot-t--ctx)))))))

(ert-deftest djot-test-prose-span-retry ()
  "An interrupted replacement can retry without damaging the old suffix."
  (with-temp-buffer
    (insert "lead\n\nfirst\n\nmiddle\n\nlast\n\nnext")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (let ((ctx (djot-t--ctx)))
      (goto-char 1)
      (search-forward "last")
      (let ((end (point)))
        (djot-test--source-edit
         (lambda ()
           (delete-region 8 end)
           (insert "a\n\nb\n\nc\n\nd")
           (djot-test--interrupt-refresh 'djot--edit-resize 2))))
      (should (eq ctx (djot-t--ctx)))
      (goto-char 1)
      (search-forward "a\n\nb")
      (let ((end (point)))
        (djot-test--source-edit
         (lambda ()
           (delete-region 7 end)
           (goto-char (point-max))
           (insert "!"))))
      (should-not (eq ctx (djot-t--ctx))))))

(ert-deftest djot-test-prose-same-count ()
  "Keep vector partitions intact across length changes in either direction."
  (with-temp-buffer
    (insert "lead\n\n# T\n\nfirst\n\nsecond\n\nthird\n\n"
            "suffix *text*\n\n: topic\n\n  last *word*\n")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (let ((ctx (djot-t--ctx)) (ranges (djot-t--index))
          (blocks (djot-t--blocks)))
      (goto-char 3)
      (djot-test--source-edit (lambda () (insert "文")))
      (search-forward "second")
      (djot-test--source-edit (lambda () (insert " new")))
      (dolist (text '("long *first*\n\nnew second\n\nlast _line_"
                      "a\n\nb\n\nc" "first\n\nsecond\n\nthird"))
        (goto-char 1)
        (search-forward "# T\n\n")
        (let ((beg (point))
              (end (save-excursion
                     (search-forward "\n\nsuffix")
                     (match-beginning 0))))
          (djot-test--source-edit
           (lambda ()
             (delete-region beg end)
             (insert text)
             (djot-test--interrupt-refresh 'djot--edit-localize 2))))
        (should (eq ranges (djot-t--index)))
        (should (eq blocks (djot-t--blocks)))
        (search-forward "last ")
        (djot-test--source-edit (lambda () (insert "a ")))
        (should (eq ctx (djot-t--ctx)))))))

(ert-deftest djot-test-prose-document-edges ()
  "Remove complete paragraphs at either end, including a terminal LF."
  (dolist (tail '("" "\n"))
    (dolist (at-end '(nil t))
      (with-temp-buffer
        (insert "first\n\nmiddle\n\nlast" tail)
        (djot-incremental-mode 1)
        (djot--edit-take-damage)
        (let ((ctx (djot-t--ctx)))
          (djot-test--source-edit
           (lambda ()
             (if at-end (delete-region 8 (point-max))
               (delete-region 1 16))))
          (should (eq ctx (djot-t--ctx))))))))

(ert-deftest djot-test-prose-many ()
  "A long paste and one undo should keep the surrounding context."
  (with-temp-buffer
    (insert "start plain *one*\n\nend _two_")
    (goto-char 7)
    (buffer-enable-undo)
    (djot-incremental-mode 1)
    (let ((old (djot-buffer-events)) (ctx (djot-t--ctx)))
      (insert (apply #'concat (make-list 512 "body *word*\n\n")))
      (djot-test--check-buffer-events)
      (should (= 514 (length (djot-t--blocks))))
      (should (eq ctx (djot-t--ctx)))
      (undo-boundary)
      (undo-only 1)
      (should (equal (djot-test--check-buffer-events) old))
      (should (eq ctx (djot-t--ctx))))))

(defun djot-test-source-spans ()
  "Check seeded replacements across ordinary and context-sensitive blocks."
  (let ((seed 2456) (edits 0) (local 0) (gc-cons-threshold (* 64 1024 1024))
        (pieces ["" "" "X" "a\n\nb" "\n\n" "\n\nA\n\nB\n\nC" "\n" "\r\n"
                 "  " "\n\n# title" "\n\n- item" "\n\n[ref]: /x" "\n~~~\n"
                 "\n\nxxx[^r]" "a\n\n\nb" "\n \n" "\n\n中"]))
    (dolist (doc '("a *word*\n\nb _a_\n\nc [x](y)\n\nd\n\ne"
                   "a\n\nb\n\nc\n\n" "a\r\n\r\nb\r\n\r\nc\r\n\r\nz\r\n"
                   "a\n\n- x\n\nb\n\nc\n\nd" "a\n\nb\n\n# title\n\nc\n\nd"
                   "a\n\nc\n\n[ref]: /x\n\nb\n\nc"
                   "a\n\nbody[^r]\n\nb\n\nc\n\n[^r]: y"
                   "a\n\n: term\n\n  body\n\nb\n\nc"
                   "a\n\nb\n\nx\n\n~~~\nbody\n~~~\n\nc"))
      (dotimes (_ 1400)
        (with-temp-buffer
          (insert doc)
          (djot-incremental-mode 1)
          (djot--edit-take-damage)
          (let* ((ctx (djot-t--ctx))
                 (pick (lambda (n)
                         (setq seed (% (* 48271 seed) 2147483647))
                         (% seed n)))
                 (a (1+ (funcall pick (point-max))))
                 (b (1+ (funcall pick (point-max))))
                 (text (aref pieces (funcall pick (length pieces)))))
            (unless (and (= a b) (equal text ""))
              (goto-char (min a b))
              (djot-test--source-edit
               (lambda () (delete-region a b) (insert text)))
              (unless (equal (djot-render-html (buffer-string))
                             (djot-render-html (djot-buffer-events)))
                (error "HTML differs for %S at %d..%d with %S" doc a b text))
              (when (eq ctx (djot-t--ctx)) (setq local (1+ local)))
              (setq edits (1+ edits)))))))
    (princ (format "Checked %d replacements, %d local\n" edits local))))

(ert-deftest djot-test-container-edit ()
  "Reuse direct paragraphs while preserving markers and sibling paths."
  (dolist (doc '("- First item\n- Other *word* text.\n- Last item"
                 "- First item\n\n- Other *word* text.\n\n- Last item"
                 "- [x] First item\n- [ ] Other *word* text."
                 "1. First item\n2. Other *word* text."
                 "- First item\n\n  Other *word* text.\n\n  Last item"
                 "- Begin *one\n  Other word* text.\n- Last item"
                 "> Begin *one\n> Other word* text.\n>\n> Last item"
                 "> First item\n>\n> Other *word* text."
                 "{.foo}\nOther *word* text." "{}\nOther *word* text."))
    (with-temp-buffer
      (insert "before\n\n" doc "\n\nafter _unchanged_")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 1)
      (search-forward "Other ")
      (let* ((block (djot-block-at-point))
             (ctx (djot-t--ctx))
             (ranges (djot-t--index))
             (text "新 [x](u) ")
             (start (match-beginning 0)))
        (dolist (action (list (lambda () (insert text))
                              (lambda () (delete-char (- (length text))))))
          (let ((damage (djot-test--source-edit action)))
            (when (eq (plist-get block :type) 'list)
              (djot-test--check-item-paths (djot-block-at-point)))
            (should (<= (car damage) start (cdr damage))))
          (should (eq ranges (djot-t--index)))
          (should (eq ctx (djot-t--ctx)))
          (should (equal (djot-render-html (buffer-string))
                         (djot-render-html (djot-buffer-events)))))
        (should (equal block (djot-block-at-point)))))))

(ert-deftest djot-test-container-boundaries ()
  "Full reads still decide indentation, list tightness and lazy endings."
  (dolist (case '(("- First item\n- Last item" "item\n" "\n")
                  ("- First item\n  continuation" "item\n" "x")
                  ("- First item\n- Last item" "First " "\n  - ")
                  ("- First item\n- Last item" "First " "[^note]")
                  ("- First item\nlazy text" "lazy " "x")
                  ("- First item\n\n  - Nested text" "Nested " "x")
                  ("- First\n\n  ~~~\n  code here\n  ~~~" "code " "x")
                  ("> Other text\n> next" "text\n" "x")
                  ("> Other text\nlazy line" "Other " "x")
                  ("> > Other text" "Other " "x")
                  ("> ~~~\n> code here\n> ~~~" "code " "x")
                  ("{.attr}\nOther text" ".at" "x")
                  ("{.attr}\nOther text" "Other " "\n\n")))
    (with-temp-buffer
      (insert (car case) "\n\nafter")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 1)
      (search-forward (cadr case))
      (let ((ctx (djot-t--ctx)))
        (djot-test--source-edit (lambda () (insert (nth 2 case))))
        (should-not (eq ctx (djot-t--ctx)))))))

(ert-deftest djot-test-container-batch ()
  "Repeated edits across two items must shift the cached suffix once."
  (with-temp-buffer
    (insert "lead\n\n- First word\n- Second word\n- Third item\n\nlast")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (let* ((ctx (djot-t--ctx))
           (items (aref (aref (djot-t--blocks) 1) 4))
           (third (aref items 2)))
      (goto-char 1)
      (search-forward "Third ")
      (djot-source-path-at-point)
      (let ((saved (gethash third (djot-t--paths))))
        (should saved)
        (djot-test--source-edit
         (lambda ()
           (goto-char 1)
           (search-forward "First ")
           (insert "a")
           (insert "b")
           (search-forward "Second ")
           (insert "中")))
        (should (eq saved (gethash third (djot-t--paths))))
        (should (eq ctx (djot-t--ctx)))))))

(defun djot-test-source-containers ()
  "Replay insertions and deletions at container and paragraph boundaries."
  (let ((gc-cons-threshold (* 64 1024 1024)) (local 0) (edits 0))
    (dolist (doc '("- First *word*\n- Last _words_" "- A plain word\\  "
                   "- First *one\n  two*\n\n  More _words_\n- Last"
                   "- First\n\n- A word\n\n- Last\n" "- A\nlazy\n- B"
                   "- [x] Done task\n- [ ] Open issue\n"
                   "1. First one\n2. Last word\\  "
                   "- First\n\n  - Inner\n\n- Last\n"
                   "- First\n\n  ~~~\n  code\n  ~~~\n\n- Last\n"
                   "> A *word*\n> and _more_\n>\n> Last words"
                   "> A *word\n> continued* text\n> \n> Last\n"
                   "> A word\nlazy text\n> next" "> > Nested quote\n> end"
                   "> A word\n> ~~~\n> text\n> ~~~\n"
                   "> Quote\r\n> a *b*\r\n" "- Foo\r\n- Bar\r\n"
                   "{}\nA *word*" "{.a}\nAn *attr* word"
                   "{#x}\n{.b}\nFirst\nnext\n"
                   ": term\n\n  First *word*\n\n  Last words\n"))
      (dotimes (i (1+ (length doc)))
        (dolist (text '("x" "*" " " "\t" "\n" "\r\n" "\n\n" "[x] " "[^n]"
                        "~~~" "> " "- " "中" "\\" ""))
          (when (or (< i (length doc)) (not (equal text "")))
            (with-temp-buffer
              (insert doc)
              (djot-incremental-mode 1)
              (djot--edit-take-damage)
              (goto-char (1+ i))
              (let ((ctx (djot-t--ctx)))
                (djot-test--source-edit
                 (lambda ()
                   (if (equal text "") (delete-char 1) (insert text))))
                (when (eq ctx (djot-t--ctx)) (setq local (1+ local)))
                (setq edits (1+ edits))
                (unless (equal (djot-render-html (buffer-string))
                               (djot-render-html (djot-buffer-events)))
                  (error "HTML differs for %S + %S at %d" doc text i))
                (let ((block (djot-block-at-point)))
                  (when (eq (plist-get block :type) 'list)
                    (djot-test--check-item-paths block)))))))))
    (princ (format "Checked %d container edits, %d local\n" edits local))))

(ert-deftest djot-test-note-first-use-edits ()
  "Reuse queued items only when local first occurrences remain in order."
  (dolist (case '(("A[^a] then B[^b]" "B[^b]" "B[^b] again[^a]" t)
                  ("A[^a] again[^a] then B[^b]" "again[^a]" "again" t)
                  ("A[^a] then B[^b]" " then " "\n\nThen " t)
                  ("A[^a]\n\nThen B[^b]" "\n\n" "\n" t)
                  ("A[^a]\n\nAgain[^a] B[^b]" "\n\nAgain[^a]" " again" t)
                  ("A[^a] B[^b]" "A[^a] B[^b]" "B[^b] A[^a]" nil)
                  ("A[^a]\n\nThen B[^b]" "[^a]\n\nThen B[^b]" "[^b] A[^a]" nil)
                  ("A[^a] B[^b]" "A[^a]" "A" nil)
                  ("A[^a] B[^b]" "B[^b]" "B[^missing]" nil)
                  ("A[^a] B[^b]" "B[^b]" "![alt[^b]](u)" nil)))
    (with-temp-buffer
      (insert "Lead\n\n" (car case) "\n\nEnd\n\n"
              "[^a]: Alpha[^c]\n\n[^b]: Beta\n\n[^c]: Gamma[^a]")
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (goto-char 1)
      (search-forward (nth 1 case))
      (let* ((ctx (djot-t--ctx))
             (old (djot-buffer-events))
             (note (member '(start footnote-section nil nil) old)))
        (djot-test--source-edit (lambda () (replace-match (nth 2 case) t t)))
        (let ((events (djot-test--check-draft)))
          (should (eq (nth 3 case) (eq ctx (djot-t--ctx))))
          (when (nth 3 case)
            (should (memq (cadr note) events))))))))

(ert-deftest djot-test-note-first-use-batch ()
  "A change in a second group must still invalidate the entire note queue."
  (with-temp-buffer
    (insert "A[^a]\n\nB[^b]\n\n[^a]: A\n\n[^b]: B\n\n[^c]: C")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (let ((ctx (djot-t--ctx)))
      (djot-test--source-edit
       (lambda ()
         (goto-char 1)
         (search-forward "B[^b]")
         (insert " extra[^c]")
         (goto-char 1)
         (search-forward "A[^a]")
         (insert " again[^a]")))
      (should-not (eq ctx (djot-t--ctx)))
      (djot-test--check-draft))))

(ert-deftest djot-test-edit-global-bindings ()
  "Check distant link and heading events after an edit and its undo."
  (dolist (case '(("See [x][r] ![a][r].\n\n[r]: /old" "old" "new"
                   ("/new" "/new") nil)
                  ("See [x][r].\n\n[r]: /old\n\n[r]: /last" "old" "new"
                   ("/last") nil)
                  ("See [x][r].\n\n[r]: /old\n\n[r]: /last" "last" "new"
                   ("/new") nil)
                  ("See [x][r].\n\n[r]: /old" "[r]:" "[s]:" (nil) nil)
                  ("See [x][Twin].\n\n# Twin\n\n# Twin\n\n# Twin"
                   "# Twin" "# Other" ("#Twin") ("Other" "Twin" "Twin-1"))
                  ("See [x][Twin].\n\n# Twin\n\n{#Late}\n# End"
                   "#Late" "#Twin" ("#Twin-1") ("Twin-1" "Twin"))
                  ("See [x][Title].\n\n# *Other*\n\nSee [x][Title]."
                   "Other" "Title" ("#Title" "#Title") ("Title"))))
    (with-temp-buffer
      (insert (car case))
      (djot-incremental-mode 1)
      (djot--edit-take-damage)
      (buffer-enable-undo)
      (goto-char 1)
      (search-forward (nth 1 case))
      (let ((ctx (djot-t--ctx)) links ids)
        (djot-test--source-edit (lambda () (replace-match (nth 2 case) t t)))
        (should-not (eq ctx (djot-t--ctx)))
        (dolist (event (djot-test--check-draft))
          (when (eq (car event) 'start)
            (let ((attrs (nth 2 event))
                  (props (nth 3 event)))
              (pcase (cadr event)
                ('link (push (plist-get props :href) links))
                ('image (push (plist-get props :src) links))
                ('section (push (cdr (assoc "id" attrs)) ids))))))
        (should (equal (nreverse links) (nth 3 case)))
        (should (equal (nreverse ids) (nth 4 case)))
        (undo-boundary)
        (djot-test--source-edit (lambda () (undo-only 1)))
        (should (equal (buffer-string) (car case)))
        (djot-test--check-draft)))))

(defun djot-test-note-selections ()
  "Enumerate replacements of zero to three references across paragraphs."
  (let ((gc-cons-threshold (* 64 1024 1024))
        (sequences '(nil)) (level '(nil)) (edits 0) (local 0))
    (dotimes (_ 3)
      (let (next)
        (dolist (labels level)
          (dolist (key '("a" "b" "missing"))
            (let ((seq (cons key labels)))
              (push seq sequences)
              (push seq next))))
        (setq level next)))
    (dolist (split '(nil t))
      (let (cases)
        (dolist (seq sequences)
          (let ((text "Body") order)
            (dolist (key seq)
              (unless (member key order) (push key order))
              (setq text (concat text (if split "\n\nMore" " ")
                                 "[^" key "]")))
            (push (cons text order) cases)))
        (dolist (from cases)
          (dolist (to cases)
            (with-temp-buffer
              (insert "Earlier[^a].\n\n")
              (let ((beg (point)))
                (insert (car from) "\n\nLater[^b].\n\n"
                        "[^a]: A[^c]\n\n[^b]: B\n\n[^c]: C[^a]")
                (djot-incremental-mode 1)
                (let* ((old (djot-buffer-events)) (saved (copy-tree old t))
                       (ctx (djot-t--ctx)))
                  (goto-char beg)
                  (delete-region beg (+ beg (length (car from))))
                  (insert (car to))
                  (djot-test--check-buffer-events)
                  (unless (and (equal old saved)
                               (eq (equal (cdr from) (cdr to))
                                   (eq ctx (djot-t--ctx))))
                    (error "Unexpected note reuse for %S -> %S" from to))
                  (when (eq ctx (djot-t--ctx)) (setq local (1+ local)))
                  (setq edits (1+ edits)))))))))
    (princ (format "Checked %d note edits, %d local\n" edits local))))

(ert-deftest djot-test-propertized-and-read-only-input ()
  "Strip text properties on entry and render HTML without scratch buffers."
  (let* ((plain "Hello *world* & <tag>")
         (prop (propertize plain 'face 'bold 'read-only t 'foo 'bar))
         (mid (concat "plain " (propertize "a & b" 'read-only t)))
         (evs (djot-parse prop))
         (html (djot-render-html prop)))
    (should (equal html (djot-render-html plain)))
    (should-not (text-properties-at 0 html))
    (should-not (next-property-change 0 html))
    (dolist (ev evs)
      (when (eq (car ev) 'str)
        (should-not (text-properties-at 0 (cadr ev)))
        (should-not (next-property-change 0 (cadr ev)))))
    (should (equal (djot-render-html mid) "<p>plain a &amp; b</p>\n"))
    ;; Hand-crafted events carrying read-only text render cleanly without props.
    (let* ((raw-evs (list '(start paragraph nil nil)
                          (list 'str (propertize "x & y" 'read-only t))
                          '(end paragraph)))
           (out (djot-render-html raw-evs)))
      (should (equal out "<p>x &amp; y</p>\n"))
      (should-not (text-properties-at 0 out))
      (should-not (next-property-change 0 out)))
    ;; A failed render does not affect subsequent renders.
    (should-error (djot-render-html (list '(str (bad)))))
    (should (equal (djot-render-html "plain") "<p>plain</p>\n"))
    (should-not (get-buffer " *djot-html-work*"))
    ;; Oversized renders succeed without creating any hidden work buffer.
    (let ((big (make-string (+ (* 256 1024) 16) ?a)))
      (should (= (length (djot-render-html big)) (+ (length big) 8)))
      (should-not (get-buffer " *djot-html-work*")))))

(ert-deftest djot-test-roman-numeral-lists ()
  "Match djot.js and jotdown right-to-left Roman numeral conversion."
  (should (= (djot--roman-to-int "iv") 4))
  (should (= (djot--roman-to-int "xli") 41))
  (should (= (djot--roman-to-int "mcmxciv") 1994))
  (should (= (djot--roman-to-int "il") 49))
  (should (= (djot--roman-to-int "vx") 5))
  (should (= (djot--roman-to-int "iiii") 4))
  (should (= (djot--roman-to-int "ivx") 4))
  (should (= (djot--roman-to-int "iix") 10))
  (should (equal (djot-render-html "ivx. item\n")
                 "<ol start=\"4\" type=\"i\">\n<li>\nitem\n</li>\n</ol>\n"))
  (should-not (djot--table-separator-alignments "|-:||-|" 1 6)))

(defun djot-t--ir-slices (ir)
  "Return raw slices of block IR as ((BEG . END) ...) for inspection, or nil."
  (pcase (djot--ir-kind ir)
    ('paragraph (djot--para-meta-slices (djot--ir-meta ir)))
    ((or 'term 'caption)
     (when-let* ((tm (djot--ir-meta ir)))
       (djot--text-meta-slices tm)))
    ('orphan-caption (djot--ir-meta ir))
    ('heading (djot--heading-meta-slices (djot--ir-meta ir)))
    ('code (djot--code-meta-slices (djot--ir-meta ir)))))

(defsubst djot-t--slice-map-span (smap beg end)
  "Map logical [BEG, END) through SMAP to (RAW-BEG . RAW-END) for testing."
  (if (integerp smap)
      (cons (+ smap beg) (+ smap end))
    (cons (djot--slice-map-pos smap beg)
          (djot--slice-map-pos smap end t))))

(ert-deftest djot-test-slice-map ()
  "Map logical inline offsets back to 0-based raw source offsets via slices."
  ;; Empty slices yield nil.
  (should-not (djot--slice-map-create nil))
  ;; Single coalesced slice returns an integer offset directly (zero alloc).
  (let* ((src "hello\n_world_\n")
         (blocks (car (djot--block-parse src)))
         (ir (aref blocks 0))
         (smap (djot--slice-map-create (djot-t--ir-slices ir))))
    (should (integerp smap))
    (should (= smap 0))
    (should (equal (djot-t--slice-map-span smap 6 13) '(6 . 13)))
    (should (equal (substring src 6 13) "_world_")))
  ;; Multi-slice blockquote strips "> " prefixes while preserving raw offsets.
  (let* ((src "> foo _bar\n> baz_ qux\n")
         (blocks (car (djot--block-parse src)))
         (para (aref blocks 1))
         (slices (djot-t--ir-slices para))
         (text (djot--slices-text src slices "\n"))
         (smap (djot--slice-map-create slices)))
    (should (equal text "foo _bar\nbaz_ qux"))
    (should (vectorp smap))
    ;; "_bar\nbaz_" is logical [4..13) -> raw "_bar\n> baz_" [6..17).
    (let ((span (djot-t--slice-map-span smap 4 13)))
      (should (equal (substring src (car span) (cdr span)) "_bar\n> baz_")))
    ;; Second line word "qux" is logical [14..17) -> raw [18..21).
    (let ((span (djot-t--slice-map-span smap 14 17)))
      (should (equal (substring src (car span) (cdr span)) "qux"))))
  ;; CRLF multi-line paragraph keeps each line slice exact without CR drift.
  (let* ((src "ab\r\ncd\r\n")
         (blocks (car (djot--block-parse src)))
         (para (aref blocks 0))
         (smap (djot--slice-map-create (djot-t--ir-slices para))))
    (should (vectorp smap))
    (should (= (djot--slice-map-pos smap 0) 0))
    (should (= (djot--slice-map-pos smap 2) 2))
    (should (= (djot--slice-map-pos smap 3) 4))
    (should (= (djot--slice-map-pos smap 5) 6)))
  ;; More than 8 segments exercises the binary search path.
  (let* ((lines nil)
         (_ (dotimes (k 12) (push (format "> line%02d" k) lines)))
         (src (concat (mapconcat #'identity (nreverse lines) "\n") "\n"))
         (blocks (car (djot--block-parse src)))
         (para (aref blocks 1))
         (slices (djot-t--ir-slices para))
         (text (djot--slices-text src slices "\n"))
         (smap (djot--slice-map-create slices)))
    (should (= (length smap) 12))
    (dotimes (k 12)
      (let* ((lpos (* k 7))
             (rpos (djot--slice-map-pos smap lpos)))
        (should (equal (substring text lpos (+ lpos 6))
                       (substring src rpos (+ rpos 6))))))))

(ert-deftest djot-test-explicit-observer-oclosure ()
  "Core parsing has no dynamic observer globals and uses explicit oclosures."
  (dolist (sym '(djot--source-inline-function
                 djot--source-block-function
                 djot--definition-item-function
                 djot--definition-function
                 djot--reference-function))
    (should-not (boundp sym)))
  (let* ((plain-parser (djot-parser-create "Hi *there*"))
         (blocks nil)
         (inlines nil)
         (defs nil)
         (refs nil)
         (obs (djot--make-observer
               (lambda (kind &rest _) (push kind blocks))
               (lambda (kind &rest _) (push kind inlines))
               (lambda (table key &rest _) (push (cons table key) defs))
               (lambda (&rest _) (push t refs))))
         (src "# Title\n\nSee *em* and [x][r].\n\n[r]: /u\n")
         (p (djot--make-parser src nil obs))
         evs ev)
    (should-not (djot--ctx-observer (djot-parser--ctx plain-parser)))
    (should (djot--observer-p obs))
    (should (eq (oclosure-type obs) 'djot--observer))
    (while (setq ev (funcall p)) (push ev evs))
    (should (equal (nreverse evs) (djot-parse src)))
    (should (memq 'heading blocks))
    (should (memq 'paragraph blocks))
    (should (memq 'strong inlines))
    (should (memq 'link inlines))
    (should (= (length refs) 1))
    (should (assoc 'heading defs))
    ;; Callable oclosure interface dispatches cleanly.
    (funcall obs 'block 'custom 0 1 nil nil)
    (should (eq (car blocks) 'custom))))

(ert-deftest djot-test-narrowed-edits-and-widen ()
  "Keep full-buffer cache consistent across narrowed edits and widening."
  (with-temp-buffer
    (insert "Lead para.\n\nMiddle *text*.\n\n- item one\n- item two\n\nTail.\n")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (djot-test--check-buffer-events)
    (let ((ctx (djot-t--ctx)))
      ;; 1. Narrow to middle paragraph including its trailing LF (fake EOF).
      (goto-char 1)
      (search-forward "Middle *text*.")
      (let ((p-beg (line-beginning-position))
            (p-end (1+ (line-end-position))))
        (save-restriction
          (narrow-to-region p-beg p-end)
          (goto-char (point-min))
          (search-forward "text")
          (insert "!")
          (djot-test--check-buffer-events)))
      (djot-test--check-buffer-events)
      (should (eq ctx (djot-t--ctx)))
      (let ((dmg (djot--edit-take-damage)))
        (should (consp dmg))
        (should (> (car dmg) 1))
        (should (< (cdr dmg) (point-max))))
      ;; 2. Narrow to list item body and edit in place.
      (goto-char 1)
      (search-forward "item one")
      (save-restriction
        (narrow-to-region (line-beginning-position) (line-end-position))
        (goto-char (point-max))
        (insert " edited")
        (djot-test--check-buffer-events))
      (djot-test--check-buffer-events)
      (should (eq ctx (djot-t--ctx)))
      (djot--edit-take-damage)
      ;; 3. Narrow to middle paragraph and split into two paragraphs.
      (goto-char 1)
      (search-forward "Middle")
      (save-restriction
        (narrow-to-region (line-beginning-position) (1+ (line-end-position)))
        (goto-char (point-min))
        (search-forward "Middle")
        (insert "\n\nSplit")
        (djot-test--check-buffer-events))
      (djot-test--check-buffer-events)
      (goto-char 1)
      (search-forward "Split")
      (let ((path (djot-source-path-at-point)))
        (should (eq (plist-get (car path) :type) 'paragraph))))))

(ert-deftest djot-test-quote-body-safe-edges ()
  "Handle short quote and list lines without moving past end of buffer."
  (let ((qrule (djot--make-rule 'quote))
        (irule (djot--make-rule 'item 0 4)))
    (dolist (sample '(">" ">x" ">\n>" "x"))
      (with-temp-buffer
        (insert sample)
        (should-not (djot--edit-body-safe-p (point-min) (point-max) qrule))
        (should-not (djot--edit-body-safe-p (point-max) (point-max) qrule))
        (should-not (djot--edit-body-safe-p (point-min) (point-max) irule))
        (should (or (null (djot--edit-strip-container sample 'quote))
                    (stringp (djot--edit-strip-container sample 'quote))))))))

(ert-deftest djot-test-incremental-local-path-sentinels ()
  "Ensure supported local edits stay on the incremental path (no rebuild)."
  (let ((cases
         '(("plain paragraph"
            "Intro.\n\nHello *world* here.\n\nOutro.\n"
            "world" "!")
           ("attributed paragraph"
            "Intro.\n\n{.note}\nHello world here.\n\nOutro.\n"
            "world" "!")
           ("multiline list item"
            "Intro.\n\n- first line\n  second line\n\nOutro.\n"
            "second line" "!")
           ("single-line list item at EOF"
            "Intro.\n\n- first\n- solo item"
            "item" "!")
           ("definition list body"
            "Intro.\n\n: term\n\n  body text\n\nOutro.\n"
            "text" "!")
           ("blockquote body"
            "Intro.\n\n> quoted text\n\nOutro.\n"
            "text" "!")
           ("table cell"
            "Intro.\n\n| A | B |\n|---|---|\n| one | two |\n\nOutro.\n"
            "one" "!")
           ("fenced code body"
            "Intro.\n\n```elisp\n(foo bar)\n```\n\nOutro.\n"
            "bar" "!"))))
    (dolist (spec cases)
      (pcase-let ((`(,name ,doc ,needle ,ins) spec))
        (ert-info (name)
          (with-temp-buffer
            (insert doc)
            (djot-incremental-mode 1)
            (djot-test--check-buffer-events)
            (let ((ctx (djot-t--ctx)))
              (goto-char 1)
              (search-forward needle)
              (insert ins)
              (djot-test--check-buffer-events)
              (should (eq ctx (djot-t--ctx)))
              (when (eobp) (backward-char))
              (should (djot-source-path-at-point)))))))))

;;;; Standalone HTML5 Page Export

(ert-deftest djot-test-export-html-wrapper ()
  "Wrap HTML5 fragments with escaped titles and verbatim head/body hooks."
  (let* ((src (concat "# 标题 & *<Djot>*\n\n"
                      "See [local](docs/guide.html#Sec) "
                      "and ![图](pic.png)[^n].\n\n"
                      "## 锚点\n\n"
                      "[^n]: Footnote *back*.\n"))
         (frag (djot-render-html src))
         (page (djot-export-html src)))
    (should (string-prefix-p "<!DOCTYPE html>\n<html>\n<head>\n" page))
    (should (string-search "<meta charset=\"utf-8\">\n" page))
    (should (string-search
             (concat "<meta name=\"viewport\" "
                     "content=\"width=device-width, initial-scale=1\">\n")
             page))
    (should (string-search "<title>标题 &amp; &lt;Djot&gt;</title>\n" page))
    (should (string-search (concat "<body>\n" frag "</body>\n</html>\n") page))
    ;; Event list and Pull parser inputs match string input verbatim.
    (let ((events (djot-parse src)))
      (should (equal (djot-export-html events) page))
      (should (equal events (djot-parse src))))
    (should (equal (djot-export-html (djot-parser-create src)) page)))
  ;; Fallback to first heading of any level when no level-1 heading exists.
  (should (string-search
           "<title>Sub &amp; Title</title>\n"
           (djot-export-html "## Sub & *Title*\n\nBody.\n")))
  ;; Custom variables and per-call options: escaped text vs verbatim HTML.
  (let ((djot-export-language "zh-CN")
        (djot-export-viewport "width=device-width, \"cover\"")
        (djot-export-head "<link rel=\"stylesheet\" href=\"a.css\">")
        (djot-export-preamble "<header><nav>Top</nav></header>")
        (djot-export-postamble "<footer>End</footer>"))
    (let ((page (djot-export-html "Hello.\n" '(:title "A <B> & \"C\""))))
      (should (string-search "<html lang=\"zh-CN\">\n" page))
      (should (string-search
               (concat "<meta name=\"viewport\" "
                       "content=\"width=device-width, &quot;cover&quot;\">\n")
               page))
      (should (string-search "<title>A &lt;B&gt; &amp; \"C\"</title>\n" page))
      (should (string-search
               "<link rel=\"stylesheet\" href=\"a.css\">\n</head>\n" page))
      (should (string-search
               "<body>\n<header><nav>Top</nav></header>\n<p>Hello.</p>\n"
               page))
      (should (string-search "<footer>End</footer>\n</body>\n</html>\n" page)))
    ;; Per-call :viewport overrides the custom default; empty omits the tag.
    (should (string-search
             "<meta name=\"viewport\" content=\"initial-scale=2\">\n"
             (djot-export-html "Hello.\n" '(:viewport "initial-scale=2"))))
    (should-not (string-search
                 "name=\"viewport\""
                 (djot-export-html "Hello.\n" '(:viewport ""))))
    ;; Explicit nil options override custom defaults; lang is attr-escaped.
    (let ((page (djot-export-html
                 ""
                 '(:title "" :lang "en\"x" :viewport nil :head nil
                          :preamble nil :postamble nil))))
      (should (equal page
                     (concat "<!DOCTYPE html>\n"
                             "<html lang=\"en&quot;x\">\n"
                             "<head>\n<meta charset=\"utf-8\">\n"
                             "<title></title>\n</head>\n"
                             "<body>\n</body>\n</html>\n"))))))

(ert-deftest djot-test-export-buffer-unsaved-and-narrowed ()
  "Export unsaved, read-only, incremental and narrowed buffers accurately."
  (let* ((dir (make-temp-file "djot-export-" t))
         (src (expand-file-name "draft.dj" dir))
         (dst (expand-file-name "draft.html" dir))
         (narrow-dst (expand-file-name "narrow.html" dir))
         (unvisited-dst (expand-file-name "scratch.html" dir)))
    (unwind-protect
        (progn
          (with-temp-file src (insert "# Saved\n\nOld text.\n"))
          (let ((buf (find-file-noselect src)))
            (unwind-protect
                (with-current-buffer buf
                  (djot-incremental-mode 1)
                  ;; Modify without saving, then export while read-only.
                  (goto-char (point-max))
                  (insert "\nUnsaved *中文* [ref][r].\n\n[r]: ./next.html\n")
                  (let ((events (djot-buffer-events))
                        (buffer-read-only t))
                    (should (equal (djot-export) dst))
                    (should (eq events (djot-buffer-events))))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally dst)
                    (let ((raw (decode-coding-string (buffer-string) 'utf-8)))
                      (should-not (string-search "\r" raw))
                      (should (string-search "<title>Saved</title>\n" raw))
                      (should (string-search
                               "Unsaved <strong>中文</strong>" raw))
                      (should (string-search "href=\"./next.html\"" raw))))
                  ;; Narrowed export treats the restriction as standalone.
                  (goto-char 1)
                  (search-forward "Unsaved")
                  (save-restriction
                    (narrow-to-region (line-beginning-position)
                                      (line-end-position))
                    (should (equal (djot-export narrow-dst) narrow-dst)))
                  (with-temp-buffer
                    (insert-file-contents narrow-dst)
                    (should (string-search "<title>draft</title>\n"
                                           (buffer-string)))
                    ;; Definition [r] outside narrowing is unavailable.
                    (should-not (string-search "href=\"./next.html\""
                                               (buffer-string))))
                  ;; Refusing to overwrite the visited source file.
                  (should-error (djot-export src) :type 'user-error))
              (with-current-buffer buf (set-buffer-modified-p nil))
              (kill-buffer buf)))
          ;; Unvisited buffer requires an explicit output path.
          (let ((ubuf (generate-new-buffer "My Notes")))
            (unwind-protect
                (with-current-buffer ubuf
                  (insert "Plain paragraph.\n")
                  (should-error (djot-export) :type 'user-error)
                  (should (equal (djot-export unvisited-dst) unvisited-dst))
                  (with-temp-buffer
                    (insert-file-contents unvisited-dst)
                    (should (string-search "<title>My Notes</title>\n"
                                           (buffer-string)))
                    (should (string-search "<p>Plain paragraph.</p>\n"
                                           (buffer-string)))))
              (kill-buffer ubuf))))
      (delete-directory dir t))))

(ert-deftest djot-test-export-file-and-protection ()
  "Preserve input protection, relative names and failure recovery on export."
  (let* ((dir (file-truename (make-temp-file "djot-exfile-" t)))
         (default-directory (file-name-as-directory dir))
         (dst (expand-file-name "out.html"))
         (handlers file-name-handler-alist)
         failure
         (handler
          (lambda (op &rest args)
            (let ((file-name-handler-alist handlers))
              (cond
               ((and (eq failure 'write) (eq op 'write-region))
                (setq failure nil)
                (write-region "partial" nil (nth 2 args) nil 'silent)
                (signal 'file-error '("Short write")))
               ((and (eq failure 'rename) (eq op 'rename-file)
                     (equal (expand-file-name (nth 1 args)) dst))
                (setq failure nil)
                (signal 'file-error '("Rename failed")))
               (t (apply op args)))))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file "note" (insert "中文 body.\n")))
          (should (equal (djot-export-file "note") "note.html"))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally "note.html")
            (let ((s (decode-coding-string (buffer-string) 'utf-8)))
              (should-not (string-search "\r" s))
              (should (string-search "<title>note</title>\n" s))
              (should (string-search "<p>中文 body.</p>\n" s))))
          ;; Overwriting input (or hard link to input) signals user-error.
          (should-error (djot-export-file "note" "note") :type 'user-error)
          ;; Failed write or rename keeps existing output intact.
          (with-temp-file dst (insert "original-page"))
          (dolist (stage '(write rename))
            (setq failure stage)
            (let ((file-name-handler-alist
                   (cons (cons (regexp-quote default-directory) handler)
                         handlers)))
              (should-error (djot-export-file "note" dst) :type 'file-error))
            (should-not failure)
            (with-temp-buffer
              (insert-file-contents dst)
              (should (equal (buffer-string) "original-page"))))
          ;; Clean temp directories after failure.
          (should-not (directory-files dir nil "\\`\\.djot-")))
      (delete-directory dir t))))

(ert-deftest djot-test-table-escapes-and-trailing-space-parity ()
  "Preserve paired escapes and odd-backslash trailing spaces in table cells."
  ;; Paired backslash escapes do not swallow pipes or backticks.
  (should (equal (djot-render-html "|a\\\\|b|")
                 "<table>\n<tr>\n<td>a\\</td>\n<td>b</td>\n</tr>\n</table>\n"))
  (should (equal (djot-render-html "|a\\`b | c\\`d|")
                 (concat "<table>\n<tr>\n<td>a`b</td>\n<td>c`d</td>\n"
                         "</tr>\n</table>\n")))
  (should (equal (djot-render-html "|a\\\\`b | c\\\\`d|")
                 (concat "<table>\n<tr>\n<td>a\\<code>b | c\\\\</code>d</td>\n"
                         "</tr>\n</table>\n")))
  ;; Trailing space preservation respects backslash parity in both paths.
  (dolist (pair '(("| a \\ |" . "<td>a &nbsp;</td>")
                  ("| a \\| b \\ |" . "<td>a | b &nbsp;</td>")
                  ("| a \\\\ |" . "<td>a \\</td>")
                  ("| a \\| b \\\\ |" . "<td>a | b \\</td>")
                  ("| a \\\\\\ |" . "<td>a \\&nbsp;</td>")))
    (let* ((doc (car pair))
           (plain (djot-parse doc))
           (obs (djot--make-observer #'ignore #'ignore #'ignore #'ignore))
           (parsed (djot--block-parse doc obs))
           (ps (djot--make-pstate :ctx (cdr parsed)))
           (mapped (nreverse
                    (djot--emit-ir-range
                     (car parsed) 0 (length (car parsed))
                     (cdr parsed) nil ps))))
      (should (equal plain mapped))
      (should (string-search (cdr pair) (djot-render-html plain)))))
  ;; Zero-gap table cell slice maps preserve trailing escaped pipe offsets.
  (let* ((cell (cadr (djot--table-row "| a\\| |" 0 nil t 0)))
         (txt (car cell))
         (smap (cdr cell)))
    (should (equal txt "a|"))
    (should (= (djot--slice-map-pos smap 0) 2))
    (should (= (djot--slice-map-pos smap 1) 4))
    (should (= (djot--slice-map-end smap txt 2) 5))
    (should (equal (djot-t--slice-map-span smap 0 2) '(2 . 5))))
  (let* ((cell (cadr (djot--table-row "| *a*\\|*b* |" 0 nil t 0)))
         (smap (cdr cell)))
    (should (equal (djot-t--slice-map-span smap 0 3) '(2 . 5)))
    (should (= (djot--slice-map-pos smap 3) 6)))
  (should-not (djot--slice-map-end nil "a" 1)))

(ert-deftest djot-test-fast-path-braced-attr-precedence ()
  "Fast paths match slow paths when `{_k=v}' or `{-k=v}' precedes `_}'/`-}'."
  (dolist (pair
           (list
            (cons "*a*{_x=y} b _}"
                  "<p><strong>a</strong><em>x=y} b </em></p>\n")
            (cons "*a*{-x=y} b -}"
                  "<p><strong>a</strong><del>x=y} b </del></p>\n")
            (cons "`x`{_k=v}_}"
                  "<p><code>x</code><em>k=v}</em></p>\n")
            (cons "`x`{-k=v}-}"
                  "<p><code>x</code><del>k=v}</del></p>\n")
            (cons "$`x`{_k=v}_}"
                  (concat "<p><span class=\"math inline\">\\(x\\)</span>"
                          "<em>k=v}</em></p>\n"))
            (cons "$$`x`{_k=v}_}"
                  (concat "<p><span class=\"math display\">\\[x\\]</span>"
                          "<em>k=v}</em></p>\n"))
            (cons "[a]{_x=y} b _}"
                  "<p>[a]<em>x=y} b </em></p>\n")
            (cons "*a*{_x=y}"
                  "<p><strong>a</strong>{_x=y}</p>\n")
            (cons "`x`{_k=v}"
                  "<p><code>x</code>{_k=v}</p>\n")
            (cons "$`x`{_k=v}"
                  (concat "<p><span class=\"math inline\">"
                          "\\(x\\)</span>{_k=v}</p>\n"))
            (cons "*a*{ _x=y}"
                  "<p><strong _x=\"y\">a</strong></p>\n")
            (cons "`x`{ _k=v}"
                  "<p><code _k=\"v\">x</code></p>\n")
            (cons "$`x`{ _k=v}"
                  (concat "<p><span class=\"math inline\" _k=\"v\">"
                          "\\(x\\)</span></p>\n"))))
    (let ((doc (car pair))
          (expected (cdr pair)))
      (should (equal (djot-render-html doc) expected))
      (should (equal (djot-render-html (concat "\"q\" " doc))
                     (concat "<p>\u201cq\u201d " (substring expected 3))))))
  ;; Repeated `{_a=1}' after code/math stays linear with at most one pairs pass.
  (let* ((calls 0)
         (count (lambda (&rest _) (setq calls (1+ calls)))))
    (unwind-protect
        (progn
          (advice-add 'djot--inline-pairs :before count)
          (dolist (item '("`x`{_a=1}" "$`x`{_a=1}" "$$`x`{_a=1}"))
            (setq calls 0)
            (djot-render-html (mapconcat (lambda (_) item)
                                         (number-sequence 1 20) " "))
            (should (<= calls 1))))
      (advice-remove 'djot--inline-pairs count))))

(ert-deftest djot-test-div-close-list-tightness-and-link-cont ()
  "Keep lists tight before indented div closers and allow link cont spaces."
  ;; Indented div closer after blank line keeps inner list tight.
  (should (equal (djot-render-html ":::\n- a\n\n  :::")
                 "<div>\n<ul>\n<li>\na\n</li>\n</ul>\n</div>\n"))
  ;; Link definition continuation lines may carry trailing horizontal space.
  (should (equal (djot-render-html
                  "[foo]:\n  https://example.com   \t\n\n[foo][]")
                 "<p><a href=\"https://example.com\">foo</a></p>\n"))
  ;; Definition list empty term + fenced code preserves extra leading spaces.
  (should (equal (djot-render-html ": ```\n  ok\n  ```")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<pre><code>ok\n"
                         "</code></pre>\n</dd>\n</dl>\n")))
  (should (equal (djot-render-html ": ```\n   code\n  ```")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<pre><code> code\n"
                         "</code></pre>\n</dd>\n</dl>\n")))
  (should (equal (djot-render-html ":   ```\n     code\n    ```")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<pre><code> code\n"
                         "</code></pre>\n</dd>\n</dl>\n"))))

(ert-deftest djot-test-unclosed-bracket-brace-cache ()
  "Avoid indexing when a long paragraph lacks closing `]' or `}'."
  (let* ((calls 0)
         (count (lambda (&rest _) (setq calls (1+ calls)))))
    (unwind-protect
        (progn
          (advice-add 'djot--inline-pairs :before count)
          (should (equal (djot-parse (make-string 512 ?\[))
                         (list '(start paragraph nil nil)
                               (list 'str (make-string 512 ?\[))
                               '(end paragraph))))
          (should (equal (djot-parse (make-string 512 ?\{))
                         (list '(start paragraph nil nil)
                               (list 'str (make-string 512 ?\{))
                               '(end paragraph))))
          (should (zerop calls)))
      (advice-remove 'djot--inline-pairs count))))

(ert-deftest djot-test-observer-consistency-edges ()
  "Keep observer callbacks aligned for note defs, def-list notes and images."
  ;; REF-03: link defs inside footnotes register globally and fire on-def.
  (let* ((defs nil)
         (obs (djot--make-observer
               nil nil (lambda (tbl name _src _pos) (push (cons tbl name) defs))
               nil))
         (parsed (djot--block-parse "[^n]:\n  [x]: https://example.com\n\n[^n]"
                                    obs)))
    (should (= (length defs) 2))
    (should (equal (cdar defs) "n"))
    (should (eq (caar defs) (djot--ctx-footnotes (cdr parsed))))
    (should (equal (cdr (cadr defs)) "x"))
    (should (eq (car (cadr defs)) (djot--ctx-links (cdr parsed))))
    (should (equal (car (gethash "x" (djot--ctx-links (cdr parsed))))
                   "https://example.com")))
  ;; Empty table caption does not fire caption block observer.
  (let* ((blocks nil)
         (obs (djot--make-observer
               (lambda (kind &rest _) (push kind blocks)) nil nil nil))
         (parsed (djot--block-parse "| a |\n\n^ \n" obs)))
    (djot--emit-ir-range (car parsed) 0 (length (car parsed))
                         (cdr parsed) nil (djot--make-pstate :ctx (cdr parsed)))
    (should-not (memq 'caption blocks)))
  ;; Observer failure during footnote emit keeps fn-queue intact for retry.
  (let* ((para-hits 0)
         (obs (djot--make-observer
               (lambda (kind &rest _)
                 (when (eq kind 'paragraph)
                   (setq para-hits (1+ para-hits))
                   ;; Fail once on [^1]'s body paragraph (2nd paragraph seen).
                   (when (= para-hits 2)
                     (error "Simulated footnote observer error"))))
               nil nil nil))
         (doc "A [^1] [^2]\n\n[^1]: one\n\n[^2]: two\n")
         (parser (djot--make-parser doc nil obs))
         (events nil)
         (errored nil)
         ev)
    (while (not (eq (djot--pstate-phase (djot-parser--state parser)) 'done))
      (condition-case nil
          (when (setq ev (djot-parser-next parser))
            (push ev events))
        (error (setq errored t))))
    (should errored)
    (setq events (nreverse events))
    (should (equal (djot-render-html events) (djot-render-html doc))))
  ;; Observer failure mid-batch rolls back pstate sections cleanly.
  (let* ((boom t)
         (obs (djot--make-observer
               (lambda (kind &rest _)
                 (when (and boom (eq kind 'paragraph))
                   (setq boom nil)
                   (error "Simulated batch observer error")))
               nil nil nil))
         (doc "# H\n\npara\n")
         (parser (djot--make-parser doc nil obs))
         (ps (djot-parser--state parser)))
    (should-error (djot--emit-top-batch ps 32))
    (should (null (djot--pstate-sections ps)))
    (should (equal (djot-render-html parser) (djot-render-html doc))))
  ;; Definition item opening with a footnote still emits `definition'.
  (with-temp-buffer
    (insert ": term\n\n  [^n]: body\n")
    (djot-incremental-mode 1)
    (goto-char 12)
    (let ((types (mapcar (lambda (n) (plist-get n :type))
                         (djot-source-path-at-point))))
      (should (equal types '(list list-item definition footnote-definition)))))
  ;; Footnote reference inside an image emits no inline footnote-ref callback
  ;; and keeps link resolution on the enclosing image.
  (let* ((inlines nil)
         (refs nil)
         (obs (djot--make-observer
               nil (lambda (kind &rest _) (push kind inlines)) nil
               (lambda (&rest _) (push t refs))))
         (parsed (djot--block-parse "![[^n]](img.png)" obs)))
    (djot--emit-ir-range (car parsed) 0 (length (car parsed))
                         (cdr parsed) nil (djot--make-pstate :ctx (cdr parsed)))
    (should (equal (nreverse inlines) '(image)))
    (should (= (length refs) 1)))
  ;; Orphan and attached block comments vs attributes emit distinct observers
  ;; without altering the public event stream or HTML output.
  (let* ((src (concat "{% orphan-1\n  line-2 %}\n\n"
                      "{.orphan-cls}\n\n"
                      "{% attached %}\n{.real}\nPara\n\n"
                      "> {% q-line-1\n>   q-line-2 %}\n\n"
                      "::: note\n{% d-note %}\n:::\n\n"
                      "[^1]: {% fn-note %}\n\n"
                      "Ref[^1]\n\n"
                      "{% eof %}"))
         (kinds nil)
         (obs (djot--make-observer
               (lambda (kind &rest _) (push kind kinds)) nil nil nil))
         (parser (djot--make-parser src nil obs))
         (evs nil)
         ev)
    (while (setq ev (djot-parser-next parser)) (push ev evs))
    (setq evs (nreverse evs)
          kinds (nreverse kinds))
    (should (equal evs (djot-parse src)))
    (should (memq 'comment kinds))
    (should (memq 'orphan-attributes kinds))
    (should (memq 'attributes kinds)))
  ;; Incremental cache exposes orphan comment/attribute blocks and updates
  ;; cleanly when indentation toggles between block comment and paragraph.
  (with-temp-buffer
    (insert "{% line 1\n  line 2 %}\n\n{.cls}\n\nAfter\n")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (goto-char 3)
    (should (eq (plist-get (djot-block-at-point) :type) 'comment))
    (search-forward "{.cls}")
    (goto-char (match-beginning 0))
    (should (eq (plist-get (djot-block-at-point) :type) 'attributes))
    (goto-char 11)
    (delete-char 2)
    (djot-test--check-buffer-events)
    (goto-char 3)
    (should (eq (plist-get (djot-block-at-point) :type) 'paragraph))
    (goto-char 11)
    (insert "  ")
    (djot-test--check-buffer-events)
    (goto-char 3)
    (should (eq (plist-get (djot-block-at-point) :type) 'comment))))

(defun djot-t--parse-inlines (str ctx start end)
  "Return inline events for STR[START..END) in document order using CTX."
  (nreverse (djot--push-inlines str ctx nil nil start end)))

(ert-deftest djot-test-r2-block-and-inline-regressions ()
  "Regression tests for R2 checklist block and inline fixes."
  ;; R1: Thematic break inside or after a list is <hr>, not nested lists.
  (should (equal (djot-render-html "- a\n- - -\n")
                 "<ul>\n<li>\na\n</li>\n</ul>\n<hr>\n"))
  (should (equal (djot-render-html "* a\n* * *\n")
                 "<ul>\n<li>\na\n</li>\n</ul>\n<hr>\n"))
  (should (equal (djot-render-html "- a\n\n  - - -\n- b\n")
                 (concat "<ul>\n<li>\n<p>a</p>\n<hr>\n</li>\n"
                         "<li>\n<p>b</p>\n</li>\n</ul>\n")))
  ;; R3: Inline `{-' fallback does not poison replay for inner `{.cls}'.
  (should (equal (djot-render-html "p {-a=\"x{.cls}\"-}\n")
                 (concat "<p>p <del>a=\u201c<span class=\"cls\">x</span>"
                         "\u201d</del></p>\n")))
  (should (equal (djot-render-html "p {-a=\"x{.cls}\" b=y-}\n")
                 (concat "<p>p <del>a=\u201c<span class=\"cls\">x</span>"
                         "\u201d b=y</del></p>\n")))
  ;; R5: Multiline comments filling a nested inline slice are stripped.
  (should (equal (djot-render-html "_{% a\n%}_\n")
                 "<p><em></em></p>\n"))
  (should (equal (djot-render-html "[{% a\n%}]{.foo}\n")
                 "<p><span class=\"foo\"></span></p>\n"))
  (should (equal (djot-render-html "{% a\n%}\n")
                 "<p>{% a\n%}</p>\n"))
  (should (equal (djot-render-html "{%\n[a](https://x.org)\n%}\n")
                 "<p>{%\n<a href=\"https://x.org\">a</a>\n%}</p>\n"))
  (should (equal
           (djot-render-html "{% a\n<https://a.org>{href=\"https://X.org\"}\n")
           "<p>{% a\n<a href=\"https://X.org\">https://a.org</a></p>\n"))
  (should (equal
           (djot-render-html
            "{% a\n\"q\" <https://a.org>{href=\"https://X.org\"}\n")
           (concat "<p>{% a\n\u201cq\u201d "
                   "<a href=\"https://X.org\">https://a.org</a></p>\n")))
  ;; R6: Indented `:::' inside footnote-def does not close an outer div.
  (let ((html (djot-render-html "::: outer\n[^a]: hi\n  :::\n\n[^a]\n")))
    (should (string-prefix-p
             (concat "<div class=\"outer\">\n<p><a id=\"fnref1\" "
                     "href=\"#fn1\" role=\"doc-noteref\"><sup>1</sup></a>"
                     "</p>\n</div>\n")
             html)))
  (let ((html (djot-render-html "::: outer\n[^a]: hi\n:::\n\n[^a]\n")))
    (should (string-prefix-p "<div class=\"outer\">\n</div>\n<p>" html)))
  ;; R8: Pass 1 and Pass 2 agree on heading IDs and implicit references.
  (should (equal (djot-render-html "# :smile:\n")
                 "<section id=\"s-1\">\n<h1>:smile:</h1>\n</section>\n"))
  (should (equal (djot-render-html "> # :smile:\n")
                 "<blockquote>\n<h1 id=\"s-1\">:smile:</h1>\n</blockquote>\n"))
  (should (equal (djot-render-html "> # a--b\n\n[a--b][]\n")
                 (concat "<blockquote>\n<h1 id=\"a--b\">a\u2013b</h1>\n"
                         "</blockquote>\n"
                         "<p><a href=\"#a--b\">a\u2013b</a></p>\n")))
  (should (equal (djot-render-html "> # `<b>`{=html} *c*\n")
                 (concat "<blockquote>\n<h1 id=\"b-c\"><b> "
                         "<strong>c</strong></h1>\n</blockquote>\n")))
  (should (equal (djot-render-html "> # \"hi\"\n")
                 (concat "<blockquote>\n<h1 id=\"hi\">\u201chi\u201d</h1>\n"
                         "</blockquote>\n")))
  ;; R9: Math is not treated as raw-inline when scanning braced pairs.
  (should (equal (djot-render-html "{-a $`x`{=foo-}\n")
                 (concat "<p><del>a <span class=\"math inline\">"
                         "\\(x\\)</span>{=foo</del></p>\n")))
  (should (equal (djot-render-html "{-a $$`x`{=foo-}\n")
                 (concat "<p><del>a <span class=\"math display\">"
                         "\\[x\\]</span>{=foo</del></p>\n")))
  (should (equal (djot-render-html "{-a \\$`x`{=html} b-}\n")
                 "<p><del>a $x b</del></p>\n"))
  ;; R12: Backtick count does not split at slice limit; bare CR rejects link.
  (let ((ctx (cdr (djot--block-parse ""))))
    (should (equal (djot-t--parse-inlines "`a``b" ctx 0 3)
                   '((start code nil nil) (str "a`") (end code)))))
  (should (equal (djot-render-html "<https://a.com/x\ry>\n")
                 "<p>&lt;https://a.com/x\ry&gt;</p>\n")))

(ert-deftest djot-test-r3-block-and-attr-regressions ()
  "Regression tests for block, list, table, heading, and attribute fixes."
  ;; Loose alphabetic lists keep single Roman letters (c, d, i, l, m, v, x).
  (should (equal (djot-render-html "a. one\n\nb. two\n\nc. three\n")
                 (concat "<ol type=\"a\">\n"
                         "<li>\n<p>one</p>\n</li>\n"
                         "<li>\n<p>two</p>\n</li>\n"
                         "<li>\n<p>three</p>\n</li>\n</ol>\n")))
  ;; Single-letter Roman-to-alpha disambiguation across multiline/loose items.
  (should (equal (djot-render-html "i. one\n   cont\nj. two\n")
                 (concat "<ol start=\"9\" type=\"a\">\n"
                         "<li>\none\ncont\n</li>\n"
                         "<li>\ntwo\n</li>\n</ol>\n")))
  (should (equal (djot-render-html "i. one\n\nj. two\n")
                 (concat "<ol start=\"9\" type=\"a\">\n"
                         "<li>\n<p>one</p>\n</li>\n"
                         "<li>\n<p>two</p>\n</li>\n</ol>\n")))
  (should (equal (djot-render-html "c. one\ne. two\n")
                 (concat "<ol start=\"3\" type=\"a\">\n"
                         "<li>\none\n</li>\n"
                         "<li>\ntwo\n</li>\n</ol>\n")))
  (should (equal (djot-render-html "I. a\nII. b\nE. d\n")
                 (concat "<ol type=\"I\">\n<li>\na\n</li>\n"
                         "<li>\nb\n</li>\n</ol>\n"
                         "<ol start=\"5\" type=\"A\">\n<li>\nd\n</li>\n"
                         "</ol>\n")))
  ;; Non-list block after sublist clears `ended-with-sublist' tightness flag.
  (should (equal (djot-render-html
                  "- item 1\n\n  - sub 1\n  > quote\n\n- item 2\n")
                 (concat "<ul>\n<li>\n<p>item 1</p>\n"
                         "<ul>\n<li>\nsub 1\n</li>\n</ul>\n"
                         "<blockquote>\n<p>quote</p>\n</blockquote>\n</li>\n"
                         "<li>\n<p>item 2</p>\n</li>\n</ul>\n")))
  ;; Same-line link-def and footnote-def use container `same-line-base'.
  (should (equal (djot-render-html "- [foo]: http://a.com/\n  bar\n\n[foo][]\n")
                 (concat "<ul>\n<li>\nbar\n</li>\n</ul>\n"
                         "<p><a href=\"http://a.com/\">foo</a></p>\n")))
  (should (equal (djot-render-html
                  "- [foo]: http://a.com/\n   bar\n\n[foo][]\n")
                 (concat "<ul>\n<li>\n</li>\n</ul>\n"
                         "<p><a href=\"http://a.com/bar\">foo</a></p>\n")))
  (let ((html (djot-render-html "[^a]: [^b]: foo\n\n  bar\n\n[^a] [^b]\n")))
    (should (string-search "<li id=\"fn1\">\n<p>bar<a " html))
    (should (string-search "<li id=\"fn2\">\n<p>foo<a " html)))
  ;; Whitespace-only lines in code blocks inside list items keep extra spaces.
  (should (equal (djot-render-html "- ```\n    \n  ```\n")
                 "<ul>\n<li>\n<pre><code>  \n</code></pre>\n</li>\n</ul>\n"))
  ;; Trailing empty cell in a table separator row is rejected.
  (should (equal (djot--table-row "|---||") '(row "---" "")))
  (should (equal (djot-render-html "| a | b |\n|---||\n| c | d |\n")
                 (concat "<table>\n"
                         "<tr>\n<td>a</td>\n<td>b</td>\n</tr>\n"
                         "<tr>\n<td>\u2014</td>\n<td></td>\n</tr>\n"
                         "<tr>\n<td>c</td>\n<td>d</td>\n</tr>\n</table>\n")))
  ;; Bare `=' info string is a code block, not an empty-format raw block.
  (should (equal (djot-render-html "``` =\nfoo\n```\n")
                 "<pre><code class=\"language-=\">foo\n</code></pre>\n"))
  ;; Multiline block attributes: stacked, trailing `\ ', interrupting blocks.
  (should (equal (djot-render-html "{.a}{.b\n .c}\nhi\n")
                 "<p class=\"a b c\">hi</p>\n"))
  (should (equal (djot-render-html "{.a\n .b}{.c\n .d}\nhi\n")
                 "<p class=\"a b c d\">hi</p>\n"))
  (should (equal (djot-render-html "{a=\"foo\\ \n  bar\"}\nhi\n")
                 "<p a=\"foo\\ bar\">hi</p>\n"))
  (should (equal (djot-render-html "# Heading\n{.a\n .b}\npara\n")
                 (concat "<section id=\"Heading\">\n<h1>Heading</h1>\n"
                         "<p class=\"a b\">para</p>\n</section>\n")))
  (should (equal (djot-render-html "> quote\n{.a\n .b}\npara\n")
                 (concat "<blockquote>\n<p>quote</p>\n</blockquote>\n"
                         "<p class=\"a b\">para</p>\n")))
  (let ((html (djot-render-html "t[^a]\n\n[^a]: text\n{.x\n .y}\npara\n")))
    (should (string-search "<p class=\"x y\">para</p>\n" html))
    (should (string-search "<li id=\"fn1\">\n<p>text<a " html)))
  ;; Distinct attributes inside `{...}' require whitespace (or `%comment%').
  (should (equal (djot-render-html "foo{a=\"1\"b=\"2\" }\n")
                 "<p>foo{a=\u201c1\u201db=\u201c2\u201d }</p>\n"))
  (should (equal (djot-render-html "foo{a=1.b} bar{.a.b} baz{#a.b}\n")
                 "<p>foo{a=1.b} bar{.a.b} baz{#a.b}</p>\n"))
  (should (equal (djot-render-html "foo{.a%c%.b} bar{%c%.a}\n")
                 (concat "<p><span class=\"a b\">foo</span> "
                         "<span class=\"a\">bar</span></p>\n")))
  ;; Escaped `\]' inside footnote and link definition headers.
  (let ((html (djot-render-html "[^a\\]b]\n\n[^a\\]b]: note\n")))
    (should (string-search "<li id=\"fn1\">\n<p>note<a " html)))
  (should (equal (djot-render-html "[x][a\\]b]\n\n[a\\]b]: /url\n")
                 "<p><a href=\"/url\">x</a></p>\n"))
  ;; Verbatim/escaped `[^1]' in headings stays in auto-ID; EOF `\ ' stays nbsp.
  (should (equal (djot-render-html "# Foo `[^1]` bar\n")
                 (concat "<section id=\"Foo-1-bar\">\n"
                         "<h1>Foo <code>[^1]</code> bar</h1>\n</section>\n")))
  (should (equal (djot-render-html "# Foo \\[^1] bar\n")
                 (concat "<section id=\"Foo-1-bar\">\n"
                         "<h1>Foo [^1] bar</h1>\n</section>\n")))
  (should (equal (djot-render-html "# `[^1]`\n")
                 (concat "<section id=\"1\">\n<h1><code>[^1]</code></h1>\n"
                         "</section>\n")))
  (should (equal (djot-render-html "# foo\\ ")
                 "<section id=\"foo\">\n<h1>foo&nbsp;</h1>\n</section>\n"))
  (should (equal (djot-render-html "# foo\\ \n")
                 "<section id=\"foo\">\n<h1>foo<br>\n</h1>\n</section>\n")))

(ert-deftest djot-test-r3-inline-and-observer-regressions ()
  "Regression tests for inline pairing, hardbreak, plain text, and observers."
  ;; Odd backslashes before `$$' still mark math in `djot--pair-code-end'.
  (should (equal (djot-render-html "{- \\$$`x`{=a-}\n")
                 (concat "<p><del> $<span class=\"math inline\">"
                         "\\(x\\)</span>{=a</del></p>\n")))
  (should (equal (djot-render-html "\\$$`x`{=html} =}\n")
                 (concat "<p>$<span class=\"math inline\">"
                         "\\(x\\)</span><mark>html} </mark></p>\n")))
  ;; Interior slice and table cell ends do not trigger EOF hardbreaks.
  (should (equal (djot-render-html "[a\\\t](u)\n")
                 "<p><a href=\"u\">a\\\t</a></p>\n"))
  (should (equal (djot-render-html "{_a\\\t_}\n")
                 "<p><em>a\\\t</em></p>\n"))
  (should (equal (djot-render-html "| a\\\t | b |\n")
                 "<table>\n<tr>\n<td>a\\</td>\n<td>b</td>\n</tr>\n</table>\n"))
  ;; Ambiguous `{_' / `{-' winning over attrs re-indexes interior markup.
  (should (equal (djot-render-html "p {-a=\"*b*\" x=1} -}\n")
                 (concat "<p>p <del>a=\u201c<strong>b</strong>\u201d "
                         "x=1} </del></p>\n")))
  (should (equal (djot-render-html "p {-a=\"x{.cls}\" y=1} -}\n")
                 (concat "<p>p <del>a=\u201c<span class=\"cls\">x</span>"
                         "\u201d y=1} </del></p>\n")))
  (should (equal (djot-render-html "p {-a=b}{.cls} -}\n")
                 "<p>p <del><span class=\"cls\">a=b}</span> </del></p>\n"))
  (should (equal (djot-render-html "[p]{_a=\"*b*\" x=1} _}\n")
                 (concat "<p>[p]<em>a=\u201c<strong>b</strong>\u201d "
                         "x=1} </em></p>\n")))
  ;; Stacked inline attributes followed by `{_k=v}' with and without `_}'.
  (should (equal (djot-render-html "foo{.a}{_x=y} _}\n")
                 "<p><span class=\"a\">foo</span><em>x=y} </em></p>\n"))
  (should (equal (djot-render-html "_foo_{.a}{_x=y} _}\n")
                 "<p><em class=\"a\">foo</em><em>x=y} </em></p>\n"))
  (should (equal (djot-render-html "foo{.a}{_x=y}\n")
                 "<p><span class=\"a\">foo</span>{_x=y}</p>\n"))
  (should (equal (djot-render-html "_foo_{.a}{_x=y}\n")
                 "<p><em class=\"a\">foo</em>{_x=y}</p>\n"))
  (let ((html (djot-render-html "[^a]{.x}{ _k=v}\n\n[^a]: note\n")))
    (should (string-search "class=\"x\" _k=\"v\"" html)))
  ;; Complete autolinks take precedence over outer unclosed brackets.
  (should (equal (djot-render-html "[<https://a.com/x]y](u)>\n")
                 (concat "<p>[<a href=\"https://a.com/x]y](u)\">"
                         "https://a.com/x]y](u)</a></p>\n")))
  (should (equal (djot-render-html "[^a<https://b.com/]x>\n")
                 (concat "<p>[^a<a href=\"https://b.com/]x\">"
                         "https://b.com/]x</a></p>\n")))
  (should (equal (djot-render-html "[a][<https://b.com/]x>\n")
                 (concat "<p>[a][<a href=\"https://b.com/]x\">"
                         "https://b.com/]x</a></p>\n")))
  ;; `djot--events-plain-text' preserves paired quotes and symbols.
  (should (string-search "<title>\u201cHello\u201d</title>"
                         (djot-export-html (djot-parse "# [\"Hello\"][]\n"))))
  (should (string-search "<title>:smile:</title>"
                         (djot-export-html (djot-parse "# :smile:\n"))))
  ;; Observer and `djot-block-at-point' coverage for footnote attrs, empty `>',
  ;; and heading parent-before-child ordering.
  (let* ((log nil)
         (obs (djot--make-observer
               (lambda (kind beg end &rest _)
                 (push (list 'block kind beg end) log))
               (lambda (kind &rest _)
                 (push (list 'inline kind) log))))
         (doc "{.note}\n[^1]: hello\n\n> hello\n>\n\n# *Head*\n")
         (parsed (djot--block-parse doc obs)))
    (djot--emit-ir-range (car parsed) 0 (length (car parsed))
                         (cdr parsed) nil (djot--make-pstate :ctx (cdr parsed)))
    (setq log (nreverse log))
    (should (equal (nth 0 log) '(block attributes 0 7)))
    (should (equal (nth 1 log) '(block footnote-definition 8 19)))
    (should (member '(block blockquote 21 30) log))
    (let ((hpos (cl-position-if
                 (lambda (e) (and (eq (car e) 'block) (eq (cadr e) 'heading)))
                 log))
          (spos (cl-position '(inline strong) log :test #'equal)))
      (should (and hpos spos (< hpos spos)))))
  (with-temp-buffer
    (insert "{.note}\n[^1]: hello\n")
    (djot-incremental-mode 1)
    (goto-char 1)
    (should (eq (plist-get (djot-block-at-point) :type) 'footnote-definition)))
  (with-temp-buffer
    (insert "> hello\n>\n")
    (djot-incremental-mode 1)
    (goto-char 9)
    (should (eq (plist-get (djot-block-at-point) :type) 'blockquote))))

(ert-deftest djot-test-differential-fuzz-regressions ()
  "Regression tests for bugs found by live differential fuzzing."
  ;; Tight list items suppress <p> even with paragraph attrs (balanced HTML).
  (should (equal (djot-render-html "- {.cls}\n  hello\n")
                 "<ul>\n<li>\nhello\n</li>\n</ul>\n"))
  (should (equal (djot-render-html "- {e=\"\"}\n p\n")
                 "<ul>\n<li>\np\n</li>\n</ul>\n"))
  ;; <ol> default attributes precede user attributes without duplicating start.
  (should (equal (djot-render-html "{.d}\nI. a\n")
                 "<ol type=\"I\" class=\"d\">\n<li>\na\n</li>\n</ol>\n"))
  (should (equal (djot-render-html "{start=5}\n3. a\n")
                 "<ol start=\"5\">\n<li>\na\n</li>\n</ol>\n"))
  ;; Tab after list markers (bullet, ordered, definition, task checkbox).
  (should (equal (djot-render-html "-\ta\n") "<ul>\n<li>\na\n</li>\n</ul>\n"))
  (should (equal (djot-render-html "1.\ta\n") "<ol>\n<li>\na\n</li>\n</ol>\n"))
  (should (equal (djot-render-html ":\ta\n")
                 "<dl>\n<dt>a</dt>\n<dd>\n</dd>\n</dl>\n"))
  (should (equal (djot-render-html "- [ ]\ta\n")
                 (concat "<ul class=\"task-list\">\n<li>\n"
                         "<input disabled=\"\" type=\"checkbox\"/>\na\n"
                         "</li>\n</ul>\n")))
  (should (equal (djot-render-html "-\t[ ] a\n")
                 "<ul>\n<li>\n[ ] a\n</li>\n</ul>\n"))
  ;; Definition list items opening directly with a same-line block.
  (should (equal (djot-render-html ": - a\n")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<ul>\n<li>\na\n</li>\n"
                         "</ul>\n</dd>\n</dl>\n")))
  (should (equal (djot-render-html ": # H\n")
                 "<dl>\n<dt></dt>\n<dd>\n<h1 id=\"H\">H</h1>\n</dd>\n</dl>\n"))
  (should (equal (djot-render-html ": 1. a\n")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<ol>\n<li>\na\n</li>\n"
                         "</ol>\n</dd>\n</dl>\n")))
  (should (equal (djot-render-html ": ||\n")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<table>\n<tr>\n<td></td>\n"
                         "</tr>\n</table>\n</dd>\n</dl>\n")))
  (should (equal (djot-render-html ": > q\n")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<blockquote>\n<p>q</p>\n"
                         "</blockquote>\n</dd>\n</dl>\n")))
  (should (equal (djot-render-html ": ---\n")
                 "<dl>\n<dt></dt>\n<dd>\n<hr>\n</dd>\n</dl>\n"))
  (should (equal (djot-render-html ": {.x}\n  p\n")
                 "<dl>\n<dt>p</dt>\n<dd>\n</dd>\n</dl>\n"))
  (should (equal (djot-render-html ": {.x}\n  - a\n")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<ul class=\"x\">\n<li>\n"
                         "a\n</li>\n</ul>\n</dd>\n</dl>\n")))
  ;; Tilde code fences also reject backticks in info strings.
  (should (equal (djot-render-html "~~~`\n") "<p>~~~<code></code></p>\n"))
  (should (equal (djot-render-html "~~~a`b\n") "<p>~~~a<code>b</code></p>\n"))
  (should (equal (djot-render-html "~~~a~b\n")
                 "<pre><code class=\"language-a~b\"></code></pre>\n")))

(ert-deftest djot-test-s2-tri-diff-regressions ()
  "Regression tests for Bucket 1 fixes found by 3-way differential testing."
  ;; Same-line nested list indentation baseline and inner code fence dedent.
  (should (equal (djot-render-html "- *\n  *\n")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n</li>\n"
                         "<li>\n</li>\n</ul>\n</li>\n</ul>\n")))
  (should (equal (djot-render-html "1. 2.\n  2.\n")
                 (concat "<ol>\n<li>\n<ol start=\"2\">\n<li>\n</li>\n"
                         "<li>\n</li>\n</ol>\n</li>\n</ol>\n")))
  (should (equal (djot-render-html ": :\n  :\n")
                 (concat "<dl>\n<dt></dt>\n<dd>\n<dl>\n<dt></dt>\n<dd>\n</dd>\n"
                         "<dt></dt>\n<dd>\n</dd>\n</dl>\n</dd>\n</dl>\n")))
  (should (equal (djot-render-html "- : ```\n    k\n")
                 (concat "<ul>\n<li>\n<dl>\n<dt></dt>\n<dd>\n"
                         "<pre><code>k\n</code></pre>\n</dd>\n</dl>\n"
                         "</li>\n</ul>\n")))
  ;; Tight outer list with loose inner list (HTML tight-stack) and blank lines
  ;; inside empty nested lists/footnotes not loosening the enclosing list.
  (should (equal (djot-render-html "- - \n\n   b\n")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n<p>b</p>\n</li>\n"
                         "</ul>\n</li>\n</ul>\n")))
  (should (equal (djot-render-html "- -\n\n b\n")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n</li>\n</ul>\n"
                         "b\n</li>\n</ul>\n")))
  (should (equal (djot-render-html "- [^m]:\n\n x\n")
                 "<ul>\n<li>\nx\n</li>\n</ul>\n"))
  ;; Document-order heading auto-IDs and forward implicit links in containers.
  (should (equal (djot-render-html "> # H\n# H\n")
                 (concat "<blockquote>\n<h1 id=\"H\">H</h1>\n</blockquote>\n"
                         "<section id=\"H-1\">\n<h1>H</h1>\n</section>\n")))
  (should (equal (djot-render-html "[Introduction][]\n\n> # Introduction\n")
                 (concat "<p><a href=\"#Introduction\">Introduction</a></p>\n"
                         "<blockquote>\n"
                         "<h1 id=\"Introduction\">Introduction</h1>\n"
                         "</blockquote>\n")))
  (should (equal (djot-render-html "[Introduction][]\n\n- # Introduction\n")
                 (concat "<p><a href=\"#Introduction\">Introduction</a></p>\n"
                         "<ul>\n<li>\n"
                         "<h1 id=\"Introduction\">Introduction</h1>\n"
                         "</li>\n</ul>\n")))
  (should (equal (djot-render-html
                  "[Introduction][]\n\n[^n]: # Introduction\n")
                 "<p><a href=\"#Introduction\">Introduction</a></p>\n"))
  ;; Wider div closer upgrades across narrower inner div; equal closes one.
  (should (equal (djot-render-html "::::\n:::\n::::\nb\n")
                 "<div>\n<div>\n</div>\n</div>\n<p>b</p>\n"))
  ;; Table separator cell trailing horizontal whitespace.
  (should (equal (djot-render-html "|a|\n|- |\n")
                 "<table>\n<tr>\n<th>a</th>\n</tr>\n</table>\n"))
  (should (equal (djot-render-html "|- |\n")
                 "<table>\n</table>\n"))
  ;; Unclosed inline and display math spans extend to end of inline slice.
  (should (equal (djot-render-html "$`\n")
                 "<p><span class=\"math inline\">\\(\\)</span></p>\n"))
  (should (equal (djot-render-html "$$`x\n")
                 "<p><span class=\"math display\">\\[x\\]</span></p>\n"))
  ;; Inline `{_k=v}' / `{-k=v}' stay literal (space `{ _k=v}' attaches attrs);
  ;; block attributes still accept `_'-prefixed keys.
  (should (equal (djot-render-html "{_k=v}\nhi\n")
                 "<p _k=\"v\">hi</p>\n"))
  (should (equal (djot-render-html "a{_=v} `c`{-=v} a{ _=v}\n")
                 "<p>a{_=v} <code>c</code>{-=v} <span _=\"v\">a</span></p>\n")))

(ert-deftest djot-test-s4-cold-branch-coverage ()
  "Exercise cold branches identified by S4 coverage analysis."
  ;; 1. Binary search in `djot--slice-map-pos' (n > 8, both start and end-p).
  (let* ((lines (cl-loop for i from 0 below 12
                         collect (format "> line%02d *w%02d*" i i)))
         (doc (concat (mapconcat #'identity lines "\n") "\n"))
         (parsed (djot--block-parse doc))
         (blocks (car parsed))
         (para (cl-find 'paragraph blocks :key #'djot--ir-kind))
         (smap (djot--slice-map-create (djot-t--ir-slices para))))
    (should (vectorp smap))
    (should (> (length smap) 8))
    (dotimes (i (length smap))
      (let* ((seg (aref smap i))
             (lbeg (aref seg 0))
             (lend (aref seg 1))
             (rbeg (aref seg 2)))
        (should (= (djot--slice-map-pos smap lbeg nil) rbeg))
        (should (= (djot--slice-map-pos smap (1+ lbeg) nil) (1+ rbeg)))
        (should (= (djot--slice-map-pos smap lend t) (+ rbeg (- lend lbeg))))))
    ;; Also check `djot-t--ir-slices' on heading, code, term, caption, orphan.
    (let* ((mix (concat "# H\n\n^ orph\n\n```\nc\n```\n\n: t\n\n  b\n\n"
                        "|a|\n|-|\n\n^ cap\n"))
           (bs (car (djot--block-parse mix)))
           (tbl (cl-find 'table bs :key #'djot--ir-kind))
           (cap (and tbl (djot--table-meta-caption (djot--ir-meta tbl)))))
      (should cap)
      (should (consp (djot-t--ir-slices cap)))
      (dolist (k '(heading code term orphan-caption))
        (let ((ir (cl-find k bs :key #'djot--ir-kind)))
          (should ir)
          (should (consp (djot-t--ir-slices ir)))))))
  ;; 2. `djot--cstack-matching-div' does not cross blockquote or footnote-def.
  (should (equal (djot-render-html ":::\n> :::\n:::\n")
                 "<div>\n<blockquote>\n<div>\n</div>\n</blockquote>\n</div>\n"))
  (should (equal (djot-render-html ":::\n> a\n> :::\n> b\n:::\n")
                 (concat "<div>\n<blockquote>\n<p>a\n:::\nb</p>\n"
                         "</blockquote>\n</div>\n")))
  (should (equal (djot-render-html ":::\n> a\n>\n> :::\n> b\n:::\n")
                 (concat "<div>\n<blockquote>\n<p>a</p>\n<div>\n<p>b</p>\n"
                         "</div>\n</blockquote>\n</div>\n")))
  (let ((html (djot-render-html
               ":::\na[^n]\n\n[^n]: note\n  :::\n  more\n:::\n")))
    (should (string-search "<div>\n<p>a<a id=\"fnref1\"" html))
    (should (string-search "<p>note\n:::\nmore" html)))
  ;; 3. `djot--events-plain-text' across smart punctuation, breaks, symbols.
  (let* ((src "# A\nB\\\nC\\ 'hi' \"yo\" ... -- --- :smile:\n")
         (html (djot-render-html src))
         (page (djot-export-html src)))
    (should (string-search "<h1>" html))
    (should (string-search "id=\"A-B" html))
    (should (string-search "<title>A B C\u00a0\u2018hi\u2019" page))
    (should (string-search "\u2026 \u2013 \u2014 :smile:</title>" page)))
  ;; 4. Upper-roman / upper-alpha list disambiguation (`I.\nA.' and `A.\nI.').
  (should (equal (djot-render-html "I.\nA.\n")
                 (concat "<ol start=\"9\" type=\"A\">\n"
                         "<li>\n</li>\n<li>\n</li>\n</ol>\n")))
  (should (equal (djot-render-html "A.\nI.\n")
                 "<ol type=\"A\">\n<li>\n</li>\n<li>\n</li>\n</ol>\n"))
  ;; 5. Definition list empty term opening blocks directly & pred-only `:'.
  (dolist (src '(": > q\n" ": :::\n  x\n  :::\n" ": ^ cap\n"
                 ": # H\n" ": ---\n" ": ```\n  c\n  ```\n"
                 ": |a|\n  |-|\n" ">   \n> text\n"
                 "- a\n\n: term\n\n  body\n"))
    (should (equal (djot-render-html src)
                   (djot-render-html (djot-parse src)))))
  ;; 6. `djot--make-observer' dispatch on all four event kinds.
  (let ((seen nil))
    (let ((obs (djot--make-observer
                (lambda (&rest a) (push (cons 'block a) seen))
                (lambda (&rest a) (push (cons 'inline a) seen))
                (lambda (&rest a) (push (cons 'def a) seen))
                (lambda (&rest a) (push (cons 'ref a) seen)))))
      (funcall obs 'block 1)
      (funcall obs 'inline 2)
      (funcall obs 'def 3)
      (funcall obs 'ref 4)
      (should (equal (nreverse seen)
                     '((block 1) (inline 2) (def 3) (ref 4))))))
  ;; 7. Table cell map edge cases (escaped pipe & whitespace-only cell).
  (with-temp-buffer
    (insert "| \\| |  |\n|-|-|\n")
    (djot-incremental-mode 1)
    (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
    (goto-char 1)
    (should (eq (plist-get (djot-block-at-point) :type) 'table)))
  ;; 8. Pull-resume across tight list + blockquote / div (`djot--html-resume').
  (dolist (src '("- > a\n" "- :::\n  x\n  :::\n"))
    (let* ((full (djot-render-html src))
           (p (djot-parser-create src))
           (prefix nil))
      ;; Consume through `(start blockquote ...)' / `(start div ...)'.
      (dotimes (_ 3) (push (djot-parser-next p) prefix))
      (let* ((head-html (djot-render-html (nreverse prefix)))
             (tail-html (djot-render-html p)))
        (should (equal (concat head-html tail-html) full)))))
  ;; 10. Incremental empty code block edit, CRLF list, and quote fallback.
  (with-temp-buffer
    (insert "```\nabc\n```\n")
    (djot-incremental-mode 1)
    (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
    (delete-region 5 9)
    (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
    (goto-char 5)
    (insert "xyz\n")
    (should (equal (djot-buffer-events) (djot-parse (buffer-string)))))
  (with-temp-buffer
    (insert "- alpha\r\n- beta\r\n")
    (djot-incremental-mode 1)
    (goto-char 3)
    (insert "A")
    (should (equal (djot-buffer-events) (djot-parse (buffer-string)))))
  (with-temp-buffer
    (insert "> line1\n> line2")
    (djot-incremental-mode 1)
    (goto-char (point-max))
    (insert "!")
    (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
    ;; Strip `> ' from second line to exercise `djot--edit-strip-container' nil.
    (goto-char 9)
    (delete-char 2)
    (should (equal (djot-buffer-events) (djot-parse (buffer-string)))))
  ;; 11. Nested definition list edit skipping nested `definition' events.
  (with-temp-buffer
    (insert ": a\n\n  : b\n\n    c\n\n: d\n\n  e\n")
    (djot-incremental-mode 1)
    (goto-char (1- (point-max)))
    (insert "2")
    (should (equal (djot-buffer-events) (djot-parse (buffer-string))))))

(ert-deftest djot-test-block-id-scope ()
  "Reserve real block IDs in notes, but not paragraph continuations."
  (dolist (doc '("# H\n\n[^n]\n\n[^n]: {#H}\n  p"
                 "[H][][^n]\n\n[^n]: {#H}\n  p\n\n# H"))
    (let ((html (djot-render-html doc)))
      (should (string-search "<section id=\"H-1\">" html))
      (should (string-search "<p id=\"H\">p" html))
      (when (string-prefix-p "[" doc)
        (should (string-search "href=\"#H-1\"" html)))))
  (should (string-search "<section id=\"H-1\">"
                         (djot-render-html "# H\n\n[^n]: {#H}\n  p")))
  (dolist (doc '("# H\n\np\n{#H}" "[H][]\n\np\n{#H}text\n\n# H"))
    (should (string-search "<section id=\"H\">" (djot-render-html doc)))))

(ert-deftest djot-test-container-escaped-space ()
  "Keep an escaped space at EOF across direct and lazy continuations."
  (dolist (prefix '(": " ": first\n  " ": first\n" "> # first\n"))
    (let ((doc (concat prefix "x\\ ")))
      (should (string-search "x&nbsp;" (djot-render-html doc)))
      (dolist (suffix '("\n" "\r\n"))
        (should (string-search "x<br>" (djot-render-html
                                        (concat doc suffix)))))))
  (should (string-search "<dt>x\\</dt>" (djot-render-html ": x\\\\ "))))

(ert-deftest djot-test-container-prefix-boundaries ()
  "Restart prefix checks after a quote or a change of div width."
  (should (equal (djot-render-html "- - > - - -\n")
                 (concat "<ul>\n<li>\n<ul>\n<li>\n<blockquote>\n<hr>\n"
                         "</blockquote>\n</li>\n</ul>\n</li>\n</ul>\n")))
  (should (equal (djot-render-html "::::\n> :::\n> ::::\n\nz\n::::\n")
                 (concat "<div>\n<blockquote>\n<div>\n</div>\n"
                         "</blockquote>\n<p>z</p>\n</div>\n")))
  ;; A wider fence with no exact match closes the nearest of two ties.
  (should (equal (djot-render-html "::: a\n::: b\n::::\nx")
                 (concat "<div class=\"a\">\n<div class=\"b\">\n</div>\n"
                         "<p>x</p>\n</div>\n")))
  (should (equal (djot-render-html ":::: x\n::: y\n::: z\n::::\nout\n")
                 (concat "<div class=\"x\">\n<div class=\"y\">\n"
                         "<div class=\"z\">\n</div>\n</div>\n</div>\n"
                         "<p>out</p>\n")))
  (should (equal (djot-render-html
                  "::: a\n::: b\n:::\n- > - a\n  >   b\n:::\n")
                 (concat "<div class=\"a\">\n<div class=\"b\">\n</div>\n"
                         "<ul>\n<li>\n<blockquote>\n<ul>\n<li>\na\nb\n"
                         "</li>\n</ul>\n</blockquote>\n</li>\n</ul>\n"
                         "</div>\n"))))

(ert-deftest djot-test-html-attribute-case ()
  "Fold HTML name collisions without rewriting Djot event attributes."
  (let ((case-fold-search t)
        (lower '(("class" . "a") ("id" . "b"))))
    (should (eq (djot--html-attrs lower) lower)))
  (let* ((text "x{.a CLASS=b .c}")
         (events (djot-parse text))
         (saved (copy-tree events t)))
    (should (member '(start span (("class" . "a c") ("CLASS" . "b")) nil)
                    events))
    (should (equal events (djot-parse "x{.a .c CLASS=b}")))
    (should (equal (djot-render-html events)
                   "<p><span class=\"a c b\">x</span></p>\n"))
    (should (equal events saved)))
  (dolist (pair
           '(("x{Data-x=a DATA-X=b}" .
              "<p><span Data-x=\"a\">x</span></p>\n")
             ("x{Data-x=a data-x=b}" .
              "<p><span data-x=\"b\">x</span></p>\n")
             ("x{CLASS=b class=\"\"}" .
              "<p><span class=\"b\">x</span></p>\n")
             ("[x](u){HREF=v}" . "<p><a href=\"u\">x</a></p>\n")
             ("[x](u){HREF=v href=w}" . "<p><a href=\"w\">x</a></p>\n")
             ("![x](u){ALT=y SRC=v}" .
              "<p><img alt=\"x\" src=\"u\"></p>\n")
             ("{START=5}\n3. x" . "<ol start=\"3\">\n<li>\nx\n</li>\n</ol>\n")
             ("$`x`{CLASS=b .c}" .
              "<p><span class=\"math inline b c\">\\(x\\)</span></p>\n")))
    (let* ((doc (car pair))
           (events (djot-parse doc))
           (saved (copy-tree events t)))
      (should (equal (djot-render-html doc) (cdr pair)))
      (should (equal (djot-render-html events) (cdr pair)))
      (should (equal events saved))))
  (should (string-prefix-p "<ul class=\"task-list b\">\n"
                           (djot-render-html "{CLASS=b}\n- [ ] x")))
  (should (string-prefix-p "<ul class=\"task-list b c\">\n"
                           (djot-render-html "{CLASS=b .c}\n- [ ] x"))))

(ert-deftest djot-test-html-attribute-case-anchors ()
  "Keep generated targets, link aliases and footnote IDs intact."
  (with-temp-buffer
    ;; A local alphabet cannot change the HTML spelling of ID.
    (let ((table (copy-case-table (standard-case-table))))
      (set-case-syntax-pair ?I ?z table)
      (set-case-table table)
      (should (equal (djot-render-html "{#X ID=Y}\np")
                     "<p id=\"X\">p</p>\n"))))
  (should (equal (djot-render-html "> {ID=X}\n> # H\n\n[H][]")
                 (concat "<blockquote>\n<h1 id=\"H\">H</h1>\n</blockquote>\n"
                         "<p><a href=\"#H\">H</a></p>\n")))
  (should (equal (djot-render-html "{ID=X}\n# H\n\n[H][]")
                 (concat "<section id=\"H\">\n<h1 ID=\"X\">H</h1>\n"
                         "<p><a href=\"#H\">H</a></p>\n</section>\n")))
  (let ((html (djot-render-html "[^n]{#fn1}\n\n[^n]: note")))
    (should (string-search "<li id=\"fn1\">" html))
    (should-not (string-search "<sup id=\"fn1\">" html)))
  (let ((doc (concat "[^n]{#x ID=y HREF=u ROLE=v .a CLASS=b} "
                     "[^n]{ID=z #w}\n\n[^n]: note")))
    (should (string-prefix-p
             (concat "<p><a id=\"fnref1\" href=\"#fn1\" role=\"doc-noteref\""
                     " class=\"a b\"><sup id=\"x\">1</sup></a> "
                     "<a href=\"#fn1\" role=\"doc-noteref\" id=\"w\">"
                     "<sup>1</sup></a></p>\n")
             (djot-render-html doc)))))

(ert-deftest djot-test-export-html-partial-pull ()
  "Export the same unread body with and without an explicit page title."
  (dolist (doc '("# X\n\n## Y\n\n# Z" "1. a\n   > b" "|a|\n|-|\n|x|"
                 "![a *b* ![c](u)](v) after"
                 "A[^a]\n\nB[^b]\n\n[^a]: x\n[^b]: y"))
    (dotimes (n (1+ (length (djot-parse doc))))
      (let* ((fragment (djot-test--render-rest doc n))
             (body (concat "<body>\n" fragment "</body>\n")))
        (dolist (opts '(nil (:title "given")))
          (let ((parser (djot-parser-create doc)))
            (dotimes (_ n) (djot-parser-next parser))
            (ert-info ((format "%S after %d events %S" doc n opts))
              (should (string-search body (djot-export-html parser opts)))
              (should-not (djot-parser-next parser))
              (should (equal (djot-render-html parser) ""))))))))
  (let ((parser (djot-parser-create "# X\n\n## Y\n\n# Z & *W*")))
    (dotimes (_ 2) (djot-parser-next parser))
    (should (string-search "<title>Z &amp; W</title>"
                           (djot-export-html parser)))))

(ert-deftest djot-test-quote-prefix-and-lazy-heading ()
  "An empty quote and a lazy heading still obey their prefix boundaries."
  (should (equal (djot-render-html ">\t\t\n")
                 "<blockquote>\n</blockquote>\n"))
  (should (equal (djot-render-html "> # h\ntext\n")
                 (concat "<blockquote>\n<h1 id=\"h-text\">h\ntext</h1>\n"
                         "</blockquote>\n")))
  (with-temp-buffer
    (insert "> a\n> b")
    (djot-incremental-mode 1)
    (djot-source-path-at-point)
    (goto-char 4)
    (insert "x")
    (should (equal (djot-buffer-events) (djot-parse "> ax\n> b")))))

(ert-deftest djot-test-multiline-attribute-prefix ()
  "Require the container prefix on attribute continuation lines."
  (should (member '(start paragraph (("class" . "x b")) nil)
                  (djot-parse "- {.x\n  .b}\n  ab\n")))
  (should (member '(start paragraph (("class" . "a b")) nil)
                  (djot-parse "- > - {.a\n  >    .b}\n  >   text")))
  (should (equal (djot-render-html "> {.x\n .b}\n> ab\n")
                 "<blockquote>\n<p>\nab</p>\n</blockquote>\n")))

(ert-deftest djot-test-definition-with-invisible-first-block ()
  "A reference definition alone is a body preceded by an empty term."
  (dolist (source '(": [r]: /u\n" ": [^n]: fn\n"))
    (should (equal (djot-render-html source)
                   "<dl>\n<dt></dt>\n<dd>\n</dd>\n</dl>\n"))))

(ert-deftest djot-test-inline-slice-boundaries ()
  "Keep markers inside their slice, including cells with escaped pipes."
  (let ((ctx (cdr (djot--block-parse ""))))
    (should (equal (djot-t--parse-inlines "plain!" ctx 1 4) '((str "lai"))))
    (should (equal (djot-t--parse-inlines "..." ctx 0 2) '((str "..")))))
  (should (equal (djot-render-html "{---}") "<p><del>-</del></p>\n"))
  (with-temp-buffer
    (insert "|\\||\n")
    (goto-char 3)
    (should (equal (car (last (djot-source-path-at-point)))
                   '(:type table-cell :beg 3 :end 4)))))

(ert-deftest djot-test-heading-separator-limits ()
  "Treat both ends of the Unicode ranges as ID separators."
  (let ((doc "# A\u2000B\u200aC\ufeffD"))
    (should (equal (car (djot-parse doc))
                   '(start section (("id" . "A-B-C-D")) nil)))))

(ert-deftest djot-test-caption-escaped-space ()
  "The multibyte caption cache retains an escaped space only at EOF."
  (let ((doc "|a|\n^ 中\\ "))
    (should (string-search "<caption>中&nbsp;</caption>"
                           (djot-render-html doc)))
    (should (string-search "<caption>中<br>\n</caption>"
                           (djot-render-html (concat doc "\n"))))))

(ert-deftest djot-test-link-label-edges ()
  "Empty labels and failed attribute scans preserve event boundaries."
  (should (equal (djot-parse "[]()")
                 '((start paragraph nil nil) (start link nil (:href ""))
                   (end link) (end paragraph))))
  ;; The closing bracket immediately follows the end of the comment.
  (should (equal (djot-render-html "[a{%b%](u)")
                 "<p><a href=\"u\">a{%b%</a></p>\n")))

(ert-deftest djot-test-attribute-groups-in-gaps ()
  "Join groups after a run without attaching them to previous fragments."
  (should (equal (djot-render-html "**x*y{}z{%c%}{.a}*")
                 (concat "<p><strong><strong>x</strong>y"
                         "<span class=\"a\">z</span></strong></p>\n")))
  (should (equal (djot-render-html "p {_k=v_}{.a}")
                 "<p>p <em class=\"a\">k=v</em></p>\n")))

(ert-deftest djot-test-html-flush-boundaries ()
  "Preserve a note's last paragraph and a list item's final newline."
  ;; Event 1024 ends a paragraph just before its backlink is inserted.
  (let ((html (djot-render-html
               (concat "A[^n]\n\n[^n]: " (make-string (* 3 1016) ?.) "\n"))))
    (should (string-suffix-p
             (concat "…<a href=\"#fnref1\" role=\"doc-backlink\">"
                     "\u21a9\ufe0e</a></p>\n</li>\n</ol>\n</section>\n")
             html)))
  ;; Here the item opener was flushed and only an empty raw block follows.
  (should (string-suffix-p
           "<ul>\n<li>\n</li>\n</ul>\n"
           (djot-render-html
            (concat (make-string (* 3 1020) ?.) "\n\n- ~~~ =html\n  ~~~"))))
  (should (string-search
           "\nx<a href=\"#fnref1\" role=\"doc-backlink\">"
           (djot-render-html "A[^n]\n\n[^n]: ~~~ =html\n  x</p>\n  ~~~"))))

(ert-deftest djot-test-html-handoff-siblings ()
  "Resume at the right nesting level before rendering a sibling."
  (should (equal (djot-test--render-rest "1. |a|\n   |-|" 7)
                 "</tr>\n</table>\n</li>\n</ol>\n"))
  (should (equal (djot-test--render-rest "- ::: x\n  a\n  :::\n  b" 7)
                 "b\n</li>\n</ul>\n"))
  (let ((doc "![a ![b](u)\nc\\\n:smile:\"d\"`<q>`{=html}](v) z"))
    (should (equal (djot-render-html doc)
                   (concat "<p><img alt=\"a b\nc\n:smile:d&lt;q&gt;\" "
                           "src=\"v\"> z</p>\n")))
    (should (equal (djot-test--render-rest doc 2) " z</p>\n"))))

(ert-deftest djot-test-export-title-fallback ()
  "Prefer the first nonempty H1 and otherwise the first nonempty heading."
  (should (string-search "<title>B</title>"
                         (djot-export-html "## B\n\n## C")))
  (should (string-search "<title>Z</title>"
                         (djot-export-html "#\n\n# Z")))
  (should (string-search "<title></title>"
                         (djot-export-html "# Z" '(:title nil)))))

(ert-deftest djot-test-list-item-escaped-eof-edit ()
  "A local item edit keeps just one escaped space at EOF."
  (with-temp-buffer
    (insert "- a x\\   ")
    (djot-incremental-mode 1)
    (djot-buffer-events)
    (let ((ctx (djot-t--ctx)))
      (goto-char 5)
      (insert "Y")
      (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
      (should (eq ctx (djot-t--ctx))))))

(ert-deftest djot-test-prose-span-final-lf ()
  "A replacement reaching EOF may consume the last paragraph's LF."
  (with-temp-buffer
    (insert "a\n\nb\n")
    (djot-incremental-mode 1)
    (djot-buffer-events)
    (let ((ctx (djot-t--ctx)))
      (combine-change-calls 1 (point-max)
        (erase-buffer)
        (insert "a\n\nba"))
      (should (equal (djot-buffer-events) (djot-parse (buffer-string))))
      (should (eq ctx (djot-t--ctx))))))

(ert-deftest djot-test-prose-heading-damage ()
  "Inserting a heading marker can affect a link in a later paragraph."
  (with-temp-buffer
    (insert "H\n\n[H][]")
    (djot-incremental-mode 1)
    (djot--edit-take-damage)
    (goto-char 1)
    (insert "# ")
    (should-not (djot--edit-provisional-damage 1 3))
    (should (member '(start link nil (:href "#H"))
                    (djot-buffer-events)))))

(ert-deftest djot-test-adjacent-link-ranges ()
  "Half-open siblings do not form an ancestor chain at their shared edge."
  (with-temp-buffer
    (insert "[a](u)[b](v)!")
    (djot-incremental-mode 1)
    (let ((rows (cdr (djot--source-index 1 (point-max) 'paragraph))))
      (should-not (djot--srow-parent (aref rows 1))))
    (goto-char 1)
    (should (equal (car (last (djot-source-path-at-point)))
                   '(:type link :beg 1 :end 7 :open (1 . 2) :close (3 . 7))))
    (goto-char 7)
    (should (equal (car (last (djot-source-path-at-point)))
                   '(:type link :beg 7 :end 13 :open (7 . 8) :close (9 . 13))))
    (goto-char 13)
    (should (equal (mapcar (lambda (x) (plist-get x :type))
                           (djot-source-path-at-point))
                   '(paragraph)))))

(ert-deftest djot-test-nested-label-offsets ()
  "Restore the outer target after a nested image across CRLF and prefixes."
  (with-temp-buffer
    (insert "> [a *中*\r\n> ![\"b\"](p) `c`{%x%}][]\r\n\r\n[a 中 b c]: /t")
    (djot-incremental-mode 1)
    (should (member '(start link nil (:href "/t"))
                    (djot-buffer-events)))
    (goto-char 16)
    (let ((path (djot-source-path-at-point)))
      (should (member '(:type link :beg 3 :end 34
                        :open (3 . 4) :close (31 . 34))
                      path))
      (should (equal (car (last path))
                     '(:type image :beg 13 :end 22
                       :open (13 . 15) :close (18 . 22)))))
    (goto-char 24)
    (should (equal (car (last (djot-source-path-at-point)))
                   '(:type code :beg 23 :end 31
                     :open (23 . 24) :close (25 . 31)))))
  ;; The unfinished strong opener inside emphasis cannot escape its frame.
  (with-temp-buffer
    (insert "- [α _b\n  *c_ d*](u)")
    (goto-char 12)
    (should (equal (car (last (djot-source-path-at-point)))
                   '(:type emphasis :beg 6 :end 14
                     :open (6 . 7) :close (13 . 14))))
    (goto-char 14)
    (should (eq (plist-get (car (last (djot-source-path-at-point))) :type)
                'link))))

(ert-deftest djot-test-multiline-term-spaces ()
  "Keep whitespace before internal breaks, even in a lazy continuation."
  (dolist (prefix '(": " "- : "))
    (let ((doc (concat prefix "`x \ny`")))
      (should (member '(str "x \ny") (djot-parse doc)))
      (should (string-search "<code>x \ny</code>" (djot-render-html doc)))))
  (should (equal (djot-render-html ": a \n  b\t\n  c  ")
                 "<dl>\n<dt>a \nb\t\nc</dt>\n<dd>\n</dd>\n</dl>\n"))
  (with-temp-buffer
    (insert ": `中 \r\n  y`  ")
    (djot-incremental-mode 1)
    (goto-char 5)
    (should (member '(:type code :beg 3 :end 12
                      :open (3 . 4) :close (11 . 12))
                    (djot-source-path-at-point)))
    (delete-char 1)
    (should (member '(str "中\ny") (djot-buffer-events)))
    (insert " ")
    (should (member '(str "中 \ny") (djot-buffer-events)))))

(ert-deftest djot-test-nested-reference-scope ()
  "Resolve nested references with the same aliases before and after a heading."
  (let* ((s "[a[[*x*][]][]][]")
         (doc (concat s "\n\n# *ax*\n\n" s))
         (links (cl-loop for e in (djot-parse doc)
                         when (and (eq (car e) 'start)
                                   (eq (cadr e) 'link))
                         collect (plist-get (nth 3 e) :href))))
    (should (equal links '("#ax" nil nil "#ax" nil nil))))
  (let ((doc (concat "[left[[*x*][]{#id}][]{.mid}right][]{.a}\n\n"
                     "{.ref}\n[x]: /inside\n[leftxright]: /outside")))
    (should (equal (djot-render-html doc)
                   (concat "<p><a href=\"/outside\" class=\"a\">left"
                           "<a href=\"/inside\" class=\"ref mid\">"
                           "<a href=\"/inside\" class=\"ref\" id=\"id\">"
                           "<strong>x</strong></a></a>right</a></p>\n"))))
  (let ((doc "![a [[ x *y* ][]][] z][]\n\n[x y]: /p"))
    (should (equal (plist-get (nth 3 (nth 1 (djot-parse doc))) :reference)
                   "a x y z"))
    (should (equal (djot-render-html (concat doc "\n[a x y z]: /outer"))
                   "<p><img alt=\"a  x y  z\" src=\"/outer\"></p>\n"))))

(ert-deftest djot-test-heading-breaks ()
  "Recognize hard breaks before extracting a heading's ID and label."
  (dolist (gap '("" " " "\t" " \t "))
    (let* ((doc (concat "# a\\" gap "\r\n# b\n\n[a b][]"))
           (page (djot-export-html doc)))
      (should (string-search "<title>a b</title>" page))
      (should (string-search "<section id=\"a-b\">" page))
      (should (string-search "<h1>a<br>\nb</h1>" page))
      (should (string-search "<a href=\"#a-b\">a b</a>" page))))
  ;; A literal backslash followed by a soft break stays in the label.
  (should (equal (djot-render-html "# a\\\\\nb\n\n[a b][] [x][a\\ b]")
                 (concat "<section id=\"a-b\">\n<h1>a\\\nb</h1>\n"
                         "<p><a>a b</a> <a href=\"#a-b\">x</a></p>\n"
                         "</section>\n"))))

(ert-deftest djot-test-multiline-heading-spaces ()
  "Keep whitespace before an internal break, including in verbatim text."
  (dolist (prefix '("# " "> # "))
    (let ((doc (concat prefix "`x \ny`")))
      (should (member '(str "x \ny") (djot-parse doc)))
      (should (string-search "<code>x \ny</code>" (djot-render-html doc)))))
  (should (equal (djot-render-html "# a  \r\n# b\t\r\n# c   ")
                 (concat "<section id=\"a-b-c\">\n"
                         "<h1>a  \nb\t\nc</h1>\n</section>\n")))
  (with-temp-buffer
    (insert "# `中 \r\n# y`  ")
    (djot-incremental-mode 1)
    (goto-char 5)
    (should (member '(:type code :beg 3 :end 12
                      :open (3 . 4) :close (11 . 12))
                    (djot-source-path-at-point)))
    (delete-char 1)
    (should (member '(str "中\ny") (djot-buffer-events)))
    (insert " ")
    (should (member '(str "中 \ny") (djot-buffer-events)))))

(ert-deftest djot-test-heading-break-edit ()
  "References on both sides follow a heading whose break type changes."
  (with-temp-buffer
    (insert "[a b][]\n\n# a\nb\n\n[a b][]")
    (djot-incremental-mode 1)
    (dolist (op '(initial hard soft))
      (goto-char (point-min))
      (search-forward "# a")
      (let ((heading (line-beginning-position)))
        (pcase op
          ('hard (insert "\\"))
          ('soft (delete-char 1)))
        (ignore heading)
        (djot-test--check-buffer-events)))))

(ert-deftest djot-test-handoff-independent-cursors ()
  "Interleave a deep heading and attributed math before rendering both."
  (let ((head (djot-parser-create "####### H"))
        (math (djot-parser-create "$$`x&y`{.m}")))
    (djot-parser-next head)
    (funcall math)
    (djot-parser-next head)
    (should (equal (djot-render-html math)
                   "<span class=\"math display m\">\\[x&amp;y\\]</span></p>\n"))
    (should (equal (djot-render-html head) "H</h7>\n</section>\n"))
    (should-not (funcall head))
    (should-not (djot-parser-next math))))

(ert-deftest djot-test-export-title-options ()
  "Respect a supplied fallback instead of the file or buffer name."
  (let ((src (make-temp-file "djot-title-" nil ".dj" "body"))
        (dst (make-temp-file "djot-title-" nil ".html"))
        (opts '(:default-title "A & B")))
    (unwind-protect
        (with-temp-buffer
          (insert "body")
          (djot-export dst opts)
          (let ((page (with-temp-buffer
                        (insert-file-contents dst)
                        (buffer-string))))
            (should (string-search "<title>A &amp; B</title>" page))
            (djot-export-file src dst opts)
            (with-temp-buffer
              (insert-file-contents dst)
              (should (equal page (buffer-string))))))
      (delete-file src)
      (delete-file dst))))

(ert-deftest djot-test-reference-whitespace-slices ()
  "Definition slices and inline labels must normalize to the same key."
  (dolist (s '("" " " "\t\n" " 中" "中 " "一 二" "一  二" "一\t \r二"
               " A\n  乙  C " "a\u00a0b" "A B\t C D "))
    (let* ((key (mapconcat #'identity (split-string s "[ \t\r\n]+" t) " "))
           (src (concat "前[" s "]: 后")))
      (should (equal key (djot--normalize-ref s)))
      (should (equal key (djot--normalize-ref src 2 (+ 2 (length s)))))))
  (let ((doc "[中文 名][] [^脚 注]\n\n[ 中文\t 名 ]: /u\n\n[^脚  注]: note"))
    (should (string-search "href=\"/u\"" (djot-render-html doc)))
    (should (member '(str "note") (djot-parse doc)))))

(ert-deftest djot-test-table-path-on-edit ()
  "Collect rows on demand, publishing only after the entire edit succeeds."
  (with-temp-buffer
    (insert "前文\n\n| a | b |\n|:-|:-|\n| *中* | x\\|y |\n\n^ [cap](u)\n")
    (djot-incremental-mode 1)
    (let* ((snapshot (djot-buffer-events))
           (saved (copy-tree snapshot t))
           (ctx (djot-t--ctx))
           (emit (symbol-function 'djot--emit-table-ir))
           (calls 0))
      (goto-char 2)
      (insert "x")
      (search-forward "中")
      (insert "文")
      ;; The dirty table precedes the paragraph in the refresh queue.
      (djot-test--interrupt-refresh 'djot--edit-reparse 2)
      (should-not (djot-t--paths))
      (cl-letf (((symbol-function 'djot--emit-table-ir)
                 (lambda (&rest args)
                   (cl-incf calls)
                   (apply emit args))))
        (should (memq 'strong (djot-test--path-types
                               (djot-source-path-at-point))))
        (should (= 1 calls)))
      (should (eq ctx (djot-t--ctx)))
      (let ((beg (plist-get (djot-block-at-point) :beg)))
        (should (equal (gethash (aref (djot-t--blocks) 1) (djot-t--paths))
                       (djot--source-index beg (point-max) 'table))))
      (insert "z")
      (djot-test--check-buffer-events)
      (should (zerop (hash-table-count (djot-t--paths))))
      (should (equal saved snapshot))))
  (with-temp-buffer
    (insert "| a |")
    (djot-incremental-mode 1)
    (djot-buffer-events)
    (erase-buffer)
    (should-not (djot-source-path-at-point))
    (should-not (djot-buffer-events))))

(ert-deftest djot-test-long-reference-labels ()
  "Keep definition and inline keys equal across scripts and whitespace."
  (dolist (n '(11 12 13 63 64 65 1411))
    (let ((key (concat (make-string (- n 4) ?a) " end")))
      (dolist (prefix '("" "中 "))
        (let* ((doc (concat prefix "[" key "][] [^" key "]\n\n"
                            "[" key "]: /u\n\n[^" key "]: note"))
               (events (djot-parse doc)))
          (should (member '(start link nil (:href "/u")) events))
          (should (member (list 'footnote-ref key nil) events))
          (should (member '(str "note") events))))))
  ;; An earlier quoted bracket can precede whitespace that needs folding.
  (dolist (name '("中文 a\\]b  continued" "含空白的长标签    text\tend"
                  "x\\] escaped  text" "ab\u00a0cd  efghijkl"))
    (let ((key (mapconcat #'identity (split-string name "[ \t\r\n]+" t) " ")))
      (dolist (end '("]" "x" ""))
        (let* ((src (concat "前[ " name "\t" end))
               (limit (- (length src) (length end))))
          (should (equal (djot--normalize-ref src 2 limit) key)))))))

(ert-deftest djot-test-autolink-label-boundaries ()
  "Treat complete autolinks as atomic tokens inside or after open brackets."
  (should (equal (djot-render-html "[<s:*a*]x](u)>")
                 "<p>[<a href=\"s:*a*]x](u)\">s:*a*]x](u)</a></p>\n"))
  (should (equal (djot-render-html "*[<s:a*]x>")
                 "<p>*[<a href=\"s:a*]x\">s:a*]x</a></p>\n"))
  (should (equal (djot-render-html "*[<s:a*]{!}>")
                 "<p>*[<a href=\"s:a*]{!}\">s:a*]{!}</a></p>\n"))
  (should (equal (djot-render-html "*[^<s:[a*]b>")
                 "<p>*[^<a href=\"s:[a*]b\">s:[a*]b</a></p>\n"))
  (should (equal (djot-render-html "[x](<s:a)b>")
                 "<p>[x](<a href=\"s:a)b\">s:a)b</a></p>\n")))

(ert-deftest djot-test-inline-resume-after-closers ()
  "Resume at the next trigger even across nested slices and a prefix."
  (let* ((ctx (cdr (djot--block-parse "")))
         (s "前{-{-a b-} c-} *d*后"))
    (should (equal (djot-t--parse-inlines s ctx 1 (1- (length s)))
                   '((start delete nil nil) (start delete nil nil)
                     (str "a b") (end delete) (str " c") (end delete)
                     (str " ") (start strong nil nil) (str "d") (end strong)))))
  (let* ((s "[[x]((a))]((b))")
         (ctx (cdr (djot--block-parse ""))))
    (should (equal (djot-t--parse-inlines s ctx 0 (length s))
                   '((start link nil (:href "(b)"))
                     (start link nil (:href "(a)")) (str "x")
                     (end link) (end link))))))

(ert-deftest djot-test-autolink-attribute-spans ()
  "Keep separate source ranges when attributes attach to an autolink."
  (let* (spans
         (obs (djot--make-observer
               nil (lambda (kind _text _map beg end &rest _)
                     (push (list kind beg end) spans))))
         (ctx (cdr (djot--block-parse "" obs)))
         (events (djot--push-inlines "<s:a>{.x}" ctx nil nil nil nil nil 0)))
    (should (equal (nreverse spans) '((link 0 5) (attributes 5 9))))
    (should (equal (nreverse events)
                   '((start link (("class" . "x")) (:href "s:a"))
                     (str "s:a") (end link))))))

(ert-deftest djot-test-attribute-lookahead-context ()
  "A rejected continuation leaves other states and container prefixes valid."
  ;; The first multiline failure enables tracking.  The next one must
  ;; publish its path before the valid group tries the same lines.
  (let ((next (symbol-function 'djot--next-attr-line)))
    (dolist (prefix '("" "# P\n {%\n x\n\n"))
      (dolist (doc '("# H\n {k=\"\n {.ok}{\n .extra}\np"
                     "# H\n {%\n {.ok %\n x% .extra}\np"
                     "# H\n {k=\"\n {.ok %\n x% .extra}\np"
                     "> # H\n {%\n >  {.ok}{\n >  .extra}\n> p"))
        (let (warm)
          (cl-letf (((symbol-function 'djot--next-attr-line)
                     (lambda (source state)
                       (when-let* ((col (funcall next source state)))
                         (let* ((bs (djot--attr-src-bs source))
                                (table (djot--bstate-attr-misses bs)))
                           (when (and table (> (hash-table-count table) 0))
                             (setq warm t)))
                         col))))
            (should (member '(start paragraph (("class" . "ok extra")) nil)
                            (djot-parse (concat prefix doc))))
            (unless (equal prefix "") (should warm)))))))
  ;; Reading through a quote prefix preserves indentation on a line join.
  (let ((doc "> # H\n>  {title=\"x\\\r\n>    中文\"}{.ok}\r\n> body"))
    (should (member '(start paragraph (("title" . "x   中文")
                                       ("class" . "ok")) nil)
                    (djot-parse doc)))))

(ert-deftest djot-test-attribute-div-boundaries ()
  "Quotes and notes shield an outer div, but list items do not."
  (let ((event '(start paragraph (("k" . "l ::: r")) nil))
        (item "- :::: b\n  {k=\"l\n   :::\n   r\"}\n  body\n"))
    (dolist (prefix '("" "# P\n {%}{%\n {%}{%\n x\n\n"))
      (dolist (doc (list "::: a\n> {k=\"l\n>  :::\n>  r\"}\n> body\n"
                         "a[^n]\n\n::: a\n[^n]: {k=\"l\n  :::\n  r\"}\n  body\n"
                         (concat ":::: a\n" item)))
        (should (member event (djot-parse (concat prefix doc)))))
      (dolist (doc (list (concat "::: a\n" item)
                         ":::: a\n::: b\n{k=\"l\n :::\n r\"}\nbody"))
        (should-not (member event (djot-parse (concat prefix doc))))))))

(ert-deftest djot-test-attribute-combined-indents ()
  "Count adjacent item and note indents before the continuation space."
  (dolist (prefix '("- - " "p[^a]\n\n- [^a]: "))
    (dolist (indent '("   " "\t \t"))
      (let ((start (concat prefix "{k=\"a\n" indent))
            (end "b\"}\n    body")
            (event '(start paragraph (("k" . "a b")) nil)))
        (should (member event (djot-parse (concat start " " end))))
        (should-not (member event (djot-parse (concat start end))))))))

(ert-deftest djot-test-incremental-empty-heading ()
  "Erase a heading body without losing its explicit section ID."
  (with-temp-buffer
    (insert "{#kept}\n# Alpha\n\nBody\n")
    (djot-incremental-mode 1)
    (djot-test--check-buffer-events)
    (let ((index (djot-t--index)))
      (goto-char (point-min))
      (search-forward "Alpha")
      (delete-char -5)
      (djot-test--check-buffer-events)
      (should (eq index (djot-t--index)))
      (should (member '(start section (("id" . "kept")) nil)
                      (djot-buffer-events))))))

(ert-deftest djot-test-multibyte-inline-boundaries ()
  "Keep URL, email, word and reference boundaries in the original string."
  (should (equal (djot-render-html "<s:中文> <a@b.co> <s:文> 文{}字{.c}")
                 (concat "<p><a href=\"s:中文\">s:中文</a> "
                         "<a href=\"mailto:a@b.co\">a@b.co</a> "
                         "<a href=\"s:文\">s:文</a> 文"
                         "<span class=\"c\">字</span></p>\n")))
  (let ((doc (concat "[甲  乙][] [中][ 甲\t乙 ] ![中][甲  乙] "
                     "[甲  乙][ ]\n\n[甲 乙]: /u")))
    (should (equal (djot-render-html doc)
                   (concat "<p><a href=\"/u\">甲  乙</a> "
                           "<a href=\"/u\">中</a> <img alt=\"中\" src=\"/u\"> "
                           "<a>甲  乙</a></p>\n")))))

(ert-deftest djot-test-multibyte-assembled-text ()
  "Keep joins, trims and lookup keys distinct from the displayed text."
  (let ((group "{k=\"中 \t\n  文  字\\\n   末\"}"))
    (should (member '(start span (("k" . "中 文  字末")) nil)
                    (djot-parse (concat "甲" group))))
    (should (member '(start paragraph (("k" . "中 文  字   末")) nil)
                    (djot-parse (concat group "\np")))))
  (should (member '(start link nil (:href "甲`x文`乙"))
                  (djot-parse "[文](甲`x\n文`乙)")))
  (should (member '(start image nil (:src nil :reference "中 文"))
                  (djot-parse "![ *中 文* ][]")))
  (let ((events (djot-parse (concat "[[[*中*][] 文][] 尾][]\n\n"
                                    "[中]: /a\n[中 文]: /b\n[中 文 尾]: /c"))))
    (dolist (url '("/a" "/b" "/c"))
      (should (member (list 'start 'link nil (list :href url))
                      events))))
  ;; Without definitions, each nested image still needs its own key.
  (let ((events (djot-parse "![![![*中*][] 文][] 尾][]")))
    (dolist (key '("中" "中 文" "中 文 尾"))
      (should (member (list 'start 'image nil
                            (list :src nil :reference key))
                      events))))
  (should (equal (djot--join-lines "中\r\n文" t) "中\r 文"))
  ;; A raw eight-bit character is distinct from its unibyte counterpart.
  (dolist (raw (list (string #x3ffff0) (unibyte-string 240) "😀"))
    (let ((key (concat raw " " raw)))
      (should (member (list 'start 'image nil
                            (list :src nil :reference key))
                      (djot-parse (concat "![ *" raw "  " raw "* ][]"))))
      (should (equal (djot--join-lines (concat raw "\r\n" raw))
                     (concat raw raw)))
      (should (equal (djot--join-lines (concat raw "\t\n \n" raw) t)
                     key)))))

(ert-deftest djot-test-escaped-pipe-trim-offsets ()
  "Trim cell edges without moving an escaped pipe or escaped final space."
  (let* ((line "|  \\|  | 中\\|文\\  |")
         (cells (cdr (djot--table-row line 0 nil t 10))))
    (should (equal (mapcar #'car cells) '("|" "中|文\\ ")))
    (should (equal (mapcar #'car cells) (cdr (djot--table-row line))))
    (should (= 14 (cdar cells)))
    (let ((map (cdr (cadr cells))))
      (should (equal (djot-t--slice-map-span map 0 1) '(19 . 20)))
      (should (equal (djot-t--slice-map-span map 1 2) '(21 . 22)))
      (should (equal (djot-t--slice-map-span map 2 5) '(22 . 25))))))

(ert-deftest djot-test-bracket-demotion-across-delimiter ()
  "Keep balanced inner brackets literal across a later delimiter pop."
  ;; Both inner brackets lose eligibility before the star closes.
  ;; Popping the innermost one must not restore the middle one.
  (should (equal (djot-parse "[[*[]]*]()")
                 '((start paragraph nil nil) (start link nil (:href ""))
                   (str "[") (start strong nil nil) (str "[]]") (end strong)
                   (end link) (end paragraph))))
  (dolist (case
           '(("[[*x[]]*](u)" . "<a href=\"u\">[<strong>x[]]</strong></a>")
             ("[[*x[]]*]{.a}"
              . "<span class=\"a\">[<strong>x[]]</strong></span>")
             ("[[*x[]]*][r]\n\n[r]: /z"
              . "<a href=\"/z\">[<strong>x[]]</strong></a>")
             ("![[*x[]]*](u)" . "<img alt=\"[x[]]\" src=\"u\">")
             ("[a [b *x [c] d] y* e](u)"
              . "<a href=\"u\">a [b <strong>x [c] d] y</strong> e</a>")
             ("[[*x[]]*](u" . "[[<strong>x[]]</strong>](u")
             ;; A complete reference inside a target restores the
             ;; pending bracket.  A new inline target takes priority.
             ("[x]([[*[]]*][r])" . "<a href=\"[[*[]]*][r]\">x</a>")
             ("[x]([[*[]]*](u))"
              . "[x](<a href=\"u\">[<strong>[]]</strong></a>)")
             ("[x]([*[]]*])" . "[x]([<strong>[]]</strong>])")))
    (let ((expected (concat "<p>" (cdr case) "</p>\n")))
      (should (equal (djot-render-html (car case)) expected))
      (should (equal (djot-render-html (djot-parser-create (car case)))
                     expected)))))

;;;; Event consumption and HTML extensions

(ert-deftest djot-test-html-case-table ()
  "Keep ASCII autolink rules when the caller uses a local case table."
  (with-temp-buffer
    (let ((table (copy-case-table (standard-case-table)))
          (case-fold-search t)
          (doc "<a\u0130:x>"))
      (set-case-syntax-pair #x0130 ?i table)
      (set-case-table table)
      (should (equal (djot-render-html doc)
                     (djot-render-html (djot-parse doc)))))))

(ert-deftest djot-test-html-extension-handlers ()
  "Customize symbol, math, code, raw, and URL HTML rendering cleanly."
  ;; 1. `:symbol-handler' with emoji, raw HTML, empty string, and nil fallback.
  (let* ((opts (list :symbol-handler
                     (lambda (name)
                       (pcase name
                         ("smile" "😄")
                         ("warn" "<i class=\"w\">!</i>")
                         ("mute" "")
                         (_ nil)))))
         (doc (concat "# Title :smile:\n\n"
                      ":smile: :warn: :mute: :other: ![:smile:](p)\n"))
         (events (djot-parse doc))
         (saved (copy-tree events t))
         (frag (djot-render-html doc opts))
         (page (djot-export-html doc opts)))
    (should (equal frag (djot-render-html events opts)))
    (should (equal events saved))
    (should (string-search "<h1>Title 😄</h1>\n" frag))
    (should (string-search "<p>😄 <i class=\"w\">!</i>  :other: " frag))
    ;; Image alt keeps literal symbol text per INLINE-07.
    (should (string-search "<img alt=\":smile:\" src=\"p\">" frag))
    ;; Page `<title>' stays tag-free plain text while body uses custom handler.
    (should (string-search "<title>Title :smile:</title>\n" page))
    (should (string-search "<h1>Title 😄</h1>\n" page)))
  ;; 2. `:math-handler' for inline/display math, attributes, and nil fallback.
  (let* ((opts
          (list :math-handler
                (lambda (tex display-p attrs)
                  (unless (string= tex "fallback < 1")
                    (let ((id (cdr (assoc "id" attrs))))
                      (format "<math display=\"%s\"%s><mi>%s</mi></math>"
                              (if display-p "block" "inline")
                              (if id (format " id=\"%s\"" id) "")
                              (djot--escape-html-str tex)))))))
         (doc "In $`x & y` and $$`E=mc^2`{#eq1} plus $`fallback < 1`.\n")
         (html (djot-render-html doc opts)))
    (should (equal html (djot-render-html (djot-parse doc) opts)))
    (should (string-search
             "<math display=\"inline\"><mi>x &amp; y</mi></math>" html))
    (should (string-search
             "<math display=\"block\" id=\"eq1\"><mi>E=mc^2</mi></math>" html))
    (should (string-search
             "<span class=\"math inline\">\\(fallback &lt; 1\\)</span>" html)))
  ;; 3. `:code-highlighter' full block, `(code . INNER)', tight list, fallback.
  (let* ((opts
          (list :code-highlighter
                (lambda (code lang _attrs)
                  (pcase lang
                    ("full"
                     ;; Intentionally omit trailing LF to check `</li>' guard.
                     (format "<div class=\"hl\">%s</div>"
                             (string-trim-right code)))
                    ("inner"
                     (cons 'code
                           (replace-regexp-in-string
                            "defun" "<span class=\"kw\">defun</span>"
                            (djot--escape-html-str code) t t)))
                    (_ nil)))))
         (doc (concat "- ```full\n  hello\n  ```\n\n"
                      "{#c1 .box}\n```inner\n(defun f (x) (< x 1))\n```\n\n"
                      "```plain\na < b\n```\n\n"
                      "```inner\n```\n"))
         (html (djot-render-html doc opts)))
    (should (equal html (djot-render-html (djot-parse doc) opts)))
    (should (string-search "<li>\n<div class=\"hl\">hello</div>\n</li>\n" html))
    (should (string-search
             (concat "<pre id=\"c1\" class=\"box\">"
                     "<code class=\"language-inner\">"
                     "(<span class=\"kw\">defun</span> f (x) (&lt; x 1))\n"
                     "</code></pre>\n")
             html))
    (should (string-search
             "<pre><code class=\"language-plain\">a &lt; b\n</code></pre>\n"
             html))
    (should (string-search
             "<pre><code class=\"language-inner\"></code></pre>\n" html)))
  ;; 4. Accept custom raw formats or suppress raw HTML.
  (let* ((custom-opts
          (list :raw-handler
                (lambda (fmt text block-p)
                  (when (string= fmt "tex")
                    (if block-p
                        (format "<div class=\"tex\">%s</div>\n"
                                (string-trim text))
                      (format "<span class=\"tex\">%s</span>" text))))))
         (strip-opts (list :raw-handler (lambda (_fmt _text _block-p) "")))
         (doc (concat "Inline `\\alpha`{=tex} and `<b>ok</b>`{=html} "
                      "and `skip`{=other}.\n\n"
                      "``` =tex\n\\beta\n```\n\n"
                      "``` =html\n<script>alert(1)</script>\n```\n")))
    (let ((custom-html (djot-render-html doc custom-opts))
          (stripped (djot-render-html doc strip-opts)))
      (should (string-search "<span class=\"tex\">\\alpha</span>" custom-html))
      (should (string-search "<b>ok</b>" custom-html))
      (should-not (string-search "skip" custom-html))
      (should (string-search "<div class=\"tex\">\\beta</div>\n" custom-html))
      (should (string-search "<script>alert(1)</script>" custom-html))
      ;; Stripping returns "" for all raw blocks/inlines, removing raw HTML.
      (should-not (string-search "<b>" stripped))
      (should-not (string-search "<script>" stripped))))
  ;; 5. `:url-handler' link & image rewriting without mutating shared events.
  (let* ((seen nil)
         (opts
          (list :url-handler
                (lambda (url kind attrs)
                  (push (list kind url (cdr (assoc "class" attrs))) seen)
                  (cond
                   ((and (eq kind 'link) (string-suffix-p ".dj" url))
                    (concat (substring url 0 -3) ".html"))
                   ((eq kind 'image) (concat "/static/" url))
                   (t nil)))))
         (doc (concat "[doc](guide.dj){.nav} [ext](https://a.org) "
                      "[ dead ][missing] ![a ![sub](skip.png)](pic.png) "
                      "![u][missing]\n"))
         (events (djot-parse doc))
         (saved (copy-tree events t))
         (html (djot-render-html events opts)))
    (should (equal events saved))
    (should (string-search "<a href=\"guide.html\" class=\"nav\">doc</a>" html))
    (should (string-search "<a href=\"https://a.org\">ext</a>" html))
    (should (string-search "<a> dead </a>" html))
    (should (string-search "<img alt=\"a sub\" src=\"/static/pic.png\">" html))
    ;; Unresolved links/images and nested alt-only images never invoke url-fn.
    (should (equal (nreverse seen)
                   '((link "guide.dj" "nav")
                     (link "https://a.org" nil)
                     (image "pic.png" nil))))))

(ert-deftest djot-test-html-extension-url-priority ()
  "Rewrite the derived URL, then apply HTML-02 attribute precedence."
  (let* (seen
         (opts (list :url-handler
                     (lambda (url _kind _attrs) (push url seen) "new&1")))
         (doc "[x](u){href=w} ![a](v){src=z} [x](u){HREF=w} ![a](v){SRC=z}")
         (html (djot-render-html doc opts)))
    (should (equal (nreverse seen) '("u" "v" "u" "v")))
    (should (equal html (concat "<p><a href=\"w\">x</a> "
                                "<img alt=\"a\" src=\"z\"> "
                                "<a href=\"new&amp;1\">x</a> "
                                "<img alt=\"a\" src=\"new&amp;1\"></p>\n")))))

(ert-deftest djot-test-html-extension-isolation ()
  "Callbacks may edit their arguments without changing fallback or snapshots."
  (with-temp-buffer
    (insert ":ok: $`x`{#eq} `text`{=html} [d](u){.link} ![a](v){.pic}\n\n"
            "{#code}\n```example\n<&\n```\n")
    (djot-incremental-mode 1)
    (let* ((events (djot-buffer-events))
           ;; A tree copy would still share the strings under test.
           (before (prin1-to-string events))
           (default (djot-render-html events))
           (calls 0)
           (edit (lambda (&rest args)
                   (cl-incf calls)
                   (dolist (arg args)
                     (cond ((stringp arg) (aset arg 0 ?X))
                           ((consp arg)
                            (aset (caar arg) 0 ?Y)
                            (aset (cdar arg) 0 ?Z)
                            (setcdr (car arg) "changed")
                            (setcar arg '("extra" . "value")))))))
           (opts (list :symbol-handler edit :url-handler edit
                       :math-handler edit :code-highlighter edit
                       :raw-handler edit)))
      (should (equal (djot-render-html events opts) default))
      (should (= 6 calls))
      (should (equal before (prin1-to-string events)))
      (should (equal before (prin1-to-string (djot-buffer-events)))))))

(ert-deftest djot-test-html-extension-handoff ()
  "Call handlers only on unread openers, even inside a literal block."
  (let* ((doc "```ex\nx < 1\n```\n\n$`x < y` :end:")
         (events (djot-parse doc))
         seen
         (opts (list :math-handler (lambda (&rest _) (push 'math seen) "M")
                     :code-highlighter (lambda (&rest _) (push 'code seen) "C")
                     :symbol-handler (lambda (_) (push 'symbol seen) "S"))))
    (dotimes (n (1+ (length events)))
      (let ((p (djot-parser-create doc))
            (expected nil))
        (dotimes (_ n) (djot-parser-next p))
        (dolist (ev (nthcdr n events))
          (pcase ev
            (`(start code-block ,_ ,_) (push 'code expected))
            (`(start inline-math ,_ ,_) (push 'math expected))
            (`(symbol ,_) (push 'symbol expected))))
        (setq seen nil)
        (djot-render-html p opts)
        (should (equal seen expected))
        (should-not (djot-parser-next p))))))

(ert-deftest djot-test-html-extension-preview ()
  "Respect the source and roll back failed callbacks in the preview."
  (skip-unless (not (get-buffer "*djot-html*")))
  (unwind-protect
      (with-temp-buffer
        (insert "Before :ok: after\n")
        (djot-incremental-mode 1)
        (let* ((src (current-buffer))
               (mode major-mode)
               (opts (list :symbol-handler
                           (lambda (_)
                             (set-buffer src)
                             (propertize "OK" 'read-only t))))
               (preview (djot-render-buffer opts)))
          (should (equal (buffer-string) "Before :ok: after\n"))
          (should (eq major-mode mode))
          (with-current-buffer preview
            (should (equal (buffer-string) "<p>Before OK after</p>\n"))
            (narrow-to-region 3 9)
            (goto-char 5))
          (should-error
           (djot-render-buffer
            (list :symbol-handler (lambda (_) (set-buffer src) 42)))
           :type 'wrong-type-argument)
          (with-current-buffer preview
            (should (equal (list (point-min) (point-max) (point)) '(3 9 5)))
            (widen)
            (should (equal (buffer-string) "<p>Before OK after</p>\n")))
          ;; A read-only result must not prevent a later ordinary refresh.
          (should (eq preview (djot-render-buffer)))
          (should (eq preview (djot-render-region 8 12 opts)))
          (should (equal (with-current-buffer preview (buffer-string))
                         "<p>OK</p>\n"))))
    (when-let* ((buf (get-buffer "*djot-html*"))) (kill-buffer buf))))

(ert-deftest djot-test-html-extension-files-preview-and-errors ()
  "Isolate file output from callbacks that switch buffers or signal."
  (with-temp-buffer
    (insert "context\n")
    (let* ((src (current-buffer))
           (in (make-temp-file "djot-ext-" nil ".dj" "Status: :ok:\n"))
           (out (make-temp-file "djot-ext-" nil ".html"))
           (opts (list :title "Custom"
                       :symbol-handler (lambda (_) (set-buffer src) "OK"))))
      (unwind-protect
          (progn
            (djot-render-file in out opts)
            (should (equal (buffer-string) "context\n"))
            (should-error
             (djot-render-file
              in out (list :symbol-handler
                           (lambda (_) (set-buffer src) (error "Failed")))))
            (with-temp-buffer
              (insert-file-contents out)
              (should (equal (buffer-string) "<p>Status: OK</p>\n")))
            (djot-export-file in out opts)
            (with-temp-buffer
              (insert-file-contents out)
              (should (string-search "<title>Custom</title>\n" (buffer-string)))
              (should (string-search "<p>Status: OK</p>\n" (buffer-string))))
            (insert ":ok:\n")
            (djot-export out opts)
            (with-temp-buffer
              (insert-file-contents out)
              (should (string-search "<p>context\nOK</p>" (buffer-string)))))
        (delete-file in)
        (delete-file out))))
  (dolist (key '(:symbol-handler :math-handler :code-highlighter
                 :raw-handler :url-handler))
    (should-error (djot-render-html "hi" (list key 'not-a-fn))
                  :type 'wrong-type-argument)
    (should-error
     (djot-render-html ":ok: $`x` `y`{=html} [d](u)\n\n~~~\nz\n~~~\n"
                       (list key (lambda (&rest _) 42)))
     :type 'wrong-type-argument)))

;;;; Sixth audit regressions

(ert-deftest djot-test-backtick-fence-interruption ()
  "A backtick fence ends a list item or quote paragraph."
  (dolist (case '(("- a\n" . "<ul>\n<li>\na\n</li>\n</ul>\n")
                  ("> a\n" . "<blockquote>\n<p>a</p>\n</blockquote>\n")))
    (should (equal (djot-render-html (concat (car case) "```\nb\n```\n"))
                   (concat (cdr case) "<pre><code>b\n</code></pre>\n")))))

(ert-deftest djot-test-bullet-list-start-event ()
  "Bullet lists have a nil style, whether tight or loose."
  (should (equal (car (djot-parse "- a\n"))
                 '(start list nil
                         (:kind bullet :tight t :style nil :start nil))))
  (should (equal (car (djot-parse "- a\n\n- b\n"))
                 '(start list nil
                         (:kind bullet :tight nil :style nil :start nil)))))

(ert-deftest djot-test-short-raw-formats ()
  "Raw formats can be one letter long or contain digits."
  (should (equal (djot-parse "``` =a\nx\n```\n") '((raw-block "a" "x\n"))))
  (should (equal (djot-parse "`x`{=h0}\n")
                 '((start paragraph nil nil) (raw-inline "h0" "x")
                   (end paragraph)))))

(ert-deftest djot-test-quote-openers ()
  "A tab permits a single quote to open, and a brace forces a double one."
  (should (equal (djot-render-html "a\t'b'") "<p>a\t‘b’</p>\n"))
  (should (equal (djot-render-html "{\"a\"}") "<p>“a”</p>\n")))

(ert-deftest djot-test-destination-backslash-tab ()
  "Keep a backslash before a tab unless only a line break follows."
  (should (equal (djot-render-html "[a](b\\\ta\nc)")
                 "<p><a href=\"b\\\tac\">a</a></p>\n")))

(ert-deftest djot-test-forward-heading-references ()
  "A reference can precede a formatted heading in the document."
  (dolist (case '(("[a b][]\n\n# a *b*" "#a-b")
                  ("[Using foo][]\n\n# Using `foo`" "#Using-foo")
                  ("[a _b_][]\n\n{#id}\n# *a* b" "#id")
                  ("[^n]\n\n[^n]: [a b][]\n\n# a *b*" "#a-b")
                  ;; An explicit definition or raw label wins, then the
                  ;; first formatted heading.
                  ("[a b][]\n\n# a *b*\n\n[a b]: /u" "/u")
                  ("[a b][]\n\n# a *b*\n\n# a b" "#a-b-1")
                  ("[a b][]\n\n# *a* b\n\n# a *b*" "#a-b")))
    (should (equal (cl-loop for event in (djot-parse (car case))
                            when (eq (cadr event) 'link)
                            return (plist-get (nth 3 event) :href))
                   (cadr case)))))

(ert-deftest djot-test-edit-forward-heading-reference ()
  "Track a formatted heading below its reference through local edits."
  (with-temp-buffer
    (insert "[a b][] |\n\n|t|\n\n# a *b*\n")
    (djot-incremental-mode 1)
    (let ((ctx (progn (djot-buffer-events) (djot-t--ctx))))
      ;; Later headings no longer add names, so both edits stay local.
      (goto-char 8)
      (insert "x")
      (search-forward "|t")
      (insert "[x][a b]")
      (djot-test--check-draft)
      (should (eq ctx (djot-t--ctx))))
    (goto-char (point-max))
    (search-backward "b")
    (insert "c")
    (djot-test--check-draft)
    (delete-char -1)
    (djot-test--check-draft)))

(ert-deftest djot-test-edit-list-style-and-separators ()
  "Edits that revise a list style or table alignment match a cold parse."
  (dolist (case '(("c. a\nd. b\n" . "e. c\n")
                  ("|a|\n|-|\n" . "|:-|\n|b|\n")
                  ("<tel" . ":>\n")))
    (with-temp-buffer
      (insert (car case))
      (djot-incremental-mode 1)
      (djot-buffer-events)
      (insert (cdr case))
      (should (equal (djot-buffer-events)
                     (djot-parse (concat (car case) (cdr case))))))))

(ert-deftest djot-test-sixth-audit-rulings ()
  "Verify REF-03, INLINE-11 and image alt text preservation under INLINE-07."
  ;; REF-03: link definitions inside footnotes register globally in order.
  (dolist (case '(("[r][]\n\n[^f]: [r]: /u" . "<p><a href=\"/u\">r</a></p>\n")
                  ("[r][]\n\n[^f]: [^g]: [r]: /u"
                   . "<p><a href=\"/u\">r</a></p>\n")
                  ("[r][]\n\n[r]: /a\n\n[^f]: [r]: /b"
                   . "<p><a href=\"/b\">r</a></p>\n")
                  ("[r][]\n\n[^f]: [r]: /a\n\n[r]: /b"
                   . "<p><a href=\"/b\">r</a></p>\n")))
    (should (equal (djot-render-html (car case)) (cdr case)))
    (should (equal (djot-render-html (djot-parse (car case))) (cdr case))))
  ;; Edits affecting footnote link definitions match a cold parse.
  (with-temp-buffer
    (insert "[r][]\n\n[^f]: [r]: /old\n")
    (djot-incremental-mode 1)
    (djot-buffer-events)
    (search-backward "/old")
    (replace-match "/new" t t)
    (should (equal (djot-buffer-events) (djot-parse (buffer-string)))))
  ;; INLINE-11: printable ASCII except `=', backtick, braces and whitespace.
  (dolist (fmt '("html5+x" "text/plain" "a.b" "c++" "ns:v1" "a|b"))
    (should (equal (djot-parse (format "`x`{=%s}" fmt))
                   `((start paragraph nil nil) (raw-inline ,fmt "x")
                     (end paragraph)))))
  (dolist (fmt '("a=b" "a`b" "a{b" "html #id" "a\tb" ""))
    (should (equal (car (nth 1 (djot-parse (format "`x`{=%s}" fmt))))
                   'start)))
  ;; `}' ends the format token immediately; trailing text remains literal.
  (should (equal (djot-parse "`x`{=a}b}")
                 '((start paragraph nil nil) (raw-inline "a" "x") (str "b}")
                   (end paragraph))))
  ;; INLINE-07: keep symbols and NBSP in image alt, not in heading IDs.
  (let* ((doc "![at 12:30:45 and a\\ b](u) ![x :s:][missing]\n\n# at 12:30:45")
         (want (concat "<p><img alt=\"at 12:30:45 and a\u00a0b\" src=\"u\"> "
                       "<img></p>\n"
                       "<section id=\"at-1245\">\n"
                       "<h1>at 12:30:45</h1>\n</section>\n")))
    (should (equal (djot-render-html doc) want))
    (should (equal (djot-render-html (djot-parse doc)) want))
    (should (equal (djot-render-html (djot-parser-create doc)) want))))

;;;; E1.5 Reusable Global HTML Options

(ert-deftest djot-test-html-options-merge-and-defaults ()
  "Merge per-call options over `djot-html-options' and `djot-export-*'."
  (let* ((sym-fn (lambda (name) (and (string= name "ok") "OK")))
         (url-fn (lambda (url kind _attrs)
                   (and (eq kind 'link) (string-suffix-p ".dj" url)
                        (concat (substring url 0 -3) ".html"))))
         (alt-url (lambda (url _kind _attrs) (concat "/alt/" url)))
         (global (list :symbol-handler sym-fn
                       :url-handler url-fn
                       :lang "fr"
                       :viewport "width=device-width"
                       :head "<link rel=\"stylesheet\" href=\"g.css\">"
                       :preamble "<header>G</header>"
                       :postamble "<footer>G</footer>"
                       :default-title "Global Default"))
         (global-snap (prin1-to-string global))
         (override (list :symbol-handler nil :url-handler alt-url))
         (override-snap (prin1-to-string override))
         (doc ":ok: [guide](a.dj)\n"))
    ;; Global options apply to fragments while page keys stay export-only.
    (let ((djot-html-options global)
          (djot-export-language "zh-CN")
          (djot-export-viewport "initial-scale=2")
          (djot-export-head "<meta name=\"author\" content=\"x\">")
          (djot-export-preamble "<nav>C</nav>")
          (djot-export-postamble "<p>End</p>"))
      (should (equal (djot-render-html doc)
                     "<p>OK <a href=\"a.html\">guide</a></p>\n"))
      (should (equal (djot-render-html (djot-parse doc))
                     "<p>OK <a href=\"a.html\">guide</a></p>\n"))
      ;; Explicit nil disables an inherited callback while keeping others.
      (should (equal (djot-render-html doc '(:symbol-handler nil))
                     "<p>:ok: <a href=\"a.html\">guide</a></p>\n"))
      (should (equal (djot-render-html doc override)
                     "<p>:ok: <a href=\"/alt/a.dj\">guide</a></p>\n"))
      ;; Repeated calls still inherit unchanged global callbacks.
      (should (equal (djot-render-html doc)
                     "<p>OK <a href=\"a.html\">guide</a></p>\n"))
      ;; Page options precedence: per-call > djot-html-options > djot-export-*.
      (let ((page (djot-export-html doc)))
        (should (string-search "<html lang=\"fr\">\n" page))
        (should (string-search
                 "<meta name=\"viewport\" content=\"width=device-width\">\n"
                 page))
        (should (string-search "<title>Global Default</title>\n" page))
        (should (string-search
                 "<link rel=\"stylesheet\" href=\"g.css\">\n</head>\n" page))
        (should (string-search "<body>\n<header>G</header>\n<p>OK " page))
        (should (string-search "<footer>G</footer>\n</body>\n</html>\n" page)))
      ;; Explicit nil per-call clears both global and `djot-export-*' values.
      (let ((page (djot-export-html
                   "" '(:lang nil :viewport nil :head nil
                              :preamble nil :postamble nil
                              :default-title nil))))
        (should (equal page
                       (concat "<!DOCTYPE html>\n<html>\n<head>\n"
                               "<meta charset=\"utf-8\">\n"
                               "<title></title>\n</head>\n"
                               "<body>\n</body>\n</html>\n"))))
      ;; Heading still beats global `:default-title'; explicit `:title' wins.
      (should (string-search "<title>Heading</title>\n"
                             (djot-export-html "# Heading\n\nBody.\n")))
      (should (string-search "<title>Per Call</title>\n"
                             (djot-export-html "# Heading\n"
                                               '(:title "Per Call")))))
    ;; Explicit nil in `djot-html-options' suppresses `djot-export-*'.
    (let ((djot-html-options '(:lang nil :viewport nil :head nil
                                     :preamble nil :postamble nil))
          (djot-export-language "zh-CN")
          (djot-export-viewport "width=device-width, initial-scale=1")
          (djot-export-head "<style></style>")
          (djot-export-preamble "<header></header>")
          (djot-export-postamble "<footer></footer>"))
      (should (equal (djot-export-html "")
                     (concat "<!DOCTYPE html>\n<html>\n<head>\n"
                             "<meta charset=\"utf-8\">\n"
                             "<title></title>\n</head>\n"
                             "<body>\n</body>\n</html>\n"))))
    ;; Global `:title' wins over headings; per-call `(:title nil)' yields "".
    (let ((djot-html-options '(:title "Forced")))
      (should (string-search "<title>Forced</title>\n"
                             (djot-export-html "# Heading\n")))
      (should (string-search "<title></title>\n"
                             (djot-export-html "# Heading\n" '(:title nil)))))
    ;; Explicit nil or string overrides an invalid inherited option cleanly.
    (let ((djot-html-options '(:symbol-handler not-a-fn :lang 42)))
      (should (equal (djot-render-html ":ok:" '(:symbol-handler nil))
                     "<p>:ok:</p>\n"))
      (should (string-search
               "<html>\n"
               (djot-export-html ":ok:" '(:symbol-handler nil :lang nil)))))
    ;; Neither global nor per-call plists were mutated.
    (should (equal (prin1-to-string global) global-snap))
    (should (equal (prin1-to-string override) override-snap))))

(ert-deftest djot-test-html-options-interactive-and-files ()
  "Reuse `djot-html-options' across preview, export, narrowing and files."
  (skip-unless (not (get-buffer "*djot-html*")))
  (let* ((dir (make-temp-file "djot-e15-" t))
         (src (expand-file-name "post.dj" dir))
         (out-buf (expand-file-name "from-buf.html" dir))
         (out-narrow (expand-file-name "narrow.html" dir))
         (out-frag (expand-file-name "frag.html" dir))
         (out-file (expand-file-name "from-file.html" dir))
         (sym-a (lambda (s) (and (string= s "ok") "A")))
         (sym-b (lambda (s) (and (string= s "ok") "B")))
         (url-fn (lambda (u _k _a) (concat "https://ex/" u))))
    (unwind-protect
        (progn
          (with-temp-file src
            (insert "Saved :ok: [p](x.dj)\n"))
          (let ((buf (find-file-noselect src)))
            (unwind-protect
                (with-current-buffer buf
                  (djot-incremental-mode 1)
                  ;; Unsaved edit plus retained incremental snapshot.
                  (goto-char (point-max))
                  (insert "\nDraft :ok:\n")
                  (let* ((snap (djot-buffer-events))
                         (snap-str (prin1-to-string snap))
                         (djot-html-options (list :symbol-handler sym-a
                                                  :url-handler url-fn
                                                  :lang "zh-CN")))
                    ;; Preview full buffer, region and dynamic `let' wrapper.
                    (let ((preview (djot-render-buffer)))
                      (should (equal (with-current-buffer preview
                                       (buffer-string))
                                     (concat "<p>Saved A "
                                             "<a href=\"https://ex/x.dj\">"
                                             "p</a></p>\n<p>Draft A</p>\n"))))
                    (let ((djot-html-options (list :symbol-handler sym-b)))
                      (let ((preview (djot-render-buffer)))
                        (should (equal (with-current-buffer preview
                                         (buffer-string))
                                       (concat "<p>Saved B "
                                               "<a href=\"x.dj\">p</a></p>\n"
                                               "<p>Draft B</p>\n")))))
                    (let ((preview (djot-render-region
                                    (save-excursion
                                      (goto-char (point-max))
                                      (forward-line -1)
                                      (point))
                                    (point-max))))
                      (should (equal (with-current-buffer preview
                                       (buffer-string))
                                     "<p>Draft A</p>\n")))
                    ;; Export full unsaved buffer; fallback title uses filename.
                    (djot-export out-buf)
                    (with-temp-buffer
                      (insert-file-contents out-buf)
                      (should (string-search "<html lang=\"zh-CN\">\n"
                                             (buffer-string)))
                      (should (string-search "<title>post</title>\n"
                                             (buffer-string)))
                      (should (string-search "<p>Draft A</p>\n"
                                             (buffer-string))))
                    ;; Read-only + narrowed source buffer.
                    (setq buffer-read-only t)
                    (save-restriction
                      (goto-char (point-min))
                      (narrow-to-region (point-min) (line-end-position))
                      (let ((preview (djot-render-buffer)))
                        (should (equal (with-current-buffer preview
                                         (buffer-string))
                                       (concat "<p>Saved A "
                                               "<a href=\"https://ex/x.dj\">"
                                               "p</a></p>\n"))))
                      (let ((djot-html-options
                             (list :symbol-handler sym-b
                                   :default-title "Narrow Title")))
                        (djot-export out-narrow))
                      (with-temp-buffer
                        (insert-file-contents out-narrow)
                        (should (string-search "<title>Narrow Title</title>\n"
                                               (buffer-string)))
                        (should (string-search "<p>Saved B " (buffer-string)))
                        (should-not (string-search "Draft" (buffer-string)))))
                    ;; File entry points reuse global options and allow nil.
                    (djot-render-file src out-frag)
                    (with-temp-buffer
                      (insert-file-contents out-frag)
                      (should (equal (buffer-string)
                                     (concat "<p>Saved A "
                                             "<a href=\"https://ex/x.dj\">"
                                             "p</a></p>\n"))))
                    (djot-render-file src out-frag '(:symbol-handler nil))
                    (with-temp-buffer
                      (insert-file-contents out-frag)
                      (should (equal (buffer-string)
                                     (concat "<p>Saved :ok: "
                                             "<a href=\"https://ex/x.dj\">"
                                             "p</a></p>\n"))))
                    (let ((djot-html-options
                           (list :symbol-handler sym-b
                                 :default-title "Global File Title")))
                      (djot-export-file src out-file))
                    (with-temp-buffer
                      (insert-file-contents out-file)
                      (should (string-search
                               "<title>Global File Title</title>\n"
                               (buffer-string)))
                      (should (string-search "<p>Saved B " (buffer-string))))
                    ;; Snapshot remained untouched throughout.
                    (should (equal (prin1-to-string snap) snap-str))
                    (should (equal (prin1-to-string (djot-buffer-events))
                                   snap-str)))
                  (set-buffer-modified-p nil))
              (kill-buffer buf))))
      (when-let* ((p (get-buffer "*djot-html*"))) (kill-buffer p))
      (delete-directory dir t))))

(ert-deftest djot-test-html-options-isolation-and-errors ()
  "Reject invalid options without advancing Pull or clobbering outputs."
  (skip-unless (not (get-buffer "*djot-html*")))
  ;; Never mark executable callbacks as safe local variables.
  (should-not (get 'djot-html-options 'safe-local-variable))
  ;; Invalid options never advance an external Pull parser.
  (let* ((doc "One :ok:\n\nTwo :ok:\n")
         (parser (djot-parser-create doc))
         (cycle (list :symbol-handler nil)))
    (setcdr (cdr cycle) cycle)
    (should (equal (djot-parser-next parser) '(start paragraph nil nil)))
    (dolist (bad (list 42 '(:symbol-handler) '(:symbol-handler . foo)
                       '(:symbol-handler not-a-fn) cycle))
      (let ((djot-html-options bad))
        (should-error (djot-render-html parser) :type 'wrong-type-argument)
        (should-error (djot-export-html parser) :type 'wrong-type-argument))
      (should-error (djot-render-html parser bad)
                    :type 'wrong-type-argument)
      (should-error (djot-export-html parser bad)
                    :type 'wrong-type-argument))
    (dolist (key '(:title :default-title :lang :viewport
                   :head :preamble :postamble))
      (let ((djot-html-options (list key 42)))
        (should-error (djot-export-html parser) :type 'wrong-type-argument))
      (should-error (djot-export-html parser (list key 42))
                    :type 'wrong-type-argument))
    (let ((djot-export-viewport t))
      (should-error (djot-export-html parser) :type 'wrong-type-argument))
    ;; The next unread event is still the first text leaf.
    (should (equal (djot-parser-next parser) '(str "One ")))
    (let ((djot-html-options
           (list :symbol-handler (lambda (s) (and (string= s "ok") "YES")))))
      (should (equal (djot-render-html parser) "YES</p>\n<p>Two YES</p>\n"))
      (should-not (djot-parser-next parser))))
  ;; Invalid options fail before creating a fresh `*djot-html*' buffer.
  (with-temp-buffer
    (insert "Hi :ok:\n")
    (dolist (bad '(42 (:symbol-handler not-a-fn)))
      (let ((djot-html-options bad))
        (should-error (djot-render-buffer) :type 'wrong-type-argument))
      (should-not (get-buffer "*djot-html*"))))
  ;; All five callbacks returning nil match default output and keep snapshots.
  (let* ((doc ":ok: $`x` `y`{=html} [d](u) ![a](v)\n\n```el\n(+ 1 2)\n```\n")
         (events (djot-parse doc))
         (saved (prin1-to-string events))
         (noop (lambda (&rest _) nil))
         (djot-html-options (list :symbol-handler noop
                                  :math-handler noop
                                  :code-highlighter noop
                                  :raw-handler noop
                                  :url-handler noop)))
    (should (equal (djot-render-html doc)
                   (let ((djot-html-options nil)) (djot-render-html doc))))
    (should (equal (djot-render-html events)
                   (let ((djot-html-options nil))
                     (djot-render-html events))))
    (should (equal (prin1-to-string events) saved)))
  ;; Failing global options preserve the previous preview and output files.
  (let* ((dir (make-temp-file "djot-e15-err-" t))
         (in (expand-file-name "in.dj" dir))
         (out (expand-file-name "out.html" dir)))
    (unwind-protect
        (progn
          (with-temp-file in (insert "Hi :ok:\n"))
          (with-temp-file out (insert "KEEP\n"))
          (with-temp-buffer
            (insert "Hi :ok:\n")
            (let ((preview (djot-render-buffer)))
              (with-current-buffer preview
                (narrow-to-region 4 10)
                (goto-char 6))
              (dolist (bad (list 42 '(:symbol-handler not-a-fn)
                                 (list :symbol-handler
                                       (lambda (_) (error "Boom")))))
                (let ((djot-html-options bad))
                  (should-error (djot-render-buffer))
                  (should-error (djot-render-file in out))
                  (should-error (djot-export-file in out))
                  (should-error (djot-export out)))
                (with-current-buffer preview
                  (should (equal (list (point-min) (point-max) (point))
                                 '(4 10 6)))
                  (save-restriction
                    (widen)
                    (should (equal (buffer-string) "<p>Hi :ok:</p>\n"))))
                (with-temp-buffer
                  (insert-file-contents out)
                  (should (equal (buffer-string) "KEEP\n")))))))
      (when-let* ((p (get-buffer "*djot-html*"))) (kill-buffer p))
      (delete-directory dir t))))

(ert-deftest djot-test-html-preview-and-file-boundaries ()
  "Verify callback context, orphan cleanup, overwrite guards, and lone CR."
  (skip-unless (not (get-buffer "*djot-html*")))
  ;; Always validate `:default-title' even when `:title' is supplied.
  (should-error (djot-export-html "hi" '(:title "T" :default-title 42))
                :type 'wrong-type-argument)
  (should-error (djot-export-html "hi" '(:title nil :default-title 42))
                :type 'wrong-type-argument)
  (let* ((dir (file-truename (make-temp-file "djot-audit-" t)))
         (sub (file-name-as-directory (expand-file-name "sub" dir)))
         (src-file (expand-file-name "post.dj" sub))
         (out-preview-exp (expand-file-name "post.html" sub))
         (out-frag (expand-file-name "frag.html" sub))
         (self-html (expand-file-name "self.html" dir))
         (unsaved-html (expand-file-name "unsaved.html" dir))
         (cr-file (expand-file-name "cr.dj" dir))
         (cr-frag (expand-file-name "cr-frag.html" dir))
         (cr-page (expand-file-name "cr-page.html" dir)))
    (unwind-protect
        (progn
          (make-directory sub)
          (with-temp-file src-file (insert "Hi :ok: [g](a.dj)\n"))
          (with-temp-file self-html (insert ":ok:\n"))
          ;; 1. First-time preview failure leaves no orphan `*djot-html*'.
          (with-temp-buffer
            (insert "Hi :ok:\n")
            (should-error
             (djot-render-buffer
              (list :symbol-handler (lambda (_) (error "Boom")))))
            (should-not (get-buffer "*djot-html*"))
            (dlet ((html-mode-hook (list (lambda () (error "Hook boom")))))
              (when (fboundp 'html-mode)
                (should-error (djot-render-buffer))
                (should-not (get-buffer "*djot-html*"))))
            (when (fboundp 'html-mode)
              (with-temp-buffer
                (insert "``` =html\n<p>pad</p><!-- unclosed comment "
                        "with long trailing padding text\n```\n")
                (with-current-buffer (djot-render-buffer)
                  (font-lock-mode 1)
                  (font-lock-ensure)))
              (with-temp-buffer
                (insert "``` =html\n<!-- short -->\n```\n\nHi *world*!\n")
                (with-current-buffer (djot-render-buffer)
                  (font-lock-ensure)
                  (let ((html (buffer-substring-no-properties
                               (point-min) (point-max)))
                        actual expected)
                    (dotimes (i (buffer-size))
                      (let ((pos (1+ i)))
                        (push (list (get-text-property pos 'face)
                                    (get-text-property pos 'syntax-table))
                              actual)))
                    (with-temp-buffer
                      (insert html)
                      (html-mode)
                      (font-lock-mode 1)
                      (font-lock-ensure)
                      (dotimes (i (buffer-size))
                        (let ((pos (1+ i)))
                          (push (list (get-text-property pos 'face)
                                      (get-text-property pos 'syntax-table))
                                expected))))
                    (should (equal actual expected)))))
              (when-let* ((p (get-buffer "*djot-html*")))
                (kill-buffer p))))
          ;; 2. Preview, export and render-file evaluate callbacks in caller.
          (let ((buf (find-file-noselect src-file)))
            (unwind-protect
                (with-current-buffer buf
                  (setq buffer-read-only t)
                  (let* (seen
                         (opts
                          (list :symbol-handler
                                (lambda (_)
                                  (push (list (current-buffer)
                                              buffer-file-name
                                              default-directory
                                              coding-system-for-write)
                                        seen)
                                  (ignore-errors (insert "LEAK"))
                                  "OK"))))
                    (let ((p (djot-render-buffer opts)))
                      (should (equal (with-current-buffer p (buffer-string))
                                     "<p>Hi OK <a href=\"a.dj\">g</a></p>\n"))
                      (with-current-buffer p
                        (visual-line-mode 1)
                        (set-buffer-modified-p nil)
                        (setq buffer-undo-list nil)))
                    (let ((p (dlet ((html-mode-hook
                                     (list (lambda ()
                                             (error "Unexpected re-init")))))
                               (djot-render-region 1 9 opts))))
                      (with-current-buffer p
                        (should (equal (buffer-string) "<p>Hi OK</p>\n"))
                        (should (bound-and-true-p visual-line-mode))
                        (undo-boundary)
                        (undo 1)
                        (should (equal (buffer-string)
                                       "<p>Hi OK <a href=\"a.dj\">g</a></p>\n"))
                        (should-not (buffer-modified-p))))
                    (djot-export out-preview-exp opts)
                    (djot-render-file src-file out-frag opts)
                    (with-temp-buffer
                      (insert-file-contents out-frag)
                      (should (equal (buffer-string)
                                     "<p>Hi OK <a href=\"a.dj\">g</a></p>\n")))
                    (dolist (ctx seen)
                      (should (eq (nth 0 ctx) buf))
                      (should (equal (file-truename (nth 1 ctx))
                                     (file-truename src-file)))
                      (should (equal (file-truename (nth 2 ctx))
                                     (file-truename sub)))
                      (should-not (eq (nth 3 ctx) 'utf-8-unix))))
                  ;; Visited buffer and file commands: type and missing-input
                  ;; checks fail with accurate signals.
                  (should-error (djot-export 123) :type 'wrong-type-argument)
                  (should-error (djot-export "") :type 'file-error)
                  (should-error (djot-render-file nil "absent/out.html")
                                :type 'wrong-type-argument)
                  (should-error (djot-export-file nil "absent/out.html")
                                :type 'wrong-type-argument)
                  (should-error (djot-render-file src-file 123)
                                :type 'wrong-type-argument)
                  (should-error (djot-export-file src-file 123)
                                :type 'wrong-type-argument)
                  (let ((missing (expand-file-name "no-dir/in.dj" dir)))
                    (should-error (djot-render-file missing)
                                  :type 'file-missing)
                    (should-error (djot-export-file missing)
                                  :type 'file-missing))
                  ;; Indirect buffer inherits base file for defaults and guard.
                  (let ((ib (make-indirect-buffer buf "djot-audit-ind"))
                        (ind-out (expand-file-name "ind.html" sub)))
                    (unwind-protect
                        (with-current-buffer ib
                          (should-error (djot-export src-file)
                                        :type 'user-error)
                          (delete-file out-preview-exp)
                          (should (equal (djot-export) out-preview-exp))
                          (delete-file out-preview-exp)
                          (let (rfn)
                            (let ((read-file-name-function
                                   (lambda (&rest args)
                                     (setq rfn args)
                                     (nth 2 args))))
                              (should (equal
                                       (call-interactively #'djot-export)
                                       out-preview-exp)))
                            (should (equal (car rfn)
                                           (format-prompt "Export Djot HTML to"
                                                          "post.html")))
                            (should (equal (nth 1 rfn)
                                           (file-name-directory
                                            out-preview-exp)))
                            (should (equal (nth 2 rfn) out-preview-exp))
                            (should-not (nth 4 rfn)))
                          (djot-export ind-out)
                          (dolist (f (list out-preview-exp ind-out))
                            (with-temp-buffer
                              (insert-file-contents f)
                              (should (string-search "<title>post</title>\n"
                                                     (buffer-string))))))
                      (kill-buffer ib))))
              (kill-buffer buf)))
          (with-temp-buffer
            (insert "Draft.\n")
            (let ((unvis-out (expand-file-name "unvis.html" sub))
                  rfn)
              (let ((read-file-name-function
                     (lambda (&rest args)
                       (setq rfn args)
                       unvis-out)))
                (should (equal (call-interactively #'djot-export) unvis-out)))
              (should (equal (car rfn)
                             (format-prompt "Export Djot HTML to" nil)))
              (should-not (nth 1 rfn))
              (should-not (nth 2 rfn))
              (should-not (nth 4 rfn))))
          ;; 3. Unsaved `.html' buffer and pre-render overwrite protection.
          (let* ((calls 0)
                 (opts (list :symbol-handler
                             (lambda (_) (setq calls (1+ calls)) "OK")))
                 (ub (find-file-noselect unsaved-html)))
            (unwind-protect
                (with-current-buffer ub
                  (insert ":ok:\n")
                  (should-error (djot-export nil opts) :type 'user-error)
                  (should-not (file-exists-p unsaved-html))
                  (set-buffer-modified-p nil))
              (kill-buffer ub))
            (should-error (djot-render-file self-html nil opts)
                          :type 'user-error)
            (should-error (djot-export-file self-html nil opts)
                          :type 'user-error)
            (should (= calls 0)))
          ;; 4. Pure lone CR and mixed CRLF/CR preserve INLINE-04 on disk.
          (dolist (raw '("a\rb" "a\r\nb\rc\n"))
            (let ((coding-system-for-write 'no-conversion))
              (with-temp-file cr-file
                (set-buffer-multibyte nil)
                (insert raw)))
            (djot-render-file cr-file cr-frag)
            (djot-export-file cr-file cr-page)
            (with-temp-buffer
              (let ((coding-system-for-read 'utf-8-unix))
                (insert-file-contents cr-frag))
              (should (equal (buffer-string) (djot-render-html raw))))
            (with-temp-buffer
              (let ((coding-system-for-read 'utf-8-unix))
                (insert-file-contents cr-page))
              (should (equal (buffer-string)
                             (djot-export-html
                              raw '(:default-title "cr"))))))
          ;; 5. Keep `write-region' interruptible and clean up `.djot-*'.
          (let (quit-state
                (orig (symbol-function 'write-region)))
            (cl-letf (((symbol-function 'write-region)
                       (lambda (&rest args)
                         (setq quit-state inhibit-quit)
                         (apply orig args))))
              (djot-render-file src-file out-frag))
            (should-not quit-state)
            (cl-letf (((symbol-function 'write-region)
                       (lambda (&rest _) (signal 'quit nil))))
              (should (condition-case nil
                          (progn (djot-render-file src-file out-frag) nil)
                        (quit t))))
            (should-not (directory-files sub nil "\\`\\.djot-"))))
      (when-let* ((p (get-buffer "*djot-html*"))) (kill-buffer p))
      (delete-directory dir t))))

(ert-deftest djot-test-render-html-unified-source ()
  "Test unified SOURCE handling in `djot-render-html' and `djot-export-html'."
  (should-not (fboundp 'djot-events-to-html))
  ;; `nil' is an empty event list for both fragment and page entries.
  (should (equal (djot-render-html nil) ""))
  (should (string-search "<body>\n</body>\n" (djot-export-html nil)))
  ;; Strings, reusable event lists, and Pull cursors share one entry point.
  (let* ((doc "# Title\n\nHi :ok: *world*.\n")
         (events (djot-parse doc))
         (snap (prin1-to-string events))
         (opts (list :symbol-handler (lambda (s) (and (equal s "ok") "OK"))))
         (expected (concat "<section id=\"Title\">\n<h1>Title</h1>\n"
                           "<p>Hi OK <strong>world</strong>.</p>\n"
                           "</section>\n")))
    (should (equal (djot-render-html doc opts) expected))
    (should (equal (djot-render-html events opts) expected))
    (should (equal (djot-render-html (djot-parser-create doc) opts) expected))
    (should (equal (prin1-to-string events) snap))
    (let ((p (djot-parser-create "One\n\nTwo :ok:")))
      (dotimes (_ 3) (djot-parser-next p))
      (should (equal (djot-render-html p opts) "<p>Two OK</p>\n"))
      (should (equal (djot-render-html p opts) ""))))
  ;; Reject invalid non-string, non-list, non-parser sources consistently.
  (dolist (bad '(42 foo [1 2]))
    (should-error (djot-render-html bad) :type 'wrong-type-argument)
    (should-error (djot-export-html bad) :type 'wrong-type-argument)))

(ert-deftest djot-test-parser-next-type-check ()
  "Test that `djot-parser-next' rejects non-parser arguments."
  (dolist (bad (list nil 42 "text" 'sym #'ignore (lambda () 'ev)))
    (let ((err (should-error (djot-parser-next bad)
                             :type 'wrong-type-argument)))
      (should (eq (cadr err) 'djot-parser-p))))
  (let ((p (djot-parser-create "Hi")))
    (should (equal (djot-parser-next p) '(start paragraph nil nil)))
    (should (equal (djot-parser-next p) '(str "Hi")))
    (should (equal (djot-parser-next p) '(end paragraph)))
    (should-not (djot-parser-next p))))

(ert-deftest djot-test-event-meta-shapes ()
  "Verify documented 4-tuple container and leaf event shapes."
  (let* ((doc (concat "{.sec}\n# H1\n\n"
                      "Para *s* _e_ `c` [sp]{.k} {=m=} {+i+} {-d-} "
                      "^u^ ~b~ $`x` $$`y` :ok: `r`{=html} "
                      "\"q\" 'a' ... -- ---\\\n\\ x\nsoft\n\n"
                      "[l](/u) ![alt](p.png) ![miss][nope] [^n] [^n]{.f}\n\n"
                      "> q\n\n::: box\nx\n:::\n\n"
                      "3. a\n\n- [x] t\n\n: dt\n\n  dd\n\n"
                      "```elisp\n(+ 1 2)\n```\n\n"
                      "``` =html\n<br>\n```\n\n"
                      "| h |\n|:-:|\n| d |\n\n^ cap\n\n"
                      "{.hr}\n---\n\n"
                      "[^n]: note\n"))
         (events (djot-parse doc))
         (plain-kinds '(section paragraph blockquote div table caption
                        emphasis strong code span mark insert delete
                        superscript subscript inline-math display-math
                        term definition footnote-section))
         (seen (make-hash-table :test #'eq)))
    (dolist (ev events)
      (pcase ev
        (`(start ,kind ,attrs ,props)
         (puthash kind t seen)
         (should (or (null attrs)
                     (and (consp attrs) (consp (car attrs))
                          (stringp (caar attrs)))))
         (cond
          ((memq kind plain-kinds)
           (should (null props)))
          ((eq kind 'heading)
           (should (integerp (plist-get props :level)))
           (should-not (plist-member props :attrs)))
          ((eq kind 'code-block)
           (should (stringp (plist-get props :lang)))
           (should-not (plist-member props :attrs)))
          ((eq kind 'list)
           (should (memq (plist-get props :kind)
                         '(bullet ordered task definition)))
           (should (plist-member props :tight))
           (should (plist-member props :style))
           (should (plist-member props :start))
           (should-not (plist-member props :attrs)))
          ((eq kind 'link)
           (should (plist-member props :href))
           (should-not (plist-member props :attrs)))
          ((eq kind 'image)
           (should (plist-member props :src))
           (should-not (plist-member props :attrs))
           (when (null (plist-get props :src))
             (should (stringp (plist-get props :reference)))))
          ((eq kind 'list-item)
           (should (memq (plist-get props :task) '(nil checked unchecked)))
           (should (plist-member props :tight)))
          ((eq kind 'table-row)
           (should (plist-member props :head)))
          ((eq kind 'table-cell)
           (should (plist-member props :head))
           (should (memq (plist-get props :align)
                         '(default left center right))))
          ((eq kind 'footnote-item)
           (should (stringp (plist-get props :label)))
           (should (integerp (plist-get props :num))))
          (t (ert-fail (format "Unexpected container kind: %S" kind)))))
        (`(end ,kind) (should (symbolp kind)))
        (`(thematic-break ,attrs)
         (puthash 'thematic-break t seen)
         (should (or (null attrs) (consp (car attrs)))))
        (`(footnote-ref ,label ,attrs)
         (puthash 'footnote-ref t seen)
         (should (stringp label))
         (should (or (null attrs) (consp (car attrs)))))
        (`(raw-inline ,fmt ,body)
         (puthash 'raw-inline t seen)
         (should (and (stringp fmt) (stringp body))))
        (`(raw-block ,fmt ,body)
         (puthash 'raw-block t seen)
         (should (and (stringp fmt) (stringp body))))
        (`(symbol ,name)
         (puthash 'symbol t seen)
         (should (stringp name)))
        (`(str ,s)
         (puthash 'str t seen)
         (should (stringp s)))
        (_ (puthash (car ev) t seen))))
    (dolist (k (append plain-kinds
                       '(heading code-block list link image list-item
                         table-row table-cell footnote-item
                         str softbreak hardbreak
                         non-breaking-space left-single-quote
                         right-single-quote left-double-quote
                         right-double-quote ellipses en-dash em-dash
                         symbol raw-inline raw-block thematic-break
                         footnote-ref)))
      (should (gethash k seen)))))

(ert-deftest djot-test-incremental-change-hook-preserves-match-data ()
  "Preserve caller `match-data' when `djot--edit-after' scans new `][' refs."
  (with-temp-buffer
    (insert "foo-123 bar\n\n[b]: https://djot.net\n")
    (djot-incremental-mode 1)
    (should (djot-buffer-events))
    ;; Out-of-bounds lookup on `djot--edit-table-block' returns nil cleanly.
    (should-not (djot--edit-table-block djot--edit-cache (point-max)))
    (goto-char (point-min))
    (should (re-search-forward "\\([a-z]+\\)-\\([0-9]+\\)"))
    (insert " [a][b]")
    (should (equal (match-string 1) "foo"))
    (should (equal (match-string 2) "123"))
    (should (equal (djot-buffer-events) (djot-parse (buffer-string))))))

(ert-deftest djot-test-incremental-peer-and-locate-guards ()
  "Guard empty-cache table lookup and isolate peer-buffer cache sync."
  (with-temp-buffer
    (djot-incremental-mode 1)
    (djot-buffer-events)
    (should-not (djot--edit-table-block djot--edit-cache 1))
    (insert "| a |\n|---|\n| b |\n")
    (djot-buffer-events)
    (should (djot--edit-table-block djot--edit-cache 1))
    (should-not (djot--edit-table-block djot--edit-cache (point-max))))
  (let ((base (generate-new-buffer " *djot-r03-base*"))
        ind ind2)
    (unwind-protect
        (progn
          (with-current-buffer base
            (insert "# Alpha\n\nPara one.\n\n# Beta\n\nPara two.\n")
            (djot-incremental-mode 1)
            (djot-buffer-events)
            (djot--headings))
          (setq ind (make-indirect-buffer base " *djot-r03-ind*"))
          ;; 1. Queue a dirty heading in `base', narrow it, then sync in `ind'.
          (with-current-buffer base
            (goto-char 3)
            (delete-char 5)
            (insert "Gamma")
            (should (djot--cache-dirty djot--edit-cache))
            (narrow-to-region 10 22)
            (goto-char 16))
          (with-current-buffer ind
            (djot-incremental-mode 1)
            (should (equal (djot-buffer-events)
                           (djot-parse (buffer-string))))
            (should (eq (djot--cache-tail djot--edit-cache)
                        (with-current-buffer base
                          (djot--cache-tail djot--edit-cache))))
            (should (equal (djot--headings)
                           '((1 1 "Gamma") (1 21 "Beta")))))
          (with-current-buffer base
            (should (equal (list (point-min) (point-max) (point))
                           '(10 22 16)))
            (widen)
            (djot--headings))
          ;; 2. A fresh indirect buffer adopts the immutable headings vector.
          (setq ind2 (make-indirect-buffer base " *djot-r03-ind2*"))
          (with-current-buffer ind2
            (djot-incremental-mode 1)
            (djot-buffer-events)
            (should (eq (djot--cache-headings djot--edit-cache)
                        (with-current-buffer ind
                          (djot--cache-headings djot--edit-cache)))))
          ;; 3. Borrowed trailing LF trimmed via peer sync preserves base state.
          (with-current-buffer base
            (goto-char (point-max))
            (insert "\n")
            (should (djot--cache-dirty djot--edit-cache))
            (narrow-to-region 10 22)
            (goto-char 16))
          (with-current-buffer ind2
            (should (equal (djot-buffer-events)
                           (djot-parse (buffer-string)))))
          (with-current-buffer base
            (should (equal (list (point-min) (point-max) (point))
                           '(10 22 16))))
          ;; 4. Cloned `used-ids' detects auto-ID collision on the next rename.
          (with-current-buffer ind
            (goto-char (point-min))
            (search-forward "# Beta")
            (replace-match "# Gamma")
            (should (equal (djot-buffer-events)
                           (djot-parse (buffer-string))))))
      (dolist (b (list ind2 ind base))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest djot-test-parser-non-string-errors ()
  "Non-string parser inputs and non-parser cursors signal typed errors."
  (dolist (bad (list nil 42 'foo [1 2] '(a b)))
    (should (equal (should-error (djot-parser-create bad)
                                 :type 'wrong-type-argument)
                   (list 'wrong-type-argument 'stringp bad)))
    (should (equal (should-error (djot-parse bad)
                                 :type 'wrong-type-argument)
                   (list 'wrong-type-argument 'stringp bad))))
  (dolist (bad (list nil "hi" 42))
    (should (equal (should-error (djot-parser-next bad)
                                 :type 'wrong-type-argument)
                   (list 'wrong-type-argument 'djot-parser-p bad)))))

(provide 'djot-tests)
;;; djot-tests.el ends here
