---
type: static
description: How to size a Host and a store, what each limit covers, and how to handle a refusal.
audience: human
sources:
  - resource: /src/driver/core/host/memory/limits.zig
  - resource: /src/driver/core/host/memory.zig
  - resource: /src/driver/core/host/memory/holdings.zig
  - resource: /src/driver/core/host/memory/frames.zig
  - resource: /src/driver/core/host/memory/waits.zig
  - resource: /src/net/machine_memory.zig
  - resource: /src/net/completion_resident/teardown.zig
  - resource: /src/loam/core/size.zig
  - resource: /src/loam/core/schedule.zig
  - resource: /src/c_abi/loam/supplied_size.zig
  - resource: /apps/rooms/rust/glowcap/src/resources.rs
  - resource: /bindings/rust/src/browser/events.rs
  - resource: /examples/zig/08_two_limits.zig
  - resource: /examples/zig/09_log_window.zig
  - resource: /bench/memory_limit_bench.zig
  - resource: /bench/memory_pressure_bench.zig
---

# Running inside a memory and a disk limit

Set a memory limit for the Host and a size for each store. Both leave
room for work that frees space. A busy session can still send a release,
and a store that refuses new records can still collect old ones.

[Chapter 08](../examples/zig/08_two_limits.zig) sets both limits.
[Chapter 09](../examples/zig/09_log_window.zig) shows how to keep writing
to a full store by retiring old log entries.

## The memory number

Set it once, when the Host starts. It is a byte count, and
`machineMemoryShare` turns a share of the machine into bytes. On Linux the
Host uses the smaller of physical memory and the limits it can read for
the process and its ancestors under `/sys/fs/cgroup`. If the service hides
those files or mounts them elsewhere, set the byte limit explicitly.
In WebAssembly the share is of the module's address space.

| Language | Set the limit | A share of the machine | Smallest limit |
| --- | --- | --- | --- |
| Zig | `Host.setMemoryLimit` | `driver.machineMemoryShare` | `Host.leastMemoryLimit` |
| C | `glowcap_host_set_memory_limit` | `glowcap_host_machine_memory_share` | Third output of `glowcap_host_memory` |
| Rust | `Host::set_memory_limit` | `machine_memory_share` | `Host::least_memory_limit` |
| Python | `Host.set_memory_limit` | `machine_memory_share` | `Host.least_memory_limit` |
| TypeScript | `Host.setMemoryLimit` | `machineMemoryShare` | `Host.leastMemoryLimit` |
| Racket | `host-set-memory-limit!` | `machine-memory-share` | `host-least-memory-limit` |

The limit covers protocol state, session queues and the buffers a driver
allocates through the Host. Leave room for the store's record cache, your
application and the binding. In particular, the C wrapper allocates its own
space to translate arguments and replies. A large nested reply can need
both representations at once.

For example, `rooms-server --memory-ceiling=67108864` gives the directory
Host 64 MiB. The session, archive, IRC server and IRC bridge take the same
option. Startup fails if that limit leaves too little room for the
configured frame size.

By default each service takes a share of the memory it can measure.
Two session services in one container both see the same total, so budget
for both processes and their stores. If the system reports no memory size,
the Host runs without a limit unless you set one explicitly.

For a running session with local control, use its private workspace
directory. Inspect the current allocation and the smallest limit the
Host can accept before changing it. The figures are in bytes.

```sh
glowcap apps rooms session memory --dir "$workspace"
glowcap apps rooms session memory --dir "$workspace" --limit 67108864
glowcap apps rooms session memory --dir "$workspace" --limit startup
```

The example sets 64 MiB, then restores the original limit. The command
cannot raise the limit above the startup ceiling. A null ceiling means
the session started without a limit. The local socket still works when
the Host refuses new calls. Changes last until restart.

Near its limit a Host stops reading calls that start new work. The sender's
bytes wait in the transport. If the session resumes, the Host reads them in
order. A release, an answer or an abort already at the front of a session's
stream can still free memory. On a sealed connection even a release
can wait if other sessions hold the space needed to open its record.

