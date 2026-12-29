//! The memory limit a C Host allocates under.
//!
//! Every C Host counts what its core allocates, so one call sets a limit on a
//! live Host and one call reads what it holds. A Host with no limit set
//! only counts (`pressure.Allocator.counting`). The Host's C-side arenas and what a
//! call takes from its caller are outside the count.
//!
//! The count belongs to the thread that drives the Host. A frame handed out
//! through C is freed on any thread, and after the Host is released, so it
//! leaves the count as it is handed out (`Frame.disownFrom`).

const shared = @import("c_abi_shared");
const c = @import("mod.zig");
const host_error = @import("error.zig");
const instance = @import("instance.zig");

/// Limit what this Host allocates to `limit_bytes`. Zero removes the limit.
/// The header states what a limited Host does at its limit.
pub fn glowcap_host_set_memory_limit(host: ?*c.GlowcapHost, limit_bytes: u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    inst.core.setMemoryLimit(if (limit_bytes == 0) null else limit_bytes) catch |err| return host_error.errToCode(err);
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
    limit.* = if (inst.memory.limitsNow()) |limits| limits.limit else 0;
    return shared.GLOWCAP_OK;
}
