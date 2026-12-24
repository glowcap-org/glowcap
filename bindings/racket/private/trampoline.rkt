#lang racket/base
;; Internal: the bridge between the vat's local actors and the byte-fed host's
;; wire hosting: one actor, two doors. An actor spawned through a session
;; lives in the Racket vat as a closure cell; this module builds the
;; `GlowcapHostBehavior` trampoline the host invokes on each wire deliver, hosts
;; spawn/publish mint (`register-hosted-actor!`), and owns the ADR-0016 proxy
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
         racket/lazy-require
         "constants.rkt"
         "ffi-shared.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "value.rkt"
         "abi-value.rkt"
         "vat.rkt"
         "callback.rkt")

;; Session + pump for the local-send await path (session eagerly requires this
;; module; lazy-require breaks the cycle).
(lazy-require
 ["session/state.rkt" (session? session-vat session-host session-ptr)]
 ["host/state.rkt" (host-record-callerless-failure!)]
 ["pump.rkt" (pump-until current-deliver-owner)]
 ["host/state.rkt" (call-with-host host-session-for-ptr
                                   call-with-hosted-registration call-with-publication)]
 ["promise.rkt" (await-vow session-far-send)]
 ["gc.rkt" (track-arguments! adopt-host-reference)])

(provide (all-defined-out))

