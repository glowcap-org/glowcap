//! Host product and C SDK release profiles share staging, target guards, and
//! checksummed archives. Product proofs run only extracted public commands.
const std = @import("std");
const commands = @import("commands.zig");
const staging = @import("release/stage.zig");
const transaction = @import("release/transaction.zig");
pub const Manifest = staging.Manifest;

/// `companion_steps` build the shared libraries the SDK ships beside its
/// static archives, which the default install leaves out.
pub fn register(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, version: std.SemanticVersion, companion_steps: []const *std.Build.Step, check_step: *std.Build.Step, manifest: Manifest) void {
    productPreset(b, target);
    portablePackages(b, version);
    const manifest_tests = staging.addManifestTests(b);
    check_step.dependOn(&manifest_tests.step);
    b.step("product-manifest-test", "Generate and parse a sealed staged product without a release package build")
        .dependOn(&manifest_tests.step);
    const tests = commands.addRootedSystemCommand(b, .{ .deterministic = 30 }, &.{ "python3", "tools/check/glowcap_release_test.py" });
    tests.addArg(archive_script);
    // The version a release states lives in build.zig and is mirrored into the
    // C ABI, the manifests, the resolution contract, and the pages; one step
    // moves them all, and source-check holds them in lockstep.
    const set_version = b.step("set-version", "Move every stated version to -Dversion=X.Y.Z: build.zig, the C ABI constants and header, build.zig.zon, the archive-resolution contract and its copies, every tracked package manifest and lock file, the pages that state the release version, and every generated mirror, and dates the Unreleased changelog entries as the version's section");
    if (b.option([]const u8, "version", "The version set-version writes everywhere, such as 0.1.2")) |requested| {
        const bump = commands.addRootedSystemCommand(b, .build_tool, &.{ "python3", "tools/gen/set_version.py", requested });
        bump.has_side_effects = true;
        // Generated mirrors embed the version, so the bump regenerates every
        // one in the same command, from the same cache.
        const regenerate = commands.addRootedSystemCommand(b, .build_tool, &.{ b.graph.zig_exe, "build" });
        regenerate.addArg("--cache-dir");
        regenerate.addDirectoryArg2(std.Build.LazyPath.cache_root, .{ .make_absolute = true });
        regenerate.addArg("gen");
        regenerate.has_side_effects = true;
        regenerate.step.dependOn(&bump.step);
        set_version.dependOn(&regenerate.step);
    } else {
        set_version.dependOn(&b.addFail("set-version needs -Dversion=X.Y.Z").step);
    }
    const test_step = b.step("glowcap-package-test", "Prove release rollback and reject damaged packages, broken skills, and loader fallbacks");
    test_step.dependOn(&tests.step);
    check_step.dependOn(test_step);
    b.top_level_steps.get("infrastructure-check").?.step.dependOn(test_step);

    const sdk = staging.add(b, target, version, "sdk", manifest);
    for (companion_steps) |companion| sdk.step.dependOn(companion);
    const sdk_archive = archive(b, target, version, "glowcap-c", "sdk", "release");
    sdk_archive.run.step.dependOn(&sdk.step);
    const sdk_proof = commands.addRootedSystemCommand(b, .build_tool, &.{ "bash", "tools/check/c-sdk-pack-smoke.sh" });
    sdk_proof.addFileArg(sdk_archive.path);
    sdk_proof.addArgs(&.{ staging.join(b, manifest.static_archives), staging.join(b, manifest.dynamic_archives), staging.join(b, manifest.headers) });
    sdk_proof.step.dependOn(&sdk_archive.run.step);
    gate(b, target, optimize, b.step("c-sdk-pack", "Package and verify the C SDK (explicit Release mode and baseline CPU required)"), &sdk_proof.step);

    const product_archive = archive(b, target, version, "glowcap", "product", "glowcap-release");
    product_archive.run.step.dependOn(&b.top_level_steps.get("glowcap-install").?.step);
    // A finite sequence of release operations; every child command and
    // readiness wait owns its deadline rather than sharing one 30s timer.
    const proof = commands.addRootedSystemCommand(b, .child_bounded, &.{ "python3", "tools/check/glowcap_release.py" });
    proof.addFileArg(product_archive.path);
    proof.step.dependOn(&product_archive.run.step);
    proof.step.dependOn(test_step);
    gate(b, target, optimize, b.step("glowcap-pack", "Package and exercise the complete relocatable glowcap product (explicit Release mode and baseline CPU required)"), &proof.step);
}

fn portablePackages(b: *std.Build, version: std.SemanticVersion) void {
    const pack = commands.addRootedSystemCommand(b, .build_tool, &.{
        "sh",                       "-ec",
        transaction.wrap(b,
            \\python3 tools/wasm/package.py "$2" "$stage/tree"
            \\marker=SHA256SUMS
            \\
        ),
        "glowcap-portable-archive",
    });
    pack.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix, .sub_path = "portable-release" } }, .{ .make_absolute = true });
    pack.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix } }, .{ .make_absolute = true });
    pack.step.dependOn(&b.top_level_steps.get("wasm-host").?.step);
    pack.step.dependOn(&b.top_level_steps.get("wasm-archives").?.step);
    pack.has_side_effects = true;
    b.step("portable-pack", "Package prebuilt browser JavaScript, Wasm, examples, and Rust Wasm archives").dependOn(&pack.step);
    portableProofs(b, version, b.step("portable-package-test", "Package the browser archives, run the extracted browser example and link a Rust Wasm consumer through the library downloader"), &pack.step);
    portableProofs(b, version, b.step("portable-package-proof", "Run the extracted browser example and link a Rust Wasm consumer against the browser archives already in zig-out/portable-release"), null);
}

