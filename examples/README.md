# Learn glowcap by example

Start with chapter 01: one Zig peer publishes an object, and another
fetches and calls it over encrypted TCP. Chapter 02
adds a third peer and an introduction. Later chapters use one process
to explain actors, the protocol engine, and storage.

From a [working checkout](../CONTRIBUTING.md#get-a-working-checkout), run
chapter 01:

```sh
zig build quick-start
```

It starts both peers on loopback and checks the greeter's `Hello, world`
reply. A line beginning `01: greeter fetched by name` confirms success.
Read [chapter 01](zig/01_connect_and_serve.zig) to see the whole exchange.

To build and run every example:

```sh
zig build examples --summary all
```

The network examples start their own peers. The summary reports each run's
result.

## Complete applications

[`apps/`](../apps/README.md) lists complete applications and their run commands,
with implementations in several languages. The biggest is Rooms, a chat app over [iroh](https://www.iroh.computer/),
encrypted peer-to-peer QUIC.
`zig build rooms-web` serves it and prints the address to open in your browser.

## Zig chapters

| Chapter | What you will learn |
| --- | --- |
| [01: connect and serve](zig/01_connect_and_serve.zig) | Listen, publish a greeter, connect, fetch it by name, and call it through `driver.Session`. |
| [02: introduce and redeem](zig/02_introduce_and_redeem.zig) | Let one peer introduce two others, then make the direct call without keeping the introducer in the path. |
| [03: actor far send](zig/03_actor_far_send.zig) | Export an actor, send to it from another peer, and settle the promise it returns (Goblins calls it a vow). |
| [04: look up by name](zig/04_look_up_by_name.zig) | See how `fetch("name")` works underneath: the peer's bootstrap object maps a secret swiss number to a published capability. |
| [05: call a remote method](zig/05_call_a_remote_method.zig) | Drive the raw engine one step at a time: exports, imports, delivery, and how promises resolve. |
| [06: pipeline and attenuate](zig/06_pipeline_and_attenuate.zig) | Send dependent calls before the first answer arrives, then restrict the returned capability to selected methods. |
| [07: durable card](zig/07_durable_card.zig) | Keep an actor that sleeps between messages in a [Loam](../docs/loam.md) SQLite store, restart everything, and find its state still there. |
| [08: two limits](zig/08_two_limits.zig) | Give a Host one memory number and a store one size, fill the store, and watch it refuse a write, collect on its own and take the write. The [limits guide](../docs/limits.md) explains each setting. |
| [09: log window](zig/09_log_window.zig) | Fill a store with a log, then keep appending: each new line replaces the oldest one in the same commit, which a full store accepts. |

The source of each chapter begins with a longer explanation of the scenario.
Copy chapter 01 to start an application. Read chapter 05 if your program runs
the event loop and the protocol peer itself.

For the command line instead of Zig, use the [CLI guide](../docs/cli.md).

## Small mechanics

- [`many_sessions_one_loop.zig`](zig/many_sessions_one_loop.zig) repeats
  chapter 02's introduction for many clients at once, served by one
  directory `Server` thread.
- [`frame_view.zig`](zig/frame_view.zig) shows an owned frame becoming a
  borrowed view.

## C examples

- [`host_embedder_pump.c`](c/host_embedder_pump.c) drives `GlowcapHost`, the
  C API for CapTP applications, through a whole conversation in memory:
  feeding bytes in, draining frames out, answering a DIAL action, a refusal,
  and breaking far promises. The language bindings do the same thing underneath.
- [`frame_view.c`](c/frame_view.c) shows a borrowed `GlowcapFrame` over caller
  bytes. Owned frames come from `take_outbound` in the host example.

The [C guide](../docs/consuming-from-c.md) explains which API and libraries to
choose before you adapt one of these programs.

## Related directories

| Path | Role |
| --- | --- |
| [`site/examples/`](../site/examples/README.md) | Per-transport first-call tabs on Start building, the binding pages, and the transport pages |
| [`bindings/proofs/`](../bindings/proofs/README.md) | Cross-language binding proofs. The Rust clients live where Cargo expects them, under `bindings/rust/examples/` |
