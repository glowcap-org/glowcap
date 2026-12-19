const std = @import("std");

const c = @import("c_abi_shared");
const model = @import("glowcap").ocapn.model;

fn integerHint(name: []const u8, value: i64) c.GlowcapLocatorHintView {
    return .{
        .name = name.ptr,
        .name_len = name.len,
        .kind = c.GLOWCAP_HINT_INTEGER,
        .bytes = null,
        .bytes_len = 0,
        .boolean_value = 0,
        .integer_value = value,
    };
}

fn locatorView(hints: []const c.GlowcapLocatorHintView) c.GlowcapLocatorView {
    return .{
        .abi_version = c.GLOWCAP_LOCATOR_VIEW_ABI_VERSION,
        .struct_size = @sizeOf(c.GlowcapLocatorView),
        .transport = "tcp".ptr,
        .transport_len = "tcp".len,
        .designator = "127.0.0.1:1234".ptr,
        .designator_len = "127.0.0.1:1234".len,
        .hints = if (hints.len == 0) null else hints.ptr,
        .hint_count = hints.len,
        .hint_wire_form = c.GLOWCAP_HINTS_MAP,
    };
}

fn countHints(_: ?*anyopaque, view: ?*const c.GlowcapLocatorView) callconv(.c) i32 {
    return @intCast(view.?.hint_count);
}

test "locator adapters keep the common callback path allocation-free" {
    var hint_views = [_]c.GlowcapLocatorHintView{
        integerHint("a", 1),
        integerHint("b", 2),
    };
    const view = locatorView(&hint_views);
    var empty_storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&empty_storage);

    var model_stack: [c.locator_adapter.inline_hint_capacity]model.HintEntry = undefined;
    var borrowed = try c.locator_adapter.BorrowedLocator.init(fixed.allocator(), &view, &model_stack);
    defer borrowed.deinit(fixed.allocator());
    try std.testing.expectEqual(null, borrowed.heap_hints);
    try std.testing.expectEqual(@as(usize, 2), borrowed.value.hints.entries.len);
    try std.testing.expectEqual(@as(i32, 2), c.transport_provider.publishLocator(
        fixed.allocator(),
        borrowed.value,
        null,
        countHints,
        null,
    ));
    try std.testing.expectEqual(@as(i64, 2), borrowed.value.hints.entries[1].value.integer);

    var c_stack: [c.locator_adapter.inline_hint_capacity]c.GlowcapLocatorHintView = undefined;
    var projection = try c.locator_adapter.Projection.init(fixed.allocator(), borrowed.value, &c_stack);
    defer projection.deinit(fixed.allocator());
    try std.testing.expectEqual(null, projection.heap_hints);
    try std.testing.expectEqual(@as(usize, 2), projection.view.hint_count);
    try std.testing.expectEqual(@as(i64, 1), projection.view.hints.?[0].integer_value);
}

test "locator adapters own spill storage for large hint sets" {
    const names = [_][]const u8{ "h0", "h1", "h2", "h3", "h4", "h5", "h6", "h7", "h8" };
    var hint_views: [9]c.GlowcapLocatorHintView = undefined;
    for (&hint_views, names, 0..) |*hint, name, i| hint.* = integerHint(name, @intCast(i));
    const view = locatorView(&hint_views);

    var model_stack: [c.locator_adapter.inline_hint_capacity]model.HintEntry = undefined;
    var borrowed = try c.locator_adapter.BorrowedLocator.init(std.testing.allocator, &view, &model_stack);
    defer borrowed.deinit(std.testing.allocator);
    try std.testing.expect(borrowed.heap_hints != null);
    try std.testing.expectEqual(@as(usize, 9), borrowed.value.hints.entries.len);
    try std.testing.expectEqual(@as(i32, 9), c.transport_provider.publishLocator(
        std.testing.allocator,
        borrowed.value,
        null,
        countHints,
        null,
    ));
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, c.transport_provider.publishLocator(
        empty.allocator(),
        borrowed.value,
        null,
        countHints,
        null,
    ));

    var c_stack: [c.locator_adapter.inline_hint_capacity]c.GlowcapLocatorHintView = undefined;
    var projection = try c.locator_adapter.Projection.init(std.testing.allocator, borrowed.value, &c_stack);
    defer projection.deinit(std.testing.allocator);
    try std.testing.expect(projection.heap_hints != null);
    try std.testing.expectEqual(@as(usize, 9), projection.view.hint_count);
    try std.testing.expectEqual(@as(i64, 8), projection.view.hints.?[8].integer_value);
}

test "locator adapters validate the ABI header before sizing scratch storage" {
    var hint_views: [c.locator_adapter.inline_hint_capacity + 1]c.GlowcapLocatorHintView = undefined;
    const view = locatorView(&hint_views);
    var invalid = view;
    invalid.abi_version += 1;
    var empty_storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&empty_storage);
    var model_stack: [c.locator_adapter.inline_hint_capacity]model.HintEntry = undefined;

    try std.testing.expectError(
        error.InvalidLocatorView,
        c.locator_adapter.BorrowedLocator.init(fixed.allocator(), &invalid, &model_stack),
    );
}

test "locator adapters reject excess hints before allocating spill storage" {
    var hint_views: [model.max_locator_hint_count + 1]c.GlowcapLocatorHintView = undefined;
    const view = locatorView(&hint_views);
    var empty_storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&empty_storage);
    var model_stack: [c.locator_adapter.inline_hint_capacity]model.HintEntry = undefined;

    try std.testing.expectError(
        error.InvalidLocatorView,
        c.locator_adapter.BorrowedLocator.init(fixed.allocator(), &view, &model_stack),
    );
}
