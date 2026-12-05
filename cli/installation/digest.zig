//! The SHA-256 of a product file, behind three functions that pass only bytes. The build
//! compiles this object in ReleaseSafe whatever the CLI's mode, because `std.crypto` inside a
//! Debug CLI hashes a product at a tenth of that rate.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_state = @import("digest_state.zig");
const Storage = digest_state.Storage;

comptime {
    if (@sizeOf(Sha256) > @sizeOf(Storage) or @alignOf(Sha256) > @alignOf(Storage))
        @compileError("std's Sha256 no longer fits digest_state.zig Storage: widen Storage there");
}

comptime {
    for (.{ "begin", "update", "end" }) |name| {
        const symbol = "glowcap_install_digest_" ++ name;
        if (@TypeOf(@field(@This(), symbol)) != @TypeOf(@field(digest_state, symbol)))
            @compileError(symbol ++ " must have the type digest_state.zig declares, which owns the signature");
    }
}

fn hasher(storage: *Storage) *Sha256 {
    return @ptrCast(storage);
}

export fn glowcap_install_digest_begin(storage: *Storage) void {
    hasher(storage).* = Sha256.init(.{});
}

export fn glowcap_install_digest_update(storage: *Storage, bytes: [*]const u8, len: usize) void {
    hasher(storage).update(bytes[0..len]);
}

export fn glowcap_install_digest_end(storage: *Storage, out: *[32]u8) void {
    hasher(storage).final(out);
}
