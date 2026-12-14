//! The owner approves one project. Its enrollment, resolved Compose mounts
//! and Docker volume labels must still agree when the controller acts.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const Selected = @import("volumes.zig").Selected;
const members = @import("members.zig");
const eql = std.mem.eql;
const log = @import("../../../operability/log.zig");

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
/// project in by copying its own project-id to admin-delete.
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
    return eql(u8, id, try member.read(grant) orelse return false);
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

pub const Storage = struct {
    names: [slots.len][]const u8,

    /// Require all three private local volumes. Resolve the model before
    /// stopping a working bot and refuse any foreign container reference.
    pub fn verify(state: Config, docker: Docker, member: Config, project: []const u8, detached: bool) !Storage {
        try privateTree(state, member);
        const compose = try members.composeFor(state, member, docker, project);
        const model = try Selected.loadArgs(docker, try compose.args(&.{ "config", "--format", "json" }));
        defer model.deinit();
        var storage: Storage = undefined;
        for (slots, &storage.names) |slot, *name| {
            const resolved = try model.mountName(slot.service, slot.target, true);
            const expected = try state.gpa.print("{s}_{s}", .{ project, slot.key });
            if (!eql(u8, resolved, expected)) return error.ForeignVolume;
            name.* = resolved;
        }
        const inspect = try std.mem.concat(state.gpa, []const u8, &.{ &.{ "volume", "inspect" }, &storage.names });
        const data = try docker.privateQuery(inspect);
        const volumes = try std.json.parseFromSliceLeaky([]const Volume, state.gpa, data, .{ .ignore_unknown_fields = true });
        if (volumes.len != slots.len) return error.MissingDeploymentVolume;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(state.gpa, &.{ "ps", "--all", "--format", "{{.Label \"com.docker.compose.project\"}}!" });
        for (volumes, slots, storage.names) |vol, slot, name| {
            if (!eql(u8, vol.Name, name) or !eql(u8, vol.Driver, "local") or
                !eql(u8, vol.Labels.@"com.docker.compose.project", project) or
                !eql(u8, vol.Labels.@"com.docker.compose.volume", slot.key)) return error.ForeignVolume;
            if (vol.Options) |options| if (options.map.count() != 0) return error.ForeignVolume;
            try args.appendSlice(state.gpa, &.{ "--filter", try state.gpa.print("volume={s}", .{name}) });
        }
        var owners = std.mem.tokenizeScalar(u8, try docker.query(args.items), '\n');
        const own = try state.gpa.print("{s}!", .{project});
        while (owners.next()) |owner| if (detached or !eql(u8, owner, own)) return error.SharedVolume;
        return storage;
    }

    /// Retire the project before touching data. An interruption must never
    /// let restore mint a fresh identity over partially removed storage.
    pub fn erase(self: Storage, state: Config, docker: Docker, name: []const u8, project: []const u8) !void {
        const root = try state.dir.openDir(state.io, "bots", .{ .follow_symlinks = false });
        defer root.close(state.io);
        const stage = try state.gpa.print(".deleting-{s}", .{name});
        try root.renamePreserve(name, root, stage, state.io);
        errdefer log.err(state.io, "check bots/{s} and the volumes of {s} before finishing deletion on the host", .{ stage, project });
        try state.syncDirectory("bots");
        // No --force and no compose down --volumes. Let Docker refuse an
        // attached volume even if a container appeared after verification.
        for (self.names) |volume| try docker.run(&.{ "volume", "rm", volume }, 60);
        try root.deleteTree(state.io, stage);
        try state.syncDirectory("bots");
    }
};
