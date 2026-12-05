//! Select the CLI's direct TCP or relay listener transport.
//!
//! The choice is made in two steps so a refusal comes before any effect:
//! `choose` reads only the flags and the environment and refuses what the
//! listener cannot use, and `build` then makes the transport the choice names.

const glowcap = @import("glowcap");
const ctx_mod = @import("../ctx.zig");
const relay_runtime = @import("relay_runtime.zig");

const Ctx = ctx_mod.Ctx;

/// Loopback on a port the kernel picks.
pub const default_bind = "127.0.0.1:0";

/// The listener the flags ask for. Its strings borrow argv or the environment.
pub const Choice = union(enum) {
    /// Direct TCP on this `host:port`.
    tcp: []const u8,
    /// A relay listener that registers at `register_url` and advertises the
    /// dial route `dial_url`, which came from the flag or variable `dial_source`.
    relay: struct {
        register_url: []const u8,
        dial_url: []const u8,
        dial_source: []const u8,
    },
};

pub const ListenTarget = struct {
    transports: glowcap.driver.Transports,
    transport: []const u8,
    designator: []const u8,
};

/// A relay listener binds no socket, and a TCP listener advertises no relay
/// route, so a flag the chosen listener cannot use is refused, never dropped.
/// It makes nothing: each refusal is said once and returns `error.Usage`.
pub fn choose(
    ctx: *Ctx,
    bind_opt: ?[]const u8,
    register_url_opt: ?[]const u8,
    relay_url_opt: ?[]const u8,
) error{Usage}!Choice {
    const register_url = register_url_opt orelse {
        if (relay_url_opt != null) {
            ctx.logErr("--rendezvous-relay needs --rendezvous: it names the dial route of a relay listener. Add --rendezvous, or drop --rendezvous-relay to listen on TCP", .{});
            return error.Usage;
        }
        return .{ .tcp = bind_opt orelse default_bind };
    };
    if (bind_opt != null) {
        ctx.logErr("--bind and --rendezvous cannot be used together: a relay listener binds no socket. Drop one of them", .{});
        return error.Usage;
    }
    const dial_url = relay_url_opt orelse ctx.environ.get("GLOWCAP_RENDEZVOUS") orelse {
        ctx.logErr("--rendezvous requires --rendezvous-relay or GLOWCAP_RENDEZVOUS so its locator names a dialable route", .{});
        return error.Usage;
    };
    const dial_source = if (relay_url_opt != null) "--rendezvous-relay" else "GLOWCAP_RENDEZVOUS";
    relay_runtime.checkUrls(ctx, dial_url, dial_source, register_url) catch return error.Usage;
    return .{ .relay = .{ .register_url = register_url, .dial_url = dial_url, .dial_source = dial_source } };
}

/// Make the transport `choice` names. A relay choice fills `relay` with the
/// provider the listener leases, and leaves it null when that fails.
pub fn build(ctx: *Ctx, choice: Choice, relay: *?relay_runtime.Provider) !ListenTarget {
    const wanted = switch (choice) {
        .tcp => |designator| return .{
            .transports = .{ .symbols = &.{.tcp} },
            .transport = glowcap.ocapn.model.transport.tcp,
            .designator = designator,
        },
        .relay => |relay_choice| relay_choice,
    };
    relay.* = @as(relay_runtime.Provider, undefined);
    relay_runtime.init(ctx, &relay.*.?, wanted.dial_url, wanted.dial_source, wanted.register_url) catch |err| {
        relay.* = null;
        // The provider named the URL at fault: a caller's mistake.
        return if (err == error.InvalidRendezvousUrl) error.Usage else err;
    };
    return .{
        .transports = .{ .symbols = &.{.keyed_relay}, .relay = try relay.*.?.options(ctx.io) },
        .transport = glowcap.ocapn.model.transport.keyed_relay,
        .designator = "",
    };
}
