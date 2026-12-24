#lang racket/base
;; Internal: the Racket-owned state and terminal diagnostic journal for one
;; FFI CapTP Session. Pump, action, and public verbs consume this vocabulary;
;; this leaf owns no FFI protocol decisions.

(require "../constants.rkt"
         "../ffi-host.rkt"
         (only-in "../ffi-shared.rkt" out-immobile bytes<-c)
         (only-in "../value.rkt" partner-abort)
         "../errors.rkt"
         "../atomic.rkt"
         "../async.rkt"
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
         closing-state wire-failure transport-lost? transport-close-started?
         ;; #f until a close is armed, then the semaphore posted once the
         ;; transport has closed.
         close-deadline
         retained-partner-abort))

(define (session-closed? c) (unbox (async-connection-closed? (session-async c))))
(define (session-released? c) (unbox (async-connection-released? (session-async c))))

;; How long a closing byte-fed session waits for its partner to read. A
;; parameter so a test can shorten it.
(define session-close-timeout-ms (make-parameter DRIVER-TRANSPORT-CLOSE-MS))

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

;; The byte path can fail in a callerless action drain. Retain the exact first
;; exception on the Session so the operation that provoked it and both terminal
;; boundaries observe one cause instead of a generic closed wrapper.
(define (record-session-wire-failure! c error)
  (box-cas-strong! (session-wire-failure c) #f error)
  (unbox (session-wire-failure c)))

(define (record-session-outbound-failure! c error)
  (unless (or (session-released? c)
              (unbox (session-transport-close-started? c))
              (unbox (session-transport-lost? c)))
    (record-session-wire-failure! c error)))

(define (raise-session-wire-failure! c)
  (define failure (unbox (session-wire-failure c)))
  (when failure (raise failure)))

;; Bound how long a closing session waits for its partner to read. The
;; writer's last pass and the transport's own close both wait on that partner,
;; so the wait ends at the deadline. The first call arms it, and the transport
;; closing disarms it. A loop-backed session's driver keeps the same deadline.
(define (arm-session-close-deadline! c)
  (define closed (make-semaphore 0))
  (when (and (not (host-loop-of (session-host c)))
             (box-cas-strong! (session-close-deadline c) #f closed))
    (define seconds (/ (session-close-timeout-ms) 1000.0))
    (void
     (thread
      (lambda ()
        (unless (sync/timeout seconds (semaphore-peek-evt closed)) (abort-unread-close! c)))))))

;; End the transport under a write or close the partner never read. A released
;; Host has no session close left to raise the failure, so its journal takes it.
(define (abort-unread-close! c)
  (define failure
    (make-glowcap-error
     ERR-TIMEOUT "the partner did not read the session's close before its deadline"))
  (record-session-wire-failure! c failure)
  (when (unbox (host-released? (session-host c)))
    (host-record-callerless-failure! (session-host c) "session.close" failure #:layer 'binding))
  (define transport (async-connection-transport (session-async c)))
  (when (abortable-transport? transport)
    (with-handlers ([raised-failure?
                     ;; The timeout above stays the reported cause, so this
                     ;; loses only a second failure of the same close.
                     (lambda (error)
                       (record-session-wire-failure! c error)
                       (void))])
      ((abortable-transport-abort! transport))))
  (close-session-transport! c))

;; Close the physical byte channel exactly once. A close refusal is terminal
;; evidence, but never skips FFI retirement or replaces an earlier cause.
(define (close-session-transport! c)
  (set-box! (session-closing-state c) #t)
  (outbound-stop! (session-outbound c))
  (when (box-cas-strong! (session-transport-close-started? c) #f #t)
    (arm-session-close-deadline! c)
    (with-handlers ([raised-failure?
                     (lambda (error)
                       (record-session-wire-failure! c error)
                       (void))])
      ((async-transport-close! (async-connection-transport (session-async c)))))
    (define closed (unbox (session-close-deadline c)))
    (when closed (semaphore-post closed))))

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
