# Memory and storage under pressure

Status: active plan.
Delete this plan when its last step lands and its
[roadmap item](../roadmap.md#what-starts-next) closes.

## What this is for

A program built on glowcap should not crash because it used more memory than
its machine has, and it should not stop working because its store filled up.

This plan gives glowcap two guarantees.

- **Memory.** A Host is given one number. glowcap never uses more than that
  number and never crashes because of it.
- **Storage.** A store is given one size. It is hard to fill by accident. When
  it is full, the writer responsible is told how to free room, and reading,
  deleting, revoking and collecting all keep working.

## The decision

Every limit has two marks, a soft limit and a hard limit, and the same rule
applies to memory and to storage.

1. **Below the soft limit** nothing is refused.
2. **At the soft limit** glowcap gives room back, cheapest loss first:
   garbage, then cached copies. A log that declared a window never grows
   past it, because the write that adds the newest entry drops the oldest.
   Work that has not started waits. Work that has started is given up only
   when it cannot grow or new work cannot start, and nothing else can free
   room.
3. **Between the soft and hard limits**, when giving room back is not enough,
   new work is refused or paused. Refusing stops once use falls to a resume
   point below the soft limit, so the system does not switch on and off at
   the line. It also stops below the soft limit when what is left to give
   back would not reach the resume point, because waiting for that point
   would never end.
4. **The hard limit is never passed.** The gap below it covers the request
   that crossed the soft limit and work already in flight when refusing
   starts. That gap is the largest single request new work can make, so
   below the soft limit new work always fits.
5. **Room above the hard limit is kept for the work that frees room**, in two
   parts. Deletes and revokes may leave a record behind, so they have the
   first part. Collection has the last part to itself and is counted
   nowhere else, so no number of deletes can leave it without room and it
   never slows a writer.

For memory, the work that is paused is reading new calls, from every session
that keeps more than its floor. A session is an ordered stream, so a peer that is not read from is
slowed by its own transport with no change to the protocol. A session can
be given a floor, so a quiet peer still has room. When new work stays
refused for as long as the Host's memory patience, the session that holds the
most is ended, and only that session.

Every limit is a setting, so a test can make it small and reach it in
seconds.

Other ways this could go, and why not:

- **A fixed share for each session.** Every session is given its worst
  case and the limit is their sum, so nothing is decided while running.
  A session's limits allow tens of megabytes and a quiet one holds a few
  kilobytes, so a fixed share fits a few sessions where a shared limit
  fits thousands.
- **A single hard limit.** This is what each part does today. The next
  request is refused whoever made it, and nothing is given back first.
- **A ledger that lends spare room between parties by promised shares.** It
  lets an idle party's room be used by a busy one. It is a large mechanism,
  and fixed floors give the same protection to a quiet peer. It can be added
  over the limiter if fixed floors prove wasteful.
- **Flow-control messages between peers.** OCapN has none, and adding one
  would break interoperation. Not reading from a session slows the sender
  without it.

## The trade an application chooses

Under pressure something has to give. glowcap gives in a fixed order, and
an application moves the points with a few numbers.

1. New sessions are refused. This is step 4 below.
2. New calls wait, so they are served late.
3. After memory patience, the session that holds the most is ended.

The Host never passes its limit and never crashes from it, whatever the
numbers are.

| Setting | Larger | Smaller |
| --- | --- | --- |
| Memory limit | More sessions and more work at once | Pressure starts sooner |
| Memory patience | Calls wait longer and every session is kept | A session is ended sooner and the others are served sooner |
| Session floor | A quiet session is still served under pressure | More of the limit is shared by whoever uses it |
| Store size | More is kept | Collection and refusals start sooner |

An application that would rather be late than lose a session sets a long
memory patience. One that would rather shed load sets a short one.

A sender is paced by its transport. A Host that stops reading a session
fills that session's stream, the sender's own queue fills behind it, and
the sender's application is told its queue is full.

A single call is never refused to make room. A sender does not wait for
one call's answer before it sends the next, so refusing the first and
serving the second runs them out of the order they were sent in, and a
retry makes it worse. Refusing also means reading the call and writing an
answer, which spends memory when it is short and does not slow a peer
that means harm. What is refused is a whole session, new or open, because
nothing can run out of order after it.

Each part of this belongs to one layer.

| Layer | What it owns |
| --- | --- |
| The Host | Knowing memory is short, and choosing to stop reading a session |
| The netlayer | Carrying that stop back to the sender, by not taking more bytes than it can pass on |
| OCapN | The messages that free memory: a release, an abort, the end of a session |
| A store | Knowing the disk is short, refusing adds, and freeing room by deletes and collection |

OCapN needs no message for any of it. A session is one ordered stream, so
a release behind a held call waits with it, and memory patience is what
ends that wait.

The limit is worth having only if it costs little when there is room and
holds against a peer that means harm. Steps 1, 7 and 8 measure that.

## What is built

Both guarantees hold for the parts below, with two gaps that decide the
order of [what is left](#what-is-left). The memory guarantee is weakest
on sealed sessions, which are the ordinary path. And the limit counts the
Host alone, while on a machine with many connections the runtime's
buffers outside it are the larger share.

**Memory.**

- A Host takes one memory limit, in Zig, in C and in each binding. It
  counts every byte the Host asks its allocator for and never passes the
  limit.
- From the soft limit the Host holds calls that start new work, and still
  reads releases, aborts and answers. A held call waits and is served
  later. No call is dropped with an error.
- A quiet session can be given a floor, so its calls are still read while
  another session fills the Host.
- When calls stay held for as long as the Host's memory patience, the
  Host ends the one session that holds the most. A long patience keeps
  every session and serves calls late. A short one ends a session sooner.

**Storage.**

- Every store has one size, whichever engine holds it, with a soft and a
  hard limit under it.
- A full store refuses adds and still reads, deletes, revokes and
  collects, because each of those has room the others cannot use.
- A hosted store that was told to collect starts a collection when a
  write is refused for room.
- A store's records in memory are bounded. The record cache has a fixed
  size and drops its oldest records, which are read again on demand.

[How the built parts work](#how-the-built-parts-work) and
[their known limits](#known-limits) are at the end.

## What is left

glowcap is a library. An application gives it two numbers, one for memory
and one for each store, and glowcap does the rest. Whatever an application
would otherwise write itself to stay within those numbers is a step here.
Each step is proved by a Zig test, through C and each binding, and by a
program in `examples/`. An application's own behavior is never the proof.

The steps are in priority order, in four groups. Step 1 lands with what
is built, and each later step is its own pull request.

### First: trust what is built

1. **The whole protocol under every limit, with an untrusted peer.** A
   test runs calls, promises and handoffs under every limit from too
   small to roomy, sealed and unsealed, as the session-opening test does
   now. A second peer sends whatever it likes. The test asserts that the
   limit is never passed, that no session ends except by memory
   patience, that a session's calls run in the order sent, and that a
   quiet peer under its floor is still served. Defects in this code have
   been found by reading it. This test finds them by running it, so
   nothing else is built until it passes.

### Second: make the memory guarantee true where it is used

2. **Sealed sessions under pressure.** A sealed record cannot be sorted
   until it is opened, and once opened it cannot be handed back. So a
   held sealed session keeps its opened record, and the rest of the read
   that carried it, in the room above the hard limit that releases need.
   A few flooding sealed sessions fill that room, and the next one is
   ended. Taking a sealed session's output also ends it when the limit
   refuses. The step gives a sealed session room of its own to hold one
   record, counted when the session opens, and makes the take allocate
   before the frame leaves its queue.
3. **One limit covers all the memory glowcap takes.** The Host's count
   leaves out the runtime's buffers and each store's record cache. The
   runtime keeps buffers for every connection that are larger than what
   a quiet session holds, so on a machine with many connections the
   limit covers the smaller share. The step puts them under the same
   limit. A session's own limits can each be larger than the Host's
   whole limit today. Under a Host limit they are held to what it
   allows.
4. **New sessions are new work.** Opening a session is not held at the
   soft limit today, and is refused only when it would pass the hard
   limit. So a rush of new sessions uses the room kept for work already
   started. The step refuses a new session from the soft limit, before
   any call of an open session is made to wait.
5. **Every netlayer carries the stop.** A Host that stops reading slows
   its sender only if nothing between them takes bytes without bound. The
   step checks each netlayer and the relay for a buffer that grows while
   its reader is stopped, bounds any it finds, and proves each with a
   test that stops a reader and watches the sender stall.
6. **Waiting sessions take turns.** Sessions that wait for room are woken
   in the same order each time, so under lasting pressure the first ones
   take the room. The step starts each wake where the last one stopped.

### Third: show what it is worth

7. **What the limit costs.** A bench runs the same calls on a Host with
   no limit, with a roomy limit, and held at its soft limit, and the same
   writes on a store with room and at its soft limit. A roomy limit has
   to cost nothing a bench can see. The build's performance check holds
   the result.
8. **How many sessions, at what cost.** The session-scaling bench runs
   under several limits, and a container with 64 MB of memory and a
   512 MB disk runs an example while one peer floods it and a quiet peer
   makes a small call each second. A second run fills the disk. The
   results give, for each limit, how many sessions fit, how late a held
   call is served at each memory patience, and how many sessions are
   refused or ended. The same table says how much memory 500,000
   sessions need. It is recorded beside the tests.

### Fourth: make it easy to use

9. **A store collects on its own.** A store collects today only when its
   embedder asks, or, once its embedder has told it to collect, after a
   write is refused. The step makes a store with a size collect from its
   soft limit, so room comes back before any write is refused and the
   application asks for nothing.
10. **A refused write says why and what frees room.** The store returns
    one error for a write refused for room, for limits given out of order
    and for a removal that does not fit. The C interface reports it with
    the code it uses for failed storage, so a caller cannot tell a full
    store from a broken one. The step gives a refusal for room its own
    code in C and each binding, and makes it say whether to wait for a
    collection or to delete.
11. **The limit can be a share of the machine.** glowcap reads how much
    memory the machine or its container allows and turns a share into
    bytes once, when the Host starts. The runtime and each binding offer
    it. The limits inside a Host stay byte counts, because the room
    between them is what one call needs and does not grow with the
    machine.
12. **glowcap reports where it stands.** An application can read the
    bytes counted and the limit today, and nothing else. The step adds
    whether the Host is refusing new work, how many sessions have calls
    held, and how many sessions it has refused or ended for memory. For a
    store it adds the bytes used, the limits, whether adds are refused
    and whether a collection is running. These are values to read, and
    glowcap logs nothing.
13. **An example and a guide.** A program in `examples/` sets one memory
    number and one store size and does nothing else about pressure. A
    guide page explains the settings above and what each refusal means.
14. **A record that keeps a window.** A log that grows without end is the
    ordinary way a store fills, and collection cannot help because every
    entry is still referred to. A content's reference list takes an
    append that keeps a declared number of entries and drops the oldest
    in the same commit, in Zig, C and Rust. What is left is an example,
    the rule as a law, and a window over a content graph's pages.
    A record outside a window is never dropped. That is how an
    application says which records matter more, and glowcap deletes
    nothing an application still refers to on its own decision.
15. **Rooms uses it.** Rooms sets the two numbers, moves its history,
    inboxes and direct-message lines onto windowed records, and shows the
    reason a refusal carries. It adds no pressure handling of its own.
    Anything it still has to write is a gap in an earlier step.

A session holds nothing the Host could give back on its own. A quiet
session holds about 8 KB. After 240 calls that want no answer it holds the
same 8 KB. After 240 answered calls it holds about 110 KB, all of it
answers its partner has not released. So for memory, giving room back at
the soft limit is reading releases and ending the largest session, and
both are built.

## How the built parts work

- A Host can be given its limit byte-fed or inside the runtime that owns
  sockets. The runtime's own buffers are outside the count, and so is a
  frame once C has handed it out.
- From the soft limit the Host sorts each frame by what it does before it
  copies anything. A frame that starts work is held and costs one decode on
  the stack each time it is fed. A held frame the Host keeps bytes of, in
  its tail or as an opened record, is not read again while the Host
  refuses new work, unless its session is under its floor. Until then,
  bytes fed behind it are refused before they are copied. An answer to a call the Host made is
  started work, so it is read up to the hard limit. Work that would pass
  the hard limit fails.
- A session can be given a floor, zero unless set. A session that keeps no
  more than its floor for its partner still has its new calls read while
  the Host refuses new work, when the call and a reply as large as a frame
  fit under the hard limit. Input it has waiting does not count.
- Input the Host holds itself is offered again when the limit stops
  refusing, and every quarter second while it refuses. A held call that
  may be read under the hard limit is read at the first offer it fits, so
  under pressure it is served later, unless its session is ended first.
- Bytes behind a frame have their room kept before the frame is read. A
  Host that cannot keep them reads nothing, and its caller feeds the chunk
  again.
- A frame that arrives in pieces is gathered up to the hard limit and sorted
  once it is whole, because only a whole frame says whether it is an answer.
  A frame a session is gathering alone is started work when whole if the
  Host refused nothing at a time the session fed or resumed it, even when
  the bytes fed are what made it refuse. The Host frees the gathered bytes
  before it serves the frame, and reads it only when its copy and a reply
  as large as a frame fit under the hard limit. Until then the frame waits
  with nothing recorded, so a call gathered this way is served or held at
  any allowed size and does not end its session by starting.
- A partner's releases and its abort are served in room above the hard
  limit, because they are how the protocol gives memory back. A release
  that arrives in pieces is gathered in that room, told from other frames by its first bytes. A session's frames keep their
  order, so a release behind a held call waits with it.
- The count leaves out what an allocator rounds a request up by, memory an
  operation takes from its caller's allocator, and adopted peers. The
  measure that picks a session to end does include an adopted peer.
- Every store has the same limit for its size, whichever engine holds it.
  A commit is one of four kinds: it adds record bytes, it is a removal its
  writer declared (a revoke, or managed access's delete, maintenance step or receiptless call that only drops references, and a managed call that only cuts content and leaves no more record bytes), it leaves the store no more records and no more record bytes than
  it held and takes no new name, or it is a collection step. Each kind has room the kind before
  it cannot use, so a store that adds have filled still revokes, deletes
  and collects.
- Each engine measures its own use, and LMDB and SQLite keep a few pages
  outside every limit so a delete at the limit can run.
- New work waits while the limiter refuses, whatever its size, and is then
  counted as growth. A store's adds ask that way. The Host reads the same
  latch before it copies a frame and counts growth as it allocates.

## Known limits

**Memory.**

- An encrypted session's record cannot be told from its bytes until it is
  whole and opened. From the soft limit its bytes are staged and opened
  in the room above the hard limit, so each such session can keep one
  record of that room and the rest of the read that carried it. One
  opened record is held for each session, and no later read is taken.
  Enough held sessions leave no room there to serve a release.
- A release is still refused while its session's outbound queue is full.
- A session whose next frame stays refused for as long as the Host's
  memory patience makes the Host end the session that holds the most.
  Memory patience is a setting in milliseconds, five seconds unless
  changed, and it
  is measured on the embedder's clock, so offering a refused frame again
  sooner changes nothing. Input refused while a wait is measured joins
  the next one, so it may wait up to twice as long. The Host offers the
  input it holds once more before it ends a session, and ends none if no
  input that waited that long is still refused. No other session is ended until the ended one is
  released, nor while a session that ended another way holds the most
  and is not yet released.
- The wait is the trade an embedder chooses. A long one keeps every
  session and serves calls late. A short one ends a session sooner, so
  the others are served sooner.
- A byte-fed embedder gives the Host the time after each drain. The
  bindings do this on the timer they already run for retries, so they
  end a session up to two of that timer's intervals later.
- The session that holds the most is found by summing each session's
  tables and queues. Rows the Host keeps for several sessions, such as a
  promise two sessions follow, count for none of them, and neither does
  a reply to the Host's own call that the application still holds.
- Work a handler allocates past the room a frame and its reply get fails
  at the hard limit and ends its own session, so an embedder sizes the
  room for its handlers.
- Nothing checks that the session ended holds enough to matter. When the
  Host's own tables, the application or many small sessions hold the
  memory, the largest session is still the one ended.
- The Zig runtime closes a held wire whose partner has ended its stream
  when the wait an ended stream has runs out.
- A partner that stops partway through a frame keeps the bytes it sent
  until its session ends. For a release they are in the room above the
  hard limit, which releases being gathered share. Partners that each
  send a large frame at once can fill the room to the hard limit with
  none of them able to finish, until a session ends.
- A session can have one frame read as started work after the Host began
  refusing: the one it was gathering when the Host last had room.
- Sessions that wait for room are all woken when the limit stops
  refusing, each one visited, in the same order each time. Under lasting pressure the
  sessions first in that order take the room.

**Storage.**

- An LMDB reader that holds an old snapshot keeps freed pages from reuse,
  so a full store can refuse deletes until that reader ends.
- Right after a commit that frees much of an LMDB store, one large add can
  be refused for room that any smaller commit makes usable.
- A large value needs adjacent free pages in LMDB, and SQLite's
  write-ahead log grows outside the count.
- An LMDB commit needs a few whole free pages. On a map of few pages,
  such as 1 MiB where a page is 16 KiB, the room above the hard limit is
  smaller than that, so declared removals stop at the hard limit.
- A collection writes a mark for each record it keeps. It uses the room
  free below the soft limit and then its own sixteenth, so only a store
  past its soft limit that holds very many small records can lack the
  room to collect. Its marks alone never make the store refuse an add.
  Such a store starts a cycle over after each commit and stops at the same
  place, one record to a commit, until a delete makes the room. A halved
  step stays halved until its cycle ends. Only a refused smallest step is
  tried whole again, after a commit that left fewer record bytes.
- A batch that leaves no more records and no more record bytes can still
  take engine pages, up to the removal limit. A store whose rewrites fill
  that room refuses revokes until a delete frees pages.
- A declared removal covers everything its batch writes, so a managed
  call that deletes a resource can carry its other writes into the room
  kept for removals, as far as the halfway point every declared removal
  stops at.
- A hosted store that was told to collect starts a cycle when a write to
  it is refused for room, whichever attachment made the write. A store its embedder drives directly collects when the embedder
  asks.
- A refused add starts no cycle when nothing since the last one began
  could have left a record unreachable: no commit, and no reader or
  retention let go. The store cannot tell more than that, so a full store
  that is read or rewritten can start a whole cycle with each refused add.
- A store that holds more than its removal limit, as one can when it
  reopens during a collection, refuses revokes until it is back under.
  One opened over its hard limit keeps room to delete above what it held
  then, which can reach past its size, where the engine refuses.
- A collection step refused for room is tried again at half the size,
  and each try starts the cycle over. The smallest step is tried again
  only after a commit to the store, from any attachment. A store that
  only grew does not try again until then, because the hosted policy does
  not see the engine's limits.
- A Rooms member session that left a registration, an open direct
  conversation or a room seat writes its saved pages again at its next
  start. Those are new records, so the session does not open on a store
  that refuses adds.
- A lease, read or retention that ends while a collection cycle runs
  counts as a record that could be unreachable, so adds refused while
  cycles run can start one cycle after another.
- A refused add is evaluated and written to its transaction before the
  size rule refuses it, on each retry.
- Name rows are never reclaimed, and they are not record bytes. A commit
  that takes a new name is an add, however small its records.
- A store driven through the C work interface over an embedder's own
  key-value storage has no engine and no size limit.

## Where the code is

- The limiter and its allocator: `src/foundation/pressure.zig` indexes
  `src/foundation/pressure/`. Their tests and laws are in
  `test/foundation/pressure/`.
- Where the Host sorts a frame before reading it: `src/driver/core/host/session/stream_feed.zig`.
- The limits, the floor and the wait: `src/driver/core/host/memory.zig`.
- Host settings and the session count: `src/driver/core/host/configuration.zig`.
- Session limits: `src/ocapn/session/limits.zig`.
- The record cache: `src/loam/core/residency.zig`.
- Store limits: `Limits` in `src/loam/core/store.zig`.
- Collection and its bounds: `docs/loam/collection.md` describes them.
- The store's capacity boundary: `docs/boundaries.md` and
  `docs/threat-model.md`.
- Rooms: `apps/rooms/`.
