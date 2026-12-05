//! What `glowcap install` says when it refuses: the cause, the path it is
//! about, and one next action, with existing installations untouched.
const std = @import("std");
const Runtime = @import("runtime_fixture.zig").Runtime;
const cli = @import("cli");
const Scratch = @import("state_fixture.zig").Scratch;

const Io = std.Io;
const product = cli.product_install;
const manifest = product.manifest;

/// A product at `<scratch>/<leaf>` whose manifest records one bin/glowcap.
/// `listed_executable` is what the manifest says, `mode` what the file has.
fn writeProduct(io: Io, gpa: std.mem.Allocator, scratch: *const Scratch, leaf: []const u8, listed_executable: bool, mode: std.posix.mode_t) ![]const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try gpa.dupe(u8, try scratch.join(&buf, leaf));
    errdefer gpa.free(root);
    var dir = try Io.Dir.cwd().createDirPathOpen(io, root, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "bin");
    try dir.createDirPath(io, "share/glowcap");
    try dir.writeFile(io, .{ .sub_path = "bin/glowcap", .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(mode) } });
    var line: [manifest.max_line_len]u8 = undefined;
    const entry = try manifest.formatEntry(&line, .{
        .path = "bin/glowcap",
        .digest = try manifest.digestFile(io, dir, "bin/glowcap"),
        .executable = listed_executable,
    });
    try dir.writeFile(io, .{ .sub_path = manifest.filename, .data = entry });
    return root;
}

fn expectRefusal(gpa: std.mem.Allocator, io: Io, source: []const u8, prefix: []const u8, expected: anyerror, needles: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var failure: product.Failure = .{ .path = source };
    try std.testing.expectError(expected, product.install(io, arena.allocator(), source, prefix, &failure));
    var buf: [1024]u8 = undefined;
    const said = product.describeFailure(&buf, expected, failure.path);
    for (needles) |needle| {
        if (std.mem.find(u8, said, needle) == null) {
            std.debug.print("missing \"{s}\" in: {s}\n", .{ needle, said });
            return error.TestExpectedMessage;
        }
    }
    try std.testing.expect(std.mem.endsWith(u8, said, "Existing installations were not replaced"));
}

test "an install failure with no named cause names the path it stopped at" {
    var buf: [1024]u8 = undefined;
    const link = "/home/u/.local/bin/glowcap";
    const said = product.describeFailure(&buf, error.AccessDenied, link);
    try std.testing.expectEqualStrings("install stopped at /home/u/.local/bin/glowcap: AccessDenied. Existing installations were not replaced", said);
}

test "install refusals name their path and one next action" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "install-refusals");
    defer scratch.deinit();
    var prefix_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const prefix = try scratch.join(&prefix_buf, "prefix");

    // A product whose manifest names no executable entry point.
    {
        const source = try writeProduct(io, gpa, &scratch, "incomplete", false, 0o644);
        defer gpa.free(source);
        try expectRefusal(gpa, io, source, prefix, error.IncompleteProduct, &.{ source, "bin/glowcap" });
    }
    // A product file whose mode disagrees with its manifest.
    {
        const source = try writeProduct(io, gpa, &scratch, "mode", true, 0o644);
        defer gpa.free(source);
        try expectRefusal(gpa, io, source, prefix, error.InvalidProductPermissions, &.{ source, "again" });
    }
    // A product file changed after its manifest was written.
    const source = try writeProduct(io, gpa, &scratch, "product", true, 0o755);
    defer gpa.free(source);
    {
        var dir = try Io.Dir.cwd().openDir(io, source, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "bin/glowcap", .data = "#!/bin/sh\nexit 1\n" });
        try expectRefusal(gpa, io, source, prefix, error.ProductChecksumMismatch, &.{ source, "again" });
        try dir.writeFile(io, .{ .sub_path = "bin/glowcap", .data = "#!/bin/sh\n" });
    }

    // A file at the selected path that this installer did not link.
    {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const foreign = try scratch.join(&buf, "foreign");
        var link_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const link = try scratch.join(&link_buf, "foreign/bin/glowcap");
        try Io.Dir.cwd().createDirPath(io, try scratch.join(&buf, "foreign/bin"));
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = link, .data = "mine" });
        try expectRefusal(gpa, io, source, foreign, error.UnmanagedExecutable, &.{ link, "--prefix" });
    }

    // An installed version whose files changed since it was installed.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var failure: product.Failure = .{ .path = source };
        _ = try product.install(io, arena.allocator(), source, prefix, &failure);
        var dir = try Io.Dir.cwd().openDir(io, source, .{});
        defer dir.close(io);
        const bytes = try dir.readFileAlloc(io, manifest.filename, arena.allocator(), .limited(4096));
        const id = manifest.identity(bytes);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const generation = try std.mem.print(&buf, "{s}/lib/glowcap/{s}", .{ prefix, &id });
        var installed = try Io.Dir.cwd().openDir(io, generation, .{});
        defer installed.close(io);
        try installed.writeFile(io, .{ .sub_path = "bin/glowcap", .data = "#!/bin/sh\nexit 1\n" });
        try expectRefusal(gpa, io, source, prefix, error.InstalledGenerationChanged, &.{ generation, "Remove" });
    }
}

test "install with no HOME and no --prefix says to pass --prefix" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    for ([_]?[]const u8{ null, "" }) |home| {
        if (home) |value| try runtime.environ.put("HOME", value) else _ = runtime.environ.swapRemove("HOME");
        var c: cli.ctx.Ctx = .{ .io = runtime.io(), .gpa = gpa, .environ = &runtime.environ };
        defer c.deinit();
        cli.log.test_capture.reset();
        try std.testing.expectEqual(cli.exit_codes.usage, try cli.cmd.dispatch(&cli.tree.root, &c, &.{"install"}));
        try std.testing.expect(std.mem.find(u8, cli.log.test_capture.captured(), "HOME is unset or empty, so install has no default prefix. Pass --prefix") != null);
    }
}
