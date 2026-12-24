#lang racket/base
;; Internal: the byte-fed embedder pump choreography over the host
;; (libglowcap_host, ADR-0011).
;;
;; Owns the connection byte path the embedder contract leaves to the binding:
;; read raw bytes off the transport, hand them to the
;; core's stream delimiter (`glowcap_host_session_feed_bytes`, which owns framing),
;; the writer pass that writes what `take_outbound` drains, the feed-refusal
;; path (`last_abort` / abort), and the EOF teardown that `transport_closed`
;; reports to the core. Reading and writing are separate threads: the core
;; bounds each session's outbound queue and refuses input past its high-water
;; mark, so the reader needs no second bound of its own.
;; The CapTP surface stays in the `private/session` module family; the host
;; action switch (`drain-host-actions!`) lives in `private/action.rkt`. This
;; module is required by that family; the public barrel reaches pump only
;; through session verbs / test plumbing.

(require ffi/unsafe
         racket/lazy-require
         racket/string
         "constants.rkt"
         "ffi-ocapn.rkt"
         "ffi-host.rkt"
         "ffi-shared.rkt"
         "errors.rkt"
         "atomic.rkt"
         "value.rkt"
         "async.rkt"
         "pending-writes.rkt"
         "host/state.rkt"
         "vat.rkt"
         "session/state.rkt"
         "session/outbound.rkt"
         "callback.rkt"
         "kept-thread.rkt")

;; `session/state.rkt` owns the `session` type; this module owns the shared
;; lock-drain choreography (`with-host-drain` / `drain-host!` / …), and action
;; owns the drain switch.
;; Lazy-require breaks the session ↔ pump, action ↔ pump, and gc ↔ pump cycles:
;; session and action eagerly require this module for the byte path / FLUSH arm.
(lazy-require
 ["session.rkt"
  (abandon-session!)]
 ["action.rkt"
  (drain-host-actions!)]
 ["gc.rkt"
  (drain-host-gc!)]
 ["trampoline.rkt"
  (inside-turn?)])

(provide drain-effects
         drain-effects-fires
         drain-effects-resume
         drain-effects-popped?
         drain-effects?
         drain-effects-productive?
         no-drain-effects
         current-defer-drain-effects
         without-deferred-drain-effects
         with-host-drain
         with-session-drain
         drain-host!
         run-drain-effects!
         run-drain-effects+bump!
         current-deliver-owner
         HANDSHAKE-TIMEOUT-MS
         pending-writes-clear!
         await-session-written!
         feed-bytes!
         capture-feed-refusal
         raise-feed-refusal
         handle-session-eof!
         pump-read-once!
         pump-until
         host-wait-until
         current-pump-deadline
         session-last-abort
         break-far-vows-bytes!
         transport-closed-bytes!)

