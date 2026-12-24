//! Docker creates missing directories for nested binds as root, even under
//! an unprivileged bot's home. Prepare the parents as the deployment user.
//! Leave the leaf to Docker. It may be a file or an empty directory.
const std = @import("std");
const Config = @import("config.zig").Config;
const Selected = @import("volumes.zig").Selected;
const tree = @import("private_tree.zig");
const Dir = std.Io.Dir;
const eql = std.mem.eql;

pub fn prepare(member: Config, selected: Selected) !void {
    const bot = selected.parsed.value.services.map.get("bot") orelse return error.MissingDeploymentMount;
    const home = "/home/node";
    const source = for (bot.volumes) |mount| {
        if (eql(u8, mount.target, home) and eql(u8, mount.type, "bind")) break mount.source orelse return;
    } else return;
    // An operator may replace the entire home. Never prepare an external one.
    if (!eql(u8, source, try Dir.path.join(member.gpa, &.{ member.path, "agent-home" }))) return;
    mounts: for (bot.volumes) |mount| {
        if (!eql(u8, mount.type, "bind") or !std.mem.startsWith(u8, mount.target, home ++ "/")) continue;
        const parent = Dir.path.dirname(mount.target) orelse continue;
        if (parent.len <= home.len) continue;
        // A closer mount owns this subtree. Don't populate the hidden home.
        for (bot.volumes) |other| {
            const path = other.target;
            if (path.len <= home.len or !std.mem.startsWith(u8, parent, path)) continue;
            if (parent.len == path.len or parent[path.len] == '/') continue :mounts;
        }
        try preparePath(member, parent[home.len + 1 ..]);
    }
}

fn preparePath(member: Config, path: []const u8) !void {
    const io = member.io;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eql(u8, part, ".") or eql(u8, part, "..")) return error.UnsupportedDeploymentMount;
    }
    const expected = try tree.mountId(member.dir);
    var dir = try member.dir.openDir(io, "agent-home", .{ .follow_symlinks = false });
    defer dir.close(io);
    parts.reset();
    while (parts.next()) |part| {
        if (try tree.mountId(dir) != expected) return error.ForeignMount;
        const next = dir.openDir(io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                try dir.createDir(io, part, .fromMode(0o700));
                break :blk try dir.openDir(io, part, .{ .follow_symlinks = false });
            },
            else => return err,
        };
        dir.close(io);
        dir = next;
    }
    if (try tree.mountId(dir) != expected) return error.ForeignMount;
}
