#lang racket/base
;; Internal: the bridge between the vat's local actors and the byte-fed host's
;; wire hosting: one actor, two doors. An actor spawned through a session
;; lives in the Racket vat as a closure cell; this module builds the
;; `GlowcapHostBehavior` trampoline the host invokes on each wire deliver, hosts
;; spawn/publish mint (`host-new-actor!`), and owns the ADR-0016 proxy
;; behavior constructors. The trampoline reads the actor's CURRENT closure out
;; of its cell per call (via `run-turn`), never capturing it, so `bcom` and
;; `vat-restore!` retarget wire delivers with zero host verbs (the time-travel
;; contract).
;;
;; Reply discipline: the host reads `out_reply`'s payload after the
;; trampoline returns, so the marshalled reply's buffers are retained in
;; `last-reply-keep` until the next reply replaces it, which happens inside a
;; later callback, so the reply outlives the library call that ran this one.
;; A raised error crosses the boundary
;; through `glowcap_host_turn_break`, which settles the answer broken with the
;; actor's own words. A bare non-OK return would flatten "Revoked" into a
;; generic reason. A `forward` return maps onto `glowcap_host_turn_forward`
;; (the caretaker/attenuator primitive): a local target composes in Racket, a
;; far target defers the answer onto the forwarded send's vow.

(require ffi/unsafe
         "late.rkt"
         "constants.rkt"
         "ffi-shared.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "value.rkt"
         "abi-value.rkt"
         "vat.rkt"
         "callback.rkt"
         "turn.rkt")

;; Session + pump for the local-send await path (session requires this module;
;; `late-require` breaks the cycle).
(late-require
 ["session/state.rkt" (session-vat session-host session-ptr)]
 ["host/state.rkt" (host-record-callerless-failure!)]
 ["pump.rkt" (pump-until)]
 ["host/state.rkt" (call-with-host host-session-for-ptr
                                   call-with-hosted-registration call-with-publication)]
 ["promise.rkt" (await-vow session-far-send)]
 ["gc.rkt" (track-arguments! adopt-host-reference)])

(provide (all-defined-out))

;; The current turn pointer when it belongs to a Port on `c`'s Host, else #f.
;; A hosted actor may outlive the Port it was first projected through, and a
;; turn-time spawn needs only the Host-owned turn, not a Port handle.
(define (current-turn-for c)
  (define t (current-turn))
  (and t
       c
       (eq? (turn-context-host t) (session-host c))
       (turn-context-turn t)))

