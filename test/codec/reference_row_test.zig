//! Witness for `reference_row_laws`: the two codecs name one session row.
//!
//! Each case sends a reference as a call argument under one codec, reads it,
//! sends what was read under the other codec, and reads that. The row is the
//! table and the position, stated here without either codec.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;

const Table = enum { exports, imports, answers };

const Row = struct {
    table: Table,
    position: u64,

    fn of(reference: model.Reference) !Row {
        return switch (reference) {
            .near => |near| .{ .table = .exports, .position = near.export_position.int() },
            .far => |far| .{ .table = .imports, .position = far.import_position.int() },
            .promise => |promise| .{ .table = .answers, .position = promise.answer_position.int() },
            else => error.NoSessionRow,
        };
    }

    /// One peer's export is the other peer's import, at the same position.
    fn across(self: Row) Row {
        return .{ .position = self.position, .table = switch (self.table) {
            .exports => .imports,
            .imports => .exports,
            .answers => .answers,
        } };
    }
};

const codecs = [_]model.CodecId{ .syrup, .capnp };
const profiles = [_]model.CaptpVersion{ .v1_0, .next };
const positions = [_]u64{ 0, 1, 255, 1 << 32, std.math.maxInt(u64) };

/// What the receiver holds after the sender writes `reference` as the one
/// argument of a call.
fn carried(codec_id: model.CodecId, profile: model.CaptpVersion, reference: model.Reference) !model.Reference {
    const allocator = std.testing.allocator;
    var wire = try codec.dispatch.encodeMessageForProfile(codec_id, allocator, profile, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(1) },
        .args = &.{.{ .reference = reference }},
    } });
    defer wire.deinit();
    const body = try codec.dispatch.decodeBodyForProfile(codec_id, profile, wire.view());
    const message = try body.toOwned(allocator);
    defer model.freeMessage(allocator, message);
    // Near, far, and promise references own no memory, so the copy outlives
    // the message it came from.
    return message.deliver.args[0].reference;
}

fn sentReferences(position: u64) [5]model.Reference {
    return .{
        .{ .near = model.NearRef.object(position) },
        .{ .near = model.NearRef.promise(position) },
        .{ .far = model.FarRef.object(position) },
        .{ .far = model.FarRef.promise(position) },
        .{ .promise = .{ .answer_position = .from(position) } },
    };
}

test "a sent reference arrives as the same row seen from the other side, under both codecs" {
    for (profiles) |profile| for (positions) |position| for (sentReferences(position)) |sent| {
        const want = (try Row.of(sent)).across();
        for (codecs) |codec_id| {
            const got = try Row.of(try carried(codec_id, profile, sent));
            try std.testing.expectEqual(want, got);
        }
    };
}

test "sending a reference back under either codec returns the row" {
    for (profiles) |profile| for (positions) |position| for (sentReferences(position)) |sent| {
        const want = try Row.of(sent);
        for (codecs) |first| for (codecs) |second| {
            const there = try carried(first, profile, sent);
            const back = try carried(second, profile, there);
            try std.testing.expectEqual(want, try Row.of(back));
        };
    };
}

test "an offered export keeps object or promise under both codecs" {
    for (profiles) |profile| for (codecs) |codec_id| {
        const object = try carried(codec_id, profile, .{ .near = model.NearRef.object(7) });
        try std.testing.expectEqual(model.RefKind.object, object.far.kind);
        const promise = try carried(codec_id, profile, .{ .near = model.NearRef.promise(7) });
        try std.testing.expectEqual(model.RefKind.promise, promise.far.kind);
    };
}
