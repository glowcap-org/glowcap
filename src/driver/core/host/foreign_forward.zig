//! Forward a turn to a foreign session while retaining its original answer.
//! A forward to a promise no session owns waits on that promise's queue in
//! the same box, and goes to a session or to a local actor when it settles.
const std = @import("std");
const actors = @import("actors");
const engine = @import("engine");
const capability = @import("../capability.zig");
const values = @import("../value.zig");
const local = @import("local_delivery.zig");
const delivery = @import("delivery.zig");
const host_mod = @import("../host.zig");
const admission = @import("admission.zig");
const lower = @import("capabilities/lower.zig");
const lift = @import("capabilities/lift.zig");
const pump = @import("pump.zig");

/// One completion box contains the existing Actors answer transfer plus its
/// actual wire home and strong original producer. The wire vow owns this box,
/// or the promise's queue while the forward waits there.
/// No child Call, resolver pair, result buffer or intermediate Value is
/// created. Input lowering and the wire row retain their existing independent
/// budgets.
pub const ForeignForward = struct {
    transfer: actors.Turn.AnswerTransfer,
    source: *local.Producer,

    fn complete(ctx: *anyopaque, peer: ?engine.PeerHandle, resolution: actors.Resolution) void {
        const self: *ForeignForward = @ptrCast(@alignCast(ctx));
        self.finish(reply(self.source, peer, resolution));
    }

    fn finish(self: *ForeignForward, token: actors.Resolution) void {
        const source = self.source;
        const host = source.host;
        defer host.allocator.destroy(self);
        defer source.release();
        self.transfer.complete(token);
    }

    /// A waiting forward's promise settled to an actor of this Host. The Vat
    /// carries the answer from here, as for a direct local forward, and the
    /// box ends.
    pub fn deliverLocal(self: *ForeignForward, actor: capability.Ref, verb: ?[]const u8, args: []const values.Value, charge: usize) !void {
        const source = self.source;
        try local.sendOnAnswer(source, self.transfer, actor, verb, args, charge);
        source.host.allocator.destroy(self);
        source.release();
    }

    /// A waiting forward's promise settled to a capability `home` carries.
    pub fn deliverFar(self: *ForeignForward, home: *host_mod.HostSession, target: capability.Ref, verb: ?[]const u8, args: []const values.Value, arena: std.mem.Allocator, proof: admission.WorkAdmission) !void {
        _ = try delivery.sendObservedValuesAdmitted(self.source.host, home, target, verb, args, arena, .{
            .forward = .{ .ctx = self, .func = complete },
        }, proof);
    }

    /// A waiting forward's promise broke, or its turn failed, before any delivery.
    pub fn fail(self: *ForeignForward, reason: engine.Broken) void {
        self.finish(.{ .broken = reason });
    }
};

/// Read a session's answer into a local producer's reply, and name the token
/// that producer settles with. A session gone before the answer is `closed`.
pub fn reply(source: *local.Producer, peer: ?engine.PeerHandle, resolution: actors.Resolution) actors.Resolution {
    const host = source.host;
    const session = if (peer) |handle| host.sessionForPeer(handle) else null;
    return switch (resolution) {
        .fulfilled => |value| fulfilled: {
            const home = session orelse {
                source.failure_kind = .closed;
                break :fulfilled .{ .broken = engine.Broken.unnamed("session closed") };
            };
            source.prepareWire(home, value) catch |err|
                break :fulfilled .{ .broken = engine.Broken.unnamed(@errorName(err)) };
            break :fulfilled .{ .fulfilled = .{ .void = {} } };
        },
        .broken => |reason| failed: {
            source.failure_kind = if (peer) |handle| @import("../vows/completion.zig").classifyFailure(host, handle) else .closed;
            break :failed .{ .broken = reason };
        },
        .give => .{ .broken = engine.Broken.unnamed("UnsupportedValue") },
    };
}

/// Forward a turn to a promise no session owns. The forward waits on the
/// promise's queue and is delivered when it settles.
pub fn park(turn: *actors.Turn, source: *local.Producer, promise: capability.PromiseId, verb: ?[]const u8, args: []const values.Value) !void {
    const transfer = try turn.prepareAnswerTransfer();
    const host = source.host;
    const lease = if (source.lease) |*lease| lease else return error.NoPendingWork;
    try lease.checkHost(host);
    const answer = transfer orelse {
        try local.tellLocal(host, lease, .{ .promise = promise }, verb, args);
        turn.forwardNoAnswer();
        return;
    };
    const self = try host.allocator.create(ForeignForward);
    errdefer host.allocator.destroy(self);
    self.* = .{ .transfer = answer, .source = source };
    try @import("../capability_promise.zig").queueLocal(host, promise, .{ .producer = source, .answer = .{ .forward = self } }, verb, args);
    source.retain();
    answer.commit(turn);
}

comptime {
    if (@sizeOf(usize) == 8 and @sizeOf(ForeignForward) != 56)
        @compileError("foreign forwarding changed its 56-byte completion box");
}

