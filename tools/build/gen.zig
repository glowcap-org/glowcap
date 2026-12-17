//! Generated headers and binding mirrors. Each row runs the same verify/emit
//! harness. The `*-check` steps ride `check`, and the bare steps rewrite committed
//! mirrors.

const std = @import("std");
const root = @import("../../build.zig");
const commands = @import("commands.zig");
const modules = @import("modules.zig");
const execution = @import("execution.zig");
const ffi_omissions = @import("../check/source_check/ffi_omissions.zig");
const rust_omissions = ffi_omissions.path("rust");
const racket_omissions = ffi_omissions.path("racket");
const python_omissions = ffi_omissions.path("python");
const ts_omissions = ffi_omissions.path("ts");
const shared_omissions = ffi_omissions.path("shared");

const AbiImport = modules.AbiImport;
const layerIndex = root.layerIndex;
const iroh_build = @import("iroh.zig");
const webrtc_build = @import("webrtc.zig");

/// The iroh C ABI module: `transportAbiModule` over
/// `src/c_abi/net_transport/iroh/mod.zig` with the injected `iroh` resident
/// alongside the shared layer instances. The shared vocabulary leaf (not the
/// `c_abi` ocapn root) keeps `libglowcap_net_transport_iroh` symbol-disjoint
/// from `libglowcap_ocapn`.
pub fn irohAbiModule(
    b: *std.Build,
    t: std.Build.ResolvedTarget,
    o: std.lang.Optimize,
    host_mods: []*std.Build.Module,
    resident: *std.Build.Module,
) *std.Build.Module {
    return iroh_build.abiModule(b, t, o, host_mods[layerIndex("model")], host_mods[layerIndex("net")], host_mods[layerIndex("c_abi_shared")], resident);
}

/// The webrtc C ABI module over `host_mods`. The body lives with the WebRTC
/// family in `tools/build/webrtc.zig` (ADR-0035, mirroring
/// `irohAbiModule`), and this adapter only resolves the layer instances.
fn webrtcAbiModule(
    b: *std.Build,
    t: std.Build.ResolvedTarget,
    o: std.lang.Optimize,
    host_mods: []*std.Build.Module,
    resident: *std.Build.Module,
) *std.Build.Module {
    return webrtc_build.abiModule(b, t, o, host_mods[layerIndex("crypto")], host_mods[layerIndex("c_abi_shared")], resident);
}

const HeaderGen = struct {
    /// The write step's name. The check step is `<name>-check`.
    name: []const u8,
    check_desc: []const u8,
    write_desc: []const u8,
    generator: []const u8,
    /// The Zig module the generator reflects, when it reflects one. A
    /// generator whose table is its own authority names none.
    reflects: ?AbiImport = null,
    /// Extra reflected archives for multi-archive binding mirrors.
    extra_imports: []const AbiImport = &.{},
    /// Binding-owned declaration omissions, outside published package roots.
    omissions: ?[]const u8 = null,
    /// The generator reads parameter names from the committed headers, so its
    /// write runs after every `gen-header-*` write step. Headers register first.
    reads_headers: bool = false,
    test_step: ?*std.Build.Step = null,
};

pub const Support = struct {
    iroh_sidecar_stub: *std.Build.Module,
    webrtc_sidecar_stub: *std.Build.Module,
    output: *std.Build.Module,
    reflect: *std.Build.Module,
    c_abi_shared: *std.Build.Module,
    iroh_policy: *std.Build.Module,
    iroh_sidecar: *std.Build.Module,
    frame_stream: *std.Build.Module,
    binding_policy: *std.Build.Module,
};

