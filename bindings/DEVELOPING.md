---
type: static
description: How the language bindings use the Host and driver archives.
sources:
  - resource: /bindings/
  - resource: /src/c_abi/
  - resource: /tools/c-abi/
---

# Developing a binding

Application authors should start with the [binding overview](README.md).

Aim for both dialing and listening over multiple transports in every
binding. A caller should be able to change transports without rewriting
a call or an actor. Test both directions against an outside peer. Track
missing roles and transports in the language guide and
[milestones](../docs/milestones.md). Add the guide to the
[binding overview](README.md) and the [site](../site/content/bindings/index.smd),
and put runnable examples in the [example matrix](../site/examples/README.md).

Keep protocol decisions in Zig. Generate shared interpretations of ABI
results when the runtime needs them locally. Keep scheduling, cancellation,
value conversion and handle lifetimes in the binding.

The Host and driver are separate, symbol-disjoint archives. Every binding that
loads the C libraries loads `libglowcap_host` for the `glowcap_host_*` family
and `libglowcap_driver` for the `glowcap_driver_*` family. The driver adopts a
quiescent Host and neither re-exports nor duplicates Host state. Transport
archives contribute packages through `glowcap_driver_add_provider`: the TCP
archive's one package owns `noise-tcp`, `clear-tcp`, and testing `tcp`, and the
iroh package owns both dial and listener execution. A binding loads and
registers a package and mirrors none of its profiles, implementation tables,
socket choreography, or callback lifetime.

Python, Rust, TypeScript, and Racket use that driver path for TCP and
iroh. The binding parks on the driver's one readiness descriptor, steps, and
drains one event queue. The byte-fed Host is the path for wasm and for channels
an embedder supplies, including the clear-relay bridge. TypeScript has one
runtime constraint: parking is an off-thread `poll(2)`, so Bun and the wasm
adapter keep the byte-fed path. Racket parks through
`unsafe-file-descriptor->semaphore`, and its reentrant Host lock serializes
verbs against the park thread.

Swift imports the headers through a Clang module and links static
archives plus a shared library when iroh is enabled. Each driver has a Swift
actor with a serial executor. Each client operation finishes its C calls
and detaches the driver before the actor can take another job.
A server keeps its behavior and reply buffer alive through driver release.

