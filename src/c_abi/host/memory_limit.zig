//! The memory limit a C Host allocates under.
//!
//! Every C Host counts what its core allocates, so one call sets a limit on a
//! live Host and one call reads what it holds. A Host with no limit set
//! only counts (`Limits.none`). The Host's C-side arenas and what a
//! call takes from its caller are outside the count.
//!
//! The count belongs to the thread that drives the Host. A frame handed out
//! through C is freed on any thread, and after the Host is released, so it
//! leaves the count as it is handed out (`disownFrame`).

const std = @import("std");

const shared = @import("c_abi_shared");
const c = @import("mod.zig");
const host_error = @import("error.zig");
const instance = @import("instance.zig");
const driver_core = @import("driver_core");
const foundation = @import("foundation");
const crypto = @import("crypto");

const Host = driver_core.Host;
const Limits = foundation.pressure.Allocator.Limits;

/// Build the core of `inst` counting what it allocates from `allocator`,
/// with no limit set. It initializes `inst.memory` where it stays, because
/// the core keeps that address.
pub fn initCore(
    inst: *instance.Instance,
    allocator: std.mem.Allocator,
    seed: [crypto.seed_bytes]u8,
    session_root: [crypto.seed_bytes]u8,
    opts: Host.Options,
) (Host.InitError || error{MarksOutOfOrder})!Host {
    inst.memory = try .init(allocator, Limits.none);
    return Host.initLimited(&inst.memory, seed, session_root, opts);
}

/// Stop counting `frame` before it leaves the Host's thread. The context's
/// allocator frees it, which the C contract requires to be thread-safe.
pub fn disownFrame(inst: *instance.Instance, frame: *foundation.Frame) void {
    const held = frame.allocation() orelse return;
    if (!inst.memory.owns(held.allocator)) return;
    frame.rehome(inst.memory.disown(held.bytes));
}

/// Limit what this Host allocates to `limit_bytes`. Zero removes the limit.
/// The header states what a limited Host does at its limit.
pub fn glowcap_host_set_memory_limit(host: ?*c.GlowcapHost, limit_bytes: u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const frame_cap = inst.core.opts.limits.max_frame_bytes;
    const limits = if (limit_bytes == 0) Limits.none else Host.memoryLimitsUnder(limit_bytes, frame_cap) catch |err|
        return host_error.errToCode(err);
    inst.core.setMemoryLimits(limits) catch |err| return host_error.errToCode(err);
    return shared.GLOWCAP_OK;
}

/// Read the bytes this Host's core holds now into `*out_allocated`, and its
/// limit into `*out_limit`, zero when it has none.
pub fn glowcap_host_memory(host: ?*c.GlowcapHost, out_allocated: ?*u64, out_limit: ?*u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const allocated = out_allocated orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const limit = out_limit orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (instance.readerRefusal(&inst.core)) |code| return code;
    allocated.* = inst.memory.allocated();
    limit.* = if (inst.memory.countsOnly()) 0 else inst.memory.limitsNow().limit;
    return shared.GLOWCAP_OK;
}
