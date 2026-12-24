#lang racket/base
;; Shared ownership for the Racket scenario modules: assertion
;; reporting, fresh Runtime/session construction, aggregate Runtime teardown,
;; the one counter actor several independent scenarios exercise, and the seams
;; that stop a thread at a chosen point.

(require "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         (only-in "../../private/session.rkt" build-session)
         (only-in "../../private/session/establish.rkt"
                  establish-accepted-session establish-dialed-locator-session)
         (only-in "../../private/host.rkt" make-host)
         (only-in "../../private/host/state.rkt" call-with-host host-lock-waiter? host-ptr)
         (only-in "../../private/async.rkt" port-transport)
         (only-in "../../private/constants.rkt" DESIGNATOR-SCHEME-ADDRESS)
         (only-in "../../private/locator.rkt" call-with-locator-view)
         (only-in "../../private/errors.rkt" check/host)
         (only-in "../../private/ffi-shared.rkt" pin-immobile)
         (only-in "../../private/ffi-host.rkt"
                  glowcap_host_session_open_dialed_locator
                  glowcap_host_session_open_accepted)
         racket/random
         racket/tcp)

(provide expect
         fail
         open-test-session
         open-dialed-over
         open-accepted-over
         within
         dial-socket
         with-socket-pair
         establish-pair
         close-test-runtimes!
         start-sniffing-relay
         sync-idle!
         await
         hold-host-lock
         pause-after-lock
         ^counter)

