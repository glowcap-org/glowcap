//! Which session a promise's settlement waits on when outbound pressure
//! refuses it (ADR-0017).
//!
//! A partner that is owed the settlement can be full, and so can the home of a
//! promise the settled value names, because telling the partner about that
//! promise sends its home a listen. The refusal is one error for both. Only a
//! session at its waterline refuses, so the sessions one step writes to, read
//! against their own waterlines, name the refuser.

const engine = @import("engine");
const model = @import("model");

const capability = @import("../capability.zig");
const capability_promise = @import("../capability_promise.zig");
const host_mod = @import("../host.zig");
const pump_parked = @import("../host/pump/parked.zig");
const settled_data = @import("settled_data.zig");
const value_mod = @import("../value.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

/// Leave the rest of promise `id`'s settlement waiting on the session that
/// refused a step of it. `carrier` is the session the step writes to, if the
/// step names one, and `named` holds the values the step lowers onto it.
///
/// A step that writes several frames can reach a waterline with its own first
/// frames, which its rollback takes back. No session is full then, and the
/// step waits on each one with output queued. When none has any, no session's
/// room would bring the work back, so the refusal returns to the pump, which
/// keeps the action.
pub fn wait(
    self: *Host,
    id: capability.PromiseId,
    carrier: ?engine.PeerHandle,
    named: []const value_mod.Value,
) error{ OutOfMemory, OutboundBackpressure }!void {
    for ([_]Search.Line{ .full, .queued }) |line| {
        var search: Search = .{ .host = self, .id = id, .line = line, .room = .forSend(self) };
        if (carrier) |peer_handle| try search.visitSession(peer_handle);
        // A full carrier refuses again whatever the homes do.
        if (search.found and line == .full) return;
        for (named) |*value| try search.visitValue(value);
        if (search.found) return;
    }
    return error.OutboundBackpressure;
}

const Search = struct {
    host: *Host,
    id: capability.PromiseId,
    line: Line,
    /// The bound the lowering itself read the values under.
    room: settled_data.Room,
    /// Settled promises read through on the path to the current value.
    depth: usize = 0,
    found: bool = false,

    const Line = enum { full, queued };

    fn visitSession(self: *Search, peer_handle: engine.PeerHandle) error{OutOfMemory}!void {
        const session = self.host.sessions.get(peer_handle) orelse return;
        if (!session.wireLive()) return;
        const refuses = switch (self.line) {
            .full => session.outboundAtWaterline(),
            .queued => session.served.hasOutbound(),
        };
        if (!refuses) return;
        try pump_parked.awaitRoom(self.host, peer_handle, self.id);
        self.found = true;
    }

    fn visitValue(self: *Search, value: *const value_mod.Value) error{OutOfMemory}!void {
        value.forEachCapability(self, visitCapability) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // tolerant: the lowering refuses such a value before it reaches
            // what lies deeper, so nothing there was the refuser.
            error.ValueTooDeep => {},
        };
    }

    /// A promise that settled to data is lowered as that data, so the search
    /// reads through it, as deep as one value may nest.
    fn visitCapability(self: *Search, ref: capability.Ref) error{OutOfMemory}!void {
        const end = capability_promise.chainEnd(self.host, ref) orelse return;
        switch (self.host.capabilities.resolve(end.ref) orelse return) {
            .local => {},
            .remote => |remote| try self.visitSession(remote.peer_handle),
            .deferred => |inner| {
                const data = capability_promise.settledData(self.host, inner) orelse return;
                if (self.depth == model.max_value_depth) return;
                // tolerant: the lowering spent the same room and read no
                // further, so nothing past it was the refuser.
                self.room.read(data) catch return;
                self.depth += 1;
                defer self.depth -= 1;
                try self.visitValue(data);
            },
        }
    }
};
