//! Install a complete product as an immutable generation and select it on PATH.
//! Existing generations stay in place for running processes and rollback.
const std = @import("std");
const ctx_mod = @import("../ctx.zig");
const Ctx = ctx_mod.Ctx;
const types = @import("../cmd/types.zig");
const paths = @import("../operability/path_io.zig");
const installation = @import("../operability/installation.zig");
pub const manifest = @import("manifest.zig");
const log = @import("../operability/log.zig");
const Io = std.Io;

pub const command: types.Command = .{
    .name = "install",
    .short_help = "Install this complete product into a prefix and keep previous versions",
    .inherit_flags = false,
    .flags = &.{.{ .long = "prefix", .help = "Installation prefix (default $HOME/.local)", .kind = .string_flag }},
    .run = run,
};

fn run(ctx: *Ctx, parsed: *types.Parsed) !u8 {
    // `interruptible` waits on the stop latch, so the descriptor is not kept.
    _ = ctx.installStop() catch |err| return ctx_mod.stopExit(err);
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    const destination = parsed.flagString("prefix") orelse blk: {
        const home = ctx.environ.get("HOME") orelse "";
        if (home.len == 0) {
            log.err(ctx.io, "HOME is unset or empty, so install has no default prefix. Pass --prefix <dir>", .{});
            return error.Usage;
        }
        break :blk try std.Io.Dir.path.join(gpa, &.{ home, ".local" });
    };
    const root = try installation.prefix(ctx);
    defer ctx.gpa.free(root);
    var failure: Failure = .{ .path = root };
    const selected = @import("../operability/signals.zig").interruptible([]const u8, ctx.io, install, .{ ctx.io, gpa, root, destination, &failure }) catch |err| {
        var buf: [1024]u8 = undefined;
        log.err(ctx.io, "{s}", .{describeFailure(&buf, err, failure.path)});
        return 1;
    };
    try @import("../argv.zig").writeStdout(ctx.io, try gpa.print("Installed {s}\nAdd {s} to PATH. Previous versions remain under {s}/lib/glowcap.\n", .{ selected, std.Io.Dir.path.dirname(selected).?, destination }));
    return 0;
}

/// The path an installation failure is about: the product, the selected
/// link, or an installed version. `install` moves it as it goes.
pub const Failure = struct { path: []const u8 };

/// One sentence naming the cause and `path`, one next action, and the
/// promise every refusal keeps.
pub fn describeFailure(buf: []u8, err: anyerror, path: []const u8) []const u8 {
    const kept = ". Existing installations were not replaced";
    return switch (err) {
        error.UnmanagedExecutable => log.renderBounded(buf, "{s} exists and is not a link glowcap install made. Move it aside, or pass --prefix to install elsewhere" ++ kept, .{path}),
        error.IncompleteProduct => log.renderBounded(buf, "the product at {s} lists no executable bin/glowcap. Install from a complete release archive or build output" ++ kept, .{path}),
        error.InvalidProductPermissions => log.renderBounded(buf, "a file in the product at {s} has an executable bit its manifest does not record. Extract or build the product again, then install again" ++ kept, .{path}),
        error.ProductChecksumMismatch, error.InvalidProductMember => log.renderBounded(buf, "a file in the product at {s} does not match its manifest. Extract or build the product again, then install again" ++ kept, .{path}),
        error.InstalledGenerationChanged => log.renderBounded(buf, "the installed version at {s} no longer matches its manifest. Remove {s}, then install again" ++ kept, .{ path, path }),
        // `path` is the product, the selected link, or an installed version,
        // so the sentence names it without calling it any one of them.
        else => log.renderBounded(buf, "install stopped at {s}: {s}" ++ kept, .{ path, @errorName(err) }),
    };
}

