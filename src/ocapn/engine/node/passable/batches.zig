//! Atomic inline-Passable projection batches across Node peers.
//!
//! One inline aggregate owns admission, delayed gift entropy, recursive
//! rewrite, commit or rollback, pressure reservations, and terminal teardown.
//! `passable.zig` owns the carrier vocabulary and `walk.zig` owns the shared
//! tree passes. The batches own the transaction that applies them.

const std = @import("std");
const node_services = @import("../../node_services.zig");

const model = @import("model");
const session_mod = @import("session");
const engine = @import("../../mod.zig");
const actions = @import("../actions.zig");
const node_mod = @import("../../node.zig");
const outbound = @import("../../outbound.zig");
const passable = @import("../passable.zig");
const walk = @import("walk.zig");
const local_custody = @import("local_custody.zig");
const gift_recipe = @import("../handoffs/gifts/recipe.zig");
const gift_tickets = @import("../handoffs/gifts/tickets.zig");
const membership = @import("../peers/membership.zig");
const peer_routes = @import("../peers/routes.zig");
const row_chain = @import("../peers/row_chain.zig");
const proxy_admission = @import("../proxies/admission.zig");

const Node = node_mod.Node;
const Internal = node_mod.Internal;
const PeerHandle = @import("../../peer_handle.zig").PeerHandle;

/// Every mutable fact owned by one Node's delayed Passable transactions.
/// The aggregate is embedded in Node. No runtime object or allocation is
/// introduced by the ownership boundary.
pub const Batches = struct {
    rows: Rows = .empty,
    /// Aggregate staged projection occurrences by recipient. Batches are
    /// already individually queue-capped. This also bounds their metadata.
    occurrences_by_recipient: std.AutoHashMapUnmanaged(PeerHandle, usize) = .empty,
    /// Future terminal action seats held by every live batch.
    action_reservations: usize = 0,
    next_id: u64 = 1,
    /// Promise-proxy recipients committed by sends inside an open provisional
    /// window, oldest first, kept or withdrawn with that window (ADR-0058).
    provisional_proxies: std.ArrayList(proxy_admission.Receipt) = .empty,
};

pub const Batch = struct {
    recipient_peer: PeerHandle,
    allocator: std.mem.Allocator,
    payload: passable.Outbound,
    payload_owned: bool = true,
    local_custody_owned: bool = false,
    export_stamp: u64 = 0,
    failure_target: ?passable.FailureTarget,
    /// A break reason the Node owes the inbound-answer target itself when the
    /// batch fails: proxy admission escrows it for a recipient's projection,
    /// which no embedder owns, so the terminal break needs no allocation.
    failure_escrow: ?[]u8 = null,
    staging_reservation: ?engine.Peer.InlinePassableStagingReservation,
    gifts: []passable.Gift,
    /// The gift ticket of `gifts[0]`. Each later gift's ticket follows in
    /// order, so the batch names every ticket it published.
    first_ticket: u64,
    promises: []passable.PromiseProjection,
    ready: usize = 0,
    pipeline: ?*session_mod.AnswerPayload.PipelineTarget = null,
    terminal_action_reservations: usize,
    /// This batch's place on its recipient's chain.
    chain: row_chain.Links(passable.BatchId) = Chain.unlinked,

    /// The links of the occurrence at `index`: the gifts first, then the
    /// promises. The slices are the row's own allocations, so the links stay
    /// put while the row moves in or out of `Rows`.
    fn homeLinks(self: *const Batch, index: u32) *passable.HomeLinks {
        if (index < self.gifts.len) return &self.gifts[index].home_chain;
        return &self.promises[index - self.gifts.len].home_chain;
    }

    pub fn deinit(self: *Batch, node: *Node) void {
        if (self.pipeline) |target| target.retire(target);
        // `removePeer` retires a recipient's batches before the Peer goes, and
        // `Node.deinit` retires every batch before any Peer; the occurrence row
        // was counted when the batch was staged.
        const projection_count = self.gifts.len + self.promises.len;
        const owner = node.peer(self.recipient_peer) orelse unreachable;
        if (self.staging_reservation) |reservation| {
            owner.cancelInlinePassableStaging(reservation);
        }
        if (self.local_custody_owned) {
            local_custody.release(&owner.session_state, &self.payload, self.export_stamp);
            self.local_custody_owned = false;
        }
        if (self.payload_owned) {
            self.payload.deinit(&owner.session_state);
        }
        // A retired batch spends its escrow: the recipient's projection
        // breaks instead of hanging (ADR-0039).
        if (self.failure_escrow != null) _ = breakEscrowed(node, self);
        owner.session_state.collectLocalPromiseProjections();
        for (self.gifts) |gift| if (gift.handoff) |handoff| {
            model.freeHandoff(self.allocator, handoff.*);
            self.allocator.destroy(handoff);
        };
        self.allocator.free(self.gifts);
        self.allocator.free(self.promises);
        const occurrences = node.inline_passable_batches.occurrences_by_recipient.getPtr(
            self.recipient_peer,
        ) orelse unreachable;
        std.debug.assert(occurrences.* >= projection_count);
        occurrences.* -= projection_count;
        if (occurrences.* == 0)
            std.debug.assert(node.inline_passable_batches.occurrences_by_recipient.remove(
                self.recipient_peer,
            ));
        std.debug.assert(node.inline_passable_batches.action_reservations >=
            self.terminal_action_reservations);
        node.inline_passable_batches.action_reservations -= self.terminal_action_reservations;
        self.* = undefined;
    }
};

