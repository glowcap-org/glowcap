//! A C Host under a memory limit: the setting, what it reads back, a call
//! held at the limit, the session ended when the wait runs out, and a frame that leaves the count when it is handed out.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const harness = @import("harness.zig");

const Memory = struct { allocated: u64, limit: u64, least: u64 };

fn memoryOf(host: ?*cd.GlowcapHost) !Memory {
    var read: Memory = undefined;
    try harness.expectOk(cd.glowcap_host_memory(host, &read.allocated, &read.limit, &read.least));
    return read;
}

/// The least limit at or above what `host` holds that it accepts. The Host is
/// then at or past its soft limit, because the room it keeps below a limit
/// reaches down to what it holds.
fn tightestLimit(host: ?*cd.GlowcapHost) !u64 {
    const held = (try memoryOf(host)).allocated;
    try std.testing.expect(held != 0);
    var refused = held - 1;
    var accepted = held;
    while (cd.glowcap_host_set_memory_limit(host, accepted) != c.GLOWCAP_OK) : (accepted *= 2) refused = accepted;
    while (accepted - refused > 1) {
        const middle = refused + (accepted - refused) / 2;
        if (cd.glowcap_host_set_memory_limit(host, middle) == c.GLOWCAP_OK) accepted = middle else refused = middle;
    }
    try harness.expectOk(cd.glowcap_host_set_memory_limit(host, accepted));
    return accepted;
}

const Counter = struct {
    ran: usize = 0,

    fn behavior(
        ctx: ?*anyopaque,
        _: ?*cd.GlowcapHostTurn,
        _: ?[*]const u8,
        _: usize,
        _: ?[*]const c.GlowcapArgument,
        _: usize,
        out_reply: *c.GlowcapArgument,
    ) callconv(.c) i32 {
        const self: *Counter = @ptrCast(@alignCast(ctx.?));
        self.ran += 1;
        out_reply.* = harness.argStr("pong");
        return c.GLOWCAP_OK;
    }
};

fn releaseElsewhere(frame: *c.GlowcapManagedFrame) void {
    c.glowcap_managed_frame_release(frame);
}

test "a Host reads back the memory limit it was given and refuses one it cannot keep" {
    const host = try harness.newHost(0xb1);
    defer _ = cd.glowcap_host_release(host);

    const fresh = try memoryOf(host);
    try std.testing.expectEqual(@as(u64, 0), fresh.limit);

    // A limit with no room for one frame is refused and changes nothing.
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_set_memory_limit(host, 1));
    var cause: [160]u8 = undefined;
    const cause_len = cd.glowcap_host_last_error(&cause, cause.len);
    try std.testing.expect(std.mem.find(u8, cause[0..cause_len], "InvalidMemoryLimit: the Host needs") != null);
    try std.testing.expectEqual(@as(u64, 0), (try memoryOf(host)).limit);

    const roomy: u64 = 64 * 1024 * 1024;
    try harness.expectOk(cd.glowcap_host_set_memory_limit(host, roomy));
    try std.testing.expectEqual(roomy, (try memoryOf(host)).limit);

    try harness.expectOk(cd.glowcap_host_set_memory_limit(host, 0));
    try std.testing.expectEqual(@as(u64, 0), (try memoryOf(host)).limit);
    // The least limit the Host reports is taken, and one byte less is not.
    const least = (try memoryOf(host)).least;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_set_memory_limit(host, least - 1));
    try harness.expectOk(cd.glowcap_host_set_memory_limit(host, least));
    try harness.expectOk(cd.glowcap_host_set_memory_limit(host, 0));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, cd.glowcap_host_memory(host, null, null, null));
}

test "a Host with no memory limit takes any frame limit, and a limited one refuses a frame it has no room for" {
    const host = try harness.newHost(0xb5);
    defer _ = cd.glowcap_host_release(host);

    var frames: cd.GlowcapSessionLimitOptions = .{
        .abi_version = cd.GLOWCAP_SESSION_LIMIT_OPTIONS_ABI_VERSION,
        .struct_size = @sizeOf(cd.GlowcapSessionLimitOptions),
        .max_frame_bytes = 64 * 1024 * 1024,
        .queue_cap = 0,
        .outbound_high_water_bytes = 0,
        .max_retained_sent_answer_bytes = 0,
        .max_sessions = 0,
    };
    try harness.expectOk(cd.glowcap_host_set_session_limits(host, &frames));
    frames.max_frame_bytes = std.math.maxInt(usize);
    try harness.expectOk(cd.glowcap_host_set_session_limits(host, &frames));

    // No limit has room for a frame that large, and the refusal says so.
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_set_memory_limit(host, std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(u64, 0), (try memoryOf(host)).limit);

    // Under a limit the frame limit rises only as far as the room kept.
    frames.max_frame_bytes = 1024 * 1024;
    try harness.expectOk(cd.glowcap_host_set_session_limits(host, &frames));
    try harness.expectOk(cd.glowcap_host_set_memory_limit(host, 16 * 1024 * 1024));
    frames.max_frame_bytes = 64 * 1024 * 1024;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_set_session_limits(host, &frames));
    try harness.expectOk(cd.glowcap_host_set_memory_limit(host, 0));
    try harness.expectOk(cd.glowcap_host_set_session_limits(host, &frames));
}

