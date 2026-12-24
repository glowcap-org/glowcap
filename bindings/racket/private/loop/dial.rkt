#lang racket/base
;; Dial admission and loop-backed Session construction.

(require ffi/unsafe/port
         "../constants.rkt"
         "../ffi-driver.rkt"
         "../driver-failure.rkt"
         "../errors.rkt"
         "../locator.rkt"
         "../async.rkt"
         "../pump.rkt"
         "../action.rkt"
         (combine-in "../host.rkt" "../host/state.rkt")
         (combine-in "../session.rkt" "../session/state.rkt")
         "../transport.rkt"
         "stepper.rkt"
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
;; One guard owns the dial from its admission until the wrapper owns the
;; session. Breaks reach the admitting drain and the parked wait, and nothing
;; between the settled result and the wrapper.
(define (loop-connect-session lp locator-uri [options #f])
  (define m (driver-loop-host lp))
  (define w (loop-dial-waiter (make-semaphore 0) (box #f)))
  (define c-options (operation-options->c 'runtime-connect options))
  (define admitted #f)
  ;; The driver has no verb that cancels an admitted dial. A caller that
  ;; leaves on a break or a failure gives up its waiter under the Host lock, so
  ;; a session the dial opens later is released by the event dispatch, and one
  ;; it already opened is released here.
  (define (abandon-dial!)
    (when admitted
      (call-with-host/terminal
       m
       (lambda ()
         (hash-remove! (driver-loop-dials lp) admitted)
         (define r (unbox (loop-dial-waiter-result w)))
         (when (and r (eq? (car r) 'ok))
           (set-box! (loop-dial-waiter-result w) #f)
           (loop-session-release! lp (cdr r)))))))
  (define caller-breaks? (break-enabled))
  (parameterize-break #f
    (with-handlers ([void (lambda (e) (abandon-dial!) (raise e))])
      (parameterize-break caller-breaks?
        (with-host-drain m
          (lambda ()
            (parameterize-break #f
              (define-values (rc operation-id)
                (call-with-locator-view
                 locator-uri
                 (lambda (view)
                   (glowcap_driver_dial (driver-loop-handle lp) view c-options))))
              (check/driver rc)
              (hash-set! (driver-loop-dials lp) operation-id w)
              (set! admitted operation-id))
            (drain-host-actions! m)))
        (await-dial! lp m w))
      (wrap-loop-session lp (opened-session w) #f))))

;; The session a settled dial opened, or its failure raised.
(define (opened-session w)
  (define r (or (unbox (loop-dial-waiter-result w)) '(closed)))
  (case (car r)
    [(ok) (cdr r)]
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
  ;; the loop descriptor and glowcap's nearest deadline beside the result;
  ;; either wake runs the ordinary drain without a fixed polling cadence.
  (define fd-sema
    (unsafe-file-descriptor->semaphore (driver-loop-fd lp) 'read))
  (unless fd-sema
    (error 'connect "the loop readiness fd cannot be registered for polling"))
  ;; The deadline read takes the Host lock, where loop release commits: a
  ;; release that settled this waiter wins, and an unsettled waiter on a
  ;; released loop ends as closed below.
  (define result-sema (loop-dial-waiter-sema w))
  (let wait ()
    (unless (sync/timeout 0 result-sema)
      (define wait-ms
        (call-with-host/terminal
         m
         (lambda () (and (loop-ffi-live? lp) (loop-step-wait-ms lp)))))
      (when wait-ms
        (define woke
          (if (negative? wait-ms)
              (sync result-sema fd-sema)
              (sync/timeout (/ wait-ms 1000.0) result-sema fd-sema)))
        (unless (eq? woke result-sema)
          (drain-host! m)
          (wait))))))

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
(define (wrap-loop-session lp ptr time-travel?)
  (define m (driver-loop-host lp))
  (define-values (c retire!)
    (call-with-host m
      (lambda ()
        (define c (build-session m ptr (loop-transport) time-travel?))
        (set-box! (async-connection-tail-resumed? (session-async c)) #t)
        ;; Post-open setup happens between accept (or dial) and serve; the hook
        ;; is how serve tells the loop to start delivering this session's
        ;; inbound (early bytes replay in order). Idempotent on the FFI side.
        ;; The handle is read under the host lock, where every release commits,
        ;; so a session the loop already closed and released is never served.
        (set-box! (async-connection-serve-hook (session-async c))
                  (lambda ()
                    (call-with-host*
                     m
                     void
                     (lambda ()
                       (unless (session-released? c)
                         ;; Serving releases frames parked behind the handshake
                         ;; and may invoke a hosted behavior before returning.
                         (define-values (callback-failure rc)
                           (call-latching-callbacks
                            (lambda ()
                              (parameterize ([current-deliver-owner m])
                                (glowcap_driver_session_serve (driver-loop-handle lp) ptr)))))
                         (when callback-failure (raise callback-failure))
                         (check/driver rc))))))
        (define terminal (hash-ref (driver-loop-closed-ptrs lp) (session-key ptr) #f))
        (hash-remove! (driver-loop-closed-ptrs lp) (session-key ptr))
        ;; The driver closed this session before any wrapper existed, so no
        ;; SESSION_CLOSED projection will retire its handle. Retire it the same
        ;; way, after the lock: a later close or serve then finds it released
        ;; instead of waiting for an event already consumed.
        (values c (and terminal (note-driver-closed-session! c (and (exn? terminal) terminal)))))))
  (when retire! (run-drain-effects! m (drain-effects (list retire!) #f #t #f)))
  c)
