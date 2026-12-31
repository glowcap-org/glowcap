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
   new work is refused or paused. Refusing stops as soon as use is back
   under the soft limit.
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
refused for as long as the Host's memory patience, the Host can
[close one session](../limits.md).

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

1. New sessions are refused. This is step 3 above.
2. New calls wait, so they are served late.
3. After memory patience, the Host weighs memory held and output still queued.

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
holds against a peer that means harm. The performance check and the
container run in the limits guide measure that.

## What is built

Both guarantees hold for the parts below. [The limits guide](../limits.md)
is the page for someone using them.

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
  Host can close one session. A long patience keeps
  every session and serves calls late. A short one ends a session sooner.
- A new session is refused from the soft limit, and a sealed session
  keeps room of its own for one record, so a shortage ends neither.
- The limit covers the runtime's buffers as well as the Host. A store's
  record cache has its own fixed size outside it, on the store's thread.
- The limit can be a share of the machine or its container, turned into
  bytes once. A WebAssembly module's share is of its address space.
- A Host and a store each report where they stand against their limits.
- Sessions that wait for room take turns.
- The blocking in-process pipe makes its writer wait when its reader
  stops, as a socket does.
- A store's size can be set while it runs, in Zig, C and Rust. A size
  below what the store holds is refused. A store and a Host each report
  the least limit they take.
- A store over storage its embedder supplies takes the same size limit
  once the embedder reports the bytes used and allowed. The Rust browser
  store reports its origin's quota.
- A log kept in a content graph's pages slides in a full store. The
  commit deletes each page it leaves out, and the receipt and the
  history record that their full windows push out, so a call that
  writes a page for each one it drops leaves the store no larger.
  Example chapter 09 keeps such a window over plain records.
- The rules that are deterministic are proved for every input: what a
  release seat charges, the turns waiting sessions take, when a store's
  own collection is due, and what a windowed append leaves.
- The build's performance check holds what the limits cost: a call under
  a roomy limit against one with none, a held feed, and a store commit
  refused for room against one with room.

**Storage.**

- Every store has one size, whichever engine holds it, with a soft and a
  hard limit under it.
- A full store refuses adds and still reads, deletes, revokes and
  collects, because each of those has room the others cannot use.
- A store with a size collects on its own, from near its soft limit or
  after a write refused for room. A refusal for room has its own code in
  C and each binding.
- A content's reference list takes an append that keeps a declared
  number of entries and drops the oldest in the same commit.
- A store's records in memory are bounded. The record cache has a fixed
  size and drops its oldest records, which are read again on demand.