/// The browser archive proofs. With `pack` they follow a fresh package. With
/// none they read the archives the install prefix already holds, so a release
/// proves the bytes it stored.
fn portableProofs(b: *std.Build, version: std.SemanticVersion, step: *std.Build.Step, pack: ?*std.Build.Step) void {
    const proof = commands.addRootedSystemCommand(b, .{ .browser_proof = 90 }, &.{
        "deno", "run", "--allow-all", "bindings/ts/web/test/package_test.ts",
    });
    proof.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix, .sub_path = b.fmt("portable-release/glowcap-web-v{d}.{d}.{d}-browser.tar.gz", .{ version.major, version.minor, version.patch }) } }, .{ .make_absolute = true });
    proof.has_side_effects = true;
    const rust_proof = commands.addRootedSystemCommand(b, .child_bounded, &.{ "python3", "tools/check/wasm_libraries.py" });
    rust_proof.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix, .sub_path = "portable-release" } }, .{ .make_absolute = true });
    rust_proof.has_side_effects = true;
    if (pack) |pack_step| {
        proof.step.dependOn(pack_step);
        rust_proof.step.dependOn(pack_step);
    }
    step.dependOn(&proof.step);
    step.dependOn(&rust_proof.step);
}

fn productPreset(b: *std.Build, target: std.Build.ResolvedTarget) void {
    const step = b.step("glowcap-release", "Prepare the complete host product with ReleaseSafe and baseline CPU settings for installation or Linux deployment (needs cargo + deno + wasm-bindgen)");
    if (hostTargetFailure(b, target)) |reason| {
        step.dependOn(&b.addFail(reason).step);
        return;
    }
    // Build options apply to the whole graph. Invoke the shared product graph
    // in its fixed configuration, preserving the caller's target, prefix, and
    // cache root. The environment front owns the lease across both builds.
    const run = commands.addRootedSystemCommand(b, .build_tool, &.{
        b.graph.zig_exe, "build", "glowcap-install", "-Doptimize=safe", "-Dcpu=baseline", "--cache-dir",
    });
    run.addDirectoryArg2(std.Build.LazyPath.cache_root, .{ .make_absolute = true });
    run.addArg("--prefix");
    run.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix } }, .{ .make_absolute = true });
    run.addArg(b.fmt("-Dtarget={s}", .{target.query.zigTriple(b.allocator) catch @panic("OOM")}));
    run.has_side_effects = true;
    step.dependOn(&run.step);
}

fn hostTargetFailure(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (target.result.os.tag != b.graph.host.result.os.tag or target.result.cpu.arch != b.graph.host.result.cpu.arch or target.result.abi != b.graph.host.result.abi)
        return "host products must be built on their target OS and architecture; use the Linux/macOS release matrix, not a mixed Zig/Cargo cross-build";
    if (target.result.os.tag == .linux and target.result.os.version_range.linux.glibc.order(b.graph.host.result.os.version_range.linux.glibc) == .lt)
        return "Rust runtimes use the build host's libc; build on the chosen Linux baseline instead of labeling host artifacts with an older glibc target";
    return null;
}

fn gate(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, step: *std.Build.Step, proof: *std.Build.Step) void {
    if (optimize == .debug) {
        step.dependOn(&b.addFail("release packages refuse Debug; pass -Doptimize=safe").step);
    } else if (hostTargetFailure(b, target)) |reason| {
        step.dependOn(&b.addFail(reason).step);
    } else if (!target.query.cpu_model.eql(.baseline) or !target.query.cpu_features_add.isEmpty()) {
        step.dependOn(&b.addFail("release packages require -Dcpu=baseline without added CPU features").step);
    } else {
        step.dependOn(proof);
    }
}

const archive_script = transaction.begin ++
    \\source="$2"
    \\name="$3"
    \\marker=SHA256SUMS
    \\set --
    \\for directory in bin lib libexec include share; do
    \\  contents=$(find "$source/$directory" -type f -print -quit)
    \\  if [ -n "$contents" ]; then set -- "$@" "$directory"; fi
    \\done
    \\LC_ALL=C TAR_OPTIONS= COPYFILE_DISABLE=1 tar -czf "$stage/tree/$name" -C "$source" "$@" README.md PROVENANCE.md LICENSE-APACHE LICENSE-THIRD-PARTY
    \\(cd "$stage/tree"; if command -v sha256sum >/dev/null 2>&1; then sha256sum "$name"; else shasum -a 256 "$name"; fi) > "$stage/tree/SHA256SUMS"
    \\
++ transaction.commit ++
    \\echo "c-sdk-pack: $output/$name"
;

fn archive(b: *std.Build, target: std.Build.ResolvedTarget, version: std.SemanticVersion, name: []const u8, source: []const u8, output: []const u8) struct { run: *std.Build.Step.Run, path: std.Build.LazyPath } {
    const filename = b.fmt("{s}-v{d}.{d}.{d}-{s}-{s}.tar.gz", .{ name, version.major, version.minor, version.patch, @tagName(target.result.cpu.arch), @tagName(target.result.os.tag) });
    const run = commands.addInstalledSystemRun(b, .build_tool, &.{ "sh", "-ec", archive_script, "glowcap-archive" });
    run.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix, .sub_path = output } }, .{ .make_absolute = true });
    run.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix, .sub_path = source } }, .{ .make_absolute = true });
    run.addArg(filename);
    return .{ .run = run, .path = .{ .relative = .{ .base = .install_prefix, .sub_path = b.fmt("{s}/{s}", .{ output, filename }) } } };
}
