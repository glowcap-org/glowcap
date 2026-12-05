//! The MCP server's stdin reader and its serve loop: whole lines, a refused
//! oversized line, a wait that ends on its deadline, on input, or on a stop
//! signal, a long call that keeps its session, and `glowcap mcp` exiting on
//! idle.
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

fn expectLine(want: []const u8, got: cli.mcp_stdin_lines.Next) !void {
    const line = switch (got) {
        .line => |line| line,
        else => {
            std.debug.print("want a line, got {t}\n", .{got});
            return error.TestExpectedLine;
        },
    };
    defer gpa.free(line);
    try std.testing.expectEqualStrings(want, line);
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

    try expectLine("{\"a\":1}", try lines.next(gpa, null));
    try std.testing.expectError(error.MessageTooLong, lines.next(gpa, null));
    try expectLine("{\"b\":2}", try lines.next(gpa, null));
    try std.testing.expect(try lines.next(gpa, null) == .end);
}

test "a wait on a silent client ends when its deadline passes" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    cli.signals.resetForTest();

    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    var buf: [64]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .buf = &buf };

    const bound = wait.deadlineAfter(io, wait.default_deadline_ms);
    const start = cli.clock.nowMs();
    try std.testing.expect(try lines.next(gpa, start + 100) == .deadline);
    try std.testing.expect(cli.clock.nowMs() - start >= 100);
    try std.testing.expect(!wait.expired(io, bound));
}

test "a line that arrives before the deadline is returned" {
    cli.signals.resetForTest();
    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    var buf: [64]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .buf = &buf };

    try send(fds[1], "{\"id\":1}\n");
    try expectLine("{\"id\":1}", try lines.next(gpa, cli.clock.nowMs() + wait.default_deadline_ms));
}

/// Deliver SIGTERM to the thread `tid` after a pause, the way a stop reaches
/// a server waiting on its client.
const Terminator = struct {
    fn run(io: std.Io, tid: std.os.linux.pid_t) void {
        // tolerant: a refused sleep only signals sooner.
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
        _ = std.os.linux.tgkill(std.os.linux.getpid(), tid, .TERM);
    }
};

test "a stop signal ends the wait on a client that holds stdin open and says nothing" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    cli.signals.install();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();

    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    var buf: [64]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .buf = &buf };

    // The deadline only bounds a lost signal: the stop must end the wait first.
    const bound = wait.deadlineAfter(io, wait.default_deadline_ms);
    var terminator = try io.concurrent(Terminator.run, .{ io, std.os.linux.gettid() });
    defer terminator.await(io);
    try std.testing.expect(try lines.next(gpa, cli.clock.nowMs() + wait.default_deadline_ms) == .stopped);
    try std.testing.expect(!wait.expired(io, bound));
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

/// Run `glowcap mcp --idle-ms 100` on `stdin` to its exit, bounded by the
/// default test deadline.
fn runMcpToIdleExit(runtime: *Runtime, stdin: std.posix.fd_t) !void {
    const io = runtime.io();
    cli.mcp.test_stdin.fd = stdin;
    defer cli.mcp.test_stdin.fd = null;
    var c: cli.ctx.Ctx = .{ .io = io, .gpa = gpa, .environ = &runtime.environ };
    defer c.deinit();
    const deadline = wait.deadlineAfter(io, wait.default_deadline_ms);
    const code = try cli.cmd.dispatch(&cli.tree.root, &c, &.{ "mcp", "--idle-ms", "100" });
    try std.testing.expectEqual(cli.exit_codes.ok, code);
    try std.testing.expect(!wait.expired(io, deadline));
}

test "glowcap mcp exits 0 on idle while its client holds stdin open and says nothing" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();
    cli.argv.test_stdout_capture.reset();

    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    try runMcpToIdleExit(&runtime, fds[0]);
    try std.testing.expectEqualStrings("", cli.argv.test_stdout_capture.captured());
}

test "glowcap mcp answers initialize and then exits 0 on idle" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();
    cli.argv.test_stdout_capture.reset();

    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    try send(fds[1], "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n");
    try runMcpToIdleExit(&runtime, fds[0]);
    const said = cli.argv.test_stdout_capture.captured();
    try std.testing.expect(std.mem.startsWith(u8, said, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"protocolVersion\":\"2025-06-18\""));
    try std.testing.expect(std.mem.endsWith(u8, said, "}\n"));
}
