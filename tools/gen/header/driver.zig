//! Generates `include/glowcap_driver.h` from the driver C ABI.

const std = @import("std");
const cd = @import("c_abi_driver");
const ch = @import("c_abi_host");
const cp = @import("c_abi_shared");
const header_emit = @import("header_emit.zig");
const host_omissions = @import("host_omissions.zig");

const Output = @import("output").Output;
pub const outputs = [_]Output{
    .{ .path = "include/glowcap_driver.h", .generate = generate },
};
pub const step_name = "gen-header-driver";

const emitted_fn_names = [_][]const u8{
    "glowcap_driver_archive_fingerprint",
    "glowcap_driver_take_host",
    "glowcap_driver_close",
    "glowcap_driver_retire",
    "glowcap_driver_lifecycle_state",
    "glowcap_driver_step_wait_ms",
    "glowcap_driver_release",
    "glowcap_driver_add_provider",
    "glowcap_driver_has_transport",
    "glowcap_driver_dial",
    "glowcap_driver_adopt_external",
    "glowcap_driver_listen",
    "glowcap_driver_listener_locator",
    "glowcap_driver_listener_restoration_state",
    "glowcap_driver_listener_advertise",
    "glowcap_driver_listener_select",
    "glowcap_driver_listener_close",
    "glowcap_driver_readiness_fd",
    "glowcap_driver_step",
    "glowcap_driver_detach_thread",
    "glowcap_driver_wake",
    "glowcap_driver_next_event",
    "glowcap_driver_claim_reference_exporter",
    "glowcap_driver_claim_exporter_session",
    "glowcap_driver_session_close",
    "glowcap_driver_session_lifecycle_state",
    "glowcap_driver_session_serve",
    "glowcap_driver_session_release",
    "glowcap_driver_last_error",
    "glowcap_driver_last_error_cause",
    "glowcap_driver_clear_last_error",
};

const Spec = struct {
    pub const c = cd;
    pub const emitted_fns: []const []const u8 = &emitted_fn_names;
    pub const const_docs = [_]struct { name: []const u8, doc: []const u8 }{
        .{ .name = "GLOWCAP_DRIVER_OPTIONS_ABI_VERSION", .doc = "GlowcapDriverOptions.abi_version." },
        .{ .name = "GLOWCAP_DRIVER_FAILURE_ABI_VERSION", .doc = "GlowcapDriverFailure.abi_version." },
        .{ .name = "GLOWCAP_DRIVER_MAX_WAIT_MS", .doc = "Largest handshake_ms, listener_setup_ms, or settle_ms value." },
        .{ .name = "GLOWCAP_DRIVER_WAIT_UNBOUNDED", .doc = "GlowcapDriverOptions wait value with no deadline. SECURITY.md asks deployments to set a finite one." },
        .{ .name = "GLOWCAP_DRIVER_DEFAULT_WIRE_BUFFER_BYTES", .doc = "Default GlowcapDriverOptions.wire_buffer_bytes." },
        .{ .name = "GLOWCAP_DRIVER_DEFAULT_MAX_PENDING_OPENS", .doc = "Default GlowcapDriverOptions.max_pending_opens." },
        .{ .name = "GLOWCAP_DRIVER_DEFAULT_HANDSHAKE_MS", .doc = "Default GlowcapDriverOptions.handshake_ms." },
        .{ .name = "GLOWCAP_DRIVER_DEFAULT_LISTENER_SETUP_MS", .doc = "Default GlowcapDriverOptions.listener_setup_ms." },
        .{ .name = "GLOWCAP_DRIVER_DEFAULT_SETTLE_MS", .doc = "Default GlowcapDriverOptions.settle_ms." },
        .{ .name = "GLOWCAP_DRIVER_DEFAULT_BUSY_POLL_NS", .doc = "Default GlowcapDriverOptions.busy_poll_ns." },
        .{ .name = "GLOWCAP_DRIVER_MAX_BUSY_POLL_NS", .doc = "Longest GlowcapDriverOptions.busy_poll_ns the loop adopts; a longer window is refused." },
        .{ .name = "GLOWCAP_DRIVER_EVENT_OPENED", .doc = "GlowcapDriverEvent.kind: dial or external adoption reached an open session." },
        .{ .name = "GLOWCAP_DRIVER_EVENT_OPEN_FAILED", .doc = "GlowcapDriverEvent.kind: dial or external adoption failed; failure fields carry the typed chain." },
        .{ .name = "GLOWCAP_DRIVER_EVENT_ACCEPTED", .doc = "GlowcapDriverEvent.kind: listener accepted session." },
        .{ .name = "GLOWCAP_DRIVER_EVENT_SESSION_CLOSED", .doc = "GlowcapDriverEvent.kind: the session's physical carrier close barrier completed; failure fields carry the failure the session ended with, or GLOWCAP_OK for a clean close. A loop that failed is the failure of every session it dropped (glowcap_driver_step)." },
        .{ .name = "GLOWCAP_DRIVER_EVENT_COMPLETION", .doc = "GlowcapDriverEvent.kind: action carries a settled or failed vow." },
        .{ .name = "GLOWCAP_DRIVER_EVENT_LISTENER_READY", .doc = "GlowcapDriverEvent.kind: listener construction completed." },
        .{ .name = "GLOWCAP_DRIVER_EVENT_LISTENER_FAILED", .doc = "GlowcapDriverEvent.kind: listener construction or active accept infrastructure failed; the listener id is retired." },
        .{ .name = "GLOWCAP_DRIVER_ADOPT_DIALED", .doc = "glowcap_driver_adopt_external role: use the dialed Host/session half." },
        .{ .name = "GLOWCAP_DRIVER_ADOPT_ACCEPTED", .doc = "glowcap_driver_adopt_external role: use the accepted Host/session half." },
    };
    pub fn special(comptime T: type) ?[]const u8 {
        _ = T;
        return null;
    }
};

