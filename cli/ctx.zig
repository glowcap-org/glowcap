//! Shared process context for CLI / REPL / MCP fronts.
const std = @import("std");
const glowcap = @import("glowcap");
const identity_mod = @import("operability/identity.zig");
const state_lock = @import("operability/state_lock.zig");
const xdg = @import("operability/xdg.zig");
const relay_runtime = @import("ocapn/relay_runtime.zig");
const signals = @import("operability/signals.zig");

const crypto = glowcap.foundation.crypto;
const FailureChain = glowcap.foundation.FailureChain;
const Session = glowcap.driver.Session;
const OperationFailure = glowcap.driver.OperationFailure;
const Io = std.Io;
const exit_codes = @import("exit_codes.zig");

const JsonMode = enum { human, json };

/// Which product front owns this process context.
pub const Front = enum { argv, repl, mcp };

/// Where CapTP verb results go (never inferred from a nullable buffer pointer).
pub const Sink = union(enum) {
    stdout,
    /// Borrowed while installed. Context teardown can still write a close failure here.
    buffer: *std.ArrayList(u8),
};

/// What the identity steps return. Every refusal but allocation and
/// cancellation has already been said, with its next action, by `Ctx`.
pub const IdentityError = error{ Busy, IdentityRefused, OutOfMemory, Canceled };

/// The exit for an identity refusal (`glowcap help` lists the codes).
pub fn identityExit(err: IdentityError) u8 {
    return switch (err) {
        error.Busy => exit_codes.busy,
        error.IdentityRefused => exit_codes.identity,
        error.OutOfMemory, error.Canceled => exit_codes.internal,
    };
}

/// What `Ctx.installStop` returns once it has said why and what to do.
pub const StopError = error{StopRefused};

/// The exit for a refused stop. No code names a local resource limit, so it
/// is the internal one.
pub fn stopExit(err: StopError) u8 {
    return switch (err) {
        error.StopRefused => exit_codes.internal,
    };
}

