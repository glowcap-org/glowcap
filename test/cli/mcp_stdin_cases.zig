//! The MCP server's stdin reader and its serve loop: whole lines, a refused
//! oversized line, a wait that ends on its deadline, on input, or on a stop
//! from a signal or another thread, a long call that keeps its session, and
//! `glowcap mcp` exiting on idle and on a stop.
const std = @import("std");
const cli = @import("cli");
const wait = @import("support_wait");
const descriptor_quota = @import("descriptor_quota");
const Runtime = @import("runtime_fixture.zig").Runtime;

const Lines = cli.mcp_stdin_lines.Lines;
const gpa = std.testing.allocator;

fn pipe() ![2]std.posix.fd_t {
    var fds: [2]i32 = undefined;
    if (std.os.linux.pipe(&fds) != 0) return error.PipeFailed;
    return fds;
}

fn close(fd: std.posix.fd_t) void {
    // tolerant: a failed close leaves one pipe end open until the test process exits, and a wait it should end fails on its outcome.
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
    cli.signals.resetForTest();
    const fds = try pipe();
    defer close(fds[0]);
    var buf: [16]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .stop_fd = try cli.signals.install(), .buf = &buf };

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
    var lines: Lines = .{ .fd = fds[0], .stop_fd = try cli.signals.install(), .buf = &buf };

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
    var lines: Lines = .{ .fd = fds[0], .stop_fd = try cli.signals.install(), .buf = &buf };

    try send(fds[1], "{\"id\":1}\n");
    try expectLine("{\"id\":1}", try lines.next(gpa, cli.clock.nowMs() + wait.default_deadline_ms));
}

/// How `Stopper` stops the server waiting on its client.
const Stop = enum {
    /// `signals.requestStop` on the stopper's thread.
    request,
    /// SIGTERM to the thread waiting on the client.
    signal_waiter,
    /// SIGTERM to the stopper's own thread, so the waiting thread is never
    /// interrupted.
    signal_elsewhere,
};

/// Stops a waiting server after a pause. It owns the client's write end and
/// closes it when it ends, so a stop that is lost ends the wait with the
/// input's end after the test's own deadline, and the test fails on that
/// outcome instead of hanging.
const Stopper = struct {
    const pause_ms = 100;

    how: Stop,
    waiter: std.os.linux.pid_t,
    writer: std.posix.fd_t,
    /// Set when the stop was lost and the deadline closed the client's input.
    fell_back: std.atomic.Value(bool) = .init(false),

    fn run(self: *Stopper, io: std.Io) error{SignalRefused}!void {
        defer close(self.writer);
        // tolerant: a canceled pause means the waiter already ended.
        std.Io.sleep(io, .fromMilliseconds(pause_ms), .awake) catch return;
        switch (self.how) {
            .request => cli.signals.requestStop(),
            .signal_waiter => try terminate(self.waiter),
            .signal_elsewhere => try terminate(std.os.linux.gettid()),
        }
        // tolerant: a canceled fallback means the waiter already ended.
        std.Io.sleep(io, .fromMilliseconds(wait.default_deadline_ms), .awake) catch return;
        self.fell_back.store(true, .release);
    }

    fn terminate(thread: std.os.linux.pid_t) error{SignalRefused}!void {
        const rc = std.os.linux.tgkill(std.os.linux.getpid(), thread, .TERM);
        if (std.posix.errno(rc) != .SUCCESS) return error.SignalRefused;
    }
};

test "a stop signal ends the wait on a client that holds stdin open and says nothing" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    const stop_fd = try cli.signals.install();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();

    const fds = try pipe();
    defer close(fds[0]);
    var buf: [64]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .stop_fd = stop_fd, .buf = &buf };

    var stopper: Stopper = .{ .how = .signal_waiter, .waiter = std.os.linux.gettid(), .writer = fds[1] };
    var task = try io.concurrent(Stopper.run, .{ &stopper, io });
    errdefer task.cancel(io) catch {};
    const got = try lines.next(gpa, cli.clock.nowMs() + 2 * wait.default_deadline_ms);
    try task.cancel(io);
    try std.testing.expect(got == .stopped);
}

