//! C ABI session pump verbs: inbound frame/byte/packet admission, retained
//! input resumption, and outbound transport drains. The Host core owns the
//! semantics. The verbs own only the C pointer, layout, and error projection.

const shared = @import("c_abi_shared");

const c = @import("../mod.zig");
const host_error = @import("../error.zig");
const instance = @import("../instance.zig");
const memory_limit = @import("../memory_limit.zig");
const driver_core = @import("driver_core");

const sessionFrom = instance.sessionFrom;
const instOf = instance.instOf;
const errToCode = host_error.errToCode;

const GlowcapHostSession = c.GlowcapHostSession;
const GlowcapFrame = shared.GlowcapFrame;
const GlowcapManagedFrame = shared.GlowcapManagedFrame;

const GLOWCAP_OK = shared.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = shared.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_INVALID_ARGUMENT = shared.GLOWCAP_ERR_INVALID_ARGUMENT;
const GLOWCAP_ERR_WOULD_BLOCK = shared.GLOWCAP_ERR_WOULD_BLOCK;

/// Feed one inbound frame the embedder read from its own transport (borrowed
/// for the call): behavior callbacks fire and vow completions queue inside,
/// then the node actions the dispatch queued pump and every touched
/// session's outbound encodes. The header preamble reads each failure for every
/// feed ("What a refused feed means"). `WOULD_BLOCK` is always the preflight
/// refusal, which took nothing (`ingress.settleStartedDispatch`). Frames behind the
/// one that ended a session are dropped unread, and that feed succeeds unless the
/// frame itself failed. A zero-length frame, with NULL `bytes` or not, is no codec
/// frame: it returns `GLOWCAP_ERR_CODEC` and aborts the session, as
/// an empty message-framed packet does. NULL `bytes` under a nonzero length
/// is refused `GLOWCAP_ERR_NULL_POINTER`.
pub fn glowcap_host_session_feed(raw: ?*GlowcapHostSession, frame_in: ?*const GlowcapFrame) callconv(.c) i32 {
    shared.lastErrorClear();
    const session = sessionFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (!instance.embedderOwnsDrive(instOf(session.host), "session_feed")) return GLOWCAP_ERR_INVALID_ARGUMENT;
    const borrowed = frame_in orelse return GLOWCAP_ERR_NULL_POINTER;
    const bytes = shared.sliceFromC(borrowed.bytes, borrowed.len) catch |err| return shared.marshalErrorToCode(err);
    const shape = shared.frameShapeFromC(borrowed.shape) orelse {
        shared.setLastError("host: session_feed frame shape is not a GLOWCAP_FRAME_* value", .{});
        return GLOWCAP_ERR_INVALID_ARGUMENT;
    };
    session.host.feed(session, .{ .bytes = bytes, .shape = shape }) catch |err| {
        return errToCode(err);
    };
    return GLOWCAP_OK;
}

/// Feed a byte-stream chunk the embedder read from its own transport
/// (borrowed for the call). The library owns outer framing and the tail: each
/// bare codec frame is one canonical Syrup byte string (`length:body`). Split
/// prefixes and bodies stay buffered in the session. Coalesced byte strings
/// dispatch in order, each body exactly as `glowcap_host_session_feed`.
/// Dispatch pauses at the frame that completes the keyed handshake: frames
/// coalesced behind the hello wait in the session's tail while the embedder
/// acts on the fresh session (publish, fetch), and
/// `glowcap_host_session_resume_feed` feeds them once the embedder has
/// installed that post-open authority.
pub fn glowcap_host_session_feed_bytes(
    raw: ?*GlowcapHostSession,
    bytes: ?[*]const u8,
    len: usize,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const session = sessionFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (!instance.embedderOwnsDrive(instOf(session.host), "session_feed_bytes")) return GLOWCAP_ERR_INVALID_ARGUMENT;
    const chunk = shared.sliceFromC(bytes, len) catch |err| return shared.marshalErrorToCode(err);
    session.host.feedBytes(session, chunk) catch |err| return errToCode(err);
    return GLOWCAP_OK;
}

/// Feed one packet from the transport this session was opened over. Byte-stream
/// transports pass arbitrary chunks carrying ADR-0012's outer envelope.
/// Message-framed transports pass one bare codec frame per packet. The Host's
/// transport profile owns that choice. Borrowed for the call.
pub fn glowcap_host_session_feed_packet(
    raw: ?*GlowcapHostSession,
    bytes: ?[*]const u8,
    len: usize,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const session = sessionFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (!instance.embedderOwnsDrive(instOf(session.host), "session_feed_packet")) return GLOWCAP_ERR_INVALID_ARGUMENT;
    const packet = shared.sliceFromC(bytes, len) catch |err| return shared.marshalErrorToCode(err);
    session.host.feedTransportPacket(session, packet) catch |err| return errToCode(err);
    return GLOWCAP_OK;
}

