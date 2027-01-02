---
type: living
description: The known limits that can change a deployment or API choice.
sources:
  - resource: /src/
  - resource: /bindings/
  - resource: /apps/rooms/
---

# Known limitations

Pin a release or commit and follow the
[alpha upgrade policy](maintaining.md#release-status). These limits affect API and transport choices and deployment.

## Protocol draft coverage

`glowcap-next` retains the shared four-field hello and crypto representations,
so it does not provide complete current-draft conformance. The
[conformance manifest](ocapn-conformance.md) names the deferred sections.
The [crypto transition](roadmap.md#waiting-on-upstream) waits on a compatible
specification and Goblins release.

## Transports and peer identity

- **`tcp`, `clear-tcp`, and `clear-relay` are cleartext and unauthenticated.**
  A key in a locator does not prove the peer holds that key. WSS to a relay
  does not protect CapTP from the relay operator. Use `noise-tcp`,
  `noise-relay`, iroh, or WebRTC with trusted signaling for deployment.
- **Address locators prove no identity.** On `tcp` and `onion`, a peer claiming
  the address of an outstanding dial can win its crossed-connection tiebreak.
  An open session is protected from that claim. Address aliases remain
  separate peers, while a channel-proved durable key permits session replacement.
- **A proved key does not identify a person.** Human identity and bot resistance
  belong to the application ([identity](https://glowcap.org/identity/)).
- **`inproc` is for tests.** Its unbounded, blocking pipes do not model production
  backpressure or scale.
- **Zig onion clients accept TCP Tor endpoints only.** Unix-socket SOCKS and
  control endpoints need a binding. This adapter gap is
  [roadmap work](roadmap.md#what-starts-next).
- **Onion negotiation preserves Goblins compatibility.** Versions above `1.0`
  are offered only to a peer known to be glowcap. Pinned Goblins refuses
  hinted onion locators ([ADR-0042](decisions/adr/ADR-0042-onion-interoperability.md)).
- **WebRTC needs configured signaling.** WebRTC and iroh depend on Rust
  implementations. [Transport setup](../bindings/README.md#transports) gives
  the options.
- **iroh detects silent peers after its configured idle timeout.** A shorter
  timeout requires more idle traffic.

## Invocation shape

Actor APIs read a leading positional symbol as the method selector. A first
positional symbol is therefore indistinguishable from a selector on the wire.
Absent and empty selectors remain distinct through forwarding and the Rust, Python, TypeScript and Racket
bindings ([invocation contract](../bindings/README.md#invocation-shape)).

## Runtime and scale

- **Bun cannot host the driver loop.** Its synchronous FFI would park JavaScript.
  Use Deno for those APIs pending the
  [runtime decision](roadmap.md#waiting-on-the-maintainer).
- **A Vat runs one turn at a time.** A blocking handler stalls its Host.
  Defer its answer and settle on the owning thread. Only plain data crosses
  worker threads ([actor execution](decisions/adr/ADR-0014-actor-execution-and-lifetime.md)).
- **Admission and waits are explicit.** Opening sessions have bounded capacity,
  and callers may choose unbounded handshake or settlement waits.
  [Resource options](architecture.md#resource-knobs) own the defaults.
- **A blocking enliven can join a shared dial.** Its settlement budget includes
  waiting for that dial. A timeout detaches this caller's observation and
  leaves the dial and its other waiters live. `SessionAwaitingDispatch` means
  the selected session's accept owner must publish its roots and attend the
  session before the caller retries. A known unattended session refuses the
  fetch before admission. A shared dial can select one after admission.
- **An accept failure has a scope.** If the completion provider cannot adopt
  an accepted descriptor, it closes that arrival. If it runs out of memory
  re-arming an established listener, the driver retries on its memory deadline.
  A persistent accept failure such as a descriptor quota error can still end
  that listener. Other failures to re-arm can end the loop.
- **Memory pressure can delay independent work on one Host.** Queued work that
  can succeed later shares a retry deadline. The Host [chooses a session
  to close](limits.md#which-session-closes) from its own queues and holdings.
  It cannot see calls still on the way or know which shared heap pools
  will empty.
- **Driver failures.** The operation receives its dial or session failure.
  The Context records failures without a caller. Once an admitted driver step returns a terminal error, later steps
  retain its cause. See the [driver failure contract](consuming-from-c.md).
- **A driver permits one listener per transport.** The relay can host keyed or
  Noise traffic, but not both at once, because rendezvous queues by designator.
- **Driver readiness descriptors require Linux or Darwin.** Other platforms
  retain stepping APIs. Windows has no implementation. Platform work and
  verification are [tracked separately](roadmap.md#waiting-on-hardware-or-a-hostname).
- **A plain Host needs saved publication entropy.** Republish the same
  <!-- value ../src/ocapn/session/references/bootstrap.zig durable_swiss_entropy_len -->16<!-- /value --> bytes after restart to preserve a durable name.
  [Loam publications](loam/publications.md) store names for you.
- **Swift hosts one named object per server.** The [Swift package](../bindings/swift/README.md)
  accepts string arguments and copies integer, string and list replies.
  Hosted methods return strings. Passing capabilities and handoff remain open.
- **Bindings have different frame costs.** TypeScript, Python, and Racket copy
  outbound bytes before asynchronous writes. Rust retains the frame.
- **Custom codec registration is Zig-only.** C and bindings select built-in codecs.

## API gaps

### Generated interfaces

Generated TypeScript replies use JavaScript finalizers for reference cleanup.
Collection timing is not deterministic, and borrowed local results retain their
original ownership ([reference lifetime](../bindings/ts/runtime/README.md#reference-lifetime)).

Generated Rust and TypeScript compound replies cover lists, tuples, and tagged
positional records. Compound inputs and productive recursive projections remain
unsupported. TypeScript preserves arbitrary bigint integers while schema bound
literals use signed-64-bit metadata.
The [interface contract](../test/interface/contract.md#typescript-compound-replies)
owns these mappings and their separate decoder resource limits.

Generated Rust receipts offer explicit preparation and one-shot submission.
Both retain the target and reference arguments before sequence acquisition.
Replay uses the prepared request without automatic retries.
Opaque-value and compound receipt inputs remain unsupported.

Tasks clients coordinate changes within one membership only. Separate clients
sharing an endpoint must [coordinate its receipt sequence](../apps/tasks/README.md#try-every-binding).

The text authoring parser supports rooted imports, lists, tuples, positional
records and single-payload tagged values. String-keyed structs, maps, unions and
recognized-failure syntax remain unsupported
([authoring coverage](../test/interface/authoring/README.md)).

### Loam storage

- **A lost reply does not mean an aborted change.** Pending calls and replies
  are not durable. Behaviors must keep outside effects out of their transaction
  logic. Applications own durable effect receipts and restart recovery
  ([C and Rust](loam/c-and-rust.md#work-after-a-receipt-commits)).
- **An unknown commit outcome blocks other work** until
  [recovery](loam/store.md#when-a-writes-outcome-is-unknown) establishes it.
- **One process owns a store.** Growth and each transaction's work are bounded.
  Engine page caches sit outside Store memory limits. The
  [Store guide](loam/store.md) owns sizing, reads, and close requirements.
- **Collection needs spare space and bounded work.** It can refuse new
  retention, and durable names keep index reservations after collection
  ([collection](loam/collection.md#bounds)).
- **Foreign APIs cover one managed resource with registered content graphs.**
  C, Rust, and [IndexedDB](loam/browser.md) do not expose resource-tree editing
  or owner administration. The
  [C/Rust guide](loam/c-and-rust.md#registered-content-graphs) defines supported
  graphs. The [roadmap](roadmap.md#what-starts-next) owns extending that surface
  and integrating recursive Rooms resources.

### Managed access

- **Snapshot freshness is bounded.** A [current view](loam/access-observation.md#following-a-snapshot)
  confirms a read at its cursor. An unseen commit or a silent disconnection may follow that check.
  Recheck authority and revision when acting. A reader can keep data it already received.

- **The standalone in-memory graph and grant ledger reserve capacity up front.**
  They have no restore path and require fresh identities when recreated.
  [Record-backed owners](loam/access.md#durable-owner-operations) support persistence
  and loading on demand. Stored identities are not reused, while
  [cleanup](loam/access.md#bounded-owner-cleanup) can reclaim records.
- **Receipts and change history are finite.** An expired receipt refuses a retry.
  Observation resynchronizes after history expires
  ([retry and observation contracts](loam/access.md)).
- **Policy uses a bounded vocabulary.** Permissions, numeric bounds, and resource
  kinds must cover each effect. Recheck permission before each
  effect ([policy support](loam/access.md#policy-and-interface-support)).
- **Descriptions and live fields have limited lifetimes.** `describe-access`
  returns a snapshot without controls or events. A live capability field refuses
  after its hosting lifetime ends ([reference fields](loam/c-and-rust.md#reference-fields)).
- **Local receipts do not create a distributed transaction.** A remote
  publication remains under its remote owner's lifetime. Reads, cache leases,
  permanent-name costs, and close rules are specified in the
  [access storage guide](loam/access-storage.md).

### Live trace

A host's live trace reports every deliver it sends. It reports a deliver it
receives only when the application or the Host serves it. A forwarded answer,
a shortening callback, and a retired resolver's callback are reported by
their sender alone. A pipelined call is reported when its target settles, as
a frame with a different tag, so ocapnviz Live draws that call twice.

### Rooms

[Rooms limitations](../apps/rooms/limitations.md) owns application
limits. The [session guide](rooms/session.md) covers observation and file access.
An inbox gap needs explicit recovery. DM file bytes can expire or disappear
when the sender's session ends, even when the message remains.

### Host and ABI

- **A vow with no session has no in-process listener.** `vowOn` lends the
  answer as it arrived on a session's wire. A local answer never had that
  form, so `vowOn` refuses the vow with `SessionlessVow` and it completes
  through the Host's action queue.
- **A send of raw wire arguments does not wait on a promise.**
  `sendCapability` and `tellCapability` refuse a target that is a promise
  still pending with `PromisePending` and no effect, because their arguments
  hold nothing the Host could keep. `sendValues`, `tellValues`, a call, and a
  forward wait on the promise.
- **A borrowed Host lift refuses an inline handoff give.** A near call's
  arguments or reply stay with their caller, so a refused lift must undo
  exactly, and accepting a give starts a redemption nothing can undo. The lift
  returns `UnsupportedValue` before the Node sees the give, and a settled
  answer whose stored data holds one lifts as a broken promise. Partner wire
  data and queued messages still accept gives.
- **Libc-linked shared archives remain mapped until process exit** so detached
  workers cannot return into unloaded code
  ([ADR-0024](decisions/adr/ADR-0024-transport-provider-and-abi-contracts.md)).
- **Rust recovery requires its owning thread.** If that thread exits while a
  C release is still refused, the callbacks and Rust owners the C code may
  borrow stay allocated for the process lifetime.
  Call [`finish_thread_releases()`](../bindings/rust/README.md) before thread exit.
  A `WouldBlock` result means recovery still needs this thread.
- **An accepted plain-TCP session cannot prove a sturdyref's peer.** Enlivening
  refuses unless `assertion_only` is explicit, and then reports asserted identity.
  Enlivening also does not prove equality with a capability already held.

## Protocol and interop

- **Locators permit at most <!-- value ../src/ocapn/model/hints.zig max_count -->32<!-- /value --> hints.**
  Unknown names within that resource bound are preserved and ignored. A
  locator's transport, designator, hint names, and string hint values are
  UTF-8 text. A URI escape or a C view that holds other bytes there is refused
  (`InvalidLocator` from a URI).
- **Values nest at most <!-- value ../src/ocapn/model/mod.zig max_value_depth -->64<!-- /value --> deep on every path.**
  A leaf may sit at that depth and any container there, an empty one included,
  is refused. The session, the Host, the C ABI, and Loam share the count, and a
  send past it is refused at the call. A local send, queued admission, settle,
  C marshal, or Loam write refuses an over-deep value with `ValueTooDeep`
  (`GLOWCAP_ERR_INVALID_ARGUMENT` over C) before admission, and the session
  stays open. A handler result that fails conversion before its turn commits
  (the C marshal and Host capability lowering) retracts the turn's provisional
  sends. A served turn that already committed keeps its effects and breaks only
  its answer with `ValueTooDeep`, and the session stays open. A partner's
  over-deep frame is `NestingTooDeep` and ends that session.
- **A promise that settled to data stands for that data, within one value's
  bounds.** A send or a lift reads through each such promise at the depth it
  sits, so data nested through promises is held to the depth above. One send
  or lift also reads through at most the frame cap in elements. A send reads
  through at most the outbound high-water mark in bytes, and a lift at most
  `max_lifted_answer_bytes`. A read counts whether or not it succeeds, and the
  one that spends the last of either completes. Past that a send is refused with
  `ValueTooLarge` (`GLOWCAP_ERR_INVALID_ARGUMENT` over C) and a lift breaks the
  promise it was reading. A promise whose data would hold the promise itself
  breaks as a resolution cycle.
- **A session's lifted promises share one byte bound.** The copies they hold at
  once stay within `max_lifted_answer_bytes`. A call whose lift would pass it
  fails with `LiftedAnswerBytesExceeded`, and the session stays open.
- **Profiles and negotiated features constrain routing.** Only the Node selects
  a route bundle. A physical-session open refuses one, and a give falls back to
  a single claimed location unless both sessions negotiated multi-location
  ([multi-home peers](https://glowcap.org/multihome/)).
- **Forwarded answer references are session-relative.** Re-sending the partner's
  answer reference in a call argument or reply breaks with a typed reason.
  The [upstream question](upstream-watch.md#answer-references-outside-target-position)
  owns the missing wire representation.
- **A bare Node embedding must supply cross-session forwarding.** Host keeps queued
  and late calls callable when an answer settles to an object on another
  session, while its listener receives a direct handoff. A custom Node
  embedding must install `Node.pipeline_projection` and dispatch its private
  callable deliveries and retirement events in FIFO order. Without that
  callback, Node publishes the handoff but cannot forward those calls.
  Discarding a retirement event leaves cleanup to the owning Port's teardown.
- **Published resolutions retain the imports they name** until the partner
  releases the answer, subject to retained-answer limits
  ([ADR-0070](decisions/adr/ADR-0070-stored-resolutions-hold-imports.md)).
- **glowcap has no OCapN Null value, and Goblins can reject handoffs between independent receivers.**
  [Upstream watch](upstream-watch.md) records the specification and peer dependencies.
  Unknown Syrup records retain their tags.
- **Cap'n Proto interoperates only between glowcap peers.** Handoff signatures
  use Syrup even on those sessions.
- **Unproved peer identity cannot establish equality across sessions.** Matching
  locators alone do not make two remote targets the same capability.

## Browser reachability

The browser bundle includes JavaScript and its matching Wasm for self-hosting.
The supplied WebRTC example connects two peers in one tab using in-page
signaling. Remote peers need an authenticated signaling service.

- **A browser opens no listening socket.** It needs a relay or WebRTC signaling.
  An iroh gateway can read traffic and vouch for the peer, while `noise-relay`
  seals the stream end to end ([relay trust](https://glowcap.org/relay/)).
- **A page cannot make its sender wait.** A browser hands a page every
  WebSocket and data channel message as it arrives, with no way to refuse
  one. glowcap holds up to 1 MiB or 256 unread messages for a connection
  and ends the connection past that. A Host outside a browser stops
  reading instead, and its sender waits.
- **STUN does not cover every network.** Symmetric NATs and strict firewalls may
  require TURN. Rooms needs a configured credential issuer, and Zig WebRTC
  applications own refresh. Standalone sessions must configure their relay or
  WebRTC route ([session connectivity](../apps/rooms/operating.md)).
- **Deployment evidence is incomplete.** [Stability](stability.md) and the
  [measurement contract](loam/access-storage.md#performance-contract-and-measurements)
  name what lacks evidence, and the [roadmap](roadmap.md) schedules it.
