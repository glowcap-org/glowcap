//! Duplicate set elements and struct keys refused pre-commit on every walk
//! shape, inbound on both codecs' spines, outbound before encode, and the
//! comparison bound refusing a wide equal-hashed pair instead of grinding
//! through it.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;
const syrup = glowcap.ocapn.codec.syrup;
const capnp = glowcap.ocapn.codec.capnp;

const harness = @import("session_harness.zig");
const startSessionMessage = harness.startSessionMessage;
const startSessionMessageWithKey = harness.startSessionMessageWithKey;

test "distinct nested hash collisions preserve checkpoint mapping after sorting on both codecs" {
    const allocator = std.testing.allocator;
    const identity: [13]u8 = @splat('a');
    // The members are lists, read once each, so their hashes charge nothing.
    var hash_budget = model.equality.CompareBudget.init(0);
    var references: [12]model.SturdyRef = undefined;
    var nested: [12][65]model.Argument = undefined;
    var elements: [14]model.Argument = undefined;
    // Unrelated hashes surround a spilled collision run. Each nested member
    // differs only by its sturdyref's transport/designator split: the hash
    // concatenates those bytes, while equality compares the fields separately.
    elements[0] = .{ .integer = 99 };
    elements[13] = .{ .boolean = false };
    for (&nested, &references, 0..) |*values, *reference, index| {
        for (values[0..64], 0..) |*value, i| value.* = .{ .integer = @intCast(i) };
        reference.* = .{ .peer = .{
            .transport = identity[0 .. index + 1],
            .designator = identity[index + 1 ..],
        }, .swissnum = "name" };
        values[64] = .{ .reference = .{ .sturdy = reference } };
        elements[index + 1] = .{ .list = values };
        if (index > 0) try std.testing.expectEqual(
            try model.equality.argumentHash(elements[1], &hash_budget),
            try model.equality.argumentHash(elements[index + 1], &hash_budget),
        );
    }
    const args = [_]model.Argument{.{ .set = &elements }};
    for ([_]model.CodecId{ .syrup, .capnp }) |encoding| {
        var frame = try glowcap.ocapn.codec.dispatch.encodeMessageForProfile(encoding, allocator, .v1_0, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(7) },
            .args = &args,
        } });
        defer frame.deinit();
        const body = try glowcap.ocapn.codec.dispatch.decodeBodyForProfile(encoding, .v1_0, frame.view());
        var state = session.Session.init(allocator);
        defer state.deinit();
        try state.registerExport(.from(7));
        try state.recordRecvView(body);
    }
    // The same spilled run must still refuse a duplicate on both model shapes.
    elements[12] = elements[1];
    const duplicate: model.Message = .{ .deliver = .{
        .target = .{ .near = model.NearRef.object(7) },
        .args = &args,
    } };
    var state = session.Session.init(allocator);
    defer state.deinit();
    try state.registerExport(.from(7));
    try std.testing.expectError(error.DuplicateSetElement, state.recordRecv(duplicate));
    try std.testing.expectError(error.DuplicateSetElement, state.recordRecvView(model.view.Body.fromOwned(&duplicate)));
}

test "an inbound set carrying two Equal elements is refused on both walk shapes" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();
    try s.registerExport(.from(7));

    // Owned walk: the duplicate is refused in validate, before apply mutates.
    var dup_elements = [_]model.Argument{ .{ .integer = 4 }, .{ .string = "mid" }, .{ .integer = 4 } };
    var dup_args = [_]model.Argument{.{ .set = &dup_elements }};
    const dup_deliver = model.Message{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &dup_args,
        .answer = null,
    } };
    try std.testing.expectError(session.Error.DuplicateSetElement, s.recordRecv(dup_deliver));

    // Borrowed walk: the view projection of the same message is refused
    // identically, so neither dispatch path admits what the other refuses.
    try std.testing.expectError(session.Error.DuplicateSetElement, s.recordRecvView(model.view.Body.fromOwned(&dup_deliver)));

    // Two inner sets spelling one member in different element order are Equal
    // (set equality is order-independent), so the outer set still carries a
    // duplicate, this pins the hash's commutative combine to the equality it
    // serves.
    var inner_a = [_]model.Argument{ .{ .integer = 1 }, .{ .integer = 2 } };
    var inner_b = [_]model.Argument{ .{ .integer = 2 }, .{ .integer = 1 } };
    var nested_elements = [_]model.Argument{ .{ .set = &inner_a }, .{ .set = &inner_b } };
    var nested_args = [_]model.Argument{.{ .set = &nested_elements }};
    try std.testing.expectError(session.Error.DuplicateSetElement, s.recordRecv(.{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &nested_args,
        .answer = null,
    } }));

    // Distinct elements are admitted.
    var ok_elements = [_]model.Argument{ .{ .integer = 4 }, .{ .integer = 5 } };
    var ok_args = [_]model.Argument{.{ .set = &ok_elements }};
    try s.recordRecv(.{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &ok_args,
        .answer = null,
    } });
}

