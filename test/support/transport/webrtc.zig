//! The shared WebRTC conversation signaling core (ADR-0035): the one signaling-inbox
//! actor and the one channel-bring-up client that `webrtc-signaling-captp` and
//! the WebRTC CapTP signaling drivers share. It lives here so those drivers
//! are thin callers of one spine rather than two byte-identical copies of it.
//!
//! The inbox holds an exporter's sidecar peer and answers three verbs so a
//! recipient can bring up the DataChannel through capability calls before the
//! keyed handshake: `offer(sdp)` returns the exporter's SDP answer, `candidate`
//! applies one trickled ICE candidate, and `poll` returns the exporter's next
//! locally gathered candidate (or ""). Channel establishment is driven through
//! the resident readiness fd, so no Zig driver parks on an open wait.

const std = @import("std");
const handoff_fixtures = @import("handoff_fixtures");
const glowcap = @import("glowcap");
const webrtc = @import("webrtc");

const foundation = glowcap.foundation;
const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const driver = glowcap.driver;
const crypto = glowcap.crypto;

const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

/// The CapTP signaling session must carry one bounded WebRTC SDP or ICE string.
/// The stdio signaling wire the standalone peers speak with a harness.
pub const stdio = @import("webrtc/stdio.zig");

pub const signaling_frame_bytes: usize = webrtc.max_signal_bytes;

pub fn hostFromSeed(allocator: std.mem.Allocator, durable_seed: [crypto.seed_bytes]u8, frame_cap: usize) !Host {
    var root: [crypto.seed_bytes]u8 = undefined;
    var hasher = std.crypto.hash.Blake3.initKdf("glowcap webrtc interop session root v1", .{});
    hasher.update(&durable_seed);
    hasher.final(&root);
    return Host.init(allocator, durable_seed, root, Host.Options.init(.unchecked, frame_cap));
}

pub fn locator(designator: []const u8) model.PeerLocator {
    return .{
        .transport = webrtc.transport_name,
        .designator = designator,
        .hints = model.Hints.emptyFalse(),
    };
}

pub fn bindAuthorizedChannel(host: *Host, session: *HostSession, peer: *const webrtc.Peer) !void {
    if (peer.authorized_remote) |key| {
        const designator = key.toDesignator();
        try host.bindVerifiedChannelKey(session, designator[0..]);
    }
}

pub fn pollOpen(resident: *webrtc.Resident, peer: *webrtc.Peer, timeout_ms: i32) !bool {
    var events: [16]webrtc.ReadyEvent = undefined;
    const count = try resident.pollReady(&events, timeout_ms);
    for (events[0..count]) |event| {
        if (event.subject != @backingInt(peer.id())) return error.UnexpectedReadySubject;
    }
    peer.checkOpen() catch |err| return switch (err) {
        error.WouldBlock => false,
        error.Closed => error.ChannelClosed,
        error.Failed => error.ChannelFailed,
    };
    return true;
}

pub fn waitOpen(resident: *webrtc.Resident, peer: *webrtc.Peer, timeout_ms: usize) !void {
    var elapsed: usize = 0;
    while (elapsed < timeout_ms) : (elapsed += 50) {
        if (try pollOpen(resident, peer, 50)) return;
    }
    return error.ChannelBringUpTimeout;
}

pub const CapturedRef = struct {
    const State = enum { pending, fulfilled, broken, wrong_type };

    ref: ?model.Reference = null,
    state: State = .pending,

    pub fn record(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const self: *CapturedRef = @ptrCast(@alignCast(ctx.?));
        switch (resolution) {
            .fulfilled => |value| {
                if (value == .reference) {
                    self.ref = value.reference;
                    self.state = .fulfilled;
                } else {
                    self.state = .wrong_type;
                }
            },
            .broken, .give => self.state = .broken,
        }
    }

    pub fn require(self: CapturedRef) !model.Reference {
        return switch (self.state) {
            .pending => error.VowDidNotSettle,
            .broken => error.VowBroke,
            .wrong_type => error.WrongResolution,
            .fulfilled => self.ref orelse error.WrongResolution,
        };
    }
};

