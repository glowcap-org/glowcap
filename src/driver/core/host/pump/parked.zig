//! Node actions parked on a recipient's outbound pressure (ADR-0017): the row
//! an action waits in, its return to the queue, and its release at teardown.

const std = @import("std");

const engine = @import("engine");

const host_mod = @import("../../host.zig");
const Host = host_mod.Host;

/// Move the peeked Node action off the shared queue into `recipient`'s parked
/// row (ADR-0017): the recipient's outbound pressure is that partner's flow
/// control, and the queue behind it belongs to other sessions. It returns
/// when the recipient's outbound comes under its waterline
/// (`HostSession.pressureCleared`). Every fallible
/// step precedes the take, including the queue seat the action returns to, so
/// a refusal here leaves the action at the queue head and this pass ends on
/// the pressure as before, while the return never allocates.
pub fn park(self: *Host, recipient: engine.PeerHandle) !void {
    // A saturated recipient reports the charge that falls with no frame. One
    // under its waterline was refused elsewhere and waits for its next frame.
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
/// parked, on the seats their parking reserved, and say whether any did.
/// Called when the recipient's outbound comes under its waterline
/// (`HostSession.pressureCleared`) and when the recipient's session ends or
/// is released: a parked deferred settle also owes projections to other
/// sessions, and an action bound only for the released recipient finds no
/// session and is consumed.
pub fn requeue(self: *Host, recipient: engine.PeerHandle) bool {
    var row = (self.parked_node_actions.fetchRemove(recipient) orelse return false).value;
    for (row.items) |action| self.node.pushParked(action);
    row.deinit(self.allocator);
    return true;
}

/// Free every parked row at Host teardown, when nothing will run again.
pub fn deinit(self: *Host) void {
    var rows = self.parked_node_actions.valueIterator();
    while (rows.next()) |row| {
        for (row.items) |action| self.node.freeParked(action);
        row.deinit(self.allocator);
    }
    self.parked_node_actions.deinit(self.allocator);
}
