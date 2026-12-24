#lang racket/base
;; The iroh transport companion's raw endpoint and readiness runtime.
;;
;; `../iroh.rkt` composes this transport machinery with the public connector,
;; provider, and server surface. This module owns the readiness loop and raw
;; byte-channel endpoint; it contains no application-facing selection policy.
;;
;; This module is libglowcap_net_transport_iroh's binding, the optional
;; encrypted-QUIC netlayer. Its private loader (`private/ffi-iroh.rkt`) opens
;; ONLY the iroh companion (`zig build iroh-abi`, needs cargo). That archive
;; exports only `glowcap_iroh_*` and builds an `async-transport` over it through the transport seam
;; (`private/seam.rkt`); the core calls come from there. Everything above the
;; pump (vat, session-* verbs, events) is the core's; only the transport differs.
;;
;; Explicit provider/connector values keep iroh out of TCP-only programs; `listen-iroh` registers the
;; endpoint as a provider with the driver loop; the raw `iroh-endpoint` byte
;; path remains for consumers that run their own protocol.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/port
         "../constants.rkt"
         "../errors.rkt"
         "../atomic.rkt"
         "../ffi-iroh.rkt"
         "../byte-channel.rkt"
         "../finalizer-diagnostics.rkt"
         "../host/state.rkt"
         "../seam.rkt"
         (only-in "../pump.rkt" current-pump-deadline)
         "../transport.rkt"
         "netlayer.rkt"
         (only-in "../locator.rkt"
                  parse-locator locator-transport locator-designator locator-hints))

(require racket/lazy-require)
(lazy-require ["../loop.rkt" (driver-loop-add-provider! driver-loop-host)])

(provide iroh-loop-provider-parts iroh-adopt-loop!
         make-iroh-config (struct-out iroh-config)
         IROH-REACH-DIRECT IROH-REACH-DISCOVERY IROH-REACH-DISCOVERY-NO-RELAY IROH-REACH-LOCAL-DISCOVERY
         dial-locator-for-relay
         dial-byte-transport
         open-iroh-endpoint
         iroh-endpoint-record-failure!
         iroh-endpoint-node-id iroh-endpoint-direct-addresses
         iroh-endpoint-accept iroh-endpoint-dial iroh-endpoint-close!
         (struct-out failure-event) take-runtime-failures!
         ;; The shape those two answer with, re-provided so a consumer reaching
         ;; the barrel needs no second require for the struct it is handed.
         (struct-out byte-channel))

