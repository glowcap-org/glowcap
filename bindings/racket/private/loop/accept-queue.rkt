#lang racket/base
;; Internal: the queue between a listener's accepted sessions and its accepts.
;;
;; The drain that takes an ACCEPTED event from the driver owns a session handle
;; until this queue holds it, so the put must fit in the same atomic section as
;; the take. An async channel cannot do that, because its put waits for a
;; manager thread. An accept needs the same at the other end: it looks first, and
;; takes the session in the atomic section that wraps it. An accept killed before
;; that leaves the session here for the next one.

(require ffi/unsafe/atomic
         racket/list
         (only-in "../turn.rkt" park))

(provide make-accept-queue
         accept-queue-put!
         accept-queue-wait
         accept-queue-peek
         accept-queue-try-take!)

;; `ready` counts the queued items. `back` holds the newest first, and `front`
;; the oldest first.
(struct accept-queue ([front #:mutable] [back #:mutable] ready))

(define (make-accept-queue) (accept-queue '() '() (make-semaphore 0)))

(define (accept-queue-put! q item)
  (start-atomic)
  (set-accept-queue-back! q (cons item (accept-queue-back q)))
  (semaphore-post (accept-queue-ready q))
  (end-atomic))

;; Wait until the queue holds an item or `closing` is ready, and take nothing. With
;; `breakable?`, a break ends the wait.
(define (accept-queue-wait q breakable? [closing never-evt])
  (void (park 'accept #:breakable? breakable?
              (semaphore-peek-evt (accept-queue-ready q))
              closing)))

;; The oldest item, left in place, or #f when the queue is empty.
(define (accept-queue-peek q)
  (start-atomic)
  (define item
    (cond
      [(pair? (accept-queue-front q)) (car (accept-queue-front q))]
      [(pair? (accept-queue-back q)) (last (accept-queue-back q))]
      [else #f]))
  (end-atomic)
  item)

;; The oldest item, or #f when the queue is empty.
(define (accept-queue-try-take! q)
  (start-atomic)
  (define item
    (and (semaphore-try-wait? (accept-queue-ready q))
         (begin
           (when (null? (accept-queue-front q))
             (set-accept-queue-front! q (reverse (accept-queue-back q)))
             (set-accept-queue-back! q '()))
           (begin0 (car (accept-queue-front q))
             (set-accept-queue-front! q (cdr (accept-queue-front q)))))))
  (end-atomic)
  item)

(module+ test
  (require rackunit)
  (define q (make-accept-queue))
  (check-false (accept-queue-peek q))
  (check-false (accept-queue-try-take! q))
  (for ([item (in-list '(a b))]) (accept-queue-put! q item))
  (check-eq? (accept-queue-peek q) 'a)
  (check-eq? (accept-queue-try-take! q) 'a)
  (accept-queue-put! q 'c)
  (check-eq? (accept-queue-peek q) 'b)
  (check-eq? (accept-queue-try-take! q) 'b)
  (check-eq? (accept-queue-try-take! q) 'c)
  (check-false (accept-queue-try-take! q))
  ;; A wait takes nothing, so one arrival wakes every waiter and a killed one
  ;; costs no item. This thread runs on only once every waiter is parked.
  (define (park) (thread (lambda () (accept-queue-wait q #t))))
  (define waiters (list (park) (park) (park)))
  (sync (system-idle-evt))
  (check-false (ormap thread-dead? waiters))
  (kill-thread (car waiters))
  (accept-queue-put! q 'd)
  (for ([waiter (in-list waiters)]) (check-not-false (sync/timeout 5 waiter)))
  (check-eq? (accept-queue-try-take! q) 'd))
