#lang racket/base
;; Which failure a session ends with when its transport ends. The library decides from
;; how the transport ended, and the session raises that failure and no other.

(require racket/random
         "../../glowcap.rkt"
         "../../private/session.rkt"
         "../../private/host.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         (only-in "../../private/async.rkt" port-transport)
         (only-in "../../private/host/state.rkt" host-bump-progress!)
         (only-in "../../private/pump.rkt" feed-bytes! handle-transport-loss!)
         (only-in "../../private/session/establish.rkt" establish-accepted-session)
         (only-in "../../private/session/outbound.rkt" outbound-close-delivered?)
         (only-in "../../private/session/state.rkt"
                  current-transport-close-ms session-outbound session-released?)
         "support.rkt")

(define read-error (make-glowcap-error ERR-IO "the read failed"))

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
(define (finish-waiting-for-answer! r)
  (define c (rig-accepted r))
  (define silent (fetch-while-serving c (rig-dialed r) "silent"))
  (define call (session-send-promise c silent 'wait))
  (session-flush! c)
  (define result (box 'unfinished))
  (define closing
    (thread
     (lambda ()
       (set-box! result (with-handlers ([exn? values])
                          (session-close! c #:pending 'finish #:grace-ms #f))))))
  (sync-idle!)
  (values silent call closing result))

(define (fail-reads! r)
  (set-box! (rig-on-read r) (lambda () (raise read-error)))
  (host-bump-progress! (rig-exporter r)))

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
;; wire form, while a finishing close still owes the partner a reply. The reply is written
;; before the transport goes. A partner that never takes it runs the close out of time,
;; and the reply that was lost is a consequence.
(for ([reads? (in-list '(#t #f))])
  (define r
    (open-rig (lambda (exporter)
                (host-publish exporter "answers"
                              (lambda (method . _args)
                                (if (eq? method 'good) "reply" (current-output-port)))))))
  (define c (rig-accepted r))
  (define answers (fetch-while-serving (rig-dialed r) c "answers"))
  (define-values (silent call closing _result) (finish-waiting-for-answer! r))
  (define writing (make-semaphore 0))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda ()
              (semaphore-post writing)
              (if reads? (sync (semaphore-peek-evt writable)) (park-until-closed r))))
  (define reply (session-send-promise (rig-dialed r) answers 'good))
  (define refused (session-send-promise (rig-dialed r) answers 'bad))
  (session-flush! (rig-dialed r))
  (define-values (serving served)
    (parameterize ([current-transport-close-ms (if reads? (current-transport-close-ms) 200)])
      (serve-accepted r)))
  (await "the write of the reply a finishing close owes" writing)
  (when reads?
    (sync-idle!)
    (expect (zero? (unbox (rig-closes r))) "the transport closed over a reply it still owed")
    (semaphore-post writable))
  (expect (sync/timeout 5 serving) "a failed serve returns")
  (expect (sync/timeout 5 closing) "the finishing close returns")
  (define failure (unbox served))
  (expect (exn:fail? failure) (format "the serve raises its failure: ~s" failure))
  (cond
    [reads?
     (define answer (within 5 "the reply" (lambda () (session-await (rig-dialed r) reply))))
     (expect (equal? answer "reply") (format "the partner reads the reply: ~s" answer))]
    [else
     (expect (and (exn:fail:glowcap? failure)
                  (positive? (exn:fail:glowcap-secondary-count failure)))
             (format "the lost reply is a consequence: ~s" failure))])
  (expect (and silent call refused #t) "a call was collected early")
  (close-rig! r))
(printf "racket test OK: a failed serve writes what a finishing close still owes\n")

;; Section: the Host ends a session for its own failure while no feed is there to see it.
;; A call held for room starts turns that never end, and it runs once the writer has made
;; that room. The serve and the close raise the Host's failure, and a read that fails
;; before the transport closes is its consequence.
(for ([read-fails? (in-list '(#f #t))])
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
  (define-values (serving served) (serve-accepted r))
  (sync-idle!)
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r) (lambda () (semaphore-wait writable)))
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
  (when read-fails? (fail-reads! r) (sync-idle!))
  (for ([_ (in-range 9)]) (semaphore-post writable))
  (expect (sync/timeout 5 serving) "the serve of a session the Host ended returns")
  (define closed (within 5 "closing a session the Host ended" (lambda () (session-close! c))))
  (for ([outcome (in-list (list (unbox served) closed))] [who (in-list '("serve" "close"))])
    (expect (if read-fails?
                (session-failure? outcome "LocalTurnLimitExceeded" ERR-IO 1)
                (session-failure? outcome "LocalTurnLimitExceeded"))
            (format "the ~a names the Host's failure, read fails ~a: ~s" who read-fails? outcome)))
  (expect (= (length calls) 3) "a call was collected early")
  (close-rig! r))
(printf "racket test OK: a session the Host ended raises the Host's failure\n")
