---
type: static
description: How a Loam Store prepares reads and writes for a storage worker and handles their outcomes.
audience: human
sources:
  - resource: /src/loam/core/
  - resource: /src/loam/engines/
---

# Stores, transactions and reads

A `core.Store` keeps validated records in memory and emits read requests and
write batches. A worker runs them against an engine and reports the result,
and the Store touches no disk and starts no thread. The
[integration guide](../loam.md#choosing-an-integration) explains who drives
that worker, and [SQLite operations](sqlite.md) and
[LMDB operations](lmdb.md) cover the disk engines.

```mermaid
flowchart LR
    Store["core.Store<br/>decides, keeps the cache"] -->|"a read request or a write batch"| Worker["storage worker"]
    Worker -->|"runs it"| Backend[("a storage engine")]
    Worker -->|"completeRead or completeWrite"| Store
```

## Opening a store

A disk store is one directory, owned by one process at a time. SQLite is the
default disk engine, and `Lmdb` opens the same way.

To create one, make an empty directory, choose a fresh store identity, and call
`Sqlite.open(path, .{ .opening = .{ .id = identity, .mode = .create } })`. To
reopen it, pass `.mode = .open`. The engine checks that the identity matches. Missing
metadata, an existing store on create, an identity mismatch, and another process
holding the directory are distinct failures. No error falls back to volatile
storage or resets an existing store.

A program that saves its store identity before it first opens the store can
use `.mode = .bootstrap`. It creates the store if it is missing, opens it
if it exists, keeps existing records, and refuses damaged or mismatched
metadata. Switch to `.open` once your program knows the store holds its
application root, so a missing store is reported instead of quietly replaced
by an empty one.

Construct `core.Store` from the engine's claimed metadata, your schema
descriptors, and explicit memory limits. The Store borrows the schemas for its
whole lifetime. Keep the Store and its engine at stable addresses while a
worker borrows them.

One execution context owns each Store and delivers its completions. Workers
receive batches or read requests and never mutate the Store themselves. SQLite
and LMDB allow concurrent reads and one writer, and the Store has at most one
write in flight.

The in-memory engine needs its calls serialized, which its C archive does for C
and Rust. It allows several readers or one writer. A second writer, or a read
during a write, returns `Busy`, so every borrowed row stays valid without a
copy.

A disk engine holds a fixed number of read transactions at once, and
`readerCapacity()` reports it. SQLite opens
<!-- value ../../src/loam/engines/sqlite/mod.zig max_readers -->4<!-- /value -->
reader connections by default and LMDB
<!-- value ../../src/loam/engines/lmdb/mod.zig max_readers -->16<!-- /value -->
reader slots, and the C archives open those defaults. `hosting.Worker` takes
that count and hands out no more reads at once, so a pool of any size never
exceeds it. A read begun past it outside the worker is refused as
`ReaderCapacity`.

## What must survive a restart?

Use a local filesystem that honors file locks and keeps the store directory
at a stable path. Keep all the engine’s files together. A network share or a
directory that another tool replaces while the store is open falls outside
this contract.

For a committed change to survive a power cut, every layer from the filesystem
through a virtual disk or controller to the drive must honor write ordering
and flush requests. A cache that acknowledges a flush while the only copy is
in volatile memory can lose an acknowledged write. Check the storage provider’s
flush policy and power protection before relying on recovery after power loss.

[SQLite](sqlite.md#durability) and [LMDB](lmdb.md#durability) use different
commit sequences. The [failure tests](../stability.md#storage-failure-coverage)
kill processes and inject I/O errors. A process kill leaves the operating
system’s cache alive. Those tests cannot tell you whether a new directory
entry, a pending write or a drive’s cache would survive a power cut.

## Changing records

A transaction runs these steps in order:

1. `begin`.
2. `allocateId` for each new record.
3. `putCopying` or `remove` for each change.
4. `prepare`, then `beginWrite`.

When the change builds a cycle, allocate every new ID before writing any
record, so each record can name the others.

A record carries its schema and version, its payload, its typed edges, and
whether it is a root. `putCopying` takes the revision of the record it
replaces, or null for a new one, so an edit prepared from stale data is
refused instead of overwriting a newer change. It copies the proposal and
assigns the next committed revision. Changing the root flag is part of the
same atomic write as the content.

`beginWrite` returns a batch that borrows Store-owned memory. Your worker runs
`backend.commit(batch)` and delivers the outcome to `Store.completeWrite`.
A successful `completeWrite` means the Store took the outcome, not that the
write committed, so check the outcome itself. In a Host-based program, run disk
engine storage on your existing executor, never inside the Host's own
processing of a message.

## When a write's outcome is unknown

An I/O failure or lost completion can leave a write whose result nobody knows.
The Store keeps the batch and refuses reads and new writes until you recover
it:

1. Join the worker that ran the write and finish any other engine transactions.
2. Get `Store.recoveryBatch` and pass it to the backend's `recover`.
3. Deliver what recovery found through `Store.resolve`.

Disk-engine recovery needs exclusive access and reports `Busy` while an
operation still holds the engine. If recovery fails, the write stays unknown,
so keep the batch and try again.

Keep the Store and engine open until recovery succeeds. Closing and reopening
the engine starts a new Store, as a process restart does, and the new Store
cannot recover the old one's write.

A timeout or an abandoned caller does not prove the write aborted, so neither
one lets the Store take new work. The [storage tests](../../test/loam/engines/storage_test.zig)
run these paths with complete and interrupted transactions.

## Reading records

Reads mirror writes. `Store.acquire` returns either a lease on a version
already in memory or a read request. Your worker runs `backend.read(request)` and
returns the result to `Store.completeRead`. Acquire again to get the lease.
A second request for a record that is already loading reports `PendingRead`
instead of issuing another load. Loam keeps no list of callers waiting on
that load, so your code must.

`Store.view` borrows the validated record bytes until `Store.release`. A held
lease can keep an older version readable after a later commit. A lease token
that was released, came from another Store, or is out of date
is refused. Canceling a read keeps its buffer until the worker finishes, and
the canceled result never reaches the cache.

`currentView` refuses a lease on an older version, so code that decides what
a capability may do always sees the current record. `view` still reads older
versions.

## Cache and memory

Each cache slot holds either a read in progress or a record's bytes in memory,
which never change. Completion checks the bytes once, and later views borrow
them after checking the lease.

A read reserves a maximum-size record buffer, because the engine reports the
length only when it returns the record. Completion copies the record into a
buffer of its encoded size and frees the reservation, so the cache charges each
resident record its real size. During that copy the heap briefly holds one
record beyond the budget. A transaction can opt into `retainOnCommit`,
which moves its prepared buffers into free cache slots at their actual encoded
size. That installation allocates nothing
and never evicts a version that a lease still holds.

A walk that knows which records it needs next can read them early. Restoring a
page of references and checking a receipt's edges both start up to
`Limits.read_ahead` reads ahead of the record they wait on. An early read
holds a cache slot until the walk pins its record or a commit makes it stale.
It never takes the last free slot or the last record's worth of the byte
budget, and a walk that needs room waits for an early read to land rather than
being refused. Size `cache_slots` and `resident_bytes` for the walk's own
leases plus this depth.

These budgets are independent of each other and of the store's object count:

- the cache byte limit and its occupancy
- the slot and lease tables, each with a bounded setup cost that includes one
  checked record header per slot
- staged writes, with their own byte and mutation limits

Encoding measures a record before allocating and copies each changed record
once. Disk engine reads copy into the reserved buffer and finish before
returning.
The in-memory engine's data and both disk engines' page caches sit outside the
Store's cache budget. [SQLite operations](sqlite.md#transactions-and-connections)
and [LMDB operations](lmdb.md#read-failures) describe those separate costs.

Store metadata reports the object count, root count, and exact encoded record
bytes. Those totals exclude indexes, database pages, cache metadata and
in-flight writes, so they measure neither the reachable graph nor process
memory.

## When a store fills

Every engine holds its store to the size you opened it with, and keeps part
of that size for the work that frees room. Each commit is one of four kinds,
and each kind has room the kind before it cannot use.

| Kind of commit | It is refused |
| --- | --- |
| Adds records or record bytes, or takes a new name | while the store holds three quarters of its size, and when it would pass seven eighths |
| A declared removal that adds, such as a revoke | when it would pass halfway between seven eighths and fifteen sixteenths |
| Leaves the store no more records and no more record bytes than it held, and takes no new name: a delete or a smaller replacement | when it would pass fifteen sixteenths |
| A collection step | when its marks do not fit in the room free below three quarters and the last sixteenth, which is its own, together |

A refused commit fails with `error.StorageCapacity` and changes nothing. So a
store that adds have filled still revokes, deletes and collects, and it
takes adds again once it holds less than three quarters.

An engine with a file also reads the room its disk has left before each
write. While the file plus that room is less than the size you gave, that
smaller figure is the size these fractions are of.

Loam decides the kind from the record count, the record bytes and the names
before and after the commit, so
a caller declares nothing for a delete or a smaller replacement. A record
written again with the same content is no larger, though the revision it
carries is.

`Store.declareRemoval` marks the batch being staged as a removal, and managed
access calls it for a revoke, a resource delete, each maintenance step, and a
call that only drops references and keeps no receipt. `Store.declareNetRemoval`
marks a batch that adds a record as a removal only if it leaves no more record
bytes, and managed access calls it for any other call that only cuts content.
A call that also creates a resource or changes the participants declares
nothing.
Each engine measures its own use: the in-memory
engine counts key and value bytes, SQLite counts the pages in use, and LMDB
counts its tree pages and the pages a transaction frees. The file engines
also keep a few pages outside every limit, because a delete needs pages to
run.

If you supply the key-value storage through the C work interface, you
measure its usage. Call
`glowcap_loam_store_report_size(store, used, limit, quota)` when the
figures change. Set the limit no higher than the storage quota. If they
share a single limit, pass zero for the quota.

A browser might give your origin more space while your application keeps
the same limit. Reporting both lets a blocked collection try again without
letting the store grow past your limit. `glowcap_loam_store_least_capacity`
reads the smallest limit you can report, including any space a collection
has borrowed.

## What a commit costs

Batch validation reads each changed record, its committed revision, and the
targets of the strong edges the change introduces. An edge the committed
revision already held was verified when it committed and is not fetched
again. The batch lists its changes in identity order, so a target inside the
batch is found by binary search over that list, never by reading the store. A
strong edge to a record the batch removes refuses the batch.

Each commit measures the store before and after it applies the batch, to
decide whether the batch may grow it. LMDB reads counters it already holds,
SQLite asks for its page count and free-page count each time, and the
in-memory engine walks the batch's entries.

After a commit, unchanged records in the cache stay valid for the new
revision. Changed and removed records go stale, and `retainOnCommit` can put
the new versions straight into the cache. Each lease keeps the revision it was taken
at, so reused bytes never make an old lease current. A read in progress is
refused if any commit lands before it completes.

## Adding a storage engine

An engine is the technology that holds bytes, and Loam asks one thing of it:
transactions. [`core/backend.zig`](../../src/loam/core/backend.zig) states the
contract: the read and write transaction operations, `readerCapacity`, how
long a returned slice stays valid, and how a refused `put` or `remove` ends
the transaction. Keys are byte strings compared in byte order, and `next`
returns the first row under a prefix after a floor. The floor can sort before
the prefix or lie outside it.

`core.backend` derives the worker's read, commit, lookup, and recover from any
engine once, so an engine implements no record logic. `checkEngine` and
`checkBackend` refuse at compile time with a message that names the missing
operation. The shared engine scenarios in `test/loam/core/engine_scenario.zig`
exercise this contract, and a test root such as
`test/loam/core/engine_test.zig` runs them against an engine. A refused
`close` while a transaction is open is `error.Busy`, and the engine then
starts no new transaction until the close is retried.

`commit` reports a failure as refused only when the library's own code proves
the write never reached its commit point, and as unknown otherwise. The
engine's error mapping names the proof beside each refused code, and the
[SQLite page](sqlite.md#commits) shows both outcomes.

SQLite, LMDB, and the in-memory `Volatile` are the engines in this library. The
browser's IndexedDB reaches Loam through the C key-value callback instead
(`GlowcapLoamKvFn` in `glowcap_loam.h`), the path for any engine that cannot
block. A C archive
for a new blocking engine applies `src/c_abi/loam/executor.zig` to the engine,
the way `src/c_abi/loam_lmdb/mod.zig` does for LMDB. The Rust binding opens an
engine through an `Engine` value, and that trait is sealed, so a new engine is
added inside the binding crate.

## Closing a store

Finish or cancel reads, recover any unknown write, release leases, then
deinitialize the Store.
Closing a disk engine is covered in [SQLite operations](sqlite.md#closing)
and [LMDB operations](lmdb.md#closing).
