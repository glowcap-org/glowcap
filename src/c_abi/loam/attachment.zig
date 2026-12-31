//! Registrations borrow the existing Host and one Loam Store.
const std = @import("std");
const owners = @import("owners.zig");
const access = @import("loam_access");
const c = @import("layouts.zig");
const cd = @import("c_abi_host");
const core = @import("loam_core");
const driver = @import("driver_core");
const hosting = @import("loam_hosting");
const shared = @import("c_abi_shared");
const callbacks = @import("callbacks.zig");

pub const Attachment = struct {
    store: *owners.Store,
    host_borrow: cd.embedding.AttachmentBorrow,
    caps: access.storage.Capabilities,
    contents: []callbacks.Content,
    content_behaviors: []access.hosting.ContentBehavior,
    service: access.hosting.Service,
    behaviors: [access.hosting.Service.behavior_count]hosting.Behavior,
    value: *hosting.Attachment,
    entropy: c.GlowcapLoamEntropyFn,
    context: ?*anyopaque,
    /// Foreign continuation and result observers independently borrow Host,
    /// Store and callback registrations after the originating operation retires.
    effect_observers: usize = 0,
    worker: hosting.Worker,
    /// One C handle per worker slot, at the same index.
    work_slots: []@import("work.zig").Work,
    live_scope: ?*hosting.LiveScope = null,
    pub const max_contents = 128;
    /// Startup reserves declaration/behavior arrays and cache_slots + 1 worker
    /// slots. Their independent admission limit bounds executor custody, and
    /// the store's reader count bounds the reads among them.
    /// The pool refuses pressure rather than allocating handles in a turn.
    /// Both inventories survive suspended calls and are freed only after detach.
    pub fn create(store: *owners.Store, host: ?*cd.GlowcapHost, contents: []const c.GlowcapLoamContent, entropy: c.GlowcapLoamEntropyFn, ctx: ?*anyopaque) !*Attachment {
        const gpa = store.allocator;
        if (contents.len == 0 or contents.len > max_contents) return error.InvalidArgument;
        const borrow = try cd.embedding.borrowForAttachment(host);
        errdefer borrow.release();
        const owner = try gpa.create(Attachment);
        errdefer gpa.destroy(owner);
        const declarations = try gpa.alloc(callbacks.Content, contents.len);
        errdefer gpa.free(declarations);
        var count: usize = 0;
        errdefer for (declarations[0..count]) |*item| item.deinit();
        for (contents, declarations, 0..) |raw, *item, i| {
            const configured = for (store.schemas) |schema| {
                if (schema.id == raw.schema and schema.version == raw.version) break true;
            } else false;
            if (!configured) return error.UnsupportedSchema;
            for (contents[0..i]) |previous| if (previous.schema == raw.schema and previous.version == raw.version) return error.DuplicateSchema;
            item.* = try callbacks.Content.init(gpa, raw);
            count += 1;
            if (item.graph) |spec| try spec.validate(&store.value, .{ .id = raw.schema, .version = raw.version });
        }
        const content_behaviors = try gpa.alloc(access.hosting.ContentBehavior, contents.len);
        errdefer gpa.free(content_behaviors);
        for (declarations, content_behaviors) |*item, *target| {
            item.host = borrow.core();
            item.attachment = owner;
            target.* = item.behavior();
        }
        // Publish each stable owner only after its fallible construction succeeds.
        owner.store = store;
        owner.host_borrow = borrow;
        owner.contents = declarations;
        owner.content_behaviors = content_behaviors;
        owner.entropy = entropy;
        owner.context = ctx;
        owner.effect_observers = 0;
        owner.live_scope = null;
        const slot_count = try std.math.add(usize, store.limits.cache_slots, 1);
        const worker_slots = try gpa.alloc(hosting.Worker.Slot, slot_count);
        errdefer gpa.free(worker_slots);
        const work_slots = try gpa.alloc(@import("work.zig").Work, slot_count);
        errdefer gpa.free(work_slots);
        owner.worker = .init(worker_slots, store.readers);
        for (work_slots, worker_slots) |*work, *slot| work.* = .{ .owner = owner, .slot = slot };
        owner.work_slots = work_slots;
        owner.caps = try access.storage.Capabilities.init(gpa, &store.value, .{ .max_references = store.limits.max_references, .max_operations = store.limits.max_operations });
        errdefer owner.caps.deinit() catch unreachable;
        owner.service = .{ .capabilities = &owner.caps, .contents = content_behaviors, .record_capacity = store.limits.record_capacity, .context = owner, .decode_control = access.hosting.vocabulary.edit, .decode_control_revision = access.hosting.vocabulary.revision, .decode_derive = access.hosting.vocabulary.derive, .decode_managed_derive = access.hosting.vocabulary.managed, .decode_attenuation = access.hosting.vocabulary.attenuate, .entropy = .{ .context = owner, .fill = fillEntropy } };
        owner.behaviors = owner.service.behaviors();
        owner.value = try hosting.Attachment.create(gpa, borrow.core(), &store.value, &owner.behaviors, owners.Store.hostingOptions(store.limits));
        errdefer owner.value.destroy() catch unreachable;
        try hosting.publication.listen(owner.value, .{ .max_names = store.limits.cache_slots, .max_fetches = store.limits.max_operations });
        store.attachments += 1;
        return owner;
    }
    /// Coalesce reports up to the Host's next scheduling decision. A
    /// report after the clear remains pending for the following turn.
    pub fn observeCapacity(self: *Attachment, comptime operation: enum { query, advance }) !void {
        if (operation == .query) try self.host_borrow.core().claimOwner();
        if (!self.store.capacity_pending.load(.monotonic)) return;
        // Advance normally checks this itself. Admit it before moving a
        // pending signal so a refused callback leaves the schedule alone.
        if (operation == .advance) try self.value.topLevel();
        self.store.capacity_pending.store(false, .monotonic);
        self.store.value.capacityChanged();
    }

    /// Refuses with nothing changed, or releases everything. Every owner this
    /// frees answers before `value.destroy`, the commit point, so the
    /// teardown after it has no refusal left.
    pub fn destroy(self: *Attachment) !void {
        const gpa = self.store.allocator;
        if (self.worker.active != 0 or self.effect_observers != 0) return error.Busy;
        if (self.live_scope) |scope| try scope.refuseDeinit(self.value);
        try self.caps.refuseDeinit();
        try self.value.destroy();
        if (self.live_scope) |scope| {
            // `refuseDeinit` passed and `value.destroy` unregistered the owner.
            scope.deinit() catch unreachable;
            gpa.destroy(scope);
        }
        gpa.free(self.work_slots);
        gpa.free(self.worker.slots);
        // `refuseDeinit` passed and `value.destroy` takes no new borrow.
        self.caps.deinit() catch unreachable;
        for (self.contents) |*item| item.deinit();
        gpa.free(self.contents);
        gpa.free(self.content_behaviors);
        self.store.attachments -= 1;
        self.host_borrow.release();
        gpa.destroy(self);
    }
};
pub fn attachment(raw: ?*c.GlowcapLoamAttachment) !*Attachment {
    const owner: *Attachment = @ptrCast(@alignCast(raw orelse return error.NullPointer));
    try owners.EvaluationGuard.check(owner.store);
    return owner;
}
fn fillEntropy(ctx: ?*anyopaque, entropy: *driver.Host.DurableSwiss.Entropy) !void {
    const self: *Attachment = @ptrCast(@alignCast(ctx.?));
    const host = self.host_borrow.core();
    const hold = host.callback_latch.hold();
    defer hold.release();
    if (self.entropy(self.context, entropy, entropy.len) != shared.GLOWCAP_OK) return error.EntropyFailed;
}
