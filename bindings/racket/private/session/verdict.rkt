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
         read-last-abort
         capture-feed-refusal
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

;; Tell the library that the transport of `c` ended `how`, a `TRANSPORT-` constant, and
;; record the failure it answers with. Without one, this side let go of a transport that
;; had not failed. `error` is what the transport raised, or #f. The library alone decides
;; whether that error is the session's. The caller holds the Host lock in an atomic
;; section, and the FAIL completions the report queues leave in the Host's next drain.
;;
;; Only the first report asks. After it only a write still in flight can fail, and that
;; failure is the session's. A driver reports for its own sessions.
(define (report-transport-closed! c #:end [how TRANSPORT-ABANDONED] #:error [error #f])
  (define-values (failure consequence)
    (if (or (unbox (session-transport-reported? c)) (host-loop-of (session-host c)))
        (values error #f)
        (ask-session-end! c how error)))
  (for ([each (in-list (list failure consequence))] #:when each)
    (record-session-wire-consequence! c each)))

;; Make the report. Return the failure the session ended with and the consequence of
;; that failure, each #f when there is none. A refused report retired nothing, so the
;; next one asks again.
(define (ask-session-end! c how error)
  (define message #"connection closed")
  (define-values (rc outcome)
    (glowcap_host_session_transport_closed
     (session-ptr c) (pin-immobile message) (bytes-length message)
     how (if (unbox (session-frame-in-hand? c)) 1 0)))
  (cond
    [(not (= rc OK)) (values error (host-failure rc))]
    [else
     (set-box! (session-transport-reported? c) #t)
     (cond
       [(= outcome SESSION-END-CLEAN) (values #f #f)]
       [(= outcome SESSION-END-TRANSPORT) (values error #f)]
       [(= outcome SESSION-END-TRANSPORT-DISCARDED) (values error (session-end-failure c))]
       [(= outcome SESSION-END-SESSION) (values (session-end-failure c) error)]
       [else
        (values error (make-glowcap-error
                       ERR-INTERNAL (format "ABI returned unknown session end: ~a" outcome)))])]))

;; The failure the library ended `c` with, or #f when a refused feed has recorded it.
(define (session-end-failure c)
  (define abort (with-handlers ([raised-failure? values]) (read-last-abort c)))
  (define known (unbox (session-wire-failure c)))
  (cond
    [(not abort)
     (make-glowcap-error ERR-INTERNAL "the library named no failure for the session it ended")]
    [(not (abort-info? abort)) abort]
    [(and (exn:fail:glowcap? known) (exn:fail:glowcap-abort known)) #f]
    [else (aborted-session-failure abort)]))

(define (aborted-session-failure abort)
  (make-glowcap-error ERR-SESSION
                      (format "glowcap error ~a: ~a: ~a" ERR-SESSION
                              (abort-info-error-name abort) (abort-info-message abort))
                      #:abort abort))

;; The feed refusal choreography, split around the host lock. Under the lock
;; (`capture-feed-refusal`): read the typed cause before another verb can
;; clobber the last-error slot. The feed then wakes the writer, which takes the
;; projected op:abort with every frame queued before it, and `feed-outcome!`
;; raises the session's failure once that pass is written or has failed. Returns that
;; failure. A refusal that names no cause records nothing: 'no-memory when the Host took
;; nothing and wants the same input again, or #f when the session was already ending.
;; ERR-CLOSED says only that the session is over, so its failure is the recorded cause.
(define (capture-feed-refusal c rc)
  (define msg (host-last-error))
  (define cause (host-last-error-cause))
  (define abort #f)
  (define diagnostics '())
  (with-handlers ([raised-failure?
                   (lambda (error)
                     (set! diagnostics (cons error diagnostics)))])
    (set! abort (session-last-abort c)))
  (cond
    [(and (= rc ERR-INTERNAL) (not abort) (null? diagnostics)) 'no-memory]
    [(and (= rc ERR-CLOSED) (null? diagnostics))
     (define failure (and abort (aborted-session-failure abort)))
     (when failure (record-session-wire-failure! c failure))
     failure]
    [else (record-feed-refusal! c rc msg cause abort diagnostics)]))

(define (record-feed-refusal! c rc msg cause abort diagnostics)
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
