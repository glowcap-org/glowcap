//! ADR-0006: Slot-to-`model.Reference` projection is lossless against the real
//! syrup codec and the oracle corpus. No second Syrup encoder lives in `slot.zig`.

const std = @import("std");
const glowcap = @import("glowcap");
const protocol_oracle = @import("../oracle/protocol_oracle.zig");
const session_harness = @import("session_harness.zig");

const model = glowcap.ocapn.model;
const slot = glowcap.ocapn.session.slot;

test "slot projection through real syrup codec matches oracle corpus descriptors" {
    const allocator = std.testing.allocator;

    // Oracle fixtures (generate.rkt): resolve fulfill carrying each desc:*.
    // Fixture names are historical; bytes are the wire truth.
    const oracle_cases = [_]struct { []const u8, slot.Slot }{
        // `<…<desc:export 5+>>`, remote value → far on encode
        .{ "op_resolve_fulfill_far.bin", .{ .remote_value = 5 } },
        // `<…<desc:import-object 9+>>`, local value → near object on encode
        .{ "op_resolve_fulfill_near.bin", .{ .local_value = 9 } },
        // `<…<desc:answer 11+>>`, remote unresolved → promise/answer on encode
        .{ "op_resolve_fulfill_promise.bin", .{ .remote_unresolved = 11 } },
        // `<…<desc:import-promise 99+>>`, local unresolved → near promise on encode
        .{ "op_resolve_fulfill_import_promise.bin", .{ .local_unresolved = 99 } },
    };

    try std.testing.expect(slot.toReference(.{ .broken = .{ .mint = .local, .position = 7 } }) == null);

    for (oracle_cases) |case| {
        const fixture = protocol_oracle.fixtureByName(case[0]).?;
        const reference = slot.toReference(case[1]).?;
        const encoded = try session_harness.encodeFulfillRef(allocator, reference);
        defer allocator.free(encoded);
        try std.testing.expectEqualStrings(fixture.bytes(), encoded);
    }
}

test "impossible product cells are not constructible — sum only exposes legal arms" {
    const info = @typeInfo(slot.Slot);
    try std.testing.expect(info == .@"union");
    try std.testing.expectEqual(@as(usize, 5), info.@"union".field_names.len);
}

test "Slot never stores a wire descriptor or kind tag — projection only" {
    // ADR-0006 acceptance: descriptor is computed, never a field on the cell.
    comptime {
        const fields = @typeInfo(slot.Slot).@"union".field_names;
        for (fields) |field_name| {
            if (std.mem.eql(u8, field_name, "kind") or
                std.mem.eql(u8, field_name, "descriptor") or
                std.mem.eql(u8, field_name, "wire_descriptor") or
                std.mem.find(u8, field_name, "desc") != null)
            {
                @compileError("Slot must not store a wire descriptor/kind field; project via toReference");
            }
        }
    }
    _ = slot.toReference(.{ .local_value = 1 });
}

test "slot fulfill and break are one transition path preserving mint" {
    const local = slot.Slot{ .local_unresolved = 3 };
    const remote = slot.Slot{ .remote_unresolved = 11 };

    try std.testing.expectEqual(slot.Slot{ .local_value = 3 }, try slot.fulfill(local));
    try std.testing.expectEqual(slot.Slot{ .remote_value = 11 }, try slot.fulfill(remote));
    try std.testing.expectEqual(slot.Slot{ .broken = .{ .mint = .local, .position = 3 } }, try slot.breakSlot(local));
    try std.testing.expectEqual(slot.Slot{ .broken = .{ .mint = .remote, .position = 11 } }, try slot.breakSlot(remote));

    try std.testing.expectError(error.NotUnresolved, slot.fulfill(.{ .local_value = 3 }));
    try std.testing.expectError(error.NotUnresolved, slot.breakSlot(.{ .remote_value = 11 }));
    try std.testing.expectEqual(slot.Mint.local, slot.mintOf(local));
    try std.testing.expectEqual(slot.Mint.remote, slot.mintOf(remote));
}