pub const CapturedString = struct {
    const State = enum { pending, fulfilled, broken, wrong_type, too_large };

    buf: [128]u8 = undefined,
    len: usize = 0,
    state: State = .pending,

    pub fn record(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const self: *CapturedString = @ptrCast(@alignCast(ctx.?));
        switch (resolution) {
            .fulfilled => |value| {
                if (value == .string) {
                    if (value.string.len > self.buf.len) {
                        self.state = .too_large;
                        return;
                    }
                    self.len = value.string.len;
                    @memcpy(self.buf[0..self.len], value.string[0..self.len]);
                    self.state = .fulfilled;
                } else {
                    self.state = .wrong_type;
                }
            },
            .broken, .give => self.state = .broken,
        }
    }

    pub fn text(self: *const CapturedString) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn require(self: *const CapturedString) ![]const u8 {
        return switch (self.state) {
            .pending => error.VowDidNotSettle,
            .broken => error.VowBroke,
            .wrong_type => error.WrongResolution,
            .too_large => error.ResponseTooLarge,
            .fulfilled => self.text(),
        };
    }
};

pub const PacketPump = struct {
    const SendStep = enum { sent, would_block, empty };

    pending: ?foundation.Frame = null,
    read_buf: []u8,

    pub fn deinit(self: *PacketPump) void {
        if (self.pending) |*frame| frame.deinit();
        self.pending = null;
    }

    pub fn drive(self: *PacketPump, host: *Host, session: *HostSession, peer: *webrtc.Peer) !bool {
        var moved = false;
        while (true) {
            var round_moved = false;
            while (true) switch (try self.sendNext(session, peer)) {
                .sent => round_moved = true,
                .would_block, .empty => break,
            };
            while (true) {
                const n = peer.tryReceivePacket(self.read_buf) catch |err| switch (err) {
                    error.WouldBlock => break,
                    error.Closed => return error.ChannelClosed,
                    error.BufferTooSmall => return error.PacketBufferTooSmall,
                    error.Failed => return error.ChannelFailed,
                };
                try host.feedTransportPacket(session, self.read_buf[0..n]);
                round_moved = true;
            }
            if (try drainHostActions(host, session)) round_moved = true;
            if (!round_moved) return moved;
            moved = true;
        }
    }

    fn sendNext(self: *PacketPump, session: *HostSession, peer: *webrtc.Peer) !SendStep {
        if (self.pending == null) {
            const value = (try session.takeTransportOutbound()) orelse return .empty;
            var outbound = value;
            if (outbound.prefix_len != 0) {
                outbound.payload.deinit();
                return error.UnexpectedStreamPrefix;
            }
            self.pending = outbound.payload;
        }
        const frame = &self.pending.?;
        const bytes = frame.bytes();
        const n = peer.trySendPacket(bytes) catch |err| switch (err) {
            error.WouldBlock => return .would_block,
            error.BufferTooSmall => {
                frame.deinit();
                self.pending = null;
                return error.PacketTooLarge;
            },
            error.Closed => {
                frame.deinit();
                self.pending = null;
                return error.ChannelClosed;
            },
            error.Failed => {
                frame.deinit();
                self.pending = null;
                return error.ChannelFailed;
            },
        };
        if (n != bytes.len) {
            frame.deinit();
            self.pending = null;
            return error.ShortPacketSend;
        }
        frame.deinit();
        self.pending = null;
        return .sent;
    }

    pub fn flushOutbound(self: *PacketPump, resident: *webrtc.Resident, peer: *webrtc.Peer, session: *HostSession, timeout_ms: usize) !void {
        var elapsed: usize = 0;
        while (true) {
            const acted = try drainHostActions(session.host, session);
            switch (try self.sendNext(session, peer)) {
                .sent => elapsed = 0,
                .empty => if (!acted) return,
                .would_block => {
                    try pollPeer(resident, peer, 50);
                    elapsed += 50;
                    if (elapsed >= timeout_ms) return error.PacketFlushTimeout;
                },
            }
        }
    }
};

fn drainHostActions(host: *Host, session: *HostSession) !bool {
    var moved = false;
    while (try host.nextAction()) |action| {
        switch (action) {
            .flush => |peer_handle| {
                if (peer_handle != session.peer_handle) return error.UnexpectedHostAction;
                moved = true;
            },
            .need_gift_id => |n| {
                const gift_id = @as([32]u8, @splat(0x5a));
                try handoff_fixtures.heard(try host.provideGiftId(n.ticket, &gift_id));
                moved = true;
            },
            .resume_work => moved = true,
            .close => |peer_handle| {
                if (peer_handle != session.peer_handle) return error.UnexpectedHostAction;
                moved = true;
            },
            .dial, .cancel_dial, .settled, .failed => return error.UnexpectedHostAction,
        }
    }
    return moved;
}

