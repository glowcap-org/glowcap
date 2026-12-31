//! Attaching content through a C-created context. A refused attach keeps
//! nothing, whether the allocator failed or the registration declared more
//! methods than the C boundary copies, and the context's allocator ends
//! balanced once everything is released. A restore through an attachment
//! names a full resident cache as its refusal. An attachment verb from a
//! thread other than the Host's is refused.
const std = @import("std");
const c = @import("c_abi_loam");
const shared = @import("c_abi_shared");
const h = @import("c_abi_host");
const root = @import("c_abi");
const core = @import("loam_core");
const CountingHost = @import("support_c_abi_counting_alloc").CountingHost;
const callbacks = @import("loam_callbacks.zig");

/// A store on a counted context, and a host to attach content to. Opened in
/// place, because the counter's address is the allocator the context holds.
const Fixture = struct {
    counter: CountingHost = .{},
    context: ?*root.GlowcapContext = null,
    store: ?*c.GlowcapLoamStore = null,
    host: ?*h.GlowcapHost = null,
    cache_slots: @FieldType(c.GlowcapLoamLimits, "cache_slots") = 64,
    /// What the store alone holds, before any attach.
    store_bytes: usize = 0,

    fn open(self: *Fixture) !void {
        const spec = self.counter.spec();
        try std.testing.expectEqual(shared.GLOWCAP_OK, root.glowcap_context_new_with_allocator(&spec, &self.context));
        const metadata = (core.Metadata{ .store = @fromBackingInt(3), .incarnation = 1 }).encode();
        const limits: c.GlowcapLoamLimits = .{ .resident_bytes = 4 * 1024 * 1024, .staging_bytes = 4 * 1024 * 1024, .cache_slots = self.cache_slots, .max_leases = 128, .max_changes = 64, .max_references = 128, .max_operations = 32 };
        const schemas = [_]c.GlowcapLoamSchema{.{ .id = 7, .version = 1, .max_payload = 256, .max_edges = 8 }};
        try std.testing.expectEqual(shared.GLOWCAP_OK, c.glowcap_loam_store_new_in(self.context, &metadata, metadata.len, &schemas, schemas.len, &limits, &self.store));
        self.store_bytes = self.counter.live_bytes;
        const seed: [64]u8 = @splat(8);
        try std.testing.expectEqual(shared.GLOWCAP_OK, h.glowcap_host_new(&seed, seed.len, 4096, 1, shared.GLOWCAP_CODEC_SYRUP, shared.GLOWCAP_CAPTP_V1_0, shared.GLOWCAP_FEATURE_FULL, 0, 1, &self.host));
    }

    /// Nothing may be attached any more. The store goes, then the context,
    /// which must have given back every byte, and the host last.
    fn close(self: *Fixture) void {
        std.debug.assert(c.glowcap_loam_store_release(self.store) == shared.GLOWCAP_OK);
        root.glowcap_context_release(self.context);
        std.debug.assert(self.counter.balanced());
        std.debug.assert(h.glowcap_host_release(self.host) == shared.GLOWCAP_OK);
    }

    fn attach(self: *Fixture, methods: []const c.GlowcapLoamMethod, attachment: *?*c.GlowcapLoamAttachment) i32 {
        const contents = [_]c.GlowcapLoamContent{.{ .schema = 7, .version = 1, .context = null, .methods = methods.ptr, .method_count = methods.len, .requirement = callbacks.requirements, .invoke = callbacks.invoke }};
        return c.glowcap_loam_attach(self.store, self.host, &contents, contents.len, callbacks.entropy, null, attachment);
    }
};

const one_method = [_]c.GlowcapLoamMethod{.{ .verb = "get", .verb_len = 3, .retry = 0 }};

test "Loam attach on a C context keeps nothing when allocation fails, and the store outlives its attachment" {
    var f: Fixture = .{};
    try f.open();
    defer f.close();
    var attachment: ?*c.GlowcapLoamAttachment = null;
    f.counter.allocations_before_failure = 2;
    try std.testing.expectEqual(shared.GLOWCAP_ERR_INTERNAL, f.attach(&one_method, &attachment));
    try std.testing.expect(attachment == null);
    try std.testing.expectEqual(f.store_bytes, f.counter.live_bytes);
    f.counter.allocations_before_failure = null;
    try std.testing.expectEqual(shared.GLOWCAP_OK, f.attach(&one_method, &attachment));
    try std.testing.expect(f.counter.live_bytes > f.store_bytes);
    // The store refuses to go while something is attached to it.
    try std.testing.expectEqual(shared.GLOWCAP_ERR_WOULD_BLOCK, c.glowcap_loam_store_release(f.store));
    try std.testing.expectEqual(shared.GLOWCAP_OK, c.glowcap_loam_attachment_release(attachment));
    try std.testing.expectEqual(f.store_bytes, f.counter.live_bytes);
}

/// One attachment verb run on a thread that does not own the Host.
const Foreign = struct {
    attachment: ?*c.GlowcapLoamAttachment,
    verb: enum { pending, advance },
    code: i32 = 0,
    named: bool = false,

    fn run(self: *Foreign) void {
        var out: u32 = 0;
        self.code = switch (self.verb) {
            .pending => c.glowcap_loam_has_pending_work(self.attachment, &out),
            .advance => c.glowcap_loam_advance(self.attachment, &out),
        };
        var text: [96]u8 = undefined;
        const len = c.glowcap_loam_last_error(&text, text.len);
        self.named = std.mem.find(u8, text[0..@min(len, text.len)], "WrongThread") != null;
    }
};

