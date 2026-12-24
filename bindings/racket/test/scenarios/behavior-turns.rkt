#lang racket/base
;; A behavior runs in atomic mode, so nothing it calls may wait. It may start work
;; on another Host when that Host is free, every wait is refused with a typed
;; error, and a thread it starts is an ordinary breakable thread.

(require "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         "../../private/constants.rkt"
         (only-in "../../private/host.rkt" make-fresh-host)
         (only-in "../../private/promise.rkt" session-vow-listen!)
         (only-in "../../private/pump.rkt" host-wait-until)
         "support.rkt")

(define (code-of thunk)
  (with-handlers ([exn:fail:glowcap? exn:fail:glowcap-code]) (thunk) 'returned))

;; Run `body` as one behavior turn on `m` and return what it answered.
(define (in-turn m body)
  (define answer #f)
  (define actor (host-spawn m (lambda _ (set! answer (body)) #t)))
  (void (within 5 "the turn" (lambda () (host-send m actor 'go))))
  answer)

;; Section: a behavior tells and asks an actor of a free Host. The work runs once,
;; for the thread that waits on that Host.
(let ()
  (define here (make-fresh-host))
  (define there (make-fresh-host))
  (define told 0)
  (define heard 0)
  (define actor (host-spawn there (lambda _ (set! told (add1 told)) 'answer)))
  (define waiting
    (thread (lambda () (host-wait-until there (lambda () (= heard 1)) 'behavior-turns))))
  (sync-idle!)
  (in-turn here
           (lambda ()
             (host-tell there actor 'note)
             (session-vow-listen! (host-send-promise there actor 'ask)
                                  (lambda _ (set! heard (add1 heard))))))
  (await "the listener of a call to another Host" waiting)
  (sync-idle!)
  (expect (equal? (list told heard) '(2 1))
          (format "a call to another Host ran ~s times" (list told heard)))
  (for ([m (in-list (list here there))])
    (void (within 5 "the Host close" (lambda () (host-close! m))))))
(printf "racket test OK: a behavior starts work on a free Host\n")

;; Section: another thread is using that Host. The behavior's calls are refused with
;; nothing queued, and the behavior goes on.
(let ()
  (define here (make-fresh-host))
  (define there (make-fresh-host))
  (define told 0)
  (define actor (host-spawn there (lambda _ (set! told (add1 told)) "answer")))
  (define let-go! (hold-host-lock there))
  (define codes
    (in-turn here
             (lambda ()
               (list (code-of (lambda () (host-tell there actor 'note)))
                     (code-of (lambda () (host-send-promise there actor 'ask)))
                     (code-of (lambda () (host-spawn there void)))))))
  (expect (equal? codes (list WOULD-BLOCK WOULD-BLOCK WOULD-BLOCK))
          (format "calls to a busy Host answered ~s" codes))
  (let-go!)
  (define later (within 5 "a later send" (lambda () (host-send there actor 'ask))))
  (expect (equal? later "answer") (format "the busy Host answered ~s afterward" later))
  (expect (= told 1) "a refused call ran")
  (for ([m (in-list (list here there))])
    (void (within 5 "the Host close" (lambda () (host-close! m))))))
(printf "racket test OK: a behavior is refused a Host another thread is using\n")

;; Section: every call that waits is refused inside a turn, on this Host or another,
;; before it commits anything.
(let ()
  (define here (make-fresh-host))
  (define there (make-fresh-host))
  (define asked 0)
  (define actor (host-spawn there (lambda _ (set! asked (add1 asked)) 'answer)))
  (define pending (host-send-promise there (host-spawn there (lambda _ (host-defer-turn there) (void))) 'park))
  (define server (listen "127.0.0.1" 0))
  (define runtime
    (open-runtime
     #:providers (list (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP))))))
  (define here-locator (tcp-locator "127.0.0.1" (server-port server)))
  (define (check-refused! dialed sink)
    (define waits
      (list (cons 'host-send (lambda () (host-send there actor 'ask)))
            (cons 'host-await (lambda () (host-await there pending)))
            (cons 'session-send (lambda () (session-send dialed sink 'ask)))
            (cons 'session-fetch (lambda () (session-fetch dialed "sink")))
            (cons 'session-serve (lambda () (session-serve dialed)))
            (cons 'session-wait-closed (lambda () (session-wait-closed dialed)))
            (cons 'listen (lambda () (listen "127.0.0.1" 0)))
            (cons 'accept (lambda () (accept server)))
            (cons 'server-close! (lambda () (server-close! server)))
            (cons 'runtime-connect (lambda () (runtime-connect runtime here-locator)))
            (cons 'host-enliven
                  (lambda ()
                    (host-enliven there "ocapn://127.0.0.1%3A1.tcp/s/c3Zj"
                                  #:connector (make-byte-connector (list TRANSPORT-TCP) void))))))
    (for ([wait (in-list waits)])
      (define code (in-turn here (lambda () (code-of (cdr wait)))))
      (expect (equal? code ERR-INVALID-ARGUMENT)
              (format "~a inside a turn answered ~s" (car wait) code))))
  (with-socket-pair
    (lambda (dialed dialer sink _partner _out)
      (check-refused! dialed sink)
      (define later (within 5 "a later send" (lambda () (session-send dialed sink 'ask))))
      (expect (equal? later #t) (format "the session answered ~s afterward" later))
      (void (within 5 "the Host close" (lambda () (host-close! dialer))))))
  (expect (zero? asked) "a refused send ran")
  ;; The refusals left the server and the runtime working.
  (define dialing (thread (lambda () (runtime-connect runtime here-locator))))
  (define accepted (within 5 "a later accept" (lambda () (accept server))))
  (expect (not (exn? accepted)) (format "a later accept answered ~s" accepted))
  (await "a later connect" dialing)
  (runtime-close! runtime)
  (server-close! server)
  ;; A close is not a wait there. It is accepted, and the next close joins it.
  (in-turn here (lambda () (host-close! there)))
  (for ([m (in-list (list there here))])
    (void (within 5 "the Host close" (lambda () (host-close! m))))))
(printf "racket test OK: a behavior is refused every wait\n")

;; Section: a thread that a behavior starts can be broken, like the thread that
;; drives the Host.
(let ()
  (define m (make-fresh-host))
  (define broken (make-semaphore 0))
  (define started
    (in-turn m (lambda ()
                 (thread (lambda ()
                           (with-handlers ([exn:break? (lambda (_) (semaphore-post broken))])
                             (sync never-evt)))))))
  (sync-idle!)
  (break-thread started)
  (await "the break of a thread a behavior started" broken)
  (void (within 5 "the Host close" (lambda () (host-close! m)))))
(printf "racket test OK: a thread a behavior starts can be broken\n")