fn pollPeer(resident: *webrtc.Resident, peer: *webrtc.Peer, timeout_ms: i32) !void {
    var events: [16]webrtc.ReadyEvent = undefined;
    const count = try resident.pollReady(&events, timeout_ms);
    for (events[0..count]) |event| {
        if (event.subject != @backingInt(peer.id())) return error.UnexpectedReadySubject;
    }
}

pub fn sessionOpenDone(ctx: *anyopaque) bool {
    const session: *HostSession = @ptrCast(@alignCast(ctx));
    return session.sessionOpen();
}

fn sessionClosedDone(ctx: *anyopaque) bool {
    const session: *HostSession = @ptrCast(@alignCast(ctx));
    return session.sessionClosed();
}

pub fn refDone(ctx: *anyopaque) bool {
    const captured: *CapturedRef = @ptrCast(@alignCast(ctx));
    return captured.state != .pending;
}

pub fn stringDone(ctx: *anyopaque) bool {
    const captured: *CapturedString = @ptrCast(@alignCast(ctx));
    return captured.state != .pending;
}

pub fn waitFor(
    resident: *webrtc.Resident,
    peer: *webrtc.Peer,
    pump: *PacketPump,
    host: *Host,
    session: *HostSession,
    done_ctx: *anyopaque,
    done: *const fn (*anyopaque) bool,
    timeout_ms: usize,
) !void {
    var elapsed: usize = 0;
    var rounds: usize = 0;
    while (!done(done_ctx)) : (rounds += 1) {
        if (rounds >= 10_000) return error.PacketPumpDidNotSettle;
        if (try pump.drive(host, session, peer)) {
            elapsed = 0;
            continue;
        }
        try pollPeer(resident, peer, 50);
        elapsed += 50;
        if (elapsed >= timeout_ms) return error.PacketPumpTimeout;
    }
}

pub fn fetchRef(
    resident: *webrtc.Resident,
    peer: *webrtc.Peer,
    pump: *PacketPump,
    host: *Host,
    session: *HostSession,
    name: []const u8,
    timeout_ms: usize,
) !model.Reference {
    var captured = CapturedRef{};
    const vow = try host.fetch(session, name);
    try host.vowOn(vow, .{ .ctx = &captured, .func = CapturedRef.record });
    try waitFor(resident, peer, pump, host, session, &captured, refDone, timeout_ms);
    return captured.require();
}

fn sendAndExpectString(
    resident: *webrtc.Resident,
    peer: *webrtc.Peer,
    pump: *PacketPump,
    host: *Host,
    session: *HostSession,
    target: model.Reference,
    msg: actors.Message,
    expected: []const u8,
    timeout_ms: usize,
) !void {
    var captured = CapturedString{};
    const vow = try host.send(session, target, msg);
    try host.vowOn(vow, .{ .ctx = &captured, .func = CapturedString.record });
    try waitFor(resident, peer, pump, host, session, &captured, stringDone, timeout_ms);
    if (!std.mem.eql(u8, try captured.require(), expected)) return error.WrongReply;
}

/// The actor the serving half publishes: `greet` answers with the greeting
/// the driver names and raises `done`, so the half knows it was reached.
pub const Greeter = struct {
    done: *std.atomic.Value(bool),
    greeting: []const u8,

    pub fn handle(self: *Greeter, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        _ = turn;
        if (!msg.is("greet")) return error.NoSuchMethod;
        self.done.store(true, .release);
        return .{ .string = self.greeting };
    }
};

