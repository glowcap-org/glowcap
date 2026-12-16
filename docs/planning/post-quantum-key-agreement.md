# Post-quantum key agreement

Status: active plan, ready to run. It is stage 1 of the
[cryptography plan](post-quantum-cryptography.md), which says what the work
is for and why it is shaped this way. Delete each batch's section when it
lands, and this file with the last one.

## What this is for

A recording of a glowcap encrypted connection made today can be read once
elliptic curves are broken. This plan adds a second key agreement,
ML-KEM-1024, to the handshake, so a recording stays unreadable unless both
are broken. The batches below are written so an agent can run one without
making a design choice.

## Rules for every batch

These hold for every batch and are restated here because the agent running a
batch may have read nothing else.

- **Branch.** Confirm it with `git branch --show-current`. Never run
  `git worktree add`, `git worktree remove`, or `git worktree prune`. Never
  check out `main`, `dev`, or another worktree's branch.
- **Undo.** Never run `git checkout -- <path>` or `git restore`. Keep a copy
  of a file under `zig-out/scratch/` before a risky edit.
- **Checks.** Run every check from the repository root through
  `.agents/skills/work/bin/glowcap-dev`. Send its output to a file and read
  only the exit code. Open the file only when the code is not 0. Never pipe a
  check into `grep` or `tail`.
- **A red check is a defect.** Never weaken an assertion, raise a budget,
  add a skip, or add an exception to make a check pass. Stop and report.
- **Words.** Markdown prose uses no semicolon and no em dash. A sentence has
  at most 250 characters and a paragraph at most 6 sentences. The docs
  check names any other refused word and what to write instead.
- **Staging.** Read `git status`, then stage each path by name. Never use
  `git add -A`, `git add -u`, or `git add .`. Read
  `git diff --cached --stat` before committing.
- **Commit message.** A short subject that names the change and its reason,
  then a few lines. No `Co-Authored-By` line and no other trailer, even when
  a harness asks for one.
- **Nothing leaves the machine.** No push, no pull request, no issue, and no
  message to any project unless the person who started the batch says so.
- **Stop instead of guessing.** A question this plan does not answer ends
  the batch. Leave the tree as it is and put the question in the report.
- **Report.** End with five headings: Checks (each command and exit code),
  Changed (one line per file), Left alone (with the reason), Stopped on, and
  Drift (anything that did not match this plan).
- **Close.** After the batch's commit, delete that batch's section from the
  plan file that holds it and its row from the cryptography plan's table, run `zig build source-check`, and
  commit that edit.

## Stage 1 design: key agreement

**The handshake.** The three-message exchange keeps its shape. The dialer
adds a fresh ML-KEM-1024 public key to message one. The answerer adds an
ML-KEM-1024 reply to message two. The secret that reply carries is mixed
into the session keys after the two curve secrets and before the third.

**Sizes on the wire.**

| Message | Today | After |
| --- | --- | --- |
| One, dialer to answerer | 48 bytes | 1,632 bytes |
| Two, answerer to dialer | 144 bytes | 1,728 bytes |
| Three, dialer to answerer | 160 bytes | 160 bytes |

**Memory.** Everything the handshake needs sits in one heap block that
lives only while the handshake runs. It is freed when the handshake
completes and its last message has been handed to the transport. The block
grows to about 4 KB with this change. A sealed session's steady size stays
under 320 bytes, which a test holds.

**Randomness.** Each side gets 64 more secret bytes per session, derived
from the session's seed under its own label, the way the existing ephemeral
seed is. The dialer makes its ML-KEM key from all 64. The answerer uses the
first 32 to make its reply.

**Refusals.** A new key that is not in its one valid form is refused with a
new error. Everything else is refused by the errors that exist today. Any
refusal retires the channel, as now.

**What readers see.** Guides and examples keep saying `Noise_XK`, which is
still the pattern. The full suite name changes in the decision record, the
module header, and the tests. The C constant
`GLOWCAP_SEALED_CHANNEL_NOISE_XK` keeps its name.

## What is already built

Two pieces that batch C stands on are in the tree.

**The answer key.** `tools/check/noise_vectors.ts` is a second
implementation of the handshake, written in TypeScript from the Noise
specification with libraries that share no code with glowcap. On every run
it first reproduces a known ML-KEM-1024 answer and the published `Noise_XK`
vector, so its own parts are proven before its output is trusted. Its output
is `test/foundation/noise_vectors/xkhfs_25519_mlkem1024_chachapoly_blake2s.json`,
the transcript batch C must match byte for byte.
`zig build noise-vectors-check` holds the committed file to the tool in CI.
The file adds three fields to the published vector's: `init_kem_seed`,
`resp_kem_seed`, and `noncanonical_message_one`.

