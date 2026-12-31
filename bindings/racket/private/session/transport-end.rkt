#lang racket/base
;; Internal: how this side ends the byte channel of a session. It closes the channel
;; once, it bounds how long that waits for the partner, and it tells the library that
;; the transport is over before it touches the channel, so what the channel then raises
;; never stands ahead of the failure the library names.

(require ffi/unsafe/atomic
         "../constants.rkt"
         "../ffi-host.rkt"
         "../errors.rkt"
         (only-in "../turn.rkt" park)
         "../atomic.rkt"
         "../async.rkt"
         "../claim.rkt"
         "../kept-thread.rkt"
         "../host/state.rkt"
         "outbound.rkt"
         "state.rkt"
         "verdict.rkt")

(provide arm-session-close-deadline!
         pressure-close-after-flush?
         report-before-close!
         close-session-transport!
         loop-owner-failed!)

;; Only a successful final closing pass asks this query. Diagnostics do not
;; establish whether a terminal frame was committed and flushed.
(define (pressure-close-after-flush? c)
  (with-handlers ([raised-failure?
                   (lambda (error) (record-session-wire-consequence! c error) #f)])
    (call-with-host/allow-released
     (session-host c)
     (lambda ()
       (and (not (session-released? c))
            (not (unbox (host-released? (session-host c))))
            (= 1 (glowcap_host_session_pressure_abort_flushed (session-ptr c))))))))

;; How long a closing session waits for its partner to read. Every close takes the
;; library's bound, and a test sets a shorter one.
(define current-transport-close-ms (make-parameter HOST-TRANSPORT-CLOSE-MS))

;; Bound how long a closing session waits for its partner to read. The
;; writer's last pass and the transport's own close both wait on that partner,
;; so the wait ends after `timeout-ms`. The first call arms it, and the transport
;; closing disarms it. A loop-backed session's driver keeps the same deadline.
;; Host close waits on this thread, so it outlives the caller that armed it, and
;; arming starts it in one atomic section. Returns whether this call armed it.
(define (arm-session-close-deadline! c [timeout-ms (current-transport-close-ms)])
  (define wait (close-wait (make-semaphore 0) #f))
  (define (run)
    (unless (park 'session-close! #:ms timeout-ms (semaphore-peek-evt (close-wait-done wait)))
      (dynamic-wind
       void
       (lambda () (abort-overdue-close! c wait))
       (lambda () (semaphore-post (close-wait-done wait))))))
  (call-as-atomic
   (lambda ()
     (and (not (host-loop-of (session-host c)))
          (box-cas-strong! (session-close-deadline c) #f wait)
          (thread? (kept-thread run))))))

;; Report that the transport of `c` ended `how`, without draining what the report queues.
;; The caller goes on to close the channel, and a listener among those effects may wait
;; for that close, so they are left to the drain that releases the session. `also` runs
;; in the same atomic section. A session already released has nothing left to report to.
(define (report-before-close! c [how TRANSPORT-ABANDONED] [error #f] #:also [also void])
  (define m (session-host c))
  (call-with-host/allow-released
   m
   (lambda ()
     (call-as-atomic
      (lambda ()
        (also)
        (cond
          [(not (or (session-released? c) (unbox (host-released? m))))
           (report-transport-closed! c #:end how #:error error)
           (host-bump-progress! m)]
          [error (record-session-wire-consequence! c error)]))))))

;; End the transport of a close that missed its deadline. The report and the failure kept
;; in `wait` share one section and come before the abort can fail a write, so the library
;; hears of the deadline and of nothing after it. The failure names what did not finish:
;; the transport's own close, the output still being written, or the work the session
;; runs once its output is written.
(define (abort-overdue-close! c wait)
  (define failure
    (make-glowcap-error
     ERR-TIMEOUT
     (cond
       [(claim-taken? (session-transport-close-claim c))
        "the channel did not finish closing before its deadline"]
       [(outbound-settled? (session-outbound c))
        "the session's remaining work, such as a listener, did not finish before its close deadline"]
       [else "the session's queued output was not written before its close deadline"])))
  (report-before-close! c TRANSPORT-WRITE-FAILED failure
                        #:also (lambda () (set-close-wait-missed! wait failure)))
  (define transport (async-connection-transport (session-async c)))
  (when (abortable-transport? transport)
    (with-handlers ([raised-failure?
                     (lambda (error) (record-session-wire-consequence! c error))])
      ((abortable-transport-abort! transport))))
  (close-session-transport! c))

;; Close the physical byte channel exactly once. A close refusal is terminal
;; evidence, but never skips FFI retirement or replaces an earlier cause. The
;; closing thread holds `transport-close-claim` until the close has returned. A
;; killed closer gives it up to the next caller, which the armed deadline becomes
;; if nobody else comes.
(define (close-session-transport! c #:after-abort? [after-abort? #f])
  (set-box! (session-closing-state c) #t)
  (outbound-stop! (session-outbound c))
  (arm-session-close-deadline! c)
  (define claim (session-transport-close-claim c))
  (parameterize-break #f
    (when (take-claim! claim)
      (with-handlers ([raised-failure?
                       (lambda (error) (record-session-wire-consequence! c error))])
        (define tr (async-connection-transport (session-async c)))
        (dynamic-wind
         void
         (lambda ()
           (when (and after-abort? (terminal-tcp-transport? tr))
             (drain-pressure-input! c tr)))
         (lambda () ((async-transport-close! tr)))))
      ;; Only the closer posts, so a kill must not separate the two.
      (call-as-atomic
       (lambda ()
         (finish-claim! claim)
         (define wait (unbox (session-close-deadline c)))
         (when wait (semaphore-post (close-wait-done wait))))))))

;; Stop future protocol readers, wake the current one and take that same
;; claim before discarding. The armed deadline aborts the TCP custodian and
;; wakes a closer still waiting for the claim, so no new timeout is started.
(define (drain-pressure-input! c tr)
  (define ac (session-async c))
  (call-as-atomic (lambda () (set-box! (session-read-ended? c) #t)))
  (host-bump-progress! (session-host c))
  ((terminal-tcp-transport-finish-writes! tr))
  (define reader (async-connection-reader ac))
  (define done (semaphore-peek-evt (close-wait-done (unbox (session-close-deadline c)))))
  (let loop ()
    (unless (session-deadline-missed? c)
      (define gate (take-or-watch-claim! reader))
      (cond
        [(evt? gate) (park 'session-close gate done) (loop)]
        [else
         (dynamic-wind void
                       (lambda () (unless (session-deadline-missed? c)
                                    ((terminal-tcp-transport-discard-input! tr))))
                       (lambda () (reopen-claim! reader)))]))))

;; Retire a loop-backed shell after its loop can no longer project events.
;; Driver release owns the C allocation; this only completes Racket waiters.
(define (loop-owner-failed! c error)
  (define ac (session-async c))
  (set-box! (async-connection-closed? ac) #t)
  (set-box! (async-connection-released? ac) #t)
  (set-box! (session-release-pending? c) #f)
  (set-box! (session-closing-state c) #t)
  (record-session-wire-failure! c error)
  (close-session-transport! c)
  (host-bump-progress! (session-host c)))
