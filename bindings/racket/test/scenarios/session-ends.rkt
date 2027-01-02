#lang racket/base
;; Which failure a session ends with when its transport ends. The library decides from
;; how the transport ended, and the session raises that failure and no other.

(require (only-in ffi/unsafe ptr-equal?)
         racket/random
         "../../glowcap.rkt"
         "../../private/session.rkt"
         "../../private/host.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         (only-in "../../private/ffi-host.rkt" glowcap_host_session_close)
         (only-in "../../private/async.rkt" port-transport)
         (only-in "../../private/host/state.rkt" call-with-host host-bump-progress! host-retry-tick
                  monotonic-ms)
         (only-in "../../private/pump.rkt" feed-bytes! handle-transport-loss!)
         (only-in "../../private/session/establish.rkt" establish-accepted-session)
         (only-in "../../private/session/outbound.rkt"
                  outbound-close-delivered? outbound-request! outbound-written-state)
         (only-in "../../private/session/state.rkt" session-outbound session-ptr session-released?
                  session-wire-failure)
         "support.rkt")

(define current-memory-retry-ms (test-hook "action.rkt" 'current-memory-retry-ms))
(define current-transport-close-ms
  (test-hook "session/transport-end.rkt" 'current-transport-close-ms))
(define host-take-outbound (test-hook "session/write.rkt" 'host-take-outbound))

(define read-error (make-glowcap-error ERR-IO "the read failed"))
(define close-error (make-glowcap-error ERR-IO "the transport's close failed"))

;; Whether `failure` is the one the library ended the session with, called `name`, and
;; its consequences are the `count` that `code` starts.
(define (session-failure? failure name [code #f] [count 0])
  (and (exn:fail:glowcap? failure)
       (= (exn:fail:glowcap-code failure) ERR-SESSION)
       (exn:fail:glowcap-abort failure)
       (equal? (abort-info-error-name (exn:fail:glowcap-abort failure)) name)
       (equal? (exn:fail:glowcap-secondary-code failure) code)
       (= (exn:fail:glowcap-secondary-count failure) count)))

;; A call its partner never answers holds a finishing close open.
(define (finish-waiting-for-answer! r [finish! finish-session!])
  (define c (rig-accepted r))
  (define silent (fetch-while-serving c (rig-dialed r) "silent"))
  (define call (session-send-promise c silent 'wait))
  (session-flush! c)
  (define result (box 'unfinished))
  (define closing
    (thread
     (lambda ()
       (set-box! result (with-handlers ([exn? values]) (finish! r))))))
  (sync-idle!)
  (values silent call closing result))

(define (finish-session! r)
  (session-close! (rig-accepted r) #:pending 'finish #:grace-ms #f))
(define (finish-host! r)
  (host-close! (rig-exporter r) #:pending 'finish #:grace-ms #f))
;; Only the library knows of this one.
(define (finish-in-library! r)
  (define c (rig-accepted r))
  (call-with-host
   (rig-exporter r)
   (lambda ()
     (check/host (glowcap_host_session_close
                  (session-ptr c) (close-options 'finish 'finish #f) (monotonic-ms))))))

(define (fail-reads! r)
  (set-box! (rig-on-read r) (lambda () (raise read-error)))
  (host-bump-progress! (rig-exporter r)))

;; Answer `code` to the next `count` takes of a frame of `c`, and return a procedure that
;; says when they came, newest first.
(define library-take (unbox host-take-outbound))
(define (fail-takes! c code count)
  (define failing (session-ptr c))
  (define takes '())
  (set-box! host-take-outbound
            (lambda (ptr frame prefix capacity)
              (cond
                [(and (ptr-equal? ptr failing) (< (length takes) count))
                 (set! takes (cons (current-inexact-monotonic-milliseconds) takes))
                 (values code 0)]
                [else (library-take ptr frame prefix capacity)])))
  (lambda () takes))

;; Section: a read fails on an open session that holds nothing. The read's own error is
;; the session's, with no consequence.
(let ()
  (define r (open-rig void))
  (define-values (serving served) (serve-accepted r))
  (sync-idle!)
  (fail-reads! r)
  (expect (sync/timeout 5 serving) "the serve of a failed read returns")
  (expect (eq? (unbox served) read-error)
          (format "a failed read is its open session's error: ~s" (unbox served)))
  (close-rig! r))
(printf "racket test OK: a failed read is the error of its open session\n")

;; Section: the partner's stream stops inside a frame, on an open session and inside the
;; hello. Nothing raised, so the library names the failure.
(let ()
  (define r (open-rig void))
  (feed-bytes! (rig-accepted r) #"9:ab")
  ((rig-end-stream! r))
  (define served (within 5 "a serve cut short" (lambda () (session-serve (rig-accepted r)))))
  (expect (session-failure? served "TruncatedFrame")
          (format "a stream cut inside a frame fails its session: ~s" served))
  (close-rig! r))
(let ()
  (define m (make-host (crypto-random-bytes 32)))
  (define opened
    (within 5 "a hello cut short"
            (lambda ()
              (establish-accepted-session m "tcp" "127.0.0.1:9015"
                                          (port-transport (open-input-bytes #"9:ab")
                                                          (open-output-bytes))
                                          #:designator-scheme DESIGNATOR-SCHEME-ADDRESS
                                          #:verified-channel-key #f))))
  (expect (session-failure? opened "TruncatedFrame")
          (format "a hello cut inside a frame fails its opener: ~s" opened))
  (within 5 "the Host close after a cut hello" (lambda () (host-close! m))))
(printf "racket test OK: a stream that stops inside a frame fails its session\n")

;; Section: this side ends the session while a frame is still arriving, by a close and by
;; giving up a slow handshake. The partner's stream did not stop, so nothing reads as cut.
(let ()
  (define r (open-rig void))
  (feed-bytes! (rig-accepted r) #"9:ab")
  (define closed
    (within 5 "a close inside a frame" (lambda () (session-close! (rig-accepted r)))))
  (expect (void? closed) (format "a close inside a frame is clean: ~s" closed))
  (close-rig! r))
(let ()
  (define m (make-host (crypto-random-bytes 32)))
  (define-values (hello-in hello-out) (make-pipe))
  (write-bytes #"9:ab" hello-out)
  (define opened
    (within 5 "a slow hello"
            (lambda ()
              (establish-accepted-session m "tcp" "127.0.0.1:9016"
                                          (port-transport hello-in (open-output-bytes))
                                          #:designator-scheme DESIGNATOR-SCHEME-ADDRESS
                                          #:verified-channel-key #f
                                          #:handshake-timeout-ms 50))))
  (expect (and (exn:fail:glowcap? opened)
               (= (exn:fail:glowcap-code opened) ERR-TIMEOUT)
               (zero? (exn:fail:glowcap-secondary-count opened)))
          (format "a hello that arrives too slowly only times out: ~s" opened))
  (within 5 "the Host close after a slow hello" (lambda () (host-close! m))))
(printf "racket test OK: a session this side ends inside a frame is not cut\n")

;; Section: this side lets go of a transport that had not failed, inside a frame, on an
;; open session. That abandons what the session held and is no failure.
(let ()
  (define r (open-rig void))
  (feed-bytes! (rig-accepted r) #"9:ab")
  (define outcome
    (within 5 "letting a transport go"
            (lambda () (handle-transport-loss! (rig-accepted r)))))
  (expect (void? outcome) (format "letting a transport go is no failure: ~s" outcome))
  (expect (session-released? (rig-accepted r)) "a transport let go releases its session")
  (close-rig! r))
(printf "racket test OK: a transport this side lets go is no failure\n")

;; Section: the partner's stream stops inside a frame while a finishing close waits for an
;; answer. The close owes nothing more, so the partial frame counts for nothing.
(let ()
  (define r (open-rig void))
  (define-values (silent call closing result) (finish-waiting-for-answer! r))
  (feed-bytes! (rig-accepted r) #"9:ab")
  (define-values (serving served) (serve-accepted r))
  ((rig-end-stream! r))
  (expect (sync/timeout 5 closing) "a finish whose partner is gone returns")
  (expect (void? (unbox result)) (format "a cut under a finish is clean: ~s" (unbox result)))
  (expect (sync/timeout 5 serving) "the serve of a finish whose partner is gone returns")
  (expect (and silent call #t) "the call was collected early")
  (close-rig! r))
(printf "racket test OK: a stream cut under a finish that owes nothing is clean\n")

;; Section: a serve fails without its transport failing, here over an answer that has no
;; wire form, while a finishing close still owes the partner a reply it is not reading.
;; The serve lets the transport go at once, whoever began the finish. The reply that was
;; lost is a consequence of the serve's failure.
(for ([finish! (in-list (list finish-session! finish-host! finish-in-library!))])
  (define r
    (open-rig (lambda (exporter)
                (host-publish exporter "answers"
                              (lambda (method . _args)
                                (if (eq? method 'good) "reply" (current-output-port)))))))
  (define c (rig-accepted r))
  (define answers (fetch-while-serving (rig-dialed r) c "answers"))
  (define-values (silent call closing closed) (finish-waiting-for-answer! r finish!))
  (set-box! (rig-on-write r) (lambda () (park-until-closed r)))
  (define reply (session-send-promise (rig-dialed r) answers 'good))
  (define refused (session-send-promise (rig-dialed r) answers 'bad))
  (session-flush! (rig-dialed r))
  (define-values (serving served) (serve-accepted r))
  (expect (sync/timeout 2 serving) "a failed serve waited for its output")
  (expect (sync/timeout 2 closing) "the finishing close returns")
  (define failure (unbox served))
  (expect (and (exn:fail:glowcap? failure)
               (regexp-match? #rx"unsupported" (exn-message failure))
               (discard-kept? failure (exn:fail:glowcap-code failure) "QueuedOutputDiscarded"))
          (format "a failed serve raises its failure and then the lost reply: ~s" failure))
  ;; A request made in the library alone has nobody to raise it to.
  (expect (if (eq? finish! finish-in-library!)
              (void? (unbox closed))
              (eq? (unbox closed) failure))
          (format "the close the session failed under raises that failure: ~s" (unbox closed)))
  (expect (= (unbox (rig-closes r)) 1) "a failed serve closes its transport once")
  (expect (and silent call reply refused #t) "a call was collected early")
  (close-rig! r))
(printf "racket test OK: a failed serve lets go of a finish that still owes output\n")

;; Section: the Host ends a session for its own failure while no feed is there to see it.
;; A call held for room starts turns that never end, and it runs once the writer has made
;; that room. The serve and the close raise the Host's failure. A read that fails before
;; the transport closes is its consequence, and so is a partner that stops reading until
;; the close deadline, or a transport whose own close fails. A frame that cannot be taken
;; is no failure of the transport, so it adds nothing.
(for ([then (in-list '(ends read-fails unread close-fails take-fails))])
  (define self #f)
  (define r
    (open-rig #:turn-budget 4 #:high-water 4096
              (lambda (exporter)
                (define (work method . _args)
                  (if (eq? method 'bulk) (make-bytes 8192 7) (host-tell exporter self 'spin)))
                (set! self (host-spawn exporter work))
                (host-publish exporter "work" work))))
  (define c (rig-accepted r))
  (define work (fetch-while-serving (rig-dialed r) c "work"))
  (sync-idle!)
  ;; Every call arrives in one read, so the calls behind the first reply are held.
  (define readable (make-semaphore 0))
  (set-box! (rig-on-read r)
            (lambda () (semaphore-wait readable) (set-box! (rig-on-read r) void)))
  (define-values (serving served)
    (parameterize ([current-transport-close-ms
                    (if (eq? then 'unread) 200 (current-transport-close-ms))])
      (serve-accepted r)))
  (sync-idle!)
  (define writable (make-semaphore 0))
  (define (let-writes-go!) (for ([_ (in-range 9)]) (semaphore-post writable)))
  (set-box! (rig-on-write r) (lambda () (semaphore-wait writable)))
  (set-box! (rig-on-close r)
            (lambda ()
              (let-writes-go!)
              (when (eq? then 'close-fails) (raise close-error))))
  (define calls
    (for/list ([method (in-list '(bulk bulk spin))])
      (session-send-promise (rig-dialed r) work method)))
  (session-flush! (rig-dialed r))
  (sync-idle!)
  (semaphore-post readable)
  (sync-idle!)
  (let loop ([writes 0])
    (unless (outbound-close-delivered? (session-outbound c))
      (expect (< writes 12) "the Host never ended the session")
      (semaphore-post writable)
      (sync-idle!)
      (loop (add1 writes))))
  (expect (eq? (unbox served) 'unfinished) "the session ended before its last write")
  (when (eq? then 'read-fails) (fail-reads! r) (sync-idle!))
  (when (eq? then 'take-fails) (fail-takes! c ERR-SESSION +inf.0))
  (unless (eq? then 'unread) (let-writes-go!))
  (expect (sync/timeout 5 serving) "the serve of a session the Host ended returns")
  (define closed (within 5 "closing a session the Host ended" (lambda () (session-close! c))))
  (set-box! host-take-outbound library-take)
  (for ([outcome (in-list (list (unbox served) closed))] [who (in-list '("serve" "close"))])
    (define consequence
      (case then [(ends take-fails) #f] [(unread) ERR-TIMEOUT] [else ERR-IO]))
    (expect (session-failure? outcome "LocalTurnLimitExceeded" consequence (if consequence 1 0))
            (format "the ~a names the Host's failure first, ~a: ~s" who then outcome)))
  (expect (= (length calls) 3) "a call was collected early")
  (close-rig! r))
(printf "racket test OK: a session the Host ended raises the Host's failure\n")

;; Section: the library twice has no memory for the next frame of an open session. The
;; frame is still queued, so the writer takes it again at the retry interval, and the call
;; it carries is answered.
(let ()
  (define retry-ms 20)
  (define r
    (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method n) n)))))
  (define echo (fetch-while-serving (rig-dialed r) (rig-accepted r) "echo"))
  (define-values (serving served) (serve-accepted r))
  (sync-idle!)
  (define takes (fail-takes! (rig-dialed r) ERR-INTERNAL 2))
  (define answer
    (parameterize ([current-memory-retry-ms retry-ms])
      (within 5 "a call whose frame waits for memory"
              (lambda () (session-send (rig-dialed r) echo 'echo 7)))))
  (set-box! host-take-outbound library-take)
  (expect (equal? answer 7) (format "a frame that waited for memory is sent: ~s" answer))
  (define times (takes))
  (expect (and (= (length times) 2) (>= (- (car times) (cadr times)) retry-ms))
          (format "a frame was taken again too soon: ~s" times))
  (expect (not (unbox (session-wire-failure (rig-dialed r))))
          "a frame that waited for memory failed its session")
  (close-rig! r)
  (expect (and (sync/timeout 5 serving) (void? (unbox served))) "the partner's serve is clean"))
(printf "racket test OK: a frame the library had no memory for is taken again\n")

;; Section: the library never has memory for the next frame, and the session is closed. The
;; writer waits on the Host's one timer, and it exits as soon as its transport has closed.
(let ()
  ;; The writer keeps the parameters its session was made under.
  (define r (parameterize ([current-memory-retry-ms 60000]) (open-rig void)))
  (define c (rig-accepted r))
  (define silent (fetch-while-serving c (rig-dialed r) "silent"))
  (sync-idle!)
  (define takes (fail-takes! c ERR-INTERNAL +inf.0))
  ;; A call returns once its frame is written, so this one waits with the writer.
  (define calling
    (thread (lambda () (unfailing (session-send-promise c silent 'wait)))))
  (sync-idle!)
  (expect (= (length (takes)) 1) (format "a frame was taken again early: ~s" (takes)))
  (define tick (unbox (host-retry-tick (rig-exporter r))))
  (expect tick "a refused take waits on a clock of its own")
  (outbound-request! (session-outbound c))
  (sync-idle!)
  (expect (= (length (takes)) 2) "a fresh FLUSH buys exactly one take")
  (expect (eq? tick (unbox (host-retry-tick (rig-exporter r)))) "FLUSH kept the same retry tick")
  (define closed (within 5 "a close over a refused take" (lambda () (handle-transport-loss! c))))
  (set-box! host-take-outbound library-take)
  (sync-idle!)
  (expect (eq? (outbound-written-state (session-outbound c) +inf.0) 'exited)
          (format "a writer outlived its session: ~s" closed))
  (expect (sync/timeout 5 calling) "a call whose frame was never taken returns")
  (close-rig! r))
(printf "racket test OK: the end of a session ends the wait of its writer\n")

;; Section: the library refuses a take without ending the session. The refusal ends it. A
;; call the library could not accept is raised as itself, with no consequence, because
;; nothing was written. Any other refusal is the library's to name when it hears that the
;; transport is abandoned. It names none for this session, so its calls end with the
;; connection and the close is clean.
(for ([code (in-list (list ERR-INVALID-ARGUMENT ERR-BUFFER-TOO-SMALL ERR-BROKEN))]
      [ended-with (in-list (list ERR-INVALID-ARGUMENT ERR-BUFFER-TOO-SMALL ERR-CLOSED))])
  (define r (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method n) n)))))
  (define c (rig-dialed r))
  (define echo (fetch-while-serving c (rig-accepted r) "echo"))
  (sync-idle!)
  (void (fail-takes! c code +inf.0))
  (define sent (within 5 "a call whose take is refused" (lambda () (session-send c echo 'echo 7))))
  (define closed (within 5 "closing after a refused take" (lambda () (session-close! c))))
  (set-box! host-take-outbound library-take)
  (expect (and (exn:fail:glowcap? sent) (= (exn:fail:glowcap-code sent) ended-with))
          (format "a take refused with ~a ends its call: ~s" code sent))
  (expect (if (= code ended-with)
              (and (exn:fail:glowcap? closed)
                   (= (exn:fail:glowcap-code closed) code)
                   (zero? (exn:fail:glowcap-secondary-count closed)))
              (void? closed))
          (format "a take refused with ~a ends its session: ~s" code closed))
  (close-rig! r))
(printf "racket test OK: a refused take ends its session\n")
