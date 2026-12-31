//! One endpoint's bounded sequence space survives receipt eviction and restart.
const std = @import("std");
const loam = @import("loam_records");
const s = @import("syrup").RecordSyntax;
const fields = @import("fields.zig");

pub const RetryWindow = struct {
    next: u64 = 1,
    count: u8 = 0,
    receipts: [capacity]loam.ObjectId = undefined,
    pub const capacity = 8;

    pub fn validate(self: RetryWindow) !void {
        if (self.count > capacity or self.next <= self.count or self.next > std.math.maxInt(i64)) return error.InvalidRecord;
    }

    /// Null is the next operation. A retained sequence names its exact receipt.
    /// The persisted floor refuses expired requests rather than reminting them.
    pub fn lookup(self: RetryWindow, sequence: u64) !?loam.ObjectId {
        try self.validate();
        if (sequence == 0 or sequence > self.next) return error.OperationOutOfOrder;
        const floor = self.next - self.count;
        if (sequence < floor) return error.ReceiptExpired;
        if (sequence == self.next) {
            if (self.next == std.math.maxInt(i64)) return error.SequenceExhausted;
            return null;
        }
        return self.receipts[@intCast(sequence - floor)];
    }

    /// Returns the receipt a full window pushed out. Its writer stages that
    /// receipt's deletion in the same batch.
    pub fn append(self: *RetryWindow, receipt: loam.ObjectId) !?loam.ObjectId {
        _ = try self.lookup(self.next);
        var pushed_out: ?loam.ObjectId = null;
        if (self.count == capacity) {
            pushed_out = self.receipts[0];
            @memmove(self.receipts[0 .. capacity - 1], self.receipts[1..capacity]);
            self.count -= 1;
        }
        self.receipts[self.count] = receipt;
        self.count += 1;
        self.next += 1;
        return pushed_out;
    }

    pub fn write(self: RetryWindow, sink: anytype) !void {
        try s.writePositiveInt(sink, self.next);
        try s.writePositiveInt(sink, self.count);
    }

    pub fn read(bytes: []const u8, cursor: *usize, edges: *loam.EdgeIterator, store: loam.StoreId) !RetryWindow {
        var result: RetryWindow = .{ .next = try s.readPositiveInt(bytes, cursor) };
        result.count = std.math.cast(u8, try s.readPositiveInt(bytes, cursor)) orelse return error.InvalidRecord;
        try result.validate();
        for (result.receipts[0..result.count]) |*id| id.* = try fields.readEdge(edges, store);
        return result;
    }
};
