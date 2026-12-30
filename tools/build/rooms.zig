//! The rooms application's build steps, registered as one subject the root
//! `build.zig` composes: the Zig clients (TCP and iroh), the hermetic
//! Deno process suite that rides `runtime-check`, the cross-language demos, the browser UI
//! serve steps, the `rooms-web-*` proof family, and the deploy bundle. The
//! product CLI (`glowcap apps rooms session`) is its own subject and stays in the
//! root beside the other CLI steps.
//!
//! The demos and serves are sibling steps of `check`, not members: they need
//! deno, and the iroh legs need cargo. `check` retains the isolated Zig suite
//! and a compile guard for every client variant, so an API change cannot rot a
//! client only the process steps run.
//!
//! One row joins `runtime-check`: `rooms-dm-reredeem` runs a proof that lives
//! in `apps/rooms/test/`, and a proof outside every gate is the one kind of red
//! nobody sees. See `DmDemo.runtime_gated`.

const std = @import("std");
const cargo = @import("cargo.zig");
const commands = @import("commands.zig");
const iroh_build = @import("iroh.zig");
const modules = @import("modules.zig");
const execution = @import("execution.zig");
const rooms_tests = @import("rooms/tests.zig");
const rooms_rust = @import("rooms/rust.zig");
const rooms_peers = @import("rooms/peers.zig");
const rooms_browser_front = @import("rooms/browser_front.zig");

/// What the rooms family draws from the root build graph. Everything here is
/// minted by the root before the family registers. The family adds no layer
/// of its own.
pub const Context = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    version: std.SemanticVersion,
    /// The public `glowcap` module.
    lib_mod: *std.Build.Module,
    iroh_resident_mod: *std.Build.Module,
    demo_rooms_cli_mod: *std.Build.Module,
    demo_usage_mod: *std.Build.Module,
    check_step: *std.Build.Step,
    runtime_gate: *execution.RuntimeGate,
    browser_preflight: *std.Build.Step,
    wasm_driver_install: *std.Build.Step,
    wasm_archives: *std.Build.Step,
    iroh_abi_step: *std.Build.Step,
    iroh_sidecar_archive: std.Build.LazyPath,
    /// The Rust client links only these static archives and the iroh and WebRTC
    /// companions.
    zig_archives: []const *std.Build.Step,
    /// The dynamic-install steps of exactly the archives the hermetic suite
    /// dlopens. The Rooms archive separately depends on the iroh companion.
    ocapn_install: *std.Build.Step,
    host_install: *std.Build.Step,
    driver_install: *std.Build.Step,
    tcp_install: *std.Build.Step,
    relay_install: *std.Build.Step,
    pin_port: ?u16,
    attach: bool,
};

/// One `rooms-web-*` proof: a Deno harness driving the served page or its
/// peers, needing the wasm module and the installed archives, plus a
/// Playwright Chromium for every row that opens a real browser and the iroh
/// C ABI companion for the rows that run the room over iroh.
const WebProof = struct {
    step_name: []const u8,
    description: []const u8,
    source: []const u8,
    /// Process containment above the scenario's diagnostic deadline. The
    /// proof reads this through GLOWCAP_PROOF_WRAPPER_SECONDS and keeps thirty
    /// seconds below it to report its own failure and clean up.
    wrapper_deadline_seconds: u16,
    needs_browser: bool = true,
    needs_iroh: bool = false,
    needs_archive: bool = false,
    /// The proof attaches browsers to the installed session process.
    needs_session: bool = false,
    /// The proof runs the installed stand-in ACP adapter through the real bot.
    needs_dev_bot: bool = false,
    /// The proof starts the installed IRC server against its own directory.
    needs_irc_server: bool = false,
    /// The proof holds the page to a wall-clock budget. A budget measured while
    /// the rest of the family competes for the same cores measures the
    /// contention, so `rooms-web-proofs` runs it after every other proof.
    measures_time: bool = false,
};

/// The website's Rooms captures: each a Deno script driving the shipped page
/// through browser peers it starts itself, run with a proof's wiring and
/// containment, and written as pictures rather than asserted.
const site_captures = [_]WebProof{
    .{ .step_name = "site-captures-rooms", .description = "Capture the team room, direct line, IRC, operations, and shared-session pictures (needs cargo + deno + a Playwright Chromium)", .source = "site/scripts/capture-rooms.ts", .wrapper_deadline_seconds = 600, .needs_irc_server = true },
    .{ .step_name = "site-captures-directories", .description = "Capture the three-directory session and its phone pictures (needs cargo + deno + a Playwright Chromium)", .source = "site/scripts/capture-rooms-directories.ts", .wrapper_deadline_seconds = 600 },
};

/// Rooms and ocapnviz filmed together as two reels for the site's explainer
/// video, with a capture's wiring, after the filmed captures. The root makes
/// it wait for the ocapnviz bundle it opens.
const film_traced: WebProof = .{ .step_name = "film-rooms-traced", .description = "Film two Rooms members talking while ocapnviz draws Rooms' own trace, as reels for the site's video in each of its faces (needs cargo + deno + a Playwright Chromium and the ocapnviz bundle)", .source = "site/scripts/film-rooms-traced.ts", .wrapper_deadline_seconds = 300 };

/// One host direct-message demo: a Deno scenario over the installed
/// archives, TCP only, no browser.
const DmDemo = struct {
    step_name: []const u8,
    description: []const u8,
    source: []const u8,
    /// Whether `runtime-check` runs it. Demos stay opt-in, while proofs under
    /// `apps/rooms/test/` must ride a gate so their contracts cannot rot.
    runtime_gated: bool = false,
};

