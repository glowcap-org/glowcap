#lang racket/base
;; Internal: the byte-fed embedder pump choreography over the host
;; (libglowcap_host, ADR-0011).
;;
;; Owns the connection byte path the embedder contract leaves to the binding:
;; read raw bytes off the transport, hand them to the
;; core's stream delimiter (`glowcap_host_session_feed_bytes`, which owns framing),
;; the writer pass that writes what `take_outbound` drains, and the end of
;; the partner's stream once this side's output is written. What the core says of a
;; refused feed or a lost transport is read in `session/verdict.rkt`. Reading and
;; writing are separate threads: the core bounds each session's outbound queue and
;; refuses input past its high-water mark, so the reader needs no second bound of its
;; own.
;; The CapTP surface stays in the `private/session` module family; the host
;; action switch (`drain-host-actions!`) lives in `private/action.rkt`. This
;; module is required by that family; the public barrel reaches pump only
;; through session verbs / test plumbing.

(require ffi/unsafe/atomic
         "late.rkt"
         "constants.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "atomic.rkt"
         "async.rkt"
         "host/state.rkt"
         (only-in "host/owed-fires.rkt" call-with-drain-claim)
         "claim.rkt"
         "drain-effects.rkt"
         "session/state.rkt"
         "session/verdict.rkt"
         "session/outbound.rkt"
         "session/transport-end.rkt"
         "callback.rkt"
         "kept-thread.rkt"
         (only-in "turn.rkt" inside-turn? park refuse-wait-in-turn))

;; `session/state.rkt` owns the `session` type; this module owns the shared
;; lock-drain choreography (`with-host-drain` / `drain-host!` / …), and action
;; owns the drain switch.
;; `late-require` breaks the session ↔ pump, action ↔ pump, and gc ↔ pump cycles:
;; session and action eagerly require this module for the byte path / FLUSH arm.
(late-require
 ["session.rkt"
  (abandon-session!)]
 ["action.rkt"
  (drain-host-actions! retry-later!)]
 ["gc.rkt"
  (drain-host-gc! host-gc-pending?)])

(provide (all-from-out "drain-effects.rkt")
         with-session-drain
         drain-host!
         bound-session-end!
         session-terminated?
         HANDSHAKE-TIMEOUT-MS
         await-session-written!
         feed-bytes!
         handle-transport-loss!
         session-reader-died?
         session-reader-died-evt
         end-unread-session!
         end-failed-take!
         end-failed-write!
         pump-read-once!
         pump-until
         pump-wake-evt
         host-wait-until
         current-pump-deadline
         break-far-vows-bytes!)

