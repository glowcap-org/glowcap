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
/// The ticket retains the existing waiter storage. A per-peer head/tail
/// index lets an outbound drain wake its own waiters without a host-wide scan.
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
/// outbound drain.
pub fn advance(self: *host.Host, session: *host.HostSession) void {
    const peer = session.peer_handle;
    std.debug.assert(session.flow.enliven == .ready);
    while (self.pending_enliven_sessions.get(peer)) |queue| {
        const group = self.pending_enlivens.getPtr(queue.head).?;
        const parked = group.at(group.cursor);
        if (!enliven.continueParkedEnliven(self, session, parked)) {
            session.flow.enliven = .pressured;
            parked.recipient.park(parked.vow_id, queue.head);
            return;
        }
        enliven.freeParkedEnliven(self, parked);
        group.cursor += 1;
        if (group.cursor == group.len()) removeGroup(self, queue.head);
    }
}

pub fn removeGroup(self: *host.Host, ticket: Ticket) void {
    var group = self.pending_enlivens.fetchRemove(ticket).?.value;
    defer group.rest.deinit(self.allocator);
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

pub fn breakGroup(self: *host.Host, group: *const enliven.PendingEnlivenGroup, failure: action.VowFailure, reason: engine.Broken, zig_dial_error: ?anyerror) void {
    for (group.cursor..group.len()) |index| {
        const parked = group.at(index);
        enliven.failParkedEnliven(self, parked, group.selected, failure, reason, zig_dial_error);
        enliven.freeParkedEnliven(self, parked);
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
