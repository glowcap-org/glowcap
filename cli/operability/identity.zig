//! Host identity seed files for the glowcap CLI.
const std = @import("std");
const glowcap = @import("glowcap");
const log = @import("log.zig");
const path_io = @import("path_io.zig");

const crypto = glowcap.foundation.crypto;
const Io = std.Io;

pub const seed_bytes = 32;

/// Write a new seed at `path`, owner-only and whole: it lands complete or not
/// at all, and an existing seed is refused with `error.PathAlreadyExists`.
pub fn mint(io: Io, path: []const u8) !crypto.SecretKey {
    var seed: [seed_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    io.randomSecure(&seed) catch return error.EntropyFailed;
    try path_io.ensureParentDir(io, path, path_io.private_dir);
    try path_io.writePrivateFile(io, Io.Dir.cwd(), path, &seed, false);
    return crypto.SecretKey.fromSeed(seed);
}

pub fn load(io: Io, path: []const u8) !crypto.SecretKey {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return error.IdentityMissing,
        else => return e,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    try keepPrivate(io, file, stat, path);
    var seed: [seed_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    const got = if (stat.size == seed_bytes) try file.readPositionalAll(io, &seed, 0) else 0;
    if (got != seed_bytes) return error.IdentityCorrupt;
    return crypto.SecretKey.fromSeed(seed);
}

/// Restrict a seed that group or others can read or write to its owner,
/// saying so once. A seed that cannot be restricted is refused.
fn keepPrivate(io: Io, file: Io.File, stat: Io.File.Stat, path: []const u8) !void {
    if (stat.permissions.toMode() & 0o077 == 0) return;
    file.setPermissions(io, path_io.private_file) catch return error.IdentityExposed;
    log.info(io, "identity file {s} was readable or writable by others, so it is now restricted to its owner", .{path});
}

pub fn loadOrMint(io: Io, path: []const u8) !crypto.SecretKey {
    return load(io, path) catch |e| switch (e) {
        error.IdentityMissing => {
            log.info(io, "minting new identity at {s}", .{path});
            return mint(io, path);
        },
        else => e,
    };
}

/// Say what a refused load or mint means and the one thing that clears it.
/// The state owner (`Ctx`) is the only caller, so each refusal is said once.
pub fn describeFailure(buf: []u8, err: anyerror, path: []const u8) []const u8 {
    return switch (err) {
        error.IdentityMissing => log.renderBounded(buf, "no identity at {s}. Run `glowcap init` to make one", .{path}),
        // A partial seed cannot be repaired, so a new identity is the remedy.
        error.IdentityCorrupt => log.renderBounded(buf, "identity file {s} is not a {d}-byte seed. Remove it and run `glowcap init` to make a new identity", .{ path, seed_bytes }),
        error.IdentityExposed => log.renderBounded(buf, "identity file {s} is readable or writable by others and could not be restricted to you. Give it mode 0600 with `chmod 600 {s}`, or mount it that way", .{ path, path }),
        error.PathAlreadyExists => log.renderBounded(buf, "identity already exists at {s}. Use it, or set GLOWCAP_STATE to another directory for a new one", .{path}),
        error.EntropyFailed => log.renderBounded(buf, "the system gave no random bytes for a new identity at {s}. Try again", .{path}),
        // Usually a state directory nobody can write. Saying so keeps the
        // reader from looking at the network for a permissions problem.
        else => log.renderBounded(buf, "cannot load or create the identity at {s}: {s}. Make its directory writable by you, or set GLOWCAP_STATE to a directory you own", .{ path, @errorName(err) }),
    };
}
