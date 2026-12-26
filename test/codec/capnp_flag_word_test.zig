//! A Cap'n Proto frame says some things twice: a deliver flags the resolver
//! its pointer holds, and a locator's flag word has one bit that means
//! anything. A frame whose two statements disagree is refused, so each
//! message has one form on the wire.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const capnp = glowcap.ocapn.codec.capnp;
const wire = capnp.wire;

const Word = struct {
    bytes: []u8,
    index: usize,

    fn slot(self: Word) *[wire.word_bytes]u8 {
        // One header word precedes the segment.
        return self.bytes[(self.index + 1) * wire.word_bytes ..][0..wire.word_bytes];
    }

    fn get(self: Word) u64 {
        return std.mem.readInt(u64, self.slot(), .little);
    }

    fn set(self: Word, value: u64) void {
        std.mem.writeInt(u64, self.slot(), value, .little);
    }
};

fn expectRefused(bytes: []const u8) !void {
    try std.testing.expectError(error.MalformedFrame, capnp.decodeBody(.{ .bytes = bytes, .shape = .word }));
}

test "a deliver whose resolver flag and resolver pointer disagree is refused" {
    const allocator = std.testing.allocator;
    var frame = try capnp.encodeMessage(allocator, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(7) },
        .args = &.{},
        .answer = .from(3),
        .resolve_me_desc = .{ .near = model.NearRef.object(5) },
    } });
    defer frame.deinit();
    const resolver_pointer = 2;
    const resolver_flag: u64 = 1 << @bitOffsetOf(capnp.layout.DeliverFlags, "has_resolve_me");

    // The flag is set and the pointer is null.
    {
        const bytes = try allocator.dupe(u8, frame.bytes());
        defer allocator.free(bytes);
        const body = (try capnp.decodeMessageView(.{ .bytes = bytes, .shape = .word })).body;
        (Word{ .bytes = bytes, .index = body.data_idx + body.data_words + resolver_pointer }).set(0);
        try expectRefused(bytes);
    }
    // The pointer holds a resolver and the flag is clear.
    {
        const bytes = try allocator.dupe(u8, frame.bytes());
        defer allocator.free(bytes);
        const body = (try capnp.decodeMessageView(.{ .bytes = bytes, .shape = .word })).body;
        const flags: Word = .{ .bytes = bytes, .index = body.data_idx };
        flags.set(flags.get() & ~resolver_flag);
        try expectRefused(bytes);
    }
}

test "a locator flag word with a bit past the empty-hints bit is refused" {
    const allocator = std.testing.allocator;
    var frame = try capnp.encodeMessage(allocator, .{ .start_session = .{
        .captp_version = .v1_0,
        .session_pubkey = .{ .bytes = &(@as([32]u8, @splat(0x11))) },
        .acceptable_location = .{ .transport = "tcp", .designator = "127.0.0.1:9000" },
        .acceptable_location_sig = .{ .bytes = &(@as([64]u8, @splat(0x22))) },
    } });
    defer frame.deinit();
    const bytes = try allocator.dupe(u8, frame.bytes());
    defer allocator.free(bytes);
    const view = try capnp.decodeMessageView(.{ .bytes = bytes, .shape = .word });
    const locator = (try view.reader.followStruct(view.body, 2)) orelse return error.TestUnexpectedResult;
    const flags: Word = .{ .bytes = bytes, .index = locator.data_idx };
    _ = try capnp.decodeBody(.{ .bytes = bytes, .shape = .word });
    flags.set(flags.get() | 2);
    try expectRefused(bytes);
}

test "a deliver that asks for no answer and still names one is refused" {
    const allocator = std.testing.allocator;
    var frame = try capnp.encodeMessage(allocator, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(7) },
        .args = &.{},
        .answer = null,
        .resolve_me_desc = null,
    } });
    defer frame.deinit();
    const bytes = try allocator.dupe(u8, frame.bytes());
    defer allocator.free(bytes);
    const view = try capnp.decodeMessageView(.{ .bytes = bytes, .shape = .word });
    _ = try capnp.decodeBody(.{ .bytes = bytes, .shape = .word });
    const answer: Word = .{ .bytes = bytes, .index = view.body.data_idx + 1 };
    answer.set(3);
    try expectRefused(bytes);
}

test "the flag bit on a value that has no use for it is refused" {
    const allocator = std.testing.allocator;
    var frame = try capnp.encodeMessage(allocator, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(7) },
        .args = &.{.{ .integer = 5 }},
        .answer = null,
        .resolve_me_desc = null,
    } });
    defer frame.deinit();
    const bytes = try allocator.dupe(u8, frame.bytes());
    defer allocator.free(bytes);
    _ = try capnp.decodeBody(.{ .bytes = bytes, .shape = .word });
    // The envelope follows the root pointer, and its first word is the
    // message kind, which carries no flag on any arm.
    const kind: Word = .{ .bytes = bytes, .index = 1 };
    try std.testing.expectEqual(@as(u64, @backingInt(capnp.layout.Kind.deliver)), kind.get());
    kind.set(kind.get() | capnp.layout.data0_flag);
    try expectRefused(bytes);
}
