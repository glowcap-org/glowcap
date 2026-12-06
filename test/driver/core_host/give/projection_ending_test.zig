//! A promise the Host projected onto two sessions settles, and one recipient's
//! session has filled the store of answers this Host sent it, so it can never
//! take the settlement. Only that recipient's session ends, with the cause.
//! The other recipient hears the settlement, the projection leaves the row,
//! and the Node queue empties so the Host's other verbs run.
const std = @import("std");
const glowcap = @import("glowcap");
const BreakCause = glowcap.foundation.break_cause.BreakCause;
const capture = @import("../../../support/capture.zig");
const trio = @import("../../vow_capability/trio.zig");
const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const Trio = trio.Trio;
const ReaderB = trio.ReaderB;
const ReaderC = trio.ReaderC;
const GreeterB = trio.GreeterB;

/// The abort the table gives the refusal a full answer store raises, which is
/// all the partner hears of it.
fn fullStoreAbort() engine.abort_projection.InboundAbort {
    return engine.abort_projection.abortForError(error.RetainedAnswerCapExceeded).?;
}

/// A pending vow passed to both recipients, each listening on it, with the
/// second recipient's store of sent answers full.
const Fixture = struct {
    t: Trio,
    cap: driver.Capability,
    b_sent: capture.CapturedString = .{},
    c_sent: capture.CapturedString = .{},

    fn init(f: *Fixture) !void {
        f.* = .{ .t = undefined, .cap = undefined };
        try f.t.init();
        errdefer f.t.deinit();
        const vow = try f.t.ask();
        f.cap = try f.t.a.vowCapability(vow);
        try f.t.passToB(f.cap);
        try trio.listenOn(&f.t.b, ReaderB.send_vow, &f.b_sent);
        try f.t.passToC(f.cap);
        try trio.listenOn(&f.t.c, ReaderC.send_vow, &f.c_sent);
        try f.t.expectState(f.cap, .pending);
        try std.testing.expectEqual(@as(usize, 2), f.projections());

        const state = &f.t.ac.a.served.port.peer.session_state;
        state.limits.max_retained_sent_answer_bytes = @intCast(state.retained_sent_answer_bytes);
    }

    fn projections(f: *Fixture) usize {
        const id = f.t.a.capabilities.resolve(f.cap).?.deferred;
        return f.t.a.capability_promises.get(id).?.projections.items.len;
    }

    fn deinit(f: *Fixture) void {
        f.t.deinit();
    }

    /// A later verb on the healthy session runs, and only the full session
    /// ended, and its partner was told the abort the table gives that refusal,
    /// never its error name.
    fn expectOnlyFullSessionEnded(f: *Fixture) !void {
        const probe = try f.t.fetchHeldOn(&f.t.a, f.t.ab.a, "reader");
        try std.testing.expect(f.t.ab.a.sessionOpen());
        try std.testing.expect(f.t.ab.a.lastAbort() == null);
        try std.testing.expect(f.t.ac.a.isTerminating());
        const own = f.t.ac.a.lastAbort() orelse return error.NoCauseRecorded;
        try std.testing.expectEqualStrings("RetainedAnswerCapExceeded", own.error_name);
        const cause = f.t.ac.b.served.partnerAbort() orelse return error.NoAbortHeard;
        try std.testing.expectEqual(@as(model.AbortKind, fullStoreAbort().kind), cause.kind);
        try std.testing.expectEqualStrings(fullStoreAbort().message, cause.message);
        try std.testing.expect(!f.t.a.node.hasAction());
        try f.t.a.releaseCapability(probe, 1);
        try std.testing.expectEqual(@as(usize, 0), f.projections());
    }
};

test "core host: a settlement one projection recipient's full answer store refuses ends only that session" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const target = try f.t.b.spawn(f.t.ab.b, driver.core.Hosting(trio.Target), .{ .inner = .{} });
    defer f.t.b.releaseCapabilityTerminal(target, null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try f.t.b.resolverFulfillValue(GreeterB.resolver, .{ .capability = target }, arena.allocator());
    try f.t.pump();

    try f.expectOnlyFullSessionEnded();
    try std.testing.expect(f.b_sent.fired and !f.b_sent.broken);
    try std.testing.expectEqualStrings("from the target", f.b_sent.text());
    try std.testing.expect(f.c_sent.broken);
    try std.testing.expect(std.mem.find(u8, f.c_sent.text(), fullStoreAbort().message) != null);
    try f.t.expectState(f.cap, .fulfilled);
    try f.t.a.releaseCapability(f.cap, 1);
}

test "core host: a break one projection recipient's full answer store refuses ends only that session" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.t.b.resolverBreak(GreeterB.resolver, .{ .detail = "no greeting", .cause = BreakCause{} });
    try f.t.pump();

    try f.expectOnlyFullSessionEnded();
    try std.testing.expect(f.b_sent.fired and f.b_sent.broken);
    try std.testing.expectEqualStrings("no greeting", f.b_sent.text());
    try std.testing.expect(f.c_sent.broken);
    try std.testing.expect(std.mem.find(u8, f.c_sent.text(), fullStoreAbort().message) != null);
    try f.t.expectState(f.cap, .broken);
    try f.t.a.releaseCapability(f.cap, 1);
}
