;;; djot-mode-edit.el --- Djot inline edit helpers -*- lexical-binding: t; -*-

;; Copyright (C) 2026 include-yy <yy@egh0bww1.com>
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Layer 3 inline markup toggles, link insertion/rewriting, footnote
;; commands and structure block templates for `djot-mode'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'djot-mode-base)
(require 'djot-mode-outline)
(require 'djot-mode-nav)

;;;; Structure template options

(defcustom djot-structure-template-alist
  '((?s "code" "Code block")
    (?d "div" "Fenced div")
    (?q "quote" "Blockquote")
    (?h "html" "Raw HTML block")
    (?c "comment" "Comment block")
    (?t "table" "Pipe table"))
  "Single-key structure templates for `djot-insert-structure-template'.
Each entry has the form (KEY TYPE DESCRIPTION)."
  :type '(repeat (list character
                       (choice (const "code")
                               (const "div")
                               (const "quote")
                               (const "html")
                               (const "comment")
                               (const "table"))
                       string))
  :group 'djot)

;;;; Inline markup and link commands

(defun djot--max-char-run (text char)
  "Return the longest contiguous run of CHAR in TEXT."
  (let ((best 0)
        (cur 0)
        (len (length text))
        (i 0))
    (while (< i len)
      (if (eq (aref text i) char)
          (setq cur (1+ cur)
                best (max best cur))
        (setq cur 0))
      (setq i (1+ i)))
    best))

