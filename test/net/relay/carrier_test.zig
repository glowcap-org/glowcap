//! The clear relay carrier over a real socket pair. A failure it harvests is
//! taken once, so a write the close machine dropped never names a later cause.

const std = @import("std");
const glowcap = @import("glowcap");
const carrier = glowcap.net.relay.white_box.carrier;

test "relay clear carrier reports a failed write once" {
    const io = std.testing.io;
    const pair = try glowcap.net.wake_channel.WakeChannel.open();
    const peer: std.Io.net.Stream = .{ .socket = .{ .handle = pair.write, .address = undefined } };
    peer.close(io);
    const raw: std.Io.net.Stream = .{ .socket = .{ .handle = pair.read, .address = undefined } };
    var stream = try carrier.adoptClear(std.testing.allocator, io, raw);
    errdefer _ = stream.deinitOutcome();

    try stream.writer.writeAll("goodbye");
    try std.testing.expectError(error.WriteFailed, stream.writer.flush());
    // The writer's own error is the only failure this carrier holds.
    try std.testing.expect(stream.takeFailure() != null);
    try std.testing.expect(stream.takeFailure() == null);
    try std.testing.expect(stream.deinitOutcome() == null);
}
