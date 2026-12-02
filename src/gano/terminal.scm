;;;; terminal.scm --- ANSI terminal control and key input -*- coding: utf-8 -*-

;;;;	Copyright (C) 2025,2026 Michael L. Gran <spk121@yahoo.com>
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
;;; ANSI terminal control and input handling
;;;
;;; ANSI Terminal Interface
;;;
;;; This module provides terminal control using ANSI escape sequences
;;; and integrates with the gano keys module for input handling.
;;;
;;; Features:
;;; - Raw mode terminal setup/cleanup
;;; - ANSI escape sequence generation
;;; - Terminal input parsing to key objects
;;; - Screen management (cursor, clearing, colors)
;;; - Terminal size detection
;;;
;;; Design Philosophy:
;;; - Minimal but sufficient ANSI support
;;; - Integration with existing frame/buffer system
;;; - Clean separation between input parsing and terminal control
;;;
;;; Code:

(define-module (gano terminal)
  #:use-module (gano char)
  #:use-module (gano keys)          ; Key representation
  #:use-module (srfi srfi-1)        ; List utilities
  #:use-module (srfi srfi-9)        ; Record types
  #:use-module (srfi srfi-11)       ; let-values
  #:use-module (ice-9 format)       ; Format function
  #:use-module (ice-9 rdelim)       ; Line reading
  #:use-module (ice-9 binary-ports) ; Binary I/O
  #:use-module (ice-9 regex)
  #:use-module (ice-9 popen)        ; stty
  #:use-module (ice-9 match)
  #:export (
    ;; Terminal setup/cleanup
    terminal-raw-mode-enter
    terminal-raw-mode-exit
    terminal-save-state
    terminal-restore-state
    call-with-raw-terminal
    
    ;; Screen control
    terminal-clear-screen
    terminal-clear-to-eol
    terminal-clear-to-eos
    terminal-cursor-home
    terminal-cursor-position
    terminal-cursor-up
    terminal-cursor-down
    terminal-cursor-left
    terminal-cursor-right
    terminal-show-cursor
    terminal-hide-cursor
    terminal-write-screen-control
    
    ;; Alternate screen
    terminal-alternate-screen-enter
    terminal-alternate-screen-exit
    
    ;; Terminal info
    terminal-get-size
    terminal-get-cursor-position
    
    ;; Input handling
    terminal-read-key
    terminal-key-available?
    terminal-read-input-sequence
    
    ;; Colors and attributes
    terminal-set-foreground
    terminal-set-background
    terminal-reset-attributes
    terminal-bold
    terminal-dim
    terminal-italic
    terminal-underline
    
    ;; High-level interface
    terminal-init
    terminal-cleanup
    terminal-refresh))

;;; =================================================================
;;; TERMINAL STATE MANAGEMENT
;;; =================================================================

