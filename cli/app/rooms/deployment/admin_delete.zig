//! The owner approves one project. Its enrollment, resolved Compose mounts
//! and Docker volume labels must still agree when the controller acts.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const volumes = @import("volumes.zig");
const Selected = volumes.Selected;
const members = @import("members.zig");
const operations = @import("admin_operations.zig");
const assignments = @import("admin_assignment.zig");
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

/// Why the host's files do not grant deletion, named for what the host
/// would change.
pub const Reason = enum {
    /// `admin-delete` is not a regular file.
    no_grant,
    /// `admin-delete` records another project than `project-id`.
    grant_mismatch,
    /// `bots.override.yml` exists.
    override_file,
    /// `bots` is a link or file, not a directory.
    bots_not_directory,
    /// The member directory or its `instructions` folder holds a name or kind
    /// outside the standard set.
    foreign_entry,
    /// `bot.env` sets a work directory.
    workdir,
    /// `bot.env`, `project-id` or a required folder is missing.
    missing_file,
};

/// Whether the host granted deletion. `unreadable` means the controller could
/// not read one of the bot's files, so it cannot confirm standard storage.
pub const Grant = union(enum) { granted, not_granted: Reason, unreadable };

/// Management alone grants no deletion right. A host can opt an older
/// project in by writing its own project-id to admin-delete. A trailing
/// newline from `echo` is part of the file, never of the id. A file the host
/// leaves unreadable to the controller makes only this bot undeletable.
pub fn granted(state: Config, member: Config) !Grant {
    return check(state, member) catch |err| {
        if (err == error.AccessDenied or err == error.PermissionDenied) return .unreadable;
        return err;
    };
}

fn refuse(reason: Reason) Grant {
    return .{ .not_granted = reason };
}

fn check(state: Config, member: Config) !Grant {
    if (try kind(member, grant) != .file) return refuse(.no_grant);
    if (try kind(state, "bots") != .directory) return refuse(.bots_not_directory);
    if (try kind(state, "bots.override.yml") != null) return refuse(.override_file);
    const dir = try member.dir.openDir(member.io, ".", .{ .iterate = true });
    defer dir.close(member.io);
    var entries = dir.iterate();
    while (try entries.next(member.io)) |entry| {
        if (entry.kind == .directory and (eql(u8, entry.name, "agent-home") or eql(u8, entry.name, "instructions"))) continue;
        if (entry.kind != .file) return refuse(.foreign_entry);
        for ([_][]const u8{ grant, "project-id", operations.phase, operations.marker, assignments.recorded, "bot.env", "bot-link", "lock" }) |allowed| {
            if (eql(u8, entry.name, allowed)) break;
        } else return refuse(.foreign_entry);
    }
    for ([_][]const u8{ "agent-home", "instructions" }) |path| if (try kind(member, path) != .directory) return refuse(.missing_file);
    const instructions = try member.dir.openDir(member.io, "instructions", .{ .iterate = true, .follow_symlinks = false });
    defer instructions.close(member.io);
    var files = instructions.iterate();
    while (try files.next(member.io)) |file| {
        if (file.kind != .file or !eql(u8, file.name, "role.md")) return refuse(.foreign_entry);
    }
    const settings = try member.read("bot.env") orelse return refuse(.missing_file);
    var lines = std.mem.tokenizeAny(u8, settings, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "#") and std.mem.find(u8, trimmed, "GLOWCAP_ROOMS_BOT_WORKDIR") != null) return refuse(.workdir);
    }
    const id = try member.read("project-id") orelse return refuse(.missing_file);
    const recorded = std.mem.trim(u8, try member.read(grant) orelse return refuse(.no_grant), " \t\r\n");
    return if (eql(u8, id, recorded)) .granted else refuse(.grant_mismatch);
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
/// changed between them. A null `remedy` means the cause clears on its own,
/// so the owner sends `delete NAME` again.
pub const Words = struct {
    cause: []const u8,
    remedy: ?[]const u8 = null,

    pub fn remedyFor(self: Words, gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
        return self.remedy orelse gpa.print("Send delete {s} again.", .{name});
    }

    /// How to finish a deletion this refusal interrupted: the remedy, then `delete`.
    pub fn finishFor(self: Words, gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
        const remedy = self.remedy orelse return self.remedyFor(gpa, name);
        return gpa.print("{s} Then send delete {s} to finish it.", .{ remedy, name });
    }
};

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
        },
        error.DockerUnreadable => .{
            .cause = "I couldn't read this bot's storage from Docker.",
            .remedy = "Ask the host operator to check Docker.",
        },
    };
}

