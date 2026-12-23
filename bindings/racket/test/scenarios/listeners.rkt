#lang racket/base
;; One family of the Racket binding's test suite, loadable on its own.

(require net/base64
         (only-in ffi/unsafe ctype-sizeof)
         racket/random
         racket/runtime-path
         "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         "../../glowcap-inproc.rkt"
         "../../glowcap-onion.rkt"
         "../../glowcap-iroh.rkt"
         (only-in "../../glowcap-relay.rkt" listen-keyed-relay)
         (combine-in "../../private/session.rkt"
                     "../../private/session/state.rkt"
                     "../../private/session/establish.rkt"
                     "../../private/session/close.rkt")
         (combine-in "../../private/host.rkt" "../../private/host/state.rkt")
         (only-in "../../private/iroh.rkt"
                  iroh-endpoint-record-failure! dial-byte-transport)
         (only-in racket/udp udp-open-socket udp-bind! udp-addresses udp-close)
         "../../private/locator.rkt"
         "../../private/async.rkt"
         "../../private/byte-channel.rkt"
         (only-in "../../private/finalizer-diagnostics.rkt"
                  record-runtime-failure! run-ffi-finalizer!)
         (only-in "../../private/ws-transport.rkt" ws-transport)
         (only-in "../../relay.rkt" relay-pump exn:fail:relay?
                  exn:fail:relay-primary exn:fail:relay-secondary)
         "../../private/pump.rkt"
         "../../private/action.rkt"
         (only-in "../../private/dial.rkt" retain-host-cleanup-failure!)
         "../../private/promise.rkt"
         "../../private/gc.rkt"
         "../../private/vat.rkt"
         "../../private/ffi-host.rkt"
         "../../private/ffi-ocapn.rkt"
         "../../private/ffi-shared.rkt"
         "../../private/errors.rkt"
         "../../private/constants.rkt"
         "../../private/abi-value.rkt"
         (only-in "../../private/loop.rkt"
                  open-driver-loop driver-loop-start! driver-loop-abort!
                  loop-background-failed!
                  driver-loop-has-transport?
                  loop-listen! loop-listener-ready! loop-listener-locator
                  loop-listener-close!)
         (only-in "../../private/loop/stepper.rkt" driver-loop-dials)
         (only-in "../../private/loop/dial.rkt" loop-connect-session)
         (only-in "../../private/tcp-provider.rkt" driver-loop-add-tcp!)
         "../../private/ffi-parent.rkt"
         (only-in "../../private/value.rkt" make-ref/internal)
         "support.rkt"
         racket/tcp)

