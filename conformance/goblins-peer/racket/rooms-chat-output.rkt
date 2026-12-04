#lang racket/base

(require racket/match racket/sequence racket/string
         (only-in "../../../apps/rooms/clients/racket/protocol-gen.rkt" MAX-ROOM-OFFLINE)
         "../../../apps/rooms/clients/racket/member-name.rkt")
(provide print-line)

(define (roster-name name)
  (if (for/or ([c (in-string name)]) (or (char-whitespace? c) (memv c '(#\, #\" #\\))))
      (format "~s" name)
      name))

(define (offline-names presence)
  (match presence
    [(cons "offline" names)
     (if (and (list? names) (<= (length names) MAX-ROOM-OFFLINE) (andmap valid-member-name? names))
         names
         '())]
    [_ '()]))

;; A terminal has no member list, so show the retained offline names when the
;; room supplies them without narration. Other textless state stays off the log.
(define (print-line from text presence)
  (match (list from text presence)
    [(list _ _ (cons "typing" _)) (void)]
    [(list "room" "" _)
     (for ([row (in-slice 32 (in-list (offline-names presence)))])
       (printf "* Offline: ~a\n" (string-join (map roster-name row) ", ")))]
    [(list "room" _ _) (printf "* ~a\n" text)]
    [_ (printf "<~a> ~a\n" from text)]))

(module+ test
  (require rackunit racket/list racket/port)
  (check-equal?
   (with-output-to-string (lambda () (print-line "room" "" '("offline" "Bo" "Cy"))))
   "* Offline: Bo, Cy\n")
  (check-equal?
   (with-output-to-string (lambda () (print-line "room" "" '("offline" " " "Bo"))))
   "* Offline: \" \", Bo\n")
  (check-equal?
   (with-output-to-string (lambda () (print-line "room" "" '("offline" "Bo, Cy" "Ada \"Di\""))))
   "* Offline: \"Bo, Cy\", \"Ada \\\"Di\\\"\"\n")
  (check-equal?
   (with-output-to-string (lambda () (print-line "room" "Bo went offline" '("offline" "Bo"))))
   "* Bo went offline\n")
  (check-equal?
   (with-output-to-string (lambda () (print-line "room" "" '("profile" "Bo" "member" ""))))
   "")
  (for ([names (in-list (list (list "Bo\nAda") (list (make-string 33 #\a)) (make-list 257 "Bo")))])
    (check-equal?
     (with-output-to-string (lambda () (print-line "room" "" (cons "offline" names))))
     "")))
