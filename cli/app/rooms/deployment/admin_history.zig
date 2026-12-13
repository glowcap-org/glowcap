//! Recent management receipts stay in the current opening. Keep private
//! assignments, model text and confirmation prompts out of this record.
const std = @import("std");
const policy = @import("admin_policy.zig");

pub const History = struct {
    opening: [36]u8 = undefined,
    size: usize = 0,
    rows: [6]Row = undefined,
    count: usize = 0,
    created: [32]u8 = undefined,
    created_len: usize = 0,
    const Row = struct {
        action: policy.Action,
        name: [32]u8,
        size: usize,
        receipt: [384]u8,
        len: usize,
    };

    pub fn select(self: *History, opening: []const u8) void {
        if (std.mem.eql(u8, self.opening[0..self.size], opening)) return;
        @memcpy(self.opening[0..opening.len], opening);
        self.size = opening.len;
        self.count = 0;
        self.created_len = 0;
    }

    pub fn focus(self: *History, name: []const u8) void {
        self.created_len = name.len;
        @memcpy(self.created[0..name.len], name);
    }

    pub fn archived(self: *History, name: []const u8) void {
        const target = self.last() orelse return;
        if (std.mem.eql(u8, target, name)) self.created_len = 0;
    }

    pub fn last(self: *const History) ?[]const u8 {
        if (self.created_len == 0) return null;
        return self.created[0..self.created_len];
    }

    pub fn remember(self: *History, cmd: policy.Command, message: []const u8) void {
        self.count = @min(self.count + 1, self.rows.len);
        @memmove(self.rows[1..self.count], self.rows[0 .. self.count - 1]);
        const row = &self.rows[0];
        row.size = cmd.name.len;
        @memcpy(row.name[0..row.size], cmd.name);
        row.action = cmd.action;
        row.len = @min(message.len, row.receipt.len);
        while (row.len < message.len and message[row.len] & 0xc0 == 0x80) row.len -= 1;
        @memcpy(row.receipt[0..row.len], message[0..row.len]);
    }

    pub fn report(self: *const History, gpa: std.mem.Allocator) ![]const u8 {
        if (self.count == 0) return "No management results in this conversation yet.";
        var out: std.Io.Writer.Allocating = .init(gpa);
        for (self.rows[0..self.count]) |*row| try out.writer.print("{s} {s} · {s}\n", .{ @tagName(row.action), row.name[0..row.size], row.receipt[0..row.len] });
        return out.written();
    }
};
