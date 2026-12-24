//! Retiring a promise row nothing holds, and releasing what it held.
//!
//! A row fulfilled to a capability holds one retain, and a row settled to
//! data holds one for each capability in the data. Releasing either can
//! retire another row, which holds more. One release retires every row that
//! follows from it in a loop: a capability is released where its row is
//! retired, and settled data waits in `Unreleased` for its turn. The stack
//! holds one frame however many promises settled to one another.

const engine = @import("engine");

const capability = @import("../capability.zig");
const capability_promise = @import("../capability_promise.zig");
const host_mod = @import("../host.zig");
const identity = @import("../host/capabilities/identity.zig");
const promise_answer = @import("answer.zig");
const promise_row = @import("row.zig");
const value_mod = @import("../value.zig");

const Host = host_mod.Host;
const Row = promise_row.Row;
const Seat = Row.SettledData.Seat;

/// Settled data whose rows are retired and whose capabilities are still
/// held. Each waits in the seat its arena allocated with it
/// (`Row.SettledData.seat`), so parking allocates nothing.
pub const Unreleased = struct {
    first: ?*Seat = null,

    fn park(self: *Unreleased, data: Row.SettledData, origin_peer: ?engine.PeerHandle) void {
        data.seat.* = .{ .next = self.first, .data = data, .origin_peer = origin_peer };
        self.first = data.seat;
    }

    fn take(self: *Unreleased) ?*Seat {
        const seat = self.first orelse return null;
        self.first = seat.next;
        return seat;
    }
};

/// Mark a promise whose application identity was rolled back or finally
/// released, and release everything that follows from retiring its row.
/// Pending Node work keeps the row only as a terminal recipient.
pub fn abandon(self: *Host, id: capability.PromiseId) void {
    var unreleased: Unreleased = .{};
    retire(self, id, &unreleased);
    finish(self, &unreleased);
}

/// Release every Host retain `values` hold, and everything that follows
/// from the rows those releases retire. Terminal, as `abandon` is.
pub fn releaseValues(self: *Host, values: []const value_mod.Value) void {
    var unreleased: Unreleased = .{};
    releaseInto(self, values, &unreleased);
    finish(self, &unreleased);
}

/// Release the capabilities of each parked value in turn. A release here
/// parks the data of any row it retires, so the loop ends when no release
/// retires another row.
fn finish(self: *Host, unreleased: *Unreleased) void {
    while (unreleased.take()) |seat| {
        releaseInto(self, &.{seat.data.value}, unreleased);
        // The seat lies in the arena this frees, so its fields are read first.
        var data = seat.data;
        promise_answer.discardData(self, &data, seat.origin_peer);
    }
}

/// The recursion is over one value's own tree, which its owner holds to
/// `model.max_value_depth`.
fn releaseInto(self: *Host, values: []const value_mod.Value, unreleased: *Unreleased) void {
    for (values) |*value| switch (value.*) {
        .capability => |ref| if (identity.releaseLink(self, ref)) |id| retire(self, id, unreleased),
        .list, .set => |items| releaseInto(self, items, unreleased),
        .tagged => |tagged| releaseInto(self, tagged.value, unreleased),
        .@"struct" => |entries| for (entries) |entry| releaseInto(self, &.{entry.value}, unreleased),
        else => {},
    };
}

/// Retire `id`'s row and each row a chain of fulfilled promises retires
/// after it. The chain's capabilities are released as it goes, and data a
/// row settled to is parked.
fn retire(self: *Host, id: capability.PromiseId, unreleased: *Unreleased) void {
    var next: ?capability.PromiseId = id;
    while (next) |current| {
        const owed = retireRow(self, current, unreleased) orelse return;
        next = identity.releaseLink(self, owed);
    }
}

/// Retire one abandoned row and return the capability its fulfillment still
/// owes a release, which the caller releases once the row is gone.
fn retireRow(self: *Host, id: capability.PromiseId, unreleased: *Unreleased) ?capability.Ref {
    const row = self.capability_promises.getPtr(id) orelse return null;
    var resolved: ?capability.Ref = null;
    var data: ?Row.SettledData = null;
    switch (row.state) {
        .pending => {
            // A lifted answer or watched vow nothing waits on, with no
            // application retain, no owed projection, and no queued
            // operation, leaves at once instead of holding its seat to the
            // settlement. One a settle has begun keeps its state.
            if (row.origin != .inline_give and row.projections.items.len == 0 and !row.hasOperations()) {
                capability_promise.finishOrigin(self, id, row);
                capability_promise.discardDrained(self, id, row);
                return null;
            }
            row.abandoned = true;
            return null;
        },
        .settling, .settling_data, .breaking => {
            row.abandoned = true;
            return null;
        },
        .fulfilled => |ref| resolved = ref,
        .fulfilled_data => |settled| data = settled,
        // A broken row still owing a projection its break stays for the
        // pump, which removes it once the break is delivered.
        .broken => if (row.projections.items.len != 0) {
            row.abandoned = true;
            return null;
        },
    }
    const origin_peer = row.origin.peer();
    capability_promise.discardDrained(self, id, row);
    // Terminal GC failure may condemn the home and invoke listeners that
    // grow this map, so the row is gone before anything it held is released.
    if (data) |settled| unreleased.park(settled, origin_peer);
    return resolved;
}

/// Retire a settled-data row a borrowed lift made and never committed. The
/// lift's own receipts hold every retain the data names and undo them one by
/// one, so this frees only the row and its arena and never reads the value.
pub fn retireProvisionalData(self: *Host, id: capability.PromiseId) void {
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    var settled = row.state.fulfilled_data;
    const origin_peer = row.origin.peer();
    capability_promise.discardDrained(self, id, row);
    promise_answer.discardData(self, &settled, origin_peer);
}
