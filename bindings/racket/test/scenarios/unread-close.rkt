#lang racket/base
;; One family of the Racket binding's test suite, loadable on its own.

(require racket/random
         racket/tcp
         "../../glowcap-tcp.rkt"
         "../../private/session.rkt"
         "../../private/session/close.rkt"
         "../../private/session/establish.rkt"
         "../../private/session/outbound.rkt"
         "../../private/session/state.rkt"
         "../../private/host.rkt"
         (only-in "../../private/host/state.rkt" host-take-failures!)
         (only-in "../../private/finalizer-diagnostics.rkt" failure-event-primary-message)
         "../../private/async.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         "../../private/tcp-channel.rkt"
         "support.rkt")

;; Run `thunk` on its own thread and return its value or the exception it
;; raised, or fail once it outlasts `seconds`.
(define (within seconds what thunk)
  (define result (make-channel))
  (thread (lambda () (channel-put result (with-handlers ([exn? values]) (thunk)))))
  (define outcome (sync/timeout seconds (wrap-evt result list)))
  (unless outcome (fail (format "~a did not finish within ~a seconds" what seconds)))
  (car outcome))

;; Two Hosts with one byte-fed session between them over real sockets. `use`
;; receives the dialing session, its Host, a far capability, and the thread
;; that reads for the partner. Breaking that thread leaves a live partner that
;; reads nothing.
(define (with-socket-pair deadline-ms use)
  (define listener (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_host port _remote _remote-port) (tcp-addresses listener #t))
  (define exporter (make-host (crypto-random-bytes 32)))
  (define dialer (make-host (crypto-random-bytes 32)))
  (host-publish exporter "sink" (lambda (_method . _args) #t))
  (define accepted-ch (make-channel))
  (thread
   (lambda ()
     (channel-put
      accepted-ch
      (with-handlers ([exn? values])
        (define-values (in out) (tcp-accept listener))
        (establish-accepted-session exporter "tcp" (format "127.0.0.1:~a" port)
                                    (port-transport in out)
                                    #:designator-scheme DESIGNATOR-SCHEME-ADDRESS
                                    #:verified-channel-key #f
                                    #:handshake-timeout-ms 5000)))))
  (parameterize ([session-close-timeout-ms deadline-ms])
    (define dialed
      (establish-dialed-locator-session dialer (tcp-locator "127.0.0.1" port)
                                        (open-tcp-byte-transport "127.0.0.1" port)
                                        #:verified-channel-key #f
                                        #:handshake-timeout-ms 5000))
    (define accepted (channel-get accepted-ch))
    (when (exn? accepted) (raise accepted))
    (define reader
      (thread (lambda () (with-handlers ([exn? void]) (session-serve accepted)))))
    (define sink (within 5 "the fetch" (lambda () (session-fetch dialed "sink"))))
    (when (exn? sink) (raise sink))
    (use dialed dialer sink reader))
  (tcp-close listener)
  (within 5 "the partner's Host close" (lambda () (host-close! exporter))))

(define unread-message #rx"the partner did not read the session's close before its deadline")
(define (timeout-failure? outcome)
  (and (exn:fail:glowcap? outcome)
       (= (exn:fail:glowcap-code outcome) ERR-TIMEOUT)
       (regexp-match? unread-message (exn-message outcome))))

;; Fill the socket until the dialing session's writer waits on the partner.
;; Returns the thread whose tell waits on that writer.
(define (park-writer! dialed sink reader)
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
  (expect (not (sync/timeout 0.3 teller)) "the writer waits on a partner that reads nothing")
  teller)

;; A session close ends at the deadline and names the partner that did not
;; read, and the Host close after it completes.
(with-socket-pair 100
  (lambda (dialed dialer sink reader)
    (void (park-writer! dialed sink reader))
    (define closed (within 3 "the unread session close" (lambda () (session-close! dialed))))
    (expect (timeout-failure? closed) (format "an unread session close times out: ~s" closed))
    (define host-closed (within 3 "the Host close" (lambda () (host-close! dialer))))
    (expect (void? host-closed) (format "the Host close completes: ~s" host-closed))))

;; A Host close with no session close before it returns at once, and the
;; deadline still ends the writer it left parked. The Host's journal keeps the
;; failure, since no close is left to raise it.
(with-socket-pair 100
  (lambda (dialed dialer sink reader)
    ;; With no thread waiting on the writer, only the deadline can end it.
    (kill-thread (park-writer! dialed sink reader))
    (define closed (within 3 "the unread Host close" (lambda () (host-close! dialer))))
    (expect (void? closed) (format "an unread Host close completes: ~s" closed))
    (define writer (session-outbound dialed))
    (within 3 "the parked writer"
            (lambda ()
              (let loop ()
                (unless (eq? (outbound-written-state writer +inf.0) 'exited)
                  (sync/timeout 0.01 never-evt)
                  (loop)))))
    (define failures (map failure-event-primary-message (host-take-failures! dialer)))
    (expect (ormap (lambda (message) (regexp-match? unread-message message)) failures)
            (format "the Host's journal keeps the unread close: ~s" failures))))

;; A partner that reads sees an ordinary close, which disarms the deadline.
(with-socket-pair 5000
  (lambda (dialed dialer sink reader)
    (session-tell dialed sink 'keep (make-bytes (* 512 1024) 7))
    (define closed (within 5 "the read session close" (lambda () (session-close! dialed))))
    (expect (void? closed) (format "a read session closes cleanly: ~s" closed))
    (expect (sync/timeout 0 (semaphore-peek-evt (unbox (session-close-deadline dialed))))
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
  (define transport (open-tcp-byte-transport "127.0.0.1" port))
  (define-values (in out) (tcp-accept listener))
  (define writing
    (thread
     (lambda ()
       (with-handlers ([exn:fail? void])
         ((async-transport-write-frame! transport) (make-bytes (* 64 1024 1024)))))))
  (expect (not (sync/timeout 0.1 writing)) "a write parks on the unread socket")
  ((abortable-transport-abort! transport))
  (expect (sync/timeout 3 writing) "the abort ends the parked write")
  (void (within 3 "the aborted transport's close" (async-transport-close! transport)))
  (for-each tcp-abandon-port (list in out))
  (tcp-close listener))
