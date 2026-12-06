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

    pub fn options(self: *const Provider, io: std.Io) std.Io.RandomSecureError!RelayOptions {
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

/// The roots a relay's TLS runtime trusts: the system's, or the PEM bytes the
/// file `GLOWCAP_RELAY_CA_FILE` names, owned until `deinit`. The path borrows
/// the environment, so a refusal of the bytes can name their file.
pub const Trust = union(enum) {
    system,
    pem: struct { bytes: []u8, path: []const u8 },

    fn tls(self: Trust) relay_tls.Trust {
        return switch (self) {
            .system => .system,
            .pem => |pem| .{ .copied_pem = pem.bytes },
        };
    }

    /// Free the PEM bytes. Idempotent.
    pub fn deinit(self: *Trust, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .system => {},
            .pem => |pem| gpa.free(pem.bytes),
        }
        self.* = .system;
    }
};

/// A trust file the CLI refused, already said with its next action.
pub const TrustError = error{RelayTrustRefused};

const unset_trust = "or unset it to use the system roots";

/// Read the trust `GLOWCAP_RELAY_CA_FILE` names, or the system's when it is
/// unset. A variable that names no file, a file that cannot be read, and an
/// empty file are refused, each said once with its next action. It makes
/// nothing, so a caller reads it before any effect.
pub fn readTrust(ctx: *Ctx) (TrustError || error{OutOfMemory})!Trust {
    const path = ctx.environ.get("GLOWCAP_RELAY_CA_FILE") orelse return .system;
    if (path.len == 0) {
        ctx.logErr("GLOWCAP_RELAY_CA_FILE is set but names no file. Set it to a PEM file of root certificates, " ++ unset_trust, .{});
        return error.RelayTrustRefused;
    }
    const pem = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        path,
        ctx.gpa,
        .limited(relay_tls.max_trust_bytes),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            ctx.logErr("cannot read GLOWCAP_RELAY_CA_FILE {s}: {s}. Point it at a readable PEM file, " ++ unset_trust, .{ path, @errorName(err) });
            return error.RelayTrustRefused;
        },
    };
    if (pem.len == 0) {
        ctx.gpa.free(pem);
        ctx.logErr("GLOWCAP_RELAY_CA_FILE {s} is an empty file. Point it at a PEM file of root certificates, " ++ unset_trust, .{path});
        return error.RelayTrustRefused;
    }
    return .{ .pem = .{ .bytes = pem, .path = path } };
}

/// Make the relay TLS runtime over `trust`, which stays the caller's, and
/// parse its roots. The caller has checked the URLs with `checkUrls` and read
/// `trust` with `readTrust`, so nothing here checks them again. A trust file
/// the TLS runtime refuses is the caller's mistake, said by its variable.
/// System roots it cannot load are said with the variable that replaces them.
/// `register_url` always comes from `--rendezvous`.
pub fn init(
    ctx: *Ctx,
    provider: *Provider,
    relay_url: []const u8,
    register_url: ?[]const u8,
    trust: Trust,
) (TrustError || error{ RelayInitializationFailed, OutOfMemory })!void {
    switch (relay_tls.initTlsOwner(ctx.io, ctx.gpa, trust.tls())) {
        .ready => |ready| provider.* = .{ .relay_url = relay_url, .register_url = register_url, .tls = ready.owner },
        .failed => |failure| {
            const chain = failure.chain();
            switch (trust) {
                .pem => |pem| if (chain.cause == error.InvalidTrustSnapshot) {
                    ctx.logErr("GLOWCAP_RELAY_CA_FILE {s} holds no root certificate the TLS runtime accepts. Point it at a PEM file of root certificates, " ++ unset_trust, .{pem.path});
                    return error.RelayTrustRefused;
                },
                // A set trust file replaces the system store, which the TLS
                // runtime then never reads.
                .system => if (chain.cause == error.SystemTrustUnavailable or chain.cause == error.InvalidSystemTrustStore) {
                    ctx.logErr(
                        "relay initialization: {s} (and {d} later failure(s)). Set GLOWCAP_RELAY_CA_FILE to a PEM file of root certificates to use in place of the system roots",
                        .{ chain.primaryName(), chain.secondary_count },
                    );
                    return error.RelayInitializationFailed;
                },
            }
            ctx.logErr(
                "relay initialization: {s} (and {d} later failure(s))",
                .{ chain.primaryName(), chain.secondary_count },
            );
            return switch (chain.cause) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.RelayInitializationFailed,
            };
        },
    }
}

/// Refuse relay URLs that cannot be served, saying which one is at fault.
/// `relay_source` names where `relay_url` came from (a flag or
/// `GLOWCAP_RENDEZVOUS`) so a refusal says what to change. It reads only its
/// arguments, so a caller checks before any effect.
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

/// The options `provider` gives a runtime that dials or listens through its
/// relay. A failed draw of the secure seed is said once here with its next
/// action, so a caller returns the error and says nothing more.
pub fn relayOptions(ctx: *Ctx, provider: *const Provider) std.Io.RandomSecureError!RelayOptions {
    return provider.options(ctx.io) catch |err| {
        switch (err) {
            error.EntropyUnavailable => ctx.logErr("the system gave no random bytes for the relay's secure seed. Run the command again ({s})", .{@errorName(err)}),
            error.Canceled => ctx.logErr("the relay's secure seed was not drawn because the work was canceled. Run the command again ({s})", .{@errorName(err)}),
        }
        return err;
    };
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
