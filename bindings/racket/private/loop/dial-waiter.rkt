#lang racket/base
;; Internal: one admitted driver dial and the custody of the session it opens.
;;
;; The driver opens the session inside a step that may run on any thread, and the
;; dial's caller wraps it later. In between, the ledger holds a release for the
;; caller's drain claim (`host/owed-fires.rkt`). A caller that wraps the session
;; settles that release. One that is killed or leaves early lets its claim end,
;; and the next drain runs the release.

(require ffi/unsafe/atomic
         "../host/state.rkt"
         "../host/owed-fires.rkt")

(provide make-dial-waiter
         dial-waiter-settled
         dial-waiter-outcome
         settle-dial!
         hold-opened-session!
         take-opened-session!)

;; `outcome` is #f until the dial settles, and again once its session is taken.
(struct dial-waiter (claim settled [outcome #:mutable] [release #:mutable]))

;; The caller is inside the drain claim that covers the dial.
(define (make-dial-waiter) (dial-waiter (current-drain-claim) (make-semaphore 0) #f #f))

(define (settle-dial! w outcome)
  (call-as-atomic
   (lambda ()
     (set-dial-waiter-outcome! w outcome)
     (semaphore-post (dial-waiter-settled w)))))

;; Record `release!` for the session at `ptr` until the dial's caller takes it.
;; The caller is in the atomic section that takes the session from the driver.
(define (hold-opened-session! m w ptr release!)
  (define (release-untaken! _settle!)
    (call-with-host/allow-released
     m
     (lambda ()
       (call-as-atomic
        (lambda () (when (take-opened-session! w) (release! ptr)))))))
  (set-dial-waiter-release! w (host-owe! m release-untaken! #:claim (dial-waiter-claim w))))

;; The session a dial opened, or #f once something took it. The caller is in the
;; atomic section that gives it its next owner.
(define (take-opened-session! w)
  (define outcome (dial-waiter-outcome w))
  (and outcome
       (eq? (car outcome) 'ok)
       (begin
         (set-dial-waiter-outcome! w #f)
         (settle-owed-fire! (dial-waiter-release w))
         (cdr outcome))))
