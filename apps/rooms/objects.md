---
type: static
description: The objects that travel on the Rooms wire, what each answers, and what holding each grants.
sources:
  - resource: /apps/rooms/lib/protocol.ts
  - resource: /apps/rooms/rust/application/src/server/
  - resource: /tools/gen/rooms_protocol.zig
---

# The Rooms objects

The directory owns discovery and introductions. `open(name)` and
`enter(name)` answer a room entrance reference. `list()` reports populated
rooms and `watch(inbox)` pushes directory changes. `register(...)` records a
member's dialable identity. `introduce(nick)` answers the inbox that member
minted for this caller.

An entrance grants a nickname when `subscribe(nick, inbox, join)` succeeds.
`join` is a token the client chooses, unique to that join on its connection.
The entrance answers four things: the membership seat, which kind of seat it is
(`participant` or `observer`), the subject facet, and the files facet. Every
later membership verb (`post`, `leave`, `away`, `typing`) goes to the seat, so a
post needs no sender field: the seat is the membership. Leaving or
disconnecting releases the nickname.

A seat ends through its `leave` or when its connection closes. Releasing the
seat reference ends nothing, so a join whose answer was lost leaves the caller
seated with no reference to leave by. The entrance's own `leave(join)` ends
the seat the calling connection holds in the entrance's room when the join
that took that seat carried `join`. Otherwise it refuses with
`not-room-member`. A later join on the same connection replaces the seat and
its token, so a stale leave never ends a seat another join took. It is
cleanup, so the connection's request limit never refuses it.

A session sends the entrance's `leave(join)` for a removed room whose join it
never saw answered, under that join's own token. Two rows that reach one room
on one connection therefore never end each other's seat. A leave belongs to the
seat it ends, so the session withdraws it when any row, under any row id, names
the same place again: a room in the same directory, the same directory, or the
same person in it. The room replaces a connection's seat when that connection
joins again, and the directory replaces its name when it registers again.

A leave refused with `not-room-member` is done, because the seat already
ended, and so is one whose connection closed. A failed leave is reported under an id of its own and
retried with a growing gap. A refusal that a retry cannot change, such as an
unknown verb, an ended invitation, or a room that is gone, is final: the
session stops sending that leave and reports it as final until the person
dismisses it. Only a final leave can be dismissed. Every leave the session
holds keeps the worker that sends it, so the leaves and the rows' memberships
together stay within the session's retained membership bound.

`typing(on)` is a level the room relays to the other members and never
records. The room holds it for `TYPING_CLEAR_MS` and a reader shows it that
long, so a member still typing says so again every `TYPING_RENEW_MS`, and a
reader drops an indicator nobody renewed. `room/membership.rs` in the
application crate owns the three typing durations and their order. A posted
line ends its author's typing. The room ends its hold with no notice, and a
client that shows typing clears the author's indicator when the line arrives,
so a line needs no `typing(false)`, and a client whose member is still typing
when their own line lands says so again. A client clears the indicator of a
member who leaves or goes offline the same way.

A session asks the directory about its registered name (`signalCheck`) when
a signaling route starts, after a retry or a failure, before it answers an
offer, and at a workspace change once the last answer has grown old. The
directory withdraws a name without telling its holder.

A managed session forwards what one session source is asked in the order it
was asked: the session host starts an operation only once every earlier one
on the same source has left (`schedule` in `src/loam/hosting/drive.zig`). A
conversation's typing and lines go through one source to one target, so a
typing start made before a line arrives before it and the line ends it, and
the page sends no stop after a line. The order holds on one connection. A
direct conversation that changes routes between a start and its line can
show the author typing until the reader's wait ends.

A line costs the sender one `post` and its answer, and each member one
`notify`, the sender's own included. A typing level from a managed session
costs one call and its answer, and each other member one `notify`. The answer
is there because a session forwards every operation as a call. Arriving in a
room is told as separate notices: what the room carries, its policy, its
listing, the join, the roster, who is offline, one notice per member who is
away, and the subject.

The subject facet carries `setSubject(description, link?)`.

A subject is a description every client can show. It may also carry the
sturdyref of an object the room is about, such as a shared board or a game.
The Rooms server parses the link before it accepts it and shares it with
everyone who reads the room, but it never calls the object. Whoever set the
link hosts the object and decides what the shared reference may do. A description
never starts with `ocapn://`, so typed text such as
`/subject ocapn://… the board` or an IRC `TOPIC` always tells the link from
the words describing it.

The files facet is the same idea for files: `attach` and `postFiles` go to it,
a room hands it out when it can hold bytes and answers null when it cannot,
which is how a room bridged to IRC says so. The page draws the attach control
from whether the membership holds that facet.

`post` answers a reference to the line it made, and holding that reference
is the authority to `edit(text)` or `withdraw()` that one line. `postFiles`
answers the same kind of reference, which also takes `refile`. Line references restart with a room generation and never enter
durable history, so a new room cannot govern a row restored from an earlier
one. A line's id is kept and numbers on after a restore, for display and provenance, never authority.

Direct inboxes follow the same rule. `dm(text)` carries no claimed sender
because each inbox was minted for one introduced peer, and a conversation is
keyed by that introduction rather than by the nickname. `dm` answers a line
handle minted by the receiver, and the handle lives on the direct connection,
so a line whose connection has gone cannot be changed. Either side can send
messages, typing, room invitations, or archive shares across the connection,
whichever side opened it.

A member-owned archive is one more ordinary object, defined in
`lib/archive/protocol.ts`. `put(record)` inserts or replaces one line or
standing, keyed by its recorder source, conversation generation, and record id.
`read(filter, afterRevision, limit)` returns a bounded page.
`narrow(filter, access)` returns a facet whose scope can only shrink and whose
write authority can only be removed. The browser store, the archive service, and the session
service all implement it.

The site's [protocol page](https://glowcap.org/rooms/protocol/)
walks through each object with its lifetime. `lib/protocol.ts` is the
specification a person reads. `tools/gen/rooms_protocol.zig` declares the
wire grammar once and `zig build gen-rooms-protocol` writes the application
and client projections, so a new notification kind is one edit.
