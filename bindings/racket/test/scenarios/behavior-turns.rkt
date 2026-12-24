#lang racket/base
;; A behavior runs in atomic mode, so nothing it calls may wait. It may start work
;; on another Host when that Host is free, every wait is refused with a typed
;; error, and a thread it starts is an ordinary breakable thread.

(require (only-in ffi/unsafe/atomic call-as-atomic)
         "../../glowcap.rkt"
         "../../glowcap-inproc.rkt"
         "../../glowcap-onion.rkt"
         "../../glowcap-tcp.rkt"
         (only-in "../../private/async.rkt" async-connection-serve-hook)
         "../../private/constants.rkt"
         (only-in "../../private/host.rkt" make-fresh-host)
         (only-in "../../private/host/state.rkt" host-loop-of host-vows)
         (only-in "../../private/promise.rkt" session-vow-listen!)
         (only-in "../../private/pump.rkt" host-wait-until)
         (only-in "../../private/session/state.rkt" session-async)
         (only-in "../../private/turn.rkt" park)
         (only-in "../../private/vat.rkt" vat-cells)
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
            (cons 'session-send-redeeming (lambda () (session-send-redeeming dialed sink 'ask)))
            (cons 'session-resolve (lambda () (session-resolve dialed sink)))
            (cons 'session-fetch (lambda () (session-fetch dialed "sink")))
            (cons 'session-enliven
                  (lambda () (session-enliven dialed "ocapn://127.0.0.1%3A1.tcp/s/c3Zj")))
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
      ;; The refusal comes before any look at the session, so a closed one is
      ;; refused the same way.
      (void (within 5 "the session close" (lambda () (session-close! dialed))))
      (for ([call (in-list (list (lambda () (session-fetch dialed "sink"))
                                 (lambda () (session-enliven dialed "not a locator"))))])
        (define code (in-turn here (lambda () (code-of call))))
        (expect (equal? code ERR-INVALID-ARGUMENT)
                (format "a fetch on a closed session answered ~s inside a turn" code)))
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

;; Section: a wait that could start work first is refused before that work. The
;; behavior runs on another Host, so the session's own Host would accept it.
(let ()
  (define here (make-fresh-host))
  (define (expect-refused! what thunk)
    (define code (in-turn here (lambda () (code-of thunk))))
    (expect (equal? code ERR-INVALID-ARGUMENT) (format "~a inside a turn answered ~s" what code)))
  (define asked 0)
  (with-socket-pair
    #:sink (lambda (_exporter) (lambda _ (set! asked (add1 asked)) #t))
    (lambda (dialed dialer sink _partner _out)
      (define proxy (session-caretaker dialed sink))
      (expect-refused! "a send to a local proxy" (lambda () (session-send dialed proxy 'ask)))
      (expect-refused! "the resolution of a far capability" (lambda () (session-resolve dialed sink)))
      (expect (zero? (hash-count (host-vows dialer))) "a refused call left a vow")
      (expect (equal? #t (within 5 "a later send" (lambda () (session-send dialed proxy 'ask))))
              "a send through the proxy did not answer")
      (expect (= asked 1) (format "the partner was asked ~s times" asked))
      (void (within 5 "the Host close" (lambda () (host-close! dialer))))))
  (define server (listen "127.0.0.1" 0))
  (define session (open-test-session (tcp-locator "127.0.0.1" (server-port server))))
  (define hook (async-connection-serve-hook (session-async session)))
  (define serve! (unbox hook))
  (define announced 0)
  (set-box! hook (lambda () (set! announced (add1 announced)) (serve!)))
  (define settled (session-send-promise session (session-spawn session (lambda (_bcom) (lambda _ 'now))) 'go))
  (expect-refused! "the await of a settled vow" (lambda () (session-await session settled)))
  (define fetching (host-send-promise here (host-spawn here (lambda _ (host-defer-turn here) (void))) 'park))
  (expect-refused! "the await of a pending vow" (lambda () (session-await session fetching)))
  (expect (zero? announced) "a refused await announced that the session is served")
  (server-close! server)
  (void (within 5 "the Host close" (lambda () (host-close! here)))))
(printf "racket test OK: a refused wait has started nothing\n")

;; Section: the raw netlayer calls that park their thread are refused too, and the
;; netlayer still works.
(let ()
  (define m (make-fresh-host))
  (define nl (make-netlayer))
  (define lst (netlayer-listen nl "127.0.0.1" 0))
  (define near (make-inproc-netlayer))
  (define meeting (inproc-netlayer-listen near "behavior-turns"))
  (define peer (inproc-netlayer-connect near "behavior-turns"))
  (for ([call (in-list
               (list (cons 'listener-accept (lambda () (listener-accept lst)))
                     (cons 'netlayer-release! (lambda () (netlayer-release! nl)))
                     (cons 'inproc-connection-read-frame
                           (lambda () (inproc-connection-read-frame peer)))
                     (cons 'inproc-connection-release!
                           (lambda () (inproc-connection-release! peer)))))])
    (define code (in-turn m (lambda () (code-of (cdr call)))))
    (expect (equal? code ERR-INVALID-ARGUMENT)
            (format "~a inside a turn answered ~s" (car call) code)))
  (define accepting (thread (lambda () (connection-release! (listener-accept lst)))))
  (define cn (netlayer-connect nl "127.0.0.1" (listener-port lst)))
  (await "an accept after a refused one" accepting)
  (for ([call (in-list
               (list (cons 'netlayer-connect
                           (lambda () (netlayer-connect nl "127.0.0.1" (listener-port lst))))
                     (cons 'connection-read-frame (lambda () (connection-read-frame cn)))
                     (cons 'connection-write-frame!
                           (lambda () (connection-write-frame! cn #"frame")))))])
    (define code (in-turn m (lambda () (code-of (cdr call)))))
    (expect (equal? code ERR-INVALID-ARGUMENT)
            (format "~a inside a turn answered ~s" (car call) code)))
  (connection-release! cn)
  (void (within 5 "the netlayer release" (lambda () (netlayer-release! nl))))
  ;; The refused release has not shut the connection down.
  (define other-end (within 5 "the in-process accept" (lambda () (inproc-listener-accept meeting))))
  (inproc-connection-write-frame! other-end #"still open")
  (define frame (within 5 "the in-process read" (lambda () (inproc-connection-read-frame peer))))
  (expect (equal? frame #"still open") (format "the in-process read answered ~s" frame))
  (void (within 5 "the in-process release" (lambda () (inproc-netlayer-release! near))))
  (void (within 5 "the Host close" (lambda () (host-close! m)))))
(printf "racket test OK: a behavior is refused the waits of a raw netlayer\n")

;; Section: a behavior reached through a caretaker runs in the same turn as one
;; called directly. Its waits are refused, its error breaks the answer, and a
;; thread it starts can be broken. The waits are for things that have happened, so
;; one that is not refused returns here where a longer one would freeze the process.
(with-socket-pair
  (lambda (dialed dialer _sink _partner _out)
    (define broken (make-semaphore 0))
    (define started #f)
    (define elsewhere (make-fresh-host))
    (define behind
      (session-spawn
       dialed
       (lambda (_bcom)
         (lambda (method)
           (case method
             [(wait) (code-of (lambda () (host-wait-until elsewhere (lambda () #t) 'behind)))]
             [(raise) (error "its own words")]
             [(start)
              (set! started
                    (thread (lambda ()
                              (with-handlers ([exn:break? (lambda (_) (semaphore-post broken))])
                                (sync never-evt)))))
              #t]
             [else #t])))))
    (define proxy (session-caretaker dialed behind))
    (define (ask method)
      (within 5 (format "the ~a turn" method) (lambda () (host-send dialer proxy method))))
    (define code (ask 'wait))
    (expect (equal? code ERR-INVALID-ARGUMENT)
            (format "a wait behind a caretaker answered ~s" code))
    (define raised (ask 'raise))
    (expect (and (exn:fail:glowcap? raised)
                 (equal? (exn:fail:glowcap-code raised) ERR-BROKEN)
                 (regexp-match? #rx"its own words" (exn-message raised)))
            (format "an error behind a caretaker answered ~s" raised))
    (expect (equal? #t (ask 'start)) "the turn that starts a thread did not answer")
    (sync-idle!)
    (break-thread started)
    (await "the break of a thread started behind a caretaker" broken)
    (for ([m (in-list (list elsewhere dialer))])
      (void (within 5 "the Host close" (lambda () (host-close! m)))))))
(printf "racket test OK: a behavior behind a caretaker runs like one called directly\n")

;; Section: an actor whose registration is refused leaves its session's vat as it
;; was, and so does one whose constructor raises.
(with-socket-pair
  (lambda (dialed dialer _sink _partner _out)
    (define here (make-fresh-host))
    (define cells (vat-cells (session-vat dialed)))
    (define before (hash-count cells))
    (define target (session-spawn dialed (lambda (_bcom) (lambda _ #t))))
    (define hosted (hash-count cells))
    (expect (= hosted (add1 before)) "a spawned actor is not in its vat")
    (define let-go! (hold-host-lock dialer))
    (define codes
      (in-turn here
               (lambda ()
                 (for/list ([mint (in-list
                                   (list (lambda () (session-spawn dialed (lambda (_bcom) void)))
                                         (lambda () (session-publish dialed "busy" (lambda (_bcom) void)))
                                         (lambda () (session-caretaker dialed target))
                                         (lambda () (session-attenuate dialed target '(ask)))))])
                   (code-of mint)))))
    (let-go!)
    (expect (equal? codes (list WOULD-BLOCK WOULD-BLOCK WOULD-BLOCK WOULD-BLOCK))
            (format "spawns on a busy Host answered ~s" codes))
    (with-handlers ([exn:fail? void])
      (session-spawn dialed (lambda (_bcom) (error "never built"))))
    (expect (= hosted (hash-count cells))
            (format "refused spawns left ~s actors" (- (hash-count cells) hosted)))
    (for ([m (in-list (list here dialer))])
      (void (within 5 "the Host close" (lambda () (host-close! m)))))))
(printf "racket test OK: a refused spawn leaves no actor behind\n")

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

;; Section: `connect-onion` is refused before it opens a loop or installs its
;; provider, whether or not the caller supplies the Host. No Tor is running, and
;; the refusal needs none.
(let ()
  (define here (make-fresh-host))
  (define shared (make-fresh-host))
  (define partner (onion-locator "wy46gxdweyqn5m7ntzwlxinhdia2jjanlsh37gxklwhfec7yxqr4k3qd"))
  (define (connect . host)
    (code-of (lambda ()
               (connect-onion partner #:socks "127.0.0.1:1"
                              #:host (and (pair? host) (car host))))))
  (for ([call (in-list (list connect (lambda () (connect shared))))])
    (define code (in-turn here call))
    (expect (equal? code ERR-INVALID-ARGUMENT)
            (format "connect-onion inside a turn answered ~s" code)))
  (expect (not (host-loop-of shared)) "a refused connect-onion opened a loop on its Host")
  (for ([m (in-list (list here shared))])
    (void (within 5 "the Host close" (lambda () (host-close! m))))))
(printf "racket test OK: a behavior is refused connect-onion with nothing installed\n")

;; Section: a wait reached in atomic mode is refused even where no turn runs.
(let ()
  (define code (code-of (lambda () (call-as-atomic (lambda () (park 'here (make-semaphore 0)))))))
  (expect (equal? code ERR-INVALID-ARGUMENT) (format "a wait in atomic mode answered ~s" code)))
(printf "racket test OK: a wait in atomic mode is refused\n")
