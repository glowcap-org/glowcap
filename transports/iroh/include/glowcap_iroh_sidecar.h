/* glowcap_iroh_sidecar.h, the C seam of the iroh netlayer sidecar (ADR-0021).
 *
 * Hand-written. The implementation is transports/iroh/src/lib.rs (a Rust
 * staticlib over the iroh crate, emitting libglowcap_iroh_sidecar.a). The
 * consumer is the Zig sidecar owner src/net/transport/iroh/sidecar.zig. The
 * explicitly blocking calls (connect_blocking/accept/conn_read/conn_write)
 * block the calling thread. Evented connect, accept, and stream I/O report
 * terminal/readiness state over one fd so a single loop thread multiplexes
 * many connections. The endpoint owns the private tokio runtime driving both
 * surfaces. No call panics across this boundary. Failures come back as null
 * handles or negative return values. A NULL handle is refused and never
 * dereferenced: a call that borrows one returns its failure value, and a
 * release or close is a no-op.
 *
 * This is the private byte-level seam. It is prefixed
 * glowcap_iroh_sidecar_* so it shares no symbol prefix with the public
 * frame-level ABI (glowcap_iroh_netlayer_*, in include/glowcap_net_transport_iroh.h): the
 * two link into one library without colliding.
 *
 * Buffers: a `pointer + length` pair is borrowed for the call only. An input
 * addresses that many readable bytes that nothing modifies during the call. An
 * output addresses that many writable bytes, or aligned records, that nothing
 * else accesses during the call; it need not be initialized.
 *
 * Lifetime order: free every connection before its endpoint, and free the
 * endpoint last. Handles are owned by exactly one caller and are not
 * reference-counted.
 */

#ifndef GLOWCAP_IROH_SIDECAR_H
#define GLOWCAP_IROH_SIDECAR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Reachability postures for glowcap_iroh_sidecar_endpoint_new. The caller
 * always passes one. There is no default. A glowcap peer never turns on relays
 * or a discovery service as a hidden implementation detail. The host chooses,
 * in the open, how the endpoint becomes reachable.
 *
 *   DIRECT             relay-less, lookup-less. Dial by id plus explicit
 *                      address hints (loopback/LAN).
 *   DISCOVERY          the number-0 relays and DNS/pkarr discovery: a peer is
 *                      dialable by id alone over the public internet, with
 *                      hole-punching and NAT traversal.
 *   DISCOVERY_NO_RELAY DNS/pkarr discovery without relays (publishes direct
 *                      addresses; no relay fallback).
 *   LOCAL_DISCOVERY    an in-process shared address book: every endpoint in
 *                      this mode publishes its own address and resolves peers
 *                      by id alone, with no relay, DNS, or address hints. For
 *                      tests and same-process embeddings, never the internet. */
#define GLOWCAP_IROH_REACH_DIRECT 0u
#define GLOWCAP_IROH_REACH_DISCOVERY 1u
#define GLOWCAP_IROH_REACH_DISCOVERY_NO_RELAY 2u
#define GLOWCAP_IROH_REACH_LOCAL_DISCOVERY 3u

/* The event-driven surface (ADR-0019). An endpoint serves many connections
 * from one host thread: the loop polls one readiness fd, drains
 * (subject, events) records, and drives non-blocking byte I/O. WOULD_BLOCK is
 * the try_read/try_write sentinel, distinct from 0 (clean end of stream) and
 * -1 (error). EV_ACCEPT and EV_SHUTDOWN use subject 0. EV_CONNECT uses the
 * caller's request id. Connection I/O uses a stable endpoint-scoped connection id. */
#define GLOWCAP_IROH_WOULD_BLOCK ((intptr_t)-2)
#define GLOWCAP_IROH_EV_READABLE 1u
#define GLOWCAP_IROH_EV_WRITABLE 2u
#define GLOWCAP_IROH_EV_CLOSED 4u
#define GLOWCAP_IROH_EV_ACCEPT 8u
#define GLOWCAP_IROH_EV_CONNECT 16u
#define GLOWCAP_IROH_EV_SHUTDOWN 64u

/* Bound on the text either connect surface reports for one failed dial:
 * iroh's own account of the fault beside the dial code, so an embedder learns
 * which relay refused, which address stayed silent, or what the QUIC close
 * reason was, not only "unreachable". The sidecar keeps at most this many
 * bytes per failed dial, cut at the last whole UTF-8 sequence that fits. A
 * caller buffer of this size never sees a truncated copy. */
