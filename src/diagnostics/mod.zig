//! Typed, bounded retention for failures that have no remaining return
//! recipient (ADR-0031).
//!
//! There is no global state. A Journal lives behind an explicit Context, Host,
//! or driver owner shared by the producers that report into it.

const std = @import("std");
const foundation = @import("foundation");

const SpinLock = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *SpinLock) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *SpinLock) void {
        self.inner.unlock();
    }
};

pub const Layer = enum(u32) {
    core = 0,
    driver = 1,
    transport = 2,
    binding = 3,
    application_observer = 4,
};

pub const ScopeKind = enum(u32) {
    process = 0,
    context = 1,
    host = 2,
    session = 3,
    listener = 4,
    transport = 5,
    operation = 6,
};

pub const truncated_operation: u32 = flagFor(.operation);
pub const truncated_primary_name: u32 = flagFor(.primary_name);
pub const truncated_primary_message: u32 = flagFor(.primary_message);
pub const truncated_secondary_name: u32 = flagFor(.secondary_name);
pub const truncated_secondary_message: u32 = flagFor(.secondary_message);

/// Borrowed input at the failure boundary. `primary_result` and
/// `secondary_result` use the stable C result family when the cause has one,
/// and zero otherwise. Text fields are UTF-8. Recording copies the largest
/// bounded prefix of each field that ends at a code-point boundary.
pub const Input = struct {
    layer: Layer,
    operation: []const u8,
    scope_kind: ScopeKind,
    scope_id: u64 = 0,
    operation_id: u64 = 0,
    primary_result: i32 = 0,
    primary_name: []const u8,
    primary_message: []const u8 = &.{},
    secondary_result: i32 = 0,
    secondary_name: []const u8 = &.{},
    secondary_message: []const u8 = &.{},
    secondary_count: u32 = 0,
};

/// One claimed failure. Every byte view points into the caller-owned buffer
/// passed to `Journal.pop` and remains valid as long as that buffer does.
pub const Claim = struct {
    sequence: u64,
    dropped_before: u64,
    layer: Layer,
    scope_kind: ScopeKind,
    scope_id: u64,
    operation_id: u64,
    primary_result: i32,
    secondary_result: i32,
    secondary_count: u32,
    flags: u32,
    operation: []const u8,
    primary_name: []const u8,
    primary_message: []const u8,
    secondary_name: []const u8,
    secondary_message: []const u8,
};

const Field = enum { operation, primary_name, primary_message, secondary_name, secondary_message };
const fields = std.enums.values(Field);

/// The truncation flag of `field`: one bit per field, in declaration order.
fn flagFor(field: Field) u32 {
    return @as(u32, 1) << @backingInt(field);
}

const Slot = struct {
    sequence: u64 = 0,
    dropped_before: u64 = 0,
    layer: Layer = .core,
    scope_kind: ScopeKind = .process,
    scope_id: u64 = 0,
    operation_id: u64 = 0,
    primary_result: i32 = 0,
    secondary_result: i32 = 0,
    secondary_count: u32 = 0,
    flags: u32 = 0,
    // End offsets give each field its slice and the last one gives the
    // total size, including when trailing fields are empty.
    ends: [fields.len]usize = undefined,

    fn view(self: *const Slot, payload: []const u8, comptime field: Field) []const u8 {
        const i = @backingInt(field);
        const start = if (i == 0) 0 else self.ends[i - 1];
        return payload[start..self.ends[i]];
    }
};

