//! Host identity designator and advertised-locator projection for the C ABI.
//!
//! The core Host owns its acceptable locations. Borrowed C locator views are
//! admitted and their owned form transferred into that Host, and the pure
//! durable-seed helpers construct keyed and sealed locator designators.

const std = @import("std");

const crypto = @import("crypto");
const model = @import("model");
const driver_core = @import("driver_core");

const shared = @import("c_abi_shared");
const c = @import("mod.zig");
const host_error = @import("error.zig");
const instance = @import("instance.zig");

/// The canonical host key is the leading component of a durable name.
/// This projects a name only. The channel supplies authentication.
pub fn glowcap_host_designator_key_len(
    transport: ?[*]const u8,
    transport_len: usize,
    designator: ?[*]const u8,
    designator_len: usize,
) callconv(.c) usize {
    const symbol = (transport orelse return 0)[0..transport_len];
    const profile = model.transport.parseKnown(symbol) orelse return 0;
    const name = (designator orelse return 0)[0..designator_len];
    _ = profile.metadata().durableName(name) orelse return 0;
    return crypto.PeerKey.designator_len;
}

/// Derive the canonical key designator (exactly 64 lowercase hex digits) from
/// a 32-byte Ed25519 durable-identity seed, the public half represented by
/// the first half of `glowcap_host_new`'s 64-byte input. Session signing keys
/// derive from that input's fresh second half instead. Writes 64 bytes into
/// `out` (`out_len` must be at least 64). A clear-keyed-tcp listener uses this so its
/// locator designator names the Host's durable identity (ADR-0028).
pub fn glowcap_host_designator_from_seed(
    seed: ?[*]const u8,
    seed_len: usize,
    out: ?[*]u8,
    out_len: usize,
) callconv(.c) i32 {
    shared.lastErrorClear();
    if (seed_len != crypto.seed_bytes) {
        shared.setLastError("host: designator_from_seed: seed_len must be 32", .{});
        return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    const seed_bytes = shared.sliceFromC(seed, seed_len) catch |err| return shared.marshalErrorToCode(err);
    const out_buf = out orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (out_len < crypto.PeerKey.designator_len) {
        shared.setLastError("host: designator_from_seed: out_len must be at least 64", .{});
        return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    var seed_arr: [crypto.seed_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed_arr);
    @memcpy(&seed_arr, seed_bytes);
    var secret = crypto.SecretKey.fromSeed(seed_arr);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&secret));
    const designator = secret.publicKey().toDesignator();
    @memcpy(out_buf[0..designator.len], &designator);
    return shared.GLOWCAP_OK;
}

/// Derive the sealed designator (exactly 128 lowercase hex digits) from the
/// same 32-byte seed: the 64 digits `glowcap_host_designator_from_seed`
/// writes, then the fingerprint of the ML-DSA-87 key derived from that seed
/// (ADR-0082). Writes 128 bytes into `out` (`out_len` must be at least 128).
/// A `noise-tcp` or `noise-relay` locator names a Host by this designator.
/// Each call derives the ML-DSA-87 key again in memory it allocates and
/// frees, so a caller keeps the result.
pub fn glowcap_host_sealed_designator_from_seed(
    seed: ?[*]const u8,
    seed_len: usize,
    out: ?[*]u8,
    out_len: usize,
) callconv(.c) i32 {
    shared.lastErrorClear();
    if (seed_len != crypto.seed_bytes) {
        shared.setLastError("host: sealed_designator_from_seed: seed_len must be 32", .{});
        return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    const seed_bytes = shared.sliceFromC(seed, seed_len) catch |err| return shared.marshalErrorToCode(err);
    const out_buf = out orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (out_len < crypto.HybridPeerKey.designator_len) {
        shared.setLastError("host: sealed_designator_from_seed: out_len must be at least 128", .{});
        return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    var seed_arr: [crypto.seed_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed_arr);
    @memcpy(&seed_arr, seed_bytes);
    const designator = driver_core.sealedDesignatorFromSeed(shared.library_allocator, seed_arr) catch |err|
        return host_error.errToCode(err);
    @memcpy(out_buf[0..designator.len], &designator);
    return shared.GLOWCAP_OK;
}

/// Retain and select this host's complete acceptable location. The Host
/// validates and deep-copies the borrowed locator view before returning.
pub fn glowcap_host_set_advertised_locator(host: ?*c.GlowcapHost, locator: ?*const shared.GlowcapLocatorView) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (!instance.embedderOwnsDrive(inst, "set_advertised_locator")) return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    const view = locator orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    var hint_stack: [shared.locator_adapter.inline_hint_capacity]model.HintEntry = undefined;
    var borrowed = shared.locator_adapter.BorrowedLocator.init(inst.allocator, view, &hint_stack) catch |err| {
        if (err == error.OutOfMemory) return host_error.errToCode(err);
        shared.setLastError("host: set_advertised_locator received an invalid locator view", .{});
        return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    };
    defer borrowed.deinit(inst.allocator);
    inst.core.setAdvertisedLocator(borrowed.value) catch |err| return host_error.errToCode(err);
    return shared.GLOWCAP_OK;
}

/// Retain the deterministic dial fallback for `transport` without displacing
/// an acceptable location already selected for another transport.
pub fn glowcap_host_ensure_advertised_locator(host: ?*c.GlowcapHost, transport: ?[*]const u8, transport_len: usize) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (!instance.embedderOwnsDrive(inst, "ensure_advertised_locator")) return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    const bytes = shared.sliceFromC(transport, transport_len) catch |err| return shared.marshalErrorToCode(err);
    inst.core.ensureAdvertisedLocator(bytes) catch |err| return host_error.errToCode(err);
    return shared.GLOWCAP_OK;
}

/// Remove the retained locator for `transport`. Removing the selected route
/// leaves no acceptable location. Existing sessions retain their signed hello.
pub fn glowcap_host_remove_advertised_locator(host: ?*c.GlowcapHost, transport: ?[*]const u8, transport_len: usize) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (!instance.embedderOwnsDrive(inst, "remove_advertised_locator")) return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    const bytes = shared.sliceFromC(transport, transport_len) catch |err| return shared.marshalErrorToCode(err);
    inst.core.removeAdvertisedLocator(bytes) catch |err| return host_error.errToCode(err);
    return shared.GLOWCAP_OK;
}
