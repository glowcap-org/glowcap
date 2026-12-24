//! The byte-fed Host session wire: the session shell, outbound frame drain,
//! and transport-packet framing. Stream delimiting and retained-tail
//! resumption live in `session/stream_feed.zig`, and the transport-loss verbs
//! in `session/transport_close.zig`.
//!
//! This is an internal owner. Consumers reach the supported type and verbs
//! through `host.zig`. Sibling `pub` declarations provide only Zig cross-file
//! visibility and do not widen `driver.core`'s namespace.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");
const actors = @import("actors");

const host_mod = @import("../host.zig");
const served_mod = @import("../served.zig");
const vocab = @import("../vocab.zig");
const publish = @import("../publish.zig");
const host_pump = @import("pump.zig");
const promise_projection = @import("../capability_promise/projection.zig");
const stream_feed = @import("session/stream_feed.zig");

const Host = host_mod.Host;
const HostError = host_mod.HostError;
const Served = served_mod.Served;
const crypto = @import("crypto");
const sealed = @import("sealed");

/// One packet-fed CapTP session shell: a node-registered peer under a `Served`
/// serve core, minted by `Host.openDialedLocator` /
/// `Host.openAcceptedAdvertised` and freed by `Host.releaseSession`. Unlike a
/// `net.Connection`, it is the CapTP
/// partner the host routes and serves. The ABI name stays
/// `GlowcapHostSession`. The embedder writes what `takeTransportOutbound`
/// drains and feeds what it reads through `Host.feedTransportPacket` (never
/// the `Served` directly, so the host's action pump always runs).
pub const HostSession = struct {
    host: *Host,
    peer_handle: engine.PeerHandle,
    served: Served,
    /// The actual netlayer name this session was opened through. Owned by
    /// the shell. Sturdyref peer equality includes it and never infers it from
    /// a partner's signed claim.
    transport: []const u8,
    /// Owned with transport. Null on accepted sessions. An empty dial
    /// target still identifies an outbound session.
    dialed_designator: ?[]const u8,
    /// Head of the unsettled promises this session must break on release.
    /// Promise ids start at one and remain stable across table growth.
    promise_head: u64 = 0,
    /// Compact accounting, lifecycle, and intrusive queue membership for this
    /// shell. See `ControlWord`. This is operational storage, not CapTP state.
    control: ControlWord = .{},
    /// The 32-byte seed of the key this session signs with: its keyed hello,
    /// and every handoff record naming this session (ADR-0028). Held per
    /// session because session identity and durable node identity are different
    /// facts. The Host derives it from a process-fresh, domain-separated root
    /// and monotonic counter, so reconnecting cannot recreate an earlier session's
    /// key or side name.
    session_seed: [crypto.seed_bytes]u8 = undefined,
    /// The sealed byte channel this session's wire runs through (ADR-0041),
    /// or null for every unsealed session. It is one nullable pointer on the
    /// shell, with the channel itself heap-boxed only when a sealed transport
    /// is opened. Created by the open verbs in `sessions.zig`, freed with the
    /// shell.
    sealed: ?*sealed.SealedChannel = null,
    /// Transport-packet boundary semantics for this session, copied from the
    /// Host transport profile at mint time. Storing it here keeps the wire path
    /// allocation-free and lookup-free, including route-bundle dials
    /// after their selected concrete path has been opened.
    wire_framing: model.transport.WireFraming,
    /// Partner session key this shell is indexed under in `Host.partner_by_side`,
    /// set in `indexPartnerKey` (before apply writes `partnerSessionKey`).
    /// Lets `unindexSession` stay O(1) without scanning the map.
    indexed_partner_key: ?[crypto.peer_key_bytes]u8 = null,
    /// The heads of this session's vow-row lists (`vows/session_rows.zig`),
    /// so its close reads its own rows and no other session's.
    vow_rows: @import("../vows/session_rows.zig").Heads = .{},

    /// The unconsumed stream tail `Host.feedBytes` keeps between chunks: a
    /// partial frame straddling two reads, or the frames one read coalesced
    /// behind the handshake hello (feeding stops at session-open) or held by
    /// outbound pressure. Owned by the shell and freed with it. Capacity a
    /// burst grew past `stream_feed.steady_feed_tail_bytes` returns when the
    /// tail fully drains.
    ///
    /// It is the same `foundation.Spill` the `net` tier folds its parser over,
    /// which is why the boundedness ADR-0012 argues holds here too. The tiers
    /// differ only in what a drained tail keeps: a stream reader spills for an
    /// oversize frame and frees the burst, while straddling a chunk boundary is
    /// ordinary here, so this one keeps a steady size.
    feed_tail: foundation.Spill = .{},
    flow: packed struct(u8) {
        /// A complete retained frame waits for outbound to drain.
        feed_resume_pending: bool = false,
        /// Intrusive membership in Host's held answer release queue.
        releases_held: bool = false,
        /// The next wake for this session's parked fetches.
        enliven: enum(u2) { idle, ready, pressured } = .idle,
        /// The timeout verdict lives until shell release. ControlWord is
        /// full, so keep it here beside the other one-bit session facts.
        close_timed_out: bool = false,
        /// Parked Node actions went back to the queue and may not have run
        /// yet. A finishing session owes them, so it waits for the queue.
        parked_returned: bool = false,
        reserved: u2 = 0,
    } = .{},

    /// Application lifecycle above the peer's negotiating/open/closed protocol
    /// state. A released shell has no observable `closed` phase.
    pub const LifecyclePhase = enum(u2) {
        active,
        finishing,
        cancel_pending,
        terminating,

        /// Whether close has moved past finishing, so the session serves
        /// no further operation.
        pub fn condemned(self: LifecyclePhase) bool {
            return switch (self) {
                .active, .finishing => false,
                .cancel_pending, .terminating => true,
            };
        }
    };

    /// One compact control word per session. The operation ceiling is an
    /// explicit admission boundary: reaching it refuses the next operation
    /// before that operation can commit. The remaining bits are existing
    /// intrusive memberships and one-shot facts. Packing them together keeps
    /// session close inside the footprint budget.
    const ControlWord = packed struct(u32) {
        pending_operations: u24 = 0,
        phase: LifecyclePhase = .active,
        /// The Port's Vat ingress was removed by condemnation/teardown.
        ingress_cancelled: bool = false,
        /// Intrusive membership in the Host's encode-work FIFO.
        flush_pending: bool = false,
        /// Intrusive embedder-action memberships.
        flush_action_pending: bool = false,
        close_action_pending: bool = false,
        /// The live trace reported this session's open.
        trace_open_noted: bool = false,
        /// An admitted session-open operation is still pending: set beside
        /// `beginSessionOperation` when the shell enrolls, retired by
        /// `finishSessionOpen`.
        open_pending: bool = false,
    };

    pub fn lifecyclePhase(self: *const HostSession) LifecyclePhase {
        return self.control.phase;
    }

    pub fn pendingOperations(self: *const HostSession) u24 {
        return self.control.pending_operations;
    }

    pub fn isTerminating(self: *const HostSession) bool {
        return self.lifecyclePhase() == .terminating;
    }

    pub fn ingressCancelled(self: *const HostSession) bool {
        return self.control.ingress_cancelled;
    }

    /// The profile this session settled with its partner. Before the keyed
    /// handshake opens, the session fields still carry negotiation inputs and
    /// are not an observable profile.
    pub fn settledProfile(self: *const HostSession) ?engine.negotiation.Negotiated {
        if (!self.sessionOpen()) return null;
        const state = self.served.port.peer.session_state;
        return .{
            .captp_version = state.captp_version,
            .codec = state.codec,
            .features = state.features,
        };
    }

    pub fn lastAbort(self: *const HostSession) ?engine.AbortInfo {
        return self.served.port.peer.lastAbort();
    }

    /// Drain one encoded outbound frame for the embedder to write, or null
    /// when the queue is empty. Owned: the caller frees the returned frame.
    /// Top-level: refused under the callback latch because the enclosing verb's
    /// unwind is still encoding, so a mid-callback drain would race it.
    ///
    /// On a sealed session (ADR-0041) what drains is wire bytes the embedder
    /// writes verbatim, with no outer framing of its own: the pending
    /// handshake message first, then each encoded frame sealed into records
    /// (the outer Syrup prefix rides inside the plaintext). Until the
    /// handshake completes, encoded CapTP frames stay queued and this returns
    /// null once the handshake bytes drain. A frame that cannot be sealed is
    /// unrecoverable (it has left the queue and no plaintext may follow),
    /// so the session is condemned without an abort echo and the caller sees
    /// `SealedChannelFailed` (or the allocation failure that forced it).
    ///
    /// A take runs no behavior and no listener. Work the taken frame makes
    /// room for is queued for the next action drain (`wakePressured`).
    pub fn takeOutbound(self: *HostSession) HostError!?foundation.Frame {
        try self.host.refuseReentry();
        // Taking bytes is what makes queued pressure actionable, so a refused
        // resume pump gets its bounded retry (see `Host.resume_pump_refused`).
        self.host.resume_pump_refused = false;
        const channel = self.sealed orelse {
            const frame = self.served.takeOutbound() orelse return null;
            self.wakePressured();
            self.traceOutboundFrame(&frame);
            return frame;
        };
        if (channel.takeWire(self.host.allocator) catch return error.OutOfMemory) |wire| return wire;
        if (!channel.isOpen()) return null;
        var frame = self.served.takeOutbound() orelse return null;
        self.wakePressured();
        self.traceOutboundFrame(&frame);
        defer frame.deinit();
        return channel.sealFrame(self.host.allocator, frame.bytes()) catch |err| {
            channel.fail();
            host_pump.condemnUnsealed(self.host, self, err);
            return if (err == error.OutOfMemory) error.OutOfMemory else error.SealedChannelFailed;
        };
    }

    /// A taken CapTP frame that leaves the session under its waterline
    /// continues what waited on that pressure (`pressureCleared`) and marks
    /// the session for the pump when anything did, the events the waterline
    /// held included (`Served.FedProgress.held`). Held stream input gets its
    /// `.flush` again. A drain reports no relief of its own
    /// (`Peer.latchOutboundRelief`), so this is its wake.
    fn wakePressured(self: *HostSession) void {
        const peer = self.served.port.peer;
        if (peer.outboundSaturated()) return;
        if (self.pressureCleared() or peer.hasEvent())
            host_pump.markDirty(self.host, self.peer_handle);
        if (!self.flow.feed_resume_pending) return;
        // A later feed may already have moved the input the cue was set for.
        self.flow.feed_resume_pending = self.inboundResumable();
        if (self.flow.feed_resume_pending) host_pump.scheduleFeedResume(self.host, self);
    }

    /// The pump found this session at its waterline. When work is parked on
    /// that pressure, latch the relief that brings the pump back
    /// (`Peer.latchOutboundRelief`). A relief clears its latch, so a session
    /// that fills again before the pump reaches it needs the latch set again.
    /// Fails with `OutOfMemory`, the session marked for the next pump.
    pub fn awaitPressureCleared(self: *HostSession) error{OutOfMemory}!void {
        if (self.flow.enliven != .pressured and !self.host.parked_node_actions.contains(self.peer_handle)) return;
        self.served.port.peer.latchOutboundRelief() catch |err| {
            host_pump.markDirty(self.host, self.peer_handle);
            return err;
        };
    }

    /// This session's outbound came under its waterline, so the work parked
    /// on it continues: the Node actions return to the queue on the seats
    /// their parking reserved (ADR-0017), and a pressured enliven is ready
    /// again. True when anything continued. The two edges that report room
    /// call it, a taken frame (`wakePressured`) and the Node's `.flush`. An
    /// ordinary pump visit does not, so an action another session's pressure
    /// refused returns once for each edge and never for each visit.
    pub fn pressureCleared(self: *HostSession) bool {
        const returned = host_pump.requeueParkedNodeActions(self.host, self.peer_handle);
        self.flow.parked_returned = self.flow.parked_returned or returned;
        const enliven_ready = self.flow.enliven == .pressured;
        if (enliven_ready) self.flow.enliven = .ready;
        return returned or enliven_ready;
    }

    /// One transport-ready packet: `prefixBytes()` followed by the owned
    /// payload. Clear byte streams carry the canonical outer Syrup byte-string
    /// prefix. Message-framed transports and sealed channels use an empty
    /// prefix. This is the sole authority for that distinction.
    pub const TransportOutbound = struct {
        payload: foundation.Frame,
        prefix: [foundation.stream_framing.prefix_buffer_bytes]u8 = undefined,
        prefix_len: usize = 0,

        pub fn prefixBytes(self: *const TransportOutbound) []const u8 {
            return self.prefix[0..self.prefix_len];
        }
    };

    pub const StreamOutbound = TransportOutbound;

    /// The next outbound frame with its outer prefix, or null when none is
    /// queued.
    pub fn takeStreamOutbound(self: *HostSession) HostError!?StreamOutbound {
        const payload = try self.takeOutbound() orelse return null;
        var outbound = StreamOutbound{ .payload = payload };
        if (self.sealed == null) {
            outbound.prefix_len = foundation.stream_framing.renderPrefix(
                &outbound.prefix,
                payload.bytes().len,
            ).len;
        }
        return outbound;
    }

    /// Resume the input this session held for outbound room, when a `.flush`
    /// is handed to an embedder that owns the drive. The C ABI's action drain
    /// calls it. The driver loop's sweep resumes its own wires, because it
    /// knows which opens have committed. Top-level, like every feed: it runs
    /// behaviors. A session still at its waterline waits for the next relief.
    /// A drain has no caller that owns a dispatch error, so any other cause
    /// ends the session with that cause recorded, and its close follows. Fails
    /// with `OutOfMemory` having kept the input for the next drain.
    pub fn resumeAtDrain(self: *HostSession) error{OutOfMemory}!void {
        if (!self.flow.feed_resume_pending or !self.canServeInput()) return;
        self.resumeHeldInput() catch |err| {
            if (!self.canServeInput()) return;
            switch (err) {
                error.OutOfMemory => {
                    self.flow.feed_resume_pending = true;
                    return error.OutOfMemory;
                },
                // tolerant: the refusal latched the relief that wakes this again.
                error.OutboundBackpressure => {},
                else => host_pump.endSession(self.host, self, err),
            }
        };
    }

    pub fn takeTransportOutbound(self: *HostSession) HostError!?TransportOutbound {
        return switch (self.wire_framing) {
            .byte_stream => self.takeStreamOutbound(),
            .message => if (try self.takeOutbound()) |payload|
                TransportOutbound{ .payload = payload }
            else
                null,
        };
    }

    /// Leave held input for the edge that makes room. A taken frame finds the
    /// cue (`wakePressured`), and a charge lowered with no frame to take brings
    /// a drain through the relief latch, as it does for refused input. A
    /// session that stays at its waterline asks for no further drain.
    fn awaitRelief(self: *HostSession) error{OutOfMemory}!void {
        self.flow.feed_resume_pending = self.hasCompleteStreamInput();
        if (!self.flow.feed_resume_pending) return;
        self.served.port.peer.latchOutboundRelief() catch return error.OutOfMemory;
    }

    /// Resume input already retained by a previous feed, without treating an
    /// empty transport packet as new input. Accepted events run first, up to
    /// the waterline, because they are older than any held bytes. Byte streams
    /// may also have a held tail. Message-framed transports never do. A
    /// pressured session (`outboundPressured`) that holds bytes a resume could
    /// move refuses `error.OutboundBackpressure` before moving any of them, as
    /// `feedBytes` does for new bytes, so the caller calls again once the
    /// outbound drains below the waterline. A resume that itself brings the
    /// session to the waterline succeeds and keeps the rest of its input held
    /// for that call.
    pub fn resumeFeed(self: *HostSession) !void {
        try self.host.refuseReentry();
        try self.host.checkSession(self);
        if (self.holdsAcceptedEvents() and !self.outboundAtWaterline())
            try stream_feed.resumeEvents(self.host, self);
        if (!self.canResumeStreamInput()) return;
        if (self.hasCompleteStreamInput() and self.outboundPressured()) return self.refusePressured();
        try self.resumeHeldInput();
    }

    /// Move the input this session holds: the plaintext tail, then a sealed
    /// channel's staged records. It stops at the opening hello and at the
    /// waterline, and a session already there moves nothing. `resumeFeed` and
    /// `resumeAtDrain` both resume through it.
    fn resumeHeldInput(self: *HostSession) !void {
        if (self.outboundPressured()) return self.awaitRelief();
        const was_open = self.served.port.peer.sessionIsOpen();
        if (self.feed_tail.isActive() or self.flow.feed_resume_pending) {
            try stream_feed.resumeFeedTail(self.host, self);
            if (!was_open and self.served.port.peer.sessionIsOpen()) return;
        }
        if (self.sealed) |channel| {
            // The tail's last frame reached the waterline with a record
            // still staged.
            if (self.outboundPressured()) return self.awaitRelief();
            if (channel.hasStagedInbound()) {
                try self.host.feedBytes(self, &.{});
                if (!was_open and self.served.port.peer.sessionIsOpen()) return;
            }
            if (self.outboundPressured()) return;
            if (was_open and self.feed_tail.isActive())
                try stream_feed.resumeFeedTail(self.host, self);
        }
    }

    /// The live trace's outbound seat, the mirror of the inbound seat in
    /// `hostBeforeServe`: every frame leaves through this drain, so a
    /// deliver's verb and wire bytes are reported here, where the encoded
    /// frame exists. A send-time fact would predate the deferred encode
    /// (no bytes to report) and would report near sends that never touch
    /// the wire. One borrowed view decode per outbound frame, paid only
    /// while a sink is installed. Non-deliver protocol traffic is skipped.
    fn traceOutboundFrame(self: *HostSession, frame: *const foundation.Frame) void {
        const host = self.host;
        if (host.trace_sink == null) return;
        const state = self.served.port.peer.session_state;
        // best-effort: tracing is observation only; a frame the tap cannot
        // decode is skipped, never the send it observes.
        const body = engine.decodeBodyView(state.codec, state.captp_version, frame.view()) catch return;
        if (body != .deliver) return;
        // best-effort: the same observation-only skip as the decode above.
        const delivery = actors.Delivery.fromArgs(body.deliver.args) catch return;
        host.traceMessage(self, true, delivery.verb, frame.bytes());
    }

    /// Whether queued outbound has reached this session's waterline, open or
    /// not. The waterline is the Peer's outbound budget, minted from the
    /// Host's `outbound_high_water_bytes`: changing Host options later affects
    /// only future sessions.
    pub fn outboundAtWaterline(self: *const HostSession) bool {
        return self.served.port.peer.outboundSaturated();
    }

    /// Refuse input for outbound pressure: latch the Peer's relief edge, so
    /// the charge that next takes it under its budget queues this session's
    /// `.flush` (`Peer.latchOutboundRelief`). Fails with `OutOfMemory`, having
    /// latched nothing, when the Node cannot reserve the flush's seat.
    pub fn refusePressured(self: *HostSession) error{ OutOfMemory, OutboundBackpressure } {
        self.served.port.peer.latchOutboundRelief() catch return error.OutOfMemory;
        return error.OutboundBackpressure;
    }

    /// Whether the session is open and its queued outbound is at its
    /// waterline. New input is refused `OutboundBackpressure` until the
    /// outbound drains.
    pub fn outboundPressured(self: *const HostSession) bool {
        return self.sessionOpen() and self.outboundAtWaterline();
    }

    /// Whether the keyed handshake has completed and the session is open.
    pub fn sessionOpen(self: *const HostSession) bool {
        return self.served.port.peer.sessionIsOpen();
    }

    /// Whether the wire still carries protocol: the session is open and not
    /// condemned, so a release or answer may still be published on it.
    pub fn wireLive(self: *const HostSession) bool {
        return self.sessionOpen() and !self.lifecyclePhase().condemned();
    }

    /// Whether the CapTP session is terminal while this byte-fed shell remains
    /// retained for final transport work and explicit release.
    pub fn sessionClosed(self: *const HostSession) bool {
        return self.served.port.peer.sessionIsClosed();
    }

    /// The key this session signs with (ADR-0028). One derivation from
    /// `session_seed`, so the hello signature and every handoff record naming
    /// this session are made by the same key, and no caller reaches for the
    /// node's durable key to stand in for it.
    pub fn sessionSecret(self: *const HostSession) crypto.SecretKey {
        return crypto.SecretKey.fromSeed(self.session_seed);
    }

    /// The Host signs its hello with this session's key. Once queued, the
    /// session owns those exact public bytes. Only a caller before the hello
    /// (including a deferred onion accept) needs to derive the pair.
    pub fn sessionPublicKey(self: *const HostSession) crypto.PeerKey {
        if (self.served.port.peer.session_state.localSessionKey()) |key|
            return crypto.PeerKey.fromSlice(key) catch unreachable;
        var secret = self.sessionSecret();
        defer std.crypto.secureZero(u8, std.mem.asBytes(&secret));
        return secret.publicKey();
    }

    /// Whether the session holds input whole enough for `resumeFeed` to move:
    /// the front of `feed_tail` is a whole, malformed, or oversize outer
    /// frame, which a resume dispatches or refuses, or a sealed session holds
    /// an opened record or a whole staged unit (ADR-0041). Such bytes already
    /// left the kernel, so no readiness wait reports them. The front of a
    /// frame whose rest has not arrived is not resumable, because the bytes
    /// that complete it raise readiness themselves. A message-framed session
    /// holds no such input. The answer comes from the session's own fields
    /// and disregards the waterline, so `resumeFeed` still refuses
    /// `error.OutboundBackpressure` while the session is pressured. The
    /// stepped runtime's sweep asks this. Accepted events are left out
    /// because the Host's own pump drives them.
    pub fn inboundResumable(self: *const HostSession) bool {
        return self.canResumeStreamInput() and self.hasCompleteStreamInput();
    }

    /// Whether the session still owes received input to the application:
    /// bytes a resume can move (`inboundResumable`), or events accepted from
    /// frames already consumed, which wait behind the outbound waterline or
    /// for the pump's next slice. The end of the partner's stream is not this
    /// session's end while it answers true. `resumeFeed` moves both.
    pub fn owesInput(self: *const HostSession) bool {
        return self.holdsAcceptedEvents() or self.inboundResumable();
    }

    /// Whether a promise that settled has yet to tell this partner, wherever
    /// that settlement waits (`promise_projection.owesSettlement`).
    pub fn owesSettlement(self: *const HostSession) bool {
        return promise_projection.owesSettlement(self.host, self);
    }

    /// Whether the Host's next drain has work to run for this session: a slice
    /// the last drain left unfinished, a Node action that returned from its
    /// parked row, or a message waiting for the gift id that drain supplies.
    /// That work can still produce output for the partner.
    pub fn owesDrive(self: *const HostSession) bool {
        return self.control.flush_pending or self.served.port.peer.blockedOnStaging() or
            ((self.flow.parked_returned or self.owesSettlement()) and self.host.node.hasAction());
    }

    /// Whether the session holds output it committed to send and has not
    /// handed to the transport: encoded frames, a message waiting for its gift
    /// id, or a settlement that outbound pressure keeps from being encoded.
    /// Answer releases waiting for a next message are not such output, and
    /// neither is an answer or a promise that has not settled yet.
    pub fn owesOutput(self: *const HostSession) bool {
        const peer = self.served.port.peer;
        return peer.hasOutbound() or peer.blockedOnStaging() or
            peer.session_state.deferredLocalPromiseSettlement() != null or
            host_pump.holdsParkedAction(self.host, self.peer_handle) or
            self.owesSettlement();
    }

    pub const discardsOutput = @import("session/transport_close.zig").discardsOutput;

    fn holdsAcceptedEvents(self: *const HostSession) bool {
        return self.canServeInput() and self.served.port.peer.hasEvent();
    }

    /// Whether held input can still reach the application. The Host shell may
    /// remain active long enough to flush a closed Peer's abort.
    pub fn canServeInput(self: *const HostSession) bool {
        return !self.lifecyclePhase().condemned() and !self.sessionClosed();
    }

    pub fn canResumeStreamInput(self: *const HostSession) bool {
        return self.wire_framing == .byte_stream and self.canServeInput();
    }

    fn hasCompleteStreamInput(self: *const HostSession) bool {
        if (self.feed_tail.isActive()) {
            const max_frame_bytes = self.served.port.peer.limits().max_frame_bytes;
            if (foundation.stream_framing.parsePrefix(self.feed_tail.bytes(), max_frame_bytes) != .incomplete) return true;
        }
        if (self.sealed) |channel| return channel.canMoveInbound();
        return false;
    }
};

