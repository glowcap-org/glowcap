//! The owner approves one project. Its enrollment, resolved Compose mounts
//! and Docker volume labels must still agree when the controller acts.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const volumes = @import("volumes.zig");
const Selected = volumes.Selected;
const members = @import("members.zig");
const log = @import("../../../operability/log.zig");
const eql = std.mem.eql;

const grant = "admin-delete";

pub fn allow(member: Config) !void {
    try member.write(grant, try member.read("project-id") orelse return error.InvalidBotProject, false);
}

fn kind(config: Config, path: []const u8) !?std.Io.File.Kind {
    const stat = config.dir.statFile(config.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return stat.kind;
}

/// Management alone grants no deletion right. A host can opt an older
/// project in by writing its own project-id to admin-delete. A trailing
/// newline from `echo` is part of the file, never of the id.
pub fn granted(state: Config, member: Config) !bool {
    if (try kind(member, grant) != .file) return false;
    if (try kind(state, "bots") != .directory or try kind(state, "bots.override.yml") != null) return false;
    const dir = try member.dir.openDir(member.io, ".", .{ .iterate = true });
    defer dir.close(member.io);
    var entries = dir.iterate();
    while (try entries.next(member.io)) |entry| {
        if (entry.kind == .directory and (eql(u8, entry.name, "agent-home") or eql(u8, entry.name, "instructions"))) continue;
        if (entry.kind != .file) return false;
        for ([_][]const u8{ grant, "project-id", "admin-state", "admin-access", "admin-assignment", "bot.env", "bot-link", "lock" }) |allowed| {
            if (eql(u8, entry.name, allowed)) break;
        } else return false;
    }
    for ([_][]const u8{ "agent-home", "instructions" }) |path| if (try kind(member, path) != .directory) return false;
    const instructions = try member.dir.openDir(member.io, "instructions", .{ .iterate = true, .follow_symlinks = false });
    defer instructions.close(member.io);
    var files = instructions.iterate();
    while (try files.next(member.io)) |file| {
        if (file.kind != .file or !eql(u8, file.name, "role.md")) return false;
    }
    const settings = try member.read("bot.env") orelse return false;
    var lines = std.mem.tokenizeAny(u8, settings, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "#") and std.mem.find(u8, trimmed, "GLOWCAP_ROOMS_BOT_WORKDIR") != null) return false;
    }
    const id = try member.read("project-id") orelse return false;
    return eql(u8, id, std.mem.trim(u8, try member.read(grant) orelse return false, " \t\r\n"));
}

const Dir = std.Io.Dir;

const Identity = struct { mount: u64, owner: u32 };

