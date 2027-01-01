#lang racket/base
;; TCP package composition for the FFI driver loop. The generic loop knows
;; only provider registration and transport occupancy; this module owns loading
;; the TCP archive and installing its complete profile package.

(require "constructor-lease.rkt"
         "ffi-driver.rkt"
         "ffi-tcp.rkt"
         "errors.rkt"
         "constants.rkt"
         "loop.rkt"
         "tcp-config.rkt"
         "tcp-channel.rkt"
         "locator.rkt"
         "seam.rkt"
         "transport.rkt")

(provide driver-loop-add-tcp!
         tcp-provider
         tcp-connector)

(define (driver-loop-add-tcp! lp [config #f])
  (define (check/tcp rc)
    (check-with rc (lambda () (read-last-error glowcap_tcp_last_error))))
  (call-with-constructor-lease
   "tcp-provider.finalize"
   (lambda ()
     (define-values (rc tcp-handle)
       (glowcap_tcp_netlayer_new
        (tcp-config->c (or config (make-tcp-config)))))
     (check/tcp rc)
     tcp-handle)
   glowcap_tcp_netlayer_release
   (lambda (tcp-handle)
     (define package (make-GlowcapTransportProvider 0 0 #f 0 #f #f #f #f))
     (check/tcp (glowcap_tcp_transport_provider tcp-handle package))
     ;; Registration retains the package before the lease is released.
     (driver-loop-add-provider! lp package))))

;; One TCP archive owns the cleartext TCP profiles. Noise-TCP stays native-only
;; here: the byte-fed TCP socket has no Noise sealing layer and must not claim
;; that production transport symbol.
(define (tcp-provider [config (make-tcp-config)])
  (make-driver-provider
   (lambda (lp _host)
     (driver-loop-add-tcp! lp config))))

(define (tcp-connector)
  (make-byte-connector
   (list TRANSPORT-TCP TRANSPORT-CLEAR-KEYED-TCP)
   (lambda (m loc handshake-timeout-ms _introducer pending-dial)
     (define address
       (if (string=? (locator-transport loc) TRANSPORT-TCP)
           (locator-designator loc)
           (hash-ref (locator-hints loc) HINT-DIRECT-ADDRESSES
                     (lambda ()
                       (raise-glowcap 'tcp-connector ERR-INVALID-ARGUMENT
                                      "clear-keyed-tcp locator has no direct-addresses hint")))))
     (define-values (host port) (designator-host-port address))
     (establish-dialed-locator-session
      m loc
      (open-tcp-byte-transport host port)
      #:verified-channel-key #f
      #:pending-dial pending-dial
      #:handshake-timeout-ms handshake-timeout-ms))))
