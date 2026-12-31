//! How many heap bytes one session's tables hold.
//!
//! Nothing keeps this total. It is summed when a caller asks, by reading
//! each table's capacity and the byte counters the limits already keep, and
//! by one pass over the answer rows a partner made carry work. A Host asks
//! only when it must choose which session holds the most, so no allocation
//! pays for the answer.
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
    const Inner = if (@hasField(@TypeOf(map), "inner")) @TypeOf(map.inner) else @TypeOf(map);
    return map.capacity() * (@sizeOf(Inner.KV) + 1);
}

fn payloadBytes(payload: *const answers.AnswerPayload) usize {
    return @sizeOf(answers.AnswerPayload) + listBytes(payload.queue) +
        listBytes(payload.listeners.entries) + listBytes(payload.projections);
}

pub fn heldBytes(self: *const Session) usize {
    var total: usize = self.key_arena.queryCapacity() + self.recv_scratch.queryCapacity();
    // The counters the limits hold: retained answers and their release
    // batches, queued calls and projection names, and lifted Host data.
    total += self.retained_sent_answer_bytes + self.queued_call_bytes + self.inbound_answers.host_data_bytes;

    total += listBytes(self.exports.rows.slots) + listBytes(self.outbound_answers.rows.slots);
    total += mapBytes(self.imports.rows);
    if (self.imports.identities) |identities|
        total += mapBytes(identities.*);
    total += mapBytes(self.imported_promises);
    var promises = self.imported_promises.iterator();
    while (promises.next()) |entry| total += listBytes(entry.value_ptr.settling_followers);

    total += mapBytes(self.inbound_answers.rows);
    var inbound = self.inbound_answers.rows.valueIterator();
    while (inbound.next()) |cell| if (cell.payload) |payload| {
        total += payloadBytes(payload);
    };
    if (self.detached_inbound_answers) |store| {
        total += mapBytes(store.rows);
        var detached = store.rows.valueIterator();
        while (detached.next()) |row| total += payloadBytes(row.payload);
    }
    var outbound = self.outbound_answers.iterator();
    while (outbound.next()) |entry| if (entry.cell.payload) |payload| {
        total += payloadBytes(payload);
    };

    total += listBytes(self.sturdyref_cache);
    total += mapBytes(self.pending_enlivens);
    return total;
}
