//! Select the CLI's direct TCP or relay listener transport.
//!
//! The choice is made in two steps so a refusal comes before any effect:
//! `choose` reads and checks every input the listener takes from the flags
//! and the environment, and `build` then makes the transport the choice
//! names from those checked values without checking them again.

const std = @import("std");
const glowcap = @import("glowcap");
const ctx_mod = @import("../ctx.zig");
const relay_runtime = @import("relay_runtime.zig");

const Ctx = ctx_mod.Ctx;

/// Loopback on a port the kernel picks.
pub const default_bind = "127.0.0.1:0";

/// The listener the flags ask for, every input checked. Its strings borrow
/// argv or the environment. A relay choice owns its trust until `deinit`.
pub const Choice = union(enum) {
    /// Direct TCP on this `host:port`, which parses as an IP address and port.
    tcp: []const u8,
    /// A relay listener that registers at `register_url`, advertises the dial
    /// route `dial_url`, and trusts the roots `trust` holds.
    relay: struct {
        register_url: []const u8,
        dial_url: []const u8,
        trust: relay_runtime.Trust,
    },

    /// Free what the choice read. Idempotent, so a caller can release the
    /// trust once `build` has copied it and again on its way out.
    pub fn deinit(self: *Choice, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .tcp => {},
            .relay => |*relay| relay.trust.deinit(gpa),
        }
    }
};

pub const ListenTarget = struct {
    transports: glowcap.driver.Transports,
    transport: []const u8,
    designator: []const u8,
};

/// A relay listener binds no socket, and a TCP listener advertises no relay
/// route, so a flag the chosen listener cannot use is refused, never dropped.
/// It reads the relay trust file and makes nothing: each refusal is said once
/// and returns `error.Usage`.
pub fn choose(
    ctx: *Ctx,
    bind_opt: ?[]const u8,
    register_url_opt: ?[]const u8,
    relay_url_opt: ?[]const u8,
) error{ Usage, OutOfMemory }!Choice {
    const register_url = register_url_opt orelse {
        if (relay_url_opt != null) {
            ctx.logErr("--rendezvous-relay needs --rendezvous: it names the dial route of a relay listener. Add --rendezvous, or drop --rendezvous-relay to listen on TCP", .{});
            return error.Usage;
        }
        const bind = bind_opt orelse default_bind;
        _ = glowcap.net.tcp.parseDesignator(bind) catch {
            ctx.logErr("--bind is not an IP address and port: {s}. Give one as in 127.0.0.1:0", .{bind});
            return error.Usage;
        };
        return .{ .tcp = bind };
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
    const trust = relay_runtime.readTrust(ctx) catch |err| switch (err) {
        error.RelayTrustRefused => return error.Usage,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .relay = .{ .register_url = register_url, .dial_url = dial_url, .trust = trust } };
}

/// Make the transport `choice` names. A relay choice fills `relay` with the
/// provider the listener leases, and leaves it null when that fails. It
/// reads nothing from the identity, so a caller builds before it makes one.
pub fn build(ctx: *Ctx, choice: *const Choice, relay: *?relay_runtime.Provider) !ListenTarget {
    const wanted = switch (choice.*) {
        .tcp => |designator| return .{
            .transports = .{ .symbols = &.{.tcp} },
            .transport = glowcap.ocapn.model.transport.tcp,
            .designator = designator,
        },
        .relay => |relay_choice| relay_choice,
    };
    relay.* = @as(relay_runtime.Provider, undefined);
    relay_runtime.init(ctx, &relay.*.?, wanted.dial_url, wanted.register_url, wanted.trust) catch |err| {
        relay.* = null;
        // The TLS runtime refused the trust file: a caller's mistake.
        return if (err == error.RelayTrustRefused) error.Usage else err;
    };
    const options = relay.*.?.options(ctx.io) catch |err| {
        // `init` says its own failures, so this is the one place this is said.
        ctx.logErr("listen: {s}", .{@errorName(err)});
        // Nothing leases the TLS runtime yet, and a refused release is said.
        _ = relay_runtime.deinitAndReport(ctx, &relay.*.?);
        relay.* = null;
        return err;
    };
    return .{
        .transports = .{ .symbols = &.{.keyed_relay}, .relay = options },
        .transport = glowcap.ocapn.model.transport.keyed_relay,
        .designator = "",
    };
}
