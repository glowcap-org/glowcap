//! Run `zig build bench-promise-projection` to measure two Host events beside
//! 1 and then 4,096 other promise rows, which a second session lifted from its
//! own pending answers. `pass-back` times the feed of the deliver frames in
//! which a partner passes back a promise the Host projected to it, including
//! the lift and the reader's turn. That phase finds the promise from the
//! projection's own answer, so it does not walk the Host's other promises.
//! `close` times the release of the session that holds the projection, which
//! breaks its own promise and withdraws a delivery on the other client's
//! answer. Every other answer has a delivery of its own.
//! `zig build profile-promise-projection` attributes each phase
//! under callgrind. Further closes compare grouped and alternating
//! tells and observed calls on a single promise. `--smoke` runs small counts.
//! Pass `-- --fanout` to measure one promise across many recipient sessions.
const std = @import("std");
const glowcap = @import("glowcap");
const profile = @import("support/profile.zig");
const nowNs = @import("support/clock.zig").nowNs;

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

/// Holds its first argument while `hold` is set, so a lifted answer's row
/// stays, and otherwise gives it back at once.
const Reader = struct {
    var received: usize = 0;
    var hold: bool = true;
    var held: [4_200]driver.Capability = undefined;
    var held_len: usize = 0;

    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        const cap = try args.capability(0);
        if (!hold) {
            received += 1;
            ht.releaseValues(&.{.{ .capability = cap }});
            return .{ .void = {} };
        }
        if (held_len == held.len) return error.ReaderFull;
        held[held_len] = cap;
        held_len += 1;
        return .{ .void = {} };
    }

    fn releaseAll(host: *Host) void {
        for (held[0..held_len]) |cap| host.releaseCapabilityTerminal(cap);
        received = 0;
        held_len = 0;
        hold = true;
    }
};

/// Defers every answer and parks the resolver.
const Greeter = struct {
    var resolver: u64 = 0;

    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        resolver = try ht.deferAnswer();
        return .{ .void = {} };
    }
};

/// The highest import position the client holds.
const Newest = struct {
    position: u64 = 0,

    fn take(self: *Newest, view: glowcap.ocapn.session.ImportView) void {
        if (view.refcount != 0) self.position = @max(self.position, view.position.int());
    }

    fn of(peer: *const glowcap.ocapn.engine.Peer) u64 {
        var newest: Newest = .{};
        glowcap.ocapn.session.inspect.forEachImport(&peer.session_state, &newest, Newest.take);
        return newest.position;
    }
};

const Fetched = struct {
    settled: bool = false,

    fn record(ctx: ?*anyopaque, _: actors.Resolution) void {
        const self: *Fetched = @ptrCast(@alignCast(ctx.?));
        self.settled = true;
    }
};

/// One dialer Host's session to the measured Host, with the reader and the
/// greeter it imported.
const Client = struct {
    host: Host,
    session: *HostSession,
    served: *HostSession,
    reader: u64 = 0,
    greeter: u64 = 0,
    /// Past the positions the client's own fetches take.
    next_answer: u64 = 100,

    fn open(self: *Client, gpa: std.mem.Allocator, seed: u8, served_host: *Host, designator: []const u8) !void {
        self.* = .{ .host = undefined, .session = undefined, .served = undefined };
        self.host = try Host.init(gpa, @splat(seed), @splat(seed +% 1), options());
        try self.host.ensureAdvertisedLocator("tcp");
        const locator: model.PeerLocator = .{ .transport = "tcp", .designator = designator, .hints = model.Hints.emptyFalse() };
        try served_host.setAdvertisedLocator(locator);
        self.served = try served_host.openAcceptedAdvertised("tcp");
        self.session = try self.host.openDialedLocator(locator);
        try self.shuttle(served_host);
        _ = try self.served.served.publish(&served_host.vat, "reader", driver.core.Hosting(Reader), .{ .inner = .{} });
        _ = try self.served.served.publish(&served_host.vat, "greeter", driver.core.Hosting(Greeter), .{ .inner = .{} });
        self.reader = try self.fetch(served_host, "reader");
        self.greeter = try self.fetch(served_host, "greeter");
    }

    fn peer(self: *Client) *glowcap.ocapn.engine.Peer {
        return self.session.served.port.peer;
    }

    /// Move frames both ways until neither side has any.
    fn shuttle(self: *Client, served_host: *Host) !void {
        while (true) {
            _ = try self.host.flushHeldReleases();
            _ = try served_host.flushHeldReleases();
            try self.peer().stepToIdle();
            var moved = false;
            while (try self.session.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try served_host.feed(self.served, frame.view());
                moved = true;
            }
            while (try self.served.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try self.host.feed(self.session, frame.view());
                moved = true;
            }
            if (!moved) return;
        }
    }

    /// Fetch `name` and return the one import it added: a fetch settles to a
    /// routed reference, so the position is the newest held import.
    fn fetch(self: *Client, served_host: *Host, name: []const u8) !u64 {
        const before = Newest.of(self.peer());
        var fetched: Fetched = .{};
        try self.host.vowOn(try self.host.fetch(self.session, name), .{ .ctx = &fetched, .func = Fetched.record });
        try self.shuttle(served_host);
        const after = Newest.of(self.peer());
        if (!fetched.settled or after <= before) return error.FetchUnsettled;
        return after;
    }

    /// Ask the greeter a question and return its answer position.
    fn ask(self: *Client) !u64 {
        const answer = self.next_answer;
        self.next_answer += 1;
        try self.peer().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(self.greeter) },
            .args = &.{.{ .symbol = "greet" }},
            .answer = .from(answer),
        } });
        return answer;
    }

    /// Pass the open question at `answer` to the reader.
    fn passAnswer(self: *Client, answer: u64) !void {
        try self.peer().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(self.reader) },
            .args = &.{ .{ .symbol = "read" }, .{ .reference = .{ .promise = .{ .answer_position = .from(answer) } } } },
        } });
    }

    /// Pass the measured Host's promise export at `position` to the reader.
    fn passProjection(self: *Client, position: u64) !void {
        try self.peer().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(self.reader) },
            .args = &.{ .{ .symbol = "read" }, .{ .reference = .{ .far = model.FarRef.promise(position) } } },
        } });
    }
};

