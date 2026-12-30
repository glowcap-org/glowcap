//! The runnable examples: the numbered Zig CapTP chapters, the README
//! quick-start, the library-mechanics walkthroughs, and the C examples over
//! the per-archive headers, all built and run under `check`, so a public
//! example cannot stop compiling quietly.

const std = @import("std");
const commands = @import("commands.zig");
const modules = @import("modules.zig");
const execution = @import("execution.zig");

const glowcapExecutable = modules.glowcapExecutable;

pub fn register(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    lib_mod: *std.Build.Module,
    check_step: *std.Build.Step,
    ocapn_static: *std.Build.Step.Compile,
    host_static: *std.Build.Step.Compile,
    loam_sqlite: *std.Build.Module,
) void {
    // ── Examples ─────────────────────────────────────────────────────────────
    const examples_step = b.step("examples", "Build and run examples");
    const quick_start = b.step("quick-start", "Run the first Zig example: publish a greeter and call it over encrypted TCP");
    check_step.dependOn(examples_step);

    // Zig example programs. The numbered chapters are
    // runnable CapTP walkthroughs whose narrative lives in their `//!` headers,
    // so the prose and the API calls can't drift (each is built and run under
    // `check`); they read top-down, from the application surface to the raw
    // engine. Chapter 01 also runs the client quoted in the README.
    // `frame_view` is the lower-level library-mechanics
    // walkthrough; `many_sessions_one_loop` serves many sessions from one
    // Server thread.
    // `store` examples also import Loam's default disk engine, SQLite, and
    // take a temporary store directory that is new on every run.
    const zig_examples = [_]struct { name: []const u8, path: []const u8, store: bool = false, first: bool = false }{
        .{ .name = "glowcap-ex-01-connect-and-serve", .path = "examples/zig/01_connect_and_serve.zig", .first = true },
        .{ .name = "glowcap-ex-02-introduce-and-redeem", .path = "examples/zig/02_introduce_and_redeem.zig" },
        .{ .name = "glowcap-ex-03-actor-far-send", .path = "examples/zig/03_actor_far_send.zig" },
        .{ .name = "glowcap-ex-04-look-up-by-name", .path = "examples/zig/04_look_up_by_name.zig" },
        .{ .name = "glowcap-ex-05-call-a-remote-method", .path = "examples/zig/05_call_a_remote_method.zig" },
        .{ .name = "glowcap-ex-06-pipeline-and-attenuate", .path = "examples/zig/06_pipeline_and_attenuate.zig" },
        .{ .name = "glowcap-ex-07-durable-card", .path = "examples/zig/07_durable_card.zig", .store = true },
        .{ .name = "glowcap-ex-08-two-limits", .path = "examples/zig/08_two_limits.zig", .store = true },
        .{ .name = "glowcap-ex-09-log-window", .path = "examples/zig/09_log_window.zig", .store = true },
        .{ .name = "glowcap-dev-frame-view", .path = "examples/zig/frame_view.zig" },
        .{ .name = "glowcap-dev-many-sessions-one-loop", .path = "examples/zig/many_sessions_one_loop.zig" },
    };
    for (zig_examples) |ex| {
        const exe = glowcapExecutable(b, lib_mod, target, optimize, ex.name, ex.path);
        if (ex.store) {
            exe.root_module.addImport("glowcap_loam_sqlite", loam_sqlite);
            exe.root_module.link_libc = true;
        }
        const run = execution.addArtifact(b, .{ .deterministic = 30 }, exe);
        if (ex.store) run.addDirectoryArg2(b.addTempFiles().getDirectory(), .{});
        examples_step.dependOn(&run.step);
        // The quick start reruns the same executable with its output shown, so
        // `examples` keeps its quiet, cached run.
        if (ex.first) {
            const shown = execution.addArtifact(b, .{ .deterministic = 30 }, exe);
            execution.showOutput(shown);
            quick_start.dependOn(&shown.step);
        }
    }

    // C example programs over the per-archive headers, each linking exactly the
    // composed archive set it includes, the same à-la-carte link the documented
    // recipe gives a C consumer (ADR-0022).
    const c_examples = [_]struct { name: []const u8, path: []const u8, libs: []const *std.Build.Step.Compile }{
        .{ .name = "glowcap-c-frame-view", .path = "examples/c/frame_view.c", .libs = &.{ocapn_static} },
        .{ .name = "glowcap-c-host-embedder-pump", .path = "examples/c/host_embedder_pump.c", .libs = &.{ ocapn_static, host_static } },
    };
    for (c_examples) |ex| {
        const c_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
        });
        c_mod.addCSourceFile(.{ .file = b.path(ex.path), .flags = &commands.c_warnings });
        c_mod.addIncludePath(b.path("include"));
        for (ex.libs) |lib| c_mod.linkLibrary(lib);
        c_mod.link_libc = true;
        const c_exe = b.addExecutable(.{ .name = ex.name, .root_module = c_mod });
        examples_step.dependOn(&execution.addArtifact(b, .{ .deterministic = 30 }, c_exe).step);
    }
}
