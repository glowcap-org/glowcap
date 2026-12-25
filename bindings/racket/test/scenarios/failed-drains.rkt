#lang racket/base
;; A library drain that fails is the Host's failure. The Host keeps it once and tries
;; again at a fixed interval, no caller hears of it, and only a session that is over
;; has a deadline while it waits.

(require (only-in ffi/unsafe ptr-equal?)
         (only-in racket/random crypto-random-bytes)
         "../../glowcap.rkt"
         (only-in "../../glowcap-tcp.rkt" tcp-locator)
         (only-in "../../private/async.rkt" port-transport)
         "../../private/host.rkt"
         "../../private/session.rkt"
         (only-in "../../private/session/establish.rkt" establish-dialed-locator-session)
         (only-in "../../private/session/state.rkt" session-released?
                  session-wire-failure)
         (only-in "../../private/session/close.rkt" begin-session-close/locked!)
         (only-in "../../private/pump.rkt" feed-bytes!)
         (only-in "../../private/promise.rkt" session-vow-state)
         (only-in "../../private/host/state.rkt" call-with-host host-drain-failing? host-ptr)
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         "support.rkt")

(define current-memory-retry-ms (test-hook "action.rkt" 'current-memory-retry-ms))
(define current-transport-close-ms
  (test-hook "session/transport-end.rkt" 'current-transport-close-ms))
(define host-pump-drain (test-hook "action.rkt" 'host-pump-drain))

;; One Host's drain fails for as many tries as `failures` holds. Every other drain is
;; the library's own. `tries` holds the time of each failed one, newest first. The
;; interval stands in for the library's quarter second, and the bound for its five.
(define library-drain (unbox host-pump-drain))
(define retry-ms 20)
(define close-ms 60)
(define failing-ptr #f)
(define failures 0)
(define tries '())
(define (fail-drains! m count)
  (set! failing-ptr (host-ptr m))
  (set! tries '())
  (set! failures count))
(set-box! host-pump-drain
          (lambda (ptr hooks)
            (cond
              [(and (positive? failures) (ptr-equal? ptr failing-ptr))
               (set! failures (sub1 failures))
               (set! tries (cons (current-inexact-monotonic-milliseconds) tries))
               (values ERR-INTERNAL 0 0)]
              [else (library-drain ptr hooks)])))

(define (await-recovery! m)
  (within 5 "a drain that works again"
          (lambda ()
            (let loop () (when (unbox (host-drain-failing? m)) (sleep 0.005) (loop))))))

(define (expect-one-record! m what)
  (define kept (host-take-failures! m))
  (expect (equal? (map failure-event-operation kept) '("host.drain"))
          (format "~a: its Host keeps one failure: ~s" what kept))
  (expect (and (eq? (failure-event-layer (car kept)) 'binding)
               (eq? (failure-event-scope (car kept)) 'host))
          (format "~a: the failure is the Host's: ~s" what (car kept))))

(define (timed-out? outcome)
  (and (exn:fail:glowcap? outcome) (= (exn:fail:glowcap-code outcome) ERR-TIMEOUT)))

;; A rig whose accepting side answers "echo" with its argument.
(define (open-echo)
  (define r
    (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method n) n)))))
  (values r (fetch-while-serving (rig-dialed r) (rig-accepted r) "echo")))

;; Section: a failing drain holds the CLOSE of a session that a cancel has ended, and bytes
;; arrive for it. The Host refuses them, and that alone ends the reading: the session is
;; released before its CLOSE, and bytes that come after the end are no failure.
(parameterize ([current-memory-retry-ms retry-ms])
  (define-values (r _echo) (open-echo))
  (define c (rig-accepted r))
  (define m (rig-exporter r))
  (call-with-host m
    (lambda ()
      (begin-session-close/locked! c (close-options 'failed-drains 'cancel grace-unspecified))))
  (fail-drains! m +inf.0)
  (define fed (within 5 "bytes after the end" (lambda () (feed-bytes! c #"3:abc"))))
  (define released? (session-released? c))
  (set! failures 0)
  (expect (void? fed) (format "bytes after the end are no failure: ~s" fed))
  (expect released? "a refused feed ends the reading at once")
  (expect (not (unbox (session-wire-failure c))) "bytes after the end fail their session")
  (await-recovery! m)
  (expect-one-record! m "bytes after the end")
  (define closed (within 5 "a close after late bytes" (lambda () (session-close! c))))
  (expect (void? closed) (format "a close after late bytes is clean: ~s" closed))
  (close-rig! r))
(printf "racket test OK: bytes after the end of a session are dropped\n")

(parameterize ([current-memory-retry-ms retry-ms])
  ;; Section: either side's drain fails four times and then works, while the sessions
  ;; stay open. The calls that run meanwhile are answered, and neither session has a
  ;; failure. No try comes sooner than the interval, whatever the callers do.
  (for ([side (in-list (list rig-dialer rig-exporter))]
        [what (in-list '("the calling side" "the answering side"))])
    (define-values (r echo) (open-echo))
    (define-values (serving served) (serve-accepted r))
    (fail-drains! (side r) 4)
    (define replies
      (within 5 "calls over a failing drain"
              (lambda ()
                (for/list ([n (in-range 5)]) (session-send (rig-dialed r) echo 'echo n)))))
    (expect (equal? replies '(0 1 2 3 4)) (format "~a: every call is answered: ~s" what replies))
    (await-recovery! (side r))
    (expect (= (length tries) 4) (format "~a: four drains failed: ~a" what (length tries)))
    (for ([later (in-list tries)] [earlier (in-list (cdr tries))])
      (expect (>= (- later earlier) retry-ms)
              (format "~a: a try came after ~a ms" what (- later earlier))))
    (for ([c (in-list (list (rig-dialed r) (rig-accepted r)))])
      (expect (not (or (session-released? c) (unbox (session-wire-failure c))))
              (format "~a: its session is open: ~s" what (unbox (session-wire-failure c)))))
    (expect-one-record! (side r) what)
    (close-rig! r)
    (expect (sync/timeout 5 serving) "the serve of a closed session returns")
    (expect (void? (unbox served)) (format "~a: the serve is clean: ~s" what (unbox served))))
  (printf "racket test OK: a failed drain is retried and leaves its sessions open\n")

  ;; Section: a try raises instead of answering. It counts as a failed drain, so the next
  ;; try still comes and the call is answered.
  (let ()
    (define-values (r echo) (open-echo))
    (define-values (_serving _served) (serve-accepted r))
    (define failing-drain (unbox host-pump-drain))
    (define raises 3)
    (set-box! host-pump-drain
              (lambda (ptr hooks)
                (cond
                  [(and (positive? raises) (ptr-equal? ptr (host-ptr (rig-dialer r))))
                   (set! raises (sub1 raises))
                   (error "the drain raised")]
                  [else (library-drain ptr hooks)])))
    (define reply
      (within 5 "a call over a drain that raises"
              (lambda () (session-send (rig-dialed r) echo 'echo 7))))
    (set-box! host-pump-drain failing-drain)
    (expect (equal? reply 7) (format "a drain that raises is retried: ~s" reply))
    (expect-one-record! (rig-dialer r) "a drain that raises")
    (close-rig! r))
  (printf "racket test OK: a drain that raises is retried\n")

  ;; Section: a call on one session makes the drain fail, and a later call on another
  ;; session of the same Host answers as if nothing had happened.
  (let ()
    (define-values (r echo) (open-echo))
    (define exporter (make-host (crypto-random-bytes 32)))
    (host-publish exporter "echo" (lambda (_method n) n))
    (define-values (calls-in calls-out) (make-pipe))
    (define-values (replies-in replies-out) (make-pipe))
    (define-values (accepted dialed)
      (establish-pair exporter (rig-dialer r) 9013
                      (port-transport calls-in replies-out) (port-transport replies-in calls-out)))
    (define other (fetch-while-serving dialed accepted "echo"))
    (define serving (thread (lambda () (session-serve accepted))))
    (fail-drains! (rig-dialer r) 2)
    (session-tell (rig-dialed r) echo 'echo 1)
    (expect (= (length tries) 1) "the first call's drain failed")
    (define answer
      (within 5 "a call on the other session" (lambda () (session-send dialed other 'echo 2))))
    (expect (equal? answer 2) (format "the other session answers: ~s" answer))
    (expect-one-record! (rig-dialer r) "two sessions")
    (define closed (within 5 "the close of the other session" (lambda () (session-close! dialed))))
    (expect (void? closed) (format "the other session closes cleanly: ~s" closed))
    (close-rig! r)
    (within 5 "the partner's Host close" (lambda () (host-close! exporter)))
    (expect (sync/timeout 5 serving) "the partner's serve returns"))
  (printf "racket test OK: a failed drain is not reported by another session's call\n")

  ;; Section: the partner ends its stream while the drain fails. The session waits for
  ;; the drain to work, and then ends cleanly with its answer written.
  (let ()
    (define-values (r echo) (open-echo))
    (define reply (session-send-promise (rig-dialed r) echo 'echo "kept"))
    (session-flush! (rig-dialed r))
    (fail-drains! (rig-exporter r) 3)
    ((rig-end-stream! r))
    (define served
      (within 5 "a serve over a failing drain" (lambda () (session-serve (rig-accepted r)))))
    (expect (void? served) (format "an ended stream waits for its Host's drain: ~s" served))
    (expect (= (length tries) 3) (format "three drains failed first: ~a" (length tries)))
    (within 5 "the partner reading its answer"
            (lambda () (with-handlers ([exn:fail? void]) (session-serve (rig-dialed r)))))
    (expect (equal? (session-vow-state reply) '(ok . "kept"))
            (format "the answer is delivered: ~s" (session-vow-state reply)))
    (expect-one-record! (rig-exporter r) "an ended stream")
    (close-rig! r))
  ;; The drain that takes the session's last action fails after it. The next one works
  ;; and has nothing to take, and the session still ends.
  (let ()
    (define-values (r _echo) (open-echo))
    (define exporter (rig-exporter r))
    (define failed? #f)
    (define failing-drain (unbox host-pump-drain))
    (set-box! host-pump-drain
              (lambda (ptr hooks)
                (define-values (rc yielded more) (library-drain ptr hooks))
                (cond
                  [(and (not failed?) (ptr-equal? ptr (host-ptr exporter)) (positive? yielded))
                   (set! failed? #t)
                   (values ERR-INTERNAL yielded more)]
                  [else (values rc yielded more)])))
    ((rig-end-stream! r))
    (define served
      (within 5 "a serve whose last drain failed" (lambda () (session-serve (rig-accepted r)))))
    (set-box! host-pump-drain failing-drain)
    (expect failed? "the last drain failed after it took an action")
    (expect (void? served) (format "the session ends once a drain works: ~s" served))
    (expect-one-record! exporter "a last drain that failed")
    (close-rig! r))
  (printf "racket test OK: an ended stream waits for a drain that recovers\n")

  ;; Section: a session that is over has the transport's close bound while the drain
  ;; keeps failing, and ends with the missed deadline. Its partner ended the stream, or
  ;; the application closed the session or its Host, whose CLOSE stays queued.
  (for ([end (in-list '(stream session host))])
    (parameterize ([current-transport-close-ms close-ms])
      (define-values (r _echo) (open-echo))
      (define exporter (rig-exporter r))
      (define c (rig-accepted r))
      (fail-drains! exporter +inf.0)
      (define start (current-inexact-monotonic-milliseconds))
      (define outcome
        (within 5 (format "the end of a ~a over a failing drain" end)
                (lambda ()
                  (case end
                    [(stream) ((rig-end-stream! r)) (session-serve c)]
                    [(session) (session-close! c)]
                    [else (host-close! exporter)]))))
      (define waited (- (current-inexact-monotonic-milliseconds) start))
      (expect (timed-out? outcome) (format "the ~a end times out: ~s" end outcome))
      (expect (>= waited close-ms) (format "the ~a end waits out its bound: ~a ms" end waited))
      (expect (session-released? c) (format "the ~a end releases the session" end))
      (expect (= (unbox (rig-closes r)) 1) (format "the ~a end closes the transport once" end))
      (expect-one-record! exporter (format "the ~a end" end))
      (set! failures 0)
      (close-rig! r)))
  (printf "racket test OK: a session that is over waits for a failing drain until its deadline\n")

  ;; Section: a handshake keeps its own deadline while the drain keeps failing.
  (let ()
    (define m (make-host (crypto-random-bytes 32)))
    (define-values (in _partner-out) (make-pipe))
    (define-values (_partner-in out) (make-pipe))
    (fail-drains! m +inf.0)
    (define dialed
      (within 5 "a handshake over a failing drain"
              (lambda ()
                (establish-dialed-locator-session m (tcp-locator "127.0.0.1" 9014)
                                                  (port-transport in out)
                                                  #:verified-channel-key #f
                                                  #:handshake-timeout-ms 100))))
    (expect (and (timed-out? dialed) (regexp-match? #rx"handshake within 100ms" (exn-message dialed)))
            (format "the handshake misses its own deadline: ~s" dialed))
    (set! failures 0)
    (within 5 "the Host close after a missed handshake" (lambda () (host-close! m))))
  (printf "racket test OK: a handshake keeps its deadline over a failing drain\n"))

(set-box! host-pump-drain library-drain)
