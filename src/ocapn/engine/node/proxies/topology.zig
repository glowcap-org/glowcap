//! Promise-proxy topology and shortening across live Node peers.
//!
//! One home row owns one home listener and every recipient escrow, keyed by
//! the promise's current wire position on its home. The listener's consumer
//! holds that import row (`ImportTable.hold`), so the home cannot reuse the
//! position while the row lives, and a shortening moves the row to its target
//! (`commitShortening`). The listener index is an alias into the row, never
//! an independent lifecycle authority.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const session = @import("session");
const actions = @import("../actions.zig");
const node_mod = @import("../../node.zig");
const membership = @import("../peers/membership.zig");
const row_chain = @import("../peers/row_chain.zig");

const Node = node_mod.Node;
const PeerHandle = @import("../../peer_handle.zig").PeerHandle;

/// The most recipients one promise admits. A shortening merges rows, so a
/// row can hold the recipients of every promise in its chain.
pub const max_recipients: usize = 1_024;

/// How a recipient relates to the provisional window of its session.
pub const WindowStanding = enum(u8) {
    /// Linked while no window was open, or its window has closed.
    outside,
    /// Linked in the open window by a send the window retracts if its turn
    /// fails.
    retractable,
    /// Linked in the open window by a commit the window's outcome leaves
    /// standing.
    stays,
};

/// One recipient of an introducing-session foreign-promise proxy: the local
/// promise projection the recipient session minted for it. `target` carries
/// the projection's answer stamp, so a release and reuse of the export
/// between enroll and fire makes the fire moot instead of mis-settling.
pub const Recipient = struct {
    peer: PeerHandle,
    export_position: model.ExportPosition,
    target: session.AnswerTarget,
    /// Admission escrow for the one terminal break this recipient is owed.
    /// Once the home fire is consumed, allocator pressure must not leave the
    /// projected promise pending forever.
    failure_reason: ?[]u8,
    /// This recipient's place on its session's chain.
    chain: RecipientLinks = RecipientChain.unlinked,
    /// This recipient's relation to its session's open window, set when it
    /// is linked. A chain links every new row at its head, so the rows of an
    /// open window are a prefix of the chain.
    window: WindowStanding = .outside,

    pub fn releaseFailure(self: *Recipient, allocator: std.mem.Allocator) void {
        if (self.failure_reason) |reason| allocator.free(reason);
        self.failure_reason = null;
    }

    pub fn takeFailure(self: *Recipient) []u8 {
        // Admission commits every recipient with a reason. `RelayRecipient.adopt`
        // restores it before breaking a recipient, and `deinitAll` checks it first.
        const reason = self.failure_reason orelse unreachable;
        self.failure_reason = null;
        return reason;
    }
};

/// A proxied promise: its home session and its current wire position there.
/// The position is the home peer's choice, so the tables hash it under the
/// Node's secret multiplier (ADR-0037).
pub const HomeKey = struct {
    home: PeerHandle,
    wire_pos: u64,

    pub fn identityWords(self: HomeKey) [2]u64 {
        return .{ self.home.int(), self.wire_pos };
    }
};

/// One recipient, by its proxy row and its index in that row's list. Its
/// session's chain threads it.
pub const RecipientKey = struct {
    proxy: HomeKey,
    index: u32,

    /// No recipient holds this index: a session's rows together hold at
    /// most `max_recipients` for each import, and the import table is bounded.
    pub const none: RecipientKey = .{ .proxy = .{ .home = .from(0), .wire_pos = 0 }, .index = std.math.maxInt(u32) };
};

comptime {
    std.debug.assert(max_recipients < std.math.maxInt(u32));
}

/// The 8 bytes of `window` let the row itself say whether a window's close
/// must act on it, so no second list names a window's recipients. The state
/// takes one byte and the rest is padding a later flag can use.
pub const recipient_struct_budget_bytes = 112;
pub const proxy_struct_budget_bytes = 80;
comptime {
    row_chain.holdSize(Recipient, recipient_struct_budget_bytes);
    row_chain.holdSize(Proxy, proxy_struct_budget_bytes);
}

pub const RecipientLinks = row_chain.Links(RecipientKey);
pub const RecipientChain = row_chain.Chain(RecipientKey, .none);

