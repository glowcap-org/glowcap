//! Local time-travel: snapshots share state copy-on-write, restore is
//! per-revision and reusable, deep-owning state round-trips leak-free,
//! persistent actors share without a clone method, functional become keeps
//! old revisions old, an actor id is never reissued after restore, and a
//! restore rewinds a hosted actor's state while its network session keeps going.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const Turn = actors.Turn;
const Message = actors.Message;
const Delivery = actors.Delivery;
const capture = @import("../../support/capture.zig");
const cross_peer = @import("../../support/cross_peer.zig");
const peer_fixture = @import("../../support/peer_fixture.zig");
const poison = @import("../../support/poison.zig");

const harness = @import("harness.zig");
const Counter = harness.Counter;
const Greeter = harness.Greeter;
const getN = harness.getN;
const Forwarder = harness.Forwarder;
const MutateThenRead = harness.MutateThenRead;
const Sink = harness.Sink;
const LabelHolder = harness.LabelHolder;
const PersistentCounter = harness.PersistentCounter;

// --- Local time-travel: snapshot / restore -------------------------------
//
// Tier 2 (copy-on-write) covers mutable actors that opt into snapshots with a
// `clone` method; tier 3 (functional become) covers persistent actors that
// never mutate `self`. The testing allocator fails any test that leaks, so a
// green run is also the proof that every shared box and every clone is freed
// exactly once.

/// A mutable counter that opts into snapshots with a deep `clone`. Its `self`
/// is its state, the tier-2 flavor: the vat copies-on-write a shared box before
/// a turn mutates it.
const CloneCounter = struct {
    n: i64,

    pub fn handle(self: *CloneCounter, turn: *Turn, msg: Delivery) !model.Argument {
        _ = turn;
        if (msg.is("get")) return .{ .integer = self.n };
        if (msg.is("increment")) {
            self.n += 1;
            return .{ .void = {} };
        }
        return error.NoSuchMethod;
    }

    pub fn clone(self: *const CloneCounter, allocator: std.mem.Allocator) std.mem.Allocator.Error!CloneCounter {
        _ = allocator;
        return .{ .n = self.n };
    }
};

fn captureTwice(allocator: std.mem.Allocator) !void {
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();
    _ = try vat.spawn(CloneCounter, .{ .n = 1 });
    var first = try vat.snapshot();
    defer first.deinit();
    var second = try vat.snapshot();
    defer second.deinit();
}

test "snapshot capture releases the origin on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, captureTwice, .{});
}

test "snapshot restore refuses matching actor ids from a previous Vat at the same address" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    var snap = blk: {
        defer vat.deinit();
        _ = try vat.spawn(CloneCounter, .{ .n = 42 });
        break :blk try vat.snapshot();
    };
    defer snap.deinit();

    vat = actors.Vat.init(allocator);
    defer vat.deinit();
    const counter = try vat.spawn(CloneCounter, .{ .n = 7 });
    try std.testing.expect(snap.boxes.contains(counter.local));
    try std.testing.expectError(error.ForeignSnapshot, vat.restore(&snap));
    var local = try vat.snapshot();
    defer local.deinit();
    try std.testing.expectError(error.ForeignSnapshot, vat.restore(&snap));
    try std.testing.expectEqual(@as(i64, 7), try getN(&vat, counter));
}

test "snapshot shares state and copy-on-write isolates a later mutation" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    const counter = try vat.spawn(CloneCounter, .{ .n = 0 });
    _ = try vat.near(counter, .{ .verb = "increment" }); // n = 1

    var snap = try vat.snapshot();
    defer snap.deinit();

    // The next turn mutates a *shared* box, so copy-on-write must clone it first;
    // the snapshot's copy keeps n = 1.
    _ = try vat.near(counter, .{ .verb = "increment" }); // live n = 2
    try std.testing.expectEqual(@as(i64, 2), try getN(&vat, counter));

    try vat.restore(&snap);
    try std.testing.expectEqual(@as(i64, 1), try getN(&vat, counter));
}

test "two independent snapshots each restore their own revision and are reusable" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    const counter = try vat.spawn(CloneCounter, .{ .n = 0 });

    var s0 = try vat.snapshot(); // n = 0
    defer s0.deinit();
    _ = try vat.near(counter, .{ .verb = "increment" }); // n = 1
    var s1 = try vat.snapshot(); // n = 1
    defer s1.deinit();
    _ = try vat.near(counter, .{ .verb = "increment" }); // n = 2

    try vat.restore(&s0);
    try std.testing.expectEqual(@as(i64, 0), try getN(&vat, counter));
    try vat.restore(&s1);
    try std.testing.expectEqual(@as(i64, 1), try getN(&vat, counter));
    // Reusable: the same snapshot restores again.
    try vat.restore(&s0);
    try std.testing.expectEqual(@as(i64, 0), try getN(&vat, counter));
}

