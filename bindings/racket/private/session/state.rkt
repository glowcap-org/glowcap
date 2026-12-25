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
         "../host/state.rkt")

(provide (except-out (all-defined-out) library-partner-abort))

;; A session carries its pump state, vat, Host, FFI handle, the writer that alone
;; writes its frames, and lifecycle barriers. Handoff redemption, routed sends, and
;; the outbound queue remain Host-owned.
(struct session
  (async vat host ffi outbound outbound-frame outbound-prefix
         release-pending?
         closing-state wire-failure read-ended? transport-reported? transport-close-claim
         ;; Whether the writer holds a frame it took and has not flushed. The Host
         ;; stops counting a frame when it is taken, so only the writer knows.
         frame-in-hand?
         ;; #f until a close is armed, then its `close-wait`.
         close-deadline
         retained-partner-abort
         ;; #f for a session some caller asked for. A session the Host dialed for itself
         ;; holds 'unrecorded, then 'recorded once the Host's list has its failure.
         host-dialed))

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

;; Whether this side has begun to end the transport of `c`, by closing it or by
;; aborting a close that missed its deadline. A write that fails after that is this
;; side's doing. The partner ending its own stream excuses no failure.
(define (session-transport-ending? c)
  (or (session-released? c)
      (claim-taken? (session-transport-close-claim c))
      (session-deadline-missed? c)))

;; Whether the close deadline of `c` passed and is what ends its transport.
(define (session-deadline-missed? c)
  (define wait (unbox (session-close-deadline c)))
  (and wait (close-wait-missed wait) #t))

(define (raise-session-wire-failure! c)
  (define failure (unbox (session-wire-failure c)))
  (when failure (raise failure)))

;; Say that the Host dialed `c` for itself, so no caller holds it.
(define (mark-host-dialed! c)
  (void (box-cas-strong! (session-host-dialed c) #f 'unrecorded)))

;; Give `failure`, which ended `c`, to the owner of `c`. Nobody holds a session the Host
;; dialed for itself, so its first failure is one record of its DIAL action. Return
;; whether the Host dialed it.
(define (record-host-dialed-failure! c failure)
  (when (and failure (box-cas-strong! (session-host-dialed c) 'unrecorded 'recorded))
    (host-record-binding-failure! (session-host c) "host.action" failure))
  (and (unbox (session-host-dialed c)) #t))

;; Wait until this session's armed close has ended, and return the failure the session
;; ended with, or #f. A session with no armed close has nothing to wait for. Only Host
;; close calls this.
(define (await-armed-close! c)
  (define wait (unbox (session-close-deadline c)))
  (when wait (park 'session-close! (semaphore-peek-evt (close-wait-done wait))))
  (unbox (session-wire-failure c)))

;; One attempt of the Host to dial for itself. The binding that opens its session stores it
;; here in the section that makes it, so the session has an owner before it is returned.
(struct pending-dial (ticket route-index [session #:mutable]))

;; The library's read of the partner's abort. A test replaces it with one that fails.
(define library-partner-abort (box glowcap_host_session_partner_abort))

;; Read the partner's retained op:abort from a live session handle, or #f when
;; none arrived. The first call reads the message length, and the second copies
;; exactly that many bytes.
(define (read-partner-abort ptr)
  (define-values (rc kind-ptr kind-len message-len)
    ((unbox library-partner-abort) ptr #f 0))
  (cond
    [(= rc WOULD-BLOCK) #f]
    [else
     (check/host rc)
     (define out (out-immobile message-len))
     (define-values (copy-rc _kind _kind-len _len)
       ((unbox library-partner-abort) ptr out message-len))
     (check/host copy-rc)
     (partner-abort (bytes->string/utf-8 (bytes<-c kind-ptr kind-len) #\uFFFD)
                    (bytes->string/utf-8 (bytes<-c out message-len) #\uFFFD))]))

;; Keep the partner abort before an owner release frees the handle that holds
;; it. The caller holds the host lock. A failed read never blocks the release. It is the
;; Host's and no session's, and it is kept in place of the abort for whoever asks.
(define (retain-partner-abort! c)
  (unless (session-released? c)
    (define abort
      (with-handlers ([exn:fail?
                       (lambda (error)
                         (host-record-binding-failure! (session-host c) "host.release" error)
                         error)])
        (read-partner-abort (session-ptr c))))
    (set-box! (session-retained-partner-abort c) abort)))

;; The partner's op:abort kind and diagnostic as a `partner-abort`, or #f when
;; the partner sent none. It stays readable after the session or Host releases.
(define (session-partner-abort c)
  (define (retained)
    (define abort (unbox (session-retained-partner-abort c)))
    (if (exn? abort) (raise abort) abort))
  (call-with-host*
   (session-host c)
   retained
   (lambda ()
     (if (session-released? c)
         (retained)
         (read-partner-abort (session-ptr c))))))

(define (guard-open who c)
  (when (or (session-closing? c) (session-released? c))
    (raise-session-wire-failure! c)
    (raise-glowcap who ERR-CLOSED "connection closed")))

(define (guard-retained who c)
  (when (session-released? c)
    (raise-glowcap who ERR-CLOSED "the session has been released")))

;; Nonzero while the session is open: its keyed handshake has completed and
;; nothing, its own Host included, has ended it.
(define (session-open? c)
  (call-with-host
   (session-host c)
   (lambda ()
     (and (not (session-released? c))
          (= 1 (glowcap_host_session_is_open (session-ptr c)))))))
