//! Storage for one installation digest in progress. `digest.zig` alone reads
//! and writes what it holds.

pub const Storage = extern struct {
    bytes: [128]u8 align(16),
};
