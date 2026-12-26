#lang racket/base
;; Internal: far-vow handle + pipelined projection (ADR-0003 / ADR-0004).
;; Also the shared await/fetch classify path (`await-vow` /
;; `blocking-fetch`), the far-send/tell mint (`session-far-send`), and the
;; listen mint (`listen-far`). Session owns CapTP verb wrappers and
;; `session-await`; this module owns the `session-vow` type, the host vow table register/settle/listen path,
;; `session-index`/`session-untag`/`session-get`, far-send mint, and the
;; post-mint wait/classify.

(require ffi/unsafe
         ffi/unsafe/atomic
         racket/lazy-require
         "constants.rkt"
         "ffi-shared.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "host/state.rkt"
         "finalizer-diagnostics.rkt"
         "value.rkt"
         "abi-value.rkt"
         (only-in "trampoline.rkt" refuse-wait-in-turn)
         "session/state.rkt")

;; Session state owns `session-host` / guard; pump owns the read path. The lazy
;; imports break the session ↔ promise and promise ↔ pump cycles (session
;; eagerly requires this module; pump lazy-requires session).
(lazy-require
 ["session.rkt" (session-flush!)]
 ["pump.rkt" (pump-until)]
 ["gc.rkt" (session-gc-enabled? discard-host-argument! track-vow! park-vow-release! release-host-unit! adopt-host-reference track-host-argument!)])

(provide (struct-out session-vow)
         retain-vow-id
         listen-far
         resolve-reference
         failed-vow
         issue-through-handle
         adopt-minted-vow!
         settle-vow!
         session-vow-listen!
         session-index
         session-untag
         session-get
         project-vow
         await-vow
         wait-for-vow
         release-vow!
         release-vow-from-host!
         blocking-fetch
         call-with-far-args
         observed-vow-outcome!
         classify-vow-capability!
         settled-vow-value
         session-far-send)

