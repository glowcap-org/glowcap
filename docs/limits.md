---
type: static
description: The two numbers that keep a glowcap program inside its memory and its disk, and what each refusal means.
audience: human
sources:
  - resource: /src/driver/core/host/memory.zig
  - resource: /src/net/machine_memory.zig
  - resource: /src/loam/core/size.zig
  - resource: /src/loam/core/schedule.zig
  - resource: /src/c_abi/loam/supplied_size.zig
  - resource: /examples/zig/08_two_limits.zig
  - resource: /examples/zig/09_log_window.zig
  - resource: /bench/memory_limit_bench.zig
  - resource: /bench/memory_pressure_bench.zig
---

# Running inside a memory and a disk limit

A program gives glowcap two numbers: how much memory its Host may hold, and
how large each store may grow. With both set, a Host never allocates past its
number and a full store still reads, deletes, revokes and collects.
[Chapter 08](../examples/zig/08_two_limits.zig) sets the two numbers and
writes nothing else about pressure. [Chapter 09](../examples/zig/09_log_window.zig)
keeps a log taking lines in a store that is full.

## The memory number

Set it once, when the Host starts. It is a byte count, and
`machineMemoryShare` turns a share of the machine into bytes. On Linux the
share is of the container's limit when that is smaller than the machine. In
WebAssembly it is of the module's address space.

| Language | Set the limit | A share of the machine |
| --- | --- | --- |
| Zig | `Host.setMemoryLimit` | `driver.machineMemoryShare` |
| C | `glowcap_host_set_memory_limit` | `glowcap_host_machine_memory_share` |
| Rust | `Host::set_memory_limit` | `machine_memory_share` |
| Python | `Host.set_memory_limit` | `machine_memory_share` |
| TypeScript | `Host.setMemoryLimit` | `machineMemoryShare` |
| Racket | `host-set-memory-limit!` | `machine-memory-share` |

The number covers what the Host and its sessions allocate. A store's record
cache has its own fixed size, and your own allocations are yours, so choose a
share that leaves room for both.

Near its limit a Host stops reading calls that start new work. The sender's
bytes wait in the transport, so a busy partner slows down and nothing it sent
is lost or reordered. Releases, answers and aborts are still read, because
they give memory back.

| What happens | What the program sees | What to do |
| --- | --- | --- |
| A call waits for memory | Nothing. The call is served late. | Nothing. |
| A new session is refused | The open fails for memory and may be tried again. | Try again later. |
| A session is ended | It closes with an `OutOfMemory` abort, and the others carry on. | Reconnect. |

A session is ended only when input has waited as long as the Host's memory
patience, and the one ended is the one holding the most memory. A call also
waits when the rows it needs do not fit, as when a session's table of unread
answers has to double, and the Host refuses new work until they do. Two
settings change the tradeoff:

- **Memory patience** is how long input may wait before a session is ended.
  A long patience keeps every session and serves calls late. A short one
  ends a session sooner, so the rest are served sooner.
- **The session floor** is how many bytes a session may hold and still have
  its new calls read while the Host refuses new work. It keeps a quiet
  session served while a busy one fills the Host.

### How many sessions fit

`zig build bench-memory-limit -Doptimize=ReleaseFast` opens idle sessions
under 16, 64 and 256 MiB until the Host refuses one. It prints how many fit,
the bytes each holds, and the limit that 500,000 of them need. One run on a
64-bit ARM Linux machine printed these rows.

| Limit | Sessions that fit | Bytes each |
| --- | --- | --- |
| 16 MiB | 3,507 | 3,581 |
| 64 MiB | 17,630 | 3,567 |
| 256 MiB | 71,892 | 3,675 |

At that size 500,000 idle sessions need a limit near 1.7 GiB. A session that
holds answers its partner has not released holds more, so size the limit
for the work and not for the idle count. The same bench measures the cost
of the limit itself: a call under a limit took the same time as a call
without one, and a call the Host holds costs one refused feed.

