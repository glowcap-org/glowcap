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
         "constants.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "abi-value.rkt"
         "vat.rkt"
         "host.rkt"
         "host/state.rkt"
         "pump.rkt"
         "kept-thread.rkt"
         "session/state.rkt"
         "session/outbound.rkt"
         "host-action-gen.rkt"
         "callback.rkt")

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

;; Mark `worker` cancelled and break it. Returns without waiting for it.
(define (cancel-dial-worker! worker)
  (set-box! (dial-worker-cancelled? worker) #t)
  (break-thread (dial-worker-thread worker)))

;; ── Park ──────────────────────────────────────────────────────────────────────
;; Run `glowcap_host_pump_drain` with park-only arms; return decoded actions
;; in queue order. Views are copied inside `host-decode-action!` before the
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
          (not (zero? yielded))
          (or callback-failure
              (with-handlers ([exn:fail? values]) (check/host rc) #f))))

;; ── Execute ───────────────────────────────────────────────────────────────────
;; Honor one parked action under the host lock: FLUSH/CLOSE wake the named
;; session's writer and NEED_GIFT_ID runs here; dial / settle / fail park as
;; post-lock fires. Returns the updated fires. The kind inventory is
;; generated, so `host-dispatch-action!` fails loud on a new kind.
(define (apply-parked-action! m a fires)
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
          (cons (lambda () (finish-session-close! c (caddr act))) fires)
          fires))
    'dial
    (lambda (act)
      ;; A dial is a connect syscall plus a whole keyed handshake:
      ;; post-lock, like every write and fire, or one slow exporter
      ;; parks every thread sharing the host. run-dial! borrows the exact
      ;; pending route for this attempt.
      (define ticket (cadr act))
      (define route-index (caddr act))
      (define attempt (cons ticket route-index))
      (define start (make-semaphore 0))
      (define worker
        (spawn-dial-worker
         start
         (lambda (cancelled?)
           (without-deferred-drain-effects
            (lambda () (run-dial! m ticket route-index cancelled?))))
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
             (without-deferred-drain-effects
              (lambda () (report-dial-cancelled! m ticket route-index)))))))
      (hash-set! (host-dial-workers m) attempt worker)
      (cons (lambda () (semaphore-post start)) fires))
    'cancel-dial
    (lambda (act)
      (define ticket (cadr act))
      (define route-index (caddr act))
      (define attempt (cons ticket route-index))
      (cons
        (lambda ()
          ;; A running worker reports from its own exit once its guard has
          ;; closed what it opened. Waiting for it here would hold the
          ;; draining thread behind a worker whose break waits on C.
          (define running
            (call-with-host/allow-released
             m
             (lambda ()
               (define worker (hash-ref (host-dial-workers m) attempt #f))
               (when worker (cancel-dial-worker! worker))
               worker)))
          (unless (dial-worker? running)
            (call-with-host
             m
             (lambda ()
               (check/host (glowcap_host_dial_cancelled (host-ptr m) ticket route-index))))))
        fires))
    'need-gift-id
    (lambda (act)
      (host-provide-gift-id! m (cadr act))
      fires)
    'settle
    (lambda (act)
      (append (reverse (settle-vow! m (cadr act) (cons 'ok (caddr act)))) fires))
    'fail
    (lambda (act)
      (define outcome (vow-failure-outcome (caddr act) (cadddr act) (list-ref act 4)))
      (append (reverse (settle-vow! m (cadr act) outcome)) fires))
    'resume
    (lambda (_act)
      ;; The shared C pump reports this separately before dispatch; retain the
      ;; exhaustive generated handler for direct decoded-action callers.
      fires))))

;; The one loop rule's drain: park via the shared C wrapper until dry, honoring
;; each arm, and return the `drain-effects` (listener fires and dial executors)
;; the caller runs with `run-drain-effects!` once the host lock is released.
;; The host lock is held. A NEED_GIFT_ID's provide may queue FLUSH legs, so we
;; re-park until the queue is empty (same as the pre-wrapper pull loop). FLUSH
;; order is action order, which is how the gifter's deposit leaves on the
;; exporter session before the give leaves on the serving one (the host queues
;; them exporter-first); the per-session FIFO preserves that order across
;; threads. SETTLE/FAIL route each vow's outcome to the `session-vow`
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

(define (drain-pump-actions! m)
  (let loop ([fires '()] [popped? #f])
    ;; The FFI drain resumes queued Host work before its first external
    ;; action and may synchronously invoke a behavior.
    (define-values (parked yielded? failure)
      (parameterize ([current-deliver-owner m])
        (park-host-actions! m)))
    (define any-popped? (or popped? (pair? parked)))
    (define f
      (for/fold ([fires fires]) ([a (in-list parked)])
        (apply-parked-action! m a fires)))
    (cond
      [failure (drain-effects (reverse f) #f any-popped? failure)]
      [yielded?
       ;; The continuation reacquires the host lock only after the current
       ;; effects have run and the Racket scheduler has received a turn.
       (drain-effects
        (reverse f)
        (lambda ()
          (call-with-host*
           m
           (lambda () no-drain-effects)
           (lambda () (drain-host-actions! m))))
        any-popped?
        #f)]
      [(null? parked) (drain-effects (reverse f) #f any-popped? #f)]
      [else
       (loop f any-popped?)])))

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
    (define fx
      (call-with-host
       m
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
         effects)))
    (run-drain-effects+bump! m fx #:idle-silent? #t)
    (cond
      [(lifecycle-closed? state) close-code]
      [(>= wait-ms 0) (sync/timeout (/ wait-ms 1000.0) gen) (loop)]
      [else (sync gen) (loop)])))

(set-box! host-close-barrier-hook drive-host-close!)
