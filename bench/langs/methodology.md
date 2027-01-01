---
type: static
description: How the per-language benchmarks are measured and where comparisons between languages stop being meaningful.
sources:
  - resource: /bench/langs/
---

# Per-language benchmark methodology

The benchmark holds one Zig host and one application contract constant, then
replaces the client stack. Each client runs the same workload.

## Shared workload

Every client implements the NDJSON protocol in [`contract.md`](contract.md).
One unit performs four operations against a task board:

1. create a task capability
2. assign the task
3. complete it
4. read and verify its final status

All clients use loopback TCP. glowcap's transport disables Nagle for each
glowcap peer, and the Goblins row keeps Racket's default.
Each networked measurement window starts a fresh ReleaseFast host, so heap
growth does not carry from one window into the next.

Latency runs the four dependent calls sequentially. Throughput pipelines them:
the calls after `create` are sent to its unresolved answer, and only the final
status is settled. Goblins uses its promise-pipelining surface for the reference
row.

The application has the same shape in every language but is not
byte-identical. The richer cross-language Tasks application provides a
separate behavioral check through `zig build demo-tasks`.

## Warmup and collection

Deno, Python, Racket, and Goblins run as many as 500 warmup units and request a
collection before each measured latency, throughput, or local-turn window.
Collections caused during the window stay in the result.

Zig and Rust report a warmup count of zero. The report records each row's
warmup count, since runtimes differ in startup and memory behavior.

Before cold-start sampling, the orchestrator tries to compile the Racket client
scripts to bytecode. This keeps source compilation from dominating the
Racket-binding row. Without `raco` the client loads source. A compilation
failure stops the run. The site uses `--require-all` so a skipped client
cannot disappear from the published comparison.

## Metrics

### Latency and throughput

Latency reports p50, p99, p999, and mean milliseconds for sequential units.
JIT and garbage-collection pauses inside the window stay in the result.

Throughput reports completed pipelined units per second. It measures steady
state on one connection, not concurrent-client saturation.

### Session setup and memory

The client holds a few warmup connections open while the orchestrator
samples its resident memory. It then opens the requested number of
additional connections and keeps them open for the second sample.
Each connection needs its own runtime and Host because one Host
refuses a second live session to the same peer. Setup time includes
opening that runtime, connecting and fetching the root capability.

On Linux the orchestrator reads `VmRSS` from `/proc`. It takes the
lowest reading in each window and divides the increase by the number
of additional connections. The run fails if either window has no
readable sample or the client reports the wrong connection count.

This is process-level resident memory. Runtime heap growth, garbage-collector
granularity, and pages faulted in during earlier work can dominate a small
connection delta. Use it for order-of-magnitude tracking within one runtime
class.

### Local turn

Each client runs a counter actor through two paths:

- `in_lang` uses that binding's normal in-process actor dispatch.
- `via_host` publishes the same behavior across a loopback pair inside the
  client process, forcing the call through the C host, codec, and marshaling
  path in both directions.

Both paths run sequential send-and-settle units and report mean and p99
nanoseconds per turn. Goblins has no glowcap C host, so its `via_host` fields
are empty.

`via_host` is the loopback C-host path, included to inform the question of
routing local actors through a Zig vat. It does not bound the cost of a Zig
local path.

### Cold start

How long does a command-line client take to get its first result? Each
sample launches a new process against a running server. The client connects,
fetches the root, creates a task, assigns it, completes it and checks its
status. It signals success before closing the session. The timer stops when
the parent reads that signal. A failed exit still invalidates the run.

The full report takes the median of 21 launches per client. The operating
system can cache files between launches, as it would for repeated commands.

## Limits

- Each row includes its runtime, binding, application implementation, and
  garbage collector. A gap cannot be assigned to the language or wire alone.
- The benchmark uses one loopback host and does not model network loss, routing,
  or field latency.
- Throughput uses one pipelined connection. It does not measure many-client
  contention.
- RSS is too coarse to compare small per-connection costs across different
  runtime heaps.
- Optional clients are skipped when unavailable. A Zig-only smoke run is
  valid but is not a comparison.
- The Goblins row is a Goblins peer dialing the glowcap host, not Racket using
  glowcap's binding.

Because of these limits, a report is a dated artifact.
