//! Host encode/action pump: dirty-session encode work, node-action execution,
//! and terminal session retirement. Free functions take `*Host` so `host.zig`
//! stays the type home.

const std = @import("std");

const foundation = @import("foundation");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const host_close = @import("close.zig");
const host_admission = @import("admission.zig");
const pump_schedule = @import("pump/schedule.zig");
const pending_dial_identity = @import("../pending_dial_identity.zig");
const capability_promise = @import("../capability_promise.zig");
const handoff = @import("../handoff.zig");
const host_sessions = @import("../sessions.zig");
const enliven_parking = @import("../enliven/parking.zig");
const pump_condemn = @import("pump/condemn.zig");
const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

pub const markDirty = pump_schedule.markDirty;
pub const scheduleDeferredSessionWork = pump_schedule.scheduleDeferredSessionWork;
pub const scheduleFeedResume = pump_schedule.scheduleFeedResume;
pub const hasInternalWork = pump_schedule.hasInternalWork;
pub const removeDirtySession = pump_schedule.removeDirtySession;
pub const flushHeldReleases = pump_schedule.flushHeldReleases;
pub const removeHeldReleases = pump_schedule.removeHeldReleases;
pub const removeFreshSessionActions = pump_schedule.removeFreshSessionActions;
pub const queueHostAction = pump_schedule.queueHostAction;
pub const CondemnError = pump_condemn.CondemnError;
pub const condemn = pump_condemn.condemn;
pub const condemnAndClose = pump_condemn.condemnAndClose;
pub const condemnDeferred = pump_condemn.condemnDeferred;
pub const endSession = pump_condemn.endSession;
pub const peerFailed = pump_condemn.peerFailed;
const retireQuietly = pump_condemn.retireQuietly;
pub const UniqueSessionActionTag = pump_schedule.UniqueSessionActionTag;
const queueUniqueSessionAction = pump_schedule.queueUniqueSessionAction;

/// The tail of every top-level verb: run the releases callbacks queued, then
/// encode and pump until quiescent, and repeat while a callback in that pump
/// queued another release. A nested verb returns immediately. A Host callback
/// or Zig Vat execution owns that boundary. The next top-level Host tail picks
/// up queued effects.
pub fn finishVerb(self: *Host) !void {
    if (self.withinCallback()) return;
    while (true) {
        host_admission.runDeferredReleases(self);
        try pumpVerb(self);
        if (self.deferred_releases == null) break;
    }
    capability_promise.checkLinks(self);
    @import("../vows/session_rows.zig").checkLists(self);
}

/// The tail of a verb whose effect already committed, so a failure is no
/// retry. Work that meets pressure stays where it waits and the next drain
/// runs it: a session's drive requeues it in the dirty FIFO, whose capacity
/// each shell reserved at mint, and a Node action or a local turn stays at the
/// head of its queue. A session's failed drive, and any cleanup failure of
/// its ending, stays on that session inside the drain. What still returns
/// outside the retry set is a refusal of the shared Vat or a Node action's
/// failure (`drainWork`). No one session owns those, so every session closes
/// with `reason`.
pub fn finishCommittedVerb(self: *Host, reason: []const u8) void {
    pumpCommitted(self) catch host_sessions.condemnRemainingSessions(self, reason);
}

/// `finishVerb` for a caller whose own effect already committed. Memory or
/// outbound pressure the pump met belongs to work that stayed where it waits
/// (a dirty row, a parked action, a queue head), and the next drain runs it,
/// so it is no failure of this caller. What returns is outside the retry set.
pub fn pumpCommitted(self: *Host) !void {
    finishVerb(self) catch |err| {
        // tolerant: the work that met pressure stayed queued.
        if (!retriesLater(err)) return err;
    };
}

