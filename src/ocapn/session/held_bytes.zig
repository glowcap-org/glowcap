//! How many heap bytes one session's tables hold.
//!
//! Table capacities and existing byte counters give a lower bound in
//! constant time. For the exact total add the arenas and row allocations.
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
    const Inner = if (@hasField(@TypeOf(map), "inner")) @TypeOf(map.inner) else @TypeOf(map);
    return map.capacity() * (@sizeOf(Inner.KV) + 1);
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
        total += mapBytes(identities.*);
    total += mapBytes(self.imported_promises);
    total += mapBytes(self.inbound_answers.rows);
    if (self.detached_inbound_answers) |store| total += mapBytes(store.rows);
    total += listBytes(self.sturdyref_cache);
    total += mapBytes(self.pending_enlivens);
    return total;
}

pub fn rowBytes(self: *const Session) usize {
    var total = self.key_arena.queryCapacity() + self.recv_scratch.queryCapacity();
    // Empty tables can still have large retained backing after a burst.
    // tableBytes already charged it. No row owns anything in that case.
    if (self.imported_promises.count() == 0 and self.inbound_answers.len() == 0 and
        self.detached_inbound_answers == null and self.outbound_answers.len() == 0) return total;

    var promises = self.imported_promises.iterator();
    while (promises.next()) |entry| total += listBytes(entry.value_ptr.settling_followers);

    var inbound = self.inbound_answers.rows.valueIterator();
    while (inbound.next()) |cell| if (cell.payload) |payload| {
        total += payloadBytes(payload);
    };
    if (self.detached_inbound_answers) |store| {
        var detached = store.rows.valueIterator();
        while (detached.next()) |row| total += payloadBytes(row.payload);
    }
    var outbound = self.outbound_answers.iterator();
    while (outbound.next()) |entry| if (entry.cell.payload) |payload| {
        total += payloadBytes(payload);
    };

    return total;
}
