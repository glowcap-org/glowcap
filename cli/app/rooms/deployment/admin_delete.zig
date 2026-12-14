//! The owner approves one project. Its enrollment, resolved Compose mounts
//! and Docker volume labels must still agree when the controller acts. It also
//! owns whether the host granted deletion for a bot and its standard file layout,
//! the words for each refusal, and the removal itself: the rename that retires
//! the directory, then its volumes, then the directory.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const volumes = @import("volumes.zig");
const Selected = volumes.Selected;
const members = @import("members.zig");
const operations = @import("admin_operations.zig");
const assignments = @import("admin_assignment.zig");
const log = @import("../../../operability/log.zig");
const tree = @import("admin_tree.zig");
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
    no_grant,
    grant_mismatch,
    override_file,
    bots_not_directory,
    foreign_entry,
    workdir,
    missing_file,

    /// What the host log says refused, in the names the host operator edits.
    pub fn found(self: Reason) []const u8 {
        return switch (self) {
            .no_grant => "admin-delete is missing or is not a file",
            .grant_mismatch => "admin-delete does not hold the id in project-id",
            .override_file => "bots.override.yml exists",
            .bots_not_directory => "bots is a link or a file and not a directory",
            .foreign_entry => "the member directory or its instructions folder holds an entry outside the standard set",
            .workdir => "bot.env sets GLOWCAP_ROOMS_BOT_WORKDIR",
            .missing_file => "bot.env or project-id is missing, or agent-home or instructions is not a directory",
        };
    }
};

/// What permanent deletion requires of a bot, in the owner's words.
pub const requires = "a host grant and standard private storage";

/// Whether the host granted deletion. `unreadable` means the controller could
/// not read one of the bot's files, so it cannot confirm standard storage.
pub const Grant = union(enum) { granted, not_granted: Withheld, unreadable };

/// The check that refused, and the path under the member directory of an
/// entry outside the standard set.
pub const Withheld = struct { reason: Reason, entry: []const u8 = "" };

/// Management alone grants no deletion right. A host can opt an older
/// project in by writing its own project-id to admin-delete. A trailing
/// newline from `echo` is part of the file, never of the id. A file the host
/// leaves unreadable to the controller, or one past the read limit, makes
/// only this bot undeletable. So does any other failure to read its files,
/// which the host log names, because every request reads this grant.
pub fn granted(state: Config, member: Config) error{ Canceled, OutOfMemory }!Grant {
    return check(state, member) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |fatal| fatal,
        error.AccessDenied, error.PermissionDenied, error.StreamTooLong => .unreadable,
        else => |unread| {
            log.err(state.io, "cannot read {s} for its deletion grant ({s})", .{ member.path, @errorName(unread) });
            return .unreadable;
        },
    };
}

/// The host log's line when a deletion meets files the controller cannot read.
pub fn logUnreadable(state: Config, name: []const u8) void {
    log.err(state.io, "refused to delete {s}: the controller cannot read one of its files under {s}/bots, or one is over the read limit", .{ name, state.path });
}

const Dir = std.Io.Dir;

pub const Fatal = tree.Fatal;

