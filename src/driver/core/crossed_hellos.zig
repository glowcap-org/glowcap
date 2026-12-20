//! Crossed hellos (ADR-0012, ADR-0028). The transport and designator
//! identify which pending dial races an accepted hello. The initiators'
//! fresh session keys decide which connection survives. Only a collision
//! needs both public identifiers.

const std = @import("std");

const model = @import("model");

const foundation = @import("foundation");
const crypto = @import("crypto");

const host_mod = @import("host.zig");
const host_pump = @import("host/pump.zig");

/// Both the locator match and the later verified partner match compare
/// the same two initiators. On a tie each side keeps its own outbound.
pub fn preferAccepted(dialed: crypto.PeerKey, accepted_partner: crypto.PeerKey) bool {
    const ours = crypto.derivePublicIdentifier(dialed);
    const theirs = crypto.derivePublicIdentifier(accepted_partner);
    return std.mem.order(u8, &ours.bytes, &theirs.bytes) == .lt;
}

pub const TiebreakError = foundation.error_sets.Of(crypto.PeerKey.fromSlice) ||
    host_mod.HostError ||
    host_pump.CondemnError;

pub fn tiebreakInbound(self: *host_mod.Host, session: *host_mod.HostSession, ss: model.view.StartSession) TiebreakError!void {
    const partner_key = try crypto.PeerKey.fromSlice(ss.session_pubkey);
    const designator = ss.acceptable_location.designator;
    // Signing a locator binds the claim to the session key. For a key
    // designator the two must agree before this peer can cancel our dial.
    // An address transport has no ownership proof at hello time. The
    // OCapN tiebreak uses the claimed address during the pending open
    // only. See docs/boundaries.md for the remaining exposure.
    const profile = try self.transportProfile(ss.acceptable_location.transport);
    if (profile.designator_scheme == .key) {
        const claimed = profile.durableName(designator) orelse return;
        if (!claimed.ed25519.eql(partner_key)) return;
    }
    const dial_target: host_mod.DialTarget = .{
        .transport = ss.acceptable_location.transport,
        .designator = designator,
    };
    const outbound = dial_target.oldestOpening(self) orelse return;
    if (!preferAccepted(outbound.sessionPublicKey(), partner_key)) {
        // Not lower: this accepted session is the loser; the pair keeps
        // the session our own dial opened.
        try host_pump.condemn(self, session, .crossed_hellos, "crossed hellos: higher-keyed side aborting its inbound session");
        return;
    }
    // Condemn the attempt used for the comparison. A stricter dial may have
    // hidden it in the target directory while both handshakes were opening.
    try host_pump.condemn(self, outbound, .crossed_hellos, "crossed hellos: lower-keyed side aborting its outbound session");
}
