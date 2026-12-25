//! The C report that a transport is gone names the received input or the queued
//! output it discards, the frame the caller took and has not written included.

const std = @import("std");
const c = @import("c_abi");
const glowcap = @import("glowcap");
const host = @import("c_abi_host");
const harness = @import("harness.zig");

const stream_framing = glowcap.foundation.stream_framing;

/// Feed `session` everything `from` has queued as one stream chunk.
fn feedCoalesced(from: ?*host.GlowcapHostSession, session: ?*host.GlowcapHostSession) !void {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(std.testing.allocator);
    while (true) {
        var frame: c.GlowcapManagedFrame = undefined;
        const rc = harness.takeOutbound(from, &frame);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) break;
        try harness.expectOk(rc);
        defer c.glowcap_managed_frame_release(&frame);
        var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        try stream.appendSlice(std.testing.allocator, stream_framing.renderPrefix(&prefix, frame.len));
        try stream.appendSlice(std.testing.allocator, frame.bytes.?[0..frame.len]);
    }
    try harness.expectOk(host.glowcap_host_session_feed_bytes(session, stream.items.ptr, stream.items.len));
}

test "libglowcap_host: transport_closed reports the received input it discards and retires the session" {
    const acceptor = try harness.newHost(0x95);
    defer _ = host.glowcap_host_release(acceptor);
    const dialer = try harness.newHost(0x96);
    defer _ = host.glowcap_host_release(dialer);
    const designator = "127.0.0.1:7015";
    try harness.ensureAdvertisedLocator(dialer, "tcp");
    try harness.setAdvertisedLocator(acceptor, harness.tcpLocator(designator));
    var accepted: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openAccepted(acceptor, "tcp", 3, &accepted));
    var dialed: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openDialed(dialer, "tcp", 3, designator.ptr, designator.len, &dialed));

    // The dialer opens on the acceptor's hello, so its own hello and its first
    // fetch reach the acceptor together and the fetch waits for a resume.
    _ = try harness.shuttle(accepted, dialed);
    var vow: u64 = 0;
    try harness.expectOk(host.glowcap_host_session_fetch(dialed, "widget", 6, &vow));
    try feedCoalesced(dialed, accepted);
    try std.testing.expect(host.glowcap_host_session_is_open(accepted) != 0);

    const message = "transport gone";
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_SESSION,
        host.glowcap_host_session_transport_closed(accepted, message, message.len, 0),
    );
    var detail: [128]u8 = undefined;
    const detail_len = c.glowcap_last_error(&detail, detail.len);
    try std.testing.expectEqualStrings("host: ReceivedInputDiscarded", detail[0..@intCast(detail_len)]);
    var abort: c.GlowcapLastAbort = undefined;
    try harness.expectOk(host.glowcap_host_session_last_abort(accepted, &abort));
    try std.testing.expectEqualStrings("ReceivedInputDiscarded", abort.error_name.?[0..abort.error_name_len]);

    // The session is retired, and a repeated report returns the same result.
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, host.glowcap_host_session_feed_bytes(accepted, "x", 1));
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_SESSION,
        host.glowcap_host_session_transport_closed(accepted, message, message.len, 0),
    );
}

test "libglowcap_host: transport_closed reports the queued output it discards until the writer takes it" {
    for ([_]bool{ false, true }) |taken| {
        const client = try harness.newHost(0x97);
        defer _ = host.glowcap_host_release(client);
        const server = try harness.newHost(0x98);
        defer _ = host.glowcap_host_release(server);
        const hosts = [_]?*host.GlowcapHost{ client, server };
        var dials = harness.Dials{};
        var watches = harness.Watches{};
        const pair = try harness.openPair(&hosts, client, server, "127.0.0.1:7016", &dials, &watches);
        defer _ = host.glowcap_host_session_release(pair.a);
        defer _ = host.glowcap_host_session_release(pair.b);
        var vow: u64 = 0;
        try harness.expectOk(host.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));

        if (taken) while (true) {
            var frame: c.GlowcapManagedFrame = undefined;
            const rc = harness.takeOutbound(pair.a, &frame);
            if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) break;
            try harness.expectOk(rc);
            c.glowcap_managed_frame_release(&frame);
        };
        const message = "transport gone";
        const expected = if (taken) c.GLOWCAP_OK else c.GLOWCAP_ERR_SESSION;
        try std.testing.expectEqual(expected, host.glowcap_host_session_transport_closed(pair.a, message, message.len, 0));
        var abort: c.GlowcapLastAbort = undefined;
        if (taken) {
            try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, host.glowcap_host_session_last_abort(pair.a, &abort));
            continue;
        }
        var detail: [128]u8 = undefined;
        const detail_len = c.glowcap_last_error(&detail, detail.len);
        try std.testing.expectEqualStrings("host: QueuedOutputDiscarded", detail[0..@intCast(detail_len)]);
        try harness.expectOk(host.glowcap_host_session_last_abort(pair.a, &abort));
        try std.testing.expectEqualStrings("QueuedOutputDiscarded", abort.error_name.?[0..abort.error_name_len]);
        try std.testing.expectEqual(c.GLOWCAP_ERR_SESSION, host.glowcap_host_session_transport_closed(pair.a, message, message.len, 0));
    }
}

