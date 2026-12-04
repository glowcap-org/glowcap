//! `docs/ocapn-conformance.md` lists, per OCapN CapTP draft section, the wire
//! adoption state and the evidence or decision that owns it. The draft has
//! no tagged releases, so the submodule pin is the reference. Each row carries
//! a fingerprint of its section's text at the pin, which lets a pin bump fail
//! exactly the rows whose text moved and name them for re-review. The check
//! also holds the table complete in both directions and holds every evidence
//! step against `docs/build-steps.md`, and fingerprints upstream suite setup
//! alongside test modules so a shared hello change always forces review.

const std = @import("std");
const adoption_table = @import("adoption_table.zig");
const text_match = @import("../text_match.zig");
const violation_log = @import("../violation_log.zig");

const appendViolation = violation_log.appendViolation;
const Fence = adoption_table.Fence;
const Row = adoption_table.Row;
const fingerprint = adoption_table.fingerprint;
const fingerprint_len = adoption_table.fingerprint_len;
const headingLine = adoption_table.headingLine;

const manifest_path = "docs/ocapn-conformance.md";
const draft_path = "conformance/ocapn-spec/upstream/draft-specifications/CapTP Specification.md";
const steps_path = "docs/build-steps.md";
const header = "| Section | Profile | State | Evidence | Decision | Text |";
const suite_header = "| Suite source | Profile | State | Evidence | Decision | Text |";
const suite_root = "conformance/ocapn-conformance/upstream";

/// Non-protocol framing is excluded explicitly. Every other top-level section,
/// including any section upstream adds, and its second-level sections need rows.
const framing = [_][]const u8{
    "Warning: This is a draft specification likely to undergo significant change",
    "Introduction",
    "Additional Documents",
    "History of OCapN",
    "Funding",
};
const profiles = [_][]const u8{ "1.0", "next", "both" };
const label = "ocapn conformance";
const draft_table: adoption_table.Table = .{ .label = label, .item = "section", .manifest_path = manifest_path, .header = header, .profiles = &profiles, .per_profile = false, .name = stripMarkup };
const suite_table: adoption_table.Table = .{ .label = label, .item = "suite", .manifest_path = manifest_path, .header = suite_header, .profiles = &profiles, .per_profile = true, .name = stripMarkup };

const Section = struct {
    name: []const u8,
    fingerprint: [fingerprint_len]u8,
};

pub fn checkManifest(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const manifest = root.readFileAlloc(io, manifest_path, arena, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read {s} with {s}", .{ label, manifest_path, @errorName(err) });
        return;
    };
    const draft = root.readFileAlloc(io, draft_path, arena, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            try appendViolation(gpa, violations, "{s}: the OCapN spec submodule is not checked out, so {s} cannot be held to {s}", .{ label, manifest_path, draft_path });
            return;
        },
        else => {
            try appendViolation(gpa, violations, "{s}: failed to read {s} with {s}", .{ label, draft_path, @errorName(err) });
            return;
        },
    };
    const steps = root.readFileAlloc(io, steps_path, arena, .limited(2 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read {s} with {s}", .{ label, steps_path, @errorName(err) });
        return;
    };

    const rows = try adoption_table.parseRows(arena, gpa, violations, draft_table, manifest);
    const sections = try scanDraft(arena, draft);

    for (sections) |section| {
        if (findRow(rows, section.name) == null) {
            try appendViolation(gpa, violations, "{s}: the draft has `{s}` and the manifest has no row", .{ label, section.name });
        }
    }
    try adoption_table.holdRows(io, gpa, root, violations, draft_table, rows, steps);
    for (rows) |row| {
        if (std.mem.eql(u8, row.fingerprint, "removed")) {
            if (findSection(sections, row.name) != null) {
                try appendViolation(gpa, violations, "{s}: `{s}` is marked removed but exists in the draft", .{ label, row.name });
            }
            continue;
        }
        const section = findSection(sections, row.name) orelse {
            try appendViolation(gpa, violations, "{s}: manifest row `{s}` names no draft section", .{ label, row.name });
            continue;
        };
        if (!std.mem.eql(u8, row.fingerprint, &section.fingerprint)) {
            try appendViolation(gpa, violations, "{s}: `{s}` text moved: manifest {s}, draft {s}, re-read the section and update the row", .{ label, row.name, row.fingerprint, section.fingerprint });
        }
    }
    try checkSuite(io, arena, gpa, root, violations, manifest, steps);
}

