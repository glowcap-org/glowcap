//! Materialize the declared layer DAG for a target and optimization mode.
const std = @import("std");
const arch_check = @import("../check/arch_check.zig");

/// Materialize one module per table row, in order, resolving each row's edges
/// against the earlier rows. Every module is position-independent so each
/// static archive (`libglowcap_ocapn.a`, the transport archives) links cleanly
/// into a PIE consumer (the Rust binding's tests link a static archive into a
/// position-independent test binary,
/// without this, the archive's R_X86_64_32S relocations are rejected at link
/// time). The shared library requires PIC regardless, so both artifacts share
/// one PIC graph.
///
/// When `expose_root` is set, the `glowcap` row is registered through
/// `b.addModule`, so a downstream package's
/// `b.dependency("glowcap", ...).module("glowcap")` resolves to the same graph
/// the artifacts are built from. The cross-target graphs pass false: they are
/// compile-only gates, not the public module.
pub fn create(
    b: *std.Build,
    t: std.Build.ResolvedTarget,
    o: std.lang.Optimize,
    table: []const arch_check.LayerSpec,
    expose_root: bool,
) []*std.Build.Module {
    const mods = b.allocator.alloc(*std.Build.Module, table.len) catch @panic("OOM");
    for (table, 0..) |spec, i| {
        // Out-of-graph rows (e.g. `c_abi_net_transport_iroh`) are claimed by arch-check for file
        // coverage and edge liveness but are not DAG participants, they link a
        // non-Zig sidecar and import an injected resident, so `irohAbiModule`
        // mints them. No graph row imports such a row, so the slot stays unread.
        if (!spec.graph) continue;
        const root_source = if (std.mem.endsWith(u8, spec.prefix, ".zig"))
            b.fmt("src/{s}", .{spec.prefix})
        else
            b.fmt("src/{s}mod.zig", .{spec.prefix});
        const create_options: std.Build.Module.CreateOptions = .{
            .root_source_file = b.path(root_source),
            .target = t,
            .optimize = o,
            .pic = true,
        };
        mods[i] = if (expose_root and std.mem.eql(u8, spec.name, "glowcap"))
            b.addModule("glowcap", create_options)
        else
            b.createModule(create_options);
        if (std.mem.eql(u8, spec.name, "sealed")) addMlDsa(b, mods[i]);
        for (spec.imports) |edge| {
            const j = for (table[0..i], 0..) |prior, k| {
                if (std.mem.eql(u8, prior.name, edge)) break k;
            } else @panic("layer_table edge does not name an earlier row");
            mods[i].addImport(edge, mods[j]);
        }
    }
    return mods;
}

/// Compile mldsa-native into the sealed module as one translation unit
/// that exports only the three entry points `src/sealed/mldsa.zig`
/// declares. It is optimized in every mode: unoptimized, its frames hold
/// several hundred kilobytes of stack, and a sealed handshake runs on the
/// calling application's thread.
/// The sanitizer is off because its debug-mode checks call a runtime that a
/// program linking glowcap's static archives does not carry, and the
/// library's own model-checked proofs already rule out undefined behavior.
/// Fuzz instrumentation is off for the same reason: its comparison hooks are
/// symbols the fuzz build does not link, and the search is for glowcap's
/// own branches.
fn addMlDsa(b: *std.Build, sealed: *std.Build.Module) void {
    const source = b.dependency("mldsa", .{}).path("mldsa");
    sealed.addIncludePath(source);
    sealed.addIncludePath(b.path("src/sealed/mldsa"));
    sealed.addCSourceFile(.{
        .file = source.path(b, "mldsa_native.c"),
        .flags = &.{ "-O2", "-fvisibility=hidden", "-fno-sanitize=undefined", "-fno-sanitize=fuzzer-no-link", "-DMLD_CONFIG_FILE=\"glowcap_mldsa_config.h\"" },
    });
}
