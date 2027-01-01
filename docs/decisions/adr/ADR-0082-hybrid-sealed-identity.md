---
id: ADR-0082
status: accepted
date: 2026-12-16
tags: ["noise", "handshake", "identity", "post-quantum"]
decision: "A peer on the sealed transport symbols is named by its Ed25519 key and an ML-DSA-87 key fingerprint, and proves both by signing the handshake transcript."
supersedes: []
superseded_by: []
amends: [ADR-0041, ADR-0028]
amended_by: []
---

# ADR-0082 Hybrid sealed identity

## Context

[ADR-0081](ADR-0081-hybrid-sealed-key-agreement.md) keeps a recorded sealed
session unreadable when X25519 is broken. It does not stop that opponent from
posing as a peer. The sealed channel of
[ADR-0041](ADR-0041-sealed-byte-channels.md) authenticates with X25519 static
keys and one Ed25519 signature, and both fall together.

The Ed25519 signature has a second weakness that only matters once the static
keys are broken. It signs the role, the prologue, and the signer's keys, and
none of those change between handshakes. Anyone who dials a peer receives a
proof that stays valid for every later handshake under the same prologue.
Today the static key exchange makes that harmless. An opponent who can
compute a static secret could answer as the peer and replay the proof.

## Decision

### The name

A peer on `noise-tcp` and `noise-relay` is named by a `crypto.HybridPeerKey`:
its Ed25519 key and a 32-byte fingerprint of its ML-DSA-87 public key. The
designator is 128 lowercase hex characters, the Ed25519 key first.

```zig
pub const ml_dsa_fingerprint_bytes: usize = 32;

pub const HybridPeerKey = struct {
    ed25519: PeerKey,
    ml_dsa_fingerprint: [ml_dsa_fingerprint_bytes]u8,

    pub const designator_len: usize = 128;
    pub fn toDesignator(self: HybridPeerKey) [designator_len]u8;
    pub fn fromDesignator(text: []const u8) ?HybridPeerKey;
    pub fn eql(self: HybridPeerKey, other: HybridPeerKey) bool;
    pub fn name(self: HybridPeerKey) DurableName;
};
```

The two transports keep the `key` designator scheme, and their
`sealed_channel` profile field decides the form. One function reads a
designator against a profile, and no other code parses a key designator:

```zig
/// The durable name `designator` carries under this profile, or null when
/// the scheme names no key or the length is not the profile's.
pub fn durableName(self: Metadata, designator: []const u8) ?crypto.DurableName;
```

A sealed profile takes 128 characters and every other `key` profile takes 64.
A designator of the other length is refused before any byte is sent, with
`error.DesignatorNotPeerKey` from `planDialProfile` and
`error.InvalidAddress` from `admitDial`. A Host checks a designator that
claims to be its own against its full hybrid name.

The dialer still knows the answerer's Ed25519 key, and so its X25519 static,
before the first byte. The Noise pattern and the vector of ADR-0081 do not
change.

### The second key

The ML-DSA-87 key pair comes from a 32-byte seed derived from the stored
Ed25519 seed with BLAKE3 in key derivation mode under the context
`glowcap identity ml-dsa-87 v1`. Nothing new is stored and no identity file
changes. An opponent who breaks the curve recovers the Ed25519 signing scalar,
which is a hash of the seed, and never the seed.

The fingerprint is BLAKE3 in key derivation mode under the context
`glowcap identity fingerprint v1`, over the 32-byte Ed25519 key followed by
the 2,592-byte ML-DSA-87 public key.

`sealed.identity.SealedIdentity` holds both signing keys, the encoded ML-DSA
public key, the `HybridPeerKey`, and ML-DSA's working memory. The Host creates one on the heap the
first time a sealed channel or its own hybrid designator needs it. It frees
every session first, then wipes and frees the identity. A handshake block
borrows it and drops the pointer when its handshake completes, fails, or is
wiped.

```zig
pub const SealedIdentity = struct {
    ed25519: crypto.SecretKey,
    ml_dsa: MlDsa.SecretKey,
    ml_dsa_public: [ml_dsa_public_bytes]u8,
    key: crypto.HybridPeerKey,

    pub fn create(gpa: std.mem.Allocator, identity: *const crypto.SecretKey) std.mem.Allocator.Error!*SealedIdentity;
    pub fn destroy(self: *SealedIdentity, gpa: std.mem.Allocator) void;
};
```

### The proof

Each side's handshake payload carries four fields in this order, 7,315 bytes
in all.

