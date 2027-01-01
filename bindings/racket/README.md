# glowcap for Racket

Use the `glowcap` package to call [OCapN](https://glowcap.org/protocol/) objects,
host your own, and pass references between peers. glowcap's C libraries
handle the protocol, with Racket threads and ports handling execution and I/O. The
[Racket guide](https://glowcap.org/bindings/racket/) walks through the round trip, listening, and
the Goblins-style actor API. Terms such as locator and sturdyref are defined in the
[glossary](https://github.com/glowcap-org/glowcap/blob/main/docs/capabilities.md#glossary).

## Install

```sh
raco pkg install glowcap
```

The package installs the `glowcap` collection. On first load, it downloads
matching C libraries from its
[GitHub release](https://github.com/glowcap-org/glowcap/releases) and verifies
them against its checksum file. Automatic downloads need `curl`, GNU or BSD
`tar`, and `sha256sum` or `shasum` on `PATH`. Set `GLOWCAP_LIB_DIR` to an extracted C SDK's `lib/`
directory to use a local copy. In a checkout of the repository, run `zig build`
and `require` the modules from `bindings/racket/` by relative path instead.

## A first session

Start the [greeter server](#run-the-greeter-server) in another terminal.
In the address it prints, copy everything between `ocapn://` and
`.noise-tcp` into `peer-key`. Copy it again if you restart the server.
It generates a fresh identity each time.

Save the client as `client.rkt` and run
`racket client.rkt`. It connects to `127.0.0.1:9099` over encrypted TCP
and asks the server to greet `world`.

```racket
#lang racket/base

(require glowcap/glowcap
         glowcap/glowcap-tcp)

(define peer-key "<128 lowercase hex characters from the server>")
(define runtime (open-runtime #:providers (list (tcp-provider))))
(define session (runtime-connect runtime (noise-tcp-locator peer-key "127.0.0.1" 9099)))
(define greeter (session-fetch session "greeter"))
(printf "~a\n" (session-send session greeter 'greet "world"))
(session-close! session)
(runtime-close! runtime)
```

### Run the greeter server

Save this as `server.rkt` and run `racket server.rkt` in another terminal.

```racket
#lang racket/base

(require glowcap/glowcap
         glowcap/glowcap-tcp)

(define server (listen-noise-tcp "127.0.0.1" 9099))
(host-publish (server-host server) "greeter"
  (methods [(greet who) (format "Hello, ~a" who)]))
(printf "~a\n" (server-uri server))
(flush-output)
(let loop ()
  (define session (accept server))
  (with-handlers ([exn:fail?
                   (lambda (error)
                     (eprintf "session failed: ~a\n" (exn-message error)))])
    (dynamic-wind
      void
      (lambda () (session-serve session))
      (lambda () (session-close! session))))
  (loop))
```

A partner can end its stream and keep reading. A session whose bytes Racket reads
itself, over a registered connector, then writes everything it still owes before
it closes. `session-serve` returns once that is written. It raises if a write
fails, or if the partner does not read the rest within five seconds.

A `session-serve` that fails, over an answer with no wire form for example, lets its
transport go without writing anything more. If a finishing close still owed the partner
output, the loss is a consequence of that failure.

On the same kind of session, a read that fails during a finishing close is that
close's error only when it loses output the partner was owed. A close that cancels, or
whose grace period ran out, ignores the failed read, and raises only if a write it had
begun fails or misses the close deadline.

When the library ends a session for a failure of its own, `session-serve` and
`session-close!` raise that failure. A stream that stops inside a frame is one, named
`TruncatedFrame`. A transport that then fails, or a close that then misses its deadline,
is a consequence of it. `host-close!` raises the failure of a session that it ends, unless
the Host dialed that session for itself.

When the library runs out of memory while it hands out a Host's work, the Host tries
again every quarter second for as long as it lives, and `host-take-failures!` returns
one `host.drain` record. Open sessions wait and raise nothing, and a session that is
already ending has five seconds before it raises a timed-out close. Input the Host has no
memory for waits the same way. The session reads nothing more until the Host takes it.

An action that fails is one `host.action` record. If it carried the answer to a call,
that call fails with the same error. A session the Host dialed for itself is such an
action too, so its failure is recorded there and does not fail the Host. A release the
library refuses for good is one `host.release` record, and one it had no memory for is
tried again every quarter second. No verb raises a failed action or release as its own
failure.

`session-serve` raises when its session ends in failure. Catching that inside
the loop keeps the server accepting the next session.

`glowcap.rkt` provides sessions, hosts, values, locators, and the actor API.
Its actor vocabulary follows Racket and Goblins style: `spawn`, `$`, `<-`,
`on`, `bcom`, and `methods`.

- `host-publish-durable` publishes a behavior under a durable swiss number, the
  secret name a peer uses to fetch it later. The optional second argument is
  retained entropy, and the same bytes restore the same name on a Host
  reconstructed from the same seed.
- `session-wait-closed` waits for the session to end without closing it or
  starting `session-serve`. Breaking the waiting thread leaves the session
  running.

## Modules

| Module | Purpose |
| --- | --- |
| [`glowcap/glowcap`](https://github.com/glowcap-org/glowcap/blob/main/bindings/racket/glowcap.rkt) | Sessions, hosts, actors, locators, and values. |
| [`glowcap/glowcap-iroh`](https://github.com/glowcap-org/glowcap/blob/main/bindings/racket/glowcap-iroh.rkt) | Encrypted QUIC connections and `listen-iroh`. |
| [`glowcap/glowcap-webrtc`](https://github.com/glowcap-org/glowcap/blob/main/bindings/racket/glowcap-webrtc.rkt) | WebRTC dial and listen with signaling you supply. |
| [`glowcap/glowcap-onion`](https://github.com/glowcap-org/glowcap/blob/main/bindings/racket/glowcap-onion.rkt) | Tor connections through a daemon you run, with `listen-onion` and `connect-onion`. |
| [`glowcap/glowcap-relay`](https://github.com/glowcap-org/glowcap/blob/main/bindings/racket/glowcap-relay.rkt) | Keyed and Noise relay connections and listeners. |
| [`glowcap/glowcap-tcp`](https://github.com/glowcap-org/glowcap/blob/main/bindings/racket/glowcap-tcp.rkt) | Noise, keyed, and plain TCP connections and listeners. |
| [`glowcap/glowcap-inproc`](https://github.com/glowcap-org/glowcap/blob/main/bindings/racket/glowcap-inproc.rkt) | In-process connections. |

WebRTC needs signaling you supply with `make-webrtc-signaling`, to carry each
exchange's offer, answer, and candidates. `webrtc-provider` dials a `webrtc`
locator and `listen-webrtc` answers inbound offers. Each signaling procedure
takes the exchange id first. The calls that open a route also take a
`webrtc-target` naming the peer and the session that introduced it.

The wire codec is chosen for a host. `open-runtime` and every listener accept
`#:codec`. The default is `'syrup`, and both peers must agree before using
`'capnp`. Goblins interop uses CapTP 1.0 over Syrup.

A `clear-keyed-relay` locator names a peer that opens no socket of its own. A relay
server holds its inbound connections under the peer's key. Install the provider with
`(relay-provider #:relay-url url)`. A locator's `rendezvous-relay` hint names
the route, and a locator without one goes through the configured URL. On a
`wss` route the provider verifies the relay against its `#:trust-pem` or the
system store. `runtime-connect` refuses a relay locator when no provider is installed.

`listen-clear-keyed-relay` and `listen-noise-relay` register the Host's durable key
and return the same server shape as the TCP listeners. `server-uri` renders the
relay route partners use, and `accept` yields ordinary sessions. They take the
TCP listeners' `#:seed`, `#:host`, `#:codec`, `#:captp-version`, and
`#:features` with the same meaning, plus `#:trust-pem` for the relay's
certificate. They also take `#:options`, with the refusal rule under
[The driver loop](#the-driver-loop).

## The driver loop

Provider-backed `runtime-connect` and `listen` calls use glowcap's driver
loop. This C library event loop owns the sockets and moves bytes for every
accepted session. One Racket green thread waits for work, then steps the loop.

- A bare `iroh`, `noise-tcp`, `clear-keyed-tcp`, `tcp`, or routed relay dial creates
  one loop per connection. `listen` binds the loop's listener, and a dial that
  shares a loop-backed server's Host runs on that same loop.
- `(tcp-provider)` registers `noise-tcp` alone. Plain `tcp` and `clear-keyed-tcp` send
  cleartext with no peer proof, so each is an explicit opt-in:
  `(make-tcp-config #:profiles (list TCP-PROFILE-TCP TCP-PROFILE-CLEAR-KEYED-TCP))`.
  A runtime without a locator's profile refuses the dial with
  `ERR-INVALID-ARGUMENT` and the transport-unavailable cause, so branch on
  `(route-failure-from-cause (exn:fail:glowcap-cause e))`. An empty list is
  refused with `ERR-INVALID-ARGUMENT` when the provider installs. The listen
  helpers register exactly their own profile and take `#:stream`.
- A supplied Host moves into the loop in one step, keeping its identity and
  capabilities.
- A byte-fed dial needs a connector registered on the Host. That connector is
  also the only byte-fed path a later handoff redeem can use.

`open-runtime` takes `#:seed`, `#:profile`, `#:codec`, `#:captp-version`,
`#:features`, and `#:local-turn-budget` to configure the Host it creates.
`#:adopt-host` transfers an existing Host into the Runtime instead and refuses
all of those options, even if their values match. `runtime-close!` then shuts that
Host down and waits.

`listen`, `listen-clear-keyed-tcp`, and `listen-noise-tcp` return the same kind of
server. `server-locator` is its canonical locator, `server-uri` renders that
locator as text, and `server-port` returns the port the provider bound.

- Pass `#:seed` to keep a keyed identity across restarts, or `#:host` to have
  a supplied Host own the same loop. Passing both is refused.
- `#:codec`, `#:captp-version`, and `#:features` set the profile of a newly
  created Host. Left out, a listener uses the supplied Host's profile or the
  generated default. A value that conflicts with a supplied Host's profile is
  refused.
- `listen-iroh` and `listen-onion` take the same three keywords with the same
  rule.
- Every listener takes `#:options`, but only the TCP package defines any. The
  iroh, onion, and relay providers refuse anything but an empty value when the
  listener opens.

## Killing or breaking a thread

You can kill or break a thread that is using a Host, a session, or a server, at
any point. The Host stays usable, and another thread that waits on it or drives
it finishes what the ended thread left. Three things end with a killed thread:

- A session whose bytes Racket reads itself, over a registered connector, ends
  when the thread reading it is killed. A break leaves that session running, and
  so does killing a thread that waits on a driver-loop session.
- A session still opening over a connector closes with its Host if the thread
  opening it is killed.
- A listener that had started, or was about to start, does not run again. Every
  thread waiting on that Host wakes and checks what it waits for. If only the rest
  of that listener would have produced it, the thread keeps waiting.

You can also break a listener that blocks. The break reaches the thread running
it, and the listeners behind it still run.

## Hosted behavior rules

A method you publish on a Host runs on the thread that drives that Host, and no
other Racket thread runs until it returns. It must not block on anything another
thread would have to do. Return a value, `bcom`, or a forward. Hand longer work to
another thread and settle it through an eventual send (`<-`). A thread that a
behavior starts can use the Host and can be broken like any other.

`runtime-host` and `session-host` return the Host behind a runtime or session,
which also runs actors with no session. `host-spawn` returns an owned
reference, `host-send` waits for the answer, and `host-tell` queues a
notification. `host-send-promise` returns the vow without waiting, and
`host-await` waits for it.

`host-enliven` and `host-fetch-at` reach a capability without naming a session. They raise an
`exn:fail:glowcap` whose code is `WOULD-BLOCK`, committing nothing, while another plan's staged dial serves the same peer or a session reaching the peer is still handshaking, finishing, or cancelling. A retry succeeds once that dial settles or that session opens or ends.

Inside a behavior, `host-spawn`, `host-tell`, and
`host-send-promise` join its turn. A call that can wait for another thread or a
partner raises `ERR-INVALID-ARGUMENT` before it starts anything, even when its
answer is ready. That covers `host-send`, `session-send`, `session-await`,
`session-resolve`, `accept`, `runtime-connect`, `connect-onion`, and every raw
netlayer call that waits. It also covers opening a server, an iroh endpoint, or a
runtime with `#:providers`. The same holds in a behavior reached through a caretaker.
A behavior that needs an answer defers its turn instead.

`session-close!` and `host-close!` do not wait there. Inside a behavior they record
the close and return, and the close runs after the turn.

`webrtc-server-provide-offer!` and `webrtc-server-fail-exchange!` are not refused.
They wait only for the WebRTC library, so a behavior that carries signaling may call
them, and every Racket thread is held up until they return.

An actor of your own that you call with `session-send` from outside any behavior
runs on your thread as an ordinary call. It may wait, and other threads keep running.

A behavior may also call `host-spawn`, `host-tell`, and `host-send-promise` on
another Host. That work runs for the next thread that waits on or calls that Host.
If another thread is using that Host at the time, the call raises `WOULD-BLOCK` and
has done nothing. Hand the call to another thread when it must not be refused.

`(break-far-vows! (session-vat s) message)` breaks every vow still waiting on
the partner and keeps the session open. Driver-owned sessions refuse this
operation. `session-partner-abort` returns the `partner-abort` the partner sent
before ending the session, or `#f`, and stays readable after close. If the abort could not
be read when its session was released, the Host keeps one `host.release` record and
`session-partner-abort` raises that error.

`(host-retain-reference host vow)` keeps a far call's answer as a reference across `session-await`.
`host-retain-reference` returns an independent occurrence of a held reference.
Releasing the source leaves that occurrence usable. `session-resolve` returns an
owned reference for a live object without wire traffic, or waits for a promise's
settled value. Retained and resolved references receive finalizer cleanup even
when Session GC is off.

Use `host-release-reference!` or `session-release!` for deterministic release.
If the Host refuses the release, the call raises and you still own the reference.
For example, a different Host raises `ERR-NOT-FOUND`. You can still release
the reference on its original Host.

For a deferred reply obtained with `host-defer-turn`, use `resolver-fulfill!`
or `resolver-break!` once the worker completes. A fulfilled value may contain
capabilities held by the Host. Run these operations outside the hosted
callback. `host-defer-turn-if-answer` returns a resolver for calls and `#f` for
tells. A tell has no reply waiting on it, so the worker must keep itself alive.

If the worker gives up, use `resolver-abandon!`, which breaks a live answer and
also succeeds when its calling session has already retired the answer. It is a
release, so a refusal raises nothing and follows the `host.release` rule above.

## Limits

An existing Goblins program needs glowcap's module names and Host wiring even
though the actor API uses the same words (`spawn`, `$`, `<-`).

- An inner actor state change is not rolled back when an outer actor later
  fails.
- Local time travel rewinds actor state to an earlier snapshot. It is
  available only on the TCP and onion listeners, through the listener's
  `#:time-travel?` policy. Dialing sessions, iroh, and the relay listeners do
  not expose it.
- `listen` and `listen-clear-keyed-tcp` accept connections under the driver loop's
  limits.
- A wildcard bind requires `#:advertised-host`, the name or address partners
  dial.

## Learn more

- [Racket guide](https://glowcap.org/bindings/racket/): the round trip, listening, actors, and async.
- [Choosing a transport](https://glowcap.org/transports/choosing/), and the pages for
  [iroh](https://glowcap.org/transports/iroh/), [WebRTC](https://glowcap.org/transports/webrtc/),
  [Tor](https://glowcap.org/transports/onion/), and [relays](https://glowcap.org/relay/).
- [The API every binding shares](https://github.com/glowcap-org/glowcap/blob/main/bindings/README.md),
  and the [repository](https://github.com/glowcap-org/glowcap) for the C libraries and the other
  bindings.

glowcap is built with AI coding assistants. The maintainer directs the work and is answerable for
what lands, as [How glowcap is built](https://github.com/glowcap-org/glowcap/blob/main/PROVENANCE.md)
explains.
