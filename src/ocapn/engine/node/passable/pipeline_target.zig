//! Local custody for an answer published with handoffs: the callable behind a
//! handoff at its root, or the capabilities behind the handoffs in its data.
//! The answer owns this cold ticket. The composition owns the actual export.
const std = @import("std");
const model = @import("model");
const session = @import("session");
const node_mod = @import("../../node.zig");
const services = @import("../../node_services.zig");
const passable = @import("../passable.zig");
const PeerHandle = @import("../../peer_handle.zig").PeerHandle;
const Node = node_mod.Node;
const Target = session.AnswerPayload.PipelineTarget;
const engine = @import("../../mod.zig");

/// The embedder binds one private export that owns an independent retain on
/// each gift's capability, in the order given. A gift at the root
/// (`Gift.slot`) is alone, and its export forwards calls to the capability.
/// Gifts nested in data are only retained there. The export has no wire
/// retains: only synthetic local delivery may reach it. Retirement arrives as
/// `release_pipeline_export`, including when the staged settlement fails.
/// Dispatch private deliveries and retirement in FIFO order. Event disposal
/// has no callable effect, so ignored retirements remain the binding owner
/// responsibility until teardown. Host supplies this composition.
pub const Projection = struct {
    pub const Result = Projected;
    pub const Gift = passable.Gift;
    ctx: ?*anyopaque,
    prepare: *const fn (?*anyopaque, PeerHandle, []const Gift) services.OutboundStagingError!Projected,
};
pub const Projected = struct { near: model.NearRef, target: u64 };

/// One cold allocation and one reserved Event seat per answer that carries a
/// handoff, and one allocation for the ids of nested gives. The AnswerPayload
/// owns it. Its final release only publishes POD.
const Ticket = struct {
    target: Target,
    peer: *engine.Peer,
    local_target: u64,

    fn retire(target: *Target) void {
        const self: *Ticket = @fieldParentPtr("target", target);
        const peer = self.peer;
        peer.events.pushReserved(.{
            .payload = .{ .release_pipeline_export = .{ .near = target.near, .target = self.local_target } },
            .codec = peer.session_state.codec,
            .captp_version = peer.session_state.captp_version,
            .allocator = peer.allocator,
        });
        peer.allocator.free(target.nested);
        peer.allocator.destroy(self);
    }
};

/// Keep the local side of every handoff `payload` publishes when it settles an
/// answer. A projected promise keeps its ordinary path, and a payload with no
/// gift has nothing to keep.
pub fn prepare(node: *Node, recipient: PeerHandle, payload: *passable.Outbound, gifts: []const passable.Gift) !?*Target {
    if (gifts.len == 0 or payload.* != .answer_settlement) return null;
    const projection = node.pipeline_projection orelse return null;
    std.debug.assert(payload.answer_settlement.payload.pipeline_target == null);
    const root = gifts[0].slot == .root;
    std.debug.assert(!root or gifts.len == 1);
    const peer = node.peer(recipient) orelse return error.PeerGone;
    try peer.events.reserve(peer.allocator);
    errdefer peer.events.cancelReservation();
    const ticket = try peer.allocator.create(Ticket);
    errdefer peer.allocator.destroy(ticket);
    const nested = try peer.allocator.alloc(session.AnswerPayload.PipelineGive, if (root) 0 else gifts.len);
    errdefer peer.allocator.free(nested);
    const projected = try projection.prepare(projection.ctx, recipient, gifts);
    ticket.* = .{
        .target = .{ .near = projected.near, .nested = nested, .retire = Ticket.retire },
        .peer = peer,
        .local_target = projected.target,
    };
    return &ticket.target;
}

/// Name each nested give by the id its handoff was minted with, once every
/// gift of the batch has one.
pub fn nameGives(target: *Target, gifts: []const passable.Gift) void {
    if (target.nested.len == 0) return;
    for (target.nested, gifts, 0..) |*give, *gift, index| give.* = .{ .id = gift.gift_id, .index = @intCast(index) };
    std.mem.sortUnstable(session.AnswerPayload.PipelineGive, target.nested, {}, struct {
        fn lessThan(_: void, a: session.AnswerPayload.PipelineGive, b: session.AnswerPayload.PipelineGive) bool {
            return std.mem.order(u8, &a.id, &b.id) == .lt;
        }
    }.lessThan);
}
