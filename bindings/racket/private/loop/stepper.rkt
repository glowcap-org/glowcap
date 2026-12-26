#lang racket/base
;; The Racket-owned driver loop state and event-driving authority. Transport
;; packages compose around this module; it owns the one stepping thread, event
;; queue projection, and failure fanout.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/port
         racket/lazy-require
         racket/random
         "../constants.rkt"
         "../abi-value.rkt"
         "../ffi-driver.rkt"
         "../driver-failure.rkt"
         "../errors.rkt"
         "../atomic.rkt"
         "../value.rkt"
         "../locator.rkt"
         "../vat.rkt"
         (combine-in "../host.rkt" "../host/state.rkt")
         "../trace.rkt"
         "../trampoline.rkt"
         "../host-action-gen.rkt"
         "../kept-thread.rkt"
         "../async.rkt"
         "../pump.rkt"
         "../action.rkt"
         "../promise.rkt"
         (combine-in "../session.rkt" "../session/state.rkt")
         "../transport.rkt"
         "../callback.rkt"
         "accept-queue.rkt"
         "dial-waiter.rkt")

(lazy-require
 ["../gc.rkt"
  (host-gc-pending?)])

(provide (struct-out driver-loop)
         (struct-out loop-listener)
         accepts-terminal
         driver-loop-start!
         loop-background-failed!
         driver-loop-add-provider!
         driver-loop-has-transport?
         check/driver
         loop-running?
         note-driver-closed-session!
         loop-ffi-live?
         call-with-live-loop
         loop-drain!
         take-ready-events!
         settle-dial-waiter!
         operation-options->c
         settle-listener!
         listener-ready!
         listener-failed!
         listener-closed-exn
         loop-step-wait-ms
         loop-session-release!
         loop-claim-reference-exporter)

;; ── Errors ───────────────────────────────────────────────────────────────────

;; The driver archive's own thread-local last-error slot, symbol-disjoint from
;; the `glowcap_host_*` family's even though one library carries both.
(define (driver-last-error) (read-last-error glowcap_driver_last_error))

;; The driver archive's typed cause for the call that just failed.
(define (driver-last-error-cause)
  (define raw (make-GlowcapBreakCause 0 0 0))
  (glowcap_driver_last_error_cause raw)
  (define fields (break-cause-fields<-c raw))
  (or (apply break-cause-from-fields fields) fields))

(define (check/driver code) (check-with code driver-last-error driver-last-error-cause))

;; ── The loop ─────────────────────────────────────────────────────────────────