pub const Registered = struct {
    services_install: *std.Build.Step,
    web_proofs: *std.Build.Step,
    /// The website's Rooms pictures, captured from the shipped page into
    /// `site/assets` by `site-captures`. The site render and preview depend
    /// on it, so no picture is ever a tracked file.
    site_captures: *std.Build.Step,
    /// The Rooms page exported under the site's assets by `site-rooms-page`.
    /// The site render depends on it the way it depends on the pictures.
    site_page: *std.Build.Step,
    /// The reels of Rooms traced in ocapnviz that the site's video shows, one
    /// run per face, dark first. The light run is the last Rooms film.
    film_traced: [2]*std.Build.Step,
    /// The generated browser module and its type declarations, which the
    /// repository's TypeScript check imports.
    browser_application: *std.Build.Step,
    /// The host-target clippy pass over the Rooms Rust workspace.
    rust_lint: *std.Build.Step,
};

pub fn register(ctx: Context) Registered {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const lib_mod = ctx.lib_mod;
    const check_step = ctx.check_step;
    const runtime_gate = ctx.runtime_gate;
    const peers = rooms_peers.register(b, runtime_gate, ctx.iroh_abi_step, ctx.zig_archives);
    const archive_install = peers.installed;
    const rust = rooms_rust.register(b, check_step, runtime_gate, ctx.wasm_archives, ctx.wasm_driver_install, peers.browser_installed, ctx.zig_archives);
    const browser_application = rust.browser_application;
    peers.web_build.dependOn(browser_application);

    const front = rooms_browser_front.register(.{
        .b = b,
        .target = target,
        .version = ctx.version,
        .runtime_gate = runtime_gate,
        .browser_application = browser_application,
        .archive_install = archive_install,
        .web_services = peers.web_build,
        .iroh_abi_step = ctx.iroh_abi_step,
        .ocapn_install = ctx.ocapn_install,
        .host_install = ctx.host_install,
        .driver_install = ctx.driver_install,
        .tcp_install = ctx.tcp_install,
        .relay_install = ctx.relay_install,
        .dev_bot = peers.dev_bot,
        .pin_port = ctx.pin_port,
    });
    const browser_assets = front.prepare;

    const rooms_client_exe = modules.glowcapExecutable(b, lib_mod, target, optimize, "glowcap-rooms-client", "apps/rooms/clients/zig/client.zig");
    rooms_client_exe.root_module.addImport("demo_rooms_cli", ctx.demo_rooms_cli_mod);
    rooms_client_exe.root_module.addImport("demo_usage", ctx.demo_usage_mod);
    // The default rooms client is TCP-only: a build option flips the iroh dial
    // path off so the `@import("iroh")` inside it is comptime-elided and the
    // hermetic build never pulls the Rust sidecar into its graph.
    const rooms_tcp_opts = b.addOptions();
    rooms_tcp_opts.addOption(bool, "iroh_enabled", false);
    rooms_client_exe.root_module.addOptions("rooms_client_build_options", rooms_tcp_opts);

    // The Zig front's own contracts, beside the Rust, Python, and Racket ones
    // under `rooms-terminal-client-test` below: watcher validation, the null
    // count and offer in a publication record, and the membership-ended notice.
    // All are pure over wire arguments and need no room server, so they ride
    // `check` as well.
    const rooms_client_tests = b.addTest(.{ .name = "rooms-client-test", .root_module = rooms_client_exe.root_module });
    const run_rooms_client_tests = execution.addZigTest(b, rooms_client_tests, .unit_test);
    check_step.dependOn(&run_rooms_client_tests.step);

    // Run that same TCP client by hand against a room you started yourself, so
    // the README's Zig one-liner is a real command: `zig build rooms-client --
    // <locator> <room> <nick> <line> [roster]` forwards everything after `--` to the
    // client. It is a convenience runner for the artifact the demo already
    // builds, not part of any gate.
    const rooms_client_run = execution.addArtifact(b, .{ .deterministic = 30 }, rooms_client_exe);
    rooms_client_run.addPassthruArgs();
    const rooms_client_step = b.step("rooms-client", "Run the Zig rooms chat client (one-shot); pass `-- <locator> <room> <nick> <line> [roster]`");
    rooms_client_step.dependOn(&rooms_client_run.step);

    // Read a server's live trace as lines. The trace capability has only ever had one
    // consumer, a browser, and a picture is the wrong tool for "what did this
    // peer do just now, in order". A convenience runner like the client above:
    // it runs until interrupted, so it belongs to no gate, and its posture is
    // the reader's patience rather than a deadline, `service`, the posture the
    // long-running rooms processes already take, for the same reason.
    const rooms_trace_tail = execution.addSystemCommand(b, .service, &.{
        "deno",
        "run",
        "--config=apps/rooms/deno.json",
        "--allow-ffi",
        "--allow-read",
        "--allow-net",
        "--allow-env",
        "apps/rooms/tools/trace_tail.ts",
    });
    rooms_trace_tail.addPassthruArgs();
    rooms_trace_tail.step.dependOn(archive_install);
    const rooms_trace_tail_cache = execution.addSystemCommand(b, .build_tool, &.{
        "deno",
        "cache",
        "--config=apps/rooms/deno.json",
        "apps/rooms/tools/trace_tail.ts",
    });
    rooms_trace_tail.step.dependOn(&rooms_trace_tail_cache.step);
    const rooms_trace_tail_step = b.step("rooms-trace-tail", "Tail a Rooms server's live trace as lines; pass `-- <sturdyref> [--json]` (the ROOMS-TRACE-LISTENING value, needs deno)");
    rooms_trace_tail_step.dependOn(&rooms_trace_tail.step);

    // The demo Zig clients only run under demo steps that need deno (and
    // cargo for the iroh variant), so an API or module-wiring change can rot
    // them unnoticed by every hermetic gate. Compile them under `check`,
    // compile-only, the same rot guard the bench-langs executables carry.
    check_step.dependOn(&rooms_client_exe.step);

    const rooms_server_test_step = rooms_tests.register(.{
        .b = b,
        .runtime_gate = runtime_gate,
        .ocapn_install = ctx.ocapn_install,
        .host_install = ctx.host_install,
        .driver_install = ctx.driver_install,
        .tcp_install = ctx.tcp_install,
        .relay_install = ctx.relay_install,
        .archive_install = archive_install,
        .wasm_install = browser_application,
        .browser_assets = browser_assets,
    });

    // The rooms cross-language application demo: one Zig-built client plus
    // the Rust server and the Deno/Python/Racket/Rust clients, all joining one
    // capability-secure chat room over TCP. It needs `deno` for the orchestrator and the Zig client, always built here. Python,
    // Racket, and Rust each join only when their runtime is on PATH; the demo
    // builds the Rust client itself when `cargo` is present and reports any
    // language it skipped rather than failing. So it is a sibling step, not part of
    // the hermetic gate. The server compatibility tests cover attached-room
    // cleanup, then the orchestrator (`apps/rooms/demos/demo.ts`) starts the
    // server, runs whichever clients are available, and asserts the all-to-all
    // broadcast among them.
    const rooms_demo = commands.addInstalledSystemRun(b, .{ .deterministic = 30 }, &.{"env"});
    rooms_peers.Binary.server.addEnv(rooms_demo);
    rooms_demo.step.dependOn(archive_install);
    rooms_demo.addArgs(&.{
        "deno",                     "run", "--config=apps/rooms/deno.json", "--allow-ffi", "--allow-read", "--allow-net", "--allow-run", "--allow-env",
        "apps/rooms/demos/demo.ts",
    });
    rooms_demo.addArtifactArg2(rooms_client_exe, .{}); // the Zig client's built path
    if (ctx.pin_port) |p| rooms_demo.addArg(b.fmt("--port={d}", .{p}));
    if (ctx.attach) rooms_demo.addArg("--attach");
    rooms_demo.step.dependOn(rooms_server_test_step);
    const rooms_demo_step = b.step("demo-rooms", "Run the cross-language rooms chat demo (needs deno; joins python3/racket/cargo clients when present)");
    rooms_demo_step.dependOn(&rooms_demo.step);

    // The small language fronts own behavior that their compilers cannot prove:
    // malformed watch callbacks fail closed, a membership-ended notice ends the
    // line stream, and slow readers cannot grow an unread queue forever. Keep
    // those contracts runnable without starting a room server, one test
    // runner per language; the Zig one also rides `check` above.
    const terminal_client_test_step = b.step("rooms-terminal-client-test", "Run the Zig, Rust, Python, and Racket terminal-client contract tests (needs cargo + python3 + racket)");
    terminal_client_test_step.dependOn(&run_rooms_client_tests.step);
    const rust_client_test = commands.addInstalledSystemRun(b, .child_bounded, &.{
        "cargo", "test", "--manifest-path", "apps/rooms/clients/rust/Cargo.toml", "--no-default-features",
    });
    cargo.addTargetRunner(rust_client_test, .{ .deadline = 30, .quiet_success = true });
    const python_client_test = commands.addInstalledSystemRun(b, .{ .deterministic = 30 }, &.{
        "python3", "-m", "unittest", "discover", "-s", "apps/rooms/clients/python", "-p", "test_room_client.py",
    });
    const racket_client_test = commands.addInstalledSystemRun(b, .{ .deterministic = 30 }, &.{
        "raco", "test", "apps/rooms/clients/racket/room-client.rkt",
    });
    terminal_client_test_step.dependOn(&rust_client_test.step);
    terminal_client_test_step.dependOn(&python_client_test.step);
    terminal_client_test_step.dependOn(&racket_client_test.step);

    // The standardized transport proof uses the same Rooms directory and client
    // behaviors with three independently owned host loops. The harness starts
    // Tor explicitly; each product edge installs the onion provider package into
    // an otherwise transport-empty generic driver.
    const rooms_onion_demo = commands.addInstalledSystemRun(b, .real_internet, &.{"env"});
    rooms_peers.Binary.server.addEnv(rooms_onion_demo);
    rooms_onion_demo.addArgs(&.{ "bash", "apps/rooms/demos/run-onion.sh" });
    rooms_onion_demo.step.dependOn(archive_install);
    const rooms_onion_demo_step = b.step("demo-rooms-onion", "Run the Rooms application over real Tor with one onion service and two independent peers (needs deno + tor + network)");
    rooms_onion_demo_step.dependOn(&rooms_onion_demo.step);

    // Four host direct-message scenarios over TCP, one table because their
    // wiring is identical and only the scenario differs.
    //
    //   demo-rooms-dm: the rooms-app face of the gifter handoff
    //     (`deno-gifter-handoff`): a rendezvous room introduces two members
    //     who then DM directly, room out of the path. Exercises the real rooms
    //     directory's `register`/`introduce` and a member's exported `dm`
    //     object, the three proofs (live cap, brand-new inbound, no relay)
    //     asserted. Its iroh sibling is `demo-rooms-dm-iroh`.
    //   demo-rooms-dm-reply: the bidirectional completion of the
    //     introduction: a Host publication reads its caller's connection
    //     through `currentSession()` and replies over it, so a non-listening
    //     caller (a browser peer) receives the reply on the connection it
    //     opened. Direct 2-party TCP, no room, no dial-back.
    //   demo-rooms-dm-back: the redeemed-introduction back-channel: a member
    //     answers a non-listening sender across a three-party handoff. The
    //     sender hosts a reply inbox on the redeemed direct connection
    //     (`Session.sendRedeeming`), so the member replies over it without
    //     dialing the sender. The Chromium-free sibling of
    //     `rooms-web-dm`, driving the same `room_client.ts` DirectMessage.
    //   rooms-dm-reredeem: redeem attribution is deterministic:
    //     `Session.sendRedeeming` resolves the direct exporter session from
    //     the reply's own route, so a re-redeem to an already-dialed exporter
    //     resolves the same live session even though it runs no new dial,
    //     the case a capture-window heuristic would surface as null
    //     (ADR-0034).
    const dm_demos = [_]DmDemo{
        .{ .step_name = "demo-rooms-dm", .description = "Rooms direct-message-by-introduction over TCP: a room introduces two members who then DM directly, room out of the path (needs deno)", .source = "apps/rooms/demos/dm_demo.ts" },
        .{ .step_name = "demo-rooms-dm-reply", .description = "A Host publication replies to its caller over the arriving connection via currentSession(), so a non-listening peer receives the reply (needs deno)", .source = "apps/rooms/demos/dm_reply_demo.ts" },
        .{ .step_name = "demo-rooms-dm-back", .description = "A member replies to a non-listening sender across a redeemed introduction: the sender hosts a reply inbox on the redeemed direct connection (sendRedeeming), room out of the path (needs deno)", .source = "apps/rooms/demos/dm_back_demo.ts" },
        .{ .step_name = "rooms-dm-reredeem", .description = "sendRedeeming resolves the direct exporter from the reply's route: a re-redeem to an already-dialed exporter resolves the same live session with no second dial (needs deno)", .source = "apps/rooms/test/proofs/dm_reredeem_proof.ts", .runtime_gated = true },
    };
    for (dm_demos) |demo| {
        const run = execution.addSystemCommand(b, .{ .deterministic = 30 }, &.{"env"});
        rooms_peers.Binary.server.addEnv(run);
        run.addArgs(&.{ "deno", "run", "--config=apps/rooms/deno.json", "--allow-run", "--allow-ffi", "--allow-read", "--allow-net", "--allow-env", demo.source });
        run.step.dependOn(archive_install);
        const cache = execution.addSystemCommand(b, .build_tool, &.{ "deno", "cache", "--config=apps/rooms/deno.json", demo.source });
        run.step.dependOn(&cache.step);
        run.step.dependOn(b.getInstallStep());
        b.step(demo.step_name, demo.description).dependOn(&run.step);
        if (demo.runtime_gated) runtime_gate.add(&run.step);
    }

    // The same rooms demo over iroh's encrypted QUIC. The Zig client is built as
    // a second, iroh-enabled artifact that links the Rust sidecar (so it can dial
    // an ocapn:// URI), and the cross-language clients reach the room through the
    // iroh C ABI companion library. Needs cargo (sidecar + iroh ABI) and deno, so
    // it is a sibling of `check`, like `iroh-session`.
    const rooms_client_iroh_mod = iroh_build.irohDriverModule(b, target, optimize, lib_mod, ctx.iroh_resident_mod, "apps/rooms/clients/zig/client.zig");
    const rooms_iroh_opts = b.addOptions();
    rooms_iroh_opts.addOption(bool, "iroh_enabled", true);
    rooms_client_iroh_mod.addOptions("rooms_client_build_options", rooms_iroh_opts);
    rooms_client_iroh_mod.addImport("demo_rooms_cli", ctx.demo_rooms_cli_mod);
    rooms_client_iroh_mod.addImport("demo_usage", ctx.demo_usage_mod);
    iroh_build.linkIrohSidecar(b, rooms_client_iroh_mod, target, ctx.iroh_sidecar_archive);
    const rooms_client_iroh_exe = b.addExecutable(.{ .name = "glowcap-rooms-client-iroh", .root_module = rooms_client_iroh_mod });
    // The client's `dialIroh` path lives behind `iroh_enabled`, so the TCP client
    // that rides `check` (above) compiles it out. Ride a second, cargo-free
    // compile guard on `check` with the flag on, externs stay unresolved, so a
    // core-API change through the iroh resident cannot break this consumer unseen.
    const rooms_client_iroh_check_mod = iroh_build.irohDriverModule(b, target, optimize, lib_mod, ctx.iroh_resident_mod, "apps/rooms/clients/zig/client.zig");
    rooms_client_iroh_check_mod.addOptions("rooms_client_build_options", rooms_iroh_opts);
    rooms_client_iroh_check_mod.addImport("demo_rooms_cli", ctx.demo_rooms_cli_mod);
    rooms_client_iroh_check_mod.addImport("demo_usage", ctx.demo_usage_mod);
    check_step.dependOn(&b.addObject(.{ .name = "rooms-client-iroh-check", .root_module = rooms_client_iroh_check_mod }).step);

    const rooms_demo_iroh = commands.addInstalledSystemRun(b, .{ .deterministic = 30 }, &.{"env"});
    rooms_peers.Binary.server.addEnv(rooms_demo_iroh);
    rooms_demo_iroh.step.dependOn(archive_install);
    rooms_demo_iroh.addArgs(&.{
        "deno",                     "run", "--config=apps/rooms/deno.json", "-A", "--unstable-ffi",
        "apps/rooms/demos/demo.ts",
    });
    rooms_demo_iroh.addArtifactArg2(rooms_client_iroh_exe, .{}); // the iroh-enabled Zig client
    rooms_demo_iroh.addArg("--transport=iroh");
    if (ctx.pin_port) |p| rooms_demo_iroh.addArg(b.fmt("--port={d}", .{p}));
    // The cross-language clients and Rooms server dial iroh through the iroh
    // C ABI companion library, so it must be built and installed first.
    rooms_demo_iroh.step.dependOn(ctx.iroh_abi_step);
    const rooms_demo_iroh_step = b.step("demo-rooms-iroh", "Run the cross-language rooms demo over iroh's encrypted QUIC (needs cargo + deno; joins python3/racket/cargo clients when present)");
    rooms_demo_iroh_step.dependOn(&rooms_demo_iroh.step);

    // The iroh sibling of `demo-rooms-dm`: a room introduces two members who then
    // DM directly, every hop over iroh's encrypted QUIC. The cross-endpoint proof
    // that a gift can name an exporter reachable only by a dial hint (an iroh
    // endpoint's direct addresses) and a recipient redeems it by dialing that
    // endpoint directly, no discovery service and no relay. Three iroh endpoints:
    // two client hosts plus the Rooms server process. Needs cargo (the sidecar +
    // iroh ABI companion) and deno, so it is a sibling of `check`.
    const rooms_dm_iroh = commands.addInstalledSystemRun(b, .{ .deterministic = 30 }, &.{"env"});
    rooms_peers.Binary.server.addEnv(rooms_dm_iroh);
    rooms_dm_iroh.step.dependOn(archive_install);
    rooms_dm_iroh.addArgs(&.{
        "deno",                             "run", "--config=apps/rooms/deno.json", "-A", "--unstable-ffi",
        "apps/rooms/demos/dm_demo_iroh.ts",
    });
    rooms_dm_iroh.step.dependOn(ctx.iroh_abi_step);
    b.step("demo-rooms-dm-iroh", "Rooms DM-by-introduction over iroh: a room introduces two members who then DM directly over encrypted QUIC, room out of the path (needs cargo + deno)")
        .dependOn(&rooms_dm_iroh.step);

    // The discovery sibling of `demo-rooms-dm-iroh`: the same three-party handoff,
    // but every hop reaches its partner by node id ALONE over real n0 discovery
    // (relays + DNS/pkarr): the give names the exporter by id with no
    // direct-address hints, and the recipient resolves that id. Like
    // `iroh-reachability`, it touches public n0 infrastructure and pkarr-propagation
    // timing, so it is opt-in and never part of `check`; the offline, deterministic
    // proof of the same handoff is `demo-rooms-dm-iroh` (the Direct posture).
    const rooms_dm_iroh_discovery = commands.addInstalledSystemRun(b, .real_internet, &.{"env"});
    rooms_peers.Binary.server.addEnv(rooms_dm_iroh_discovery);
    rooms_dm_iroh_discovery.step.dependOn(archive_install);
    rooms_dm_iroh_discovery.addArgs(&.{
        "deno",                                       "run", "--config=apps/rooms/deno.json", "-A", "--unstable-ffi",
        "apps/rooms/demos/dm_demo_iroh_discovery.ts",
    });
    rooms_dm_iroh_discovery.step.dependOn(ctx.iroh_abi_step);
    b.step("demo-rooms-dm-iroh-discovery", "Opt-in: rooms DM-by-introduction over iroh by node id ALONE through n0 discovery (relays + DNS/pkarr), no direct-address hints (needs cargo + deno + internet)")
        .dependOn(&rooms_dm_iroh_discovery.step);

    // The rooms browser-peer proof: a wasm browser peer drives the real
    // room directory through
    // the Rooms web server's `/relay` byte pipe, no dlopen and no JSON bridge in its process.
    // Needs the wasm module and the installed archives (rooms-web and the room server
    // are Rust child processes). A sibling step (needs deno), not folded into the
    // Zig-hermetic `check`.
    const rooms_web_relay_peer = commands.addRootedSystemCommand(b, .{ .deterministic = 30 }, &.{"env"});
    rooms_peers.Binary.server.addEnv(rooms_web_relay_peer);
    rooms_web_relay_peer.addArgs(&.{
        "deno",                                       "run", "--config=apps/rooms/deno.json", "--allow-ffi", "--allow-read", "--allow-net", "--allow-run", "--allow-env",
        "apps/rooms/test/proofs/relay_peer_proof.ts",
    });
    rooms_web_relay_peer.has_side_effects = true;
    rooms_web_relay_peer.step.dependOn(browser_application);
    rooms_web_relay_peer.step.dependOn(archive_install);
    rooms_web_relay_peer.step.dependOn(b.getInstallStep());
    const rooms_web_relay_peer_step = b.step("rooms-web-relay-peer", "Prove a wasm browser peer drives the room directory through the Rooms web server's /relay byte pipe (needs deno)");
    rooms_web_relay_peer_step.dependOn(&rooms_web_relay_peer.step);

    // The rooms-web proof family: every row is a Deno harness needing the wasm
    // module and the installed archives, plus a real headless Playwright
    // Chromium, and the rows that run the room over iroh add the iroh C ABI
    // companion (cargo). All are siblings of `check`, never members. Each
    // row's `.source` header says what its proof claims.
    const web_proofs = [_]WebProof{
        .{ .step_name = "rooms-web-page", .description = "Prove the whole rooms page runs as a browser peer: join a room through /relay and round-trip a line over the room capability (needs deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/page_proof.ts", .wrapper_deadline_seconds = 480 },
        .{ .step_name = "rooms-web-admission", .description = "Prove browser admission preserves drafts, attachment custody, cleanup and unrelated progress", .source = "apps/rooms/test/proofs/admission_proof.ts", .wrapper_deadline_seconds = 120 },
        .{ .step_name = "rooms-web-notices", .description = "Prove notices, late answers, record scrolling, card growth and the operator's row choices on the page's own parts", .source = "apps/rooms/test/proofs/notices_proof.ts", .wrapper_deadline_seconds = 150 },
        .{ .step_name = "rooms-web-responsiveness", .description = "Prove stable Rooms presentation, delayed progress and bounded input latency over the production transport", .source = "apps/rooms/test/proofs/responsiveness_proof.ts", .wrapper_deadline_seconds = 180, .measures_time = true },
        .{ .step_name = "rooms-web-link-preview", .description = "Prove link previews reconcile ready, retry, remove, image-failure and delivered-fallback states using Rooms controls on the real page (needs deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/link_preview_proof.ts", .wrapper_deadline_seconds = 120 },
        .{ .step_name = "rooms-web-shared-session", .description = "Prove two browser profiles attach to one durable Rooms session process and mirror its member, selection, draft, lines, and capability vault (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/shared_session_proof.ts", .wrapper_deadline_seconds = 330, .needs_session = true },
        .{ .step_name = "rooms-web-bot-invitations", .description = "Prove a bot can enter private rooms through reviewed and unattended invitations", .source = "apps/rooms/test/proofs/bot_invitations_proof.ts", .wrapper_deadline_seconds = 150, .needs_session = true, .needs_dev_bot = true },
        .{ .step_name = "rooms-web-agent-session", .description = "Prove a room member opens an agent session, answers a question, and stops a turn after reloading", .source = "apps/rooms/test/proofs/agent_session_proof.ts", .wrapper_deadline_seconds = 120, .needs_session = true, .needs_dev_bot = true },
        .{ .step_name = "rooms-web-agent-reload", .description = "Prove a room asker can answer after reload and stop after a lost connection, and a different member under the same nickname can do neither", .source = "apps/rooms/test/proofs/agent_reload_proof.ts", .wrapper_deadline_seconds = 150, .needs_session = true, .needs_dev_bot = true, .needs_iroh = true },
        .{ .step_name = "rooms-web-agent-direct-reload", .description = "Prove a browser can resume and answer or stop a pending bot question in a DM after reload without retaining conversation history", .source = "apps/rooms/test/proofs/agent_direct_reload_proof.ts", .wrapper_deadline_seconds = 120, .needs_session = true, .needs_dev_bot = true },
        .{ .step_name = "rooms-web-operations-refresh", .description = "Prove Rust operations pagination, latest search, credential removal and reload on the real page (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/operations_refresh_proof.ts", .wrapper_deadline_seconds = 210 },
        .{ .step_name = "rooms-web-hosted-session", .description = "Prove a browser-hosted local session attaches from a different Rooms page through its named iroh signaling directory (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/hosted_session_proof.ts", .wrapper_deadline_seconds = 210, .needs_iroh = true },
        .{ .step_name = "rooms-web-reconnect", .description = "Prove the rooms page survives losing its iroh room server: it refreshes changed routing hints without changing authority, then re-enters a listed room by name and a private room by its retained link (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/reconnect_proof.ts", .wrapper_deadline_seconds = 210, .needs_iroh = true },
        .{ .step_name = "rooms-web-dm", .description = "Prove the rooms page sends a direct message from a real browser: redeem a room introduction and dial the member's iroh endpoint through /relay, delivered off-room (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_proof.ts", .wrapper_deadline_seconds = 150, .needs_iroh = true },
        .{ .step_name = "rooms-web-dm-tabs", .description = "Prove two browser tabs direct-message each other on the default Fastest route, where the dialing Host races WebRTC and the relay and both cards name the route that won, including closing and reopening the introduced line (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_tabs_proof.ts", .wrapper_deadline_seconds = 210 },
        .{ .step_name = "rooms-web-dm-trace", .description = "Prove a browser-to-browser direct message reaches the live timeline endpoint (ADR-0040): each tab publishes its own trace, the endpoint scopes both producers' session ids apart and carries both ends of the wire, and the room stays off the DM's path (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_trace_proof.ts", .wrapper_deadline_seconds = 180 },
        .{ .step_name = "rooms-web-trace-lifecycle", .description = "Prove the live timeline draws a member's whole life in a room, counted through ocapnviz's own converter: two tabs in a room are three peers and two sessions, a direct message adds a session between the members with the room off its path, leaving the room keeps the session and drops the nickname, closing the direct message closes its session from either end, and a tab going away takes its peer and both its sessions (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/trace_lifecycle_proof.ts", .wrapper_deadline_seconds = 330 },
        .{ .step_name = "rooms-web-dm-deno", .description = "Prove a Deno peer on the C library cold-dials a browser member by sealed relay rendezvous (ADR-0034). The tab, on the default Fastest route, is reached by the relay route its listing carries because the Deno peer has no WebRTC, the Deno peer's Host redeems through its relay provider, the encrypted session opens Deno-to-tab off-room, and the reply rides back over the arriving connection (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_deno_dial_proof.ts", .wrapper_deadline_seconds = 150 },
        .{ .step_name = "rooms-web-dm-noise", .description = "Prove two browser members direct-message through the Rooms server over an end-to-end Noise-sealed session: one managed browser connector cold-dials the other's rendezvous and the reply rides back off-room (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_noise_relay_proof.ts", .wrapper_deadline_seconds = 150 },
        .{ .step_name = "rooms-web-dm-webrtc", .description = "Prove two browser members direct-message over a WebRTC DataChannel by redeeming a webrtc handoff give (ADR-0035): the room directory carries only signaling, the live timeline must name webrtc rather than keyed-relay, the card names the browser-to-browser path, and the reply rides back over the arriving connection (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_webrtc_proof.ts", .wrapper_deadline_seconds = 80 },
        .{ .step_name = "rooms-web-dm-fastest", .description = "Prove the dialing Host races WebRTC and the sealed relay to a browser member on the default Fastest route, on a page with a server (ADR-0036): with non-proxied UDP disabled the line opens over noise-relay within a relay dial with no bound to wait out, with UDP allowed both cards name whichever route won and the losing route leaves no session standing, and in both scenes the reply rides back and neither tab's Browser trouble holds a signaling failure (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_route_fastest_proof.ts", .wrapper_deadline_seconds = 130 },
        .{ .step_name = "rooms-web-dm-fallback", .description = "Prove a browser direct message in **Browser to browser** mode falls back to the Rooms server's sealed relay when ICE finds no route: Chromium runs with non-proxied UDP disabled, the offerer's connect bound reports the failure, the line opens over noise-relay within that bound plus a relay dial, its card names the server as the path, and the reply rides back (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_route_fallback_proof.ts", .wrapper_deadline_seconds = 80 },
        .{ .step_name = "rooms-web-dm-session-webrtc", .description = "Prove the Rooms session process and browser members direct-message over WebRTC DataChannels in both directions: the process runs with --dial-transports=tcp,webrtc and no relay, its Host reaches one member, on the page's default Fastest route, by WebRTC through the room that introduced it, and answers a second member's offer that the room delivers to its answering inbox. The live timeline names a new webrtc session for each and no keyed-relay one (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_session_webrtc_proof.ts", .wrapper_deadline_seconds = 150, .needs_session = true },
        .{ .step_name = "rooms-web-relay-door", .description = "Prove the published page, with no Rooms server, reaches a directory through its declared noise-relay door, names a relay nothing answers at, asks for a server only for the doors it cannot open, keeps every address below the path it is published at, and with WebRTC unable to find a route a direct message there asks for a server while Settings shows no second route (needs deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/relay_door_proof.ts", .wrapper_deadline_seconds = 180 },
        .{ .step_name = "rooms-web-routes", .description = "Prove the rooms page's address is a shareable place to stand: a cold /room/<name> link arrives named, opening writes its address, back and forward walk it with the view and ask before dropping words typed on the room's card and not over a member's card that stays, a room that opens late leaves the page to words typed meanwhile, following an address never moves the sidebar, a private room's key stays out of it, the join card standing in for a link reflects what that link gates rather than what was used last, an empty nickname uses its displayed directory grant, and an unanswered address folds back to the front (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/routes_proof.ts", .wrapper_deadline_seconds = 210 },
        .{ .step_name = "rooms-web-manager", .description = "Prove a reloaded workspace re-enters the rooms it manages by name and keeps its saved manager capability usable rather than merely drawn (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/room_manager_proof.ts", .wrapper_deadline_seconds = 270 },
        .{ .step_name = "rooms-web-boot-theme", .description = "Prove the page's first paint is the theme the reader left, guessed from the stored workspace before any application code exists, and that a browser holding no workspace is left to its own preference (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/boot_theme_proof.ts", .wrapper_deadline_seconds = 120 },
        .{ .step_name = "rooms-web-private", .description = "Prove a private room is reachable only by the reference to it: it is in no room list, naming the same thing opens a different room, handing it over is what puts somebody else in it, and declining leaves them out (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/private_room_proof.ts", .wrapper_deadline_seconds = 270 },
        .{ .step_name = "rooms-web-dm-foreign", .description = "Prove a visitor can start a direct message in a room they joined: the tab holds its own page's directory and the one it went to, and the redeem signals through the directory that introduced the member rather than through whichever was opened first (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_foreign_room_proof.ts", .wrapper_deadline_seconds = 210 },
        .{ .step_name = "rooms-web-dm-retarget", .description = "Prove a nickname changing hands cannot move a direct conversation: the member leaves, someone else is granted the name, and a message typed into the original conversation reaches nobody and says why (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_retarget_proof.ts", .wrapper_deadline_seconds = 210 },
        .{ .step_name = "rooms-web-dm-reopen", .description = "Prove reopening a closed direct conversation opens a second connection and that the second one carries: the live timeline must show the first session gone and a session id nobody had seen, and the reply must ride back over it, run once over webrtc and once over noise-relay (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/dm_reopen_proof.ts", .wrapper_deadline_seconds = 330 },
        .{ .step_name = "rooms-web-visits", .description = "Prove fresh visits to the Rooms page: how it opens, says why it cannot, chooses a server, moves its log, fits a phone and passes a sign-in proxy (needs deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/page_visits_proof.ts", .wrapper_deadline_seconds = 300 },
        .{ .step_name = "rooms-web-archive", .description = "Prove a member shares text and a picture from their own session's history, selects a durable archive peer, a generation split across two archives reads back as one account under both keepers, and a fresh browser profile recovers direct-message history from the same sturdyref (needs cargo + deno + a Playwright Chromium)", .source = "apps/rooms/test/proofs/archive_peer_proof.ts", .wrapper_deadline_seconds = 150, .needs_iroh = true, .needs_archive = true },
    };
    const web_proofs_step = b.step("rooms-web-proofs", "Run every browser proof of the shipped Rooms page (needs cargo + deno + a Playwright Chromium). The proofs run concurrently, so a green run needs the machine to carry them: under fleet load the heaviest proofs (iroh dials) can exceed their wrapper deadline while passing alone through their own step.");
    // CI runs the family as shards, each under its own gate deadline.
    const web_proof_shard = execution.shardOption(b, "rooms-web-proof-shard", "Run only the k-th of n interleaved slices of rooms-web-proofs, as k/n (default 1/1)");
    var concurrent: [web_proofs.len]*std.Build.Step = undefined;
    var concurrent_len: usize = 0;
    for (web_proofs, 0..) |proof, position| {
        const run = webProofRun(ctx, proof, archive_install, peers, browser_assets);
        b.step(proof.step_name, proof.description).dependOn(&run.step);
        if (proof.measures_time or !web_proof_shard.selects(position)) continue;
        web_proofs_step.dependOn(&run.step);
        concurrent[concurrent_len] = &run.step;
        concurrent_len += 1;
    }
    // A timed proof's own step stays standalone; the family gets a second
    // instance of it, ordered after every concurrent proof has finished.
    for (web_proofs, 0..) |proof, position| {
        if (!proof.measures_time or !web_proof_shard.selects(position)) continue;
        const run = webProofRun(ctx, proof, archive_install, peers, browser_assets);
        for (concurrent[0..concurrent_len]) |step| run.step.dependOn(step);
        web_proofs_step.dependOn(&run.step);
    }

    // The website's product pictures: the same wiring as a browser proof,
    // writing WebP captures into the site's asset directory, where Zine
    // reads them and `.gitignore` keeps them out of the tree.
    const site_captures_step = b.step("site-captures", "Capture the Rooms pictures the website shows into site/assets from the shipped page (needs cargo + deno + a Playwright Chromium)");
    for (site_captures) |proof| {
        const run = webProofRun(ctx, proof, archive_install, peers, browser_assets);
        run.addArg("--out=site/assets");
        b.step(proof.step_name, proof.description).dependOn(&run.step);
        site_captures_step.dependOn(&run.step);
    }
    // The site's video films the same scenes as reels, once in each of the
    // site's faces. Only the video asks for them, so a site build films
    // nothing. These runs keep their pictures apart from the site's, and a
    // reel filmed beside another browser runs long, so they wait for the
    // site's captures and run one at a time, the traced film after the rest
    // in each face.
    var previous_film: *std.Build.Step = site_captures_step;
    const film_traced_step = b.step(film_traced.step_name, film_traced.description);
    var film_traced_runs: [2]*std.Build.Step = undefined;
    for ([_][]const u8{ "dark", "light" }, &film_traced_runs) |theme, *traced| {
        const reels = b.fmt("--reels=zig-out/site-video/reels/{s}", .{theme});
        const face = b.fmt("--theme={s}", .{theme});
        for (site_captures) |proof| {
            const run = webProofRun(ctx, proof, archive_install, peers, browser_assets);
            run.addArgs(&.{ "--out=zig-out/site-video/stills", reels, face });
            run.step.dependOn(previous_film);
            previous_film = &run.step;
        }
        const film_traced_run = webProofRun(ctx, film_traced, archive_install, peers, browser_assets);
        film_traced_run.addArg(face);
        film_traced_run.step.dependOn(previous_film);
        film_traced_step.dependOn(&film_traced_run.step);
        traced.* = &film_traced_run.step;
        previous_film = &film_traced_run.step;
    }

    return .{
        .services_install = archive_install,
        .web_proofs = web_proofs_step,
        .site_captures = site_captures_step,
        .site_page = front.site_page,
        .film_traced = film_traced_runs,
        .browser_application = browser_application,
        .rust_lint = rust.lint,
    };
}

