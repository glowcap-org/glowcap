//! Host resolver pairs: defer one served turn onto a sessionless Vat vow, then
//! settle that authority off-turn on the Host owner thread.

const std = @import("std");
const Broken = @import("foundation").break_cause.Broken;

const actors = @import("actors");
const model = @import("model");

const host_mod = @import("../host.zig");
const host_pump = @import("../host/pump.zig");
const settlement = @import("settlement.zig");
const session_rows = @import("session_rows.zig");
const vows = @import("../vows.zig");
const Value = @import("../value.zig").Value;

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostError = host_mod.HostError;
const VowRow = settlement.VowRow;

fn peekResolverId(self: *const Host) error{CapabilitySpaceExhausted}!u64 {
    return self.resolver_ids.peek() orelse error.CapabilitySpaceExhausted;
}

/// Atomically mint the resolver authority and defer `turn` onto its vow. Every
/// Host/Vat row and the forward listener are reserved before either side is
/// published, so refusal leaves no resolver and no forwarded effect behind.
/// A turn that fails afterwards takes the deferral back: its answer breaks and
/// the resolver id is spent.
pub fn deferTurn(self: *Host, maybe_session: ?*HostSession, turn: *actors.Turn) !u64 {
    try self.claimOwner();
    const session = maybe_session orelse return deferOwned(self, turn);
    try self.admitApplicationOperation();
    if (session.host != self or self.sessions.get(session.peer_handle) != session)
        return error.ForeignTurn;
    if (turn.vat != &self.vat) return error.ForeignTurn;
    if (!try turn.hasAnswer()) return error.NoAnswer;
    if (turn.port() != &session.served.port) return error.ForeignTurn;
    try self.admitSessionOperation(session);
    const resolver_id = try peekResolverId(self);
    const row = try vows.reserveRow(self, null, .plain, .none, try vows.peekVowId(self));
    errdefer self.allocator.destroy(row);
    try self.resolver_index.ensureUnusedCapacity(self.allocator, 1);
    const vat_reservation = try self.vat.reserveResolverPair();
    const forward_reservation = try turn.reserveForwardVow(.local);
    errdefer turn.cancelForwardVow(forward_reservation);
    try self.vat.enrollTurn(.{ .ctx = row, .commit = keepResolver, .abort = holdResolver, .abort_notify = abortSessionResolver });

    const pair = self.vat.spawnReservedVow(vat_reservation);
    row.vow = pair.vow;
    vows.publishRow(self, row, null);
    self.vow_ids.commit(row.id);
    self.resolver_ids.commit(resolver_id);
    self.resolver_index.putAssumeCapacity(resolver_id, .{
        .row = row,
        .vat_resolver = pair.resolver,
    });
    turn.forwardReservedVow(forward_reservation, pair.vow);
    const destination: VowRow.Role.SessionResolver = .{
        .peer = session.peer_handle,
        .resolver = resolver_id,
    };
    const role: VowRow.Role = if (turn.origin == .eventual)
        .{ .local_resolver = destination }
    else
        .{ .wire_resolver = destination };
    session_rows.holdResolver(row, role, session);
    self.beginSessionOperation(session);
    return resolver_id;
}

fn keepResolver(_: *anyopaque, _: *actors.Vat) void {}

/// A failed turn's resolver breaks its vow, and the break fires the listener
/// forwarded onto it. Listeners run only once every participant has undone
/// its effects, so the whole retirement waits for `abort_notify`. Until then
/// the resolver stays as the turn left it, and no settle can reach it because
/// every settle verb refuses inside Vat execution (`Vat.isExecuting`).
fn holdResolver(_: *anyopaque, _: *actors.Vat, _: Broken) void {}

fn abortSessionResolver(ctx: *anyopaque, _: *actors.Vat, _: Broken) void {
    const row: *VowRow = @ptrCast(@alignCast(ctx));
    const self = row.host;
    const held = switch (row.role) {
        .local_resolver, .wire_resolver => |held| held,
        else => unreachable,
    };
    const entry = self.resolver_index.get(held.resolver) orelse unreachable;
    // The break reaches the deferred answer through its forward listener.
    self.vat.breakVowTerminal(entry.vat_resolver, "TurnAborted");
    retireSettled(self, row, held.resolver);
    // A session ends only at the top level, never under the turn it serves.
    self.finishSessionOperation(self.sessions.get(held.peer) orelse unreachable);
    host_pump.markDirty(self, held.peer);
}

