//! The Cap'n Proto encoder over a borrowed body: a decoded frame re-encodes
//! through `encodeBodyForProfile` to the bytes its owned source produced,
//! including a word run, a set, a struct, a signed give and receive, and a
//! hinted sturdyref, and a body decoded from Syrup (whose signatures arrive
//! in halves) encodes on Cap'n Proto as its owned copy does. A list a
//! caller lends as a run of words encodes on both codecs as its owned list.
const std = @import("std");
const glowcap = @import("glowcap");
const model = glowcap.ocapn.model;
const capnp = glowcap.ocapn.codec.capnp;
const syrup = glowcap.ocapn.codec.syrup;
const view_round_trip = @import("../support/view_round_trip.zig");
const handoff_fixtures = @import("../support/handoff_fixtures.zig");

test "decoded argument arms re-encode from their views byte for byte" {
    const samples = [_]model.Argument{ .{ .integer = 100 }, .{ .integer = -200 }, .{ .integer = 1 << 40 } };
    const members = [_]model.Argument{ .{ .integer = 3 }, .{ .string = "one" }, .{ .boolean = false } };
    const entries = [_]model.StructEntry{
        .{ .key = "b", .value = .{ .integer = 2 } },
        .{ .key = "a", .value = .{ .list = &samples } },
    };
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .list = &samples });
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .list = &members });
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .list = &.{} });
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .set = &members });
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .@"struct" = &entries });
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .tagged = .{ .tag = "t", .value = &samples } });
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .keyword = "kw" });
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .@"error" = .{ .message = "why" } });
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .big_integer = .{ .negative = true, .digits = "123456789012345678901234567890" } });
}

test "decoded signed give, receive, and hinted sturdyref re-encode from their views" {
    var give: model.Handoff = .{ .give = handoff_fixtures.give() };
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .handoff = &give });
    var receive: model.Handoff = .{ .receive = handoff_fixtures.receive() };
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .handoff = &receive });

    const hints = [_]model.HintEntry{
        .{ .name = "relay", .value = .{ .string = "relay.example" } },
        .{ .name = "ttl", .value = .{ .integer = 30 } },
    };
    const sturdy: model.SturdyRef = .{
        .peer = .{ .transport = "tcp", .designator = "exporter.example", .hints = .{ .entries = &hints } },
        .swissnum = "swiss-number",
    };
    try view_round_trip.expectArgumentViewRoundTrip(capnp, .{ .reference = .{ .sturdy = &sturdy } });
}

test "decoded gc and start-session bodies re-encode from their views" {
    const allocator = std.testing.allocator;
    const pubkey: [32]u8 = @splat(0xaa);
    const sig: [64]u8 = @splat(0xcc);
    const positions = [_]u64{ 5, 6, 7 };
    const deltas = [_]u64{ 1, 1, 2 };
    for ([_]model.Message{
        .{ .gc_export = .{ .positions = &positions, .deltas = &deltas } },
        .{ .gc_answer = .{ .positions = &positions } },
        .{ .start_session = .{
            .captp_version = .v1_0,
            .session_pubkey = .{ .bytes = &pubkey },
            .acceptable_location = .{ .transport = "memory", .designator = "exporter" },
            .acceptable_location_sig = .{ .bytes = &sig },
        } },
        .{ .abort = .{ .kind = .protocol_error, .message = "bye" } },
    }) |message| {
        var frame = try capnp.encodeMessageForProfile(allocator, .v1_0, message);
        defer frame.deinit();
        const body = try capnp.decodeBodyForProfile(.v1_0, frame.view());
        var again = try capnp.encodeBodyForProfile(allocator, .v1_0, &body, null);
        defer again.deinit();
        try std.testing.expectEqualSlices(u8, frame.bytes(), again.bytes());
    }
}

test "a body decoded from Syrup encodes on Cap'n Proto as its owned copy does" {
    const allocator = std.testing.allocator;
    var give: model.Handoff = .{ .give = handoff_fixtures.give() };
    const samples = [_]model.Argument{ .{ .integer = 1 }, .{ .integer = 2 } };
    const args = [_]model.Argument{ .{ .symbol = "deposit" }, .{ .handoff = &give }, .{ .list = &samples } };
    var syrup_frame = try syrup.encodeMessageForProfile(allocator, .v1_0, .{ .deliver = .{
        .target = .{ .promise = .{ .answer_position = .from(3) } },
        .args = &args,
        .answer = .from(9),
    } });
    defer syrup_frame.deinit();

    const body = try syrup.decodeBodyForProfile(.v1_0, syrup_frame.view());
    var via_view = try capnp.encodeBodyForProfile(allocator, .v1_0, &body, null);
    defer via_view.deinit();
    const owned = try body.toOwned(allocator);
    defer model.freeMessage(allocator, owned);
    var via_owned = try capnp.encodeMessageForProfile(allocator, .v1_0, owned);
    defer via_owned.deinit();
    try std.testing.expectEqualSlices(u8, via_owned.bytes(), via_view.bytes());
}

