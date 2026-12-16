//! glowcap is an OCapN / CapTP implementation you use as a library, written in
//! Zig.
//!
//! New here? Read the layers from the bottom up. Each layer leans only on the
//! ones below it, so you can stop wherever you have what you need.
//!
//! - `foundation` is the raw material: wire bytes, who owns a frame, and the
//!   peer and session IDs.
//! - `crypto` is the identity keys: Ed25519 keys and signatures, the names
//!   peers are known by, and the peer and session IDs derived from them.
//! - `sealed` is the encrypted byte channel a `noise-tcp` or `noise-relay`
//!   session runs over: the Noise handshake with its ML-KEM share, the proof
//!   that ties a durable name to it, and the records after it.
//! - `ocapn` is the protocol itself, the four layers that *are* OCapN / CapTP.
//!   Everything else is built on top and adds no protocol of its own:
//!   - `ocapn.model` is the message itself. There's one codec-neutral shape, both
//!     codecs produce it, and the engine acts on it.
//!   - `ocapn.codec` turns that message into bytes and back. Syrup and Cap'n Proto
//!     each do it their own way. Neither one decides what counts as valid.
//!   - `ocapn.session` is the part that does decide. It holds the authoritative
//!     state and checks every message against the protocol before applying it.
//!   - `ocapn.engine` is the `Peer` you hold and drive. It's synchronous
//!     and does no I/O of its own: no sockets, no threads, no hidden scheduler.
//! - `actors` is the actor layer in the style of Spritely Goblins, above the
//!   engine: a `Vat` of local objects, plus session `Port`s that route far sends
//!   over the owning peer. It stays in the sync, no-I/O core and adds no
//!   protocol the engine lacks.
//! - `loam.access` supplies portable resource identity, owned containment, and scope
//!   evaluation. Its graph is application data and creates no actors or Host.
//! - `net` owns transport realization and connection loops. It drives a `Peer`
//!   over byte streams and adds no protocol behavior of its own.
//! - `driver` sits above both `actors` and `net`: `driver.connect` and
//!   `driver.listen` each hand back a `Session`, so a Zig app gets
//!   `connect`, `listen`, `fetch`, `publish`, `spawn`, `send`, `tell`,
//!   `serve`, and `close` (plus `call`, the blocking send-and-await) instead
//!   of a hand-written pump loop. A `Session` is a view onto a `driver.HostRuntime`, which owns the
//!   transport I/O around one core `Host`. You construct the `HostRuntime`
//!   explicitly only when several sessions must share one Host identity, and
//!   that sharing is what lets an introduction from one partner settle as a
//!   live capability from another. It composes. It adds no protocol.
//!
//! The protocol layers, foundation through engine, are deterministic,
//! synchronous, and free of I/O. So are `actors`, Loam, and `driver.core`:
//! none of them touches `std.Io`, sockets, or threads. `net` and `driver` are
//! where the outside world gets in.

pub const foundation = @import("foundation");
pub const crypto = @import("crypto");
pub const sealed = @import("sealed");

/// The OCapN / CapTP protocol core. These four layers *are* the protocol: the
/// codec-neutral `model`, the wire `codec`s, the authoritative `session`, and the
/// `engine` you drive. They are grouped under one namespace because everything
/// around them (`actors`, the adapters, the surfaces) adds no protocol of its
/// own. Reach them as `glowcap.ocapn.engine.Peer`, `glowcap.ocapn.model.Message`,
/// and so on.
pub const ocapn = struct {
    pub const model = @import("model");
    pub const codec = @import("codec");
    pub const session = @import("session");
    pub const engine = @import("engine");
};

pub const actors = @import("actors");
pub const loam = @import("loam");
pub const net = @import("net");
pub const driver = @import("driver");

/// The sync, no-I/O peer you hold and drive, the front door of the engine.
pub const Peer = ocapn.engine.Peer;

/// A vat of local actor objects with near-call and eventual-send above the engine.
pub const Vat = actors.Vat;

/// The owning application session `driver.connect` and `driver.listen` hand back.
pub const Session = driver.Session;

/// Owned wire bytes for one frame. The borrowed counterpart is `Frame.view`.
pub const Frame = foundation.Frame;

// `c_abi` is referenced here so its exported `glowcap_*` symbols are compiled
// into the `libglowcap_ocapn` archive, without exposing the module on the Zig namespace.
comptime {
    _ = @import("c_abi");
}
