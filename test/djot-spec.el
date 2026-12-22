;;; djot-spec.el --- Upstream and differential tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Code:

(require 'ert)
(require 'djot-html)

(defconst djot-spec--root
  (expand-file-name ".." (file-name-directory
                          (or load-file-name buffer-file-name)))
  "Repository root relative to this test file.")

(defun djot-spec--file-name (relative)
  "Resolve RELATIVE against the checkout containing this test suite."
  (expand-file-name relative djot-spec--root))

(defun djot-spec--check (source html)
  "Compare SOURCE to HTML using both render paths."
  (should (equal (djot-render-html source) html))
  (should (equal (djot-events-to-html (djot-parse source)) html)))

(defun djot-spec--file (file)
  "Check unflagged Djot-to-HTML examples in FILE and return their count."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8) (count 0))
      (insert-file-contents file)
      (goto-char (point-min))
      (while (re-search-forward "^\\(`\\{3,\\}\\)\\([^`\n]*\\)\n" nil t)
        (let ((fence (match-string 1)) (flags (match-string 2))
              (start (point)) (line (line-number-at-pos)))
          (unless (re-search-forward (concat "^" fence "$") nil t)
            (error "Unclosed example in %s at %d" file line))
          ;; The a, ap flags request AST or source-position output.
          (when (string-empty-p flags)
            (let* ((body (buffer-substring start (match-beginning 0)))
                   (sep (string-match "^\\.\n" body)))
              (unless sep (error "Missing separator in %s at %d" file line))
              (ert-info ((format "%s:%d" file line))
                (djot-spec--check (substring body 0 sep)
                                  (substring body (+ sep 2))))
              (setq count (1+ count))))))
      count)))

(defun djot-spec--html-count (dir)
  "Use the snapshot manifest for DIR, defaulting to the pinned count."
  (let ((candidate (expand-file-name "../../versions.json"
                                     (file-name-as-directory dir))))
    (with-temp-buffer
      (insert-file-contents (if (file-exists-p candidate) candidate
                              (djot-spec--file-name "spec/versions.json")))
      (let* ((version (gethash "djot.js" (json-parse-buffer)))
             (examples (gethash "examples" version)))
        (gethash "html" examples)))))

(ert-deftest djot-spec-upstream ()
  "Exercise the pinned djot.js test directory, excluding Lua filters."
  (let ((dir (or (getenv "DJOT_TEST_DIR")
                 (djot-spec--file-name "spec/djot.js/test")))
        (total 0))
    (dolist (file (directory-files dir t "\\.test\\'"))
      (unless (equal (file-name-nondirectory file) "filters.test")
        (setq total (+ total (djot-spec--file file)))))
    (message "Checked %d upstream HTML examples" total)
    (should (= total (djot-spec--html-count dir)))))

(defun djot-spec--check-pull (source)
  "Check that pull parsing agrees with full parsing on SOURCE."
  (let ((parser (djot-parser-create source))
        events event)
    (while (setq event (djot-parser-next parser))
      (push event events))
    (should (equal (nreverse events) (djot-parse source)))))

(defun djot-spec--clarification-decode (flags source html file line)
  "Apply clarification FLAGS to SOURCE and HTML at FILE:LINE."
  (dolist (flag (split-string flags nil t))
    (pcase flag
      ("no-eol"
       (unless (string-suffix-p "\n" source)
         (error "Flag no-eol requires trailing newline in %s:%d" file line))
       (setq source (substring source 0 -1)))
      ("cr"
       (setq source (string-replace "\\r" "\r" source))
       (setq html (string-replace "\\r" "\r" html)))
      (_ (error "Unknown clarification flag %S in %s:%d" flag file line))))
  (cons source html))