;; A failure must not swallow the successful boundaries that preceded it.
(file-stream-buffer-mode (current-output-port) 'line)

;; Each call models a distinct peer unless it explicitly supplies a Host.
;; Accordingly each helper call opens one test-owned Runtime; sharing one here
;; would silently reuse peer identity and reject a second session to the same
;; partner as a duplicate pair. The aggregate retires every Runtime at teardown.
;; A locator's own profile picks the provider, so a session dials with exactly
;; the profile its listener registered and an adopted Host's loop agrees.
(define (provider-for loc)
  (define profile
    (cond [(equal? (locator-transport loc) TRANSPORT-KEYED-TCP) TCP-PROFILE-KEYED-TCP]
          [(equal? (locator-transport loc) TRANSPORT-NOISE-TCP) TCP-PROFILE-NOISE-TCP]
          [else TCP-PROFILE-TCP]))
  (tcp-provider (make-tcp-config #:profiles (list profile))))
(define extra-runtimes (box '()))

(define (open-test-session loc #:provider [provider (provider-for loc)]
                           #:connector [connector #f] #:adopt-host [adopted-host #f]
                           #:codec [codec #f] #:captp-version [captp-version #f]
                           #:features [features #f]
                           #:handshake-timeout-ms
                           [handshake-timeout-ms HANDSHAKE-TIMEOUT-MS])
  (define runtime
    (open-runtime
     #:providers (and (not connector) (list provider))
     #:connectors (and connector (list connector))
     #:adopt-host adopted-host #:codec codec
     #:captp-version captp-version #:features features
     #:handshake-timeout-ms handshake-timeout-ms))
  (set-box! extra-runtimes (cons runtime (unbox extra-runtimes)))
  (runtime-connect runtime loc))

;; Mint either half of a byte-fed Host session over an arbitrary transport.
;; These helpers stop before establishment so each scenario can drive the
;; precise hello or untrusted-frame boundary it owns.
(define (open-dialed-over m transport-name designator tr)
  (call-with-locator-view (locator transport-name designator (hash) 'boolean-false)
    (lambda (view)
      (call-with-host m
        (lambda ()
          (define-values (rc ptr)
            (glowcap_host_session_open_dialed_locator (host-ptr m) view))
          (check/host rc)
          (build-session m ptr tr #f))))))

(define (open-accepted-over m transport-name designator tr
                            #:designator-scheme designator-scheme)
  (define tb (string->bytes/utf-8 transport-name))
  (define db (string->bytes/utf-8 designator))
  ;; These scenarios know the accepted endpoint they model. An empty address
  ;; retains the binding's unreachable-client posture.
  (define hb db)
  (call-with-host m
    (lambda ()
      (define tpin (pin-immobile tb))
      (define dbpin (pin-immobile db))
      (define hbpin (pin-immobile hb))
      (define-values (rc ptr)
        (glowcap_host_session_open_accepted (host-ptr m)
                                             tpin (bytes-length tb)
                                             designator-scheme
                                             dbpin (bytes-length db)
                                             hbpin (bytes-length hb)))
      (check/host rc)
      (build-session m ptr tr #f))))

;; Run `thunk` on its own thread and return its value or the exception it
;; raised, or fail once it outlasts `seconds`.
(define (within seconds what thunk)
  (define result (make-channel))
  (thread (lambda () (channel-put result (with-handlers ([exn? values]) (thunk)))))
  (define outcome (sync/timeout seconds (wrap-evt result list)))
  (unless outcome (fail (format "~a did not finish within ~a seconds" what seconds)))
  (car outcome))

;; Dial `port` as `open-tcp-byte-transport` does, and keep the output port, whose
;; readiness says whether the socket still takes bytes.
(define (dial-socket port)
  (define connection (make-custodian))
  (define-values (in out)
    (parameterize ([current-custodian connection]) (tcp-connect "127.0.0.1" port)))
  (values (port-transport in out #:custodian connection) out))

;; Open one session between two Hosts over the given transports and return its
;; accepted and dialed ends.
(define (establish-pair exporter dialer port accepted-transport dialed-transport)
  (define accepted-ch (make-channel))
  (void
   (thread
    (lambda ()
      (channel-put
       accepted-ch
       (with-handlers ([exn? values])
         (establish-accepted-session exporter "tcp" (format "127.0.0.1:~a" port)
                                     accepted-transport
                                     #:designator-scheme DESIGNATOR-SCHEME-ADDRESS
                                     #:verified-channel-key #f
                                     #:handshake-timeout-ms 5000))))))
  (define dialed
    (establish-dialed-locator-session dialer (tcp-locator "127.0.0.1" port)
                                      dialed-transport
                                      #:verified-channel-key #f
                                      #:handshake-timeout-ms 5000))
  (define accepted (channel-get accepted-ch))
  (when (exn? accepted) (raise accepted))
  (values accepted dialed))

;; Two Hosts with one byte-fed session between them over real sockets. `use`
;; receives the dialing session, its Host, a far capability, the thread that
;; reads for the partner, and the dialing socket's output port. Breaking that
;; thread leaves a live partner that reads nothing.
;; `wrap` stands between the dialing session and its transport.
;; `make-sink` takes the partner's Host and returns the behavior the capability
;; names.
(define (with-socket-pair use #:wrap [wrap values]
                          #:sink [make-sink (lambda (_exporter) (lambda (_method . _args) #t))])
  (define listener (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_host port _remote _remote-port) (tcp-addresses listener #t))
  (define exporter (make-host (crypto-random-bytes 32)))
  (define dialer (make-host (crypto-random-bytes 32)))
  (host-publish exporter "sink" (make-sink exporter))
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
  (define-values (dialed-transport out) (dial-socket port))
  (define dialed
    (establish-dialed-locator-session dialer (tcp-locator "127.0.0.1" port)
                                      (wrap dialed-transport)
                                      #:verified-channel-key #f
                                      #:handshake-timeout-ms 5000))
  (define accepted (channel-get accepted-ch))
  (when (exn? accepted) (raise accepted))
  (define reader
    (thread (lambda () (with-handlers ([exn? void]) (session-serve accepted)))))
  (define sink (within 5 "the fetch" (lambda () (session-fetch dialed "sink"))))
  (when (exn? sink) (raise sink))
  (use dialed dialer sink reader out)
  (tcp-close listener)
  (within 5 "the partner's Host close" (lambda () (host-close! exporter))))

(define (close-test-runtimes!)
  (for ([runtime (in-list (unbox extra-runtimes))])
    (runtime-close! runtime))
  (set-box! extra-runtimes '()))

(define (fail msg)
  (eprintf "racket test FAILED: ~a\n" msg)
  (exit 1))

(define (expect cond msg)
  (unless cond (fail msg)))

;; A relay between a dialing client and `target-port` that lets a scenario
;; observe or sever either wire direction without replacing either high-level
;; endpoint.
(define (start-sniffing-relay target-port on-chunk
                              #:before-connect [before-connect void]
                              #:on-return-chunk [on-return-chunk #f])
  (define lst (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_h port _rh _rp) (tcp-addresses lst #t))
  (thread
   (lambda ()
     (with-handlers ([(lambda (_) #t) void])
       (define-values (cin cout) (tcp-accept lst))
       (before-connect)
       (define-values (sin sout) (tcp-connect "127.0.0.1" target-port))
       (define (close-all!)
         (for-each (lambda (p) (with-handlers ([(lambda (_) #t) void])
                                 (if (input-port? p) (close-input-port p) (close-output-port p))))
                   (list cout sout cin sin)))
       (define (pump-side in out watch)
         (thread
          (lambda ()
            (with-handlers ([(lambda (_) #t) void])
              (let loop ()
                (define buf (make-bytes 65536))
                (define n (read-bytes-avail! buf in))
                (cond
                  [(eof-object? n) (close-all!)]
                  [else
                   (define chunk (subbytes buf 0 n))
                   (cond
                     [(and watch (eq? 'close (watch chunk))) (close-all!)]
                     [else (write-bytes chunk out) (flush-output out) (loop)])]))))))
       (pump-side cin sout on-chunk)
       (pump-side sin cout on-return-chunk))))
  (values lst port))

;; A Goblins-faithful actor used by the local-vat, time-travel, and transport
;; scenarios. `add` becomes a fresh behavior through `bcom`; `get` reports the
;; current total.
(define (^counter bcom n)
  (methods
   [(add x) (bcom (^counter bcom (+ n x)) (+ n x))]
   [(get) n]))

;; ── Ending a thread at a chosen point ────────────────────────────────────────
;; `sync-idle!` marks the point. It returns once every other thread is blocked.
(define (sync-idle!)
  (expect (sync/timeout 5 (system-idle-evt)) "the other threads never came to rest"))

(define (await what evt)
  (define result (sync/timeout 5 evt))
  (expect result (format "~a did not happen" what))
  result)

;; Hold `m`'s lock on a thread until the returned procedure is called.
(define (hold-host-lock m)
  (define held (make-semaphore 0))
  (define let-go (make-semaphore 0))
  (void (thread (lambda ()
                  (call-with-host
                   m (lambda () (semaphore-post held) (semaphore-wait let-go))))))
  (await "taking the Host lock" held)
  (lambda () (semaphore-post let-go)))

;; Run `thunk` on a thread, let it take and leave `m`'s lock once, and return the
;; thread stopped where it next needs that lock, with a procedure that lets the
;; lock go. The second holder queues for the lock behind the thread. A thread that
;; never needed the lock again, or stopped anywhere else, fails the scenario.
(define (pause-after-lock m thunk)
  (define let-go! (hold-host-lock m))
  (define paused (thread thunk))
  (sync-idle!)
  (define second (make-semaphore 0))
  (define behind (make-semaphore 0))
  (void (thread (lambda ()
                  (call-with-host
                   m (lambda () (semaphore-post second) (semaphore-wait behind))))))
  (sync-idle!)
  (let-go!)
  (await "the second hold of the Host lock" second)
  (sync-idle!)
  (expect (host-lock-waiter? m paused) "the thread did not stop at the Host lock")
  (values paused (lambda () (semaphore-post behind))))
