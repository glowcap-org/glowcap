//! What a session proves about a sealed name, one test for each rule of
//! ADR-0082. Every test faces the opponent the record exists for: one that
//! broke Ed25519, so it holds a victim's Ed25519 secret, can prove that key
//! to any transport that asks for nothing more, and can forge any Ed25519
//! signature. The victim's ML-DSA-87 key stays out of its reach.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../support/core_host.zig");
const sealed_pair = @import("../support/sealed_pair.zig");
const ends = @import("../support/sealed_ends.zig");
const harness = @import("core_host/harness.zig");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const driver = glowcap.driver;
const crypto = glowcap.crypto;

const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const noise_tcp = model.transport.noise_tcp;
const iroh = model.transport.iroh;
const noiseLocator = sealed_pair.noiseLocator;
const sealedDesignator = sealed_pair.sealedDesignator;
const keyedDesignator = sealed_pair.keyedDesignator;

const victim_byte = 0x51;
const victim_seed: [32]u8 = @splat(victim_byte);
const client_seed: [32]u8 = @splat(0x52);
/// The seed of the ML-DSA-87 key the opponent made for itself.
const opponent_byte = 0x5f;

fn options() Host.Options {
    return Host.Options.init(.unchecked, harness.frame_cap);
}

fn irohLocator(designator: []const u8) model.PeerLocator {
    return .{ .transport = iroh, .designator = designator, .hints = model.Hints.emptyFalse() };
}

/// The victim's two names: the one a sealed transport carries, and the
/// Ed25519 key every other key transport carries.
const Victim = struct {
    sealed_text: [crypto.HybridPeerKey.designator_len]u8,
    short_text: [crypto.PeerKey.designator_len]u8,
    sealed: crypto.DurableName,
    short: crypto.DurableName,

    fn init() !Victim {
        const sealed_text = try sealedDesignator(victim_seed);
        const short_text = keyedDesignator(victim_seed);
        return .{
            .sealed_text = sealed_text,
            .short_text = short_text,
            .sealed = crypto.DurableName.fromDesignator(&sealed_text).?,
            .short = crypto.DurableName.fromDesignator(&short_text).?,
        };
    }
};

/// Open an `iroh` session from `client` to `server`, each end's realizer
/// vouching for the other's Ed25519 key. That key is all `iroh` proves, so
/// the opponent passes for the victim here.
fn openIrohPair(client: *Host, server: *Host, server_accepts: *HostSession) !harness.Pair {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    try server.bindVerifiedChannelKey(server_accepts, &keyedDesignator(client_seed));
    try client.ensureAdvertisedLocator(iroh);
    const dialed = try client.openDialedLocator(irohLocator(&victim.short_text));
    try client.bindVerifiedChannelKey(dialed, &victim.short_text);
    const pair = harness.Pair{ .ah = client, .a = dialed, .bh = server, .b = server_accepts };
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    try harness.pumpToQuiescence(allocator, &.{ client, server }, &.{pair}, &dials);
    try std.testing.expect(dialed.sessionOpen());
    return pair;
}

/// Carry a sealed dial's first message to the opponent, which reads it with
/// the victim's Ed25519 secret, and hold the dialer to refusing the answer.
fn expectDialerRefusesOpponent(dialer: *Host, dialed: *HostSession, opponent: *Host) !void {
    try opponent.ensureAdvertisedLocator(noise_tcp);
    const accepted = try opponent.openAcceptedAdvertised(noise_tcp);
    var msg1 = (try dialed.takeOutbound()) orelse return error.MissingMessageOne;
    defer msg1.deinit();
    try opponent.feedBytes(accepted, msg1.bytes());
    var msg2 = (try accepted.takeOutbound()) orelse return error.MissingMessageTwo;
    defer msg2.deinit();
    try std.testing.expectError(error.IdentityMismatch, dialer.feedBytes(dialed, msg2.bytes()));
    try std.testing.expect(!dialed.sessionOpen());
    try std.testing.expect(dialed.served.port.peer.verifiedChannelName() == null);
    _ = try sealed_pair.drainSealedActions(&.{ dialer, opponent }, null);
    try opponent.releaseSession(accepted);
    try dialer.releaseSession(dialed);
}

