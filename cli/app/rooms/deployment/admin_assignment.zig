//! Only text supplied through the inbox may appear in a DM. An enrolled
//! member can have private operator instructions ahead of that text.
const std = @import("std");
const Config = @import("config.zig").Config;
const Command = @import("admin_policy.zig").Command;
const eql = std.mem.eql;
pub const recorded = "admin-assignment";
const role = "instructions/role.md";
// rooms-bot/config.rs MAX_INSTRUCTIONS_BYTES, including appended notes.
pub const limit = 16_384;

pub const Assignment = struct {
    instructions: []const u8,
    visible: []const u8,

    pub fn replace(text: []const u8) Assignment {
        return .{ .instructions = text, .visible = text };
    }

    pub fn change(self: Assignment, gpa: std.mem.Allocator, cmd: Command) !?Assignment {
        if (cmd.action == .role) {
            if (eql(u8, self.instructions, cmd.role) and eql(u8, self.visible, cmd.role)) return null;
            return replace(cmd.role);
        }
        std.debug.assert(cmd.action == .give);
        // Retrying a delivered note after a lost receipt is harmless.
        var lines = std.mem.splitScalar(u8, self.visible, '\n');
        while (lines.next()) |line| if (eql(u8, line, cmd.role)) return null;
        const instructions = try append(gpa, self.instructions, cmd.role);
        return .{ .instructions = instructions, .visible = try append(gpa, self.visible, cmd.role) };
    }

    pub fn save(self: Assignment, member: Config) !void {
        if (self.instructions.len > limit) return error.RoleTooLong;
        try member.write(role, self.instructions, true);
        try member.syncDirectory("instructions");
        try member.write(recorded, self.visible, true);
        try member.syncDirectory(".");
    }
};

fn append(gpa: std.mem.Allocator, prefix: []const u8, text: []const u8) ![]const u8 {
    if (prefix.len == 0) return text;
    return gpa.print("{s}\n\n{s}", .{ prefix, text });
}

fn read(member: Config, path: []const u8) !?[]const u8 {
    const file = member.dir.openFile(member.io, path, .{ .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return null,
        else => return err,
    };
    defer file.close(member.io);
    const stat = try file.stat(member.io);
    // Atomic replacement would drop operator-managed file permissions.
    if (stat.kind != .file or stat.nlink != 1 or stat.size > limit or (stat.permissions.toMode() & 0o777) != 0o600) return null;
    const text = try member.gpa.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(member.io, text, 0) != text.len or !std.unicode.utf8ValidateSlice(text)) return null;
    return text;
}

pub fn load(member: Config) !?Assignment {
    const dir = member.dir.statFile(member.io, "instructions", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (dir.kind != .directory) return null;
    const instructions = try read(member, role) orelse return null;
    const saved = try read(member, recorded) orelse "";
    // A host edit or an interrupted pair of writes can leave an older
    // receipt. Never substitute private role text for a missing receipt.
    const visible = if (std.mem.endsWith(u8, instructions, saved)) saved else "";
    return .{ .instructions = instructions, .visible = visible };
}