;; Wait until the writer has finished pass `covering`. A writer that exited first
;; retired the session, so its frames never leave: raise that cause.
(define (await-session-written! c covering who)
  (define m (session-host c))
  (when (eq? (await-writer c covering who
                           (lambda () (run-orphaned-fires! m) (pump-wake-evt m #:drains-gc? #f)))
             'exited)
    (raise-session-wire-failure! c)
    (raise-glowcap who ERR-CLOSED "the connection closed before its queued frames were written")))

;; Wait, within the pump's deadline when one is set, until the writer has finished pass
;; `covering` or has exited, and return which. Each round runs `drive!` before it looks,
;; and `drive!` returns the event that wakes the next round.
(define (await-writer c covering who drive!)
  (let loop ()
    (define evt (drive!))
    (define state (outbound-written-state (session-outbound c) covering))
    (cond
      [(not (eq? state 'pending)) state]
      [(pump-deadline-passed?)
       (raise-glowcap who ERR-TIMEOUT
                      "the partner did not read the queued frames before the deadline")]
      [else (park who evt) (loop)])))

;; The session-effect drain teardown paths share: unless `c` or its Host is
;; already released (the handle must see no further host verb), run `thunk` and
;; drain what it queued, all inside one `with-host-drain`. A library call can commit
;; its work and still report a failure, so a `thunk` that raises has its actions
;; drained and their effects run or deferred before its failure is raised. A
;; failure of the drain itself is the Host's, which keeps it. A break is not a
;; failure and escapes at once.
(define (with-session-drain c thunk)
  (define m (session-host c))
  (define failure #f)
  (with-handlers ([raised-failure? (lambda (error) (record-host-runtime-failure! m error))])
    (with-host-drain m #:allow-released? #t
      (lambda ()
        (cond
          [(or (session-released? c) (unbox (host-released? m))) no-drain-effects]
          [else
           (with-handlers ([raised-failure? (lambda (error) (set! failure error))])
             (thunk))
           (drain-host-actions! m)]))))
  (when failure (raise failure)))

;; Drain actions under the lock, run their effects after it releases, and wake
;; every parked pump. A no-op inside a hosted turn: the
;; host refuses the driving verbs there, and everything the turn enqueued
;; flushes when the enclosing feed unwinds into this same drain.
;;
;; Every pump runs this before each wait, and a loop-backed host's park thread
;; runs it on each wake, so an unconditional bump here would have each of them
;; wake the other forever while the Host sits idle. A pass that took no action
;; and released nothing, whose steps observed no work, and inside which no
;; callback ran therefore stays silent: it changed no state a waiter can see.
;;
;; A released Host is refused as `refuse-released-early` describes.
(define (drain-host! m #:unless [ended? (lambda () #f)])
  (unless (inside-turn?)
    (let retire ()
      (when (positive? (host-pending-release-count m))
        (with-host-drain m #:allow-released? #t
          (lambda ()
            (host-drain-parked-releases! m)
            (if (unbox (host-released? m)) no-drain-effects (drain-host-actions! m))))
        (retire)))
    (drain-host-gc! m)
    (with-host-drain m #:allow-released? #t #:idle-silent? #t
      (lambda ()
        (refuse-released-early m ended?)
        (if (unbox (host-released? m)) no-drain-effects (drain-host-actions! m))))))

;; Refuse a released Host, unless `ended?` says that what the caller waits on has
;; ended. A Host close ends every session and then releases the Host, which can happen
;; before a caller waiting on one of those sessions looks again.
(define (refuse-released-early m ended?)
  (when (and (unbox (host-released? m)) (not (ended?)))
    (refuse-released-host m)))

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
(define (pump-wake-evt m #:unless [ended? (lambda () #f)] #:drains-gc? [drains-gc? #t])
  (define gen (host-progress-evt m #:allow-released? #t))
  (refuse-released-early m ended?)
  (define deadline (current-pump-deadline))
  ;; A finalizer may have signalled the previous generation during the drain.
  (cond [(and drains-gc? (host-gc-pending? m)) always-evt]
        [deadline (choice-evt gen (alarm-evt deadline))]
        [else gen]))

(define (pump-deadline-passed?)
  (define deadline (current-pump-deadline))
  (and deadline (>= (current-inexact-milliseconds) deadline) #t))

;; Host FFI for breaking far vows parked on `c`. Caller owns the
;; `with-session-drain` window so queued completions drain in order.
(define (break-far-vows-bytes! c bs)
  (check/host (glowcap_host_session_break_far_vows
               (session-ptr c) (pin-immobile bs) (bytes-length bs))))

;; The library's feed of one chunk and its resume of held input. A test replaces either
;; with one that is refused.
(define host-feed-bytes (box glowcap_host_session_feed_bytes))
(define host-resume-feed (box glowcap_host_session_resume_feed))

;; Feed freshly read bytes into the host through the core's stream delimiter
;; (`glowcap_host_session_feed_bytes`): the session's codec splits each
;; complete frame off the front (both codecs, both frame shapes, the frame
;; cap enforced during the scan) and dispatches it (behavior and settle
;; callbacks fire inside), then the actions the dispatch queued drain. The
;; library owns the unconsumed tail (a partial frame straddling two reads
;; stays buffered in the session), so one call moves the whole read. The serve
;; loop resumes any retained tail through `resume-feed!`. The FFI pin (`pin-immobile`)
;; is a named Racket collector cost on every feed.
(define (feed-bytes! c got)
  (define buf (pin-immobile got))
  (drive-feed! c
    (lambda () ((unbox host-feed-bytes) (session-ptr c) buf (bytes-length got)))
    (lambda () (box-cas-strong! (async-connection-unfed (session-async c)) got #f))))

;; Resume input the Host retained: frames held behind the handshake open, or
;; input held while the session sat at its outbound high-water mark. The session
;; counts as resumed only once the Host has taken those frames, so a reader ended
;; before that leaves the resume to the next one. Packet-framed sessions have no
;; hidden tail.
(define (resume-feed! c)
  (drive-feed! c
    (lambda () ((unbox host-resume-feed) (session-ptr c)))
    (lambda () (set-box! (async-connection-tail-resumed? (session-async c)) #t))))

;; Run `feed`, one library call that gives the session input, and drain what it
;; queued in the same locked half, whatever the call answers. `spend!` runs there unless
;; the Host still wants the same input. For lack of room it waits for the writer, and for
;; lack of memory it waits for the Host's retry timer. A session that has closed takes no
;; input, and its caller reads how it ended. A callback's failure is raised once that work
;; has run.
(define (drive-feed! c feed spend!)
  (define m (session-host c))
  (define (try-feed!)
    (with-host-drain m #:allow-released? #t
      (lambda ()
        ;; Release and feed serialize on this same host lock, so the session is looked
        ;; at here. A close on another thread can free the handle while this one waits
        ;; for the lock, or for the room to feed again.
        (if (or (session-closed? c) (unbox (host-released? m)))
            (values no-drain-effects 'done)
            (feed-once!)))))
  (define (feed-once!)
    (define-values (callback-failure rc)
      (call-latching-callbacks feed))
    ;; A callback that raised is why the call failed, unless the Host had no room.
    (define answer
      (if (and callback-failure (not (= rc WOULD-BLOCK))) 'taken (read-feed-answer! c rc)))
    (case answer
      [(no-room) (void)]
      [(no-memory) (set-box! (async-connection-refeed (session-async c)) (retry-later! m))]
      [else (spend!)])
    (host-drain-parked-releases! m)
    (define fx
      (merge-drain-effects (drain-effects '() #f #t callback-failure) (drain-host-actions! m)))
    (define (covering) (outbound-request! (session-outbound c)))
    (values fx
            (case answer
              [(no-room refused) (cons answer (covering))]
              [else 'done])))
  (let loop () (feed-outcome! c (try-feed!) loop)))

;; Whether the library has ended `c`, delivered its CLOSE or not. FINISH still admits
;; input, so it has not ended one that is finishing. The caller holds the Host lock. The
;; call-scoped u32 projection is named in the memory ledger.
(define (session-terminated? c)
  (define-values (rc phase) (glowcap_host_session_lifecycle_state (session-ptr c)))
  (unless (or (= rc OK) (= rc ERR-TIMEOUT)) (check/host rc))
  (or (lifecycle-closed? phase) (= phase LIFECYCLE-TERMINATING)))

;; Act on one feed's outcome outside the host lock. A refused input waits
;; until the core drains its outbound queue below the high-water mark, so the
;; writer must take those frames before the same bytes feed again. This thread
;; may be the only one driving the Host, so it keeps draining while it waits, and
;; calls held for room run although the partner is slow to read. The session can end
;; during that wait, and `again` then feeds nothing. A refusal
;; lets the transport go once what the Host queued is written, whichever verb was reading,
;; because the Host takes no more of the stream. The Host then names the session's failure,
;; which is raised here. It names none for input that came after the session ended, and
;; that input is dropped. `again` repeats the feed.
(define (feed-outcome! c result again)
  (cond
    [(eq? result 'done) (void)]
    [(eq? (car result) 'no-room)
     (define m (session-host c))
     (define (ended?) (session-closed? c))
     (void (await-writer c (cdr result) 'session-serve
                         (lambda ()
                           (drain-host! m #:unless ended?)
                           (pump-wake-evt m #:unless ended?))))
     (again)]
    [else
     ;; tolerant: the writer keeps the failure of a lost frame on the session.
     (with-handlers ([exn:fail? void])
       (await-session-written! c (cdr result) 'session-serve))
     ((lose-session-transport! c))
     (raise-session-wire-failure! c)]))

;; The transport is lost, and nothing more is written: break every far vow still parked
;; here (their resolutions can never arrive, with the partner's retained abort
;; diagnostic when one was received), classify those settles as closure, release the
;; session, and wake every parked pump. Then raise the session's failure if it has one.
(define (handle-transport-loss! c)
  (call-with-drain-claim (lambda () ((lose-session-transport! c))))
  (raise-session-wire-failure! c))

;; The partner ended its stream and may still read. Stop reading `c` and start the
;; thread that writes what the session still owes and then ends it. The thread is
;; kept, so nothing that happens to the reader reaches it, and a write parked on a
;; partner that does not read ends at the close deadline. The waiters of `c` wake
;; when the session has ended.
(define (end-read-session! c)
  (call-as-atomic
   (lambda ()
     (set-box! (session-read-ended? c) #t)
     (arm-session-close-deadline! c)
     (void (kept-thread (lambda () (finish-ended-read! c)))))))

;; End the session once its output is written or its transport has closed, which
;; the close deadline guarantees. The flush runs listeners, and one that blocks on
;; this session returns only when the session ends, so the flush has its own thread.
;; A listener can also end the thread it runs on. If that is the flush, this thread
;; ends the session without the rest of it. If it is this one, the report has already
;; queued the session's CLOSE, and the writer ends the session.
(define (finish-ended-read! c)
  (define flushing (kept-thread (lambda () (flush-ended-read! c))))
  (park 'session-end
        (thread-dead-evt flushing)
        (semaphore-peek-evt (close-wait-done (unbox (session-close-deadline c)))))
  (end-lost-session! c TRANSPORT-ENDED))

;; Drain the Host and wait for the writer until neither leaves the other anything,
;; then report the transport closed. The close deadline ends the session, and that ends
;; the flush.
(define (flush-ended-read! c)
  (define m (session-host c))
  (let loop ()
    (unless (session-released? c)
      (define wake (host-progress-evt m #:allow-released? #t))
      (drain-host! m #:unless (lambda () (session-released? c)))
      (unless (report-written-session-closed! c)
        (park 'session-end wake)
        (loop)))))

;; Report the transport closed if the Host and the writer are both done with what
;; `c` queued, and return whether the session has ended. One locked section drains
;; the Host, checks, and reports, so nothing is queued in between. While the Host's
;; drain is failing, the library may still hold actions for `c`.
(define (report-written-session-closed! c)
  (define m (session-host c))
  (with-host-drain m #:allow-released? #t #:idle-silent? #t
    (lambda ()
      (cond
        [(or (session-released? c) (unbox (host-released? m))) (values no-drain-effects #t)]
        [else
         (define fx (drain-host-actions! m))
         (cond
           [(or (drain-effects-resume fx)
                (unbox (host-drain-failing? m))
                (not (outbound-settled? (session-outbound c))))
            (values fx #f)]
           [else
            (report-transport-closed! c #:end TRANSPORT-ENDED)
            (values (merge-drain-effects fx (drain-host-actions! m)) #t)])]))))

;; Bound the end of a session that is over and waits only for a drain that fails, and
;; end it when that bound passes. A session whose end is already bounded has its own
;; thread for that. The caller is in an atomic section.
(define (bound-session-end! c)
  (when (arm-session-close-deadline! c)
    (define wait (unbox (session-close-deadline c)))
    (void
     (kept-thread
      (lambda ()
        (park 'session-end (semaphore-peek-evt (close-wait-done wait)))
        (end-lost-session! c))))))

;; Mark the transport lost and owe the session's end on the Host, for this
;; thread's drain claim. `how` is the transport's end, for a session that has not
;; reported one. Returns the fire that ends it. If this thread ends first,
;; whoever waits on the Host runs that fire. The bump lets a waiter that is already
;; parked see the claim it now depends on.
(define (lose-session-transport! c [how TRANSPORT-ABANDONED])
  (define m (session-host c))
  (call-as-atomic
   (lambda ()
     (set-box! (session-read-ended? c) #t)
     (set-box! (session-closing-state c) #t)
     (begin0 (host-owe! m (lambda (_spend!) (end-lost-session! c how)))
             (host-bump-progress! m)))))

;; End a session whose transport is lost, which ended `how` unless an earlier step has
;; reported it. `abandon-session!` marks it closed in the last step, together with the
;; release of its handle. Each step before that is safe to repeat: the report records
;; its answer as it is made, and the transport closes once. A failure in here is a
;; consequence of any the session already has. Breaks wait until all three have run.
(define (end-lost-session! c [how TRANSPORT-ABANDONED])
  (define (attempt step)
    (with-handlers ([raised-failure?
                     (lambda (error) (record-session-wire-consequence! c error))])
      (step)))
  (unless (session-closed? c)
    (parameterize-break #f
      ;; The core classifies the terminal FAIL completions; this window only
      ;; preserves their drain order.
      (attempt
       (lambda ()
         (with-session-drain c (lambda () (report-transport-closed! c #:end how)))))
      ;; A closed transport is terminal, not only a promise notification. Retire the
      ;; FFI session so the Host's strong session registry cannot retain one
      ;; dead row per disconnected partner.
      (close-session-transport! c)
      (attempt (lambda () (abandon-session! c))))))

;; Whether the thread reading `c` was killed inside a read and the session's end
;; is not owed yet. It may have taken input it never fed, so nobody can say where
;; the stream stands. A loop-backed read only waits and takes nothing, so its gate
;; passes on instead.
(define (session-reader-died? c)
  (and (claim-abandoned? (async-connection-reader (session-async c)))
       (not (host-loop-of (session-host c)))
       (not (unbox (session-read-ended? c)))
       (not (session-closed? c))))

;; Ready when `session-reader-died?` may have become true. Once the end is owed,
;; the Host's progress event covers whoever runs it.
(define (session-reader-died-evt c)
  (if (or (host-loop-of (session-host c))
          (unbox (session-read-ended? c))
          (session-closed? c))
      never-evt
      (claim-change-evt (async-connection-reader (session-async c)))))

;; End a session whose reader died. The gate stays with the dead thread, so no
;; later caller reads on, and the library hears of a failed read. A caller killed in
;; here leaves the end owed on the Host.
(define (end-unread-session! c)
  (define error
    (make-glowcap-error ERR-CLOSED "session: the thread reading this session was ended during a read"))
  (call-with-drain-claim
   (lambda ()
     (define next (end-failed-transport! c TRANSPORT-READ-FAILED error))
     (when (pair? next) ((cdr next))))))

;; End a session whose write raised `error`, on its writer thread. A close that is
;; already ending the transport is run to its end.
(define (end-failed-write! c error)
  (call-with-drain-claim
   (lambda ()
     (define next (end-failed-transport! c TRANSPORT-WRITE-FAILED error))
     ((if (pair? next) (cdr next) (lose-session-transport! c))))))

;; End a session whose next frame could not be taken, on its writer thread. Nothing was
;; written, so no write failed and this side only lets the transport go. The library names
;; the failure when it ended the session inside the take. `error` is a refusal that ended
;; nothing, which only this binding can report, or #f.
(define (end-failed-take! c error)
  (when error (record-session-wire-failure! c error))
  (call-with-drain-claim (lambda () ((lose-session-transport! c)))))

;; Report a read or a write of `c` that raised `error`, and return what its thread does
;; next. A wake is a value and never raises, so either this side closed the transport,
;; and whoever closed it ends the session, or the transport failed. The library then
;; decides from one report. A failure that is the session's error closes the transport
;; at once. Otherwise the close is clean, and the CLOSE that the report queued ends the
;; session once the writer has written the frame it holds, or its deadline passes.
(define (end-failed-transport! c how error)
  (define m (session-host c))
  (define ended? (session-read-ended? c))
  (with-host-drain m #:allow-released? #t
    (lambda ()
      (cond
        [(or (and (= how TRANSPORT-READ-FAILED) (unbox ended?))
             (session-transport-ending? c)
             (unbox (host-released? m)))
         (set-box! ended? #t)
         (values no-drain-effects 'woke)]
        [else
         (report-transport-closed! c #:end how #:error error)
         (define next
           (cond
             [(unbox (session-wire-failure c)) (cons 'lost (lose-session-transport! c))]
             [else (set-box! ended? #t) 'woke]))
         (values (drain-host-actions! m) next)]))))

;; One reader step. The first step on an open session resumes the frames the
;; Host held behind the handshake hello and returns without
;; waiting, so the resume's deferred effects run before any park. No event says that the
;; handshake has opened the session, so each step asks until the resume, and none asks
;; after it. A read there would wait for more bytes over a frame the Host already holds.
;; Input the Host had no memory for is fed again once its retry timer ends, and until then
;; a step only waits for that or `wake`, so a close or a deadline is seen at once. Every
;; later step waits on the transport and `wake`, the wake event the caller
;; snapshotted before it last checked its predicate. 'woke means another
;; thread moved the host or the deadline passed, so the caller re-checks.
;;
;; The snapshot must predate that check: a settle landing between the check
;; and a later snapshot advances the generation the read would wait on, and a
;; loop-backed transport, whose read is that wait alone, then sleeps through
;; the answer it is waiting for.
(define (pump-read-once! c wake)
  (define ac (session-async c))
  (define refeed (unbox (async-connection-refeed ac)))
  (when refeed
    (park 'read refeed wake)
    (when (sync/timeout 0 refeed) (set-box! (async-connection-refeed ac) #f)))
  (cond
    [(unbox (async-connection-refeed ac)) (void)]
    [(and (not (unbox (async-connection-tail-resumed? ac))) (session-open? c))
     (resume-feed! c)]
    [else
     (define unfed (async-connection-unfed ac))
     (define breakable? (break-enabled))
     ;; Input leaves the transport with breaks off and lands in the session's
     ;; slot, so a break after the read leaves it for the next reader. A feed
     ;; the Host refused for room leaves it there too. The end of the stream lands
     ;; as the session's end, so a break after it changes nothing. A partner that
     ;; ends its stream after the handshake may still read, so that session ends
     ;; once its output is written.
     (define got
       (or (unbox unfed)
           (parameterize-break #f
             (define taken
               (with-handlers ([(lambda (raised) (not (exn:break? raised)))
                                ;; A break lands only at the read's wait, which
                                ;; took nothing, so the session stays live.
                                (lambda (error) (end-failed-transport! c TRANSPORT-READ-FAILED error))])
                 (parameterize ([current-read-breakable? breakable?])
                   ((async-transport-read-some! (async-connection-transport ac)) wake))))
             (cond
               [(bytes? taken) (set-box! unfed taken) taken]
               [(eof-object? taken)
                (cond
                  [(unbox (async-connection-tail-resumed? ac)) (end-read-session! c) 'woke]
                  [else (cons 'lost (lose-session-transport! c TRANSPORT-ENDED))])]
               [else taken]))))
     (cond
       [(eq? got 'woke) (void)]
       [(pair? got)
        ((cdr got))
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
;; Reader contract: a drain under the gate leaves its effects for the gate's
;; release (`call-deferring-drains`), so no listener or dial runs while a thread
;; holds it. Opening the gate wakes every pump parked on it.
(define (pump-until c done who
                    #:closed-message [closed-message #f]
                    #:timeout-message [timeout-message #f])
  (refuse-wait-in-turn who)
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
  ;; Read once if this thread wins the single-reader gate and return #f, or return
  ;; the event to wait for beside `wake`. Breaks are off from the claim until the
  ;; gate is open again, except in the read between, so no break leaves the gate
  ;; held. One atomic section checks for a lost transport and a dead reader, takes
  ;; the gate, and otherwise reads its event. Taking the gate after either loss
  ;; would read on from an unknown place in the stream. The end of a lost transport
  ;; is owed, and `wake` covers whoever runs it.
  (define (read-as-reader! wake)
    (define breakable? (break-enabled))
    (parameterize-break #f
      (define gate
        (call-as-atomic
         (lambda ()
           (cond
             [(unbox (session-read-ended? c)) never-evt]
             [(session-reader-died? c) always-evt]
             [else (take-or-watch-claim! reader)]))))
      (cond
        [(evt? gate) gate]
        [else
         (call-deferring-drains
          m
          (lambda () (pump-read-once! c wake))
          (lambda () (reopen-claim! reader))
          breakable?)
         #f])))
  ;; Each round snapshots its wake events before any check, so a settle, a
  ;; released reader gate, or a killed reader after the checks still ends the park.
  (define (ended?) (session-closed? c))
  (let loop ()
    (drain-host! m #:unless ended?)
    (define wake (pump-wake-evt m #:unless ended?))
    (cond
      [(done) => values]
      [(unbox (async-connection-closed? ac)) (raise-closed)]
      [(session-reader-died? c) (end-unread-session! c) (loop)]
      [(pump-deadline-passed?) (raise-timed-out)]
      [(read-as-reader! wake) => (lambda (gate) (park who wake gate) (loop))]
      [else (loop)])))

;; Wait for `done` with no session to read, returning its value: a Host actor's
;; answer settles in a drain this thread or another runs, so each round drains
;; the Host and then parks on its progress event. The deadline from
;; `current-pump-deadline` bounds the wait as it bounds `pump-until`. The wake
;; event is snapshotted before `done` is checked, so a settle between the two
;; still wakes the park.
(define (host-wait-until m done who #:timeout-message [timeout-message #f])
  (refuse-wait-in-turn who)
  (let loop ()
    (drain-host! m)
    (define gen (pump-wake-evt m))
    (cond
      [(done) => values]
      [(pump-deadline-passed?)
       (raise-glowcap who ERR-TIMEOUT "~a" (or timeout-message "the wait timed out"))]
      [else (park who gen) (loop)])))