const E = header_emit.Emit(Spec);

const emitted_consts = [_][]const u8{
    "GLOWCAP_DRIVER_OPTIONS_ABI_VERSION",
    "GLOWCAP_DRIVER_FAILURE_ABI_VERSION",
    "GLOWCAP_DRIVER_MAX_WAIT_MS",
    "GLOWCAP_DRIVER_WAIT_UNBOUNDED",
    "GLOWCAP_DRIVER_DEFAULT_WIRE_BUFFER_BYTES",
    "GLOWCAP_DRIVER_DEFAULT_MAX_PENDING_OPENS",
    "GLOWCAP_DRIVER_DEFAULT_HANDSHAKE_MS",
    "GLOWCAP_DRIVER_DEFAULT_LISTENER_SETUP_MS",
    "GLOWCAP_DRIVER_DEFAULT_SETTLE_MS",
    "GLOWCAP_DRIVER_DEFAULT_BUSY_POLL_NS",
    "GLOWCAP_DRIVER_MAX_BUSY_POLL_NS",
    "GLOWCAP_DRIVER_EVENT_OPENED",
    "GLOWCAP_DRIVER_EVENT_OPEN_FAILED",
    "GLOWCAP_DRIVER_EVENT_ACCEPTED",
    "GLOWCAP_DRIVER_EVENT_SESSION_CLOSED",
    "GLOWCAP_DRIVER_EVENT_COMPLETION",
    "GLOWCAP_DRIVER_EVENT_LISTENER_READY",
    "GLOWCAP_DRIVER_EVENT_LISTENER_FAILED",
    "GLOWCAP_DRIVER_ADOPT_DIALED",
    "GLOWCAP_DRIVER_ADOPT_ACCEPTED",
};

const omitted_consts = [_]header_emit.ConstOmission{
    header_emit.fingerprintOmission("GLOWCAP_DRIVER_ARCHIVE_FINGERPRINT", "glowcap_driver_archive_fingerprint"),
};