(defun djot-spec--clarification-file (file)
  "Check Djot Clarified Profile examples in FILE and return their count."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix) (count 0))
      (insert-file-contents file)
      (goto-char (point-min))
      (while (re-search-forward "^\\(`\\{3,\\}\\)\\([^`\n]*\\)\n" nil t)
        (let ((fence (match-string 1)) (flags (match-string 2))
              (start (point)) (line (line-number-at-pos)))
          (unless (re-search-forward (concat "^" fence "$") nil t)
            (error "Unclosed example in %s at %d" file line))
          (let* ((body (buffer-substring start (match-beginning 0)))
                 (sep (string-match "^\\.\n" body)))
            (unless sep (error "Missing separator in %s at %d" file line))
            (let ((pair (djot-spec--clarification-decode
                         flags (substring body 0 sep)
                         (substring body (+ sep 2)) file line)))
              (ert-info ((format "%s:%d" file line))
                (djot-spec--check (car pair) (cdr pair))
                (djot-spec--check-pull (car pair)))
              (setq count (1+ count))))))
      count)))

(ert-deftest djot-spec-clarifications ()
  "Exercise the self-maintained Djot Clarified Profile .test suite."
  (let ((dir (djot-spec--file-name "spec/clarifications"))
        (total 0))
    (dolist (file (directory-files dir t "\\.test\\'"))
      (setq total (+ total (djot-spec--clarification-file file))))
    (message "Checked %d clarification HTML examples" total)
    (should (> total 0))))

(ert-deftest djot-spec-boundaries ()
  "Check saved djot.js HTML and agreement between pull and full parsing."
  (let ((cases (with-temp-buffer
                 (let ((coding-system-for-read 'utf-8))
                   (insert-file-contents
                    (djot-spec--file-name
                     "test/fixtures/inline-boundaries.json")))
                 (json-parse-buffer :object-type 'alist :array-type 'list))))
    (should (= (length cases) 194))
    (dolist (fixture cases)
      (let* ((source (alist-get 'source fixture))
             (parser (djot-parser-create source))
             events event)
        (ert-info ((format "Input: %S" source))
          (djot-spec--check source (alist-get 'html fixture))
          (while (setq event (djot-parser-next parser)) (push event events))
          (should (equal (nreverse events) (djot-parse source))))))
    (message "Checked %d saved boundary examples" (length cases))))

(ert-deftest djot-spec-documents ()
  "Check full documents from the two snapshots without external tools."
  (let ((docs (with-temp-buffer
                (insert-file-contents
                 (djot-spec--file-name "test/corpus/stage-one.json"))
                (gethash "documents" (json-parse-buffer :array-type 'list))))
        (count 0))
    (dolist (doc docs)
      (let ((name (gethash "path" doc)))
        (when (string-suffix-p ".md" name)
          (ert-info ((format "Document %s" name))
            (let* ((source (with-temp-buffer
                             (let ((coding-system-for-read 'utf-8-unix))
                               (insert-file-contents
                                (djot-spec--file-name (concat "spec/" name))))
                             (buffer-string)))
                   (events (djot-parse source))
                   (parser (djot-parser-create source))
                   (html (djot-render-html source))
                   pulled event)
              (while (setq event (djot-parser-next parser))
                (push event pulled))
              (should (equal (nreverse pulled) events))
              (should (equal html (djot-events-to-html events)))
              (let ((encoded (encode-coding-string html 'utf-8-unix)))
                (should (equal (secure-hash 'sha256 encoded)
                               (gethash "reference" doc))))
              (setq count (1+ count)))))))
    (should (= count 7))))

(ert-deftest djot-spec-differential ()
  "Compare generated inputs with a locally built copy of djot.js."
  (skip-unless (getenv "DJOT_JS"))
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (unless (zerop (call-process
                      "node" nil t nil
                      (djot-spec--file-name "test/differential.cjs")))
        (error "Reference renderer failed: %s" (buffer-string))))
    (goto-char (point-min))
    (let ((cases (json-parse-buffer :array-type 'list)))
      (should cases)
      (dolist (pair cases)
        (ert-info ((format "Input: %S" (car pair)))
          (djot-spec--check (car pair) (cadr pair))))
      (message "Checked %d differential examples" (length cases)))))

(provide 'djot-spec)
;;; djot-spec.el ends here
