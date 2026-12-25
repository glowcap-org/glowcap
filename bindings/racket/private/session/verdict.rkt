#lang racket/base
;; Internal: what the library says of a session that failed. It reads the typed cause
;; of a refused feed before another verb can replace it, and it reports a lost transport
;; and records what the library discarded with it. Nothing here waits, drains, or ends a
;; session.

(require racket/string
         "../constants.rkt"
         "../ffi-host.rkt"
         "../ffi-shared.rkt"
         "../errors.rkt"
         "../value.rkt"
         "../host/state.rkt"
         (only-in "../host.rkt" host-close-begun?)
         "state.rkt")

(provide session-close-begun?
         session-last-abort
         capture-feed-refusal
         raise-feed-refusal
         report-transport-closed!)

;; Whether the application asked this session or its whole Host to close, or the
;; session is already ending.
(define (session-close-begun? c)
  (or (session-closing? c) (host-close-begun? (session-host c))))

;; The typed cause of this CapTP session's most recent local dispatch failure, or
;; #f. It is the host counterpart of the Zig `Peer.lastAbort`, read through the
;; shared `GlowcapLastAbort` layout. Session re-exports the name for tests and
;; plumbing.
(define (session-last-abort c)
  (call-with-host
   (session-host c)
   (lambda ()
     (guard-open 'session-last-abort c)
     (read-last-abort c))))

;; The caller holds the Host lock over a live handle.
(define (read-last-abort c)
  (define out (make-GlowcapLastAbort 0 0 #f 0 #f 0 #f 0 #f 0 #f 0 0))
  (define rc (glowcap_host_session_last_abort (session-ptr c) out))
  (cond
    [(= rc WOULD-BLOCK) #f]
    [else (check/host rc) (abort-info<-c out)]))

;; Report that `c` lost its transport, and return whether the library discarded
;; anything with it. The caller is in the locked half of a drain bracket, so terminal
;; FAIL completions drain in order. `read-failure` is what a read raised when that is
;; how the transport ended. It is the session's error, except under a close that lost
;; nothing. What the library discards is its consequence, or the error itself when
;; there is no other.
;;
;; A repeated report would answer the same discard, so only the first one asks. The
;; library refuses a report, without ending the session, only inside a callback or for
;; a transport its driver owns. No callback reaches a locked half, and the driver's
;; sessions skip the report.
(define (report-transport-closed! c #:read-failure [read-failure #f])
  (define asked? (session-close-begun? c))
  (define discard
    (and (not (unbox (session-transport-reported? c)))
         (not (host-loop-of (session-host c)))
         (report-and-read-discard! c)))
  (when (and read-failure (or discard (not asked?)))
    (record-session-wire-failure! c read-failure))
  (when discard (record-session-wire-consequence! c discard))
  (and discard #t))

;; Make the report, and return the failure that names what was discarded, or #f.
(define (report-and-read-discard! c)
  (set-box! (session-transport-reported? c) #t)
  (define message #"connection closed")
  (define rc
    (glowcap_host_session_transport_closed
     (session-ptr c) (pin-immobile message) (bytes-length message)
     (if (unbox (session-frame-in-hand? c)) 1 0)))
  (cond
    [(= rc OK) #f]
    [else
     (define text (host-last-error))
     (define cause (host-last-error-cause))
     ;; tolerant: without its abort record the failure still says what was
     ;; discarded, and only its short name as a consequence is lost.
     (define abort (with-handlers ([raised-failure? (lambda (_) #f)]) (read-last-abort c)))
     (make-glowcap-error rc (failure-display rc text cause) #:abort abort #:cause cause)]))

;; The feed refusal choreography, split around the host lock. Under the lock
;; (`capture-feed-refusal`): read the typed cause before another verb can
;; clobber the last-error slot. The feed then wakes the writer, which takes the
;; projected op:abort with every frame queued before it, and `feed-outcome!`
;; raises once that pass is written. `raise-feed-refusal` only raises and
;; never writes.
(define (capture-feed-refusal c rc)
  (define msg (host-last-error))
  (define cause (host-last-error-cause))
  (define abort #f)
  (define diagnostics '())
  (with-handlers ([raised-failure?
                   (lambda (error)
                     (set! diagnostics (cons error diagnostics)))])
    (set! abort (session-last-abort c)))
  (define base
    (if msg (format "glowcap error ~a: ~a" rc msg) (format "glowcap error ~a" rc)))
  (define detail
    (if (null? diagnostics)
        base
        (format "~a [while projecting refusal: ~a]"
                base
                (string-join
                 (map (lambda (diagnostic)
                        (if (exn? diagnostic)
                            (exn-message diagnostic)
                            (format "~a" diagnostic)))
                      (reverse diagnostics))
                 "; "))))
  (define failure
    (make-glowcap-error rc (if abort
         (format "~a [~a~a: ~a]" detail (abort-info-domain abort)
                 (if (abort-info-kind abort) (format " ~a" (abort-info-kind abort)) "")
                 (abort-info-message abort))
         detail)
      #:abort abort
      #:cause cause))
  (record-session-wire-failure! c failure)
  failure)

(define (raise-feed-refusal refusal)
  (raise refusal))