fn pumpVerb(self: *Host) !void {
    const hold = self.callback_latch.hold();
    defer hold.release();
    if (self.lifecyclePhase() == .terminating) {
        // Establish the terminal verdict before driving work, so queued
        // application turns are cancelled with their ingress instead of being
        // mistaken for finish work. Keep driving on later calls as well: a
        // finite Host quantum may leave terminal work for another slice.
        _ = host_close.advanceCloseLifecycle(self);
        try drainWork(self);
        _ = host_close.advanceCloseLifecycle(self);
        return;
    }
    try drainWork(self);
    if (host_close.advanceCloseLifecycle(self)) {
        // Advance work the close transition queued on other owners.
        // The terminal frames are already encoded.
        try drainWork(self);
        _ = host_close.advanceCloseLifecycle(self);
    }
}

/// Alternate the two work queues to quiescence: encode every dirty session
/// (queueing its flush action), then execute every node serve-step action.
/// Either side can feed the other (a settle listener's nested send dirties a
/// session, an encoded withdraw queues a claim's actions), so the loop runs
/// until neither moves.
///
/// Attribution under a `local_turn_budget`: a budget breach here belongs to the
/// session whose vat amplified, never to the verb that fed the pump, because
/// the fed session's work may have flooded a *sibling*. The verb that ran this
/// pump succeeds. A budget breach inside the fed session's own dispatch
/// (`feed`'s latched `feedBorrowedCommitted`) never reaches here: it keeps
/// `failDispatch` semantics and fails that feed.
///
/// The drain condemns a session with the abort kind shown and queues a
/// `close` action for the embedder: a cancelling session
/// (`normal_shutdown`), a finishing one with no work left
/// (`graceful_shutdown`), one whose taken event met memory pressure
/// (`resource_exhausted`), and one past its local turn budget, with that cause
/// recorded (`resource_exhausted`). Any other drive failure outside the retry
/// set, except a refusal of the shared Vat, ends its session with its cause
/// (`endSession`). An ending whose cleanup fails records that failure on
/// its session, and the drain continues.
///
/// What returns: a session drive's `OutOfMemory` or `OutboundBackpressure`
/// and a parked enliven's `OutOfMemory` (`enliven_parking.advance`), each of
/// which leaves the session dirty, and a refusal of the shared Vat
/// (`VatReleased`, `ReenteredAdmission`) from a session's drive or a local
/// turn. A local turn's `OutOfMemory`, a Node action's failure, and the resume
/// reservation refusing `OutOfMemory` (`queueResumeAction`) when the quantum
/// ends on Host work return too.
fn drainWork(self: *Host) !void {
    var remaining = self.opts.host_work_quantum;
    work: while (remaining != 0) {
        var lanes_checked: u3 = 0;
        while (lanes_checked < 4) : (lanes_checked += 1) {
            const lane = self.next_work_lane;
            self.next_work_lane = lane.next();
            switch (lane) {
                .session => if (pump_schedule.takeDirty(self)) |peer_handle| {
                    remaining -= 1;
                    const session = self.sessions.get(peer_handle) orelse continue :work;
                    if (session.lifecyclePhase() == .cancel_pending) {
                        pump_condemn.finishCancellation(self, session);
                        continue :work;
                    }
                    // An ending session already queued its terminal actions.
                    // Never advance an ingress or encode turn on its Peer again.
                    if (session.isTerminating()) continue :work;
                    if (session.outboundPressured()) try session.awaitPressureCleared() else session.pressureCleared();
                    const progress = session.served.driveFedBudgeted(&self.vat) catch |err| switch (err) {
                        error.EventServeOutOfMemory => {
                            // The event was already removed from Peer.events before
                            // serveEvent failed; retrying would silently lose it.
                            // Condemn instead of replaying a partially applied event.
                            condemnAndClose(self, session, .resource_exhausted, "event serve failed under memory pressure");
                            continue :work;
                        },
                        error.OutOfMemory => {
                            // No event was consumed at this boundary, or the failure
                            // occurred during resumable local driving/encoding.
                            markDirty(self, peer_handle);
                            return error.OutOfMemory;
                        },
                        error.OutboundBackpressure => {
                            markDirty(self, peer_handle);
                            return error.OutboundBackpressure;
                        },
                        error.LocalTurnLimitExceeded => {
                            // Latch the cause so the embedder's CLOSE carries why.
                            session.served.port.peer.recordFailure(err);
                            condemnAndClose(self, session, .resource_exhausted, "local turn budget exceeded");
                            continue :work;
                        },
                        // The shared Vat refused admission, which no one
                        // session owns.
                        error.VatReleased, error.ReenteredAdmission => return err,
                        // The event or turn being served was already taken, so
                        // nothing can replay it, and the session ends whoever
                        // owns the cause. The Vat's ingress admission refusing
                        // `ResourceExhausted` lands here too, though that
                        // pressure can clear.
                        else => {
                            endSession(self, session, err);
                            continue :work;
                        },
                    };
                    if (session.served.port.peer.holdsAnswerReleases()) pump_schedule.holdReleases(self, session);
                    if (progress == .more_pending) {
                        // The Host quantum is only a scheduler slice. Per-session
                        // amplification has its own resumable counter in `Served` and
                        // reports `LocalTurnLimitExceeded` above.
                        markDirty(self, peer_handle);
                        queueUniqueSessionAction(self, .flush, peer_handle);
                    }
                    // `.held` schedules nothing: the session is marked again
                    // when a taken frame makes room (`HostSession.takeOutbound`)
                    // or its charge falls under the budget (`Served.holdsEvents`).
                    if (progress == .drained and session.flow.enliven == .ready)
                        try enliven_parking.advance(self, session);
                    if (progress == .drained and session.lifecyclePhase() == .finishing and
                        session.flow.enliven == .idle and
                        session.pendingOperations() == 0 and
                        !self.parked_node_actions.contains(peer_handle))
                    {
                        // A queued Node action may be one this session owes,
                        // returned from its parked row. The finish waits for
                        // the queue to empty and looks again.
                        if (self.node.hasAction()) {
                            scheduleDeferredSessionWork(self, peer_handle);
                            continue :work;
                        }
                        condemnAndClose(self, session, .graceful_shutdown, "session closing");
                        continue :work;
                    }
                    if (session.served.hasOutbound()) queueUniqueSessionAction(self, .flush, peer_handle);
                    continue :work;
                },
                .local => if (self.vat.local_ingress.pending_turns != 0) {
                    remaining -= 1;
                    if (!self.lifecyclePhase().serving()) {
                        @import("local_delivery.zig").cancel(self);
                    } else {
                        _ = try self.vat.driveIngressBudgeted(.local, 1);
                    }
                    continue :work;
                },
                .node => if (try drainNodeAction(self)) {
                    remaining -= 1;
                    continue :work;
                },
                .handoff => if (drainHandoffChange(self)) {
                    remaining -= 1;
                    continue :work;
                },
            }
        }
        return;
    }
    // The quantum is a yield point. Preserve liveness even when the exhausted
    // work was entirely Node-owned and therefore produced neither a session
    // flush nor an embedder effect.
    if (hasInternalWork(self)) try pump_schedule.queueResumeAction(self);
}

