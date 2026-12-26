//! A told call has nobody to answer, so the Context's failure journal keeps
//! what its behavior refused with. The wire carries nothing about it.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");

const harness = @import("harness.zig");
const expectOk = harness.expectOk;

/// `code` returns a refusal, `break` breaks the call with its own text and
/// returns OK as every binding does, and `pass` hands the call to `target`.
/// Anything else succeeds.
const Refuser = struct {
    target: c.GlowcapReference = .{ .id = 0 },
    calls: usize = 0,

    const reason = "the ledger is closed";

    fn behavior(
        ctx: ?*anyopaque,
        turn: ?*cd.GlowcapHostTurn,
        verb: ?[*]const u8,
        len: usize,
        _: ?[*]const c.GlowcapArgument,
        _: usize,
        reply: ?*c.GlowcapArgument,
    ) callconv(.c) i32 {
        const self: *Refuser = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        reply.?.* = harness.argBase();
        const method = verb.?[0..len];
        if (std.mem.eql(u8, method, "code")) return c.GLOWCAP_ERR_INVALID_ARGUMENT;
        if (std.mem.eql(u8, method, "break")) return cd.glowcap_host_turn_break(turn, reason, reason.len);
        if (std.mem.eql(u8, method, "pass")) return cd.glowcap_host_turn_forward(turn, &self.target, "break", 5, null, 0, reply);
        return c.GLOWCAP_OK;
    }
};

const Journal = struct {
    context: *c.GlowcapContext,
    host_id: u64,

    fn expectOne(self: Journal, message: []const u8) !void {
        var event: c.GlowcapFailureEvent = undefined;
        var payload: [512]u8 = undefined;
        var required: usize = 0;
        try expectOk(c.glowcap_context_next_failure(self.context, &event, &payload, payload.len, &required));
        try std.testing.expectEqual(c.GLOWCAP_FAILURE_LAYER_APPLICATION_OBSERVER, event.layer);
        try std.testing.expectEqual(c.GLOWCAP_FAILURE_SCOPE_HOST, event.scope_kind);
        try std.testing.expectEqual(self.host_id, event.scope_id);
        try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, event.primary_result);
        try std.testing.expectEqualStrings("tell.behavior", event.operation.?[0..event.operation_len]);
        try std.testing.expectEqualStrings("ForeignBehaviorBroke", event.primary_name.?[0..event.primary_name_len]);
        try std.testing.expectEqualStrings(message, event.primary_message.?[0..event.primary_message_len]);
        try self.expectEmpty();
    }

    fn expectEmpty(self: Journal) !void {
        var event: c.GlowcapFailureEvent = undefined;
        var required: usize = 0;
        try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, c.glowcap_context_next_failure(self.context, &event, null, 0, &required));
    }
};

const Fixture = struct {
    context: ?*c.GlowcapContext = null,
    host: ?*cd.GlowcapHost = null,
    refuser: Refuser = .{},
    reference: c.GlowcapReference = undefined,

    fn init(self: *Fixture) !Journal {
        try expectOk(c.glowcap_context_new(&self.context));
        const seed = harness.hostSeed(0x51);
        try expectOk(cd.glowcap_host_new_in(self.context, &seed, seed.len, harness.frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &self.host));
        try expectOk(cd.glowcap_host_spawn(self.host, Refuser.behavior, &self.refuser, null, &self.reference));
        self.refuser.target = self.reference;
        var id: u64 = 0;
        try expectOk(cd.glowcap_host_diagnostic_id(self.host, &id));
        return .{ .context = self.context.?, .host_id = id };
    }

    /// A local tell queues its turn, and the action drain runs it.
    fn drain(self: *Fixture) !void {
        var action: cd.GlowcapHostAction = undefined;
        try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_next_action(self.host, &action));
    }

    fn deinit(self: *Fixture) void {
        _ = cd.glowcap_host_release(self.host);
        c.glowcap_context_release(self.context);
    }
};

test "a behavior told on its own Host leaves one record when it refuses" {
    var f: Fixture = .{};
    defer f.deinit();
    const journal = try f.init();
    for ([_]struct { []const u8, []const u8 }{
        .{ "code", "ForeignBehaviorBroke" },
        .{ "break", Refuser.reason },
        // The forwarder succeeded, so the record is its target's alone.
        .{ "pass", Refuser.reason },
    }) |case| {
        const verb, const message = case;
        try expectOk(cd.glowcap_host_tell(f.host, &f.reference, verb.ptr, verb.len, null, 0));
        try f.drain();
        try journal.expectOne(message);
    }
    try expectOk(cd.glowcap_host_tell(f.host, &f.reference, "note", 4, null, 0));
    try f.drain();
    try std.testing.expectEqual(@as(usize, 5), f.refuser.calls);
    try journal.expectEmpty();
}

test "a behavior a partner tells leaves one local record and nothing on the wire" {
    var f: Fixture = .{};
    defer f.deinit();
    const journal = try f.init();
    const partner = try harness.newHost(0x52);
    defer _ = cd.glowcap_host_release(partner);
    try expectOk(cd.glowcap_host_publish(f.host, "ledger", 6, Refuser.behavior, &f.refuser, null));

    const hosts = [_]?*cd.GlowcapHost{ partner, f.host };
    var dials: harness.Dials = .{};
    var watches: harness.Watches = .{};
    const pair = try harness.openPair(&hosts, partner, f.host, "127.0.0.1:7061", &dials, &watches);
    var fetched: harness.CapturedSettle = .{};
    var vow: u64 = 0;
    try expectOk(cd.glowcap_host_session_fetch(pair.a, "ledger", 6, &vow));
    watches.add(partner, vow, &fetched);
    try harness.pump(&hosts, &.{pair}, &dials, &watches);
    const ledger = try fetched.requireRef();

    for ([_]struct { []const u8, []const u8 }{
        .{ "code", "ForeignBehaviorBroke" },
        .{ "break", Refuser.reason },
        .{ "pass", Refuser.reason },
    }) |case| {
        const verb, const message = case;
        try expectOk(cd.glowcap_host_session_tell(pair.a, &ledger, verb.ptr, verb.len, null, 0));
        // One delivery crosses, and the Host that ran it writes nothing back.
        try std.testing.expect(try harness.shuttle(pair.a, pair.b));
        try std.testing.expect(!try harness.shuttle(pair.b, pair.a));
        try journal.expectOne(message);
    }

    // The caller of an answered call hears the refusal, so nothing is kept.
    var answered: harness.CapturedSettle = .{};
    try expectOk(cd.glowcap_host_session_send(pair.a, &ledger, "break", 5, null, 0, &vow));
    watches.add(partner, vow, &answered);
    try harness.pump(&hosts, &.{pair}, &dials, &watches);
    try std.testing.expectEqual(harness.CapturedSettle.Outcome.failed, answered.kind);
    try journal.expectEmpty();
}
