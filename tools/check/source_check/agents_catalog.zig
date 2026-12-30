//! The agent scaffolding's routing facts: a skill's `name:` equals its
//! directory, a scoped rule's `paths:` is a list its loader can read, and the
//! resident rules fit their byte budget. `gen-agent-index` owns the index in `.agents/README.md`
//! and refuses a skill or rule without frontmatter or `description:`.

const std = @import("std");
const violation_log = @import("violation_log.zig");

const appendViolation = violation_log.appendViolation;

pub fn checkSkillCatalog(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    var skills = root.openDir(io, ".agents/skills", .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, ".agents/skills: failed to open with {s}", .{@errorName(err)});
        return;
    };
    defer skills.close(io);

    var walker = try skills.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.findScalar(u8, entry.path, '/') != null) continue;

        var skill_buf: [128]u8 = undefined;
        const skill_path = std.mem.print(&skill_buf, "{s}/SKILL.md", .{entry.path}) catch {
            try appendViolation(gpa, violations, ".agents/skills/{s}/SKILL.md: skill path too long", .{entry.path});
            continue;
        };
        // A skill is discovered through its frontmatter, and its invocation
        // name is the directory name, a mismatched `name:` advertises a skill
        // that cannot be invoked as written.
        const skill_contents = skills.readFileAlloc(io, skill_path, gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, ".agents/skills/{s}/SKILL.md: failed to read with {s}", .{ entry.path, @errorName(err) });
            continue;
        };
        defer gpa.free(skill_contents);
        if (frontmatterBlock(skill_contents)) |frontmatter| {
            const name = frontmatterValue(frontmatter, "name:") orelse "";
            if (!std.mem.eql(u8, name, entry.path)) {
                try appendViolation(gpa, violations, ".agents/skills/{s}/SKILL.md: frontmatter `name: {s}` must equal the directory name", .{ entry.path, name });
            }
        }
    }
}

/// The resident set (`AGENTS.md` plus every rule without `paths:`) is
/// injected into every agent session, so its size is a cost every task pays.
/// Procedures, inventories, and reference data belong in skills or check
/// tables. Raise this ceiling only after compressing what is already resident.
const resident_budget_bytes: usize = 18_000;

/// A rule's `paths:` list routes it to the files it governs, and a rule without
/// one loads into every session. The budget is what catches a rule that lost
/// its list. A rule with no frontmatter at all is `gen-agent-index`'s refusal.
pub fn checkRuleFrontmatter(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    var rules = root.openDir(io, ".agents/rules", .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, ".agents/rules: failed to open for frontmatter check with {s}", .{@errorName(err)});
        return;
    };
    defer rules.close(io);

    const agents_md = root.readFileAlloc(io, "AGENTS.md", gpa, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "AGENTS.md: failed to read for the resident budget with {s}", .{@errorName(err)});
        return;
    };
    var resident_bytes: usize = agents_md.len;
    gpa.free(agents_md);

    var walker = try rules.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.findScalar(u8, entry.path, '/') != null) continue;
        if (!std.mem.endsWith(u8, entry.path, ".md")) continue;

        const contents = rules.readFileAlloc(io, entry.path, gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, ".agents/rules/{s}: failed to read for frontmatter check with {s}", .{ entry.path, @errorName(err) });
            continue;
        };
        defer gpa.free(contents);

        const frontmatter = frontmatterBlock(contents) orelse continue;
        switch (rulePaths(frontmatter)) {
            .absent => resident_bytes += contents.len,
            .listed => {},
            .malformed => try appendViolation(gpa, violations, ".agents/rules/{s}: `paths:` must be a list of double-quoted globs, one `- \"glob\"` per line", .{entry.path}),
        }
    }
    if (resident_bytes > resident_budget_bytes) {
        try appendViolation(gpa, violations, "AGENTS.md + rules without `paths:`: {d} bytes resident in every session, over the {d}-byte budget; scope a rule, move a procedure to a skill, or compress", .{ resident_bytes, resident_budget_bytes });
    }
}

const RulePaths = enum { absent, listed, malformed };

/// Claude Code routes `.claude/rules` by a `paths:` YAML list. Each item is
/// double-quoted because a bare leading `*` is a YAML alias.
fn rulePaths(frontmatter: []const u8) RulePaths {
    var lines = std.mem.splitScalar(u8, frontmatter, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "paths:")) continue;
        if (std.mem.trim(u8, line["paths:".len..], " \t\r").len != 0) return .malformed;
        var count: usize = 0;
        while (lines.next()) |item_line| {
            const item = std.mem.trim(u8, item_line, " \t\r");
            if (!std.mem.startsWith(u8, item, "- ")) break;
            const quoted = std.mem.trim(u8, item[2..], " \t");
            if (quoted.len <= 2 or quoted[0] != '"' or quoted[quoted.len - 1] != '"') return .malformed;
            count += 1;
        }
        return if (count == 0) .malformed else .listed;
    }
    return .absent;
}

/// Returns the YAML frontmatter body when `contents` opens with a `---` block,
/// or null when there is no frontmatter at all.
fn frontmatterBlock(contents: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, contents, "---\n")) return null;
    const rest = contents["---\n".len..];
    const end = std.mem.find(u8, rest, "\n---") orelse return null;
    return rest[0..end];
}

/// Returns the trimmed, unquoted value of the first frontmatter line that
/// starts with `key` (the key includes its trailing colon), or null.
fn frontmatterValue(frontmatter: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, frontmatter, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, key)) continue;
        const raw = std.mem.trim(u8, trimmed[key.len..], " \t\r");
        return std.mem.trim(u8, raw, "\"'");
    }
    return null;
}

test "frontmatterBlock and frontmatterValue parse a skill header" {
    const fm = frontmatterBlock("---\nname: \"work\"\ndescription: x\n---\n\n# Body\n").?;
    try std.testing.expectEqualStrings("work", frontmatterValue(fm, "name:").?);
    try std.testing.expect(frontmatterValue(fm, "paths:") == null);

    // No frontmatter at all, and an unterminated block, both report null.
    try std.testing.expect(frontmatterBlock("# Body only\n") == null);
    try std.testing.expect(frontmatterBlock("---\ndescription: x\n") == null);
}

test "rulePaths tells a scoped rule from a resident one and refuses an unreadable list" {
    try std.testing.expectEqual(.listed, rulePaths("description: x\npaths:\n  - \"**/*.md\"\n  - \"src/**/*.zig\""));
    try std.testing.expectEqual(.absent, rulePaths("description: x"));
    try std.testing.expectEqual(.malformed, rulePaths("paths:\n  - **/*.md"));
    try std.testing.expectEqual(.malformed, rulePaths("paths: \"**/*.md\""));
    try std.testing.expectEqual(.malformed, rulePaths("paths:\ndescription: x"));
}