;; ── A rude probe cannot close the listener ────────────────────────────────────
;; A rude TCP probe (connect, say nothing, hang up) is that connection's
;; failure, not the listener's. `accept` completes the keyed handshake, so the
;; probe fails inside the accept; the accept skips it, waits for the next
;; partner, and returns the real client to the caller. Without that isolation
;; one port scan takes a long-lived server down.
(define rp-server (listen "127.0.0.1" 0))
(define rp-ready (make-semaphore 0))
(define rp-host
  (thread
   (lambda ()
     ;; The handler posts `rp-ready` so a regression fails the fetch below
     ;; loudly instead of parking this scene on an unposted semaphore.
     (with-handlers ([(lambda (_) #t) (lambda (_e) (semaphore-post rp-ready))])
       ;; One accept, no retry loop: skipping the probe is `accept`'s own job.
       (define hsession (accept rp-server))
       (session-publish hsession "svc" (lambda (bcom) (methods [(ping) (sym "alive")])))
       (semaphore-post rp-ready)
       (with-handlers ([(lambda (_) #t) (lambda (_e) (void))])
         (session-serve hsession))))))
;; The probe: open a socket and immediately hang up.
(define-values (rp-in rp-out) (tcp-connect "127.0.0.1" (server-port rp-server)))
(close-output-port rp-out)
(close-input-port rp-in)
(define rp-session (open-test-session (tcp-locator "127.0.0.1" (server-port rp-server))))
(expect (equal? (session-transport-name rp-session) TRANSPORT-TCP)
        "session transport metadata did not report tcp")
(define rp-profile (session-profile rp-session))
(expect (equal? (settled-profile-captp-version rp-profile) 'v1_0)
        "TCP session did not report its settled CapTP profile")
(expect (equal? (settled-profile-codec rp-profile) 'syrup)
        "TCP session did not report its settled codec")
(expect (= (settled-profile-features rp-profile)
           (bitwise-and FEATURE-FULL (bitwise-not FEATURE-MULTI-LOCATION)))
        "TCP session did not report the exact v1.0 feature floor")
(semaphore-wait rp-ready)
(define rp-cap (session-fetch rp-session "svc"))
(expect (equal? (sym "alive") (session-send rp-session rp-cap 'ping))
        "probe: the listener survived the rude probe and served the next client")
(session-close! rp-session)
(server-close! rp-server)

(printf "racket test OK: a rude probe cannot close the listener\n")

;; Host teardown owns the driver loop. An accept at the public boundary must
;; wake terminally before FFI Host state disappears, never retain the place.
(define hc-server (listen "127.0.0.1" 0))
(define hc-started (make-semaphore 0))
(define hc-result (make-channel))
(define hc-accept
  (thread
   (lambda ()
     (semaphore-post hc-started)
     (channel-put
      hc-result
      (with-handlers ([exn? values])
        (accept hc-server)
        'accepted)))))
(semaphore-wait hc-started)
(host-close! (server-host hc-server))
(define hc-terminal (sync/timeout 2 hc-result))
(expect (exn? hc-terminal)
        "Host release: a parked listener accept did not fail promptly")
(thread-wait hc-accept)

(printf "racket test OK: Host release stops FFI listener admission\n")

;; A bare server owns the Host it created, but listener close is not permission
;; to revoke a session already yielded to the application. Retirement waits for
;; that session to leave the Host's authoritative registry, then releases the
;; loop without a second binding-side session table.
(define owned-loop-server (listen "127.0.0.1" 0))
(define owned-loop-host (server-host owned-loop-server))
(define owned-loop-ready (make-semaphore 0))
(define owned-loop-accept
  (thread
   (lambda ()
     (define c (accept owned-loop-server))
     (session-publish c "svc"
                      (lambda (bcom) (methods [(ping) (sym "alive")])) )
     (semaphore-post owned-loop-ready)
     (with-handlers ([(lambda (_) #t) void]) (session-serve c)))))
(define owned-loop-client
  (open-test-session (tcp-locator "127.0.0.1" (server-port owned-loop-server))))
(semaphore-wait owned-loop-ready)
(server-close! owned-loop-server)
(expect (not (unbox (host-released? owned-loop-host)))
        "bare server close released a yielded session's Host")
(define owned-loop-cap (session-fetch owned-loop-client "svc"))
(expect (equal? (sym "alive")
                (session-send owned-loop-client owned-loop-cap 'ping))
        "bare server close destroyed a yielded session")
(session-close! owned-loop-client)
(thread-wait owned-loop-accept)
(let wait-retired ([attempt 0])
  (when (and (not (unbox (host-released? owned-loop-host))) (< attempt 200))
    (sleep 0.01)
    (wait-retired (add1 attempt))))
(expect (unbox (host-released? owned-loop-host))
        "bare server did not retire its Host after the last yielded session")
(printf "racket test OK: bare server retirement waits for yielded sessions\n")

;; ── A served session at rest leaves its Host parked ──────────────────────────
;; The loop's park thread and the serving pump each drain the Host before they
;; wait. A drain that found no work must not bump host progress, or each wakes
;; the other forever and an idle server spins a core. Polling the progress
;; generation counts bumps; a stray GC release may add one or two.
(define idle-server (listen "127.0.0.1" 0))
(define idle-host (server-host idle-server))
(define idle-ready (make-semaphore 0))
(define idle-accept
  (thread
   (lambda ()
     (define c (accept idle-server))
     (session-publish c "svc" (lambda (bcom) (methods [(ping) (sym "alive")])))
     (semaphore-post idle-ready)
     (with-handlers ([(lambda (_) #t) void]) (session-serve c)))))
(define idle-client
  (open-test-session (tcp-locator "127.0.0.1" (server-port idle-server))))
(semaphore-wait idle-ready)
(expect (equal? (sym "alive")
                (session-send idle-client (session-fetch idle-client "svc") 'ping))
        "the idle-server probe did not answer")
(sleep 0.1)
(define idle-bumps
  (for/fold ([seen (unbox (host-progress idle-host))] [bumps 0] #:result bumps)
            ([_ (in-range 40)])
    (sleep 0.005)
    (define now (unbox (host-progress idle-host)))
    (values now (if (eq? now seen) bumps (add1 bumps)))))
(expect (< idle-bumps 4)
        (format "an idle served session bumped host progress in ~a of 40 polls" idle-bumps))
(session-close! idle-client)
(server-close! idle-server)
(void (sync/timeout 5 idle-accept))
(printf "racket test OK: a served session at rest leaves its Host parked\n")

;; A supplied Host is transferred into the FFI TCP loop, and listener close
;; stops new admission without destroying a session already yielded to the
;; application. The exact wrapper identity is the authority proof.
(define supplied-tcp-host (make-fresh-host))
(define supplied-tcp-server
  (listen "127.0.0.1" 0 #:host supplied-tcp-host))
(expect (eq? supplied-tcp-host (server-host supplied-tcp-server))
        "supplied TCP Host wrapper was not adopted by the driver")
(define supplied-tcp-ready (make-semaphore 0))
(define supplied-tcp-accept
  (thread
   (lambda ()
     (define c (accept supplied-tcp-server))
     (session-publish c "svc"
                      (lambda (bcom) (methods [(ping) (sym "alive")])) )
     (semaphore-post supplied-tcp-ready)
     (with-handlers ([(lambda (_) #t) void]) (session-serve c)))))
(define supplied-tcp-client
  (open-test-session (tcp-locator "127.0.0.1" (server-port supplied-tcp-server))))
(semaphore-wait supplied-tcp-ready)
(server-close! supplied-tcp-server)
(define supplied-tcp-cap (session-fetch supplied-tcp-client "svc"))
(expect (equal? (sym "alive")
                (session-send supplied-tcp-client supplied-tcp-cap 'ping))
        "TCP listener close destroyed a yielded supplied-Host session")
(session-close! supplied-tcp-client)
(thread-wait supplied-tcp-accept)
(host-close! supplied-tcp-host)
(printf "racket test OK: supplied TCP Host adoption preserves yielded sessions\n")

;; Listener ownership is per driver listener: closing the first transport must
;; leave a sibling listener on the same supplied Host able to admit a session.
(define sibling-host (make-fresh-host))
(define sibling-tcp (listen "127.0.0.1" 0 #:host sibling-host))
(define sibling-keyed (listen-keyed-tcp "127.0.0.1" 0 #:host sibling-host))
(server-close! sibling-tcp)
(define sibling-client
  (open-test-session (server-locator sibling-keyed)))
(define sibling-accepted (accept sibling-keyed))
(expect (eq? sibling-host (server-host sibling-keyed))
        "closing one listener changed the sibling Host owner")
(session-close! sibling-accepted)
(session-close! sibling-client)
(server-close! sibling-keyed)
(define sibling-noise (listen-noise-tcp "127.0.0.1" 0 #:host sibling-host))
(expect (equal? (locator-transport (server-locator sibling-noise))
                TRANSPORT-NOISE-TCP)
        "generic server locator lost the noise-tcp profile")
(expect (equal? (parse-locator (server-uri sibling-noise))
                (server-locator sibling-noise))
        "generic server URI drifted from its canonical locator")
(define sibling-noise-client (open-test-session (server-locator sibling-noise)))
(define sibling-noise-accepted (accept sibling-noise))
(expect (eq? sibling-host (server-host sibling-noise))
        "noise listener should adopt the supplied Host")
(session-close! sibling-noise-accepted)
(session-close! sibling-noise-client)
(server-close! sibling-noise)
(host-close! sibling-host)
(printf "racket test OK: TCP profiles share one server and Host surface\n")

;; The default provider registers `noise-tcp` alone, so a plain tcp locator is
;; refused before anything is dialed, with the transport-unavailable cause,
;; while a noise-tcp locator connects. A plain-only provider reverses both.
(define (expect-transport-unavailable refusal what)
  (expect (and refusal
               (= (exn:fail:glowcap-code refusal) ERR-INVALID-ARGUMENT)
               (equal? (exn:fail:glowcap-cause refusal)
                       (route-failure-cause 'transport-unavailable)))
          (format "~a, got ~e" what refusal)))
(define (refusal-of thunk)
  (with-handlers ([exn:fail:glowcap? values])
    (thunk)
    #f))
(define noise-only-provider (tcp-provider))
(define plain-only-provider
  (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP))))
(define noise-only-plain (listen "127.0.0.1" 0))
(define noise-only-sealed (listen-noise-tcp "127.0.0.1" 0))
(expect-transport-unavailable
 (refusal-of (lambda ()
               (open-test-session (server-locator noise-only-plain)
                                  #:provider noise-only-provider)))
 "a noise-only runtime should refuse a plain tcp locator")
(expect-transport-unavailable
 (refusal-of (lambda ()
               (open-test-session (server-locator noise-only-sealed)
                                  #:provider plain-only-provider)))
 "a plain-only runtime should refuse a noise-tcp locator")
(define noise-only-client
  (open-test-session (server-locator noise-only-sealed)
                     #:provider noise-only-provider))
(define noise-only-accepted (accept noise-only-sealed))
(define plain-only-client
  (open-test-session (server-locator noise-only-plain)
                     #:provider plain-only-provider))
(define plain-only-accepted (accept noise-only-plain))
(session-close! noise-only-accepted)
(session-close! noise-only-client)
(session-close! plain-only-accepted)
(session-close! plain-only-client)
(server-close! noise-only-sealed)
(server-close! noise-only-plain)
(printf "racket test OK: a noise-only runtime and a plain-only runtime each refuse the other's locator\n")

;; The C library is the one authority on a profile set: an empty list surfaces
;; as INVALID-ARGUMENT when the provider installs.
(let ([refusal (refusal-of (lambda ()
                             (open-runtime
                              #:providers (list (tcp-provider
                                                 (make-tcp-config #:profiles '()))))))])
  (expect (and refusal (= (exn:fail:glowcap-code refusal) ERR-INVALID-ARGUMENT))
          (format "an empty profile list should be refused, got ~e" refusal)))
(printf "racket test OK: an empty TCP profile list is refused when the provider installs\n")

;; The iroh provider follows the same seam: the supplied Host is adopted before
;; the resident is installed, and the generic driver owns listener close.
(define supplied-iroh-host (make-host (make-bytes 32 19)))
(define supplied-iroh-server
  (listen-iroh (make-iroh-config IROH-REACH-LOCAL-DISCOVERY)
               #:host supplied-iroh-host))
(expect (eq? supplied-iroh-host (iroh-server-host supplied-iroh-server))
        "supplied iroh Host wrapper was not adopted by the driver")
(define supplied-iroh-ready (make-semaphore 0))
(define supplied-iroh-accept
  (thread
   (lambda ()
     (define c (iroh-server-accept supplied-iroh-server))
     (session-publish c "svc"
                      (lambda (bcom) (methods [(ping) (sym "alive")])) )
     (semaphore-post supplied-iroh-ready)
     (with-handlers ([(lambda (_) #t) void]) (session-serve c)))))
(define supplied-iroh-client
  (open-test-session (iroh-server-locator supplied-iroh-server)
           #:provider (iroh-provider
                       (make-iroh-config IROH-REACH-LOCAL-DISCOVERY))))
(semaphore-wait supplied-iroh-ready)
(iroh-server-close! supplied-iroh-server)
(define supplied-iroh-cap (session-fetch supplied-iroh-client "svc"))
(expect (equal? (sym "alive")
                (session-send supplied-iroh-client supplied-iroh-cap 'ping))
        "iroh listener close destroyed a yielded supplied-Host session")
(session-close! supplied-iroh-client)
(thread-wait supplied-iroh-accept)
(host-close! supplied-iroh-host)
(printf "racket test OK: supplied iroh Host adoption preserves yielded sessions\n")

;; A wildcard bind is deployment policy, not a dialable locator. Once an
;; explicit advertised host is supplied, a silent first peer consumes one
;; bounded handshake lane and a real peer must still be admitted promptly.
(define wildcard-error
  (with-handlers ([exn:fail:glowcap? values])
    (listen "0.0.0.0" 0)
    #f))
(expect (and wildcard-error
             (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code wildcard-error)))
        "FFI listener admission: a wildcard bind requires an advertised host")
(define ca-server
  (listen "0.0.0.0" 0
          #:advertised-host "127.0.0.1"))
(define ca-ready (make-semaphore 0))
(define ca-host
  (thread
   (lambda ()
     (with-handlers ([(lambda (_) #t) void])
       (define hsession (accept ca-server))
       (session-publish hsession "svc" (lambda (bcom) (methods [(ping) (sym "alive")])))
       (semaphore-post ca-ready)
       (session-serve hsession)))))
(define-values (ca-silent-in ca-silent-out)
  (tcp-connect "127.0.0.1" (server-port ca-server)))
(define ca-client-ch (make-channel))
(void
 (thread
  (lambda ()
    (channel-put
     ca-client-ch
     (with-handlers ([(lambda (_) #t) values])
       (open-test-session (tcp-locator "127.0.0.1" (server-port ca-server))))))))
(define ca-session (sync/timeout 2 ca-client-ch))
(expect (and ca-session (not (exn? ca-session)))
        "FFI listener admission: a silent peer parked the next handshake")
(expect (sync/timeout 2 (semaphore-peek-evt ca-ready))
        "FFI listener admission: the real peer was not published")
(expect (equal? (partner-identity-designator (session-partner-identity ca-session))
                (tcp-address-designator "127.0.0.1" (server-port ca-server)))
        "FFI listener admission: the signed locator uses explicit reachability")
(define ca-cap (session-fetch ca-session "svc"))
(expect (equal? (sym "alive") (session-send ca-session ca-cap 'ping))
        "FFI listener admission: the real peer remained usable")
(session-close! ca-session)
(close-output-port ca-silent-out)
(close-input-port ca-silent-in)
(void (sync/timeout 2 (thread-dead-evt ca-host)))
(server-close! ca-server)

(printf "racket test OK: FFI listener admission bypasses a silent peer and wildcard reachability is explicit\n")

;; ── Relay listeners honor the Host profile knobs ─────────────────────────────
;; The relay listeners walk the same setup spine as the TCP listeners, so a
;; codec they are handed is honored or refused, never replaced by the supplied
;; Host's. No relay is needed: a conflicting codec is refused before the loop
;; opens, and the relay provider refuses a foreign options value as the
;; listener opens, before it registers anywhere.
(define relay-dead-url "ws://127.0.0.1:9/relay")
(define relay-dead-register "ws://127.0.0.1:9/register")
(define relay-syrup-host (make-fresh-host))
(define relay-codec-refusal
  (with-handlers ([exn:fail:glowcap? values])
    (listen-keyed-relay relay-dead-url relay-dead-register
                        #:host relay-syrup-host #:codec 'capnp)
    #f))
(expect (and relay-codec-refusal
             (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code relay-codec-refusal))
             (regexp-match? #rx"#:codec" (exn-message relay-codec-refusal)))
        "relay listener: a codec differing from the supplied Host's was not refused")
(expect (not (host-loop-of relay-syrup-host))
        "relay listener: a refused codec still opened a loop on the supplied Host")
(host-close! relay-syrup-host)
;; A matching codec passes, and the TCP options value then reaches the relay
;; provider, which owns the refusal: it defines no per-listen options.
(define relay-capnp-host (make-fresh-host #:codec 'capnp))
(define relay-options-refusal
  (with-handlers ([exn:fail:glowcap? values])
    (listen-keyed-relay relay-dead-url relay-dead-register
                        #:host relay-capnp-host #:codec 'capnp
                        #:options (make-tcp-options))
    #f))
(expect (and relay-options-refusal
             (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code relay-options-refusal))
             (not (regexp-match? #rx"#:codec" (exn-message relay-options-refusal))))
        "relay listener: a matching codec was refused, or a TCP options value was silently dropped")
(expect (eq? 'capnp (host-codec relay-capnp-host))
        "relay listener: the supplied Host's codec changed")
(host-close! relay-capnp-host)
(printf "racket test OK: relay listeners honor the Host profile knobs or refuse them\n")

;; ── The iroh and onion listeners walk the same spine ─────────────────────────
;; A codec differing from the supplied Host's is refused before any loop
;; opens, so no endpoint and no Tor are involved. A matching codec passes, and
;; a TCP options value then reaches the provider, which refuses it as the
;; listener opens: neither package defines per-listen options.
(define (expect-profile-refusal who thunk)
  (define refusal
    (with-handlers ([exn:fail:glowcap? values])
      (thunk)
      #f))
  (expect (and refusal
               (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code refusal))
               (regexp-match? #rx"#:codec" (exn-message refusal)))
          (format "~a: a codec differing from the supplied Host's was not refused" who)))
(define (expect-options-refusal who thunk)
  (define refusal
    (with-handlers ([exn:fail:glowcap? values])
      (thunk)
      #f))
  (expect (and refusal
               (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code refusal))
               (not (regexp-match? #rx"#:codec" (exn-message refusal))))
          (format "~a: a matching codec was refused, or a TCP options value was silently dropped" who)))

(define iroh-syrup-host (make-fresh-host))
(expect-profile-refusal
 "iroh listener"
 (lambda ()
   (listen-iroh (make-iroh-config IROH-REACH-LOCAL-DISCOVERY)
                #:host iroh-syrup-host #:codec 'capnp)))
(expect (not (host-loop-of iroh-syrup-host))
        "iroh listener: a refused codec still opened a loop on the supplied Host")
(host-close! iroh-syrup-host)
(define iroh-capnp-host (make-fresh-host #:codec 'capnp))
(expect-options-refusal
 "iroh listener"
 (lambda ()
   (listen-iroh (make-iroh-config IROH-REACH-LOCAL-DISCOVERY)
                #:host iroh-capnp-host #:codec 'capnp
                #:options (make-tcp-options))))
(expect (eq? 'capnp (host-codec iroh-capnp-host))
        "iroh listener: the supplied Host's codec changed")
(host-close! iroh-capnp-host)

(define onion-absent-socks "/nonexistent/glowcap-smoke/socks")
(define onion-syrup-host (make-fresh-host))
(expect-profile-refusal
 "onion listener"
 (lambda ()
   (listen-onion #:socks onion-absent-socks
                 #:host onion-syrup-host #:codec 'capnp)))
(expect (not (host-loop-of onion-syrup-host))
        "onion listener: a refused codec still opened a loop on the supplied Host")
(host-close! onion-syrup-host)
(define onion-capnp-host (make-fresh-host #:codec 'capnp))
(expect-options-refusal
 "onion listener"
 (lambda ()
   (listen-onion #:socks onion-absent-socks
                 #:host onion-capnp-host #:codec 'capnp
                 #:options (make-tcp-options))))
(expect (eq? 'capnp (host-codec onion-capnp-host))
        "onion listener: the supplied Host's codec changed")
(host-close! onion-capnp-host)
(printf "racket test OK: iroh and onion listeners honor the Host profile knobs or refuse them\n")

;; A listener whose provider setup never settles fails inside the caller's
;; deadline with a typed timeout naming the listener and the setup stage, and
;; the listen rollback closes the listener and aborts the loop it opened. The
;; control endpoint accepts the provider's connection and never answers.
(let ()
  (define silent (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_addr silent-port _peer _peer-port) (tcp-addresses silent #t))
  (define held (box '()))
  (define holder
    (thread (lambda ()
              (let hold ()
                (define-values (in out) (tcp-accept silent))
                (set-box! held (list* in out (unbox held)))
                (hold)))))
  (define started (current-inexact-milliseconds))
  (define failure
    (parameterize ([current-pump-deadline (+ started 300)])
      (with-handlers ([exn:fail:glowcap? values])
        (listen-onion #:socks onion-absent-socks
                      #:control (format "127.0.0.1:~a" silent-port))
        'listening)))
  (define elapsed (- (current-inexact-milliseconds) started))
  (expect (and (exn:fail:glowcap? failure)
               (= ERR-TIMEOUT (exn:fail:glowcap-code failure))
               (regexp-match? #rx"^listen: listener [0-9]+ setup did not settle"
                              (exn-message failure)))
          (format "onion listener: a setup that never settles is a typed timeout, got ~s"
                  failure))
  (expect (< elapsed 5000)
          (format "onion listener: the setup timeout took ~ams" (round elapsed)))
  (expect (pair? (unbox held))
          "onion listener: the provider never reached the silent control endpoint")
  (kill-thread holder)
  (for ([port (in-list (unbox held))])
    (if (input-port? port) (close-input-port port) (close-output-port port)))
  (tcp-close silent))
(printf "racket test OK: a listener setup that never settles times out inside its deadline\n")

;; A dial the caller breaks out of gives up its waiter, so a session the dial
;; opens afterward is released instead of waiting for an owner. The endpoint
;; accepts the connection and never answers, which holds the handshake open.
(let ()
  (define silent (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_addr silent-port _peer _peer-port) (tcp-addresses silent #t))
  (define lp (open-driver-loop))
  (driver-loop-add-tcp! lp (make-tcp-config #:profiles (list TCP-PROFILE-TCP)))
  (driver-loop-start! lp)
  (define outcome (box #f))
  (define dialer
    (thread (lambda ()
              (with-handlers ([exn:break? (lambda (_) (set-box! outcome 'broken))]
                              [exn:fail? (lambda (e) (set-box! outcome e))])
                (loop-connect-session lp (tcp-locator "127.0.0.1" silent-port))
                (set-box! outcome 'connected)))))
  (define deadline (+ (current-inexact-milliseconds) 5000))
  (let wait ()
    (when (and (zero? (hash-count (driver-loop-dials lp)))
               (< (current-inexact-milliseconds) deadline))
      (sleep 0.01)
      (wait)))
  (expect (= 1 (hash-count (driver-loop-dials lp)))
          "broken dial: the dial was never admitted")
  (break-thread dialer)
  (expect (sync/timeout 5 dialer) "broken dial: the dialing thread did not end")
  (expect (eq? 'broken (unbox outcome))
          (format "broken dial: the dial ended as ~s instead of the break" (unbox outcome)))
  (expect (zero? (hash-count (driver-loop-dials lp)))
          "broken dial: the abandoned dial kept its waiter")
  (driver-loop-abort! lp)
  (tcp-close silent))
(printf "racket test OK: a dial its caller breaks out of keeps no waiter\n")

;; The iroh dial waits on the same caller deadline. A direct-address hint at a
;; silent UDP port leaves the connect pending, so the dial raises a typed
;; timeout at the deadline and its cancel path tears the attempt down.
(let ()
  (define silent (udp-open-socket "127.0.0.1" #f))
  (udp-bind! silent "127.0.0.1" 0)
  (define-values (_addr silent-port _peer _peer-port) (udp-addresses silent #t))
  (define started (current-inexact-milliseconds))
  (define failure
    (parameterize ([current-pump-deadline (+ started 300)])
      (with-handlers ([exn:fail:glowcap? values])
        (dial-byte-transport (make-string 64 #\a)
                             (format "127.0.0.1:~a" silent-port)
                             IROH-REACH-DIRECT)
        'connected)))
  (define elapsed (- (current-inexact-milliseconds) started))
  (expect (and (exn:fail:glowcap? failure)
               (= ERR-TIMEOUT (exn:fail:glowcap-code failure))
               (regexp-match? #rx"^iroh: iroh dial [0-9]+ did not connect"
                              (exn-message failure)))
          (format "iroh dial: a connect that never completes is a typed timeout, got ~s"
                  failure))
  (expect (< elapsed 5000)
          (format "iroh dial: the connect timeout took ~ams" (round elapsed)))
  (udp-close silent))
(printf "racket test OK: an iroh dial that never connects times out inside its deadline\n")

;; A listener accepts a session whose dialer refused the handshake, and its
;; handle is released before the application serves it. Serving it then
;; reports the closed session and never hands the released handle back to the
;; driver, which once answered SessionNotOwned from freed memory. Whether the
;; close event or the accept comes first is a race here; rejected-handshake.rkt
;; pins the close-first order.
(let ()
  (define honest (listen-keyed-tcp "127.0.0.1" 0 #:seed (make-bytes 32 #x72)))
  (define designator (locator-designator (server-locator honest)))
  (server-close! honest)
  (define squatter (listen-keyed-tcp "127.0.0.1" 0 #:seed (make-bytes 32 #x73)))
  (define accepted (make-channel))
  (define acceptor (thread (lambda () (channel-put accepted (accept squatter)))))
  (define refusal
    (with-handlers ([exn:fail:glowcap? values])
      (open-test-session (keyed-tcp-locator designator "127.0.0.1" (server-port squatter)))
      'connected))
  (expect (exn:fail:glowcap? refusal) "released handle: a dial to the wrong key was accepted")
  (define c (sync/timeout 10 accepted))
  (expect c "released handle: the squatter never accepted the refused dial")
  ;; The loop releases the handle itself when the close arrives after the
  ;; accept. When the close came first, the accept's wrap released it.
  (with-handlers ([exn:fail:glowcap? void]) ; tolerant: the refused session closes failed
    (parameterize ([current-pump-deadline (+ (current-inexact-milliseconds) 10000)])
      (session-close! c)))
  (expect (session-released? c) "released handle: closing the refused session kept its handle")
  (define served
    (with-handlers ([exn:fail:glowcap? values])
      (parameterize ([current-pump-deadline (+ (current-inexact-milliseconds) 10000)])
        (session-serve c))
      'served))
  (expect (not (and (exn:fail:glowcap? served)
                    (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code served))))
          (format "released handle: serve handed the released handle to the driver: ~a"
                  (and (exn? served) (exn-message served))))
  (expect (not (session-partner-abort c)) "released handle: the dialer refused before sending an abort")
  (thread-wait acceptor)
  (server-close! squatter))
(printf "racket test OK: serving an already released session never reads its handle\n")
