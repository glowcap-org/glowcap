//! `glowcap_host_ref_release` states which refusals of a release clear with
//! time, `glowcap_host_next_action` states it for an action's answer, and
//! `glowcap_host_session_feed` and its siblings for input. A binding keeps a
//! released occurrence for those two codes and drops it for every other, so an
//! error the core retries (`host/pump.retriesLater`) with another code would leak
//! what it names, and a final error with one of the two would be retried forever.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const glowcap = @import("glowcap");
const harness = @import("harness.zig");
const behaviors = @import("behaviors.zig");
const CountingHost = @import("../../support/c_abi_counting_alloc.zig").CountingHost;
const core = glowcap.driver.core;
const stream_framing = glowcap.foundation.stream_framing;
const expectOk = harness.expectOk;

/// Check each error `verb` can return: one the core retries has a retry code,
/// and the final ones that share such a code are exactly `coincident`. A name
/// the type gains or loses fails here until this file says what it means.
/// Returns how many errors the core retries.
fn expectRetryCodes(comptime verb: anytype, comptime coincident: []const anyerror) !usize {
    const Refusal = @typeInfo(@typeInfo(@TypeOf(verb)).@"fn".return_type.?).error_union.error_set;
    const names = @typeInfo(Refusal).error_set.error_names.?;
    var retried: usize = 0;
    var shared: usize = 0;
    var failed = false;
    inline for (names) |name| {
        const err = @field(Refusal, name);
        const code = cd.testing.error_projection.fromError(err);
        const clears = code == c.GLOWCAP_ERR_INTERNAL or code == c.GLOWCAP_ERR_WOULD_BLOCK;
        const retries = core.testing.retriesLater(err);
        retried += @intFromBool(retries);
        const listed = std.mem.findScalar(anyerror, coincident, err) != null;
        shared += @intFromBool(listed);
        if (clears != (retries or listed) or (retries and listed)) {
            std.debug.print("{s}: code {d}, retries {}, listed {}\n", .{ name, code, retries, listed });
            failed = true;
        }
    }
    if (failed) return error.RetryCodeMismatch;
    try std.testing.expectEqual(coincident.len, shared);
    return retried;
}

/// In the type of every verb that sends, because the engine has one send. A
/// release's GC message issues no capability id and adds no proxy recipient,
/// so a release raises neither.
const send_only = [_]anyerror{ error.CapabilitySpaceExhausted, error.ProxyRecipientCapExceeded };

test "a refused release has a retry code exactly when the core retries its error" {
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.releaseCapability, &send_only));
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.vowRelease, &send_only));
    // A session's release takes no memory and sends nothing. The two refusals a
    // caller can meet are misuse. The rest name a Vat or an ingress that is gone,
    // which no live session handle has. A session is released only outside a
    // turn, where no ingress is busy.
    for ([_]anyerror{ error.ReenteredHost, error.WrongThread }) |err|
        try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.testing.error_projection.fromError(err));
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.releaseSession, &.{error.IngressBusy}));
    // Abandoning a deferred answer takes memory for its message and sends
    // nothing itself. Its type is the Vat's whole refusal set, and a settle
    // raises none of the three listed.
    try std.testing.expectEqual(@as(usize, 1), try expectRetryCodes(core.Host.resolverAbandon, &.{ error.IngressBusy, error.NotQuiescent, error.ResourceExhausted }));
}

/// Final errors in the type of every verb that can serve an event. A resume
/// meets them only in input it already took, and that ends the session with a
/// last-abort, which is how the header tells them from a refusal that clears. A
/// feed returns success once it took its frame, and the CLOSE names them.
const served = [_]anyerror{
    error.CapabilitySpaceExhausted,
    error.ProxyRecipientCapExceeded,
    error.SessionOperationLimitReached,
    error.HandshakeIncomplete,
    error.PromisePending,
    error.IngressBusy,
    error.PreparedSettlementConsumed,
    error.NotQuiescent,
    error.ResourceExhausted,
    error.EventServeOutOfMemory,
};

test "only a dial answer has a retry code" {
    // A gift id or a cancelled dial is answered on memory the Host already
    // holds, so its refusals are misuse and a binding never repeats the call.
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.provideGiftId, &.{}));
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.giftIdFailed, &.{}));
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.dialCancelled, &.{}));
    // Queueing the ticket's next route can meet a lack of memory.
    try std.testing.expectEqual(@as(usize, 1), try expectRetryCodes(core.Host.dialFailed, &.{}));
    // An answer that names a session not open yet is refused until it opens,
    // and one at its operation limit until an operation settles.
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.exporterDialed, &.{ error.SessionOperationLimitReached, error.HandshakeIncomplete, error.PromisePending }));
    // An open serves no event, and the Host's session limit clears when a
    // session is released.
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.openPendingDial, &(served ++ .{ error.SessionLimitReached, error.RetainOverflow })));
}

