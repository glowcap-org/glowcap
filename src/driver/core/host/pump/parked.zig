//! Work parked on a session's outbound pressure (ADR-0017): the row it waits
//! in, its return to the Node's queue, and its release at teardown.
//!
//! A row belongs to the session that refused, since that session's room is
//! what lets the work go on. A break bound for one served answer parks as the
//! Node action itself. A promise's settlement can be refused by several
//! sessions, by a partner that hears it or by the home of the value it names,
//! and waits once on each of them.

const std = @import("std");

const engine = @import("engine");

const capability = @import("../../capability.zig");
const host_mod = @import("../../host.zig");
const Host = host_mod.Host;

/// What waits for one session's outbound to come under its waterline.
pub const Row = struct {
    /// Actions off the Node's queue, in the order they parked, each on the
    /// queue seat it returns to.
    actions: std.ArrayList(engine.Node.Action) = .empty,
    /// Promises whose settlement this session refused, in the order they
    /// first waited, each on a seat for one `promise_settled` action.
    settlements: std.array_hash_map.Auto(capability.PromiseId, void) = .empty,

    fn deinit(self: *Row, allocator: std.mem.Allocator) void {
        self.actions.deinit(allocator);
        self.settlements.deinit(allocator);
    }

    fn isEmpty(self: *const Row) bool {
        return self.actions.items.len == 0 and self.settlements.count() == 0;
    }
};

/// Move the peeked Node action off the shared queue into the row of
/// `recipient`, the session that refused it (ADR-0017): the refusal is that
/// partner's flow control, and the queue behind the action belongs to other
/// sessions. It returns when the recipient's outbound comes under its
/// waterline (`HostSession.pressureCleared`). Every fallible step precedes the
/// take, including the queue seat the action returns to, so a refusal here
/// leaves the action at the queue head and this pass ends on the pressure as
/// before, while the return never allocates.
pub fn park(self: *Host, recipient: engine.PeerHandle) !void {
    const row = try rowOf(self, recipient);
    errdefer dropEmpty(self, recipient);
    try row.actions.ensureUnusedCapacity(self.allocator, 1);
    row.actions.appendAssumeCapacity(try self.node.parkPeekedAction());
}

/// Settle promise `id` again once `refuser` has room. The action that ran the
/// settlement is consumed, and what it left undone stays on the promise's own
/// row, so running it again repeats nothing. A promise already waiting on
/// `refuser` waits once.
pub fn awaitRoom(self: *Host, refuser: engine.PeerHandle, id: capability.PromiseId) error{OutOfMemory}!void {
    const row = try rowOf(self, refuser);
    errdefer dropEmpty(self, refuser);
    if (row.settlements.contains(id)) return;
    try row.settlements.ensureUnusedCapacity(self.allocator, 1);
    try self.node.reservePromiseSettlement();
    row.settlements.putAssumeCapacityNoClobber(id, {});
}

/// The row of a session that refused, made if it has none, with the relief
/// latched that reports a charge falling with no frame taken.
fn rowOf(self: *Host, refuser: engine.PeerHandle) error{OutOfMemory}!*Row {
    if (self.sessions.get(refuser)) |session| try session.served.port.peer.latchOutboundRelief();
    const gop = try self.parked_node_actions.getOrPut(self.allocator, refuser);
    if (!gop.found_existing) gop.value_ptr.* = .{};
    return gop.value_ptr;
}

fn dropEmpty(self: *Host, refuser: engine.PeerHandle) void {
    const row = self.parked_node_actions.getPtr(refuser) orelse return;
    if (!row.isEmpty()) return;
    row.deinit(self.allocator);
    std.debug.assert(self.parked_node_actions.remove(refuser));
}

/// Whether an action bound for `recipient` itself waits on its room. A
/// settlement in the same row can be owed to another partner.
pub fn holdsAction(self: *const Host, recipient: engine.PeerHandle) bool {
    const row = self.parked_node_actions.getPtr(recipient) orelse return false;
    return row.actions.items.len != 0;
}

/// Return what waits on `refuser` to the Node's queue on the seats reserved
/// for it, and say whether anything did. Called when the session's outbound
/// comes under its waterline (`HostSession.pressureCleared`) and when the
/// session ends or is released: a settlement also owes other sessions, and an
/// action bound only for the released session finds none and is consumed.
pub fn requeue(self: *Host, refuser: engine.PeerHandle) bool {
    var row = (self.parked_node_actions.fetchRemove(refuser) orelse return false).value;
    for (row.actions.items) |action| self.node.pushParked(action);
    for (row.settlements.keys()) |id| self.node.publishPromiseSettled(@backingInt(id));
    row.deinit(self.allocator);
    return true;
}

/// Free every parked row at Host teardown, when nothing will run again.
pub fn deinit(self: *Host) void {
    var rows = self.parked_node_actions.valueIterator();
    while (rows.next()) |row| {
        for (row.actions.items) |action| self.node.freeParked(action);
        for (row.settlements.keys()) |_| self.node.releasePromiseSettlement();
        row.deinit(self.allocator);
    }
    self.parked_node_actions.deinit(self.allocator);
}
