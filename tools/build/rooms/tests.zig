//! Rooms' self-contained Deno test inventory and build steps. The application
//! build composes this subject. It owns how the suite is cached, divided into
//! bounded processes, and attached to `runtime-check`.

const std = @import("std");
const commands = @import("../commands.zig");
const execution = @import("../execution.zig");
const Binary = @import("peers.zig").Binary;

pub const Context = struct {
    b: *std.Build,
    runtime_gate: *execution.RuntimeGate,
    ocapn_install: *std.Build.Step,
    host_install: *std.Build.Step,
    driver_install: *std.Build.Step,
    tcp_install: *std.Build.Step,
    relay_install: *std.Build.Step,
    archive_install: *std.Build.Step,
    wasm_install: *std.Build.Step,
    browser_assets: *std.Build.Step,
};

const command: []const []const u8 = &.{
    "deno",
    "test",
    "--config=apps/rooms/deno.json",
    "--preload=apps/rooms/test/support/browser_application.ts",
    "--cert=test/net/fixtures/tls_root.pem",
    "--allow-ffi",
    "--unstable-ffi",
    "--allow-read",
    "--allow-net",
    "--allow-run",
    "--allow-env",
    "--allow-write",
};

/// One Deno process and the folders under `apps/rooms/test` it runs. A folder
/// stands for the tests directly in it, so a new test in a listed folder runs
/// without an edit here, and `test_wiring.zig` refuses a folder nobody lists.
const Batch = struct {
    folders: []const []const u8,
    needs: enum { archives, wasm, browser_assets } = .archives,
};

const batches = [_]Batch{
    // The share gestures alone take half of the deadline.
    .{ .folders = &.{"apps/rooms/test/ui/session/access/shares"} },
    .{ .folders = &.{"apps/rooms/test/ui/session/access"} },
    .{ .folders = &.{
        "apps/rooms/test/ui/session",
        "apps/rooms/test/ui/session/changes",
        "apps/rooms/test/ui/session/link",
        "apps/rooms/test/ui/session/operations",
        "apps/rooms/test/ui/session/workspace",
    } },
    .{ .folders = &.{
        "apps/rooms/test/ui/session/lines",
        "apps/rooms/test/ui/session/rooms",
    } },
    .{ .folders = &.{
        "apps/rooms/test/ui/app",
        "apps/rooms/test/ui/behavior",
        "apps/rooms/test/ui/browser",
        "apps/rooms/test/ui/cards",
        "apps/rooms/test/ui/chat",
        "apps/rooms/test/ui/chat/composer",
        "apps/rooms/test/ui/content",
        "apps/rooms/test/ui/controls",
        "apps/rooms/test/ui/live",
        "apps/rooms/test/ui/live/bot",
        "apps/rooms/test/ui/live/terminal",
        "apps/rooms/test/ui/live/thread",
        "apps/rooms/test/ui/live/transcript",
        "apps/rooms/test/ui/message",
        "apps/rooms/test/ui/operations",
        "apps/rooms/test/ui/operations/deployment",
        "apps/rooms/test/ui/server",
        "apps/rooms/test/ui/settings",
        "apps/rooms/test/ui/setup",
        "apps/rooms/test/ui/sidebar",
        "apps/rooms/test/ui/state",
        "apps/rooms/test/ui/state/chat",
        "apps/rooms/test/ui/state/commands",
        "apps/rooms/test/ui/state/joining",
        "apps/rooms/test/ui/state/operations",
        "apps/rooms/test/ui/state/rooms",
        "apps/rooms/test/ui/state/view",
    } },
    .{ .folders = &.{
        "apps/rooms/test/lib",
        "apps/rooms/test/lib/bridge",
        "apps/rooms/test/lib/live",
        "apps/rooms/test/lib/operator",
        "apps/rooms/test/lib/peer",
        "apps/rooms/test/lib/peer/room",
        "apps/rooms/test/lib/room",
        "apps/rooms/test/support",
        "apps/rooms/test/support/bridge",
    } },
    .{ .folders = &.{"apps/rooms/test/bot"} },
    .{ .folders = &.{"apps/rooms/test/irc"} },
    .{ .folders = &.{"apps/rooms/test/bundle"}, .needs = .wasm },
    .{ .folders = &.{"apps/rooms/test/web_server"}, .needs = .browser_assets },
};

