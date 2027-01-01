#lang racket/base
;; Relay archive provider composition for the generic driver loop.

(require (only-in ffi/unsafe ctype-sizeof void/reference-sink)
         "constants.rkt"
         "constructor-lease.rkt"
         "ffi-driver.rkt"
         "ffi-relay.rkt"
         "ffi-shared.rkt"
         "errors.rkt"
         "locator.rkt"
         "loop.rkt"
         "host.rkt"
         "transport.rkt")

(provide driver-loop-add-relay!
         relay-provider
         clear-keyed-relay-locator
         noise-relay-locator)

(define RENDEZVOUS-RELAY-HINT "rendezvous-relay")

;; The relay library checks the designator and the route when the locator is
;; dialed.
(define (profile-locator transport designator relay-url)
  (locator transport designator
           (hash RENDEZVOUS-RELAY-HINT relay-url) 'map))

(define (clear-keyed-relay-locator designator relay-url)
  (profile-locator TRANSPORT-CLEAR-KEYED-RELAY designator relay-url))

(define (noise-relay-locator designator relay-url)
  (profile-locator TRANSPORT-NOISE-RELAY designator relay-url))

(define (driver-loop-add-relay! lp relay-url [register-url ""]
                                #:trust-pem [trust-pem #f]
                                #:relay-alias-url [relay-alias-url ""])
  (unless (or (not trust-pem) (bytes? trust-pem))
    (raise-argument-error 'driver-loop-add-relay! "(or/c #f bytes?)" trust-pem))
  (define relay-bs (string->bytes/utf-8 relay-url))
  (define register-bs (string->bytes/utf-8 register-url))
  (define alias-bs (string->bytes/utf-8 relay-alias-url))
  (define alias-ptr (and (positive? (bytes-length alias-bs))
                         (pin-immobile alias-bs)))
  (define relay-ptr (pin-immobile relay-bs))
  (define register-ptr (and (positive? (bytes-length register-bs))
                            (pin-immobile register-bs)))
  (define trust-ptr (and trust-pem
                         (positive? (bytes-length trust-pem))
                         (pin-immobile trust-pem)))
  (define config
    (make-GlowcapRelayConfig
     RELAY-CONFIG-ABI-VERSION (ctype-sizeof _GlowcapRelayConfig)
     relay-ptr (bytes-length relay-bs)
     register-ptr (bytes-length register-bs)
     (if trust-pem RELAY-TRUST-COPIED-PEM RELAY-TRUST-SYSTEM)
     trust-ptr (if trust-pem (bytes-length trust-pem) 0)
     alias-ptr (bytes-length alias-bs)))
  (define (check/relay rc)
    (check-with rc (lambda () (read-last-error glowcap_relay_last_error))))
  (call-with-constructor-lease
   "relay-provider.finalize"
   (lambda ()
     (define-values (rc raw) (glowcap_relay_runtime_new config))
     ;; The config cstruct is retained as the call's argument, but it carries
     ;; only the pins' raw addresses; the sink keeps the URL and PEM buffers
     ;; live for the whole constructor.
     (void/reference-sink relay-ptr register-ptr trust-ptr alias-ptr)
     (check/relay rc)
     raw)
   (lambda (raw) (check/relay (glowcap_relay_runtime_release raw)))
   (lambda (raw)
     (define package (make-GlowcapTransportProvider 0 0 #f 0 #f #f #f #f))
     (check/relay (glowcap_relay_transport_provider raw package))
     ;; Registration retains the package before the lease is released.
     (driver-loop-add-provider! lp package))))

(define (relay-provider #:relay-url relay-url
                        #:register-url [register-url ""]
                        #:trust-pem [trust-pem #f]
                        #:relay-alias-url [relay-alias-url ""])
  (make-driver-provider
   (lambda (lp _host)
     (driver-loop-add-relay! lp relay-url register-url #:trust-pem trust-pem
                            #:relay-alias-url relay-alias-url))))

(module+ test
  (require racket/list
           racket/string
           racket/tcp
           rackunit
           "../glowcap.rkt")
  (define designator (string-append* (make-list 32 "ab")))
  ;; The library checks a locator's route and designator at the dial.
  (define (check-refused loc)
    (define rt
      (open-runtime #:providers (list (relay-provider #:relay-url "ws://127.0.0.1:1/relay"))
                    #:handshake-timeout-ms 2000))
    (check-exn
     (lambda (failure)
       (and (exn:fail:glowcap? failure)
            (= (exn:fail:glowcap-code failure) ERR-INVALID-ARGUMENT)))
     (lambda () (runtime-connect rt loc)))
    (runtime-close! rt))
  (check-refused (clear-keyed-relay-locator designator "ws://127.0.0.1:1/#"))
  (check-refused (clear-keyed-relay-locator (string-upcase designator) "ws://127.0.0.1:1/"))
  (check-refused (noise-relay-locator designator "ws://127.0.0.1:1/"))
  ;; The handshake budget covers a relay that accepts and never upgrades. The
  ;; locator's own route carries the dial, not the configured one.
  (define silent (tcp-listen 0 5 #t "127.0.0.1"))
  (define-values (_host port _peer _peer-port) (tcp-addresses silent #t))
  (define rt
    (open-runtime #:providers (list (relay-provider #:relay-url "ws://127.0.0.1:1/relay"))
                  #:handshake-timeout-ms 50))
  (check-exn
   (lambda (failure)
     (and (exn:fail:glowcap? failure) (= (exn:fail:glowcap-code failure) ERR-TIMEOUT)))
   (lambda ()
     (runtime-connect rt (clear-keyed-relay-locator designator (format "ws://127.0.0.1:~a/" port)))))
  (runtime-close! rt)
  (tcp-close silent))
