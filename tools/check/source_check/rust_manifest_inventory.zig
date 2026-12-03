//! Every first-party Rust crate is formatted, linted, and locked.
//!
//! `bindings_steps.zig` holds the manifests `bindings-fmt-check` and
//! `rust-lint` run over in `rust_manifests`. A crate missing from that list
//! is formatted and linted by nobody, while its manifest still declares the
//! lint floor it is never held to. This rule finds each manifest the tree
//! carries and requires the list to name it, unless a workspace manifest above
//! it already covers it as a member.
//!
//! Each of those crates also keeps a `Cargo.lock` beside its manifest. Without
//! one, every build resolves the graph again under the week's publish-age
//! hold in `.cargo/config.toml`. A yank of every version old enough to pass
//! that hold then leaves no version to pick, and the build fails until the
//! fixed release is a week old.

const std = @import("std");
const source_tree = @import("source_tree.zig");
const text_match = @import("text_match.zig");
const violation_log = @import("violation_log.zig");

const list_file = "tools/build/bindings_steps.zig";
const list_marker = "const rust_manifests = [_][]const u8{";
/// Where first-party Rust lives.
const roots = [_][]const u8{ "apps", "bindings", "bench", "transports", "test" };

fn isManifest(path: []const u8) bool {
    return std.mem.eql(u8, std.Io.Dir.path.basename(path), "Cargo.toml");
}

/// The manifests in `manifests` that `list` must name: each one no workspace
/// manifest above it covers. `workspaces[i]` says whether `manifests[i]`
/// declares a workspace.
fn uncovered(manifest: []const u8, manifests: []const []const u8, workspaces: []const bool) bool {
    const dir = std.Io.Dir.path.dirname(manifest) orelse "";
    for (manifests, workspaces) |other, workspace| {
        if (!workspace or std.mem.eql(u8, other, manifest)) continue;
        const above = std.Io.Dir.path.dirname(other) orelse "";
        if (dir.len > above.len and std.mem.startsWith(u8, dir, above) and dir[above.len] == '/') return false;
    }
    return true;
}

fn listed(list: []const u8, manifest: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, list, at, manifest)) |hit| {
        at = hit + manifest.len;
        if (hit > 0 and list[hit - 1] == '"' and at < list.len and list[at] == '"') return true;
    }
    return false;
}

pub fn check(io: std.Io, gpa: std.mem.Allocator, root: std.Io.Dir, violations: *std.ArrayList([]const u8)) !void {
    const source = root.readFileAlloc(io, list_file, gpa, .limited(1 << 20)) catch |err| {
        try violation_log.appendViolation(gpa, violations, "{s}: cannot read it ({s})", .{ list_file, @errorName(err) });
        return;
    };
    defer gpa.free(source);
    const list = text_match.extractBraceBlock(source, list_marker) orelse {
        try violation_log.appendViolation(gpa, violations, "{s}: has no `{s}` list", .{ list_file, list_marker });
        return;
    };
    var manifests: std.ArrayList([]u8) = .empty;
    defer {
        for (manifests.items) |path| gpa.free(path);
        manifests.deinit(gpa);
    }
    for (roots) |root_path| {
        const found = try source_tree.collectSourceFiles(io, gpa, root, root_path, isManifest) orelse continue;
        defer gpa.free(found);
        try manifests.appendSlice(gpa, found);
    }
    const workspaces = try gpa.alloc(bool, manifests.items.len);
    defer gpa.free(workspaces);
    for (manifests.items, workspaces) |manifest, *workspace| {
        const contents = root.readFileAlloc(io, manifest, gpa, .limited(1 << 20)) catch |err| {
            try violation_log.appendViolation(gpa, violations, "{s}: cannot read it ({s})", .{ manifest, @errorName(err) });
            workspace.* = false;
            continue;
        };
        defer gpa.free(contents);
        workspace.* = std.mem.startsWith(u8, contents, "[workspace]") or std.mem.find(u8, contents, "\n[workspace]") != null;
    }
    for (manifests.items) |manifest| {
        if (!uncovered(manifest, manifests.items, workspaces)) continue;
        if (!listed(list, manifest)) {
            try violation_log.appendViolation(gpa, violations, "{s}: no format or lint check covers this crate; add it to `rust_manifests` in {s}", .{ manifest, list_file });
        }
        const lock = try gpa.print("{s}/Cargo.lock", .{std.Io.Dir.path.dirname(manifest) orelse "."});
        defer gpa.free(lock);
        root.access(io, lock, .{}) catch |err| switch (err) {
            error.FileNotFound => try violation_log.appendViolation(gpa, violations, "{s}: missing; run `cargo generate-lockfile --manifest-path {s}` and commit the lock", .{ lock, manifest }),
            else => try violation_log.appendViolation(gpa, violations, "{s}: cannot read it ({s})", .{ lock, @errorName(err) }),
        };
    }
}

test "a workspace covers its members and nothing beside it" {
    const manifests = [_][]const u8{ "apps/rooms/rust/Cargo.toml", "apps/rooms/rust/runtime/Cargo.toml", "apps/rooms/rustic/Cargo.toml", "bindings/rust/relay/Cargo.toml" };
    const workspaces = [_]bool{ true, false, false, false };
    try std.testing.expect(uncovered(manifests[0], &manifests, &workspaces));
    try std.testing.expect(!uncovered(manifests[1], &manifests, &workspaces));
    try std.testing.expect(uncovered(manifests[2], &manifests, &workspaces));
    try std.testing.expect(uncovered(manifests[3], &manifests, &workspaces));
}

test "only a quoted path is listed" {
    const list = "\"apps/tasks/rust/Cargo.toml\",\n// apps/tools/rust/Cargo.toml\n";
    try std.testing.expect(listed(list, "apps/tasks/rust/Cargo.toml"));
    try std.testing.expect(!listed(list, "apps/tools/rust/Cargo.toml"));
    try std.testing.expect(!listed(list, "tasks/rust/Cargo.toml"));
}
