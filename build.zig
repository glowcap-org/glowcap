//! glowcap's build manifest: module DAG, archive set, and check steps.
//!
//! `layer_table` is the import graph `arch-check` verifies. `archive_table`
//! names the composable C ABI archives. Helpers below those tables own the
//! repeated build shapes, `build()` registers the steps by section. `source-check`
//! keeps the documented step inventory in sync with `check`, so membership is a
//! checked fact rather than a comment convention.

const std = @import("std");
const execution = @import("tools/build/execution.zig");
const arch_check = @import("tools/check/arch_check.zig");
const archives = @import("tools/build/archives.zig");
const cargo = @import("tools/build/cargo.zig");
const modules = @import("tools/build/modules.zig");
const cli_build = @import("tools/build/cli.zig");
const iroh_build = @import("tools/build/iroh.zig");
const relay_tls_build = @import("tools/build/relay_tls.zig");
const webrtc_build = @import("tools/build/webrtc.zig");
const rooms_build = @import("tools/build/rooms.zig");
const binding_families_build = @import("tools/build/binding_families.zig");
const goblins_build = @import("tools/build/goblins.zig");
const site_build = @import("tools/build/site.zig");
const mark_build = @import("tools/build/mark.zig");
const gates_build = @import("tools/build/gates.zig");
const toolchain_build = @import("tools/build/toolchain.zig");
const gen_build = @import("tools/build/gen.zig");
const examples_build = @import("tools/build/examples.zig");
const bench_build = @import("tools/build/bench.zig");
const profile_build = @import("tools/build/profile.zig");
const conformance_build = @import("tools/build/conformance.zig");
const apps_demos_build = @import("tools/build/apps_demos.zig");
const ocapnviz_steps_build = @import("tools/build/ocapnviz_steps.zig");
const release_build = @import("tools/build/release.zig");
const bindings_steps_build = @import("tools/build/bindings_steps.zig");
const relay_matrix_build = @import("tools/build/relay_matrix.zig");
const browser_preflight_build = @import("tools/build/browser_preflight.zig");
const build_steps_doc = @import("tools/build/build_steps_doc.zig");
const source_roots = @import("tools/build/source_roots.zig");

/// C ABI version (keep in lockstep with `GLOWCAP_VERSION_*` in
/// `include/glowcap_ocapn.h` and `src/c_abi/ocapn/mod.zig`, and with `.version`
/// in `build.zig.zon`, the source gate holds the zon triple to this one). Each
/// archive's dynamic library soname tracks `major`.
const abi_version = std.SemanticVersion{ .major = 0, .minor = 1, .patch = 10 };