#define GLOWCAP_IROH_DIAL_TEXT_BYTES 256u

/* The dial classification, in `out_code` and the return of the evented start
 * and finish calls. A dial that succeeds reports OK. A failure reports one of:
 *   INVALID      a malformed node id or address hint, or a refused argument
 *   TIMEOUT      a bounded deadline passed
 *   UNREACHABLE  the QUIC connection could not be established
 *   LOST         the connection came up, then the stream failed
 *   CANCELED     the dial was canceled before it finished
 *   PENDING      the terminal result was requested before the dial completed
 *   BUSY         the dial admission table is full, and the start owes no event
 *   CLOSED       the endpoint is already closed (permanent for the endpoint)
 *   REFUSED      the partner or this endpoint rejected the handshake */
#define GLOWCAP_IROH_DIAL_OK 0
#define GLOWCAP_IROH_DIAL_INVALID 1
#define GLOWCAP_IROH_DIAL_TIMEOUT 2
#define GLOWCAP_IROH_DIAL_UNREACHABLE 3
#define GLOWCAP_IROH_DIAL_LOST 4
#define GLOWCAP_IROH_DIAL_CANCELED 5
#define GLOWCAP_IROH_DIAL_PENDING 6
#define GLOWCAP_IROH_DIAL_BUSY 7
#define GLOWCAP_IROH_DIAL_CLOSED 8
#define GLOWCAP_IROH_DIAL_REFUSED 9

/* One drained readiness record. subject is 0 for EV_ACCEPT and EV_SHUTDOWN, the caller request
 * id for EV_CONNECT, and otherwise glowcap_iroh_sidecar_conn_id(conn). The Zig
 * resident reads the identical layout, so this struct is kept in lockstep with
 * the Rust GlowcapIrohReadyEvent and the resident's ReadyEvent. */
typedef struct glowcap_iroh_sidecar_ready_event {
  size_t subject;
  uint32_t events;
} glowcap_iroh_sidecar_ready_event;

/* An iroh endpoint: a bound QUIC socket pair plus the tokio runtime driving
 * it. Created by glowcap_iroh_sidecar_endpoint_new. Released by
 * glowcap_iroh_sidecar_endpoint_free. */
typedef struct glowcap_iroh_sidecar_endpoint glowcap_iroh_sidecar_endpoint;

/* One QUIC connection carrying one bidirectional stream, the OCapN session's
 * byte channel. Created by glowcap_iroh_sidecar_connect_blocking,
 * glowcap_iroh_sidecar_endpoint_finish_connect, or the bounded accept.
 * Released by glowcap_iroh_sidecar_conn_free. */
typedef struct glowcap_iroh_sidecar_conn glowcap_iroh_sidecar_conn;

/* One endpoint's configuration, passed by pointer so a new setting is a field
 * rather than a wider signature every caller has to agree on. `reachability` is
 * one of GLOWCAP_IROH_REACH_* and is mandatory, it decides whether the
 * endpoint uses relays or a discovery service, and there is no default. An
 * unknown value returns NULL.
 *
 * `connect_timeout_ms` is the per-endpoint stream-establishment deadline in
 * milliseconds that bounds every dial connect + first-stream open and each
 * accepted stream on this endpoint.
 *
 * `idle_timeout_ms` is how long a connection survives with nothing arriving on
 * it, and so how quickly a peer that was killed rather than closed stops
 * counting as connected: such a peer sends nothing, and UDP has no equivalent
 * of the FIN a dying TCP process gets from the operating system, so nothing
 * else ends the connection. There is no keep-alive beside it. The sidecar
 * derives the heartbeat from this timeout so the two cannot be put out of step.
 *
 * `worker_threads` sizes this endpoint's private tokio runtime. 0 selects the
 * sidecar default. It is an endpoint cost, not a per-connection cost.
 *
 * 0 means the built-in default for either timeout or the worker count. */
typedef struct glowcap_iroh_sidecar_endpoint_config {
  uint32_t reachability;
  uint64_t connect_timeout_ms;
  uint64_t idle_timeout_ms;
  uint32_t worker_threads;
} glowcap_iroh_sidecar_endpoint_config;

/* Create an endpoint and bind its UDP sockets. `secret_seed32` is either NULL
 * (a fresh random Ed25519 endpoint key is generated) or a pointer to exactly
 * 32 bytes of secret key material the caller keeps owning. `config` is
 * mandatory. A NULL one returns NULL. Returns an owned handle, or NULL on
 * failure. Blocks until the sockets are bound. */
