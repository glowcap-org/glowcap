//! A fresh state directory under /tmp for one CLI case, removed with its
//! contents afterward even when the case made it read-only.

const std = @import("std");

const Io = std.Io;

/// Skip a case that makes a directory unwritable to prove a refusal. Root
/// ignores directory modes, so as root the write succeeds and the case would
/// prove nothing, or run a real listener until its deadline.
pub fn skipUnlessModesBind() error{SkipZigTest}!void {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
}

pub const Scratch = struct {
    io: Io,
    buf: [Io.Dir.max_path_bytes]u8 = undefined,
    path: []const u8 = "",

    pub fn init(self: *Scratch, io: Io, comptime name: []const u8) !void {
        self.io = io;
        self.path = try std.mem.print(&self.buf, "/tmp/glowcap-cli-" ++ name ++ "-{d}", .{std.os.linux.getpid()});
        // tolerant: a missing directory, or a stale one a prior run left, is all that is lost, and each case starts from what remains.
        Io.Dir.cwd().deleteTree(io, self.path) catch {};
        try Io.Dir.cwd().createDirPath(io, self.path);
    }

    pub fn deinit(self: *Scratch) void {
        // tolerant: a case that never restricted the directory leaves its mode as it was.
        _ = self.chmod(0o700);
        // tolerant: a leftover directory in /tmp is all that is lost, and the next run clears it first.
        Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
    }

    /// `buf` receives `<path>/<leaf>`.
    pub fn join(self: *const Scratch, buf: []u8, leaf: []const u8) ![]const u8 {
        return std.mem.print(buf, "{s}/{s}", .{ self.path, leaf });
    }

    /// Set the directory's own mode. False when the kernel refused.
    pub fn chmod(self: *const Scratch, mode: std.posix.mode_t) bool {
        var z: [Io.Dir.max_path_bytes]u8 = undefined;
        @memcpy(z[0..self.path.len], self.path);
        z[self.path.len] = 0;
        return std.os.linux.chmod(@ptrCast(&z), mode) == 0;
    }
};