;; The most recent reply's marshalled argument and its pinned buffers, retained
;; across the trampoline's return so the host's read of the reply sees live
;; memory. One slot suffices: the host reads a reply before it enters another
;; behavior, and only a later reply overwrites this slot.
(define last-reply-keep (box #f))

;; Marshal `value` into the host's out-reply slot and return GLOWCAP_OK.
(define (write-reply! value out-reply)
  (define keep (box '()))
  (define c-arg (arg->c value keep))
  (set-box! last-reply-keep (cons c-arg keep))
  (memcpy out-reply c-arg (ctype-sizeof _GlowcapArgument))
  OK)

;; Break this turn's answer with the actor's own diagnostic and return the code
;; the trampoline should hand back (OK: the break already settled the answer).
(define (turn-break! turn msg)
  (define bs (string->bytes/utf-8 msg))
  (define rc (glowcap_host_turn_break turn (pin-immobile bs) (bytes-length bs)))
  (if (= rc OK) OK rc))

;; A missing selector is #f; every wire symbol maps to that exact symbol,
;; including the empty symbol '|| and the ordinary method 'call.
(define (decode-verb verb-ptr verb-len)
  (and verb-ptr
       (string->symbol (bytes->string/utf-8 (bytes<-c verb-ptr verb-len) #\uFFFD))))

;; Run a hosted behavior and every local behavior its answer forwards to, and
;; return the first result that is not a local forward. All of them run as one
;; turn on `context`, so a behavior reached through a caretaker is refused a wait,
;; breaks the answer, and starts breakable threads exactly as one called directly
;; does. The chase is bounded by the hop cap, and a longer one returns the cycle
;; marker.
;;
;; C runs with breaks off, and a thread inherits that setting from the code that
;; starts it. A thread that a behavior starts must be breakable, so application
;; code runs with breaks on. The behavior itself stays whole, because atomic mode
;; suspends breaks whatever that setting is. A break that arrives meanwhile lands
;; after C has returned, once the driving thread has left atomic mode and allows
;; breaks.
(define (run-behaviors v context run)
  (parameterize ([running-turn context])
    (parameterize-break #t
      (chase-local-actor-forwards
       (run)
       (lambda (target method args) (run-turn target method args))
       ;; Map near-export positions to local actor-refs before the actor-ref? hop
       ;; test. Host publication trampolines have no vat and use the identity.
       #:resolve-target (lambda (t) (if v (vat-resolve-target v t) t))))))

;; Settle the turn's answer from what `run-behaviors` returned: a plain value
;; marshals into the reply, and a `forward` to a far target defers through the
;; host's turn-forward. No application code runs here.
(define (settle-turn-reply turn chased out-reply)
  (cond
    [(forward-cycle? chased) (turn-break! turn FORWARD-CYCLE-MESSAGE)]
    [(forward? chased)
     (define target (forward-target chased))
     (cond
       [(ref? target)
        (define method (forward-method chased))
        (define mb (if method (string->bytes/utf-8 (symbol->string method)) #""))
        (define keep (box '()))
        (define-values (aptr acnt) (args->c (forward-args chased) keep))
        ;; The host writes a placeholder reply and lets the real answer ride
        ;; the forwarded send's vow; buffers stay pinned until it returns.
        (define rc (glowcap_host_turn_forward turn (ref->c target)
                                              (and method (pin-immobile mb)) (bytes-length mb)
                                              aptr acnt out-reply))
        ;; Buffers nested inside `aptr` are reachable only through `keep`,
        ;; whose raw addresses the collector cannot see; keep them live past
        ;; the call.
        (void/reference-sink keep)
        (if (= rc OK) OK (turn-break! turn (or (host-last-error) "forward refused")))]
       [else (turn-break! turn "forward target is not callable")])]
    [else (write-reply! chased out-reply)]))

;; The shared trampoline body: decode the deliver, run the actor under the turn
;; context, and settle the reply. Whatever `run-behaviors` raises breaks the
;; answer: a behavior's own error (an attenuator's "Attenuated", a revoked
;; caretaker's "Revoked", an unknown method) or a failure to route its `forward` to
;; a local actor. A far forward that the library refuses, or whose target is not
;; callable, breaks the answer too. A failure to decode the call, to encode the
;; reply or a far forward's arguments, or to settle through the FFI stays a binding
;; failure: the callback latches it and returns ERR-INTERNAL, and the feed that ran
;; it raises the exact failure into the Session owner once C returns, instead of
;; reporting it to the partner as the behavior's result.
(define (serve-foreign-call weak-host v turn verb-ptr verb-len args-ptr args-len out-reply run)
  (run-c-callback "host.behavior" ERR-INTERNAL
                  (lambda ()
                    (serve-foreign-call/latched weak-host v turn verb-ptr verb-len args-ptr args-len
                                                out-reply run))))

(define (serve-foreign-call/latched weak-host v turn verb-ptr verb-len args-ptr args-len
                                    out-reply run)
  (define method (decode-verb verb-ptr verb-len))
  (define args (args<-c args-ptr args-len))
  ;; Almost every library verb resumes queued Host work, so a turn can start inside
  ;; any of them, also inside a call to this Host from another Host's behavior. The
  ;; registration names the Host, and the caller of the verb keeps it alive.
  (define owner (weak-box-value weak-host))
  (unless owner (error "a hosted behavior outlived its Host"))
  ;; The turn names the session that delivered the call. Work the application
  ;; queued itself has none, and an internal redeemed session has no wrapper here.
  ;; Per-session policy exists only for a session with one.
  (define-values (session-rc session-ptr*) (glowcap_host_turn_session turn))
  (check/host session-rc)
  (define arriving (and session-ptr* (host-session-for-ptr owner session-ptr*)))
  (when arriving (track-arguments! arriving args))
  (define outcome
    (with-handlers ([converts-to-broken? (lambda (error) (cons 'broken error))])
      (cons 'ok
            (run-behaviors v (turn-context turn owner arriving (current-thread))
                           (lambda () (run method args))))))
  (case (car outcome)
    [(broken) (turn-break! turn (exn->message (cdr outcome)))]
    [else (settle-turn-reply turn (cdr outcome) out-reply)]))

;; The GlowcapHostBehavior for a vat actor: each wire
;; deliver runs the actor's current cell through `run-turn` (so `bcom` and
;; time-travel apply) with the vat current, as a local `$` would. A trampoline holds
;; its Host `m` weakly, because the table of spawned actors outlives every Host.
(define (make-actor-trampoline m v actor-id)
  (define weak-host (make-weak-box m))
  (lambda (_ctx turn verb-ptr verb-len args-ptr args-len out-reply)
    (serve-foreign-call weak-host v turn verb-ptr verb-len args-ptr args-len out-reply
                        (lambda (method args)
                          (run-turn (actor-ref v actor-id) method args)))))

;; The GlowcapHostBehavior for a Host publication (`host-publish`):
;; one behavior closure hosted once under a Host-wide alias. It is bound to no
;; Racket vat; the core Host Vat projects it onto sessions as needed. The
;; behavior lives in a cell here so a `bcom` return still swaps it; a `forward`
;; return reaches only far targets (there is no Racket vat to resolve a local
;; one against).
(define (make-publication-trampoline m behavior)
  (define weak-host (make-weak-box m))
  (define cell (box behavior))
  (lambda (_ctx turn verb-ptr verb-len args-ptr args-len out-reply)
    (serve-foreign-call weak-host #f turn verb-ptr verb-len args-ptr args-len out-reply
                        (lambda (method args)
                          (define result (apply (unbox cell) method args))
                          (cond
                            [(become? result)
                             (set-box! cell (become-behavior result))
                             (become-result result)]
                            [else result])))))

;; Observe a local vow to settlement and classify: register the listener, run
;; the turn in `drive`, and (when a proxy forwarding to a far target deferred
;; the settle onto a wire reply) pump until it lands. Returns the fulfilled
;; value; a broken vow raises the typed ERR-BROKEN. The one awaiting loop under
;; `session-send`'s local arm and `session-await`'s.
(define (await-local-vow c vow who label)
  (define v (session-vat c))
  (define result (box 'pending))
  (with-vat v
    (on vow
        (lambda (val) (set-box! result (cons 'ok val)))
        #:catch (lambda (m) (set-box! result (cons 'broken m)))))
  (drive v)
  (unless (pair? (unbox result))
    (pump-until c (lambda () (pair? (unbox result))) who
                #:closed-message (format "connection closed before ~a settled" label)))
  (define r (unbox result))
  (if (eq? (car r) 'broken)
      (raise-broken who label (cdr r))
      (cdr r)))

;; The awaiting loop for a send whose target resolved to a local actor: the
;; turn runs in `drive`; a proxy forwarding to a far target defers the settle
;; onto the reply, which the pump reads off the wire.
(define (session-send-local c resolved verb args)
  (define vow (with-vat (session-vat c) (apply <- resolved verb args)))
  (await-local-vow c vow 'session-send verb))

;; Near-hosted vs far send dispatch (blocking): resolve the target, then local
;; `session-send-local` or far mint + `await-vow`. Session keeps guard/drain.
;; `await-vow` flushes the far-send batch before parking. The caller has refused
;; a behavior, because a local proxy may forward to a far target.
(define (dispatch-send c target verb args)
  (define resolved (vat-resolve-target (session-vat c) target))
  (cond
    [(actor-ref? resolved) (session-send-local c resolved verb args)]
    [else
     (define vow (session-far-send c resolved verb args #t))
     (await-vow c vow 'session-send verb #:release? #t)]))

;; Near-hosted vs far send-promise dispatch: local runs `<-` + `drive` and
;; returns the vow; a far mint schedules immediate transport progress and
;; remains a valid pipeline target until its public handle is released.
(define (dispatch-send-promise c target verb args)
  (define v (session-vat c))
  (define resolved (vat-resolve-target v target))
  (cond
    [(actor-ref? resolved)
     (define vow (with-vat v (apply <- resolved verb args)))
     ;; A local target runs its turn now; a far/pipelined target leaves on the
     ;; settling `session-send`'s pump, so the whole chain travels as one batch.
     (drive v)
     vow]
    [else (session-far-send c resolved verb args #t)]))

;; Near-hosted vs far tell dispatch: local `<-np` + `drive`; far mint (flushes).
(define (dispatch-tell c target verb args)
  (define v (session-vat c))
  (define resolved (vat-resolve-target v target))
  (cond
    [(actor-ref? resolved)
     (with-vat
      v
      (define vow (apply <- resolved verb args))
      (on vow #:catch
          (lambda (message)
            (host-record-callerless-failure!
             (session-host c) "tell.behavior"
             (exn:fail message (current-continuation-marks))))))
     (drive v)]
    [else (session-far-send c resolved verb args #f)]))

;; ADR-0016 caretaker actor constructor: forwards to `target` while `live` is
;; true, else breaks with "Revoked". Session registers the spawn and tracks
;; the live box for `session-revoke!`. The behavior holds `target` itself and
;; resolves it in `v` on each call. An owned reference is what keeps its actor
;; hosted, so a proxy that held only the resolved actor id would outlive it.
(define (caretaker-behavior v live target)
  (lambda (bcom)
    (lambda (method . args)
      (if (unbox live)
          (forward (vat-resolve-target v target) method args)
          (error "Revoked")))))

;; ADR-0016 attenuator actor constructor: forwards only allow-listed verbs
;; (strings), else breaks with "Attenuated". It holds `target` as the caretaker
;; does.
(define (attenuate-behavior v allow target)
  (lambda (bcom)
    (lambda (method . args)
      (if (and method (member (symbol->string method) allow))
          (forward (vat-resolve-target v target) method args)
          (error "Attenuated")))))

;; Construct an actor in session `c`'s vat and host it: build the trampoline that
;; runs the actor's current cell on each wire deliver, bind it at a fresh Host
;; identity, and record the identity in the vat so the opaque reference resolves in
;; process. The actor joins the vat in the atomic section that registers it, so a
;; refused or killed registration leaves no actor behind. The constructor runs
;; first, outside the Host lock, because it is application code.
;; A spawn goes through the turn-time verb inside a hosted turn (a served
;; factory minting the capability it replies with) and returns an owned
;; reference: once it and every exported copy are gone, the library frees the
;; actor and its vat rows leave with it. A publication lives as long as its
;; Host. Session's `session-spawn` / `session-publish` / proxy factories wrap
;; this.
(define (host-new-actor! c constructor args #:name [name #f])
  (define v (session-vat c))
  (define-values (actor install!)
    (with-vat v (prepare-actor constructor args)))
  (define m (session-host c))
  (define tramp (make-actor-trampoline m v (actor-ref-id actor)))
  (cond
    [name
     (define nb (string->bytes/utf-8 name))
     (call-with-publication m tramp
       (lambda ()
         (define-values (rc p)
           (glowcap_host_session_publish (session-ptr c) (pin-immobile nb) (bytes-length nb)
                                         tramp #f #f))
         (check/host rc)
         (GlowcapReference-id p))
       (lambda (id)
         (adopt-host-reference m id (lambda () (install!) (bind-export! v actor id)))))]
    [else
     (define turn (current-turn-for c))
     (define bound (box #f))
     (define (forget!)
       (when (unbox bound)
         (hash-remove! (vat-exports v) (unbox bound))
         (hash-remove! (vat-revocables v) (unbox bound)))
       (hash-remove! (vat-cells v) (actor-ref-id actor)))
     (call-with-hosted-registration m tramp forget!
       (lambda (ctx free)
         (define-values (rc p)
           (if turn
               (glowcap_host_turn_spawn turn tramp ctx free)
               (glowcap_host_session_spawn (session-ptr c) tramp ctx free)))
         (check/host rc)
         (GlowcapReference-id p))
       (lambda (id)
         (adopt-host-reference m id
           (lambda ()
             (set-box! bound id)
             (install!)
             (bind-export! v actor id)))))]))

;; ADR-0016 caretaker factory: spawn a forwarding actor over `target`, host
;; it, and record the live box for `revoke-caretaker!`. Session's
;; `session-caretaker` is the thin public wrapper.
(define (caretaker-proxy c target)
  (define v (session-vat c))
  ;; A released target is refused here, before anything is spawned.
  (void (vat-resolve-target v target))
  (define live (box #t))
  ;; An ordinary spawned actor whose behavior tail-forwards to the target, so
  ;; the proxy answers a local call as a partner's delivery does.
  (define proxy (host-new-actor! c (caretaker-behavior v live target) '()))
  (hash-set! (vat-revocables v) (ref-id proxy) live)
  proxy)

;; ADR-0016 attenuator factory: spawn a verb-filtered forwarding actor over
;; `target` and host it. Session's `session-attenuate` wraps this.
(define (attenuate-proxy c target verbs)
  (define v (session-vat c))
  (void (vat-resolve-target v target))
  (define allow (map (lambda (verb) (if (symbol? verb) (symbol->string verb) verb)) verbs))
  (host-new-actor! c (attenuate-behavior v allow target) '()))

;; Sever a caretaker `proxy` from `caretaker-proxy` / `session-caretaker`:
;; clear the live flag and drop the revocables row. Idempotent.
(define (revoke-caretaker! c proxy)
  (unless (ref? proxy)
    (raise-glowcap 'session-revoke! ERR-INVALID-ARGUMENT
                   "revoke target is not a caretaker proxy: ~a" proxy))
  (define revocables (vat-revocables (session-vat c)))
  (define live (hash-ref revocables (ref-id proxy) #f))
  (when live
    (set-box! live #f)
    (hash-remove! revocables (ref-id proxy))))