pub fn createSupport(
    bb: *std.Build,
    tgt: std.Build.ResolvedTarget,
    opt: std.lang.Optimize,
    host_mods: []*std.Build.Module,
) Support {
    const iroh_policy = bb.createModule(.{
        .root_source_file = bb.path("src/net/transport/iroh/policy.zig"),
        .target = tgt,
        .optimize = opt,
    });
    const iroh_sidecar = bb.createModule(.{
        .root_source_file = bb.path("src/net/transport/iroh/sidecar.zig"),
        .target = tgt,
        .optimize = opt,
    });
    iroh_sidecar.addImport("foundation", host_mods[layerIndex("foundation")]);
    iroh_sidecar.addImport("crypto", host_mods[layerIndex("crypto")]);
    const frame_stream = bb.createModule(.{
        .root_source_file = bb.path("src/net/frame_stream.zig"),
        .target = tgt,
        .optimize = opt,
    });
    frame_stream.addImport("foundation", host_mods[layerIndex("foundation")]);
    frame_stream.addImport("model", host_mods[layerIndex("model")]);
    frame_stream.addImport("codec", host_mods[layerIndex("codec")]);
    frame_stream.addImport("engine", host_mods[layerIndex("engine")]);

    return .{
        .c_abi_shared = host_mods[layerIndex("c_abi_shared")],
        .iroh_sidecar_stub = bb.createModule(.{
            .root_source_file = bb.path("tools/gen/stub/iroh_sidecar.zig"),
            .target = tgt,
            .optimize = opt,
        }),
        .webrtc_sidecar_stub = bb.createModule(.{
            .root_source_file = bb.path("tools/gen/stub/webrtc_sidecar.zig"),
            .target = tgt,
            .optimize = opt,
        }),
        .output = bb.createModule(.{
            .root_source_file = bb.path("tools/gen/output.zig"),
            .target = tgt,
            .optimize = opt,
        }),
        .reflect = bb.createModule(.{
            .root_source_file = bb.path("tools/gen/reflect.zig"),
            .target = tgt,
            .optimize = opt,
        }),
        .iroh_policy = iroh_policy,
        .iroh_sidecar = iroh_sidecar,
        .frame_stream = frame_stream,
        .binding_policy = bb.createModule(.{
            .root_source_file = bb.path("tools/gen/binding/policy.zig"),
            .target = tgt,
            .optimize = opt,
        }),
    };
}

const ReflectedArchives = struct {
    tcp: *std.Build.Module,
    inproc: *std.Build.Module,
    relay: *std.Build.Module,
    onion: *std.Build.Module,
};

/// Set once a generator that reads the headers has taken its edges, after
/// which a header generator would register too late to be one of them.
var headers_read = false;

