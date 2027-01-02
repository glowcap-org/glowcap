#lang racket/base
;; The dial executor: one path that turns an OCapN locator into an open,
;; handshaken `session`, shared by Runtime dialing and handoff redemption.
;;
;; Locator semantics belong to OCapN and transport realization belongs to the
;; selected product package. This module only chooses between two explicit
;; seams: a driver-provider for a driver loop or a byte-connector for a
;; byte-fed Host. It never classifies a locator into a transport-specific sum.
;;
;; `late-require` breaks the session ↔ dial cycle: it names session for serve
;; and drain choreography and session/close for terminal close. The public
;; barrel (`glowcap.rkt`) requires dial directly.

(require ffi/unsafe
         "late.rkt"
         (only-in racket/string string-join)
         "constants.rkt"
         "ffi-host.rkt"
         "ffi-shared.rkt"
         "errors.rkt"
         "vat.rkt"
         "locator.rkt"
         "async.rkt"
         "host.rkt"
         "host/state.rkt"
         "transport.rkt"
         (only-in "abi-value.rkt" DEFAULT-FEATURES-SYMBOL)
         "action.rkt"
         "session/state.rkt"
         (only-in "pump.rkt" HANDSHAKE-TIMEOUT-MS no-drain-effects with-host-drain)
         (only-in "turn.rkt" park refuse-wait-in-turn)
         (only-in "session/establish.rkt" handshake-budget-ms))

(late-require
 [#:when-loaded "loop.rkt"
 (open-driver-loop
   driver-loop?
   driver-loop-start!
   driver-loop-abort!
   loop-connect-session)]
 ["session.rkt"
  (session-serve)]
 ["session/close.rkt"
  (session-close!)])

(provide dial-exporter
         run-dial!
         report-dial-cancelled!
         runtime?
         runtime-host
         open-runtime
         runtime-connect
         runtime-close!)

