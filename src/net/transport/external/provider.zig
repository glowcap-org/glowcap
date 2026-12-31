//! The contract a foreign stream provider meets to run on a completion loop.
//!
//! A provider owns its connections, their bytes, and one readiness
//! descriptor per pending dial, listener, or connection, and a listener's is
//! never shared with a dial or a connection: the adapter waits on a listener's
//! apart from the others (`completion.Interest.listener`), and the io_uring
//! backend refuses a dial or connection poll on a descriptor a listener holds
//! (`error.DescriptorBusy`). Every verb returns
//! at once: a dial or listen that cannot finish yet hands back an attempt and
//! the descriptor that turns readable when it can, and reads and writes
//! report would-block until the connection's descriptor is ready. The
//! adapter in `completion.zig` waits on those descriptors through its
//! platform backend and never reads or closes them itself.
//!
//! `c_abi/driver/provider_registry/stream_completion.zig` implements this
//! contract over a C `GlowcapStreamTransport` table (ADR-0024).

const std = @import("std");
const foundation = @import("foundation");
const crypto = @import("crypto");
const model = @import("model");
const completion = @import("../../completion/loop.zig");
const netlayer = @import("../../netlayer.zig");
const carrier_failure = @import("../../carrier_failure.zig");

/// The durable key of the Host a provider listener serves.
pub const PeerKey = crypto.PeerKey;

/// A provider-owned handle and the descriptor that reports its readiness.
pub const Handle = struct {
    ptr: *anyopaque,
    fd: i32,
};

/// A dial that has started.
pub const Started = union(enum) {
    /// Finished at once.
    ready: Handle,
    /// Call the matching finish verb once `fd` turns readable.
    pending: Handle,
    failed: anyerror,
};

/// A dial or accept that has finished.
pub const Finished = union(enum) {
    ready: Handle,
    failed: anyerror,
};

/// A retired arrival leaves the listener usable. A listener failure is
/// reported to its own waiter. Both carry the provider's original cause.
pub const AcceptFinished = union(enum) {
    ready: Handle,
    would_block,
    arrival_failed: foundation.FailureChain,
    failed: foundation.FailureChain,
};

/// A listen that has started. A failure carries the provider's exact chain,
/// because the listener's caller reports its cause by name.
pub const ListenStarted = union(enum) {
    /// Finished at once.
    ready: Handle,
    /// Call `finish_listen` once `fd` turns readable.
    pending: Handle,
    failed: foundation.FailureChain,
};

/// A listen that has finished.
pub const ListenFinished = union(enum) {
    ready: Handle,
    failed: foundation.FailureChain,
};

/// Provider implementors are unknown at this declaration, so the listener
/// locator verbs keep `anyerror` return sets.
pub const VTable = struct {
    start_connect: *const fn (ctx: *anyopaque, locator: model.PeerLocator) Started,
    /// Consumes `attempt` on every return.
    finish_connect: *const fn (ctx: *anyopaque, attempt: *anyopaque) Finished,
    cancel_connect: *const fn (ctx: *anyopaque, attempt: *anyopaque) void,
    /// Null when the provider cannot listen. The listener verbs below are then
    /// null too. `identity` is the durable name of the Host the listener
    /// serves, which a key-designated profile publishes.
    listen: ?*const fn (ctx: *anyopaque, designator: []const u8, identity: ?crypto.DurableName) ListenStarted = null,
    finish_listen: ?*const fn (ctx: *anyopaque, attempt: *anyopaque) ListenFinished = null,
    cancel_listen: ?*const fn (ctx: *anyopaque, attempt: *anyopaque) void = null,
    /// Called after the listener's descriptor turns readable.
    accept: ?*const fn (ctx: *anyopaque, listener: *anyopaque) AcceptFinished = null,
    listener_close: ?*const fn (ctx: *anyopaque, listener: *anyopaque) void = null,
    /// The listener's dialable locator, owned by `allocator`.
    listener_locator: ?*const fn (ctx: *anyopaque, listener: *anyopaque, allocator: std.mem.Allocator) anyerror!model.PeerLocator = null,
    /// Validate a locator the listener may advertise instead, returning its
    /// canonical form owned by `allocator`. Null accepts only the listener's
    /// own transport and designator.
    listener_canonicalize: ?*const fn (ctx: *anyopaque, listener: *anyopaque, allocator: std.mem.Allocator, candidate: model.PeerLocator) anyerror!model.PeerLocator = null,
    /// Query or copy the opaque state that restores the listener's address.
    /// Null means the provider keeps none.
    listener_restoration_state: ?*const fn (ctx: *anyopaque, listener: *anyopaque, out: []u8) netlayer.ListenerRestorationOutcome = null,
    /// A failed transfer can supply its exact cause in detail. Other results leave it alone.
    try_read: *const fn (ctx: *anyopaque, conn: *anyopaque, buf: []u8, detail: *?carrier_failure.Report) completion.TryRead,
    try_write: *const fn (ctx: *anyopaque, conn: *anyopaque, bytes: []const u8, detail: *?carrier_failure.Report) completion.TryWrite,
    /// Claim an independently retained connection failure once. Transfer failures
    /// belong to the operation that returned them.
    conn_take_failure: ?*const fn (ctx: *anyopaque, conn: *anyopaque) ?carrier_failure.Report = null,
    /// Releases `conn` and its descriptor, once, through the one close this
    /// provider declares. The choice also decides which connections can hand
    /// a close failure to a waiting caller: only `reporting` ones.
    conn_close: Close,
    /// End writes without consuming the handle. Only a successful
    /// half-close leaves an input stream to drain.
    finish_writes: ?*const fn (ctx: *anyopaque, conn: *anyopaque) bool = null,

    /// A provider's one close.
    pub const Close = union(enum) {
        /// A teardown failure is the provider's to record. Nothing waits.
        plain: *const fn (ctx: *anyopaque, conn: *anyopaque) void,
        /// Reports a teardown failure to `recipient`: `caller` returns it, and
        /// `sink` delivers it to the provider's own sink and returns null.
        reporting: *const fn (ctx: *anyopaque, conn: *anyopaque, recipient: CloseRecipient) ?carrier_failure.Report,
    };

    /// Release `conn` and return the failure the provider's close reports to
    /// the caller. A `plain` close has none to return.
    pub fn closeToCaller(self: *const VTable, ctx: *anyopaque, conn: *anyopaque) ?carrier_failure.Report {
        switch (self.conn_close) {
            .plain => |close| close(ctx, conn),
            .reporting => |close| return close(ctx, conn, .caller),
        }
        return null;
    }

    /// Release `conn` with no waiting caller: a failure goes to the
    /// provider's sink, so none returns.
    pub fn closeToSink(self: *const VTable, ctx: *anyopaque, conn: *anyopaque) void {
        switch (self.conn_close) {
            .plain => |close| close(ctx, conn),
            .reporting => |close| {
                const returned = close(ctx, conn, .sink);
                std.debug.assert(returned == null);
            },
        }
    }
};

/// Who receives a close failure: the waiting caller, or the provider's sink.
pub const CloseRecipient = enum { caller, sink };

/// One foreign provider serving one transport symbol.
pub const Provider = struct {
    transport: []const u8,
    ctx: *anyopaque,
    vtable: *const VTable,
};