(defun djot--wrap-code-string (text)
  "Wrap TEXT in Djot verbatim backticks, padding around boundary backticks."
  (let* ((fence (make-string (1+ (djot--max-char-run text ?\`)) ?\`))
         (len (length text))
         (pad-left (if (and (> len 0) (eq (aref text 0) ?\`)) " " ""))
         (pad-right (if (and (> len 0) (eq (aref text (1- len)) ?\`))
                        " " "")))
    (concat fence pad-left text pad-right fence)))

(defun djot--unwrap-code-string (text)
  "Remove Djot verbatim boundary space padding from inner code TEXT."
  (let ((len (length text))
        (beg 0)
        (end (length text)))
    (when (and (>= len 2) (eq (aref text 0) ?\s) (eq (aref text 1) ?\`))
      (setq beg 1))
    (when (and (>= (- end beg) 2)
               (eq (aref text (1- end)) ?\s)
               (eq (aref text (- end 2)) ?\`))
      (setq end (1- end)))
    (if (and (= beg 0) (= end len))
        text
      (substring text beg end))))

(defun djot--inline-node-at (pos kind)
  "Return the innermost source-path entry of KIND at POS, or nil."
  (when (< pos (point-max))
    (let ((path (save-excursion (goto-char pos) (djot-source-path-at-point)))
          found)
      (dolist (entry path)
        (when (eq (plist-get entry :type) kind)
          (setq found entry)))
      found)))

(defun djot--inline-close-delim-end (node)
  "Return buffer position right after the closing delimiter of inline NODE."
  (let* ((type (plist-get node :type))
         (close (plist-get node :close))
         (cbeg (car close))
         (cend (cdr close)))
    (pcase type
      ('code
       (let ((p cbeg))
         (while (and (< p cend) (eq (char-after p) ?\`))
           (setq p (1+ p)))
         p))
      ('span (1+ cbeg))
      ((or 'strong 'emphasis 'superscript 'subscript)
       (if (and (< (1+ cbeg) cend) (eq (char-after (1+ cbeg)) ?\}))
           (+ cbeg 2)
         (1+ cbeg)))
      (_ (min cend (+ cbeg 2))))))

(defun djot--unwrap-inline-node (node &optional keep-pos)
  "Remove the delimiters of inline NODE.
Preserve trailing attributes and comments on non-span nodes; refuse to
unwrap `span' nodes that carry non-empty attributes.  When KEEP-POS is
non-nil, keep point at the corresponding content offset."
  (let* ((open (plist-get node :open))
         (close (plist-get node :close))
         (obeg (car open))
         (oend (cdr open))
         (cbeg (car close))
         (cend (cdr close))
         (type (plist-get node :type))
         (is-code (eq type 'code)))
    (when (and obeg oend cbeg cend
               (<= (point-min) obeg oend cbeg cend (point-max)))
      (let* ((delim-end (djot--inline-close-delim-end node))
             (tail (if (< delim-end cend)
                       (buffer-substring-no-properties delim-end cend)
                     "")))
        (when (and (eq type 'span) (not (equal tail "{}")))
          (user-error "Cannot unwrap span with attributes"))
        (let* ((keep-tail (if (eq type 'span) "" tail))
               (inner (buffer-substring-no-properties oend cbeg))
               (clean (if is-code (djot--unwrap-code-string inner) inner))
               (lead-trim (if (and is-code
                                   (>= (length inner) 2)
                                   (eq (aref inner 0) ?\s)
                                   (eq (aref inner 1) ?\`))
                              1 0))
               (rel (and keep-pos
                         (max 0 (min (length clean)
                                     (- keep-pos oend lead-trim))))))
          (atomic-change-group
            (delete-region obeg cend)
            (goto-char obeg)
            (insert clean keep-tail))
          (goto-char (if rel (+ obeg rel) (+ obeg (length clean))))
          t)))))

(defun djot--inline-node-matching (beg end kind &optional node)
  "Return inline node of KIND matching span BEG..END, or nil.
When NODE is non-nil, inspect it instead of rescanning at BEG."
  (let* ((node (or node (djot--inline-node-at beg kind)))
         (open (and node (plist-get node :open)))
         (close (and node (plist-get node :close))))
    (when (and open close)
      (let* ((obeg (car open))
             (oend (cdr open))
             (cbeg (car close))
             (cend (cdr close))
             (delim-end (djot--inline-close-delim-end node))
             (code-match
              (and (eq kind 'code)
                   (<= oend beg end cbeg)
                   (let* ((inner (buffer-substring-no-properties oend cbeg))
                          (len (length inner))
                          (ltrim (if (and (>= len 2)
                                          (eq (aref inner 0) ?\s)
                                          (eq (aref inner 1) ?\`))
                                     1 0))
                          (rtrim (if (and (>= (- len ltrim) 2)
                                          (eq (aref inner (1- len)) ?\s)
                                          (eq (aref inner (- len 2)) ?\`))
                                     1 0)))
                     (and (= (+ oend ltrim) beg)
                          (= (- cbeg rtrim) end))))))
        (when (or (and (= obeg beg) (or (= cend end) (= delim-end end)))
                  (and (= oend beg) (= cbeg end))
                  code-match)
          node)))))

(defun djot--effective-quote-depth (pos)
  "Return effective blockquote depth at POS in the widened buffer."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char pos)
      (let ((before-q (djot--quote-depth-before pos))
            (path-q 0))
        (dolist (entry (djot-source-path-at-point))
          (when (eq (plist-get entry :type) 'blockquote)
            (setq path-q (1+ path-q))))
        (max before-q path-q)))))

(defun djot--inline-has-blank-line-p (text qdepth)
  "Return non-nil if TEXT has a blank line at quote depth QDEPTH."
  (or (string-match-p "\n[ \t]*\r?\n" text)
      (and (> qdepth 0)
           (string-match-p "\n[ \t]*\\(?:>[ \t]+\\)*>[ \t]*\r?\n" text))))

(defun djot--trailing-backslashes (str)
  "Return the number of trailing backslashes at the end of STR."
  (let ((i (1- (length str)))
        (n 0))
    (while (and (>= i 0) (eq (aref str i) ?\\))
      (setq n (1+ n) i (1- i)))
    n))

(defconst djot--leaf-or-container-types
  '(paragraph heading caption table-cell term code-block raw-block
    thematic-break link-definition footnote-definition list-item
    blockquote div table)
  "Source-path node types representing block structure rather than inline.")

(defun djot--inline-block-signature (path)
  "Return `(TYPE BEG END)' for the innermost block entry in PATH, or nil."
  (let (found)
    (dolist (entry path)
      (when (memq (plist-get entry :type) djot--leaf-or-container-types)
        (setq found (list (plist-get entry :type)
                          (plist-get entry :beg)
                          (plist-get entry :end)))))
    found))

(defun djot--inline-edit-reason (beg &optional end)
  "Return an error reason if BEG..END cannot safely hold inline markup."
  (save-restriction
    (widen)
    (cl-labels
        ((check-pos (pos)
           (let ((path (save-excursion
                         (goto-char pos)
                         (djot-source-path-at-point)))
                 reason)
             (dolist (entry path)
               (let ((tp (plist-get entry :type)))
                 (cond
                  ((memq tp '(code-block raw-block raw-inline inline-math
                              display-math attributes comment))
                   (setq reason
                         (format "Cannot toggle markup inside `%s'" tp)))
                  ((memq tp '(link image))
                   (when-let* ((close (plist-get entry :close)))
                     (when (<= (car close) pos)
                       (setq reason
                             "Cannot toggle inside link destination")))))))
             (cons reason path))))
      (let* ((res-a (check-pos beg))
             (reason (car res-a))
             (path-a (cdr res-a)))
        (when (and (not reason) end (> end beg))
          (let* ((res-b (check-pos (1- end)))
                 (path-b (cdr res-b)))
            (setq reason (car res-b))
            (unless (or reason
                        (equal (djot--inline-block-signature path-a)
                               (djot--inline-block-signature path-b)))
              (setq reason
                    "Inline markup cannot span multiple blocks"))))
        reason))))

(defun djot--unescaped-dollar-before-p (pos)
  "Return non-nil if widened POS immediately follows unescaped `$' or `$$'."
  (save-restriction
    (widen)
    (when (and (> pos (point-min)) (eq (char-before pos) ?$))
      (let ((p (1- pos)))
        (when (and (> p (point-min)) (eq (char-before p) ?$))
          (setq p (1- p)))
        (let ((bs 0))
          (while (and (> p (point-min)) (eq (char-before p) ?\\))
            (setq bs (1+ bs) p (1- p)))
          (cl-evenp bs))))))

(defun djot--raw-format-after-p (pos)
  "Return non-nil if widened POS is followed by `{=FORMAT}'."
  (save-restriction
    (widen)
    (when (and (< pos (point-max)) (eq (char-after pos) ?\{))
      (save-excursion
        (goto-char pos)
        (let ((line (buffer-substring-no-properties
                     pos (djot--logical-eol))))
          (and (djot--raw-format-end line 0 (length line)) t))))))

(defun djot--container-prefix-end (str &optional limit)
  "Return index past leading container prefixes in STR up to LIMIT."
  (let ((len (or limit (length str)))
        (i 0)
        (pref-end 0)
        (done nil))
    (while (and (not done) (< i len))
      (while (and (< i len) (djot--hspace-p (aref str i)))
        (setq i (1+ i)))
      (if (>= i len)
          (setq pref-end len done t)
        (let ((ch (aref str i)))
          (cond
           ((and (eq ch ?>)
                 (or (= (1+ i) len) (djot--hspace-p (aref str (1+ i)))))
            (setq i (1+ i))
            (when (and (< i len) (djot--hspace-p (aref str i)))
              (setq i (1+ i)))
            (setq pref-end i))
           ((and (eq ch ?\[)
                 (when-let* ((note (djot--footnote-def-match str i len)))
                   (let ((stop (cdr note)))
                     (when (and (> stop i)
                                (or (< stop len)
                                    (djot--hspace-p (aref str (1- stop)))))
                       (setq i stop pref-end stop)
                       t)))))
           ((when-let* ((lm (djot--list-marker-match str nil i len)))
              (let ((stop (aref lm 5)))
                (when (and (> stop i)
                           (or (< stop len)
                               (djot--hspace-p (aref str (1- stop)))))
                  (while (and (< stop len) (djot--hspace-p (aref str stop)))
                    (setq stop (1+ stop)))
                  (setq i stop pref-end stop)
                  t))))
           (t (setq done t))))))
    pref-end))

(defun djot--code-wrap-starts-fence-p (wbeg wend wrapped)
  "Return non-nil if WRAPPED in WBEG..WEND opens a Djot code fence."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char wbeg)
      (let* ((bol (line-beginning-position))
             (before (buffer-substring-no-properties bol wbeg))
             (nl (string-search "\n" wrapped))
             (first (if nl (substring wrapped 0 nl) wrapped))
             (after (if nl
                        ""
                      (save-excursion
                        (goto-char wend)
                        (buffer-substring-no-properties
                         wend (djot--logical-eol)))))
             (line (concat before first after))
             (len (length line))
             (i (djot--container-prefix-end line len))
             (m (djot--code-fence-match line i len)))
        (and m (or nl (>= (nth 1 m) 3)))))))

(defun djot--inline-balanced-span-p (text)
  "Return non-nil if TEXT has balanced unescaped `[' and `]'."
  (let ((i 0)
        (len (length text))
        (depth 0)
        (ok t))
    (while (and ok (< i len))
      (let ((ch (aref text i)))
        (cond
         ((eq ch ?\\)
          (if (< (1+ i) len)
              (setq i (+ i 2))
            (setq ok nil)))
         ((eq ch ?\[) (setq depth (1+ depth) i (1+ i)))
         ((eq ch ?\])
          (setq depth (1- depth) i (1+ i))
          (when (< depth 0) (setq ok nil)))
         (t (setq i (1+ i))))))
    (and ok (= depth 0))))

(defun djot--single-spanning-inline-p (kind str)
  "Return non-nil if parsing STR produces one KIND spanning the sole paragraph."
  (let* ((evs (djot-parse str))
         (first (car evs))
         (second (cadr evs))
         (tail (cdr (cdr evs)))
         (depth 1)
         (done nil)
         (ok (and (eq (car first) 'start) (eq (cadr first) 'paragraph)
                  (eq (car second) 'start) (eq (cadr second) kind))))
    (while (and ok tail (not done))
      (let ((ev (car tail)))
        (cond
         ((and (eq (car ev) 'start) (eq (cadr ev) kind))
          (setq depth (1+ depth)))
         ((and (eq (car ev) 'end) (eq (cadr ev) kind))
          (setq depth (1- depth))
          (when (= depth 0)
            (setq done t)
            (setq ok (equal (cdr tail) '((end paragraph))))))))
      (setq tail (cdr tail)))
    (and ok done)))

(defun djot--prepare-inline-wrap (kind open close wbeg wend text)
  "Validate wrapping TEXT at WBEG..WEND in KIND, returning wrapped string.
OPEN and CLOSE are the default delimiter strings for KIND."
  (if (eq kind 'code)
      (progn
        (when (djot--unescaped-dollar-before-p wbeg)
          (user-error "Code span immediately after `$' would parse as math"))
        (when (djot--raw-format-after-p wend)
          (user-error
           "Code span directly before `{=format}' would parse as raw inline"))
        (save-restriction
          (widen)
          (when (or (and (> wbeg (point-min)) (eq (char-before wbeg) ?\`))
                    (and (< wend (point-max)) (eq (char-after wend) ?\`)))
            (user-error "Code wrap cannot abut existing backticks")))
        (let ((wrapped (djot--wrap-code-string text)))
          (when (djot--code-wrap-starts-fence-p wbeg wend wrapped)
            (user-error "Multi-line code wrap would start a code block"))
          wrapped))
    (when (cl-oddp (djot--trailing-backslashes text))
      (user-error "Text ending with unescaped `\\' escapes closing delimiter"))
    (pcase kind
      ((or 'mark 'delete 'insert)
       (when (string-search close text)
         (user-error "Text cannot contain closing `%s' delimiter" close))
       (concat open text close))
      ('span
       (when (string-prefix-p "^" text)
         (user-error "Span text starting with `^' would parse as a footnote"))
       (unless (djot--inline-balanced-span-p text)
         (user-error "Span text has unbalanced `[' or `]'"))
       (save-restriction
         (widen)
         (when (and (< wend (point-max)) (eq (char-after wend) ?\{))
           (user-error "Span wrap cannot abut `{...}' attributes")))
       (concat open text close))
      (_
       (let* ((ch (aref open 0))
              (len (length text))
              (prev (save-restriction
                      (widen)
                      (and (> wbeg (point-min)) (char-before wbeg))))
              (next (save-restriction
                      (widen)
                      (and (< wend (point-max)) (char-after wend))))
              (brace (or (and (> len 0) (eq (aref text 0) ?\}))
                         (and (> len 0) (eq (aref text (1- len)) ?\}))
                         (eq prev ?\{)
                         (eq next ?\}))))
         (when (and (> len 0) (eq (aref text (1- len)) ?\{))
           (user-error "Cannot wrap text ending with `{' in `%c' markup" ch))
         (when (and (eq prev ?\{) (eq next ?\}))
           (user-error "Cannot wrap text enclosed in `{...}' braces"))
         (let* ((op (if brace (concat "{" open) open))
                (cl (if brace (concat close "}") close))
                (res (concat op text cl)))
           (when (string-search (char-to-string ch) text)
             (unless (djot--single-spanning-inline-p kind res)
               (user-error
                "Text contains unmatched `%c' delimiter" ch)))
           res))))))

(defun djot--toggle-inline (kind open close)
  "Toggle Djot inline markup KIND using OPEN and CLOSE delimiters.
When the region is active, unwrap KIND if it matches the selection or
wrap the selected text.  Without an active region, unwrap KIND around
point if present, or insert OPEN and CLOSE with point between them."
  (barf-if-buffer-read-only)
  (save-match-data
    (if-let* ((bounds (djot--active-region-bounds)))
        (let* ((beg (car bounds))
               (end (cdr bounds))
               (wbeg beg)
               (wend end)
               (blank-only nil))
          (unless (eq kind 'code)
            (save-excursion
              (goto-char beg)
              (skip-chars-forward " \t\r\n" end)
              (let ((tb (point)))
                (goto-char end)
                (skip-chars-backward " \t\r\n" tb)
                (if (< tb (point))
                    (setq wbeg tb wend (point))
                  (setq blank-only t)))))
          (let ((node-beg (djot--inline-node-at beg kind)))
            (if-let* ((node (or (djot--inline-node-matching
                                 beg end kind node-beg)
                                (and (not blank-only)
                                     (or (/= wbeg beg) (/= wend end))
                                     (djot--inline-node-matching
                                      wbeg wend kind
                                      (and (= wbeg beg) node-beg))))))
                (progn
                  (djot--unwrap-inline-node node)
                  (deactivate-mark))
              (when (and blank-only
                         (memq kind '(strong emphasis superscript subscript)))
                (user-error "Cannot wrap whitespace-only text in %s markup"
                            kind))
              (when-let* ((reason (djot--inline-edit-reason wbeg wend)))
                (user-error "%s" reason))
              (let ((text (buffer-substring-no-properties wbeg wend)))
                (when (djot--inline-has-blank-line-p
                       text (djot--effective-quote-depth wbeg))
                  (user-error "Inline markup cannot span blank lines"))
                (let ((wrapped (djot--prepare-inline-wrap
                                kind open close wbeg wend text)))
                  (atomic-change-group
                    (delete-region wbeg wend)
                    (goto-char wbeg)
                    (insert wrapped))
                  (deactivate-mark)
                  (goto-char (+ wbeg (length wrapped))))))))
      (let* ((pos (point))
             (node (djot--inline-node-at pos kind))
             (nopen (and node (plist-get node :open)))
             (nclose (and node (plist-get node :close))))
        (if (and nopen nclose (<= (car nopen) pos) (< pos (cdr nclose)))
            (progn
              (djot--unwrap-inline-node node pos)
              (when mark-active (deactivate-mark)))
          (when-let* ((reason (djot--inline-edit-reason pos)))
            (user-error "%s" reason))
          (let ((pair (concat open close)))
            (when (eq kind 'code)
              (when (djot--unescaped-dollar-before-p pos)
                (user-error
                 "Code span immediately after `$' would parse as math"))
              (when (djot--raw-format-after-p pos)
                (user-error
                 "Code span before `{=format}' would parse as raw inline"))
              (when (djot--code-wrap-starts-fence-p pos pos pair)
                (user-error "Code span here would start a code fence")))
            (atomic-change-group
              (insert pair))
            (when mark-active (deactivate-mark))
            (backward-char (length close))))))))

(defun djot-toggle-strong ()
  "Toggle Djot `*strong*' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'strong "*" "*"))

(defun djot-toggle-emph ()
  "Toggle Djot `_emph_' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'emphasis "_" "_"))

(defun djot-toggle-code ()
  "Toggle Djot verbatim code markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'code "`" "`"))

(defun djot-toggle-mark ()
  "Toggle Djot `{=mark=}' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'mark "{=" "=}" ))

(defun djot-toggle-delete ()
  "Toggle Djot `{-delete-}' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'delete "{-" "-}"))

(defun djot-toggle-insert ()
  "Toggle Djot `{+insert+}' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'insert "{+" "+}"))

(defun djot-toggle-superscript ()
  "Toggle Djot `^superscript^' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'superscript "^" "^"))

(defun djot-toggle-subscript ()
  "Toggle Djot `~subscript~' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'subscript "~" "~"))

(defun djot-toggle-span ()
  "Toggle Djot `[span]{}' markup on the active region or at point."
  (interactive "*")
  (djot--toggle-inline 'span "[" "]{}"))

(defun djot--link-url-candidates ()
  "Return completion candidates for `djot-insert-link': `#id' and `[ref]'."
  (let ((heads (gethash 'heading
                        (djot--defs-locations
                         (djot--defs-snapshot-with-anchors))))
        (refs (djot--xref-definitions-table t))
        cands)
    (when heads
      (maphash (lambda (k pos)
                 (when (and (integerp pos) (not (string-empty-p k)))
                   (push (concat "#" k) cands)))
               heads))
    (maphash (lambda (k pos)
               (let ((cand (concat "[" k "]")))
                 (when (and (integerp pos)
                            (not (string-empty-p k))
                            (djot--ref-target-p cand))
                   (push cand cands))))
             refs)
    (sort cands #'string<)))

(defun djot--clipboard-url ()
  "Return a trimmed HTTP(S) URL from the top of `kill-ring', or nil."
  (save-match-data
    (when-let* ((top
                 (or (cond
                      ((and kill-ring-yank-pointer
                            (memq (car kill-ring-yank-pointer) kill-ring))
                       (condition-case nil (current-kill 0 t) (error nil)))
                      ((null kill-ring)
                       (condition-case nil (current-kill 0 t) (error nil))))
                     (car kill-ring)))
                (_ (stringp top))
                (trimmed (substring-no-properties (string-trim top)))
                (_ (not (djot--raw-or-control-p trimmed)))
                (_ (let ((case-fold-search t))
                     (string-match-p
                      "\\`https?://[^ \t\r\n\f\v\u00a0]+\\'" trimmed))))
      trimmed)))

(defun djot--ref-target-p (url)
  "Return non-nil if URL has Djot `[ref]' or `[]' reference syntax."
  (let ((len (length url)))
    (when (and (>= len 2)
               (eq (aref url 0) ?\[)
               (eq (aref url (1- len)) ?\])
               (not (string-match-p "\n[ \t]*\r?\n" url)))
      (let ((i 1)
            (limit (1- len))
            (ok t))
        (while (and ok (< i limit))
          (let ((ch (aref url i)))
            (cond
             ((eq ch ?\\)
              (if (< (1+ i) limit)
                  (setq i (+ i 2))
                (setq ok nil)))
             ((memq ch '(?\[ ?\]))
              (setq ok nil))
             (t (setq i (1+ i))))))
        ok))))

(defun djot--encode-anchor-dest (url)
  "Percent-encode Djot link-syntax delimiters inside local fragment URL."
  (let ((i 0)
        (len (length url))
        parts)
    (while (< i len)
      (let ((ch (aref url i)))
        (push (pcase ch
                (?\( "%28")
                (?\) "%29")
                (?\[ "%5B")
                (?\] "%5D")
                (?\\ "%5C")
                (_ (char-to-string ch)))
              parts))
      (setq i (1+ i)))
    (apply #'concat (nreverse parts))))

(defun djot--encode-link-dest (url)
  "Escape Djot delimiter hazards in inline link destination URL."
  (if (string-prefix-p "#" url)
      (djot--encode-anchor-dest url)
    (let* ((len (length url))
           (escape (make-bool-vector len nil))
           (stack nil)
           (i 0)
           (bs 0))
      (while (< i len)
        (let ((ch (aref url i)))
          (cond
           ((eq ch ?\\) (setq bs (1+ bs)))
           ((cl-oddp bs) (setq bs 0))
           (t
            (setq bs 0)
            (cond
             ((eq ch ?\[) (aset escape i t))
             ((eq ch ?\() (push i stack))
             ((eq ch ?\))
              (if (null stack)
                  (aset escape i t)
                (let* ((open-i (pop stack))
                       (inner (substring url (1+ open-i) i)))
                  (when (string-match-p "[_*^~]" inner)
                    (aset escape open-i t)
                    (aset escape i t)))))))))
        (setq i (1+ i)))
      (dolist (open-i stack)
        (aset escape open-i t))
      (let (parts)
        (dotimes (j len)
          (when (aref escape j) (push "\\" parts))
          (push (char-to-string (aref url j)) parts))
        (when (cl-oddp bs) (push "\\" parts))
        (apply #'concat (nreverse parts))))))

(defun djot--format-link (text url)
  "Format Djot link from TEXT and URL, using reference syntax for `[ref]'."
  (when (djot--inline-has-blank-line-p url 0)
    (user-error "Link target cannot span blank lines"))
  (when (cl-oddp (djot--trailing-backslashes text))
    (user-error "Link text cannot end with an unescaped backslash"))
  (if (djot--ref-target-p url)
      (concat "[" text "]" url)
    (concat "[" text "](" (djot--encode-link-dest url) ")")))

(defun djot--strip-attr-group-key (group key)
  "Remove KEY=... entries from single `{...}' GROUP string."
  (let ((i 1)
        (limit (1- (length group)))
        tokens)
    (while (< i limit)
      (while (and (< i limit) (djot--ws-char-p (aref group i)))
        (setq i (1+ i)))
      (when (< i limit)
        (let ((start i)
              (ch (aref group i))
              (drop nil))
          (cond
           ((eq ch ?%)
            (setq i (1+ i))
            (while (and (< i limit) (not (eq (aref group i) ?%)))
              (setq i (1+ i)))
            (when (< i limit) (setq i (1+ i))))
           ((memq ch '(?. ?#))
            (while (and (< i limit) (not (djot--ws-char-p (aref group i))))
              (setq i (1+ i))))
           (t
            (while (and (< i limit)
                        (not (memq (aref group i) '(?= ?\s ?\t ?\r ?\n))))
              (setq i (1+ i)))
            (let ((kname (substring group start i)))
              (when (and (< i limit) (eq (aref group i) ?=))
                (setq i (1+ i))
                (if (and (< i limit) (eq (aref group i) ?\"))
                    (progn
                      (setq i (1+ i))
                      (while (and (< i limit)
                                  (not (eq (aref group i) ?\")))
                        (setq i (if (and (eq (aref group i) ?\\)
                                         (< (1+ i) limit))
                                    (+ i 2)
                                  (1+ i))))
                      (when (< i limit) (setq i (1+ i))))
                  (while (and (< i limit)
                              (not (djot--ws-char-p (aref group i))))
                    (setq i (1+ i))))
                (setq drop (string= kname key))))))
          (unless drop
            (push (substring group start i) tokens)))))
    (if tokens
        (concat "{" (mapconcat #'identity (nreverse tokens) " ") "}")
      "")))

(defun djot--strip-attr-key (tail key)
  "Remove KEY=... attributes across `{...}' groups in attribute string TAIL."
  (if (or (string-empty-p tail) (not (string-search key tail)))
      tail
    (let ((pos 0)
          (len (length tail))
          parts)
      (while (< pos len)
        (if (and (eq (aref tail pos) ?\{)
                 (when-let* ((_ (djot--parse-consecutive-attrs tail pos len)))
                   ;; Strip only from one single `{...}' group at a time.
                   (let ((end (let ((j (1+ pos))
                                    (in-q nil)
                                    (in-c nil))
                                (while (and (< j len)
                                            (or in-q in-c
                                                (not (eq (aref tail j) ?\}))))
                                  (let ((c (aref tail j)))
                                    (cond
                                     (in-c (when (eq c ?%) (setq in-c nil))
                                           (setq j (1+ j)))
                                     (in-q (if (and (eq c ?\\) (< (1+ j) len))
                                               (setq j (+ j 2))
                                             (when (eq c ?\") (setq in-q nil))
                                             (setq j (1+ j))))
                                     ((eq c ?%) (setq in-c t j (1+ j)))
                                     ((eq c ?\") (setq in-q t j (1+ j)))
                                     (t (setq j (1+ j)))))
                                  )
                                (min len (1+ j)))))
                     (push (djot--strip-attr-group-key
                            (substring tail pos end) key)
                           parts)
                     (setq pos end)
                     t)))
            nil
          (push (char-to-string (aref tail pos)) parts)
          (setq pos (1+ pos))))
      (apply #'concat (nreverse parts)))))

(defun djot--bracket-link-at-point (&optional bounds)
  "Return bracketed `link' source-path node for BOUNDS or containing point.
When BOUNDS `(BEG . END)' is given, require an exact `OBEG..CEND' match;
otherwise require `OBEG <= point < CEND' within the accessible buffer."
  (let* ((pos (if bounds (car bounds) (point)))
         (node (djot--inline-node-at pos 'link))
         (open (and node (plist-get node :open)))
         (close (and node (plist-get node :close))))
    (when (and open close
               (<= (point-min) (car open) (cdr open)
                   (car close) (cdr close) (point-max))
               (eq (char-after (car open)) ?\[)
               (if bounds
                   (and (= (car open) (car bounds))
                        (= (cdr close) (cdr bounds)))
                 (and (<= (car open) pos) (< pos (cdr close)))))
      node)))

(defun djot--replace-or-unwrap-link (node url &optional keep-pos)
  "Update destination of bracketed link NODE to URL, or unwrap when empty.
Preserve trailing attributes on NODE when replacing URL, removing any
overriding lowercase `href' attribute.  When KEEP-POS is non-nil, keep
point at the corresponding label offset."
  (let* ((open (plist-get node :open))
         (close (plist-get node :close))
         (obeg (car open))
         (oend (cdr open))
         (cbeg (car close))
         (cend (cdr close))
         (inner (buffer-substring-no-properties oend cbeg))
         (rel (and keep-pos
                   (max 0 (min (length inner) (- keep-pos oend))))))
    (if (string-empty-p url)
        (progn
          (atomic-change-group
            (delete-region obeg cend)
            (goto-char obeg)
            (insert inner))
          (when rel
            (goto-char (+ obeg rel))))
      (let* ((cpos (djot--link-close-delim-pos cbeg cend))
             (raw-tail (if (and cpos (< (1+ cpos) cend))
                           (buffer-substring-no-properties (1+ cpos) cend)
                         ""))
             (tail (djot--strip-attr-key raw-tail "href"))
             (rep (concat (djot--format-link inner url) tail)))
        (atomic-change-group
          (delete-region obeg cend)
          (goto-char obeg)
          (insert rep))
        (when (and rel (<= keep-pos cbeg))
          (goto-char (+ obeg 1 rel)))))))

(defun djot-insert-link (&optional url text)
  "Insert a Djot link `[TEXT](URL)' (or `[TEXT][ref]') or edit one at point.
Interactively, offer completion for `#id' anchors and `[ref]' definitions
and default to any HTTP(S) URL at the top of `kill-ring' when creating a
new link.  When the region is active, use it as the link text (or update
or unwrap a selected bracketed link).  Without an active region, when
TEXT is nil and point is inside an existing bracketed link, replace its
destination with URL or unwrap it when URL is empty; otherwise insert a
new link and place point inside any empty brackets or parentheses."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (let* ((bounds (djot--active-region-bounds))
            (editing (djot--bracket-link-at-point bounds))
            (_ (when (and bounds (not editing)
                          (djot--inline-has-blank-line-p
                           (buffer-substring-no-properties
                            (car bounds) (cdr bounds))
                           (djot--effective-quote-depth (car bounds))))
                 (user-error "Link text cannot span blank lines")))
            (default-url (unless editing (djot--clipboard-url)))
            (cands (djot--link-url-candidates))
            (prompt (cond
                     (editing "URL or #id (empty to unwrap): ")
                     (default-url
                      (format "URL or #id (default %s): " default-url))
                     (t "URL or #id: ")))
            (u (completing-read prompt cands nil nil nil nil default-url))
            (lbl (unless (or bounds editing) (read-string "Text: "))))
       (list u lbl))))
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((url (substring-no-properties (or url ""))))
      (if-let* ((bounds (djot--active-region-bounds)))
          (let ((beg (car bounds))
                (end (cdr bounds))
                (node (djot--bracket-link-at-point bounds)))
            (unless node
              (when (djot--inline-has-blank-line-p
                     (buffer-substring-no-properties beg end)
                     (djot--effective-quote-depth beg))
                (user-error "Link text cannot span blank lines")))
            (if node
                (djot--replace-or-unwrap-link node url)
              (let* ((inner (buffer-substring-no-properties beg end))
                     (formatted (djot--format-link inner url)))
                (atomic-change-group
                  (delete-region beg end)
                  (goto-char beg)
                  (insert formatted))
                (when (string-empty-p url)
                  (backward-char 1))))
            (deactivate-mark))
        (if-let* ((_ (null text))
                  (node (djot--bracket-link-at-point)))
            (djot--replace-or-unwrap-link node url (point))
          (let ((lbl (or text ""))
                (start (point)))
            (when (djot--inline-has-blank-line-p
                   lbl (djot--effective-quote-depth start))
              (user-error "Link text cannot span blank lines"))
            (let ((formatted (djot--format-link lbl url)))
              (atomic-change-group
                (insert formatted))
              (cond
               ((string-empty-p lbl) (goto-char (1+ start)))
               ((string-empty-p url) (backward-char 1))))))))))

;;;; Footnote commands

(defun djot--template-newline (pos)
  "Return CRLF or LF appropriate for template insertion near POS."
  (let ((nl (djot--line-ending-at pos)))
    (if (equal nl "\r\n")
        nl
      (djot--line-ending-at (point-min)))))

(defun djot--next-footnote-label (defs)
  "Return the smallest positive numeric footnote label not present in DEFS."
  (let ((n 1))
    (while (gethash (format "[^%d]" n) defs)
      (setq n (1+ n)))
    (number-to-string n)))

(defun djot--trim-footnote-label (raw)
  "Trim unescaped outer spaces/tabs from footnote label RAW, or nil on CR/LF."
  (when (and (stringp raw) (not (string-match-p "[\r\n]" raw)))
    (let* ((len (length raw))
           (beg 0)
           (end len))
      (while (and (< beg end) (djot--hspace-p (aref raw beg)))
        (setq beg (1+ beg)))
      (while (and (> end beg)
                  (djot--hspace-p (aref raw (1- end)))
                  (cl-evenp (djot--trailing-backslashes
                             (substring raw beg (1- end)))))
        (setq end (1- end)))
      (substring raw beg end))))

(defun djot--valid-footnote-label-p (name)
  "Return non-nil when NAME can form a valid single-line Djot footnote label."
  (let ((len (length name))
        (i 0)
        (ok (and (not (string-empty-p name))
                 (not (string-match-p "[\r\n]" name)))))
    (while (and ok (< i len))
      (let ((ch (aref name i)))
        (cond
         ((eq ch ?\\)
          (if (< (1+ i) len)
              (setq i (+ i 2))
            (setq ok nil)))
         ((memq ch '(?\[ ?\]))
          (setq ok nil))
         (t (setq i (1+ i))))))
    (when ok
      (let* ((norm (djot--normalize-ref name))
             (evs (djot-parse (concat "x[^" name "] `z` %}"))))
        (cl-some (lambda (ev)
                   (and (eq (car ev) 'footnote-ref)
                        (equal (cadr ev) norm)))
                 evs)))))

(defun djot--footnote-append-blocked-p (pos)
  "Return non-nil if appending at POS lies inside an unclosed code/raw block."
  (when (> pos (point-min))
    (save-excursion
      (goto-char (1- pos))
      (cl-some (lambda (entry)
                 (and (memq (plist-get entry :type) '(code-block raw-block))
                      (null (plist-get entry :close))))
               (djot-source-path-at-point)))))

(defun djot--footnote-insert-guard (pos name)
  "Signal a `user-error' if footnote NAME cannot safely be inserted at POS."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char pos)
      (when (and (> pos (point-min))
                 (eq (char-before pos) ?\])
                 (let ((p (1- pos))
                       (bs 0))
                   (while (and (> p (point-min)) (eq (char-before p) ?\\))
                     (setq bs (1+ bs) p (1- p)))
                   (cl-evenp bs)))
        (user-error
         "Cannot insert footnote directly after `]' (parses as link)"))
      (let ((path (djot-source-path-at-point))
            (in-cell nil))
        (dolist (entry path)
          (let ((tp (plist-get entry :type)))
            (when (memq tp '(code-block raw-block raw-inline inline-math
                             display-math attributes comment))
              (user-error "Cannot insert footnote inside `%s'" tp))
            (when (memq tp '(table-cell table-row table))
              (setq in-cell t))))
        (when (and in-cell
                   (string-match-p "\\(?:\\`\\|[^\\]\\)\\(?:\\\\\\\\\\)*|"
                                   name))
          (user-error
           "Footnote label in table cell cannot contain unescaped `|'"))))))

(defun djot-insert-footnote (&optional label)
  "Insert a Djot footnote reference `[^LABEL]' at point.
If no definition for LABEL exists, append `[^LABEL]: ' at the end of the
accessible buffer, push a jump marker for \\[xref-go-back], and move
point to the new definition."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (let* ((defs (djot--xref-definitions-table))
            (default (djot--next-footnote-label defs)))
       (list (read-string
              (format "Footnote label (default %s): " default)
              nil nil default)))))
  (barf-if-buffer-read-only)
  (save-match-data
    (let* ((defs (djot--xref-definitions-table))
           (raw (or label (djot--next-footnote-label defs)))
           (name (djot--trim-footnote-label raw))
           (key (and name (djot--normalize-ref name))))
      (unless (and name (djot--valid-footnote-label-p name)
                   (not (string-empty-p key)))
        (user-error "Invalid Djot footnote label"))
      (djot--footnote-insert-guard (point) name)
      (let ((exists (gethash (concat "[^" key "]") defs))
            (ref-pos (point))
            (narrowed-tail-nl nil))
        (when (not exists)
          (when (djot--footnote-append-blocked-p (point-max))
            (user-error
             "Cannot append footnote inside an unclosed code or raw block"))
          (when (buffer-narrowed-p)
            (let ((pmax (point-max)))
              (save-restriction
                (widen)
                (when (< pmax (point-max))
                  (save-excursion
                    (goto-char pmax)
                    (unless (and (bolp) (looking-at-p "[ \t]*\r?$"))
                      (setq narrowed-tail-nl
                            (let ((nl (djot--template-newline pmax)))
                              (if (looking-at-p "\r?\n")
                                  nl
                                (concat nl nl)))))))))))
        (atomic-change-group
          (insert "[^" name "]")
          (unless exists
            (setq ref-pos (point))
            (goto-char (point-max))
            (let* ((nl (djot--template-newline (point)))
                   (prev-blank
                    (and (bolp) (> (point) (point-min))
                         (save-excursion
                           (forward-line -1)
                           (looking-at-p "[ \t]*\r?$"))))
                   (sep (cond
                         (prev-blank "")
                         ((eq (char-before) ?\n) nl)
                         (t (concat nl nl))))
                   (def-pos nil))
              (insert sep "[^" name "]: ")
              (setq def-pos (point))
              (when narrowed-tail-nl
                (insert narrowed-tail-nl)
                (goto-char def-pos)))))
        (unless exists
          (when (djot--fold-reveal-point (point))
            (setq djot--fold-global-state nil))
          (save-excursion
            (goto-char ref-pos)
            (xref-push-marker-stack)))))))

(defun djot--footnote-context-at-point ()
  "Return `(ref . NAME)' or `(def . NAME)' for footnote at point, or nil."
  (let ((pos (djot--point-probe)))
    (save-restriction
      (widen)
      (save-excursion
        (goto-char pos)
        (let ((path (djot-source-path-at-point))
              found)
          (dolist (node (reverse path))
            (unless found
              (pcase (plist-get node :type)
                ('footnote-ref
                 (when-let* ((open (plist-get node :open))
                             (close (plist-get node :close)))
                   (setq found
                         (cons 'ref
                               (djot--normalize-ref
                                (djot--strip-attr-quote-cont
                                 (cdr open) (car close) nil t))))))
                ('footnote-definition
                 (save-excursion
                   (goto-char (djot--block-body-beg node))
                   (let ((line (buffer-substring-no-properties
                                (point) (djot--logical-eol))))
                     (when-let* ((m (djot--footnote-def-match line)))
                       (setq found (cons 'def (car m))))))))))
          found)))))

(defun djot--footnote-jump-to-ref (name)
  "Jump from footnote definition NAME to its reference in the buffer."
  (save-match-data
    (let ((refs (djot--xref-references (concat "[^" name "]"))))
      (cond
       ((null refs)
        (user-error "Footnote [^%s] is not referenced" name))
       ((null (cdr refs))
        (djot--visit-link (current-buffer) (car refs)))
       (t
        (let* ((cands
                (mapcar
                 (lambda (p)
                   (cons (save-restriction
                           (widen)
                           (save-excursion
                             (goto-char p)
                             (format
                              "L%d:%d: %s"
                              (line-number-at-pos p t)
                              (1+ (- p (line-beginning-position)))
                              (djot--xref-summary (current-buffer) p))))
                         p))
                 refs))
               (choice (completing-read
                        (format "Jump to reference of [^%s]: " name)
                        cands nil t))
               (pos (cdr (assoc choice cands))))
          (when pos (djot--visit-link (current-buffer) pos))))))))

(defun djot--footnote-digits (key text beg)
  "Locate the digits of numeric KEY in TEXT starting at BEG.
The parser normalizes whitespace, so an all-digit key is one contiguous
run even if the brackets span several lines with container prefixes."
  (when (string-match-p "\\`[0-9]+\\'" key)
    (string-search key text (+ beg 2))))

(defun djot--record-shadowed-gap (gap gaps)
  "Record indentation-sensitive end position after colon GAP in GAPS."
  (unless (gethash gap gaps)
    (save-excursion
      (goto-char gap)
      (let ((eol (djot--logical-eol)))
        (skip-chars-forward " \t" eol)
        (when (< (point) eol)
          (let ((tail (buffer-substring-no-properties (point) eol)))
            (when (or (djot--code-fence-match tail)
                      (djot--list-marker-match tail t)
                      (djot--footnote-def-match tail)
                      (djot--link-def-match tail))
              (puthash gap (point) gaps))))))))

(defun djot--collect-numeric-footnotes ()
  "Collect (POSITION KEY AFTER-COLON) records and indentation-sensitive gaps.
Live references come first in event order, followed by definitions in
source order, then unreferenced/shadowed-body references."
  (let ((gaps (make-hash-table :test #'eql))
        (all-tables nil)
        (shadowed-bodies nil)
        (def-pos (make-hash-table :test #'equal))
        live-refs unused-refs shadowed-refs defs target-list)
    (let* ((ref-cb
            (lambda (text smap beg _end cell)
              (when-let* ((event (car cell))
                          (_ (eq (car event) 'footnote-ref))
                          (key (cadr event))
                          (digits (djot--footnote-digits key text beg)))
                (push (list (1+ (djot--slice-map-pos smap digits)) key nil)
                      target-list))))
           (obs
            (djot--make-observer
             (lambda (kind beg _end _body _close)
               (when (memq kind '(code-block raw-block list footnote-definition
                                  link-definition))
                 (save-excursion
                   (goto-char (1+ beg))
                   (skip-chars-backward " \t")
                   (when (eq (char-before) ?:)
                     (puthash (point) (1+ beg) gaps)))))
             nil
             (lambda (table key src pos)
               (when (and pos (stringp src) (eq (aref src (1+ pos)) ?^))
                 (unless (memq table all-tables)
                   (push table all-tables))
                 (when-let* ((old (gethash key table)))
                   (push old shadowed-bodies))
                 (puthash key pos def-pos)
                 (when-let* ((digits (djot--footnote-digits key src pos))
                             (colon (string-search "]:" src digits)))
                   (push (list (1+ digits) key (+ colon 3)) defs))))
             ref-cb))
           (parser (save-restriction
                     (widen)
                     (djot--edit-parser (point-min) (point-max) obs)))
           (ctx (djot-parser--ctx parser)))
      (while (djot-parser-next parser))
      (setq live-refs (nreverse target-list)
            target-list nil)
      ;; Collect unreferenced footnote bodies in source definition order.
      (let* ((fn-state (djot--pstate-footnotes (djot-parser--state parser)))
             (seen (and fn-state (djot--fn-numbers fn-state)))
             (notes (djot--ctx-footnotes ctx))
             unused-list)
        (maphash (lambda (key body)
                   (unless (and seen (gethash key seen))
                     (when (> (length body) 0)
                       (push (cons (or (gethash key def-pos) 0) body)
                             unused-list))))
                 notes)
        (dolist (pair (sort unused-list :key #'car :lessp #'<))
          (djot--emit-ir-range (cdr pair) 0 (length (cdr pair)) ctx nil nil))
        (setq unused-refs (nreverse target-list)
              target-list nil)
        ;; Collect shadowed nested table entries not winning in NOTES, and emit
        ;; all shadowed definition IR bodies solely for reference rewriting.
        (dolist (table all-tables)
          (unless (eq table notes)
            (maphash (lambda (key body)
                       (when (and (vectorp body)
                                  (> (length body) 0)
                                  (not (eq body (gethash key notes))))
                         (push body shadowed-bodies)))
                     table)))
        (when shadowed-bodies
          (let ((saved (djot--ctx-observer ctx))
                (sh-obs (djot--make-observer nil nil nil ref-cb)))
            (unwind-protect
                (progn
                  (setf (djot--ctx-observer ctx) sh-obs)
                  (dolist (body (nreverse shadowed-bodies))
                    (when (> (length body) 0)
                      (djot--emit-ir-range body 0 (length body) ctx nil nil))))
              (setf (djot--ctx-observer ctx) saved))
            (setq shadowed-refs (nreverse target-list)))))
      ;; Populate same-line gaps for shadowed definitions skipped by Pass 2.
      (save-restriction
        (widen)
        (dolist (d defs)
          (djot--record-shadowed-gap (nth 2 d) gaps)))
      (let ((seen-pos (make-hash-table :test #'eql))
            (ordered nil))
        (dolist (item (nconc live-refs
                             (sort defs :key #'car :lessp #'<)
                             unused-refs
                             shadowed-refs))
          (unless (gethash (car item) seen-pos)
            (puthash (car item) t seen-pos)
            (push item ordered)))
        (cons (nreverse ordered) gaps)))))

(defun djot--footnote-gap-edit (start end delta)
  "Offset label growth DELTA in the gap START..END after the colon."
  (cond
   ((>= delta (- end start))
    (user-error "Add space after the footnote colon to preserve indentation"))
   ((> delta 0) (list start (+ start delta) ""))
   (t (list start start (make-string (- delta) ?\s)))))

(defun djot-renumber-footnotes ()
  "Renumber numeric Djot footnotes sequentially by first reference order.
Keep same-line container indentation by adjusting space after the colon.
Refuse the edit if there is too little space.  Leave named notes alone."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (pcase-let* ((`(,items . ,gaps) (djot--collect-numeric-footnotes))
                 (mapping (make-hash-table :test #'equal))
                 (count 0)
                 (changes nil))
      (pcase-dolist (`(,beg ,key ,gap) items)
        (let ((new (or (gethash key mapping)
                       (puthash key (number-to-string
                                     (1+ (hash-table-count mapping)))
                                mapping))))
          (unless (equal key new)
            (push (list beg (+ beg (length key)) new) changes)
            (cl-incf count)
            (when-let* ((end (gethash gap gaps))
                        (delta (- (length new) (length key)))
                        (_ (/= delta 0)))
              (push (djot--footnote-gap-edit gap end delta) changes)))))
      (dolist (edit changes)
        (unless (<= (point-min) (car edit) (cadr edit) (point-max))
          (user-error "Footnote extends outside the restriction")))
      (when changes
        (atomic-change-group
          (save-excursion
            (pcase-dolist (`(,beg ,end ,text)
                           (sort changes :key #'car :lessp #'>))
              (goto-char beg)
              (delete-region beg end)
              (insert text)))))
      (if changes
          (message "Renumbered %d numeric footnote occurrence(s)" count)
        (message "Numeric footnotes are already in order")))))

(defun djot-footnote-action (&optional arg)
  "Perform a context-sensitive Djot footnote action at point.
With prefix ARG, renumber numeric footnotes in reference order.
On a footnote reference, jump to its definition; on a footnote
definition, jump back to its reference; elsewhere, insert a new footnote."
  (interactive "P")
  (if arg
      (djot-renumber-footnotes)
    (pcase (djot--footnote-context-at-point)
      (`(ref . ,_name) (djot-follow-link))
      (`(def . ,name) (djot--footnote-jump-to-ref name))
      (_ (call-interactively #'djot-insert-footnote)))))

;;;; Structure templates

(defun djot--snap-crlf-pos (pos &optional forward)
  "Adjust POS if it falls between CR and LF of a CRLF pair.
When FORWARD is non-nil, snap past LF; otherwise snap before CR."
  (if (and (> pos (point-min)) (< pos (point-max))
           (eq (char-before pos) ?\r)
           (eq (char-after pos) ?\n))
      (if forward (1+ pos) (1- pos))
    pos))

(defun djot--check-narrowed-block-bounds (beg end)
  "Signal `user-error' if BEG..END abuts a mid-line narrowing boundary."
  (when (buffer-narrowed-p)
    (let ((pmin (point-min))
          (pmax (point-max)))
      (save-restriction
        (widen)
        (when (or (and (= beg pmin)
                       (save-excursion (goto-char beg) (not (bolp))))
                  (and (= end pmax)
                       (save-excursion
                         (goto-char end)
                         (and (not (bolp)) (< end (djot--logical-eol))))))
          (user-error
           "Cannot insert block template across a mid-line restriction"))))))

(defun djot--template-line-prefix (bol pos eol)
  "Analyze prefix BOL..POS before EOL for template insertion.
Return `(CONT-PREFIX NEED-SPACE QDEPTH)' when BOL..POS has only
whitespace and valid Djot `>' quote markers, or nil otherwise."
  (let ((p bol)
        (qdepth 0)
        (last-gt nil)
        (ok t))
    (while (and ok (< p pos))
      (let ((ch (char-after p)))
        (cond
         ((memq ch '(?\s ?\t))
          (setq p (1+ p) last-gt nil))
         ((and (djot--quote-marker-at-p p)
               (or (< (1+ p) pos) (= pos eol)
                   (and (< (1+ p) eol)
                        (djot--hspace-p (char-after (1+ p))))))
          (setq qdepth (1+ qdepth) p (1+ p) last-gt t))
         (t (setq ok nil)))))
    (when ok
      (let ((before (buffer-substring-no-properties bol pos)))
        (list (if last-gt (concat before " ") before) last-gt qdepth)))))

(defun djot--template-container-info (pos)
  "Inspect line prefix before POS on its physical line.
Return `(CONT-PREFIX NEED-SPACE QDEPTH AT-START)' where AT-START is t for
quote/whitespace prefixes, `after-opener' when ending at a list/footnote
opener, or nil when non-prefix prose precedes POS."
  (save-excursion
    (goto-char pos)
    (let ((bol (line-beginning-position))
          (eol (djot--logical-eol)))
      (if-let* ((info (djot--template-line-prefix bol pos eol)))
          (list (car info) (cadr info) (nth 2 info) t)
        (let* ((before (buffer-substring-no-properties bol pos))
               (len (length before))
               (cont (djot--block-cont-prefix before))
               (pref-end (djot--container-prefix-end before len))
               (qdepth 0))
          (dotimes (i pref-end)
            (when (eq (aref cont i) ?>)
              (setq qdepth (1+ qdepth))))
          (list (substring cont 0 pref-end)
                nil
                qdepth
                (and (= pref-end len) 'after-opener)))))))

(defun djot--template-blank-line (prefix qdepth)
  "Return blank separator line for container PREFIX at quote depth QDEPTH."
  (if (> qdepth 0) (string-trim-right prefix) ""))

(defun djot--comment-quote-prefix-info (line qdepth &optional start)
  "Match up to QDEPTH leading `>' quote markers in LINE from START.
Return `(END-INDEX . MATCHED-COUNT)'."
  (let ((len (length line))
        (i (or start 0))
        (n 0)
        (done nil))
    (while (and (not done) (< n qdepth) (< i len))
      (let ((beg i))
        (while (and (< i len) (djot--hspace-p (aref line i)))
          (setq i (1+ i)))
        (if (and (< i len) (eq (aref line i) ?>)
                 (or (= (1+ i) len)
                     (djot--hspace-p (aref line (1+ i)))))
            (progn
              (setq i (1+ i) n (1+ n))
              (cond
               ((>= i len))
               ((eq (aref line i) ?\s)
                (setq i (1+ i)))
               ((eq (aref line i) ?\t)
                (let ((q (1+ i)))
                  (while (and (< q len) (djot--hspace-p (aref line q)))
                    (setq q (1+ q)))
                  (setq i (if (= q len) len (1+ i)))))))
          (setq i beg done t))))
    (cons i n)))

(defun djot--comment-quote-prefix-end (line qdepth)
  "Return index in LINE past up to QDEPTH leading Djot `>' quote markers."
  (car (djot--comment-quote-prefix-info line qdepth)))

(defun djot--line-blank-in-container-p (pos qdepth)
  "Return non-nil if physical line at POS is blank within QDEPTH."
  (save-excursion
    (goto-char pos)
    (let* ((ln (buffer-substring-no-properties
                (line-beginning-position) (djot--logical-eol)))
           (q (djot--comment-quote-prefix-end ln qdepth)))
      (string-match-p "\\`[ \t]*\\'" (substring ln q)))))

(defun djot--prev-line-nonblank-p (pos qdepth)
  "Return non-nil if the preceding line before POS is non-blank in QDEPTH."
  (save-excursion
    (goto-char pos)
    (let ((bol (line-beginning-position)))
      (when (> bol (point-min))
        (goto-char (1- bol))
        (not (djot--line-blank-in-container-p (point) qdepth))))))

(defun djot--next-line-nonblank-p (pos qdepth)
  "Return non-nil if the following line after POS is non-blank in QDEPTH."
  (save-excursion
    (goto-char pos)
    (forward-line 1)
    (when (and (bolp) (< (point) (point-max)))
      (not (djot--line-blank-in-container-p (point) qdepth)))))

(defun djot--prefix-wrapped-lines (text nl prefix qdepth)
  "Re-prefix continuation lines of TEXT separated by NL for PREFIX/QDEPTH."
  (let* ((trail (cond
                 ((string-suffix-p "\r\n" text) "\r\n")
                 ((string-suffix-p "\n" text) "\n")
                 (t "")))
         (core (if (string-empty-p trail)
                   text
                 (substring text 0 (- (length trail)))))
         (lines (split-string core "\r?\n"))
         (plen (length prefix))
         (first (car lines))
         (rest (cdr lines)))
    (concat
     (if (null rest)
         first
       (mapconcat
        #'identity
        (cons first
              (mapcar
               (lambda (ln)
                 (cond
                  ((> qdepth 0)
                   (let ((q (djot--comment-quote-prefix-end ln qdepth)))
                     (if (string-match-p "\\`[ \t]*\\'" (substring ln q))
                         (djot--template-blank-line prefix qdepth)
                       (concat prefix (substring ln q)))))
                  ((and (> plen 0) (not (string-empty-p ln)))
                   (let ((i 0)
                         (lim (min plen (length ln))))
                     (while (and (< i lim) (djot--hspace-p (aref ln i)))
                       (setq i (1+ i)))
                     (if (string-match-p "\\`[ \t]*\\'" ln)
                         ""
                       (concat prefix (substring ln i)))))
                  (t ln)))
               rest))
        nl))
     trail)))

(defun djot--insert-fenced-template (fence-char make-opener)
  "Insert a fenced block using FENCE-CHAR and MAKE-OPENER, or wrap region.
MAKE-OPENER receives the fence string and returns the opening header line."
  (if-let* ((bounds (djot--active-region-bounds)))
      (let* ((beg (djot--snap-crlf-pos (car bounds) t))
             (end (djot--snap-crlf-pos (cdr bounds) nil)))
        (when (>= beg end)
          (user-error "Cannot wrap empty selection in fenced block"))
        (djot--check-narrowed-block-bounds beg end)
        (let* ((raw-body (buffer-substring-no-properties beg end))
               (nl (if (string-search "\r\n" raw-body)
                       "\r\n"
                     (djot--template-newline beg)))
               (info (djot--template-container-info beg))
               (prefix (car info))
               (need-space (cadr info))
               (qdepth (nth 2 info))
               (at-start (nth 3 info))
               (body (djot--prefix-wrapped-lines raw-body nl prefix qdepth))
               (fence (make-string
                       (max 3 (1+ (djot--max-char-run body fence-char)))
                       fence-char))
               (blank (djot--template-blank-line prefix qdepth))
               (need-lead-blank
                (or (null at-start)
                    (and (eq at-start t)
                         (djot--prev-line-nonblank-p beg qdepth))))
               (open-prefix
                (cond
                 ((null at-start) (concat nl blank nl prefix))
                 (need-lead-blank (concat blank nl prefix))
                 (need-space " ")
                 (t "")))
               (open-str (concat open-prefix
                                 (funcall make-opener fence)
                                 nl prefix))
               (end-bol (save-excursion (goto-char end) (bolp)))
               (end-eob (save-excursion (goto-char end) (eobp)))
               (end-mid (save-excursion
                          (goto-char end)
                          (and (not (bolp)) (< end (djot--logical-eol)))))
               (need-mid (not end-bol))
               (close-str (concat (if need-mid nl "")
                                  prefix fence
                                  (cond
                                   ((and end-bol (not end-eob)) nl)
                                   (end-mid (concat nl prefix))
                                   (t "")))))
          (atomic-change-group
            (goto-char end)
            (insert close-str)
            (goto-char beg)
            (delete-region beg end)
            (insert open-str body))
          (deactivate-mark)
          (goto-char (+ beg (length open-str)))))
    (let ((pt (djot--snap-crlf-pos (point) nil)))
      (goto-char pt)
      (djot--check-narrowed-block-bounds pt pt)
      (let* ((eol (djot--logical-eol))
             (nl (djot--template-newline pt))
             (info (djot--template-container-info pt))
             (prefix (car info))
             (need-space (cadr info))
             (qdepth (nth 2 info))
             (at-start (nth 3 info))
             (blank (djot--template-blank-line prefix qdepth))
             (lead (cond
                    ((null at-start) (concat nl blank nl prefix))
                    ((and (eq at-start t)
                          (djot--prev-line-nonblank-p pt qdepth))
                     (concat blank nl prefix))
                    (need-space " ")
                    (t "")))
             (fence (make-string 3 fence-char))
             (need-trail (< pt eol))
             body-pos)
        (atomic-change-group
          (insert lead (funcall make-opener fence) nl prefix)
          (setq body-pos (point))
          (insert nl prefix fence)
          (when need-trail (insert nl prefix)))
        (goto-char body-pos)))))

(defun djot-insert-code-block (&optional lang)
  "Insert a Djot fenced code block for optional LANG, or wrap the region."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (list (completing-read
            "Code language (optional): "
            (djot--code-block-language-names)
            nil nil))))
  (barf-if-buffer-read-only)
  (save-match-data
    (let ((lang (string-trim (or lang ""))))
      (when (and (not (string-empty-p lang))
                 (string-match-p "[ \t\r\n`]" lang))
        (user-error "Invalid Djot code block language: %s" lang))
      (djot--insert-fenced-template
       ?\` (lambda (fence) (concat fence lang))))))

(defun djot--insert-div-template (&optional class)
  "Insert a Djot fenced div with optional CLASS, or wrap the active region."
  (save-match-data
    (let ((cls (string-trim (or class ""))))
      (when (and (not (string-empty-p cls))
                 (not (string-match-p "\\`[A-Za-z0-9_:-]+\\'" cls)))
        (user-error "Invalid Djot div class: %s" cls))
      (djot--insert-fenced-template
       ?: (lambda (fence)
            (if (string-empty-p cls) fence (concat fence " " cls)))))))

(defun djot--quote-region-lines (core nl prefix qdepth)
  "Quote lines of CORE separated by NL inside container PREFIX/QDEPTH."
  (let* ((lines (split-string core "\r?\n"))
         (plen (length prefix))
         (first (car lines))
         (rest (cdr lines))
         (fmt-rest
          (lambda (ln)
            (let ((inner
                   (cond
                    ((> qdepth 0)
                     (substring ln (djot--comment-quote-prefix-end
                                    ln qdepth)))
                    ((> plen 0)
                     (let ((i 0)
                           (lim (min plen (length ln))))
                       (while (and (< i lim) (djot--hspace-p (aref ln i)))
                         (setq i (1+ i)))
                       (substring ln i)))
                    (t ln))))
              (if (string-match-p "\\`[ \t]*\\'" inner)
                  (concat prefix ">")
                (concat prefix "> " inner)))))
         (first-q (if (string-match-p "\\`[ \t]*\\'" first)
                      ">"
                    (concat "> " first))))
    (mapconcat #'identity (cons first-q (mapcar fmt-rest rest)) nl)))

(defun djot--insert-quote-template ()
  "Insert a Djot blockquote prefix or quote every line in the active region."
  (save-match-data
    (if-let* ((bounds (djot--active-region-bounds)))
        (let* ((beg (djot--snap-crlf-pos (car bounds) t))
               (end (djot--snap-crlf-pos (cdr bounds) nil)))
          (when (>= beg end)
            (user-error "Cannot quote empty selection"))
          (djot--check-narrowed-block-bounds beg end)
          (let* ((text (buffer-substring-no-properties beg end))
                 (trail-nl (cond
                            ((string-suffix-p "\r\n" text) "\r\n")
                            ((string-suffix-p "\n" text) "\n")))
                 (core (if trail-nl
                           (substring text 0 (- (length trail-nl)))
                         text))
                 (nl (if (string-search "\r\n" text)
                         "\r\n"
                       (or trail-nl (djot--template-newline beg))))
                 (info (djot--template-container-info beg))
                 (prefix (car info))
                 (need-space (cadr info))
                 (qdepth (nth 2 info))
                 (at-start (nth 3 info))
                 (blank (djot--template-blank-line prefix qdepth))
                 (need-lead-blank
                  (or (null at-start)
                      (and (eq at-start t)
                           (djot--prev-line-nonblank-p beg qdepth))))
                 (lead (cond
                        ((null at-start) (concat nl blank nl prefix))
                        (need-lead-blank (concat blank nl prefix))
                        (need-space " ")
                        (t "")))
                 (end-bol (save-excursion (goto-char end) (bolp)))
                 (end-eob (save-excursion (goto-char end) (eobp)))
                 (end-mid (save-excursion
                            (goto-char end)
                            (and (not (bolp)) (< end (djot--logical-eol)))))
                 (next-nonblank (and (not end-mid) (not end-eob)
                                     (if end-bol
                                         (not (djot--line-blank-in-container-p
                                               end qdepth))
                                       (djot--next-line-nonblank-p
                                        end qdepth))))
                 (tail (cond
                        (end-mid (concat nl blank nl prefix))
                        ((and trail-nl next-nonblank)
                         (concat trail-nl blank nl))
                        (trail-nl trail-nl)
                        (next-nonblank (concat nl blank nl))
                        (t "")))
                 (quoted (concat lead
                                 (djot--quote-region-lines
                                  core nl prefix qdepth)
                                 tail)))
            (atomic-change-group
              (goto-char beg)
              (delete-region beg end)
              (insert quoted))
            (deactivate-mark)
            (goto-char (+ beg (length lead)))))
      (let ((pt (djot--snap-crlf-pos (point) nil)))
        (goto-char pt)
        (djot--check-narrowed-block-bounds pt pt)
        (let* ((eol (djot--logical-eol))
               (nl (djot--template-newline pt))
               (info (djot--template-container-info pt))
               (prefix (car info))
               (need-space (cadr info))
               (qdepth (nth 2 info))
               (at-start (nth 3 info))
               (blank (djot--template-blank-line prefix qdepth))
               (lead (cond
                      ((null at-start) (concat nl blank nl prefix "> "))
                      ((and (eq at-start t)
                            (djot--prev-line-nonblank-p pt qdepth))
                       (concat blank nl prefix "> "))
                      (need-space " > ")
                      (t "> ")))
               (need-trail (< pt eol))
               qpos)
          (atomic-change-group
            (insert lead)
            (setq qpos (point))
            (when need-trail
              (insert nl blank nl prefix)))
          (goto-char qpos))))))

(defun djot--comment-advance-steps (line rules &optional cont)
  "Advance LINE past container RULES, adding markers when CONT is non-nil.
Return `(FINAL-LINE . CONTENT-INDEX)'."
  (let ((ln line)
        (pos 0))
    (dolist (step rules)
      (if (eq step 'blockquote)
          (pcase-let* ((`(,end . ,matched)
                        (djot--comment-quote-prefix-info ln 1 pos)))
            (if (> matched 0)
                (setq pos end)
              (if cont
                  (setq ln (concat (substring ln 0 pos) "> "
                                   (substring ln pos))
                        pos (+ pos 2))
                (setq pos end))))
        (let ((have 0))
          (while (and (< have step)
                      (< pos (length ln))
                      (djot--hspace-p (aref ln pos)))
            (setq have (1+ have) pos (1+ pos)))
          (when (and cont (< have step))
            (let ((pad (make-string (- step have) ?\s)))
              (setq ln (concat (substring ln 0 pos) pad (substring ln pos))
                    pos (+ pos (- step have))))))))
    (cons ln pos)))

(defun djot--comment-wrap-chunk
    (lines standalone nl &optional qdepth steps first-has-prefix)
  "Wrap non-blank LINES into a valid Djot `{% ... %}' comment using NL.
When STANDALONE is non-nil and LINES has multiple lines, indent
continuation lines past QDEPTH/STEPS container prefixes so Djot parses the
block as a comment.  FIRST-HAS-PREFIX is non-nil when the first line still
carries its enclosing container prefix."
  (let* ((first (car lines))
         (rest (cdr lines))
         (qd (or qdepth 0))
         (st (or steps (make-list qd 'blockquote)))
         (fpair (if (and standalone first-has-prefix)
                    (djot--comment-advance-steps first st t)
                  (cons first 0)))
         (fline (car fpair))
         (qend (cdr fpair))
         (split qend)
         (head (progn
                 (when (and standalone
                            (string-match "[ \t]+" fline qend)
                            (= (match-beginning 0) qend))
                   (setq split (match-end 0)))
                 (concat (substring fline 0 split)
                         "{% "
                         (substring fline split)))))
    (if (null rest)
        (concat head " %}")
      (let ((body (if standalone
                      (mapcar
                       (lambda (ln)
                         (let* ((pair (djot--comment-advance-steps ln st t))
                                (s (car pair))
                                (q (cdr pair)))
                           (concat (substring s 0 q) "  " (substring s q))))
                       rest)
                    rest)))
        (concat (mapconcat #'identity (cons head body) nl) " %}")))))

(defun djot--comment-chunk-hits-div-closer-p (lines min-div &optional qdepth)
  "Return non-nil if continuation LINES closes an enclosing div of MIN-DIV.
Optional QDEPTH gives the enclosing blockquote depth to skip per line."
  (when (and min-div (cdr lines))
    (let ((inner 0)
          (qd (or qdepth 0))
          (hit nil))
      (dolist (ln (cdr lines))
        (unless hit
          (let* ((q (djot--comment-quote-prefix-end ln qd))
                 (m (djot--div-fence-match ln q)))
            (when m
              (if (string-empty-p (nth 1 m))
                  (if (> inner 0)
                      (setq inner (1- inner))
                    (when (>= (car m) min-div)
                      (setq hit t)))
                (setq inner (1+ inner)))))))
      hit)))

(defun djot--insert-comment-template ()
  "Insert a Djot comment block or wrap the active region in `{% ... %}'."
  (if-let* ((bounds (djot--active-region-bounds)))
      (let* ((beg (djot--snap-crlf-pos (car bounds) t))
             (end (djot--snap-crlf-pos (cdr bounds) nil)))
        (when (>= beg end)
          (user-error "Cannot wrap empty selection in comment"))
        (let ((text (buffer-substring-no-properties beg end)))
          (when (string-match-p "[%}]" text)
            (user-error "Djot comments cannot contain `%%' or `}'"))
          (if (not (string-search "\n" text))
              (progn
                (atomic-change-group
                  (goto-char end)
                  (insert " %}")
                  (goto-char beg)
                  (insert "{% "))
                (deactivate-mark)
                (goto-char (+ beg 3)))
            (let* ((trail-nl (cond
                              ((string-suffix-p "\r\n" text) "\r\n")
                              ((string-suffix-p "\n" text) "\n")))
                   (core (if trail-nl
                             (substring text 0 (- (length trail-nl)))
                           text))
                   (nl (if (string-search "\r\n" core)
                           "\r\n"
                         (or trail-nl (djot--template-newline beg))))
                   (wctx
                    (save-restriction
                      (widen)
                      (save-excursion
                        (goto-char beg)
                        (let* ((cinfo (djot--template-container-info beg))
                               (b-ok (and (not (cadr cinfo)) (nth 3 cinfo)))
                               (path (djot-source-path-at-point))
                               (steps (djot--container-attr-steps path nil beg))
                               (qd (cl-count 'blockquote steps))
                               (in-head nil)
                               (min-div nil))
                          (dolist (entry path)
                            (pcase (plist-get entry :type)
                              ('heading (setq in-head t))
                              ('div
                               (save-excursion
                                 (goto-char (plist-get entry :beg))
                                 (when-let* ((m (djot--div-fence-match
                                                 (buffer-substring-no-properties
                                                  (point)
                                                  (djot--logical-eol)))))
                                   (setq min-div
                                         (if min-div
                                             (min min-div (car m))
                                           (car m))))))))
                          (goto-char end)
                          (let ((e-ok
                                 (or trail-nl
                                     (let ((eol (djot--logical-eol)))
                                       (or (>= end eol)
                                           (string-match-p
                                            "\\`[ \t]*\\'"
                                            (buffer-substring-no-properties
                                             end eol)))))))
                            (list b-ok e-ok qd steps in-head min-div
                                  (djot--quote-depth-before beg)))))))
                   (bol-ok (nth 0 wctx))
                   (eol-ok (nth 1 wctx))
                   (qdepth (nth 2 wctx))
                   (steps (nth 3 wctx))
                   (in-heading (nth 4 wctx))
                   (min-div (nth 5 wctx))
                   (split-qdepth (nth 6 wctx))
                   (lines (split-string core "\r?\n"))
                   (first-chunk t)
                   (wrapped-any nil)
                   out chunk)
              (dolist (ln lines)
                (let ((q (djot--comment-quote-prefix-end ln split-qdepth)))
                  (if (string-match-p "\\`[ \t]*\\'" (substring ln q))
                      (progn
                        (when chunk
                          (let ((rev (nreverse chunk)))
                            (when (djot--comment-chunk-hits-div-closer-p
                                   rev min-div split-qdepth)
                              (user-error
                               "Comment cannot span a closing div fence"))
                            (push (djot--comment-wrap-chunk
                                   rev
                                   (and (not in-heading)
                                        (or (not first-chunk)
                                            (and bol-ok eol-ok)))
                                   nl qdepth steps (not first-chunk))
                                  out))
                          (setq chunk nil first-chunk nil wrapped-any t))
                        (push ln out))
                    (push ln chunk))))
              (when chunk
                (let ((rev (nreverse chunk)))
                  (when (djot--comment-chunk-hits-div-closer-p
                         rev min-div split-qdepth)
                    (user-error "Comment cannot span a closing div fence"))
                  (if in-heading
                      (dolist (line rev)
                        (push (djot--comment-wrap-chunk
                               (list line) nil nl qdepth steps nil)
                              out))
                    (push (djot--comment-wrap-chunk
                           rev
                           (and (not in-heading)
                                (or (not first-chunk) (and bol-ok eol-ok)))
                           nl qdepth steps (not first-chunk))
                          out)))
                (setq wrapped-any t))
              (unless wrapped-any
                (user-error "Comment cannot wrap blank lines"))
              (let ((wrapped (concat (mapconcat #'identity (nreverse out) nl)
                                     (or trail-nl ""))))
                (atomic-change-group
                  (goto-char beg)
                  (delete-region beg end)
                  (insert wrapped))
                (deactivate-mark)
                (goto-char beg)
                (search-forward "{% " (+ beg (length wrapped)) t))))))
    (let (pos)
      (atomic-change-group
        (insert "{% ")
        (setq pos (point))
        (insert " %}"))
      (goto-char pos))))

(defun djot--insert-table-template ()
  "Insert a two-column Djot pipe table skeleton at point."
  (when (djot--active-region-bounds)
    (user-error "Table template cannot wrap a region"))
  (let ((pt (djot--snap-crlf-pos (point) nil)))
    (goto-char pt)
    (djot--check-narrowed-block-bounds pt pt)
    (let* ((eol (djot--logical-eol))
           (nl (djot--template-newline pt))
           (info (djot--template-container-info pt))
           (prefix (car info))
           (need-space (cadr info))
           (qdepth (nth 2 info))
           (at-start (nth 3 info))
           (blank (djot--template-blank-line prefix qdepth))
           (lead (cond
                  ((null at-start) (concat nl blank nl prefix))
                  ((and (eq at-start t)
                        (djot--prev-line-nonblank-p pt qdepth))
                   (concat blank nl prefix))
                  (need-space " ")
                  (t "")))
           (need-trail (< pt eol))
           (next-nonblank (and (not need-trail)
                               (djot--next-line-nonblank-p pt qdepth)))
           pos)
      (atomic-change-group
        (insert lead "| ")
        (setq pos (point))
        (insert "Column 1 | Column 2 |" nl
                prefix "|----------|----------|" nl
                prefix "|          |          |")
        (cond
         (need-trail (insert nl blank nl prefix))
         (next-nonblank (insert nl blank))))
      (goto-char pos))))

(defun djot-insert-structure-template (&optional type extra)
  "Insert a Djot block structure template or wrap the active region.
TYPE is a template name or key from `djot-structure-template-alist'.
EXTRA supplies an optional language or div class without prompting."
  (interactive "*")
  (barf-if-buffer-read-only)
  (save-match-data
    (let* ((spec
            (cond
             ((null type)
              (unless djot-structure-template-alist
                (user-error "No Djot structure templates configured"))
              (let* ((prompt
                      (concat "Template ("
                              (mapconcat
                               (lambda (e)
                                 (format "[%c]%s" (car e) (nth 1 e)))
                               djot-structure-template-alist " ")
                              "): "))
                     (ch (read-char-choice
                          prompt
                          (mapcar #'car djot-structure-template-alist))))
                (nth 1 (assq ch djot-structure-template-alist))))
             ((characterp type)
              (nth 1 (assq type djot-structure-template-alist)))
             (t type))))
      (pcase spec
        ("code"
         (if (and (null extra) (called-interactively-p 'any))
             (call-interactively #'djot-insert-code-block)
           (djot-insert-code-block (or extra ""))))
        ("html"
         (djot-insert-code-block "=html"))
        ("div"
         (let ((cls (or extra
                        (and (called-interactively-p 'any)
                             (read-string "Div class (optional): "))
                        "")))
           (djot--insert-div-template cls)))
        ("quote" (djot--insert-quote-template))
        ("comment" (djot--insert-comment-template))
        ("table" (djot--insert-table-template))
        (_ (user-error
            "Unknown Djot structure template: %s"
            (or spec (if (characterp type) (char-to-string type) type))))))))

(provide 'djot-mode-edit)
;;; djot-mode-edit.el ends here
