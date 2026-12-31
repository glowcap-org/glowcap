//! The `glowcap_driver_*` loop family (ADR-0024): a stepping projection of
//! `driver.HostRuntime` over the byte-fed Host implementation. An embedder's
//! whole transport role is: create the loop, register provider packages, dial
//! and listen, park on one readiness descriptor, step, and drain one event
//! queue. Every application verb stays `glowcap_host_*` on the Host handle
//! moved into `glowcap_driver_take_host`, and those symbols belong to
//! `libglowcap_host`. The archive emits only `glowcap_driver_*`.
//!
//! Threading: one thread drives one loop, and every verb except
//! `glowcap_driver_wake` must run on it. Callbacks fire on the stepping thread.
//!
//! Dial starts are nonblocking by provider contract and run in the dial call.
//! Transport completion and every CapTP handshake advance across later steps
//! under the handshake budget. Accepted handshakes use the same pending-open
//! path, so a silent connector does not park the loop or starve siblings.

const std = @import("std");

const net = @import("net");
const driver = @import("driver");
const driver_core = @import("driver_core");
const provider_registry = @import("provider_registry.zig");
const driver_error = @import("error.zig");
const listener_state = @import("listener_state.zig");

const shared = @import("c_abi_shared");
const ch = @import("c_abi_host");
const c = @import("mod.zig");

const FailureProjection = c.FailureProjection;

const GLOWCAP_OK = shared.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = shared.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_INVALID_ARGUMENT = shared.GLOWCAP_ERR_INVALID_ARGUMENT;
const GLOWCAP_ERR_WOULD_BLOCK = shared.GLOWCAP_ERR_WOULD_BLOCK;
const GLOWCAP_ERR_BUFFER_TOO_SMALL = shared.GLOWCAP_ERR_BUFFER_TOO_SMALL;

const loop_events = @import("loop/events.zig");
const loop_listeners = @import("loop/listeners.zig");

const ListenerId = loop_listeners.ListenerId;
const ListenerState = listener_state.State;
const OwnedEvent = loop_events.OwnedEvent;

/// One loop: the wrapped host handle (a real `GlowcapHost`, so every
/// `glowcap_host_*` verb works on it), the HostRuntime that pumps for it, the
/// transports and listeners it owns, and the in-flight opens and event queue
/// between the C caller and the pump.
const Instance = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    host_handle: *ch.GlowcapHost,
    runtime: driver.HostRuntime,
    providers: provider_registry.Registry,
    /// One listener per transport, keyed by stable Context lifecycle ids. The Host
    /// advertises one locator per transport too, so refusing a duplicate
    /// transport keeps listener state and Host authority in the same shape.
    listeners: std.AutoHashMapUnmanaged(ListenerId, ListenerState) = .empty,
    operation_ids: @import("foundation").id_issuer.IdIssuer = .{},
    /// FIFO event queue: `events[events_head..]` is pending. The storage
    /// compacts when drained.
    events: std.ArrayList(OwnedEvent) = .empty,
    events_head: usize = 0,
    /// Queue slots promised before dial/listen/accept, session-close, and
    /// completion outcomes commit. Every terminal callback publishes without
    /// allocation. The admitting or preflight boundary owns capacity failure.
    event_reservations: usize = 0,
    /// The completion view handed out by the last
    /// `glowcap_driver_next_event`, freed by the next one. This is the byte-fed
    /// queue's borrow contract, one tier up. Error names are static.
    handed_completion: ?driver_core.HostAction = null,
    /// Whether `glowcap_driver_next_event` has handed out an event since it
    /// last reported the queue dry or refused. A refusal after that point
    /// ends the drain instead, so a caller collecting a batch loses none.
    drain_handed: bool = false,
    stepping: bool = false,
    /// Set for the whole of `glowcap_driver_release`: no projection survives
    /// it, so the completion sink refuses and the close observer only gives
    /// its reserved seat back, while both stay installed on the runtime for
    /// its teardown, and the loop refuses reentry from provider and hosted
    /// callbacks. Atomic because `glowcap_driver_wake` reads it from any thread.
    releasing: std.atomic.Value(bool) = .init(false),

    pub fn io(self: *Instance) std.Io {
        return self.threaded.io();
    }
};

fn instanceFrom(raw: ?*c.GlowcapDriverLoop) ?*Instance {
    return @ptrCast(@alignCast(raw orelse return null));
}

fn errToCode(err: anyerror) i32 {
    // An `InvalidArgument` refusal wrote its own message before raising (the
    // host family's convention); stamping the bare error name over it would
    // throw the diagnostic away. Every other error names itself.
    if (err != error.InvalidArgument) shared.setLastError("driver: {s}", .{@errorName(err)});
    return driver_error.fromError(err);
}

