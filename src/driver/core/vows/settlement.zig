//! Host-vow rows and their one settlement authority.
//!
//! A row's listener callback, pending-operation accounting, answer-release
//! ownership, action-queue completion, and fetched-capability enrollment all
//! change together. Keeping that transition here lets the public vow verbs
//! reserve and attach rows without carrying the terminal state machine beside
//! every send and projection operation.

const std = @import("std");

const foundation = @import("foundation");
const actors = @import("actors");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const host_pump = @import("../host/pump.zig");
const capability_promise = @import("../capability_promise.zig");
const completion = @import("completion.zig");
const session_rows = @import("session_rows.zig");
const host_action = @import("../host/action.zig");
const value_mod = @import("../value.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const asFarRef = @import("../host/capabilities/identity.zig").asFarRef;
const capability = @import("../capability.zig");
const host_admission = @import("../host/admission.zig");

/// One live public host-vow handle. The row holds the vow's single Vat
/// listener slot from mint (`fire`). Settlement records the outcome and ends
/// the pending session operation, but an embedder-owned handle remains live
/// until explicit release. The row owns an answer or shares its producer's
/// custody. The Session decides whether that answer is a wire question or a
/// local listen record. `inner` receives the resolution as a bounded borrow.
/// Without one, settlement queues an owned completion for the embedder.
pub const VowRow = struct {
    /// Keep the indexed row in the SMP allocator's existing 256-byte slot.
    pub const size_budget_bytes = 256;

    host: *Host,
    /// Changes that affect an index go through `session_rows`.
    role: Role,
    id: u64,
    vow: actors.Vow,
    kind: Kind = .plain,
    answer_release: AnswerRelease,
    /// Queue ownership prepared by `vowOn` for a remote answer. It remains a
    /// reservation while the observer is pending, becomes a POD engine carrier
    /// at settlement, and is cancelled if the session retires first.
    observer_release: ?engine.Peer.PendingReservation = null,
    pending_cancel: PendingCancel = .unpublished,
    inner: Observer = .none,
    settled: bool = false,
    /// The capability promise this vow was passed outbound as (ADR-0068).
    /// The fire stages the settlement on it before anything else sees the
    /// resolution, and the promise clears the watch when it is done.
    watcher: ?capability.PromiseId = null,
    /// The application released its handle while a promise still watched
    /// the vow. The row lives on for the fire, or for the drain of the
    /// completion the fire queued, and retires itself there.
    handle_released: bool = false,
    /// The row holds the action's retain on every capability its held
    /// completion names, because the drive that drained it had no embedder
    /// to hand them to. The retire releases them.
    held_retains: bool = false,
    /// The drained completion, kept with the row until release: what the
    /// vow passes as once it settled (ADR-0068), and what a Zig `settle`
    /// reads. `.none` while the completion is still queued for the drain,
    /// and for a local row the application holds no handle to.
    completion: Completion = .none,
    /// The row's places on its sessions' lists (`session_rows.zig`).
    links: session_rows.Links = .{},

    /// Custody and reply destination share one discriminant. Only a forwarded
    /// wire call belongs to both a producer session and an answer session.
    pub const Role = union(enum) {
        session: engine.PeerHandle,
        wire_forward: struct { producer: engine.PeerHandle, source: engine.PeerHandle },
        /// A sessionless reservation before its producer or resolver commits.
        unassigned,
        /// A settled local public handle retains no producer or wire answer.
        /// It keeps its drained completion until its release.
        public_local,
        /// Strong producer custody. Its observer is weak, so cancellation
        /// detaches only the result buffer, not this row or an input already
        /// on an actor's queue. A delivery still waiting on a promise is
        /// withdrawn.
        owning: *@import("../host/local_delivery.zig").Producer,
        /// A resolver row owing a deferred answer to a local listener.
        local_resolver: SessionResolver,
        /// A resolver row owing a deferred answer to the partner.
        wire_resolver: SessionResolver,
        owning_resolver: struct { producer: *@import("../host/local_delivery.zig").Producer, resolver: u64 },

        pub const SessionResolver = struct { peer: engine.PeerHandle, resolver: u64 };

        pub fn resolverPeer(self: Role) ?engine.PeerHandle {
            return switch (self) {
                .local_resolver, .wire_resolver => |target| target.peer,
                else => null,
            };
        }
    };

    /// Settlement projection applied before dispatch. A fetch enrolls its
    /// fulfilled far capability under a node-unique route.
    pub const Kind = enum { plain, fetch };

    pub fn peer(self: *const VowRow) ?engine.PeerHandle {
        return switch (self.role) {
            .session => |peer_handle| peer_handle,
            .wire_forward => |forward| forward.producer,
            else => null,
        };
    }

    /// Whether the application holds this row's id as a vow handle. A
    /// resolver row and a reservation are the Host's own, and their ids
    /// name nothing an application verb may act on.
    pub fn public(self: *const VowRow) bool {
        return switch (self.role) {
            .session, .wire_forward, .public_local => true,
            .owning => |producer| producer.destination == .public,
            .unassigned, .local_resolver, .wire_resolver, .owning_resolver => false,
        };
    }

    /// The retire listener installed at mint.
    pub fn fire(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const row: *VowRow = @ptrCast(@alignCast(ctx.?));
        settleRow(row.host, row, resolution);
    }
};

/// Who hears a row's resolution in process, in place of a queued completion.
pub const Observer = union(enum) {
    none,
    /// Hears the resolution alone.
    listener: actors.Listener,
    /// Reads the answer against the session it arrived on, which the row
    /// owns and hands over at the fire.
    homed: Homed,

    pub const Homed = struct {
        ctx: *anyopaque,
        /// `home` is null when the row has no session at the fire.
        func: *const fn (ctx: *anyopaque, home: ?engine.PeerHandle, resolution: actors.Resolution) void,
    };

    pub fn fire(self: Observer, home: ?engine.PeerHandle, resolution: actors.Resolution) void {
        switch (self) {
            .none => {},
            .listener => |listener| listener.func(listener.ctx, resolution),
            .homed => |observer| observer.func(observer.ctx, home, resolution),
        }
    }

    /// What installed this observer, by which a cancel proves custody.
    pub fn context(self: Observer) ?*anyopaque {
        return switch (self) {
            .none => null,
            .listener => |listener| listener.ctx,
            .homed => |observer| observer.ctx,
        };
    }
};

comptime {
    if (@sizeOf(VowRow) > VowRow.size_budget_bytes) @compileError(std.fmt.comptimePrint(
        "driver_core.VowRow is {d} bytes, over its per-row budget of {d} bytes.",
        .{ @sizeOf(VowRow), VowRow.size_budget_bytes },
    ));
}

/// A drained completion a public vow row keeps. Its storage is the action's,
/// moved rather than copied, and the row frees it when it retires.
pub const Completion = union(enum) {
    none,
    fulfilled: struct { value: value_mod.Value, storage: std.heap.ArenaAllocator.State },
    failed: struct { failure: host_action.VowFailure, message: host_action.RetainedFailureMessage, cause: engine.BreakCause },
};

/// Custody of an answer, independent of whether Session puts it on the wire.
pub const AnswerRelease = enum {
    none,
    owned,
    shared,
};

/// How explicit release cancels a producer that has not settled yet. Fallible
/// ownership is restricted to rows without an answer release, so retry cannot
/// follow an already-committed wire effect.
pub const PendingCancel = union(enum) {
    unpublished,
    /// Exact installed callback, whose code image may differ from the
    /// archive through which the embedder later releases this row.
    row_listener: actors.Listener,
    infallible: Infallible,
    /// A producer holds one shared answer through pending observation and
    /// settled public handles. The callback retires one member on either edge.
    shared_answer: Infallible,
    fallible_no_answer: Fallible,

    pub const Infallible = struct {
        owner: u64,
        func: *const fn (*Host, vow_id: u64, owner: u64) void,
    };

    /// Vow settlement's fallible half.
    pub const Fallible = struct {
        owner: u64,
        func: *const fn (*Host, vow_id: u64, owner: u64) CancelError!void,
        terminal_func: *const fn (*Host, vow_id: u64, owner: u64) void,
    };

    comptime {
        std.debug.assert(@sizeOf(actors.Listener) <= @sizeOf(Fallible));
    }

    /// A queued producer cancels by releasing the capabilities it retained, so
    /// its set is `releaseCapabilityNested`'s. That function's inferred set cannot be
    /// named here without a dependency loop through this type, so it is
    /// spelled from its steps. An implementor that raises anything else fails
    /// to compile.
    pub const CancelError = error{ UnknownCapability, ReleaseExceedsRetains } ||
        foundation.error_sets.Of(capability.Registry.release) ||
        foundation.error_sets.Of(host_admission.checkOwnedSession) ||
        foundation.error_sets.Of(engine.Peer.sendBorrowed);
};

/// Host-core settlement accounting shared with resolver-pair ownership.
pub fn markRowSettled(self: *Host, row: *VowRow) void {
    std.debug.assert(!row.settled);
    std.debug.assert(self.pending_vow_count != 0);
    row.settled = true;
    self.pending_vow_count -= 1;
}

/// Host-core row retirement seam, the inverse of `publishRow`. Only a settled
/// row retires, so a retired row never strands the pending count that close
/// waits on.
pub fn retireRow(self: *Host, row: *VowRow) void {
    std.debug.assert(row.settled);
    completion.freeHeld(self, row, .live);
    const removed = self.vows.fetchRemove(row.id) orelse unreachable;
    std.debug.assert(removed.value == row);
    session_rows.retire(row);
    if (row.role == .wire_forward) {
        const source = self.sessionForPeer(row.role.wire_forward.source) orelse unreachable;
        self.finishSessionOperation(source);
    }
    self.allocator.destroy(row);
}

/// A public local row whose handle the application released under a
/// watching promise leaves once it has both settled and published. A failed
/// turn publishes before its vow settles, and a running one settles before
/// its commit publishes, so each side asks here.
pub fn retireReleasedLocal(self: *Host, row: *VowRow, published: bool) void {
    if (row.handle_released and row.settled and published) retireRow(self, row);
}

/// Claim the exact answer this Host row owns, whether a wire question or a
/// local listen record. Stateless serving must leave both to their owner.
pub fn claimOwnedAnswer(row: *const VowRow, session: *HostSession) bool {
    if (row.answer_release != .owned) return true;
    const answer = switch (row.vow) {
        .far => |value| value,
        .local => unreachable,
    };
    const state = &session.served.port.peer.session_state;
    if (state.outboundAnswerReleaseClaimed(answer)) return true;
    return state.claimOutboundAnswerRelease(answer);
}

/// Host custody determines who releases. The Session determines whether the
/// release crosses the wire. Staged sends retain their question identity.
pub fn ownsWireAnswer(row: *const VowRow, session: *HostSession) bool {
    if (row.answer_release != .owned) return false;
    return switch (row.vow) {
        .far => |answer| session.served.port.peer.isWireAnswer(answer),
        .local => false,
    };
}

/// Settle a vow by id. A row already retired with its session has no recipient.
/// Host-core internal. Exposed only because sibling modules share the owner.
pub fn fireVow(self: *Host, vow_id: u64, resolution: actors.Resolution) void {
    const row = self.vows.get(vow_id) orelse return;
    settleRow(self, row, resolution);
}

/// Cancel observer-owned release capacity before retiring a row.
pub fn cancelObserverRelease(row: *VowRow, session: *HostSession) void {
    const reservation = row.observer_release orelse return;
    session.served.port.peer.cancelPendingReservation(reservation);
    row.observer_release = null;
}

/// Retire the answer position a private or explicitly released row owns. A
/// staged send that failed before the Session installed its question owns no
/// position, whether or not its vow has heard of the failure yet.
pub fn retireAnswerInSession(row: *const VowRow, session: *HostSession) void {
    if (row.answer_release == .none or row.answer_release == .shared) return;
    const answer = switch (row.vow) {
        .far => |value| value,
        .local => unreachable,
    };
    const state = &session.served.port.peer.session_state;
    if (!state.hasLiveOutboundAnswer(answer)) return;
    state.releaseOutboundAnswer(answer.position) catch unreachable;
}

/// The row's single terminal transition. An in-process listener consumes the
/// row. An embedder row remains addressable until explicit release and queues
/// its completion instead.
pub fn settleRow(self: *Host, row: *VowRow, resolution: actors.Resolution) void {
    std.debug.assert(!row.settled);
    const inner = row.inner;
    const kind = row.kind;
    if (row.role == .owning) {
        const source = row.role.owning;
        const public = source.destination == .public;
        if (public) row.role = .public_local;
        source.settle(resolution);
        markRowSettled(self, row);
        if (public) {
            retireReleasedLocal(self, row, source.destination.public.result == .published);
        } else {
            retireRow(self, row);
        }
        source.release();
        return;
    }
    const maybe_peer = row.peer();
    const id = row.id;
    if (maybe_peer) |peer_handle| {
        if (self.sessions.get(peer_handle)) |session| {
            // Inline capability projection may publish the answer after this
            // Host row. A missing answer now means that send failed or the
            // session retired, so no wire release remains.
            if (!claimOwnedAnswer(row, session)) {
                cancelObserverRelease(row, session);
                row.answer_release = .none;
            }
            self.finishSessionOperation(session);
        }
    }
    // Resolver settlement is the holder's own act and never queues an
    // embedder completion. Resolver verbs normally retire before Vat fire;
    // this arm keeps the callback defensive.
    const peer_handle = maybe_peer orelse {
        markRowSettled(self, row);
        retireRow(self, row);
        inner.fire(null, resolution);
        return;
    };
    const routed = if (kind == .fetch) enrollFetched(self, peer_handle, resolution) else resolution;
    if (row.watcher) |watcher| {
        const session = self.sessions.get(peer_handle) orelse unreachable;
        capability_promise.stageVowSettlement(self, watcher, session, routed);
    }
    if (row.handle_released) {
        const session = self.sessions.get(peer_handle) orelse unreachable;
        settleObservedAnswer(self, row, session);
        markRowSettled(self, row);
        retireRow(self, row);
        return;
    }
    if (inner != .none) {
        const session = self.sessions.get(peer_handle) orelse unreachable;
        settleObservedAnswer(self, row, session);
        markRowSettled(self, row);
        retireRow(self, row);
        inner.fire(peer_handle, routed);
        return;
    }
    markRowSettled(self, row);
    completion.queueVowCompletion(self, peer_handle, id, routed);
}

pub fn settleObservedAnswer(self: *Host, row: *VowRow, session: *HostSession) void {
    switch (row.answer_release) {
        .none => {},
        .shared => {
            const owned = row.pending_cancel.shared_answer;
            owned.func(self, row.id, owned.owner);
        },
        .owned => {
            const answer = switch (row.vow) {
                .far => |value| value,
                .local => unreachable,
            };
            const peer = session.served.port.peer;
            if (!peer.isWireAnswer(answer)) {
                cancelObserverRelease(row, session);
                retireAnswerInSession(row, session);
                return;
            }
            const reservation = row.observer_release orelse unreachable;
            if (session.wireLive()) {
                session.served.port.peer.publishAnswerRelease(reservation, answer);
                host_pump.markDirty(self, session.peer_handle);
            } else {
                session.served.port.peer.cancelPendingReservation(reservation);
            }
            row.observer_release = null;
        },
    }
}

/// The bootstrap fetch owns operation context. Origin and reason remain those
/// of the producer, including partner-written refusals and local route failures.
pub fn fetchOutcome(resolution: actors.Resolution) actors.Resolution {
    var outcome = resolution;
    if (outcome == .broken) outcome.broken.cause = outcome.broken.cause.withFetch();
    return outcome;
}

/// Enroll a fetched far capability before dispatch so an immediate re-gift
/// routes to its exporter. Already-routed references pass through unchanged.
/// An unenrollable capability breaks rather than surfacing half-routable.
fn enrollFetched(self: *Host, peer_handle: engine.PeerHandle, resolution: actors.Resolution) actors.Resolution {
    if (resolution == .fulfilled and resolution.fulfilled == .reference and
        resolution.fulfilled.reference == .routed) return resolution;
    if (resolution == .fulfilled) if (asFarRef(resolution.fulfilled)) |far| {
        const route = self.node.enrollForeign(peer_handle, far) catch |err| {
            return .{ .broken = .{ .detail = @errorName(err), .cause = (engine.BreakCause{}).withFetch() } };
        };
        return .{ .fulfilled = .{ .reference = route } };
    };
    return fetchOutcome(resolution);
}
