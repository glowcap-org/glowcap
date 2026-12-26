//! A tell queued on an inline give, whose settle has not run when the session
//! it will go to ends. The queued settle names the exporter's route, so that
//! session is owed the tell. A finish and a stream's end wait for it, and a
//! transport that is gone reports it as discarded output.
const std = @import("std");
const fixture = @import("settle_fixture.zig");
const h = @import("../harness.zig");
const Fixture = fixture.Fixture;
const Gift = fixture.Gift;
const a = std.testing.allocator;

/// Queue a tell on the promise with no slice for the Host to run it in.
fn tellPending(f: *Fixture) !void {
    const quantum = f.recipient.opts.host_work_quantum;
    f.recipient.opts.host_work_quantum = 0;
    defer f.recipient.opts.host_work_quantum = quantum;
    try f.recipient.tellValues(f.r_to_g.a, f.promise, "note", &.{}, f.arena.allocator());
    try std.testing.expect(f.promiseIs(.pending));
    try std.testing.expect(!f.dialed.served.hasOutbound());
}

test "core host: a transport close reports a tell whose settle has not run" {
    for ([_]bool{ false, true }) |told| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        // The withdraw's own answer release is not output the close reports.
        if (told) try tellPending(&f);
        const closed = f.recipient.transportClosed(f.dialed, "transport gone", 0);
        if (told) try std.testing.expectError(error.QueuedOutputDiscarded, closed) else try closed;
        try std.testing.expect(f.dialed.isTerminating());
    }
}

test "core host: a finish delivers a tell whose settle has not run" {
    // The session the tell goes to finishes, then the one it was queued on.
    for ([_]bool{ false, true }) |source| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try tellPending(&f);
        const finishing = if (source) f.r_to_g.a else f.dialed;
        try f.recipient.beginSessionClose(finishing, .{ .finish = .unbounded }, 0);
        // The drain reaches the finishing session before the queued settle.
        f.recipient.next_work_lane = .session;
        for (0..8) |_| {
            try f.recipient.progressSessionCloses(0);
            _ = try h.drainActions(a, &f.hosts(), &f.dials);
            _ = try h.shuttle(f.r_to_e);
        }
        try std.testing.expect(finishing.isTerminating());
        try std.testing.expectEqual(@as(usize, 1), Gift.told);
    }
}

test "core host: a stream's end waits for a tell whose settle has not run" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try std.testing.expect(!f.dialed.owesOutput());
    try tellPending(&f);
    try std.testing.expect(f.dialed.owesDrive() and f.dialed.owesOutput());
    try h.pumpToQuiescence(a, &f.hosts(), &f.pairs(), &f.dials);
    try std.testing.expect(!f.dialed.owesDrive() and !f.dialed.owesOutput());
    try std.testing.expectEqual(@as(usize, 1), Gift.told);
}