/// Encode `session`'s enqueued outbound and queue its flush action. This is the public
/// entry point for the pump every host verb ends with, for an embedder (the
/// owning face, ADR-0018) that drove the served core directly with a
/// session-local verb and owes the wire the encode.
pub fn flushSession(self: *Host, session: *HostSession) !void {
    // Latch-legal like the `dirtyThenPump` it invokes: a nested
    // verb inside a listener enqueues, and the enclosing top-level verb's
    // unwind encodes, so a session verb that ends in this flush keeps working
    // from callback context.
    try self.claimOwner();
    try self.checkSession(session);
    try host_pump.dirtyThenPump(self, session.peer_handle);
}

/// Break every far vow still parked on `session`'s Vat. The partner's retained
/// abort diagnostic wins when one arrived. Otherwise `message` is used.
pub fn breakFarVows(self: *Host, session: *HostSession, message: []const u8) !void {
    try self.refuseReentry();
    try self.checkSession(session);
    const hold = self.callback_latch.hold();
    session.served.port.breakFarVows(session.served.closeReason(message));
    hold.release();
    try host_pump.finishVerb(self);
}

/// The verified session signer, its signed locator claim, and any matching
/// authenticated-channel provenance. Returned views borrow session-owned bytes
/// and remain valid until the session is released.
pub fn partnerIdentity(self: *Host, session: *HostSession) !vocab.PartnerIdentity {
    try self.claimOwner();
    try self.checkSession(session);
    const peer = session.served.port.peer;
    if (!peer.verify_partner_handshake) return error.PartnerUnverified;
    const key = peer.session_state.partnerSessionKey() orelse
        return error.HandshakeIncomplete;
    const designator = peer.session_state.partnerDesignator() orelse "";
    return .{
        .session_key = key,
        .designator = designator,
        .locator_record = peer.session_state.partnerLocatorRaw() orelse "",
        .provenance = publish.durableProvenance(peer, designator),
    };
}

