//! C-stable transport provider packages. A package contains one or more
//! profiles, each tagged with the execution model it implements.
//! Stream transports keep per-listener/per-connection handles and readiness
//! descriptors. Multiplexed transports keep one shared readiness descriptor and
//! stable connection ids through `GlowcapMultiplexedTransport`. The driver normalizes
//! registration and locator semantics, not incompatible ownership models.
//!
//! Handle-producing callbacks transfer outputs only when they return
//! `GLOWCAP_OK`. On every other status the provider retains and cleans any
//! partial work and leaves output slots untouched. `finish_connect` and
//! `finish_listen` consume their input attempt on every return. Cancel is only
//! for an attempt that was never passed to finish.

const std = @import("std");
const model = @import("model");
const foundation = @import("foundation");
const locator = @import("locator.zig");
const locator_adapter = @import("locator_adapter.zig");
const codes = @import("result.zig");

pub const GLOWCAP_TRANSPORT_PROVIDER_ABI_VERSION: u32 = 1;

/// accept or finish_accept retired one arrival. The failure slot holds its original result.
pub const GLOWCAP_ACCEPT_ARRIVAL_FAILED: i32 = 1;
pub const GLOWCAP_TRANSPORT_PROFILE_ABI_VERSION: u32 = 1;
pub const GLOWCAP_STREAM_TRANSPORT_ABI_VERSION: u32 = 1;
/// `try_read` / `try_write` result when the operation cannot progress
/// without blocking, for stream and multiplexed tables alike. Distinct from 0
/// (clean end of stream on read. A full window's zero-byte write) and -1 (a
/// dead connection). The same value as the Zig contract's
/// `net.multiplexed_resident.would_block` and the iroh sidecar's
/// `GLOWCAP_IROH_WOULD_BLOCK`, so trampolines pass results through unchanged.
pub const GLOWCAP_TRANSPORT_WOULD_BLOCK: isize = -2;
pub const GLOWCAP_LISTEN_READY: u32 = 0;
pub const GLOWCAP_LISTEN_PENDING: u32 = 1;
pub const GLOWCAP_TRANSPORT_EXEC_STREAM: u32 = 1;
pub const GLOWCAP_TRANSPORT_EXEC_MULTIPLEXED: u32 = 2;

pub const GLOWCAP_DESIGNATOR_SCHEME_ADDRESS: u32 = 0;
pub const GLOWCAP_DESIGNATOR_SCHEME_KEY: u32 = 1;

pub const GLOWCAP_SEALED_CHANNEL_NONE: u32 = 0;
pub const GLOWCAP_SEALED_CHANNEL_NOISE_XK: u32 = 1;

pub const GLOWCAP_WIRE_FRAMING_BYTE_STREAM: u32 = 0;
pub const GLOWCAP_WIRE_FRAMING_MESSAGE: u32 = 1;

/// Optional carrier acquisition or byte-lifecycle phase on a structured
/// provider failure. Zero means that this provider cannot name a carrier
/// phase. Progress states such as would-block never use this field.
pub const GLOWCAP_CARRIER_PHASE_NONE: u32 = 0;
pub const GLOWCAP_CARRIER_PHASE_RESOLVE: u32 = 1;
pub const GLOWCAP_CARRIER_PHASE_CONNECT: u32 = 2;
pub const GLOWCAP_CARRIER_PHASE_SECURE_HANDSHAKE: u32 = 3;
pub const GLOWCAP_CARRIER_PHASE_WEBSOCKET_UPGRADE: u32 = 4;
pub const GLOWCAP_CARRIER_PHASE_REGISTRATION: u32 = 5;
pub const GLOWCAP_CARRIER_PHASE_RECEIVE: u32 = 6;
pub const GLOWCAP_CARRIER_PHASE_TRANSMIT: u32 = 7;
pub const GLOWCAP_CARRIER_PHASE_SHUTDOWN: u32 = 8;

/// The C code for a carrier-failure phase, derived from the enum tag name so
/// the driver archive and every provider archive encode from this one table
/// rather than each keeping a hand-written switch. A phase with no constant
/// here fails to compile at the caller instead of shipping an unknown code.
pub fn carrierPhaseCode(phase: anytype) u32 {
    return switch (phase) {
        inline else => |tag| @field(@This(), "GLOWCAP_CARRIER_PHASE_" ++ upperTag(@tagName(tag))),
    };
}