/// The serving half over an open channel: hold the keyed OCapN session as the
/// accepting side, publish a `Greeter` before the handshake settles (the
/// dialer's fetch can arrive in the same pump round that opens the session),
/// and pump until it was greeted.
pub fn serveGreeter(
    resident: *webrtc.Resident,
    peer: *webrtc.Peer,
    allocator: std.mem.Allocator,
    seed: [crypto.seed_bytes]u8,
    frame_cap: usize,
    greeting: []const u8,
) anyerror!void {
    var host = try hostFromSeed(allocator, seed, frame_cap);
    defer host.deinit();

    const designator = crypto.SecretKey.fromSeed(seed).publicKey().toDesignator();
    try host.setAdvertisedLocator(locator(designator[0..]));
    const session = try host.openAcceptedAdvertised(webrtc.transport_name);
    try bindAuthorizedChannel(&host, session, peer);

    const read_buf = try allocator.alloc(u8, webrtc.max_packet_bytes);
    defer allocator.free(read_buf);
    var pump = PacketPump{ .read_buf = read_buf };
    defer pump.deinit();

    var served = std.atomic.Value(bool).init(false);
    _ = try host.publish("greeter", Greeter, .{ .done = &served, .greeting = greeting });
    greeterWaits(resident, peer, &pump, &host, session, &served) catch |err| switch (err) {
        // tolerant: the greeting completed, and this is the caller closing its
        // channel. One pump drive can carry the whole conversation, so the
        // close can surface in any of the three waits.
        error.ChannelClosed => if (!served.load(.acquire)) return err,
        else => return err,
    };
}

/// The greeter's waits in order: the session opens, the greeting is served,
/// and the caller closes. The caller owns shutdown after observing its reply.
/// Exiting at the reply would turn an ordinary client close into a race with
/// transport destruction.
fn greeterWaits(
    resident: *webrtc.Resident,
    peer: *webrtc.Peer,
    pump: *PacketPump,
    host: *Host,
    session: *HostSession,
    served: *std.atomic.Value(bool),
) !void {
    try waitFor(resident, peer, pump, host, session, session, sessionOpenDone, 10_000);
    try serveUntil(resident, peer, pump, host, session, served, atomicFlagDone, 10_000);
    try serveUntil(resident, peer, pump, host, session, session, sessionClosedDone, 10_000);
}

/// The dialing half over an open channel: run the keyed handshake as the
/// initiator with `expect_designator` pinned so a wrong partner refuses, check
/// the partner's signed designator, fetch the Greeter, and expect `greeting`
/// back.
pub fn dialAndGreet(
    resident: *webrtc.Resident,
    peer: *webrtc.Peer,
    allocator: std.mem.Allocator,
    seed: [crypto.seed_bytes]u8,
    expect_designator: []const u8,
    frame_cap: usize,
    greeting: []const u8,
) anyerror!void {
    var host = try hostFromSeed(allocator, seed, frame_cap);
    defer host.deinit();

    const designator = crypto.SecretKey.fromSeed(seed).publicKey().toDesignator();
    try host.setAdvertisedLocator(locator(designator[0..]));
    const session = try host.openDialedLocator(locator(expect_designator));
    try bindAuthorizedChannel(&host, session, peer);

    const read_buf = try allocator.alloc(u8, webrtc.max_packet_bytes);
    defer allocator.free(read_buf);
    var pump = PacketPump{ .read_buf = read_buf };
    defer pump.deinit();

    try waitFor(resident, peer, &pump, &host, session, session, sessionOpenDone, 10_000);
    const partner = try host.partnerIdentity(session);
    if (!std.mem.eql(u8, partner.designator, expect_designator)) return error.PartnerMismatch;

    const greeter = try fetchRef(resident, peer, &pump, &host, session, "greeter", 10_000);
    try sendAndExpectString(resident, peer, &pump, &host, session, greeter, .{
        .verb = "greet",
        .args = &.{.{ .string = "glowcap" }},
    }, greeting, 10_000);
    try finishSession(resident, peer, &pump, &host, session, 10_000);
}

/// End `session` and then its channel, so the partner reads a finished
/// session and never a lost connection.
pub fn finishSession(
    resident: *webrtc.Resident,
    peer: *webrtc.Peer,
    pump: *PacketPump,
    host: *Host,
    session: *HostSession,
    timeout_ms: usize,
) !void {
    _ = try pump.drive(host, session, peer);
    try host.beginSessionClose(session, .{ .finish = .unbounded }, 0);
    try pump.flushOutbound(resident, peer, session, timeout_ms);
    peer.close();
}

fn atomicFlagDone(ctx: *anyopaque) bool {
    const done: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx));
    return done.load(.acquire);
}

