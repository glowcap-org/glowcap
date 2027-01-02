# What a grant change costs other readers

Status: active plan.
Delete when the [measurement table](../loam/access-storage.md#performance-contract-and-measurements)
links to reproducible results for the remaining workloads below.

## What this is for

How long does an unrelated reader wait behind a write? How much space
does the store keep after a burst of sharing and revocation?

## Where things stand

The [in-memory results](../../bench/loam/managed-results.md#permission-checks-january-1-2027)
measure one check. The [parent grant workload](../../bench/loam/README.md#parent-grants-on-disk)
separates commit cost from reading the changes. [Retirement tests](../stability.md#storage-failure-coverage)
show that a second Store can commit on the same Host. None measures
reader latency during a write. The [browser tests](../loam/browser.md)
already count boundary calls and exercise quota rollback and reload.

## The decision

Extend the existing workloads. Use the same graph, operation sequence
and cache budget on SQLite and LMDB. Record the seed, engine settings,
sample count and machine with each report. Compare latency distributions
on the same host. Only correctness and work counts belong in CI.

## Steps

1. Compare idle reads with reads during a held write, first on the same
   Store and then on an independent Store. Release the write after a
   fixed number of Host turns. Record latency, queue bytes, busy replies
   and turns to drain, with both warm and evicted record caches. Track
   checkpoint delays separately on SQLite.
2. Repeat sharing, release, eviction, deletion and revocation with a
   fixed live population. After each cleanup record live and peak bytes,
   deletion markers, cleanup turns and engine file sizes. Count reusable
   space separately from file size. Reopen and verify the surviving grants.
3. In the Chromium proof, pair the existing copy and call counts with
   transaction latency and frame gaps against an idle page. Cancel a
   receiver and check that it releases its hold. Keep the existing quota
   and reload checks in the same run.

## Parallel work

One owner runs steps 1–2 in the Zig benchmark and maintains the results,
shared docs and plan. A second can start step 3 in the browser tests now.
Keep measured runs on separate idle hosts or take turns.

## Where the code is

- `bench/loam/managed_run.zig`, `bench/loam/managed_observation.zig` and
  `bench/loam/scale.zig` own the Zig workloads.
- `zig build loam-browser-test` runs the browser checks.
