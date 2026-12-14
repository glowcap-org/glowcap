//! The owner approves one project. Its enrollment, resolved Compose mounts
//! and Docker volume labels must still agree when the controller acts.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const Selected = @import("volumes.zig").Selected;
const members = @import("members.zig");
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

// A directory bind mount can share its parent's device on Linux. Check
// the mount ID before descending, even inside the agent's writable home.
fn mountId(dir: std.Io.Dir, path: [:0]const u8) !u64 {
    switch (@import("builtin").target.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var stat: linux.Statx = undefined;
            if (linux.statx(dir.handle, path, linux.AT.SYMLINK_NOFOLLOW, .{ .MNT_ID = true }, &stat) != 0 or !stat.mask.MNT_ID) return error.UnverifiedMount;
            return stat.mnt_id;
        },
        .macos => {
            var stat: std.c.Stat = undefined;
            if (std.c.fstatat(dir.handle, path, &stat, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.UnverifiedMount;
            return @as(u32, @bitCast(stat.dev));
        },
        else => return error.UnverifiedMount,
    }
}

fn privateTree(state: Config, member: Config) !void {
    const expected = try mountId(state.dir, ".");
    if (try mountId(state.dir, "bots") != expected or try mountId(member.dir, ".") != expected) return error.ForeignMount;
    const dir = try member.dir.openDir(member.io, ".", .{ .iterate = true });
    defer dir.close(member.io);
    var walker = try dir.walkSelectively(state.gpa);
    defer walker.deinit();
    defer while (walker.stack.items.len > 0) walker.leave(state.io);
    while (try walker.next(state.io)) |entry| {
        if (entry.kind == .unknown) return error.UnverifiedMount;
        if (entry.kind != .directory) continue;
        if (try mountId(entry.dir, entry.basename) != expected) return error.ForeignMount;
        try walker.enter(state.io, entry);
    }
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

/// The expected volumes that Docker holds now, in the order given. The name
/// filter matches substrings, so each line is compared exactly.
fn existing(docker: Docker, names: Names) !Names {
    if (names.len == 0) return names;
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(docker.gpa, &.{ "volume", "ls", "--quiet" });
    for (names) |name| try args.appendSlice(docker.gpa, &.{ "--filter", try docker.gpa.print("name={s}", .{name}) });
    const listed = try docker.query(args.items);
    var found: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        var lines = std.mem.tokenizeScalar(u8, listed, '\n');
        while (lines.next()) |line| if (eql(u8, line, name)) {
            try found.append(docker.gpa, name);
            break;
        };
    }
    return found.items;
}

/// One sentence for the owner naming why verification refused. Each cause
/// owns its own words so the host operator knows which check to repeat.
pub fn refusal(err: anyerror) []const u8 {
    return switch (err) {
        error.ForeignMount, error.UnverifiedMount => "A folder in this bot's files is a separate mount, so I can't confirm the files belong only to it.",
        error.MissingDeploymentMount, error.MissingDeploymentVolume, error.AmbiguousDeploymentMount, error.UnsupportedDeploymentMount, error.ExternalDeploymentVolume, error.AmbiguousDeploymentVolume, error.InvalidDeploymentVolume, error.UnexpectedVolumeName => "Compose does not map this bot's state to three private volumes named for its project.",
        error.ForeignVolume => "A Docker volume with one of this bot's names has other labels, another driver or custom options.",
        error.SharedVolume => "A container still uses one of this bot's volumes.",
        error.VolumeVanished => "A volume changed while I was checking it.",
        else => "I couldn't read this bot's Compose configuration or its volumes from Docker.",
    };
}

/// What a deletion leaves behind. `unchanged` means the name is back and
/// nothing was removed. `incomplete` lists the volumes Docker still holds.
pub const Finish = union(enum) { deleted, unchanged, incomplete: Names };

const Verdict = enum { deleted, unchanged, incomplete };

/// Decide the outcome from the volumes verified before removal and those
/// still present after a refusal. Only a first attempt that removed nothing
/// can restore the name. A resumed deletion has already retired the bot.
fn settle(resumed: bool, present: usize, remaining: usize) Verdict {
    if (remaining == 0) return .deleted;
    return if (!resumed and remaining == present) .unchanged else .incomplete;
}

pub const Storage = struct {
    /// The expected volumes that exist and passed verification. A bot whose
    /// creation failed can hold fewer than three, or none.
    present: Names,

    /// Resolve the three expected volume names, then verify each one that
    /// exists. A volume that does not exist is already gone. Resolve the
    /// model before stopping a working bot and refuse any foreign container.
    pub fn verify(state: Config, docker: Docker, member: Config, project: []const u8, detached: bool) !Storage {
        try privateTree(state, member);
        const compose = try members.composeFor(state, member, docker, project);
        const model = try Selected.loadArgs(docker, try compose.args(&.{ "config", "--format", "json" }));
        defer model.deinit();
        var names: [slots.len][]const u8 = undefined;
        for (slots, &names) |slot, *name| {
            const resolved = try model.mountName(slot.service, slot.target, true);
            const expected = try state.gpa.print("{s}_{s}", .{ project, slot.key });
            if (!eql(u8, resolved, expected)) return error.UnexpectedVolumeName;
            name.* = resolved;
        }
        const present = try existing(docker, &names);
        if (present.len == 0) return .{ .present = present };
        const inspect = try std.mem.concat(state.gpa, []const u8, &.{ &.{ "volume", "inspect" }, present });
        const data = try docker.privateQuery(inspect);
        const volumes = try std.json.parseFromSliceLeaky([]const Volume, state.gpa, data, .{ .ignore_unknown_fields = true });
        if (volumes.len != present.len) return error.VolumeVanished;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(state.gpa, &.{ "ps", "--all", "--format", "{{.Label \"com.docker.compose.project\"}}!" });
        for (volumes) |vol| {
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
        // No --force and no compose down --volumes. Let Docker refuse an
        // attached volume even if a container appeared after verification.
        for (self.present) |volume| docker.run(&.{ "volume", "rm", volume }, 60) catch |err| {
            if (err == error.Canceled) return err;
            const left = try existing(docker, self.present);
            switch (settle(resumed, self.present.len, left.len)) {
                .deleted => break,
                .unchanged => {
                    try root.renamePreserve(stage, root, name, state.io);
                    try state.syncDirectory("bots");
                    return .unchanged;
                },
                .incomplete => return .{ .incomplete = left },
            }
        };
        try root.deleteTree(state.io, stage);
        try state.syncDirectory("bots");
        return .deleted;
    }
};

test "a refused removal restores the name only when it removed nothing and no earlier attempt did" {
    try std.testing.expectEqual(Verdict.deleted, settle(false, 3, 0));
    try std.testing.expectEqual(Verdict.deleted, settle(true, 0, 0));
    try std.testing.expectEqual(Verdict.unchanged, settle(false, 3, 3));
    try std.testing.expectEqual(Verdict.unchanged, settle(false, 1, 1));
    try std.testing.expectEqual(Verdict.incomplete, settle(false, 3, 2));
    try std.testing.expectEqual(Verdict.incomplete, settle(true, 3, 3));
    try std.testing.expectEqual(Verdict.incomplete, settle(true, 2, 1));
}
