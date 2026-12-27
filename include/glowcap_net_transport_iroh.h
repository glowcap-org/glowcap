/* Generated from src/c_abi/net_transport/iroh/mod.zig by tools/gen/header/iroh.zig.
   Do not edit by hand: run `zig build gen-header-net-transport-iroh`.
   Function signatures are reflected from the Zig source, so this header
   cannot drift from the implementation.

   The iroh transport's public C ABI: a separate artifact
   (libglowcap_net_transport_iroh) that links the Rust iroh sidecar
   (ADR-0021). It is a companion, not a superset: it exports only the
   glowcap_iroh_* family and shares no core symbol with libglowcap_ocapn,
   so a consumer links BOTH archives and includes BOTH headers. The
   shared frame, peer, and context vocabulary lives in glowcap_ocapn.h
   (included below) and the archives agree on its layout; only the two
   iroh handles and the glowcap_iroh_* prototypes are declared here. The
   iroh family has its own last-error slot, read through
   glowcap_iroh_last_error rather than glowcap_ocapn's glowcap_last_error.

   This is NOT transports/iroh/include/glowcap_iroh_sidecar.h, which is
   the sidecar's internal byte-level seam (glowcap_iroh_sidecar_connect_blocking,
   glowcap_iroh_sidecar_conn_read, ...). This is the frame-level public
   surface (glowcap_iroh_netlayer_*, glowcap_iroh_conn_try_read, ...). */
#ifndef GLOWCAP_NET_TRANSPORT_IROH_H
#define GLOWCAP_NET_TRANSPORT_IROH_H

#include <stddef.h>
#include <stdint.h>
#include "glowcap_ocapn.h"
#include "glowcap_transport_provider.h"

