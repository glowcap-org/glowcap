---
id: ADR-0081
status: accepted
date: 2026-12-15
tags: ["noise", "handshake", "transport", "post-quantum"]
decision: "The sealed transport symbols add ML-KEM-1024 to the Noise handshake as hybrid forward secrecy."
supersedes: []
superseded_by: []
amends: [ADR-0041]
amended_by: []
---

# ADR-0081 Hybrid sealed key agreement

## Context

The sealed channel of [ADR-0041](ADR-0041-sealed-byte-channels.md) agrees on
its keys with X25519 alone. Someone who records a handshake and its records
can read them once X25519 is broken, however much later that is. The
[threat model](../../threat-model.md#an-opponent-who-breaks-elliptic-curves)
describes that opponent. No outside CapTP peer speaks `noise-tcp` or
`noise-relay`, so glowcap owns the choice.

## Decision

The suite is `Noise_XKhfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s`. It is the XK
pattern with the hybrid forward secrecy tokens `e1` and `ekem1`:

```text
<- s
...
-> e, es, e1
<- e, ee, ekem1
-> s, se
```

The dialer sends a fresh ML-KEM-1024 public key in message one, encrypted
under the handshake key. The answerer encapsulates to it and sends the
ciphertext in message two the same way. Both sides mix the shared secret into
the chaining key after `ee` and before `se`, so the session keys depend on
X25519 and on ML-KEM-1024 together.

| Message | Bytes |
| --- | --- |
| One, dialer to answerer | 1,632 |
| Two, answerer to dialer | 1,728 |
| Three, dialer to answerer | 160 |

- There is one handshake and no fallback. The suite name is hashed into the
  transcript, so a peer speaking the X25519-only suite fails at message one.
- ML-KEM-1024 is the largest parameter set. Its cost falls once per
  connection, and nothing per record changes.
- Each side derives its ML-KEM randomness from the session seed under its own
  label, as it derives the X25519 ephemeral seed.
- A received ML-KEM public key that is not in its canonical encoding is
  refused with its own error and retires the channel.
- Message three, the identity proof, and the record framing keep the form
  ADR-0041 gives them. Peer identity stays Ed25519.

## Alternatives and consequences

- **ML-KEM alone.** The handshake would be simpler, and one flaw found in a
  young algorithm would expose every session. Paired, an opponent has to
  break both.
- **Both handshakes side by side.** A release before the change could still
  open a channel to one after it, and the X25519-only handshake would stay
  available for an opponent to steer a peer toward.
- **Wait for Noise and OCapN to settle.** glowcap would match them from the
  start. Neither has a schedule, and recordings made while waiting stay
  readable.
- **Key agreement and identity together.** One break for users, with
  recordings exposed until the larger identity design is reviewed and built.

The handshake grows by 3,168 bytes on the wire. A release with this suite and
one without it cannot open a sealed channel to each other. An opponent who
breaks Ed25519 can still pose as a peer in a live handshake, which this
record leaves to a later one. A break of ML-KEM-1024 or a settled Noise
hybrid standard with a different construction would justify revisiting it.

## Evidence

[`tools/check/noise_vectors.ts`](../../../tools/check/noise_vectors.ts) is an
independent implementation of the suite. It first reproduces a published XK
vector and an ML-KEM-1024 known answer, then holds the committed hybrid
transcript byte for byte under `zig build noise-vectors-check`. The Zig
handshake answers to the same vector in
[`noise_test.zig`](../../../test/foundation/noise_test.zig). A matching
vector shows that implementations agree. It is no security review of the
construction.