/// Test modules and their shared Python setup/types move independently of the
/// spec. Review every Python source, including initializers and transport setup,
/// so excluding a hello module cannot conceal a changed common opening grammar.
fn checkSuite(
    io: std.Io,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    manifest: []const u8,
    steps: []const u8,
) !void {
    const rows = try adoption_table.parseRows(arena, gpa, violations, suite_table, manifest);
    var dir = root.openDir(io, suite_root, .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to open suite with {s}", .{ label, @errorName(err) });
        return;
    };
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".py")) continue;
        count += 1;
        const bytes = try dir.readFileAlloc(io, entry.path, arena, .limited(4 << 20));
        const actual = fingerprint(bytes);
        for ([_][]const u8{ "1.0", "next" }) |profile| {
            const row = suiteRow(rows, entry.path, profile) orelse {
                try appendViolation(gpa, violations, "{s}: suite source `{s}` has no reviewed row for {s}", .{ label, entry.path, profile });
                continue;
            };
            if (!std.mem.eql(u8, row.fingerprint, &actual)) {
                try appendViolation(gpa, violations, "{s}: suite source `{s}` ({s}) text moved: manifest {s}, suite {s}, review setup and assertions", .{ label, entry.path, profile, row.fingerprint, actual });
            }
        }
    }
    if (count == 0) try appendViolation(gpa, violations, "{s}: suite Python inventory is empty", .{label});
    try adoption_table.holdRows(io, gpa, root, violations, suite_table, rows, steps);
    for (rows) |row| {
        if (!std.mem.endsWith(u8, row.name, ".py") or std.Io.Dir.path.isAbsolute(row.name) or std.mem.find(u8, row.name, "..") != null) {
            try appendViolation(gpa, violations, "{s}: invalid suite path `{s}`", .{ label, row.name });
            continue;
        }
        dir.access(io, row.name, .{}) catch {
            try appendViolation(gpa, violations, "{s}: suite row `{s}` names no source", .{ label, row.name });
        };
    }
}

const SuitePlanEntry = struct { name: []const u8, state: []const u8, decision: []const u8 };

/// Execution consumes the same reviewed rows as the accounting gate. The
/// caller validates the manifest first. Returned strings belong to `arena`.
pub fn nextSuitePlan(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir) ![]const SuitePlanEntry {
    const manifest = try root.readFileAlloc(io, manifest_path, arena, .limited(1 << 20));
    var violations: std.ArrayList([]const u8) = .empty;
    const rows = try adoption_table.parseRows(arena, arena, &violations, suite_table, manifest);
    if (violations.items.len != 0) return error.InvalidManifest;
    var entries: std.ArrayList(SuitePlanEntry) = .empty;
    for (rows) |row| {
        if (std.mem.eql(u8, row.profile, "1.0")) continue;
        try entries.append(arena, .{ .name = row.name, .state = row.state, .decision = row.decision });
    }
    return entries.items;
}

fn suiteRow(rows: []const Row, name: []const u8, profile: []const u8) ?Row {
    for (rows) |row| {
        if (std.mem.eql(u8, row.name, name) and (std.mem.eql(u8, row.profile, profile) or std.mem.eql(u8, row.profile, "both"))) return row;
    }
    return null;
}

fn findRow(rows: []const Row, name: []const u8) ?Row {
    for (rows) |row| if (std.mem.eql(u8, row.name, name)) return row;
    return null;
}

fn findSection(sections: []const Section, name: []const u8) ?*const Section {
    for (sections) |*section| if (std.mem.eql(u8, section.name, name)) return section;
    return null;
}

