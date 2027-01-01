//! Shared direct-C relay-provider fixtures. Tests above the driver use a
//! different harness. This one meets the multiplexed table at
//! its ownership boundary.

const std = @import("std");
const wait = @import("../../support/wait.zig");
const c = @import("c_abi_shared");
const glowcap = @import("glowcap");
const relay_archive = @import("c_abi_net_transport_relay");

const tls_root_pem = @embedFile("../../net/fixtures/tls_root.pem");

pub fn copiedTrustConfig(relay_url: []const u8) relay_archive.GlowcapRelayConfig {
    return .{
        .relay_url = relay_url.ptr,
        .relay_url_len = relay_url.len,
        .trust = relay_archive.GLOWCAP_RELAY_TRUST_COPIED_PEM,
        .trust_pem = tls_root_pem.ptr,
        .trust_pem_len = tls_root_pem.len,
    };
}

pub fn keyedTable(provider: c.GlowcapTransportProvider) *const c.GlowcapMultiplexedTransport {
    for (provider.entries.?[0..provider.entry_count]) |entry| {
        const profile = entry.profile.?;
        const name = profile.transport_name.?[0..profile.transport_name_len];
        if (std.mem.eql(u8, name, "clear-keyed-relay"))
            return @ptrCast(@alignCast(entry.implementation.?));
    }
    unreachable;
}

fn drain(
    table: *const c.GlowcapMultiplexedTransport,
    records: *[8]c.GlowcapMultiplexedReadyEvent,
) ![]c.GlowcapMultiplexedReadyEvent {
    var count: usize = 0;
    var failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(c.GLOWCAP_OK, table.drain_ready.?(
        table.ctx,
        records,
        records.len,
        &count,
        &failure,
    ));
    try std.testing.expectEqual(@as(i32, 0), failure.result);
    try std.testing.expect(count <= records.len);
    return records[0..count];
}

/// Start one clear-keyed-relay dial to a fixed test identity.
pub fn startKeyedDial(table: *const c.GlowcapMultiplexedTransport, request_id: u64) !void {
    try std.testing.expectEqual(c.GLOWCAP_OK, keyedDialCode(table, request_id));
}

/// The provider's answer to one keyed dial request.
pub fn keyedDialCode(table: *const c.GlowcapMultiplexedTransport, request_id: u64) i32 {
    const identity = glowcap.crypto.SecretKey.fromSeed(
        @as([glowcap.crypto.seed_bytes]u8, @splat(0x63)),
    );
    const designator = identity.publicKey().toDesignator();
    const transport = "clear-keyed-relay";
    const locator: c.GlowcapLocatorView = .{
        .abi_version = c.GLOWCAP_LOCATOR_VIEW_ABI_VERSION,
        .struct_size = @sizeOf(c.GlowcapLocatorView),
        .transport = transport.ptr,
        .transport_len = transport.len,
        .designator = &designator,
        .designator_len = designator.len,
        .hints = null,
        .hint_count = 0,
        .hint_wire_form = c.GLOWCAP_HINTS_MAP,
    };
    var failure = c.transport_provider.emptyProviderFailure();
    return table.start_connect.?(table.ctx, request_id, &locator, null, null, &failure);
}

/// Observe the driver's wake without consuming the pending record.
pub fn waitForWake(
    io: std.Io,
    table: *const c.GlowcapMultiplexedTransport,
    deadline: std.Io.Clock.Timestamp,
) !void {
    var fds = [_]std.posix.pollfd{.{
        .fd = table.readiness_fd.?(table.ctx),
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expect(fds[0].fd >= 0);
    while (!wait.expired(io, deadline)) {
        if (try std.posix.poll(&fds, 100) == 0) continue;
        try std.testing.expect(fds[0].revents & std.posix.POLL.IN != 0);
        return;
    }
    return error.EventNotReady;
}

/// Calling drain without a wake would hide a missed notification when a
/// connection changes hands.
fn nextBatch(
    io: std.Io,
    table: *const c.GlowcapMultiplexedTransport,
    records: *[8]c.GlowcapMultiplexedReadyEvent,
    deadline: std.Io.Clock.Timestamp,
) ![]c.GlowcapMultiplexedReadyEvent {
    while (true) {
        try waitForWake(io, table, deadline);
        const batch = try drain(table, records);
        if (batch.len != 0) return batch;
    }
}

/// Until claim or cancellation the dial is the only subject in these
/// fixtures. Check the whole batch, including records after EV_CONNECT.
pub fn waitForConnect(io: std.Io, table: *const c.GlowcapMultiplexedTransport, request_id: u64) !void {
    var records: [8]c.GlowcapMultiplexedReadyEvent = undefined;
    const batch = try nextBatch(io, table, &records, wait.deadlineAfter(io, 2000));
    try std.testing.expectEqual(@as(usize, 1), batch.len);
    try std.testing.expectEqual(request_id, batch[0].subject);
    try std.testing.expectEqual(c.GLOWCAP_MULTIPLEXED_EV_CONNECT, batch[0].events);
}

/// Drain for `rounds` polls and fail on any record. Use it while the caller
/// holds no subject the provider may publish.
pub fn expectQuiet(io: std.Io, table: *const c.GlowcapMultiplexedTransport, rounds: usize) !void {
    var records: [8]c.GlowcapMultiplexedReadyEvent = undefined;
    for (0..rounds) |_| {
        try std.testing.expectEqual(@as(usize, 0), (try drain(table, &records)).len);
        try std.Io.sleep(io, .fromMilliseconds(5), .real);
    }
}

/// Return one record so a later readiness transition cannot be mistaken
/// for flags that were published together.
pub fn waitForEvent(
    io: std.Io,
    table: *const c.GlowcapMultiplexedTransport,
    subject: u64,
    mask: u32,
) !u32 {
    var records: [8]c.GlowcapMultiplexedReadyEvent = undefined;
    const deadline = wait.deadlineAfter(io, 2000);
    while (true) {
        for (try nextBatch(io, table, &records, deadline)) |event| {
            if (event.subject == subject and event.events & mask != 0)
                return event.events;
        }
    }
}
