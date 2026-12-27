#lang racket/base
;; The iroh endpoint's readiness loop: the thread that parks on the endpoint's
;; readiness fd, and the custody of every dial and connection it routes to.
;; `runtime.rkt` builds transports and the raw endpoint over it.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/port
         "../constants.rkt"
         "../errors.rkt"
         "../atomic.rkt"
         "../ffi-iroh.rkt"
         "../kept-thread.rkt"
         (only-in "../pump.rkt" current-pump-deadline)
         (only-in "../turn.rkt" park)
         "netlayer.rkt")

(provide make-iroh-loop
         iroh-loop-pending-dials iroh-loop-accept-sema iroh-loop-accept-closed iroh-loop-stop?
         record-iroh-loop-failure! raise-iroh-loop-failure
         loop-dial! loop-register! loop-drop! loop-stop!
         conn-call
         conn-waiters-readable conn-waiters-writable conn-waiters-closed?)

;; ── the iroh readiness loop (ADR-0019) ────────────────────────────────────────
;; The Racket sibling of the Deno binding's `IrohLoop`, the Python binding's
;; `_IrohLoop`, and Zig's `driver.HostRuntime` over `iroh.MultiplexedAdapter`:
;; one green thread multiplexes
;; many connections instead of parking a blocking read per connection. The
;; netlayer exposes one OS readiness fd; the loop thread parks on it natively with
;; `unsafe-file-descriptor->semaphore`. The place's rktio poller wakes the
;; semaphore when the fd is readable, so the thread sleeps (no busy-poll)
;; while every other green thread on the place keeps running. On each wake it
;; drains the pending records with `drain-ready` and posts each to the connection
;; (or the accept queue) waiting on it. The per-connection try-read / try-write
;; never block, so a connection can be released at any time without racing a read.

(define DRAIN-READY-CAP BINDING-READINESS-DRAIN-CAP)

