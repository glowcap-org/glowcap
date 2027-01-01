//! What a reference is allowed to mean: opaque references cannot cross Host
//! authority, capability ids are process-unique, a hosted actor outlives its
//! Port, rejected projections release every occurrence, and each session signs
//! under its own key with its own reported identity.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const glowcap = @import("glowcap");
const model = glowcap.ocapn.model;
const stream_framing = glowcap.foundation.stream_framing;

const harness = @import("harness.zig");
const behaviors = @import("behaviors.zig");
const argBase = harness.argBase;
const argInt = harness.argInt;
const argStr = harness.argStr;
const argRef = harness.argRef;
const frame_cap = harness.frame_cap;
const close_cancel = harness.close_cancel;
const close_finish_unbounded = harness.close_finish_unbounded;
const closeFinish = harness.closeFinish;
const expectOk = harness.expectOk;
const hostSeed = harness.hostSeed;
const openDialed = harness.openDialed;
const openAccepted = harness.openAccepted;
const openAcceptedKeyed = harness.openAcceptedKeyed;
const newHostWithProfile = harness.newHostWithProfile;
const newHostWithFeatures = harness.newHostWithFeatures;
const newHostWith = harness.newHostWith;
const newHost = harness.newHost;
const locatorView = harness.locatorView;
const setAdvertisedLocator = harness.setAdvertisedLocator;
const ensureAdvertisedLocator = harness.ensureAdvertisedLocator;
const tcpLocator = harness.tcpLocator;
const Pair = harness.Pair;
const takeOutbound = harness.takeOutbound;
const ParkedDial = harness.ParkedDial;
const Dials = harness.Dials;
const shuttle = harness.shuttle;
const CapturedSettle = harness.CapturedSettle;
const Watches = harness.Watches;
const drainActions = harness.drainActions;
const pump = harness.pump;
const openPair = harness.openPair;
const Counter = behaviors.Counter;
const widgetBehavior = behaviors.widgetBehavior;
const TypedCapture = behaviors.TypedCapture;
const InlineCapabilityCapture = behaviors.InlineCapabilityCapture;
const inlineCapabilityBehavior = behaviors.inlineCapabilityBehavior;
const typedBehavior = behaviors.typedBehavior;
const IntroducerCtx = behaviors.IntroducerCtx;
const introducerBehavior = behaviors.introducerBehavior;
const CaretakerCtx = behaviors.CaretakerCtx;
const caretakerBehavior = behaviors.caretakerBehavior;
const FactoryCtx = behaviors.FactoryCtx;
const factoryBehavior = behaviors.factoryBehavior;
const kitchen_pair_items = behaviors.kitchen_pair_items;
const kitchen_boxed_items = behaviors.kitchen_boxed_items;
const KitchenCtx = behaviors.KitchenCtx;
const kitchenBehavior = behaviors.kitchenBehavior;

test "libglowcap_host: opaque references cannot cross Host authority" {
    const a = try newHost(0x53);
    defer _ = cd.glowcap_host_release(a);
    const b = try newHost(0x54);
    defer _ = cd.glowcap_host_release(b);

    var dials = Dials{};
    var watches = Watches{};
    const hosts = [_]?*cd.GlowcapHost{ a, b };
    const pair = try openPair(&hosts, a, b, "127.0.0.1:7000", &dials, &watches);
    defer _ = cd.glowcap_host_session_release(pair.a);
    defer _ = cd.glowcap_host_session_release(pair.b);

    var a_ref: c.GlowcapReference = .{ .id = 0 };
    var b_ref: c.GlowcapReference = .{ .id = 0 };
    try expectOk(cd.glowcap_host_session_spawn(pair.a, widgetBehavior, null, null, &a_ref));
    try expectOk(cd.glowcap_host_session_spawn(pair.b, widgetBehavior, null, null, &b_ref));
    try std.testing.expect(a_ref.id != b_ref.id);

    var vow: u64 = 0;
    try std.testing.expectEqual(c.GLOWCAP_ERR_NOT_FOUND, cd.glowcap_host_session_send(pair.b, &a_ref, "poke", 4, null, 0, &vow));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NOT_FOUND, cd.glowcap_host_session_tell(pair.b, &a_ref, "poke", 4, null, 0));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NOT_FOUND, cd.glowcap_host_ref_release(b, &a_ref, 1));

    var exporter: ?*cd.GlowcapHostSession = undefined;
    try expectOk(cd.glowcap_host_reference_exporter(b, &a_ref, &exporter));
    try std.testing.expect(exporter == null);
    try expectOk(cd.glowcap_host_reference_exporter(b, &b_ref, &exporter));
    // A local actor belongs to the Host Vat, not to the Port that first
    // projected it, so it has no unique exporter session.
    try std.testing.expect(exporter == null);
    // Releasing more than the caller holds is the caller's mistake and
    // commits nothing, so the exact release still succeeds afterward.
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_ref_release(b, &b_ref, 2));
    try expectOk(cd.glowcap_host_ref_release(b, &b_ref, 1));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NOT_FOUND, cd.glowcap_host_ref_release(b, &b_ref, 1));
}

