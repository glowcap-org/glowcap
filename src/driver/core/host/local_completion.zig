//! Public local sends materialize their exact Values once, then transfer that
//! custody to the existing Host action queue. No Session or child Call exists.
const std = @import("std");
const actors = @import("actors");
const model = @import("model");
const host_mod = @import("../host.zig");
const value_mod = @import("../value.zig");
const copy = @import("../value_copy.zig");
const local = @import("local_delivery.zig");
const lower = @import("capabilities/lower.zig");
const lift = @import("capabilities/lift.zig");
const action = @import("action.zig");
const vows = @import("../vows.zig");
const capability_promise = @import("../capability_promise.zig");
const settlement = @import("../vows/settlement.zig");
const release = @import("../vows/release.zig");

/// One allocation embeds the existing Producer with public reply metadata. Its
/// arena owns trusted callback output until outer commit transfers it to the
/// Host action. Depth remains bounded by the shared Value walk. Aggregate reply
/// bytes use the Host allocator, as opposed to a Call's fixed allowance.
/// Cancellation consumes observation, never allocation provenance or effects.
pub const Reply = struct {
    producer: local.Producer,
    id: u64,
    storage: std.heap.ArenaAllocator.State = .init,
    result: union(enum) { pending, prepared: value_mod.Value, published, canceled } = .pending,

    pub fn prepare(self: *Reply, value: value_mod.Value) !void {
        if (self.result == .canceled) return;
        std.debug.assert(self.result == .pending);
        var arena = self.storage.promote(self.producer.host.allocator);
        errdefer arena.deinit();
        const owned = try copy.copy(value_mod.Value, arena.allocator(), value);
        try @import("capabilities/completion.zig").retainValue(self.producer.host, owned);
        self.storage = arena.state;
        self.result = .{ .prepared = owned };
    }

    pub fn prepareWire(self: *Reply, session: *host_mod.HostSession, value: model.Argument) !void {
        if (self.result == .canceled) {
            lift.discardValueObservation(self.producer.host, session, value);
            return;
        }
        std.debug.assert(self.result == .pending);
        var arena = self.storage.promote(self.producer.host.allocator);
        errdefer arena.deinit();
        const owned = try lift.ownValue(self.producer.host, session, arena.allocator(), value, .partner);
        self.storage = arena.state;
        self.result = .{ .prepared = owned };
    }

    pub fn cancelPreparation(self: *Reply) void {
        if (self.result != .prepared) return;
        lower.releaseValueCapabilitiesTerminalAt(self.producer.host, &.{self.result.prepared}, null);
        var arena = self.storage.promote(self.producer.host.allocator);
        arena.deinit();
        self.storage = .init;
        self.result = .pending;
    }

    pub fn cancel(self: *Reply) void {
        self.cancelPreparation();
        std.debug.assert(self.result == .pending);
        self.result = .canceled;
    }

    /// A promise watching the vow is staged here, as a session vow's fire
    /// stages its own. A handle the application released under that promise
    /// hears no completion.
    pub fn publish(self: *Reply, resolution: actors.Resolution, failure: action.VowFailure) void {
        if (self.result == .canceled or self.result == .published) return;
        const host = self.producer.host;
        const row = host.vows.get(self.id);
        if (row) |watched| if (watched.watcher) |promise| capability_promise.stageLocalSettlement(host, promise, switch (resolution) {
            .fulfilled => .{ .fulfilled = self.result.prepared },
            .broken => |reason| .{ .broken = reason },
            .give => unreachable,
        });
        if (row) |released| if (released.handle_released) {
            self.cancelPreparation();
            self.result = .published;
            return settlement.retireReleasedLocal(host, released, true);
        };
        switch (resolution) {
            .fulfilled => {
                std.debug.assert(self.result == .prepared);
                host.actions.pushReserved(.{ .settled = .{
                    .peer_handle = null,
                    .vow_id = self.id,
                    .value = self.result.prepared,
                    .storage = self.storage,
                } });
                self.storage = .init;
            },
            .broken => |reason| {
                self.cancelPreparation();
                host.actions.pushReserved(.{ .failed = .{
                    .peer_handle = null,
                    .vow_id = self.id,
                    .failure = failure,
                    .message = action.retainFailureMessage(host.allocator, reason.detail),
                    .cause = reason.cause,
                } });
            },
            .give => unreachable,
        }
        self.result = .published;
    }

    /// Destruction never publishes. Ordinary settlement has transferred the
    /// reply. Aggregate teardown only reclaims remaining storage.
    pub fn deinit(self: *Reply) void {
        std.debug.assert(self.result != .prepared);
        var arena = self.storage.promote(self.producer.host.allocator);
        arena.deinit();
    }
};

pub fn send(host: *host_mod.Host, lease: *const host_mod.Host.PendingWorkLease, target: @import("capabilities/routing.zig").LocalTarget, verb: ?[]const u8, args: []const value_mod.Value) !u64 {
    try lease.checkHost(host);
    const id = try vows.peekVowId(host);
    const self = try host.allocator.create(Reply);
    self.* = .{ .producer = .{ .host = host, .destination = .{ .public = self } }, .id = id };
    errdefer self.producer.release();
    self.producer.lease = try lease.fork();
    const row = try vows.reserveRow(host, null, .plain, .none, self.id);
    errdefer host.allocator.destroy(row);
    // This sessionless row owes a public completion. Reserve it before the
    // queue transaction can commit; ordinary resolver rows owe no action.
    try host.reserveActions(1);
    row.role = .{ .owning = &self.producer };
    try local.placeRow(host, row, &self.producer, target, verb, args);
    vows.publishRow(host, row, null);
    host.vow_ids.commit(id);
    return self.id;
}

/// The promise that kept a released row left before the answer came, so
/// nobody is left to hear it. A Vat already settling the vow has taken the
/// listener and fires the row next, which publishes to nobody and retires.
pub fn releaseUnwatched(host: *host_mod.Host, row: *settlement.VowRow) void {
    std.debug.assert(row.handle_released and row.watcher == null);
    if (row.pending_cancel == .row_listener and !host.vat.hasListener(row.vow)) return;
    releasePendingWith(host, row, .terminal);
}

/// Stop a public row hearing its answer. A delivery already on an actor's
/// queue or out over a session still runs. One still waiting on a promise
/// is withdrawn, and a refusal there leaves the handle to release again.
pub fn releasePending(host: *host_mod.Host, row: *settlement.VowRow) settlement.PendingCancel.CancelError!void {
    return releasePendingWith(host, row, .fallible);
}

pub fn releasePendingWith(host: *host_mod.Host, row: *settlement.VowRow, comptime mode: release.CancelMode) switch (mode) {
    .fallible => settlement.PendingCancel.CancelError!void,
    .terminal => void,
} {
    const source = row.role.owning;
    switch (mode) {
        .fallible => try release.detachPending(host, row, null, mode),
        .terminal => release.detachPending(host, row, null, mode),
    }
    switch (source.destination) {
        .public => |reply| reply.cancel(),
        // A call's owner is already going, and it reads nothing more.
        .owning => {},
        .discard => unreachable,
    }
    settlement.markRowSettled(host, row);
    settlement.retireRow(host, row);
    source.release();
}
