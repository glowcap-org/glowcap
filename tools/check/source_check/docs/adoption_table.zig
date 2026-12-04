//! The table a conformance manifest keeps for a pinned upstream text. Each
//! row names one reviewed item with its profile, its adoption state, the
//! evidence or decision that owns that state, and a fingerprint of the item's
//! text at the pin. `ocapn_conformance.zig` and `acp_conformance.zig` each
//! say which items need rows and what text each row's fingerprint covers.
//! This file reads the rows and holds the cells every manifest shares.

const std = @import("std");
const text_match = @import("../text_match.zig");
const violation_log = @import("../violation_log.zig");

const appendViolation = violation_log.appendViolation;

pub const fingerprint_len = 12;
const step_prefix = "zig build ";

/// One manifest table: its header, the profiles its rows may name, and how a
/// name cell reads as the row's name.
pub const Table = struct {
    /// Starts every violation, such as `ocapn conformance`.
    label: []const u8,
    /// What one row names, such as `section`, for violations.
    item: []const u8,
    manifest_path: []const u8,
    header: []const u8,
    profiles: []const []const u8,
    /// Whether an item has a row for each profile. Otherwise it has one row,
    /// whatever its profile.
    per_profile: bool,
    name: *const fn (std.mem.Allocator, []const u8) std.mem.Allocator.Error![]const u8,
};

pub const Row = struct {
    name: []const u8,
    profile: []const u8,
    state: []const u8,
    evidence: []const u8,
    decision: []const u8,
    fingerprint: []const u8,
};

/// CommonMark fenced examples may contain heading and table syntax. Keep
/// their bytes in fingerprints without treating those examples as structure.
pub const Fence = struct {
    marker: u8 = 0,
    width: usize = 0,

    pub fn consumes(self: *Fence, line: []const u8) bool {
        const content = headingLine(line);
        var count: usize = 0;
        if (content.len != 0 and (content[0] == '`' or content[0] == '~')) {
            while (count < content.len and content[count] == content[0]) : (count += 1) {}
        }
        if (self.width != 0) {
            if (count >= self.width and content[0] == self.marker and std.mem.trim(u8, content[count..], " \t\r\n").len == 0) {
                self.width = 0;
            }
            return true;
        }
        if (count < 3) return false;
        if (content[0] == '`' and std.mem.findScalar(u8, content[count..], '`') != null) return false;
        self.marker = content[0];
        self.width = count;
        return true;
    }
};

/// ATX headings and fences may be indented by up to three spaces.
pub fn headingLine(line: []const u8) []const u8 {
    var start: usize = 0;
    while (start < line.len and start < 3 and line[start] == ' ') : (start += 1) {}
    return line[start..];
}

/// Reads the single table that starts at the table's header. Malformed rows
/// are reported and skipped.
pub fn parseRows(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    table: Table,
    manifest: []const u8,
) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    var lines = std.mem.splitScalar(u8, manifest, '\n');
    var in_table = false;
    var seen_header = false;
    var fence: Fence = .{};
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, headingLine(raw), " \t\r");
        if (fence.consumes(raw)) {
            if (in_table) break;
            continue;
        }
        if (!in_table) {
            if (!std.mem.eql(u8, line, table.header)) continue;
            in_table = true;
            seen_header = true;
            _ = lines.next(); // the separator line
            continue;
        }
        if (!std.mem.startsWith(u8, line, "|")) break;
        const row = (try parseRow(arena, table, line)) orelse {
            try appendViolation(gpa, violations, "{s}: malformed manifest row `{s}`, expected six cells", .{ table.label, line });
            continue;
        };
        if (!text_match.inSet(table.profiles, row.profile)) {
            const expected = try std.mem.join(arena, ", ", table.profiles);
            try appendViolation(gpa, violations, "{s}: row `{s}` has profile `{s}`, expected one of: {s}", .{ table.label, row.name, row.profile, expected });
        }
        if (!isFingerprint(row.fingerprint) and !std.mem.eql(u8, row.fingerprint, "removed")) {
            try appendViolation(gpa, violations, "{s}: row `{s}` fingerprint `{s}` is not {d} lowercase hex characters", .{ table.label, row.name, row.fingerprint, fingerprint_len });
        }
        try rows.append(arena, row);
    }
    if (!seen_header) {
        try appendViolation(gpa, violations, "{s}: {s} has no table with the header `{s}`", .{ table.label, table.manifest_path, table.header });
    }
    return rows.items;
}

