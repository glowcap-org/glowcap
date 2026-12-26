//! A deferred answer whose settlement meets a lack of memory. The settle is
//! refused with the resolver kept, or the partner hears an answer or a break,
//! or its session ends with that cause. The partner never waits on an open
//! session for an answer nobody can send.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const FailingOnce = @import("../../support/failing_once.zig").FailingOnce;
const capture = @import("../../support/capture.zig");
const harness = @import("harness.zig");

const actors = glowcap.actors;
const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const allocator = std.testing.allocator;

const Deferring = struct {
    host: *Host,
    session: *HostSession,
    resolver: *u64,

    pub fn handle(self: *Deferring, turn: *actors.Turn, _: actors.Delivery) !model.Argument {
        self.resolver.* = try self.host.deferTurn(self.session, turn);
        return .{ .void = {} };
    }
};

const Outcome = struct { heard: usize = 0, ended: usize = 0, induced: bool = false };

fn settleShort(index: usize, lasting: bool, verb: Settle, seen: *Outcome) !void {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(allocator, @splat(0x71), options);
    defer client.deinit();
    var memory = FailingOnce.init(allocator, std.math.maxInt(usize));
    memory.lasting = lasting;
    var server = test_host.init(memory.allocator(), @splat(0x72), options);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7295");
    var resolver: u64 = 0;
    _ = try pair.b.served.publish(&server.vat, "worker", Deferring, .{ .host = &server, .session = pair.b, .resolver = &resolver });
    var worker = capture.CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "worker"), .{ .ctx = &worker, .func = capture.CapturedRef.record });
    try harness.host_pair.shuttleUntilQuiet(&.{pair});
    var reply = harness.CapturedString{};
    try client.vowOn(try client.send(pair.a, try worker.require(), .{ .verb = "work", .args = &.{} }), .{ .ctx = &reply, .func = harness.CapturedString.record });
    try harness.host_pair.shuttleUntilQuiet(&.{pair});
    try std.testing.expect(resolver != 0);

    memory.fail_index = memory.alloc_index + index;
    const refused = verb.call(&server, resolver);
    seen.induced = memory.induced;
    memory.fail_index = std.math.maxInt(usize);
    refused catch |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        try verb.call(&server, resolver);
    };
    var closes: usize = 0;
    while (try server.nextAction()) |action| closes += @intFromBool(action == .close);
    try harness.host_pair.shuttleUntilQuiet(&.{pair});
    if (reply.len != 0 or reply.broken) {
        seen.heard += 1;
        try std.testing.expect(pair.b.lastAbort() == null and pair.b.wireLive());
        return;
    }
    seen.ended += 1;
    try std.testing.expectEqual(@as(usize, 1), closes);
    try std.testing.expect(pair.b.isTerminating());
    try std.testing.expectEqualStrings("OutOfMemory", pair.b.lastAbort().?.error_name);
    try std.testing.expectEqual(driver.core.SessionEnd.session, try server.transportClosed(pair.b, "transport gone", .ended, 0));
}

const Settle = enum {
    fulfill,
    breaks,
    abandon,

    fn call(verb: Settle, server: *Host, resolver: u64) !void {
        return switch (verb) {
            .fulfill => server.resolverFulfill(resolver, .{ .string = "computed" }),
            .breaks => server.resolverBreak(resolver, .unnamed("no result")),
            .abandon => server.resolverAbandon(resolver, "owner dropped"),
        };
    }
};

test "a deferred answer refused for memory is retried, heard, or ends its session" {
    for ([_]bool{ false, true }) |lasting| for (std.enums.values(Settle)) |verb| {
        var seen: Outcome = .{};
        for (0..64) |index| {
            errdefer std.debug.print("index={d} lasting={} verb={t}\n", .{ index, lasting, verb });
            try settleShort(index, lasting, verb, &seen);
            if (!seen.induced) break;
        } else return error.SettleNeverFitItsMemory;
        try std.testing.expect(seen.heard != 0);
        if (lasting) try std.testing.expect(seen.ended != 0);
    };
}

/// Answers with the reply of a local call, which the session's own drive runs.
const Forwarding = struct {
    target: actors.Ref,

    pub fn handle(self: *Forwarding, turn: *actors.Turn, _: actors.Delivery) !model.Argument {
        try turn.forwardVow(try turn.send(self.target, .{ .verb = "poke" }));
        return .{ .void = {} };
    }
};

