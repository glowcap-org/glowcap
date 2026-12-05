//! The identity seed on disk: owner-only state, a whole write, and a load
//! that tightens an exposed seed or names the remedy for a broken one.
const std = @import("std");
const Runtime = @import("runtime_fixture.zig").Runtime;
const cli = @import("cli");

const Io = std.Io;

/// A fresh directory under /tmp for one case, removed again by `deinit`.
const Scratch = struct {
    io: Io,
    buf: [Io.Dir.max_path_bytes]u8 = undefined,
    path: []const u8 = "",

    fn init(self: *Scratch, io: Io, comptime name: []const u8) !void {
        self.io = io;
        self.path = try std.mem.print(&self.buf, "/tmp/glowcap-cli-" ++ name ++ "-{d}", .{std.os.linux.getpid()});
        // tolerant: a missing directory, or a stale one a prior run left, is all that is lost, and each case starts from what remains.
        Io.Dir.cwd().deleteTree(io, self.path) catch {};
        try Io.Dir.cwd().createDirPath(io, self.path);
    }

    fn deinit(self: *Scratch) void {
        // tolerant: a leftover directory in /tmp is all that is lost, and the next run clears it first.
        Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
    }

    fn join(self: *const Scratch, buf: []u8, leaf: []const u8) ![]const u8 {
        return std.mem.print(buf, "{s}/{s}", .{ self.path, leaf });
    }
};

fn modeOf(io: Io, path: []const u8) !std.posix.mode_t {
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    return stat.permissions.toMode() & 0o777;
}

test "a fresh identity, its state directory, and its lock are owner-only" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "identity-fresh");
    defer scratch.deinit();

    var state_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const state = try scratch.join(&state_buf, "state");
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "state/identity");
    var lock_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const lock_path = try scratch.join(&lock_buf, "state/lock");

    var guard = try cli.state_lock.tryAcquireForIdentity(io, id_path);
    defer guard.deinit();
    _ = try cli.identity.mint(io, id_path);

    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), try modeOf(io, state));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(io, lock_path));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(io, id_path));
    try std.testing.expectEqual(@as(u64, cli.identity.seed_bytes), (try Io.Dir.cwd().statFile(io, id_path, .{})).size);
    // A second mint never overwrites the first.
    try std.testing.expectError(error.PathAlreadyExists, cli.identity.mint(io, id_path));
}

test "a state directory the user made keeps its mode" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "identity-own-dir");
    defer scratch.deinit();

    var state_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const state = try scratch.join(&state_buf, "state");
    try Io.Dir.cwd().createDir(io, state, .fromMode(0o750));
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "state/identity");
    _ = try cli.identity.mint(io, id_path);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o750), try modeOf(io, state));
}

test "an identity readable by others is tightened to its owner on load" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "identity-exposed");
    defer scratch.deinit();

    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "identity");
    const seed: [cli.identity.seed_bytes]u8 = @splat(9);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = id_path, .data = &seed, .flags = .{ .permissions = .fromMode(0o644) } });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), try modeOf(io, id_path));

    cli.log.test_capture.reset();
    _ = try cli.identity.load(io, id_path);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(io, id_path));
    const said = cli.log.test_capture.captured();
    try std.testing.expect(std.mem.find(u8, said, id_path) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "\n"));
}

test "an empty identity names its path and the way to make a new one" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "identity-empty");
    defer scratch.deinit();

    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "identity");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = id_path, .data = "", .flags = .{ .permissions = .fromMode(0o600) } });

    cli.log.test_capture.reset();
    try std.testing.expectError(error.IdentityCorrupt, cli.identity.load(io, id_path));
    try std.testing.expectEqual(cli.exit_codes.identity, cli.identity.mapLoadError(error.IdentityCorrupt));
    const said = cli.log.test_capture.captured();
    try std.testing.expect(std.mem.find(u8, said, id_path) != null);
    try std.testing.expect(std.mem.find(u8, said, "glowcap init") != null);
}