pub const batch_struct_budget_bytes = 304;
comptime {
    row_chain.holdSize(Batch, batch_struct_budget_bytes);
}

pub const Rows = std.AutoHashMapUnmanaged(passable.BatchId, Batch);
const Chain = row_chain.RowChain(Rows, "chain", passable.BatchId, .none, row_chain.wholeKey(passable.BatchId));
const HomeChain = passable.HomeChain;

/// The occurrences on home chains: those of the published rows, and those of
/// `outside`, the one row being linked before its put or unlinked after its
/// removal.
const Homes = struct {
    rows: *Rows,
    outside_id: passable.BatchId,
    outside: *const Batch,

    pub fn links(self: Homes, key: passable.Occurrence) *passable.HomeLinks {
        if (key.batch == self.outside_id) return self.outside.homeLinks(key.index);
        // Every key on a chain names an occurrence of a published row.
        return (self.rows.getPtr(key.batch) orelse unreachable).homeLinks(key.index);
    }
};

/// Publish a staged batch into the row capacity admission reserved, linked on
/// its recipient's chain and each occurrence on its home's chain. The
/// recipient and every home are members.
pub fn insertRow(self: *Node, batch_id: passable.BatchId, batch: Batch) void {
    const rows = &self.inline_passable_batches.rows;
    var row = batch;
    row.chain = Chain.link(rows, batch.recipient_peer, &membership.chainsOf(self, batch.recipient_peer).recipient_batches, batch_id);
    const homes: Homes = .{ .rows = rows, .outside_id = batch_id, .outside = &row };
    for (row.gifts, 0..) |*gift, index|
        gift.home_chain = HomeChain.link(homes, &membership.chainsOf(self, gift.home).batch_homes, .{
            .batch = batch_id,
            .index = @intCast(index),
        });
    for (row.promises, row.gifts.len..) |*promise, index|
        promise.home_chain = HomeChain.link(homes, &membership.chainsOf(self, promise.home).batch_homes, .{
            .batch = batch_id,
            .index = @intCast(index),
        });
    rows.putAssumeCapacityNoClobber(batch_id, row);
}

/// Remove one batch row and close the gaps on its recipient's chain and on
/// each occurrence's home chain. Every terminal path works on a batch this
/// returned, so a close its escrowed break causes finds none of its links.
pub fn removeRow(self: *Node, batch_id: passable.BatchId) ?Batch {
    const rows = &self.inline_passable_batches.rows;
    const removed = rows.fetchRemove(batch_id) orelse return null;
    const recipient = removed.value.recipient_peer;
    Chain.unlink(rows, recipient, &membership.chainsOf(self, recipient).recipient_batches, removed.value.chain);
    unlinkHomes(self, batch_id, &removed.value);
    return removed.value;
}

