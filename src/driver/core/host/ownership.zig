//! Host construction, aggregate destruction, and exclusive-owner transfer.
//!
//! The Host root owns the state layout and supported index. This internal leaf
//! owns the one transaction that creates or retires that whole aggregate. It
//! does not add a runtime owner object or widen `driver.core`'s namespace.

const std = @import("std");

const foundation = @import("foundation");
const engine = @import("engine");
const actors = @import("actors");

const host_mod = @import("../host.zig");
const capability = @import("../capability.zig");
const sessions = @import("../sessions.zig");
const enliven = @import("../enliven.zig");
const capability_promise = @import("../capability_promise.zig");
const action = @import("action.zig");
const admission = @import("admission.zig");
const memory_limits = @import("memory/limits.zig");
const host_close = @import("close.zig");
const host_pump = @import("pump.zig");

const Host = host_mod.Host;
const crypto = @import("crypto");

/// Why an I/O owner cannot adopt this byte-fed Host. Queued actions transfer.
/// Live sessions, borrowed actions, and outstanding dial effects still have
/// an external owner.
pub const RuntimeAdoptionError = error{
    WrongThread,
    ReenteredHost,
    HostClosing,
    HostNotQuiescent,
};

/// Validate transfer from a byte-fed driver to an owning runtime. An
/// executor that took a dial action must report its result before transfer,
/// even after the action's payload is no longer borrowed.
pub fn checkRuntimeAdoption(self: *const Host) RuntimeAdoptionError!void {
    try admission.checkOwnerIfClaimed(self);
    if (self.callback_latch.isHeld()) return error.ReenteredHost;
    if (self.lifecyclePhase() != .active) return error.HostClosing;
    if (self.sessions.count() != 0 or self.borrowed_action != .empty or
        self.node.hasInFlightDialEffect())
        return error.HostNotQuiescent;
}

/// Construct one sans-I/O Host. The durable identity seed remains stable while
/// the session root is replaced per process so every session key is distinct.
pub fn init(
    allocator: std.mem.Allocator,
    seed: [crypto.seed_bytes]u8,
    session_seed_root: [crypto.seed_bytes]u8,
    opts: Host.Options,
) Host.InitError!Host {
    try opts.validate();
    return construct(allocator, null, seed, session_seed_root, opts);
}

/// Construct a Host under one memory limit. The Host allocates only through
/// the limit's allocator, so every byte it asks for is counted. The embedder
/// owns the limit and keeps it at one address for the Host's life. A limit
/// whose limits are closer than the frame cap needs (`Host.memoryBandFor`)
/// is refused `error.InvalidMemoryLimit`. `Host.memoryLimitsUnder` gives
/// the limits for one number.
///
/// While the Host has allocated its soft limit or more, a frame that starts
/// work is held: its feed is refused `error.OutOfMemory` with nothing
/// recorded, so the same input feeds again. A partner's releases and its
/// abort are still served, and may allocate above the hard limit, because
/// they give memory back. A session's frames apply in order, so a release
/// behind a held frame waits with it. An allocation by any other work that
/// would pass the hard limit fails the work that asked. Memory an operation
/// takes from its caller's allocator is not counted, and neither is an
/// adopted peer, which keeps its embedder's. When a session's input stays
/// refused, the Host chooses one session to close by memory held, stalled
/// output and the work a close would interrupt.
pub fn initLimited(
    memory: *foundation.pressure.Allocator,
    seed: [crypto.seed_bytes]u8,
    session_seed_root: [crypto.seed_bytes]u8,
    opts: Host.Options,
) Host.InitError!Host {
    try opts.validate();
    if (!memory_limits.roomFits(memory.limitsNow(), opts.limits.max_frame_bytes)) return error.InvalidMemoryLimit;
    return construct(memory.allocator(), memory, seed, session_seed_root, opts);
}

fn construct(
    allocator: std.mem.Allocator,
    memory: ?*foundation.pressure.Allocator,
    seed: [crypto.seed_bytes]u8,
    session_seed_root: [crypto.seed_bytes]u8,
    opts: Host.Options,
) Host {
    const node = engine.Node.init(allocator, seed);
    return .{
        .allocator = allocator,
        .memory = memory,
        .node = node,
        .publications = .empty,
        .publication_secret = node.hostBearerSecret(),
        .dial_targets = .init(session_seed_root),
        .opts = opts,
        .vat = actors.Vat.init(allocator),
        .capabilities = capability.Registry.init(opts.capability_id_issuer),
        .session_seed_root = session_seed_root,
    };
}

/// Convenience destruction for callers that have no teardown recipient.
pub fn deinit(self: *Host) void {
    _ = deinitOutcome(self);
}

