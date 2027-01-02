# What a grant change costs other readers

Status: active plan, waiting for maintainer review before work starts.
Delete when the [measurement table](../loam/access-storage.md#performance-contract-and-measurements)
links to reproducible results for all four workloads below.

## What this is for

A room manager revokes one grant with thousands of grants below it. How
long until the change takes effect? Can people in other rooms keep working
while the store catches up?

## Where things stand

We can time a permission check in memory and count the records it reads.
Disk benchmarks already exercise a fixed cache. Neither tells us how long
a reader waits behind a write or how much cleanup remains after a burst.

## The decision

Measure the durable change separately from notifying readers. Compare
each busy run with the same readers on an idle store. Keep timing out of
pass criteria. Count work and check the results on every run.

## Steps

1. Issue, edit and revoke with zero, one and many descendants on both
   engines. Record commit latency, rows and bytes changed, then count
   notifications. Require a fixed number of writes for parent revocation
   and a refused use through the last descendant before notification.
2. Hold a write at the worker, then release it. Repeat with cold reads and
   a checkpoint due. Check that an independent actor answers before release.
   Report turn and reader latency, queue bytes, busy replies and recovery time.
3. Repeat sharing, release, eviction, deletion and revocation on a fixed
   population. At each idle point count live bytes, peak bytes, deletion
   markers, log bytes and cleanup turns. Reopen and check the surviving
   grants against the expected set.
4. Replay a batch in the browser. Count copies and boundary calls, measure
   transaction time and frame gaps, then refuse a write at quota and close
   a watcher. Check the previous revision after reload and no surviving hold.

## Parallel work

One owner runs steps 1–3 in the Zig benchmark and maintains the results,
shared docs and plan. A second can start step 4 in the browser tests now.
Keep measured runs on separate idle hosts or take turns.

## Where the code is

- `bench/loam/managed_run.zig`, `bench/loam/managed_observation.zig` and
  `bench/loam/scale.zig` own the Zig workloads.
- `zig build loam-browser-test` runs the browser checks.