/// Record the durable key proved by the realizer of `session`'s byte channel
/// (ADR-0028). This must arrive before the partner hello is applied. Repeating
/// the same evidence is idempotent and conflicting evidence is refused. A
/// realizer names an Ed25519 key alone, on every transport (ADR-0082).
pub fn bindVerifiedChannelKey(self: *Host, session: *HostSession, designator: []const u8) !void {
    try self.claimOwner();
    try self.checkSession(session);
    const named = crypto.DurableName.fromDesignator(designator) orelse
        return error.InvalidChannelKey;
    if (named.ml_dsa_fingerprint != null) return error.InvalidChannelKey;
    const key = named.ed25519;
    // A sealed channel already testified during its handshake. An embedder may
    // repeat the Ed25519 half of that fact, but cannot introduce a second
    // realizer.
    if (session.sealed != null) {
        if (session.served.port.peer.verifiedChannelName()) |existing| {
            if (existing.ed25519.eql(key)) return;
        }
        return error.ChannelKeyConflict;
    }
    const peer = session.served.port.peer;
    if (peer.session_state.partnerDesignator() != null)
        return error.HandshakeAlreadyApplied;
    if (peer.verifiedChannelName()) |existing| {
        if (!existing.ed25519.eql(key)) return error.ChannelKeyConflict;
        return;
    }
    peer.bindVerifiedChannelKey(key);
}

