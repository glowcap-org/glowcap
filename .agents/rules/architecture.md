---
description: "Architecture guardrails: codec-neutral model, authoritative session, sync no-I/O core."
globs: src/**/*.zig, build.zig, include/**/*.h, tools/gen/header/**
paths:
  - "src/**/*.zig"
  - "build.zig"
  - "include/**/*.h"
  - "tools/gen/header/**"
---

# glowcap — Architecture Guardrails

## Authority

- The `1.0` profile preserves pinned Goblins compatibility. `glowcap-next`
  tracks current OCapN direction, including meeting consensus and live
  proposals. The [conformance manifest](../../docs/ocapn-conformance.md)
  owns adoption, deferral, pending work, and evidence independently of the spec
  pin. Keep conflicting proposals explicit and never blend them into an
  unsourced wire format.
- **Read `conformance/ocapn-spec/upstream/draft-specifications/` before
  changing anything glowcap puts on the wire**, and before deleting `next`
  behavior (update the submodules and check the minutes and owning issue
  first). A behavior the draft specifies is not a design question.
- Bindings are consumers, never semantic oracles.

```text
Frame -> Codec view -> Session state -> Outgoing Message -> Codec -> Frame
```

**Session state owns authority.** Codecs parse and render and never decide
whether a reference, answer, export, import, or release is valid. If a change
moves authority into codec or adapter code, stop and redesign. A concern that
fits no layer goes to the layer that owns the decision, not the layer where the
symptom appeared. Only `Peer.exportNextObject` mints export positions, and the
C Host exposes opaque identities, never positions.

Treat a design pattern a request names as a candidate. Derive the improvement
from the code and constraints, then choose the smallest structure that earns
its complexity.

A guard against reordering, duplication, or a surviving old holder needs a
named case that breaks the order the boundary already gives. Find who owns
order there (the driver queue, the session host gate, the CapTP session) and
read the caller that performs the effect. With no such case, add no message,
flag, or retry.

## The core stays sync and no-I/O

- Protocol modules take no sockets, scheduler, background tasks, `std.Io`, or
  adapter policy. `arch-check` enforces the ban, including in `driver_core`.
- Adapters own I/O resources and coordinate the tasks that execute core-selected
  effects. They marshal values and project outcomes into each language's idioms.
  Protocol state and lifecycle decisions stay in shared Zig owners. Binding
  glue adds no business rules or retry and recovery policy. If a binding needs
  a second protocol state machine, fix the core or C ABI.
- A nonblocking operation's cancel edge interrupts the effect and retires its
  worker before freeing state. Abandoning a result while I/O continues is not
  cancellation.
- A changed `src/` type or signature also needs `zig build wasm-host`, because
  `zig build test` does not compile wasm32.

## Netlayers

CapTP never names a transport. A netlayer is a locator symbol, and socket
code lives in transport residents. Only the code that authenticated the
end-to-end channel may report a proved peer. A hello's session key proves
continuity, never durable identity.

- Production: `noise-tcp` and `noise-relay` (Noise_XK proves the durable key,
  ADR-0041), `iroh` (QUIC node id),
  `webrtc` (signaling-authorized identity), and `onion`.
- `onion` is the one symbol the draft standardizes and Goblins ships. Wire
  onion locators stay bare except toward a peer known to be glowcap
  (ADR-0042).
- `tcp`, `keyed-tcp`, and `keyed-relay` are cleartext with no peer proof.
  `inproc` is tests only. Never make `tcp` a default, example, or demo: use
  `iroh`. Choose `tcp` only to reach a peer that speaks nothing else, and say
  it is cleartext.

`site/content/transports.smd` and `docs/boundaries.md` own the full matrix.

## Names carry three things

A key naming a table row carries its namespace, whose namespace it is, and when
it meant that. A bare `u64` or byte slice carries only the first, and each
costly bug here was a missing dimension. Fixes that held added a dimension
(disjoint ranges, identity stamps, domain separation, a token that dies with
its row). Fixes that policed a peer-chosen name refused correct peers. So give
a key its own dimensions, and close a position rule on both sides of the wire
or write down why the other side needs none. A bare key must answer both
questions in `tools/check/source_check/namespaces.zig`.

