//! The embedding supplies transaction-local KV access and terminal outcomes.
const std = @import("std");
const foreign_values = @import("foreign_values.zig");
const owners = @import("owners.zig");
const c = @import("layouts.zig");
const core = @import("loam_core");
const shared = @import("c_abi_shared");
const refusal = @import("refusal.zig");
const execution = @import("execution.zig");
const works = @import("work.zig");
const attached = @import("attachment.zig");

/// Derive a maximum encoded record from the shared envelope writer without
/// allocation or storage access. This is sizing, not schema admission.
pub fn glowcap_loam_schema_size_bound(raw: ?*const c.GlowcapLoamSchema, out_bytes: ?*usize) callconv(.c) i32 {
    shared.lastErrorClear();
    const out = out_bytes orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    out.* = 0;
    const schema = raw orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const declaration: core.Schema = .{ .id = schema.id, .version = schema.version, .max_payload = schema.max_payload, .max_edges = schema.max_edges };
    out.* = declaration.encodedSizeBound() catch |err| return refusal.code(err);
    return shared.GLOWCAP_OK;
}

pub fn glowcap_loam_validate_configuration(schemas: ?[*]const c.GlowcapLoamSchema, schema_count: usize, limits: ?*const c.GlowcapLoamLimits) callconv(.c) i32 {
    shared.lastErrorClear();
    const declarations = foreign_values.slice(c.GlowcapLoamSchema, schemas, schema_count) catch |err| return refusal.code(err);
    const bounds = limits orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    owners.Store.validateConfiguration(declarations, bounds.*) catch |err| return refusal.code(err);
    return shared.GLOWCAP_OK;
}

pub fn glowcap_loam_metadata_claim(identity: ?[*]const u8, create: u32, previous: ?[*]const u8, previous_len: usize, out_metadata: ?[*]u8, out_len: usize) callconv(.c) i32 {
    shared.lastErrorClear();
    const id = identity orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const out = out_metadata orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const mode = std.enums.fromInt(core.OpenMode, create) orelse return refusal.code(error.InvalidArgument);
    if (out_len != core.Metadata.encoded_size) return refusal.code(error.InvalidArgument);
    const old = foreign_values.slice(u8, previous, previous_len) catch |err| return refusal.code(err);
    const metadata = execution.claim(id[0..16], mode, if (previous == null) null else old) catch |err| return refusal.code(err);
    @memcpy(out[0..out_len], &metadata.encode());
    return shared.GLOWCAP_OK;
}
pub fn glowcap_loam_store_plan(raw: ?*c.GlowcapLoamStore, recovery: u32, callback: ?execution.GlowcapLoamKvFn, context: ?*anyopaque) callconv(.c) i32 {
    shared.lastErrorClear();
    if (recovery > 1) return refusal.code(error.InvalidArgument);
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    var kv: execution.Kv = .{ .callback = callback orelse return shared.GLOWCAP_ERR_NULL_POINTER, .context = context };
    var guard: owners.EvaluationGuard = .{};
    guard.enter(owner) catch |err| return refusal.code(err);
    defer guard.leave();
    execution.startupPlan(owner, recovery == 1, &kv) catch |err| return refusal.code(err);
    return shared.GLOWCAP_OK;
}
/// Evaluate one bounded collection batch in the adapter's atomic transaction.
/// It runs at most `work_limit` steps plus the steps that finish its open unit,
/// and `glowcap_loam_store_finish(raw, 0, outcome)` retires it. An attachment
/// refuses it.
pub fn glowcap_loam_store_collect_plan(raw: ?*c.GlowcapLoamStore, work_limit: usize, callback: ?execution.GlowcapLoamKvFn, context: ?*anyopaque) callconv(.c) i32 {
    shared.lastErrorClear();
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    var kv: execution.Kv = .{ .callback = callback orelse return shared.GLOWCAP_ERR_NULL_POINTER, .context = context };
    var guard: owners.EvaluationGuard = .{};
    guard.enter(owner) catch |err| return refusal.code(err);
    defer guard.leave();
    execution.collectPlan(owner, work_limit, &kv) catch |err| return refusal.code(err);
    return shared.GLOWCAP_OK;
}
/// Committed record bytes, excluding indexes, collection work and engine pages.
pub fn glowcap_loam_store_record_bytes(raw: ?*c.GlowcapLoamStore, out_bytes: ?*u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const out = out_bytes orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    out.* = 0;
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    out.* = owner.value.metadata.record_bytes;
    return shared.GLOWCAP_OK;
}