/// The recipients on session chains: those of the proxy rows in
/// `promise_proxies`, and those of `outside`, one row just removed whose
/// recipients are being unlinked.
const Recipients = struct {
    proxies: *Proxies,
    outside_key: HomeKey = RecipientKey.none.proxy,
    outside: ?*const Proxy = null,

    pub fn links(self: Recipients, key: RecipientKey) *RecipientLinks {
        if (self.outside) |proxy| if (std.meta.eql(key.proxy, self.outside_key))
            return &proxy.recipients.items[key.index].chain;
        // Every key on a chain names a recipient of a published row.
        return &(self.proxies.getPtr(key.proxy) orelse unreachable).recipients.items[key.index].chain;
    }
};

/// Home-session listener export that receives the home `op:listen` fire.
pub const ListenerKey = struct {
    home: PeerHandle,
    listener_export: u64,

    pub fn identityWords(self: ListenerKey) [2]u64 {
        return .{ self.home.int(), self.listener_export };
    }
};

/// Armed introducing-session proxy: **one** home `op:listen`, one or more
/// recipient promise projections. On fire the Host lifts once. Each
/// recipient then materializes its independently lowered tree through Node's
/// bounded Passable transaction. Never N home listens.
pub const Proxy = struct {
    listener_export: u64,
    recipients: std.ArrayList(Recipient) = .empty,
    /// A send inside an open provisional window created this proxy, and no
    /// recipient that stays has been linked yet. Its home listen is still
    /// queued, so retracting the window's last recipient withdraws the whole
    /// proxy. A kept window clears it, and so does `appendRecipient` linking
    /// a recipient that stays whatever a window's outcome. A retraction reads
    /// it when it takes the row's last recipient.
    provisional: bool = false,
    /// This proxy's place on its home session's chain, by wire position.
    /// A partner chooses the position, so any `u64` may name a proxy and the
    /// links stay optional.
    chain: row_chain.Links(?u64) = Chain.unlinked,

    pub fn deinit(self: *Proxy, allocator: std.mem.Allocator) void {
        for (self.recipients.items) |*recipient| recipient.releaseFailure(allocator);
        self.recipients.deinit(allocator);
    }
};

pub const Proxies = foundation.identity_hash.MapOf(.wire, HomeKey, Proxy);
pub const ByListener = foundation.identity_hash.MapOf(.wire, ListenerKey, HomeKey);
fn homeKey(home: PeerHandle, wire_pos: ?u64) HomeKey {
    return .{ .home = home, .wire_pos = wire_pos.? };
}

pub const Chain = row_chain.RowChain(Proxies, "chain", ?u64, null, homeKey);

/// Publish a committed proxy, still without recipients, into reserved
/// capacity, linked on its home's chain. The home is a member.
pub fn insert(self: *Node, key: HomeKey, proxy: Proxy) void {
    std.debug.assert(proxy.recipients.items.len == 0);
    var row = proxy;
    row.chain = Chain.link(&self.promise_proxies, key.home, &membership.chainsOf(self, key.home).proxy_homes, key.wire_pos);
    self.promise_proxies.putAssumeCapacityNoClobber(key, row);
}

/// Remove one proxy row, close the gap on its home's chain, and take each
/// recipient it still holds off its session's chain.
pub fn take(self: *Node, key: HomeKey) ?Proxy {
    const removed = self.promise_proxies.fetchRemove(key) orelse return null;
    Chain.unlink(&self.promise_proxies, key.home, &membership.chainsOf(self, key.home).proxy_homes, removed.value.chain);
    const recipients: Recipients = .{ .proxies = &self.promise_proxies, .outside_key = key, .outside = &removed.value };
    // Each read follows the unlink before it, which may have rewritten this
    // row's own links.
    for (removed.value.recipients.items) |*recipient| unlinkRecipient(self, recipients, recipient);
    return removed.value;
}

/// Take a recipient off its session's chain. A session being removed drains
/// its chain after its slot has left the membership table, and `chainsOf`
/// resolves it there too.
fn unlinkRecipient(self: *Node, recipients: Recipients, recipient: *const Recipient) void {
    RecipientChain.unlink(recipients, &membership.chainsOf(self, recipient.peer).proxy_recipients, recipient.chain);
}

/// Whether the session `slot` holds has a provisional window open.
fn windowOpen(slot: *const membership.Slot) bool {
    return slot.peer.provisional.isOpen();
}

/// The window state a batch of recipients on `peer` links under. `retractable`
/// is the committer's word that a failed turn withdraws them, and any other
/// recipient linked while the session's window is open stays whatever the
/// outcome. The session is a member.
pub fn windowFor(self: *Node, peer: PeerHandle, retractable: bool) WindowStanding {
    const open = windowOpen(self.peers.getPtr(peer) orelse unreachable);
    // A turn's sends are committed while its window is open.
    std.debug.assert(open or !retractable);
    return if (retractable) .retractable else if (open) .stays else .outside;
}