// The constants the archive re-exports belong to the headers this one
// includes: `#include "glowcap_host.h"` and `#include "glowcap_transport_provider.h"`
// below, and glowcap_locator.h through the provider header. A re-export must
// carry its owner's value.
const covered_consts = .{
    header_emit.ConstOwner{ .by = "glowcap_host.h", .module = ch, .omits = &host_omissions.omitted },
    header_emit.ConstOwner{ .by = "glowcap_transport_provider.h", .module = cp.transport_provider, .omits = &.{} },
    header_emit.ConstOwner{ .by = "glowcap_transport_provider.h", .module = cp.multiplexed_transport, .omits = &.{} },
    header_emit.ConstOwner{ .by = "glowcap_locator.h", .module = cp.locator, .omits = &.{} },
};

comptime {
    E.guardFns("c_abi_driver", "glowcap_driver_");
    E.guardConsts("glowcap_driver.h", "add it to `emitted_consts` in tools/gen/header/driver.zig, or a row to `omitted_consts` there with a reason", &emitted_consts, &omitted_consts, covered_consts);
    std.debug.assert(cd.GLOWCAP_DRIVER_EVENT_OPENED == 0);
    std.debug.assert(cd.GLOWCAP_DRIVER_EVENT_OPEN_FAILED == 1);
    std.debug.assert(cd.GLOWCAP_DRIVER_EVENT_ACCEPTED == 2);
    std.debug.assert(cd.GLOWCAP_DRIVER_EVENT_SESSION_CLOSED == 3);
    std.debug.assert(cd.GLOWCAP_DRIVER_EVENT_COMPLETION == 4);
    std.debug.assert(cd.GLOWCAP_DRIVER_EVENT_LISTENER_READY == 5);
    std.debug.assert(cd.GLOWCAP_DRIVER_EVENT_LISTENER_FAILED == 6);
    std.debug.assert(cd.GLOWCAP_DRIVER_ADOPT_DIALED == 0);
    std.debug.assert(cd.GLOWCAP_DRIVER_ADOPT_ACCEPTED == 1);
    std.debug.assert(cd.GLOWCAP_DRIVER_WAIT_UNBOUNDED == 0);
    std.debug.assert(cd.GLOWCAP_CLOSE_GRACE_UNSPECIFIED == 0);
    std.debug.assert(cd.GLOWCAP_CLOSE_GRACE_FINITE == 1);
    std.debug.assert(cd.GLOWCAP_CLOSE_GRACE_UNBOUNDED == 2);
}

