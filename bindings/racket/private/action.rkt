#lang racket/base
;; Internal: host action execute over the byte-fed host
;; (libglowcap_host, ADR-0011).
;;
;; Owns the shared C drain (`glowcap_host_pump_drain`) with sync park-only
;; hooks, then honors each parked arm (`drain-host-actions!`). The CapTP surface
;; stays in the `private/session` module family; far-vow handles live in
;; `private/promise.rkt`; the dial executor lives in `private/dial.rkt`; the
;; host handle and vow table stay in `private/host/state.rkt`.
;; Session and host require this module, and this module names dial for
;; `run-dial!` and session for its close and settle helpers late, so the
;; session ↔ action and dial ↔ action cycles stay breakable (same pattern as
;; `pump.rkt`).

(require "late.rkt"
         ffi/unsafe
         ffi/unsafe/atomic
         "constants.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "abi-value.rkt"
         "vat.rkt"
         "host.rkt"
         "host/state.rkt"
         "host/gift-ids.rkt"
         "pump.rkt"
         "kept-thread.rkt"
         "session/state.rkt"
         "session/outbound.rkt"
         (only-in "session/transport-end.rkt" arm-session-close-deadline!)
         "host-action-gen.rkt"
         "callback.rkt"
         (only-in "turn.rkt" current-turn inside-turn? park turn-context-host))

;; Dial owns run-dial!; session/close owns session-close!. Promise owns settle-vow!.
;; `late-require` breaks the dial/session ↔ action and promise ↔ session cycles.
(late-require
 ["promise.rkt"
  (settle-vow!)]
 ["dial.rkt"
  (run-dial! report-dial-cancelled!)]
 ["session.rkt"
  (finish-session-close!)]
 ["gc.rkt"
  (release-kept!)])

(provide drain-host-actions!
         retry-take-later!
         retry-later!
         host-commit!
         spawn-dial-worker
         cancel-dial-worker!)

(struct dial-worker (thread cancelled? cancelled))

