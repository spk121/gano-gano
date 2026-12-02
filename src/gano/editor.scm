;;;; editor.scm --- the gano text editor                  -*- coding: utf-8 -*-

;;;;	Copyright (C) 2026 Michael L. Gran <spk121@yahoo.com>
;;;;
;;;; This program is free software; you can redistribute it and/or modify
;;;; it under the terms of the GNU General Public License as published by
;;;; the Free Software Foundation; either version 3, or (at your option)
;;;; any later version.
;;;;
;;;; This program is distributed in the hope that it will be useful,
;;;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;;;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;;;; GNU General Public License for more details.
;;;;
;;;; You should have received a copy of the GNU General Public License
;;;; along with this program.  If not, see <http://www.gnu.org/licenses/>.

;;; Author: Michael Gran <spk121@yahoo.com>

;;; Commentary:
;;;
;;; A simple text editor with a nano-style interface.
;;;
;;; The editor is split into a pure part and a terminal part so that it
;;; can be tested without a terminal:
;;;
;;;   - make-editor-state / handle-key change the editor state in
;;;     response to key objects from (gano keys);
;;;   - editor-screen turns the state into a screen (see (gano screen)),
;;;     and render-screen into ANSI output that draws all of it;
;;;   - editor-main wires those to the real terminal, sending only what
;;;     turns the screen it last drew into the new one.
;;;
;;; Screen layout (H = terminal height):
;;;
;;;   rows 1 .. H-3   text area (a (gano frame) viewport on the buffer)
;;;   row  H-2        status line, or the prompt while one is open
;;;   rows H-1, H     key help
;;;
;;; Keys are looked up in a command table (see (gano commands)) under
;;; the editor's current mode: MMAIN while editing, or the mode of the
;;; open prompt (MSEARCH, MGOTOLINE, MYESNO, ...).  The table is the
;;; standard one with the editor's own commands put in place of the
;;; standard commands of the same names: saving and exiting; versions
;;; of search, go to line, cut, paste, undo and redo that know about the
;;; editor's state; the prompt keys (accept, cancel, ...); and A-x, which
;;; runs any main-mode command by name.  While editing, ^K is an
;;; introducer: the letter after it picks the command ("^K n" in the
;;; table) or a group of them, and then a second letter picks one of
;;; the group ("^K s a"); ^G, Space or Enter after ^K cancels it.
;;; A command that needs input from
;;; the user gets it through prompts in the status line before it runs.
;;; Printable characters and Tab that no command is bound to are typed
;;; directly, into the text or into the open prompt.
;;;
;;; Undo and redo use the buffer's own undo history (cbuf-undo,
;;; cbuf-redo!).  Typing is undone a word at a time: the first character
;;; of a run of typing records an undo step, and the characters typed
;;; straight after it are inserted with #:undo? #f, so that step covers
;;; the whole run.
;;;
;;; Code:

(define-module (gano editor)
  #:use-module (gano buffer)        ; Character buffer (all layers)
  #:use-module (gano frame)         ; Viewport onto the buffer
  #:use-module (gano keys)          ; Key objects and key names
  #:use-module (gano terminal)      ; Raw mode, ANSI output, key input
  #:use-module (gano rendering)     ; SGR attributes -> ANSI
  #:use-module (gano screen)        ; Screens, and updating the terminal
  #:use-module (gano commands)      ; Command table: names, modes, shortcuts
  #:use-module ((gano cbuf-utils)   ; Matching as the buffer's search does
                #:select (find-pattern-in-text))
  #:use-module (srfi srfi-1)        ; List utilities
  #:use-module (srfi srfi-9)        ; Record types
  #:use-module (srfi srfi-11)       ; let-values
  #:use-module (srfi srfi-13)       ; String utilities
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (ice-9 textual-ports)
  #:use-module (ice-9 binary-ports)
  #:use-module (rnrs bytevectors)
  #:export (gano-version
            make-editor-state
            editor-state?
            editor-cbuf
            editor-frame
            editor-filename
            editor-width
            editor-height
            editor-quit?
            editor-status-message
            set-editor-status-message!
            editor-modified?
            editor-prompt-label
            editor-prompt-input
            editor-clipboard
            editor-mode
            editor-commands
            main-help-order

            load-buffer
            read-buffer
            editor-bad-utf-8-file
            editor-emergency-file
            emergency-save!
            save-buffer
            handle-key
            editor-resize!
            render-screen
            editor-screen
            editor-main))

;; The version, also read by the Makefile
(define gano-version "0.0.2")

;;; =================================================================
;;; EDITOR STATE
;;; =================================================================

;; Rows used below the text area: status line + two help lines.
(define reserved-rows 3)

;; An open prompt in the status line.
;;   kind      'text (type a line, Enter accepts) or 'yes-no
;;   label     shown before the input, e.g. "Search: "
;;   input     what has been typed so far
;;   on-done   (lambda (state answer)) called with the input string,
;;             or #t/#f for a yes-no prompt.  Not called on cancel.
;;   mode      the editor mode while the prompt is open
;;   on-cancel (lambda (state)) called when the prompt is cancelled, or
;;             #f to just say "Cancelled"
(define-record-type <prompt>
  (make-prompt kind label input on-done mode on-cancel)
  prompt?
  (kind prompt-kind)
  (label prompt-label)
  (input prompt-input set-prompt-input!)
  (on-done prompt-on-done)
  (mode prompt-mode)
  (on-cancel prompt-on-cancel))

