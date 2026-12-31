//! Trace local promise projections through the Session's existing owners.
//! Stamps preserve answer identity. They do not retain an internally chained
//! projection. This allocation-free mark/sweep supplies that lifetime without
//! strong reference cycles. Scratch lives in the existing resolver-purpose
//! union and never changes the identity of its answer.
//!
//! A trace walks every projection, every inbound answer row, and every value
//! those rows retain, and the partner drives every site that collects: a GC
//! message, a release, a settled carrier. Traced on each one, a one-line
//! `op:gc-answers` would buy a walk over everything the partner has queued.
//! So a collection traces once per interval, and the interval grows with the
//! walk, which keeps the amortized cost of a release constant. A projection
//! nothing holds waits for the next trace, spending its answer obligation
//! meanwhile, and the answer cap refusal traces first so that wait never
//! refuses a partner whose live rows fit.
const std = @import("std");
const model = @import("model");
const session = @import("mod.zig");
const answers = @import("answers/store.zig");
const notifications = @import("answers/notifications.zig");
const ExportRow = @import("export_table.zig").ExportRow;
const local_promise = @import("local_promise.zig");
const position_slab = @import("position_slab.zig");
const LocalPromiseAnswer = @import("promises/records.zig").LocalPromiseAnswer;

/// Collections a session performs between traces at the least, so a small
/// session amortizes too, and the most projections the answer cap refusal
/// lets wait: at the cap it traces once this many collections have passed.
pub const min_trace_interval: u32 = 16;

/// Retained bytes that count as one row of trace work. An argument node is
/// a few dozen bytes, so this charges the walk over queued calls and
/// retained resolutions at about one visit per node.
const bytes_per_row_of_work: usize = 64;

/// Collections between traces: a quarter of the walk, so the walk costs at
/// most four row visits per collection however large the tables.
fn traceInterval(owner: *const session.Session, registry: *const local_promise.Registry) u32 {
    const retained = owner.retained_sent_answer_bytes + owner.queued_call_bytes;
    const work = registry.projections.items.len + owner.inbound_answers.rows.count() + retained / bytes_per_row_of_work;
    return @intCast(@max(min_trace_interval, @min(work / 4, std.math.maxInt(u32))));
}

const Trace = struct {
    owner: *session.Session,
    /// The mark list's head, a slab index. `position_slab.none` is the empty
    /// list, as on `gc_next`.
    head: u32 = position_slab.none,

    fn markExport(self: *Trace, position: model.ExportPosition) void {
        const purpose = self.owner.exports.purposePtr(position) orelse return;
        if (purpose.* != .local_promise_answer) return;
        const projection = &purpose.local_promise_answer;
        if (projection.gc_mark != .unseen) return;
        projection.gc_mark = .reached;
        projection.gc_next = self.head;
        self.head = self.owner.exports.slabIndex(position);
    }

    fn markTarget(self: *Trace, target: answers.AnswerTarget) void {
        // A wire target's explicit release must stay released. Live wire and
        // detached rows are independently scanned roots, never resurrected.
        if (target.name != .virtual) return;
        const row = notifications.liveCell(self.owner, target) orelse return;
        const position = row.resolverExport() orelse return;
        self.markExport(position);
    }

    fn argument(self: *Trace, value: model.Argument) void {
        switch (value) {
            .reference => |reference| switch (reference) {
                .near => |near| self.markExport(near.export_position),
                else => {},
            },
            .list, .set => |items| for (items) |item| self.argument(item),
            .tagged => |tagged| for (tagged.value) |item| self.argument(item),
            .@"struct" => |entries| for (entries) |entry| self.argument(entry.value),
            else => {},
        }
    }

    fn stored(self: *Trace, resolution: *const answers.StoredResolution) void {
        if (resolution.promise_target) |target| self.markTarget(target);
        if (resolution.value == .fulfill) self.argument(resolution.value.fulfill);
    }

    fn payload(self: *Trace, value: *const answers.AnswerPayload) void {
        if (value.resolution) |*resolution| self.stored(resolution);
        // Accepted calls retain local capabilities even when the partner has
        // returned the wire mention from which its desc:export originated.
        for (value.queue.items) |call| switch (call.message) {
            .deliver => |deliver| for (deliver.args) |arg| self.argument(arg),
            else => {},
        };
    }

    fn drain(self: *Trace) void {
        while (self.head != position_slab.none) {
            const position = self.owner.exports.positionAt(self.head);
            const projection = projectionAt(self.owner, position);
            self.head = projection.gc_next;
            projection.gc_next = position_slab.none;
            const row = self.owner.inbound_answers.getPtr(projection.name()) orelse unreachable;
            if (row.payload) |value| self.payload(value);
        }
    }
};

