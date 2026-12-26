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
;;
;; A Racket thread also inherits its creator's parameter values. A parameter
;; that lends the caller's own storage for the length of a call must not reach
;; a thread that outlives the call, so its module names here the value every
;; kept thread starts from.

(require ffi/unsafe/custodian)

(provide kept-thread kept-thread-starts-with!)

(define kept (make-custodian-at-root))
(define starting-values '())

(define (kept-thread-starts-with! parameter value)
  (set! starting-values (cons (cons parameter value) starting-values)))

;; `creates-under` is the custodian of what the thread creates. A thread that
;; runs application code passes the caller's, so shutting that down still ends
;; whatever the application opened there.
(define (kept-thread thunk #:creates-under [creates-under kept])
  (parameterize ([current-custodian kept])
    (thread
     (lambda ()
       (let start ([rest starting-values])
         (if (null? rest)
             (parameterize ([current-custodian creates-under]) (thunk))
             (parameterize ([(caar rest) (cdar rest)])
               (start (cdr rest)))))))))
