//! Continue admitted enlivens on the selected peer's outbound capacity.
const std = @import("std");
const engine = @import("engine");
const enliven = @import("../enliven.zig");
const host = @import("../host.zig");
const action = @import("../host/action.zig");
const pump = @import("../host/pump.zig");
const sparse_index = @import("../sparse_index.zig");

const Ticket = engine.Node.PendingId;
const Queue = struct { head: Ticket, tail: Ticket };
pub const SessionMap = std.AutoHashMapUnmanaged(engine.PeerHandle, Queue);

/// Reserve the sparse peer-to-ticket index before Node consumes the dial.
/// A per-peer head/tail index lets an outbound drain wake its own waiters
/// without a host-wide scan.
/// Only sessions with adopted waiters have entries, and Host owns the map.
pub fn reserve(self: *host.Host, ticket: Ticket, peer: engine.PeerHandle) !void {
    if (self.pending_enlivens.contains(ticket) and !self.pending_enliven_sessions.contains(peer))
        try self.pending_enliven_sessions.ensureUnusedCapacity(self.allocator, 1);
}

pub fn select(self: *host.Host, ticket: Ticket, peer: engine.PeerHandle) void {
    const group = self.pending_enlivens.getPtr(ticket) orelse return;
    std.debug.assert(group.selected == null);
    group.selected = peer;
    if (self.pending_enliven_sessions.getPtr(peer)) |queue| {
        self.pending_enlivens.getPtr(queue.tail).?.next = ticket;
        queue.tail = ticket;
    } else {
        self.pending_enliven_sessions.putAssumeCapacity(peer, .{ .head = ticket, .tail = ticket });
        self.sessions.get(peer).?.flow.enliven = .ready;
        pump.markDirty(self, peer);
    }
}

/// Continue the session's parked enlivens in adoption order until its outbound
/// waterline refuses one or none remain. A refused row waits for the next
/// outbound drain, or for the charge to fall with no frame to take, which a
/// saturated session's relief latch reports. Fails with `OutOfMemory` when
/// that latch cannot be reserved, leaving the session ready and marked for
/// the next pump.
pub fn advance(self: *host.Host, session: *host.HostSession) error{OutOfMemory}!void {
    const peer = session.peer_handle;
    std.debug.assert(session.flow.enliven == .ready);
    while (self.pending_enliven_sessions.get(peer)) |queue| {
        const group = self.pending_enlivens.getPtr(queue.head).?;
        const node = group.head().?;
        if (!enliven.continueParkedEnliven(self, session, node.row)) {
            session.served.port.peer.latchOutboundRelief() catch |err| {
                pump.markDirty(self, peer);
                return err;
            };
            session.flow.enliven = .pressured;
            node.row.recipient.park(node);
            return;
        }
        group.waiters.remove(&node.link);
        enliven.freeParkedEnliven(self, node);
        if (group.drained()) removeGroup(self, queue.head);
    }
}

pub fn removeGroup(self: *host.Host, ticket: Ticket) void {
    const group = self.pending_enlivens.fetchRemove(ticket).?.value;
    std.debug.assert(group.drained());
    const peer = group.selected orelse return;
    const queue = self.pending_enliven_sessions.getPtr(peer).?;
    if (queue.head == ticket) {
        if (group.next) |next| {
            queue.head = next;
        } else {
            std.debug.assert(self.pending_enliven_sessions.remove(peer));
            if (self.pending_enliven_sessions.count() == 0)
                sparse_index.settleEmptied(&self.pending_enliven_sessions, self.allocator);
            if (self.sessions.get(peer)) |session| {
                session.flow.enliven = .idle;
                if (session.lifecyclePhase() == .finishing) pump.markDirty(self, peer);
            }
        }
        return;
    }
    var ticket_before = queue.head;
    while (true) {
        const row = self.pending_enlivens.getPtr(ticket_before).?;
        const next = row.next.?;
        if (next == ticket) {
            row.next = group.next;
            if (queue.tail == ticket) queue.tail = ticket_before;
            return;
        }
        ticket_before = next;
    }
}

/// Settle and free every waiter, leaving the group drained for its caller to
/// retire. Failing a waiter runs no embedder code (an observation records its
/// failure and a public vow queues an action), so nothing unlinks a node while
/// this pops them.
pub fn breakGroup(self: *host.Host, group: *enliven.PendingEnlivenGroup, failure: action.VowFailure, reason: engine.Broken, zig_dial_error: ?anyerror) void {
    while (group.popHead()) |node| {
        enliven.failParkedEnliven(self, node.row, group.selected, failure, reason, zig_dial_error);
        enliven.freeParkedEnliven(self, node);
    }
}

pub fn failDial(self: *host.Host, ticket: Ticket, reason: engine.Broken, zig_dial_error: ?anyerror) void {
    const group = self.pending_enlivens.getPtr(ticket) orelse return;
    breakGroup(self, group, .broken, reason, zig_dial_error);
    removeGroup(self, ticket);
}

pub fn closeSession(self: *host.Host, peer: engine.PeerHandle, reason: []const u8) void {
    while (self.pending_enliven_sessions.get(peer)) |queue| {
        breakGroup(self, self.pending_enlivens.getPtr(queue.head).?, .closed, engine.Broken.unnamed(reason), null);
        removeGroup(self, queue.head);
    }
}