/// `carrierPhaseCode` for a failure that may not be carrier-owned: NONE when
/// no phase names it.
pub fn optionalCarrierPhaseCode(phase: anytype) u32 {
    return carrierPhaseCode(phase orelse return GLOWCAP_CARRIER_PHASE_NONE);
}

fn upperTag(comptime name: []const u8) *const [name.len]u8 {
    comptime {
        var buf: [name.len]u8 = undefined;
        _ = std.ascii.upperString(&buf, name);
        const frozen = buf;
        return &frozen;
    }
}
pub const GLOWCAP_CARRIER_DETAIL_PEER_ALERT: u32 = 1 << 0;
pub const GLOWCAP_CARRIER_DETAIL_ENGINE_CODE: u32 = 1 << 1;

/// Locator and channel semantics for one transport symbol. A provider entry
/// points at one profile and one execution implementation, keeping semantic
/// authority independent of the implementation's I/O model.
pub const GlowcapTransportProfile = extern struct {
    abi_version: u32,
    struct_size: usize,
    transport_name: ?[*]const u8,
    transport_name_len: usize,
    designator_scheme: u32,
    sealed_channel: u32,
    wire_framing: u32,
    max_packet_bytes: usize,
};

/// Borrowed provider-owned configuration for one dial or listener operation.
/// The driver validates the null/size shape and forwards it unchanged to the
/// provider selected by the locator or transport symbol. The provider owns the
/// payload type and must copy any values retained after the start callback.
/// A null pointer with size zero means inherit provider defaults.
pub const GlowcapTransportOperationOptions = extern struct {
    data: ?*const anyopaque,
    size: usize,
};

/// Where one dial came from, borrowed for the start callback. A handoff dial
/// follows a reference an open session handed over, and `introducer` is the
/// designator that session's partner signed in its hello. A provider whose
/// connect needs an outside party, as WebRTC signaling does, routes by it. The
/// driver passes a null origin for a dial the application started itself, for
/// a handoff whose introducing session has closed, and for a partner that
/// signed no designator.
pub const GlowcapDialOrigin = extern struct {
    introducer: ?[*]const u8,
    introducer_len: usize,
};

/// Project a driver dial origin into its C layout, or null when it names no
/// introducer.
pub fn projectDialOrigin(origin: anytype, storage: *GlowcapDialOrigin) ?*const GlowcapDialOrigin {
    const introducer = origin.introducer orelse return null;
    storage.* = .{ .introducer = introducer.ptr, .introducer_len = introducer.len };
    return storage;
}

/// The introducer a start callback received, or null.
pub fn dialOriginIntroducer(origin: ?*const GlowcapDialOrigin) ?[]const u8 {
    const value = origin orelse return null;
    const ptr = value.introducer orelse return null;
    return ptr[0..value.introducer_len];
}

/// Structured failure output for provider callbacks that expose this output.
/// Stream try callbacks touch the output only to return a complete failure.
/// Other callbacks receive caller-owned storage and leave it empty on success.
/// On failure, `result` matches the returned GLOWCAP_ERR_* status and
/// `primary_name` names the provider's exact cause. A non-zero
/// `secondary_count` carries the first cleanup/consequence name and its stable
/// result. Later consequences are represented by the count. Cause names are
/// immutable process-lifetime identifiers (normally string literals), allowing
/// the driver to retain them without allocating or copying on the wire path.
pub const GlowcapProviderFailure = extern struct {
    result: i32,
    carrier_phase: u32,
    carrier_detail_flags: u32,
    carrier_verification_flags: u32,
    carrier_peer_alert: u32,
    carrier_engine_code: i32,
    primary_name: ?[*]const u8,
    primary_name_len: usize,
    secondary_result: i32,
    secondary_name: ?[*]const u8,
    secondary_name_len: usize,
    secondary_count: u32,
};

pub fn emptyProviderFailure() GlowcapProviderFailure {
    return .{
        .result = 0,
        .carrier_phase = GLOWCAP_CARRIER_PHASE_NONE,
        .carrier_detail_flags = 0,
        .carrier_verification_flags = 0,
        .carrier_peer_alert = 0,
        .carrier_engine_code = 0,
        .primary_name = null,
        .primary_name_len = 0,
        .secondary_result = 0,
        .secondary_name = null,
        .secondary_name_len = 0,
        .secondary_count = 0,
    };
}

