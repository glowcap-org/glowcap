//! Durable-pin writers: every writer of a pinned constant names the one
//! authority it mirrors.

const std = @import("std");
const source_tree = @import("../source_tree.zig");
const text_match = @import("../text_match.zig");
const violation_log = @import("../violation_log.zig");

const appendViolation = violation_log.appendViolation;
const expectFileContains = text_match.expectFileContains;

/// A dial target and an authenticated far end are separate facts. Only code
/// that realized the connection may state the latter (ADR-0028).
///
/// `engine.Peer.bindVerifiedChannelKey` says what the code that realized the
/// connection verified about the byte channel's far end. It is made by
/// supplying the verified key, so a caller that cannot name one cannot make
/// it, and the call belongs to a transport resident or the loop bridge that
/// adopts its connections. Never to a session, a codec, a policy table, or an
/// application driver that merely knows who it meant to reach.
///
/// `engine.Peer.bindVerifiedSealedChannel` says the same of a sealed channel,
/// whose completed handshake proved both halves of a sealed name (ADR-0082).
/// Only the Host's handshake step holds that fact.
///
/// `demandPartnerName` and `demandSealedPartner` are unpoliced: naming the
/// identity you dialed is any dialer's to do, and separating it from channel
/// proof is the point of the split.
///
/// The verbs are the whole story only while nothing reaches the state
/// behind them, so the last row is containment rather than a call ban: the
/// field names `durable_pin` and `sealed_name` may appear only in the
/// aggregate that declares them and the identity owner that implements their
/// verbs. That covers a field
/// write, a flag write inside the pin, and a read that would let a caller
/// re-derive a verdict of its own, which the
/// previous spelling, a ban on one assignment form, did not: the pin's fields
/// are public, so `peer.durable_pin.?.remote_proved = true` matched no needle
/// and wrote evidence from anywhere. Reads go through the accessors beside the
/// verbs.
///
/// Every Zig tree a caller could live in is scanned, including `bindings/` and
/// the repository root, because the tempting place to reach for a proof is a
/// live conversation or app driver rather than `src/`. Ordinary unit tests
/// deliberately exercise these verbs, while transport drivers and their shared
/// harnesses remain subject to the realizer ownership check.
///
/// It replaces the transport-to-mechanism mirror check, whose invariant went
/// away with the table: a transport symbol names an address grammar, not what
/// authenticated a partner.
///
/// Each verb also names how a *foreign* realizer states the same fact, because
/// a realizer is not always in this tree. A binding that owns its own sockets
/// realizes its own connections, and an evidence verb only the binding's own code can
/// speak is a hole: the session is weighed on what the partner volunteered
/// while a stronger proof sat unread one layer down. That is not hypothetical,
/// it is how a binding-hosted iroh listener under-reported every accepted
/// session, and no generated-mirror check could see it, because those compare
/// symbols that exist and this one did not. So a verb either names the C entry
/// point that carries it, checked present in the public header, or says why no
/// embedder can hold the fact.
pub fn checkDurablePinWriters(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    // A binding owns its own sockets, so it realizes its own connections and
    // has evidence of its own to state. Either the public C header carries an
    // entry point for it, or no embedder can hold the fact and this says why.
    const Foreign = union(enum) {
        /// The `glowcap_host_*` prototype a foreign realizer speaks through,
        /// checked present in `include/glowcap_host.h`, the actual public
        /// surface, so an export the inventory forgot to publish still fails.
        entry: []const u8,
        /// Why an absent entry point is the design rather than the gap.
        none_because: []const u8,
    };
    const Verb = struct {
        /// The needle, not the bare symbol: prose that names a verb is how a
        /// layering rule gets explained, and explaining it is not calling it.
        call: []const u8,
        declaration: []const u8,
        declared_in: []const u8,
        /// The only files that may speak this fact, by full repository-relative
        /// path so a directory rename shows up as a violation rather than
        /// passing on a basename.
        speakers: []const []const u8,
        /// What those files have that nobody else does, quoted at whoever
        /// tripped the check.
        standing: []const u8,
        /// How a realizer outside this tree states the same fact.
        foreign: Foreign,
    };
    const verbs = [_]Verb{
        .{
            .call = ".bindVerifiedChannelKey(",
            .declaration = "pub fn bindVerifiedChannelKey(",
            .declared_in = "src/ocapn/engine/peer/identity.zig",
            .speakers = &.{
                "src/net/transport/iroh/stream.zig",
                "src/driver/host_runtime/connections.zig",
                "src/driver/host_runtime/opens.zig",
                "src/driver/host_runtime/resident_pump.zig",
                "src/driver/core/host/session.zig",
                "src/c_abi/host/session.zig",
                "test/support/transport/webrtc.zig",
            },
            .standing = "it realized the connection, or it carries the testimony of an embedder that did",
            .foreign = .{ .entry = "glowcap_host_session_bind_verified_channel_key" },
        },
        .{
            .call = ".bindVerifiedSealedChannel(",
            .declaration = "pub fn bindVerifiedSealedChannel(",
            .declared_in = "src/ocapn/engine/peer/identity.zig",
            .speakers = &.{
                "src/driver/core/host/session/ingress.zig",
            },
            .standing = "it ran the sealed handshake that checked both signatures of the name",
            .foreign = .{ .none_because = "only glowcap's own sealed handshake proves a fingerprint; a foreign realizer names an Ed25519 key alone (ADR-0082)" },
        },
        .{
            .call = "sealed_name",
            .declaration = "sealed_name: ?*const",
            .declared_in = "src/ocapn/engine/mod.zig",
            .speakers = &.{
                "src/ocapn/engine/mod.zig",
                "src/ocapn/engine/peer/identity.zig",
            },
            .standing = "the aggregate declares the pointer and the identity module owns all its verbs, so no other writer can lend a session a fingerprint",
            .foreign = .{ .none_because = "it is the state the sealed verbs write, not a fact anyone states; C reads the verdict through glowcap_host_session_partner_identity" },
        },
        .{
            .call = "durable_pin",
            .declaration = "durable_pin: DurablePin = .{}",
            .declared_in = "src/ocapn/engine/mod.zig",
            .speakers = &.{
                "src/ocapn/engine/mod.zig",
                "src/ocapn/engine/peer/identity.zig",
            },
            .standing = "the aggregate declares the pin and the identity module owns all its verbs, so no other reader or writer can re-derive provenance",
            .foreign = .{ .none_because = "it is the state the verbs write, not a fact anyone states; C reads the verdict through glowcap_host_session_partner_identity" },
        },
    };
    const roots = [_][]const u8{ "src", "cli", "interop", "test/driver/transports", "test/support/transport", "apps", "examples", "bench", "bindings", "tools" };
    // This file spells the needles it searches for, so it would otherwise
    // report itself. Naming the exemption is the correct version of that.
    const this_check = "tools/check/source_check/captp_product/pins.zig";

    // A rename that emptied a speaker list would leave the rule holding
    // nothing, which is the failure mode this check exists to prevent. So both
    // halves are confirmed present rather than assumed: the declaration, and
    // one call per speaker.
    const public_header = "include/glowcap_host.h";
    const header_source = try readOrReport(io, gpa, root, violations, public_header);
    defer if (header_source) |bytes| gpa.free(bytes);

    for (verbs) |verb| {
        const declaring_source = try readOrReport(io, gpa, root, violations, verb.declared_in);
        defer if (declaring_source) |bytes| gpa.free(bytes);
        if (declaring_source != null and std.mem.find(u8, declaring_source.?, verb.declaration) == null) {
            try appendViolation(
                gpa,
                violations,
                "{s}: missing `{s}`. The ADR-0028 durable-pin verb moved or was renamed, so update `checkDurablePinWriters` in tools/check/source_check/captp_product/pins.zig with it",
                .{ verb.declared_in, verb.declaration },
            );
        }
        for (verb.speakers) |speaker| {
            const source = try readOrReport(io, gpa, root, violations, speaker) orelse continue;
            defer gpa.free(source);
            if (std.mem.find(u8, source, verb.call) != null) continue;
            try appendViolation(
                gpa,
                violations,
                "{s}: listed as the only caller of `{s}` but never calls it. Either it stopped being one, or the list in tools/check/source_check/captp_product/pins.zig is stale",
                .{ speaker, verb.call },
            );
        }
        switch (verb.foreign) {
            .none_because => {},
            .entry => |entry| {
                const header = header_source orelse continue;
                const published = std.mem.find(u8, header, entry) != null;
                if (published) continue;
                try appendViolation(
                    gpa,
                    violations,
                    "{s}: no `{s}`, so a realizer outside this tree cannot state what `{s}` states. A binding owns its own sockets and proves its own connections; leaving it mute means every session it hosts is weighed on what the partner volunteered. Publish the entry point, or record in `checkDurablePinWriters` in tools/check/source_check/captp_product/pins.zig why no embedder can hold this fact",
                    .{ public_header, entry, verb.call },
                );
            },
        }
    }

    // The repository root's own `.zig` files (`build.zig` and its siblings) are
    // a tree the walk below cannot reach, and a build script is exactly the
    // kind of place a shortcut gets wired.
    var dir = try root.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const contents = root.readFileAlloc(io, entry.name, gpa, .limited(4 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}: cannot be read for the pin-parity check ({s})", .{ entry.name, @errorName(err) });
            continue;
        };
        defer gpa.free(contents);
        for (verbs) |verb| {
            if (std.mem.find(u8, contents, verb.call) == null) continue;
            try appendViolation(
                gpa,
                violations,
                "{s}: names `{s}`, but that fact is only one layer's to state (ADR-0028), and that layer is the one where {s}",
                .{ entry.name, verb.call, verb.standing },
            );
        }
    }

    const Sink = struct {
        gpa: std.mem.Allocator,
        violations: *std.ArrayList([]const u8),

        fn visit(self: @This(), path: []const u8, contents: []u8) std.mem.Allocator.Error!void {
            if (std.mem.eql(u8, path, this_check)) return;

            for (verbs) |verb| {
                if (std.mem.find(u8, contents, verb.call) == null) continue;
                var allowed = false;
                for (verb.speakers) |speaker| {
                    if (std.mem.eql(u8, path, speaker)) allowed = true;
                }
                if (allowed) continue;
                try appendViolation(
                    self.gpa,
                    self.violations,
                    "{s}: names `{s}`, but that fact is only one layer's to state (ADR-0028), and that layer is the one where {s}. Either this file has that standing and belongs in `verbs` in tools/check/source_check/captp_product/pins.zig, or it should be naming the identity it dialed instead (`demandPartnerDurableKey`), or reading through `demandedPartnerKey` / `verifiedChannelKey` / `partnerDurableProvenance`.",
                    .{ path, verb.call, verb.standing },
                );
            }
        }
    };
    for (roots) |tree| {
        try source_tree.visitSourceFiles(io, gpa, root, violations, "pin-parity", tree, &source_tree.isZigPath, Sink{ .gpa = gpa, .violations = violations }, Sink.visit);
    }
}

/// Zig sources only, and not a vendored dependency's: those carry no glowcap
/// rule, and skipping them by name keeps the walk from reading their sources.
fn keepFirstPartyZig(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig") and std.mem.find(u8, path, "node_modules/") == null;
}

/// A file the check must read, or null after a violation that names it and
/// its cause. A check that cannot read a file never passes on it.
fn readOrReport(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    path: []const u8,
) !?[]u8 {
    return root.readFileAlloc(io, path, gpa, .limited(4 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            try appendViolation(gpa, violations, "{s}: cannot be read for the pin-writer check ({s})", .{ path, @errorName(err) });
            return null;
        },
    };
}
