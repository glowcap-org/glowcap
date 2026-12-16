# Post-quantum cryptography

Status: active plan, waiting for maintainer review before work starts. Delete
it when the last step lands and the threat model, the decision records, and
the tests own the result.

## What this is for

glowcap leans on one family of mathematics, elliptic curves, for three jobs:

1. **Agreeing on keys**, so nobody between two peers can read an encrypted
   connection.
2. **Proving who answered**, so a peer that dials an address knows it reached
   the holder of that address.
3. **Signing handoffs**, so one peer can pass another a reference to a third
   peer's object and the third peer can check that the pass is real.

That family is now in doubt from two directions. A large quantum computer
breaks it. And in December 2026 Anthropic and OpenAI said their unreleased
models found weaknesses in the mathematics of cryptography the internet uses
today. They named no algorithm. They said the newer NIST standards rest on
different mathematics and are not affected, and they moved their own
migration to the first half of 2027.

This plan makes sure no security property of glowcap rests on elliptic curves
alone. Each of the three jobs gets a second algorithm from the newer
standards, used together with the current one, so that an opponent must break
both.

## Where things stand

**In glowcap**

| Job | Today | Who decides the fix |
| --- | --- | --- |
| Agreeing on keys, in glowcap's own encrypted connections (direct and through a relay) | Elliptic curves only. A recording made today can be read once the curve is broken. | glowcap. Goblins does not speak this connection. |
| Proving who answered, in those connections | Elliptic curves only. Once the curve is broken, an opponent can pose as any peer. | glowcap. |
| A peer's address | The address is the peer's elliptic-curve public key. | glowcap, and it changes what an address means. |
| Signing the opening message and handoffs | Elliptic curves only, with a fresh key per session. OCapN defines these signatures. | OCapN for the Goblins-compatible `1.0` profile. glowcap for `glowcap-next`. |
| iroh, Tor, and browser WebRTC connections | Each brings its own cryptography. glowcap turns on iroh's paired key agreement, X25519 with ML-KEM-768. Its peer identity and Tor's addresses are elliptic-curve keys. | Their projects. glowcap turns on what they offer and says what they do not cover. |
| Ciphers and hashes | Not in doubt. The published results against them reach weakened test versions only. | Nothing to do but watch. |

Goblins is not affected by anything glowcap changes in the first two rows.
Goblins reaches glowcap over plain TCP, Tor, iroh, and a relay, and none of
those use glowcap's encrypted connection.

**Outside glowcap**

- **The newer standards are also being studied by AI.** In 2026 Anthropic
  models found a real weakening of HAWK, a signature candidate, and published
  new theoretical quantum results against the lattice mathematics the NIST
  standards use. An independent review group of cryptographers called those
  results far from practical. Its advice: keep moving to the newer
  standards, use the strongest size an application can afford, pair
  algorithms built on different mathematics, and make algorithms easy to
  swap.
- **The Noise framework is being extended.** glowcap's encrypted connection
  follows Noise. Its authors began drafting an official way to use the new
  key agreement in December 2026. The draft is two weeks old and still
  changing.
- **OCapN is drafting its own encrypted netlayer.** It is built on the same
  Noise handshake glowcap uses, with elliptic curves only. A separate OCapN
  issue asks for cryptographic suites that can be replaced without a new
  protocol version, and names post-quantum as the reason. The field that
  would name a suite is merged but its text is inconsistent, and Goblins has
  not implemented it.
- **The new algorithms are in the pinned Zig standard library.** ML-KEM does
  key agreement and ML-DSA does signatures. glowcap adds no dependency.

**What they cost, measured on the pinned compiler**

- One new key-agreement operation takes about as long as one of today's.
- A new signature takes about five times as long to make as today's, and is
  quicker to check.
- Keys and signatures are large: about 1.6 KB for a key-agreement message,
  and about 2.6 KB for a signing key with 4.6 KB per signature, at the
  strongest sizes. Today's are 32 and 64 bytes.
- The standard library's working form of a key is tens of kilobytes in
  memory. A session must keep only the small seed a key is made from, or the
  goal of 500,000 sessions on one machine is lost.

## The decision

**Pair every elliptic-curve use with a newer algorithm, in two stages, with
`glowcap-next` going first and the `1.0` profile following OCapN.**

- **Pair, never replace.** The curve may already be weak. The newer
  algorithms are young and under study. Used together, an opponent has to
  break both.
- **Strongest sizes.** The cost lands once per connection or handoff, not
  per message, so glowcap can afford the top size of each algorithm.
- **The name is the switch.** Each handshake and signature is tied to a name
  that lists its algorithms, and that name is mixed into the keys. Replacing
  an algorithm is a new name and one module. Two peers with different names
  fail to connect at the first message. Nothing is negotiated, so there is
  nothing for an opponent to downgrade.
- **Stage 1 is key agreement.** It is the only job where the damage is
  already being done, because a recording made today is read later. The
  change is small and follows a construction another network already
  deploys on the same handshake.
- **Stage 2 is proof and signatures.** A peer gets a second signing key from
  the newer standard. Its address grows to carry a fingerprint of that key.
  Each side of an encrypted connection proves itself with both keys. In
  `glowcap-next`, handoffs are signed with both. This is the larger change,
  it is new design, and it starts with a decision record that gets an
  independent AI review.
- **No third profile.** `glowcap-next` already exists so glowcap can move
  ahead of OCapN, and stage 2 moves there. The `1.0` profile stays exactly
  what Goblins speaks, so its signatures stay elliptic-curve-only until
  OCapN adopts a new suite. The opening message stays shared by both
  profiles. The threat model says which profile gives which protection.

Other ways it could go:

- **One stage.** One break for users, but recordings stay exposed until the
  larger design is reviewed and built.
