//! The SHA-256 of a product file, behind three functions that pass only bytes. The build
//! compiles this object in ReleaseSafe whatever the CLI's mode, because `std.crypto` inside a
//! Debug CLI hashes a product at a tenth of that rate.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Storage = @import("digest_state.zig").Storage;

comptime {
    if (@sizeOf(Sha256) > @sizeOf(Storage) or @alignOf(Sha256) > @alignOf(Storage))
        @compileError("std's Sha256 no longer fits digest_state.zig Storage: widen Storage there");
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

export fn glowcap_install_digest_end(storage: *Storage, out: *[Sha256.digest_length]u8) void {
    hasher(storage).final(out);
}