;; The turn context while a hosted actor's trampoline runs: the opaque
;; `GlowcapHostTurn*`, owning Host, and optional public ingress Session, or #f
;; outside any turn. `session-spawn`/`session-caretaker` read it to pick the
;; turn-time spawn (`glowcap_host_turn_spawn`) over the top-level one, which
;; the host refuses inside a callback; the pump reads it to defer action
;; drains to the enclosing verb's unwind. A thread the behavior starts inherits
;; `running-turn` and may outlive the turn, so the context counts only on the
;; thread that runs it.
(define running-turn (make-parameter #f))
(struct turn-context (turn host session thread) #:transparent)
(define (current-turn)
  (define t (running-turn))
  (and t (eq? (turn-context-thread t) (current-thread)) t))

;; The current turn pointer when it belongs to a Port on `c`'s Host, else #f.
;; A hosted actor may outlive the Port it was first projected through, and a
;; turn-time spawn needs only the Host-owned turn, not a Port handle.
(define (current-turn-for c)
  (define t (current-turn))
  (and t
       c
       (eq? (turn-context-host t) (session-host c))
       (turn-context-turn t)))

;; Whether ANY hosted turn is running on this thread. The pump defers action
;; drains while one is (the host refuses the driving verbs inside a callback;
;; everything enqueued flushes when the enclosing call unwinds).
(define (inside-turn?) (and (current-turn) #t))

;; Every wait a Host verb would make calls this before the verb commits anything. A
;; behavior runs in atomic mode, so no other thread could end its wait.
(define (refuse-wait-in-turn who)
  (when (inside-turn?)
    (raise-glowcap who ERR-INVALID-ARGUMENT
                   "a behavior cannot wait inside its turn; defer the turn or use another thread")))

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

;; Resolve a trampoline result into the turn's answer: a plain value marshals
;; into the reply; a `forward` composes locally or defers through the host's
;; turn-forward; a raise (handled by the caller) breaks with the message. The
;; local chase is bounded by the hop cap (a caretaker forwarding to itself
;; would spin this loop forever), so hop 257 breaks the answer with the cycle
;; message instead.
(define (settle-turn-reply c v turn result out-reply)
  (define chased
    (chase-local-actor-forwards
     result
     (lambda (target method args) (run-turn target method args))
     ;; Wire path: map near-export positions to local actor-refs before the
     ;; actor-ref? hop test. Host publication trampolines have no vat and use the identity.
     #:resolve-target (lambda (t) (if v (vat-resolve-target v t) t))))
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
;; context, and settle the reply. Only the behavior call is application policy:
;; its raises (an attenuator's "Attenuated", a revoked caretaker's "Revoked",
;; an unknown-method error) cross the boundary as a broken answer. Decode,
;; routing, reply encoding, and FFI settlement failures remain binding/wire
;; failures: the callback latches them and returns ERR-INTERNAL, and the feed
;; that ran it raises the exact failure into the Session owner once C returns,
;; instead of mislabeling it as a partner-visible behavior result.
(define (serve-foreign-call v turn verb-ptr verb-len args-ptr args-len out-reply run)
  (run-c-callback "host.behavior" ERR-INTERNAL
                  (lambda ()
                    (serve-foreign-call/latched v turn verb-ptr verb-len args-ptr args-len
                                                out-reply run))))

(define (serve-foreign-call/latched v turn verb-ptr verb-len args-ptr args-len out-reply run)
  (define method (decode-verb verb-ptr verb-len))
  (define args (args<-c args-ptr args-len))
  ;; An FFI callback can only run synchronously inside the pump's feed
  ;; bracket. The arriving Session supplies routing; never retain the Port
  ;; that happened to create this Host-owned actor.
  (define carrier (current-deliver-owner))
  (unless carrier (error "hosted callback ran outside FFI Host progress"))
  ;; A callback can arrive on an internal redeemed session with no public
  ;; wrapper. The turn still supplies exact Host identity; per-session policy
  ;; exists only when the Host registry already owns a wrapper.
  (define-values (session-rc session-ptr*) (glowcap_host_turn_session turn))
  (check/host session-rc)
  (define owner (if (session? carrier) (session-host carrier) carrier))
  (define arriving
    (or (host-session-for-ptr owner session-ptr*)
        (and (session? carrier) carrier)))
  (when arriving (track-arguments! arriving args))
  (define outcome
    (with-handlers ([converts-to-broken? (lambda (error) (cons 'broken error))])
      (cons 'ok
            (parameterize ([running-turn (turn-context turn owner arriving (current-thread))])
              ;; C runs with breaks off, and a thread inherits that setting from
              ;; the code that starts it. A thread that a behavior starts must be
              ;; breakable, so application code runs with breaks on. The behavior
              ;; itself stays whole, because atomic mode holds a break back until
              ;; C has returned.
              (parameterize-break #t (run method args))))))
  (case (car outcome)
    [(broken) (turn-break! turn (exn->message (cdr outcome)))]
    [else (settle-turn-reply arriving v turn (cdr outcome) out-reply)]))

;; The GlowcapHostBehavior for a vat actor: each wire
;; deliver runs the actor's current cell through `run-turn` (so `bcom` and
;; time-travel apply) with the vat current, as a local `$` would.
(define (make-actor-trampoline v actor-id)
  (lambda (_ctx turn verb-ptr verb-len args-ptr args-len out-reply)
    (serve-foreign-call v turn verb-ptr verb-len args-ptr args-len out-reply
                        (lambda (method args)
                          (run-turn (actor-ref v actor-id) method args)))))

;; The GlowcapHostBehavior for a Host publication (`host-publish`):
;; one behavior closure hosted once under a Host-wide alias. It is bound to no
;; Racket vat; the core Host Vat projects it onto sessions as needed. The
;; behavior lives in a cell here so a `bcom` return still swaps it; a `forward`
;; return reaches only far targets (there is no Racket vat to resolve a local
;; one against).
(define (make-publication-trampoline behavior)
  (define cell (box behavior))
  (lambda (_ctx turn verb-ptr verb-len args-ptr args-len out-reply)
    (serve-foreign-call #f turn verb-ptr verb-len args-ptr args-len out-reply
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
;; `await-vow` flushes the far-send batch before parking.
(define (dispatch-send c target verb args)
  (define resolved (vat-resolve-target (session-vat c) target))
  (cond
    [(actor-ref? resolved) (session-send-local c resolved verb args)]
    [else
     (refuse-wait-in-turn 'session-send)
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

;; Host `actor` on session `c`: build the trampoline that runs the actor's
;; current cell on each wire deliver and bind it at a fresh Host identity, then
;; record the identity in the vat so the opaque reference resolves in process.
;; A spawn goes through the turn-time verb inside a hosted turn (a served
;; factory minting the capability it replies with) and returns an owned
;; reference: once it and every exported copy are gone, the library frees the
;; actor and its vat rows leave with it. A publication lives as long as its
;; Host. Session's `session-spawn` / `session-publish` / proxy factories wrap
;; this.
(define (register-hosted-actor! c actor #:name [name #f])
  (define v (session-vat c))
  (define m (session-host c))
  (define tramp (make-actor-trampoline v (actor-ref-id actor)))
  (cond
    [name
     (define nb (string->bytes/utf-8 name))
     (call-with-publication m tramp
       (lambda ()
         (define-values (rc p)
           (glowcap_host_session_publish (session-ptr c) (pin-immobile nb) (bytes-length nb)
                                         tramp #f #f))
         (check/host rc)
         (define id (GlowcapReference-id p))
         (bind-export! v actor id)
         (make-ref/internal id)))]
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
         (define id (GlowcapReference-id p))
         (bind-export! v actor id)
         (set-box! bound id)
         (adopt-host-reference m id)))]))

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
  (define actor
    (with-vat v
      (spawn (caretaker-behavior v live target))))
  (define proxy (register-hosted-actor! c actor))
  (hash-set! (vat-revocables v) (ref-id proxy) live)
  proxy)

;; ADR-0016 attenuator factory: spawn a verb-filtered forwarding actor over
;; `target` and host it. Session's `session-attenuate` wraps this.
(define (attenuate-proxy c target verbs)
  (define v (session-vat c))
  (void (vat-resolve-target v target))
  (define allow (map (lambda (verb) (if (symbol? verb) (symbol->string verb) verb)) verbs))
  (define actor
    (with-vat v
      (spawn (attenuate-behavior v allow target))))
  (register-hosted-actor! c actor))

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
