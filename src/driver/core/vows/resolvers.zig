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
const lower = @import("../host/capabilities/lower.zig");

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
        .vow_id = row.id,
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
    std.debug.assert(self.resolver_index.remove(resolver_id));
    settlement.retireRow(self, row);
}

/// Settle a resolver vow fulfilled (ADR-0014). Top-level: the settle runs the
/// deferred answer's listeners and pumps every session it dirtied, so it
/// refuses from inside a callback. A successful settle consumes the resolver.
/// Preparation failure leaves it live for retry. `value` must contain no
/// capability authority.
pub fn fulfill(self: *Host, resolver_id: u64, value: model.Argument) !void {
    try self.refuseReentry();
    if (!try model.argumentIsPlainData(&value)) return error.ForeignArgument;
    if (self.resolver_index.get(resolver_id)) |entry| {
        const row = self.vows.get(entry.vow_id) orelse unreachable;
        if (row.role == .owning_resolver) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const converted = try @import("../value_copy.zig").copy(@import("../value.zig").Value, arena.allocator(), value);
            return fulfillValue(self, resolver_id, converted, arena.allocator());
        }
    }
    try settle(self, resolver_id, .{ .fulfilled = value }, null);
}

/// Settle an owning-thread application value in the deferred caller's session.
/// Capability projections remain rollback-owned until settlement commits. This
/// path borrows leaf data and allocates only lowering containers in `arena`.
/// The existing Vat settlement scope owns the listener lifetime. Wire answers
/// transfer foreign occurrences through Node's ordinary outbound staging.
pub fn fulfillValue(self: *Host, resolver_id: u64, value: @import("../value.zig").Value, arena: std.mem.Allocator) !void {
    try self.refuseReentry();
    if (!self.resolver_ids.issued(resolver_id)) return error.NoSuchResolver;
    const entry = self.resolver_index.get(resolver_id) orelse return error.AlreadySettled;
    const row = self.vows.get(entry.vow_id) orelse unreachable;
    if (row.role == .owning_resolver) {
        const producer = row.role.owning_resolver.producer;
        try producer.prepare(value);
        errdefer producer.cancelPreparation();
        try settle(self, resolver_id, .{ .fulfilled = .{ .void = {} } }, null);
        return;
    }
    const peer = row.role.resolverPeer() orelse return HostError.ForeignArgument;
    const session = self.sessions.get(peer) orelse return HostError.ForeignArgument;
    const local_answer = row.role == .local_resolver;
    // A reply nobody receives gives its capabilities no name on the session.
    if (!self.vat.resolverIsHeard(entry.vat_resolver))
        return settle(self, resolver_id, .{ .fulfilled = .{ .void = {} } }, null);
    var prepared = try self.prepareValues(session, arena, &.{value});
    defer prepared.deinit();
    // Only the served wire answer produces outbound occurrences. Local
    // listeners may enqueue their own sends, each with its own staging scope.
    const staging: ?*lower.PreparedValues = if (local_answer) null else &prepared;
    try settle(self, resolver_id, .{ .fulfilled = prepared.values[0] }, staging);
    // Local listeners have acquired their own canonical retains synchronously.
    // Only a wire answer transfers a projection into session-owned authority.
    if (local_answer) prepared.finishLocalBorrow() else _ = prepared.commit();
}

/// Break a resolver vow. `reason` is borrowed for this call. Ownership and
/// retry behavior match `fulfill`.
pub fn breakVow(self: *Host, resolver_id: u64, reason: Broken) !void {
    try self.refuseReentry();
    try settle(self, resolver_id, .{ .broken = reason }, null);
}

/// Preserve an owning producer's typed failure through deferred settlement.
/// Wire breaks carry their existing protocol diagnostic. Neither kind proves
/// whether an external effect applied. Receipt outcome belongs to its owner.
pub fn reject(self: *Host, resolver_id: u64, kind: @import("../host/action.zig").VowFailure, reason: Broken) !void {
    try self.refuseReentry();
    if (!self.resolver_ids.issued(resolver_id)) return error.NoSuchResolver;
    const entry = self.resolver_index.get(resolver_id) orelse return error.AlreadySettled;
    const row = self.vows.get(entry.vow_id) orelse unreachable;
    if (row.role != .owning_resolver) return settle(self, resolver_id, .{ .broken = reason }, null);
    const producer = row.role.owning_resolver.producer;
    const previous = producer.failure_kind;
    producer.failure_kind = kind;
    errdefer producer.failure_kind = previous;
    try settle(self, resolver_id, .{ .broken = reason }, null);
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

fn settle(self: *Host, resolver_id: u64, resolution: actors.Resolution, staging: ?*lower.PreparedValues) !void {
    // An id this Host never minted is a caller defect, distinct from a
    // consumed settle authority.
    if (!self.resolver_ids.issued(resolver_id)) return error.NoSuchResolver;
    const entry = self.resolver_index.get(resolver_id) orelse
        return error.AlreadySettled;
    const row = self.vows.get(entry.vow_id) orelse unreachable;
    const role = row.role;
    switch (resolution) {
        .fulfilled => |value| {
            if (staging) |prepared| {
                prepared.beginStaging();
                defer prepared.endStaging();
                try self.vat.fulfillVow(entry.vat_resolver, value);
            } else try self.vat.fulfillVow(entry.vat_resolver, value);
        },
        .broken => |reason| try self.vat.breakVow(entry.vat_resolver, reason),
        .give => unreachable,
    }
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
    self.resolver_index.putAssumeCapacity(resolver, .{ .vow_id = row.id, .vat_resolver = pair.resolver });
    turn.forwardReservedVow(forward, pair.vow);
    return resolver;
}

fn abortOwnedResolver(ctx: *anyopaque, _: *actors.Vat, _: Broken) void {
    const row: *settlement.VowRow = @ptrCast(@alignCast(ctx));
    terminateOwned(row.host, row.role.owning_resolver.resolver);
}

/// Terminal rollback/cancellation consumes only an exclusively held owning
/// resolver. The static break reaches its original producer without allocation.
/// The failed turn's producer participant preserves the actual failure text.
pub fn terminateOwned(self: *Host, resolver: u64) void {
    const entry = self.resolver_index.get(resolver) orelse unreachable;
    const row = self.vows.get(entry.vow_id) orelse unreachable;
    const producer = row.role.owning_resolver.producer;
    self.vat.breakVowTerminal(entry.vat_resolver, "TurnAborted");
    retireSettled(self, row, resolver);
    producer.release();
}
