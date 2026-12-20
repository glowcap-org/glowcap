---
type: static
description: How to build, check and run Rooms by hand, what objects travel on its wire, and where its code lives.
sources:
  - resource: /apps/rooms/lib/
  - resource: /apps/rooms/rust/
  - resource: /apps/rooms/web/
  - resource: /apps/rooms/test/
  - resource: /tools/build/rooms/
---

# Developing Rooms

This guide is for changing Rooms: build and check steps, running the pieces by
hand, the objects on the wire, and the source map. The
[Rooms overview](README.md) runs the application, [Operating Rooms](operating.md)
covers the server's grants and services, and the
[browser page's design contract](web/ui/README.md) covers the interface.

## Build steps

Every Rooms command is a `zig build` step. Builds finish before services start.
The [startup guide](../../CONTRIBUTING.md#preview-startup) explains cold builds,
cached launches, and when a delay needs investigation.

`rooms-web` and `rooms-dev` use iroh by default. Select TCP or onion with `-Dtransport=tcp` or
`-Dtransport=onion`. With `-Dhot-reload=false`, `rooms-dev` serves compiled generations through the
web front instead, with the same state, grants, and transport: it recompiles changed sources on
request and reloads the page. It does not select a different production compiler. Either way a dev
page runs the browser wasm `rooms-web-prepare` last built, so it reads a live kind's new state
before running bots send it.

| Command | Does | Needs |
| --- | --- | --- |
| `zig build rooms-web` | Builds the services and the page, serves the page. `-Dtransport=tcp` or `onion`, `-Dport=`, server flags after `--` | Cargo, Deno. Tor for `onion` |
| `zig build rooms-dev` | React Fast Refresh by default. `-Dhot-reload=false` serves compiled generations directly. Both mint every operator capability, keep directory state under `.local/.state/rooms`, print workspace and management links for a shared session under `.local/.state/rooms-session`, and run the dev bot `devbot` in `#general` from `.local/.state/rooms-dev-bot` (`-Ddev-bot=<harness>` picks its agent, `none` runs no bot), beside numbered stand-in bots (`-Ddev-bot-crowd=<n>`, default 10) | Cargo, Deno, Python |
| `zig build rooms-server-test` | The installed server, production bundle, Vite configuration, and development lifecycle contracts (part of `runtime-check`) | Cargo, Deno |
| `zig build rooms-rust-test`, `rooms-rust-browser-test` | The Rust application contracts (part of `runtime-check`). The second builds the crates for the browser and is the only step that compiles the proofs crate's wasm32 files, so run it after a change to any Rust type they read | Cargo |
| `zig build rooms-peers-test` | The archive, session, room server, and bot as installed processes: identity, restart, signals, and every bot turn (part of `runtime-check`) | Cargo |
| `zig build rooms-terminal-client-test` | The Zig, Rust, Python, and Racket client contracts | Cargo, Python, Racket |
| `zig build demo-rooms` | Clients in several languages share one TCP room. `-Dport=` pins the port, `-Dattach=true` joins a running server | Deno. Other runtimes join when present |
| `zig build demo-rooms-iroh`, `demo-rooms-onion` | The same tour over encrypted QUIC and over Tor | Cargo, Deno. Tor |
| `zig build demo-rooms-dm`, `demo-rooms-dm-iroh` | A room introduces two members who then message directly | Deno. Cargo |
| `zig build goblins-rooms`, `goblins-rooms-dm`, `goblins-rooms-iroh` | A real Goblins vat in the room, and direct messages with it | Racket with Goblins, Deno |
| `zig build rooms-web-page`, `rooms-web-dm`, `rooms-web-reconnect`, … | The browser proofs, each driving a real Chromium through the shipped page | Cargo, Deno, Playwright Chromium |

To start fresh, stop the old process and pick an unused private directory.

```sh
zig build rooms-dev -Drooms-dev-state=.local/.state/experiment
```

Reuse that path to resume the experiment. It holds the directory, shared
session and all bot workspaces in separate subdirectories. The old files
stay where they were. Passing `--state` or `--session-state` after `--`
overrides just that service. A bot can then try to rejoin a room that no
longer exists. If devbot cannot start, the page stays up and the numbered
bots sit out that run.

[`docs/build-steps-apps.md`](../../docs/build-steps-apps.md) documents every Rooms step,
including which ride `zig build check`, `runtime-check`, or `check-external`.
The devcontainer image carries the Chromium the browser proofs use.

Browser proofs cover the journeys the page ships. Deno tests under
`apps/rooms/test` cover logic, store, and session behavior without a browser.

Component edits use React Fast Refresh. Changes that reach page startup reload
the document, because its Host, session and React root each live as long as
one document.

An open page reloads itself onto a new build after its server restarts.
It asks `/ui-version` which build the
server serves: when its last connection goes, on a beat while it has none, and
when one comes back. It reloads when the answer differs from the build it was
served as, once the reload would lose nothing a person made, such as text the
session holds no saved write of, picked files, or a change still being
prepared. A change the session holds a receipt of is picked up again by the
reloaded page (`web/ui/build_reload.ts` and `web/ui/served_build.ts`, proved
by `test/build_reload_test.ts` and `test/session/managed_reload_loss_test.ts`).
In development the build is named by the Wasm application file, so component
edits keep using Fast Refresh.

The browser proofs run concurrently, so name every proof you need in one
`zig build` invocation, or run the whole family with `rooms-web-proofs`. The
build prepares the browser assets once, and each proof starts `rooms-web` with
that immutable generation. A change to a Rust crate the browser module links
needs `zig build rooms-browser-build` first.

### Cancelling a join in the browser

Joining a room adds the conversation without opening it. The
[openings module](web/ui/session/managed/openings.ts) cancels and cleans up each
attempt, and hands off to [navigation](web/ui/session/managed/navigation.ts)
before the open conversation changes. `test/session/managed_navigation_test.ts`,
`test/session/managed_cancellation_test.ts`, and the browser departure scene
(`test/page/departure.ts`) prove how a cancelled join settles.

### Reconnecting an attached page

While the connection to the session drops and comes back, the page says it is
reconnecting and asks nothing of the person. A device that is offline, or a
session the page keeps failing to reach, gets **Try now**. A session that says
when to ask again is not dialed sooner, even when the page comes back into
view, unless a person presses **Try now**. A session that refuses the
connection stops the dialing, and the page shows the refusal with its own next
step. Settings shows the session's link once the page reaches the session,
or why reading the link failed, with **Try now** to read it again.
`test/proofs/shared_session_proof.ts` shows how it settles.

A page attached to a session another process runs keeps one connection to it,
the page's [link to the session](web/ui/session/managed/link.ts). When the
connection drops, the link dials again with a growing wait, never while the
page is hidden or the device is offline. It then moves the page's handles onto
the new connection, keeping drafts, the activity position, and pending
operations. A visible page whose session stays quiet asks it every
<!-- value web/ui/session/managed/link.ts QUIET_PROBE_MS milliseconds -->30 seconds<!-- /value -->
whether the connection still answers.

A command the session already took is read back by its operation id. One the
session no longer holds ends with `local-result-expired` if the page saw it
commit and `local-receipt-lost` if not. One only prepared is prepared again or
ends with `local-not-sent`, and an access the new connection cannot reach ends
one prepared through it. The rules for each kind of request live with
[held changes](web/ui/session/managed/held_acquisitions.ts),
[edits](web/ui/session/managed/access_edit.ts),
[shares](web/ui/session/managed/access_share.ts), and
[narrower controls](web/ui/session/managed/access_narrower.ts), and
[`lib/text/local_refusals.ts`](lib/text/local_refusals.ts) owns the refusal
codes.

Held access changes one event at a time, in the order the page asked for them,
so no event acts on what another is changing. A read or call made outside that
order only brings back what it found, and the page keeps it in an event of its
own. [`ManagedAccess`](web/ui/session/managed/access.ts) states the rule and
lists the events. The access list and an access's Manage card keep no answer
of their own: what they say, and the revision the card's next change starts
from, come from that owner's state.

A refused press on the list or a card (**Save**, **Remove**, **Try now**, a
change, a step on the **New access** card, **Let someone else manage it**, or
reading **Created from this access**) is answered on the row or card pressed
until what that row or card shows changes, whoever changed it. Each row keeps
its own answer, so a press on another row leaves it. A step on the
**New access** card answers for the access it creates from, so its answer
clears once the new access moves on. A read that finds nothing new
leaves the answer standing, and a row whose own failure line already says that
refusal does not say it twice. The **Add a management link** card answers no
row, so its answer stands until the link in it is edited. A failure that is
not a refusal is reported once, and the card stays usable.

A first page of **Created from this access** that is refused, or meets a
failure that is not a refusal, offers **Try now** to ask for it again. Closing
the **New access** card lets go of a share with nothing left to do, or one
whose request was never sent. A refused close keeps the card open and says why.

Rust reports `session-unreachable` for a lost connection, and the page treats
only that code from this side as one. A call that misses its deadline while
the session still answers is `session-request-timed-out` and leaves the link
standing. A saved control whose dial runs out of time before its turn to use
this browser's storage is `session-not-reached-yet`, because its session was
never asked. A receipt that names its session unreachable speaks of another peer's
link, so Rust reads it as `peer-unreachable`.

### Browser compiler boundary

`web/compiler.json` selects the production Deno invocation. Its `args` go to
Deno from `web/`, with `{outdir}` replaced by the publisher's empty temporary
directory. Its `inputs` list further files that affect compilation, such as
helpers the compiler configuration imports. The recipe, those files,
the application's `deno.json` and lockfile join the application sources and
shared `ui/` renderers in the source identity. Deno loads the Vite configuration
directly, resolving its imports through that application manifest.

The compiler must emit `page.js`, `ground.js`, and their minified ESM chunks as
sibling files, and static and literal dynamic imports must resolve within that output. The
publisher adds the page, CSS, fonts, Wasm, and revision metadata, publishes the
complete generation atomically, and owns compiler cancellation and the build
deadline. A bundler change leaves serving and deployment intact.

The shared source entries `ui/page.js` and `ui/ground.js` give both Vite and
Deno the required output names. To try `deno bundle`, replace the recipe with:

```json
{
  "args": ["bundle", "--config", "../deno.json", "--platform", "browser", "--minify", "--code-splitting", "--outdir", "{outdir}", "ui/page.js", "ui/ground.js"],
  "inputs": []
}
```

`zig build rooms-server-test` applies the same publication and payload checks
to the selected compiler and to an isolated Deno build without Vite's
dependencies. `zig build rooms-web-page` exercises the selected output in
Chromium.

To remove Vite entirely, keep the generation launch in
`tools/build/rooms/browser_front.zig`, delete the Vite launch, the `web/dev.ts`
supervisor and their tests, remove `web/vite.config.ts` and the Vite imports
from `deno.json`, then update the app's check task and regenerate its
lockfile.

## Building and deploying from a checkout

These commands run from the source repository with the pinned Zig, Rust, Deno,
and matching wasm-bindgen toolchains. A host that only runs Rooms installs the
[product package](host.md) instead.

### Build the package

```sh
zig build glowcap-pack -Doptimize=safe -Dcpu=baseline
```

The output goes under `zig-out/glowcap-release/`.

- The step requires baseline CPU instructions. It refuses Debug builds and
  refuses to package for another OS or architecture.
- It tests the extracted package away from the checkout.
- In the devcontainer it builds Linux artifacts, which the shared checkout
  makes visible to the host. Build macOS artifacts on macOS.

### Run from a checkout

`zig build glowcap-install` stages the installation under `zig-out`. Use
`./glowcap` to run it during development, or `./glowcap install` to copy the
prepared product into a verified generation outside the checkout.

- The checkout launcher runs the complete product in `zig-out/product`.
- If the product is missing or incomplete, the launcher builds it first
  (ReleaseSafe, baseline CPU), using the devcontainer on Linux when available,
  or else the full local toolchain. macOS always builds locally, because the
  devcontainer produces Linux executables. If that build fails, the launcher
  stops.
- After editing source, run `zig build glowcap-release` in the build environment
  before trying your changes. It prepares the complete host product with
  ReleaseSafe and baseline CPU settings.
- `GLOWCAP_BIN` selects an existing executable and skips the development
  build, for example to debug a Debug executable you built by hand.

### Deploy from a checkout

On a Linux host, run:

```sh
./glowcap apps rooms deployment up
```

Each checkout `up` prepares the current source, including uncommitted edits,
with the `glowcap-release` build. It uses the matching devcontainer when one is
available, then builds an immutable image from the complete product. Docker requires a
Linux product, so neither this nor `glowcap-release` can produce a macOS
executable from a Linux container.

- Checkout `reset` uses the same preparation before asking for confirmation.
- Explicit `--image` or `--build` sources take precedence and skip source
  preparation.
- An installed `glowcap` keeps its selected image across ordinary `up` calls and
  never builds application source.
- Deployment inspection, `restart`, and session commands run the prepared
  product without build tools, so a stopped development container does not
  block them.
- Preparation progress goes to stderr, and a preparation failure stops before
  the deployment command starts.

To prepare a Linux product separately, run `zig build glowcap-release` inside
the devcontainer. Then, on the Docker host with glowcap installed:

```sh
glowcap apps rooms deployment up --build /path/to/checkout/zig-out/product
```

On macOS, use a macOS host installation to control Docker, and a Linux product
from the devcontainer as the image build context.

The Dockerfile copies the complete product into the image and mounts no
checkout, compiler output, or browser source at runtime, so a rebuild cannot
replace executables underneath the daemon. Dependency pins
live in [pins.sh](../../.devcontainer/pins.sh). The
[deployment guide](web/deploy/README.md) covers the deployment itself.

### Watch the trace from a checkout

`zig build rooms-trace-tail -- '<trace-link>'` reads the same feed as
`glowcap apps rooms trace`. `zig build ocapnviz-dev` starts the
[ocapnviz](../ocapnviz/README.md) protocol viewer, which
[Operating Rooms](operating.md#watching-the-room-live) shows how to point at a
trace link.

## Running the pieces by hand

Start a cleartext server on a known port and join it from a terminal:

```sh
zig build rooms-server -- --transport=tcp --port=9099
zig build rooms-chat -- 127.0.0.1:9099 general alice
```

The server prints `ROOMS-SERVER-LISTENING 9099`. In the client, Enter sends a
line, room notices begin with `*`, and Ctrl-D leaves. `/list` shows populated
rooms, `/open <name>` creates and enters one, `/enter <name>` enters an
existing one, and `/leave` leaves.

The one-shot clients take a locator, room, nickname, message, and expected
roster. Naming only the sender as the roster means "post and exit":

```sh
python3 apps/rooms/clients/python/client.py 127.0.0.1:9099 general grace "hi from python" grace
racket apps/rooms/clients/racket/client.rkt 127.0.0.1:9099 general alan "hi from racket" alan
deno run --allow-ffi --allow-read --allow-net apps/rooms/clients/deno/client.ts 127.0.0.1:9099 general ada "hi from deno" ada
cargo run --manifest-path apps/rooms/clients/rust/Cargo.toml -- 127.0.0.1:9099 general hopper "hi from rust" hopper
zig build rooms-client -- 127.0.0.1:9099 general turing "hi from zig" turing
```

Each client also accepts the `ocapn://…` locator an iroh server prints.

### On a LAN

The TCP room binds loopback. Two flags open it to a local network, on the web
launcher or as `GLOWCAP_ROOMS_BIND` and `GLOWCAP_ROOMS_ANNOUNCE_HOST` on the
server:

```sh
zig build rooms-web -Dtransport=tcp -- --bind=0.0.0.0 --announce-host=192.168.1.20
```

`--bind` is where the server listens. `--announce-host` is the name it prints
and advertises. TCP is cleartext, so everyone on that network can read the
room. Beyond a trusted LAN, use iroh.

Serve the page from a trustworthy origin. Bare network HTTP could be replaced
before the page becomes a peer, and browsers withhold APIs Rooms needs there,
so the page refuses that origin and says so. From another machine, forward the
web port (`ssh -N -L 8080:127.0.0.1:8080 development-host`)
and open `http://localhost:8080`. On a Tailscale host,
`tailscale serve --bg 8080` gives the page an HTTPS name inside the tailnet.

The Vite dev server behind `zig build rooms-dev` checks the Host header. It
allows an address or `localhost`, and names under `ts.net` by default, so a
MagicDNS name and `tailscale serve` both reach it. Any other name has to be
listed: `GLOWCAP_ROOMS_DEV_ALLOWED_HOSTS` replaces the default with a
comma-separated list, and `GLOWCAP_ROOMS_DEV_HOST` is where it listens (the
devcontainer sets `0.0.0.0`).

The dev front tells its backend the address browsers reach it at, as
`--http-public`: `http://localhost:<port>/` for the port Vite listens on, or
`GLOWCAP_ROOMS_DEV_HTTP_PUBLIC` where something publishes that port at another
address, as the devcontainer does. The backend prints that address as `web ui`
and its shared session treats a relay route there as the front's own relay.
Where the backend cannot reach that address itself, as in the devcontainer,
open the page at exactly that address. A browser at another name for the same
machine, such as `127.0.0.1` for `localhost`, advertises a relay route under
that name, which the shared session dials as a foreign relay and cannot reach.

`GLOWCAP_ROOMS_DEV_TRACE_CONNECT` and `GLOWCAP_ROOMS_DEV_TRACE_PUBLISH` supply
advertised trace routes for the development backend. The dev front passes them
as `--trace-connect` and `--trace-publish`. The server validates the endpoints.

Your own value wins over each of these three defaults, given as the flag or
as the server's variable, such as `GLOWCAP_ROOMS_HTTP_PUBLIC`. The
devcontainer sets the three for its published host ports, without changing
other server launches.

### As an onion service

`zig build rooms-web -Dtransport=onion` publishes the directory as a Tor
onion service, while the page itself is served over HTTP.

- The launcher starts a private Tor and stops it when the process ends. To use
  a Tor you already run instead, set `GLOWCAP_ONION_SOCKS` and
  `GLOWCAP_ONION_CONTROL`.
- The onion address comes from the service key, stored as `onion-key` in the
  state directory. Set `GLOWCAP_ROOMS_STATE` when the address must survive a
  restart.
- Tor reports the address before it publishes the service descriptor. An
  outside peer may need a few seconds of retries after the
  `ROOMS-SERVER-LISTENING` line, but this page's own tabs reach the room at
  once through the relay's local forward.
- A terminal client needs an onion-capable runtime to dial through Tor.
  `demos/onion_demo.ts` is a working example.

### With a Goblins vat

A Spritely Goblins vat speaks the OCapN v1.0 baseline and joins the same room
as the glowcap members, each connection on the profile its two ends agree on.
[Bringing a Goblins vat into the room](goblins-vat.md) is the walkthrough.

## The browser peer and the relay

The page loads the Rooms application as WebAssembly, linked with glowcap's
Host. It is an OCapN peer: it dials the directory, holds room references,
hosts inbox objects, and redeems introductions itself. A browser cannot open
raw TCP or iroh sockets, so `rooms-web` exposes a WebSocket byte relay:

```text
browser peer ──WebSocket /relay──▶ rooms-web ──TCP, iroh, or onion──▶ peer
```

The relay does not parse CapTP and holds no application references, but the
browser has to trust it. The browser leg is cleartext, so the relay could read
every frame. On an iroh route, the relay's QUIC connection checks the far
node's key and the browser takes its word.

The relay admits only destinations the deployment allows:

- the supervised directory
- an operator-listed TCP peer (`GLOWCAP_RELAY_TCP_PEERS`)
- any key-verified iroh node
- the supervised onion service's own local endpoint
- a peer registered for rendezvous

It refuses a dial or registration whose `Origin` names a host other than the
one it was asked on, so a page from elsewhere cannot use a reader's relay. A
request with no `Origin` (every non-browser client) passes. The page the
website publishes, `https://glowcap.org/rooms/app/`, is listed by default. To
serve another Rooms page hosted elsewhere, such as a static export, list it
with `--allow-origin` or `GLOWCAP_RELAY_ALLOW_ORIGINS` (comma-separated, for
example `--allow-origin=https://rooms.example,http://127.0.0.1:8093`), which
replaces the default, and an empty value lists none.

A listed origin may also read `locator`, `ice`, and link previews. A page uses
one Rooms server for its relay, its registration, its link previews, and the
directory a blank address means. It is the server that sent the page unless
the browser chose another under **Settings**, **Connection**, or accepted a
link carrying `?server=<address>`.

A listed page address, the default included, is also printed as a link that
opens that page with this server once it is ready. The page asks once before
it uses the offered server.
With `--session-state` on iroh, TCP, or a relay door, it also prints a link
that opens the page with this server's shared session filled in, ready to
attach. The session
link is a capability, so it rides after the `#`, which browsers never send to
the page's host, and the page takes it out of the address before anything else
runs.

Browsers treat `localhost` and `127.0.0.1` as different origins, so list the
one in the address bar. The server prints the exact option when it turns a
page away.

`zig build site-rooms-page` exports the page into `site/assets/rooms/app`,
with no Rooms server behind it. `zig build site` and `zig build site-serve`
carry it from there at `/rooms/app/`, the address the pages workflow deploys.
To use the preview with a local server, start that server with
`--allow-origin=<the preview's address>/rooms/app/` and open the link it
prints. A host that serves one file per address answers a path below the page
with the site's 404 page, which hands the path back to the page as `?path=`.
Zine's preview answers such a path with its own page.

The export is the page as of its last build, so a fix is checked by rerunning
`zig build site-rooms-page` and replaying the reported steps against it.

Browser peers also register a rendezvous identity with the relay, so another
tab or process can open a fresh connection to the held WebSocket without the
room in the message path. By default (**Fastest**) a page with a Rooms server
advertises one identity route naming WebRTC and the relay, and a dialing Host
races them. A page with no server advertises WebRTC alone. Over WebRTC,
direct messages cross a DataChannel between the two tabs, and the directory
carries only the offer, answer, and candidates. A page opened with `?dm=relay`,
or with **Through the server** chosen in Settings, sends them through the relay
as Noise ciphertext. `?dm=webrtc` chooses **Browser to browser**.

## Validation boundaries

The page parses JSON at three boundaries, each with its own proof strength:

- **Peer wire payloads** are fully validated at ingress. The zod schemas in
  `lib/` (the `zod/mini` idioms of `lib/schema.ts`) prove shape and content
  limits together, and the TypeScript type derives from the schema.
- **Rust-to-TypeScript projections** come from the same build, so their
  schemas prove only the envelope the runtime fabricates: kind tags, strings,
  booleans, enums, numbers and coordinates. Payloads Rust already holds as
  typed values ride through as `z.custom<T>` with their owning lib schema named
  in a comment. Re-checking peer-wire content limits here could only drop a
  notice Rust already accepted.
- **Values the page produced and reads back later**, such as retained commands
  and flat string receipts, use plain type guards. A receipt whose Rust
  producer is a tagged enum (such as `results::Direct`) has a field set per
  variant: prove the tag first, then only that variant's fields. A pending
  receipt carries nothing but its tag.

At every boundary a malformed answer names a defect in the shared build. It
throws, or a live-stream notice degrades to no effect, and it is never cast
into place.

Mocks in `apps/rooms/test/` mirror the producer's canonical serialization,
because a page interface is not the serialization authority. The retained
command tuple's base revision is a JSON number, as
`application/src/session/command.rs` writes it. Match the producer's field
names and nullable `Option` values too: the activity reader supplies
`history: null` for unrecorded messages, and discovery snapshots carry an
`omitted` count.

`ActivityDelivery` validates each notice once, and readiness and presentation
then share the same value. Handles inside it keep their identities on the way
through. Completing a result prepares the original request and receipt once per
attempt. A workspace conflict rebuilds the change around that same input, and
it never decodes a second request or sends the effect again.

Compose schemas without annotating them: `z.ZodMiniType<T>` erases the
internals `z.discriminatedUnion` needs at composition time. Let the use site
hold a schema's output to its hand-written type.

## The objects

The directory owns discovery and introductions. `open(name)` and
`enter(name)` answer a room entrance reference. `list()` reports populated
rooms and `watch(inbox)` pushes directory changes. `register(...)` records a
member's dialable identity. `introduce(nick)` answers the inbox that member
minted for this caller.

An entrance grants a nickname when `subscribe(nick, inbox)` succeeds, and
answers four things: the membership seat, which kind of seat it is
(`participant` or `observer`), the subject facet, and the files facet. Every
later membership verb (`post`, `leave`, `away`, `typing`) goes to the seat, so a
post needs no sender field: the seat is the membership. Leaving or
disconnecting releases the nickname.

`typing(on)` is a level the room relays to the other members and never
records. The room holds it for `TYPING_CLEAR_MS` and a reader shows it that
long, so a member still typing says so again every `TYPING_RENEW_MS`, and a
reader drops an indicator nobody renewed. `room/membership.rs` in the
application crate owns the three typing durations and their order. A posted
line ends its author's typing. The room ends its hold with no notice, and a
client that shows typing clears the author's indicator when the line arrives,
so a line needs no `typing(false)`, and a client whose member is still typing
when their own line lands says so again. A client clears the indicator of a
member who leaves or goes offline the same way.

A session asks the directory about its registered name (`signalCheck`) when
a signaling route starts, after a retry or a failure, before it answers an
offer, and at a workspace change once the last answer has grown old. The
directory withdraws a name without telling its holder.

A managed session forwards what one session source is asked in the order it
was asked: the session host starts an operation only once every earlier one
on the same source has left (`schedule` in `src/loam/hosting/drive.zig`). A
conversation's typing and lines go through one source to one target, so a
typing start made before a line arrives before it and the line ends it, and
the page sends no stop after a line. The order holds on one connection. A
direct conversation that changes routes between a start and its line can
show the author typing until the reader's wait ends.

A line costs the sender one `post` and its answer, and each member one
`notify`, the sender's own included. A typing level from a managed session
costs one call and its answer, and each other member one `notify`. The answer
is there because a session forwards every operation as a call. Arriving in a
room is told as separate notices: what the room carries, its policy, its
listing, the join, the roster, who is offline, one notice per member who is
away, and the subject.

The subject facet carries `setSubject(description, link?)`.

A subject is a description every client can show. It may also carry the
sturdyref of an object the room is about, such as a shared board or a game.
The Rooms server parses the link before it accepts it and shares it with
everyone who reads the room, but it never calls the object. Whoever set the
link hosts the object and decides what the shared reference may do. A description
never starts with `ocapn://`, so typed text such as
`/subject ocapn://… the board` or an IRC `TOPIC` always tells the link from
the words describing it.

The files facet is the same idea for files: `attach` and `postFiles` go to it,
a room hands it out when it can hold bytes and answers null when it cannot,
which is how a room bridged to IRC says so. The page draws the attach control
from whether the membership holds that facet.

`post` answers a reference to the line it made, and holding that reference
is the authority to `edit(text)` or `withdraw()` that one line. `postFiles`
answers the same kind of reference, which also takes `refile`. Line references restart with a room generation and never enter
durable history, so a new room cannot govern a row restored from an earlier
one. A line's id is kept and numbers on after a restore, for display and provenance, never authority.

Direct inboxes follow the same rule. `dm(text)` carries no claimed sender
because each inbox was minted for one introduced peer, and a conversation is
keyed by that introduction rather than by the nickname. `dm` answers a line
handle minted by the receiver, and the handle lives on the direct connection,
so a line whose connection has gone cannot be changed. Either side can send
messages, typing, room invitations, or archive shares across the connection,
whichever side opened it.

A member-owned archive is one more ordinary object, defined in
`lib/archive/protocol.ts`. `put(record)` inserts or replaces one line or
standing, keyed by its recorder source, conversation generation, and record id.
`read(filter, afterRevision, limit)` returns a bounded page.
`narrow(filter, access)` returns a facet whose scope can only shrink and whose
write authority can only be removed. The browser store, the archive service, and the session
service all implement it.

The site's [protocol page](https://glowcap.org/rooms/protocol/)
walks through each object with its lifetime. `lib/protocol.ts` is the
specification a person reads. `tools/gen/rooms_protocol.zig` declares the
wire grammar once and `zig build gen-rooms-protocol` writes the application
and client projections, so a new notification kind is one edit.

## Media

The composer keeps selected files local. Send asks the room for one upload
reference per file, publishes their records as one message, then fills the
references concurrently in chunks of `files::CHUNK_BYTES`. Every member can
start reading the room-hosted blob at once, and a read at the moving edge parks
until the next bytes arrive. Holding an upload reference is the authority to
fill that file, so `write` never names who is uploading.

The room hosts the bytes because a sender-hosted file would need every
recipient to dial the sender, which a browser tab cannot answer without
signaling per viewer, and the file would vanish when the sender's tab closed.
The server therefore enforces limits:

- `FileLimits` in `rust/application/src/files.rs` bounds pending bytes, held
  bytes, and file counts, server-wide and per room.
- `UPLOAD_IDLE_MS` reclaims an upload that declared a size and stopped
  sending it. The window starts again each time the bytes received reach a
  multiple of the chunk size.
- A dropped file's reference stays valid and answers `blob-expired`.
- Bytes still being uploaded are refused rather than evicted, because their
  message may already be visible.
- A file too large for the page to keep at all is refused before the composer
  clears.

## Present boundaries

- The session chooser shows **Sign in**, marked **Not available**, with no
  action. Server-kept sessions reachable from any device with an account do not
  exist.
- `web/ui/emoji.ts` is a curated table, the one authority the tray, `:code:`
  substitution, and completion derive from. Widening it means a generator over
  a pinned CLDR-backed dataset.
- IRC stays at the application edge. Carrying CapTP itself over IRC is
  refused: a 512-byte line protocol with a server that may inject cannot keep
  an OCapN session insertable only by its participants.
  [ADR-0043](../../docs/decisions/adr/ADR-0043-rooms-identity-and-authority.md)
  records the edges.
- Peering is one handed authority, not a server link. A room's sturdyref is
  restored once on the source, and the destination keeps one foreign row
  until its lease revokes it or the publisher's session ends.

## Source map

| Path | Owns |
| --- | --- |
| `rust/application/` | Portable policy: documents, grants, the room protocol, files, the archive, the session, the server |
| `rust/glowcap/` | The Rooms protocol clients over the Rust binding |
| `rust/runtime/` | Shared execution and its typed failure boundary: session commands, directory supervision, rooms, direct messages, archives |
| `rust/platform/` | Tokio, entropy, leased storage, listeners, TLS, WebSocket channels, WebRTC signaling through a directory |
| `rust/services/` | The room server, session peer, archive peer, IRC edges, web server, and interactive client |
| `rust/browser/` | The Wasm application: session controllers, storage, signaling, transport |
| `rust/proofs/` | The application contracts replayed from fixtures, in a process and in Wasm |
| `rust/product/` | Private executable entry points, workspace and roster supervision, and process proofs |
| `rust/testing/` | Test support the crates share, listed in the [crate map](rust/README.md) |
| `web/ui/` | The browser page: React components, the store, the session projection |
| `web/compiler.json` | The production compiler invocation and additional source-identity inputs |
| `deno.json` | TypeScript dependencies and checks for the application |
| `web/vite.config.ts` | Browser bundling and the development server |
| `web/dev.ts`, `web/dev_bot.ts` | The internal process owner called by `zig build rooms-dev`, and the dev bots it runs |
| `web/deploy/` | The Compose deployment |
| `lib/` | The Rooms protocol as TypeScript, for the Deno client, the demos, and the tests |
| `lib/text/` | Every sentence the page shows a reader |
| `clients/` | One terminal client per language beside its generated protocol table |
| `irc/` | The IRC bridge and gateway, and the TypeScript test consumer's line grammar |
| `demos/` | The scripted scenarios |
| `test/` | The Deno unit tests, the page scenes, and the browser proofs |

The [Rust workspace guide](rust/README.md) describes each crate.
