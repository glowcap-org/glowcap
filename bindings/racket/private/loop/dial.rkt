#lang racket/base
;; Dial admission and loop-backed Session construction.

(require ffi/unsafe/atomic
         ffi/unsafe/port
         "../constants.rkt"
         "../ffi-driver.rkt"
         "../driver-failure.rkt"
         "../errors.rkt"
         "../locator.rkt"
         "../async.rkt"
         "../pump.rkt"
         "../action.rkt"
         (combine-in "../host.rkt" "../host/state.rkt")
         (only-in "../host/owed-fires.rkt" call-with-drain-claim)
         (combine-in "../session.rkt" "../session/state.rkt")
         "../transport.rkt"
         "../turn.rkt"
         "stepper.rkt"
         "dial-waiter.rkt"
         "../callback.rkt")

(provide loop-connect-session
         wrap-loop-session)

;; ── Dial ─────────────────────────────────────────────────────────────────────

;; Begin a nonblocking dial, kick a step so the handshake starts advancing,
;; park for the outcome, and wrap the opened session. The loop's handshake
;; budget bounds the whole dial natively, and both the park thread and the
;; co-stepping waiter below arm exactly the deadline returned by
;; `glowcap_driver_step_wait_ms`. The driver's event result is the
;; authoritative failure category; its message remains diagnostic detail.
;;
;; The dial's claim covers it from admission until a wrapper owns the session it
;; opened (`dial-waiter.rkt`), so a caller that is killed or leaves early gives the
;; session to the next drain. Breaks reach the admitting drain
;; and the parked wait, and nothing between the settled result and the wrapper.
(define (loop-connect-session lp locator-uri [options #f])
  (refuse-wait-in-turn 'connect)
  (define m (driver-loop-host lp))
  (define c-options (operation-options->c 'runtime-connect options))
  (define caller-breaks? (break-enabled))
  (call-with-drain-claim
   (lambda ()
     (define w (make-dial-waiter))
     (define admitted #f)
     ;; The driver has no verb that cancels an admitted dial, so a caller that
     ;; leaves gives up its waiter. The event dispatch releases a session that
     ;; opens with no waiter.
     (define (withdraw! e)
       (when admitted
         (call-with-host/terminal
          m (lambda () (hash-remove! (driver-loop-dials lp) admitted))))
       (raise e))
     (parameterize-break #f
       (with-handlers ([void withdraw!])
         (parameterize-break caller-breaks?
           (with-host-drain m
             (lambda ()
               (refuse-failed-loop lp)
               (define-values (rc operation-id)
                 (call-with-locator-view
                  locator-uri
                  (lambda (view)
                    (glowcap_driver_dial (driver-loop-handle lp) view c-options))))
               (check/driver rc)
               (hash-set! (driver-loop-dials lp) operation-id w)
               (set! admitted operation-id)
               (drain-host-actions! m)))
           (await-dial! lp m w))
         (raise-unopened-dial! w)
         (wrap-loop-session lp (lambda () (take-opened-session! w)) #f))))))

;; Raise the failure of a settled dial that opened no session.
(define (raise-unopened-dial! w)
  (define r (or (dial-waiter-outcome w) '(closed)))
  (case (car r)
    [(ok) (void)]
    [(fail)
     (raise (driver-failure-exn 'connect (cadr r) #f))]
    [(error) (raise (cdr r))]
    [else (raise-glowcap 'connect ERR-CLOSED "the loop closed before the dial settled")]))

;; Park for an admitted dial's outcome, stepping the loop while it waits.
(define (await-dial! lp m w)
  ;; The park thread may be in an unbounded fd park from before this dial
  ;; existed; the loop's one cross-thread verb makes the fd readable so it
  ;; rebuilds its wait from the newly installed FFI deadline. A loop released
  ;; since the admission above needs no wake; the wait below ends as closed.
  (call-with-host/terminal
   m
   (lambda ()
     (when (loop-ffi-live? lp)
       (check/driver (glowcap_driver_wake (driver-loop-handle lp))))))
  ;; Co-stepping park: a listener fire may run this dial on the park thread
  ;; itself, and then nobody else would step the handshake forward. Wait on
  ;; the loop descriptor, glowcap's nearest deadline, and the Host's progress
  ;; beside the result. Any of them runs the ordinary drain without a fixed polling
  ;; cadence. Progress covers what a killed drain owes, which may be the section that
  ;; takes this dial's event.
  ;;
  ;; A descriptor's semaphore stays ready once it has been posted, so each round
  ;; registers again, and only while the loop runs. The loop leaves that state
  ;; before its park thread removes the registration, so none follows the removal.
  ;; A loop that stopped takes no more steps, and its release settles this waiter.
  ;; The Host lock holds that release off while a round reads the loop.
  (define result-sema (dial-waiter-settled w))
  (let wait ()
    (define progress (host-progress-evt m #:allow-released? #t))
    (unless (sync/timeout 0 result-sema)
      ;; What wakes this round besides the result, or #f once the loop is released.
      (define-values (ready wait-ms)
        (call-with-host/terminal
         m
         (lambda ()
           (cond
             [(not (loop-ffi-live? lp)) (values #f #f)]
             [(watch-running-loop lp) => (lambda (fd-sema) (values fd-sema (loop-step-wait-ms lp)))]
             [else (values never-evt #f)]))))
      (when ready
        (unless (eq? (park 'connect #:ms wait-ms result-sema ready progress) result-sema)
          (drain-host! m)
          (wait))))))

;; The semaphore of the loop's readiness descriptor, registered in the atomic
;; section that finds the loop running, or #f when it is not running.
(define (watch-running-loop lp)
  (call-as-atomic
   (lambda ()
     (and (loop-running? lp)
          (or (unsafe-file-descriptor->semaphore (driver-loop-fd lp) 'read)
              (error 'connect "the loop readiness fd cannot be registered for polling"))))))

;; The loop-backed session transport: the driver loop owns the wire, so
;; there is nothing to write, flush, read, or close here. A read parks on
;; the wake event and reports progress; teardown runs through
;; `abandon-session!`, whose release routes through the loop.
(define (loop-transport)
  (async-transport
   (lambda (_frame) (void))
   void
   (lambda (wake-evt) ((read-waiter) wake-evt) 'woke)
   void))

;; Wrap a loop-minted session handle as the public `session` over the
;; adopted wrapper host: every session verb, vow, and trampoline works on it,
;; with the driver loop as the transport and the drain. The handshake
;; already ran inside the loop's steps, so the session arrives open and the
;; byte pump's tail-resume never applies.
;;
;; `take!` gives up whatever held the handle and returns it, or returns #f when
;; another thread took it, and then so does this. The take and the wrapper's
;; registration on the Host share the drain's atomic section, so the handle always
;; has one owner. Nothing in it blocks.
(define (wrap-loop-session lp take! time-travel?)
  (define m (driver-loop-host lp))
  (with-host-drain m #:idle-silent? #t
    (lambda ()
      (define ptr (take!))
      (define wrapped (and ptr (wrap-taken-session! lp ptr time-travel?)))
      (cond
        [wrapped (values (drain-effects (cdr wrapped) #f #t #f) (car wrapped))]
        [else (values no-drain-effects #f)]))))

;; The wrapper paired with the fires it owes.
(define (wrap-taken-session! lp ptr time-travel?)
  (define m (driver-loop-host lp))
  (define c (build-session m ptr (loop-transport) time-travel?))
  (set-box! (async-connection-tail-resumed? (session-async c)) #t)
  ;; Post-open setup happens between accept (or dial) and serve; the hook
  ;; is how serve tells the loop to start delivering this session's
  ;; inbound (early bytes replay in order). Idempotent on the FFI side.
  ;; The handle is read under the host lock, where every release commits,
  ;; so a session the loop already closed and released is never served.
  (set-box! (async-connection-serve-hook (session-async c))
            (lambda ()
              (with-host-drain m #:allow-released? #t
                (lambda ()
                  (cond
                    [(session-released? c) no-drain-effects]
                    [else
                     ;; Serving releases frames parked behind the handshake
                     ;; and may invoke a hosted behavior before returning.
                     (define-values (callback-failure rc)
                       (call-latching-callbacks
                        (lambda ()
                          (parameterize ([current-deliver-owner m])
                            (glowcap_driver_session_serve (driver-loop-handle lp) ptr)))))
                     (unless callback-failure (check/driver rc))
                     (merge-drain-effects (drain-effects '() #f #t callback-failure)
                                          (loop-drain! m lp))])))))
  ;; The driver closed this session before any wrapper existed, so no
  ;; SESSION_CLOSED projection will retire its handle. Retire it the same
  ;; way, after the lock: a later close or serve then finds it released
  ;; instead of waiting for an event already consumed.
  (define closed (driver-loop-closed-ptrs lp))
  (define terminal (hash-ref closed (session-key ptr) #f))
  (hash-remove! closed (session-key ptr))
  (cons c
        (if terminal
            (list (host-owe! m (note-driver-closed-session!
                                c (and (exn? terminal) terminal))))
            '())))
