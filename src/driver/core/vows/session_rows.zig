//! The vow rows each session holds, as two intrusive lists headed on the
//! session, so a close reads its own rows and no other session's.
//!
//! - `owned`: published rows whose `owner` is the session.
//! - `held`: rows that hold one of the session's pending operations, a
//!   resolver row owing it a deferred answer or a row forwarding its wire
//!   call.
//!
//! A row enters a list at `publishRow` or through `setOwner` and
//! `setForwarded`, which every write of those fields takes, and leaves at
//! `retireRow`. Each link sits in the row, which is its own heap block. A
//! link's `pprev` points at the head or at the previous row's `next`, so an
//! unlink needs no session and rewrites the head only when the row is first.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const settlement = @import("settlement.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const VowRow = settlement.VowRow;

pub const List = enum { owned, held };

/// One row's place on one list.
pub const Link = struct {
    next: ?*VowRow = null,
    pprev: ?*?*VowRow = null,
};

/// A row's places, one per list.
pub const Links = struct {
    owned: Link = .{},
    held: Link = .{},
};

/// A session's heads, one per list.
pub const Heads = struct {
    owned: ?*VowRow = null,
    held: ?*VowRow = null,
};

fn linkOf(row: *VowRow, comptime list: List) *Link {
    return &@field(row.links, @tagName(list));
}

/// The session whose list `list` the row belongs on, or null.
fn listPeer(row: *const VowRow, comptime list: List) ?engine.PeerHandle {
    return switch (list) {
        .owned => row.peer(),
        .held => switch (row.forwarded) {
            .local_resolver, .wire_resolver => |held| held.peer,
            .wire_answer => |source| source,
            .none, .owning => null,
        },
    };
}

pub fn link(heads: *Heads, row: *VowRow, comptime list: List) void {
    const head = &@field(heads, @tagName(list));
    const place = linkOf(row, list);
    std.debug.assert(place.pprev == null);
    place.next = head.*;
    place.pprev = head;
    if (head.*) |first| linkOf(first, list).pprev = &place.next;
    head.* = row;
}

/// Take the row off `list`. A row on no list stays as it is.
pub fn unlink(row: *VowRow, comptime list: List) void {
    const place = linkOf(row, list);
    const pprev = place.pprev orelse return;
    pprev.* = place.next;
    if (place.next) |next| linkOf(next, list).pprev = pprev;
    place.* = .{};
}

/// Link a row `publishRow` publishes onto its owning session's list. `home`
/// is that session, or null for a row no session owns.
pub fn publish(row: *VowRow, home: ?*HostSession) void {
    std.debug.assert((home == null) == (row.owner != .session));
    const session = home orelse return;
    std.debug.assert(row.owner.session == session.peer_handle);
    link(&session.vow_rows, row, .owned);
}

/// Every write of a row's `owner`. `home` is the new owning session of a
/// published row, and null for an unpublished row or an owner that is not a
/// session.
pub fn setOwner(row: *VowRow, owner: VowRow.Owner, home: ?*HostSession) void {
    unlink(row, .owned);
    row.owner = owner;
    const session = home orelse return;
    std.debug.assert(listPeer(row, .owned) == session.peer_handle);
    link(&session.vow_rows, row, .owned);
}

/// Every write of a row's `forwarded`. `holder` is the session whose
/// operation a published row now holds, and null otherwise.
pub fn setForwarded(row: *VowRow, forwarded: VowRow.Forwarded, holder: ?*HostSession) void {
    unlink(row, .held);
    row.forwarded = forwarded;
    const session = holder orelse return;
    std.debug.assert(listPeer(row, .held) == session.peer_handle);
    link(&session.vow_rows, row, .held);
}

/// Take a retiring row off both lists.
pub fn retire(row: *VowRow) void {
    unlink(row, .owned);
    unlink(row, .held);
}

/// Test builds check, where a Host verb ends, that every published row is on
/// exactly the lists its `owner` and `forwarded` name, and that each list
/// holds only such rows.
pub fn checkLists(self: *Host) void {
    if (comptime !builtin.is_test or builtin.optimize != .debug) return;
    const lists = [_]List{ .owned, .held };
    var listed: usize = 0;
    var sessions = self.sessions.valueIterator();
    while (sessions.next()) |session| inline for (lists) |list| {
        var pprev: *?*VowRow = &@field(session.*.vow_rows, @tagName(list));
        while (pprev.*) |row| {
            const place = linkOf(row, list);
            std.debug.assert(place.pprev == pprev);
            std.debug.assert(self.vows.get(row.id) == row);
            std.debug.assert(listPeer(row, list) == session.*.peer_handle);
            listed += 1;
            pprev = &place.next;
        }
    };
    var expected: usize = 0;
    var rows = self.vows.valueIterator();
    while (rows.next()) |row| inline for (lists) |list| {
        const member = listPeer(row.*, list) != null;
        std.debug.assert(member == (linkOf(row.*, list).pprev != null));
        if (member) expected += 1;
    };
    std.debug.assert(listed == expected);
}
