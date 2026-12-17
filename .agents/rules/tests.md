---
description: "Test taxonomy, vocabulary, and conformance discipline."
globs: test/**, interop/**, conformance/**/*.zig, bindings/proofs/**
paths:
  - "test/**"
  - "interop/**"
  - "conformance/**/*.zig"
  - "bindings/proofs/**"
---

# glowcap — Tests and Conformance

Every test names its layer, the authority that decides "correct," and what a
failure means. A test that fits nowhere on this map has an unclear boundary, so
fix the test.

## Vocabulary

- **gate:** a `zig build` step judged by exit code, never a test category.
- **unit:** a module-internal invariant. A failure points at that layer.
- **scenario:** a whole-conversation trace through the engine compared against
  the oracle. A failure points at session or engine behavior.
- **oracle:** `test/oracle/` scenario traces, corpus, and arm
  registry. The corpus is glowcap-authored, so the live steps
  (`goblins-interop`, `ocapn-conformance`) are the stronger authority.
- **conformance:** external authority (OCapN spec, live Goblins, upstream
  suite), only in `conformance/`.
- **interop:** cross-implementation runs, only in `interop/`. The Zig-to-binding
  C ABI boundary is never interop, and `test/c_abi` and the binding checks own it.

Benchmarks keep budgets visible and never decide behavior. A claim about
codec-neutral behavior, session state, engine behavior, frame ownership, or
cross-codec semantics needs a test or oracle trace. Never cite another
implementation as the authority in prose.

## Discipline

- Give deterministic contracts a [Bend law](../skills/bend-laws/SKILL.md)
  across the project, including contracts now covered by unit tests.
  Consolidate examples in the owning law when it can express their guarantees.
  Keep focused witnesses for each distinct implementation path and for
  effects and regressions that require executable evidence.
- A proof that reads rendered prose does so through the catalog or a marker
  the catalog owns. Rewording user-visible text means sweeping the test page
  helpers for the replaced wording in the same change, or the mismatch reads as
  a flake.
- Every deterministic non-Zig test process has an owner-calibrated
  process-group deadline of at most 30 s, and Zig tests get `--test-timeout 30s`
  per test. Browser proofs use the `browser_proof` posture, a suite under
  valgrind uses `memcheck`, an orchestrator uses `child_bounded` only when
  every child wait is bounded, and benchmark, search, service, and build
  work name their posture explicitly.
- Bounded process checks stay quiet on success and replay output on failure.
- A new property or fuzz target is validated by injecting one defect per class
  it claims to cover and confirming the search finds each. Its header records
  what it caught and which states it does not reach
  (`test/net/fuzz_test.zig` is the worked example).
- A test of the order between two tasks must fail on the wrong order. When
  the losing order needs latency a local run lacks, widen the window with a
  test-support fault point (the Rooms bot's `slow-command`) and run the test
  against the old order before trusting its green.
- An assertion whose expected value can be empty passes vacuously: a
  contains-check against an unset variable asserts nothing. Read expected
  values from a loader that is proven to have the data, and fail on an empty
  expectation instead of comparing with it.
- Tests that dial name a finite budget ([captp-waits](captp-waits.md)).
- A pair harness holds every pair at rest to `scenarios.agreement` (ADR-0071).
  A fixture that installs a row by hand installs its partner's counterpart.
- Before deleting a test file with its subject, read every scenario in it and
  move each one that exercises a surviving surface: a file's name does not list
  everything it proves.

## Placement

- `test/foundation`: byte ownership and ID invariants.
- `test/crypto`: keys, signatures, and derived IDs.
- `test/sealed`: Noise vectors, the identity proof, the sealed channel.
- `test/model`: model types and structural equality.
- `test/codec`: fixtures, borrowed views, Syrup and Cap'n Proto equivalence.
- `test/session`: validation and state transitions.
- `test/engine`: `Peer` dispatch, ownership, events, drain.
- `test/actors`: the Vat turn loop, actor wire hosting, time travel.
- `test/loam`: storage, collections, access, and hosting contracts. LMDB uses
  its own module, and process-kill proofs belong to `runtime-check`.
- `test/net`: framing, pump, TCP, and the completion loop.
- `test/driver`: driver loopback and application verbs over real sockets.
- `test/rooms`: Bend laws for Rooms product and runtime behavior.
- `test/ocapnviz`: Bend laws for OCapN Viz state and interactions.
- `test/bindings`: Bend laws for binding contracts.
- `test/cli`: hermetic CLI goldens via `zig build cli-test`, using
  `cli/test_api.zig` in-process, outside `all_test`.
- `test/c_abi`: C ABI layout and ownership vocabulary.
- `test/oracle`: the oracle, arm manifests, Syrup corpus, scenario traces.
- Each layer's `fuzz_regressions/`: fuzzer finds the ordinary suite replays.
  Wire each into its layer's `fuzz_test.zig` replay.
- `test/support`: shared helpers, including copy utilities.
- `test/interface`: compiler descriptions and independent application message fixtures.
- `test/api_surface_test.zig`: references every exported declaration.
- The root of `test/`: the compile roots, which are the suite roots, the
  LMDB and SQLite suite roots, and the process probes. A Zig module is bounded
  by its root file's directory and the test tree's fixtures import across
  layers, so a root that reaches them sits here, and `test_reach.zig` holds
  each test file to a root the build compiles.
- `bindings/rust`: the Rust binding's tests, `zig build rust-test`.
- `bindings/proofs`: per-binding proof families, every peer glowcap.

External arbiters live in [`conformance/`](../../conformance/README.md) and
cross-implementation drivers in [`interop/`](../../interop/README.md). Each
names its runner or build step.