pub fn install(io: Io, gpa: std.mem.Allocator, source: []const u8, destination: []const u8, failure: *Failure) ![]const u8 {
    failure.path = source;
    const cwd = Io.Dir.cwd();
    const current = try std.process.currentPathAlloc(io, gpa);
    const root = try std.Io.Dir.path.resolve(gpa, &.{ current, destination });
    const managed = try std.Io.Dir.path.join(gpa, &.{ root, "lib/glowcap" });
    const link = try std.Io.Dir.path.join(gpa, &.{ root, "bin/glowcap" });
    const input = try cwd.openDir(io, source, .{});
    defer input.close(io);
    const bytes = try input.readFileAlloc(io, manifest.filename, gpa, .limited(4 * 1024 * 1024));
    const entries = try manifest.parse(gpa, bytes);
    const id = manifest.identity(bytes);
    const generation = try std.Io.Dir.path.join(gpa, &.{ managed, &id });
    try paths.ensureDirPath(io, managed, .default_dir);
    var lock = try @import("../operability/state_lock.zig").tryAcquire(io, managed);
    defer lock.deinit();
    failure.path = link;
    try refuseForeignLink(io, link);
    if (cwd.openDir(io, generation, .{})) |existing| {
        defer existing.close(io);
        failure.path = generation;
        verifyInstalled(io, gpa, existing, bytes, entries) catch |err| switch (err) {
            error.ProductChecksumMismatch, error.InvalidProductPermissions, error.InvalidProductMember, error.FileNotFound => return error.InstalledGenerationChanged,
            else => return err,
        };
    } else |err| switch (err) {
        error.FileNotFound => {
            failure.path = source;
            var random: [16]u8 = undefined;
            try io.randomSecure(&random);
            const stage = try gpa.print("{s}/.install-{s}", .{ managed, std.fmt.bytesToHex(random, .lower) });
            try cwd.createDir(io, stage, .fromMode(0o755));
            defer cwd.deleteTree(io, stage) catch |cleanup_err| {
                log.err(io, "could not remove temporary installation {s}: {s}", .{ stage, @errorName(cleanup_err) });
            };
            const output = try cwd.openDir(io, stage, .{});
            defer output.close(io);
            try copyVerified(io, input, output, bytes, entries);
            try cwd.renamePreserve(stage, cwd, generation, io);
        },
        else => return err,
    }
    failure.path = link;
    try paths.ensureParentDir(io, link, .default_dir);
    try refuseForeignLink(io, link);
    const target = try gpa.print("../lib/glowcap/{s}/bin/glowcap", .{id});
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const pending = try gpa.print("{s}/bin/.glowcap-{s}", .{ root, std.fmt.bytesToHex(random, .lower) });
    try cwd.symLink(io, target, pending, .{});
    defer cwd.deleteFile(io, pending) catch |err| {
        if (err != error.FileNotFound) log.err(io, "could not remove temporary selection {s}: {s}", .{ pending, @errorName(err) });
    };
    try cwd.rename(pending, cwd, link, io);
    return link;
}

/// An installed version is named by its manifest's hash, so its receipt and
/// every file must still match that manifest.
fn verifyInstalled(io: Io, gpa: std.mem.Allocator, existing: Io.Dir, bytes: []const u8, entries: []const manifest.Entry) !void {
    const receipt = try existing.readFileAlloc(io, manifest.filename, gpa, .limited(4 * 1024 * 1024));
    if (!std.mem.eql(u8, receipt, bytes)) return error.ProductChecksumMismatch;
    for (entries) |entry| try manifest.verify(io, existing, entry);
}

/// Copy only the recorded product files into a caller-owned empty directory.
/// Image construction uses the same verification as host installation, so
/// extra build files never become runtime payload and concurrent rebuilds can
/// only fail verification, never produce a silently mixed image.
pub fn snapshot(io: Io, gpa: std.mem.Allocator, source: []const u8, output: Io.Dir) !void {
    const input = try Io.Dir.cwd().openDir(io, source, .{});
    defer input.close(io);
    const bytes = try input.readFileAlloc(io, manifest.filename, gpa, .limited(4 * 1024 * 1024));
    const entries = try manifest.parse(gpa, bytes);
    try copyVerified(io, input, output, bytes, entries);
}

fn copyVerified(io: Io, input: Io.Dir, output: Io.Dir, bytes: []const u8, entries: []const manifest.Entry) !void {
    for (entries) |entry| {
        const stat = try input.statFile(io, entry.path, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.InvalidProductMember;
        if (manifest.isExecutable(stat.permissions) != entry.executable) return error.InvalidProductPermissions;
        try input.copyFile(entry.path, output, entry.path, io, .{
            .make_path = true,
            .replace = false,
            .permissions = .fromMode(if (entry.executable) 0o755 else 0o644),
        });
        try manifest.verify(io, output, entry);
    }
    try output.createDirPath(io, "share/glowcap");
    const receipt = try output.createFile(io, manifest.filename, .{ .exclusive = true, .permissions = .fromMode(0o644) });
    defer receipt.close(io);
    try receipt.writeStreamingAll(io, bytes);
}

fn refuseForeignLink(io: Io, path: []const u8) !void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().readLink(io, path, &buf) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return error.UnmanagedExecutable,
    };
    const target = buf[0..n];
    const start = "../lib/glowcap/";
    const end = "/bin/glowcap";
    if (target.len != start.len + 64 + end.len or !std.mem.startsWith(u8, target, start) or
        !std.mem.endsWith(u8, target, end)) return error.UnmanagedExecutable;
    for (target[start.len .. start.len + 64]) |c| if (!std.ascii.isHex(c)) return error.UnmanagedExecutable;
}