/// Tear down every Host-owned authority. Far vows break before session shells
/// retire so listeners and host-owned enliven bridges receive an outcome. The
/// first ingress-retirement refusal is returned only after the complete sweep.
pub fn deinitOutcome(self: *Host) ?anyerror {
    self.assertOwner();
    std.debug.assert(!self.callback_latch.isHeld());
    @import("admission.zig").runDeferredReleases(self);
    var first_failure: ?anyerror = null;
    // Break listeners under the callback latch; nested work only enqueues and
    // every resulting queue row is retired later in this same sweep.
    const break_hold = self.callback_latch.hold();
    var break_it = self.sessions.valueIterator();
    while (break_it.next()) |session| {
        session.*.served.port.breakFarVows(session.*.served.closeReason("host released"));
        _ = self.capabilities.invalidatePeer(session.*.peer_handle);
        @import("../vows/release.zig").dropSessionRows(self, session.*, session.*.served.closeReason("host released"));
    }
    capability_promise.hostReleased(self, "host released");
    // A listener the break fired may have released an operation, which queued
    // its release under the latch. Run those while the sessions and vows they
    // name are alive. The latch then stays held: the Host does not outlive
    // this sweep.
    break_hold.release();
    @import("admission.zig").runDeferredReleases(self);
    _ = self.callback_latch.hold();
    // Actor destructors may consume remote retains, and may still name a
    // session, because the caller of this release learns its handles are dead
    // only when it returns. They find an empty session index and release-only
    // capability rows, and every shell stays readable until the Vat is gone.
    var shells = self.sessions;
    self.sessions = .empty;
    self.notices = .{};
    var retire_it = shells.valueIterator();
    while (retire_it.next()) |session| {
        self.traceClose(session.*);
        // Drop indexes before freeing their borrowed dialed-designator keys.
        sessions.unindexSession(self, session.*);
        sessions.cancelSessionIngress(self, session.*, session.*.served.closeReason("host released")) catch |err| {
            if (first_failure == null) first_failure = err;
        };
        host_close.markSessionTerminating(self, session.*, session.*.served.closeReason("host released"));
        sessions.retireSessionShell(self, session.*);
    }
    // Provisional exporter peers can retain local actor roots, so the Node
    // retires while the Vat those projections name is still alive.
    host_pump.deinitParkedNodeActions(self);
    self.node.deinit();
    self.vat.deinit();
    var free_it = shells.valueIterator();
    while (free_it.next()) |session| sessions.freeSessionShell(self, session.*);
    shells.deinit(self.allocator);
    var publications = self.publications.valueIterator();
    while (publications.next()) |row| self.allocator.free(row.name);
    self.publications.deinit(self.allocator);
    self.turn_receipts.deinit(self.allocator);
    if (self.turn_queue) |queue| queue.deinit(self.allocator);
    self.partner_by_side.deinit(self.allocator);
    self.durable_peers.deinit(self.allocator);
    // Every session is freed above, so no handshake still borrows the keys.
    if (self.sealed_identity) |identity| identity.destroy(self.allocator);
    self.dial_targets.deinit(self.allocator);
    // Every key is this Host's copy: `defineTransports` refuses a known name
    // before it dupes, so the map never holds a static symbol.
    var transport_it = self.transport_profiles.keyIterator();
    while (transport_it.next()) |transport| self.allocator.free(@constCast(transport.*));
    self.transport_profiles.deinit(self.allocator);
    switch (self.borrowed_action) {
        .empty => {},
        .delivered, .retry => |last| action.freeStorage(self.allocator, last),
    }
    for (self.actions.unpopped()) |queued| action.freeStorage(self.allocator, queued);
    self.actions.deinit(self.allocator);
    // Far rows retired through the break above. Local rows remain after the
    // Vats are gone: never fired, or settled with the completion a public
    // one keeps until its release.
    self.resolver_index.deinit(self.allocator);
    var vow_it = self.vows.valueIterator();
    while (vow_it.next()) |row| {
        std.debug.assert(row.*.completion == .none or row.*.role == .public_local);
        @import("../vows/completion.zig").freeHeld(self, row.*, .torn_down);
        switch (row.*.role) {
            .owning => |producer| producer.release(),
            .owning_resolver => |resolver| resolver.producer.release(),
            else => {},
        }
        self.allocator.destroy(row.*);
    }
    self.vows.deinit(self.allocator);
    enliven.deinitParkedEnlivens(self);
    self.memory_state.deinit(self.allocator);
    self.held_releases.deinit(self.allocator);
    self.session_finishes.deinit(self.allocator);
    capability_promise.deinit(self);
    self.capabilities.deinit(self.allocator);
    // Every session key, ephemeral, and wire salt derived from the root.
    std.crypto.secureZero(u8, &self.session_seed_root);
    // An operation is released before its Host is destroyed. One released
    // from a destructor this sweep ran would queue behind the last drain.
    std.debug.assert(self.deferred_releases == null);
    return first_failure;
}

/// Destroy after an adapter transfers exclusive terminal ownership to this
/// thread. No Host call may remain in flight or begin afterward.
pub fn deinitAfterOwnershipTransfer(self: *Host) ?anyerror {
    std.debug.assert(!self.callback_latch.isHeld());
    transferOwnerForRelease(self);
    return deinitOutcome(self);
}

/// Give the Host to whichever thread runs its teardown. Release is terminal,
/// so the caller's guarantee that no Host call is in flight or will begin is
/// the whole transfer. A finalizer relies on it when the driving thread has
/// already exited.
pub fn transferOwnerForRelease(self: *Host) void {
    self.owner_tid = admission.initial_owner_thread_id;
}

/// Validate terminal ownership transfer without claiming the ordinary driving
/// thread. Release is legal only outside a callback window.
pub fn checkReleaseOwnershipTransfer(self: *const Host) error{ReenteredHost}!void {
    if (self.callback_latch.isHeld()) return error.ReenteredHost;
}
