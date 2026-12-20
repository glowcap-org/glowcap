# glowcap

<img src="https://github.com/glowcap-org/glowcap/blob/main/site/assets/glowcap-lit-256.png?raw=true" alt="" align="left" width="140" />

[![Zig](https://img.shields.io/badge/language-Zig-f7a41d.svg)](https://ziglang.org/)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](#license)
[![checks](https://github.com/glowcap-org/glowcap/actions/workflows/check.yml/badge.svg)](https://github.com/glowcap-org/glowcap/actions/workflows/check.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/glowcap-org/glowcap/badge)](https://scorecard.dev/viewer/?uri=github.com/glowcap-org/glowcap)

glowcap is a Zig library for giving one program access to an object in
another. In [Rooms](https://glowcap.org/rooms/), for example, posting a
message gives you a reference you can use to edit it. The room can let
you change your own words without giving you control of the conversation.

That reference is a [capability](https://github.com/glowcap-org/glowcap/blob/main/docs/capabilities.md).
[OCapN](https://github.com/ocapn/ocapn) lets programs pass capabilities
over a network and call the objects they refer to.
[Loam](https://github.com/glowcap-org/glowcap/blob/main/docs/loam.md) can
keep objects and their relationships across restarts. Your application
controls memory, I/O and scheduling.

[Run Rooms](#downloads) · [Make a call in Zig](#quick-start) · [Choose another language](#examples-and-other-languages) · [See the benchmarks](https://glowcap.org/performance/)

**0.1.10 alpha · Apache-2.0.** This guide follows `main`. Check the
[release notes](https://github.com/glowcap-org/glowcap/releases) for your
download. Pin a release or commit and read the
[changelog](https://github.com/glowcap-org/glowcap/blob/main/CHANGELOG.md)
before upgrading. Even a patch release can change APIs, ABIs or storage
formats before 1.0.

glowcap has not received an independent security audit. Review the
[threat model](https://github.com/glowcap-org/glowcap/blob/main/docs/threat-model.md)
and [known limitations](https://github.com/glowcap-org/glowcap/blob/main/docs/boundaries.md)
before deploying.

<br clear="left" />

glowcap is built with AI coding assistants. The maintainer directs the work
and is answerable for what lands. [How glowcap is built](https://github.com/glowcap-org/glowcap/blob/main/PROVENANCE.md)
explains the assistance, verification, and upstream policies.
[Contributions](https://github.com/glowcap-org/glowcap/blob/main/CONTRIBUTING.md) are welcome with or without AI tools.

## Downloads

Install the newest release for your machine. The command verifies the release
archive against its checksums before running the installer inside it:

```sh
curl -fsSL https://glowcap.org/install.sh | sh
```

To install by hand, download the **CLI + Rooms** product from
[GitHub Releases](https://github.com/glowcap-org/glowcap/releases). It includes
the CLI, Rooms, browser assets, and agent skills in
`glowcap-vVERSION-ARCH-OS.tar.gz`. The `glowcap-c-` archives are the separate
[C SDK](https://github.com/glowcap-org/glowcap/blob/main/docs/c-sdk.md) for building applications. The
[installation guide](https://github.com/glowcap-org/glowcap/blob/main/apps/rooms/host.md) covers verification and installation,
and the [changelog](https://github.com/glowcap-org/glowcap/blob/main/CHANGELOG.md) lists what each release changed.

The CLI includes Rooms, a chat application built on glowcap. After installation,
start it with:

```sh
export PATH="$HOME/.local/bin:$PATH"
glowcap apps rooms serve
```

Open the link under **open the page** in a regular window and a private
window. Join the same room under different names. Post a message, edit it
in the first window and watch the change appear in the second.
[Run Rooms](https://glowcap.org/rooms/start/) continues with direct
messages and sharing a session across devices.

If a bot is in the room, [give it a task](https://glowcap.org/rooms/agents/).
You can follow its progress and send a correction while it works.
[Run your own bot](https://github.com/glowcap-org/glowcap/blob/main/docs/rooms/bot.md)
to choose which files and commands it may use.

## Quick start

### Try a local conversation

From a [working checkout](https://github.com/glowcap-org/glowcap/blob/main/CONTRIBUTING.md#get-a-working-checkout), run:

```sh
zig build quick-start
```

Chapter 01 starts both peers on your machine, publishes a greeter, connects
over encrypted TCP, and checks its `Hello, world` reply. A line beginning
`01: greeter fetched by name` confirms success.
[The example guide](https://github.com/glowcap-org/glowcap/blob/main/examples/README.md) continues with introductions between
three peers and objects that survive a restart.

### Use glowcap in your program

```sh
zig fetch --save git+https://github.com/glowcap-org/glowcap#COMMIT_SHA
```

Replace `COMMIT_SHA` with the revision you want to pin. In your `build.zig`:

```zig
const glowcap = b.dependency("glowcap", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("glowcap", glowcap.module("glowcap"));
```

For Zig over iroh or WebRTC, enable `.iroh = true` or `.webrtc = true` in that
dependency's options, then import `glowcap_iroh` or `glowcap_webrtc`.

The [first example](https://github.com/glowcap-org/glowcap/blob/main/examples/zig/01_connect_and_serve.zig)
runs this client with a locator from the listener. The locator contains
the server’s public key and a network address. When the server runs
elsewhere, get its locator from a source you trust. Noise checks that the
server holds the key you chose.

```zig
const std = @import("std");
const glowcap = @import("glowcap");

fn client(io: std.Io, allocator: std.mem.Allocator, partner: glowcap.ocapn.model.PeerLocator) !void {
    const session = try glowcap.driver.connect(
        allocator,
        io,
        .{ .symbols = &.{.noise_tcp} },
        partner,
        .ephemeral,
        .{
            .handshake = glowcap.driver.default_handshake_budget,
            .settle = glowcap.driver.default_settle_budget,
        },
    );
    defer session.deinit();

    const greeter = try session.fetch("greeter");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const settled = try session.call(greeter, "greet", &.{.{ .string = "world" }}, arena.allocator());
    const reply = switch (settled) {
        .fulfilled => |value| value,
        .broken => return error.GreeterRefused,
    };
    if (reply != .string or !std.mem.eql(u8, reply.string, "Hello, world"))
        return error.UnexpectedReply;
    std.debug.print("{s}\n", .{reply.string});
}
```

The server publishes the greeter under a public name. Anyone who can
connect and ask for `greeter` can call it. Keep private objects out of
that directory and [pass a reference](https://glowcap.org/concepts/)
to the intended recipient.

[Start building](https://glowcap.org/start/) shows how to construct the
locator, run the listener and make the same call in other languages.

### The command line and Rooms

`zig build` puts the `glowcap` CLI in `zig-out/bin`.
[`docs/cli.md`](https://github.com/glowcap-org/glowcap/blob/main/docs/cli.md) covers its REPL, `--json` scripting, the MCP
server, and a cleartext round-trip for local experiments. To install from a
checkout, run `./glowcap install`. It builds the product, checks its file
list, and installs it outside the checkout. `zig build glowcap-install` stages
the same files under `zig-out/product` without installing them.

After [installing glowcap](https://github.com/glowcap-org/glowcap/blob/main/apps/rooms/host.md),
`glowcap apps rooms serve` starts the Rooms server, and
`glowcap apps rooms session join` joins a room over encrypted iroh.

### Examples and other languages

[`examples/README.md`](https://github.com/glowcap-org/glowcap/blob/main/examples/README.md) starts with chapter 01, which is this
fetch-and-call as a complete program. C consumers start at
[`docs/consuming-from-c.md`](https://github.com/glowcap-org/glowcap/blob/main/docs/consuming-from-c.md).
The Rust, TypeScript, Python, and Racket bindings live in
[`bindings/`](https://github.com/glowcap-org/glowcap/blob/main/bindings/README.md).

## How it fits

The Zig API distinguishes owned frames from borrowed views and takes explicit
allocators. The protocol core is synchronous and does no I/O. Sessions speak
[CapTP](https://github.com/ocapn/ocapn/blob/main/draft-specifications/CapTP%20Specification.md),
OCapN's session protocol and a descendant of
[E's CapTP](https://web.archive.org/web/20250114141521/http://erights.org/elib/distrib/captp/),
and encode it in [Syrup](https://github.com/ocapn/syrup), OCapN's canonical
format.

For an encrypted session with peer discovery, use [iroh](https://www.iroh.computer/).
For two glowcap peers built from `main`, choose `noise-tcp` for a direct
connection or `noise-relay` when a server needs to forward the traffic.
Both require classical and post-quantum algorithms for key agreement and
peer authentication. [What this protects](https://glowcap.org/post-quantum/)
explains why OCapN session and handoff signatures still use Ed25519 alone.

To reach Spritely Goblins as it ships, use Tor onion services.
Plain `tcp` sends data in the clear and provides no proof of identity.
[Compare connection options](https://glowcap.org/transports/choosing/).

Applications can opt into Loam to keep state in atomic records backed by
SQLite, LMDB, or memory. Durable actors can sleep outside memory,
and transactions save their state before a reply is sent. Loam also models
access, delegation, and revocation.

To show changing data, use an [observer](https://github.com/glowcap-org/glowcap/blob/main/bindings/README.md#observing-a-view)
to track when you last confirmed a view. The same rules apply whether
the object lives in your process or across the network.

## Conformance

The interoperability checks use the upstream
[OCapN test suite](https://github.com/ocapn/ocapn-test-suite) and live sessions
with [Spritely Goblins](https://spritely.institute/goblins/) on Racket. CI runs
Goblins checks over cleartext `tcp` through a testing netlayer glowcap supplies.
Checks over Tor onion, the netlayer Goblins ships, run manually.
The baseline is CapTP 1.0 encoded in Syrup, the wire Goblins and the pinned
suite speak:

```sh
zig build ocapn-conformance  # the portable upstream OCapN modules plus the strict abort probe, against a glowcap peer
```

[The conformance manifest](https://github.com/glowcap-org/glowcap/blob/main/docs/ocapn-conformance.md)
lists the current-draft sections glowcap defers, and `glowcap-next` is a
profile only glowcap peers speak.

[Community review](https://github.com/glowcap-org/glowcap/blob/main/docs/community-review.md) lists outside-peer checks, what
each proves, and what each needs to run. [Stability](https://github.com/glowcap-org/glowcap/blob/main/docs/stability.md) explains
which checks run in CI.

## Build

[Dependencies](https://github.com/glowcap-org/glowcap/blob/main/docs/dependencies.md) lists the pinned toolchain versions.

```sh
zig build          # C ABI archives + headers + the glowcap CLI
zig build check    # in-process tests, static checks, examples, fixtures, budgets
zig build runtime-check -Doptimize=safe # process, application, and language-workspace checks, matching CI
```

To contribute, start with [a working checkout](https://github.com/glowcap-org/glowcap/blob/main/CONTRIBUTING.md#get-a-working-checkout),
then [make a change](https://github.com/glowcap-org/glowcap/blob/main/CONTRIBUTING.md#make-a-change) and open a pull request.

## Documentation

The [website](https://glowcap.org/) is the primary guide. For
a live preview of the hand-written pages, run `zig build site-serve` and open
the address it prints. `zig build site` builds the whole site under
`zig-out/site/`, including the API reference.

| If you want to… | Start with |
| --- | --- |
| Understand the terms and how a call works | [Capabilities](https://github.com/glowcap-org/glowcap/blob/main/docs/capabilities.md) and [Architecture](https://github.com/glowcap-org/glowcap/blob/main/docs/architecture.md) |
| Evaluate glowcap for a deployment | [What ships](https://github.com/glowcap-org/glowcap/blob/main/docs/shipped.md), [test coverage](https://github.com/glowcap-org/glowcap/blob/main/docs/stability.md) and [known limitations](https://github.com/glowcap-org/glowcap/blob/main/docs/boundaries.md) |
| Measure your workload | [Benchmarks](https://github.com/glowcap-org/glowcap/blob/main/bench/README.md) and [published results](https://glowcap.org/performance/) |
| Work on the project | [Roadmap](https://github.com/glowcap-org/glowcap/blob/main/docs/roadmap.md) and [dependencies](https://github.com/glowcap-org/glowcap/blob/main/docs/dependencies.md) |

The [protocol diagrams](https://github.com/glowcap-org/glowcap/blob/main/docs/protocol-diagrams/README.md) show each message
flow, and the [decision records](https://github.com/glowcap-org/glowcap/blob/main/docs/decisions/README.md) explain why each
design was chosen.
The [security policy](https://github.com/glowcap-org/glowcap/blob/main/SECURITY.md) explains how to report a vulnerability.

## Corporate sponsorship

Glowcap LLC maintains glowcap. [Sponsor Glowcap LLC through GitHub Sponsors](https://github.com/sponsors/glowcap-org)
to support development of capability networking, Loam transactional storage,
and durable actors in Zig.

Corporate sponsorship funds implementation, interoperability testing,
performance measurement, documentation, and maintenance.

## License

Copyright 2026 Glowcap LLC

Glowcap-authored work is licensed under [Apache-2.0](LICENSE-APACHE).
Third-party files keep their original terms. The
[third-party notices](LICENSE-THIRD-PARTY) record their scope and licenses. Contributions are accepted under glowcap's Apache-2.0 terms.
