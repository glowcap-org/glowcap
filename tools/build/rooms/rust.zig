//! Rust application contracts share their test body between host
//! and browser Wasm. Browser execution remains opt-in like the Rooms page tests.
const std = @import("std");
const cargo = @import("../cargo.zig");
const commands = @import("../commands.zig");
const execution = @import("../execution.zig");
const Binary = @import("peers.zig").Binary;

pub const Registered = struct {
    /// The generated browser module and its type declarations.
    browser_application: *std.Build.Step,
    /// The host-target clippy pass over the Rooms workspace, which `rust-lint`
    /// also requires.
    lint: *std.Build.Step,
};

pub fn register(b: *std.Build, check_step: *std.Build.Step, runtime_gate: *execution.RuntimeGate, wasm_archives: *std.Build.Step, wasm_driver: *std.Build.Step, peers: *std.Build.Step, zig_archives: []const *std.Build.Step) Registered {
    const layouts = commands.addRootedSystemCommand(b, .build_tool, &.{
        "deno", "run", "--allow-read", "--allow-write", "tools/wasm/rust_layouts.ts",
    });
    layouts.step.dependOn(wasm_driver);
    // The target descriptor and archive-owned field inventory are two inputs
    // of this projection. Regenerate names before reading them so a combined
    // generation command cannot race new Wasm layouts against an old inventory.
    layouts.step.dependOn(&b.top_level_steps.get("gen-binding-ffi-layouts").?.step);
    b.step("gen-rust-wasm-layouts", "Generate Rust layout constants and fingerprints from the compiled wasm32 C ABI").dependOn(&layouts.step);
    const layout_check = commands.addRootedSystemCommand(b, .{ .deterministic = 30 }, &.{
        "deno", "run", "--allow-read", "tools/wasm/rust_layouts.ts", "--check",
    });
    layout_check.step.dependOn(wasm_driver);
    layout_check.step.dependOn(&b.top_level_steps.get("gen-binding-ffi-layouts-check").?.step);
    b.step("gen-rust-wasm-layouts-check", "Verify Rust layout constants and fingerprints match the compiled wasm32 C ABI").dependOn(&layout_check.step);
    check_step.dependOn(&layout_check.step);
    const application = @import("browser.zig").register(b, wasm_archives, &layout_check.step);
    const projection_cost = commands.addRootedSystemCommand(b, .benchmark, &.{ "deno", "run", "--config=apps/rooms/deno.json", "--allow-all", "apps/rooms/tools/projection_bench.ts" });
    projection_cost.step.dependOn(application.production);
    b.step("bench-rooms-projection", "Count conversation and line-custody visits in the production Rooms projection").dependOn(&projection_cost.step);
    application.startup.step.dependOn(peers);
    // The build budget for every test run below: the same workspace selection
    // builds every test executable, so feature unification across the members
    // matches the runs.
    const compile = commands.addRootedSystemCommand(b, .build_tool, &.{
        "cargo", "test", "--quiet", "--locked", "--no-run", "--manifest-path", "apps/rooms/rust/Cargo.toml",
    });
    // Native proofs do not consume shared core libraries, headers or the CLI.
    // Keep archive freshness without rebuilding the full default installation.
    for (zig_archives) |archive| compile.step.dependOn(archive);
    // Each run below starts its test executables through Cargo's target
    // runner (`cargo.addTargetRunner`), so a 30-second deadline times one
    // executable from its own start. Cargo's freshness check and any wait on a
    // lock another Cargo step in this workspace holds come before it.
    // Libtest's `--quiet` stays out of the whole-executable runs, so the log
    // of a deadline or a failure lists every test that finished.
    const maximum_foreign_prefix = "session_foreign::maximum_session_foreign_";
    const maximum_step = b.step("rooms-session-foreign-test", "Run maximum foreign session admission, capacity refusal and cold-source replacement traces (needs cargo)");
    // Chain the maximum-population traces so they do not contend with one
    // another.
    var previous: *std.Build.Step = &compile.step;
    inline for (.{
        "admission_preserves_every_exact_identity",
        "capacity_refusal_preserves_the_cold_graph",
        "replacement_and_cold_copy_preserve_receipt_replay",
    }) |scenario| {
        inline for (.{ "sqlite", "lmdb" }) |engine| {
            const maximum = commands.addRootedSystemCommand(b, .child_bounded, &.{
                "cargo", "test", "--quiet", "--locked", "--manifest-path", "apps/rooms/rust/Cargo.toml", "--lib",
            });
            cargo.addTargetRunner(maximum, .{ .deadline = 30 });
            maximum.addArgs(&.{ "--", "--exact", maximum_foreign_prefix ++ scenario ++ "_on_" ++ engine });
            // An exact selector must execute its witness, including after a
            // rename. The executable that holds the test prints it.
            execution.expectStdOutMatch(maximum, "test result: ok. 1 passed;");
            maximum.step.dependOn(previous);
            setLibraryEnvironment(maximum);
            previous = &maximum.step;
        }
    }
    maximum_step.dependOn(previous);
    const workspace_tests = commands.addRootedSystemCommand(b, .child_bounded, &.{
        "cargo", "test", "--locked", "--manifest-path", "apps/rooms/rust/Cargo.toml", "--tests",
    });
    cargo.addTargetRunner(workspace_tests, .{ .deadline = 30, .quiet_success = true });
    workspace_tests.addArgs(&.{ "--", "--skip", maximum_foreign_prefix, "--skip", "session_executor::" });
    workspace_tests.step.dependOn(maximum_step);
    // Rustdoc compiles each documentation test when it runs it, so no deadline
    // can time the test alone. The workspace's doc tests run as their own
    // Cargo step under the build budget, and only the deadline of the gate that
    // runs this step (`ci/gates.py`) bounds a hang.
    const doc_tests = commands.addRootedSystemCommand(b, .build_tool, &.{
        "cargo", "test", "--quiet", "--locked", "--manifest-path", "apps/rooms/rust/Cargo.toml", "--doc",
    });
    execution.confineIrcToLoopback(doc_tests);
    // Executor scenarios own their executables' deadlines separately from the
    // other workspace tests. Every run selects the same Cargo workspace,
    // preserving feature unification and the complete test set.
    const executor_tests = commands.addRootedSystemCommand(b, .child_bounded, &.{
        "cargo", "test", "--locked", "--manifest-path", "apps/rooms/rust/Cargo.toml", "--lib",
    });
    cargo.addTargetRunner(executor_tests, .{ .deadline = 30, .quiet_success = true });
    executor_tests.addArgs(&.{ "--", "session_executor::" });
    executor_tests.step.dependOn(&workspace_tests.step);
    doc_tests.step.dependOn(&compile.step);
    doc_tests.step.dependOn(&executor_tests.step);
    // Where the test executables find glowcap's installed shared libraries at
    // load time, the way `rust-test` already binds its own.
    //
    // Every proof run selects this workspace, so Cargo unifies features across
    // its members and the crates that link a transport hand that link to every
    // test binary built beside them. `-p rooms-glowcap --lib` on its own enables
    // no transport and needs nothing; the same tests under the workspace run
    // need `libglowcap_net_transport_iroh`, and without this resolved they fail
    // to start rather than to assert, a loader error with no test name in it.
    for ([_]*std.Build.Step.Run{ compile, workspace_tests, doc_tests, executor_tests }) |run| setLibraryEnvironment(run);
    const rust_test_step = b.step("rooms-rust-test", "Run portable Rooms application and Rust/Zig static linking contracts on the host (needs cargo)");
    rust_test_step.dependOn(&executor_tests.step);
    rust_test_step.dependOn(&doc_tests.step);
    // The one rustfmt check of the Rooms workspace: `rooms-rust-test` and
    // `bindings-fmt-check` both depend on it.
    const fmt_check_step = b.step("rooms-rust-fmt-check", "Check the Rooms Rust workspace's rustfmt formatting (needs cargo)");
    fmt_check_step.dependOn(&cargo.rustFmtCheck(b, "apps/rooms/rust/Cargo.toml").step);
    rust_test_step.dependOn(fmt_check_step);
    const admission_cost = commands.addRootedSystemCommand(b, .benchmark, &.{
        "cargo", "run",                   "--quiet",   "--locked",       "--release", "--manifest-path", "apps/rooms/rust/Cargo.toml",
        "-p",    "rooms-contract-proofs", "--example", "admission_cost",
    });
    setLibraryEnvironment(admission_cost);
    admission_cost.step.dependOn(&compile.step);
    b.step("bench-rooms-admission", "Measure admission cost and enforce zero steady policy allocations").dependOn(&admission_cost.step);
    rust_test_step.dependOn(&admission_cost.step);
    runtime_gate.add(rust_test_step);

    // Clippy over every crate and target, so the Rust that ships the host
    // peers holds the same floor the Zig does.
    //
    // The clippy half of that floor is declared in `[workspace.lints]` rather
    // than here, so rust-analyzer and a hand-run `cargo clippy` reach the same
    // verdict this does. `-D warnings` stays for the rustc lints the table does
    // not name, and for the `--all-targets` compile.
    const lint = commands.addRootedSystemCommand(b, .build_tool, &.{
        "cargo",       "clippy",        "--quiet",    "--locked",                 "--manifest-path", "apps/rooms/rust/Cargo.toml",
        "--workspace", "--all-targets", "--features", "rooms-services/processes", "--features",      "rooms-product/test-support",
        "--",          "-D",            "warnings",
    });
    // Metadata checking does not link the C archives. An explicit path avoids
    // download discovery without installing unrelated transport artifacts.
    commands.setLibDir(lint, .host);
    const lint_step = b.step("rooms-rust-lint", "Lint the Rooms Rust workspace with clippy, warnings denied (needs cargo)");
    lint_step.dependOn(&lint.step);
    // The pass above builds the product and the services with
    // `test-support`, which carries the fault points and stand-ins, so the
    // shipped cfg arms of both are read again without it: the product's
    // binaries and the services library they link, with the feature they
    // ship with.
    const shipped_lint = commands.addRootedSystemCommand(b, .build_tool, &.{
        "cargo",      "clippy",                   "--quiet", "--locked", "--manifest-path", "apps/rooms/rust/Cargo.toml",
        "-p",         "rooms-product",            "--bins",  "-p",       "rooms-services",  "--lib",
        "--features", "rooms-services/processes", "--",      "-D",       "warnings",
    });
    commands.setLibDir(shipped_lint, .host);
    shipped_lint.step.dependOn(&lint.step);
    lint_step.dependOn(&shipped_lint.step);
    // The browser crates compile most of their bodies only under
    // `cfg(target_arch = "wasm32")`, which the pass above never reads, so the
    // same verdict is read again for the Wasm target. The binding's build
    // script asserts the Wasm archives exist, so this waits for them.
    const wasm_lint = commands.addRootedSystemCommand(b, .build_tool, &.{"env"});
    commands.addLibDirArg(wasm_lint, .wasm);
    wasm_lint.addArgs(&.{
        "cargo", "clippy",        "--quiet",  "--locked",              "--manifest-path", "apps/rooms/rust/Cargo.toml",
        "-p",    "rooms-browser", "-p",       "rooms-contract-proofs", "--target",        "wasm32-unknown-unknown",
        "--",    "-D",            "warnings",
    });
    wasm_lint.step.dependOn(wasm_archives);
    lint_step.dependOn(&wasm_lint.step);
    // The proofs' `async-host` feature is the browser proof host, and the pass
    // above never compiles it, so a Host-only import in its test support
    // reached the browser unseen. Read it again with the feature on.
    const wasm_host_lint = commands.addRootedSystemCommand(b, .build_tool, &.{"env"});
    commands.addLibDirArg(wasm_host_lint, .wasm);
    wasm_host_lint.addArgs(&.{
        "cargo", "clippy",                "--quiet",  "--locked",               "--manifest-path", "apps/rooms/rust/Cargo.toml",
        "-p",    "rooms-contract-proofs", "--target", "wasm32-unknown-unknown", "--features",      "async-host",
        "--",    "-D",                    "warnings",
    });
    wasm_host_lint.step.dependOn(wasm_archives);
    lint_step.dependOn(&wasm_host_lint.step);
    runtime_gate.add(lint_step);

    const wasm = commands.addRootedSystemCommand(b, .build_tool, &.{"env"});
    commands.addLibDirArg(wasm, .wasm);
    wasm.addArgs(&.{
        "cargo",        "rustc",                  "--quiet",   "--locked",      "--manifest-path", "apps/rooms/rust/Cargo.toml",
        "--target",     "wasm32-unknown-unknown", "--profile", "browser-proof", "-p",              "rooms-contract-proofs",
        "--crate-type", "cdylib",
    });
    wasm.step.dependOn(wasm_archives);
    wasm.step.dependOn(&layout_check.step);
    const browser = commands.addSystemCommandIn(b, .{ .browser_proof = 60 }, b.path("apps/rooms/rust/proofs/browser"), &.{ "deno", "run", "--allow-all", "check.mjs" });
    browser.step.dependOn(&wasm.step);
    const contracts_step = b.step("rooms-rust-contract-browser-test", "Run portable Rooms Rust declarations and linked Host contracts in Deno and Chromium");
    contracts_step.dependOn(&browser.step);
    const browser_step = b.step("rooms-rust-browser-test", "Run the shared Rooms Rust contracts in Deno and Chromium (needs the Wasm Rust target)");
    browser_step.dependOn(contracts_step);

    // Separate output keeps the import-free contract distinct from the async
    // embedding, whose generated imports execute browser entropy and timers.
    const host_wasm = commands.addRootedSystemCommand(b, .build_tool, &.{"env"});
    commands.addLibDirArg(host_wasm, .wasm);
    host_wasm.addArgs(&.{
        "cargo",      "rustc",                  "--quiet",      "--locked",                            "--manifest-path", "apps/rooms/rust/Cargo.toml",
        "--target",   "wasm32-unknown-unknown", "--profile",    "browser-proof",                       "-p",              "rooms-contract-proofs",
        "--features", "async-host",             "--target-dir", "apps/rooms/rust/target/browser-host", "--crate-type",    "cdylib",
    });
    host_wasm.step.dependOn(wasm_archives);
    host_wasm.step.dependOn(&layout_check.step);
    const glue = commands.addRootedSystemCommand(b, .build_tool, &.{
        "wasm-bindgen", "apps/rooms/rust/target/browser-host/wasm32-unknown-unknown/browser-proof/rooms_contract_proofs.wasm",
        "--target",     "web",
        "--out-dir",    "apps/rooms/rust/target/browser-host/pkg",
    });
    glue.step.dependOn(&host_wasm.step);
    // Executor scenarios run in their own bounded processes before this Host
    // journey. Deno, Chromium and web-server teardown retain this budget.
    const host_browser = execution.addSystemCommand(b, .{ .browser_proof = 90 }, &.{"env"});
    Binary.web_proof.addTestEnv(host_browser);
    Binary.server_proof.addTestEnv(host_browser);
    host_browser.addArgs(&.{ "deno", "run", "--allow-all", "check_host.mjs" });
    host_browser.setCwd(b.path("apps/rooms/rust/proofs/browser"));
    host_browser.step.dependOn(&glue.step);
    host_browser.step.dependOn(peers);
    const host_browser_cache = execution.addSystemCommand(b, .build_tool, &.{ "deno", "cache", "apps/rooms/rust/proofs/browser/check_host.mjs" });
    host_browser.step.dependOn(&host_browser_cache.step);
    const sharing_browser = execution.addSystemCommand(b, .{ .browser_proof = 45 }, &.{ "deno", "run", "--allow-all", "check_host.mjs", "--managed-sharing" });
    sharing_browser.setCwd(b.path("apps/rooms/rust/proofs/browser"));
    sharing_browser.step.dependOn(application.proof);
    sharing_browser.step.dependOn(&host_browser_cache.step);
    sharing_browser.step.dependOn(peers);
    b.step("rooms-managed-sharing-browser-test", "Share exact managed use and control through the production Noise relay").dependOn(&sharing_browser.step);
    const rooms_browser = execution.addSystemCommand(b, .{ .browser_proof = 45 }, &.{ "deno", "run", "--allow-all", "check_host.mjs", "--managed-rooms" });
    rooms_browser.setCwd(b.path("apps/rooms/rust/proofs/browser"));
    rooms_browser.step.dependOn(application.proof);
    rooms_browser.step.dependOn(&host_browser_cache.step);
    rooms_browser.step.dependOn(peers);
    for ([_]*std.Build.Step.Run{ application.startup, sharing_browser, rooms_browser }) |run| {
        Binary.web_proof.setTestEnv(run);
        Binary.server_proof.setTestEnv(run);
    }
    b.step("rooms-managed-rooms-browser-test", "Register, subscribe, chat and stream exact-source files through the production Rooms server").dependOn(&rooms_browser.step);
    // Chromium runs here, so the step takes the browser front that prepares the
    // pinned browsers. The proof's own 30-second timer stays the semantic
    // deadline; this ceiling is containment above it, as for its siblings.
    const graph_browser = execution.addSystemCommand(b, .{ .browser_proof = 45 }, &.{ "deno", "run", "--allow-all", "check_host.mjs", "--session-graph" });
    graph_browser.setCwd(b.path("apps/rooms/rust/proofs/browser"));
    graph_browser.step.dependOn(&glue.step);
    graph_browser.step.dependOn(&host_browser_cache.step);
    b.step("rooms-session-graph-browser-test", "Run session graph commit, rollback, recovery and cold reload in Chromium").dependOn(&graph_browser.step);
    const executor_group = b.option(u8, "rooms-session-executor-group", "Run one managed executor proof group (0-3); default runs every group");
    if (executor_group) |group| if (group > 3) @panic("rooms-session-executor-group must be 0-3");
    const executor_step = b.step("rooms-session-executor-browser-test", "Run managed session receipt execution, interruption and cold recovery in Chromium");
    var executor_previous: ?*std.Build.Step = null;
    if (executor_group == null) {
        const storage = execution.addSystemCommand(b, .{ .browser_proof = 90 }, &.{ "deno", "run", "--allow-all", "check_host.mjs", "--session-executor-storage" });
        storage.setCwd(b.path("apps/rooms/rust/proofs/browser"));
        storage.step.dependOn(&glue.step);
        storage.step.dependOn(&host_browser_cache.step);
        executor_previous = &storage.step;
    }
    for (0..4) |group| {
        if (executor_group) |selected| if (selected != group) continue;
        // The largest group has 17 complete scenarios, each with its own
        // 30-second browser deadline. A fresh process contains each group.
        const executor = execution.addSystemCommand(b, .{ .browser_proof = 600 }, &.{ "deno", "run", "--allow-all", "check_host.mjs" });
        executor.addArg(b.fmt("--session-executor-group={d}", .{group}));
        executor.setCwd(b.path("apps/rooms/rust/proofs/browser"));
        executor.step.dependOn(&glue.step);
        executor.step.dependOn(&host_browser_cache.step);
        if (executor_previous) |earlier| executor.step.dependOn(earlier);
        executor_previous = &executor.step;
    }
    executor_step.dependOn(executor_previous.?);
    host_browser.step.dependOn(executor_step);
    const foreign_browser = execution.addSystemCommand(b, .{ .browser_proof = 120 }, &.{ "deno", "run", "--allow-all", "check_host.mjs", "--session-foreign" });
    foreign_browser.setCwd(b.path("apps/rooms/rust/proofs/browser"));
    foreign_browser.step.dependOn(&glue.step);
    foreign_browser.step.dependOn(&host_browser_cache.step);
    // This four-phase maximum-population proof owns its process deadline,
    // like the executor groups, and remains mandatory for the Host gate.
    host_browser.step.dependOn(&foreign_browser.step);
    b.step("rooms-session-foreign-browser-test", "Run maximum foreign session fields and disconnected preservation in Chromium").dependOn(&foreign_browser.step);
    // Two independently bounded source phases share one surviving exporter.
    const foreign_reload = execution.addSystemCommand(b, .{ .browser_proof = 60 }, &.{ "deno", "run", "--allow-all", "check_host.mjs", "--session-foreign-reload" });
    foreign_reload.setCwd(b.path("apps/rooms/rust/proofs/browser"));
    foreign_reload.step.dependOn(&glue.step);
    foreign_reload.step.dependOn(&host_browser_cache.step);
    const foreign_reload_step = b.step("rooms-session-foreign-browser-reload-test", "Restore maximum foreign session fields after full page reload against a surviving exporter");
    foreign_reload_step.dependOn(&foreign_reload.step);
    const host_step = b.step("rooms-rust-browser-host-test", "Run the async Rust Host and Rooms client in Deno and Chromium (needs wasm-bindgen matching the Cargo lock)");
    host_step.dependOn(&host_browser.step);
    browser_step.dependOn(host_step);
    browser_step.dependOn(foreign_reload_step);
    return .{ .browser_application = application.production, .lint = &lint.step };
}

fn setLibraryEnvironment(run: *std.Build.Step.Run) void {
    commands.setLibDir(run, .host);
    commands.setLoaderPath(run);
}
