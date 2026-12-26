#lang racket/base
;; A handle whose owner was freed refuses with ERR-CLOSED instead of reaching
;; freed driver or Host memory, and a listener close refuses the one call shape
;; that would wait on itself.

(require "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         (only-in "../../private/host/state.rkt" call-with-host)
         (only-in "../../private/host.rkt" host-release-after-ffi-close!)
         (only-in "../../private/tcp-provider.rkt" driver-loop-add-tcp!)
         (only-in "../../private/loop.rkt"
                  open-driver-loop driver-loop-start! driver-loop-host
                  loop-background-failed! driver-loop-has-transport?
                  loop-listen! loop-listener-ready! loop-listener-locator
                  loop-listener-restoration-state loop-listener-advertise!
                  loop-listener-select! loop-listener-close!)
         (only-in "../../private/loop/stepper.rkt"
                  loop-listener loop-listener-id loop-listener-state
                  listener-failed! driver-loop-state)
         (only-in "../../private/loop/listeners.rkt" make-loop-server loop-server-close!)
         (only-in "../../private/driver-failure.rkt" driver-failure)
         (only-in "../../private/loop/accept-queue.rkt" make-accept-queue)
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         "support.rkt")

(define driver-session-release (test-hook "loop/stepper.rkt" 'driver-session-release))

(define (refusal-code thunk)
  (with-handlers ([exn:fail:glowcap? exn:fail:glowcap-code])
    (thunk)
    'returned))

(define (open-tcp-loop-listener)
  (define lp (open-driver-loop))
  (driver-loop-add-tcp! lp (make-tcp-config #:profiles (list TCP-PROFILE-TCP)))
  (define listener (loop-listen! lp TRANSPORT-TCP "127.0.0.1:0"))
  (driver-loop-start! lp)
  (values lp (loop-listener-ready! listener)))

;; A background failure settles only pending listeners, so a ready one keeps
;; its id after the release worker frees the loop. Every listener verb then
;; refuses before reaching the driver.
(let-values ([(lp listener) (open-tcp-loop-listener)])
  (define injected (exn:fail "injected loop failure" (current-continuation-marks)))
  (loop-background-failed! lp injected)
  (define observed
    (with-handlers ([exn:fail? values])
      (host-close! (driver-loop-host lp))
      #f))
  (expect (eq? observed injected) "released loop: Host close reports the injected failure")
  (for ([verb (in-list
               (list (cons "locator" (lambda () (loop-listener-locator lp listener)))
                     (cons "restoration state"
                           (lambda () (loop-listener-restoration-state lp listener)))
                     (cons "advertise"
                           (lambda ()
                             (loop-listener-advertise!
                              lp listener (format-peer-uri TRANSPORT-TCP "127.0.0.1:1"))))
                     (cons "select" (lambda () (loop-listener-select! lp listener)))
                     (cons "listen" (lambda () (loop-listen! lp TRANSPORT-TCP "127.0.0.1:0")))
                     (cons "has-transport"
                           (lambda () (driver-loop-has-transport? lp TRANSPORT-TCP)))))])
    (define code (refusal-code (cdr verb)))
    (expect (equal? code ERR-CLOSED)
            (format "released loop: ~a answered ~s instead of ERR-CLOSED" (car verb) code)))
  (expect (eq? 'returned (refusal-code (lambda () (loop-listener-close! lp listener))))
          "released loop: closing the listener of a released loop is a quiet no-op"))
(printf "racket test OK: listener verbs on a released driver loop refuse with ERR-CLOSED\n")

;; A released session's handle is gone even while its Host lives. A verb with
;; no guard of its own still refuses, because the handle accessor checks.
(let ()
  (define server (listen "127.0.0.1" 0))
  (define c (open-test-session (tcp-locator "127.0.0.1" (server-port server))))
  (session-close! c)
  (define code (refusal-code (lambda () (session-published-ref c "anything"))))
  (expect (equal? code ERR-CLOSED)
          (format "released session: published-ref answered ~s instead of ERR-CLOSED" code))
  (server-close! server))
(printf "racket test OK: a released session's verbs refuse with ERR-CLOSED\n")

;; A driver release that fails is over, whether it took the handle or refused it. The
;; session is released, the Host keeps the failure, and nothing releases that handle again.
(for ([consumes? (in-list '(#t #f))])
  (define server (listen "127.0.0.1" 0))
  (define c (open-test-session (tcp-locator "127.0.0.1" (server-port server))))
  (define m (session-host c))
  (define library-release (unbox driver-session-release))
  (define releases 0)
  (set-box! driver-session-release
            (lambda (handle ptr)
              (set! releases (add1 releases))
              (cond
                [consumes? (library-release handle ptr) (- ERR-IO)]
                [else ERR-INVALID-ARGUMENT])))
  (with-handlers ([exn:fail? void]) (session-close! c))
  (define code (refusal-code (lambda () (session-published-ref c "anything"))))
  (with-handlers ([exn:fail? void]) (session-close! c))
  (set-box! driver-session-release library-release)
  (expect (equal? code ERR-CLOSED)
          (format "a session whose release failed answered ~s instead of ERR-CLOSED" code))
  (expect (= releases 1) (format "one session was released ~a times" releases))
  (define recorded (map failure-event-operation (host-take-failures! m)))
  (expect (equal? recorded '("host.release"))
          (format "a failed release is one record: ~s" recorded))
  (server-close! server))
(printf "racket test OK: a failed session release is recorded once and never repeated\n")

;; A listener that fails while it serves queues its failure for the next
;; accept. Closing its server passes over that failure and still retires the
;; loop the server owns.
(let-values ([(lp listener) (open-tcp-loop-listener)])
  (define server (make-loop-server lp listener #f #t))
  (listener-failed! lp (loop-listener-id listener)
                    (driver-failure ERR-TIMEOUT "" 0 0 "" #f))
  (define outcome
    (with-handlers ([exn:fail? exn-message])
      (loop-server-close! server)
      'closed))
  (expect (eq? outcome 'closed)
          (format "closing a server whose listener failed raised ~s" outcome))
  (expect (not (eq? (unbox (driver-loop-state lp)) 'open))
          "a server whose listener failed did not retire its loop at close")
  (host-close! (driver-loop-host lp)))
(printf "racket test OK: a server whose listener failed still closes\n")

;; A break that reaches a server close while the listener is closing leaves no
;; step undone: the close finishes, retires the loop its server owns, and then
;; ends with the break.
(let-values ([(lp listener) (open-tcp-loop-listener)])
  (define server (make-loop-server lp listener #f #t))
  (define locked (make-semaphore 0))
  (define unlock (make-semaphore 0))
  (define holder
    (thread
     (lambda ()
       (call-with-host (driver-loop-host lp)
                       (lambda ()
                         (semaphore-post locked)
                         (semaphore-wait unlock))))))
  (expect (sync/timeout 5 locked) "broken server close: the Host lock was never held")
  (define outcome (box #f))
  (define closer
    (thread
     (lambda ()
       (set-box! outcome
                 (with-handlers ([exn:break? (lambda (_) 'broken)]
                                 [exn:fail? exn-message])
                   (loop-server-close! server)
                   ;; A break the close deferred is delivered at the next
                   ;; breakable point, so wait at one.
                   (sync never-evt)
                   'closed)))))
  (let wait ([rounds 500])
    (unless (or (eq? (unbox (loop-listener-state listener)) 'closing) (zero? rounds))
      (sleep 0.01)
      (wait (sub1 rounds))))
  (expect (eq? (unbox (loop-listener-state listener)) 'closing)
          "broken server close: the close never claimed its listener")
  (break-thread closer)
  (semaphore-post unlock)
  (expect (sync/timeout 10 closer) "broken server close: the close never ended")
  (expect (eq? (unbox outcome) 'broken)
          (format "broken server close: the close ended as ~s" (unbox outcome)))
  (expect (eq? (unbox (loop-listener-state listener)) 'closed)
          "broken server close: the listener stayed open")
  (expect (not (eq? (unbox (driver-loop-state lp)) 'open))
          "broken server close: the loop was never retired")
  (thread-wait holder)
  (host-close! (driver-loop-host lp)))
(printf "racket test OK: a break during a server close leaves no step undone\n")

;; A loop released while a listener is still being set up ends the thread
;; waiting for that setup. This loop never starts, so nothing else settles it.
(let ()
  (define lp (open-driver-loop))
  (driver-loop-add-tcp! lp (make-tcp-config #:profiles (list TCP-PROFILE-TCP)))
  (define listener (loop-listen! lp TRANSPORT-TCP "127.0.0.1:0"))
  (define outcome (box #f))
  (define waiter
    (thread
     (lambda ()
       (set-box! outcome (refusal-code (lambda () (loop-listener-ready! listener)))))))
  (expect (not (sync/timeout 0.1 waiter)) "released setup: the wait ended before the release")
  (host-release-after-ffi-close! (driver-loop-host lp))
  (expect (sync/timeout 5 waiter) "released setup: the wait outlived its loop")
  (expect (equal? (unbox outcome) ERR-CLOSED)
          (format "released setup: the wait ended as ~s" (unbox outcome))))
(printf "racket test OK: releasing a driver loop ends a pending listener setup\n")

;; A listener close may step the loop, so a thread holding the Host lock is
;; refused before anything is claimed, and the same listener closes normally
;; once the lock is free.
(let-values ([(lp listener) (open-tcp-loop-listener)])
  (define bound (loop-listener-locator lp listener))
  (define code
    (refusal-code
     (lambda ()
       (call-with-host (driver-loop-host lp)
                       (lambda () (loop-listener-close! lp listener))))))
  (expect (equal? code ERR-INVALID-ARGUMENT)
          (format "listener close under the Host lock answered ~s" code))
  (define kept (loop-listener-locator lp listener))
  (expect (equal? kept bound)
          (format "a refused listener close changed the listener's locator from ~s to ~s" bound kept))
  (loop-listener-close! lp listener)
  (define closed
    (with-handlers ([exn:fail:glowcap? (lambda (e) (cons (exn:fail:glowcap-code e) (exn-message e)))])
      (loop-listener-locator lp listener)
      (cons 'returned "")))
  (expect (and (equal? (car closed) ERR-CLOSED)
               (regexp-match? #rx"listener is closed" (cdr closed)))
          (format "a listener closed once the lock was free answered ~s for its locator" closed))
  (host-close! (driver-loop-host lp)))
(printf "racket test OK: a listener close refuses the thread holding its Host lock\n")

;; A listener verb answers for the state its listener is in. Only a ready
;; listener reaches the driver, so each refusal here needs no loop.
(for ([row (list (list 'pending #f ERR-INVALID-ARGUMENT)
                 (list 'closing #f ERR-INVALID-ARGUMENT)
                 (list 'closed #f ERR-CLOSED)
                 (list 'failed (make-glowcap-error ERR-TIMEOUT "listen: bind timed out") ERR-TIMEOUT))])
  (define-values (state outcome expected) (apply values row))
  (define listener
    (loop-listener #f 1 (make-semaphore 0) (box outcome) (box state) (make-accept-queue)))
  (define code (refusal-code (lambda () (loop-listener-locator #f listener))))
  (expect (equal? code expected)
          (format "a ~a listener answered ~s for its locator instead of ~s" state code expected)))
(printf "racket test OK: a listener verb refuses by its listener's state\n")