/// What executing one Node action concluded. A settle or break that could not
/// reach its recipient because that session's outbound is full is not done
/// and not failed: it parks on that recipient until its bytes move.
pub const ActionOutcome = union(enum) {
    done,
    parked_on: engine.PeerHandle,
    /// A settle met a full local actor queue (`Parked.Delivery`). The
    /// action keeps the head of its queue and the drain goes on, so the local
    /// lane runs a turn before the action is tried again.
    local_queue_full,
};

/// Whether a refusal clears with time: memory pressure, or a recipient's
/// outbound pressure. A later pump or drain retries the work, so the caller
/// keeps it where it waits. Every other refusal names state only the partner
/// or the application changes.
pub fn retriesLater(err: anyerror) bool {
    inline for (@typeInfo(RetryError).error_set.error_names.?) |member| {
        if (err == @field(RetryError, member)) return true;
    }
    return false;
}

/// The refusals `retriesLater` names, for a caller that returns only those.
pub const RetryError = error{ OutOfMemory, OutboundBackpressure };

fn drainNodeAction(self: *Host) !bool {
    if (!self.node.hasAction()) return false;
    // Reserve the largest Host-side consequence, then execute through the
    // Node's peek/commit seam. A fulfilled settle may still need a fallible
    // Vat clone; if it fails, the action remains at the queue head.
    try self.reserveActions(1);
    const action = self.node.peekAction().?;
    switch (try execNodeAction(self, action)) {
        .done => try self.node.consumePeekedAction(),
        .parked_on => |recipient| try parkNodeAction(self, recipient),
        .local_queue_full => {},
    }
    return true;
}

