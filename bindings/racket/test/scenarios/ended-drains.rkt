#lang racket/base
;; A drain owns the work it took only until it ends, whether by a kill, a break,
;; or a raise, and even when its thread lives on. Each scenario ends one at a
;; chosen point and expects another thread to finish what it left exactly once.

(require "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         (only-in "../../private/abi-value.rkt" ref->c)
         (only-in "../../private/action.rkt" drain-host-actions!)
         "../../private/constants.rkt"
         (only-in "../../private/drain-effects.rkt"
                  call-deferring-drains drain-effects merge-drain-effects with-host-drain)
         (only-in "../../private/errors.rkt" check/host)
         (only-in "../../private/ffi-host.rkt" glowcap_host_close glowcap_host_send glowcap_host_tell)
         (only-in "../../private/host.rkt"
                  close-options grace-unspecified make-fresh-host)
         (only-in "../../private/host/state.rkt"
                  call-with-host host-loop-of host-bump-progress! host-ptr monotonic-ms)
         (only-in "../../private/loop/accept-queue.rkt" accept-queue-wait)
         (only-in "../../private/loop/stepper.rkt" driver-loop-dials driver-loop-listeners
                  loop-listener-accepts)
         (only-in "../../private/promise.rkt" adopt-minted-vow! session-vow-listen!)
         (only-in "../../private/pump.rkt" host-wait-until)
         "support.rkt"
         (only-in racket/tcp tcp-connect))

