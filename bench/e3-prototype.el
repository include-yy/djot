;;; e3-prototype.el --- Reuse paragraph reads -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Experimental advice for private batch processes only.  Keep the normal
;; cold path.  A single edit to an indexed paragraph can replace just its
;; inline rows while the incremental reader is already emitting events.

;;; Code:

(require 'djot-mode)

(defvar djot-e3--request nil)
(defvar djot-e3--hits 0)

(defun djot-e3--after (fn beg end old)
  "Save a displaced index in the dirty slot until the next refresh."
  (let* ((pending djot--edit-pending)
         (block (nth 1 pending))
         (range (and block djot--edit-paths
                     (aref djot--edit-index (car pending))))
         (rule (and range (aref range 4)))
         (key (and (memq (car rule) '(paragraph definition))
                   (aref djot--edit-blocks block)))
         (items (and (eq (car rule) 'definition) (aref key 4)))
         (item (and items (aref items (nth 2 rule))))
         (data (and key (gethash (or item key) djot--edit-paths))))
    (funcall fn beg end old)
    (when (and key djot--edit-tick)
      ;; A second edit before the read invalidates the saved coordinates.
      (aset range 5
            (if (not data) t
              (let ((base (+ (aref key 0)
                             (cdr (djot--edit-locate
                                   djot--edit-blocks block t)))))
                (when item
                  (setq base (+ base (aref item 0)
                                (cdr (djot--edit-locate
                                      items (nth 2 rule) t)))))
                (vector (or item key) data base (- end beg old))))))))

(defun djot-e3--lines (text end base)
  "Map offsets in the joined suffix TEXT to buffer positions minus BASE.
The reader can skip plain lines before the first markup and retain a
leading newline.  Align from the final physical line at END.  No text
properties or buffer references are needed in published event strings."
  (save-excursion
    (goto-char end)
    (let ((starts '(0)) (i 0) map)
      (while (setq i (string-search "\n" text i))
        (push (setq i (1+ i)) starts))
      (beginning-of-line)
      (dolist (offset starts)
        (skip-chars-forward " \t")
        (push (vector offset (- (point) base offset)) map)
        (forward-line -1))
      (vconcat map))))

(defun djot-e3--pos (lines pos)
  (when pos
    (+ pos (aref (aref lines (1- (djot--source-next lines pos))) 1))))

(defun djot-e3--splice (data start finish delta rows)
  "Replace one paragraph in DATA, preserving its enclosing list if any.
START and FINISH are the new paragraph bounds.  DELTA includes any
change in trailing whitespace.  ROWS are the new inline ranges."
  (let* ((root (copy-sequence (car data)))
         (plain (eq (aref root 2) 'paragraph))
         (old (cdr data))
         (slot (and (not plain) 0)))
    (when slot
      (while (and (< slot (length old))
                  (not (and (= (aref (aref old slot) 0) start)
                            (eq (aref (aref old slot) 2) 'paragraph))))
        (setq slot (1+ slot))))
    (when (if plain (= start 0) (< slot (length old)))
      (let* ((stop (aref (if plain root (aref old slot)) 1))
             (parent (and slot (aref (aref old slot) 5)))
             (tail (and slot (1+ slot))))
        (aset root 1 (if (= (aref root 1) stop) finish
                       (+ (aref root 1) delta)))
        (when slot
          (while (and (< tail (length old)) (< (aref (aref old tail) 0) stop))
            (setq tail (1+ tail)))
          (push (vector start finish 'paragraph nil nil parent) rows))
        (let* ((sorted (sort rows #'djot--source-before))
               (shift (and slot (- (+ slot (length sorted)) tail)))
               (out (if slot (make-vector (+ (length old) shift) nil)
                      (make-vector (length sorted) nil)))
               (i (or slot 0)))
          (when slot
            (dotimes (j slot)
              (let ((row (aref old j)))
                (when (> (aref row 1) start)
                  (setq row (copy-sequence row))
                  (aset row 1 (if (= (aref row 1) stop) finish
                                (+ (aref row 1) delta))))
                (aset out j row))))
          (dolist (row sorted)
            (while (and parent (>= (aref row 0) (aref (aref out parent) 1)))
              (setq parent (aref (aref out parent) 5)))
            (aset row 5 parent)
            (aset out i row)
            (setq parent i i (1+ i)))
          (when tail
            (while (< tail (length old))
              (let* ((row (copy-sequence (aref old tail)))
                     (p (aref row 5)))
                (dolist (k '(0 1 3 4))
                  (when (aref row k) (aset row k (+ delta (aref row k)))))
                (when (and p (>= p slot)) (aset row 5 (+ p shift)))
                (aset out i row))
              (setq tail (1+ tail) i (1+ i))))
          (cons root out))))))

(defun djot-e3--capture (fn beg end old rule saved)
  "Collect inline rows on the normal, untagged paragraph event path."
  (pcase-let ((`[,key ,data ,base ,delta] saved))
    (let* (source lines rows ambiguous
           (djot--source-inline-function
            (lambda (kind text a z open close)
              (unless source
                (setq source text lines (djot-e3--lines text end base)))
              (if (not (eq text source)) (setq ambiguous t)
                (push (vector (djot-e3--pos lines a) (djot-e3--pos lines z)
                              kind (djot-e3--pos lines open)
                              (djot-e3--pos lines close) nil)
                      rows))))
           (events (funcall fn beg end old rule)))
      (when (and events (not ambiguous))
        (let ((finish (save-excursion
                        (goto-char end)
                        (skip-chars-backward " \t\r" beg)
                        (- (point) base))))
          (when-let* ((new (djot-e3--splice data (- beg base) finish
                                            delta rows)))
            (puthash key new djot--edit-paths)
            (setq djot-e3--hits (1+ djot-e3--hits)))))
      events)))

(defun djot-e3--reparse (fn beg end old rule)
  (let ((saved (and djot-e3--request (not (cdr djot--edit-dirty))
                    (aref (aref djot--edit-index (car djot--edit-dirty)) 5))))
    (if (and (vectorp saved) (car (aref saved 1))
             (or (eq djot-e3--request 'paint)
                 (<= beg (point) end))
             (not (eq (char-before end) ?\n))
             (not (save-excursion
                    (goto-char beg) (search-forward "\r" end t))))
        (djot-e3--capture fn beg end old rule saved)
      (funcall fn beg end old rule))))

(defun djot-e3--paint (fn)
  (let ((djot-e3--request 'paint)) (funcall fn)))

(defun djot-e3--point (fn &optional path)
  (let ((djot-e3--request path)) (funcall fn path)))

(defun djot-e3-enable ()
  "Install the experiment in this batch process."
  (advice-add 'djot--edit-after :around #'djot-e3--after)
  (advice-add 'djot--edit-reparse :around #'djot-e3--reparse)
  (advice-add 'djot--font-lock-extend :around #'djot-e3--paint)
  (advice-add 'djot--cached-block :around #'djot-e3--point))

(provide 'e3-prototype)
;;; e3-prototype.el ends here
