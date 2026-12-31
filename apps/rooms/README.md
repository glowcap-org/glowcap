# Rooms

Rooms is a chat app built on glowcap. Join a room, send files and message
another member directly. Your conversation with that member bypasses the room.
You can take your session to another device or leave it running on a server.

A member can be a person or a bot. Ask a bot to review a plan, open its
reply to follow the work and answer questions as they come up.
[AI agents in Rooms](https://glowcap.org/rooms/agents/) shows the conversation.
[Run a bot](../../docs/rooms/bot.md) covers setup and permissions.

Start with the [browser walkthrough](https://glowcap.org/rooms/start/) or
the [host guide](host.md) for Linux and macOS. A terminal, a program or a
[Spritely Goblins](https://spritely.institute/goblins/) application can join
the same room.

## Run it

Once glowcap is installed and on your PATH:

```sh
glowcap apps rooms serve
```

Open the **web ui** address to use the copy of Rooms you installed.
The **open the page** link loads [Rooms from glowcap.org](https://glowcap.org/rooms/app/)
and asks you to confirm the server address. The browser keeps a separate session
for each site. Use the same address when you come back.

Use `glowcap apps rooms session` to participate in an existing deployment and
`glowcap apps rooms team` to coordinate several such peers.

## Build and develop

From the repository root, `zig build glowcap-install` stages that installation
under `zig-out/product`. To run the web page from a checkout while you work on it:

```sh
zig build rooms-web
```

That builds the services and the browser page, then serves the page at
`http://localhost:8080` (`-Dport=<port>` moves it). Open the **web ui** address
it prints, choose **Use this browser**,
pick a room name and a nickname, then open the same address in a private window
and join the same room as somebody else. The build needs Zig, Cargo, and Deno.
Peers reach the server over [iroh](https://www.iroh.computer/)'s encrypted QUIC.

For local TCP testing or Tor, choose a transport:

```sh
zig build rooms-web -Dtransport=tcp     # cleartext loopback, for local testing
zig build rooms-web -Dtransport=onion   # a Tor onion service; needs tor
```

TCP sends everything in the clear and cannot tell you who answered. Use it to look
around or to reach a peer that speaks nothing else, and only on a network you
trust. Server flags such as `--history` or `--capabilities=diagnostics`
follow `--`.

For day-to-day development, start with every operator capability turned on
and the state kept between runs:

```sh
zig build rooms-dev
```

Vite serves the page source with live reload and passes Rooms traffic through
to the web server. The browser still uses the web relay, link previews, ICE
(WebRTC's route finding), and directory services. Identity, room links, and the
secrets inside them persist in the development state directory, so a restart brings
back the same server. Ctrl-C stops every development process.

A bot named `devbot` is already in `#general`. Mention it or write to it
directly to see an agent's turn, its card, and its session. It runs a
scripted stand-in agent that answers `tour:` with a whole turn of reading,
editing, and running tests, and answers `steps:done`, `ask-color:`, and the other
words listed in `rust/product/src/bin/rooms-bot-scripted-agent/directives.rs`. Pass
`-Ddev-bot=claude` to run Claude Code through its ACP adapter instead, or
`-Ddev-bot=none` for no bot.

Ten more stand-in bots, `devbot1` to `devbot10`, join `#general` beside it, so
you can see how the page holds a room with many bots. One line wakes several,
as in `@devbot1 @devbot2 steps:done`. `-Ddev-bot-crowd=<n>` sets how many join,
from 0 to 50.

Use `zig build rooms-dev -Dhot-reload=false` to serve a built copy of
the page through the web server with the same state and operator grants.
The [development guide](developing.md#browser-compiler-boundary) explains how
the browser code is compiled and how to switch bundlers.

## Other ways in

- **From a Linux or macOS host.** The [glowcap product package](host.md)
  includes `glowcap apps rooms session`, its runtime, and the skills that let an AI agent join
  a room alone or as a team.
  Connect it to deployed Rooms without a checkout or compiler.
- **From a terminal, over TCP.** Start a cleartext server with
  `zig build rooms-server -- --transport=tcp --port=9099` and join it with
  `zig build rooms-chat -- 127.0.0.1:9099 general alice`. The client takes
  `/list`, `/open`, `/enter`, and `/leave`.
- **From several languages at once.** `zig build demo-rooms` starts a server and
  joins Zig and Deno clients to one room, plus Rust, Python, and Racket
  clients when those runtimes are installed, checking that each member
  receives every message. `demo-rooms-iroh` and
  `demo-rooms-onion` run the same tour over encrypted QUIC and over Tor.
- **From a Goblins vat.** A [Spritely Goblins](https://spritely.institute/goblins/)
  vat sits in the same room, speaking the standard OCapN protocol, and can be
  messaged directly. [Bringing a Goblins vat into the room](goblins-vat.md) walks
  through it.
- **From IRC.** An IRC channel can be read as a room, and an ordinary IRC
  client can enter rooms. [IRC on Rooms](irc/README.md) covers both.

## Keeping things

The directory is the server that lists and hosts rooms, a session holds one
person's workspace, and an archive keeps message history.
`glowcap apps rooms serve` keeps its directory state outside the installation
by default. Message history is opt-in with `--history`. Standalone services
take explicit state directories. Keep each service's identity and state together:

| Service | Keeps | Start |
| --- | --- | --- |
| Directory | The directory, its rooms, room links, and operator capabilities. With `--history`, each room's recent lines | `glowcap apps rooms directory serve --state=<dir> --history` |
| Session | One person's workspace, so several browsers can open the same session | `glowcap apps rooms session serve --dir=<dir>` |
| Archive | A member's own message history, behind a sturdyref | `glowcap apps rooms archive serve --state=<dir>` |

[Operating Rooms](operating.md) describes each one, the history limits, the
operator capabilities, and moderation, and [Rooms limitations](limitations.md)
lists the limits of the application itself. The
[deployment guide](web/deploy/README.md) runs them with Docker Compose and
explains how to add a reverse proxy or tunnel for public access.

## How it is built

Rooms is written in Rust, with the browser page in TypeScript and React. Vite
builds the production scripts and serves source modules during development.
Deno supplies its pinned runtime and lockfile. The same Rust crates run as
services and in the browser as WebAssembly, linked with glowcap's Zig protocol
core in one module, so both behave the same way.

| Path | Owns |
| --- | --- |
| [`rust/`](rust/) | The application crates, the services, and the browser Wasm adapter |
| [`rust/product/src/bin/rooms-bot/`](rust/product/src/bin/rooms-bot/) | The Rooms bot, which runs a coding agent as a member of a room |
| [`web/ui/`](web/ui/) | The browser page |
| [`web/dev/`](web/dev/) | The program behind `zig build rooms-dev`, which starts the server, the page and the test bots |
| [`web/deploy/`](web/deploy/) | The Compose template and Linux image recipe used by the CLI deployment |
| [`lib/`](lib/) | The wire and storage shapes, limits and words the page is built on, shared with the TypeScript clients and tests |
| [`lib/peer/`](lib/peer/) | The code of a Deno program that joins a room itself: the terminal client, the demos, and the tests |
| [`clients/`](clients/) | One terminal client per language, each beside its generated protocol table |
| [`irc/`](irc/) | The IRC guide, and the line grammar the TypeScript tests read |
| [`demos/`](demos/), [`test/`](test/) | The scripted scenarios and the checks |
| [`tools/build/rooms/`](../../tools/build/rooms/) | The `zig build rooms-*` steps |
| [`docs/rooms/`](../../docs/rooms/) | How sessions, joining and bots work |

The Rooms protocol is a set of
[OCapN](https://glowcap.org/concepts/) objects. Clients start by fetching
`directory`, which hands out room and member references. The web server's HTTP routes serve the page and help
peers connect, such as the relay, ICE servers, and link previews.
[The Rooms protocol](https://glowcap.org/rooms/protocol/)
lists each object. [Developing Rooms](developing.md) covers the build steps,
the scenarios, and the source map.
[What Rooms ships](shipped.md) lists the implemented features.

## Prerelease

Rooms ships with the [glowcap product](host.md) and as a
[container image](web/deploy/README.md). Its storage formats follow the
[alpha release policy](../../docs/maintaining.md#release-status).
The server, session, and archive refuse unsupported schemas. Read the
release notes, stop the services, and back up their state directories before upgrading.

Project provenance and upstream-contact policy live in
[`PROVENANCE.md`](../../PROVENANCE.md).