test "a Cap'n Proto set with duplicate elements is refused on the session inbound spine" {
    // Cap'n Proto decode admits sets without uniqueness (unlike Syrup). The
    // session walk is the codec-neutral backstop. Craft the untrusted frame by
    // encoding a list of two equal strings (legal), then flipping that
    // argument's ArgKind discriminant to set, the same patch pattern as the
    // duplicate-key struct cases in `test/codec/capnp_test.zig`. Strings,
    // because a list of integers rides as a word run, which is no set form.
    const allocator = std.testing.allocator;
    const ArgKind = capnp.layout.ArgKind;

    const dup = [_]model.Argument{ .{ .string = "four" }, .{ .string = "four" } };
    const list_args = [_]model.Argument{.{ .list = &dup }};
    var list_frame = try capnp.encodeMessage(allocator, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(7) },
        .args = &list_args,
        .answer = null,
        .resolve_me_desc = null,
    } });
    defer list_frame.deinit();

    const buf = try allocator.dupe(u8, list_frame.bytes());
    defer allocator.free(buf);
    const words = std.mem.bytesAsSlice(u64, buf);
    // One bare list ArgKind on this frame: the outer deliver argument's data
    // word (no flag bits). Cap'n Proto list *pointers* can also put 8 in the
    // truncated low 16 bits, so match the whole word.
    var flipped: usize = 0;
    for (words) |*w| {
        if (w.* == @backingInt(ArgKind.list)) {
            w.* = @backingInt(ArgKind.set);
            flipped += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), flipped);
    const view = glowcap.foundation.FrameView{ .bytes = buf, .shape = .word };

    // Decode admits the set (no uniqueness at Cap'n Proto parse).
    const body = try capnp.decodeBody(view);
    try std.testing.expect(body == .deliver);
    const arg0 = try body.deliver.args.at(0);
    try std.testing.expect(arg0 == .set);
    try std.testing.expectEqual(@as(usize, 2), try arg0.set.len());

    // Session refuse on the same borrowed path Peer.recvBorrowed uses after
    // decode, DuplicateSetElement, not a codec MalformedFrame.
    var s = session.Session.init(allocator);
    defer s.deinit();
    try s.registerExport(.from(7));
    try std.testing.expectError(session.Error.DuplicateSetElement, s.recordRecvView(body));
}

test "a wide equal-hashed set pair is refused by the comparison bound, not ground through" {
    const allocator = std.testing.allocator;

    // Two spellings of one wide set: the same members, in opposite order. Set
    // equality is multiset equality, so confirming this pair costs work
    // quadratic in the width, and the commutative set hash puts the pair in
    // one hash run so the fold actually confirms it. That is the shape a
    // partner buys with a single frame, and the elements here are distinct, so
    // the inner folds themselves spend nothing.
    const wide = 256;
    var forward: [wide]model.Argument = undefined;
    var backward: [wide]model.Argument = undefined;
    for (0..wide) |i| {
        forward[i] = .{ .integer = @intCast(i) };
        backward[i] = .{ .integer = @intCast(wide - 1 - i) };
    }
    var outer = [_]model.Argument{ .{ .set = &forward }, .{ .set = &backward } };
    var args = [_]model.Argument{.{ .set = &outer }};
    const deliver = model.Message{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &args,
        .answer = null,
    } };

    // Under the default bound the work stops early and loud.
    var bounded = session.Session.init(allocator);
    defer bounded.deinit();
    try bounded.registerExport(.from(7));
    try std.testing.expectError(
        session.Error.CompareBudgetExhausted,
        bounded.recordRecvView(model.view.Body.fromOwned(&deliver)),
    );

    // Given room to finish, the same pair really is Equal: the bound refuses a
    // frame this session would otherwise have refused anyway, only sooner. So
    // the early refusal is the budget doing its job, not a wrong comparison.
    var generous = session.Session.initWith(allocator, .{ .limits = .{ .max_compare_visits = 1 << 24 } });
    defer generous.deinit();
    try generous.registerExport(.from(7));
    try std.testing.expectError(
        session.Error.DuplicateSetElement,
        generous.recordRecvView(model.view.Body.fromOwned(&deliver)),
    );

    // A narrow pair stays under the bound, so the budget cannot false-fire on
    // the ordinary duplicate refusal this fold exists for.
    var narrow_a = [_]model.Argument{ .{ .integer = 1 }, .{ .integer = 2 } };
    var narrow_b = [_]model.Argument{ .{ .integer = 2 }, .{ .integer = 1 } };
    var narrow_outer = [_]model.Argument{ .{ .set = &narrow_a }, .{ .set = &narrow_b } };
    var narrow_args = [_]model.Argument{.{ .set = &narrow_outer }};
    const narrow_deliver = model.Message{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &narrow_args,
        .answer = null,
    } };
    var narrow = session.Session.init(allocator);
    defer narrow.deinit();
    try narrow.registerExport(.from(7));
    try std.testing.expectError(
        session.Error.DuplicateSetElement,
        narrow.recordRecvView(model.view.Body.fromOwned(&narrow_deliver)),
    );
}

