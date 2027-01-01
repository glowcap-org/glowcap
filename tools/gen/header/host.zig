//! Generates `include/glowcap_host.h` from the Zig `c_abi_host` source.
//!
//! The byte-fed host tier's public C ABI is a separate archive from
//! `libglowcap_ocapn` (ADR-0022), so it gets its own header. As with
//! `tools/gen/header/ocapn.zig`, the function signatures are *reflected* from the real
//! `src/c_abi/host/mod.zig` exports, so the header cannot disagree with the
//! implementation, and the prose lives here.
//! `zig build gen-header-host-check` is the staleness gate, `zig build
//! gen-header-host` is the fixer.
//!
//! The shared vocabulary (`GlowcapFrame`, `GlowcapManagedFrame`,
//! `GlowcapContext`, `GlowcapArgument`, `GlowcapReference`, `GlowcapLastAbort`)
//! and the return codes are declared in `glowcap_ocapn.h`, which this header
//! includes. The host/session/turn handles, the two behavior callbacks, the
//! action vocabulary, and the `glowcap_host_*` prototypes are new here.

const std = @import("std");
const header_emit = @import("header_emit.zig");
const constants = @import("host_constants.zig");
const host_omissions = @import("host_omissions.zig");

const Output = @import("output").Output;
pub const outputs = [_]Output{
    .{ .path = "include/glowcap_host.h", .generate = generate },
};
pub const step_name = "gen-header-host";

// The ABI metadata owns the symbol inventory used by every binding. Header
// coverage still checks it against exported declarations and emitted prototypes.
const emitted_fn_names = blk: {
    const symbols = @import("c_abi_host").symbols.symbols;
    var names: [symbols.len][]const u8 = undefined;
    for (symbols, 0..) |symbol, i| names[i] = symbol.name;
    break :blk names;
};

// Binds the shared reflection machinery to `libglowcap_host`. `special` names
// the two function-pointer typedefs the base type spelling has no case for.
const Spec = struct {
    pub const c = @import("c_abi_host");
    pub const emitted_fns: []const []const u8 = &emitted_fn_names;

    pub const const_docs = constants.docs;

    pub fn special(comptime T: type) ?[]const u8 {
        if (T == c.GlowcapHostBehavior) return "GlowcapHostBehavior";
        if (T == c.GlowcapTraceCallback) return "GlowcapTraceCallback";
        if (T == c.GlowcapHostCtxFree) return "GlowcapHostCtxFree";
        if (T == c.GlowcapHostPumpArmFn) return "GlowcapHostPumpArmFn";
        return null;
    }
};
const E = header_emit.Emit(Spec);
const Buf = header_emit.Buf;
const emitDoc = header_emit.emitDoc;
const emitFn = E.emitFn;

const trace_consts = constants.trace;
const action_consts = constants.action;
const session_consts = constants.session;
const dial_plan_consts = constants.dial_plan;
const host_setting_consts = constants.host_setting;
const emitted_consts = constants.emitted;

// Coverage guard, both directions: every `pub export fn glowcap_host_*` in
// `c_abi_host` must be listed, and every listed name must be real.
comptime {
    E.guardFns("c_abi_host", "glowcap_host_");
    E.guardConsts("glowcap_host.h", "add it to trace, action, session, dial_plan, or host_setting in tools/gen/header/host_constants.zig, or a row to `omitted` in tools/gen/header/host_omissions.zig with a reason", &emitted_consts, &host_omissions.omitted, .{});
    // Hold the action-kind #defines emitted below against the Zig source.
    std.debug.assert(Spec.c.GLOWCAP_HOST_ACTION_DIAL == 0);
    std.debug.assert(Spec.c.GLOWCAP_HOST_ACTION_FLUSH == 1);
    std.debug.assert(Spec.c.GLOWCAP_HOST_ACTION_NEED_GIFT_ID == 2);
    std.debug.assert(Spec.c.GLOWCAP_HOST_ACTION_SETTLE == 3);
    std.debug.assert(Spec.c.GLOWCAP_HOST_ACTION_FAIL == 4);
    std.debug.assert(Spec.c.GLOWCAP_HOST_ACTION_CLOSE == 5);
    std.debug.assert(Spec.c.GLOWCAP_HOST_ACTION_RESUME == 6);
    std.debug.assert(Spec.c.GLOWCAP_HOST_ACTION_CANCEL_DIAL == 7);
    std.debug.assert(Spec.c.GLOWCAP_PENDING_CANCEL == 0);
    std.debug.assert(Spec.c.GLOWCAP_PENDING_FINISH == 1);
    std.debug.assert(Spec.c.GLOWCAP_LIFECYCLE_ACTIVE == 0);
    std.debug.assert(Spec.c.GLOWCAP_LIFECYCLE_FINISHING == 1);
    std.debug.assert(Spec.c.GLOWCAP_LIFECYCLE_TERMINATING == 2);
    std.debug.assert(Spec.c.GLOWCAP_LIFECYCLE_CLOSED == 3);
    std.debug.assert(Spec.c.GLOWCAP_TRANSPORT_ENDED == 0);
    std.debug.assert(Spec.c.GLOWCAP_TRANSPORT_READ_FAILED == 1);
    std.debug.assert(Spec.c.GLOWCAP_TRANSPORT_WRITE_FAILED == 2);
    std.debug.assert(Spec.c.GLOWCAP_TRANSPORT_ABANDONED == 3);
    std.debug.assert(Spec.c.GLOWCAP_SESSION_END_CLEAN == 0);
    std.debug.assert(Spec.c.GLOWCAP_SESSION_END_TRANSPORT == 1);
    std.debug.assert(Spec.c.GLOWCAP_SESSION_END_TRANSPORT_DISCARDED == 2);
    std.debug.assert(Spec.c.GLOWCAP_SESSION_END_SESSION == 3);
    std.debug.assert(Spec.c.GLOWCAP_MAX_LOCAL_FORWARD_HOPS == 256);
    // Hold the dial/accept planning #defines emitted below against the source.
    std.debug.assert(Spec.c.GLOWCAP_DIAL_SHAPE_HOST_PORT == 0);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_SHAPE_PEER_ID == 1);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_SHAPE_SIGNALING == 2);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_SHAPE_RENDEZVOUS == 3);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_REACH_DIRECT == 0);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_REACH_CONFIGURED == 1);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_REACH_EXPLICIT == 2);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_POSTURE_REDEEM == 0);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_POSTURE_EXPLICIT == 1);
    std.debug.assert(Spec.c.GLOWCAP_DIAL_POSTURE_EXPLICIT_NONE == 2);
    std.debug.assert(Spec.c.GLOWCAP_DESIGNATOR_SCHEME_ADDRESS == 0);
    std.debug.assert(Spec.c.GLOWCAP_DESIGNATOR_SCHEME_KEY == 1);
    std.debug.assert(Spec.c.GLOWCAP_HOST_OUTBOUND_PREFIX_CAP == 32);
    std.debug.assert(Spec.c.GLOWCAP_HOST_DURABLE_ENTROPY_LEN == 16);
    std.debug.assert(Spec.c.GLOWCAP_HOST_DURABLE_SWISS_LEN == 50);
}

