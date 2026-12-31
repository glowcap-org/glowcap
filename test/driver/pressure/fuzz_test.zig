//! These histories caught a second close before release, a skipped
//! writer turn, ignoring stalled output and a doubled close deadline.
//! Only the wire target drives a transport. Its clock is stepped.
const std = @import("std");
const seeds = @import("../../support/corpus_seeds.zig");

const pressure_regression_seeds = [_][]const u8{};

test "fuzz: pressure closes follow surviving waits and matching releases" {
    const cases = [_][]const u8{
        // A frame consumes the measured input and leaves the write due.
        seeds.seed(&.{ 0, 2, 7, 2, 1, 6, 1, 8, 7, 4, 9 }),
        // The last read buffer arrives before the drain. A newer wait
        // survives the first decision, an expired input the second.
        seeds.seed(&.{ 1, 1, 0x20, 2, 1, 1, 1, 2 }),
        // The writer succeeds, a reader survives, another joins late.
        seeds.seed(&.{ 0x21, 0x20, 0x40, 3 }),
        // A later leader waits for release. Relief cancels a third decision.
        seeds.seed(&.{ 1, 3, 0, 1, 2, 12, 0, 1, 4, 48, 0, 0xc2, 8, 192, 0, 3 }),
        // Rotating passes, then an input survives the last writer.
        seeds.seed(&.{ 0xf0, 0xff, 0, 1, 0x90, 0xff, 0, 2, 0x30, 0xff, 1, 1 }),
    };
    try std.testing.fuzz({}, @import("history.zig").run, .{ .corpus = (cases ++ pressure_regression_seeds)[0..] });
}

const close_regression_seeds = [_][]const u8{};

test "fuzz: pressure retries keep the wire deadline and ordered answers" {
    const cases = [_][]const u8{
        seeds.seed(&.{ 8, 250, 250, 250 }),
        seeds.seed(&.{ 9, 250, 250, 250 }),
        seeds.seed(&.{2}), // The first read can itself restore room.
        seeds.seed(&.{10}),
        seeds.seed(&.{ 30, 250, 125, 125 }),
        seeds.seed(&.{ 11, 0, 249, 1, 251 }),
    };
    try std.testing.fuzz({}, wireClose, .{ .corpus = (cases ++ close_regression_seeds)[0..] });
}

fn wireClose(_: void, smith: *std.testing.Smith) anyerror!void {
    // Even twelve full steps leave room for delivery before the deadline.
    var data: [13]u8 = undefined;
    const input = data[0..smith.slice(&data)];
    if (input.len == 0) return;
    try @import("wire.zig").check(input[0], input[1..]);
}

const selection_regression_seeds = [_][]const u8{};

test "fuzz: pressure distinguishes output retained throughout a wait from a refill" {
    const cases = [_][]const u8{
        // Stalled, partly drained, blocked before or during the wait,
        // then a queue one byte short of the refusal.
        seeds.seed(&.{0}), seeds.seed(&.{1}), seeds.seed(&.{2}),
        seeds.seed(&.{3}), seeds.seed(&.{4}), seeds.seed(&.{ 0, 255, 255 }),
        // Repeat with the other reader waiting as the sampled prefix drains.
        seeds.seed(&.{5}), seeds.seed(&.{6}), seeds.seed(&.{7}),
        seeds.seed(&.{8}), seeds.seed(&.{9}),
    };
    try std.testing.fuzz({}, @import("selection.zig").run, .{ .corpus = (cases ++ selection_regression_seeds)[0..] });
}
