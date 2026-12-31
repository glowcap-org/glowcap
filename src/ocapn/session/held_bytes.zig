//! How many heap bytes one session's tables hold.
//!
//! Table capacities and existing byte counters give a lower bound in
//! constant time. The full estimate adds arenas and row allocations.
//! No mutation has to keep a second count up to date.
//!
//! The total counts what this session alone owns and can reach from its
//! tables, with each table at its capacity. A payload only a queued carrier
//! holds, and a row a Host table keeps for several sessions, are not in it.

const answers = @import("answers/store.zig");
const Session = @import("mod.zig").Session;

/// A list keeps one element for each slot of its capacity.
pub fn listBytes(list: anytype) usize {
    return list.capacity * @sizeOf(@typeInfo(@TypeOf(list.items)).pointer.child);
}

/// A hash map keeps a key, a value and one metadata byte for each slot.
pub fn mapBytes(map: anytype) usize {
    const inner = if (@hasField(@TypeOf(map), "inner")) map.inner else map;
    // The key and value arrays are separate. A KV struct may have padding.
    const KV = @TypeOf(inner).KV;
    const slots: usize = inner.capacity();
    return slots * (1 + @sizeOf(@FieldType(KV, "key")) + @sizeOf(@FieldType(KV, "value")));
}

fn payloadBytes(payload: *const answers.AnswerPayload) usize {
    return @sizeOf(answers.AnswerPayload) + listBytes(payload.queue) +
        listBytes(payload.listeners.entries) + listBytes(payload.projections);
}

pub fn tableBytes(self: *const Session) usize {
    var total: usize = 0;
    // The counters the limits hold: retained answers and their release
    // batches, queued calls and projection names, and lifted Host data.
    total += self.retained_sent_answer_bytes + self.queued_call_bytes + self.inbound_answers.host_data_bytes;

    total += listBytes(self.exports.rows.slots) + listBytes(self.outbound_answers.rows.slots);
    total += mapBytes(self.imports.rows);
    if (self.imports.identities) |identities|
        total += @sizeOf(@TypeOf(identities.*)) + mapBytes(identities.*);
    total += mapBytes(self.imported_promises);
    total += mapBytes(self.inbound_answers.rows);
    if (self.detached_inbound_answers) |store| total += @sizeOf(@TypeOf(store.*)) + mapBytes(store.rows);
    if (self.local_promises) |registry| {
        total += @sizeOf(@TypeOf(registry.*)) + listBytes(registry.projections) + listBytes(registry.deferred);
    }
    total += mapBytes(self.v1_0_inbound_resolver_link) + mapBytes(self.bootstrap);
    total += listBytes(self.sturdyref_cache) + mapBytes(self.sturdyref_cache_index);
    total += mapBytes(self.pending_enlivens) + mapBytes(self.pending_enliven_by_answer);
    return total;
}

pub fn rowBytes(self: *const Session) usize {
    var total = self.key_arena.queryCapacity() + self.recv_scratch.queryCapacity();
    // Each index borrows its keys from these rows. Charge each name once.
    for (self.sturdyref_cache.items) |entry| total += entry.swissnum.len;
    var pending = self.pending_enlivens.keyIterator();
    for (0..self.pending_enlivens.count()) |_| total += pending.next().?.len;

    // Stop at each table's live count. A burst can leave a large empty
    // suffix even when another table still holds rows.
    var promises = self.imported_promises.valueIterator();
    for (0..self.imported_promises.count()) |_| total += listBytes(promises.next().?.settling_followers);

    var inbound = self.inbound_answers.rows.valueIterator();
    for (0..self.inbound_answers.len()) |_| if (inbound.next().?.payload) |payload| {
        total += payloadBytes(payload);
    };
    if (self.detached_inbound_answers) |store| {
        var detached = store.rows.valueIterator();
        for (0..store.rows.count()) |_| total += payloadBytes(detached.next().?.payload);
    }
    var outbound = self.outbound_answers.iterator();
    for (0..self.outbound_answers.len()) |_| if (outbound.next().?.cell.payload) |payload| {
        total += payloadBytes(payload);
    };
    return total;
}
