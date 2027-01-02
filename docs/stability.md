---
type: living
description: The checks behind each area of glowcap and what they leave open.
sources:
  - resource: /ci/groups.py
  - resource: /.github/workflows/check.yml
  - resource: /test/
---

# What you can depend on

A passing check covers the commit and configuration it exercised. The
[release policy](maintaining.md#release-status) covers compatibility and
upgrades.

## Checks by area

| Area | Evidence | What remains |
| --- | --- | --- |
| Protocol core | The upstream OCapN suite and live Goblins peers exercise the 1.0 model, session, engine, calls, promises, and all three handoff roles. [Community review](community-review.md) lists each check. The next conformance lane adapts upstream assertions to the merged operation shapes and adds draft wire cases with the retained hello. | No independent production peer exercises the next profile. The crypto transition remains deferred. Community review lists the other exact gaps. |
| Syrup | Fixtures are regenerated with upstream Syrup encoders and compared byte for byte. | None known in the supported message set. |
| Cap'n Proto | In-tree golden frames and cross-codec tests run under `zig build check`. | No check uses an outside Cap'n Proto implementation to validate the wire format. |
| `tcp` | Live Goblins interoperability runs over glowcap's cleartext TCP adapter. | Goblins ships onion rather than TCP. The channel is cleartext and the peer proves no identity. |
| `iroh` | `iroh-session`, relay checks, and `iroh-driver-provider` use real iroh endpoints. Python and Rust also dial a real endpoint through an installed iroh provider. The recurring `goblins-iroh` check reaches a Goblins vat through glowcap's adapter. | Two-NAT hole-punching is not in CI, and dial-by-id over the public n0 relays runs on demand. Goblins ships no iroh netlayer of its own. |
| `clear-tcp` and `inproc` | In-tree restart, refusal, and end-to-end netlayer tests run under `check`. | No outside peer speaks these transport symbols. `inproc` is test-only. |
| `noise-tcp` | In-tree sealed-channel and netlayer tests run under `check`. Pinned handshake vectors match an independent implementation, and `driver/sealed_name_rules_test.zig` holds a sealed name against an opponent who breaks elliptic curves. `driver.Session` and `Server`, the C driver loop, and the Rust, TypeScript, Python, and Racket bindings dial and listen on it. | Interoperability with another CapTP implementation is untested. |
| `clear-relay` | In-tree netlayer tests run under `check`. The recurring `bindings-clear-relay-rendezvous` and `zig-clear-relay-register` checks cold-dial a registered, non-listening peer through the reference relay. | The channel is cleartext and unauthenticated. |
| `noise-relay` | In-tree tests keep CapTP plaintext off the relay. Recurring checks cover hostname and unknown-CA refusal from every relay binding, real local certificate chains, and a Chromium Wasm peer over local WSS. | Interoperability with another CapTP implementation is untested. Public-certificate and non-Linux checks remain open. |
| `onion` | Fake-daemon tests drive the blocking resident, provider lifecycle, completion adapter, and every onion binding. Live checks cover two glowcap peers, both Goblins directions, the portable upstream suite plus the strict abort probe, fresh-process service restoration, and Rooms with two independent clients. | Live Tor checks need Tor and outbound network, so they run on demand. No live scale run is recorded. |
| `webrtc` | Rust library tests (`transports/webrtc/src/tests.rs`) cover flow control, size limits, and teardown. The recurring `webrtc-loop` and `webrtc-redeem` checks exercise Host adoption of many DataChannels and three-party redemption. The recurring `rooms-web-dm-webrtc` proof direct-messages two Chromium members over a DataChannel. The recurring `webrtc-mesh`, `webrtc-browser-peer`, and `webrtc-browser-to-browser` checks cover a signaling hub, a browser-to-Zig session, and a browser-to-browser session. | Interoperability with another CapTP implementation is untested. |
| C ABI | Header parity, layouts, ownership, archives, and all binding consumers run in-tree. `c-sdk-pack` also safely extracts its tarball off-tree, then compiles and runs an independent C consumer for each self-contained static archive and one across the packaged shared libraries. These test programs are maintained in this repository. | These consumers check packaging, linkage, version, and archive identity. Behavioral interoperability still runs through the bindings rather than an external C implementation. The macOS library-pinning hook is unverified. |
| Rooms host package | `glowcap-pack` checks the extracted runtime and skill links, then drives HTTP bootstrap, encrypted iroh, multiple rooms and DMs, observer failure and unread restart without checkout tooling. Damaged-package fixtures run in `check`. | Linux and macOS release runners exercise their own artifacts. This does not prove a particular public deployment's reachability, macOS download approval, or a model harness's continuing wake behavior. |
| [Swift binding](../bindings/swift/README.md) | `swift-test` checks both directions against Zig on `noise-tcp`, `clear-tcp` and `tcp`, including repeated calls and cleanup. Swift peers cover direct iroh and onion through a fake daemon. | Live Tor, public iroh discovery, physical Apple devices, signed distribution, handoff and live Goblins interop remain unverified. |
| Rust, TypeScript, Python, and Racket bindings | Each binding holds live Goblins sessions in both directions and takes both handoff roles, as community review details. | Bun cannot host the driver loop. |
| TypeScript on Bun | `bun-test` covers Host identity and lifetime, locator and sturdyref ABI calls, and that Bun refuses driver listeners before allocating a loop. | Bun's synchronous FFI cannot host the C driver or blocking transport lifecycles. No Goblins check runs on Bun. |
| Zig package | `consumer-check` builds core-only and every public module from a Zig-fetched source archive on Linux. The core build blocks Cargo, Bash, and curl. | Zig still resolves LMDB and SQLite sources for core-only use. Optional-module cross-compilation is unchecked. |
| Zig driver and actor layer | Session, Host, handoff, turn-loop, hosting, and snapshot tests run under `check`. | These are glowcap's own APIs with no outside implementation to compare. |
| Loam storage | Shared storage scenarios run on SQLite and LMDB. Crash and I/O-fault probes check recovery, and C, Rust, and browser tests exercise the foreign interfaces. [Storage failure coverage](#storage-failure-coverage) details their scope. | Power loss and arbitrary corruption are untested. A process abort stops every owner in that process. |
| Distributed GC | Zig, Rust, TypeScript, Python and Racket check explicit release against live Goblins. The bindings also check automatic cleanup with the session open. | The collector controls timing. Use explicit release for deterministic cleanup. |
| Relay | Deno, Python, Rust, and Racket run TCP, backpressure, idle-reclaim, and iroh checks. Each relay also forwards a Wasm peer's session to a live Goblins TCP vat. | The Goblins proof uses local WebSocket connections and Deno to run Wasm. |
| Rooms | `goblins-rooms` and `goblins-rooms-irc` put a real Goblins vat in a room, as community review details. The recurring `demo-rooms` tour puts every one-shot client in one room. `rooms-web-proofs` runs every shipped-page journey in Chromium. In-tree checks cover room authority, operator revocation, the bounded browser state bundle, archives, and a durable session peer with two attached OCapN clients. | Installed iPhone Home Screen relaunch needs a [device check](roadmap.md#waiting-on-hardware-or-a-hostname). Bot process proofs use scripted model responses. Provider throughput depends on the chosen service and workload. |
| CLI and MCP | In-tree command, exit-code, deadline, and listen/call tests run under `check`. | No independent tool drives the CLI as a compatibility test. |
| Browser WebAssembly | JavaScript-to-Wasm handshake and ABI checks run in CI. The recurring `web-peer-test` drives a Chromium Wasm peer and proves Zig-peer-to-browser Noise rendezvous over local WSS. The recurring `ocapnviz-live-browser` drives the production visualizer bundle as an OCapN peer. | Public-certificate WSS scenarios are unsupported as named above. |
| Linux | The full CI sequence runs on Linux. TCP completion loops exercise io_uring when the host provides its required facilities and otherwise exercise the epoll fallback. Selection and its reasons are tested separately. | The recorded 500,000-session result used io_uring. No equivalent epoll scale result or claim exists. |
| macOS | The macOS CI job runs `infrastructure-check`, then `zig build test loam-lmdb-test loam-sqlite-test` and the `loam-*-crash-test` process-loss probes. A [recorded run](#storage-failure-coverage) passed this scope. | `zig build check` and the external-runtime matrix remain Linux-only. |
| Windows | Nothing. | Windows and an IOCP completion backend are not implemented. |
| Untrusted-input and mutation tests | Bounded malformed-input tests and coverage-guided mutation runs cover codecs, framing, the Noise handshake and sealed channel, sessions, handoff, locators, the host, actors, and persistent collections. The protocol core and actors tests also run under valgrind, and the whole suite runs in ReleaseSafe. | The per-push fuzz budget is shallow and the nightly search is one machine for a few hours, and most assertions are written by glowcap. |

Each check establishes a specific result. A live iroh endpoint tests transport
behavior. A live Goblins session tests agreement between CapTP implementations.
Neither establishes API stability.

These results hold only when the
[checks workflow](https://github.com/glowcap-org/glowcap/actions/workflows/check.yml)
is green for the commit you are evaluating.

## Storage failure coverage

Loam's process-kill probes interrupt writes, actor turns, managed changes,
collection and compaction, then reopen the store in a fresh process. Linux
I/O-fault probes inject failed and short reads and writes, failed syncs, and
truncated data files. They check atomic records, commit outcomes, and reads
whose backing file changes while the caller still holds a value.

These tests do not cover power loss, reordered writes, faults in the engines'
mapped coordination files, or arbitrary damaged pages. Read tests empty
Loam's record cache, not the OS file cache. See the
[disk requirements](loam/store.md#what-must-survive-a-restart) for the flush
and device assumptions each engine makes.

The [owner retirement test](../test/loam/access/maintenance_hosted_cases.zig)
runs on Volatile, SQLite and LMDB. It withholds the result of a write
before or after commit and also tests an explicit refusal. An ordinary
actor answers and a second Store commits on the same Host while the
first caller waits. After [recovery](loam/store.md#when-a-writes-outcome-is-unknown),
retrying the same request leaves exactly one retirement. A late completion
cannot settle the next owner's write.

The application runs the [worker](../src/loam/hosting/worker.zig). These
tests simulate a missing result once the backend has stopped using the
batch. A timeout alone cannot establish that. A process abort stops all
actors, including those using other Stores.

The [churn test](../test/loam/access/maintenance_cases.zig) repeats 32
cycles of creating, sharing, deleting and revoking. After cleanup, the
parent stays active with no children, the removed grant reports `Gone`
and the next identifiers keep advancing. SQLite and LMDB repeat those
checks after closing and reopening the store.

The [C/Rust guide](loam/c-and-rust.md#tests) owns foreign-interface test
coverage, including the browser. Rooms additionally checks cold session
graph reopening on both disk engines and page reload under Chromium.
The [roadmap](roadmap.md) tracks work to extend this evidence.

On October 29, 2026, `fe2d45312` passed `zig build infrastructure-check`
and `zig build test loam-lmdb-test loam-sqlite-test` with the Loam crash probes
on macOS 15 in [this run](https://github.com/glowcap-org/glowcap/actions/runs/40926693326/job/123633985101).
The [macos-runtime workflow](../.github/workflows/check.yml) records the full
commands and options.

## Measurement coverage

Use the [dated performance reports](https://glowcap.org/performance/) to
estimate costs on the machine described there. To check a change on your
own machine, [alternate runs of the two revisions](../bench/README.md#against-a-base-revision).
The following checks answer different questions.

| Question | Check |
| --- | --- |
| Did a change exceed a memory or copy budget? | `zig build check` includes tests that count allocations, copies and bytes in selected data structures. |
| Did dispatch or sending a call get much slower? | `zig build perf-check` times those operations in ReleaseFast and checks how cleanup scales. |
| Can another client's pending work make disconnection expensive? | `zig build callgrind-check` compares instruction counts and checks that the other client's deliveries stay queued. |
| Did a test access invalid memory or leak it? | `zig build test-memcheck` runs protocol and actor tests under Valgrind. |

See the [session cleanup workloads](../bench/README.md#session-cleanup-under-load)
for the exact comparisons and limits.


Storage benchmarks do not measure open-loop arrival rates, maximum throughput,
real transport latency or a cold OS page cache. The [Chromium proof](loam/browser.md#measuring-indexeddb)
can time IndexedDB transactions and frame callbacks.
The [access measurements](loam/access-storage.md#performance-contract-and-measurements)
cover grant changes, reader delays and cleanup on both disk engines.
No managed-owner 500,000-session result is established.

## Which checks recur

[`ci/groups.py`](../ci/groups.py) lists every check full validation runs.
The [CI guide](../CONTRIBUTING.md#continuous-integration) explains when the
workflow runs the full sequence and how development runs select checks by
changed files. A successful development run covers only its selected jobs.
Checks outside the full sequence run manually, so regressions can survive
until somebody runs them.
