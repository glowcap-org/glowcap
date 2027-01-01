#lang racket/base
;; Shared ownership for the Racket scenario modules: assertion
;; reporting, fresh Runtime/session construction, aggregate Runtime teardown,
;; the one counter actor several independent scenarios exercise, and the seams
;; that stop a thread at a chosen point.

(require "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         (only-in "../../private/session.rkt" build-session)
         (only-in "../../private/session/state.rkt" session-released? session-wire-failure)
         (only-in "../../private/session/establish.rkt"
                  establish-accepted-session establish-dialed-locator-session)
         (only-in "../../private/host.rkt" make-host host-set-session-limits!)
         (only-in "../../private/host/state.rkt"
                  call-with-host host-lock-waiter? host-ptr host-released?)
         (only-in "../../private/async.rkt"
                  async-transport async-transport-write-frame! async-transport-flush!
                  async-transport-read-some! async-transport-close! port-transport)
         (only-in "../../private/constants.rkt" DESIGNATOR-SCHEME-ADDRESS LOCAL-TURN-BUDGET-DEFAULT)
         (only-in "../../private/locator.rkt" call-with-locator-view)
         (only-in "../../private/errors.rkt"
                  check/host
                  exn:fail:glowcap-secondary-code exn:fail:glowcap-secondary-name
                  exn:fail:glowcap-secondary-count)
         (only-in "../../private/ffi-shared.rkt" pin-immobile)
         (only-in "../../private/ffi-host.rkt"
                  glowcap_host_session_open_dialed_locator
                  glowcap_host_session_open_accepted)
         racket/random
         racket/runtime-path
         racket/tcp)

(provide expect
         fail
         unfailing
         failing
         perhaps-failing
         saying
         test-hook
         open-test-session
         open-dialed-over
         open-accepted-over
         within
         completes
         dial-socket
         with-socket-pair
         establish-pair
         close-test-runtimes!
         start-sniffing-relay
         sync-idle!
         await
         hold-host-lock
         pause-after-lock
         (struct-out rig) open-rig close-rig! fetch-while-serving serve-accepted
         park-until-closed discard-kept?
         ^counter)

