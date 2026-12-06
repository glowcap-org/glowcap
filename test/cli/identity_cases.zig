//! The identity seed on disk: owner-only state, a whole write, and a load
//! that tightens an exposed seed or names the remedy for a broken one.
const std = @import("std");
const Runtime = @import("runtime_fixture.zig").Runtime;
const cli = @import("cli");
const glowcap = @import("glowcap");
const Scratch = @import("state_fixture.zig").Scratch;

const Io = std.Io;

fn modeOf(io: Io, path: []const u8) !std.posix.mode_t {
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    return stat.permissions.toMode() & 0o777;
}

/// Set `path`'s mode exactly, whatever the umask took away at creation.
fn chmod(path: []const u8, mode: std.posix.mode_t) !void {
    var z: [Io.Dir.max_path_bytes]u8 = undefined;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    if (std.os.linux.chmod(@ptrCast(&z), mode) != 0) return error.ChmodFailed;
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
    // The umask may narrow the mode at creation, so set the one this case needs.
    try chmod(state, 0o750);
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
    try chmod(id_path, 0o644);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), try modeOf(io, id_path));

    cli.log.test_capture.reset();
    _ = try cli.identity.load(io, id_path);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(io, id_path));
    const said = cli.log.test_capture.captured();
    try std.testing.expect(std.mem.find(u8, said, id_path) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "\n"));
}

test "the context wipes the secret it holds when it ends" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const seed: [cli.identity.seed_bytes]u8 = @splat(9);
    var c: cli.ctx.Ctx = .{
        .io = runtime.io(),
        .gpa = gpa,
        .environ = &runtime.environ,
        .secret = glowcap.foundation.crypto.SecretKey.fromSeed(seed),
    };
    // A verb borrows the one copy the context wipes, never a copy of its own.
    const held = try c.identity();
    try std.testing.expect(held == &c.secret.?);
    c.deinit();
    try std.testing.expect(c.secret == null);
    try std.testing.expect(std.mem.find(u8, std.mem.asBytes(&c.secret), &seed) == null);
}

test "a seed that cannot be made private names its path and the mode to give it" {
    var buf: [512]u8 = undefined;
    const path = "/mnt/ro/glowcap/identity";
    const said = cli.identity.describeFailure(&buf, error.IdentityExposed, path);
    try std.testing.expect(std.mem.find(u8, said, path) != null);
    try std.testing.expect(std.mem.find(u8, said, "0600") != null);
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

    try std.testing.expectError(error.IdentityCorrupt, cli.identity.load(io, id_path));
    // The state owner says it, once, and the verb exits as an identity problem.
    var c: cli.ctx.Ctx = .{ .io = io, .gpa = gpa, .environ = &runtime.environ };
    defer c.deinit();
    @memcpy(c.identity_path_buf[0..id_path.len], id_path);
    c.identity_path = c.identity_path_buf[0..id_path.len];
    cli.log.test_capture.reset();
    const refused = c.loadPublicKey();
    try std.testing.expectError(error.IdentityRefused, refused);
    try std.testing.expectEqual(cli.exit_codes.identity, cli.ctx.identityExit(error.IdentityRefused));
    const said = cli.log.test_capture.captured();
    try std.testing.expect(std.mem.find(u8, said, id_path) != null);
    try std.testing.expect(std.mem.find(u8, said, "glowcap init") != null);
}

fn isEmptyDir(io: Io, path: []const u8) !bool {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    return (try it.next(io)) == null;
}

test "info and identity on an empty state path create nothing" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "identity-read-only");
    defer scratch.deinit();
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "state/identity");

    // `identity` refuses with the way to make one.
    {
        var c: cli.ctx.Ctx = .{ .io = io, .gpa = gpa, .environ = &runtime.environ };
        defer c.deinit();
        cli.log.test_capture.reset();
        const code = try cli.cmd.dispatch(&cli.tree.root, &c, &.{ "--identity", id_path, "identity" });
        try std.testing.expectEqual(cli.exit_codes.identity, code);
        try std.testing.expect(std.mem.find(u8, cli.log.test_capture.captured(), "glowcap init") != null);
    }
    try std.testing.expect(try isEmptyDir(io, scratch.path));

    // `info` says there is none, in both shapes, and keeps its other fields.
    for ([_][]const u8{ "--json", "--plain" }) |shape| {
        var c: cli.ctx.Ctx = .{ .io = io, .gpa = gpa, .environ = &runtime.environ };
        defer c.deinit();
        cli.argv.test_stdout_capture.reset();
        const code = try cli.cmd.dispatch(&cli.tree.root, &c, &.{ "--identity", id_path, shape, "ocapn", "info" });
        try std.testing.expectEqual(cli.exit_codes.ok, code);
        const out = cli.argv.test_stdout_capture.captured();
        const none = if (c.json == .json) "\"identity\":null" else "identity: none";
        try std.testing.expect(std.mem.find(u8, out, none) != null);
        try std.testing.expect(std.mem.find(u8, out, "front") != null);
        try std.testing.expect(std.mem.find(u8, out, id_path) != null);
        if (c.json != .json) try std.testing.expect(std.mem.find(u8, out, "glowcap init") != null);
    }
    try std.testing.expect(try isEmptyDir(io, scratch.path));
}
