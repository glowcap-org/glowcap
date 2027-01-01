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
  tells the sender alone about the line again, as the line reads now. A
  repeat carries the words its post carried. Other words under a held name
  are refused, because answering them with the first line would drop them.
- **An invitation admits a seat once.** A seat remembers the invitation that
  admitted it. Its connection joining again through that invitation passes
  the spent gate and takes no second admission.
- **A leave is by reference.** An entrance has no leave of its own. A
  session leaves a seat it holds, and it learns a seat it never saw by
  joining again. A room removed before the session learned its seat is left
  by no request, and that seat ends when the session's connection closes.
- **The session asks a join again.** A join or a registration sets a seat
  and makes nothing new, so the session asks again on its own once a delay
  passes, within a finite window. Past the window, and for opening a direct
  conversation, which a repeat could open twice, it waits for the person's
  retry. A refusal the room answered with is not a lost answer. The same join
  would get the same refusal, so that also waits for the person's retry.
- **The person sends again.** A message whose answer was lost keeps its
  words and offers to send them again under the same name. Nothing is sent
  again on its own, because the room can forget a name and only the person
  can weigh a second line against a missing one.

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

### Bridged rooms

A room bridged to IRC keeps no lines, so it keeps each poster's latest names
apart from them, as many as one session waits on at once. A name the channel
heard makes room before one it may not have. A repeat is matched by the
poster's nickname and the post's random name. Someone who takes over the
nickname would have to know that random name, and the answer gives no power
to edit the line. IRC acknowledges no message, so three answers replace two:

- IRC never got the post. The room lets go of the name, and the same post may
  be sent again.
- The channel heard the post. The room answers with the line.
- The connection failed part way. The room keeps the name and refuses the
  repeat, because the channel may already have the words.

A message sent again after the room forgot its name is a second line if the
first one landed. A server restart is the common cause of a lost answer, and
it is also when the room forgets. The room keeps no lines across a restart,
so the two copies can meet only in an archive a member kept.

## Alternatives and consequences

- **Leave the outcome unknown with no way to send again.** Each surface that
  holds a change then decides a verdict, matches the room's later copy to the
  person's words, and guards a second send. The cases grow with the surfaces.
- **Have the session send again on its own.** The session would first have
  to learn whether the room still holds the name, which the room would have
  to report on every seat. A person is present for a message, and one press
  costs less than that report.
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
- `a_named_post_speaks_to_the_channel_once_and_names_its_line_to_its_poster_alone`
  in `apps/rooms/rust/application/src/server/irc/room/tests.rs` repeats a post
  in a bridged room.
- `a_spent_invitation_answers_only_the_seat_it_admitted` in
  `apps/rooms/rust/application/src/server/rooms/tests/invitations.rs` holds
  the table of who passes a spent invitation.
- `apps/rooms/rust/proofs/src/content_session/dispatch.rs` binds a `say`
  that names its first send, and refuses one to a direct conversation.
- `apps/rooms/test/ui/session/lines/composer/again.ts` sends a line again
  from the page under the first send's name.
- `apps/rooms/rust/proofs/src/session_executor/room_join_retry.rs` loses
  four joins' answers, and each room is asked again by its delay or by the
  person's retry.
- `apps/rooms/rust/services/src/server/tests/rooms/named_posts.rs` sends the
  same post twice to a running server over CapTP.
