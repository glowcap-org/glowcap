//! A failed storage read reaches the operations that asked for it once, and
//! the completer hears of it only when no operation holds it.
const std = @import("std");
const f = @import("fixture.zig");
const records = @import("../core/fixture.zig");

/// A preparation that needs one more record, so its read is the operation's own.
const NeedsOther = struct {
    other: f.loam.core.ObjectId,
    store: *f.loam.core.Store = undefined,

    fn prepare(call: *f.hosting.Call, _: []const u8, _: []const f.driver.Value) !f.hosting.Preparation {
        const self: *NeedsOther = @ptrCast(@alignCast(call.context.?));
        self.store = call.attachment.store;
        return .{ .context = self, .advanceFn = advance, .completeFn = complete, .deinitFn = deinit };
    }
    fn advance(context: *anyopaque) !f.hosting.Preparation.Step {
        const self: *NeedsOther = @ptrCast(@alignCast(context));
        return switch (try f.hosting.Preparation.acquire(self.store, self.other)) {
            .read => |read| .{ .read = read },
            .ready => |lease| {
                try self.store.release(lease);
                return .ready;
            },
            .waiting => .waiting,
        };
    }
    fn complete(context: *anyopaque, ticket: f.loam.core.Ticket, result: f.loam.core.ReadResult) !void {
        const self: *NeedsOther = @ptrCast(@alignCast(context));
        try self.store.completeRead(ticket, result);
    }
    fn deinit(_: *anyopaque) void {}
};

fn failedOperation(fixture: *f.Fixture) ?*@typeInfo(@FieldType(f.hosting.Attachment, "operations")).pointer.child {
    for (fixture.attached.operations) |*op| if (op.phase == .failed) return op;
    return null;
}

test "loam prepared read failure settles its operation and is not returned to the completer" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.data.store.begin();
    var needs: NeedsOther = .{ .other = try fixture.data.store.allocateId() };
    try fixture.data.store.putCopying(records.record(needs.other, &@as([8]u8, @splat(0))), null);
    try records.commit(&fixture.data.store, &fixture.data.backend);
    const prepared = [_]f.hosting.Behavior{.{ .schema = 7, .context = &needs, .prepare = NeedsOther.prepare, .invoke = f.counter }};
    fixture.attached.behaviors = &prepared;
    try fixture.attached.sleep(fixture.root);
    fixture.data.store.evict();
    var capture: f.Capture = .{};
    try fixture.send("get", &.{}, &capture);
    try fixture.host.vat.drive();
    try fixture.attached.advance();
    const portrait = (try fixture.attached.nextWork()).?.read;
    try fixture.attached.completeRead(portrait.ticket, fixture.data.backend.read(portrait));
    try fixture.attached.advance();
    const own = (try fixture.attached.nextWork()).?.read;
    try std.testing.expect(own.id.eql(needs.other));
    try fixture.attached.completeRead(own.ticket, .{ .failed = error.InjectedReadFailure });
    try std.testing.expectEqual(@as(anyerror, error.InjectedReadFailure), failedOperation(&fixture).?.failure);
    try fixture.attached.advance();
    try std.testing.expect(capture.broken);
}

test "loam shared read failure settles its waiter and is not returned to the completer" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.attached.sleep(fixture.root);
    var capture: f.Capture = .{};
    try fixture.send("get", &.{}, &capture);
    try fixture.host.vat.drive();
    try fixture.attached.advance();
    const read = (try fixture.attached.nextWork()).?.read;
    try fixture.attached.completeRead(read.ticket, .{ .failed = error.InjectedReadFailure });
    try std.testing.expectEqual(@as(anyerror, error.InjectedReadFailure), failedOperation(&fixture).?.failure);
    try fixture.attached.advance();
    try std.testing.expect(capture.broken);
}

test "loam shared read failure with no waiter is returned to the completer" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.attached.sleep(fixture.root);
    fixture.data.store.evict();
    try fixture.attached.prefetch(fixture.root);
    const read = (try fixture.attached.nextWork()).?.read;
    try std.testing.expectError(error.InjectedReadFailure, fixture.attached.completeRead(read.ticket, .{ .failed = error.InjectedReadFailure }));
    try std.testing.expect(failedOperation(&fixture) == null);
}
