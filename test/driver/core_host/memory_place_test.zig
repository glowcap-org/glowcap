//! A Host serves a frame only when its heap has a place for the copy and
//! another for a reply as large as a frame. Room in the count is not a
//! place, and one place is not two.

const std = @import("std");
const glowcap = @import("glowcap");

const Host = glowcap.driver.core.Host;
const pressure = glowcap.foundation.pressure;
const pool = pressure.heap_pool_unit;

test "a Host whose heap has one place does not serve a frame that needs two" {
    const heap: *pressure.Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    var memory: pressure.Allocator = .counting(heap.allocator());
    const allocator = memory.allocator();
    // Three pools each keep one small block, so the count is low and the
    // heap holds three pools it cannot give back.
    var pins: [3][]u8 = undefined;
    for (&pins) |*pin| pin.* = try allocator.alloc(u8, pool / 2 + 1024);
    defer for (pins) |pin| allocator.free(pin);
    for (&pins) |*pin| {
        try std.testing.expect(allocator.resize(pin.*, 64));
        pin.* = pin.*[0..64];
    }
    try std.testing.expectEqual(3 * pool, heap.held);

    // A frame and a reply larger than a pool each take a pool of their own.
    const cap = pool + pool / 2;
    const one = pressure.heap_cost(cap, .of(usize));
    const hard = heap.held + one + pool / 2;
    try memory.setLimits(.{ .soft = 1, .hard = hard, .limit = hard + Host.memoryBandFor(cap) });
    // The count has room for both, and the heap has a place for one.
    try std.testing.expect(memory.allocated() + Host.servingRoomFor(cap, cap) <= hard);
    try std.testing.expect(memory.places(cap));
    try std.testing.expect(!Host.servingFits(&memory, cap, cap, 0));
    // Two bare frames fit. The owned inbound copy includes the parse
    // and its views, which push the first allocation onto another page.
    const pair = heap.held + 2 * one;
    try memory.setLimits(.{ .soft = 1, .hard = pair, .limit = pair + Host.memoryBandFor(cap) });
    const events = glowcap.ocapn.engine.events;
    const headed = try glowcap.foundation.Frame.headedBlockLen(events.Head, glowcap.ocapn.model.view.Argument, events.headViewsFor(cap), cap, .word);
    try std.testing.expectEqual(pressure.heap_cost(headed, .of(usize)) == one, Host.servingFits(&memory, cap, cap, 0));
    try memory.setLimits(.{ .soft = 1, .hard = hard, .limit = hard + Host.memoryBandFor(cap) });
    const copy = try allocator.alloc(u8, cap);
    defer allocator.free(copy);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, cap));
}

test "a Host whose heap has a place for each serves the frame" {
    const heap: *pressure.Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    var memory: pressure.Allocator = .counting(heap.allocator());
    const cap = pool + pool / 2;
    const hard = Host.servingRoomFor(cap, cap);
    try memory.setLimits(.{ .soft = 1, .hard = hard, .limit = hard + Host.memoryBandFor(cap) });
    try std.testing.expect(Host.servingFits(&memory, cap, cap, 0));
    try std.testing.expectEqual(0, memory.allocated());
}
