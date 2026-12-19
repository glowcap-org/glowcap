//! Argv `listen`: bind, print the locator, and accept on this thread until
//! stop, `--once`, or `--publish`. Teardown uses the same explicit Server
//! close barrier the background front joins, so a cleanup failure is the
//! command's outcome rather than an implicit `deinit`.

const std = @import("std");
const glowcap = @import("glowcap");
const ctx_mod = @import("../ctx.zig");
const Ctx = ctx_mod.Ctx;
const exit_codes = @import("../exit_codes.zig");
const signals = @import("../operability/signals.zig");
const Parsed = @import("../cmd/types.zig").Parsed;
const relay_runtime = @import("relay_runtime.zig");
const listen_target = @import("listen_target.zig");
const listen_close = @import("listen_close.zig");
const builtins = @import("builtins.zig");
const partner_failure = @import("partner_failure.zig");
const ocapn = @import("mod.zig");

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const FailureChain = glowcap.foundation.FailureChain;

pub fn run(ctx: *Ctx, parsed: *Parsed) !u8 {
    // The accept loop reads the stop latch, so the descriptor is not kept.
    _ = ctx.installStop() catch |err| return ctx_mod.stopExit(err);
    var relay: ?relay_runtime.Provider = null;
    const opened = switch (listen_target.open(ctx, parsed, &relay) catch |err| {
        _ = finishListen(ctx, null, &relay, exit_codes.internal);
        return err;
    }) {
        .refused => |code| return finishListen(ctx, null, &relay, code),
        .listening => |listener| listener,
    };
    const server = opened.server;
    const publish_name = opened.publish;
    const once = opened.once;
    var server_open = true;
    errdefer if (server_open) {
        _ = finishListen(ctx, server, &relay, exit_codes.internal);
    };

    {
        const uri = try model.uri.writePeer(ctx.gpa, try server.advertisedLocator());
        ctx.publishLocator(uri);
        var line = try listen_target.announcement(ctx, uri, .foreground);
        defer line.deinit(ctx.gpa);
        try ctx.writeResult(line.items);
    }

    // `--publish` / `--once` accept one partner then exit; until then this
    // process is idle on accept. Say so on stderr so a quiet
    // wait is not mistaken for a hang (stdout already carried the locator).
    if (publish_name) |name| {
        ctx.logInfo("listening, and will publish {s} when a partner connects (Ctrl-C to stop)", .{name});
    } else if (once) {
        ctx.logInfo("listening for one partner (Ctrl-C to stop)", .{});
    } else {
        ctx.logInfo("listening (Ctrl-C to stop)", .{});
    }

    const loop_code = try acceptLoop(ctx, server, publish_name, once);
    server_open = false;
    return finishListen(ctx, server, &relay, loop_code);
}

/// Accept until a stop, or after one partner for `--once` and `--publish`.
/// Polling the latch lets a stop end the loop without closing the listen FD
/// from another thread (Zig Threaded Io panics on that BADF).
fn acceptLoop(ctx: *Ctx, server: *driver.Server, publish_name: ?[]const u8, once: bool) !u8 {
    while (!signals.stopRequested()) {
        const ready = server.waitAcceptable(signals.poll_ms) catch |err| {
            if (signals.stopRequested()) return exit_codes.ok;
            ctx.logErr("listen wait: {s}", .{@errorName(err)});
            return exit_codes.internal;
        };
        if (!ready) continue;
        if (signals.stopRequested()) return exit_codes.ok;
        var session = server.accept() catch |err| {
            if (signals.stopRequested()) return exit_codes.ok;
            if (partner_failure.acceptAgain(server.listening(), err)) {
                ctx.logInfo("a partner failed to connect: {s}", .{@errorName(err)});
                continue;
            }
            ctx.logErr("listen accept: {s}", .{@errorName(err)});
            return exit_codes.internal;
        };
        defer session.deinit();
        if (publish_name) |name| {
            try builtins.publishBuiltin(session, name);
            ctx.logInfo("published {s}", .{name});
        }
        const failure = try serveUntilStop(session);
        if (signals.stopRequested()) return exit_codes.ok;
        if (once or publish_name != null) {
            const err = failure orelse break;
            ctx.logErr("listen session: {s}", .{@errorName(err)});
            return ocapn.mapActErr(err);
        }
        if (failure) |err| ctx.logInfo("a partner's session failed: {s}", .{@errorName(err)});
    }
    return exit_codes.ok;
}

/// Serve until the partner leaves or SIGINT/SIGTERM sets the stop latch.
/// `Session.serve` parks in an unbounded read. Chunked `stepReadable` lets the
/// latch end a published peer without closing the socket from another thread.
/// A failure that belongs to the partner ends only its session and returns
/// as its cause. A partner that hangs up returns none.
fn serveUntilStop(session: *driver.Session) !?anyerror {
    while (!signals.stopRequested()) {
        const progress = session.stepReadable(signals.poll_ms) catch |err| {
            if (!partner_failure.isSessionFailure(err)) return err;
            if (partner_failure.partnerLeft(err)) return null;
            // An optional payload, so the cause returns as a value rather than
            // as this function's own error.
            const cause: ?anyerror = err;
            return cause;
        };
        if (progress) |p| if (p == .closed) return null;
    }
    return null;
}

fn finishListen(
    ctx: *Ctx,
    server: ?*driver.Server,
    relay: *?relay_runtime.Provider,
    code: u8,
) u8 {
    var failure: ?FailureChain = null;
    if (server) |s| {
        if (listen_close.closeServer(ctx, s)) |chain| failure = chain;
    }
    if (relay.*) |*provider| {
        if (relay_runtime.deinitAndReport(ctx, provider)) |cleanup| {
            ctx.retainCleanup(&failure, cleanup);
        } else {
            relay.* = null;
        }
    }
    if (failure) |chain| {
        if (code == exit_codes.ok) {
            ctx.logCloseFailure("listen close", chain);
            return ctx.mapCloseErr(chain.cause);
        }
        ctx.logCloseFailure("listen cleanup", chain);
    }
    return code;
}