glowcap_iroh_sidecar_endpoint *glowcap_iroh_sidecar_endpoint_new(
    const uint8_t *secret_seed32,
    const glowcap_iroh_sidecar_endpoint_config *config);

/* Write this endpoint's id, its Ed25519 public key, the dialable designator,
 * into `out` as lowercase hex (64 bytes; iroh's canonical string form, parsed
 * back by either connect surface). No terminator is written. Returns the
 * complete byte count and copies only when `out_cap` is large enough. A
 * zero-capacity call is the size query. Borrows the handle. */
intptr_t glowcap_iroh_sidecar_endpoint_node_id(const glowcap_iroh_sidecar_endpoint *ep,
                                               uint8_t *out, size_t out_cap);

/* Write this endpoint's directly dialable socket addresses into `out` as a
 * comma-separated UTF-8 list (e.g. "127.0.0.1:5000,[::1]:5001"). Wildcard
 * bindings are reported in loopback form so the list is dialable on the local
 * host. This is the hint string a partner passes to either connect surface.
 * No terminator is written. Returns the complete byte count and copies only
 * when `out_cap` is large enough. A zero-capacity call is the size query.
 * Borrows the handle. */
intptr_t glowcap_iroh_sidecar_endpoint_direct_addrs(const glowcap_iroh_sidecar_endpoint *ep,
                                                     uint8_t *out, size_t out_cap);

/* Dial a remote endpoint by id and open the session's one bidirectional
 * stream. `node_id`/`node_id_len` view the partner's id string. `addr_hints`/
 * `addr_hints_len` view its comma-separated direct-address list. An empty hint
 * list dials by id alone when the endpoint was bound with a discovery posture
 * (DISCOVERY, DISCOVERY_NO_RELAY, or LOCAL_DISCOVERY). A DIRECT endpoint needs
 * the hints. Both views are
 * borrowed for the call only. Blocks until the QUIC connection is up. The
 * returned stream is lazy: the dialer must write first, which OCapN
 * guarantees (the dialer sends op:start-session). Returns an owned handle,
 * or NULL on failure. The endpoint must outlive the connection.
 *
 * `out_code` (when non-NULL) receives a GLOWCAP_IROH_DIAL_* classification:
 * OK on success, else INVALID, TIMEOUT, UNREACHABLE, LOST, CLOSED, or
 * REFUSED. iroh has no connection-refused for a dead port: it never answers,
 * so the dial times out.
 *
 * `out_text` / `out_text_cap` / `out_text_len` carry the failure's text, the
 * same bytes the evented finish call reports: on failure the longest whole
 * UTF-8 prefix that fits `out_text_cap` is copied into `out_text` and its
 * byte count written to `out_text_len` (no terminator). On success the count
 * is 0. A NULL `out_text` with a zero capacity declines the text, and a NULL
 * `out_text_len` declines the count. Size the buffer by
 * GLOWCAP_IROH_DIAL_TEXT_BYTES to receive every retained byte. The
 * text may be empty when the code is the whole fact. Nothing is retained
 * after this call returns. */
glowcap_iroh_sidecar_conn *glowcap_iroh_sidecar_connect_blocking(
    glowcap_iroh_sidecar_endpoint *ep,
    const uint8_t *node_id, size_t node_id_len,
    const uint8_t *addr_hints, size_t addr_hints_len,
    int32_t *out_code,
    uint8_t *out_text, size_t out_text_cap, size_t *out_text_len);

/* Wait at most timeout_ms for a partner connection and first bidirectional
 * stream. Returns only after the dialer has written its first bytes (QUIC bi
 * streams are lazy. OCapN's dialer writes op:start-session immediately), or
 * NULL with out_code set to the same classification connect_blocking uses:
 * GLOWCAP_IROH_DIAL_TIMEOUT for a bounded timeout, GLOWCAP_IROH_DIAL_INVALID
 * for a null endpoint or negative timeout, and GLOWCAP_IROH_DIAL_LOST for
 * endpoint close, panic, or stream-handle construction failure. out_code
 * is mandatory. Private resident-listener primitive. Does not arm or drain
 * readiness. */
glowcap_iroh_sidecar_conn *glowcap_iroh_sidecar_accept_timeout(
    glowcap_iroh_sidecar_endpoint *ep, int32_t timeout_ms,
    int32_t *out_code);