/// `session` is the route `routing.applicationTarget` chose: the target's home,
/// or for an unsettled promise its origin session, where the forward queues
/// until the promise settles.
pub fn begin(turn: *actors.Turn, source: *local.Producer, session: *host_mod.HostSession, target: capability.Ref, verb: ?[]const u8, args: []const values.Value) !void {
    const transfer = try turn.prepareAnswerTransfer();
    const host = source.host;
    const lease = if (source.lease) |*lease| lease else return error.NoPendingWork;
    try lease.checkHost(host);
    const answer = transfer orelse {
        try delivery.tellValuesAdmitted(host, session, target, verb, args, turn.arena, .{ .retained = lease });
        turn.forwardNoAnswer();
        return;
    };
    const self = try host.allocator.create(ForeignForward);
    errdefer host.allocator.destroy(self);
    self.* = .{ .transfer = answer, .source = source };
    source.retain();
    errdefer source.release();
    _ = try delivery.sendObservedValuesAdmitted(host, session, target, verb, args, turn.arena, .{
        .forward = .{ .ctx = self, .func = ForeignForward.complete },
    }, .{ .retained = lease });
    answer.commit(turn);
}

/// The destination vow owns this callback and the source session's pending
/// operation. Either session's cancellation retires both. Peer handles guard
/// the borrowed Port in AnswerTransfer. Completion projects the reply through
/// a temporary arena into the original answer store.
const WireForward = struct {
    host: *host_mod.Host,
    source: engine.PeerHandle,
    transfer: actors.Turn.AnswerTransfer,

    fn complete(ctx: *anyopaque, home_peer: ?engine.PeerHandle, resolution: actors.Resolution) void {
        const self: *WireForward = @ptrCast(@alignCast(ctx));
        const host = self.host;
        defer host.allocator.destroy(self);
        const destination = if (home_peer) |handle| host.sessionForPeer(handle) else null;
        const source = host.sessionForPeer(self.source);
        if (source == null or !host.lifecyclePhase().serving() or
            source.?.lifecyclePhase() == .cancel_pending or source.?.lifecyclePhase() == .terminating)
        {
            if (resolution == .fulfilled) if (destination) |home|
                lift.discardValueObservation(host, home, resolution.fulfilled);
            return;
        }
        defer pump.markDirty(host, self.source);
        switch (resolution) {
            .fulfilled => |value| self.fulfill(source.?, destination, value) catch |err|
                self.breakAnswer(engine.Broken.unnamed(@errorName(err))),
            .broken => |reason| self.breakAnswer(reason),
            .give => self.breakAnswer(engine.Broken.unnamed("UnsupportedValue")),
        }
    }

    fn breakAnswer(self: *WireForward, reason: engine.Broken) void {
        self.transfer.tryComplete(.{ .broken = reason }) catch |err| {
            // The caller may release its answer while the sibling call runs,
            // and an answer already settled or a closed session has nobody
            // left to tell.
            if (engine.Peer.answerTargetGone(err)) return;
            const source = self.host.sessionForPeer(self.source).?;
            // This callback is the last reply owner. If even the break
            // cannot be published, close the source rather than leave
            // an open session owing an answer nobody can complete.
            pump.endSession(self.host, source, err);
        };
    }

    fn fulfill(self: *WireForward, source: *host_mod.HostSession, destination: ?*host_mod.HostSession, value: @import("model").Argument) !void {
        const home = destination orelse return error.SessionCondemned;
        // The caller released its answer while the forward ran, so the
        // reply names nothing on its session and its home takes it back.
        if (!self.transfer.isHeard()) {
            lift.discardValueObservation(self.host, home, value);
            return self.transfer.tryComplete(.{ .fulfilled = .{ .void = {} } });
        }
        var arena = std.heap.ArenaAllocator.init(self.host.allocator);
        defer arena.deinit();
        const lifted = try self.host.liftValue(home, arena.allocator(), value, .partner);
        defer lower.releaseValueCapabilitiesTerminal(self.host, &.{lifted});
        var prepared = try self.host.prepareValues(source, arena.allocator(), &.{lifted});
        defer prepared.deinit();
        prepared.beginStaging();
        defer prepared.endStaging();
        try self.transfer.tryComplete(.{ .fulfilled = prepared.values[0] });
        _ = prepared.commit();
    }
};

pub fn beginWire(host: *host_mod.Host, source: *host_mod.HostSession, destination: *host_mod.HostSession, turn: *actors.Turn, target: capability.Ref, verb: ?[]const u8, args: []const values.Value) !void {
    const proof: admission.WorkAdmission = .{ .served = .{ .session = source, .turn = turn } };
    try proof.check(host);
    const answer = (try turn.prepareAnswerTransfer()) orelse {
        try delivery.tellValuesAdmitted(host, destination, target, verb, args, turn.arena, proof);
        turn.forwardNoAnswer();
        return;
    };
    // A pending target can put both the send and the source reply on
    // this wire. Admit both before committing either.
    if (source == destination) try admission.requireSessionSlots(source, 2);
    const self = try host.allocator.create(WireForward);
    errdefer host.allocator.destroy(self);
    self.* = .{ .host = host, .source = source.peer_handle, .transfer = answer };
    const id = try delivery.sendObservedValuesAdmitted(host, destination, target, verb, args, turn.arena, .{
        .forward = .{ .ctx = self, .func = WireForward.complete },
    }, proof);
    const row = host.vows.get(id).?;
    @import("../vows/session_rows.zig").holdWireForward(row, source);
    source.beginWireReply();
    answer.commit(turn);
}
