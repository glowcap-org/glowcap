//! The per-peer composition link a `Node` installs.
//!
//! A Peer owns one CapTP session. The link names the Node the Peer joined and
//! the handle the Node knows it by, so the Peer reaches the Node's
//! cross-session facilities: outbound capability-route lowering, Host-local
//! object projection, live gifter lookup, authority-neutral parked-withdraw
//! scheduling, and V1 compatibility count issuance. The Node is the one
//! implementation, so each facility is a direct call.

const std = @import("std");
const codec = @import("codec");
const model = @import("model");
const session = @import("session");
const bootstrap = @import("bootstrap.zig");
const passable = @import("node/passable.zig");
const node_mod = @import("node.zig");
const Node = node_mod.Node;
const Internal = node_mod.Internal;
const PeerHandle = @import("peer_handle.zig").PeerHandle;
const OutboundAdmission = @import("peer/outbound/budget.zig").Admission;

pub const LoweringError = error{RouteNotLowerable};
/// A staged batch encodes its carrier when it finishes (ADR-0064), so the
/// encoder's refusals join the staging set.
pub const OutboundStagingError = std.mem.Allocator.Error || session.Error || codec.dispatch.EncodeError || error{
    RouteNotLowerable,
    QueueCapExceeded,
    CapabilitySpaceExhausted,
    OutboundBackpressure,
    OutboundTooLarge,
    MalformedView,
    ExportRangeExhausted,
    ProxyRecipientCapExceeded,
    PeerGone,
    SessionNotOpen,
};
pub const HandoffCountError = error{HandoffCountExhausted};
pub const PromiseShorteningError = std.mem.Allocator.Error || error{UnexpectedMessage};

/// Scheduler-only identity for one gift dependency. The BLAKE3 tag keeps
/// partner-chosen gift ids out of the Node's coordination tables while the
/// gifter PeerHandle preserves session scope. This is never capability authority:
/// the exact signed give and exact registry key are checked again at withdraw,
/// so a digest collision can only cause an extra bounded wake.
pub const HandoffDependency = struct {
    gifter: PeerHandle,
    gift_tag: [16]u8,

    pub fn init(gifter: PeerHandle, gift_id: []const u8) HandoffDependency {
        var gift_tag: [16]u8 = undefined;
        std.crypto.hash.Blake3.hash(gift_id, &gift_tag, .{});
        return .{ .gifter = gifter, .gift_tag = gift_tag };
    }
};

/// The gift groups whose dependency changed, in no order. The Node keeps one
/// set for its waiter groups and each Peer one for its parked withdraw groups.
/// Every group reserves its seat when admitted and holds its own seat index,
/// so marking never allocates and unmarking takes constant time.
pub const HandoffChanges = struct {
    marked: std.ArrayList(HandoffDependency) = .empty,

    pub const empty: HandoffChanges = .{};

    /// The seat index of a group that is not marked.
    pub const unmarked = std.math.maxInt(usize);

    /// The group that took the freed seat. Its owner stores the new index.
    pub const Moved = struct { dependency: HandoffDependency, seat: usize };

    pub fn deinit(self: *HandoffChanges, allocator: std.mem.Allocator) void {
        self.marked.deinit(allocator);
        self.* = .empty;
    }

    /// Hold one seat for each of `groups` admitted groups.
    pub fn reserve(self: *HandoffChanges, allocator: std.mem.Allocator, groups: usize) std.mem.Allocator.Error!void {
        try self.marked.ensureTotalCapacity(allocator, groups);
    }

    /// Mark the group whose seat index is `seat`. A marked group stays as it is.
    pub fn mark(self: *HandoffChanges, seat: *usize, dependency: HandoffDependency) void {
        if (seat.* != unmarked) return;
        std.debug.assert(self.marked.items.len < self.marked.capacity);
        seat.* = self.marked.items.len;
        self.marked.appendAssumeCapacity(dependency);
    }

    /// Unmark the group of `dependency`, whose seat index is `seat`. Returns
    /// the group moved into the freed seat, whose owner must store `Moved.seat`.
    pub fn unmark(self: *HandoffChanges, seat: *usize, dependency: HandoffDependency) ?Moved {
        if (seat.* == unmarked) return null;
        const freed = seat.*;
        seat.* = unmarked;
        std.debug.assert(std.meta.eql(self.marked.swapRemove(freed), dependency));
        if (freed == self.marked.items.len) return null;
        return .{ .dependency = self.marked.items[freed], .seat = freed };
    }

    /// How many groups are marked.
    pub fn count(self: *const HandoffChanges) usize {
        return self.marked.items.len;
    }

    /// Any one marked dependency, without unmarking it.
    pub fn any(self: *const HandoffChanges) ?HandoffDependency {
        return self.marked.last();
    }
};

/// How a provisional window closed: its committed sends are kept, or
/// retracted and withdrawn newest first.
pub const ProvisionalClose = enum { keep, retract };

