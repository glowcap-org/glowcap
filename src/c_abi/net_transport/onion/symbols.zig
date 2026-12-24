//! The annotated symbol inventory of `libglowcap_net_transport_onion`: the
//! crossing semantics a language FFI table cannot reflect from the C signature
//! alone.
//!
//! Every export has one row here, in the TS table's reading order.
//! `archive_contract.fingerprint` holds this inventory and the export set to
//! each other in both directions at compile time.

const shared = @import("c_abi_shared");

pub const Symbol = shared.symbols.Symbol;

pub const symbols = [_]Symbol{
    .{ .name = "glowcap_onion_archive_fingerprint" },
    .{ .name = "glowcap_onion_last_error", .out_params = &.{0} },
    .{ .name = "glowcap_onion_transport_provider", .out_params = &.{1} },
    .{ .name = "glowcap_onion_netlayer_new", .out_params = &.{1} },
    .{ .name = "glowcap_onion_netlayer_shutdown" },
    .{
        .name = "glowcap_onion_netlayer_release",
        .out_params = &.{ 1, 3 },
        .blocking = true,
        .nonblocking = true,
    },
    // Every row below reaches Tor, so each is both `blocking` (it may park the
    // calling OS thread) and `nonblocking` (a JS runtime must dispatch it off the
    // event loop). The second mark makes the TypeScript surface's Tor-reaching
    // methods async.
    //
    // No JS runtime ships its own Tor client, so the onion surface
    // dispatches these calls away from Deno's event loop. TCP and inproc use the
    // same rule for their raw Zig frame shuttles, while their high-level hosts
    // prefer the JS runtime's own async sockets.
    // Every release is a completion barrier and is dispatched off-thread:
    // netlayer release joins connect/listen tasks, connection release joins
    // frame I/O, and listener release joins accept before withdrawing the
    // undetached service.
    .{
        .name = "glowcap_onion_connect",
        .out_params = &.{ 5, 6, 8 },
        .blocking = true,
        .nonblocking = true,
    },
    .{
        .name = "glowcap_onion_listen",
        .out_params = &.{ 1, 3, 4, 6, 7, 8, 10 },
        .blocking = true,
        .nonblocking = true,
    },
    .{
        .name = "glowcap_onion_listener_wait",
        .out_params = &.{ 2, 3, 5 },
        .blocking = true,
        .nonblocking = true,
    },
    // The readiness half: both return at once, so neither is blocking in either
    // sense. An embedder that polls these and takes arrivals with
    // `glowcap_onion_accept_ready` never waits in a call, so the transport stays
    // usable from an event loop.
    .{ .name = "glowcap_onion_listener_readiness_fd", .out_params = &.{1} },
    .{ .name = "glowcap_onion_conn_readiness_fd", .out_params = &.{1} },
    .{
        .name = "glowcap_onion_accept",
        .out_params = &.{ 3, 4, 6 },
        .blocking = true,
        .nonblocking = true,
    },
    .{ .name = "glowcap_onion_accept_ready", .out_params = &.{ 3, 4, 6 } },
    .{
        .name = "glowcap_onion_conn_read_frame",
        .out_params = &.{ 1, 2, 4 },
        .blocking = true,
        .nonblocking = true,
    },
    .{
        .name = "glowcap_onion_conn_write_frame",
        .out_params = &.{ 2, 4 },
        .blocking = true,
        .nonblocking = true,
    },
    .{ .name = "glowcap_onion_conn_shutdown" },
    .{ .name = "glowcap_onion_conn_release", .out_params = &.{ 1, 3 }, .blocking = true, .nonblocking = true },
    .{ .name = "glowcap_onion_listener_shutdown" },
    .{
        .name = "glowcap_onion_listener_release",
        .out_params = &.{ 1, 3 },
        .blocking = true,
        .nonblocking = true,
    },
    .{
        .name = "glowcap_onion_clear_last_error",
    },
    .{
        .name = "glowcap_onion_netlayer_new_in",
    },
};