/// Take each occurrence of a row `removeRow` just removed off its home's
/// chain. Each read follows the unlink before it, which may have rewritten
/// this row's own links.
fn unlinkHomes(self: *Node, batch_id: passable.BatchId, batch: *const Batch) void {
    const homes: Homes = .{ .rows = &self.inline_passable_batches.rows, .outside_id = batch_id, .outside = batch };
    for (batch.gifts) |gift|
        HomeChain.unlink(homes, &membership.chainsOf(self, gift.home).batch_homes, gift.home_chain);
    for (batch.promises) |promise|
        HomeChain.unlink(homes, &membership.chainsOf(self, promise.home).batch_homes, promise.home_chain);
}

/// A provisional window on `peer_handle` closed. Each proxy recipient its sends
/// committed is kept or, on retraction, withdrawn newest first, after the
/// Peer has already retracted the carriers that named them.
pub fn provisionalClosed(self: *Node, peer_handle: PeerHandle, outcome: node_services.ProvisionalClose) void {
    const receipts = &self.inline_passable_batches.provisional_proxies;
    var i = receipts.items.len;
    while (i != 0) {
        i -= 1;
        if (receipts.items[i].peer != peer_handle) continue;
        const receipt = receipts.orderedRemove(i);
        switch (outcome) {
            .retract => proxy_admission.withdraw(self, receipt),
            .keep => proxy_admission.keep(self, receipt),
        }
    }
}

/// Withdraw a provisional send and return its stamped answer to the failed
/// turn. The Vat notifies that recipient after every participant rolls back.
pub fn stagedWithdrawn(self: *Node, peer_handle: PeerHandle, batch: passable.BatchId) ?session_mod.OutboundAnswerTarget {
    const row = self.inline_passable_batches.rows.getPtr(batch) orelse return null;
    std.debug.assert(row.recipient_peer == peer_handle);
    defer _ = fail(self, batch, error.TurnAborted);
    const target = row.failure_target orelse return null;
    if (target != .outbound_answer) return null;
    row.failure_target = null;
    return target.outbound_answer;
}

/// Retire batches charged to a recipient while that exact Peer is alive, the
/// chain its membership slot heads. Nothing below stages a batch row. A
/// refused escrowed break closes this session and drains the rest in here.
pub fn retireRecipient(self: *Node, peer_handle: PeerHandle) void {
    const rows = &self.inline_passable_batches.rows;
    const head = &membership.chainsOf(self, peer_handle).recipient_batches;
    while (!Chain.isNone(head.*)) {
        const batch_id = head.*;
        var batch = removeRow(self, batch_id) orelse unreachable;
        gift_tickets.cancelBatch(self, batch_id, batch.first_ticket, batch.gifts.len);
        if (self.peer(peer_handle)) |recipient| {
            // tolerant: a closed session may already have discarded the row.
            // At cancellation the Host close that follows condemns and closes
            // this session before it sends again, so a carrier waiting behind
            // the removed row is dropped there and owes no flush.
            _ = recipient.removeStagedRow(batch_id);
        }
        spendTerminalReservations(self, &batch);
        queueLeaseReleases(self, &batch);
        batch.deinit(self);
    }
    Chain.assertDrained(rows, peer_handle, namesRecipient);
}

fn namesRecipient(_: passable.BatchId, batch: *const Batch, peer_handle: PeerHandle) bool {
    return batch.recipient_peer == peer_handle;
}

/// Fail batches whose projection home is closing while route rows still live,
/// the chain its membership slot heads. `fail` finds the head's row and
/// removes it, which takes every occurrence of that batch off its chain, so
/// each pass shortens the chain. Nothing below stages a batch row.
pub fn failForHome(self: *Node, peer_handle: PeerHandle) void {
    const head = &membership.chainsOf(self, peer_handle).batch_homes;
    while (!HomeChain.isNone(head.*)) {
        const delivery = fail(self, head.batch, error.RouteNotLowerable);
        std.debug.assert(delivery != .stale);
    }
    Chain.assertDrained(&self.inline_passable_batches.rows, peer_handle, homedOn);
}

fn homedOn(_: passable.BatchId, batch: *const Batch, peer_handle: PeerHandle) bool {
    for (batch.gifts) |gift| if (gift.home == peer_handle) return true;
    for (batch.promises) |promise| if (promise.home == peer_handle) return true;
    return false;
}

