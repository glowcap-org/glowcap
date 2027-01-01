//! The Rooms browser front owns one production asset generation, the serve
//! step, the Vite development supervisor, and its process proofs.
//! All launches share one transport choice and one dependency recipe. The
//! build's choices reach the front as environment, so every argument on the
//! command line is the person's own and none is given twice.

const std = @import("std");
const commands = @import("../commands.zig");
const execution = @import("../execution.zig");
const Binary = @import("peers.zig").Binary;
const web_tests = @import("web.zig");

pub const Context = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    version: std.SemanticVersion,
    runtime_gate: *execution.RuntimeGate,
    browser_application: *std.Build.Step,
    archive_install: *std.Build.Step,
    web_services: *std.Build.Step,
    iroh_abi_step: *std.Build.Step,
    ocapn_install: *std.Build.Step,
    host_install: *std.Build.Step,
    driver_install: *std.Build.Step,
    tcp_install: *std.Build.Step,
    relay_install: *std.Build.Step,
    dev_bot: *std.Build.Step,
    pin_port: ?u16,
};

const Transport = enum {
    tcp,
    @"clear-keyed-tcp",
    @"noise-tcp",
    iroh,
    @"clear-keyed-relay",
    @"noise-relay",
    onion,

    /// A front serves until stopped, and an onion service also reaches the
    /// real Tor network.
    fn posture(transport: Transport) execution.Posture {
        return if (transport == .onion) .real_internet else .service;
    }
};

const Launch = struct {
    /// The development front, `apps/rooms/web/dev/dev.ts`: every operator
    /// capability minted, the shared session, and the dev bot running
    /// `dev_bot` beside `crowd` numbered stand-in bots, or none for `none`.
    /// Production only mints capabilities selected by server flags passed
    /// after `--`.
    development: ?struct { root: []const u8, dev_bot: []const u8, crowd: u8 } = null,
    /// Serve source modules through the app's Fast Refresh supervisor.
    hot_reload: bool = false,
};

pub const Registered = struct {
    /// The prepared generation at zig-out/rooms-web/current.
    prepare: *std.Build.Step,
    /// The Rooms page exported under the site's assets, which the site
    /// render and preview serve at /rooms/app/.
    site_page: *std.Build.Step,
};