fn parseRow(arena: std.mem.Allocator, table: Table, line: []const u8) !?Row {
    const inner = std.mem.trim(u8, line, "|");
    var cells = std.mem.splitScalar(u8, inner, '|');
    var parsed: [6][]const u8 = undefined;
    for (&parsed) |*cell| cell.* = std.mem.trim(u8, cells.next() orelse return null, " ");
    if (cells.next() != null) return null;
    const name = try table.name(arena, parsed[0]);
    if (name.len == 0) return null;
    return .{ .name = name, .profile = parsed[1], .state = parsed[2], .evidence = parsed[3], .decision = parsed[4], .fingerprint = parsed[5] };
}

pub fn isFingerprint(text: []const u8) bool {
    if (text.len != fingerprint_len) return false;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// Each item's row once, or once per profile when the table says so, with its
/// state and evidence held. Two rows of one item collide when their profiles
/// overlap, and a profile `both` overlaps every profile.
pub fn holdRows(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    table: Table,
    rows: []const Row,
    steps: []const u8,
) !void {
    for (rows, 0..) |row, index| {
        for (rows[0..index]) |earlier| {
            if (!std.mem.eql(u8, row.name, earlier.name)) continue;
            if (!table.per_profile) {
                try appendViolation(gpa, violations, "{s}: {s} row `{s}` appears more than once", .{ table.label, table.item, row.name });
            } else if (overlaps(row.profile, earlier.profile)) {
                try appendViolation(gpa, violations, "{s}: {s} row `{s}` appears more than once for {s}", .{ table.label, table.item, row.name, row.profile });
            }
        }
        try holdDisposition(io, gpa, root, violations, table.label, row);
        try holdEvidence(io, gpa, root, violations, table.label, row, steps);
    }
}

fn overlaps(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b) or std.mem.eql(u8, a, "both") or std.mem.eql(u8, b, "both");
}

/// A pending item lacks implementation or proof. A deferral is a deliberate
/// boundary. Neither may borrow passing baseline checks as adoption evidence.
fn holdDisposition(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    label: []const u8,
    row: Row,
) !void {
    if (std.mem.eql(u8, row.state, "adopted")) {
        if (std.mem.find(u8, row.evidence, "`zig build ") == null) {
            try appendViolation(gpa, violations, "{s}: adopted `{s}` needs executable evidence", .{ label, row.name });
        }
        if (!std.mem.eql(u8, row.decision, "none")) {
            try appendViolation(gpa, violations, "{s}: adopted `{s}` must retire its follow-up decision", .{ label, row.name });
        }
        return;
    }
    if (!std.mem.eql(u8, row.state, "deferred") and !std.mem.eql(u8, row.state, "pending")) {
        try appendViolation(gpa, violations, "{s}: `{s}` state `{s}` must be adopted, deferred, or pending", .{ label, row.name, row.state });
        return;
    }
    if (!std.mem.eql(u8, row.evidence, "none")) {
        try appendViolation(gpa, violations, "{s}: {s} `{s}` cannot claim adoption evidence", .{ label, row.state, row.name });
    }
    const decision = row.decision;
    if (decision.len < 3 or decision[0] != '`' or decision[decision.len - 1] != '`') {
        try appendViolation(gpa, violations, "{s}: {s} `{s}` needs a repository decision path in a code span", .{ label, row.state, row.name });
        return;
    }
    const path = decision[1 .. decision.len - 1];
    if (path.len == 0 or std.Io.Dir.path.isAbsolute(path) or std.mem.find(u8, path, "..") != null or !std.mem.endsWith(u8, path, ".md")) {
        try appendViolation(gpa, violations, "{s}: `{s}` decision must name a repository Markdown file", .{ label, row.name });
        return;
    }
    root.access(io, path, .{}) catch {
        try appendViolation(gpa, violations, "{s}: `{s}` decision `{s}` does not exist", .{ label, row.name, path });
    };
}

