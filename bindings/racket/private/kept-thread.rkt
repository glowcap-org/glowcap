#lang racket/base
;; Internal: threads the binding answers for.
;;
;; A thread started inside a caller's verb belongs to that caller's custodian,
;; and shutting a custodian down ends its threads with no cleanup. A thread that
;; others wait on (a close worker, a close deadline, the keeper of an off-place
;; call) would then leave them waiting for good. `kept-thread` starts it under
;; one root custodian instead, so ending a caller ends none of them. Whatever
;; the thread creates belongs to that custodian too, so it must close what it
;; opens.

(require ffi/unsafe/custodian)

(provide kept-thread)

(define kept (make-custodian-at-root))

(define (kept-thread thunk)
  (parameterize ([current-custodian kept])
    (thread thunk)))
