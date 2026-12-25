//! A caller knows a session handle is dead only once the release returns, so
//! every behavior a release runs may still name that session. The shell stays
//! readable through the release's own pump, and its verbs answer that it ended.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");

const actors = glowcap.actors;
const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

/// What a behavior saw of the session it names, once that was released.
const Seen = struct {
    session: ?*HostSession,
    turns: usize = 0,
    open: usize = 0,
    condemned: usize = 0,
    other: usize = 0,

    fn look(seen: *Seen, host: *Host, target: model.Reference) void {
        const session = seen.session orelse return;
        seen.turns += 1;
        seen.open += @intFromBool(session.sessionOpen());
        std.testing.expectEqualStrings("127.0.0.1:7298", session.dialedDesignator().?) catch {
            seen.other += 1;
        };
        host.tell(session, target, .{ .verb = "poke", .args = &.{} }) catch |err| switch (err) {
            error.SessionCondemned => seen.condemned += 1,
            else => seen.other += 1,
        };
    }
};

/// Tells itself again on every turn, so work outlasts any Host quantum.
const Restless = struct {
    host: *Host,
    seen: *Seen,
    far: model.Reference,

    pub fn handle(self: *Restless, turn: *actors.Turn, _: actors.Delivery) !model.Argument {
        self.seen.look(self.host, self.far);
        if (self.seen.session != null) try self.host.vat.tell(.{ .local = turn.self_id }, .{ .verb = "go", .args = &.{} });
        return .{ .void = {} };
    }
};

test "a behavior a release runs finds the released session ended" {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(std.testing.allocator, @splat(0x77), options);
    defer client.deinit();
    var server = test_host.init(std.testing.allocator, @splat(0x78), options);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7298");
    _ = try server.publish("widget", harness.Widget, .{});
    var fetched: harness.CapturedRef = .{};
    try client.vowOn(try client.fetch(pair.a, "widget"), .{ .ctx = &fetched, .func = harness.CapturedRef.record });
    try harness.host_pair.shuttleUntilQuiet(&.{pair});

    var seen: Seen = .{ .session = pair.a };
    const restless = try client.vat.spawn(Restless, .{ .host = &client, .seen = &seen, .far = try fetched.require() });
    try client.vat.tell(restless, .{ .verb = "go", .args = &.{} });
    try client.releaseSession(pair.a);
    seen.session = null;
    try std.testing.expect(seen.turns != 0);
    try std.testing.expectEqual(seen.turns, seen.condemned);
    try std.testing.expectEqual(@as(usize, 0), seen.open + seen.other);
}

/// Reads its session when the Host that owns both frees it.
const Watching = struct {
    seen: *Seen,

    pub fn handle(_: *Watching, _: *actors.Turn, _: actors.Delivery) !model.Argument {
        return .{ .void = {} };
    }

    pub fn deinit(self: *Watching, _: std.mem.Allocator) void {
        const session = self.seen.session.?;
        self.seen.turns += 1;
        self.seen.open += @intFromBool(session.sessionOpen());
        self.seen.condemned += @intFromBool(session.lifecyclePhase().condemned());
        std.testing.expectEqualStrings("127.0.0.1:7299", session.dialedDesignator().?) catch {
            self.seen.other += 1;
        };
    }
};

test "an actor a Host release frees finds the Host's sessions ended" {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var seen: Seen = undefined;
    {
        var client = test_host.init(std.testing.allocator, @splat(0x79), options);
        defer client.deinit();
        var server = test_host.init(std.testing.allocator, @splat(0x7a), options);
        defer server.deinit();
        const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7299");
        seen = .{ .session = pair.a };
        _ = try client.vat.spawn(Watching, .{ .seen = &seen });
        _ = try pair.a.served.publish(&client.vat, "watching", Watching, .{ .seen = &seen });
    }
    try std.testing.expectEqual(@as(usize, 2), seen.turns);
    try std.testing.expectEqual(seen.turns, seen.condemned);
    try std.testing.expectEqual(@as(usize, 0), seen.open + seen.other);
}