fn addHeaderGen(
    bb: *std.Build,
    check_agg: *std.Build.Step,
    tgt: std.Build.ResolvedTarget,
    opt: std.lang.Optimize,
    support: Support,
    hg: HeaderGen,
) void {
    const gen_mod = bb.createModule(.{
        .root_source_file = bb.path(hg.generator),
        .target = tgt,
        .optimize = opt,
    });
    if (hg.reflects) |imp| gen_mod.addImport(imp.name, imp.module);
    for (hg.extra_imports) |imp| gen_mod.addImport(imp.name, imp.module);
    gen_mod.addImport("iroh_sidecar_stub", support.iroh_sidecar_stub);
    gen_mod.addImport("webrtc_sidecar_stub", support.webrtc_sidecar_stub);
    gen_mod.addImport("output", support.output);
    gen_mod.addImport("reflect", support.reflect);
    gen_mod.addImport("c_abi_shared", support.c_abi_shared);
    gen_mod.addImport("binding_policy", support.binding_policy);
    if (hg.omissions) |path| {
        // The policy's table and the table every binding shares, each with its
        // path, so a refused entry names the file that holds it.
        const source = bb.addOptions();
        source.addOption([]const u8, "path", path);
        source.addOption([]const u8, "shared_path", shared_omissions);
        gen_mod.addOptions("binding_omissions_source", source);
        gen_mod.addAnonymousImport("binding_omissions", .{
            .root_source_file = bb.path(path),
            .target = tgt,
            .optimize = opt,
        });
        gen_mod.addAnonymousImport("shared_omissions", .{
            .root_source_file = bb.path(shared_omissions),
            .target = tgt,
            .optimize = opt,
        });
    }

    if (hg.test_step) |step| {
        const tests = bb.addTest(.{ .name = step.name, .root_module = gen_mod });
        const run = execution.addZigTest(bb, tests, .unit_test);
        step.dependOn(&run.step);
        check_agg.dependOn(step);
    }

    const check_mod = bb.createModule(.{
        .root_source_file = bb.path("tools/gen/verify.zig"),
        .target = tgt,
        .optimize = opt,
    });
    check_mod.addImport("generator", gen_mod);
    check_mod.addImport("iroh_sidecar_stub", support.iroh_sidecar_stub);
    check_mod.addImport("webrtc_sidecar_stub", support.webrtc_sidecar_stub);
    const check_name = bb.fmt("{s}-check", .{hg.name});
    const check_exe = bb.addExecutable(.{ .name = check_name, .root_module = check_mod });
    if (std.mem.eql(u8, hg.name, "gen-interface-fixtures")) {
        @import("interface_bench.zig").registerGeneration(bb, check_exe, opt);
    }
    const check_run = execution.addArtifact(bb, .{ .deterministic = 30 }, check_exe);
    check_run.setCwd(bb.path("."));
    const check_step_h = bb.step(check_name, hg.check_desc);
    check_step_h.dependOn(&check_run.step);
    check_agg.dependOn(check_step_h);

    const write_mod = bb.createModule(.{
        .root_source_file = bb.path("tools/gen/emit.zig"),
        .target = tgt,
        .optimize = opt,
    });
    write_mod.addImport("generator", gen_mod);
    write_mod.addImport("iroh_sidecar_stub", support.iroh_sidecar_stub);
    write_mod.addImport("webrtc_sidecar_stub", support.webrtc_sidecar_stub);
    const write_exe = bb.addExecutable(.{ .name = hg.name, .root_module = write_mod });
    const write_run = execution.addArtifact(bb, .build_tool, write_exe);
    write_run.setCwd(bb.path("."));
    write_run.has_side_effects = true;
    const write_step_h = bb.step(hg.name, hg.write_desc);
    write_step_h.dependOn(&write_run.step);
    const is_header = std.mem.startsWith(u8, hg.name, "gen-header-");
    if (is_header and headers_read) std.debug.panic("{s} registered after a generator that reads the headers; register it before them", .{hg.name});
    if (hg.reads_headers) {
        headers_read = true;
        // The edge is on the run, because a step's dependencies run in parallel
        // with each other.
        for (bb.top_level_steps.values()) |top| {
            if (std.mem.startsWith(u8, top.step.name, "gen-header-") and !std.mem.endsWith(u8, top.step.name, "-check")) {
                write_run.step.dependOn(&top.step);
            }
        }
    }
}

pub const Context = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    check_step: *std.Build.Step,
    runtime_gate: *execution.RuntimeGate,
    host_mods: []*std.Build.Module,
    host_abi_mod: *std.Build.Module,
    driver_abi_mod: *std.Build.Module,
    /// The Loam archives' ABI modules, one per companion.
    loam: @import("loam_abi.zig").Registered,
    reflected_archives: ReflectedArchives,
    support: Support,
};

