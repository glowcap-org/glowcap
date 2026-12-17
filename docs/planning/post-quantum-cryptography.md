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
| Proving who answered, in those connections | Each side signs the live handshake with Ed25519 and ML-DSA-87. Posing as a peer takes breaking both. | glowcap. |
| A peer's address | On those connections, the elliptic-curve public key and then a fingerprint of the ML-DSA-87 key. Everywhere else, the elliptic-curve key alone. | glowcap. |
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

Both stages are built. Stage 1's two remaining batches and the rules every
batch follows are in the
[key agreement plan](post-quantum-key-agreement.md).
[ADR-0082](../decisions/adr/ADR-0082-hybrid-sealed-identity.md) is Stage 2's
design, and the threat model's section on an opponent who breaks elliptic
curves names the test behind each of its rules.

| Batch | What it does | Needs first | Smallest model that fits |
| --- | --- | --- | --- |
| D | Rooms carries it | nothing | mid |
| F | Algorithm watch | nothing | smallest |
| K | Close the plan | everything | smallest |

D and F can each run in their own worktree.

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
