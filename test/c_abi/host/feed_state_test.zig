//! Every feed verb and a resume refuse a session that has ended with one code
//! and leave its end as it was. And what a failed take means once a session
//! owes no output.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const harness = @import("harness.zig");
const SealedPair = @import("sealed_pair.zig").SealedPair;

/// How a session ended, or that it has not.
const State = enum {
    /// A FINISH that waits for an answer, which only input can bring.
    finish_waiting,
    refused_frame,
    partner_aborted,
    /// The Host dropped it as a second session to one partner.
    dropped,
    cancelled,
    finished,
    /// A FINISH that ran out of its grace.
    expired,
    /// The application closed the whole Host.
    host_closed,
    /// Its sealed channel refused a record.
    record_refused,
    /// The Host ended it, over a frame it could not seal.
    host_failed,
    transport_reported,
};

const Verb = enum {
    feed,
    feed_bytes,
    feed_packet,
    resume_feed,

    fn call(verb: Verb, session: ?*cd.GlowcapHostSession) i32 {
        const chunk = "3:abc";
        const frame = std.mem.zeroInit(c.GlowcapFrame, .{ .bytes = chunk, .len = chunk.len });
        return switch (verb) {
            .feed => cd.glowcap_host_session_feed(session, &frame),
            .feed_bytes => cd.glowcap_host_session_feed_bytes(session, chunk, chunk.len),
            .feed_packet => cd.glowcap_host_session_feed_packet(session, chunk, chunk.len),
            .resume_feed => cd.glowcap_host_session_resume_feed(session),
        };
    }
};

fn lifecycle(session: ?*cd.GlowcapHostSession) !u32 {
    var state: u32 = 0;
    try harness.expectOk(cd.glowcap_host_session_lifecycle_state(session, &state));
    return state;
}

/// Take the Host's actions, all of them or only until `session` has ended with
/// its CLOSE still queued. Returns how many CLOSE actions named it.
fn takeActions(host: ?*cd.GlowcapHost, session: ?*cd.GlowcapHostSession, takes_close: bool) !u32 {
    var action: cd.GlowcapHostAction = undefined;
    var closes: u32 = 0;
    while (takes_close or try lifecycle(session) != cd.GLOWCAP_LIFECYCLE_TERMINATING) {
        const rc = cd.glowcap_host_next_action(host, &action);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return closes;
        try harness.expectOk(rc);
        closes += @intFromBool(action.kind == cd.GLOWCAP_HOST_ACTION_CLOSE and action.session == session);
    }
    return closes;
}

fn close(host: ?*cd.GlowcapHost, session: ?*cd.GlowcapHostSession, options: *const cd.GlowcapCloseOptions, takes_close: bool) !void {
    try harness.expectOk(cd.glowcap_host_session_close(session, options, 100));
    var state: u32 = 0;
    try harness.expectOk(cd.glowcap_host_session_close_progress(session, 100, &state));
    _ = try takeActions(host, session, takes_close);
}

/// What a session says of its end.
const Report = struct {
    recorded: i32,
    cause: []const u8 = "",
    consequences: u32 = 0,
    outcome: u32,

    fn read(session: ?*cd.GlowcapHostSession, how: u32) !Report {
        var abort: c.GlowcapLastAbort = undefined;
        const recorded = cd.glowcap_host_session_last_abort(session, &abort);
        const outcome = try harness.transportClosed(session, "let go", how, 0);
        if (recorded != c.GLOWCAP_OK) return .{ .recorded = recorded, .outcome = outcome };
        return .{
            .recorded = recorded,
            .cause = abort.error_name.?[0..abort.error_name_len],
            .consequences = abort.secondary_error_count,
            .outcome = outcome,
        };
    }
};

