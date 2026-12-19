//! Expandable transcript blocks for the CapTP lab.
const std = @import("std");
const layout = @import("layout.zig");

pub const Kind = enum { user, result, error_line, tip, gloss, coach, system, pending };

/// The logical position of an append survives eviction of earlier rows.
pub const Position = enum(u64) { start = 0, _ };

pub const Block = struct {
    kind: Kind,
    summary: []u8,
    body: []u8,
    body_lines: usize,
    expanded: bool,

    fn init(gpa: std.mem.Allocator, kind: Kind, text: []const u8, fold: bool) !Block {
        const body = try gpa.dupe(u8, text);
        errdefer gpa.free(body);
        const lines = 1 + std.mem.countScalar(u8, text, '\n');
        const collapse = fold and (lines > 6 or text.len > 400);
        const summary = if (collapse) blk: {
            const first = std.mem.sliceTo(text, '\n');
            break :blk try gpa.print("{s} … ({d} lines, click to expand)", .{ first[0..@min(first.len, 80)], lines });
        } else body;
        return .{ .kind = kind, .body = body, .summary = summary, .body_lines = lines, .expanded = !collapse };
    }

    fn deinit(self: Block, gpa: std.mem.Allocator) void {
        if (self.hasMore()) gpa.free(self.summary);
        gpa.free(self.body);
    }

    pub fn hasMore(self: *const Block) bool {
        return self.summary.ptr != self.body.ptr;
    }

    pub fn textShown(self: *const Block) []const u8 {
        return if (self.expanded) self.body else self.summary;
    }

    pub fn linesShown(self: *const Block) usize {
        return if (self.expanded) self.body_lines else 1;
    }
};

pub const Row = struct {
    index: usize,
    block: *const Block,
    text: []const u8,
};

/// Painting, hit testing and selection share the same folded viewport.
/// Only split the text of blocks that intersect it.
pub const View = struct {
    blocks: std.Deque(Block).Iterator,
    skip: usize,
    remaining: usize,
    lines: ?std.mem.SplitIterator(u8, .scalar) = null,

    pub fn next(self: *View) ?Row {
        if (self.remaining == 0) return null;
        while (self.blocks.peekPtr()) |block| {
            if (self.lines == null) {
                if (block.linesShown() <= self.skip) {
                    self.skip -= block.linesShown();
                    self.blocks.index += 1;
                    continue;
                }
                self.lines = std.mem.splitScalar(u8, block.textShown(), '\n');
                while (self.skip > 0) : (self.skip -= 1) _ = self.lines.?.next();
            }
            if (self.lines.?.next()) |text| {
                self.remaining -= 1;
                return .{ .index = self.blocks.index, .block = block, .text = text };
            }
            self.lines = null;
            self.blocks.index += 1;
        }
        return null;
    }
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    items: std.Deque(Block) = .empty,
    first: u64 = 0,
    lines: usize = 0,
    scroll_off: usize = 0,
    new_while_paused: usize = 0,
    const cap = 500;

    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Store) void {
        while (self.items.popFront()) |block| block.deinit(self.gpa);
        self.items.deinit(self.gpa);
    }

    pub fn pinLive(self: *Store) void {
        self.scroll_off = 0;
        self.new_while_paused = 0;
    }

    pub fn cursor(self: *const Store) Position {
        return @fromBackingInt(@intCast(self.first + self.items.len));
    }

    /// A reader behind the retention window resumes at the oldest visible row.
    pub fn since(self: *const Store, position: Position) std.Deque(Block).Iterator {
        var it = self.items.iterator();
        it.index = @intCast(@backingInt(position) -| self.first);
        return it;
    }

    fn append(self: *Store, block: Block) !void {
        errdefer block.deinit(self.gpa);
        if (self.items.len == cap) {
            const old = self.items.popFront().?;
            self.lines -= old.linesShown();
            self.first += 1;
            old.deinit(self.gpa);
        }
        try self.items.pushBack(self.gpa, block);
        self.lines += block.linesShown();
        if (self.scroll_off > 0) self.new_while_paused += 1;
    }

    pub fn appendLine(self: *Store, kind: Kind, line: []const u8) !void {
        try self.append(try Block.init(self.gpa, kind, line, false));
    }

    pub fn appendMultiline(self: *Store, kind: Kind, text: []const u8) !void {
        try self.append(try Block.init(self.gpa, kind, text, true));
    }

    /// A late settlement cannot overwrite the block that reused its slot.
    pub fn setLine(self: *Store, position: Position, kind: Kind, line: []const u8) !void {
        const index = std.math.sub(u64, @backingInt(position), self.first) catch return;
        if (index >= self.items.len) return;
        const block = self.items.atPtr(@intCast(index));
        const replacement = try Block.init(self.gpa, kind, line, false);
        self.lines = self.lines - block.linesShown() + replacement.linesShown();
        block.deinit(self.gpa);
        block.* = replacement;
    }

    pub fn toggle(self: *Store, index: usize) void {
        if (index >= self.items.len) return;
        const block = self.items.atPtr(index);
        if (!block.hasMore()) return;
        self.lines -= block.linesShown();
        block.expanded = !block.expanded;
        self.lines += block.linesShown();
    }

    pub fn scroll(self: *Store, view_h: usize, delta: i32) void {
        self.scroll_off = layout.scrollBy(self.scroll_off, self.lines, view_h, delta);
    }

    pub fn clampView(self: *Store, view_h: usize) void {
        self.scroll_off = layout.clampScroll(self.scroll_off, self.lines, view_h);
    }

    pub fn flatLineCount(self: *const Store) usize {
        return self.lines;
    }

    pub fn view(self: *const Store, height: usize) View {
        return .{
            .blocks = self.items.iterator(),
            .skip = layout.transcriptStart(self.scroll_off, self.lines, height),
            .remaining = height,
        };
    }

    pub fn rowAt(self: *const Store, height: usize, row: usize) ?Row {
        if (row >= height) return null;
        var rows = self.view(height);
        rows.skip += row;
        return rows.next();
    }

    pub fn jumpUserTurn(self: *Store, view_h: usize, dir: i32) void {
        const start = layout.transcriptStart(self.scroll_off, self.lines, view_h);
        var flat: usize = 0;
        var target: ?usize = null;
        var it = self.items.iterator();
        while (it.next()) |block| {
            if (block.kind == .user) {
                if (dir < 0) {
                    if (flat >= start) {
                        if (target == null) target = 0;
                        break;
                    }
                    target = flat;
                } else {
                    target = flat;
                    if (flat > start) break;
                }
            }
            flat += block.linesShown();
        }
        const row = target orelse return;
        if (dir >= 0 and row <= start) return self.pinLive();
        self.scroll_off = self.lines -| row -| view_h;
    }
};

