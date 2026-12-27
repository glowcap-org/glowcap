//! Generic multiplexed-provider projection of the WebRTC ownership graph.
//!
//! The driver claims an already-authorized open peer through `claim_external`
//! and performs nonblocking packet I/O here. A netlayer whose signaling
//! carries `send_offer` also fills the connect verbs (`dial.zig`), and one
//! whose signaling carries `send_answer` fills the listen verbs
//! (`accept.zig`).

const std = @import("std");

const crypto = @import("crypto");
const c = @import("c_abi_shared");
const webrtc = @import("webrtc");
const ownership = @import("ownership.zig");
const dial = @import("dial.zig");
const accept = @import("accept.zig");
const exchange = @import("exchange.zig");

const NetlayerPayload = ownership.NetlayerPayload;
const GLOWCAP_OK = c.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = c.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_INVALID_ARGUMENT = c.GLOWCAP_ERR_INVALID_ARGUMENT;
const GLOWCAP_ERR_WOULD_BLOCK = c.GLOWCAP_ERR_WOULD_BLOCK;
const GLOWCAP_ERR_CLOSED = c.GLOWCAP_ERR_CLOSED;
const GLOWCAP_ERR_IO = c.GLOWCAP_ERR_IO;

fn readinessFd(ctx: ?*anyopaque) callconv(.c) i32 {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    return payload.resident.driverReadinessFd();
}

fn drainReady(ctx: ?*anyopaque, out: ?[*]c.GlowcapMultiplexedReadyEvent, cap: usize, out_count: ?*usize, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    const count = out_count orelse return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
    const dest = out orelse if (cap == 0) null else return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
    var total: usize = 0;

    // Charge even stale and signaling-only events to this turn. The
    // sidecar re-arms its descriptor when a short drain leaves records.
    var raw: [32]webrtc.ReadyEvent = undefined;
    const room = raw[0..@min(raw.len, cap)];
    const n = if (cap == 0) 0 else payload.resident.drainDriverReady(room) catch |err|
        return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_IO, err);
    for (room[0..n]) |event| {
        // No peer has subject zero, so the sidecar's shutdown record is the
        // only one that carries it.
        if (event.subject == 0 and event.events == webrtc.ev.shutdown) {
            dest.?[total] = .{ .subject = 0, .events = c.multiplexed_transport.GLOWCAP_MULTIPLEXED_EV_SHUTDOWN };
            total += 1;
            continue;
        }
        const peer = payload.peers.get(event.subject) orelse continue;
        if (peer.exchange != null) {
            if (exchange.routeEvent(payload, peer, event.events)) |record| {
                dest.?[total] = record;
                total += 1;
            }
            continue;
        }
        if (!peer.provider_claimed) continue;
        var mapped: u32 = 0;
        if (event.events & webrtc.ev.readable != 0) mapped |= c.multiplexed_transport.GLOWCAP_MULTIPLEXED_EV_READABLE;
        if (event.events & webrtc.ev.writable != 0) mapped |= c.multiplexed_transport.GLOWCAP_MULTIPLEXED_EV_WRITABLE;
        if (event.events & webrtc.ev.closed != 0) mapped |= c.multiplexed_transport.GLOWCAP_MULTIPLEXED_EV_CLOSED;
        if (mapped == 0) continue;
        dest.?[total] = .{ .subject = @intCast(event.subject), .events = mapped };
        total += 1;
    }
    count.* = total;
    return GLOWCAP_OK;
}

fn claimExternal(ctx: ?*anyopaque, subject: u64, out_conn: ?*u64, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    const slot = out_conn orelse return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
    const peer = payload.peers.get(@intCast(subject)) orelse
        return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_INVALID_ARGUMENT, error.InvalidAddress);
    if (peer.provider_claimed or peer.peer.authorized_remote == null)
        return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_INVALID_ARGUMENT, error.InvalidOptions);
    peer.peer.checkOpen() catch |err| return switch (err) {
        error.WouldBlock => c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_WOULD_BLOCK, err),
        error.Closed => c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_CLOSED, err),
        error.Failed => c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_IO, err),
    };
    peer.provider_claimed = true;
    peer.references += 1;
    slot.* = subject;
    return GLOWCAP_OK;
}

fn tryRead(ctx: ?*anyopaque, conn: u64, buf: ?[*]u8, cap: usize) callconv(.c) isize {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    const dest = buf orelse return -1;
    const peer = payload.peers.get(@intCast(conn)) orelse return -1;
    if (!peer.provider_claimed) return -1;
    const n = peer.peer.tryReceivePacket(dest[0..cap]) catch |err| {
        if (err == error.WouldBlock) return c.transport_provider.GLOWCAP_TRANSPORT_WOULD_BLOCK;
        if (err == error.Closed) return 0;
        if (c.transport_provider.providerFailureEmpty(peer.failure))
            c.transport_provider.setProviderFailure(&peer.failure, GLOWCAP_ERR_IO, err);
        return -1;
    };
    return @intCast(n);
}

fn tryWrite(ctx: ?*anyopaque, conn: u64, bytes: ?[*]const u8, len: usize) callconv(.c) isize {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    const src = bytes orelse return -1;
    const peer = payload.peers.get(@intCast(conn)) orelse return -1;
    if (!peer.provider_claimed) return -1;
    const n = peer.peer.trySendPacket(src[0..len]) catch |err| {
        if (err == error.WouldBlock) return c.transport_provider.GLOWCAP_TRANSPORT_WOULD_BLOCK;
        if (c.transport_provider.providerFailureEmpty(peer.failure))
            c.transport_provider.setProviderFailure(&peer.failure, GLOWCAP_ERR_IO, err);
        return -1;
    };
    return @intCast(n);
}

