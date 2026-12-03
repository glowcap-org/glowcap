//! Rooms' live objects name no agent.
//!
//! A line can link a live object, and Rooms follows it as a typed copy of its
//! host's state. An agent's turn is one use of that, built by the bot on top.
//! The dependency points one way: the trees below hold what every kind
//! shares, and they must stay usable by a kind that has nothing to do with
//! agents. A word from the bot's vocabulary in one of them is how that
//! direction starts to turn, so this check refuses the words themselves, in
//! code, comments, and tests alike.
//!
//! It is a lexical tripwire. It cannot see a design that serves only agents
//! while avoiding their words, and review still owns that judgment. The unit
//! test below plants the leak this check claims to catch.

const std = @import("std");
const bans = @import("bans.zig");
const violation_log = @import("violation_log.zig");

const appendViolation = violation_log.appendViolation;

/// The files and directories on the Rooms side of the seam. A new one joins
/// this list in the change that adds it.
const scopes = [_]bans.Where{
    .{ .files = &.{
        "apps/rooms/rust/application/src/live.rs",
        "apps/rooms/rust/application/src/word.rs",
        "apps/rooms/rust/application/src/room/links.rs",
    } },
    .{ .tree = .{ .dir = "apps/rooms/rust/application/src/live", .suffixes = &.{".rs"} } },
};

/// The bot's words, matched whole and without regard to case.
const words = [_][]const u8{ "agent", "agents", "harness", "harnesses", "thread", "threads", "bot", "bots" };

pub fn checkRoomsLiveSeam(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    for (scopes) |scope| {
        try checkScope(io, gpa, root, violations, scope);
    }
}

test "a bot word on the Rooms side is caught whole, in any case, and nowhere else" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "live/kind");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "live/kind/entry.rs",
        .data = "// A subagent with a threadbare bottle is no leak.\nlet label = \"said\";\n/// The Agent's reply.\nfn harness_events() {}\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "live.rs", .data = "pub mod kind; // one thread\n" });
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |message| gpa.free(message);
        violations.deinit(gpa);
    }
    try checkScope(std.testing.io, gpa, tmp.dir, &violations, .{ .tree = .{ .dir = "live", .suffixes = &.{".rs"} } });
    try checkScope(std.testing.io, gpa, tmp.dir, &violations, .{ .file = "live.rs" });
    try std.testing.expectEqual(@as(usize, 3), violations.items.len);
    try std.testing.expect(std.mem.find(u8, violations.items[0], "live/kind/entry.rs:3 names `agent`") != null);
    try std.testing.expect(std.mem.find(u8, violations.items[1], "live/kind/entry.rs:4 names `harness`") != null);
    try std.testing.expect(std.mem.find(u8, violations.items[2], "live.rs:1 names `thread`") != null);
}

fn checkScope(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    scope: bans.Where,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    bans.collectFiles(io, arena_state.allocator(), root, scope, &paths) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            const name = switch (scope) {
                .tree => |tree| tree.dir,
                .file => |path| path,
                .files => "a listed file",
            };
            try appendViolation(gpa, violations, "{s}: could not open for the live-object seam check with {s}", .{ name, @errorName(err) });
            return;
        },
    };
    for (paths.items) |path| {
        try checkFile(io, gpa, root, violations, path);
    }
}

fn checkFile(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    path: []const u8,
) !void {
    const source = root.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: could not read for the live-object seam check with {s}", .{ path, @errorName(err) });
        return;
    };
    defer gpa.free(source);
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const word = botWord(line) orelse continue;
        try appendViolation(
            gpa,
            violations,
            "{s}:{d} names `{s}`: live objects serve every kind, so what only a bot needs lives with the bot (ADR-0077)",
            .{ path, number, word },
        );
    }
}

/// The first of the bot's words on `line`, where a word is a run of letters
/// and digits. An underscore ends one, so an identifier's parts are read apart.
fn botWord(line: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (at < line.len) {
        if (!std.ascii.isAlphanumeric(line[at])) {
            at += 1;
            continue;
        }
        const start = at;
        while (at < line.len and std.ascii.isAlphanumeric(line[at])) at += 1;
        for (words) |word| {
            if (std.ascii.eqlIgnoreCase(line[start..at], word)) return word;
        }
    }
    return null;
}
