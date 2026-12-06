//! What `probe` and `listen` say when the state lock, the identity, or the
//! relay configuration refuses before any network work: one owner reports
//! the cause and one next action, and the verb exits with the documented code.
const std = @import("std");
const Runtime = @import("runtime_fixture.zig").Runtime;
const cli = @import("cli");
const descriptor_quota = @import("descriptor_quota");
const state_fixture = @import("state_fixture.zig");
const Scratch = state_fixture.Scratch;

const Ctx = cli.ctx.Ctx;
const Io = std.Io;

const tcp_locator = "ocapn://127.0.0.1%3A1.tcp";

const Verb = enum { probe, listen_argv, listen_mcp };
const verbs = [_]Verb{ .probe, .listen_argv, .listen_mcp };

/// `identity_path` borrows the context's own buffer, so it is set in place.
fn initCtx(c: *Ctx, runtime: *Runtime, gpa: std.mem.Allocator, id_path: []const u8) void {
    c.* = .{ .io = runtime.io(), .gpa = gpa, .environ = &runtime.environ, .json = .json };
    @memcpy(c.identity_path_buf[0..id_path.len], id_path);
    c.identity_path = c.identity_path_buf[0..id_path.len];
}

/// Run `verb` with `flags` on a fresh context and return its exit code and
/// what it said on stderr.
fn run(
    runtime: *Runtime,
    gpa: std.mem.Allocator,
    id_path: []const u8,
    verb: Verb,
    flags: []const [2][]const u8,
) !u8 {
    var c: Ctx = undefined;
    initCtx(&c, runtime, gpa, id_path);
    defer c.deinit();
    return runOn(&c, gpa, verb, flags);
}

/// Run `verb` with `flags` on the caller's context.
fn runOn(c: *Ctx, gpa: std.mem.Allocator, verb: Verb, flags: []const [2][]const u8) !u8 {
    var capture: std.ArrayList(u8) = .empty;
    defer capture.deinit(gpa);
    var parsed = cli.cmd_types.Parsed{ .gpa = gpa };
    defer parsed.deinit();
    for (flags) |flag| try parsed.setString(flag[0], flag[1]);
    cli.log.test_capture.reset();
    switch (verb) {
        .probe => {
            parsed.positionals = &.{tcp_locator};
            return cli.ocapn.cmdProbe(c, &parsed);
        },
        .listen_argv => return cli.ocapn.cmdListen(c, &parsed),
        .listen_mcp => {
            c.front = .mcp;
            c.sink = .{ .buffer = &capture };
            const code = try cli.ocapn.cmdListen(c, &parsed);
            try std.testing.expect(c.background_listener == null);
            return code;
        },
    }
}

fn expectExit(expected: u8, code: u8) !void {
    if (code == expected) return;
    std.debug.print("exit {d}, want {d}, said:\n{s}\n", .{ code, expected, cli.log.test_capture.captured() });
    return error.TestUnexpectedExit;
}

fn expectSaid(needles: []const []const u8) !void {
    const said = cli.log.test_capture.captured();
    for (needles) |needle| {
        if (std.mem.find(u8, said, needle) == null) {
            std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, said });
            return error.TestExpectedMessage;
        }
    }
}

test "a held state lock names itself and exits busy on probe and listen" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "refuse-busy");
    defer scratch.deinit();
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "identity");

    var held = try cli.state_lock.tryAcquireForIdentity(io, id_path);
    defer held.deinit();
    for (verbs) |verb| {
        try expectExit(cli.exit_codes.busy, try run(&runtime, gpa, id_path, verb, &.{}));
        try expectSaid(&.{ "locked by another glowcap process", "GLOWCAP_STATE" });
    }

    // A relay listen builds its relay before the identity, so the refusal
    // comes after a TLS runtime exists and must release it.
    var trust_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const trust = try scratch.join(&trust_buf, "roots.pem");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = trust, .data = "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n" });
    try runtime.environ.put("GLOWCAP_RELAY_CA_FILE", trust);
    defer _ = runtime.environ.swapRemove("GLOWCAP_RELAY_CA_FILE");
    const relay: []const [2][]const u8 = &.{
        .{ "rendezvous", "ws://127.0.0.1:1/register" },
        .{ "rendezvous-relay", "ws://127.0.0.1:1/relay" },
    };
    for ([_]Verb{ .listen_mcp, .listen_argv }) |verb| {
        try expectExit(cli.exit_codes.busy, try run(&runtime, gpa, id_path, verb, relay));
        try expectSaid(&.{ "locked by another glowcap process", "GLOWCAP_STATE" });
    }
}

