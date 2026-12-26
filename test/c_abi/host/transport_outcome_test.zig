//! `glowcap_host_session_transport_closed` answers how the session ended, for
//! every state its transport can end in and every way it can end
//! (`test/support/transport_end_table.zig`). A caller needs nothing else to
//! know whether its own error stands.

const std = @import("std");
const c = @import("c_abi");
const glowcap = @import("glowcap");
const host = @import("c_abi_host");
const harness = @import("harness.zig");
const table = @import("../../support/transport_end_table.zig");
const SealedPair = @import("sealed_pair.zig").SealedPair;

const stream_framing = glowcap.foundation.stream_framing;
const State = table.State;
const TransportEnd = glowcap.driver.core.TransportEnd;
const SessionEnd = glowcap.driver.core.SessionEnd;

comptime {
    // The C values are the core's, and are spelled here because an embedder
    // compiles them in.
    for (.{
        .{ host.GLOWCAP_TRANSPORT_ENDED, TransportEnd.ended, 0 },
        .{ host.GLOWCAP_TRANSPORT_READ_FAILED, TransportEnd.read_failed, 1 },
        .{ host.GLOWCAP_TRANSPORT_WRITE_FAILED, TransportEnd.write_failed, 2 },
        .{ host.GLOWCAP_TRANSPORT_ABANDONED, TransportEnd.abandoned, 3 },
        .{ host.GLOWCAP_SESSION_END_CLEAN, SessionEnd.clean, 0 },
        .{ host.GLOWCAP_SESSION_END_TRANSPORT, SessionEnd.transport, 1 },
        .{ host.GLOWCAP_SESSION_END_TRANSPORT_DISCARDED, SessionEnd.transport_discarded, 2 },
        .{ host.GLOWCAP_SESSION_END_SESSION, SessionEnd.session, 3 },
    }) |value| std.debug.assert(value[0] == value[2] and @backingInt(value[1]) == value[2]);
}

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

/// Take every frame `session` has queued, and return how many there were.
fn takeAll(session: ?*host.GlowcapHostSession) !u32 {
    var taken: u32 = 0;
    while (true) : (taken += 1) {
        var frame: c.GlowcapManagedFrame = undefined;
        const rc = harness.takeOutbound(session, &frame);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return taken;
        try harness.expectOk(rc);
        c.glowcap_managed_frame_release(&frame);
    }
}

fn drainActions(owner: ?*host.GlowcapHost) void {
    var action: host.GlowcapHostAction = undefined;
    while (host.glowcap_host_next_action(owner, &action) == c.GLOWCAP_OK) {}
}

