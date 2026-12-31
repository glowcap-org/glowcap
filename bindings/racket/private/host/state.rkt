#lang racket/base
;; Internal: the Racket-owned state and mediation authority for a CapTP Host.
;; FFI close policy and Host verbs stay in ../host.rkt; this leaf owns only
;; binding state, serialization, diagnostics, loop selection, and registries.

(require ffi/unsafe
         ffi/unsafe/atomic
         "../constants.rkt"
         "../ffi-ocapn.rkt"
         "../ffi-host.rkt"
         "../errors.rkt"
         "../atomic.rkt"
         "../owned-lock.rkt"
         "owed-fires.rkt"
         "../finalizer-diagnostics.rkt"
         "../abi-value.rkt"
         "../transport.rkt"
         (only-in "../turn.rkt" current-turn turn-context-host))

(provide (all-defined-out))

;; How many queued items (parked releases, collector tokens, driver events, or
;; rows of a failure sweep) one atomic section handles before it lets other
;; threads run. The library gives itself the same 64 units of queued work before
;; it yields, so one section holds the scheduler about as long either way.
(define SECTION-ITEMS 64)

(define (monotonic-ms)
  (inexact->exact (floor (current-inexact-monotonic-milliseconds))))

;; The host. `ptr` is the GlowcapHost handle; `lock` is the reentrant host lock
;; every `glowcap_host_*` verb and action drain runs under;
;; `sessions` maps a session pointer's address to its live `session` (the FLUSH
;; action's routing table, and what keeps redeem-dialed exporter sessions
;; alive); `progress` boxes the generation semaphore pumps wait on. It is bumped
;; after every locked host operation, so a thread parked on one session
;; notices a settle another session's feed fired; `keep` strongly retains
;; every behavior closure registered with the host (a C trampoline stays alive
;; only while its Racket closure does); `vows` maps a host vow id to the
;; weak box for the `session-vow` awaiting it, filled at mint under the host
;; lock and settled by the drain's SETTLE/FAIL arms (`private/promise.rkt`). A
;; dropped pending wrapper can therefore reach its release finalizer; no
;; callback crosses the C boundary for a settlement. `redeem-reachability` is the
;; iroh posture a hint-less handoff give is redeemed under (starting at the
;; generated `IROH-REACH-REDEEM-DEFAULT`, Discovery;
;; `set-host-redeem-reachability!` lowers it for a relay-policy deployment);
;; `runtime-failure` is the first exception from Host-owned background work
;; (notably a redeemed exporter session's serve thread); `close-result` boxes
;; the terminal close outcome once release crosses
;; terminal state, so a repeated `host-close!` re-observes it (a finish grace
;; timeout included) instead of silently succeeding;
;; `released?` guards the handle against use after release; `driver-loop`
;; boxes the driver loop this host is adopted over (ADR-0024), or #f for a
;; byte-fed host. When set, the action drain, session release, and host
;; release all route through the loop via the hooks below; `owed` records the
;; post-lock work drains have taken and not yet run, and `gift-tickets` boxes
;; the NEED_GIFT_ID tickets taken and not yet answered, oldest first.
;; `drain-failing?` is true from a failed library drain until one succeeds, and
;; `retry-tick` boxes the semaphore the Host's one retry timer posts, or #f when no timer
;; runs. The memory alarm asks the core for its next deadline independently.
;;
;; A thread can be killed inside any table operation, and an `equal?`-based
;; table it was using then blocks every later caller. Each table here is keyed
;; by `eq?` or `eqv?`.
(struct host ([ptr #:mutable] context diagnostic-id seed lock sessions progress keep vows dial-workers redeem-reachability runtime-failure close-result released? codec captp-version features driver-loop connectors owed gift-tickets drain-failing? retry-tick memory-alarm))

;; The binding state of a live library Host nothing has used yet.
(define (make-host-state ptr context diagnostic-id seed codec captp-version features)
  (host ptr context diagnostic-id seed (make-owned-lock) (make-hasheqv)
        (box (make-semaphore 0)) (make-hasheq) (make-hasheqv) (make-hasheqv)
        (box IROH-REACH-REDEEM-DEFAULT) (box #f) (box #f) (box #f)
        codec captp-version features (box #f) (make-hasheq)
        (make-owed-fires) (box '()) (box #f) (box #f) (box #f)))

;; The alarm wakes on its deadline, on changed patience, or on cancellation.
;; Only the current alarm can enter the byte-fed pump.
(struct memory-alarm (due wake))

(define (host-cancel-memory-alarm! m)
  (define old (unbox (host-memory-alarm m)))
  (when old
    (set-box! (host-memory-alarm m) #f)
    (semaphore-post (memory-alarm-wake old))))

;; One exact primary plus the first exact consequence and total consequence
;; count. This is the binding attachment behind the shared diagnostic shape;
;; explicit Host close remains the deterministic observing barrier.
(struct terminal-failure-chain (primary secondary secondary-count) #:transparent)

(define (record-host-runtime-failure! m error)
  (let loop ()
    (define old (unbox (host-runtime-failure m)))
    (cond
      [(and old
            (or (eq? error (terminal-failure-chain-primary old))
                (eq? error (terminal-failure-chain-secondary old))))
       (terminal-failure-chain-primary old)]
      [else
       (define next
         (if old
             (terminal-failure-chain
              (terminal-failure-chain-primary old)
              (or (terminal-failure-chain-secondary old) error)
              (min #xffffffff
                   (add1 (terminal-failure-chain-secondary-count old))))
             (terminal-failure-chain error #f 0)))
       (if (box-cas-strong! (host-runtime-failure m) old next)
           (terminal-failure-chain-primary next)
           (loop))])))

(define (host-runtime-primary m)
  (define failure (unbox (host-runtime-failure m)))
  (and failure (terminal-failure-chain-primary failure)))

;; The driver loop this host is adopted over, or #f. The one branch point
;; every loop-aware seam reads.
(define (host-loop-of m) (unbox (host-driver-loop m)))

;; A Host remembers the profile it was minted with, so a surface that reuses
;; one (`open-runtime`, every listener) refuses an explicit codec, CapTP
;; version, or feature offer that differs from it instead of silently keeping
;; the Host's. `#f` for any knob means "the Host's own" and passes. With no
;; Host there is nothing to conflict with.
(define (check-host-profile-conflicts who m codec captp-version features)
  (when m
    (when (and codec (not (eq? codec (host-codec m))))
      (raise-glowcap who ERR-INVALID-ARGUMENT
                     "#:codec ~a conflicts with the Host's ~a"
                     codec (host-codec m)))
    (when (and captp-version (not (eq? captp-version (host-captp-version m))))
      (raise-glowcap who ERR-INVALID-ARGUMENT
                     "#:captp-version ~a conflicts with the Host's ~a"
                     captp-version (host-captp-version m)))
    (when (and features
               (not (= (feature-mask features) (feature-mask (host-features m)))))
      (raise-glowcap who ERR-INVALID-ARGUMENT
                     "#:features ~a conflicts with the Host's ~a"
                     features (host-features m)))))

;; A byte-fed Host is the owner of the explicit connector registry used by
;; handoff redemption. Registration is keyed by the locator's transport symbol
;; so a connector cannot accidentally answer for a different transport.
(define (host-register-connector! m connector)
  (unless (byte-connector? connector)
    (raise-argument-error 'host-register-connector! "byte-connector?" connector))
  (for ([transport (in-list (byte-connector-transports connector))])
    (hash-set! (host-connectors m) (string->symbol transport) connector))
  connector)

(define (host-connector-for m transport)
  (call-with-host m (lambda () (hash-ref (host-connectors m) (string->symbol transport) #f))))

(define failure-layers '#(core driver transport binding application-observer))
(define failure-scopes '#(process context host session listener transport operation))

(define (failure-symbol vocabulary index family)
  (if (< index (vector-length vocabulary))
      (vector-ref vocabulary index)
      (error 'glowcap "ABI returned unknown failure ~a: ~a" family index)))

(define (failure-text ptr len)
  (if (or (not ptr) (zero? len))
      ""
      ;; FFI diagnostic reports are validated and truncated at code-point
      ;; boundaries. Invalid text here is an ABI violation, not adapter data
      ;; that the binding may silently repair.
      (bytes->string/utf-8 (bytes<-c ptr len))))

(define (next-context-failure context)
  (define event
    (make-GlowcapFailureEvent FAILURE-EVENT-ABI-VERSION
                              (ctype-sizeof _GlowcapFailureEvent)
                              0 0 0 0 0 0 0 0 0 0
                              #f 0 #f 0 #f 0 #f 0 #f 0))
  (define-values (first required)
    (glowcap_context_next_failure context event #f 0))
  (cond
    [(= first WOULD-BLOCK) #f]
    [(= first ERR-BUFFER-TOO-SMALL)
     (define payload (out-immobile required))
     (define-values (rc _required)
       (glowcap_context_next_failure context event payload required))
     (check rc)
     (begin0
       (failure-event
        (GlowcapFailureEvent-sequence event)
        (GlowcapFailureEvent-dropped-before event)
        (failure-symbol failure-layers (GlowcapFailureEvent-layer event) 'layer)
        (failure-symbol failure-scopes (GlowcapFailureEvent-scope-kind event) 'scope)
        (GlowcapFailureEvent-scope-id event)
        (GlowcapFailureEvent-operation-id event)
        (GlowcapFailureEvent-primary-result event)
        (GlowcapFailureEvent-secondary-result event)
        (GlowcapFailureEvent-secondary-count event)
        (GlowcapFailureEvent-flags event)
        (failure-text (GlowcapFailureEvent-operation event)
                      (GlowcapFailureEvent-operation-len event))
        (failure-text (GlowcapFailureEvent-primary-name event)
                      (GlowcapFailureEvent-primary-name-len event))
        (failure-text (GlowcapFailureEvent-primary-message event)
                      (GlowcapFailureEvent-primary-message-len event))
        (failure-text (GlowcapFailureEvent-secondary-name event)
                      (GlowcapFailureEvent-secondary-name-len event))
        (failure-text (GlowcapFailureEvent-secondary-message event)
                      (GlowcapFailureEvent-secondary-message-len event)))
       (void/reference-sink payload))]
    [else (check first)]))

;; The Context outlives native Host release. Its reader shares the terminal lock.
(define (host-take-failures! m)
  (call-with-host/terminal
   m
   (lambda ()
     (let loop ([claimed '()])
       (define event (next-context-failure (host-context m)))
       (if event (loop (cons event claimed)) (reverse claimed))))))

(define (host-record-callerless-failure! m operation error
                                         #:layer [layer FAILURE-LAYER-APPLICATION-OBSERVER]
                                         #:layer-name [layer-name 'application-observer])
  (define operation-bytes (string->bytes/utf-8 operation))
  (define name-bytes (string->bytes/utf-8 (format "~a" (or (object-name error) 'raised-value))))
  (define message-bytes
    (string->bytes/utf-8 (if (exn? error) (exn-message error) (format "~a" error))))
  (define operation-buffer (pin-immobile operation-bytes))
  (define name-buffer (pin-immobile name-bytes))
  (define message-buffer (pin-immobile message-bytes))
  (define report
    (make-GlowcapFailureReport
     FAILURE-EVENT-ABI-VERSION (ctype-sizeof _GlowcapFailureReport)
     layer
     FAILURE-SCOPE-HOST
     (host-diagnostic-id m) 0
     (if (exn:fail:glowcap? error) (exn:fail:glowcap-code error) ERR-INTERNAL) 0 0
     operation-buffer (bytes-length operation-bytes)
     name-buffer (bytes-length name-bytes)
     message-buffer (bytes-length message-bytes)
     #f 0 #f 0))
  (record-callerless-with-fallback!
   layer-name operation error
   (lambda ()
     (define rc (glowcap_context_report_failure (host-context m) report))
     ;; The report cstruct is retained as the call's argument, but it carries
     ;; only the pins' raw addresses; the sink keeps the text buffers live
     ;; for the call.
     (void/reference-sink operation-buffer name-buffer message-buffer)
     (check rc))))

;; Keep what work of `m` failed with: "host.drain" for the library's drain,
;; "host.action" for one action a drain took, with the session a DIAL opened, or
;; "host.release" for a release. No caller waits on that work, so none is raised its failure.
(define (host-record-binding-failure! m operation error)
  (host-record-callerless-failure! m operation error
                                   #:layer FAILURE-LAYER-BINDING #:layer-name 'binding))

;; Prefer the live Context without making failure of that recorder permission
;; to lose either the original callerless failure or the recorder refusal.
(define (record-callerless-with-fallback! layer operation error recorder)
  (with-handlers ([raised-failure?
                   (lambda (recorder-error)
                     (record-runtime-failure! layer operation error)
                     (record-runtime-failure!
                      'binding
                      (string-append operation ".diagnostic")
                      recorder-error))])
    (recorder)))

;; ── The loop hooks (ADR-0024) ────────────────────────────────────────────────
;; `loop/lifecycle.rkt` fills these at module load. A loop-adopted host exists only
;; after that module ran, so a set hook is guaranteed wherever `host-loop-of`
;; answers a loop. Hook boxes rather than requires, because the release path
;; is reachable from the FFI finalizer thread, which must not load a module.
;;
;; The action drain's loop arm: one bracketed zero-timeout step plus the
;; event dispatch, in place of `glowcap_host_pump_drain`, which never runs
;; beside a loop.
(define loop-drain-hook (box #f))
;; Stop stepping and join the park thread, run by the Host release worker
;; OUTSIDE the host lock (the park thread takes that lock to step).
(define loop-prestop-hook (box #f))
;; Drive the driver loop close policy and event projection to its terminal
;; barrier before stepping stops.
(define loop-close-barrier-hook (box #f))
;; Forward one close request to a loop already being driven. Caller holds the
;; Host lock; no lifecycle policy is interpreted here.
(define loop-begin-close-hook (box #f))
;; FFI teardown in place of `glowcap_host_release`: the loop releases
;; itself and the wrapped host together.
(define loop-ffi-release-hook (box #f))
;; A loop-owned session's release, through `glowcap_driver_session_release`.
(define loop-session-release-hook (box #f))
;; Forward one loop-owned session close request while the caller holds the Host
;; lock, then await a barrier whose requests were already forwarded.
(define loop-begin-session-close-hook (box #f))
(define loop-await-session-close-hook (box #f))
;; Resolve and claim a loop-owned exporter session before constructing a
;; binding wrapper for it.
(define loop-claim-reference-exporter-hook (box #f))
;; Lazily wrap a session the loop minted internally (a redeem-dialed
;; exporter leg) as a public `session`.
(define loop-wrap-session-hook (box #f))

;; Byte-fed close driver installed by action.rkt after its drain executor is
;; available. It executes core-issued effects and returns the terminal code.
(define host-close-barrier-hook (box #f))

;; Distributed-GC state exists only after gc.rkt has loaded. Its retirement
;; hook is installed there and runs inside the Host's terminal lock after the
;; FFI owner has been consumed.
(define host-gc-retire-hook (box void))

;; Release one FFI session handle through its owner: the loop for a
;; loop-adopted host, `glowcap_host_session_release` for a byte-fed one.
;; The Host refuses only a call it will always refuse, so a refusal is recorded and never
;; tried again. The handle then lives until its Host is released.
(define (ffi-session-release! m ptr)
  (define lp (host-loop-of m))
  (if lp
      ((unbox loop-session-release-hook) lp ptr)
      (host-record-release! m (glowcap_host_session_release ptr))))

;; Keep the failure of a release that is over, or nothing when it answered OK.
(define (host-record-release! m rc)
  (unless (= rc OK)
    (host-record-binding-failure! m "host.release" (host-failure (release-result-code rc)))))

;; Whether a release that answered `rc` is over, by the rule `glowcap_host_ref_release`
;; states. #f means the Host had no memory or no room for it, so the caller keeps the
;; occurrence for a later drain. Any other failure is final, and the Host keeps it here.
(define (host-release-done? m rc)
  (cond
    [(or (= rc ERR-INTERNAL) (= rc WOULD-BLOCK)) #f]
    [else
     (host-record-release! m rc)
     #t]))

;; ── The reentrant host lock ───────────────────────────────────────────────────
;; One thread (or one green-thread scheduler) drives one host; nothing in the C
;; tier locks. Racket green threads preempt between expressions, so this lock is
;; what serializes a whole verb-plus-drain sequence against the other threads
;; sharing the host (a server's accepted sessions, a gifter's exporter
;; dial). Reentrant by owner thread: a behavior fired inside a locked feed
;; drain calls enqueueing host verbs of its own (a hosted turn's `session-tell`
;; or spawn), and those inner entries must not self-deadlock. A thread killed
;; inside releases it. No library call is ever cut short by that, because a
;; thread switch waits while C runs, so a kill lands only between calls, and an
;; action the library handed over is taken and applied in one atomic section.
;;
;; A behavior runs in atomic mode, so one that calls another Host cannot wait for
;; that Host's lock. It takes a free lock and is refused a held one before anything
;; is committed.
(define (call-with-host* m on-released thunk)
  (call-with-owned-lock
   (host-lock m)
   (lambda ()
     ;; The released check belongs inside the lock. A sibling may have
     ;; completed teardown while this thread was waiting for it.
     (if (unbox (host-released? m)) (on-released) (thunk)))
   #:refuse refuse-busy-host))

(define (refuse-busy-host)
  (raise-glowcap 'host WOULD-BLOCK
                 "another thread is using this Host, and a behavior cannot wait for it; call it from another thread"))

;; True when the current thread owns the Host lock: inside a behavior turn or
;; a locked drain. A wait for loop steps from here would wait on itself.
(define (host-lock-held? m)
  (owned-lock-held? (host-lock m)))

;; Whether `t` is parked for the Host lock. Scenarios that end a thread there ask
;; this first.
(define (host-lock-waiter? m t)
  (owned-lock-waiter? (host-lock m) t))

(define (refuse-released-host m)
  (when (unbox (host-released? m)) (raise-glowcap 'host ERR-CLOSED "host released")))

(define (call-with-host m thunk)
  (call-with-host* m (lambda () (refuse-released-host m)) thunk))

;; Release is idempotent, including two callers that race for the host lock.
;; The second observes terminal state in the serialized region and has no work.
(define (call-with-host/allow-released m thunk)
  (call-with-host* m (lambda () '()) thunk))

;; Cleanup paths still need the lock after terminal transition so they can
;; observe that state and retire binding-owned queues without touching FFI
;; authority. Ordinary operations use `call-with-host`; release uses the
;; idempotent variant above.
(define (call-with-host/terminal m thunk)
  (call-with-host* m thunk thunk))

;; The trace registry holds Hosts weakly and reaches FFI state only through
;; this installer. Its strong owner snapshot prevents finalization during the
;; call; this lock serializes an install or uninstall against explicit release.
(define (host-install-trace! m callback ctx)
  (call-with-host/terminal
   m
   (lambda ()
     (define ptr (host-ptr m))
     (when ptr (check/host (glowcap_host_set_trace ptr callback ctx))))))

;; ── Progress: how a parked pump notices another thread's work ─────────────────
;; `host-progress-evt` is an event that fires when any host progress has been
;; made since it was read; a pump snapshots it, re-checks its predicate, then
;; waits on the snapshot together with its own transport. `semaphore-peek-evt`
;; wakes every waiter without consuming the post.
;;
;; A bump retires a generation and posts it in one atomic section, so no waiter can
;; hold a retired generation that nobody posts. It takes no lock, so a thread can
;; bump in the same section as the change it announces.
;;
;; The event is also ready while some fire is an orphan, because the state a
;; waiter watches may be what that fire commits. Every wait that a drain can end
;; parks on this event, so none can miss one. A waiter drains, or calls
;; `run-orphaned-fires!`, before it snapshots again.
(define (host-progress-evt m #:allow-released? [allow-released? #f])
  (define progress
    ((if allow-released? call-with-host/terminal call-with-host)
     m
     (lambda () (semaphore-peek-evt (unbox (host-progress m))))))
  (define orphaned (owed-fires-orphan-evt (host-owed m)))
  (if orphaned (choice-evt progress orphaned) progress))

(define (host-bump-progress! m)
  ;; This mutates only Racket-owned scheduler state, so a terminal cleanup can
  ;; still wake pumps after the FFI host pointer is gone.
  (start-atomic)
  (define old (unbox (host-progress m)))
  (set-box! (host-progress m) (make-semaphore 0))
  (semaphore-post old)
  (end-atomic))

;; ── Work taken from the library ──────────────────────────────────────────────
;; Record post-lock work for `claim`, by default the drain this thread runs. The
;; thunk takes the procedure that spends its row (`host/owed-fires.rkt`).
(define (host-owe! m thunk #:claim [claim (current-drain-claim)])
  (owe-fire! (host-owed m) thunk #:claim claim))

;; Record each thunk and return `fires`, newest first, with theirs added.
(define (host-owe-all! m thunks fires)
  (for/fold ([fires fires]) ([thunk (in-list thunks)])
    (cons (host-owe! m thunk) fires)))

;; ── Callback retention ────────────────────────────────────────────────────────
;; Strongly retain `cb` (a behavior closure whose C trampoline the host
;; holds); `host-retire!` drops it. A publication lives as long as its Host,
;; and a spawned actor until the library frees it. Settlements retain nothing;
;; they ride the action queue.
(define (host-retain! m cb) (hash-set! (host-keep m) cb #t))
(define (host-retire! m cb) (hash-remove! (host-keep m) cb))

;; ── Spawned behavior ownership ───────────────────────────────────────────────
;; A spawned actor passes its ctx id and the shared free callback, so the
;; library hands the trampoline back when the actor is collected, when an
;; admitted spawn fails, or at Host release. The callback runs synchronously on
;; the thread inside the FFI call and calls no glowcap_host_* function.
(define hosted-owners (make-hasheqv))
(define next-hosted-id 1)

;; Idempotent, so a refused spawn may run it whether or not the free ran.
(define (release-hosted-id! id)
  (define entry (hash-ref hosted-owners id #f))
  (when entry
    (hash-remove! hosted-owners id)
    (define m (weak-box-value (vector-ref entry 0)))
    (when m (host-retire! m (vector-ref entry 1)))
    ((vector-ref entry 2))))

;; Module lifetime: the library may call it for as long as any Host holds a
;; spawned actor.
(define hosted-free
  (function-ptr (lambda (ctx) (release-hosted-id! (cast ctx _pointer _intptr)))
                (_fun _pointer -> _void)))

;; Retain `tramp` for Host `m` and run `(spawn ctx free)`, which passes both to
;; the library's spawn. `on-free` runs once, when the library frees the actor
;; or the spawn is refused: the library frees an admitted registration on
;; failure and leaves a null or reentry refusal here. Every Host's spawning
;; threads share the counter, so taking an id and claiming its row is one
;; atomic section: a shared id would let one actor's free retire another's
;; live trampoline. That section covers `spawn` too, so a kill leaves no row whose
;; actor was never spawned. The wait for the Host lock comes first.
;; After C commits, only its free callback may retire the registration.
(define (call-with-hosted-registration m tramp on-free spawn adopt)
  (call-with-host m
    (lambda ()
      (call-as-atomic
       (lambda ()
         (define id next-hosted-id)
         (set! next-hosted-id (add1 id))
         (host-retain! m tramp)
         (hash-set! hosted-owners id (vector (make-weak-box m) tramp on-free))
         (define capability
           (with-handlers ([(lambda (_) #t)
                            (lambda (e) (release-hosted-id! id) (raise e))])
             (spawn (cast id _intptr _pointer) hosted-free)))
         (adopt capability))))))

;; Retain `tramp` for Host `m` and run `publish`, which binds a name to it. The
;; Host never owns a published trampoline (its free callback is #f), so the
;; retained one is the only thing keeping the name's behavior alive. The retain and
;; the commit are one atomic section, so a kill leaves neither or both, and
;; whatever `publish` raises is a refusal that bound nothing, after which the
;; trampoline is retired. The wait for the Host lock comes first and still honors a
;; break.
;; Adopting the result can fail after the name is bound. Keep the callback
;; rooted in that case, even when the caller never receives a reference.
(define (call-with-publication m tramp publish [adopt values])
  (call-with-host m
    (lambda ()
      (call-as-atomic
       (lambda ()
         (host-retain! m tramp)
         (define result
           (with-handlers ([(lambda (_) #t)
                            (lambda (e) (host-retire! m tramp) (raise e))])
             (publish)))
         (adopt result))))))

;; ── Session registry ──────────────────────────────────────────────────────────
(define (session-key ptr) (cast ptr _pointer _uintptr))
(define (host-register-session! m ptr c) (hash-set! (host-sessions m) (session-key ptr) c))
(define (host-unregister-session! m ptr) (hash-remove! (host-sessions m) (session-key ptr)))
(define (host-session-for-ptr m ptr) (hash-ref (host-sessions m) (session-key ptr) #f))

;; The live `session` homing remote capability `ref`. A local, stale,
;; foreign-Host, or closed-session capability answers #f. Binding-internal;
;; `session-send-redeeming` suppresses its own sending session and surfaces only
;; a different exporter.
;;
;; The answer comes from the reference's own routing token, not from whichever
;; exporter this host dialed most recently, so it is exact with several redeems
;; in flight at once. It is also a lookup rather than a dial: a reference whose
;; exporter an earlier redeem already reached resolves to that same live
;; session and opens no second session.
(define (host-exporter-for m ref)
  (define ptr
    (call-with-host m
      (lambda ()
        (define wire (ref->c ref))
        (define lp (host-loop-of m))
        (if lp
            ((unbox loop-claim-reference-exporter-hook) lp wire)
            (let-values ([(rc p) (glowcap_host_reference_exporter (host-ptr m) wire)])
              (check/host rc)
              p)))))
  (and ptr
       (or (host-session-for-ptr m ptr)
           ;; A loop-owned host redeems handoffs inside its own steps
           ;; (ADR-0024), so the exporter session it dialed exists with no
           ;; wrapper yet. Wrap it lazily (the wrap registers it, so a
           ;; repeat lookup answers this same object), and the loop stays
           ;; its release authority.
           (let ([lp (host-loop-of m)])
             (and lp ((unbox loop-wrap-session-hook) lp ptr))))))

;; Releases the C tier refused inside a behavior callback park here
;; (`glowcap_host_session_release` is refused mid-turn); the drain runs them once
;; the enclosing feed unwinds, so a mid-turn `session-close!` never leaks its
;; C handle. Callers must invoke this only outside a turn, holding the Host lock.
;; A thunk leaves the list once it has returned or failed. Every drain runs up to
;; SECTION-ITEMS of them in its atomic section, and the answer says whether there
;; were any, so a drain that found some looks again. A behavior of another Host is
;; inside none of this Host's drains, so its release wakes whoever waits on this
;; Host to run it.
;; Mirrors Python/Rust/TS.
(define host-parked-releases (make-hasheq))

(define (host-park-release! m thunk)
  (call-as-atomic
   (lambda ()
     (hash-update! host-parked-releases m (lambda (xs) (append xs (list thunk))) '())
     (define turn (current-turn))
     (unless (and turn (eq? (turn-context-host turn) m))
       (host-bump-progress! m)))))

(define (host-drain-parked-releases! m)
  (define thunks (hash-ref host-parked-releases m '()))
  (for ([thunk (in-list thunks)]
        [_ (in-range SECTION-ITEMS)])
    (define (drop!)
      (call-as-atomic
       (lambda ()
         (define rest (remq thunk (hash-ref host-parked-releases m '())))
         (if (null? rest)
             (hash-remove! host-parked-releases m)
             (hash-set! host-parked-releases m rest)))))
    (with-handlers ([raised-failure?
                     (lambda (error) (host-record-binding-failure! m "host.release" error))])
      (thunk))
    (drop!))
  (pair? thunks))

(define (host-pending-release-count m)
  (length (hash-ref host-parked-releases m '())))

;; ── The hint-less iroh redeem posture ─────────────────────────────────────────
;; The iroh reachability posture this host uses to redeem a hint-less handoff
;; give (one whose exporter location names the exporter by node id alone), so
;; the recipient must resolve it by id. Defaults to Discovery (1), the
;; maximal-reach choice; a relay-policy host lowers it to DiscoveryNoRelay. A
;; hinted give always dials Direct and ignores it. Stored as the numeric value
;; so the core stays free of the iroh companion.
(define (host-redeem-reachability-value m) (unbox (host-redeem-reachability m)))
(define (set-host-redeem-reachability! m reachability)
  (set-box! (host-redeem-reachability m) reachability))
