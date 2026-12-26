#lang racket/base
;; One family of the Racket binding's test suite, loadable on its own.

(require racket/tcp
         "../../glowcap-tcp.rkt"
         "../../private/session.rkt"
         "../../private/session/close.rkt"
         "../../private/session/outbound.rkt"
         "../../private/session/state.rkt"
         "../../private/session/transport-end.rkt"
         "../../private/host.rkt"
         (only-in "../../private/host/state.rkt" host-take-failures!)
         "../../private/async.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         "support.rkt")

(define current-transport-close-ms
  (test-hook "session/transport-end.rkt" 'current-transport-close-ms))

;; Wait until the socket under `out` takes no more bytes, so a write still under
;; way has parked. The kernel can grow its buffers while they fill, so the socket
;; must stay full for 100 looks in a row.
(define (await-full-socket out)
  (within 10 "filling the unread socket"
          (lambda ()
            (let loop ([full 0])
              (when (< full 100)
                (sleep 0.001)
                (loop (if (sync/timeout 0 out) 0 (add1 full))))))))

(define unread-message #rx"the session's queued output was not written before its close deadline")
(define (timeout-failure? outcome)
  (and (exn:fail:glowcap? outcome)
       (= (exn:fail:glowcap-code outcome) ERR-TIMEOUT)
       (regexp-match? unread-message (exn-message outcome))))

;; Fill the socket until the dialing session's writer waits on the partner.
;; Returns the thread whose tell waits on that writer.
(define (park-writer! dialed sink reader out)
  (break-thread reader)
  (sync/timeout 5 reader)
  (define payload (make-bytes (* 512 1024) 7))
  ;; A tell returns once its bytes are written, so the parked one stays on this
  ;; thread. The close under test ends it with the failure asserted below.
  (define teller
    (thread
     (lambda ()
       (with-handlers ([exn? void])
         (for ([_ (in-range 32)]) (session-tell dialed sink 'keep payload))))))
  (await-full-socket out)
  (expect (thread-running? teller) "the writer waits on a partner that reads nothing")
  teller)

;; A session close ends at the deadline and names the partner that did not
;; read, and the Host close after it completes. Nothing here arms the deadline,
;; so the close itself must. Only the bound it arms is set here, and the bound it
;; takes otherwise is the library's.
(expect (= (current-transport-close-ms) HOST-TRANSPORT-CLOSE-MS)
        "a close takes the library's bound")
(define close-ms 200)
(parameterize ([current-transport-close-ms close-ms])
  (with-socket-pair
    (lambda (dialed dialer sink reader out)
      (void (park-writer! dialed sink reader out))
      (define start (current-inexact-monotonic-milliseconds))
      (define closed
        (within 3 "the unread session close" (lambda () (session-close! dialed))))
      (define waited (- (current-inexact-monotonic-milliseconds) start))
      (expect (timeout-failure? closed) (format "an unread session close times out: ~s" closed))
      (expect (>= waited close-ms) (format "the close waits out its bound: ~a ms" waited))
      (define host-closed (within 3 "the Host close" (lambda () (host-close! dialer))))
      (expect (void? host-closed) (format "the Host close completes: ~s" host-closed)))))

;; A Host close with no session close before it waits for the writer it finds
;; parked, and raises the missed deadline that no session close is left to raise.
(with-socket-pair
  (lambda (dialed dialer sink reader out)
    ;; With no thread waiting on the writer, only the deadline can end it.
    (kill-thread (park-writer! dialed sink reader out))
    (arm-session-close-deadline! dialed 100)
    (define closed (within 3 "the unread Host close" (lambda () (host-close! dialer))))
    (expect (timeout-failure? closed) (format "an unread Host close times out: ~s" closed))
    (define writer (session-outbound dialed))
    (within 3 "the parked writer"
            (lambda ()
              (let loop ()
                (unless (eq? (outbound-written-state writer +inf.0) 'exited)
                  (sleep 0)
                  (loop)))))))

;; A session close whose caller is ended with its custodian still ends at the
;; deadline, so the Host close after it completes.
(with-socket-pair
  (lambda (dialed dialer sink reader out)
    (kill-thread (park-writer! dialed sink reader out))
    (define caller (make-custodian))
    (define closing
      (parameterize ([current-custodian caller])
        (thread
         (lambda ()
           (arm-session-close-deadline! dialed 300)
           (with-handlers ([exn? void]) (session-close! dialed))))))
    (sync-idle!)
    (custodian-shutdown-all caller)
    (expect (sync/timeout 1 closing) "the custodian ends the closing caller")
    (define closed (within 3 "the Host close after an ended closer" (lambda () (host-close! dialer))))
    (expect (or (void? closed) (timeout-failure? closed))
            (format "the Host close after an ended closer completes: ~s" closed))))

;; The deadline's own abort ends the write, and that write fails before the transport
;; closes. The close raises the missed deadline alone.
(let ()
  (define-values (calls-in calls-out) (make-pipe))
  (define-values (replies-in replies-out) (make-pipe))
  (define exporter (make-fresh-host))
  (define dialer (make-fresh-host))
  (host-publish exporter "sink" (lambda _ #t))
  (define ports (port-transport replies-in calls-out))
  (define stalled? #f)
  (define aborted (make-semaphore 0))
  (define-values (accepted dialed)
    (establish-pair
     exporter dialer 9017
     (port-transport calls-in replies-out)
     (abortable-transport
      (lambda (frame)
        (when stalled?
          (semaphore-wait aborted)
          (raise (make-glowcap-error ERR-IO "the aborted write failed")))
        ((async-transport-write-frame! ports) frame))
      (async-transport-flush! ports)
      (async-transport-read-some! ports)
      (async-transport-close! ports)
      ;; Everything the failed write does has run before the abort returns.
      (lambda () (semaphore-post aborted) (sync-idle!)))))
  (define sink (fetch-while-serving dialed accepted "sink"))
  (sync-idle!)
  (set! stalled? #t)
  (void (thread (lambda () (with-handlers ([exn? void]) (session-tell dialed sink 'keep)))))
  (sync-idle!)
  (define closed
    (parameterize ([current-transport-close-ms 50])
      (within 3 "a close whose write is aborted" (lambda () (session-close! dialed)))))
  (expect (timeout-failure? closed) (format "a stalled close times out: ~s" closed))
  (expect (zero? (exn:fail:glowcap-secondary-count closed))
          (format "the aborted write is a second failure: ~s"
                  (exn:fail:glowcap-secondary-name closed)))
  (for ([m (in-list (list dialer exporter))])
    (void (within 3 "a Host close after an aborted write" (lambda () (host-close! m))))))

;; A partner that reads sees an ordinary close, which disarms the deadline.
(with-socket-pair
  (lambda (dialed dialer sink reader out)
    (session-tell dialed sink 'keep (make-bytes (* 512 1024) 7))
    (define closed (within 5 "the read session close" (lambda () (session-close! dialed))))
    (expect (void? closed) (format "a read session closes cleanly: ~s" closed))
    (expect (sync/timeout 0 (semaphore-peek-evt (close-wait-done (unbox (session-close-deadline dialed)))))
            "a read close disarms its deadline")
    (expect (not (unbox (session-wire-failure dialed))) "a read close records no failure")
    (expect (null? (host-take-failures! dialer)) "a read close leaves its Host no failure")
    (define host-closed (within 3 "the Host close" (lambda () (host-close! dialer))))
    (expect (void? host-closed) (format "the Host closes cleanly: ~s" host-closed))))

;; The TCP transport's abort ends a write parked on an unread socket, and the
;; close after it finishes.
(let ()
  (define listener (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_host port _remote _remote-port) (tcp-addresses listener #t))
  (define-values (transport dialed-out) (dial-socket port))
  (define-values (in out) (tcp-accept listener))
  (define writing
    (thread
     (lambda ()
       (with-handlers ([exn:fail? void])
         ((async-transport-write-frame! transport) (make-bytes (* 64 1024 1024)))))))
  (await-full-socket dialed-out)
  (expect (thread-running? writing) "a write parks on the unread socket")
  ((abortable-transport-abort! transport))
  (expect (sync/timeout 3 writing) "the abort ends the parked write")
  (void (within 3 "the aborted transport's close" (async-transport-close! transport)))
  (for-each tcp-abandon-port (list in out))
  (tcp-close listener))
