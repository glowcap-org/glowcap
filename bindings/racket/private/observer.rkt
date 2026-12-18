#lang racket/base
;; Keep the byte storage private. Tickets and time use unsigned 64-bit units.
(require "ffi-host.rkt" "constants-gen.rkt")
(provide make-observer observer? observer-begin! observer-finish! observer-state
         observer-invalidate! observer-close!)

(struct observer (storage))
(define (make-observer) (observer (make-bytes OBSERVER-SIZE)))
(define states
  (hasheqv OBSERVER-WAITING 'waiting OBSERVER-CURRENT 'current OBSERVER-STALE 'stale
           OBSERVER-UNAVAILABLE 'unavailable OBSERVER-CLOSED 'closed))
;; Reject a wrapped time or ticket before the foreign call can mutate the view.
(define (u64 who n)
  (unless (and (exact-nonnegative-integer? n) (<= n #xffffffffffffffff))
    (raise-argument-error who "unsigned 64-bit integer" n))
  n)
(define (observer-begin! obs now)
  (define ticket (glowcap_host_observer_begin (observer-storage obs) (u64 'observer-begin! now)))
  (and (positive? ticket) ticket))
(define (flag value)
  (unless (boolean? value) (raise-argument-error 'observer-finish! "boolean?" value))
  (if value 1 0))
(define (observer-finish! obs ticket #:available available #:changed changed #:resync resync)
  (hash-ref states (glowcap_host_observer_finish (observer-storage obs) (u64 'observer-finish! ticket)
                                                (flag available) (flag changed) (flag resync))))
(define (observer-invalidate! obs)
  (glowcap_host_observer_invalidate (observer-storage obs)))
(define (observer-close! obs)
  (glowcap_host_observer_close (observer-storage obs)))
(define (observer-state obs now max-age)
  (hash-ref states (glowcap_host_observer_state (observer-storage obs)
                                               (u64 'observer-state now)
                                               (u64 'observer-state max-age))))
