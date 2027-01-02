# What a grant change costs other readers

Status: active plan, waiting for maintainer review before work starts.
Delete when the [measurement table](../loam/access-storage.md#performance-contract-and-measurements)
links to reproducible results for all four workloads below.

## What this is for

Revoking a parent grant should cost the same number of record changes
whether it has one descendant or a thousand. A reader using a descendant
must lose access as soon as the change commits, even if nobody has read
the change from a receiver. How long do other readers wait?

## Where things stand

The [in-memory results](../../bench/loam/managed-results.md#permission-checks-january-1-2027)
measure one check. [Retirement tests](../stability.md#storage-failure-coverage)
show that a second Store can commit on the same Host. Neither measures
reader latency during a write. The [browser tests](../loam/browser.md)
already count boundary calls and exercise quota rollback and reload.

## The decision

Extend the existing workloads. Use the same graph, operation sequence
and cache budget on SQLite and LMDB. Record the seed, engine settings,
sample count and machine with each report. Compare latency distributions
on the same host. Only correctness and work counts belong in CI.

## Steps

1. Vary the number of children while keeping grant depth and the number
   of receivers fixed. Time issue, edit and revoke separately. Count
   logical rows and bytes in the commit batch independently of engine
   page writes. Check that revoking the parent changes a fixed number of
   records and that the last child loses access before anyone reads the
   receiver. Then vary receiver count alone and time the reads.
2. Compare idle reads with reads during a held write, first on the same
   Store and then on an independent Store. Release the write after a
   fixed number of Host turns. Record latency, queue bytes, busy replies
   and turns to drain, with both warm and evicted record caches. Track
   checkpoint delays separately on SQLite.
3. Repeat sharing, release, eviction, deletion and revocation with a
   fixed live population. After each cleanup record live and peak bytes,
   deletion markers, cleanup turns and engine file sizes. Count reusable
   space separately from file size. Reopen and verify the surviving grants.
4. In the Chromium proof, pair the existing copy and call counts with
   transaction latency and frame gaps against an idle page. Cancel a
   receiver and check that it releases its hold. Keep the existing quota
   and reload checks in the same run.

## Parallel work

One owner runs steps 1–3 in the Zig benchmark and maintains the results,
shared docs and plan. A second can start step 4 in the browser tests now.
Keep measured runs on separate idle hosts or take turns.

## Where the code is

- `bench/loam/managed_run.zig`, `bench/loam/managed_observation.zig` and
  `bench/loam/scale.zig` own the Zig workloads.
- `zig build loam-browser-test` runs the browser checks.
