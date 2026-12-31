//! Two C hosts and one open session between them on `noise-tcp`, the sealed
//! byte stream (ADR-0041), for a test that fails a take. The dialing Host
//! draws from an allocator the test can make refuse.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const glowcap = @import("glowcap");
const harness = @import("harness.zig");
const CountingHost = @import("../../support/c_abi_counting_alloc.zig").CountingHost;

const model = glowcap.ocapn.model;
const transport = model.transport.noise_tcp;

pub const SealedPair = struct {
    memory: CountingHost = .{},
    context: ?*c.GlowcapContext = null,
    dialer: ?*cd.GlowcapHost = null,
    acceptor: ?*cd.GlowcapHost = null,
    pair: harness.Pair = .{ .a = null, .b = null },
    dials: harness.Dials = .{},
    watches: harness.Watches = .{},

    /// Both hosts and both sessions, with nothing moved between them yet. The
    /// Hosts hold its address, so it lives on the heap.
    pub fn create() !*SealedPair {
        const self = try std.testing.allocator.create(SealedPair);
        self.* = .{};
        errdefer self.destroy();
        const spec = self.memory.spec();
        try harness.expectOk(c.glowcap_context_new_with_allocator(&spec, &self.context));
        const seed = harness.hostSeed(0xb1);
        try harness.expectOk(cd.glowcap_host_new_in(self.context, &seed, seed.len, harness.frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &self.dialer));
        self.acceptor = try harness.newHost(0xb2);
        const from = try designatorOf(0xb1);
        const to = try designatorOf(0xb2);
        try harness.setAdvertisedLocator(self.dialer, locator(&from));
        try harness.setAdvertisedLocator(self.acceptor, locator(&to));
        try harness.expectOk(harness.openAcceptedKeyed(self.acceptor, transport, &to, "", &self.pair.b));
        try harness.expectOk(harness.openDialed(self.dialer, transport.ptr, transport.len, &to, to.len, &self.pair.a));
        return self;
    }

    pub fn destroy(self: *SealedPair) void {
        self.memory.fail_allocations = false;
        _ = cd.glowcap_host_release(self.dialer);
        _ = cd.glowcap_host_release(self.acceptor);
        c.glowcap_context_release(self.context);
        std.testing.allocator.destroy(self);
    }

    /// Move wire bytes and drain actions until neither side has any.
    pub fn pump(self: *SealedPair) !void {
        for (0..64) |_| {
            const sent = try move(self.pair.a, self.pair.b);
            const answered = try move(self.pair.b, self.pair.a);
            const acted = try harness.drainActions(&.{ self.dialer, self.acceptor }, &self.dials, &self.watches);
            if (!sent and !answered and !acted) return;
        }
        return error.PumpDidNotQuiesce;
    }

    /// Take the dialing session's next frame with no nonce left to seal it.
    pub fn refuseTake(self: *SealedPair) !void {
        try cd.testing.exhaustSealNonces(self.pair.a);
        var frame: c.GlowcapManagedFrame = undefined;
        try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, harness.takeOutbound(self.pair.a, &frame));
    }

    /// Take the dialing session's next frame with no memory for it. The
    /// frame stays queued.
    pub fn takeWithoutMemory(self: *SealedPair) !void {
        self.memory.fail_allocations = true;
        defer self.memory.fail_allocations = false;
        var frame: c.GlowcapManagedFrame = undefined;
        try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, harness.takeOutbound(self.pair.a, &frame));
    }

    /// Feed the dialing session a record of its partner's that no key opens.
    pub fn refuseRecord(self: *SealedPair) !void {
        var vow: u64 = 0;
        try harness.expectOk(cd.glowcap_host_session_fetch(self.pair.b, "widget", 6, &vow));
        var frame: c.GlowcapManagedFrame = undefined;
        try harness.expectOk(harness.takeOutbound(self.pair.b, &frame));
        defer c.glowcap_managed_frame_release(&frame);
        const record = try std.testing.allocator.dupe(u8, frame.bytes.?[0..frame.len]);
        defer std.testing.allocator.free(record);
        record[record.len - 1] ^= 0xff;
        try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, cd.glowcap_host_session_feed_bytes(self.pair.a, record.ptr, record.len));
        var abort: c.GlowcapLastAbort = undefined;
        try harness.expectOk(cd.glowcap_host_session_last_abort(self.pair.a, &abort));
    }

    fn move(from: ?*cd.GlowcapHostSession, to: ?*cd.GlowcapHostSession) !bool {
        var moved = false;
        while (true) : (moved = true) {
            var frame: c.GlowcapManagedFrame = undefined;
            const rc = harness.takeOutbound(from, &frame);
            if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return moved;
            try harness.expectOk(rc);
            defer c.glowcap_managed_frame_release(&frame);
            try harness.expectOk(cd.glowcap_host_session_feed_bytes(to, frame.bytes, frame.len));
            try harness.expectOk(cd.glowcap_host_session_resume_feed(to));
        }
    }

    fn designatorOf(durable_byte: u8) ![128]u8 {
        const seed: [32]u8 = @splat(durable_byte);
        var name: [128]u8 = undefined;
        try harness.expectOk(cd.glowcap_host_sealed_designator_from_seed(&seed, seed.len, &name, name.len));
        return name;
    }

    fn locator(designator: []const u8) model.PeerLocator {
        return .{ .transport = transport, .designator = designator, .hints = model.Hints.emptyFalse() };
    }
};