/// Evidence is `none`, or comma-separated code spans that are either a
/// `zig build <step>` listed in the table's build-step inventory or an
/// existing path.
fn holdEvidence(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    label: []const u8,
    row: Row,
    steps: []const u8,
) !void {
    if (std.mem.eql(u8, row.evidence, "none")) return;
    var tokens = std.mem.splitScalar(u8, row.evidence, ',');
    while (tokens.next()) |raw| {
        const token = std.mem.trim(u8, raw, " ");
        if (token.len < 3 or token[0] != '`' or token[token.len - 1] != '`') {
            try appendViolation(gpa, violations, "{s}: `{s}` evidence `{s}` is neither `none` nor a code span", .{ label, row.name, token });
            continue;
        }
        const code = token[1 .. token.len - 1];
        if (std.mem.startsWith(u8, code, step_prefix)) {
            if (!listsStep(steps, code[step_prefix.len..])) {
                try appendViolation(gpa, violations, "{s}: `{s}` evidence names a step its build-step inventory does not list: {s}", .{ label, row.name, code });
            }
        } else if (std.Io.Dir.path.isAbsolute(code) or std.mem.find(u8, code, "..") != null) {
            try appendViolation(gpa, violations, "{s}: `{s}` evidence path `{s}` must be inside the repository", .{ label, row.name, code });
        } else {
            root.access(io, code, .{}) catch {
                try appendViolation(gpa, violations, "{s}: `{s}` evidence path `{s}` does not exist", .{ label, row.name, code });
            };
        }
    }
}

/// Whether `zig build <step>` appears in a build-step inventory as a whole word.
fn listsStep(steps: []const u8, step: []const u8) bool {
    if (step.len == 0) return false;
    var rest = steps;
    while (std.mem.find(u8, rest, step_prefix)) |at| {
        const after = rest[at + step_prefix.len ..];
        if (std.mem.startsWith(u8, after, step)) {
            const tail = after[step.len..];
            if (tail.len == 0 or std.ascii.isWhitespace(tail[0]) or tail[0] == '`') return true;
        }
        rest = after;
    }
    return false;
}

/// First twelve lowercase hex characters of a finished SHA-256.
pub fn hexPrefix(digest: [std.crypto.hash.sha2.Sha256.digest_length]u8) [fingerprint_len]u8 {
    const hex = std.fmt.bytesToHex(digest, .lower);
    return hex[0..fingerprint_len].*;
}

/// First twelve lowercase hex characters of the SHA-256 of `body` without its
/// trailing newlines.
pub fn fingerprint(body: []const u8) [fingerprint_len]u8 {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(std.mem.trimEnd(u8, body, "\n"), &digest, .{});
    return hexPrefix(digest);
}

test "fingerprint hashes the text without trailing newlines" {
    // SHA-256 of "abc" begins ba7816bf8f01.
    try std.testing.expectEqualStrings("ba7816bf8f01", &fingerprint("abc"));
    try std.testing.expectEqualStrings("ba7816bf8f01", &fingerprint("abc\n\n"));
}

test "listsStep matches whole step names" {
    const steps = "zig build oracle-check   # corpus\nzig build goblins-gc\n";
    try std.testing.expect(listsStep(steps, "oracle-check"));
    try std.testing.expect(listsStep(steps, "goblins-gc"));
    try std.testing.expect(!listsStep(steps, "oracle"));
    try std.testing.expect(!listsStep(steps, "goblins-gc-extra"));
}
