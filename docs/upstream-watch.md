---
type: living
description: Open OCapN and Goblins questions that glowcap cannot settle alone.
sources:
  - resource: /src/ocapn/
  - resource: /conformance/ocapn-findings/
---

# Waiting on upstream

These are open questions in OCapN and Spritely Goblins that glowcap cannot
settle alone. The [roadmap](roadmap.md#waiting-on-upstream) holds the work each
one unblocks. Each section names
the proposal deciding it, because `glowcap-next` follows current direction as
well as merged text. Each number below was checked on October 13, 2026.

The [conformance manifest](ocapn-conformance.md) says which draft sections
each profile has adopted, deferred, or left pending.

Where two pinned sources disagree, `zig build ocapn-findings-check` reproduces
the disagreement against the exact upstream revisions this repository pins, and
fails if an observation stops matching its source. The
[findings corpus](../conformance/ocapn-findings/README.md) has the details.

## Session cryptography shape

OCapN PR 288 changes `op:start-session` from four fields to five by adding a
`crypto-version`. It also replaces the structured gcrypt public-key and
signature records with 32-byte Ed25519 public keys and 64-byte signatures.
That is a wire-breaking session change.

PR 288 merged on September 8, 2026. The merged text names the required
version as `Ed25519_SHA256` when describing the sender and `Ed25519` when
describing the receiver, and the implementation guide's example hello writes
`Ed25519`. The specification reference tracks the merged text independently
of adoption. The manifest defers the shared opening and dependent crypto
records until the contract is consistent and the suite and Goblins agree.
Session codecs, fixtures, live Goblins checks, and both profiles move together
when that transition is adopted.

The [message size change](https://github.com/ocapn/ocapn/commit/31e6168)
adds a sixth field. A peer declares its maximum encoded message size in
bytes just after the crypto token. A sender must respect that limit.

The [suite at 924a6fba6952](https://github.com/ocapn/ocapn-test-suite/commit/924a6fba6952)
uses the intermediate five-field form. The pinned Racket Goblins and the
suite used by the live checks still agree on four fields. Neither suite
revision exercises the six-field opening.

The [transition plan](planning/ocapn-crypto-version-handshake.md) lists what
must be ready upstream and the steps after that.

## OCapN Null

Goblins does not marshal Null and the upstream encoding is unsettled, so
glowcap keeps unknown Syrup records as tagged values. Converging would mean a
model arm, codec round trips, and a live Goblins check.

## Locator hints type

The draft describes hints as a mapping. The pinned Racket Goblins constructor contract
accepts only false or a string. The wire unmarshaller builds nodes through the
raw constructor, so a mapping-shaped hints field does decode in practice.
`zig build goblins-gift-hints` observes this live and keeps it pinned with
opaque route metadata. No glowcap authentication mechanism depends on the
extension point.

## Handoff withdrawal lookup

Racket Goblins at the pinned revision resolves a give's session by the full
node value including hints, while its own node equality ignores hints. glowcap embeds the peer-owned
acceptable-location claim verbatim. That selected route may differ from the
transport carrying the session. Onion uses the stable hint-less locator. An
iroh direct-address refresh applies to subsequent sessions and gifts. This is
pinned interop behavior, not a glowcap architecture boundary.

## Handoff count across independent receiver sessions

Goblins records an accepted `handoff-count` on the Gifter-Exporter session.
The count belongs to the Receiver-Exporter session named by the receive
certificate. So two independent receivers that each start at zero collide on
their shared Gifter-Exporter session, and Goblins rejects the second valid
certificate. The same happens when one receiver reconnects with a fresh
counter.

glowcap's V1 redeem path issues from one counter for the Node's lifetime, so
its own replacement sessions never move backward
(`zig build goblins-rooms-dm-iroh`). Independent receivers cannot coordinate a
counter the protocol assigns to separate sessions.
`zig build goblins-rooms-matrix-iroh` reproduces the rejection, and
`conformance/ocapn-findings/` holds the source records.

## Answer references outside target position

The draft gives an answer position to the peer that sent the `op:deliver`
holding it, and it has no descriptor for naming the receiver's question back
to it. The 2025-05-16 meeting minutes
(`conformance/ocapn-spec/upstream/meeting-minutes/`) record the rule and
point at issue 168. So a promise passed as an argument travels as the sender's
own question or its own promise export. A peer that forwards a received call
cannot re-send a `desc:answer` it did not write, and glowcap breaks such a
forward with a typed reason
([boundaries](boundaries.md#protocol-and-interop)). Goblins 0.18.0 reads
`desc:answer` in target position only and never writes one elsewhere.

## Message ordering

OCapN PR 281 would write down an end-to-end reference FIFO order: messages one
peer sends to a particular object or promise arrive in the order they were sent,
and that order survives promise shortening. glowcap's local invariant matches
that shape: every shortening edge names an import on the same session, so a
retargeted deliver leaves on the same wire its predecessors left on. A test in
`test/engine/peer/shortening_test.zig` pins the retargeting and same-wire
emission.

No live check with an outside peer covers the receiver's half. Automatic shortening runs
only under `glowcap-next`, the Goblins checks use CapTP 1.0, and two glowcap
peers cannot test it either, because glowcap mints no free-standing promise for
a partner to listen on. Watch the proposal for a requirement that reaches
across sessions, which this session-local design cannot express.

## Goblins Error interop

The pinned OCapN Model defines Error as Passable data. OCapN PR 248 and issue
142 track its still-open invariants. glowcap carries that value through the
neutral model, both codecs, the owning Host, the C ABI, and every binding. A
broken promise remains a different result shape. The pinned Goblins
unmarshaller refuses an `<error>` record, so glowcap's Goblins-compatible
resolver callback keeps its established bare-Symbol break reason. Watch for a
shared live-peer form before changing that profile.

## Sets, keywords, and one concrete encoding

The draft model lists neither Set nor Keyword. Goblins marshals both, so glowcap
follows the Goblins wire, including canonical set order and duplicate refusal.
Issue 283 asks whether the model should carry maps and sets, and issue 275 asks
the wider question of a single concrete encoding. Either could move glowcap's
Syrup encoding, and neither is decided.

## Sturdyrefs and tagged values in the model

PR 227 would add sturdy references to the model document, and PR 247 proposes a
Syrup representation for Tagged. glowcap ships both, following Goblins.
Watch for a chosen representation that differs from the one on the wire.

## Deposit-gift descriptor direction

The CapTP text's `deposit-gift` example shows the gifted reference as a
`desc:import-object`. PR 244 reports that it should be a `desc:export`, because
the gifter is naming an object the exporter itself exported. glowcap sends the
exported form, the one the live Goblins gift checks redeem, and accepts
either shape on receive.

## Goblins over iroh

Goblins ships the standardized onion netlayer, but not an iroh netlayer.
`conformance/goblins-peer/racket/iroh-netlayer.rkt` is the repository-owned
iroh adapter, and `zig build goblins-iroh` holds a live session over it in both
directions. Watch upstream for an iroh netlayer: if Spritely ships one, the
locator value and hint names are what have to agree.

## Algorithms

glowcap replaces an algorithm below when a published result lowers its
security below 128 bits against any opponent, or when NIST or the Noise
authors withdraw it. The
[joint statement](https://www.anthropic.com/news/joint-statement-cryptography)
of December 2026 and the
[review group's assessment](https://cirg.org/statements/1/) are the current
reading. The [threat model](threat-model.md#an-opponent-who-breaks-elliptic-curves)
says what each transport keeps if elliptic curves fall.

| Algorithm | What glowcap uses it for | Standing |
| --- | --- | --- |
| X25519 | Key agreement in `noise-tcp` and `noise-relay`, paired with ML-KEM-1024 | Elliptic curve, in doubt. Never used alone for a sealed connection |
| Ed25519 | A peer's durable key, each session's signing key, handoff certificates, and half of a sealed peer's proof | Elliptic curve, in doubt. Alone for session and handoff signatures |
| ML-KEM-1024 | Key agreement in `noise-tcp` and `noise-relay`, paired with X25519 | FIPS 203. Under study, no practical result |
| ML-DSA-87 | The other half of a sealed peer's proof, and the fingerprint in a sealed name | FIPS 204. Under study, no practical result |
| ChaCha20-Poly1305 | Sealing every record of a sealed connection | Not in doubt |
| BLAKE2s | The transcript and key derivation of the sealed handshake | Not in doubt |
| BLAKE3 | Deriving session seeds and the ML-DSA-87 seed, the sealed name's fingerprint, and wire hashes | Not in doubt |
| SHA-256 | The peer and session ids OCapN defines | Not in doubt |

Replacing one is a new handshake name and one module
([ADR-0081](decisions/adr/ADR-0081-hybrid-sealed-key-agreement.md),
[ADR-0082](decisions/adr/ADR-0082-hybrid-sealed-identity.md)).

## Zig QUIC

glowcap uses iroh and does not implement QUIC. The decision reopens when
iroh's protocols stabilize and a production Zig QUIC stack exists
([ADR-0021](decisions/adr/ADR-0021-iroh-transport-sidecar.md)).

## An encrypted identity layer

OCapN issue 208 proposes a Noise-based identity layer that would run inside any
byte transport, and an NLnet grant funds a standardized end-to-end encrypted
relay netlayer at Spritely. Neither has spec text yet. glowcap's own sealed
channel is [ADR-0041](decisions/adr/ADR-0041-sealed-byte-channels.md)
(`Noise_XK` under two glowcap-only symbols, `noise-tcp` and `noise-relay`).
If upstream lands a Noise netlayer, the handshake pattern, prologue, and
locator shape are what have to agree before the symbols can converge.

The `id` locator from
[ADR-0036](decisions/adr/ADR-0036-identity-and-multihome-routing.md) is glowcap's
own, available only with the negotiated `multi_location` feature, and the
[multi-home routes diagrams](protocol-diagrams/08-multihome-routes.md) describe
it. Carrier wrapping, route-key binding, and the hint schema are what must be
reconciled with future spec text.

## Concurrent redemptions to one exporter

Racket Goblins at the pinned revision does not share a session setup that is
still in flight. When a vat redeems two gives from an exporter it has no
session with, each redemption dials, so two sessions open. Each receive
certificate names the session the location table holds when it is signed, and
that need not be the session it travels on, so the exporter refuses it as
invalid for the session. Under CPU load this happened in three to five of ten
runs. The nested gift checks open the recipient's session to the exporter
before redeeming, so both certificates use one session. The single-gift checks
still cover a redemption that dials.
