---
type: static
description: How glowcap's layers fit together, from the protocol core up to the Host, the C ABI and the bindings.
sources:
  - resource: /src/
  - resource: /include/
  - resource: /bindings/
---

# Architecture

Start with `driver.Session` to connect, publish an object, or call one.
A session gives your application a view of one connection. Its
`driver.HostRuntime` manages network I/O for all the sessions on one
Host. The Host owns the actors and decides how to route each call.

| Name | Meaning |
| --- | --- |
| Host | One CapTP identity and every session it holds, with one Vat and one Node. Not an OS hostname. |
| Node | The Host's identity, routes, and handoff router, with no I/O (`engine.Node`). |
| Vat | Where the Host's actors live. It handles one message at a time, each to completion. |
| Port | One session's way into the Vat (`actors.Port`). Not a TCP port. |
| Peer | The CapTP state machine for one session (`engine.Peer`). In prose, "peer" means the other party. |
| Session | What the application holds: one conversation with one partner over one connection, registered with the Host (`driver_core.HostSession`, `GlowcapHostSession` in C). |

A process can run several independent Hosts. Sessions on one Host
share its actors, but each session has its own view of them.

```text
process
└── HostRuntime(s)
    └── Host
        ├── one Node: identity, routing, advertised locators
        ├── one Vat: actors, state, turns
        └── sessions
            └── Port: what that session sees of the Vat, and its way in
                └── Peer: that session's CapTP state
```

To embed glowcap in an existing event loop, use the Host directly.
Supply incoming bytes, then handle the actions the Host returns.
For a single protocol conversation without the actor layer, use
`engine.Peer`.

## The protocol core

The core is synchronous and has no I/O. A caller gives `engine.Peer` an inbound
frame, asks it to advance, and takes events and outbound frames back. The peer
opens no sockets, starts no tasks, and chooses no scheduler.

| Layer | Responsibility |
| --- | --- |
| `foundation` | Owned frames, borrowed frame views, limits, identifiers, and shared utilities. |
| `crypto` | Identity keys and signatures, the names peers are known by, and the peer and session identifiers derived from them. |
| `sealed` | The sealed byte channel both stream tiers compose (ADR-0041): the Noise handshake, the identity proof (ADR-0082), and the records after it. Only the Host imports it. |
| `model` | Values and messages that can cross an OCapN session. |
| `codec` | Syrup and Cap'n Proto decoding and encoding. A frame reaches a codec whole: the envelope or the transport delimits it (ADR-0012). |
| `session` | Imports, exports, answers, promises, handoff, and protocol validation. |
| `engine` | The caller-driven state machine around one session. |

Route lists have one owner (`model.route_bundle`). The identity rule sits on
top (`session.id_route`): every `id` route must prove the durable key the
locator names. `engine.Node` only schedules bundles those layers already
accepted. It does not treat `id` as a physical transport.

Session tables decide whether a reference is valid. A codec only encodes and
decodes that decision, so changing codecs cannot create a reference or change CapTP
behavior.

The module graph enforces that split. Protocol modules cannot import adapters,
and Syrup cannot import Cap'n Proto. Cap'n Proto imports Syrup for one thing:
a signed handoff travels as the Syrup bytes its signature covers. The architecture check
rejects `std.Io`, threads, and platform calls in the portable core
([ADR-0011](decisions/adr/ADR-0011-compiler-enforced-layers.md)).

## From a peer to an application

Use `engine.Peer` directly when the application already owns an event loop or
embeds glowcap behind another runtime.

| API | Use it when |
| --- | --- |
| `driver.Session` | You want one application-facing session with blocking calls, backed by a connection its `driver.HostRuntime` owns. Handoffs are redeemed before a call returns. A transport with no pollable descriptor joins as a multiplexed resident. |
| `driver.HostRuntime` | You want one identity across several sessions over the transports it serves. |
| `driver_core.Host` | Your runtime feeds bytes and drains actions without letting glowcap own I/O. The bindings that load the C library hand this Host to the driver. The browser package feeds it itself. |

