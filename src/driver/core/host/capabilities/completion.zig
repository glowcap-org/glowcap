//! Projection borrows an action's owned Value and grants independent consumer
//! retains. The stable tree is its own rollback receipt. No scratch allocation
//! or second value materialization is needed.
const std = @import("std");
const BreakCause = @import("foundation").break_cause.BreakCause;
const host_mod = @import("../../host.zig");
const value_copy = @import("../../value_copy.zig");
const value_mod = @import("../../value.zig");
const action_mod = @import("../action.zig");
const Host = host_mod.Host;

fn projectedValueType(comptime project: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(project)).@"fn".return_type.?).error_union.payload;
}

pub fn ProjectedCompletion(comptime T: type) type {
    return union(enum) {
        settled: struct { vow_id: u64, value: T },
        failed: struct { vow_id: u64, failure: action_mod.VowFailure, message: []const u8, cause: BreakCause },
    };
}

const Copier = value_copy.Copier(value_mod.Value, value_mod.Value, Retains);

const Retains = struct {
    host: *Host,
    count: usize = 0,

    fn acquire(self: *Retains, ref: value_mod.Capability) !void {
        _ = try self.host.capabilities.retainRef(ref);
        self.count += 1;
    }

    pub fn retain(self: *Retains, value: *const value_mod.Value, _: usize) !value_mod.Capability {
        const ref = try self.host.capabilities.retainResolved(value.capability);
        self.count += 1;
        return ref;
    }

    fn rollback(self: *Retains, ref: value_mod.Capability) !void {
        std.debug.assert(self.count != 0);
        self.count -= 1;
        // The source still owns its occurrence, so undoing this extra
        // retain cannot retire authority or send wire GC.
        const retired = self.host.capabilities.release(self.host.allocator, ref, 1) catch unreachable;
        std.debug.assert(retired == null);
        if (self.count == 0) return error.RollbackComplete;
    }
};

/// Acquire a retain for each capability in `values`, each value counted from
/// depth 0. A refusal leaves the acquired prefix for `rollbackValues`.
fn acquireValues(retained: *Retains, values: []const value_mod.Value) !void {
    for (values) |*value| try value.forEachCapability(retained, Retains.acquire);
}

/// Release exactly the prefix acquired in traversal order. Only that prefix is a
/// rollback receipt: the suffix may be overdeep or invalid, which is why
/// acquisition refused in the first place, so the walk stops at the last
/// released occurrence instead of visiting it.
pub fn rollbackValues(self: *Host, values: []const value_mod.Value, count: usize) void {
    if (count == 0) return;
    var retained = Retains{ .host = self, .count = count };
    for (values) |*value| value.forEachCapability(&retained, Retains.rollback) catch |err| {
        std.debug.assert(err == error.RollbackComplete);
        return;
    };
}

pub fn projectOwnedValue(self: *Host, value: value_mod.Value, context: anytype, comptime project: anytype) !projectedValueType(project) {
    self.assertOwner();
    var retained = Retains{ .host = self };
    const values = (&value)[0..1];
    errdefer rollbackValues(self, values, retained.count);
    try acquireValues(&retained, values);
    return try project(context, value);
}

/// Borrowed through preparation only. The resolver validates plain data even
/// if its observer is gone. Only a Host Value can carry capabilities.
pub const LocalReply = union(enum) {
    plain: *const @import("model").Argument,
    value: *const value_mod.Value,

    pub fn own(self: LocalReply, host: *Host, allocator: std.mem.Allocator) !value_mod.Value {
        return switch (self) {
            .plain => |arg| value_copy.copy(value_mod.Value, allocator, arg.*),
            .value => |value| ownValue(host, allocator, value.*),
        };
    }
};

/// Copy one reply directly into its destination. The root travels by value
/// and the copy itself records every retain, including repeated references.
pub fn ownValue(self: *Host, allocator: std.mem.Allocator, value: value_mod.Value) !value_mod.Value {
    self.assertOwner();
    var retained = Retains{ .host = self };
    errdefer rollbackValues(self, &.{value}, retained.count);
    const copier = Copier{ .allocator = allocator, .owner = &retained };
    return copier.item(value, 0);
}

/// Queue admission already checked every handle. Keep the source alive
/// until the copy has acquired every occurrence or rolled back its prefix.
pub fn ownArguments(self: *Host, allocator: std.mem.Allocator, values: []const value_mod.Value) ![]const value_mod.Value {
    self.assertOwner();
    var retained = Retains{ .host = self };
    errdefer rollbackValues(self, values, retained.count);
    const copier = Copier{ .allocator = allocator, .owner = &retained };
    return copier.values(values);
}

/// Acquire each occurrence independently. The stable tree is the rollback
/// receipt if a later capability has already retired.
pub fn retainValues(self: *Host, values: []const value_mod.Value) !void {
    self.assertOwner();
    var retained = Retains{ .host = self };
    errdefer rollbackValues(self, values, retained.count);
    acquireValues(&retained, values) catch |err| return switch (err) {
        error.CapabilityClosed => error.UnknownCapability,
        else => err,
    };
}

/// The callback projects representation only. Its successful result owns one
/// retain per capability occurrence. Its bytes borrow the action unless the
/// callback copies them. `OutOfMemory` from the callback leaves the action as
/// it was, to project again. Any other refusal is final and reports the vow
/// broken.
pub fn projectCompletion(
    self: *Host,
    action: action_mod.HostAction,
    context: anytype,
    comptime project: anytype,
) error{OutOfMemory}!ProjectedCompletion(projectedValueType(project)) {
    return switch (action) {
        .settled => |settled| blk: {
            const projected = projectOwnedValue(self, settled.value, context, project) catch |err| {
                if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
                break :blk .{ .failed = .{
                    .vow_id = settled.vow_id,
                    .cause = .{},
                    .failure = if (err == error.CapabilityClosed) .closed else .broken,
                    .message = if (err == error.CapabilityClosed)
                        "resolution capability closed before value projection"
                    else
                        "resolution value could not be projected",
                } };
            };
            break :blk .{ .settled = .{ .vow_id = settled.vow_id, .value = projected } };
        },
        .failed => |failed| .{ .failed = .{
            .vow_id = failed.vow_id,
            .failure = failed.failure,
            .message = failed.message.bytes(),
            .cause = failed.cause,
        } },
        else => unreachable,
    };
}