test "a non-cloneable, non-persistent actor makes snapshot fail NotSnapshottable" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    // `Counter` (above) defines no `clone` and is not persistent.
    const counter = try vat.spawn(Counter, .{ .n = 0 });
    try std.testing.expectError(actors.Error.NotSnapshottable, vat.snapshot());
    // The vat is left usable: the failed snapshot shared nothing it kept.
    _ = try vat.near(counter, .{ .verb = "increment" });
    try std.testing.expectEqual(@as(i64, 1), try getN(&vat, counter));
}

test "snapshot and restore refuse a non-quiescent vat with NotQuiescent" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    const counter = try vat.spawn(CloneCounter, .{ .n = 0 });
    // A queued (undriven) send leaves the vat non-quiescent.
    _ = try vat.send(counter, .{ .verb = "increment" });
    try std.testing.expectError(actors.Error.NotQuiescent, vat.snapshot());

    // A snapshot taken at quiescence cannot be restored mid-queue either.
    try vat.drive();
    var snap = try vat.snapshot();
    defer snap.deinit();
    _ = try vat.send(counter, .{ .verb = "increment" });
    try std.testing.expectError(actors.Error.NotQuiescent, vat.restore(&snap));
    try vat.drive();
}

/// A mutable actor whose state owns heap (a label), so a snapshot must deep-copy
/// it on write and a restore must free the live copy, the leak check is the
/// assertion.
const Ledger = struct {
    allocator: std.mem.Allocator,
    label: []u8,
    n: i64 = 0,

    pub fn handle(self: *Ledger, turn: *Turn, msg: Delivery) !model.Argument {
        _ = turn;
        if (msg.is("label")) return .{ .bytes = self.label };
        if (msg.is("relabel")) {
            const fresh = try self.allocator.dupe(u8, try msg.argBytes(0));
            self.allocator.free(self.label);
            self.label = fresh;
            self.n += 1;
            return .{ .void = {} };
        }
        return error.NoSuchMethod;
    }

    pub fn clone(self: *const Ledger, allocator: std.mem.Allocator) std.mem.Allocator.Error!Ledger {
        const label = try allocator.dupe(u8, self.label);
        return .{ .allocator = allocator, .label = label, .n = self.n };
    }

    pub fn deinit(self: *Ledger, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
    }
};

test "snapshot deep-copies heap-owning state and restores it leak-free" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    const ledger = try vat.spawn(Ledger, .{ .allocator = allocator, .label = try allocator.dupe(u8, "v0") });

    var snap = try vat.snapshot();
    defer snap.deinit();

    // Relabel mutates a shared, heap-owning box: copy-on-write must deep-clone
    // the label so freeing the live "v1" never touches the snapshot's "v0".
    _ = try vat.near(ledger, .{ .verb = "relabel", .args = &.{.{ .bytes = "v1" }} });
    try std.testing.expectEqualStrings("v1", (try vat.near(ledger, .{ .verb = "label" })).bytes);

    try vat.restore(&snap);
    try std.testing.expectEqualStrings("v0", (try vat.near(ledger, .{ .verb = "label" })).bytes);
}

test "a persistent actor snapshots with no clone method (share-only)" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    const counter = try vat.spawn(PersistentCounter, .{ .n = 5 });
    // No `clone`, yet the snapshot succeeds: the persistent flavor is admitted by
    // sharing alone, which `NotSnapshottable` would reject for a mutable actor.
    var snap = try vat.snapshot();
    defer snap.deinit();
    try std.testing.expectEqual(@as(i64, 5), try getN(&vat, counter));
}

test "functional become installs the new value while snapshots keep the old" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    const counter = try vat.spawn(PersistentCounter, .{ .n = 0 });
    _ = try vat.near(counter, .{ .verb = "increment" }); // become -> 1

    var snap = try vat.snapshot(); // shares the n = 1 value
    defer snap.deinit();

    _ = try vat.near(counter, .{ .verb = "increment" }); // become -> 2, new box
    try std.testing.expectEqual(@as(i64, 2), try getN(&vat, counter));

    try vat.restore(&snap);
    try std.testing.expectEqual(@as(i64, 1), try getN(&vat, counter));
}

