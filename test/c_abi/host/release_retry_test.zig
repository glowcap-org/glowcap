//! `glowcap_host_ref_release` states which refusals of a release clear with
//! time, `glowcap_host_next_action` states it for an action's answer, and
//! `glowcap_host_session_resume_feed` for held input. A binding keeps a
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

/// Final errors that share a retry code and that no release raises. A release
/// issues no capability id and adds no proxy recipient: those two are in its
/// type because a GC message is sent through the engine's one send. A session
/// is released only outside a turn, where no ingress is busy.
const unraised = [_]anyerror{ error.CapabilitySpaceExhausted, error.ProxyRecipientCapExceeded, error.IngressBusy };

/// Check each error `release` can return, and count the ones that clear.
fn expectRetryCodes(comptime release: anytype) !usize {
    const Refusal = @typeInfo(@typeInfo(@TypeOf(release)).@"fn".return_type.?).error_union.error_set;
    const names = @typeInfo(Refusal).error_set.error_names.?;
    var retried: usize = 0;
    inline for (names) |name| {
        const err = @field(Refusal, name);
        const code = cd.testing.error_projection.fromError(err);
        const clears = code == c.GLOWCAP_ERR_INTERNAL or code == c.GLOWCAP_ERR_WOULD_BLOCK;
        const retries = core.testing.retriesLater(err);
        errdefer std.debug.print("{s}: code {d}, retries {}\n", .{ name, code, retries });
        if (std.mem.findScalar(anyerror, &unraised, err) == null)
            try std.testing.expectEqual(retries, clears);
        retried += @intFromBool(retries);
    }
    return retried;
}

test "a refused release has a retry code exactly when the core retries its error" {
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.releaseCapability));
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.vowRelease));
    // A session's release takes no memory and sends nothing. The two refusals a
    // caller can meet are misuse. The rest name a Vat or an ingress that is gone,
    // which no live session handle has.
    for ([_]anyerror{ error.ReenteredHost, error.WrongThread }) |err|
        try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.testing.error_projection.fromError(err));
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.releaseSession));
}

test "only a dial answer has a retry code" {
    // A gift id or a cancelled dial is answered on memory the Host already
    // holds, so its refusals are misuse and a binding never repeats the call.
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.provideGiftId));
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.giftIdFailed));
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.dialCancelled));
    // Queueing the ticket's next route can meet a lack of memory.
    try std.testing.expectEqual(@as(usize, 1), try expectRetryCodes(core.Host.dialFailed));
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
