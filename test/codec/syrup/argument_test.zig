//! Arguments through the codec: Struct round-trips with ordered unique
//! keys, integers at and past the i64 boundary, big integers, float64, and
//! the neutral Args iterator walking every arm.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const syrup = glowcap.ocapn.codec.syrup;
const protocol_oracle = @import("../../oracle/protocol_oracle.zig");

const harness = @import("harness.zig");
const expectFixtureBytes = harness.expectFixtureBytes;
const repeatedByte = harness.repeatedByte;
const hexToOwned = harness.hexToOwned;

test "a Struct argument round-trips through Syrup in canonical key order" {
    const allocator = std.testing.allocator;
    const target = model.Reference{ .far = .{ .import_position = .from(7) } };

    // Two entries built in non-canonical order; canonical encode sorts by the
    // fully-encoded key, so "a" precedes "bb" on the wire regardless of input order.
    const entries = [_]model.StructEntry{
        .{ .key = "bb", .value = .{ .integer = 2 } },
        .{ .key = "a", .value = .{ .string = "x" } },
    };
    const args = [_]model.Argument{.{ .@"struct" = entries[0..] }};
    var frame = try syrup.encodeMessage(allocator, .{ .deliver = .{ .target = target, .args = args[0..] } });
    defer frame.deinit();

    // Canonical order puts the shorter-encoded key first: 1"a"… before 2"bb"….
    try std.testing.expect(std.mem.find(u8, frame.bytes(), "{1\"a") != null);

    const decoded = try syrup.decodeOwned(allocator, frame.view());
    defer model.freeMessage(allocator, decoded);
    const decoded_arg = decoded.deliver.args[0];
    try std.testing.expect(decoded_arg == .@"struct");
    try std.testing.expect(model.equality.argumentsEqual(args[0], decoded_arg));
}

test "a Struct with a non-String key is refused" {
    // OCapN Struct keys must be Strings (Model.md § Struct). An integer key
    // (`42+`) is refused at the codec boundary, fail-closed.
    const frame = "<10'op:deliver<11'desc:export7+>[{42+1\"b}]42+f>";
    try std.testing.expectError(
        syrup.Error.MalformedFrame,
        syrup.decodeBody(.{ .bytes = frame, .shape = .byte }),
    );
}

test "a Struct with duplicate keys is refused" {
    // Each key must be non-Equal to every other within a Struct. `{"a":"b","a":"c"}`
    // repeats "a" and is refused at decode.
    const frame = "<10'op:deliver<11'desc:export7+>[{1\"a1\"b1\"a1\"c}]42+f>";
    try std.testing.expectError(
        syrup.Error.MalformedFrame,
        syrup.decodeBody(.{ .bytes = frame, .shape = .byte }),
    );
}

test "Syrup refuses to encode a Struct carrying a duplicate key" {
    // Symmetric refusal (ADR-0001): the decoder rejects a duplicate-key struct as
    // malformed, so the encoder must not emit one, or it would ship a frame the
    // partner rejects with no local signal. A model built with two "a" entries is
    // refused at encode, the same shape a non-canonical big integer is.
    const allocator = std.testing.allocator;
    const target = model.Reference{ .far = .{ .import_position = .from(7) } };
    const entries = [_]model.StructEntry{
        .{ .key = "a", .value = .{ .integer = 1 } },
        .{ .key = "a", .value = .{ .integer = 2 } },
    };
    const args = [_]model.Argument{.{ .@"struct" = entries[0..] }};
    try std.testing.expectError(
        syrup.Error.UnsupportedArgument,
        syrup.encodeMessage(allocator, .{ .deliver = .{ .target = target, .args = args[0..] } }),
    );
}

test "Syrup refuses to encode a Set carrying a duplicate element" {
    // Symmetric refusal (ADR-0001): the decoder rejects a set with a duplicate
    // element, so the encoder must not emit one, otherwise a model with a
    // duplicate-element set would encode locally and glowcap's own decoder would
    // reject it. Refused at encode with UnsupportedArgument, like a duplicate key.
    const allocator = std.testing.allocator;
    const target = model.Reference{ .far = .{ .import_position = .from(7) } };
    const dup = [_]model.Argument{ .{ .integer = 1 }, .{ .integer = 1 } };
    const args = [_]model.Argument{.{ .set = dup[0..] }};
    try std.testing.expectError(
        syrup.Error.UnsupportedArgument,
        syrup.encodeMessage(allocator, .{ .deliver = .{ .target = target, .args = args[0..] } }),
    );
}

