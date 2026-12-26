//! Owned Passable snapshots queued behind unresolved capability promises.
//!
//! Caller values are borrowed and the eventual destination session is not yet
//! known. This clone retains every nested Host capability while one arena owns
//! the remaining tree, giving the promise queue one rollback authority.

const std = @import("std");

const foundation = @import("foundation");
const host_mod = @import("../host.zig");
const capability = @import("../capability.zig");
const settled_data = @import("settled_data.zig");
const value_mod = @import("../value.zig");

const Host = host_mod.Host;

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
    var copy = SendCopy{
        .host = self,
        .allocator = allocator,
        .room = settled_data.Room.forSend(self),
    };
    errdefer self.releaseCapabilityRetains(copy.retained.items);
    const owned = try copy.slice(values, 0);
    return .{ .values = owned, .retained = copy.retained.items };
}

const SendCopy = struct {
    host: *Host,
    allocator: std.mem.Allocator,
    retained: std.ArrayList(capability.Ref) = .empty,
    room: settled_data.Room,

    fn slice(self: *SendCopy, values: []const value_mod.Value, depth: usize) CloneError![]value_mod.Value {
        const out = try self.allocator.alloc(value_mod.Value, values.len);
        for (out, values) |*dest, value| dest.* = try self.item(value, depth);
        return out;
    }

    fn item(self: *SendCopy, value: value_mod.Value, depth: usize) CloneError!value_mod.Value {
        return switch (value) {
            inline .bytes, .symbol, .string, .keyword => |bytes, tag| @unionInit(value_mod.Value, @tagName(tag), try self.allocator.dupe(u8, bytes)),
            .capability => |ref| blk: {
                // A send lowers a promise that settled to data as that data, at the
                // depth the capability sits, so the data must fit there.
                // A reference the Host does not hold reads as nothing here, and
                // the retain below refuses it.
                try settled_data.fits(self.host, &self.room, &value, depth);
                const owned = try self.host.capabilities.retainResolved(ref);
                errdefer _ = self.host.capabilities.release(self.host.allocator, owned, 1) catch unreachable;
                try self.retained.append(self.allocator, owned);
                break :blk .{ .capability = owned };
            },
            .@"error" => |reason| .{ .@"error" = .{
                .message = try self.allocator.dupe(u8, reason.message),
            } },
            .integers => |words| blk: {
                _ = try value_mod.itemsDepth(depth);
                break :blk .{ .integers = try self.allocator.dupe(i64, words) };
            },
            .integer, .boolean, .void, .float64 => value,
            inline .list, .set => |items, tag| @unionInit(value_mod.Value, @tagName(tag), try self.slice(items, try value_mod.itemsDepth(depth))),
            .tagged => |tagged| .{ .tagged = .{
                .tag = try self.allocator.dupe(u8, tagged.tag),
                .value = try self.slice(tagged.value, try value_mod.itemsDepth(depth)),
            } },
            .big_integer => |big| .{ .big_integer = .{
                .negative = big.negative,
                .digits = try self.allocator.dupe(u8, big.digits),
            } },
            .@"struct" => |entries| blk: {
                const child_depth = try value_mod.itemsDepth(depth);
                const out = try self.allocator.alloc(value_mod.Value.StructEntry, entries.len);
                for (entries, 0..) |entry, index| out[index] = .{
                    .key = try self.allocator.dupe(u8, entry.key),
                    .value = try self.item(entry.value, child_depth),
                };
                break :blk .{ .@"struct" = out };
            },
        };
    }
};