pub const NodeServices = struct {
    node: *Node,
    peer_handle: PeerHandle,

    /// Where a Peer keeps its Node services. It is two words, where an
    /// optional `NodeServices` takes a third for its tag, and every live
    /// session pays for a Peer's size.
    pub const Slot = struct {
        node: ?*Node = null,
        /// Read only while `node` is set.
        peer_handle: PeerHandle = .from(0),

        /// A Peer no Node has adopted.
        pub const none: Slot = .{};

        pub fn of(node: *Node, peer_handle: PeerHandle) Slot {
            return .{ .node = node, .peer_handle = peer_handle };
        }

        /// The services, or null for a Peer no Node has adopted.
        pub fn get(self: Slot) ?NodeServices {
            return .{ .node = self.node orelse return null, .peer_handle = self.peer_handle };
        }
    };

    /// Node-wide gate for the outbound token walk only: set once the node
    /// mints its first capability route (ADR-0026), so a peer that never sees
    /// a route skips the recursive walk for one bool load.
    pub fn loweringActive(self: NodeServices) bool {
        return self.node.route_lowering_active;
    }

    pub fn lower(self: NodeServices, reference: model.Reference) LoweringError!model.Reference {
        return Node.lowerForConn(self.node, self.peer_handle, reference);
    }

    /// Transfer an owned semantic payload into Node staging when one of its
    /// Passable values needs cross-session projection. `true` means the Node
    /// adopted the complete payload. `false` leaves it with the caller.
    pub fn stageOutbound(self: NodeServices, outbound: *passable.Outbound, inventory: session.Inventory, asked: OutboundAdmission) OutboundStagingError!bool {
        return Internal.stageOutbound(self.node, self.peer_handle, outbound, inventory, asked);
    }

    /// Withdraw the staged carrier and return any answer its turn must break.
    pub fn stagedWithdrawn(self: NodeServices, batch: passable.BatchId) ?session.OutboundAnswerTarget {
        return Internal.stagedWithdrawn(self.node, self.peer_handle, batch);
    }

    /// The Peer's provisional window closed (ADR-0058), after the Peer kept
    /// or retracted its own rows. The Node keeps or withdraws what the
    /// window's sends committed beyond them.
    pub fn provisionalClosed(self: NodeServices, outcome: ProvisionalClose) void {
        Internal.provisionalClosed(self.node, self.peer_handle, outcome);
    }

    pub fn localObjectProjection(self: NodeServices) ?bootstrap.gifts.LocalObjectProjection {
        return self.node.localObjectProjection();
    }

    pub fn gifterSessionResolver(self: NodeServices) ?bootstrap.gifts.GifterSessionResolver {
        return self.node.gifterSessionResolver();
    }

    pub fn pendingWithdrawAdded(self: NodeServices, dependency: HandoffDependency) std.mem.Allocator.Error!void {
        try Internal.addHandoffWaiter(self.node, self.peer_handle, dependency);
    }

    pub fn pendingWithdrawRemoved(self: NodeServices, dependency: HandoffDependency) void {
        Internal.removeHandoffWaiter(self.node, self.peer_handle, dependency);
    }

    pub fn giftDeposited(self: NodeServices, gift_id: []const u8) void {
        Internal.markHandoffChanged(self.node, HandoffDependency.init(self.peer_handle, gift_id));
    }

    pub fn sessionClosed(self: NodeServices) void {
        Internal.sessionClosed(self.node, self.peer_handle);
    }

    /// Ask whoever drives this Node to visit the session: it closed itself,
    /// or work reached it from a turn that is not its own.
    /// `Peer.requestVisit` calls this once per wait. It cannot fail or lose
    /// the request: registration reserved a seat for every live Peer.
    pub fn queueVisit(self: NodeServices) void {
        self.node.visits.push(&self.node.peers, self.peer_handle);
    }

    /// An inbound answer a Host capability promise subscribes to has settled
    /// (ADR-0068). Publishes on the seat the subscription promised.
    pub fn answerSettled(self: NodeServices, promise: u64) void {
        self.node.publishPromiseSettled(promise);
    }

    /// Reserve the action seat the relief edge of a pressure latch takes
    /// (`Peer.latchOutboundRelief`).
    pub fn reserveRelief(self: NodeServices) error{OutOfMemory}!void {
        try Internal.reserveRelief(self.node);
    }

    /// The latched Peer fell under its budget. Queues its `.flush` on the
    /// reserved seat.
    pub fn outboundRelieved(self: NodeServices) void {
        Internal.queueRelief(self.node, self.peer_handle);
    }

    /// The latched Peer leaves the Node. Gives its seat back.
    pub fn releaseRelief(self: NodeServices) void {
        Internal.releaseRelief(self.node);
    }

    pub fn prepareV1EmittedHandoffCount(self: NodeServices) HandoffCountError!bootstrap.gifts.PreparedHandoffCount {
        return Internal.prepareV1HandoffCount(self.node);
    }

    pub fn preparePromiseShortening(self: NodeServices, source: u64, target: u64) PromiseShorteningError!void {
        return Internal.prepareProxyPromiseShortening(self.node, self.peer_handle, source, target);
    }

    pub fn commitPromiseShortening(self: NodeServices, source: u64, target: u64, target_listener: u64, converges: bool) void {
        Internal.commitProxyPromiseShortening(self.node, self.peer_handle, source, target, target_listener, converges);
    }

    /// The promise at `source` shortened onto a promise of this side, and
    /// its settlement arrives on `listener` instead of the listener the
    /// proxy sent. The proxy answers to `listener` from here on.
    pub fn retargetPromiseListener(self: NodeServices, source: u64, listener: u64) void {
        Internal.retargetProxyListener(self.node, self.peer_handle, source, listener);
    }

    pub fn transportProfile(self: NodeServices, transport: []const u8) ?model.transport.Metadata {
        return Internal.transportProfile(self.node, transport);
    }
};