/// Retire a resolver row whose vow has just settled. Its id stays issued, so
/// a later settle is refused `AlreadySettled`.
pub fn retireSettled(self: *Host, row: *VowRow, resolver_id: u64) void {
    settlement.markRowSettled(self, row);
    const removed = self.resolver_index.fetchRemove(resolver_id) orelse unreachable;
    std.debug.assert(removed.value.row == row);
    settlement.retireRow(self, row);
}

/// A never-issued id is a caller defect. An issued id stays spent after
/// settlement. Copy the entry because listeners can grow the index.
fn lookup(self: *Host, id: u64) !vows.ResolverIndexEntry {
    if (!self.resolver_ids.issued(id)) return error.NoSuchResolver;
    return self.resolver_index.get(id) orelse error.AlreadySettled;
}

/// Settle a resolver vow with plain data (ADR-0014). A preparation failure
/// leaves the resolver live for retry.
pub fn fulfill(self: *Host, resolver_id: u64, value: model.Argument) !void {
    try self.refuseReentry();
    if (!try model.argumentIsPlainData(&value)) return error.ForeignArgument;
    const entry = try lookup(self, resolver_id);
    if (entry.row.role == .owning_resolver) {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const converted = try @import("../value_copy.zig").copy(Value, arena.allocator(), value);
        try fulfillOwned(self, entry, converted);
    } else try self.vat.fulfillVow(entry.vat_resolver, value);
    finish(self, entry.row, resolver_id);
}

fn fulfillOwned(self: *Host, entry: vows.ResolverIndexEntry, value: Value) !void {
    const producer = entry.row.role.owning_resolver.producer;
    try producer.prepare(value);
    errdefer producer.cancelPreparation();
    try self.vat.fulfillVow(entry.vat_resolver, .{ .void = {} });
}

/// Settle an application value in the deferred caller's session.
pub fn fulfillValue(self: *Host, resolver_id: u64, value: Value, arena: std.mem.Allocator) !void {
    try self.refuseReentry();
    const entry = try lookup(self, resolver_id);
    if (entry.row.role == .owning_resolver)
        try fulfillOwned(self, entry, value)
    else
        try fulfillSession(self, entry, value, arena);
    finish(self, entry.row, resolver_id);
}

fn fulfillSession(self: *Host, entry: vows.ResolverIndexEntry, value: Value, arena: std.mem.Allocator) !void {
    const role = entry.row.role;
    const peer = role.resolverPeer() orelse return HostError.ForeignArgument;
    const session = self.sessions.get(peer) orelse return HostError.ForeignArgument;
    // A reply nobody receives gives its capabilities no name on the session.
    if (!self.vat.resolverIsHeard(entry.vat_resolver))
        return self.vat.fulfillVow(entry.vat_resolver, .{ .void = {} });

    var prepared = try self.prepareValues(session, arena, &.{value});
    defer prepared.deinit();
    if (role == .local_resolver) {
        // Local listeners take their own retains and may stage sends.
        try self.vat.fulfillVow(entry.vat_resolver, prepared.values[0]);
        return prepared.finishLocalBorrow();
    }
    {
        prepared.beginStaging();
        defer prepared.endStaging();
        try self.vat.fulfillVow(entry.vat_resolver, prepared.values[0]);
    }
    _ = prepared.commit();
}

/// Break a resolver vow. `reason` is borrowed for this call.
pub fn breakVow(self: *Host, resolver_id: u64, reason: Broken) !void {
    try self.refuseReentry();
    const entry = try lookup(self, resolver_id);
    try self.vat.breakVow(entry.vat_resolver, reason);
    finish(self, entry.row, resolver_id);
}

/// Preserve the producer's typed failure only if the Vat accepts the break.
pub fn reject(self: *Host, resolver_id: u64, kind: @import("../host/action.zig").VowFailure, reason: Broken) !void {
    try self.refuseReentry();
    const entry = try lookup(self, resolver_id);
    if (entry.row.role == .owning_resolver) {
        const producer = entry.row.role.owning_resolver.producer;
        const previous = producer.failure_kind;
        producer.failure_kind = kind;
        errdefer producer.failure_kind = previous;
        try self.vat.breakVow(entry.vat_resolver, reason);
    } else try self.vat.breakVow(entry.vat_resolver, reason);
    finish(self, entry.row, resolver_id);
}