test "sets nested inside sets spend the comparison bound on their repeated hashing" {
    const allocator = std.testing.allocator;

    // One wide set wrapped in a chain of sets. Each wrapping set hashes its
    // members to group them, and hashing the member that holds the chain reads
    // the wide set again. Every element is distinct, so no comparison runs: the
    // only repeated work is that hashing, once per wrapping set.
    const wide = 2048;
    const wraps = 40;
    var innermost: [wide]model.Argument = undefined;
    for (&innermost, 0..) |*element, i| element.* = .{ .integer = @intCast(i) };
    var levels: [wraps][2]model.Argument = undefined;
    var chain: model.Argument = .{ .set = &innermost };
    for (&levels, 0..) |*level, i| {
        level.* = .{ chain, .{ .integer = @intCast(i) } };
        chain = .{ .set = level };
    }
    var args = [_]model.Argument{chain};
    const deliver = model.Message{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &args,
        .answer = null,
    } };

    var bounded = session.Session.init(allocator);
    defer bounded.deinit();
    try bounded.registerExport(.from(7));
    try std.testing.expect(wide * (wraps - 1) > bounded.limits.max_compare_visits);
    try std.testing.expectError(
        session.Error.CompareBudgetExhausted,
        bounded.recordRecvView(model.view.Body.fromOwned(&deliver)),
    );

    // The value itself is sound, so a session that allows the work admits it.
    var generous = session.Session.initWith(allocator, .{ .limits = .{ .max_compare_visits = 1 << 24 } });
    defer generous.deinit();
    try generous.registerExport(.from(7));
    try generous.recordRecvView(model.view.Body.fromOwned(&deliver));

    // A set of sets charges one visit per inner element, so ordinary nesting
    // stays far inside the default bound.
    var small: [16][16]model.Argument = undefined;
    var members: [16]model.Argument = undefined;
    for (&small, &members, 0..) |*set, *member, i| {
        for (set, 0..) |*element, j| element.* = .{ .integer = @intCast(i * 16 + j) };
        member.* = .{ .set = set };
    }
    var small_args = [_]model.Argument{.{ .set = &members }};
    var tight = session.Session.initWith(allocator, .{ .limits = .{ .max_compare_visits = 16 * 16 } });
    defer tight.deinit();
    try tight.registerExport(.from(7));
    try tight.recordRecvView(model.view.Body.fromOwned(&model.Message{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &small_args,
        .answer = null,
    } }));
}

test "a sent duplicate set element or struct key is refused pre-commit, not at encode" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();
    try s.registerImport(.from(7));

    // The encoders refuse both duplicates too (ADR-0001), but an encode-time
    // refusal fires in `step`, after send-side export accounting committed wire-delta
    // retains for a frame that never ships. `validateSend` refuses first, so
    // nothing commits: no outbound answer row is minted for the refused sends.
    var dup_elements = [_]model.Argument{ .{ .integer = 4 }, .{ .string = "mid" }, .{ .integer = 4 } };
    var dup_args = [_]model.Argument{.{ .set = &dup_elements }};
    try std.testing.expectError(session.Error.DuplicateSetElement, s.recordSend(.{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(7) } },
        .args = &dup_args,
        .answer = .from(41),
    } }));
    try std.testing.expect(s.outboundAnswer(.from(41)) == null);

    var dup_entries = [_]model.StructEntry{
        .{ .key = "alpha", .value = .{ .integer = 1 } },
        .{ .key = "alpha", .value = .{ .integer = 2 } },
    };
    var struct_args = [_]model.Argument{.{ .@"struct" = &dup_entries }};
    try std.testing.expectError(session.Error.DuplicateStructKey, s.recordSend(.{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(7) } },
        .args = &struct_args,
        .answer = .from(42),
    } }));
    try std.testing.expect(s.outboundAnswer(.from(42)) == null);

    // Distinct keys and elements still send.
    var ok_entries = [_]model.StructEntry{
        .{ .key = "alpha", .value = .{ .integer = 1 } },
        .{ .key = "beta", .value = .{ .integer = 2 } },
    };
    var ok_args = [_]model.Argument{.{ .@"struct" = &ok_entries }};
    try s.recordSend(.{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(7) } },
        .args = &ok_args,
        .answer = .from(43),
    } });
    try std.testing.expect(s.outboundAnswer(.from(43)) != null);
}