test "an integer argument outside i64 decodes as a canonical big_integer" {
    // The OCapN Integer is arbitrary-precision (Model.md § Integer). A magnitude
    // one past i64 max / min decodes as the `big_integer` arm carrying the
    // canonical decimal digits, with the sign on the arm, never truncated and
    // never refused.
    const allocator = std.testing.allocator;
    // 9223372036854775808 = 2^63, one past i64 max (max is …807).
    const over_max = "<10'op:deliver<11'desc:export7+>[9223372036854775808+]42+f>";
    const over = try syrup.decodeOwned(allocator, .{ .bytes = over_max, .shape = .byte });
    defer model.freeMessage(allocator, over);
    {
        const arg = over.deliver.args[0];
        try std.testing.expect(arg == .big_integer);
        try std.testing.expect(!arg.big_integer.negative);
        try std.testing.expectEqualStrings("9223372036854775808", arg.big_integer.digits);
    }
    // 9223372036854775809 with a minus is one past i64 min (min is -…808).
    const under_min = "<10'op:deliver<11'desc:export7+>[9223372036854775809-]42+f>";
    const under = try syrup.decodeOwned(allocator, .{ .bytes = under_min, .shape = .byte });
    defer model.freeMessage(allocator, under);
    {
        const arg = under.deliver.args[0];
        try std.testing.expect(arg == .big_integer);
        try std.testing.expect(arg.big_integer.negative);
        try std.testing.expectEqualStrings("9223372036854775809", arg.big_integer.digits);
    }
}

test "the i64 boundary values stay on the integer fast path" {
    // The arm split is canonical: a value representable as i64, including both
    // exact bounds, decodes as `integer`, so the two arms never spell one
    // arithmetic value and big-integer equality stays bytewise.
    const max_frame = "<10'op:deliver<11'desc:export7+>[9223372036854775807+]42+f>";
    const max_body = try syrup.decodeBody(.{ .bytes = max_frame, .shape = .byte });
    const max_arg = try max_body.deliver.args.at(0);
    try std.testing.expect(max_arg == .integer);
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), max_arg.integer);

    const min_frame = "<10'op:deliver<11'desc:export7+>[9223372036854775808-]42+f>";
    const min_body = try syrup.decodeBody(.{ .bytes = min_frame, .shape = .byte });
    const min_arg = try min_body.deliver.args.at(0);
    try std.testing.expect(min_arg == .integer);
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), min_arg.integer);
}

test "a big integer round-trips through encode and non-canonical forms are refused" {
    const allocator = std.testing.allocator;
    // Round-trip: model -> wire -> model, negative sign, magnitude past u64 too.
    const big = model.Argument{
        .big_integer = .{
            .negative = true,
            .digits = "340282366920938463463374607431768211456", // 2^128
        },
    };
    const message = model.Message{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(7) } },
        .args = &.{big},
        .answer = .from(42),
    } };
    var frame = try syrup.encodeMessageForProfile(allocator, model.CaptpVersion.v1_0, message);
    defer frame.deinit();
    try std.testing.expect(std.mem.find(u8, frame.bytes(), "340282366920938463463374607431768211456-") != null);
    const round = try syrup.decodeOwned(allocator, frame.view());
    defer model.freeMessage(allocator, round);
    try std.testing.expect(model.argumentsEqual(big, round.deliver.args[0]));

    // A leading zero is non-canonical Syrup whatever the magnitude; refused.
    const padded = "<10'op:deliver<11'desc:export7+>[09223372036854775808+]42+f>";
    try std.testing.expectError(
        syrup.Error.MalformedFrame,
        syrup.decodeOwned(allocator, .{ .bytes = padded, .shape = .byte }),
    );

    // Encode refuses a hand-built non-canonical value symmetrically (ADR-0001):
    // this magnitude belongs to the `integer` arm, so it never reaches the wire.
    const small = model.Message{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(7) } },
        .args = &.{.{ .big_integer = .{ .negative = false, .digits = "7" } }},
        .answer = .from(42),
    } };
    try std.testing.expectError(
        syrup.Error.UnsupportedArgument,
        syrup.encodeMessageForProfile(allocator, model.CaptpVersion.v1_0, small),
    );
}

