//! Multiplexed-resident connection adoption.

const std = @import("std");

const model = @import("model");
const net = @import("net");
const driver_core = @import("driver_core");

const carrier = @import("carrier.zig");
const descriptor_wait = @import("descriptor_wait.zig");
const pending = @import("pending.zig");
const pump = @import("pump.zig");
const resident_pump = @import("resident_pump.zig");
const step = @import("step.zig");
const resident_state = @import("resident.zig");
const runtime = @import("../host_runtime.zig");

const HostRuntime = runtime.HostRuntime;
const Internal = runtime.Internal;
const Budget = driver_core.Budget;
const Error = driver_core.Error;
const Wire = HostRuntime.Wire;

/// Resolve and dial through the one provider registry, then adopt the wire.
pub fn bindWire(
    self: *HostRuntime,
    session: *driver_core.HostSession,
    locator: model.PeerLocator,
    options: net.OperationOptions,
) !void {
    const provider = Internal.providerFor(self, locator.transport) orelse return Error.UnknownTransport;
    const resident_index = provider.resident;
    const dialer = self.residents.items[resident_index].resident.dialer() orelse
        return Error.UnknownTransport;
    try bindResidentWire(self, session, resident_index, dialer, locator, options);
}

/// Begin a resident dial, await its completion while serving siblings, bind
/// its channel-proved key, adopt the claimed connection, and start its wire.
/// The await drains core actions, so the session's flush can fire before its
/// wire exists. A sealed dial's first handshake message waits in its channel,
/// where no later flush would find it.
fn bindResidentWire(
    self: *HostRuntime,
    session: *driver_core.HostSession,
    resident_index: usize,
    dialer: net.MultiplexedResident.Dialer,
    locator: model.PeerLocator,
    options: net.OperationOptions,
) !void {
    const registered = &self.residents.items[resident_index];
    const resident = registered.resident;
    const request_id = try Internal.mintRuntimeId(&registered.next_request);
    var attempt = switch (dialer.startDial(request_id, locator, options, .application)) {
        .admitted => |attempt| attempt,
        .failed => |failure| return failure.classification,
    };
    defer if (attempt.deinit()) |failure| Internal.noteTerminalFailureChain(self, failure);
    var conn = try awaitResidentConnect(self, resident_index, &attempt, self.opts.handshake);
    defer Internal.retireClaim(self, resident_index, &conn);
    const conn_id = conn.borrow() orelse return error.ProviderContract;
    if (try resident.connRemoteKey(conn_id)) |key|
        session.served.port.peer.bindVerifiedChannelKey(key);
    try adoptResidentConn(self, session, resident_index, &conn);
    try startWire(self, session, session);
}

/// Start the wire `adoptResidentConn` just made for `session`: write what the
/// session queued while it had no wire, then read once. A resident reports a
/// connection's readiness in records that are consumed when drained, and a
/// record that fired before the wire existed named a connection the runtime
/// could not route. The far peer's hello can arrive that early. One attempt
/// in each direction stands in for any such record, and later I/O follows the
/// records. A write failure closes the wire with its cause. A caller that
/// awaits `session` itself passes it as `own` and hears the refusal the read
/// finds exactly, as `feedReadable` reports it.
fn startWire(self: *HostRuntime, session: *driver_core.HostSession, own: ?*driver_core.HostSession) !void {
    const wire = self.wires.get(session.peer_handle).?;
    Internal.writeOutbound(self, wire) catch |err| {
        carrier.closeWireForFailedWrite(self, wire, err);
        if (wire.closed) return;
    };
    // The read lists the wire if it leaves input the sweep can move
    // (`readAndFeed`).
    if (!wire.closed) _ = try Internal.feedReadable(self, wire, if (own) |caller| .{ .fixed = caller.peer_handle } else null);
}

/// Start the wire of a staged adoption. No caller awaits the session, so a
/// failure closes the wire with its cause and the pending open reports it.
pub fn startAdoptedWire(self: *HostRuntime, session: *driver_core.HostSession) void {
    startWire(self, session, null) catch |err|
        Internal.closeWire(self, self.wires.get(session.peer_handle).?, err);
}

