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
const Parsed = @import("../cmd/types.zig").Parsed;
const argv = @import("../argv.zig");
const exit_codes = @import("../exit_codes.zig");
const builtins = @import("builtins.zig");
const session_opts = @import("session_opts.zig");

/// Loopback on a port the kernel picks.
pub const default_bind = "127.0.0.1:0";

/// The listener the flags ask for, every input checked. Its strings borrow
/// argv or the environment. A relay choice owns its trust until `deinit`.
const Choice = union(enum) {
    /// Direct TCP on this `host:port`, which parses as an IP address and port.
    tcp: []const u8,
    /// A relay listener that registers at `register_url`, advertises the dial
    /// route `dial_url`, and trusts the roots `trust` holds.
    relay: struct {
        register_url: []const u8,
        dial_url: []const u8,
        trust: relay_runtime.Trust,
    },

    fn deinit(self: *Choice, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .tcp => {},
            .relay => |*relay| relay.trust.deinit(gpa),
        }
    }
};

const ListenTarget = struct {
    transports: glowcap.driver.Transports,
    transport: []const u8,
    designator: []const u8,
};

/// A relay listener binds no socket, and a TCP listener advertises no relay
/// route, so a flag the chosen listener cannot use is refused, never dropped.
/// It reads the relay trust file and makes nothing: each refusal is said once
/// and returns `error.Usage`.
fn choose(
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
/// provider the listener leases. After an error the slot is null, or holds
/// the live provider whose release was refused, which its caller still owns.
/// It reads nothing from the identity, so a caller builds before it makes one.
fn build(ctx: *Ctx, choice: *const Choice, relay: *?relay_runtime.Provider) !ListenTarget {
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
    const options = relay_runtime.relayOptions(ctx, &relay.*.?) catch |err| {
        // A refused release is said, and the provider stays in the slot.
        if (relay_runtime.deinitAndReport(ctx, &relay.*.?) == null) relay.* = null;
        return err;
    };
    return .{
        .transports = .{ .symbols = &.{.clear_keyed_relay}, .relay = options },
        .transport = glowcap.ocapn.model.transport.clear_keyed_relay,
        .designator = "",
    };
}

const Opening = union(enum) {
    refused: u8,
    listening: struct {
        server: *glowcap.driver.Server,
        publish: ?[]const u8,
        once: bool,
    },
};

/// The caller provides stable storage for the relay until server close.
/// Reject bad flags and trust roots before creating a local identity.
pub fn open(ctx: *Ctx, parsed: *Parsed, relay: *?relay_runtime.Provider) !Opening {
    const publish = parsed.flagString("publish");
    if (publish) |name| {
        if (builtins.refuseUnknown(ctx, "--publish", name)) return .{ .refused = exit_codes.usage };
    }
    var choice = choose(ctx, parsed.flagString("bind"), parsed.flagString("rendezvous"), parsed.flagString("rendezvous-relay")) catch |err| switch (err) {
        error.Usage => return .{ .refused = exit_codes.usage },
        error.OutOfMemory => return err,
    };
    defer choice.deinit(ctx.gpa);
    const target = build(ctx, &choice, relay) catch |err| switch (err) {
        error.Usage => return .{ .refused = exit_codes.usage },
        error.OutOfMemory => return err,
        else => return .{ .refused = exit_codes.dial },
    };
    const key = ctx.identity() catch |err| return .{ .refused = ctx_mod.identityExit(err) };
    const server = glowcap.driver.listen(
        ctx.gpa,
        ctx.io,
        target.transports,
        target.transport,
        .{ .designator = target.designator },
        .{ .keyed = key.* },
        session_opts.sessionOptsReporting(ctx),
    ) catch |err| {
        ctx.logErr("listen: {s}", .{@errorName(err)});
        return .{ .refused = exit_codes.dial };
    };
    return .{ .listening = .{ .server = server, .publish = publish, .once = parsed.flagBool("once") } };
}

/// Prepare the complete line before handing the listener to another thread.
/// A relay locator can exceed the fixed space used for a TCP address.
pub fn announcement(ctx: *Ctx, uri: []const u8, mode: enum { foreground, background }) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.gpa);
    if (ctx.json == .json) {
        try out.ensureTotalCapacity(ctx.gpa, uri.len + 48);
        try out.appendSlice(ctx.gpa, "{\"ok\":true,\"locator\":");
        try argv.writeJsonString(&out, ctx.gpa, uri);
        try out.appendSlice(ctx.gpa, if (mode == .background) ",\"listening\":true}\n" else "}\n");
    } else {
        try out.ensureTotalCapacityPrecise(ctx.gpa, uri.len + 1);
        out.appendSliceAssumeCapacity(uri);
        out.appendAssumeCapacity('\n');
    }
    return out;
}

test "listener announcements preserve long locators on both fronts" {
    const gpa = std.testing.allocator;
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var ctx: Ctx = .{ .io = std.testing.io, .gpa = gpa, .environ = &environ };
    const route: [600]u8 = @splat('a');
    const uri = "ocapn://" ++ route;
    var plain = try announcement(&ctx, uri, .foreground);
    defer plain.deinit(gpa);
    try std.testing.expectEqualStrings(uri ++ "\n", plain.items);
    ctx.json = .json;
    var json = try announcement(&ctx, uri, .background);
    defer json.deinit(gpa);
    try std.testing.expectEqualStrings("{\"ok\":true,\"locator\":\"" ++ uri ++ "\",\"listening\":true}\n", json.items);
}
