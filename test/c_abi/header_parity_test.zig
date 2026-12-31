//! Compare the translated C headers with their Zig definitions. The
//! generators own which declarations each header publishes. These checks
//! verify the layouts and values a C compiler actually sees.

const std = @import("std");
const glowcap = @import("glowcap");

const archive = @import("c_abi_shared").archive_contract;
const cabi = @import("c_abi");
const cabi_driver = @import("c_abi_host");
const cabi_loop = @import("c_abi_driver");
const cabi_tcp = @import("c_abi_net_transport_tcp");
const cabi_relay = @import("c_abi_net_transport_relay");
const cabi_inproc = @import("c_abi_net_transport_inproc");
const c = @import("c_headers");

fn expectLayoutParity(comptime C: type, comptime Z: type) !void {
    try std.testing.expectEqual(@sizeOf(C), @sizeOf(Z));
    try std.testing.expectEqual(@alignOf(C), @alignOf(Z));
    try std.testing.expectEqual(@typeInfo(Z).@"struct".field_names.len, @typeInfo(C).@"struct".field_names.len);
    inline for (@typeInfo(Z).@"struct".field_names) |field_name| {
        try std.testing.expectEqual(@offsetOf(C, field_name), @offsetOf(Z, field_name));
        try std.testing.expectEqual(@sizeOf(@FieldType(C, field_name)), @sizeOf(@FieldType(Z, field_name)));
    }
}

fn expectConst(c_value: anytype, zig_value: anytype) !void {
    try std.testing.expectEqual(@as(i64, @intCast(c_value)), @as(i64, @intCast(zig_value)));
}

fn expectHeader(comptime Mod: type, comptime header: []const u8) !void {
    @setEvalBranchQuota(40_000);
    inline for (@typeInfo(Mod).@"struct".decl_names) |name| {
        if (comptime std.mem.startsWith(u8, name, "glowcap_")) {
            if (comptime @typeInfo(@TypeOf(@field(Mod, name))) == .@"fn" and !@hasDecl(c, name))
                @compileError("exported function missing from " ++ header ++ ": " ++ name);
        } else if (comptime std.mem.startsWith(u8, name, "Glowcap")) {
            const T = @field(Mod, name);
            if (comptime @TypeOf(T) == type and @typeInfo(T) == .@"struct")
                try expectLayoutParity(@field(c, name), T);
        } else if (comptime archive.isContractConstant(name)) {
            const value = @field(Mod, name);
            switch (@typeInfo(@TypeOf(value))) {
                .int, .comptime_int => {
                    // The Host generator checks the exact binding-only
                    // integer omissions against host_omissions.zig.
                    if (comptime Mod == cabi_driver and !@hasDecl(c, name)) continue;
                    try expectConst(@field(c, name), value);
                },
                else => try std.testing.expectEqualStrings(value, @field(c, name)),
            }
        }
    }
}

test "C headers match the exported functions, record layouts and constants" {
    try expectHeader(cabi, "glowcap_ocapn.h");
    try expectHeader(cabi_driver, "glowcap_host.h");
    try expectHeader(cabi_loop, "glowcap_driver.h");
    try expectHeader(cabi_tcp, "glowcap_net_transport_tcp.h");
    try expectHeader(cabi_relay, "glowcap_net_transport_relay.h");
    try expectHeader(cabi_inproc, "glowcap_net_transport_inproc.h");
}

test "the generated WebRTC header exposes its control and provider surface" {
    try std.testing.expect(@hasDecl(c, "glowcap_webrtc_peer_authorize_remote"));
    try std.testing.expect(@hasDecl(c, "glowcap_webrtc_transport_provider"));
    try std.testing.expect(@hasDecl(c, "glowcap_webrtc_netlayer_provide_answer"));
    try std.testing.expect(@hasDecl(c, "glowcap_webrtc_netlayer_provide_candidate"));
    try std.testing.expect(@hasDecl(c, "GlowcapWebrtcReadyEvent"));
    try std.testing.expect(@hasDecl(c, "GlowcapWebrtcSignaling"));
    try std.testing.expect(@hasDecl(c, "GlowcapWebrtcConfig"));
}

test "C header break reasons are the bytes the Host settles with" {
    const Cause = cabi_driver.BreakCause;
    inline for (.{ "origin", "reason" }) |field| {
        inline for (std.enums.values(@FieldType(Cause, field))) |value| {
            const name = comptime blk: {
                var prefix: [field.len]u8 = undefined;
                const tag = @tagName(value);
                var suffix: [tag.len]u8 = undefined;
                break :blk "GLOWCAP_BREAK_" ++ std.ascii.upperString(&prefix, field) ++ "_" ++ std.ascii.upperString(&suffix, tag);
            };
            try expectConst(@field(c, name), @backingInt(value));
        }
    }
    const Context = @FieldType(Cause, "context");
    inline for (@typeInfo(Context).@"struct".field_names) |field| {
        const name = comptime blk: {
            var suffix: [field.len]u8 = undefined;
            break :blk "GLOWCAP_BREAK_CONTEXT_" ++ std.ascii.upperString(&suffix, field);
        };
        try expectConst(@field(c, name), @as(u32, 1) << @bitOffsetOf(Context, field));
    }
}

test "C header codec numbers and unknown codec behavior are stable" {
    try expectConst(c.GLOWCAP_CODEC_UNKNOWN, 0);
    try expectConst(c.GLOWCAP_CODEC_SYRUP, 1);
    try expectConst(c.GLOWCAP_CODEC_CAPNP, 2);
    try std.testing.expect(c.GLOWCAP_CODEC_SYRUP != c.GLOWCAP_CODEC_UNKNOWN);
    try std.testing.expect(c.GLOWCAP_CODEC_CAPNP != c.GLOWCAP_CODEC_UNKNOWN);
    try std.testing.expectEqual(@as(?glowcap.ocapn.model.CodecId, null), cabi.codecFromC(cabi.GLOWCAP_CODEC_UNKNOWN));
    try std.testing.expectEqual(cabi.GLOWCAP_CODEC_UNKNOWN, cabi.codecToC(@fromBackingInt(@intCast(42))));
}

test "C feature mask names every model feature exactly once" {
    const full = glowcap.ocapn.model.FeatureSet.full();
    const baseline = glowcap.ocapn.model.FeatureSet.baseline();
    const minimum = glowcap.ocapn.model.FeatureSet.minimum();
    try std.testing.expectEqual(cabi.GLOWCAP_FEATURE_FULL, cabi.featureSetToC(full));
    try std.testing.expectEqual(cabi.GLOWCAP_FEATURE_MINIMUM, cabi.featureSetToC(minimum));
    try std.testing.expectEqual(full, cabi.featureSetFromC(cabi.GLOWCAP_FEATURE_FULL).?);
    try std.testing.expect(!baseline.untag);
    try std.testing.expect(!glowcap.ocapn.model.Preference.default_offer.features.multi_location);
    try std.testing.expectEqual(cabi.GLOWCAP_FEATURE_BASELINE, cabi.featureSetToC(baseline));
    try std.testing.expectEqual(minimum, cabi.featureSetFromC(cabi.GLOWCAP_FEATURE_MINIMUM).?);
    const unused_feature_bits = ~cabi.GLOWCAP_FEATURE_FULL;
    if (unused_feature_bits != 0) {
        const invalid_feature_bit = unused_feature_bits & (0 -% unused_feature_bits);
        try std.testing.expectEqual(@as(?glowcap.ocapn.model.FeatureSet, null), cabi.featureSetFromC(cabi.GLOWCAP_FEATURE_FULL | invalid_feature_bit));
    }
}