/// Park until the resident connect result drains, servicing all other ready
/// sources meanwhile under the handshake budget.
fn awaitResidentConnect(
    self: *HostRuntime,
    resident_index: usize,
    attempt: *net.multiplexed_resident.DialAttempt,
    budget: Budget,
) !net.multiplexed_resident.ClaimedConnection {
    const request_id = attempt.id() orelse return error.ProviderContract;
    const key = resident_state.RequestKey{ .resident = resident_index, .request = request_id };
    var wait = resident_state.DialWait{};
    try self.pending_resident_dials.put(self.allocator, key, &wait);
    defer std.debug.assert(self.pending_resident_dials.remove(key));
    const deadline_ms = self.budgetDeadline(budget);
    while (true) {
        // A sibling's close grace bounds this wait, so it expires here too.
        try step.progressDueCloses(self);
        try Internal.applySettleMailbox(self);
        _ = try Internal.attempt(self, .operational, .turn);
        try Internal.advancePendingOpens(self);
        Internal.advancePendingListeners(self);
        if (wait.ready) return switch (attempt.finish()) {
            .connected => |conn| conn,
            .failed => |failure| failure.classification,
        };
        if (deadline_ms) |deadline| if (self.nowMs() >= deadline) return Error.HandshakeTimedOut;
        const limit: descriptor_wait.Wait = if (deadline_ms) |deadline| .{ .deadline = deadline } else .forever;
        const index = try pump.waitForSource(self, limit, false) orelse continue;
        _ = try Internal.serviceResident(self, index, null);
    }
}

/// A close can outlive a failed adoption even if the allocator just refused
/// the handshake. Store one identity inline. On overlap the table takes
/// over all identities, so each close has exactly one place to look.
pub const ClosingClaims = struct {
    const Key = resident_state.ConnectionKey;
    const Table = std.AutoHashMapUnmanaged(Key, void);

    keys: union(enum) { empty, one: Key, many: Table } = .empty,
    reserved: u32 = 0,

    pub fn deinit(self: *ClosingClaims, allocator: std.mem.Allocator) void {
        std.debug.assert(self.reserved == 0 and self.count() == 0);
        if (self.keys == .many) self.keys.many.deinit(allocator);
    }

    pub fn count(self: *const ClosingClaims) usize {
        return switch (self.keys) {
            .empty => 0,
            .one => 1,
            .many => |*table| table.count(),
        };
    }

    /// Include claims still inside provider callbacks. Leave any existing
    /// key in place if promotion fails before the next provider call.
    fn reserve(self: *ClosingClaims, allocator: std.mem.Allocator) !void {
        if (self.keys == .many) {
            try self.keys.many.ensureUnusedCapacity(allocator, self.reserved + 1);
        } else if (self.keys == .one or self.reserved != 0) {
            var table: Table = .empty;
            try table.ensureTotalCapacity(allocator, 2);
            if (self.keys == .one) table.putAssumeCapacity(self.keys.one, {});
            self.keys = .{ .many = table };
        }
        self.reserved += 1;
    }

    fn release(self: *ClosingClaims) void {
        std.debug.assert(self.reserved != 0);
        self.reserved -= 1;
    }

    fn remember(self: *ClosingClaims, key: Key) void {
        std.debug.assert(self.reserved != 0);
        if (self.keys == .many) {
            self.keys.many.putAssumeCapacity(key, {});
        } else {
            std.debug.assert(self.keys == .empty);
            self.keys = .{ .one = key };
        }
    }

    /// CLOSED can predate a request or outlive its result. Only a pending
    /// close owns a call to the provider, which can still need more time.
    pub fn complete(self: *ClosingClaims, host: *HostRuntime, key: Key) void {
        switch (self.keys) {
            .empty => return,
            .one => |one| if (!std.meta.eql(one, key)) return,
            .many => |*table| if (!table.contains(key)) return,
        }
        const resident = host.residents.items[key.resident].resident;
        const outcome = resident.connCloseOutcome(key.conn, .no_wait);
        if (outcome == .pending) return;
        // The callback above can itself have promoted the inline key.
        if (self.keys == .many) {
            std.debug.assert(self.keys.many.remove(key));
        } else {
            self.keys = .empty;
        }
        if (outcome == .failed) @import("failures.zig").reportResidentTeardown(host, outcome.failed);
    }

    /// Teardown cannot park. Leave unfinished no-wait closes with the provider.
    pub fn drain(self: *ClosingClaims, host: *HostRuntime) void {
        switch (self.keys) {
            .empty => {},
            .one => |key| {
                self.keys = .empty;
                finish(host, key);
            },
            .many => |*table| {
                if (table.count() == 0) return;
                var it = table.keyIterator();
                while (it.next()) |key| finish(host, key.*);
                table.clearRetainingCapacity();
            },
        }
    }

    fn finish(host: *HostRuntime, key: Key) void {
        const resident = host.residents.items[key.resident].resident;
        const outcome = resident.connAbortOutcome(key.conn, .no_wait) orelse
            resident.connCloseOutcome(key.conn, .no_wait);
        if (outcome == .failed) @import("failures.zig").reportResidentTeardown(host, outcome.failed);
    }
};

/// A successful adoption took the claim. For a refusal, keep only the
/// resident identity until the provider has actually finished closing.
pub fn retireClaim(self: *HostRuntime, index: usize, claim: *net.multiplexed_resident.ClaimedConnection) void {
    const key = closeClaim(self, index, claim) orelse return;
    self.closing_claims.reserve(self.allocator) catch |err| return self.noteTerminalFailure(err);
    defer self.closing_claims.release();
    self.closing_claims.remember(key);
}