fn generate(gpa: std.mem.Allocator) ![]u8 {
    var b: header_emit.Buf = .empty;
    errdefer b.deinit(gpa);
    try b.appendSlice(gpa,
        \\/* Generated from src/c_abi/driver/mod.zig by tools/gen/header/driver.zig.
        \\   Do not edit by hand: run `zig build gen-header-driver`.
        \\   libglowcap_driver exports only glowcap_driver_*; compose it with
        \\   libglowcap_host and the transport archives selected by the application. */
        \\#ifndef GLOWCAP_DRIVER_H
        \\#define GLOWCAP_DRIVER_H
        \\
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\#include "glowcap_host.h"
        \\#include "glowcap_transport_provider.h"
        \\
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\
        \\/* A stepping CapTP loop over one Host moved into glowcap_driver_take_host.
        \\   The driver owns that Host after a successful move.
        \\
        \\   One thread drives a loop at a time. A call that takes the loop claims it
        \\   for the calling thread until glowcap_driver_detach_thread hands it on.
        \\   Any thread may call glowcap_driver_wake while the loop is live, or
        \\   glowcap_driver_release once every other call has returned. */
        \\typedef struct GlowcapDriverLoop GlowcapDriverLoop;
        \\
    );
    try E.emitConsts(&b, gpa, &emitted_consts);
    try b.appendSlice(gpa, "\n");
    try E.emitStruct(&b, gpa, cd.GlowcapDriverOptions, "GlowcapDriverOptions", &.{
        "GLOWCAP_DRIVER_OPTIONS_ABI_VERSION.",
        "sizeof(GlowcapDriverOptions).",
        "Retained bytes per stream direction, or per multiplexed read staging buffer.",
        "Maximum transport connects and CapTP handshakes admitted at once.",
        "Handshake progress budget in milliseconds; zero waits without a bound.",
        "Listener-construction progress budget in milliseconds; zero waits without a bound.",
        "Application-answer progress budget in milliseconds; zero waits without a bound.",
        "Nanoseconds the runtime spins reaping its transports before it parks. Zero parks at once. A spinning runtime holds its CPU for the window.",
    });
    try b.appendSlice(gpa, "\n");
    try E.emitStruct(&b, gpa, cd.GlowcapDriverFailure, "GlowcapDriverFailure", &.{
        "GLOWCAP_DRIVER_FAILURE_ABI_VERSION.",
        "sizeof(GlowcapDriverFailure).",
        "Stable GLOWCAP_ERR_* primary result; GLOWCAP_OK on success.",
        "Stable GLOWCAP_ERR_* first consequence; GLOWCAP_OK when absent.",
        "Total observed consequences.",
        "GLOWCAP_CARRIER_PHASE_* or NONE.",
        "GLOWCAP_CARRIER_DETAIL_* presence bits.",
        "Neutral certificate-verification flags; zero when unavailable.",
        "Peer TLS alert byte when its presence bit is set.",
        "Private engine failure code when its presence bit is set.",
        "Borrowed process-lifetime primary failure name.",
        "",
        "Borrowed process-lifetime first consequence name.",
        "",
    });
    try b.appendSlice(gpa, "\n");
    try E.emitStruct(&b, gpa, cd.GlowcapDriverEvent, "GlowcapDriverEvent", &.{
        "GLOWCAP_DRIVER_EVENT_*.",
        "Stable GLOWCAP_ERR_* primary result for failure events; GLOWCAP_OK otherwise.",
        "Stable GLOWCAP_ERR_* first consequence, or GLOWCAP_OK.",
        "Total observed consequences.",
        "GLOWCAP_CARRIER_PHASE_* or NONE.",
        "GLOWCAP_CARRIER_DETAIL_* presence bits.",
        "Neutral certificate-verification flags; zero when unavailable.",
        "Peer TLS alert byte when its presence bit is set.",
        "Private engine failure code when its presence bit is set.",
        "OPENED or OPEN_FAILED operation id.",
        "Listener identity for listener events and ACCEPTED.",
        "OPENED, ACCEPTED, or SESSION_CLOSED session.",
        "COMPLETION action.",
        "Borrowed primary failure name.",
        "",
        "Borrowed first consequence name.",
        "",
    });
    try b.appendSlice(gpa, "\n");

    try E.emitFn(&b, gpa, "glowcap_driver_archive_fingerprint", &.{}, "Read the exact reflected callable and layout identity of this driver archive.");
    try E.emitFn(&b, gpa, "glowcap_driver_take_host", &.{ "host", "options", "out_loop" }, "Move a quiescent Host created by glowcap_host_new_in into a transport loop.\nKeep its Context alive until glowcap_driver_release consumes the loop. Passing\na Host created by glowcap_host_new returns GLOWCAP_ERR_INVALID_ARGUMENT. Failure\npreserves Host ownership and leaves out_loop untouched. Release live sessions\nand borrowed actions, and report outstanding dial or cancellation results\nbefore transfer. A transfer is refused inside a glowcap_host_pump_drain hook.\nSuccess transfers\ntransport execution, action draining, session release, and terminal Host release\nto the loop. Add provider packages before dialing or listening. Use a recognized\noptions layout with positive buffer and admission limits. A zero wait budget\nselects an unbounded wait.");
    try E.emitFn(&b, gpa, "glowcap_driver_close", &.{ "loop", "options" }, "Seal admission, stop listeners, and begin or escalate one terminal close\nbarrier without blocking. CANCEL interrupts admitted opens and closes sessions.\nFINISH drives admitted opens, vows, and deferred answers under the explicit\nfinite or unbounded grace choice. Continue glowcap_driver_step and drain events\nuntil glowcap_driver_lifecycle_state reports GLOWCAP_LIFECYCLE_CLOSED. This\ncloses without releasing the loop handle.");
    try E.emitFn(&b, gpa, "glowcap_driver_retire", &.{"loop"}, "Stop listener admission and retire the loop after every application-owned\nsession handle releases. Existing sessions remain active; the final release\nbegins cancel close. Continue stepping until lifecycle state reports CLOSED.");
    try E.emitFn(&b, gpa, "glowcap_driver_lifecycle_state", &.{ "loop", "out_state" }, "Write the current GLOWCAP_LIFECYCLE_* state. CLOSED is withheld until the runtime\nhas retired its execution state and queued events have been drained. After finite\ngrace expiry, teardown escalates to CANCEL and this returns GLOWCAP_ERR_TIMEOUT\ntogether with CLOSED. A provider's shutdown runs after the grace, within the\nprovider's own bound, and CLOSED waits for it.");
    try E.emitFn(&b, gpa, "glowcap_driver_step_wait_ms", &.{ "loop", "out_wait_ms" }, "The longest a nonblocking embedder may park on the readiness descriptor before\ncalling glowcap_driver_step again with a zero timeout: milliseconds until the\nnearest pending-work deadline, clamped at zero, or -1 when no finite deadline is\npending and readiness alone advances the loop. The value drops straight into a\nwait primitive's timeout argument.");
    try E.emitFn(&b, gpa, "glowcap_driver_release", &.{ "loop", "out_failure" }, "Release listeners, wires, events, provider adapters, and the moved Host.\nRelease joins whatever a provider still runs and can block for that\nprovider's bound. A provider whose shutdown finished, which a close that\nreached GLOWCAP_LIFECYCLE_CLOSED waits for, is not waited for again. A loop that\nfailed asks no provider to shut down, so its release waits.\nout_failure must identify the current version/layout before the call. NULL loop is\na no-op. Invalid output, reentry, or live storage attachments refuse before\nconsumption. Because release is terminal, any thread may call it once every\nother call on the loop has returned, as a finalizer does after the driving\nthread has exited. Teardown callbacks run on the releasing thread. Each provider is\nreleased after the Host's destructors, so a destructor may still call a provider\nthe driver holds. If a\ncallback requires a specific thread, release the loop there. No other verb\ngains cross-thread permission. Once teardown begins, the result consumes the handle and\nout_failure carries the causes teardown observed, in order. The primary is the\nearliest, including one latched before release, and keeps its carrier phase and\ndetail. secondary_result and secondary_name name the next cause, which may come\nfrom the same provider report. secondary_count totals every later cause and\nsaturates. Later causes carry no carrier fields.");
    try E.emitFn(&b, gpa, "glowcap_driver_add_provider", &.{ "loop", "provider", "out_failure" }, "Install one validated provider package. out_failure must identify the current\nversion/layout and receives the exact primary and rollback chain. The driver\nacquires its lease through provider.retain, copies profiles and tables,\nand calls provider.release after every listener, connection, and callback retires.\nA profile that an installed package serves under an equal configuration stays\nwith that package, and only the unserved profiles are installed. Any other\noverlap is refused and installs nothing. The added profiles run on\nresidents the package brings, so each readiness descriptor must be one no\ninstalled resident uses.\nprovider.retain runs inside the driver, so a driver verb it calls is refused as\nreentry with GLOWCAP_ERR_INVALID_ARGUMENT.");
    try E.emitFn(&b, gpa, "glowcap_driver_has_transport", &.{ "loop", "transport", "transport_len", "out_present" }, "Report whether one installed provider owns the transport symbol.");
    try E.emitFn(&b, gpa, "glowcap_driver_dial", &.{ "loop", "locator", "options", "out_operation_id" }, "Begin a non-blocking dial from one borrowed locator view. Null options inherit\nprovider defaults; a payload is interpreted only by the selected provider.\nPre-admission failures return directly and mint no operation id. After admission,\ntransport completion and the CapTP handshake advance through step; OPENED or\nOPEN_FAILED carries the returned operation id. A transient transport fault\nparks the dial for GLOWCAP_DISCOVERY_DIAL_RETRY_MS and dials again, up to\nGLOWCAP_DISCOVERY_DIAL_MAX_ATTEMPTS attempts within the handshake deadline;\nOPEN_FAILED carries a permanent fault or the exhausted budget.");
    try E.emitFn(&b, gpa, "glowcap_driver_adopt_external", &.{ "loop", "transport", "transport_len", "subject", "role", "out_operation_id" }, "Adopt one externally established connection. Only the registered provider\ninterprets subject. The role selects the Host/session half. A direct failure\nleaves the provider untouched and issues no operation id. Once the driver\ncalls claim_external, OPENED or OPEN_FAILED carries the returned id, even\nif the provider refuses the claim or the driver cannot use the connection.");
    try E.emitFn(&b, gpa, "glowcap_driver_listen", &.{ "loop", "transport", "transport_len", "designator", "designator_len", "options", "out_listener" }, "Begin listener construction through a registered provider. Null options inherit\nprovider defaults; a payload is interpreted only by the selected provider.\nLISTENER_READY or LISTENER_FAILED carries the returned Context-unique listener id;\nACCEPTED uses the same id.");
    try E.emitFn(&b, gpa, "glowcap_driver_listener_locator", &.{ "loop", "listener", "out_locator" }, "Borrow the active listener's complete locator view until it is advertised\nagain, closed, or its loop is stepped or released. A step retires a listener\nwhose provider failed. Clone through libglowcap_ocapn to retain it.");
    try E.emitFn(&b, gpa, "glowcap_driver_listener_restoration_state", &.{ "loop", "listener", "out", "cap", "out_len" }, "Query or copy opaque transport-owned state sufficient to restore this listener's local address. A null/zero output queries the exact size; a short buffer is untouched. Treat returned bytes as sensitive provider vocabulary, never as locator data.");
    try E.emitFn(&b, gpa, "glowcap_driver_listener_advertise", &.{ "loop", "listener", "locator" }, "Replace an active listener's complete advertised locator from a borrowed\nview while preserving its transport and identity posture. The loop clones the\nvalue before returning.");
    try E.emitFn(&b, gpa, "glowcap_driver_listener_select", &.{ "loop", "listener" }, "Select this listener locator as the Host's acceptable location. A connection\nthat arrives while the Host has no selected location is closed.");
    try E.emitFn(&b, gpa, "glowcap_driver_listener_close", &.{ "loop", "listener", "out_failure" }, "Stop one listener and remove its advertised locator without releasing the\nloop or accepted session handles. GLOWCAP_ERR_WOULD_BLOCK means stop is committed\nbut still pending: keep stepping, then retry after successful retirement or\nconsume LISTENER_FAILED for the exact asynchronous chain. out_failure must\nidentify the current version/layout and receives a synchronous stop/cancellation\nchain.");
    try E.emitFn(&b, gpa, "glowcap_driver_readiness_fd", &.{ "loop", "out_fd" }, "Return the loop-owned descriptor on which the embedder parks.");
    try E.emitFn(&b, gpa, "glowcap_driver_step", &.{ "loop", "timeout_ms" }, "Advance listeners, in-flight opens, wires, Host actions, and handshakes.\nGLOWCAP_OK means immediate work was observed or an event remains queued;\nGLOWCAP_ERR_WOULD_BLOCK means the loop is drained after the requested wait.\nEdge-triggered embedders call until WOULD_BLOCK before clearing readiness,\nor stop early and post glowcap_driver_wake first.\nDrain events after every call that returns GLOWCAP_OK. After admission, any\nother result is terminal. Later steps and consuming release preserve its cause.\n\nA loop that failed ends no session by itself, and each still answers for the work\nit drops. Call glowcap_driver_close or glowcap_driver_session_close with CANCEL,\nand keep calling step and draining events: step repeats the failure while it\nadvances the close. Each session gets its SESSION_CLOSED, whose failure fields\ncarry the loop's failure, or its own when it had one, with the loop's behind it.\nA session or loop released before that drops the event.\n\nA null handle, wrong thread, or reentrant call is refused before admission.");
    try E.emitFn(&b, gpa, "glowcap_driver_detach_thread", &.{"loop"}, "End the current thread's exclusive claim at a quiescent handoff boundary.");
    try E.emitFn(&b, gpa, "glowcap_driver_wake", &.{"loop"}, "Wake a parked loop from any thread. The caller keeps the loop alive until each\nwake returns and synchronizes every waking thread before release. A refusal\nduring release teardown neither extends the handle's lifetime nor makes\nconcurrent final destruction safe.");
    try E.emitFn(&b, gpa, "glowcap_driver_next_event", &.{ "loop", "out" }, "Pop one event, or GLOWCAP_ERR_WOULD_BLOCK. Borrowed views last until the\nnext pop. A COMPLETION that allocator pressure keeps from being handed out\nstays queued: the call returns GLOWCAP_ERR_INTERNAL, or\nGLOWCAP_ERR_WOULD_BLOCK when this drain already handed out an event.");
    try E.emitFn(&b, gpa, "glowcap_driver_claim_reference_exporter", &.{ "loop", "reference", "out_session" }, "Resolve a live remote capability's exporter session and ensure the loop's one\napplication-owned handle claims it before returning. A local, stale, foreign-Host,\nor closed-session capability writes NULL. Repeated calls return the same handle.\nCallback-safe: claiming performs no I/O or callback dispatch.");
    try E.emitFn(&b, gpa, "glowcap_driver_claim_exporter_session", &.{ "loop", "session" }, "Claim the loop's single application handle for a borrowed exporter session.\nThe pointer must still be live and belong to this loop. Repeated claims are\nidempotent. Callback-safe: claiming performs no I/O or callback dispatch.\nRelease a claimed handle only once, through glowcap_driver_session_release.");
    try E.emitFn(&b, gpa, "glowcap_driver_session_close", &.{ "loop", "session", "options" }, "Seal one loop-owned session's application admission and begin or escalate its\nnonblocking close barrier. Continue stepping until\nglowcap_driver_session_lifecycle_state reports GLOWCAP_LIFECYCLE_CLOSED. This\ncloses without releasing the session handle.");
    try E.emitFn(&b, gpa, "glowcap_driver_session_lifecycle_state", &.{ "loop", "session", "out_state" }, "Write one loop-owned session's GLOWCAP_LIFECYCLE_* phase. CLOSED means the\ntransport is closed while the handle remains valid for explicit release. A finite\nfinish grace expiry returns GLOWCAP_ERR_TIMEOUT together with CLOSED.");
    try E.emitFn(&b, gpa, "glowcap_driver_session_serve", &.{ "loop", "session" }, "Begin delivering this session's inbound application frames: the embedder has\nfinished its post-open setup (publishes, spawns), so a partner's pipelined\nfirst frames can no longer outrun the objects they name. A session surfaced\nby an OPENED or ACCEPTED event holds its inbound until this call; handshake\nframes were never held, and early bytes wait unread and replay in order now.\nReplaying resident bytes may invoke GlowcapHostBehavior synchronously before\nthis call returns. A behavior finds its Host as glowcap_host_next_action\ndescribes, never from this call. Idempotent.");
    try E.emitFn(&b, gpa, "glowcap_driver_session_release", &.{ "loop", "session" }, "Release one loop-owned session and its wire.");
    try E.emitFn(&b, gpa, "glowcap_driver_last_error", &.{ "out_buf", "cap" }, "Read this archive's thread-local error message." ++ header_emit.last_error_copy_doc ++ header_emit.last_error_freshness_doc);
    try E.emitFn(&b, gpa, "glowcap_driver_last_error_cause", &.{"out_cause"}, "Copy the preceding driver operation's typed local cause without clearing it. A null output is a no-op. Zero fields mean no named cause. Like the message, the cause is per-thread and belongs to the last glowcap_driver_* call on this thread: a failing call that names a cause sets it, and the next driver call clears it on entry, so read it straight after the failure. A dial of a transport with no registered provider sets the local transport-unavailable cause. Diagnostic text never establishes provenance.");
    try E.emitFn(&b, gpa, "glowcap_driver_clear_last_error", &.{}, "Clear this archive's thread-local error message.");

    try b.appendSlice(gpa,
        \\
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
        \\#endif /* GLOWCAP_DRIVER_H */
        \\
    );
    try E.assertAllEmitted(&b, "gen-header-driver");
    return b.toOwnedSlice(gpa);
}