/// Move the peeked Node action off the shared queue into `recipient`'s parked
/// row (ADR-0017): the recipient's outbound pressure is that partner's flow
/// control, and the queue behind it belongs to other sessions. It returns
/// when the pump finds the recipient under its waterline
/// (`HostSession.pressureCleared`). Every fallible
/// step precedes the take, including the queue seat the action returns to, so
/// a refusal here leaves the action at the queue head and this pass ends on
/// the pressure as before, while the return never allocates.
fn parkNodeAction(self: *Host, recipient: engine.PeerHandle) !void {
    // A saturated recipient reports the charge that falls with no frame.
    if (self.sessions.get(recipient)) |session| try session.served.port.peer.latchOutboundRelief();
    const gop = try self.parked_node_actions.getOrPut(self.allocator, recipient);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    errdefer if (!gop.found_existing) {
        gop.value_ptr.deinit(self.allocator);
        std.debug.assert(self.parked_node_actions.remove(recipient));
    };
    try gop.value_ptr.ensureUnusedCapacity(self.allocator, 1);
    gop.value_ptr.appendAssumeCapacity(try self.node.parkPeekedAction());
}

/// Return `recipient`'s parked Node actions to the queue, in the order they
/// parked, on the seats their parking reserved. Called when the pump finds
/// the recipient under its waterline and when the recipient's session ends or
/// is released: a parked deferred settle also owes projections to other
/// sessions, and an action bound only for the released recipient finds no
/// session and is consumed.
pub fn requeueParkedNodeActions(self: *Host, recipient: engine.PeerHandle) void {
    var row = (self.parked_node_actions.fetchRemove(recipient) orelse return).value;
    for (row.items) |action| self.node.pushParked(action);
    row.deinit(self.allocator);
}

/// Free every parked row at Host teardown, when nothing will run again.
pub fn deinitParkedNodeActions(self: *Host) void {
    var rows = self.parked_node_actions.valueIterator();
    while (rows.next()) |row| {
        for (row.items) |action| self.node.freeParked(action);
        row.deinit(self.allocator);
    }
    self.parked_node_actions.deinit(self.allocator);
}

fn drainHandoffChange(self: *Host) bool {
    const dependency = self.node.nextHandoffChange() orelse return false;
    var waiters = self.node.handoffWaiters(dependency);
    while (waiters.next()) |receiver| {
        const session = self.sessions.get(receiver) orelse continue;
        if (session.isTerminating()) continue;
        session.served.port.peer.noteHandoffChange(dependency);
        markDirty(self, receiver);
    }
    self.node.consumeHandoffChange(dependency);
    return true;
}

