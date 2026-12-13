"""What CI runs: every gate, in the phase and group that runs it.

A gate is one command judged by its exit code. A phase is the list of gates
one test job runs in order. A group is the phases that share one compiled
state: its build jobs each compile one shard of what the phases run, then one
test job per phase runs on their combined state (check-group.yml). ci/plan.py
selects groups for a run, ci/gates.py runs a phase or compiles a shard.

Each row names its deadline class, which ci/gates.py sizes for a hosted
runner that compiles cold:

- `gate`: an ordinary check.
- `prerequisite`: a check that runs before compilation and stops the phase
  on any failure, because the later commands depend on it.
- `build`: a gate whose time is mostly a cold compile. A phase compiles the
  build its proofs share first, so each proof's deadline times the proof. When it
  runs out of time the phase stops, because every later gate needs it.
- `long`: a gate that serializes many process proofs, each under its own
  deadline, so its healthy duration is itself tens of minutes.

A `zig build` row gets `--test-timeout 30s` and `--summary new` unless it sets
them. `shards` is the number of build jobs. Zero means the phases compile in
a nested build at run time and hand nothing over. Only compiles no Cargo or
Deno build reaches can leave the first shard, so a count above one pays only
where those compiles are many. What each step proves is its description in
docs/build-steps.md or docs/build-steps-apps.md.
"""

from typing import NamedTuple


class Group(NamedTuple):
    name: str
    shards: int
    phases: dict


def gate(command):
    return ("gate", command)


def bend_proof(path):
    return gate(
        "bash .devcontainer/bin/tools.sh exec bend -- "
        f"python3 tools/run-with-timeout.py --quiet-success --kill-after 2s 30s bend {path} --verdict"
    )


def prerequisite(command):
    return ("prerequisite", command)


def build(command):
    return ("build", command)


def long(command):
    return ("long", command)


# The Rooms browser phases share the application and its process peers.
ROOMS_BROWSER_BUILDS = (
    build("zig build rooms-web-build"),
    build("zig build rooms-archive-build rooms-session-build iroh-abi"),
)
SITE_CHECK_STEPS = "site-render-check site-tabs-check"

