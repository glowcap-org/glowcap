//! One bounded boundary copy for owning Values and plain model data.
//! Capabilities preserve opaque identity. Conversion to model data refuses them.
const std = @import("std");
const foundation = @import("foundation");
const model = @import("model");
const value_leaf = @import("value.zig");
const Value = value_leaf.Value;
const itemsDepth = value_leaf.itemsDepth;

pub const Error = error{ ValueTooDeep, UnsupportedValue, OwningReplyRequired, MalformedView } || std.mem.Allocator.Error;

pub fn copy(comptime To: type, allocator: std.mem.Allocator, value: anytype) Error!To {
    const plain = Copier(@TypeOf(value), To, void){ .allocator = allocator, .owner = {} };
    return plain.item(value, 0);
}

/// The destination owns the storage. A Host that also acquires authority
/// supplies its retain operation and owns rollback of the acquired prefix.
/// Plain copies preserve handles without acquiring them.
pub fn Copier(comptime From: type, comptime To: type, comptime Owner: type) type {
    if (From != Value and From != model.Argument and From != model.view.Argument)
        @compileError("expected a Host value or a model argument");
    if (To != Value and To != model.Argument) @compileError("a copy needs an owning destination");
    if (Owner != void and (From != Value or To != Value)) @compileError("only a Host value can retain capabilities");
    return struct {
        allocator: std.mem.Allocator,
        owner: if (Owner == void) void else *Owner,

        const Self = @This();
        const Failure = if (Owner == void) Error else error{ValueTooDeep} || std.mem.Allocator.Error || foundation.error_sets.Of(Owner.retain);

        pub fn item(self: Self, value: From, depth: usize) Failure!To {
            return switch (value) {
                inline .bytes, .symbol, .string, .keyword => |bytes, tag| @unionInit(To, @tagName(tag), try self.allocator.dupe(u8, bytes)),
                inline .integer, .boolean, .float64, .void => |scalar, tag| @unionInit(To, @tagName(tag), scalar),
                .@"error" => |reason| .{ .@"error" = .{ .message = try self.allocator.dupe(u8, reason.message) } },
                .big_integer => |big| .{ .big_integer = .{
                    .negative = big.negative,
                    .digits = try self.allocator.dupe(u8, big.digits),
                } },
                inline .list, .set => |items, tag| @unionInit(To, @tagName(tag), try self.sequence(To, items, try itemsDepth(depth))),
                .tagged => |tagged| blk: {
                    const items = try self.sequence(To, tagged.value, try itemsDepth(depth));
                    break :blk .{ .tagged = .{ .tag = try self.allocator.dupe(u8, tagged.tag), .value = items } };
                },
                .@"struct" => |entries| .{ .@"struct" = try self.sequence(std.meta.Elem(@FieldType(To, "struct")), entries, try itemsDepth(depth)) },
                inline else => |payload, tag| if (From == Value) switch (tag) {
                    .capability => if (To != Value) error.OwningReplyRequired else .{
                        .capability = if (Owner == void) payload else try self.owner.retain(&value, depth),
                    },
                    .integers => blk: {
                        _ = try itemsDepth(depth);
                        if (To == Value) break :blk .{ .integers = try self.allocator.dupe(i64, payload) };
                        const items = try self.allocator.alloc(To, payload.len);
                        for (payload, items) |word, *out| out.* = .{ .integer = word };
                        break :blk .{ .list = items };
                    },
                    else => @compileError("unhandled Host value " ++ @tagName(tag)),
                } else switch (tag) {
                    .reference, .handoff => error.UnsupportedValue,
                    else => @compileError("unhandled model argument " ++ @tagName(tag)),
                },
            };
        }

        pub fn values(self: Self, source: []const Value) Failure![]Value {
            return self.sequence(Value, source, 0);
        }

        fn sequence(self: Self, comptime Item: type, source: anytype, depth: usize) Failure![]Item {
            if (comptime @typeInfo(@TypeOf(source)) == .pointer) {
                const items = try self.allocator.alloc(Item, source.len);
                for (items, source) |*out, *element| try self.child(Item, out, element, depth);
                return items;
            }
            const items = try self.allocator.alloc(Item, try source.len());
            var filled: usize = 0;
            var it = source.iterator();
            while (try it.nextRef()) |element| : (filled += 1) {
                if (filled >= items.len) return error.MalformedView;
                try self.child(Item, &items[filled], element, depth);
            }
            if (filled != items.len) return error.MalformedView;
            return items;
        }

        inline fn child(self: Self, comptime Item: type, out: *Item, element: anytype, depth: usize) Failure!void {
            if (Item != To) {
                out.key = try self.allocator.dupe(u8, element.key);
                out.value = try self.item(element.value, depth);
                return;
            }
            // Keep scalar copies in the sequence loop, writing straight to
            // their destination. Only containers and owned leaves need item.
            if (To == Value and From == Value) switch (element.*) {
                .integer, .float64, .boolean, .void => {
                    out.* = element.*;
                    return;
                },
                .capability => {
                    out.* = if (Owner == void) element.* else .{ .capability = try self.owner.retain(element, depth) };
                    return;
                },
                else => {},
            };
            out.* = try self.item(element.*, depth);
        }
    };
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
