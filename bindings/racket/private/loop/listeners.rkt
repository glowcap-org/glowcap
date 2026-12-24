#lang racket/base
;; Listener admission, accepted-session ownership, and loop-server lifetime.

(require ffi/unsafe
         ffi/unsafe/atomic
         "../constants.rkt"
         "../ffi-driver.rkt"
         "../driver-failure.rkt"
         "../errors.rkt"
         "../atomic.rkt"
         "../locator.rkt"
         "../claim.rkt"
         "../kept-thread.rkt"
         (only-in "../trampoline.rkt" inside-turn? refuse-wait-in-turn)
         (only-in "../vat.rkt" converts-to-broken?)
         (combine-in "../host.rkt" "../host/state.rkt")
         "../pump.rkt"
         (combine-in "../session.rkt" "../session/state.rkt")
         "stepper.rkt"
         "dial.rkt"
         "accept-queue.rkt")

(provide loop-listen!
         loop-listener-ready!
         loop-listener-locator
         loop-listener-restoration-state
         loop-listener-advertise!
         loop-listener-select!
         loop-listener-close!
         make-loop-server
         loop-server?
         loop-server-time-travel?
         loop-server-locator
         loop-server-advertise!
         loop-server-accept
         loop-server-close!
         loop-server-host)

;; Wait for the listener's setup outcome. The driver owns each provider's setup
;; budget and reports it as LISTENER_FAILED. `current-pump-deadline`, when set,
;; also bounds this wait: a setup still pending at the deadline raises
;; ERR-TIMEOUT, and the caller's rollback closes the listener. A settle that
;; lands with the alarm still wins.
(define (loop-listener-ready! listener)
  (define deadline (current-pump-deadline))
  (define outcome
    (or (sync listener
              (if deadline
                  (wrap-evt (alarm-evt deadline) (lambda (_) #f))
                  never-evt))
        (sync/timeout 0 listener)))
  (cond
    [(eq? outcome listener) listener]
    [(exn? outcome) (raise outcome)]
    [(not outcome)
     (raise-glowcap 'listen ERR-TIMEOUT
                    "listener ~a setup did not settle before the deadline"
                    (loop-listener-id listener))]
    [else
     (raise-glowcap 'glowcap-loop ERR-INTERNAL
                    "listener setup event produced an invalid outcome")]))

;; A listener verb needs a ready listener. A failed one raises the failure it
;; latched, and a closed one refuses with ERR-CLOSED like every released owner.
(define (require-listener-ready listener)
  (case (unbox (loop-listener-state listener))
    [(ready) listener]
    [(failed) (raise (unbox (loop-listener-outcome listener)))]
    [(closed) (raise-glowcap 'glowcap-loop ERR-CLOSED "listener is closed")]
    [(closing) (raise-glowcap 'glowcap-loop ERR-INVALID-ARGUMENT "listener is closing")]
    [(pending) (raise-glowcap 'glowcap-loop ERR-INVALID-ARGUMENT
                              "listener setup has not settled")]))

;; Bind one of the loop's per-transport listeners. The kernel's designator (the bound
;; host:port, an ephemeral port resolved) reads back through the canonical
;; locator. Listen policy (wildcard refusal, the
;; advertised address) stays with the public `listen` in `listen.rkt`.
(define (loop-listen! lp transport designator [options #f])
  (define tb (string->bytes/utf-8 transport))
  (define db (string->bytes/utf-8 designator))
  (define c-options (operation-options->c 'listen options))
  (call-with-live-loop
   lp 'listen
   (lambda (handle)
     ;; Neither a break nor a kill may fall between the bind, the row that routes
     ;; its events, and the wake. An event with no row fails the whole loop. A
     ;; listener added after the resident park is armed may begin in a pending
     ;; transport state, and the wake has that park observe LISTENER_READY/FAILED;
     ;; the initial listener is started by `driver-loop-start!` below its caller.
     (call-as-atomic
      (lambda ()
        (define-values (rc listener-id)
          (glowcap_driver_listen handle
                                 (pin-immobile tb) (bytes-length tb)
                                 (pin-immobile db) (bytes-length db)
                                 c-options))
        (check/driver rc)
        (define listener
          (loop-listener lp listener-id (make-semaphore 0) (box #f) (box 'pending)
                         (make-accept-queue)))
        (hash-set! (driver-loop-listeners lp) listener-id listener)
        (when (driver-loop-fd lp)
          (check/driver (glowcap_driver_wake handle)))
        listener)))))

;; Every listener verb below reads the FFI handle through `call-with-live-loop`:
;; a listener outlives the loop that minted its id, and a released loop refuses
;; with ERR-CLOSED instead of reaching freed driver state.
(define (loop-listener-locator lp listener)
  (require-listener-ready listener)
  (define view (make-GlowcapLocatorView 0 0 #f 0 #f 0 #f 0 0))
  (call-with-live-loop
   lp 'listener-locator
   (lambda (handle)
     (check/driver
      (glowcap_driver_listener_locator handle (loop-listener-id listener) view))
     ;; The view borrows driver memory, so copy it before the lock drops.
     (clone-locator-view view))))

;; Copy opaque provider state through the driver's size-query ABI. The loop
;; owns only the mechanics: callers decide what the returned bytes mean.
(define (loop-listener-restoration-state lp listener)
  (require-listener-ready listener)
  (define (query cap)
    (define out (and (> cap 0) (out-immobile cap)))
    (define-values (rc needed)
      (call-with-live-loop
       lp 'listener-restoration-state
       (lambda (handle)
         (glowcap_driver_listener_restoration_state
          handle (loop-listener-id listener) out cap))))
    (values rc needed out))
  (define-values (rc needed _out) (query 0))
  (cond
    [(= rc OK) #""]
    [(= rc ERR-BUFFER-TOO-SMALL)
     (let copy ([capacity (max 1 needed)])
       (define-values (copy-rc copied out) (query capacity))
       (cond
         [(= copy-rc OK)
          (when (> copied capacity)
            (raise-glowcap 'loop-listener-restoration-state ERR-INTERNAL
                           "driver returned restoration state larger than its buffer"))
          (bytes<-c out copied)]
         [(= copy-rc ERR-BUFFER-TOO-SMALL)
          (copy (max (add1 capacity) copied))]
         [else (check/driver copy-rc)]))]
    [else (check/driver rc)]))

(define (loop-listener-advertise! lp listener locator-uri)
  (require-listener-ready listener)
  (call-with-locator-view
   locator-uri
   (lambda (view)
     (call-with-live-loop
      lp 'listener-advertise
      (lambda (handle)
        (check/driver
         (glowcap_driver_listener_advertise
          handle (loop-listener-id listener) view)))))))

(define (loop-listener-select! lp listener)
  (require-listener-ready listener)
  (call-with-live-loop
   lp 'listener-select
   (lambda (handle)
     (check/driver
      (glowcap_driver_listener_select handle (loop-listener-id listener))))))

;; A listener close may have to step the loop until an asynchronous provider
;; stop finishes. A thread holding the Host lock (a behavior turn, or binding
;; code inside a drain) would wait for steps that need that same lock, and a
;; behavior of another Host cannot wait at all, so the close refuses both before
;; claiming anything.
(define (refuse-close-under-host-lock who lp)
  (when (or (inside-turn?) (host-lock-held? (driver-loop-host lp)))
    (raise-glowcap who ERR-INVALID-ARGUMENT
                   "a listener cannot close inside a behavior turn or while this thread holds its Host lock; close it after the turn returns")))

;; Join an asynchronous listener stop the way `drive-loop-close!` joins the
;; Host close: under the Host lock, retry the FFI barrier and otherwise step
;; the loop once, then park on the progress snapshot taken before that
;; region or on the driver's nearest deadline, which includes the provider's
;; stop budget. Stepping here, rather than waiting for the park thread, is
;; what lets the close finish when it runs on the park thread itself or on a
;; loop that was never started. The wait takes no caller deadline: setup
;; rollback closes a listener after that deadline has passed. A loop that no
;; longer steps (failed, stopping, or released) retires its listeners in its
;; own release, so the join ends there instead of waiting for steps nobody
;; will take. The caller defers breaks. Only a pass whose stop is still pending
;; runs under `breaks?`, the caller's own setting, so a break ends the join
;; only while another close can still finish it.
(define (join-listener-close! lp listener closing breaks?)
  (define m (driver-loop-host lp))
  (define state-box (loop-listener-state listener))
  (let join ()
    ;; A LISTENER_FAILED dispatched by the previous step is this close's result.
    (when (eq? (unbox state-box) 'failed)
      (raise (unbox (loop-listener-outcome listener))))
    (define progress (host-progress-evt m #:allow-released? #t))
    (define wait-ms #f)
    (with-host-drain m #:allow-released? #t #:idle-silent? #t
      #:effects-breakable? (lambda () (and wait-ms breaks?))
      (lambda ()
        (cond
          [(not (loop-ffi-live? lp)) no-drain-effects]
          [(close-driver-listener! (driver-loop-handle lp) (loop-listener-id listener))
           (set-listener-close-stopped?! closing #t)
           no-drain-effects]
          [(not (loop-running? lp)) no-drain-effects]
          [else
           (begin0 (loop-drain! m lp)
             (set! wait-ms (loop-step-wait-ms lp)))])))
    (when wait-ms
      (parameterize-break breaks?
        (if (>= wait-ms 0)
            (sync/timeout (/ wait-ms 1000.0) progress)
            (sync progress)))
      (join))))

;; One close of a listener: the claim of the thread running it, the state it found,
;; and whether the driver has already stopped the listener, which it does once.
(struct listener-close (claim prior [stopped? #:mutable]))

;; Whether a caller may claim the close. A closed or failed listener has nothing
;; left to claim.
(define (listener-close-open? listener)
  (case (unbox (loop-listener-state listener))
    [(pending ready) #t]
    [(closing) (claim-open? (listener-close-claim (loop-listener-closing listener)))]
    [else #f]))

;; Claim the close for this thread and return it, or #f when it is not open. A
;; killed closer's successor continues with the progress it made.
(define (claim-listener-close! listener)
  (define state-box (loop-listener-state listener))
  (call-as-atomic
   (lambda ()
     (define state (unbox state-box))
     (when (memq state '(pending ready))
       (set-loop-listener-closing! listener (listener-close (make-claim) state #f))
       (set-box! state-box 'closing))
     (define closing (loop-listener-closing listener))
     (and (eq? (unbox state-box) 'closing)
          (take-claim! (listener-close-claim closing))
          closing))))

(define (loop-listener-close! lp listener)
  (unless (eq? (loop-listener-lp listener) lp)
    (raise-glowcap 'glowcap-loop ERR-INVALID-ARGUMENT
                   "listener belongs to another driver loop"))
  (define state-box (loop-listener-state listener))
  (when (listener-close-open? listener)
    (refuse-close-under-host-lock 'listener-close lp))
  (define caller-breaks? (break-enabled))
  ;; The claim owes either the prior state back or every step below, so breaks
  ;; stay deferred from the claim to the terminal. The join lets one in only
  ;; while the stop is still pending, where the prior state comes back.
  (parameterize-break #f
    (define closing (claim-listener-close! listener))
    (when closing
      (define prior (listener-close-prior closing))
      (define m (driver-loop-host lp))
      (with-handlers ([exn?
                       (lambda (close-error)
                         ;; A listener that failed under this close already
                         ;; holds that failure as its setup outcome.
                         (box-cas-strong! state-box 'closing prior)
                         (raise close-error))])
        (unless (listener-close-stopped? closing)
          (join-listener-close! lp listener closing caller-breaks?)))
      ;; Preserve events committed before close, including accepted sessions,
      ;; before retiring this listener's routing entry. A released loop took its
      ;; queue with it, and closing its listener is then a quiet no-op. The
      ;; listener is closed whether or not this drain succeeds, so its row and
      ;; its parked accepts retire before a drain failure escapes.
      (dynamic-wind
       void
       (lambda ()
         (with-host-drain m #:allow-released? #t
           (lambda () (take-every-event! m lp))))
       (lambda ()
         (call-as-atomic
          (lambda ()
            (when (eq? prior 'pending)
              (set-box! (loop-listener-outcome listener) (listener-closed-exn 'close))
              (semaphore-post (loop-listener-settled listener)))
            (set-box! state-box 'closed)
            (hash-remove! (driver-loop-listeners lp) (loop-listener-id listener))
            (accept-queue-put! (loop-listener-accepts listener) accepts-terminal)))))))
  ;; The running loop may have stepped to finish an asynchronous provider
  ;; stop. Admission was sealed before that wait, so only already committed
  ;; accepts can still name this listener.
  (loop-listener-accepts listener))

;; A listening server over the loop: this owner owns one driver listener and its
;; unclaimed accept handles. Closing it stops only that listener; the loop,
;; Host, yielded sessions, and sibling listeners remain live. `retire-loop?` is
;; set when a bare `listen` created the loop and Host itself: that server is
;; their only reachable owner, so closing it also retires the loop.
;; `close` is the claim of the thread closing the server.
(struct loop-server (lp listener time-travel? retire-loop? close))

(define (make-loop-server lp listener time-travel? retire-loop?)
  (loop-server lp listener time-travel? retire-loop? (make-claim)))

(define (loop-server-locator s)
  (loop-listener-locator (loop-server-lp s) (loop-server-listener s)))

(define (loop-server-advertise! s locator-uri)
  (loop-listener-advertise! (loop-server-lp s) (loop-server-listener s)
                            locator-uri)
  (loop-listener-select! (loop-server-lp s) (loop-server-listener s)))

;; The next accepted session, already handshaken inside the accepting step.
;; Raises the listener-closed failure every accept surface raises once the
;; loop closes, so a server loop ends the same way byte-fed admission ends. A
;; closer killed before it told the parked accepts leaves nobody else to, so an
;; accept watches the close and finishes one whose thread died.
(define (loop-server-accept s)
  (refuse-wait-in-turn 'accept)
  (define lp (loop-server-lp s))
  (define close (loop-server-close s))
  (when (claim-abandoned? close) (loop-server-close! s))
  (when (claim-taken? close)
    (raise-glowcap 'accept ERR-CLOSED "listener closed"))
  (define accepts (loop-listener-accepts (loop-server-listener s)))
  (define caller-breaks? (break-enabled))
  ;; No break may fall between wrapping an accepted session and returning it.
  (parameterize-break #f
    (let accept ()
      ;; An accept waits for a peer by design, and close puts `accepts-terminal`.
      (accept-queue-wait accepts caller-breaks? (claim-change-evt close))
      (when (claim-abandoned? close)
        (parameterize-break caller-breaks? (loop-server-close! s)))
      (define item (accept-queue-peek accepts))
      ;; A terminal or a failure stays queued, so every sibling accept ends too.
      (cond
        [(not item) (accept)]
        [(eq? item accepts-terminal)
         (raise-glowcap 'accept ERR-CLOSED "listener closed")]
        [(exn? item) (raise item)]
        [else
         ;; A sibling may take the session first, and then this accept waits again.
         (or (wrap-loop-session
              lp
              (lambda ()
                (and (accepted-session? (accept-queue-peek accepts))
                     (accept-queue-try-take! accepts)))
              (loop-server-time-travel? s))
             (accept))]))))

;; Whether a queued item is a session handle, not the terminal or a failure.
(define (accepted-session? item)
  (and item (not (eq? item accepts-terminal)) (not (exn? item))))

(define (loop-server-host s) (driver-loop-host (loop-server-lp s)))

;; Drive a retirement already committed by the FFI driver. Racket supplies
;; stepping and projects effects; the driver decides when the last claimed
;; session permits ordinary cancel close. The wait is event-driven: snapshot
;; the host progress event before stepping (so a rival path's step landing
;; between this step and the park still wakes this driver), then park on that
;; snapshot or on the nearest pending-work deadline.
(define (drive-loop-retirement! lp)
  (define m (driver-loop-host lp))
  (let loop ()
    (define gen (host-progress-evt m))
    (define state #f)
    (define wait-ms -1)
    (with-host-drain m #:idle-silent? #t
      (lambda ()
        (define effects (loop-drain! m lp))
        (define-values (rc lifecycle)
          (glowcap_driver_lifecycle_state (driver-loop-handle lp)))
        (check/driver rc)
        (set! state lifecycle)
        (unless (lifecycle-closed? lifecycle)
          (set! wait-ms (loop-step-wait-ms lp)))
        effects))
    (unless (lifecycle-closed? state)
      (if (>= wait-ms 0)
          (sync/timeout (/ wait-ms 1000.0) gen)
          (sync gen))
      (loop)))
  (host-release-after-ffi-close! m))

(define (run-loop-retirement! lp)
  (with-handlers ([converts-to-broken?
                   (lambda (error) (loop-background-failed! lp error))])
    (drive-loop-retirement! lp)))

;; A bare server owns the Host it created. Commit FFI retirement once and
;; let the driver preserve every session handle already returned. The commit and
;; the thread that drives it start in one atomic section. That thread is kept,
;; because the sessions still open outlive the caller that closed the server.
(define (driver-loop-retire! lp)
  (define state (driver-loop-state lp))
  (define custodian (current-custodian))
  (call-with-host/allow-released
   (driver-loop-host lp)
   (lambda ()
     (call-as-atomic
      (lambda ()
        (when (eq? (unbox state) 'open)
          (check/driver (glowcap_driver_retire (driver-loop-handle lp)))
          (set-box! state 'retiring)
          ;; A server close calls this with breaks deferred, and a new thread
          ;; inherits that. Retirement fires application listeners, which run
          ;; breakable.
          (kept-thread (lambda () (parameterize-break #t (run-loop-retirement! lp)))
                       #:creates-under custodian)))))))

(define (loop-server-close! s)
  (define close (loop-server-close s))
  (when (claim-open? close)
    (refuse-close-under-host-lock 'server-close (loop-server-lp s)))
  (define caller-breaks? (break-enabled))
  ;; Once a close has finished, no later call repeats it. A killed closer leaves
  ;; the close to the next caller, and each step is safe to repeat. The steps
  ;; after the listener's close run with breaks deferred. One failure
  ;; does not skip the next step, and the first failure is raised after the last,
  ;; carrying the later ones.
  (parameterize-break #f
    (when (take-claim! close)
      (define lp (loop-server-lp s))
      (when (loop-running? lp)
        (define listener (loop-server-listener s))
        (define failure #f)
        (define (attempt step)
          (with-handlers ([exn? (lambda (e) (set! failure (if failure (retain-cleanup-failure failure e) e)))])
            (step)))
        (attempt
         (lambda ()
           (parameterize-break caller-breaks?
             (loop-listener-close! lp listener))))
        ;; A close that left the listener open committed nothing, so the server
        ;; stays open and the caller may close it again.
        (when (and failure
                   (not (memq (unbox (loop-listener-state listener)) '(closed failed))))
          (reopen-claim! close)
          (raise failure))
        ;; The C ABI preserves committed accepts. This server has no
        ;; acceptor, so release every unclaimed handle before publishing terminal
        ;; state; sessions already wrapped live in the Host registry and remain.
        ;; A failed listener also queued its failure here, which owns no handle.
        (define accepts (loop-listener-accepts listener))
        (let drain ()
          (define took? #f)
          (attempt
           (lambda ()
             (call-with-host/allow-released
              (driver-loop-host lp)
              (lambda ()
                (call-as-atomic
                 (lambda ()
                   (define item (accept-queue-try-take! accepts))
                   (set! took? (and item #t))
                   (when (accepted-session? item) (loop-session-release! lp item))))))))
          (when took? (drain)))
        ;; The drain may take the terminal a parked accept was waiting for.
        (accept-queue-put! accepts accepts-terminal)
        (when (loop-server-retire-loop? s)
          (attempt (lambda () (driver-loop-retire! lp))))
        (finish-claim! close)
        (when failure (raise failure)))
      (finish-claim! close))))
