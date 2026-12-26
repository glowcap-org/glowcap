#lang racket/base
;; Internal: the driver loop's event record, decoded. `loop/stepper.rkt` takes the
;; events and acts on them.

(require "../constants.rkt"
         "../ffi-driver.rkt"
         "../driver-failure.rkt"
         "../errors.rkt"
         "../abi-value.rkt"
         "../host-action-gen.rkt")

(provide decode-driver-event
         (struct-out driver-event-opened)
         (struct-out driver-event-open-failed)
         (struct-out driver-event-listener-ready)
         (struct-out driver-event-listener-failed)
         (struct-out driver-event-accepted)
         (struct-out driver-event-session-closed)
         (struct-out driver-event-completion))

;; These records give every event field a name at the binding boundary. In
;; particular, operation ids and listener ids are different namespaces even
;; though both are carried by the same C record.
(struct driver-event-opened (operation-id session) #:transparent)
(struct driver-event-open-failed (operation-id failure) #:transparent)
(struct driver-event-listener-ready (listener-id) #:transparent)
(struct driver-event-listener-failed (listener-id failure) #:transparent)
(struct driver-event-accepted (listener-id session) #:transparent)
(struct driver-event-session-closed (session failure) #:transparent)
(struct driver-event-completion (action) #:transparent)

(define (decode-driver-event ev)
  (define kind (GlowcapDriverEvent-kind ev))
  (cond
    [(= kind DRIVER-EVENT-OPENED)
     (driver-event-opened (GlowcapDriverEvent-operation-id ev)
                          (GlowcapDriverEvent-session ev))]
    [(= kind DRIVER-EVENT-OPEN-FAILED)
     (driver-event-open-failed
      (GlowcapDriverEvent-operation-id ev)
      (driver-failure<-event ev))]
    [(= kind DRIVER-EVENT-LISTENER-READY)
     (driver-event-listener-ready (GlowcapDriverEvent-listener-id ev))]
    [(= kind DRIVER-EVENT-LISTENER-FAILED)
     (driver-event-listener-failed
      (GlowcapDriverEvent-listener-id ev)
      (driver-failure<-event ev))]
    [(= kind DRIVER-EVENT-ACCEPTED)
     (driver-event-accepted (GlowcapDriverEvent-listener-id ev)
                            (GlowcapDriverEvent-session ev))]
    [(= kind DRIVER-EVENT-SESSION-CLOSED)
     (driver-event-session-closed
      (GlowcapDriverEvent-session ev)
      (and (not (= (GlowcapDriverEvent-primary-result ev) OK))
           (driver-failure<-event ev)))]
    [(= kind DRIVER-EVENT-COMPLETION)
     (driver-event-completion (host-decode-action!
                               (GlowcapDriverEvent-action ev) arg<-c))]
    [else
     (raise-glowcap 'glowcap-loop ERR-INTERNAL
                    "ABI returned unknown loop event kind ~a" kind)]))