test "a C Host at its memory limit holds a call on its feed and runs it once there is room" {
    try heldCall(.room_returns);
}

test "a C Host at its memory limit reads a call from a session under the floor it was given" {
    try heldCall(.floor_given);
}

test "a C Host ends a session whose input stays refused for as long as it was told to wait" {
    try heldCall(.wait_runs_out);
}

/// Hold one call at a server's memory limit, then follow one way it ends.
fn heldCall(ending: enum { room_returns, floor_given, wait_runs_out }) !void {
    const client = try harness.newHost(0xb2);
    defer _ = cd.glowcap_host_release(client);
    const server = try harness.newHost(0xb3);
    defer _ = cd.glowcap_host_release(server);
    const hosts = [_]?*cd.GlowcapHost{ client, server };
    var dials = harness.Dials{};
    var watches = harness.Watches{};
    const pair = try harness.openPair(&hosts, client, server, "127.0.0.1:7102", &dials, &watches);

    var counter = Counter{};
    var local: c.GlowcapReference = .{ .id = 0 };
    try harness.expectOk(cd.glowcap_host_session_publish(pair.b, "echo", 4, Counter.behavior, &counter, null, &local));
    var fetched = harness.CapturedSettle{};
    var vow: u64 = 0;
    try harness.expectOk(cd.glowcap_host_session_fetch(pair.a, "echo", 4, &vow));
    watches.add(client, vow, &fetched);
    try harness.pump(&hosts, &.{pair}, &dials, &watches);
    const echo = try fetched.requireRef();

    try harness.expectOk(cd.glowcap_host_session_send(pair.a, &echo, "ping", 4, null, 0, &vow));
    var call: c.GlowcapManagedFrame = undefined;
    try harness.expectOk(harness.takeOutbound(pair.a, &call));
    defer c.glowcap_managed_frame_release(&call);
    const borrowed: c.GlowcapFrame = .{ .bytes = call.bytes, .len = call.len, .shape = call.shape };

    // At its limit the server takes nothing of the call, as often as it is fed.
    const tightest = try tightestLimit(server);
    const held = (try memoryOf(server)).allocated;
    // The least limit is all room for work that frees memory. A limit larger
    // by what the server holds refuses new work from exactly that much, and
    // has room under it for one call.
    if (ending == .floor_given) try harness.expectOk(cd.glowcap_host_set_memory_limit(server, tightest + held - 1));
    for (0..3) |_| {
        try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, cd.glowcap_host_session_feed(pair.b, &borrowed));
        var abort: c.GlowcapLastAbort = undefined;
        try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_session_last_abort(pair.b, &abort));
        try std.testing.expectEqual(held, (try memoryOf(server)).allocated);
    }
    try std.testing.expectEqual(@as(usize, 0), counter.ran);
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, cd.glowcap_host_set_memory_session_floor(null, 1));

    if (ending == .wait_runs_out) {
        // The server measures the wait on the clock it is given, from the
        // first reading after the refusal, and says when to call again.
        try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_set_memory_patience(server, 0));
        try harness.expectOk(cd.glowcap_host_set_memory_patience(server, 100));
        var wait_ms: i64 = undefined;
        try harness.expectOk(cd.glowcap_host_memory_progress(server, 1_000, &wait_ms));
        try std.testing.expectEqual(@as(i64, 100), wait_ms);
        try harness.expectOk(cd.glowcap_host_memory_progress(server, 1_060, &wait_ms));
        try std.testing.expectEqual(@as(i64, 40), wait_ms);
        try harness.pump(&hosts, &.{pair}, &dials, &watches);
        var open_abort: c.GlowcapLastAbort = undefined;
        try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_session_last_abort(pair.b, &open_abort));
        try std.testing.expectEqual(0, cd.glowcap_host_session_pressure_abort_flushed(pair.b));
        // When it runs out a drain is due, and the drain ends the session.
        try harness.expectOk(cd.glowcap_host_memory_progress(server, 1_100, &wait_ms));
        try std.testing.expectEqual(@as(i64, 0), wait_ms);
        try harness.pump(&hosts, &.{pair}, &dials, &watches);
        var abort: c.GlowcapLastAbort = undefined;
        try harness.expectOk(cd.glowcap_host_session_last_abort(pair.b, &abort));
        try std.testing.expectEqual(1, cd.glowcap_host_session_pressure_abort_flushed(pair.b));
        try std.testing.expectEqual(0, cd.glowcap_host_session_pressure_abort_flushed(pair.a));
        try std.testing.expectEqualStrings("OutOfMemory", abort.error_name.?[0..abort.error_name_len]);
        try std.testing.expectEqual(@as(usize, 0), counter.ran);
        try harness.expectOk(cd.glowcap_host_memory_progress(server, 1_200, &wait_ms));
        try std.testing.expectEqual(@as(i64, -1), wait_ms);
        return;
    }

    if (ending == .floor_given) {
        // Its session holds less than the floor, so the same bytes are read
        // with the limit still in place.
        try harness.expectOk(cd.glowcap_host_set_memory_session_floor(server, std.math.maxInt(u32)));
        try harness.expectOk(cd.glowcap_host_session_feed(pair.b, &borrowed));
        try harness.pump(&hosts, &.{pair}, &dials, &watches);
        try std.testing.expectEqual(@as(usize, 1), counter.ran);
        // With the floor taken away a second call is held again.
        try harness.expectOk(cd.glowcap_host_set_memory_session_floor(server, 0));
        try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, cd.glowcap_host_session_feed(pair.b, &borrowed));
        return;
    }

    // With the limit gone the same bytes are read and the call runs.
    try harness.expectOk(cd.glowcap_host_set_memory_limit(server, 0));
    try harness.expectOk(cd.glowcap_host_session_feed(pair.b, &borrowed));
    try harness.pump(&hosts, &.{pair}, &dials, &watches);
    try std.testing.expectEqual(@as(usize, 1), counter.ran);
}

