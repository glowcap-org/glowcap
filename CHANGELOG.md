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

### Before upgrading

**Rooms now deletes an empty room, including its messages, links and name.**
That includes existing public rooms. Deletion happens when the last member
leaves, or five minutes after the last connection drops. Closing a tab counts
as disconnecting. Choosing **Leave** gives up your seat.

Back up session state first. If a bot still has work from before 0.1.9,
run it on 0.1.9 until `bot status` shows no unsettled work.
Upgrade the server, then the session service,
then the page and bots. **Open each room you want to keep within five minutes
of starting the new server.** Leave a shared session joined to
[keep a room open](apps/rooms/limitations.md#keeping-a-room) between visits.
To roll back, restore the pre-upgrade backup.

When the updated page opens a workspace, links made with **Share this session**
stop working. Use **Settings → Session → Share…** to reconnect those devices.
You can choose permissions and pause or revoke each new link. Links made
under **Session access** still work.

Upgrade both ends of `noise-tcp` and `noise-relay` together. Replace saved
addresses and sealed Rooms links. A [sealed peer name](docs/decisions/adr/ADR-0082-hybrid-sealed-identity.md)
now has 128 hex digits, combining the Ed25519 key with a fingerprint of the
ML-DSA-87 key. Both keys sign the handshake. Cap'n Proto peers also need a
coordinated upgrade because handoffs now carry the exact bytes the giver signed.

### Running a service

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
per-bot `operators`. Set each bot’s `state`. Review the plan in **Operator →
Deployment**, from the CLI or with OpenTofu. Omitting a managed bot proposes
permanent removal. Use `--unmanage KEY` first to keep it. Existing independent
bots stay unmanaged until you adopt them. A full reset covers both groups.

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
containing the whole set.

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
  use `host.release(&reference)`. Implementing `ContextAllocator` now requires
  `unsafe impl`. Check block size and alignment before updating. Install
  iroh with `endpoint.install(&driver).await?`. For WebRTC, use
  `webrtc::provider` or `webrtc::listen`.
- **Python and Racket** use `relay.provider(config)` and `relay-provider` for
  relay connections. Set `trust_pem` or `#:trust-pem` for a private root.
  Python rejects out-of-range options instead of wrapping.
- **TypeScript** callers must read a parsed link’s `swissnum` explicitly.
  Spreading or logging the object no longer copies the secret.

## [0.1.10] - 2026-12-11

Read the [0.1.10 changes](docs/history/0.1.10/CHANGELOG.md) for security fixes, new features and upgrade instructions.

[Unreleased]: https://github.com/glowcap-org/glowcap/compare/v0.1.10...HEAD
[0.1.10]: https://github.com/glowcap-org/glowcap/compare/v0.1.9...v0.1.10
