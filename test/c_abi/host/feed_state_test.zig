//! Every feed verb and a resume refuse a session that has ended with one code
//! and leave its end as it was. And what a failed take means once a session owes no output.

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
    cancelled,
    finished,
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
/// its CLOSE still queued.
fn takeActions(host: ?*cd.GlowcapHost, session: ?*cd.GlowcapHostSession, takes_close: bool) !void {
    var action: cd.GlowcapHostAction = undefined;
    while (takes_close or try lifecycle(session) != cd.GLOWCAP_LIFECYCLE_TERMINATING) {
        const rc = cd.glowcap_host_next_action(host, &action);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return;
        try harness.expectOk(rc);
    }
}

fn close(host: ?*cd.GlowcapHost, session: ?*cd.GlowcapHostSession, options: *const cd.GlowcapCloseOptions, takes_close: bool) !void {
    try harness.expectOk(cd.glowcap_host_session_close(session, options, 100));
    var state: u32 = 0;
    try harness.expectOk(cd.glowcap_host_session_close_progress(session, 100, &state));
    try takeActions(host, session, takes_close);
}

/// What a session says of its end.
const Report = struct {
    recorded: i32,
    cause: []const u8 = "",
    consequences: u32 = 0,
    outcome: u32,

    fn read(session: ?*cd.GlowcapHostSession) !Report {
        var abort: c.GlowcapLastAbort = undefined;
        const recorded = cd.glowcap_host_session_last_abort(session, &abort);
        const outcome = try harness.transportClosed(session, "let go", cd.GLOWCAP_TRANSPORT_ABANDONED, 0);
        if (recorded != c.GLOWCAP_OK) return .{ .recorded = recorded, .outcome = outcome };
        return .{
            .recorded = recorded,
            .cause = abort.error_name.?[0..abort.error_name_len],
            .consequences = abort.secondary_error_count,
            .outcome = outcome,
        };
    }
};

/// Bring a session to `state`, call `verb` on it, and report its end.
fn endAfter(state: State, takes_close: bool, verb: ?Verb) !Report {
    if (state == .host_failed) {
        const sealed = try SealedPair.create();
        defer sealed.destroy();
        try sealed.pump();
        var vow: u64 = 0;
        try harness.expectOk(cd.glowcap_host_session_fetch(sealed.pair.a, "widget", 6, &vow));
        try sealed.refuseTake();
        try takeActions(sealed.dialer, sealed.pair.a, takes_close);
        if (verb) |fed| try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, fed.call(sealed.pair.a));
        return Report.read(sealed.pair.a);
    }
    const client = try harness.newHost(0x9b);
    defer _ = cd.glowcap_host_release(client);
    const server = try harness.newHost(0x9c);
    defer _ = cd.glowcap_host_release(server);
    var dials = harness.Dials{};
    var watches = harness.Watches{};
    const pair = try harness.openPair(&.{ client, server }, client, server, "127.0.0.1:7018", &dials, &watches);
    const session = pair.a;
    var vow: u64 = 0;
    switch (state) {
        .host_failed => unreachable,
        .finish_waiting => {
            try harness.expectOk(cd.glowcap_host_session_fetch(session, "widget", 6, &vow));
            try close(client, session, &harness.close_finish_unbounded, true);
            try std.testing.expectEqual(cd.GLOWCAP_LIFECYCLE_FINISHING, try lifecycle(session));
        },
        .refused_frame => try std.testing.expectEqual(c.GLOWCAP_ERR_CODEC, cd.glowcap_host_session_feed_bytes(session, "1:\xff", 3)),
        .finished => try close(client, session, &harness.close_finish_unbounded, takes_close),
        .cancelled => try close(client, session, &harness.close_cancel, takes_close),
        .partner_aborted => {
            try close(server, pair.b, &harness.close_cancel, true);
            _ = try harness.shuttle(pair.b, session);
            try takeActions(client, session, takes_close);
        },
        .transport_reported => {
            _ = try harness.transportEnded(session, "gone", 4, 0);
            try takeActions(client, session, takes_close);
        },
    }
    if (verb) |fed| {
        // The waiting FINISH reads the frame, which no codec accepts.
        const waiting: i32 = if (fed == .resume_feed) c.GLOWCAP_OK else c.GLOWCAP_ERR_CODEC;
        const expected = if (state == .finish_waiting) waiting else c.GLOWCAP_ERR_CLOSED;
        try std.testing.expectEqual(expected, fed.call(session));
    }
    return Report.read(session);
}

test "libglowcap_host: a feed to a session that has ended is refused CLOSED and changes nothing it reports" {
    for (std.enums.values(State)) |state| for ([_]bool{ false, true }) |takes_close| {
        const unfed = try endAfter(state, takes_close, null);
        for (std.enums.values(Verb)) |verb| {
            errdefer std.debug.print("state={t} takes_close={} verb={t}\n", .{ state, takes_close, verb });
            const fed = try endAfter(state, takes_close, verb);
            if (state != .finish_waiting) try std.testing.expectEqualDeep(unfed, fed);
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
