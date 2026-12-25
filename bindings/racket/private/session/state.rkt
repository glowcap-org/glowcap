#lang racket/base
;; Internal: the Racket-owned state and terminal diagnostic journal for one
;; FFI CapTP Session. Pump, action, and public verbs consume this vocabulary;
;; this leaf owns no FFI protocol decisions.

(require ffi/unsafe/atomic
         "../constants.rkt"
         "../ffi-host.rkt"
         (only-in "../ffi-shared.rkt" out-immobile bytes<-c)
         (only-in "../value.rkt" partner-abort)
         "../errors.rkt"
         (only-in "../turn.rkt" park)
         "../atomic.rkt"
         "../async.rkt"
         "../claim.rkt"
         "../kept-thread.rkt"
         "../pending-writes.rkt"
         "../host/state.rkt"
         "outbound.rkt")

(provide (all-defined-out))

;; A session carries its pump state, vat, Host, FFI handle, bounded outbound
;; queue, the writer that alone writes it, and lifecycle barriers. Handoff
;; redemption and routed sends remain Host-owned; queue byte accounting lives
;; in `pending-writes.rkt`.
(struct session
  (async vat host ffi pending-writes outbound outbound-frame outbound-prefix
         release-pending? close-result
         closing-state wire-failure read-ended? transport-reported? transport-close-claim
         ;; Whether the application asked for a close that cancels.
         cancelled?
         ;; What a read raised under a finishing close, or #f. It becomes the session's
         ;; failure only if the end of the transport loses output.
         read-failure
         ;; Whether the writer took frames from the Host that it has not flushed.
         frames-in-hand?
         ;; #f until a close is armed, then its `close-wait`.
         close-deadline
         retained-partner-abort))

(define (session-closed? c) (unbox (async-connection-closed? (session-async c))))
(define (session-released? c) (unbox (async-connection-released? (session-async c))))

