//! Product CLI and hermetic CLI test roots.

const std = @import("std");
const commands = @import("commands.zig");
const iroh_build = @import("iroh.zig");
const execution = @import("execution.zig");
const install_digest = @import("install_digest.zig");

pub const Inputs = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    glowcap: *std.Build.Module,
    iroh: *std.Build.Module,
    relay_tls: *std.Build.Module,
    check_relay: *std.Build.Module,
    version: std.SemanticVersion,
    iroh_sidecar_archive: std.Build.LazyPath,
    check: *std.Build.Step,
    test_filter: ?[]const u8,
};

pub fn add(b: *std.Build, in: Inputs) void {
    const options = b.addOptions();
    options.addOption(u32, "version_major", @intCast(in.version.major));
    options.addOption(u32, "version_minor", @intCast(in.version.minor));
    options.addOption(u32, "version_patch", @intCast(in.version.patch));
    options.addOption([]const u8, "captp_profile", "ocapn-captp");
    const vaxis_dep = b.dependencyLazy("vaxis", .{
        .target = in.target,
        .optimize = in.optimize,
    }) catch |err| switch (err) {
        // The build runner has recorded the need. It fetches the package and configures again.
        error.LazyDependencyNeeded => return,
    };
    const vaxis = vaxis_dep.module("vaxis");

    const product = cliModule(b, in, vaxis, options, "cli/main.zig", true, in.relay_tls);
    const exe = b.addExecutable(.{ .name = "glowcap", .root_module = product });
    // Keep source-level backtraces in the shipped ELF without carrying uncompressed DWARF.
    if (in.target.result.os.tag == .linux and in.optimize == .safe) exe.compress_debug_sections = .zlib;
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    // The dev bot's agent runs this CLI, which the bot finds installed at
    // `bin/glowcap` beside its own `libexec/`.
    b.top_level_steps.get("rooms-dev-bot-build").?.step.dependOn(&install.step);
    const run = commands.addInstalledSystemRun(b, .service, &.{"env"});
    run.addFileArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "bin/glowcap" } });
    run.step.dependOn(&b.top_level_steps.get("glowcap-install").?.step);
    run.addPassthruArgs();
    b.step("glowcap", "Run the glowcap CapTP CLI; pass `-- <command> ...` (ocapn, repl, mcp, apps rooms session, and so on)")
        .dependOn(&run.step);

    const product_check = cliModule(b, in, vaxis, options, "cli/main.zig", false, in.check_relay);
    in.check.dependOn(&b.addObject(.{
        .name = "glowcap-cli-check",
        .root_module = product_check,
    }).step);

    const rooms_session = commands.addInstalledSystemRun(b, .service, &.{"env"});
    rooms_session.addFileArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "bin/glowcap" } });
    rooms_session.addArgs(&.{ "apps", "rooms", "session" });
    rooms_session.addPassthruArgs();
    rooms_session.step.dependOn(&b.top_level_steps.get("rooms-session-build").?.step);
    b.step("rooms-session", "Run the public Rooms session command; pass `-- <verb> [flags]`")
        .dependOn(&rooms_session.step);

    const rooms_bot = commands.addInstalledSystemRun(b, .service, &.{"env"});
    rooms_bot.addFileArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "bin/glowcap" } });
    rooms_bot.addArgs(&.{ "apps", "rooms", "bot" });
    rooms_bot.addPassthruArgs();
    rooms_bot.step.dependOn(&b.top_level_steps.get("rooms-bot-build").?.step);
    b.step("rooms-bot", "Run the public Rooms bot command; pass `-- <verb> [flags]`")
        .dependOn(&rooms_bot.step);

    const iroh_stub = b.createModule(.{
        .root_source_file = b.path("tools/gen/stub/iroh_sidecar.zig"),
        .target = in.target,
        .optimize = in.optimize,
    });
    const api = testApiModule(b, in, vaxis, options, iroh_stub);
    const doc_module = b.createModule(.{
        .root_source_file = b.path("tools/check/cli_doc_main.zig"),
        .target = in.target,
        .optimize = in.optimize,
    });
    doc_module.addImport("cli", api);
    doc_module.addImport("glowcap", in.glowcap);
    const doc_exe = b.addExecutable(.{ .name = "cli-doc-check", .root_module = doc_module });
    const doc_run = execution.addArtifact(b, .{ .deterministic = 30 }, doc_exe);
    doc_run.addArg(b.root.toString(b.allocator) catch @panic("OOM"));
    const source_check = &b.top_level_steps.get("source-check").?.step;
    source_check.dependOn(&doc_run.step);
    const doc_tests = b.addTest(.{ .name = "cli-doc-tests", .root_module = doc_module });
    source_check.dependOn(&execution.addZigTest(b, doc_tests, .unit_test).step);

    const test_root = b.createModule(.{
        .root_source_file = b.path("test/cli/all.zig"),
        .target = in.target,
        .optimize = in.optimize,
    });
    test_root.addImport("cli", api);
    test_root.addImport("glowcap", in.glowcap);
    test_root.addImport("vaxis", vaxis);
    test_root.addImport("descriptor_quota", b.createModule(.{ .root_source_file = b.path("test/support/descriptor_quota.zig"), .target = in.target, .optimize = in.optimize }));
    test_root.addImport("support_wait", b.createModule(.{ .root_source_file = b.path("test/support/wait.zig"), .target = in.target, .optimize = in.optimize }));
    const registry_tests = b.addTest(.{
        .root_module = test_root,
        .name = "cli-registry-test",
        .filters = filters(b, in.test_filter),
    });
    const run_registry = execution.addZigTest(b, registry_tests, .unit_test);
    in.check.dependOn(&run_registry.step);

    // Dependency tests are not collected, so root the CLI sources separately.
    const source_tests = b.addTest(.{
        .root_module = testApiModule(b, in, vaxis, options, iroh_stub),
        .name = "cli-src-test",
        .filters = filters(b, in.test_filter),
    });
    const run_source = execution.addZigTest(b, source_tests, .unit_test);
    in.check.dependOn(&run_source.step);
    const cli_test = b.step("cli-test", "Run the in-tree glowcap CLI registry and session/capture tests");
    cli_test.dependOn(&run_registry.step);
    cli_test.dependOn(&run_source.step);
}

