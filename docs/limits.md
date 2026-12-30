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
patience, and the one ended is the one holding the most memory. Two settings
change the tradeoff:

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