fn claimHost(host: *ch.GlowcapHost) !ch.embedding.DriverClaim {
    return (ch.embedding.claimForDriver(host) catch |err| {
        switch (err) {
            error.HostRequiresContext => shared.setLastError("driver: create the Host with glowcap_host_new_in before adoption", .{}),
            error.HostAlreadyOwned => shared.setLastError("driver: host already has a drive owner", .{}),
            error.HostDraining => shared.setLastError("driver: host adoption refused inside a pump_drain hook", .{}),
            else => return err,
        }
        return error.InvalidArgument;
    }) orelse {
        shared.setLastError("driver: host handle is null", .{});
        return error.InvalidArgument;
    };
}

fn adoptionErrorCode(err: anyerror) i32 {
    switch (err) {
        error.InvalidArgument => {}, // The admission check already named the refusal.
        error.HostNotQuiescent => shared.setLastError("driver: release live sessions and borrowed actions, and report outstanding dials before transfer", .{}),
        error.ReenteredHost => shared.setLastError("driver: host transfer refused inside a callback", .{}),
        error.WrongThread => shared.setLastError("driver: host transfer refused off the thread that drives the host: WrongThread", .{}),
        error.HostClosing => shared.setLastError("driver: a closing host cannot transfer to a new driver", .{}),
        else => shared.setLastError("driver: {s}", .{@errorName(err)}),
    }
    return driver_error.fromError(err);
}

fn adoptionOptions(options: c.GlowcapDriverOptions) driver.HostRuntime.AdoptionOptions {
    return .{
        .wire_buffer_bytes = options.wire_buffer_bytes,
        .max_pending_opens = options.max_pending_opens,
        .handshake = waitBudget(options.handshake_ms),
        .listener_setup = waitBudget(options.listener_setup_ms),
        .settle = waitBudget(options.settle_ms),
        .busy_poll_ns = options.busy_poll_ns,
    };
}

fn waitBudget(milliseconds: u32) driver.Budget {
    return if (milliseconds == c.GLOWCAP_DRIVER_WAIT_UNBOUNDED) .unbounded else .{ .ms = @intCast(milliseconds) };
}

fn operationOptions(raw: ?*const shared.GlowcapTransportOperationOptions) !net.OperationOptions {
    const options = raw orelse return .inherit;
    const data = options.data orelse {
        if (options.size != 0) return error.InvalidArgument;
        return .inherit;
    };
    if (options.size == 0) return error.InvalidArgument;
    return .{ .data = data, .size = options.size };
}

fn operationOptionsCode(raw: ?*const shared.GlowcapTransportOperationOptions) !net.OperationOptions {
    return operationOptions(raw) catch |err| {
        shared.setLastError("driver: invalid transport operation options: {s}", .{@errorName(err)});
        return err;
    };
}

const LoopInstance = Instance;
const LoopListenerId = ListenerId;
const instanceFromFn = instanceFrom;
const errToCodeFn = errToCode;
const claimHostFn = claimHost;
const adoptionErrorCodeFn = adoptionErrorCode;
const adoptionOptionsFn = adoptionOptions;
const operationOptionsCodeFn = operationOptionsCode;

pub const Internal = struct {
    pub const Instance = LoopInstance;
    pub const ListenerId = LoopListenerId;
    pub const instanceFrom = instanceFromFn;
    pub const errToCode = errToCodeFn;
    pub const claimHost = claimHostFn;
    pub const adoptionErrorCode = adoptionErrorCodeFn;
    pub const adoptionOptions = adoptionOptionsFn;
    pub const operationOptionsCode = operationOptionsCodeFn;
};

// ── Last error ───────────────────────────────────────────────────────────────

/// Read this archive's per-thread last-error message into `out_buf`
/// (truncating), returning the full message length. Zero means no message.
pub export fn glowcap_driver_last_error(out_buf: ?[*]u8, cap: usize) usize {
    return shared.lastErrorRead(out_buf, cap);
}

/// Copy the preceding driver operation's typed local cause without clearing it.
/// A null output is a no-op. An operation with no named cause has zero fields.
pub export fn glowcap_driver_last_error_cause(out_cause: ?*shared.GlowcapBreakCause) void {
    if (out_cause) |out| out.* = shared.GlowcapBreakCause.fromCore(shared.lastErrorCause());
}

/// Clear this archive's per-thread last-error message.
pub export fn glowcap_driver_clear_last_error() void {
    shared.lastErrorClear();
}
