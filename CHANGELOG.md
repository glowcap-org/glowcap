# Changelog

Every release lists what changed for people using glowcap, in the form
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) describes. The
release notes on each [GitHub release](https://github.com/glowcap-org/glowcap/releases)
open with that version's section, so a release needs its section here first.
glowcap is alpha software, and a minor or patch version can change APIs, ABIs,
and storage formats before 1.0.
Releases before 0.1.10 are in the
[earlier changelog](docs/history/CHANGELOG.md).

## [Unreleased]

### Before upgrading Rooms

**Open each room you want to keep within five minutes of starting
the upgraded server.** This applies to existing public and private rooms.
Leave a shared session joined if the room should stay open between visits.

Rooms now [deletes a room](apps/rooms/limitations.md#keeping-a-room) once
nobody holds a seat. Its messages, links and settings disappear and the
name becomes available again. IRC rooms stay with their bridge.

**Leave** gives up your seat immediately. If you lose your connection,
Rooms holds your seat for five minutes. Closing a tab leaves your seat
intact while your shared session stays connected.

Back up session state before upgrading. If a bot still has work from before
0.1.9, run it on 0.1.9 until `bot status` shows no unsettled work. Upgrade
the server first, followed by the session service, page and bots. To roll
back, restore the pre-upgrade backup.

When the updated page opens a workspace, links made with **Share this session**
stop working. Use **Settings → Session → Share…** to reconnect those devices.
You can choose permissions and pause or revoke each new link. Links made
under **Session access** still work.

### Connecting to other peers

`keyed-tcp` and `keyed-relay` are now `clear-tcp` and `clear-relay`.
Update both peers, rebuild bindings and replace saved links for these two
transports. The key names the destination. Anyone on the path can still
read or change messages. Use `noise-tcp` or `noise-relay` for a sealed connection.

Upgrade both ends of `noise-tcp` and `noise-relay` together. Replace saved
addresses and sealed Rooms links. A [sealed peer name](docs/decisions/adr/ADR-0082-hybrid-sealed-identity.md)
now has 128 hex digits, combining the Ed25519 key with a fingerprint of the
ML-DSA-87 key. Both keys sign the handshake. Cap'n Proto peers also need a
coordinated upgrade because handoffs now carry the exact bytes the giver signed.

### Running a service

Use `glowcap apps rooms session memory --dir DIR` to check a session’s
memory use. Set `--limit` in bytes or use `--limit startup` to recover
through the local socket even when the Host refuses new calls.

You can [limit a Host’s memory](docs/limits.md) in Zig, C, Rust, TypeScript,
Python and Racket. Under pressure the Host returns unused buffers and gives
stalled reads and writes time to finish. After five seconds by default it can
close a session. The [selection policy](docs/limits.md#which-session-closes)
weighs memory held, stalled output and calls the Host is waiting on. Tune
the wait and the session floor while the Host runs. The floor lets small
sessions keep making calls when the Host would otherwise refuse new work.

Loam collects unreachable data automatically in a limited store. It can
[refuse growth](docs/loam/store.md#when-a-store-fills) while space remains
so you can still delete data, revoke access and collect. If a commit ended
with an unknown outcome, free space and recover the pending write before
retrying. If you set `max_changes`, count pages removed during graph
replacement as well as those written.

### Rooms

A [deployment target](apps/rooms/web/deploy/configure.md#upgrade-a-saved-target)
describes rooms, memberships, bots and who operates them. Replace the old
`operations` and `operate_bots` switches with directory assignments and
per-bot `operators`. Set each bot’s `state`. OpenTofu can validate the file.
Review the plan against the running deployment in **Operator → Deployment**
or with the CLI.

Omitting a managed bot proposes permanent removal. To keep the bot, run
`glowcap apps rooms deployment configure --dir DIR --unmanage KEY` and
confirm the plan before omitting it. Bots you created independently stay
unmanaged until you adopt them. A full reset covers both groups.

You can watch a room before joining, see when the member list is unavailable
and keep a draft while switching conversations. If a send loses its reply,
Rooms marks the message **Not confirmed** so you can check before resending.

In a [bot conversation](docs/rooms/bot.md), choose the model and effort
before the first message. A pending question survives a reconnect. You can
also [connect an external agent](docs/rooms/external-agent.md) to Rooms.

### Updating an application

Rebuild the C library, storage engines, transport providers, Wasm and bindings
together. If you keep libraries outside the package, point
[`GLOWCAP_LIB_DIR`](bindings/PACKAGING.md#download-behavior) at the directory
containing the whole set. Custom release mirrors now require HTTPS.

Keep a reference to each actor you need to answer calls. Actors created by a
session’s `spawn` can now be collected as soon as the last local and exported
references are gone. Previously a long-lived session retained every actor
its factories created.

- **Zig** uses `glowcap.crypto` and `glowcap.sealed` directly. Read the
  transport with `session.transportName()`. Use `Node.removePeer` to release
  a peer registration and `Host.releaseSession` for a Host session.
- **C** callers of `glowcap_host_session_transport_closed` must supply
  `transport_end`, `frames_unwritten` and `out_outcome`. Include buffered
  frames you took but haven’t finished writing. Drain actions after taking
  output. Update provider callbacks to match the new header.
- **Rust** replaces `Session::spawn_owned` with `spawn`. Borrow the reference
  in `session.release(&reference)` so you can retry a refusal. After close,
  use `host.release(&reference)`. Check block size and alignment before
  changing your allocator to `unsafe impl ContextAllocator`.
  Install iroh with `endpoint.install(&driver).await?` and use
  `webrtc::provider` or `webrtc::listen` for WebRTC.
- **Python and Racket** use `relay.provider(config)` and `relay-provider` for
  relay connections. These replace the old connectors, including a Racket
  client that accepted any server certificate. Set `trust_pem` or
  `#:trust-pem` for a private root.
  Python rejects out-of-range options instead of wrapping.
- **TypeScript** callers must read a parsed link’s `swissnum` explicitly.
  Spreading or logging the object no longer copies the secret.

### Swift

The [Swift binding](bindings/swift/README.md) can dial, listen and publish an object asynchronously
on `noise-tcp`, `clear-tcp` and `tcp`. Noise TCP is the default. The optional
`Iroh` and `Onion` SwiftPM traits add dialing and listening on those transports.
The two cleartext profiles require explicit selection. Run `zig build swift-test -p zig-out/swift`
with Swift 6.4.4 or newer and Cargo to exercise all five transports.

## [0.1.10] - 2026-12-11

Read the [0.1.10 changes](docs/history/0.1.10/CHANGELOG.md) for security fixes, new features and upgrade instructions.

[Unreleased]: https://github.com/glowcap-org/glowcap/compare/v0.1.10...HEAD
[0.1.10]: https://github.com/glowcap-org/glowcap/compare/v0.1.9...v0.1.10