test "sealed name rule: proof needs the fingerprint the name carries" {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    // Evidence with a fingerprint proves the name without one, and never the
    // other way round.
    try std.testing.expect(victim.sealed.proves(victim.short));
    try std.testing.expect(!victim.short.proves(victim.sealed));

    var client = sealed_pair.sealedHost(allocator, client_seed, 0xa1, options());
    defer client.deinit();
    var opponent = sealed_pair.sealedHost(allocator, victim_seed, 0xc1, options());
    defer opponent.deinit();
    opponent.sealed_identity = try ends.ed25519OnlyOpponent(allocator, victim_byte, opponent_byte, .victims_name);

    try client.ensureAdvertisedLocator(noise_tcp);
    const dialed = try client.openDialedLocator(noiseLocator(&victim.sealed_text));
    try expectDialerRefusesOpponent(&client, dialed, &opponent);
}

test "sealed name rule: a demand for a sealed name is not met by a session that proved the key alone" {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    var client = test_host.init(allocator, client_seed, options());
    defer client.deinit();
    var opponent = test_host.init(allocator, victim_seed, options());
    defer opponent.deinit();

    const accepted = try harness.publishAndOpenAccepted(&opponent, iroh, &victim.short_text, &.{});
    const pair = try openIrohPair(&client, &opponent, accepted);

    // The session answers for the key, the only name its evidence proves.
    try std.testing.expectEqual(pair.a, client.authenticatedSessionFor(victim.short).?);
    try std.testing.expect(client.authenticatedSessionFor(victim.sealed) == null);
    try std.testing.expect(!pair.a.served.port.peer.provesDurableName(victim.sealed));

    // So a dial that names the sealed name opens its own channel, which
    // demands the whole name.
    try client.ensureAdvertisedLocator(noise_tcp);
    const sealed_dial = try client.openDialedLocator(noiseLocator(&victim.sealed_text));
    try std.testing.expect(sealed_dial != pair.a);
    try std.testing.expect(sealed_dial.sealed != null);
    try std.testing.expect(sealed_dial.served.port.peer.demandedPartnerName().?.eql(victim.sealed));
    try client.releaseSession(sealed_dial);
}

test "sealed name rule: a hello that claims another fingerprint for the demanded key is refused" {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    const demanded = crypto.HybridPeerKey.fromDesignator(&victim.sealed_text).?;
    // The opponent's own name: the victim's Ed25519 key under its ML-DSA key.
    const forged = try ends.ed25519OnlyOpponent(allocator, victim_byte, opponent_byte, .own_name);
    defer forged.destroy(allocator);
    const forged_text = forged.key.toDesignator();
    try std.testing.expectEqualStrings(victim.sealed_text[0..64], forged_text[0..64]);

    var dialer = engine.Peer.initNegotiating(allocator);
    defer dialer.deinit();
    dialer.demandSealedPartner(&demanded);
    var partner = engine.Peer.initNegotiating(allocator);
    defer partner.deinit();
    var direct: [1]model.HintEntry = undefined;
    try partner.sendKeyedStartSession(.{
        .transport = noise_tcp,
        .designator = &forged_text,
        .hints = model.Hints.forDirectAddresses("127.0.0.1:1", &direct),
    }, crypto.SecretKey.fromSeed(@as([32]u8, @splat(0x53))));
    _ = try partner.step();
    var hello = partner.takeOutbound() orelse return error.MissingHello;
    defer hello.deinit();
    try std.testing.expectError(error.PartnerDesignatorMismatch, dialer.recvBorrowed(hello.view()));
    dialer.releaseSealedName();
}

