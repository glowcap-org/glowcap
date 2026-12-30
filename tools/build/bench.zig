//! The benchmark table and the ReleaseFast wall-clock tripwire. Each row is a
//! public step forwarding `-- <args>`, plus a dedicated check run that never
//! sees user arguments. `perf-check` holds the ReleaseFast ceilings under
//! `check`.

const std = @import("std");
const root = @import("../../build.zig");
const commands = @import("commands.zig");
const modules = @import("modules.zig");
const execution = @import("execution.zig");
const profile_build = @import("profile.zig");

const glowcapExecutable = modules.glowcapExecutable;
const layerIndex = root.layerIndex;

pub fn register(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    lib_mod: *std.Build.Module,
    fast_lib_mod: *std.Build.Module,
    host_mods: []*std.Build.Module,
    check_step: *std.Build.Step,
    runtime_gate: *execution.RuntimeGate,
    profiles: profile_build.Profiles,
) void {
    @import("interface_bench.zig").register(b, optimize, runtime_gate, profiles);
    // ── Benchmarks ───────────────────────────────────────────────────────────
    // Table-driven like the examples: each row builds one executable over
    // `glowcap` and registers its public step, whose run forwards
    // `zig build <step> -- <args>`. Each row also gets a dedicated gate run that
    // takes no passthrough args; `smoke_on_check` passes `--smoke` there so the
    // heavier benches prove they still run cheaply, without report artifacts
    // under zig-out. `live_smoke_on_runtime` adds the smallest real two-process
    // socket barrier to `runtime-check` so child orchestration cannot silently
    // rot or overlap another process family.
    //
    // Optimize mode is per-module: an executable whose root module is
    // ReleaseFast still runs Debug *library* code when it imports the
    // `-Doptimize` graph. Every consumer that claims optimized glowcap figures
    // (the `--gate` tripwire runs below and the bench-langs Zig rows) must
    // therefore import this dedicated ReleaseFast graph, never `lib_mod`.

    // The ReleaseFast wall-clock tripwire. Each ceiling is a constant at the
    // top of its bench file. `gate_on_check` replaces a bench's Debug `--smoke` gate run
    // with a ReleaseFast `--gate` run: it proves "still runs" strictly
    // stronger and holds the wall-clock ceiling while it is at it. The
    // ceilings sit roughly an order of magnitude over the measured figures,
    // so only a structural regression, never machine noise, crosses one.
    const perf_check_step = b.step("perf-check", "Gate ReleaseFast wall-clock cost: warm inbound dispatch and the outbound answered-send path against the ceilings in the bench files, the gc-storm linearity ratio, and a call under a Host memory limit against one without");
    check_step.dependOn(perf_check_step);
    const callgrind_check = b.step("callgrind-check", "Check that passing back a promise and closing its session stay within twice the instruction count beside 4,096 unrelated promises (needs valgrind)");
    const benches = [_]struct {
        step_name: []const u8,
        description: []const u8,
        name: []const u8,
        path: []const u8,
        smoke_on_check: bool = false,
        live_smoke_on_runtime: bool = false,
        gate_on_check: bool = false,
        /// A `profile-<name>` step for the bench's marked phases under
        /// callgrind, named from its `bench-<name>` step.
        profiled: bool = false,
        growth: []const [2][]const u8 = &.{},
        /// The snapshot bench measures the persistent-actor divergence path, so
        /// it imports the dependency-free Loam collections leaf directly,
        /// matching the map's tests without linking storage or OS backends.
        needs_persistent: bool = false,
        /// The peer-scaling bench weighs live heap through the budget tests'
        /// `LiveBytesAllocator`, the one owner of that lens.
        needs_alloc_metrics: bool = false,
        /// The memory-pressure bench allocates from the C library, whose
        /// allocator reuses what a session frees.
        links_libc: bool = false,
    }{
        .{ .step_name = "bench-floors", .description = "Measure each primitive alone: Ed25519, the Noise XK handshake and records, a frame copy, and a loopback round trip", .name = "floors-bench", .path = "bench/floors_bench.zig", .smoke_on_check = true },
        .{ .step_name = "bench-frame-view", .description = "Run frame/view benchmark", .name = "frame-view-bench", .path = "bench/frame_view_bench.zig" },
        .{ .step_name = "bench-host-locator", .description = "Measure warmed Host advertised-route allocation traffic", .name = "host-locator-bench", .path = "bench/host_locator_bench.zig" },
        .{ .step_name = "bench-uri", .description = "Measure locator and sturdyref URI rendering time and allocation traffic", .name = "uri-bench", .path = "bench/uri_bench.zig" },
        .{ .step_name = "bench-set-uniqueness", .description = "Measure borrowed set validation and collision scratch on both codecs", .name = "set-uniqueness-bench", .path = "bench/set_uniqueness_bench.zig" },
        .{ .step_name = "bench-codec", .description = "Run codec/dispatch throughput benchmark", .name = "codec-bench", .path = "bench/codec_bench.zig", .smoke_on_check = true },
        .{ .step_name = "bench-dispatch-scaling", .description = "Measure inbound dispatch ns/turn across N peers (cold-cache regime) with p50/p99", .name = "dispatch-scaling-bench", .path = "bench/dispatch_scaling_bench.zig", .gate_on_check = true, .profiled = true },
        .{ .step_name = "bench-promise-projection", .growth = &.{ .{ "pass-back-1", "pass-back-4096" }, .{ "close-1", "close-4096" }, .{ "oldest", "newest" }, .{ "oldest", "oldest_shared" }, .{ "oldest", "newest_shared" }, .{ "grouped", "alternating" }, .{ "grouped_calls", "alternating_calls" } }, .description = "Measure the feed of a deliver frame that passes a projected promise back, and its session's close, beside 1 and 4,096 other promise rows", .name = "promise-projection-bench", .path = "bench/promise_projection_bench.zig", .smoke_on_check = true, .profiled = true },
        .{ .step_name = "bench-vow-close", .description = "Measure a session's close holding 0, 1, and 64 vow rows beside 0 and 4,096 other rows, and one vow's mint and settle", .name = "vow-close-bench", .path = "bench/vow_close_bench.zig", .smoke_on_check = true, .profiled = true },
        .{ .step_name = "bench-stream-drain", .description = "Measure the connection drain over a pipelined stream cut into chunks: ns per frame, aligned against 4 KiB and 64 KiB cuts, with the spill's peak buffer", .name = "stream-drain-bench", .path = "bench/stream_drain_bench.zig", .smoke_on_check = true, .profiled = true },
        .{ .step_name = "bench-outbound", .description = "Measure the outbound engine path (send/step/takeOutbound) and the op:gc-answers release storm", .name = "outbound-bench", .path = "bench/outbound_bench.zig", .gate_on_check = true, .profiled = true },
        .{ .step_name = "bench-memory-limit", .description = "Measure what a Host memory limit costs: one answered call uncounted, counted, and under a limit, one feed the Host holds at its soft limit, a store commit with room and one refused for room, and how many idle sessions fit under 16, 64 and 256 MiB", .name = "memory-limit-bench", .path = "bench/memory_limit_bench.zig", .gate_on_check = true },
        .{ .step_name = "bench-memory-pressure", .description = "Flood a Host under a memory limit over loopback while a quiet partner makes timed calls, at several memory patiences: how late the quiet calls are served and how many sessions the Host ends or refuses", .name = "memory-pressure-bench", .path = "bench/memory_pressure_bench.zig", .smoke_on_check = true, .links_libc = true },
        .{ .step_name = "bench-peer-scaling", .description = "Measure per-session memory and live authenticated socket scale", .name = "peer-scaling-bench", .path = "bench/peer_scaling_bench.zig", .smoke_on_check = true, .live_smoke_on_runtime = true, .needs_alloc_metrics = true },
        .{ .step_name = "bench-snapshot", .description = "Measure vat snapshot/restore: O(objects), flat in object size, off by default", .name = "snapshot-bench", .path = "bench/snapshot_bench.zig", .smoke_on_check = true, .needs_persistent = true },
    };
    // Cap'n Proto RPC echo benches (Rust capnp-rpc and the C++ reference
    // library) for the comparison table on the benchmarks page; the script
    // builds and runs both outside the Zig graph.
    const run_bench_capnp = commands.addInstalledSystemRun(b, .benchmark, &.{ "sh", "bench/capnp/run.sh" });
    run_bench_capnp.addPassthruArgs();
    b.step("bench-capnp", "Cap'n Proto RPC echo round trip in Rust and C++ for the comparison table on the benchmarks page (needs capnp, cargo, g++)")
        .dependOn(&run_bench_capnp.step);

    // One bench alternated between an archived base revision and this tree,
    // ReleaseFast on both sides, read from the bench's own key=number rows.
    const ab_mod = b.createModule(.{ .root_source_file = b.path("tools/ab/compare.zig"), .target = b.graph.host, .optimize = .debug });
    const ab = b.addExecutable(.{ .name = "bench-ab", .root_module = ab_mod });
    const run_ab = execution.addLiveRun(b, .benchmark, ab);
    run_ab.addArg(b.graph.zig_exe);
    run_ab.addPassthruArgs();
    b.step("bench-ab", "Run one bench alternately on a base revision and this tree, ReleaseFast, and print each row's medians side by side: -- --base=<rev> [--pairs=N] <bench-step> [bench args]").dependOn(&run_ab.step);
    const ab_tests = execution.addZigTest(b, b.addTest(.{ .root_module = ab_mod }), .unit_test);
    b.step("bench-ab-test", "Unit-test the row reader behind bench-ab").dependOn(&ab_tests.step);
    check_step.dependOn(&ab_tests.step);

    for (benches) |bench| {
        const exe = glowcapExecutable(b, lib_mod, target, optimize, bench.name, bench.path);
        addTestSupport(b, exe.root_module, lib_mod, target, optimize);
        if (bench.links_libc) exe.root_module.link_libc = true;
        if (bench.needs_persistent) {
            exe.root_module.addImport("loam_collections", host_mods[layerIndex("loam_collections")]);
        }
        if (bench.needs_alloc_metrics) {
            exe.root_module.addImport("alloc_metrics", b.createModule(.{ .root_source_file = b.path("test/support/alloc_metrics.zig"), .target = target, .optimize = optimize }));
        }
        const run = execution.addArtifact(b, .benchmark, exe);
        run.addPassthruArgs();
        b.step(bench.step_name, bench.description).dependOn(&run.step);

        if (bench.profiled or bench.growth.len != 0) {
            const module = b.createModule(profiles.moduleOptions(b, bench.path));
            module.addImport("glowcap", profiles.module("glowcap"));
            addTestSupport(b, module, profiles.module("glowcap"), profiles.target, profile_build.Profiles.optimize);
            const profiled = b.addExecutable(.{ .name = b.fmt("{s}-profile", .{bench.name}), .root_module = module });
            std.debug.assert(std.mem.startsWith(u8, bench.step_name, "bench-"));
            b.step(b.fmt("profile-{s}", .{bench.step_name["bench-".len..]}), b.fmt("Profile {s} under callgrind: self cost per file and function for each marked phase (needs valgrind)", .{bench.step_name})).dependOn(profile_build.addRun(b, profiles, profiled, if (bench.growth.len == 0) null else .{
                .step = callgrind_check,
                .pairs = bench.growth,
            }));
        }

        if (bench.gate_on_check) {
            const gate_exe = glowcapExecutable(b, fast_lib_mod, target, .fast, b.fmt("{s}-gate", .{bench.name}), bench.path);
            addTestSupport(b, gate_exe.root_module, fast_lib_mod, target, .fast);
            const gate = execution.addArtifact(b, .{ .deterministic = 30 }, gate_exe);
            gate.addArg("--gate");
            perf_check_step.dependOn(&gate.step);
        } else {
            const gate = execution.addArtifact(b, .{ .deterministic = 30 }, exe);
            if (bench.smoke_on_check) gate.addArg("--smoke");
            check_step.dependOn(&gate.step);
            if (bench.live_smoke_on_runtime) {
                const live_gate = execution.addArtifact(b, .{ .deterministic = 30 }, exe);
                live_gate.addArgs(&.{ "--smoke", "--live", "--live-max=8" });
                runtime_gate.add(&live_gate.step);
            }
        }
    }
}

/// The allocation meters and the warm inbound turn the budget tests drive,
/// imported by the benches that quote the same figures. Each import is built in
/// the importing module's optimize mode over the `glowcap` module it measures.
fn addTestSupport(
    b: *std.Build,
    module: *std.Build.Module,
    glowcap: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    module.addImport("alloc_metrics", b.createModule(.{ .root_source_file = b.path("test/support/alloc_metrics.zig"), .target = target, .optimize = optimize }));
    const warm_turn = b.createModule(.{ .root_source_file = b.path("test/support/warm_turn.zig"), .target = target, .optimize = optimize });
    warm_turn.addImport("glowcap", glowcap);
    module.addImport("warm_turn", warm_turn);
}
