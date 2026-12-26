#lang racket/base
;; Internal: what the library says of a session that failed. It reads what a feed's answer
;; means, and it reports a lost transport and records the failure the library names for it.
;; Nothing here waits, drains, or ends a session.

(require "../constants.rkt"
         "../ffi-host.rkt"
         "../ffi-shared.rkt"
         "../errors.rkt"
         "../value.rkt"
         "../host/state.rkt"
         "state.rkt")

(provide read-last-abort
         misused-call?
         read-feed-answer!
         report-transport-closed!)

;; The typed cause of this CapTP session's most recent local dispatch failure, or
;; #f. It is the host counterpart of the Zig `Peer.lastAbort`, read through the
;; shared `GlowcapLastAbort` layout. A session that is closing still has its cause. The
;; caller holds the Host lock over a live handle.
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

;; The failure the library ended `c` with.
(define (session-end-failure c)
  (define abort (with-handlers ([raised-failure? values]) (read-last-abort c)))
  (cond
    [(not abort)
     (make-glowcap-error ERR-INTERNAL "the library named no failure for the session it ended")]
    [(not (abort-info? abort)) abort]
    [else
     (make-glowcap-error ERR-SESSION
                         (format "glowcap error ~a: ~a: ~a" ERR-SESSION
                                 (abort-info-error-name abort) (abort-info-message abort))
                         #:abort abort)]))

;; Whether `rc` says that the library could not accept the call itself. The library knows
;; of no failure then, so only this binding can report it. Any other refusal of a session's
;; input or output is named by the report that ends the session.
(define (misused-call? rc)
  (and (memv rc (list ERR-INVALID-ARGUMENT ERR-NULL-POINTER)) #t))

;; What a feed or a resume that answered `rc` means for `c`. The Host took the input, or it
;; wants the same input again for lack of room or of memory, or it takes no more from this
;; session. The report of the transport says what a refusal costs the session, and its own
;; code says nothing. Only a call the Host could not accept is a failure to record here,
;; because the Host knows of none. Call this before another library call replaces the
;; Host's last error.
(define (read-feed-answer! c rc)
  (cond
    [(= rc OK) 'taken]
    [(= rc WOULD-BLOCK) 'no-room]
    [(or (= rc ERR-INTERNAL) (misused-call? rc))
     (define refusal (host-failure rc))
     (define abort (with-handlers ([raised-failure? values]) (read-last-abort c)))
     (cond
       [(abort-info? abort) 'refused]
       [(and (not abort) (= rc ERR-INTERNAL)) 'no-memory]
       [else
        (record-session-wire-failure! c (or abort refusal))
        'refused])]
    [else 'refused]))