A browser can keep delivering messages after the Host stops reading.
The Rust adapter bounds the queue for each WebSocket and data channel.
If the next message would exceed the byte or message limit, the adapter
closes the connection. A Host limit alone cannot slow that sender or
bound the browser process.

| What happens | What the program sees | What to do |
| --- | --- | --- |
| A call waits for memory | Nothing. The call is served late. | Nothing. |
| A new session is refused | The open fails for memory and may be tried again. | Try again later. |
| A session is ended | The local cause is `OutOfMemory`. If the Host cannot send the abort, the partner sees a disconnect. | Reconnect and check the outcome of outstanding calls. |

When a read or a sealed write runs out of room, the Host gives it time
to finish. If it still cannot proceed after a full interval of **memory
patience**, the Host can close one session. It waits for the embedder
to release that session before closing another. A call already accepted
cannot be replayed, so running out of memory during that call can end
its own session immediately.

If you drive a Host through C, call `glowcap_host_memory_progress` after
each drain and after changing memory patience. Call it too when a feed,
resume or outbound take needs memory. If the Host can't get a buffer to
seal a frame, the frame stays queued. Retry the take on `FLUSH` or after
`GLOWCAP_HOST_MEMORY_RETRY_MS`.

A positive result in `out_wait_ms` tells you when to call again, even
on a quiet connection. Zero means drain now. A negative result means
there's no deadline. Keep that clock separate from retries. For example,
a Host with 100 ms of patience needs attention before a 250 ms retry.

If you collect actions in batches, run the batch and yield to your
writers when you see `RESUME`. After a final `FLUSH`, the first clock
reading after you take `RESUME` starts one retry interval for the writer
to seal the frame. Draining the queue again cannot shorten it. If the
Host observes room at any point, a new refusal starts a fresh wait.

A shorter interval gives other sessions a chance sooner, at the cost of
more disconnects. The **session floor** lets a small session keep making
calls while the Host refuses new work. It applies to the tables and
output the session keeps for its partner. The call still needs room
under the hard limit.

### Which session closes?

The Host returns spare stream buffers first. If that makes room, nobody
disconnects. If the last wait clears on retry, the Host skips selection even
when memory use is still high. Once the Host accepts a partial frame,
the time it spends waiting for the next byte doesn't count.

When a request still needs room, the Host estimates what each session
would give back. The largest is the default choice. If that session is
already ending, the Host waits for its release. At the hard limit,
or while a failed allocation still waits, the Host sticks with that choice.

Suppose one session holds 10 MiB and another holds 8 MiB. The first keeps
sending. The second still has 3 MiB of the same output in its queue after
the whole wait. If the Host needs 2 MiB, it picks the second session.
If it needs 4 MiB, it picks the first.

The Host counts old output twice if it covers the shortage. The weighted
score has to beat the largest holding outright. If the Host couldn't
allocate a write buffer, it ignores that session's stalled output.
A slow network and a partner that stopped reading can look alike.

If the Host is waiting for an answer from the largest session, it can
sometimes keep that call alive. Say the Host needs 20 MiB and the session
holds 100 MiB. If stalled output hasn't decided the choice, a quiet
session holding 97 MiB could close instead. Giving up 20 MiB or more
would cost too much.

Only work the Host started on a session can spare it. A partner can't
buy that preference by asking for an answer, pipelining more calls onto
it or waiting for a gift. When the Host forwards a call, it protects the
send on the destination session. The reply it owes the caller still
counts toward finishing the source session.

The Host looks for a session with no pending operations, queued messages,
held reads or writes, or deferred answers it can see. It checks the final
candidate for output still owed through other sessions. Even a quiet
session can hold answers the partner hasn't released. The partner may
also have calls on the way. The Host can only protect work it knows about.

The quiet session must cover the shortage and leave at least as much
again, or its session floor if larger. That margin is an estimate.
The Host can't see the partner's own work or predict which heap pools
will empty.

### After a disconnect

When the Host ends a session to reclaim memory, it tries to tell the
partner why. A TCP socket closed with unread input can reset the stream
before the partner sees that last frame. After sending the abort, the
TCP transport ends writes and discards incoming bytes until the partner
ends its stream or the original close deadline expires. An ordinary
close skips this wait.