fn options() Host.Options {
    return .{ .thread_policy = .unchecked, .verify_partner = false };
}

const Order = enum { grouped, alternating, grouped_calls, alternating_calls };

const Breaks = struct {
    count: usize = 0,

    fn record(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const self: *Breaks = @ptrCast(@alignCast(ctx.?));
        if (resolution == .broken) self.count += 1;
    }
};

/// Same callers, same number of deliveries. Only the order changes.
fn sharedClose(io: std.Io, host: *Host, staying: *HostSession, leaving: *HostSession, breaks: *Breaks, order: Order, pairs: usize) !void {
    const target = Reader.held[0];
    const id = host.capabilities.resolve(target).?.deferred;
    var arena = std.heap.ArenaAllocator.init(host.allocator);
    defer arena.deinit();
    const calls = order == .grouped_calls or order == .alternating_calls;
    for (0..2 * pairs) |i| {
        const withdraw = switch (order) {
            .grouped, .grouped_calls => i < pairs,
            .alternating, .alternating_calls => i % 2 == 0,
        };
        if (withdraw and calls) {
            const vow = try host.sendValues(leaving, target, "call", &.{}, arena.allocator());
            try host.vowOn(vow, .{ .ctx = breaks, .func = Breaks.record });
        } else {
            try host.tellValues(if (withdraw) leaving else staying, target, "waiting", &.{}, arena.allocator());
        }
    }

    profile.begin();
    const start = nowNs(io);
    try host.releaseSession(leaving);
    const elapsed = nowNs(io) - start;
    profile.end(@tagName(order));
    if (breaks.count != (if (calls) pairs else 0)) return error.UnexpectedBreakCount;

    const row = host.capability_promises.getPtr(id) orelse return error.OtherRowsMissing;
    const deliveries = row.operations().unpopped();
    if (row.state != .pending or deliveries.len != pairs) return error.UnrelatedDeliveryChanged;
    for (deliveries) |*op| if (op.owner() != staying.peer_handle) return error.DeliveryStillQueued;
    std.debug.print("shared_promise order={s} pairs={d} close_ns={d}\n", .{ @tagName(order), pairs, elapsed });
}

const ReleaseOrder = enum { oldest, newest, oldest_shared, newest_shared };