test "libglowcap_host: retaining a capability owns another occurrence without a wire call" {
    const a = try newHost(0x61);
    defer _ = cd.glowcap_host_release(a);
    const b = try newHost(0x62);
    defer _ = cd.glowcap_host_release(b);
    var original: c.GlowcapReference = .{ .id = 0 };
    try expectOk(cd.glowcap_host_spawn(a, widgetBehavior, null, null, &original));
    var retained: c.GlowcapReference = .{ .id = 123 };
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, cd.glowcap_host_ref_retain(null, &original, &retained));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, cd.glowcap_host_ref_retain(a, null, &retained));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, cd.glowcap_host_ref_retain(a, &original, null));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NOT_FOUND, cd.glowcap_host_ref_retain(b, &original, &retained));
    try std.testing.expectEqual(@as(u64, 123), retained.id);
    try expectOk(cd.glowcap_host_ref_retain(a, &original, &retained));
    try std.testing.expectEqual(original.id, retained.id);
    // There is no session or remote operation to create the additional root.
    try expectOk(cd.glowcap_host_ref_release(a, &original, 1));
    var further: c.GlowcapReference = .{ .id = 0 };
    try expectOk(cd.glowcap_host_ref_retain(a, &retained, &further));
    try expectOk(cd.glowcap_host_ref_release(a, &retained, 1));
    try expectOk(cd.glowcap_host_ref_release(a, &further, 1));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NOT_FOUND, cd.glowcap_host_ref_retain(a, &original, &retained));
    try std.testing.expectEqual(c.GLOWCAP_ERR_NOT_FOUND, cd.glowcap_host_ref_release(a, &original, 1));
}

test "libglowcap_host: raw capability ids are opaque and process-unique across equal-seed Hosts" {
    const a = try newHost(0x55);
    defer _ = cd.glowcap_host_release(a);
    const b = try newHost(0x55);
    defer _ = cd.glowcap_host_release(b);
    try setAdvertisedLocator(a, tcpLocator("a"));
    try setAdvertisedLocator(b, tcpLocator("b"));
    var a_session: ?*cd.GlowcapHostSession = null;
    try expectOk(openAccepted(a, "tcp", 3, &a_session));
    defer _ = cd.glowcap_host_session_release(a_session);
    var b_session: ?*cd.GlowcapHostSession = null;
    try expectOk(openAccepted(b, "tcp", 3, &b_session));
    defer _ = cd.glowcap_host_session_release(b_session);

    var a_first: c.GlowcapReference = .{ .id = 0 };
    var a_second: c.GlowcapReference = .{ .id = 0 };
    var b_first: c.GlowcapReference = .{ .id = 0 };
    try expectOk(cd.glowcap_host_session_spawn(a_session, widgetBehavior, null, null, &a_first));
    try expectOk(cd.glowcap_host_session_spawn(a_session, widgetBehavior, null, null, &a_second));
    try expectOk(cd.glowcap_host_session_spawn(b_session, widgetBehavior, null, null, &b_first));

    try std.testing.expect(a_first.id != 0 and a_second.id != 0 and b_first.id != 0);
    try std.testing.expect(a_first.id != b_first.id);
    try std.testing.expect(a_second.id != a_first.id +% 1);
    try std.testing.expect(a_first.id != (@as(u64, 1) << 62));
}