;; Per-connection readiness gates: a semaphore the loop posts on each readable /
;; writable edge (counting, so an edge that arrives before its waiter parks is
;; not lost), a `closed?` flag for a local close or an ended loop, the conn handle
;; itself (so `loop-stop!` can release leftovers) with the stable `key` read
;; while it was live, and a shared `released?` box so transport close! and
;; loop-stop! never double-call conn-release.
(struct conn-waiters (key conn readable writable released? [closed? #:mutable]))
;; One pending dial. `result` holds #f until `settle-dial!` stores the outcome:
;; `(ok . conn-waiters)`, `(error . raised)`, `(closed . #f)`, or
;; `(abandoned . #f)` for a caller that left first.
(struct dial-waiter (sema result))

;; One readiness loop per netlayer: the netlayer it watches, the address→waiters
;; table, the accept gate (posted on each accept record), a closed event every
;; accepter only peeks so one that is killed takes no sibling's wake, a stop event the loop
;; thread syncs alongside the fd so a close wakes it at once, and the dedicated
;; readiness thread. `buf` is the reused record array the loop drains into.
(struct iroh-loop (netlayer conns dials [next-request #:mutable] accept-sema stop-sema accept-closed [stop? #:mutable] [thread #:mutable] buf failure))

;; Spawn the netlayer's readiness thread. The loop is already armed (the netlayer
;; arms it at construction), so this only stands up the fd-parking thread.
(define (make-iroh-loop netlayer)
  ;; Both tables are keyed by fixnum ids and touched inside atomic sections,
  ;; where an `equal?`-based table's lock could not be waited for.
  (define lp (iroh-loop netlayer (make-hasheqv) (make-hasheqv) 1 (make-semaphore 0) (make-semaphore 0) (make-semaphore 0) #f #f
                        (malloc _GlowcapIrohReadyEvent DRAIN-READY-CAP 'atomic-interior)
                        (box #f)))
  ;; Every dial, accept, read and write on the endpoint waits on this thread,
  ;; so it must outlive the custodian of the call that opened the endpoint.
  (set-iroh-loop-thread!
   lp
   (kept-thread
    (lambda ()
      (with-handlers ([(lambda (error) (not (exn:break? error)))
                       (lambda (error)
                         (record-iroh-loop-failure! lp error))])
        (loop-run lp)))))
  lp)

;; Raise the failure that ended the loop, if one did.
(define (raise-iroh-loop-failure lp)
  (define failure (unbox (iroh-loop-failure lp)))
  (when failure (raise failure)))

(define (record-iroh-loop-failure! lp error)
  (box-cas-strong! (iroh-loop-failure lp) #f error)
  (define first-failure (unbox (iroh-loop-failure lp)))
  (wake-all! lp)
  (settle-dials! lp (cons 'error first-failure))
  first-failure)

(define (iroh-loop-pending-dials lp) (hash-count (iroh-loop-dials lp)))

;; End every pending dial with `outcome` and cancel its connect. Nothing reads
;; a connect's completion once the readiness thread has stopped, so a dial
;; left pending would wait with no deadline. Each waiter leaves the table by
;; its own key, so a dial admitted during the sweep keeps its entry. A dial
;; that settled first keeps its own outcome.
(define (settle-dials! lp outcome)
  (for ([entry (in-list (hash->list (iroh-loop-dials lp)))])
    (hash-remove! (iroh-loop-dials lp) (car entry))
    (void (cancel-dial! lp (car entry) (cdr entry) outcome))))

;; Store the one outcome of a dial and wake its waiter, or answer #f when the
;; dial already has one. The store and the post are one atomic section.
(define (settle-dial! w outcome)
  (start-atomic)
  (define settled? (box-cas-strong! (dial-waiter-result w) #f outcome))
  (when settled? (semaphore-post (dial-waiter-sema w)))
  (end-atomic)
  settled?)

;; Settle a pending dial with `outcome` and cancel its connect. The endpoint is
;; released only after `loop-stop!` has settled every dial, so a dial this call
;; settles still has a live endpoint within the same atomic section. A cancel
;; refuses only a null endpoint, which has no connect left to stop.
(define (cancel-dial! lp request-id w outcome)
  (define cancel (iroh-fn 'netlayer-cancel-connect))
  (start-atomic)
  (define settled? (settle-dial! w outcome))
  (when settled?
    (cancel (iroh-netlayer-handle (iroh-loop-netlayer lp)) request-id))
  (end-atomic)
  settled?)

;; Register a dial's waiter and start its connect, or refuse once the loop has
;; failed or stopped. One atomic section holds the refusal check, the waiter's
;; row, and the start, so a sweep that follows a failure or a stop finds every
;; dial it did not refuse, and the endpoint is live while the connect starts.
(define (admit-dial! lp w start)
  (start-atomic)
  (define failed (unbox (iroh-loop-failure lp)))
  (define stopped? (iroh-loop-stop? lp))
  (define request-id (iroh-loop-next-request lp))
  (define rc
    (cond
      [(or failed stopped?) OK]
      [else
       (set-iroh-loop-next-request! lp (add1 request-id))
       (define rc (start (iroh-loop-netlayer lp) request-id))
       (when (= rc OK) (hash-set! (iroh-loop-dials lp) request-id w))
       rc]))
  (end-atomic)
  (cond
    [failed (raise failed)]
    [stopped? (raise-glowcap 'iroh ERR-CLOSED "iroh loop closed")]
    [else (check/iroh rc)])
  request-id)

;; Dial and answer the registered `conn-waiters`. The caller defers breaks until
;; its wrapper owns the connection, and only the parked wait runs under
;; `breaks?`, the caller's own setting. A wait that ends early either abandons
;; the pending dial or drops the connection that had already settled.
(define (loop-dial! lp node-id hints breaks?)
  (define w (dial-waiter (make-semaphore 0) (box #f)))
  (define request-id (admit-dial! lp w (iroh-connect-starter node-id hints)))
  (with-handlers ([void
                   (lambda (e)
                     (unless (cancel-dial! lp request-id w '(abandoned . #f))
                       (define outcome (unbox (dial-waiter-result w)))
                       (when (eq? (car outcome) 'ok) (loop-drop! lp (cdr outcome))))
                     (raise e))])
    (parameterize-break breaks? (await-dial! w request-id)))
  (define result (unbox (dial-waiter-result w)))
  (case (car result)
    [(ok) (cdr result)]
    [(error) (raise (cdr result))]
    [else (raise-glowcap 'iroh ERR-CLOSED "iroh loop closed")]))

;; `current-pump-deadline`, when set, bounds the connect: a dial still pending
;; at the deadline raises ERR-TIMEOUT.
(define (await-dial! w request-id)
  (define deadline (current-pump-deadline))
  (unless (park 'iroh
                (dial-waiter-sema w)
                (if deadline
                    (wrap-evt (alarm-evt deadline) (lambda (_) #f))
                    never-evt))
    (unless (semaphore-try-wait? (dial-waiter-sema w))
      (raise-glowcap 'iroh ERR-TIMEOUT
                     "iroh dial ~a did not connect before the deadline" request-id))))

;; Give the loop custody of a live connection and answer its waiters.
(define (loop-register! lp conn)
  ;; The key is the stable sidecar identity, never the allocation address.
  (define key ((iroh-fn 'conn-id) conn))
  (define w (conn-waiters key conn (make-semaphore 0) (make-semaphore 0) (box #f) #f))
  (hash-set! (iroh-loop-conns lp) key w)
  w)

;; Idempotent conn-release shared by transport close! and loop-stop!. The check
;; and the release are one atomic section with `conn-call`, so no thread reads
;; the box as live and then calls into a handle another thread released.
(define (release-conn-once! w [release (iroh-fn 'conn-release)])
  (define released? (conn-waiters-released? w))
  (start-atomic)
  (unless (unbox released?)
    (set-box! released? #t)
    (release (conn-waiters-conn w)))
  (end-atomic))

;; Call a non-blocking connection function `proc` on `w`'s handle, or answer
;; ERR-CLOSED once the handle is released. Every foreign call that takes a
;; registered connection goes through here: a reader or writer that close woke
;; runs after the release, and the handle it captured is freed by then.
(define (conn-call w proc . args)
  (start-atomic)
  (define-values (rc n)
    (if (unbox (conn-waiters-released? w))
        (values ERR-CLOSED 0)
        (apply proc (conn-waiters-conn w) args)))
  (end-atomic)
  (values rc n))

;; Release a connection, drop its routing entry, and wake any waiter with a
;; closed signal, so a fill or write parked on it unwinds. The waiter's next call
;; answers ERR-CLOSED through `conn-call`. The entry outlives the handle, so a
;; concurrent `loop-stop!` never misses a handle that is still live. Idempotent.
(define (loop-drop! lp w)
  (release-conn-once! w)
  (hash-remove! (iroh-loop-conns lp) (conn-waiters-key w))
  (wake-closed! w))

(define (wake-closed! w)
  (set-conn-waiters-closed?! w #t)
  (semaphore-post (conn-waiters-readable w))
  (semaphore-post (conn-waiters-writable w)))

;; Wake every waiter (accept gate + each connection) with a closed signal, so a
;; fill, write, or accept parked on the loop unwinds. Shared by the close path
;; and the endpoint-fault path.
(define (wake-all! lp)
  (semaphore-post (iroh-loop-accept-closed lp))
  (for ([w (in-list (hash-values (iroh-loop-conns lp)))]) (wake-closed! w)))

;; Stop the loop and join its readiness thread, waking every waiter so parked
;; pumps unwind, then release every connection still registered (TS/Python
;; parity). Posting the stop event wakes the thread from its fd park at once;
;; it sees `stop?` and exits, deregistering the fd. The caller releases the
;; netlayer after, with no foreign call still touching it. Every step repeats
;; harmlessly, so each caller joins the thread before its own netlayer release.
;; Breaks stay deferred, and the join is short: the thread parks nowhere else.
(define (loop-stop! lp)
  (define (sweep!)
    (wake-all! lp)
    (for ([w (in-list (hash-values (iroh-loop-conns lp)))]) (loop-drop! lp w))
    (settle-dials! lp '(closed . #f)))
  (parameterize-break #f
    (set-iroh-loop-stop?! lp #t)
    (semaphore-post (iroh-loop-stop-sema lp))
    (sweep!)
    (park 'iroh (iroh-loop-thread lp))
    ;; The thread may finish a connect after the first sweep passed it.
    (sweep!))
  (raise-iroh-loop-failure lp))

;; Drain the ready-queue in batches until a short count, posting each record to
;; its waiter. An endpoint fault raises the archive's exact diagnostic into the
;; readiness thread's retained failure path. A `drain-ready` call also clears
;; the fd's wakeup bytes.
(define (loop-drain! lp)
  (define buf (iroh-loop-buf lp))
  (let drain ()
    (define-values (rc n) ((iroh-fn 'netlayer-drain-ready) (iroh-netlayer-handle (iroh-loop-netlayer lp)) buf DRAIN-READY-CAP))
    (cond
      [(not (= rc OK)) (check/iroh rc)]
      [(= n 0) #t]
      [else
       (for ([i (in-range n)])
         (define rec (ptr-ref buf _GlowcapIrohReadyEvent i))
         (dispatch! lp (GlowcapIrohReadyEvent-subject rec) (GlowcapIrohReadyEvent-events rec)))
       (if (= n DRAIN-READY-CAP) (drain) #t)])))

;; The dedicated readiness thread: park on the netlayer's readiness fd, and on
;; each wake drain the records and post them to the waiting connections. The park
;; is FFI: `unsafe-file-descriptor->semaphore` registers the fd with the
;; place's poller and posts the semaphore when it is readable, so the thread
;; sleeps without freezing the place.
(define (loop-run lp)
  (define fd ((iroh-fn 'netlayer-readiness-fd) (iroh-netlayer-handle (iroh-loop-netlayer lp))))
  ;; The netlayer arms the loop at construction, so the readiness fd is always a
  ;; live, pollable handle (a non-blocking socketpair end). A negative fd or an fd
  ;; rktio cannot register is a broken invariant, not a transient state. It is
  ;; raised, not polled around, and recording it wakes every waiter.
  (define (park-fail why)
    (error 'iroh "iroh readiness fd ~a ~a; the loop parks on the fd, it never polls" fd why))
  (when (< fd 0) (park-fail "is not a valid descriptor"))
  (let loop ()
    (cond
      [(iroh-loop-stop? lp) (void)]
      [else
       ;; Drain first, then re-arm fd readiness so a record enqueued during
       ;; the drain still leaves the fd readable and posts the semaphore at once.
       ;; rktio re-arms the semaphore on each call; it stays #f only for an fd it
       ;; cannot poll, which the invariant above rules out.
       (loop-drain! lp)
       (define sema (unsafe-file-descriptor->semaphore fd 'read))
       (unless sema (park-fail "cannot be registered for polling"))
       (park 'iroh sema (semaphore-peek-evt (iroh-loop-stop-sema lp)))
       (loop)]))
  (unsafe-file-descriptor->semaphore fd 'remove))

(define (set? events bit) (not (= 0 (bitwise-and events bit))))

(define (dispatch! lp subject events)
  (cond
    [(set? events IROH-EV-ACCEPT)
     (semaphore-post (iroh-loop-accept-sema lp))]
    [(set? events IROH-EV-CONNECT)
     ;; The loop owns the connection before the dialer hears of it, so a stop
     ;; releases one whose dialer has not taken it yet.
     (define outcome
       (with-handlers ([exn:fail? (lambda (e) (cons 'error e))])
         (cons 'ok
               (loop-register!
                lp (iroh-netlayer-finish-connect (iroh-loop-netlayer lp) subject)))))
     (define w (hash-ref (iroh-loop-dials lp) subject #f))
     (hash-remove! (iroh-loop-dials lp) subject)
     (unless (and w (settle-dial! w outcome))
       (when (eq? (car outcome) 'ok) (loop-drop! lp (cdr outcome))))]
    [else
     (define w (hash-ref (iroh-loop-conns lp) subject #f))
     ;; A close record only wakes the waiters. Their next try-read or try-write
     ;; answers what happened: buffered bytes, a clean end, or a lost connection.
     (when w ; a record for an already-released connection has no waiter
       (when (or (set? events IROH-EV-READABLE) (set? events IROH-EV-CLOSED))
         (semaphore-post (conn-waiters-readable w)))
       (when (or (set? events IROH-EV-WRITABLE) (set? events IROH-EV-CLOSED))
         (semaphore-post (conn-waiters-writable w))))]))

(module+ test
  (require rackunit)
  ;; A reader or writer woken by close calls again after the release. The call
  ;; must not reach the freed handle, and the handle is released once.
  (define w (conn-waiters 1 'handle (make-semaphore 0) (make-semaphore 0) (box #f) #f))
  (define calls '())
  (define (record-call conn . args)
    (set! calls (cons (cons conn args) calls))
    (values OK 7))
  (define releases 0)
  (define (record-release conn) (set! releases (add1 releases)))
  (let-values ([(rc n) (conn-call w record-call 'buffer 16)])
    (check-equal? (list rc n) (list OK 7))
    (check-equal? calls '((handle buffer 16))))
  (release-conn-once! w record-release)
  (release-conn-once! w record-release)
  (check-equal? releases 1)
  (let-values ([(rc n) (conn-call w record-call 'buffer 16)])
    (check-equal? (list rc n) (list ERR-CLOSED 0))
    (check-equal? (length calls) 1))
  ;; A close record wakes both waiters and ends neither: the partner may have
  ;; finished only its own stream, and the archive's answer says which it was.
  (define remote (conn-waiters 2 'handle (make-semaphore 0) (make-semaphore 0) (box #f) #f))
  (define lp (iroh-loop #f (make-hasheqv (list (cons 2 remote))) (make-hasheqv) 1
                        (make-semaphore 0) (make-semaphore 0) (make-semaphore 0) #f #f #f (box #f)))
  (dispatch! lp 2 IROH-EV-CLOSED)
  (check-true (semaphore-try-wait? (conn-waiters-readable remote)))
  (check-true (semaphore-try-wait? (conn-waiters-writable remote)))
  (check-false (conn-waiters-closed? remote))
  ;; A dial has one outcome. A sweep that loses to a connect changes nothing.
  (define d (dial-waiter (make-semaphore 0) (box #f)))
  (check-true (settle-dial! d (cons 'ok w)))
  (check-false (settle-dial! d '(closed . #f)))
  (check-eq? (cdr (unbox (dial-waiter-result d))) w)
  (check-true (semaphore-try-wait? (dial-waiter-sema d)))
  (check-false (semaphore-try-wait? (dial-waiter-sema d))))