test "neutral Args iterator walks the codec backing in one forward pass" {
    const allocator = std.testing.allocator;
    // A multi-arg deliver whose args include a nested list, so the walk exercises
    // both the top-level sequence and a nested backed sub-`Args`.
    const nested = [_]model.Argument{ .{ .integer = 1 }, .{ .integer = 2 } };
    const args = [_]model.Argument{
        .{ .bytes = "hello" },
        .{ .symbol = "sym" },
        .{ .list = nested[0..] },
        .{ .boolean = true },
    };
    const message = model.Message{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(7) } },
        .args = args[0..],
        .answer = .from(42),
    } };

    var frame = try syrup.encodeMessage(allocator, message);
    defer frame.deinit();

    const body = try syrup.decodeBody(frame.view());
    const decoded_args = body.deliver.args;

    // The forward iterator yields exactly the same sequence as random access,
    // and the same count as `len()`, proving the cursor advances correctly
    // without the per-element re-walk that `at(i)` performs.
    const count = try decoded_args.len();
    try std.testing.expectEqual(@as(usize, 4), count);

    var it = decoded_args.iterator();
    var index: usize = 0;
    while (try it.next()) |arg| : (index += 1) {
        const expected = try decoded_args.at(index);
        try std.testing.expectEqualStrings(@tagName(expected), @tagName(arg));
        switch (arg) {
            .bytes => |b| try std.testing.expectEqualStrings("hello", b),
            .symbol => |s| try std.testing.expectEqualStrings("sym", s),
            .boolean => |v| try std.testing.expect(v),
            .list => |items| {
                var inner = items.iterator();
                var inner_count: usize = 0;
                while (try inner.next()) |inner_arg| : (inner_count += 1) {
                    try std.testing.expectEqual(@as(i64, @intCast(inner_count + 1)), inner_arg.integer);
                }
                try std.testing.expectEqual(@as(usize, 2), inner_count);
            },
            else => return error.TestUnexpectedArgument,
        }
    }
    try std.testing.expectEqual(count, index);
}

test "Syrup carries a big integer argument byte-identical to the upstream Racket encoder" {
    const allocator = std.testing.allocator;
    // The fixture is a Racket bignum (2^100) serialized by the upstream Syrup
    // encoder; glowcap's `big_integer` arm must produce the same frame, and
    // decode the fixture back to the same model value (ADR-0005).
    const big = model.Argument{ .big_integer = .{
        .negative = false,
        .digits = "1267650600228229401496703205376",
    } };
    const args = [_]model.Argument{big};
    var frame = try syrup.encodeMessage(allocator, .{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(7) } },
        .args = args[0..],
        .answer = .from(42),
    } });
    defer frame.deinit();
    try expectFixtureBytes("op_deliver_arg_big_integer.bin", frame);

    const fixture = protocol_oracle.fixtureByName("op_deliver_arg_big_integer.bin").?;
    const round = try syrup.decodeOwned(allocator, .{ .bytes = fixture.bytes(), .shape = .byte });
    defer model.freeMessage(allocator, round);
    try std.testing.expect(model.argumentsEqual(big, round.deliver.args[0]));
}

test "Syrup round-trips float64 through decode, including NaN and signed zero" {
    const allocator = std.testing.allocator;
    // `Object.is` bit-fidelity (ADR-0005): a NaN and a -0.0 must survive the wire
    // bit-for-bit, not be normalized. Round-trip each through encode → decodeBody.
    const cases = [_]f64{ 1.5, -0.0, 0.0, 3.141592653589793, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) };
    for (cases) |value| {
        const args = [_]model.Argument{.{ .float64 = value }};
        var frame = try syrup.encodeMessage(allocator, .{ .deliver = .{
            .target = .{ .far = .{ .import_position = .from(7) } },
            .args = args[0..],
            .answer = .from(42),
        } });
        defer frame.deinit();

        const body = try syrup.decodeBody(frame.view());
        const decoded = try body.deliver.args.at(0);
        // Compare raw bits so NaN and signed zero are exact, not IEEE `==`.
        try std.testing.expectEqual(@as(u64, @bitCast(value)), @as(u64, @bitCast(decoded.float64)));
    }
}

test "a decimal run at each length class parses to the same value as the checked path" {
    // A u64 holds every run shorter than its 20-digit maximum, so those runs
    // skip the per-digit overflow check. The 20-digit run is the one class
    // that can overflow: the maximum itself is a position, one past it is not.
    const Case = struct { frame: []const u8, want: ?u64 };
    const cases = [_]Case{
        .{ .frame = "<10'op:deliver<11'desc:export9+>[]ff>", .want = 9 },
        .{ .frame = "<10'op:deliver<11'desc:export9999999999999999999+>[]ff>", .want = 9999999999999999999 },
        .{ .frame = "<10'op:deliver<11'desc:export18446744073709551615+>[]ff>", .want = std.math.maxInt(u64) },
        .{ .frame = "<10'op:deliver<11'desc:export18446744073709551616+>[]ff>", .want = null },
        .{ .frame = "<10'op:deliver<11'desc:export100000000000000000000+>[]ff>", .want = null },
    };
    for (cases) |case| {
        const result = syrup.decodeBody(.{ .bytes = case.frame, .shape = .byte });
        if (case.want) |want| {
            try std.testing.expectEqual(want, (try result).deliver.target.near.export_position.int());
        } else {
            try std.testing.expectError(syrup.Error.MalformedFrame, result);
        }
    }
}