fn refuse(reason: Reason) Grant {
    return .{ .not_granted = .{ .reason = reason } };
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
        const outside: Grant = .{ .not_granted = .{ .reason = .foreign_entry, .entry = try member.gpa.dupe(u8, entry.name) } };
        if (entry.kind != .file) return outside;
        for ([_][]const u8{ grant, "project-id", operations.phase, operations.marker, assignments.recorded, "bot.env", "bot-link", "lock" }) |allowed| {
            if (eql(u8, entry.name, allowed)) break;
        } else return outside;
    }
    for ([_][]const u8{ "agent-home", "instructions" }) |path| if (try kind(member, path) != .directory) return refuse(.missing_file);
    const instructions = try member.dir.openDir(member.io, "instructions", .{ .iterate = true, .follow_symlinks = false });
    defer instructions.close(member.io);
    var files = instructions.iterate();
    while (try files.next(member.io)) |file| {
        if (file.kind != .file or !eql(u8, file.name, "role.md")) return .{ .not_granted = .{ .reason = .foreign_entry, .entry = try member.gpa.print("instructions/{s}", .{file.name}) } };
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

const Volume = struct {
    Name: []const u8,
    Driver: []const u8,
    Options: ?std.json.ArrayHashMap([]const u8) = null,
    /// Docker reports no labels, or an empty set, for a volume Compose did not create.
    Labels: ?struct {
        @"com.docker.compose.project": ?[]const u8 = null,
        @"com.docker.compose.volume": ?[]const u8 = null,
    } = null,

    /// A local volume that Compose created for `key` in `project`, with no options.
    fn belongsTo(self: Volume, project: []const u8, key: []const u8) bool {
        const labels = self.Labels orelse return false;
        if (self.Options) |options| if (options.map.count() != 0) return false;
        return eql(u8, self.Driver, "local") and
            eql(u8, labels.@"com.docker.compose.project" orelse return false, project) and
            eql(u8, labels.@"com.docker.compose.volume" orelse return false, key);
    }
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

pub const VerifyError = tree.TreeError || VolumeError;

/// Every cause the owner reads words for.
pub const Refusal = tree.TreeRefusal || VolumeRefusal;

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
        error.ForeignMount => .{
            .cause = "A folder in this bot's files is a separate mount, so I can't confirm the files belong only to it.",
            .remedy = "Ask the host operator to check the bot's folder.",
        },
        error.UnverifiedMount => .{
            .cause = "I couldn't check which mount every folder in this bot's files is on, so I can't confirm the files belong only to it.",
            .remedy = "Ask the host operator to check the controller's log.",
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
        if (!try tree.usable(entry.dir, io, entry.basename)) {
            try entry.dir.setFilePermissions(io, entry.basename, .fromMode(0o700), .{ .follow_symlinks = false });
        }
        try walker.enter(io, entry);
    }
}

/// Remove `root/stage`. Its `project-id` is the record that resumes a
/// deletion, so it goes after everything else and before the directory.
/// A stage that is already gone is removed.
fn removeStage(gpa: std.mem.Allocator, io: std.Io, root: Dir, stage: []const u8) !void {
    {
        const writable = tree.usable(root, io, stage) catch |err| switch (err) {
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
        try tree.privateTree(state, member);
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
        try tree.privateTree(state, retired);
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
            if (!eql(u8, resolved, try expectedName(state.gpa, project, slot.key))) {
                log.err(state.io, "{s} mounts the volume {s} at {s}, which is not the project's own", .{ slot.service, resolved, slot.target });
                return error.UnexpectedVolumeName;
            }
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
        const data = docker.privateQuery(inspect) catch |err| {
            // Docker fails the whole inspect when one of the named volumes is gone.
            if (err == error.DockerCommandFailed and (try volumes.existing(docker, present)).len != present.len) return error.VolumeVanished;
            return err;
        };
        const found = try std.json.parseFromSliceLeaky([]const Volume, state.gpa, data, .{ .ignore_unknown_fields = true });
        if (found.len != present.len) return error.VolumeVanished;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(state.gpa, &.{ "ps", "--all", "--format", "{{.Label \"com.docker.compose.project\"}}!" });
        for (found) |vol| {
            const slot = for (volumes.member, names) |candidate, name| {
                if (eql(u8, vol.Name, name)) break candidate;
            } else return foreign(state, vol.Name);
            if (!vol.belongsTo(project, slot.key)) return foreign(state, vol.Name);
            try args.appendSlice(state.gpa, &.{ "--filter", try state.gpa.print("volume={s}", .{vol.Name}) });
        }
        var owners = std.mem.tokenizeScalar(u8, try docker.query(args.items), '\n');
        const own = try state.gpa.print("{s}!", .{project});
        while (owners.next()) |owner| if (detached or !eql(u8, owner, own)) {
            log.err(state.io, "a container of the Compose project \"{s}\" uses a volume of {s}", .{ std.mem.trimEnd(u8, owner, "!"), project });
            return error.SharedVolume;
        };
        return .{ .present = present };
    }

    fn foreign(state: Config, volume: []const u8) error{ForeignVolume} {
        log.err(state.io, "the volume {s} lacks this project's Compose labels, the local driver or plain options", .{volume});
        return error.ForeignVolume;
    }

    /// Retire the project before touching data. An interruption must never
    /// let restore mint a fresh identity over partially removed storage.
    /// `resumed` is true when `bots/.deleting-NAME` already exists. Every
    /// attempt syncs `bots` before removing a volume, so a rename an earlier
    /// attempt could not sync is durable first.
    pub fn remove(self: Storage, state: Config, docker: Docker, name: []const u8, resumed: bool) !Finish {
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

test "a volume without this project's Compose labels, driver and plain options is foreign" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const listed = try std.json.parseFromSliceLeaky([]const Volume, arena.allocator(),
        \\[{"Name":"p_home","Driver":"local","Options":null,"Labels":{"com.docker.compose.project":"p","com.docker.compose.volume":"home","com.docker.compose.version":"5"}},
        \\{"Name":"p_home","Driver":"local","Options":{},"Labels":{"com.docker.compose.project":"p","com.docker.compose.volume":"home"}},
        \\{"Name":"p_home","Driver":"local","Options":null,"Labels":null},
        \\{"Name":"p_home","Driver":"local","Options":{},"Labels":{}},
        \\{"Name":"p_home","Driver":"local","Options":{"type":"nfs"},"Labels":{"com.docker.compose.project":"p","com.docker.compose.volume":"home"}},
        \\{"Name":"p_home","Driver":"nfs","Options":null,"Labels":{"com.docker.compose.project":"p","com.docker.compose.volume":"home"}}]
    , .{ .ignore_unknown_fields = true });
    for (listed, [_]bool{ true, true, false, false, false, false }) |volume, expected| {
        try std.testing.expectEqual(expected, volume.belongsTo("p", "home"));
    }
    try std.testing.expect(!listed[0].belongsTo("p", "state") and !listed[0].belongsTo("q", "home"));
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
        try self.expectEntry(reason, "");
    }

    fn expectEntry(self: Fixture, reason: Reason, entry: []const u8) !void {
        const withheld = (try self.grant()).not_granted;
        try std.testing.expectEqual(reason, withheld.reason);
        try std.testing.expectEqualStrings(entry, withheld.entry);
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
    try fixture.expectEntry(.foreign_entry, "notes");
    try member.deleteFile(io, "notes");
    try member.writeFile(io, .{ .sub_path = "instructions/draft.md", .data = "x" });
    try fixture.expectEntry(.foreign_entry, "instructions/draft.md");
    try member.deleteFile(io, "instructions/draft.md");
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
    const oversized = try gpa.alloc(u8, 1024 * 1024 + 1);
    @memset(oversized, 'a');
    try member.writeFile(io, .{ .sub_path = "bot.env", .data = oversized });
    try std.testing.expectEqual(Grant.unreadable, try fixture.grant());
}

test "a foreign mount and an unverified mount answer different causes" {
    const foreign = refusal(error.ForeignMount);
    const unverified = refusal(error.UnverifiedMount);
    try std.testing.expect(!eql(u8, foreign.cause, unverified.cause));
    try std.testing.expect(!eql(u8, foreign.remedy.?, unverified.remedy.?));
}
