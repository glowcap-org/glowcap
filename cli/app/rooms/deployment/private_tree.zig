//! Which folders of a member the controller may empty: every directory on
//! the state mount and removable by the controller. The walk changes nothing.
//! Removal later makes read-only directories the controller owns writable.
const std = @import("std");
const Config = @import("config.zig").Config;
const log = @import("../../../operability/log.zig");

const Dir = std.Io.Dir;

/// `sticky` means only an entry's owner, or the directory's, may remove the entry.
pub const Identity = struct { mount: u64, owner: u32, sticky: bool = false, shared_write: bool = false };

/// Reads which mount a directory is on and who owns it. The walk takes it as
/// a parameter so a test can place a folder on another mount.
const Reader = fn (Dir, [:0]const u8) error{UnverifiedMount}!Identity;

// A directory bind mount can share its parent's device on Linux. Check
// the mount ID before descending, even inside the agent's writable home.
// The owner decides whether the controller may make the directory writable.
fn identity(dir: Dir, path: [:0]const u8) error{UnverifiedMount}!Identity {
    switch (@import("builtin").target.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var stat: linux.Statx = undefined;
            if (linux.statx(dir.handle, path, linux.AT.SYMLINK_NOFOLLOW, .{ .MNT_ID = true, .UID = true, .MODE = true }, &stat) != 0 or !stat.mask.MNT_ID or !stat.mask.UID or !stat.mask.MODE) return error.UnverifiedMount;
            return .{ .mount = stat.mnt_id, .owner = stat.uid, .shared_write = stat.mode & 0o022 != 0, .sticky = stat.mode & linux.S.ISVTX != 0 };
        },
        .macos => {
            var stat: std.c.Stat = undefined;
            if (std.c.fstatat(dir.handle, path, &stat, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.UnverifiedMount;
            return .{ .mount = @as(u32, @bitCast(stat.dev)), .owner = stat.uid, .shared_write = stat.mode & 0o022 != 0, .sticky = stat.mode & std.c.S.ISVTX != 0 };
        },
        else => return error.UnverifiedMount,
    }
}

pub fn mountId(dir: Dir) !u64 {
    return (try identity(dir, ".")).mount;
}

fn controllerId() u32 {
    return switch (@import("builtin").target.os.tag) {
        .linux => std.os.linux.geteuid(),
        else => std.c.geteuid(),
    };
}

/// An external backup has no deployment owner record. Only trust trees
/// the caller owns and other users cannot modify.
pub fn trustedMount(dir: Dir, path: [:0]const u8) !u64 {
    const found = try identity(dir, path);
    if (found.owner != controllerId() or found.shared_write) return error.UntrustedBackup;
    return found.mount;
}

/// Whether the controller can read, search and write the directory.
fn usable(dir: Dir, io: std.Io, path: []const u8) !bool {
    dir.access(io, path, .{ .read = true, .write = true, .execute = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return false,
        else => return err,
    };
    return true;
}

/// What ends the request instead of answering the owner.
pub const Fatal = error{ OutOfMemory, Canceled };

/// The refusals of the member tree walk. `TreeUnreadable` stands for any
/// filesystem error that stopped the walk, which the host log names.
pub const TreeRefusal = error{ ForeignMount, UnverifiedMount, Unremovable, TreeUnreadable };
pub const TreeError = TreeRefusal || Fatal;

// A foreign, read-only directory can be unlinked from its parent only
// when empty. Roots and retained copies always require full access.
const Access = enum { enter, empty_only };

fn checkDirectory(found: Identity, expected: u64, controller: u32, writable: bool) error{ ForeignMount, Unremovable }!Access {
    if (found.mount != expected) return error.ForeignMount;
    if (found.owner == controller) return .enter;
    if (found.sticky) return error.Unremovable;
    return if (writable) .enter else .empty_only;
}

// Docker may leave an empty mount target owned by root. Removing that
// entry requires write access to its parent only. Never chmod it or
// descend into it, even if it changes between preview and deletion.
fn requireEmpty(dir: Dir, io: std.Io, path: []const u8) !void {
    const child = try dir.openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer child.close(io);
    var entries = child.iterate();
    if (try entries.next(io) != null) return error.Unremovable;
}

fn inspectDirectory(comptime read: Reader, dir: Dir, io: std.Io, path: [:0]const u8, expected: u64, controller: u32) !Access {
    const found = try read(dir, path);
    return checkDirectory(found, expected, controller, found.owner == controller or try usable(dir, io, path));
}

/// Every directory stays on the state mount and is one the controller can
/// remove. Nothing changes: removal later makes read-only directories the
/// controller owns writable, and this walk proves none of them is foreign.
/// The log names the folder that refuses, for the host operator.
fn walkTree(comptime read: Reader, state: Config, member: Config) !void {
    return inspectTree(read, state, member, "bots", {});
}

/// Retained copies need the same directory checks and a review of each file.
pub fn retained(state: Config, copy: Config, parent: [:0]const u8, review: anytype) !void {
    return inspectTree(identity, state, copy, parent, review);
}

fn inspectTree(comptime read: Reader, state: Config, member: Config, parent: [:0]const u8, review: anytype) !void {
    const archive = @TypeOf(review) != void;
    const expected = (try read(state.dir, ".")).mount;
    if ((try read(state.dir, parent)).mount != expected) return error.ForeignMount;
    const controller = controllerId();
    if (try inspectDirectory(read, member.dir, member.io, ".", expected, controller) != .enter) return error.Unremovable;
    const dir = try member.dir.openDir(member.io, ".", .{ .iterate = true });
    defer dir.close(member.io);
    var walker = try dir.walkSelectively(state.gpa);
    defer walker.deinit();
    defer while (walker.stack.items.len > 0) walker.leave(state.io);
    while (try walker.next(state.io)) |entry| {
        if (entry.kind == .unknown) return refused(state, member, entry.path, error.UnverifiedMount);
        if (archive) {
            if (entry.kind != .directory and entry.kind != .file) return error.UnsafeArchiveEntry;
            if (entry.kind == .file and (try read(entry.dir, entry.basename)).mount != expected) return error.ForeignMount;
            try review.record(entry);
        }
        if (entry.kind != .directory) continue;
        const access = inspectDirectory(read, entry.dir, state.io, entry.basename, expected, controller) catch |err| switch (err) {
            inline error.ForeignMount, error.UnverifiedMount, error.Unremovable => |named| return refused(state, member, entry.path, named),
            else => return err,
        };
        if (access == .empty_only) {
            if (archive) return refused(state, member, entry.path, error.Unremovable);
            requireEmpty(entry.dir, state.io, entry.basename) catch |err| switch (err) {
                error.Unremovable => return refused(state, member, entry.path, error.Unremovable),
                else => return err,
            };
            continue;
        }
        walker.enter(state.io, entry) catch |err| {
            const cause: anyerror = err;
            if (cause == error.Canceled or cause == error.OutOfMemory) return err;
            log.err(state.io, "could not read {s}/{s} ({s})", .{ member.path, entry.path, @errorName(err) });
            return error.TreeUnreadable;
        };
    }
}

fn refused(state: Config, member: Config, path: []const u8, comptime err: TreeRefusal) TreeRefusal {
    log.err(state.io, "{s}/{s} cannot be deleted ({s})", .{ member.path, path, @errorName(err) });
    return err;
}

pub fn privateTree(state: Config, member: Config) TreeError!void {
    walkTree(identity, state, member) catch |err| switch (err) {
        inline error.ForeignMount, error.UnverifiedMount, error.Unremovable, error.TreeUnreadable, error.OutOfMemory, error.Canceled => |named| return named,
        else => {
            log.err(state.io, "could not read all of {s} ({s})", .{ member.path, @errorName(err) });
            return error.TreeUnreadable;
        },
    };
}

/// Make every directory below `dir` searchable and writable when it is not
/// already, so a read-only tree can be emptied. Symlinks are never followed.
fn unlock(gpa: std.mem.Allocator, io: std.Io, dir: Dir) !void {
    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit();
    defer while (walker.stack.items.len > 0) walker.leave(io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!try usable(entry.dir, io, entry.basename)) {
            if ((try identity(entry.dir, entry.basename)).owner != controllerId()) {
                // rmdir checks emptiness atomically. Never recurse or chmod here.
                try entry.dir.deleteDir(io, entry.basename);
                continue;
            }
            try entry.dir.setFilePermissions(io, entry.basename, .fromMode(0o700), .{ .follow_symlinks = false });
        }
        try walker.enter(io, entry);
    }
}

/// Remove `root/stage`. Its `project-id` is the record that resumes a
/// deletion, so it goes after everything else and before the directory.
/// A stage that is already gone is removed.
pub fn removeStage(gpa: std.mem.Allocator, io: std.Io, root: Dir, stage: []const u8) !void {
    {
        const writable = usable(root, io, stage) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (!writable) try root.setFilePermissions(io, stage, .fromMode(0o700), .{ .follow_symlinks = false });
        const dir = try root.openDir(io, stage, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        try unlock(gpa, io, dir);
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |name| gpa.free(name);
            names.deinit(gpa);
        }
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            if (!std.mem.eql(u8, entry.name, "project-id")) try names.append(gpa, try gpa.dupe(u8, entry.name));
        }
        for (names.items) |name| try dir.deleteTree(io, name);
        dir.deleteFile(io, "project-id") catch |err| switch (err) {
            error.FileNotFound => {}, // tolerant: an earlier attempt removed it, and the directory is what remains.
            else => return err,
        };
    }
    try root.deleteDir(io, stage);
}

