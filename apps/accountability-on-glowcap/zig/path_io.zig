//! Directory creation and private file writes at product I/O boundaries.
//!
//! A byte-for-byte copy of `cli/operability/path_io.zig` below the header, held
//! identical by `zig build source-check`. It is copied rather than imported
//! because this application's whole claim is that it is an *ordinary consumer*
//! of glowcap: it wraps the caller-owned `Peer` and `Vat` and reaches for
//! nothing else in the repository. Importing a module rooted in `cli/` would
//! make that claim false, and the helper works around a Zig standard-library
//! wart rather than anything glowcap owns, so it does not belong on glowcap's
//! public surface either.
//!
//! `createDirPath` creates missing paths through symlinked parents, but asking
//! it to create an existing symlink to a directory (macOS `/tmp`) returns
//! `NotDir`. Probe with `openDir` first, which follows directory symlinks.

const std = @import("std");

const Io = std.Io;

/// A directory only its owner can list or enter: state that holds a secret.
pub const private_dir: Io.File.Permissions = .fromMode(0o700);
/// A file only its owner can read or write: a secret or its lock.
pub const private_file: Io.File.Permissions = .fromMode(0o600);

/// Create `path` and any missing parents with `permissions`.
pub fn ensureDirPath(io: Io, path: []const u8, permissions: Io.File.Permissions) !void {
    const cwd = Io.Dir.cwd();
    if (cwd.openDir(io, path, .{})) |dir| {
        dir.close(io);
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    _ = cwd.createDirPathStatus(io, path, permissions) catch |err| switch (err) {
        // Another creator may have won between the open and mkdir. Verify the
        // winner is a directory rather than accepting an arbitrary collision.
        error.PathAlreadyExists => {
            const dir = try cwd.openDir(io, path, .{});
            dir.close(io);
        },
        else => return err,
    };
}

pub fn ensureParentDir(io: Io, path: []const u8, permissions: Io.File.Permissions) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| try ensureDirPath(io, dir, permissions);
}

/// Write `bytes` to `name` under `dir` whole and owner-only. An unnamed or
/// temporary file is filled and synced, then linked or renamed into place, so
/// a crash leaves the previous file or none, never a partial one. Without
/// `replace`, an existing file is refused with `error.PathAlreadyExists`.
pub fn writePrivateFile(io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8, replace: bool) !void {
    var file = try dir.createFileAtomic(io, name, .{ .permissions = private_file, .replace = replace });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    if (replace) try file.replace(io) else try file.link(io);
}
