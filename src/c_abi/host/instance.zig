//! The byte-fed host's instance state: the `Instance` a `GlowcapHost` handle
//! points at, its drive owner and scratch arenas, the handle-recovery casts,
//! and the release paths both archive faces share. Declares no `export fn`.

const std = @import("std");

const actors = @import("actors");
const driver_core = @import("driver_core");
const foundation = @import("foundation");
const shared = @import("c_abi_shared");

const c = @import("mod.zig");
const host_error = @import("error.zig");
const trace_queue = @import("trace_queue.zig");

/// The retained-capacity ceiling for the per-call scratch arenas: capacity a
/// burst grew above this is freed at the next reset, the steady-bytes posture
/// the actor layer holds on its own arenas.
pub const steady_scratch_bytes = 4096;

/// Which adapter owns transport execution and terminal release for this Host.
/// Application verbs remain Host verbs in either state. The distinction owns
/// the I/O/action-drain half and prevents two drivers from driving or freeing
/// the same core.
pub const DriveOwner = enum {
    embedder,
    driver,
};

/// The Context's journal and the Host identity allocated in its namespace.
pub const Diagnostics = struct {
    context: *shared.Context,
    host_id: u64,
};

/// The host handle's owned state: the byte-fed core plus the C-side bridge
/// registries. The `core` field is embedded by value so a `*Host` reached
/// through a session (`HostSession.host`) recovers the instance with one
/// `@fieldParentPtr`.
pub const Instance = struct {
    core: driver_core.Host,
    /// Counts what `core` allocates (`memory_limit.zig`), limited or not, at
    /// one indirect call and an integer compare and add for each allocation
    /// and free. A block is freed through the allocator that made it, so a
    /// Host that is given a limit while it runs must have counted from
    /// construction. `core` holds this field's address, so the instance
    /// never moves.
    memory: foundation.pressure.Allocator,
    /// Serves what `memory` counts when `allocator` is the library's own.
    /// The core is the one owner of this heap, so what a session frees is
    /// used again or returned. Null for a Host whose caller passed an
    /// allocator, which serves the core as it is.
    heap: ?*foundation.pressure.Heap,
    /// Allocates the C-side state around the core, outside the count.
    allocator: std.mem.Allocator,
    diagnostics: ?Diagnostics,
    /// Journals each told turn that broke. The Vat points here only when the
    /// Host has `diagnostics` to write to.
    told_failures: actors.ToldFailureObserver = .{ .func = recordToldFailure },
    drive_owner: DriveOwner = .embedder,
    /// Companion attachments borrow this Host until their successful release.
    attachment_borrows: usize = 0,
    /// True while `glowcap_host_pump_drain` runs. Its hooks run outside the
    /// callback latch, so this is what refuses a release or a second drain
    /// from inside one while the outer drain still reads the Host.
    draining: bool = false,
    /// The C trace callback (`glowcap_host_set_trace`), bridged onto the
    /// core's sink. Null when tracing is off.
    trace_cb: ?c.GlowcapTraceCallback = null,
    trace_ctx: ?*anyopaque = null,
    /// The drained trace ring (`glowcap_host_set_trace_queue`), for an
    /// embedder that cannot take the callback. Null when none is installed.
    /// Host-scope, so a session pays nothing for it.
    trace_queue: ?*trace_queue.TraceQueue = null,
    /// Scratch for one call's inbound argument marshalling,
    /// reset at the head of each *top-level* send-shaped call. A nested
    /// (in-callback) verb bumps without resetting: a composed `turn_forward`
    /// runs its target synchronously on the outer call's marshalled argument
    /// arrays (byte payloads stay borrowed from the C caller), so the reset
    /// waits for the next top-level call to reclaim the lot.
    arg_scratch: std.heap.ArenaAllocator,
    /// Scratch owning a turn verb's projected reply (`turn_forward`), reset at
    /// the head of each projection. The reply is borrowed until the next
    /// turn verb or drive, the same lifetime the underlying near reply has.
    turn_scratch: std.heap.ArenaAllocator,
    /// Scratch owning a SETTLE action's projected `value` sub-structure
    /// (`valueToC`'s child arrays), reset at the head of each
    /// `glowcap_host_next_action`. The C children and the model value in the
    /// popped action row both die at the next `next_action` call, one
    /// lifetime sentence, the one DIAL already carries.
    completion_scratch: std.heap.ArenaAllocator,
};