[How the built parts work](#how-the-built-parts-work) and
[their known limits](#known-limits) are at the end.

## What is left

glowcap is a library. An application gives it two numbers, one for memory
and one for each store, and glowcap does the rest. Each step is proved by
a Zig test, through C and each binding, and by a program in `examples/`.
An application's own behavior is never the proof. The steps are in
priority order and land on one pull request, except the Rooms settings
pages, which are a Rooms feature of their own.

1. **A page that can make its sender wait.** A browser gives a page no
   way to stop a WebSocket or a data channel, so a page that stops
   reading ends its connection at 1 MiB where every other netlayer makes
   the sender wait. Slowing that sender needs the relay and data channel
   netlayers to carry how much the page will take. The small container
   run says whether a page reaches that bound in practice, which decides
   whether this is built.
2. **Rooms uses it.** Each Rooms service limits its Host to a share of
   its container at start. Rooms keeps its lists inside the pages of one
   content graph and trims them itself, so they need no move. A Rooms
   test fills a session's store and then makes twice the changes the
   session keeps, each in the full store. What is left is a start
   setting for each service's ceiling, and settings pages that
   move the limits under it while the service runs, show where it
   stands, and show the reason a refusal carries.

3. **Watch the Rooms tab's limit.** The tab limits its Host to a share of
   its address space. No proof runs a tab to that limit.
4. **The browser store's size policy moves to Zig.** When the store reads
   its origin's quota again is decided in the Rust binding. It moves with
   the rest of the browser store's driver, which is
   [its own roadmap item](../roadmap.md#what-starts-next).
5. **The ending side closes without a reset.** The Host sends a session
   it ends an abort that names the reason, and then closes the connection.
   A connection closed with input still unread is reset. A glowcap partner
   whose write fails still reads what arrived first, and Linux keeps those
   bytes, so `zig build bench-memory-pressure` counts every ended session as
   told why. A partner on a system that drops received bytes at a reset still
   misses the abort. A stream transport's close ends its writes first and
   reads to the end of its partner's stream, within the time a close has,
   as its own change to the transports.

In this run a quiet session held about 8 KB, even after 240 calls that
wanted no answer. After 240 answered calls it held about 110 KB. The Host
can return an empty stream buffer on its own. It must keep answers until
the partner releases them or the session ends.

## How the built parts work

- A Host can be given its limit byte-fed or inside the runtime that owns
  sockets. The runtime's own buffers are in the count. A frame C has
  handed out is not.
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
  answer before it copies a frame and counts growth as it allocates.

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
  memory patience can cause the Host to close one session.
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
- A counting Host reserves two bits per session slot at open. One marks
  retries. A held read and a blocked sealed write share one flush. The
  other marks sessions with a retry, a wait or sampled output, so a
  successful retry can clear the wait without visiting idle sessions.
  Choosing a session to close still considers quiet sessions.
- At the final offer, the Host drains effects that can free memory ahead
  of dials, including a dial a pump hook refused. Each group keeps its
  original order.
- A byte-fed embedder gives the Host the time after each drain. The
  bindings do this on the timer they already run for retries, so they
  end a session up to two of that timer's intervals later.
- The Host counts each session's tables, queues and buffers. It leaves out
  shared rows, replies the application holds and an adopted Peer's own
  storage. [Session selection](../limits.md#which-session-closes)
  weighs stalled output and unfinished work. A hard refusal favors the
  largest holding, as does a release followed by continued refusal.
  If the Host observes room and pressure returns quickly, it spares pending
  work only when use has fallen by more than the difference in holdings.
- Work a handler allocates past the room a frame and its reply get fails
  at the hard limit and ends its own session, so an embedder sizes the
  room for its handlers.
- When the Host's own tables, the application or many small sessions hold
  the memory, even closing the largest session may free too little.
- A session's share is summed in the bytes it asked for, and the heap
  holds whole pools. A partner that leaves one small block in each of many
  pools holds those pools and looks small, so larger sessions are ended
  before it. Counting each session's blocks as they are allocated would
  rank it by the pools it pins.
- The heap's pool tags come from the heap's own address. A seed from the
  embedder's entropy would keep a tag secret from a partner that learns
  an address.
- The Host's standing reports the bytes counted and not the bytes the heap
  holds.
- The Zig runtime closes a held wire whose partner has ended its stream
  when the wait an ended stream has runs out.
- A partner that stops partway through a frame keeps the bytes it sent
  until its session ends. For a release they are in the room above the
  hard limit, which releases being gathered share. Partners that each
  send a large frame at once can fill the room to the hard limit with
  none of them able to finish, until a session ends.
- A session can have one frame read as started work after the Host began
  refusing: the one it was gathering when the Host last had room.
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
- A store its embedder drives directly, with no attachment, collects when
  the embedder asks.
- A refused add starts no cycle when nothing since the last one began
  could have left a record unreachable: no commit, and no reader or
  retention let go. The store cannot tell more than that, so a full store
  that is read or rewritten can start a whole cycle with each refused add.
- A store that holds more than its removal limit, as one can when it
  reopens during a collection, refuses revokes until it is back under.
  One opened over its hard limit keeps room to delete above what it held
  then, which can reach past its size, where the engine refuses.
- A collection step refused for room is tried again at half the size,
  and each try starts the cycle over. A commit, an engine resize or
  a report of more available storage lets the smallest step retry once.
  The collector spends that signal before dispatch so one that arrives
  while a step is in flight still counts.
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
- A store over storage its embedder supplies has no size limit until the
  embedder reports one. Its count credits nothing a write removes, so
  freed room shows at the embedder's next report. A browser's usage
  covers the whole origin and the browser updates it late.
- A WebAssembly Host's share is of its 4 GiB address space. A browser can
  give a tab less, and an application that knows passes its own number.

## Where the code is

- The limiter and its allocator: `src/foundation/pressure.zig` indexes
  `src/foundation/pressure/`. Their tests and laws are in
  `test/foundation/pressure/`.
- Where the Host sorts a frame before reading it: `src/driver/core/host/session/stream_feed.zig`.
- `src/driver/core/host/frame_room.zig` sizes the memory bands.
  `src/driver/core/host/memory.zig` owns the wait. The floor and session selection share `src/driver/core/host/holdings.zig`.
- Host settings and the session count: `src/driver/core/host/configuration.zig`.
- Session limits: `src/ocapn/session/limits.zig`.
- The record cache: `src/loam/core/residency.zig`.
- Store limits live in `src/loam/core/limits.zig`.
- Collection and its bounds: `docs/loam/collection.md` describes them.
- The store's capacity boundary: `docs/boundaries.md` and
  `docs/threat-model.md`.
- Rooms: `apps/rooms/`.
