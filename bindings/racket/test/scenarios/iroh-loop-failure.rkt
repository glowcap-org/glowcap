#lang racket/base
;; A dial with no deadline waits on the endpoint's readiness thread alone. When
;; that thread fails, a dial already pending ends with its failure, and so does
;; a dial that starts afterward. A closed endpoint ends both the same way, as
;; closed.

(require "../../glowcap-iroh.rkt"
         (only-in "../../private/iroh.rkt" iroh-endpoint-record-failure!)
         "../../private/constants.rkt"
         (only-in "../../private/errors.rkt" exn:fail:glowcap? exn:fail:glowcap-code)
         "support.rkt"
         (only-in racket/udp udp-open-socket udp-bind! udp-addresses udp-close))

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
  (expect (not (sync/timeout 0.3 dialer)) "iroh loop failure: the silent dial ended on its own")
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
  (with-handlers ([exn:fail? void]) ; tolerant: close reports the injected failure again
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
  (expect (not (sync/timeout 0.3 dialer)) "iroh endpoint close: the silent dial ended on its own")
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
