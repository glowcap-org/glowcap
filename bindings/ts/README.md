# glowcap for TypeScript and JavaScript

Use these packages to call OCapN objects and host your own from TypeScript or
JavaScript. Deno supports the full session API,
with a WebAssembly entry for browsers. Bun supports synchronous Host and locator
calls and byte-fed clients, but cannot run the driver loop or blocking transports.

```sh
deno add jsr:@glowcap/runtime jsr:@glowcap/tcp
```

On first use, the runtime downloads matching C libraries from its GitHub
release and verifies their checksums. Set
`GLOWCAP_LIB_DIR` to an extracted C SDK's `lib/` directory to use a local copy.

Start the [TCP greeter server](tcp/README.md#listen) in another terminal, then use its
advertised peer key in the client below.

```ts
import { Runtime } from "@glowcap/runtime";
import { noise, provider } from "@glowcap/tcp";

const peerKey = "<128 lowercase hex characters from the server>";
await using runtime = await Runtime.open({ providers: [provider()] });
await using session = await runtime.connect(
	noise.locator(peerKey, "127.0.0.1", 9099),
);
const greeter = await session.fetch("greeter");
console.log(await session.send(greeter, "greet", ["world"]));
```

Save the client as `client.ts` and run `deno run --allow-all client.ts`. In a
source checkout, run `zig build` and save it in the repository root, where
`deno.json` maps package names to the checkout's sources.

## Packages

| Package | Purpose |
| --- | --- |
| [`@glowcap/runtime`](runtime/README.md) | The `Session`, `Host`, OCapN values, and generic driver. |
| [`@glowcap/iroh`](iroh/README.md) | Optional encrypted QUIC provider and listener. |
| [`@glowcap/onion`](onion/README.md) | Tor onion provider, listener, and raw transport handles. |
| [`@glowcap/relay`](relay/README.md) | A byte-transparent relay for browser peers that cannot open sockets. |
| [`@glowcap/webrtc`](webrtc/README.md) | A WebRTC DataChannel opened through a signaling capability. `/driver` is the Deno provider and listener: it dials a `webrtc` locator and accepts offers on the driver loop. |
| [`@glowcap/web`](web/README.md) | The same host and session API compiled to WebAssembly. |
| [`@glowcap/tcp`](tcp/README.md) | TCP locators and listeners. `/transport` exposes provider installation and blocking frame handles. |
| [`@glowcap/inproc`](inproc/README.md) | Socket-free in-process frame transport for tests and programs that keep every peer in one process. |
| [`@glowcap/abi`](abi/README.md) | Generated ABI constants used by the other packages. |

The runtime loads the adapter for Deno, Bun, or the browser.

On Deno, TCP, iroh, onion, WebRTC, and relay connections run on glowcap's
driver loop, an event loop in the C library that owns the sockets. Bun, the
browser, and explicit clear-keyed-relay channels use the byte-fed Host instead, where
your JavaScript supplies the bytes. In the browser, `@glowcap/web` supplies
the channel, either a WebSocket relay or a WebRTC DataChannel.
[Developing a binding](../DEVELOPING.md) explains both paths.

Raw TCP, onion and in-process handles share a limit of 24 pending reads and
accepts per loaded binding, across all Hosts. Each wait occupies an FFI worker.
If a call raises `GlowcapError` with code `WOULD_BLOCK`, retry once another wait
finishes. Driver connections do not use these slots.

If you write a raw transport, call `handle.wait(read)` for a blocking read or
listener wait. It replaces `SingleFlight.run(() => handle.use(read))`. A write
uses `handle.use(write)` so it can still run when all the wait slots are taken.

On a byte-fed session, when the partner ends its stream, the session writes what
the Host already queued before it closes the channel. `serve()` rejects if a
write fails, or with a timeout if frames are still unwritten at the close
deadline. A read that fails on an open session fails `serve()`. Under a finishing
close it counts only if output the partner is owed was still unwritten. After a
cancelling close or the partner's abort it does not count.

When the Host itself ends the session, `serve()` rejects with the Host's reason,
and the error's `abort` names it. A partner that ends its stream inside a
frame is such a failure, `TruncatedFrame`, unless the session was already
closing. A dial or accept whose handshake it cuts rejects with it too.

A Host that runs out of memory while it takes its queued work tries again every
250 ms, and `takeFailures()` reports the shortage once. The connections stay
open meanwhile, and one that is closing still ends at its close deadline.
`takeFailures()` also reports an action that failed (`host.action`), a release
the Host refused for good (`host.release`), and an `onClose` listener that threw
(`session.on-close`). None of them stops the work behind it or fails another call.

## Run the tests

[Stability](../../docs/stability.md) says what is checked on Deno, Bun, and
the browser.

```sh
zig build deno-test
zig build bun-test
zig build wasm-host-test
zig build wasm-abi-layout-check
zig build wasm-import-check
```

`zig build bindings` runs the binding checks together. The
[binding overview](../README.md) describes the shared session API.

glowcap is built with AI coding assistants. The maintainer directs the work and is answerable for
what lands, as [How glowcap is built](../../PROVENANCE.md) explains.