/// A hundred distinct actors, each near-calling the next and each staging a `become`,
/// so all ten installs land as the stack unwinds. Every stage runs before any
/// install, so each one sees the same empty retire list: a reservation of one
/// slot per stage reserves one slot in total, not ten.
const ChainLink = struct {
    pub const snapshot_persistent = true;
    next: ?actors.Ref,
    n: i64,

    pub fn handle(self: *const ChainLink, turn: *Turn, msg: Delivery) !model.Argument {
        if (!msg.is("go")) return error.NoSuchMethod;
        // Stage before descending, so every frame in the chain has a become
        // pending before the first one installs.
        try turn.become(ChainLink, .{ .next = self.next, .n = self.n + 1 });
        if (self.next) |next| _ = try turn.near(next, .{ .verb = "go" });
        return .{ .integer = self.n };
    }
};

test "a chain of nested becomes installs every one of them" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    var next: ?actors.Ref = null;
    var made: usize = 0;
    while (made < 100) : (made += 1) {
        next = try vat.spawn(ChainLink, .{ .next = next, .n = 0 });
    }

    _ = try vat.near(next.?, .{ .verb = "go" });
    // Every link ran once and became, so a second pass sees n == 1 throughout.
    try std.testing.expectEqual(@as(i64, 1), (try vat.near(next.?, .{ .verb = "go" })).integer);
}

test "an actor id is never reissued after a restore" {
    const allocator = std.testing.allocator;
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();

    var snap = try vat.snapshot();
    defer snap.deinit();

    // Spawn after the snapshot, then rewind past it. The actor is gone from the
    // heap, but an id is what the export table maps a wire position to, and that
    // table is not part of a snapshot: a partner handed this actor's id may
    // still be holding a capability that names it.
    const before = try vat.spawn(CloneCounter, .{ .n = 0 });
    try vat.restore(&snap);

    // So the next spawn must not be handed that id back. If the counter
    // rewound with the heap, this actor would answer for the one the partner
    // was granted.
    const after = try vat.spawn(CloneCounter, .{ .n = 7 });
    try std.testing.expect(before.local != after.local);
}

test "state a restore discards is cleaned up at the next turn, against the restored table" {
    const Trace = struct {
        subject: actors.Ref = undefined,
        created: ?actors.Ref = null,
        observed: ?i64 = null,
        drops: usize = 0,
    };
    const State = struct {
        pub const snapshot_persistent = true;
        vat: *actors.Vat,
        trace: *Trace,
        armed: bool = false,
        grow: bool,
        pub fn handle(self: *const @This(), turn: *Turn, msg: Delivery) !model.Argument {
            if (msg.is("get")) return .{ .integer = @intFromBool(self.armed) };
            var next = self.*;
            next.armed = true;
            try turn.become(@This(), next);
            return .{ .void = {} };
        }
        pub fn deinit(self: *@This(), _: std.mem.Allocator) void {
            if (!self.armed or self.vat.tearing_down) return;
            self.trace.drops += 1;
            const reply = self.vat.near(self.trace.subject, .{ .verb = "get" }) catch unreachable;
            self.trace.observed = reply.integer;
            const capacity = self.vat.actors.capacity();
            while (true) {
                self.trace.created = self.vat.spawn(Counter, .{ .n = 42 }) catch unreachable;
                if (!self.grow or self.vat.actors.capacity() != capacity) break;
            }
        }
    };
    for ([_]bool{ false, true }) |grow| {
        var vat = actors.Vat.init(std.testing.allocator);
        defer vat.deinit();
        var trace: Trace = .{};
        trace.subject = try vat.spawn(State, .{ .vat = &vat, .trace = &trace, .grow = grow });
        var snap = try vat.snapshot();
        defer snap.deinit();
        _ = try vat.near(trace.subject, .{ .verb = "arm" });
        try vat.restore(&snap);
        try std.testing.expectEqual(@as(usize, 0), trace.drops);
        try std.testing.expect(vat.hasRetiredState());
        // The next turn's opening runs the discarded state's destructor,
        // which calls into the restored actors and grows their table.
        try std.testing.expectEqual(@as(i64, 0), (try vat.near(trace.subject, .{ .verb = "get" })).integer);
        try std.testing.expectEqual(@as(usize, 1), trace.drops);
        try std.testing.expectEqual(@as(?i64, 0), trace.observed);
        try std.testing.expectEqual(@as(i64, 42), (try vat.near(trace.created.?, .{ .verb = "get" })).integer);
    }
}