;; A vow on `m` with `listeners`, and the resolver that settles it.
(define (deferred-vow m . listeners)
  (define parked #f)
  (define actor
    (host-spawn m (lambda (_method . _args) (set! parked (host-defer-turn m)) (void))))
  (define v (host-send-promise m actor 'park))
  (for ([listener (in-list listeners)])
    (session-vow-listen! v (lambda (_value _broken?) (listener))))
  parked)

;; Settle a vow with two listeners and kill the thread that fires them inside
;; the first, so the second is an orphan that calls `second`.
(define (leave-orphan! m second)
  (define entered (make-semaphore 0))
  (define resolver
    (deferred-vow m (lambda () (semaphore-post entered) (sync never-evt)) second))
  (define firing (thread (lambda () (resolver-fulfill! resolver "late"))))
  (await "the first listener" entered)
  (kill-thread firing))

;; Section: a waiter adopts an orphan, and the turn its drain runs next breaks
;; it. The waiter catches the break and lives on, so nothing about its thread
;; says that it will not run the orphan.
(let ()
  (define m (make-fresh-host))
  (define ran (make-semaphore 0))
  (define adopter #f)
  (define breaks 0)
  (define breaker
    (host-spawn m (lambda (_method . _args)
                    (set! breaks (add1 breaks))
                    (break-thread adopter)
                    (void))))
  (leave-orphan! m (lambda () (semaphore-post ran)))
  (call-with-host
   m (lambda () (check/host (glowcap_host_tell (host-ptr m) (ref->c breaker) #f 0 #f 0))))
  (define caught (make-semaphore 0))
  (set! adopter
        (thread
         (lambda ()
           (with-handlers ([exn:break? (lambda (_) (semaphore-post caught) (sync never-evt))])
             (host-wait-until m (lambda () #f) 'ended-drains)))))
  (await "the break" caught)
  (define waiting
    (thread (lambda () (host-wait-until m (lambda () #f) 'ended-drains))))
  (await "the listener an ended drain had adopted" ran)
  (sync-idle!)
  (expect (and (= breaks 1) (not (sync/timeout 0 ran)))
          "the adopted listener or the turn before it ran twice")
  (kill-thread waiting)
  (kill-thread adopter)
  (void (within 5 "the Host close" (lambda () (host-close! m)))))
(printf "racket test OK: a drain that ends after adopting work gives it up again\n")

;; Section: a listener reads its vow's outcome under the Host lock before it
;; starts. A thread ended during that wait has not started it.
(for ([end! (in-list (list kill-thread break-thread))])
  (define m (make-fresh-host))
  (define entered (make-semaphore 0))
  (define go (make-semaphore 0))
  (define heard 0)
  (define resolver
    (deferred-vow m
                  (lambda () (semaphore-post entered) (semaphore-wait go))
                  (lambda () (set! heard (add1 heard)))))
  (define firing
    (thread (lambda ()
              (with-handlers ([exn:break? void]) (resolver-fulfill! resolver "late")))))
  (await "the first listener" entered)
  (define let-go! (hold-host-lock m))
  (semaphore-post go)
  (sync-idle!)
  (end! firing)
  (await "the end of the firing thread" firing)
  (let-go!)
  (within 5 "a wait after an ended settle"
          (lambda () (host-wait-until m (lambda () (= heard 1)) 'ended-drains)))
  (void (within 5 "the Host close" (lambda () (host-close! m))))
  (expect (= heard 1) (format "a listener that had not started ran ~a times" heard)))
(printf "racket test OK: a listener whose thread ends before it starts still runs\n")

;; Section: a thread is killed while it waits for the Host lock to cancel a dial.
;; The dial is still cancelled, so the Host close ends.
(let ()
  (define m (make-fresh-host))
  (define dialing (make-semaphore 0))
  (define cancelled (make-semaphore 0))
  (define hanging
    (make-byte-connector
     (list TRANSPORT-TCP)
     (lambda (_m _loc _timeout _introducer _pending)
       (semaphore-post dialing)
       (with-handlers ([exn:break? (lambda (e) (semaphore-post cancelled) (raise e))])
         (sync never-evt)))))
  (void
   (thread
    (lambda ()
      (with-handlers ([exn:fail? void])
        (host-enliven m "ocapn://127.0.0.1%3A1.tcp/s/c3Zj" #:connector hanging)))))
  (await "the dial" dialing)
  (define entered (make-semaphore 0))
  (define go (make-semaphore 0))
  (define options (close-options 'ended-drains 'cancel grace-unspecified))
  (define cancelling
    (thread
     (lambda ()
       (with-host-drain m
         (lambda ()
           (check/host (glowcap_host_close (host-ptr m) options (monotonic-ms)))
           (merge-drain-effects
            (drain-effects (list (lambda () (semaphore-post entered) (semaphore-wait go)))
                           #f #t #f)
            (drain-host-actions! m)))))))
  (await "the drain that cancels the dial" entered)
  (define let-go! (hold-host-lock m))
  (semaphore-post go)
  (sync-idle!)
  (expect (not (sync/timeout 0 cancelled)) "the dial was cancelled without the Host lock")
  (kill-thread cancelling)
  (let-go!)
  (define closed (thread (lambda () (host-close! m))))
  (await "the cancellation a killed drain owed" cancelled)
  (void (await "the Host close after a killed cancellation" closed)))
(printf "racket test OK: a killed drain leaves its dial cancellation to the next one\n")

;; Section: the library yields with turns still queued, and the draining thread is
;; killed in the listener it runs before it goes on. The only other thread waits
;; for a capability and has already drained once. It runs the turns.
(let ()
  (define m (make-fresh-host))
  ;; More turns than the library runs before it yields.
  (define turns 200)
  (define ran (make-semaphore 0))
  (define entered (make-semaphore 0))
  (define dialing (make-semaphore 0))
  (define hanging
    (make-byte-connector
     (list TRANSPORT-TCP)
     (lambda _ (semaphore-post dialing) (sync never-evt))))
  (define waiting
    (thread
     (lambda ()
       (with-handlers ([exn:fail? void])
         (host-enliven m "ocapn://127.0.0.1%3A1.tcp/s/c3Zj" #:connector hanging)))))
  (await "the dial" dialing)
  (define counting (host-spawn m (lambda _ (semaphore-post ran) (void))))
  (define answering
    (host-spawn m (lambda _ (for ([_ (in-range turns)]) (host-tell m counting 'count)) #t)))
  (sync-idle!)
  (define draining
    (thread
     (lambda ()
       (with-host-drain m
         (lambda ()
           (define-values (rc id)
             (glowcap_host_send (host-ptr m) (ref->c answering) #f 0 #f 0))
           (check/host rc)
           (define v (adopt-minted-vow! m #f id #f #f))
           (session-vow-listen! v (lambda _ (semaphore-post entered) (sync never-evt)))
           (drain-host-actions! m))))))
  (await "the listener before the rest of the turns" entered)
  (sync-idle!)
  (define before (let count ([n 0]) (if (semaphore-try-wait? ran) (count (add1 n)) n)))
  (expect (< before turns) "the library never yielded")
  (kill-thread draining)
  (for ([_ (in-range (- turns before))]) (await "a turn a killed drain left queued" ran))
  (sync-idle!)
  (expect (not (semaphore-try-wait? ran)) "a turn ran twice")
  (void (within 5 "the Host close" (lambda () (host-close! m))))
  (void (await "the end of the waiting thread" waiting)))
(printf "racket test OK: a killed drain leaves the library's queued turns to a waiter\n")

;; Section: a drain defers its effects to the end of its bracket, and a thread
;; started inside the bracket drains too. That thread runs its own effects at once,
;; because the bracket may end without looking for them.
(let ()
  (define m (make-fresh-host))
  (define order '())
  (define (note! name) (lambda () (set! order (cons name order))))
  (define (drain! name)
    (with-host-drain m (lambda () (drain-effects (list (note! name)) #f #t #f))))
  (call-deferring-drains
   m
   (lambda ()
     (drain! 'deferred)
     (void (await "the drain of a started thread" (thread (lambda () (drain! 'own))))))
   (note! 'between))
  (expect (equal? order '(deferred between own))
          (format "the effects ran as ~s" (reverse order)))
  (void (within 5 "the Host close" (lambda () (host-close! m)))))
(printf "racket test OK: a started thread runs the effects of its own drain\n")

;; Section: a Host is released while a thread fires one of two listeners, and that
;; thread is then killed. Nothing drains the Host again, and the second listener
;; still runs once.
(let ()
  (define m (make-fresh-host))
  (define entered (make-semaphore 0))
  (define ran (make-semaphore 0))
  (define resolver
    (deferred-vow m
                  (lambda () (semaphore-post entered) (sync never-evt))
                  (lambda () (semaphore-post ran))))
  (define firing (thread (lambda () (resolver-fulfill! resolver "late"))))
  (await "the first listener" entered)
  (void (within 5 "the Host close beside a running listener" (lambda () (host-close! m))))
  (expect (not (semaphore-try-wait? ran)) "the close ran a listener another drain still owned")
  (kill-thread firing)
  (await "the listener a killed drain owed a released Host" ran)
  (sync-idle!)
  (expect (not (semaphore-try-wait? ran)) "a listener ran twice after the release"))
(printf "racket test OK: a released Host still runs the listeners it owes\n")

;; Section: two threads wait on one byte-fed Host and something wakes both. Each
;; drains, finds nothing, and rests without waking the other.
(let ()
  (define m (make-fresh-host))
  (define waiters
    (for/list ([_ (in-range 2)])
      (thread (lambda () (host-wait-until m (lambda () #f) 'ended-drains)))))
  (sync-idle!)
  (host-bump-progress! m)
  (sync-idle!)
  (for-each kill-thread waiters)
  (void (within 5 "the Host close" (lambda () (host-close! m)))))
(printf "racket test OK: idle waiters on one Host do not wake each other\n")

;; Section: the only thread left waiting on the Host watches a session's end and
;; drives nothing. It still runs what a killed drain left.
(with-socket-pair
  (lambda (dialed dialer _sink _partner _out)
    (define ran (make-semaphore 0))
    (define watching (thread (lambda () (session-wait-closed dialed))))
    (sync-idle!)
    (leave-orphan! dialer (lambda () (semaphore-post ran)))
    (await "the listener behind a killed one, with only a passive waiter" ran)
    (void (within 5 "the Host close" (lambda () (host-close! dialer))))
    (await "the end of the passive waiter" watching)))
(printf "racket test OK: a passive waiter runs what a killed drain left\n")

(define (open-tcp-runtime)
  (open-runtime
   #:providers (list (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP))))))

;; Section: an accept is killed while it waits for the Host lock to wrap an
;; accepted session. The next accept answers that session.
(let ()
  (define server (listen "127.0.0.1" 0))
  (define runtime (open-tcp-runtime))
  (define dialed
    (runtime-connect runtime (tcp-locator "127.0.0.1" (server-port server))))
  (define listener
    (car (hash-values (driver-loop-listeners (host-loop-of (server-host server))))))
  (define queued (thread (lambda () (accept-queue-wait (loop-listener-accepts listener) #t))))
  (await "the accepted session" queued)
  (define let-go! (hold-host-lock (server-host server)))
  (define accepting (thread (lambda () (accept server))))
  (sync-idle!)
  (kill-thread accepting)
  (let-go!)
  (define session (within 5 "an accept after a killed one" (lambda () (accept server))))
  (expect (not (exn? session)) (format "an accept after a killed one answered ~s" session))
  (runtime-close! runtime)
  (server-close! server))
(printf "racket test OK: a killed accept leaves its session to the next one\n")

;; Section: a thread closing a server is killed while it waits for the Host lock.
;; The next close finishes, so the port closes and a parked accept ends.
(let ()
  (define server (listen "127.0.0.1" 0))
  (define port (server-port server))
  (define accepting
    (thread (lambda () (with-handlers ([exn:fail? void]) (accept server)))))
  (sync-idle!)
  (define let-go! (hold-host-lock (server-host server)))
  (define closing (thread (lambda () (server-close! server))))
  (sync-idle!)
  (kill-thread closing)
  (let-go!)
  (void (within 5 "the close after a killed closer" (lambda () (server-close! server))))
  (await "the end of a parked accept" accepting)
  (define dialed
    (with-handlers ([exn:fail:network? (lambda (_) #f)])
      (define-values (in out) (tcp-connect "127.0.0.1" port))
      (close-input-port in)
      (close-output-port out)
      #t))
  (expect (not dialed) "a server closed after a killed closer still listens"))
(printf "racket test OK: a killed server close leaves the close to the next caller\n")

;; Section: a dialing thread is killed before its handshake completes. The
;; session that opens afterward has no owner, so it is closed, and its partner
;; sees the end.
(let ()
  (define server (listen "127.0.0.1" 0))
  (define reached (make-semaphore 0))
  (define proceed (make-semaphore 0))
  (define-values (relay port)
    (start-sniffing-relay (server-port server) void
                          #:before-connect
                          (lambda () (semaphore-post reached) (semaphore-wait proceed))))
  (define runtime (open-tcp-runtime))
  (define dialing
    (thread (lambda () (runtime-connect runtime (tcp-locator "127.0.0.1" port)))))
  (await "the dial" reached)
  (expect (= 1 (hash-count (driver-loop-dials (host-loop-of (runtime-host runtime)))))
          "the dial was never admitted")
  (kill-thread dialing)
  (semaphore-post proceed)
  (define session (within 5 "the accept of an ownerless dial" (lambda () (accept server))))
  (expect (not (exn? session)) (format "the accept of an ownerless dial answered ~s" session))
  (define serving
    (thread (lambda () (with-handlers ([exn:fail? void]) (session-serve session)))))
  (await "the end of a session whose dialer was killed" serving)
  (runtime-close! runtime)
  (server-close! server))
(printf "racket test OK: a session whose dialer was killed is closed\n")
