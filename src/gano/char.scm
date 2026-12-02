;;;; char.scm --- predicates on single characters         -*- coding: utf-8 -*-

;;;;	Copyright (C) 2011,2025,2026 Michael L. Gran <spk121@yahoo.com>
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
;;; Predicates on single characters: Latin-1, C0 and other control
;;; characters, blanks, combining marks, graphic characters and base
;;; characters (those that are not combining marks).
;;;
;;; Code:

(define-module (gano char)
  #:use-module (gano wcwidth)
  #:export (char-latin1?
	    char-C0-control?
	    char-control?
	    char-blank?
	    char-combining-mark?
	    char-graphic?
	    char-base?))

(define (char-latin1? c)
  "Return #t if C is one of the first 256 codepoints"
  (< (char->integer c) 256))

(define (char-C0-control? c)
  "Return #f if C is one of the C0 control characters, which
have codepoints 0 through 31"
  (< (char->integer c) 32))

(define (char-control? c)
  "Return #t if this is an ISO control character."
  (char-set-contains? char-set:iso-control c))

(define (char-blank? c)
  "Return #t if this a horizontal whitespace character, like space or
tab."
  (char-set-contains? char-set:blank c))

(define (char-combining-mark? c)
  "Return #t if this is a combining mark, like an accent"
  (member (char-general-category c) '(Mn Mc Me)))

(define (char-graphic? c)
  "Return #t if this is a graphic character."
  (char-set-contains? char-set:graphic c))

(define (char-base? c)
  "Return #t if this is a character than can be the base for a
combining mark, like an accent."
  (member (char-general-category c)
	  '(Lu Ll Lt Lm Lo		; Letters
               Nd Nl No			; Numbers
               Pc Pd Ps Pe Pi Pf Po	; Punctuation
               Sm Sc Sk So)))		; Symbols
