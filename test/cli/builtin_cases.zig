//! The built-in actors own the capability observations a call hands them:
//! each releases what it neither keeps nor returns, on refusal and on reply.
const std = @import("std");
const glowcap = @import("glowcap");
const cli = @import("cli");

const driver = glowcap.driver.core;
const a = std.testing.allocator;

/// Publishes each built-in as a local actor on one Host, as a session would.
const LocalPublisher = struct {
    host: *driver.Host,
    published: ?driver.Capability = null,

    pub fn publish(self: *LocalPublisher, name: []const u8, comptime B: type, initial: B) !driver.Capability {
        _ = name;
        const reservation = try self.host.reserveFreshCapability(null);
        const actor = try self.host.vat.spawn(driver.Hosting(B), .{ .inner = initial });
        const ref = self.host.adoptReservedLocalCapability(reservation, actor);
        self.published = ref;
        return ref;
    }
};

test "each built-in releases a capability argument it was handed" {
    const Case = struct { builtin: []const u8, verb: []const u8, arity: usize };
    const cases = [_]Case{
        // Refused: greet wants one string.
        .{ .builtin = "greeter", .verb = "greet", .arity = 1 },
        .{ .builtin = "greeter", .verb = "cowsay", .arity = 2 },
        .{ .builtin = "greeter", .verb = "nope", .arity = 1 },
        // Answered: echo returns the capability it was handed.
        .{ .builtin = "echo", .verb = "echo", .arity = 1 },
        .{ .builtin = "echo", .verb = "echo", .arity = 2 },
    };
    for (cases) |case| {
        var host = try driver.Host.init(a, @splat(0x5a), @splat(0x5b), driver.Host.Options.init(.unchecked, 4096));
        defer host.deinit();
        var publisher: LocalPublisher = .{ .host = &host };
        try cli.ocapn.publishBuiltin(&publisher, case.builtin);
        const target = publisher.published.?;
        defer host.releaseCapabilityTerminal(target, null);

        const before = host.capabilities.retainCount(target) orelse return error.MissingCapability;
        const values = [_]driver.Value{ .{ .capability = target }, .{ .capability = target } };
        const call = try host.callLocalCapability(a, target, case.verb, values[0..case.arity], 4096);
        try host.vat.drive();
        if (std.mem.eql(u8, case.builtin, "echo") and case.arity == 1) {
            try std.testing.expectEqual(target, call.result().ready.capability);
        } else {
            try std.testing.expect(call.result() == .failed);
        }
        call.deinit();
        try host.vat.drive();
        const after = host.capabilities.retainCount(target);
        if (after != before) {
            std.debug.print("{s}.{s}/{d}: retained {d} before, {?d} after\n", .{ case.builtin, case.verb, case.arity, before, after });
            return error.TestLeakedCapability;
        }
    }
}
