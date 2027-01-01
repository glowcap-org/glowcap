# glowcap for Python

Use the `glowcap` package to call [OCapN](https://glowcap.org/protocol/) objects,
host your own, and pass references between peers. It runs on 64-bit Unix with
CPython, using `ctypes`, `asyncio`, and the standard library. glowcap's C
libraries handle the protocol. Its
[package metadata](https://github.com/glowcap-org/glowcap/blob/main/bindings/python/pyproject.toml)
declares the minimum Python version. The
[Python guide](https://glowcap.org/bindings/python/) walks through the round trip, listening, and
actors. Terms such as locator, vat, and sturdyref are defined in the
[glossary](https://github.com/glowcap-org/glowcap/blob/main/docs/capabilities.md#glossary).

## Install

```sh
python -m pip install glowcap
```

On first import, the package downloads matching C libraries from its
[GitHub release](https://github.com/glowcap-org/glowcap/releases) and verifies
them against its checksum file. Set
`GLOWCAP_LIB_DIR` to an extracted C SDK's `lib/` directory to use a local copy.
In a source checkout, run `zig build` and make its package importable:

```sh
export PYTHONPATH="$PWD/bindings/python${PYTHONPATH:+:$PYTHONPATH}"
```

## A first session

Start the [greeter server](#run-the-greeter-server) in another terminal.
In the address it prints, copy everything between `ocapn://` and
`.noise-tcp` into `peer_key`. Copy it again if you restart the server.
It generates a fresh identity each time.

Save the client as `client.py` and run
`python client.py`. It connects to `127.0.0.1:9099` over encrypted TCP
and asks the server to greet `world`.

```python
import asyncio

from glowcap import Runtime, tcp, VowBroken


async def main():
    peer_key = "<128 lowercase hex characters from the server>"
    async with Runtime.open(providers=[tcp.provider()]) as runtime:
        async with await runtime.connect(tcp.noise.locator(peer_key, "127.0.0.1", 9099)) as session:
            greeter = await session.fetch("greeter")
            try:
                print(await session.send(greeter, "greet", ["world"]))
            except VowBroken as reason:
                print(f"the greeter refused: {reason}")


asyncio.run(main())
```

- `fetch` and `send` start the inbound loop when first used, so a client that
  only makes calls does not need `session.serve()`.
- `await session.closed()` waits for the session to end without closing it or
  starting that loop. Cancelling the waiter leaves the session running.
- `Host.publish_durable(behavior, entropy=None)` publishes `behavior` under a
  durable swiss number, the secret name a peer uses to fetch it later. Pass the
  same entropy to a Host reconstructed from the same seed to restore that name.

### Run the greeter server

Save this as `server.py` and run `python server.py` in another terminal.

```python
import asyncio

from glowcap import Argument, GlowcapError, tcp


def greet(verb: str | None, args: list[Argument]) -> str:
    if verb != "greet" or len(args) != 1 or not isinstance(args[0], str):
        raise ValueError("expected greet with one string")
    return f"Hello, {args[0]}"


async def main():
    async with await tcp.noise.listen("127.0.0.1", 9099) as server:
        server.host.publish("greeter", greet)
        print(server.uri, flush=True)
        async for accepted in server:
            try:
                async with accepted as session:
                    await session.serve()
            except GlowcapError as error:
                print(f"session failed: {error}", flush=True)


asyncio.run(main())
```

`serve` raises when its session ends in failure. Catching it inside the loop
keeps the server accepting the next one.

When a partner on a byte channel you supply ends its stream, `serve` writes the
replies and tells already queued for it before closing the channel. It raises if
a write fails or the partner stops reading. An async behavior still running then
loses its answer.

A read that fails ends the session, and `serve` raises that error with whatever
the Host then discarded in its `secondary`. Once you, your Host, or the partner's
abort has closed the session, a failed read counts only if the Host discards
output the partner was still owed. Otherwise the close is clean, unless a write
already begun fails or misses the close deadline.

When the Host finds the failure itself, such as a malformed or oversized
message, no memory for input it held, or a stream that stopped inside a message,
`serve` raises a `GlowcapError` with the code `ERR_SESSION` whose `abort` names
the cause.

Cancelling `serve` on a byte channel closes the connection at once and drops
what was still queued, which is no failure. To deliver it, close the session
with `PendingWork.FINISH` and let `serve` run until that close returns. If you
cancel `serve` first, the close raises a `GlowcapError` whose `abort` names
`QueuedOutputDiscarded` when output was lost.

A Host that runs out of memory while running its queued work keeps that work and
tries again every 250 ms. `host.take_failures()` lists the outage once, and no
open session reports it. A session that has ended gets 5 seconds, and then its
close raises a `GlowcapError` with the code `ERR_TIMEOUT`.

`host.take_failures()` also returns failed actions and releases. An action that
fails is one `host.action` record, and if it carried the answer to a call, that
call fails with the same error. A session the Host dialed for itself is such
an action too. A release the library refuses for good is one `host.release` record,
and one it had no memory for is tried again every 250 ms.

## Sessions and actors

Python values map directly to glowcap values: integers, floats, booleans,
bytes, strings, and lists, plus `Symbol`, `Keyword`, `Set`, `Tagged`, `Struct`,
the fulfilled-data `ErrorValue`, and the capability type `Ref`. Returning an
`ErrorValue` fulfills the caller's `RemotePromise` with that error as data.
Raising an exception or returning a broken vow rejects it. Async behaviors
may return values containing capabilities, just as synchronous behaviors may.

`runtime.host`, `session.host`, and `server.host` return the `Host` behind
them. A `Host` runs actors with no session. `host.spawn(behavior)` returns an
owned reference, `host.send(ref, verb, args)` returns an `asyncio.Future` for
the answer, and `host.tell(ref, verb, args)` queues a notification. Inside a
behavior these calls join its turn.

A told async behavior runs to completion. A told behavior's failure, in its turn
or after it, reaches `host.take_failures()` once. A Host bounds the told async
behaviors it runs at once. Past the bound it refuses every tell before its
behavior runs, and records the refusal there with the result `WOULD_BLOCK`.
Behaviors that answer a call do not count.

`await host.enliven(sturdyref)`, `await host.enliven(sturdyref, captp_version=...)` and `await host.fetch_at(locator, name)` reach a capability without
naming a session. They raise a `GlowcapError` whose `code`
is `WOULD_BLOCK`, committing nothing, while another plan's staged dial serves the same peer or a session reaching the peer is still handshaking, finishing, or cancelling. A retry succeeds once that dial settles or that session opens or ends.

`host.retain(promise)` keeps a far call's answer as a reference across `await`.
Copying a `Ref`, even with `copy.deepcopy`, shares the original handle.
Use `host.retain(ref)` when the copy needs to survive a release of the original.

`await session.resolve(ref)` returns an owned
reference for a live object without wire traffic, or waits for a promise's settled
value. Retained and resolved references receive finalizer cleanup even when
Session GC is off. Use `host.release(ref)` or `session.release(ref)` when release
must happen now.

`await tcp.listen(host, port)` returns a `tcp.Server` whose iterator yields a
`Session` for each partner. `publish` and `spawn` host ordinary Python
callables. `send` returns a `RemotePromise`, implemented as an
`asyncio.Future`, and that promise can be the target of another send.

The reference `session.spawn` returns is owned, like `host.spawn`'s. The
actor is collected once Python drops that reference, or
`session.release(ref)` gives it back, and no partner still holds it.

`session.break_far_promises(message)` breaks every promise still waiting on
the partner and keeps the session open for later sends. Driver-owned sessions
refuse this operation. `session.partner_abort()` returns the `PartnerAbort`
the partner sent before ending the session, or `None`, and stays readable after
close.

Under `Runtime` and `listen`, an `iroh`, `noise-tcp`, `clear-keyed-tcp`, or `tcp`
connection runs on glowcap's driver loop, one event loop in the C library that
owns the sockets, moves frames, and releases finished sessions.
Python loads the separate Host and driver libraries and steps the loop, while
asyncio waits on a file descriptor that signals when the loop has work.

Pass `iroh.provider(config)`, `tcp.provider(config)`, or another transport
package to choose a transport. `tcp.provider` registers `noise-tcp` alone. Plain `tcp` and
`clear-keyed-tcp` send cleartext with no peer proof, so each is an explicit opt-in:
`tcp.Config(profiles=(tcp.plain, tcp.clear_keyed))`.

A runtime without a locator's profile raises `GlowcapError` with code
`ERR_INVALID_ARGUMENT` and the transport-unavailable `cause`, so branch on
the cause. An empty `profiles` tuple is refused when the provider installs.

The driver starts with no transports and installs the providers you pass. A
routed `clear-keyed-relay` or `noise-relay` locator likewise loads the relay library
and installs its provider.

`Runtime.open(providers=[...])` or `Runtime.open(connectors=[...])` names the
transports. Host options such as `seed`, `profile`, `codec`, `captp_version`,
`features`, `context`, `frame_cap`, and `local_turn_budget` configure the Host it creates.
`Runtime.open(adopt_host=host, ...)` transfers an existing Host into the
Runtime on successful setup and takes no Host options. `await runtime.close()`
then shuts that Host down for good.

If an installer fails or is cancelled, you still own the supplied Host. It
keeps its loop and any providers already installed. Retry with the remaining
providers or close the Host. TCP can reuse an equivalent registration.
Installing WebRTC again creates a different signaling endpoint, so leave it
out of the retry if it already succeeded.

`close(*, pending=PendingWork.CANCEL, grace_ms=...)` has the same shape on
`Session`, `Runtime`, and `Host`. `PendingWork.FINISH` requires `grace_ms`, an
integer number of milliseconds, or `None` to wait without a bound.

`tcp.listen`, `tcp.clear_keyed.listen`, and `tcp.noise.listen` return the same
`tcp.Server`. Its `locator` and `uri` are ready to hand to `Runtime.connect`.

- Pass a 32-byte `seed` to keep the same identity (the designator in the
  locator) across restarts.
- The driver loop accepts incoming connections and limits concurrent
  handshakes.
- A wildcard `bind_host` requires `advertised_host`, the name or address
  partners dial. glowcap puts it in the locator because it cannot infer
  reachability from the bind.

`relay.clear_keyed.listen` and `relay.noise.listen` return the same `DriverServer`
shape over a registered relay route. Their `locator` and `uri` carry the
durable key and the rendezvous relay that partners dial.

In a handoff, one peer gives you a reference to another peer's object. A Host
shared across sessions handles it automatically. Use `send_redeeming` when you
also need `via`, the session to the peer hosting the object. References belong
to their Host and can be used through any session on that Host.

## Transports

| Module | Purpose |
| --- | --- |
| `glowcap` | Async sessions, hosts, values, locators, and actors. |
| `glowcap.tcp` | Typed TCP-profile locators, the provider package, and blocking frame handles. |
| `glowcap.inproc` | Blocking in-process connections. |
| `glowcap.onion` | Configured `listen` through a Tor daemon you run, plus raw Netlayer handles for a program that owns its own loop. |
| `glowcap.iroh` | Optional encrypted QUIC and `listen`. |
| `glowcap.webrtc` | Optional WebRTC dial and listen. See below. |
| `glowcap.relay` | `clear-keyed-relay`/`noise-relay` provider composition and managed listeners. |

[Choosing a transport](https://glowcap.org/transports/choosing/) compares them, and the pages for
[iroh](https://glowcap.org/transports/iroh/), [WebRTC](https://glowcap.org/transports/webrtc/),
[Tor](https://glowcap.org/transports/onion/), and [relays](https://glowcap.org/relay/) go deeper.

WebRTC needs a `SignalingAuthority` that you write to carry each exchange's
offer, answer, and candidates. `webrtc.provider(signaling)` installs the dial.
`await webrtc.listen(signaling)` returns a `Server` you iterate for sessions.
Hand each inbound offer to `server.provide_offer(designator, sdp)`.

The application imports only the transport modules it composes. A TCP-only
program never loads the iroh or WebRTC library.

A `clear-keyed-relay` locator names a peer that opens no socket of its own. Instead,
a relay holds inbound connections for it under its key.

- Install `relay.provider(config)` on the Runtime to dial it. There is no
  extra package to install.
- A locator's `rendezvous-relay` hint names the route. A locator without one
  goes through the relay URL in the provider's configuration.

The lower-level transports are also available directly:

```python
from glowcap.tcp import TcpNetlayer

with TcpNetlayer() as netlayer:
    listener = netlayer.listen("127.0.0.1", 0)
    connection = netlayer.connect("127.0.0.1", listener.port())
```

## Learn more

- [Python guide](https://glowcap.org/bindings/python/): the round trip, listening, async, and actors.
- [The API every binding shares](https://github.com/glowcap-org/glowcap/blob/main/bindings/README.md),
  and the [repository](https://github.com/glowcap-org/glowcap) for the C libraries and the other
  bindings.

glowcap is built with AI coding assistants. The maintainer directs the work and is answerable for
what lands, as [How glowcap is built](https://github.com/glowcap-org/glowcap/blob/main/PROVENANCE.md)
explains.
