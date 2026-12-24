#lang racket/base
;; A driver loop that failed or stopped takes no more steps. Everything it held
;; ends with the failure, it admits nothing new, and a wait on it stays idle.

(require (only-in ffi/unsafe/port unsafe-file-descriptor->semaphore)
         (only-in racket/tcp tcp-addresses tcp-close tcp-listen)
         "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         (only-in "../../private/constants.rkt" ERR-CLOSED ERR-TIMEOUT TRANSPORT-TCP)
         (only-in "../../private/host/state.rkt" host-bump-progress! host-loop-of SECTION-ITEMS)
         (only-in "../../private/loop/dial-waiter.rkt" dial-waiter-outcome make-dial-waiter)
         (only-in "../../private/loop/listeners.rkt" loop-listen!)
         (only-in "../../private/loop/stepper.rkt" driver-loop-dials driver-loop-fd
                  driver-loop-state loop-background-failed! next-failure-section)
         (only-in "../../private/session/state.rkt" session-released? session-wire-failure)
         "support.rkt")

(define (open-tcp-runtime #:handshake-timeout-ms [handshake-ms 5000])
  (open-runtime
   #:providers (list (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP))))
   #:handshake-timeout-ms handshake-ms))

(define (close-failed! runtime)
  (void (within 5 "the runtime close"
                (lambda () (with-handlers ([exn:fail? void]) (runtime-close! runtime))))))

;; Section: a loop with more sessions than one atomic section fails. Every session
;; ends with the cause.
(let ()
  (define server (listen "127.0.0.1" 0))
  (define m (server-host server))
  (define many (+ SECTION-ITEMS 2))
  (define-values (partners sessions)
    (for/lists (partners sessions) ([_ (in-range many)])
      (define partner
        (open-test-session (tcp-locator "127.0.0.1" (server-port server))
                           #:connector (tcp-connector)))
      (values partner (accept server))))
  (sync-idle!)
  (define-values (first-sessions first-vows) (next-failure-section m))
  (expect (and (= SECTION-ITEMS (length first-sessions)) (null? first-vows))
          (format "a section fails ~s sessions" (length first-sessions)))
  (define cut (exn:fail "cut" (current-continuation-marks)))
  (loop-background-failed! (host-loop-of m) cut)
  (sync-idle!)
  (for ([c (in-list sessions)])
    (expect (and (session-released? c) (eq? cut (unbox (session-wire-failure c))))
            "a loop failure left a session without its cause"))
  (void (within 5 "the server close"
                (lambda () (with-handlers ([exn:fail? void]) (server-close! server)))))
  (for ([partner (in-list partners)]) (host-close! (session-host partner))))
(printf "racket test OK: a loop failure ends more sessions than one section holds\n")

;; Section: a dial and a listener reach a loop that has failed and is not released
;; yet. Both are refused with the failure, and the loop holds neither.
(let ()
  (define runtime (open-tcp-runtime))
  (define m (runtime-host runtime))
  (define lp (host-loop-of m))
  (define cut (exn:fail "cut" (current-continuation-marks)))
  ;; Each thread queues for the Host lock behind the one before it.
  (define (outcome-of thunk)
    (define outcome #f)
    (define t (thread (lambda () (set! outcome (with-handlers ([exn:fail? values]) (thunk) 'returned)))))
    (sync-idle!)
    (lambda () (await "the refusal" t) outcome))
  (define let-go! (hold-host-lock m))
  (define failed (outcome-of (lambda () (loop-background-failed! lp cut))))
  (define dialed (outcome-of (lambda () (runtime-connect runtime (tcp-locator "127.0.0.1" 1)))))
  (define listened (outcome-of (lambda () (loop-listen! lp TRANSPORT-TCP "127.0.0.1:0"))))
  (let-go!)
  (failed)
  (expect (eq? cut (dialed)) (format "a dial on a failed loop answered ~s" (dialed)))
  (expect (eq? cut (listened)) (format "a listener on a failed loop answered ~s" (listened)))
  (expect (zero? (hash-count (driver-loop-dials lp))) "a failed loop holds a dial")
  (close-failed! runtime))
(printf "racket test OK: a failed loop admits no dial and no listener\n")

;; Section: a loop stops while a dial still waits. The dial stays idle and does
;; not watch the descriptor, which the release is about to close.
(let ()
  (define silent (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_host port _peer _peer-port) (tcp-addresses silent #t))
  (define runtime (open-tcp-runtime #:handshake-timeout-ms 200))
  (define m (runtime-host runtime))
  (define lp (host-loop-of m))
  (define outcome #f)
  (define dialing
    (thread (lambda ()
              (set! outcome
                    (with-handlers ([exn:fail:glowcap? exn:fail:glowcap-code])
                      (runtime-connect runtime (tcp-locator "127.0.0.1" port)))))))
  (sync-idle!)
  (set-box! (driver-loop-state lp) 'stopping)
  (host-bump-progress! m)
  (sleep 0.3)
  (sync-idle!)
  (expect (not (unsafe-file-descriptor->semaphore (driver-loop-fd lp) 'check-read))
          "a dial on a stopped loop still watches its descriptor")
  ;; The dial steps the loop again once it runs, and ends at its deadline.
  (set-box! (driver-loop-state lp) 'open)
  (host-bump-progress! m)
  (await "the end of the dial" dialing)
  (expect (equal? outcome ERR-TIMEOUT) (format "the dial answered ~s" outcome))
  (close-failed! runtime)
  (tcp-close silent))
(printf "racket test OK: a dial on a stopped loop stays idle\n")

;; Section: a runtime closes while a dial waits for a partner that never answers.
;; The dial ends as closed, long before its deadline, and the release settles a
;; dial that no step of the loop did.
(let ()
  (define silent (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_host port _peer _peer-port) (tcp-addresses silent #t))
  (define runtime (open-tcp-runtime #:handshake-timeout-ms 60000))
  (define outcome #f)
  (define dialing
    (thread (lambda ()
              (set! outcome
                    (with-handlers ([exn:fail:glowcap? exn:fail:glowcap-code])
                      (runtime-connect runtime (tcp-locator "127.0.0.1" port)))))))
  (sync-idle!)
  ;; The library never heard of this one, so no event settles it.
  (define unsettled (make-dial-waiter))
  (hash-set! (driver-loop-dials (host-loop-of (runtime-host runtime))) 'unsettled unsettled)
  (void (within 5 "the runtime close" (lambda () (runtime-close! runtime))))
  (await "the end of a dial whose runtime closed" dialing)
  (expect (equal? outcome ERR-CLOSED) (format "the dial answered ~s" outcome))
  (expect (equal? (dial-waiter-outcome unsettled) '(closed)) "a release left a dial waiting")
  (tcp-close silent))
(printf "racket test OK: closing a runtime ends its waiting dial\n")
