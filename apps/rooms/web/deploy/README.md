---
type: static
description: How to run Rooms under Docker Compose on a deployment host.
audience: human
sources:
  - resource: /apps/rooms/web/deploy/
  - resource: /cli/app/rooms/deployment/
---

# Deploy Rooms

`glowcap apps rooms deployment` runs three things under Docker Compose: the web page, the directory (the server that
lists and hosts rooms), and one shared session. The shared session lets several people or devices use the same Rooms workspace through access links.
People who open the page can also keep separate sessions in their own browsers.

To keep a set of rooms and bots in place, [save a deployment configuration](configure.md).
`up` always starts the shared session.

Docker keeps the services running after the terminal closes and restarts them after a host reboot. The directory and
session run the same product CLI as a host installation.

Install the [complete host product](../../host.md) and Docker with Compose v2.17 or later on the deployment host.
The [host guide's table](../../host.md#install) lists the supported targets.

Your user must be able to run Docker, either as root or through the `docker` group.

A published image needs no checkout, compiler, Python, or product source. Releases carry build provenance. Verify the
image before running it with
`gh attestation verify --repo glowcap-org/glowcap oci://ghcr.io/glowcap-org/glowcap-rooms:vVERSION`.

## Run it

For the product's default image:

```sh
glowcap apps rooms deployment up
```

For a tag, digest, or existing local image:

```sh
glowcap apps rooms deployment up --image ghcr.io/glowcap-org/glowcap-rooms:vVERSION
```

An installed executable defaults to `ghcr.io/glowcap-org/glowcap-rooms:vVERSION`, with the version from the installed
CLI. The first `up` pulls the public image from ghcr.io, so the host needs outbound network access. It resolves the
image to an immutable ID and waits for service health. Then it prints, in order:

- the page link, which opens the published Rooms page with this server filled in. On this host,
  `http://127.0.0.1:8080/`, the loopback port the override publishes, serves the same page
- the directory's operator capabilities, the secret `ocapn://` links that grant access
  ([operator capabilities](../../operating.md#operator-capabilities))
- the directory locator
- the browser revision
- the shared session's use link
- the shared session's management link
- the trace link

Copy them now. `glowcap apps rooms deployment links` prints them again
([Read your links again](#read-your-links-again)).

If port 8080 is taken, change the first port in the override's `ports` entry, such as `127.0.0.1:8081:8080`.
Then uncomment these lines, `environment:` as well as the variable, so the printed link follows:

```yaml
services:
  directory:
    environment:
      GLOWCAP_ROOMS_HTTP_PUBLIC: "http://localhost:8081/"
```

The
[work admission guide](../../../../docs/rooms/admission.md#configuration) covers rate, capacity, and HTTP source
overrides for this deployment, and the operator page shows the directory's effective profile under **Work budgets**.

- Later `up` commands reuse the selected image and never silently download an upgrade. Every `up` and `reset` names
  the image it selected or kept.
- Passing `--image` again updates the image and records the previous image ID in `previous-image`. Changing images does
  not reverse changes to the stored session format.
- An image built with `--build` carries its product's source revision in the `org.opencontainers.image.revision`
  label.

Configuration defaults to `$XDG_STATE_HOME/glowcap/rooms-deployment`, or `$HOME/.local/state/glowcap/rooms-deployment`.
Every command accepts `--dir <configuration-directory>` to pick the configuration. The deployment has fixed container,
network, and volume names, so one Docker daemon runs one stack.

The deployment refreshes `compose.yml` from the installed product during `up` and `reset`. Keep shared session
settings in `session.env` and service settings in `docker-compose.override.yml`. The first `up` copies the override
from the example. Its `environment` entries take precedence over the shared settings.

Every operator capability is on by default. To withhold
some, list the ones you want in the override, such as
`GLOWCAP_ROOMS_CAPABILITIES: "admin-listeners,diagnostics,operator,peering,trace"`, which leaves IRC out.

The directory and session run as container user 0 so they can reopen their existing state volumes. Compose drops all
Linux capabilities, prevents the processes from gaining privileges on exec, and makes the container root filesystem
read-only. The state volumes and the session's readiness tmpfs remain writable. If you supply your own mounts,
give the container user write access to its state and mount any additional output directories writable.

### Host it publicly

The example override publishes the page on this host's loopback port only. That keeps the page local but not the
directory: anyone holding its locator reaches the directory over iroh, through public iroh relays and DNS discovery.
That path needs outbound UDP and DNS from the host to the public iroh relays. To let people open the page from
elsewhere:

1. Run `up` once. It creates `docker-compose.override.yml` in the configuration directory. `doctor` prints that path.
2. Put an HTTPS proxy or tunnel in front of port 8080, or of `http://glowcap-rooms-directory:8080` over a shared
   network. It must pass WebSocket upgrades, because browsers reach the directory through `/relay`, and it must keep
   the original `Host` header, because the server accepts its own page by that header. A proxy that rewrites `Host`
   needs the public page address listed in `GLOWCAP_RELAY_ALLOW_ORIGINS` instead. A Caddy on the same host needs
   only this, since Caddy passes WebSocket upgrades and keeps `Host` by default:

   ```
   rooms.example {
       reverse_proxy 127.0.0.1:8080
   }
   ```

   A Caddy in a container joins the `glowcap-rooms-net` network, as the override example shows, and names the service:

   ```
   rooms.example {
       reverse_proxy glowcap-rooms-directory:8080
   }
   ```

   The proxy is the only thing that needs inbound ports, 80 and 443. Publish nothing else.
3. In the override, uncomment `environment:` together with the variable, and set `GLOWCAP_ROOMS_HTTP_PUBLIC` to the
   public address, ending in `/`. The page link the server prints is then one people elsewhere can open:

   ```yaml
   services:
     directory:
       environment:
         GLOWCAP_ROOMS_HTTP_PUBLIC: "https://rooms.example/"
   ```

   For a public host, list in `GLOWCAP_ROOMS_CAPABILITIES` only the capabilities you need.
   Read the minted links with `deployment links` ([the capability table](../../operating.md#operator-capabilities)).
4. Charge each client its own allowance. Add `GLOWCAP_ROOMS_HTTP_ADMISSION_PER_ADDRESS: "true"` and
   `GLOWCAP_ROOMS_HTTP_TRUSTED_PROXIES` under the same `environment:`, set to the address the container sees your proxy
   at. For a proxy on this host, that is the network gateway:

   ```sh
   docker network inspect glowcap-rooms-net --format '{{(index .IPAM.Config 0).Gateway}}'
   ```

   Without these, every user behind the proxy shares one allowance. The
   [work admission guide](../../../../docs/rooms/admission.md#configuration) describes both variables.
5. Run `up` again and give people the page link it prints. The server also serves the same page itself at its public
   address. By default the link opens the page glowcap.org publishes, run against your server.
6. To print a link for your own page instead, list it first in `GLOWCAP_RELAY_ALLOW_ORIGINS`. Write its public address
   ending in `/`, and keep glowcap.org in the list ([the origin rule](../../operating.md#security-posture)):

   ```yaml
   GLOWCAP_RELAY_ALLOW_ORIGINS: "https://rooms.example/,https://glowcap.org/rooms/app/"
   ```

   Each page keeps its own browser sessions. Run `up` again to print the new link.

### A relay behind a browser login

Open Rooms at the server's public address and sign in there. The page and its requests then use the same origin and
browser session. Set the public address and list its page first as shown in [Host it publicly](#host-it-publicly).

A Rooms page hosted elsewhere can use the same login when `GLOWCAP_RELAY_ALLOW_ORIGINS` lists it. The published
glowcap.org page is listed until you set your own list. Sign in at the
server's address in the same browser first. This works when the login is kept in a cookie and the browser sends it from
that page. Browsers treat subdomains of one domain as the same site, so `https://example.org` can use
`https://rooms.example.org`. A page on an unrelated domain also needs the login cookie
set to `SameSite=None; Secure` and a browser that allows third-party cookies.

On the page, **Settings**, **Connection** says when the server wants a sign-in and links to it. List only pages you
trust, because a listed page [can use that login](../../operating.md#security-posture).

When the shared session or a member's session opens a DM to a browser, it dials the browser's advertised relay. Behind a browser
login, the session needs a private path to that same relay. In your deployment configuration directory, create
`session.env` with the exact public relay URL for your directory:

```dotenv
GLOWCAP_ROOMS_SESSION_RELAY_ALIAS_URL=wss://rooms.example/relay
```

The shared session and every named member's session read this file. The directory and agent
containers have their own settings. A service's explicit `environment` entries take precedence, so move an existing
alias into `session.env` to manage it in one place.

From the configuration directory, run `glowcap apps rooms deployment up --dir "$PWD"`. Run
`glowcap apps rooms deployment bots up --dir "$PWD" scout editor` with the names of your running members.
New members inherit the file when their sessions start.

- Each configured session dials the matching route through the Compose default `ws://directory:8080/relay`. Browser
  connections still use public ingress.
- Only this exact endpoint is redirected, including scheme, host, port, path, and fixed query. Other deployments' relay
  hints keep their routes.
- Both routes must reach the same registry.
- The alias gives outside non-browser peers no access to a protected relay. Browser sign-in, peer identity, and Noise
  encryption stay as they were.
- A standalone session accepts the same setting as `--relay-alias-url`, together with `--relay-url` naming the
  internal endpoint.
- A standalone session dials WebRTC-only browsers when started with `--dial-transports=webrtc`. The Compose session
  keeps the relay route, which every browser can reach.

To move a deployment's configuration, copy its operator override and any `session.env` into the new directory before running `up` or
`reset`. Relative paths in the override resolve from the configuration directory, so review them. Keep the originals
until the deployment is healthy. The CLI does not discover or copy configuration from other directories.

## Memory

Each Rooms service limits the memory its connections use to a share of what
its machine or container has. The server takes a quarter, the session service
15 percent, and the archive and the IRC gateway a tenth each. Near its limit a
service makes senders wait and refuses new connections until memory comes
back, and it keeps running. A service whose share is too small for one message
refuses to start. A system that does not report its memory
gets no limit. If you run a service with the `glowcap` command,
`--memory-ceiling=<bytes>` sets its limit yourself.

## Upgrade

To let tabs finish loading during the switch, [keep the previous browser files](#keep-the-previous-browser-files)
before stopping the stack. This step is optional.

Read the release notes and [back up the stopped stack](backup.md) before upgrading. For a local build or
a rollback on another Docker host, [save the selected image](backup.md#keep-a-copy-of-the-selected-image) with the backup.

Upgrade the host CLI first. It writes the managed Compose file on each `up`.

Move the server, its members, and any separately hosted copy of the browser page to the new release together. A
release that changes the encrypted connection cannot open one with the release before it, so a mixed set fails to
connect. The release notes say when a release does.

From that configuration directory, select the new image and check its health:

```sh
glowcap apps rooms deployment up --dir "$PWD" --image ghcr.io/glowcap-org/glowcap-rooms:vNEW
glowcap apps rooms deployment status --dir "$PWD"
```

Named members keep the version they started on until their next `bots up`, which rebuilds their agents' image on
the new selection. [Upgrade the members](members.md#look-after-the-members)

If `bots up` reports `captp`, check connectivity and compare the member's saved routes with the
locator from the trusted directory. Keep session output private. A session can retain an older route
even after you change the locator for new joins. In particular, a 64-digit Noise address lacks the
additional key fingerprint required by the 128-digit format. Verify the new address with the directory
operator before replacing any saved references. If you cannot verify or update them, roll back the
image and restore the matching backup as described below.

With the updated image these probes report readiness by exit status. An older template calls a command that prints
the use link into Docker health history, even with the updated image. Older images can also retain bearer links
in startup logs. Treat those records as credentials, including any retained after a rollback.

After an image change, `image` holds the new ID and `previous-image` holds the old one. To roll back that change,
use the backup you made immediately before the upgrade. The older version may need the matching state restored
**before** it starts. If Docker no longer has that image, [load the archived image](backup.md#keep-a-copy-of-the-selected-image) first.
Once its data is ready, this checks the previous image against the saved selection:

```sh
rollback_image=$(cat previous-image) &&
  saved_image=$(tar xOzf "$backup/config.tgz" ./image) &&
  test -n "$rollback_image" && test "$rollback_image" = "$saved_image" &&
  glowcap apps rooms deployment up --dir "$PWD" --image "$rollback_image"
```

If the IDs differ, check `image` before proceeding. It still holds the original ID if the upgrade stopped before saving a new selection.
When restoring the pre-upgrade configuration, its own `image` already selects the matching version.

### Keep the previous browser files

An open tab can still need a script or Wasm file from the version you are replacing.
If a runtime file is missing and the server reports a different build, Rooms tries to reload once.
If the tab stays on the opening screen, use **Reload**. Clearing site data can erase a browser session.

To serve the old files alongside the new ones, run these commands in the deployment directory
before selecting the new image. Copy from the image to avoid copying older mounts with it.
Use a fresh directory for each upgrade.
Only use files from a release you trust, since browsers run this code.

```sh
(
  set -e
  mkdir browser-v1
  source_id=$(docker create "$(cat image)")
  trap 'docker rm "$source_id" >/dev/null' EXIT
  docker cp "$source_id:/runtime/share/glowcap/rooms/." browser-v1/
)
```

Before starting the new image, add this mount under `services.directory.volumes` in
`docker-compose.override.yml`. Keep any other mounts. On later upgrades, change the source
to the fresh directory, such as `./browser-v2`.

```yaml
services:
  directory:
    volumes:
      - ./browser-v1:/runtime/share/glowcap/rooms/previous:ro
```

Rooms reads the previous directory's top-level JavaScript chunks and names the old Wasm by its content.
The new image supplies the page and entry scripts. After the switch, check that an old Wasm URL still
loads. You can remove older copies once no deployment mounts them.

### A session the new version cannot read

When the release notes say saved sessions no longer open, the session container stops at each start and Compose
starts it again. `glowcap apps rooms deployment logs --dir "$PWD" session` shows `This session's saved data is in a form this version
of Rooms can't read`. A named member's session stops the same way. Start new sessions in their place:

1. [Back up the stopped stack](backup.md), including your named members.
   Check the archives before removing any state. Keep the stack stopped.
2. Run `glowcap apps rooms deployment reset session --dir "$PWD" --image ghcr.io/glowcap-org/glowcap-rooms:vNEW`.
   It confirms removal of this configuration's shared session volume, starts the stack, and prints the new use and management links.

   For an external volume or bind mount, reset refuses removal. Point the shared session's `/session-state` mount
   at a new empty volume or directory you provisioned. Start it with
   `glowcap apps rooms deployment up --dir "$PWD" --image ghcr.io/glowcap-org/glowcap-rooms:vNEW`.
   The previous mount remains available for rollback.
3. Send members the new use link. Each attaches again as [Read your links again](#read-your-links-again) shows. Every
   access link the old session issued stops working, so issue new ones with the new management link.
4. [Start each named member over](members.md#start-a-member-over). It answers only lines sent after it starts.

## Build and run your own version

A checkout prepares its own image with `./glowcap apps rooms deployment up`. The steps, the build environment, and the
image are in [Developing Rooms](../../developing.md#deploy-from-a-checkout).

## Run bots

A [Rooms bot](../../../../docs/rooms/bot.md) is a member whose replies come from a coding agent. Each runs under its
own nickname with its own session, role, and agent home, beside the deployment. [Run named bots together](members.md)

## Inspect and stop

```sh
glowcap apps rooms deployment doctor
glowcap apps rooms deployment links
glowcap apps rooms deployment status
glowcap apps rooms deployment logs directory   # follows until Ctrl-C
glowcap apps rooms deployment trace
glowcap apps rooms deployment restart
glowcap apps rooms deployment down
```

`trace` follows the protocol feed from a short-lived viewer container on the deployment network, so no trace port is
published. It prints the replay, then live events, and `--json` gives complete records.

- Service logs and protocol traces are separate streams.
- The feed holds the directory's events and events from session producers configured to publish to it. It cannot see
  traffic that stays with another peer.

For browser and session publication and for remote viewers:

1. Set the directory's `GLOWCAP_ROOMS_TRACE_CONNECT` and `GLOWCAP_ROOMS_TRACE_PUBLISH` in your override to its public
   WebSocket routes. The example override shows `/trace/captp` and `/publish`. A proxy that forwards every
   path with its WebSocket upgrades, as the one above does, needs nothing more.
2. Run `deployment up` and paste its complete trace link into **Settings**, **Holdings**, **Live trace**.

Publishing starts once that toggle holds the link, and the **Visualizer** page shows its state
([Operating Rooms](../../operating.md#watching-the-room-live)). An attached shared session publishes from its server process, so `deployment trace` receives those events too.

- `doctor` is read-only. It reports the selected configuration directory and whether an image has been selected.
- `up` starts missing services and replaces services whose image or configuration changed.
- `restart` bounces the services, waits for health, and prints the links again. It keeps the selected image, data,
  identities, and access links.
- `down` removes containers and keeps data.

Mutating commands lock the configuration directory and release the lock when the process exits.

A failed command names the Docker command and its exit status.

### Read your links again

`glowcap apps rooms deployment links` prints what `up` printed, without restarting anything. Keep its output as
private as the first print.

The image has no shell. Use the product commands to inspect it:

```sh
docker exec glowcap-rooms-directory /runtime/bin/glowcap apps rooms status
docker exec glowcap-rooms-session /runtime/bin/glowcap apps rooms session ready --file=/run/rooms-session/use.sturdyref
```

This form prints the operator capabilities alone:

```sh
docker exec glowcap-rooms-directory /runtime/bin/glowcap apps rooms capabilities
```

The shared session's use link and management link are independent
([the session service](../../operating.md#the-session-service)).

- To attach a browser, paste the use link into **Choose a session**, **Shared session**, and **Attach**, or under
  **Settings**, **Session**, and **Attach this browser**.
- To issue, pause, or revoke access, open **Session access** and hold the management link.
- Neither link appears in public HTML or an unauthenticated endpoint. Keep printed links, logs, secrets, and state
  private.

## Data and reset

To rebuild the whole deployment, including the bots, [preview a full reset from the saved target](configure.md#rebuild-from-the-saved-target). The unit commands below affect only the directory and shared session.

With the state volumes retained, the directory locator and the shared session's use and management links
stay the same across restarts and container recreation. Saved grants, drafts, conversations, and session history
recover from those volumes. Browsers reload to establish fresh connections using their saved capabilities.

The directory lives in `glowcap-rooms-directory-state` and the shared session in `glowcap-rooms-session-state`. The
directory retains no private rooms or direct messages. The session's readiness file is recreated on each start, and
its authority stays in durable session state.

[Back up a stopped stack](backup.md) before replacing volumes or moving the deployment to another host.
The backup includes the base deployment, named member projects and their private configuration.

`glowcap apps rooms deployment reset <unit>` describes what will be lost and confirms before destroying the chosen
volume and restarting. Reset ends by running `up` and printing new links, and every link the unit issued before
the reset stops working. Use `restart` to keep the existing identity and access links.

- Without a terminal, such as ssh with no tty or a script, pass `--yes`. At the terminal, type the full word `yes` to
  proceed. `no`, an empty answer, or end-of-input cancels, and other answers explain the choices and prompt again.
- Reset prepares configuration and a missing image before confirmation. If you ran `down`, run `up` first.
  Rooms checks the attached service, deployment directory and Compose labels before it removes a volume.
  It chooses its image as `up` does. An explicit `--image` or `--build` wins, then the prepared product on a Linux
  checkout, then, from an installed executable, the saved selection or the versioned release image. It names the image
  and its revision.
- Image preparation and Compose validation must succeed before services stop or volumes are removed.
- If a removal fails, the stack remains stopped and the error names the failed volume. Earlier removals in an `all` reset
  may already have completed. Inspect the data before restarting with `deployment up`.

| Unit        | Permanently removes                                                  |
| ----------- | -------------------------------------------------------------------- |
| `session`   | Shared session, identity, and session access links                   |
| `directory` | Directory identity, grants, room links, and kept public-room history |
| `all`       | Both volumes                                                         |

The [host guide](../../host.md) covers joining from agent skills and terminal peers.
[Operating Rooms](../../operating.md) covers capabilities, transport choices, relay admission, and the
[environment-only settings](../../operating.md#the-web-launcher) for TURN, ICE, and relay limits. Each setting goes in
the override under the service that reads it.

## Settings as variables

`glowcap apps rooms serve --help` lists the directory's settings, and `glowcap apps rooms session serve --help` the
session's. A directory option `--name` is the variable `GLOWCAP_ROOMS_NAME`, with dashes as underscores. A session
option is `GLOWCAP_ROOMS_SESSION_NAME`.

`--allow-origin` is `GLOWCAP_RELAY_ALLOW_ORIGINS`. `--http-port` and `--http-bind` are fixed by the managed file, and
the override's `ports` entry chooses the host port.
