//! Each enrolled session can occupy one FLUSH and one CLOSE in the Host
//! FIFO. Moving a notice between reserved and queued never changes the
//! capacity needed. Only enrollment and release change that commitment.

const std = @import("std");
const engine = @import("engine");
const host = @import("../host.zig");
const Host = host.Host;
const Tag = enum { flush, close };

pub const Notices = struct {
    /// Exact count of occupied seats belonging to live sessions.
    queued: usize = 0,
    /// Released notices since the last sweep. Pops may lower the number
    /// still present, so this only decides when a sweep is worth its cost.
    retired: usize = 0,

    pub fn owed(self: Notices, sessions: usize) usize {
        return 2 * sessions - self.queued;
    }
};

fn setPending(session: *host.HostSession, comptime tag: Tag, comptime value: bool) bool {
    const pending = switch (tag) {
        .flush => &session.control.flush_action_pending,
        .close => &session.control.close_action_pending,
    };
    if (pending.* == value) return false;
    pending.* = value;
    return true;
}

pub fn post(self: *Host, comptime tag: Tag, handle: engine.PeerHandle) void {
    const session = self.sessions.get(handle) orelse return;
    if (!setPending(session, tag, true)) return;
    self.actions.pushReserved(switch (tag) {
        .flush => .{ .flush = handle },
        .close => .{ .close = handle },
    });
    self.notices.queued += 1;
}

/// A released generation cannot clear a replacement session's notice.
pub fn take(self: *Host, comptime tag: Tag, handle: engine.PeerHandle) bool {
    const session = self.sessions.get(handle) orelse return false;
    const cleared = setPending(session, tag, false);
    std.debug.assert(cleared);
    self.notices.queued -= 1;
    return true;
}

/// The session has left the directory. A live action at the front can
/// delay a drain indefinitely. Ordinary releases pay for one stable pass
/// per half queue of retired notices. Rollback retracts its notices now.
pub fn retire(self: *Host, session: *const host.HostSession, why: enum { release, rollback }) void {
    const flush: usize = @intFromBool(session.control.flush_action_pending);
    const n = flush + @intFromBool(session.control.close_action_pending);
    if (n == 0) return;
    self.notices.queued -= n;
    self.notices.retired += n;
    const rows = self.actions.unpoppedMut();
    if (why == .release and self.notices.retired * 2 < rows.len) return;
    self.notices.retired = 0;

    var kept: usize = 0;
    for (rows, 0..) |*row, i| {
        switch (row.*) {
            .flush, .close => |handle| if (!self.sessions.contains(handle)) continue,
            else => {},
        }
        if (kept != i) rows[kept] = row.*;
        kept += 1;
    }
    if (kept != rows.len) self.actions.discardUnpopped(kept, rows.len - kept);
}
