//! A handoff sent without an answer has nobody to tell when its gift id never
//! arrives or its legs cannot be built. The C Host records that cause in its
//! Context's failure journal, and without a Context it returns the cause.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");

const harness = @import("harness.zig");
const behaviors = @import("behaviors.zig");
const CountingHost = @import("../../support/c_abi_counting_alloc.zig").CountingHost;
const expectOk = harness.expectOk;

const gift_id: [32]u8 = @splat(0x5a);

/// A gifter holding one capability from an exporter and one from a recipient,
/// so a tell of the first to the second is a handoff with no answer.
const Introduction = struct {
    exporter: ?*cd.GlowcapHost,
    recipient: ?*cd.GlowcapHost,
    gifter: ?*cd.GlowcapHost,
    session: ?*cd.GlowcapHostSession,
    gift: c.GlowcapReference,
    target: c.GlowcapReference,
    counters: [2]behaviors.Counter = .{ .{}, .{} },

    fn init(self: *Introduction, context: ?*c.GlowcapContext) !void {
        self.* = .{
            .exporter = try harness.newHost(0x41),
            .recipient = try harness.newHost(0x42),
            .gifter = null,
            .session = null,
            .gift = undefined,
            .target = undefined,
        };
        const seed = harness.hostSeed(0x43);
        try expectOk(if (context) |ctx|
            cd.glowcap_host_new_in(ctx, &seed, seed.len, harness.frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &self.gifter)
        else
            cd.glowcap_host_new(&seed, seed.len, harness.frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &self.gifter));
        _, self.gift = try self.fetchFrom(self.exporter, "127.0.0.1:7051", &self.counters[0]);
        self.session, self.target = try self.fetchFrom(self.recipient, "127.0.0.1:7052", &self.counters[1]);
    }

    fn deinit(self: *Introduction) void {
        for ([_]?*cd.GlowcapHost{ self.gifter, self.recipient, self.exporter }) |host| _ = cd.glowcap_host_release(host);
    }

    fn fetchFrom(self: *Introduction, partner: ?*cd.GlowcapHost, designator: []const u8, counter: *behaviors.Counter) !struct { ?*cd.GlowcapHostSession, c.GlowcapReference } {
        const hosts = [_]?*cd.GlowcapHost{ self.gifter, partner };
        var dials: harness.Dials = .{};
        var watches: harness.Watches = .{};
        try expectOk(cd.glowcap_host_publish(partner, "widget", 6, behaviors.widgetBehavior, counter, null));
        const pair = try harness.openPair(&hosts, self.gifter, partner, designator, &dials, &watches);
        var fetched: harness.CapturedSettle = .{};
        var vow: u64 = 0;
        try expectOk(cd.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));
        watches.add(self.gifter, vow, &fetched);
        try harness.pump(&hosts, &.{pair}, &dials, &watches);
        return .{ pair.a, try fetched.requireRef() };
    }

    /// Tell the recipient about the exporter's capability, and return the
    /// ticket of the gift id the handoff asks for.
    fn tell(self: *Introduction) !u64 {
        const args = [_]c.GlowcapArgument{harness.argRef(self.gift)};
        try expectOk(cd.glowcap_host_session_tell(self.session, &self.target, "poke", 4, &args, args.len));
        var action: cd.GlowcapHostAction = undefined;
        while (true) {
            try expectOk(cd.glowcap_host_next_action(self.gifter, &action));
            if (action.kind == cd.GLOWCAP_HOST_ACTION_NEED_GIFT_ID) return action.ticket;
        }
    }

    fn expectJournaled(self: *Introduction, context: ?*c.GlowcapContext, cause: []const u8) !void {
        var event: c.GlowcapFailureEvent = undefined;
        var payload: [256]u8 = undefined;
        var required: usize = 0;
        try expectOk(c.glowcap_context_next_failure(context, &event, &payload, payload.len, &required));
        var host_id: u64 = 0;
        try expectOk(cd.glowcap_host_diagnostic_id(self.gifter, &host_id));
        try std.testing.expectEqualStrings("handoff.gift", event.operation.?[0..event.operation_len]);
        try std.testing.expectEqualStrings(cause, event.primary_name.?[0..event.primary_name_len]);
        try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, event.primary_result);
        try std.testing.expectEqual(host_id, event.scope_id);
        try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, c.glowcap_context_next_failure(context, &event, &payload, payload.len, &required));
    }
};

test "a handoff with no answer records its gift failure in the Context's journal once" {
    var counting: CountingHost = .{};
    const spec = counting.spec();
    var context: ?*c.GlowcapContext = null;
    try expectOk(c.glowcap_context_new_with_allocator(&spec, &context));
    defer c.glowcap_context_release(context);
    var f: Introduction = undefined;
    try f.init(context);
    defer f.deinit();

    // The embedder could not draw. The spent ticket records nothing twice.
    const undrawn = try f.tell();
    try expectOk(cd.glowcap_host_gift_id_failed(f.gifter, undrawn));
    try expectOk(cd.glowcap_host_gift_id_failed(f.gifter, undrawn));
    try f.expectJournaled(context, "EntropyUnavailable");

    // A malformed id leaves the ticket with the caller, and records nothing.
    const refused = try f.tell();
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_provide_gift_id(f.gifter, refused, &gift_id, 1));

    // The same ticket then fails for good while its legs are built.
    counting.fail_allocations = true;
    const provided = cd.glowcap_host_provide_gift_id(f.gifter, refused, &gift_id, gift_id.len);
    counting.fail_allocations = false;
    try expectOk(provided);
    try f.expectJournaled(context, "OutOfMemory");
}

test "a Host without a Context returns the gift failure no answer hears" {
    var f: Introduction = undefined;
    try f.init(null);
    defer f.deinit();
    const ticket = try f.tell();
    try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, cd.glowcap_host_gift_id_failed(f.gifter, ticket));
    try expectOk(cd.glowcap_host_gift_id_failed(f.gifter, ticket));
}