/* Write the connection's QUIC-authenticated remote endpoint id, the 32-byte
 * Ed25519 public key TLS verified during the handshake, into `out_key32`
 * (caller-owned, at least 32 bytes). The transport-layer peer proof the
 * driver installs as pre-feed CapTP hello policy on accept paths (ADR-0028).
 * Returns 0 on success, -1 on failure. Borrows the handle. */
int32_t glowcap_iroh_sidecar_conn_remote_node_id(const glowcap_iroh_sidecar_conn *conn, uint8_t *out_key32);

/* Read up to `len` bytes into `buf`, blocking until at least one byte
 * arrives. Returns the byte count (> 0), 0 at clean end of stream (the
 * partner finished its send side or closed the connection cleanly), or -1 on
 * error. Borrows the handle. `buf` is caller-owned. */
intptr_t glowcap_iroh_sidecar_conn_read(glowcap_iroh_sidecar_conn *conn, uint8_t *buf, size_t len);

/* Write all `len` bytes from `buf`, blocking until the QUIC flow-control
 * window accepts them. Returns `len` on success or -1 on error. Borrows the
 * handle. `buf` is caller-owned and fully consumed before return. */
intptr_t glowcap_iroh_sidecar_conn_write(glowcap_iroh_sidecar_conn *conn, const uint8_t *buf, size_t len);

/* Report stream health after writes. QUIC transmits written bytes eagerly, so
 * there is nothing buffered to push. Returns 0 while the connection is alive
 * and -1 once it is closed or lost. Borrows the handle. */
int32_t glowcap_iroh_sidecar_conn_flush(glowcap_iroh_sidecar_conn *conn);

/* Release a connection handle, closing it gracefully first if still open. NULL
 * is a no-op that returns 0. Returns 0, or -1 when bytes a blocking write
 * accepted may not have reached the partner or the teardown failed. The handle is
 * freed on every outcome, so a failure never leaves it live and there is nothing
 * to retry.
 *
 * A blocking-surface connection that wrote bytes finishes its send stream and
 * blocks until the partner has acknowledged every byte, for the close-drain
 * bound (CLOSE_DRAIN_TIMEOUT in src/lib.rs) at most, and then closes QUIC. The
 * partner reads all of them before its end of stream. When the bound passes, the
 * partner stops the stream, or the connection is lost first, the partner may lose
 * the last bytes and this call returns -1. A partner that closed the connection
 * first reads no more, and this call returns 0. A connection that wrote nothing
 * closes at once and returns 0. One whose write is still parked on another thread
 * also closes at once. That write returns -1, and so does this call when an
 * earlier write was accepted.
 *
 * A readiness-surface connection transfers any admitted final write batch to its
 * writer task, which waits the same way under the same bound. Release never
 * joins that task on the caller's reactor thread, so it returns 0 without knowing
 * whether the partner acknowledged that batch. */
int32_t glowcap_iroh_sidecar_conn_free(glowcap_iroh_sidecar_conn *conn);

/* ── The event-driven scale superset (ADR-0019) ──────────────────────────── */

/* The OS readiness fd for this endpoint's scale surface: the read end of a
 * self-pipe the sidecar nudges whenever a connection (or the acceptor) becomes
 * ready. The completion loop registers this read-only fd once and polls it. On
 * wake it calls glowcap_iroh_sidecar_endpoint_drain_ready. Returns -1 if the
 * readiness channel could not be created. Borrows the handle. The fd is owned by
 * the endpoint and valid until glowcap_iroh_sidecar_endpoint_free. */
int32_t glowcap_iroh_sidecar_endpoint_readiness_fd(const glowcap_iroh_sidecar_endpoint *ep);

/* Drain pending readiness records into the caller's buffer. `out` points at
 * `out_cap` records. The call writes up to that many and returns the count
 * (>= 0), or -1 on error. The call clears coalesced fd bytes before draining
 * authoritative records. No allocation per call. If more remain queued than
 * fit, the endpoint re-nudges its readiness fd so the loop wakes again to drain
 * the rest. Borrows the handle. */
intptr_t glowcap_iroh_sidecar_endpoint_drain_ready(const glowcap_iroh_sidecar_endpoint *ep,
                                                   glowcap_iroh_sidecar_ready_event *out,
                                                   size_t out_cap);

/* Admit one outbound dial without blocking. request_id is nonzero and unique
 * among this endpoint's live requests. The borrowed target is parsed before
 * return. GLOWCAP_IROH_DIAL_OK admits one terminal result and signals
 * EV_CONNECT with request_id when that result is ready. A rejected start
 * produces no result. finish_connect consumes the result once and frees the
 * id for reuse. EV_CONNECT is a readiness hint for the id: an undrained hint
 * can survive finish_connect and coalesce with a later completion for that id. */