/// A tell has no waiter, so its behavior's refusal belongs in the Context's
/// journal (ADR-0031). The behavior's own break is the application's failure,
/// and any other is this library's failure to run it. The result is the number
/// the behavior returned, or `GLOWCAP_ERR_INTERNAL` when it returned none the
/// ABI defines. A tell that reached no behavior keeps the name and result the
/// same tell gets when it is refused at once.
fn recordToldFailure(observer: *const actors.ToldFailureObserver, failure: actors.ToldFailure) void {
    const inst: *const Instance = @alignCast(@fieldParentPtr("told_failures", observer));
    const scope = inst.diagnostics.?;
    const refused = failure == .broke and failure.broke.broken.cause.isApplication();
    const result, const name, const message = switch (failure) {
        .broke => |broke| .{
            if (broke.code != shared.GLOWCAP_OK and shared.isStableFailureResult(broke.code)) broke.code else shared.GLOWCAP_ERR_INTERNAL,
            if (refused) @errorName(error.ForeignBehaviorBroke) else broke.broken.detail,
            broke.broken.detail,
        },
        .undelivered => |lost| .{ host_error.fromError(lost.err), @errorName(lost.err), lost.detail },
    };
    scope.context.failures.record(.{
        .layer = if (refused) .application_observer else .core,
        .operation = "tell.behavior",
        .scope_kind = .host,
        .scope_id = scope.host_id,
        .primary_result = result,
        .primary_name = name,
        .primary_message = message,
    });
}

/// Allocate an instance with everything set but its core. The core keeps
/// the address of the memory limit, so the limit is in place before the
/// core is built over it. A Host on the library's allocator gets a heap of
/// its own. A caller's allocator is used exactly as it was passed.
pub fn allocate(alloc: std.mem.Allocator, diagnostics: ?Diagnostics) error{OutOfMemory}!*Instance {
    const inst = try alloc.create(Instance);
    errdefer alloc.destroy(inst);
    const heap: ?*foundation.pressure.Heap = if (alloc.vtable == shared.library_allocator.vtable) try .create(alloc, @import("net_heap_sharing").across_threads) else null;
    inst.* = .{
        .core = undefined,
        .heap = heap,
        .memory = .counting(if (heap) |owned| owned.allocator() else alloc),
        .allocator = alloc,
        .diagnostics = diagnostics,
        .arg_scratch = std.heap.ArenaAllocator.init(alloc),
        .turn_scratch = std.heap.ArenaAllocator.init(alloc),
        .completion_scratch = std.heap.ArenaAllocator.init(alloc),
    };
    return inst;
}

/// Free an instance whose core is gone or was never built.
pub fn discard(inst: *Instance) void {
    const alloc = inst.allocator;
    if (inst.heap) |heap| heap.destroy();
    alloc.destroy(inst);
}

/// Destroy one Host instance after its drive owner has ended all access.
/// Both archive faces call this no-export implementation. Neither calls the
/// other archive's public release symbol.
pub fn releaseInstance(inst: *Instance) ?anyerror {
    const alloc = inst.allocator;
    const failure = inst.core.deinitAfterOwnershipTransfer();
    inst.arg_scratch.deinit();
    inst.turn_scratch.deinit();
    inst.completion_scratch.deinit();
    if (inst.trace_queue) |queue| {
        queue.deinit(alloc);
        alloc.destroy(queue);
    }
    discard(inst);
    return failure;
}

pub fn releaseFromDriver(handle: *c.GlowcapHost) ?anyerror {
    const inst = instanceFrom(handle).?;
    std.debug.assert(inst.drive_owner == .driver);
    std.debug.assert(!inst.core.withinCallback());
    return releaseInstance(inst);
}

pub fn instanceFrom(handle: ?*c.GlowcapHost) ?*Instance {
    return @ptrCast(@alignCast(handle orelse return null));
}

/// Whether the byte-fed embedder still owns transport execution for this
/// Host. Application verbs remain valid after driver adoption. Action-drain,
/// listener metadata, session mint/release, and byte-pump verbs do not.
pub fn embedderOwnsDrive(inst: *Instance, operation: []const u8) bool {
    if (inst.drive_owner == .embedder) return true;
    shared.setLastError("host: {s} refused because the Zig driver owns transport execution", .{operation});
    return false;
}

/// Refuse a reader that arrives on a thread other than the one driving the
/// Host. A reader claims no thread, so a Host no verb has claimed answers any.
pub fn readerRefusal(core: *const driver_core.Host) ?i32 {
    core.checkOwnerIfClaimed() catch |err| return host_error.errToCode(err);
    return null;
}

pub fn sessionFrom(handle: ?*c.GlowcapHostSession) ?*driver_core.HostSession {
    return @ptrCast(@alignCast(handle orelse return null));
}

pub fn turnFrom(handle: ?*c.GlowcapHostTurn) ?*actors.Turn {
    return @ptrCast(@alignCast(handle orelse return null));
}

/// The instance a host core is embedded in. `Instance.core` is by value, so
/// this is one field-parent hop.
pub fn instOf(core: *driver_core.Host) *Instance {
    return @fieldParentPtr("core", core);
}