// A directory bind mount can share its parent's device on Linux. Check
// the mount ID before descending, even inside the agent's writable home.
// The owner decides whether the controller may make the directory writable.
fn identity(dir: Dir, path: [:0]const u8) !Identity {
    switch (@import("builtin").target.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var stat: linux.Statx = undefined;
            if (linux.statx(dir.handle, path, linux.AT.SYMLINK_NOFOLLOW, .{ .MNT_ID = true, .UID = true }, &stat) != 0 or !stat.mask.MNT_ID or !stat.mask.UID) return error.UnverifiedMount;
            return .{ .mount = stat.mnt_id, .owner = stat.uid };
        },
        .macos => {
            var stat: std.c.Stat = undefined;
            if (std.c.fstatat(dir.handle, path, &stat, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.UnverifiedMount;
            return .{ .mount = @as(u32, @bitCast(stat.dev)), .owner = stat.uid };
        },
        else => return error.UnverifiedMount,
    }
}

fn controllerId() u32 {
    return switch (@import("builtin").target.os.tag) {
        .linux => std.os.linux.geteuid(),
        else => std.c.geteuid(),
    };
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
const Fatal = error{ OutOfMemory, Canceled };

/// The refusals of the member tree walk. `TreeUnreadable` stands for any
/// filesystem error that stopped the walk, which the host log names.
pub const TreeRefusal = error{ ForeignMount, UnverifiedMount, Unremovable, TreeUnreadable };
pub const TreeError = TreeRefusal || Fatal;

/// A directory is on this mount, and the controller can empty it: it can
/// write and search it, or it owns the directory and can make it writable.
fn checkDirectory(found: Identity, expected: u64, controller: u32, writable: bool) error{ ForeignMount, Unremovable }!void {
    if (found.mount != expected) return error.ForeignMount;
    if (found.owner != controller and !writable) return error.Unremovable;
}

fn inspectDirectory(dir: Dir, io: std.Io, path: [:0]const u8, expected: u64, controller: u32) !void {
    const found = try identity(dir, path);
    const writable = found.owner == controller or try usable(dir, io, path);
    try checkDirectory(found, expected, controller, writable);
}

/// Every directory stays on the state mount and is one the controller can
/// remove. Nothing changes: removal later makes read-only directories the
/// controller owns writable, and this walk proves none of them is foreign.
fn walkTree(state: Config, member: Config) !void {
    const expected = (try identity(state.dir, ".")).mount;
    if ((try identity(state.dir, "bots")).mount != expected) return error.ForeignMount;
    const controller = controllerId();
    try inspectDirectory(member.dir, member.io, ".", expected, controller);
    const dir = try member.dir.openDir(member.io, ".", .{ .iterate = true });
    defer dir.close(member.io);
    var walker = try dir.walkSelectively(state.gpa);
    defer walker.deinit();
    defer while (walker.stack.items.len > 0) walker.leave(state.io);
    while (try walker.next(state.io)) |entry| {
        if (entry.kind == .unknown) return error.UnverifiedMount;
        if (entry.kind != .directory) continue;
        try inspectDirectory(entry.dir, state.io, entry.basename, expected, controller);
        try walker.enter(state.io, entry);
    }
}

fn privateTree(state: Config, member: Config) TreeError!void {
    walkTree(state, member) catch |err| switch (err) {
        inline error.ForeignMount, error.UnverifiedMount, error.Unremovable, error.OutOfMemory, error.Canceled => |named| return named,
        else => {
            log.err(state.io, "could not read all of {s} ({s})", .{ member.path, @errorName(err) });
            return error.TreeUnreadable;
        },
    };
}

const slots = [_]struct { service: []const u8, target: []const u8, key: []const u8 }{
    .{ .service = "bot", .target = "/bot-state", .key = "bot-state" },
    .{ .service = "bot", .target = "/bot-state/home", .key = "bot-home" },
    .{ .service = "member-session", .target = "/session-state", .key = "session-state" },
};

const Volume = struct {
    Name: []const u8,
    Driver: []const u8,
    Options: ?std.json.ArrayHashMap([]const u8),
    Labels: struct {
        @"com.docker.compose.project": []const u8,
        @"com.docker.compose.volume": []const u8,
    },
};

const Names = []const []const u8;

/// The refusals of the Docker and Compose checks. `DockerUnreadable` stands
/// for any other failure to read Compose or Docker, which the host log names.
pub const VolumeRefusal = error{
    MissingDeploymentMount,
    MissingDeploymentVolume,
    AmbiguousDeploymentMount,
    UnsupportedDeploymentMount,
    ExternalDeploymentVolume,
    AmbiguousDeploymentVolume,
    InvalidDeploymentVolume,
    UnexpectedVolumeName,
    ForeignVolume,
    SharedVolume,
    VolumeVanished,
    DockerUnreadable,
};
pub const VolumeError = VolumeRefusal || Fatal;

pub const VerifyError = TreeError || VolumeError;

/// Every cause the owner reads words for.
pub const Refusal = TreeRefusal || VolumeRefusal;

fn dockerFailure(io: std.Io, err: anyerror) VolumeError {
    switch (err) {
        inline error.MissingDeploymentMount,
        error.MissingDeploymentVolume,
        error.AmbiguousDeploymentMount,
        error.UnsupportedDeploymentMount,
        error.ExternalDeploymentVolume,
        error.AmbiguousDeploymentVolume,
        error.InvalidDeploymentVolume,
        error.UnexpectedVolumeName,
        error.ForeignVolume,
        error.SharedVolume,
        error.VolumeVanished,
        error.OutOfMemory,
        error.Canceled,
        => |named| return named,
        else => {
            log.err(io, "could not read Compose or Docker state ({s})", .{@errorName(err)});
            return error.DockerUnreadable;
        },
    }
}

/// What the owner reads: the cause and who can act. The caller adds what
/// changed between them.
pub const Words = struct { cause: []const u8, remedy: []const u8 };

pub fn refusal(err: Refusal) Words {
    return switch (err) {
        error.ForeignMount, error.UnverifiedMount => .{
            .cause = "A folder in this bot's files is a separate mount, so I can't confirm the files belong only to it.",
            .remedy = "Ask the host operator to check the bot's folder.",
        },
        error.TreeUnreadable => .{
            .cause = "I couldn't read all of this bot's files on the host.",
            .remedy = "Ask the host operator to check their permissions.",
        },
        error.Unremovable => .{
            .cause = "A folder in this bot's files belongs to another user and is not mine to remove.",
            .remedy = "Ask the host operator to change its owner or permissions.",
        },
        error.MissingDeploymentMount, error.MissingDeploymentVolume, error.AmbiguousDeploymentMount, error.UnsupportedDeploymentMount, error.ExternalDeploymentVolume, error.AmbiguousDeploymentVolume, error.InvalidDeploymentVolume, error.UnexpectedVolumeName => .{
            .cause = "Compose does not map this bot's state to three private volumes named for its project.",
            .remedy = "Ask the host operator to check the storage.",
        },
        error.ForeignVolume => .{
            .cause = "A Docker volume with one of this bot's names has other labels, another driver or custom options.",
            .remedy = "Ask the host operator to check the storage.",
        },
        error.SharedVolume => .{
            .cause = "A container still uses one of this bot's volumes.",
            .remedy = "Ask the host operator to check the storage.",
        },
        error.VolumeVanished => .{
            .cause = "A volume changed while I was checking it.",
            .remedy = "Send the request again.",
        },
        error.DockerUnreadable => .{
            .cause = "I couldn't read this bot's Compose configuration or its volumes from Docker.",
            .remedy = "Ask the host operator to check Docker.",
        },
    };
}

/// What a deletion leaves behind. `unchanged` means the name is back and
/// nothing was removed. `incomplete` lists the volumes Docker may still hold.
/// `directory_remains` means every volume is gone and `bots/.deleting-NAME`
/// could not be removed.
pub const Finish = union(enum) { deleted, unchanged, incomplete: Names, directory_remains };

const Verdict = enum { deleted, unchanged, incomplete, directory_remains };

/// Decide the outcome. `refused` is Docker's definite refusal with a volume
/// listing that confirms it. A timeout or a failed listing leaves the
/// volumes unknown, so only a refusal on a first attempt that removed nothing
/// can restore the name. A resumed deletion has already retired the bot.
/// The directory is removed only once no volume is left.
fn settle(resumed: bool, refused: bool, present: usize, remaining: usize, directory_removed: bool) Verdict {
    if (remaining == 0) return if (directory_removed) .deleted else .directory_remains;
    return if (!resumed and refused and remaining == present) .unchanged else .incomplete;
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
            try entry.dir.setFilePermissions(io, entry.basename, .fromMode(0o700), .{ .follow_symlinks = false });
        }
        try walker.enter(io, entry);
    }
}