#ifdef __cplusplus
extern "C" {
#endif
/* Orientation: the iroh transport is the host-driven netlayer boundary's
   encrypted-QUIC sibling of the TCP endpoints in glowcap_net_transport_tcp.h.
   It has one I/O model: an event-driven readiness loop, armed when the
   netlayer is created, that serves many connections from one host thread.
   The netlayer hands back a single OS readiness fd
   (glowcap_iroh_netlayer_readiness_fd); register it with your poller, and
   when it signals, drain the pending records with
   glowcap_iroh_netlayer_drain_ready, claim accepts with
   glowcap_iroh_netlayer_try_accept, and move raw bytes with the
   non-blocking glowcap_iroh_conn_try_read / _try_write. You frame those
   bytes yourself, feeding a GlowcapHost session and writing its
   outbound frames back, the same shape the TCP consumer uses. No call ever
   parks on a specific connection, so releasing one never races a read.

   The one difference from TCP is addressing: there is no host:port. A
   partner is dialed by its endpoint id, the canonical lowercase-hex
   designator glowcap_iroh_netlayer_node_id prints. Whether you also need a
   direct-address hint string from glowcap_iroh_netlayer_direct_addrs
   depends on the reachability the netlayer was created with: a
   GLOWCAP_IROH_REACH_DIRECT endpoint dials by id plus hints, while a
   discovery endpoint resolves the partner by id alone. Carry both in the
   OCapN locator a peer signs (transport "iroh", the id as designator, the
   hints under "direct-addresses").

   Those same calls are the raw byte channel a byte-transparent relay
   needs for an iroh leg (ADR-0033). One leg composes
   glowcap_iroh_netlayer_new, its readiness_fd and drain_ready, the
   _start_connect / _finish_connect lifecycle, _conn_try_read /
   _conn_try_write, then _conn_release and
   glowcap_iroh_netlayer_release. There is no channel object over them,
   because the wait a channel needs is your own reactor's, and only the
   caller can hold it.

   Lifetime: release every raw connection before its netlayer.
   Threading: a connection is single-owner like a peer; serialize calls on
   one onto one thread. Run the netlayer's readiness wait (your poll on the
   fd) and drain_ready on one thread per netlayer, serialized against
   glowcap_iroh_netlayer_release. */

/* An iroh netlayer: one bound QUIC endpoint plus the sidecar runtime
   driving it. Created by glowcap_iroh_netlayer_new; released by
   glowcap_iroh_netlayer_release after every raw connection is released. */
typedef struct GlowcapIrohNetlayer GlowcapIrohNetlayer;
/* One QUIC connection carrying one OCapN session. Created by
   glowcap_iroh_netlayer_finish_connect or claimed with
   glowcap_iroh_netlayer_try_accept; released by
   glowcap_iroh_conn_release. */
typedef struct GlowcapIrohConn GlowcapIrohConn;

/* Reachability postures for glowcap_iroh_netlayer_new. The caller always
   passes one; there is no default. A glowcap peer never turns on relays
   or a discovery service as a hidden implementation detail; the host
   chooses, in the open, how the endpoint becomes reachable.
     DIRECT             relay-less, lookup-less; dial by id plus
                        explicit address hints (loopback/LAN).
     DISCOVERY          number-0 relays + DNS/pkarr discovery; a peer is
                        dialable by id alone over the internet, with
                        hole-punching and NAT traversal.
     DISCOVERY_NO_RELAY DNS/pkarr discovery without relays.
     LOCAL_DISCOVERY    in-process shared address book; resolves by id
                        alone with no relay, DNS, or hints. For tests
                        and same-process embeddings, never the internet. */
#define GLOWCAP_IROH_REACH_DIRECT 0u
#define GLOWCAP_IROH_REACH_DISCOVERY 1u
#define GLOWCAP_IROH_REACH_DISCOVERY_NO_RELAY 2u
#define GLOWCAP_IROH_REACH_LOCAL_DISCOVERY 3u
#define GLOWCAP_IROH_NODE_ID_BYTES 64u
#define GLOWCAP_IROH_MAX_DIRECT_ADDRESS_BYTES 65536u
#define GLOWCAP_IROH_READ_CHUNK_BYTES 65536u

/* The posture a Host redeems a hint-less handoff give under until the
   embedder sets one: DISCOVERY, the maximal-reach choice. The netlayer
   constructor still takes no default; this names the redeem knob's one
   starting value so every consumer initializes from the same fact. */
#define GLOWCAP_IROH_REACH_REDEEM_DEFAULT 1u

/* Readiness event bits (ADR-0019). The netlayer's loop serves many
   connections from one host thread: park on the readiness fd from
   glowcap_iroh_netlayer_readiness_fd, and when it signals, drain records
   with glowcap_iroh_netlayer_drain_ready, claim accepts with
   glowcap_iroh_netlayer_try_accept, and drive each ready connection with
   the non-blocking glowcap_iroh_conn_try_read / _try_write (raw bytes you
   frame with a GlowcapHost session, as for TCP). No call parks on a specific
   connection, so releasing one never races a read. The would-block code
   is the shared GLOWCAP_ERR_WOULD_BLOCK from glowcap_ocapn.h. */
#define GLOWCAP_IROH_EV_READABLE 1u
#define GLOWCAP_IROH_EV_WRITABLE 2u
#define GLOWCAP_IROH_EV_CLOSED 4u
#define GLOWCAP_IROH_EV_ACCEPT 8u
#define GLOWCAP_IROH_EV_CONNECT 16u

/* One readiness record from glowcap_iroh_netlayer_drain_ready. subject
   is zero for accept, the caller request id for EV_CONNECT, and otherwise
   the stable identity returned by glowcap_iroh_conn_id. */
typedef struct GlowcapIrohReadyEvent {
  uintptr_t subject;
  uint32_t events;
} GlowcapIrohReadyEvent;

/* One iroh endpoint's configuration, passed to glowcap_iroh_netlayer_new /
   _new_in. reachability is mandatory (one of GLOWCAP_IROH_REACH_*; an unknown
   value is refused). connect_timeout_ms is the per-endpoint stream-
   establishment deadline in milliseconds (the dial's connect + first-stream
   open and each accepted stream ride it), with 0 meaning glowcap's thirty seconds. Every 0 here is
   glowcap's number, never the QUIC stack's own, a distinction that matters most
   for idle_timeout_ms, where glowcap's replaces a longer one the stack would
   otherwise use.
   idle_timeout_ms bounds how long a connection survives without a packet from
   the far end, which decides how quickly a peer that was killed rather than
   closed stops counting as present: such a peer sends nothing, and UDP has no
   equivalent of the FIN a dying TCP process gets from the operating system, so
   nothing else ends the connection. 0 keeps glowcap's fifteen seconds; read a live
   session as presence and you want a shorter one of your own.
   worker_threads sizes this endpoint's runtime. 0 takes glowcap's two.
   Zero-initialize the whole struct before filling the fields you set (e.g.
   `GlowcapIrohConfig cfg = {0};`), so a field added in a later version
   defaults to 0 rather than reading stack garbage. */
typedef struct GlowcapIrohConfig {
  uint32_t reachability;
  uint64_t connect_timeout_ms;
  uint64_t idle_timeout_ms;
  uint32_t worker_threads;
} GlowcapIrohConfig;

/* Return the exact callable-surface fingerprint. Compare it with the binding-generated GLOWCAP_IROH_ARCHIVE_FINGERPRINT before any other call. */
uint64_t glowcap_iroh_archive_fingerprint(void);
/* Create an iroh netlayer (one bound endpoint) allocating through the library
   allocator. secret_seed/secret_seed_len is either a 32-byte Ed25519 secret key
   (borrowed) or empty (secret_seed_len == 0) for a fresh random key; any other
   length is GLOWCAP_ERR_INVALID_ARGUMENT. config carries the mandatory reachability
   (GLOWCAP_IROH_REACH_*; an unknown value or a NULL config is
   GLOWCAP_ERR_INVALID_ARGUMENT / GLOWCAP_ERR_NULL_POINTER) and the optional
   connect_timeout_ms (0 = glowcap's own default). Binds the endpoint and arms the
   readiness loop, so the netlayer is immediately driveable through
   glowcap_iroh_netlayer_readiness_fd; GLOWCAP_ERR_IO if the endpoint cannot bind or
   the loop cannot arm. Release with glowcap_iroh_netlayer_release after releasing
   every connection made from it.

   out_error/out_error_len optionally capture this call's diagnostic before an
   off-thread runtime regains control: omit all three diagnostic arguments, or
   provide out_error_len. It receives the full length; out_error receives at most
   error_cap - 1 bytes and is NUL-terminated when error_cap is nonzero. */
int32_t glowcap_iroh_netlayer_new(const uint8_t *secret_seed, size_t secret_seed_len, const GlowcapIrohConfig *config, GlowcapIrohNetlayer **out_netlayer, uint8_t *out_error, size_t error_cap, size_t *out_error_len);
/* As glowcap_iroh_netlayer_new, allocating the netlayer, endpoint, and every
   per-connection buffer through context.

   out_error/out_error_len optionally capture this call's diagnostic before an
   off-thread runtime regains control: omit all three diagnostic arguments, or
   provide out_error_len. It receives the full length; out_error receives at most
   error_cap - 1 bytes and is NUL-terminated when error_cap is nonzero. */
int32_t glowcap_iroh_netlayer_new_in(GlowcapContext *context, const uint8_t *secret_seed, size_t secret_seed_len, const GlowcapIrohConfig *config, GlowcapIrohNetlayer **out_netlayer, uint8_t *out_error, size_t error_cap, size_t *out_error_len);
/* Close the endpoint without releasing the handle: subsequent dials fail and the
   readiness loop winds down. Idempotent. The shutdown lever for a host whose
   readiness wait parks on another thread. */
void glowcap_iroh_netlayer_close(GlowcapIrohNetlayer *netlayer);
/* Release the caller's reference. Release raw connections first. A driver using
   this endpoint holds its own lease. NULL is a no-op.

   Final release closes the endpoint and runtime. It can block through two
   successive waits, so call it outside a reactor turn. Released connections
   first deliver their last bytes. The endpoint then waits for peers to
   acknowledge the connection closes. Each wait lasts at
   most CLOSE_DRAIN_TIMEOUT in transports/iroh/src/lib.rs, and the second only
   SILENT_CLOSE_TIMEOUT in transports/iroh/src/close.rs when no datagram has ever
   arrived. A peer that never acknowledges is not a failure, and neither is a
   connection that was lost or whose write failed, which its own calls report.
   GLOWCAP_ERR_IO means that the teardown itself failed, and the handle is consumed
   either way.

   out_error/out_error_len optionally capture this call's diagnostic before an
   off-thread runtime regains control: omit all three diagnostic arguments, or
   provide out_error_len. It receives the full length; out_error receives at most
   error_cap - 1 bytes and is NUL-terminated when error_cap is nonzero.
   Release result: negative retains ownership, zero consumes successfully, and
   positive consumes with a failure. Use glowcap_release_result_consumed and
   glowcap_release_result_code before retrying or reporting the failure. */
int32_t glowcap_iroh_netlayer_release(GlowcapIrohNetlayer *netlayer, uint8_t *out_error, size_t error_cap, size_t *out_error_len);
/* Write this endpoint's id as lowercase hex into out, and the byte count into
   out_len. cap must be at least GLOWCAP_IROH_NODE_ID_BYTES or the call is
   GLOWCAP_ERR_BUFFER_TOO_SMALL. No terminator is written. */
int32_t glowcap_iroh_netlayer_node_id(GlowcapIrohNetlayer *netlayer, uint8_t *out, size_t cap, size_t *out_len);
/* Write this endpoint's comma-separated direct socket addresses into out (the
   hint string a partner passes to glowcap_iroh_netlayer_start_connect) and the
   byte count into out_len. A null output is allowed only with cap == 0 to query
   the size. A short buffer writes the required byte count and returns
   GLOWCAP_ERR_BUFFER_TOO_SMALL. A list larger than
   GLOWCAP_IROH_MAX_DIRECT_ADDRESS_BYTES is invalid. No terminator is written. */
int32_t glowcap_iroh_netlayer_direct_addrs(GlowcapIrohNetlayer *netlayer, uint8_t *out, size_t cap, size_t *out_len);
/* Close the connection and free the handle; do not use conn afterward. A later
   readiness record may still carry its stable id; the host drops it after removing
   its own id-to-connection row. No call parks on the connection, so this free
   cannot race a read. The runtime keeps delivering the bytes try_write accepted
   after this returns. Nothing reports a partner that did not acknowledge them. */
void glowcap_iroh_conn_release(GlowcapIrohConn *conn);
/* Return this connection's stable readiness identity, unique for the netlayer's
   lifetime and never derived from the handle allocation address. Returns 0 for a
   NULL handle. */
size_t glowcap_iroh_conn_id(GlowcapIrohConn *conn);
/* Write the far end's QUIC-verified endpoint id into out as lowercase hex, and the
   byte count into out_len. Compare it with the partner's CapTP location before
   calling the durable name proved. cap must be at least GLOWCAP_IROH_NODE_ID_BYTES
   or the call is GLOWCAP_ERR_BUFFER_TOO_SMALL. No terminator is written. A missing
   proof is GLOWCAP_ERR_IO with out_len untouched, never success with a zero length. */
int32_t glowcap_iroh_conn_remote_node_id(GlowcapIrohConn *conn, uint8_t *out, size_t cap, size_t *out_len);
/* The netlayer's single read-only OS readiness fd, the borrowed read end of the
   sidecar's wakeup channel, readable whenever fresh readiness records are pending.
   Register it once with your poller (poll/epoll/kqueue, or a runtime's reactor);
   when it signals, call glowcap_iroh_netlayer_drain_ready. The fd is owned by the
   netlayer and valid until glowcap_iroh_netlayer_release. Do not close it. Dup it
   if your runtime needs its own copy. Negative only for a null handle. */
int32_t glowcap_iroh_netlayer_readiness_fd(GlowcapIrohNetlayer *netlayer);
/* Clear the fd's coalesced wake bytes, then drain pending readiness records into
   out_events (out_cap entries, caller-owned) without blocking: GLOWCAP_OK with the
   drained count (0 when none) in out_count, or a GLOWCAP_ERR_* on fault (out_count
   untouched). Call it when readiness_fd signals, then again until it drains fewer
   than out_cap records (more may be queued than one call drains), before re-parking
   on the fd. A record for a connection already released still carries only its
   stable id, so the host can discard it without dereferencing freed storage. The
   drain touches only the endpoint, never a per-connection buffer. Run it on one
   thread per netlayer, serialized against glowcap_iroh_netlayer_release. */
int32_t glowcap_iroh_netlayer_drain_ready(GlowcapIrohNetlayer *netlayer, GlowcapIrohReadyEvent *out_events, size_t out_cap, size_t *out_count);
/* Claim one accepted connection (already non-blocking) into out_conn, returning
   GLOWCAP_OK, or GLOWCAP_ERR_WOULD_BLOCK when none is pending. Drive it after
   drain_ready reports an accept record. Release with glowcap_iroh_conn_release. */
int32_t glowcap_iroh_netlayer_try_accept(GlowcapIrohNetlayer *netlayer, GlowcapIrohConn **out_conn);
/* Admit one outbound dial without blocking. request_id is nonzero and unique among
   this netlayer's live requests. Each admitted dial has one terminal result.
   EV_CONNECT readiness coalesces by id. A synchronous refusal owes no event.
   The borrowed target bytes are parsed before return. */
int32_t glowcap_iroh_netlayer_start_connect(GlowcapIrohNetlayer *netlayer, size_t request_id, const uint8_t *node_id, size_t node_id_len, const uint8_t *addr_hints, size_t addr_hints_len);
/* Check the dial after EV_CONNECT. A stale hint for a reused id returns
   GLOWCAP_ERR_WOULD_BLOCK while the current dial is pending. Wait for the next
   EV_CONNECT. GLOWCAP_OK transfers the owned connection to out_conn. A terminal
   failure returns its GLOWCAP_ERR_* classification and
   records iroh's own text for the fault (the refusing relay, the silent address,
   the QUIC close reason) in glowcap_iroh_last_error. The result can be consumed
   only once. Release a successful connection with glowcap_iroh_conn_release. */
int32_t glowcap_iroh_netlayer_finish_connect(GlowcapIrohNetlayer *netlayer, size_t request_id, GlowcapIrohConn **out_conn);
/* Cancel one admitted dial. Call finish_connect to consume its terminal result. */
int32_t glowcap_iroh_netlayer_cancel_connect(GlowcapIrohNetlayer *netlayer, size_t request_id);
/* Non-blocking read of raw inbound bytes into buf: GLOWCAP_OK with the byte count
   in out_read, GLOWCAP_ERR_WOULD_BLOCK when nothing is buffered yet,
   GLOWCAP_ERR_CLOSED on a clean end of stream, or GLOWCAP_ERR_IO on a fault
   (out_read untouched on any non-OK return). GLOWCAP_IROH_READ_CHUNK_BYTES is the
   transport-owned read-buffer cap mirrored by the bindings. Feed these bytes to a
   GlowcapHost session, the same shape the TCP path uses. */
int32_t glowcap_iroh_conn_try_read(GlowcapIrohConn *conn, uint8_t *buf, size_t len, size_t *out_read);
/* Non-blocking write of len raw bytes from buf: GLOWCAP_OK with the count written
   (possibly a prefix) in out_written, GLOWCAP_ERR_WOULD_BLOCK when the outbound
   buffer has no room (retry after the next writable record), or GLOWCAP_ERR_IO on
   a fault (out_written untouched on any non-OK return). When the transport
   observes that the partner stopped reading this stream or closed the connection,
   it drops the bytes still queued, reports one writable record, and from then on
   accepts and discards every write in full. The read side reports the end of the
   partner's stream or the closed connection. A partner that stops reading and
   keeps its own stream open stays connected: its input is still delivered, and
   every write to it is discarded. */
int32_t glowcap_iroh_conn_try_write(GlowcapIrohConn *conn, const uint8_t *buf, size_t len, size_t *out_written);
/* Fill out_provider with the iroh package. Only one owner may drain readiness.
   Use the raw calls or install the package on one driver. After a successful
   glowcap_driver_add_provider, call glowcap_iroh_netlayer_release without
   calling glowcap_iroh_netlayer_close. The driver retains the endpoint it uses.
   When its close begins with no other reference left, the close ends the
   endpoint without blocking, and a glowcap_driver_release that follows CLOSED
   does not wait for it. A
   reference you still hold keeps the endpoint open, and the netlayer's last
   release ends it and waits.
   If an equivalent provider was already installed, release frees the unused one. */
int32_t glowcap_iroh_transport_provider(GlowcapIrohNetlayer *netlayer, GlowcapTransportProvider *out_provider);
/* Read the calling thread's last iroh-transport error, the iroh sibling of
   glowcap_last_error, from libglowcap_net_transport_iroh's own per-thread slot. A
   glowcap_iroh_* call that returns GLOWCAP_ERR_IO records its concrete cause here. A NULL buffer or zero capacity queries the length. Otherwise at most capacity minus one bytes and a NUL are written. The return is the full message length, so a complete read needs a capacity of at least that length plus one. Every status-returning call clears the slot before validation; read it immediately after a failing call, and treat zero length as no additional detail. */
size_t glowcap_iroh_last_error(uint8_t *out_buf, size_t cap);
/* Clear the calling thread's iroh-transport last-error slot. */
void glowcap_iroh_clear_last_error(void);

#ifdef __cplusplus
}
#endif

#endif /* GLOWCAP_NET_TRANSPORT_IROH_H */