test "libglowcap_host: a hosted actor survives its originating Port" {
    const first_client = try newHost(0x57);
    defer _ = cd.glowcap_host_release(first_client);
    const second_client = try newHost(0x58);
    defer _ = cd.glowcap_host_release(second_client);
    const server = try newHost(0x59);
    defer _ = cd.glowcap_host_release(server);

    var dials = Dials{};
    var watches = Watches{};
    const hosts = [_]?*cd.GlowcapHost{ first_client, second_client, server };
    const first = try openPair(&hosts, first_client, server, "127.0.0.1:7057", &dials, &watches);
    const second = try openPair(&hosts, second_client, server, "127.0.0.1:7058", &dials, &watches);
    defer _ = cd.glowcap_host_session_release(second.a);
    defer _ = cd.glowcap_host_session_release(second.b);

    var counter = Counter{};
    var hosted: c.GlowcapReference = .{ .id = 0 };
    try expectOk(cd.glowcap_host_session_publish(first.b, "widget", 6, widgetBehavior, &counter, null, &hosted));

    // The actor belongs to the server Host Vat, not to the Port that selected
    // its first projection. Retire both ends of that connection, then call the
    // same opaque Host identity through a sibling server Port.
    try expectOk(cd.glowcap_host_session_release(first.a));
    try expectOk(cd.glowcap_host_session_release(first.b));
    try expectOk(cd.glowcap_host_session_tell(second.b, &hosted, "poke", 4, null, 0));
    try std.testing.expectEqual(@as(u32, 1), counter.pokes);
}

test "libglowcap_host: rejected recursive projection releases every reference occurrence" {
    const client = try newHost(0x55);
    defer _ = cd.glowcap_host_release(client);
    const server = try newHost(0x56);
    defer _ = cd.glowcap_host_release(server);
    var dials = Dials{};
    var watches = Watches{};
    const hosts = [_]?*cd.GlowcapHost{ client, server };
    const pair = try openPair(&hosts, client, server, "127.0.0.1:7003", &dials, &watches);
    defer _ = cd.glowcap_host_session_release(pair.a);
    defer _ = cd.glowcap_host_session_release(pair.b);

    // Two wire occurrences of the same import surround a handoff-receive arm.
    // A receive is an exporter bootstrap request, never an application value,
    // so the whole projection fails and neither reference occurrence may
    // survive as invisible Host or import authority. Error is
    // not this sentinel: it is a first-class fulfilled value.
    try cd.testing.importObject(pair.a, 7);
    try cd.testing.importObject(pair.a, 7);
    var handoff = model.Handoff{ .receive = .{
        .receiving_session = "session",
        .receiving_side = "side",
        .handoff_count = 0,
        .signed_give = .{
            .recipient_key = "recipient",
            .exporter = .{ .transport = "memory", .designator = "exporter" },
            .gifter_exporter_session = "gifter-session",
            .gifter_side = "gifter-side",
            .gift_id = &(@as([model.handoff_gift_id_bytes]u8, @splat(0x77))),
            .signature = "give-signature",
        },
        .signature = "receive-signature",
    } };
    const args = [_]model.Argument{
        .{ .reference = .{ .far = model.FarRef.object(7) } },
        .{ .handoff = &handoff },
        .{ .reference = .{ .far = model.FarRef.object(7) } },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.UnsupportedValue, cd.testing.projectArgs(client, pair.a, arena.allocator(), &args));
    try std.testing.expectEqual(@as(usize, 0), try cd.testing.liveCapabilityCount(client));
    try std.testing.expectEqual(@as(u64, 0), try cd.testing.importRefcount(pair.a, 7));
}

// ── C argument/reference construction (shared across the c_abi suite) ────────