/// Retire every batch as its recipient's close does, at terminal Host
/// cancellation and at Node teardown. Each batch is on its recipient's chain
/// (see `Batch.deinit` for why that recipient is a member), and a close inside
/// the walk adds or removes no member.
pub fn retireAll(self: *Node) void {
    var members = self.peers.handleIterator();
    while (members.next()) |peer_handle| retireRecipient(self, peer_handle);
    std.debug.assert(self.inline_passable_batches.rows.count() == 0);
}

/// Free the aggregate `retireAll` emptied.
pub fn deinitAll(self: *Node) void {
    std.debug.assert(self.inline_passable_batches.rows.count() == 0);
    self.inline_passable_batches.rows.deinit(self.allocator);
    self.inline_passable_batches.provisional_proxies.deinit(self.allocator);
    std.debug.assert(self.inline_passable_batches.action_reservations == 0);
    std.debug.assert(self.inline_passable_batches.occurrences_by_recipient.count() == 0);
    self.inline_passable_batches.occurrences_by_recipient.deinit(self.allocator);
}

const PreparedDeposit = struct {
    peer: *engine.Peer,
    deposit: engine.handoff_gifter.PreparedDepositGift,
};

const ExporterPreparation = struct {
    peer: *engine.Peer,
    count: usize = 0,
    batch: ?engine.Peer.PendingBatch = null,
};

pub fn spendTerminalReservations(self: *Node, batch: *Batch) void {
    std.debug.assert(self.inline_passable_batches.action_reservations >=
        batch.terminal_action_reservations);
    self.inline_passable_batches.action_reservations -= batch.terminal_action_reservations;
    batch.terminal_action_reservations = 0;
}

/// Queue the release of every capability lease the batch still holds.
fn queueLeaseReleases(self: *Node, batch: *const Batch) void {
    for (batch.gifts) |gift| if (gift.capability_lease) |capability_raw|
        actions.pushReserved(self, .{ .release_capability = capability_raw });
    for (batch.promises) |promise| if (promise.capability_lease) |capability_raw|
        actions.pushReserved(self, .{ .release_capability = capability_raw });
}

pub fn unclaimProjectionLeases(self: *Node, batch: *Batch) void {
    for (batch.gifts) |*gift| if (gift.capability_lease) |capability_raw| {
        Internal.unclaimOutboundStagingLease(self, gift.route_id, capability_raw);
        gift.capability_lease = null;
    };
    for (batch.promises) |*promise| if (promise.capability_lease) |capability_raw| {
        Internal.unclaimOutboundStagingLease(self, promise.route_id, capability_raw);
        promise.capability_lease = null;
    };
}

pub fn fail(self: *Node, batch_id: passable.BatchId, err: anyerror) Node.GiftFailureDelivery {
    var batch = takeForTerminal(self, batch_id) orelse return .stale;
    var delivered = false;
    if (self.peer(batch.recipient_peer)) |recipient| {
        if (batch.failure_target) |target| switch (target) {
            .outbound_answer => |answer| delivered = recipient.canObserveAnswer(answer),
            .inbound_answer => |answer| delivered = session_mod.ForwardedReply.targetIsLive(&recipient.session_state, answer),
        };
        // A row that was holding later carriers back releases them. The
        // flush spends one of the completion seats this batch does not
        // need. A retracted window removes the row before failing it.
        if (recipient.removeStagedRow(batch_id) == .unblocked)
            actions.pushReserved(self, .{ .flush = batch.recipient_peer });
        if (batch.failure_escrow != null) {
            delivered = breakEscrowed(self, &batch);
            actions.pushReserved(self, .{ .flush = batch.recipient_peer });
        } else if (delivered) actions.pushReserved(self, .{ .fail = .{
            .dest = switch (batch.failure_target.?) {
                .outbound_answer => |answer| .{ .answer = .{
                    .recipient_peer = batch.recipient_peer,
                    .answer = answer,
                } },
                .inbound_answer => |answer| .{ .served_answer = .{
                    .recipient_peer = batch.recipient_peer,
                    .answer = answer,
                } },
            },
            .reason = Node.FailureReason.borrowed(.{}, @errorName(err)),
        } });
    }
    queueLeaseReleases(self, &batch);
    batch.deinit(self);
    return if (delivered) .delivered else .unobserved;
}