/// The non-blocking executor of node serve-step actions: settles and fails fire
/// the recipient vat's listener directly (`Vat.settleFar`). Dials and gift-id
/// draws are host effects, queued for the embedder. Flushes mark the session
/// dirty so the encode loop drives it.
fn execNodeAction(self: *Host, action: engine.Node.Action) !ActionOutcome {
    switch (action) {
        .dial => |d| {
            // Attempt-only action: pending row owns URI + parsed parts.
            // Unparseable gives never reach a dial action (acceptGive fails
            // them). Pre-flight reuses an already-open Host session the Node
            // identity cache may have missed (earlier app dial, accepted
            // inbound hello). ADR-0007 session-pair uniqueness would refuse a
            // duplicate dial and break the redeem.
            const view = self.node.pendingDial(d.pending, d.route_index) orelse return .done;
            const locator = view.locator;
            // The index answers for a proved name. A route whose session
            // proved nothing yet is asked next, and
            // `selectedSessionSatisfies` holds either to the demand.
            const indexed = if (view.demanded_partner) |name| self.authenticatedSessionFor(name) else null;
            const existing = indexed orelse
                self.liveSessionForDial(locator.transport, locator.designator) catch |err| {
                if (retriesLater(err)) return err;
                if (!self.node.beginDialEffect(d.pending, d.route_index)) return .done;
                return endDialRoute(self, d.pending, d.route_index, err);
            };
            if (existing) |session| {
                if (session.lifecyclePhase() == .active and session.sessionOpen() and
                    pending_dial_identity.selectedSessionSatisfies(self, d.pending, d.route_index, session))
                {
                    if (!self.node.beginDialEffect(d.pending, d.route_index)) return .done;
                    const adopted = self.completeSelectedExporter(
                        d.pending,
                        d.route_index,
                        session,
                    ) catch |err| {
                        if (!retriesLater(err)) return endDialRoute(self, d.pending, d.route_index, err);
                        self.node.rollbackDialEffect(d.pending, d.route_index);
                        return err;
                    };
                    if (!adopted)
                        self.node.rollbackDialEffect(d.pending, d.route_index);
                    return .done;
                }
            }
            try pump_schedule.queueHostAction(self, .{ .dial = .{
                .ticket = d.pending,
                .route_index = d.route_index,
            } });
        },
        .cancel_dial => |d| try pump_schedule.queueHostAction(self, .{ .cancel_dial = .{
            .ticket = d.pending,
            .route_index = d.route_index,
        } }),
        .flush => |peer_handle| markDirty(self, peer_handle),
        .settle => |s| {
            switch (s.dest) {
                .answer => |answer| {
                    const session = self.sessions.get(answer.recipient_peer) orelse {
                        capability_promise.discardRoute(self, s.route_id);
                        return .done;
                    };
                    const taken = try session.served.port.settleFar(
                        &self.vat,
                        answer.answer,
                        .{ .fulfilled = .{ .reference = .{ .routed = .{ .id = s.route_id, .kind = s.kind } } } },
                    );
                    // A vow released before its gift arrived has no listener.
                    if (!taken) capability_promise.discardRoute(self, s.route_id);
                    markDirty(self, answer.recipient_peer);
                },
                .deferred => |deferred| return capability_promise.fulfill(
                    self,
                    @fromBackingInt(@intCast(deferred.id)),
                    s.route_id,
                ),
            }
        },
        .fail => |f| {
            switch (f.dest) {
                .answer => |answer| {
                    const session = self.sessions.get(answer.recipient_peer) orelse return .done;
                    _ = try session.served.port.settleFar(&self.vat, answer.answer, .{ .broken = .{ .detail = f.reason.text, .cause = f.reason.cause } });
                    markDirty(self, answer.recipient_peer);
                },
                .served_answer => |answer| {
                    var buffer: [engine.Broken.diagnostic_capacity]u8 = undefined;
                    const reason: engine.Broken = .{ .detail = f.reason.text, .cause = f.reason.cause };
                    const session = self.sessions.get(answer.recipient_peer) orelse return .done;
                    // An ending session hears nothing more, and the pump no
                    // longer visits it to return a parked row.
                    if (!session.wireLive()) return .done;
                    session.served.port.peer.sendAnswerTargetResolutionCopying(
                        answer.answer,
                        .{ .@"break" = .{ .message = reason.render(&buffer) } },
                    ) catch |err| {
                        if (err == error.OutboundBackpressure) return .{ .parked_on = answer.recipient_peer };
                        if (retriesLater(err)) return err;
                        // A question whose session closed or that no longer
                        // holds the answer has nobody left to tell.
                        if (engine.Peer.answerTargetGone(err)) return .done;
                        // The partner still waits and can never hear the
                        // break, so its session ends with the cause.
                        endSession(self, session, err);
                        return .done;
                    };
                    markDirty(self, answer.recipient_peer);
                },
                .deferred => |deferred| return capability_promise.breakPromise(
                    self,
                    @fromBackingInt(@intCast(deferred.id)),
                    .{ .detail = f.reason.text, .cause = f.reason.cause },
                ),
            }
        },
        .retire_exporter => |peer_handle| {
            if (!self.node.claimExporterRetirement(peer_handle)) return .done;
            const session = self.sessions.get(peer_handle) orelse return .done;
            // The retirement commits before its ingress cancel, and a cancel
            // refusal is never pressure. The session keeps the cause, and its
            // release cancels the ingress again.
            retireRedeemOnlyExporter(self, session) catch |err| switch (err) {
                error.VatReleased, error.ReenteredAdmission, error.UnknownIngress, error.IngressBusy => session.served.port.peer.recordFailure(err),
            };
        },
        .need_gift_id => |n| if (self.node.hasPendingGift(n.ticket))
            try pump_schedule.queueHostAction(self, .{ .need_gift_id = .{ .ticket = n.ticket } }),
        .release_capability => |raw| {
            const ref = self.capabilities.refForRaw(raw) orelse return .done;
            self.releaseCapabilityTerminalNested(ref);
        },
        .promise_settled => |id| return capability_promise.finishSettlement(self, @fromBackingInt(@intCast(id))),
    }
    return .done;
}

