#lang racket/base
;; Typed projection of the FFI carrier failure location.

(require "constants.rkt"
         "errors.rkt")

(provide (all-defined-out))

(struct carrier-failure
  (phase verification-flags peer-alert engine-code)
  #:transparent)

(define (decode-carrier-failure phase detail-flags verification-flags peer-alert engine-code)
  (cond
    [(= phase CARRIER-PHASE-NONE)
     (if (and (zero? detail-flags) (zero? verification-flags)
              (zero? peer-alert) (zero? engine-code))
         #f
         (raise-glowcap 'driver ERR-INTERNAL "returned carrier detail without a carrier phase"))]
    [else
     (define phase-name
       (cond [(= phase CARRIER-PHASE-RESOLVE) 'resolve]
             [(= phase CARRIER-PHASE-CONNECT) 'connect]
             [(= phase CARRIER-PHASE-SECURE-HANDSHAKE) 'secure-handshake]
             [(= phase CARRIER-PHASE-WEBSOCKET-UPGRADE) 'websocket-upgrade]
             [(= phase CARRIER-PHASE-REGISTRATION) 'registration]
             [(= phase CARRIER-PHASE-RECEIVE) 'receive]
             [(= phase CARRIER-PHASE-TRANSMIT) 'transmit]
             [(= phase CARRIER-PHASE-SHUTDOWN) 'shutdown]
             [else (raise-glowcap 'driver ERR-INTERNAL "returned unknown carrier phase ~a" phase)]))
     (when (invalid-carrier-detail? detail-flags peer-alert engine-code)
       (raise-glowcap 'driver ERR-INTERNAL "returned inconsistent carrier failure detail"))
     (carrier-failure phase-name verification-flags
                      (and (positive? (bitwise-and detail-flags CARRIER-DETAIL-PEER-ALERT)) peer-alert)
                      (and (positive? (bitwise-and detail-flags CARRIER-DETAIL-ENGINE-CODE)) engine-code))]))