fn cliModule(
    b: *std.Build,
    in: Inputs,
    vaxis: *std.Build.Module,
    options: *std.Build.Step.Options,
    root: []const u8,
    link_iroh: bool,
    relay_tls: *std.Build.Module,
) *std.Build.Module {
    const module = iroh_build.irohDriverModule(
        b,
        in.target,
        in.optimize,
        in.glowcap,
        in.iroh,
        root,
    );
    module.addImport("relay_tls", relay_tls);
    install_digest.addTo(b, module, in.target);
    module.addImport("vaxis", vaxis);
    module.addOptions("build_options", options);
    if (link_iroh) iroh_build.linkIrohSidecar(b, module, in.target, in.iroh_sidecar_archive);
    return module;
}

fn testApiModule(
    b: *std.Build,
    in: Inputs,
    vaxis: *std.Build.Module,
    options: *std.Build.Step.Options,
    iroh_stub: *std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("cli/test_api.zig"),
        .target = in.target,
        .optimize = in.optimize,
    });
    module.addImport("glowcap", in.glowcap);
    module.addImport("relay_tls", in.check_relay);
    install_digest.addTo(b, module, in.target);
    module.addImport("vaxis", vaxis);
    module.addImport("iroh", in.iroh);
    module.addImport("iroh_sidecar_stub", iroh_stub);
    module.addOptions("build_options", options);
    return module;
}

fn filters(b: *std.Build, filter: ?[]const u8) []const []const u8 {
    return if (filter) |value| b.graph.dupeStrings(&.{value}) else &.{};
}