(define-record-type <editor-state>
  (%make-editor-state cbuf frame filename width height quit? status-message
                      prompt typing-run saved-undo-top last-command
                      clipboard last-search base-mode help bad-utf-8-file
                      emergency-file introduced?)
  editor-state?
  (cbuf editor-cbuf set-editor-cbuf!)
  (frame editor-frame set-editor-frame!)
  (filename editor-filename set-editor-filename!)
  (width editor-width set-editor-width!)
  (height editor-height set-editor-height!)
  (quit? editor-quit? set-editor-quit?!)
  (status-message editor-status-message set-editor-status-message!)
  (prompt editor-prompt set-editor-prompt!)
  ;; While a run of typing is going on, the (line . x-data) where the
  ;; next typed character continues it; otherwise #f.
  (typing-run editor-typing-run set-editor-typing-run!)
  ;; The buffer's newest undo record when the file was last loaded or
  ;; saved (#f if there was none): after an undo or redo, the buffer
  ;; matches the file exactly when that record is on top again.
  (saved-undo-top editor-saved-undo-top set-editor-saved-undo-top!)
  ;; Name of the previous command; consecutive ^K cuts accumulate.
  (last-command editor-last-command set-editor-last-command!)
  (clipboard editor-clipboard set-editor-clipboard!)
  (last-search editor-last-search set-editor-last-search!)
  ;; The mode when no prompt is open
  (base-mode editor-base-mode set-editor-base-mode!)
  ;; While the help screen is shown, (CBUF . FRAME) holding the help
  ;; text; otherwise #f
  (help editor-help set-editor-help!)
  ;; The name of the file if it was not valid UTF-8 when read (its bad
  ;; bytes became U+FFFD, so saving over it changes them), else #f
  (bad-utf-8-file editor-bad-utf-8-file set-editor-bad-utf-8-file!)
  ;; Where emergency-save! put the unsaved changes: a file name, 'failed
  ;; if it could not write them, or #f if it has not been called for
  (emergency-file editor-emergency-file set-editor-emergency-file!)
  ;; What has been typed of a ^K shortcut ("^K", or "^K s" for a
  ;; group), so that the next key continues it; or #f
  (introduced? editor-introduced? set-editor-introduced?!))

(define (text-area-height height)
  (max 1 (- height reserved-rows)))

(define* (make-editor-state #:key (filename #f) (cbuf (make-cbuf))
                            (width 80) (height 24) (valid-utf-8? #t))
  "Create editor state for CBUF, shown on a WIDTH x HEIGHT screen.
   VALID-UTF-8? #f says that FILENAME was not valid UTF-8 when read."
  (let ([state (%make-editor-state cbuf
                                   (make-frame width (text-area-height height))
                                   filename width height #f ""
                                   #f #f (undo-top cbuf) #f "" "" MMAIN #f
                                   (and (not valid-utf-8?) filename) #f #f)])
    (set-cbuf-form-size! cbuf (text-area-height height))   ; page size
    state))

(define (undo-top cbuf)
  (let ([records (cbuf-undo-list cbuf)])
    (and (pair? records) (car records))))

(define (editor-modified? state)
  "Has the buffer changed since it was loaded or last saved?"
  (cbuf-modified? (editor-cbuf state)))

(define (editor-mode state)
  "The mode keys are looked up in: the open prompt's, else the base mode"
  (let ([p (editor-prompt state)])
    (if p (prompt-mode p) (editor-base-mode state))))

(define (editor-prompt-label state)
  "The label of the open prompt, or #f if no prompt is open."
  (let ([p (editor-prompt state)]) (and p (prompt-label p))))

(define (editor-prompt-input state)
  "What has been typed at the open prompt, or #f if none is open."
  (let ([p (editor-prompt state)]) (and p (prompt-input p))))

(define (editor-resize! state width height)
  "Adapt the editor to a WIDTH x HEIGHT terminal."
  (set-editor-width! state width)
  (set-editor-height! state height)
  (for-each (lambda (cbuf+frame)
              (set-frame-width! (cdr cbuf+frame) width)
              (set-frame-height! (cdr cbuf+frame) (text-area-height height))
              (set-cbuf-form-size! (car cbuf+frame) (text-area-height height)))
            (cons (cons (editor-cbuf state) (editor-frame state))
                  (if (editor-help state) (list (editor-help state)) '()))))

(define (message! state fmt . args)
  (set-editor-status-message! state (apply format #f fmt args)))

;;; =================================================================
;;; FILE OPERATIONS
;;; =================================================================

(define (decode-utf-8 bytes)
  "Decode the bytevector BYTES as UTF-8.  Returns two values: the text
   and whether BYTES was valid UTF-8 (if not, each bad byte sequence
   became U+FFFD)."
  (catch 'decoding-error
    (lambda () (values (utf8->string bytes) #t))
    (lambda _
      (let ([port (open-bytevector-input-port bytes)])
        (set-port-encoding! port "UTF-8")
        (set-port-conversion-strategy! port 'substitute)
        (values (let ([text (get-string-all port)]) (if (eof-object? text) "" text))
                #f)))))

(define (read-buffer filename)
  "Return two values: a fresh cbuf holding the contents of FILENAME
   (UTF-8), or an empty cbuf if FILENAME is #f or the file does not
   exist, and whether the file was valid UTF-8.  An existing file's line
   ending and presence or absence of a final newline are kept when it
   is saved; a new file is saved with a final newline.  A file that
   cannot be read raises a system-error."
  (let-values ([(text valid?)
                (if (and filename (file-exists? filename))
                    (decode-utf-8
                     (let ([bytes (call-with-input-file filename get-bytevector-all
                                    #:binary #t)])
                       (if (eof-object? bytes) #vu8() bytes)))
                    (values #f #t))])
    (let ([cbuf (if text
                    (text->cbuf text #:final-newline-policy 'preserve)
                    (make-cbuf))])
      ;; Loading is not an edit: nothing to undo, nothing unsaved.
      (cbuf-clear-undo-history! cbuf)
      (set-cbuf-modified?! cbuf #f)
      (values cbuf valid?))))

(define (load-buffer filename)
  "The cbuf read-buffer returns for FILENAME"
  (let-values ([(cbuf valid?) (read-buffer filename)]) cbuf))

(define (current-umask)
  (let ([mask (umask 0)]) (umask mask) mask))

(define (write-file-safely filename write!)
  "Write FILENAME (UTF-8) by calling WRITE! with a port, so that a failure
   part way (a full disk, say) cannot leave it half written.  The text
   goes to a temporary file in the same directory, which is flushed to
   the disk and then renamed over FILENAME, taking its permissions (and,
   for root, its owner); a new file gets the permissions the umask
   allows.  If anything fails before the rename, FILENAME is untouched
   and the temporary file is removed.

   Renaming would break a symbolic link or a hard link, and change the
   owner of someone else's file, so those (and a file in a directory we
   cannot create files in) are written in place, as before."
  (let* ([info (false-if-exception (lstat filename))]
         [replace? (or (not info)
                       (and (eq? (stat:type info) 'regular)
                            (= (stat:nlink info) 1)
                            (or (zero? (getuid)) (= (stat:uid info) (getuid)))))]
         [temp (and replace?
                    (false-if-exception
                     (mkstemp (string-append (dirname filename) "/." (basename filename)
                                             ".gano-XXXXXX"))))])
    (if temp
        (let ([temp-name (port-filename temp)])
          (catch #t
            (lambda ()
              (set-port-encoding! temp "UTF-8")
              (write! temp)
              (force-output temp)
              (fsync temp)
              (if info
                  (begin
                    (chmod temp (stat:perms info))
                    (when (zero? (getuid))
                      (chown temp (stat:uid info) (stat:gid info))))
                  (chmod temp (logand #o666 (lognot (current-umask)))))
              (close-port temp)
              (rename-file temp-name filename))
            (lambda args
              (false-if-exception (close-port temp))
              (false-if-exception (delete-file temp-name))
              (apply throw args))))
        (call-with-output-file filename
          (lambda (port) (write! port) (force-output port) (fsync port))
          #:encoding "UTF-8"))))

(define (save-buffer state)
  "Write the buffer to the editor's file and report it in the status line."
  (let ([filename (editor-filename state)]
        [cbuf (editor-cbuf state)])
    (write-file-safely filename (lambda (port) (put-string port (cbuf->text cbuf))))
    (set-cbuf-modified?! cbuf #f)
    (set-editor-saved-undo-top! state (undo-top cbuf))
    (when (equal? filename (editor-bad-utf-8-file state))
      (set-editor-bad-utf-8-file! state #f))   ; it is valid UTF-8 now
    (let ([n (cbuf-line-count cbuf)])
      (message! state "Wrote ~d line~a to ~a" n (if (= n 1) "" "s") filename))))

(define (try-save state)
  "Save, reporting any error in the status line.  Returns #t on success."
  (catch 'system-error
    (lambda () (save-buffer state) #t)
    (lambda (key . args)
      (message! state "Error writing ~a: ~a" (editor-filename state)
                (strerror (system-error-errno (cons key args))))
      #f)))

(define (emergency-save-name filename)
  "A file name for unsaved changes to FILENAME (#f for a new buffer)
   that is not taken: FILE.save, else FILE.save.1, FILE.save.2, ..."
  (let ([base (string-append (or filename "gano") ".save")])
    (let loop ([n 0])
      (let ([name (if (zero? n) base (format #f "~a.~d" base n))])
        (if (file-exists? name) (loop (+ n 1)) name)))))

(define (emergency-save! state)
  "If the buffer has unsaved changes, write them to a new FILE.save (as
   nano does) when the editor must stop without asking: its input has
   closed, it was told to hang up or terminate, or it failed.  Records
   and returns the file written, 'failed, or #f if nothing needed
   saving."
  (let ([result
         (and (editor-modified? state)
              (catch #t
                (lambda ()
                  (let ([name (emergency-save-name (editor-filename state))])
                    (call-with-output-file name
                      (lambda (port) (put-string port (cbuf->text (editor-cbuf state))))
                      #:encoding "UTF-8")
                    name))
                (lambda _ 'failed)))])
    (set-editor-emergency-file! state result)
    result))

;;; =================================================================
;;; PROMPTS
;;; =================================================================

(define* (ask-text! state label default on-done #:key (mode MPROMPT))
  "Open a text prompt in MODE showing LABEL, with DEFAULT already typed."
  (set-editor-prompt! state (make-prompt 'text label default on-done mode #f)))

(define* (ask-yes-no! state label on-done #:key (mode MYESNO) (on-cancel #f))
  "Open a prompt showing LABEL that is answered by a key (Y or N, and in
   MREPLACEASK also A for all), not by typing a line."
  (set-editor-prompt! state (make-prompt 'yes-no label "" on-done mode on-cancel)))

(define (cancel-prompt! state)
  (let ([on-cancel (prompt-on-cancel (editor-prompt state))])
    (set-editor-prompt! state #f)
    (if on-cancel
        (on-cancel state)
        (message! state "Cancelled"))))

(define (finish-prompt! state answer)
  "Close the prompt, then call its continuation (which may open another)."
  (let ([on-done (prompt-on-done (editor-prompt state))])
    (set-editor-prompt! state #f)
    (on-done state answer)))

(define (key-is? key name)
  "Is KEY the key called NAME (in (gano keys) notation, e.g. \"^C\")?"
  (key-equivalent? key (string->key name)))

(define (prompt-accept! state)
  (finish-prompt! state (prompt-input (editor-prompt state))))

(define (prompt-backspace! state)
  (let* ([p (editor-prompt state)]
         [input (prompt-input p)])
    (unless (string-null? input)
      (set-prompt-input! p (substring input 0 (- (string-length input) 1))))))

(define (prompt-clear! state)
  (set-prompt-input! (editor-prompt state) ""))

(define (prompt-type! state char)
  (let ([p (editor-prompt state)])
    (set-prompt-input! p (string-append (prompt-input p) (string char)))))

;;; =================================================================
;;; UNDO
;;; =================================================================

(define (sync-modified! state)
  "After an undo or redo: modified unless back at the saved state"
  (let ([cbuf (editor-cbuf state)])
    (set-cbuf-modified?! cbuf (not (eq? (undo-top cbuf) (editor-saved-undo-top state))))))

(define (cmd-undo state)
  (let ([cbuf (editor-cbuf state)])
    (if (cbuf-can-undo? cbuf)
        (begin
          (cbuf-undo cbuf)
          (sync-modified! state)
          (message! state "Undid edit"))
        (message! state "Nothing to undo"))))

(define (cmd-redo state)
  (let ([cbuf (editor-cbuf state)])
    (if (cbuf-can-redo? cbuf)
        (begin
          (cbuf-redo! cbuf)
          (sync-modified! state)
          (message! state "Redid edit"))
        (message! state "Nothing to redo"))))

;;; =================================================================
;;; COMMANDS
;;; =================================================================
;;; Each command takes the editor state and changes it in place.

;; --- Files and exiting ---

(define (confirm-bad-utf-8! state name proceed)
  "Call PROCEED with the state, first asking if NAME is the file that
   was read with bytes that were not valid UTF-8 (saving over it
   replaces them with U+FFFD)."
  (if (and name (equal? name (editor-bad-utf-8-file state)))
      (ask-yes-no! state (format #f "~a was not valid UTF-8; saving changes the bad bytes. Save? (Y/N) "
                                 (basename name))
                   (lambda (state yes?)
                     (if yes? (proceed state) (message! state "Not saved"))))
      (proceed state)))

(define (write-file-as! state name then)
  "Save the buffer as NAME (asking before overwriting another existing
   file, or a file that was not valid UTF-8) and call THEN with the
   state if the save succeeds."
  (let ([do-write (lambda (state)
                    (confirm-bad-utf-8! state name
                                        (lambda (state)
                                          (set-editor-filename! state name)
                                          (when (try-save state) (then state)))))])
    (if (and (file-exists? name)
             (not (equal? name (editor-filename state))))
        (ask-yes-no! state (format #f "File \"~a\" exists; overwrite? (Y/N) " name)
                     (lambda (state yes?)
                       (if yes? (do-write state) (message! state "Cancelled"))))
        (do-write state))))

(define* (cmd-write-out state #:optional (then (lambda (state) #f)))
  "Ask for a file name and save under it; THEN runs after a good save."
  (ask-text! state "File Name to Write: " (or (editor-filename state) "")
             (lambda (state name)
               (if (string-null? name)
                   (message! state "Cancelled")
                   (write-file-as! state name then)))
             #:mode MWRITEFILE))

(define (cmd-save state)
  (if (editor-filename state)
      (confirm-bad-utf-8! state (editor-filename state) try-save)
      (cmd-write-out state)))

(define (cmd-exit state)
  (if (editor-modified? state)
      (ask-yes-no! state "Save modified buffer? (Y/N, ^C to cancel) "
                   (lambda (state yes?)
                     (if yes?
                         (cmd-write-out state (lambda (state) (set-editor-quit?! state #t)))
                         (set-editor-quit?! state #t))))
      (set-editor-quit?! state #t)))

(define (cmd-force-quit state)
  (set-editor-quit?! state #t))

;; --- Information ---

(define (cmd-show-position state)
  (let ([cbuf (editor-cbuf state)])
    (message! state "line ~d/~d, col ~d"
              (+ (cbuf-line-cur cbuf) 1)
              (cbuf-line-count cbuf)
              (+ (cbuf-x-data cbuf) 1))))

;; --- Movement ---

(define (goto-position! cbuf line index)
  "Put the cursor on LINE (0-based) at string INDEX of that line."
  (cbuf-set-y! cbuf line)
  (cbuf-set-x! cbuf (cbuf-x-index->x-data cbuf index) 'data))

(define (cmd-goto-line state)
  (ask-text! state "Enter line number, column number: " ""
             (lambda (state answer)
               (let* ([fields (map string-trim-both (string-split answer #\,))]
                      [line (and (pair? fields) (string->number (car fields)))]
                      [col (if (and (pair? fields) (pair? (cdr fields)))
                               (string->number (cadr fields))
                               1)]
                      [cbuf (editor-cbuf state)])
                 (if (not (and (exact-integer? line) (exact-integer? col)))
                     (message! state "Invalid line or column number")
                     (begin
                       (cbuf-set-y! cbuf (max 0 (min (- line 1) (- (cbuf-line-count cbuf) 1))))
                       (cbuf-set-x! cbuf (max 0 (min (- col 1) (cbuf-text-cur-base-length cbuf)))
                                    'data)))))
             #:mode MGOTOLINE))

;; --- Search ---

(define (search-default-label label previous)
  "LABEL for a prompt, offering the PREVIOUS search text if there is one"
  (if (string-null? previous)
      (string-append label ": ")
      (format #f "~a [~a]: " label previous)))

(define (find-next cbuf pattern)
  "Find PATTERN (ignoring case) after the cursor, wrapping at the end of
   the buffer.  Returns (line index wrapped?) or #f.  A match is found
   as the buffer's search (and so replace) finds it: never part of a
   letter and its combining marks."
  (let* ([lines (list->vector (cbuf-text cbuf))]
         [n (vector-length lines)]
         [line0 (cbuf-line-cur cbuf)]
         [index0 (cbuf-x-data->x-index cbuf (cbuf-x-data cbuf))])
    (define (search-line line start)
      (let ([text (vector-ref lines line)])
        (find-pattern-in-text text pattern start #:case-insensitive? #t)))
    (let loop ([i 0])
      (and (<= i n)                     ; n+1 lines: line0 is visited twice
           (let* ([line (modulo (+ line0 i) n)]
                  [start (if (= i 0) (+ index0 1) 0)]
                  [hit (search-line line start)])
             (cond
              ;; on the second visit to line0 only matches up to the cursor count
              [(and hit (= i n) (> hit index0)) #f]
              [hit (list line hit (or (> (+ line0 i) (- n 1)) (= i n)))]
              [else (loop (+ i 1))]))))))

(define (last-match-before text pattern limit)
  "The index of the last match of PATTERN (ignoring case) in TEXT that
   starts before LIMIT (#f for no limit), or #f"
  (let loop ([start 0] [found #f])
    (let ([hit (find-pattern-in-text text pattern start #:case-insensitive? #t)])
      (if (and hit (or (not limit) (< hit limit)))
          (loop (+ hit 1) hit)
          found))))

(define (find-previous cbuf pattern)
  "Find PATTERN (ignoring case) before the cursor, wrapping at the start
   of the buffer.  Returns (line index wrapped?) or #f."
  (let* ([lines (list->vector (cbuf-text cbuf))]
         [n (vector-length lines)]
         [line0 (cbuf-line-cur cbuf)]
         [index0 (cbuf-x-data->x-index cbuf (cbuf-x-data cbuf))])
    (let loop ([i 0])
      (and (<= i n)                     ; n+1 lines: line0 is visited twice
           (let* ([line (modulo (- line0 i) n)]
                  [hit (last-match-before (vector-ref lines line) pattern
                                          (and (= i 0) index0))])
             (cond
              ;; on the second visit to line0 only matches from the cursor count
              [(and hit (= i n) (< hit index0)) #f]
              [hit (list line hit (or (< (- line0 i) 0) (= i n)))]
              [else (loop (+ i 1))]))))))

(define* (cmd-search state #:optional (backward? #f))
  "Ask for text and go to its next match (its previous one if BACKWARD?),
   ignoring case and wrapping round the buffer.  An empty answer
   searches again for the previous text."
  (let ([previous (editor-last-search state)])
    (ask-text! state
               (search-default-label (if backward? "Search backward" "Search") previous)
               ""
               (lambda (state answer)
                 (let ([pattern (if (string-null? answer) previous answer)]
                       [cbuf (editor-cbuf state)])
                   (if (string-null? pattern)
                       (message! state "Cancelled")
                       (begin
                         (set-editor-last-search! state pattern)
                         (let ([start (list (cbuf-line-cur cbuf)
                                            (cbuf-x-data->x-index cbuf (cbuf-x-data cbuf)))]
                               [hit ((if backward? find-previous find-next) cbuf pattern)])
                           (cond
                            [(not hit)
                             (message! state "\"~a\" not found" pattern)]
                            [(equal? (take hit 2) start)
                             (message! state "This is the only occurrence")]
                            [else
                             (goto-position! cbuf (first hit) (second hit))
                             (when (third hit) (message! state "Search wrapped"))]))))))
               #:mode MSEARCH)))

;; --- Replace ---

(define (cmd-replace state)
  "Ask for the text to replace and its replacement, then go through the
   matches from the cursor, asking at each whether to replace it"
  (let ([previous (editor-last-search state)])
    (ask-text! state (search-default-label "Search (to replace)" previous) ""
               (lambda (state answer)
                 (let ([search (if (string-null? answer) previous answer)])
                   (if (string-null? search)
                       (message! state "Cancelled")
                       (begin
                         (set-editor-last-search! state search)
                         (ask-text! state "Replace with: " ""
                                    (lambda (state replacement)
                                      (replace-interactively! state search replacement))
                                    #:mode MREPLACEWITH)))))
               #:mode MREPLACE)))

(define (replace-interactively! state search replacement)
  "Replace matches of SEARCH (ignoring case) with REPLACEMENT, from the
   cursor to the end of the buffer and then from the start back round
   to where it began, asking at each match: Y replaces it, N skips it,
   A replaces it and all the rest, ^C stops.  Each replacement is its
   own undo step."
  (let* ([cbuf (editor-cbuf state)]
         [start-line (cbuf-line-cur cbuf)]
         [start-index (cbuf-x-data->x-index cbuf (cbuf-x-data cbuf))]
         [wrapped? #f]
         [found 0]
         [replaced 0]
         ;; Where the cursor ends: after the last replacement, else
         ;; where it started
         [end-position (cons start-line (cbuf-x-data cbuf))])
    (define (match-index)                 ; where the selected match starts
      (cbuf-x-data->x-index cbuf (cbuf-mark-x-data cbuf)))
    (define (before-start?)
      (or (not wrapped?)
          (< (cbuf-mark-line cbuf) start-line)
          (and (= (cbuf-mark-line cbuf) start-line) (< (match-index) start-index))))
    (define (search!)
      (cbuf-clear-mark! cbuf)
      (cbuf-search-forward! cbuf search #:case-insensitive? #t))
    (define (next-match!)
      "Select the next match, wrapping once; #f when back at the start"
      (and (or (search!)
               (and (not wrapped?)
                    (begin (set! wrapped? #t)
                           (cbuf-beginning-of-buffer! cbuf)
                           (search!))))
           (before-start?)
           (begin (set! found (+ found 1)) #t)))
    (define (replace!)
      (let ([line (cbuf-mark-line cbuf)]
            [index (match-index)]
            [old-length (string-length (cbuf-get-region-text cbuf))])
        (cbuf-search-replace! cbuf search replacement #:case-insensitive? #t)
        (set! replaced (+ replaced 1))
        (set! end-position (cons (cbuf-line-cur cbuf) (cbuf-x-data cbuf)))
        ;; A replacement before the starting point on its line moves it
        (when (and wrapped? (= line start-line) (< index start-index))
          (set! start-index (+ start-index (- (string-length replacement) old-length))))))
    (define (finish! state)
      (cbuf-clear-mark! cbuf)
      (cbuf-set-y! cbuf (car end-position))
      (cbuf-set-x! cbuf (cdr end-position) 'data)
      (cond
       [(zero? found) (message! state "\"~a\" not found" search)]
       [else (message! state "Replaced ~a occurrence~a" replaced (if (= replaced 1) "" "s"))]))
    (define (replace-rest!)
      (let loop ()
        (when (next-match!)
          (replace!)
          (loop)))
      (finish! state))
    (define (ask-next! state)
      (if (next-match!)
          (ask-yes-no! state "Replace this instance? (Y/N/A, ^C to stop) "
                       (lambda (state answer)
                         (case answer
                           [(#t) (replace!) (ask-next! state)]
                           [(#f) (ask-next! state)]
                           [(all) (replace!) (replace-rest!)]))
                       #:mode MREPLACEASK
                       #:on-cancel finish!)
          (finish! state)))
    (ask-next! state)))

;; --- Editing ---

(define line-break-chars '(#\newline #\return #\x2028 #\x2029))

(define (cmd-insert-char state char)
  "Insert CHAR.  Continuing a run of typing (no other key since, cursor
   where the run left it) adds to the run's undo step; whitespace ends
   the run.  A line break (LS and PS can be typed) is its own undo step:
   the run's step only restores the line the run began on."
  (let* ([cbuf (editor-cbuf state)]
         [continue? (and (not (memv char line-break-chars))
                         (equal? (editor-typing-run state)
                                 (cons (cbuf-line-cur cbuf) (cbuf-x-data cbuf))))])
    (cbuf-insert-char! cbuf char #:undo? (not continue?))
    (set-editor-typing-run! state
                            (and (not (char-whitespace? char))
                                 (cons (cbuf-line-cur cbuf) (cbuf-x-data cbuf))))))

(define (add-to-clipboard! state text continuing)
  "Put TEXT in the clipboard, after what is there if the previous
   command was CONTINUING (so that a run of cuts, or of copies, is
   pasted back in one go)"
  (set-editor-clipboard! state
                         (if (equal? (editor-last-command state) continuing)
                             (string-append (editor-clipboard state) text)
                             text)))

(define (cmd-cut-line state)
  "Cut the selection if there is one, else the current line, as nano
   does.  Consecutive cuts are collected together, so that one paste
   puts them all back."
  (let ([cbuf (editor-cbuf state)])
    (if (cbuf-mark-set? cbuf)
        (let ([text (cbuf-get-region-text cbuf)])
          (if (string-null? text)
              (cbuf-clear-mark! cbuf)              ; nothing selected
              (begin
                (cbuf-cut-region! cbuf)            ; also clears the mark
                (add-to-clipboard! state text "cut-line"))))
        (let* ([last-line? (= (cbuf-line-cur cbuf) (- (cbuf-line-count cbuf) 1))]
               [text (string-append (cbuf-text-cur cbuf) (if last-line? "" "\n"))])
          (unless (and last-line? (string-null? text))
            (if last-line?
                ;; The last line has no newline to take: just empty it.
                (begin (cbuf-save-line-range-undo! cbuf (cbuf-line-cur cbuf) (cbuf-line-cur cbuf))
                       (cbuf-beginning-of-line! cbuf)
                       (cbuf-delete-to-end-of-line! cbuf #:undo? #f))
                (cbuf-cut-line! cbuf))
            (add-to-clipboard! state text "cut-line"))))))

(define (cmd-copy state)
  "Copy the selection if there is one, else the current line (moving
   to the next, so that consecutive copies take consecutive lines), as
   nano does"
  (let ([cbuf (editor-cbuf state)])
    (if (cbuf-mark-set? cbuf)
        (let ([text (cbuf-get-region-text cbuf)])
          (cbuf-clear-mark! cbuf)
          (unless (string-null? text)
            (add-to-clipboard! state text "copy")))
        (let* ([last-line? (= (cbuf-line-cur cbuf) (- (cbuf-line-count cbuf) 1))]
               [text (string-append (cbuf-text-cur cbuf) (if last-line? "" "\n"))])
          (unless (string-null? text)
            (add-to-clipboard! state text "copy"))
          (if last-line?
              (cbuf-end-of-line! cbuf)
              (begin (cbuf-next-line! cbuf) (cbuf-beginning-of-line! cbuf)))))))

(define (cmd-paste state)
  (let ([text (editor-clipboard state)])
    (if (string-null? text)
        (message! state "Nothing to paste")
        (cbuf-insert-string! (editor-cbuf state) text))))

;;; =================================================================
;;; KEY HANDLING
;;; =================================================================

(define (unknown-key state key)
  (message! state "Unknown key: ~a" (key->string key)))

(define keypad-chars
  '((keypad-0 . #\0) (keypad-1 . #\1) (keypad-2 . #\2) (keypad-3 . #\3) (keypad-4 . #\4)
    (keypad-5 . #\5) (keypad-6 . #\6) (keypad-7 . #\7) (keypad-8 . #\8) (keypad-9 . #\9)
    (keypad-multiply . #\*) (keypad-plus . #\+) (keypad-minus . #\-)
    (keypad-period . #\.) (keypad-divide . #\/)))

(define (typed-char key)
  "The character KEY types, if it is not bound to a command: a printable
   character, Tab, or a keypad digit or operator (without modifiers); else #f"
  (cond
   [(insertable-char? key) (key-char key)]
   [(key-is? key "tab") #\tab]
   [(and (key-symbol key) (not (key-modifier? key)) (assq (key-symbol key) keypad-chars))
    => cdr]
   [else #f]))

(define (insertable-char? key)
  "Does KEY type a character into the text?  Control characters do not:
   C0 and DEL arrive as control keys, and C1 (U+0080 to U+009F) are
   ignored, as they mean nothing in text and the terminal could act on
   them."
  (or (key-printable? key)
      ;; characters char-graphic? doesn't cover (combining marks etc.)
      (let ([ch (key-char key)])
        (and ch (not (key-modifier? key)) (> (char->integer ch) #x9f)))))

;; The editor's own commands.  They take their state from the command
;; context and ask any questions themselves.
(define (editor-command name help proc . keys)
  (make-command name help (lambda (ctx) (proc (command-context-editor ctx)))
                #:modes `((,MMAIN ,@keys))))

;; A command for the keys KEYS in each of MODES
(define (prompt-command name help proc modes . keys)
  (make-command name help (lambda (ctx) (proc (command-context-editor ctx)))
                #:modes (map (lambda (mode) (cons mode keys)) modes)))

;; --- The help screen (^G) ---

(define (pad str width)
  (if (>= (string-length str) width)
      (string-append str " ")
      (string-append str (make-string (- width (string-length str)) #\space))))

(define (help-keys command mode)
  "COMMAND's shortcuts in MODE as shown in the help, separated by commas
   (a shortcut such as \"^K s a\" has spaces in it)"
  (string-join (command-shortcuts command mode) ", "))

(define (help-entry command mode keys-width)
  (string-append (pad (command-name command) 12)
                 (pad (help-keys command mode) keys-width)
                 (command-help command)))

;; The order of the commands in the editing part of the help screen.
;; Each entry is a command name (a string or a symbol), (category TITLE)
;; to start a group under a heading, or (separator) for a blank line.
;; A main-mode command left out of the list still appears, at the end,
;; under "Other commands".
(define main-help-order
  '((category "Files and exiting")
    "save" "write-out" "exit" "discard"
    (category "Help and commands")
    "help" "command" "location" "redraw"
    (category "Moving the cursor")
    "forward" "back" "next-line" "prev-line" "line-start" "line-end"
    "next-word" "prev-word" "next-para" "prev-para" "page-up" "page-down"
    "first-line" "last-line"
    (separator)
    "home" "limit" "word-start" "word-end" "next-sent" "prev-sent"
    (category "Going to a place")
    "goto-line" "goto-col" "set-line" "set-index"
    (category "Scrolling the view")
    "scroll-up" "scroll-down" "scroll-left" "scroll-rt" "view-next" "view-prev"
    "view-cursor" "view-page" "view-fwd" "view-back"
    (category "Inserting")
    "newline" "newl-indent" "tab" "insert-char" "insert-text" "set-text"
    (category "Deleting")
    "backspace" "delete" "del-word" "del-word-bk" "del-to-end" "del-to-bol"
    "del-line" "del-region" "clear"
    (category "Selecting")
    "set-mark" "clear-mark" "swap-mark" "select-all" "select-line" "select-word"
    "select-sent" "select-para" "sel-fwd-wrd" "sel-bk-word"
    (category "Cut, copy and paste")
    "cut-line" "copy" "paste" "cut" "cut-word" "copy-line" "copy-word" "paste-prev"
    (category "Undo")
    "undo" "redo"
    (category "Search and replace")
    "search" "search-back" "search-ci" "search-word" "replace" "replace-sel" "replace-all"
    (category "Lines")
    "dup-line" "join-lines" "line-up" "line-down" "swap-prev" "swap-next" "center"
    "sort-lines"
    (category "Characters")
    "swap-char-b" "swap-char-f" "normalize"
    (category "Indentation and comments")
    "indent" "outdent" "indent-reg" "outdent-reg" "align" "comment" "comment-reg"
    "uncomment" "set-comment"
    (category "Case")
    "upcase" "downcase" "capitalize" "titlecase"
    (category "Whitespace")
    "tabify" "untabify" "tabify-reg" "untabify-rg" "trim-trail" "trim-region"
    (category "Margins and the final newline")
    "set-home" "set-limit" "final-nl" "apply-fnl"))

(define (help-order-name entry)
  "The command name an entry of main-help-order names, or #f for a
   heading or separator"
  (cond [(string? entry) entry]
        [(symbol? entry) (symbol->string entry)]
        [else #f]))

(define (main-help-lines main-commands keys-width)
  "The editing part of the help screen: the commands in main-help-order,
   with its headings, and then any main-mode command it leaves out"
  (let* ([listed (filter-map help-order-name main-help-order)]
         [entry-line (lambda (name)
                       (let ([c (command-table-ref editor-commands name)])
                         (if (and c (command-in-mode? c MMAIN))
                             (list (help-entry c MMAIN keys-width))
                             '())))]
         [others (filter (lambda (c) (not (member (command-name c) listed))) main-commands)])
    (append
     (append-map (lambda (entry)
                   (match entry
                     [('category title) (list "" title)]
                     [('separator) (list "")]
                     [_ (entry-line (help-order-name entry))]))
                 main-help-order)
     (if (null? others)
         '()
         (cons* "" "Other commands"
                (map (lambda (c) (help-entry c MMAIN keys-width)) others))))))

(define (prompt-shortcut-mode command)
  "The first prompt mode in which COMMAND has a shortcut, or #f"
  (find (lambda (mode) (and (not (memq mode (list MMAIN MHELP)))
                            (pair? (command-shortcuts command mode))))
        (command-modes command)))

(define (help-text)
  "The help screen's text, made from the command table.  A command with
   keys at a prompt is listed again with those keys under \"At a
   prompt\"."
  (let* ([main-commands (command-table-commands editor-commands MMAIN)]
         [prompt-commands (filter prompt-shortcut-mode
                                  (command-table-commands editor-commands))]
         ;; the keys column fits the longest list of keys, so the help
         ;; texts line up
         [keys-width (+ 2 (apply max 14
                                 (append (map (lambda (c) (string-length (help-keys c MMAIN)))
                                              main-commands)
                                         (map (lambda (c) (string-length
                                                           (help-keys c (prompt-shortcut-mode c))))
                                              prompt-commands))))])
    (string-join
     (append
      (list "gano help"
            ""
            "^ means Ctrl and A- means Alt; ^K s a means ^K, then s, then a (^G,"
            "Space or Enter after ^K cancels it).  A-x runs any command by name, and"
            "Tab completes the name.  Close this help with ^G, ^X or q.")
      (main-help-lines main-commands keys-width)
      (list "" "At a prompt" "")
      (map (lambda (c) (help-entry c (prompt-shortcut-mode c) keys-width)) prompt-commands))
     "\n")))

(define (cmd-help state)
  "Show the help screen"
  (let* ([rows (text-area-height (editor-height state))]
         [cbuf (make-cbuf #:initial-text (help-text) #:form-size rows)])
    (set-editor-help! state (cons cbuf (make-frame (editor-width state) rows)))
    (set-editor-base-mode! state MHELP)))

(define (cmd-help-exit state)
  (set-editor-help! state #f)
  (set-editor-base-mode! state MMAIN))

;; --- Extended commands (A-x) ---

(define (main-command-names)
  (command-table-names editor-commands MMAIN))

(define (common-prefix strings)
  (fold (lambda (s prefix) (substring prefix 0 (string-prefix-length prefix s)))
        (car strings) (cdr strings)))

(define (cmd-complete state)
  "Complete the command name typed at the prompt as far as it is
   unambiguous; list the choices if there are several"
  (let* ([p (editor-prompt state)]
         [typed (prompt-input p)]
         [matches (filter (lambda (name) (string-prefix? typed name)) (main-command-names))])
    (cond
     [(null? matches)
      (message! state "No command starts with \"~a\"" typed)]
     [(null? (cdr matches))
      (set-prompt-input! p (car matches))]
     [else
      (set-prompt-input! p (common-prefix matches))
      (message! state "~a" (string-join matches " "))])))

;; Commands that only redraw the screen.  They change nothing, so they
;; neither end a run of typing (for undo) nor count as the last
;; command (which would end a run of ^K cuts or A-6 copies): a garbled
;; screen can be redrawn in the middle of either.
(define screen-only-commands '("redraw"))

(define (screen-only? name)
  (and (member name screen-only-commands) #t))

(define (cmd-extended state)
  "Ask for a command name and run that command"
  (ask-text! state "Command: " ""
             (lambda (state name)
               (let* ([name (string-trim-both name)]
                      [command (command-table-ref editor-commands name)])
                 (cond
                  [(string-null? name) (message! state "Cancelled")]
                  [(and command (command-in-mode? command MMAIN))
                   (execute-command! state command)
                   (unless (screen-only? name)
                     (set-editor-last-command! state name))]
                  [else (message! state "No command called \"~a\"" name)])))
             #:mode MEXTCMD))

;; --- Jumping to the first or last line from a prompt ---

(define (jump-command name proc)
  "The editor's version of the standard command NAME, with the same
   modes and shortcuts: PROC moves the cursor.  Used at a prompt (^Y,
   ^V while searching, say), it closes the prompt first, as nano does."
  (let ([standard (command-table-ref standard-commands name)])
    (make-command name (command-help standard)
                  (lambda (ctx)
                    (let ([state (command-context-editor ctx)])
                      (set-editor-prompt! state #f)
                      (proc (editor-cbuf state))))
                  #:modes (map (lambda (mode) (cons mode (command-shortcuts standard mode)))
                               (command-modes standard)))))

(define editor-commands
  (command-table-override
   standard-commands
   (list
    (editor-command "save"      "Save the file" cmd-save "^S")
    (editor-command "write-out" "Save the file under a name" cmd-write-out "^O")
    (editor-command "exit"      "Close the file, asking to save it" cmd-exit "^X")
    (editor-command "discard"   "Quit without saving" cmd-force-quit "^Q")
    (editor-command "location"  "Show the cursor position" cmd-show-position "^C")
    (editor-command "command"   "Run a command by name" cmd-extended "A-x")
    (editor-command "help"      "Show the list of commands and keys" cmd-help "^G" "F1")
    (prompt-command "help-exit" "Close the help screen" cmd-help-exit
                    (list MHELP) "^G" "^X" "q" "Q" "escape")
    ;; At prompts:
    (prompt-command "accept"    "Accept the answer" prompt-accept!
                    text-prompt-modes "enter")
    (prompt-command "cancel"    "Cancel" cancel-prompt!
                    (cons* MYESNO MREPLACEASK text-prompt-modes) "^C" "escape")
    (prompt-command "input-bksp" "Delete the last character typed" prompt-backspace!
                    text-prompt-modes "backspace")
    (prompt-command "clear-input" "Clear the answer" prompt-clear!
                    text-prompt-modes "^U")
    (prompt-command "complete"  "Complete the command name" cmd-complete
                    (list MEXTCMD) "tab")
    (prompt-command "yes"       "Answer yes" (lambda (state) (finish-prompt! state #t))
                    (list MYESNO MREPLACEASK) "y" "Y")
    (prompt-command "no"        "Answer no" (lambda (state) (finish-prompt! state #f))
                    (list MYESNO MREPLACEASK) "n" "N")
    (prompt-command "all"       "Replace this and all the rest"
                    (lambda (state) (finish-prompt! state 'all))
                    (list MREPLACEASK) "a" "A")
    (editor-command "replace"   "Replace text, asking at each match" cmd-replace
                    "^\\" "A-r")
    ;; In place of the standard commands of these names:
    (editor-command "search"    "Search forward for text, wrapping" cmd-search "^W" "F6")
    (editor-command "search-back" "Search backward for text, wrapping"
                    (lambda (state) (cmd-search state #t)) "A-q")
    (editor-command "goto-line" "Go to a line and column" cmd-goto-line "^_" "A-g" "^K g l")
    ;; Shift+Delete, Ctrl+Insert and Shift+Insert as in old Windows (CUA)
    (editor-command "cut-line"  "Cut the selection, or else the line" cmd-cut-line "F9" "S-delete")
    (editor-command "copy"      "Copy the selection, or else the line" cmd-copy "A-6" "C-insert")
    (editor-command "paste"     "Paste the cut text" cmd-paste "^U" "S-insert")
    (editor-command "undo"      "Undo the last change" cmd-undo "A-u")
    (editor-command "redo"      "Redo the last undone change" cmd-redo "A-e")
    (jump-command "first-line" cbuf-beginning-of-buffer!)
    (jump-command "last-line" cbuf-end-of-buffer!))))

;; ^K is the introducer while editing, so nothing can be bound to it
;; alone there (it would never run).
(when (command-table-key-ref editor-commands MMAIN introducer)
  (error "^K is the introducer, but a main-mode command is bound to it"
         (command-name (command-table-key-ref editor-commands MMAIN introducer))))

(define (command-context state)
  "What commands act on: the help text while it is shown, else the buffer"
  (let ([view (or (editor-help state) (cons (editor-cbuf state) (editor-frame state)))])
    (make-command-context (car view) (cdr view) #:editor state)))

(define (error-text key args)
  "A short description of an error raised as (throw KEY . ARGS)"
  (match (cons key args)
    [((or 'misc-error 'wrong-type-arg 'out-of-range) _ (? string? msg) (? list? margs) . _)
     (apply format #f msg margs)]
    [_ (format #f "~a" key)]))

(define (run-in-editor! state command values)
  "Run COMMAND with the input VALUES, reporting an error in the status
   line rather than letting it end the editor.

   The editor has one clipboard.  The standard commands (cut, copy-word,
   paste-prev, ...) use the buffer's cut buffer, so it is given the
   clipboard's text first, and what one of them cuts or copies there
   becomes the clipboard (unless the command set the clipboard itself,
   as ^K does)."
  (let* ([cbuf (editor-cbuf state)]
         [clipboard (editor-clipboard state)]
         [cut-buffer (if (string-null? clipboard) '() (list clipboard))])
    (set-cbuf-cut-buffer! cbuf cut-buffer)
    (catch #t
      (lambda ()
        (let ([message (command-result-message
                        command (apply run-command command (command-context state) values))])
          (when message (message! state "~a" message))))
      (lambda (key . args)
        (message! state "~a: ~a" (command-name command) (error-text key args))))
    (let ([after (cbuf-cut-buffer cbuf)])
      (when (and (eq? (editor-clipboard state) clipboard)
                 (not (eq? after cut-buffer)))
        (set-editor-clipboard! state (if (pair? after) (car after) ""))))))

(define (input-label input)
  (let ([prompt (command-input-prompt input)])
    (case (command-input-kind input)
      [(yes-no) (string-append prompt " (Y/N) ")]
      [(choice) (format #f "~a (~a): " prompt
                        (string-join (command-input-choices input) "/"))]
      [else (string-append prompt ": ")])))

(define (combining-char? ch)
  (memq (char-general-category ch) '(Mn Mc Me)))

(define (parse-input input answer)
  "Convert the prompt ANSWER for INPUT; returns (VALUE) or an error
   message string."
  (case (command-input-kind input)
    [(string) (list answer)]
    [(integer) (let ([n (string->number (string-trim-both answer))])
                 (if (exact-integer? n) (list n) (format #f "Not a whole number: ~a" answer)))]
    ;; A letter typed with a combining accent is two code points, but
    ;; is one character if Unicode has a precomposed form of it (NFC).
    [(char) (let ([composed (string-normalize-nfc answer)])
              (cond
               [(= (string-length composed) 1) (list (string-ref composed 0))]
               [(string-every combining-char? composed 1)
                "That has no single-character form; type one character"]
               [else "Type one character"]))]
    [(choice) (if (member answer (command-input-choices input))
                  (list answer)
                  (format #f "Not one of the choices: ~a" answer))]
    [else (format #f "Cannot ask for ~a" (command-input-kind input))]))

(define (execute-command! state command)
  "Ask for COMMAND's inputs one by one, then run it.  ^C cancels it, and
   so does an empty answer unless the input allows one."
  (let ask ([inputs (command-inputs command)] [values '()])
    (if (null? inputs)
        (run-in-editor! state command (reverse values))
        (let ([input (car inputs)])
          (if (eq? (command-input-kind input) 'yes-no)
              (ask-yes-no! state (input-label input)
                           (lambda (state yes?) (ask (cdr inputs) (cons yes? values))))
              (ask-text! state (input-label input) ""
                         (lambda (state answer)
                           (if (and (string-null? answer)
                                    (not (command-input-empty-ok? input)))
                               (message! state "Cancelled")
                               (let ([parsed (parse-input input answer)])
                                 (if (string? parsed)
                                     (message! state "~a" parsed)
                                     (ask (cdr inputs) (cons (car parsed) values))))))
                         #:mode (command-input-mode input)))))))

(define (handle-prompt-key state key)
  "A key while a prompt is open: a command of the prompt's mode, or a
   character typed into a text prompt"
  (let ([command (command-table-key-ref editor-commands (editor-mode state) key)])
    (cond
     [(and command (command-needs-input? command))
      (message! state "~a cannot run at a prompt" (command-name command))]
     [command
      (run-in-editor! state command '())]
     [(and (eq? (prompt-kind (editor-prompt state)) 'text) (typed-char key))
      => (lambda (char) (prompt-type! state char))]
     [else #f])))                       ; ignore anything else

(define (run-key-command! state command)
  "Run COMMAND, which a key (or ^K and a key) is bound to"
  (let ([name (command-name command)])
    (unless (screen-only? name)
      (set-editor-typing-run! state #f))
    (execute-command! state command)
    ;; Running a command by name counts as running that command
    (unless (or (equal? name "command") (screen-only? name))
      (set-editor-last-command! state name))))

(define (handle-introduced-key state key prefix)
  "The key typed after PREFIX (^K, or ^K and a group letter): a letter
   naming a group waits for one more, a letter with a command runs it;
   ^G, Space or Enter cancels"
  (let ([name (introduced-binding-name key prefix)]
        [mode (editor-mode state)])
    (cond
     [(or (key-is? key "^G") (key-is? key "space") (key-is? key "enter"))
      (set-editor-status-message! state "")]
     [(and name (command-table-group? editor-commands mode name))
      (set-editor-introduced?! state name)
      (message! state "~a" name)]
     [(command-table-key-ref editor-commands mode key prefix)
      => (lambda (command) (run-key-command! state command))]
     [else
      (set-editor-typing-run! state #f)
      (message! state "Unknown key: ~a ~a" prefix (key->string key))
      (set-editor-last-command! state #f)])))

(define (handle-key state key)
  "Update STATE in response to KEY.  Returns STATE."
  (cond
   [(eq? (key-symbol key) 'eof)           ; input closed: nothing more to do
    (set-editor-introduced?! state #f)
    (when (editor-prompt state) (cancel-prompt! state))
    (emergency-save! state)               ; keep the unsaved changes
    (cmd-force-quit state)]
   [(editor-prompt state)
    (handle-prompt-key state key)]
   [(editor-introduced? state)
    => (lambda (prefix)
         (set-editor-introduced?! state #f)
         (handle-introduced-key state key prefix))]
   [(and (eq? (editor-mode state) MMAIN) (key-is? key introducer))
    (set-editor-introduced?! state introducer)
    (message! state "~a" introducer)]
   ;; A key bound to a command runs it, even one that would type a
   ;; character, so that every shortcut the help lists works.
   [(command-table-key-ref editor-commands (editor-mode state) key)
    => (lambda (command) (run-key-command! state command))]
   [(and (eq? (editor-mode state) MMAIN) (typed-char key))
    => (lambda (char)
         (cmd-insert-char state char)
         (set-editor-last-command! state 'insert))]
   [else
    (set-editor-typing-run! state #f)
    (unknown-key state key)
    (set-editor-last-command! state #f)])
  state)

;;; =================================================================
;;; RENDERING
;;; =================================================================

(define reverse-video (make-sgr #:polarity 'polarity-negative))

(define (printable-string str)
  "Replace control characters, which would be interpreted by the
   terminal, with '?'.  (Buffer text is already made printable by
   text-metrics; this is for file names and prompt input.)"
  (string-map (lambda (ch)
                (let ([n (char->integer ch)])
                  (if (or (< n 32) (= n 127) (<= #x80 n #x9f)) #\? ch)))
              str))

(define (fit str width)
  "Pad or truncate STR to take exactly WIDTH screen cells (a wide
   character takes two, a combining mark none; one that would cross the
   edge is left out and its cell padded)."
  (let ([len (string-length str)])
    (let loop ([i 0] [cells 0])
      (if (= i len)
          (string-append str (make-string (- width cells) #\space))
          (let ([w (string-cells (string (string-ref str i)))])
            (if (> (+ cells w) width)
                (string-append (substring str 0 i) (make-string (- width cells) #\space))
                (loop (+ i 1) (+ cells w))))))))

(define (status-line state)
  (let* ([cbuf (editor-cbuf state)]
         [width (editor-width state)]
         [name (cond [(editor-help state) "Help"]
                     [(editor-filename state) (basename (editor-filename state))]
                     [else "New Buffer"])]
         [left (string-append " " name (if (editor-modified? state) " (modified)" ""))]
         [right (format #f "Ln ~d, Col ~d "
                        (+ (cbuf-line-cur cbuf) 1) (+ (cbuf-x-data cbuf) 1))]
         [msg (editor-status-message state)]
         [middle (if (string-null? msg) "" (string-append "  [ " msg " ]"))]
         [left+middle (string-append left middle)]
         ;; measured in screen cells: a wide character takes two
         [gap (- width (string-cells left+middle) (string-cells right))])
    (if (>= gap 1)
        (string-append left+middle (make-string gap #\space) right)
        (fit left+middle width))))

;; The commands shown in the help rows while editing; in other modes
;; every command with a shortcut there is shown.
(define main-help-commands
  '(("help" "save" "search" "cut-line" "paste" "undo")
    ("exit" "write-out" "goto-line" "command" "location" "redo")))

(define (help-label command mode)
  "\"KEY name\" for COMMAND's first shortcut in MODE"
  (string-append (car (command-shortcuts command mode)) " " (command-name command)))

(define (help-rows mode)
  "The two help rows for MODE, as lists of labels"
  (if (eq? mode MMAIN)
      (map (lambda (names)
             (filter-map (lambda (name)
                           (let ([c (command-table-ref editor-commands name)])
                             (and c (pair? (command-shortcuts c mode)) (help-label c mode))))
                         names))
           main-help-commands)
      (let* ([labels (filter-map (lambda (c) (and (pair? (command-shortcuts c mode))
                                                  (help-label c mode)))
                                 (command-table-commands editor-commands mode))]
             [half (quotient (+ (length labels) 1) 2)])
        (list (take labels half) (drop labels half)))))

(define (help-line entries width)
  (let ([cell (max 1 (quotient width (max 1 (length entries))))])
    (fit (string-concatenate (map (lambda (e) (fit e cell)) entries)) width)))

(define (selection cbuf)
  "The selected text as ((START-LINE . X-DATA) . (END-LINE . X-DATA)),
   or #f if the mark is not set"
  (and (cbuf-mark-set? cbuf)
       (let ([mark (cons (cbuf-mark-line cbuf) (cbuf-mark-x-data cbuf))]
             [point (cons (cbuf-line-cur cbuf) (cbuf-x-data cbuf))])
         (if (or (< (car mark) (car point))
                 (and (= (car mark) (car point)) (<= (cdr mark) (cdr point))))
             (cons mark point)
             (cons point mark)))))

(define (string-tail str cells)
  "The longest end of STR that takes at most CELLS screen cells and does
   not start with a zero-width character (a combining mark without the
   character it belongs to)"
  (let loop ([start 0])
    (let ([tail (substring str start)])
      (if (and (<= (string-cells tail) cells)
               (or (string-null? tail)
                   (positive? (string-cells (substring tail 0 1)))))
          tail
          (loop (+ start 1))))))

(define (prompt-shown state)
  "The open prompt as shown: its label and its input, made printable.
   If they do not fit before the last column (kept for the cursor), the
   input scrolls: its start is left out so that its end can be seen.
   If even the label does not fit, the end of the whole is shown."
  (let* ([prompt (editor-prompt state)]
         [label (printable-string (prompt-label prompt))]
         [input (printable-string (prompt-input prompt))]
         [room (- (editor-width state) 1)]
         [input-room (- room (string-cells label))])
    (cond
     [(<= (string-cells input) input-room) (string-append label input)]
     [(positive? input-room) (string-append label (string-tail input input-room))]
     [else (string-tail (string-append label input) room)])))

(define (status-row state)
  "What the status row shows: the open prompt, or the status line"
  (if (editor-prompt state)
      (fit (prompt-shown state) (editor-width state))
      (printable-string (status-line state))))

(define (help-row state n)
  "Help row N (1 or 2).  While a prompt is open, a message (such as the
   choices for a completion) takes the first one."
  (let ([msg (editor-status-message state)]
        [width (editor-width state)])
    (if (and (= n 1) (editor-prompt state) (not (string-null? msg)))
        (fit (printable-string msg) width)
        (help-line (list-ref (help-rows (editor-mode state)) (- n 1)) width))))

(define (prompt-cursor-column state)
  "The 1-based column of the cursor in the open prompt: after what is
   shown, counted in screen cells (a wide character takes two)"
  (min (editor-width state) (+ 1 (string-cells (prompt-shown state)))))

(define (editor-screen state)
  "Return the screen for STATE: what the terminal should show.  Also
   scrolls the frame so the cursor is visible.  render-screen draws
   the same thing."
  (let* ([help-view (editor-help state)]
         [cbuf (if help-view (car help-view) (editor-cbuf state))]
         [frame (if help-view (cdr help-view) (editor-frame state))]
         [height (editor-height state)]
         [screen (make-screen (editor-width state) height)])
    (frame-update-frame cbuf frame)
    ;; Text area, with the text's attributes
    (let loop ([lines (frame-render-frame-with-sgr cbuf frame #:region (selection cbuf))]
               [row 0])
      (when (and (pair? lines) (< row (min height (frame-height frame))))
        (screen-put-string! screen row 0 (car (car lines)) (cdr (car lines)))
        (loop (cdr lines) (+ row 1))))
    (when (> height reserved-rows)
      (screen-put-string! screen (- height 3) 0 (status-row state) reverse-video)
      (screen-put-string! screen (- height 2) 0 (help-row state 1))
      (screen-put-string! screen (- height 1) 0 (help-row state 2)))
    ;; Cursor: in the prompt if one is open, else in the text
    (if (and (editor-prompt state) (> height reserved-rows))
        (screen-set-cursor! screen (- height 3) (- (prompt-cursor-column state) 1))
        (let ([pos (and (not help-view) (frame-get-cursor-position cbuf frame))])
          (if pos
              (screen-set-cursor! screen (cdr pos) (car pos))
              (screen-set-cursor! screen 0 0 #f))))
    screen))

(define (render-screen state)
  "Return the ANSI output that redraws the whole screen for STATE.
   Also scrolls the frame so the cursor is visible.  (The editor itself
   sends much less: see draw.)"
  (let* ([help-view (editor-help state)]
         [cbuf (if help-view (car help-view) (editor-cbuf state))]
         [frame (if help-view (cdr help-view) (editor-frame state))]
         [height (editor-height state)]
         [text-rows (frame-height frame)]
         [prompt (editor-prompt state)])
    (frame-update-frame cbuf frame)
    (with-output-to-string
      (lambda ()
        (terminal-hide-cursor)             ; while drawing
        ;; Text area, with the text's attributes
        (let loop ([lines (frame-render-frame-with-sgr cbuf frame #:region (selection cbuf))]
                   [row 1])
          (when (and (pair? lines) (<= row text-rows))
            (terminal-cursor-position row 1)
            (display (sgr-render-text (car (car lines)) (cdr (car lines))))
            (terminal-clear-to-eol)
            (loop (cdr lines) (+ row 1))))
        (when (> height reserved-rows)
          ;; Status line or prompt, in reverse video
          (terminal-cursor-position (- height 2) 1)
          (display (sgr->ansi-sequence reverse-video))
          (display (status-row state))
          (terminal-reset-attributes)
          (terminal-cursor-position (- height 1) 1)
          (display (help-row state 1))
          (terminal-cursor-position height 1)
          (display (help-row state 2)))
        ;; Cursor: in the prompt if one is open, else in the text
        (if (and prompt (> height reserved-rows))
            (begin
              (terminal-cursor-position (- height 2) (prompt-cursor-column state))
              (terminal-show-cursor))
            (let ([pos (and (not help-view) (frame-get-cursor-position cbuf frame))])
              (when pos
                (terminal-cursor-position (+ (cdr pos) 1) (+ (car pos) 1))
                (terminal-show-cursor))))))))

;;; =================================================================
;;; MAIN PROGRAM
;;; =================================================================

(define (draw state)
  "Bring the terminal up to date with STATE.  Only what turns the
   screen last drawn into the new one is sent: a fraction of a full
   redraw, which matters on a slow line.  Everything is redrawn the
   first time, and after redraw-screen (the redraw command, ^L)."
  (show-screen (editor-screen state)))

(define (check-size! state)
  "Re-read the terminal size; return #t if it changed."
  (let ([size (terminal-get-size)])
    (and (not (and (= (car size) (editor-width state))
                   (= (cdr size) (editor-height state))))
         (begin (editor-resize! state (car size) (cdr size)) #t))))

(define (wait-for-key port timeout-us)
  "Return #t once a key is waiting on PORT, or #f after TIMEOUT-US
   microseconds.  (Guile defers signal handlers while blocked in
   read-char, so waiting here is what lets a resize redraw promptly.)"
  (or (char-ready? port)
      (catch 'system-error
        (lambda ()
          (pair? (car (select (list port) '() '() 0 timeout-us))))
        (lambda _ #f))))                 ; EINTR: let the caller look again

(define (main-loop state)
  ;; The signal handlers only set flags; the loop notices them between
  ;; waits.  SIGHUP (the terminal went away) and SIGTERM end the editor
  ;; as the end of input does, keeping any unsaved changes.
  (let ([old-handlers (map (lambda (sig) (cons sig (sigaction sig)))
                           (list SIGWINCH SIGHUP SIGTERM))]
        [resized? #f]
        [stop? #f]
        [port (current-input-port)])
    (dynamic-wind
      (lambda ()
        (sigaction SIGWINCH (lambda (sig) (set! resized? #t)))
        (sigaction SIGHUP (lambda (sig) (set! stop? #t)))
        (sigaction SIGTERM (lambda (sig) (set! stop? #t))))
      (lambda ()
        (redraw-screen)                 ; nothing of ours is on it yet
        (draw state)
        (let loop ()
          (when stop?
            (handle-key state (make-key #:symbol 'eof)))
          (unless (editor-quit? state)
            (when resized?
              (set! resized? #f)
              (when (check-size! state)
                (redraw-screen)         ; the terminal's contents moved
                (draw state)))
            (when (wait-for-key port 250000)
              (let ([key (terminal-read-key)])
                ;; A message is shown until the next key press.
                (set-editor-status-message! state "")
                (handle-key state key)
                ;; Skip redrawing while more input is queued (e.g. a paste).
                (unless (and (not (editor-quit? state)) (char-ready? port))
                  (draw state))))
            (loop))))
      (lambda ()
        (for-each (lambda (old) (sigaction (car old) (cadr old) (cddr old)))
                  old-handlers)))))

(define (usage port program)
  (format port "Usage: ~a [FILE]~%~%" program)
  (format port "Edit FILE (a new file if it does not exist) in the terminal.~%~%")
  (format port "  -h, --help     show this help and exit~%")
  (format port "  -V, --version  show the version and exit~%~%")
  (format port "In the editor, ^G shows the keys and A-x runs a command by name.~%"))

(define (error-message key args)
  "A one-line description of an error thrown as (KEY . ARGS)"
  (if (eq? key 'system-error)
      (strerror (system-error-errno (cons key args)))
      (error-text key args)))

(define (editor-main args)
  "Program entry point.  ARGS is the command line, program name first."
  (setlocale LC_ALL "")
  (let ([program (if (pair? args) (basename (car args)) "gano")]
        [files (if (pair? args) (cdr args) '())])
    ;; "--" ends the options, so "gano -- -file" edits "-file"
    (define options? (not (and (pair? files) (equal? (car files) "--"))))
    (define (option? arg) (and options? (> (string-length arg) 1) (string-prefix? "-" arg)))
    (unless options? (set! files (cdr files)))
    (cond
     [(and options? (pair? files) (member (car files) '("-h" "--help")))
      (usage (current-output-port) program)
      (exit 0)]
     [(and options? (pair? files) (member (car files) '("-V" "--version")))
      (format #t "gano ~a~%" gano-version)
      (exit 0)]
     [(and (pair? files) (option? (car files)))
      (format (current-error-port) "~a: unknown option ~a~%" program (car files))
      (usage (current-error-port) program)
      (exit 1)]
     [(> (length files) 1)
      (usage (current-error-port) program)
      (exit 1)])
    (let*-values ([(filename) (and (pair? files) (car files))]
                  [(cbuf valid-utf-8?)
                   (catch #t
                     (lambda () (read-buffer filename))
                     (lambda (key . args)
                       (format (current-error-port) "~a: ~a: ~a~%"
                               program filename (error-message key args))
                       (exit 1)))]
                  [(tty?) (or (isatty? (current-input-port))
                              (begin
                                (format (current-error-port)
                                        "~a: standard input is not a terminal~%" program)
                                (exit 1)))]
                  [(size) (terminal-get-size)]
                  [(state) (make-editor-state #:filename filename #:cbuf cbuf
                                              #:width (car size) #:height (cdr size)
                                              #:valid-utf-8? valid-utf-8?)])
      (set-port-encoding! (current-input-port) "UTF-8")
      (set-port-encoding! (current-output-port) "UTF-8")
      (set-editor-status-message!
       state (cond
              [(not filename) "New buffer"]
              [(file-exists? filename)
               (let ([n (cbuf-line-count cbuf)])
                 (format #f "Read ~d line~a~a" n (if (= n 1) "" "s")
                         (if valid-utf-8? ""
                             " (not valid UTF-8: bad bytes shown as \ufffd)")))]
              [else "New file"]))
      ;; An error inside the loop is caught and reported only after the
      ;; terminal is back to normal; otherwise the message would be
      ;; printed onto the alternate screen in raw mode and lost.
      (let ([failure #f])
        (call-with-raw-terminal
         (lambda ()
           (dynamic-wind
             (lambda ()
               (terminal-alternate-screen-enter)
               (terminal-clear-screen)
               (force-output))
             (lambda ()
               (catch #t
                 (lambda () (main-loop state))
                 (lambda (key . args) (set! failure (cons key args)))))
             (lambda ()
               (terminal-reset-attributes)
               (terminal-show-cursor)
               (terminal-alternate-screen-exit)
               (force-output)))))
        (when failure
          (format (current-error-port) "~a: internal error: ~s~%" program failure)
          ;; Like nano, keep the user's work in FILE.save.
          (unless (editor-emergency-file state)
            (emergency-save! state)))
        (match (editor-emergency-file state)
          [#f #f]
          ['failed
           (format (current-error-port) "~a: could not write unsaved changes; they are lost~%"
                   program)]
          [backup
           (format (current-error-port) "~a: unsaved changes written to ~a~%" program backup)])
        (when failure (exit 1))))))
