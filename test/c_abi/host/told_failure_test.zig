//! A told call has nobody to answer, so the Context's failure journal keeps
//! what its behavior refused with. The wire carries nothing about it.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");

const harness = @import("harness.zig");
const expectOk = harness.expectOk;

/// `code` returns a refusal, `break` breaks the call with its own text and
/// returns OK, and `pass` hands the call to `target`. `busy` releases what it
/// was handed, breaks with its text, and returns would-block. `stray` returns
/// a number outside the ABI's set. `later` defers its answer. Anything else succeeds.
const Refuser = struct {
    target: c.GlowcapReference = .{ .id = 0 },
    calls: usize = 0,
    host: ?*cd.GlowcapHost = null,
    released: i32 = c.GLOWCAP_ERR_NOT_FOUND,
    resolver: u64 = 0,

    const reason = "the ledger is closed";

    fn behavior(
        ctx: ?*anyopaque,
        turn: ?*cd.GlowcapHostTurn,
        verb: ?[*]const u8,
        len: usize,
        args: ?[*]const c.GlowcapArgument,
        args_len: usize,
        reply: ?*c.GlowcapArgument,
    ) callconv(.c) i32 {
        const self: *Refuser = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        reply.?.* = harness.argBase();
        const method = verb.?[0..len];
        if (std.mem.eql(u8, method, "code")) return c.GLOWCAP_ERR_INVALID_ARGUMENT;
        if (std.mem.eql(u8, method, "break")) return cd.glowcap_host_turn_break(turn, reason, reason.len);
        if (std.mem.eql(u8, method, "stray")) return -99;
        if (std.mem.eql(u8, method, "later")) return cd.glowcap_host_turn_defer(turn, &self.resolver);
        if (std.mem.eql(u8, method, "busy")) {
            if (args_len != 0) self.released = cd.glowcap_host_ref_release(self.host, &args.?[0].reference, 1);
            const broke = cd.glowcap_host_turn_break(turn, reason, reason.len);
            return if (broke == c.GLOWCAP_OK) c.GLOWCAP_ERR_WOULD_BLOCK else broke;
        }
        if (std.mem.eql(u8, method, "pass")) return cd.glowcap_host_turn_forward(turn, &self.target, "break", 5, null, 0, reply);
        return c.GLOWCAP_OK;
    }
};