/// Two Hosts and the session whose transport ends.
const Rig = struct {
    client: ?*host.GlowcapHost,
    server: ?*host.GlowcapHost,
    session: ?*host.GlowcapHostSession = null,
    /// The frames the writer took and has not finished.
    unwritten: u32 = 0,
    /// The pair behind a state only a sealed session reaches.
    sealed: ?*SealedPair = null,

    fn deinit(self: *Rig) void {
        if (self.sealed) |pair| return pair.destroy();
        _ = host.glowcap_host_release(self.client);
        _ = host.glowcap_host_release(self.server);
    }

    fn init(state: State, whole_host: bool) !Rig {
        if (state == .take_failed or state == .finished_take_failed) return failTake(state, whole_host);
        const client = try harness.newHost(0xa1);
        errdefer _ = host.glowcap_host_release(client);
        const server = try harness.newHost(0xa2);
        errdefer _ = host.glowcap_host_release(server);
        var rig: Rig = .{ .client = client, .server = server };
        switch (state) {
            .handshake, .cut_handshake => try rig.handshake(),
            .input_held => try rig.holdInput(),
            .input_and_output_held => {
                try rig.holdInput();
                var vow: u64 = 0;
                try harness.expectOk(host.glowcap_host_session_fetch(rig.session, "widget", 6, &vow));
            },
            .dropped => rig.session = try harness.dropDuplicate(server, client, "127.0.0.1:7034"),
            else => try rig.openAnd(state, whole_host),
        }
        switch (state) {
            // A prefix that promises nine bytes, and two of them.
            .cut, .cut_unwritten, .cut_finishing, .cut_finishing_unwritten, .cut_handshake => try harness.expectOk(host.glowcap_host_session_feed_bytes(rig.session, "9:ab", 4)),
            else => {},
        }
        return rig;
    }

    fn handshake(self: *Rig) !void {
        try harness.setAdvertisedLocator(self.client, harness.tcpLocator("127.0.0.1:7031"));
        try harness.expectOk(harness.openAccepted(self.client, "tcp", 3, &self.session));
        self.unwritten = try takeAll(self.session);
        try std.testing.expectEqual(@as(u32, 1), self.unwritten);
        try std.testing.expect(host.glowcap_host_session_is_open(self.session) == 0);
    }

    /// The partner's hello and first fetch arrive in one read, and the fetch
    /// waits for a resume behind the open.
    fn holdInput(self: *Rig) !void {
        const designator = "127.0.0.1:7032";
        try harness.ensureAdvertisedLocator(self.server, "tcp");
        try harness.setAdvertisedLocator(self.client, harness.tcpLocator(designator));
        try harness.expectOk(harness.openAccepted(self.client, "tcp", 3, &self.session));
        var partner: ?*host.GlowcapHostSession = null;
        try harness.expectOk(harness.openDialed(self.server, "tcp", 3, designator.ptr, designator.len, &partner));
        _ = try harness.shuttle(self.session, partner);
        var vow: u64 = 0;
        try harness.expectOk(host.glowcap_host_session_fetch(partner, "widget", 6, &vow));
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(std.testing.allocator);
        while (true) {
            var frame: c.GlowcapManagedFrame = undefined;
            const rc = harness.takeOutbound(partner, &frame);
            if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) break;
            try harness.expectOk(rc);
            defer c.glowcap_managed_frame_release(&frame);
            var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
            try stream.appendSlice(std.testing.allocator, stream_framing.renderPrefix(&prefix, frame.len));
            try stream.appendSlice(std.testing.allocator, frame.bytes.?[0..frame.len]);
        }
        try harness.expectOk(host.glowcap_host_session_feed_bytes(self.session, stream.items.ptr, stream.items.len));
    }

    /// A tell the Host takes and has no memory to seal, behind a FINISH that
    /// ended or on an open session.
    fn failTake(state: State, whole_host: bool) !Rig {
        const sealed = try SealedPair.create();
        errdefer sealed.destroy();
        try harness.expectOk(host.glowcap_host_publish(sealed.acceptor, "widget", 6, accept, null, null));
        try sealed.pump();
        var rig: Rig = .{ .client = sealed.dialer, .server = sealed.acceptor, .session = sealed.pair.a, .sealed = sealed };
        var fetched: harness.CapturedSettle = .{};
        var vow: u64 = 0;
        try harness.expectOk(host.glowcap_host_session_fetch(rig.session, "widget", 6, &vow));
        sealed.watches.add(rig.client, vow, &fetched);
        try sealed.pump();
        const widget = try fetched.requireRef();
        try harness.expectOk(host.glowcap_host_session_tell(rig.session, &widget, "note", 4, null, 0));
        if (state == .finished_take_failed) try rig.close(harness.close_finish_unbounded, 100, whole_host);
        try sealed.refuseTake();
        return rig;
    }

    fn openAnd(self: *Rig, state: State, whole_host: bool) !void {
        const hosts = [_]?*host.GlowcapHost{ self.client, self.server };
        try harness.expectOk(host.glowcap_host_publish(self.server, "widget", 6, accept, null, null));
        var dials = harness.Dials{};
        var watches = harness.Watches{};
        const pair = try harness.openPair(&hosts, self.client, self.server, "127.0.0.1:7033", &dials, &watches);
        self.session = pair.a;
        var fetched: harness.CapturedSettle = .{};
        var vow: u64 = 0;
        try harness.expectOk(host.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));
        watches.add(self.client, vow, &fetched);
        try harness.pump(&hosts, &.{pair}, &dials, &watches);
        const widget = try fetched.requireRef();
        try std.testing.expectEqual(@as(u32, 0), try takeAll(pair.a));

        switch (state) {
            .idle, .failed, .partner_aborted, .cut, .cut_failed => {},
            // A tell needs no answer, so a FINISH behind it ends at once.
            .output_queued, .output_unwritten, .finished_unwritten, .cancelled, .cut_unwritten => try harness.expectOk(host.glowcap_host_session_tell(pair.a, &widget, "note", 4, null, 0)),
            .finishing, .finishing_unwritten, .expired, .failed_finishing, .failed_expired, .cut_finishing, .cut_finishing_unwritten => try harness.expectOk(host.glowcap_host_session_fetch(pair.a, "widget", 6, &vow)),
            .finished => {},
            .handshake, .input_held, .input_and_output_held, .dropped, .take_failed, .finished_take_failed, .cut_handshake => unreachable,
        }
        if (state == .finishing or state == .cut_finishing) _ = try takeAll(pair.a);
        switch (state) {
            .finishing, .finishing_unwritten, .finished, .finished_unwritten, .cut_finishing, .cut_finishing_unwritten => try self.close(harness.close_finish_unbounded, 100, whole_host),
            .cancelled => try self.close(harness.close_cancel, 100, whole_host),
            .expired => try self.close(harness.closeFinish(50), 200, whole_host),
            .failed => {
                // One frame of one byte that no codec accepts.
                try std.testing.expect(host.glowcap_host_session_feed_bytes(pair.a, "1:\xff", 3) != c.GLOWCAP_OK);
            },
            .failed_finishing, .failed_expired => {
                const options = if (state == .failed_expired) harness.closeFinish(50) else harness.close_finish_unbounded;
                try self.close(options, 100, whole_host);
                try std.testing.expect(host.glowcap_host_session_feed_bytes(pair.a, "1:\xff", 3) != c.GLOWCAP_OK);
                // The grace runs out, and nothing about the failure changes.
                if (state == .failed_expired) self.progress(200, whole_host);
            },
            .cut_failed => try std.testing.expect(host.glowcap_host_session_feed_bytes(pair.a, "1:\xff9:ab", 7) != c.GLOWCAP_OK),
            .partner_aborted => {
                try harness.expectOk(host.glowcap_host_session_close(pair.b, &harness.close_cancel, 100));
                drainActions(self.server);
                _ = try harness.shuttle(pair.b, pair.a);
                var kind: ?[*]const u8 = null;
                var kind_len: usize = 0;
                try harness.expectOk(host.glowcap_host_session_partner_abort(pair.a, &kind, &kind_len, null, 0, null));
                try std.testing.expect(kind_len != 0);
            },
            else => {},
        }
        switch (state) {
            .output_unwritten, .finishing_unwritten, .finished, .finished_unwritten, .cut_unwritten, .cut_finishing_unwritten => {
                self.unwritten = try takeAll(pair.a);
                const frames: u32 = if (state == .finished_unwritten) 2 else 1;
                try std.testing.expectEqual(frames, self.unwritten);
            },
            else => {},
        }
    }

    fn close(self: *Rig, options: host.GlowcapCloseOptions, now_ms: i64, whole_host: bool) !void {
        try harness.expectOk(if (whole_host)
            host.glowcap_host_close(self.client, &options, 100)
        else
            host.glowcap_host_session_close(self.session, &options, 100));
        self.progress(now_ms, whole_host);
    }

    fn progress(self: *Rig, now_ms: i64, whole_host: bool) void {
        var state: u32 = 0;
        // An expired grace is the call's result.
        _ = if (whole_host)
            host.glowcap_host_close_progress(self.client, now_ms, &state)
        else
            host.glowcap_host_session_close_progress(self.session, now_ms, &state);
        // A finish ends once the embedder heard of the output behind it.
        drainActions(self.client);
    }

    /// The name of the session's recorded failure, or null when it has none.
    fn lastAbort(self: *Rig) !?[]const u8 {
        const abort = try self.abortRecord() orelse return null;
        return abort.error_name.?[0..abort.error_name_len];
    }

    /// The name of that failure's first consequence, or "" when it has none.
    fn lastConsequence(self: *Rig) ![]const u8 {
        const abort = try self.abortRecord() orelse return "";
        return if (abort.secondary_error_name) |name| name[0..abort.secondary_error_name_len] else "";
    }

    fn abortRecord(self: *Rig) !?c.GlowcapLastAbort {
        var abort: c.GlowcapLastAbort = undefined;
        const rc = host.glowcap_host_session_last_abort(self.session, &abort);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return null;
        try harness.expectOk(rc);
        return abort;
    }
};

