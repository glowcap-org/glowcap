//! One read of Docker for every removed key in a survey. Names can block a
//! claim of absence. Only the separate, verified storage plan can delete.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const members = @import("members.zig");
const deletion = @import("deletion.zig");
const eql = std.mem.eql;

const Container = [4][]const u8;
pub const Services = struct { bot: ?[]const u8 = null, session: ?[]const u8 = null };
pub const Member = struct {
    retired: bool,
    project: []const u8,
    services: Services,
    volumes: usize,
};

pub const Inventory = struct {
    containers: []const Container,
    volumes: []const u8,

    pub fn read(docker: Docker) !Inventory {
        const format = "[{{json .ID}},{{json (.Label \"com.docker.compose.project\")}},{{json (.Label \"com.docker.compose.project.working_dir\")}},{{json (.Label \"com.docker.compose.service\")}}]";
        const ps = try docker.query(&.{ "ps", "--all", "--no-trunc", "--format", format });
        var rows: std.ArrayList(Container) = .empty;
        var lines = std.mem.tokenizeScalar(u8, ps, '\n');
        while (lines.next()) |line| try rows.append(docker.gpa, try std.json.parseFromSliceLeaky(Container, docker.gpa, line, .{}));
        return .{ .containers = rows.items, .volumes = try docker.query(&.{ "volume", "ls", "--quiet", "--filter", "name=" ++ members.project_prefix }) };
    }

    pub fn find(self: Inventory, state: Config, name: []const u8) !?Member {
        if (!members.validName(name) or eql(u8, name, "bot-admin")) return error.InvalidBotName;
        if (try deletion.kind(state, "bots")) |kind| if (kind != .directory) return error.LinkedMemberDirectory;
        const active = try members.occupied(state, name);
        const retired = try members.deleting(state, name);
        if (active and retired) return error.DuplicateMember;
        const stage = try members.stagedName(state.gpa, name);
        const key = if (retired) stage else name;
        const project = if (active or retired) blk: {
            const member = try members.child(state, key);
            defer member.dir.close(state.io);
            if (try deletion.kind(member, "admin-inbox") != null) return error.ReservedAdminInbox;
            const kind = try deletion.kind(member, "project-id");
            if (retired and kind == null) break :blk "";
            if (kind != .file) return error.InvalidBotProject;
            break :blk try members.projectIn(state, key, name);
        } else "";
        var count: usize = 0;
        var volumes = std.mem.tokenizeScalar(u8, self.volumes, '\n');
        while (volumes.next()) |v| {
            if (!deletion.isProjectVolume(name, v)) continue;
            if (project.len == 0 or !std.mem.startsWith(u8, v, project)) return error.OrphanVolumes;
            count += 1;
        }
        const path = try std.Io.Dir.path.join(state.gpa, &.{ "bots", name });
        const active_dir = try std.Io.Dir.path.join(state.gpa, &.{ state.path, path });
        const staged_dir = try std.Io.Dir.path.join(state.gpa, &.{ state.path, "bots", stage });
        const prefix = try state.gpa.print("{s}{s}-", .{ members.project_prefix, name });
        var services: Services = .{};
        for (self.containers) |row| {
            const id, const owner, const directory, const service = row;
            const named = owner.len == prefix.len + 32 and std.mem.startsWith(u8, owner, prefix) and members.isHex(owner[prefix.len..]);
            if (!named and !eql(u8, directory, active_dir) and !eql(u8, directory, staged_dir)) continue;
            if (!active or !eql(u8, directory, active_dir) or !eql(u8, owner, project)) return error.ForeignContainer;
            const slot = if (eql(u8, service, "bot")) &services.bot else if (eql(u8, service, "member-session")) &services.session else return error.ForeignContainer;
            if (slot.* != null or id.len != 64 or !members.isHex(id)) return error.ForeignContainer;
            slot.* = id;
        }
        if (!active and !retired) return null;
        return .{ .retired = retired, .project = project, .services = services, .volumes = count };
    }
};

const Remaining = struct { state: enum { active, staged, blocked }, reason: []const u8 };
pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.DuplicateMember => "Both active and retired folders exist. Inspect both before finishing removal.",
        error.OrphanVolumes => "Docker has volumes for this bot key without a matching project ID. Check whether another deployment uses the same key.",
        error.ForeignContainer => "A container shares this bot key or directory but has unexpected Compose labels. Check for another deployment before proceeding.",
        error.InvalidBotProject => "No valid project-id. Move any unregistered files out of the bot directory or restore its project record.",
        else => "Inspect the bot directory and its ownership on the host.",
    };
}

pub fn survey(state: Config, docker: Docker, keys: []const []const u8) !void {
    const inventory = try Inventory.read(docker);
    var result: std.json.ArrayHashMap(?Remaining) = .{};
    for (keys) |key| {
        const found = inventory.find(state, key) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {
                try result.map.put(state.gpa, key, .{ .state = .blocked, .reason = reason(err) });
                continue;
            },
        };
        const status: ?Remaining = if (found) |item| if (item.retired) .{ .state = .staged, .reason = "Removal is incomplete" } else .{ .state = .active, .reason = "The bot still has local data" } else null;
        try result.map.put(state.gpa, key, status);
    }
    try @import("../../../argv.zig").writeStdout(state.io, try std.json.Stringify.valueAlloc(state.gpa, result, .{}));
}