fn cancelCalls(io: std.Io, host: *Host, session: *HostSession, other: *HostSession, order: ReleaseOrder, count: usize) !void {
    const target = Reader.held[0];
    const id = host.capabilities.resolve(target).?.deferred;
    const before = session.pendingOperations();
    var arena = std.heap.ArenaAllocator.init(host.allocator);
    defer arena.deinit();
    const shared = order == .oldest_shared or order == .newest_shared;
    const vows = try arena.allocator().alloc(u64, count);
    if (shared) try host.tellValues(other, target, "first", &.{}, arena.allocator());
    for (vows) |*vow| vow.* = try host.sendValues(session, target, "cancel", &.{}, arena.allocator());
    if (shared) try host.tellValues(other, target, "last", &.{}, arena.allocator());
    if (order == .newest or order == .newest_shared) std.mem.reverse(u64, vows);

    profile.begin();
    const start = nowNs(io);
    for (vows) |vow| try host.vowRelease(vow);
    const elapsed = nowNs(io) - start;
    profile.end(@tagName(order));

    const row = host.capability_promises.getPtr(id) orelse return error.OtherRowsMissing;
    if (session.pendingOperations() != before) return error.DeliveryStillQueued;
    const live = row.operations().unpopped();
    if (shared) {
        if (live.len != 2) return error.UnrelatedDeliveryChanged;
        for (live, [_][]const u8{ "first", "last" }) |*op, verb| {
            if (op.owner() != other.peer_handle or op.action != .tell or
                !std.mem.eql(u8, op.action.tell.verb orelse return error.MissingVerb, verb))
                return error.UnrelatedDeliveryChanged;
        }
    } else if (live.len != 0) return error.DeliveryStillQueued;
    std.debug.print("cancel_calls order={s} calls={d} cancel_ns={d}\n", .{ @tagName(order), count, elapsed });
}

/// Isolate projection lookup from handshake and traffic. The two clients
/// in `measure` supply a live promise. The other sessions need only their
/// own export and answer tables.
fn measureFanout(io: std.Io, host: *Host, target: driver.Capability, count: usize) !void {
    const sessions = try host.allocator.alloc(*HostSession, count);
    defer host.allocator.free(sessions);
    for (sessions) |*session| session.* = try host.openAcceptedAdvertised("tcp");
    const id = host.capabilities.resolve(target).?.deferred;
    inline for (.{ "create", "reuse", "forget" }) |phase| {
        var buf: [32]u8 = undefined;
        const name = try phaseName(&buf, phase, count);
        const forget = comptime std.mem.eql(u8, phase, "forget");
        profile.begin();
        const start = nowNs(io);
        for (sessions) |session| {
            if (forget) try host.releaseSession(session) else _ = try host.lowerCapability(session, target);
        }
        const elapsed = nowNs(io) - start;
        profile.end(name);
        const row = host.capability_promises.getPtr(id) orelse return error.OtherRowsMissing;
        if (row.projections.items.len != (if (forget) 0 else count)) return error.WrongProjectionCount;
        std.debug.print("promise_fanout phase={s} recipients={d} total_ns={d}\n", .{ phase, count, elapsed });
    }
}

const Scenario = union(enum) { projection: usize, fanout: usize, shared: Order, cancel: ReleaseOrder };

