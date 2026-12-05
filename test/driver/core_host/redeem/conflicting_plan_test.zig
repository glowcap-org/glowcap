//! A select-or-dial decision that conflicts with the pending dial for its
//! identity names that dial as its blocker and commits nothing. Once the
//! dial succeeds, is cancelled, or exhausts its routes, the next decision
//! differs.

const std = @import("std");
const glowcap = @import("glowcap");
const fixtures = @import("opening_dial_test.zig");
const harness = @import("../harness.zig");

const model = glowcap.ocapn.model;
const tcp = model.transport.tcp;
const address = "127.0.0.1:7125";

const Ending = enum { success, cancel, exhaustion };

/// `address` with one alternative locator as its route advice.
fn hinted(entries: *[1]model.HintEntry, alternative: []const u8) model.SturdyRef {
    entries.* = .{.{ .name = model.transport.hint_alt_locators, .value = .{ .string = alternative } }};
    return .{
        .peer = .{ .transport = tcp, .designator = address, .hints = .{ .entries = entries } },
        .swissnum = "one",
    };
}

test "core host: a conflicting plan names the dial it waits on" {
    const allocator = std.testing.allocator;
    const first_alt = try model.uri.writePeer(allocator, harness.tcpLocator("127.0.0.1:7126"));
    defer allocator.free(first_alt);
    const second_alt = try model.uri.writePeer(allocator, harness.tcpLocator("127.0.0.1:7127"));
    defer allocator.free(second_alt);
    var first_hints: [1]model.HintEntry = undefined;
    var second_hints: [1]model.HintEntry = undefined;
    const first_ref = hinted(&first_hints, first_alt);
    const second_ref = hinted(&second_hints, second_alt);

    for (std.enums.values(Ending)) |ending| {
        var client = fixtures.newHost(allocator, 0x76);
        defer client.deinit();
        var server = fixtures.newHost(allocator, 0x77);
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer harness.deinitParked(allocator, &dials);

        const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
        // Only the successful dial opens a session for its first route.
        const opened = if (ending == .success) try fixtures.openDial(&client, tcp, first_ref) else null;
        const ticket = if (opened) |dial| dial.ticket else (try fixtures.stageDial(&client, first_ref)).ticket;
        const blocker = blocker: {
            var decision = try client.prepareEnlivenCapability(allocator, second_ref);
            defer decision.deinit();
            const blocker = decision.blocker() orelse return error.MissingBlocker;
            try std.testing.expectEqual(ticket, blocker.dial);
            try std.testing.expect(decision.selectedSession() == null);
            const vows_before = client.vow_ids.next;
            try std.testing.expectError(error.ConflictingDialPlan, decision.commit());
            try std.testing.expectEqual(vows_before, client.vow_ids.next);
            try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_count);
            try std.testing.expectEqual(@as(usize, 1), client.node.pendingDialCount());
            break :blocker blocker;
        };
        {
            var again = try client.prepareEnlivenCapability(allocator, second_ref);
            defer again.deinit();
            try std.testing.expectEqual(blocker, again.blocker().?);
        }

        switch (ending) {
            .success => {
                const session = opened.?.session;
                const pair = harness.Pair{ .ah = &client, .a = session, .bh = &server, .b = accepted };
                try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
                try std.testing.expect(try client.exporterDialed(ticket, 0, session));
            },
            .cancel => client.beginClose(.cancel, 0),
            .exhaustion => {
                try client.dialFailed(ticket, 0, .peer_unreachable, "first");
                const retry = while (try client.nextAction()) |action| {
                    if (action == .dial) break action.dial;
                } else return error.MissingDial;
                try std.testing.expectEqual(ticket, retry.ticket);
                try client.dialFailed(ticket, retry.route_index, .peer_unreachable, "second");
            },
        }
        if (client.prepareEnlivenCapability(allocator, second_ref)) |decided| {
            var after = decided;
            defer after.deinit();
            try std.testing.expect(after.blocker() == null);
            // The reached exporter serves the second plan; an exhausted dial
            // leaves it to stage a dial of its own.
            if (ending == .success)
                try std.testing.expectEqual(opened.?.session, after.selectedSession().?)
            else
                try std.testing.expect(after.selectedSession() == null);
        } else |err| {
            try std.testing.expectEqual(Ending.cancel, ending);
            try std.testing.expectEqual(error.HostClosing, err);
        }
        while (try client.nextAction()) |_| {}
    }
}
