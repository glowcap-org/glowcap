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

| Language | Set the limit | A share of the machine | Smallest limit |
| --- | --- | --- | --- |
| Zig | `Host.setMemoryLimit` | `driver.machineMemoryShare` | `Host.leastMemoryLimit` |
| C | `glowcap_host_set_memory_limit` | `glowcap_host_machine_memory_share` | Third output of `glowcap_host_memory` |
| Rust | `Host::set_memory_limit` | `machine_memory_share` | `Host::least_memory_limit` |
| Python | `Host.set_memory_limit` | `machine_memory_share` | `Host.least_memory_limit` |
| TypeScript | `Host.setMemoryLimit` | `machineMemoryShare` | `Host.leastMemoryLimit` |
| Racket | `host-set-memory-limit!` | `machine-memory-share` | `host-least-memory-limit` |

The number covers what the Host and its sessions allocate. A store's record
cache has its own fixed size, and your own allocations are yours, so choose a
share that leaves room for both.

Near its limit a Host stops reading calls that start new work. The sender's
bytes wait in the transport, so a busy partner slows down and nothing it sent
is lost or reordered. A release, an answer or an abort at the front of a
session's stream is still read, because it gives memory back.

| What happens | What the program sees | What to do |
| --- | --- | --- |
| A call waits for memory | Nothing. The call is served late. | Nothing. |
| A new session is refused | The open fails for memory and may be tried again. | Try again later. |
| A session is ended | It closes with an `OutOfMemory` abort, and the others carry on. A partner whose own write fails first still reads the abort. | Reconnect. |

A session is ended when input has waited as long as the Host's memory
patience, and the one ended is the one holding the most memory. The Host
ends one session at a time and measures a new wait before it ends another.
A session is also ended at once when memory runs out for a call the Host
has already taken from it, because that call cannot be read again.

A call also
waits when the rows it needs do not fit, as when a session's table of unread
answers has to double, and the Host opens no new session until they do. Two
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
partners flooded it for 37 seconds while a quiet partner made a call every
250 ms. The Host's limit was a share of the container, and the Host
allocated from a heap of its own.

| Share | Memory patience | Quiet calls answered | Slowest quiet call | Sessions ended | Sessions refused | Most the container held |
| --- | --- | --- | --- | --- | --- | --- |
| 25% | 2 s | 125 | 1 ms | 16 | 360 | 22 MB |
| 50% | 250 ms | 148 | under 1 ms | 106 | 52 | 38 MB |
| 50% | 2 s | 148 | 1 ms | 15 | 216 | 37 MB |
| 50% | 8 s | 54 | 15.8 s | 3 | 124 | 37 MB |
| 60% | 2 s | 134 | 3.8 s | 15 | 241 | 44 MB |
| 75% | 2 s | 148 | 1 ms | 16 | 511 | 60 MB |

Half of the quiet partner's calls were answered in under a millisecond in
every run. A call that arrives while the Host is at its soft limit is held
with the rest until the Host is under it. Each memory patience that runs
out ends one session, and input that arrives during a wait joins the next
one, so a held call can wait nearly two patiences. A partner that opens
while the Host is there is refused and tries again.

The heap held less than the Host's limit throughout, and no session of the
quiet partner was lost. Every flooding session the Host ended read the
abort that says why. A short patience ends more flooding sessions, and a
long one lets them wait. The container held four to ten megabytes more
than the limit. That memory is outside the Host's count, so leave that much
room beside the Host.

## The allocator under a limit

What the process pays for the memory a Host counts is up to the allocator
beneath, and an allocator shared by many threads can keep freed memory
where the next session does not find it.
With Zig's `std.heap.smp_allocator` beneath the Host, the same run held
three and a half times the limit, grew with every session the Host ended,
and was ended by the kernel at a 50% share.

So a limited Host allocates from a heap of its own, `pressure.Heap`. One
Host owns it and uses it on one thread. Memory a session frees serves the
next allocation of any size. The heap keeps the pools its recent peak used,
so use that rises and falls within them takes nothing from the operating
system, and it gives them back as later frees go by and when a session ends.
A block larger than a pool comes from the operating system and goes back to
it when freed. A WebAssembly program's memory never shrinks, so there a
freed block of that size is kept for the next one of its size.

