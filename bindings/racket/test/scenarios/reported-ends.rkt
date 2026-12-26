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
         (only-in "../../private/session/state.rkt"
                  session-released? session-transport-reported? session-wire-failure)
         "support.rkt")

(define library-partner-abort (test-hook "session/state.rkt" 'library-partner-abort))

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
;; call arrived in the same read, so the library holds it and nobody will run it. Giving
;; the session up abandons that call, so the caller sees only why the dial failed.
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
  (expect (and (exn:fail:glowcap? raised)
               (= (exn:fail:glowcap-code raised) ERR-TIMEOUT)
               (zero? (exn:fail:glowcap-secondary-count raised)))
          (format "a failed dial raises its own failure alone: ~s" raised))
  (expect (null? journal) (format "the journal reports an abandoned call: ~s" journal)))
(let ()
  (define stop (with-handlers ([exn:break? values]) (break-thread (current-thread)) (sleep 1)))
  (define-values (raised journal) (abandon-dial-over-held-call stop))
  (expect (eq? raised stop) (format "a broken dial raises its break: ~s" raised))
  (expect (null? journal) (format "the journal reports an abandoned call: ~s" journal)))
(printf "racket test OK: a failed dial abandons the input its session still held\n")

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

;; Section: a session the Host dialed for itself fails. No caller holds it, so the Host
;; keeps the failure once as an action's, and neither a later verb nor the Host's close
;; raises it.
(let ()
  (define exporter (make-host (crypto-random-bytes 32)))
  (define dialer (make-host (crypto-random-bytes 32)))
  (define-values (calls-in calls-out) (make-pipe))
  (define-values (replies-in replies-out) (make-pipe))
  (host-publish exporter "svc" void)
  (define accepting
    (thread
     (lambda ()
       (with-handlers ([exn:fail? void])
         (session-serve
          (establish-accepted-session exporter "tcp" "127.0.0.1:9018"
                                      (port-transport calls-in replies-out)
                                      #:designator-scheme DESIGNATOR-SCHEME-ADDRESS
                                      #:verified-channel-key #f))))))
  (define dialed #f)
  (define connector
    (make-byte-connector
     (list TRANSPORT-TCP)
     (lambda (m loc timeout-ms _introducer pending)
       (set! dialed
             (establish-dialed-locator-session m loc (port-transport replies-in calls-out)
                                               #:verified-channel-key #f
                                               #:pending-dial pending
                                               #:handshake-timeout-ms timeout-ms))
       dialed)))
  (define fetched
    (within 5 "a capability from a session the Host dials"
            (lambda ()
              (host-enliven dialer "ocapn://127.0.0.1%3A9018.tcp/s/c3Zj" #:connector connector))))
  (when (exn? fetched) (raise fetched))
  (sync-idle!)
  (expect (null? (host-take-failures! dialer)) "a session the Host dialed starts clean")
  (write-bytes #"not a frame" replies-out)
  (sync-idle!)
  (expect (session-released? dialed) "a malformed frame ends the session the Host dialed")
  (define kept (host-take-failures! dialer))
  (expect (equal? (map failure-event-operation kept) '("host.action"))
          (format "the failure of a session the Host dialed is one record: ~s" kept))
  (expect (regexp-match? #rx"MalformedFrame" (failure-event-primary-message (car kept)))
          (format "the record says why: ~s" kept))
  (define echo (host-spawn dialer (lambda (_method n) n)))
  (expect (equal? (host-send dialer echo 'echo 3) 3) "another call of that Host answers")
  (define closed (within 5 "closing a Host whose dial failed" (lambda () (host-close! dialer))))
  (expect (void? closed) (format "a failed dial does not fail its Host: ~s" closed))
  (void (within 5 "closing the exporter" (lambda () (host-close! exporter))))
  (expect (sync/timeout 5 accepting) "the exporter's serve returns"))
(printf "racket test OK: the failure of a session the Host dialed is on its list once\n")

;; Section: the partner's abort cannot be read when its session is released. The library
;; alone says whether a session failed, so its Host keeps that failure once, beside any the
;; session has. Whoever asks for the abort is told.
(for ([failed? (in-list '(#f #t))])
  (define r (open-rig void))
  (define c (rig-accepted r))
  (define library-read (unbox library-partner-abort))
  (when failed? ((rig-end-stream! r) #"9:ab"))
  (set-box! library-partner-abort (lambda _arguments (values ERR-INVALID-ARGUMENT #f 0 0)))
  (define outcome
    (within 5 "a session whose partner abort is unread"
            (lambda () (if failed? (session-serve c) (session-close! c)))))
  (set-box! library-partner-abort library-read)
  (define failure (unbox (session-wire-failure c)))
  (cond
    [failed?
     (expect (and (eq? outcome failure)
                  (exn:fail:glowcap? failure)
                  (equal? (abort-info-error-name (exn:fail:glowcap-abort failure)) "TruncatedFrame")
                  (zero? (exn:fail:glowcap-secondary-count failure)))
             (format "an unread partner abort is no consequence of a failure: ~s" failure))]
    [else
     (expect (and (void? outcome) (not failure))
             (format "an unread partner abort fails no session: ~s" (or failure outcome)))])
  (define kept (host-take-failures! (rig-exporter r)))
  (expect (equal? (map (lambda (each)
                         (list (failure-event-operation each) (failure-event-primary-result each)))
                       kept)
                  (list (list "host.release" ERR-INVALID-ARGUMENT)))
          (format "an unread partner abort is one record of its Host: ~s" kept))
  (define asked (with-handlers ([exn:fail? values]) (session-partner-abort c)))
  (expect (and (exn:fail:glowcap? asked) (= (exn:fail:glowcap-code asked) ERR-INVALID-ARGUMENT))
          (format "asking for an unread partner abort says why: ~s" asked))
  (close-rig! r))
(printf "racket test OK: a partner abort that cannot be read is kept by its Host\n")
