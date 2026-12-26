#lang racket/base
;; One family of the Racket binding's test suite, loadable on its own.

(require "prelude.rkt")

;; ── Object-capability forwarding proxies over the wire (ADR-0016) ─────────────
;; The client spawns a local tool and passes it as an argument to the host, which
;; sees a far reference and wraps it in a caretaker and an attenuator, handing the
;; proxies back. A call through the caretaker proxy forwards across the host back
;; to the client's tool (the far deferred-answer path) and settles the caller's
;; answer; the attenuator passes only its allow-listed verb; and a revoke breaks
;; every later call.
(define (^tool bcom)
  (methods
   [(add n) (+ n 1)]
   [(get) 7]))

(define mb-server (listen "127.0.0.1" 0))
(define mb-ready (make-semaphore 0))
(define mb-ch (make-channel))
(define mb-host
  (thread
   (lambda ()
     (with-handlers ([(lambda (_) #t) (lambda (e) (channel-put mb-ch e))])
       (define hsession (accept mb-server))
       ;; The caretaker the host hands out, stashed so `revoke` can sever it.
       (define proxy-box (box #f))
       (session-publish hsession "root"
                     (lambda (bcom)
                       (methods
                        [(make-proxy tool)
                         (define proxy (session-caretaker hsession tool))
                         (set-box! proxy-box proxy)
                         proxy]
                        [(make-readonly tool) (session-attenuate hsession tool '("get"))]
                        [(revoke) (session-revoke! hsession (unbox proxy-box)) "revoked"])))
       (semaphore-post mb-ready)
       (session-serve hsession)
       (channel-put mb-ch 'served)))))

(define mb-session (open-test-session (tcp-locator "127.0.0.1" (server-port mb-server))))
(semaphore-wait mb-ready)
(define mb-tool (session-spawn mb-session ^tool))
(define mb-root (session-fetch mb-session "root"))

;; Live caretaker: a call forwards across the host to the client's far tool.
(define mb-proxy (session-send mb-session mb-root 'make-proxy mb-tool))
(expect mb-proxy "proxy: the host returned a caretaker proxy")
(expect (= 42 (session-send mb-session mb-proxy 'add 41)) "proxy: caretaker forwards to the far tool")

;; Attenuator: the allow-listed verb forwards; any other breaks.
(define mb-ro (session-send mb-session mb-root 'make-readonly mb-tool))
(expect (= 7 (session-send mb-session mb-ro 'get)) "proxy: attenuator forwards an allowed verb")
(define mb-denied
  (with-handlers ([exn:fail:glowcap? (lambda (e) e)])
    (session-send mb-session mb-ro 'add 1) #f))
(expect (and (exn:fail:glowcap? mb-denied)
             (regexp-match? #rx"Attenuated" (exn-message mb-denied)))
        "proxy: an out-of-list verb breaks Attenuated")

;; Revoke: every later call through the proxy breaks.
(void (session-send mb-session mb-root 'revoke))
(define mb-severed
  (with-handlers ([exn:fail:glowcap? (lambda (e) e)])
    (session-send mb-session mb-proxy 'add 1) #f))
(expect (and (exn:fail:glowcap? mb-severed)
             (regexp-match? #rx"Revoked" (exn-message mb-severed)))
        "proxy: a revoked proxy breaks Revoked")

(session-close! mb-session)
(define mb-host-result (channel-get mb-ch))
(when (exn? mb-host-result) (raise mb-host-result))
(expect (eq? 'served mb-host-result) "proxy: host served to a clean close")
(server-close! mb-server)

(printf "racket test OK: forwarding proxies forward, attenuate, and revoke over the wire\n")

;; ── A forwarding proxy answers its host's own local call (ADR-0016) ────────────
;; The wart this closes: a caretaker proxy is an ordinary spawned actor, so
;; its own host calls it locally exactly as a partner calls it over the wire. A
;; caretaker over a *local* tool answers a local send; a caretaker over a *far*
;; tool forwards across the wire and the local send still settles; and a revoke
;; breaks the local call too, no second-class behavior on the hosting side.
(define (^ping bcom) (methods [(ping) 99]))
(define (^doubler bcom) (methods [(double n) (* n 2)]))

(define lc-server (listen "127.0.0.1" 0))
(define lc-ready (make-semaphore 0))
(define lc-ch (make-channel))
(define lc-host
  (thread
   (lambda ()
     (with-handlers ([(lambda (_) #t) (lambda (e) (channel-put lc-ch e))])
       (define hsession (accept lc-server))
       (session-publish hsession "tool" ^ping)
       (semaphore-post lc-ready)
       (session-serve hsession)
       (channel-put lc-ch 'served)))))

(define lc-runtime (open-runtime #:providers (list (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP))))))
(define lc-session (runtime-connect lc-runtime (tcp-locator "127.0.0.1" (server-port lc-server))))
(semaphore-wait lc-ready)

;; A caretaker over a local tool, called locally by its own host.
(define lc-local (session-publish lc-session "local-double" ^doubler))
(define lc-care (session-caretaker lc-session lc-local))
(expect (= 42 (session-send lc-session lc-care 'double 21))
        "local-call: a local proxy answers a local call")

;; A caretaker over a far tool, called locally: the proxy forwards across the wire
;; and the local send still settles on the partner's reply.
(define lc-far (session-fetch lc-session "tool"))
(define lc-care-far (session-caretaker lc-session lc-far))
(expect (= 99 (session-send lc-session lc-care-far 'ping))
        "local-call: a local call over a far tool settles")

;; Revoke severs the local call exactly as it severs a partner's.
(session-revoke! lc-session lc-care)
(define lc-severed
  (with-handlers ([exn:fail:glowcap? (lambda (e) e)])
    (session-send lc-session lc-care 'double 1) #f))
(expect (and (exn:fail:glowcap? lc-severed)
             (regexp-match? #rx"Revoked" (exn-message lc-severed)))
        "local-call: revoke breaks a local call too")

(define lc-retained (session-published-ref lc-session "local-double"))
(expect (equal? lc-retained lc-local) "release: another occurrence holds the same target")
(session-release! lc-session lc-local)
(for ([invoke (in-list
               (list (lambda () (session-send lc-session lc-local 'double 1))
                     (lambda () (session-await lc-session (session-send-promise lc-session lc-local 'double 1)))
                     (lambda () (session-tell lc-session lc-local 'double 1))))])
  (define refused
    (with-handlers ([exn:fail? (lambda (e) (regexp-match? #rx"released" (exn-message e)))])
      (invoke)
      #f))
  (expect refused "release: a spent occurrence cannot invoke a still-live local target"))
(expect (= 42 (session-send lc-session lc-retained 'double 21))
        "release: the other occurrence stays usable")

;; FFI release succeeds before the driver drains its consequences. A drain
;; refusal cannot turn that committed release into a retryable operation; the
;; still-live Host owns the exact failure and the FFI queue owns the work.
(define lc-last (session-published-ref lc-session "local-double"))
(define lc-effects-failure (exn:fail "release effects refused" (current-continuation-marks)))
;; Run `thunk` with this session's post-commit drain intercepted on this
;; thread only; `intercept` receives the original hook to delegate to.
(define (with-release-drain-hook intercept thunk)
  (define original (unbox loop-drain-hook))
  (define owner (current-thread))
  (dynamic-wind
   (lambda ()
     (set-box! loop-drain-hook
               (lambda (m lp)
                 (if (and (eq? m (session-host lc-session))
                          (eq? owner (current-thread)))
                     (intercept original m lp)
                     (original m lp)))))
   thunk
   (lambda () (set-box! loop-drain-hook original))))
(define (with-refused-release-drain thunk)
  (with-release-drain-hook (lambda (_original _m _lp) (raise lc-effects-failure)) thunk))
(define lc-release-failure
  (with-handlers ([exn:fail? values])
    (with-refused-release-drain (lambda () (session-release! lc-session lc-retained)))
    #f))
(expect (not lc-release-failure) "release: a committed release reports success")
(expect (eq? (host-runtime-primary (session-host lc-session)) lc-effects-failure)
        "release: the surviving Host retains the exact drain refusal")
(expect (ref-released? lc-retained) "release: committed FFI release spends the wrapper before effects")
(expect
 (with-handlers ([exn:fail? (lambda (e) (regexp-match? #rx"already released" (exn-message e)))])
   (session-release! lc-session lc-retained)
   #f)
 "release: failed effects cannot authorize a second FFI release")
(expect (= 42 (session-send lc-session lc-last 'double 21)) "release: the remaining retain was not spent")

;; An operator interrupt during the post-commit drain is not a Host failure.
;; It escapes as a break, the committed release stays spent, and the Host's
;; retained failure is untouched.
(define (with-breaking-release-drain thunk)
  (with-release-drain-hook
   (lambda (original m lp) (break-thread (current-thread)) (original m lp))
   thunk))
(expect
 (with-handlers ([exn:break? (lambda (_) #t)])
   (with-breaking-release-drain
    (lambda ()
      (session-release! lc-session lc-last)
      ;; Delivery may wait for the next break-enabled point; a bounded wait
      ;; turns an absorbed break into a failure rather than a hang.
      (sync/enable-break (alarm-evt (+ (current-inexact-milliseconds) 2000)))))
   #f)
 "release: an interrupt during the drain escapes as a break")
(expect (ref-released? lc-last) "release: an interrupted drain leaves the committed release spent")
(expect (eq? (host-runtime-primary (session-host lc-session)) lc-effects-failure)
        "release: an interrupt is not recorded as a Host failure")
(expect
 (with-handlers ([exn:fail? (lambda (e) (regexp-match? #rx"already released" (exn-message e)))])
   (session-release! lc-session lc-last)
   #f)
 "release: an interrupted drain cannot authorize a second FFI release")

(define lc-vow (session-send-promise lc-session lc-far 'ping))
(define lc-closed-host (make-fresh-host))
(host-close! lc-closed-host)
(expect
 (with-handlers ([(saying #rx"host released") (lambda (_) #t)])
   (release-vow-from-host! lc-closed-host lc-vow)
   #f)
 "vow release: a closed Host refuses admission")
(expect (unbox (session-vow-release-armed lc-vow)) "vow release: admission refusal stays retryable")

(define lc-vow-release-failure
  (with-handlers ([exn:fail? values])
    (with-refused-release-drain (lambda () (release-vow! lc-vow)))
    #f))
(expect (not lc-vow-release-failure) "vow release: a committed release reports success")
(expect (not (unbox (session-vow-release-armed lc-vow)))
        "vow release: failed effects cannot rearm a committed FFI release")
(release-vow! lc-vow)

(session-close! lc-session)
(define lc-host-result (channel-get lc-ch))
(when (exn? lc-host-result) (raise lc-host-result))
(server-close! lc-server)
(for ([_ (in-range 2)])
  (define observed
    (with-handlers ([exn:fail? values])
      (runtime-close! lc-runtime)
      #f))
  (expect (eq? observed lc-effects-failure)
          "release: Runtime close repeatedly returns the exact retained drain failure"))

(printf "racket test OK: a forwarding proxy answers its host's own local call (local and far target)\n")

;; ── The callback latch crosses the binding ────────────────────────────────────
;; A behavior that reaches for a host-driving verb mid-turn (session-fetch, here)
;; is refused by the C tier before it can block, the refusal surfaces as the
;; method's own raise, and the answer breaks with it. The turn neither
;; deadlocks nor corrupts the host. This is the loud edge of the binding rule
;; that a handler must not drive (or block on) the host inside its own turn.
;; The connection stays fully usable afterwards.
(define rt-server (listen "127.0.0.1" 0))
(define rt-ready (make-semaphore 0))
(define rt-ch (make-channel))
(define rt-host
  (thread
   (lambda ()
     (define hsession (accept rt-server))
     (session-publish hsession "svc"
                   (lambda (bcom)
                     (methods
                      [(reenter) (session-fetch hsession "nested")]
                      [(ping) (sym "pong")])))
     (semaphore-post rt-ready)
     (with-handlers ([(lambda (_) #t) (lambda (e) (channel-put rt-ch e))])
       (session-serve hsession)
       (channel-put rt-ch 'served)))))

(define rt-session (open-test-session (tcp-locator "127.0.0.1" (server-port rt-server))))
(semaphore-wait rt-ready)
(define rt-cap (session-fetch rt-session "svc"))
(define rt-broken
  (with-handlers ([exn:fail:glowcap? values])
    (session-send rt-session rt-cap 'reenter) #f))
(expect (exn:fail:glowcap? rt-broken)
        "reentry: a mid-turn driving verb breaks the answer")
;; The turn unwound cleanly: the same session still answers.
(expect (equal? (sym "pong") (session-send rt-session rt-cap 'ping))
        "reentry: the connection survives the refused turn")
(session-close! rt-session)
(define rt-host-result (channel-get rt-ch))
(when (exn? rt-host-result) (raise rt-host-result))
(server-close! rt-server)

(printf "racket test OK: a behavior's mid-turn driving verb is refused and breaks its own answer\n")

;; ── A proxy keeps its target ─────────────────────────────────────────────────
;; Each proxy below holds the only reference to the tool it forwards to. The
;; unheld actor is the control: once a collection drops its export row, the
;; same collection has had its chance at the tools, and both still answer.
(define kt-server (listen "127.0.0.1" 0))
(define kt-serving (thread (lambda () (session-serve (accept kt-server)))))
(define kt-session (open-test-session (tcp-locator "127.0.0.1" (server-port kt-server))))
(define kt-host (session-host kt-session))
(define kt-care (session-caretaker kt-session (session-spawn kt-session ^tool)))
(define kt-limited (session-attenuate kt-session (session-spawn kt-session ^tool) '("get")))
(define kt-tick (host-spawn kt-host (lambda (method . args) (void))))
(define (kt-exports) (hash-count (vat-exports (session-vat kt-session))))
(define kt-held (kt-exports))
(void (session-spawn kt-session ^tool))
(expect (= (add1 kt-held) (kt-exports)) "proxy target: the control actor was not exported")
(let settle ([rounds 60])
  (collect-garbage)
  (sleep 0)
  (drain-host-gc! kt-host)
  (host-send kt-host kt-tick 'tick)
  (when (and (> (kt-exports) kt-held) (> rounds 1)) (settle (sub1 rounds))))
(expect (= kt-held (kt-exports))
        (format "proxy target: ~a exports survived collection instead of ~a" (kt-exports) kt-held))
(expect (= 42 (session-send kt-session kt-care 'add 41))
        "proxy target: a caretaker lost its target to a collection")
(expect (= 7 (session-send kt-session kt-limited 'get))
        "proxy target: an attenuator lost its target to a collection")
(session-close! kt-session)
(thread-wait kt-serving)
(server-close! kt-server)

(printf "racket test OK: a forwarding proxy keeps its target through a collection\n")
