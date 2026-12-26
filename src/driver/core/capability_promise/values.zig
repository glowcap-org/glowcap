//! Values held while a promise settles or a named target is fetched.
//!
//! Caller values are borrowed and the eventual destination session is not yet
//! known. This clone retains every nested Host capability while one arena owns
//! the remaining tree, giving the promise queue one rollback authority.

const std = @import("std");

const foundation = @import("foundation");
const completion = @import("../host/capabilities/completion.zig");
const host_mod = @import("../host.zig");
const capability = @import("../capability.zig");
const settled_data = @import("settled_data.zig");
const value_mod = @import("../value.zig");

const Host = host_mod.Host;
const Copier = @import("../value_copy.zig").Copier(value_mod.Value, value_mod.Value, SendRetains);

/// Everything the clone walk can refuse. The walk is recursive, so its set is
/// spelled from the non-recursive steps it takes.
const CloneError = settled_data.FitRefusal ||
    std.mem.Allocator.Error ||
    foundation.error_sets.Of(capability.Registry.retainResolved);

const Snapshot = struct {
    values: []const value_mod.Value,
    retained: []const capability.Ref,
};

/// The copy a send queues. A promise that already settled to data lowers as
/// that data at the depth it sits, so the copy also refuses data that would not
/// fit there instead of failing after the send queues. One room covers the
/// whole copy, as it covers the lowering that follows.
pub fn cloneForSend(
    self: *Host,
    allocator: std.mem.Allocator,
    values: []const value_mod.Value,
) CloneError!Snapshot {
    var retains = SendRetains{
        .host = self,
        .allocator = allocator,
        .room = settled_data.Room.forSend(self),
        .receipt = .{ .cursor = .empty },
    };
    errdefer self.releaseCapabilityRetains(retains.receipt.cursor.items);
    const owned = try (Copier{ .allocator = allocator, .owner = &retains }).values(values);
    return .{ .values = owned, .retained = retains.receipt.cursor.items };
}

/// A fetch releases its entire message at once. On copy failure the source
/// still names the acquired prefix. Only a queued promise needs a cursor
/// to resume a partial release after the source has gone away.
pub fn cloneForFetch(host: *Host, allocator: std.mem.Allocator, values: []const value_mod.Value) CloneError![]const value_mod.Value {
    var retains = SendRetains{
        .host = host,
        .allocator = allocator,
        .room = settled_data.Room.forSend(host),
        .receipt = .{ .prefix = 0 },
    };
    errdefer completion.rollbackValues(host, values, retains.receipt.prefix);
    return (Copier{ .allocator = allocator, .owner = &retains }).values(values);
}

const SendRetains = struct {
    host: *Host,
    allocator: std.mem.Allocator,
    receipt: union(enum) { cursor: std.ArrayList(capability.Ref), prefix: usize },
    room: settled_data.Room,

    pub fn retain(self: *SendRetains, value: *const value_mod.Value, depth: usize) CloneError!capability.Ref {
        // Settled data must fit at the depth where the send will lower it.
        try settled_data.fits(self.host, &self.room, value, depth);
        const owned = try self.host.capabilities.retainResolved(value.capability);
        errdefer _ = self.host.capabilities.release(self.host.allocator, owned, 1) catch unreachable;
        switch (self.receipt) {
            .cursor => |*refs| try refs.append(self.allocator, owned),
            .prefix => |*count| count.* += 1,
        }
        return owned;
    }
};