test "host action FAIL carries the core-owned broken or closed result" {
    const client = try newHost(0x3a);
    defer _ = cd.glowcap_host_release(client);
    const server = try newHost(0x3b);
    defer _ = cd.glowcap_host_release(server);
    const hosts = [_]?*cd.GlowcapHost{ client, server };
    var dials = Dials{};
    var watches = Watches{};
    const pair = try openPair(&hosts, client, server, "127.0.0.1:7009", &dials, &watches);
    defer _ = cd.glowcap_host_session_release(pair.a);
    defer _ = cd.glowcap_host_session_release(pair.b);

    var broken_vow: u64 = 0;
    try expectOk(cd.glowcap_host_session_fetch(pair.a, "pending", 7, &broken_vow));
    try expectOk(cd.glowcap_host_session_break_far_vows(pair.a, "partner broke", 13));
    var saw_broken = false;
    while (true) {
        var action: cd.GlowcapHostAction = undefined;
        const rc = cd.glowcap_host_next_action(client, &action);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) break;
        try expectOk(rc);
        if (action.kind == cd.GLOWCAP_HOST_ACTION_FAIL and action.ticket == broken_vow) {
            try std.testing.expectEqual(c.GLOWCAP_ERR_BROKEN, action.result);
            saw_broken = true;
        }
    }
    try std.testing.expect(saw_broken);

    var closed_vow: u64 = 0;
    try expectOk(cd.glowcap_host_session_fetch(pair.a, "pending", 7, &closed_vow));
    // The fetch never left the queue, so the close names what it discards.
    try std.testing.expectEqual(cd.GLOWCAP_SESSION_END_SESSION, try harness.transportEnded(pair.a, "transport gone", 14, 0));
    var saw_closed = false;
    while (true) {
        var action: cd.GlowcapHostAction = undefined;
        const rc = cd.glowcap_host_next_action(client, &action);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) break;
        try expectOk(rc);
        if (action.kind == cd.GLOWCAP_HOST_ACTION_FAIL and action.ticket == closed_vow) {
            try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, action.result);
            saw_closed = true;
        }
    }
    try std.testing.expect(saw_closed);
}

// ── Behaviors and captures ───────────────────────────────────────────────────

// ── Tests ────────────────────────────────────────────────────────────────────

test "libglowcap_host: Context assigns distinct stable Host diagnostic identities" {
    var context: ?*c.GlowcapContext = null;
    try expectOk(c.glowcap_context_new(&context));
    defer c.glowcap_context_release(context);

    var first: ?*cd.GlowcapHost = null;
    const first_seed = hostSeed(0x08);
    try expectOk(cd.glowcap_host_new_in(context, &first_seed, first_seed.len, frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &first));
    defer _ = cd.glowcap_host_release(first);
    var second: ?*cd.GlowcapHost = null;
    const second_seed = hostSeed(0x09);
    try expectOk(cd.glowcap_host_new_in(context, &second_seed, second_seed.len, frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &second));
    defer _ = cd.glowcap_host_release(second);

    var first_id: u64 = 0;
    var second_id: u64 = 0;
    try expectOk(cd.glowcap_host_diagnostic_id(first, &first_id));
    try expectOk(cd.glowcap_host_diagnostic_id(second, &second_id));
    try std.testing.expectEqual(@as(u64, 1), first_id);
    try std.testing.expectEqual(@as(u64, 2), second_id);
}