test "wire text is accepted as UTF-8 whether the non-ASCII byte sits in a word or the tail" {
    const Case = struct { frame: []const u8, valid: bool };
    const cases = [_]Case{
        // Pure ASCII longer than one word.
        .{ .frame = "<10'op:deliver<11'desc:export7+>[17\"seventeen bytes!!]ff>", .valid = true },
        // A two-byte sequence inside the first word, then in the tail.
        .{ .frame = "<10'op:deliver<11'desc:export7+>[9\"caf\xc3\xa9 bar]ff>", .valid = true },
        .{ .frame = "<10'op:deliver<11'desc:export7+>[11\"abcdefgh \xc3\xa9]ff>", .valid = true },
        // A sequence split across the word boundary is still one sequence.
        .{ .frame = "<10'op:deliver<11'desc:export7+>[9\"abcdefg\xc3\xa9]ff>", .valid = true },
        // A bare continuation byte is refused in the word and in the tail.
        .{ .frame = "<10'op:deliver<11'desc:export7+>[9\"abc\xa9defgh]ff>", .valid = false },
        .{ .frame = "<10'op:deliver<11'desc:export7+>[9\"abcdefgh\xa9]ff>", .valid = false },
        .{ .frame = "<10'op:deliver<11'desc:export7+>[9'abcdefgh\xa9]ff>", .valid = false },
    };
    for (cases) |case| {
        const result = syrup.decodeBody(.{ .bytes = case.frame, .shape = .byte });
        if (case.valid) {
            _ = try (try result).deliver.args.at(0);
        } else {
            try std.testing.expectError(syrup.Error.MalformedFrame, result);
        }
    }
}

test "fixed-width decimal readers reject an overwide prefix before consuming it" {
    const syntax = syrup.RecordSyntax;
    const input = "x" ++ repeatedByte(4096, '1') ++ "+";
    inline for (.{ syntax.readInteger, syntax.readPositiveInt, syntax.readBytes, syntax.readString, syntax.readSymbol }) |read| {
        var cursor: usize = 1;
        try std.testing.expectError(error.MalformedFrame, read(input, &cursor));
        try std.testing.expectEqual(1, cursor);
    }
}

test "decimal word scans agree with scalar parsing at every byte and word boundary" {
    const syntax = syrup.RecordSyntax;
    var storage: [64]u8 align(8) = undefined;
    // Offset one also exercises unaligned word loads. A short tail cannot
    // be read as a whole word, even when the allocation behind it is larger.
    const bytes = storage[1..];
    // Crossing twenty digits puts the prefix at maxInt(u64). Changing
    // any lane exercises both the pair arithmetic and checked overflow.
    const digits = "184467440737095516159876";
    for (0..digits.len + 1) |width| {
        @memset(bytes, '1');
        @memcpy(bytes[0..width], digits[0..width]);
        bytes[width] = '+';
        var cursor: usize = 0;
        try std.testing.expectError(error.MalformedFrame, syntax.readPositiveInt(bytes[0..width], &cursor));
        for ([_]usize{ 0, 8 }) |tail| {
            for (0..width + 1) |position| {
                const saved = bytes[position];
                defer bytes[position] = saved;
                for (0..256) |byte| {
                    bytes[position] = @intCast(byte);
                    const input = bytes[0 .. width + 1 + tail];
                    const want = scalarDecimal(input);
                    cursor = 0;
                    const got = syntax.readPositiveInt(input, &cursor);
                    if (want) |value| {
                        try std.testing.expectEqual(value, try got);
                        try std.testing.expectEqual(std.mem.indexOfScalar(u8, input, '+').? + 1, cursor);
                    } else |err| {
                        try std.testing.expectError(err, got);
                    }
                }
            }
        }
    }
}

fn scalarDecimal(bytes: []const u8) error{MalformedFrame}!u64 {
    var end: usize = 0;
    while (end < bytes.len and std.ascii.isDigit(bytes[end])) : (end += 1) {}
    if (end == bytes.len) return error.MalformedFrame;
    if (end == 0 or bytes[end] != '+' or (end > 1 and bytes[0] == '0')) return error.MalformedFrame;
    return std.fmt.parseInt(u64, bytes[0..end], 10) catch error.MalformedFrame;
}
