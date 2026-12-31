//! 09: A log that keeps a window in a full store.
//!
//! A log grows until its store is full. This chapter keeps one that goes on
//! taking lines after that, by holding a window: each new line replaces the
//! oldest one in the same commit.
//!
//! The log is one rooted record that links its lines, and each line is a
//! record of its own. The chapter appends lines until the store refuses one.
//! A refused write changes nothing. From there each append writes a line,
//! deletes the oldest one, and writes the log again with the new set of
//! links. That commit leaves the store no more to hold, so the full store
//! takes it, and the chapter makes a thousand of them.
//!
//! Run: `zig build examples` (it also runs under `zig build check`).

const std = @import("std");
const glowcap = @import("glowcap");
const Sqlite = @import("glowcap_loam_sqlite").Sqlite;
const core = glowcap.loam.core;
const hosting = glowcap.loam.hosting;
const driver = glowcap.driver.core;

const store_bytes = 2 * 1024 * 1024;
const line_schema = 1;
const log_schema = 2;
const line_bytes = 32 * 1024;
/// More lines than the store has room for, so the store is what stops the
/// log from growing.
const max_lines = 128;
const slides = 1000;

const schemas = [_]core.Schema{
    .{ .id = line_schema, .version = 1, .max_payload = line_bytes, .max_edges = 0 },
    .{ .id = log_schema, .version = 1, .max_payload = 0, .max_edges = max_lines },
};
const limits: core.Store.Limits = .{
    .records = .{ .max_record_bytes = line_bytes + 256, .max_edges = max_lines },
    .cache_slots = 2,
    .max_leases = 2,
    .resident_bytes = 2 * (line_bytes + 256),
    // The new line, the line it replaces, and the log.
    .max_changes = 3,
    .staging_bytes = 2 * (line_bytes + 256),
};
const store_id: core.StoreId = @fromBackingInt(9);

/// The lines the log links, oldest first, and the revision each was written
/// at. A deletion names the revision it expects, as a rewrite does.
const Log = struct {
    /// Null until the first append writes the log.
    written: ?struct { id: core.ObjectId, revision: u64 } = null,
    lines: [max_lines]core.Edge = undefined,
    written_at: [max_lines]u64 = undefined,
    count: usize = 0,
};

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len != 2) return error.UsageStoreDirectory;
    const path: [:0]const u8 = std.mem.span(args[1]);
    try std.Io.Dir.cwd().createDirPath(init.io, path);

    var durable_seed: [32]u8 = undefined;
    try init.io.randomSecure(&durable_seed);
    var session_root: [32]u8 = undefined;
    try init.io.randomSecure(&session_root);
    var host = try driver.Host.init(init.gpa, durable_seed, session_root, driver.Host.Options.init(glowcap.driver.checked_threads, 4096));
    defer host.deinit();
    var db = try Sqlite.open(path, .{ .opening = .{ .id = store_id, .mode = .create }, .capacity_bytes = store_bytes });
    defer db.close() catch |err| std.log.err("closing SQLite: {s}", .{@errorName(err)});
    var store = try core.Store.init(init.gpa, db.metadata, &schemas, limits);
    defer store.deinit() catch |err| std.log.err("closing the store: {s}", .{@errorName(err)});
    const attachment = try hosting.Attachment.create(init.gpa, &host, &store, &.{}, .{});
    defer attachment.destroy() catch |err| std.log.err("closing the attachment: {s}", .{@errorName(err)});
    var slot: [1]hosting.Worker.Slot = undefined;
    var worker: hosting.Worker = .init(&slot, db.readerCapacity());

    var log: Log = .{};

    // Append until the store refuses a line.
    while (try append(&log, .grow, &store, attachment, &worker, &db)) {}
    const full = store.size orelse return error.StoreNeverMeasured;
    std.debug.print("09: {d} lines fit, then an append was refused with the store at {d} of {d} KiB\n", .{ log.count, full.used >> 10, full.limits.limit >> 10 });

    // The store is still full. Each append now replaces the oldest line.
    for (0..slides) |_| {
        if (!try append(&log, .slide, &store, attachment, &worker, &db)) return error.FullStoreRefusedTheWindow;
    }
    const after = store.size orelse return error.StoreNeverMeasured;
    std.debug.print("09: the full store took {d} more lines in a window of {d}, and holds {d} KiB\n", .{ slides, log.count, after.used >> 10 });
}

/// Write one line and the log that links it, and when sliding delete the
/// oldest line in the same commit. Returns false when the store refused the
/// commit for room, which changes nothing.
fn append(log: *Log, how: enum { grow, slide }, store: *core.Store, attachment: *hosting.Attachment, worker: *hosting.Worker, db: *Sqlite) !bool {
    const refused = store.refused_for_room;
    var next = log.*;
    try store.begin();
    if (how == .slide) {
        try store.remove(next.lines[0].target, next.written_at[0]);
        next.count -= 1;
        @memmove(next.lines[0..next.count], next.lines[1 .. next.count + 1]);
        @memmove(next.written_at[0..next.count], next.written_at[1 .. next.count + 1]);
    }
    const line = try store.allocateId();
    const text: [line_bytes]u8 = @splat('l');
    try store.putCopying(.{ .id = line, .revision = 1, .schema = line_schema, .payload = &text }, null);
    next.lines[next.count] = .{ .target = line };
    next.count += 1;
    const id = if (next.written) |written| written.id else try store.allocateId();
    try store.putCopying(.{ .id = id, .revision = 1, .schema = log_schema, .rooted = true, .payload = "", .edges = next.lines[0..next.count] }, if (next.written) |written| written.revision else null);
    _ = try attachment.submit();
    try worker.drive(attachment, db);
    if (store.refused_for_room != refused) return false;
    next.written = .{ .id = id, .revision = store.metadata.revision };
    next.written_at[next.count - 1] = store.metadata.revision;
    log.* = next;
    return true;
}