test "malformed text refuses the encode on a borrowed body as on an owned one" {
    const allocator = std.testing.allocator;
    const args = [_]model.Argument{ .{ .symbol = "deposit" }, .{ .string = "\xff\xfe" } };
    const message: model.Message = .{ .deliver = .{
        .target = .{ .promise = .{ .answer_position = .from(3) } },
        .args = &args,
        .answer = .from(9),
    } };
    try std.testing.expectError(error.UnsupportedArgument, capnp.encodeMessageForProfile(allocator, .v1_0, message));
    const body = model.view.Body.fromOwned(&message);
    try std.testing.expectError(error.UnsupportedArgument, capnp.encodeBodyForProfile(allocator, .v1_0, &body, null));
}

test "a list lent as a run of words encodes on both codecs as its owned list does" {
    const allocator = std.testing.allocator;
    const words = [_]i64{ 100_000, -7, 1 << 40, 0, std.math.minInt(i64), std.math.maxInt(i64) };
    var owned_samples: [words.len]model.Argument = undefined;
    // Run bytes are little-endian even on a big-endian host, and a borrowed
    // frame need not align them for native loads.
    var storage: [1 + words.len * 8]u8 align(8) = undefined;
    const run = storage[1..];
    for (words, &owned_samples, 0..) |word, *item, i| {
        item.* = .{ .integer = word };
        std.mem.writeInt(i64, run[i * 8 ..][0..8], word, .little);
    }
    for (0..words.len + 1) |count| {
        const owned_args = [_]model.Argument{ .{ .symbol = "report" }, .{ .list = owned_samples[0..count] } };
        const message: model.Message = .{ .deliver = .{
            .target = .{ .promise = .{ .answer_position = .from(3) } },
            .args = &owned_args,
            .answer = .from(9),
        } };
        const lent = [_]model.view.Argument{ .{ .symbol = "report" }, .{ .list = .fromRun(run[0 .. count * 8]) } };
        var body = model.view.Body.fromOwned(&message);
        body.deliver.args = .fromViews(&lent);

        var capnp_owned = try capnp.encodeMessageForProfile(allocator, .v1_0, message);
        defer capnp_owned.deinit();
        var capnp_lent = try capnp.encodeBodyForProfile(allocator, .v1_0, &body, null);
        defer capnp_lent.deinit();
        try std.testing.expectEqualSlices(u8, capnp_owned.bytes(), capnp_lent.bytes());

        var syrup_owned = try syrup.encodeMessageForProfile(allocator, .v1_0, message);
        defer syrup_owned.deinit();
        var syrup_lent = try syrup.encodeBodyForProfile(allocator, .v1_0, &body, null);
        defer syrup_lent.deinit();
        try std.testing.expectEqualSlices(u8, syrup_owned.bytes(), syrup_lent.bytes());
    }
}

test "a signed give keeps the bytes its gifter signed across a Cap'n Proto frame" {
    const allocator = std.testing.allocator;

    // The exporter's location carries a hint whose value is a list, a shape
    // the hint grammar skips. The gifter signed over it all the same.
    const location = "<10'ocapn-peer3'tcp4\"host{5\"extra[1+2+]}>";
    const record = try glowcap.ocapn.codec.signed.giveRecordRawLocation(
        allocator,
        &@as([32]u8, @splat(0x01)),
        location,
        &@as([32]u8, @splat(0x02)),
        &@as([32]u8, @splat(0x03)),
        &@as([32]u8, @splat(0x04)),
    );
    defer allocator.free(record);
    const envelope = try glowcap.ocapn.codec.signed.wrapGive(allocator, record, &@as([64]u8, @splat(0x05)));
    defer allocator.free(envelope);
    const give = try glowcap.ocapn.codec.signed.decodeGiveOwned(allocator, envelope);
    defer model.freeHandoffGive(allocator, give);

    var handoff: model.Handoff = .{ .give = give };
    const args = [_]model.Argument{.{ .handoff = &handoff }};
    var frame = try capnp.encodeMessage(allocator, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(1) },
        .args = &args,
    } });
    defer frame.deinit();

    const body = try capnp.decodeBody(frame.view());
    var it = body.deliver.args.iterator();
    const carried = (try it.next()).?.handoff;
    const signed = try glowcap.ocapn.codec.signed.giveViewBytes(allocator, (try carried.project()).give);
    defer allocator.free(signed);
    try std.testing.expectEqualSlices(u8, record, signed);
}
