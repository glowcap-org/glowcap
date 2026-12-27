//! Keep a shared archive mapped for the rest of its process.
//!
//! `std.Io.Threaded` detaches its worker threads, and its `deinit` returns when
//! their wait group finishes: a worker's final wake runs after that, in the
//! archive's code. An embedder that unloads the archive when its last handle is
//! released (Deno closes every FFI library at teardown) unmaps the code a
//! worker is still leaving. Its signal handlers also outlive the handle.
//!
//! Keep a loader reference to the existing mapping. ELF shared libraries
//! pin at load time, checked by tools/check/archive_resident.py. On macOS
//! Apple's linker builds the dylib from the same static archive that a C
//! executable uses. Only the final image can tell us which one we are in,
//! so check it before starting the first backend.

const std = @import("std");
const builtin = @import("builtin");

const library = builtin.output_mode == .Lib;
const shared = library and builtin.link_mode == .dynamic;
const mac_archive = library and builtin.target.os.tag == .macos and !shared;
const emits_entry = shared and builtin.link_libc and (builtin.target.ofmt == .elf or builtin.target.ofmt == .macho);

comptime {
    if (emits_entry) @export(&entry, .{
        .name = "glowcap_archive_pin_entry",
        .visibility = .hidden,
    });
}

// The native x86 backend supports declaration sections, not ExportOptions.section.
const entry: *const fn () callconv(.c) void linksection(switch (builtin.target.ofmt) {
    .elf => ".init_array",
    .macho => "__DATA,__mod_init_func",
    else => unreachable,
}) = &pinResident;

/// `Dl_info`, shared by glibc, musl, and macOS.
const DlInfo = extern struct {
    fname: ?[*:0]const u8,
    fbase: ?*anyopaque,
    sname: ?[*:0]const u8,
    saddr: ?*anyopaque,
};

extern "c" fn dladdr(addr: ?*const anyopaque, info: *DlInfo) c_int;

var pinned = std.atomic.Value(bool).init(false);

/// Detached workers and process signal handlers can outlive the last handle.
pub fn requireResident() error{ArchiveNotResident}!void {
    if (!shared and !mac_archive) return;
    if (!builtin.link_libc or (!emits_entry and !mac_archive))
        @compileError("a shared I/O backend needs libc and an ELF or Mach-O archive pin");
    if (pinned.load(.acquire)) return;
    if (mac_archive) {
        pinResident();
        if (pinned.load(.acquire)) return;
    }
    return error.ArchiveNotResident;
}

fn pinResident() callconv(.c) void {
    var info: DlInfo = undefined;
    if (dladdr(@ptrCast(&pinResident), &info) == 0) return;
    if (mac_archive) {
        const header: *const std.macho.mach_header_64 = @ptrCast(@alignCast(info.fbase orelse return));
        if (header.filetype == std.macho.MH_EXECUTE) {
            pinned.store(true, .release);
            return;
        }
    }
    const path = info.fname orelse return;
    const handle = std.c.dlopen(path, .{ .LAZY = true, .NOLOAD = true, .NODELETE = true }) orelse return;
    // Concurrent first callers keep exactly one reference between them.
    if (pinned.swap(true, .acq_rel)) _ = std.c.dlclose(handle);
}