test "sealed name rule: the index holds a session under what its channel proved, and only for a claim that proves" {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    var client = sealed_pair.sealedHost(allocator, client_seed, 0xa4, options());
    defer client.deinit();
    // The opponent proves the victim's key to `iroh`, and its hello claims
    // the victim's sealed name.
    var opponent = sealed_pair.sealedHost(allocator, victim_seed, 0xc4, options());
    defer opponent.deinit();
    var direct: [1]model.HintEntry = undefined;
    try opponent.setAdvertisedLocator(.{
        .transport = noise_tcp,
        .designator = &victim.sealed_text,
        .hints = model.Hints.forDirectAddresses("127.0.0.1:1", &direct),
    });
    const accepted = try opponent.openAcceptedAdvertised(iroh);
    const weak = try openIrohPair(&client, &opponent, accepted);

    // The key alone does not prove the claimed name, so the session is no
    // one's durable peer, under either name.
    try std.testing.expect(client.authenticatedSessionFor(victim.sealed) == null);
    try std.testing.expect(client.authenticatedSessionFor(victim.short) == null);
    try std.testing.expectEqual(
        driver.core.DurableProvenance.unauthenticated,
        (try client.partnerIdentity(weak.a)).provenance,
    );

    // The victim itself, reached over a sealed channel, is the sealed name's
    // one row, and its evidence proves the key that name starts with. The
    // two sessions' evidence differ, so neither replaces the other.
    var honest = sealed_pair.sealedHost(allocator, victim_seed, 0xb4, options());
    defer honest.deinit();
    const strong = try sealed_pair.openSealedPair(allocator, &client, client_seed, &honest, victim_seed, null, null);
    try std.testing.expect(strong.a.sessionOpen());
    try std.testing.expectEqual(strong.a, client.authenticatedSessionFor(victim.sealed).?);
    try std.testing.expectEqual(strong.a, client.authenticatedSessionFor(victim.short).?);
    try std.testing.expect(weak.a.sessionOpen());
}

test "sealed name rule: a dial for the key alone is answered by the live sealed session" {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    var client = sealed_pair.sealedHost(allocator, client_seed, 0xa7, options());
    defer client.deinit();
    var honest = sealed_pair.sealedHost(allocator, victim_seed, 0xb7, options());
    defer honest.deinit();
    const strong = try sealed_pair.openSealedPair(allocator, &client, client_seed, &honest, victim_seed, null, null);

    // The sealed session proves the key, so the Host opens no second
    // channel to it on a transport whose proof a forged key could meet.
    try client.ensureAdvertisedLocator(iroh);
    try std.testing.expectEqual(strong.a, (try client.liveSessionForDial(iroh, &victim.short_text)).?);
    try std.testing.expectError(error.SessionPairExists, client.openDialedLocator(irohLocator(&victim.short_text)));

    // The answer ends with the session.
    try client.releaseSession(strong.a);
    try std.testing.expect(try client.liveSessionForDial(iroh, &victim.short_text) == null);
    try std.testing.expect(client.authenticatedSessionFor(victim.short) == null);
}

test "sealed name rule: a live session's key repeated over a channel with other evidence is refused" {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    var client = sealed_pair.sealedHost(allocator, client_seed, 0xa5, options());
    defer client.deinit();
    var honest = sealed_pair.sealedHost(allocator, victim_seed, 0xb5, options());
    defer honest.deinit();

    // A session key is Ed25519, so the opponent holds the secret of the key
    // the victim's live session signs with. The same root and seed draw it.
    var opponent = sealed_pair.sealedHost(allocator, victim_seed, 0xb5, options());
    defer opponent.deinit();
    const accepted = try harness.publishAndOpenAccepted(&opponent, iroh, &victim.short_text, &.{});
    try opponent.bindVerifiedChannelKey(accepted, &keyedDesignator(client_seed));

    // The dial for the key alone is in flight before the sealed session
    // opens. Once that session is live the Host answers such a dial from it.
    try client.ensureAdvertisedLocator(iroh);
    const dialed = try client.openDialedLocator(irohLocator(&victim.short_text));
    try client.bindVerifiedChannelKey(dialed, &victim.short_text);
    const strong = try sealed_pair.openSealedPair(allocator, &client, client_seed, &honest, victim_seed, null, null);
    try std.testing.expect(strong.a.sessionOpen());
    try std.testing.expect(accepted.sessionPublicKey().eql(strong.b.sessionPublicKey()));
    var hello = (try accepted.takeOutbound()) orelse return error.MissingHello;
    defer hello.deinit();
    try std.testing.expectError(error.SessionPairExists, client.feed(dialed, hello.view()));

    // The session that holds the key is untouched.
    try std.testing.expect(strong.a.sessionOpen());
    try std.testing.expectEqual(strong.a, client.authenticatedSessionFor(victim.sealed).?);
}

