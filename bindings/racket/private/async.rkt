#lang racket/base
;; Internal: the transport layer under the byte-fed CapTP session. It owns how
;; raw bytes move (the `async-transport` closures over Racket TCP ports, with
;; the iroh companion injecting its own). Framing and the unconsumed tail are
;; the core's: the pump in `private/pump.rkt` hands each read to
;; `glowcap_host_session_feed_bytes`, whose codec delimits each complete frame
;; (both codecs, both frame shapes, the frame cap enforced during the scan)
;; and buffers a partial frame in the session itself. This module knows
;; nothing about the host.

(require racket/tcp
         "claim.rkt"
         "constants.rkt"
         "turn.rkt")

(provide (all-defined-out))

;; ── The transport ─────────────────────────────────────────────────────────────
;; How bytes move for one session and how it tears down. The core supplies
;; the TCP port transport below; the `glowcap-iroh` companion supplies the iroh
;; one, so the iroh artifact stays out of this core module entirely.
;;   write-frame! : (bytes? -> void)                 write one outbound frame
;;   flush!       : (-> void)                        flush buffered output
;;   read-some!   : (evt? -> (or/c bytes? eof-object? 'woke))
;;       Wait for inbound bytes or the pump’s wake event.
;;       A wake can combine progress and a deadline. Identify transport
;;       readiness or tag the wake result, since sync returns the selected
;;       branch of a choice. Return 'woke so a pump parked on the wire still
;;       notices progress another thread made on the shared host (a settle fired
;;       by a sibling session's feed). The pump calls it with breaks off, so
;;       wait through `(read-waiter)`: an interrupt then lands only in the
;;       wait, where it and taken input exclude each other.
;;   close!       : (-> void)                        release the transport
;;
;; Contract: `write-frame!` and `flush!` move bytes only. They must not call a
;; host verb or feed a session. A writer runs under the session's write
;; gate, so a transport that re-enters the host from its write half would
;; self-deadlock on the gate it already holds.
(struct async-transport (write-frame! flush! read-some! close!))

;; A transport whose `close!` can wait on a partner that reads nothing.
;; `abort!` drops unwritten bytes, and it ends a write or close parked on them.
;; A transport that declares none ends its parked write in `close!`.
(struct abortable-transport async-transport (abort!))

;; A native TCP channel whose pressure close can end writes independently.
;; The Session gives discard-input! its existing reader claim first.
(struct terminal-tcp-transport abortable-transport (finish-writes! discard-input!))

;; The per-session pump state `session` builds on: the transport carrying
;; the bytes, the single-reader gate (`reader` is the claim of the thread
;; reading the stream, so two green threads never interleave reads), the
;; once-per-session `tail-resumed?` flag (the pump's first open-session read
;; step dispatches the frames the core held behind the handshake hello), the
;; `closed?` flag the reader raises on end of stream, and the `released?`
;; flag guarding the C handle after `session-close!` (no host verb may touch
;; a released session). `session` boxes the owning `session` once it is built, so a
;; flush can reach the host from the pump handle alone.
;; `unfed` boxes input a reader took from the transport that the Host has not
;; yet taken, so a reader interrupted between the two leaves it for the next.
;; `refeed` boxes the event before which nobody feeds or reads, because the Host had no
;; memory for the input it was given, or #f.
;; `serve-hook` is a box holding a thunk `session-serve` runs once before its
;; first pump: how a loop-backed session announces post-open setup is done so
;; the driver loop starts delivering its inbound. Byte-fed connections keep
;; the default no-op; their serve loop resumes retained input directly.
(struct async-connection (transport tail-resumed? reader closed? released? session serve-hook unfed refeed)
  #:transparent)

(define (make-async-connection transport)
  (async-connection transport (box #f) (make-claim) (box #f) (box #f) (box #f) (box void) (box #f) (box #f)))

;; Whether the caller of a read that runs with breaks off had them on. The
;; pump reads that way so the input it takes always reaches the session.
(define current-read-breakable? (make-parameter #f))

;; The procedure that waits for a read, the one place a break may land in a read:
;; a break there and a chosen event exclude each other, so a broken read took
;; nothing. Call it before the read disables breaks itself.
(define (read-waiter)
  (define breakable? (or (current-read-breakable?) (break-enabled)))
  (lambda evts (apply park 'read #:breakable? breakable? evts)))

;; The TCP port transport: frames concatenate into the byte stream and flush
;; once; a fill reads whatever is ready, waiting on the port and the wake event
;; together (both yield to the scheduler); close shuts both ports.
;; Leave the ports on Racket's TCP default (`'block`): since 8.8.0.8 that mode
;; sets TCP_NODELAY. `'none` would re-enable Nagle; `flush!` is what pushes.
;; `connection` is the custodian that owns socket ports. Closing a socket port
;; can wait on the bytes it still holds, and a parked write then waits with it.
;; The custodian's shutdown ends both. Pipe ports need none, since closing one
;; ends its parked write.
(define (port-transport in out #:custodian [connection #f])
  (define (read-avail)
    (define buf (make-bytes BINDING-STREAM-READ-CHUNK-BYTES))
    (define n (read-bytes-avail! buf in))
    (if (eof-object? n) eof (subbytes buf 0 n)))
  (define (write-frame! frame) (call-waiting 'write (lambda () (write-bytes frame out))))
  (define (flush!) (call-waiting 'write (lambda () (flush-output out))))
  (define (read-some! wake-evt)
    ;; Bytes always beat wake: `sync` among ready events is nondeterministic,
    ;; so a posted progress evt can starve an input port that already holds
    ;; the partner's reply (CLIENT_TIMEOUT, serve still alive). Recheck after
    ;; wake for the same reason: both can become ready together.
    (cond
      [(byte-ready? in) (read-avail)]
      [else
       (define ready ((read-waiter) in wake-evt))
       (cond
         [(eq? ready in) (read-avail)]
         [(byte-ready? in) (read-avail)]
         [else 'woke])]))
  (define (close-ports!)
    (call-waiting 'close (lambda () (close-output-port out)))
    (close-input-port in))
  (define tcp? (and (tcp-port? in) (tcp-port? out)))
  (define (abort!)
    (cond [connection (custodian-shutdown-all connection)]
          [tcp? (tcp-abandon-port out) (tcp-abandon-port in)]))
  (define (close!)
    ;; A live custodian stays registered with its parent. Ports without a
    ;; private custodian have no additional owner to retire on ordinary close.
    (dynamic-wind void close-ports!
                  (lambda () (when connection (custodian-shutdown-all connection)))))
  (cond
    [tcp?
     (define (finish-writes!) (call-waiting 'close (lambda () (close-output-port out))))
     (define (discard-input!)
       (define buf (make-bytes BINDING-STREAM-READ-CHUNK-BYTES))
       (let loop ()
         (park 'session-close in)
         (unless (eof-object? (read-bytes-avail! buf in)) (loop))))
     (terminal-tcp-transport write-frame! flush! read-some! close! abort!
                             finish-writes! discard-input!)]
    [connection (abortable-transport write-frame! flush! read-some! close! abort!)]
    [else (async-transport write-frame! flush! read-some! close-ports!)]))
