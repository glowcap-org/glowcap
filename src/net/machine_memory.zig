//! How much memory this process may use: the machine's memory, or its
//! container's limit when that is smaller. A WebAssembly module's container
//! is its linear memory, which grows no further than its address space. A
//! Host's memory limit is a byte count, so an embedder turns a share of this
//! into bytes once, when its Host starts.
const std = @import("std");
const builtin = @import("builtin");

/// The bytes the machine or its container allows this process, or null where
/// the operating system does not say. A WebAssembly module reads its address
/// space, the most its memory grows to. Its embedder may allow less, and one
/// that knows passes its own number to the Host.
pub fn allowed() ?u64 {
    if (builtin.target.cpu.arch.isWasm()) return @as(u64, std.math.maxInt(usize)) + 1;
    switch (builtin.target.os.tag) {
        .freestanding, .wasi, .emscripten => return null,
        else => {},
    }
    // tolerant: a system that does not say leaves the answer to its container, or unknown.
    const machine: ?u64 = std.process.totalSystemMemory() catch null;
    if (builtin.target.os.tag != .linux) return machine;
    var least = machine;
    for ([_][*:0]const u8{ "/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory/memory.limit_in_bytes" }) |path| {
        const limit = readLimit(path) orelse continue;
        least = @min(least orelse limit, limit);
    }
    return least;
}

/// `percent` hundredths of `allowed`, or null where that is unknown or the
/// share is not between 1 and 100.
pub fn share(percent: u32) ?u64 {
    if (percent == 0 or percent > 100) return null;
    const all = allowed() orelse return null;
    return all / 100 * percent + all % 100 * percent / 100;
}

/// The limit a control group file states, or null when it states none.
pub fn parseLimit(text: []const u8) ?u64 {
    // tolerant: the word `max` and any other text state no limit.
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) catch null;
}

fn readLimit(path: [*:0]const u8) ?u64 {
    const posix = std.posix;
    // tolerant: a file that is absent or unreadable states no limit.
    const fd = posix.openatZ(posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer _ = posix.system.close(fd);
    var text: [32]u8 = undefined;
    // tolerant: a file that is absent or unreadable states no limit.
    const got = posix.read(fd, &text) catch return null;
    return parseLimit(text[0..got]);
}