/// How far the session is through its close when its transport ends.
const Close = enum {
    /// The application asked for no close.
    none,
    /// A FINISH that waits for an answer.
    waiting,
    /// A FINISH that queued its `op:abort`.
    finished,
    cancelled,
    /// A FINISH that waited for an answer until its grace ran out.
    expired,
};

const Row = struct {
    close: Close,
    /// The frames the writer took before the transport ended.
    taken: enum { none, first, all },
    /// How many of those the writer has not finished writing.
    unwritten: u32,
    discards: bool,
};

const rows = [_]Row{
    .{ .close = .none, .taken = .none, .unwritten = 0, .discards = true },
    .{ .close = .none, .taken = .all, .unwritten = 1, .discards = true },
    .{ .close = .none, .taken = .all, .unwritten = 0, .discards = false },
    // A writer that buffers holds several, or some behind which more wait.
    .{ .close = .none, .taken = .all, .unwritten = 2, .discards = true },
    .{ .close = .none, .taken = .first, .unwritten = 1, .discards = true },
    .{ .close = .none, .taken = .first, .unwritten = 0, .discards = true },
    .{ .close = .waiting, .taken = .all, .unwritten = 1, .discards = true },
    .{ .close = .waiting, .taken = .all, .unwritten = 0, .discards = false },
    .{ .close = .finished, .taken = .none, .unwritten = 0, .discards = true },
    // The message is in flight behind which the `op:abort` waits.
    .{ .close = .finished, .taken = .first, .unwritten = 1, .discards = true },
    // The message and the `op:abort` were taken into one buffer.
    .{ .close = .finished, .taken = .all, .unwritten = 2, .discards = true },
    // Only the `op:abort` is left, queued or in flight.
    .{ .close = .finished, .taken = .first, .unwritten = 0, .discards = false },
    .{ .close = .finished, .taken = .all, .unwritten = 1, .discards = false },
    .{ .close = .cancelled, .taken = .none, .unwritten = 0, .discards = false },
    .{ .close = .cancelled, .taken = .first, .unwritten = 1, .discards = false },
    .{ .close = .cancelled, .taken = .all, .unwritten = 2, .discards = false },
    .{ .close = .expired, .taken = .none, .unwritten = 0, .discards = false },
    .{ .close = .expired, .taken = .first, .unwritten = 1, .discards = false },
};

fn accept(
    _: ?*anyopaque,
    _: ?*host.GlowcapHostTurn,
    _: ?[*]const u8,
    _: usize,
    _: ?[*]const c.GlowcapArgument,
    _: usize,
    reply: ?*c.GlowcapArgument,
) callconv(.c) i32 {
    reply.?.* = harness.argBase();
    return c.GLOWCAP_OK;
}

fn takeOne(session: ?*host.GlowcapHostSession) !bool {
    var frame: c.GlowcapManagedFrame = undefined;
    const rc = harness.takeOutbound(session, &frame);
    if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return false;
    try harness.expectOk(rc);
    c.glowcap_managed_frame_release(&frame);
    return true;
}

/// Close `session`, or its Host when `whole_host`, as `close` says. A
/// cancelled Host has not reached its sessions yet.
fn beginClose(client: ?*host.GlowcapHost, session: ?*host.GlowcapHostSession, close: Close, whole_host: bool) !void {
    const options = switch (close) {
        .none => return,
        .waiting, .finished => harness.close_finish_unbounded,
        .cancelled => harness.close_cancel,
        .expired => harness.closeFinish(50),
    };
    try harness.expectOk(if (whole_host)
        host.glowcap_host_close(client, &options, 100)
    else
        host.glowcap_host_session_close(session, &options, 100));
    if (close == .cancelled) return;
    // An expired grace is the call's result here, and each session's state is
    // read below.
    var state: u32 = 0;
    const now_ms: i64 = if (close == .expired) 200 else 100;
    _ = if (whole_host)
        host.glowcap_host_close_progress(client, now_ms, &state)
    else
        host.glowcap_host_session_close_progress(session, now_ms, &state);
    // A finish ends once the embedder heard of the output behind it.
    var action: host.GlowcapHostAction = undefined;
    while (host.glowcap_host_next_action(client, &action) == c.GLOWCAP_OK) {}
    if (whole_host)
        _ = host.glowcap_host_lifecycle_state(client, &state)
    else
        _ = host.glowcap_host_session_lifecycle_state(session, &state);
    try std.testing.expectEqual(close == .waiting, state == host.GLOWCAP_LIFECYCLE_FINISHING);
}

