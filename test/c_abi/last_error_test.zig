const std = @import("std");

const c = @import("c_abi_shared");
const engine = @import("glowcap").ocapn.engine;

test "last abort projection retains bounded secondary diagnostics" {
    var peer = engine.Peer.init(std.testing.allocator);
    defer peer.deinit();
    peer.recordFailure(error.PrimaryFailure);
    peer.recordSecondaryFailure(error.FirstCleanupFailure);
    peer.recordSecondaryFailure(error.LaterCleanupFailure);

    const projected = c.lastAbortToC(peer.lastAbort().?);
    try std.testing.expectEqualStrings(
        "FirstCleanupFailure",
        projected.secondary_error_name.?[0..projected.secondary_error_name_len],
    );
    try std.testing.expectEqual(@as(u32, 2), projected.secondary_error_count);
}

/// Records three failures on `peer` from a second compilation, whose error
/// numbering differs from this one (`test/support/foreign_host_archive.zig`).
extern fn glowcap_test_archive_record_failures(peer: *engine.Peer) void;

test "last abort projection reads the names another archive recorded" {
    var peer = engine.Peer.init(std.testing.allocator);
    defer peer.deinit();
    glowcap_test_archive_record_failures(&peer);

    const projected = c.lastAbortToC(peer.lastAbort().?);
    try std.testing.expectEqualStrings(
        "ArchiveOnlyPrimary",
        projected.error_name.?[0..projected.error_name_len],
    );
    try std.testing.expectEqualStrings(
        "ArchiveOnlyDelivery",
        projected.abort_delivery_error_name.?[0..projected.abort_delivery_error_name_len],
    );
    try std.testing.expectEqualStrings(
        "ArchiveOnlyCleanup",
        projected.secondary_error_name.?[0..projected.secondary_error_name_len],
    );
}

test "last-error overflow is visibly truncated" {
    const truncated_suffix = "... [truncated]";
    const oversized = @as([512]u8, @splat('x'));
    c.setLastError("cause: {s}", .{oversized});
    defer c.lastErrorClear();

    const len = c.lastErrorRead(null, 0);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(len, c.lastErrorRead(&buf, buf.len));
    try std.testing.expect(std.mem.endsWith(u8, buf[0..len], truncated_suffix));
}
