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
| Agreeing on keys, in glowcap's own encrypted connections (direct and through a relay) | X25519 paired with ML-KEM-1024. A recording stays unreadable unless both are broken. | glowcap. Goblins does not speak this connection. |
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
  key agreement and ML-DSA does signatures. glowcap uses the standard
  library's ML-KEM. It takes ML-DSA from mldsa-native, which works in memory
  the Host owns, because the standard library's needs up to 0.8 MB of the
  caller's stack.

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
  Each side of an encrypted connection proves itself with both keys, over
  the live handshake. Handoff signatures stay as they are, for the reason
  the decision record gives. This is the larger change and it is new design.
- **No third profile.** `glowcap-next` already exists so glowcap can move
  ahead of OCapN. Stage 2 changes the encrypted connection, which both
  profiles run inside, and no CapTP message. The `1.0` profile stays exactly
  what Goblins speaks.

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

Stage 1's handshake is built. Its two remaining batches and the rules every
batch follows are in the
[key agreement plan](post-quantum-key-agreement.md). Stage 2 has its design
settled in its decision record.

| Batch | What it does | Needs first | Smallest model that fits |
| --- | --- | --- | --- |
| D | Rooms carries it | nothing | mid |
| F | Algorithm watch | nothing | smallest |
| I | The channel and the evidence rules | nothing | the planner |
| J | The C interface and the bindings | I | mid |
| L | Rooms | I | mid |
| K | Close the plan | everything | smallest |

The threat model's section on an opponent who breaks elliptic curves and
[ADR-0081](../decisions/adr/ADR-0081-hybrid-sealed-key-agreement.md) are
written. D, F, and I can each run in their own worktree.

## Stage 2: proof and signatures

[ADR-0082](../decisions/adr/ADR-0082-hybrid-sealed-identity.md) is the
design, settled to types and rules. An AI model that took no part in writing
it tried to break it, and its findings are answered in the record. Three
things in it differ from the first sketch of this plan:

- Each proof signs the live handshake transcript. A proof over fixed facts
  could be replayed once X25519 is broken.
- Session keys and handoff certificates keep one Ed25519 signature. The
  record says why a forged one yields nothing.
- A relay keeps routing by the first 64 characters of the address.

**Measured cost.** These are mldsa-native's ML-DSA-87 on one arm64 core,
and they size the work below.

| Step | Time |
| --- | --- |
| Make the key pair from its seed | 0.09 ms |
| Sign | 0.22 ms |
| Verify | 0.09 ms |

An Ed25519 signature takes 0.03 ms. The key pair is made once for each Host,
so a handshake pays one signature and one check. Making an identity, signing,
and verifying together reach 36 KB of stack in a debug build and 19 KB in a
release build. The identity holds 108 KB of working memory, so none of the
three allocates.

**The work left is one seam and two sweeps.** A seam changes how the code is
shaped and stays with the planner. A sweep applies one settled rule to many
places and can be handed down once its seam has landed, because its
instructions cite code the seam creates.

## Batch I: the channel and the evidence rules

Tier: the planner. This is the change on the wire, and the record's section
on what a session proves is its specification. The pieces it switches to are
in two layers: the name types in `src/crypto/mod.zig`, and under
`src/sealed/` the proof in `identity.zig` and the two-step message write in
`noise.zig`.

1. Switch `SealedChannel` to the second proof form and the 128-character
   name, and delete the first form.
2. Add `Metadata.durableName` and move every key designator parse to it.
   The survey is `git grep -n -E 'PeerKey\.fromDesignator\(' -- src`, 34
   lines, and `git grep -n -E 'scheme (==|!=) \.key' -- src`, 9 lines.
3. Carry a `DurableName` through every demand, and key the durable-peer
   index by evidence. The survey is `git grep -n -E
   'demandedPartnerKey|demandPartnerDurableKey|bindVerifiedChannelKey|verifiedChannelKey|demanded_partner_key|demanded_key|authenticatedSessionForKey|durablePeerKeyFor|peer_by_durable'
   -- src`, 99 lines.
4. Write one test for each rule in the record's list, each with an opponent
   that holds only the Ed25519 key. Add each to the threat model's table of
   what proves each rule.
5. The Host owns one `SealedIdentity` and every sealed channel borrows it
   for its handshake. A channel signs with `makeHybridProof` and checks with
   `verifyHybridProof(&identity.scratch, ...)`. A Host runs one handshake
   step at a time, so no lock guards the scratch. No thread needs a larger
   stack and no WebAssembly build sets one.
6. Three binding tests feed an all-zero second handshake message of 1,728
   bytes and expect a refusal. Set each to the new `sealed.msg2_wire_bytes`.
   The survey is `git grep -n -E '\b1728\b' -- bindings`, 3 lines.
7. `engine.Peer` gains one pointer to the name the sealed channel proved,
   which is also the name a sealed dial demanded. Make it a field of `Peer`
   beside `durable_pin`. Inside `DurablePin` it pads the pin from 66 bytes
   to 80 and costs 16.
8. The pointer is 8 bytes. The change that holds `Peer.node_services` in two
   words frees 8 and lowers `peer_session_struct_budget_bytes` to 1,224, and
   it lands on `dev` before this batch. Raise the ceiling back to 1,232 here
   and name the pointer in ADR-0082. Any growth past 1,232 stops the batch
   and asks the maintainer.

Checks: `zig build check`, `zig build runtime-check`, `zig build
bindings-noise-relay-listen`, `zig build web-peer-test`.

## Batches J and L: the sweeps

Tier: mid. Each needs I, and the planner writes its steps when I lands.

- **J, the C interface and the four bindings.** A function that gives a
  Host's 128-character designator from its seed, and every place a binding
  checks a sealed designator's length.
- **L, Rooms.** The relay door's designator check, stored and shared room
  links, the deployment guide's upgrade rule, and the browser proofs.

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
- No paid outside review. Stage 2's design was reviewed by an AI model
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
