//! Storage for one installation digest in progress. `digest.zig` alone reads
//! and writes what it holds.

pub const Storage = extern struct {
    bytes: [128]u8 align(16),
};

/// The object `digest.zig` owns the hash state, and only `Storage` bytes and file bytes cross to it.
pub extern fn glowcap_install_digest_begin(storage: *Storage) void;
pub extern fn glowcap_install_digest_update(storage: *Storage, bytes: [*]const u8, len: usize) void;
pub extern fn glowcap_install_digest_end(storage: *Storage, out: *[32]u8) void;