/// The base rows: every generator that needs no injected sidecar resident.
pub fn register(ctx: Context) *std.Build.Step.Compile {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const check_step = ctx.check_step;
    const host_mods = ctx.host_mods;
    const host_abi_mod = ctx.host_abi_mod;
    const driver_abi_mod = ctx.driver_abi_mod;
    const reflected_archives = ctx.reflected_archives;
    const support = ctx.support;

    const rooms_protocol_test = b.step("rooms-protocol-test", "Test the Rooms wire grammar generator's naming helpers and registration id form");
    const interface_test = b.step("interface-test", "Test bounded interface descriptions and generation allocation failures");
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-interface-fixtures",
        .check_desc = "Verify interface qualification projections match the authored Syrup fixtures",
        .write_desc = "Generate interface qualification projections from authored Syrup fixtures",
        .generator = "tools/interface/generate.zig",
        .test_step = interface_test,
        .extra_imports = &.{
            .{ .name = "syrup", .module = host_mods[layerIndex("codec")].import_table.get("syrup").? },
            .{ .name = "contract", .module = b.createModule(.{ .root_source_file = b.path("test/interface/contracts.syrup") }) },
            .{ .name = "messages", .module = b.createModule(.{ .root_source_file = b.path("test/interface/messages.syrup") }) },
            .{ .name = "compound_contract", .module = b.createModule(.{ .root_source_file = b.path("test/interface/compounds.syrup") }) },
            .{ .name = "scalar_bound_contract", .module = b.createModule(.{ .root_source_file = b.path("test/interface/scalar_bounds.syrup") }) },
            .{ .name = "scalar_text", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/scalars.interface") }) },
            .{ .name = "authoring_text", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/comparison.interface") }) },
            .{ .name = "authoring_expected", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/comparison.syrup") }) },
            .{ .name = "imported_text", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/imports/board.interface") }) },
            .{ .name = "imported_shared", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/imports/shared/loam.interface") }) },
            .{ .name = "imported_expected", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/imports/expected.syrup") }) },
            .{ .name = "authored_entry", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/contracts/contracts.interface") }) },
            .{ .name = "authored_tasks", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/contracts/tasks.interface") }) },
            .{ .name = "authored_loam", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/contracts/loam.interface") }) },
            .{ .name = "authored_fixtures", .module = b.createModule(.{ .root_source_file = b.path("test/interface/authoring/contracts/fixtures.interface") }) },
        },
    });

    const authoring_module = b.createModule(.{
        .root_source_file = b.path("tools/interface/authoring_check.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    authoring_module.addImport("syrup", host_mods[layerIndex("codec")].import_table.get("syrup").?);
    const authoring_exe = b.addExecutable(.{ .name = "interface-authoring", .root_module = authoring_module });
    const authoring_install = b.addInstallArtifact(authoring_exe, .{});
    interface_test.dependOn(&authoring_install.step);
    const authoring_cli_check = commands.addRootedSystemCommand(b, .{ .deterministic = 30 }, &.{ "python3", "test/interface/authoring/check_cli.py" });
    authoring_cli_check.addArtifactArg2(authoring_exe, .{});
    interface_test.dependOn(&authoring_cli_check.step);
    const authoring_output_check = commands.addRootedSystemCommand(b, .{ .deterministic = 30 }, &.{ "python3", "test/interface/authoring/check_output.py" });
    authoring_output_check.addArtifactArg2(authoring_exe, .{});
    interface_test.dependOn(&authoring_output_check.step);
    @import("interface_authoring.zig").register(b, authoring_exe, interface_test, ctx.runtime_gate);

    const interface_fixtures = commands.addRootedSystemCommand(b, .{ .deterministic = 30 }, &.{ "python3", "test/interface/check_fixtures.py" });
    const interface_step = b.step("interface-fixtures-check", "Verify authored interface contract and message fixtures");
    interface_step.dependOn(&interface_fixtures.step);
    check_step.dependOn(interface_step);

    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-binding-loam-layout",
        .check_desc = "Verify reflected Rust Loam layouts and fingerprints",
        .write_desc = "Generate Rust Loam layouts and fingerprints",
        .generator = "tools/gen/binding/loam_layout.zig",
        .reflects = .{ .name = "c_abi_loam", .module = ctx.loam.portable },
        .extra_imports = &.{ .{ .name = "c_abi_loam_lmdb", .module = ctx.loam.lmdb }, .{ .name = "c_abi_loam_sqlite", .module = ctx.loam.sqlite }, .{ .name = "c_abi_loam_volatile", .module = ctx.loam.volatile_abi }, .{ .name = "c_abi_shared", .module = host_mods[layerIndex("c_abi_shared")] } },
    });
    // ── Generated headers / binding mirrors (per archive; ADR-0022) ──────────
    // Each row reflects a Zig C ABI module through the shared verify/emit
    // harness. `*-check` steps fail on stale committed mirrors; bare steps
    // rewrite them.
    const header_gens = [_]HeaderGen{
        .{ .name = "gen-header-loam", .check_desc = "Verify portable Loam header", .write_desc = "Generate portable Loam header", .generator = "tools/gen/header/loam.zig", .reflects = .{ .name = "c_abi_loam", .module = ctx.loam.portable } },
        .{ .name = "gen-header-loam-lmdb", .check_desc = "Verify LMDB Loam companion header", .write_desc = "Generate LMDB Loam companion header", .generator = "tools/gen/header/loam_lmdb.zig", .reflects = .{ .name = "c_abi_loam_lmdb", .module = ctx.loam.lmdb } },
        .{ .name = "gen-header-loam-sqlite", .check_desc = "Verify SQLite Loam companion header", .write_desc = "Generate SQLite Loam companion header", .generator = "tools/gen/header/loam_sqlite.zig", .reflects = .{ .name = "c_abi_loam_sqlite", .module = ctx.loam.sqlite } },
        .{ .name = "gen-header-loam-volatile", .check_desc = "Verify in-memory Loam companion header", .write_desc = "Generate in-memory Loam companion header", .generator = "tools/gen/header/loam_volatile.zig", .reflects = .{ .name = "c_abi_loam_volatile", .module = ctx.loam.volatile_abi } },
        .{
            .name = "gen-header-locator",
            .check_desc = "Verify include/glowcap_locator.h matches the shared locator ABI (fails if stale)",
            .write_desc = "Regenerate include/glowcap_locator.h from c_abi/shared/locator.zig",
            .generator = "tools/gen/header/locator.zig",
            .reflects = .{ .name = "c_abi_shared", .module = host_mods[layerIndex("c_abi_shared")] },
        },
        .{
            .name = "gen-header-ocapn",
            .check_desc = "Verify include/glowcap_ocapn.h matches src/c_abi/ocapn (fails if stale)",
            .write_desc = "Regenerate include/glowcap_ocapn.h from src/c_abi/ocapn",
            .generator = "tools/gen/header/ocapn.zig",
            .reflects = .{ .name = "c_abi", .module = host_mods[layerIndex("c_abi")] },
        },
        .{
            .name = "gen-header-host",
            .check_desc = "Verify include/glowcap_host.h matches src/c_abi/host (fails if stale)",
            .write_desc = "Regenerate include/glowcap_host.h from src/c_abi/host",
            .generator = "tools/gen/header/host.zig",
            .reflects = .{ .name = "c_abi_host", .module = host_abi_mod },
        },
        .{
            .name = "gen-own-wire",
            .check_desc = "Verify src/ocapn/model/own_wire.zig fingerprints what the encoders write (fails if stale)",
            .write_desc = "Regenerate the own-wire fingerprint in src/ocapn/model/own_wire.zig from the Syrup and Cap'n Proto encoders",
            .generator = "tools/gen/own_wire.zig",
            .reflects = .{ .name = "codec", .module = host_mods[layerIndex("codec")] },
            .extra_imports = &.{.{ .name = "model", .module = host_mods[layerIndex("model")] }},
        },
        .{
            .name = "gen-header-transport-provider",
            .check_desc = "Verify include/glowcap_transport_provider.h matches the shared provider ABI (fails if stale)",
            .write_desc = "Regenerate include/glowcap_transport_provider.h from c_abi/shared",
            .generator = "tools/gen/header/transport_provider.zig",
            .reflects = .{ .name = "c_abi_shared", .module = host_mods[layerIndex("c_abi_shared")] },
        },
        .{
            .name = "gen-header-driver",
            .check_desc = "Verify include/glowcap_driver.h matches src/c_abi/driver (fails if stale)",
            .write_desc = "Regenerate include/glowcap_driver.h from src/c_abi/driver",
            .generator = "tools/gen/header/driver.zig",
            .reflects = .{ .name = "c_abi_driver", .module = driver_abi_mod },
            .extra_imports = &.{.{ .name = "c_abi_host", .module = host_abi_mod }},
        },
        .{
            .name = "gen-header-net-transport-tcp",
            .check_desc = "Verify include/glowcap_net_transport_tcp.h matches src/c_abi/net_transport/tcp (fails if stale)",
            .write_desc = "Regenerate include/glowcap_net_transport_tcp.h from src/c_abi/net_transport/tcp",
            .generator = "tools/gen/header/net_tcp.zig",
            .reflects = .{ .name = "c_abi_net_transport_tcp", .module = reflected_archives.tcp },
        },
        .{
            .name = "gen-header-net-transport-inproc",
            .check_desc = "Verify include/glowcap_net_transport_inproc.h matches src/c_abi/net_transport/inproc (fails if stale)",
            .write_desc = "Regenerate include/glowcap_net_transport_inproc.h from src/c_abi/net_transport/inproc",
            .generator = "tools/gen/header/net_inproc.zig",
            .reflects = .{ .name = "c_abi_net_transport_inproc", .module = reflected_archives.inproc },
        },
        .{
            .name = "gen-header-net-transport-relay",
            .check_desc = "Verify include/glowcap_net_transport_relay.h matches src/c_abi/net_transport/relay (fails if stale)",
            .write_desc = "Regenerate include/glowcap_net_transport_relay.h from src/c_abi/net_transport/relay",
            .generator = "tools/gen/header/net_relay.zig",
            .reflects = .{ .name = "c_abi_net_transport_relay", .module = reflected_archives.relay },
        },
        .{
            .name = "gen-header-net-transport-onion",
            .check_desc = "Verify include/glowcap_net_transport_onion.h matches src/c_abi/net_transport/onion (fails if stale)",
            .write_desc = "Regenerate include/glowcap_net_transport_onion.h from src/c_abi/net_transport/onion",
            .generator = "tools/gen/header/net_onion.zig",
            .reflects = .{ .name = "c_abi_net_transport_onion", .module = reflected_archives.onion },
        },
        .{
            .name = "gen-binding-host-action",
            .check_desc = "Verify binding HostAction decode/types match src/c_abi/host (fails if stale)",
            .write_desc = "Regenerate binding HostAction decode/types from src/c_abi/host",
            .generator = "tools/gen/binding/host_action.zig",
            .reflects = .{ .name = "c_abi_host", .module = host_abi_mod },
        },
        // The Rooms wire grammar reflects no archive: the declaration in the
        // generator is the authority, and the Deno test holds it to the
        // server's own readers.
        .{
            .name = "gen-rooms-protocol",
            .check_desc = "Verify the Rooms application and client protocol tables match tools/gen/rooms_protocol.zig (fails if stale)",
            .write_desc = "Regenerate the Rooms application and client protocol tables from tools/gen/rooms_protocol.zig",
            .generator = "tools/gen/rooms_protocol.zig",
            .test_step = rooms_protocol_test,
        },
    };

    for (header_gens) |hg| {
        addHeaderGen(b, check_step, target, optimize, support, hg);
    }
    return authoring_exe;
}

/// The resident-dependent rows: the iroh and WebRTC headers and every
/// binding mirror that reflects them, joined once the resident modules
/// exist.
pub fn registerMirrors(
    ctx: Context,
    iroh_resident_mod: *std.Build.Module,
    webrtc_resident_mod: *std.Build.Module,
) void {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const check_step = ctx.check_step;
    const host_mods = ctx.host_mods;
    const host_abi_mod = ctx.host_abi_mod;
    const driver_abi_mod = ctx.driver_abi_mod;
    const reflected_archives = ctx.reflected_archives;
    const support = ctx.support;
    const iroh_abi_mod = irohAbiModule(b, target, optimize, host_mods, iroh_resident_mod);
    const webrtc_abi_mod = webrtcAbiModule(b, target, optimize, host_mods, webrtc_resident_mod);
    const omission_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gen/binding/omissions.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const omission_run = execution.addZigTest(b, omission_tests, .unit_test);
    const omission_step = b.step("binding-omissions-test", "Test the binding omission-policy refusals against fixtures (each binding generator checks its real policy)");
    omission_step.dependOn(&omission_run.step);
    check_step.dependOn(omission_step);
    const ffi_extra_imports = [_]AbiImport{
        .{ .name = "c_abi", .module = host_mods[layerIndex("c_abi")] },
        .{ .name = "c_abi_host", .module = host_abi_mod },
        .{ .name = "c_abi_driver", .module = driver_abi_mod },
        .{ .name = "c_abi_net_transport_tcp", .module = reflected_archives.tcp },
        .{ .name = "c_abi_net_transport_inproc", .module = reflected_archives.inproc },
        .{ .name = "c_abi_net_transport_onion", .module = reflected_archives.onion },
        .{ .name = "c_abi_net_transport_relay", .module = reflected_archives.relay },
        .{ .name = "c_abi_net_transport_webrtc", .module = webrtc_abi_mod },
    };
    const ffi_layout_extra_imports = [_]AbiImport{
        .{ .name = "c_abi_loam", .module = ctx.loam.portable },
        .{ .name = "c_abi_host", .module = host_abi_mod },
        .{ .name = "c_abi_driver", .module = driver_abi_mod },
        .{ .name = "c_abi_net_transport_tcp", .module = reflected_archives.tcp },
        .{ .name = "c_abi_net_transport_iroh", .module = iroh_abi_mod },
        .{ .name = "c_abi_net_transport_relay", .module = reflected_archives.relay },
        .{ .name = "c_abi_net_transport_webrtc", .module = webrtc_abi_mod },
        .{ .name = "c_abi_net_transport_onion", .module = reflected_archives.onion },
    };
    const ts_constants_extra_imports = [_]AbiImport{
        .{ .name = "model", .module = host_mods[layerIndex("model")] },
        .{ .name = "c_abi_host", .module = host_abi_mod },
        .{ .name = "c_abi_driver", .module = driver_abi_mod },
        .{ .name = "c_abi_net_transport_iroh", .module = iroh_abi_mod },
        .{ .name = "c_abi_net_transport_webrtc", .module = webrtc_abi_mod },
        .{ .name = "c_abi_net_transport_relay", .module = reflected_archives.relay },
        .{ .name = "c_abi_net_transport_tcp", .module = reflected_archives.tcp },
        .{ .name = "c_abi_net_transport_inproc", .module = reflected_archives.inproc },
        .{ .name = "c_abi_net_transport_onion", .module = reflected_archives.onion },
    };

    // The resident-backed archives join after their Zig resident modules exist.
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-header-net-transport-iroh",
        .check_desc = "Verify include/glowcap_net_transport_iroh.h matches src/c_abi/net_transport/iroh/mod.zig (fails if stale)",
        .write_desc = "Regenerate include/glowcap_net_transport_iroh.h from src/c_abi/net_transport/iroh/mod.zig",
        .generator = "tools/gen/header/iroh.zig",
        .reflects = .{ .name = "c_abi_net_transport_iroh", .module = iroh_abi_mod },
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-iroh-sidecar-constants",
        .check_desc = "Verify the iroh sidecar's generated Rust constants match iroh transport policy, the sidecar vocabulary, and frame-stream policy (fails if stale)",
        .write_desc = "Regenerate the iroh sidecar's Rust constants from iroh transport policy, the sidecar vocabulary, and frame-stream policy",
        .generator = "tools/gen/iroh_sidecar_constants.zig",
        .reflects = .{ .name = "iroh_policy", .module = support.iroh_policy },
        .extra_imports = &.{
            .{ .name = "frame_stream", .module = support.frame_stream },
            .{ .name = "iroh_sidecar", .module = support.iroh_sidecar },
        },
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-header-net-transport-webrtc",
        .check_desc = "Verify include/glowcap_net_transport_webrtc.h matches src/c_abi/net_transport/webrtc/mod.zig (fails if stale)",
        .write_desc = "Regenerate include/glowcap_net_transport_webrtc.h from src/c_abi/net_transport/webrtc/mod.zig",
        .generator = "tools/gen/header/webrtc.zig",
        .reflects = .{ .name = "c_abi_net_transport_webrtc", .module = webrtc_abi_mod },
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-webrtc-sidecar-constants",
        .check_desc = "Verify the WebRTC sidecar's generated Rust constants match src/net/transport/webrtc.zig (fails if stale)",
        .write_desc = "Regenerate the WebRTC sidecar's Rust constants from src/net/transport/webrtc.zig",
        .generator = "tools/gen/webrtc_sidecar_constants.zig",
        .reflects = .{ .name = "webrtc", .module = webrtc_resident_mod },
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-binding-rust-ffi",
        .check_desc = "Verify the generated Rust extern blocks match src/c_abi and " ++ rust_omissions ++ " with " ++ shared_omissions ++ " (fails if stale)",
        .write_desc = "Regenerate the Rust binding's extern blocks from src/c_abi and " ++ rust_omissions ++ " with " ++ shared_omissions ++ " (types reflected, names from the generated headers, which it regenerates first)",
        .generator = "tools/gen/binding/rust_ffi.zig",
        .omissions = rust_omissions,
        .reads_headers = true,
        .reflects = .{ .name = "c_abi_net_transport_iroh", .module = iroh_abi_mod },
        .extra_imports = &(ffi_extra_imports ++ [_]AbiImport{
            .{ .name = "c_abi_loam", .module = ctx.loam.portable },
            .{ .name = "c_abi_loam_lmdb", .module = ctx.loam.lmdb },
            .{ .name = "c_abi_loam_sqlite", .module = ctx.loam.sqlite },
            .{ .name = "c_abi_loam_volatile", .module = ctx.loam.volatile_abi },
        }),
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-binding-racket-ffi",
        .check_desc = "Verify the generated Racket FFI tables match src/c_abi and " ++ racket_omissions ++ " with " ++ shared_omissions ++ " (fails if stale)",
        .write_desc = "Regenerate the Racket binding's FFI tables from src/c_abi and " ++ racket_omissions ++ " with " ++ shared_omissions ++ " (types reflected, wrapper argument names from the generated headers, which it regenerates first)",
        .generator = "tools/gen/binding/racket_ffi.zig",
        .omissions = racket_omissions,
        .reads_headers = true,
        .reflects = .{ .name = "c_abi_net_transport_iroh", .module = iroh_abi_mod },
        .extra_imports = &ffi_extra_imports,
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-binding-python-ffi",
        .check_desc = "Verify the generated Python ctypes signature tables match src/c_abi and " ++ python_omissions ++ " with " ++ shared_omissions ++ " (fails if stale)",
        .write_desc = "Regenerate the Python binding's ctypes signature tables from src/c_abi and " ++ python_omissions ++ " with " ++ shared_omissions ++ " (types are reflected and the sigs dicts are positional)",
        .generator = "tools/gen/binding/python_ffi.zig",
        .omissions = python_omissions,
        .reflects = .{ .name = "c_abi_net_transport_iroh", .module = iroh_abi_mod },
        .extra_imports = &ffi_extra_imports,
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-binding-ffi-layouts",
        .check_desc = "Verify binding FFI layout facts match src/c_abi (fails if stale)",
        .write_desc = "Regenerate binding FFI layout facts from src/c_abi (every reflected archive)",
        .generator = "tools/gen/binding/ffi_layouts.zig",
        .reflects = .{ .name = "c_abi", .module = host_mods[layerIndex("c_abi")] },
        .extra_imports = &ffi_layout_extra_imports,
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-ts-abi",
        .check_desc = "Verify the generated TypeScript ABI mirror files match src/c_abi and " ++ ts_omissions ++ " with " ++ shared_omissions ++ " (fails if stale)",
        .write_desc = "Regenerate the TypeScript ABI mirror from src/c_abi and " ++ ts_omissions ++ " with " ++ shared_omissions ++ " (every reflected archive)",
        .generator = "tools/gen/binding/ts_abi.zig",
        .omissions = ts_omissions,
        .reflects = .{ .name = "c_abi", .module = host_mods[layerIndex("c_abi")] },
        .extra_imports = &ts_constants_extra_imports,
    });
    addHeaderGen(b, check_step, target, optimize, support, .{
        .name = "gen-binding-constants",
        .check_desc = "Verify binding ABI constants match src/c_abi (fails if stale)",
        .write_desc = "Regenerate binding ABI constants from src/c_abi (every reflected archive)",
        .generator = "tools/gen/binding/constants.zig",
        .reflects = .{ .name = "c_abi", .module = host_mods[layerIndex("c_abi")] },
        .extra_imports = &ts_constants_extra_imports,
    });
}

/// The Cap'n Proto golden-fixture generator, beside the mirrors because it
/// is the same posture: a generated corpus, regenerated on purpose.
pub fn registerCapnpFixtures(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    lib_mod: *std.Build.Module,
    check_step: *std.Build.Step,
) void {
    {
        const gen_mod = b.createModule(.{
            .root_source_file = b.path("tools/gen/fixture/capnp.zig"),
            .target = target,
            .optimize = optimize,
        });
        gen_mod.addImport("glowcap", lib_mod);
        const gen_exe = b.addExecutable(.{ .name = "capnp-fixture-gen", .root_module = gen_mod });
        check_step.dependOn(&gen_exe.step);
        const gen_run = execution.addArtifact(b, .build_tool, gen_exe);
        gen_run.setCwd(b.path("."));
        gen_run.has_side_effects = true;
        b.step("gen-capnp-fixtures", "Regenerate Cap'n Proto golden fixtures under test/codec/capnp_fixtures/").dependOn(&gen_run.step);
    }
}