/// Move a connection's retained provider failure into the caller's slot and
/// clear it, so one take reports each failure exactly once. Every provider
/// archive's `take_failure` callback is this over its own connection type.
pub fn takeProviderFailure(failure: *GlowcapProviderFailure, out_failure: ?*GlowcapProviderFailure) void {
    const slot = out_failure orelse return;
    slot.* = failure.*;
    failure.* = std.mem.zeroes(GlowcapProviderFailure);
}

/// Take one more reference on a lease-counted payload, or refuse when the
/// last one is already gone: a payload whose count reached zero is being
/// torn down, and reviving it from a late retain would hand the caller
/// memory about to be freed.
pub fn retainLive(references: *std.atomic.Value(usize)) bool {
    var current = references.load(.acquire);
    while (current != 0) {
        if (references.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |observed| {
            current = observed;
        } else return true;
    }
    return false;
}

/// The provider table's `retain` callback for a lease context that is a
/// `*Payload` with a `retain` method: a null context is refused as a null
/// pointer, and a payload past its last reference is refused as closed.
pub fn retainCallback(comptime Payload: type) fn (?*anyopaque, ?*GlowcapProviderFailure) callconv(.c) i32 {
    return struct {
        fn retain(ctx: ?*anyopaque, out_failure: ?*GlowcapProviderFailure) callconv(.c) i32 {
            const payload: *Payload = @ptrCast(@alignCast(ctx orelse {
                setProviderFailure(out_failure, codes.GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
                return codes.GLOWCAP_ERR_NULL_POINTER;
            }));
            if (payload.retain()) return codes.GLOWCAP_OK;
            setProviderFailure(out_failure, codes.GLOWCAP_ERR_CLOSED, error.Closed);
            return codes.GLOWCAP_ERR_CLOSED;
        }
    }.retain;
}

/// The provider table's `cancel_connect` or `cancel_listen` callback for an
/// attempt that holds its `completion` and its owner's `tasks`: a completion
/// that was still pending is cancelled and its operation cancelled with it,
/// and one that already settled has its finished operation reaped. A null
/// attempt is a no-op, since cancel is only for an attempt never passed to
/// finish.
pub fn cancelCallback(comptime Attempt: type) fn (?*anyopaque, ?*GlowcapProviderFailure) callconv(.c) i32 {
    return struct {
        fn cancel(attempt_raw: ?*anyopaque, _: ?*GlowcapProviderFailure) callconv(.c) i32 {
            const attempt: *Attempt = @ptrCast(@alignCast(attempt_raw orelse return codes.GLOWCAP_OK));
            if (attempt.completion.cancel())
                _ = attempt.owner.tasks.reap(&attempt.operation)
            else
                _ = attempt.owner.tasks.cancel(&attempt.operation);
            return codes.GLOWCAP_OK;
        }
    }.cancel;
}

pub fn setProviderFailure(out: ?*GlowcapProviderFailure, result: i32, cause: anyerror) void {
    const slot = out orelse return;
    const name = @errorName(cause);
    slot.* = emptyProviderFailure();
    slot.result = result;
    slot.primary_name = name.ptr;
    slot.primary_name_len = name.len;
}

/// Project one neutral failure chain onto the fixed provider callback record.
/// The callback's returned status remains the primary classification authority.
/// `secondaryResult` supplies the transport family's stable classification for
/// the first later consequence. Names come from the chain so a failure that
/// crossed an earlier archive boundary is not flattened back to its Zig proxy
/// error name.
pub fn setProviderFailureChain(
    out: ?*GlowcapProviderFailure,
    result: i32,
    failure: foundation.FailureChain,
    secondaryResult: anytype,
) void {
    const slot = out orelse return;
    slot.* = emptyProviderFailure();
    const primary_name = failure.primaryName();
    slot.result = result;
    slot.primary_name = primary_name.ptr;
    slot.primary_name_len = primary_name.len;
    const secondary = failure.secondary_cause orelse return;
    const secondary_name = failure.secondaryName().?;
    slot.secondary_result = secondaryResult(secondary);
    slot.secondary_name = secondary_name.ptr;
    slot.secondary_name_len = secondary_name.len;
    slot.secondary_count = failure.secondary_count;
}

pub fn failProviderChain(
    out: ?*GlowcapProviderFailure,
    result: i32,
    failure: foundation.FailureChain,
    secondaryResult: anytype,
) i32 {
    setProviderFailureChain(out, result, failure, secondaryResult);
    return result;
}

/// Project a nonblocking transfer's outcome onto a provider `try_read` or
/// `try_write` result: the byte count, `GLOWCAP_TRANSPORT_WOULD_BLOCK`, or -1
/// with the cause of this transfer written to the caller's output.
pub fn tryOutcome(failure: ?*GlowcapProviderFailure, outcome: anyerror!usize) isize {
    const moved = outcome catch |err| {
        if (err == error.WouldBlock) return GLOWCAP_TRANSPORT_WOULD_BLOCK;
        setProviderFailure(failure, codes.GLOWCAP_ERR_IO, err);
        return -1;
    };
    return @intCast(moved);
}

/// Report a refused null buffer on this transfer.
pub fn failNullBuffer(failure: ?*GlowcapProviderFailure) isize {
    setProviderFailure(failure, codes.GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
    return -1;
}

pub fn providerFailureEmpty(report: GlowcapProviderFailure) bool {
    return report.result == 0 and report.carrier_phase == GLOWCAP_CARRIER_PHASE_NONE and
        report.carrier_detail_flags == 0 and report.carrier_verification_flags == 0 and
        report.carrier_peer_alert == 0 and report.carrier_engine_code == 0 and
        report.primary_name == null and report.primary_name_len == 0 and
        report.secondary_result == 0 and report.secondary_name == null and
        report.secondary_name_len == 0 and report.secondary_count == 0;
}

pub fn failProvider(out: ?*GlowcapProviderFailure, result: i32, cause: anyerror) i32 {
    setProviderFailure(out, result, cause);
    return result;
}

/// Lend the locator only for the duration of the sink call. The provider
/// still owns the bytes. Large hint sets need temporary view storage even
/// when the sink refuses the locator.
pub fn publishLocator(
    allocator: std.mem.Allocator,
    value: model.PeerLocator,
    sink_ctx: ?*anyopaque,
    sink: locator.GlowcapLocatorSinkFn,
    out_failure: ?*GlowcapProviderFailure,
) i32 {
    var hints: [locator_adapter.inline_hint_capacity]locator.GlowcapLocatorHintView = undefined;
    var projection = locator_adapter.Projection.init(allocator, value, &hints) catch |err|
        return failProvider(out_failure, codes.locatorAdapterErrorCode(err), err);
    defer projection.deinit(allocator);
    return sink(sink_ctx, &projection.view);
}

pub fn operationOptionsAreInherited(raw: ?*const GlowcapTransportOperationOptions) bool {
    const options = raw orelse return true;
    return options.data == null and options.size == 0;
}

/// Project the model-owned locator/channel semantics into their C layout.
/// Transport archives call this rather than maintaining parallel switches.
pub fn profileFromMetadata(metadata: model.transport.Metadata) GlowcapTransportProfile {
    return .{
        .abi_version = GLOWCAP_TRANSPORT_PROFILE_ABI_VERSION,
        .struct_size = @sizeOf(GlowcapTransportProfile),
        .transport_name = metadata.symbol.ptr,
        .transport_name_len = metadata.symbol.len,
        .designator_scheme = switch (metadata.designator_scheme) {
            .address => GLOWCAP_DESIGNATOR_SCHEME_ADDRESS,
            .key => GLOWCAP_DESIGNATOR_SCHEME_KEY,
        },
        .sealed_channel = if (metadata.sealed_channel)
            GLOWCAP_SEALED_CHANNEL_NOISE_XK
        else
            GLOWCAP_SEALED_CHANNEL_NONE,
        .wire_framing = switch (metadata.wire_framing) {
            .byte_stream => GLOWCAP_WIRE_FRAMING_BYTE_STREAM,
            .message => GLOWCAP_WIRE_FRAMING_MESSAGE,
        },
        .max_packet_bytes = metadata.max_packet_bytes,
    };
}

pub const GlowcapStreamStartConnectFn = *const fn (
    ctx: ?*anyopaque,
    locator_view: ?*const locator.GlowcapLocatorView,
    options: ?*const GlowcapTransportOperationOptions,
    out_attempt: ?*?*anyopaque,
    out_readiness_fd: ?*i32,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

pub const GlowcapStreamFinishConnectFn = *const fn (
    attempt: ?*anyopaque,
    out_conn: ?*?*anyopaque,
    out_readiness_fd: ?*i32,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

pub const GlowcapStreamCancelConnectFn = *const fn (
    attempt: ?*anyopaque,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

pub const GlowcapStreamFinishListenFn = *const fn (
    attempt: ?*anyopaque,
    out_listener: ?*?*anyopaque,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

pub const GlowcapStreamCancelListenFn = *const fn (
    attempt: ?*anyopaque,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

/// Tagged ownership result shared by stream and multiplexed listener setup.
/// READY carries only `listener`. Stream PENDING carries `attempt` plus a
/// readiness descriptor. Multiplexed PENDING carries neither because its
/// driver-minted route id and shared descriptor already identify completion.
/// A provider may return PENDING only when its execution table supplies the
/// complete finish/cancel listener-completion pair.
pub const GlowcapListenResult = extern struct {
    state: u32,
    listener: ?*anyopaque,
    attempt: ?*anyopaque,
    readiness_fd: i32,
};

pub const GlowcapStreamListenFn = *const fn (
    ctx: ?*anyopaque,
    requested_designator: ?[*]const u8,
    requested_designator_len: usize,
    identity_designator: ?[*]const u8,
    identity_designator_len: usize,
    options: ?*const GlowcapTransportOperationOptions,
    out_result: ?*GlowcapListenResult,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

pub const GlowcapStreamListenerWaitFn = *const fn (
    ctx: ?*anyopaque,
    listener: ?*anyopaque,
    timeout_ms: i32,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

pub const GlowcapStreamListenerReadinessFdFn = *const fn (
    ctx: ?*anyopaque,
    listener: ?*anyopaque,
) callconv(.c) i32;

/// Project one listener's complete locator through a synchronous sink. The
/// callback context is the provider-owned stream or multiplexed listener handle.
/// Provider may keep every projected view on its stack.
pub const GlowcapTransportListenerLocatorFn = *const fn (
    listener_ctx: ?*anyopaque,
    sink_ctx: ?*anyopaque,
    sink: locator.GlowcapLocatorSinkFn,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

/// Validate and canonicalize a replacement locator for an active listener,
/// projecting the provider-owned result through the synchronous sink.
pub const GlowcapTransportListenerAdvertiseFn = *const fn (
    listener_ctx: ?*anyopaque,
    locator_view: ?*const locator.GlowcapLocatorView,
    sink_ctx: ?*anyopaque,
    sink: locator.GlowcapLocatorSinkFn,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

/// Query or copy opaque provider-owned listener restoration state. Writes the
/// complete size to `out_len`. A short output is untouched and returns
/// `GLOWCAP_ERR_BUFFER_TOO_SMALL`.
pub const GlowcapTransportListenerRestorationStateFn = *const fn (
    listener_ctx: ?*anyopaque,
    out: ?[*]u8,
    cap: usize,
    out_len: ?*usize,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

pub const GlowcapStreamAcceptFn = *const fn (
    ctx: ?*anyopaque,
    listener: ?*anyopaque,
    out_conn: ?*?*anyopaque,
    out_readiness_fd: ?*i32,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

pub const GlowcapStreamListenerCloseFn = *const fn (
    ctx: ?*anyopaque,
    listener: ?*anyopaque,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

/// Read into `out` without blocking: 1..cap bytes, 0 at end of stream, -1 on
/// a dead connection (optionally write its cause to `out_failure`), or
/// `GLOWCAP_TRANSPORT_WOULD_BLOCK` until the connection's readiness
/// descriptor is readable again. On -1 the provider may write a complete
/// report. The caller initializes only its result to zero.
pub const GlowcapStreamTryReadFn = *const fn (
    ctx: ?*anyopaque,
    conn: ?*anyopaque,
    out: ?[*]u8,
    cap: usize,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) isize;

/// Write from `bytes` without blocking: 1..len bytes consumed (the provider
/// owns them once counted), -1 on a dead connection, or
/// `GLOWCAP_TRANSPORT_WOULD_BLOCK` until the readiness descriptor is writable.
/// The failure output follows the same rules as `try_read`.
pub const GlowcapStreamTryWriteFn = *const fn (
    ctx: ?*anyopaque,
    conn: ?*anyopaque,
    bytes: ?[*]const u8,
    len: usize,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) isize;

pub const GlowcapStreamConnCloseFn = *const fn (
    ctx: ?*anyopaque,
    conn: ?*anyopaque,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;

/// Optional. Claim an independently retained connection failure into
/// `out_failure`. Write the all-zero value when no failure remains.
pub const GlowcapStreamConnTakeFailureFn = *const fn (
    ctx: ?*anyopaque,
    conn: ?*anyopaque,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) void;

/// End writes without consuming the connection. One keeps the read side
/// alive until EOF or the existing deadline. Zero requests immediate close.
pub const GlowcapStreamFinishWritesFn = *const fn (ctx: ?*anyopaque, conn: ?*anyopaque) callconv(.c) u32;

/// One byte-stream transport profile. Reading, writing and closing are required.
/// Staged dial and the base listener capability are each complete or absent
/// operation groups. Listener completion is a separate optional finish/cancel
/// pair. Without it `listen` must return READY. A
/// dial attempt owns its readiness descriptor until exactly one finish or
/// cancel consumes it, and a PENDING listener attempt has the same ownership
/// rule. Callbacks
/// return `GLOWCAP_OK` or a `GLOWCAP_ERR_*` value except `try_read` and
/// `try_write`, whose byte-count contract is explicit. Handles and
/// descriptors remain provider-owned until the matching close callback. A
/// connection's readiness descriptor reports when `try_read` or `try_write`
/// can progress, so one thread drives every connection.
pub const GlowcapStreamTransport = extern struct {
    abi_version: u32,
    struct_size: usize,
    ctx: ?*anyopaque,
    start_connect: ?GlowcapStreamStartConnectFn,
    finish_connect: ?GlowcapStreamFinishConnectFn,
    cancel_connect: ?GlowcapStreamCancelConnectFn,
    listen: ?GlowcapStreamListenFn,
    finish_listen: ?GlowcapStreamFinishListenFn = null,
    cancel_listen: ?GlowcapStreamCancelListenFn = null,
    listener_wait_acceptable: ?GlowcapStreamListenerWaitFn,
    listener_readiness_fd: ?GlowcapStreamListenerReadinessFdFn,
    listener_locator: ?GlowcapTransportListenerLocatorFn,
    listener_advertise: ?GlowcapTransportListenerAdvertiseFn,
    listener_restoration_state: ?GlowcapTransportListenerRestorationStateFn = null,
    accept: ?GlowcapStreamAcceptFn,
    listener_close: ?GlowcapStreamListenerCloseFn,
    try_read: ?GlowcapStreamTryReadFn,
    try_write: ?GlowcapStreamTryWriteFn,
    conn_close: ?GlowcapStreamConnCloseFn,
    conn_take_failure: ?GlowcapStreamConnTakeFailureFn,
    finish_writes: ?GlowcapStreamFinishWritesFn = null,
};

/// One tagged package entry. `implementation` points to
/// `GlowcapStreamTransport` for STREAM or `GlowcapMultiplexedTransport` for
/// MULTIPLEXED. Multiplexed entries in one package share a runtime exactly when they
/// point to the same implementation table. The table's context and callbacks
/// then have one lease, readiness descriptor, and connection namespace.
pub const GlowcapTransportProviderEntry = extern struct {
    profile: ?*const GlowcapTransportProfile,
    execution_model: u32,
    implementation: ?*const anyopaque,
};

pub const GlowcapTransportRetainFn = *const fn (
    ctx: ?*anyopaque,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;
pub const GlowcapTransportReleaseFn = *const fn (
    ctx: ?*anyopaque,
    out_failure: ?*GlowcapProviderFailure,
) callconv(.c) i32;
/// Decide whether two packages produced by this provider implementation carry
/// the same effective configuration, apart from which profiles each one
/// registers. The driver calls this only when both packages use this exact
/// callback and name a profile in common. Return 1 for equivalent and 0 for
/// different.
pub const GlowcapTransportProviderSameConfigurationFn = *const fn (
    ctx: ?*anyopaque,
    other_ctx: ?*anyopaque,
) callconv(.c) u8;

/// A provider package installed atomically through the driver's generic
/// registration verb. The driver copies every table and retains one package
/// lease before publication. It releases that lease only after all listeners,
/// connections, and copied callbacks have retired. A profile an installed
/// package already serves stays with that package when `same_configuration`
/// is the same function and reports equivalent package contexts. The driver
/// then installs only the profiles nothing serves yet. When there are none it
/// releases the lease it retained before returning. Any other overlap is
/// refused and installs nothing.
pub const GlowcapTransportProvider = extern struct {
    abi_version: u32,
    struct_size: usize,
    entries: ?[*]const GlowcapTransportProviderEntry,
    entry_count: usize,
    lease_ctx: ?*anyopaque,
    same_configuration: ?GlowcapTransportProviderSameConfigurationFn,
    retain: ?GlowcapTransportRetainFn,
    release: ?GlowcapTransportReleaseFn,
};