/// What a deletion leaves behind. `not_retired` means `bots/NAME` could not
/// be renamed, so nothing was removed, and only a deletion that is not resumed
/// returns it. `incomplete` lists the volumes Docker may still hold. `directory_remains` means every volume is gone and
/// `bots/.deleting-NAME` could not be removed.
pub const Finish = union(enum) { deleted, not_retired, incomplete: Names, directory_remains };

const Verdict = enum { deleted, incomplete, directory_remains };

/// Decide the outcome. The directory is removed only once no volume is left,
/// and a volume left is incomplete whatever Docker's exit status said.
fn settle(remaining: usize, directory_removed: bool) Verdict {
    if (remaining != 0) return .incomplete;
    return if (directory_removed) .deleted else .directory_remains;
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

/// Whether `volume` is exactly one of the private volumes of a project of
/// `nick`: the project prefix, the nickname, a hyphen, a 32 digit id, an
/// underscore and a key of `volumes.member`.
fn isProjectVolume(nick: []const u8, volume: []const u8) bool {
    var rest = volume;
    for ([_][]const u8{ members.project_prefix, nick, "-" }) |part| {
        if (!std.mem.startsWith(u8, rest, part)) return false;
        rest = rest[part.len..];
    }
    if (rest.len < 33 or !members.isHex(rest[0..32]) or rest[32] != '_') return false;
    for (volumes.member) |slot| if (eql(u8, rest[33..], slot.key)) return true;
    return false;
}

/// What `verifyRemaining` found: volumes to verify and remove, or volumes
/// Docker holds that a retired directory without a `project-id` cannot name.
pub const Remaining = union(enum) { storage: Storage, unrecorded: Names };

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
    /// Compose and the contents of its files take no part. Its mounts and
    /// owners do, because the host can change the directory between attempts
    /// and removal empties it. An empty `project` means the directory holds no
    /// `project-id`, so Docker is read for volumes named for `name`'s projects
    /// and any it holds are `unrecorded`, left for the host.
    pub fn verifyRemaining(state: Config, docker: Docker, retired: Config, name: []const u8, project: []const u8) VerifyError!Remaining {
        try privateTree(state, retired);
        if (project.len == 0) {
            const held = unrecordedVolumes(state, docker, name) catch |err| return dockerFailure(state.io, err);
            if (held.len != 0) return .{ .unrecorded = held };
            return .{ .storage = .{ .present = &.{} } };
        }
        var names: [volumes.member.len][]const u8 = undefined;
        for (volumes.member, &names) |slot, *slot_name| slot_name.* = expectedName(state.gpa, project, slot.key) catch |err| return dockerFailure(state.io, err);
        return .{ .storage = checkVolumes(state, docker, project, &names, true) catch |err| return dockerFailure(state.io, err) };
    }

    /// The private volumes Docker holds for a project of `nick`. Docker's name
    /// filter matches substrings, so each listed name is matched in full.
    fn unrecordedVolumes(state: Config, docker: Docker, nick: []const u8) !Names {
        const filter = try state.gpa.print("name={s}{s}-", .{ members.project_prefix, nick });
        const listed = try docker.query(&.{ "volume", "ls", "--quiet", "--filter", filter });
        var held: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, listed, '\n');
        while (lines.next()) |line| if (isProjectVolume(nick, line)) try held.append(state.gpa, line);
        return held.items;
    }

    fn modelNames(state: Config, docker: Docker, member: Config, project: []const u8) ![volumes.member.len][]const u8 {
        const compose = try members.composeFor(state, member, docker, project);
        const model = try Selected.loadArgs(docker, try compose.args(&.{ "config", "--format", "json" }));
        defer model.deinit();
        try model.onlyVolumes(&volumes.member);
        var names: [volumes.member.len][]const u8 = undefined;
        for (volumes.member, &names) |slot, *name| {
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
            const slot = for (volumes.member, names) |candidate, name| {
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
    /// `resumed` is true when `bots/.deleting-NAME` already exists. Every
    /// attempt syncs `bots` before removing a volume, so a rename an earlier
    /// attempt could not sync is durable first.
    pub fn erase(self: Storage, state: Config, docker: Docker, name: []const u8, resumed: bool) !Finish {
        const root = try state.dir.openDir(state.io, "bots", .{ .follow_symlinks = false });
        defer root.close(state.io);
        const stage = try members.stagedName(state.gpa, name);
        if (!resumed) root.renamePreserve(name, root, stage, state.io) catch |err| return notRetired(state, name, err);
        try state.syncDirectory("bots");
        const left = try self.removeVolumes(state, docker, name);
        var removed = false;
        if (left.len == 0) {
            removed = true;
            removeStage(state.gpa, state.io, root, stage) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                log.err(state.io, "could not remove {s}/bots/{s} ({s})", .{ state.path, stage, @errorName(err) });
                removed = false;
            };
        }
        switch (settle(left.len, removed)) {
            .deleted => {
                state.syncDirectory("bots") catch |err| {
                    if (err == error.Canceled) return err;
                    // tolerant: everything is already deleted. After a crash the emptied retired folder can reappear, list shows the deletion incomplete, and delete NAME finishes it.
                };
                return .deleted;
            },
            .directory_remains => return .directory_remains,
            .incomplete => return .{ .incomplete = left },
        }
    }

    /// The rename never happened, so nothing was removed.
    fn notRetired(state: Config, name: []const u8, err: anyerror) !Finish {
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        log.err(state.io, "could not retire bots/{s} ({s})", .{ name, @errorName(err) });
        return .not_retired;
    }

    /// Remove each volume in turn and stop at the first failure. The rename
    /// to the retired directory is the commit point, so a failure never
    /// returns the name: Docker's exit status cannot say the daemon removed
    /// nothing. Return the volumes Docker may still hold.
    fn removeVolumes(self: Storage, state: Config, docker: Docker, name: []const u8) !Names {
        // No --force and no compose down --volumes. Let Docker refuse an
        // attached volume even if a container appeared after verification.
        for (self.present) |volume| docker.run(&.{ "volume", "rm", volume }, 60) catch |err| {
            if (err == error.Canceled) return err;
            log.err(state.io, "docker volume rm {s} for {s} failed ({s})", .{ volume, name, @errorName(err) });
            return volumes.existing(docker, self.present) catch |cause| {
                if (cause == error.Canceled or cause == error.OutOfMemory) return cause;
                log.err(state.io, "could not list the volumes of {s} after a failed removal ({s})", .{ name, @errorName(cause) });
                return self.present;
            };
        };
        return &.{};
    }
};

test "an outcome is deleted only when no volume is left and the directory is gone" {
    try std.testing.expectEqual(Verdict.deleted, settle(0, true));
    try std.testing.expectEqual(Verdict.directory_remains, settle(0, false));
    try std.testing.expectEqual(Verdict.incomplete, settle(1, true));
    try std.testing.expectEqual(Verdict.incomplete, settle(3, true));
    try std.testing.expectEqual(Verdict.incomplete, settle(2, false));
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

test "a volume belongs to a project of exactly this nickname" {
    const id = "0123456789abcdef0123456789abcdef";
    const t = std.testing;
    try t.expect(isProjectVolume("iris", "glowcap-member-iris-" ++ id ++ "_bot-state"));
    try t.expect(isProjectVolume("iris", "glowcap-member-iris-" ++ id ++ "_session-state"));
    try t.expect(!isProjectVolume("iris", "glowcap-member-iris-2-" ++ id ++ "_bot-state"));
    try t.expect(isProjectVolume("iris-2", "glowcap-member-iris-2-" ++ id ++ "_bot-home"));
    try t.expect(!isProjectVolume("iris-2", "glowcap-member-iris-" ++ id ++ "_bot-home"));
    try t.expect(!isProjectVolume("iris", "glowcap-member-iris-0123456789abcdef0123456789abcdeg_bot-state"));
    try t.expect(!isProjectVolume("iris", "glowcap-member-iris-" ++ id ++ "_cache"));
    try t.expect(!isProjectVolume("iris", "glowcap-member-iris-" ++ id));
    try t.expect(!isProjectVolume("iris", "other-glowcap-member-iris-" ++ id ++ "_bot-state"));
}

const Fixture = struct {
    state: Config,
    member: Config,

    fn grant(self: Fixture) !Grant {
        return granted(self.state, self.member);
    }

    fn expect(self: Fixture, reason: Reason) !void {
        try std.testing.expectEqual(Grant{ .not_granted = reason }, try self.grant());
    }
};

test "a refused grant names the check that refused it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const id = "0123456789abcdef0123456789abcdef";
    try tmp.dir.createDirPath(io, "bots/iris/agent-home");
    try tmp.dir.createDirPath(io, "bots/iris/instructions");
    try tmp.dir.writeFile(io, .{ .sub_path = "bots/iris/project-id", .data = id });
    try tmp.dir.writeFile(io, .{ .sub_path = "bots/iris/bot.env", .data = "A=b\n" });
    const member = try tmp.dir.openDir(io, "bots/iris", .{ .iterate = true });
    defer member.close(io);
    const gpa = arena.allocator();
    const fixture: Fixture = .{
        .state = .{ .io = io, .gpa = gpa, .dir = tmp.dir, .path = "state", .templates = "" },
        .member = .{ .io = io, .gpa = gpa, .dir = member, .path = "state/bots/iris", .templates = "" },
    };
    try fixture.expect(.no_grant);
    try member.writeFile(io, .{ .sub_path = "admin-delete", .data = "ffffffffffffffffffffffffffffffff" });
    try fixture.expect(.grant_mismatch);
    try member.writeFile(io, .{ .sub_path = "admin-delete", .data = id });
    try member.writeFile(io, .{ .sub_path = "bot.env", .data = "GLOWCAP_ROOMS_BOT_WORKDIR=/x\n" });
    try fixture.expect(.workdir);
    try member.writeFile(io, .{ .sub_path = "bot.env", .data = "A=b\n" });
    try member.writeFile(io, .{ .sub_path = "notes", .data = "x" });
    try fixture.expect(.foreign_entry);
    try member.deleteFile(io, "notes");
    try member.deleteFile(io, "bot.env");
    try fixture.expect(.missing_file);
    try member.writeFile(io, .{ .sub_path = "bot.env", .data = "A=b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bots.override.yml", .data = "" });
    try fixture.expect(.override_file);
    try tmp.dir.deleteFile(io, "bots.override.yml");
    try tmp.dir.rename("bots", tmp.dir, "real-bots", io);
    try tmp.dir.symLink(io, "real-bots", "bots", .{ .is_directory = true });
    try fixture.expect(.bots_not_directory);
    try tmp.dir.deleteFile(io, "bots");
    try tmp.dir.rename("real-bots", tmp.dir, "bots", io);
    try std.testing.expectEqual(Grant.granted, try fixture.grant());
}