;; One stepping driver loop over one multi-session host. `handle` is the
;; GlowcapDriverLoop*; `host` is the adopted wrapper `host` whose
;; `driver-loop` field points back here; `event-buf` is the one reused
;; `_GlowcapDriverEvent` pop
;; target (views die at the next pop, so decode copies out immediately);
;; `dials` maps an admitted operation's id to its waiter; `listeners` owns the
;; setup event and accepted-session queue for each listener; `closed-ptrs` records a
;; SESSION_CLOSED handle no wrapper had claimed yet, retaining its exact failure
;; (or #t) so the later wrap retires and releases it; `state` is binding lifetime only:
;; open, retiring while the FFI driver owns the session barrier, stopping
;; while teardown joins the park thread, or released after the handle is freed.
(struct driver-loop
  ([handle #:mutable]
   [host #:mutable]
   event-buf
   dials
   listeners
   closed-ptrs
   state
   [failure #:mutable]
   stop-sema
   [park-thread #:mutable]
   [fd #:mutable]))

;; Listener construction is an event, not a ready value. The driver mints the
;; stable id synchronously, but this object settles only when the event queue
;; reports LISTENER_READY, LISTENER_FAILED, or an explicit cancellation.
;; `closing` is #f or the last close (`listeners.rkt`).
(struct loop-listener
  (lp id settled outcome state accepts [closing #:auto #:mutable])
  #:transparent
  #:property prop:evt
  (lambda (listener)
    (handle-evt
     (semaphore-peek-evt (loop-listener-settled listener))
     (lambda (_) (unbox (loop-listener-outcome listener))))))

;; Wakes every parked accept when the loop closes, so a server iteration ends
;; instead of waiting on a queue nothing will ever feed again.
(define accepts-terminal (gensym 'loop-accepts-closed))

(define (loop-running? lp)
  (memq (unbox (driver-loop-state lp)) '(open retiring)))

(define (loop-ffi-live? lp)
  (not (eq? (unbox (driver-loop-state lp)) 'released)))

;; Run `proc` on the loop's FFI handle under the Host lock, the lock the
;; release worker holds while it frees the loop. Liveness is read inside that
;; lock, so a release on another thread either finishes first and this call
;; refuses with ERR-CLOSED, or waits until `proc` returns. Every FFI call on a
;; loop-owned handle from a thread other than the joined park thread goes
;; through here.
(define (call-with-live-loop lp who proc)
  (define (refuse) (raise-glowcap who ERR-CLOSED "the driver loop has been released"))
  (call-with-host*
   (driver-loop-host lp)
   refuse
   (lambda ()
     (unless (loop-ffi-live? lp) (refuse))
     (proc (driver-loop-handle lp)))))

(define (run-loop-failure-effect! m effect)
  (with-handlers ([raised-failure?
                   (lambda (error)
                     (record-host-runtime-failure! m error)
                     (void))])
    (effect)))

;; A failed background drain is one terminal binding outcome. Complete every
;; waiter before the existing Host worker releases the loop-owned graph.
(define (loop-background-failed! lp error)
  (define state (driver-loop-state lp))
  (define claimed?
    (let claim ()
      (case (unbox state)
        [(open) (if (box-cas-strong! state 'open 'failed) #t (claim))]
        [(retiring) (if (box-cas-strong! state 'retiring 'failed) #t (claim))]
        [(failed stopping released) #f])))
  (when claimed?
    (set-driver-loop-failure! lp error)
    (define m (driver-loop-host lp))
    ;; The loop owns its park and retirement threads. Their first exact
    ;; failure therefore belongs to the adopted Host's explicit close barrier,
    ;; even when automatic teardown reaches that barrier before its caller.
    (record-host-runtime-failure! m error)
    (dynamic-wind
     void
     (lambda ()
       ;; One ill-behaved settlement must not strand its siblings. Secondary
       ;; failures enter the same first-failure latch but cannot replace the
       ;; loop failure that caused this terminal sweep.
       (for ([operation-id (in-list (hash-keys (driver-loop-dials lp)))])
         (run-loop-failure-effect!
          m
          (lambda ()
            (settle-dial-waiter! lp operation-id (cons 'error error)))))
       ;; A listener close removes its entry outside the Host lock, so walk a
       ;; snapshot.
       (for ([listener (in-list (hash-values (driver-loop-listeners lp)))])
         (run-loop-failure-effect!
          m
          (lambda ()
            (settle-listener! listener error 'failed)
            (accept-queue-put! (loop-listener-accepts listener) error))))
       (hash-clear! (driver-loop-listeners lp))
       (run-loop-failure-effect!
        m
        (lambda ()
          (with-host-drain m
            (lambda ()
              (for ([c (in-hash-values (host-sessions m))])
                (retain-partner-abort! c)
                (run-loop-failure-effect! m (lambda () (loop-owner-failed! c error))))
              (define fires '())
              (for ([vow-id (in-list (hash-keys (host-vows m)))])
                (run-loop-failure-effect!
                 m
                 (lambda ()
                   (set! fires
                         (host-owe-all!
                          m (settle-vow! m vow-id (cons 'failed error)) fires)))))
              (drain-effects (reverse fires) #f #t #f))))))
     (lambda ()
       ;; Publication and release cannot be skipped by a secondary failure or
       ;; a break landing during the terminal sweep.
       (parameterize-break
        #f
        (host-bump-progress! m)
        (semaphore-post (driver-loop-stop-sema lp))
        (host-release-after-ffi-close/async! m))))))

;; ── Transport providers ─────────────────────────────────────────────────────

;; Provider packages are generic to the loop; private implementation tables
;; stay behind the archive ABI.
(define (driver-loop-add-provider! lp package)
  (define-values (code failure)
    (call-with-live-loop
     lp 'driver-add-provider
     (lambda (handle)
       (call/driver-failure
        'driver-add-provider
        (lambda (out) (glowcap_driver_add_provider handle package out))))))
  (when failure (raise failure))
  (void))

(define (driver-loop-has-transport? lp transport)
  (define name (string->bytes/utf-8 transport))
  (define present (make-bytes 1 0))
  (call-with-live-loop
   lp 'driver-has-transport
   (lambda (handle)
     (check/driver
      (glowcap_driver_has_transport handle name (bytes-length name) present))))
  (not (zero? (bytes-ref present 0))))

;; ── Parking and stepping ─────────────────────────────────────────────────────

;; Arm the readiness descriptor and stand up the park thread. From here the
;; loop steps whenever FFI work is ready, with no verb in flight. The thread is
;; kept, because every thread that shares the Host waits on its steps and the
;; Host's release joins it. Behaviors run on it, so what they open still belongs
;; to the caller's custodian.
(define (driver-loop-start! lp)
  (unless (driver-loop-fd lp)
    (define-values (rc fd)
      (call-with-live-loop lp 'driver-loop-start glowcap_driver_readiness_fd))
    (check/driver rc)
    (define custodian (current-custodian))
    (call-as-atomic
     (lambda ()
       (set-driver-loop-fd! lp fd)
       (set-driver-loop-park-thread!
        lp (kept-thread (lambda () (park-run lp)) #:creates-under custodian))))))

;; The park thread: sleep on the readiness fd (the place's rktio poller wakes
;; the semaphore when it is readable, so every other green thread keeps
;; running), and on each wake run the ordinary drain (GC, parked releases,
;; one zero-timeout step, the event dispatch, the post-lock effects, and the
;; progress bump every parked pump waits on). Descriptor readiness advances
;; I/O; the timeout comes from the FFI driver's complete nearest-deadline
;; calculation, so Racket never re-encodes which operation needs a clock.
(define (park-run lp)
  (define m (driver-loop-host lp))
  (define fd (driver-loop-fd lp))
  (let loop ()
    (when (loop-running? lp)
      (with-handlers ([exn:fail:loop-drive?
                       (lambda (error) (loop-background-failed! lp error))]
                      [converts-to-broken?
                       (lambda (error) (loop-background-failed! lp error))])
        (drain-host! m))
      (when (loop-running? lp)
        (define sema (unsafe-file-descriptor->semaphore fd 'read))
        (unless sema
          (error 'glowcap-loop "the loop readiness fd cannot be registered for polling"))
        (define stop (semaphore-peek-evt (driver-loop-stop-sema lp)))
        (define progress (pump-wake-evt m))
        ;; Snapshot progress before testing the queue. An enqueue before the
        ;; snapshot leaves `host-gc-pending?` true; one after it posts this exact
        ;; generation. Either way the owner cannot sleep past finalizer work.
        (unless (host-gc-pending? m)
          (define wait-ms (loop-step-wait-ms lp))
          (if (negative? wait-ms)
              (sync sema stop progress)
              (sync/timeout (/ wait-ms 1000.0) sema stop progress)))
        (loop))))
  ;; After an FFI release the fd is gone (release-from-a-fire deregisters
  ;; it first, in `loop-prestop!`'s self arm); deregister only a live one.
  (when (loop-ffi-live? lp)
    (unsafe-file-descriptor->semaphore fd 'remove)))

;; The loop arm of `drain-host-actions!` (installed below): bracketed
;; zero-timeout steps plus event drains, under the host lock the caller already
;; holds, until the loop is idle or the pass reaches BINDING-LOOP-STEP-BURST.
;; A partner or a local actor that keeps every step productive would
;; otherwise hold the lock, and a waiting verb reads its answer only between
;; drains. A pass that stops at the bound posts the loop's wake, so the park
;; thread runs the next one. Mid-turn there is no step: behaviors fire inside the
;; enclosing step, and everything a turn enqueued surfaces when it unwinds
;; into this same drain. A released loop drains nothing. The pass counts as
;; productive when a step observed work, a callback ran, or a parked release did,
;; even with no event: a behavior that fired inside a step may have changed what a
;; waiter watches.
;;
;; The pass is the locked half of `with-host-drain`, so a kill cannot part a step
;; from the events it queued. That matters because the readiness descriptor
;; promises nothing about a queued event nobody took.
(define (loop-drain! m lp)
  (cond
    [(or (inside-turn?) (not (loop-running? lp))) no-drain-effects]
    [else
     (with-handlers ([exn:fail:glowcap? raise-loop-drive])
       ;; Before a kicked step: parked releases first (a behavior that closed
       ;; its session mid-turn parked the C free), so the step never runs a
       ;; wire the binding has already condemned.
       (define released? (host-drain-parked-releases! m))
       (define callback-failure #f)
       (define stepped? #f)
       (define-values (called-back? fx)
         (call-noting-callbacks
          (lambda ()
            (parameterize ([current-deliver-owner (driver-loop-host lp)])
              (let step-loop ([fx no-drain-effects] [steps 0])
                (cond
                  [(= steps BINDING-LOOP-STEP-BURST)
                   (check/driver (glowcap_driver_wake (driver-loop-handle lp)))
                   fx]
                  [else
                   ;; The step is the deliver: behaviors fire inside it, and
                   ;; the trampoline latches their turns to this loop's wrapper
                   ;; host through the carrier. A callback failure ends the
                   ;; drain once the step has finished and its events are
                   ;; taken, and it travels with their effects. The wake has the
                   ;; park thread step on.
                   (define-values (latched rc)
                     (call-latching-callbacks
                      (lambda () (glowcap_driver_step (driver-loop-handle lp) 0))))
                   (cond
                     [latched
                      (set! callback-failure latched)
                      (check/driver (glowcap_driver_wake (driver-loop-handle lp)))
                      (host-drain-parked-releases! m)
                      (merge-drain-effects fx (take-ready-events! m lp))]
                     [(= rc WOULD-BLOCK) fx]
                     [else
                      (check/driver rc)
                      (set! stepped? #t)
                      ;; A behavior may have parked its own session release
                      ;; during this step. Retire it before another wire turn
                      ;; can run.
                      (host-drain-parked-releases! m)
                      (step-loop (merge-drain-effects fx (take-ready-events! m lp))
                                 (add1 steps))])]))))))
       (drain-effects (drain-effects-fires fx) (drain-effects-resume fx)
                      (or released? stepped? called-back? (drain-effects-popped? fx))
                      callback-failure))]))

;; These records give every event field a name at the binding boundary. In
;; particular, operation ids and listener ids are different namespaces even
;; though both are carried by the same C record.
(struct driver-event-opened (operation-id session) #:transparent)
(struct driver-event-open-failed (operation-id failure) #:transparent)
(struct driver-event-listener-ready (listener-id) #:transparent)
(struct driver-event-listener-failed (listener-id failure) #:transparent)
(struct driver-event-accepted (listener-id session) #:transparent)
(struct driver-event-session-closed (session failure) #:transparent)
(struct driver-event-completion (action) #:transparent)

(define (decode-driver-event ev)
  (define kind (GlowcapDriverEvent-kind ev))
  (cond
    [(= kind DRIVER-EVENT-OPENED)
     (driver-event-opened (GlowcapDriverEvent-operation-id ev)
                          (GlowcapDriverEvent-session ev))]
    [(= kind DRIVER-EVENT-OPEN-FAILED)
     (driver-event-open-failed
      (GlowcapDriverEvent-operation-id ev)
      (driver-failure<-event ev))]
    [(= kind DRIVER-EVENT-LISTENER-READY)
     (driver-event-listener-ready (GlowcapDriverEvent-listener-id ev))]
    [(= kind DRIVER-EVENT-LISTENER-FAILED)
     (driver-event-listener-failed
      (GlowcapDriverEvent-listener-id ev)
      (driver-failure<-event ev))]
    [(= kind DRIVER-EVENT-ACCEPTED)
     (driver-event-accepted (GlowcapDriverEvent-listener-id ev)
                            (GlowcapDriverEvent-session ev))]
    [(= kind DRIVER-EVENT-SESSION-CLOSED)
     (driver-event-session-closed
      (GlowcapDriverEvent-session ev)
      (and (not (= (GlowcapDriverEvent-primary-result ev) OK))
           (driver-failure<-event ev)))]
    [(= kind DRIVER-EVENT-COMPLETION)
     (driver-event-completion (host-decode-action!
                               (GlowcapDriverEvent-action ev) arg<-c))]
    [else
     (raise-glowcap 'glowcap-loop ERR-INTERNAL
                    "ABI returned unknown loop event kind ~a" kind)]))

;; Take every event the driver has ready and dispatch it, returning the fires
;; that wait for the Host lock to release. The driver no longer holds an event it
;; handed over, so the caller's atomic section covers its dispatch. The driver is
;; not stepped, which keeps a listener close to the events already committed before
;; it.
(define (take-ready-events! m lp)
  (define ev (driver-loop-event-buf lp))
  (let loop ([fires '()] [popped? #f])
    (define rc (glowcap_driver_next_event (driver-loop-handle lp) ev))
    (cond
      [(= rc WOULD-BLOCK) (drain-effects (reverse fires) #f popped? #f)]
      [else
       (check/driver rc)
       (loop (dispatch-event! m lp (decode-driver-event ev) fires) #t)])))

;; Dispatch one event and return the fires, newest first, with its own added:
;; settle listeners and dead-session retirement, the split the byte-fed drain
;; keeps. Nothing here may block.
(define (dispatch-event! m lp e fires)
  (cond
    [(driver-event-opened? e)
     (define operation-id (driver-event-opened-operation-id e))
     (define ptr (driver-event-opened-session e))
     (define w (settle-dial-waiter! lp operation-id (cons 'ok ptr)))
     (if w
         (hold-opened-session! m w ptr (lambda (ptr) (loop-session-release! lp ptr)))
         (loop-session-release! lp ptr))
     fires]
    [(driver-event-open-failed? e)
     (settle-dial-waiter! lp
                          (driver-event-open-failed-operation-id e)
                          (list 'fail (driver-event-open-failed-failure e)))
     fires]
    [(driver-event-listener-ready? e)
     (listener-ready! lp (driver-event-listener-ready-listener-id e))
     fires]
    [(driver-event-listener-failed? e)
     (listener-failed! lp
                       (driver-event-listener-failed-listener-id e)
                       (driver-event-listener-failed-failure e))
     fires]
    [(driver-event-accepted? e)
     (define listener
       (hash-ref (driver-loop-listeners lp)
                 (driver-event-accepted-listener-id e) #f))
     (define ptr (driver-event-accepted-session e))
     (cond
       [listener (accept-queue-put! (loop-listener-accepts listener) ptr)]
       [else
        ;; An ACCEPTED handle always has an owner. The FFI close
        ;; contract makes this unreachable after an orderly listener
        ;; drain; release and fail loudly if routing state regresses.
        (loop-session-release! lp ptr)
        (raise-glowcap 'glowcap-loop ERR-INTERNAL
                       "accepted session names unknown listener ~a"
                       (driver-event-accepted-listener-id e))])
     fires]
    [(driver-event-session-closed? e)
     (define ptr (driver-event-session-closed-session e))
     (define driver-fault (driver-event-session-closed-failure e))
     (define result (if driver-fault (driver-failure-primary-result driver-fault) OK))
     (define c (host-session-for-ptr m ptr))
     ;; A driver-side ProtocolAbort is the flat failure family. The Host
     ;; session still owns the exact local refusal member until release;
     ;; snapshot it before the retirement fire invalidates the handle.
     (define abort
       (and c (= result ERR-SESSION)
            (with-handlers ([raised-failure? (lambda (_error) #f)])
              (session-last-abort c))))
     (define failure
       (and (not (= result OK))
            (driver-failure-exn 'session driver-fault abort)))
     (cond
       [c
        ;; The pump's EOF choreography, one tier up: record local teardown,
        ;; then retire the dead handle post-lock. The FFI close already
        ;; broke the far vows and classified their FAIL completions.
        (cons (host-owe! m (note-driver-closed-session! c failure)) fires)]
       [else
        ;; No wrapper claimed this handle yet (queued for an
        ;; accept, or a loop-internal redeem leg). It stays valid until
        ;; released, so record the closure. The later wrap retires and
        ;; releases it (`wrap-loop-session`); the loop's release frees
        ;; handles no one ever wraps.
        (hash-set! (driver-loop-closed-ptrs lp)
                   (session-key ptr)
                   (or failure #t))
        fires])]
    [(driver-event-completion? e)
     (host-owe-all! m (settle-completion! m (driver-event-completion-action e)) fires)]))

;; Record that the driver closed `c`'s wire and return the post-lock fire that
;; retires its handle. Both the projection of SESSION_CLOSED to an existing
;; wrapper and the wrap of a session closed before any wrapper existed use it,
;; so a closed session is released exactly once whichever came first. Call it
;; under the host lock; run the fire after the lock is released.
(define (note-driver-closed-session! c failure)
  (when failure
    (set-box! (session-close-result c) failure)
    (record-session-wire-failure! c failure))
  (set-box! (session-closing-state c) #t)
  (set-box! (session-transport-lost? c) #t)
  (set-box! (async-connection-closed? (session-async c)) #t)
  (lambda (_settle!)
    (close-session-transport! c)
    (with-handlers ([raised-failure?
                     (lambda (error)
                       (record-session-wire-failure! c error)
                       (void))])
      (abandon-session! c))))

;; A COMPLETION carries the byte-fed queue's own SETTLE or FAIL shape; route
;; it through the same vow table. The core's FAIL result is authoritative.
(define (settle-completion! m action)
  (host-dispatch-action!
   action
   (hash
    'settle
    (lambda (act) (settle-vow! m (cadr act) (cons 'ok (caddr act))))
    'fail
    (lambda (act)
      (settle-vow! m
                   (cadr act)
                   (vow-failure-outcome (caddr act) (cadddr act) (list-ref act 4))))
    ;; The loop executes transport-shaped actions inside its steps and
    ;; forwards only completions, so every other kind here is a contract
    ;; break worth failing loud on.
    'dial (lambda (_a) (completion-kind-error 'dial))
    'cancel-dial (lambda (_a) (completion-kind-error 'cancel-dial))
    'flush (lambda (_a) (completion-kind-error 'flush))
    'close (lambda (_a) (completion-kind-error 'close))
    'need-gift-id (lambda (_a) (completion-kind-error 'need-gift-id))
    'resume (lambda (_a) (completion-kind-error 'resume)))))

(define (completion-kind-error kind)
  (raise-glowcap 'glowcap-loop ERR-INVALID-ARGUMENT
                 "a loop COMPLETION event carried a ~a action" kind))

;; Give an admitted dial its outcome. Returns its waiter, or #f when the caller
;; withdrew it.
(define (settle-dial-waiter! lp operation-id outcome)
  (define w (hash-ref (driver-loop-dials lp) operation-id #f))
  (hash-remove! (driver-loop-dials lp) operation-id)
  (when w (settle-dial! w outcome))
  w)

(define (operation-options->c who options)
  (cond
    [(not options) #f]
    [(transport-operation-options? options)
     (make-GlowcapTransportOperationOptions
      (transport-operation-options-data options)
      (transport-operation-options-size options))]
    [else
     (raise-argument-error who "transport-operation-options?" options)]))

(define (listener-closed-exn who)
  (make-glowcap-error ERR-CLOSED (format "~a: listener closed during setup" who)))

;; End a pending setup with `outcome`, answering whether this call ended it.
(define (settle-listener! listener outcome terminal-state)
  (cond
    [(box-cas-strong! (loop-listener-state listener) 'pending terminal-state)
     (set-box! (loop-listener-outcome listener) outcome)
     (semaphore-post (loop-listener-settled listener))
     #t]
    [else #f]))

(define (listener-ready! lp listener-id)
  (define listener (hash-ref (driver-loop-listeners lp) listener-id #f))
  (when listener
    ;; A close claims the pending state before asking the driver to cancel it.
    ;; A late committed READY is therefore ignored without reopening a closed
    ;; listener or exposing a handle the caller has already retired.
    (settle-listener! listener listener 'ready)))

(define (listener-failed! lp listener-id failure)
  (define listener (hash-ref (driver-loop-listeners lp) listener-id #f))
  (when listener
    (define error (driver-failure-exn 'listen failure #f))
    (define setup-failed?
      (settle-listener! listener error 'failed))
    (define active-failed?
      (and (not setup-failed?)
           (box-cas-strong! (loop-listener-state listener) 'ready 'failed)))
    (define closing-failed?
      (and (not setup-failed?) (not active-failed?)
           (box-cas-strong! (loop-listener-state listener) 'closing 'failed)))
    (when (or setup-failed? active-failed? closing-failed?)
      (when (or active-failed? closing-failed?)
        (set-box! (loop-listener-outcome listener) error)
        ;; A close may have claimed the listener before its setup settled.
        (semaphore-post (loop-listener-settled listener)))
      (hash-remove! (driver-loop-listeners lp) listener-id)
      (accept-queue-put! (loop-listener-accepts listener) error))))


;; How long a loop close driver may park before stepping again: milliseconds
;; until the nearest pending-work deadline, clamped at zero, or -1 when no
;; finite deadline is pending and readiness alone advances the loop. An
;; expiry takes effect only inside a step, so the timer arm of each driver
;; below is what applies it.
(define (loop-step-wait-ms lp)
  (define-values (rc wait-ms)
    (glowcap_driver_step_wait_ms (driver-loop-handle lp)))
  (check/driver rc)
  wait-ms)

;; A loop-owned session's release: through the loop, so the FFI tier
;; unhooks the wire it is polling. After FFI teardown the handles are
;; already freed with the loop; the guard keeps a straggling finalizer from
;; touching them.
(define (loop-session-release! lp ptr)
  (when (loop-ffi-live? lp)
    (check/driver (glowcap_driver_session_release (driver-loop-handle lp) ptr))
    (hash-remove! (driver-loop-closed-ptrs lp) (session-key ptr))))

(define (loop-claim-reference-exporter lp reference)
  (define-values (rc ptr)
    (call-with-live-loop
     lp 'claim-reference-exporter
     (lambda (handle) (glowcap_driver_claim_reference_exporter handle reference))))
  (check/driver rc)
  ptr)
