---
type: static
description: Paired raw and generated Rust interface costs and their measurement limits.
sources:
  - resource: /bench/interface/
  - resource: /tools/build/interface_bench.zig
  - resource: /tools/interface/
---

# Interface costs

Compare generated Rust calls with equivalent handwritten calls over loopback
TCP. Both use the same actor and current-thread runtime, with Syrup and CapTP
1.0. Setup, fetching, warmup and teardown stay outside timed operations.

The [recorded measurements](results.md) retain the paired values and environment.

```sh
.agents/skills/work/bin/glowcap-dev zig build bench-interface-diagnostics -Doptimize=fast
.agents/skills/work/bin/glowcap-dev zig build bench-interface-generation -Doptimize=fast
.agents/skills/work/bin/glowcap-dev zig build bench-interface-builds -Doptimize=fast -- --pairs=3
.agents/skills/work/bin/glowcap-dev zig build bench-interface -Doptimize=fast -- --mode=latency --samples=100 --pairs=3 --warmup=20
.agents/skills/work/bin/glowcap-dev zig build profile-interface -Doptimize=fast -Dcpu=baseline
```

Use a quiet host for latency and build-time claims, following the
[benchmark methodology](../README.md). Raw and generated windows alternate
order between pairs. Keep each pair's values beside any aggregate.
`interface-bench-smoke`, part of `runtime-check`, checks effects, traffic,
output and both build selections without a timing threshold.

The profile step runs callgrind with `--fair-sched=yes` on every profiled row.
Without it a profiled run intermittently spins at full CPU until the bench's
workload deadline panics.

## Timed operations

| Row | Measured work | Actor checks |
| --- | --- | --- |
| Ordinary | Construct input, send positional call, await and move decoded text | One call with the expected input and output |
| Observation | Decode a Tasks Watcher reply with a 56-byte cursor and 32 notices | One poll, all fields and every notice checked |
| Refusal | Decode the same reply with text in place of the last symbol | One poll, refuse after 31 notices |
| Preparation | Snapshot input, query sequence, validate and retain mutation arguments | One query and no mutation |
| Submission | Send retained mutation, await and decode capability | One submission and one effect |
| Replay | Send the same retained mutation, await and decode capability | One submission and no additional effect |
| Wide | Send one call whose arguments carry no capability: a 256-element list with one string among integers, a 16-field string struct, and a list nested three deep | One call and no other effect |
| Wide reply | Send one call with no arguments to a served behavior that returns a capability-free reply: a list holding one 64 KiB bytes leaf and a 16-field string struct | One call and no other effect |

The wide rows have no generated wrapper, so only the raw client runs them. The
served behavior is the cost under test.

Preparation runs before submission and replay timing. Replay also submits once
before timing. Both clients retain an independent target for the
request and own the capabilities in their replies. Each keeps the sequence
and the input string in the argument vector. The actor keeps only the latest receipt, so its history does
not grow with the sample count. These calls do not measure durable Loam
commits or recovery.

Returned values pass through `std::hint::black_box` before the timer stops.

## Allocations and messages

Timing uses the normal allocators. A diagnostic build installs a Rust meter
and another meter shared by both Host contexts. The latter calls `System`
directly, so Rust does not count those allocations again. Transport allocations
outside those contexts remain outside that meter's scope.

Rows report successful allocation requests, requested bytes and the outstanding
byte change while holding the result. The two drop columns measure net
changes during release of that result alone. A negative number means the
allocator got bytes back. The request and connection are still live.

Requested bytes measure demand. The timing sample vector is reserved
beforehand.

The message pass forwards TCP through an observer that counts every outer
Syrup operation by direction. The Host trace skips control frames.
The observer watches the operation, result and request release, and teardown
through both EOFs. This includes deferred control traffic and queued frames
sent after their receiver closes during cancellation.

Forwarding errors fail until teardown starts. Frame lengths can differ because
independently minted names have different encoded lengths. The counter
`codec_frame_bytes` excludes TCP's decimal length prefix. The observer runs
in neither timing nor allocation passes.

## Copies we can count

Both ordinary paths copy the borrowed input into one string and move the reply
string. Both preparation paths copy the input once before querying the
sequence, then move it into one retained vector with an owned operation string.
Submission and replay borrow that vector and add no wrapper payload snapshot.
Both observation decoders move the cursor and notice strings into the
result. Each reserves one vector for 32 string headers. Refusing the last
notice drops the partial vector before the measurement ends.

The report records the source hashes behind this comparison. It does not count
all binding, codec, transport or system copies. Allocation demand and frame
lengths cannot provide that total. The profile attributes instructions to
visible copy callers, but inlining prevents a complete copied-byte count.

## Builds and generation

The build comparison selects only the raw or generated client. Raw builds do
not import generated modules. Both still compile the actor, TCP pair, runtime,
timers, assertions and profile bridge, with identical dependencies and settings.
The benchmark's committed Cargo lockfile fixes their dependency resolution.
All Cargo builds use `--locked`.

After warming both selections, each sample changes an unused compiler flag
for the top crate, forcing fresh compilation and linking. A sample fails if
Cargo compiles another crate.
Its dependency file also checks which generated modules were compiled.

Build times include Cargo bookkeeping and the deadline launcher. They exclude
full clean builds. Generation runs the built fixture verifier after warmup,
generates the selected corpus and compares it with checked-in files.
Compilation stays outside generation timing. Verification reads remain inside.

The RSS value from `wait4` bounds the generator's peak and includes inherited
memory before execution. It does not isolate the generator's resident memory.
JSON reports under `zig-out/bench-reports/` record revision, dirty state,
toolchains, container pin digest, CPU, kernel, memory and CPU affinity.
Storage metadata comes from the worktree's device number and its sysfs parents.
Only the model and rotational flag are published, with no disk identifiers.
Reports mark figures provisional when that metadata is unavailable.

The source inventory separates compiler code, embedded tests, qualification
sources, generated outputs and benchmark code. Helpers outside test blocks
count as implementation. Generated output gives no credit against compiler
maintenance cost. It counts nonignored repository source files, excluding build
outputs, manifests, and lockfiles.