/// Build the full header text. Caller owns the returned bytes.
fn generate(gpa: std.mem.Allocator) ![]u8 {
    var b: Buf = .empty;
    errdefer b.deinit(gpa);

    try b.appendSlice(gpa,
        \\/* Generated from src/c_abi/host/mod.zig by tools/gen/header/host.zig.
        \\   Do not edit by hand: run `zig build gen-header-host`.
        \\   Function signatures are reflected from the Zig source, so this header
        \\   cannot drift from the implementation.
        \\
        \\   The byte-fed host tier's public C ABI: a separate archive
        \\   (libglowcap_host) from libglowcap_ocapn (ADR-0022). It is a
        \\   companion, not a superset: it exports only the glowcap_host_* family and
        \\   shares the value vocabulary (GlowcapFrame, GlowcapManagedFrame,
        \\   GlowcapContext, GlowcapArgument, GlowcapReference, GlowcapLastAbort) and
        \\   the return codes by layout with glowcap_ocapn.h (included below), so a
        \\   consumer links BOTH archives and includes BOTH headers. The family has
        \\   its own last-error slot, read through glowcap_host_last_error rather
        \\   than glowcap_ocapn's glowcap_last_error. */
        \\#ifndef GLOWCAP_HOST_H
        \\#define GLOWCAP_HOST_H
        \\
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\#include "glowcap_ocapn.h"
        \\
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\
    );

    try emitDoc(&b, gpa,
        \\A GlowcapHost is the multi-session CapTP host for an embedder that
        \\owns its own loop, sockets, and entropy (ADR-0022). The library owns every
        \\decision (routing, three-party redeem, gift origination). The embedder
        \\moves transport packets: feed inbound packets with glowcap_host_session_feed_packet,
        \\write what glowcap_host_session_take_packet drains, and honor the action queue.
        \\examples/c/host_embedder_pump.c is a complete embedder built from exactly
        \\these calls, and the host section of docs/consuming-from-c.md is the
        \\guided route; read one before wiring the action queue below.
        \\
        \\A vow is this tier's observation handle for the eventual result of a
        \\send. It is distinct from the passable OCapN promise reference and the
        \\CapTP answer position that names a session slot. A session_send /
        \\session_fetch returns a vow; you pipeline more sends against it
        \\(vow_send / vow_get / …) before it settles, and its outcome
        \\arrives later as a SETTLE or FAIL action naming that vow's ticket.
        \\
        \\THE ONE LOOP RULE. After any top-level glowcap_host_* call returns OK,
        \\drain glowcap_host_next_action until GLOWCAP_ERR_WOULD_BLOCK, honoring each
        \\action. DIAL: borrow the pending view with
        \\glowcap_host_pending_dial(ticket, route_index), open your own channel from it,
        \\mint the session with glowcap_host_session_open_pending_dial(ticket, route_index), drive
        \\its session open, then report glowcap_host_dialed (or
        \\glowcap_host_dial_failed); FLUSH: drain
        \\that session's transport output until WOULD_BLOCK and write it;
        \\NEED_GIFT_ID: draw 32 random bytes and call glowcap_host_provide_gift_id,
        \\or call glowcap_host_gift_id_failed when entropy cannot be provided;
        \\SETTLE / FAIL: route the outcome to whatever awaits the vow the action's
        \\ticket names. Nothing in the library enforces the drain. Honoring it is
        \\the embedder's side of the contract, and an ignored action strands the
        \\dial, flush, handoff, or settlement it carries.
        \\
        \\THREADING AND REENTRANCY. One thread (or one green-thread scheduler)
        \\drives one host; nothing locks. The one callback (a behavior answering
        \\a deliver) fires on the thread executing the enclosing glowcap_host_*
        \\call. Any verb that sends, opens, settles, feeds, drains, releases or
        \\closes may run queued work before it returns, behaviors included, so
        \\hold no lock across one that a behavior also takes. take_outbound and
        \\the readers run none. Inside a behavior the enqueueing verbs are legal
        \\(among them
        \\session_send/session_tell, session_listen, session_resolve,
        \\vow_send/vow_index/vow_untag/vow_get, the turn verbs (with the callback's own turn),
        \\ref_release, session_set_exporter_location, session_is_open, the error
        \\readers) and their effects encode and pump when the enclosing call
        \\unwinds. The host-driving verbs (among them feed, take_outbound,
        \\next_action, pump_drain, the dial reports, open_*, publish/spawn,
        \\fetch/enliven, close and release) are refused there with
        \\GLOWCAP_ERR_INVALID_ARGUMENT. A verb reaching the host from a thread
        \\other than the one driving it is refused the same way before it touches
        \\host state, with glowcap_host_last_error naming WrongThread; two calls
        \\racing each other are still a data race.
        \\
        \\WHEN A SESSION HAS ENDED. A session ends when it refuses a frame, when its
        \\partner aborts, when it is cancelled, when its FINISH runs to its end, or
        \\when the Host ends it. Its glowcap_host_session_lifecycle_state is
        \\TERMINATING, then CLOSED once you have taken the one CLOSE action that names
        \\it. That CLOSE and a feed refused with GLOWCAP_ERR_CLOSED ask for the same
        \\steps, whichever you meet first:
        \\
        \\1. Drop the input you hold for it. No feed or resume takes any.
        \\2. Take and write the output it still has queued: the last frames of a
        \\   FINISH, or an op:abort. Reporting before that loses them.
        \\3. Call glowcap_host_session_transport_closed with how the transport ended:
        \\   ENDED, READ_FAILED or WRITE_FAILED when it did, and ABANDONED when you
        \\   are the one closing it.
        \\4. Release the session.
        \\
        \\WHAT A REFUSED FEED MEANS. Every feed call answers in the same terms:
        \\
        \\- GLOWCAP_ERR_WOULD_BLOCK: the session has too much output queued, and the
        \\  call took nothing. Drain actions, write the output, and feed the same
        \\  bytes again before any behind them.
        \\- GLOWCAP_ERR_INTERNAL with no glowcap_host_session_last_abort: no memory,
        \\  and the call took nothing. Wait GLOWCAP_HOST_MEMORY_RETRY_MS and feed the
        \\  same bytes again before any behind them.
        \\- GLOWCAP_ERR_INVALID_ARGUMENT or GLOWCAP_ERR_NULL_POINTER: the call was
        \\  misplaced or malformed, and took nothing.
        \\- GLOWCAP_ERR_CLOSED: the session has ended. Either it had ended before the
        \\  call, which then changes nothing it reports, or its sealed channel refused
        \\  these bytes, which glowcap_host_session_last_abort names.
        \\- Any other failure: these bytes ended the session, and
        \\  glowcap_host_session_last_abort names why.
        \\
        \\A feed can also succeed and leave its session ended, over input it took and
        \\could not serve. The CLOSE says so.
    );

    try b.appendSlice(gpa,
        \\
        \\/* A byte-fed multi-session CapTP host: one identity, one routing and
        \\   redeem authority, many sessions. Created by glowcap_host_new /
        \\   glowcap_host_new_in; released by glowcap_host_release, always after its
        \\   sessions. */
        \\typedef struct GlowcapHost GlowcapHost;
        \\
        \\/* One byte-fed CapTP session a host minted. Released by
        \\   glowcap_host_session_release, always before the host. */
        \\typedef struct GlowcapHostSession GlowcapHostSession;
        \\
        \\/* The current turn, passed to a behavior callback so it can forward and
        \\   eventual-send while handling a deliver (glowcap_host_turn_*). Valid only
        \\   for the duration of that callback: stashing the pointer and using it
        \\   after the callback returns is undefined behavior. */
        \\typedef struct GlowcapHostTurn GlowcapHostTurn;
        \\
        \\/* A hosted object's behavior, invoked on each deliver. verb/args are
        \\   borrowed for the call; each GlowcapReference leaf is nevertheless
        \\   one application retain and must eventually be returned with
        \\   glowcap_host_ref_release. Copying its { id } bytes does not create
        \\   another retain. The vat reads *out_reply's payload after you
        \\   return: before the library call that ran this callback returns,
        \\   and before any behavior callback is entered again. Keep its bytes
        \\   valid and unchanged until whichever comes first (point them at
        \\   your ctx or a buffer you own, not a callback stack local). Any
        \\   non-OK return settles the answer broken with a generic reason. A
        \\   tell has no answer, so its failure becomes one "tell.behavior"
        \\   record in the Context the Host was made in, which
        \\   glowcap_context_next_failure reads. Its result is the code you
        \\   returned, or GLOWCAP_ERR_INTERNAL for OK after
        \\   glowcap_host_turn_break and for a number that is no GLOWCAP_ERR_*
        \\   code. The partner is told nothing. A tell queued on a promise
        \\   that then breaks or settles to data reaches no behavior, and
        \\   leaves the same record with the name and result a tell to that
        \\   promise is then refused with. A NULL verb means no leading
        \\   selector. A non-NULL verb of length zero is the empty-symbol
        \\   selector. */
        \\typedef int32_t (*GlowcapHostBehavior)(void *ctx, GlowcapHostTurn *turn,
        \\    const uint8_t *verb, size_t verb_len, const GlowcapArgument *args,
        \\    size_t args_len, GlowcapArgument *out_reply);
        \\
        \\/* Release a hosted object's ctx when the object is torn down. NULL to keep
        \\   ctx. Runs exactly once per registration that took ownership; must call
        \\   no glowcap_host_* function. */
        \\typedef void (*GlowcapHostCtxFree)(void *ctx);
        \\
    );

    try E.emitConsts(&b, gpa, &trace_consts);
    try b.appendSlice(gpa, "\n");
    try emitDoc(&b, gpa,
        \\One live-trace fact (glowcap_host_set_trace). kind selects the live
        \\fields; string views are borrowed for the callback only. SESSION_OPEN
        \\carries session, partner, verified, and the negotiated GLOWCAP_CODEC_*,
        \\using GLOWCAP_CODEC_UNKNOWN only when this C ABI cannot name it;
        \\MESSAGE carries session, outbound, and the deliver's verb;
        \\SESSION_CLOSE carries session. Unused fields are zeroed.
    );
    try E.emitStruct(&b, gpa, Spec.c.GlowcapTraceEvent, "GlowcapTraceEvent", &.{
        "A GLOWCAP_TRACE_* value.",
        "The session the fact is about, stable for the session's life.",
        "MESSAGE: nonzero when the message left this host.",
        "SESSION_OPEN: whether the realized channel proved the partner's durable name, as a GLOWCAP_DURABLE_PROVENANCE_* value.",
        "SESSION_OPEN: the negotiated GLOWCAP_CODEC_*, or GLOWCAP_CODEC_UNKNOWN when this C ABI cannot name it.",
        "SESSION_OPEN: the negotiated GLOWCAP_CAPTP_* profile.",
        "SESSION_OPEN: the partner's OCapN Designator (dialed, or claimed by its hello). Borrowed. Half a name on its own: OCapN requires a designator and a transport together to tell two locations apart.",
        "Length of designator.",
        "SESSION_OPEN: the locator's OCapN Transport, the netlayer symbol this session runs over (tcp, clear-keyed-tcp, clear-keyed-relay, iroh, webrtc, inproc). Borrowed.",
        "Length of transport.",
        "SESSION_OPEN: the OCapN Session ID, 64 lowercase hex digits, which BOTH peers of this session derive to the same value; empty when the partner sent no session key. Borrowed. Not session above, which is this host's own handle and means nothing to anyone else.",
        "Length of session_id.",
        "MESSAGE: the deliver's selector. Borrowed. NULL means absent. Non-NULL with length zero means the empty symbol.",
        "Length of verb.",
        "MESSAGE: the message's wire frame, borrowed; both directions carry it (the fact sites sit at the wire boundary).",
        "Length of frame, as readable here.",
        "MESSAGE: how long the frame really was; equal to frame_len on the callback path, larger when a queued record clipped it to its payload window.",
        "Records the host dropped between the previous record and this one; always zero on the callback path.",
        "MESSAGE: a tag over the frame's bytes, naming this one message across the two peers that carried it, so a consumer merging two observers of one session folds their sightings into one. Zero on the other kinds.",
    });
    try b.appendSlice(gpa,
        \\/* The trace callback: called synchronously at the fact site, on the host's
        \\   one thread, with event and its views borrowed for the call. Must call no
        \\   host-driving verb; stamp, copy, and return. */
        \\typedef void (*GlowcapTraceCallback)(void *ctx, const GlowcapTraceEvent *event);
        \\
        \\
    );

    try E.emitConsts(&b, gpa, &action_consts);

    try E.emitConsts(&b, gpa, &session_consts);
    try b.appendSlice(gpa, "\n");
    try E.emitStruct(&b, gpa, Spec.c.GlowcapCloseOptions, "GlowcapCloseOptions", &.{
        "GLOWCAP_CLOSE_OPTIONS_ABI_VERSION.",
        "sizeof(GlowcapCloseOptions).",
        "GLOWCAP_PENDING_CANCEL or GLOWCAP_PENDING_FINISH.",
        "GLOWCAP_CLOSE_GRACE_*; CANCEL requires UNSPECIFIED.",
        "Finite finish grace in milliseconds; CANCEL requires zero.",
    });
    try b.appendSlice(gpa, "\n");
    try E.emitStruct(&b, gpa, Spec.c.GlowcapSessionLimitOptions, "GlowcapSessionLimitOptions", &.{
        "GLOWCAP_SESSION_LIMIT_OPTIONS_ABI_VERSION.",
        "sizeof(GlowcapSessionLimitOptions).",
        "Maximum inbound frame bytes; zero leaves the current value unchanged.",
        "Maximum queued calls per pending answer; zero leaves the current value unchanged.",
        "Transient outbound byte waterline; zero leaves the current value unchanged.",
        "Durable sent-answer bytes retained after transient flow accounting; zero leaves the current value unchanged and values above UINT32_MAX are refused.",
        "Host-wide cap on live sessions; zero leaves the current value unchanged.",
    });
    try b.appendSlice(gpa, "\n");
    try emitDoc(&b, gpa,
        \\One embedder effect popped from glowcap_host_next_action. kind selects the
        \\live fields: DIAL carries ticket and route_index (borrow the pending view with
        \\glowcap_host_pending_dial). DIAL and CANCEL_DIAL also carry route_index.
        \\FLUSH and CLOSE carry session;
        \\NEED_GIFT_ID carries ticket. SETTLE carries the settled vow id in ticket
        \\and the fulfilled value in value; FAIL carries the vow id in ticket and
        \\the typed failure code in result and the reason in message/message_len.
        \\RESUME ends the batch and carries no payload. Run the actions
        \\already taken and yield to the scheduler before draining again.
        \\After RESUME the next memory clock reading starts one final retry
        \\interval for a sealed writer before a pressure close.
        \\Every popped byte view and
        \\value's sub-structure are host-owned and valid until the NEXT
        \\glowcap_host_next_action call, which frees them. Unused fields are zeroed.
    );
    try E.emitStruct(&b, gpa, Spec.c.GlowcapHostAction, "GlowcapHostAction", &.{
        "A GLOWCAP_HOST_ACTION_* value.",
        "DIAL: the report-back handle; SETTLE/FAIL: the vow that settled.",
        "DIAL/CANCEL_DIAL: the concrete route within ticket's logical dial; zero otherwise.",
        "FLUSH/CLOSE: the session to drain or condemn; NULL otherwise.",
        "SETTLE: the fulfilled value; zeroed otherwise.",
        "FAIL: the break reason; NULL otherwise.",
        "",
        "CLOSE: GLOWCAP_OK or GLOWCAP_ERR_TIMEOUT. FAIL: GLOWCAP_ERR_BROKEN or GLOWCAP_ERR_CLOSED; zero otherwise.",
        "FAIL: failure provenance, reason and operation context. Zero fields otherwise.",
    });
    try b.appendSlice(gpa, "\n");
    try emitDoc(&b, gpa,
        \\One shared arm callback for GlowcapHostPumpHooks (flush, close,
        \\need_gift_id, complete for SETTLE/FAIL, dial). Return GLOWCAP_OK or a
        \\real GLOWCAP_ERR_*. When out_progressed is non-NULL, set it to 1 if the
        \\arm counts as quiescence progress; leave 0 for a handled notice a
        \\sibling shuttle already covers. action views are host-owned until the
        \\next glowcap_host_next_action (glowcap_host_pump_drain pops internally).
    );
    try b.appendSlice(gpa,
        \\typedef int32_t (*GlowcapHostPumpArmFn)(void *ctx, GlowcapHost *host,
        \\    const GlowcapHostAction *action, uint32_t *out_progressed);
        \\
    );
    try emitDoc(&b, gpa,
        \\Opt-in embedder hooks for glowcap_host_pump_drain (ADR-0022).
        \\NULL arm pointers skip that kind (no error, no progress).
        \\The pull-queue remains normative. This is a convenience wrapper's
        \\callback surface, not a replacement for glowcap_host_next_action.
    );
    try E.emitStruct(&b, gpa, Spec.c.GlowcapHostPumpHooks, "GlowcapHostPumpHooks", &.{
        "Caller context passed to every arm.",
        "FLUSH arm, or NULL to skip.",
        "CLOSE arm, or NULL to skip.",
        "NEED_GIFT_ID arm, or NULL to skip.",
        "SETTLE and FAIL arm, or NULL to skip.",
        "DIAL arm, or NULL to skip.",
    });
    try b.appendSlice(gpa, "\n");

    try emitFn(&b, gpa, "glowcap_host_archive_fingerprint", &.{}, "Read the exact reflected callable and layout identity of this Host archive.");
    try emitFn(&b, gpa, "glowcap_host_new", &.{ "seed", "seed_len", "frame_cap", "verify_partner", "codec", "captp_version", "features", "local_turn_budget", "release_on_drop", "out_host" }, "Create a byte-fed host bound to a caller-drawn 64-byte seed buffer (the host\nnever draws entropy), allocating through the library allocator.\n\nseed_len must be 64. The first 32 bytes are the durable identity and must\nstay stable across restarts, because a keyed locator's designator derives\nfrom them. The next 32 are the session-key root, and they must be FRESH PER\nPROCESS: they are what makes each CapTP session sign with its own key, so an\nold handoff certificate cannot resolve against a session opened after a\nrestart. A durable-only 32-byte seed is refused. CapTP session keys must not\nsilently reuse the identity seed (ADR-0028).\n\nThe host copies both halves, and it replaces its root as it opens each\nsession, so it never holds what derived an earlier session's key. Wipe your\ncopy of the root when this call returns.\n\nframe_cap sizes every session's maximum admissible frame; a\nnonzero verify_partner keeps partner-signature verification on (the secure\ndefault); codec is GLOWCAP_CODEC_SYRUP or GLOWCAP_CODEC_CAPNP.\nGLOWCAP_CODEC_UNKNOWN is an output sentinel and is refused here.\ncaptp_version is the GLOWCAP_CAPTP_* profile this host prefers, and features is\nthe GLOWCAP_FEATURE_* bitmask this host offers. The signed hello carries those\npreferences as locator hints; each session settles version and codec with its\npartner, falling back to v1.0/Syrup when needed, and runs only the intersection\nof the two offered feature sets. An absent feature hint means the baseline set,\nwhich excludes GLOWCAP_FEATURE_UNTAG because Goblins does not implement it.\nGLOWCAP_CAPTP_V1_0 with GLOWCAP_CODEC_SYRUP remains the interop floor; callers\nmay pass GLOWCAP_FEATURE_FULL on that same wire version, and the hello and\nsettled session use only the v1.0-eligible subset.\nlocal_turn_budget caps local-turn amplification per session (ADR-0018):\nGLOWCAP_LOCAL_TURN_BUDGET_DEFAULT applies the Zig Host's finite default,\nGLOWCAP_LOCAL_TURN_BUDGET_UNBOUNDED turns the cap off, and any other value\nis the cap.\nrelease_on_drop is the Host-wide setting a binding reads when it projects a\nfar capability (ADR-0025): nonzero means the capability releases its Host\nretain when the language's scope end for it is observed. A binding whose\nrelease rides a finalizer passes 0 and keeps its per-session opt-in. Read it\nwith glowcap_host_release_on_drop and change it with\nglowcap_host_set_release_on_drop. The Host attaches no behavior to it.\n*out_host receives the handle; release with glowcap_host_release.");
    try emitFn(&b, gpa, "glowcap_host_new_in", &.{ "context", "seed", "seed_len", "frame_cap", "verify_partner", "codec", "captp_version", "features", "local_turn_budget", "release_on_drop", "out_host" }, "glowcap_host_new allocating every byte the host owns through context's host\nallocator (glowcap_context_new_with_allocator).");
    try emitFn(&b, gpa, "glowcap_host_release_on_drop", &.{ "host", "out_enabled" }, "Read the Host-wide release-on-drop setting (ADR-0025) into *out_enabled as 0 or 1.");
    try emitFn(&b, gpa, "glowcap_host_set_release_on_drop", &.{ "host", "enabled" }, "Set the Host-wide release-on-drop setting (ADR-0025) for capabilities the\nHost projects after this call: nonzero turns it on. A binding whose release\nrides a finalizer leaves it off and keeps its per-session opt-in.");
    try emitFn(&b, gpa, "glowcap_host_diagnostic_id", &.{ "host", "out_id" }, "Return the Host's stable identity in its owning Context's diagnostic namespace. The context-less convenience constructor reports zero because it has no Context diagnostic namespace to allocate from.");
    try emitFn(&b, gpa, "glowcap_host_close", &.{ "host", "options", "now_ms" }, "Seal application admission and begin or escalate terminal Host close. now_ms is\na reading from the embedder's monotonic millisecond clock. FINISH keeps\nalready-admitted work running under its finite or explicitly unbounded grace.\nRepeated calls share the first deadline: CANCEL may escalate FINISH and FINISH\nnever weakens or restarts an existing barrier. This closes without releasing\nthe Host handle.");
    try emitFn(&b, gpa, "glowcap_host_close_progress", &.{ "host", "now_ms", "out_state" }, "Apply the current monotonic clock reading to a started close and write its\nGLOWCAP_LIFECYCLE_* state. Expired FINISH escalates through the shared CANCEL\npath. After teardown reaches CLOSED, a finite grace expiry returns\nGLOWCAP_ERR_TIMEOUT together with CLOSED.");
    try emitFn(&b, gpa, "glowcap_host_close_wait_ms", &.{ "host", "now_ms", "out_wait_ms" }, "The longest a close driver may wait for new input before calling\nglowcap_host_close_progress again: milliseconds until the nearest FINISH grace\ndeadline (the Host's own or any session's), clamped at zero. Writes -1 when no\nfinite deadline is pending; only feed, action-drain, settle, or escalation\nactivity can then advance terminal progress, so the embedder may park on\nactivity alone. The value drops straight into a wait primitive's timeout\nargument.");
    try emitFn(&b, gpa, "glowcap_host_lifecycle_state", &.{ "host", "out_state" }, "Observe the current GLOWCAP_LIFECYCLE_* state without advancing time. The\nordinary byte-feed and action-drain cycle advances terminal work; call\nglowcap_host_close_progress when the embedder clock advances. CLOSED means every\nsession and queued Host effect has retired. A prior finite grace expiry returns\nGLOWCAP_ERR_TIMEOUT together with CLOSED.");
    try emitFn(&b, gpa, "glowcap_host_release", &.{"host"}, "Release the host and everything it owns: every still-open session (each\nstill-parked vow breaks inside this call, its undrained completion freed\nwith the rest of the action queue), the vow map, parked actions, the node,\nand the publication rows (each publication's free runs exactly once here). NULL is\na no-op. Session (GlowcapHostSession) handles this host minted are freed with it.\nNever touch one after its host is gone. Because release is terminal, an embedder\nmay transfer exclusive ownership to a finalizer thread after every Host call has\nreturned; no live Host verb gains cross-thread permission. Refusal from inside a\ncallback or a glowcap_host_pump_drain hook sets last error and leaves the handle\nlive. A teardown failure also sets\nlast error but consumes the handle after completing the ownership sweep.");
    try emitFn(&b, gpa, "glowcap_host_designator_key_len", &.{ "transport", "transport_len", "designator", "designator_len" }, "Return the byte length of the host key prefix of a valid durable designator for a built-in transport, or zero if none. This pure projection does not authenticate the key.");
    try emitFn(&b, gpa, "glowcap_host_designator_from_seed", &.{ "seed", "seed_len", "out", "out_len" }, "Derive the canonical key designator (exactly 64 lowercase hex digits) from a\n32-byte Ed25519 durable identity seed, the public half of the first half of\nthe 64-byte buffer glowcap_host_new takes. CapTP session signing keys come\nfrom the second half (ADR-0028), not from this designator seed. Writes 64\nbytes into out (out_len must be at least 64). Used by a clear-keyed-tcp listener\nwhose locator designator is this durable identity (ADR-0028).");
    try emitFn(&b, gpa, "glowcap_host_sealed_designator_from_seed", &.{ "seed", "seed_len", "out", "out_len" }, "Derive the sealed designator (exactly 128 lowercase hex digits) from the same\n32-byte seed: the 64 digits glowcap_host_designator_from_seed writes, then the\nfingerprint of the ML-DSA-87 key derived from that seed (ADR-0082). Writes 128\nbytes into out (out_len must be at least 128). A noise-tcp or noise-relay\nlocator names a Host by this designator. Each call derives the ML-DSA-87 key\nagain in memory it allocates and frees, so a caller keeps the result.");
    try emitFn(&b, gpa, "glowcap_host_set_advertised_locator", &.{ "host", "locator" }, "Retain and select this host's complete acceptable location. The Host validates and deep-copies the borrowed locator view. Later dialed and accepted sessions sign this selection regardless of the transport carrying them.");
    try emitFn(&b, gpa, "glowcap_host_ensure_advertised_locator", &.{ "host", "transport", "transport_len" }, "Retain a dial fallback for transport unless one already exists. It becomes the\nacceptable location only when the Host has no selection; it never displaces a\nroute selected for another transport. Key-designator transports use this Host's\npublic key; address transports use the unreachable-client placeholder. A\nreachable adapter must publish its complete locator explicitly.");
    try emitFn(&b, gpa, "glowcap_host_remove_advertised_locator", &.{ "host", "transport", "transport_len" }, "Remove the retained locator for transport. Removing the selected route leaves\nno acceptable location until one is set or ensured; another retained route is\nnever chosen implicitly. Existing sessions retain the signed hello snapshot\nthey already sent.");
    try emitFn(&b, gpa, "glowcap_host_set_session_limits", &.{ "host", "options" }, "Apply versioned selective session-limit overrides before minting sessions.\nZero fields leave the current value unchanged. Already-open peers keep the\nlimits they were minted with. A frame limit larger than the Host's memory\nlimit keeps room for is refused GLOWCAP_ERR_INVALID_ARGUMENT, so raise the\nmemory limit first. `options` is borrowed and must not be NULL.");
    try emitFn(&b, gpa, "glowcap_host_set_memory_limit", &.{ "host", "limit_bytes" }, "Limit the memory this Host allocates to limit_bytes. Zero removes the limit.\nThe Host keeps room below the limit for work that frees memory, sized by its\nframe cap, so a limit too small for that room returns\nGLOWCAP_ERR_INVALID_ARGUMENT, and so does one below what the Host holds now.\nEither refusal names the least limit the Host takes in last_error, and a\nrefused call changes nothing.\n\nA Host near its limit holds each frame that starts work for a partner, unless\nits session is under its floor (glowcap_host_set_memory_session_floor). The\nfeed returns GLOWCAP_ERR_INTERNAL with no last-abort and takes nothing: wait\nGLOWCAP_HOST_MEMORY_RETRY_MS and feed the same bytes again. A partner's\nreleases and abort may use the reserve. Even these can wait for enough\nspace to open a sealed record. Answers to calls this Host made may use\nthe space below the reserve. Frames stay in order, so a frame behind a\nheld call waits with it.\nWork that would pass the limit fails as it does when the allocator has no\nmemory.\n\nInput the Host holds itself waits. An action drain hands out its FLUSH again\nonce there is room, and each GLOWCAP_HOST_MEMORY_RETRY_MS on the clock\nglowcap_host_memory_progress is given while there is not.\n\nWhen memory patience expires for input or for a sealed write, the Host\nchooses one session to close by memory held, stalled output and pending\nwork. That can be another session.\nThe Host reports OutOfMemory on the ended session. Release it on CLOSE\nso the Host can recover its memory before ending another session.\nA byte-fed embedder must call glowcap_host_memory_progress to run this clock.\n\nThe count covers protocol state, sessions and the runtime buffers a driver\nloop allocates through the Host. It excludes the Host handle, C wrapper\nstorage, behavior and trace storage on the C side, and frames handed to\nthe caller. Call from the thread that drives the Host, including when a\ndriver loop has taken the Host.");
    try emitFn(&b, gpa, "glowcap_host_machine_memory_share", &.{ "percent", "out_bytes" }, "Read into *out_bytes the bytes that percent hundredths of this machine's\nmemory is. On Linux a control group limit smaller than the machine counts in\nits place, so a container reads its own limit. Pass the result to\nglowcap_host_set_memory_limit once, when the Host starts: the limit stays a\nbyte count and does not follow a later change. A store's record cache and\nwhat the embedder allocates are outside a Host's count, so choose a share\nthat leaves them room. A WebAssembly module reads its address space, the most\nits memory grows to. A percent outside 1 to 100 returns\nGLOWCAP_ERR_INVALID_ARGUMENT, and GLOWCAP_ERR_NOT_FOUND means this system\ndoes not say how much memory it allows. It needs no Host.");
    try emitFn(&b, gpa, "glowcap_host_set_memory_patience", &.{ "host", "patience_ms" }, "Set how long input or a sealed write may wait for memory before the Host\ncan close one session. The default in milliseconds is\nGLOWCAP_HOST_TRANSPORT_CLOSE_MS. Zero returns GLOWCAP_ERR_INVALID_ARGUMENT.\n\nThe new patience applies to current waits. A byte-fed embedder calls\nglowcap_host_memory_progress after changing it. A driver loop does that\nfor the Host it has taken.");
    try emitFn(&b, gpa, "glowcap_host_set_memory_session_floor", &.{ "host", "floor_bytes" }, "Set how many bytes a session may hold and still have its new calls read while\nthe Host refuses new work for memory. Such a call is read when it and a reply\nas large as a frame fit below the room the Host keeps for work that frees\nmemory, so one session that fills the Host does not make a quiet one wait.\nInput a session has waiting does not count as held. The default of zero gives\nno session that room.\n\nInput the Host holds is offered again at the next action drain. The floor\napplies only under a memory limit. A Host a driver loop has taken sets it the\nsame way.");
    try emitFn(&b, gpa, "glowcap_host_memory_progress", &.{ "host", "now_ms", "out_wait_ms" }, "Give the Host the embedder's monotonic time. *out_wait_ms receives the\ndelay until the next call, -1 when nothing waits and zero when an action\ndrain is due now. Call after each drain, after changing memory patience,\nand when a feed, resume or outbound take waits for memory. Call again\nwithin the returned delay even without input.\n\nOnce a retry takes the bytes, waiting for the rest of a frame costs no\npatience. A sealed write waits separately for its own buffer.\nA new wait joins the next round,\nso it may last up to twice the patience. Before ending a session the Host\nretries the work it holds. If the old waits clear, no session needs to end.\n\nA driver loop makes this call for a Host it has taken. Calling it directly\non that Host returns GLOWCAP_ERR_INVALID_ARGUMENT.");
    try emitFn(&b, gpa, "glowcap_host_memory_standing", &.{ "host", "out_refusing", "out_sessions_held", "out_sessions_refused", "out_sessions_ended" }, "Read where this Host stands against its memory limit. *out_refusing is 1\nwhile the Host holds calls that start new work and refuses new sessions.\n*out_sessions_held counts the sessions that wait for memory now, with\ninput to read or output to send.\n*out_sessions_refused and *out_sessions_ended count the sessions refused as\nthey opened and the sessions ended to give memory back, since the Host began.\nA Host with no limit reads zero for each. glowcap logs none of this.");
    try emitFn(&b, gpa, "glowcap_host_memory", &.{ "host", "out_allocated", "out_limit", "out_least" }, "Read the bytes this Host counts now into *out_allocated and its memory limit\ninto *out_limit, zero when it has none (glowcap_host_set_memory_limit).\n*out_least is the least limit the Host takes now: what it has allocated, and\nno less than the room its largest frame needs.");
    try emitFn(&b, gpa, "glowcap_host_observer_begin", &.{ "bytes", "now" }, "Begin an observation before asking the source. Supply GLOWCAP_OBSERVER_SIZE zeroed bytes for a new observer and retain them privately for all calls. Returns a nonzero ticket, or zero after close. No Host or allocation is required.");
    try emitFn(&b, gpa, "glowcap_host_observer_finish", &.{ "bytes", "ticket", "available", "changed", "resync" }, "Supply the source verdict for this ticket as booleans. Only CURRENT admits the sample, subject to the age limit. A superseded answer returns STALE without changing the observer.");
    try emitFn(&b, gpa, "glowcap_host_observer_invalidate", &.{"bytes"}, "Withdraw freshness and fence pending reads after a wake or lost attachment.");
    try emitFn(&b, gpa, "glowcap_host_observer_close", &.{"bytes"}, "Permanently stop publication without releasing the caller-owned storage. The caller retires its own subscription.");
    try emitFn(&b, gpa, "glowcap_host_observer_state", &.{ "bytes", "now", "max_age" }, "Query freshness with the same monotonic units as begin. A zero budget cannot certify a view.");
    try emitFn(&b, gpa, "glowcap_host_set_ingress_limits", &.{ "host", "max_pending_turns", "max_pending_bytes", "max_chunk_bytes" }, "Configure independent per-ingress queue bounds before any session or\neventual send. Bytes include spines and queue rows. All limits are positive;\na complete queue chunk must fit the aggregate byte allowance. No eager\npayload allocation occurs. Later reconfiguration is refused.");
    try emitFn(&b, gpa, "glowcap_host_session_open_dialed_locator", &.{ "host", "locator", "out_session" }, "Mint the dialing half after an embedder has opened the byte channel for\nlocator. The one locator vocabulary is taken whole: the designator keys\nduplicate-dial refusal and, on a key transport, demands the partner's durable\nkey; route hints carry no semantics here because the caller's dial executor\nspent them realizing the channel. Use glowcap_host_session_open_pending_dial\nwhen answering a DIAL action. The host retains its own dial default for the locator's transport\nfirst, never displacing an advertised locator the embedder explicitly selected,\nso a bare client host dials without publishing anything. A refused open\nremoves the route and selection that default added. A sealed session\nderives its Noise ephemeral from the Host's unique per-session seed under a\nseparate KDF domain, so callers do not branch on transport policy or supply\nper-open entropy. The keyed op:start-session is signed under the host identity\nand encoded before this returns, so drain take_outbound (a FLUSH action is\nqueued) and drive the handshake byte-fed. Host-wide aliases remain lazily\ndiscoverable through the new session. *out_session is host-owned.\nRelease\nwith glowcap_host_session_release. GLOWCAP_ERR_WOULD_BLOCK means the Host holds\nas many sessions as its session limit admits, and clears when one is released.");
    try emitFn(&b, gpa, "glowcap_host_session_open_pending_dial", &.{ "host", "ticket", "route_index", "out_session" }, "Mint the dialing half for a running DIAL action after opening its byte channel.\nThe ticket and route associate the session with that action while it handshakes.\nA terminating or closed host returns GLOWCAP_ERR_CLOSED. An inactive route or a\nroute with a retained opening session returns GLOWCAP_ERR_INVALID_ARGUMENT.\nGLOWCAP_ERR_INTERNAL means no memory: call again as glowcap_host_next_action\nstates, or give the route up. GLOWCAP_ERR_WOULD_BLOCK means the Host\nholds as many sessions as its session limit admits: call again once one is\nreleased, or give the route up. No refusal writes *out_session or consumes the\nattempt. To give the route up, close the channel and report\nglowcap_host_dial_failed.\nOn success drive the handshake, then report glowcap_host_dialed. Release the\nsession with glowcap_host_session_release.");
    try emitFn(&b, gpa, "glowcap_host_session_open_accepted", &.{ "host", "transport", "transport_len", "designator_scheme", "server_designator", "server_designator_len", "accepted_local_addr", "accepted_local_addr_len", "out_session" }, "Mint the accepting half of a connection your listener produced.\ndesignator_scheme is the provider's GLOWCAP_DESIGNATOR_SCHEME_* declaration;\nserver_designator is the listener's own signing designator (its key for a key\ntransport, unused for an address transport); accepted_local_addr is the route\nthe accept reported (NULL/0 when unavailable). The host retains the locator\nthis accept would sign without displacing an acceptable location the embedder\nalready selected: an explicit glowcap_host_set_advertised_locator is deployment\npolicy and wins, and the accept-derived locator becomes the selection only when\nthere is none. A refused open removes the route and selection it added. The\nsession signs the selected snapshot even when it names\nanother transport. Sealed-channel entropy follows the dialed half's Host-owned\nderivation. Host-wide aliases remain lazily discoverable, with the same flush,\nsession-limit and release contract as the dialed half.");
    try b.appendSlice(gpa, "\n");
    try E.emitConsts(&b, gpa, &dial_plan_consts);
    try E.emitConsts(&b, gpa, &host_setting_consts);
    try b.appendSlice(gpa, "\n");
    try emitDoc(&b, gpa,
        \\A resolved dial from glowcap_host_plan_dial: what byte channel to open and
        \\how. shape (GLOWCAP_DIAL_SHAPE_*) selects the live fields: HOST_PORT fills
        \\host/host_len/port, PEER_ID fills addresses/addresses_len and the reachability.
        \\Every view borrows the transport/designator/hint the caller passed in, so
        \\the plan is valid only while those buffers are.
    );
    try E.emitStruct(&b, gpa, Spec.c.GlowcapDialPlan, "GlowcapDialPlan", &.{
        "A GLOWCAP_DIAL_SHAPE_* value.",
        "HOST_PORT: the resolved TCP host (borrows the designator or hint).",
        "",
        "HOST_PORT: the resolved TCP port.",
        "PEER_ID: the direct-addresses to dial (borrows the hint verbatim).",
        "",
        "PEER_ID: a GLOWCAP_DIAL_REACH_* value.",
        "PEER_ID: the caller posture when reach_kind is GLOWCAP_DIAL_REACH_EXPLICIT.",
    });
    try b.appendSlice(gpa, "\n");
    try emitFn(&b, gpa, "glowcap_host_pending_dial", &.{ "host", "ticket", "route_index", "hint_storage", "hint_capacity", "out_locator", "out_hint_count" }, "Project one concrete in-flight route for ticket into out_locator, using the\ncaller-owned hint_storage array. route_index comes from the DIAL action and is\npart of its report-back authority. On GLOWCAP_OK, *out_hint_count is the number\nof initialized hints and the locator plus all nested byte views remain\nHost-owned until glowcap_host_dialed / glowcap_host_dial_failed consumes that\nattempt (or Host teardown); hint_storage remains caller-owned. A null\nhint_storage with hint_capacity 0 is the size probe: when hints exist the call\nreturns GLOWCAP_ERR_BUFFER_TOO_SMALL, writes the exact required capacity to\n*out_hint_count, and leaves *out_locator untouched. The locator was parsed and\nretained once when the give was accepted; no URI is reparsed and no hint is\ndiscarded. Unknown or stale attempts return GLOWCAP_ERR_INVALID_ARGUMENT.");
    try emitFn(&b, gpa, "glowcap_host_pending_dial_introducer", &.{ "host", "ticket", "route_index", "out_session" }, "Borrow the live session that supplied the oldest remaining give for this\npending dial, or write NULL when no live introducer remains (including a\npurely application-owned dial). Unknown or stale attempts return\nGLOWCAP_ERR_INVALID_ARGUMENT and leave the output untouched. A deduplicated\ndial may have several introducing sessions; this projects one source, not\nauthority over the others. Bindings capture it before starting the route effect\nto select application-owned signaling context without a global capture window.\nThe borrowed handle lives with that session; do not release it here. Waiter\nretirement can change a later observation; this call retains no session and\nmints no capability.");
    try emitFn(&b, gpa, "glowcap_host_reference_exporter", &.{ "host", "reference", "out_session" }, "Write the live session homing remote reference into *out_session, or NULL for\na local, stale, foreign-Host, or closed-session capability. Bindings compare\nthis result with the sending session after a call: the same session is an\nordinary reply, while another session is the exporter reached through handoff.\nThe answer comes from the reference's own Host row, with no dial-completion\ncapture window. The returned handle is Host-owned and lives with that session;\ndo not release it here.");
    try emitFn(&b, gpa, "glowcap_host_plan_dial", &.{ "transport", "transport_len", "designator", "designator_len", "direct_addresses_hint", "direct_addresses_hint_len", "posture_policy", "posture_value", "out_plan" }, "Resolve a dial without opening a socket: the transport dispatch, designator\nvalidation, host:port resolution, and peer-id reachability decision, made once here\nfor every binding. transport/designator are the locator's\npieces (from glowcap_host_pending_dial or glowcap_uri_parse_peer);\ndirect_addresses_hint is the locator's direct-addresses hint (NULL/0 = none);\nposture_policy is a GLOWCAP_DIAL_POSTURE_* choosing the peer-id reachability rule,\nwith posture_value the caller's posture under GLOWCAP_DIAL_POSTURE_EXPLICIT.\nOn GLOWCAP_OK *out_plan is filled with views borrowing the caller's buffers; a\nbad locator returns GLOWCAP_ERR_INVALID_ARGUMENT (glowcap_host_last_error\ncarries which). Open the channel the plan names. For a DIAL action, call\nglowcap_host_session_open_pending_dial with its ticket and route index. For\nan explicit dial, pass the locator view to glowcap_host_session_open_dialed_locator.");
    try b.appendSlice(gpa, "\n");
    try emitFn(&b, gpa, "glowcap_host_session_close", &.{ "session", "options", "now_ms" }, "Seal one byte-fed session's application admission and begin or escalate its\nterminal close. now_ms is the embedder's monotonic millisecond reading. The\nshared controller retains the first FINISH deadline while the embedder keeps\nfeeding bytes and draining actions. This closes without releasing the handle.");
    try emitFn(&b, gpa, "glowcap_host_session_close_progress", &.{ "session", "now_ms", "out_state" }, "Apply the current monotonic clock reading to one started session close and write\nits GLOWCAP_LIFECYCLE_* phase. Expired FINISH escalates through CANCEL. CLOSED\nmeans the terminal transport action crossed its retryable delivery boundary; a\ntimed-out close returns GLOWCAP_ERR_TIMEOUT together with CLOSED.");
    try emitFn(&b, gpa, "glowcap_host_session_lifecycle_state", &.{ "session", "out_state" }, "Observe one session's GLOWCAP_LIFECYCLE_* phase without advancing time. CLOSED\nmeans the terminal transport action crossed its retryable delivery boundary while\nthe retained shell remains valid for explicit release. A prior finite grace expiry\nreturns GLOWCAP_ERR_TIMEOUT together with CLOSED.");
    try emitFn(&b, gpa, "glowcap_host_session_release", &.{"session"}, "Release one session: its still-parked far vows break (their FAIL\ncompletions queue inside this call), the node retires it (stranded\nwithdraws fail closed, so SIBLING sessions' vows may break here too), and\nthe shell is freed. NULL is a no-op.\n\nThe handle is valid until the call returns success. Behaviors the release runs\ncan still name it: every verb that needs a live session refuses it with\nGLOWCAP_ERR_CLOSED, and glowcap_host_session_is_open answers zero. Never pass it\nto a call after that return. A refused release changed nothing and keeps the\nhandle valid.\n\nEvery refusal is GLOWCAP_ERR_INVALID_ARGUMENT and keeps the session: a call from\ninside a callback, from the wrong thread, or on a Host a driver loop drives. None\nclears with time, so correct the call and never retry it on a later drain.");
    try emitFn(&b, gpa, "glowcap_host_session_is_open", &.{"session"}, "Nonzero while the session is open: its keyed handshake has completed and nothing, its own Host included, has ended it.");
    try emitFn(&b, gpa, "glowcap_host_session_pressure_abort_flushed", &.{"session"}, "After CLOSE and a successful final write, one if the Host queued a resource\nabort and the adapter took all frames. On TCP, end writes and discard input\nuntil EOF or the original close deadline. Zero otherwise. This does not\nconfirm delivery to the partner.");
    try emitFn(&b, gpa, "glowcap_host_session_profile", &.{ "session", "out_captp_version", "out_codec", "out_features" }, "Read the complete profile this session settled with its partner into the three required GLOWCAP_CAPTP_*, GLOWCAP_CODEC_*, and GLOWCAP_FEATURE_* outputs. Before the keyed handshake opens this returns GLOWCAP_ERR_WOULD_BLOCK; after the CapTP session becomes terminal it returns GLOWCAP_ERR_CLOSED. Failure leaves all outputs untouched.");
    try emitFn(&b, gpa, "glowcap_host_session_transport_name", &.{ "session", "out_name", "out_name_len" }, "Borrow the exact netlayer symbol this session was opened through. Both outputs are required and remain valid until session release. This is local connection metadata, not the partner's signed locator claim.");
    try emitFn(&b, gpa, "glowcap_host_session_trace_id", &.{ "session", "out_id" }, "The id the live trace names this session's rows by (GlowcapTraceEvent's session), so an embedder can annotate the same session a trace consumer is watching. Stable for the session's life and never reused by this host.");

    try emitFn(&b, gpa, "glowcap_host_session_feed", &.{ "session", "frame_in" }, "Feed one inbound frame you read from your own transport (borrowed for the\ncall): behavior callbacks fire and vow completions queue inside, then the\nnode actions the dispatch queued pump and every touched session's outbound\nencodes. \"What a refused feed means\" in the header preamble reads each\nfailure. A session with a sealed channel takes its bytes only through\nglowcap_host_session_feed_bytes or glowcap_host_session_feed_packet, and\nrefuses this call with GLOWCAP_ERR_INVALID_ARGUMENT. Frames behind the one that\nended a session are dropped unread, and that feed succeeds unless the frame\nitself failed. A zero-length frame, with NULL bytes or not, is no codec frame:\nit returns GLOWCAP_ERR_CODEC and aborts the session, as an empty message-framed\npacket does. NULL bytes under a nonzero length is refused\nGLOWCAP_ERR_NULL_POINTER.");
    try emitFn(&b, gpa, "glowcap_host_session_feed_bytes", &.{ "session", "bytes", "len" }, "Feed a byte-stream chunk you read from your own transport (borrowed for the\ncall). The library owns outer framing and the tail: each bare codec frame is\none canonical Syrup byte string (decimal length, colon, body). Split prefixes\nand bodies stay buffered in the session; coalesced byte strings dispatch in\norder, each body exactly as glowcap_host_session_feed. Dispatch pauses at the\nframe that completes the keyed handshake: frames coalesced behind the hello\nwait in the session's tail while you act on the fresh session (publish, fetch),\nand glowcap_host_session_resume_feed feeds them once that post-open authority\nis installed.\n\n\"What a refused feed means\" in the header preamble reads each failure, for the\nwhole chunk: a refusal that took nothing took none of it. Pressure met after any\nof the chunk was served keeps the rest in the session tail and returns success.\nA tail that cannot hold it ends the session with a resource-exhausted abort,\nand also returns success. A declared body over the session's frame cap is\nGLOWCAP_ERR_FRAME_TOO_LARGE; malformed or non-canonical outer syntax is a codec\nerror.");
    try emitFn(&b, gpa, "glowcap_host_session_feed_packet", &.{ "session", "bytes", "len" }, "Feed one transport packet (borrowed for the call). Byte-stream transports pass\narbitrary chunks carrying ADR-0012's outer Syrup byte-string envelope;\nmessage-framed transports pass one bare codec frame per packet. The Host\ntransport profile owns that choice, so embedders do not branch on concrete\ntransport names. A real empty message-framed packet is malformed because it is\nnot a codec frame; use glowcap_host_session_resume_feed to resume retained\nbyte-stream input without supplying new transport bytes.");
    try emitFn(&b, gpa, "glowcap_host_session_resume_feed", &.{"session"}, "Resume input retained by an earlier feed, without treating an empty transport\npacket as new input. Byte-stream sessions may dispatch a held tail; message-\nframed sessions have no hidden tail and no-op. Refused inside a callback.\n\nA failed resume reads as a failed feed does, except that the Host holds the\ninput and you have no bytes to feed again:\n\n- GLOWCAP_ERR_WOULD_BLOCK: the session holds input it can dispatch and has too\n  much output queued. Drain the output and call again.\n- GLOWCAP_ERR_INTERNAL with no last-abort: no memory. Wait\n  GLOWCAP_HOST_MEMORY_RETRY_MS and call again.\n- Any failure with a last-abort: the session has ended, on this input or before\n  it. The code can be GLOWCAP_ERR_CLOSED where a feed of the same bytes names\n  the codec or session failure, so read the cause from the last-abort.\n- GLOWCAP_ERR_CLOSED with no last-abort: the session had already ended, and\n  there is nothing to resume.");
    try emitFn(&b, gpa, "glowcap_host_session_take_packet", &.{ "session", "out_frame", "out_prefix", "prefix_cap", "out_prefix_len" }, "Drain one transport-ready packet. Write\nout_prefix[0..*out_prefix_len] and then the owned out_frame bytes. Byte-stream\nsessions return their canonical outer Syrup prefix; message-framed sessions\nreturn an empty prefix and one bare codec frame. Free out_frame through\nglowcap_managed_frame_release. prefix_cap must be at least\nGLOWCAP_HOST_OUTBOUND_PREFIX_CAP; undersizing is refused before the payload\nleaves the queue. Returns GLOWCAP_OK with outputs set, or\nGLOWCAP_ERR_WOULD_BLOCK with outputs untouched. No behavior runs inside this\ncall. A frame it returns can make room for input the session holds, so drain\nglowcap_host_next_action after taking and before waiting on a write: that drain\nruns the held calls. Refused inside a callback.\nglowcap_host_session_take_outbound states what a failed take means.");
    try emitFn(&b, gpa, "glowcap_host_session_take_outbound", &.{ "session", "out_frame", "out_prefix", "prefix_cap", "out_prefix_len" }, "Drain one transport-ready byte-stream vector. Write\nout_prefix[0..*out_prefix_len] and then the owned out_frame bytes. Clear\nsessions return their canonical outer Syrup prefix; sealed sessions return an\nempty prefix because out_frame is already wire-ready ciphertext. Free out_frame\nthrough glowcap_managed_frame_release. prefix_cap must be at least\nGLOWCAP_HOST_OUTBOUND_PREFIX_CAP; undersizing is refused before the payload\nleaves the queue. Returns GLOWCAP_OK with outputs set, or\nGLOWCAP_ERR_WOULD_BLOCK with outputs untouched. No behavior runs inside this\ncall. A frame it returns can make room for input the session holds, so drain\nglowcap_host_next_action after taking and before waiting on a write: that drain\nruns the held calls. Refused inside a callback.\n\nA take that fails hands over no frame, and what it means is one of four:\n\n- GLOWCAP_ERR_INTERNAL with no last-abort: the handshake message or frame\n  is still queued. Call glowcap_host_memory_progress and take again on\n  FLUSH or after GLOWCAP_HOST_MEMORY_RETRY_MS.\n- The frame of a live session, or one its FINISH still owed, could not be sealed:\n  glowcap_host_session_last_abort names the failure, the frame is lost, and the\n  Host has ended the session. Report\n  GLOWCAP_TRANSPORT_ABANDONED, because no write failed, and\n  glowcap_host_session_transport_closed answers with the Host's failure.\n- GLOWCAP_ERR_NULL_POINTER, GLOWCAP_ERR_INVALID_ARGUMENT, or\n  GLOWCAP_ERR_BUFFER_TOO_SMALL: the call was refused and took nothing.\n- A frame that a session which had already ended does not owe could not be sealed:\n  anything after a CANCEL or the partner's abort, or the op:abort that ends a\n  FINISH. The call returns a failure and records nothing, and the session's end\n  stands. Take again: the next take finds none.\n\nBoth failures with no last-abort ask for the same thing, another take.");
    try emitFn(&b, gpa, "glowcap_host_next_action", &.{ "host", "out_action" }, "Pop the next embedder action into *out_action, or return\nGLOWCAP_ERR_WOULD_BLOCK when none is pending. Queued Host work resumes\nbefore the pop, and a FLUSH first resumes input its session held for outbound\nroom. Both may invoke GlowcapHostBehavior synchronously, as many other calls\ndo, so record the Host with each registered behavior: a context installed\naround chosen calls misses the others. A DIAL carries ticket and route_index\n(borrow the exact pending view with glowcap_host_pending_dial).\nA SETTLE's value and a FAIL's message are host-owned until the NEXT\nglowcap_host_next_action call, which frees them. See the one loop\nrule in the header preamble. On the same Host, a callback or a pump hook\nreceives GLOWCAP_ERR_INVALID_ARGUMENT from this call.\n\nA call that runs out of memory returns GLOWCAP_ERR_INTERNAL before it hands\nout an action. No action or authority is lost. The failure is the Host's and\nno session's, so keep the session whose task ran the drain, with its output.\n\nOne rule covers every retry of a drain that ran out of memory. Wait\nGLOWCAP_HOST_MEMORY_RETRY_MS and make one try, at that\nfixed interval, for as long as the Host lives. An open session puts no bound on\nit and hears nothing of it. A session in its handshake keeps its handshake\ndeadline, and a FINISH its grace. A session whose partner ended its stream, or\nthat ended with its CLOSE still queued, has GLOWCAP_HOST_TRANSPORT_CLOSE_MS\nfrom the first failed drain that found it so. Then close its transport and call\nglowcap_host_session_transport_closed. Report GLOWCAP_TRANSPORT_WRITE_FAILED with\na timed-out close as the caller's error. No other\nsession is touched, and the retries go on for the work that is left.\n\nA DIAL, CANCEL_DIAL or NEED_GIFT_ID stays open in the Host until its answer\nis accepted, and a refused answer commits nothing. glowcap_host_dial_failed\nsettles a DIAL whatever refused its other calls, glowcap_host_gift_id_failed\nsettles a NEED_GIFT_ID, and only glowcap_host_dial_cancelled settles a\nCANCEL_DIAL. A dial call that returns GLOWCAP_ERR_INTERNAL met a lack of memory:\nwait GLOWCAP_HOST_MEMORY_RETRY_MS and make it again. The gift and cancel\nanswers are never refused for memory. Each call names its other refusals.\n\nA session the Host ended is named by its own CLOSE. Held input that cannot\nresume for lack of memory fails no call. On a Host at its memory limit it\nwaits for room. Otherwise it ends its session,\nglowcap_host_session_last_abort names OutOfMemory, EventServeOutOfMemory or\nStreamTailOutOfMemory, and that session's CLOSE follows.");
    try emitFn(&b, gpa, "glowcap_host_pump_drain", &.{ "host", "hooks", "out_acted", "out_yielded" }, "Opt-in convenience drain over glowcap_host_next_action (ADR-0022). Still pops through the pull-queue internally; does not replace\nit. hooks may be NULL (every action is discarded). *out_acted is 1 when any\narm reported progress (optional, may be NULL). *out_yielded is 1 when the\nfinite Host scheduler requested another embedder turn (optional, may be NULL);\nreturn to the reactor before draining again. Resuming work may invoke\nGlowcapHostBehavior synchronously before an action hook runs. A behavior finds\nits Host as glowcap_host_next_action describes, never from this call. A pop\nthat fails ends the drain with the code and last error glowcap_host_next_action\nreports, and the actions already handed to hooks stay handled. A hook that\nrefuses ends it with the hook's own code. Its action goes first on retry,\nexcept that a final memory pressure drain puts relief ahead of a refused\nDIAL. No action is lost either way and neither failure is a session's,\nso drain again. glowcap_host_next_action states when, and what bounds the\nretry. Inside a hook, the same Host refuses glowcap_host_next_action,\nglowcap_host_pump_drain, and glowcap_host_release. See GlowcapHostPumpHooks.");
    try emitFn(&b, gpa, "glowcap_host_dialed", &.{ "host", "ticket", "route_index", "session", "out_adopted" }, "Report a DIAL attempt's success with a session driven open over its route.\nIf glowcap_host_session_open_pending_dial associated a session with this route,\nthe report must name that session. A matching route with an incomplete\nhandshake returns GLOWCAP_ERR_WOULD_BLOCK. *out_adopted is one when this route\nwon the logical dial and zero when another route already won or the attempt was\nnot running; the executor must close and release an unadopted session. A non-OK\nreturn consumes neither attempt nor session and leaves *out_adopted as the\ncaller set it.\n\nA refused report commits nothing. GLOWCAP_ERR_WOULD_BLOCK means the\nhandshake is unfinished: report again once the session is open. If the session\nends first, its CLOSE says so. GLOWCAP_ERR_INTERNAL clears with time, as\nglowcap_host_next_action states. After any other refusal, or a session that\nended, close and release the session and report glowcap_host_dial_failed.");
    try emitFn(&b, gpa, "glowcap_host_dial_failed", &.{ "host", "ticket", "route_index", "failure", "reason", "reason_len" }, "Report one DIAL attempt's failure. failure must be a GLOWCAP_ROUTE_FAILURE_* constant. Unknown values are refused.\nOnly a route with no configured transport may use TRANSPORT_UNAVAILABLE. Strong identity\nroutes maintain their bounded race before ordered weak fallbacks begin; waiters\nbreak only after every eligible route fails. The terminal cause names unavailable\ntransports only when every accepted failure did. A stale or non-running attempt\nis a no-op success. GLOWCAP_ERR_INTERNAL means no memory to queue the next\nroute. The attempt is still open, so report it again as glowcap_host_next_action\nstates.");
    try emitFn(&b, gpa, "glowcap_host_dial_cancelled", &.{ "host", "ticket", "route_index" }, "Acknowledge that a CANCEL_DIAL attempt's physical operation has stopped and its\nexecutor state can be released. Host close remains pending until this report.\nIt takes no memory, and only misuse refuses it. A dial report that returned\nGLOWCAP_OK does not stand in for it.");
    try emitFn(&b, gpa, "glowcap_host_provide_gift_id", &.{ "host", "ticket", "gift_id", "gift_id_len" }, "Answer a NEED_GIFT_ID action with 32 caller-drawn random bytes: the host\noriginates the claimed handoff and this call flushes its legs, exporter\nfirst. A handoff that fails here breaks its answer. One sent without an answer\nrecords its cause as handoff.gift in the failure journal of the Host's Context,\nand the call returns GLOWCAP_OK. Without a Context the call returns that cause.\nSo GLOWCAP_ERR_INTERNAL means the ticket has settled, and no refusal clears\nwith time. A misused call or a malformed id leaves the ticket pending, and\nglowcap_host_gift_id_failed settles it. A stale ticket is a no-op success.");
    try emitFn(&b, gpa, "glowcap_host_gift_id_failed", &.{ "host", "ticket" }, "Report that a NEED_GIFT_ID action could not obtain or provide entropy. The\nclaimed handoff settles broken instead of retaining a ticket the embedder has\nalready consumed. With no answer to break, the failure is recorded as\nhandoff.gift in the failure journal of the Host's Context, and the call returns\nGLOWCAP_OK. Without a Context the call returns that failure, and the ticket has\nsettled all the same. Only misuse refuses the call. A stale ticket is a no-op\nsuccess.");

    try emitFn(&b, gpa, "glowcap_host_session_publish", &.{ "session", "name", "name_len", "behavior", "ctx", "free", "out_ref" }, "Publish a hosted object a partner on this session can fetch by name (a\nswiss-number). The Host Vat owns the object; this session selects its first\nPort projection. Releasing that session does not run free. On success, free,\nif non-NULL, runs exactly once at Host teardown; a failed construction runs it\nafter this call takes ownership. *out_ref receives one owned retain.\nRelease it through glowcap_host_ref_release. The name stays bound. Refused\ninside a callback (ctx stays yours on a null-pointer or reentry refusal).");
    try emitFn(&b, gpa, "glowcap_host_session_spawn", &.{ "session", "behavior", "ctx", "free", "out_ref" }, "Spawn a hosted object in the Host Vat and create its first projection on this\nsession, without a fetchable name. It becomes reachable once a reply or\nargument carries the opaque Host-scoped capability written to *out_ref. That\nreference is one owned retain, released through glowcap_host_ref_release. free,\nif non-NULL, runs exactly once: after a failed construction, when the actor is\ncollected because no retain and no partner holds it, or at Host release.");
    try emitFn(&b, gpa, "glowcap_host_spawn", &.{ "host", "behavior", "ctx", "free", "out_ref" }, "Spawn a hosted actor and adopt its first root into an owned Host reference.\nNo session, alias or wire export is created. Release the returned reference\nthrough glowcap_host_ref_release. ctx/free follows glowcap_host_publish: null\nand reentry refusals leave ctx yours; after admission free runs exactly once\non failure, final actor collection or Host release.");

    try emitFn(&b, gpa, "glowcap_host_publish", &.{ "host", "name", "name_len", "behavior", "ctx", "free" }, "Publish one hosted object in the Vat owned by this Host and bind name as its\nhost-wide alias. Fetch lazily projects the actor onto the requesting Port; a\ndeposited gift retains the exact actor and never consults the alias at\nwithdrawal. The publication row owns ctx: free, if non-NULL, runs exactly once, at\nglowcap_host_release on success or before this returns on any non-OK outcome\n(the null-pointer and reentry refusals touch nothing and leave ctx yours).\nAll-or-nothing over this call's own work: registration failure discards the\nfresh actor and frees ctx, so a retry starts with no partial alias or projection.");
    try emitFn(&b, gpa, "glowcap_host_unpublish", &.{ "host", "name", "name_len" }, "Remove the host-wide alias name. Discovery-only, alias-only: a later fetch of\nthe name misses on every session, while capabilities already issued, live Port\nprojections, and deposited gifts keep naming the exact actor, which stays in\nthe Host's Vat until glowcap_host_release. An absent alias returns\nGLOWCAP_ERR_NOT_FOUND, so a typo is loud instead of an idempotent no-op. A name\nin the reserved durable namespace is refused INVALID_ARGUMENT: minted durable\npublications leave through glowcap_host_remove_durable.");
    try emitFn(&b, gpa, "glowcap_host_publish_durable", &.{ "host", "entropy", "entropy_len", "behavior", "ctx", "free", "out_swiss", "swiss_cap" }, "Publish one hosted object under a freshly minted durable swiss name: a\nreserved-prefix namespace mutable aliases structurally cannot enter,\nunpredictable, never reassigned, and removable only through\nglowcap_host_remove_durable. entropy supplies exactly GLOWCAP_HOST_DURABLE_ENTROPY_LEN caller-drawn\nrandom bytes (the embedder owns the entropy boundary, as for gift ids). The minted\nswiss is written into out_swiss (swiss_cap of at least GLOWCAP_HOST_DURABLE_SWISS_LEN, or\nBUFFER_TOO_SMALL and nothing published) and the written length is returned.\nctx/free follow glowcap_host_publish's ownership exactly: null-pointer\nand reentry refusals leave ctx yours; after admission free runs exactly once,\nincluding on the entropy-length and BUFFER_TOO_SMALL refusals. The core stores no\nregistry across processes: preserve the entropy and republish the actor with\nthe same bytes at startup to reproduce the sturdyref; losing either makes the\nold name miss, fail-closed.");
    try emitFn(&b, gpa, "glowcap_host_publish_reference", &.{ "host", "reference", "entropy", "entropy_len", "out_swiss", "swiss_cap" }, "Publish an already-held local capability under a durable name. The\npublication retains its own root; the caller's reference stays owned by\nthe caller on success and failure. Entropy and output use the same bounds\nas glowcap_host_publish_durable. Foreign capabilities are refused.");
    try emitFn(&b, gpa, "glowcap_host_remove_durable", &.{ "host", "swiss", "swiss_len" }, "Remove a minted durable publication: the old sturdyref misses from now on,\nwhile capabilities already issued and deposited gifts keep the exact actor. A\nswiss outside the durable namespace returns INVALID_ARGUMENT (mutable aliases\nleave through glowcap_host_unpublish); an unknown durable name returns\nGLOWCAP_ERR_NOT_FOUND.");

    try emitFn(&b, gpa, "glowcap_host_session_fetch", &.{ "session", "name", "name_len", "out_vow" }, "Fetch the partner capability published as name, minting a host vow whose id\nlands in *out_vow; the outcome arrives as that vow's SETTLE or FAIL action.\nA fulfilled far capability settles ALREADY enrolled under a node-unique\ntoken, recorded before the completion is queued, so a reply that\nimmediately re-gifts it routes to the right exporter. Refused inside a\ncallback.");
    try emitFn(&b, gpa, "glowcap_host_session_enliven", &.{ "session", "sturdyref_uri", "sturdyref_uri_len", "out_vow" }, "Enliven the complete canonical persistent sturdyref URI (ADR-0007), minting\na host vow whose id lands in *out_vow; the live reference arrives as that\nvow's SETTLE action. The URI form is independent of the selected session's\nnegotiated profile. Its transport and designator must match that session\nbefore the swiss namespace is consulted or wire traffic is emitted. A\ndedup-cache hit settles before this returns; a fresh enliven rides\nbootstrap-fetch. Refused inside a callback.");

    try emitFn(&b, gpa, "glowcap_host_enliven", &.{ "host", "sturdyref_uri", "sturdyref_uri_len", "out_vow" }, "Select-or-dial enliven of a canonical persistent sturdyref URI (ADR-0007):\na concrete locator uses a live session already dialed for it when one is\navailable. Otherwise the Host can reuse an open exporter, join a staged\ndial for the same route plan, or stage a new dial. Reporting a reached\nexporter with glowcap_host_dialed starts or joins its fetch. Reporting\nroute exhaustion with glowcap_host_dial_failed breaks the waiting vows.\nIf a concrete locator has a dialed session that is still handshaking,\nthe Host can join a matching dial only if that dial opened the session.\nOtherwise the call returns GLOWCAP_ERR_WOULD_BLOCK while another plan's\nstaged dial serves the same peer or a session reaching the peer is still\nhandshaking, finishing, or cancelling. Each refusal commits nothing and\nclears when that dial settles or that session opens or terminates. The host vow id lands in *out_vow and its outcome arrives as that\nvow's SETTLE or FAIL action. A staged dial surfaces as a\nGLOWCAP_HOST_ACTION_DIAL: borrow it with glowcap_host_pending_dial and\nanswer it with glowcap_host_dialed / glowcap_host_dial_failed as for a\nhandoff redeem. Releasing a vow while it waits on a dial removes only that waiter.\nAlternate profile spellings use glowcap_host_enliven_for_version.\nRefused inside a callback.");
    try emitFn(&b, gpa, "glowcap_host_enliven_for_version", &.{ "host", "captp_version", "sturdyref_uri", "sturdyref_uri_len", "out_vow" }, "The same Host-level select-or-dial enliven, parsing the sturdyref's swiss authority under the explicit GLOWCAP_CAPTP_* version that defined its spelling. Use this when the sturdyref arrived over a session whose settled version differs from the Host preference. Invalid versions are refused before any authority or dial state changes.");
    try emitFn(&b, gpa, "glowcap_host_fetch_at", &.{ "host", "locator", "name", "name_len", "out_vow" }, "Fetch a named publication at a typed peer locator through this Host's configured profile. Session selection, dial joining and GLOWCAP_ERR_WOULD_BLOCK follow glowcap_host_enliven. An id/via locator is expanded by the Host's Node into its bounded authenticated route schedule. The caller names no CapTP version or codec. The host vow id lands in *out_vow and settles through the ordinary action queue. The locator and name are borrowed for this call; staged work retains its own copy. Refused inside a callback.");
    try emitFn(&b, gpa, "glowcap_host_session_listen", &.{ "session", "target", "out_vow" }, "Listen on a far capability this session holds (CapTP op:listen), minting a\nhost vow whose id lands in *out_vow; the listen notification arrives as that\nvow's SETTLE or FAIL action. In 1.0, the target may be a far promise or live\nfar object; a live object answers immediately. In glowcap-next, the target\nmust be a far promise because shortening and settling are promise-only. A\nre-gifted promise routes to its exporter session transparently, and a give in\nthe settlement auto-redeems exactly as a fetch's would. The vow is plain: a\nlisten makes no claim the result is a capability. Legal inside a callback.");
    try emitFn(&b, gpa, "glowcap_host_session_resolve", &.{ "session", "target", "out_reference", "out_vow" }, "Resolve an opaque capability. An object returns one owned application retain\nin *out_reference and zero in *out_vow, without wire traffic. Release that\nretain with glowcap_host_ref_release. A promise returns a zero reference and\na settlement vow in *out_vow; its SETTLE/FAIL may carry any value. Inline\nhandoffs redeem through the Host. All pointers are required; outputs change\nonly on success. Legal inside a callback.");

    try emitFn(&b, gpa, "glowcap_host_send", &.{ "host", "target", "verb", "verb_len", "args", "args_len", "out_vow" }, "Eventual-send through this Host without borrowing a network session. The\nactual target determines its local or foreign home. Input values borrow\nthis call; the existing queue owns their copies and capability retains.\nThe returned vow is await-only and settles through Host actions. Releasing\nits observer does not cancel admitted work. Refused inside a callback;\nturn_send owns that turn's transactional delivery instead.");
    try emitFn(&b, gpa, "glowcap_host_session_send", &.{ "session", "target", "verb", "verb_len", "args", "args_len", "out_vow" }, "Eventual-send to an opaque Host-scoped target and mint a host vow for the\nanswer; the outcome arrives as that vow's SETTLE or FAIL action. The Host\nchooses local delivery or the owning exporter session. A target or nested\nargument from another Host, or a retired identity, is refused rather than\nbeing interpreted as a wire position. verb/args are borrowed; the host copies\nwhat it queues. (NULL, 0) invokes positionally. A non-null verb contributes one leading\nsymbol, even with length zero. Null with nonzero length is refused. Legal inside a callback (the send\nencodes when the enclosing call unwinds).");
    try emitFn(&b, gpa, "glowcap_host_tell", &.{ "host", "target", "verb", "verb_len", "args", "args_len" }, "Notification through the target's actual home, with no reply or vow. Input\nvalues borrow this call; the owning queue retains admitted work. Refused\ninside a callback, where turn_tell owns transactional delivery.");
    try emitFn(&b, gpa, "glowcap_host_session_tell", &.{ "session", "target", "verb", "verb_len", "args", "args_len" }, "Fire-and-forget eventual-send: glowcap_host_session_send with no answer and no\nvow. Same routing, refusals, and selector-presence contract.");
    try emitFn(&b, gpa, "glowcap_host_vow_send", &.{ "host", "vow", "verb", "verb_len", "args", "args_len", "out_vow" }, "Promise pipelining: eventual-send to a host vow before it resolves, minting a\nnew vow for this call's own answer. A local vow (a NEAR send's answer) has no\nwire answer to pipeline against and is refused GLOWCAP_ERR_INVALID_ARGUMENT\n(NotPipelineable); an unknown vow reports GLOWCAP_ERR_NOT_FOUND. The\nselector-presence contract is glowcap_host_session_send's.");
    try emitFn(&b, gpa, "glowcap_host_vow_tell", &.{ "host", "vow", "verb", "verb_len", "args", "args_len" }, "Fire-and-forget promise-pipelined send: glowcap_host_vow_send with no answer\nand no returned vow. Same target, argument, and selector-presence contract.");
    try emitFn(&b, gpa, "glowcap_host_vow_release", &.{ "host", "vow" }, "Release one public Host vow. Settlement does not consume the handle: until\nthis call succeeds it remains a valid promise-pipeline target, including after\na fast peer has resolved it. Releasing a far answer emits op:gc-answers; a local\nanswer only drops its Host observer. A row already retired with its session is\na wire-free success. A refusal consumes nothing, and\nglowcap_host_ref_release states which refusals to retry, and that a callback\nmay not release a vow. Single-thread affinity applies: finalizers park the id for the owning runtime\nloop rather than calling this directly.");
    try emitFn(&b, gpa, "glowcap_host_vow_capability", &.{ "host", "vow", "out_reference" }, "A public Host vow as a capability (ADR-0068): one application retain lands in\n*out_reference, released with glowcap_host_ref_release. Passed as a send\nargument it travels as a promise this Host exports and settles when the vow\ndoes, in any state the vow is in until its handle is released: a settled\nvow's promise settles to the completion the Host kept, breaks when that\ncompletion names a capability released since, and a broken one breaks the\nreceiver's promise with its reason. A partner receives that exported promise,\nnever this Host's open answer. The same vow asked twice is one capability\nretained once more. A vow for a send between two actors of this Host\npasses on the same way, as a promise no session's close ends. An unknown\nvow reports GLOWCAP_ERR_NOT_FOUND. Legal inside a callback.");
    try emitFn(&b, gpa, "glowcap_host_vow_index", &.{ "host", "vow", "index", "out_vow" }, "Pipeline an op:index projection against a far host vow, minting a new vow for\nthe projected element. Same local-vow and unknown-vow refusals as\nglowcap_host_vow_send; an index above INT64_MAX is refused\nGLOWCAP_ERR_INVALID_ARGUMENT (the wire index is a signed integer).");
    try emitFn(&b, gpa, "glowcap_host_vow_untag", &.{ "host", "vow", "tag", "tag_len", "out_vow" }, "Pipeline an op:untag projection against a far host vow, minting a new vow for\nthe unwrapped payload (a single-value Tagged unwraps to that value; a\nvariadic one to its value list). tag is borrowed.");
    try emitFn(&b, gpa, "glowcap_host_vow_get", &.{ "host", "vow", "field", "field_len", "out_vow" }, "Pipeline an op:get projection against a far host vow, minting a new vow for\nthe named Struct field. Same local-vow and unknown-vow refusals as\nglowcap_host_vow_send; field is borrowed.");

    try emitFn(&b, gpa, "glowcap_host_set_trace", &.{ "host", "callback", "ctx" }, "Install (or clear, with a NULL callback) the live trace: the host reports\nits own session opens, every message's verb in both directions, and session\ncloses through callback, on the host's one thread. Views in the event are\nborrowed for the call. The callback must call no host-driving verb.");
    try emitFn(&b, gpa, "glowcap_host_set_trace_queue", &.{ "host", "capacity", "payload_cap" }, "Install (or clear, with a zero capacity) the drained live trace: the host\ncaptures each fact into a fixed ring of capacity records, each holding up to\npayload_cap bytes of that record's strings, and the embedder pops them with\nglowcap_host_next_trace. This is the route for an embedder that cannot hand\nthe library a function pointer. Nothing here grows: a full ring drops the\nnewest record and reports the count on the next one it captures, so tracing\nnever makes the protocol wait.");
    try emitFn(&b, gpa, "glowcap_host_next_trace", &.{ "host", "out_event" }, "Pop the oldest captured trace record into out_event. Its string views point\ninto the queue and stay valid until the next glowcap_host_next_trace call or\nuntil glowcap_host_set_trace_queue replaces the queue, the same borrow\nglowcap_host_next_action carries. The record keeps its slot until then. Returns\nGLOWCAP_ERR_WOULD_BLOCK when nothing is captured, so an embedder drains in a\nloop until it sees that code.");
    try emitFn(&b, gpa, "glowcap_host_resolver_fulfill", &.{ "host", "resolver_id", "value" }, "Settle a resolver vow fulfilled with one capability-free value (a value\nnaming a capability refuses whole; owning-thread capability values use\nresolver_fulfill_value instead). Top-level: refused inside a callback; the\nsettle runs the deferred answers and pumps the sessions they dirtied. A\nsuccessful settle consumes the resolver; preparation failure is retryable.\nA consumed resolver refuses a second settle as INVALID_ARGUMENT, and an id\nthis host never minted refuses as NOT_FOUND.");
    try emitFn(&b, gpa, "glowcap_host_resolver_fulfill_value", &.{ "host", "resolver_id", "value" }, "Fulfill a deferred answer with an owning-thread application value.\nCapabilities are projected in the original caller session, using ordinary\nhandoff staging for foreign authority. Failed preparation preserves the\nresolver for retry. Top-level and\nconsume-on-success, like resolver_fulfill. Plain worker/mailbox data continues\nto use resolver_fulfill.");
    try emitFn(&b, gpa, "glowcap_host_resolver_break", &.{ "host", "resolver_id", "message", "message_len" }, "Settle a resolver vow broken with a diagnostic borrowed for the call. The\nsame top-level, consume-on-success contract as\nglowcap_host_resolver_fulfill.");
    try emitFn(&b, gpa, "glowcap_host_resolver_abandon", &.{ "host", "resolver_id", "message", "message_len" }, "Abandon a deferred answer, top-level. A resolver already consumed by\nsession teardown or settlement is complete cleanup. The\nrule of glowcap_host_ref_release covers a negative result. GLOWCAP_ERR_INTERNAL\n(no memory) clears with time and keeps the resolver, so abandon it again later.\nNo other result clears: an unminted id is GLOWCAP_ERR_NOT_FOUND, and a call\ninside a callback is GLOWCAP_ERR_INVALID_ARGUMENT. Nothing is sent before this\nreturns, so it never returns GLOWCAP_ERR_WOULD_BLOCK.");
    try emitFn(&b, gpa, "glowcap_host_turn_session", &.{ "turn", "out_session" }, "Borrow the session that delivered this callback turn: the one whose Port\ncarried it, or the one an in-Host forwarder such as a Loam endpoint continued\nacross a local hop. Work the application itself originated succeeds with a\nnull session. A nonnull handle is Host-owned and lives with that session; do\nnot release it. This identifies the arriving connection without\nreconstructing delivery state outside the core.");
    try emitFn(&b, gpa, "glowcap_host_turn_forward", &.{ "turn", "target", "verb", "verb_len", "args", "args_len", "out_reply" }, "From inside a behavior callback, forward this turn's call to an opaque\nHost-scoped target and let this object's own answer settle on the forwarded\nresult. This is the caretaker/attenuator primitive. The Host resolves the target and\nevery nested capability; a stale or foreign-Host identity is refused. In an\neventual or wire-served turn the real answer rides the forwarded vow,\n*out_reply gets a void placeholder, and the vat ignores *out_reply after you\nreturn: whatever it holds then neither fails the turn nor lowers a reference.\nIn a near-call turn *out_reply gets the target's real reply, which the vat\nreads as this behavior's own. Pass your behavior's own out_reply and return\nGLOWCAP_OK. The written reply is BORROWED and valid until the next turn verb\nor drive on this host.\nThe selector-presence contract is glowcap_host_session_send's.");
    try emitFn(&b, gpa, "glowcap_host_turn_has_answer", &.{ "turn", "out_has_answer" }, "Write 1 to *out_has_answer when the call that runs this turn carries an\nanswer, or 0 for a tell. The turn is left as it was, so a behavior can refuse\na tell before it defers anything. A turn that has already deferred or\nforwarded its answer still reports 1. Refusal zeros the output. A near call,\nwhose reply returns with the behavior, is refused as glowcap_host_turn_defer\nrefuses it.");
    try emitFn(&b, gpa, "glowcap_host_turn_defer", &.{ "turn", "out_resolver_id" }, "Atomically defer this turn's answer onto a fresh resolver vow (ADR-0014).\n*out_resolver_id receives the one-shot settle authority used by\nglowcap_host_resolver_fulfill / _break. All rows and the forward listener are\nreserved before publication, so refusal leaves no live resolver and no\nforwarded effect. The behavior returns normally after success; its return\nvalue resolves nothing once the turn is deferred.");
    try emitFn(&b, gpa, "glowcap_host_turn_defer_if_answer", &.{ "turn", "out_resolver_id" }, "Defer an answered call; a tell succeeds with zero and creates no resolver.\nNonzero IDs carry the same one-shot authority as glowcap_host_turn_defer.\nRefusal zeros the output and leaves the current turn unchanged.");
    try emitFn(&b, gpa, "glowcap_host_turn_send", &.{ "turn", "target", "verb", "verb_len", "args", "args_len", "out_vow" }, "From inside a behavior callback, eventual-send to target and mint a Host\nvow for the answer. Trusted local callbacks use the target's actual local\nor foreign home; wire callbacks use their Session routing. Local public\nvows settle through Host actions and support release, without a wire\npipeline or raw wire listener. Delivery commits with the enclosing turn.\nThe selector-presence contract is glowcap_host_session_send's.");
    try emitFn(&b, gpa, "glowcap_host_turn_tell", &.{ "turn", "target", "verb", "verb_len", "args", "args_len" }, "From inside a behavior callback, fire-and-forget eventual-send:\nglowcap_host_turn_send with no answer and no vow. Same selector-presence contract.");
    try emitFn(&b, gpa, "glowcap_host_turn_spawn", &.{ "turn", "behavior", "ctx", "free", "out_ref" }, "From inside a behavior callback, spawn a hosted object in the Host Vat and\ncreate its first projection on the Port that delivered this turn. This is how a\nserved factory mints a capability it replies with (a task board's create, a\ncaretaker wrapping a target), the turn-time form of\nglowcap_host_session_spawn, with the same reference and free contract. *out_ref\nis ready to ride this turn's own reply.");
    try emitFn(&b, gpa, "glowcap_host_turn_break", &.{ "turn", "message", "message_len" }, "From inside a behavior callback, break this turn's own answer with message.\nThis is how a behavior refuses with a diagnostic, since a non-OK return settles the\nanswer broken with only a generic reason. A wire answer breaks inside this\ncall; a local eventual answer breaks when its turn unwinds. A tell has\nno answer, so the Host's Context keeps the message for\nglowcap_context_next_failure. Leave out_reply untouched and return GLOWCAP_OK from the behavior, whose return value then resolves\nnothing. This verb takes no code. A behavior that returns a non-OK code after\nit keeps message, drops the sends its turn made, and gives a tell's record\nthat code. message is borrowed and copied.");

    try emitFn(&b, gpa, "glowcap_host_ref_retain", &.{ "host", "ref", "out_reference" }, "Own another application occurrence of a live capability on its owning Host.\nOn success *out_reference names the same opaque identity with one independent\nretain, released through glowcap_host_ref_release. Failure leaves the output\nand existing retains unchanged. The Host must still admit application work.\nNo inspection, remote call or wire export occurs. Legal inside a callback.");
    try emitFn(&b, gpa, "glowcap_host_ref_release", &.{ "host", "ref", "delta" }, "Release delta application retains on one opaque Host capability. The Host\nresolves the owning session and emits any required op:gc-exports itself; the\ncaller never pairs a capability with a session-local wire position. If that\nsession already closed, its already-issued application units remain releaseable\nas wire-free success. Once its transport is reported closed, a send, tell, or\nlisten naming the reference returns GLOWCAP_ERR_CLOSED. Once the session is\nreleased, retaining it does too, and as an argument it is stale. A fully\nreleased or foreign-Host identity is refused. OK consumes the release; any later\npump cleanup failure becomes typed session close and must not invite a duplicate\nrelease. Single-thread affinity applies: never call this from a finalizer\nthread.\n\nOne rule covers a negative result here, from glowcap_host_vow_release and from\nglowcap_host_session_release. GLOWCAP_ERR_INTERNAL (no memory) and\nGLOWCAP_ERR_WOULD_BLOCK (the session's output is full) clear with time: keep the\noccurrence and release it again later. No other result clears, so record it once\nand drop the occurrence. Never retry it, and never return it from another\ncall. A session's release takes no memory and sends nothing, so it returns neither\ncode and is never retried.\n\nA reference may be released inside a callback, and its message leaves when the\nenclosing call unwinds. A vow and a session may not: that is\nGLOWCAP_ERR_INVALID_ARGUMENT and releases nothing, so release them after the\ncallback returns.");
    try emitFn(&b, gpa, "glowcap_host_session_published_ref", &.{ "session", "name", "name_len", "out_ref" }, "Look up name on the session first, then among Host aliases. Return\nGLOWCAP_ERR_NOT_FOUND when neither has it. Each success writes one owned\nretain to *out_ref, even for repeated looks at the same actor. Release it\nthrough glowcap_host_ref_release.");
    try emitFn(&b, gpa, "glowcap_host_session_break_far_vows", &.{ "session", "message", "message_len" }, "Break every far vow currently parked on session, queueing each vow's FAIL\ncompletion inside this call with the partner's retained abort diagnostic when\none arrived and message otherwise. The session remains open to later work; use\nglowcap_host_session_transport_closed when the byte channel is gone.");
    try emitFn(&b, gpa, "glowcap_host_session_transport_closed", &.{ "session", "message", "message_len", "transport_end", "frames_unwritten", "out_outcome" }, "Report that this session's transport is gone, and learn which failure the\nsession ended with. The Host seals session admission, retires its routing\nauthority, and queues each pending far vow's FAIL completion inside this call,\nusing the partner's retained abort diagnostic when one arrived and message\notherwise.\n\ntransport_end says how the transport ended:\n\n- GLOWCAP_TRANSPORT_ENDED: the partner ended its stream. Feed every byte it\n  carried first: the Host judges only the bytes it was given. That includes\n  bytes a feed refused with GLOWCAP_ERR_WOULD_BLOCK or for lack of memory, and\n  a tail held behind the hello, which glowcap_host_session_resume_feed serves. Then drain actions and finish the\n  writer.\n- GLOWCAP_TRANSPORT_READ_FAILED: a read failed.\n- GLOWCAP_TRANSPORT_WRITE_FAILED: a write failed. A caller whose read and write\n  both failed, or whose deadline closed the transport, reports this one.\n- GLOWCAP_TRANSPORT_ABANDONED: the caller let go of a transport that had not\n  failed, also after a refused feed or a failed take. This abandons what the\n  session still held, as a CANCEL does, except the output a FINISH promised to\n  send. It needs no close first.\n\nframes_unwritten counts the frames and packets the caller took from\nglowcap_host_session_take_outbound or glowcap_host_session_take_packet and has not finished writing. A caller\nthat buffers counts every frame it has not flushed to the transport. A take that\nfailed gave it no frame to count.\n\nGLOWCAP_OK says the report was accepted, the session is retired, and\n*out_outcome names its end. The caller keeps its own transport error, which\nthe Host never sees, and needs no state of its own to place it:\n\n- GLOWCAP_SESSION_END_CLEAN: no failure. Drop a read error.\n- GLOWCAP_SESSION_END_TRANSPORT: the caller's transport error is the session's.\n- GLOWCAP_SESSION_END_TRANSPORT_DISCARDED: so is it here, and the discard\n  glowcap_host_session_last_abort names is its consequence.\n- GLOWCAP_SESSION_END_SESSION: the session's error is the one\n  glowcap_host_session_last_abort names. A transport error of the caller's is\n  its consequence.\n\nThe first of these rules that applies decides:\n\n1. The Host ended the session for its own failure, such as a refused frame, a\n   frame it could not seal, or no memory for held input: SESSION. Nothing later\n   changes this answer or its cause, a FINISH that runs out of its grace included.\n2. The caller abandoned the transport: CLEAN, or SESSION when a FINISH within its\n   grace still owed output.\n3. The session discards received input or queued output: SESSION after\n   GLOWCAP_TRANSPORT_ENDED, otherwise TRANSPORT_DISCARDED.\n4. A write failed: TRANSPORT.\n5. A read failed: TRANSPORT, unless something had already closed the session. Then\n   it is CLEAN: the application closed the session or its Host with a FINISH or a\n   CANCEL, the partner's op:abort had ended it, or the Host had dropped it as its\n   second session with that partner or as one opened only for a handoff that\n   failed. A frame still in flight is decided by its own write.\n6. Otherwise CLEAN.\n\nThe Host sees whether an ended stream stopped inside a frame, so a caller\nreports GLOWCAP_TRANSPORT_ENDED and need not check. While nothing has closed\nthe session, a stream cut there is a failed read whose error the Host names: the\noutcome is SESSION, the last-abort name is TruncatedFrame, and a discard is its\nsecondary error. Once something has closed the session the partial frame counts\nfor nothing.\n\nThe last-abort name of a discard is ReceivedInputDiscarded for received input\nthe application never saw, or QueuedOutputDiscarded. When both are discarded\nthe input is the cause and the output its secondary error. Input counts only\nwhile nothing has closed the session. Output is what the Host still holds for\nthe partner and the unwritten frames. It counts on an open session, and through\na FINISH of the session or the Host. It does not count in a handshake, after a\nCANCEL, or after a FINISH that ran out of its grace. A frame the partner is not\nowed is no discard, queued or unwritten: the op:abort that ends a FINISH, and an\nop:gc-exports or op:gc-answers, whose tables end with the session. Count such\nframes like any other, because the Host knows which they are.\n\nA partner's op:abort is no failure of this side:\nglowcap_host_session_partner_abort reads its reason. A partner that ends its\nstream before the session opened, and not inside a frame, leaves a CLEAN end, and\nglowcap_host_session_is_open is still zero, so an opener reports the closed\nconnection itself.\n\nA repeated report of the same end returns the same outcome. Refused arguments, a\ncall from inside a callback, and a call from the wrong thread retire nothing and\nleave *out_outcome as it was. Memory remains owned until\nglowcap_host_session_release.");
    try emitFn(&b, gpa, "glowcap_host_session_set_exporter_location", &.{ "session", "locator" }, "Record the exporter locator to embed in gives whose exporter is session, overriding the session record. Null clears the override; otherwise the Host validates and clones the borrowed locator view.");
    try emitFn(&b, gpa, "glowcap_host_session_last_abort", &.{ "session", "out" }, "Read the failure recorded on this session into *out (the shared\nGlowcapLastAbort layout; byte views process-static, never freed). Returns\nGLOWCAP_OK when one has been recorded, or GLOWCAP_ERR_WOULD_BLOCK when none has.\nThe code of a failed call names the failure's family; this names the member.\n\nThe failure that ended the session is the cause, and any other is counted as\nsecondary, whichever came first. After a failed feed, resume or take it says\nwhether that call ended the session, as each of them states. Once the transport\nis reported, glowcap_host_session_transport_closed says whose failure it is: one\ncan stand beside a CLEAN end, when something failed after another cause had\nclosed the session, such as a cleanup, and it is then no error of the session.");
    try emitFn(&b, gpa, "glowcap_host_session_partner_abort", &.{ "session", "out_kind_name", "out_kind_name_len", "out_msg", "cap", "out_len" }, "Read the PARTNER'S retained op:abort: the abort kind's wire name (a\nprocess-static view, e.g. \"ProtocolError\") into\n*out_kind_name / *out_kind_name_len, and up to cap bytes of its bounded\ndiagnostic into out_msg, with the retained length in *out_len. Returns\nGLOWCAP_ERR_WOULD_BLOCK when no partner abort has arrived. Any out-pointer\nmay be NULL to skip that piece.");

    try emitDoc(&b, gpa,
        \\The partner identity this session's handshake proved: the partner's session
        \\public key, the location designator it signed, and the verbatim
        \\<ocapn-peer> record those came from.
        \\
        \\This answers "who am I talking to" without taking the partner's word for
        \\it. A keyed op:start-session carries an Ed25519 signature over the
        \\partner's own <my-location> record, and the engine verifies that
        \\signature before the session opens and before any of these bytes are
        \\learned. The signed span covers the whole location record, so designator
        \\is bound to session_key by the same signature. An application can require
        \\that a locator a caller CLAIMS names the key that caller actually proved,
        \\and refuse a mismatch.
        \\
        \\Views are session-owned. The bytes are written once when the partner's
        \\handshake half arrives and are never rewritten, so they stay valid until
        \\glowcap_host_session_release, or until the host is torn down.
    );
    try E.emitStruct(&b, gpa, Spec.c.GlowcapPartnerIdentity, "GlowcapPartnerIdentity", &.{
        "The partner's session public key. Always present on GLOWCAP_OK.",
        "",
        "The designator the partner signed, or NULL when its location carried none.",
        "",
        "The verbatim location record, or NULL when the apply path captured none.",
        "",
        "How the durable identity in designator was authenticated, one of the\nGLOWCAP_DURABLE_PROVENANCE_* values. It is derived from the evidence this one\nsession holds, never from its transport's name, so two sessions on the same\ntransport can answer differently.\n\nSession identity, durable identity, and this provenance are three separate\nfacts: a caller that requires a proved durable peer reads this, never a\ncomparison of designator against session_key. Each session draws its own\nsigning key, so a session key is not an identity and the two never match.",
    });
    try b.appendSlice(gpa, "\n");
    try emitFn(&b, gpa, "glowcap_host_session_partner_identity", &.{ "session", "out" }, "Borrow this session's verified partner identity into *out: the partner's\nsession public key, the location designator it signed, and the verbatim\nlocation record those came from.\n\nA GLOWCAP_OK return always means the signature was checked. Before the\npartner's op:start-session has arrived with a key this returns\nGLOWCAP_ERR_WOULD_BLOCK, and a session opened without partner verification\nreturns GLOWCAP_ERR_SESSION rather than an identity nothing proved. That\nrefusal is the contract: you cannot read an unverified identity through this\nentry point, so you never have to remember to ask whether the bytes were\nchecked.");
    try emitFn(&b, gpa, "glowcap_host_session_bind_verified_channel_key", &.{ "session", "designator", "designator_len" }, "Testify what the code that realized this connection proved about its far\nend: designator is the durable key that proof names, as a locator writes it.\nAn iroh listener passes what glowcap_iroh_conn_remote_node_id read off the\nQUIC handshake; a WebRTC peer passes the identity its signaling\nauthorized.\n\nThis library realizes nothing at the byte-fed tier. You own the sockets, so\nyou are the realizer, and this is the only way that proof reaches a session.\nWithout it the session reports unauthenticated durable provenance.\n\nCall it after opening the session and before feeding the first partner byte.\nGLOWCAP_ERR_SESSION means the partner's op:start-session was already applied,\nso the proof is too late to weigh. GLOWCAP_ERR_INVALID_ARGUMENT means the\ndesignator does not spell a durable key, or names a different key from one\nthis connection's realizer already asserted. Asserting the same key twice is\nthe same statement made twice and succeeds.");

    try emitFn(&b, gpa, "glowcap_host_last_error", &.{ "out_buf", "cap" }, "Read the calling thread's last glowcap_host_* error, the host sibling of\nglowcap_last_error, from this archive's own per-thread slot." ++ header_emit.last_error_copy_doc ++ header_emit.last_error_freshness_doc);
    try emitFn(&b, gpa, "glowcap_host_last_error_cause", &.{"out_cause"}, "Copy the preceding Host operation's failure metadata without clearing it. A null output is a no-op. Zero fields mean no named failure. Diagnostic text never establishes provenance.");
    try emitFn(&b, gpa, "glowcap_host_clear_last_error", &.{}, "Clear the calling thread's glowcap_host_* last-error slot.");

    try b.appendSlice(gpa,
        \\
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
        \\#endif /* GLOWCAP_HOST_H */
        \\
    );

    try E.assertAllEmitted(&b, "gen-header-host");
    return b.toOwnedSlice(gpa);
}
