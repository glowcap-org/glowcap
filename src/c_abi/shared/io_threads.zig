//! The one constructor for a C ABI handle's `std.Io.Threaded`.
//!
//! `Threaded.init` installs no-op SIGIO and SIGPIPE handlers for the whole
//! process, because cancelling a blocked system call means sending SIGIO to
//! its thread. It saves the dispositions it replaced, and `deinit` puts them
//! back. That is sound for one instance and unsound for two: an instance
//! created second saves the first one's handler, so releasing the first puts
//! the process default back under the second. The default SIGIO action ends
//! the process, so the next cancellation the survivor sends would kill its
//! own embedder.
//!
//! No count can order the instances, because each archive carries its own
//! copy of this module. So no instance restores: the handlers stay for the
//! life of the process, every instance installs the same ones, and an
//! instance can be released in any order. This is the one process-wide effect
//! a thread-owning archive has, and `docs/c-sdk.md` states it for embedders.
//!
//! The handler is code in this archive, so a shared archive that starts a
//! backend must stay mapped. `archive_pin.zig` does that for an archive that
//! links libc, and `init` refuses to compile in one that does not.

const std = @import("std");
const builtin = @import("builtin");

/// Start one backend whose release leaves the process signal handlers alone.
pub fn init(gpa: std.mem.Allocator) std.Io.Threaded {
    comptime {
        const unloadable = builtin.output_mode == .Lib and builtin.link_mode == .dynamic;
        if (unloadable and !builtin.link_libc) @compileError(
            "a shared archive that owns std.Io.Threaded leaves signal handlers in its own code; link libc so archive_pin.zig keeps it mapped",
        );
    }
    var threaded: std.Io.Threaded = .init(gpa, .{});
    threaded.have_signal_handler = false;
    return threaded;
}