`zig build bench-memory-pressure` runs a Host under a limit over loopback
while one partner floods it and another makes a small call at a steady
pace. It prints how late the quiet calls were served and how many sessions
the Host ended or refused, at several memory patiences.

The same three roles ran as separate processes with the server in a
container that has 64 MB of memory, on a machine with 20 processors. Four
partners flooded it for 30 seconds while a quiet partner made a call every
250 ms. The Host's limit was a share of the container, and every process
allocated from the C library.

| Share | Memory patience | Quiet calls answered | Slowest quiet call | Sessions ended | Sessions refused | Most the container held |
| --- | --- | --- | --- | --- | --- | --- |
| 25% | 2 s | 99 | 1 ms | 11 | 88 | 25 MB |
| 50% | 250 ms | 105 | 0.8 s | 67 | 27 | 56 MB |
| 50% | 2 s | 75 | 3.8 s | 11 | 6 | 49 MB |
| 50% | 8 s | 35 | 8.0 s | 2 | 1 | 41 MB |
| 60% | 2 s | 68 | 3.8 s | 9 | 3 | 54 MB |

Half of the quiet calls were answered within a millisecond in every run,
and the slowest waited between one and two memory patiences. A short
patience ends more sessions and serves the quiet partner sooner. A long
one ends few sessions and makes the quiet partner wait. At a 75% share the
kernel ended the server, so leave the rest of the process and the kernel
more than a quarter of the container.

## The allocator under a limit

The Host counts the bytes its sessions ask for. A process stays near that
count only when the allocator beneath reuses what a session frees. The C
library's allocator does: the container held about one and a half times
the limit. Zig's `std.heap.smp_allocator` keeps freed memory in one list
for each processor and a busy thread moves between the lists, so the next
session does not take what the last one gave back. The same run with that
allocator held three and a half times the limit, grew with every session
the Host ended, and was ended by the kernel at a 50% share. Held to one
processor it stayed at 9.2 MB under an 8 MiB limit.

A Zig program that limits a Host gives it `std.heap.c_allocator` or
another allocator that reuses freed memory. A Host made through the C
header without a context gets `std.heap.smp_allocator`, so a program
that limits one makes it with `glowcap_host_new_in` and a context
that carries its own allocator.

`Host.memoryStanding` and its form in each binding report whether the Host
refuses new work, how many sessions wait, and how many sessions it has
refused and ended. glowcap logs none of this.

## The store number

Give the engine its size when you open the store, as `capacity_bytes` in Zig.
The engine holds room back inside that size, so the store refuses a write
that adds data before it is full, and the room left is what deletes, revokes
and collection run in.

| What happens | What the program sees | What to do |
| --- | --- | --- |
| A write that adds data is refused | `error.StorageCapacity` in Zig, `GLOWCAP_LOAM_ERR_FULL` in C. The store is unchanged. | Delete records, or wait for collection and write again. |
| A delete or a revoke on a full store | It commits. | Nothing. |

A store collects on its own when its engine reports it near full, and again
when a write is refused. The storage worker the program already drives runs
the steps. `Store.size` in Zig, `glowcap_loam_store_size` in C and
`Store::size` in Rust report the bytes used, the size from which adds are
refused, and the number of writes refused.

The size can change while the store runs. `resize` on a Zig engine,
`glowcap_loam_sqlite_resize` and its siblings in C, and `Store::resize` in
Rust set it larger or smaller. A size below what the store holds is refused
and changes nothing. The refusal names its cause and the least size the
store takes, which for a disk store is its file's size until it is compacted.
`leastCapacity` on a Zig engine, `glowcap_loam_sqlite_least_capacity` and its
siblings, and `Store::least_capacity` read that size. A Host's least memory
limit is `Host.leastMemoryLimit`, the third number `glowcap_host_memory`
reads, and `least_memory_limit` in each binding.

A store in a browser has no file of its own. The
[browser store](loam/browser.md) reads how much the browser allows its site
and holds the store to that.
