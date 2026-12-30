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
    var groups: [8192]u8 = undefined;
    return linuxLimit(machine, read("/proc/self/cgroup", &groups) orelse "", readLimit);
}

/// On a conventional cgroup mount a namespace may expose just its root,
/// or the process may be several levels below it. An unlimited leaf can
/// still be inside a service or slice with a ceiling of its own.
pub fn linuxLimit(machine: ?u64, groups: []const u8, comptime limitAt: fn ([:0]const u8) ?u64) ?u64 {
    var least = machine;
    var lines = std.mem.tokenizeScalar(u8, groups, '\n');
    var found = false;
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const id = fields.first();
        const controllers = fields.next() orelse continue;
        const unified = std.mem.eql(u8, id, "0") and controllers.len == 0;
        if (!unified) {
            var names = std.mem.tokenizeScalar(u8, controllers, ',');
            while (names.next()) |name| {
                if (std.mem.eql(u8, name, "memory")) break;
            } else continue;
        }
        const root = if (unified) "/sys/fs/cgroup" else "/sys/fs/cgroup/memory";
        const file = if (unified) "/memory.max" else "/memory.limit_in_bytes";
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        @memcpy(path[0..root.len], root);
        var end = root.len;
        var components = std.mem.tokenizeScalar(u8, fields.rest(), '/');
        while (true) {
            @memcpy(path[end..][0..file.len], file);
            path[end + file.len] = 0;
            if (limitAt(path[0 .. end + file.len :0])) |limit| least = @min(least orelse limit, limit);
            found = true;
            const part = components.next() orelse break;
            if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
                end + 1 + part.len + file.len >= path.len) break;
            path[end] = '/';
            end += 1;
            @memcpy(path[end..][0..part.len], part);
            end += part.len;
        }
    }
    if (!found) {
        for ([_][:0]const u8{ "/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory/memory.limit_in_bytes" }) |path| {
            const limit = limitAt(path) orelse continue;
            least = @min(least orelse limit, limit);
        }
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

fn readLimit(path: [:0]const u8) ?u64 {
    var text: [32]u8 = undefined;
    return parseLimit(read(path, &text) orelse return null);
}

fn read(path: [:0]const u8, text: []u8) ?[]const u8 {
    const posix = std.posix;
    // tolerant: a file that is absent or unreadable states no limit.
    const fd = posix.openatZ(posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer _ = posix.system.close(fd);
    // tolerant: a file that is absent or unreadable states no limit.
    const got = posix.read(fd, text) catch return null;
    return if (got == text.len) null else text[0..got];
}
