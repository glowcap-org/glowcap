//! Docker actions inherit both output streams. Queries capture only their
//! result on stdout. Private session queries suppress both output streams.
//! No shell, timer process, or contributor toolchain participates in deployment.
const std = @import("std");
const log = @import("../../../operability/log.zig");
const Io = std.Io;
const posix = std.posix;

pub const Client = struct {
    io: Io,
    gpa: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    workspace: []const u8,
    // A controller-owned writer passes the lease through stdin. A shell
    // invocation must never lend its terminal or a pipe to Docker.
    inherited_lease: bool = false,

    pub fn args(self: Client, operands: []const []const u8) ![]const []const u8 {
        return std.mem.concat(self.gpa, []const u8, &.{ &.{"docker"}, operands });
    }

    const Output = struct { term: std.process.Child.Term, stdout: []const u8 };

    pub fn capture(self: Client, operands: []const []const u8) !Output {
        return self.readOutput(operands, false, 15) catch |err| {
            log.err(self.io, "{s}: {f}", .{ @errorName(err), Command{ .operands = operands } });
            return err;
        };
    }

    /// Compose configuration can expand credentials. Never print its output.
    pub fn privateQuery(self: Client, operands: []const []const u8) ![]const u8 {
        const result = try self.readOutput(operands, true, 15);
        if (!result.term.success()) return error.DockerCommandFailed;
        return result.stdout;
    }

    /// Session operations can return bearer links even before an error. Keep
    /// both output streams private on every exit, including timeout.
    pub fn sessionResult(self: Client, operands: []const []const u8, seconds: i64) ![]const u8 {
        const result = try self.readOutput(operands, true, seconds);
        if (!result.term.success()) {
            const Report = struct { @"error": struct { class: []const u8 } };
            const report = std.json.parseFromSlice(Report, self.gpa, result.stdout, .{ .ignore_unknown_fields = true }) catch return error.MemberSessionCommandFailed;
            defer report.deinit();
            if (std.mem.eql(u8, report.value.@"error".class, "captp")) {
                log.err(self.io, "member session reported captp. Check peer reachability and verify saved routes against the trusted directory locator", .{});
                return error.MemberSessionCommandFailed;
            }
            for ([_][]const u8{ "nick-taken", "no-such-room", "room-full", "timeout", "invalid", "conflict", "storage", "uncertain", "receipt-expired" }) |known| {
                if (std.mem.eql(u8, known, report.value.@"error".class)) {
                    log.err(self.io, "member session reported {s}", .{known});
                    break;
                }
            }
            return error.MemberSessionCommandFailed;
        }
        return result.stdout;
    }

    fn readOutput(self: Client, operands: []const []const u8, private: bool, seconds: i64) !Output {
        return self.collect(try self.args(operands), private, seconds, null);
    }

    pub const plan_limit = 4096;

    /// A trusted host program receives only the selected request on stdin.
    /// Reuse the deployment deadline and child reaping for a stalled planner.
    pub fn plan(self: Client, argv: []const []const u8, input: []const u8) ![]const u8 {
        // Fit in an empty pipe even if the child never reads it.
        if (input.len > plan_limit) return error.PlannerRequestTooLarge;
        const result = try self.collect(argv, true, 60, input);
        if (!result.term.success()) return error.PlannerFailed;
        return result.stdout;
    }

    fn collect(self: Client, argv: []const []const u8, private: bool, seconds: i64, input: ?[]const u8) !Output {
        const expires = Io.Clock.awake.now(self.io).addDuration(.fromSeconds(seconds));
        var child = try std.process.spawn(self.io, .{
            .argv = argv,
            .environ_map = self.environ,
            .stdin = if (input != null) .pipe else if (self.inherited_lease) .inherit else .ignore,
            .stdout = .pipe,
            .stderr = if (private) .ignore else .inherit,
        });
        defer retire(self.io, &child);
        if (input) |request| {
            try child.stdin.?.writeStreamingAll(self.io, request);
            child.stdin.?.close(self.io);
            child.stdin = null;
        }
        var buffers: Io.File.MultiReader.Buffer(1) = undefined;
        var reader: Io.File.MultiReader = undefined;
        reader.init(self.gpa, self.io, buffers.toStreams(), &.{child.stdout.?});
        defer reader.deinit();
        // A query's partial stdout may explain its failure. Keep it out of
        // product stdout, and preserve it even when the child times out.
        errdefer if (!private) log.writeMsg(self.io, reader.reader(0).buffered());
        while (reader.fill(256, .{ .deadline = expires.withClock(.awake) })) |_| {
            if (input != null and reader.reader(0).buffered().len > 4096) return error.PlannerOutputTooLarge;
            if (reader.reader(0).buffered().len > 1024 * 1024) return error.DockerOutputTooLarge;
        } else |err| switch (err) {
            error.EndOfStream => {},
            error.Timeout => return error.DockerTimedOut,
            else => return err,
        }
        try reader.checkAnyError();
        const term = try wait(self.io, &child, expires);
        const output = try reader.toOwnedSlice(0);
        if (!term.success() and !private) log.writeMsg(self.io, output);
        return .{ .term = term, .stdout = output };
    }

    pub fn query(self: Client, operands: []const []const u8) ![]const u8 {
        const result = try self.capture(operands);
        try self.checkTerm(operands, result.term);
        return std.mem.trim(u8, result.stdout, " \t\r\n");
    }

    /// Subcommands that return JSON own stdout, including during teardown.
    pub fn quiet(self: Client, operands: []const []const u8, seconds: i64) !void {
        const result = try self.readOutput(operands, true, seconds);
        try self.checkTerm(operands, result.term);
    }

    pub fn run(self: Client, operands: []const []const u8, seconds: i64) !void {
        self.inheritOutput(operands, seconds) catch |err| {
            if (err != error.DockerCommandFailed)
                log.err(self.io, "{s}: {f}", .{ @errorName(err), Command{ .operands = operands } });
            return err;
        };
    }

    fn inheritOutput(self: Client, operands: []const []const u8, seconds: i64) !void {
        const expires = Io.Clock.awake.now(self.io).addDuration(.fromSeconds(seconds));
        var child = try std.process.spawn(self.io, .{
            .argv = try self.args(operands),
            .environ_map = self.environ,
            .stdin = if (self.inherited_lease) .inherit else .ignore,
            .stdout = .inherit,
            .stderr = .inherit,
        });
        defer retire(self.io, &child);
        const term = try wait(self.io, &child, expires);
        try self.checkTerm(operands, term);
    }

    fn checkTerm(self: Client, operands: []const []const u8, term: std.process.Child.Term) !void {
        if (term.success()) return;
        log.err(self.io, "{f}: {f}", .{ term, Command{ .operands = operands } });
        return error.DockerCommandFailed;
    }

    pub fn composeArgs(self: Client, operands: []const []const u8) ![]const []const u8 {
        const console = try std.Io.Dir.path.join(self.gpa, &.{ self.workspace, "console.yml" });
        const mounted = if (Io.Dir.cwd().statFile(self.io, console, .{})) |_| true else |err| switch (err) {
            error.FileNotFound => false,
            else => return err,
        };
        return std.mem.concat(self.gpa, []const u8, &.{ &.{
            "compose",                                                                               "--project-directory",                                                   self.workspace,
            "-f",                                                                                    try std.Io.Dir.path.join(self.gpa, &.{ self.workspace, "compose.yml" }), "-f",
            try std.Io.Dir.path.join(self.gpa, &.{ self.workspace, "docker-compose.override.yml" }),
        }, if (mounted) &.{ "-f", console } else &.{}, operands });
    }
};