| Field | Bytes |
| --- | --- |
| Ed25519 public key | 32 |
| Ed25519 signature | 64 |
| ML-DSA-87 public key | 2,592 |
| ML-DSA-87 signature | 4,627 |

Both signatures cover one 161-byte statement:

| Field | Bytes |
| --- | --- |
| The text `glowcap sealed identity proof v2` | 32 |
| Role of the signer, as the Noise role byte | 1 |
| Transcript | 32 |
| Ed25519 public key | 32 |
| The signer's own X25519 static | 32 |
| ML-DSA fingerprint | 32 |

The transcript is the Noise handshake hash as it stands after the tokens of
the message that carries the proof, just before the proof is encrypted. The
answerer's covers the prologue with its full designator, both sides' fresh
X25519 keys, the dialer's ML-KEM key, and the ML-KEM ciphertext. The
dialer's also covers the answerer's encrypted proof and its own encrypted
static. A proof is therefore good for one handshake and binds the signer's
own key share, so it authenticates even if it is later disclosed. A relayed
handshake leaves the relay without the ML-KEM secret, so it cannot read or
continue the session.

`noise.HandshakeState` writes a message in two steps so the signer can read
that hash, and records it when it reads a message:

```zig
pub fn writeTokens(self: *HandshakeState, out: []u8) NoiseError!usize;
pub fn writePayload(self: *HandshakeState, payload: []const u8, out: []u8) NoiseError![]u8;
/// The handshake hash after the tokens of the message last written or read.
pub fn payloadTranscript(self: *const HandshakeState) [key_bytes]u8;
```

ML-DSA signs with an empty context string and 32 bytes of fresh randomness
derived from the session seed under the domain `glowcap noise proof v1`.

The checker runs in this order and any failure is `error.IdentityMismatch`,
which retires the channel:

1. When the dial named a peer, the Ed25519 key equals the named key.
2. The Ed25519 key maps to the X25519 static the handshake authenticated.
3. The fingerprint of the two public keys equals the named fingerprint, when
   the dial named a peer.
4. The Ed25519 signature verifies.
5. The ML-DSA signature decodes in its one valid form and verifies.

The answerer learns the dialer's `HybridPeerKey` from a proof that passed,
and `SealedChannel.Event.completed` carries it.

Message two is 8,947 bytes and message three is 7,379. Both stay fixed sizes.

### What a session proves

`crypto.DurableName` is a peer's durable name as a designator carries it: an
Ed25519 key, and a fingerprint when the designator has one.

```zig
pub const DurableName = struct {
    ed25519: PeerKey,
    ml_dsa_fingerprint: ?[ml_dsa_fingerprint_bytes]u8,

    pub const max_designator_len: usize = HybridPeerKey.designator_len;
    pub fn fromDesignator(text: []const u8) ?DurableName;
    pub fn writeDesignator(self: DurableName, buf: *[max_designator_len]u8) []const u8;
    pub fn eql(self: DurableName, other: DurableName) bool;
    pub fn proves(evidence: DurableName, name: DurableName) bool;
};
```

The evidence of
[ADR-0028](ADR-0028-session-and-durable-peer-authentication.md) keeps its
two facts. `engine.Peer` gains one borrowed pointer beside its `DurablePin`,
`sealed_name`, to the sealed channel's `HybridPeerKey`. It is the name a
sealed dial demanded and the name the handshake proved, so a session on
another transport stores nothing more. The pointer is the 8 bytes that hold
`peer_session_struct_budget_bytes` at 1,232. These rules hold:

- **Proof.** Evidence proves a name when the Ed25519 keys are equal and, when
  the name carries a fingerprint, the evidence carries the same one. A sealed
  session therefore proves its partner's 64-character name on another
  transport. Only a completed sealed handshake yields a fingerprint.
- **Demand.** Every demand read from a locator is a `DurableName`, in a dial,
  a pending dial, a redeem, and an enliven. No function takes a bare
  `PeerKey` to answer whether a session reaches a peer.
- **The hello's claim.** A dial's demanded name and the hello's claimed name
  must have equal Ed25519 keys, and equal fingerprints when both carry one.
- **The index.** The Host's durable-peer index is keyed by the name the
  channel proved, once that evidence proves the name the hello claimed. Two
  sessions collapse as one peer reached twice only when their evidence is
  equal, so a peer reached under a 64-character name and under a
  128-character name holds two sessions. A dial or an enliven asks which
  live session proves its name: the session under that exact name, or for a
  64-character name the sealed session whose name starts with it. No session
  answers for a name stronger than its evidence.