test "a refused feed, resume or take has a retry code exactly when the core retries its error" {
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.feed, &served));
    const streamed = served ++ .{error.StreamTailOutOfMemory};
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.feedBytes, &streamed));
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.feedTransportPacket, &streamed));
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.HostSession.resumeFeed, &streamed));
    // A take returns the Host's whole refusal set and raises none of these.
    const unraised = [_]anyerror{ error.SessionOperationLimitReached, error.HandshakeIncomplete, error.PromisePending };
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.HostSession.takeStreamOutbound, &unraised));
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.HostSession.takeTransportOutbound, &unraised));
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.nextAction, &unraised));
}

/// A server whose session opened on a chunk that also carried a fetch, which
/// the Host holds until the server resumes it.
const HeldFetch = struct {
    memory: CountingHost = .{},
    context: ?*c.GlowcapContext = null,
    client: ?*cd.GlowcapHost = null,
    server: ?*cd.GlowcapHost = null,
    pair: harness.Pair = .{ .a = null, .b = null },
    vow: u64 = 0,
    counter: behaviors.Counter = .{},

    fn init(self: *HeldFetch) !void {
        self.* = .{};
        errdefer self.deinit();
        const spec = self.memory.spec();
        try expectOk(c.glowcap_context_new_with_allocator(&spec, &self.context));
        const seed = harness.hostSeed(0xc2);
        try expectOk(cd.glowcap_host_new_in(self.context, &seed, seed.len, harness.frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &self.server));
        self.client = try harness.newHost(0xc1);
        const address = "127.0.0.1:7341";
        try harness.setAdvertisedLocator(self.server, harness.tcpLocator(address));
        try expectOk(harness.openAccepted(self.server, "tcp", 3, &self.pair.b));
        try expectOk(harness.openDialed(self.client, "tcp", 3, address, address.len, &self.pair.a));
        try std.testing.expect(try harness.shuttle(self.pair.b, self.pair.a));
        try expectOk(cd.glowcap_host_session_fetch(self.pair.a, "widget", 6, &self.vow));

        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(std.testing.allocator);
        while (true) {
            var frame: c.GlowcapManagedFrame = undefined;
            const rc = harness.takeOutbound(self.pair.a, &frame);
            if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) break;
            try expectOk(rc);
            defer c.glowcap_managed_frame_release(&frame);
            var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
            try stream.appendSlice(std.testing.allocator, stream_framing.renderPrefix(&prefix, frame.len));
            try stream.appendSlice(std.testing.allocator, frame.bytes.?[0..frame.len]);
        }
        try expectOk(cd.glowcap_host_session_feed_bytes(self.pair.b, stream.items.ptr, stream.items.len));
        try std.testing.expect(cd.glowcap_host_session_is_open(self.pair.b) != 0);
        var local: c.GlowcapReference = .{ .id = 0 };
        try expectOk(cd.glowcap_host_session_publish(self.pair.b, "widget", 6, behaviors.widgetBehavior, &self.counter, null, &local));
    }

    fn deinit(self: *HeldFetch) void {
        _ = cd.glowcap_host_release(self.server);
        _ = cd.glowcap_host_release(self.client);
        c.glowcap_context_release(self.context);
    }

    /// Resume with `granted` allocations and none after them.
    fn resumeWith(self: *HeldFetch, granted: usize) i32 {
        self.memory.allocations_before_failure = granted;
        defer self.memory.allocations_before_failure = null;
        return cd.glowcap_host_session_resume_feed(self.pair.b);
    }

    fn expectAnswered(self: *HeldFetch) !void {
        var dials: harness.Dials = .{};
        var watches: harness.Watches = .{};
        var fetched: harness.CapturedSettle = .{};
        watches.add(self.client, self.vow, &fetched);
        try harness.pump(&.{ self.client, self.server }, &.{self.pair}, &dials, &watches);
        _ = try fetched.requireRef();
    }
};

test "a resume refused for memory keeps its input unless a last-abort says the session ended" {
    var retried: usize = 0;
    var ended: usize = 0;
    for (0..256) |granted| {
        var held: HeldFetch = undefined;
        try held.init();
        defer held.deinit();
        const refused = held.memory.refused;
        const rc = held.resumeWith(granted);
        const met_pressure = held.memory.refused != refused;
        var abort: c.GlowcapLastAbort = undefined;
        const aborted = cd.glowcap_host_session_last_abort(held.pair.b, &abort);
        errdefer std.debug.print("granted {d}: rc {d}, last_abort {d}\n", .{ granted, rc, aborted });
        if (aborted == c.GLOWCAP_OK) {
            // What it had already taken could not be served or answered.
            try std.testing.expectStringEndsWith(abort.error_name.?[0..abort.error_name_len], "OutOfMemory");
            try std.testing.expectEqual(cd.GLOWCAP_SESSION_END_SESSION, try harness.transportClosed(held.pair.b, "gone", cd.GLOWCAP_TRANSPORT_ENDED, 0));
            ended += 1;
            continue;
        }
        try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, aborted);
        if (rc != c.GLOWCAP_OK) {
            try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, rc);
            retried += 1;
            try expectOk(cd.glowcap_host_session_resume_feed(held.pair.b));
        }
        try held.expectAnswered();
        if (!met_pressure) break;
    } else return error.ResumeNeverFitItsMemory;
    try std.testing.expect(retried != 0);
    try std.testing.expect(ended != 0);
}
