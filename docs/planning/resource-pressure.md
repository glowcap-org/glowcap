# Memory and storage under pressure

Status: active plan, waiting for maintainer review before work starts.
Delete this plan when its last step lands and its
[roadmap item](../roadmap.md#what-starts-next) closes.

## What this is for

A program built on glowcap should not crash because it used more memory than
its machine has, and it should not stop working because its store filled up.
Today both can happen. A Host has no total for the memory it uses, and a
store that fills stays full until an operator acts.

This plan gives glowcap two guarantees.

- **Memory.** A Host is given one number. glowcap never uses more than that
  number and never crashes because of it.
- **Storage.** A store is given one size. It is hard to fill by accident. When
  it is full, the writer responsible is told how to free room, and reading,
  deleting, revoking and collecting all keep working.

## Where things stand

- A store's records in memory are already bounded. The record cache has a
  fixed size and drops its oldest records, which are read again on demand.
- A session has many separate limits and no total. Four of them are 16 MiB
  each, so the default 1,024 sessions may hold 64 GiB between them.
- A store accepts writes until it reaches the size it was opened with, and
  then refuses them. Collection needs free space to run, so a full store
  cannot free itself.
- Rooms history, session inboxes and direct-message lines each keep a fixed
  number of recent entries and drop the oldest. Other growing records have no
  such rule.

## The decision

Every limit has two marks, a soft limit and a hard limit, and the same rule
applies to memory and to storage.

1. **Below the soft limit** nothing is refused.
2. **At the soft limit** glowcap gives room back, cheapest loss first:
   garbage, then cached copies, then data older than its declared window,
   then work that has not started. Work that has started is never given up.
3. **Between the soft and hard limits**, when giving room back is not enough,
   new work is refused or paused. Refusing stops only once use falls to a
   resume point below the soft limit, so the system does not switch on and
   off at the line.
4. **The hard limit is never passed.** The gap below it covers work already
   in flight when refusing starts.
5. **Room above the hard limit is kept for the work that frees room**:
   collection, deletes and revokes.

For memory, the work that is paused is reading from the sessions that use the
most. A session is an ordered stream, so a peer that is not read from is
slowed by its own transport with no change to the protocol. Each session
keeps a small floor, so a quiet peer always has room. A session that stays
over at the hard limit is ended, and only that session.

Every limit is a setting, so a test can make it small and reach it in
seconds.

Other ways this could go, and why not:

- **A single hard limit.** This is what each part does today. The next
  request is refused whoever made it, and nothing is given back first.
- **A ledger that lends spare room between parties by promised shares.** It
  lets an idle party's room be used by a busy one. It is a large mechanism,
  and fixed floors give the same protection to a quiet peer. It can be added
  over the gauge if fixed floors prove wasteful.
- **Flow-control messages between peers.** OCapN has none, and adding one
  would break interoperation. Not reading from a session slows the sender
  without it.

## Steps

Each step is one pull request with its own test, which sets the limit small
enough to reach.

### The gauge

1. **A pressure gauge.** One small type with no dependencies holds the bytes
   in use, the soft limit, the hard limit and the resume point, and says
   whether a request is admitted. Memory and storage both use it. The test
   covers each mark, the resume point, and the room kept for work that frees
   room.

### Memory

2. **A Host memory total.** Every allocation glowcap makes for a Host is
   counted into one gauge, set by one Host setting. The test fails
   allocations at every point and shows no path crashes or leaks.
3. **Give room back at the soft limit.** The record cache drops records, and
   calls that have not started are dropped with an error their caller can
   retry.
4. **Pause the largest sessions.** Between the soft and hard limits the Host
   stops reading from the sessions using the most, above each one's floor.
   Reading one more frame is always possible, so a Host waiting on an answer
   from a paused peer still gets it.
5. **End the worst session at the hard limit.** The test floods one session
   beside a quiet one and shows the quiet one is never refused.

### Storage

6. **A store gauge.** The store's bytes in use are held against soft and hard
   limits taken from its size.
7. **Collection runs on its own.** It runs continuously and is made urgent at
   the soft limit.
8. **Windows.** Each kind of record that grows without end declares how much
   it keeps when it is created. Past the soft limit, the oldest beyond the
   window is removed first.
9. **Refuse and reserve.** Between the soft and hard limits ordinary writes
   are refused with an error that names how to free room. Room above the hard
   limit is used only by collection, deletes and revokes. The test fills a
   store and shows it still reads, deletes, revokes and collects.

### The whole process

10. **A constrained machine.** A container with 64 MB of memory and a 512 MB
    disk runs only the built product. One peer floods it while a quiet peer
    makes a small call each second, and a second run fills the disk. The
    results are recorded beside the tests.

## Parallel work

Step 1 is one lane, because every later step uses the gauge. After it lands
the plan splits into two lanes.

- **Memory lane.** Steps 2 to 5. It owns the Host, the session layer and the
  call budget.
- **Storage lane.** Steps 6 to 9. It owns the store, collection and the
  Rooms records that declare windows.

Step 3 touches the record cache, which the storage lane also reads, so step 3
lands before step 6 starts. Step 10 follows steps 5 and 9 and belongs to
whichever lane finishes last. Each lane edits this plan only to delete its
finished steps, and the lane that lands step 10 updates the shipped inventory
and the known limitations.

## Questions for you

1. **Grant limits.** A Loam grant carries numeric limits. If two grants made
   from one limited grant can each spend the whole limit, should a derived
   grant spend its parent's balance instead? This plan does not change that.
2. **Default sizes.** Should a Host with no memory setting pick a default
   from the machine, or refuse to start until one is given?

## Where the code is

- The gauge: a new file in `src/foundation/`.
- Host settings and the session count: `src/driver/core/host/configuration.zig`.
- Session limits: `src/ocapn/session/limits.zig`.
- The record cache: `src/loam/core/residency.zig`.
- Store limits: `Limits` in `src/loam/core/store.zig`.
- Collection and its bounds: `docs/loam/collection.md` describes them.
- The store's capacity boundary: `docs/boundaries.md` and
  `docs/threat-model.md`.
- Rooms: `apps/rooms/`.
