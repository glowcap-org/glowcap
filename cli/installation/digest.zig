//! The SHA-256 update step behind `manifest.digestFile`. The build compiles
//! this object in ReleaseSafe whatever the CLI's mode, because `std.crypto`
//! inside a Debug CLI hashes a product at a tenth of that rate.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

export fn glowcap_install_digest_update(state: *Sha256, bytes: [*]const u8, len: usize) void {
    state.update(bytes[0..len]);
}
