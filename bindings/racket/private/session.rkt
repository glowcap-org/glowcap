#lang racket/base
;; Internal: the CapTP `session` surface over the byte-fed host
;; (libglowcap_host, ADR-0011). It owns the application verbs and
;; serve path, construction/abandon, and the core-selected terminal effect.
;; `session/state.rkt`, `session/identity.rkt`,
;; `session/establish.rkt`, `session/transport-end.rkt`, and `session/close.rkt` own
;; their named siblings.
;; Dial/listen orchestration lives in `dial.rkt` and `tcp-listen.rkt`; pump owns
;; the byte path and shared drain choreography; action, promise, and
;; bounded-write-queue subjects live in their named private modules. This module
;; composes those owners into the Session API.
;;
;; THE ACTION DRAIN. After any top-level host verb, the action queue drains
;; until dry (the one loop rule): a NEED_GIFT_ID draws 32 random bytes on the
;; spot, a FLUSH wakes the named session's writer thread
;; (`session/outbound.rkt`), and a DIAL parks the executor among the drain's
;; fires. The pops run under the host's reentrant lock (`call-with-host`), so
;; several green threads can share one host (a server's accepted sessions, a
;; gifter's exporter dial) while the C host sees one caller at a time. Socket
;; writes happen only on each session's writer, and everything else that can
;; block (dial executors, listener fires) runs after the lock releases. Reads
;; happen outside the lock too: `pump-until` (in `pump.rkt`) makes one thread
;; the session's reader (the `async-connection` reader gate), parks drain
;; effects until that gate clears, and parks every other pump on the host's
;; progress event. No reader waits on its own write, so a partner slow to read
;; never stops this side reading.

(require ffi/unsafe
         "constants.rkt"
         "abi-value.rkt"
         "ffi-ocapn.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "value.rkt"
         "vat.rkt"
         "async.rkt"
         (combine-in "host.rkt" "host/state.rkt")
         "trace.rkt"
         "trampoline.rkt"
         "turn.rkt"
         "pump.rkt"
         "action.rkt"
         "promise.rkt"
         "gc.rkt"
         "locator.rkt"
         (only-in "transport.rkt" byte-connector?)
         "claim.rkt"
         "session/state.rkt"
         "session/outbound.rkt"
         "session/transport-end.rkt"
         "session/verdict.rkt"
         "session/write.rkt")

(provide (all-defined-out)
         ;; Tests that require this module for CapTP verbs read `session-last-abort`
         ;; here. The handshake bound lives in `pump.rkt`, beside the deadline
         ;; machinery dial and accept share, and the public barrel takes it from here.
         session-last-abort
         session-partner-abort
         HANDSHAKE-TIMEOUT-MS)

;; A broken byte stream retires only its Session. This may run from an
;; unrelated Host action drain, so it contains teardown failures on the same
;; Session instead of aborting the drain or recursively starting core close.
(define (retire-session-wire-failure! c)
  (with-handlers ([raised-failure?
                   (lambda (error)
                     (record-session-wire-failure! c error)
                     (void))])
    (handle-transport-loss! c)))

;; Distributed GC (`session-with-gc!` / `track-argument!` / `drain-gc!`) lives in
;; `private/gc.rkt`. `session-last-abort` lives in `private/session/verdict.rkt`.

;; ── The action drain ──────────────────────────────────────────────────────────
;; Decode + execute (`drain-host-actions!`) live in `private/action.rkt`.
;; Post-lock writes, fires, host drain brackets, feed / flush / EOF, and
;; `pump-until` live in `private/pump.rkt`.

;; Far-send / far-tell mint (`session-far-send`) lives in `promise.rkt`.

;; Break every far vow still parked on `c`, firing each listener with
;; `message` (or the partner's retained abort diagnostic when one arrived).
;; The vat-level `break-far-vows!` reaches here through the installed far half.
;; The FFI lives in pump; this wrapper owns the session-effect drain.
(define (session-break-far-vows! c message)
  (with-session-drain c
    (lambda ()
      (break-far-vows-bytes! c (string->bytes/utf-8 message)))))

;; ── Construction: build, establish, dial, listen, accept ─────────────────────

;; Wrap a freshly minted Host session in a `session`: build the pump
;; state and the vat, install the vat's far half, and join the host's registry
;; so a FLUSH action and a routed send can find it. The single place a
;; `session` is born, so every path shares the same wiring.
(define (build-session m ptr transport time-travel?)
  (define ac (make-async-connection transport))
  (define v (make-vat #:time-travel? time-travel?))
  ;; The writer starts on its first FLUSH, possibly inside a reader's drain,
  ;; and runs in this construction context instead of that reader's.
  (define writer
    (make-outbound (lambda () (write-session-outbound! c))
                   (lambda (result) (finish-session-close! c result))
                   (lambda () (host-bump-progress! m))))
  (define c (session ac v m ptr
                     writer
                     (make-GlowcapManagedFrame #f 0 0 #f (make-vector 8 0))
                     (make-bytes HOST-OUTBOUND-PREFIX-CAP)
                     (box #f)
                     (box OK)
                     (box #f)
                     (box #f)
                     (box #f)
                     (box #f)
                     (make-claim)
                     (box #f)
                     (box #f)
                     (box #f)))
  (set-box! (async-connection-session ac) c)
  (vat-install-far!
   v
   (far-ops (lambda (ref method args answer?) (session-far-send c ref method args answer?))
            (lambda (a-vow listener) (session-vow-listen! a-vow listener))
            (lambda (message) (session-break-far-vows! c message))))
  (host-register-session! m ptr c)
  c)

;; Retire the connection from the host and free the C handle: the core settles
;; parked far vows during release, stranded sibling withdraws fail closed, and
;; the queued teardown effects drain. The handle, its registry row, and the
;; marks that say it is gone change in the drain's atomic section, so a caller
;; killed on the way leaves the session either untouched or released, and the
;; next caller can finish. The connection reads as closed from the same moment.
;; Every release of a byte-fed session comes through here, so this is where the Host
;; hears that this side let the transport go, unless an earlier step of the end told it
;; how the transport ended. A released Host freed the handle itself, so only the marks
;; are left to change.
(define (abandon-session! c)
  (define m (session-host c))
  (define ac (session-async c))
  ;; The handle must see exactly one release, so the commit does nothing once
  ;; the session is released. `release-pending?` says a turn already parked it.
  (define (commit-release!)
    (set-box! (async-connection-closed? ac) #t)
    (set-box! (session-release-pending? c) #f)
    (unless (session-released? c)
      (define ptr (session-ptr c))
      (unless (unbox (host-released? m))
        (report-transport-closed! c)
        (retain-partner-abort! c)
        (ffi-session-release! m ptr)
        (host-unregister-session! m ptr))
      (set-box! (async-connection-released? ac) #t)))
  (cond
    [(or (session-released? c) (unbox (session-release-pending? c)))
     (set-box! (async-connection-closed? ac) #t)]
    [(inside-turn?)
     ;; Mid-turn: park the complete release commit. Nested
     ;; `with-session-drain` would re-enter the feed's drain under the
     ;; trampoline latch and hang; the enclosing feed drains the park and
     ;; FAIL completions after the trampoline returns (Python/TS parity).
     (set-box! (async-connection-closed? ac) #t)
     (set-box! (session-release-pending? c) #t)
     (host-park-release! m commit-release!)]
    [else
     ;; The abandoned connection's own parked frames die with it, but the
     ;; drain may flush a *different, healthy* connection (a sibling withdraw
     ;; failing closed), whose writer takes those frames on its own thread.
     ;; The core has already classified any queued FAIL completion.
     (with-session-drain c commit-release!)
     (when (unbox (host-released? m)) (commit-release!))]))

;; Put everything queued on `c` on its byte channel and return `commit`'s value.
;; `commit` queues more first: it calls a library verb and adopts what the verb
;; answers, in the locked half that drains it. A verb's refusal is raised as
;; itself and leaves the session alone. Inside a turn the enclosing drain does the
;; rest.
(define (session-flush! c [commit void])
  (define m (session-host c))
  (cond
    [(inside-turn?) (host-commit! m commit)]
    [else
     (define refusal #f)
     ;; #f until the commit has run, then a box of its value.
     (define result #f)
     ;; A break is not a failure of the session. It lands before the commit, or
     ;; after the writer has been asked, so the session stays whole.
     (with-handlers ([raised-failure?
                      (lambda (error)
                        ;; The writer keeps its own failure, so one raised here
                        ;; after another says nothing more.
                        (unless (session-transport-ending? c)
                          (record-session-wire-failure! c error))
                        (retire-session-wire-failure! c)
                        (raise-session-wire-failure! c)
                        (unless result (raise error)))])
       ;; This session is flushed whether or not an action named it, and the
       ;; caller returns only once its writer has written what was queued.
       (define covering
         (with-host-drain m
           (lambda ()
             (with-handlers ([(lambda (_) #t) (lambda (error) (set! refusal (box error)))])
               (set! result (box (commit))))
             (define drained (drain-host-actions! m))
             (values drained (and (not refusal) (outbound-request! (session-outbound c)))))))
       (when covering (await-session-written! c covering 'session-flush!)))
     (when refusal (raise (unbox refusal)))
     (raise-session-wire-failure! c)
     (unbox result)]))

(define (session-close-code-error result)
  (and (not (= result OK))
       (make-glowcap-error result (if (= result ERR-TIMEOUT)
            "session-close!: finish close exhausted its grace period"
            (format "session-close!: session close failed with glowcap error ~a" result)))))

(define (raise-session-terminal-failure! c)
  (raise-session-wire-failure! c)
  (define result (unbox (session-close-result c)))
  (cond
    [(exn? result) (raise result)]
    [(not (= result OK))
     (define error (session-close-code-error result))
     (when error
       (set-box! (session-close-result c) error)
       (raise error))]))

;; Execute the terminal effect selected by the core. This is deliberately
;; separate from `session-close!`: action dispatch closes the transport and
;; releases projection state, but never chooses close policy.
(define (finish-session-close! c result)
  (define close-error (session-close-code-error result))
  (set-box! (session-close-result c) (or close-error result))
  (when close-error (record-session-wire-failure! c close-error))
  (report-before-close! c)
  (close-session-transport! c)
  (with-handlers ([raised-failure?
                   (lambda (error) (record-session-wire-consequence! c error))])
    (abandon-session! c)))

;; ── Spawning, publishing, and the proxy verbs ─────────────────────────────────

;; Spawn/publish hosting mint (`host-new-actor!`) lives in
;; `trampoline.rkt`.

;; Spawn a local actor and return an owned Host capability to hand a partner.
;; `(session-spawn c ^name arg …)` constructs like `spawn`. Wire export
;; positions stay inside glowcap. Callable from inside a served turn (a
;; factory's `create` minting the task it replies with). The actor is collected
;; once the collector or `session-release!` spends the reference and every
;; exported copy is gone.
(define (session-spawn c constructor . args)
  (host-new-actor! c constructor args))

;; Publish an actor fetchable by name (a swiss-number). Returns its opaque Host
;; capability.
(define (session-publish c name constructor . args)
  (host-new-actor! c constructor args #:name name))

;; The Host capability for the object published under `name`, or
;; #f when nothing is published there.
;;
;; `session-publish` returns its own capability, so this is for the other
;; publisher: `host-publish` hosts one actor under a Host-wide alias
;; and returns nothing. Reading its Host identity lazily projects it onto this
;; session so an application can pass it as an ordinary capability argument.
;;
;; A Host publication is a bare trampoline closure here rather than a vat actor, so the
;; result is for handing to a partner: unlike a `session-spawn` capability, a
;; local send to it is not composed in Racket.
(define (session-published-ref c name)
  (define m (session-host c))
  (define nb (string->bytes/utf-8 name))
  (define-values (rc capability)
    (call-with-host m
      (lambda ()
        (glowcap_host_session_published_ref
         (session-ptr c) (pin-immobile nb) (bytes-length nb)))))
  (cond
    [(= rc ERR-NOT-FOUND) #f]
    [else (check/host rc) (make-ref/internal (GlowcapReference-id capability))]))

;; Wrap `target` in a revocable caretaker (ADR-0016). Returns the proxy capability
;; to hand a partner; every call through it forwards to `target` until
;; `session-revoke!`, after which each breaks with "Revoked". `target` may be a
;; capability imported over the wire (the proxy forwards transparently), so this
;; hands out a revocable view of authority you do not own locally.
(define (session-caretaker c target)
  (caretaker-proxy c target))

;; Wrap `target` in an attenuator (ADR-0016): a proxy that forwards only the
;; calls whose verb is in `verbs` (strings or symbols) and breaks every other
;; with "Attenuated". Returns the proxy near capability to hand a partner. The
;; proxy is a plain spawned actor.
(define (session-attenuate c target verbs)
  (attenuate-proxy c target verbs))

;; Revoke a caretaker `proxy` (the near capability `session-caretaker` returned):
;; every later call through it breaks with "Revoked". Idempotent.
(define (session-revoke! c proxy)
  (revoke-caretaker! c proxy))

;; ── The application verbs ─────────────────────────────────────────────────────

;; Eventual-send `verb` to `target` and drive the session until the reply
;; settles, returning the fulfilled value, the request/reply half whose
;; fire-and-forget sibling is `session-tell`. A reference this session spawned
;; resolves in process; a partner's ref goes out on the wire, and a redeemed
;; handoff token routes to the exporter session that hosts it. A broken
;; reply raises a typed `exn:fail:glowcap` carrying GLOWCAP_ERR_BROKEN,
;; as the Python and Rust `send`s fail. Single-threaded: it pumps events
;; itself, matching the rest of the Racket binding. The local arm is
;; `session-send-local` in `trampoline.rkt`.
;; Listen on a far capability this session holds (CapTP op:listen): the
;; returned vow settles with the listen notification, which may be any value,
;; not only a capability. In 1.0, the target may be a far promise or live far
;; object; in glowcap-next, the target must be a promise. A re-gifted promise
;; routes to its exporter session transparently.
(define (session-listen c target)
  (issue-through-handle
   c
   (lambda ()
     (guard-open 'session-listen c)
     (drain-gc! c)
     (listen-far c target))))

;; Resolve objects locally and promises through their Host settlement vow.
(define (session-resolve c target)
  (refuse-wait-in-turn 'session-resolve)
  (guard-open 'session-resolve c)
  (drain-gc! c)
  (resolve-reference c target))

(define (session-send c target verb . args)
  (refuse-wait-in-turn 'session-send)
  (guard-open 'session-send c)
  (drain-gc! c) ; flush any imports reclaimed since the last session op
  (dispatch-send c target verb args))

;; Eventual-send `verb` to `target`, drive the session to the reply as
;; `session-send` does, and also hand back the direct session that reply lives
;; on: `(values reply via)`.
;;
;; When `target` answers with a three-party handoff give (a room's `introduce`
;; naming another member, say), this host redeems it by dialing the exporter,
;; and the reply settles as a capability hosted on that fresh direct
;; session. Its byte connection is otherwise internal to the binding. `via` is
;; the application-facing session, so the caller can spawn or publish its own
;; objects in the very CapTP conversation the redeemed capability lives in.
;; That is the one place a capability handed back to the exporter is valid: an
;; OCapN near export names a position in one specific session, so an inbox
;; spawned on the introducing session means nothing to the exporter that
;; receives it.
;;
;; `via` is #f whenever no such exporter session is in play: the reply is not a live
;; capability at all, or it is an ordinary far reply from `target` itself, or
;; its exporter session has already gone. `(or via c)` is then the session
;; to work on, and the caller needs no separate case for the two.
;;
;; The exporter is resolved from the reply's own route rather than from
;; whichever dial this host finished most recently. So it stays exact with
;; several introductions in flight at once, and a reply whose exporter an
;; earlier redeem already dialed resolves to that live session with no second
;; session opened.
(define (session-send-redeeming c target verb . args)
  (refuse-wait-in-turn 'session-send-redeeming)
  (guard-open 'session-send-redeeming c)
  (drain-gc! c) ; flush any imports reclaimed since the last session op
  (define reply (dispatch-send c target verb args))
  (define home (and (ref? reply) (host-exporter-for (session-host c) reply)))
  (values reply (and home (not (eq? home c)) home)))

;; Eventual-send `verb` to `target` and return its vow WITHOUT driving the
;; session to a reply. It is the non-blocking half of `session-send` and the seam
;; for promise pipelining (ADR-0003). The returned vow is itself a valid
;; `target` for a later `session-send`/`session-send-promise`/`session-tell`, so a
;; dependent call rides a `desc:answer` deliver the partner queues until the
;; answer settles; a `create -> use` chain then costs one round trip.
;; Each send schedules progress before returning; settling the tail observes the
;; result rather than making an otherwise-idle chain move. Use `session-tell`
;; for a dependent delivery whose answer is not needed.
;; A target belongs to the Host that minted it; another Host refuses it before
;; interpreting the Host-local vow number.
;; A reference this session spawned resolves in process.
;; A send this session could never issue (the session is closed, the target is
;; a spent capability, an argument will not marshal) comes back as a handle
;; that reports the failure, not as a raise. `session-send-promise` returns
;; before the answer settles so a caller can pipeline at it, so its failure has
;; to travel the same way its answer does: a caller who wraps the settle in a
;; handler and gets the failure at the call site instead never sees it.
(define (session-send-promise c target verb . args)
  (issue-through-handle
   c
   (lambda ()
     (guard-open 'session-send-promise c)
     (dispatch-send-promise c target verb args))))

;; Drive the connection until `a-vow` settles, returning its fulfilled value,
;; the awaiting half of `session-send-promise` / `session-index` / `session-untag`. A
;; broken vow raises a typed `exn:fail:glowcap` (GLOWCAP_ERR_BROKEN), as
;; `session-send` does. A local vow settles in `drive`; a far vow settles on a wire reply,
;; or immediately when the resolution already arrived while a sibling
;; projection pumped the loop. Single-threaded: it pumps events itself, like
;; the rest of the binding.
(define (session-await c a-vow)
  (refuse-wait-in-turn 'session-await)
  (cond
    [(session-vow? a-vow) (await-vow c a-vow 'session-await "the vow")]
    [(local-vow? a-vow) (await-local-vow c a-vow 'session-await "the vow")]
    [else
     (raise-glowcap 'session-await ERR-INVALID-ARGUMENT "not a vow: ~a" a-vow)]))

;; Fetch a partner's published capability by name, returning the far
;; reference. The canonical fetch lives in the library: one call registers the
;; bootstrap import, allocates the answer, and queues the deliver; the host
;; enrolls the fulfilled capability under a node-unique token (ADR-0026)
;; before the completion fires, so two capabilities fetched at the same wire
;; position on different connections never collide, and a return re-gifts the
;; right home. A partner break raises a typed glowcap failure
;; (GLOWCAP_ERR_BROKEN); a fetch that fulfills with anything but a capability
;; raises a typed unsupported-value failure, the same code the Python binding
;; uses for the same shape. The shared mint→await→classify body is
;; `blocking-fetch` in `promise.rkt`.
(define (session-fetch c name)
  (refuse-wait-in-turn 'session-fetch)
  (guard-open 'session-fetch c)
  (drain-gc! c) ; flush any imports reclaimed since the last session op
  (define nb (string->bytes/utf-8 name))
  (blocking-fetch c 'session-fetch "fetch"
                  (lambda ()
                    (glowcap_host_session_fetch (session-ptr c) (pin-immobile nb)
                                                (bytes-length nb)))
                  #:track-gc? #t))

;; Enliven a sturdyref against this session (ADR-0007): bring the durable
;; `(peer, swissnum)` to life as a live capability. The host verifies the full
;; locator against this session before consulting its dedup cache. A repeat enliven
;; of the same swissnum on this session short-circuits with no wire traffic
;; (its SETTLE completion is queued before the minting call returns). The
;; session must already be open to the sturdyref's peer; this session-level
;; call never dials. A partner break raises a typed
;; GLOWCAP_ERR_BROKEN; a fulfill that is not a capability raises the typed
;; unsupported-value failure, matching `session-fetch` and the other bindings.
(define (session-enliven c sturdyref)
  (refuse-wait-in-turn 'session-enliven)
  (guard-open 'session-enliven c)
  (define sturdyref-bytes (string->bytes/utf-8 sturdyref))
  (blocking-fetch c 'session-enliven "enliven"
                  (lambda ()
                    (glowcap_host_session_enliven (session-ptr c) (pin-immobile sturdyref-bytes)
                                               (bytes-length sturdyref-bytes)))
                  #:track-gc? #t))

;; Fire-and-forget eventual-send (Goblins `<-np`): no answer is allocated and no
;; reply comes back, so a notification or broadcast costs one deliver. A
;; self-spawned target runs its turn in-process (like `session-send`); a far one
;; flushes the deliver to the wire.
;; Annotate this session for the live trace: the application states
;; which partner it carries (a chat nick), a claim about naming
;; carried beside the protocol facts. Fire-and-forget like every
;; trace emit.
(define (session-annotate! c #:label label)
  (define m (session-host c))
  (call-with-host
   m
   (lambda ()
     (guard-open 'session-annotate! c)
     (trace-annotate-session! m (session-ptr c) label))))

(define (session-tell c target verb . args)
  (guard-open 'session-tell c)
  (dispatch-tell c target verb args))

;; Drive inbound frames into the host until the connection closes: hosted
;; actors run, far vows settle, and the host's actions execute, all inside the
;; pump. When the wire is gone the pump has already broken every far vow still
;; awaiting a reply (with the partner's retained abort diagnostic when one
;; arrived), the same disconnect guarantee the Deno and Python connections give.
;; A mid-serve failure (a feed refusal, a partner protocol violation) must close
;; the transport before the error escapes: otherwise the partner's blocking
;; `session-send` parks forever on a half-open TCP socket. The Python serve
;; loop's `finally` closes for the same reason. A break is not a failure: the
;; blocking read consumed nothing, so the interrupted serve escapes as the
;; break, the session stays live, and a later `session-serve` resumes it.
(define (session-serve c)
  (refuse-wait-in-turn 'session-serve)
  ;; A loop-backed session's inbound is held until its embedder serves; the
  ;; hook announces readiness (a no-op for byte-fed connections).
  ((unbox (async-connection-serve-hook (session-async c))))
  (set-box! (async-connection-serve-hook (session-async c)) void)
  (drain-gc! c)
  ;; A break is the operator interrupting this serving thread, not the wire
  ;; failing: it escapes as itself and the session stays live for a later
  ;; serve, as the vat's convert-to-broken handlers already promise.
  (with-handlers ([(lambda (raised) (not (exn:break? raised)))
                   (lambda (e)
                     (record-session-wire-failure! c e)
                     (retire-session-wire-failure! c)
                     (raise-session-wire-failure! c))])
    (pump-until c
                (lambda () (and (session-closed? c) 'closed))
                'session-serve)
    (raise-session-terminal-failure! c)
    (void)))

;; ── Host-level select-or-dial capability lookup (ADR-0007) ───────────────────
;; Mint a vow that belongs to the Host alone, drain what the mint queued in the
;; same locked half, and wait for the capability it settles to. `mint!` answers
;; `(values rc id)`.
(define (fetch-host-capability m who subject connector mint!)
  (refuse-wait-in-turn who)
  (when (unbox (host-released? m)) (raise-glowcap who ERR-CLOSED "host released"))
  (when (and connector (not (byte-connector? connector)))
    (raise-argument-error who "byte-connector?" connector))
  (define v #f)
  (dynamic-wind
    void
    (lambda ()
      (with-host-drain m
        (lambda ()
          (define-values (rc id) (mint!))
          (check/host rc)
          (when connector (host-register-connector! m connector))
          (set! v (adopt-minted-vow! m #f id #f #f))
          (drain-host-actions! m)))
      (let loop ()
        (run-orphaned-fires! m)
        (define gen (host-progress-evt m))
        (define s (session-vow-state v))
        (cond
          [(eq? s 'pending) (park who gen) (loop)]
          [(eq? (car s) 'ok) (void)]
          [else (raise-broken who subject (cdr s))])))
    (lambda () (when v (release-vow-from-host! m v))))
  (classify-vow-capability! v who subject))

;; The Host selects an open session, joins a matching staged dial, or queues
;; a dial. An unmatched handshake or competing route plan reports would-block
;; before allocating a vow. The blocking wait is host-scoped: the vow
;; belongs to no session (its row's home is #f, and no session's teardown
;; sweeps it), the mint's drain runs a staged dial in this thread, the
;; dialed exporter serves itself on its own thread (`run-dial!`), and this
;; thread parks on host progress until the settle lands. The dial executor's
;; failure handler breaks the vow, so the wait always ends. Every binding's
;; `glowcap_host_enliven` contract: the full sturdyref verifies before wire
;; traffic, and a session-scoped repeat rides `session-enliven`'s cache.
(define (host-enliven m sturdyref
                      #:captp-version [captp-version #f]
                      #:connector [connector #f])
  (define version-id (and captp-version (captp-version-id captp-version)))
  (define sturdyref-bytes (string->bytes/utf-8 sturdyref))
  (fetch-host-capability m 'host-enliven "enliven" connector
    (lambda ()
      (if captp-version
          (glowcap_host_enliven_for_version
           (host-ptr m) version-id
           (pin-immobile sturdyref-bytes) (bytes-length sturdyref-bytes))
          (glowcap_host_enliven
           (host-ptr m) (pin-immobile sturdyref-bytes)
           (bytes-length sturdyref-bytes))))))

;; Fetch a named publication at a typed locator. The Host's configured profile
;; owns version, codec, route admission, and physical dial selection.
(define (host-fetch-at m locator name #:connector [connector #f])
  (define name-bytes (string->bytes/utf-8 name))
  (fetch-host-capability m 'host-fetch-at "fetch" connector
    (lambda ()
      (call-with-locator-view
       locator
       (lambda (view)
         (glowcap_host_fetch_at
          (host-ptr m) view (pin-immobile name-bytes) (bytes-length name-bytes)))))))

;; ── Off-turn settlement: the resolver pair ────────────────────────────────────
;; A behavior atomically defers with `host-defer-turn`, parks the resolver for
;; whatever completes the work, and returns; the completion settles it later with
;; `resolver-fulfill!` / `resolver-break!` as its own top-level event. One
;; settle per resolver (a second refuses). Values may contain capabilities
;; held by this Host, just as an immediate behavior reply may.

(struct resolver (host id))

;; Atomically defer the current turn and return its settle authority.
(define (host-defer-turn m)
  (define t (current-turn))
  (unless t
    (error 'host-defer-turn "a turn verb: call it inside a behavior"))
  (unless (eq? (turn-context-host t) m)
    (error 'host-defer-turn "the turn belongs to another host"))
  (call-with-host m
    (lambda ()
      (define-values (rc resolver-id) (glowcap_host_turn_defer (turn-context-turn t)))
      (check/host rc)
      (resolver m resolver-id))))

;; Calls retain one-shot settlement custody; tells create no resolver.
(define (host-defer-turn-if-answer m)
  (define t (current-turn))
  (unless (and t (eq? (turn-context-host t) m))
    (error 'host-defer-turn-if-answer "call it inside a behavior of this host"))
  (call-with-host m
    (lambda ()
      (define-values (rc resolver-id) (glowcap_host_turn_defer_if_answer (turn-context-turn t)))
      (check/host rc)
      (and (not (zero? resolver-id)) (resolver m resolver-id)))))

;; Settle the deferred answer with a value, including held capabilities.
(define (resolver-fulfill! r value)
  (define m (resolver-host r))
  (with-host-drain m
    (lambda ()
      (define keep (box '()))
      (define-values (aptr acnt) (args->c (list value) keep))
      (void acnt)
      ;; args->c hands back a raw block; the generated signature wants the
      ;; tagged single-struct pointer.
      (check/host (glowcap_host_resolver_fulfill_value
                   (host-ptr m) (resolver-id r)
                   (cast aptr _pointer _GlowcapArgument-pointer)))
      ;; Buffers nested inside `aptr` are reachable only through `keep`, whose
      ;; raw addresses the collector cannot see; keep them live past the call.
      (void/reference-sink keep)
      (drain-host-actions! m))))

;; Settle the deferred answer broken with the worker's own words.
(define (resolver-break! r reason)
  (define m (resolver-host r))
  (with-host-drain m
    (lambda ()
      (define rb (string->bytes/utf-8 reason))
      (check/host (glowcap_host_resolver_break (host-ptr m) (resolver-id r)
                                               (pin-immobile rb) (bytes-length rb)))
      (drain-host-actions! m))))

;; Relinquish deferred work; prior settlement or session retirement is complete
;; cleanup. Strict manual settlement remains resolver-fulfill! / resolver-break!.
(define (resolver-abandon! r reason)
  (define m (resolver-host r))
  (with-host-drain m
    (lambda ()
      (define rb (string->bytes/utf-8 reason))
      (check/host (glowcap_host_resolver_abandon (host-ptr m) (resolver-id r)
                                               (pin-immobile rb) (bytes-length rb)))
      (drain-host-actions! m))))
