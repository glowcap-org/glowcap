#lang racket/base
;; A dial with no deadline waits on the endpoint's readiness thread alone. When
;; that thread fails, a dial already pending ends with its failure, and so does
;; a dial that starts afterward. A closed endpoint ends both the same way, as
;; closed. A connection's parked read and a parked accept end with the loop's
;; failure too.

(require "../../glowcap-iroh.rkt"
         (only-in "../../private/iroh.rkt"
                  iroh-endpoint-record-failure! iroh-endpoint-pending-dials dial-byte-transport)
         "../../private/constants.rkt"
         (only-in "../../private/errors.rkt" exn:fail:glowcap? exn:fail:glowcap-code)
         (only-in "../../private/iroh/netlayer.rkt" iroh-netlayer-new)
         "support.rkt"
         (only-in racket/udp udp-open-socket udp-bind! udp-addresses udp-close))

;; Wait for the endpoint to register the one dial `dialer` started.
(define (await-pending-dial endpoint dialer)
  (define deadline (+ (current-inexact-milliseconds) 5000))
  (let loop ()
    (unless (= (iroh-endpoint-pending-dials endpoint) 1)
      (expect (thread-running? dialer) "the silent dial ended on its own")
      (expect (< (current-inexact-milliseconds) deadline) "the dial never started")
      (sleep 0.005)
      (loop))))

