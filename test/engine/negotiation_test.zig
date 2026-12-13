const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const negotiation = glowcap.ocapn.engine.negotiation;

test "each packed feature keeps its position across intersection" {
    const Bits = @Int(.unsigned, @bitSizeOf(model.FeatureSet));
    const single = [_]model.FeatureSet{
        .{ .pipelining = true },
        .{ .handoff = true },
        .{ .wire_delta = true },
        .{ .sturdyref = true },
        .{ .untag = true },
        .{ .multi_location = true },
    };
    comptime std.debug.assert(single.len == @bitSizeOf(Bits));
    inline for (single, 0..) |feature, index| {
        const bit: Bits = 1 << index;
        const without: model.FeatureSet = @bitCast(~bit);
        try std.testing.expectEqual(bit, @as(Bits, @bitCast(feature)));
        try std.testing.expectEqual(feature, feature.intersect(model.FeatureSet.full()));
        try std.testing.expectEqual(model.FeatureSet.minimum(), feature.intersect(without));
        try std.testing.expectEqual(model.FeatureSet.minimum(), without.intersect(feature));
    }
    const left: model.FeatureSet = .{ .pipelining = true, .handoff = true, .wire_delta = true };
    const right: model.FeatureSet = .{ .pipelining = true, .wire_delta = true, .sturdyref = true };
    try std.testing.expectEqual(model.FeatureSet{ .pipelining = true, .wire_delta = true }, left.intersect(right));
    try std.testing.expectEqual(model.FeatureSet{ .pipelining = true, .handoff = true, .wire_delta = true }, model.FeatureSet.pipeliningAndHandoff());
}

test "FeatureSet wire hint round-trips, refuses ambiguous forms, and drops unknown names" {
    var buf: [64]u8 = undefined;

    try std.testing.expectEqualStrings("", try model.FeatureSet.minimum().toWireString(&buf));
    const full = try model.FeatureSet.full().toWireString(&buf);
    try std.testing.expectEqualStrings("pipelining,handoff,wire_delta,sturdyref,untag,multi_location", full);
    try std.testing.expectEqual(model.FeatureSet.full(), model.FeatureSet.fromWireString(full).?);
    try std.testing.expectEqual(model.FeatureSet.minimum(), model.FeatureSet.fromWireString("").?);

    try std.testing.expect(model.FeatureSet.fromWireString("pipelining,pipelining") == null);
    try std.testing.expect(model.FeatureSet.fromWireString("pipelining,") == null);
    // A name this build does not know is a feature it cannot use, so a newer
    // build's addition narrows the shared set rather than refusing the hello.
    try std.testing.expectEqual(model.FeatureSet.minimum(), model.FeatureSet.fromWireString("sturdy").?);
    try std.testing.expectEqual(
        model.FeatureSet{ .pipelining = true },
        model.FeatureSet.fromWireString("a_later_feature,pipelining").?,
    );
}

test "default offer excludes private identity-route vocabulary" {
    const default_offer = model.FeatureSet.defaultOffer();
    try std.testing.expect(default_offer.untag);
    try std.testing.expect(!default_offer.multi_location);
    try std.testing.expect(model.FeatureSet.full().multi_location);
    try std.testing.expect(!(model.Preference{}).features.multi_location);
}

test "an absent feature hint never grants outbound untag" {
    const local = model.Preference{};
    try std.testing.expect(local.features.untag);
    const negotiated = negotiation.settle(local, model.Preference.baseline);
    try std.testing.expect(!model.Preference.baseline.features.untag);
    try std.testing.expect(!negotiated.features.untag);

    const glowcap_peer = negotiation.settle(local, local);
    try std.testing.expect(glowcap_peer.features.untag);
}

test "negotiation selects shared ranks and applies the chosen profile in both directions" {
    const full = model.FeatureSet.full();
    const offered: model.FeatureSet = .{ .pipelining = true, .untag = true, .multi_location = true };
    const both: negotiation.Offer = .{
        .captp_versions = &.{ .v1_0, .next },
        .codecs = &.{ .capnp, .syrup },
        .features = full,
    };
    const baseline: negotiation.Offer = .v1_0Syrup(full);
    const Case = struct {
        left: ?negotiation.Offer = null,
        right: negotiation.Offer,
        expected: ?negotiation.Negotiated,
    };
    const cases = [_]Case{
        // Equal rank sums leave the lower wire identity on each axis.
        .{
            .right = .{ .captp_versions = &.{ .next, .v1_0 }, .codecs = &.{ .syrup, .capnp }, .features = offered },
            .expected = .{ .captp_version = .v1_0, .codec = .capnp, .features = .{ .pipelining = true, .untag = true } },
        },
        // A lower sum beats a better wire identity. A later repeat does
        // not undo the rank provided by the first matching occurrence.
        .{
            .right = .{ .captp_versions = &.{ .next, .next, .v1_0 }, .codecs = &.{ .syrup, .syrup, .capnp }, .features = offered },
            .expected = .{ .captp_version = .next, .codec = .syrup, .features = .{ .pipelining = true, .multi_location = true } },
        },
        // Each solver also skips unmatched entries and uses a sole common
        // option, even when it came second in one offer.
        .{
            .right = .{ .captp_versions = &.{.next}, .codecs = &.{.syrup}, .features = offered },
            .expected = .{ .captp_version = .next, .codec = .syrup, .features = .{ .pipelining = true, .multi_location = true } },
        },
        .{
            .left = baseline,
            .right = .{ .captp_versions = &.{.next}, .codecs = &.{.syrup}, .features = offered },
            .expected = null,
        },
        .{
            .left = baseline,
            .right = .{ .captp_versions = &.{.v1_0}, .codecs = &.{.capnp}, .features = offered },
            .expected = null,
        },
        .{
            .right = .{ .captp_versions = &.{}, .codecs = &.{.capnp}, .features = offered },
            .expected = null,
        },
    };
    for (cases) |case| {
        const left = case.left orelse both;
        try std.testing.expectEqualDeep(case.expected, negotiation.negotiate(left, case.right));
        try std.testing.expectEqualDeep(case.expected, negotiation.negotiate(case.right, left));
    }
}

test "interop target offers constrain target without collapsing profile and codec axes" {
    const floor = negotiation.Offer.v1_0Syrup(model.FeatureSet.full());
    try std.testing.expectEqual(@as(usize, 1), floor.captp_versions.len);
    try std.testing.expectEqual(model.CaptpVersion.v1_0, floor.captp_versions[0]);
    try std.testing.expectEqual(@as(usize, 1), floor.codecs.len);
    try std.testing.expectEqual(model.CodecId.syrup, floor.codecs[0]);

    const glowcap_offer = negotiation.Offer.glowcap(model.FeatureSet.full());
    try std.testing.expect(glowcap_offer.captp_versions.len >= 2);
    try std.testing.expect(glowcap_offer.codecs.len >= 2);

    const negotiated = negotiation.negotiate(floor, glowcap_offer).?;
    try std.testing.expectEqual(model.CaptpVersion.v1_0, negotiated.captp_version);
    try std.testing.expectEqual(model.CodecId.syrup, negotiated.codec);
}

test "glowcap offers prefer next and capnp" {
    const n = negotiation.negotiate(
        negotiation.Offer.glowcap(model.FeatureSet.full()),
        negotiation.Offer.glowcap(model.FeatureSet.full()),
    ).?;
    try std.testing.expectEqual(model.CaptpVersion.next, n.captp_version);
    try std.testing.expectEqual(model.CodecId.capnp, n.codec);
}