const archive_folders: []const []const u8 = &.{"apps/rooms/test/archive"};

/// The tests directly in each folder. Deno expands the pattern.
fn addTests(run: *std.Build.Step.Run, folders: []const []const u8) void {
    for (folders) |folder| run.addArg(run.step.owner.fmt("{s}/*_test.ts", .{folder}));
}

fn dependOnRuntimeArchives(step: *std.Build.Step, ctx: Context, relay: bool) void {
    step.dependOn(ctx.ocapn_install);
    step.dependOn(ctx.host_install);
    step.dependOn(ctx.driver_install);
    step.dependOn(ctx.tcp_install);
    if (relay) step.dependOn(ctx.relay_install);
}

pub fn register(ctx: Context) *std.Build.Step {
    const b = ctx.b;
    // Check the complete inventory here. Timed batches use --no-check so
    // their smaller module graphs never type-check again inside the deadline.
    const cache = commands.addRootedSystemCommand(ctx.b, .build_tool, &.{ "deno", "test", "--no-run" });
    cache.addArgs(command[2..]);
    for (batches) |batch| addTests(cache, batch.folders);
    addTests(cache, archive_folders);
    // UI imports include the generated production Rust application surface.
    cache.step.dependOn(ctx.wasm_install);

    const server_step = b.step("rooms-server-test", "Run the in-tree Rooms server and UI contract tests (needs cargo + deno)");
    // Formatting, lint, and type checks are compile work, so they run as a
    // build tool and only the tests run under the deadline.
    const web_static = commands.addRootedSystemCommand(ctx.b, .build_tool, &.{
        "deno", "task", "--config", "apps/rooms/deno.json", "static",
    });
    web_static.step.dependOn(ctx.wasm_install);
    const web_tooling = commands.addRootedSystemCommand(ctx.b, .{ .deterministic = 30 }, &.{
        "deno", "task", "--config", "apps/rooms/deno.json", "test",
    });
    web_tooling.step.dependOn(&web_static.step);
    web_tooling.has_side_effects = true;
    server_step.dependOn(&web_tooling.step);
    const archive = commands.addRootedSystemCommand(ctx.b, .{ .deterministic = 30 }, &.{"env"});
    Binary.archive.addEnv(archive);
    archive.addArgs(command);
    archive.addArg("--no-check");
    archive.step.dependOn(ctx.archive_install);
    commands.setLibDir(archive, .host);
    addTests(archive, archive_folders);
    archive.step.dependOn(&cache.step);
    dependOnRuntimeArchives(&archive.step, ctx, false);
    archive.has_side_effects = true;
    const archive_step = ctx.b.step("rooms-archive-test", "Prove the member-owned archive contract, durable store, wire floor, and peer restart (needs cargo + deno)");
    archive_step.dependOn(&archive.step);
    server_step.dependOn(archive_step);

    var previous: ?*std.Build.Step = &web_tooling.step;
    for (batches) |batch| {
        const run = commands.addRootedSystemCommand(ctx.b, .{ .deterministic = 30 }, &.{"env"});
        Binary.server.addEnv(run);
        Binary.irc_bridge.addEnv(run);
        Binary.irc_server.addEnv(run);
        run.step.dependOn(ctx.archive_install);
        Binary.web.addEnv(run);
        switch (batch.needs) {
            .archives => {},
            .wasm => run.step.dependOn(ctx.wasm_install),
            .browser_assets => run.step.dependOn(ctx.browser_assets),
        }
        run.addArgs(command);
        run.addArg("--no-check");
        commands.setLibDir(run, .host);
        addTests(run, batch.folders);
        run.step.dependOn(&cache.step);
        if (previous) |prior| run.step.dependOn(prior);
        previous = &run.step;
        run.has_side_effects = true;
        // Depend on exactly the archives this suite opens. The global install
        // is not needed by the TypeScript-only batches.
        dependOnRuntimeArchives(&run.step, ctx, true);
        server_step.dependOn(&run.step);
    }

    // Each deterministic Deno process owns a bounded subject rather than the
    // whole application suite. The runtime gate gives side-effecting commands
    // exclusive execution without making focused checks depend on one another.
    ctx.runtime_gate.add(server_step);
    return server_step;
}