/// Append a recipient to the published proxy row `key` names, into capacity
/// admission reserved, linked at the head of its session's chain under
/// `window`, which `windowFor` chose. That session is a member. A recipient
/// that stays whatever a window's outcome also ends the proxy's provisional
/// hold.
pub fn appendRecipient(self: *Node, key: HomeKey, proxy: *Proxy, recipient: Recipient, window: WindowStanding) void {
    var row = recipient;
    const slot = self.peers.getPtr(recipient.peer) orelse unreachable;
    row.window = window;
    if (window != .retractable) proxy.provisional = false;
    row.chain = RecipientChain.link(
        Recipients{ .proxies = &self.promise_proxies },
        &slot.chains.proxy_recipients,
        .{ .proxy = key, .index = @intCast(proxy.recipients.items.len) },
    );
    proxy.recipients.appendAssumeCapacity(row);
}

/// Remove the recipient at `index` of the published proxy row `key` names,
/// by swap, and return it. Closes its gap on its session's chain, then
/// re-keys the recipient the swap moves. Costs at most four lookups.
pub fn removeRecipient(self: *Node, key: HomeKey, proxy: *Proxy, index: u32) Recipient {
    const recipients: Recipients = .{ .proxies = &self.promise_proxies };
    unlinkRecipient(self, recipients, &proxy.recipients.items[index]);
    const removed = proxy.recipients.swapRemove(index);
    if (index < proxy.recipients.items.len) {
        const moved = proxy.recipients.items[index];
        RecipientChain.rekey(recipients, &membership.chainsOf(self, moved.peer).proxy_recipients, moved.chain, .{
            .proxy = key,
            .index = index,
        });
    }
    return removed;
}

/// Move every recipient of `source` onto the end of `target`, in order, into
/// capacity `prepareShortening` reserved. Both rows stay published and each
/// recipient is re-keyed as it lands, so every key on a chain names a live
/// recipient at each lookup.
fn moveRecipients(self: *Node, source: *Proxy, target_key: HomeKey, target: *Proxy) void {
    const recipients: Recipients = .{ .proxies = &self.promise_proxies };
    for (source.recipients.items) |recipient| {
        const at: RecipientKey = .{ .proxy = target_key, .index = @intCast(target.recipients.items.len) };
        target.recipients.appendAssumeCapacity(recipient);
        RecipientChain.rekey(recipients, &membership.chainsOf(self, recipient.peer).proxy_recipients, recipient.chain, at);
    }
    // The recipients and their escrows now live in `target`.
    source.recipients.items.len = 0;
}

/// Reserve what `commitShortening` needs to move the proxy of `source` to
/// `target`: room on the target's row for its recipients, or one row for the
/// move when the target has none. A merge moves recipients admission already
/// counted, so the merged row may pass `max_recipients` and then admits no
/// one new.
pub fn prepareShortening(self: *Node, home: PeerHandle, source: u64, target: u64) !void {
    const source_proxy = self.promise_proxies.getPtr(.{ .home = home, .wire_pos = source }) orelse
        return error.UnexpectedMessage;
    if (source == target) return;
    const target_proxy = self.promise_proxies.getPtr(.{ .home = home, .wire_pos = target }) orelse
        return self.promise_proxies.ensureUnusedCapacity(self.allocator, 1);
    try target_proxy.recipients.ensureUnusedCapacity(self.allocator, source_proxy.recipients.items.len);
}

/// Move the published row at `source_key` to `target_key`, which names no
/// row, into the capacity `prepareShortening` reserved. Both keys name the
/// one recipient list while each recipient and then the home chain are
/// re-keyed in place, so every key on a chain names a live occurrence at each
/// lookup and no chain changes its order.
fn moveRow(self: *Node, source_key: HomeKey, target_key: HomeKey) *Proxy {
    const home = source_key.home;
    const row = self.promise_proxies.get(source_key) orelse unreachable;
    self.promise_proxies.putAssumeCapacityNoClobber(target_key, row);
    const recipients: Recipients = .{ .proxies = &self.promise_proxies };
    for (row.recipients.items, 0..) |recipient, index|
        RecipientChain.rekey(recipients, &membership.chainsOf(self, recipient.peer).proxy_recipients, recipient.chain, .{
            .proxy = target_key,
            .index = @intCast(index),
        });
    Chain.rekey(&self.promise_proxies, home, &membership.chainsOf(self, home).proxy_homes, row.chain, target_key.wire_pos);
    // The target row owns the list now.
    std.debug.assert(self.promise_proxies.remove(source_key));
    const listener: ListenerKey = .{ .home = home, .listener_export = row.listener_export };
    (self.proxy_by_listener.getPtr(listener) orelse unreachable).* = target_key;
    return self.promise_proxies.getPtr(target_key) orelse unreachable;
}

