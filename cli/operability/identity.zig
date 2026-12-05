//! Host identity seed files for the glowcap CLI.
const std = @import("std");
const glowcap = @import("glowcap");
const exit_codes = @import("../exit_codes.zig");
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
        error.FileNotFound => {
            log.err(io, "identity file not found: {s} (run `glowcap init`)", .{path});
            return error.IdentityMissing;
        },
        else => return e,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    try keepPrivate(io, file, stat, path);
    var seed: [seed_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    const got = if (stat.size == seed_bytes) try file.readPositionalAll(io, &seed, 0) else 0;
    if (got != seed_bytes) {
        // A partial seed cannot be repaired, so a new identity is the remedy.
        log.err(io, "identity file {s} is {d} bytes, not {d}. Remove it and run `glowcap init` to make a new identity", .{ path, stat.size, seed_bytes });
        return error.IdentityCorrupt;
    }
    return crypto.SecretKey.fromSeed(seed);
}

/// Restrict a seed that group or others can read or write to its owner,
/// saying so once. A seed that cannot be restricted is refused.
fn keepPrivate(io: Io, file: Io.File, stat: Io.File.Stat, path: []const u8) !void {
    if (stat.permissions.toMode() & 0o077 == 0) return;
    file.setPermissions(io, path_io.private_file) catch |err| {
        log.err(io, "identity file {s} is readable or writable by others and could not be restricted ({s}). Run `chmod 600 {s}`", .{ path, @errorName(err), path });
        return error.IdentityExposed;
    };
    log.info(io, "identity file {s} was readable or writable by others; restricted it to its owner", .{path});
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

pub fn mapLoadError(err: anyerror) u8 {
    return switch (err) {
        error.IdentityMissing, error.IdentityCorrupt, error.IdentityExposed, error.EntropyFailed => exit_codes.identity,
        else => exit_codes.internal,
    };
}

/// Refuse a failed load-or-mint, saying which file and why.
///
/// The missing and corrupt cases have already printed something useful by the
/// time they get here. Everything else is a filesystem refusal, usually a state
/// directory nobody can write. A bare code with no message, or the dial mapper's
/// report of it as a *dial* failure, would send the reader looking at the
/// network for a permissions problem.
pub fn refuseSecret(io: Io, err: anyerror, path: []const u8) u8 {
    switch (err) {
        error.IdentityMissing, error.IdentityCorrupt, error.IdentityExposed, error.EntropyFailed => {},
        else => log.err(io, "cannot load or create the identity at {s}: {s}", .{ path, @errorName(err) }),
    }
    return mapLoadError(err);
}