;; A failure must not swallow the successful boundaries that preceded it.
(file-stream-buffer-mode (current-output-port) 'line)

(define-runtime-path private-modules "../../private")
(define-namespace-anchor here)

;; The value of `name` in the private module `file`, which a test replaces or binds: a box
;; around a library call, or a parameter that holds a time. The module must not provide it,
;; so no program that requires the module can.
(define (test-hook file name)
  (define path (build-path private-modules file))
  (parameterize ([current-namespace (namespace-anchor->empty-namespace here)])
    (dynamic-require path #f)
    (when (dynamic-require path name (lambda () #f))
      (fail (format "~a provides ~a, which only a test may reach" file name)))
    (namespace-variable-value name #f #f (module->namespace path))))

;; Each call models a distinct peer unless it explicitly supplies a Host.
;; Accordingly each helper call opens one test-owned Runtime; sharing one here
;; would silently reuse peer identity and reject a second session to the same
;; partner as a duplicate pair. The aggregate retires every Runtime at teardown.
;; A locator's own profile picks the provider, so a session dials with exactly
;; the profile its listener registered and an adopted Host's loop agrees.
(define (provider-for loc)
  (define profile
    (cond [(equal? (locator-transport loc) TRANSPORT-CLEAR-KEYED-TCP) TCP-PROFILE-CLEAR-KEYED-TCP]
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

;; Run `thunk` as `within` does, and fail when it raises.
(define (completes seconds what thunk)
  (define outcome (within seconds what thunk))
  (when (exn? outcome) (fail (format "~a raised: ~s" what outcome))))

;; Close `m`, whose one session is `c`. The close raises the failure `c` ended with while
;; the Host still holds `c`, and nothing else. A Host that the scenario closed would only
;; repeat an outcome the scenario has judged.
(define (close-session-host! m c)
  (unless (unbox (host-released? m))
    (define held? (not (session-released? c)))
    (define outcome (within 5 "a Host close" (lambda () (host-close! m))))
    (define failure (unbox (session-wire-failure c)))
    (expect (or (void? outcome) (and held? (eq? outcome failure)))
            (format "a Host close raised ~s, and its session ended with ~s" outcome failure))))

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
    ;; A scenario breaks this reader or cuts its socket, and judges the other side.
    (thread (lambda () (with-handlers ([exn:break? void] [exn:fail? void])
                         (session-serve accepted)))))
  (define sink (within 5 "the fetch" (lambda () (session-fetch dialed "sink"))))
  (when (exn? sink) (raise sink))
  (use dialed dialer sink reader out)
  (tcp-close listener)
  (close-session-host! exporter accepted))

(define (close-test-runtimes!)
  (for ([runtime (in-list (unbox extra-runtimes))])
    (runtime-close! runtime))
  (set-box! extra-runtimes '()))

(define (fail msg)
  (eprintf "racket test FAILED: ~a\n" msg)
  (exit 1))

(define (expect cond msg)
  (unless cond (fail msg)))

;; Whether an exception's message matches `pattern`.
(define ((saying pattern) raised)
  (and (exn:fail? raised) (regexp-match? pattern (exn-message raised))))

;; Run a body that must not fail. One that a scenario starts on its own thread has nobody
;; else to hear of its failure.
(define-syntax-rule (unfailing body ...)
  (run-to-end #f #t (lambda () body ...)))

;; Run a body that must raise `expected`, which is a glowcap code, a pattern its message
;; matches, or the exact exception.
(define-syntax-rule (failing expected body ...)
  (run-to-end expected #f (lambda () body ...)))

;; Run a body that races the end of what it uses, so it may also return.
(define-syntax-rule (perhaps-failing expected body ...)
  (run-to-end expected #t (lambda () body ...)))

(define (run-to-end expected may-return? thunk)
  (define (expected? error)
    (cond
      [(regexp? expected) ((saying expected) error)]
      [(exn? expected) (eq? error expected)]
      [else (and (exn:fail:glowcap? error) (eqv? (exn:fail:glowcap-code error) expected))]))
  (define failure (with-handlers ([exn:fail? values]) (thunk) #f))
  (cond
    [failure
     (expect (expected? failure) (format "a body failed unexpectedly: ~s" failure))]
    [else (expect may-return? (format "a body returned without raising ~s" expected))]))

;; A relay between a dialing client and `target-port` that lets a scenario
;; observe or sever either wire direction without replacing either high-level
;; endpoint. It ends by closing the four ports under its own reads and writes, so an
;; error on any of them is how its threads stop.
(define (start-sniffing-relay target-port on-chunk
                              #:before-connect [before-connect void]
                              #:on-return-chunk [on-return-chunk #f])
  (define lst (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_h port _rh _rp) (tcp-addresses lst #t))
  (thread
   (lambda ()
     (with-handlers ([exn:fail? void])
       (define-values (cin cout) (tcp-accept lst))
       (before-connect)
       (define-values (sin sout) (tcp-connect "127.0.0.1" target-port))
       (define (close-all!)
         (for-each (lambda (p) (with-handlers ([exn:fail? void])
                                 (if (input-port? p) (close-input-port p) (close-output-port p))))
                   (list cout sout cin sin)))
       (define (pump-side in out watch)
         (thread
          (lambda ()
            (with-handlers ([exn:fail? void])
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

;; ── A session whose accepting side can stall, fail, or end ───────────────────
;; One session over pipes, seen from its accepting side. `end-stream!` ends the
;; dialing side's stream and leaves that side reading. `on-write` runs before
;; each frame the accepting side writes, and `on-read` before each read.
;; `unanswered` holds the resolver of the last call to the dialing side's "silent".
(struct rig (exporter dialer accepted dialed end-stream!
             on-write on-read at-end closed closes on-close unanswered))

(define (open-rig publish! #:high-water [high-water #f]
                  #:turn-budget [turn-budget LOCAL-TURN-BUDGET-DEFAULT])
  (define-values (calls-in calls-out) (make-pipe))
  (define-values (replies-in replies-out) (make-pipe))
  (define exporter (make-host (crypto-random-bytes 32) #:local-turn-budget turn-budget))
  (define dialer (make-host (crypto-random-bytes 32)))
  (when high-water (host-set-session-limits! exporter #:outbound-high-water-bytes high-water))
  (publish! exporter)
  ;; Its answer waits, so the dialing side writes nothing after its stream ended.
  (define unanswered (box #f))
  (host-publish dialer "silent"
                (lambda (_method . _args) (set-box! unanswered (host-defer-turn dialer)) (void)))
  (define ports (port-transport calls-in replies-out))
  (define on-write (box void))
  (define on-read (box void))
  (define at-end (make-semaphore 0))
  (define closed (make-semaphore 0))
  (define closes (box 0))
  (define on-close (box void))
  (define-values (accepted dialed)
    (establish-pair
     exporter dialer 9012
     (async-transport
      (lambda (frame)
        ((unbox on-write))
        ((async-transport-write-frame! ports) frame))
      (async-transport-flush! ports)
      (lambda (wake)
        ((unbox on-read))
        (define taken ((async-transport-read-some! ports) wake))
        (when (eof-object? taken) (semaphore-post at-end))
        taken)
      (lambda ()
        (set-box! closes (add1 (unbox closes)))
        ((unbox on-close))
        (semaphore-post closed)
        ((async-transport-close! ports))))
     (port-transport replies-in calls-out)))
  (rig exporter dialer accepted dialed
       ;; `cut` is the start of a frame the partner never completes.
       (lambda ([cut #""]) (write-bytes cut calls-out) (close-output-port calls-out))
       on-write on-read at-end closed closes on-close unanswered))

(define (close-rig! r)
  (close-session-host! (rig-dialer r) (rig-dialed r))
  (close-session-host! (rig-exporter r) (rig-accepted r)))

;; Fetch from a partner that serves only until the fetch settles.
(define (fetch-while-serving c partner name)
  (define serving
    (thread (lambda () (with-handlers ([exn:break? void]) (session-serve partner)))))
  (define fetched (within 5 (format "the fetch of ~a" name) (lambda () (session-fetch c name))))
  (when (exn? fetched) (raise fetched))
  (break-thread serving)
  (expect (sync/timeout 5 serving) "a broken serve returns")
  fetched)

;; Serve the accepting side on a thread, and return it with the box its outcome
;; lands in.
(define (serve-accepted r)
  (define outcome (box 'unfinished))
  (values
   (thread
    (lambda ()
      (set-box! outcome (with-handlers ([exn:fail? values]) (session-serve (rig-accepted r))))))
   outcome))

(define (park-until-closed r)
  (sync (semaphore-peek-evt (rig-closed r)))
  (error "the channel closed under a parked write"))

;; Whether `failure` has `code` and one consequence, the library's own report of what
;; the end of the session discarded.
(define (discard-kept? failure code [name "ReceivedInputDiscarded"])
  (and (exn:fail:glowcap? failure)
       (= (exn:fail:glowcap-code failure) code)
       (equal? (exn:fail:glowcap-secondary-code failure) ERR-SESSION)
       (equal? (exn:fail:glowcap-secondary-name failure) name)
       (= (exn:fail:glowcap-secondary-count failure) 1)))
