---
type: living
description: What to fix first, what each change costs, and which decisions or external evidence it needs.
sources: []
---

# Remaining work

## Development priorities

Fix regressions in protocol behavior, access checks, installation and data
recovery first. Follow the [release procedure](maintaining.md) and the
[alpha policy](maintaining.md#release-status) for public changes.

**First priority** is to keep an interrupted install recoverable and a
failed commit from publishing authority. Verify that the tree promoted to
users passed its checks. In Rooms, preserve a reader's place across reloads.

**Next** measure where time and memory go before changing storage or the
session loop. Use those results to guide the sealed scale run. Complete
the Rooms access rules before sharing infrastructure between sessions.

**Later** expand deployment options and generated interfaces where a real
consumer verifies them. The [milestones](milestones.md) set the goals.
[Stability](stability.md) records missing evidence and [known limitations](boundaries.md)
records the effect on users.

## What starts next

The list goes from least to most engineering work. Within each band, take
the higher priority first. Estimates include tests, consumers and migration.
A review or an external requirement can still block a small change.

### Small and contained

1. **Resume a followed agent line.** Reload a browser while it follows a
   transcript. Require a fresh snapshot, the next update exactly once and
   no extra hold after leaving. The process restart proof already exists.
   See the [agent lines plan](planning/rooms-agent-lines.md).

### Several components

2. **Tie CI evidence to the tree that lands.** Refuse a missing, forged or
   mismatched record for the exact tree entering `dev`. Prove that a valid
   signed record passes. Build provenance on a published asset answers a
   different question. Use the existing `ci/gates.py` records and integrator
   ([plan to plan](planning/plan-to-plan.md)).
3. **Measure session opening.** Separate key derivation, socket setup,
   accept wake and fetch round trip for both transports. In the
   [session report](https://glowcap.org/performance/#live-sessions), explain
   any total above twice the measured component costs or fix its source
   ([plan to plan](planning/plan-to-plan.md)).
4. **Finish agent command handling.** Prove terminal resize and notification
   when a background command ends. Compare the visible structure of a live
   run with each harness recording. Keep model wording out of assertions.
   See the [agent lines](planning/rooms-agent-lines.md) and
   [agent threads](planning/rooms-agent-threads.md) plans and
   [ADR-0077](decisions/adr/ADR-0077-agent-lines.md).

5. **Run held calls after a partner closes.** A byte-fed session that loses
   its transport discards received calls it had not run and reports
   `ReceivedInputDiscarded`. Send calls to Goblins and to glowcap from a
   partner that never reads and then closes, and compare how many run. If
   Goblins runs them all, run them here before the session retires
   ([plan to plan](planning/plan-to-plan.md)).

### Runtime and storage work

6. **Isolate a panic during commit.** Hold unrelated actors active while a
   managed owner commits. Prove recovery or explicit refusal, no premature
   publication and progress for independent owners. The retirement test
   injects a known failed write. A process kill stops every actor. Neither
   exercises this failure ([plan to plan](planning/plan-to-plan.md)).
7. **Unix-socket Tor endpoints.** Carry Unix addresses through the public
   completion backends. Publish an onion service and connect to it using
   Unix sockets for both control and SOCKS. Preserve TCP operation
   ([plan to plan](planning/plan-to-plan.md)).
8. **Measure access under load.** Follow the
    [access storage guide](loam/access-storage.md#performance-contract-and-measurements)
    and [missing load conditions](stability.md#measurement-coverage).
    Measure warm reads by depth, scope selection, descendant growth, reads
    under slow writes, churn and browser responsiveness. Revisit
    [SQLite as default](decisions/adr/ADR-0062-sqlite-default-storage.md)
    if a workload finds its limit ([plan to plan](planning/plan-to-plan.md)).
9. **Prove sealed scale.** Run 500,000 live sessions on `noise-tcp`.
    Give every load connection its own fresh identity and seal the stream
    between its socket and raw peer. Keep the product's duplicate-session
    refusal. Record the setup and completed run beside the
    [cleartext result](https://glowcap.org/performance/#live-sessions)
    ([plan to plan](planning/plan-to-plan.md)).
10. **Stay within memory and storage.** A Host takes one memory limit, and
    a store keeps part of its size so it can still delete, revoke and
    collect when it is full. The [limits guide](limits.md) includes the
    small-container run. The [pressure plan](planning/resource-pressure.md)
    tracks browser flow control, stream shutdown and live Rooms settings.
11. **A browser store without Rust.** Loam in a browser links through the
    Rust binding, which holds the IndexedDB transaction driver, the rows a
    suspended batch waits on and the Web Lock. Loam already decides when
    to measure storage again. Move the remaining driver responsibilities
    behind the Loam C surface as a store companion for WebAssembly whose I/O
    is one JavaScript module, as LMDB and SQLite have companions. Require
    the TypeScript browser binding to open a store through it and the Rust
    binding to call it as it calls the other engines
    ([plan to plan](planning/plan-to-plan.md)).

### Product and interface changes

12. **Integrate Rooms content and access.** Deliver the shared access editor
    with recursive rooms, directory access, branching conversations and
    reorganization. Start with the policy catalog and room-owned grants.
    The [Rooms plan](planning/rooms.md) and
    [interaction contract](planning/rooms-design.md) define acceptance.
    Preserve the [session](rooms/session.md) and
    [committed effect](rooms/session-effects.md) guarantees.
13. **Prove interface generation.** Generate clients and server checks from
    one canonical Syrup description covering capabilities, promises,
    ownership and retained mutations. Compare authoring options and their
    costs before migrating Tasks. Require the Rooms, TypeScript and no-Zig
    consumer proofs before distribution. See the
    [interface plan](planning/interface-definitions.md) and
    [ADR-0069](decisions/adr/ADR-0069-proposed-interface-language.md).

## Waiting on the maintainer

The short checks come first. The design decisions that follow carry
progressively larger implementation costs.

- **Verify repository protection.** Promotion to `main` is active. Confirm
  on GitHub that an unsigned or unchecked push to `main` is refused
  ([repository protection](maintaining.md#repository-protection)). Done when
  the refusal is observed. A successful promotion does not prove refusal
  ([plan to plan](planning/plan-to-plan.md)).
- **Visualizer playback.** Re-measure playback on the reporting machine's
  real GPU with the committed stress corpus. Done when there is no visible
  playhead jump with the work-budget tests green, and the table in
  `apps/ocapnviz/test-data/README.md` gains the new row
  ([plan to plan](planning/plan-to-plan.md)).
- **Resume a bot question.** Decide whether to restore a pending direct
  turn after reload and how an offline asker changes the wait.
  [ADR-0080](decisions/adr/ADR-0080-resume-a-rooms-bot-question.md) is a
  proposal under the [agent lines plan](planning/rooms-agent-lines.md).
- **Primary TypeScript runtime.** Cloudflare ends its development of the Deno
  runtime after a one-year maintenance window that began in October 2026, and
  Bun cannot host the binding's driver loop because its FFI runs on the
  JavaScript thread.
  [ADR-0066](decisions/adr/ADR-0066-proposed-typescript-runtime.md)
  is the proposed record: Bun becomes the primary runtime through one
  Node-API addon that serves Bun and Node, and Deno leaves the toolchain.
  Nothing moves before the record is accepted. The pinned Deno release stays
  the environment of record until then
  ([plan to plan](planning/plan-to-plan.md)).
- **Host multiple Rooms sessions.** Review the
  [hosting plan](planning/rooms-hosting.md) after the policy catalog and
  room-owned grants land. Identify which operations a client needs to
  manage sessions and expose only those through the Host C ABI. Keep
  admission, receipts and recovery in Zig. Prove that sessions remain
  isolated and that each has bounded costs when they share storage,
  transport and execution.

  The [account contract](planning/rooms-hosting-accounts.md) needs separate
  approval. Signing in may restore only access the account explicitly holds.

## Waiting on upstream

The `1.0` profile preserves pinned Goblins interoperability, and
`glowcap-next` tracks the merged draft. The
[conformance manifest](ocapn-conformance.md) records adopted, deferred, and
pending sections independently of the specification reference.
[Upstream watch](upstream-watch.md) holds what glowcap cannot settle alone.

- **Six-field `op:start-session`.** The draft adds `crypto-version`
  and a positive `max-message-size` to the hello. It replaces the structured
  key and signature records with raw bytes. Both profiles share this message
  because a peer sends it before it knows the partner's profile
  ([ADR-0001](decisions/adr/ADR-0001-codec-profiles-and-negotiation.md)), so
  this cannot land in `glowcap-next` alone. Nothing moves until the text names
  one version and both the suite and Goblins speak the same record
  ([upstream watch](upstream-watch.md#session-cryptography-shape)).
  The [transition plan](planning/ocapn-crypto-version-handshake.md) lists what
  must be ready and the steps after that.
- **Paired signatures in the `1.0` profile.** The Goblins-compatible profile
  signs its hello and handoffs with Ed25519 alone, because that is what OCapN
  defines and Goblins speaks. A second algorithm there needs a new OCapN
  cryptographic suite and a Goblins release that speaks it.
  [ADR-0082](decisions/adr/ADR-0082-hybrid-sealed-identity.md#what-stays-ed25519)
  says why both profiles keep one signature today
  ([plan to plan](planning/plan-to-plan.md)).

## Waiting on hardware or a hostname

These checks are ordered by setup and implementation effort.

- **Rooms on the iPhone Home Screen.** On a physical iPhone, enter a draft
  in a room, close the installed app, then reopen it from the Home Screen.
  Verify the same workspace, selected room and unsent text after a normal
  close and after a force quit. Record the iOS version with the result
  ([plan to plan](planning/plan-to-plan.md)).
- **Public-certificate relay URLs.** Local WSS with a fixture authority is
  checked. A public certificate at a real relay hostname is unproven across
  every execution form outside the browser
  ([known limitations](boundaries.md#browser-reachability)). It waits on a
  real relay hostname ([plan to plan](planning/plan-to-plan.md)).
- **Transport deployment coverage.** Exercise iroh between separate NATs,
  including a publishable direct address without a relay. Record the network
  setup and observed route. Record live onion load with its Tor setup,
  session count, and failure behavior. Extend non-Linux relay and runtime
  coverage, including macOS library pinning, when runners are available.
  Public-certificate work is the item above
  ([plan to plan](planning/plan-to-plan.md)).
- **Windows and IOCP.** There is no Windows runtime check and no IOCP backend.
  Windows support needs an IOCP backend that meets the existing
  completion-loop contract in full (`validateBackend` checks it), then live
  tests and release artifacts. It waits on Windows hardware for the checks
  ([plan to plan](planning/plan-to-plan.md)).

## Removed from the work list

**Keep observation read-only.** Adding endpoint controls to a trace grant
would let a reader change the system it observes. Object payloads can
disclose private content or authority. Keep both out of the trace stream
under [ADR-0040](decisions/adr/ADR-0040-trace-observation-authority.md).
An operator who needs control must obtain a separate application grant.

**Keep application policy with applications.** A universal admission token
or identity requirement would constrain anonymous and delegated use.
Applications decide whom to admit and what to record. The
[A2A sketch](planning/glowcap-a2a-on-captp-design.md) describes a possible
adapter. Maintaining a second agent protocol in the core buys no OCapN
interoperability. [ADR-0032](decisions/adr/ADR-0032-cli-and-product-boundaries.md)
keeps that boundary explicit.

**Avoid parallel distribution and reporting systems.** JSR already serves
npm consumers. A second release channel adds credentials and another chance
for versions to diverge. A public evidence ledger, a new version control
workflow and a Rooms contribution portal add no protection to a tree check.
Keep the check independent of all three.

**Require a consumer before adding an interface.** OTLP export and
[interface discovery](planning/interface-discovery.md) have no named
consumer with a missing operation. An exporter belongs in an adapter.
A discovery protocol would need its own authority review.

**Keep the existing transport symbols.** The iroh and WebRTC providers
are linked Rust libraries. Say that in prose. Renaming exported symbols,
headers and build steps solely to replace the term in
[ADR-0021](decisions/adr/ADR-0021-iroh-transport-sidecar.md) would break
consumers without changing ownership or removing a process.
