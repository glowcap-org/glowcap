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
         "state.rkt")

(provide session-last-abort
         capture-feed-refusal
         raise-feed-refusal
         report-transport-closed!)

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

;; Report that `c` lost its transport. The caller is in the locked half of a drain
;; bracket, so terminal FAIL completions drain in order. What the library discards
;; is recorded in this same section, and a repeated report would answer it again,
;; so only the first one asks. The library refuses a report, without ending the
;; session, only inside a callback or for a transport its driver owns. No callback
;; reaches a locked half, and the driver's sessions skip the report. A read
;; that failed under a finishing close comes first when output is lost with it, whether
;; the library still held that output or the writer did.
(define (report-transport-closed! c)
  (unless (or (unbox (session-transport-reported? c)) (host-loop-of (session-host c)))
    (set-box! (session-transport-reported? c) #t)
    (define message #"connection closed")
    (define rc
      (glowcap_host_session_transport_closed
       (session-ptr c) (pin-immobile message) (bytes-length message)))
    (define read-failure (unbox (session-read-failure c)))
    (when (and read-failure (or (not (= rc OK)) (unbox (session-frames-in-hand? c))))
      (record-session-wire-failure! c read-failure))
    (unless (= rc OK)
      (define text (host-last-error))
      (define cause (host-last-error-cause))
      ;; tolerant: without its abort record the failure still says what was
      ;; discarded, and only its short name as a consequence is lost.
      (define abort (with-handlers ([raised-failure? (lambda (_) #f)]) (read-last-abort c)))
      (record-session-wire-consequence!
       c (make-glowcap-error rc (failure-display rc text cause) #:abort abort #:cause cause)))))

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
