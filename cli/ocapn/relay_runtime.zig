//! Process-owned Mbed TLS relay construction and deterministic close reporting.

const std = @import("std");
const glowcap = @import("glowcap");
const relay_tls = @import("relay_tls");
const Ctx = @import("../ctx.zig").Ctx;

const RelayOptions = glowcap.driver.Transports.RelayOptions;

/// The relay a CLI runtime dials through and, for a listener, registers at:
/// the deployment URLs and the TLS runtime the relay backend leases. URLs are
/// borrowed from argv or the environment, which outlive the process's runtimes.
pub const Provider = struct {
    relay_url: []const u8,
    register_url: ?[]const u8,
    tls: glowcap.net.tls.runtime_owner.Owner,

    pub fn options(self: *const Provider, io: std.Io) !RelayOptions {
        var entropy: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
        try io.randomSecure(&entropy);
        return .{
            .url = self.relay_url,
            .entropy_seed = entropy,
            .resolver_io = io,
            .tls_owner = self.tls,
            .registration = if (self.register_url) |url| .{ .url = url } else null,
        };
    }

    /// Retryable: refused while a runtime still leases the TLS runtime.
    pub fn deinit(self: *Provider) ?FailureChain {
        switch (self.tls.release()) {
            .released => {},
            .busy => return .init(error.RelayTlsStillLeased),
            .failed => |failure| return failure,
        }
        self.* = undefined;
        return null;
    }
};
pub const FailureChain = glowcap.foundation.FailureChain;

/// `relay_source` names where `relay_url` came from (a flag or
/// `GLOWCAP_RENDEZVOUS`) so a refusal says what to change. `register_url`
/// always comes from `--rendezvous`.
pub fn init(
    ctx: *Ctx,
    provider: *Provider,
    relay_url: []const u8,
    relay_source: []const u8,
    register_url: ?[]const u8,
) !void {
    try checkUrls(ctx, relay_url, relay_source, register_url);
    var trust_pem: ?[]u8 = null;
    defer if (trust_pem) |pem| ctx.gpa.free(pem);
    const trust: relay_tls.Trust = if (ctx.environ.get("GLOWCAP_RELAY_CA_FILE")) |path| copied: {
        if (path.len == 0) {
            ctx.logErr("GLOWCAP_RELAY_CA_FILE names no file", .{});
            return error.RelayTrustReadFailed;
        }
        trust_pem = std.Io.Dir.cwd().readFileAlloc(
            ctx.io,
            path,
            ctx.gpa,
            .limited(relay_tls.max_trust_bytes),
        ) catch |err| {
            ctx.logErr("cannot read relay CA file {s}: {s}", .{ path, @errorName(err) });
            return error.RelayTrustReadFailed;
        };
        break :copied .{ .copied_pem = trust_pem.? };
    } else .system;
    switch (relay_tls.initTlsOwner(ctx.io, ctx.gpa, trust)) {
        .ready => |ready| provider.* = .{ .relay_url = relay_url, .register_url = register_url, .tls = ready.owner },
        .failed => |failure| {
            const chain = failure.chain();
            ctx.logErr(
                "relay initialization: {s} (and {d} later failure(s))",
                .{ chain.primaryName(), chain.secondary_count },
            );
            return switch (chain.cause) {
                error.InvalidRelayUrl => error.InvalidRendezvousUrl,
                error.OutOfMemory => error.OutOfMemory,
                else => error.RelayInitializationFailed,
            };
        },
    }
}

/// Refuse relay URLs that cannot be served, saying which one is at fault.
/// It reads only its arguments, so a caller checks before any effect.
pub fn checkUrls(ctx: *Ctx, relay_url: []const u8, relay_source: []const u8, register_url: ?[]const u8) error{InvalidRendezvousUrl}!void {
    glowcap.net.relay.validateConfigurationUrls(relay_url, register_url orelse "") catch {
        refuseUrls(ctx, relay_url, relay_source, register_url);
        return error.InvalidRendezvousUrl;
    };
}

/// Name which relay URL is at fault, and how, for a refused configuration.
fn refuseUrls(ctx: *Ctx, relay_url: []const u8, relay_source: []const u8, register_url: ?[]const u8) void {
    const RelayUrl = glowcap.net.relay.RelayUrl;
    _ = RelayUrl.parse(relay_url) catch {
        ctx.logErr("{s} is not a ws:// or wss:// relay URL: {s}. Set it to the relay's ws:// or wss:// address", .{ relay_source, relay_url });
        return;
    };
    const register = register_url orelse "";
    _ = RelayUrl.parse(register) catch {
        ctx.logErr("--rendezvous is not a ws:// or wss:// relay URL: {s}. Set it to the relay's ws:// or wss:// registration address", .{register});
        return;
    };
    ctx.logErr("--rendezvous {s} and {s} {s} name different relays. Give both the same relay's host and port", .{ register, relay_source, relay_url });
}

/// Join the provider's retryable owner barrier. A returned failure means the
/// provider remains live and the caller still owns the right to retry. Callers
/// must not clear or move its storage in that case.
pub fn deinitAndReport(ctx: *Ctx, provider: *Provider) ?FailureChain {
    const failure = provider.deinit() orelse return null;
    ctx.logErr(
        "relay cleanup: {s} (and {d} later failure(s))",
        .{ failure.primaryName(), failure.secondary_count },
    );
    return failure;
}