;; A dial worker runs `body` (which owns its own unwind guard) in a fresh
;; thread once `start` is posted, then runs `on-exit` with breaks disabled
;; however the thread ends, passing it a reader of the cancellation flag. `body` also
;; takes an event that is ready once the dial is cancelled.
;; Cancellation is cooperative: it sets the flag and breaks the thread, so the
;; break unwinds through `run-dial!`'s dynamic-wind guard, which closes an
;; opened session and skips the failure report. `kill-thread` would skip that
;; guard, strand the opened session, and could end the thread while it holds
;; the Host lock. A break waits while C runs, so the canceller never waits for
;; the worker, and `on-exit` reports what the cancellation finished. The worker
;; absorbs only the break its own cancellation sent. It is a kept thread: the
;; Host waits for every dial to report, so a worker ended with the custodian
;; of whichever thread happened to drain the DIAL would hold the Host's close.
(define (spawn-dial-worker start body #:on-exit [on-exit void])
  (define cancelled? (box #f))
  (define cancelled (make-semaphore 0))
  (define (cancelled-now?) (unbox cancelled?))
  (dial-worker
   (kept-thread
    (lambda ()
      (with-handlers ([(lambda (e) (and (exn:break? e) (unbox cancelled?))) void])
        ;; Breaks are off outside the body, so none can land between the body
        ;; and `on-exit`.
        (parameterize-break
         #f
         (dynamic-wind
          void
          (lambda ()
            (parameterize-break
             #t
             (park 'connect start)
             (body cancelled-now? (semaphore-peek-evt cancelled))))
          (lambda () (on-exit cancelled-now?)))))))
   cancelled?
   cancelled))

;; Mark `worker` cancelled and break it, once however often this runs. Returns
;; without waiting for it.
(define (cancel-dial-worker! worker)
  (call-as-atomic
   (lambda ()
     (unless (unbox (dial-worker-cancelled? worker))
       (set-box! (dial-worker-cancelled? worker) #t)
       (semaphore-post (dial-worker-cancelled worker))
       (break-thread (dial-worker-thread worker))))))

;; The Host's worker table is keyed by one integer for each attempt, so it needs
;; no `equal?` lookup. A route index fits in 64 bits.
(define (dial-attempt-key ticket route-index)
  (bitwise-ior (arithmetic-shift ticket 64) route-index))

;; The library's drain. A test replaces it with one that fails.
(define host-pump-drain (box glowcap_host_pump_drain))

;; An action this binding could not read. `ticket` names the vow the action settles, or is
;; #f for one that settles none.
(struct undecoded (ticket error))

;; Copy `action` out of the library's memory, with a FAIL's failure already built. One
;; that cannot be read is answered as `undecoded`, because the library offers an action
;; its arm refuses again on every drain, ahead of all the others.
(define (decode-action action)
  (define kind (GlowcapHostAction-kind action))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (undecoded
                      (and (or (= kind HOST-ACTION-SETTLE) (= kind HOST-ACTION-FAIL))
                           (GlowcapHostAction-ticket action))
                      (make-glowcap-error ERR-INTERNAL
                                          (format "ABI returned an invalid host action: ~a"
                                                  (exn-message e)))))])
    (define decoded (host-decode-action! action arg<-c))
    (if (= kind HOST-ACTION-FAIL)
        (list 'fail (cadr decoded) (apply vow-failure-outcome (cddr decoded)))
        decoded)))

;; ── Park ──────────────────────────────────────────────────────────────────────
;; Run `glowcap_host_pump_drain` with park-only arms; return decoded actions
;; in queue order, whether the drain stopped before the library was dry, whether it
;; failed, and its failure or #f. Views are copied inside `decode-action` before the
;; next pop frees them. Caller holds the host lock; arms must not await.
(define (park-host-actions! m)
  (define parked '())
  (define (arm _ctx _host action out-progressed)
    (run-c-callback "host.pump-arm" ERR-INTERNAL
                    (lambda ()
                      (set! parked (cons (decode-action action) parked))
                      (when out-progressed
                        (ptr-set! out-progressed _uint32 1))
                      OK)))
  (define arm-cb (function-ptr arm _GlowcapHostPumpArmFn))
  (define hooks (make-GlowcapHostPumpHooks #f arm-cb arm-cb arm-cb arm-cb arm-cb))
  (define-values (callback-failure rc _drained yielded)
    (call-latching-callbacks (lambda () ((unbox host-pump-drain) (host-ptr m) hooks))))
  ;; The hooks struct is memory the collector does not trace, so nothing else
  ;; holds the arm while the drain calls it.
  (void/reference-sink arm arm-cb hooks)
  ;; The drain may also run a resumed behavior turn, whose failure is its own.
  ;; The actions parked before it are already out of the Host's queue, so the
  ;; failure is answered beside them.
  (values (reverse parked)
          (not (zero? yielded))
          (not (= rc OK))
          (or callback-failure
              (with-handlers ([exn:fail? values]) (check/host rc) #f))))

;; ── Execute ───────────────────────────────────────────────────────────────────
;; Honor one parked action in the atomic section that took it: FLUSH/CLOSE wake
;; the named session's writer, dial / settle / fail record post-lock fires on the
;; Host, and NEED_GIFT_ID records its ticket there.
;; Nothing here may block. Returns the updated fires, newest first. The kind
;; inventory is generated, so `host-dispatch-action!` fails loud on a new kind.
(define (apply-parked-action! m a fires)
  (define (owe-all thunks) (host-owe-all! m thunks fires))
  (define (owe thunk) (owe-all (list thunk)))
  (host-dispatch-action!
   a
   (hash
    'flush
    (lambda (act)
      ;; The writer owns the write, so this drain, and the reader running it,
      ;; keeps reading while the partner is slow to. A write failure retires
      ;; only that session, on its writer.
      (define c (host-session-for-ptr m (cadr act)))
      (when c (outbound-request! (session-outbound c)))
      fires)
    'close
    (lambda (act)
      ;; The writer drains what the core queued ahead of this CLOSE (a
      ;; condemned connection's resource_exhausted abort, for one), then
      ;; closes the transport and releases the shell. A writer that already
      ;; exited leaves that commit to a post-lock fire.
      (define c (host-session-for-ptr m (cadr act)))
      (when c (arm-session-close-deadline! c))
      (if (and c (outbound-close-after-flush! (session-outbound c) (caddr act)))
          (owe (lambda (_spend!) (finish-session-close! c (caddr act))))
          fires))
    'dial
    (lambda (act)
      ;; A dial is a connect syscall plus a whole keyed handshake:
      ;; post-lock, like every write and fire, or one slow exporter
      ;; parks every thread sharing the host. run-dial! borrows the exact
      ;; pending route for this attempt.
      (define ticket (cadr act))
      (define route-index (caddr act))
      (define attempt (dial-attempt-key ticket route-index))
      (define start (make-semaphore 0))
      (define worker
        (spawn-dial-worker
         start
         (lambda (cancelled? cancelled) (run-dial! m ticket route-index cancelled? cancelled))
         ;; The worker leaves the table and reads its cancellation in one
         ;; locked step, so exactly one of it and the canceller reports.
         #:on-exit
         (lambda (cancelled?)
           (define report?
             (call-with-host/allow-released
              m
              (lambda ()
                (hash-remove! (host-dial-workers m) attempt)
                (cancelled?))))
           (when (eq? report? #t)
             (report-dial-cancelled! m ticket route-index)))))
      (hash-set! (host-dial-workers m) attempt worker)
      ;; The worker waits for one post, so a repeated one changes nothing.
      (owe (lambda (_spend!) (semaphore-post start))))
    'cancel-dial
    (lambda (act)
      (define ticket (cadr act))
      (define route-index (caddr act))
      (define attempt (dial-attempt-key ticket route-index))
      (owe
        (lambda (_spend!)
          ;; A running worker reports from its own exit once its guard has
          ;; closed what it opened. Waiting for it here would hold the
          ;; draining thread behind a worker whose break waits on C. The Host
          ;; ignores a second report of one attempt.
          (define running?
            (call-with-host/allow-released
             m
             (lambda ()
               (define worker (hash-ref (host-dial-workers m) attempt #f))
               (when worker (cancel-dial-worker! worker))
               (and worker #t))))
          (unless running? (report-dial-cancelled! m ticket route-index)))))
    'need-gift-id
    (lambda (act)
      (host-park-gift-ticket! m (cadr act))
      fires)
    'settle
    (lambda (act)
      (owe-all (settle-vow! m (cadr act) (cons 'ok (caddr act)))))
    'fail
    (lambda (act)
      (owe-all (settle-vow! m (cadr act) (caddr act))))
    'resume
    (lambda (_act)
      ;; The shared C pump reports this separately before dispatch; retain the
      ;; exhaustive generated handler for direct decoded-action callers.
      fires))))

;; The one loop rule's drain: take one pass of the library's queue and return the
;; `drain-effects` (listener fires and dial executors) the caller's bracket runs
;; once the host lock is released. The caller is in the locked half of
;; `with-host-drain`, which is one atomic section. FLUSH
;; order is action order, which is how the
;; gifter's deposit leaves on the exporter session before the give leaves on the
;; serving one (the host queues them exporter-first), and the per-session FIFO
;; preserves that order across threads. SETTLE/FAIL route each vow's outcome to the `session-vow`
;; awaiting that id (registered at mint under this same lock), so the
;; completion always finds its box.
;;
;; The library refuses to be driven from inside its own callback, so a behavior
;; leaves its work for the drain that runs it. A behavior of another Host is inside
;; no drain of `m`, so the work is recorded for whoever waits on `m`.
(define (drain-host-actions! m)
  ;; A loop-adopted host (ADR-0024) has no byte-fed pump: the loop executes
  ;; transport-shaped actions inside `glowcap_driver_step` and forwards the
  ;; application-visible ones as events, so the drain is one bracketed step
  ;; plus the event dispatch, and `glowcap_host_pump_drain` never runs
  ;; beside it.
  (define lp (host-loop-of m))
  (cond
    [(in-turn-of? m) no-drain-effects]
    [(inside-turn?)
     (owe-section! m (lambda (_prepared) (drain-unless-released! m)) #:claim #f)
     (drain-effects '() #f #t #f)]
    [lp ((unbox loop-drain-hook) m lp)]
    [else (drain-pump-actions! m)]))

(define (drain-unless-released! m)
  (if (unbox (host-released? m)) no-drain-effects (drain-host-actions! m)))

;; What one library drain left: its fires newest first, whether it handed over
;; any action or ran a behavior, whether the library holds more, and whether it failed.
(struct drained (fires any? more? failed?))

;; Take every action the library has ready and apply it. The library no longer
;; holds an action it handed over, so the caller's atomic section covers both. A
;; failure to read or apply one action does not stop the ones behind it, and a vow whose
;; settlement could not be read fails with that error. The Host keeps each failure. A
;; drain that fails again before one succeeds repeats a failure it has kept. A drain that
;; raises has failed like one that answers with a failure.
(define (take-host-actions! m)
  ;; The FFI drain resumes queued Host work before its first external
  ;; action and may synchronously invoke a behavior.
  (define-values (called-back? parked more? failed? failure)
    (call-noting-callbacks
     (lambda ()
       (with-handlers ([raised-failure? (lambda (error) (values '() #f #t error))])
         (park-host-actions! m)))))
  (when (and failure (not (and failed? (unbox (host-drain-failing? m)))))
    (host-record-binding-failure! m "host.drain" failure))
  (define fires
    (for/fold ([fires '()]) ([a (in-list parked)])
      (with-handlers ([raised-failure?
                       (lambda (error) (host-record-binding-failure! m "host.action" error) fires)])
        (cond
          [(undecoded? a)
           (host-record-binding-failure! m "host.action" (undecoded-error a))
           (host-owe-all! m (fail-undecoded-vow! m a) fires)]
          [else (apply-parked-action! m a fires)]))))
  (drained fires called-back? more? failed?))

;; Fail the vow that `a` would have settled, and return the fires that tell its listeners.
(define (fail-undecoded-vow! m a)
  (define ticket (undecoded-ticket a))
  (if ticket (settle-vow! m ticket (cons 'failed (undecoded-error a))) '()))

;; Run `commit`, which calls a library verb and adopts what it answers, and drain
;; what the verb queued, all in one locked half. This is how a verb commits
;; outside a session's own flush. Inside this Host's own turn there is nothing to
;; drain and nobody to wake, because the drain that runs the turn does both.
(define (host-commit! m commit)
  (if (in-turn-of? m)
      (call-with-host m (lambda () (call-as-atomic commit)))
      (with-host-drain m
        (lambda ()
          (define result (commit))
          (values (drain-host-actions! m) result)))))

;; Whether this thread is running a behavior of `m`.
(define (in-turn-of? m)
  (define turn (current-turn))
  (and turn (eq? (turn-context-host turn) m)))

;; One pass of a byte-fed Host's queue. The library's own drain stops after 64 units
;; of queued work, and otherwise leaves its queue dry, so one call is one atomic
;; section. The drain continues in another section when the library stopped early,
;; when a parked release ran and may have queued more, or when a gift needs an id.
;;
;; Every drain of the Host passes here, so this is where a failed one is handled. The
;; library keeps the actions it did not hand out. Until the drain succeeds, only
;; `retry-drain-later!` tries again, and every other pass leaves the library alone.
;; Nothing is raised, so whoever ran the drain carries on.
(define (drain-pump-actions! m #:retry? [retry? #f])
  (define failing? (unbox (host-drain-failing? m)))
  (define pass
    (if (and failing? (not retry?)) (drained '() #f #f #f) (take-host-actions! m)))
  (cond
    [(drained-failed? pass) (retry-drain-later! m)]
    [(and failing? retry?)
     (set-box! (host-drain-failing? m) #f)
     ;; The end of a stream waits for this even when the drain took nothing.
     (host-bump-progress! m)])
  ;; A turn this pass resumed may have parked a session release.
  (define released? (host-drain-parked-releases! m))
  ;; Even a failed drain may follow a refused feed. Give the Host the time
  ;; but leave the next drain to the retry if the pump is paused.
  (define due? (and (memory-wait-ran-out? m) (not (unbox (host-drain-failing? m)))))
  (merge-drain-effects
   (drain-effects (reverse (drained-fires pass)) #f (drained-any? pass) #f)
   (if (or (drained-more? pass) released? due? (host-gift-ids-needed? m))
       ;; Entropy comes from a port, which nothing in atomic mode may read.
       (continue-drain m #:prepare (lambda () (draw-gift-ids m))
                       (lambda (ids) (answer-gifts-and-drain! m ids)))
       no-drain-effects)))

;; Each wake has its own thread. A listener among an earlier wake's effects
;; may block. Keep the Host weakly while parked, then take its lock before
;; checking that the work still belongs to this wake.
(define (wake-host-on! m evt run)
  (define waiting (make-weak-box m))
  (void
   (kept-thread
    (lambda ()
      (park 'host-drain evt)
      (define m (weak-box-value waiting))
      (when m
        (with-host-drain m #:allow-released? #t #:idle-silent? #t (lambda () (run m))))))))

;; Replacing or cancelling a deadline wakes the old thread. Only the current
;; alarm may measure again, and only the retry tick may retry a failed drain.
(define (arm-memory-alarm! m due)
  (define old (unbox (host-memory-alarm m)))
  (unless (and old (= due (memory-alarm-due old)))
    (host-cancel-memory-alarm! m)
    (define alarm (memory-alarm due (make-semaphore 0)))
    (set-box! (host-memory-alarm m) alarm)
    (wake-host-on! m (choice-evt (alarm-evt due #t) (memory-alarm-wake alarm))
      (lambda (m)
        (cond
          [(not (eq? alarm (unbox (host-memory-alarm m)))) no-drain-effects]
          [else
           (set-box! (host-memory-alarm m) #f)
           (if (memory-wait-ran-out? m) (drain-pump-actions! m) no-drain-effects)])))))

;; Give the Host the time after a drain or a refused buffer, or when the Host
;; asked for it. A zero delay calls for a drain. The caller is in an atomic section.
(define (memory-wait-ran-out? m)
  (cond
    [(or (unbox (host-released? m)) (host-loop-of m)) #f]
    [else
     (define now (monotonic-ms))
     (define-values (rc wait-ms) (glowcap_host_memory_progress (host-ptr m) now))
     (cond
       [(not (= rc OK))
        (with-handlers ([raised-failure?
                         (lambda (error) (host-record-binding-failure! m "host.memory" error))])
          (check/host rc))
        #f]
       [(positive? wait-ms) (arm-memory-alarm! m (+ now wait-ms)) #f]
       [else (host-cancel-memory-alarm! m) (zero? wait-ms)])]))

;; A writer does not run a drain. When one is due, let the alarm run it.
(define (retry-take-later! m)
  (when (memory-wait-ran-out? m) (arm-memory-alarm! m (monotonic-ms)))
  (retry-later! m))

;; Tests can keep a retry out of reach, or bring it closer.
(define current-memory-retry-ms (make-parameter HOST-MEMORY-RETRY-MS))

;; A single retry tick paces failed drains, kept releases, and callers that
;; need to repeat a feed or take. The caller is in an atomic section.
(define (retry-later! m)
  (unless (unbox (host-retry-tick m))
    (define tick (make-semaphore 0))
    (set-box! (host-retry-tick m) tick)
    (define due (+ (current-inexact-monotonic-milliseconds) (current-memory-retry-ms)))
    (wake-host-on! m (alarm-evt due #t)
      (lambda (m)
        (set-box! (host-retry-tick m) #f)
        (semaphore-post tick)
        (cond
          [(unbox (host-released? m)) no-drain-effects]
          [else
           (define drained
             (if (unbox (host-drain-failing? m))
                 (drain-pump-actions! m #:retry? #t)
                 no-drain-effects))
           (merge-drain-effects drained (release-kept! m))]))))
  (semaphore-peek-evt (unbox (host-retry-tick m))))

;; Mark the Host's drain as failing and arrange its next try. A session that is over and
;; waits only for the drain gets a deadline here, and every other session goes on. The
;; caller is in the drain's atomic section.
(define (retry-drain-later! m)
  (set-box! (host-drain-failing? m) #t)
  (retry-later! m)
  (for ([c (in-list (hash-values (host-sessions m)))])
    ;; Its partner ended the stream, or the library ended it and its CLOSE is queued.
    (when (or (unbox (session-read-ended? c)) (session-terminated? c))
      (bound-session-end! c))))

(define (answer-gifts-and-drain! m ids)
  (cond
    [(unbox (host-released? m)) no-drain-effects]
    [else
     (host-answer-gift-tickets! m ids)
     (drain-pump-actions! m)]))

;; Drive a byte-fed Host close without choosing any lifecycle transition here:
;; the core emits every effect, this loop executes it, supplies monotonic time,
;; and observes the terminal barrier. The wait is event-driven: snapshot the
;; host progress event before the progress check (the pump-until idiom, so a
;; verb landing between the check and the wait still wakes this loop), then
;; park on that snapshot or on the nearest FINISH grace deadline from
;; `glowcap_host_close_wait_ms`. A wait of -1 means no finite deadline is
;; pending: only host activity (a feed, a drain, a settle, an escalation)
;; can advance terminal progress, so the loop parks on activity alone.
(define (drive-host-close! m)
  (let loop ()
    (define gen (host-progress-evt m))
    (define state #f)
    (define close-code OK)
    (define wait-ms -1)
    (with-host-drain m #:idle-silent? #t
      (lambda ()
        (define-values (rc lifecycle)
          (glowcap_host_close_progress (host-ptr m) (monotonic-ms)))
        (unless (or (= rc OK) (= rc ERR-TIMEOUT)) (check/host rc))
        (set! close-code rc)
        (set! state lifecycle)
        ;; Drain what progress queued before parking; a productive drain
        ;; bumps below, forcing one more progress check instead of parking
        ;; over undrained work.
        (define effects (drain-host-actions! m))
        (unless (lifecycle-closed? lifecycle)
          (define-values (wrc w)
            (glowcap_host_close_wait_ms (host-ptr m) (monotonic-ms)))
          (check/host wrc)
          (set! wait-ms w))
        effects))
    (cond
      [(lifecycle-closed? state) close-code]
      [else (park 'host-close! #:ms wait-ms gen) (loop)])))

(set-box! host-close-barrier-hook drive-host-close!)
