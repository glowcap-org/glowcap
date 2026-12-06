//! The `source-check` executable: runs the source contract checks over the
//! repository root and exits nonzero on a violation. The build passes the root
//! file of every test compilation it registers as a `--test-root`.

const std = @import("std");
const source_check = @import("source_check.zig");

const usage = "usage: source-check-tool <repo-root> --test-root <path>...\n";

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len < 2) {
        std.debug.print(usage, .{});
        std.process.exit(2);
    }

    const io = init.io;
    const gpa = init.arena.allocator();
    var test_roots: std.ArrayList([]const u8) = .empty;
    var next: usize = 2;
    while (next < args.len) : (next += 2) {
        if (!std.mem.eql(u8, std.mem.span(args[next]), "--test-root") or next + 1 == args.len) {
            std.debug.print(usage, .{});
            std.process.exit(2);
        }
        try test_roots.append(gpa, std.mem.span(args[next + 1]));
    }
    if (test_roots.items.len == 0) {
        std.debug.print("source-check: no --test-root given. The build supplies them, so run `zig build source-check`.\n", .{});
        std.process.exit(2);
    }

    const root_path = std.mem.span(args[1]);
    var root = std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| {
        std.debug.print("source-check: cannot open repository root `{s}`: {s}\n", .{ root_path, @errorName(err) });
        std.process.exit(2);
    };
    defer root.close(io);

    const count = try source_check.check(io, gpa, root, test_roots.items);
    if (count != 0) {
        std.debug.print("source-check found {d} source contract violation(s)\n", .{count});
        std.process.exit(1);
    }
}