/// Serve `session` until `done` holds, then flush what it queued. Keep
/// `timeout_ms` well under the step's process deadline: when the partner has
/// already failed, this wait running out is what lets the run report the
/// partner's error instead of being killed with none.
fn serveUntil(
    resident: *webrtc.Resident,
    peer: *webrtc.Peer,
    pump: *PacketPump,
    host: *Host,
    session: *HostSession,
    done_ctx: *anyopaque,
    done: *const fn (*anyopaque) bool,
    timeout_ms: usize,
) !void {
    var elapsed: usize = 0;
    var rounds: usize = 0;
    while (!done(done_ctx) and rounds < 10_000) : (rounds += 1) {
        const moved = pump.drive(host, session, peer) catch |err| switch (err) {
            error.ChannelClosed => {
                if (done(done_ctx)) return;
                _ = try host.transportClosed(session, "webrtc channel closed", .ended, 0);
                return error.ChannelClosed;
            },
            else => return err,
        };
        if (moved) {
            elapsed = 0;
            continue;
        }
        try pollPeer(resident, peer, 50);
        elapsed += 50;
        if (elapsed >= timeout_ms) return error.PacketServeTimeout;
    }
    if (!done(done_ctx)) return error.PacketServeDidNotSettle;
    try pump.flushOutbound(resident, peer, session, timeout_ms);
}

fn strArg(value: driver.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// The exporter's signaling inbox, hosted over CapTP: it holds the exporter's
/// sidecar peer and answers `offer` / `candidate` / `poll` by driving it. The
/// answer and candidate bytes are returned from buffers the actor owns, so they
/// outlive the turn that produced them (the serve path copies the reply onto the
/// wire before the next turn overwrites the buffer).
pub const SignalingInbox = struct {
    peer: *webrtc.Peer,
    response_buf: [signaling_frame_bytes]u8 = undefined,

    pub fn handle(self: *SignalingInbox, turn: *driver.HostTurn, selector: ?[]const u8, args: driver.Args) !driver.Value {
        defer turn.releaseArguments(args);
        const verb = selector orelse return error.NoSuchMethod;
        const arg_values = try args.values();
        if (std.mem.eql(u8, verb, "offer")) {
            if (arg_values.len != 1) return error.BadSignalingCall;
            const sdp = strArg(arg_values[0]) orelse return error.BadSignalingCall;
            try self.peer.setRemoteOffer(sdp);
            var len: usize = 0;
            return .{ .string = try self.peer.createAnswer(&self.response_buf, &len) };
        }
        if (std.mem.eql(u8, verb, "candidate")) {
            if (arg_values.len != 1) return error.BadSignalingCall;
            try self.peer.addRemoteCandidate(strArg(arg_values[0]) orelse return error.BadSignalingCall);
            return .{ .string = "" };
        }
        if (std.mem.eql(u8, verb, "poll")) {
            var len: usize = 0;
            if (try self.peer.nextLocalCandidate(&self.response_buf, &len)) |ice| return .{ .string = ice };
            return .{ .string = "" };
        }
        return error.NoSuchMethod;
    }
};

/// Bring the offerer's DataChannel up through the exporter's signaling inbox over
/// CapTP: send the offer, set the answer, then trickle local candidates with
/// `candidate` and pull the exporter's with `poll` until the channel opens.
pub fn bringUpViaCapTP(sig: *driver.Session, inbox: driver.Capability, resident: *webrtc.Resident, offerer: *webrtc.Peer, allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var signal_buf: [signaling_frame_bytes]u8 = undefined;
    var len: usize = 0;

    const offer_sdp = try offerer.createOffer(&signal_buf, &len);
    const answered = try sig.call(inbox, "offer", &.{.{ .string = offer_sdp }}, arena);
    switch (answered) {
        .fulfilled => |value| try offerer.setRemoteAnswer(strArg(value) orelse return error.NoAnswer),
        .broken => return error.OfferBroke,
    }

    var rounds: usize = 0;
    while (rounds < 400) : (rounds += 1) {
        _ = arena_state.reset(.retain_capacity);
        while (try offerer.nextLocalCandidate(&signal_buf, &len)) |ice| {
            _ = try sig.call(inbox, "candidate", &.{.{ .string = ice }}, arena);
        }
        const polled = try sig.call(inbox, "poll", &.{}, arena);
        switch (polled) {
            .fulfilled => |value| {
                const ice = strArg(value) orelse "";
                if (ice.len > 0) try offerer.addRemoteCandidate(ice);
            },
            .broken => return error.PollBroke,
        }
        if (try pollOpen(resident, offerer, 50)) return;
    }
    return error.ChannelBringUpTimeout;
}
