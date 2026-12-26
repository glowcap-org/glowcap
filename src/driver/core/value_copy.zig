//! One bounded boundary copy for owning Values and plain model data.
//! Capabilities preserve opaque identity. Conversion to model data refuses them.
const std = @import("std");
const value_leaf = @import("value.zig");
const Value = value_leaf.Value;
const itemsDepth = value_leaf.itemsDepth;

/// The copy walk's error set is explicit because `copyAt`, `copySequence`,
/// and `copyItem` are mutually recursive, which the compiler refuses to
/// resolve as inferred sets. A borrowed view can fail to project.
pub const Error = error{ ValueTooDeep, UnsupportedValue, OwningReplyRequired, MalformedView } || std.mem.Allocator.Error;

pub fn copy(comptime To: type, allocator: std.mem.Allocator, value: anytype) Error!To {
    return copyAt(To, allocator, value, 0);
}

fn copyAt(comptime To: type, allocator: std.mem.Allocator, value: anytype, depth: usize) Error!To {
    switch (value) {
        inline else => |payload, tag| {
            const name = @tagName(tag);
            if (comptime std.mem.eql(u8, name, "reference") or std.mem.eql(u8, name, "handoff")) return error.UnsupportedValue;
            if (comptime std.mem.eql(u8, name, "capability")) {
                if (To == @import("value.zig").Value) return .{ .capability = payload };
                return error.OwningReplyRequired;
            } else if (comptime std.mem.eql(u8, name, "list") or std.mem.eql(u8, name, "set")) {
                return @unionInit(To, name, try copySequence(To, allocator, payload, depth));
            } else if (comptime std.mem.eql(u8, name, "tagged")) {
                const items = try copySequence(To, allocator, payload.value, depth);
                return .{ .tagged = .{ .tag = try allocator.dupe(u8, payload.tag), .value = items } };
            } else if (comptime std.mem.eql(u8, name, "struct")) {
                return .{ .@"struct" = try copySequence(std.meta.Elem(@FieldType(To, name)), allocator, payload, depth) };
            } else if (comptime std.mem.eql(u8, name, "integers")) {
                _ = try itemsDepth(depth);
                // A run of integers copies as its words where the owner has
                // the arm, and as the list it means where it does not.
                if (comptime @hasField(To, "integers")) return .{ .integers = try allocator.dupe(i64, payload) };
                const items = try allocator.alloc(To, payload.len);
                for (payload, items) |word, *item| item.* = .{ .integer = word };
                return .{ .list = items };
            } else if (comptime std.mem.eql(u8, name, "big_integer")) {
                var result = payload;
                result.digits = try allocator.dupe(u8, payload.digits);
                return .{ .big_integer = result };
            } else if (comptime std.mem.eql(u8, name, "error")) {
                return .{ .@"error" = .{ .message = try allocator.dupe(u8, payload.message) } };
            } else if (comptime @TypeOf(payload) == []const u8) {
                return @unionInit(To, name, try allocator.dupe(u8, payload));
            } else {
                return @unionInit(To, name, payload);
            }
        },
    }
}

/// Exact requested bytes of one copied root slice, including descendants and
/// leaves. Queue admission measures this shape before any payload is copied.
pub fn measureSlice(values: []const Value) !usize {
    return measure(values, null, 0);
}

const Registry = @import("capability.zig").Registry;
const Validation = struct {
    registry: *const Registry,
    unknown: bool = false,
};

/// Queue admission also checks identities. Finish measuring after a stale
/// handle so depth and size refusals still take precedence.
pub fn measureForQueue(values: []const Value, registry: *const Registry) !usize {
    var check = Validation{ .registry = registry };
    const bytes = try measure(values, &check, 0);
    if (check.unknown) return error.UnknownCapability;
    return bytes;
}

fn measure(values: []const Value, check: ?*Validation, depth: usize) error{ Overflow, ValueTooDeep }!usize {
    var bytes = try std.math.mul(usize, values.len, @sizeOf(Value));
    for (values) |*value| bytes = try std.math.add(usize, bytes, try measureAt(value, check, depth));
    return bytes;
}

fn measureAt(value: *const Value, check: ?*Validation, depth: usize) error{ Overflow, ValueTooDeep }!usize {
    return switch (value.*) {
        .bytes, .symbol, .string, .keyword => |leaf| leaf.len,
        .@"error" => |reason| reason.message.len,
        .big_integer => |big| big.digits.len,
        .integers => |words| blk: {
            _ = try itemsDepth(depth);
            break :blk std.math.mul(usize, words.len, @sizeOf(i64));
        },
        .list, .set => |items| measure(items, check, try itemsDepth(depth)),
        .tagged => |tag| std.math.add(usize, tag.tag.len, try measure(tag.value, check, try itemsDepth(depth))),
        .@"struct" => |items| blk: {
            const child_depth = try itemsDepth(depth);
            var bytes = try std.math.mul(usize, items.len, @sizeOf(Value.StructEntry));
            for (items) |*item| {
                bytes = try std.math.add(usize, bytes, item.key.len);
                bytes = try std.math.add(usize, bytes, try measureAt(&item.value, check, child_depth));
            }
            break :blk bytes;
        },
        .capability => |ref| blk: {
            if (check) |state| state.unknown = state.unknown or state.registry.resolve(ref) == null;
            break :blk 0;
        },
        .integer, .boolean, .float64, .void => 0,
    };
}

/// Copy a list, set, tagged body, or struct entry list. An owned sequence is
/// a slice, and a borrowed one (`model.view.Args`, `model.view.StructEntries`)
/// is walked once through its iterator, so a handler's delivery copies into
/// an owner without materializing an owned tree first.
fn copySequence(comptime Item: type, allocator: std.mem.Allocator, sequence: anytype, container_depth: usize) Error![]Item {
    const depth = try itemsDepth(container_depth);
    if (comptime @typeInfo(@TypeOf(sequence)) == .pointer) {
        const items = try allocator.alloc(Item, sequence.len);
        for (items, sequence) |*out, item| out.* = try copyItem(Item, allocator, item, depth);
        return items;
    }
    const count = try sequence.len();
    const items = try allocator.alloc(Item, count);
    var filled: usize = 0;
    var it = sequence.iterator();
    while (try it.next()) |item| {
        if (filled >= count) return error.MalformedView;
        items[filled] = try copyItem(Item, allocator, item, depth);
        filled += 1;
    }
    if (filled != count) return error.MalformedView;
    return items;
}

fn copyItem(comptime Item: type, allocator: std.mem.Allocator, item: anytype, depth: usize) Error!Item {
    if (comptime @hasField(Item, "key")) {
        return .{ .key = try allocator.dupe(u8, item.key), .value = try copyAt(@FieldType(Item, "value"), allocator, item.value, depth) };
    }
    // Inline leaves have no borrowed storage. Keep the common case in the
    // sequence loop, leaving recursive conversion to copyAt.
    if (comptime Item == Value and @TypeOf(item) == Value) switch (item) {
        .integer, .float64, .boolean, .void, .capability => return item,
        else => {},
    };
    return copyAt(Item, allocator, item, depth);
}
