//! The contract checks name the first operation an engine or backend lacks.
const std = @import("std");
const core = @import("fixture.zig").core;

test "loam engine check names the first absent operation" {
    const Whole = struct {
        pub const ReadTransaction = struct {
            pub fn get() void {}
            pub fn next() void {}
            pub fn end() void {}
        };
        pub const WriteTransaction = struct {
            pub fn get() void {}
            pub fn next() void {}
            pub fn put() void {}
            pub fn commit() void {}
            pub fn abort() void {}
        };
        pub fn beginRead() void {}
        pub fn beginWrite() void {}
        pub fn readerCapacity() void {}
        pub fn sizeAccount() void {}
    };
    try std.testing.expectEqualStrings("write transaction lacks remove", core.backend.missingOperation(Whole).?);
    try std.testing.expectEqualStrings("engine lacks beginRead", core.backend.missingOperation(struct {}).?);
    try std.testing.expectEqualStrings("engine lacks readerCapacity", core.backend.missingOperation(struct {
        pub fn beginRead() void {}
        pub fn beginWrite() void {}
    }).?);
}

test "loam backend check names the first absent operation" {
    const Partial = struct {
        pub fn read() void {}
        pub fn commit() void {}
        pub fn recover() void {}
    };
    try std.testing.expectEqualStrings("backend lacks lookup", core.backend.missingBackendOperation(Partial).?);
}

test "loam recovery classifies real tickets at the revision boundaries" {
    const last = std.math.maxInt(u64);
    const Case = struct {
        ticket_revision: u64 = 1,
        ticket_sequence: u64 = 2,
        revision: u64 = 2,
        sequence: u64 = 2,
        store: u128 = 1,
        incarnation: u64 = 1,
        expected: enum { committed, unchanged, stale, refused },
    };
    // The recovery laws cover arbitrary stamps. Exercise both identity
    // fields, the outcome branches, and the checked increment in u64.
    const cases = [_]Case{
        .{ .expected = .committed },
        .{ .store = 2, .expected = .stale },
        .{ .incarnation = 2, .expected = .stale },
        .{ .revision = 1, .ticket_sequence = 3, .expected = .unchanged },
        .{ .revision = 1, .expected = .refused },
        .{ .revision = 1, .sequence = 3, .expected = .refused },
        .{ .sequence = 1, .expected = .refused },
        .{ .sequence = 3, .expected = .refused },
        .{ .revision = 3, .expected = .refused },
        .{ .ticket_revision = last - 1, .revision = last, .expected = .committed },
        .{ .ticket_revision = last, .revision = last, .ticket_sequence = 3, .expected = .unchanged },
        .{ .ticket_revision = last, .revision = 0, .expected = .refused },
    };

    for (cases) |case| {
        const batch: core.Batch = .{
            .ticket = .{
                .store = @fromBackingInt(1),
                .incarnation = 1,
                .sequence = case.ticket_sequence,
                .revision = case.ticket_revision,
            },
            .changes = &.{},
            .limits = .{},
            .schemas = &.{},
        };
        const current: core.Metadata = .{
            .store = @fromBackingInt(case.store),
            .incarnation = case.incarnation,
            .last_sequence = case.sequence,
            .revision = case.revision,
            .objects = 3,
        };
        const receipt: core.Committed = .{ .metadata = current };
        const result = batch.resolve(receipt);
        switch (case.expected) {
            .committed => try std.testing.expectEqualDeep(core.Resolution{ .committed = receipt }, try result),
            .unchanged => try std.testing.expectEqual(core.Resolution.unchanged, try result),
            .stale => try std.testing.expectError(error.StaleWriter, result),
            .refused => try std.testing.expectError(error.RecoveryRequired, result),
        }
    }
}
