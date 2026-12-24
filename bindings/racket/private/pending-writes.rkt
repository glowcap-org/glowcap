#lang racket/base
;; Internal: the bounded outbound FIFO shared by byte-fed and loop-backed
;; sessions. Queue bytes, synchronization, and high-water admission have one
;; owner; transport pumping decides only when to fill or drain it.
;;
;; Teardown clears the queue on any thread while the writer fills or drains it.
;; Every change is one short atomic section, so a thread killed inside one of
;; these procedures leaves nothing held.

(require ffi/unsafe/atomic
         "constants.rkt")

(provide PENDING-WRITE-HIGH-WATER
         make-pending-writes
         pending-writes-has-room?
         pending-writes-put-pair!
         pending-writes-try-get!
         pending-writes-clear!)

(define PENDING-WRITE-HIGH-WATER (* 2 DEFAULT-FRAME-CAP))
;; `front` holds the oldest first, and `back` the newest first.
(struct pending-writes ([front #:mutable] [back #:mutable] [bytes #:mutable] high-water))

(define (make-pending-writes [high-water PENDING-WRITE-HIGH-WATER])
  (pending-writes '() '() 0 high-water))

(define (pending-writes-has-room? q)
  (< (pending-writes-bytes q) (pending-writes-high-water q)))

(define (pending-writes-put-pair! q a b)
  (start-atomic)
  (define next (+ (pending-writes-bytes q) (bytes-length a) (bytes-length b)))
  (set-pending-writes-bytes! q next)
  (set-pending-writes-back! q (list* b a (pending-writes-back q)))
  (end-atomic)
  (< next (pending-writes-high-water q)))

;; The oldest chunk, or #f when the queue is empty.
(define (pending-writes-try-get! q)
  (start-atomic)
  (when (null? (pending-writes-front q))
    (set-pending-writes-front! q (reverse (pending-writes-back q)))
    (set-pending-writes-back! q '()))
  (define front (pending-writes-front q))
  (define out (and (pair? front) (car front)))
  (when out
    (set-pending-writes-front! q (cdr front))
    (set-pending-writes-bytes! q (- (pending-writes-bytes q) (bytes-length out))))
  (end-atomic)
  out)

;; Teardown owns every staged byte the writer did not already take.
(define (pending-writes-clear! q)
  (start-atomic)
  (set-pending-writes-front! q '())
  (set-pending-writes-back! q '())
  (set-pending-writes-bytes! q 0)
  (end-atomic))