GROUPS = (
    # The source contracts compile only their checkers, so they report within
    # minutes of a push instead of behind the product compile.
    Group(
        "source",
        shards=0,
        phases={
            "source": [gate("zig build source-check")],
            "infrastructure": [
                gate("bash .devcontainer/hooks/post-create.sh"),
                # The deadline wrapper bounds every gate, and ci/gates.py branches
                # on its codes, so it is proven before anything relies on it.
                gate("python3 tools/run_with_timeout_test.py"),
                gate("zig build infrastructure-check"),
            ],
            "bend-proofs": [
                bend_proof("test/foundation/spill_laws/PROOF.bend"),
                bend_proof("test/engine/held_resolution_laws/PROOF.bend"),
                bend_proof("test/loam/core/recovery_laws/PROOF.bend"),
                bend_proof("test/loam/hosting/allocation_laws/PROOF.bend"),
                gate("bash .devcontainer/bin/tools.sh exec bend -- zig build loam-policy-proof --test-timeout 30s"),
                bend_proof("test/loam/access/scope_laws/PROOF.bend"),
                bend_proof("test/engine/export_range_laws/PROOF.bend"),
                bend_proof("test/loam/access/retry_laws/PROOF.bend"),
                bend_proof("test/foundation/handle_generation_laws/PROOF.bend"),
                bend_proof("test/session/descriptor_laws/PROOF.bend"),
                bend_proof("test/session/slot_laws/PROOF.bend"),
                bend_proof("test/session/answer_laws/PROOF.bend"),
                bend_proof("test/engine/peer/waterline_laws/PROOF.bend"),
                bend_proof("test/engine/negotiation_laws/PROOF.bend"),
                bend_proof("test/foundation/stream_framing_laws/PROOF.bend"),
                bend_proof("test/support/bounded_arithmetic/PROOF.bend"),
                bend_proof("test/actors/ocap_laws/PROOF.bend"),
                bend_proof("test/driver/turn_budget_laws/PROOF.bend"),
                bend_proof("test/driver/dial_plan_laws/PROOF.bend"),
                bend_proof("test/driver/crossed_hellos_laws/PROOF.bend"),
                bend_proof("test/rooms/answer_write_laws/PROOF.bend"),
                bend_proof("test/rooms/asker_grace_laws/PROOF.bend"),
                bend_proof("test/rooms/pending_pass_laws/PROOF.bend"),
                bend_proof("test/rooms/lane_laws/PROOF.bend"),
                bend_proof("test/ocapnviz/temporal_bound_laws/PROOF.bend"),
                bend_proof("test/ocapnviz/row_order_laws/PROOF.bend"),
                bend_proof("test/bindings/secondary_failure_laws/PROOF.bend"),
                bend_proof("test/rooms/direct_settlement_laws/PROOF.bend"),
                bend_proof("test/rooms/bot_workspace_laws/PROOF.bend"),
                bend_proof("test/rooms/bot_workspace_laws/SESSION_PROOF.bend"),
            ],
        },
    ),
    Group(
        "core",
        shards=2,
        phases={
            "core": [build("zig build check-build"), gate("zig build check")],
            "memcheck": [build("zig build test-memcheck-build"), long("zig build test-memcheck")],
        },
    ),
    # The process, application, and language-workspace proofs run against the
    # ReleaseSafe archives a release ships. The core phase's Debug tests still
    # meet Debug's undefined-memory fill on every change.
    # The runtime phase is the sole consumer of its multi-gigabyte build state.
    # Build on the test runner so it can use that state in place.
    Group(
        "runtime",
        shards=0,
        phases={
            "runtime": [
                prerequisite("zig build runtime-toolchain-check -Doptimize=safe"),
                build("zig build runtime-check-build -Doptimize=safe"),
                long("zig build runtime-check -Doptimize=safe"),
            ],
            "rooms-process": [
                build("zig build rooms-peers-test -Dcompile-only -Doptimize=safe"),
                # The process tests are Rust: the clippy and rustfmt passes the
                # runtime phase runs over them, without its other gates.
                build("zig build rooms-rust-lint rooms-rust-fmt-check -Doptimize=safe"),
                long("zig build rooms-peers-test -Doptimize=safe"),
            ],
        },
    ),
    # The optional Mbed TLS relay is absent from the base library graph, so
    # `check` cannot prove it. Its own group reports without waiting for Rooms.
    Group("tls", shards=0, phases={"tls": [build("zig build mbedtls-build")]}),
    Group(
        "shipped",
        shards=2,
        phases={
            # One ReleaseSafe compile per layer partition bounds optimizer memory
            # without dropping a layer. ci/gates_test.py holds the partition
            # to the Layer enum in test/all_test.zig.
            "shipped": [
                build("zig build test -Doptimize=safe -Dtest-layer=loam,root,foundation,codec,model"),
                build("zig build test -Doptimize=safe -Dtest-layer=engine,session,actors,c_abi"),
                build("zig build test -Doptimize=safe -Dtest-layer=driver,net"),
            ],
            # Representative browser and outside-authority proofs for product changes.
            "smoke": [
                gate("zig build wasm-host-test"),
                gate("zig build wasm-abi-layout-check"),
                gate("zig build wasm-import-check"),
                gate("zig build web-peer-test"),
                gate("zig build portable-package-test"),
                gate("zig build goblins-interop"),
            ],
        },
    ),
    # Bounded mutation fuzzing over every surface that takes bytes somebody
    # else chose. It stays out of `zig build check` because it spawns a nested
    # `zig build`, and check's steps run in parallel over one cache. The run
    # budget is per target, so the sweep's time grows with every target: 25K
    # runs keeps a shard under its deadline, depth is for a local or nightly
    # run with a larger -Dfuzz-runs. Each target compiles its own ReleaseSafe
    # binary, so the sweep runs as interleaved shards. When a shard's headroom
    # warning fires, add a shard here.
    Group(
        "fuzz",
        shards=0,
        phases={
            f"fuzz-{shard}": [gate(f"zig build fuzz -Dfuzz-runs=25K -Dfuzz-shard={shard}/4")] for shard in (1, 2, 3, 4)
        },
    ),
    Group(
        "bindings",
        shards=1,
        phases={
            # The Rust sidecars' own unit tests, which reach what no Zig test can:
            # iroh's connect timeout firing and the WebRTC inbound buffer holding.
            "sidecars": [
                gate("zig build sidecar-runtime-test"),
                gate("zig build iroh-sidecar-test"),
                gate("zig build webrtc-sidecar-test"),
            ],
            "bindings": [
                gate("zig build webrtc-loop"),
                gate("zig build webrtc-redeem"),
                # Clippy compiles every first-party crate and its dependencies, so
                # on a cold runner its time is the compile. The format check
                # reuses that cache.
                build("zig build rust-lint"),
                gate("zig build bindings-fmt-check"),
                gate("zig build bindings"),
                gate("zig build bindings-package-check"),
                gate("zig build bindings-noise-relay-listen"),
                gate("zig build bindings-verb-spine"),
                gate("zig build bindings-keyed-tcp-restart"),
                gate("zig build bindings-keyed-relay-rendezvous"),
                gate("zig build zig-keyed-relay-register"),
                gate("zig build bindings-iroh-handoff"),
                gate("zig build bindings-iroh-redeem-posture"),
            ],
            "binding-proofs": [
                gate("zig build webrtc-session"),
                gate("zig build webrtc-mesh"),
                gate("zig build webrtc-signaling-captp"),
                gate("zig build webrtc-driver-provider"),
                gate("zig build bindings-webrtc-driver-provider"),
                gate("zig build deno-gifter-handoff"),
                gate("zig build bindings-onion"),
                gate("zig build rooms-terminal-client-test"),
                gate("zig build rooms-web-tor-test"),
            ],
        },
    ),
    Group(
        "browser",
        shards=1,
        phases={
            "browser": [
                *ROOMS_BROWSER_BUILDS,
                build("zig build loam-browser-build"),
                gate("zig build loam-browser-test"),
                gate("zig build rooms-rust-browser-test"),
                gate("zig build ocapnviz-live-browser"),
                gate(f"zig build {SITE_CHECK_STEPS}"),
            ],
            "site-content": [
                build(f"zig build {SITE_CHECK_STEPS} -Dcompile-only"),
                gate(f"zig build {SITE_CHECK_STEPS}"),
            ],
            "browser-journeys": [
                *ROOMS_BROWSER_BUILDS,
                gate("zig build rooms-browser-test"),
                gate("zig build rooms-managed-rooms-browser-test"),
                gate("zig build rooms-managed-sharing-browser-test"),
                gate("zig build rooms-session-graph-browser-test"),
                gate("zig build rooms-web-relay-peer"),
                gate("zig build webrtc-datachannel-test"),
                gate("zig build webrtc-browser-peer"),
                gate("zig build webrtc-browser-to-browser"),
            ],
            # Every supported browser journey is release evidence. The family runs
            # concurrently within a shard and grows with every journey, so it runs
            # as interleaved shards, each opening with the shared builds. When a
            # shard's headroom warning fires, add a shard here.
            **{
                f"browser-proofs-{shard}": [
                    *ROOMS_BROWSER_BUILDS,
                    gate(f"zig build rooms-web-proofs -Drooms-web-proof-shard={shard}/4"),
                ]
                for shard in (1, 2, 3, 4)
            },
        },
    ),
    # Live conversations with a real Goblins vat: the authority on protocol
    # behavior that glowcap's own checks cannot supply.
    Group(
        "interop",
        shards=1,
        phases={
            "rooms-interop": [
                build("zig build build rooms-archive-build"),
                gate("zig build goblins-rooms"),
                gate("zig build demo-rooms"),
                gate("zig build goblins-rooms-irc"),
            ],
            "interop": [
                build("zig build build rooms-archive-build"),
                gate("zig build bindings-goblins-interop"),
                gate("zig build bindings-goblins-handoff"),
                gate("zig build interface-goblins-check"),
                gate("zig build bindings-goblins-gift"),
                gate("zig build goblins-handoff"),
                gate("zig build goblins-handoff-iroh"),
                gate("zig build goblins-gift"),
                gate("zig build goblins-gift-hints"),
                gate("zig build goblins-relayed-give"),
                gate("zig build goblins-listen-recipient"),
                gate("zig build goblins-exporter"),
                gate("zig build goblins-gc"),
                gate("zig build bindings-goblins-listen"),
                gate("zig build goblins-relay"),
                gate("zig build fixture-gen-check"),
                gate("zig build ocapn-findings-check"),
                gate("zig build ocapn-conformance-next"),
                gate("zig build goblins-glowcap-pair-gift"),
            ],
            "goblins-live": [
                build("zig build build rooms-archive-build"),
                gate("zig build goblins-iroh"),
                gate("zig build goblins-differential"),
                gate("zig build goblins-rooms-dm"),
                gate("zig build goblins-rooms-dm-iroh"),
                gate("zig build goblins-rooms-iroh"),
                gate("zig build goblins-rooms-peering"),
            ],
            "goblins-matrix": [
                build("zig build build rooms-archive-build"),
                long("zig build goblins-rooms-matrix-iroh"),
            ],
        },
    ),
    Group(
        "transports",
        shards=1,
        phases={
            "transports": [
                build("zig build build iroh-sidecar-build iroh-abi"),
                gate("zig build iroh-session"),
                gate("zig build iroh-driver-provider"),
                gate("zig build python-iroh-driver-provider"),
                gate("zig build rust-iroh-driver-provider"),
                gate("zig build bindings-relay"),
                gate("zig build bindings-wss-relay"),
                gate("zig build bindings-relay-iroh"),
            ],
            "transport-scale": [
                build("zig build build iroh-sidecar-build iroh-abi"),
                gate("zig build tcp-loop"),
                gate("zig build iroh-loop"),
                gate("zig build bindings-iroh-loop"),
                gate("zig build iroh-redeem"),
            ],
        },
    ),
)