/// Fail a taken dial route whose action met a refusal no later pass clears,
/// as an executor's report would, with the refusal's name. The dial's waiters
/// hear it once its last route fails. A refused report commits nothing, so the
/// route returns untaken and the action stays for a later pass.
fn endDialRoute(self: *Host, ticket: engine.Node.PendingId, route_index: usize, err: anyerror) !ActionOutcome {
    handoff.dialFailedNested(self, ticket, route_index, foundation.break_cause.routeFailureOf(err), @errorName(err), err) catch |report_err| {
        self.node.rollbackDialEffect(ticket, route_index);
        return report_err;
    };
    return .done;
}

/// The one dispatch-failure arm under every feed verb: the peer has
/// already projected a typed op:abort, so the session's admission-reserved
/// flush notification is queued for the embedder and the dispatch error
/// passes through.
pub fn failDispatch(self: *Host, peer_handle: engine.PeerHandle, err: anytype) @TypeOf(err) {
    queueUniqueSessionAction(self, .flush, peer_handle);
    return err;
}

pub const testing = pump_schedule.testing;

/// Whole-frame inbound spine: latch, body, fail projection, finishDispatch.
pub fn dispatchUnderLatch(self: *Host, session: *HostSession, body: anytype) !void {
    try self.refuseReentry();
    try self.checkSession(session);
    {
        const hold = self.callback_latch.hold();
        defer {
            if (session.sessionOpen() or session.sessionClosed()) self.finishSessionOpen(session);
            hold.release();
        }
        body.call() catch |err| if (!condemnedByDispatch(session, err)) {
            if (session.sessionClosed()) {
                if (session.served.partnerAbort() != null) {
                    // A partner abort is the successful terminal outcome of
                    // this feed. Keep unwinding through `finishDispatch` so
                    // the queued close reaches the embedder.
                    try retirePartnerAbortedSession(self, session);
                } else {
                    self.unindexSession(session);
                    return failDispatch(self, session.peer_handle, err);
                }
            } else {
                return failDispatch(self, session.peer_handle, err);
            }
        };
        if (session.sessionClosed()) {
            if (session.served.partnerAbort() != null)
                try retirePartnerAbortedSession(self, session)
            else
                self.unindexSession(session);
        }
    }
    finishDispatch(self, session) catch |err| {
        // tolerant: `body` has committed its frame/event. Both pressure
        // failures leave the exact dirty row and its wake parked, so they are
        // continuation state, not a reason to replay the caller's input.
        if (retriesLater(err)) return;
        // A session's failed drive ends that session in the drain. A refusal
        // of the shared Vat or a Node action's failure still reaches the
        // caller (`drainWork`).
        return err;
    };
}

/// Condemnation can arise while the fed input is dispatched (crossed hellos, a
/// superseded duplicate), and it has already cancelled the Port ingress, so the
/// post-batch drive meets an absent ingress. That is the dispatch's successful
/// terminal outcome on every ingress verb, not a failure of the fed peer.
fn condemnedByDispatch(session: *const HostSession, err: anyerror) bool {
    return err == error.UnknownIngress and session.isTerminating();
}