test "removal empties a read-only tree and its directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".deleting-iris/agent-home/cache/pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = ".deleting-iris/project-id", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".deleting-iris/agent-home/cache/pkg/file", .data = "x" });
    try tmp.dir.symLink(io, "../..", ".deleting-iris/agent-home/up", .{ .is_directory = true });
    for ([_][]const u8{ "cache/pkg", "cache" }) |path| {
        const full = try std.testing.allocator.print(".deleting-iris/agent-home/{s}", .{path});
        defer std.testing.allocator.free(full);
        try tmp.dir.setFilePermissions(io, full, .fromMode(0o555), .{});
    }
    try removeStage(std.testing.allocator, io, tmp.dir, ".deleting-iris");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".deleting-iris", .{}));
    // The host removed the directory first: nothing is left to remove.
    try removeStage(std.testing.allocator, io, tmp.dir, ".deleting-iris");
}

test "a directory is removable when it is the controller's or writable by it" {
    const mine: Identity = .{ .mount = 7, .owner = 1000 };
    const theirs: Identity = .{ .mount = 7, .owner = 0 };
    try std.testing.expectEqual(.enter, try checkDirectory(mine, 7, 1000, false));
    try std.testing.expectEqual(.enter, try checkDirectory(theirs, 7, 1000, true));
    try std.testing.expectEqual(.empty_only, try checkDirectory(theirs, 7, 1000, false));
    try std.testing.expectError(error.ForeignMount, checkDirectory(mine, 8, 1000, true));
    try std.testing.expectEqual(.enter, try checkDirectory(.{ .mount = 7, .owner = 1000, .sticky = true }, 7, 1000, true));
    try std.testing.expectError(error.Unremovable, checkDirectory(.{ .mount = 7, .owner = 0, .sticky = true }, 7, 1000, true));
}