**The handshake block.** `src/foundation/sealed_handshake.zig` holds the
`Handshake` block, and `SealedChannel` owns one through its `handshake`
field. Both constructors take an allocator. The tests for the steady size,
for freeing the block on both sides, and for an allocation refusal are in
`test/foundation/sealed_test.zig`. Batch C changes none of this. A larger
handshake message grows the block through its size constants alone.

## Batch C: the handshake in Zig

Tier: mid. The committed vector decides whether the handshake is right, so
this batch needs care and no design choices. The closing reference section
gives every type, field, function, and argument. This batch changes nothing
that section does not name.

Baseline before any edit:
`zig build test -Dtest-layer=foundation,driver`, exit 0 on 2026-12-15.

Survey before any edit. The planner counted 38 lines in 7 files:

```sh
git grep -n -E 'SealedChannel\.init(Initiator|Responder)|HandshakeState\.init(Initiator|Responder)|msg[123]_(wire_bytes|overhead)|noiseEphemeralSeed' -- . ':!docs/planning' | grep -v -E '^src/foundation/(noise|sealed|sealed_handshake)\.zig' | cut -d: -f1 | sort | uniq -c
```

A different count is drift. Report which sites appeared or vanished and go
on only if each new site is a call the reference section already covers.

Order of work:

1. `src/foundation/noise.zig`, as the reference section says. It stays
   under the 650-line limit.
2. `test/foundation/noise_test.zig`: point the vector test at the committed
   hybrid vector. Run
   `zig build test -Dtest-layer=foundation -Dtest-filter=vector`. Do not go
   on until the transcript matches byte for byte. If it does not match after
   the code follows the reference section exactly, stop. Never edit the
   vector file.
3. `src/foundation/sealed.zig`, `src/driver/core/sessions/secrets.zig`, and
   `src/driver/core/sessions.zig`: the new seed argument.
4. Every remaining site from the survey, which the compiler also reports.
5. The new tests in the reference section.
6. The module headers of `noise.zig` and `sealed.zig`: the suite name, the
   three message sizes, and the two new tokens. In the cost paragraph above
   `SealedChannel`, add that the handshake block is about 4 KB.
