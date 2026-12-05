//! The installation digest object, shared by every module that compiles
//! `cli/installation/manifest.zig`.

const std = @import("std");

/// Link the SHA-256 update step into `consumer`, built ReleaseSafe whatever the
/// consumer's own mode. A module's mode does not reach `std`, so only an object
/// of its own compiles `std.crypto` optimized. It reads untrusted product bytes,
/// so keeping the safety checks costs nothing against Debug.
pub fn addTo(b: *std.Build, consumer: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    consumer.addObject(b.addObject(.{ .name = "install-digest", .root_module = b.createModule(.{
        .root_source_file = b.path("cli/installation/digest.zig"),
        .target = target,
        .optimize = .safe,
    }) }));
}