If you own the TCP stream in a C application, finish writing the frames
queued before `CLOSE`. After a successful flush, ask
`glowcap_host_session_pressure_abort_flushed` whether to drain. Keep
one reader on that stream and discard the bytes it receives. The driver
does this for you when your stream provider supplies `finish_writes`.

A partner can reconnect and fetch an object again while the Host
still lacks room for all its calls. The new session faces the same
limits. If the Host holds a frame, let it retry when memory frees up.
If the previous connection broke after a call went out, check its
outcome before attempting it again.

Until the Host observes room again after release, it picks the largest
holding if another wait expires. Two sessions can share a heap pool,
so closing one may leave the whole pool in use.

Suppose the Host saw room and is short again a second later. Closing the 97 MiB
session instead of the 100 MiB one would give up 3 MiB. This time
the Host will make that trade only if memory use has already fallen
by more than 3 MiB during the new wait. Raising the limit doesn't count.
If use is flat or rising, the largest session closes.

The Host resumes weighing stalled output and drops this extra condition
once it has seen room after release and a full patience interval has
passed without another observed refusal. It keeps no history about who
reconnected.

### How many sessions fit

Run `zig build bench-memory-limit -Doptimize=fast` to open idle sessions
until the Host refuses another. On a 64-bit ARM Linux host the custom
heap held the following averages. Each average includes space in active
pools beyond the requested bytes and excludes the empty Host.

| Limit | Sessions that fit | Heap bytes per session |
| --- | --- | --- |
| 16 MiB | 3,276 | 3,788 |
| 64 MiB | 16,573 | 3,784 |
| 256 MiB | 69,290 | 3,810 |

That puts 500,000 **idle** sessions near 1.8 GiB. Outstanding calls,
unreleased answers and transport buffers all change the estimate.
Use `zig build profile-memory-limit` to compare instruction counts for
the same workload under Callgrind.

`zig build bench-memory-pressure` runs a Host under a limit over loopback
while one partner floods it and another makes a small call at a steady
pace. It prints how late the quiet calls were served and how many sessions
the Host ended or refused, at several memory patiences.

The same three roles ran as separate processes with the server in a
container limited to 64 MiB, on a machine with 20 processors. Four
partners flooded it for 37 seconds while a quiet partner made a call every
250 ms. The Host's limit was a share of the container, and the Host
allocated from a heap of its own.

| Share | Memory patience | Quiet calls answered | Slowest quiet call | Sessions ended | Sessions refused | Most the container held |
| --- | --- | --- | --- | --- | --- | --- |
| 25% | 2 s | 148 | 1 ms | 16 | 164 | 21.8 MiB |
| 50% | 250 ms | 148 | under 1 ms | 109 | 50 | 36.9 MiB |
| 50% | 2 s | 148 | 1 ms | 14 | 345 | 35.8 MiB |
| 50% | 8 s | 148 | under 1 ms | 3 | 85 | 35.3 MiB |
| 60% | 2 s | 148 | 1 ms | 18 | 183 | 43.2 MiB |
| 75% | 2 s | 148 | 1 ms | 17 | 323 | 52.1 MiB |

The quiet client received all 888 answers within a millisecond in this
run. In an earlier run during development it stayed connected but waited
eight seconds for one answer. Memory patience sets how long the Host
waits for room. It gives no deadline for a reply.

The flooding clients received the reason for every disconnect they
observed. The server count can be higher because it runs for three
seconds after the clients stop. The peak column includes memory outside
the Host, so leave room for the rest of your process and measure it under
your own workload.

### What builds up in a browser?

In Chromium, two Rooms Hosts exchanged a burst of 64 calls of 4 KiB
each. The receiver ran at its lowest accepted memory limit. Giving small
sessions a floor let all 64 calls finish without raising that limit.

The adapter can hold up to 1 MiB or 256 messages per connection,
whichever comes first. Sampling the queue after each arrival in a
separate run gave these peaks.