The [Swift test](swift/README.md#build-and-test)
checks dialing and listening against Zig on all three TCP profiles. Swift peers
also exercise direct iroh and use the Zig test daemon for onion.

## The host loop

After a top-level `glowcap_host_*` call succeeds, drain the work it created.
On the byte-fed path, Rust, Python, and Racket use `glowcap_host_pump_drain`
with synchronous park-only hooks. TypeScript uses the
`glowcap_host_next_action` pull queue because browser Wasm has no general
C callbacks. On a loop-owned host, `glowcap_host_pump_drain` never runs:
`glowcap_driver_step` executes transport-shaped actions itself and forwards
the application-visible ones as loop events, so the binding's drain there is
one step plus the event queue. The byte-fed drain can request:

- `DIAL`: open a connection and report success or failure with its ticket.
- `FLUSH`: take outbound frames and write them.
- `NEED_GIFT_ID`: provide 32 random bytes, or report that entropy failed.
- `SETTLE` or `FAIL`: resolve the language promise named by the ticket.
- `CLOSE`: write any queued last frame, close the session's transport, and
  release the session.
- `RESUME` ends the batch. Run the actions already taken, then yield to
  the scheduler before draining again. A writer may need that turn to
  retry its final `FLUSH` before a pressure close.
- `CANCEL_DIAL`: interrupt and join the dial named by the ticket, then report
  that it was cancelled.

A pump hook returning non-OK is a transactional refusal: it must have committed
no external effect, and the same action remains first for the next drain call.
Once a hook copies, parks, or otherwise takes responsibility for an action, it
returns OK even when the asynchronous work it scheduled may later fail.

Ignoring an action can strand a call or handoff, so every action has a
terminal path. The shared Zig helper `embedder_pump`, the generated action
inventory, and the C pull queue keep this loop the same across runtimes.

The same commit rule covers work created by a language finalizer or a detached
progress task:

- Capability-GC finalizers only park opaque Host ref IDs. They never call the C
  ABI.
- The pumping thread calls `glowcap_host_ref_release`. It keeps a token only
  for the two refusals the header comment on that call says to retry. Any
  other refusal can never succeed: record it once as `host.release` and drop
  the token. One refused token never holds back the ones behind it.
  Apply the generated retry rule to the raw release result. Converting it
  to an error code first would allow a consumed token to be retried.
- A drain that fails is the Host's failure and no session's. Record it once on
  the Host's failure list and retry as the comment on `glowcap_host_next_action`
  says, one try per `GLOWCAP_HOST_MEMORY_RETRY_MS`. Every path that drains
  uses that one retry.
- An action that fails inside a drain goes on the same list, and the drain
  goes on to the next action.
- Bindings define no release semantics of their own. The C ABI guarantees
  that a refused release committed nothing, and the core defines what a
  release means and which refusals clear with time.

Inbound byte streams go through `glowcap_host_session_feed_bytes`, which owns
framing, split input, and the declared-body limit, so a binding adds no scanner
or tail buffer. `GLOWCAP_ERR_WOULD_BLOCK` from a feed or from
`glowcap_host_session_resume_feed` is outbound backpressure, not a protocol
refusal: drain actions, wait until the session's writer has written the frames
queued so far, then make the call again, with the same bytes for a feed.
`GLOWCAP_ERR_INTERNAL` with no last abort is a lack of memory that consumed
nothing: make the same call again on the Host's one retry, and read nothing
new meanwhile. Any other refusal ends the session, and its cause is what the
transport report answers, never the refusal's code.
On output, prefix each bare `take_outbound` frame with its decimal byte length
and `:`. Write the prefix and frame separately.

A take runs no behavior. Any call that sends, opens, settles, feeds, drains,
releases, or closes may run queued behaviors before it returns. Record the
Host on each registered behavior, so a behavior knows its Host whichever call
runs it. A context installed around chosen calls misses the others.

A taken frame can make room for calls the session held, and the Host then
queues another `FLUSH`. The drain that pops it runs those
calls first. After a take returns a frame, start an action drain before waiting
on that frame's write, or the calls wait on a slow partner.

Held input that cannot resume for lack of memory fails no call. On a Host at
its memory limit it waits for room, and a later drain runs it. Otherwise it
ends its session: the drain succeeds, the session's `CLOSE` follows, and
`glowcap_host_session_last_abort` names the cause. Other sessions on the Host
keep running.

Reading and writing are separate tasks. `FLUSH` and `CLOSE` wake the session's
one writer, which takes and writes the frames, and the action drain never waits
on that write. A reader that waits on its own write stops reading whenever the
transport's buffer is full, and two peers doing that over one bounded channel
each wait for the other to read. The feed refusal above already bounds each
session's outbound queue, so the reader needs no second bound.

A session that has ended refuses a feed and records nothing, so a binding
asks nothing before it feeds. After a refused feed it stops reading, writes
what the Host queued, and reports `GLOWCAP_TRANSPORT_ABANDONED`. The answer
names the session's failure, and a clean answer means the bytes arrived after
the end and are dropped. A failure of the binding's own on that path, such as
a write that fails, is kept as a consequence of the one the Host names.

A clean end of the partner's stream ends only the partner's direction. Drain
actions and let the session's writer finish what the Host queued, and repeat
while a drain produces more output. Report a write that fails after the read
side ended, as you would one before it. An answer a behavior has not produced
yet is not queued output, so do not wait for it. The partner left without it,
the close stays clean, and releasing the session breaks the call.

Then call `glowcap_host_session_transport_closed` before releasing the session,
so the core retires the connection and settles pending calls. Say how the
transport ended and pass `frames_unwritten`, the count of frames the writer
took and has not finished writing:

- `GLOWCAP_TRANSPORT_ENDED`: the partner ended its stream.
- `GLOWCAP_TRANSPORT_READ_FAILED` or `GLOWCAP_TRANSPORT_WRITE_FAILED`: a read
  or a write failed. A missed write deadline is a failed write.
- `GLOWCAP_TRANSPORT_ABANDONED`: this side let go of a transport that had not
  failed.

Report what happened and keep no record of your own of how the session was
asked to close. The Host alone decides what the end cost, and its outcome says
which error the session ended with: none, the transport error you hold, that
error with a discard as its consequence, or the session's own failure with
your error as its consequence. The header comment on the call holds the rule.
Finish the whole teardown, then fail the serve loop with that error.

## Shared module structure

Each runtime binding separates the synchronous C callback path from work that may
await:

- the **pump module** owns the handshake, feed, flush, serve loop, and
  `last_abort`
- the **action module** decodes host actions and parks any I/O until after the
  C call returns
- `promise` owns remote promises, projections, fetch, enlivenment, `promiseFor`,
  and the far-send helpers such as `sendFar`
- `gc` parks finalizer releases for the pumping thread
- `dial` handles ordinary and handoff redemption dials
- `listen` owns servers and accepted sessions
- the **trampoline** module runs hosted behaviors, follows local forwards, and
  provides caretaker/attenuate and spawn/publish
- Rust's `session_shared` holds state shared by its session handles

File names follow each language, and the division is the same in all four.
`zig build source-check` rejects a missing module, a direct action-pop loop, or
a binding that bypasses the generated action decoder.

### TypeScript package surface

Each `@glowcap/*` directory under `bindings/ts/` is a publishable package
whose root holds only source a consumer imports. Tests, harnesses, smokes,
benches, and probes live under the package's `test/` (or the workspace-level
`test/`), which every package `deno.json` names in `publish.exclude`.
`zig build source-check` refuses a test-shaped file outside `test/` and a
publish block that does not exclude `test/**`.