test "an unwritable state directory names its path and exits identity on probe and listen" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "refuse-unwritable");
    defer scratch.deinit();
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "sub/identity");
    try state_fixture.skipUnlessModesBind();
    if (!scratch.chmod(0o500)) return error.SkipZigTest;

    for (verbs) |verb| {
        try expectExit(cli.exit_codes.identity, try run(&runtime, gpa, id_path, verb, &.{}));
        try expectSaid(&.{ id_path, "AccessDenied", "GLOWCAP_STATE" });
    }
}

test "a bad relay configuration names its source and fault and exits usage on probe and listen" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "refuse-relay");
    defer scratch.deinit();
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "identity");

    try runtime.environ.put("GLOWCAP_RENDEZVOUS", "http://relay.example/relay");
    try expectExit(cli.exit_codes.usage, try run(&runtime, gpa, id_path, .probe, &.{}));
    try expectSaid(&.{ "GLOWCAP_RENDEZVOUS", "http://relay.example/relay", "ws:// or wss://" });
    _ = runtime.environ.swapRemove("GLOWCAP_RENDEZVOUS");

    // Registration and dialing must reach one relay: different hosts parse
    // but cannot be served.
    const split: []const [2][]const u8 = &.{
        .{ "rendezvous", "ws://127.0.0.1:1/register" },
        .{ "rendezvous-relay", "ws://127.0.0.2:1/relay" },
    };
    for ([_]Verb{ .listen_argv, .listen_mcp }) |verb| {
        try expectExit(cli.exit_codes.usage, try run(&runtime, gpa, id_path, verb, split));
        try expectSaid(&.{ "--rendezvous", "--rendezvous-relay", "same relay" });
    }
}

fn expectNoState(io: Io, state: []const u8) !void {
    if (Io.Dir.cwd().statFile(io, state, .{})) |_| {
        std.debug.print("{s} exists after a refusal, said:\n{s}\n", .{ state, cli.log.test_capture.captured() });
        return error.TestStateCreated;
    } else |err| try std.testing.expectEqual(error.FileNotFound, err);
}

test "a listen at its open-file limit refuses its stop before any state or locator" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "refuse-stop");
    defer scratch.deinit();
    var state_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const state = try scratch.join(&state_buf, "state");
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "state/identity");

    // The process as it starts: no stop pipe yet, so the verb's install is real.
    cli.signals.uninstallForTest();
    cli.argv.test_stdout_capture.reset();
    const code = code: {
        // One descriptor fits, and the stop pipe needs two.
        const quota = try descriptor_quota.Lowered.begin(1);
        defer quota.end();
        break :code try run(&runtime, gpa, id_path, .listen_argv, &.{});
    };
    try expectExit(cli.exit_codes.internal, code);
    try expectSaid(&.{ "stop signal", "open-file limit", "Raise the limit" });
    try std.testing.expectEqualStrings("", cli.argv.test_stdout_capture.captured());
    try expectNoState(io, state);
}

test "install and a deployment verb at their open-file limit refuse their stop before they start" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const argvs = [_][]const []const u8{
        &.{"install"},
        &.{ "apps", "rooms", "deployment", "status" },
    };
    for (argvs) |args| {
        var c: Ctx = .{ .io = runtime.io(), .gpa = gpa, .environ = &runtime.environ };
        defer c.deinit();
        // The process as it starts: no stop pipe yet, so the verb's install is real.
        cli.signals.uninstallForTest();
        cli.log.test_capture.reset();
        cli.argv.test_stdout_capture.reset();
        const code = code: {
            // One descriptor fits, and the stop pipe needs two.
            const quota = try descriptor_quota.Lowered.begin(1);
            defer quota.end();
            break :code try cli.cmd.dispatch(&cli.tree.root, &c, args);
        };
        try expectExit(cli.exit_codes.internal, code);
        try expectSaid(&.{ "stop signal", "open-file limit", "Raise the limit" });
        try std.testing.expectEqualStrings("", cli.argv.test_stdout_capture.captured());
    }
}