test "a set naming one table row twice is refused whatever kinds the wire claims" {
    // A reference is the row at its position. The object or promise kind is
    // a peer's claim, and Cap'n Proto carries it as a bit on every
    // descriptor, so two claims about one position are still one member.
    // Each frame goes through the codec's own encode and decode.
    const allocator = std.testing.allocator;
    const Case = struct { codec: model.CodecId, members: [2]model.Reference };
    // The sender's view: `near` names its own export, `far` the receiver's.
    const own_export = [2]model.Reference{ .{ .near = model.NearRef.object(9) }, .{ .near = model.NearRef.promise(9) } };
    const partner_export = [2]model.Reference{ .{ .far = model.FarRef.object(8) }, .{ .far = model.FarRef.promise(8) } };
    const cases = [_]Case{
        .{ .codec = .syrup, .members = own_export },
        .{ .codec = .capnp, .members = own_export },
        // Syrup's `desc:export` has no kind to disagree on, so only Cap'n
        // Proto can spell two kinds for the receiver's own export.
        .{ .codec = .capnp, .members = partner_export },
    };
    for (cases) |case| {
        var s = session.Session.init(allocator);
        defer s.deinit();
        try s.registerExport(.from(7));
        try s.registerExport(.from(8));
        var members = [_]model.Argument{ .{ .reference = case.members[0] }, .{ .reference = case.members[1] } };
        var args = [_]model.Argument{.{ .set = &members }};
        var wire = try glowcap.ocapn.codec.dispatch.encodeMessageForProfile(case.codec, allocator, .next, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(7) },
            .args = &args,
            .answer = null,
        } });
        defer wire.deinit();
        const body = try glowcap.ocapn.codec.dispatch.decodeBodyForProfile(case.codec, .next, wire.view());
        try std.testing.expectError(session.Error.DuplicateSetElement, s.recordRecvView(body));
        // The refusal committed nothing: no import row for the named position.
        try std.testing.expectEqual(@as(u64, 0), s.importRefcount(.from(9)));
    }
}

test "a large leaf inside nested sets spends the comparison bound by its bytes" {
    const allocator = std.testing.allocator;

    // One megabyte string wrapped in a chain of sets. Each wrapping set
    // hashes the member that holds the chain, which reads the string again,
    // so the work is the string's bytes once per wrapping set.
    const big = try allocator.alloc(u8, 1 << 20);
    defer allocator.free(big);
    @memset(big, 'a');
    const wraps = 40;
    var levels: [wraps][2]model.Argument = undefined;
    var chain: model.Argument = .{ .string = big };
    for (&levels, 0..) |*level, i| {
        level.* = .{ chain, .{ .integer = @intCast(i) } };
        chain = .{ .set = level };
    }
    var args = [_]model.Argument{chain};
    const deliver = model.Message{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &args,
        .answer = null,
    } };

    var bounded = session.Session.init(allocator);
    defer bounded.deinit();
    try bounded.registerExport(.from(7));
    try std.testing.expectError(
        session.Error.CompareBudgetExhausted,
        bounded.recordRecvView(model.view.Body.fromOwned(&deliver)),
    );

    // One wrapping set reads the string once more, well inside the bound.
    var shallow_args = [_]model.Argument{.{ .set = &levels[1] }};
    const shallow = model.Message{ .deliver = .{
        .target = .{ .near = .{ .export_position = .from(7) } },
        .args = &shallow_args,
        .answer = null,
    } };
    var ordinary = session.Session.init(allocator);
    defer ordinary.deinit();
    try ordinary.registerExport(.from(7));
    try ordinary.recordRecvView(model.view.Body.fromOwned(&shallow));
}
