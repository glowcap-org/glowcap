//! Prompt command history for the CapTP lab (readline-shaped Up/Down).
const std = @import("std");

pub const History = struct {
    gpa: std.mem.Allocator,
    entries: std.Deque([]u8) = .empty,
    /// null = editing the live draft. Else index into entries (0 = oldest).
    cursor: ?usize = null,
    draft: std.ArrayList(u8) = .empty,
    const cap: usize = 200;

    pub fn init(gpa: std.mem.Allocator) History {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *History) void {
        while (self.entries.popFront()) |e| self.gpa.free(e);
        self.entries.deinit(self.gpa);
        self.draft.deinit(self.gpa);
    }

    /// Record a submitted line (skip blanks and consecutive duplicates).
    pub fn push(self: *History, line: []const u8) !void {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.entries.back()) |last| {
            if (std.mem.eql(u8, last, trimmed)) return self.resetBrowse();
        }
        const owned = try self.gpa.dupe(u8, trimmed);
        errdefer self.gpa.free(owned);
        if (self.entries.len == cap) self.gpa.free(self.entries.popFront().?);
        try self.entries.pushBack(self.gpa, owned);
        self.resetBrowse();
    }

    /// Older entry. `current` is the live editor contents when leaving the draft.
    pub fn prev(self: *History, current: []const u8) ?[]const u8 {
        if (self.entries.len == 0) return null;
        if (self.cursor == null) {
            self.draft.clearRetainingCapacity();
            // best-effort: skip this history step so the editor keeps the unsaved draft.
            self.draft.appendSlice(self.gpa, current) catch return null;
        }
        const index = (self.cursor orelse self.entries.len) -| 1;
        self.cursor = index;
        return self.entries.at(index);
    }

    /// Newer entry, or the saved draft when walking off the newest.
    pub fn next(self: *History) ?[]const u8 {
        if (self.cursor == null) return null;
        if (self.cursor.? + 1 >= self.entries.len) {
            self.cursor = null;
            return self.draft.items;
        }
        self.cursor.? += 1;
        return self.entries.at(self.cursor.?);
    }

    pub fn resetBrowse(self: *History) void {
        self.cursor = null;
        self.draft.clearRetainingCapacity();
    }
};

test "history prev next draft" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    try h.push("one");
    try h.push("two");
    try std.testing.expectEqualStrings("two", h.prev("draft").?);
    try std.testing.expectEqualStrings("one", h.prev("").?);
    try std.testing.expectEqualStrings("one", h.prev("").?); // clamp
    try std.testing.expectEqualStrings("two", h.next().?);
    try std.testing.expectEqualStrings("draft", h.next().?);
    try std.testing.expect(h.next() == null);
}

test "history keeps the newest distinct entries across rollover" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    for (0..History.cap + 1) |i| {
        var buf: [20]u8 = undefined;
        try h.push(try std.mem.print(&buf, "{d}", .{i}));
    }
    try h.push("  200 ");
    try std.testing.expectEqualStrings("200", h.prev("draft").?);
    for (1..History.cap) |_| _ = h.prev("");
    try std.testing.expectEqualStrings("1", h.prev("").?);
}

test "history leaves the editor alone when saving its draft fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var h = History.init(failing.allocator());
    defer h.deinit();
    try h.push("previous");
    failing.fail_index = failing.alloc_index;
    try std.testing.expect(h.prev("unsent") == null);
    try std.testing.expect(h.cursor == null);
}