/// Remove `root/stage`. Its `project-id` is the record that resumes a
/// deletion, so it goes after everything else and before the directory.
fn removeStage(gpa: std.mem.Allocator, io: std.Io, root: Dir, stage: []const u8) !void {
    {
        if (!try usable(root, io, stage)) try root.setFilePermissions(io, stage, .fromMode(0o700), .{ .follow_symlinks = false });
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
            if (!eql(u8, entry.name, "project-id")) try names.append(gpa, try gpa.dupe(u8, entry.name));
        }
        for (names.items) |name| try dir.deleteTree(io, name);
        dir.deleteFile(io, "project-id") catch |err| switch (err) {
            error.FileNotFound => {}, // tolerant: an earlier attempt removed it, and the directory is what remains.
            else => return err,
        };
    }
    try root.deleteDir(io, stage);
}

fn expectedName(gpa: std.mem.Allocator, project: []const u8, key: []const u8) ![]const u8 {
    return gpa.print("{s}_{s}", .{ project, key });
}

pub const Storage = struct {
    /// The expected volumes that exist and passed verification. A bot whose
    /// creation failed can hold fewer than three, or none.
    present: Names,

    /// Resolve the three expected volume names, then verify each one that
    /// exists. A volume that does not exist is already gone. Resolve the
    /// model before stopping a working bot and refuse any foreign container.
    pub fn verify(state: Config, docker: Docker, member: Config, project: []const u8, detached: bool) VerifyError!Storage {
        try privateTree(state, member);
        const names = modelNames(state, docker, member, project) catch |err| return dockerFailure(state.io, err);
        return checkVolumes(state, docker, project, &names, detached) catch |err| return dockerFailure(state.io, err);
    }

    /// Verify the volumes that remain once the retired directory holds the
    /// project. The directory is the record that the owner confirmed, so
    /// neither Compose nor the member's files take part.
    pub fn verifyRemaining(state: Config, docker: Docker, project: []const u8) VolumeError!Storage {
        var names: [slots.len][]const u8 = undefined;
        for (slots, &names) |slot, *name| name.* = expectedName(state.gpa, project, slot.key) catch |err| return dockerFailure(state.io, err);
        return checkVolumes(state, docker, project, &names, true) catch |err| return dockerFailure(state.io, err);
    }

    fn modelNames(state: Config, docker: Docker, member: Config, project: []const u8) ![slots.len][]const u8 {
        const compose = try members.composeFor(state, member, docker, project);
        const model = try Selected.loadArgs(docker, try compose.args(&.{ "config", "--format", "json" }));
        defer model.deinit();
        var names: [slots.len][]const u8 = undefined;
        for (slots, &names) |slot, *name| {
            const resolved = try model.mountName(slot.service, slot.target, true);
            if (!eql(u8, resolved, try expectedName(state.gpa, project, slot.key))) return error.UnexpectedVolumeName;
            name.* = resolved;
        }
        return names;
    }

    /// Each expected volume that exists is a local volume with this project's
    /// labels, no options and no container outside the project.
    fn checkVolumes(state: Config, docker: Docker, project: []const u8, names: Names, detached: bool) !Storage {
        const present = try volumes.existing(docker, names);
        if (present.len == 0) return .{ .present = present };
        const inspect = try std.mem.concat(state.gpa, []const u8, &.{ &.{ "volume", "inspect" }, present });
        const data = try docker.privateQuery(inspect);
        const found = try std.json.parseFromSliceLeaky([]const Volume, state.gpa, data, .{ .ignore_unknown_fields = true });
        if (found.len != present.len) return error.VolumeVanished;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(state.gpa, &.{ "ps", "--all", "--format", "{{.Label \"com.docker.compose.project\"}}!" });
        for (found) |vol| {
            const slot = for (slots, names) |candidate, name| {
                if (eql(u8, vol.Name, name)) break candidate;
            } else return error.ForeignVolume;
            if (!eql(u8, vol.Driver, "local") or
                !eql(u8, vol.Labels.@"com.docker.compose.project", project) or
                !eql(u8, vol.Labels.@"com.docker.compose.volume", slot.key)) return error.ForeignVolume;
            if (vol.Options) |options| if (options.map.count() != 0) return error.ForeignVolume;
            try args.appendSlice(state.gpa, &.{ "--filter", try state.gpa.print("volume={s}", .{vol.Name}) });
        }
        var owners = std.mem.tokenizeScalar(u8, try docker.query(args.items), '\n');
        const own = try state.gpa.print("{s}!", .{project});
        while (owners.next()) |owner| if (detached or !eql(u8, owner, own)) return error.SharedVolume;
        return .{ .present = present };
    }

    /// Retire the project before touching data. An interruption must never
    /// let restore mint a fresh identity over partially removed storage.
    /// `resumed` is true when `bots/.deleting-NAME` already exists.
    pub fn erase(self: Storage, state: Config, docker: Docker, name: []const u8, resumed: bool) !Finish {
        const root = try state.dir.openDir(state.io, "bots", .{ .follow_symlinks = false });
        defer root.close(state.io);
        const stage = try members.stagedName(state.gpa, name);
        if (!resumed) {
            try root.renamePreserve(name, root, stage, state.io);
            try state.syncDirectory("bots");
        }
        const left = try self.removeVolumes(state, docker, name);
        var removed = false;
        if (left.names.len == 0) {
            removed = true;
            removeStage(state.gpa, state.io, root, stage) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                log.err(state.io, "could not remove {s}/bots/{s} ({s})", .{ state.path, stage, @errorName(err) });
                removed = false;
            };
        }
        switch (settle(resumed, left.refused, self.present.len, left.names.len, removed)) {
            .deleted => {
                try state.syncDirectory("bots");
                return .deleted;
            },
            .directory_remains => return .directory_remains,
            .unchanged => {
                try root.renamePreserve(stage, root, name, state.io);
                try state.syncDirectory("bots");
                return .unchanged;
            },
            .incomplete => return .{ .incomplete = left.names },
        }
    }

    /// The volumes Docker may still hold, and whether its answer to the
    /// removal that failed was a refusal.
    const Left = struct { refused: bool, names: Names };

    /// Remove each volume in turn and stop at the first failure.
    fn removeVolumes(self: Storage, state: Config, docker: Docker, name: []const u8) !Left {
        // No --force and no compose down --volumes. Let Docker refuse an
        // attached volume even if a container appeared after verification.
        for (self.present) |volume| docker.run(&.{ "volume", "rm", volume }, 60) catch |err| {
            if (err == error.Canceled) return err;
            const names = volumes.existing(docker, self.present) catch |cause| {
                if (cause == error.Canceled or cause == error.OutOfMemory) return cause;
                log.err(state.io, "could not list the volumes of {s} after a failed removal ({s})", .{ name, @errorName(cause) });
                return .{ .refused = false, .names = self.present };
            };
            // A timeout or a killed client leaves the daemon free to finish
            // the removal, and only an exit status is a refusal.
            return .{ .refused = err == error.DockerCommandFailed, .names = names };
        };
        return .{ .refused = false, .names = &.{} };
    }
};