pub fn register(ctx: Context) Registered {
    const b = ctx.b;

    // One immutable production generation serves process and browser proofs
    // and deployment. Source-compilation tests keep their own isolated roots.
    const prepare = commands.addRootedSystemCommand(b, .build_tool, &.{"env"});
    Binary.web.addAbsoluteArg(prepare);
    prepare.addArg("--prepare=zig-out/rooms-web");
    prepare.has_side_effects = true;
    prepare.step.dependOn(ctx.web_services);
    prepare.step.dependOn(ctx.browser_application);
    b.step("rooms-web-prepare", "Build the Rooms server and write its browser assets as one prepared generation at zig-out/rooms-web/current, which the Rooms server binary's `--prepared` serves and `--export-static` exports (needs cargo + deno + wasm-bindgen)")
        .dependOn(&prepare.step);
    web_tests.register(b, ctx.runtime_gate, ctx.web_services, &prepare.step);

    // The page the website publishes at glowcap.org/rooms/app/: the prepared
    // generation exported for that base path into the site's assets, where
    // Zine serves it as a static directory, in the render and in the preview
    // alike, and `.gitignore` keeps it out of the tree.
    const site_page = commands.addRootedSystemCommand(b, .build_tool, &.{"env"});
    Binary.web.addAbsoluteArg(site_page);
    site_page.addArgs(&.{ "--export-static=site/assets/rooms/app", "--assets=zig-out/rooms-web/current", "--base=/rooms/app/" });
    site_page.has_side_effects = true;
    site_page.step.dependOn(&prepare.step);
    b.step("site-rooms-page", "Export the Rooms page into site/assets/rooms/app from the prepared browser generation, where the site and its preview serve it at /rooms/app/ with no Rooms server behind it (needs cargo + deno + wasm-bindgen)")
        .dependOn(&site_page.step);

    const staging = @import("../release/stage.zig");
    const product = staging.add(b, ctx.target, ctx.version, "product", staging.product);
    product.step.dependOn(&prepare.step);
    // The stage copies every Rooms helper and the iroh companion out of the
    // install prefix. Each must be installed by this build: without these
    // edges a leftover helper from an earlier build shipped beside a fresh
    // companion, and the session refused the mismatched callable surface.
    product.step.dependOn(ctx.archive_install);
    product.step.dependOn(ctx.iroh_abi_step);
    const resources = staging.installResources(b, "product");
    resources.step.dependOn(&product.step);
    const rooms_build = b.step("glowcap-install", "Install the complete glowcap product and stage its deployment tree: CLI, Rooms runtimes, browser assets and skills (needs cargo + deno + wasm-bindgen)");
    rooms_build.dependOn(&resources.step);
    const install_proof = commands.addInstalledSystemRun(b, .{ .deterministic = 30 }, &.{ "python3", "tools/check/glowcap_release.py", "--installed" });
    install_proof.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix } }, .{ .make_absolute = true });
    install_proof.addFileArg(b.path("glowcap"));
    install_proof.step.dependOn(rooms_build);
    const install_test = b.step("glowcap-install-test", "Prove the source launcher serves Rooms after glowcap-install, with installed sessions, skills, and completion");
    install_test.dependOn(&install_proof.step);
    ctx.runtime_gate.add(install_test);

    const host_test = b.step("glowcap-host-test", "Prove verified host installation and Docker deployment commands without a daemon (needs python3)");
    // Installation verifies the complete product inventory, and each
    // deployment scenario owns its commands. Suite growth must not consume
    // another's deadline.
    inline for (.{ "--installation", "--deployment", "--deployment-members", "--deployment-admin", "--deployment-deletion", "--deployment-recovery", "--deployment-eligibility", "--deployment-retirement", "--deployment-record", "--deployment-host-change-before-stop", "--deployment-host-change-after-stop", "--deployment-host-files", "--deployment-archived-bot", "--deployment-bot-activity", "--deployment-backup", "--deployment-builds", "--deployment-reset", "--deployment-removal", "--deployment-release", "--deployment-release-storage", "--deployment-release-recovery" }) |mode| {
        const host_proof = commands.addInstalledSystemRun(b, .{ .deterministic = 30 }, &.{ "python3", "tools/check/glowcap_host.py" });
        host_proof.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix, .sub_path = "product" } }, .{ .make_absolute = true });
        host_proof.addArg(mode);
        host_proof.step.dependOn(rooms_build);
        host_test.dependOn(&host_proof.step);
    }
    // The scenario waits out the product's fixed 15-second Docker query
    // budget, which no runner speed changes. Its one child run carries the
    // script's own 20-second bound, so the step is an orchestrator of a
    // bounded child rather than work a process deadline should scale.
    const deadline_proof = commands.addInstalledSystemRun(b, .child_bounded, &.{ "python3", "tools/check/glowcap_host.py" });
    deadline_proof.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix, .sub_path = "product" } }, .{ .make_absolute = true });
    deadline_proof.addArg("--deadline");
    deadline_proof.step.dependOn(rooms_build);
    host_test.dependOn(&deadline_proof.step);
    ctx.runtime_gate.add(host_test);

    // The room transport is one option because the production and development
    // fronts forward the same `--transport=` contract to the room server.
    const transport = b.option(Transport, "transport", "The room transport rooms-web and rooms-dev announce: iroh (default, encrypted QUIC), noise-tcp or noise-relay (Noise-sealed), tcp, clear-keyed-tcp, or clear-keyed-relay (cleartext, for a peer that speaks nothing else), or onion (a Tor onion service that requires tor)");

    const production = addLaunch(ctx, transport, .{});
    b.step("rooms-web", "Serve the rooms browser UI for public rooms and direct messages by introduction. Open the printed URL. This needs cargo and deno, while onion also needs tor. `-Dtransport=<transport>` picks the announced room transport from the seven the server accepts, default iroh. Server flags follow `--`: `--capabilities=all` or a comma-separated list of the names in `apps/rooms/operating.md` mints the operator capabilities.")
        .dependOn(&production.step);

    // Both development fronts share state, grants, transport, and dependencies.
    // Fast Refresh changes who serves the browser, not the Rooms service setup.
    const development: Launch = .{
        .development = .{
            .root = b.option([]const u8, "rooms-dev-state", "Parent directory for rooms-dev directory, shared session and bot state (default .local/.state)") orelse ".local/.state",
            .dev_bot = b.option([]const u8, "dev-bot", "The agent the rooms-dev bot runs: scripted, the stand-in its tests run (default), a real agent such as claude with its ACP adapter on PATH, or none for no bot") orelse "scripted",
            .crowd = b.option(u8, "dev-bot-crowd", "How many numbered stand-in bots (devbot1 onward) join #general beside devbot, up to 50 (default 10)") orelse 10,
        },
        .hot_reload = b.option(bool, "hot-reload", "Use Vite Fast Refresh for rooms-dev; false serves compiled generations through the Rooms web server") orelse true,
    };
    const rooms_dev = addLaunch(ctx, transport, development);
    b.step("rooms-dev", "Serve Rooms with every operator capability minted, state under .local/.state/rooms, and dev bots in #general (`-Ddev-bot=<harness>` picks devbot's agent, or none, and `-Ddev-bot-crowd=<n>` how many numbered stand-in bots join beside it); `-Dhot-reload=false` uses compiled-generation serving, and `-Dtransport` works as on rooms-web (needs cargo + deno + python3)")
        .dependOn(&rooms_dev.step);

    return .{ .prepare = &prepare.step, .site_page = &site_page.step };
}