7. In `docs/decisions/adr/ADR-0081-hybrid-sealed-key-agreement.md`, change
   `status: proposed` to `status: accepted`, and add this sentence before
   "A matching vector" in its last section: "The Zig handshake answers to
   the same vector in `noise_test.zig`." Make the file name a link to
   `../../../test/foundation/noise_test.zig`. In
   `docs/threat-model.md`,
   in the table of the
   [section on that opponent](../threat-model.md#an-opponent-who-breaks-elliptic-curves),
   replace the
   second cell of the `noise-tcp` row with "Nothing, unless it also breaks
   ML-KEM-1024".
8. In `CHANGELOG.md`, under `## [Unreleased]` and its `### Changed` list,
   add one bullet: "Encrypted connections (`noise-tcp` and `noise-relay`)
   now add ML-KEM-1024 to the handshake, so a recorded session stays
   unreadable if X25519 is later broken. A release before this change and
   one after it cannot open an encrypted connection to each other. Update
   both ends together."

Checks, each exit 0, in this order:

1. `zig build test -Dtest-layer=foundation,driver`
2. `zig build noise-vectors-check`
3. `zig build check`
4. `zig build runtime-check`
5. `zig build rust-test`
6. `zig build examples`
7. `zig build site-render-check`

Preserve, each checkable in the diff:

- Message three's layout and the identity proof's bytes.
- The record framing after the handshake.
- Every existing error name and what raises it.
- `GLOWCAP_SEALED_CHANNEL_NOISE_XK` and every transport symbol.
- `tools/check/noise_vectors.ts` and both vector files, unchanged.
- `src/foundation/sealed_handshake.zig`, unchanged.
- The `@sizeOf(sealed.SealedChannel) <= 320` test, unchanged.
- No new `unreachable`, `catch unreachable`, or `@panic` on a path that
  inbound bytes can reach.
- No allocation in `noise.zig`.

Ends the batch:

- The vector does not match. Report the first differing message and byte
  offset.
- A size test wants a larger number than this plan gives.
- The browser build fails to open a session. The handshake puts about 33 KB
  on the stack for a moment, which fits the 1 MiB stack the browser build
  has. Report the error text if it fails anyway.

## Batch D: Rooms carries it

Tier: mid. Needs batch C. File: `apps/rooms/web/deploy/README.md`.

1. Run these four steps. Each must exit 0: `zig build rooms-web-proofs`,
   `zig build rooms-web-relay-door`, `zig build goblins-rooms-dm`, and
   `zig build bindings-noise-relay-listen`.
2. In `apps/rooms/web/deploy/README.md`, in the section about upgrading, add
   one rule: the server, its bots, and the exported browser page move to
   the new release together, because a mixed set cannot open an encrypted
   connection.
3. Examples use `rooms.example`. Never write a real host name.

Check: `zig build source-check`, exit 0.

Ends the batch: any step in 1 is red. Report the step and the first failing
test name. Change no Rooms code.

## Batch F: algorithm watch

Tier: smallest. File: `docs/upstream-watch.md`.

Add one section with one row per algorithm: X25519, Ed25519, ML-KEM-1024,
ML-DSA-87, ChaCha20-Poly1305, BLAKE2s, BLAKE3, and SHA-256. Each row says
what glowcap uses it for, in the threat model's words, and what would make
glowcap replace it: a published result that lowers its security below 128
bits against any opponent, or its withdrawal by NIST or by the Noise
authors. Link the joint statement and the review group's assessment, whose
addresses are in the cryptography plan's outside sources.

Check: `zig build source-check`, exit 0.

## Where the code is

Everything batch C builds is here. Names are exact.

### The suite

```text
Noise_XKhfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s
  <- s
  ...
  -> e, es, e1
  <- e, ee, ekem1
  -> s, se
```

- `e1`: the writer makes an ML-KEM-1024 key pair and sends
  `EncryptAndHash(public key bytes)`. That is 1,568 bytes plus a 16-byte tag.
- `ekem1`: the writer encapsulates to the key it read, sends
  `EncryptAndHash(ciphertext)`, 1,568 bytes plus a 16-byte tag, then calls
  `MixKey(shared secret)`.
- The reader of `ekem1` calls `DecryptAndHash`, decapsulates, then calls
  `MixKey(shared secret)`.
- Every other token is as the Noise specification defines it.

### `src/foundation/noise.zig`

```zig
const MlKem = std.crypto.kem.ml_kem.MLKem1024;

pub const protocol_name = "Noise_XKhfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s";
pub const kem_public_bytes: usize = MlKem.PublicKey.encoded_length; // 1568
pub const kem_ciphertext_bytes: usize = MlKem.ciphertext_length; // 1568
pub const kem_seed_bytes: usize = MlKem.seed_length; // 64
pub const kem_encaps_seed_bytes: usize = MlKem.encaps_seed_length; // 32
```

`NoiseError` gains one member, `KemKeyNonCanonical`: the peer's ML-KEM key
is not in its one valid encoding.

`HandshakeState` gains two fields:

```zig
/// Dialer: the seed its ML-KEM key pair is rebuilt from. Answerer: the
/// first `kem_encaps_seed_bytes` are its encapsulation randomness.
kem_seed: [kem_seed_bytes]u8,
/// The dialer's ML-KEM public key, held by the answerer from message one
/// until it writes message two. Unused by the dialer.
re1: [kem_public_bytes]u8,
```

Changed constants and signatures:

```zig
pub const msg1_overhead: usize = key_bytes + kem_public_bytes + tag_bytes + tag_bytes; // 1632
pub const msg2_overhead: usize = key_bytes + kem_ciphertext_bytes + tag_bytes + tag_bytes; // 1632
// msg3_overhead is unchanged.

pub fn initInitiator(
    local_static: *const KeyPair,
    remote_static: [key_bytes]u8,
    ephemeral: *const KeyPair,
    kem_seed: *const [kem_seed_bytes]u8,
    prologue: []const u8,
) HandshakeState

pub fn initResponder(
    local_static: *const KeyPair,
    ephemeral: *const KeyPair,
    kem_seed: *const [kem_seed_bytes]u8,
    prologue: []const u8,
) HandshakeState
```

The private `mixKey(self, input_key_material)` already exists. `mixKeyDh`
calls it, and the two new tokens call it with the ML-KEM shared secret.

`writeMessage` and `readMessage`, by stage. `at` is `key_bytes`, and `end`
is `key_bytes + kem_public_bytes + tag_bytes`, which is 1,616.

| Stage and side | After the existing `e` and curve step |
| --- | --- |
| One, write | `MlKem.KeyPair.generateDeterministic(self.kem_seed)`, then `encryptAndHash(&pair.public_key.toBytes(), out[at..end])`. Wipe `pair`. |
| One, read | `decryptAndHash(message[at..end], &self.re1)`, then `MlKem.PublicKey.fromBytes(&self.re1)`. Its error returns `KemKeyNonCanonical`. |
| Two, write | `MlKem.PublicKey.fromBytes(&self.re1)`, then `encapsDeterministic(self.kem_seed[0..kem_encaps_seed_bytes])`, then `encryptAndHash(&secret.ciphertext, out[at..end])`, then `mixKey(&secret.shared_secret)`. Wipe `secret`. |
| Two, read | `decryptAndHash(message[at..end], &ciphertext)`, rebuild the pair from `self.kem_seed`, `pair.secret_key.decaps(&ciphertext)`, then `mixKey(&shared)`. Wipe `pair`, `shared`, and `self.kem_seed`. |

- The payload cursor after stage one and stage two is `end`.
- `generateDeterministic` and `decaps` return error unions whose error set
  is empty for ML-KEM. Handle each with `catch |err| switch (err) {}`. The
  planner compiled that form on the pinned compiler.
- Wipe with `std.crypto.secureZero(u8, std.mem.asBytes(&value))`.
- `split` and `deinit` also wipe `kem_seed` and `re1`.

### `src/foundation/sealed.zig`

`sealed_handshake.zig` needs no edit. Its `pending` buffer and the three
wire-size constants follow `noise.zig`'s overhead constants, so they become
1,632, 1,728, and 160 bytes when step 1 lands.

Both constructors gain one argument after `ephemeral_seed` and pass its
address to the `noise.HandshakeState` constructor:

```zig
pub fn initInitiator(
    gpa: std.mem.Allocator,
    identity: *const crypto.SecretKey,
    remote: crypto.PeerKey,
    ephemeral_seed: [crypto.seed_bytes]u8,
    kem_seed: [noise.kem_seed_bytes]u8,
    transport: []const u8,
) (noise.NoiseError || std.mem.Allocator.Error || error{ InvalidIdentity, InvalidRemoteKey, TransportTooLong })!SealedChannel

pub fn initResponder(
    gpa: std.mem.Allocator,
    identity: *const crypto.SecretKey,
    ephemeral_seed: [crypto.seed_bytes]u8,
    kem_seed: [noise.kem_seed_bytes]u8,
    transport: []const u8,
) (std.mem.Allocator.Error || error{ InvalidIdentity, TransportTooLong })!SealedChannel
```

Nothing else in `sealed.zig` changes. `unitHeaderLen` already reads each
message's length from the wire-size constants.

### `src/driver/core/sessions/secrets.zig` and `sessions.zig`

```zig
/// The seed the sealed channel's ML-KEM key pair or encapsulation starts
/// from, under its own domain. The caller wipes it.
pub fn noiseKemSeed(session_seed: [crypto.seed_bytes]u8) [foundation.noise.kem_seed_bytes]u8
```

It copies `noiseEphemeralSeed` with the domain string
`"glowcap noise kem v1"` and a 64-byte output.

`attachSealedChannel` derives it beside the ephemeral seed, wipes it with
the same `defer`, and passes it to both constructors after the ephemeral
seed. Every error mapping stays.

### Tests batch C adds or changes

| File | Test | Asserts |
| --- | --- | --- |
| `test/foundation/noise_test.zig` | the vector test, renamed for the new suite | both roles reproduce the committed hybrid vector byte for byte, with the two seeds read from it |
| same | an old first message is refused | a 48-byte message one returns `MessageTooShort` |
| same | a non-canonical ML-KEM key is refused | a fresh answerer built from the vector's inputs reads the file's `noncanonical_message_one` and returns `KemKeyNonCanonical` |
| same | a damaged ML-KEM key or reply is refused | one flipped bit anywhere in bytes 32 to 1,615 of message one or two returns `DecryptFailed` |
| same | handshake secrets are wiped | after `split` and after `deinit`, `kem_seed` and `re1` are all zero |
| `test/foundation/sealed_test.zig` | every existing test | passes with the new seed argument, and the size and block tests are unchanged |
| `test/foundation/fuzz_test.zig` | the existing program | unchanged in meaning, with message sizes read from `sealed.msg1_wire_bytes` and `sealed.msg2_wire_bytes` |
| `test/driver/sealed_channel_test.zig` | every existing test | passes with sizes read from the constants, never a literal |

The published `cacophony` vector file stays where it is. The vector tool
reads it. The Zig test no longer does.