/// Bring a session to `state`, call `verb` on it, and report its end once its
/// transport ended `how`.
fn endAfter(state: State, takes_close: bool, verb: ?Verb, how: u32) !Report {
    if (state == .host_failed or state == .record_refused) {
        const sealed = try SealedPair.create();
        defer sealed.destroy();
        try sealed.pump();
        if (state == .host_failed) {
            var vow: u64 = 0;
            try harness.expectOk(cd.glowcap_host_session_fetch(sealed.pair.a, "widget", 6, &vow));
            try sealed.refuseTake();
        } else try sealed.refuseRecord();
        return feedAndReport(state, takes_close, verb, how, sealed.dialer, sealed.pair.a);
    }
    const client = try harness.newHost(0x9b);
    defer _ = cd.glowcap_host_release(client);
    const server = try harness.newHost(0x9c);
    defer _ = cd.glowcap_host_release(server);
    if (state == .dropped)
        return feedAndReport(state, takes_close, verb, how, client, try harness.dropDuplicate(server, client, "127.0.0.1:7019"));
    var dials = harness.Dials{};
    var watches = harness.Watches{};
    const pair = try harness.openPair(&.{ client, server }, client, server, "127.0.0.1:7018", &dials, &watches);
    const session = pair.a;
    var vow: u64 = 0;
    switch (state) {
        .host_failed, .record_refused, .dropped => unreachable,
        .finish_waiting => {
            try harness.expectOk(cd.glowcap_host_session_fetch(session, "widget", 6, &vow));
            try close(client, session, &harness.close_finish_unbounded, true);
            try std.testing.expectEqual(cd.GLOWCAP_LIFECYCLE_FINISHING, try lifecycle(session));
        },
        .refused_frame => try std.testing.expectEqual(c.GLOWCAP_ERR_CODEC, cd.glowcap_host_session_feed_bytes(session, "1:\xff", 3)),
        .finished => try close(client, session, &harness.close_finish_unbounded, false),
        .cancelled => try close(client, session, &harness.close_cancel, false),
        .expired => {
            try harness.expectOk(cd.glowcap_host_session_fetch(session, "widget", 6, &vow));
            try harness.expectOk(cd.glowcap_host_session_close(session, &harness.closeFinish(50), 100));
            var progress: u32 = 0;
            const rc = cd.glowcap_host_session_close_progress(session, 200, &progress);
            if (rc != c.GLOWCAP_ERR_TIMEOUT) try harness.expectOk(rc);
        },
        .host_closed => {
            try harness.expectOk(cd.glowcap_host_close(client, &harness.close_cancel, 100));
            var progress: u32 = 0;
            try harness.expectOk(cd.glowcap_host_close_progress(client, 100, &progress));
        },
        .partner_aborted => {
            try close(server, pair.b, &harness.close_cancel, true);
            _ = try harness.shuttle(pair.b, session);
        },
        .transport_reported => _ = try harness.transportEnded(session, "gone", 4, 0),
    }
    return feedAndReport(state, takes_close, verb, how, client, session);
}

/// A session that ended names itself in one CLOSE, taken before `verb` is
/// called or still queued behind it.
fn feedAndReport(state: State, takes_close: bool, verb: ?Verb, how: u32, host: ?*cd.GlowcapHost, session: ?*cd.GlowcapHostSession) !Report {
    var closes = try takeActions(host, session, takes_close);
    try std.testing.expectEqual(@intFromBool(takes_close and state != .finish_waiting), closes);
    if (verb) |fed| {
        // The waiting FINISH reads the frame, which no codec accepts.
        const waiting: i32 = if (fed == .resume_feed) c.GLOWCAP_OK else c.GLOWCAP_ERR_CODEC;
        const expected = if (state == .finish_waiting) waiting else c.GLOWCAP_ERR_CLOSED;
        try std.testing.expectEqual(expected, fed.call(session));
    }
    if (state != .finish_waiting) {
        closes += try takeActions(host, session, true);
        try std.testing.expectEqual(1, closes);
    }
    return Report.read(session, how);
}

test "libglowcap_host: a feed to a session that has ended is refused CLOSED and changes nothing it reports" {
    for (std.enums.values(State)) |state| for ([_]bool{ false, true }) |takes_close| {
        if (state == .finish_waiting and !takes_close) continue;
        for ([_]u32{ cd.GLOWCAP_TRANSPORT_ENDED, cd.GLOWCAP_TRANSPORT_READ_FAILED, cd.GLOWCAP_TRANSPORT_WRITE_FAILED, cd.GLOWCAP_TRANSPORT_ABANDONED }) |how| {
            errdefer std.debug.print("state={t} takes_close={} how={d}\n", .{ state, takes_close, how });
            const unfed = try endAfter(state, takes_close, null, how);
            for (std.enums.values(Verb)) |verb| {
                errdefer std.debug.print("verb={t}\n", .{verb});
                const fed = try endAfter(state, takes_close, verb, how);
                if (state != .finish_waiting) try std.testing.expectEqualDeep(unfed, fed);
            }
        }
    };
}

test "libglowcap_host: a take that loses the op:abort of a finish leaves nothing to take" {
    const sealed = try SealedPair.create();
    defer sealed.destroy();
    try sealed.pump();
    const session = sealed.pair.a;
    try close(sealed.dialer, session, &harness.close_finish_unbounded, true);
    try sealed.refuseTake();
    var info: c.GlowcapLastAbort = undefined;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_session_last_abort(session, &info));
    var frame: c.GlowcapManagedFrame = undefined;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, harness.takeOutbound(session, &frame));
    try std.testing.expectEqual(cd.GLOWCAP_SESSION_END_CLEAN, try harness.transportEnded(session, "gone", 4, 0));
}
