/* Generated from src/c_abi/driver/mod.zig by tools/gen/header/driver.zig.
   Do not edit by hand: run `zig build gen-header-driver`.
   libglowcap_driver exports only glowcap_driver_*; compose it with
   libglowcap_host and the transport archives selected by the application. */
#ifndef GLOWCAP_DRIVER_H
#define GLOWCAP_DRIVER_H

#include <stddef.h>
#include <stdint.h>
#include "glowcap_host.h"
#include "glowcap_transport_provider.h"

#ifdef __cplusplus
extern "C" {
#endif

/* A stepping CapTP loop over one Host moved into glowcap_driver_take_host.
   The driver owns that Host after a successful move.

   One thread drives a loop at a time. A call that takes the loop claims it
   for the calling thread until glowcap_driver_detach_thread hands it on.
   Any thread may call glowcap_driver_wake while the loop is live, or
   glowcap_driver_release once every other call has returned. */
typedef struct GlowcapDriverLoop GlowcapDriverLoop;
/* GlowcapDriverOptions.abi_version. */
#define GLOWCAP_DRIVER_OPTIONS_ABI_VERSION 1
/* GlowcapDriverFailure.abi_version. */
#define GLOWCAP_DRIVER_FAILURE_ABI_VERSION 2
/* Largest handshake_ms, listener_setup_ms, or settle_ms value. */
#define GLOWCAP_DRIVER_MAX_WAIT_MS 2147483647
/* GlowcapDriverOptions wait value with no deadline. SECURITY.md asks deployments to set a finite one. */
#define GLOWCAP_DRIVER_WAIT_UNBOUNDED 0
/* Default GlowcapDriverOptions.wire_buffer_bytes. */
#define GLOWCAP_DRIVER_DEFAULT_WIRE_BUFFER_BYTES 16384
/* Default GlowcapDriverOptions.max_pending_opens. */
#define GLOWCAP_DRIVER_DEFAULT_MAX_PENDING_OPENS 256
/* Default GlowcapDriverOptions.handshake_ms. */
#define GLOWCAP_DRIVER_DEFAULT_HANDSHAKE_MS 10000
/* Default GlowcapDriverOptions.listener_setup_ms. */
#define GLOWCAP_DRIVER_DEFAULT_LISTENER_SETUP_MS 10000
/* Default GlowcapDriverOptions.settle_ms. */
#define GLOWCAP_DRIVER_DEFAULT_SETTLE_MS 10000
/* Default GlowcapDriverOptions.busy_poll_ns. */
#define GLOWCAP_DRIVER_DEFAULT_BUSY_POLL_NS 0
/* Longest GlowcapDriverOptions.busy_poll_ns the loop adopts; a longer window is refused. */
#define GLOWCAP_DRIVER_MAX_BUSY_POLL_NS 100000000
/* GlowcapDriverEvent.kind: dial or external adoption reached an open session. */
#define GLOWCAP_DRIVER_EVENT_OPENED 0
/* GlowcapDriverEvent.kind: dial or external adoption failed; failure fields carry the typed chain. */
#define GLOWCAP_DRIVER_EVENT_OPEN_FAILED 1
/* GlowcapDriverEvent.kind: listener accepted session. */
#define GLOWCAP_DRIVER_EVENT_ACCEPTED 2
/* GlowcapDriverEvent.kind: the session's physical carrier close barrier completed; failure fields carry the failure the session ended with, or GLOWCAP_OK for a clean close. A loop that failed is the failure of every session it dropped (glowcap_driver_step). */
#define GLOWCAP_DRIVER_EVENT_SESSION_CLOSED 3
/* GlowcapDriverEvent.kind: action carries a settled or failed vow. */
#define GLOWCAP_DRIVER_EVENT_COMPLETION 4
/* GlowcapDriverEvent.kind: listener construction completed. */
#define GLOWCAP_DRIVER_EVENT_LISTENER_READY 5
/* GlowcapDriverEvent.kind: listener construction or active accept infrastructure failed; the listener id is retired. */
#define GLOWCAP_DRIVER_EVENT_LISTENER_FAILED 6
/* glowcap_driver_adopt_external role: use the dialed Host/session half. */
#define GLOWCAP_DRIVER_ADOPT_DIALED 0
/* glowcap_driver_adopt_external role: use the accepted Host/session half. */
#define GLOWCAP_DRIVER_ADOPT_ACCEPTED 1

typedef struct GlowcapDriverOptions {
    /* GLOWCAP_DRIVER_OPTIONS_ABI_VERSION. */
    uint32_t abi_version;
    /* sizeof(GlowcapDriverOptions). */
    size_t struct_size;
    /* Retained bytes per stream direction, or per multiplexed read staging buffer. */
    size_t wire_buffer_bytes;
    /* Maximum transport connects and CapTP handshakes admitted at once. */
    size_t max_pending_opens;
    /* Handshake progress budget in milliseconds; zero waits without a bound. */
    uint32_t handshake_ms;
    /* Listener-construction progress budget in milliseconds; zero waits without a bound. */
    uint32_t listener_setup_ms;
    /* Application-answer progress budget in milliseconds; zero waits without a bound. */
    uint32_t settle_ms;
    /* Nanoseconds the runtime spins reaping its transports before it parks. Zero parks at once. A spinning runtime holds its CPU for the window. */
    uint64_t busy_poll_ns;
} GlowcapDriverOptions;

typedef struct GlowcapDriverFailure {
    /* GLOWCAP_DRIVER_FAILURE_ABI_VERSION. */
    uint32_t abi_version;
    /* sizeof(GlowcapDriverFailure). */
    size_t struct_size;
    /* Stable GLOWCAP_ERR_* primary result; GLOWCAP_OK on success. */
    int32_t primary_result;
    /* Stable GLOWCAP_ERR_* first consequence; GLOWCAP_OK when absent. */
    int32_t secondary_result;
    /* Total observed consequences. */
    uint32_t secondary_count;
    /* GLOWCAP_CARRIER_PHASE_* or NONE. */
    uint32_t carrier_phase;
    /* GLOWCAP_CARRIER_DETAIL_* presence bits. */
    uint32_t carrier_detail_flags;
    /* Neutral certificate-verification flags; zero when unavailable. */
    uint32_t carrier_verification_flags;
    /* Peer TLS alert byte when its presence bit is set. */
    uint32_t carrier_peer_alert;
    /* Private engine failure code when its presence bit is set. */
    int32_t carrier_engine_code;
    /* Borrowed process-lifetime primary failure name. */
    const uint8_t *primary_name;
    size_t primary_name_len;
    /* Borrowed process-lifetime first consequence name. */
    const uint8_t *secondary_name;
    size_t secondary_name_len;
} GlowcapDriverFailure;

typedef struct GlowcapDriverEvent {
    /* GLOWCAP_DRIVER_EVENT_*. */
    uint32_t kind;
    /* Stable GLOWCAP_ERR_* primary result for failure events; GLOWCAP_OK otherwise. */
    int32_t primary_result;
    /* Stable GLOWCAP_ERR_* first consequence, or GLOWCAP_OK. */
    int32_t secondary_result;
    /* Total observed consequences. */
    uint32_t secondary_count;
    /* GLOWCAP_CARRIER_PHASE_* or NONE. */
    uint32_t carrier_phase;
    /* GLOWCAP_CARRIER_DETAIL_* presence bits. */
    uint32_t carrier_detail_flags;
    /* Neutral certificate-verification flags; zero when unavailable. */
    uint32_t carrier_verification_flags;
    /* Peer TLS alert byte when its presence bit is set. */
    uint32_t carrier_peer_alert;
    /* Private engine failure code when its presence bit is set. */
    int32_t carrier_engine_code;
    /* OPENED or OPEN_FAILED operation id. */
    uint64_t operation_id;
    /* Listener identity for listener events and ACCEPTED. */
    uint64_t listener_id;
    /* OPENED, ACCEPTED, or SESSION_CLOSED session. */
    GlowcapHostSession *session;
    /* COMPLETION action. */
    GlowcapHostAction action;
    /* Borrowed primary failure name. */
    const uint8_t *primary_name;
    size_t primary_name_len;
    /* Borrowed first consequence name. */
    const uint8_t *secondary_name;
    size_t secondary_name_len;
} GlowcapDriverEvent;

/* Read the exact reflected callable and layout identity of this driver archive. */
uint64_t glowcap_driver_archive_fingerprint(void);
/* Move a quiescent Host created by glowcap_host_new_in into a transport loop.
   Keep its Context alive until glowcap_driver_release consumes the loop. Passing
   a Host created by glowcap_host_new returns GLOWCAP_ERR_INVALID_ARGUMENT. Failure
   preserves Host ownership and leaves out_loop untouched. Release live sessions
   and borrowed actions, and report outstanding dial or cancellation results
   before transfer. A transfer is refused inside a glowcap_host_pump_drain hook.
   Success transfers
   transport execution, action draining, session release, and terminal Host release
   to the loop. Add provider packages before dialing or listening. Use a recognized
   options layout with positive buffer and admission limits. A zero wait budget
   selects an unbounded wait. */
int32_t glowcap_driver_take_host(GlowcapHost *host, const GlowcapDriverOptions *options, GlowcapDriverLoop **out_loop);
/* Seal admission, stop listeners, and begin or escalate one terminal close
   barrier without blocking. CANCEL interrupts admitted opens and closes sessions.
   FINISH drives admitted opens, vows, and deferred answers under the explicit
   finite or unbounded grace choice. Continue glowcap_driver_step and drain events
   until glowcap_driver_lifecycle_state reports GLOWCAP_LIFECYCLE_CLOSED. This
   closes without releasing the loop handle. */
int32_t glowcap_driver_close(GlowcapDriverLoop *loop, const GlowcapCloseOptions *options);
/* Stop listener admission and retire the loop after every application-owned
   session handle releases. Existing sessions remain active; the final release
   begins cancel close. Continue stepping until lifecycle state reports CLOSED. */
int32_t glowcap_driver_retire(GlowcapDriverLoop *loop);
/* Write the current GLOWCAP_LIFECYCLE_* state. CLOSED is withheld until the runtime
   has retired its execution state and queued events have been drained. After finite
   grace expiry, teardown escalates to CANCEL and this returns GLOWCAP_ERR_TIMEOUT
   together with CLOSED. A provider's shutdown runs after the grace, within the
   provider's own bound, and CLOSED waits for it. */
int32_t glowcap_driver_lifecycle_state(GlowcapDriverLoop *loop, uint32_t *out_state);
/* The longest a nonblocking embedder may park on the readiness descriptor before
   calling glowcap_driver_step again with a zero timeout: milliseconds until the
   nearest pending-work deadline, clamped at zero, or -1 when no finite deadline is
   pending and readiness alone advances the loop. The value drops straight into a
   wait primitive's timeout argument. */
int32_t glowcap_driver_step_wait_ms(GlowcapDriverLoop *loop, int32_t *out_wait_ms);
/* Release listeners, wires, events, provider adapters, and the moved Host.
   Release joins whatever a provider still runs and can block for that
   provider's bound. A provider whose shutdown finished, which a close that
   reached GLOWCAP_LIFECYCLE_CLOSED waits for, is not waited for again. A loop that
   failed asks no provider to shut down, so its release waits.
   out_failure must identify the current version/layout before the call. NULL loop is
   a no-op. Invalid output, reentry, or live storage attachments refuse before
   consumption. Because release is terminal, any thread may call it once every
   other call on the loop has returned, as a finalizer does after the driving
   thread has exited. Teardown callbacks run on the releasing thread. Each provider is
   released after the Host's destructors, so a destructor may still call a provider
   the driver holds. If a
   callback requires a specific thread, release the loop there. No other verb
   gains cross-thread permission. Once teardown begins, the result consumes the handle and
   out_failure carries the causes teardown observed, in order. The primary is the
   earliest, including one latched before release, and keeps its carrier phase and
   detail. secondary_result and secondary_name name the next cause, which may come
   from the same provider report. secondary_count totals every later cause and
   saturates. Later causes carry no carrier fields.
   Release result: negative retains ownership, zero consumes successfully, and
   positive consumes with a failure. Use glowcap_release_result_consumed and
   glowcap_release_result_code before retrying or reporting the failure. */
int32_t glowcap_driver_release(GlowcapDriverLoop *loop, GlowcapDriverFailure *out_failure);
/* Install one validated provider package. out_failure must identify the current
   version/layout and receives the exact primary and rollback chain. The driver
   acquires its lease through provider.retain, copies profiles and tables,
   and calls provider.release after every listener, connection, and callback retires.
   A profile that an installed package serves under an equal configuration stays
   with that package, and only the unserved profiles are installed. Any other
   overlap is refused and installs nothing. The added profiles run on
   residents the package brings, so each readiness descriptor must be one no
   installed resident uses.
   provider.retain runs inside the driver, so a driver verb it calls is refused as
   reentry with GLOWCAP_ERR_INVALID_ARGUMENT. */
int32_t glowcap_driver_add_provider(GlowcapDriverLoop *loop, const GlowcapTransportProvider *provider, GlowcapDriverFailure *out_failure);
/* Report whether one installed provider owns the transport symbol. */
int32_t glowcap_driver_has_transport(GlowcapDriverLoop *loop, const uint8_t *transport, size_t transport_len, uint8_t *out_present);
/* Begin a non-blocking dial from one borrowed locator view. Null options inherit
   provider defaults; a payload is interpreted only by the selected provider.
   Pre-admission failures return directly and mint no operation id. After admission,
   transport completion and the CapTP handshake advance through step; OPENED or
   OPEN_FAILED carries the returned operation id. A transient transport fault
   parks the dial for GLOWCAP_DISCOVERY_DIAL_RETRY_MS and dials again, up to
   GLOWCAP_DISCOVERY_DIAL_MAX_ATTEMPTS attempts within the handshake deadline;
   OPEN_FAILED carries a permanent fault or the exhausted budget. */
int32_t glowcap_driver_dial(GlowcapDriverLoop *loop, const GlowcapLocatorView *locator, const GlowcapTransportOperationOptions *options, uint64_t *out_operation_id);
/* Adopt one externally established connection. Only the registered provider
   interprets subject. The role selects the Host/session half. A direct failure
   leaves the provider untouched and issues no operation id. Once the driver
   calls claim_external, OPENED or OPEN_FAILED carries the returned id, even
   if the provider refuses the claim or the driver cannot use the connection. */
int32_t glowcap_driver_adopt_external(GlowcapDriverLoop *loop, const uint8_t *transport, size_t transport_len, uint64_t subject, uint32_t role, uint64_t *out_operation_id);
/* Begin listener construction through a registered provider. Null options inherit
   provider defaults; a payload is interpreted only by the selected provider.
   LISTENER_READY or LISTENER_FAILED carries the returned Context-unique listener id;
   ACCEPTED uses the same id. */
int32_t glowcap_driver_listen(GlowcapDriverLoop *loop, const uint8_t *transport, size_t transport_len, const uint8_t *designator, size_t designator_len, const GlowcapTransportOperationOptions *options, uint64_t *out_listener);
/* Borrow the active listener's complete locator view until it is advertised
   again, closed, or its loop is stepped or released. A step retires a listener
   whose provider failed. Clone through libglowcap_ocapn to retain it. */
int32_t glowcap_driver_listener_locator(GlowcapDriverLoop *loop, uint64_t listener, GlowcapLocatorView *out_locator);
/* Query or copy opaque transport-owned state sufficient to restore this listener's local address. A null/zero output queries the exact size; a short buffer is untouched. Treat returned bytes as sensitive provider vocabulary, never as locator data. */
int32_t glowcap_driver_listener_restoration_state(GlowcapDriverLoop *loop, uint64_t listener, uint8_t *out, size_t cap, size_t *out_len);
/* Replace an active listener's complete advertised locator from a borrowed
   view while preserving its transport and identity posture. The loop clones the
   value before returning. */
int32_t glowcap_driver_listener_advertise(GlowcapDriverLoop *loop, uint64_t listener, const GlowcapLocatorView *locator);
/* Select this listener locator as the Host's acceptable location. A connection
   that arrives while the Host has no selected location is closed. */
int32_t glowcap_driver_listener_select(GlowcapDriverLoop *loop, uint64_t listener);
/* Stop one listener and remove its advertised locator without releasing the
   loop or accepted session handles. GLOWCAP_ERR_WOULD_BLOCK means stop is committed
   but still pending: keep stepping, then retry after successful retirement or
   consume LISTENER_FAILED for the exact asynchronous chain. out_failure must
   identify the current version/layout and receives a synchronous stop/cancellation
   chain. */
int32_t glowcap_driver_listener_close(GlowcapDriverLoop *loop, uint64_t listener, GlowcapDriverFailure *out_failure);
/* Return the loop-owned descriptor on which the embedder parks. */
int32_t glowcap_driver_readiness_fd(GlowcapDriverLoop *loop, int32_t *out_fd);
/* Advance listeners, in-flight opens, wires, Host actions, and handshakes.
   GLOWCAP_OK means immediate work was observed or an event remains queued;
   GLOWCAP_ERR_WOULD_BLOCK means the loop is drained after the requested wait.
   Edge-triggered embedders call until WOULD_BLOCK before clearing readiness,
   or stop early and post glowcap_driver_wake first.
   Drain events after every call that returns GLOWCAP_OK. After admission, any
   other result is terminal. Later steps and consuming release preserve its cause.

   A loop that failed ends no session by itself, and each still answers for the work
   it drops. Call glowcap_driver_close or glowcap_driver_session_close with CANCEL,
   and keep calling step and draining events: step repeats the failure while it
   advances the close. Each session gets its SESSION_CLOSED, whose failure fields
   carry the loop's failure, or its own when it had one, with the loop's behind it.
   A session or loop released before that drops the event.

   A null handle, wrong thread, or reentrant call is refused before admission. */
int32_t glowcap_driver_step(GlowcapDriverLoop *loop, int32_t timeout_ms);
/* End the current thread's exclusive claim at a quiescent handoff boundary. */
int32_t glowcap_driver_detach_thread(GlowcapDriverLoop *loop);
/* Wake a parked loop from any thread. The caller keeps the loop alive until each
   wake returns and synchronizes every waking thread before release. A refusal
   during release teardown neither extends the handle's lifetime nor makes
   concurrent final destruction safe. */
int32_t glowcap_driver_wake(GlowcapDriverLoop *loop);
/* Pop one event, or GLOWCAP_ERR_WOULD_BLOCK. Borrowed views last until the
   next pop. A COMPLETION that allocator pressure keeps from being handed out
   stays queued: the call returns GLOWCAP_ERR_INTERNAL, or
   GLOWCAP_ERR_WOULD_BLOCK when this drain already handed out an event. */
int32_t glowcap_driver_next_event(GlowcapDriverLoop *loop, GlowcapDriverEvent *out);
/* Resolve a live remote capability's exporter session and ensure the loop's one
   application-owned handle claims it before returning. A local, stale, foreign-Host,
   or closed-session capability writes NULL. Repeated calls return the same handle.
   Callback-safe: claiming performs no I/O or callback dispatch. */
int32_t glowcap_driver_claim_reference_exporter(GlowcapDriverLoop *loop, const GlowcapReference *reference, GlowcapHostSession **out_session);
/* Claim the loop's single application handle for a borrowed exporter session.
   The pointer must still be live and belong to this loop. Repeated claims are
   idempotent. Callback-safe: claiming performs no I/O or callback dispatch.
   Release a claimed handle only once, through glowcap_driver_session_release. */
int32_t glowcap_driver_claim_exporter_session(GlowcapDriverLoop *loop, GlowcapHostSession *session);
/* Seal one loop-owned session's application admission and begin or escalate its
   nonblocking close barrier. Continue stepping until
   glowcap_driver_session_lifecycle_state reports GLOWCAP_LIFECYCLE_CLOSED. This
   closes without releasing the session handle. */
int32_t glowcap_driver_session_close(GlowcapDriverLoop *loop, GlowcapHostSession *session, const GlowcapCloseOptions *options);
/* Write one loop-owned session's GLOWCAP_LIFECYCLE_* phase. CLOSED means the
   transport is closed while the handle remains valid for explicit release. A finite
   finish grace expiry returns GLOWCAP_ERR_TIMEOUT together with CLOSED. */
int32_t glowcap_driver_session_lifecycle_state(GlowcapDriverLoop *loop, GlowcapHostSession *session, uint32_t *out_state);
/* Begin delivering this session's inbound application frames: the embedder has
   finished its post-open setup (publishes, spawns), so a partner's pipelined
   first frames can no longer outrun the objects they name. A session surfaced
   by an OPENED or ACCEPTED event holds its inbound until this call; handshake
   frames were never held, and early bytes wait unread and replay in order now.
   Replaying resident bytes may invoke GlowcapHostBehavior synchronously before
   this call returns. A behavior finds its Host as glowcap_host_next_action
   describes, never from this call. Idempotent. */
int32_t glowcap_driver_session_serve(GlowcapDriverLoop *loop, GlowcapHostSession *session);
/* Release one loop-owned session and its wire.
   Release result: negative retains ownership, zero consumes successfully, and
   positive consumes with a failure. Use glowcap_release_result_consumed and
   glowcap_release_result_code before retrying or reporting the failure. */
int32_t glowcap_driver_session_release(GlowcapDriverLoop *loop, GlowcapHostSession *session);
/* Read this archive's thread-local error message. A NULL buffer or zero capacity queries the length. Otherwise at most capacity minus one bytes and a NUL are written. The return is the full message length, so a complete read needs a capacity of at least that length plus one. Every status-returning call clears the slot before validation; read it immediately after a failing call, and treat zero length as no additional detail. */
size_t glowcap_driver_last_error(uint8_t *out_buf, size_t cap);
/* Copy the preceding driver operation's typed local cause without clearing it. A null output is a no-op. Zero fields mean no named cause. Like the message, the cause is per-thread and belongs to the last glowcap_driver_* call on this thread: a failing call that names a cause sets it, and the next driver call clears it on entry, so read it straight after the failure. A dial of a transport with no registered provider sets the local transport-unavailable cause. Diagnostic text never establishes provenance. */
void glowcap_driver_last_error_cause(GlowcapBreakCause *out_cause);
/* Clear this archive's thread-local error message. */
void glowcap_driver_clear_last_error(void);

#ifdef __cplusplus
}
#endif

#endif /* GLOWCAP_DRIVER_H */
