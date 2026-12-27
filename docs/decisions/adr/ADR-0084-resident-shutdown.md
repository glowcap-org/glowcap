---
id: ADR-0084
status: proposed
date: 2026-12-27
tags: ["driver", "netlayer", "c-abi", "close", "iroh", "webrtc"]
decision: "A closing runtime asks each resident it leases to shut down without waiting, and its close completes when each has answered."
supersedes: []
superseded_by: []
amends: []
amended_by: []
---

# ADR-0084 Resident shutdown

## Context

A multiplexed resident retires each connection, dial, and listener without
blocking. The verb answers `pending`, the resident publishes a record on its
readiness descriptor, and a repeated call claims the outcome (ADR-0024).

The resident itself had no such verb. A resident can still be running work
when its last carrier retires: a QUIC endpoint closing, writers sending the
bytes a close admitted, a peer connection still tearing down. The provider
package's release is the only place that work was joined, and a release has
no descriptor to report on, so it waited. An event loop that released its
driver stopped for as long as the slowest resident took, within that
resident's own bound.

Every embedder paid this in its own way. An async binding moved the release
to a blocking thread. A binding without one stalled.

## Decision

The resident contract gains one optional verb, `shutdown`, and one record,
`ev_shutdown`. They follow the teardown shape the contract already has.

- **`complete`** means the resident has nothing more for the close to wait
  on. A runtime that holds the resident's last lease then releases it
  without waiting.
- **`pending`** means the resident is finishing what the release would
  otherwise join. It bounds that work itself, publishes one `ev_shutdown`
  record when the work ends, and the next call claims the result.
- **`failed`** carries the cause. It has no caller, so it goes where a
  callerless connection close goes: the unhandled-failure observer.
- **Absent** means the release joins only work the resident has already
  canceled.

The runtime asks during its close, once every connection on its residents
has retired and every dial has finished or been canceled. A resident whose
cancel retires later covers that work in its answer. A resident with a listener of the runtime's still
stopping is asked when that stop's record arrives, and holds no other
resident's ask. A listener the caller still holds is the caller's to stop,
before or after. The runtime starts nothing on a resident it has asked.
The close stays `pending` until each asked resident has answered `complete`
or `failed`. The embedder already steps a closing runtime until it reports
closed, so it needs no new call and no new wait.

### Who is asked

Only a resident that an installed provider package brought. The package
gave the runtime a lease, and the runtime's release ends that lease, so the
runtime is the one that would otherwise wait. A resident the caller lends
through `Transports.residents` or `addResident` is the caller's to end. The
runtime never asks it, and a resident lent before a package names it stays
lent.

A provider answers for what its shutdown would end. The iroh shutdown
closes the endpoint, which a caller holding another reference may still be
using. Beside one it reports `complete` and starts nothing, and the
netlayer's last release closes the endpoint and waits. A caller that wants
the close to carry that wait gives up its reference before the close begins.
The WebRTC shutdown ends nothing. It waits for peers that are already
closing, whoever else holds the netlayer. It stands aside while the caller
holds a peer the driver never closed, because that peer may never close, and
it waits for no peer made after it was asked.

A resident whose release joins only work it has already canceled offers no
shutdown. The stream stack's release drains cancellations the kernel has
already completed, and its bound is the ceiling for a kernel that never
answers. The relay's release joins its reactor thread and the dials it has
canceled.

### What does not change

- **Release still joins.** A release that arrives before the record, or
  with no close at all, joins the same work within the same bound. Shutdown
  is the nonblocking prefix of a release, never a second way to release.
- **A failed runtime asks nothing.** After a terminal failure the runtime
  services no resident, so no record could settle a shutdown. Its close does
  not wait for one, and the release joins.
- **Close policy.** `cancel` and `finish` keep their meaning (ADR-0030).
  Shutdown runs after the policy has retired every carrier. It is
  interruption and release, and it delivers nothing the policy did not.
- **The bound is the resident's.** A grace budget ends with the last
  carrier. The resident bounds its own shutdown, as it bounds its release,
  and a resident that never reports holds the close until the embedder
  releases the runtime.

### The C table

`GlowcapMultiplexedTransport` gains a trailing `shutdown` callback and
`GLOWCAP_MULTIPLEXED_EV_SHUTDOWN`. The callback returns `GLOWCAP_OK`,
`GLOWCAP_ERR_WOULD_BLOCK` with an empty failure, or a failure, as
`conn_close` does. A shutdown record travels alone and carries subject zero.
A provider that publishes one with a subject, or without offering the
callback, breaks the contract.

## Alternatives and consequences

- **Make the release itself nonblocking.** The allocator, the context, and
  the foreign runtime must outlive the work, so something must learn when it
  ends. A released package has no descriptor to say so.
- **Put the verb on the provider package.** The package has no readiness
  channel. The resident does, and it is the thing still running.
- **Release on a worker thread in each binding.** Four bindings would each
  own thread plumbing for one fact. One binding already did. The runtime's
  close is one owner, and the existing step loop is the wait.
- **Reuse `ev_closed` with a reserved subject.** Connection ids belong to
  the provider, so no subject is free to reserve.

The table grows by one pointer, so a provider built against the earlier
table is refused at registration until it is rebuilt. A resident with no
verb, and every lent resident, behaves as before.

Signaling steps that return a value to their caller are a different family.
They are setup on one peer, and a nonblocking form of them is the dial pair
the contract already has.

## Evidence

- `test/driver/host_runtime_multiplexed/resident_shutdown_test.zig` holds
  the close to a pending shutdown, completes it on the record, reports a
  failed one, and never asks a lent resident.
- `test/c_abi/driver_loop/teardown_contract_test.zig` drives a C provider
  through `GLOWCAP_ERR_WOULD_BLOCK`, the record, and the claim, behind a
  listener whose stop is still pending.
- `transports/iroh/src/close_test.rs` shows an iroh release that follows a
  finished shutdown returning while the drain still runs, and one that
  arrives during the shutdown still waiting for the close.
- `transports/webrtc/src/tests/shutdown.rs` holds a WebRTC shutdown to a
  closing peer's task, reports once, and leaves that task's failure for
  release.