/// Settle the batch's inbound-answer target with its escrowed break. The
/// guaranteed settlement stores the break under any pressure, and a target
/// already collected or settled makes the break moot.
fn breakEscrowed(self: *Node, batch: *Batch) bool {
    const reason = batch.failure_escrow.?;
    batch.failure_escrow = null;
    const recipient = self.peer(batch.recipient_peer) orelse unreachable;
    return recipient.breakAnswerTargetGuaranteed(batch.failure_target.?.inbound_answer, reason);
}

fn takeForTerminal(self: *Node, batch_id: passable.BatchId) ?Batch {
    var batch = removeRow(self, batch_id) orelse return null;
    gift_tickets.cancelBatch(self, batch_id, batch.first_ticket, batch.gifts.len);
    spendTerminalReservations(self, &batch);
    return batch;
}

pub fn finish(self: *Node, batch_id: passable.BatchId) !void {
    const batch = self.inline_passable_batches.rows.getPtr(batch_id) orelse return;
    if (batch.ready != batch.gifts.len) return;
    std.debug.assert(batch.payload_owned);
    const recipient = self.peer(batch.recipient_peer) orelse return error.RouteNotLowerable;
    // Return pre-recording custody only under a synchronous collection pause.
    // On retryable refusal the restored original tree reacquires that custody;
    // on consumption Session recording takes over before tracing resumes.
    const collection_pause = session_mod.Session.LocalPromiseCustody.pauseCollection(&recipient.session_state);
    defer collection_pause.deinit(&recipient.session_state);
    var return_custody = true;
    defer if (return_custody and batch.payload_owned and !batch.local_custody_owned) {
        // These counts were just returned, and the synchronous pause admits no
        // competing owner, so restoration cannot overflow.
        local_custody.restore(&recipient.session_state, &batch.payload, batch.export_stamp);
        batch.local_custody_owned = true;
    };
    switch (batch.payload) {
        .answer_settlement => |settlement| {
            if (recipient.session_state.answerPayloadForTarget(settlement.target) != settlement.payload)
                return error.InvalidReference;
        },
        .message => {},
    }

    var deposits: std.ArrayList(PreparedDeposit) = .empty;
    defer deposits.deinit(self.allocator);
    errdefer for (deposits.items) |*prepared| prepared.deposit.abandon(prepared.peer);
    try prepareDeposits(self, batch.gifts, &deposits);

    var promises = try proxy_admission.prepare(self, batch.recipient_peer, batch.promises);
    defer promises.deinit(self);
    // A send inside an open window keeps a receipt for every proxy recipient
    // it commits, so a failed turn can withdraw them.
    const provisional = recipient.stagedRowProvisional(batch_id);
    if (provisional)
        try self.inline_passable_batches.provisional_proxies.ensureUnusedCapacity(
            self.allocator,
            batch.promises.len,
        );
    if (batch.local_custody_owned) {
        local_custody.release(&recipient.session_state, &batch.payload, batch.export_stamp);
        batch.local_custody_owned = false;
    }
    // The row owns its tree until an enqueue consumes it, and a refusal
    // before that puts the original projections back.
    errdefer if (batch.payload_owned) walk.restore(batch);
    try walk.replace(self, batch);
    try enqueueOutbound(recipient, batch, batch_id);
    if (provisional)
        promises.commitProvisional(self, &self.inline_passable_batches.provisional_proxies)
    else
        promises.commit(self);
    commitDeposits(&deposits);

    // The row found at the top of `finish`; nothing above removes it.
    return_custody = false;
    var finished = removeRow(self, batch_id) orelse unreachable;
    spendTerminalReservations(self, &finished);
    for (finished.gifts) |gift| actions.pushReserved(self, .{ .flush = gift.home });
    actions.pushReserved(self, .{ .flush = finished.recipient_peer });
    queueLeaseReleases(self, &finished);
    finished.deinit(self);
}