test "a frame handed out through C leaves the Host's count and is freed on any thread" {
    const client = try harness.newHost(0xb4);
    defer _ = cd.glowcap_host_release(client);
    const server = try harness.newHost(0xb5);
    defer _ = cd.glowcap_host_release(server);
    const hosts = [_]?*cd.GlowcapHost{ client, server };
    var dials = harness.Dials{};
    var watches = harness.Watches{};
    const pair = try harness.openPair(&hosts, client, server, "127.0.0.1:7103", &dials, &watches);

    var vow: u64 = 0;
    try harness.expectOk(cd.glowcap_host_session_fetch(pair.a, "absent", 6, &vow));
    const queued = (try memoryOf(client)).allocated;
    var frame: c.GlowcapManagedFrame = undefined;
    try harness.expectOk(harness.takeOutbound(pair.a, &frame));
    const taken = (try memoryOf(client)).allocated;
    try std.testing.expect(queued - taken >= frame.len);

    const thread = try std.Thread.spawn(.{}, releaseElsewhere, .{&frame});
    thread.join();
    try std.testing.expectEqual(taken, (try memoryOf(client)).allocated);
}

test "a share of the machine's memory is bytes a Host takes as its limit" {
    var whole: u64 = 0;
    var half: u64 = 0;
    try harness.expectOk(cd.glowcap_host_machine_memory_share(100, &whole));
    try harness.expectOk(cd.glowcap_host_machine_memory_share(50, &half));
    try std.testing.expect(whole != 0);
    try std.testing.expect(whole - half * 2 <= 1);
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_machine_memory_share(0, &half));
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_machine_memory_share(101, &half));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, cd.glowcap_host_machine_memory_share(50, null));
}

test "machine memory takes the tightest limit on the process's cgroup path" {
    const limit = @import("net_machine_memory").linuxLimit;
    const fixture = struct {
        fn read(path: [:0]const u8) ?u64 {
            if (std.mem.eql(u8, path, "/sys/fs/cgroup/services/memory.max")) return 256;
            if (std.mem.eql(u8, path, "/sys/fs/cgroup/services/app/memory.max")) return 64;
            if (std.mem.eql(u8, path, "/sys/fs/cgroup/memory/legacy/memory.limit_in_bytes")) return 128;
            return null;
        }
    };
    try std.testing.expectEqual(@as(?u64, 256), limit(1024, "0::/services/worker", fixture.read));
    try std.testing.expectEqual(@as(?u64, 64), limit(1024, "0::/services/app", fixture.read));
    try std.testing.expectEqual(@as(?u64, 32), limit(32, "0::/services/app", fixture.read));
    try std.testing.expectEqual(@as(?u64, 128), limit(null, "2:cpu,memory:/legacy/child\n0::/", fixture.read));
    try std.testing.expectEqual(@as(?u64, null), limit(null, "0::/../services", fixture.read));
}
