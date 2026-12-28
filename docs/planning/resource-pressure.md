# Memory and storage under pressure

Status: active plan, waiting for maintainer review before work starts.
Delete this plan when its last step lands and its
[roadmap item](../roadmap.md#what-starts-next) closes.

## What this is for

When memory or storage fills today, glowcap refuses or cuts off whatever asked
next. That is often the wrong thing: a quiet peer is refused because a busy
one filled the room, or a long agent turn is stopped at a fixed size.

This plan gives every part of glowcap one rule for a full system. A full
system first gives back what it can afford to lose: cached data it can read
again, data already copied to the storage below, and work that has not
started. It ends live work only as a last resort, and only to give room to
someone who was promised that room.

An application sets how much room each party is promised and says which of
its data may shrink or be dropped. It writes no reclaim code of its own.

## Where things stand

- Each part of glowcap keeps its own limit and refuses at it. The record
  cache, a session's queues, calls, the stores and Rooms each decide alone.
- No part knows who a byte is held for, so none can tell a party past its
  fair use from one well under it.
- The record cache already drops clean records and reads them again. Nothing
  else gives room back.
- A store that fills stays full until an operator acts.

## The decision

Every byte in memory or storage is charged to a **payer** and marked **firm**
or **soft**, and one ledger per limit decides who gives room back. The rule
has five parts.

1. **Every byte has a payer.** A payer is a connected peer, the holder of a
   grant, the operator, or one of two built-in accounts. One built-in account
   pays for fixed running costs. The other pays for cache that nobody asked
   for.
2. **Every byte is firm or soft.** A soft byte can be given back on request
   without waiting on anyone. A clean cached record is soft, and so is a
   record with a confirmed copy in the storage below, a record its
   application allowed to shrink or drop, a queued message not yet applied,
   and a call not yet started. Every other byte is firm.
3. **Each payer has a share, and a share is a promise.** A payer under its
   share always gets its bytes. A payer may pass its share while there is
   spare room. Its firm bytes past the share must fit in room that nobody is
   promised.
4. **Soft bytes go first, from the payer furthest past its share.** Cache is
   dropped, records move to the storage below, and queued work waits.
5. **Live work ends only to keep a promise.** A session or a call is ended
   only when a payer under its share needs room and data has given all it
   can. Relief toward a comfort mark never ends anything.

Two more rules keep the promise true over time. A payer under its share that
finds no room leaves a standing request, and while one stands no payer may
grow past its own share, so freed room reaches the payer that asked. A share
is never lowered below what its payer holds firm, and a new share is refused
when the room for it is already spent.

The same rule serves each layer. Memory treats disk as the storage below it,
and disk may treat a slower store the same way. With nothing below, a soft
record is one its application allowed to drop.

Other ways this could go, and why not:

- **Fixed limits with oldest-first eviction.** This needs no payers. It
  cannot protect a quiet party from a busy one, which is the failure this
  plan exists to remove.
- **Priorities in place of shares.** A priority orders who loses first and
  promises nobody anything. A share is a number an operator can add up.
- **Callbacks that ask the application to free memory.** Every application
  would write and test its own reclaim code. Here the application states
  what may go, and glowcap does the work.

Stores made before this work are refused by name when opened. The storage
format keeps a table of converters from older versions, and this work adds
none.

## Steps

Each step is one pull request with its own test. The steps in stage 1 are
ready to build. The later stages are listed by what each makes true. Their
exact changes are written against the stage 1 code once it lands, because
they depend on its types.

### Stage 1: the ledger

1. **The ledger.** Add the payer rows, the firm and soft charges, the
   admission answers and the standing request, with a decision record for
   the rule. The test walks every state reachable at small sizes and holds
   two laws: firm bytes always fit, and while a request stands nobody else
   grows past its share.
2. **The relief round.** Add the pure function that reads the ledger and
   says which payer gives back how much data and, for a standing request
   only, how much live work. The tests hold the laws in
   [the ledger's laws](#the-ledgers-laws) and fail when any of five named
   defects is planted.

### Stage 2: memory

3. The record cache charges the ledger, offers its clean records, and counts
   records it had to read again.
4. A session charges its queued and in-flight bytes to its own payer. A
   session past its share is held before it reads more.
5. Calls charge the ledger. A call not yet started may wait or be dropped,
   and a started call finishes.
6. One loop per Host runs the relief round and carries each answer to the
   cache, the sessions and the calls.
7. A program that attaches several Hosts to one memory figure shares one
   ledger among them.

### Stage 3: grants

8. A grant gets its own payer with a share and a ceiling set by whoever
   issued it. A ceiling reached by one grant never takes a sibling's share.

### Stage 4: storage

9. A stored record names its payers, and the store rations disk by the same
   ledger.
10. A record that fits the storage below moves there under pressure and is
    read back on demand.
11. A store sets aside enough room that a revoke can always be written.
12. Collection returns room to the ledger as it frees it.

### Stage 5: Rooms

13. Room history, a session's inbox and a bot's turn each state what may
    shrink or drop, and give room back oldest first in place of stopping.
14. The operator page shows each payer's share, its use and what was given
    back.

### Later

Settings an application uses to name shares, a report of pressure over time,
and a store below disk each get their steps once stage 4 lands.

## The ledger's laws

Steps 1 and 2 prove these for every state at small sizes.

| Law | What it says |
| --- | --- |
| Firm bytes fit | The sum over payers of the larger of share and firm bytes never passes the limit |
| A share is usable | A payer under its share gets its bytes once the round's answers are carried out |
| Room is kept for the asker | While a request stands, no other payer is admitted past its share |
| The asker is untouched | A payer under its share is never cut or ended |
| Data first | Live work ends only when no payer past its share has data left to give |
| Relief ends nothing | With no standing request, a round ends no live work |
| A share is kept | A payer never gives back more than it holds past its share |
| No repeat | A second round before the first is carried out asks for nothing more |
| A wait ends | A payer told to wait is admitted once relief completes, or told its request never fits |

## Parallel work

Stage 1 is one lane, because every later step imports it. After it lands the
plan splits into three lanes.

- **Memory lane.** Steps 3 to 7. It owns the record cache, the session
  layer, the call budget and the Host loop.
- **Storage lane.** Steps 9 to 12. It owns the store format, the storage
  engines and collection. Step 10 waits for step 3.
- **Grants and Rooms lane.** Step 8, then steps 13 and 14. It owns the
  access layer and the Rooms app. Step 13 waits for steps 4 and 9.

The ledger file belongs to whichever lane has a step that changes it, one at
a time, and that step lands before another lane touches it. Each lane edits
this plan only to delete its finished steps. The lane that lands the last
step of a stage updates the shipped inventory and the known limitations.

## Questions for you

1. **Shared records.** When two payers both hold a record in memory, each is
   charged for it in full. That is simple and can never undercount, and it
   counts the record twice. Is that acceptable, or should the charge be
   split?
2. **The revoke reserve.** Step 11 sets aside about 145 KiB of storage for
   each owner of access records, so a revoke can be written to a full store.
   Is that cost acceptable on a small device?
3. **The store below disk.** Is a slower third layer worth building at all
   before someone needs it?

## Where the code is

- The ledger and the relief round: a new `src/foundation/ration.zig`, with
  `ShareLedger`, `PayerId`, `admit`, `release`, `firmUp`, `soften`,
  `transfer`, `setShare`, `setFigures` and `round`.
- The law book: a new `test/foundation/ration_laws/`, registered in
  `ci/bend_books.py`.
- The record cache: `src/loam/core/residency.zig`.
- Session limits: `src/ocapn/session/limits.zig`.
- Host settings: `src/driver/core/host/configuration.zig`.
- Storage engines and their worker: `src/loam/core/backend.zig` and
  `src/loam/hosting/worker.zig`.
- Storage format versions and their converters: a new
  `src/loam/core/format.zig`.
- Rooms: `apps/rooms/`.