fn closeClaim(self: *HostRuntime, index: usize, claim: *net.multiplexed_resident.ClaimedConnection) ?resident_state.ConnectionKey {
    const id = claim.borrow() orelse return null;
    switch (claim.deinit()) {
        .complete => {},
        .failed => |failure| @import("failures.zig").reportResidentTeardown(self, failure),
        .pending => return .{ .resident = index, .conn = id },
    }
    return null;
}

const Handshake = struct { row: *pending.Open, session: *driver_core.HostSession };
const ClaimOutcome = union(enum) { ready: Handshake, failed: @import("../operation_failure.zig").OperationFailure };

/// Calling the provider commits the outcome. Only a usable connection needs
/// a handshake row, but even an unusable one may close later.
pub fn claimExternal(
    admission: pending.OpenAdmission,
    transport: []const u8,
    role: HostRuntime.ExternalAdoptionRole,
    index: usize,
    claimer: net.MultiplexedResident.ExternalClaimer,
    subject: usize,
) !ClaimOutcome {
    const self = admission.runtime;
    try self.closing_claims.reserve(self.allocator);
    defer self.closing_claims.release();
    var claim = switch (claimer.claimExternal(subject)) {
        .failed => |refusal| return .{ .failed = .fromReport(.{
            .chain = refusal.chain,
            .phase = refusal.carrier_phase,
            .detail = refusal.carrier_detail,
        }) },
        .claimed => |connection| connection,
    };
    const ready = prepareHandshake(admission, transport, role, index, &claim) catch |err| {
        // Closing can latch its own failure. Preserve the original verdict.
        const cause = self.operationFailure(err);
        if (closeClaim(self, index, &claim)) |key| self.closing_claims.remember(key);
        return .{ .failed = cause };
    };
    return .{ .ready = ready };
}

/// External dials name the provider's verified peer. An accepted session
/// uses our advertised location. Only a bound wire takes the claim.
fn prepareHandshake(
    admission: pending.OpenAdmission,
    transport: []const u8,
    role: HostRuntime.ExternalAdoptionRole,
    resident_index: usize,
    claimed: *net.multiplexed_resident.ClaimedConnection,
) !Handshake {
    const self = admission.runtime;
    const conn_id = claimed.borrow() orelse return error.ProviderContract;
    const key = try claimed.resident.connRemoteKey(conn_id) orelse return error.InvalidAddress;

    const row = try admission.reserveRow();
    errdefer self.allocator.destroy(row);
    const session = switch (role) {
        .dialed => blk: {
            const designator = key.toDesignator();
            break :blk try self.core.openDialedEnsuringLocator(.hintless(transport, &designator));
        },
        .accepted => try self.core.openAcceptedAdvertised(transport),
    };
    errdefer Internal.abandonFreshSession(self, session);
    session.served.port.peer.bindVerifiedChannelKey(key);
    try adoptResidentConn(self, session, resident_index, claimed);
    return .{ .row = row, .session = session };
}

pub fn adoptResidentConn(
    self: *HostRuntime,
    session: *driver_core.HostSession,
    resident_index: usize,
    claimed: *net.multiplexed_resident.ClaimedConnection,
) !void {
    const conn = claimed.borrow() orelse return error.ProviderContract;
    const profile = try session.host.transportProfile(session.transportName());
    // A resident that lends its received bytes is never read into scratch.
    const lends = self.residents.items[resident_index].resident.vtable.borrowed_read != null;
    const read_buf_len: usize = if (lends) 0 else switch (session.wire.framing) {
        .byte_stream => self.opts.wire_buffer_bytes,
        .message => @max(
            self.opts.wire_buffer_bytes,
            @max(session.served.port.peer.limits().max_frame_bytes, profile.max_packet_bytes),
        ),
    };
    if (self.resident_read_bytes < read_buf_len) {
        const grown = try self.allocator.alloc(u8, resident_pump.scratchBytes(read_buf_len));
        self.allocator.free(self.resident_read_scratch);
        self.resident_read_scratch = grown;
        self.resident_read_bytes = read_buf_len;
    }
    try Internal.reserveCloseEvent(self);
    errdefer Internal.releaseCloseEvent(self);
    try self.wires.reserve(self.allocator, session.peer_handle);
    try self.resident_wires.ensureUnusedCapacity(self.allocator, 1);
    const wire = try self.allocator.create(Wire);
    wire.* = .{
        .link = .{ .index = resident_index, .conn = conn },
        .session = session,
    };
    self.wires.placeReserved(session.peer_handle, wire);
    self.resident_wires.putAssumeCapacity(.{ .resident = resident_index, .conn = conn }, wire);
    self.open_wire_count += 1;
    _ = claimed.take();
}