test "sealed name rule: a foreign realizer names an Ed25519 key and never a fingerprint" {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    var client = sealed_pair.sealedHost(allocator, client_seed, 0xa6, options());
    defer client.deinit();
    var honest = sealed_pair.sealedHost(allocator, victim_seed, 0xb6, options());
    defer honest.deinit();

    // On a keyed transport the opponent's realizer can vouch for the key it
    // holds. No realizer can add the fingerprint.
    try client.ensureAdvertisedLocator(iroh);
    const dialed = try client.openDialedLocator(irohLocator(&victim.short_text));
    try std.testing.expectError(error.InvalidChannelKey, client.bindVerifiedChannelKey(dialed, &victim.sealed_text));
    try client.bindVerifiedChannelKey(dialed, &victim.short_text);
    try std.testing.expect(dialed.served.port.peer.verifiedChannelName().?.eql(victim.short));
    try client.releaseSession(dialed);

    // A sealed session hears only the first half of the name it proved.
    const strong = try sealed_pair.openSealedPair(allocator, &client, client_seed, &honest, victim_seed, null, null);
    try client.bindVerifiedChannelKey(strong.a, &victim.short_text);
    try std.testing.expectError(error.InvalidChannelKey, client.bindVerifiedChannelKey(strong.a, &victim.sealed_text));
    try std.testing.expectError(error.ChannelKeyConflict, client.bindVerifiedChannelKey(strong.a, &keyedDesignator(client_seed)));
    try std.testing.expect(strong.a.served.port.peer.verifiedChannelName().?.eql(victim.sealed));
}

test "sealed name rule: an id bundle's sealed route starts with the id key and its channel demands the whole name" {
    const allocator = std.testing.allocator;
    const victim = try Victim.init();
    var client = sealed_pair.sealedHost(allocator, client_seed, 0xa7, harness.nextRouteOptions());
    defer client.deinit();
    try client.ensureAdvertisedLocator(noise_tcp);

    // A sealed route under another key is no route to this id.
    const stranger = try sealedDesignator(@as([32]u8, @splat(0x54)));
    const wrong = try allocator.print("ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.noise-tcp", .{ victim.short_text[0..], stranger[0..] });
    defer allocator.free(wrong);
    try std.testing.expectError(error.UnsupportedId, client.node.stageDial(wrong));

    const bundle = try allocator.print("ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.noise-tcp", .{ victim.short_text[0..], victim.sealed_text[0..] });
    defer allocator.free(bundle);
    const ticket = (try client.node.stageDial(bundle)).pending;
    try std.testing.expectEqual(ticket, client.node.nextAction().?.dial.pending);
    const view = client.pendingDial(ticket, 0) orelse return error.MissingPendingDial;
    try std.testing.expectEqualStrings(noise_tcp, view.locator.transport);
    // The id's demand is its 64-character name.
    try std.testing.expect(view.demanded_partner.?.eql(victim.short));

    // The route's channel still demands the name the route carries, so the
    // opponent cannot answer it.
    var opponent = sealed_pair.sealedHost(allocator, victim_seed, 0xc7, options());
    defer opponent.deinit();
    opponent.sealed_identity = try ends.ed25519OnlyOpponent(allocator, victim_byte, opponent_byte, .victims_name);
    const dialed = (try client.openPendingDial(ticket, 0)) orelse return error.MissingPendingDial;
    try expectDialerRefusesOpponent(&client, dialed, &opponent);
}