/// One message may carry several gifts homed on the same exporter. Reserve
/// its complete transaction once so cumulative pressure is enforced.
fn prepareDeposits(
    self: *Node,
    gifts: []const passable.Gift,
    deposits: *std.ArrayList(PreparedDeposit),
) !void {
    try deposits.ensureTotalCapacityPrecise(self.allocator, gifts.len);
    var exporters: std.AutoHashMapUnmanaged(PeerHandle, ExporterPreparation) = .empty;
    defer exporters.deinit(self.allocator);
    try exporters.ensureUnusedCapacity(self.allocator, @intCast(gifts.len));
    for (gifts) |gift| {
        const exporter = self.peer(gift.home) orelse return error.RouteNotLowerable;
        const entry = exporters.getOrPutAssumeCapacity(gift.home);
        if (!entry.found_existing) entry.value_ptr.* = .{ .peer = exporter };
        entry.value_ptr.count += 1;
    }
    var exporter_it = exporters.valueIterator();
    while (exporter_it.next()) |entry|
        entry.batch = try entry.peer.beginPendingBatch(entry.count);
    for (gifts) |gift| {
        const exporter = exporters.getPtr(gift.home) orelse unreachable;
        const pending_batch = if (exporter.batch) |*pending| pending else unreachable;
        deposits.appendAssumeCapacity(.{
            .peer = exporter.peer,
            .deposit = try engine.handoff_gifter.prepareDepositGiftInBatch(
                exporter.peer,
                pending_batch,
                &gift.gift_id,
                .{ .far = gift.gifted },
            ),
        });
    }
}

fn commitDeposits(deposits: *std.ArrayList(PreparedDeposit)) void {
    for (deposits.items) |*prepared| prepared.deposit.commit(prepared.peer);
    deposits.clearRetainingCapacity();
}

/// Validate the carrier while the batch still owns it, then hand it to the
/// recipient's queue. The enqueue consumes on every outcome, so every refusal
/// that leaves the carrier with the caller precedes that edge.
fn enqueueOutbound(recipient: *engine.Peer, batch: *Batch, batch_id: passable.BatchId) !void {
    const rows_before = recipient.pending_send.pending().len;
    switch (batch.payload) {
        .message => |message| {
            const inventory = try recipient.inventoryMessage(message);
            defer inventory.deinit(recipient.allocator);
            try recipient.session_state.admits(model.view.Body.fromOwned(&message));
            try session_mod.validate.validateSend(&recipient.session_state, message, inventory);
            recipient.cancelInlinePassableStaging(batch.staging_reservation.?);
            batch.staging_reservation = null;
            const send_result = outbound.enqueueInventoried(recipient, message, inventory);
            batch.payload_owned = false;
            try send_result;
        },
        .answer_settlement => |settlement| {
            const inventory = try recipient.inventoryResolution(settlement.resolution);
            defer inventory.deinit(recipient.allocator);
            try recipient.session_state.validateAnswerSettlement(
                settlement.target,
                settlement.payload,
                settlement.resolution,
                inventory,
            );
            const enqueue_result = outbound.enqueueStagedAnswerSettlementOwned(
                recipient,
                settlement,
                inventory,
                &batch.staging_reservation,
            );
            batch.payload_owned = false;
            try enqueue_result;
            settlement.payload.pipeline_target = batch.pipeline;
            batch.pipeline = null;
        },
    }
    recipient.fillStagedRow(batch_id, recipient.pending_send.pending().len - rows_before);
}

/// Complete one entropy ticket already removed from Node's generic table.
pub fn provideGiftId(
    self: *Node,
    recipient_peer: PeerHandle,
    route_id: model.CapabilityRouteId,
    staged: gift_tickets.InlineTicket,
    gift_id: []const u8,
) !void {
    const batch = self.inline_passable_batches.rows.getPtr(staged.batch) orelse return;
    if (staged.gift_index >= batch.gifts.len or gift_id.len != model.handoff_gift_id_bytes)
        return error.GiftIdUnavailable;
    const gift = &batch.gifts[staged.gift_index];
    const gift_route = peer_routes.routeById(self, route_id) orelse
        return error.RouteNotLowerable;
    if (gift_route.peer_handle != gift.home or !std.meta.eql(gift_route.far, gift.gifted))
        return error.RouteNotLowerable;
    const recipient = self.peer(recipient_peer) orelse
        return error.UnknownConnection;
    const exporter = self.peer(gift.home) orelse
        return error.UnknownConnection;
    const give = try gift_recipe.mint(
        self,
        recipient,
        recipient_peer,
        exporter,
        gift.home,
        gift_id,
        gift_recipe.get(self, gift.home),
    );
    defer self.allocator.free(give);
    gift.handoff = try engine.handoff_gifter.decodeHandoffGive(batch.allocator, give);
    @memcpy(&gift.gift_id, gift_id);
    batch.ready += 1;
    try finish(self, staged.batch);
}