pub fn kindFromLabLine(line: []const u8) Kind {
    if (std.mem.startsWith(u8, line, "› ")) return .user;
    if (std.mem.startsWith(u8, line, "! ")) return .error_line;
    if (std.mem.startsWith(u8, line, "tip: ")) return .tip;
    if (std.mem.startsWith(u8, line, "↳ ")) return .gloss;
    return .result;
}

test "a long body collapses until toggled" {
    var s = Store.init(std.testing.allocator);
    defer s.deinit();
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        try big.appendSlice(std.testing.allocator, "line\n");
    }
    try s.appendMultiline(.result, big.items);
    try std.testing.expect(s.items.len == 1);
    try std.testing.expect(!s.items.at(0).expanded);
    try std.testing.expect(s.items.at(0).hasMore());
    s.toggle(0);
    try std.testing.expect(s.items.at(0).expanded);
}

test "blocks keep pending positions and reader cursors across eviction" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.appendLine(.pending, "gone");
    const pending = store.cursor();
    try store.appendLine(.pending, "live");
    for (2..Store.cap) |_| try store.appendLine(.system, "filler");
    const printed = store.cursor();
    try store.appendLine(.user, "next");
    try store.setLine(.start, .result, "stale");
    try std.testing.expectEqualStrings("live", store.items.front().?.body);
    try store.setLine(pending, .result, "one\ntwo");
    try std.testing.expectEqualStrings("one\ntwo", store.items.front().?.body);
    try std.testing.expectEqual(Store.cap + 1, store.flatLineCount());
    var fresh = store.since(printed);
    try std.testing.expectEqualStrings("next", fresh.next().?.body);
    try std.testing.expect(fresh.next() == null);
    for (0..Store.cap) |_| try store.appendLine(.system, "new");
    try std.testing.expectEqual(Store.cap, store.flatLineCount());
    var delayed = store.since(printed);
    try std.testing.expectEqualStrings("new", delayed.next().?.body);
}

test "blocks cache visible lines through folding, jumps and replacement" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.appendLine(.user, "first");
    try store.appendMultiline(.result, "1\n2\n3\n4\n5\n6\n7");
    try store.appendLine(.user, "second");
    try store.appendLine(.result, "answer");
    try std.testing.expectEqual(4, store.flatLineCount());
    store.toggle(1);
    try std.testing.expectEqual(10, store.flatLineCount());
    store.jumpUserTurn(2, -1);
    try std.testing.expectEqual(8, store.scroll_off);
    try std.testing.expectEqual(1, store.rowAt(2, 1).?.index);
    store.scroll_off = 5;
    var rows = store.view(2);
    try std.testing.expectEqualStrings("3", rows.next().?.text);
    try std.testing.expectEqualStrings("4", rows.next().?.text);
    try std.testing.expect(rows.next() == null);
    try std.testing.expectEqualStrings("4", store.rowAt(2, 1).?.text);
    try std.testing.expect(store.rowAt(2, 2) == null);
    store.jumpUserTurn(2, 1);
    try std.testing.expectEqual(0, store.scroll_off);
    store.toggle(1);
    try std.testing.expectEqual(4, store.flatLineCount());
}