fn projectionAt(owner: *session.Session, position: model.ExportPosition) *LocalPromiseAnswer {
    const purpose = owner.exports.purposePtr(position) orelse unreachable;
    return &purpose.local_promise_answer;
}

/// A projection the partner or a local owner still holds directly. Only a
/// projection without such a root can be garbage. A settlement whose carrier
/// is still owed is a local producer root, like an outside owner.
fn selfRooted(owner: *session.Session, exported: *const ExportRow) bool {
    const projection = &exported.purpose.local_promise_answer;
    if (projection.outside_owners != 0 or projection.settlement_deferred or exported.wireMentions() != 0) return true;
    const row = owner.inbound_answers.getPtr(projection.name()) orelse unreachable;
    if (row.status() == .pending) return true;
    return if (row.payload) |value| value.hasConsequences() else false;
}

/// Trace each rooted tree and reachable projection once, then collect an
/// unrooted resolved component as a unit. Pending projections remain local
/// producer roots. No heap table or recursion across the promise graph exists.
/// Value-tree recursion is bounded by the admission-time model depth check.
///
/// The paced entry: the trace runs once `traceInterval` collections have
/// asked for it, or at once when the registry is empty.
pub fn collect(owner: *session.Session) void {
    const registry = owner.local_promises orelse return;
    if (registry.state != .active) return;
    if (registry.projections.items.len == 0) {
        local_promise.destroyRegistry(owner);
        return;
    }
    registry.collects_since_trace += 1;
    if (registry.collects_since_trace < traceInterval(owner, registry)) return;
    trace(owner, registry);
}

/// Trace at once, whatever the pacing: a caller that must know the tables
/// hold only what is reachable, such as a test of the collector itself.
pub fn collectNow(owner: *session.Session) void {
    const registry = owner.local_promises orelse return;
    if (registry.state != .active) return;
    trace(owner, registry);
}

/// The trace the answer cap refusal runs first, so projections awaiting
/// collection never refuse a partner whose live rows fit. Paced at the
/// floor: a partner holding its tables at the cap buys one trace per
/// `min_trace_interval` collections, never one per message.
pub fn collectAtAnswerCap(owner: *session.Session) void {
    const registry = owner.local_promises orelse return;
    if (registry.state != .active) return;
    if (registry.collects_since_trace < min_trace_interval) return;
    trace(owner, registry);
}

fn trace(owner: *session.Session, registry: *local_promise.Registry) void {
    registry.collects_since_trace = 0;
    var candidate = false;
    for (registry.projections.items) |position| {
        const exported = owner.exports.mintedRowPtr(position) orelse unreachable;
        const projection = &exported.purpose.local_promise_answer;
        const rooted = selfRooted(owner, exported);
        projection.gc_mark = if (rooted) .root else .unseen;
        if (!rooted) candidate = true;
    }
    if (!candidate) return;

    // Visit roots where their payloads already live. Only indirect edges
    // need the work list, regardless of answer table iteration order.
    var marks: Trace = .{ .owner = owner };
    var rows = owner.inbound_answers.rows.valueIterator();
    while (rows.next()) |row| {
        const value = row.payload orelse continue;
        if (row.resolverExport()) |position| {
            if (projectionAt(owner, position).gc_mark != .root) continue;
        }
        marks.payload(value);
    }
    if (owner.detached_inbound_answers) |detached| {
        var detached_rows = detached.rows.valueIterator();
        while (detached_rows.next()) |entry| marks.payload(entry.payload);
    }
    marks.drain();

    // The registry, not either table, drives the sweep, so removing an export or
    // answer row cannot invalidate the walk.
    var kept: usize = 0;
    for (registry.projections.items) |position| {
        const projection = projectionAt(owner, position);
        if (projection.gc_mark != .unseen) {
            if (projection.registry_index != kept) {
                registry.projections.items[kept] = position;
                projection.registry_index = @intCast(kept);
            }
            kept += 1;
            continue;
        }
        const retired = owner.exports.clearPurpose(position) orelse unreachable;
        owner.releaseUnsharedExport(position);
        var row = owner.inbound_answers.take(retired.local_promise_answer.name());
        owner.releaseInboundAnswerCell(&row);
    }
    registry.projections.shrinkRetainingCapacity(kept);
    if (kept == 0) local_promise.destroyRegistry(owner);
}