int32_t glowcap_iroh_sidecar_endpoint_start_connect(
    glowcap_iroh_sidecar_endpoint *ep, size_t request_id,
    const uint8_t *node_id, size_t node_id_len,
    const uint8_t *addr_hints, size_t addr_hints_len);

/* Consume the current terminal dial result for request_id. On success, writes
 * one owned connection to out_conn and returns GLOWCAP_IROH_DIAL_OK. A terminal
 * failure returns its GLOWCAP_IROH_DIAL_* classification. An unfinished dial
 * returns GLOWCAP_IROH_DIAL_PENDING and remains live. An unknown id returns
 * GLOWCAP_IROH_DIAL_INVALID.
 *
 * `out_text` / `out_text_cap` / `out_text_len` receive the failure's text,
 * which the endpoint retained beside the code from the moment the dial
 * failed: iroh's own account of the fault (its error and source chain on one
 * line), or for a local deadline the deadline it missed. On a failure the
 * longest whole UTF-8 prefix that fits `out_text_cap` is copied into
 * `out_text` and its byte count written to `out_text_len` (no terminator). On
 * success, for a pending request, and for an unknown request the count is 0.
 * A NULL `out_text` with a zero capacity declines the text, and a NULL
 * `out_text_len` declines the count. Size the buffer by
 * GLOWCAP_IROH_DIAL_TEXT_BYTES to receive every retained byte. The
 * text may be empty when the code is the whole fact (a canceled dial). The
 * retained text dies with the request's row, on this call or on endpoint
 * release, whether or not the caller took it. */
int32_t glowcap_iroh_sidecar_endpoint_finish_connect(
    glowcap_iroh_sidecar_endpoint *ep, size_t request_id,
    glowcap_iroh_sidecar_conn **out_conn,
    uint8_t *out_text, size_t out_text_cap, size_t *out_text_len);

/* Cancel an admitted dial. If cancellation wins, the request becomes terminal
 * and signals EV_CONNECT. Canceling a terminal request is idempotent. */
int32_t glowcap_iroh_sidecar_endpoint_cancel_connect(
    glowcap_iroh_sidecar_endpoint *ep, size_t request_id);

/* Start the non-blocking acceptor: incoming connections surface through
 * glowcap_iroh_sidecar_endpoint_try_accept and EV_ACCEPT readiness events
 * instead of the blocking accept. Idempotent. Returns 0 on success, -1 if the
 * readiness channel could not be created. Borrows the handle. */
int32_t glowcap_iroh_sidecar_endpoint_set_nonblocking_accept(glowcap_iroh_sidecar_endpoint *ep);
/* Seal admission and discard queued raw accepts (0), or start a fresh
 * generation (1). Does not close connections already claimed by the caller. */
int32_t glowcap_iroh_sidecar_endpoint_admission(glowcap_iroh_sidecar_endpoint *ep, uint8_t enabled);

/* Claim one connection the acceptor has pulled off the wire, or NULL when none
 * is waiting (the non-blocking accept: NULL is WOULD_BLOCK, not failure, retry
 * on the next EV_ACCEPT). The returned handle is a fresh blocking connection.
 * The loop calls glowcap_iroh_sidecar_conn_set_nonblocking on it. Returns an
 * owned handle or NULL. The endpoint must outlive the connection. */
glowcap_iroh_sidecar_conn *glowcap_iroh_sidecar_endpoint_try_accept(glowcap_iroh_sidecar_endpoint *ep);

/* Move a connection onto the endpoint's readiness surface: the reader and writer
 * tasks take its streams, and from here try_read/try_write replace the blocking
 * conn_read/conn_write. Idempotent. Returns 0 on success, -1 if the readiness
 * channel is unavailable or the streams were already taken. `ep` must be the
 * endpoint that minted `conn`. Borrows both handles. */
int32_t glowcap_iroh_sidecar_conn_set_nonblocking(glowcap_iroh_sidecar_endpoint *ep,
                                                  glowcap_iroh_sidecar_conn *conn);

/* Stable readiness identity, unique for the endpoint's lifetime and never
 * derived from the handle's allocation address. */
size_t glowcap_iroh_sidecar_conn_id(const glowcap_iroh_sidecar_conn *conn);