const Journal = struct {
    context: *c.GlowcapContext,
    host_id: u64,

    fn expectOne(self: Journal, message: []const u8, result: i32) !void {
        return self.expectRecord(c.GLOWCAP_FAILURE_LAYER_APPLICATION_OBSERVER, "ForeignBehaviorBroke", message, result);
    }

    fn expectRecord(self: Journal, layer: u32, name: []const u8, message: []const u8, result: i32) !void {
        var event: c.GlowcapFailureEvent = undefined;
        var payload: [512]u8 = undefined;
        var required: usize = 0;
        try expectOk(c.glowcap_context_next_failure(self.context, &event, &payload, payload.len, &required));
        try std.testing.expectEqual(layer, event.layer);
        try std.testing.expectEqual(c.GLOWCAP_FAILURE_SCOPE_HOST, event.scope_kind);
        try std.testing.expectEqual(self.host_id, event.scope_id);
        try std.testing.expectEqual(result, event.primary_result);
        try std.testing.expectEqualStrings("tell.behavior", event.operation.?[0..event.operation_len]);
        try std.testing.expectEqualStrings(name, event.primary_name.?[0..event.primary_name_len]);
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
        self.refuser.host = self.host;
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

/// The verb told, the message its record keeps, and the record's result.
const refusals = [_]struct { []const u8, []const u8, i32 }{
    .{ "code", "ForeignBehaviorBroke", c.GLOWCAP_ERR_INVALID_ARGUMENT },
    .{ "busy", Refuser.reason, c.GLOWCAP_ERR_WOULD_BLOCK },
    .{ "stray", "ForeignBehaviorBroke", c.GLOWCAP_ERR_INTERNAL },
    // A break returned with OK names no code.
    .{ "break", Refuser.reason, c.GLOWCAP_ERR_INTERNAL },
    // The forwarder succeeded, so the record is its target's alone.
    .{ "pass", Refuser.reason, c.GLOWCAP_ERR_INTERNAL },
};

test "a behavior told on its own Host leaves one record when it refuses" {
    var f: Fixture = .{};
    defer f.deinit();
    const journal = try f.init();
    for (refusals) |case| {
        const verb, const message, const result = case;
        try expectOk(cd.glowcap_host_tell(f.host, &f.reference, verb.ptr, verb.len, null, 0));
        try f.drain();
        try journal.expectOne(message, result);
    }
    try expectOk(cd.glowcap_host_tell(f.host, &f.reference, "note", 4, null, 0));
    try f.drain();
    try std.testing.expectEqual(@as(usize, 7), f.refuser.calls);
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

    for (refusals) |case| {
        const verb, const message, const result = case;
        try expectOk(cd.glowcap_host_session_tell(pair.a, &ledger, verb.ptr, verb.len, null, 0));
        // One delivery crosses, and the Host that ran it writes nothing back.
        try std.testing.expect(try harness.shuttle(pair.a, pair.b));
        try std.testing.expect(!try harness.shuttle(pair.b, pair.a));
        try journal.expectOne(message, result);
    }

    // The caller of an answered call hears the refusal, so nothing is kept.
    var answered: harness.CapturedSettle = .{};
    try expectOk(cd.glowcap_host_session_send(pair.a, &ledger, "break", 5, null, 0, &vow));
    watches.add(partner, vow, &answered);
    try harness.pump(&hosts, &.{pair}, &dials, &watches);
    try std.testing.expectEqual(harness.CapturedSettle.Outcome.failed, answered.kind);
    try journal.expectEmpty();
}

test "a told refusal that gave back its argument leaves the caller's reference whole" {
    var f: Fixture = .{};
    defer f.deinit();
    const journal = try f.init();
    var argument = harness.argBase();
    argument.kind = c.GLOWCAP_ARG_REFERENCE;
    argument.reference = f.reference;
    try expectOk(cd.glowcap_host_tell(f.host, &f.reference, "busy", 4, @ptrCast(&argument), 1));
    try f.drain();
    try expectOk(f.refuser.released);
    try journal.expectOne(Refuser.reason, c.GLOWCAP_ERR_WOULD_BLOCK);
    try expectOk(cd.glowcap_host_ref_release(f.host, &f.reference, 1));
    try std.testing.expect(cd.glowcap_host_ref_release(f.host, &f.reference, 1) != c.GLOWCAP_OK);
}

test "a tell queued on a promise that takes no message leaves the record a direct tell's refusal names" {
    const no_answer = "no answer today";
    const cases = [_]struct { breaks: bool, name: []const u8, message: []const u8 }{
        .{ .breaks = false, .name = "UncallableTarget", .message = "UncallableTarget" },
        .{ .breaks = true, .name = "PromiseBroken", .message = no_answer },
    };
    for (cases) |case| {
        var f: Fixture = .{};
        defer f.deinit();
        const journal = try f.init();
        const partner = try harness.newHost(0x53);
        defer _ = cd.glowcap_host_release(partner);
        var asked: Refuser = .{};
        try expectOk(cd.glowcap_host_publish(partner, "ledger", 6, Refuser.behavior, &asked, null));
        const hosts = [_]?*cd.GlowcapHost{ f.host, partner };
        var dials: harness.Dials = .{};
        var watches: harness.Watches = .{};
        const pair = try harness.openPair(&hosts, f.host, partner, "127.0.0.1:7062", &dials, &watches);
        var fetched: harness.CapturedSettle = .{};
        var vow: u64 = 0;
        try expectOk(cd.glowcap_host_session_fetch(pair.a, "ledger", 6, &vow));
        watches.add(f.host, vow, &fetched);
        try harness.pump(&hosts, &.{pair}, &dials, &watches);
        const ledger = try fetched.requireRef();

        try expectOk(cd.glowcap_host_session_send(pair.a, &ledger, "later", 5, null, 0, &vow));
        var promise: c.GlowcapReference = undefined;
        try expectOk(cd.glowcap_host_vow_capability(f.host, vow, &promise));
        try expectOk(cd.glowcap_host_session_tell(pair.a, &promise, "note", 4, null, 0));
        try harness.pump(&hosts, &.{pair}, &dials, &watches);
        try journal.expectEmpty();

        const data = harness.argInt(7);
        try expectOk(if (case.breaks)
            cd.glowcap_host_resolver_break(partner, asked.resolver, no_answer, no_answer.len)
        else
            cd.glowcap_host_resolver_fulfill(partner, asked.resolver, &data));
        try harness.pump(&hosts, &.{pair}, &dials, &watches);

        const direct = cd.glowcap_host_session_tell(pair.a, &promise, "note", 4, null, 0);
        try std.testing.expect(direct != c.GLOWCAP_OK);
        try journal.expectRecord(c.GLOWCAP_FAILURE_LAYER_CORE, case.name, case.message, direct);
    }
}
