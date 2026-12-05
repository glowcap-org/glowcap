//! The foreign `ctx` transfer of the Host-wide hosted-behavior verbs
//! (`glowcap_host_publish`, `glowcap_host_publish_durable`,
//! `glowcap_host_spawn`), held to `glowcap_host.h`: a null-pointer or reentry
//! refusal leaves `ctx` with the caller, and every other refusal runs `free`
//! exactly once before the call returns.
const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const h = @import("harness.zig");
const a = std.testing.allocator;

const entropy_len = cd.GLOWCAP_HOST_DURABLE_ENTROPY_LEN;
const swiss_len = cd.GLOWCAP_HOST_DURABLE_SWISS_LEN;

fn emptyBehavior(_: ?*anyopaque, _: ?*cd.GlowcapHostTurn, _: ?[*]const u8, _: usize, _: ?[*]const c.GlowcapArgument, _: usize, reply: ?*c.GlowcapArgument) callconv(.c) i32 {
    reply.?.* = h.argBase();
    return c.GLOWCAP_OK;
}

fn countFree(ctx: ?*anyopaque) callconv(.c) void {
    const count: *usize = @ptrCast(@alignCast(ctx.?));
    count.* += 1;
}

/// Run one refused call with a fresh counter and require its code and the
/// number of times it ran `free`.
fn expectRefusal(expected_code: i32, expected_frees: usize, call: anytype) !void {
    var freed: usize = 0;
    try std.testing.expectEqual(expected_code, call.run(&freed));
    try std.testing.expectEqual(expected_frees, freed);
}

const Publish = struct {
    host: ?*cd.GlowcapHost,
    name: ?[*]const u8 = "widget",
    name_len: usize = 6,
    behavior: ?cd.GlowcapHostBehavior = emptyBehavior,

    fn run(self: @This(), freed: *usize) i32 {
        return cd.glowcap_host_publish(self.host, self.name, self.name_len, self.behavior, freed, countFree);
    }
};

const Durable = struct {
    host: ?*cd.GlowcapHost,
    entropy: ?[*]const u8,
    entropy_len: usize = entropy_len,
    behavior: ?cd.GlowcapHostBehavior = emptyBehavior,
    out: ?[*]u8,
    cap: usize = swiss_len,

    fn run(self: @This(), freed: *usize) i32 {
        return cd.glowcap_host_publish_durable(self.host, self.entropy, self.entropy_len, self.behavior, freed, countFree, self.out, self.cap);
    }
};

const Spawn = struct {
    host: ?*cd.GlowcapHost,
    behavior: ?cd.GlowcapHostBehavior = emptyBehavior,
    out: ?*c.GlowcapReference,

    fn run(self: @This(), freed: *usize) i32 {
        return cd.glowcap_host_spawn(self.host, self.behavior, freed, countFree, self.out);
    }
};

test "libglowcap_host hosted-behavior null-pointer refusals leave ctx with the caller" {
    const raw = try h.newHost(0x7a);
    defer _ = cd.glowcap_host_release(raw);
    const entropy: [entropy_len]u8 = @splat(0x5a);
    var swiss: [swiss_len]u8 = undefined;
    var reference: c.GlowcapReference = undefined;
    const null_ptr = c.GLOWCAP_ERR_NULL_POINTER;

    try expectRefusal(null_ptr, 0, Publish{ .host = null });
    try expectRefusal(null_ptr, 0, Publish{ .host = raw, .behavior = null });
    try expectRefusal(null_ptr, 0, Publish{ .host = raw, .name = null });

    try expectRefusal(null_ptr, 0, Durable{ .host = null, .entropy = &entropy, .out = &swiss });
    try expectRefusal(null_ptr, 0, Durable{ .host = raw, .entropy = &entropy, .behavior = null, .out = &swiss });
    try expectRefusal(null_ptr, 0, Durable{ .host = raw, .entropy = null, .out = &swiss });
    try expectRefusal(null_ptr, 0, Durable{ .host = raw, .entropy = &entropy, .out = null });

    try expectRefusal(null_ptr, 0, Spawn{ .host = null, .out = &reference });
    try expectRefusal(null_ptr, 0, Spawn{ .host = raw, .behavior = null, .out = &reference });
    try expectRefusal(null_ptr, 0, Spawn{ .host = raw, .out = null });
}