pub fn commitShortening(
    self: *Node,
    home: PeerHandle,
    source: u64,
    target: u64,
    target_listener: u64,
    converges: bool,
) void {
    if (source == target) return;
    const source_key: HomeKey = .{ .home = home, .wire_pos = source };
    const target_key: HomeKey = .{ .home = home, .wire_pos = target };
    if (self.promise_proxies.getPtr(target_key)) |target_proxy| {
        // `prepareShortening` refused a missing source row in this same dispatch.
        moveRecipients(self, self.promise_proxies.getPtr(source_key) orelse unreachable, target_key, target_proxy);
        // Only the source list's backing allocation is left for deinit.
        var source_proxy = take(self, source_key) orelse unreachable;
        unindexProxy(self, home, &source_proxy);
        source_proxy.deinit(self.allocator);
        return;
    }

    const proxy = moveRow(self, source_key, target_key);
    if (converges and proxy.listener_export != target_listener) {
        unindexProxy(self, home, proxy);
        self.proxy_by_listener.putAssumeCapacity(.{ .home = home, .listener_export = target_listener }, target_key);
        proxy.listener_export = target_listener;
    }
}

/// Index the proxy at `source` on `home` under `listener` in place of the
/// listener it sent. The index holds one key per proxy, so the swap needs no
/// capacity. A source with no proxy row moves nothing.
pub fn retargetListener(self: *Node, home: PeerHandle, source: u64, listener: u64) void {
    const key: HomeKey = .{ .home = home, .wire_pos = source };
    const proxy = self.promise_proxies.getPtr(key) orelse return;
    unindexProxy(self, home, proxy);
    self.proxy_by_listener.putAssumeCapacity(.{ .home = home, .listener_export = listener }, key);
    proxy.listener_export = listener;
}

pub fn remove(self: *Node, key: HomeKey) void {
    var proxy = take(self, key) orelse return;
    deinitProxy(self, key, &proxy);
}

/// Take a settling proxy out of every index and release its home listener:
/// that listener fired, or its home or the Node is going away. Nothing can
/// find it while the caller walks its recipients, so no admission grows the
/// list and no session's close removes from it. The caller then frees it
/// with `deinitStorage`.
pub fn takeSettled(self: *Node, key: HomeKey) ?Proxy {
    var proxy = take(self, key) orelse return null;
    releaseHome(self, key, &proxy);
    return proxy;
}

pub fn deinitProxy(self: *Node, key: HomeKey, proxy: *Proxy) void {
    releaseHome(self, key, proxy);
    deinitStorage(self, proxy);
}

/// Release a removed proxy's home listener and drop it from the listener index.
fn releaseHome(self: *Node, key: HomeKey, proxy: *Proxy) void {
    if (self.peer(key.home)) |home_peer| {
        const listener = model.ExportPosition.from(proxy.listener_export);
        const state = &home_peer.session_state;
        const source = if (state.captp_version == .next)
            state.shorteningIncarnationForImport(.from(key.wire_pos))
        else
            null;
        const detached = if (source) |claimed| state.detachPromiseSettlingNodeConsumer(claimed, listener) else false;
        if (!detached) state.retireNodeSettlingResolver(listener);
    }
    unindexProxy(self, key.home, proxy);
}

pub fn deinitStorage(self: *Node, proxy: *Proxy) void {
    for (proxy.recipients.items) |*recipient| retireEscrow(self, recipient);
    proxy.deinit(self.allocator);
}

/// Give back a recipient's unspent escrow: the reserved action seat and the
/// reason it would have carried.
pub fn retireEscrow(self: *Node, recipient: *Recipient) void {
    if (recipient.failure_reason != null) actions.releaseProxyReservation(self);
    recipient.releaseFailure(self.allocator);
}

/// Drop a proxy's listener from the listener index.
pub fn unindexProxy(self: *Node, home: PeerHandle, proxy: *const Proxy) void {
    std.debug.assert(self.proxy_by_listener.remove(.{ .home = home, .listener_export = proxy.listener_export }));
}
