//! What a watched vow's settlement costs against the Host's lift bounds
//! (ADR-0068). The bounds are on data read through settled promises, so the
//! data a vow itself settles to spends none of them.
const std = @import("std");
const capture = @import("../support/capture.zig");
const trio = @import("vow_capability/trio.zig");
const Trio = trio.Trio;
const ReaderC = trio.ReaderC;
const listenOn = trio.listenOn;

test "a vow's own data settles its promise on a Host that lifts no answer bytes" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    // The bound is on data read through settled promises. The vow's own data
    // arrived in one frame and is copied once, so no room is spent on it.
    t.a.opts.limits.max_lifted_answer_bytes = 0;

    const vow = try t.ask();
    const cap = try t.a.vowCapability(vow);
    try t.passToC(cap);
    var c_listened: capture.CapturedString = .{};
    try listenOn(&t.c, ReaderC.listen_vow, &c_listened);

    try t.fulfill("hello");
    try std.testing.expectEqualStrings("hello", c_listened.text());
    try t.expectState(cap, .fulfilled_data);

    try t.a.releaseCapability(cap, 1);
    try t.expectClean();
}
