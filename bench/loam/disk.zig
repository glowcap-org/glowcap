//! Disk fixtures shared by Loam benchmarks. Only directories created
//! here are removed here. Disk fill uses the caller's directory.
const std = @import("std");
const sqlite = @import("loam_sqlite");

pub const Engine = enum {
    lmdb,
    sqlite,

    pub fn Type(comptime engine: Engine) type {
        return switch (engine) {
            .lmdb => @import("loam_lmdb").Lmdb,
            .sqlite => sqlite.Sqlite,
        };
    }

    /// Observe file length outside the measured operation. A missing WAL
    /// is normal before the first write. Report all other filesystem errors.
    pub fn walBytes(comptime engine: Engine, dir: *const Temp) !u64 {
        if (engine != .sqlite) return 0;
        const path = dir.path ++ "/" ++ sqlite.file_name ++ "-wal";
        const stat = std.Io.Dir.cwd().statFile(dir.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        return stat.size;
    }
};

pub const Temp = struct {
    const prefix = "zig-out/loam-";
    io: std.Io,
    path: [prefix.len + 32:0]u8,

    pub fn create(io: std.Io) !Temp {
        var random: [16]u8 = undefined;
        std.Io.random(io, &random);
        const dir: Temp = .{ .io = io, .path = prefix.* ++ std.fmt.bytesToHex(random, .lower) ++ [0:0]u8{} };
        try std.Io.Dir.cwd().createDir(io, &dir.path, .default_dir);
        return dir;
    }

    pub fn deinit(self: *const Temp) void {
        std.Io.Dir.cwd().deleteTree(self.io, &self.path) catch |err| std.debug.panic("cannot remove {s}: {s}", .{ &self.path, @errorName(err) });
    }
};
