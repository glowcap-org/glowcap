//! The step that completes the runtime's close answers progress, wherever in
//! the step the close completes. An embedder that waits on step activity then
//! sees the close without polling for it.

const std = @import("std");
const glowcap = @import("glowcap");
const Rig = @import("../host_runtime_step/pressure_rig.zig").Rig;

test "the step that completes a close on its carrier deadline answers progress" {
    // Each clock reading moves one millisecond, so the deadline passes after
    // the step's opening reading and the close completes later in a turn.
    const rig = try Rig.build(std.testing.allocator, .{
        .fetches = 0,
        .clock_step_ns = std.time.ns_per_ms,
        .close_pends = true,
        .abortable = true,
        .abort_claims_failure = true,
    });
    defer rig.destroy();

    rig.runtime.beginClose(.cancel);
    var rounds: usize = 0;
    while (rig.resident.close_calls == 0 and rounds < 100) : (rounds += 1) _ = try rig.step();
    try std.testing.expect(rig.resident.close_calls != 0);
    try std.testing.expect(rig.runtime.closeOutcome() == .pending);

    const deadline = rig.runtime.nearest_carrier_close_ms.?;
    rig.clock.advanceMs(deadline - 2 - rig.clock.peekMs());
    // The opening reading falls before the deadline, so the close completes
    // after the wait or in the next step. Either way that step says so.
    var completing = try rig.stepQuiet();
    if (rig.runtime.closeOutcome() == .pending) completing = try rig.stepQuiet();
    try std.testing.expectEqual(@as(usize, 1), rig.resident.abort_calls);
    try std.testing.expect(rig.runtime.closeOutcome() != .pending);
    try std.testing.expectEqual(@as(?glowcap.net.Progress, .idle), completing);
}