;; An armed close. `done` is posted once the transport has closed or the
;; deadline has ended it, and `missed` then holds that deadline's failure or #f.
(struct close-wait (done [missed #:mutable]))

;; The FFI handle for a session verb. Release frees it under the Host lock and
;; marks the shell released in that same region, so a caller reading the
;; handle under the lock either gets a live one or ERR-CLOSED. A check made
;; before taking the lock proves nothing: a close on another thread can free
;; the handle while this one waits for the lock.
(define (session-ptr c)
  (when (session-released? c)
    (raise-glowcap 'session ERR-CLOSED "the session has been released"))
  (session-ffi c))
(define (session-closing? c) (unbox (session-closing-state c)))
;; Whether the application asked this session or its whole Host to close, or the
;; session is already ending.
(define (session-close-begun? c)
  (or (session-closing? c) (and (unbox (host-closing (session-host c))) #t)))
;; Whether its close owes no output: the application cancelled this session or its
;; Host, or a finish ran out of its grace period, which the library then cancels.
(define (session-close-cancelled? c)
  (or (unbox (session-cancelled? c))
      (eq? (unbox (host-closing (session-host c))) 'cancel)
      (eqv? (outbound-close-result (session-outbound c)) ERR-TIMEOUT)))

;; The byte path can fail in a callerless action drain. Retain the exact first
;; exception on the Session so the operation that provoked it and both terminal
;; boundaries observe one cause instead of a generic closed wrapper.
(define (record-session-wire-failure! c error)
  (box-cas-strong! (session-wire-failure c) #f error)
  (unbox (session-wire-failure c)))

;; Keep a failure met while ending a session. The session's first failure stays the
;; cause and this one becomes its consequence, or the cause when there is none.
(define (record-session-wire-consequence! c error)
  (call-as-atomic
   (lambda ()
     (define cause (unbox (session-wire-failure c)))
     (cond
       [(not cause) (set-box! (session-wire-failure c) error)]
       [(eq? cause error) (void)]
       [else (set-box! (session-wire-failure c) (retain-cleanup-failure cause error))]))))

;; A write that fails once this side has begun closing the transport is that
;; close's doing. The partner ending its own stream excuses no failure.
(define (record-session-outbound-failure! c error)
  (unless (or (session-released? c) (claim-taken? (session-transport-close-claim c)))
    (record-session-wire-failure! c error)))

(define (raise-session-wire-failure! c)
  (define failure (unbox (session-wire-failure c)))
  (when failure (raise failure)))

;; How long a closing session waits for its partner to read. Every close takes the
;; library's bound, and a test sets a shorter one.
(define current-transport-close-ms (make-parameter DRIVER-TRANSPORT-CLOSE-MS))

;; Bound how long a closing session waits for its partner to read. The
;; writer's last pass and the transport's own close both wait on that partner,
;; so the wait ends after `timeout-ms`. The first call arms it, and the transport
;; closing disarms it. A loop-backed session's driver keeps the same deadline.
;; Host close waits on this thread, so it outlives the caller that armed it, and
;; arming starts it in one atomic section.
(define (arm-session-close-deadline! c [timeout-ms (current-transport-close-ms)])
  (define wait (close-wait (make-semaphore 0) #f))
  (define (run)
    (unless (park 'session-close! #:ms timeout-ms (semaphore-peek-evt (close-wait-done wait)))
      (dynamic-wind
       void
       (lambda () (set-close-wait-missed! wait (abort-overdue-close! c)))
       (lambda () (semaphore-post (close-wait-done wait))))))
  (call-as-atomic
   (lambda ()
     (when (and (not (host-loop-of (session-host c)))
                (box-cas-strong! (session-close-deadline c) #f wait))
       (void (kept-thread run))))))

;; Wait until this session's armed close has ended and return its missed
;; deadline's failure, or #f. A session with no armed close has nothing to wait
;; for. Only Host close calls this, since a session close observes the failure
;; on the session itself.
(define (await-armed-close! c)
  (define wait (unbox (session-close-deadline c)))
  (and wait
       (begin
         (park 'session-close! (semaphore-peek-evt (close-wait-done wait)))
         (close-wait-missed wait))))

;; End the transport of a close that missed its deadline, and return the failure.
;; It names what did not finish: the transport's own close, the output still being
;; written, or the work the session runs once its output is written.
(define (abort-overdue-close! c)
  (define failure
    (make-glowcap-error
     ERR-TIMEOUT
     (cond
       [(claim-taken? (session-transport-close-claim c))
        "the channel did not finish closing before its deadline"]
       [(outbound-settled? (session-outbound c))
        "the session's remaining work, such as a listener, did not finish before its close deadline"]
       [else "the session's queued output was not written before its close deadline"])))
  (record-session-wire-failure! c failure)
  (define transport (async-connection-transport (session-async c)))
  (when (abortable-transport? transport)
    (with-handlers ([raised-failure?
                     (lambda (error) (record-session-wire-consequence! c error))])
      ((abortable-transport-abort! transport))))
  (close-session-transport! c)
  failure)

;; Close the physical byte channel exactly once. A close refusal is terminal
;; evidence, but never skips FFI retirement or replaces an earlier cause. The
;; closing thread holds `transport-close-claim` until the close has returned. A
;; killed closer gives it up to the next caller, which the armed deadline becomes
;; if nobody else comes.
(define (close-session-transport! c)
  (set-box! (session-closing-state c) #t)
  (outbound-stop! (session-outbound c))
  (arm-session-close-deadline! c)
  (define claim (session-transport-close-claim c))
  (parameterize-break #f
    (when (take-claim! claim)
      (with-handlers ([raised-failure?
                       (lambda (error) (record-session-wire-consequence! c error))])
        ((async-transport-close! (async-connection-transport (session-async c)))))
      ;; Only the closer posts, so a kill must not separate the two.
      (call-as-atomic
       (lambda ()
         (finish-claim! claim)
         (define wait (unbox (session-close-deadline c)))
         (when wait (semaphore-post (close-wait-done wait))))))))

;; Retire a loop-backed shell after its loop can no longer project events.
;; Driver release owns the C allocation; this only completes Racket waiters.
(define (loop-owner-failed! c error)
  (define ac (session-async c))
  (set-box! (async-connection-closed? ac) #t)
  (set-box! (async-connection-released? ac) #t)
  (set-box! (session-release-pending? c) #f)
  (set-box! (session-closing-state c) #t)
  (set-box! (session-close-result c) error)
  (record-session-wire-failure! c error)
  (pending-writes-clear! (session-pending-writes c))
  (close-session-transport! c)
  (host-bump-progress! (session-host c)))

;; Read the partner's retained op:abort from a live session handle, or #f when
;; none arrived. The first call reads the message length, and the second copies
;; exactly that many bytes.
(define (read-partner-abort ptr)
  (define-values (rc kind-ptr kind-len message-len)
    (glowcap_host_session_partner_abort ptr #f 0))
  (cond
    [(= rc WOULD-BLOCK) #f]
    [else
     (check/host rc)
     (define out (out-immobile message-len))
     (define-values (copy-rc _kind _kind-len _len)
       (glowcap_host_session_partner_abort ptr out message-len))
     (check/host copy-rc)
     (partner-abort (bytes->string/utf-8 (bytes<-c kind-ptr kind-len) #\uFFFD)
                    (bytes->string/utf-8 (bytes<-c out message-len) #\uFFFD))]))

;; Keep the partner abort before an owner release frees the handle that holds
;; it. The caller holds the host lock. A failed read is recorded on the session
;; and never blocks the release.
(define (retain-partner-abort! c)
  (unless (session-released? c)
    (with-handlers ([exn:fail? (lambda (error) (record-session-wire-failure! c error))])
      (set-box! (session-retained-partner-abort c) (read-partner-abort (session-ptr c))))))

;; The partner's op:abort kind and diagnostic as a `partner-abort`, or #f when
;; the partner sent none. It stays readable after the session or Host releases.
(define (session-partner-abort c)
  (define retained (session-retained-partner-abort c))
  (call-with-host*
   (session-host c)
   (lambda () (unbox retained))
   (lambda ()
     (if (session-released? c)
         (unbox retained)
         (read-partner-abort (session-ptr c))))))

(define (guard-open who c)
  (when (or (session-closing? c) (session-released? c))
    (raise-session-wire-failure! c)
    (raise-glowcap who ERR-CLOSED "connection closed")))

(define (guard-retained who c)
  (when (session-released? c)
    (raise-glowcap who ERR-CLOSED "the session has been released")))

;; Nonzero once the keyed handshake has completed and the session is open.
(define (session-open? c)
  (call-with-host
   (session-host c)
   (lambda ()
     (and (not (session-released? c))
          (= 1 (glowcap_host_session_is_open (session-ptr c)))))))