test "a wrong thread or reentrant advance cannot spend the Loam capacity signal" {
    var f: Fixture = .{};
    try f.open();
    defer f.close();
    var attachment: ?*c.GlowcapLoamAttachment = null;
    try std.testing.expectEqual(shared.GLOWCAP_OK, f.attach(&one_method, &attachment));
    defer std.debug.assert(c.glowcap_loam_attachment_release(attachment) == shared.GLOWCAP_OK);
    var pending: u32 = 0;
    try std.testing.expectEqual(shared.GLOWCAP_OK, c.glowcap_loam_has_pending_work(attachment, &pending));

    const store = &(try c.embedding.store(f.store)).value;
    try std.testing.expectEqual(shared.GLOWCAP_OK, c.glowcap_loam_store_report_size(f.store, 0, 1 << 20, 0));
    for ([_]@FieldType(Foreign, "verb"){ .pending, .advance }) |verb| {
        var foreign: Foreign = .{ .attachment = attachment, .verb = verb };
        const thread = try std.Thread.spawn(.{}, Foreign.run, .{&foreign});
        thread.join();
        try std.testing.expectEqual(shared.GLOWCAP_ERR_INVALID_ARGUMENT, foreign.code);
        try std.testing.expect(foreign.named);
    }
    const owner = try c.embedding.attachment(attachment);
    const hold = owner.host_borrow.core().callback_latch.hold();
    const reentered = c.glowcap_loam_advance(attachment, &pending);
    hold.release();
    try std.testing.expectEqual(shared.GLOWCAP_ERR_INVALID_ARGUMENT, reentered);
    // Neither the storage caller nor a refused turn changes the schedule.
    try std.testing.expect(!store.facts().capacity_changed);
    try std.testing.expectEqual(shared.GLOWCAP_OK, c.glowcap_loam_has_pending_work(attachment, &pending));
    try std.testing.expect(store.facts().capacity_changed);
}

test "Loam attach refuses a registration with more methods than the C boundary copies" {
    var f: Fixture = .{};
    try f.open();
    defer f.close();
    // One past the bound: the registration is refused whole, by name, and nothing of it is kept.
    var methods: [c.prose_limits.max_content_methods + 1]c.GlowcapLoamMethod = undefined;
    for (&methods) |*method| method.* = one_method[0];
    var attachment: ?*c.GlowcapLoamAttachment = null;
    try std.testing.expectEqual(shared.GLOWCAP_ERR_INVALID_ARGUMENT, f.attach(&methods, &attachment));
    try std.testing.expect(attachment == null);
    var said: [64]u8 = undefined;
    try std.testing.expectEqualStrings("loam: TooManyMethods", said[0..shared.lastErrorRead(&said, said.len)]);
    try std.testing.expectEqual(f.store_bytes, f.counter.live_bytes);
}

/// Rows a restore plan reads: the store's metadata, and a stand-in record
/// the plan never decodes because residency refuses first.
const PlanRows = struct {
    metadata: [core.Metadata.encoded_size]u8,
    fn get(context: ?*anyopaque, op: u32, key: ?[*]const u8, len: usize, _: ?*const c.GlowcapLoamBytes, out: ?*c.GlowcapLoamBytes) callconv(.c) i32 {
        const self: *PlanRows = @ptrCast(@alignCast(context.?));
        if (op != 0) return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
        const row: []const u8 = if (std.mem.eql(u8, key.?[0..len], core.metadata_key)) &self.metadata else "record";
        out.?.* = .{ .data = row.ptr, .len = row.len, .present = 1 };
        return shared.GLOWCAP_OK;
    }
};

test "Loam restore plan names a full resident cache while a read in flight holds the only slot" {
    var f: Fixture = .{ .cache_slots = 1 };
    try f.open();
    defer f.close();
    var attachment: ?*c.GlowcapLoamAttachment = null;
    try std.testing.expectEqual(shared.GLOWCAP_OK, f.attach(&one_method, &attachment));
    defer std.testing.expectEqual(shared.GLOWCAP_OK, c.glowcap_loam_attachment_release(attachment)) catch unreachable;
    const store = &(try c.embedding.store(f.store)).value;
    const meta = store.metadata;
    const held = (try store.acquire(.{ .store = meta.store, .incarnation = meta.incarnation, .sequence = 1 })).read;
    errdefer store.completeRead(held.ticket, .{ .failed = error.Gone }) catch {};
    var rows: PlanRows = .{ .metadata = meta.encode() };
    const wanted: c.GlowcapLoamObject = .{ .key = (core.ObjectId{ .store = meta.store, .incarnation = meta.incarnation, .sequence = 2 }).key() };
    var ref: shared.GlowcapReference = undefined;
    try std.testing.expectEqual(shared.GLOWCAP_ERR_WOULD_BLOCK, c.glowcap_loam_restore_plan(attachment, &wanted, PlanRows.get, &rows, &ref));
    var said: [64]u8 = undefined;
    try std.testing.expectEqualStrings("loam: ResidentCapacity", said[0..shared.lastErrorRead(&said, said.len)]);
    try std.testing.expectError(error.Gone, store.completeRead(held.ticket, .{ .failed = error.Gone }));
}