- **A repeated session key.** A hello whose session key equals a live
  session's is refused when the two channels' evidence differ.
- **A foreign realizer.** `glowcap_host_session_bind_verified_channel_key`
  takes a 64-character name, as today. A sealed session accepts only the
  first 64 characters of the name its handshake proved.
- **An `id` bundle.** A bundle may carry a sealed route whose designator's
  first 64 characters are the `id` key. The demand on that route is the
  64-character `id` name.

### The relay

The rendezvous id a `noise-relay` listener registers, and a dialer asks for,
is the designator's first 64 characters. The relay routes and proves nothing
about the peer, as today, so relay servers do not change.

### What stays Ed25519

Session keys, the signed location in `op:start-session`, and handoff
certificates keep one Ed25519 signature in both profiles. Each session draws
its own key. A forged certificate needs a session secret and the gift's
32-byte random id, and the id travels only inside the gifter's sessions with
the exporter and the recipient. A peer that holds both already holds what
the forgery would yield: the exporter owns the object, and the gifter can
give to itself. A session's public key is not a secret. It is as private as
the weakest session a certificate naming it crosses, and the rule for a
repeated session key covers its disclosure.

A name on `id`, `iroh`, `webrtc`, `clear-keyed-tcp`, `clear-keyed-relay`, or `onion`
stays an Ed25519 key or an address and carries elliptic-curve assurance.

## Alternatives and consequences

- **Sign the fixed statement with both keys.** It keeps the proof ready
  before any byte arrives. The proof stays replayable, which is the weakness
  this record removes.
- **Authenticate with a static ML-KEM key.** It needs a tenth of the stack and
  half the bytes. It also needs a fourth message, makes each side's identity
  known only when the other side's next record opens, and is a pattern with
  no published specification.
- **Name a peer by one 32-byte hash of both keys.** The designator would keep
  its length. The dialer would no longer know the answerer's static key
  first, so the pattern would have to send it, and a peer's name would differ
  from its Ed25519 key on every other transport.
- **Keep the Ed25519 name and send the ML-DSA key unpinned.** An opponent
  would present its own ML-DSA key beside a forged Ed25519 proof.

Consequences:

- Every stored or shared `noise-tcp` or `noise-relay` locator changes. A
  64-character one is refused, so links are shared again.
- ML-DSA-87 comes from mldsa-native, portable C that `build.zig.zon` pins and
  the sealed layer compiles optimized in every build mode. Zig's standard
  library produces the same bytes and keeps its expanded keys and working
  vectors on the caller's stack. A handshake runs on the thread an
  application calls from, so the stack it needs is part of the contract.
- `SealedIdentity` holds the working memory ML-DSA uses. Making the key pair,
  signing, and checking a proof allocate nothing and stay within a small
  stack, which a test measures. A Host's handshakes run one at a time and
  share that memory.
- The tests hold the two implementations to each other: Zig's standard
  library derives the same public key and accepts the same signature.
- An opponent who breaks elliptic curves can still pose as a peer on the
  transports listed above, and so under any 64-character name. It can
  supersede a session whose evidence is that name alone. It cannot be
  accepted under a 128-character name, and it can register a peer's
  rendezvous id, which denies service and nothing more.
- An answerer signs once for every well-formed message one, and a recorded
  message one can be sent again. A half-open sealed connection holds a block
  of about 20 KB. Admission limits on a listener bound both.
- The seed derivation rests on SHA-512 and BLAKE3 staying one-way. The
  standard library's signing loop treats 576 rejected attempts as
  impossible.
- The design has had review by AI models and none by a cryptographer.

## Evidence

[`sealed_name_rules_test.zig`](../../../test/driver/sealed_name_rules_test.zig)
holds each rule of [what a session proves](#what-a-session-proves) against an
opponent that holds a peer's Ed25519 secret and no ML-DSA-87 key of that
peer. [`identity_test.zig`](../../../test/sealed/identity_test.zig) holds the
proof's fields and refusals, and
[`channel_test.zig`](../../../test/sealed/channel_test.zig) the handshake
that carries it. The [threat model](../../threat-model.md#an-opponent-who-breaks-elliptic-curves)
lists the rules beside what the opponent tries.

An AI model that took no part in writing the record was given the record and
the code and asked to break the design. A finding that changed the design is
part of the decision above.