Host action tags and layouts are generated from one Zig table. Callback bodies
are handwritten because they cross into language-specific I/O.

## Callback rules

Hosted behaviors run on the pumping thread inside the current host call. They
may queue sends, tells, vow operations, garbage-collection releases, and
exporter locations. They may not recursively drive the host by feeding bytes,
taking outbound frames, opening sessions, publishing, fetching, or releasing
the current session.

- A behavior that closes its own session parks the release until the callback
  returns.
- A reachable Host stays on its owning thread. Once a language finalizer has
  exclusive terminal ownership, `glowcap_host_release` may run on that
  finalizer thread, because it cannot race a Host call or leave a live verb to
  migrate.
- Terminal Host and driver release differ from capability-GC release. Only a
  pre-consumption refusal keeps the C handle live for retry. Every
  teardown outcome consumes it and leaves any failure at the terminal close or
  diagnostic owner.

Every vow-producing function returns its vow ID. Insert that ID into the
binding's promise table immediately. Its result later arrives as a `SETTLE` or
`FAIL` action, so there is no separate listener registration.

## Structs and generated functions

TypeScript's ABI constants, layouts, and function tables are generated. Rust,
Python, and Racket generate their function bindings but keep some struct
declarations by hand. Every one of those declarations is checked against the
whole shape of the C struct it mirrors: its size, and each field's name, offset,
and width, reflected off the real Zig types by
`zig build gen-binding-ffi-layouts`. Rust checks at compile time, and Python
and Racket at import. A mirror that declares no such check fails
`zig build source-check`.

For `GlowcapDriverFailure`, validate the results, counts and name lengths
with the generated rule before reading either borrowed name. A pending
listener stop returns `WOULD_BLOCK` with an empty record. For driver
release, retain the raw result for ownership even if decoding fails.

Swift imports the C layouts directly. The same `gen-binding-constants`
step generates Swift's carrier phases, failure checks and archive fingerprints. For a carrier
failure, validate the detail flags before converting the alert to a byte.
An explicitly present zero differs from an absent field.

A C layout change must update every hand-written mirror in the same change.

## iroh

