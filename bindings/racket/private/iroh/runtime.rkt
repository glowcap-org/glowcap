#lang racket/base
;; The iroh transport companion's raw endpoint and readiness runtime.
;;
;; `../iroh.rkt` composes this transport machinery with the public connector,
;; provider, and server surface. This module owns the raw byte-channel endpoint
;; over the readiness loop in `readiness.rkt`; it contains no application-facing
;; selection policy.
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
         "../constants.rkt"
         "../errors.rkt"
         "../ffi-iroh.rkt"
         "../byte-channel.rkt"
         "../finalizer-diagnostics.rkt"
         "../host/state.rkt"
         (only-in "../kept-thread.rkt" kept-thread)
         "../seam.rkt"
         "../transport.rkt"
         (only-in "../turn.rkt" park refuse-wait-in-turn)
         "netlayer.rkt"
         "readiness.rkt"
         (only-in "../locator.rkt"
                  parse-locator locator-transport locator-designator locator-hints))

(require "../late.rkt")
(late-require [#:when-loaded "../loop.rkt" (driver-loop-add-provider! driver-loop-host)])

(provide iroh-loop-provider-parts iroh-adopt-loop!
         make-iroh-config (struct-out iroh-config)
         IROH-REACH-DIRECT IROH-REACH-DISCOVERY IROH-REACH-DISCOVERY-NO-RELAY IROH-REACH-LOCAL-DISCOVERY
         dial-locator-for-relay
         dial-byte-transport
         open-iroh-endpoint
         iroh-endpoint-record-failure! iroh-endpoint-pending-dials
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

(define READ-CHUNK BINDING-IROH-READ-CHUNK-BYTES)

;; ── the iroh `async-transport` ────────────────────────────────────────────────
;; Wrap a loop-driven iroh connection as a core transport. It moves raw bytes
;; through the non-blocking try-read / try-write, the shape the TCP port
;; transport uses, since the frame unit is identical; the readiness loop, not a
;; parked read, decides when bytes are available. `owns-loop?` marks the dialer's
;; pump, which minted its own netlayer and loop and tears both down on close; an
;; accepted link borrows the server's loop and netlayer, so it passes #f.
(define (iroh-loop-transport lp w owned-netlayer owns-loop?)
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
            (when (conn-waiters-closed? w)
              (raise-iroh-loop-failure lp)
              (raise-glowcap 'iroh ERR-CLOSED "connection closed while writing"))
            ;; Backpressure: the partner's reads pace this write with no
            ;; deadline, and `wake-closed!` posts this semaphore on close.
            (park 'iroh (conn-waiters-writable w))
            (loop offset)]
           [else (check/iroh rc)])))
     (void))
   void ; the sidecar owns admitted bytes; nothing buffered here to flush
   ;; read-some!: drain whatever bytes are buffered, then park on this
   ;; connection's readability together with the pump's wake event and never a
   ;; wire read. The archive's ERR-CLOSED is a clean end of stream and its
   ;; ERR-IO a lost connection. `closed?` says only that this side stopped, so
   ;; a failed loop raises its failure and a local close is an end of stream.
   ;; 'woke means the pump should re-check its predicate first.
   (lambda (wake-evt)
     (let loop ()
       (define-values (rc n) (conn-call w try-read read-buf READ-CHUNK))
       (cond
         [(= rc OK) (bytes<-c read-buf n)]
         [(= rc WOULD-BLOCK)
          (cond
            [(conn-waiters-closed? w)
             (raise-iroh-loop-failure lp)
             eof]
            [else
             (define readable (conn-waiters-readable w))
             (define ready ((read-waiter) readable wake-evt))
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
   ;; close!: release the connection, drop its routing entry (waking any parked
   ;; waiter), and (for the dialer's owned loop) stop the loop and release
   ;; the ephemeral netlayer, in that order, so no foreign call touches the
   ;; endpoint after it is freed. Idempotent through a `closed?` guard and the
   ;; shared `released?` box (loop-stop! may already have released the handle).
   (let ([closed? (box #f)])
     (lambda ()
       (parameterize-break #f
         (unless (unbox closed?)
           (set-box! closed? #t)
           (loop-drop! lp w)
           (when owns-loop?
             (dynamic-wind
              void
              (lambda () (loop-stop! lp))
              (lambda ()
                (when owned-netlayer
                  (iroh-netlayer-close/release! owned-netlayer)))))))))))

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
;; becomes something a consumer holds. Each of its three procedures may wait, so a
;; behavior is refused all of them.
(define (channel-over-transport transport verified-remote)
  (define (refuse) (refuse-wait-in-turn 'byte-channel))
  (byte-channel
   (lambda () (refuse) ((async-transport-read-some! transport) never-evt))
   (lambda (data) (refuse) ((async-transport-write-frame! transport) data))
   (lambda () (refuse) ((async-transport-close! transport)))
   verified-remote))

;; The endpoint id QUIC verified for the far end of `w`'s connection during the TLS
;; handshake, as the lowercase-hex designator an `iroh` locator carries, or #f
;; when the sidecar could not read it. Accepted and dialed connections both
;; carry one: QUIC authenticates the remote either way, so an accept can name
;; its partner as a dial can.
;;
;; A connection whose proof cannot be read answers #f rather than raising: the
;; bytes still move, and a consumer that pipes them (a relay) never asks. What
;; #f costs is attribution: a consumer weighing a partner's claim has nothing
;; to weigh it against and must call the partner unproven.
(define (conn-verified-remote w)
  (define buf (make-bytes IROH-NODE-ID-BYTES))
  (define-values (rc len) (conn-call w (iroh-fn 'conn-remote-node-id) buf IROH-NODE-ID-BYTES))
  (and (= rc OK) (bytes->string/utf-8 (subbytes buf 0 len))))

;; Dial an endpoint by id (plus direct-address hints, which a discovery posture
;; may leave empty) and answer the raw byte channel over it. `owned-netlayer` is
;; the endpoint the channel's close should tear down, or #f when the caller keeps
;; it and serves other connections from the same loop.
(define (dial-channel-over lp owned-netlayer node-id direct-addresses reachability)
  (refuse-wait-in-turn 'iroh-dial)
  (define caller-breaks? (break-enabled))
  (parameterize-break #f
    (define w (loop-dial! lp node-id direct-addresses caller-breaks?))
    (channel-over-transport (iroh-loop-transport lp w owned-netlayer (and owned-netlayer #t))
                            (conn-verified-remote w))))

;; Open the byte-fed Host's iroh transport. The transport owns the endpoint and
;; readiness loop; the second value is the remote endpoint key QUIC proved.
;; A CapTP connector supplies its Host seed so the endpoint authenticates the
;; same identity the Host advertises. A raw relay may omit it for a fresh key.
;; The endpoint opens with all of `config`.
(define (dial-byte-transport node-id direct-addresses config #:seed [seed #f])
  (refuse-wait-in-turn 'iroh-dial)
  (define caller-breaks? (break-enabled))
  ;; Only the parked wait inside the dial is breakable, so the endpoint always
  ;; reaches either the transport that owns it or the release below.
  (parameterize-break #f
    (define-values (netlayer _seed) (iroh-netlayer-new config seed))
    (define-values (lp settled) (start-dial-loop! netlayer))
    (with-handlers ([(lambda (_) #t)
                     (lambda (e)
                       (raise-after-cleanups
                        e
                        (list (lambda () (loop-stop! lp))
                              (lambda () (iroh-netlayer-close/release! netlayer))
                              (lambda () (semaphore-post settled)))))])
      (define w (loop-dial! lp node-id direct-addresses caller-breaks?))
      (define transport (iroh-loop-transport lp w netlayer #t))
      (semaphore-post settled)
      (values transport (conn-verified-remote w)))))

;; Start the readiness thread of a one-shot dial's endpoint. That thread holds
;; the endpoint, so collection never reaches either while the dial waits. A
;; second thread therefore watches the dialing thread, and releases both if it
;; dies before it posts the returned semaphore. Stopping the loop and closing
;; the endpoint both do nothing the second time, so a caller killed inside its
;; own cleanup is covered too.
(define (start-dial-loop! netlayer)
  (define dialer (current-thread))
  (define settled (make-semaphore 0))
  (define lp
    (call-as-atomic ; a kill leaves no readiness thread without its watcher
     (lambda ()
       (define lp (make-iroh-loop netlayer))
       (kept-thread
        (lambda ()
          (park 'iroh (semaphore-peek-evt settled) (thread-dead-evt dialer))
          (unless (semaphore-try-wait? settled)
            ;; No caller is left to receive a failure from either release.
            (run-ffi-finalizer! "iroh-dial.abandoned.loop" (lambda () (loop-stop! lp)) #:layer 'transport)
            (run-ffi-finalizer! "iroh-dial.abandoned.endpoint"
                                (lambda () (iroh-netlayer-close/release! netlayer))
                                #:layer 'transport))))
       lp)))
  (values lp settled))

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
     (make-iroh-config reachability #:worker-threads 1)))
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
  (refuse-wait-in-turn 'open-iroh-endpoint)
  (define-values (nl _seed) (iroh-netlayer-new config seed))
  ;; Release fallback: a caller that drops the endpoint without closing it still
  ;; gets the readiness loop thread stopped (a live GC root that would otherwise
  ;; pin the whole graph forever) and the endpoint fd released. The loop thread
  ;; roots only the loop, never `e`, so `e` stays collectable and this fires; the
  ;; close is idempotent, so it is harmless after an explicit one. The thread
  ;; starts in the section that registers the fallback, so a caller killed
  ;; here leaves no thread without one.
  (call-as-atomic
   (lambda ()
     (define e (iroh-endpoint nl (make-iroh-loop nl) (iroh-config-reachability config)))
     (register-finalizer
      e
      (lambda (q)
        ;; Collection has no caller to receive the retained loop failure. Explicit
        ;; close remains its observing barrier; the finalizer only guarantees
        ;; release and must not raise on the collector's thread.
        (run-ffi-finalizer! "iroh-endpoint.finalize" (lambda () (iroh-endpoint-close! q)) #:layer 'transport)))
     e)))

;; Internal projections of the readiness loop for the binding's tests.
(define (iroh-endpoint-record-failure! e error)
  (record-iroh-loop-failure! (iroh-endpoint-loop e) error))
(define (iroh-endpoint-pending-dials e)
  (iroh-loop-pending-dials (iroh-endpoint-loop e)))

;; This endpoint's id: the dialable designator an `iroh` locator carries.
(define (iroh-endpoint-node-id e)
  (iroh-netlayer-node-id (iroh-endpoint-netlayer e)))

;; This endpoint's direct-address hints (comma-separated), the dialable
;; addresses with no relay, valid on loopback/LAN.
(define (iroh-endpoint-direct-addresses e)
  (iroh-netlayer-direct-addresses (iroh-endpoint-netlayer e)))

;; Claim the next accepted connection and serve it from the endpoint's loop, the
;; one every other connection rides. Parks on the accept gate when none is
;; pending, and raises the loop's failure once the loop fails, or ERR-CLOSED once
;; the endpoint is closed. `who` names the caller in that closed raise, so a closed
;; keyed server and a closed byte endpoint each report themselves. This is the
;; transport under both accept surfaces. Answers the transport and the partner id
;; QUIC verified for it, because the connection is the only thing that holds that
;; proof and it is gone once the raw handle is.
(define (accept-loop-transport who e)
  (refuse-wait-in-turn who)
  (define nl (iroh-endpoint-netlayer e))
  (define lp (iroh-endpoint-loop e))
  (define try-accept (iroh-fn 'netlayer-try-accept))
  (define caller-breaks? (break-enabled))
  ;; Claim and register one connection atomically, so a stop refuses the claim
  ;; or finds the connection in its sweep.
  (define (claim)
    (start-atomic)
    (define-values (rc w)
      (if (iroh-loop-stop? lp)
          (values WOULD-BLOCK #f)
          (let-values ([(rc conn) (try-accept (iroh-netlayer-handle nl))])
            (values rc (and (= rc OK) (loop-register! lp conn))))))
    (end-atomic)
    (values rc w))
  (parameterize-break #f
    (let loop ()
      (define-values (rc w) (claim))
      (cond
        [(= rc OK)
         (values (iroh-loop-transport lp w #f #f) (conn-verified-remote w))]
        [(= rc WOULD-BLOCK)
         (define gate (iroh-loop-accept-sema lp))
         (define closed (semaphore-peek-evt (iroh-loop-accept-closed lp)))
         (when (sync/timeout 0 closed)
           (raise-iroh-loop-failure lp)
           (raise-glowcap who ERR-CLOSED "server closed"))
         ;; An accept waits for a peer by design; `wake-all!` posts `closed` on stop.
         (park who #:breakable? caller-breaks? gate closed)
         (loop)]
        [else (check/iroh rc)]))))

;; Park until a partner arrives, then answer its byte channel. Raises once the
;; endpoint is closed or its readiness loop fails.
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
  (refuse-wait-in-turn 'iroh-endpoint-close!)
  (parameterize-break #f
    (dynamic-wind
     void
     (lambda () (loop-stop! (iroh-endpoint-loop e)))
     (lambda () (iroh-netlayer-close/release! (iroh-endpoint-netlayer e))))))

(module+ test
  (require (submod "readiness.rkt" test)))