fn measure(io: std.Io, gpa: std.mem.Allocator, scenario: Scenario, smoke: bool) !void {
    var breaks: Breaks = .{};
    var host = try Host.init(gpa, @splat(0x51), @splat(0x52), options());
    defer host.deinit();
    defer Reader.releaseAll(&host);
    var crowd: Client = undefined;
    try crowd.open(gpa, 0x61, &host, "127.0.0.1:7201");
    defer crowd.host.deinit();
    var holder: Client = undefined;
    try holder.open(gpa, 0x71, &host, "127.0.0.1:7202");
    defer holder.host.deinit();

    // The other rows: each a pending answer of the crowd's that the reader lifted.
    const others = switch (scenario) {
        .projection => |count| count,
        .shared, .cancel, .fanout => 1,
    };
    const first_other = crowd.next_answer;
    for (0..others) |_| _ = try crowd.ask();
    try crowd.shuttle(&host);
    for (first_other..crowd.next_answer) |answer| try crowd.passAnswer(answer);
    try crowd.shuttle(&host);
    if (host.capability_promises.count() != others) return error.OtherRowsMissing;

    if (scenario == .fanout) return measureFanout(io, &host, Reader.held[0], scenario.fanout);
    if (scenario == .cancel)
        return cancelCalls(io, &host, holder.served, crowd.served, scenario.cancel, if (smoke) 8 else 512);
    if (scenario == .shared)
        return sharedClose(io, &host, crowd.served, holder.served, &breaks, scenario.shared, if (smoke) 8 else 512);

    const passes: usize = if (smoke) 8 else 256;
    // The owner: a lifted answer of the holder's, projected back to it.
    const owner_answer = try holder.ask();
    try holder.shuttle(&host);
    try holder.passAnswer(owner_answer);
    try holder.shuttle(&host);
    if (Reader.held_len != others + 1) return error.NoOwner;
    const owner = Reader.held[others];
    _ = try holder.ask();
    try holder.shuttle(&host);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try host.resolverFulfillValue(Greeter.resolver, .{ .capability = owner }, arena.allocator());
    try holder.shuttle(&host);
    const id = switch (host.capabilities.resolve(owner) orelse return error.NoOwner) {
        .deferred => |promise| promise,
        .local, .remote => return error.NoOwner,
    };
    const row = host.capability_promises.getPtr(id) orelse return error.NoOwner;
    if (row.projections.items.len != 1) return error.NoProjection;
    const position = row.projections.items[0].export_position.int();

    Reader.hold = false;
    // Encode every pass first, so the window holds only the measured Host.
    var frames: std.ArrayList(glowcap.foundation.Frame) = .empty;
    defer {
        for (frames.items) |*frame| frame.deinit();
        frames.deinit(gpa);
    }
    for (0..passes) |_| try holder.passProjection(position);
    try holder.peer().stepToIdle();
    while (try holder.session.takeOutbound()) |taken| {
        var frame = taken;
        errdefer frame.deinit();
        try frames.append(gpa, frame);
    }

    var phase: [32]u8 = undefined;
    const pass_back_phase = try phaseName(&phase, "pass-back", others);
    profile.begin();
    const pass_back_start = nowNs(io);
    for (frames.items) |*frame| try host.feed(holder.served, frame.view());
    const pass_back_elapsed = nowNs(io) - pass_back_start;
    profile.end(pass_back_phase);
    if (Reader.received != passes) return error.MissingPass;
    // Every pass lifted as the owner, so no pass added a row.
    if (host.capability_promises.count() != others + 1) return error.PassMadeRow;
    try holder.shuttle(&host);

    // Keep every unrelated queue live. The holder joins the last queue,
    // so its close must preserve the other client's earlier delivery.
    for (Reader.held[0..others]) |cap|
        try host.tellValues(crowd.served, cap, "other", &.{}, arena.allocator());
    // Closing the holder must withdraw it without settling its target.
    const target = Reader.held[others - 1];
    try host.tellValues(holder.served, target, "waiting", &.{}, arena.allocator());
    const target_id = host.capabilities.resolve(target).?.deferred;
    if (host.capability_promises.get(target_id).?.operationCount() != 2) return error.MissingDelivery;

    const close_phase = try phaseName(&phase, "close", others);
    profile.begin();
    const close_start = nowNs(io);
    try host.releaseSession(holder.served);
    const close_elapsed = nowNs(io) - close_start;
    profile.end(close_phase);

    // A cheap close must still break the right promise and leave the
    // other session's answers pending. Check outside the measured phase.
    if (host.capability_promises.get(id).?.state != .broken) return error.OwnerStillPending;
    for (Reader.held[0..others]) |cap| {
        const other = host.capabilities.resolve(cap).?.deferred;
        const pending = host.capability_promises.getPtr(other) orelse return error.OtherRowsMissing;
        if (pending.state != .pending) return error.UnrelatedPromiseChanged;
        const deliveries = pending.operations().unpopped();
        if (deliveries.len != 1 or deliveries[0].owner() != crowd.served.peer_handle) return error.UnrelatedDeliveryChanged;
    }

    const pass_ns = @as(f64, @floatFromInt(pass_back_elapsed)) / @as(f64, @floatFromInt(passes));
    const close_ns: f64 = @floatFromInt(close_elapsed);
    std.debug.print("promise_projection others={d} passes={d} pass_back_ns={d:.1} close_ns={d:.1}\n", .{ others, passes, pass_ns, close_ns });
}

/// The callgrind part name for one phase at one row count.
fn phaseName(buffer: *[32]u8, comptime kind: []const u8, others: usize) ![:0]const u8 {
    const name = try std.mem.print(buffer[0 .. buffer.len - 1], kind ++ "-{d}", .{others});
    buffer[name.len] = 0;
    return buffer[0..name.len :0];
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var smoke = false;
    var fanout = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--fanout")) fanout = true;
        if (std.mem.eql(u8, arg, "--smoke")) smoke = true;
    }
    if (fanout) {
        const sizes: []const usize = if (smoke) &.{ 1, 128 } else &.{ 1, 32, 96, 256, Host.default_max_sessions - 2 };
        for (sizes) |n| try measure(io, gpa, .{ .fanout = n }, smoke);
        return;
    }
    const counts: []const usize = if (smoke) &.{ 1, 64 } else &.{ 1, 4_096 };
    for (counts) |others| try measure(io, gpa, .{ .projection = others }, smoke);
    for (std.enums.values(ReleaseOrder)) |order| try measure(io, gpa, .{ .cancel = order }, smoke);
    for (std.enums.values(Order)) |order| try measure(io, gpa, .{ .shared = order }, smoke);
}