fn expectRow(row: Row, whole_host: bool) !void {
    const client = try harness.newHost(0x99);
    defer _ = host.glowcap_host_release(client);
    const server = try harness.newHost(0x9a);
    defer _ = host.glowcap_host_release(server);
    const hosts = [_]?*host.GlowcapHost{ client, server };
    try harness.expectOk(host.glowcap_host_publish(server, "widget", 6, accept, null, null));
    var dials = harness.Dials{};
    var watches = harness.Watches{};
    const pair = try harness.openPair(&hosts, client, server, "127.0.0.1:7017", &dials, &watches);
    var fetched: harness.CapturedSettle = .{};
    var vow: u64 = 0;
    try harness.expectOk(host.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));
    watches.add(client, vow, &fetched);
    try harness.pump(&hosts, &.{pair}, &dials, &watches);
    const widget = try fetched.requireRef();

    // A tell needs no answer, so a FINISH behind it ends at once.
    try harness.expectOk(host.glowcap_host_session_tell(pair.a, &widget, "note", 4, null, 0));
    if (row.close != .finished) try harness.expectOk(host.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));
    try beginClose(client, pair.a, row.close, whole_host);
    switch (row.taken) {
        .none => {},
        .first => try std.testing.expect(try takeOne(pair.a)),
        .all => while (try takeOne(pair.a)) {},
    }

    const message = "transport gone";
    const expected = if (row.discards) c.GLOWCAP_ERR_SESSION else c.GLOWCAP_OK;
    // A repeated report returns the same result.
    for (0..2) |_|
        try std.testing.expectEqual(expected, host.glowcap_host_session_transport_closed(pair.a, message, message.len, row.unwritten));
    if (row.close != .none) return;
    var abort: c.GlowcapLastAbort = undefined;
    const recorded = host.glowcap_host_session_last_abort(pair.a, &abort);
    try std.testing.expectEqual(if (row.discards) c.GLOWCAP_OK else c.GLOWCAP_ERR_WOULD_BLOCK, recorded);
}

test "libglowcap_host: transport_closed counts the unwritten frames through every close" {
    for (rows) |row| for ([_]bool{ false, true }) |whole_host| {
        errdefer std.debug.print("whole_host={} {any}\n", .{ whole_host, row });
        try expectRow(row, whole_host);
    };
}

test "libglowcap_host: transport_closed during the handshake is clean while the hello is unwritten" {
    const acceptor = try harness.newHost(0x9b);
    defer _ = host.glowcap_host_release(acceptor);
    try harness.setAdvertisedLocator(acceptor, harness.tcpLocator("127.0.0.1:7018"));
    var accepted: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openAccepted(acceptor, "tcp", 3, &accepted));
    try std.testing.expect(try takeOne(accepted));
    try harness.expectOk(host.glowcap_host_session_transport_closed(accepted, "gone", 4, 1));
}

test "libglowcap_host: transport_closed counts a lost tell and no lost release" {
    for ([_]bool{ false, true }) |finishes| for ([_]bool{ false, true }) |tells| for ([_]bool{ false, true }) |tell_written| {
        errdefer std.debug.print("finishes={} tells={} tell_written={}\n", .{ finishes, tells, tell_written });
        const client = try harness.newHost(0x9c);
        defer _ = host.glowcap_host_release(client);
        const server = try harness.newHost(0x9d);
        defer _ = host.glowcap_host_release(server);
        const hosts = [_]?*host.GlowcapHost{ client, server };
        try harness.expectOk(host.glowcap_host_publish(server, "widget", 6, accept, null, null));
        var dials = harness.Dials{};
        var watches = harness.Watches{};
        const pair = try harness.openPair(&hosts, client, server, "127.0.0.1:7019", &dials, &watches);
        var fetched: harness.CapturedSettle = .{};
        var vow: u64 = 0;
        try harness.expectOk(host.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));
        watches.add(client, vow, &fetched);
        try harness.pump(&hosts, &.{pair}, &dials, &watches);
        const widget = try fetched.requireRef();

        if (tells) try harness.expectOk(host.glowcap_host_session_tell(pair.a, &widget, "note", 4, null, 0));
        try harness.expectOk(host.glowcap_host_ref_release(client, &widget, 1));
        if (finishes) try beginClose(client, pair.a, .finished, false);
        var unwritten: u32 = 0;
        while (try takeOne(pair.a)) unwritten += 1;
        try std.testing.expectEqual(@as(u32, 1) + @intFromBool(tells) + @intFromBool(finishes), unwritten);
        if (tells and tell_written) unwritten -= 1;
        const expected = if (tells and !tell_written) c.GLOWCAP_ERR_SESSION else c.GLOWCAP_OK;
        try std.testing.expectEqual(expected, host.glowcap_host_session_transport_closed(pair.a, "gone", 4, unwritten));
    };
}