test "libglowcap_host: clear-keyed-tcp accept signs the published locator, or its own candidate when none is selected" {
    const crypto = glowcap.crypto;

    // No locator published: the accept-derived candidate (this host's key
    // designator plus the accept-reported address hint) is installed,
    // selected, and signed.
    const seed_a = hostSeed(0x5c);
    const designator_a = crypto.SecretKey.fromSeed(seed_a[0..32].*).publicKey().toDesignator();
    var host_a: ?*cd.GlowcapHost = null;
    try expectOk(cd.glowcap_host_new(&seed_a, seed_a.len, frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &host_a));
    defer _ = cd.glowcap_host_release(host_a);
    var accepted_a: ?*cd.GlowcapHostSession = null;
    try expectOk(openAcceptedKeyed(host_a, "clear-keyed-tcp", &designator_a, "127.0.0.1:9000", &accepted_a));
    defer _ = cd.glowcap_host_session_release(accepted_a);
    var mf_a: c.GlowcapManagedFrame = undefined;
    try expectOk(takeOutbound(accepted_a, &mf_a));
    defer c.glowcap_managed_frame_release(&mf_a);
    const bytes_a = mf_a.bytes.?[0..mf_a.len];
    try std.testing.expect(std.mem.find(u8, bytes_a, "direct-addresses") != null);
    try std.testing.expect(std.mem.find(u8, bytes_a, "127.0.0.1:9000") != null);
    try std.testing.expect(std.mem.find(u8, bytes_a, designator_a[0..]) != null);

    // A published locator is deployment policy: the accept retains its own
    // candidate but the signed hello still carries the published hint.
    const seed_b = hostSeed(0x5d);
    const designator_b = crypto.SecretKey.fromSeed(seed_b[0..32].*).publicKey().toDesignator();
    const published_hint = "127.0.0.1:9010";
    var host_b: ?*cd.GlowcapHost = null;
    try expectOk(cd.glowcap_host_new(&seed_b, seed_b.len, frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &host_b));
    defer _ = cd.glowcap_host_release(host_b);
    var hint_entries: [1]model.HintEntry = undefined;
    try setAdvertisedLocator(host_b, .{
        .transport = "clear-keyed-tcp",
        .designator = &designator_b,
        .hints = model.Hints.forDirectAddresses(published_hint, &hint_entries),
    });
    var accepted_b: ?*cd.GlowcapHostSession = null;
    try expectOk(openAcceptedKeyed(host_b, "clear-keyed-tcp", &designator_b, "10.9.9.9:1", &accepted_b));
    defer _ = cd.glowcap_host_session_release(accepted_b);
    var mf_b: c.GlowcapManagedFrame = undefined;
    try expectOk(takeOutbound(accepted_b, &mf_b));
    defer c.glowcap_managed_frame_release(&mf_b);
    const bytes_b = mf_b.bytes.?[0..mf_b.len];
    try std.testing.expect(std.mem.find(u8, bytes_b, published_hint) != null);
    try std.testing.expect(std.mem.find(u8, bytes_b, "10.9.9.9:1") == null);
}

test "libglowcap_host: a 64-byte seed gives every session its own signing key" {
    // ADR-0028 at the byte-fed tier. The core draws no entropy, so the
    // embedder supplies a session-key root after the durable identity in the
    // one seed buffer, and each session then signs with its own key. A
    // durable-only 32-byte seed is refused, CapTP session keys must not
    // silently reuse the identity seed.
    const crypto = glowcap.crypto;

    const durable = @as([32]u8, @splat(0x71));
    var seed_with_root: [64]u8 = undefined;
    @memcpy(seed_with_root[0..32], &durable);
    @memcpy(seed_with_root[32..], &@as([32]u8, @splat(0x72)));

    var refused: ?*cd.GlowcapHost = null;
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        cd.glowcap_host_new(&durable, durable.len, frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &refused),
    );
    try std.testing.expect(refused == null);

    var host: ?*cd.GlowcapHost = null;
    try expectOk(cd.glowcap_host_new(&seed_with_root, seed_with_root.len, frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &host));
    defer _ = cd.glowcap_host_release(host);
    try setAdvertisedLocator(host, tcpLocator("127.0.0.1:7401"));

    // Two sessions, two hellos. Each carries the key that session signed with.
    var first: ?*cd.GlowcapHostSession = null;
    try expectOk(openAccepted(host, "tcp", 3, &first));
    defer _ = cd.glowcap_host_session_release(first);
    var second: ?*cd.GlowcapHostSession = null;
    try expectOk(openAccepted(host, "tcp", 3, &second));
    defer _ = cd.glowcap_host_session_release(second);

    var first_key: [32]u8 = undefined;
    var second_key: [32]u8 = undefined;
    inline for (.{ .{ first, &first_key }, .{ second, &second_key } }) |pair| {
        var mf: c.GlowcapManagedFrame = undefined;
        try expectOk(takeOutbound(pair[0], &mf));
        defer c.glowcap_managed_frame_release(&mf);
        const view = try glowcap.ocapn.codec.syrup.decodeBody(.{ .bytes = mf.bytes.?[0..mf.len], .shape = .byte });
        @memcpy(pair[1], view.start_session.session_pubkey[0..32]);
    }

    try std.testing.expect(!std.mem.eql(u8, &first_key, &second_key));
    // And neither is the durable identity, which stays the host's own name.
    const durable_key = crypto.SecretKey.fromSeed(durable).publicKey();
    try std.testing.expect(!std.mem.eql(u8, &first_key, durable_key.asBytes()));
    try std.testing.expect(!std.mem.eql(u8, &second_key, durable_key.asBytes()));
}