/// One browser proof's run, wired to everything the shipped page needs.
fn webProofRun(ctx: Context, proof: WebProof, archive_install: *std.Build.Step, peers: rooms_peers.Peers, browser_assets: *std.Build.Step) *std.Build.Step.Run {
    const b = ctx.b;
    const run = commands.addRootedSystemCommand(b, .{ .browser_proof = proof.wrapper_deadline_seconds }, &.{"env"});
    rooms_peers.Binary.web.addEnv(run);
    if (proof.needs_archive) {
        rooms_peers.Binary.archive.addEnv(run);
        run.step.dependOn(archive_install);
    }
    if (proof.needs_session) {
        rooms_peers.Binary.session.addEnv(run);
        run.step.dependOn(archive_install);
    }
    if (proof.needs_dev_bot) {
        rooms_peers.Binary.dev_bot.addEnv(run);
        run.step.dependOn(peers.dev_bot);
    }
    if (proof.needs_irc_server) {
        rooms_peers.Binary.irc_server.addEnv(run);
        run.step.dependOn(archive_install);
    }
    {
        rooms_peers.Binary.server.addEnv(run);
        run.step.dependOn(peers.web_build);
    }
    // `--check` type-checks the entry and its imports, as `deno task static`
    // does in CI, so a type error fails where the proof runs. A cold check
    // spends the wrapper's margin, not the scenario's own seconds.
    // The proof derives its scenario deadline from this wrapper deadline.
    run.addArg(b.fmt("GLOWCAP_PROOF_WRAPPER_SECONDS={d}", .{proof.wrapper_deadline_seconds}));
    run.addArgs(&.{ "deno", "run", "--check", "--config=apps/rooms/deno.json", "--allow-all", proof.source });
    // Each proof binds free loopback ports, owns its process group and
    // temporary state, so the family runs concurrently up to `-j`, apart
    // from a proof that `measures_time`.
    // Capturing output keeps it out of the runtime gate's exclusive
    // stdio lock; a failure still reports the proof's captured stderr.
    run.expectExitCode(0);
    const cache = execution.addSystemCommand(b, .build_tool, &.{ "deno", "cache", "--config=apps/rooms/deno.json", proof.source });
    run.step.dependOn(&cache.step);
    run.has_side_effects = true;
    if (proof.needs_browser) run.step.dependOn(ctx.browser_preflight);
    // Prepare once before launching the concurrent family. Each proof
    // pins a concrete generation through its prepared web front.
    run.step.dependOn(browser_assets);
    if (proof.needs_iroh) run.step.dependOn(ctx.iroh_abi_step);
    run.step.dependOn(ctx.ocapn_install);
    run.step.dependOn(ctx.host_install);
    run.step.dependOn(ctx.driver_install);
    run.step.dependOn(ctx.tcp_install);
    run.step.dependOn(ctx.relay_install);
    return run;
}
