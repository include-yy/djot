;;; djot-guide.el --- Test the rendered syntax guide -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Load this file to register one ERT test per upstream HTML example.
;; Set DJOT_GUIDE_STRICT=1 to compare every case with the upstream output.
;; Otherwise each documented difference must reproduce exactly.

;;; Code:

(require 'ert)
(require 'xml)
(require 'djot-html)

(defconst djot-guide--root
  (expand-file-name ".." (file-name-directory
                          (or load-file-name buffer-file-name))))

(defun djot-guide--json (file)
  "Read FILE relative to the project root."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents (expand-file-name file djot-guide--root)))
    (json-parse-buffer :array-type 'list)))

(defun djot-guide--code (class)
  "Read one CLASS panel at point, decoding entities exactly once.
Parse only the escaped code element.  Preserve whitespace and empty
output, which are both meaningful in the published examples."
  (skip-chars-forward " \t\n")
  (unless (looking-at (concat "<div class=\"" class "\">[ \t\n]*<pre>"
                              "\\(<code>[^<]*</code>\\)</pre>[ \t\n]*</div>"))
    (error "Expected %s example at line %d" class (line-number-at-pos)))
  (let ((beg (match-beginning 1)) (end (match-end 1)) (next (match-end 0)))
    (goto-char next)
    (save-excursion
      (apply #'concat (xml-node-children (car (xml-parse-region beg end)))))))

(defun djot-guide--examples ()
  "Return the guide's (SOURCE . HTML) pairs in publication order."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix) pairs)
      (insert-file-contents
       (expand-file-name "spec/djot/doc/syntax.html" djot-guide--root))
      (while (search-forward "<div class=\"example\">" nil t)
        (let* ((source (djot-guide--code "djot"))
               (html (djot-guide--code "html")))
          (skip-chars-forward " \t\n")
          (unless (looking-at "</div>")
            (error "Malformed example at line %d" (line-number-at-pos)))
          (push (cons source html) pairs)))
      (nreverse pairs))))

(defun djot-guide--register (number pair known)
  "Register example NUMBER from PAIR and its optional KNOWN difference."
  (let* ((source (car pair)) (reference (cdr pair))
         (name (intern (format "djot-guide-%03d" number))))
    (ert-set-test
     name
     (make-ert-test
      :name name
      :body
      (lambda ()
        (ert-info ((format "Guide example %d: %S" number source))
          (let ((html (djot-render-html source)))
            (should (equal (djot-events-to-html (djot-parse source)) html))
            (if (and known (not (equal (getenv "DJOT_GUIDE_STRICT") "1")))
                (progn
                  (should (equal source (gethash "source" known)))
                  (should (equal reference (gethash "reference" known)))
                  (should-not (equal html reference))
                  (should (equal html (gethash "actual" known))))
              (should (equal html reference))))))))))

(defun djot-guide--register-all ()
  "Check the inventory before registering any examples."
  (let* ((manifest (djot-guide--json "spec/versions.json"))
         (count (gethash "guide_examples" (gethash "djot" manifest)))
         (pairs (djot-guide--examples))
         (records (djot-guide--json "test/fixtures/guide-differences.json"))
         (known (make-hash-table :test #'eql)))
    (unless (and (> count 0) (= count (length pairs)))
      (error "Expected %d guide examples, found %d" count (length pairs)))
    (dolist (record records)
      (let ((id (gethash "example" record)))
        (unless (and (integerp id) (<= 1 id count) (not (gethash id known)))
          (error "Invalid or duplicate guide difference: %S" id))
        (puthash id record known)))
    (message "Guide: %d examples, documented differences %S, strict=%s"
             count (mapcar (lambda (r) (gethash "example" r)) records)
             (equal (getenv "DJOT_GUIDE_STRICT") "1"))
    (dotimes (i count)
      (djot-guide--register (1+ i) (pop pairs) (gethash (1+ i) known)))))

(djot-guide--register-all)

(provide 'djot-guide)
;;; djot-guide.el ends here
