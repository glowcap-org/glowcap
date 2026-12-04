#lang racket/base
;; Public iroh composition over the raw readiness/runtime machinery.
;;
;; This module chooses how an application installs the iroh provider or
;; connector and how a driver-owned server is assembled. The sibling
;; `runtime.rkt` owns the resident, readiness loop, and raw byte endpoint.

(require racket/lazy-require
         "../constants.rkt"
         "../host.rkt"
         "../host/state.rkt"
         "../listen-loop.rkt"
         "../locator.rkt"
         "../seam.rkt"
         "../transport.rkt"
         "runtime.rkt")

(lazy-require
 ["../loop.rkt"
  (loop-listener-locator
   loop-server-locator
   loop-server-host
   loop-server-accept
   loop-server-close!)])

(provide iroh-locator iroh-provider iroh-connector listen-iroh
         iroh-server-locator iroh-server-uri iroh-server-node-id
         iroh-server-direct-addresses iroh-server-host
         iroh-server-accept iroh-server-close!)

;; Reachability is required on every public constructor; the binding never
;; guesses whether a peer expects direct, discovery, or relay-assisted reach.
(define (iroh-locator node-id [direct-addresses #f])
  (locator TRANSPORT-IROH node-id
           (if direct-addresses
               (hash HINT-DIRECT-ADDRESSES direct-addresses)
               (hash))
           (if direct-addresses 'map 'boolean-false)))

(define (iroh-provider config)
  (unless (iroh-config? config)
    (raise-argument-error 'iroh-provider "iroh-config?" config))
  (make-driver-provider
   (lambda (lp host)
     (iroh-adopt-loop! lp config #:seed (and host (host-seed host))))))

;; The byte-fed connector shares its Host identity with the QUIC endpoint.
;; The Host still draws independent CapTP session signing keys.
(define (iroh-connector config)
  (unless (iroh-config? config)
    (raise-argument-error 'iroh-connector "iroh-config?" config))
  (make-byte-connector
   (list TRANSPORT-IROH)
   (lambda (m loc handshake-timeout-ms _introducer pending-dial)
     (define-values (transport proof)
       (dial-byte-transport
        (locator-designator loc)
        (hash-ref (locator-hints loc) HINT-DIRECT-ADDRESSES "")
        (iroh-config-reachability config)
        #:seed (host-seed m)))
     (establish-dialed-locator-session
      m loc transport
      #:verified-channel-key proof
      #:pending-dial pending-dial
      #:handshake-timeout-ms handshake-timeout-ms))))

;; A driver-owned keyed iroh server. The supplied Host is transferred into the
;; driver loop; the binding does not implement a second CapTP admission path.
(struct iroh-server (node-id host loop-server))

;; The iroh designator derives from the durable seed, so the identity is
;; settled here before the listener opens and the shared spine opens the loop
;; with that same seed. `#:codec`, `#:captp-version`, `#:features`, and
;; `#:options` are the TCP listeners' keywords: each is honored exactly or
;; refused, and the iroh provider defines no per-listen options, so any value
;; other than an empty one is refused as the listener opens.
(define (listen-iroh config [seed #f] #:host [host #f]
                     #:codec [codec #f]
                     #:captp-version [captp-version #f]
                     #:features [features #f]
                     #:options [options #f])
  (unless (iroh-config? config)
    (raise-argument-error 'listen-iroh "iroh-config?" config))
  (define durable (listen-loop-identity 'listen-iroh #t seed host))
  (define node-id #f)
  (define server
    (listen-loop-profile 'listen-iroh TRANSPORT-IROH (designator-from-seed durable)
                         #:identity? #t
                         ;; A supplied Host is the identity, so only a seed
                         ;; resolved without one is passed back in.
                         #:seed (and (not host) durable)
                         #:codec codec #:captp-version captp-version
                         #:features features #:options options
                         #:host host #:time-travel? #f
                         #:install (lambda (lp)
                                     (iroh-adopt-loop! lp config #:seed durable))
                         #:after-ready
                         (lambda (lp listener)
                           (set! node-id
                                 (locator-designator
                                  (loop-listener-locator lp listener))))))
  (iroh-server node-id (loop-server-host server) server))

(define (iroh-server-direct-addresses server)
  (define loc (loop-server-locator (iroh-server-loop-server server)))
  (hash-ref (locator-hints loc) HINT-DIRECT-ADDRESSES ""))

(define (iroh-server-locator server)
  (loop-server-locator (iroh-server-loop-server server)))

(define (iroh-server-uri server)
  (format-locator-uri (iroh-server-locator server)))

(define (iroh-server-accept server)
  (loop-server-accept (iroh-server-loop-server server)))

(define (iroh-server-close! server)
  (loop-server-close! (iroh-server-loop-server server)))

(module+ test
  (require rackunit racket/async-channel
           (only-in "../../glowcap.rkt"
                    open-runtime runtime-host runtime-connect runtime-close!
                    methods session-serve session-fetch session-send
                    session-partner-identity partner-identity-designator
                    partner-identity-durable-authenticated?))

  (test-case "the byte connector authenticates the Host identity it advertises"
    ;; Real QUIC and CapTP exercise both identity claims. A separately random
    ;; connector endpoint cannot authenticate the Host designator it claims.
    (define config (make-iroh-config IROH-REACH-DIRECT #:connect-timeout-ms 2000))
    (define server (listen-iroh config))
    (host-publish (iroh-server-host server) "probe"
                  (methods [(ping) "authenticated reply"]))
    (define rt (open-runtime #:connectors (list (iroh-connector config))
                             #:handshake-timeout-ms 2000))
    (define accepted (make-async-channel))
    (define worker
      (thread
       (lambda ()
         (with-handlers ([exn? (lambda (e) (async-channel-put accepted e))])
           (define c (iroh-server-accept server))
           (async-channel-put accepted c)
           (session-serve c)))))
    (dynamic-wind
      void
      (lambda ()
        (define client (runtime-connect rt (iroh-server-locator server)))
        (define remote (sync/timeout 3 accepted))
        (when (exn? remote) (raise remote))
        (check-not-false remote)
        (define identity (session-partner-identity remote))
        (check-equal? (partner-identity-designator identity)
                      (designator-from-seed (host-seed (runtime-host rt))))
        (check-true (partner-identity-durable-authenticated? identity))
        (check-true (partner-identity-durable-authenticated?
                     (session-partner-identity client)))
        (check-equal? (session-send client (session-fetch client "probe") 'ping)
                      "authenticated reply"))
      (lambda ()
        (runtime-close! rt)
        (iroh-server-close! server)
        (host-close! (iroh-server-host server))
        (unless (sync/timeout 3 worker)
          (kill-thread worker)
          (fail "accepted session did not close"))))))
