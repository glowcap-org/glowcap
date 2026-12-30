//! The memory limit a C Host allocates under.
//!
//! Every C Host counts what its core allocates, so one call sets a limit on a
//! live Host and one call reads what it holds. Three more set how long
//! refused input waits before a session is ended, set the floor each session
//! keeps, and pass the Host the clock it measures that wait on. A Host with no limit set
//! only counts (`pressure.Allocator.counting`). The Host's C-side arenas and what a
//! call takes from its caller are outside the count. What is counted comes
//! from a heap the Host owns (`pressure.Heap`), so memory a session frees is
//! used again or returned.
//!
//! The count belongs to the thread that drives the Host. A frame handed out
//! through C is freed on any thread, and after the Host is released, so it
//! leaves the count as it is handed out (`Frame.disownFrom`) and is lent
//! from the heap, which lasts until the last such frame is freed.

const shared = @import("c_abi_shared");
const machine_memory = @import("net_machine_memory");
const c = @import("mod.zig");
const host_error = @import("error.zig");
const instance = @import("instance.zig");

/// Limit what this Host allocates to `limit_bytes`. Zero removes the limit.
/// The header states what a limited Host does at its limit.
pub fn glowcap_host_set_memory_limit(host: ?*c.GlowcapHost, limit_bytes: u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    inst.core.setMemoryLimit(if (limit_bytes == 0) null else limit_bytes) catch |err| {
        const code = host_error.errToCode(err);
        if (err != error.InvalidMemoryLimit and err != error.MemoryLimitBelowUse) return code;
        // A Host that refuses a limit for its size counts, so it has a least limit.
        const least = inst.core.leastMemoryLimit() orelse return code;
        shared.setLastErrorCause(shared.lastErrorCauseFor(err), "host: {s}: the Host needs {d} bytes", .{ @errorName(err), least });
        return code;
    };
    return shared.GLOWCAP_OK;
}

/// Read into `*out_bytes` the share of this machine's memory, or of its
/// container's limit when that is smaller, that `percent` hundredths is. The
/// header states how an embedder uses it.
pub fn glowcap_host_machine_memory_share(percent: u32, out_bytes: ?*u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const out = out_bytes orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (percent == 0 or percent > 100) {
        shared.setLastError("host: a memory share is 1 to 100 hundredths", .{});
        return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    out.* = machine_memory.share(percent) orelse {
        shared.setLastError("host: this system does not say how much memory it allows", .{});
        return shared.GLOWCAP_ERR_NOT_FOUND;
    };
    return shared.GLOWCAP_OK;
}

/// Set how long a session's input may stay refused for memory before the
/// Host ends the session that holds the most, in milliseconds. Zero is
/// refused.
pub fn glowcap_host_set_memory_patience(host: ?*c.GlowcapHost, patience_ms: u32) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (instance.readerRefusal(&inst.core)) |code| return code;
    if (patience_ms == 0) {
        shared.setLastError("host: memory patience of zero milliseconds is refused", .{});
        return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    inst.core.opts.memory_patience_ms = patience_ms;
    return shared.GLOWCAP_OK;
}

/// Set how many bytes a session may hold and still have its new calls read
/// while the Host refuses new work. Zero gives no session that room.
pub fn glowcap_host_set_memory_session_floor(host: ?*c.GlowcapHost, floor_bytes: u32) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (instance.readerRefusal(&inst.core)) |code| return code;
    inst.core.setMemorySessionFloor(floor_bytes);
    return shared.GLOWCAP_OK;
}

/// Give the Host its embedder's monotonic time, and read into
/// `*out_wait_ms` how long may pass before the next call. The header
/// states when an embedder calls it.
pub fn glowcap_host_memory_progress(host: ?*c.GlowcapHost, now_ms: i64, out_wait_ms: ?*i64) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const wait = out_wait_ms orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (instance.readerRefusal(&inst.core)) |code| return code;
    if (!instance.embedderOwnsDrive(inst, "memory_progress")) return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    wait.* = inst.core.progressMemory(now_ms);
    return shared.GLOWCAP_OK;
}

/// Read where this Host stands against its memory limit: whether it refuses
/// new work, how many sessions have input waiting for memory, and how many
/// sessions it has refused and ended for memory since it began.
pub fn glowcap_host_memory_standing(host: ?*c.GlowcapHost, out_refusing: ?*u32, out_sessions_held: ?*u32, out_sessions_refused: ?*u64, out_sessions_ended: ?*u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const refusing = out_refusing orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const held = out_sessions_held orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const refused = out_sessions_refused orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const ended = out_sessions_ended orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (instance.readerRefusal(&inst.core)) |code| return code;
    const standing = inst.core.memoryStanding();
    refusing.* = @intFromBool(standing.refusing);
    held.* = standing.sessions_held;
    refused.* = standing.counts.sessions_refused;
    ended.* = standing.counts.sessions_ended;
    return shared.GLOWCAP_OK;
}

/// Read the bytes this Host's core holds now into `*out_allocated`, its
/// limit into `*out_limit`, zero when it has none, and the least limit it
/// takes now into `*out_least`.
pub fn glowcap_host_memory(host: ?*c.GlowcapHost, out_allocated: ?*u64, out_limit: ?*u64, out_least: ?*u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const allocated = out_allocated orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const limit = out_limit orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const least = out_least orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    if (instance.readerRefusal(&inst.core)) |code| return code;
    allocated.* = inst.memory.allocated();
    limit.* = if (inst.memory.limitsNow()) |limits| limits.limit else 0;
    // Every C Host counts, so it has a least limit.
    least.* = inst.core.leastMemoryLimit().?;
    return shared.GLOWCAP_OK;
}
