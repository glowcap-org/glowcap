#lang racket/base
;; Internal: host action execute over the byte-fed host
;; (libglowcap_host, ADR-0011).
;;
;; Owns the shared C drain (`glowcap_host_pump_drain`) with sync park-only
;; hooks, then honors each parked arm (`drain-host-actions!`). The CapTP surface
;; stays in the `private/session` module family; far-vow handles live in
;; `private/promise.rkt`; the dial executor lives in `private/dial.rkt`; the
;; host handle and vow table stay in `private/host/state.rkt`.
;; Session and host require this module eagerly; this module lazy-requires
;; dial for `run-dial!` and session for close / settle helpers so the
;; session ↔ action and dial ↔ action cycles stay breakable (same pattern as
;; `pump.rkt`).

(require racket/lazy-require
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
         (only-in "host/owed-fires.rkt" current-drain-claim settle-owed-fire!)
         "pump.rkt"
         "kept-thread.rkt"
         "session/state.rkt"
         "session/outbound.rkt"
         "host-action-gen.rkt"
         "callback.rkt"
         (only-in "trampoline.rkt" current-turn turn-context-host))

;; Dial owns run-dial!; session/close owns session-close!. Promise owns settle-vow!.
;; Lazy-require
;; breaks the dial/session ↔ action and promise ↔ session cycles.
(lazy-require
 ["promise.rkt"
  (settle-vow!)]
 ["dial.rkt"
  (run-dial! report-dial-cancelled!)]
 ["session.rkt"
  (finish-session-close!)])

(provide drain-host-actions!
         host-commit!
         spawn-dial-worker
         cancel-dial-worker!)

(struct dial-worker (thread cancelled?))

;; A dial worker runs `body` (which owns its own unwind guard) in a fresh
;; thread once `start` is posted, then runs `on-exit` with breaks disabled
;; however the thread ends, passing it a reader of the cancellation flag.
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
             (sync start)
             (body cancelled-now?)))
          (lambda () (on-exit cancelled-now?)))))))
   cancelled?))

