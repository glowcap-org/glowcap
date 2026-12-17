//! The security case, held to the security policy. `SECURITY.md` lists the
//! rules that must never break, and the threat model's rule table takes each
//! one to the laws that prove it. A rule with no row, a row for no rule, a
//! law book the proof gate does not run, a cited test that does not exist,
//! or a row that claims nothing is left while it has no law is a gap the
//! table cannot show, so this reads both tables and holds one to the other.

const std = @import("std");
const markdown = @import("../markdown.zig");
const violation_log = @import("../violation_log.zig");
const paths = @import("paths.zig");
const threat_model = @import("threat_model.zig");

const appendViolation = violation_log.appendViolation;

const policy_path = "SECURITY.md";
const policy_heading = "## What counts as a security issue";
const policy_header = "| Rule | What breaking it looks like |";
const case_path = "docs/threat-model.md";
const case_heading = "## What proves each rule";
const case_header = "| Rule | Laws | Tied to the code by | What no law states |";
const books_path = "ci/bend_books.py";
const no_law = "None.";
const nothing_left = "Nothing.";
const book_suffix = "/LAWS.bend";

pub fn checkSecurityCase(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const policy = read(io, arena, gpa, root, policy_path, violations) orelse return;
    const case = read(io, arena, gpa, root, case_path, violations) orelse return;
    const books = read(io, arena, gpa, root, books_path, violations) orelse return;

    const rules = try tableRows(arena, gpa, violations, policy_path, policy, policy_heading, policy_header);
    const rows = try tableRows(arena, gpa, violations, case_path, case, case_heading, case_header);

    for (rules) |rule| {
        if (find(rows, rule[0]) == null) {
            try appendViolation(gpa, violations, "{s}: the rule \"{s}\" from {s} has no row under {s}", .{ case_path, rule[0], policy_path, case_heading });
        }
    }
    for (rows) |row| {
        if (find(rules, row[0]) == null) {
            try appendViolation(gpa, violations, "{s}: the row \"{s}\" under {s} names no rule in {s}", .{ case_path, row[0], case_heading, policy_path });
        }
        try checkRow(io, arena, gpa, root, violations, books, row);
    }
    if (markdown.sectionBody(case, case_heading)) |section| {
        try threat_model.holdCitedTests(io, gpa, root, section, violations);
    }
}

/// One row of the rule table: its laws are registered proof books or it says
/// it has none, it cites a test, and it says what is left.
fn checkRow(
    io: std.Io,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    books: []const u8,
    row: []const []const u8,
) !void {
    const rule = row[0];
    const laws = row[1];
    const tied = row[2];
    const left = row[3];

    var linked: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, laws, from, "](")) |open| {
        const close = std.mem.findScalarPos(u8, laws, open, ')') orelse break;
        from = close + 1;
        const target = laws[open + 2 .. close];
        if (!std.mem.endsWith(u8, target, book_suffix)) continue;
        linked += 1;
        const resolved = (try paths.resolveMarkdownTarget(arena, case_path, target)) orelse continue;
        if (!paths.fileExists(io, root, resolved)) {
            try appendViolation(gpa, violations, "{s}: the row \"{s}\" links the law book {s}, which does not exist", .{ case_path, rule, resolved });
            continue;
        }
        const proof = try std.mem.concat(arena, u8, &.{ "\"", resolved[0 .. resolved.len - book_suffix.len], "/PROOF.bend\"" });
        if (std.mem.find(u8, books, proof) == null) {
            try appendViolation(gpa, violations, "{s}: the row \"{s}\" links {s}, and {s} does not list {s} for the proof gate", .{ case_path, rule, resolved, books_path, proof });
        }
    }
    if (linked == 0 and !std.mem.eql(u8, laws, no_law)) {
        try appendViolation(gpa, violations, "{s}: the row \"{s}\" links no law book, so its Laws cell must read `{s}`", .{ case_path, rule, no_law });
    }
    if (linked != 0 and std.mem.startsWith(u8, laws, no_law)) {
        try appendViolation(gpa, violations, "{s}: the row \"{s}\" says `{s}` and links a law book", .{ case_path, rule, no_law });
    }
    if (tied.len == 0) {
        try appendViolation(gpa, violations, "{s}: the row \"{s}\" names nothing that ties its laws to the code", .{ case_path, rule });
    }
    if (left.len == 0) {
        try appendViolation(gpa, violations, "{s}: the row \"{s}\" leaves \"What no law states\" empty, write the statement or `{s}`", .{ case_path, rule, nothing_left });
    }
    if (linked == 0 and std.mem.eql(u8, left, nothing_left)) {
        try appendViolation(gpa, violations, "{s}: the row \"{s}\" has no law and says nothing is left to state", .{ case_path, rule });
    }
}

fn find(rows: []const []const []const u8, rule: []const u8) ?usize {
    for (rows, 0..) |row, index| {
        if (std.mem.eql(u8, row[0], rule)) return index;
    }
    return null;
}

fn read(
    io: std.Io,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    path: []const u8,
    violations: *std.ArrayList([]const u8),
) ?[]u8 {
    return root.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| {
        appendViolation(gpa, violations, "{s}: failed to read for the security case check with {s}", .{ path, @errorName(err) }) catch {}; // tolerant: the read failure is the finding, and a report that cannot be appended is out of memory the gate reports itself
        return null;
    };
}

/// The rows of the table that starts at `header` inside the `heading`
/// section, each as its trimmed cells. A missing section or table, and a row
/// whose cell count differs from the header's, are reported.
fn tableRows(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    path: []const u8,
    doc: []const u8,
    heading: []const u8,
    header: []const u8,
) ![]const []const []const u8 {
    const section = markdown.sectionBody(doc, heading) orelse {
        try appendViolation(gpa, violations, "{s}: has no `{s}` section for the security case check to read", .{ path, heading });
        return &.{};
    };
    const at = std.mem.find(u8, section, header) orelse {
        try appendViolation(gpa, violations, "{s}: `{s}` has no table headed `{s}`", .{ path, heading, header });
        return &.{};
    };
    const width = (try cells(arena, header)).len;
    var rows: std.ArrayList([]const []const u8) = .empty;
    var lines = std.mem.splitScalar(u8, section[at + header.len ..], '\n');
    _ = lines.next(); // the rest of the header line
    _ = lines.next(); // the separator line
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "|")) break;
        const row = try cells(arena, line);
        if (row.len != width) {
            try appendViolation(gpa, violations, "{s}: a row under `{s}` has {d} cells, expected {d}: {s}", .{ path, heading, row.len, width, line[0..@min(line.len, 60)] });
            continue;
        }
        try rows.append(arena, row);
    }
    return rows.items;
}

fn cells(arena: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const inner = std.mem.trim(u8, line, " \t\r|");
    var parts = std.mem.splitScalar(u8, inner, '|');
    while (parts.next()) |part| try out.append(arena, std.mem.trim(u8, part, " \t"));
    return out.items;
}

test "a table's rows are read as trimmed cells and stop at the first line that is not a row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var violations: std.ArrayList([]const u8) = .empty;
    defer violations.deinit(std.testing.allocator);
    const doc =
        "## Rules\n\nProse.\n\n| Rule | Why |\n| --- | --- |\n| One. | Because. |\n| Two. | Also. |\n\nAfter.\n| Not | a row |\n";
    const rows = try tableRows(arena_state.allocator(), std.testing.allocator, &violations, "doc.md", doc, "## Rules", "| Rule | Why |");
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("Two.", rows[1][0]);
    try std.testing.expectEqualStrings("Also.", rows[1][1]);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}
