//! A send between two actors of one Host rides no session, and its vow is
//! still a promise the application can pass on. The Host owns that promise:
//! no session's close ends it, and it settles when the local answer does.

const std = @import("std");
const glowcap = @import("glowcap");
const fixture = @import("pending_fixture.zig");

const core = glowcap.driver.core;
const a = std.testing.allocator;
const Fixture = fixture.Fixture;

/// A vow for a local answer nobody has given yet. `resolver` settles it.
fn localVow(f: *Fixture, resolver: *u64) !u64 {
    const holder = try fixture.spawn(&f.host, fixture.Holder, .{ .resolver = resolver });
    defer f.host.releaseCapabilityTerminal(holder, null);
    const vow = try f.host.sendApplicationValues(holder, "hold", &.{}, f.arena.allocator());
    try f.pump();
    try std.testing.expect(resolver.* != 0);
    return vow;
}

test "core host owned promise: a local send's vow is a promise a session call waits on" {
    var f: Fixture = undefined;
    try f.init(0x90, "127.0.0.1:7951");
    defer f.deinit();
    var resolver: u64 = 0;
    const vow = try localVow(&f, &resolver);
    const promise = try f.host.vowCapability(vow);
    defer f.host.releaseCapabilityTerminal(promise, null);
    // The same vow asked twice is one promise.
    const again = try f.host.vowCapability(vow);
    try std.testing.expectEqual(promise, again);
    f.host.releaseCapabilityTerminal(again, null);

    const call = try f.host.callCapability(a, f.pair.a, promise, "session call", &.{}, 512);
    defer call.deinit();
    try f.pump();
    try std.testing.expect(call.result() == .pending);
    try f.expectLog(&.{});

    try f.settle(resolver, f.target);
    try f.expectLog(&.{"session call"});
    try fixture.expectTargetReply(call);
    try f.host.vowRelease(vow);
}

test "core host owned promise: a send with no session of its own is refused while the promise is unsettled" {
    var f: Fixture = undefined;
    try f.init(0x92, "127.0.0.1:7953");
    defer f.deinit();
    var resolver: u64 = 0;
    const vow = try localVow(&f, &resolver);
    const promise = try f.host.vowCapability(vow);
    defer f.host.releaseCapabilityTerminal(promise, null);

    // Nothing was admitted, so each refusal leaves the promise as it was.
    const arena = f.arena.allocator();
    try std.testing.expectError(error.SessionlessVow, f.host.sendApplicationValues(promise, "send", &.{}, arena));
    try std.testing.expectError(error.SessionlessVow, f.host.tellApplicationValues(promise, "tell", &.{}, arena));
    var lease = try f.host.admitPendingWork();
    try std.testing.expectError(error.SessionlessVow, lease.call(a, promise, "call", &.{}, 512, null));
    lease.complete();

    try f.settle(resolver, f.target);
    const settled = try f.host.sendApplicationValues(promise, "after", &.{}, arena);
    try f.pump();
    try f.expectLog(&.{"after"});
    try f.host.vowRelease(settled);
    try f.host.vowRelease(vow);
}