test "libglowcap_host hosted-behavior refusals after admission run free exactly once" {
    const raw = try h.newHost(0x7b);
    defer _ = cd.glowcap_host_release(raw);
    const entropy: [entropy_len]u8 = @splat(0x5b);
    var swiss: [swiss_len]u8 = undefined;
    var reference: c.GlowcapReference = undefined;

    // The durable view refusals: a short entropy and a short output buffer.
    try expectRefusal(c.GLOWCAP_ERR_INVALID_ARGUMENT, 1, Durable{ .host = raw, .entropy = &entropy, .entropy_len = entropy_len - 1, .out = &swiss });
    try expectRefusal(c.GLOWCAP_ERR_BUFFER_TOO_SMALL, 1, Durable{ .host = raw, .entropy = &entropy, .out = &swiss, .cap = swiss_len - 1 });

    // The core refusals: a repeated durable entropy collides, and a mutable
    // alias may not enter the durable namespace.
    var kept: usize = 0;
    try std.testing.expectEqual(@as(i32, @intCast(swiss_len)), cd.glowcap_host_publish_durable(raw, &entropy, entropy_len, emptyBehavior, &kept, countFree, &swiss, swiss_len));
    try expectRefusal(c.GLOWCAP_ERR_INVALID_ARGUMENT, 1, Durable{ .host = raw, .entropy = &entropy, .out = &swiss });
    try expectRefusal(c.GLOWCAP_ERR_INVALID_ARGUMENT, 1, Publish{ .host = raw, .name = &swiss, .name_len = swiss_len });
    try std.testing.expectEqual(@as(usize, 0), kept);

    // A closing Host refuses every verb after taking ctx.
    try h.expectOk(cd.glowcap_host_close(raw, &h.close_cancel, 0));
    const closed = c.GLOWCAP_ERR_CLOSED;
    try expectRefusal(closed, 1, Publish{ .host = raw });
    const fresh: [entropy_len]u8 = @splat(0x5c);
    try expectRefusal(closed, 1, Durable{ .host = raw, .entropy = &fresh, .out = &swiss });
    try expectRefusal(closed, 1, Spawn{ .host = raw, .out = &reference });
}

const Reentry = struct {
    host: ?*cd.GlowcapHost,
    codes: [3]i32 = @splat(c.GLOWCAP_OK),
    frees: [3]usize = @splat(0),
};

fn reentryBehavior(ctx: ?*anyopaque, _: ?*cd.GlowcapHostTurn, _: ?[*]const u8, _: usize, _: ?[*]const c.GlowcapArgument, _: usize, reply: ?*c.GlowcapArgument) callconv(.c) i32 {
    const state: *Reentry = @ptrCast(@alignCast(ctx.?));
    const entropy: [entropy_len]u8 = @splat(0x5d);
    var swiss: [swiss_len]u8 = undefined;
    var reference: c.GlowcapReference = undefined;
    state.codes[0] = cd.glowcap_host_publish(state.host, "inner", 5, emptyBehavior, &state.frees[0], countFree);
    state.codes[1] = cd.glowcap_host_publish_durable(state.host, &entropy, entropy_len, emptyBehavior, &state.frees[1], countFree, &swiss, swiss_len);
    state.codes[2] = cd.glowcap_host_spawn(state.host, emptyBehavior, &state.frees[2], countFree, &reference);
    reply.?.* = h.argBase();
    return c.GLOWCAP_OK;
}

test "libglowcap_host hosted-behavior reentry refusals leave ctx with the caller" {
    const raw = try h.newHost(0x7c);
    defer _ = cd.glowcap_host_release(raw);
    var borrow = try cd.embedding.borrowForAttachment(raw);
    defer borrow.release();
    const host = borrow.core();
    var state: Reentry = .{ .host = raw };
    var reference: c.GlowcapReference = undefined;
    try h.expectOk(cd.glowcap_host_spawn(raw, reentryBehavior, &state, null, &reference));
    const call = try host.callLocalCapability(a, host.capabilityFromRaw(reference.id), "probe", &.{}, 512);
    while (try host.nextAction()) |_| {}
    try std.testing.expect(call.result() == .ready);
    call.deinit();
    try h.expectOk(cd.glowcap_host_ref_release(raw, &reference, 1));
    const inv = c.GLOWCAP_ERR_INVALID_ARGUMENT;
    try std.testing.expectEqualSlices(i32, &.{ inv, inv, inv }, &state.codes);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 0 }, &state.frees);
}
