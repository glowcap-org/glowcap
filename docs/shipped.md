---
type: living
description: Everything glowcap implements and checks in this repository.
sources:
  - resource: /src/
  - resource: /cli/
  - resource: /bindings/
  - resource: /apps/
---

# What ships

glowcap's software version is **0.1.10 alpha**. CapTP `1.0` names the wire
protocol it speaks, independently of the project's release status.

glowcap speaks signed CapTP 1.0 over Syrup to outside implementations, and
most of its regular checks against
[Spritely Goblins](https://spritely.institute/goblins/) use the cleartext
`tcp` testing adapter.

glowcap speaks two wire profiles. `1.0` is pinned to what Goblins ships, and
is the profile those regular checks exercise. `next` tracks current OCapN
direction: it uses the merged five-operand delivery, deliver-only, and integer
listen modes, refuses the removed projection operations, and keeps the
Goblins-compatible hello and crypto representations. The
[conformance manifest](ocapn-conformance.md) says which draft sections each
profile has adopted, deferred, or left pending, and the recurring next
conformance lane checks `next` beside the unchanged `1.0` suite
([ADR-0065](decisions/adr/ADR-0065-next-profile-operations.md)).

Read [known limitations](boundaries.md) before deploying.
[Capabilities](capabilities.md) introduces the model.

## Application APIs

| Surface      | What it provides |
| ------------ | ---------------- |
| Zig          | `driver.Session` connects or listens, fetches and publishes capabilities, calls them, and redeems three-party introductions. `driver.HostRuntime` owns the sessions behind that API. |
| I/O-free Zig | `engine.Peer` exposes the protocol engine without sockets or scheduling. Callers feed frames, step the engine, drain output, and handle events. |
| C            | Opaque handles, fixed-width result codes, explicit release, and separate archives for the core, Host, driver loop, and transports. See [the C ABI](#the-c-abi) below. |
| Swift        | The [Swift binding](../bindings/swift/README.md) uses Swift concurrency to call and host named objects over Noise TCP, two opt-in cleartext TCP profiles, iroh and onion. |
| Runtime bindings | Rust, TypeScript, Python, and Racket expose the same session and actor model through the C ABI. They can dial, listen, host objects, run actors on a Host without a session, call far objects, and pass capabilities. |
| Browser      | The browser bundle ships JavaScript, Wasm, and a runnable WebRTC example. `@glowcap/web` runs a full peer in WebAssembly. A browser can host objects, answer calls, redeem handoffs, take sealed `noise-relay` cold dials, and dial or answer a keyed session over WebRTC. |

Start with the [Zig examples](../examples/README.md), [C guide](consuming-from-c.md), or [binding contract](../bindings/README.md).
The Zig package includes optional iroh, WebRTC, relay TLS, LMDB, and SQLite modules.

### The C ABI

- **Interrupted downloads.** The [binding cache](../bindings/PACKAGING.md#recovering-an-interrupted-download)
  admits one installer at a time per version and target. Python and Deno exercise recovery after a writer dies.
- **Closing.** A close takes a policy for pending work (`GlowcapCloseOptions`).
- **Frames.** Managed frames carry their ownership inline, with no descriptor allocation and no byte copy.
- **Version checks.** Every archive exposes a fingerprint of its functions, constants, and layouts. Binding loaders
  compare it before use, so a stale companion library is refused.
- **Diagnostics.** Each status call starts a fresh structured diagnostic, so a refusal never inherits an earlier
  call's cause.
- **Failure causes.** Broken results carry their cause separately from their text through Zig, C, and all four
  runtime bindings. Identity and routing predicates use that cause, so a partner's chosen words cannot forge a local diagnosis.
  Failed dials retain their local route cause through promise settlement. Rooms
  uses it to identify an unreachable member, an unverified peer, or a missing
  browser server when every available route requires one.

### How the bindings run

Swift links four static archives by default. The Onion trait adds a static archive and Iroh adds a shared library. In `swift-test`, Swift and Zig take turns hosting a counter on each TCP profile. Swift peers also exercise direct iroh and onion via the loopback Tor fixture.
The runtime bindings below are Rust, TypeScript, Python and Racket. They also support handoff and live Goblins sessions.

The bindings combine `libglowcap_host` and `libglowcap_driver`. The driver adopts a Host and exposes dialing,
listening, and events through one transport-independent ABI.

- The TCP provider package handles `noise-tcp`, `clear-tcp`, and the testing `tcp`.
- The iroh provider dials and listens. Zig uses `iroh.MultiplexedAdapter` with `driver.connect` and
  `driver.listen`.
- The onion archive supplies the standard Tor transport. Zig and the Rust, TypeScript, Python, and Racket bindings host onion like any other
  provider, and only the onion package reads the Tor service key it stores.
- An idle Host created in a Context can move into the driver and keep its identity and capabilities.
  A refused move leaves it untouched.
- Closing a listener keeps the sessions it already handed out.
- Wasm and caller-supplied byte channels use the byte-fed Host instead of the driver.

## Protocol

- **Sessions.** glowcap negotiates a signed CapTP session and owns its imports, exports, answers, and releases. It
  validates every message before applying it and sends a typed abort when an error closes the session.
- **Calls and promises.** Applications fetch a bootstrap capability, call it, send without waiting, and pipeline
  calls through an unresolved answer. The `1.0` profile also supports field, index, and tag projections over
  that answer. Calls and listeners wait through chains of
  local promises until their requested result is available ([ADR-0003](decisions/adr/ADR-0003-promise-pipelining-and-listeners.md)),
  and a listener the engine fires or discards gives its listener object back to the partner in one `op:gc-exports`.
  Host preserves queued and late calls when an answer settles to an object on another session
  ([custom Node requirements](boundaries.md#protocol-and-interop)). A Host call or forward to a promise that
  has not settled waits on it, and follows it when it settles to another pending promise
  ([ADR-0068](decisions/adr/ADR-0068-promise-arguments.md)).
- **Untag.** glowcap accepts OCapN 1.0 `op:untag` from any peer and sends it only to a partner that advertises the
  `untag` feature.
- **Promise arguments.** A promise passes as an argument in both directions, pending or settled. A partner's
  `desc:answer` lifts to a capability promise, and an application's vow passes as a capability on any session,
  a local send's vow included,
  from the C ABI and every runtime binding ([ADR-0068](decisions/adr/ADR-0068-promise-arguments.md)). A resolution
  this side sends holds the partner objects it names until the partner releases the answer, so a late call
  reaches them ([ADR-0070](decisions/adr/ADR-0070-stored-resolutions-hold-imports.md)).
  [All four runtime bindings](../bindings/README.md) can retain a far answer as a capability
  that survives dropping or awaiting the original handle.
  Observing a retained broken promise preserves its reason after settlement.
  TypeScript async handlers can return capabilities through the owning-thread
  resolver API, including capabilities nested in data.
- **Rust shutdown.** `finish_thread_releases()` checks deferred FFI releases across the current thread.
  It returns `WouldBlock` while recovery still needs the thread ([Rust guide](../bindings/rust/README.md)).
- **Persistent references.** A sturdyref is a durable peer locator plus a swiss number. Enlivening one checks the
  whole peer locator before sending the swiss number and refuses a mismatched peer or an accepted plain-TCP assertion. Repeated
  enlivening on a session shares one import.
  Zig's blocking enlivenment joins an issued dial and returns a callable
  capability from its selected fetch peer. See the
  [blocking wait contract](boundaries.md#runtime-and-scale) for timeout and
  accept-dispatch behavior.
- **Multi-home peers.** An `id` locator names a peer's durable key and lists routes that must prove it. Redeem races
  two proved routes in order and keeps the first. An `id` locator requires `glowcap-next` with
  `multi_location`, and a Host-level `id` sturdyref also requires Host opt-in.
  `alt-locators` are weaker fallbacks tried one at a time.
  [Multi-home peers](https://glowcap.org/multihome/) explains the design, and
  [known limitations](boundaries.md#protocol-and-interop) gives the rules.
- **Release ownership.** Fallible C releases report consumption separately
  from the failure code. Swift and the runtime bindings read generated accessors, so a
  failed teardown cannot invite a second release of a consumed handle.
- **Distributed garbage collection.** Zig and the Rust, TypeScript, Python, and Racket bindings release Goblins objects independently and
  observe Goblins reclaim them. Each runtime binding checks both explicit and automatic release before the session closes.
  Rust releases on drop by default, set on the Host. TypeScript, Python, and Racket
  select finalizers per Session for ordinary received values. Explicit retains and resolution results
  receive finalizer cleanup even when Session GC is off ([reference lifetime](../bindings/ts/runtime/README.md#reference-lifetime)).
- **Three-party handoff.** A capability from one peer can be passed on to another, recursively. Outbound gives wait
  as one bounded transaction and keep their place in the recipient's queue. The TypeScript, Python, Rust, and Racket
  matrix proves nested gives against live Goblins, with Goblins in the gifter and exporter roles too
  ([ADR-0039](decisions/adr/ADR-0039-session-owned-handoff.md)).
- **Promise settlement across peers.** A shared promise's settled value reaches every recipient once, with nested
  objects becoming gives. Zig and the runtime bindings can listen on a promise received from a peer
  ([ADR-0003](decisions/adr/ADR-0003-promise-pipelining-and-listeners.md)).
- **Identity.** A session reports the identity its handshake established. Every application capability is one
  opaque Host-scoped identity, including a target reached both directly and through a handoff. Each runtime binding
  compares them with its own equality ([ADR-0026](decisions/adr/ADR-0026-host-scoped-capability-identity.md),
  [ADR-0028](decisions/adr/ADR-0028-session-and-durable-peer-authentication.md)).
- **Publication.** Publishing a name changes discovery only. Issued capabilities keep their actor until released
  ([ADR-0014](decisions/adr/ADR-0014-actor-execution-and-lifetime.md)). Durable publication mints an unpredictable
  swiss number and returns the full sturdyref
  ([ADR-0007](decisions/adr/ADR-0007-sturdyrefs-and-publication.md)).
- **Locators.** Zig, C, and the runtime bindings parse and format `ocapn://` peer and sturdyref URIs. Host `fetchAt` takes a
  locator and a name, so the application never picks a CapTP version or codec.
- **Resource limits.** Frames, session tables, retained answer bytes, nesting depth, and Cap'n Proto traversal are
  bounded. One partner's backpressure holds back only its own work
  ([ADR-0017](decisions/adr/ADR-0017-outbound-pressure-and-fairness.md)). Every runtime binding sets these limits through
  one versioned options value.
- **A memory limit.** Set a [Host budget](limits.md) in bytes or as a share of machine memory from Zig, C or a runtime binding.
  It includes runtime buffers allocated through the Host and excludes kernel socket buffers.
  Near the limit the Host returns spare stream buffers and holds new calls while still reading earlier releases
  and answers. A per-session floor lets small calls through. After a final retry, the Host weighs memory held,
  stalled output and the work a close would interrupt. The TCP transport drains input after sending
  a pressure abort, within the existing close deadline.
- **Rooms memory.** Services accept a byte limit at startup
  with [`--memory-ceiling`](limits.md#the-memory-number). A local workspace
  owner can inspect, lower and restore the running session’s limit with
  `glowcap apps rooms session memory`.
- **Memory shortage in a drain.** When a stepped or blocking `HostRuntime` runs out of memory while draining work the
  core queued (a completion, a held release, a closing session), it keeps that work and retries after a short interval
  instead of failing the loop. The Host reports no runnable work until that retry runs, so a progress loop parks. A
  session open that fails or completes queues its consequences, and the step that decided it attempts to answer them
  before it parks. Work a memory shortage gated stays queued for the retry.
- **Busy-poll.** A Zig `HostRuntime` given a busy-poll window spins and reaps
  its transports before it parks, so a reply that lands inside the window
  costs no wake
  ([ADR-0060](decisions/adr/ADR-0060-completion-submission-and-parking.md)).
- **One wake per reply on io_uring.** When every transport on a
  `HostRuntime` has its own kernel queue, a reply wakes the idle thread once,
  and a call that only read its reply makes no system call as it returns
  ([ADR-0060](decisions/adr/ADR-0060-completion-submission-and-parking.md)).
- **Unreturned failures.** A failure with no caller left to receive it goes into a typed, bounded log on the
  `GlowcapContext`. The driver reports a refused arrival under its listener ID and a detached carrier failure under its Host ID ([ADR-0031](decisions/adr/ADR-0031-structured-diagnostics.md)).
- **Close.** Every owner closes under an explicit policy: cancel now, or finish admitted work within a grace period
  ([ADR-0030](decisions/adr/ADR-0030-failure-and-close-policy.md)). This works on the Zig Host, the C ABI, the
  driver loop, and the Rust, TypeScript, Python, and Racket bindings. Close reports the first failure, a bounded list of the rest, and their count.
  A second close waits on the first.
  TypeScript cancellation rejects pending original, repeated, and pipelined observations with typed close failures.

The value model covers the pinned OCapN scalar and aggregate forms, including big integers, Struct, and Error as
data, plus Goblins' Set and Keyword. An Error value stays distinct from a broken promise on every surface.
[Known limitations](boundaries.md#protocol-and-interop) lists the forms it leaves out.

Zig, C, and every runtime binding accept a typed array of 64-bit integers as a list,
with the same wire meaning as individual integer values. A received array
arrives as a list. Capability-free far sends borrow their values through
encoding ([ADR-0064](decisions/adr/ADR-0064-borrowed-outbound-encoding.md)).
Served replies carrying no capability stay borrowed until the engine copies
them for retention ([ADR-0063](decisions/adr/ADR-0063-frame-owned-argument-views.md)).

## Codecs

| Codec       | Use |
| ----------- | --- |
| Syrup       | The interoperable OCapN wire format. Its fixtures are cross-checked against upstream Syrup encoders. |
| Cap'n Proto | glowcap-to-glowcap, with checked golden frames. Goblins speaks Syrup. |

The OCapN 1.0 profile uses Syrup. Two glowcap peers can offer Cap'n Proto or `"glowcap-next"` in their hellos and
settle on it ([ADR-0001](decisions/adr/ADR-0001-codec-profiles-and-negotiation.md)). A peer that makes no offer gets
1.0 over Syrup, so Goblins traffic is unchanged. Every runtime binding offers `glowcap` and `interop` Host profiles. The
`rust-test`, `deno-test`, `python-test`, and `racket-test` checks run each runtime binding over a live
Cap'n Proto socket. Zig applications can register another codec.

## Transports

| Transport     | Use |
| ------------- | --- |
| `iroh`        | Encrypted QUIC with discovery, relays, and a node ID that also serves as the OCapN designator. |
| `webrtc`      | An encrypted DataChannel reached through signaling, carrying a keyed OCapN session. The signaling service vouches for the peer's key. Every runtime binding dials it with `webrtc.provider(signaling)` and listens with `webrtc.listen` (`listen-webrtc` in Racket). A browser dials with `connector` and listens with `listener` over its own peer connection. |
| `noise-tcp`   | TCP sealed with Noise_XK between the two peers, its keys agreed by X25519 and ML-KEM-1024 together ([ADR-0081](decisions/adr/ADR-0081-hybrid-sealed-key-agreement.md)). Completing the handshake proves the dialed name, an Ed25519 key and the fingerprint of an ML-DSA-87 key ([ADR-0041](decisions/adr/ADR-0041-sealed-byte-channels.md), [ADR-0082](decisions/adr/ADR-0082-hybrid-sealed-identity.md)). |
| `noise-relay` | A relay pipe sealed the same way. The relay only forwards ciphertext. Browsers and every runtime binding that loads the C library can listen and dial. |
| `onion`       | The standard OCapN Tor netlayer. Tor proves the service to the dialer but reveals no caller identity to the listener. |
| `clear-tcp`   | TCP with a key designator as the dial target. Cleartext and unauthenticated. |
| `clear-relay` | Cleartext WebSocket to a relay, for a peer with no listening address. Trusted network and relay only. |
| `tcp`         | Cleartext testing path, with a host:port designator. |
| `inproc`      | An in-process connection for tests and deterministic local scenarios. |

[Community review](community-review.md) lists which transports meet live Goblins.

A relay locator can carry its own `rendezvous-relay` route. The Rust WebRTC stack accepts ICE server records, including
TURN credentials. The relay forwards bytes without parsing CapTP or holding a capability.
The live Goblins TCP check runs through the Deno, Python, Rust, and Racket relays.

On Linux the TCP completion loop uses io_uring and falls back to epoll
([how the backend is chosen and reported](architecture.md#transports-and-connection-loops)).
The [benchmark page](../bench/README.md) records the largest session run.

[Known limitations](boundaries.md#transports-and-peer-identity) compares their security and reachability.

## Resource models

[Loam](loam.md) is glowcap's storage layer: immutable collections, checksummed records with typed edges, and
transactions over SQLite, LMDB, or an in-memory engine.

- **Transactions** update several records atomically. A change made from stale data is refused.
- **Sleepy actors** keep their state in a record, load when a message arrives, and reply only after their change
  commits. Saved fields can hold references to other actors, attachments, and remote objects
  ([references](loam/references.md)).
- **Storage work** runs on the application's executor. The [integration guide](loam.md#choosing-an-integration)
  distinguishes the Zig and C work loop from execution managed by the Rust binding.
- **Durable names** let peers fetch an actor after a restart. Only the fetched actor wakes
  ([publications](loam/publications.md)).
- **Collection** removes unreachable records in bounded batches while the program runs
  ([collection](loam/collection.md)). Applications can schedule it by [record growth](loam/c-and-rust.md#driving-storage-from-c).
- **A store that adds have filled** still reads, deletes, revokes, and collects, because every engine refuses a write that adds from
  about three quarters of the store's size ([when a store fills](loam/store.md#when-a-store-fills)).
- **SQLite** is the default disk engine. It runs the same storage tests and crash tests from Zig, grows its capacity,
  and compacts in place ([SQLite operations](loam/sqlite.md)). It opens from C and Rust through `libglowcap_loam_sqlite`.
- **LMDB** returns failed disk reads as errors, grows its size limit within a budget, and compacts offline.
  When a commit's result is unknown, the store refuses other work until recovery finds out ([LMDB operations](loam/lmdb.md)).
- **The in-memory engine** opens from C and Rust through `libglowcap_loam_volatile`, with no path and a lock around
  each engine call. Its transactions admit multiple readers or one exclusive writer, preserving borrowed rows
  ([in-memory operations](loam/volatile.md)).
- **Storage failure tests** kill processes around commit and, on Linux, inject write and sync errors into both disk
  engines before checking a fresh process. They also fail reads and cut data files short. They do not cover power loss ([stability](stability.md)).
- **C and Rust** (`libglowcap_loam`, `libglowcap_loam_sqlite`, `libglowcap_loam_lmdb`, `libglowcap_loam_volatile`, and Rust's `loam` feature) create, share, edit, and
  restore a resource ([guide](loam/c-and-rust.md)). The [browser profile](loam/browser.md) does the same on
  IndexedDB. Loam decides when to ask the browser for a fresh quota estimate.
- **`bench-loam`** measures LMDB workloads, including cold reads over a million
  resources, and the Tasks app on each disk engine. A smaller benchmark run is
  part of `check` ([method](../bench/loam/README.md)). `profile-loam` attributes each marked
  phase under callgrind ([profiles](../bench/README.md)).

### Managed access

Loam supplies separate use and control capabilities, scoped policy, durable issuance with exact recovery, and paged
management and observation. [Managed access coverage](loam/coverage.md) lists the tests for each API.

The [actor observer](loam/access-observation.md#following-a-snapshot) tracks freshness in Zig and the Host
bindings. Rooms follows workspaces locally and over CapTP.
Membership and directory discovery use verified snapshots and wake when paused access returns.

The Rooms page checks the same observation cursor around each update. It keeps stale display data
during reconnect and clears it when access is withdrawn. If a tab disappears before it can cancel,
the next viewer can reclaim its [registration](loam/access-observation.md) after the connection closes.
[Known limitations](boundaries.md#managed-access) lists what remains.

## Actors and hosting

`actors.Vat` is a Goblins-style actor layer above the protocol engine. It supports local actors, eventual sends that
return vows, hosted objects, forwarding, attenuation, and revocation. Optional snapshots cover local actor state only
and never rewind a network session ([snapshot tests](../test/actors/vat/snapshot_test.zig)).
Direct invocation, an empty-symbol method, and ordinary named methods remain distinct
through local queues, wire delivery, forwarding, traces, and every runtime binding
([invocation contract](../bindings/README.md#invocation-shape)).

A Host owns one Vat and gives each session its own queue budget
([ADR-0014](decisions/adr/ADR-0014-actor-execution-and-lifetime.md)). A failed turn rolls back before failure listeners
run, and its sends, including staged introductions, are never published
([ADR-0058](decisions/adr/ADR-0058-transactional-turn-sends.md)).

The runtime bindings share one actor model. A browser peer can answer over the connection a call arrived on,
so a peer with no listening socket can still reply and take part in a handoff.

## Tools and applications

### AI agents in Rooms

- [Run a bot](rooms/bot.md) with Claude Code, Codex or Pi, or let
  [an agent that is already running](rooms/external-agent.md) answer for
  it. The peer skill can wake an existing Codex thread through its local
  App Server. A bot can join a listed room on request. Its operator can allow it to accept
  private invitations automatically from one registered directory.
- [Follow the work](rooms/bot.md#what-a-reader-sees-while-the-bot-works)
  in the bot’s reply. For a Codex file edit, the transcript can show the
  summary the adapter shares and a diff of the changed lines.
  Open a command or a delegated task to see its details.
  The person who asked can answer questions, add instructions or stop the
  task. The operator handles approvals. [Design](decisions/adr/ADR-0077-agent-lines.md)
- [Schedule a reminder or a task](rooms/bot.md#reminders-and-scheduled-tasks).
  All three agents can post saved reminder text. Claude Code and Pi can
  also start a new task at a scheduled time.
- [Connect tools through MCP](rooms/bot-tools.md).
  A shared agent moving from a room to a direct message loses the member
  list tool. Calls from the previous request expire.
- [Run a bot as a login service](rooms/bot.md#keeping-it-running) on
  Linux or macOS. Docker operators can run `bots admin` to
  [manage bots by direct message](../apps/rooms/web/deploy/members.md#manage-bots-from-a-dm)
  from the deployment’s shared session. An optional planner can propose
  a change for the owner to approve in that conversation.
- [Restore Rooms settings](../apps/rooms/web/deploy/configure.md) from a host
  file. Choose which session manages each room, receives each directory link
  or operates a bot. Operators can review a repair in the browser or CLI, withdraw
  approval between changes and review what remains after a restart. The host can register a new
  target against the version it reviewed and delegate invitations for named
  bots in one room through a local socket.

  The host tracks bot projects it creates or adopts. Omit a managed bot to plan
  its removal, or use `--unmanage` to leave it in place when omitted.
  The host plan includes [permanent removals](../apps/rooms/web/deploy/configure.md#permanently-remove-a-bot).
  One confirmation covers the reviewed changes, including leaving rooms, revoking
  issued access and deleting private files and volumes. Retained projects and [whole backups](../apps/rooms/web/deploy/backup.md#delete-one-backup)
  each require their own confirmation.
  A separate host-only reset previews the data it will remove and rebuilds from the saved target.

  The [deployment controller](../apps/rooms/rust/README.md#where-the-infrastructure-fits)
  runs with Docker Compose. A room can name sessions and select bots by
  project or harness. The controller shows who would join before you apply.
  It checks that both the agent and its session still
  match the reviewed instances before stopping a bot.
  [OpenTofu can validate the target](../apps/rooms/web/deploy/configure.md#check-a-target-with-opentofu)
  before the host exists. The host can pin a plan or apply to the registered generation.

### Commands and examples

- `zig build` installs the `glowcap` command. It can listen, dial, call, fetch, run an interactive CapTP lab, serve
  an MCP interface, and join a Rooms session ([CLI guide](cli.md)).
- The rooms, tasks, and tools examples run one server with clients written in several bindings. Tasks clients
  [sequence changes within each membership](../apps/tasks/README.md#try-every-binding), and generated Rust and
  TypeScript callers are qualified against it ([coverage](../test/interface/authoring/README.md#tasks-qualification)).
  This is the first [interface generation slice](planning/interface-definitions.md), not a general interface compiler.
- The [Rooms application](../apps/rooms/) runs browser and terminal peers with durable sessions stored through Loam ([session guide](rooms/session.md)). Members join rooms, or watch open and moderated ones without a name,
  and exchange direct messages and files over WebRTC, the Noise-sealed relay, iroh, and TCP. A session process started with
  `--dial-transports=webrtc` and a WebRTC member reach each other directly, signaling through a room they share.
  Directories can list each other's rooms, IRC works in both directions, and
  operator capabilities can be revoked.

  Opening a direct conversation makes one directory call and counts once
  against the session's introduction allowance.
  [What Rooms ships](../apps/rooms/shipped.md) has the details.
- ocapnviz opens a read-only trace sturdyref as a browser peer and shows replay and live events
  ([ADR-0040](decisions/adr/ADR-0040-trace-observation-authority.md)).
  The website serves it at `/ocapnviz/`, where Live reaches a trace on the same computer as the browser.
- The accountability example adds signed identity and an audit log above ordinary capabilities without changing
  CapTP.

The [examples](../examples/README.md) and [apps](../apps/README.md) pages list the programs.

## What checks it

[Stability](stability.md) says which checks recur, and what each one does not prove.
[Community review](community-review.md) lists checks against other implementations.
