//! The sans-io session serve core (`Served`): an `actors.Port` over a borrowed
//! `engine.Peer`, the serve loop, and the byte-fed drive. It is socket-free: the
//! `driver_core` layer's I/O ban keeps it that way. The byte-fed `Host` holds
//! one per session, and `driver.HostRuntime` (in the `driver` layer) feeds
//! those from its wires (ADR-0022). `Publish` keeps an `anyerror` return set:
//! its implementors are application code unknown at this declaration.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");
const actors = @import("actors");

const gc = @import("gc.zig");
const pending_send = @import("pending_send.zig");
const vocab = @import("vocab.zig");
const Error = vocab.Error;
const Exported = vocab.Exported;

/// A hook run before the vat serves each drained event. Return true to claim
/// the event and skip the vat's serve dispatch. A hook error propagates out of
/// the driver surface that drove the serve loop.
pub const BeforeServeHook = *const fn (ctx: ?*anyopaque, served: *Served, event: *engine.Event) BeforeServeError!bool;

/// A hook's errors leave through the Host's feed verbs, so every hook answers
/// within the set of the hook the Host installs and each one stays classified.
pub const BeforeServeError = @import("host/interception.zig").BeforeServeError;

/// A drive polled an event and then could not serve it. The event is
/// already owned by (and deinitialized with) the drive, so retrying the drive
/// cannot replay it. The Host must condemn the session rather than treating
/// this as retryable allocator pressure. OOM after this boundary (local-turn
/// driving or outbound encoding) remains the ordinary retryable `OutOfMemory`.
pub const DriveError = error{EventServeOutOfMemory};

/// A loop driver's per-session setup callback: publish the objects this
/// fresh CapTP session serves (e.g. `try served.publish(vat, "name", App, .{})`). One
/// declaration shared by every loop host, so an application's publish function
/// is portable across transports.
pub const Publish = *const fn (ctx: ?*anyopaque, served: *Served, vat: *actors.Vat) anyerror!void;

/// Adapter options for a CapTP session's serve core. Stateless GC is driver
/// policy, not CapTP semantics added below the engine. Crossed-hellos is
/// host-tier serve policy: it runs in the host's `before_serve` hook, not
/// here. One thread drives one host (ADR-0022).
pub const ServeOptions = struct {
    /// Emit `op:gc-exports` / `op:gc-answers` after each inbound deliver/resolve
    /// the vat does not retain imports from.
    gc_stateless: bool = false,
    hook_ctx: ?*anyopaque = null,
    before_serve: ?BeforeServeHook = null,
};

/// The finite local-turn amplification cap every Host applies by default, so
/// one amplifying partner cannot monopolize the Vat its sessions share. A bare
/// `Served` on the byte-fed drive stays unbounded: its embedder owns the loop
/// and serves one partner, so a self-send chain there starves only that
/// partner.
pub const default_loop_local_turn_budget: usize = 4096;

