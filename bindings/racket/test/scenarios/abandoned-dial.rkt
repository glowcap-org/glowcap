#lang racket/base
;; A dial the caller breaks out of gives up its waiter, so a session the dial
;; opens afterward is released instead of waiting for an owner. The endpoint
;; accepts the connection and never answers, which holds the handshake open.

(require "../../glowcap-tcp.rkt"
         (only-in "../../private/loop.rkt"
                  open-driver-loop driver-loop-start! driver-loop-abort!)
         (only-in "../../private/loop/stepper.rkt" driver-loop-dials)
         (only-in "../../private/loop/dial.rkt" loop-connect-session)
         (only-in "../../private/tcp-provider.rkt" driver-loop-add-tcp!)
         "../../private/constants.rkt"
         "support.rkt"
         racket/tcp)

(let ()
  (define silent (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_addr silent-port _peer _peer-port) (tcp-addresses silent #t))
  (define lp (open-driver-loop))
  (driver-loop-add-tcp! lp (make-tcp-config #:profiles (list TCP-PROFILE-TCP)))
  (driver-loop-start! lp)
  (define outcome (box #f))
  (define dialer
    (thread (lambda ()
              (with-handlers ([exn:break? (lambda (_) (set-box! outcome 'broken))]
                              [exn:fail? (lambda (e) (set-box! outcome e))])
                (loop-connect-session lp (tcp-locator "127.0.0.1" silent-port))
                (set-box! outcome 'connected)))))
  (define deadline (+ (current-inexact-milliseconds) 5000))
  (let wait ()
    (when (and (zero? (hash-count (driver-loop-dials lp)))
               (< (current-inexact-milliseconds) deadline))
      (sleep 0.01)
      (wait)))
  (expect (= 1 (hash-count (driver-loop-dials lp)))
          "broken dial: the dial was never admitted")
  (break-thread dialer)
  (expect (sync/timeout 5 dialer) "broken dial: the dialing thread did not end")
  (expect (eq? 'broken (unbox outcome))
          (format "broken dial: the dial ended as ~s instead of the break" (unbox outcome)))
  (expect (zero? (hash-count (driver-loop-dials lp)))
          "broken dial: the abandoned dial kept its waiter")
  (driver-loop-abort! lp)
  (tcp-close silent))
(printf "racket test OK: a dial its caller breaks out of keeps no waiter\n")