;; The Session or Host whose FFI progress call is running. Hosted callbacks
;; fire synchronously inside that call; the turn itself then identifies the
;; exact ingress Session.
(define current-deliver-owner (make-parameter #f))

;; What one locked drain hands back to run once the host lock releases: the
;; deferred fires (settled vows' listeners, dial executors, the close commit
;; of a session whose writer already exited). Everything here must run post-lock: a dial is a
;; connect syscall plus a whole keyed handshake, and a listener is application
;; code that may pump. When the feed runs under the reader gate,
;; `current-defer-drain-effects` parks this record until the gate releases.
;; Socket writes are never here: each session's writer thread owns them.
;; `failure` is what the drain raises: a callback failure it latched, or its
;; own refusal. The effects beside it are already committed, so
;; `run-drain-effects!` runs them first and raises it last.
(struct drain-effects (fires resume popped? failure))
(define no-drain-effects (drain-effects '() #f #f #f))

;; A drain pass advanced state exactly when it popped at least one action or,
;; on a loop-backed host, ran a driver step that observed work or a callback;
;; `popped?` records that at the drain, because an action can retire state (an
;; unwrapped session's release, for one) while leaving no fire behind. The
;; close drivers and the loop-backed idle drain bump host progress only for
;; such a pass: an idle pass stays silent, which keeps two threads parked on
;; the progress event from waking each other in an endless idle exchange.
(define (drain-effects-productive? fx)
  (or (drain-effects-popped? fx)
      (pair? (drain-effects-fires fx))
      (and (drain-effects-resume fx) #t)))

;; When non-#f, a box of `drain-effects`. `with-host-drain` parks writes and
;; fires into it instead of running them, and does not bump progress. The
;; reader that set the parameter runs them after releasing the gate. Lives
;; here (not session) so `parameterize` sees a real parameter; lazy-require
;; would wrap it as a procedure.
(define current-defer-drain-effects
  (make-parameter
   #f
   (lambda (sink)
     ;; The post-commit handoff must be a plain storage write, never an
     ;; impersonator callback or an immutable-box refusal.
     (unless (or (not sink)
                 (and (box? sink) (not (immutable? sink))
                      (not (impersonator? sink)) (drain-effects? (unbox sink))))
       (raise-argument-error 'current-defer-drain-effects
                             "#f or a plain mutable box containing drain-effects" sink))
     sink)))

;; Racket threads inherit parameter values. Workers whose lifetime escapes the
;; reader transaction must start with no inherited effects sink, or a later
;; host drain can append writes to a reader box that has already been consumed.
;; A kept thread always escapes it.
(kept-thread-starts-with! current-defer-drain-effects #f)
(define (without-deferred-drain-effects thunk)
  (parameterize ([current-defer-drain-effects #f])
    (thunk)))

;; Wait until the writer has finished pass `covering`, within the pump's
;; deadline when one is set. A writer that exited first retired the session,
;; so its frames never leave: raise that cause.
(define (await-session-written! c covering who)
  (let loop ()
    (define evt (pump-wake-evt (session-host c)))
    (case (outbound-written-state (session-outbound c) covering)
      [(written) (void)]
      [(exited)
       (raise-session-wire-failure! c)
       (raise-glowcap who ERR-CLOSED "the connection closed before its queued frames were written")]
      [else
       (when (pump-deadline-passed?)
         (raise-glowcap who ERR-TIMEOUT "the partner did not read the queued frames before the deadline"))
       (sync evt)
       (loop)])))

;; Run the post-lock half of a drain: fire deferred dials / settles / closes.
(define (run-drain-effects! m fx)
  (let loop ([current fx] [earlier #f])
    (for ([fire (in-list (drain-effects-fires current))])
      (with-handlers ([converts-to-broken?
                       (lambda (error)
                         (record-host-runtime-failure! m error)
                         (void))])
        (fire)))
    (define failure (first-drain-failure earlier (drain-effects-failure current)))
    (cond
      [(drain-effects-resume current)
       ;; An FFI yield is an explicit scheduler boundary. Run its continuation
       ;; in a nested Racket thread: the caller still joins the complete drain,
       ;; while progress does not depend on an elapsed-time sleep or immediate
       ;; re-entry into the FFI callback's scheduler turn.
       (loop (call-in-nested-thread (drain-effects-resume current)) failure)]
      [failure (raise failure)])))

;; Two drain passes may each raise. The earlier failure is the one raised, and
;; it carries the later one as its secondary.
(define (first-drain-failure earlier later)
  (if (and earlier later) (retain-cleanup-failure earlier later) (or earlier later)))

;; Run a drain's effects, then wake every parked pump. The drain already
;; committed the state a parked pump spins on (settles, closes), so the bump
;; runs even when an effect raises or a break interrupts them: a skipped bump
;; strands that waiter, and a spare one is harmless. `idle-silent?` skips the
;; bump for a pass that was not `drain-effects-productive?`, so parked drivers
;; cannot wake each other in an endless idle exchange. Only a caller whose
;; locked half commits nothing outside its effects record may set it.
(define (run-drain-effects+bump! m fx #:idle-silent? [idle-silent? #f])
  (dynamic-wind
   void
   (lambda () (run-drain-effects! m fx))
   (lambda ()
     (unless (and idle-silent? (not (drain-effects-productive? fx)))
       (host-bump-progress! m)))))

;; Merge two drain-effects records in FIFO order (earlier first). Used when a
;; reader-held feed nests further locked drains under the same deferral box.
(define (merge-drain-effects a b)
  (drain-effects
   (append (drain-effects-fires a) (drain-effects-fires b))
   (cond
     [(and (drain-effects-resume a) (drain-effects-resume b))
      (lambda ()
        (merge-drain-effects
         ((drain-effects-resume a))
         ((drain-effects-resume b))))]
     [(drain-effects-resume a)]
     [(drain-effects-resume b)]
     [else #f])
   (or (drain-effects-popped? a) (drain-effects-popped? b))
   (first-drain-failure (drain-effects-failure a) (drain-effects-failure b))))

;; The one drain choreography every host-driving path shares: run `thunk`
;; under the host lock. It returns the locked drain's `drain-effects` (most
;; sites end in `drain-host-actions!`; some substitute `no-drain-effects` or a
;; merged record) plus any extra values. It then runs those effects (socket
;; writes, listener fires) after the lock releases, wakes every parked pump,
;; and hands the extra values back to the caller. Under
;; `current-defer-drain-effects`, only the merge happens here; the reader
;; after-thunk owns effects + bump. `idle-silent?` skips the bump for a pass
;; that was not `drain-effects-productive?`; only a caller whose thunk commits
;; nothing outside its effects record may set it.
(define (with-host-drain m thunk #:allow-released? [allow-released? #f]
                         #:idle-silent? [idle-silent? #f])
  (call-with-values
   (lambda ()
     ((if allow-released? call-with-host/terminal call-with-host) m thunk))
   (lambda (fx . rest)
     (cond
       [(current-defer-drain-effects)
        => (lambda (box)
             (set-box! box (merge-drain-effects (unbox box) fx))
             (apply values rest))]
       [else
        (run-drain-effects+bump! m fx #:idle-silent? idle-silent?)
        (apply values rest)]))))

;; The session-effect drain teardown paths share: unless `c` is already
;; released (its handle must see no further host verb), run `thunk` and drain
;; what it queued, all inside one `with-host-drain`.
(define (with-session-drain c thunk)
  (define m (session-host c))
  (with-host-drain m
    (lambda ()
      (cond
        [(session-released? c) no-drain-effects]
        [else
         (thunk)
         (drain-host-actions! m)]))))

;; Drain actions under the lock, write the flushed connections after it
;; releases, and wake every parked pump. A no-op inside a hosted turn: the
;; host refuses the driving verbs there, and everything the turn enqueued
;; flushes when the enclosing feed unwinds into this same drain.
;;
;; Every pump runs this before each wait, and a loop-backed host's park thread
;; runs it on each wake, so an unconditional bump here would have each of them
;; wake the other forever while a session sits idle. A loop-backed pass that
;; released nothing, whose steps observed no work, and inside which no
;; callback ran therefore stays silent: it changed no state a waiter can see.
;; The byte-fed drain reports no such signal, so its pass always bumps.
(define (drain-host! m)
  (unless (inside-turn?)
    (define released? (positive? (host-pending-release-count m)))
    (host-drain-parked-releases! m)
    (drain-host-gc! m)
    (with-host-drain m (lambda () (drain-host-actions! m))
                     #:idle-silent? (and (host-loop-of m) (not released?) #t))))

;; ── The bounded wait ──────────────────────────────────────────────────────────
;; How long a partner has to finish the keyed handshake once its byte channel
;; is open. The value itself is the C ABI's (`GLOWCAP_HANDSHAKE_TIMEOUT_MS`),
;; arriving through `constants.rkt`, so the four bindings promise one number
;; rather than four. Something finite is the point: an unbounded CapTP wait is
;; a hang rather than a slow success.

;; The absolute `current-inexact-milliseconds` a bounded pump must not outlive,
;; or #f for an unbounded one. A partner that connects and then says nothing
;; never fails, so no error path ends that wait. Only a deadline does, and it
;; has to reach the blocked reader as an event, not a poll. `pump-wake-evt`
;; folds the deadline into the wake event every transport's `read-some!`
;; already waits on beside its own bytes, so a silent stream still wakes;
;; `pump-until` then raises. Same parameter-lives-in-pump rule as above.
(define current-pump-deadline (make-parameter #f))
;; A deadline bounds its caller's wait, never a thread that outlives the call.
(kept-thread-starts-with! current-pump-deadline #f)

;; `alarm-evt` stays ready once it fires, so a passed deadline costs at most
;; one extra loop before the raise rather than spinning.
(define (pump-wake-evt m)
  (define gen (host-progress-evt m))
  (define deadline (current-pump-deadline))
  (if deadline (choice-evt gen (alarm-evt deadline)) gen))

(define (pump-deadline-passed?)
  (define deadline (current-pump-deadline))
  (and deadline (>= (current-inexact-milliseconds) deadline) #t))

;; The typed cause of this CapTP session's most recent local dispatch failure, or
;; #f. It is the host counterpart of the Zig `Peer.lastAbort`, read through the
;; shared `GlowcapLastAbort` layout. Feed-refusal owns the reader; Session
;; re-exports the name for tests and plumbing.
(define (session-last-abort c)
  (call-with-host
   (session-host c)
   (lambda ()
     (guard-open 'session-last-abort c)
     (define out (make-GlowcapLastAbort 0 0 #f 0 #f 0 #f 0 #f 0 #f 0 0))
     (define rc (glowcap_host_session_last_abort (session-ptr c) out))
     (cond
       [(= rc WOULD-BLOCK) #f]
       [else (check/host rc) (abort-info<-c out)]))))

;; Host FFI for breaking far vows parked on `c`. Caller owns the
;; `with-session-drain` window so queued completions drain in order.
(define (break-far-vows-bytes! c bs)
  (check/host (glowcap_host_session_break_far_vows
               (session-ptr c) (pin-immobile bs) (bytes-length bs))))

;; Host FFI for reporting that `c` lost its transport. Caller owns the
;; `with-session-drain` window so terminal FAIL completions drain in order.
(define (transport-closed-bytes! c bs)
  (check/host (glowcap_host_session_transport_closed
               (session-ptr c) (pin-immobile bs) (bytes-length bs))))

;; Feed freshly read bytes into the host through the core's stream delimiter
;; (`glowcap_host_session_feed_bytes`): the session's codec splits each
;; complete frame off the front (both codecs, both frame shapes, the frame
;; cap enforced during the scan) and dispatches it (behavior and settle
;; callbacks fire inside), then the actions the dispatch queued drain. The
;; library owns the unconsumed tail (a partial frame straddling two reads
;; stays buffered in the session), so one call moves the whole read. The serve
;; loop resumes any retained tail through `resume-feed!`. On a refused
;; stream the peer has already projected a typed op:abort; write it so the
;; partner hears why, then raise the typed failure carrying the
;; connection's `abort-info`. The FFI pin (`pin-immobile`) is a named Racket
;; collector cost on every feed.
(define (feed-bytes! c got)
  (define m (session-host c))
  (let loop ()
    ;; The refusal is captured under the lock: it parks the abort on the FIFO
    ;; and marks `c` touched so `run-drain-effects!` writes it under the
    ;; reader that runs after the gate clears; outside the reader it runs
    ;; before this returns. Then raise.
    (define result
      (with-host-drain m
        (lambda ()
          ;; Release and feed serialize on this same host lock. The guard must
          ;; live here, not before lock acquisition, or close can free the
          ;; FFI handle while this thread is waiting to feed it.
          (guard-retained 'session-serve c)
          (define input-was-closed? (input-already-closed? c))
          (define buf (pin-immobile got))
          (define-values (callback-failure rc)
            (call-latching-callbacks
             (lambda ()
               (parameterize ([current-deliver-owner c])
                 (define rc (glowcap_host_session_feed_bytes (session-ptr c) buf (bytes-length got)))
                 ;; The Host took these bytes unless it refused them for room.
                 (unless (= rc WOULD-BLOCK)
                   (box-cas-strong! (async-connection-unfed (session-async c)) got #f))
                 rc))))
          (host-drain-parked-releases! m)
          (when callback-failure (raise callback-failure))
          (cond
            [(or (= rc OK) (and (= rc ERR-CLOSED) input-was-closed?))
             (values (drain-host-actions! m) 'done)]
            [(= rc WOULD-BLOCK)
             (values (drain-host-actions! m) (cons 'retry (outbound-request! (session-outbound c))))]
            [else
             (define captured (capture-feed-refusal c rc))
             ;; The writer takes the projected abort through the same pass as
             ;; any FLUSH. Refusal is a flush, not a private exit.
             (values (drain-effects '() #f #t #f) (cons captured (outbound-request! (session-outbound c))))]))))
    (feed-outcome! c result loop)))

;; Resume input the Host retained: frames held behind the handshake open, or
;; input held while the session sat at its outbound high-water mark (a
;; would-block waits for outbound room and retries). Packet-framed sessions
;; have no hidden tail.
(define (resume-feed! c)
  (define m (session-host c))
  (let loop ()
    (define result
      (with-host-drain m
        (lambda ()
          (guard-retained 'session-serve c)
          (define input-was-closed? (input-already-closed? c))
          (define-values (callback-failure rc)
            (call-latching-callbacks
             (lambda ()
               (parameterize ([current-deliver-owner c])
                 (glowcap_host_session_resume_feed (session-ptr c))))))
          (host-drain-parked-releases! m)
          (when callback-failure (raise callback-failure))
          (cond
            [(or (= rc OK) (and (= rc ERR-CLOSED) input-was-closed?))
             (values (drain-host-actions! m) 'done)]
            [(= rc WOULD-BLOCK)
             (values (drain-host-actions! m) (cons 'retry (outbound-request! (session-outbound c))))]
            [else
             (define captured (capture-feed-refusal c rc))
             (values (drain-effects '() #f #t #f) (cons captured (outbound-request! (session-outbound c))))]))))
    (feed-outcome! c result loop)))

;; Observe the core before dispatch while holding its Host lock. FINISH
;; still admits input and its new failures must not become clean cancellation.
;; The call-scoped u32 projection is named in the memory ledger.
(define (input-already-closed? c)
  (and (session-closing? c)
       (let-values ([(rc state) (glowcap_host_session_lifecycle_state (session-ptr c))])
         (unless (or (= rc OK) (= rc ERR-TIMEOUT)) (check/host rc))
         (or (lifecycle-closed? state) (= state LIFECYCLE-TERMINATING)))))

;; Act on one feed's outcome outside the host lock. A refused input waits
;; until the core drains its outbound queue below the high-water mark, so the
;; writer must take those frames before the same bytes feed again. A refusal
;; is reported once its abort is written, because the serve loop retires the
;; transport next. `again` repeats the feed.
(define (feed-outcome! c result again)
  (cond
    [(eq? result 'done) (void)]
    [(eq? (car result) 'retry)
     (await-session-written! c (cdr result) 'session-serve)
     (again)]
    [else
     ;; tolerant: the refusal stays the reported cause; a lost abort only
     ;; costs the partner its diagnostic.
     (with-handlers ([exn:fail? void])
       (await-session-written! c (cdr result) 'session-serve))
     (raise-feed-refusal (car result))]))

;; The feed refusal choreography, split around the host lock. Under the lock
;; (`capture-feed-refusal`): read the typed cause before another verb can
;; clobber the last-error slot. The feed then wakes the writer, which takes the
;; projected op:abort with every frame queued before it, and `feed-outcome!`
;; raises once that pass is written. `raise-feed-refusal` only raises and
;; never writes.
(define (capture-feed-refusal c rc)
  (define msg (host-last-error))
  (define cause (host-last-error-cause))
  (define abort #f)
  (define diagnostics '())
  (with-handlers ([raised-failure?
                   (lambda (error)
                     (set! diagnostics (cons error diagnostics)))])
    (set! abort (session-last-abort c)))
  (define base
    (if msg (format "glowcap error ~a: ~a" rc msg) (format "glowcap error ~a" rc)))
  (define detail
    (if (null? diagnostics)
        base
        (format "~a [while projecting refusal: ~a]"
                base
                (string-join
                 (map (lambda (diagnostic)
                        (if (exn? diagnostic)
                            (exn-message diagnostic)
                            (format "~a" diagnostic)))
                      (reverse diagnostics))
                 "; "))))
  (define failure
    (make-glowcap-error rc (if abort
         (format "~a [~a~a: ~a]" detail (abort-info-domain abort)
                 (if (abort-info-kind abort) (format " ~a" (abort-info-kind abort)) "")
                 (abort-info-message abort))
         detail)
      #:abort abort
      #:cause cause))
  (record-session-wire-failure! c failure)
  failure)

(define (raise-feed-refusal refusal)
  (raise refusal))

;; The transport reported end of stream: break every far vow still parked here
;; (their resolutions can never arrive, with the partner's retained abort
;; diagnostic when one was received), classify those settles as closure, and
;; wake every parked pump.
(define (handle-session-eof! c)
  (define ac (session-async c))
  (unless (unbox (async-connection-closed? ac))
    (set-box! (session-transport-lost? c) #t)
    (set-box! (async-connection-closed? ac) #t)
    ;; The core classifies the terminal FAIL completions; this window only
    ;; preserves their drain order.
    (with-handlers ([raised-failure?
                     (lambda (error)
                       (record-session-wire-failure! c error)
                       (void))])
      (with-session-drain c
        (lambda ()
          (transport-closed-bytes! c #"connection closed"))))
    ;; EOF is terminal ownership, not only a promise notification. Retire the
    ;; FFI session so the Host's strong session registry cannot retain one
    ;; dead row per disconnected partner.
    (close-session-transport! c)
    (with-handlers ([raised-failure?
                     (lambda (error)
                       (record-session-wire-failure! c error)
                       (void))])
      (abandon-session! c)))
  (raise-session-wire-failure! c))

;; One reader step. The first step on an open session resumes the frames the
;; Host held behind the handshake hello and returns without
;; waiting, so the resume's deferred effects run before any park. Every later
;; step waits on the transport and `wake`, the wake event the caller
;; snapshotted before it last checked its predicate. 'woke means another
;; thread moved the host or the deadline passed, so the caller re-checks.
;;
;; The snapshot must predate that check: a settle landing between the check
;; and a later snapshot advances the generation the read would wait on, and a
;; loop-backed transport, whose read is that wait alone, then sleeps through
;; the answer it is waiting for. Under the reader, feed parks drain effects (no
;; bump); after effects run and the gate clears, `pump-until` bumps once.
(define (pump-read-once! c wake)
  (define ac (session-async c))
  (cond
    [(and (session-open? c) (not (unbox (async-connection-tail-resumed? ac))))
     (set-box! (async-connection-tail-resumed? ac) #t)
     (resume-feed! c)]
    [else
     (define unfed (async-connection-unfed ac))
     (define breakable? (break-enabled))
     ;; Input leaves the transport with breaks off and lands in the session's
     ;; slot, so a break after the read leaves it for the next reader. A feed
     ;; the Host refused for room leaves it there too.
     (define got
       (or (unbox unfed)
           (with-handlers ([(lambda (raised) (not (exn:break? raised)))
                            (lambda (error)
                              ;; A read interrupted by this Session's own close
                              ;; is merely its wakeup. Every other transport
                              ;; exception is the exact terminal cause. A break
                              ;; is neither: it lands only at the read's wait,
                              ;; which took nothing, and the session stays live.
                              (if (session-closing? c)
                                  'woke
                                  (begin
                                    (set-box! (session-transport-lost? c) #t)
                                    (record-session-wire-failure! c error)
                                    (cons 'failed error))))])
             (parameterize-break #f
               (define taken
                 (parameterize ([current-read-breakable? breakable?])
                   ((async-transport-read-some! (async-connection-transport ac)) wake)))
               (when (bytes? taken) (set-box! unfed taken))
               taken))))
     (cond
       [(eq? got 'woke) (void)]
       [(eof-object? got) (handle-session-eof! c)]
       [(and (pair? got) (eq? (car got) 'failed))
        (handle-session-eof! c)
        (raise-session-wire-failure! c)]
       [else (feed-bytes! c got)])]))

;; Drive the connection until `done` returns non-#f, returning that value.
;; Exactly one thread reads the transport at a time (the reader gate); every
;; other pump on this host parks on the wake event and re-checks. The
;; closed check runs after `done`, so a predicate satisfied by the closure
;; itself (a vow broken by the disconnect, `session-serve`'s own exit) wins over
;; the typed ERR-CLOSED refusal; the deadline is checked last of the three, so
;; a partner that both hung up and overran is reported as the closure it is.
;;
;; Reader contract: under the gate, lock+feed may only queue `drain-effects`.
;; Clears the gate, then runs writes/fires, then bumps. A waiter never
;; sees a retired generation while the gate is still held, and a blocking
;; write never shares the reader window.
(define (pump-until c done who
                    #:closed-message [closed-message #f]
                    #:timeout-message [timeout-message #f])
  (define m (session-host c))
  (define ac (session-async c))
  ;; A loop-backed session's inbound is held until its embedder serves, and a
  ;; blocking verb pumping here is that announcement as much as session-serve
  ;; is: run the (idempotent) hook so the wait below can ever be answered.
  ((unbox (async-connection-serve-hook ac)))
  (set-box! (async-connection-serve-hook ac) void)
  (define (raise-closed)
    (raise-session-wire-failure! c)
    (raise-glowcap who ERR-CLOSED "~a" (or closed-message "connection closed")))
  (define (raise-timed-out)
    (raise-glowcap who ERR-TIMEOUT "~a" (or timeout-message "the wait timed out")))
  (define reader (async-connection-reader ac))
  ;; Read once if this thread wins the single-reader gate, and answer whether
  ;; it did. The CAS is the claim. Breaks are off from the claim to the exit
  ;; that clears it and on for the read between, so no break leaves the gate
  ;; held. A kill does. That reader may have taken input it never fed, so the
  ;; thread that finds its gate ends the session instead of reading on from
  ;; an unknown place in the stream.
  (define (read-as-reader? wake)
    (define breakable? (break-enabled))
    (define deferred (box no-drain-effects))
    (parameterize-break #f
      (define holder (unbox reader))
      (define orphaned?
        (and (thread? holder) (thread-dead? holder)
             (box-cas-strong! reader holder (current-thread))))
      (and (or orphaned? (box-cas-strong! reader #f (current-thread)))
           (dynamic-wind
            void
            (lambda ()
              (parameterize-break breakable?
                (parameterize ([current-defer-drain-effects deferred])
                  (cond
                    [orphaned?
                     (record-session-wire-failure!
                      c (make-glowcap-error
                         ERR-CLOSED
                         (format "~a: the thread reading this session was ended during a read" who)))
                     (handle-session-eof! c)]
                    [else (pump-read-once! c wake)])))
              #t)
            (lambda ()
              (set-box! reader #f)
              ;; The bump also advertises the reader gate cleared above.
              (run-drain-effects+bump! m (unbox deferred)))))))
  ;; Park until the Host makes progress or the reading thread is ended.
  (define (park wake)
    (define holder (unbox reader))
    (sync wake (if (thread? holder) (thread-dead-evt holder) never-evt)))
  ;; Each round snapshots the wake event before any check, so a settle or a
  ;; released reader gate after the checks still wakes the read or the park.
  (let loop ()
    (drain-host! m)
    (define wake (pump-wake-evt m))
    (cond
      [(done) => values]
      [(unbox (async-connection-closed? ac)) (raise-closed)]
      [(pump-deadline-passed?) (raise-timed-out)]
      [(read-as-reader? wake) (loop)]
      [else (park wake) (loop)])))

;; Wait for `done` with no session to read, returning its value: a Host actor's
;; answer settles in a drain this thread or another runs, so each round drains
;; the Host and then parks on its progress event. The deadline from
;; `current-pump-deadline` bounds the wait as it bounds `pump-until`. The wake
;; event is snapshotted before `done` is checked, so a settle between the two
;; still wakes the park.
(define (host-wait-until m done who #:timeout-message [timeout-message #f])
  (let loop ()
    (drain-host! m)
    (define gen (pump-wake-evt m))
    (cond
      [(done) => values]
      [(pump-deadline-passed?)
       (raise-glowcap who ERR-TIMEOUT "~a" (or timeout-message "the wait timed out"))]
      [else (sync gen) (loop)])))