Over this heap the Host counts what each block
costs in it, and the heap holds no more than the limit. So the limit bounds what the process pays
for the Host, even against a partner that leaves one small block in every
pool to keep the pools from going back. The heap refuses the pool that
would pass the limit, and work that fits in the pools it holds goes on.

The Host treats that refusal as the limit's own. The soft limit is
measured against the pools the heap has in use, and an allocation the heap
has no place for is remembered until one as large is made. So a partner
that pins pools meets the same hold, the same memory patience and the same
ending as one that fills tables. A new limit below the pools in use is
refused, and the least limit the Host reports includes them. The Host ends
the session that asked for the most bytes, which may not be the one whose
blocks pin the most pools.

A call on this heap took two percent less time than a call on
`std.heap.smp_allocator`. Allocating and freeing a session's blocks with no
Host around them took 29 ns a block on the heap and 33 ns on
`std.heap.smp_allocator`. A freed block is kept as it is for the next
allocation of its size, and is joined to its neighbors only when another
size needs the room.

A Host made through the C header has one unless its context carries an
allocator of the caller's own, which the Host then uses exactly as it was
passed. A Zig program makes the heap and counts over it:

```zig
const heap: *pressure.Heap = try .create(gpa, driver.heap_across_threads);
defer heap.destroy();
var memory: pressure.Allocator = .counting(heap.allocator());
```

`driver.heap_across_threads` lets a frame the Host lent be freed on any
thread. A program that frees every frame on the Host's thread passes
`.one_thread`.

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
| A write that adds data is refused | `error.StorageCapacity` in Zig. In C, a call on a resource returns `GLOWCAP_LOAM_ERR_FULL`, and an engine's own commit returns `GLOWCAP_LOAM_ERR_UNCHANGED` with that cause as its last error. The store is unchanged. | Delete records, or wait for collection and write again. |
| A delete or a revoke on a full store | It commits. | Nothing. |
| A revoke on a store that holds more than its size allows, as one does after a resize or on a disk that filled | It commits when it leaves the store no larger, and is refused like an add when it does not. | Delete records first. A delete commits while the store or its disk has room for the pages it writes. |

A disk engine also holds the store to its disk. Before each write it reads
the room the disk has left, and a store whose size is larger than its file
plus that room takes the smaller figure as its size. So a store larger than
its disk refuses adds the same way, before a commit meets a full disk. On
each disk engine a store of 2 GB on a 512 MB disk refused adds once it held
three quarters of the disk, kept reading, committed deletes, and took adds
again once the deletes had made room
(`zig build bench-loam -- --disk-fill=<directory>`).

A store held to its disk has no room past the disk, so a delete or a
collection step the disk cannot take is refused the same way. A store that
fills nearly all of its disk has no room for a collection step until deletes
bring it under.

SQLite writes its log before its file, and the disk pays for a write in
both until the log is copied over. So a SQLite store refuses a write larger
than half the room its disk has left, and when that leaves a write less than 4 MiB it first copies its log to the
file so the log's own bytes serve the write. It refuses a write that would
grow its file past the disk as well. The room is read before the write, so a commit can still meet a full
disk when something else fills it in between. That
write's [outcome is unknown](loam/store.md#when-a-writes-outcome-is-unknown)
and the store recovers as it does from any other.

A store collects on its own when its engine reports it near full, and again
when a write is refused. The storage worker the program already drives runs
the steps. `Store.size` in Zig, `glowcap_loam_store_size` in C and
`Store::size` in Rust report the bytes used, the size from which adds are
refused, and the number of writes refused, as the last commit left them.

The size can change while the store runs. `resize` on a Zig engine,
`glowcap_loam_sqlite_resize` and its siblings in C, and `Store::resize` in
Rust set it larger or smaller. A size below what the store holds is refused
and changes nothing. The refusal names its cause and the least size the
store takes.

A disk store's least size follows its file, which shrinks only when it is
compacted.
`leastCapacity` on a Zig engine, `glowcap_loam_sqlite_least_capacity` and its
siblings, and `Store::least_capacity` read that size.

A store in a browser has no file of its own. The
[browser store](loam/browser.md) reads how much the browser allows its site
and holds the store to that.