/// Resume input retained by a previous feed. Byte-stream sessions may
/// dispatch their held tail. Message-framed sessions have no hidden tail and
/// no-op. Refused inside a callback.
///
/// A failed resume reads as a failed feed does, except that the Host holds the
/// input. `WOULD_BLOCK` asks for the queued output to be drained and
/// `GLOWCAP_ERR_INTERNAL` with no last-abort for `GLOWCAP_HOST_MEMORY_RETRY_MS`, then
/// another call. Any failure with a last-abort says the session has ended, and the
/// cause is the last-abort's, because the code can be `GLOWCAP_ERR_CLOSED` where a
/// feed of the same bytes names the codec or session failure.
pub fn glowcap_host_session_resume_feed(raw: ?*GlowcapHostSession) callconv(.c) i32 {
    shared.lastErrorClear();
    const session = sessionFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (!instance.embedderOwnsDrive(instOf(session.host), "session_resume_feed")) return GLOWCAP_ERR_INVALID_ARGUMENT;
    session.resumeFeed() catch |err| return errToCode(err);
    return GLOWCAP_OK;
}

/// Drain one transport-ready packet. Write `out_prefix[0..out_prefix_len]` and
/// then the owned `out_frame` bytes. Byte-stream sessions return their
/// canonical outer prefix. Message-framed sessions return an empty prefix and
/// one bare frame. Free `out_frame` through `glowcap_managed_frame_release`.
/// No behavior runs inside this call. A frame it returns can make room for
/// held input, which the next action drain runs. Refused inside a callback.
/// `glowcap_host_session_take_outbound` states what a failed take means.
pub fn glowcap_host_session_take_packet(
    raw: ?*GlowcapHostSession,
    out_frame: ?*GlowcapManagedFrame,
    out_prefix: ?[*]u8,
    prefix_cap: usize,
    out_prefix_len: ?*usize,
) callconv(.c) i32 {
    shared.lastErrorClear();
    return takeOutbound("session_take_packet", driver_core.HostSession.takeTransportOutbound, raw, out_frame, out_prefix, prefix_cap, out_prefix_len);
}

/// Drain one transport-ready byte-stream vector. Write
/// `out_prefix[0..out_prefix_len]` and then the owned `out_frame` bytes. Clear
/// sessions return their canonical outer Syrup prefix. Sealed sessions return
/// an empty prefix because their payload is already wire-ready ciphertext.
/// Free `out_frame` through `glowcap_managed_frame_release`. No behavior runs
/// inside this call. A frame it returns can make room for held input, which
/// the next action drain runs. Refused inside a callback.
///
/// A take that fails hands over no frame. A handshake message that met no memory
/// is still queued. A frame the session owed and could not seal is lost, and the
/// Host has ended the session with the cause its last-abort names. A frame an
/// ended session did not owe is dropped and records nothing. The header tells a
/// caller what to do with each.
pub fn glowcap_host_session_take_outbound(
    raw: ?*GlowcapHostSession,
    out_frame: ?*GlowcapManagedFrame,
    out_prefix: ?[*]u8,
    prefix_cap: usize,
    out_prefix_len: ?*usize,
) callconv(.c) i32 {
    shared.lastErrorClear();
    return takeOutbound("session_take_outbound", driver_core.HostSession.takeStreamOutbound, raw, out_frame, out_prefix, prefix_cap, out_prefix_len);
}

/// The one drain protocol both verbs share: `take` pops the session's next
/// outbound of its kind, and the prefix buffer must hold the canonical cap.
fn takeOutbound(
    comptime verb: []const u8,
    comptime take: anytype,
    raw: ?*GlowcapHostSession,
    out_frame: ?*GlowcapManagedFrame,
    out_prefix: ?[*]u8,
    prefix_cap: usize,
    out_prefix_len: ?*usize,
) i32 {
    shared.lastErrorClear();
    const session = sessionFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (!instance.embedderOwnsDrive(instOf(session.host), verb)) return GLOWCAP_ERR_INVALID_ARGUMENT;
    const slot = out_frame orelse return GLOWCAP_ERR_NULL_POINTER;
    const prefix = out_prefix orelse return GLOWCAP_ERR_NULL_POINTER;
    const prefix_len = out_prefix_len orelse return GLOWCAP_ERR_NULL_POINTER;
    if (prefix_cap < c.GLOWCAP_HOST_OUTBOUND_PREFIX_CAP) {
        prefix_len.* = c.GLOWCAP_HOST_OUTBOUND_PREFIX_CAP;
        return shared.GLOWCAP_ERR_BUFFER_TOO_SMALL;
    }
    const popped = take(session) catch |err| return errToCode(err);
    const outbound = popped orelse return GLOWCAP_ERR_WOULD_BLOCK;
    @memcpy(prefix[0..outbound.prefix_len], outbound.prefixBytes());
    prefix_len.* = outbound.prefix_len;
    var payload = outbound.payload;
    memory_limit.disownFrame(instOf(session.host), &payload);
    slot.* = shared.managedFrame(payload);
    return GLOWCAP_OK;
}
