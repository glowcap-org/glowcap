#lang racket/base

(require "protocol-gen.rkt")
(provide valid-member-name? flattened)

(define (control-or-direction? c)
  (define scalar (char->integer c))
  (or (<= 0 scalar #x1f)
      (<= #x7f scalar #x9f)
      (memv scalar '(#x61c #x200e #x200f))
      (<= #x2028 scalar #x202e)
      (<= #x2066 scalar #x2069)))

;; `text` on one line that a terminal shows and never obeys: each control or
;; direction character another member sent becomes a space.
(define (flattened text)
  (list->string (for/list ([c (in-string text)]) (if (control-or-direction? c) #\space c))))

(define (valid-member-name? name)
  (and (string? name)
       (not (string=? name ""))
       (not (member (string-downcase name) RESERVED-MEMBER-NAMES))
       (<= (for/sum ([c (in-string name)])
             (if (> (char->integer c) #xffff) 2 1))
           MAX-MEMBER-NAME-UTF16)
       (for/and ([c (in-string name)])
         (not (control-or-direction? c)))))