| Transport | Most bytes queued | Most messages queued |
| --- | ---: | ---: |
| RTCDataChannel | 272,664 | 63 |
| `clear-relay` | 272,979 | 126 |
| Noise relay | 270,965 | 63 |

The cleartext relay used twice as many queue entries for nearly the same
number of bytes. Measure both under sustained traffic before choosing
a limit. The browser and the rest of the page use additional memory.

## The allocator under a limit

What the process pays for the memory a Host counts is up to the allocator
beneath, and an allocator shared by many threads can keep freed memory
where the next session does not find it.
With Zig's `std.heap.smp_allocator` beneath the Host, the same run held
three and a half times the limit, grew with every session the Host ended,
and was ended by the kernel at a 50% share.

A limited Host owns a single-threaded heap, `pressure.Heap`. Sessions
can reuse memory freed by other sessions. The heap keeps enough pools
to handle another burst, then returns spare pools as blocks are freed
and sessions end.

A large block gets its own pool. With Zig's page allocator, freeing the
block returns that pool to the operating system. In WebAssembly, linear
memory cannot shrink. The allocator can reuse the pages and the heap
charges whole pages, including the allocator's bookkeeping.

One small live block in each pool can keep almost empty pools in use.
The heap refuses another pool if it would cross the limit. Work that
fits in existing pools can continue.

The Host treats that refusal as the limit's own. The soft limit is
measured against the pools the heap has in use, and an allocation the heap
has no place for is remembered until one as large is made. So a partner
that pins pools meets the same hold, the same memory patience and the same
ending as one that fills tables. A new limit below the pools in use is
refused, and the least limit the Host reports includes them.

The Host ranks sessions by the bytes in their tables, queues and
buffers. The session with the highest count can differ from the one
keeping the most pools in use.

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

`Host.memoryStanding` and its form in the Rust, Python, Racket and TypeScript bindings report whether the Host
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
| A delete or revoke after adds stop | It can use the space reserved for removals. | If the batch still does not fit, delete in smaller batches or free disk space. |
| A revoke on a store that holds more than its size allows, as one does after a resize or on a disk that filled | It commits when it leaves the store no larger, and is refused like an add when it does not. | Delete records first. A delete commits while the store or its disk has room for the pages it writes. |

LMDB and SQLite check the free space on the filesystem before starting
a write. A failed measurement stops the transaction. Keep the database
and its log as regular files in the store directory. Only the log can
be absent. The store can take a smaller limit while the disk is full
and return to its configured size as space comes back.

SQLite writes changed pages to a log before copying them to the database.
The engine budgets for both copies and tries to reuse the log when space
is tight. A tree split can write more pages than the estimate, and another
process can consume space after the check.

A refusal before commit leaves the store unchanged. If a commit reaches
a full disk and its [outcome is unknown](loam/store.md#when-a-writes-outcome-is-unknown),
free space and recover the pending write with its original ticket. Keep
the store alive while the engine reopens its files and checks the receipt.
Retry the write only if recovery confirms it committed nothing.

A store collects on its own when its engine reports it near full, and again
when a write is refused. The storage worker the program already drives runs
the steps. `Store.size` in Zig, `glowcap_loam_store_size` in C and
`Store::size` in Rust report the bytes used, the size from which adds are
refused, and the number of writes refused, as the last commit left them.
While collection borrows space from its reserve, both the used bytes and
the reported threshold include that loan. Comparing the two tells you
whether an add can start. A large batch can still run out of space.

The size can change while the store runs. `resize` on a Zig engine,
`glowcap_loam_sqlite_resize` and its siblings in C, and `Store::resize` in
Rust set it larger or smaller. A size below what the store holds is refused
and changes nothing. The refusal names its cause and the least size the
store takes.

A disk store needs room for its file, the reserve for deletes and any
space a running collection has borrowed. Compaction can shrink the file.
Finishing the collection returns the borrowed space.
`leastCapacity` on a Zig engine, `glowcap_loam_sqlite_least_capacity` and its
siblings, and `Store::least_capacity` read that size.

A store in a browser has no file of its own. The
[browser store](loam/browser.md) reads how much the browser allows its site
and holds the store to that.