test "a stop requested on another thread ends a wait that has no deadline" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    const stop_fd = try cli.signals.install();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();

    const fds = try pipe();
    defer close(fds[0]);
    var buf: [64]u8 = undefined;
    var lines: Lines = .{ .fd = fds[0], .stop_fd = stop_fd, .buf = &buf };

    var stopper: Stopper = .{ .how = .request, .waiter = std.os.linux.gettid(), .writer = fds[1] };
    var task = try io.concurrent(Stopper.run, .{ &stopper, io });
    errdefer task.cancel(io) catch {};
    const got = try lines.next(gpa, null);
    try task.cancel(io);
    try std.testing.expect(got == .stopped);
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
    var lines: Lines = .{ .fd = fds[0], .stop_fd = try cli.signals.install(), .buf = &buf };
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

/// Run `glowcap` with `args` on `stdin` to its exit, bounded by the default
/// test deadline, and return its exit code.
fn runMcp(runtime: *Runtime, stdin: std.posix.fd_t, args: []const []const u8) !u8 {
    const io = runtime.io();
    cli.mcp.test_stdin.fd = stdin;
    defer cli.mcp.test_stdin.fd = null;
    var c: cli.ctx.Ctx = .{ .io = io, .gpa = gpa, .environ = &runtime.environ };
    defer c.deinit();
    const deadline = wait.deadlineAfter(io, wait.default_deadline_ms);
    const code = try cli.cmd.dispatch(&cli.tree.root, &c, args);
    try std.testing.expect(!wait.expired(io, deadline));
    return code;
}

const idle_exit = [_][]const u8{ "mcp", "--idle-ms", "100" };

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
    try std.testing.expectEqual(cli.exit_codes.ok, try runMcp(&runtime, fds[0], &idle_exit));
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
    try std.testing.expectEqual(cli.exit_codes.ok, try runMcp(&runtime, fds[0], &idle_exit));
    const said = cli.argv.test_stdout_capture.captured();
    try std.testing.expect(std.mem.startsWith(u8, said, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"protocolVersion\":\"2025-06-18\""));
    try std.testing.expect(std.mem.endsWith(u8, said, "}\n"));
}

test "glowcap mcp exits 0 on a SIGTERM that another thread takes" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    // The handlers must be in place before the stopper's SIGTERM.
    _ = try cli.signals.install();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();
    cli.argv.test_stdout_capture.reset();

    const fds = try pipe();
    defer close(fds[0]);
    var stopper: Stopper = .{ .how = .signal_elsewhere, .waiter = std.os.linux.gettid(), .writer = fds[1] };
    var task = try io.concurrent(Stopper.run, .{ &stopper, io });
    errdefer task.cancel(io) catch {};
    const code = try runMcp(&runtime, fds[0], &.{"mcp"});
    try task.cancel(io);
    try std.testing.expectEqual(cli.exit_codes.ok, code);
    // The stop ended the server, not the client's input closing.
    try std.testing.expect(!stopper.fell_back.load(.acquire));
    try std.testing.expectEqualStrings("", cli.argv.test_stdout_capture.captured());
}

test "glowcap mcp refuses a cap in the environment that does not parse before it reads a message" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    cli.signals.resetForTest();
    defer cli.signals.resetForTest();

    for ([_][]const u8{ "GLOWCAP_MCP_IDLE_MS", "GLOWCAP_MCP_MAX_SESSION_MS" }) |name| {
        try runtime.environ.put(name, "soon");
        defer _ = runtime.environ.swapRemove(name);
        cli.log.test_capture.reset();
        cli.argv.test_stdout_capture.reset();
        // A client that asks once and hangs up, so a server that ignored the
        // value answers and exits instead of refusing.
        const fds = try pipe();
        defer close(fds[0]);
        try send(fds[1], "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n");
        close(fds[1]);
        try std.testing.expectEqual(cli.exit_codes.usage, try runMcp(&runtime, fds[0], &.{"mcp"}));
        const said = cli.log.test_capture.captured();
        try std.testing.expect(std.mem.find(u8, said, name) != null);
        try std.testing.expect(std.mem.find(u8, said, "soon") != null);
        try std.testing.expectEqualStrings("", cli.argv.test_stdout_capture.captured());
    }
}

test "glowcap mcp at its open-file limit refuses its stop before it reads a message" {
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);

    // The process as it starts: no stop pipe yet, so the server's install is real.
    cli.signals.uninstallForTest();
    cli.log.test_capture.reset();
    const code = code: {
        // One descriptor fits, and the stop pipe needs two.
        const quota = try descriptor_quota.Lowered.begin(1);
        defer quota.end();
        break :code try runMcp(&runtime, fds[0], &.{"mcp"});
    };
    try std.testing.expectEqual(cli.exit_codes.internal, code);
    try std.testing.expect(std.mem.find(u8, cli.log.test_capture.captured(), "open-file limit") != null);
}
