//! Forward a queued inbound call without borrowing the sender's namespaces.
//!
//! An answer reference names the question of the peer that wrote it, and
//! CapTP has no form for naming the reader's question back to it (upstream
//! issue 168). A queued call or a reply the partner wrote cannot go back to
//! the partner with one inside, so the forwarder breaks the question it
//! would have carried instead of sending a reference that would name a
//! different question on arrival.
const model = @import("model");
const session = @import("session");
const Peer = @import("mod.zig").Peer;
const maintenance = @import("inbound_shortening.zig");

fn abandonRelease(peer: *Peer, prepared: ?maintenance.PreparedOutboundMessage) void {
    if (prepared) |release| maintenance.abandonPreparedOutboundMessage(peer, release);
}

fn prepareRelease(peer: *Peer, imports: ?[]model.ImportPosition) !?maintenance.PreparedOutboundMessage {
    const mentions = imports orelse return null;
    defer peer.allocator.free(mentions);
    var prepared = (try maintenance.prepareImportRelease(peer, mentions, .shortening)) orelse return null;
    errdefer maintenance.abandonPreparedOutboundMessage(peer, prepared);
    // A sent release is never refused at the waterline (`Peer.OutboundAdmission`).
    if (prepared.wireMessage()) |wire| prepared.reservation = try peer.reservePending(.{ .message = wire });
    return prepared;
}

/// Release exact admitted argument mentions when a queued call has no local
/// event consumer. The validation record owns provenance even after shortening
/// rewrites the argument tree. Consumes the mention slice on every outcome.
pub fn releaseArguments(peer: *Peer, imports: ?[]model.ImportPosition) !void {
    if (try prepareRelease(peer, imports)) |release|
        maintenance.commitPreparedImportRelease(peer, release);
}

/// Consume a retargeted call and its exact original import mentions. The reply
/// remains the original inbound answer. Our call has no wire answer and uses
/// our own resolver export. A collected baseline reply still executes the call.
pub fn send(peer: *Peer, message_in: model.Message, target: ?session.AnswerTarget, imports: ?[]model.ImportPosition) !void {
    var message = message_in;
    const release = prepareRelease(peer, imports) catch |err| {
        model.freeMessage(peer.allocator, message);
        return err;
    };
    errdefer abandonRelease(peer, release);
    // A reply rides only toward a target still waiting on it.
    const live: ?session.AnswerTarget = if (target) |answer|
        (if (session.ForwardedReply.targetIsLive(&peer.session_state, answer)) answer else null)
    else
        null;
    message.deliver.answer = null;
    message.deliver.resolve_me_desc = null;
    var reply: ?session.ForwardedReply = null;
    errdefer if (reply) |prepared| prepared.abandon(&peer.session_state);
    if (live) |answer| {
        const prepared = session.ForwardedReply.prepare(&peer.session_state, answer) catch |err| {
            model.freeMessage(peer.allocator, message);
            return err;
        };
        reply = prepared;
        message.deliver.resolve_me_desc = .{ .near = model.NearRef.object(prepared.resolver_export.int()) };
        // The original subscription decides which callbacks leave this peer.
        message.deliver.listen_mode = .shortening_or_settling;
    }
    // The partner's call was accepted when it was queued, under the queued
    // call byte cap, so its forward is not new work for the waterline.
    try peer.sendAdmitted(message, .completion);
    if (release) |prepared| maintenance.commitPreparedImportRelease(peer, prepared);
}

/// Settle one released resolution's batch and publish what it owed the
/// wire. The batch is a queue of its own, so at the waterline it waits for a
/// drain where a sent release would be admitted. Its size never refuses it,
/// because the partner's own sends bound it and no later attempt would be
/// smaller. A refusal leaves the settled batch intact for retry. Accounting
/// commits with frame publication. The shared GC closure
/// also spends retained shortening edges. An entry naming a row another hold
/// keeps by now stays with the table.
pub fn drainImportRelease(peer: *Peer) !bool {
    if (peer.sessionIsClosed()) return false;
    const outbox = peer.session_state.import_release_outbox orelse return false;
    const batch = outbox.head orelse return false;
    batch.settle(&peer.session_state);
    if (batch.live == 0) {
        outbox.removeHead(&peer.session_state);
        return true;
    }
    try peer.checkOutboundWaterline();
    // The batch keeps its arrays until the frame is queued, so the release is
    // read in place. Only a trailing shortening closure allocates an owned
    // extension.
    const expanded = try peer.session_state.expandSessionGcExportReleases(peer.allocator, batch.release());
    defer if (expanded) |owned| model.freeMessage(peer.allocator, .{ .gc_export = owned });
    const release = expanded orelse batch.release();
    const wire = try peer.session_state.wireRelease(peer.allocator, release);
    defer wire.deinit(peer.allocator);
    if (wire == .none) {
        peer.session_state.recordSessionImportRelease(release);
        outbox.removeHead(&peer.session_state);
        return true;
    }
    var frame = try peer.encodeOutbound(.{ .gc_export = switch (wire) {
        .all => release,
        .some => |gc_export| gc_export,
        .none => unreachable,
    } });
    errdefer frame.deinit();
    try peer.ensureOutboundCapacity(1);
    peer.session_state.recordSessionImportRelease(release);
    peer.outbound.pushAssumeCapacity(.{ .frame = frame, .owed = false });
    outbox.removeHead(&peer.session_state);
    return true;
}
