# glowcap for Rust

Use the `glowcap` crate to call [OCapN](https://glowcap.org/protocol/) objects,
host your own, and pass references between peers. glowcap's C libraries
handle the protocol, and Cargo features select the transports. The
[Rust guide](https://glowcap.org/bindings/rust/) walks through the round trip, listening, and
actors. Terms such as locator, Host, and sturdyref are defined in the
[glossary](https://github.com/glowcap-org/glowcap/blob/main/docs/capabilities.md#glossary).

## Install

Add the crate with the `async` feature for the session API, and Tokio to run
the example below:

```sh
cargo add glowcap --features async
cargo add tokio --features rt,macros
```

The build script downloads the C libraries of the crate's version from its
[GitHub release](https://github.com/glowcap-org/glowcap/releases) and verifies
them against its checksum file. Automatic downloads need `curl`, GNU or BSD
`tar`, and `sha256sum` or `shasum` on `PATH`. Set
`GLOWCAP_LIB_DIR` to an extracted C SDK's `lib/` directory to build against a
local copy. In a checkout of the repository, run `zig build` and depend on the
crate by path instead:

```toml
[dependencies]
glowcap = { path = "/path/to/glowcap/bindings/rust", features = ["async"] }
```

## A first session

Start the [greeter server](#run-the-greeter-server) in another terminal.
In the address it prints, copy everything between `ocapn://` and
`.noise-tcp` into `peer_key`. Copy it again if you restart the server.
It generates a fresh identity each time.

Create `src/bin/` and save the client as `src/bin/client.rs` and run
`cargo run --bin client`. It connects to `127.0.0.1:9099` over encrypted TCP
and asks the server to greet `world`.

Rust sessions stay on one thread, so the program runs inside a Tokio `LocalSet`.
Enable both I/O and time on the Tokio runtime. The default Tokio main macro
does this for you. With a custom builder, call `enable_all()` before building.
Tokio panics on first use of a missing driver. A build that aborts on panic
will exit before glowcap can return an error.

```rust
use glowcap::{tcp, Argument, ConnectOptions, PendingWork, Runtime, RuntimeConfig};

#[tokio::main(flavor = "current_thread")]
async fn main() -> glowcap::Result<()> {
    tokio::task::LocalSet::new().run_until(async {
        let peer_key = "<128 lowercase hex characters from the server>";
        let partner = tcp::noise::locator(peer_key, "127.0.0.1", 9099);
        let config = RuntimeConfig::providers([tcp::provider(tcp::Config::default())]);
        let runtime = Runtime::open(config).await?;
        let session = runtime.connect(&partner, ConnectOptions::default()).await?;
        let greeter = session.fetch("greeter").await?;

        match session.send(&greeter, "greet", &["world".into()]).await {
            Ok(Argument::String(reply)) => println!("{reply}"),
            Ok(other) => println!("unexpected reply: {other:?}"),
            Err(reason) => eprintln!("the greeter refused: {reason:?}"),
        }

        session.close(PendingWork::Cancel).await?;
        runtime.close(PendingWork::Cancel).await
    }).await
}
```

After closing all Runtimes on a thread and dropping their tasks, call
`glowcap::finish_thread_releases()?` before leaving the executor. It tries
each deferred release once. If it returns `ErrorKind::WouldBlock`, let the
outstanding callback or borrow finish and retry on this thread. A Host's
`close` covers its own work. The final check covers every Runtime on the thread.

The TCP provider registers `noise-tcp` alone. Plain `tcp` and `clear-keyed-tcp` send cleartext with no
peer proof, so each is an explicit opt-in:
`tcp::Config { profiles: tcp::Profiles::TCP.with(tcp::Profiles::CLEAR_KEYED_TCP), ..Default::default() }`.
A runtime without a locator's profile refuses the dial with `ErrorKind::InvalidArgument` and the
transport-unavailable cause, so branch on the cause.

### Run the greeter server

Create `src/bin/server.rs` with the program below, using the same Cargo
project and dependencies as the client. Run `cargo run --bin server` in
another terminal.
```rust
use glowcap::{tcp, Argument, PendingWork};

fn greet(verb: Option<&str>, args: &[Argument]) -> Result<Argument, String> {
    let [Argument::String(name)] = args else {
        return Err("expected one string".into());
    };
    if verb != Some("greet") {
        return Err("expected greet".into());
    }
    Ok(Argument::String(format!("Hello, {name}").into()))
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> glowcap::Result<()> {
    tokio::task::LocalSet::new().run_until(async {
        let server = tcp::noise::listen("127.0.0.1", 9099, tcp::ListenOptions::default()).await?;
        server.host().publish("greeter", || Box::new(greet))?;
        println!("{}", server.uri()?);
        loop {
            let session = server.accept().await?;
            let served = session.serve().await;
            let closed = session.close(PendingWork::Cancel).await;
            if let Err(error) = served.and(closed) {
                eprintln!("session failed: {error}");
            }
        }
    }).await
}
```

`serve` returns an error when its session ends in failure. Reporting it inside
the loop keeps the server accepting the next one.

`Runtime` owns the Host, which holds your identity and published objects, and
the transports for its sessions. Close it with `Runtime::close`. Set the
Runtime-wide handshake limit with `RuntimeConfig::with_handshake_timeout`.

Dialing or listening over `iroh`, `noise-tcp`, `clear-keyed-tcp`, `tcp`, or a routed
relay uses the socket-owning event loop in `libglowcap_driver`. A `Host`
you supply must be idle, and it moves to that loop before its first network operation. If your
code feeds bytes itself, install connectors instead.

`tcp::listen`, `tcp::clear_keyed::listen`, and `tcp::noise::listen` return the same
`tcp::Server`. Its `locator()` and `uri()` report what partners dial, and a
`noise-tcp` locator includes both the durable key and the direct address.

- `ListenerIdentity::Seed` preserves a keyed identity across restarts.
- `ListenerIdentity::Host` shares an existing Host and its session directory.
- `relay::clear_keyed::listen` and `relay::noise::listen` return `relay::Server` over
  the same loop-owned lifecycle. Their locator carries the rendezvous route
  instead of a direct socket address.

`tcp::ListenOptions` selects the Host identity and the dialable
`advertised_host` that a wildcard bind requires.

## Sessions and actors

A `Session` can fetch, publish, spawn, send, tell, and enliven (turn a sturdyref back into a live
reference).

- `send` returns a `RemotePromise`, which can be the target of another send before it settles
  (promise pipelining, which saves a round trip). Pipelining and indexing into the result work for
  remote answers. Local answers must be awaited.
- A send is checked and queued when you call it, and awaiting it gives the
  result. `RemotePromise::into_admitted` reports a refused send at once, before
  the application publishes anything that depends on it.
- `RemotePromise::retain()` returns an owned `Ref` to the answer. Retain before
  suspending when an argument must survive dropping or awaiting the original
  call handle. The reference releases its occurrence on final drop. Before
  starting dependent work, `retain_for(&host)` also rejects a promise from
  another Host.
- `caretaker` creates a revocable forwarder. `attenuate` restricts a reference
  to selected methods.
- Local sends, tells, and proxy forwarding run through the Host. A `tell` is a send that
  expects no reply.
- `Session::resolve` accepts an object or a promise through the same opaque
  reference, so callers need not inspect reference kinds. The wire-level
  `Session::listen` follows the promise rules of the CapTP version in use.
- A `tell` has no answer to break, so a told behavior that returns an error or
  panics leaves one `tell.behavior` record for the Host that ran it, which
  `Host::take_failures` returns. `defer_turn_if_answer` gives a told behavior no
  resolver, so a task it starts must report its own failure.
- A refused `tell` never shows up as the error of a later, unrelated call.
  Cancelling the session that started a local call may close that call before
  its answer arrives.

`Session::spawn` and `Host::spawn` return a `Ref` that owns the actor's local
root: dropping the last clone queues its release, independently of distributed
GC. An actor a partner still holds stays alive until the partner drops it.

### Hosting sessions

Each transport module's `listen` and `Server::accept` provide the hosting side.
An accepted session delivers incoming calls once you serve it:

1. Publish whatever that session should answer.
2. Call `session.serve()`, then spawn the returned future or await it to
   observe the close.

Until then, the partner's first message waits. Actor
behaviors are ordinary Rust closures, and a panic in one breaks the answer
instead of unwinding through C.

A session can also run over a byte channel the application opened itself, such
as a WebSocket a page opened. `Session::accept_over` takes the accepting half
on a `Host`, `Session::dial_over` takes the dialing half, and both work over
anything that reads and writes bytes. The keyed handshake has the same time
limit as a transport's own listen and dial.

### Sharing a Host

Several sessions can share a `Host` through `RuntimeConfig::providers([provider]).adopt_host(host)`
and the listener's `ListenerIdentity::Host(host)` option. The shared Host has one identity and
handles handoffs, where a peer introduces an object hosted by a third peer. Use
`send_redeeming` when you also need the session to that third peer, returned as `via`.

`Host::application_state` shares one typed Rust value across all handles of a
Host and adds no protocol state or lifecycle hook.

- Stored data must not own that Host or its sessions, because that forms a
  reference cycle.
- Recursive initialization of the same type returns an error, and an unwinding
  initializer leaves that type available for retry.
- `same_host` compares the shared owner, independently of durable-key equality.

### Inside a behavior

`current_session()` returns the session that delivered the current call, including a session
reached through a handoff, and the session whose turn an in-Host forwarder such as a Loam endpoint
continued across a local hop. Keep the returned view to send replies. It returns `None` outside a
callback and for work the application itself originated. A local call can carry a session too, so
a `Some` does not prove the caller is remote.

`Host::defer_turn` returns a resolver so a behavior can reply later.

- Dropping the resolver before settling it schedules a broken answer, so the caller never waits for
  an answer whose owner is gone. Cleanup also succeeds if session shutdown already retired that
  answer.
- Fulfilling or breaking a resolver that was already used is refused.
- `Resolver::fulfill_value` can reply with capabilities hosted on the owning thread, and
  prepares the handoff for capabilities hosted by other peers. If preparation fails, the resolver
  stays available for retry.
- `fulfill` replies with plain data only.

### Durable names

`Host::publish_durable` draws fresh entropy. Applications that retain a durable
registry use `Host::publish_durable_with_entropy` to restore a publication from
its original entropy, and the Host refuses collisions with live publications.
The application owns stored identity, revocation records, and restoring the same
behavior under the same name. Removing a publication releases its name, so never
reuse retained entropy for a different behavior. Publication factories run once and may move
owned state into their behavior.

### Observing and releasing

`Session::closed().await` waits for the session to end without closing it or taking over serving.
Every waiter, even one that arrives after the end, gets the same result, and cancelling one leaves
the connection running. `Session::partner_abort` returns the `PartnerAbort` the partner sent before
ending the session, or `None`, and stays readable after close.

`Host::enliven`, `Host::enliven_for_version` and `Host::fetch_at` refuse with
`ErrorKind::WouldBlock`, committing nothing. This happens while another plan's staged dial serves the same peer or a session reaching the peer is still handshaking, finishing, or cancelling. A retry
succeeds once that dial settles or that session opens or ends.

They can make a Runtime's first
network operation. Each returns its own reference, even on a cache hit.
Dropping the last copy releases the application's hold, even when the session
has not opted into GC. Releasing it explicitly also works, and then the drop
does nothing.

To give a reference back early, call `session.release(&reference)` or,
after the session closes, `host.release(&reference)`. A refusal leaves the
reference available for retry. A completed release spends every clone,
even if the Host reports a later error.

When captured work must survive release of the original,
`reference.retain_for(&host)` returns an independently owned occurrence that
releases on final drop. It refuses foreign, released, or closed-Host inputs.

`promise.with_owned_outcome()` gives every capability in that reply final-drop
cleanup, including references nested in copied values. It applies even when
`Host::set_release_on_drop(false)` leaves raw Session replies under manual
release. Generated Rust calls choose owned outcomes before observation, so
references are released when replies are discarded or decoding fails.

Until you observe a reply, the binding owns it. A reply evicted unobserved, an
abandoned handle, or a cancelled observation releases every capability in that
reply, even under manual release. A raw reply you have observed keeps the
release policy sampled when the call started, so under manual release you
release it yourself.
`Session::fetch` and `Session::enliven` follow the same rule: a rejected reply
or cancelled lookup cleans up, and an accepted capability follows the Host
policy sampled when the lookup started.

`Host::reference_session` retains an owned handle to a capability's live
exporter.

- `Session::relinquish` gives up that handle, and waits for the close only
  when it was the last owner of a connection the application opened. A dial the Host adopted
  stays live independently of application handles.
- `Session::borrowed` produces a view that does not keep the connection open,
  so one feature can retire its views without closing a connection another
  feature or the Host still owns.
- `Session::close` closes the named connection regardless of other handles.

## Features

| Feature | Adds | Default |
| --- | --- | --- |
| `tcp` | Blocking TCP netlayer handles. | yes |
| `inproc` | Blocking in-process netlayer handles. | yes |
| `onion` | Tor transport through a Tor daemon you run, and raw frame handles. With `async`, also adds `onion::Server` and Session dial and listen helpers. | no |
| `loam` | Durable shared resources on the Host, stored in SQLite, LMDB, memory, or the browser. It implies `async`. | no |
| `async` | Tokio `Session`, `Host`, and managed `Runtime`. | no |
| `iroh` | Encrypted iroh transport and `iroh::Server`. It implies `async`. | no |
| `relay` | `clear-keyed-relay`/`noise-relay` provider package and managed listeners. It implies `async`. | no |
| `webrtc` | WebRTC provider with application signaling, and the raw readiness and try-I/O ABI. It implies `async`. | no |

The core value and locator types are always available, including
`tcp::locator`, `tcp::clear_keyed::locator`, `tcp::noise::locator`, and
`tcp::address_designator`. Constructing a TCP locator does not enable socket
I/O. The `tcp` feature supplies the `tcp`, `clear-keyed-tcp`, and `noise-tcp` provider
package and the blocking TCP handles. [Choosing a transport](https://glowcap.org/transports/choosing/)
compares them.

`onion` needs a running Tor daemon. glowcap does not start, supervise, or
configure one, so `Config` names where an existing daemon listens. With
`async,onion`, `onion::listen` and `onion::connect` compose that provider into
the generic driver and yield ordinary Sessions. `onion::Netlayer` remains the
raw frame handle. The [onion page](https://glowcap.org/transports/onion/) explains what Tor proves.

The crate's own check, `zig build rust-test`, uses a fake daemon. The
[stability page](https://glowcap.org/stability/) records the on-demand checks that cross live Tor.

The `iroh` and `webrtc` features link each transport's own shared library,
which the C SDK download includes. For [iroh](https://glowcap.org/transports/iroh/), construct a
`Runtime` with an iroh provider and use its `connect` method. A TCP-only build
links no iroh provider.

If you manage a `DriverLoop` yourself, use `netlayer.install(&driver).await`
to hand it an `iroh::Netlayer`. The driver takes over the endpoint's readiness
queue. To dial a separate byte stream, create another endpoint and call
`connect_owned` on it.

For [WebRTC](https://glowcap.org/transports/webrtc/), implement `webrtc::SignalingAuthority`
to carry the offer, the answer, and each ICE candidate, build a `Runtime` with
`webrtc::provider(signaling, config)`, and connect to a `webrtc::locator`. Each
signaling call names its `webrtc::Target`: the dialed peer, and the session
that introduced it when the dial follows a handed-over reference.

To accept offers, `webrtc::listen(signaling, config, options)` returns a
`webrtc::Server`. Hand each inbound offer to its `provide_offer` with the
offerer's designator. The library answers through the signaling object's `answer`,
and `accept` yields the keyed session, which names the offerer. A listening
Host dials too: build a `Runtime` with no providers that adopts
`server.host()`. Drive
the `Runtime` from a tokio `LocalSet`, because the signaling callbacks run on the
thread that steps the loop. A dial whose answer never arrives fails at the
handshake deadline, and failed signaling ends the dial at the driver's
next step.

The wire codec belongs to the host. `Host::with_codec(Codec::Capnp)?` creates a
host whose sessions negotiate Cap'n Proto. The default is Syrup.

### Closing a server

- `Server::close()` on each transport module stops the listener accepting new connections
  and preserves sessions already returned by `accept`.
- `server.host().close(PendingWork::Cancel).await` shuts the server down for
  good. It releases those sessions, joins the driver loop, and releases the endpoint.
- A `Stream` you own directly closes with its own `close().await`.

## Browser and Wasm

The base binding supports `wasm32-unknown-unknown` with default features disabled.
The published crate downloads its version's WebAssembly libraries automatically, using the
same verified cache as the desktop SDK. No Zig toolchain is needed.

```toml
[dependencies]
glowcap = { version = "0.1.10", default-features = false, features = ["browser"] }
```

Install the Rust target with `rustup target add wasm32-unknown-unknown`, then
build with `cargo build --target wasm32-unknown-unknown`. Your application
chooses its browser executor and JavaScript packaging. Add `loam` to the
features for IndexedDB storage.

Set `GLOWCAP_LIB_DIR` to an extracted archive's `lib/` directory to use a local copy. In a source
checkout, `zig build gen-rust-wasm-layouts` prepares the libraries under
`zig-out/wasm/lib`. Layout and archive fingerprint checks stay enabled.

With `async`, the same Host, Session, reference, and vow machinery runs on a
Tokio `LocalSet` polled by a browser executor. Driver providers and socket
features are excluded from this target.

- Use `RuntimeConfig::connectors` and `Session::dial_over` / `accept_over` for
  byte channels the application owns.
- Browser entropy comes from Web Crypto.
- Browser timers are cancelled when their futures are dropped.
- Host and Session close use one monotonic clock domain.
- Default Wasm contexts route Host allocations through Rust's global allocator.

### Channels

Use a `Channel` when your code opens the connection itself, such as a WebSocket. `Channel::stream`
carries a byte stream. `Channel::packets` carries whole messages and closes with an explicit
`ChannelClose`. For packets, Rust keeps each received message whole and lends outgoing frames to
the write instead of copying them. An accepted channel carries the transport's reading of the
peer's address and key, and can carry proof that the channel was verified.

After a channel is transferred to the Host, the Host owns closing it:

- Session release, `closed()`, and the first `serve()` observation wait for
  the channel to finish closing, even if an earlier close observer is cancelled.
- If closing the channel fails, the session's observers receive the error. A
  `Host::close` that was waiting for the channel returns it after releasing
  everything. Otherwise `take_failures()` lists it, and the Host closes clean.
  Unrelated sessions keep running.
- `serve()` reports a previously retained outbound failure instead of clean
  EOF.
- When the partner ends the channel or it fails, `serve()` fails if the Host
  then discards input or output. After a finishing close only discarded output counts, and after a
  cancelling close neither does. When something else failed first, `serve()`
  reports that error and keeps the discard in its `secondary_errors()`.
- A browser channel that fails still delivers the messages it received first.
- When the Host itself ends the session, as one without memory for its input
  does, `serve()` reports that failure first, and what the channel did after it
  in `secondary_errors()`.
- A read that fails after you asked for a close matters only if the Host
  discards output for it, and is then the result of that close. The close's
  own last frame and reference releases do not count. Otherwise the close is
  clean, unless a write it had begun fails or misses the close deadline.
- A Host action drain that fails, as one short of memory does, is the Host's
  failure. `take_failures()` lists it once, no session reports it, and the Host
  tries again every 250 ms. An open session keeps its output and waits. One
  that has ended closes with a timeout if the Host still cannot deliver its
  close after 5 seconds. `Host::close` waits until a drain works.
- Attached storage that fails to advance is listed and tried again the same way,
  while the Host's other work goes on. A caller waiting on that storage gets
  the error.
- `take_failures()` also lists an action that fails, a reference the Host
  refuses to release for good, a connector or dial task that panics, a finished
  storage job the Host refuses, and the failure of a session the Host dialed
  for itself. None of them fails another call or `Host::close`.
- A reference the Host has no memory to release yet is not listed. The Host
  tries it again every 250 ms, and its other work goes on.
- Input the Host has no memory to take does not end its session. The session
  reads nothing more and offers the same bytes every 250 ms, until the Host
  takes them or the session closes.
- Input the Host refuses for good, such as a malformed frame, ends the session
  with an `ErrorKind::Session` error whose abort names the cause. Input read
  after a session has ended is dropped.
- A stream that ends inside a frame fails the session, and the error's abort
  names `TruncatedFrame`. An unfinished handshake returns the same error. After
  a close, the partial frame counts for nothing.
- Dropping the session or its handshake abandons what was not read or written,
  and that is no failure. To have queued output delivered, close with
  `PendingWork::Finish`. Dropping the `serve()` future only stops watching.
- When the partner ends its stream, the session writes what the Host already
  queued before it closes the channel. `serve()` fails if a write fails, or
  with a timeout if frames are still unread at the close deadline.
- A refused channel or handshake closes the transferred channel before
  returning its error. Cancelling an unfinished handshake abandons its
  channel.
- Host shutdown interrupts handshakes waiting for a transport to open.
  Established sessions retain their terminal-frame drain before physical
  retirement.

### Browser transports

The `browser` feature supplies `browser::open_websocket`, `websocket`, and
`data_channel`.

- WebSocket reads transfer owned chunks. Incremental writes use
  `Channel::byte_chunks` to keep the send buffer within its waterline.
- Reliable, ordered RTCDataChannels preserve bounded messages and use their
  drain event.
- Both adapters bound queued bytes and message count before copying an incoming
  ArrayBuffer into Wasm, the one incoming copy. Outgoing sends borrow the
  managed frame through a synchronous browser call.
- Closing retains a failure, waits for the browser close event or the shared
  deadline, then unregisters callbacks.

`browser::relay::connector()` composes clear-keyed-relay and noise-relay from their
locator-carried rendezvous hints. `dial_url` validates and renders the route
without opening a socket. `accept` holds one registration for the supplied Host
identity, then accepts a paired caller within its finite budget. The application
opens a replacement registration after each accept and advertises reachable routes. The relay supplies no key
proof, and the linked Host runs Noise for the sealed profile.

`browser::RtcPeer` owns the peer connection, one reliable ordered `ocapn` data
channel, and bounded SDP and ICE work. Supply the ICE configuration and carry its
signaling through an application-authenticated route. The browser checks the SDP
fingerprint during DTLS. The application must authenticate the association
between that SDP and the expected key before supplying Session identity proof.

- `into_channel` joins accepted signaling work and transfers the entire close
  barrier. An established data channel finishes closing before its parent peer
  connection closes.
- The Host keeps owning SDP transitions whose observers are dropped. Browser
  events record state and wake its task, and a DOM callback spawns no Tokio
  work.
- Host shutdown cancels browser promise observations and waits for their
  callbacks to retire, even when the browser leaves the original WebRTC
  operation unfinished.

## Persistent resources

Enable the optional `loam` feature for `loam::{Store, Attachment, Content, Policy}`.
[Loam](https://glowcap.org/loam/) is glowcap's storage layer for durable shared resources. On
desktop and server targets the feature links Loam and its SQLite, LMDB, and in-memory storage
backends, and reuses `Host`, `Ref`, and Session.

- Your startup code opens a Store and attaches its content to a Host. Opening,
  creation, and privileged restoration are blocking startup operations.
- Host progress runs on a Tokio `LocalSet`. The binding schedules each storage
  job there and runs its I/O on the blocking executor.
- Contexts survive until detach succeeds, and a cancelled observer retains its
  work until physical retirement.
- Host close retires quiescent attachments. Close the Store after its borrows
  finish.

The [lifecycle guide](https://github.com/glowcap-org/glowcap/blob/main/docs/loam/c-and-rust.md)
describes create, share, edit, restart, reopen, receipt calls, and indeterminate creation recovery.
It also covers graph and owner views. `Resource::encode` is trusted local metadata, not an
invokable capability. The same feature uses
[IndexedDB in the browser](https://github.com/glowcap-org/glowcap/blob/main/docs/loam/browser.md)
when compiled for Wasm.

## Learn more

- [API reference](https://docs.rs/glowcap/latest/glowcap/): types, methods, and feature flags.
- [Rust guide](https://glowcap.org/bindings/rust/): the round trip, listening, async, and actors.
- [Choosing a transport](https://glowcap.org/transports/choosing/), and the pages for
  [iroh](https://glowcap.org/transports/iroh/), [WebRTC](https://glowcap.org/transports/webrtc/),
  [Tor](https://glowcap.org/transports/onion/), and [relays](https://glowcap.org/relay/).
- [The API every binding shares](https://github.com/glowcap-org/glowcap/blob/main/bindings/README.md),
  and the [repository](https://github.com/glowcap-org/glowcap) for the C libraries and the other
  bindings.

glowcap is built with AI coding assistants. The maintainer directs the work and is answerable for
what lands, as [How glowcap is built](https://github.com/glowcap-org/glowcap/blob/main/PROVENANCE.md)
explains.
