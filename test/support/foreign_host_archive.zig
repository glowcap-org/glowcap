//! Compile independently from the test executable: separately built archives do not
//! share the addresses of private Host callbacks, even with identical source.
const core = @import("driver_core");
const actors = @import("actors");
const engine = @import("engine");

export fn glowcap_test_archive_enliven(host: *core.Host) ?*core.Host.Enliven {
    return host.enlivenCapability(host.allocator, .{
        .peer = .{ .transport = "tcp", .designator = "127.0.0.1:7911" },
        .swissnum = "widget",
    }) catch null; // tolerant: a Zig error ordinal does not survive a separately built archive, so this answer is the export's whole failure channel, and the test fails on it.
}

export fn glowcap_test_archive_call(host: *core.Host, session: *core.HostSession, target: *const core.Capability) ?*core.Host.Call {
    // tolerant: a Zig error ordinal does not survive a separately built archive, so this answer is the export's whole failure channel, and the test fails on it.
    return host.callCapability(host.allocator, session, target.*, "poke", &.{}, 4096) catch null;
}

export fn glowcap_test_archive_send(host: *core.Host, target: *const core.Capability) u64 {
    // tolerant: a Zig error ordinal does not survive a separately built archive, so this answer is the export's whole failure channel, and the test fails on it.
    return host.sendApplicationValues(target.*, "poke", &.{}, host.allocator) catch 0;
}

export fn glowcap_test_archive_forward(turn: *actors.Turn, vow: *const actors.Vow) bool {
    // tolerant: a Zig error ordinal does not survive a separately built archive, so this answer is the export's whole failure channel, and the test fails on it.
    turn.forwardVow(vow.*) catch return false;
    return true;
}

// Whether the refusing lookup names an error outside the lookup's set.
var refuse_outside: [2]bool = .{ false, true };

fn refusingIdle(_: *anyopaque) bool {
    return true;
}

fn refusingStart(context: *anyopaque, _: []const u8, _: core.Host.PublicationFetch) core.Host.PublicationLookup.Admission {
    const outside: *const bool = @ptrCast(context);
    return .{ .refused = .of(if (outside.*) error.ArchiveOnlyRefusal else error.FetchCapacity) };
}

fn refusingCancel(_: *anyopaque, _: core.Host.PublicationLookup.Cancellation) void {}

const refusing_lookups = [2]core.Host.PublicationLookup{
    .{ .context = &refuse_outside[0], .idle = refusingIdle, .start = refusingStart, .cancel = refusingCancel },
    .{ .context = &refuse_outside[1], .idle = refusingIdle, .start = refusingStart, .cancel = refusingCancel },
};

/// A publication lookup whose every refusal this archive numbers: one the
/// lookup's set holds, or, when `outside`, one it does not.
export fn glowcap_test_archive_refusing_lookup(outside: bool) *const core.Host.PublicationLookup {
    return &refusing_lookups[@intFromBool(outside)];
}

/// Record a failure, the failure delivering its abort, and a cleanup failure
/// on `peer`, each an error this archive numbers.
export fn glowcap_test_archive_record_failures(peer: *engine.Peer) void {
    peer.recordFailure(error.ArchiveOnlyPrimary);
    peer.recordAbortDeliveryFailure(error.ArchiveOnlyDelivery);
    peer.recordSecondaryFailure(error.ArchiveOnlyCleanup);
}
