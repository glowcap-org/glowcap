//! Caller-owned, zero-initialized observer storage. No Host, heap or callbacks.
//! The actor accepts byte alignment, so every operation runs in place.
const Observer = @import("actors").Observer;

fn view(bytes: [*]u8) *align(1) Observer {
    return @ptrCast(bytes);
}

pub fn glowcap_host_observer_begin(bytes: ?[*]u8, now: u64) callconv(.c) u64 {
    const slot = view(bytes orelse return 0);
    return slot.begin(now) orelse 0;
}

pub fn glowcap_host_observer_finish(bytes: ?[*]u8, ticket: u64, available: u8, changed: u8, resync: u8) callconv(.c) u32 {
    const slot = view(bytes orelse return @backingInt(Observer.State.closed));
    return @backingInt(slot.finish(ticket, .{
        .available = available == 1,
        .changed = changed != 0,
        .resync = resync != 0,
    }));
}

pub fn glowcap_host_observer_invalidate(bytes: ?[*]u8) callconv(.c) void {
    view(bytes orelse return).invalidate();
}

pub fn glowcap_host_observer_close(bytes: ?[*]u8) callconv(.c) void {
    view(bytes orelse return).close();
}

pub fn glowcap_host_observer_state(bytes: ?[*]const u8, now: u64, max_age: u64) callconv(.c) u32 {
    const slot: *align(1) const Observer = @ptrCast(bytes orelse return @backingInt(Observer.State.closed));
    return @backingInt(slot.state(now, max_age));
}