;; Build a candidate endpoint and let the provider-owned equality callback and
;; generic driver decide whether registration is new, idempotent, or conflicting.
(define (iroh-adopt-loop! lp config #:seed [seed #f])
  (define seed*
    (bytes->immutable-bytes
     (or seed (host-seed (driver-loop-host lp)))))
  (unless (= (bytes-length seed*) 32)
    (raise-glowcap 'iroh-adopt-loop! ERR-INVALID-ARGUMENT
                   "the iroh provider seed must be 32 bytes"))
  (define-values (netlayer package close!)
    (iroh-loop-provider-parts config seed*))
  (with-handlers ([(lambda (_) #t) (lambda (e) (close!) (raise e))])
    (driver-loop-add-provider! lp package)
    ;; Registration retained the callback context. Drop only the constructor's
    ;; reference; shutting it down would invalidate the provider driver owns.
    (iroh-netlayer-release-construction! netlayer)))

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
;; (Green threads are cooperative within a place, so the `conns` table and waiters
;; mutate only while a thread is scheduled, never concurrently with a foreign
;; call.)

(define DRAIN-READY-CAP BINDING-READINESS-DRAIN-CAP)
(define READ-CHUNK BINDING-IROH-READ-CHUNK-BYTES)

;; Per-connection readiness gates: a semaphore the loop posts on each readable /
;; writable edge (counting, so an edge that arrives before its waiter parks is
;; not lost), a `closed?` flag the loop raises on a close record, the conn handle
;; itself (so `loop-stop!` can release leftovers), and a shared `released?` box
;; so transport close! and loop-stop! never double-call conn-release.
(struct conn-waiters (conn readable writable released? [closed? #:mutable]))
(struct dial-waiter (sema result [abandoned? #:mutable]))

;; One readiness loop per netlayer: the netlayer it watches, the address→waiters
;; table, the accept gate (posted on each accept record), a stop event the loop
;; thread syncs alongside the fd so a close wakes it at once, and the dedicated
;; readiness thread. `buf` is the reused record array the loop drains into.
(struct iroh-loop (netlayer conns dials [next-request #:mutable] accept-sema stop-sema [accept-closed? #:mutable] [stop? #:mutable] [thread #:mutable] buf failure))

;; Stable sidecar identity, never the allocation address.
(define (conn-key conn) ((iroh-fn 'conn-id) conn))

;; Spawn the netlayer's readiness thread. The loop is already armed (the netlayer
;; arms it at construction), so this only stands up the fd-parking thread.
(define (make-iroh-loop netlayer)
  (define lp (iroh-loop netlayer (make-hash) (make-hash) 1 (make-semaphore 0) (make-semaphore 0) #f #f #f
                        (malloc _GlowcapIrohReadyEvent DRAIN-READY-CAP 'atomic-interior)
                        (box #f)))
  (set-iroh-loop-thread!
   lp
   (thread
    (lambda ()
      (with-handlers ([(lambda (error) (not (exn:break? error)))
                       (lambda (error)
                         (record-iroh-loop-failure! lp error))])
        (loop-run lp)))))
  lp)

(define (record-iroh-loop-failure! lp error)
  (box-cas-strong! (iroh-loop-failure lp) #f error)
  (define first-failure (unbox (iroh-loop-failure lp)))
  (wake-all! lp)
  (settle-dials! lp (cons 'error first-failure))
  first-failure)

;; End every pending dial with `outcome` and cancel its connect. Nothing reads
;; a connect's completion once the readiness thread has stopped, so a dial
;; left pending would wait with no deadline. Each waiter leaves the table by
;; its own key, so a dial admitted during the sweep keeps its entry.
(define (settle-dials! lp outcome)
  (for ([entry (in-list (hash->list (iroh-loop-dials lp)))])
    (define request-id (car entry))
    (define w (cdr entry))
    (hash-remove! (iroh-loop-dials lp) request-id)
    (with-handlers ([exn:fail?
                     (lambda (error)
                       (box-cas-strong! (iroh-loop-failure lp) #f error))])
      (iroh-netlayer-cancel-connect (iroh-loop-netlayer lp) request-id))
    (set-box! (dial-waiter-result w) outcome)
    (semaphore-post (dial-waiter-sema w))))

(define (loop-dial! lp node-id hints)
  (define request-id (iroh-loop-next-request lp))
  (set-iroh-loop-next-request! lp (add1 request-id))
  (define w (dial-waiter (make-semaphore 0) (box #f) #f))
  (hash-set! (iroh-loop-dials lp) request-id w)
  (with-handlers ([exn?
                   (lambda (e)
                     (hash-remove! (iroh-loop-dials lp) request-id)
                     (raise e))])
    ;; The waiter is registered first, so a failure recorded after this read
    ;; finds it in the sweep.
    (define failed (unbox (iroh-loop-failure lp)))
    (when failed (raise failed))
    (iroh-netlayer-start-connect (iroh-loop-netlayer lp) request-id node-id hints))
  (define completed? #f)
  ;; `current-pump-deadline`, when set, bounds the connect; a dial still
  ;; pending at the deadline raises ERR-TIMEOUT, and the post-thunk cancels it.
  (define deadline (current-pump-deadline))
  (dynamic-wind
   void
   (lambda ()
     (unless (sync (dial-waiter-sema w)
                   (if deadline
                       (wrap-evt (alarm-evt deadline) (lambda (_) #f))
                       never-evt))
       (unless (semaphore-try-wait? (dial-waiter-sema w))
         (raise-glowcap 'iroh ERR-TIMEOUT
                        "iroh dial ~a did not connect before the deadline" request-id)))
     (set! completed? #t)
     (define result (unbox (dial-waiter-result w)))
     (case (car result)
       [(ok) (cdr result)]
       [(error) (raise (cdr result))]
       [else (raise-glowcap 'iroh ERR-CLOSED "iroh loop closed")]))
   (lambda ()
     (unless completed?
       (set-dial-waiter-abandoned?! w #t)
       (iroh-netlayer-cancel-connect (iroh-loop-netlayer lp) request-id)))))

(define (loop-register! lp conn)
  (hash-set! (iroh-loop-conns lp) (conn-key conn)
             (conn-waiters conn (make-semaphore 0) (make-semaphore 0) (box #f) #f)))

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

;; Drop a connection's routing entry and wake any waiter with a closed signal, so
;; a fill or write parked on it unwinds. The waiter's next call on the handle
;; answers ERR-CLOSED through `conn-call`, so the release may follow at once.
(define (loop-unregister! lp key)
  (define w (hash-ref (iroh-loop-conns lp) key #f))
  (when w
    (hash-remove! (iroh-loop-conns lp) key)
    (wake-closed! w)))

(define (wake-closed! w)
  (set-conn-waiters-closed?! w #t)
  (semaphore-post (conn-waiters-readable w))
  (semaphore-post (conn-waiters-writable w)))

;; Wake every waiter (accept gate + each connection) with a closed signal, so a
;; fill, write, or accept parked on the loop unwinds. Shared by the close path
;; and the endpoint-fault path.
(define (wake-all! lp)
  (set-iroh-loop-accept-closed?! lp #t)
  (semaphore-post (iroh-loop-accept-sema lp))
  (for ([w (in-list (hash-values (iroh-loop-conns lp)))]) (wake-closed! w)))

;; Stop the loop and join its readiness thread, waking every waiter so parked
;; pumps unwind, then release every connection still registered (TS/Python
;; parity). Posting the stop event wakes the thread from its fd park at once;
;; it sees `stop?` and exits, deregistering the fd. The caller releases the
;; netlayer after, with no foreign call still touching it.
(define (loop-stop! lp)
  (unless (iroh-loop-stop? lp)
    (set-iroh-loop-stop?! lp #t)
    (semaphore-post (iroh-loop-stop-sema lp))
    (wake-all! lp)
    (for ([w (in-list (hash-values (iroh-loop-conns lp)))])
      (release-conn-once! w))
    (hash-clear! (iroh-loop-conns lp))
    (settle-dials! lp (cons 'closed #f))
    (define t (iroh-loop-thread lp))
    (when t (thread-wait t)))
  (define failure (unbox (iroh-loop-failure lp)))
  (when failure (raise failure)))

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
  ;; raised, not polled around. Wake every waiter first so no parked pump hangs.
  (define (park-fail why)
    (wake-all! lp)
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
       (sync sema (semaphore-peek-evt (iroh-loop-stop-sema lp)))
       (loop)]))
  (unsafe-file-descriptor->semaphore fd 'remove))

(define (set? events bit) (not (= 0 (bitwise-and events bit))))

(define (dispatch! lp subject events)
  (cond
    [(set? events IROH-EV-ACCEPT)
     (semaphore-post (iroh-loop-accept-sema lp))]
    [(set? events IROH-EV-CONNECT)
     (define result
       (with-handlers ([exn:fail? (lambda (e) (cons 'error e))])
         (cons 'ok (iroh-netlayer-finish-connect (iroh-loop-netlayer lp) subject))))
     (define w (hash-ref (iroh-loop-dials lp) subject #f))
     (hash-remove! (iroh-loop-dials lp) subject)
     (cond
       [(or (not w) (dial-waiter-abandoned? w))
        (when (eq? (car result) 'ok) ((iroh-fn 'conn-release) (cdr result)))]
       [else
        (set-box! (dial-waiter-result w) result)
        (semaphore-post (dial-waiter-sema w))])]
    [else
     (define w (hash-ref (iroh-loop-conns lp) subject #f))
     (when w ; a record for an already-released connection has no waiter
       (when (set? events IROH-EV-CLOSED) (set-conn-waiters-closed?! w #t))
       (when (or (set? events IROH-EV-READABLE) (set? events IROH-EV-CLOSED))
         (semaphore-post (conn-waiters-readable w)))
       (when (or (set? events IROH-EV-WRITABLE) (set? events IROH-EV-CLOSED))
         (semaphore-post (conn-waiters-writable w))))]))

;; ── the iroh `async-transport` ────────────────────────────────────────────────
;; Wrap a loop-driven iroh connection as a core transport. It moves raw bytes
;; through the non-blocking try-read / try-write, the shape the TCP port
;; transport uses, since the frame unit is identical; the readiness loop, not a
;; parked read, decides when bytes are available. `owns-loop?` marks the dialer's
;; pump, which minted its own netlayer and loop and tears both down on close; an
;; accepted link borrows the server's loop and netlayer, so it passes #f.
(define (iroh-loop-transport lp conn owned-netlayer owns-loop?)
  ;; Read the key while the handle is live: `loop-stop!` may release the handle
  ;; before this transport's close runs.
  (define key (conn-key conn))
  (define w (hash-ref (iroh-loop-conns lp) key))
  (define read-buf (malloc READ-CHUNK 'atomic-interior))
  (define try-read (iroh-fn 'conn-try-read))
  (define try-write (iroh-fn 'conn-try-write))
  (async-transport
   ;; write-frame!: non-blocking try-write, re-arming on the next writable edge
   ;; when the sidecar has no outbound room. A non-negative return may admit only
   ;; a prefix, so advance by the reported byte count and retry the tail.
   (lambda (frame)
     (define fbuf (pin-immobile frame))
     (define frame-len (bytes-length frame))
     (let loop ([offset 0])
       (when (< offset frame-len)
         (define-values (rc n)
           (conn-call w try-write (ptr-add fbuf offset) (- frame-len offset)))
         (cond
           [(= rc OK)
            (when (= n 0)
              (raise-glowcap 'iroh ERR-IO "iroh try-write admitted zero bytes for a non-empty tail"))
            (loop (+ offset n))]
           [(= rc WOULD-BLOCK)
            (if (conn-waiters-closed? w)
                (raise-glowcap 'iroh ERR-CLOSED "connection closed while writing")
                ;; Backpressure: the partner's reads pace this write with no
                ;; deadline, and `wake-closed!` posts this semaphore on close.
                (begin (semaphore-wait (conn-waiters-writable w)) (loop offset)))]
           [else (check/iroh rc)])))
     (void))
   void ; the sidecar owns admitted bytes; nothing buffered here to flush
   ;; read-some!: drain whatever bytes are buffered, then park on this
   ;; connection's readability together with the pump's wake event and never a
   ;; wire read. `closed?` (or an ERR-CLOSED return) is a clean end of stream;
   ;; 'woke means the pump should re-check its predicate first.
   (lambda (wake-evt)
     (let loop ()
       (define-values (rc n) (conn-call w try-read read-buf READ-CHUNK))
       (cond
         [(= rc OK) (bytes<-c read-buf n)]
         [(= rc WOULD-BLOCK)
          (cond
            [(conn-waiters-closed? w) eof]
            [else
             (define readable (conn-waiters-readable w))
             (define ready (sync readable wake-evt))
             ;; Same rule as TCP port-transport: bytes beat wake. A posted
             ;; progress evt can win `sync` while a try-read would succeed.
             (define-values (rc2 n2) (conn-call w try-read read-buf READ-CHUNK))
             (cond
               [(= rc2 OK) (bytes<-c read-buf n2)]
               [(= rc2 WOULD-BLOCK)
                (if (eq? ready readable) (loop) 'woke)]
               [(= rc2 ERR-CLOSED) eof]
               [else (check/iroh rc2)])])]
         [(= rc ERR-CLOSED) eof]
         [else (check/iroh rc)])))
   ;; close!: drop the routing entry (waking any parked waiter), release the
   ;; connection, and (for the dialer's owned loop) stop the loop and release
   ;; the ephemeral netlayer, in that order, so no foreign call touches the
   ;; endpoint after it is freed. Idempotent through a `closed?` guard and the
   ;; shared `released?` box (loop-stop! may already have released the handle).
   (let ([closed? (box #f)])
     (lambda ()
       (unless (unbox closed?)
         (set-box! closed? #t)
         (loop-unregister! lp key)
         (release-conn-once! w)
         (when owns-loop?
           (dynamic-wind
            void
            (lambda () (loop-stop! lp))
            (lambda ()
              (when owned-netlayer
                (iroh-netlayer-close/release! owned-netlayer))))))))))

;; ── raw byte channels ────────────────────────────────────────────────────────
;; An iroh connection with nothing running over it: raw bytes in, raw bytes out,
;; and no CapTP handshake. Two consumers need exactly that. A byte-transparent
;; relay pipes the bytes between its legs and keys nothing itself (ADR-0033),
;; and a foreign CapTP (a Spritely Goblins vat running its own protocol over a
;; netlayer written for it) frames those bytes its own way. Neither wants the
;; FFI driver listener to bring up CapTP on its behalf.
;;
;; The shape is `byte-channel`: `read` answers the next chunk or eof, `write`
;; sends one by admitting bounded prefixes and waiting only when the sidecar has
;; no outbound room, and `close!` tears the connection down.

;; Wrap a loop-driven transport as a byte channel. `read-some!` parks on the
;; connection's readability with a never-ready wake event, so it only ever
;; answers bytes or eof, never 'woke. `verified-remote` is what QUIC proved
;; about the far end of `conn`, read here because this is where the connection
;; becomes something a consumer holds.
(define (channel-over-transport transport verified-remote)
  (byte-channel
   (lambda () ((async-transport-read-some! transport) never-evt))
   (lambda (data) ((async-transport-write-frame! transport) data))
   (lambda () ((async-transport-close! transport)))
   verified-remote))

;; The endpoint id QUIC verified for the far end of `conn` during the TLS
;; handshake, as the lowercase-hex designator an `iroh` locator carries, or #f
;; when the sidecar could not read it. Accepted and dialed connections both
;; carry one: QUIC authenticates the remote either way, so an accept can name
;; its partner as a dial can.
;;
;; A connection whose proof cannot be read answers #f rather than raising: the
;; bytes still move, and a consumer that pipes them (a relay) never asks. What
;; #f costs is attribution: a consumer weighing a partner's claim has nothing
;; to weigh it against and must call the partner unproven.
(define (conn-verified-remote conn)
  (define buf (make-bytes IROH-NODE-ID-BYTES))
  (define-values (rc len) ((iroh-fn 'conn-remote-node-id) conn buf IROH-NODE-ID-BYTES))
  (and (= rc OK) (bytes->string/utf-8 (subbytes buf 0 len))))

;; Dial an endpoint by id (plus direct-address hints, which a discovery posture
;; may leave empty) and answer the raw byte channel over it. `owned-netlayer` is
;; the endpoint the channel's close should tear down, or #f when the caller keeps
;; it and serves other connections from the same loop.
(define (dial-channel-over lp owned-netlayer node-id direct-addresses reachability)
  (define conn (loop-dial! lp node-id direct-addresses))
  (loop-register! lp conn)
  (channel-over-transport (iroh-loop-transport lp conn owned-netlayer (and owned-netlayer #t))
                          (conn-verified-remote conn)))

;; Open the byte-fed Host's iroh transport. The transport owns the endpoint and
;; readiness loop; the second value is the remote endpoint key QUIC proved.
;; A CapTP connector supplies its Host seed so the endpoint authenticates the
;; same identity the Host advertises. A raw relay may omit it for a fresh key.
(define (dial-byte-transport node-id direct-addresses reachability
                             [worker-threads #f] #:seed [seed #f])
  (define-values (netlayer _seed)
    (iroh-netlayer-new
     (make-iroh-config reachability #:worker-threads worker-threads) seed))
  (define lp (make-iroh-loop netlayer))
  (with-handlers ([(lambda (_) #t)
                   (lambda (e)
                     (loop-stop! lp)
                     (iroh-netlayer-close/release! netlayer)
                     (raise e))])
    (define conn (loop-dial! lp node-id direct-addresses))
    (loop-register! lp conn)
    (values (iroh-loop-transport lp conn netlayer #t)
            (conn-verified-remote conn))))

;; Dial an iroh `ocapn://` locator to a byte channel, completing NO CapTP
;; handshake: the relay only pipes bytes, and the two ends key the session end to
;; end. This is the Racket sibling of the TypeScript `dialLocatorForRelay` and the
;; Python `dial_locator_for_relay`; the iroh readiness compose lives in each
;; binding over the same C-ABI conn and readiness primitives the serve loop
;; drives. The direct-address hint reaches the conformance host over loopback
;; (Direct); a deployment relay resolves node ids by discovery. One call makes
;; one transport attempt; the embedding application owns any reconnect policy
;; around that relay request.
;;
;; The local endpoint is ephemeral and released with the channel, which suits a
;; caller that only ever dials, holds no name of its own, and wants one
;; connection. A caller a partner also reaches dials from its own endpoint with
;; `iroh-endpoint-dial` instead, so both directions carry the one identity it
;; publishes.
(define (dial-locator-for-relay locator reachability)
  (define loc (parse-locator locator))
  (unless (string=? (locator-transport loc) TRANSPORT-IROH)
    (error 'dial-locator-for-relay
           "expected an iroh locator, got transport ~a" (locator-transport loc)))
  (define-values (transport verified-remote)
    (dial-byte-transport
     (locator-designator loc)
     (hash-ref (locator-hints loc) HINT-DIRECT-ADDRESSES "")
     reachability
     1))
  (channel-over-transport transport verified-remote))
;; ── the raw byte-channel endpoint ────────────────────────────────────────────
;; One bound iroh endpoint whose partners are raw byte channels, in both
;; directions: it accepts and it dials, and every connection either way rides its
;; one readiness loop and carries its one node id. That symmetry is the point. A
;; consumer a partner can also reach has a name of its own, and a dial from some
;; other endpoint would reach the partner under a key that is not the one it
;; publishes.
;;
;; Nothing runs over the bytes here. A consumer with its own protocol needs
;; that: a foreign CapTP (a Spritely Goblins vat over a netlayer
;; written for it) frames them its own way. The keyed glowcap server below is
;; the other consumer, and it is this endpoint plus a CapTP host.
(struct iroh-endpoint (netlayer loop reachability))

;; Bind an iroh endpoint. `reachability` is required, an IROH-REACH-* posture, no
;; default. Optional `seed` is a 32-byte Ed25519 secret, so a caller that also
;; signs something under that key gets one identity for the endpoint and the
;; signature; omit it for a fresh random key.
(define (open-iroh-endpoint config [seed #f])
  (define-values (nl _seed) (iroh-netlayer-new config seed))
  (define e (iroh-endpoint nl (make-iroh-loop nl) (iroh-config-reachability config)))
  ;; Release fallback: a caller that drops the endpoint without closing it still
  ;; gets the readiness loop thread stopped (a live GC root that would otherwise
  ;; pin the whole graph forever) and the endpoint fd released. The loop thread
  ;; roots only the loop, never `e`, so `e` stays collectable and this fires; the
  ;; close is idempotent, so it is harmless after an explicit one.
  (register-finalizer
   e
   (lambda (q)
     ;; Collection has no caller to receive the retained loop failure. Explicit
     ;; close remains its observing barrier; the finalizer only guarantees
     ;; release and must not raise on the collector's thread.
     (run-ffi-finalizer! "iroh-endpoint.finalize" (lambda () (iroh-endpoint-close! q)) #:layer 'transport)))
  e)

;; Internal fault projection used by the resident loop and the binding's tests.
(define (iroh-endpoint-record-failure! e error)
  (record-iroh-loop-failure! (iroh-endpoint-loop e) error))

;; This endpoint's id: the dialable designator an `iroh` locator carries.
(define (iroh-endpoint-node-id e)
  (iroh-netlayer-node-id (iroh-endpoint-netlayer e)))

;; This endpoint's direct-address hints (comma-separated), the dialable
;; addresses with no relay, valid on loopback/LAN.
(define (iroh-endpoint-direct-addresses e)
  (iroh-netlayer-direct-addresses (iroh-endpoint-netlayer e)))

;; Claim the next accepted connection and serve it from the endpoint's loop, the
;; one every other connection rides. Parks on the accept gate when none is
;; pending, and raises once the endpoint is closed. `who` names the caller in
;; that raise, so a closed keyed server and a closed byte endpoint each report
;; themselves. This is the transport under both accept surfaces. Answers the
;; transport and the partner id QUIC verified for it, because the connection is
;; the only thing that holds that proof and it is gone once the raw handle is.
(define (accept-loop-transport who e)
  (define nl (iroh-endpoint-netlayer e))
  (define lp (iroh-endpoint-loop e))
  (let loop ()
    (define-values (rc conn) ((iroh-fn 'netlayer-try-accept) (iroh-netlayer-handle nl)))
    (cond
      [(= rc OK)
       (loop-register! lp conn)
       (values (iroh-loop-transport lp conn #f #f) (conn-verified-remote conn))]
      [(= rc WOULD-BLOCK)
       (if (iroh-loop-accept-closed? lp)
           (raise-glowcap who ERR-CLOSED "server closed")
           ;; An accept waits for a peer by design; `wake-all!` posts it on stop.
           (begin (semaphore-wait (iroh-loop-accept-sema lp)) (loop)))]
      [else (check/iroh rc)])))

;; Park until a partner arrives, then answer its byte channel. Raises once the
;; endpoint is closed.
(define (iroh-endpoint-accept e)
  (define-values (transport verified-remote)
    (accept-loop-transport 'iroh-endpoint-accept e))
  (channel-over-transport transport verified-remote))

;; Dial a partner by endpoint id (plus direct-address hints, which a discovery
;; posture may leave empty) from this endpoint, and answer its byte channel. The
;; partner's QUIC handshake therefore authenticates this endpoint's own node id,
;; the same one `iroh-endpoint-node-id` publishes. Closing the channel closes
;; that one connection and leaves the endpoint serving.
(define (iroh-endpoint-dial e node-id direct-addresses)
  (dial-channel-over (iroh-endpoint-loop e) #f node-id direct-addresses
                     (iroh-endpoint-reachability e)))

;; Stop accepting, stop the readiness loop (joining its thread and releasing any
;; still-registered connection), and release the endpoint. Idempotent.
(define (iroh-endpoint-close! e)
  (dynamic-wind
   void
   (lambda () (loop-stop! (iroh-endpoint-loop e)))
   (lambda () (iroh-netlayer-close/release! (iroh-endpoint-netlayer e)))))

(module+ test
  (require rackunit)
  ;; A reader or writer woken by close calls again after the release. The call
  ;; must not reach the freed handle, and the handle is released once.
  (define w (conn-waiters 'handle (make-semaphore 0) (make-semaphore 0) (box #f) #f))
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
    (check-equal? (length calls) 1)))