/// The sans-io serve core: an `actors.Port` over one borrowed `engine.Peer`,
/// with the serve loop and the byte-fed drive. The peer is caller-owned (stable
/// address) and is borrowed here. It reads no
/// socket: a caller applies inbound frames to the peer (`Peer.recvBorrowed`),
/// drives their consequences with `driveFed`, and drains outbound with
/// `takeOutbound`, owning its own loop (ADR-0022). `HostSession.feedBorrowedCommitted`
/// is the Host's composition of the first two, and it keeps an applied frame
/// from reading as unconsumed when the drive fails. The byte-fed `Host`
/// holds one per session.
pub const Served = struct {
    port: actors.Port,
    serve_options: ServeOptions = .{},
    /// Local-turn amplification cap per drive, for fan-out embedders: a
    /// non-null budget makes `drainEvents` drive its post-batch turns through
    /// `drivePostBatch`, so one inbound message that amplifies past the budget
    /// surfaces `error.LocalTurnLimitExceeded` instead of stalling the loop
    /// that serves every other connection. Null (the default) drives
    /// unbounded, the posture of a byte-fed drive whose embedder serves one
    /// partner.
    local_turn_budget: ?usize = null,
    /// Turns consumed in the current resumable local-work epoch. `null` means
    /// no local work is being resumed. A finite Host scheduler may
    /// yield between these turns, but it must not confuse that yield with a
    /// fresh batch or reset the per-session amplification cap.
    budgeted_local_turns: ?usize = null,
    /// The partner's most recent `op:abort`, retained so a close can name the
    /// partner's actual diagnostic instead of a generic "connection closed".
    /// Bounded and inline: the message is copied into a fixed buffer, so
    /// retaining it allocates nothing and borrows nothing from the event.
    last_abort: ?PartnerAbort = null,

    /// Bounded retention of the *partner's* inbound `op:abort`: the typed kind
    /// plus the first `message_buf.len` bytes of its diagnostic. Distinct from
    /// `engine.AbortInfo`, which records this node's *local* dispatch failure.
    pub const PartnerAbort = struct {
        kind: model.AbortKind,
        message_buf: [128]u8,
        message_len: usize,
    };

    /// Bind a sans-io serve core over `peer`. The caller owns the loop and
    /// sockets, applies inbound frames to the peer and drives them with
    /// `driveFed`, and drains outbound with `takeOutbound`. `deinit` frees only this Port. The caller owns the
    /// Vat passed to the drive methods. This is the driving mode the C ABI's
    /// `libglowcap_host` and a browser ride.
    pub fn over(allocator: std.mem.Allocator, peer: *engine.Peer) Served {
        return .{ .port = actors.Port.init(allocator, peer) };
    }

    /// Tear down the Port, releasing its export-binding actor roots into
    /// `vat` (ADR-0014). Does not free the borrowed peer or shared Vat.
    pub fn deinit(self: *Served, vat: *actors.Vat) void {
        self.port.deinit(vat);
    }

    /// Borrowed view of the partner's retained `op:abort` (kind + message).
    /// The message slice points into this core's buffer.
    pub const PartnerAbortView = struct {
        kind: model.AbortKind,
        message: []const u8,
    };

    /// The partner's retained abort, or null when no `op:abort` arrived.
    pub fn partnerAbort(self: *const Served) ?PartnerAbortView {
        if (self.last_abort) |*info| return .{
            .kind = info.kind,
            .message = info.message_buf[0..info.message_len],
        };
        return null;
    }

    /// The partner's retained abort diagnostic, or null when no `op:abort`
    /// arrived. The slice points into this core's own buffer, so it stays valid
    /// as long as the core does.
    pub fn abortReason(self: *const Served) ?[]const u8 {
        if (self.partnerAbort()) |info| return info.message;
        return null;
    }

    /// Byte-fed drive with no inbound frame: dispatch queued events, run local
    /// turns, and encode outbound. Call it to flush the handshake's first
    /// `op:start-session`, or after enqueuing a host-coordinated send, so
    /// `takeOutbound` has something to drain without a read.
    pub fn driveFed(self: *Served, vat: *actors.Vat) !void {
        try self.drainEvents(vat);
        try self.port.peer.stepToIdle();
    }

    /// What one bounded continuation left for the next.
    pub const FedProgress = enum {
        drained,
        /// Work the next continuation can run now.
        more_pending,
        /// Events wait behind the outbound waterline (`nextEvent`). Only a
        /// take that makes room can move them, so running again now does nothing.
        held,
    };

    /// The next event to serve, or null when the queue is empty or outbound
    /// is at its waterline. An event's work ends in a reply that pressure
    /// never refuses (`Peer.OutboundAdmission`), so the bound on those
    /// replies is kept here, before the work runs: a queued event costs what
    /// its frame cost, and its reply is produced once there is room for it.
    /// Input stops at the same line, which bounds the queue this leaves.
    ///
    /// A session a failure ended serves nothing more. The partner has its
    /// abort, so an event still queued would run a behavior whose answer
    /// nobody hears. Its owner retires it and frees the queue.
    // Inline: both drives ask per event, and the call costs more than the tests.
    inline fn nextEvent(self: *Served) ?engine.Event {
        if (self.port.peer.failedSession() or self.port.peer.outboundSaturated()) return null;
        return self.port.peer.pollEvent();
    }

    /// Latch the Peer's relief edge for events waiting behind the waterline,
    /// and answer whether any wait. A charge that falls under the budget
    /// without a frame leaving then still wakes the session. Fails with
    /// `OutOfMemory`, having latched nothing, when the edge's seat cannot be
    /// reserved.
    fn latchHeldEvents(self: *Served) error{OutOfMemory}!bool {
        if (!self.port.peer.hasEvent() or !self.port.peer.outboundSaturated()) return false;
        try self.port.peer.latchOutboundRelief();
        return true;
    }

    /// One bounded Host continuation. It serves one queued event only when no
    /// local-work epoch is already being resumed, then drives one turn and
    /// encodes the work those operations produced. A `.more_pending` result is
    /// resumable: the Host puts this session at the dirty FIFO's tail, so
    /// siblings receive their own quantum before this session runs again.
    /// `local_turn_budget` is checked against the epoch carried here, never
    /// against the Host scheduler's unrelated quantum.
    pub fn driveFedBudgeted(self: *Served, vat: *actors.Vat) !FedProgress {
        if (self.budgeted_local_turns) |used| {
            if (self.local_turn_budget) |limit| {
                if (used >= limit) {
                    // A previous permitted turn may have committed and then
                    // failed while encoding its outbound. Preserve that turn's
                    // charge across the retry: finish encoding, but never run
                    // an extra turn before reporting the exhausted epoch.
                    const pending = try vat.driveIngressBudgeted(self.port.ingress, 0);
                    if (pending == .more_pending) {
                        try self.port.peer.stepToIdle();
                        return error.LocalTurnLimitExceeded;
                    }
                    self.budgeted_local_turns = null;
                }
            }
        }
        if (self.budgeted_local_turns == null) {
            if (self.nextEvent()) |event_value| {
                self.budgeted_local_turns = 0;
                var event = event_value;
                try self.serveTransferred(vat, &event);
            }
        }
        // A zero local-turn budget is a probe, not an implicit one-turn
        // allowance. The Vat reports pending work without consuming it, so a
        // Host can condemn the session before any local turn runs.
        const turn_budget: usize = if (self.local_turn_budget) |limit| if (limit == 0) 0 else 1 else 1;
        const turn_progress = try vat.driveIngressBudgeted(self.port.ingress, turn_budget);
        if (turn_progress == .more_pending) {
            if (turn_budget == 0) {
                try self.port.peer.stepToIdle();
                return error.LocalTurnLimitExceeded;
            }
            const used = (self.budgeted_local_turns orelse 0) + 1;
            self.budgeted_local_turns = used;
            if (self.local_turn_budget) |limit| {
                if (used >= limit) {
                    // Encode the work already committed by the turn before
                    // the caller condemns the session. The caller then adds
                    // the terminal abort through the same outbound path.
                    try self.port.peer.stepToIdle();
                    return error.LocalTurnLimitExceeded;
                }
            }
        } else {
            self.budgeted_local_turns = null;
        }
        try self.port.peer.stepToIdle();
        self.port.collectReleased(vat);
        // Encoding a deferred resolution can synthesize local pipeline
        // deliveries. Observe after stepToIdle so the Host schedules them.
        if (turn_progress == .more_pending) return .more_pending;
        if (try self.latchHeldEvents()) return .held;
        return if (self.port.peer.hasEvent()) .more_pending else .drained;
    }

    /// Drain one encoded outbound frame for the caller to write to its
    /// transport, or null when the outbound queue is empty. Owned: the caller
    /// frees the returned frame.
    pub fn takeOutbound(self: *Served) ?foundation.Frame {
        return self.port.peer.takeOutbound();
    }

    /// Whether an encoded outbound frame is queued, the cheap emptiness
    /// probe a pump reads before telling its embedder to flush.
    pub fn hasOutbound(self: *const Served) bool {
        return self.port.peer.hasOutbound();
    }

    /// Encoded outbound bytes waiting for the embedder to drain.
    pub fn queuedOutboundBytes(self: *const Served) usize {
        return self.port.peer.queuedOutboundBytes();
    }

    /// Serve one already-polled event: retain a partner abort, run the
    /// `before_serve` hook, dispatch into the vat unless the hook claimed it, then
    /// emit stateless GC only for vat-served events. This is the one per-event
    /// serve spine: a socket `step`, a completion loop, and a byte-fed feed all
    /// serve through it, so they serve identically. The `before_serve` hook is the
    /// injection point for I/O-tier serve policy (node claim, crossed-hellos). It
    /// reaches what it needs through its `ctx`, keeping this sans-io. The caller
    /// owns the event's lifetime.
    pub fn serveEvent(self: *Served, vat: *actors.Vat, event: *engine.Event) !void {
        // Retain the partner's abort diagnostic (bounded, copied) before anything
        // else sees the event, so a later close can break the far vows with the
        // partner's own words.
        if (event.kind() == .abort) self.retainAbort(event);

        const skip_serve = if (self.serve_options.before_serve) |hook|
            try hook(self.serve_options.hook_ctx, self, event)
        else
            false;
        if (!skip_serve) {
            const collection = if (self.serve_options.gc_stateless)
                try gc.Collection.prepare(self.port.peer, event)
            else
                null;
            _ = try self.port.serve(vat, event);
            if (collection) |prepared| try prepared.finish();
        }
    }

    /// The post-batch policy in one spelling: drive one inbound batch's
    /// queued local turns within `budget` (a high-fan-out Host's per-session
    /// amplification cap), and treat `.more_pending` as the runaway error the
    /// Host condemns that one session on, since a single message that
    /// amplifies past its budget must not stall or grow in memory.
    /// `drainEvents` applies it with the configured `local_turn_budget`, or
    /// unbounded when none is set.
    pub fn drivePostBatch(self: *Served, vat: *actors.Vat, budget: usize) !void {
        switch (try vat.driveIngressBudgeted(self.port.ingress, budget)) {
            .drained => self.port.collectReleased(vat),
            .more_pending => return error.LocalTurnLimitExceeded,
        }
    }

    /// Serve one event `pollEvent` transferred, then release it. There is
    /// no replay-safe queue operation after a serve hook or Port may have
    /// committed part of the event's effects, so allocation pressure during
    /// the serve is terminal for the session rather than retryable.
    fn serveTransferred(self: *Served, vat: *actors.Vat, event: *engine.Event) !void {
        defer {
            event.deinit();
            self.port.collectReleased(vat);
        }
        self.serveEvent(vat, event) catch |err| switch (err) {
            error.OutOfMemory => return error.EventServeOutOfMemory,
            else => return err,
        };
    }

    /// The blocking serve loop: serve the events the peer surfaced, up to the
    /// outbound waterline (`nextEvent`), each with its queued local turns
    /// driven to quiescence (or to `local_turn_budget`, when one is
    /// configured) and its outbound encoded, so an event's reply counts at
    /// the waterline before the next event is taken. Transport-free: a socket
    /// `step` and a byte-fed `driveFed` both drive it, so they serve
    /// identically. A loop driver may instead call `serveEvent` per event and
    /// `drivePostBatch` with its budget directly, sharing the same per-event
    /// spine.
    pub fn drainEvents(self: *Served, vat: *actors.Vat) !void {
        // A configured `local_turn_budget` caps each drive (fan-out
        // embedders). Null drives unbounded.
        const budget = self.local_turn_budget orelse std.math.maxInt(usize);
        var served = false;
        while (self.nextEvent()) |event_value| {
            var event = event_value;
            try self.serveTransferred(vat, &event);
            try self.drivePostBatch(vat, budget);
            try self.port.peer.stepToIdle();
            served = true;
        }
        _ = try self.latchHeldEvents();
        // Run any queued local turns so a local-target `send` settles through the
        // same drive that settles far sends. Nothing else calls `drive`, so a
        // queued local deliver would otherwise never fire its listener.
        if (!served) try self.drivePostBatch(vat, budget);
    }

    /// Copy an inbound `op:abort`'s kind and bounded message into `last_abort`.
    /// A message longer than the buffer is truncated. A malformed abort view is
    /// ignored, leaving any earlier retention in place.
    fn retainAbort(self: *Served, event: *const engine.Event) void {
        const body = event.view();
        const abort = switch (body.*) {
            .abort => |abort| abort,
            else => return,
        };
        var info = PartnerAbort{ .kind = abort.kind, .message_buf = undefined, .message_len = 0 };
        info.message_len = @min(abort.message.len, info.message_buf.len);
        @memcpy(info.message_buf[0..info.message_len], abort.message[0..info.message_len]);
        self.last_abort = info;
    }

    /// What a wire close breaks the far vows with: the partner's retained abort
    /// diagnostic when one arrived, else `fallback`.
    pub fn closeReason(self: *const Served, fallback: []const u8) []const u8 {
        return self.abortReason() orelse fallback;
    }

    /// Spawn a local actor at a fresh export position and return a capability
    /// to it (see `spawnAt`, the same operation in its turn-time form). The
    /// position is reserved here. The partner can address the capability only
    /// once it first marshals onto the wire, or after an explicit grant
    /// through `peer.exportObject` (ADR-0027).
    pub fn spawn(self: *Served, vat: *actors.Vat, comptime Behavior: type, initial: Behavior) !Exported {
        const position = self.port.peer.exportNextObject() catch |err| {
            vat.discardInitial(Behavior, initial);
            return err;
        };
        errdefer self.port.peer.session_state.releaseUnsharedExport(.from(position));
        const ref = try vat.spawn(Behavior, initial);
        errdefer vat.discardFreshActor(ref);
        try self.port.bindExport(vat, ref, position);
        return .{ .position = position, .ref = ref };
    }

    /// Publish an actor a partner can `fetch` by `name` (a swiss-number). Name
    /// first, matching every binding's `publish`. This is the
    /// `registerBootstrapCap`, spawn, and publish sequence. Every driver
    /// surface publishes through its `Served`, so it is defined once here.
    /// Returns the capability at its allocated export position, carrying the
    /// vat-local `ref` so the publisher can keep talking to its own actor.
    pub fn publish(self: *Served, vat: *actors.Vat, name: []const u8, comptime Behavior: type, initial: Behavior) !Exported {
        return self.publishSpawned(vat, name, struct {
            initial: Behavior,
            fn spawn(s: @This(), v: *actors.Vat) !actors.Ref {
                return v.spawn(Behavior, s.initial);
            }
            fn abandon(s: @This(), v: *actors.Vat) void {
                v.discardInitial(Behavior, s.initial);
            }
        }{ .initial = initial });
    }

    /// Foreign-callback twin of `publish`. The HostedActor transfers into this
    /// operation on every outcome, including a name-registration failure before
    /// the Vat sees it.
    pub fn publishHosted(self: *Served, vat: *actors.Vat, name: []const u8, hosted: actors.HostedActor) !Exported {
        return self.publishSpawned(vat, name, struct {
            hosted: actors.HostedActor,
            fn spawn(s: @This(), v: *actors.Vat) !actors.Ref {
                return v.spawnHosted(s.hosted);
            }
            /// A hosted object never handed to the Vat is freed here, on the
            /// contract `spawnHosted` keeps once it has it.
            fn abandon(s: @This(), _: *actors.Vat) void {
                if (s.hosted.free) |free| free(s.hosted.ctx);
            }
        }{ .hosted = hosted });
    }

    /// Register `name`, spawn through `spawner` once the name holds, and bind
    /// the export. `spawner.spawn` runs at most once. When registration
    /// refuses first, `spawner.abandon` runs instead.
    fn publishSpawned(self: *Served, vat: *actors.Vat, name: []const u8, spawner: anytype) !Exported {
        const prior = self.port.peer.session_state.bootstrapLookup(name);
        const position = self.port.peer.registerBootstrapCap(name) catch |err| {
            spawner.abandon(vat);
            return err;
        };
        errdefer {
            self.port.peer.session_state.restoreBootstrapMapping(name, prior);
            self.port.peer.session_state.releaseUnsharedExport(.from(position));
        }
        const ref = try spawner.spawn(vat);
        errdefer vat.discardFreshActor(ref);
        try self.port.bindExport(vat, ref, position);
        // The export binding roots the actor; the spawn root transfers to it
        // (ADR-0014), so a session-published object lives exactly as long as
        // some relationship (this binding, a lift, a gift) holds it.
        vat.releaseActor(switch (ref) {
            .local => |id| id,
            .far => unreachable,
        });
        return .{ .position = position, .ref = ref };
    }

    /// The local actor bound at `position`, or null when nothing is bound
    /// there: the read half of the seating surface above, so a consumer that
    /// seats through `Served` resolves through it too.
    pub fn refForExport(self: *const Served, position: u64) ?actors.Ref {
        return self.port.refForExport(position);
    }

    /// Enqueue the bootstrap `fetch` for `name` and return the promise of the
    /// partner's answer: eventual-send `fetch(name)` to the permanently
    /// addressable bootstrap export. This is the one definition of the
    /// bootstrap-fetch deliver shape. The byte-fed `Host`'s fetch rides it
    /// with a host vow, and `driver.Session.fetch` waits on that vow.
    pub fn sendBootstrapFetch(self: *Served, vat: *actors.Vat, name: []const u8) !actors.Vow {
        return self.port.send(
            vat,
            .{ .far = model.FarRef.object(engine.bootstrap_position) },
            .{ .verb = "fetch", .args = &.{.{ .bytes = name }} },
        );
    }

    /// Ask the partner how `target` settles, returning a vow for that
    /// settlement (CapTP `op:listen`, ADR-0003). In 1.0, `target` may be a far
    /// promise or live far object. A live object answers immediately. In
    /// glowcap-next, `target` must be a far promise because shortening and
    /// settling are promise-only. This is how an introducing session's proxy
    /// for a third party's promise (ADR-0039) is waited on: the notification
    /// comes back as a resolve on the vow's answer, so a give arriving in it is
    /// redeemed by the same path a call's reply takes.
    pub fn listenTo(self: *Served, target: model.Reference) !actors.Vow {
        return .{ .far = try engine.listen.listenOnFar(self.port.peer, target) };
    }

    /// Eventual-send `msg` to `target` (`<-`), returning a vow to observe with
    /// `on`. A far send goes on the wire. The next drive flushes it.
    pub fn send(self: *Served, vat: *actors.Vat, target: actors.Ref, msg: actors.Message) !actors.Vow {
        return self.port.send(vat, target, msg);
    }

    /// Promise pipelining: eventual-send `msg` to a far `vow` before it resolves
    /// (see `Vat.sendToAnswer`). A `.local` vow has no wire answer to pipeline
    /// against, so it is refused with `NotPipelineable`.
    pub fn sendToAnswer(self: *Served, vat: *actors.Vat, vow: actors.Vow, msg: actors.Message) !actors.Vow {
        return switch (vow) {
            .far => |answer_pos| self.port.sendToAnswer(vat, answer_pos, msg),
            .local => error.NotPipelineable,
        };
    }

    /// Fire-and-forget eventual-send through a far answer. A local vow has no
    /// wire answer to address.
    pub fn tellToAnswer(self: *Served, vat: *actors.Vat, vow: actors.Vow, msg: actors.Message) !void {
        return switch (vow) {
            .far => |answer_pos| self.port.tellToAnswer(vat, answer_pos, msg),
            .local => error.NotPipelineable,
        };
    }

    /// Fire-and-forget eventual-send (`<-np`): enqueue a deliver with no answer.
    pub fn tell(self: *Served, vat: *actors.Vat, target: actors.Ref, msg: actors.Message) !void {
        return self.port.tell(vat, target, msg);
    }

    /// `send` for a delivery whose arguments may be lent as views
    /// (`Port.sendDelivery`).
    pub fn sendDelivery(self: *Served, vat: *actors.Vat, target: actors.Ref, delivery: actors.Delivery) !actors.Vow {
        return self.port.sendDelivery(vat, target, delivery);
    }

    /// `tell` for a delivery whose arguments may be lent as views
    /// (`Port.tellDelivery`).
    pub fn tellDelivery(self: *Served, vat: *actors.Vat, target: actors.Ref, delivery: actors.Delivery) !void {
        return self.port.tellDelivery(vat, target, delivery);
    }

    /// Register a one-shot listener on `vow`.
    pub fn on(self: *Served, vat: *actors.Vat, vow: actors.Vow, listener: actors.Listener) !void {
        return self.port.on(vat, vow, listener);
    }

    /// Begin a cooperative fetch-then-send: fetch the capability published as
    /// `name` and, when it fulfills, eventual-send `msg` to it, the terminal
    /// outcome (or the first break) firing `terminal` exactly once. No I/O is
    /// driven here. The caller pumps its loop until the listener fires. `msg`
    /// is borrowed only for this call. The verb and args are cloned into
    /// `pending`, which the caller keeps address-stable until the fire and
    /// then reclaims with `PendingSend.deinit`. This is the non-blocking
    /// spelling of the fetch-then-call an event-loop UI cannot express with
    /// the blocking `call`, so the chaining lives here once instead of as a
    /// shadow state machine in every embedder.
    pub fn beginSendNamed(self: *Served, vat: *actors.Vat, pending: *pending_send.PendingSend, name: []const u8, msg: actors.Message, terminal: actors.Listener) !void {
        return self.beginDeliverNamed(vat, pending, name, msg, .send, terminal);
    }

    /// `beginSendNamed`'s fire-and-forget arm: fetch `name`, then `tell` it
    /// `msg`. The terminal fires `.fulfilled = .void` once the tell is queued
    /// (there is no answer to await), or the fetch's break.
    pub fn beginTellNamed(self: *Served, vat: *actors.Vat, pending: *pending_send.PendingSend, name: []const u8, msg: actors.Message, terminal: actors.Listener) !void {
        return self.beginDeliverNamed(vat, pending, name, msg, .tell, terminal);
    }

    fn beginDeliverNamed(
        self: *Served,
        vat: *actors.Vat,
        pending: *pending_send.PendingSend,
        name: []const u8,
        msg: actors.Message,
        mode: pending_send.PendingSend.Mode,
        terminal: actors.Listener,
    ) !void {
        const arena = try pending.begin(self, vat, mode, msg.verb, terminal);
        errdefer pending.msg_arena.deinit();
        pending.args = try model.cloneArgumentSlice(arena, msg.args);
        try self.armNamedFetch(vat, pending, name);
    }

    /// Send the fetch a prepared `pending` chains from. Public only for the
    /// sibling `Host` implementation, which prepares a message it holds as
    /// values.
    pub fn armNamedFetch(self: *Served, vat: *actors.Vat, pending: *pending_send.PendingSend, name: []const u8) !void {
        const listener = try self.port.reserveListener(vat, .far);
        const vow = try self.sendBootstrapFetch(vat, name);
        self.port.onReserved(vat, listener, vow, .{ .ctx = pending, .func = pending_send.PendingSend.onFetch });
    }
};