;; A far vow is the binding's handle on one host vow: the Host whose vow table
;; holds it, the home session (#f for a Host send's vow), the settled state,
;; and the Racket listeners waiting on it. The vow is registered weakly in the
;; host's vow table the instant it is minted, under the same host lock as the
;; minting FFI call. A listener promotes that row to strong ownership;
;; otherwise dropping the public handle can release a still-pending FFI answer.
;; The action drain's SETTLE/FAIL arms record the outcome here, and no settle
;; callback crosses the C boundary.
(struct session-vow (host session id [state #:mutable] [listeners #:mutable]
                           [outcome-policy #:mutable] pipeline-target? [release-armed #:mutable])
  #:transparent)

;; Register a freshly minted vow so the drain can route its completion.
;; Caller holds the host lock, so no drain can pop the completion first.
(define (register-vow! m v)
  (hash-set! (host-vows m) (session-vow-id v) (make-weak-box v))
  (track-vow! m v (session-vow-id v) (session-vow-release-armed v) take-unobserved-vow!))

;; Run the binding-side adoption that follows one successful FFI mint. A
;; refusal cannot leave the FFI row ownerless: the cleanup arm removes any
;; partial observation row and parks release on the Host owner thread.
(define (with-minted-vow-guard adopt abandon)
  (with-handlers ([(lambda (_) #t)
                   (lambda (failure)
                     (with-handlers ([raised-failure?
                                      (lambda (cleanup)
                                        (record-runtime-failure!
                                         'binding "vow.adoption.release" cleanup))])
                       (abandon))
                     (raise failure))])
    (adopt)))

(define (adopt-minted-vow! m c id track-gc? pipeline-target?)
  (define armed (box #t))
  (define v (session-vow m c id 'pending '() track-gc? pipeline-target? armed))
  (with-minted-vow-guard
   (lambda ()
     (register-vow! m v)
     v)
   (lambda ()
     (hash-remove! (host-vows m) id)
     (park-vow-release! m id armed))))

;; Mint a vow through `mint!`, which answers `(values rc id)`, and adopt it. The
;; caller is the `commit` of a `session-flush!`, so the mint, the adoption that
;; owns it, and the drain of what it queued are one atomic section.
(define (mint-vow! m c mint! track-gc? pipeline-target?)
  (define-values (rc id) (mint!))
  (check/host rc)
  (adopt-minted-vow! m c id track-gc? pipeline-target?))

;; A handle for an operation this session could never issue. The far verbs that
;; return a handle hand one of these back instead of raising, because a caller
;; must be able to project at the answer before it settles, so those verbs
;; cannot be the blocking kind. A promise-returning verb whose failure arrives
;; as a raise puts the failure on a channel the caller's settle-side handler
;; never watches, and the caller goes on using a route it thinks it cleared.
;; The handle owns no FFI vow, so it carries no id, joins no host table,
;; releases nothing, and is settled the moment it exists.
(define (failed-vow c error)
  (session-vow (session-host c) c #f (cons 'failed error) '() #f #f #f))

;; Whether this handle stands for an operation that never left: the tell is the
;; missing FFI vow id, which every issued operation has.
(define (unissued-vow? v) (not (session-vow-id v)))

;; Run one handle-returning verb and report a synchronous issue failure on the
;; handle it returns. A break is the operator interrupting the program, not the
;; session refusing the operation, so it still escapes.
(define (issue-through-handle c thunk)
  (with-handlers ([(lambda (raised) (not (exn:break? raised)))
                   (lambda (raised) (failed-vow c raised))])
    (thunk)))

(define (release-vow! v)
  (release-vow-from-host! (session-vow-host v) v))

(define (release-vow-from-host! m v)
  (define armed (session-vow-release-armed v))
  (when (and armed (unbox armed))
    (release-host-unit!
     m
     (lambda ()
       ;; Recheck under the Host lock, then spend only after FFI success.
       ;; A refusal needs no rollback, and a later interruption cannot rearm.
       (when (unbox armed)
         (check/host (glowcap_host_vow_release
                      (host-ptr m) (session-vow-id v)))
         (set-box! armed #f)
         (hash-remove! (host-vows m) (session-vow-id v)))))))

(define (vow-entry-value entry)
  (cond
    [(session-vow? entry) entry]
    [(weak-box? entry) (weak-box-value entry)]
    [else #f]))

;; The drain's settle arm: record the outcome, drop the table row (a vow
;; settles once), and hand back the parked listeners as fire thunks. A
;; listener is arbitrary application code (the vat's `on`), so it must run
;; after the host lock releases, never under it, or a listener that pumps
;; could park the whole node. State mutation stays under the lock, so a
;; blocking `session-await`'s state poll never races the fire. An outcome nobody
;; awaits is queued for release at once. Nothing here blocks, so a drain can
;; settle in the atomic section that takes the action. Each thunk exposes the
;; outcome, which is safe to repeat, and then settles its own row, because the
;; listener may start only once.
(define (settle-vow! m id outcome)
  (define boxed (hash-ref (host-vows m) id #f))
  (define v (vow-entry-value boxed))
  (cond
    [(and v (eq? (session-vow-state v) 'pending))
     (hash-remove! (host-vows m) id)
     (set-session-vow-state! v outcome)
     (define ls (session-vow-listeners v))
     (set-session-vow-listeners! v '())
     (for/list ([l (in-list (reverse ls))])
       (lambda (spend!)
         (define exposed (observed-vow-outcome! v))
         (spend!)
         (l (cdr exposed) (not (eq? (car exposed) 'ok)))))]
    [else
     (hash-remove! (host-vows m) id)
     (when (eq? (car outcome) 'ok) (discard-host-argument! m (cdr outcome)))
     '()]))

;; The vow's existing finalizer also owns a successful, unexposed projection.
;; Only the public handoff installs any per-reference automatic guards. A
;; manual return transfers custody without a walk or a separate allocation.
(define (observed-vow-outcome! v)
  (define m (session-vow-host v))
  (call-with-host/terminal m
    (lambda ()
      (define s (session-vow-state v))
      (when (and (pair? s) (eq? (car s) 'ok)
                 (not (eq? (session-vow-outcome-policy v) 'exposed)))
        (call-as-atomic
         (lambda ()
           (when (and (session-vow-outcome-policy v) (not (unbox (host-released? m))))
             (track-host-argument! m (cdr s)))
           (set-session-vow-outcome-policy! v 'exposed))))
      s)))

(define (take-unobserved-vow! v)
  ;; A weak box can still name a wrapper during its finalizer's collection
  ;; round. Close its routing state under the same lock used by settlement.
  (and (not (eq? (session-vow-outcome-policy v) 'exposed))
       (call-with-host/terminal (session-vow-host v)
         (lambda ()
           (define s (session-vow-state v))
           (and (not (eq? (session-vow-outcome-policy v) 'exposed))
                (begin (set-session-vow-state! v '(closed))
                       (and (pair? s) (eq? (car s) 'ok) s)))))))

(define (classify-vow-capability! v who label)
  (define val (cdr (session-vow-state v)))
  (unless (ref? val)
    ;; The vow gives its outcome up and the release of it is queued together.
    (define m (session-vow-host v))
    (call-with-host/terminal m
      (lambda ()
        (call-as-atomic
         (lambda ()
           (define outcome (take-unobserved-vow! v))
           (when outcome (discard-host-argument! m (cdr outcome)))))))
    (raise-glowcap who ERR-UNSUPPORTED-VALUE
                   "~a did not resolve to a capability: ~a" label val))
  (cdr (observed-vow-outcome! v)))

;; Register `(listener value broken?)` on a far vow: fire now from the recorded
;; state when it already settled, else park it for the drain's settle arm. The
;; vat's `on` reaches far vows through this (via the installed far half). The
;; vow's own Host settles it, so a Host send's vow listens the same way.
(define (session-vow-listen! a-vow listener)
  (unless (session-vow? a-vow) (error 'on "not a vow: ~a" a-vow))
  (define m (session-vow-host a-vow))
  (define settled
    (call-with-host m
      (lambda ()
        (define s (session-vow-state a-vow))
        (cond
          [(eq? s 'pending)
           ;; The registered listener is itself live interest in the outcome.
           ;; Keep the vow strongly reachable until settlement even if its
           ;; caller drops the original handle.
           (hash-set! (host-vows m) (session-vow-id a-vow) a-vow)
           (set-session-vow-listeners!
            a-vow
            (cons listener (session-vow-listeners a-vow)))
           #f]
          [else s]))))
  ;; Application code never runs under the Host lock.
  (when settled
    (define exposed (observed-vow-outcome! a-vow))
    (listener (cdr exposed) (not (eq? (car exposed) 'ok)))))

;; ── Pipelined projections (ADR-0004) ─────────────────────────────────────────
;; Project an element, unwrapped tag, or Struct field out of a far vow WITHOUT
;; waiting for it to settle, returning a new vow for the projected value. The
;; projection rides the wire as `op:index` / `op:untag` / `op:get` against the
;; receiver's answer (ADR-0004), so it pipelines exactly like a dependent call:
;; `(session-untag c vow "row")` then `(session-index c that 0)` reaches the first
;; element of an unwrapped tagged record in one batch, before the source resolves.
;; The returned vow is itself a projection or `session-send` target, and settles via
;; `session-await`. Each mint flushes before returning; awaiting observes the
;; result and does not decide whether the operation leaves the process.
(define (session-index c a-vow i)
  (project-vow (session-host c) a-vow
               (lambda (m id) (glowcap_host_vow_index (host-ptr m) id i))))

(define (session-untag c a-vow tag)
  (define tb (string->bytes/utf-8 tag))
  (project-vow (session-host c) a-vow
               (lambda (m id)
                 (glowcap_host_vow_untag (host-ptr m) id (pin-immobile tb) (bytes-length tb)))))

(define (session-get c a-vow field)
  (define fb (string->bytes/utf-8 field))
  (project-vow (session-host c) a-vow
               (lambda (m id)
                 (glowcap_host_vow_get (host-ptr m) id (pin-immobile fb) (bytes-length fb)))))

(define (project-vow m a-vow mint)
  (unless (session-vow? a-vow)
    (raise-glowcap 'session-project ERR-INVALID-ARGUMENT
                   "projection target is not a far vow: ~a" a-vow))
  (cond
    ;; Projecting at a handle whose own operation never left keeps that first
    ;; failure. Calling this one "await-only" instead would send the caller off
    ;; debugging the projection rather than the send that failed to issue.
    [(unissued-vow? a-vow)
     (failed-vow (session-vow-session a-vow) (cdr (session-vow-state a-vow)))]
    [else
     (unless (session-vow-pipeline-target? a-vow)
       (raise-glowcap 'session-project ERR-INVALID-ARGUMENT
                      "this vow is await-only and cannot be projected"))
     (define home (session-vow-session a-vow))
     (unless (and home (eq? (session-host home) m))
       (raise-glowcap 'session-project ERR-INVALID-ARGUMENT
                      "this vow belongs to another Host"))
     (session-flush! home
       (lambda ()
         (mint-vow! m home (lambda () (mint m (session-vow-id a-vow)))
                    (session-gc-enabled? home) #t)))]))

;; Pump until the far vow settles and classify: the fulfilled value, a typed
;; ERR-BROKEN carrying the partner's break, or a typed ERR-CLOSED when the
;; settle was the disconnect's own break. Flush before parking so a deliver
;; minted on another thread (or ahead of this await) cannot sit unsent while
;; both peers wait on the socket. A caller that just minted the vow says it is
;; `flushed?` already.
(define (wait-for-vow c v who label #:flushed? [flushed? #f])
  (unless (unissued-vow? v)
    (unless flushed? (session-flush! c))
    (pump-until c
                (lambda () (and (not (eq? (session-vow-state v) 'pending)) (session-vow-state v)))
                who
                #:closed-message (format "connection closed before ~a settled" label)))
  (settled-vow-value (session-vow-state v) who label))

(define (await-vow c v who label #:release? [release? #f] #:flushed? [flushed? #f])
  (define (wait) (wait-for-vow c v who label #:flushed? flushed?))
  (if release?
      (dynamic-wind void wait (lambda () (release-vow! v)))
      (wait))
  (cdr (observed-vow-outcome! v)))

;; Classify one settled vow outcome for the caller awaiting it.
(define (settled-vow-value r who label)
  (case (car r)
    [(ok) (cdr r)]
    [(failed) (raise (cdr r))]
    [(closed) (raise-glowcap who ERR-CLOSED "connection closed before ~a settled" label)]
    [else (raise-broken who label (cdr r))]))

;; The one blocking fetch shape `session-fetch` and `session-enliven` share:
;; `mint!` runs the registering FFI verb (the one thing that differs) and
;; returns the minted vow id, the vow joins the host's table before the lock
;; drops, and the pump drains its SETTLE/FAIL completion off the action queue.
;; Classify: only a live Host reference fulfills; a partner break raises
;; typed ERR-BROKEN; the disconnect's own break raises typed ERR-CLOSED.
;; `subject` names the operation alone. The name or sturdyref it asked for holds
;; a swissnum, which is the authority itself and stays out of error text.
(define (blocking-fetch c who subject mint! #:track-gc? [track-gc? #f])
  (refuse-wait-in-turn who)
  (define m (session-host c))
  (define v #f)
  (dynamic-wind void
                (lambda ()
                  (session-flush! c
                    (lambda ()
                      (set! v (mint-vow! m c mint! (and track-gc? (session-gc-enabled? c)) #f))))
                  (wait-for-vow c v who subject #:flushed? #t))
                (lambda () (when v (release-vow! v))))
  (classify-vow-capability! v who subject))

;; Far-send / far-tell mint: encode args, call `glowcap_host_session_send` /
;; `glowcap_host_vow_send` / `glowcap_host_session_tell`, and register any answer
;; vow. Local-hosted targets stay in Session
;; (`session-send-local`). Outside a turn, flush after every mint so an
;; unobserved eventual-send still makes progress; the FFI Host keeps the
;; answer target addressable through fast settlement until the public vow is
;; released. Inside a turn `session-flush!` defers to the host unwind.
;; A #f verb invokes directly, and every symbol contributes an exact wire symbol.
;; `answer?` #t returns the minted `session-vow`, and #f is tell (Goblins `<-np`).
;; Promise-pipelined targets ride `vow_send`.
;; `session-listen`'s wire half: mint the listen vow over a held far reference
;; (CapTP op:listen) and hand back the vow. The session API owns
;; profile-specific target legality. The vow is plain: a listen may settle to
;; any value, not only a capability.
(define (listen-far c target)
  (define m (session-host c))
  (session-flush! c
    (lambda ()
      (mint-vow! m c
                 (lambda () (glowcap_host_session_listen (session-ptr c) (ref->c target)))
                 (session-gc-enabled? c) #f))))

;; Resolution returns an independently owned live object immediately, or
;; waits on the Host's settlement vow. It does not send op:listen to objects.
(define (resolve-reference c target)
  (define m (session-host c))
  (define result
    (session-flush! c
      (lambda ()
        (define-values (rc reference vow)
          (glowcap_host_session_resolve (session-ptr c) (ref->c target)))
        (check/host rc)
        (if (zero? vow)
            (adopt-host-reference m (GlowcapReference-id reference))
            (adopt-minted-vow! m c vow 'owned #f)))))
  (if (session-vow? result)
      (await-vow c result 'session-resolve "resolution" #:release? #t #:flushed? #t)
      result))

;; The far vow a pipelined send or a promise argument addresses in Host `m`.
;; A handle whose own operation never left carries that first failure
;; forward, for the reason projection does.
(define (far-vow-home m v who)
  (when (unissued-vow? v) (raise (cdr (session-vow-state v))))
  (unless (session-vow-pipeline-target? v)
    (raise-glowcap who ERR-INVALID-ARGUMENT
                   "this vow is await-only and has no remote pipeline target"))
  (define home (session-vow-session v))
  (unless (and home (eq? (session-host home) m))
    (raise-glowcap who ERR-INVALID-ARGUMENT "this vow belongs to another Host"))
  home)

;; Mint one answer occurrence for adoption or temporary argument custody.
(define (retain-vow-id m v who)
  (far-vow-home m v who)
  (define-values (rc capability)
    (glowcap_host_vow_capability (host-ptr m) (session-vow-id v)))
  (check/host rc)
  (GlowcapReference-id capability))

(define (lower-vow m v minted)
  (define ref (make-ref/internal (retain-vow-id m v 'session-send)))
  (set-box! minted (cons ref (unbox minted)))
  ref)

;; Run `thunk` with the promises among `args` lowered, then give every minted
;; retain back. The Host's queue holds its own retain once the call is
;; admitted. Beside a refusal, a release failure rides it as a secondary. After
;; an admitted call, whose effect stands, a release failure is the Host's to
;; report. The caller is in the atomic section of the mint, so every retain it
;; takes here is given back before a kill or a break can land.
(define (call-with-far-args m args keep thunk)
  (define minted (box '()))
  (define (lower a)
    (and (session-vow? a) (lower-vow m a minted)))
  (define (release!)
    (define refs (unbox minted))
    (set-box! minted '())
    (define failure
      (for/fold ([failure #f]) ([ref (in-list refs)])
        (with-handlers ([exn:fail? (lambda (cleanup)
                                     (if failure (retain-cleanup-failure failure cleanup) cleanup))])
          (check/host (glowcap_host_ref_release (host-ptr m) (ref->c ref) 1))
          failure)))
    (when failure (raise failure)))
  (define result
    (with-handlers ([(lambda (raised) #t)
                     (lambda (primary)
                       (with-handlers ([exn:fail? (lambda (cleanup)
                                                    (raise (retain-cleanup-failure primary cleanup)))])
                         (release!))
                       (raise primary))])
      (define-values (aptr acnt) (args->c args keep lower))
      (thunk aptr acnt)))
  (with-handlers ([exn:fail? (lambda (cleanup) (record-host-runtime-failure! m cleanup))])
    (release!))
  result)

(define (session-far-send c target verb args answer?)
  (guard-open 'session-send c)
  (define m (session-host c))
  (define vb (if verb (string->bytes/utf-8 (symbol->string verb)) #""))
  (define vbuf (and verb (pin-immobile vb)))
  (define vlen (bytes-length vb))
  (session-flush! c
    (lambda ()
      (define keep (box '()))
      ;; The FFI retains its own arguments for the call, but the string and
      ;; item buffers inside `aptr` are reachable only through `keep`, whose
      ;; raw addresses the collector cannot see. The sink below keeps them
      ;; live past every mint in this dispatch.
      (define minted
        (call-with-far-args m args keep
          (lambda (aptr acnt)
            (cond
              [(session-vow? target)
               (define home (far-vow-home m target 'session-send))
               (if answer?
                   (let-values ([(rc id)
                                 (glowcap_host_vow_send
                                  (host-ptr m) (session-vow-id target) vbuf vlen aptr acnt)])
                     (check/host rc)
                     (adopt-minted-vow! m home id (session-gc-enabled? home) #t))
                   (begin
                     (check/host
                      (glowcap_host_vow_tell
                       (host-ptr m) (session-vow-id target) vbuf vlen aptr acnt))
                     (void)))]
              [(ref? target)
               (cond
                 [answer?
                  (define-values (rc id)
                    (glowcap_host_session_send (session-ptr c) (ref->c target) vbuf vlen aptr acnt))
                  (check/host rc)
                  (adopt-minted-vow! m c id (session-gc-enabled? c) #t)]
                 [else
                  (check/host (glowcap_host_session_tell (session-ptr c) (ref->c target) vbuf vlen aptr acnt))
                  (void)])]
              [else
               (raise-glowcap 'session-send ERR-INVALID-ARGUMENT "not a sendable reference: ~a" target)]))))
      (void/reference-sink keep)
      minted)))

(module+ test
  (require rackunit)
  (define failure (exn:fail "adoption failed" (current-continuation-marks)))
  (define abandoned 0)
  (check-exn
   (lambda (raised) (eq? raised failure))
   (lambda ()
     (with-minted-vow-guard
      (lambda () (raise failure))
      (lambda () (set! abandoned (add1 abandoned))))))
  (check-equal? abandoned 1))