pub const Ctx = struct {
    io: Io,
    gpa: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    front: Front = .argv,
    sink: Sink = .stdout,
    json: JsonMode = .human,
    identity_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    identity_path: []const u8 = "",
    /// The process identity once loaded: the one copy of its secret the CLI
    /// holds. `deinit` wipes it. `identity` and `mintSecret` lend it by
    /// pointer, and the public-key steps wipe the copy they read.
    secret: ?crypto.SecretKey = null,
    /// Live session for REPL / MCP multi-command context.
    /// The dial transports a retained session keeps reaching through. The
    /// session's host resolves later dials against this slice (a redeem
    /// reaches an exporter this way, ADR-0018), so the residents and the
    /// slice storage must outlive the session, not the dialing frame. Slot 0
    /// is always tcp. Slots 1 and 2 join when `GLOWCAP_RENDEZVOUS` configures
    /// the relay provider's clear and sealed rendezvous profiles.
    rendezvous_provider: ?relay_runtime.Provider = null,
    session: ?*Session = null,
    /// A refused close leaves `session` reachable for the exact retry but no
    /// longer exposes it as an ordinary command session.
    session_cleanup_pending: bool = false,
    /// One sidecar whose close barrier refused while `session` is already
    /// occupied. This fixed owner bounds cleanup debt and keeps the live
    /// wrapper reachable until a later close crosses its release barrier.
    pending_session: ?*Session = null,
    /// The non-argv fronts' background listener (`listen` on MCP or the
    /// REPL), or null. One per context. `close` and `deinit` stop it.
    background_listener: ?*@import("ocapn/listen_background.zig").Handle = null,
    /// Last listen locator minted in this process (owned).
    last_locator: ?[]const u8 = null,
    /// Publishes `last_locator` to the foreground-listen worker's observer.
    /// Replacement and release remain sequential command operations.
    last_locator_ready: std.atomic.Value(bool) = .init(false),
    /// Exclusive identity/state lock. Held while this process owns CapTP identity.
    state_guard: ?state_lock.Guard = null,
    /// Callerless Runtime leftovers delivered through `unhandled_failure` after
    /// the last deterministic close return. Drained by session finish and
    /// `closeOwned`. Not a second journal.
    callerless: ?FailureChain = null,

    fn statePosture(self: *const Ctx) xdg.StatePosture {
        return if (self.front == .mcp) .mcp_local else .product;
    }

    /// The identity path from `--identity`, `GLOWCAP_IDENTITY`, or the state
    /// directory. Idempotent.
    pub fn resolveIdentityPath(self: *Ctx) IdentityError!void {
        if (self.identity_path.len > 0) return;
        self.identity_path = xdg.defaultIdentityPath(&self.identity_path_buf, self.environ, self.statePosture()) catch |err| {
            self.logErr("cannot form the identity path from GLOWCAP_STATE, GLOWCAP_IDENTITY, or HOME: {s}. Set GLOWCAP_STATE to a shorter path", .{@errorName(err)});
            return error.IdentityRefused;
        };
    }

    /// Acquire the product identity/state lock once (non-blocking). Idempotent.
    pub fn ensureStateLock(self: *Ctx) IdentityError!void {
        if (self.state_guard != null) return;
        try self.resolveIdentityPath();
        self.state_guard = state_lock.tryAcquireForIdentity(self.io, self.identity_path) catch |err| {
            var buf: [512]u8 = undefined;
            return self.refuseIdentity(err, state_lock.describeLockFailure(&buf, err, self.identity_path));
        };
    }

    /// The Host identity key under the state lock, minted on first use and
    /// shared by dial and listen. It points at the context's one copy, so a
    /// caller dereferences it only in the driver call that takes the value.
    pub fn identity(self: *Ctx) IdentityError!*const crypto.SecretKey {
        if (self.secret == null) {
            try self.ensureStateLock();
            self.secret = identity_mod.loadOrMint(self.io, self.identity_path) catch |err| return self.refuseSecret(err);
        }
        return &self.secret.?;
    }

    /// A new identity under the state lock, lent as `identity` lends it. An
    /// existing one is refused.
    pub fn mintSecret(self: *Ctx) IdentityError!*const crypto.SecretKey {
        try self.ensureStateLock();
        self.secret = identity_mod.mint(self.io, self.identity_path) catch |err| return self.refuseSecret(err);
        return &self.secret.?;
    }

    /// The existing identity's public key, or null when there is none. It
    /// creates no directory, lock, or seed, and takes no lock: a seed only
    /// ever appears whole (mint links a finished file into place), so a read
    /// cannot tear. The secret it reads is wiped, not kept, so a later
    /// `identity` still takes the lock.
    pub fn peekPublicKey(self: *Ctx) IdentityError!?crypto.PeerKey {
        if (self.secret) |*held| return held.publicKey();
        try self.resolveIdentityPath();
        var loaded = identity_mod.load(self.io, self.identity_path) catch |err| switch (err) {
            error.IdentityMissing => return null,
            else => return self.refuseSecret(err),
        };
        defer std.crypto.secureZero(u8, std.mem.asBytes(&loaded));
        return loaded.publicKey();
    }

    /// The existing identity's public key, read as `peekPublicKey` reads it.
    /// None is refused.
    pub fn loadPublicKey(self: *Ctx) IdentityError!crypto.PeerKey {
        return try self.peekPublicKey() orelse self.refuseSecret(error.IdentityMissing);
    }

    fn refuseSecret(self: *Ctx, err: anyerror) IdentityError {
        var buf: [512]u8 = undefined;
        return self.refuseIdentity(err, identity_mod.describeFailure(&buf, err, self.identity_path));
    }

    /// Say `message` once and narrow `err` to what a verb needs to choose its
    /// exit: a held lock, or any other refusal already explained.
    fn refuseIdentity(self: *Ctx, err: anyerror, message: []const u8) IdentityError {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {},
        }
        self.logErr("{s}", .{message});
        return if (err == error.Busy) error.Busy else error.IdentityRefused;
    }

    /// Install the process stop and return the stop pipe's read end. A verb
    /// that drains on a stop calls this before any state, thread, child, or
    /// output. A refusal is said once, with its next action.
    pub fn installStop(self: *Ctx) StopError!std.posix.fd_t {
        return signals.install() catch |err| {
            switch (err) {
                error.ProcessFdQuotaExceeded => self.logErr("cannot open a descriptor for the stop signal: this process is at its open-file limit. Raise the limit (ulimit -n) and run again", .{}),
                error.SystemFdQuotaExceeded => self.logErr("cannot open a descriptor for the stop signal: the system is at its open-file limit. Close files elsewhere or raise the system limit, then run again", .{}),
                error.Unexpected => self.logErr("cannot open a pipe for the stop signal: the system refused it. Run again", .{}),
            }
            return error.StopRefused;
        };
    }

    pub fn writeResult(self: *Ctx, bytes: []const u8) !void {
        switch (self.sink) {
            // One authority for product stdout: `argv.writeStdout` owns the
            // choice between the process stream and the test capture.
            .stdout => try @import("argv.zig").writeStdout(self.io, bytes),
            .buffer => |cap| try cap.appendSlice(self.gpa, bytes),
        }
    }

    pub fn publishLocator(self: *Ctx, owned: []u8) void {
        self.last_locator_ready.store(false, .release);
        if (self.last_locator) |old| self.gpa.free(old);
        self.last_locator = owned;
        self.last_locator_ready.store(true, .release);
    }

    pub fn publishedLocator(self: *const Ctx) ?[]const u8 {
        if (!self.last_locator_ready.load(.acquire)) return null;
        return self.last_locator;
    }

    /// Product log line for CapTP verbs. Honors the lab divert when the TUI
    /// alt-screen is active (see `operability/log.setDivert`). Else stderr.
    pub fn logInfo(self: *Ctx, comptime fmt: []const u8, args: anytype) void {
        const log = @import("operability/log.zig");
        log.info(self.io, fmt, args);
    }

    pub fn logErr(self: *Ctx, comptime fmt: []const u8, args: anytype) void {
        const log = @import("operability/log.zig");
        log.err(self.io, fmt, args);
        // MCP/REPL capture sinks: also emit a `--json` failure body so tools/call
        // text is never blank on isError. Skip `.stdout`, Zig's test runner owns
        // stdout via `--listen=-`, and argv `--json` keeps failures on stderr.
        if (self.json != .json) return;
        const cap = switch (self.sink) {
            .buffer => |b| b,
            .stdout => return,
        };
        var msg_buf: [512]u8 = undefined;
        const msg = log.renderBounded(&msg_buf, fmt, args);
        // best-effort: the capture body is a secondary channel beside the
        // stderr line above; under allocation failure it stays blank.
        self.appendJsonFailureBody(cap, msg) catch {};
    }

    fn appendJsonFailureBody(self: *Ctx, cap: *std.ArrayList(u8), msg: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);
        try body.appendSlice(self.gpa, "{\"ok\":false,\"error\":");
        try @import("argv.zig").writeJsonString(&body, self.gpa, msg);
        try body.appendSlice(self.gpa, "}\n");
        try cap.appendSlice(self.gpa, body.items);
    }

    /// Close only the retained CapTP session. Relay transport ownership is
    /// separate so an atomic session replacement can keep the shared provider
    /// alive for the new session.
    pub fn closeHeldSession(self: *Ctx, pending: glowcap.driver.PendingWork) ?FailureChain {
        var failure: ?FailureChain = null;
        if (self.session) |s| {
            s.close(pending) catch |err| {
                failure = .init(err);
                self.session_cleanup_pending = true;
                // `close` is the pre-release barrier. A refusal leaves the
                // Session valid and therefore leaves this slot as its retry
                // owner; deinit would discard the only reachable handle.
                if (self.takeCallerless()) |cleanup| self.retainCleanup(&failure, cleanup);
                return failure;
            };
            s.deinit();
            self.session = null;
            self.session_cleanup_pending = false;
            if (self.takeCallerless()) |cleanup| self.retainCleanup(&failure, cleanup);
        }
        return failure;
    }

    fn closePendingSession(self: *Ctx, pending: glowcap.driver.PendingWork) ?FailureChain {
        var failure: ?FailureChain = null;
        const session = self.pending_session orelse return null;
        session.close(pending) catch |err| {
            failure = .init(err);
            if (self.takeCallerless()) |cleanup| self.retainCleanup(&failure, cleanup);
            return failure;
        };
        session.deinit();
        self.pending_session = null;
        if (self.takeCallerless()) |cleanup| self.retainCleanup(&failure, cleanup);
        return failure;
    }

    /// Refuse a new dial while a sidecar still owns a refused close barrier.
    /// The check belongs before transport setup so refusal cannot create a
    /// second cleanup owner.
    pub fn ensureDialAllowed(self: *const Ctx) error{CleanupPending}!void {
        if (self.session_cleanup_pending or self.pending_session != null) return error.CleanupPending;
    }

    pub fn activeSession(self: *const Ctx) ?*Session {
        return if (self.session_cleanup_pending) null else self.session;
    }

    pub fn sessionCleanupPending(self: *const Ctx) bool {
        return self.session_cleanup_pending or self.pending_session != null;
    }

    pub fn holdSession(self: *Ctx, session: *Session) void {
        std.debug.assert(self.session == null);
        std.debug.assert(!self.session_cleanup_pending);
        self.session = session;
    }

    /// Retain the one sidecar whose close barrier refused. Admission is
    /// checked before dialing, so a second owner here is an invariant breach,
    /// not a recoverable allocation failure.
    pub fn retainPendingSession(self: *Ctx, session: *Session) void {
        if (self.pending_session != null) @panic("pending session owner already occupied");
        self.pending_session = session;
    }

    /// Keep a refused one-shot session reachable in the retained slot when it
    /// has no primary session. Otherwise use the bounded sidecar owner.
    pub fn retainOneShotSession(self: *Ctx, session: *Session) void {
        if (self.session == null) {
            if (self.pending_session != null) @panic("pending session owner already occupied");
            self.session = session;
            self.session_cleanup_pending = true;
        } else {
            self.retainPendingSession(session);
        }
    }

    /// Join the context-owned relay provider. Refusal consumes nothing, so the
    /// slot remains populated and a later explicit close or process teardown
    /// can retry the same barrier.
    fn closeRelayProvider(self: *Ctx) ?FailureChain {
        if (self.rendezvous_provider) |*provider| {
            const failure = relay_runtime.deinitAndReport(self, provider);
            if (failure != null) return failure;
            self.rendezvous_provider = null;
        }
        return null;
    }

    /// Settle the held session first, then its transport owner, preserving the
    /// session refusal as primary and provider retirement as a consequence.
    pub fn closeSession(self: *Ctx, pending: glowcap.driver.PendingWork) ?FailureChain {
        var failure = self.closeHeldSession(pending);
        // A refused session barrier still owns the provider needed for its
        // retry. Retire the provider only after the session release commits.
        if (self.session == null and self.pending_session == null) {
            if (self.closeRelayProvider()) |cleanup| self.retainCleanup(&failure, cleanup);
        }
        return failure;
    }

    /// Stop the background listener's accept thread. Consuming success (or a
    /// consumed server close) clears the slot. A non-consuming relay refusal
    /// keeps this handle as the retry owner.
    pub fn closeBackgroundListener(self: *Ctx) ?FailureChain {
        const handle = self.background_listener orelse return null;
        const outcome = handle.shutdown(self);
        if (outcome.consumed) self.background_listener = null;
        return outcome.failure;
    }

    /// One close of every process-owned CapTP resource: listener, then session,
    /// then relay. The first refusal is primary. Later ones are consequences.
    pub fn closeOwned(self: *Ctx, pending: glowcap.driver.PendingWork) ?FailureChain {
        var failure = self.closeBackgroundListener();
        if (self.closeSession(pending)) |cleanup| self.retainCleanup(&failure, cleanup);
        if (self.closePendingSession(pending)) |cleanup| self.retainCleanup(&failure, cleanup);
        if (self.session == null and self.pending_session == null) {
            if (self.closeRelayProvider()) |cleanup| self.retainCleanup(&failure, cleanup);
        }
        if (self.takeCallerless()) |cleanup| self.retainCleanup(&failure, cleanup);
        return failure;
    }

    /// Keep `later` as the primary when `failure` is empty. Otherwise note it
    /// as a cleanup consequence of the already-authoritative refusal.
    pub fn retainCleanup(_: *const Ctx, failure: *?FailureChain, later: FailureChain) void {
        if (failure.*) |*primary| {
            primary.noteChain(later);
        } else {
            failure.* = later;
        }
    }

    pub fn takeCallerless(self: *Ctx) ?FailureChain {
        const failure = self.callerless;
        self.callerless = null;
        return failure;
    }

    pub fn reportUnhandledFailure(raw: *anyopaque, failure: OperationFailure) void {
        const self: *Ctx = @ptrCast(@alignCast(raw));
        self.retainCleanup(&self.callerless, failure.chain);
    }

    pub fn logCloseFailure(self: *Ctx, comptime what: []const u8, failure: FailureChain) void {
        self.logErr(
            "{s}: {s} (and {d} later failure(s))",
            .{ what, failure.primaryName(), failure.secondary_count },
        );
    }

    pub fn mapCloseErr(_: *const Ctx, err: anyerror) u8 {
        return switch (err) {
            error.HandshakeTimedOut, error.WaitTimedOut, error.CloseTimedOut => exit_codes.timeout,
            error.OutOfMemory => exit_codes.internal,
            error.Busy => exit_codes.busy,
            else => exit_codes.dial,
        };
    }

    pub fn deinit(self: *Ctx) void {
        if (self.closeOwned(.cancel)) |failure| self.logCloseFailure("context cleanup", failure);
        if (self.last_locator) |loc| {
            self.last_locator_ready.store(false, .release);
            self.gpa.free(loc);
            self.last_locator = null;
        }
        if (self.state_guard) |*g| {
            g.deinit();
            self.state_guard = null;
        }
        // Wipe the copy this context holds for the life of the process.
        if (self.secret) |*s| std.crypto.secureZero(u8, std.mem.asBytes(s));
        self.secret = null;
    }
};
