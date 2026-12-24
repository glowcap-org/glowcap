//! The provisional window: far sends a Vat turn makes, held retractable until
//! the turn's outcome (ADR-0058).
//!
//! Rows enter the pending queue only at its back, so the rows a window queued
//! are the queue's newest. The window counts them, and a row is the window's
//! when it is among them and `retractable` accepts it. The embedder does not
//! step a Peer while its Vat executes, so a window's row is still here when
//! the outcome arrives, and it carries what recording it did: the exports it
//! retained, the answer it installed, and the resolver it minted
//! (`outbound/encoded.zig`). Commit closes the window. Retraction removes the
//! window's rows, which keeps every other row in order, and undoes exactly
//! that. A row that a step emitted before the outcome has left the Peer and
//! stays sent.
//!
//! The window's close tells the Node, which keeps or withdraws the proxy
//! recipients its sends committed (`admission.windowClosed`).

const std = @import("std");
const model = @import("model");
const session = @import("session");

const engine = @import("../mod.zig");
const semantic = @import("../outbound.zig");
const peer_outbound = @import("outbound.zig");

const Peer = engine.Peer;

/// Closed, or open with how many rows were pushed since it opened, less those
/// removed from the middle or popped from the back. A row consumed from the
/// front is never counted out: the front reaches a window's row only after
/// every older row has left, so the window's rows are the newest
/// `min(count, pending length)`.
pub const Window = enum(u32) {
    closed = std.math.maxInt(u32),
    _,

    pub fn isOpen(self: Window) bool {
        return self != .closed;
    }

    pub fn open(self: *Window) void {
        std.debug.assert(!self.isOpen());
        self.* = @fromBackingInt(0);
    }

    pub fn close(self: *Window) void {
        std.debug.assert(self.isOpen());
        self.* = .closed;
    }

    pub fn count(self: Window) u32 {
        std.debug.assert(self.isOpen());
        return @backingInt(self);
    }

    pub fn add(self: *Window) void {
        // A window counts the pushes of one turn and `open` starts it at zero,
        // so reaching the sentinel takes about four billion pushes in one turn.
        self.* = @fromBackingInt(self.count() + 1);
        std.debug.assert(self.isOpen());
    }

    pub fn take(self: *Window) void {
        self.* = @fromBackingInt(self.count() - 1);
    }
};

/// The carriers a turn's far send produces: a staged or encoded deliver
/// with its inline answer subscription.
pub fn retractable(item: semantic.Outbound) bool {
    return switch (item) {
        .encoded => |sent| sent.op == .deliver,
        .staged => |staged| staged.deliver,
        else => false,
    };
}

/// The index of the window's oldest row still queued, so its rows are this
/// one through the back. A closed window holds none and answers the length.
pub fn firstRow(self: *Peer) usize {
    const len = self.pending_send.pending().len;
    if (!self.provisional.isOpen()) return len;
    return len - @min(self.provisional.count(), len);
}

/// Whether the open window retracts the pending row at `index`.
pub fn holds(self: *Peer, index: usize) bool {
    return index >= firstRow(self) and retractable(self.pending_send.pending()[index].item);
}

/// The pending row at `index` is leaving other than from the front.
pub fn rowLeaving(self: *Peer, index: usize) void {
    if (index >= firstRow(self)) self.provisional.take();
}

pub fn open(self: *Peer) void {
    self.provisional.open();
}

pub fn commit(self: *Peer) void {
    self.provisional.close();
    if (self.node_services.get()) |services| services.provisionalClosed(.keep);
}

/// Retract the window's rows and close it. `retracted` learns the answer of
/// each retracted deliver that had one, so its owner can break the vow waiting
/// on it.
pub fn retract(
    self: *Peer,
    ctx: *anyopaque,
    retracted: *const fn (ctx: *anyopaque, answer: session.OutboundAnswerTarget) void,
) void {
    // A removal above `first` never moves a row below it.
    const first = firstRow(self);
    self.provisional.close();
    // Newest first: a later send may name an earlier one's answer.
    var i = self.pending_send.pending().len;
    while (i > first) {
        i -= 1;
        const row = self.pending_send.pending()[i];
        if (!retractable(row.item)) continue;
        if (row.item == .staged) {
            // The batch owns the stamped answer until the turn withdraws it.
            peer_outbound.removePendingRow(self, i);
            peer_outbound.abandonStagedAnswer(self, row.item.staged);
            if (self.node_services.get()) |services| {
                if (services.stagedWithdrawn(row.item.staged.batch)) |answer| retracted(ctx, answer);
            }
            continue;
        }
        const sent = switch (row.item) {
            .encoded => |sent| sent,
            else => unreachable,
        };
        // The resolver link names the answer, so it goes first.
        if (sent.resolver) |resolver| self.session_state.abandonMentionedResolverExport(resolver);
        const answer: ?session.OutboundAnswerTarget = if (sent.answer) |position|
            self.session_state.outboundAnswerTarget(position) orelse unreachable
        else
            null;
        self.session_state.retractSend(sent.exports, sent.answer);
        peer_outbound.removePendingRow(self, i);
        peer_outbound.releasePendingCharge(self, row.charge);
        row.item.deinit(self);
        if (answer) |target| retracted(ctx, target);
    }
    peer_outbound.trimPendingIfIdle(self);
    if (self.node_services.get()) |services| services.provisionalClosed(.retract);
}
