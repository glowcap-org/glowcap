//! Outbound pressure fixtures: a held reservation that parks a Peer at its
//! waterline, pending sends that fill its budget, a settlement the partner is
//! owed that waits behind them, and the transport's side of draining encoded
//! frames.
//!
//! Test support, not a production module. A test that wants pressure holds a
//! reservation or fills the budget, and sets no budget smaller than the
//! carriers it then sends.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;

/// Bytes `hold` reserves, and the budget it sets, on a Peer whose own budget is
/// larger. Every carrier a test sends while it holds is far smaller (the
/// largest is a 512-byte filler argument, about 600 bytes encoded), so each
/// fits the budget and is refused on the waterline alone.
const hold_charge: usize = 1 << 20;

/// Outbound pressure a test releases by hand.
pub const Hold = struct {
    peer: *engine.Peer,
    reservation: engine.Peer.PendingReservation,
    budget: usize,

    /// Cancel the reservation and restore the budget `hold` found.
    pub fn release(self: Hold) void {
        self.peer.cancelPendingReservation(self.reservation);
        self.peer.outbound_budget = self.budget;
    }
};

/// Reserve one large charge and set the budget to that charge, so the Peer sits
/// at its waterline however much is drained or encoded while it is held. The
/// reservation is taken as a completion, so a Peer already at its waterline
/// can be held there through a drain. A Host session's budget is its
/// configured high water, so the charge never exceeds it and the budget stays
/// what the Host set.
/// Producers are refused until `release`.
pub fn hold(peer: *engine.Peer) !Hold {
    const budget = peer.outbound_budget;
    const charge = @min(hold_charge, budget);
    const reservation = try peer.reservePendingCharged(charge, .completion);
    peer.outbound_budget = charge;
    return .{ .peer = peer, .reservation = reservation, .budget = budget };
}

const filler_bytes: [512]u8 = @splat('f');

/// One send the partner's import `import` receives.
pub fn filler(comptime import: u64) model.Message {
    return .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(import) },
        .args = &.{.{ .bytes = &filler_bytes }},
    } };
}

/// Release every encoded frame, as a transport that wrote them would.
pub fn drainFrames(peer: *engine.Peer) usize {
    var drained: usize = 0;
    while (peer.takeOutbound()) |frame_value| : (drained += 1) {
        var frame = frame_value;
        frame.deinit();
    }
    return drained;
}

/// Queue two `filler(import)` sends as pending carriers and size the budget so
/// they alone hold the waterline closed. Admission checks the waterline before
/// it adds a charge, so two sends of more than half the budget each are
/// admitted.
pub fn fillBudget(peer: *engine.Peer, comptime import: u64) !void {
    try peer.sendBorrowed(filler(import));
    peer.outbound_budget = 2 * peer.pending_send_bytes - 1;
    try peer.sendBorrowed(filler(import));
    try std.testing.expect(peer.pending_send_bytes >= peer.outbound_budget);
}

/// A projection the partner holds, as after its near-promise rewrite crossed
/// the wire in a fulfill (an inbound `<desc:export>` requires wireHeld > 0).
pub fn allocateHeldProjection(peer: *engine.Peer) !session.Session.LocalPromiseProjection {
    const projection = try peer.session_state.allocateLocalPromiseProjection();
    peer.session_state.exports.retain(projection.export_position);
    return projection;
}

pub fn installListener(peer: *engine.Peer, answer: model.AnswerName, listener: u64, mode: model.ListenMode) !void {
    try peer.session_state.retainImportForSession(.from(listener));
    try peer.session_state.installListenerNamed(answer, .{
        .listener = model.FarRef.object(listener),
        .mode = mode,
    });
}

pub fn settle(peer: *engine.Peer, target: session.AnswerTarget, resolution: model.Resolution) !void {
    try peer.settleAnswerTargetGuaranteed(target, resolution);
}

/// Fill the budget with sends to import 5 and settle a projection the partner
/// listens to on import 9 with `value`, so its settlement waits as a deferred
/// carrier behind them. The partner's later frames are the sends, then the
/// listener's fire and release.
pub fn deferSettlement(peer: *engine.Peer, value: []const u8) !void {
    const projection = try allocateHeldProjection(peer);
    try installListener(peer, projection.answer_name, 9, .settling_only);
    try peer.session_state.registerImport(.from(5));
    try fillBudget(peer, 5);
    try settle(peer, projection.answer_target, .{ .fulfill = .{ .bytes = try peer.allocator.dupe(u8, value) } });
    try std.testing.expectEqual(@as(usize, 1), peer.session_state.local_promises.?.deferred.items.len);
}