/// A fixed-capacity, thread-safe journal. Initialization pays exactly two
/// allocations: one slot array and one fixed payload window per slot.
/// Recording never allocates. Saturation drops the oldest record and transfers
/// its gap count to the new head, so the consumer always sees discontinuity
/// before the first surviving record rather than inferring a complete history.
pub const Journal = struct {
    slots: []Slot,
    payload: []u8,
    payload_cap: usize,
    head: usize = 0,
    len: usize = 0,
    next_sequence: u64 = 1,
    mutex: SpinLock = .{},

    pub const InitError = error{ SizeOverflow, OutOfMemory };

    pub fn init(allocator: std.mem.Allocator, capacity: usize, payload_cap: usize) InitError!Journal {
        if (capacity == 0 or payload_cap == 0) return error.SizeOverflow;
        const payload_bytes = std.math.mul(usize, capacity, payload_cap) catch return error.SizeOverflow;
        const slots = try allocator.alloc(Slot, capacity);
        errdefer allocator.free(slots);
        const payload = try allocator.alloc(u8, payload_bytes);
        return .{ .slots = slots, .payload = payload, .payload_cap = payload_cap };
    }

    pub fn deinit(self: *Journal, allocator: std.mem.Allocator) void {
        allocator.free(self.payload);
        allocator.free(self.slots);
        self.* = undefined;
    }

    fn window(self: *Journal, index: usize) []u8 {
        const start = index * self.payload_cap;
        return self.payload[start .. start + self.payload_cap];
    }

    fn boundedUtf8Len(source: []const u8, room: usize) usize {
        var len = @min(room, source.len);
        if (len == source.len) return len;
        while (len > 0 and source[len] & 0xc0 == 0x80) len -= 1;
        return len;
    }

    pub fn record(self: *Journal, input: Input) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const index = foundation.ringIndex(self.head, self.len, self.slots.len);
        var dropped_before: u64 = 0;
        if (self.len == self.slots.len) {
            const dropped = self.slots[self.head].dropped_before +| 1;
            self.head = foundation.ringIndex(self.head, 1, self.slots.len);
            self.len -= 1;
            // With a one-slot journal there is no surviving prefix to carry
            // the gap, so the record about to be written must carry it.
            if (self.len == 0) {
                dropped_before = dropped;
            } else {
                self.slots[self.head].dropped_before +|= dropped;
            }
        }

        const sequence = self.next_sequence;
        self.next_sequence +|= 1;
        const slot = &self.slots[index];
        slot.* = .{
            .sequence = sequence,
            .dropped_before = dropped_before,
            .layer = input.layer,
            .scope_kind = input.scope_kind,
            .scope_id = input.scope_id,
            .operation_id = input.operation_id,
            .primary_result = input.primary_result,
            .secondary_result = input.secondary_result,
            .secondary_count = input.secondary_count,
        };
        const buf = self.window(index);
        var used: usize = 0;
        inline for (fields, 0..) |field, i| {
            const source = @field(input, @tagName(field));
            const copied = boundedUtf8Len(source, buf.len - used);
            @memcpy(buf[used..][0..copied], source[0..copied]);
            used += copied;
            slot.ends[i] = used;
            if (copied != source.len) slot.flags |= flagFor(field);
        }
        self.len += 1;
    }

    /// Claim the oldest record into `out`. Returns `false` without consuming
    /// when the journal is empty. `error.BufferTooSmall` also leaves the record
    /// untouched, so a caller may size and retry without a race losing it.
    pub fn pop(self: *Journal, out: *Claim, caller_payload: []u8, required: *usize) error{BufferTooSmall}!bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.len == 0) {
            required.* = 0;
            return false;
        }
        const slot = &self.slots[self.head];
        const size = slot.ends[fields.len - 1];
        required.* = size;
        if (caller_payload.len < size) return error.BufferTooSmall;
        const payload = caller_payload[0..size];
        @memcpy(payload, self.window(self.head)[0..size]);
        out.* = .{
            .sequence = slot.sequence,
            .dropped_before = slot.dropped_before,
            .layer = slot.layer,
            .scope_kind = slot.scope_kind,
            .scope_id = slot.scope_id,
            .operation_id = slot.operation_id,
            .primary_result = slot.primary_result,
            .secondary_result = slot.secondary_result,
            .secondary_count = slot.secondary_count,
            .flags = slot.flags,
            .operation = slot.view(payload, .operation),
            .primary_name = slot.view(payload, .primary_name),
            .primary_message = slot.view(payload, .primary_message),
            .secondary_name = slot.view(payload, .secondary_name),
            .secondary_message = slot.view(payload, .secondary_message),
        };
        self.head = foundation.ringIndex(self.head, 1, self.slots.len);
        self.len -= 1;
        return true;
    }
};
