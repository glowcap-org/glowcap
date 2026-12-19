//! Cooperative CapTP turn queue for the lab TUI (UI-thread only).
//!
//! Host ownership forbids a worker thread. Waits use `send` / `beginFetch` +
//! `on` + `stepReadable` while the event loop keeps painting and accepting input.
//!
//! Rendering contract: drain with non-blocking `stepReadable(0)` until idle or
//! blocked on I/O. The TUI wakes on the session socket (or a frame timeout),
//! never a blind sleep while CapTP is busy. Spinner glyphs appear only after
//! `spinner_show_after_ms` so same-turn settlement never flashes a wait.
const std = @import("std");
const glowcap = @import("glowcap");
const Ctx = @import("../ctx.zig").Ctx;
const ocapn = @import("../ocapn/mod.zig");
const registry = @import("../registry.zig");
const clock = @import("../operability/clock.zig");
const blocks = @import("blocks.zig");
const copy = @import("copy.zig");
const teach = @import("teach.zig");
const complete = @import("complete.zig");
const splitLine = @import("mod.zig").splitLine;

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const actors = glowcap.actors;

const spinner_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
/// Frame budget while animating a wait (~60 Hz). Also the `stepReadable` cap so
/// a remote answer wakes the loop early instead of sitting out a blind sleep.
pub const frame_ms: i32 = 16;
/// Defer spinner glyphs until a wait is perceptible (local/flush settle stays clean).
const spinner_show_after_ms: i64 = 50;

fn sessionVerbOf(verb: []const u8) ?registry.SessionVerb {
    const cmd = registry.find(verb) orelse return null;
    return cmd.session_verb;
}

pub fn isSessionVerb(verb: []const u8) bool {
    return sessionVerbOf(verb) != null;
}

const flash_mod = @import("flash.zig");
pub const Flash = flash_mod.Flash;

const Queued = struct {
    line: []u8,
    position: blocks.Position,
};

const StartResult = enum { waiting, finished };

const Active = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    capture: driver.SettleCapture,
    flag: driver.SettleFlag,
    position: blocks.Position,
    label: []u8,
    started_ms: i64,
    timeout_ms: i32,
    /// Why this queue broke the wait itself. A break the queue did not ask
    /// for stays `.none` and is shown with its own reason.
    ended: enum { none, cancelled, timed_out } = .none,
    /// The driver's cooperative fetch-then-deliver context, armed only for a
    /// name-target call/tell (`composed`). The driver owns the chaining, so
    /// this queue keeps no continuation state of its own.
    pending: driver.PendingSend = undefined,
    composed: bool = false,
    // Slices borrow the queued line, which remains owned as the spinner label.
    tokens: []const []const u8,
    verb: []const u8,

    /// Consume the queued line, including on failure.
    fn init(gpa: std.mem.Allocator, queued: Queued) !*Active {
        errdefer gpa.free(queued.line);
        const tokens = try splitLine(gpa, queued.line);
        errdefer gpa.free(tokens);
        if (tokens.len == 0) return error.Usage;
        const active = try gpa.create(Active);
        active.* = .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .capture = undefined,
            .flag = undefined,
            .position = queued.position,
            .label = queued.line,
            .started_ms = clock.nowMs(),
            .timeout_ms = ocapn.default_settle_timeout_ms,
            .tokens = tokens,
            .verb = tokens[0],
        };
        active.resetListener();
        return active;
    }

    fn deinit(self: *Active) void {
        if (self.composed) self.pending.deinit();
        self.gpa.free(self.tokens);
        self.gpa.free(self.label);
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn resetListener(self: *Active) void {
        _ = self.arena.reset(.retain_capacity);
        self.capture = .{ .arena = self.arena.allocator() };
        self.flag = .{
            .inner = .{ .ctx = &self.capture, .func = driver.SettleCapture.fire },
            .done = false,
        };
    }
};