GROUP_NAMES = tuple(group.name for group in GROUPS)
# Every phase belongs to exactly one group.
PHASES = {phase: gates for group in GROUPS for phase, gates in group.phases.items()}
assert len(PHASES) == sum(len(group.phases) for group in GROUPS), "a phase name is in two groups"
# Selected by a narrower plan. Full validation runs the owning aggregate.
FOCUSED_PHASES = {"rooms-process", "site-content"}
# Heavy phases a scheduled or dispatched run always includes. Any other run
# includes one only when a changed path starts with one of its owners, the
# sources whose change the phase alone proves. The Goblins matrix is the one
# proof that reproduces the pinned Goblins handoff-count rejection.
NIGHTLY = {
    "bend-proofs": (
        "test/bindings/secondary_failure_laws/",
        "bindings/ts/runtime/cleanup.ts",
        "bindings/ts/runtime/test/errors_test.ts",
        "bindings/ts/abi/constants.ts",
        "test/rooms/lane_laws/",
        "test/ocapnviz/row_order_laws/",
        "apps/ocapnviz/src/engine/event-helpers.ts",
        "apps/ocapnviz/src/engine/event-helpers.test.ts",
        "test/ocapnviz/temporal_bound_laws/",
        "apps/ocapnviz/src/engine/temporal/bound.ts",
        "apps/ocapnviz/src/engine/temporal/bound.test.ts",
        "src/ocapn/session/slot.zig",
        "test/session/slot_laws/",
        "test/session/slot_test.zig",
        "test/session/answers_slot_test.zig",
        "test/rooms/pending_pass_laws/",
        "apps/rooms/web/ui/panes/pending_pass.ts",
        "apps/rooms/test/pending_pass_test.ts",
        "test/rooms/bot_workspace_laws/",
        "apps/rooms/rust/product/src/bin/rooms-bot/config.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/checkpoints.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/harness_sessions.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine/lanes.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine/shown_threads.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/runner/thread",
        "apps/rooms/rust/product/src/bin/rooms-bot/act.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/act/",
        "apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/",
        "apps/rooms/rust/product/src/bin/rooms-bot/ledger.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/serve.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/status.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine/feed/opening.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine/reopen.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine/think/invocation.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine/think/invocation/",
        "apps/rooms/rust/product/src/bin/rooms-bot/rooms/scope.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/direct_context.rs",
        "apps/rooms/rust/product/tests/bot_process/feed/shared_wait.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/home.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/prompt/system.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/prompt/shared_session.txt",
        "apps/rooms/rust/product/src/bin/rooms-bot/system.txt",
        "apps/rooms/rust/product/tests/bot_process/captp_workspace.rs",
        "apps/rooms/rust/product/tests/bot_process/captp_shared_agent.rs",
        "apps/rooms/rust/product/tests/bot_process/thread_session.rs",
        "cli/app/rooms/bot_commands.zig",
        "test/cli/rooms_session_command_cases.zig",
        "src/foundation/handle_table.zig",
        "test/foundation/handle_generation_laws/",
        "test/foundation/handle_table_test.zig",
        "src/actors/vat/ingress.zig",
        "src/net/transport/keyed_relay/completion/buffers.zig",
        "test/net/keyed_relay_completion_bounds_test.zig",
        "src/ocapn/engine/bootstrap/gifts.zig",
        "test/engine/gift_registry_budget_test.zig",
        "src/ocapn/session/export_table.zig",
        "src/ocapn/session/gc.zig",
        "src/ocapn/session/import_table.zig",
        "test/actors/vat/delivery_enqueue_test.zig",
        "test/actors/vat/ingress_test.zig",
        "test/session/gc_test.zig",
        "test/support/bounded_arithmetic/",
        "src/foundation/stream_framing.zig",
        "test/foundation/stream_framing_laws/",
        "test/foundation/stream_framing_test.zig",
        "src/ocapn/engine/negotiation.zig",
        "src/ocapn/model/negotiated.zig",
        "src/foundation/spill.zig",
        "test/foundation/spill_laws/",
        "test/foundation/spill_test.zig",
        "src/ocapn/engine/export_ranges.zig",
        "src/ocapn/session/export_table.zig",
        "src/ocapn/session/references/positions.zig",
        "test/engine/export_range_laws/",
        "test/engine/node/tables_test.zig",
        "src/ocapn/engine/peer/outbound/budget.zig",
        "test/engine/peer/waterline_laws/",
        "test/engine/peer/ownership_test.zig",
        "test/session/grant_test.zig",
        "src/actors/ocap.zig",
        "src/actors/vat/ingress.zig",
        "src/driver/core/served.zig",
        "test/actors/ocap_laws/",
        "test/actors/ocap_test.zig",
        "test/actors/invocation_shape_test.zig",
        "test/driver/turn_budget_laws/",
        "test/driver/dial_plan_laws/",
        "test/driver/dial_plan_test.zig",
        "src/driver/core/dial_plan.zig",
        "test/driver/crossed_hellos_laws/",
        "test/driver/crossed_hellos_test.zig",
        "src/driver/core/crossed_hellos.zig",
        "test/driver/served_budget_test.zig",
        "src/ocapn/session/validate/passable.zig",
        "test/session/descriptor_laws/",
        "test/session/descriptor_roles_test.zig",
        "test/engine/negotiation_test.zig",
        "test/engine/negotiation_laws/",
        "build.zig",
        "test/loam/access/policy_laws/",
        "test/loam/access/policy_test.zig",
        "src/loam/access/core/resource_view.zig",
        "src/loam/access/core/scope.zig",
        "test/loam/access/grants_test.zig",
        "test/loam/access/scope_laws/",
        "test/loam/access/scope_test.zig",
        "src/loam/access/core/policy.zig",
        "src/loam/access/records/retry_window.zig",
        "test/loam/access/retry_laws/",
        "test/loam/access/retry_window_test.zig",
        "src/loam/access/core/identity.zig",
        "src/loam/hosting/call_memory.zig",
        "test/loam/hosting/allocation_laws/",
        "test/loam/hosting/ingress_capacity_test.zig",
        "tools/build/loam.zig",
        "src/loam/core/transaction.zig",
        "test/loam/core/backend_test.zig",
        "test/loam/core/recovery_laws/",
        "tools/build/execution.zig",
        "tools/run-with-timeout.py",
        "ci/gates.py",
        ".devcontainer/",
        "ci/groups.py",
        ".github/workflows/check-group.yml",
        "src/ocapn/session/import_table.zig",
        "src/ocapn/session/import_release_outbox.zig",
        "test/engine/held_resolution_laws/",
        "test/engine/held_resolution_test.zig",
        "src/ocapn/session/answers/",
        "src/ocapn/session/protocol.zig",
        "src/ocapn/session/validate.zig",
        "test/session/answer_laws/",
        "test/session/answer_notification_test.zig",
        "test/session/answer_test.zig",
        "test/rooms/answer_write_laws/",
        "apps/rooms/rust/product/src/bin/rooms-bot/runner/input.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/runner/thread.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/runner/thread/events.rs",
        "test/rooms/asker_grace_laws/",
        "apps/rooms/rust/application/src/server/rooms/author_presence.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/rooms/captp/presence.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/runner/thread/tests/questions.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/runner/thread/turn.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/runner/thread/waiting.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine/lanes.rs",
        "apps/rooms/rust/product/src/bin/rooms-bot/engine/deliver.rs",
        "test/rooms/direct_settlement_laws/",
        "apps/rooms/rust/application/src/content/session/effects.rs",
        "apps/rooms/rust/product/tests/session_process/direct_continuation.rs",
        "apps/rooms/rust/runtime/src/session/managed/executor.rs",
        "apps/rooms/rust/runtime/src/session/managed/executor/writer.rs",
        "apps/rooms/rust/runtime/src/session/managed/results.rs",
        "apps/rooms/rust/runtime/src/session/managed/content/receipts.rs",
    ),
    "goblins-matrix": (
        "interop/goblins_rooms_matrix/",
        "conformance/goblins-peer/",
        "tools/build/relay_matrix.zig",
        ".devcontainer/pins.sh",
        ".devcontainer/image/racket-goblins.sh",
        "src/ocapn/engine/handoff_recipient.zig",
        "src/ocapn/model/handoff.zig",
    ),
}
assert NIGHTLY.keys() <= PHASES.keys(), "a nightly phase names no phase"

