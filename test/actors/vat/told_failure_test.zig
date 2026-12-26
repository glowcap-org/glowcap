//! A told turn that breaks reaches the Vat's `ToldFailureObserver` once, by
//! either route and however its behavior refuses. An answered call never does.

const std = @import("std");
const glowcap = @import("glowcap");

const actors = glowcap.actors;
const model = glowcap.ocapn.model;
const Broken = glowcap.foundation.break_cause.Broken;
const cross_peer = @import("../../support/cross_peer.zig");

const Heard = struct {
    observer: actors.ToldFailureObserver = .{ .func = hear },
    count: usize = 0,
    code: i32 = -1,
    application: bool = false,
    text: [64]u8 = undefined,
    len: usize = 0,

    fn hear(observer: *const actors.ToldFailureObserver, failure: actors.ToldFailure) void {
        const self: *Heard = @constCast(@as(*const Heard, @fieldParentPtr("observer", observer)));
        const broken: Broken, self.code = switch (failure) {
            .broke => |broke| .{ broke.broken, broke.code },
            .undelivered => |lost| .{ .unnamed(lost.detail), 0 },
        };
        self.count += 1;
        self.application = broken.cause.isApplication();
        self.len = broken.detail.len;
        @memcpy(self.text[0..self.len], broken.detail);
    }

    fn expectOne(self: *Heard, detail: []const u8, application: bool) !void {
        try std.testing.expectEqual(@as(usize, 1), self.count);
        try std.testing.expectEqualStrings(detail, self.text[0..self.len]);
        try std.testing.expectEqual(application, self.application);
        // A Zig behavior has no foreign number to give.
        try std.testing.expectEqual(@as(i32, 0), self.code);
        self.count = 0;
    }
};

const Refuser = struct {
    target: ?actors.Ref = null,

    pub fn handle(self: *Refuser, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        if (msg.is("error")) return error.LedgerClosed;
        if (msg.is("break")) try turn.breakWith("the ledger is closed");
        if (msg.is("both")) {
            try turn.breakWith("the ledger is closed");
            return error.LedgerClosed;
        }
        if (msg.is("pass")) _ = try turn.forward(self.target.?, .{ .verb = "break" });
        if (msg.is("drop")) {
            _ = try turn.forward(self.target.?, .{ .verb = "break" });
            return error.LedgerClosed;
        }
        return .{ .void = {} };
    }
};

const Case = struct { verb: []const u8, detail: []const u8, application: bool = true };
const cases = [_]Case{
    .{ .verb = "error", .detail = "LedgerClosed" },
    .{ .verb = "break", .detail = "the ledger is closed" },
    // The break the behavior chose stands over the error it returned after.
    .{ .verb = "both", .detail = "the ledger is closed" },
    // The forwarder succeeded, so only its target's turn is heard.
    .{ .verb = "pass", .detail = "the ledger is closed" },
    // The failed turn withdrew its forward, so only its own refusal is heard.
    .{ .verb = "drop", .detail = "LedgerClosed" },
};

test "a queued told turn that breaks is heard once" {
    var vat = actors.Vat.init(std.testing.allocator);
    defer vat.deinit();
    var heard: Heard = .{};
    vat.told_failure_observer = &heard.observer;
    const target = try vat.spawn(Refuser, .{});
    const refuser = try vat.spawn(Refuser, .{ .target = target });
    for (cases) |case| {
        try vat.tell(refuser, .{ .verb = case.verb });
        try vat.drive();
        try heard.expectOne(case.detail, case.application);
        _ = try vat.send(refuser, .{ .verb = case.verb });
        try vat.drive();
        try std.testing.expectEqual(@as(usize, 0), heard.count);
    }
    try vat.tell(refuser, .{ .verb = "note" });
    try vat.drive();
    try std.testing.expectEqual(@as(usize, 0), heard.count);

    // A tell queued for an actor that is gone opens no turn and is still heard.
    try vat.tell(refuser, .{ .verb = "note" });
    vat.releaseActor(refuser.local);
    try vat.drive();
    try heard.expectOne("NoSuchActor", false);
}

test "a partner's told turn that breaks is heard once and answers nothing" {
    const allocator = std.testing.allocator;
    var pair = try glowcap.ocapn.engine.pairing.paired(allocator);
    defer pair.deinit();
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();
    var port = actors.Port.init(allocator, &pair.p1);
    defer port.deinit(&vat);
    var heard: Heard = .{};
    vat.told_failure_observer = &heard.observer;
    const target = try vat.spawn(Refuser, .{});
    const refuser = try vat.spawn(Refuser, .{ .target = target });
    try port.bindExport(&vat, refuser, 5);
    try pair.p1.exportObject(5);

    try pair.p2.importObject(5);
    var caller = actors.Vat.init(allocator);
    defer caller.deinit();
    var caller_port = actors.Port.init(allocator, &pair.p2);
    defer caller_port.deinit(&caller);
    for (cases) |case| {
        try caller_port.tell(&caller, .{ .far = model.FarRef.object(5) }, .{ .verb = case.verb });
        try cross_peer.pumpAll(&pair.p2, &pair.p1);
        while (pair.p1.pollEvent()) |polled| {
            var event = polled;
            defer event.deinit();
            try std.testing.expect(try port.serve(&vat, &event));
        }
        try vat.drive();
        try heard.expectOne(case.detail, case.application);
        try std.testing.expect(pair.p1.takeOutbound() == null);
    }
}