iroh is a separate optional library, `libglowcap_net_transport_iroh`. On the
loop tier a binding loads `libglowcap_driver`, registers the archive-owned
provider package, and parks on the loop's one aggregate readiness descriptor.
The archive drains the provider. On the byte-fed path that serves iroh listen
and the named loop exceptions, the library exposes a readiness file descriptor
and non-blocking accept, connect, read, and write calls. Each runtime waits on
that descriptor in its own way, with no polling thread:

| Binding | Wait mechanism (byte-fed iroh path) |
| --- | --- |
| TypeScript | a `node:net` socket around a duplicated descriptor |
| Python | `asyncio.add_reader` |
| Rust | Tokio `AsyncFd` |
| Racket | `unsafe-file-descriptor->semaphore` |

A hint-less handoff uses the host's configured iroh
reachability policy. Direct-address hints use a direct dial. Keep the exporter
session pumping after a redemption because withdrawal and settlement continue
on that connection.

WebRTC's optional companion follows the same descriptor rules after a peer is
created: one endpoint fd reports stable peer-id open, candidate, readable,
writable, and closed events, and try-I/O never parks the runtime. Unlike iroh,
peer creation and signaling submissions are synchronous control operations, and
a bare locator has no authority to perform them. Every server binding dials
through `webrtc.provider(signaling)`, which hands the library the signaling
callbacks and lets the driver run the exchange. Rust, Python, and Racket also
expose the raw family. The Deno entry loads the library for that dial only, and
the browser package uses `RTCPeerConnection` directly and never loads it.

## Checks

The `bindings` checks run with the devcontainer toolchains. Swift runs
separately on macOS with Swift 6.4.4 or newer.

```sh
zig build bindings
zig build bindings-goblins-interop
zig build bindings-goblins-handoff
zig build bindings-goblins-gift
zig build bindings-iroh-loop
```

Each binding also has its own steps:

| Binding | Against a glowcap peer | Against a Goblins peer | Also |
| --- | --- | --- | --- |
| Swift | `zig build swift-test -p zig-out/swift` | Goblins interop unverified | `zig build swift-archives -p zig-out/swift` builds the static libraries. |
| Rust | `zig build rust-test` | `zig build rust-goblins-interop` | `cargo build --no-default-features`, `--features tcp`, `--features async`, `zig build rust-webrtc-driver-provider`, `zig build loam-rust-test`, `zig build rooms-rust-browser-host-test` |
| Python | `zig build python-test` | `zig build python-goblins-interop` | `uv run --project bindings/python --locked` installs the reference relay's WebSocket server from the lock |
| Racket | `zig build racket-test` | `zig build racket-goblins-interop` | `test/fake-tor.rkt` answers the suite's Tor requests as a child process |
| TypeScript | `zig build deno-test`, `zig build bun-test` | | `zig build web-peer-test`, `wasm-host-test`, `deno-relay-test`, `relay-scaling`, `webrtc-browser-to-browser`, `deno-webrtc-driver-provider` |

Each suite step runs the binding's test program (`test/main` for Deno, Python, and Racket,
`cargo test` for Rust) against the installed archives.

When changing how Rust lends memory to C, run `zig build rust-miri`.
The tests read arguments after their owner moves and access a callback
after its registration tables are gone. CI runs these tests under both
of Miri’s borrowing models, Stacked Borrows and Tree Borrows.
Run `zig build rust-test` to exercise the binding against the C library.

The devcontainer includes the pinned nightly alongside stable Rust. For
a host checkout, install the same version from the repository root.

```sh
toolchain=$(source .devcontainer/pins.sh && echo "$MIRI_TOOLCHAIN")
rustup toolchain install "$toolchain" --profile minimal --component miri,rust-src
zig build rust-miri
```

Add a Rust-only test for each new pointer lifetime and list its full name
in [the Miri check](../tools/check/rust-miri.sh). A missing name fails the check.

[`examples/c/host_embedder_pump.c`](../examples/c/host_embedder_pump.c) is the
small compiled reference for feed, drain, refusal, and EOF.