/// Display text of a heading or section cell: the `[text](#anchor)` link
/// wrapper, backticks, and a trailing ` Method` are removed.
fn stripMarkup(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    var text = std.mem.trim(u8, raw, " ");
    if (text.len > 0 and text[0] == '[') {
        if (std.mem.findLast(u8, text, "](#")) |close| {
            if (text[text.len - 1] == ')') text = text[1..close];
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| if (c != '`') try out.append(arena, c);
    var result: []const u8 = out.items;
    if (std.mem.endsWith(u8, result, " Method")) result = result[0 .. result.len - " Method".len];
    return result;
}

/// Protocol prose and examples at both heading levels are normative review
/// inputs. A section ends at the next first- or second-level heading.
fn scanDraft(arena: std.mem.Allocator, draft: []const u8) ![]const Section {
    var sections: std.ArrayList(Section) = .empty;
    var in_scope = false;
    var fence: Fence = .{};
    var open: ?struct { name: []const u8, start: usize } = null;
    var offset: usize = 0;
    while (offset < draft.len) {
        const end = if (std.mem.findScalarPos(u8, draft, offset, '\n')) |nl| nl + 1 else draft.len;
        const raw = draft[offset..end];
        if (fence.consumes(raw)) {
            offset = end;
            continue;
        }
        const line = headingLine(raw);
        const first = std.mem.startsWith(u8, line, "# ");
        const second = std.mem.startsWith(u8, line, "## ");
        if (first or second) {
            if (open) |section| {
                try sections.append(arena, .{ .name = section.name, .fingerprint = fingerprint(draft[section.start..offset]) });
                open = null;
            }
            const text = try stripMarkup(arena, std.mem.trim(u8, line[if (first) 2 else 3..], "\r\n"));
            if (first) {
                in_scope = !text_match.inSet(&framing, text);
            }
            if (in_scope) open = .{ .name = text, .start = offset };
        }
        offset = end;
    }
    if (open) |section| {
        try sections.append(arena, .{ .name = section.name, .fingerprint = fingerprint(draft[section.start..]) });
    }
    return sections.items;
}

test "stripMarkup removes the link wrapper, backticks, and Method suffix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("op:deliver", try stripMarkup(arena, "[`op:deliver`](#opdeliver)"));
    try std.testing.expectEqualStrings("Public Key", try stripMarkup(arena, "[Public Key](#public-key)"));
    try std.testing.expectEqualStrings("fetch", try stripMarkup(arena, "`fetch` Method"));
    try std.testing.expectEqualStrings("Operations", try stripMarkup(arena, "Operations"));
}

test "scanDraft bounds a section at the next first- or second-level heading" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const draft = "# Introduction\n## Skipped\n# Operations\n## [`op:a`](#opa)\nabc\n### Sub\nx\n\n## `b` Method\nabc\n# Additional Documents\n## Out\n";
    const sections = try scanDraft(arena_state.allocator(), draft);
    try std.testing.expectEqual(@as(usize, 3), sections.len);
    try std.testing.expectEqualStrings("Operations", sections[0].name);
    try std.testing.expectEqualStrings("op:a", sections[1].name);
    try std.testing.expectEqualStrings("b", sections[2].name);
    try std.testing.expectEqualStrings(&fingerprint("## [`op:a`](#opa)\nabc\n### Sub\nx\n"), &sections[1].fingerprint);
}

test "scanDraft ignores fenced example headings without losing their bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const examples = [_][]const u8{
        "```text\n# Funding\n## example heading\n```\n",
        "~~~text\n# Funding\n## example heading\n~~~\n",
        "~~~text\n```\n# Funding\n~~~\n",
        "````text\n```\n# Funding\n## example heading\n````\n",
        "   ```text\n# Funding\n## example heading\n   ```\n",
        "````text\n```\n~~~\n# Funding\n````\n",
        "```text\n```not-a-closer\n# Funding\n```\n",
    };
    for (examples) |example| {
        const body = try std.mem.concat(arena_state.allocator(), u8, &.{ "## op:deliver\n", example, "Requirement after example.\n" });
        const draft = try std.mem.concat(arena_state.allocator(), u8, &.{ "# Operations\n", body, "## op:abort\nClose.\n" });
        const sections = try scanDraft(arena_state.allocator(), draft);
        try std.testing.expectEqual(@as(usize, 3), sections.len);
        try std.testing.expectEqualStrings("op:deliver", sections[1].name);
        try std.testing.expectEqualStrings(&fingerprint(body), &sections[1].fingerprint);
        try std.testing.expectEqualStrings("op:abort", sections[2].name);
    }
    const indented = try scanDraft(arena_state.allocator(), "   # Operations\n  ## op:abort\nClose.\n");
    try std.testing.expectEqual(@as(usize, 2), indented.len);
    try std.testing.expectEqualStrings("op:abort", indented[1].name);
}
