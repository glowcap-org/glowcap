---
type: living
description: What the benchmarks measure and the runs recorded so far.
sources:
  - resource: /bench/
---

# Benchmarks

The benchmarks measure what glowcap costs. They never decide behavior, which
is the tests' job. [Application build steps](../docs/build-steps-apps.md) lists every `bench-*`
step. Absolute figures come from `-Doptimize=fast` runs, and a smoke
run only proves a bench still runs.

Record the date, source revision, hardware
model, CPU, RAM, kernel, filesystem and storage device with latency results.
Link to that environment when several studies share it. Measure
code that matches `dev`, on a host with nothing else running: another build on
the same cores moves every figure.

## Against a base revision

`zig build bench-ab -- --base=<rev> <bench-step> [args]` runs one bench
alternately on the archived base revision and on this tree, ReleaseFast on
both sides, three pairs by default (`--pairs=N`), and prints each row of the
bench's `key=number` output with the median of each side, their ratio, and
every pair's values. Both sides see the same minutes of the same host, so a
drift during the run lands on both. Read the ratio beside the pairs: a ratio
inside the spread of the pairs is noise, and a ratio outside it is the claim.
The base is extracted once under `zig-out/scratch/ab/<rev>` and reused.

## Memory pressure

Run `zig build bench-memory-limit -Doptimize=fast -- --pressure` to see
how much work a Host does when one read runs out of memory. The same
read waits among 128, 1,024, 4,096 and 16,384 idle sessions. Each has
completed its handshake with an in-process partner.

To measure one population, pass `--pressure=65536` in place of `--pressure`. Each
partner has a separate Host. Budget memory for both sides of every
session. This measures the core with partner verification disabled,
without sockets or application state.

The first two times cover starting the wait and checking it at expiry.
The benchmark advances the clock without sleeping. The last time covers
the next action, including choosing a session and starting its close.
It excludes transport and the caller's eventual release of the session.

In `read_retried` the transport gets its buffer between expiry and the
next action. Only that action is timed. With no expired wait left, the
Host can skip weighing every session even if it still refuses new work.

The writer tests put the only waiting writer in the last session slot.
Each uses a fresh Host so a previous measurement can't warm its tables.
The `retried` row times the next action after the writer gets its buffer.
The `blocked` row times it when the writer still needs memory. Both
exclude the wait itself.

To count instructions on the smallest case, run
`zig build profile-memory-limit -- --pressure`. Profiling and
`--smoke` always use the smallest population.

In the `mixed` case every session waits. Half need a write buffer and
the rest need a read buffer. The offer ends when the first flush comes
out. The drain ends when the caller has taken the rest and the Host
yields. Nobody gets a buffer, so the last time includes a close.

## Session cleanup under load

`zig build callgrind-check` runs in CI alongside Memcheck. One client
holds a promise while another has one pending answer, then 4,096. Each
time the first client passes its promise back 256 times, queues a delivery
on one of the other client’s answers and disconnects. The delivery must
be withdrawn and all the other client’s answers must remain pending.
Callgrind counts the instructions for the calls and for closing the session
separately. Neither may cost more than twice as much in the larger case.

Before disconnect, the second client queues a delivery on every answer.
The check catches a scan of unrelated queues and verifies that every
delivery from the second client survives.

A caller cancels 512 calls on one promise, first in submission order and
then in reverse order. We repeat both runs with a second caller’s message
at each end of the queue. This catches a search that gets slower when a
single unrelated message sits behind the newest call.

Each run must stay within twice the instruction count of cancelling the
oldest calls first on an unshared queue. Cancellation must restore the
caller’s pending count and leave only the second caller’s messages, in
order, when present.

Two clients then queue 512 deliveries each on one promise. The departing
client goes first in one run and takes turns with the other client in
the next. We run both orders with fire-and-forget messages, then repeat
with calls from the departing client. Each call has a listener that must
receive a failure when its session closes.

For each pair of disconnects, alternating deliveries must cost at most twice
as many instructions to withdraw as grouped deliveries. All 512 messages
from the other client must remain pending.
Use `zig build profile-promise-projection` to see where the work went.

## Profiles

A `profile-<bench>` step runs the bench under callgrind. Steps exist for
`bench-loam`, `bench-outbound`, `bench-dispatch-scaling`,
`bench-promise-projection`, `bench-stream-drain`, `bench-transports`,
`bench-vow-close`, and the paired interface bench (`profile-interface`), and
each writes `zig-out/bench-reports/<bench>-profile.md`: for each phase the
bench marks, the self cost per source file and per function, ranked, and the
callers of the leaf functions at the top. Read it this way:

- Ir counts instructions executed. Compare the same build target and
  workload. Scheduling, random inputs and hash table layout can still change
  the work a program does. Use alternating ReleaseFast runs for elapsed time.
- Self cost is the ranking. The build is ReleaseFast, so inclusive cost and
  call trees follow inlining and mislead. A function high on the list is where
  the instructions execute, and the bench's own source says who asked.
- A leaf such as `memcpy` or a decoder runs for many callers, and its cost at
  each call site is exact. The callers table under it says whose copy or
  decode it was, with the calls and the instructions the leaf ran for each.
- Each marked phase is one part, collected on its own. Setup and teardown
  between phases run uninstrumented and count nothing.
- A profile ranks cost inside one run of the bench. The bench's ReleaseFast
  wall-clock figure is still the claim a change makes, so profile first, change
  the top of the list, then measure.

A bench marks a phase with `bench/support/profile.zig`: `begin()` before the
timed loop and `end("<phase>")` after it. The marks compile to nothing in the
ordinary bench build.

## Results

The [interface benchmark](interface/README.md) pairs handwritten and generated
Rust calls and reports generation process costs separately.