- **Newer algorithms alone.** Smaller and simpler, and one flaw found in a
  young algorithm exposes everything.
- **Wait for Noise and OCapN to settle.** glowcap would match them from the
  start. Neither has a schedule, and OCapN's netlayer is planned for after
  its own 1.0.
- **Keep old and new handshakes side by side.** Old and new releases could
  still talk, and the weak handshake stays available to aim at.

## How the work is handed out

The design below is settled, so a batch can be run by an agent that makes no
design choices. Each batch is one commit by one agent in one worktree. A
batch names its files, the exact change, its tests, and what ends it early.

Stage 1 is ready to run. Its design, its batches, the rules every batch
follows, and the two pieces already built are in the
[key agreement plan](post-quantum-key-agreement.md). Stage 2 has its design
settled here, and its batches are written after stage 1 lands, because they
cite code stage 1 creates.

| Batch | What it does | Needs first | Smallest model that fits |
| --- | --- | --- | --- |
| C | The handshake in Zig | nothing | mid |
| D | Rooms carries it | C | mid |
| F | Algorithm watch | nothing | smallest |
| G | Stage 2 decision record and AI review | C | the planner |
| H to J | Stage 2 code | G | written by G |
| K | Close the plan | everything | smallest |

The threat model's section on an opponent who breaks elliptic curves and
[ADR-0081](../decisions/adr/ADR-0081-hybrid-sealed-key-agreement.md) are
written. F can run beside C in another worktree.

## Stage 2 design: proof and signatures

This is the design the decision record in batch G writes up and the AI
review tries to break. Batch G may change it. Nothing here is built before
that review is answered.

- **A second identity key.** Each peer gets an ML-DSA-87 signing key beside
  its Ed25519 key. Its 32-byte seed is derived from the stored Ed25519 seed
  under its own label, so nothing new is stored and no identity file
  changes. Breaking the curve recovers the Ed25519 signing scalar and never
  the stored seed, so it does not reach the second key.
- **The address doubles in length.** A peer's address on glowcap's own
  encrypted connections becomes 128 hex characters: today's 64-character
  Ed25519 key, then a 32-byte fingerprint of the ML-DSA key. The dialer
  still knows the answerer's curve key before the first byte, so the
  handshake keeps its shape. An old 64-character address is refused by its
  length with a named cause.
- **Both keys prove the peer.** The proof each side sends inside the
  handshake carries the Ed25519 key, the ML-DSA key, and one signature from
  each over the same statement. The checker confirms that the ML-DSA key
  matches the fingerprint in the address, then verifies both signatures.
  Either failure retires the channel.
- **Proof size.** A proof grows from 96 bytes to 7,315. Message two becomes
  8,947 bytes and message three 7,379. Both stay fixed sizes.
- **`glowcap-next` signatures.** Session keys and handoff certificates in
  `glowcap-next` carry a second ML-DSA signature. The shared opening message
  does not change, so the second session key travels in a `glowcap-next`
  message after it. Batch G settles that message's form after reading the
  handoff code.
- **What stage 2 does not cover.** A glowcap peer reached over iroh, Tor, or
  browser WebRTC proves only the keys those transports use. The threat model
  says so per transport.

## Batch G: stage 2 decision record and AI review

Tier: the planner. This batch is design, so it is not handed down.

1. Survey every use of a durable peer key across `src/`, the C headers, and
   the four bindings, and read the handoff code in `src/ocapn/engine/`.
2. Write the decision record from the stage 2 design above, with the
   address type, the proof layout, and the `glowcap-next` message settled to
   the same depth as stage 1's reference section.
3. Give the record and the code, and nothing else, to an AI reviewer that
   took no part in writing either. Ask it to break the design. Answer every
   finding in the record.
4. Add a sentence to `SECURITY.md` that the design has had AI review and no
   human cryptographer's review.
5. Write batches H to J into this plan, with a survey command and a count
   for each sweep.

## Batch K: close the plan

Tier: smallest. Follow the
[rules for every batch](post-quantum-key-agreement.md#rules-for-every-batch).
Update `docs/shipped.md` and `docs/stability.md` to match
the threat model. Remove the roadmap item and the upstream bullet that link
here. Search the tree for links to this file, retarget each to the decision
records, and delete this file and the key agreement plan. Check: `zig build source-check`, exit 0.

## Settled with the maintainer

- Old and new releases stop talking over glowcap's encrypted connections.
  glowcap is prerelease and promises no compatibility.
- The optional iroh transport may take the larger cryptography library its
  paired key agreement needs.
- No paid outside review. Stage 2's design is reviewed by an AI model
  independent of the one that wrote it.
- Raising this with OCapN is the maintainer's to time and write. No batch
  waits on it. The open places are the issue on replaceable cryptographic
  suites and the draft encrypted netlayer.

## Outside sources

[The joint statement](https://www.anthropic.com/news/joint-statement-cryptography),
[the review group's assessment](https://cirg.org/statements/1/),
[the Noise specification](https://noiseprotocol.org/noise.html),
[the Noise hybrid forward secrecy extension](https://github.com/noiseprotocol/noise_hfs_spec),
[the Noise ML-KEM draft](https://github.com/noiseprotocol/noise_update),
[I2P's hybrid NTCP2](https://i2p.net/en/docs/specs/ntcp2-hybrid/),
[OCapN's netlayer draft](https://github.com/ocapn/ocapn/pull/303),
[OCapN's suite issue](https://github.com/ocapn/ocapn/issues/292),
[FIPS 203](https://csrc.nist.gov/pubs/fips/203/final),
[FIPS 204](https://csrc.nist.gov/pubs/fips/204/final), and
[iroh's post-quantum handshakes](https://iroh.computer/blog/iroh-post-quantum-handshakes).