/* Non-blocking read: copy up to `len` buffered inbound bytes into `buf`. Returns
 * the byte count (> 0), 0 at clean end of stream, -1 on error, or
 * GLOWCAP_IROH_WOULD_BLOCK when no bytes are buffered yet. The connection must
 * have been moved to the readiness surface. Borrows the handle. */
intptr_t glowcap_iroh_sidecar_conn_try_read(glowcap_iroh_sidecar_conn *conn, uint8_t *buf, size_t len);

/* Non-blocking write: copy the prefix that fits into the bounded outbound
 * buffer for the writer task. Returns the admitted byte count, or
 * GLOWCAP_IROH_WOULD_BLOCK when no outbound room remains (re-arm on the next
 * EV_WRITABLE), or -1 on error: a write that failed with no departure
 * observed, a null buffer, or a connection not moved to the readiness surface.
 * A departure is the sidecar observing that the partner stopped reading this
 * stream or closed the connection, or that this endpoint closed it under a
 * live write. The sidecar then drops the bytes still queued, reports one
 * EV_WRITABLE record, and from then on accepts and discards every write in
 * full. The read side reports the end of the partner's stream or the closed
 * connection. A partner that stops reading and keeps its own stream open stays
 * connected: its input is still delivered, and every write to it is
 * discarded. Borrows the handle. */
intptr_t glowcap_iroh_sidecar_conn_try_write(glowcap_iroh_sidecar_conn *conn, const uint8_t *buf, size_t len);

/* Close the endpoint without releasing its handle: an in-flight bounded accept
 * returns NULL, subsequent dials fail, and queued connection closes are
 * delivered. Idempotent. Borrows the handle. The handle stays valid until
 * glowcap_iroh_sidecar_endpoint_free. */
void glowcap_iroh_sidecar_endpoint_close(glowcap_iroh_sidecar_endpoint *ep);

/* Do the waiting of glowcap_iroh_sidecar_endpoint_free without blocking. The
 * first call cancels the dials in flight and starts one task that runs both of
 * release's waits in release's order, so the endpoint closes only after the
 * writers of released connections have sent their last bytes. Returns
 * GLOWCAP_IROH_WOULD_BLOCK until that task has finished, then 0, and the
 * release that follows a 0 returns without waiting. The task signals
 * EV_SHUTDOWN with subject 0 when it finishes. Returns -1 when the readiness
 * channel cannot be created, and nothing has started. Release every connection
 * first, as for release. A failure the waits find is reported by release and
 * not here. Borrows the handle. */
int32_t glowcap_iroh_sidecar_endpoint_shutdown(glowcap_iroh_sidecar_endpoint *ep);

/* Release an endpoint handle. Blocks through two waits, one after the other,
 * then shuts the runtime down. A close no peer acknowledges in time is not a
 * failure. Free every connection minted from this endpoint first, and let every
 * other call on the handle return first. NULL is a no-op.
 *
 * The first wait is for the writers of released connections to send their last
 * bytes. They run together, and each ends within the close-drain bound
 * (CLOSE_DRAIN_TIMEOUT in src/lib.rs) of its connection's release. The second
 * starts the endpoint's close, or joins the one
 * glowcap_iroh_sidecar_endpoint_close started, and waits for peers to
 * acknowledge the queued connection closes, for the close-drain bound at most.
 * The longest release is therefore those two bounds added together. A release
 * that follows a finished glowcap_iroh_sidecar_endpoint_shutdown waits for
 * neither.
 *
 * An endpoint that has received no datagram has completed no handshake. It has
 * no writers, and its second wait is only the silent-close bound
 * (SILENT_CLOSE_TIMEOUT in src/close.rs). A peer whose reply takes longer than
 * that to arrive may have received a dial and hold a half-open connection. The
 * one close notice normally reaches it and ends that connection. If that
 * datagram is lost, nothing resends it after release, and the peer holds the
 * half-open connection until its own handshake or idle timeout ends it. */
/* Consumes ep and returns 0 after shutdown, or -1 when teardown, its close, a
 * connection's release, or a writer task panicked. A connection that was lost or
 * whose write failed answers that on its own handle, through conn_try_write and
 * conn_try_read, and never fails this release.
 * No panic crosses the archive boundary. */
int32_t glowcap_iroh_sidecar_endpoint_free(glowcap_iroh_sidecar_endpoint *ep);

#ifdef __cplusplus
}
#endif

#endif /* GLOWCAP_IROH_SIDECAR_H */