test "an outcome restores the name only after a confirmed refusal that removed nothing on a first attempt" {
    try std.testing.expectEqual(Verdict.deleted, settle(false, true, 3, 0, true));
    try std.testing.expectEqual(Verdict.deleted, settle(true, false, 0, 0, true));
    try std.testing.expectEqual(Verdict.unchanged, settle(false, true, 3, 3, true));
    try std.testing.expectEqual(Verdict.unchanged, settle(false, true, 1, 1, true));
    try std.testing.expectEqual(Verdict.incomplete, settle(false, true, 3, 2, true));
    try std.testing.expectEqual(Verdict.incomplete, settle(true, true, 3, 3, true));
    try std.testing.expectEqual(Verdict.incomplete, settle(true, true, 2, 1, true));
    // A timeout or an unreadable listing never proves nothing was removed.
    try std.testing.expectEqual(Verdict.incomplete, settle(false, false, 3, 3, true));
    try std.testing.expectEqual(Verdict.incomplete, settle(false, false, 1, 1, true));
}

test "with every volume gone, a directory that stays is its own ending" {
    try std.testing.expectEqual(Verdict.directory_remains, settle(false, true, 3, 0, false));
    try std.testing.expectEqual(Verdict.directory_remains, settle(true, false, 0, 0, false));
    try std.testing.expectEqual(Verdict.incomplete, settle(true, true, 2, 1, false));
}

test "a directory is removable when it is the controller's or writable by it" {
    const mine: Identity = .{ .mount = 7, .owner = 1000 };
    const theirs: Identity = .{ .mount = 7, .owner = 0 };
    try checkDirectory(mine, 7, 1000, false);
    try checkDirectory(theirs, 7, 1000, true);
    try std.testing.expectError(error.Unremovable, checkDirectory(theirs, 7, 1000, false));
    try std.testing.expectError(error.ForeignMount, checkDirectory(mine, 8, 1000, true));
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
}