/// The session tables a restore must leave alone, read from each peer.
const SessionTables = struct {
    host_exports: usize,
    host_answers: usize,
    caller_answers: usize,

    fn of(host: *glowcap.ocapn.engine.Peer, caller: *glowcap.ocapn.engine.Peer) SessionTables {
        return .{
            .host_exports = host.session_state.exports.len(),
            .host_answers = host.session_state.outbound_answers.len(),
            .caller_answers = caller.session_state.outbound_answers.len(),
        };
    }
};

fn serveAll(vat: *actors.Vat, port: *actors.Port, peer: *glowcap.ocapn.engine.Peer) !void {
    while (peer.pollEvent()) |ev| {
        var e = ev;
        defer e.deinit();
        _ = try port.serve(vat, &e);
    }
}

test "restore rewinds a hosted actor's state and leaves its network session where it was" {
    const allocator = std.testing.allocator;
    var pair = try glowcap.ocapn.engine.pairing.paired(allocator);
    defer pair.deinit();
    var host = actors.Vat.init(allocator);
    defer host.deinit();
    var host_port = actors.Port.init(allocator, &pair.p2);
    defer host_port.deinit(&host);
    var caller = actors.Vat.init(allocator);
    defer caller.deinit();
    var caller_port = actors.Port.init(allocator, &pair.p1);
    defer caller_port.deinit(&caller);

    const counter = try host.spawn(CloneCounter, .{ .n = 7 });
    try host_port.bindExport(&host, counter, 9);
    try pair.p2.exportObject(9);
    try pair.p1.importObject(9);
    const proxy = try actors.ocap.caretaker(&caller, .{ .far = model.FarRef.object(9) });

    var snap = try host.snapshot();
    defer snap.deinit();

    // The partner bumps the counter over the wire after the snapshot.
    try caller_port.tell(&caller, proxy.proxy, .{ .verb = "increment" });
    try caller.drive();
    try cross_peer.pumpAll(&pair.p1, &pair.p2);
    try serveAll(&host, &host_port, &pair.p2);
    try std.testing.expectEqual(@as(i64, 8), try getN(&host, counter));

    // Restore rewinds the actor and touches no session table on either side.
    const before = SessionTables.of(&pair.p2, &pair.p1);
    try host.restore(&snap);
    try std.testing.expectEqual(@as(i64, 7), try getN(&host, counter));
    try std.testing.expectEqual(before, SessionTables.of(&pair.p2, &pair.p1));

    // The export the partner already holds still reaches the same actor, now
    // at its restored state, and the session keeps numbering its questions
    // forward: two more round trips settle with no abort on either side.
    for ([_]i64{ 7, 8 }, 0..) |expected, round| {
        if (round == 1) {
            try caller_port.tell(&caller, proxy.proxy, .{ .verb = "increment" });
            try caller.drive();
        }
        const answer = try caller_port.send(&caller, proxy.proxy, .{ .verb = "get" });
        var result: i64 = -2;
        try caller.on(answer, .{ .ctx = &result, .func = capture.captureInt });
        try caller.drive();
        try cross_peer.pumpAll(&pair.p1, &pair.p2);
        try serveAll(&host, &host_port, &pair.p2);
        try cross_peer.pumpAll(&pair.p2, &pair.p1);
        try serveAll(&caller, &caller_port, &pair.p1);
        try std.testing.expectEqual(expected, result);
    }
    try std.testing.expect(pair.p1.sessionIsOpen() and pair.p2.sessionIsOpen());
}

/// Answers with bytes it lends from its own state.
const Lender = struct {
    label: [8]u8 = "old-name".*,

    pub fn handle(self: *@This(), _: *Turn, _: Delivery) !model.Argument {
        return .{ .bytes = &self.label };
    }
};

test "a reply lent before a restore is readable until the next turn" {
    var wrapper: poison.PoisonOnFree = .{ .inner = std.testing.allocator };
    var vat = actors.Vat.init(wrapper.allocator());
    defer vat.deinit();
    var before = try vat.snapshot();
    defer before.deinit();

    // The restore drops the lender's row, as a released root does, and its
    // state stays until the turn boundary that ends a lent reply.
    const lender = try vat.spawn(Lender, .{});
    const reply = try vat.near(lender, .{ .verb = "label" });
    try vat.restore(&before);
    try std.testing.expectEqualStrings("old-name", reply.bytes);
    try std.testing.expect(vat.hasRetiredState());
}