/// Relinquish a resolver's answer. Session teardown may have consumed the
/// resolver already. That is complete cleanup, while an unminted id still
/// identifies a caller defect. Top-level ownership and retry rules match break.
pub fn abandon(self: *Host, resolver_id: u64, reason: []const u8) !void {
    self.resolverBreak(resolver_id, Broken.unnamed(reason)) catch |err| switch (err) {
        error.AlreadySettled => {},
        else => return err,
    };
}

/// The Vat accepted the answer and the caller committed its projections.
/// Only now may the pump run their settlement actions.
fn finish(self: *Host, row: *VowRow, resolver_id: u64) void {
    const role = row.role;
    retireSettled(self, row, resolver_id);
    if (role == .owning_resolver) {
        role.owning_resolver.producer.release();
    } else if (role.resolverPeer()) |peer_handle| {
        const session = self.sessions.get(peer_handle) orelse return;
        self.finishSessionOperation(session);
        host_pump.markDirty(self, peer_handle);
        host_pump.finishCommittedWork(self, session);
    }
}

/// Local owning deferral reserves the existing Host/Vat resolver and listener
/// indexes. Its turn participant retracts the settle authority on outer-turn
/// failure. Ordinary success leaves only the durable caller's explicit handle.
fn deferOwned(self: *Host, turn: *actors.Turn) !u64 {
    const producer = try @import("../host/local_delivery.zig").producer(turn);
    if (producer.host != self or turn.port() != null or producer.phase != .running or producer.lease == null)
        return error.ForeignTurn;
    if (!self.lifecyclePhase().serving()) return error.HostClosing;
    if (!try turn.hasAnswer()) return error.NoAnswer;
    const resolver = try peekResolverId(self);
    const row = try vows.reserveRow(self, null, .plain, .none, try vows.peekVowId(self));
    errdefer self.allocator.destroy(row);
    try self.resolver_index.ensureUnusedCapacity(self.allocator, 1);
    const reservation = try self.vat.reserveResolverPair();
    const forward = try turn.reserveForwardVow(.local);
    errdefer turn.cancelForwardVow(forward);
    try self.vat.enrollTurn(.{ .ctx = row, .commit = keepResolver, .abort = holdResolver, .abort_notify = abortOwnedResolver });
    const pair = self.vat.spawnReservedVow(reservation);
    row.vow = pair.vow;
    producer.retain();
    row.role = .{ .owning_resolver = .{ .producer = producer, .resolver = resolver } };
    vows.publishRow(self, row, null);
    self.vow_ids.commit(row.id);
    self.resolver_ids.commit(resolver);
    self.resolver_index.putAssumeCapacity(resolver, .{ .row = row, .vat_resolver = pair.resolver });
    turn.forwardReservedVow(forward, pair.vow);
    return resolver;
}

fn abortOwnedResolver(ctx: *anyopaque, _: *actors.Vat, _: Broken) void {
    const row: *settlement.VowRow = @ptrCast(@alignCast(ctx));
    terminateOwned(row);
}

/// Removal invalidates the index iterator. Sessionless resolvers have no
/// session links, so borrow one for the duration of cancellation. Retirement
/// unlinks each row before freeing it.
pub fn cancelOwned(self: *Host) void {
    var pending: session_rows.Heads = .{};
    var entries = self.resolver_index.valueIterator();
    while (entries.next()) |entry| {
        if (entry.row.role == .owning_resolver)
            session_rows.link(&pending, entry.row, .held);
    }
    while (pending.held) |row| terminateOwned(row);
}

/// Terminal rollback/cancellation consumes only an exclusively held owning
/// resolver. The static break reaches its original producer without allocation.
/// The failed turn's producer participant preserves the actual failure text.
fn terminateOwned(row: *VowRow) void {
    const self = row.host;
    const owner = row.role.owning_resolver;
    const entry = self.resolver_index.get(owner.resolver) orelse unreachable;
    self.vat.breakVowTerminal(entry.vat_resolver, "TurnAborted");
    retireSettled(self, row, owner.resolver);
    owner.producer.release();
}
