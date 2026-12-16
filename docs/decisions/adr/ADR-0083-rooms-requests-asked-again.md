---
id: ADR-0083
status: proposed
date: 2026-12-16
tags: ["rooms", "session", "membership", "receipts"]
decision: "A room answers a post or a join that is sent again with what the first one made, so a lost answer ends by asking again."
supersedes: []
superseded_by: []
amends: []
amended_by: []
---

# ADR-0083 Rooms requests asked again

## Context

A session learns the outcome of a post or a join from the room's answer. A
lost link, a stalled room, or a reload can take that answer away after the
room acted. The session then holds a change whose outcome it does not know.

If a repeat runs again, that state is permanent. A second post makes a second
line. A second join through a one-use invitation is refused, because the first
join spent it. The session must never repeat, so every surface that shows a
change needs a third answer beside "went through" and "did not". A person is
asked to decide what the room already knows.

## Decision

The room is the authority on whether a change happened, so the room answers a
repeat. Neither rule changes a wire shape or a stored record.

- **A post is known by its name.** A managed post already carries its
  operation name. The room keeps that name with the line it made, under the
  line's author. A post from that author under that name makes no second
  line. The room answers with the first line's number and capability, and it
  tells the sender alone about the line again, as the line reads now.
- **An invitation admits a seat once.** A seat remembers the invitation that
  admitted it. Its connection joining again through that invitation passes
  the spent gate and takes no second admission.
- **A leave is by reference.** A session that must leave a seat it never saw
  joins again and leaves the seat it is given. An entrance has no leave of
  its own.
- **Unknown is a step while the room can still tell.** A session that lost an
  answer sends the same request again and reports the room's answer. It does
  so only where the room would know the name: the same author, and a room
  that has not forgotten. Anywhere else the outcome stays unknown and the
  person decides, because asking again there could make a second line.
- **The words stay with their change.** A line that was not sent keeps its
  words and offers to send them again under the same name.

### Who is answered

The answer to a repeated post carries the line's capability, which edits and
takes back the line. The room therefore answers only the line's own author,
on that seat's own connection. An author is what the room already counts as
one writer: a proved peer under one nickname keeps its author when it
reconnects, and a connection that proved nothing gets a new author with each
seat.

### What the room forgets

A name lasts as long as the room holds its line. Three things end it, and a
post under the name is then a new line:

- The line was taken back or erased.
- The line left the room's window of recent lines.
- The room server restarted.

A name belongs to the first line it named. A line has one name.

A session must be able to tell these cases apart before it asks again. A
server restart is the common cause of a lost answer, and it is also when the
room forgets.

## Alternatives and consequences

- **Report the unknown outcome and let the person choose.** Each surface that
  holds a change then decides a verdict, matches the room's later copy to the
  person's words, and guards a second send. The cases grow with the surfaces.
- **Deduplicate in the session alone.** The session cannot see a change the
  room made after the link dropped, which is the case that matters.
- **A token on each join.** The room already seats one connection once per
  room and lets a seated connection pass a gate that closed behind it. The
  one-use invitation was the only gate that turned a repeat away, so a token
  would be a second name for the connection.
- **Keep names in stored history.** A stored row carries display data and no
  author, so a name kept there could not say whose line it is.

Edits, take-backs, and standing changes set a value, so a repeat of one is
harmless and needs no name. A repeat is answered before the room charges the
post against the sender's message allowance.

## Evidence

- `apps/rooms/rust/application/src/server/rooms/tests/named_posts.rs` holds
  the table of who is answered, and a test for each way a name ends or stays.
- `a_spent_invitation_answers_only_the_seat_it_admitted` in
  `apps/rooms/rust/application/src/server/rooms/tests/invitations.rs` holds
  the table of who passes a spent invitation.
- `apps/rooms/rust/services/src/server/tests/rooms/named_posts.rs` sends the
  same post twice to a running server over CapTP.