test "a relay listen whose secure random fails releases its relay" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "refuse-entropy");
    defer scratch.deinit();
    var state_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const state = try scratch.join(&state_buf, "state");
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "state/identity");

    // The relay's options draw a secure seed after its TLS runtime exists.
    var vtable = io.vtable.*;
    vtable.randomSecure = Io.failingRandomSecure;
    var failing = io;
    failing.vtable = &vtable;
    const relay: []const [2][]const u8 = &.{
        .{ "rendezvous", "ws://127.0.0.1:1/register" },
        .{ "rendezvous-relay", "ws://127.0.0.1:1/relay" },
    };
    // The testing allocator holds each verb to releasing what it built, and
    // each says why it exits.
    for ([_]Verb{ .listen_mcp, .listen_argv }) |verb| {
        var c: Ctx = undefined;
        initCtx(&c, &runtime, gpa, id_path);
        defer c.deinit();
        c.io = failing;
        try expectExit(cli.exit_codes.dial, try runOn(&c, gpa, verb, relay));
        try expectSaid(&.{ "no random bytes", "secure seed", "Run the command again", "EntropyUnavailable" });
        try expectNoState(io, state);
    }

    // A relay dial draws the same seed.
    try runtime.environ.put("GLOWCAP_RENDEZVOUS", "ws://127.0.0.1:1/relay");
    defer _ = runtime.environ.swapRemove("GLOWCAP_RENDEZVOUS");
    var c: Ctx = undefined;
    initCtx(&c, &runtime, gpa, id_path);
    defer c.deinit();
    c.io = failing;
    try expectExit(cli.exit_codes.dial, try runOn(&c, gpa, .probe, &.{}));
    try expectSaid(&.{ "no random bytes", "secure seed", "Run the command again", "EntropyUnavailable" });
    try expectNoState(io, state);
}

