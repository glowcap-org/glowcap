//! Each session owns a list of promises still awaiting its answer, vow or
//! handoff. Store ids rather than pointers because the Host map can rehash
//! in a settlement callback. Zero terminates both directions.
const std = @import("std");
const engine = @import("engine");
const capability = @import("../capability.zig");
const Host = @import("../host.zig").Host;
const Row = @import("row.zig").Row;

pub fn link(host: *Host, id: capability.PromiseId, row: *Row) void {
    const peer = row.origin.peer() orelse return;
    const session = host.sessions.get(peer) orelse unreachable;
    std.debug.assert(row.previous == 0 and row.next == 0);
    row.next = session.promise_head;
    if (row.next != 0) lookup(host, row.next).previous = @backingInt(id);
    session.promise_head = @backingInt(id);
}

pub fn unlink(host: *Host, id: capability.PromiseId, row: *Row) void {
    const peer = row.origin.peer() orelse return;
    const slot = if (row.previous == 0)
        &host.sessions.get(peer).?.promise_head
    else
        &lookup(host, row.previous).next;
    std.debug.assert(slot.* == @backingInt(id));
    slot.* = row.next;
    if (row.next != 0) lookup(host, row.next).previous = row.previous;
    row.previous = 0;
    row.next = 0;
}

fn lookup(host: *Host, raw: u64) *Row {
    return host.capability_promises.getPtr(@fromBackingInt(raw)) orelse unreachable;
}

/// The session carrying the send now owes the vow's settlement.
pub fn moveVow(host: *Host, id: capability.PromiseId, peer: engine.PeerHandle) void {
    const row = host.capability_promises.getPtr(id) orelse unreachable;
    unlink(host, id, row);
    row.origin.vow.peer_handle = peer;
    link(host, id, row);
}

/// At a test verb boundary every live session origin occurs exactly once.
/// Checking the reverse links also rejects cycles without a visited set.
pub fn checkLists(host: *Host) void {
    var listed: usize = 0;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        var previous: u64 = 0;
        var current = session.*.promise_head;
        while (current != 0) {
            const row = lookup(host, current);
            std.debug.assert(row.previous == previous);
            std.debug.assert(row.origin.peer() == session.*.peer_handle);
            std.debug.assert(row.state.awaitsSettlement());
            previous = current;
            current = row.next;
            listed += 1;
        }
    }
    var expected: usize = 0;
    var queues: usize = 0;
    var rows = host.capability_promises.iterator();
    while (rows.next()) |entry| {
        const row = entry.value_ptr;
        if (row.hasOperations()) {
            std.debug.assert(host.queued_promises.items[row.queue_index] == entry.key_ptr.*);
            queues += 1;
        }
        if (row.state.awaitsSettlement() and row.origin.peer() != null) expected += 1;
        for (row.operations.items[row.operation_head..]) |*op| {
            if (op.owner()) |peer| std.debug.assert(host.sessions.get(peer).?.flow.may_own_promise_operations);
        }
    }
    std.debug.assert(queues == host.queued_promises.items.len);
    std.debug.assert(listed == expected);
}