# Every other step, and why CI does not run it by name. ci/groups_test.py
# holds each step CI never reaches to one row here. A pattern names steps
# that write, measure, or start something; a proof (`-test` or `-check`)
# needs a row of its own.
WRITES = "Rewrites committed files or formatting; the matching `-check` step gates the result."
MEASURES = "A measurement, meaningful only on a quiet host (the profiling skill)."
NARRATES = "A walkthrough a person watches; the proofs it narrates run by name."
SERVES = "Starts a program for a person to use, with no verdict to judge."
INTERNET = "Dials the public n0 relays and DNS, so its verdict depends on the internet."
TOR_NETWORK = "Joins the public Tor network, whose circuit setup no gate deadline bounds."
LOCAL = {
    "gen-*": WRITES,
    "*-fmt": WRITES,
    "fmt": WRITES,
    "gen": WRITES,
    "set-version": WRITES,
    "bench-*": MEASURES,
    "profile-*": MEASURES,
    "relay-scaling": MEASURES,
    "demo-*": NARRATES,
    "accountability": "runtime-check runs the same application as a contract.",
    "quick-start": "Reruns the first example with its output shown; `examples`, part of check, runs the same executable.",
    "glowcap": SERVES,
    "ocapnviz-dev": SERVES,
    "rooms-archive": SERVES,
    "rooms-bot": SERVES,
    "rooms-chat": SERVES,
    "rooms-client": SERVES,
    "rooms-dev": SERVES,
    "rooms-irc-bridge": SERVES,
    "rooms-irc-server": SERVES,
    "rooms-server": SERVES,
    "rooms-session": SERVES,
    "rooms-trace-tail": SERVES,
    "rooms-web": SERVES,
    "site-serve": SERVES,
    "site-video": "Films both apps and renders the home page's video for a maintainer to approve, on a GPU CI lacks.",
    "film-rooms-traced": "One of the films site-video runs, named so a maintainer can refilm it alone.",
    "site-video-publish": "Creates a release with the maintainer's gh credentials; site-video-test runs it against a fake gh.",
    "tasks-server": SERVES,
    "gen-mark-check": "Compares a fresh render byte for byte, which holds only on the architecture that drew the committed mark; source-check holds the committed files to one geometry.",
    "docs": "Writes the API reference for a reader; nothing judges it.",
    "doc-impact": "Lists the docs a change may stale, for a person to review.",
    "fuzz-run": "The worker `zig build fuzz` drives, which the fuzz group runs.",
    "glowcap-release": "Installs the ReleaseSafe product for a person; release.yml's `glowcap-pack` builds and exercises it.",
    "check-external": "An aggregate; CI runs each of its proofs by name in the interop and browser groups.",
    "rooms-web-responsiveness": "A timed proof: rooms-web-proofs runs a second instance after its concurrent proofs finish.",
    "onion-loop-test": "check runs net/onion_completion_test.zig, the wrapper's only import, through test/all_test.zig.",
    "timeout-runner-test": "The infrastructure phase runs its file directly, before any gate relies on the wrapper.",
    "iroh-reachability": INTERNET,
    "bindings-iroh-reachability": INTERNET,
    "deno-iroh-reachability": INTERNET,
    "python-iroh-reachability": INTERNET,
    "racket-iroh-reachability": INTERNET,
    "rust-iroh-reachability": INTERNET,
    "goblins-onion": TOR_NETWORK,
    "onion-session": TOR_NETWORK,
    "ocapn-conformance-onion": TOR_NETWORK,
}