(struct runtime (host mode handshake-timeout-ms) #:transparent)

;; A provider owns its archive and policy. The generic loop confirms the
;; runtime registration through the driver's package authority.
(define (install-provider! lp provider m)
  (unless (driver-provider? provider)
    (raise-argument-error 'open-runtime "driver-provider?" provider))
  ((driver-provider-install! provider) lp m))

(define (dial-byte-fed connector m loc handshake-timeout-ms introducer pending-dial)
  (unless (byte-connector? connector)
    (raise-argument-error 'connect "byte-connector?" connector))
  (define transport (locator-transport loc))
  (unless (byte-connector-supports? connector transport)
    (raise-glowcap 'connect ERR-INVALID-ARGUMENT
                   "the supplied connector does not advertise transport \"~a\""
                   transport))
  ((byte-connector-realize connector) m loc handshake-timeout-ms introducer pending-dial))

;; An adopted Host already has its identity and profile, so every option that
;; would configure a Host this Runtime mints is refused beside it, matching or
;; not.
(define (check-runtime-host-options adopted-host
                                    seed profile codec captp-version features
                                    local-turn-budget)
  (define given
    (for/list ([name (in-list '("#:seed" "#:profile" "#:codec" "#:captp-version"
                                "#:features" "#:local-turn-budget"))]
               [value (in-list (list seed profile codec captp-version features
                                     local-turn-budget))]
               #:when value)
      name))
  (when (and adopted-host (pair? given))
    (raise-glowcap 'open-runtime ERR-INVALID-ARGUMENT
                   "#:adopt-host cannot be combined with Host options (~a)"
                   (string-join given ", "))))

(define (runtime-host-for adopted-host seed profile codec captp-version features
                          local-turn-budget)
  (or adopted-host
      (if seed
          (make-host seed
                     #:profile profile
                     #:codec codec
                     #:captp-version captp-version
                     #:features (or features DEFAULT-FEATURES-SYMBOL)
                     #:local-turn-budget (or local-turn-budget LOCAL-TURN-BUDGET-DEFAULT))
          (make-fresh-host
           #:profile profile
           #:codec codec
           #:captp-version captp-version
           #:features (or features DEFAULT-FEATURES-SYMBOL)
           #:local-turn-budget (or local-turn-budget LOCAL-TURN-BUDGET-DEFAULT)))))

(define (check-composition who values predicate transports-of label)
  (unless (and (list? values) (pair? values) (andmap predicate values))
    (raise-argument-error who (format "non-empty (listof ~a?)" label) values))
  (define seen (make-hash))
  (for* ([value (in-list values)]
         [transport (in-list (transports-of value))])
    (when (hash-ref seen transport #f)
      (raise-glowcap who ERR-INVALID-ARGUMENT
                     "Runtime composition repeats transport \"~a\""
                     transport))
    (hash-set! seen transport #t)))

;; Construct one long-lived Host plus exactly one transport execution model.
;; Provider and connector values retain their own archive/configuration policy;
;; connectors advertise the symbols this binding routes, while the FFI
;; driver registry alone owns provider symbols.
(define (open-runtime #:providers [providers #f]
                      #:connectors [connectors #f]
                      #:adopt-host [adopted-host #f]
                      #:seed [seed #f]
                      #:profile [profile #f]
                      #:codec [codec #f]
                      #:captp-version [captp-version #f]
                      #:features [features #f]
                      #:local-turn-budget [local-turn-budget #f]
                      #:handshake-timeout-ms
                      [handshake-timeout-ms HANDSHAKE-TIMEOUT-MS])
  (when (eq? (and providers #t) (and connectors #t))
    (raise-glowcap 'open-runtime ERR-INVALID-ARGUMENT
                   "supply exactly one of #:providers or #:connectors"))
  ;; A provider may load its library or wait for the endpoint it opens.
  (when providers (refuse-wait-in-turn 'open-runtime))
  (check-runtime-host-options adopted-host seed profile codec captp-version features
                              local-turn-budget)
  (define handshake-ms (or (handshake-budget-ms 'open-runtime handshake-timeout-ms) 0))
  (define m (runtime-host-for adopted-host seed profile codec captp-version features
                              local-turn-budget))
  (cond
    [providers
     (unless (and (list? providers) (pair? providers)
                  (andmap driver-provider? providers))
       (raise-argument-error 'open-runtime
                             "non-empty (listof driver-provider?)"
                             providers))
     (define existing-loop (host-loop-of m))
     (define lp (or existing-loop
                    (open-driver-loop #:host m
                                      #:handshake-ms handshake-ms)))
     (with-handlers ([(lambda (_) #t)
                      (lambda (e)
                        (when (and (not existing-loop) (not adopted-host))
                          (driver-loop-abort! lp))
                        (raise e))])
       (for ([provider (in-list providers)])
         (install-provider! lp provider m))
       (driver-loop-start! lp)
       (runtime m lp handshake-timeout-ms))]
    [else
     (check-composition 'open-runtime connectors byte-connector?
                        byte-connector-transports 'byte-connector)
     (when (host-loop-of m)
       (unless adopted-host (host-close! m))
       (raise-glowcap 'open-runtime ERR-INVALID-ARGUMENT
                      "a driver-loop Host cannot be transferred to a connector Runtime"))
     ;; Validate the complete registry before mutating the Host, so installation
     ;; is transactional even when the caller supplied it.
     (for* ([connector (in-list connectors)]
            [transport (in-list (byte-connector-transports connector))])
       (when (host-connector-for m transport)
         (unless adopted-host (host-close! m))
         (raise-glowcap 'open-runtime ERR-INVALID-ARGUMENT
                        "Host already has a connector for transport \"~a\""
                        transport)))
     (for ([connector (in-list connectors)])
       (host-register-connector! m connector))
     (runtime m 'byte-fed handshake-timeout-ms)]))

(define (runtime-connect rt loc #:options [options #f])
  (unless (runtime? rt) (raise-argument-error 'runtime-connect "runtime?" rt))
  (unless (locator? loc) (raise-argument-error 'runtime-connect "locator?" loc))
  (refuse-wait-in-turn 'runtime-connect)
  (define transport (locator-transport loc))
  (define mode (runtime-mode rt))
  (cond
    [(driver-loop? mode)
     (loop-connect-session mode loc options)]
    [else
     (when options
       (raise-glowcap 'runtime-connect ERR-INVALID-ARGUMENT
                      "operation options are not supported by this connector Runtime"))
     (define connector (host-connector-for (runtime-host rt) transport))
     (unless connector
       (raise (make-glowcap-transport-unavailable
               (format "runtime-connect: Runtime has no connector for transport \"~a\"" transport))))
     (dial-byte-fed connector (runtime-host rt) loc
                    (runtime-handshake-timeout-ms rt) #f #f)]))

(define (runtime-close! rt
                        #:pending [pending 'cancel]
                        #:grace-ms [grace-ms grace-unspecified])
  (unless (runtime? rt) (raise-argument-error 'runtime-close! "runtime?" rt))
  ;; Every explicit request reaches the shared FFI barrier. In particular,
  ;; a later cancel must be able to escalate an in-progress finish.
  (host-close! (runtime-host rt) #:pending pending #:grace-ms grace-ms))

;; `introducer` is the live session that supplied the redeemed give, or #f.
(define (dial-exporter m loc introducer pending-dial)
  (define transport (locator-transport loc))
  (define lp (host-loop-of m))
  (cond
    [lp
     (loop-connect-session lp loc)]
    [(host-connector-for m transport)
     (dial-byte-fed (host-connector-for m transport) m loc HANDSHAKE-TIMEOUT-MS introducer pending-dial)]
    [else
     (raise (make-glowcap-transport-unavailable
             (format "connect: Host has no explicit connector for transport ~s" transport)))]))

;; Run each of `steps` that ends a dial, in order and whatever an earlier one raised. No
;; caller waits for a dial, so what they raised is one failure of its action on the Host's
;; list, the first with a later one as its consequence. `c` is the dial's session, or #f.
(define (finish-dial! m c . steps)
  (define failure
    (for/fold ([failure #f]) ([step (in-list steps)])
      (with-handlers ([raised-failure?
                       (lambda (error)
                         (if failure (retain-cleanup-failure failure error) error))])
        (step)
        failure)))
  (when (and failure (not (and c (record-host-dialed-failure! c failure))))
    (host-record-binding-failure! m "host.action" failure)))

;; Report that a cancelled dial worker has unwound, from that worker's own
;; exit. A released Host takes no report.
(define (report-dial-cancelled! m ticket route-index)
  (unless (unbox (host-released? m))
    (finish-dial!
     m #f
     (lambda ()
       (with-host-drain m
         (lambda ()
           (check/host (glowcap_host_dial_cancelled (host-ptr m) ticket route-index))
           (drain-host-actions! m)))))))

;; Execute one DIAL action, post-lock: the drain parks it among the fires,
;; because the dial is a connect syscall plus a whole keyed handshake and
;; would otherwise hold the host lock across both, parking every thread that
;; shares the host behind one slow exporter. The executor takes the lock only
;; inside the brief host verbs it contains, and each completion report opens
;; its own locked drain window, so the withdraw legs the report queues
;; (deposits, settles, flushes) drain as that report's own effects. A failed
;; dial breaks every waiting redeem with the reason. The exporter connection
;; is kept pumped by a background serve so the withdraw's resolution and
;; any later routed traffic are read.
(define (run-dial! m ticket route-index cancelled? cancelled)
  ;; Clone the concrete attempt's parsed locator, then dial. The
  ;; dynamic-wind after-thunk is the terminal guard: a break aimed at the
  ;; executing green thread cannot strand the already-popped ticket.
  (define attempt (pending-dial ticket route-index #f))
  (define c #f)
  (define reported? #f)
  (define adopted? #f)
  (define failure "dial interrupted")
  (define cause 'peer-unreachable)
  (dynamic-wind
   void
   (lambda ()
     (with-handlers ([converts-to-broken?
                      (lambda (e)
                        (when (exn:fail:glowcap? e)
                          (set! cause (or (route-failure-from-cause (exn:fail:glowcap-cause e))
                                           'peer-unreachable)))
                        (set! failure (exn->message e)))])
       (define-values (loc introducer)
         (call-with-host
          m
          (lambda ()
            ;; Keep the attempt locked until the route is copied. Defer breaks
            ;; until the locator handle has been handed to its release guard.
            (parameterize-break
             #f
             (define-values (rc locator-handle)
               (glowcap_host_pending_dial (host-ptr m) ticket route-index))
             (check/host rc)
             (define loc (call-with-owned-locator-handle locator-handle owned-locator->locator))
             (define-values (src-rc source)
               (glowcap_host_pending_dial_introducer (host-ptr m) ticket route-index))
             (check/host src-rc)
             (values loc (and source (host-session-for-ptr m source)))))))
       (set! c (dial-exporter m loc introducer attempt))
       ;; A connector that ignored the attempt opened a session no less the Host's own.
       (mark-host-dialed! c)
       (define adopted (malloc _uint8 'atomic-interior))
       (ptr-set! adopted _uint8 0)
       (report-dial!
        m cancelled? cancelled
        (lambda ()
          ;; Commit the report and its local ownership together before draining.
          (parameterize-break
           #f
           (define committed? (host-dialed! m ticket route-index (session-ptr c) adopted))
           (when committed?
             (set! adopted? (not (zero? (ptr-ref adopted _uint8))))
             (set! reported? #t))
           committed?)))))
   (lambda ()
     ;; Cleanup and post-commit serve ownership must both survive a pending
     ;; break. The after-thunk runs exactly once, so a reported session gets
     ;; exactly one reader thread even when interruption lands after commit.
     (parameterize-break
      #f
      (if reported?
          (if adopted?
              ;; No caller holds this session, so its failure is the DIAL action's.
              (thread
               (lambda ()
                 (with-handlers ([converts-to-broken?
                                  (lambda (error) (record-host-dialed-failure! c error))])
                   (session-serve c))))
              (finish-dial! m c (lambda () (session-close! c))))
          (let ([opened (or c (abandoned-session attempt))])
            ;; Roll back the opened session before failure is reported, matching
            ;; the transactional C Host contract.
            (finish-dial!
             m opened
             (lambda () (when opened (session-close! opened)))
             (lambda ()
               (report-dial! m cancelled? cancelled
                             (make-dial-failure-report m ticket route-index cause failure))))))))))

;; The session that `attempt` opened and a break kept from being returned, or #f. One
;; whose handshake failed has been released already, and that failure is the dial's.
(define (abandoned-session attempt)
  (define c (pending-dial-session attempt))
  (and c (not (session-released? c)) c))

(define (make-dial-failure-report m ticket route-index failure reason)
  ;; Retry the same pinned diagnostic on every memory refusal.
  (define bs (string->bytes/utf-8 reason))
  (define pinned (pin-immobile bs))
  (define len (bytes-length bs))
  (define code (break-route-failure-code failure))
  (lambda () (host-dial-failed! m ticket route-index code pinned len)))

;; Make a dial's `report` until the Host has the memory to take it, once for each tick of
;; its retry timer, and drain what the report queued. A cancelled dial reports nothing, and
;; its cancellation ends the wait even while breaks are off.
(define (report-dial! m cancelled? cancelled report)
  (let retry ()
    (unless (or (cancelled?) (unbox (host-released? m)))
      (define tick
        (with-host-drain m
          (lambda ()
            (if (report)
                (values (drain-host-actions! m) #f)
                (values no-drain-effects (retry-later! m))))))
      (when tick
        (park 'connect tick cancelled)
        (retry)))))

(module+ test
  (require rackunit)
  (require (only-in "session.rkt" host-enliven))
  (define host (make-fresh-host))
  (dynamic-wind
   void
   (lambda ()
     (check-exn
      (lambda (failure)
        (and (exn:fail:glowcap? failure)
             (equal? (exn:fail:glowcap-cause failure) (break-cause 'local 'transport-unavailable break-context-fetch))
             (glowcap-exporter-unreachable? failure)))
      (lambda () (host-enliven host "ocapn://127.0.0.1%3A1.tcp/s/c3Zj"))))
   (lambda () (host-close! host))))
