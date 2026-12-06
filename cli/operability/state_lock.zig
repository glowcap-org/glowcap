//! Single-writer flock for CapTP product identity/state (ADR-0032).
//!
//! Product layout locks `$GLOWCAP_STATE/lock` (beside `…/identity`) for the
//! process lifetime so two fronts cannot mint/rotate identity or clobber
//! session sidecar state concurrently. A loose `--identity` seed locks
//! `<path>.lock` beside the file instead. Released on process exit (and
//! explicitly on `Guard.deinit`).
const std = @import("std");
const log = @import("log.zig");
const path_io = @import("path_io.zig");

const Io = std.Io;

pub const Guard = struct {
    io: Io,
    file: Io.File,

    pub fn deinit(self: *Guard) void {
        self.file.unlock(self.io);
        self.file.close(self.io);
        self.* = undefined;
    }
};

/// Directory that owns the identity file (parent of `…/identity`).
pub fn stateDirOfIdentity(identity_path: []const u8) []const u8 {
    return std.Io.Dir.path.dirname(identity_path) orelse ".";
}

/// Lock path for an identity seed.
///
/// Product layout (`$GLOWCAP_STATE/identity`) locks `$GLOWCAP_STATE/lock` so the
/// whole state dir is single-writer. A loose `--identity` file (not named
/// `identity`) locks `<path>.lock` beside the seed so two seeds under `/tmp`
/// do not contend on `/tmp/lock`.
pub fn lockPathForIdentity(buf: []u8, identity_path: []const u8) ![]const u8 {
    const base = std.Io.Dir.path.basename(identity_path);
    if (std.mem.eql(u8, base, "identity")) {
        const dir = stateDirOfIdentity(identity_path);
        return try std.mem.print(buf, "{s}/lock", .{dir});
    }
    return try std.mem.print(buf, "{s}.lock", .{identity_path});
}

fn lockPath(buf: []u8, state_dir: []const u8) ![]const u8 {
    return try std.mem.print(buf, "{s}/lock", .{state_dir});
}

/// Non-blocking exclusive acquire on `state_dir/lock`. Prefer
/// `tryAcquireForIdentity` when the caller holds an identity path.
pub fn tryAcquire(io: Io, state_dir: []const u8) !Guard {
    return tryAcquireDirectory(io, state_dir, .exclusive);
}

/// Hold shared state stable while independently owned children are changed.
pub fn tryAcquireShared(io: Io, state_dir: []const u8) !Guard {
    return tryAcquireDirectory(io, state_dir, .shared);
}

fn tryAcquireDirectory(io: Io, state_dir: []const u8, mode: Io.File.Lock) !Guard {
    try path_io.ensureDirPath(io, state_dir, .default_dir);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try lockPath(&path_buf, state_dir);
    return tryAcquirePath(io, path, mode);
}

/// Non-blocking exclusive acquire for the identity at `identity_path`. A
/// missing state directory is created owner-only, as is every lock file.
pub fn tryAcquireForIdentity(io: Io, identity_path: []const u8) !Guard {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try lockPathForIdentity(&path_buf, identity_path);
    try path_io.ensureParentDir(io, path, path_io.private_dir);
    return tryAcquirePath(io, path, .exclusive);
}

fn tryAcquirePath(io: Io, path: []const u8, mode: Io.File.Lock) !Guard {
    const file = Io.Dir.cwd().createFile(io, path, .{
        .read = true,
        .truncate = false,
        .permissions = path_io.private_file,
        .lock = mode,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => return error.Busy,
        else => return err,
    };
    return .{ .io = io, .file = file };
}

/// Say why the state lock for `identity_path` was refused and the one thing
/// that clears it. Another glowcap holding it is the expected case. Anything
/// else is almost always a state directory this user cannot write.
pub fn describeLockFailure(buf: []u8, err: anyerror, identity_path: []const u8) []const u8 {
    if (err == error.Busy) return log.renderBounded(buf, "identity {s} is locked by another glowcap process. Wait for it to finish, or set GLOWCAP_STATE to another directory", .{identity_path});
    return log.renderBounded(buf, "cannot lock the state directory of identity {s}: {s}. Make {s} writable by you, or set GLOWCAP_STATE to a directory you own", .{ identity_path, @errorName(err), stateDirOfIdentity(identity_path) });
}
