#lang racket/base
;; driver loop and loop-owned Session close barriers plus Host hook installation.

(require ffi/unsafe/port
         "../constants.rkt"
         "../ffi-driver.rkt"
         "../driver-failure.rkt"
         "../errors.rkt"
         (only-in "../turn.rkt" park)
         "../atomic.rkt"
         (combine-in "../host.rkt" "../host/state.rkt")
         "../pump.rkt"
         (combine-in "../session.rkt" "../session/state.rkt")
         "stepper.rkt"
         "dial.rkt"
         "accept-queue.rkt")

(provide drive-loop-close!)

;; ── Release (the host.rkt hooks) ─────────────────────────────────────────────

;; Drive the FFI owner barrier while ordinary loop stepping and event
;; projection remain live. The driver/core decide every transition and
;; outcome; this binding supplies execution and observes completion.
(define (begin-loop-close! lp options)
  (check/driver (glowcap_driver_close (driver-loop-handle lp) options)))

;; The wait is event-driven, the same shape as the byte-fed
;; `drive-host-close!`: snapshot the host progress event before stepping,
;; step and drain, then park on that snapshot or on the nearest pending-work
;; deadline from `loop-step-wait-ms`. A wait of -1 means no finite deadline
;; is pending: only loop progress (a readiness-driven step, a verb's kicked
;; drain, an escalation) can advance the barrier, so the driver parks on the
;; progress event alone.
(define (drive-loop-close! lp #:retiring? [retiring? #f])
  (define m (driver-loop-host lp))
  (let loop ()
    (define gen (host-progress-evt m))
    (define close-code #f)
    (define wait-ms -1)
    (with-host-drain m #:idle-silent? #t
      (lambda ()
        (define effects (loop-drain! m lp))
        (define-values (rc lifecycle)
          (glowcap_driver_lifecycle_state (driver-loop-handle lp)))
        ;; Only an explicit FINISH close can report a spent grace.
        (unless (and (not retiring?) (= rc ERR-TIMEOUT)) (check/driver rc))
        (if (lifecycle-closed? lifecycle)
            (set! close-code rc)
            (set! wait-ms (loop-step-wait-ms lp)))
        effects))
    (or close-code
        (begin
          (park (if retiring? 'server-close! 'host-close!) #:ms wait-ms gen)
          (loop)))))

;; Drive one loop-owned session through the same core policy while the loop
;; remains live. SESSION_CLOSED projection keeps the failure the session ended with and
;; retires the Racket shell, whichever thread takes that event. This function only
;; supplies steps until then.
(define (begin-loop-session-close! lp c options)
  (check/driver
   (glowcap_driver_session_close
    (driver-loop-handle lp) (session-ptr c) options)))

(define (await-loop-session-close! lp c)
  (define m (driver-loop-host lp))
  (let loop ()
    (unless (session-released? c)
      ;; The progress snapshot precedes the step and the released check (the
      ;; pump-until idiom), so a rival path retiring this shell between the
      ;; check and the park still wakes this driver.
      (define gen (host-progress-evt m))
      (define wait-ms -1)
      (with-host-drain m #:idle-silent? #t
        (lambda ()
          (define effects (loop-drain! m lp))
          (unless (session-released? c)
            (set! wait-ms (loop-step-wait-ms lp)))
          effects))
      (unless (session-released? c)
        (park 'session-close! #:ms wait-ms gen)
        (loop))))
  (raise-session-wire-failure! c))

;; The pre-teardown stop the Host release worker runs OUTSIDE the host lock after the
;; FFI barrier: end Racket-side stepping, join the park thread, and retire
;; listener wrappers whose FFI owners are already closed. The park thread
;; needs the host lock for its own drain, so joining it under the lock would
;; deadlock.
(define (loop-prestop! lp _orderly?)
  (define state (driver-loop-state lp))
  (define claimed?
    (let claim ()
      (case (unbox state)
      [(open) (if (box-cas-strong! state 'open 'stopping) #t (claim))]
      [(retiring) (if (box-cas-strong! state 'retiring 'stopping) #t (claim))]
      [(failed) (if (box-cas-strong! state 'failed 'stopping) #t (claim))]
      [(stopping released) #f])))
  (when claimed?
    (semaphore-post (driver-loop-stop-sema lp))
    (define t (driver-loop-park-thread lp))
    (cond
      [(and t (eq? t (current-thread)))
       (when (driver-loop-fd lp)
         (unsafe-file-descriptor->semaphore (driver-loop-fd lp) 'remove))]
      [t (void (park 'host-close! t))]
      [else (void)])))

;; The FFI teardown the Host release worker runs in place of
;; `glowcap_host_release`, under the host lock, after the sessions closed:
;; release the loop (which frees the wrapped host), then the sidecar
;; endpoint it retained, in that order so no resident call runs against a
;; freed endpoint. The close procedure was captured at adoption, so this
;; path (reachable from the FFI finalizer thread) resolves no module.
(define (loop-ffi-release! lp)
  (cond
    [(not (loop-ffi-live? lp)) (values OK #f)]
    [else
     (define-values (code failure)
       (call/driver-failure
        'driver-release
        (lambda (out) (glowcap_driver_release (driver-loop-handle lp) out))
        #:result-code release-result-code))
     (when (release-result-consumed? code)
       (set-box! (driver-loop-state lp) 'released)
       ;; No step is left to settle a dial still waiting for its outcome.
       (for ([operation-id (in-list (hash-keys (driver-loop-dials lp)))])
         (settle-dial-waiter! lp operation-id '(closed)))
       ;; A listener close removes its entry outside the Host lock, so walk a
       ;; snapshot. A pending listener settles as closed, because the thread
       ;; waiting for its setup has no other event to end on.
       (for ([listener (in-list (hash-values (driver-loop-listeners lp)))])
         (unless (settle-listener! listener (listener-closed-exn 'listen) 'closed)
           (box-cas-strong! (loop-listener-state listener) 'ready 'closed))
         (accept-queue-put! (loop-listener-accepts listener) accepts-terminal))
       (hash-clear! (driver-loop-listeners lp)))
     (values code failure)]))

;; A loop-owned host redeems handoffs inside its own steps (ADR-0024), so
;; the exporter session it dialed exists with no wrapper yet. It wraps lazily:
;; `build-session` registers it, so a repeat lookup answers this same
;; object.
(define (loop-wrap-session lp ptr) (wrap-loop-session lp (lambda () ptr) #f))

(set-box! loop-drain-hook loop-drain!)
(set-box! loop-begin-close-hook begin-loop-close!)
(set-box! loop-close-barrier-hook drive-loop-close!)
(set-box! loop-prestop-hook loop-prestop!)
(set-box! loop-ffi-release-hook loop-ffi-release!)
(set-box! loop-begin-session-close-hook begin-loop-session-close!)
(set-box! loop-await-session-close-hook await-loop-session-close!)
(set-box! loop-session-release-hook loop-session-release!)
(set-box! loop-claim-reference-exporter-hook loop-claim-reference-exporter)
(set-box! loop-wrap-session-hook loop-wrap-session)
