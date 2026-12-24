//! The transport-loss verbs of a byte-fed Host session: retiring the session
//! when its adapter reports the byte channel gone, and the verdict on received
//! input that retirement discards.
//!
//! This is an internal owner. Consumers reach these verbs through `host.zig`.

const std = @import("std");

const foundation = @import("foundation");
const engine = @import("engine");

const host_mod = @import("../../host.zig");
const host_pump = @import("../pump.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

/// Apply the core-owned terminal consequences of an adapter-observed physical
/// transport loss. The adapter reports the fact. The Host seals admission,
/// retires routing authority, breaks pending work, and queues the idempotent
/// close notification here.
///
/// Retirement discards input the session still owes (`HostSession.owesInput`).
/// Unless the application asked for the close, `ReceivedInputDiscarded` is then
/// the session's recorded failure and is returned once the session is retired.
/// A repeated report returns it again, so a caller that lost the first answer
/// learns the same outcome.
pub fn transportClosed(self: *Host, session: *HostSession, message: []const u8) !void {
    try self.refuseReentry();
    try self.checkOwnedSession(session);
    const peer = session.served.port.peer;
    if (self.lifecyclePhase() == .active and session.lifecyclePhase() == .active and session.owesInput())
        peer.recordFailure(error.ReceivedInputDiscarded);
    if (!discardedInput(peer)) return retireTransport(self, session, message);
    retireTransport(self, session, message) catch |err| peer.recordSecondaryFailure(err);
    return error.ReceivedInputDiscarded;
}

/// Whether this session's recorded failure is the input a transport close
/// discarded. Only `transportClosed` records that cause.
fn discardedInput(peer: *const engine.Peer) bool {
    const recorded = peer.lastAbort() orelse return false;
    return std.mem.eql(u8, recorded.error_name, @errorName(error.ReceivedInputDiscarded));
}

/// `transportClosed` for the driver, which reports how the stream ended itself.
pub fn retireTransport(self: *Host, session: *HostSession, message: []const u8) !void {
    try self.refuseReentry();
    try self.checkOwnedSession(session);
    const hold = self.callback_latch.hold();
    var first_error: ?(foundation.error_sets.Of(host_pump.retireTransportClosed) ||
        foundation.error_sets.Of(host_pump.finishVerb)) = null;
    host_pump.retireTransportClosed(self, session, session.served.closeReason(message)) catch |err| {
        first_error = err;
    };
    hold.release();
    host_pump.finishVerb(self) catch |err| {
        if (first_error == null) first_error = err;
    };
    if (first_error) |err| return err;
}