Import Host through `driver.core`. The files under `host/` implement that API.

The actor layer sits between the protocol peer and these application APIs.
`actors.Vat` hosts local objects, turns incoming calls into actor turns, and
settles their results. It also provides attenuation, revocation, and optional
snapshots. A snapshot covers local actor state only. It never rewinds a network
session. Actor state can use `loam.collections.PersistentMap`, so changing one
entry does not copy the whole map
([ADR-0015](decisions/adr/ADR-0015-persistent-collections-and-time-travel.md)).

An eventual send is a call that runs later rather than inline. Local eventual
sends go into queues keyed by *ingress*, the session the work came from.
Before queuing, the Vat measures what the owned copy will cost and applies
turn and byte limits per ingress. It takes one turn at a time from each
runnable ingress in rotation, first-in-first-out within each one. The whole Vat
keeps at most one bounded spare queue chunk. The standard Host owns one Vat,
and each session Port supplies its ingress identity but owns no queue
([ADR-0014](decisions/adr/ADR-0014-actor-execution-and-lifetime.md)).

## Resource models

[Loam](loam.md) provides optional record storage, transactions, bounded
residency, and immutable collections through `glowcap.loam`. Opening a Host
creates no Store. An application or runtime connects them through an attachment,
as the [integration guide](loam.md#choosing-an-integration) describes.

### Loam's modules

- **`collections`** holds the immutable collections and has no storage
  dependency.
- **`records`** owns storage identities and checked Syrup envelopes.
- **`core`** builds transaction and lease state on top of `records`. The
  optional SQLite and LMDB engines and the volatile engine share its batch
  validator. It also owns incremental tracing, whose stored mark queue bounds
  memory use independently of the stored graph size
  ([`collection.zig`](../src/loam/core/collection.zig)).
- **`hosting`** attaches record-backed actors to the existing Vat and Host. It
  owns bounded pending calls and lazy restoration of local capabilities, and
  ordinary Host promises carry the replies that wait for commit.
- **`access`** supplies resource permissions and joins Store transactions
  ([Managed access](#managed-access)).

Loam's persistence core does not depend on managed access, the Host, or CapTP
session state, and ordinary objects need no resource state.
The [Rooms session guide](rooms/session.md) shows this layering in an application. The
[Loam API](loam/api.md) separates record schemas, storage encoding, reference
restoration, and wire codecs.

### Managed access

Managed access is Loam's layer for resources, grants, and the references that
use and control them. Its modules stack so each lower one works alone:

- **`loam_access_core`** evaluates resource graphs, scopes, and grants. It
  imports no protocol or runtime layer and creates no actor or Host.
- **`loam_access_records`** encodes owners, resources, grants, and change
  events in Syrup.
- **`loam_access_storage`** loads records in bounded steps and stages changes
  in the caller's Store transaction.
- **`loam_access_hosting`** serves managed references through the durable
  attachment.

The [managed access architecture](loam/access-architecture.md) owns the
contract. [Known limitations](boundaries.md#api-gaps) lists the gaps for
applications and foreign bindings.

## Transports and connection loops

The `net` layer turns a byte stream into complete frames. Each byte-stream
message is a bare negotiated-codec frame inside one outer Syrup byte string.
The outer length supplies the boundary and the inner codec must consume the
body exactly. A transport that already preserves message boundaries hands bare
frames to the whole-frame API instead. The transport implementations are iroh,
WebRTC, Noise-sealed TCP, Noise-sealed relay, onion, `clear-tcp`, `clear-relay`,
plain TCP, and in-process pipes
([ADR-0012](decisions/adr/ADR-0012-stream-framing-and-admission.md)).

Inbound frames have a size limit. A frame larger than the current read buffer
uses one bounded spill buffer, so no connection retains a maximum-sized buffer.
Read buffers are pooled across each completion resident. Outbound backpressure
stops reads when queued reply bytes cross their limit.

A `Session` keeps reading while a partner streams: each blocking wait is one
`HostRuntime` pump that services every wire. The runtime accepts two kinds of
provider. A stream provider gives each connection its own readiness descriptor
and nonblocking reads and writes, and runs on `net.external_completion`. A
multiplexed provider carries many connections over one endpoint. A completion
backend joins the runtime through `net.completion_resident`, lending each
received chunk from the backend's pool and keeping no buffer on an idle wire
([ADR-0018](decisions/adr/ADR-0018-one-host-io-runtime.md)).

iroh is the multiplexed case: `iroh.MultiplexedAdapter` drives every
connection from the endpoint's one readiness descriptor, and the C ABI uses the
same adapter state. A driver holding the endpoint's last reference shuts it
down during its close, so the release that follows does not wait
([ADR-0084](decisions/adr/ADR-0084-resident-shutdown.md)). A session a Server hands out keeps working after the
Server is destroyed. WebRTC has no socket to poll, so it joins a Host through a
completion backend once signaling is configured (`zig build webrtc-loop`, and
`zig build webrtc-redeem` for redeem). A bare locator without signaling set up
is refused. The Host resolves crossed connections, where both peers dial at once,
because the choice depends on peer identity, not transport mechanics.

The TCP completion backend binds loopback by default. A service that
accepts from other hosts constructs `net.Backend` with `initWithListenerIp4`,
then gives it to `TcpLoop.initWithBackend`. The backend reports the
kernel-bound IPv4 address and resolved port together, and the application
publishes a dialable locator when it binds a wildcard address.

On Linux, `net.Backend` tries io_uring first and falls back to epoll, with the
same bounded pool and completion ownership rules, when the kernel or host
policy cannot support it. After constructing a TCP, onion, relay, Noise,
or iroh loop, call `net.tcpBackendStatus(&loop)`. A non-null `fallback_reason`
explains why epoll was selected (on an iroh loop, for the wrapped Linux
platform layer). The library prints nothing, because the application owns its
logs ([ADR-0020](decisions/adr/ADR-0020-linux-completion-backends.md)).

For a runtime-owned stream stack, `HostRuntime.tcpBackendStatus()` returns the
same report. It returns null without an owned stack or off Linux. Residents
supplied by the caller keep their own reports.

[Known limitations](boundaries.md#transports-and-peer-identity) compares the
security and reachability of the transports.

## Resource knobs

Options bound frame size, shared read memory, queued output, and local work
per session. Defaults sit beside their options in the code.

| Option | What it limits |
| --- | --- |
| `driver.HostRuntime.Options.frame_cap` | The largest frame a session this runtime creates accepts. |
| `driver.HostRuntime.Options.wire_buffer_bytes` / `GlowcapDriverOptions.wire_buffer_bytes` | The minimum size of the one read buffer the runtime shares among connections that copy received bytes instead of lending them. |
| `driver.HostRuntime.Options.max_pending_opens` / `GlowcapDriverOptions.max_pending_opens` | How many transport connects and CapTP handshakes may run at once, counting dials, accepts, adoptions, and redeems. |
| `driver.HostRuntime.Options.max_pending_redeem_dials` | How many of those a partner's handoffs may hold as redeem dials, a quarter of the pool unless named. The C driver takes the default. |
| `driver.HostRuntime.Options.listener_setup` / `GlowcapDriverOptions.listener_setup_ms` | How long setting up one listener may take before it fails. |
| `driver_core.Host.Options.limits.max_frame_bytes` | The largest frame any peer of a byte-fed Host accepts. |
| `SessionLimits.max_retained_sent_answer_bytes` / `GlowcapSessionLimitOptions.max_retained_sent_answer_bytes` | Bytes of resolutions a session keeps for answers it already sent, once they no longer count as data in flight. |
| `SessionLimits.max_queued_call_bytes` | Owned bytes of pipelined calls a session holds queued against answers that have not settled, plus the field and tag names of projections waiting on them, summed across the session. Zig only. |
| `driver_core.Host.Options.max_sessions` / `GlowcapSessionLimitOptions.max_sessions` | How many live sessions one Host holds, dialed and accepted together. A mint at the cap is refused. `null` in Zig turns the cap off. |
| `driver_core.Host.Options.local_turn_budget` / `glowcap_host_new(... local_turn_budget ...)` | How many local actor turns one session may set off during one drive before the Host ends that session. `null` in Zig or `GLOWCAP_LOCAL_TURN_BUDGET_UNBOUNDED` in C turns the cap off. A bare `Served` is unbounded. |
| `driver_core.Host.Options.release_on_drop` / `glowcap_host_new(... release_on_drop ...)` | Whether a binding releases its hold on a far capability when the language reports that it went out of scope. The Host stores the setting and attaches no behavior to it ([ADR-0025](decisions/adr/ADR-0025-capability-release.md)). Rust turns it on. TypeScript, Python, and Racket turn it off, because their release runs from a finalizer, and keep the per-session opt-in. |
| Raw transport `max_frame_bytes` / `maxFrameBytes` / `max-frame` default | The largest frame a raw blocking transport handle accepts before a Host owns the session. |
| `net.completion.BackendOptions.read_buffer_bytes` | The size of each buffer in the loop's shared read pool. |
| `net.completion.Options.outbound_high_water_bytes` | Bytes waiting to be sent before the loop stops reading from that connection. |
| `net.relay.RelayOptions.send_staging_bytes` | One buffered WebSocket chunk waiting to send, header included. |

`initWithBackendOptions` tunes a backend the loop builds. `initWithBackend`
accepts only runtime policy, because the supplied backend already owns its
resource configuration. [Stability](stability.md) lists the checks for TLS and relay
carriers, and [benchmarks](../bench/README.md) hold connection
footprints.

`HostRuntime` retries a staged dial above the loop on `driver.DialPolicy`
([`dial_retry.zig`](../src/driver/dial_retry.zig)), which retries only
transient faults and sets the discovery budget. The protocol core has no
reconnect policy.

## What a capability names

A Host handle names an object across calls. A wire position names an
entry in one session. Keeping those names separate lets two peers both
use position 7 without either gaining access to the other's object.

If two callers need to release a handle independently, the second
calls `Host.retainCapability`. The Host checks ownership and liveness
before incrementing the count. It can do that without allocating or
contacting the peer.

Closing a session invalidates every remote handle that depended on it.
Local actors and other sessions keep working. Callers still release
their copies so the Host can reuse the slot when the count reaches
zero. An old handle can't reach the next object in that slot.

A handle says nothing about the age of a value already read. The
[observer](loam/access-observation.md#following-a-snapshot) tracks that
separately for both local and remote objects.

## Session tables

CapTP names imports, exports, and answers with integer positions. Positions chosen by
the partner (imports and inbound answers) use hash tables, so a sparse number
cannot force a giant array. Imports also have a count limit because the
partner chooses how many to create.
Positions chosen locally (exports and outbound answers) use dense
slabs indexed by position
([ADR-0038](decisions/adr/ADR-0038-local-position-tables.md)):
lookups index directly, released positions can be reused, and an explicit
export position needs memory for every slot up to it. Garbage collection
removes an answer row before its position can be reused. A row's stamp
identifies that use of the position, so a stale reader cannot reach a new row
at the same position.

Once the session sends the answer to an inbound call, it keeps that answer's
resolution, because later pipelined messages may still refer to it. These rows
are capped by count and by total owned bytes. Evicting one would change what
pipelining can reach, so overflow fails as `resource_exhausted`. Answer GC and
local promise retirement release exactly the bytes each row was charged
(ADR-0008).

Near references, promises, and answers share one internal slot type. The codec
works out the matching wire descriptor only when it renders a frame.

A far import's row holds two retain counts: the references the partner
granted by mentioning it, and how many of those the session itself will
release. With both on one row, pipelining, settlement, and handoff read the
same state, and an application's release can never spend a retain the session
still needs
([ADR-0027](decisions/adr/ADR-0027-wire-retains-and-export-admission.md)).

`model.max_value_depth` limits recursive values on every path. A partner's
frame past it is `NestingTooDeep` and ends the session. A local send, queued
admission, settle, C marshal, or Loam write refuses it with `ValueTooDeep`
before admission. A handler result past it that fails conversion before its
turn commits (the C marshal and Host capability lowering) retracts the turn's
provisional sends. A served turn that already committed keeps its effects and
breaks only its answer. Neither ends the session.

Session state also decides which messages are legal while negotiating, open,
or closed, and an invalid transition is refused before it can mutate a table.

## Frame ownership and copies

`Frame` owns its bytes. `FrameView` borrows bytes for one bounded call. Session
state may never retain memory borrowed from an inbound frame.

The codec follows the same rule. `decodeBody` returns a borrowed view.
`decodeOwned` creates an owned value when data must survive the frame. Syrup
frames are byte-aligned, while Cap'n Proto frames require eight-byte alignment.
`FrameShape` keeps that difference visible.

Production code moves frames by ownership:

- `Frame.initOwned` and `Frame.initExternal` adopt existing storage.
- `Frame.view` borrows without allocating.
- `Peer.feedOwned` and `Peer.step` move an owned frame into an event.
- `Peer.recvBorrowed` makes the one copy required to retain borrowed input.
- `Peer.sendBorrowed` lends a message for the call: a deliver leaves as its
  frame before it returns, and the kinds the queue keeps name their copy.
- `Peer.sendFreight` lends a deliver's values as views: the session
  certifies them, the encoder reads them, and nothing copies them.

A delivered call to a live export makes one owned-frame allocation, and the
allocation and footprint checks under `test/engine/` protect that budget.
Production `Frame` has no general copy constructor.

## C ABI and bindings

The C ABI uses opaque handles, fixed-width result codes, `ptr + len` views,
caller-supplied callback contexts, and explicit release. Allocation goes
through `GlowcapContext`. Peer locators and sturdyrefs stay distinct values at
every public interface: a locator carries transport, designator, and hints. A
sturdyref contains a peer locator plus swiss bytes.

An owned `GlowcapManagedFrame` moves the C frame owner into opaque words
inside the caller's descriptor. Producing, probing, and releasing that
descriptor allocate no metadata and copy no frame bytes (ADR-0013).

Lifecycle, accepting connections, provider composition, protocol state, and failure
classification stay in `driver_core` or `driver`. The C layer validates ABI
layout and lossless representation, marshals values, owns opaque-handle and
event-delivery storage, and passes on the Zig result. Bindings own host-language
I/O tasks and resource idioms, and join their effects at completion barriers.

Broken results carry `BreakCause` beside their diagnostic text. The operation
that knows the cause sets it, and local forwarding preserves it. A wire break
arrives with cause `partner`. A refused bootstrap fetch keeps its cause and
gains the `fetch` context. C and binding predicates read this cause.
Display and wire output render its label without treating partner text as a
local diagnosis.

A failure that can be returned stays in ordinary control flow. When no caller
or close barrier is left to receive it, the `diagnostics` layer turns it into a
typed record in the owning `GlowcapContext` diagnostic log, and the C ABI exposes that
record with the Context-local lifecycle IDs that name its owners. The
per-thread `last_error`, a session's retained abort, and the live protocol
trace stay separate because each describes a different fact
([ADR-0031](decisions/adr/ADR-0031-structured-diagnostics.md)).

There is no umbrella library. A C program links the shared OCapN vocabulary and
only the Host, driver, and transport archives it needs
([the C guide](consuming-from-c.md)).

Every separately loaded archive, including the core, Host, and driver, exposes
a reflected callable/constant/layout fingerprint. Binding-projected rows in the
canonical struct manifests also generate the Rust, TypeScript, Python, and
Racket layout expectations, and C-only rows stay part of archive identity.
Binding loaders compare every archive before an ordinary call.
Implementation-only edits do not perturb the contract (ADR-0024).

The fingerprints check the public ABI, so archives sharing opaque Host and
actor owners are built together. Actor callbacks use stable protocol tokens and
diagnostic text across archive copies, with typed Zig errors local to their
compilation ([ADR-0022](decisions/adr/ADR-0022-composable-c-archives.md)).

Bindings that load the C library use `libglowcap_host` and `libglowcap_driver`. The driver
takes an idle Host created in a Context and runs the loop. Bindings wait on one readiness
descriptor, use `glowcap_driver_step_wait_ms` for the nearest driver deadline,
call `glowcap_driver_step`, and drain one event queue.

Swift runs this loop on a serial executor and copies replies before advancing
the queue. Task cancellation wakes the descriptor. The worker checks cancellation
after draining work and before waiting so it cannot miss a wake. The client
detaches the driver between actor jobs so the next job can claim it on another
thread.

The browser package and any application that already owns I/O drive the Host
themselves: feed bytes, pump and drain, take outbound frames. glowcap creates
no background runtime inside Python, Racket, Rust, or TypeScript.

`libglowcap_driver` starts with no transports. The application installs
provider packages through `glowcap_transport_provider.h`:

- The TCP archive supplies `noise-tcp`, `clear-tcp`, and the testing `tcp`.
- The relay archive supplies `clear-relay` and `noise-relay`.
- Onion, iroh, and WebRTC ship as separate archives. The driver uses them
  without naming what is inside.

Providers follow these rules:

- Listener ids key the routing of accepted connections in bindings that listen. The
  driver owns each listener's canonical public locator.
- The driver settles overlap between provider packages
  (`glowcap_driver_add_provider` in `glowcap_driver.h` states the rule).
  Bindings keep no separate registry of providers or credentials.
- A provider may expose opaque local restoration bytes, read through a
  size query and a caller-supplied buffer. Those bytes never enter the
  locator, and only that provider package interprets them. The onion package
  stores its Tor service key there.
- Host and session progress happens only inside a step call, on the one thread
  that drives the loop. A provider may run its own worker threads, but it
  reports their results through the shared readiness mechanism and never
  calls the Host from them.

After `glowcap_driver_take_host` succeeds, adoption is durable even when a later
bind fails: the supplied Host remains a valid loop-backed Host for another
attempt. Bindings tear down only loops and Hosts they minted themselves.

## Other entry points

The installable `glowcap` command is an application of the public library. It
owns terminal behavior, identity files, MCP stdio, room presence, verified
product installation, and Rooms deployment, which shares the installed product
inventory with Docker image construction. [The CLI guide](cli.md) covers it.

First-party applications live under [`apps/`](../apps/). Compilable teaching
programs live under [`examples/`](../examples/README.md). Build checks and code
generators live under [`tools/`](../tools/README.md).

Rooms' [Rust application boundary](decisions/adr/ADR-0045-managed-rooms-sessions.md)
puts the shared Rooms protocol and application policy above the Zig Host,
which owns CapTP. Rendering and platform I/O stay in adapters, and the
user interface is written in TypeScript.

CapTP and OCapN claims are checked against the upstream OCapN suite, live Goblins
peers, and the in-tree reference corpus. [Community review](community-review.md)
states what those checks cover.

## Loam language boundary

The optional C Loam archive brings persistence and fixed-resource managed
hosting into the existing Host. Each disk-engine companion holds its database exclusively
and executes submitted effects. Rust supplies typed descriptors,
callback contexts, and joined workers. The rules for who may hold a graph, and
how a commit is installed, stay in Zig ([ADR-0056](decisions/adr/ADR-0056-loam-foreign-and-browser-execution.md)).
The [C/Rust guide](loam/c-and-rust.md) gives the consumer path and its limits.