fn connTakeFailure(ctx: ?*anyopaque, conn: u64, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) void {
    const slot = out_failure orelse return;
    slot.* = std.mem.zeroes(c.GlowcapProviderFailure);
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    const peer = payload.peers.get(@intCast(conn)) orelse return;
    if (!peer.provider_claimed) return;
    slot.* = peer.failure;
    peer.failure = std.mem.zeroes(c.GlowcapProviderFailure);
}

fn connClose(ctx: ?*anyopaque, conn: u64, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    const key: usize = @intCast(conn);
    const peer = payload.peers.get(key) orelse return GLOWCAP_OK;
    if (!peer.provider_claimed) return GLOWCAP_OK;
    peer.peer.close();
    peer.provider_claimed = false;
    std.debug.assert(payload.peers.remove(key));
    if (ownership.releasePeer(peer)) |failure|
        return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_IO, failure);
    return GLOWCAP_OK;
}

fn connRemoteKey(ctx: ?*anyopaque, conn: u64, out_key: ?[*]u8) callconv(.c) i32 {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    const dest = out_key orelse return 0;
    const peer = payload.peers.get(@intCast(conn)) orelse return 0;
    if (!peer.provider_claimed) return 0;
    // tolerant: the contract answers 1 or 0, a channel that is not open has proved no key, and its reads and writes report why it is not.
    peer.peer.checkOpen() catch return 0;
    const key = peer.peer.authorized_remote orelse return 0;
    @memcpy(dest[0..crypto.peer_key_bytes], key.asBytes());
    return 1;
}

/// Shutdown waits for peers that are already closing and ends nothing, so it
/// runs whoever else holds the netlayer. A peer still seated in `peers` is
/// one the caller made, which the driver never claimed and closed. It may
/// never close, and waiting for it would hold the driver's close open. With
/// one this answers at once, and the netlayer's last release does the waiting.
fn shutdown(ctx: ?*anyopaque, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx.?));
    if (payload.peers.count() != 0) return GLOWCAP_OK;
    const outcome = payload.resident.shutdown() catch |err|
        return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_IO, err);
    return switch (outcome) {
        .complete => GLOWCAP_OK,
        .pending => GLOWCAP_ERR_WOULD_BLOCK,
    };
}

fn release(ctx: ?*anyopaque, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
    const payload: *NetlayerPayload = @ptrCast(@alignCast(ctx orelse return GLOWCAP_OK));
    if (ownership.releaseNetlayer(payload)) |failure|
        return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_IO, failure);
    return GLOWCAP_OK;
}

fn sameConfiguration(ctx: ?*anyopaque, other_ctx: ?*anyopaque) callconv(.c) u8 {
    return @intFromBool(ctx == other_ctx);
}

fn ensureInitialized(payload: *NetlayerPayload) void {
    if (payload.provider_initialized) return;
    // The connect verbs come together or not at all, and so do the listen
    // verbs: the driver reads a complete group as "this transport dials" or
    // "this transport accepts".
    const dials = exchange.dials(payload.signaling);
    const accepts = exchange.accepts(payload.signaling);
    payload.provider_profile = c.transport_provider.profileFromMetadata(webrtc.transport_profile);
    payload.multiplexed_transport = .{
        .abi_version = c.multiplexed_transport.GLOWCAP_MULTIPLEXED_TRANSPORT_ABI_VERSION,
        .struct_size = @sizeOf(c.GlowcapMultiplexedTransport),
        .ctx = payload,
        .readiness_fd = readinessFd,
        .drain_ready = drainReady,
        .start_connect = if (dials) dial.startConnect else null,
        .finish_connect = if (dials) dial.finishConnect else null,
        .claim_external = claimExternal,
        .cancel_connect = if (dials) dial.cancelConnect else null,
        .listen = if (accepts) accept.listen else null,
        .finish_listen = null,
        .cancel_listen = null,
        .listener_locator = if (accepts) accept.listenerLocator else null,
        .listener_advertise = if (accepts) accept.listenerAdvertise else null,
        .finish_accept = if (accepts) accept.finishAccept else null,
        .stop_listen = if (accepts) accept.stopListen else null,
        .try_read = tryRead,
        .try_write = tryWrite,
        .conn_close = connClose,
        .conn_take_failure = connTakeFailure,
        .conn_remote_key = connRemoteKey,
        .shutdown = shutdown,
    };
    payload.provider_entry = .{
        .profile = &payload.provider_profile,
        .execution_model = c.transport_provider.GLOWCAP_TRANSPORT_EXEC_MULTIPLEXED,
        .implementation = &payload.multiplexed_transport,
    };
    payload.provider_initialized = true;
}

pub fn fill(payload: *NetlayerPayload, slot: *c.GlowcapTransportProvider) void {
    ensureInitialized(payload);
    slot.* = .{
        .abi_version = c.transport_provider.GLOWCAP_TRANSPORT_PROVIDER_ABI_VERSION,
        .struct_size = @sizeOf(c.GlowcapTransportProvider),
        .entries = @ptrCast(&payload.provider_entry),
        .entry_count = 1,
        .lease_ctx = payload,
        .same_configuration = sameConfiguration,
        .retain = c.transport_provider.retainCallback(NetlayerPayload),
        .release = release,
    };
}
