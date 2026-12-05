//! The one-shot listener the in-process CapTP cases drive: a host context
//! with a fixed identity seed, `cmdListen` run on a concurrent future, and a
//! bounded wait for the locator it publishes.

const std = @import("std");
const cli = @import("cli");
const glowcap = @import("glowcap");
const wait = @import("support_wait");

const Ctx = cli.ctx.Ctx;

fn testSecret(seed: u8) glowcap.foundation.crypto.SecretKey {
    return glowcap.foundation.crypto.SecretKey.fromSeed(@as([32]u8, @splat(seed)));
}

pub fn makeCtx(io: std.Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, seed: u8) Ctx {
    return .{
        .io = io,
        .gpa = gpa,
        .environ = environ,
        .front = .argv,
        .json = .json,
        .secret = testSecret(seed),
    };
}

pub const ListenArgs = struct {
    ctx: *Ctx,
    parsed: *cli.cmd_types.Parsed,
};

pub fn runListen(args: *ListenArgs) !u8 {
    return cli.ocapn.cmdListen(args.ctx, args.parsed);
}

/// The task borrows its context and parsed arguments until joined. A caller
/// checks its exit code on the normal path. On an early return, stop wakes
/// the foreground accept/serve loop and the join finishes before teardown.
pub fn stopAndJoin(host_future: anytype, io: std.Io) void {
    cli.signals.requestStop();
    // tolerant: preserve the caller's outcome. Re-awaiting a completed future returns its cached result.
    _ = host_future.await(io) catch {};
}

/// Bounded by wall time, not loop turns: a loaded host stretches or shrinks a
/// yield, so a turn count is no deadline at all.
pub fn waitListenLocator(host: *Ctx) ![]const u8 {
    const deadline = wait.deadlineAfter(host.io, wait.default_deadline_ms);
    while (true) {
        if (host.publishedLocator()) |loc| return loc;
        if (wait.expired(host.io, deadline)) return error.ListenLocatorTimeout;
        try std.Io.sleep(host.io, std.Io.Duration.fromMilliseconds(2), .real);
    }
}