/// The glyph index after `i`: the first glyph stays put under reduced motion.
pub fn nextSpinnerFrame(i: usize, reduced_motion: bool) usize {
    if (reduced_motion) return 0;
    return (i + 1) % spinner_frames.len;
}

pub const Queue = struct {
    gpa: std.mem.Allocator,
    pending: std.Deque(Queued) = .empty,
    active: ?*Active = null,
    spin_i: usize = 0,
    /// Holds the wait spinner on its first glyph.
    reduced_motion: bool = false,

    pub fn init(gpa: std.mem.Allocator) Queue {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Queue) void {
        if (self.active) |a| a.deinit();
        self.active = null;
        while (self.pending.popFront()) |q| self.gpa.free(q.line);
        self.pending.deinit(self.gpa);
    }

    pub fn busy(self: *const Queue) bool {
        return self.active != null or self.pending.len > 0;
    }

    /// Whether the active line still waits on its partner. A line whose
    /// answer has landed stays active until the next pump prints it.
    pub fn waiting(self: *const Queue) bool {
        const active = self.active orelse return false;
        return !active.flag.done;
    }

    pub fn enqueue(self: *Queue, ctx: *Ctx, line: []const u8, store: *blocks.Store, progress: *teach.Progress) !void {
        {
            try self.pending.ensureUnusedCapacity(self.gpa, 1);
            const owned = try self.gpa.dupe(u8, line);
            errdefer self.gpa.free(owned);
            const position = store.cursor();
            try store.appendLine(.pending, line);
            self.pending.pushBackAssumeCapacity(.{ .line = owned, .position = position });
        }
        if (self.active == null) try self.startNext(ctx, store, progress);
    }

    pub fn cancelActive(
        self: *Queue,
        ctx: *Ctx,
        store: *blocks.Store,
        progress: *teach.Progress,
        complete_state: *complete.State,
    ) !Flash {
        const active = self.active orelse return .none;
        if (ctx.activeSession()) |session| {
            if (!active.flag.done) active.ended = .cancelled;
            session.breakFarVows("cancelled");
        }
        return self.pump(ctx, store, progress, complete_state);
    }

    pub fn tick(
        self: *Queue,
        ctx: *Ctx,
        store: *blocks.Store,
        progress: *teach.Progress,
        complete_state: *complete.State,
    ) !Flash {
        const flash = try self.pump(ctx, store, progress, complete_state);
        self.paintSpinnerIfDue(store);
        return flash;
    }

    fn paintSpinnerIfDue(self: *Queue, store: *blocks.Store) void {
        const a = self.active orelse return;
        if (clock.nowMs() - a.started_ms < spinner_show_after_ms) return;
        self.spin_i = nextSpinnerFrame(self.spin_i, self.reduced_motion);
        var buf: [520]u8 = undefined;
        const text = std.mem.print(&buf, "{s} {s}", .{ spinner_frames[self.spin_i], a.label }) catch a.label;
        // best-effort: a missed spinner repaint; the next frame paints again.
        store.setLine(a.position, .pending, text) catch {};
    }

    /// Drain until the queue is idle or the active vow needs socket progress.
    /// One `stepReadable(0)` flushes (local settle) then polls without blocking.
    pub fn pump(
        self: *Queue,
        ctx: *Ctx,
        store: *blocks.Store,
        progress: *teach.Progress,
        complete_state: *complete.State,
    ) !Flash {
        var flash: Flash = .none;
        while (true) {
            const active = self.active orelse {
                try self.startNext(ctx, store, progress);
                if (self.active == null) return flash;
                continue;
            };
            const session = ctx.activeSession() orelse {
                try store.setLine(active.position, .error_line, "! No open session.");
                self.clearActive();
                continue;
            };

            if (active.timeout_ms != 0) {
                const elapsed = clock.nowMs() - active.started_ms;
                if (elapsed >= active.timeout_ms) {
                    if (!active.flag.done) active.ended = .timed_out;
                    session.breakFarVows("wait timed out");
                }
            }

            try self.advanceSession(session, store, 0);
            if (self.active == null) continue;

            if (!active.flag.done) return flash;

            const settled = active.capture.finish() catch |err| {
                try finishErr(store, active.position, err);
                self.clearActive();
                continue;
            };

            const f = try self.finishTerminal(ctx, store, progress, complete_state, active, settled);
            if (f != .none) flash = f;
        }
    }

    fn finishTerminal(
        self: *Queue,
        ctx: *Ctx,
        store: *blocks.Store,
        progress: *teach.Progress,
        complete_state: *complete.State,
        active: *Active,
        settled: driver.Settled,
    ) !Flash {
        switch (settled) {
            .broken => |failure| {
                var reason_buffer: [glowcap.driver.core.Broken.diagnostic_capacity]u8 = undefined;
                const reason = failure.render(&reason_buffer);
                if (active.ended == .cancelled) {
                    try store.setLine(active.position, .error_line, "! cancelled");
                    try store.appendLine(.tip, "tip: Esc cancels the active wait. Queued CapTP turns still run");
                } else if (active.ended == .timed_out) {
                    try store.setLine(active.position, .error_line, "! WaitTimedOut");
                    try store.appendLine(.tip, "tip: fetch a name, then call #<cap> with the id it prints");
                } else if (active.composed and active.pending.stage == .fetching) {
                    // The chain broke at the fetch leg: the name is not
                    // published on the peer, so say so and coach the fix.
                    var buf: [600]u8 = undefined;
                    const msg = std.mem.print(&buf, "! fetch: {s}", .{reason}) catch "! fetch broken";
                    try store.setLine(active.position, .error_line, msg);
                    try store.appendLine(.tip, "tip: publish that name on the peer, then fetch again");
                } else {
                    var buf: [600]u8 = undefined;
                    const msg = std.mem.print(&buf, "broken: {s}", .{reason}) catch "broken";
                    try store.setLine(active.position, .error_line, msg);
                }
                const flash = flashForVerb(active.verb);
                self.clearActive();
                try self.startNext(ctx, store, progress);
                return flash;
            },
            else => {},
        }

        if (std.mem.eql(u8, active.verb, "tell")) {
            // A composed tell settles `.void` once the fire-and-forget deliver
            // is queued; render it exactly as the direct-target tell does.
            try store.setLine(active.position, .result, "told");
            if (progress.glossOnce("tell")) |g| {
                var gbuf: [256]u8 = undefined;
                const gm = std.mem.print(&gbuf, "↳ {s}", .{g}) catch "↳ ok";
                try store.appendLine(.gloss, gm);
            }
            progress.noteVerb("tell", ctx);
            // best-effort: name completion just misses this name.
            if (active.tokens.len >= 2) complete_state.rememberName(active.tokens[1]) catch {};
            self.clearActive();
            try self.startNext(ctx, store, progress);
            return .answers;
        }

        if (std.mem.eql(u8, active.verb, "fetch")) {
            const import_pos = capIdFromFetch(ctx.activeSession(), settled) catch |err| {
                try finishErr(store, active.position, err);
                self.clearActive();
                try self.startNext(ctx, store, progress);
                return .none;
            };
            const name = active.tokens[1];
            var fbuf: [256]u8 = undefined;
            const msg = std.mem.print(&fbuf, ocapn.fetched_fmt, .{ name, import_pos }) catch "fetched";
            try store.setLine(active.position, .result, msg);
            var nbuf: [256]u8 = undefined;
            const next = std.mem.print(&nbuf, ocapn.fetch_next_fmt, .{ name, import_pos }) catch copy.next_deliver;
            try store.appendLine(.tip, next);
        } else {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            const prev = ctx.sink;
            ctx.sink = .{ .buffer = &out };
            defer ctx.sink = prev;
            // The queue captured the wire settlement while the pump ran; lift
            // it into the opaque reply here, at render time.
            var lift_arena = std.heap.ArenaAllocator.init(self.gpa);
            defer lift_arena.deinit();
            const reply: driver.Reply = if (ctx.activeSession()) |session|
                try session.liftSettled(settled, lift_arena.allocator())
            else
                .{ .broken = glowcap.driver.core.Broken.unnamed("session closed") };
            try ocapn.printSettled(ctx, reply);
            const text = std.mem.trimEnd(u8, out.items, "\n");
            if (text.len == 0) {
                try store.setLine(active.position, .result, "ok");
            } else {
                try store.setLine(active.position, .result, text);
            }
        }

        if (progress.glossOnce(active.verb)) |g| {
            var gbuf: [256]u8 = undefined;
            const gm = std.mem.print(&gbuf, "↳ {s}", .{g}) catch "↳ ok";
            try store.appendLine(.gloss, gm);
        }
        progress.noteVerb(active.verb, ctx);
        // best-effort: name completion just misses this name.
        if (active.tokens.len >= 2) complete_state.rememberName(active.tokens[1]) catch {};
        const flash = flashForVerb(active.verb);
        self.clearActive();
        try self.startNext(ctx, store, progress);
        return flash;
    }

    fn clearActive(self: *Queue) void {
        if (self.active) |a| a.deinit();
        self.active = null;
    }

    /// One `stepReadable` for both the TUI wake path and `pump`. A clean
    /// `.closed` is success from the stepper. An unfinished wait still dies
    /// with that close instead of sitting until `WaitTimedOut`. Idle sampling
    /// does not write the transcript.
    pub fn advanceSession(
        self: *Queue,
        session: *driver.Session,
        store: *blocks.Store,
        timeout_ms: i32,
    ) !void {
        const progress = session.stepReadable(timeout_ms) catch |err| {
            try self.noteDeadPartner(session, store, err);
            return;
        };
        if (progress) |p| {
            if (p == .closed) try self.noteDeadPartner(session, store, error.ConnectionLost);
        }
    }

    fn noteDeadPartner(
        self: *Queue,
        session: *driver.Session,
        store: *blocks.Store,
        err: anyerror,
    ) !void {
        const a = self.active orelse return;
        session.breakFarVows("connection failed");
        if (a.flag.done) return;
        try finishErr(store, a.position, err);
        self.clearActive();
    }

    fn startNext(self: *Queue, ctx: *Ctx, store: *blocks.Store, progress: *teach.Progress) !void {
        while (self.active == null) {
            const q = self.pending.popFront() orelse return;
            const session = ctx.activeSession() orelse {
                self.gpa.free(q.line);
                try store.setLine(q.position, .error_line, "! No open session.");
                try store.appendLine(.tip, copy.tip_no_session);
                continue;
            };

            const active = try Active.init(self.gpa, q);
            const result = beginVerb(session, active, store, progress) catch |err| {
                defer active.deinit();
                try finishErr(store, active.position, err);
                if (err == error.Usage) try store.appendLine(.tip, copy.tip_missing_verb);
                continue;
            };
            switch (result) {
                .finished => active.deinit(),
                .waiting => {
                    self.active = active;
                    try self.advanceSession(session, store, 0);
                },
            }
        }
    }

    fn beginVerb(session: *driver.Session, active: *Active, store: *blocks.Store, progress: *teach.Progress) !StartResult {
        const tokens = active.tokens;
        // Exhaustive on the registry's SessionVerb: a new member fails to
        // compile here instead of dying as a runtime usage error.
        const sverb = sessionVerbOf(tokens[0]) orelse return error.Usage;

        switch (sverb) {
            .publish => {
                try runPublish(session, tokens, active.position, store, progress);
                return .finished;
            },
            .fetch => {
                if (tokens.len < 2) return error.Usage;
                const vow = try session.beginFetch(tokens[1]);
                try vow.on(.{ .ctx = &active.flag, .func = driver.SettleFlag.fire });
                return .waiting;
            },
            .call, .tell => {
                if (tokens.len < 3) return error.Usage;
                const target_tok = tokens[1];
                // Borrowed for this call only: `send`/`tell` and the compose
                // primitive all clone the message before returning.
                const args = try ocapn.parseArgsList(active.gpa, tokens[3..]);
                defer active.gpa.free(args);

                if (try ocapn.parseImportTarget(target_tok)) |raw| {
                    const target = session.runtime.core.capabilityFromRaw(raw);
                    if (sverb == .tell) {
                        try session.tell(target, active.tokens[2], args);
                        try store.setLine(active.position, .result, "told");
                        if (progress.glossOnce("tell")) |g| {
                            var gbuf: [256]u8 = undefined;
                            const gm = std.mem.print(&gbuf, "↳ {s}", .{g}) catch "↳ ok";
                            try store.appendLine(.gloss, gm);
                        }
                        return .finished;
                    }
                    const vow = try session.send(target, active.tokens[2], args);
                    try vow.on(.{ .ctx = &active.flag, .func = driver.SettleFlag.fire });
                    return .waiting;
                }

                // A name target rides the driver's cooperative compose: one
                // begin chains fetch-then-deliver inside the driver, and this
                // queue just waits on the terminal listener.
                const listener = actors.Listener{ .ctx = &active.flag, .func = driver.SettleFlag.fire };
                // `begin*Named` owns `pending.msg_arena` from the moment it
                // initializes it, and its own errdefer frees it on any failure.
                // Only claim it here once the call has returned, or a refusal
                // frees the arena twice.
                if (sverb == .tell) {
                    try session.beginTellNamed(&active.pending, target_tok, active.tokens[2], args, listener);
                } else {
                    try session.beginSendNamed(&active.pending, target_tok, active.tokens[2], args, listener);
                }
                active.composed = true;
                return .waiting;
            },
        }
    }
};

