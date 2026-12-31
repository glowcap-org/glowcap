//! Stable identities and retained state for multiplexed transport runtimes.

const std = @import("std");
const net = @import("net");
const lifecycle = @import("lifecycle.zig");

/// One resident runtime, stored once no matter how many profiles it realizes.
/// Registration validates and caches the readiness descriptor. Request and
/// listener ids are minted inside this provider-local namespace.
pub const Registered = struct {
    resident: net.MultiplexedResident,
    readiness_fd: i32,
    next_request: usize = 1,
    next_listener_route: usize = 1,
    shutdown: Shutdown = .none,
};

/// What a closing runtime owes one resident's `shutdown` verb. `none` is a
/// resident the caller lends, which the runtime never ends, or one that
/// declares no verb. A provider package's resident starts `owed`.
pub const Shutdown = enum { none, owed, pending, settled };

/// One host-minted resident dial awaiting its matching connect record.
pub const DialWait = struct { ready: bool = false };
/// A request id is scoped to its resident runtime.
pub const RequestKey = struct { resident: usize, request: usize };
/// A connection id is scoped to its resident runtime.
pub const ConnectionKey = struct { resident: usize, conn: usize };
/// An accept route id is scoped to its resident runtime.
pub const ListenerKey = struct { resident: usize, route: usize };

pub const Listener = struct {
    listener: net.MultiplexedResident.Listener,
    transport: []const u8,
    observation: lifecycle.SessionAcceptObservation,
};

/// A failed adoption may have to remember a pending close even when the
/// allocator just refused the handshake. Keep the first key inline. Only
/// overlapping claims or closes need the table.
pub const ClosingClaims = struct {
    first: ?ConnectionKey = null,
    more: std.AutoHashMapUnmanaged(ConnectionKey, void) = .empty,
    reserved: u32 = 0,

    pub fn deinit(self: *ClosingClaims, allocator: std.mem.Allocator) void {
        std.debug.assert(self.reserved == 0 and self.count() == 0);
        self.more.deinit(allocator);
    }

    pub fn count(self: *const ClosingClaims) usize {
        return @as(usize, self.more.count()) + @intFromBool(self.first != null);
    }

    /// A provider or observer can reenter before we know the connection id.
    pub fn reserve(self: *ClosingClaims, allocator: std.mem.Allocator) !void {
        const spill = self.reserved + @as(u32, @intFromBool(self.first != null));
        if (spill != 0) try self.more.ensureUnusedCapacity(allocator, spill);
        self.reserved += 1;
    }

    pub fn release(self: *ClosingClaims) void {
        std.debug.assert(self.reserved != 0);
        self.reserved -= 1;
    }

    pub fn remember(self: *ClosingClaims, key: ConnectionKey) void {
        std.debug.assert(self.reserved != 0);
        if (self.contains(key)) return;
        if (self.first == null) {
            self.first = key;
        } else {
            self.more.putAssumeCapacity(key, {});
        }
    }

    pub fn contains(self: *const ClosingClaims, key: ConnectionKey) bool {
        if (self.first) |first| if (std.meta.eql(first, key)) return true;
        return self.more.contains(key);
    }

    pub fn remove(self: *ClosingClaims, key: ConnectionKey) void {
        if (self.first) |first| if (std.meta.eql(first, key)) {
            self.first = null;
            return;
        };
        std.debug.assert(self.more.remove(key));
    }
};
