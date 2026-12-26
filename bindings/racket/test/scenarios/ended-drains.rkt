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
                  call-with-host host-bump-progress! host-lock-waiter? host-loop-of host-ptr
                  host-vows monotonic-ms SECTION-ITEMS)
         (only-in "../../private/loop/accept-queue.rkt" accept-queue-wait)
         (only-in "../../private/gc.rkt" drain-host-gc! park-vow-release!)
         (only-in "../../private/loop/stepper.rkt" driver-loop-dials driver-loop-listeners
                  loop-background-failed! loop-listener-accepts next-failure-section)
         (only-in "../../private/promise.rkt" adopt-minted-vow! session-vow-id session-vow-listen!
                  session-vow-state)
         (only-in "../../private/pump.rkt" host-wait-until)
         (only-in "../../private/session/state.rkt" session-released? session-wire-failure)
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

(define (open-tcp-runtime)
  (open-runtime
   #:providers (list (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP))))))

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

;; Section: a listener does the one thing another thread waits for, and is killed
;; before it returns. Nothing else happens on the Host, and the waiter still looks
;; again.
(let ()
  (define m (make-fresh-host))
  (define entered (make-semaphore 0))
  (define done? #f)
  (define go (make-semaphore 0))
  (define resolver
    (deferred-vow m (lambda ()
                      (semaphore-post entered)
                      (semaphore-wait go)
                      (set! done? #t)
                      (sync never-evt))))
  (define firing (thread (lambda () (resolver-fulfill! resolver "late"))))
  (await "the listener" entered)
  (define waiting
    (thread (lambda () (host-wait-until m (lambda () done?) 'ended-drains))))
  (sync-idle!)
  (semaphore-post go)
  (sync-idle!)
  (expect (not (thread-dead? waiting)) "the waiter did not wait for the listener to end")
  (kill-thread firing)
  (await "the waiter behind a killed listener" waiting)
  (void (within 5 "the Host close" (lambda () (host-close! m)))))
(printf "racket test OK: a listener killed while it runs wakes the Host's waiters\n")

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
  (parameterize-break #f
    (call-deferring-drains
     m
     (lambda ()
       (drain! 'deferred)
       (void (await "the drain of a started thread" (thread (lambda () (drain! 'own))))))
     (note! 'between)
     #t))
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

;; Run `work` while another thread samples `(measure)`, and return each value that
;; thread saw. It never blocks, so the scheduler runs it whenever `work` leaves
;; atomic mode for long enough to give another thread a turn. Work done in one atomic
;; section leaves no sample between its start and its end. `work` starts only after
;; the first sample, so the sampler is running before anything can change.
(define (samples-during measure work)
  (define seen '())
  (define sampled (make-semaphore 0))
  (define sampling
    (thread (lambda ()
              (let loop ()
                (define now (measure))
                (when (null? seen) (semaphore-post sampled))
                (unless (and (pair? seen) (equal? now (car seen))) (set! seen (cons now seen)))
                (loop)))))
  (await "the first sample" sampled)
  (define before (car seen))
  (work)
  (kill-thread sampling)
  (expect (not (equal? before (measure))) "the work changed nothing the sampler reads")
  seen)

;; Section: a drain with much to do leaves atomic mode on the way, so other
;; threads run before it ends.
(let ()
  ;; Several times what one step of the driver runs.
  (define many 1000)
  (define (between? n) (< 0 n many))
  (define (expect-parted! what samples)
    (expect (ormap between? samples) (format "~a held every other thread until its end" what)))

  (define released (make-fresh-host))
  (define vows
    (let ([actor (host-spawn released (lambda _ (host-defer-turn released) (void)))])
      (for/list ([_ (in-range many)]) (host-send-promise released actor 'park))))
  (for ([v (in-list vows)])
    (park-vow-release! released (session-vow-id v) (box #t)))
  (expect-parted! "a drain of parked releases"
                  (samples-during (lambda () (hash-count (host-vows released)))
                                  (lambda () (drain-host-gc! released))))
  (expect (zero? (hash-count (host-vows released))) "a drain left a parked release")
  (expect (= many (length vows)) "a vow was collected early")
  (void (within 5 "the Host close" (lambda () (host-close! released))))

  (define runtime (open-tcp-runtime))
  (define m (runtime-host runtime))
  (define ran 0)
  (define counting (host-spawn m (lambda _ (set! ran (add1 ran)) (void))))
  (define fanning
    (host-spawn m (lambda _ (for ([_ (in-range many)]) (host-tell m counting 'count)) (void))))
  (expect-parted! "a drain of a driver loop"
                  (samples-during (lambda () ran)
                                  (lambda ()
                                    (host-tell m fanning 'fan)
                                    (host-wait-until m (lambda () (= ran many)) 'ended-drains))))
  (sync-idle!)
  (expect (= ran many) "a turn ran twice")

  ;; One session with each of three partners.
  (define servers (for/list ([_ (in-range 3)]) (listen "127.0.0.1" 0)))
  (define sessions
    (for/list ([server (in-list servers)])
      (runtime-connect runtime (tcp-locator "127.0.0.1" (server-port server)))))
  (define cut (exn:fail "cut" (current-continuation-marks)))
  (define heard 0)
  (define failing
    (let ([actor (host-spawn m (lambda _ (host-defer-turn m) (void)))])
      (for/list ([_ (in-range many)])
        (define v (host-send-promise m actor 'park))
        (session-vow-listen! v (lambda _ (set! heard (add1 heard))))
        v)))
  (sync-idle!)
  (define-values (first-sessions first-vows) (next-failure-section m))
  (expect (and (= 3 (length first-sessions))
               (for/and ([c (in-list sessions)]) (memq c first-sessions)))
          (format "a section fails ~s sessions of 3" (length first-sessions)))
  (expect (= SECTION-ITEMS (+ 3 (length first-vows))) "a section with room left out vows")
  (expect-parted! "a loop failure"
                  (samples-during (lambda () (hash-count (host-vows m)))
                                  (lambda () (loop-background-failed! (host-loop-of m) cut))))
  (expect (andmap (lambda (v) (pair? (session-vow-state v))) failing)
          "a loop failure left a vow pending")
  (sync-idle!)
  (expect (= heard many) (format "~s of ~s vow listeners heard the loop failure" heard many))
  (for ([c (in-list sessions)])
    (expect (and (session-released? c) (eq? cut (unbox (session-wire-failure c))))
            "a loop failure left a session without its cause"))
  (void (within 5 "the runtime close"
                (lambda () (with-handlers ([exn:fail? void]) (runtime-close! runtime)))))
  (for-each server-close! servers))
(printf "racket test OK: a long drain lets other threads run before it ends\n")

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
;; Nobody closes the server again. The accept parked before the close finishes it,
;; so the accept ends and the port closes.
(let ()
  (define server (listen "127.0.0.1" 0))
  (define port (server-port server))
  (define code #f)
  (define accepting
    (thread (lambda () (with-handlers ([exn:fail:glowcap? (lambda (e) (set! code (exn:fail:glowcap-code e)))])
                         (accept server)))))
  (sync-idle!)
  (define let-go! (hold-host-lock (server-host server)))
  (define closing (thread (lambda () (server-close! server))))
  (sync-idle!)
  (expect (host-lock-waiter? (server-host server) closing) "the closer did not stop at the Host lock")
  (kill-thread closing)
  (let-go!)
  (await "the end of a parked accept" accepting)
  (expect (equal? code ERR-CLOSED) (format "the parked accept answered ~s" code))
  (define dialed
    (with-handlers ([exn:fail:network? (lambda (_) #f)])
      (define-values (in out) (tcp-connect "127.0.0.1" port))
      (close-input-port in)
      (close-output-port out)
      #t))
  (expect (not dialed) "a server closed after a killed closer still listens")
  (void (within 5 "a close after the accept's" (lambda () (server-close! server)))))
(printf "racket test OK: a parked accept finishes the close of a killed closer\n")

;; Section: a listener that dials blocks the loop's own thread, so the dial is the
;; only wait left on the Host. It still runs what a killed drain left.
(let ()
  (define server (listen "127.0.0.1" 0))
  (define reached (make-semaphore 0))
  (define proceed (make-semaphore 0))
  (define-values (relay port)
    (start-sniffing-relay (server-port server) void
                          #:before-connect
                          (lambda () (semaphore-post reached) (semaphore-wait proceed))))
  (define runtime (open-tcp-runtime))
  (define m (runtime-host runtime))
  (define dialed (make-semaphore 0))
  (define ran (make-semaphore 0))
  (define locator (tcp-locator "127.0.0.1" port))
  (leave-orphan! m (lambda () (runtime-connect runtime locator) (semaphore-post dialed)))
  (await "the dial of the loop's own thread" reached)
  (sync-idle!)
  (leave-orphan! m (lambda () (semaphore-post ran)))
  (await "the listener behind a killed one, with only a dial waiting" ran)
  (expect (not (semaphore-try-wait? dialed)) "the dial settled before its partner answered")
  (semaphore-post proceed)
  (await "the dial" dialed)
  (runtime-close! runtime)
  (server-close! server))
(printf "racket test OK: a waiting dial runs what a killed drain left\n")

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