/// Per-session static-footprint ceiling for the byte-fed host shell. It is
/// the third per-session static allocation on the 500k `HostRuntime` path (ADR-0018),
/// beside `engine.Peer` (gated by `peer_session_struct_budget_bytes`) and the
/// completion loop's `Conn` wrapper (gated by `conn_slot_overhead_bytes`). One
/// `HostSession`, and therefore one inline `Served` Port, is minted per adopted
/// session in `mintShell`. The Vat is Host-wide and charged once per Host.
/// `engine.Peer` itself lives behind a pointer here, gated on its own. Crossing
/// this ceiling is a design event that raises the budget here
/// with the bytes justified, never a check to route around.
/// The shell holds per-session identity, lifecycle, and Port state. Answer
/// notification consumption lives on existing Session rows. The Port keeps
/// one answer cutoff for bulk breaks. Its indexed listener map costs 16 bytes
/// more than a hash map header and supports O(1) removal during a cancellable
/// bulk drain. No completed-answer map is retained. Two vow-row list heads
/// cost 16 bytes, one per list, so a session's close reads its own vow rows
/// and no other session's. The promise head uses the word saved by
/// representing the dial target as an optional slice.
pub const host_session_struct_budget_bytes = 536;
comptime {
    if (@sizeOf(HostSession) > host_session_struct_budget_bytes) @compileError(std.fmt.comptimePrint(
        "driver_core.HostSession is {d} bytes, over the {d}-byte per-session shell budget. " ++
            "A larger shell is a withdrawal from the 500k footprint budget. Raise the constant deliberately, with the bytes justified.",
        .{ @sizeOf(HostSession), host_session_struct_budget_bytes },
    ));
}

// ── The byte pump ────────────────────────────────────────────────────────