fn addLaunch(ctx: Context, selected: ?Transport, launch: Launch) *std.Build.Step.Run {
    const b = ctx.b;
    const transport = selected orelse .iroh;
    const run = commands.addInstalledSystemRun(b, transport.posture(), &.{"env"});
    addEnvironment(run, b, selected, launch);
    if (launch.development != null) {
        run.addArg("python3");
        run.addFileArg(b.path(".devcontainer/bin/service-group.py"));
        run.addArgs(&.{ "--ordered", "deno", "run", "-A", "--config=apps/rooms/deno.json", "apps/rooms/web/dev/dev.ts" });
        if (!launch.hot_reload) run.addArg("--compiled");
    }
    Binary.web.addAbsoluteArg(run);
    if (ctx.pin_port != null or launch.hot_reload) run.addArg(b.fmt("{d}", .{ctx.pin_port orelse 8080}));
    run.addPassthruArgs();
    addDependencies(run, ctx, transport);
    if (launch.development != null) run.step.dependOn(ctx.dev_bot);
    return run;
}

fn addEnvironment(run: *std.Build.Step.Run, b: *std.Build, transport: ?Transport, launch: Launch) void {
    Binary.server.addEnv(run);
    // Preserve the command's chosen default without making it an operator
    // selection. The web front adds its browser door only to that default.
    run.addArg(b.fmt("GLOWCAP_ROOMS_TRANSPORT={s}", .{if (transport) |selected| @tagName(selected) else ""}));
    if (launch.development) |development| {
        run.addArg("GLOWCAP_ROOMS_CAPABILITIES=all");
        const root = if (std.Io.Dir.path.isAbsolute(development.root)) development.root else commands.rootPath(b, development.root);
        run.addArg(b.fmt("GLOWCAP_ROOMS_STATE={s}", .{b.pathJoin(&.{ root, "rooms" })}));
        run.addArg(b.fmt("GLOWCAP_ROOMS_SESSION_STATE={s}", .{b.pathJoin(&.{ root, "rooms-session" })}));
        run.addArg(b.fmt("GLOWCAP_ROOMS_DEV_BOT={s}", .{development.dev_bot}));
        run.addArg(b.fmt("GLOWCAP_ROOMS_DEV_BOT_CROWD={d}", .{development.crowd}));
        run.addArg(b.fmt("GLOWCAP_ROOMS_DEV_BOT_STATE={s}", .{b.pathJoin(&.{ root, "rooms-dev-bot" })}));
        Binary.session.addEnv(run);
        Binary.dev_bot.addEnv(run);
    }
}

fn addDependencies(run: *std.Build.Step.Run, ctx: Context, transport: Transport) void {
    run.step.dependOn(ctx.browser_application);
    run.step.dependOn(ctx.web_services);
    switch (transport) {
        .iroh => run.step.dependOn(ctx.iroh_abi_step),
        .tcp, .@"clear-keyed-tcp", .@"noise-tcp", .@"clear-keyed-relay", .@"noise-relay" => {
            run.step.dependOn(ctx.ocapn_install);
            run.step.dependOn(ctx.host_install);
            run.step.dependOn(ctx.driver_install);
            run.step.dependOn(ctx.tcp_install);
            run.step.dependOn(ctx.relay_install);
        },
        .onion => {},
    }
}
