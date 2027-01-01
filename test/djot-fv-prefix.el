;;; djot-fv-prefix.el --- Check attribute prefixes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; FV1.2 and FV1.3.  Include stacks that cannot arise from a document.
;; Feed each stack to the real continuation reader with caching disabled.
;; A second reader strips one frame at a time from an isolated line and
;; tests individual visible fences.  Compare the final decision because
;; a blank line can be rejected either during or after prefix matching.
;; Compare the exact div that a fence closes with a search for the widest
;; fit, then for the innermost of those.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'djot)
(require 'djot-fv)

(defconst djot-fv--prefix-frames
  '((div . 3) (div . 5) (list) (list-item . 1) (list-item . 2)
    (blockquote) (footnote-def . 1))
  "Frame kinds with fence widths or required indentation.")

(defun djot-fv--prefix-words (alphabet limit visit)
  "Call VISIT for every list of up to LIMIT elements of ALPHABET."
  (cl-labels ((walk (word n)
                (funcall visit word)
                (when (> n 0)
                  (dolist (letter alphabet)
                    (walk (cons letter word) (1- n))))))
    (walk nil limit)))

(defun djot-fv--prefix-visible (frames)
  "Collect (WIDTH . INDEX) of divs visible inside FRAMES, listed outside in."
  (let ((index 0) divs)
    (dolist (frame frames divs)
      (cl-incf index)
      (pcase (car frame)
        ('div (push (cons (cdr frame) index) divs))
        ((or 'blockquote 'footnote-def) (setq divs nil))))))

(defun djot-fv--prefix-target (divs width)
  "Return the innermost index of the widest of DIVS fitting WIDTH, or -1."
  (let* ((fits (cl-remove-if (lambda (div) (> (car div) width)) divs))
         (widest (apply #'max 0 (mapcar #'car fits))))
    (cl-loop for (w . index) in fits
             when (= w widest) maximize index into target
             finally return (or target -1))))

(defun djot-fv--prefix-model (frames widths line)
  "Return the body offset on LINE under FRAMES and WIDTHS, or nil."
  (let ((rest line))
    (while (and rest frames)
      (let ((frame (pop frames)))
        (pcase (car frame)
          ('blockquote
           ;; A bare marker has no body and cannot start a continuation.
           (setq rest (and (string-match "\\`[ \t]*>[ \t]" rest)
                           (substring rest (match-end 0)))))
          ((or 'list-item 'footnote-def)
           (let ((spaces (string-match-p "[^ \t]" rest)))
             (setq rest (and spaces (>= spaces (cdr frame))
                             (substring rest (cdr frame)))))))))
    (when (and rest (string-prefix-p " " rest) (string-match-p "[^ \t]" rest))
      (let ((width (and (string-match "\\`[ \t]*\\(:\\{3,\\}\\)[ \t]*\\'" rest)
                        (- (match-end 1) (match-beginning 1)))))
        (unless (and width (cl-some (lambda (w) (<= w width)) widths))
          (- (length line) (length rest)))))))

(defun djot-fv--prefix-stack (frames)
  "Build a document stack with FRAMES and an unmatched inner quote."
  ;; Case D passes only the matching prefix of the open stack.
  (vconcat (list (djot--make-cframe :kind 'doc))
           (mapcar (lambda (f)
                     (djot--make-cframe :kind (car f)
                                        :extra (and (eq (car f) 'div) (cdr f))
                                        :min-indent (unless (eq (car f) 'div)
                                                      (cdr f))))
                   frames)
           (list (djot--make-cframe :kind 'blockquote))))

(defun djot-fv--prefix-witness (frames)
  "Construct a matching prefix for FRAMES, including the deepest stacks."
  (mapconcat (lambda (f)
               (pcase (car f)
                 ('blockquote "\t>\t")
                 ((or 'list-item 'footnote-def)
                  (if (= (cdr f) 1) "\t" " \t"))
                 (_ "")))
             frames ""))

(defun djot-fv--prefix-line (stack depth frames line eol offset)
  "Compare STACK up to DEPTH with OFFSET for FRAMES on LINE with EOL."
  (let* ((lead "前\n {\n")
         (beg (length lead))
         (end (+ beg (length line)))
         (src (concat lead line eol (unless (equal eol "") " x")))
         (bs (djot--make-bstate :src src :cstack stack :cdepth (length stack)))
         (cursor (djot--make-attr-src bs beg (1- beg) depth))
         (col (djot--next-attr-line cursor nil))
         (got (list col (djot--attr-src-line-end cursor)
                    (djot--attr-src-next-pos cursor)))
         (want (if offset
                   (list (+ beg offset) end (+ end (length eol)))
                 (list nil (1- beg) beg))))
    (unless (equal got want)
      (djot-fv-fail
       "FV1.2 frames=%S src=%S expected=%S got=%S" frames src want got))))

(defun djot-fv--prefix-check (height length-limit)
  "Check stacks up to HEIGHT and prefix words up to LENGTH-LIMIT.
Return counts of stacks, fence comparisons and continuation calls."
  (let (lines (stacks 0) (fences 0) (calls 0))
    (djot-fv--prefix-words
     '(" " "\t" ">") length-limit
     (lambda (word)
       (let ((prefix (apply #'concat word)))
         (push prefix lines)
         (push (concat prefix " x") lines))))
    (djot-fv--prefix-words
     djot-fv--prefix-frames height
     (lambda (frames)
       (cl-incf stacks)
       (let* ((stack (djot-fv--prefix-stack frames))
              (depth (1+ (length frames)))
              (divs (djot-fv--prefix-visible frames))
              (widths (mapcar #'car divs))
              (minimum (car (djot--attr-context stack depth)))
              (prefix (djot-fv--prefix-witness frames))
              (rows lines))
         (unless (equal minimum (and widths (apply #'min widths)))
           (djot-fv-fail
            "FV1.3 frames=%S visible=%S min=%S" frames widths minimum))
         (dolist (w '(3 4 5 6))
           (let ((expected (djot-fv--prefix-target divs w))
                 (index (djot--cstack-matching-div stack depth w)))
             (unless (and (= expected index)
                          (eq (> index 0) (and minimum (<= minimum w))))
               (djot-fv-fail
                "FV1.3 frames=%S width=%d min=%S expected=%d index=%d"
                frames w minimum expected index))
             (cl-incf fences)))
         (dolist (tail '(" 中" "\t中" " ::" " :::" " :::: " " :::::\t"
                         " ::::::" " ::: a" "  :::" " \t:::" " \t ::: \t"
                         "\t :::" " \t::: a" " :::\r"))
           (push (concat prefix tail) rows))
         (dolist (line rows)
           (let ((offset (djot-fv--prefix-model frames widths line)))
             ;; LF after a final CR duplicates the plain row with CRLF.
             ;; At EOF or before CRLF that CR really belongs to the body.
             (dolist (eol (if (string-suffix-p "\r" line)
                              '("" "\r\n") '("" "\n" "\r\n")))
               (djot-fv--prefix-line stack depth frames line eol offset)
               (cl-incf calls)))))))
    (list stacks fences calls)))

(ert-deftest djot-fv-prefix-equivalence ()
  "Check all stacks through depth three, with EOF, LF and CRLF."
  (should (equal (djot-fv--prefix-check 3 2) '(400 1600 47600))))

(ert-deftest djot-fv-prefix-indented-closer ()
  "Leave a closing div fence out of a multiline quoted attribute."
  (dolist (eol '("\n" "\r\n"))
    (dolist (fence '(" \t:::" "  :::" " \t ::: \t"))
      (let* ((doc (string-join
                   (list "::: a" "{k=\"x" fence " y\"}" "body" "") eol))
             (events (djot-parse doc)))
        (should (member '(str "body") (cdr (member '(end div) events))))
        ;; The same three colons are literal under a wider opener.
        (should (member '(start paragraph (("k" . "x ::: y")) nil)
                        (djot-parse (concat ":" doc)))))))
  ;; A list item consumes indentation but a quote also hides the div.
  (let ((item "::: a\n- {k=\"x\n  \t:::\n  y\"}\nbody\n")
        (quote-doc "::: a\n> {k=\"x\n>  \t:::\n>  y\"}\n> body\n"))
    (should (member '(str "body") (cdr (member '(end div) (djot-parse item)))))
    (should (member '(start paragraph (("k" . "x ::: y")) nil)
                    (djot-parse quote-doc))))
  ;; Vertical space and NBSP are literal on either side of a fence.
  (dolist (gap '("\f" "\v" "\u00a0"))
    (dolist (text (list (concat gap ":::") (concat ":::" gap)))
      (let ((doc (concat "::: a\n{k=\"x\n " text "\n y\"}\nbody\n")))
        (should (member (list 'start 'paragraph
                              (list (cons "k" (concat "x " text " y")))
                              nil)
                        (djot-parse doc))))))
  ;; Only the final CR in CR CR LF belongs to the line ending.
  (should (member '(start paragraph (("k" . "x :::\r y")) nil)
                  (djot-parse "::: a\n{k=\"x\n \t:::\r\r\n y\"}\nbody\n"))))

(defun djot-fv-prefix-check-full ()
  "Extend FV1.2 and FV1.3 to four frames and three prefix characters."
  (let ((counts (djot-fv--prefix-check 4 3)))
    (should (equal counts '(2801 11204 787081)))
    (princ (apply #'format "FV1.2/3 stacks=%d fences=%d lines=%d\n" counts))))

(provide 'djot-fv-prefix)
;;; djot-fv-prefix.el ends here