## Layer Ownership

`build.zig`'s `layer_table` and `archive_table` are the authority for module
edges, `docs/architecture.md` is the tour, and `source-check` holds this list
against `src/` both ways. Leaf `pub` is cross-file visibility, not a consumer
promise. Only supported roots define the namespace, and tests import leaves
directly rather than widening a root.

- `foundation`: bytes, IDs, frame ownership, and `Spill`.
- `crypto`: identity keys, signatures, and the IDs derived from them.
- `sealed`: Noise, the sealed channel, its identity proof, and ML-DSA.
  Only `driver/core` imports it.
- `ocapn/`: the protocol itself, reached as `glowcap.ocapn.<layer>`.
  - `ocapn/model`: codec-neutral semantic types.
  - `ocapn/codec`: encode, decode, and borrowed views.
  - `ocapn/session`: validation and the authoritative tables.
  - `ocapn/engine`: the caller-owned `Peer`, `step`, dispatch, and drain.
- `actors`: the sync `Vat` above the engine, plus local-only time travel.
- `loam`: application persistence, collections, records, hosting, and the
  managed access extension; and `docs/loam.md` owns its durable profile.
- `diagnostics`: the typed record and bounded journal for failures with no
  surviving caller (ADR-0031). It owns no global storage or policy.
- `net`: the one place `std.Io` enters, with stream folding and residents.
- `driver/core` (`driver_core`): the sans-io serve core and byte-fed `Host`.
  `host.zig`'s alias table indexes the verbs split across `host/` siblings.
- `driver`: the Zig surface above the core (`HostRuntime` with its
  `Session`/`Server` views), entropy, and the `connect`/`listen` openers.
  It adds no CapTP semantics.
- `c_abi/`: composable archives that share types by layout, not symbols
  (ADR-0021, ADR-0022). Signatures reflect from Zig, and header prose lives in
  `tools/gen/header/*.zig`.
  - `c_abi/shared`: archive-neutral layouts that declare no `export fn`.
  - `c_abi/ocapn`: `libglowcap_ocapn`. Each handle frees through one
    `glowcap_*_release`; `*_close` never frees. A C-convention function
    releases by hand on refusal, since `errdefer` never runs there.
  - `c_abi/host`: `libglowcap_host`, the byte-fed Host tier (ADR-0022).
  - `c_abi/loam`: optional portable Store, content callbacks and submitted
    storage effects borrowing the existing Host (ADR-0056).
  - `c_abi/loam_lmdb`: optional LMDB executor and exclusive Store owner that
    creates no Host or actor runtime (ADR-0056).
  - `c_abi/loam_sqlite`: the same companion for the SQLite engine, with the
    same engine symbol family (ADR-0061).
  - `c_abi/loam_volatile`: the in-memory companion, with the same engine symbols and
    a lock around each engine call (ADR-0061).
  - `c_abi/driver`: `libglowcap_driver`, the C driver loop adopting a Host
    (ADR-0024). It names no concrete transport, and `provider_registry.Registry`
    alone adapts provider tables.
  - `c_abi/wasm`: the browser binding's freestanding entry root (ADR-0034).
  - `c_abi/net_transport`: grouping for transport archives, each exporting only
    its own `glowcap_<transport>_*` family. Children are `tcp`, `inproc`,
    `iroh`, `onion`, `relay`, and `webrtc`. WebRTC exposes no fake address
    `Netlayer`.

## CapTP vocabulary (ADR-0011)

| Name | Is |
| --- | --- |
| `Host` / `GlowcapHost` / binding `Host` | multi-session CapTP product; owns `engine.Node` |
| `engine.Node` | sans-io handoff router |
| binding `Session` / `driver.Session` | one-partner view onto a Host session (ADR-0018) |
| Goblins `mycapn` | product maps to Host; router tables map to `engine.Node` |

`net.Connection` is the byte stream only.