/// Opt into bounded collection through the attachment's ordinary write worker.
pub fn glowcap_loam_collect_after(raw: ?*c.GlowcapLoamAttachment, baseline_bytes: u64, growth_bytes: u64, work_limit: usize) callconv(.c) i32 {
    shared.lastErrorClear();
    const owner = attached.attachment(raw) catch |err| return refusal.code(err);
    owner.value.collectAfter(baseline_bytes, growth_bytes, work_limit) catch |err| return refusal.code(err);
    return shared.GLOWCAP_OK;
}

/// Stop the collection `glowcap_loam_collect_after` scheduled.
pub fn glowcap_loam_collect_stop(raw: ?*c.GlowcapLoamAttachment) callconv(.c) i32 {
    shared.lastErrorClear();
    const owner = attached.attachment(raw) catch |err| return refusal.code(err);
    owner.value.collectStop() catch |err| return refusal.code(err);
    return shared.GLOWCAP_OK;
}

/// Report with 1 that a collection cycle is in progress, and 0 when none is.
pub fn glowcap_loam_store_collecting(raw: ?*c.GlowcapLoamStore, out_collecting: ?*u32) callconv(.c) i32 {
    shared.lastErrorClear();
    const out = out_collecting orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    out.* = 0;
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    out.* = @intFromBool(owner.value.metadata.collection.phase != .idle);
    return shared.GLOWCAP_OK;
}
/// Read where the last commit left the store against its size limits.
pub fn glowcap_loam_store_size(raw: ?*c.GlowcapLoamStore, out_used: ?*u64, out_soft: ?*u64, out_limit: ?*u64, out_refused: ?*u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const used = out_used orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const soft = out_soft orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const limit = out_limit orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const refused = out_refused orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    inline for (.{ used, soft, limit, refused }) |out| out.* = 0;
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    refused.* = owner.value.refused_for_room;
    const supplied = if (owner.backend_owned) null else owner.size.standing();
    const size = supplied orelse owner.value.size orelse return shared.GLOWCAP_OK;
    used.* = size.used;
    soft.* = size.soft;
    limit.* = size.limits.limit;
    return shared.GLOWCAP_OK;
}
/// Ask whether supplied storage should be measured again after a write.
pub fn glowcap_loam_store_measure_needed(raw: ?*c.GlowcapLoamStore, refused: u32, out_needed: ?*u32) callconv(.c) i32 {
    shared.lastErrorClear();
    const out = out_needed orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    out.* = 0;
    if (refused > 1) return refusal.code(error.InvalidArgument);
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    if (owner.backend_owned) return refusal.code(error.BackendOwned);
    out.* = @intFromBool(owner.size.needsMeasurement(refused == 1));
    return shared.GLOWCAP_OK;
}
/// Read the least capacity an embedding can report for its storage.
pub fn glowcap_loam_store_least_capacity(raw: ?*c.GlowcapLoamStore, out_bytes: ?*u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const out = out_bytes orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    out.* = 0;
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    if (owner.backend_owned) return refusal.code(error.BackendOwned);
    out.* = owner.size.leastCapacity() catch |err| return refusal.code(err);
    return shared.GLOWCAP_OK;
}
/// Report the bytes the embedding's storage holds and the most it allows.
pub fn glowcap_loam_store_report_size(raw: ?*c.GlowcapLoamStore, used_bytes: u64, max_bytes: u64, quota_bytes: u64) callconv(.c) i32 {
    shared.lastErrorClear();
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    if (owner.backend_owned) return refusal.code(error.BackendOwned);
    const more_room = owner.size.report(used_bytes, max_bytes, quota_bytes) catch |err| return refusal.code(err);
    if (more_room) owner.capacityChanged();
    return shared.GLOWCAP_OK;
}
pub fn glowcap_loam_store_finish(raw: ?*c.GlowcapLoamStore, recovery: u32, outcome: u32) callconv(.c) i32 {
    shared.lastErrorClear();
    if (recovery > 1) return refusal.code(error.InvalidArgument);
    const owner = owners.store(raw) catch |err| return refusal.code(err);
    execution.startupFinish(owner, recovery == 1, outcome) catch |err| {
        const code = refusal.code(err);
        // A write refused for room is a proven unchanged outcome, as an
        // engine's refused commit is, and the last error keeps the cause.
        return if (err == error.StorageCapacity) refusal.codeOf(error.WriteNotCommitted) else code;
    };
    return shared.GLOWCAP_OK;
}
pub fn glowcap_loam_work_kind(raw: ?*c.GlowcapLoamWork, out_kind: ?*u32) callconv(.c) i32 {
    shared.lastErrorClear();
    const work = works.from(raw) catch |err| return refusal.code(err);
    const out = out_kind orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    out.* = switch (work.slot.request) {
        .read => 0,
        .write => 1,
        .lookup => 2,
        .recover => 3,
    };
    return shared.GLOWCAP_OK;
}
pub fn glowcap_loam_work_plan(raw: ?*c.GlowcapLoamWork, callback: ?execution.GlowcapLoamKvFn, context: ?*anyopaque) callconv(.c) i32 {
    shared.lastErrorClear();
    const work = works.from(raw) catch |err| return refusal.code(err);
    if (work.slot.completed or work.slot.result != null or work.planned != null) return refusal.code(error.StaleCompletion);
    var kv: execution.Kv = .{ .callback = callback orelse return shared.GLOWCAP_ERR_NULL_POINTER, .context = context };
    var guard: owners.EvaluationGuard = .{};
    guard.enter(work.owner.store) catch |err| return refusal.code(err);
    defer guard.leave();
    const result = execution.plan(&work.owner.store.size, work.slot.request, if (work.evaluation) |*cursor| cursor else null, &kv) catch |err| return refusal.code(err);
    work.planned = result;
    return shared.GLOWCAP_OK;
}
pub fn glowcap_loam_work_finish(raw: ?*c.GlowcapLoamWork, outcome: u32) callconv(.c) i32 {
    shared.lastErrorClear();
    const work = works.from(raw) catch |err| return refusal.code(err);
    if (work.slot.completed or work.slot.result != null) return refusal.code(error.StaleCompletion);
    const settled = if (work.slot.request == .write) work.owner.store.size.outcomeFor(outcome) else outcome;
    const result = execution.finish(work.slot.request, work.planned, settled) catch |err| return refusal.code(err);
    work.settle(result);
    return shared.GLOWCAP_OK;
}
/// Restore only from a validated snapshot owned by this adapter. The caller
/// retains the returned occurrence until its read transaction has completed.
/// Refuses with StaleCompletion while a commit is in flight, before reading any row.
/// WOULD_BLOCK means a row is missing, or the resident cache has no free slot until a lease or a read in flight is released.
pub fn glowcap_loam_restore_plan(raw: ?*c.GlowcapLoamAttachment, object: ?*const c.GlowcapLoamObject, callback: ?execution.GlowcapLoamKvFn, context: ?*anyopaque, out_ref: ?*shared.GlowcapReference) callconv(.c) i32 {
    shared.lastErrorClear();
    const owner = attached.attachment(raw) catch |err| return refusal.code(err);
    const source = object orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    const out = out_ref orelse return shared.GLOWCAP_ERR_NULL_POINTER;
    owner.value.topLevel() catch |err| return refusal.code(err);
    var guard: owners.EvaluationGuard = .{};
    guard.enter(owner.store) catch |err| return refusal.code(err);
    defer guard.leave();
    const id = foreign_values.object(source.*) catch |err| return refusal.code(err);
    // A transaction that begins after an in-flight commit lands sees the next
    // revision before that completion installs.
    if (owner.store.value.phase == .writing) return refusal.code(error.StaleCompletion);
    var kv: execution.Kv = .{ .callback = callback orelse return shared.GLOWCAP_ERR_NULL_POINTER, .context = context };
    // Load all transaction inputs before acquiring a pending core read. A
    // missing callback row must not leave a core ticket without an executor.
    const meta_bytes = (kv.get(core.metadata_key) catch |err| return refusal.code(err)) orelse return refusal.code(error.Corrupt);
    const metadata = core.Metadata.decode(meta_bytes) catch |err| return refusal.code(err);
    if (!std.meta.eql(metadata, owner.store.value.metadata)) return refusal.code(error.StaleCompletion);
    const bytes = (kv.get(&id.key()) catch |err| return refusal.code(err)) orelse return refusal.code(error.Gone);
    const lease = switch (owner.store.value.acquire(id) catch |err| return refusal.code(err)) {
        .ready => |value| value,
        .read => |request| blk: {
            if (bytes.len > request.buffer.len) {
                owner.store.value.completeRead(request.ticket, .{ .failed = error.RecordTooLarge }) catch |err| return refusal.code(err);
                return refusal.code(error.RecordTooLarge);
            }
            @memcpy(request.buffer[0..bytes.len], bytes);
            owner.store.value.completeRead(request.ticket, .{ .found = .{ .length = bytes.len, .metadata = metadata } }) catch |err| return refusal.code(err);
            break :blk (owner.store.value.acquire(id) catch |err| return refusal.code(err)).ready;
        },
    };
    defer owner.store.value.release(lease) catch unreachable;
    const reference = owner.value.restore(lease) catch |err| return refusal.code(err);
    out.* = .{ .id = reference.raw() };
    return shared.GLOWCAP_OK;
}