/// Lift a fetch settlement's reference into the session's opaque capability
/// id: the number the fetch result line shows and `#N` feeds back.
fn capIdFromFetch(session_opt: ?*driver.Session, settled: driver.Settled) !u64 {
    const session = session_opt orelse return driver.Error.ConnectionClosed;
    return switch (settled) {
        .fulfilled => |arg| switch (arg) {
            .reference => |reference| (try session.runtime.core.liftCapability(session.hs, reference)).raw(),
            else => driver.Error.FetchNotACapability,
        },
        .broken => error.FetchBroken,
        .give => driver.Error.FetchNotACapability,
    };
}

fn runPublish(session: *driver.Session, tokens: []const []const u8, position: blocks.Position, store: *blocks.Store, progress: *teach.Progress) !void {
    // Matches the command line: the name defaults to greeter.
    const name = if (tokens.len < 2) "greeter" else tokens[1];
    ocapn.publishBuiltin(session, name) catch |err| {
        try finishErr(store, position, err);
        return;
    };
    var buf: [128]u8 = undefined;
    const msg = std.mem.print(&buf, "published {s}", .{name}) catch "published";
    try store.setLine(position, .result, msg);
    if (progress.glossOnce("publish")) |g| {
        var gbuf: [256]u8 = undefined;
        const gm = std.mem.print(&gbuf, "↳ {s}", .{g}) catch "↳ ok";
        try store.appendLine(.gloss, gm);
    }
}

const flashForVerb = flash_mod.flashForVerb;

fn finishErr(store: *blocks.Store, position: blocks.Position, err: anyerror) !void {
    var buf: [128]u8 = undefined;
    const msg = std.mem.print(&buf, "! {s}", .{@errorName(err)}) catch "! error";
    try store.setLine(position, .error_line, msg);
    if (err == error.WaitTimedOut) {
        try store.appendLine(.tip, "tip: Esc cancels. Fetch a name, then call #<cap> with the id it prints");
        return;
    }
    if (copy.tipForErrorDetail(@errorName(err))) |tip| {
        var tbuf: [256]u8 = undefined;
        const tm = std.mem.print(&tbuf, "tip: {s}", .{tip}) catch tip;
        try store.appendLine(.tip, tm);
    }
}