/// The layer DAG, the one authoritative statement of the architecture
/// (ADR-0011 for the sibling-codec modules below the codec layer).
/// Every build graph is generated from this table, and `tools/check/arch_check.zig`
/// verifies it against the source tree: a granted edge no file imports fails
/// the gate, so the table carries the edges the code uses, never a wider
/// silent allowance. Rows are in dependency order. The sans-io core graph is
/// the table prefix ending at `actors`, and the final `glowcap` row is
/// `src/root.zig`, the curated public namespace over the layers.
pub const layer_table = [_]arch_check.LayerSpec{
    .{ .name = "foundation", .prefix = "foundation/", .imports = &.{}, .core = true },
    .{ .name = "crypto", .prefix = "crypto/", .imports = &.{"foundation"}, .core = true },
    .{ .name = "sealed", .prefix = "sealed/", .imports = &.{ "foundation", "crypto" }, .core = true },
    .{ .name = "model", .prefix = "ocapn/model/", .imports = &.{"crypto"}, .core = true },
    .{ .name = "codec_order", .prefix = "ocapn/codec/order.zig", .imports = &.{}, .core = true },
    .{ .name = "codec_limits", .prefix = "ocapn/codec/limits.zig", .imports = &.{"model"}, .core = true },
    .{ .name = "syrup", .prefix = "ocapn/codec/syrup/", .imports = &.{ "foundation", "model", "codec_order", "codec_limits" }, .core = true },
    .{ .name = "capnp", .prefix = "ocapn/codec/capnp/", .imports = &.{ "foundation", "model", "codec_order", "codec_limits", "syrup" }, .core = true },
    .{ .name = "codec", .prefix = "ocapn/codec/", .imports = &.{ "foundation", "model", "codec_order", "codec_limits", "syrup", "capnp" }, .core = true },
    .{ .name = "session", .prefix = "ocapn/session/", .imports = &.{ "foundation", "crypto", "model" }, .core = true },
    .{ .name = "engine", .prefix = "ocapn/engine/", .imports = &.{ "foundation", "crypto", "model", "codec", "session" }, .core = true },
    .{ .name = "loam_collections", .prefix = "loam/collections/", .imports = &.{}, .core = true },
    .{ .name = "actors", .prefix = "actors/", .imports = &.{ "foundation", "model", "engine" }, .core = true },
    .{ .name = "loam_records", .prefix = "loam/records/", .imports = &.{"syrup"}, .core = true },
    .{ .name = "loam_core", .prefix = "loam/core/", .imports = &.{ "foundation", "loam_records" }, .core = true },
    .{ .name = "loam_volatile", .prefix = "loam/engines/volatile/", .imports = &.{"loam_core"}, .core = true },
    .{ .name = "loam_custody", .prefix = "loam/engines/custody/", .imports = &.{}, .core = false, .graph = false },
    .{ .name = "loam_lmdb", .prefix = "loam/engines/lmdb/", .imports = &.{ "loam_core", "loam_custody" }, .core = false, .graph = false },
    .{ .name = "loam_sqlite", .prefix = "loam/engines/sqlite/", .imports = &.{ "loam_core", "loam_custody" }, .core = false, .graph = false },
    .{ .name = "loam_access_core", .prefix = "loam/access/core/", .imports = &.{}, .core = true },
    .{ .name = "loam_access_records", .prefix = "loam/access/records/", .imports = &.{ "loam_access_core", "loam_records", "model", "syrup" }, .core = true },
    .{ .name = "loam_access_storage", .prefix = "loam/access/storage/", .imports = &.{ "loam_access_core", "loam_access_records", "loam_core" }, .core = true },
    .{ .name = "net_thread_id", .prefix = "net/thread_id.zig", .imports = &.{"foundation"}, .core = false },
    .{ .name = "net_machine_memory", .prefix = "net/machine_memory.zig", .imports = &.{}, .core = false },
    .{ .name = "net_heap_sharing", .prefix = "net/heap_sharing.zig", .imports = &.{"foundation"}, .core = false },
    .{ .name = "net_admission", .prefix = "net/admission.zig", .imports = &.{}, .core = false },
    .{ .name = "net", .prefix = "net/", .imports = &.{ "foundation", "crypto", "model", "codec", "engine", "net_thread_id", "net_admission" }, .core = false },
    .{ .name = "driver_core", .prefix = "driver/core/", .imports = &.{ "foundation", "crypto", "sealed", "model", "engine", "actors" }, .core = true },
    .{ .name = "loam_hosting", .prefix = "loam/hosting/", .imports = &.{ "foundation", "loam_core", "actors", "driver_core", "model" }, .core = true },
    .{ .name = "loam_access_hosting", .prefix = "loam/access/hosting/", .imports = &.{ "loam_access_core", "loam_access_records", "loam_access_storage", "loam_core", "loam_hosting", "driver_core", "model" }, .core = true },
    .{ .name = "loam_access", .prefix = "loam/access/", .imports = &.{ "loam_access_core", "loam_access_records", "loam_access_storage", "loam_access_hosting" }, .core = true },
    .{ .name = "loam", .prefix = "loam/", .imports = &.{ "loam_collections", "loam_records", "loam_core", "loam_volatile", "loam_access", "loam_hosting" }, .core = true },
    .{ .name = "driver", .prefix = "driver/", .imports = &.{ "foundation", "crypto", "model", "engine", "actors", "net", "driver_core", "net_thread_id", "net_machine_memory", "net_heap_sharing" }, .core = false },
    .{ .name = "diagnostics", .prefix = "diagnostics/", .imports = &.{"foundation"}, .core = false },
    .{ .name = "c_abi_shared", .prefix = "c_abi/shared/", .imports = &.{ "foundation", "model", "engine", "diagnostics", "net_admission" }, .core = false },
    .{ .name = "c_abi", .prefix = "c_abi/ocapn/", .imports = &.{ "model", "engine", "c_abi_shared" }, .core = false },
    .{ .name = "c_abi_net_transport_iroh", .prefix = "c_abi/net_transport/iroh/", .imports = &.{ "model", "net", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_net_transport_webrtc", .prefix = "c_abi/net_transport/webrtc/", .imports = &.{ "crypto", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_net_transport_tcp", .prefix = "c_abi/net_transport/tcp/", .imports = &.{ "model", "net", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_net_transport_relay", .prefix = "c_abi/net_transport/relay/", .imports = &.{ "foundation", "model", "net", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_net_transport_inproc", .prefix = "c_abi/net_transport/inproc/", .imports = &.{ "net", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_net_transport_onion", .prefix = "c_abi/net_transport/onion/", .imports = &.{ "model", "net", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_host", .prefix = "c_abi/host/", .imports = &.{ "foundation", "crypto", "model", "engine", "actors", "driver_core", "c_abi_shared", "net_thread_id", "net_machine_memory", "net_heap_sharing" }, .core = false, .graph = false },
    .{ .name = "c_abi_loam", .prefix = "c_abi/loam/", .imports = &.{ "loam_core", "loam_access", "loam_hosting", "driver_core", "c_abi_shared", "c_abi_host" }, .core = false, .graph = false },
    .{ .name = "c_abi_loam_lmdb", .prefix = "c_abi/loam_lmdb/", .imports = &.{ "loam_lmdb", "c_abi_loam", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_loam_sqlite", .prefix = "c_abi/loam_sqlite/", .imports = &.{ "loam_sqlite", "c_abi_loam", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_loam_volatile", .prefix = "c_abi/loam_volatile/", .imports = &.{ "loam_core", "loam_volatile", "net", "c_abi_loam", "c_abi_shared" }, .core = false, .graph = false },
    .{ .name = "c_abi_driver", .prefix = "c_abi/driver/", .imports = &.{ "foundation", "crypto", "model", "engine", "net", "driver_core", "driver", "c_abi_shared", "c_abi_host" }, .core = false, .graph = false },
    .{ .name = "c_abi_wasm", .prefix = "c_abi/wasm/", .imports = &.{ "c_abi_shared", "c_abi", "c_abi_host", "c_abi_loam" }, .core = false, .graph = false },
    .{ .name = "glowcap", .prefix = "root.zig", .imports = &.{ "foundation", "crypto", "sealed", "model", "codec", "session", "engine", "actors", "loam", "net", "driver", "c_abi" }, .core = false },
};

/// The composable C ABI archive set (ADR-0022), declared once beside
/// `layer_table`. Each row names an installed archive, the `layer_table` row
/// whose module supplies its C ABI root (the source of its export family), and
/// the public header it ships when the header is not installed by its owning
/// specialized build block. This table
/// drives the per-archive header install loop below and a comptime check that
/// each row's `layer` names a real `layer_table` row. The archives themselves
/// are built at their use sites, where each needs its own root module and link
/// handling. A consumer's link-alongside set is the real link line each C
/// example spells. Each transport embeds its private lower layers as local
/// symbols.
const ArchiveSpec = struct {
    /// Installed library name: `lib<artifact>.a` / `.so`.
    artifact: []const u8,
    /// The `layer_table` row supplying this archive's C ABI root module.
    layer: []const u8,
    /// The public header this archive installs.
    header: ?[]const u8 = null,
    /// False for an archive that links a non-Zig sidecar and so installs only
    /// behind its own sibling step (iroh, WebRTC), never on the default
    /// build. The release SDK ships every archive, so its stage waits for
    /// those sibling steps.
    default_install: bool = true,
};
const archive_table = [_]ArchiveSpec{
    .{ .artifact = "glowcap_ocapn", .layer = "c_abi", .header = "glowcap_ocapn.h" },
    .{ .artifact = "glowcap_net_transport_tcp", .layer = "c_abi_net_transport_tcp", .header = "glowcap_net_transport_tcp.h" },
    .{ .artifact = "glowcap_net_transport_relay", .layer = "c_abi_net_transport_relay", .header = "glowcap_net_transport_relay.h" },
    .{ .artifact = "glowcap_net_transport_inproc", .layer = "c_abi_net_transport_inproc", .header = "glowcap_net_transport_inproc.h" },
    .{ .artifact = "glowcap_net_transport_onion", .layer = "c_abi_net_transport_onion", .header = "glowcap_net_transport_onion.h" },
    .{ .artifact = "glowcap_host", .layer = "c_abi_host", .header = "glowcap_host.h" },
    .{ .artifact = "glowcap_loam", .layer = "c_abi_loam", .header = "glowcap_loam.h" },
    .{ .artifact = "glowcap_loam_lmdb", .layer = "c_abi_loam_lmdb", .header = "glowcap_loam_lmdb.h" },
    .{ .artifact = "glowcap_loam_sqlite", .layer = "c_abi_loam_sqlite", .header = "glowcap_loam_sqlite.h" },
    .{ .artifact = "glowcap_loam_volatile", .layer = "c_abi_loam_volatile", .header = "glowcap_loam_volatile.h" },
    .{ .artifact = "glowcap_driver", .layer = "c_abi_driver", .header = "glowcap_driver.h" },
    .{ .artifact = "glowcap_net_transport_iroh", .layer = "c_abi_net_transport_iroh", .header = "glowcap_net_transport_iroh.h", .default_install = false },
    .{ .artifact = "glowcap_net_transport_webrtc", .layer = "c_abi_net_transport_webrtc", .header = "glowcap_net_transport_webrtc.h", .default_install = false },
};

const shared_header_table = [_][]const u8{
    "glowcap_locator.h",
    "glowcap_transport_provider.h",
};

comptime {
    // Check `archive_table` against `layer_table`: every archive's root
    // layer must name a real row, so a typo or a removed layer fails the build.
    @setEvalBranchQuota(4000);
    for (archive_table) |arch| _ = layerIndex(arch.layer);
}

/// Index of `name` in `layer_table`, edges may only point at earlier rows.
pub fn layerIndex(comptime name: []const u8) usize {
    inline for (layer_table, 0..) |spec, i| {
        if (comptime std.mem.eql(u8, spec.name, name)) return i;
    }
    @compileError("layer_table has no row named '" ++ name ++ "'");
}

pub const graphFromTable = @import("tools/build/module_graph.zig").create;

const installArchive = archives.installArchive;
const conversationHarnessModule = modules.conversationHarnessModule;

const AbiImport = modules.AbiImport;
const transportAbiModule = modules.transportAbiModule;

pub fn build(b: *std.Build) void {
    const target = modules.baselineTarget(b);
    const optimize = b.standardOptimizeOption(.{});

    // ── Internal layer modules (ADR-0011) ─────────────────────────
    // The DAG lives in `layer_table` above; materializing it makes every edge a
    // compiler-checked law, a layer cannot even name a file outside its module
    // root, and a new edge is a visible one-line table diff, not a review note.
    // arch-check consumes the same table, so a granted edge no file imports
    // fails the gate, and only the content bans a module graph cannot express
    // (no `std.Io` / `std.Thread` in core, no platform syscall namespaces in
    // portable code) live as prose checks.
    const host_mods = graphFromTable(b, target, optimize, &layer_table, true);
    if (!b.isRoot()) return @import("tools/build/package.zig").register(b, target, optimize, host_mods);

    // ── Port pinning for demo and interop steps ──────────────────────────────
    // Every demo orchestrator binds an ephemeral port by default, and every
    // live interop step pins its own fixed port so concurrent steps cannot
    // collide. `-Dport` overrides either choice for one run, to put a demo
    // server on a forwarded port, or to move an interop step off a port that
    // is taken on this machine. `-Dattach` (demo steps only, requires
    // `-Dport`) joins an already-running server on that port instead of
    // spawning one; each orchestrator validates the combination and fails
    // loud, so an unsupported pairing is an error, never a silent ignore.
    const pin_port = b.option(u16, "port", "Pin the listening TCP port for demo and interop steps (default: ephemeral for demos, each step's documented fixed port for interop)");
    const attach = b.option(bool, "attach", "With -Dport: demo orchestrators join an already-running server on that port instead of spawning one") orelse false;
    if (attach and pin_port == null) {
        std.process.fatal("-Dattach requires -Dport: there is no server to join without a port", .{});
    }

    const lib_mod = host_mods[layerIndex("glowcap")];

    // The secure relay dependency is an explicit, networked sibling step. The
    // ordinary core library graph never fetches or links it; the secure relay
    // consumer makes this compile step part of its own graph.
    const relay_tls = relay_tls_build.addFamily(b, target, optimize, host_mods[layerIndex("foundation")], host_mods[layerIndex("crypto")], host_mods[layerIndex("net")]);

    // ── Composable C ABI archives (ADR-0022) ─────────────────────────────────
    // Each family ships as its own archive linked à la carte, exporting only
    // its `glowcap_<family>_*` symbols and sharing core types by header layout.
    // `libglowcap_ocapn` is the shared vocabulary; each transport is a
    // self-contained companion that embeds its private lower layers as local
    // symbols.
    // The transport roots are minted by `transportAbiModule` because they sit
    // outside the layer DAG; ocapn and net root on their graph modules.
    const tcp_abi_mod = transportAbiModule(b, target, optimize, "src/c_abi/net_transport/tcp/mod.zig", &.{
        .{ .name = "crypto", .module = host_mods[layerIndex("crypto")] },
        .{ .name = "model", .module = host_mods[layerIndex("model")] },
        .{ .name = "net", .module = host_mods[layerIndex("net")] },
        .{ .name = "c_abi_shared", .module = host_mods[layerIndex("c_abi_shared")] },
    });
    const inproc_abi_mod = transportAbiModule(b, target, optimize, "src/c_abi/net_transport/inproc/mod.zig", &.{
        .{ .name = "net", .module = host_mods[layerIndex("net")] },
        .{ .name = "c_abi_shared", .module = host_mods[layerIndex("c_abi_shared")] },
    });
    const relay_abi = relay_tls_build.relayAbiModules(
        b,
        target,
        optimize,
        relay_tls,
        host_mods[layerIndex("foundation")],
        host_mods[layerIndex("crypto")],
        host_mods[layerIndex("model")],
        host_mods[layerIndex("net")],
        host_mods[layerIndex("c_abi_shared")],
    );
    const relay_abi_mod = relay_abi.production;
    const relay_check_abi_mod = relay_abi.check;
    const onion_abi_mod = transportAbiModule(b, target, optimize, "src/c_abi/net_transport/onion/mod.zig", &.{
        .{ .name = "model", .module = host_mods[layerIndex("model")] },
        .{ .name = "net", .module = host_mods[layerIndex("net")] },
        .{ .name = "c_abi_shared", .module = host_mods[layerIndex("c_abi_shared")] },
    });
    // These two companions own native cancellation workers. A C ABI archive can
    // be loaded into a process that never ran Zig's executable startup, so Zig's
    // freestanding Linux thread implementation has no initialized TLS template
    // there. Use the host thread runtime for both static and shared consumers;
    // this is also the ordinary threading contract a C library should expose,
    // and it is what lets the archive pin itself resident (ADR-0024).
    tcp_abi_mod.linkSystemLibrary("c", .{});
    onion_abi_mod.linkSystemLibrary("c", .{});
    // inproc starts no thread, but its I/O backend installs the process signal
    // handlers, so it stays mapped like the others (`c_abi/shared/io_threads.zig`).
    inproc_abi_mod.linkSystemLibrary("c", .{});
    // `libglowcap_host`: the byte-fed driver tier over the C ABI (ADR-0022).
    // Roots on its own layer module, importing `driver_core` (the sans-io serve
    // core it wraps) and the shared vocabulary leaf, so it exports only
    // `glowcap_host_*`.
    const host_abi_imports = modules.layerImports(&.{ "net_thread_id", "net_machine_memory", "net_heap_sharing", "foundation", "crypto", "model", "engine", "actors", "driver_core", "c_abi_shared" }, host_mods);
    const host_abi_mod = transportAbiModule(b, target, optimize, "src/c_abi/host/mod.zig", &host_abi_imports);
    const host_archive_mod = transportAbiModule(b, target, optimize, "src/c_abi/host/archive.zig", &host_abi_imports);

    // `libglowcap_driver`: the driver archive (ADR-0024). Roots on its
    // own layer module, importing `driver` (whose `HostRuntime` it steps) and the
    // Host implementation namespace without rooting the Host export family.
    // Owns a `std.Io.Threaded`, so it links libc like the transport archives.
    const driver_abi_imports = modules.layerImports(&.{ "foundation", "crypto", "model", "engine", "net", "driver_core", "driver", "c_abi_shared" }, host_mods) ++
        [_]AbiImport{.{ .name = "c_abi_host", .module = host_abi_mod }};
    const driver_abi_mod = transportAbiModule(b, target, optimize, "src/c_abi/driver/mod.zig", &driver_abi_imports);
    const driver_archive_mod = transportAbiModule(b, target, optimize, "src/c_abi/driver/archive.zig", &driver_abi_imports);
    driver_abi_mod.linkSystemLibrary("c", .{});
    driver_archive_mod.linkSystemLibrary("c", .{});

    // The static lib of each archive, kept so the C examples can link the
    // composed set the consumer would. `libglowcap_ocapn` roots on the `c_abi`
    // (ocapn) layer module directly, the same module the ocapn header generator
    // reflects over, so it exports exactly the sans-io ocapn family and nothing
    // the `glowcap` root module would otherwise drag in.
    const ocapn_archive = installArchive(b, "glowcap_ocapn", host_mods[layerIndex("c_abi")], abi_version);
    const ocapn_static = ocapn_archive.static;
    const tcp_archive = installArchive(b, "glowcap_net_transport_tcp", tcp_abi_mod, abi_version);
    const relay_archive = relay_tls_build.installArchive(b, target, relay_abi_mod, abi_version);
    relay_tls_build.addArchiveChecks(b, target, optimize, relay_tls.secure_check, relay_archive.static, relay_archive.dynamic_install);
    const inproc_archive = installArchive(b, "glowcap_net_transport_inproc", inproc_abi_mod, abi_version);
    const onion_archive = installArchive(b, "glowcap_net_transport_onion", onion_abi_mod, abi_version);
    const host_archive = installArchive(b, "glowcap_host", host_archive_mod, abi_version);
    const host_static = host_archive.static;
    const driver_archive = installArchive(b, "glowcap_driver", driver_archive_mod, abi_version);
    const swift_peer = modules.glowcapExecutable(b, lib_mod, target, optimize, "swift-peer", "test/driver/swift_peer.zig");
    swift_peer.root_module.addAnonymousImport("fake_tor", .{ .root_source_file = b.path("test/support/onion_fake_daemon.zig"), .imports = &.{.{ .name = "glowcap", .module = lib_mod }} });

    // Install each archive's public header.
    inline for (archive_table) |arch| {
        if (arch.header) |hdr| {
            if (arch.default_install) {
                const install_hdr = b.addInstallHeaderFile(b.path(b.fmt("include/{s}", .{hdr})), hdr);
                b.getInstallStep().dependOn(&install_hdr.step);
            }
        }
    }
    inline for (shared_header_table) |hdr| {
        const install_hdr = b.addInstallHeaderFile(b.path(b.fmt("include/{s}", .{hdr})), hdr);
        b.getInstallStep().dependOn(&install_hdr.step);
    }

    // ── The gate and its members ─────────────────────────────────────────────
    // The hermetic gate registers from tools/build/gates.zig: `check`, the
    // suites, fuzz wiring, the structure gates, cross-compile, and the wasm32
    // Host family. The handles come back for everything below.
    const gates = gates_build.register(.{
        .b = b,
        .target = target,
        .optimize = optimize,
        .lib_mod = lib_mod,
        .host_mods = host_mods,
        .tcp_abi_mod = tcp_abi_mod,
        .relay_check_abi_mod = relay_check_abi_mod,
        .inproc_abi_mod = inproc_abi_mod,
        .onion_abi_mod = onion_abi_mod,
        .host_abi_mod = host_abi_mod,
        .driver_abi_mod = driver_abi_mod,
    });
    const check_step = gates.check_step;
    const runtime_gate = gates.runtime_gate;
    const test_filter = gates.test_filter;
    const wasm_driver_install_step = gates.wasm_install;
    const profiles = profile_build.register(b, gates.check_step);
    @import("tools/build/bend.zig").register(b, host_mods[layerIndex("model")], host_mods[layerIndex("session")]);
    const loam_engines = @import("tools/build/loam.zig").register(b, target, optimize, host_mods[layerIndex("loam_core")], gates, profiles);
    const loam_abi = @import("tools/build/loam_abi.zig").register(b, target, optimize, abi_version, host_mods, host_abi_mod, loam_engines.lmdb, loam_engines.sqlite, gates);

    // The generated headers and binding mirrors register from
    // tools/build/gen.zig; the resident-dependent rows join below once the
    // iroh and WebRTC residents exist.
    const gen_support = gen_build.createSupport(b, target, optimize, host_mods);
    const gen_ctx = gen_build.Context{
        .b = b,
        .target = target,
        .optimize = optimize,
        .check_step = check_step,
        .runtime_gate = runtime_gate,
        .host_mods = host_mods,
        .host_abi_mod = host_abi_mod,
        .driver_abi_mod = driver_abi_mod,
        .loam = loam_abi,
        .reflected_archives = .{ .tcp = tcp_abi_mod, .inproc = inproc_abi_mod, .relay = relay_check_abi_mod, .onion = onion_abi_mod },
        .support = gen_support,
    };
    const interface_checker = gen_build.register(gen_ctx);

    // Every step that drives a real headless Chromium depends on this one
    // preparation (tools/build/browser_preflight.zig).
    const browser_preflight = browser_preflight_build.register(b);

    mark_build.register(b, browser_preflight);

    // The documentation site pipeline (autodoc, the transport example
    // snippets and their per-language checks, the Zine render, and the local
    // preview) registers as one subject from tools/build/site.zig; the
    // language-check handles come back for the `bindings` aggregate.
    const site_reg = site_build.register(.{
        .b = b,
        .target = target,
        .optimize = optimize,
        .lib_mod = lib_mod,
        .model_mod = host_mods[layerIndex("model")],
        .check_step = check_step,
        .pin_port = pin_port,
        .browser_preflight = browser_preflight,
    });
    relay_tls_build.addSiteRelayExamples(
        b,
        target,
        optimize,
        lib_mod,
        relay_tls.check_relay,
        site_reg.zig_examples_check,
    );

    // The examples register from tools/build/examples.zig; all of them ride
    // `check`.
    examples_build.register(b, target, optimize, lib_mod, check_step, ocapn_static, host_static, loam_engines.sqlite);
    // Optimize mode is per-module: every consumer that claims optimized
    // glowcap figures imports this dedicated ReleaseFast graph, never
    // `lib_mod`. The benches and their `perf-check` tripwire register from
    // tools/build/bench.zig; the Cap'n Proto fixture generator joins the gen
    // family it belongs to.
    const fast_lib_mod = graphFromTable(b, target, .fast, &layer_table, false)[layerIndex("glowcap")];
    bench_build.register(b, target, optimize, lib_mod, fast_lib_mod, host_mods, check_step, runtime_gate, profiles);
    gen_build.registerCapnpFixtures(b, target, optimize, lib_mod, check_step);

    // The per-language test suites and their aggregates register from
    // tools/build/bindings_steps.zig; the iroh-dependent wiring joins below,
    // where the iroh ABI steps exist.
    const bindings_reg = bindings_steps_build.register(b, site_reg);
    const bindings_step = bindings_reg.bindings_step;
    const suite_runs = bindings_reg.suite_runs;

    // Shared Zig interop-driver harness, one instance for every interop
    // executable (the goblins family's drivers and the iroh drivers below).
    const conversation_harness_mod = conversationHarnessModule(b, target, optimize, lib_mod);

    // The live external-authority family (every conversation against a real
    // Goblins vat, the live transport-scale and Tor proofs, and the
    // cross-implementation benches) registers as one subject from
    // tools/build/goblins.zig; the handles come back for `check-external`.
    const goblins_reg = goblins_build.register(.{
        .b = b,
        .target = target,
        .optimize = optimize,
        .lib_mod = lib_mod,
        .fast_lib_mod = fast_lib_mod,
        .conversation_harness_mod = conversation_harness_mod,
        .check_step = check_step,
        .pin_port = pin_port,
    });

    // The runtime plumbing both Rust sidecars share (transports/sidecar-runtime)
    // is tested on its own; each sidecar's cargo build pulls it in by path.
    cargo.registerSidecarRuntime(b);

    // The iroh netlayer family (sidecar, resident, live drivers, the
    // ADR-0024 seam, the site snippets and locator suite, and the C ABI
    // companion) registers from tools/build/iroh.zig.
    const iroh_reg = iroh_build.registerSteps(.{
        .b = b,
        .target = target,
        .optimize = optimize,
        .abi_version = abi_version,
        .lib_mod = lib_mod,
        .host_mods = host_mods,
        .host_abi_mod = host_abi_mod,
        .driver_abi_mod = driver_abi_mod,
        .conversation_harness_mod = conversation_harness_mod,
        .check_step = check_step,
        .site_zig_examples_check = site_reg.zig_examples_check,
        .profiles = profiles,
    });
    const iroh_resident_mod = iroh_reg.resident_mod;
    const iroh_sidecar_archive = iroh_reg.sidecar_archive;
    const iroh_abi_step = iroh_reg.abi_step;
    bindings_steps_build.registerSwift(b, swift_peer, &.{ ocapn_archive, host_archive, driver_archive, tcp_archive }, onion_archive, iroh_abi_step);
    for (bindings_steps_build.suites, suite_runs) |suite, run| {
        if (suite.needs_iroh_abi) run.step.dependOn(iroh_abi_step);
    }
    bindings_step.dependOn(iroh_reg.abi_test_step);

    // The WebRTC DataChannel netlayer family (ADR-0035) registers as one
    // subject from tools/build/webrtc.zig: the sidecar's cargo steps, the
    // hermetic compile objects that ride `check`, the live interop and
    // browser proofs, the driver-provider seam, and the public C ABI
    // companion. The resident module comes back for the generated-header and
    // binding-layout steps below, which mint their own C ABI modules over it.
    const webrtc_reg = webrtc_build.register(.{
        .b = b,
        .target = target,
        .optimize = optimize,
        .abi_version = abi_version,
        .lib_mod = lib_mod,
        .foundation_mod = host_mods[layerIndex("foundation")],
        .crypto_mod = host_mods[layerIndex("crypto")],
        .model_mod = host_mods[layerIndex("model")],
        .engine_mod = host_mods[layerIndex("engine")],
        .net_mod = host_mods[layerIndex("net")],
        .ocapn_abi_mod = host_mods[layerIndex("c_abi")],
        .c_abi_shared_mod = host_mods[layerIndex("c_abi_shared")],
        .host_abi_mod = host_abi_mod,
        .driver_abi_mod = driver_abi_mod,
        .conversation_harness_mod = conversation_harness_mod,
        .check_step = check_step,
        .site_zig_examples_check = site_reg.zig_examples_check,
        .browser_preflight = browser_preflight,
        .wasm_driver_install = wasm_driver_install_step,
    });
    const webrtc_resident_mod = webrtc_reg.resident_mod;

    // Hermetic type-check of the public iroh C ABI: an object, so its externs
    // need no definition, `zig build check` catches rot in this module (and the
    // resident surface it drives) without cargo. Linking stays in `iroh-abi`.
    const iroh_abi_check_mod = gen_build.irohAbiModule(b, target, optimize, host_mods, iroh_resident_mod);
    const iroh_abi_check = b.addObject(.{
        .name = "iroh-abi-check",
        .root_module = iroh_abi_check_mod,
    });
    check_step.dependOn(&iroh_abi_check.step);

    gen_build.registerMirrors(gen_ctx, iroh_resident_mod, webrtc_resident_mod);

    // The per-binding client families (the `bindings-*` aggregates and their
    // per-language rows) register from tools/build/binding_families.zig.
    binding_families_build.register(b, pin_port, iroh_abi_step, .{
        .abi_step = webrtc_reg.abi_step,
        .answerer_step = webrtc_reg.answerer_install_step,
        .offerer_step = webrtc_reg.offerer_install_step,
    });

    // Release packaging consumes the archive table directly. The stage copies
    // only these names, so a dirty zig-out cannot leak another target or an
    // internal artifact into a published bundle.
    var release_static_archives: std.ArrayList([]const u8) = .empty;
    var release_dynamic_archives: std.ArrayList([]const u8) = .empty;
    var release_headers: std.ArrayList([]const u8) = .empty;
    for (archive_table) |arch| {
        if (arch.default_install) release_static_archives.append(b.allocator, arch.artifact) catch @panic("OOM");
        release_dynamic_archives.append(b.allocator, arch.artifact) catch @panic("OOM");
        if (arch.header) |header| release_headers.append(b.allocator, header) catch @panic("OOM");
    }
    for (shared_header_table) |header| release_headers.append(b.allocator, header) catch @panic("OOM");
    // ── Cross-language application demos (siblings of `check`) ───────────────
    // The Zig demo clients' shared helper modules under
    // `apps/_demo/zig/`: the typed room-error vocabulary, the
    // one-shot usage printer, and the tools capability checklist. Each helper
    // is minted once and imported by the clients that name it.
    const demo_rooms_cli_mod = b.createModule(.{ .root_source_file = b.path("apps/_demo/zig/rooms_cli.zig"), .target = target, .optimize = optimize });
    demo_rooms_cli_mod.addImport("driver_core", host_mods[layerIndex("driver_core")]);
    const demo_usage_mod = b.createModule(.{ .root_source_file = b.path("apps/_demo/zig/usage.zig"), .target = target, .optimize = optimize });
    const demo_tools_check_mod = b.createModule(.{ .root_source_file = b.path("apps/_demo/zig/tools_check.zig"), .target = target, .optimize = optimize });

    // The rooms application family (language clients, its process suites, the
    // demos, the browser UI serves, the rooms-web proofs, and deploy prep)
    // registers as one subject from tools/build/rooms.zig.
    // The product CLI below stays here as its own subject.
    const rooms = rooms_build.register(.{
        .b = b,
        .version = abi_version,
        .target = target,
        .optimize = optimize,
        .lib_mod = lib_mod,
        .iroh_resident_mod = iroh_resident_mod,
        .demo_rooms_cli_mod = demo_rooms_cli_mod,
        .demo_usage_mod = demo_usage_mod,
        .check_step = check_step,
        .runtime_gate = runtime_gate,
        .browser_preflight = browser_preflight,
        .wasm_driver_install = wasm_driver_install_step,
        .wasm_archives = gates.wasm_archives,
        .iroh_abi_step = iroh_abi_step,
        .iroh_sidecar_archive = iroh_sidecar_archive,
        .zig_archives = &.{
            ocapn_archive.static_install,
            host_archive.static_install,
            driver_archive.static_install,
            tcp_archive.static_install,
            relay_archive.static_install,
            inproc_archive.static_install,
            onion_archive.static_install,
            loam_abi.zig_installs[0],
            loam_abi.zig_installs[1],
            loam_abi.zig_installs[2],
            loam_abi.zig_installs[3],
            iroh_abi_step,
            webrtc_reg.abi_step,
        },
        .ocapn_install = ocapn_archive.dynamic_install,
        .host_install = host_archive.dynamic_install,
        .driver_install = driver_archive.dynamic_install,
        .tcp_install = tcp_archive.dynamic_install,
        .relay_install = relay_archive.dynamic_install,
        .pin_port = pin_port,
        .attach = attach,
    });
    // The site's Rooms pictures are captured from the shipped page: the
    // render always waits for a fresh capture. The preview launcher owns its
    // cold-start capture so local output files never change the build graph.
    site_reg.render.dependOn(rooms.site_captures);
    // The Rooms page is exported under the site's assets the same way, so the
    // render carries the current page at rooms/app/.
    site_reg.render.dependOn(rooms.site_page);
    const rooms_services_install = rooms.services_install;
    release_build.register(b, target, optimize, abi_version, &.{ iroh_abi_step, webrtc_reg.abi_step }, check_step, .{
        .static_archives = release_static_archives.items,
        .dynamic_archives = release_dynamic_archives.items,
        .headers = release_headers.items,
    });

    b.top_level_steps.get("portable-package-test").?.step.dependOn(browser_preflight);

    // External conformance and the shipped Rooms page proofs meet in the
    // opt-in external gate after both families have registered their steps.
    conformance_build.register(b, target, optimize, lib_mod, check_step, pin_port, goblins_reg, rooms.web_proofs);

    // The cross-runtime relay matrix and the live Goblins relay/rooms proofs
    // register from tools/build/relay_matrix.zig.
    relay_matrix_build.register(b, pin_port, wasm_driver_install_step, browser_preflight, iroh_abi_step, rooms_services_install);

    cli_build.add(b, .{
        .target = target,
        .optimize = optimize,
        .glowcap = lib_mod,
        .iroh = iroh_resident_mod,
        .relay_tls = relay_tls.relay,
        .check_relay = relay_tls.check_relay,
        .version = abi_version,
        .iroh_sidecar_archive = iroh_sidecar_archive,
        .check = check_step,
        .test_filter = test_filter,
    });

    // The tasks, tools, and accountability applications register from
    // tools/build/apps_demos.zig.
    apps_demos_build.register(b, target, optimize, lib_mod, loam_engines.sqlite, check_step, runtime_gate, pin_port, attach, demo_usage_mod, demo_tools_check_mod, interface_checker);

    // The formatting, per-scope, and detached-package checks register from
    // tools/build/bindings_steps.zig, over the archives and suite runs.
    bindings_steps_build.registerChecks(b, check_step, onion_archive.dynamic_install, &.{ iroh_abi_step, webrtc_reg.abi_step }, rooms.rust_lint, rooms.browser_application, bindings_reg);

    // The ocapnviz visualizer's steps register from tools/build/ocapnviz_steps.zig.
    const ocapnviz = ocapnviz_steps_build.register(b, check_step, runtime_gate, wasm_driver_install_step, browser_preflight, rooms_services_install);
    // The site serves the visualizer beside the Rooms page, built the same
    // way: fresh for every render, at ocapnviz/.
    site_reg.render.dependOn(ocapnviz.site_page);
    site_reg.film_ocapnviz.dependOn(ocapnviz.site_page);
    // The film's trace host runs the Rooms server and loads the installed C ABI
    // archives through the TypeScript binding, as `ocapnviz-live-browser` does.
    site_reg.film_ocapnviz.dependOn(b.getInstallStep());
    site_reg.film_ocapnviz.dependOn(rooms_services_install);
    for (rooms.film_traced) |traced| traced.dependOn(ocapnviz.site_page);
    // The ocapnviz films go last, so no two films share the machine, and the
    // video waits on them, so every film comes before the render.
    site_reg.film_ocapnviz.dependOn(rooms.film_traced[1]);

    // Finalize graph-level runtime policing after every registrar has had a
    // chance to add members to `check`.
    toolchain_build.register(b, check_step, runtime_gate, target, optimize);

    // Serena's SolidLSP ZLS adapter hard-codes build-on-save args to
    // `zig build build`; keep that editor-only alias pointed at the normal
    // install step. The project correctness gate remains `zig build check`.
    const build_step = b.step("build", "Build and install the glowcap C ABI archives");
    build_step.dependOn(b.getInstallStep());

    // The step inventory reads the whole graph, so it registers last.
    build_steps_doc.register(b, gates.source_check_step);
    // Every test compilation is registered by now, and `-Dcompile-only` has not yet rewired the graph.
    source_roots.pass(b, gates.source_check_run, gates.lint_run);
    // Rewiring every top-level step follows the inventory, which reads them.
    execution.registerCompileOnly(b);
}