test "the reader reports a sticky directory as the controller's own" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "plain");
    try tmp.dir.createDirPath(io, "shared");
    try tmp.dir.setFilePermissions(io, "shared", .fromMode(0o1777), .{});
    const plain = try identity(tmp.dir, "plain");
    const shared = try identity(tmp.dir, "shared");
    try std.testing.expect(!plain.sticky and shared.sticky);
    try std.testing.expectEqual(controllerId(), shared.owner);
    try std.testing.expectEqual(plain.mount, shared.mount);
}

/// A reader that puts the directory named `apart` on its own mount.
fn mounted(comptime apart: []const u8) Reader {
    return struct {
        fn read(_: Dir, path: [:0]const u8) error{UnverifiedMount}!Identity {
            return .{ .mount = if (std.mem.eql(u8, Dir.path.basename(path), apart)) 8 else 7, .owner = controllerId() };
        }
    }.read;
}

test "the walk refuses a folder on another mount at any depth" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bots/iris/home/work/data");
    const member = try tmp.dir.openDir(io, "bots/iris", .{ .iterate = true });
    defer member.close(io);
    const state: Config = .{ .io = io, .gpa = std.testing.allocator, .dir = tmp.dir, .path = "state", .templates = "" };
    const iris: Config = .{ .io = io, .gpa = std.testing.allocator, .dir = member, .path = "state/bots/iris", .templates = "" };
    log.test_capture.reset();
    try std.testing.expectError(error.ForeignMount, walkTree(mounted("data"), state, iris));
    try std.testing.expect(std.mem.find(u8, log.test_capture.captured(), "state/bots/iris/home/work/data cannot be deleted (ForeignMount)") != null);
    try std.testing.expectError(error.ForeignMount, walkTree(mounted("bots"), state, iris));
    try walkTree(mounted("elsewhere"), state, iris);
}

test "a Docker mount target containing even a zero-byte file needs write access" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "agent-home/.pi/agent";
    try tmp.dir.createDirPath(io, path);
    try requireEmpty(tmp.dir, io, path);
    try std.testing.expectError(error.Unremovable, requireEmpty(tmp.dir, io, "agent-home/.pi"));
    try tmp.dir.writeFile(io, .{ .sub_path = path ++ "/models.json", .data = "" });
    try std.testing.expectError(error.Unremovable, requireEmpty(tmp.dir, io, path));
}