The [performance report](https://glowcap.org/performance/) and
[comparison report](https://glowcap.org/performance/compared/) contain the
generated figures, with their source revision and run environment.
`zig build bench-site-report` regenerates both from live runs. Refreshing the
figures is manual. The report starts each bench once the machine's one-minute
load is under a quarter of its logical CPUs, and it stops with an error if the
machine stays busier than that. CI checks the report code and builds the site from its
committed snapshots. Keep numerical results in those reports instead of
copying them into this index.

The report pins a TCP row's client and server. It also keeps every bench but
the live-session run on the fastest cores that share one last-level cache,
because an unpinned row reports the core it drew, and a row whose threads span
two caches pays for every wake between them.

## Floors

`zig build bench-floors` times each primitive alone: signing, verification,
Noise handshakes and records, frame copies, thread wakeups, and loopback
round trips. Compare a product path with the floors it pays. Protocol work
without a primitive floor answers to the `perf-check` ceilings.

Pin both sides of a round trip to one core to measure shared-core scheduling,
or to separate cores to include cross-core wake latency. A busy-poll pair
needs a core per runtime. Record the pinning beside each result, and compare
mean primitive costs with product medians only when that distinction is explicit.

`profile-transports` attributes a round trip's work under callgrind, one marked
phase per row. Keep the raw profiles with the report, and group instructions
by concern from the same run for every row. `--idle=<n>` opens `n` silent
sessions to the server before a call row, so the row shows what a round trip
pays for sessions the server holds that send nothing. `--idle-held` makes
each of them ask for blobs it never reads, so on `inproc` the server holds
their input at its outbound waterline. It needs `--frame-cap` above the blob.

## Against Cap'n Proto

`zig build bench-capnp` times two calls in the C++ reference library and the
`capnp-rpc` Rust crate over loopback TCP. The [recipe](capnp/README.md)
and [schema](capnp/echo.capnp) define the comparison:

- `greet("world")` answers a fixed greeting without inspecting the argument.
- `report(source, tags, samples, at)` reads an application batch and answers
  its count and sum.

The glowcap comparison uses `bench-transports --transport=tcp` with both Syrup
and Cap'n Proto codecs. A growth sweep uses `--row=report --readings=N` and
an explicit `--frame-cap` large enough for both encodings. The frame limit
also bounds the logical value tree before encoding. `--row=blob` times a call
whose reply is one large byte string settling on its caller, and needs a
`--frame-cap` above that reply.

Each harness builds and sends its request and reads the reply inside the
timed window, then checks the answer after timing stops. Use the same call
count, warmup, percentile, and pinning across harnesses. Record the C++
library's build settings separately from the benchmark's optimization flags.
These round trips include allocation, transport, scheduling, and handler
work, so their differences do not isolate codec throughput.

## Against Spritely Goblins

`zig build bench-goblins` runs one Racket application on two backends,
[Spritely Goblins](https://spritely.institute/goblins/) and glowcap's Racket
binding over the C ABI. Separate client and server processes run on one
machine over loopback TCP, with one call in flight. Both sides use Racket.
The echo suite measures a single call. The registry, purse, and task-board
suites measure operations spanning several calls. Keep variation across
repeated runs beside every comparison.

Any failed measurement stops the run without publishing a report. Investigate
the failure before rerunning, rather than selecting a successful retry.

## Live sessions

`zig build bench-peer-scaling -- --live` measures real loopback sockets at
increasing connection counts. The server and load generator are separate
processes. Each server shard is a `HostRuntime` serving TCP through a
completion resident ([ADR-0018](../docs/decisions/adr/ADR-0018-one-host-io-runtime.md)).

Its Host checks OS thread affinity on admitted verbs, matching service ownership.
The live measurements include that check. Single-thread core-only Loam fixtures
explicitly use unchecked confinement and measure a different path.

Each load shard opens one connection at a time. Each client has its own
Host and fresh identity, fetches the greeter and checks its answer. The
server verifies that every expected session still has a live wire before
the clients can disconnect.

Start with `--live-max=1000` and compare both processes’ RSS with available
memory. The load generator keeps a Host per connection, so it can need
considerably more memory than the server. Reserve space for socket buffers
and other processes as well. Use a separate network namespace so host
connection tracking doesn’t limit the run.

This example requests the full series. Run it again with
`--live-transport=tcp` for the cleartext comparison.

```sh
unshare -Urn sh -eu -c '
ulimit -n 524288
ip link set lo up
exec zig build -Doptimize=fast bench-peer-scaling -- --live --live-max=500000 --live-transport=noise-tcp
'
```

Record baseline and loaded RSS for each process, completed session count,
barrier duration, backend, and machine configuration. Same-machine capacity
and batch completion time do not measure WAN latency. The generated
[live-session report](https://glowcap.org/performance/#live-sessions) contains
completed capacity runs and separate session-opening timings.
## Session opening

Run both commands on the same pair of cores. Replace 16 and 17 with
two fast cores that share a cache on your machine.

```sh
zig build bench-transports -Doptimize=fast -- --row=session-open --pin=16,17
zig build bench-transports -Doptimize=fast -- --row=session-stages --pin=16,17
```

The control times one complete client lifetime. The second run adds
clock reads when connect and fetch return. Each sample starts a fresh
Host and ends after client teardown. The server stays up. Fetch waits
for a usable capability. Both runs discard 300 warmups per transport.

For a deeper profile, split connect at the start of the resident dial
and the return from `awaitResidentConnect`. Pair each dial with the
server’s successful accept by ordinal. Only one dial is in flight.

Both threads use the same monotonic clock. Socket setup and accept
overlap, and the sealed identity is built before dialing. Count each
interval once. See the [session report](https://glowcap.org/performance/#live-sessions)
for the client timings.
