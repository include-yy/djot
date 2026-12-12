;;; initial.el --- Replay the first Djot revision -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; From the root of a full clone, run in a fresh Emacs process:
;; emacs -Q --batch -l test/initial.el -f djot-initial-check
;; These observations describe f73ec0e only.  Some outputs changed later.

;;; Code:

(require 'ert)

(declare-function djot-parser-create "djot" (str))
(declare-function djot-parser-next "djot" (parser))
(declare-function djot-parse "djot" (str))
(declare-function djot-events-to-html "djot" (events))
(declare-function djot-render-html "djot" (str))

(defconst djot-initial--commit "f73ec0ee17233c5bbf27396648a6242bb5618a16")

(defconst djot-initial--examples
  '(("a\\*" "<p>a*</p>\n")
    ("a\r\nb\n" "<p>a\nb</p>\n")
    ("a < b & c" "<p>a &lt; b &amp; c</p>\n")
    ("w{.a}{.b}" "<p><span class=\"a b\">w</span></p>\n")
    ("[r][]\n\n[r]: /a\n[r]: /b" "<p><a href=\"/a\">r</a></p>\n")
    ("# A/B" "<section id=\"AB\">\n<h1>A/B</h1>\n</section>\n")
    ("> # A" "<blockquote>\n<h1 id=\"A\">A</h1>\n</blockquote>\n")
    ("---" "<hr>\n")
    ("~~~\n<&\n~~~" "<pre><code>&lt;&amp;\n</code></pre>\n")
    ("::: a\nx\n:::" "<div class=\"a\">\n<p>x</p>\n</div>\n")
    ("i. a\nii. b" "<ol type=\"i\">\n<li>\na\n</li>\n<li>\nb\n</li>\n</ol>\n")
    ("|x|\n|-|\n\n^ C"
     "<table>\n<caption>C</caption>\n<tr>\n<th>x</th>\n</tr>\n</table>\n")
    ("`x`" "<p><code>x</code></p>\n")
    ("$`x`" "<p><span class=\"math inline\">\\(x\\)</span></p>\n")
    ("`<i>`{=html}" "<p><i></p>\n")
    ("[x](a(b))" "<p><a href=\"a(b)\">x</a></p>\n")
    ("![x](u)" "<p><img alt=\"x\" src=\"u\"></p>\n")
    ("![x][missing]" "<p>!<a>x</a></p>\n")
    ("{=x=}" "<p><mark>x</mark></p>\n")
    ("*_x_*" "<p><strong><em>x</em></strong></p>\n")
    ("*x" "<p>*x</p>\n")
    ("\"x\"" "<p>\u201cx\u201d</p>\n")))

(defun djot-initial--load (dir file)
  "Load the original FILE from Git via a fresh copy in DIR."
  (let ((path (expand-file-name file dir)))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (let ((coding-system-for-read 'no-conversion)
            (coding-system-for-write 'no-conversion))
        (unless (eq 0 (call-process "git" nil t nil "cat-file" "blob"
                                    (concat djot-initial--commit ":" file)))
          (error "Cannot read %s at %s. Check Git history and working directory"
                 file djot-initial--commit))
        (write-region nil nil path nil 'silent)))
    (load path nil t t)))

(defun djot-initial--check-examples (verbose)
  "Check the original API and print events if VERBOSE is non-nil."
  (dolist (pair djot-initial--examples)
    (let* ((text (car pair))
           (expected (cadr pair))
           (parser (djot-parser-create text))
           (events (aref parser 1))
           pulled event)
      (while (setq event (djot-parser-next parser)) (push event pulled))
      (should-not (djot-parser-next parser))
      (should (equal events (nreverse pulled)))
      (should (equal events (djot-parse text)))
      (should (equal expected (djot-events-to-html events)))
      (should (equal expected (djot-render-html text)))
      (when verbose (prin1 (list text events expected)) (terpri))))
  (let ((events (djot-parse "[^a]\n\n[^a]: [^b]\n[^b]: x")) items)
    (dolist (ev events)
      (when (and (eq (car ev) 'start) (eq (cadr ev) 'footnote-item))
        (push (nth 2 ev) items)))
    (should (equal (nreverse items) '((:label "a" :num 1) (:label "b" :num 2))))
    (when verbose (prin1 events) (terpri))))

(defun djot-initial--observe (verbose)
  "Observe function entry during the old tests, then run extra examples.
VERBOSE also prints the historical event streams."
  (let ((history (assoc (symbol-file 'djot-parse) load-history))
        probes hits)
    (unwind-protect
        (progn
          (dolist (entry (cdr history))
            (when (eq (car-safe entry) 'defun)
              (let* ((fn (cdr entry))
                     (probe (lambda (&rest _)
                              (unless (memq fn hits) (push fn hits)))))
                (push (cons fn probe) probes)
                (advice-add fn :before probe))))
          (should (= 46 (length probes)))
          (let ((stats (ert-run-tests-batch "^djot-test-")))
            (should (= 7 (ert-stats-total stats)
                       (ert-stats-completed-expected stats))))
          (message "Historical ERT called %d/%d functions"
                   (length hits) (length probes))
          (should (= 45 (length hits)))
          (should-not (memq 'djot--ascii-punct-p hits))
          (should (equal (djot-render-html "a\\*") "<p>a*</p>\n"))
          (should (memq 'djot--ascii-punct-p hits))
          (djot-initial--check-examples verbose)
          (should (= (length hits) (length probes)))
          (message "%d HTML checks and nested notes passed, %d/%d called"
                   (length djot-initial--examples) (length hits)
                   (length probes)))
      (dolist (pair probes) (advice-remove (car pair) (cdr pair))))))

(defun djot-initial-check (&optional verbose)
  "Replay the first Djot commit in batch mode, optionally with VERBOSE output."
  (unless (and noninteractive (not (featurep 'djot)))
    (error "Run test/initial.el alone with emacs -Q --batch"))
  (let ((dir (make-temp-file "djot-initial-" t))
        (print-escape-newlines t)
        (print-escape-multibyte t))
    (unwind-protect
        (progn
          (djot-initial--load dir "djot.el")
          (djot-initial--load dir "djot-tests.el")
          (message "Emacs %s, %s" emacs-version djot-initial--commit)
          (djot-initial--observe verbose))
      (delete-directory dir t))))

;;; initial.el ends here
