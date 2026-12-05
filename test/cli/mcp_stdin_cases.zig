//! The MCP server's stdin reader: whole lines, a refused oversized line, and
//! a stop that ends a wait on a client that says nothing.
const std = @import("std");
const cli = @import("cli");
const wait = @import("support_wait");
const Runtime = @import("runtime_fixture.zig").Runtime;

const Lines = cli.mcp_stdin_lines.Lines;
const gpa = std.testing.allocator;

fn pipe() ![2]std.posix.fd_t {
    var fds: [2]i32 = undefined;
    if (std.os.linux.pipe(&fds) != 0) return error.PipeFailed;
    return fds;
}

fn close(fd: std.posix.fd_t) void {
    _ = std.os.linux.close(fd);
}

fn send(fd: std.posix.fd_t, bytes: []const u8) !void {
    if (std.os.linux.write(fd, bytes.ptr, bytes.len) != bytes.len) return error.ShortWrite;
}

test "lines arrive whole, blank lines are skipped, and an oversized one is refused" {
    const fds = try pipe();
    defer close(fds[0]);
    var buf: [16]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .buf = &buf };

    try send(fds[1], "{\"a\":1}\r\n\n  \n");
    try send(fds[1], "this line is far too long\n{\"b\"");
    try send(fds[1], ":2}\n");
    close(fds[1]);

    const first = (try lines.next(gpa)).?;
    defer gpa.free(first);
    try std.testing.expectEqualStrings("{\"a\":1}", first);
    try std.testing.expectError(error.MessageTooLong, lines.next(gpa));
    const second = (try lines.next(gpa)).?;
    defer gpa.free(second);
    try std.testing.expectEqualStrings("{\"b\":2}", second);
    try std.testing.expect(try lines.next(gpa) == null);
}

const Stopper = struct {
    fn run(io: std.Io) void {
        // tolerant: a refused sleep only stops sooner.
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
        cli.signals.requestStop();
    }
};

test "a stop ends the wait on a client that holds stdin open and says nothing" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();

    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    var buf: [64]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .buf = &buf };

    const deadline = wait.deadlineAfter(io, wait.default_deadline_ms);
    var stopper = try io.concurrent(Stopper.run, .{io});
    defer stopper.await(io);
    try std.testing.expect(try lines.next(gpa) == null);
    try std.testing.expect(!wait.expired(io, deadline));
}

/// An answer that takes three idle bounds, the shape of a long tool call.
const SlowAnswerer = struct {
    const idle_ms = 100;

    io: std.Io,
    answered: usize = 0,

    pub fn answer(self: *SlowAnswerer, ctx: *cli.ctx.Ctx, body: []const u8) !void {
        _ = ctx;
        _ = body;
        try std.Io.sleep(self.io, .fromMilliseconds(3 * idle_ms), .awake);
        self.answered += 1;
    }
};

test "a call that outlasts the idle bound keeps the session for the next request" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();

    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    var buf: [64]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .buf = &buf };
    // The client sends its second request while the first is answered, then
    // holds stdin open and says nothing.
    try send(fds[1], "{\"id\":1}\n{\"id\":2}\n");

    var c: cli.ctx.Ctx = .{ .io = io, .gpa = gpa, .environ = &runtime.environ, .front = .mcp };
    defer c.deinit();
    var slow: SlowAnswerer = .{ .io = io };
    const deadline = wait.deadlineAfter(io, wait.default_deadline_ms);
    try cli.mcp.serveLines(&c, &lines, .{ .idle_ms = SlowAnswerer.idle_ms, .max_session_ms = 0 }, &slow);
    try std.testing.expectEqual(@as(usize, 2), slow.answered);
    try std.testing.expect(!wait.expired(io, deadline));
}