(let ()
  (define silent (udp-open-socket "127.0.0.1" #f))
  (udp-bind! silent "127.0.0.1" 0)
  (define-values (_addr silent-port _peer _peer-port) (udp-addresses silent #t))
  (define endpoint (open-iroh-endpoint (make-iroh-config IROH-REACH-DIRECT)))
  (define injected (exn:fail "iroh readiness loop failed" (current-continuation-marks)))
  (define (dial-outcome)
    (with-handlers ([exn:fail? values])
      (iroh-endpoint-dial endpoint (make-string 64 #\a) (format "127.0.0.1:~a" silent-port))
      'connected))
  (define pending (box #f))
  (define dialer (thread (lambda () (set-box! pending (dial-outcome)))))
  (await-pending-dial endpoint dialer)
  (void (iroh-endpoint-record-failure! endpoint injected))
  (expect (sync/timeout 5 dialer) "iroh loop failure: the pending dial kept waiting")
  (expect (eq? (unbox pending) injected)
          (format "iroh loop failure: the pending dial ended as ~s" (unbox pending)))
  (define late (box #f))
  (define late-dialer (thread (lambda () (set-box! late (dial-outcome)))))
  (expect (sync/timeout 5 late-dialer) "iroh loop failure: a later dial waited on the dead loop")
  (expect (eq? (unbox late) injected)
          (format "iroh loop failure: a later dial ended as ~s" (unbox late)))
  (kill-thread dialer)
  (kill-thread late-dialer)
  (failing injected
    (iroh-endpoint-close! endpoint))
  (udp-close silent))
(printf "racket test OK: a failed iroh readiness loop ends its dials\n")

(let ()
  (define silent (udp-open-socket "127.0.0.1" #f))
  (udp-bind! silent "127.0.0.1" 0)
  (define-values (_addr silent-port _peer _peer-port) (udp-addresses silent #t))
  (define endpoint (open-iroh-endpoint (make-iroh-config IROH-REACH-DIRECT)))
  (define (start-dial outcome)
    (thread
     (lambda ()
       (set-box! outcome
                 (with-handlers ([exn:fail:glowcap? exn:fail:glowcap-code]
                                 [exn:fail? exn-message])
                   (iroh-endpoint-dial endpoint (make-string 64 #\a)
                                       (format "127.0.0.1:~a" silent-port))
                   'connected)))))
  (define pending (box #f))
  (define dialer (start-dial pending))
  (await-pending-dial endpoint dialer)
  (iroh-endpoint-close! endpoint)
  (expect (sync/timeout 5 dialer) "iroh endpoint close: the pending dial kept waiting")
  (expect (equal? (unbox pending) ERR-CLOSED)
          (format "iroh endpoint close: the pending dial ended as ~s" (unbox pending)))
  (define late (box #f))
  (define late-dialer (start-dial late))
  (expect (sync/timeout 5 late-dialer) "iroh endpoint close: a later dial waited on the closed loop")
  (expect (equal? (unbox late) ERR-CLOSED)
          (format "iroh endpoint close: a later dial ended as ~s" (unbox late)))
  (iroh-endpoint-close! endpoint)
  (udp-close silent))
(printf "racket test OK: a closed iroh endpoint ends its dials\n")

(let ()
  (define config (make-iroh-config IROH-REACH-DIRECT))
  (define server (open-iroh-endpoint config))
  (define client (open-iroh-endpoint config))
  (define injected (exn:fail "iroh readiness loop failed" (current-continuation-marks)))
  (define channel
    (iroh-endpoint-dial client (iroh-endpoint-node-id server)
                        (iroh-endpoint-direct-addresses server)))
  (define (outcome operation) (with-handlers ([exn:fail? values]) (operation)))
  (define read-outcome (box #f))
  (define reader
    (thread (lambda () (set-box! read-outcome (outcome (byte-channel-read channel))))))
  (void (iroh-endpoint-record-failure! client injected))
  (expect (sync/timeout 5 reader) "iroh loop failure: the read kept waiting")
  (expect (eq? (unbox read-outcome) injected)
          (format "iroh loop failure: the read ended as ~s" (unbox read-outcome)))
  (define later (outcome (byte-channel-read channel)))
  (expect (eq? later injected) (format "iroh loop failure: a later read ended as ~s" later))
  (expect (eq? (outcome (lambda () (iroh-endpoint-close! client))) injected)
          "iroh loop failure: close did not report the failure")
  (iroh-endpoint-close! server))
(printf "racket test OK: a failed iroh readiness loop fails its reads\n")

(let ()
  (define endpoint (open-iroh-endpoint (make-iroh-config IROH-REACH-DIRECT)))
  (define injected (exn:fail "iroh readiness loop failed" (current-continuation-marks)))
  (define (start-accept outcome)
    (thread
     (lambda ()
       (set-box! outcome
                 (with-handlers ([exn:fail? values])
                   (iroh-endpoint-accept endpoint)
                   'accepted)))))
  ;; Two parked accepts, so the first must wake its sibling before it raises.
  (define outcomes (list (box #f) (box #f)))
  (define accepters (map start-accept outcomes))
  (expect (not (apply sync/timeout 0.1 accepters)) "iroh loop failure: an accept ended on its own")
  (void (iroh-endpoint-record-failure! endpoint injected))
  (for ([accepter (in-list accepters)] [outcome (in-list outcomes)])
    (expect (sync/timeout 5 accepter) "iroh loop failure: an accept kept waiting")
    (expect (eq? (unbox outcome) injected)
            (format "iroh loop failure: an accept ended as ~s" (unbox outcome))))
  (define late (box #f))
  (expect (sync/timeout 5 (start-accept late)) "iroh loop failure: a later accept kept waiting")
  (expect (eq? (unbox late) injected)
          (format "iroh loop failure: a later accept ended as ~s" (unbox late)))
  (failing injected
    (iroh-endpoint-close! endpoint)))
(printf "racket test OK: a failed iroh readiness loop fails its accepts\n")

;; An endpoint is used long after the call that opened it. Shutting down the
;; custodian that call ran under must not end the readiness thread, because
;; every later dial waits on it.
(let ()
  (define config (make-iroh-config IROH-REACH-DIRECT))
  (define server (open-iroh-endpoint config))
  (define opener (make-custodian))
  (define client (parameterize ([current-custodian opener]) (open-iroh-endpoint config)))
  (custodian-shutdown-all opener)
  (define outcome (box #f))
  (define dialer
    (thread
     (lambda ()
       (set-box! outcome
                 (with-handlers ([exn:fail? values])
                   (iroh-endpoint-dial client (iroh-endpoint-node-id server)
                                       (iroh-endpoint-direct-addresses server))
                   'connected)))))
  (define ended? (sync/timeout 10 dialer))
  (kill-thread dialer)
  (expect ended? "a dial waited on a readiness thread that ended with its opener's custodian")
  (expect (eq? (unbox outcome) 'connected) (format "the dial ended as ~s" (unbox outcome)))
  (iroh-endpoint-close! client)
  (iroh-endpoint-close! server))
(printf "racket test OK: an iroh endpoint outlives the custodian that opened it\n")

(define (open-descriptors) (length (directory-list "/dev/fd")))

;; A joined worker can still be exiting. Only abandoned handles need collection.
(define (await-descriptors before what #:collect? [collect? #t])
  (define deadline (+ (current-inexact-milliseconds) 10000))
  (let loop ()
    (when collect? (collect-garbage))
    (unless (<= (open-descriptors) before)
      (expect (< (current-inexact-milliseconds) deadline) what)
      (sleep 0.05)
      (loop))))

;; A caller killed between the endpoint's creation and its adoption leaves the
;; handle with no one to close it. Collection then releases the endpoint and
;; the descriptors it holds.
(let ()
  (define before (open-descriptors))
  (let-values ([(netlayer _seed) (iroh-netlayer-new (make-iroh-config IROH-REACH-DIRECT))])
    (expect (> (open-descriptors) before) "the endpoint opened no descriptor to count")
    (void netlayer))
  (await-descriptors before "an iroh endpoint no one adopted stayed open after collection"))
(printf "racket test OK: an iroh endpoint no one adopted is released by collection\n")

;; A completed one-shot dial can lose its caller at the handoff too.
;; The readiness thread must not keep the abandoned transport's endpoint.
(let ()
  (define before (open-descriptors))
  (define config (make-iroh-config IROH-REACH-DIRECT))
  (define server (open-iroh-endpoint config))
  (let-values ([(transport remote)
                (dial-byte-transport (iroh-endpoint-node-id server)
                                     (iroh-endpoint-direct-addresses server) config)])
    (expect (equal? remote (iroh-endpoint-node-id server)) "one-shot dial reached the wrong endpoint")
    (void transport))
  (iroh-endpoint-close! server)
  (await-descriptors before "an abandoned one-shot transport left its endpoint open"))
(printf "racket test OK: an abandoned one-shot transport releases its endpoint\n")

(for ([interrupt (in-list (list break-thread kill-thread))])
  (define broken? #f)
  (define silent (udp-open-socket "127.0.0.1" #f))
  (udp-bind! silent "127.0.0.1" 0)
  (define-values (_addr silent-port _peer _peer-port) (udp-addresses silent #t))
  (define before (open-descriptors))
  (define dialer
    (thread
     (lambda ()
       (with-handlers ([exn:break? (lambda (_) (set! broken? #t))])
         (dial-byte-transport (make-string 64 #\a)
                              (format "127.0.0.1:~a" silent-port)
                              (make-iroh-config IROH-REACH-DIRECT))))))
  (define deadline (+ (current-inexact-milliseconds) 5000))
  (let loop ()
    (unless (> (open-descriptors) before)
      (expect (thread-running? dialer) "the silent dial ended on its own")
      (expect (< (current-inexact-milliseconds) deadline) "the dial opened no endpoint")
      (sleep 0.005)
      (loop)))
  (sleep 0.1)
  (expect (thread-running? dialer) "the silent dial ended on its own")
  (interrupt dialer)
  (expect (sync/timeout 5 (thread-dead-evt dialer)) "the interrupted dial never returned")
  (if (eq? interrupt break-thread)
      (begin
        (expect broken? "one-shot dial swallowed the break")
        (await-descriptors before "a break left the endpoint open" #:collect? #f))
      (await-descriptors before "a killed iroh dial left its endpoint open"))
  (udp-close silent))
(printf "racket test OK: interrupted iroh dials release their endpoints\n")
