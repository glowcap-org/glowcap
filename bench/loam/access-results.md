# What a grant costs

The three studies below measure when readers wait, what changes on disk
and how much work a permission check does in memory. For the cost of a
whole application, see the [hosted workloads](managed-results.md).
Timings describe the machine and workload used for each run.

## Readers and cleanup, January 1, 2027

A conversation read waited for an unrelated grant write when both used
the same Store. On another Store in the same Host, every read finished
before the writer released its batch. That distinction matters when
choosing which data must commit together.

Run `zig build bench-loam -Doptimize=fast -- --load-only` to reproduce
the [workload](README.md#readers-and-cleanup). This Linux aarch64 run
used ext4, default synchronous commits and 64 reads per case. Each read
reserved 4,096 bytes. None received a busy reply.

| Engine | Reader | Cache | Median (µs) | p95 (µs) | Longest turn (µs) | Max drain turns |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| LMDB | Idle | Warm | 0.74 | 0.86 | 177.44 | 2 |
| LMDB | Same Store | Warm | 2,956.53 | 5,574.39 | 8.62 | 2 |
| LMDB | Other Store | Warm | 7.70 | 13.58 | 8.48 | 0 |
| LMDB | Idle | Evicted | 1.57 | 1.70 | 11.87 | 3 |
| LMDB | Same Store | Evicted | 2,776.93 | 3,711.62 | 18.06 | 3 |
| LMDB | Other Store | Evicted | 11.68 | 22.59 | 30.66 | 0 |
| SQLite | Idle | Warm | 0.72 | 0.83 | 9.02 | 2 |
| SQLite | Same Store | Warm | 3,574.86 | 4,684.16 | 11.74 | 2 |
| SQLite | Other Store | Warm | 8.16 | 9.47 | 9.70 | 0 |
| SQLite | Idle | Evicted | 2.78 | 3.06 | 37.49 | 3 |
| SQLite | Same Store | Evicted | 3,658.22 | 4,471.20 | 64.50 | 3 |
| SQLite | Other Store | Evicted | 13.68 | 26.13 | 37.98 | 0 |

The writer held each batch for eight turns. Drain turns count from
release, or from submission for idle reads. Zero means the reader
already had an answer. The synchronous commit ran outside the timed
turns but counted toward latency for a waiting reader.

The SQLite commit that reached the first checkpoint
threshold took 7.21 ms including the write. This single sample cannot
separate the cost of the checkpoint itself.

### After 32 cleanup cycles

Both engines kept 49 records and used 17 cleanup commits per cycle.
The writer ended with 11,199 encoded bytes and 110,132 bytes of live Zig
allocations. Its highest allocation total in any cycle was 318,333 bytes.

| Engine | Cycle | File or high water (bytes) | Live tree (LMDB) or free pages (SQLite), bytes | WAL (bytes) |
| --- | ---: | ---: | ---: | ---: |
| LMDB | 1 | 102,400 | 36,864 | 0 |
| LMDB | 17 | 126,976 | 45,056 | 0 |
| LMDB | 32 | 126,976 | 45,056 | 0 |
| SQLite | 1 | 36,864 | 4,096 | 4,194,304 |
| SQLite | 17 | 36,864 | 8,192 | 4,194,304 |
| SQLite | 32 | 36,864 | 8,192 | 4,194,304 |

SQLite kept its log for reuse. The file length alone says little about
how much live data remains. Compare the logical counts after cleanup
and the [reopen checks](../../docs/stability.md#storage-failure-coverage)
before drawing conclusions from disk use.

## Parent grants, January 1, 2027

Revoking the parent changed five records on both engines. The last child
lost access immediately, without waiting for a receiver. The parent
record holds a child count and a reference to the child index when one
exists. Its encoded length can change even when the row count stays flat.

The [workload](README.md#parent-grants-on-disk) split 64 children between
two parents. Each row below covers 32 fresh stores per engine. The counts
are per commit. Times are median / p95 in milliseconds inside the engine.

| Change | Children | Rows | Staged bytes | LMDB (ms) | SQLite (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Remove edit | 0 | 5 | 2,316 | 2.440 / 3.227 | 3.395 / 4.479 |
| Remove edit | 1 | 5 | 2,378 | 2.370 / 3.094 | 3.486 / 4.171 |
| Remove edit | 64 | 5 | 2,379 | 2.527 / 3.158 | 3.496 / 4.006 |
| Revoke | 0 | 5 | 2,337 | 2.433 / 3.528 | 3.407 / 4.392 |
| Revoke | 1 | 5 | 2,399 | 2.376 / 2.956 | 3.459 / 4.105 |
| Revoke | 64 | 5 | 2,400 | 2.247 / 3.213 | 3.444 / 4.117 |

Issuing the first root grant before adding children changed eight
records and staged 2,008 bytes. In a separate pass, each pause or resume
committed once. Reading the change through every receiver added the
following time after evicting Loam's record cache.

| Receivers | LMDB (ms) | SQLite (ms) |
| ---: | ---: | ---: |
| 1 | 0.092 / 0.130 | 0.181 / 0.209 |
| 32 | 1.293 / 1.343 | 1.424 / 1.500 |

Run `zig build bench-loam -Doptimize=fast -- --grants-only` to repeat
the study. This Linux aarch64 run used ext4 and default synchronous
commits. Other builds shared the host. Use the record counts to check
for regressions and repeat the timings on your own storage before
choosing an engine.

## Permission checks, January 1, 2027

At grant and resource depth 64, a check against a subtree took about
5 µs of CPU time. Checking a list of 256 objects took 264 µs. Each grant
can carry its own list, so the evaluator checks the selected resources
at every level. A matching subtree root can reuse the ancestry check
within one decision.

| Scope | Grant reads | Resource reads | p50 (ns) | p95 (ns) | p99 (ns) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Exact object | 130 | 1 | 4,208 | 4,256 | 4,272 |
| Subtree | 130 | 67 | 5,248 | 5,312 | 5,456 |
| 256 objects | 130 | 16,641 | 263,888 | 265,888 | 266,816 |

Run `zig build bench-loam -Doptimize=fast -- --access-only --cpu=16`
with the evaluator at `b215da58c`. Choose an available CPU on your host.

This Linux aarch64 run took 128 samples per case. The warm checks made
no allocations. A separate pass counted reads from the in-memory views.
Intersecting two policies with one permission and no constraints took
23 ns at the median of batch averages (128 intersections per batch).
These times exclude disk access, scheduling and delivery to a caller.