test "a refusal that needs only the arguments makes no state directory" {
    const gpa = std.testing.allocator;
    var runtime: Runtime = undefined;
    runtime.init(gpa);
    defer runtime.deinit();
    const io = runtime.io();
    var scratch: Scratch = .{ .io = io };
    try scratch.init(io, "refuse-before-state");
    defer scratch.deinit();
    var state_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const state = try scratch.join(&state_buf, "state");
    var id_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const id_path = try scratch.join(&id_buf, "state/identity");

    const refused_listens = [_][]const [2][]const u8{
        &.{ .{ "bind", "127.0.0.1:0" }, .{ "rendezvous", "ws://127.0.0.1:1/register" } },
        &.{.{ "rendezvous-relay", "ws://127.0.0.1:1/relay" }},
        &.{.{ "rendezvous", "ws://127.0.0.1:1/register" }},
        &.{ .{ "rendezvous", "http://not-a-relay/" }, .{ "rendezvous-relay", "ws://127.0.0.1:1/relay" } },
        &.{ .{ "rendezvous", "ws://127.0.0.1:1/register" }, .{ "rendezvous-relay", "ws://127.0.0.2:1/relay" } },
    };
    for (refused_listens) |flags| {
        for ([_]Verb{ .listen_argv, .listen_mcp }) |verb| {
            try expectExit(cli.exit_codes.usage, try run(&runtime, gpa, id_path, verb, flags));
            try expectNoState(io, state);
        }
    }

    // An address `--bind` cannot listen on is refused by its flag.
    for ([_]Verb{ .listen_argv, .listen_mcp }) |verb| {
        try expectExit(cli.exit_codes.usage, try run(&runtime, gpa, id_path, verb, &.{.{ "bind", "localhost-port-9" }}));
        try expectSaid(&.{ "--bind", "localhost-port-9" });
        try expectNoState(io, state);
    }

    // A relay listener's trust file is read before the identity: one that
    // is not named, not there, a directory, or empty is refused by its
    // variable and its path.
    var missing_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const missing = try scratch.join(&missing_buf, "missing.pem");
    var directory_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = try scratch.join(&directory_buf, "roots.d");
    try Io.Dir.cwd().createDir(io, directory, .fromMode(0o750));
    var empty_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const empty = try scratch.join(&empty_buf, "empty.pem");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = empty, .data = "" });
    const relay: []const [2][]const u8 = &.{
        .{ "rendezvous", "ws://127.0.0.1:1/register" },
        .{ "rendezvous-relay", "ws://127.0.0.1:1/relay" },
    };
    for ([_][]const u8{ "", missing, directory, empty }) |trust_file| {
        // An empty variable has no path to name, so its refusal says so.
        const named = if (trust_file.len == 0) "names no file" else trust_file;
        try runtime.environ.put("GLOWCAP_RELAY_CA_FILE", trust_file);
        for ([_]Verb{ .listen_argv, .listen_mcp }) |verb| {
            try expectExit(cli.exit_codes.usage, try run(&runtime, gpa, id_path, verb, relay));
            try expectSaid(&.{ "GLOWCAP_RELAY_CA_FILE", named });
            try expectNoState(io, state);
        }
    }
    // A file the TLS runtime refuses is refused by its variable too.
    var garbage_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const garbage = try scratch.join(&garbage_buf, "garbage.pem");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = garbage, .data = "not a certificate\n" });
    try runtime.environ.put("GLOWCAP_RELAY_CA_FILE", garbage);
    // The background listen goes first: it returns even when the refusal is
    // missing, where the foreground one would keep listening.
    for ([_]Verb{ .listen_mcp, .listen_argv }) |verb| {
        try expectExit(cli.exit_codes.usage, try run(&runtime, gpa, id_path, verb, relay));
        try expectSaid(&.{ "GLOWCAP_RELAY_CA_FILE", garbage });
        try expectNoState(io, state);
    }

    // A relay dial refuses the same files with the same code.
    try runtime.environ.put("GLOWCAP_RENDEZVOUS", "ws://127.0.0.1:1/relay");
    for ([_][]const u8{ "", missing, directory, empty, garbage }) |trust_file| {
        const named = if (trust_file.len == 0) "names no file" else trust_file;
        try runtime.environ.put("GLOWCAP_RELAY_CA_FILE", trust_file);
        try expectExit(cli.exit_codes.usage, try run(&runtime, gpa, id_path, .probe, &.{}));
        try expectSaid(&.{ "GLOWCAP_RELAY_CA_FILE", named });
        try expectNoState(io, state);
    }
    _ = runtime.environ.swapRemove("GLOWCAP_RENDEZVOUS");
    _ = runtime.environ.swapRemove("GLOWCAP_RELAY_CA_FILE");

    try runtime.environ.put("GLOWCAP_RENDEZVOUS", "http://relay.example/relay");
    try expectExit(cli.exit_codes.usage, try run(&runtime, gpa, id_path, .probe, &.{}));
    try expectNoState(io, state);
    _ = runtime.environ.swapRemove("GLOWCAP_RENDEZVOUS");

    // A `#N` target that is not a number is the caller's mistake, refused
    // before the dial that would make an identity.
    const acts = [_]struct { verb: []const u8, run: *const fn (*Ctx, *cli.cmd_types.Parsed) anyerror!u8 }{
        .{ .verb = "call", .run = cli.ocapn.cmdCall },
        .{ .verb = "tell", .run = cli.ocapn.cmdTell },
    };
    for (acts) |act| {
        var c: Ctx = undefined;
        initCtx(&c, &runtime, gpa, id_path);
        defer c.deinit();
        var parsed = cli.cmd_types.Parsed{ .gpa = gpa };
        defer parsed.deinit();
        parsed.positionals = &.{ tcp_locator, "#x", "greet" };
        cli.log.test_capture.reset();
        try expectExit(cli.exit_codes.usage, try act.run(&c, &parsed));
        try expectSaid(&.{ act.verb, "#<cap>" });
        try expectNoState(io, state);
    }
}