fn forwardShort(index: usize, lasting: bool, seen: *Outcome) !void {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(allocator, @splat(0x73), options);
    defer client.deinit();
    var memory = FailingOnce.init(allocator, std.math.maxInt(usize));
    memory.lasting = lasting;
    var server = test_host.init(memory.allocator(), @splat(0x74), options);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7296");
    const target = try server.vat.spawn(harness.Widget, .{});
    _ = try pair.b.served.publish(&server.vat, "worker", Forwarding, .{ .target = target });
    var worker = capture.CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "worker"), .{ .ctx = &worker, .func = capture.CapturedRef.record });
    try harness.host_pair.shuttleUntilQuiet(&.{pair});
    var reply = harness.CapturedString{};
    try client.vowOn(try client.send(pair.a, try worker.require(), .{ .verb = "work", .args = &.{} }), .{ .ctx = &reply, .func = harness.CapturedString.record });
    var frame = (try pair.a.takeOutbound()) orelse return error.MissingCall;
    defer frame.deinit();

    memory.fail_index = memory.alloc_index + index;
    const refused = server.feed(pair.b, frame.view());
    seen.induced = memory.induced;
    memory.fail_index = std.math.maxInt(usize);
    refused catch |err| {
        // With nothing recorded the frame was not taken, and feeds again.
        if (pair.b.lastAbort() == null) {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try server.feed(pair.b, frame.view());
        }
    };
    while (try server.nextAction()) |_| {}
    if (!pair.b.sessionClosed()) try harness.host_pair.shuttleUntilQuiet(&.{pair});
    if (reply.len != 0 or reply.broken) {
        seen.heard += 1;
        return try std.testing.expect(pair.b.lastAbort() == null);
    }
    seen.ended += 1;
    try std.testing.expect(pair.b.lastAbort() != null);
    try std.testing.expectEqual(driver.core.SessionEnd.session, try server.transportClosed(pair.b, "transport gone", .ended, 0));
}

test "a call answered by a local call under a lack of memory is heard or ends its session" {
    for ([_]bool{ false, true }) |lasting| {
        var seen: Outcome = .{};
        for (0..128) |index| {
            errdefer std.debug.print("index={d} lasting={}\n", .{ index, lasting });
            try forwardShort(index, lasting, &seen);
            if (!seen.induced) break;
        } else return error.ForwardNeverFitItsMemory;
        try std.testing.expect(seen.heard != 0);
        if (lasting) try std.testing.expect(seen.ended != 0);
    }
}

/// Answers with the reply of a call on the Host's own queue, whose turn runs
/// after this session's drive is over.
const Relaying = struct {
    target: actors.Ref,

    pub fn handle(self: *Relaying, turn: *actors.Turn, _: actors.Delivery) !model.Argument {
        try turn.forwardVow(try turn.vat.send(self.target, .{ .verb = "poke", .args = &.{} }));
        return .{ .void = {} };
    }
};

/// Fail one allocation, `index` after the session's own drive ends, while the
/// Host's queue settles the answer.
fn relayShort(index: usize, lasting: bool, seen: *Outcome) !void {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(allocator, @splat(0x75), options);
    defer client.deinit();
    var memory = FailingOnce.init(allocator, std.math.maxInt(usize));
    memory.lasting = lasting;
    // One unit of work per drain, so each lane runs in a drain of its own.
    var quantum = options;
    quantum.host_work_quantum = 1;
    var server = test_host.init(memory.allocator(), @splat(0x76), quantum);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7297");
    const target = try server.vat.spawn(harness.Widget, .{});
    _ = try pair.b.served.publish(&server.vat, "worker", Relaying, .{ .target = target });
    var worker = capture.CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "worker"), .{ .ctx = &worker, .func = capture.CapturedRef.record });
    try harness.host_pair.shuttleUntilQuiet(&.{pair});
    while (try server.nextAction()) |_| {}
    var reply = harness.CapturedString{};
    try client.vowOn(try client.send(pair.a, try worker.require(), .{ .verb = "work", .args = &.{} }), .{ .ctx = &reply, .func = harness.CapturedString.record });
    var frame = (try pair.a.takeOutbound()) orelse return error.MissingCall;
    defer frame.deinit();
    // Hold the Host's queue until the session's drive is over.
    {
        const lane = server.next_work_lane;
        defer server.next_work_lane = lane;
        server.next_work_lane = .session;
        try server.feed(pair.b, frame.view());
    }
    try std.testing.expect(!pair.b.served.hasOutbound());

    seen.induced = false;
    memory.fail_index = memory.alloc_index + index;
    var closes: usize = 0;
    var flushes: usize = 0;
    var drained = server.nextAction();
    while (true) : (drained = server.nextAction()) {
        if (memory.induced) {
            seen.induced = true;
            memory.fail_index = std.math.maxInt(usize);
        }
        const action = (drained catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        }) orelse break;
        closes += @intFromBool(action == .close);
        // An embedder writes what a FLUSH names once the answer is there.
        flushes += @intFromBool(action == .flush and pair.b.served.hasOutbound());
    }
    memory.fail_index = std.math.maxInt(usize);
    if (!pair.b.sessionClosed()) {
        try std.testing.expect(flushes != 0);
        try harness.host_pair.shuttleUntilQuiet(&.{pair});
    }
    if (reply.len != 0 or reply.broken) {
        seen.heard += 1;
        return try std.testing.expect(pair.b.lastAbort() == null);
    }
    seen.ended += 1;
    try std.testing.expectEqual(@as(usize, 1), closes);
    try std.testing.expect(pair.b.isTerminating() and pair.b.lastAbort() != null);
    try std.testing.expectEqual(driver.core.SessionEnd.session, try server.transportClosed(pair.b, "transport gone", .ended, 0));
}

test "an answer settled by a turn no session drives is sent, or ends its session" {
    for ([_]bool{ false, true }) |lasting| {
        var seen: Outcome = .{};
        for (0..128) |index| {
            errdefer std.debug.print("index={d} lasting={}\n", .{ index, lasting });
            try relayShort(index, lasting, &seen);
            if (!seen.induced) break;
        } else return error.RelayNeverFitItsMemory;
        try std.testing.expect(seen.heard != 0);
        if (lasting) try std.testing.expect(seen.ended != 0);
    }
}