;; Mark `worker` cancelled and break it, once however often this runs. Returns
;; without waiting for it.
(define (cancel-dial-worker! worker)
  (call-as-atomic
   (lambda ()
     (unless (unbox (dial-worker-cancelled? worker))
       (set-box! (dial-worker-cancelled? worker) #t)
       (break-thread (dial-worker-thread worker))))))

;; The Host's worker table is keyed by one integer for each attempt, so it needs
;; no `equal?` lookup. A route index fits in 64 bits.
(define (dial-attempt-key ticket route-index)
  (bitwise-ior (arithmetic-shift ticket 64) route-index))

;; ── Park ──────────────────────────────────────────────────────────────────────
;; Run `glowcap_host_pump_drain` with park-only arms; return decoded actions
;; in queue order, whether the drain stopped before the library was dry, and its
;; failure or #f. Views are copied inside `host-decode-action!` before the
;; next pop frees them. Caller holds the host lock; arms must not await.
(define (park-host-actions! m)
  (define parked '())
  (define (arm _ctx _host action out-progressed)
    (run-c-callback "host.pump-arm" ERR-INTERNAL
                    (lambda ()
                      (define decoded
                        (with-handlers ([exn:fail?
                                         (lambda (e)
                                           (raise-glowcap 'glowcap ERR-INTERNAL
                                                          "ABI returned an invalid host action: ~a"
                                                          (exn-message e)))])
                          (host-decode-action! action arg<-c)))
                      (set! parked (cons decoded parked))
                      (when out-progressed
                        (ptr-set! out-progressed _uint32 1))
                      OK)))
  (define arm-cb (function-ptr arm _GlowcapHostPumpArmFn))
  (define hooks (make-GlowcapHostPumpHooks #f arm-cb arm-cb arm-cb arm-cb arm-cb))
  (define-values (callback-failure rc _drained yielded)
    (call-latching-callbacks (lambda () (glowcap_host_pump_drain (host-ptr m) hooks))))
  ;; The hooks struct is memory the collector does not trace, so nothing else
  ;; holds the arm while the drain calls it.
  (void/reference-sink arm arm-cb hooks)
  ;; The drain may also run a resumed behavior turn, whose failure is its own.
  ;; The actions parked before it are already out of the Host's queue, so the
  ;; failure is answered beside them.
  (values (reverse parked)
          ;; A callback that failed ended the drain at the action it took.
          (or (not (zero? yielded)) (and callback-failure #t))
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
      (when c (arm-session-close-deadline! c DRIVER-TRANSPORT-CLOSE-MS))
      (if (and c (outbound-close-after-flush! (session-outbound c) (caddr act)))
          (owe (lambda (_settle!) (finish-session-close! c (caddr act))))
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
         (lambda (cancelled?) (run-dial! m ticket route-index cancelled?))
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
      (owe (lambda (_settle!) (semaphore-post start))))
    'cancel-dial
    (lambda (act)
      (define ticket (cadr act))
      (define route-index (caddr act))
      (define attempt (dial-attempt-key ticket route-index))
      (owe
        (lambda (_settle!)
          ;; A running worker reports from its own exit once its guard has
          ;; closed what it opened. Waiting for it here would hold the
          ;; draining thread behind a worker whose break waits on C. The Host
          ;; ignores a second report of one attempt.
          (call-with-host/allow-released
           m
           (lambda ()
             (define worker (hash-ref (host-dial-workers m) attempt #f))
             (if worker
                 (cancel-dial-worker! worker)
                 (check/host (glowcap_host_dial_cancelled (host-ptr m) ticket route-index))))))))
    'need-gift-id
    (lambda (act)
      (host-park-gift-ticket! m (cadr act))
      fires)
    'settle
    (lambda (act)
      (owe-all (settle-vow! m (cadr act) (cons 'ok (caddr act)))))
    'fail
    (lambda (act)
      (define outcome (vow-failure-outcome (caddr act) (cadddr act) (list-ref act 4)))
      (owe-all (settle-vow! m (cadr act) outcome)))
    'resume
    (lambda (_act)
      ;; The shared C pump reports this separately before dispatch; retain the
      ;; exhaustive generated handler for direct decoded-action callers.
      fires))))

;; The one loop rule's drain: park via the shared C wrapper until dry, honoring
;; each arm, and return the `drain-effects` (listener fires and dial executors)
;; the caller's bracket runs once the host lock is released. The caller is in the
;; locked half of `with-host-drain`, which is one atomic section. Answering a
;; NEED_GIFT_ID may queue FLUSH legs, so we re-park until the queue is empty. FLUSH
;; order is action order, which is how the
;; gifter's deposit leaves on the exporter session before the give leaves on the
;; serving one (the host queues them exporter-first), and the per-session FIFO
;; preserves that order across threads. SETTLE/FAIL route each vow's outcome to the `session-vow`
;; awaiting that id (registered at mint under this same lock), so the
;; completion always finds its box.
(define (drain-host-actions! m)
  ;; A loop-adopted host (ADR-0024) has no byte-fed pump: the loop executes
  ;; transport-shaped actions inside `glowcap_driver_step` and forwards the
  ;; application-visible ones as events, so the drain is one bracketed step
  ;; plus the event dispatch, and `glowcap_host_pump_drain` never runs
  ;; beside it.
  (define lp (host-loop-of m))
  (if lp
      ((unbox loop-drain-hook) m lp)
      (drain-pump-actions! m)))

;; What one library drain left: its fires newest first, whether it handed over
;; any action or ran a behavior, whether the library holds more, and its first
;; failure.
(struct drained (fires any? more? failure))

;; Take every action the library has ready and apply it. The library no longer
;; holds an action it handed over, so the caller's atomic section covers both. A
;; failure to apply one action does not stop the ones behind it.
(define (take-host-actions! m earlier)
  ;; The FFI drain resumes queued Host work before its first external
  ;; action and may synchronously invoke a behavior.
  (define-values (called-back? parked more? failure)
    (call-noting-callbacks
     (lambda ()
       (parameterize ([current-deliver-owner m])
         (park-host-actions! m)))))
  (define first-failure failure)
  (define fires
    (for/fold ([fires earlier]) ([a (in-list parked)])
      (with-handlers ([raised-failure?
                       (lambda (error)
                         (set! first-failure
                               (if first-failure
                                   (retain-cleanup-failure first-failure error)
                                   error))
                         fires)])
        (apply-parked-action! m a fires))))
  (drained fires called-back? more? first-failure))

;; Record on the Host that the library still holds work and no drain is taking
;; it, and return the fire that drains it. This is the one record of that fact.
;; Every Host wait watches the ledger, so a waiter drains the rest when the claim
;; that promised to has ended. The caller is in the atomic section that leaves
;; the work behind.
(define (owe-drain! m #:claim [claim (current-drain-claim)])
  (host-owe!
   m
   #:claim claim
   (lambda (settle!)
     (with-host-drain m #:allow-released? #t (lambda () (drain-the-rest! m settle!))))))

(define (drain-the-rest! m settle!)
  (settle!)
  (if (unbox (host-released? m)) no-drain-effects (drain-host-actions! m)))

;; Run `commit`, which calls a library verb and adopts what it answers, and drain
;; what the verb queued, all in one locked half. This is how a verb commits
;; outside a session's own flush. Inside a turn of the same Host the enclosing
;; drain takes the work. Inside another Host's turn nothing here may drain, so the
;; work is recorded for whoever waits on `m`.
(define (host-commit! m commit)
  (define turn (current-turn))
  (cond
    [(not turn)
     (with-host-drain m
       (lambda ()
         (define result (commit))
         (values (drain-host-actions! m) result)))]
    [else
     (call-with-host m
       (lambda ()
         (call-as-atomic
          (lambda ()
            (begin0 (commit)
              (unless (eq? (turn-context-host turn) m)
                (owe-drain! m #:claim #f)
                (host-bump-progress! m)))))))]))

(define (drain-pump-actions! m)
  (let loop ([fires '()] [popped? #f])
    (define pass (take-host-actions! m fires))
    (define f (drained-fires pass))
    ;; A turn this pass resumed may have parked a session release.
    (define-values (answered? failure)
      (if (drained-failure pass)
          (values #f (drained-failure pass))
          (with-handlers ([raised-failure? (lambda (error) (values #t error))])
            (define released? (host-drain-parked-releases! m))
            (values (or (host-answer-gift-tickets! m) released?) #f))))
    (define any-popped? (or popped? (drained-any? pass) answered?))
    (cond
      [(drained-more? pass)
       ;; The continuation reacquires the host lock only after the current
       ;; effects have run and the Racket scheduler has received a turn. The
       ;; library holds the rest until then, so it is owed from here.
       (define rest (owe-drain! m))
       (drain-effects
        (reverse f)
        (lambda ()
          (call-with-host-pass
           m (lambda () (drain-the-rest! m (lambda () (settle-owed-fire! rest))))))
        #t
        failure)]
      [failure (drain-effects (reverse f) #f any-popped? failure)]
      [(or (drained-any? pass) answered?) (loop f any-popped?)]
      [else (drain-effects (reverse f) #f any-popped? #f)])))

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
      [(>= wait-ms 0) (sync/timeout (/ wait-ms 1000.0) gen) (loop)]
      [else (sync gen) (loop)])))

(set-box! host-close-barrier-hook drive-host-close!)
