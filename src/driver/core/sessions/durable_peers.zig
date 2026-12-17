//! The Host's durable-peer index: a partner's proved durable name to the
//! session that proved it (ADR-0028, ADR-0082).
//!
//! It is the second of the Host's two peer directories. `Host.partner_by_side`
//! names a session incarnation through the key that signed it, which a
//! handoff certificate resolves against. This one names the durable peer a
//! locator designates, the question "do I already have a session reaching
//! P" asks. Every session draws a fresh signing key and the durable name is
//! stable across connections, so dial dedup through the side index would
//! miss the existing peer.
//!
//! A row's key is the name the session's channel proved, written once that
//! evidence proves the name the partner's hello claimed. An unproved claim
//! is never a key, because a claim anyone can make is the squatting hazard
//! `directory.liveSessionForDial` refuses. A peer reached under its Ed25519
//! key alone and under its sealed name holds two rows. `get` asks for one
//! exact name, so only equal evidence makes two sessions one peer reached
//! twice. `reaching` asks which session's evidence proves a name: a sealed
//! session also answers for the key its name starts with, and no session
//! answers for a name stronger than its own evidence (`DurableName.proves`).
//!
//! The key is the name's bytes and not its designator text, so a row is
//! written from a borrowed hello before apply, when duplicate collapse needs
//! it, without keeping bytes the frame owns.

const std = @import("std");

const crypto = @import("crypto");
const engine = @import("engine");

pub const DurablePeers = struct {
    rows: std.AutoHashMapUnmanaged(crypto.DurableName, engine.PeerHandle) = .empty,
    /// The newest sealed row of each Ed25519 key, for `reaching`.
    sealed: std.AutoHashMapUnmanaged(crypto.PeerKey, engine.PeerHandle) = .empty,

    pub fn deinit(self: *DurablePeers, gpa: std.mem.Allocator) void {
        self.rows.deinit(gpa);
        self.sealed.deinit(gpa);
    }

    /// The session indexed under exactly `name`. The caller still checks it
    /// is live, because a row can outlive its session's last pump.
    pub fn get(self: *const DurablePeers, name: crypto.DurableName) ?engine.PeerHandle {
        return self.rows.get(name);
    }

    /// A session whose evidence proves `name`: the row under exactly `name`,
    /// or for a key alone the sealed row of that key. The caller still
    /// checks it is live.
    pub fn reaching(self: *const DurablePeers, name: crypto.DurableName) ?engine.PeerHandle {
        if (self.rows.get(name)) |peer| return peer;
        if (name.ml_dsa_fingerprint != null) return null;
        return self.sealed.get(name.ed25519);
    }

    /// Make room for one name, so `putReserved` cannot fail after a sibling
    /// index has published.
    pub fn reserve(self: *DurablePeers, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        try self.rows.ensureUnusedCapacity(gpa, 1);
        try self.sealed.ensureUnusedCapacity(gpa, 1);
    }

    pub fn putReserved(self: *DurablePeers, name: crypto.DurableName, peer: engine.PeerHandle) void {
        self.rows.putAssumeCapacity(name, peer);
        if (name.ml_dsa_fingerprint != null) self.sealed.putAssumeCapacity(name.ed25519, peer);
    }

    /// Drop `name`'s row when it still points at `peer`. A condemned session
    /// unindexes twice, and a blind remove would evict a newer session's row
    /// for the same durable peer.
    pub fn removeOwned(self: *DurablePeers, name: crypto.DurableName, peer: engine.PeerHandle) void {
        if (name.ml_dsa_fingerprint != null and self.sealed.get(name.ed25519) == peer)
            std.debug.assert(self.sealed.remove(name.ed25519));
        const held = self.rows.get(name) orelse return;
        if (held != peer) return;
        std.debug.assert(self.rows.remove(name));
    }
};
