#lang racket/base
;; However a byte-fed session ends, the library hears that the transport is gone before
;; the handle is freed, and what it discarded reaches somebody.

(require racket/random
         "../../glowcap.rkt"
         (only-in "../../glowcap-tcp.rkt" tcp-locator)
         "../../private/session.rkt"
         "../../private/host.rkt"
         "../../private/async.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         (only-in "../../private/promise.rkt" session-vow-listen!)
         (only-in "../../private/session/establish.rkt"
                  abandon-establishment! establish-accepted-session
                  establish-dialed-locator-session)
         (only-in "../../private/session/state.rkt" session-released? session-transport-reported?)
         "support.rkt")

;; Section: a close whose frames were all written reports too, on the side that asked
;; for it and on a session its Host closes.
(let ()
  (define r (open-rig void))
  (define-values (serving _served) (serve-accepted r))
  (expect (void? (within 3 "an ordinary close" (lambda () (session-close! (rig-accepted r)))))
          "an ordinary close is clean")
  (expect (sync/timeout 3 serving) "the serve of a closed session returns")
  (close-rig! r)
  (for ([c (in-list (list (rig-accepted r) (rig-dialed r)))]
        [which (in-list '("closed" "Host-closed"))])
    (expect (session-released? c) (format "a ~a session is released" which))
    (expect (unbox (session-transport-reported? c))
            (format "a ~a session was released without its report" which))))
(printf "racket test OK: an ordinary close reports its transport before the release\n")

;; Section: a dial fails after the handshake opened its session. The partner's first
;; call arrived in the same read, so the library holds it and nobody will run it. The
;; caller sees the failure with that call as its consequence. A break has no room for
;; one, so the runtime failure journal names the call.
(define (abandon-dial-over-held-call failure)
  (define-values (calls-in calls-out) (make-pipe))
  (define-values (replies-in replies-out) (make-pipe))
  (define exporter (make-host (crypto-random-bytes 32)))
  (define dialer (make-host (crypto-random-bytes 32)))
  (void
   (thread
    (lambda ()
      (with-handlers ([exn:fail? void])
        (define accepted
          (establish-accepted-session exporter "tcp" "127.0.0.1:9013"
                                      (port-transport calls-in replies-out)
                                      #:designator-scheme DESIGNATOR-SCHEME-ADDRESS
                                      #:verified-channel-key #f))
        (session-fetch accepted "anything")))))
  (define ports (port-transport replies-in calls-out))
  (define dialed
    (establish-dialed-locator-session
     dialer (tcp-locator "127.0.0.1" 9013)
     (async-transport
      (async-transport-write-frame! ports)
      (async-transport-flush! ports)
      ;; The partner's hello and its call are both here once every thread rests.
      (lambda (wake) (sync-idle!) ((async-transport-read-some! ports) wake))
      (async-transport-close! ports))
     #:verified-channel-key #f))
  (void (take-runtime-failures!))
  (define raised (abandon-establishment! dialed failure))
  (define journal (map failure-event-primary-message (take-runtime-failures!)))
  (expect (session-released? dialed) "a failed dial releases its session")
  ((async-transport-close! ports))
  (for ([m (in-list (list dialer exporter))])
    (define closed (within 5 "a Host close after a failed dial" (lambda () (host-close! m))))
    (expect (void? closed) (format "a failed dial leaves its Host clean: ~s" closed)))
  (values raised journal))
(let ()
  (define-values (raised journal)
    (abandon-dial-over-held-call (make-glowcap-error ERR-TIMEOUT "the dial took too long")))
  (expect (discard-kept? raised ERR-TIMEOUT)
          (format "a failed dial keeps the call it discarded: ~s" raised))
  (expect (null? journal) (format "the journal repeats a call its caller saw: ~s" journal)))
(let ()
  (define stop (with-handlers ([exn:break? values]) (break-thread (current-thread)) (sleep 1)))
  (define-values (raised journal) (abandon-dial-over-held-call stop))
  (expect (eq? raised stop) (format "a broken dial raises its break: ~s" raised))
  (expect (and (= (length journal) 1)
               (regexp-match? #rx"ReceivedInputDiscarded" (car journal)))
          (format "the journal names the call a broken dial discarded: ~s" journal)))
(printf "racket test OK: a failed dial reports the input its session still held\n")

;; Section: listeners end the threads that end an ended stream's session: first the one
;; that flushes, then the one that finishes. The reader is gone as well, so the writer
;; is left to end the session, with the CLOSE that the report queued.
(let ()
  (define r (open-rig void))
  (define c (rig-accepted r))
  (define silent (fetch-while-serving c (rig-dialed r) "silent"))
  (define ended '())
  (for ([_ (in-range 2)])
    (session-vow-listen!
     (session-send-promise c silent 'wait)
     (lambda (_value _broken?)
       (set! ended (cons (current-thread) ended))
       (kill-thread (current-thread)))))
  (session-flush! c)
  ;; A parked write holds the flush until the reader is gone. The thread that sent it
  ;; ends too, so only the session's own threads are left to run the listeners.
  (define writing (make-semaphore 0))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda () (semaphore-post writing) (sync (semaphore-peek-evt writable))))
  (define teller (thread (lambda () (session-tell c silent 'note))))
  (await "the parked write" writing)
  (kill-thread teller)
  (define owner (make-custodian))
  ((rig-end-stream! r))
  (define-values (serving _served) (parameterize ([current-custodian owner]) (serve-accepted r)))
  (await "the end of the stream" (rig-at-end r))
  (sync-idle!)
  (custodian-shutdown-all owner)
  (expect (sync/timeout 5 serving) "the reader ends")
  (semaphore-post writable)
  (sync-idle!)
  (define waited (within 3 "the end of a session its listeners cut short"
                         (lambda () (session-wait-closed c))))
  (expect (void? waited) (format "the ended session is clean: ~s" waited))
  (expect (session-released? c) "the ended session is released")
  (expect (= (length ended) 2) (format "both listeners run: ~a" (length ended)))
  (close-rig! r))
(printf "racket test OK: a session whose finishing threads were ended is still released\n")