fn expectCell(state: State, how: TransportEnd, whole_host: bool) !void {
    var rig = try Rig.init(state, whole_host);
    defer rig.deinit();
    // Failure names are static, so the first ones outlive the report.
    const before = try rig.lastAbort();
    const consequence = try rig.lastConsequence();
    try std.testing.expectEqual(state.hostFailed(), before != null);

    const expected = table.expected(state, how);
    // A repeated report of the same end returns the same outcome.
    for (0..2) |_| try std.testing.expectEqual(
        @backingInt(expected),
        try harness.transportClosed(rig.session, "transport gone", @backingInt(how), rig.unwritten),
    );
    const recorded = try rig.lastAbort();
    if (state.named(how)) |failure| {
        try std.testing.expectEqualStrings(@errorName(failure), recorded orelse return error.FailureNotRecorded);
        try std.testing.expectEqualStrings(if (state.discard(how)) |discard| @errorName(discard) else "", try rig.lastConsequence());
    } else if (state.discard(how)) |discard| {
        try std.testing.expectEqualStrings(@errorName(discard), recorded orelse return error.DiscardNotRecorded);
        try std.testing.expectEqualStrings(if (state.alsoDiscarded(how)) |also| @errorName(also) else "", try rig.lastConsequence());
    } else {
        try std.testing.expectEqualDeep(before, recorded);
        try std.testing.expectEqualStrings(consequence, try rig.lastConsequence());
    }
}

test "libglowcap_host: transport_closed answers every state a transport can end in" {
    for (std.enums.values(State)) |state| for (std.enums.values(TransportEnd)) |how| for ([_]bool{ false, true }) |whole_host| {
        if (whole_host and !state.byClose()) continue;
        errdefer std.debug.print("{t} x {t} whole_host={}\n", .{ state, how, whole_host });
        try expectCell(state, how, whole_host);
    };
}

test "libglowcap_host: transport_closed refuses an unknown transport_end and retires nothing" {
    var rig = try Rig.init(.idle, false);
    defer rig.deinit();
    var outcome: u32 = 77;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, host.glowcap_host_session_transport_closed(rig.session, "x", 1, std.enums.values(TransportEnd).len, 0, &outcome));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, host.glowcap_host_session_transport_closed(rig.session, "x", 1, 0, 0, null));
    try std.testing.expectEqual(@as(u32, 77), outcome);
    try std.testing.expect(host.glowcap_host_session_is_open(rig.session) != 0);
}