/// A partner abort is a complete remote verdict, not merely a closed session
/// bit. Retire every Host-owned consequence while the dispatch latch is still
/// held, then tell the embedder to close the transport without echoing an
/// abort. Notification capacity was reserved when the shell was minted.
fn retirePartnerAbortedSession(self: *Host, session: *HostSession) !void {
    return retireQuietly(self, session, session.served.closeReason("partner aborted session"));
}

/// Retire a session the Host opened only to redeem a handoff that failed. This
/// is ownership cleanup, not a partner protocol violation, so it closes the
/// transport without manufacturing an `op:abort`.
fn retireRedeemOnlyExporter(self: *Host, session: *HostSession) !void {
    return retireQuietly(self, session, "handoff redemption failed");
}

/// Retire a session after its adapter reports that the transport is gone. The
/// adapter owns that physical fact. The core owns every authority and lifecycle
/// consequence of it.
pub fn retireTransportClosed(self: *Host, session: *HostSession, reason: []const u8) !void {
    return retireQuietly(self, session, reason);
}

/// Retire a session whose sealed channel refused (ADR-0041): a handshake or
/// record that did not verify. There may be no CapTP session at all yet, and
/// after one opens no plaintext byte may follow the failure, so no `op:abort`
/// is manufactured in either case. The embedder is told to close the transport
/// and every later verb refuses `SessionCondemned`. Any ingress cancellation or
/// verb-tail failure is retained on the condemned peer while the channel's own
/// refusal remains the caller-visible cause.
pub fn retireSealedSession(self: *Host, session: *HostSession) void {
    var cleanup_failed = false;
    const hold = self.callback_latch.hold();
    retireQuietly(self, session, "sealed channel refused") catch |err|
        recordRetirementFailure(session.served.port.peer, &cleanup_failed, err);
    hold.release();
    // Under an outer hold this returns at once and the outer tail pumps.
    finishVerb(self) catch |err|
        recordRetirementFailure(session.served.port.peer, &cleanup_failed, err);
}

/// Start one fresh cleanup diagnostic chain for this retirement, then retain
/// later consequences behind it. A peer may carry an older abort before the
/// channel refuses. That unrelated record must not turn this retirement's first
/// cleanup failure into a secondary.
fn recordRetirementFailure(peer: *engine.Peer, failed: *bool, err: anyerror) void {
    if (failed.*) {
        peer.recordSecondaryFailure(err);
    } else {
        peer.recordFailure(err);
        failed.* = true;
    }
}

/// Outbound verb tail: note encode work, then pump to quiescence.
pub fn dirtyThenPump(self: *Host, peer_handle: engine.PeerHandle) !void {
    markDirty(self, peer_handle);
    try finishVerb(self);
}

/// Finish a send after it is queued on `session`, with its vow id published
/// when it has one. From this point no failure is retryable as the original
/// verb, because a retry would deliver the message twice: allocator or
/// outbound pressure leaves the dirty row and its wake parked for the next
/// drain. A session's failed drive ends that session in the drain. What else
/// returns, a refusal of the shared Vat or a Node action's failure
/// (`drainWork`), condemns `session`, so a returned vow settles through
/// ordinary teardown and a tell's caller sees the session close.
pub fn finishCommittedSend(self: *Host, session: *HostSession) void {
    markDirty(self, session.peer_handle);
    finishCommittedWork(self, session);
}

/// The tail of a committed send, fetch, or listen: drive it now, or leave
/// its session dirty for the caller's own drain.
pub fn finishSend(self: *Host, session: *HostSession, drive_now: bool) void {
    if (drive_now)
        finishCommittedSend(self, session)
    else
        markDirty(self, session.peer_handle);
}

/// Finish already-committed Host work that did not itself dirty a session
/// (for example a sturdyref cache hit whose completion is already queued).
pub fn finishCommittedWork(self: *Host, session: *HostSession) void {
    pumpCommitted(self) catch |err| endSession(self, session, err);
}

/// The tail of a dispatch on `session`: mark it dirty and pump. A session's
/// failed drive ends that session in the drain. What returns is the retry set,
/// a refusal of the shared Vat, or a Node action's failure (`drainWork`).
pub fn finishDispatch(self: *Host, session: *HostSession) !void {
    try dirtyThenPump(self, session.peer_handle);
}
