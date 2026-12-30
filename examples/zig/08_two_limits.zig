//! 08: One memory number and one store size.
//!
//! A program that runs in a small container gives glowcap two numbers: how
//! much memory its Host may hold, and how large its store may grow. This
//! chapter sets both and writes nothing else about pressure.
//!
//! The Host's number is a share of what the machine or its container allows,
//! turned into bytes once. The store's number is its size on disk. The
//! chapter then writes drafts nothing refers to until the store refuses one.
//! A refused write changes nothing and names its cause, and the store starts
//! collecting on its own: the storage worker this program already drives
//! runs the steps. When the drafts are gone the same write succeeds.
//!
//! Run: `zig build examples` (it also runs under `zig build check`).

const std = @import("std");
const glowcap = @import("glowcap");
const Sqlite = @import("glowcap_loam_sqlite").Sqlite;
const core = glowcap.loam.core;
const hosting = glowcap.loam.hosting;
const driver = glowcap.driver.core;

/// The two numbers. A quarter of the machine for the Host, and a store of
/// two megabytes so the chapter fills it in a moment.
const memory_share_percent = 25;
const store_bytes = 2 * 1024 * 1024;

const draft_schema = 1;
const draft_bytes = 4096;
const schemas = [_]core.Schema{.{ .id = draft_schema, .version = 1, .max_payload = draft_bytes, .max_edges = 0 }};
const limits: core.Store.Limits = .{
    .records = .{ .max_record_bytes = draft_bytes + 256, .max_edges = 1 },
    .cache_slots = 2,
    .max_leases = 2,
    .resident_bytes = 2 * (draft_bytes + 256),
    .max_changes = 4,
    .staging_bytes = 2 * (draft_bytes + 256),
};
const store_id: core.StoreId = @fromBackingInt(8);

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len != 2) return error.UsageStoreDirectory;
    const path: [:0]const u8 = std.mem.span(args[1]);
    try std.Io.Dir.cwd().createDirPath(init.io, path);

    // The first number. The Host counts what it allocates under it, from a
    // heap of its own that returns what the Host frees.
    const heap: *glowcap.foundation.pressure.Heap = try .create(init.gpa, .one_thread);
    defer heap.destroy();
    var memory = glowcap.foundation.pressure.Allocator.counting(heap.allocator());
    var durable_seed: [32]u8 = undefined;
    try init.io.randomSecure(&durable_seed);
    var session_root: [32]u8 = undefined;
    try init.io.randomSecure(&session_root);
    var host = try driver.Host.initLimited(&memory, durable_seed, session_root, driver.Host.Options.init(glowcap.driver.checked_threads, 4096));
    defer host.deinit();
    const memory_bytes = glowcap.driver.machineMemoryShare(memory_share_percent) orelse return error.MachineMemoryUnknown;
    try host.setMemoryLimit(memory_bytes);
    std.debug.print("08: the Host may hold {d} MiB, refusing new work: {}\n", .{ memory_bytes >> 20, host.memoryStanding().refusing });

    // The second number. The engine holds the store to it.
    var db = try Sqlite.open(path, .{ .opening = .{ .id = store_id, .mode = .create }, .capacity_bytes = store_bytes });
    defer db.close() catch |err| std.log.err("closing SQLite: {s}", .{@errorName(err)});
    var store = try core.Store.init(init.gpa, db.metadata, &schemas, limits);
    defer store.deinit() catch |err| std.log.err("closing the store: {s}", .{@errorName(err)});
    const attachment = try hosting.Attachment.create(init.gpa, &host, &store, &.{}, .{});
    defer attachment.destroy() catch |err| std.log.err("closing the attachment: {s}", .{@errorName(err)});
    var slot: [1]hosting.Worker.Slot = undefined;
    var worker: hosting.Worker = .init(&slot, db.readerCapacity());

    // Write drafts until the store refuses one.
    var written: usize = 0;
    while (try writeDraft(&store, attachment, &worker, &db)) written += 1;
    const full = store.size orelse return error.StoreNeverMeasured;
    std.debug.print("08: {d} drafts fit, then a write was refused with the store at {d} of {d} KiB\n", .{ written, full.used >> 10, full.limits.limit >> 10 });

    // The refusal started a collection. Driving the worker finishes it.
    for (0..4096) |_| {
        if (!attachment.hasPendingWork()) break;
        try attachment.advance();
        try worker.drive(attachment, &db);
    } else return error.CollectionDidNotFinish;

    if (!try writeDraft(&store, attachment, &worker, &db)) return error.StoreStillFull;
    const after = store.size orelse return error.StoreNeverMeasured;
    std.debug.print("08: the store collected on its own and took the write, now at {d} KiB with {d} refused\n", .{ after.used >> 10, store.refused_for_room });
}

/// Stage one draft and commit it through the attachment's worker. Returns
/// false when the store refused it for room, which changes nothing.
fn writeDraft(store: *core.Store, attachment: *hosting.Attachment, worker: *hosting.Worker, db: *Sqlite) !bool {
    const refused = store.refused_for_room;
    try store.begin();
    const text: [draft_bytes]u8 = @splat('d');
    try store.putCopying(.{ .id = try store.allocateId(), .revision = 1, .schema = draft_schema, .payload = &text }, null);
    _ = try attachment.submit();
    try worker.drive(attachment, db);
    return store.refused_for_room == refused;
}
