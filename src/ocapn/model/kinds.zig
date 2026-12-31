//! Compile-time agreement between model unions and their registries.
//! Wire numbers stay explicit in the codec.

const std = @import("std");

pub const MessageKind = struct {
    tag_name: []const u8,
    model_name: []const u8,
};

/// The union owns declaration order. Spell out the protocol names because
/// they can differ from the payload type (Abort carries AbortReason).
pub fn messages(comptime Message: type) [@typeInfo(Message).@"union".field_names.len]MessageKind {
    const tags = std.enums.values(std.meta.Tag(Message));
    var result: [tags.len]MessageKind = undefined;
    for (tags, &result) |tag, *entry| entry.* = .{
        .tag_name = @tagName(tag),
        .model_name = switch (tag) {
            .deliver => "Deliver",
            .resolve => "Resolve",
            .gc_export => "GcExport",
            .gc_answer => "GcAnswer",
            .start_session => "StartSession",
            .abort => "Abort",
            .listen => "Listen",
            .get => "Get",
            .index => "Index",
            .untag => "Untag",
        },
    };
    return result;
}

pub fn assertMirror(comptime Model: type, comptime Registry: type) void {
    const arms = @typeInfo(Model).@"union".field_names;
    const mirror = switch (@typeInfo(Registry)) {
        .@"enum" => |info| info.field_names,
        .@"union" => |info| info.field_names,
        else => @compileError("kind registry must be an enum or union"),
    };
    if (arms.len != mirror.len)
        @compileError("kind registry arity drifted from " ++ @typeName(Model));
    inline for (arms, mirror) |arm, field| {
        if (!std.mem.eql(u8, arm, field))
            @compileError(@typeName(Registry) ++ " must mirror " ++ @typeName(Model) ++
                " arm '" ++ arm ++ "' in order, found '" ++ field ++ "'");
    }
}

/// Cap'n Proto numbers some argument kinds in a different order. Equal
/// counts and a field for every arm prove the sets agree.
pub fn assertKindSetMatches(comptime Model: type, comptime Registry: type) void {
    const arms = @typeInfo(Model).@"union".field_names;
    if (arms.len != @typeInfo(Registry).@"enum".field_names.len)
        @compileError("kind registry arity drifted from " ++ @typeName(Model));
    inline for (arms) |arm| {
        if (!@hasField(Registry, arm))
            @compileError(@typeName(Model) ++ " arm '" ++ arm ++
                "' has no matching " ++ @typeName(Registry) ++ " field");
    }
}
