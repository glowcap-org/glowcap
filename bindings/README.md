# Language bindings

Each binding uses the same C ABI. Zig owns protocol state and decides when
an operation commits. The binding converts values, owns C handles and
connects the driver to the language's scheduler. Each guide names the
operations and transports that language supports.

| Language | Start here | Runtime |
| --- | --- | --- |
| Swift | [Swift package](swift/README.md) | Async calls and hosting with `Publication` and `Server`. Noise TCP by default. |
| Rust | [Rust guide](rust/README.md) | Tokio for the async session API. |
| TypeScript | [TypeScript guide](ts/README.md) | Deno, Bun, and browser WebAssembly. |
| Python | [Python guide](python/README.md) | Python 3.11+ with `asyncio`. |
| Racket | [Racket guide](racket/README.md) | Racket threads and ports. |

The [interoperability goal](../docs/vision.md#interoperability) for every
binding is to dial and listen over multiple transports, host objects and
pass capabilities between peers.

Build Swift with `zig build swift-test -p zig-out/swift` using Swift 6.4.4 or newer.
Swift and Zig take turns hosting a named counter over `noise-tcp`,
`clear-tcp` and `tcp`. Swift peers also dial and listen over direct iroh and
onion with a loopback Tor fixture. Swift handlers accept strings and return a string.
Handoff and passing capabilities as arguments remain open.

## The Runtime and Host APIs

The rest of this page covers Rust, TypeScript, Python, and Racket.

Bindings that load C libraries resolve matching versions at build time or
runtime, as the [packaging guide](PACKAGING.md) explains. Browser bindings use WebAssembly.
In a checkout, run `zig build` to provide the tree's libraries.

All four wrap the same C ABI and present the same application model:

- A `Session` is a conversation with one CapTP partner.
- A `Host` shares one identity and one handoff registry across several
  sessions.
- A `Ref` is a capability. It belongs to the Host, not to any one session.
  C calls it `GlowcapReference`, and the owning Zig APIs call it
  `driver.Capability`.

A Host can spawn, send to and tell actors without a Session.
Inside a behavior those calls join its turn. The runtime bindings can retain a
far call's answer as a reference before the call settles. Use
`promise.retain()` in Rust, `host.retain(promise)` in TypeScript and Python,
or `(host-retain-reference host vow)` in Racket. Awaiting the original call
leaves the reference usable. Only the Host that issued the call can retain it.

## Shared API

Names and ownership conventions follow each language. The binding READMEs
give their signatures. The bindings support two CapTP versions: `1.0`, the
version Goblins speaks, and `glowcap-next`, glowcap's own newer version.
[Profiles and limits](#profiles-and-limits) explains how a Host picks one.

| Operation | Purpose |
| --- | --- |
| `runtime.connect(locator)` | Dial an `ocapn://` peer through the transports you composed into the Runtime and return a session. |
| `transport.listen(config)` | Accept partners and return one session per connection. A wildcard bind (`0.0.0.0` or `::`) needs an advertised host for partners to dial. |
| `session.listen(ref)` | Ask to be notified when a far capability you hold settles. CapTP 1.0 accepts far promises and live far objects. `glowcap-next` accepts only far promises. |
| `fetch(name)` | Fetch a capability published by the partner. |
| `publish(name, behavior)` | Make a local behavior fetchable by name. |
| `spawn(behavior)` | Create a local actor and return its capability. |
| `send(ref, verb, args)` | Call a capability and return a promise for its answer. |
| `tell(ref, verb, args)` | Send without asking for an answer. |
| `host.spawn`, `host.send`, `host.tell` | Run actors on the Host with no session. A send goes to the target's actual home, local or far. Racket calls them `host-spawn`, `host-send`, and `host-tell`. |
| `host.enliven(sturdyref)`, `host.fetchAt(locator, name)` | Reach a capability through the Host with no session named: it selects an open session or dials. The call refuses with would-block, committing nothing. This happens while another plan's staged dial serves the same peer or a session reaching the peer is still handshaking, finishing, or cancelling. A retry succeeds once that dial settles or that session opens or ends. Python and Rust call them `host.enliven` and `host.fetch_at`, and Racket calls them `host-enliven` and `host-fetch-at`. |
| `serve()` | Keep handling inbound calls until the session closes. |
| `breakFarPromises(message)` | Break every promise still waiting on the partner and keep the session open. A driver-owned session refuses it. Racket calls `break-far-vows!` on the session's vat (`session-vat`). |
| `partnerAbort()` | Read the `op:abort` the partner sent, or none. It stays readable after the session closes. Python and Rust call it `partner_abort`, and Racket calls it `session-partner-abort`. |
| `close()` | Close the session. |
| `publishDurable(behavior, entropy?)` | Create a durable swiss name for a behavior. Omit the entropy to generate it locally. Keep it to restore the same name on a Host rebuilt from the same seed. |
| `closed()` | Wait for the session to end, without closing it or starting inbound delivery. TypeScript has `onClose(listener)`, which runs a callback once when the session ends. Racket calls it `session-wait-closed`. |

Every binding sits on the Host, the C library that holds the protocol state.
Most also use the driver, an event loop that owns sockets and moves bytes for
the Host. Rust, Python, and Racket load both, then install the transport archives
you need ([Using glowcap from C](../docs/consuming-from-c.md) lists them).
Wasm, browser WebRTC, and browser relay dials skip the driver and feed bytes to
the Host themselves.

The bindings also restore saved references (sturdyrefs), pipeline calls on
promises, attenuate, revoke, and collect references no peer still holds
(distributed garbage collection, on by default in Rust and opt-in per session
elsewhere).

Field, index, and tag projections over an unresolved remote answer use the
`1.0` wire operations. On `glowcap-next`, await the value before projecting it
locally. Ordinary call pipelining remains available on both profiles.

### Invocation shape

A missing `verb` invokes positionally: `null` in Zig and TypeScript, `None` in
Rust and Python, or `#f` in Racket. An empty string selects the empty symbol
(Racket `'||`). In C, use `(NULL, 0)` for absence and a non-null pointer with
length zero for an empty selector. OCapN carries a positional list, and the
actor API treats a leading symbol as its method selector.

### References

Pass an opaque `Ref` as an argument. The binding chooses its wire
representation and import or export number.

Two `Ref`s are equal when they name the same capability on the Host: Rust
`==`, Python `==`, Racket `equal?`, and TypeScript `Ref.equals`. TypeScript's
`===` compares wrapper objects, which stay distinct because each is released
separately.

If a Session and its Host both publish a service under the same name, a
local lookup on that Session returns the Session’s actor. Each lookup gives
you a separate reference. Releasing it leaves the service published.

A release that consumes the wrapper invalidates that occurrence, including
its Rust clones.

- Calls through a released occurrence are refused. Other occurrences of the
  same target stay usable.
- Once a release consumes the wrapper, it stays invalid. A refused release
  that did not consume it can be retried.
- In Racket, a later drain failure is kept on the surviving Host and reported
  when the Runtime closes. It neither reverses the release nor affects another
  occurrence.

A send that cannot be issued returns a failed promise. TypeScript keeps the
original thrown value through awaiting, indexing into the result, and dependent sends, and
reports a scheduler or callback failure as itself, not as an invalid argument.

A missing publication is either a typed local miss or a partner's exact
bootstrap fetch refusal. Check for it with the binding's helper, never by
matching diagnostic text:

| Binding | Missing-publication check |
| --- | --- |
| Rust | `error.is_publication_not_found()` |
| TypeScript | `error instanceof PublicationNotFound` |
| Python | `error.is_publication_not_found()` |
| Racket | `(glowcap-publication-not-found? error)` |

### Profiles and limits

Each Host chooses the `glowcap` or `interop` profile as one setting. `interop`
is CapTP `1.0` over Syrup, the baseline every peer speaks and the one Goblins
uses. `glowcap` offers `glowcap-next` over Cap'n Proto to a peer that offers
it too, so an application never pairs a codec with a CapTP version by hand.
Separate codec and version selectors serve protocol tests and peers with
unusual preferences.

Each Host also takes optional session limits as named arguments, each set
independently: accepted frames, queued pending answers, transient outbound
bytes, and durable sent-answer bytes. An omitted or zero field keeps the Host's
current value, and a change applies only to sessions created afterwards.

## A call can introduce another peer

Three-party handoff is part of the ordinary call path. If a result names a
capability hosted by another peer, the Host opens or reuses the required
session and returns the live capability.

`send_redeeming` (named in each language's style) covers the case where the
caller also needs the direct exporter session for session-specific operations
or peer identity. The capability itself stays Host-scoped.

Promises can be call targets before they settle, so a chain of dependent sends
can cross the network in one round trip. Await only the last promise when you
do not need the intermediate results. A promise belongs to the Host that
created it: any Session of that Host may use it, and a different Host refuses
it.

A promise is also an argument. Pass it where a capability goes in `send` or
`tell`, pending or settled, and the receiver gets a promise for the same
answer, which it can send to, listen on, or pass along. A promise whose reply
capability you released breaks, and a broken promise passed on breaks the
receiver's promise with the same reason.

## Closing sessions and hosts

Closing a session ends one connection. Closing a Host stops its listeners,
then ends every session it owns, including connections it opened while
redeeming handoffs.

A Runtime owns its Host and transports, and closing it ends its listeners,
Host, and remaining sessions. When several parts of an application
must share one identity, hand the Runtime an existing Host: `adoptHost` in
TypeScript, `adopt_host` in Python and Rust, and `#:adopt-host` in Racket. The
Runtime becomes the shutdown barrier for the Host it adopts.

| Language | Host shutdown |
| --- | --- |
| Rust | `Host::close(PendingWork::Cancel).await` requests terminal close for every clone and waits for the driver loop or Host-owned byte-channel tasks to stop before releasing the Host. |
| TypeScript | `await host.close()` requests terminal close immediately and waits for the driver loop or Host-owned byte-channel work to stop before releasing the Host. |
| Python | `await host.close()` waits for Host-owned dial work and listener shutdown before releasing the Host. |
| Racket | `host-close!` stops the driver loop or byte-channel workers before releasing C-side state. Callback-time release is parked until the turn returns. |

### When the partner stops reading

A closing session writes its last frames and then closes its channel, and both
can wait on the partner. One deadline covers the two together,
<!-- value ../src/driver/core/vocab.zig transport_close_ms milliseconds -->5 seconds<!-- /value --> from the moment the close
reaches the session's writer. At the deadline the binding ends the channel,
releases the session, and fails with a timeout.

The close you are waiting on raises that failure: the session's close, or the
Host's close for a session the Host was closing. This holds in every binding
for a channel the binding reads and writes itself. For a session the driver
loop runs, the driver keeps the same deadline.

A grace period is separate. It bounds how long a finishing close waits for
pending answers before this deadline starts.

At the C boundary, a release result says whether ownership was consumed and
with which failure, read by `glowcap_release_result_consumed` and
`glowcap_release_result_code`. The runtime bindings use generated accessors for it.

Finish close and any required recovery on the owning thread. If that thread
exits first, Rust keeps unfinished releases allocated for the process lifetime
because the C code may still borrow the Rust callbacks or allocator.

## Where the languages differ

- Rust sessions are `!Send`. Create and use them on one Tokio `LocalSet`.
- Rust's, TypeScript's, and Python's `tell` return after queueing the
  delivery, and the session's writer sends it. Racket waits for that write to
  flush.
- Rust reports a session abort through the promises it breaks rather than an
  error returned by `serve()`.
- Stopping a serve from outside follows each runtime's idiom. A Racket break
  aimed at the serving thread escapes as the break and leaves the session
  live, so a later `session-serve` resumes it. Dropping Rust's `serve` future
  gives up observing the session while delivery continues. Cancelling a
  Python `serve()` task closes that session.
- TypeScript, Python, and Rust keep at most <!-- value ../tools/gen/binding/policy.zig unobserved_outcome_cap -->1,024<!-- /value --> settled outcomes that no
  caller has awaited yet. Past it, the oldest result is dropped and a late
  await fails. Racket waits at the call site and needs no queue.
- TypeScript and Python run a told async behavior as a task, and refuse every
  `tell` while <!-- value ../tools/gen/binding/policy.zig behavior_task_cap -->65,536<!-- /value --> of them are still running. Rust and Racket start no
  task for a behavior, so they have no such cap.
- Racket keeps its own actor vocabulary: `spawn`, `$`, `<-`, `on`, `bcom`,
  and `methods`.
- Each runtime binding has a regular check in which Goblins dials it as a server,
  enlivens a Host-wide actor, and calls it. All four also dial Goblins and
  play both application-facing handoff roles.

A `send` or `tell` to an actor spawned by the same session stays in process in
every binding.

Cleaning up a deferred reply uses the Host's `resolver_abandon` operation, which
breaks a live answer and succeeds quietly if settlement or session shutdown
already consumed it. Rust calls it when a resolver is dropped, TypeScript and
Python call it for automatic async completion cleanup, and Racket exposes
`resolver-abandon!`. Explicit resolver fulfillment and break settle once.

## Transports

iroh, onion, Noise, and WebRTC are the transports for real deployments
([known limitations](../docs/boundaries.md#transports-and-peer-identity) says
what each one proves). iroh and onion are optional archives: iroh links a Rust
library, and onion needs a Tor daemon you run. The TCP archive carries
`noise-tcp`, `clear-tcp`, and the testing `tcp`. `inproc` has its own
archive.

The TCP provider registers `noise-tcp` alone. Plain `tcp` and `clear-tcp` send cleartext with
no peer proof, so each is an explicit opt-in through the provider's `profiles`. A runtime
without a locator's profile refuses the dial with the code `INVALID_ARGUMENT` and the
transport-unavailable cause, so callers branch on the cause.

Each optional transport package owns its locator construction, configuration,
setup, and options, so the generic binding code names no transport.

A connector that cannot realize a route in its current configuration reports
`transport_unavailable` before opening a channel, and a connection attempt
that fails keeps its I/O error. These constructors carry that distinction
through the Host's dial completion:

| Binding | Constructor |
| --- | --- |
| Rust | `Error::transport_unavailable(detail)` |
| TypeScript | `GlowcapError.transportUnavailable(detail)` |
| Python | `GlowcapError.transport_unavailable(detail)` |
| Racket | `(make-glowcap-transport-unavailable detail)` |

### Onion and WebRTC

- Each runtime binding that loads the C library composes onion into the generic driver
  for ordinary Session hosting, and the raw frame handles stay available for
  programs that run their own loop. A program that uses only TCP does not load the onion archive.
- TypeScript's raw onion transport runs on Deno's off-thread FFI. Bun's FFI
  cannot run it without blocking Bun's event loop, so onion operations refuse
  on Bun.
- Rust, Python, Racket, and Deno dial WebRTC through the optional C library
  with `webrtc.provider(signaling)` and answer offers with `webrtc.listen`
  (`listen-webrtc` in Racket): the library runs each signaling exchange and
  your `SignalingAuthority` carries the offer, answer, and candidates. Its
  configuration is ICE data: URLs plus optional TURN username and password.
  Rust, Python, and Racket also expose the library's raw multiplexed readiness
  and try-I/O interface.
- In a browser, TypeScript uses the browser's `RTCPeerConnection` instead and
  does not load the library. Its browser package dials with `connector` and
  answers with `listener`, over the same `SignalingAuthority`, and the
  `/driver` entry is the Deno provider.

### Relays

The relay package exposes one Zig provider through the C ABI.

- Its configuration is declarative: `ws` or `wss`, system or copied-PEM trust,
  and how registration works. glowcap's C library does the TLS work.
- The runtime bindings offer managed cleartext and Noise relay listeners. A listener
  registers one durable Host identity, publishes the relay-routed locator, and
  accepts sessions through the binding's ordinary server type.
- Rust, Python, Racket and Deno dial a relay with the provider, which owns the
  WebSocket, its limits and the dial's deadline.
- A browser has no socket for the provider to use. It dials with `connector`,
  which carries bytes over the browser's own `WebSocket` while the byte-fed
  Host handles Noise and CapTP.
- Failures from installing a provider, closing a listener, or releasing the
  loop come back as one versioned failure record.
- If the final release is refused, the binding retries it once at each later
  safe point and stops when ownership is consumed. A release or cleanup failure
  along the way is recorded as a consequence of the original failure.

### Failures with no caller

For an admitted C driver step, `GLOWCAP_OK` means drain the event queue and
`GLOWCAP_ERR_WOULD_BLOCK` means wait for readiness. Any other result stops the
loop. A later step returns that result even with events still queued, and
consuming release supplies its structured cause.

A failed arrival can leave its listener serving the next connection. The
driver records that refusal under the Context-unique listener ID on the adopted Host's
Context. A carrier failure that finishes after session release belongs to the
Host ID. Keep the Context alive to drain these records after driver release.

Failures with no caller, such as a refused finalizer or a late shutdown
failure, become typed records in a bounded list on the Host. The application
drains the list with:

- Rust: `Host::take_failures`, or `Context::take_failures` on the Context passed to `DriverLoop::open`
- TypeScript: `host.takeFailures()`
- Python: `host.take_failures()`
- Racket: `host-take-failures!`, including after `host-close!`

A full list drops its oldest record and counts how many it dropped. A failure
that a call returns or a close reports goes only to that caller.

## Building and checking

```sh
zig build bindings
```

The `bindings` step needs Cargo, Deno, Bun, Python, and Racket, which
the devcontainer includes. Each language README lists focused build steps.

- Binding maintainers: [Developing a binding](DEVELOPING.md). The proof
  families, one scenario run once per language, live in
  [`proofs/`](proofs/README.md).
- Packagers and release operators:
  [Finding and publishing the C archives](PACKAGING.md).

## Observing a view

[Track one view](../docs/loam/access-observation.md#following-a-snapshot)
with the Host archive. The same API works with a local object and one
reached through a session. Your application drives the read and chooses
the age budget. Use one observer per source.

| Language | Create | Start and settle | Query and withdraw |
| --- | --- | --- | --- |
| Rust | `Observer::default()` | `begin`, `finish` with `ObservationEvidence` | `state`, `invalidate`, `close` |
| TypeScript | `new Observer()` | `begin`, `finish` with boolean fields | `state`, `invalidate`, `close` |
| Python | `Observer()` | `begin`, `finish` with keyword arguments | `state`, `invalidate`, `close` |
| Racket | `make-observer` | `observer-begin!`, `observer-finish!` | `observer-state`, `observer-invalidate!`, `observer-close!` |

The fields are `available`, `changed` and `resync`. Time and tickets are
unsigned 64-bit integers, represented by `bigint` in TypeScript. C callers
use zeroed storage of `GLOWCAP_OBSERVER_SIZE` bytes and the
`glowcap_host_observer_*` functions in [the header](../include/glowcap_host.h).

## Loam resources

Rust's optional `loam` feature provides a storage API through
`libglowcap_loam` and a SQLite, LMDB, or in-memory engine, using the same Host
and capabilities as the rest of the binding. The [lifecycle
guide](../docs/loam/c-and-rust.md) covers the API. Compiled for
`wasm32-unknown-unknown`, the same feature stores to IndexedDB, as the
[browser guide](../docs/loam/browser.md) describes. TypeScript, Python, and Racket have
no direct Loam storage API. They can call objects hosted through Loam over
ordinary CapTP sessions.