(define *terminal-saved-state* #f)
(define *terminal-raw-mode?* #f)

(define (stty-output . args)
  "Run stty with ARGS on the controlling terminal (our stdin) and return
   its first line of output, or #f if it failed."
  (catch #t
    (lambda ()
      ;; ARGS are fixed option strings from this module, never user input.
      (let* ([port (open-input-pipe
                    (string-append "stty " (string-join args " ") " 2>/dev/null"))]
             [line (read-line port)]
             [status (close-pipe port)])
        (and (zero? (status:exit-val status))
             (string? line)
             line)))
    (lambda _ #f)))

(define (terminal-save-state)
  "Save current terminal state (in memory, as printed by stty -g)"
  (set! *terminal-saved-state* (stty-output "-g")))

(define (terminal-restore-state)
  "Restore saved terminal state"
  (when *terminal-saved-state*
    (system* "stty" *terminal-saved-state*)
    (set! *terminal-saved-state* #f))
  (set! *terminal-raw-mode?* #f))

(define (terminal-raw-mode-enter)
  "Enter raw mode for character-by-character input"
  (unless *terminal-raw-mode?*
    (terminal-save-state)
    ;; Disable canonical mode, echo, signals and flow control (so that
    ;; ^C, ^Q, ^S, ^Z reach the editor as keys)
    (system* "stty" "raw" "-echo" "-isig" "-ixon")
    (set! *terminal-raw-mode?* #t)))

(define (terminal-raw-mode-exit)
  "Exit raw mode"
  (when *terminal-raw-mode?*
    (terminal-restore-state)))

(define (call-with-raw-terminal proc)
  "Execute proc with terminal in raw mode, ensuring cleanup"
  (dynamic-wind
    terminal-raw-mode-enter
    proc
    terminal-raw-mode-exit))

;;; =================================================================
;;; ANSI ESCAPE SEQUENCES
;;; =================================================================

(define (ansi-escape seq)
  "Generate ANSI escape sequence"
  (string-append "\x1b[" seq))

(define (ansi-csi . args)
  "Generate CSI (Control Sequence Introducer) sequence"
  (ansi-escape (apply format #f args)))

(define (terminal-write-screen-control op port)
  "Write screen control operation OP to PORT using compact ANSI sequences."
  (define (csi n final)
    (display "\x1b[" port)
    (unless (= n 1) (display n port))
    (display final port))
  (match op
    [('cr) (write-char #\return port)]
    [('lf) (write-char #\newline port)]
    [('bs) (write-char #\backspace port)]
    [('rep n) (csi n "b")]
    [('cuu n) (csi n "A")]
    [('cud n) (csi n "B")]
    [('cuf n) (csi n "C")]
    [('cub n) (csi n "D")]
    [('cha n) (csi n "G")]
    [('vpa n) (csi n "d")]
    [('ech n) (csi n "X")]
    [('ich n) (csi n "@")]
    [('dch n) (csi n "P")]
    [('il n) (csi n "L")]
    [('dl n) (csi n "M")]
    [('su n) (csi n "S")]
    [('sd n) (csi n "T")]
    [('cup row col)
     (display "\x1b[" port)
     (when (or (> row 1) (> col 1)) (display row port))
     (when (> col 1) (display ";" port) (display col port))
     (display "H" port)]
    [('el) (display "\x1b[K" port)]
    [('ed 2) (display "\x1b[2J" port)]
    [('stbm) (display "\x1b[r" port)]
    [('stbm top bottom)
     (display "\x1b[" port) (display top port)
     (display ";" port) (display bottom port)
     (display "r" port)]
    [('cursor-show) (display "\x1b[?25h" port)]
    [('cursor-hide) (display "\x1b[?25l" port)]
    [_ (error "screen: unknown operation" op)]))

;;; Screen control
(define (terminal-clear-screen)
  "Clear entire screen"
  (display (ansi-escape "2J"))
  (terminal-cursor-home))

(define (terminal-clear-to-eol)
  "Clear from cursor to end of line"
  (display (ansi-escape "K")))

(define (terminal-clear-to-eos)
  "Clear from cursor to end of screen"
  (display (ansi-escape "J")))

(define (terminal-cursor-home)
  "Move cursor to home position (1,1)"
  (display (ansi-escape "H")))

(define (terminal-cursor-position row col)
  "Move cursor to ROW, COL (1-based)"
  (unless (and (exact-integer? row) (exact-integer? col) (>= row 1) (>= col 1))
    (error "terminal-cursor-position: row and column must be integers >= 1" row col))
  (display (ansi-csi "~d;~dH" row col)))

(define (terminal-cursor-up n)
  "Move cursor up N lines"
  (when (> n 0)
    (display (ansi-csi "~dA" n))))

(define (terminal-cursor-down n)
  "Move cursor down N lines" 
  (when (> n 0)
    (display (ansi-csi "~dB" n))))

(define (terminal-cursor-left n)
  "Move cursor left N columns"
  (when (> n 0)
    (display (ansi-csi "~dD" n))))

(define (terminal-cursor-right n)
  "Move cursor right N columns"
  (when (> n 0)
    (display (ansi-csi "~dC" n))))

(define (terminal-show-cursor)
  "Show cursor"
  (display (ansi-escape "?25h")))

(define (terminal-hide-cursor)
  "Hide cursor"
  (display (ansi-escape "?25l")))

;;; Alternate screen buffer
(define (terminal-alternate-screen-enter)
  "Enter alternate screen buffer"
  (display (ansi-escape "?1049h")))

(define (terminal-alternate-screen-exit)
  "Exit alternate screen buffer"
  (display (ansi-escape "?1049l")))

;;; =================================================================
;;; TERMINAL INFORMATION
;;; =================================================================

(define (terminal-get-size)
  "Get terminal size as (width . height).
   Asks stty first, then the COLUMNS/LINES environment variables, and
   falls back to 80x24."
  (define (env-number name)
    (let ([v (getenv name)])
      (and v (let ([n (string->number v)]) (and n (> n 0) n)))))
  (let* ([size (stty-output "size")]
         [fields (and size (map string->number (string-tokenize size)))])
    (if (and fields (= (length fields) 2) (every number? fields)
             (> (car fields) 0) (> (cadr fields) 0))
        (cons (cadr fields) (car fields))      ; stty prints "rows cols"
        (cons (or (env-number "COLUMNS") 80)
              (or (env-number "LINES") 24)))))
  ;; (let ([old-pos (terminal-get-cursor-position)])
  ;;   (display (ansi-csi "999;999H"))  ; Move to large position
  ;;   (let ([max-pos (terminal-get-cursor-position)])
  ;;     (terminal-cursor-position (car old-pos) (cdr old-pos))  ; Restore position
  ;;     max-pos)))

(define (terminal-get-cursor-position)
  "Get current cursor position as (row . col)"
  (display (ansi-escape "6n"))  ; Device Status Report
  (flush-all-ports)
  
  ;; Read the reply, ESC [ row ; col R, and nothing after it
  (let* ([response (let loop ([chars '()])
                     (let ([ch (read-char-within 200)])
                       (cond
                        [(not ch) (list->string (reverse chars))]
                        [(char=? ch #\R) (list->string (reverse (cons ch chars)))]
                        [else (loop (cons ch chars))])))]
         [match (string-match "\\[([0-9]+);([0-9]+)R" response)])
    (if match
        (cons (string->number (match:substring match 1))
              (string->number (match:substring match 2)))
        (cons 1 1))))  ; Default if parsing fails

;;; =================================================================
;;; COLOR AND ATTRIBUTES
;;; =================================================================

(define (terminal-set-foreground color)
  "Set foreground color (0-255 for 256-color mode)"
  (cond
   [(and (integer? color) (<= 0 color 7))
    ;; Standard colors
    (display (ansi-csi "~dm" (+ 30 color)))]
   [(and (integer? color) (<= 8 color 15))
    ;; Bright colors
    (display (ansi-csi "~dm" (+ 82 color)))]
   [(and (integer? color) (<= 0 color 255))
    ;; 256-color mode
    (display (ansi-csi "38;5;~dm" color))]
   [else
    (error "Invalid color" color)]))

(define (terminal-set-background color)
  "Set background color (0-255 for 256-color mode)"
  (cond
   [(and (integer? color) (<= 0 color 7))
    ;; Standard colors
    (display (ansi-csi "~dm" (+ 40 color)))]
   [(and (integer? color) (<= 8 color 15))
    ;; Bright colors
    (display (ansi-csi "~dm" (+ 92 color)))]
   [(and (integer? color) (<= 0 color 255))
    ;; 256-color mode
    (display (ansi-csi "48;5;~dm" color))]
   [else
    (error "Invalid color" color)]))

(define (terminal-reset-attributes)
  "Reset all attributes to default"
  (display (ansi-escape "0m")))

(define (terminal-bold)
  "Enable bold text"
  (display (ansi-escape "1m")))

(define (terminal-dim)
  "Enable dim text"
  (display (ansi-escape "2m")))

(define (terminal-italic)
  "Enable italic text"
  (display (ansi-escape "3m")))

(define (terminal-underline)
  "Enable underlined text"
  (display (ansi-escape "4m")))

;;; =================================================================
;;; INPUT HANDLING
;;; =================================================================

(define (terminal-key-available?)
  "Check if input is available without blocking"
  ;; Simple implementation - could be improved with select() or poll()
  (char-ready?))

(define (terminal-read-input-sequence)
  "Read the characters that are arriving now: stop at end of input or
   after 10ms with nothing new."
  (let loop ([chars '()])
    (let ([ch (read-char-within 10)])
      (if ch
          (loop (cons ch chars))
          (list->string (reverse chars))))))

(define* (read-char-within ms)
  "Read a character if one arrives within MS milliseconds, else #f."
  (let loop ([ms ms])
    (cond
     [(char-ready?) (let ([ch (read-char)]) (if (eof-object? ch) #f ch))]
     [(<= ms 0) #f]
     [else (usleep 1000) (loop (- ms 1))])))

;;; Key decoding, for the sequences xterm and its relatives (VTE,
;;; rxvt, the Linux console, tmux, screen) send:
;;;
;;;   ESC [ A..D / H / F           arrows, Home, End    (normal cursor mode)
;;;   ESC O A..D / H / F           the same             (application mode)
;;;   ESC [ 1;m A                  ...with modifiers m (see below)
;;;   ESC [ n ~  / ESC [ n;m ~     Home 1 7, Insert 2, Delete 3, End 4 8,
;;;                                PgUp 5, PgDn 6, F1-F5 11-15, F6-F10
;;;                                17-21, F11 23, F12 24
;;;   ESC O P..S / ESC [ 1;m P..S  F1-F4
;;;   ESC [ [ A..E                 F1-F5 (Linux console)
;;;   ESC [ Z                      Shift+Tab
;;;   ESC O M                      keypad Enter
;;;   ESC x                        Alt+x (also Alt+Ctrl+x, Alt+Backspace)
;;;
;;; A modifier parameter m encodes m-1 as bits: 1 Shift, 2 Alt, 4 Ctrl,
;;; 8 Meta (reported as Alt).  A lone ESC is the Escape key.  Anything
;;; else is read up to its final byte and reported as the symbol 'unknown,
;;; so the following key is not garbled.

;; Milliseconds to wait for the character after an ESC (or ESC [, ESC O)
;; before taking it as the Escape key (or Alt+[, Alt+O).  Too short, and
;; a key split by a slow connection becomes Escape and typed text; too
;; long, and the Escape key is slow.  (vim waits 100, tmux 500.)
(define escape-timeout-ms 150)

;; Milliseconds to wait for the rest of a sequence once it has plainly
;; begun (ESC [ and another character): it is no longer ambiguous, and
;; a slow connection can split it, so wait long rather than type the
;; rest of it into the text.
(define sequence-timeout-ms 1000)

(define (terminal-read-key)
  "Read one key from the current input port and return a key object.
   Returns a key with symbol 'eof if the input is closed."
  (let ([ch (read-char)])
    (cond
     [(eof-object? ch) (make-key #:symbol 'eof)]
     [(char=? ch #\escape) (parse-escape-sequence)]
     [(or (< (char->integer ch) 32) (= (char->integer ch) 127))
      (parse-control-character ch)]
     [else (make-key #:char ch)])))

(define (with-alt key)
  "KEY with the Alt modifier added"
  (make-key #:char (key-char key) #:symbol (and (not (key-char key)) (key-symbol key))
            #:ctrl? (key-ctrl? key) #:alt? #t #:shift? (key-shift? key)))

(define (parse-escape-sequence)
  "Parse what follows an ESC"
  (let ([next (read-char-within escape-timeout-ms)])
    (cond
     [(not next) (make-key #:symbol 'escape)]
     [(char=? next #\[) (parse-csi-sequence)]
     [(char=? next #\O) (parse-ss3-sequence)]
     [(char=? next #\escape) (parse-escape-escape)]
     [(or (< (char->integer next) 32) (= (char->integer next) 127))
      (with-alt (parse-control-character next))]
     [else (make-key #:char next #:alt? #t)])))

(define (parse-escape-escape)
  "Parse what follows ESC ESC.  Terminals that send Alt as an ESC prefix
   (rxvt, and others with Alt sending Escape) send Alt and a special key
   as ESC and the key's own sequence: ESC ESC [ A is Alt+Up.  ESC ESC
   alone, or before anything else, is Alt+Escape (what follows it is
   left to be read as the next key)."
  (let ([alt-escape (make-key #:symbol 'escape #:alt? #t)]
        [next (read-char-within escape-timeout-ms)])
    (define (sequence parse lone)
      ;; PARSE gives LONE (Alt+[ or Alt+O) when nothing followed
      (let ([key (parse)])
        (cond
         [(key-equivalent? key lone) (unread-char (key-char lone)) alt-escape]
         [(eq? (key-symbol key) 'unknown) key]
         [else (with-alt key)])))
    (cond
     [(not next) alt-escape]
     [(char=? next #\[) (sequence parse-csi-sequence (make-key #:char #\[ #:alt? #t))]
     [(char=? next #\O) (sequence parse-ss3-sequence (make-key #:char #\O #:alt? #t))]
     [else (unread-char next) alt-escape])))

(define (modified-key symbol modifier)
  "Key for SYMBOL with an xterm MODIFIER parameter (#f or 1 = none)"
  (let ([bits (if (and modifier (>= modifier 1)) (- modifier 1) 0)])
    (make-key #:symbol symbol
              #:shift? (logbit? 0 bits)
              #:alt? (or (logbit? 1 bits) (logbit? 3 bits))
              #:ctrl? (logbit? 2 bits))))

(define (tilde-key code)
  "The key a ESC [ CODE ~ sequence stands for, or #f"
  (case code
    [(1 7) 'home] [(2) 'insert] [(3) 'delete] [(4 8) 'end]
    [(5) 'page-up] [(6) 'page-down]
    [(11) 'f1] [(12) 'f2] [(13) 'f3] [(14) 'f4] [(15) 'f5]
    [(17) 'f6] [(18) 'f7] [(19) 'f8] [(20) 'f9] [(21) 'f10]
    [(23) 'f11] [(24) 'f12]
    [else #f]))

(define (letter-key ch)
  "The key a final letter of a cursor or SS3 sequence stands for, or #f.
   E is the keypad's centre key (terminfo kbeg), taken as keypad 5."
  (case ch
    [(#\A) 'up] [(#\B) 'down] [(#\C) 'right] [(#\D) 'left]
    [(#\H) 'home] [(#\F) 'end] [(#\E) 'keypad-5]
    [(#\P) 'f1] [(#\Q) 'f2] [(#\R) 'f3] [(#\S) 'f4]
    [else #f]))

(define (keypad-key ch)
  "The keypad key ESC O CH stands for (xterm's application keypad: terminfo
   ka1 ESC O w, ka3 ESC O y, kb2 ESC O u, kc1 ESC O q, kc3 ESC O s, and
   the rest of the digits and operators), or #f"
  (case ch
    [(#\p) 'keypad-0] [(#\q) 'keypad-1] [(#\r) 'keypad-2] [(#\s) 'keypad-3]
    [(#\t) 'keypad-4] [(#\u) 'keypad-5] [(#\v) 'keypad-6] [(#\w) 'keypad-7]
    [(#\x) 'keypad-8] [(#\y) 'keypad-9]
    [(#\j) 'keypad-multiply] [(#\k) 'keypad-plus] [(#\m) 'keypad-minus]
    [(#\n) 'keypad-period] [(#\o) 'keypad-divide]
    [else #f]))

;; The input is taken to be a key whenever it has the form of one of
;; xterm's key strings (terminfo): this program does not query the
;; terminal, so no reply is expected that could look like a key.  So the
;; parameters must be those of a key: none, or 1 and a modifier for a
;; final letter (a cursor position report, ESC [ 3 ; 1 R, is no F3);
;; a key number and at most a modifier for ~.
(define (letter-key-params? params)
  (or (equal? params '(#f))
      (and (= (length params) 2) (eqv? (car params) 1) (exact-integer? (cadr params)))))

(define (tilde-key-params? params)
  (and (<= 1 (length params) 2) (every (lambda (p) (exact-integer? p)) params)))

(define (parse-csi-sequence)
  "Parse what follows ESC [.  Reads parameter bytes up to and including
   the final byte (@ to ~), so keys typed straight after the sequence are
   left unread."
  (let ([first (read-char-within escape-timeout-ms)])
    (cond
     ;; Nothing followed: it was Alt+[
     [(not first) (make-key #:char #\[ #:alt? #t)]
     ;; Linux console F1-F5: ESC [ [ A..E
     [(char=? first #\[)
      (let ([ch (read-char-within sequence-timeout-ms)])
        (case ch
          [(#\A) (make-key #:symbol 'f1)] [(#\B) (make-key #:symbol 'f2)]
          [(#\C) (make-key #:symbol 'f3)] [(#\D) (make-key #:symbol 'f4)]
          [(#\E) (make-key #:symbol 'f5)]
          [else (make-key #:symbol 'unknown)]))]
     [else
      (let* ([body (let loop ([chars (list first)] [ch first])
                     (if (and ch (char<=? #\@ ch #\~))
                         (list->string (reverse chars))
                         (let ([next (read-char-within sequence-timeout-ms)])
                           (if next
                               (loop (cons next chars) next)
                               (list->string (reverse chars))))))]
             [final (string-ref body (- (string-length body) 1))]
             [params (map string->number
                          (string-split (substring body 0 (- (string-length body) 1)) #\;))]
             [param (lambda (n) (and (> (length params) n) (list-ref params n)))])
        (cond
         [(not (char<=? #\@ final #\~)) (make-key #:symbol 'unknown)]  ; timed out
         [(and (char=? final #\Z) (equal? params '(#f))) (make-key #:symbol 'tab #:shift? #t)]
         [(and (char=? final #\~) (tilde-key-params? params) (tilde-key (param 0)))
          => (lambda (symbol) (modified-key symbol (param 1)))]
         [(and (letter-key final) (letter-key-params? params))
          (modified-key (letter-key final) (param 1))]
         [else (make-key #:symbol 'unknown)]))])))

(define (parse-ss3-sequence)
  "Parse what follows ESC O"
  (let ([ch (read-char-within escape-timeout-ms)])
    (cond
     [(not ch) (make-key #:char #\O #:alt? #t)]      ; it was Alt+O
     [(char=? ch #\M) (make-key #:symbol 'enter)]    ; keypad Enter
     [(letter-key ch) => (lambda (symbol) (make-key #:symbol symbol))]
     [(keypad-key ch) => (lambda (symbol) (make-key #:symbol symbol))]
     [else (make-key #:symbol 'unknown)])))

(define (parse-control-character ch)
  "Key for a control character (code below 32, or DEL)"
  (let ([code (char->integer ch)])
    (cond
     [(= code 9) (make-key #:symbol 'tab)]
     [(= code 13)
      ;; A terminal in newline mode sends Return as CR LF, and pasted
      ;; text can have CR LF line endings: an LF already waiting right
      ;; after a CR is part of the same Enter.
      (when (and (char-ready?) (eqv? (peek-char) #\newline))
        (read-char))
      (make-key #:symbol 'enter)]
     [(= code 10) (make-key #:symbol 'enter)]
     [(or (= code 8) (= code 127)) (make-key #:symbol 'backspace)]
     [(= code 27) (make-key #:symbol 'escape)]
     ;; ^A .. ^Z
     [(<= 1 code 26) (make-key #:char (integer->char (+ code 96)) #:ctrl? #t)]
     ;; ^@ (Ctrl+Space) and ^\ ^] ^^ ^_
     [else (make-key #:char (integer->char (+ code 64)) #:ctrl? #t)])))

;;; =================================================================
;;; HIGH-LEVEL INTERFACE
;;; =================================================================

(define (terminal-init)
  "Initialize terminal for editor use"
  (terminal-raw-mode-enter)
  (terminal-alternate-screen-enter)
  (terminal-hide-cursor)
  (terminal-clear-screen))

(define (terminal-cleanup)
  "Clean up terminal state"
  (terminal-show-cursor)
  (terminal-reset-attributes)
  (terminal-alternate-screen-exit)
  (terminal-raw-mode-exit))

(define (terminal-refresh)
  "Refresh terminal display"
  (flush-all-ports))

;;; =================================================================
;;; UTILITY FUNCTIONS
;;; =================================================================

(define (terminal-write-at row col text)
  "Write text at specific position"
  (terminal-cursor-position row col)
  (display text))

(define (terminal-fill-line row char)
  "Fill entire line with character"
  (let* ([size (terminal-get-size)]
         [width (car size)])
    (terminal-cursor-position row 1)
    (display (make-string width char))))

(define (terminal-center-text row text)
  "Center text on specified row"
  (let* ([size (terminal-get-size)]
         [width (car size)]
         [text-len (string-length text)]
         [start-col (max 1 (quotient (- width text-len) 2))])
    (terminal-write-at row start-col text)))

;;; =================================================================
;;; DEBUGGING AND TESTING
;;; =================================================================

(define (terminal-test-keys)
  "Test key input parsing"
  (format #t "Key input test - press keys (Ctrl+C to exit):~%")
  (call-with-raw-terminal
   (lambda ()
     (let loop ()
       (when (terminal-key-available?)
         (let ([key (terminal-read-key)])
           (format #t "Key: ~a (~a)~%" 
                  (key->string key) 
                  (describe-key key))
           (unless (and (key-ctrl? key) (char=? (key-char key) #\c))
             (loop))))))))

(define (terminal-test-display)
  "Test terminal display capabilities"
  (call-with-raw-terminal
   (lambda ()
     (terminal-clear-screen)
     
     ;; Test colors
     (terminal-cursor-position 1 1)
     (display "Color test: ")
     (let loop ([i 0])
       (when (< i 8)
         (terminal-set-background i)
         (display "  ")
         (terminal-reset-attributes)
         (loop (+ i 1))))
     
     ;; Test text attributes
     (terminal-cursor-position 3 1)
     (display "Normal text ")
     (terminal-bold)
     (display "Bold text ")
     (terminal-reset-attributes)
     (terminal-italic)
     (display "Italic text ")
     (terminal-reset-attributes)
     (terminal-underline)
     (display "Underlined text")
     (terminal-reset-attributes)
     
     ;; Test positioning
     (terminal-center-text 10 "Centered text")
     (terminal-cursor-position 20 1)
     (display "Press any key to exit...")
     (terminal-refresh)
     (terminal-read-key))))
     