const Command = struct {
    operands: []const []const u8,

    pub fn format(self: Command, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.writeAll("docker");
        // Quote and escape each argument so paths with spaces and control
        // characters cannot make the diagnostic describe a different command.
        for (self.operands) |operand| try writer.print(" \"{f}\"", .{std.zig.fmtString(operand)});
    }
};

// One owner polls and reaps its POSIX child. Canceling a std child wait drops
// that handle; it is not a termination policy. Keeping the unreaped PID here
// also prevents it from being reused between the deadline and the kill.
fn wait(io: Io, child: *std.process.Child, expires: Io.Timestamp) !std.process.Child.Term {
    while (true) {
        var status: c_int = undefined;
        const result = posix.system.waitpid(child.id.?, &status, posix.W.NOHANG);
        switch (posix.errno(result)) {
            .SUCCESS => if (result != 0) {
                child.id = null;
                const value: u32 = @bitCast(status);
                if (posix.W.IFEXITED(value)) return .{ .exited = posix.W.EXITSTATUS(value) };
                if (posix.W.IFSIGNALED(value)) return .{ .signal = posix.W.TERMSIG(value) };
                return .{ .unknown = value };
            },
            .INTR => continue,
            .CHILD => {
                child.id = null;
                return error.ChildAlreadyReaped;
            },
            else => return error.ChildWaitFailed,
        }
        if (Io.Clock.awake.now(io).nanoseconds >= expires.nanoseconds) return error.DockerTimedOut;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

fn retire(io: Io, child: *std.process.Child) void {
    if (child.id) |pid| {
        // No other thread reaps this process. KILL also bounds cleanup when a
        // Docker client ignores TERM; no signal is sent to an already-reaped PID.
        posix.kill(pid, .KILL) catch |err| {
            if (err != error.ProcessNotFound) log.err(io, "could not terminate Docker process {d}: {s}", .{ pid, @errorName(err) });
        };
        var status: c_int = undefined;
        while (true) {
            const result = posix.system.waitpid(pid, &status, 0);
            if (posix.errno(result) != .INTR) break;
        }
        child.id = null;
    }
    if (child.stdin) |file| file.close(io);
    if (child.stdout) |file| file.close(io);
    if (child.stderr) |file| file.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
}