test "libglowcap_host: one PartnerIdentity reports session key, durable name, and provenance apart" {
    // ADR-0028 evidence item 11 at the C tier: the three facts are one struct
    // and are not conflated. clear-keyed-tcp supplies no channel proof, so its
    // key-shaped designator remains unauthenticated.
    const crypto = glowcap.crypto;

    const server_seed = hostSeed(0x6d);
    const designator = crypto.SecretKey.fromSeed(server_seed[0..32].*).publicKey().toDesignator();
    const hint = "127.0.0.1:9100";

    var client: ?*cd.GlowcapHost = null;
    const client_seed = hostSeed(0x6c);
    try expectOk(cd.glowcap_host_new(&client_seed, client_seed.len, frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &client));
    defer _ = cd.glowcap_host_release(client);
    var server: ?*cd.GlowcapHost = null;
    try expectOk(cd.glowcap_host_new(&server_seed, server_seed.len, frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &server));
    defer _ = cd.glowcap_host_release(server);

    const transport = model.transport.clear_keyed_tcp;
    try ensureAdvertisedLocator(client, transport);
    var hint_entries: [1]model.HintEntry = undefined;
    try setAdvertisedLocator(server, .{
        .transport = transport,
        .designator = &designator,
        .hints = model.Hints.forDirectAddresses(hint, &hint_entries),
    });

    var accepted: ?*cd.GlowcapHostSession = null;
    try expectOk(openAcceptedKeyed(server, transport, &designator, hint, &accepted));
    defer _ = cd.glowcap_host_session_release(accepted);
    var dialed: ?*cd.GlowcapHostSession = null;
    try expectOk(openDialed(
        client,
        transport.ptr,
        transport.len,
        &designator,
        designator.len,
        &dialed,
    ));
    defer _ = cd.glowcap_host_session_release(dialed);

    var captp_version: u32 = std.math.maxInt(u32);
    var codec: u32 = std.math.maxInt(u32);
    var features: u32 = std.math.maxInt(u32);

    var transport_name: ?[*]const u8 = @ptrFromInt(1);
    var transport_name_len: usize = std.math.maxInt(usize);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_NULL_POINTER,
        cd.glowcap_host_session_transport_name(dialed, &transport_name, null),
    );
    try std.testing.expectEqual(@as(?[*]const u8, @ptrFromInt(1)), transport_name);
    try std.testing.expectEqual(std.math.maxInt(usize), transport_name_len);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_NULL_POINTER,
        cd.glowcap_host_session_transport_name(dialed, null, &transport_name_len),
    );
    try std.testing.expectEqual(std.math.maxInt(usize), transport_name_len);
    try expectOk(cd.glowcap_host_session_transport_name(dialed, &transport_name, &transport_name_len));
    try std.testing.expectEqualStrings(transport, transport_name.?[0..transport_name_len]);
    const borrowed_transport_name = transport_name;

    try std.testing.expectEqual(
        c.GLOWCAP_ERR_WOULD_BLOCK,
        cd.glowcap_host_session_profile(dialed, &captp_version, &codec, &features),
    );
    try std.testing.expectEqual(std.math.maxInt(u32), captp_version);
    try std.testing.expectEqual(std.math.maxInt(u32), codec);
    try std.testing.expectEqual(std.math.maxInt(u32), features);

    var dials = Dials{};
    var watches = Watches{};
    const hosts = [_]?*cd.GlowcapHost{ client, server };
    const pair = Pair{ .a = dialed, .b = accepted };
    try pump(&hosts, &.{pair}, &dials, &watches);
    try std.testing.expect(cd.glowcap_host_session_is_open(dialed) != 0);
    try expectOk(cd.glowcap_host_session_profile(dialed, &captp_version, &codec, &features));
    try std.testing.expectEqual(c.GLOWCAP_CAPTP_V1_0, captp_version);
    try std.testing.expectEqual(c.GLOWCAP_CODEC_SYRUP, codec);
    try std.testing.expectEqual(c.GLOWCAP_FEATURE_FULL & ~c.GLOWCAP_FEATURE_MULTI_LOCATION, features);

    captp_version = std.math.maxInt(u32);
    codec = std.math.maxInt(u32);
    features = std.math.maxInt(u32);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_NULL_POINTER,
        cd.glowcap_host_session_profile(dialed, null, &codec, &features),
    );
    try std.testing.expectEqual(std.math.maxInt(u32), captp_version);
    try std.testing.expectEqual(std.math.maxInt(u32), codec);
    try std.testing.expectEqual(std.math.maxInt(u32), features);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_NULL_POINTER,
        cd.glowcap_host_session_profile(dialed, &captp_version, null, &features),
    );
    try std.testing.expectEqual(std.math.maxInt(u32), captp_version);
    try std.testing.expectEqual(std.math.maxInt(u32), codec);
    try std.testing.expectEqual(std.math.maxInt(u32), features);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_NULL_POINTER,
        cd.glowcap_host_session_profile(dialed, &captp_version, &codec, null),
    );
    try std.testing.expectEqual(std.math.maxInt(u32), captp_version);
    try std.testing.expectEqual(std.math.maxInt(u32), codec);
    try std.testing.expectEqual(std.math.maxInt(u32), features);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_NULL_POINTER,
        cd.glowcap_host_session_profile(dialed, null, null, null),
    );
    try std.testing.expectEqual(std.math.maxInt(u32), captp_version);
    try std.testing.expectEqual(std.math.maxInt(u32), codec);
    try std.testing.expectEqual(std.math.maxInt(u32), features);

    try expectOk(cd.glowcap_host_session_profile(dialed, &captp_version, &codec, &features));
    try expectOk(cd.glowcap_host_session_transport_name(dialed, &transport_name, &transport_name_len));
    try std.testing.expectEqual(borrowed_transport_name, transport_name);
    try std.testing.expectEqualStrings(transport, transport_name.?[0..transport_name_len]);

    var identity: cd.GlowcapPartnerIdentity = undefined;
    try expectOk(cd.glowcap_host_session_partner_identity(dialed, &identity));

    // Session identity: 32 raw key bytes.
    try std.testing.expectEqual(@as(usize, 32), identity.session_key_len);
    // Durable identity: the 64-hex designator, a different length and a
    // different spelling from the key above.
    try std.testing.expectEqualStrings(&designator, identity.designator.?[0..identity.designator_len]);
    try std.testing.expectEqual(identity.session_key_len * 2, identity.designator_len);
    // Provenance: what authenticated that durable name.
    try std.testing.expectEqual(
        cd.GLOWCAP_DURABLE_PROVENANCE_UNAUTHENTICATED,
        identity.provenance,
    );

    try std.testing.expectEqual(cd.GLOWCAP_SESSION_END_CLEAN, try harness.transportEnded(dialed, "transport gone", 14, 0));
    captp_version = std.math.maxInt(u32);
    codec = std.math.maxInt(u32);
    features = std.math.maxInt(u32);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_CLOSED,
        cd.glowcap_host_session_profile(dialed, &captp_version, &codec, &features),
    );
    try std.testing.expectEqual(std.math.maxInt(u32), captp_version);
    try std.testing.expectEqual(std.math.maxInt(u32), codec);
    try std.testing.expectEqual(std.math.maxInt(u32), features);
    try expectOk(cd.glowcap_host_session_transport_name(dialed, &transport_name, &transport_name_len));
    try std.testing.expectEqual(borrowed_transport_name, transport_name);
    try std.testing.expectEqualStrings(transport, transport_name.?[0..transport_name_len]);
}

// ── Dial planner (glowcap_host_plan_dial) ────────────────────────────────────
//
// The C wrapper over driver_core.planDial: the transport dispatch,
// designator validation, host:port resolution, and reachability decision the
// bindings share instead of re-expressing. The pure logic is exhaustively
// tested in test/driver/dial_plan_test.zig; these lock the C marshalling, the
// posture-policy mapping, the borrowed views, and the typed error code.
