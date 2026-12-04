---
id: ADR-0079
status: accepted
date: 2026-12-01
tags: ["rooms", "agents", "bot", "lines"]
decision: "Everything a person tells an agent in Rooms is a signed, dated line with a durable id, said in the main stream or in the agent's thread, and the agent's turns and entries name the lines that asked them."
supersedes: []
superseded_by: []
amends: [ADR-0077, ADR-0078]
amended_by: []
---

# ADR-0079 Thread lines

## Context

[ADR-0078](ADR-0078-agent-threads.md) gave each conversation an agent
thread and granted a turn's controls through watch, steer, and operate
shares. Those controls ran through calls on a live object's share. A room
hands every reader the same share, and the hosting call carries no caller,
so the bot could not tell who stopped a turn or who sent a prompt from the
thread's own view. A transcript's entry recorded a person's voice without
naming the person, so a page drew a room member's ask as the reader's own.

Rooms already has an input that names its sender. The server writes a
line's sender from the seat's membership and its time from its own clock.
A posted room line also carries a comparison identity for the seat that
posted it. The room sets that identity. The display nickname remains the
name readers see.

## Decision

Everything a person tells an agent is a line. An agent's session is a
thread of its conversation, and its work stays the live objects
[ADR-0077](ADR-0077-agent-lines.md) defines.

### Terms

| Term | Meaning |
| --- | --- |
| Place | Where a line is said: the main stream, or a thread. A line that opens a thread is said in the main stream. |
| Thread | Lines a conversation holds apart from its main stream, named by a word its opener mints. An agent's thread is its session's. |
| Act | A line in a thread that acts on a live object the agent hosts: `stop`, `answer`, or `set`. |
| Line reference | A line's sender, id, and time. In a room the id is the room's. In a direct conversation it is the author's own number. |

### Line ids

A room line's id is durable for the room's life. A room keeps its sequence
while its registration survives, including while it has no members.
Before listening, a server with a state directory reserves a fresh range
even if it keeps no message history. A kept row holds its id. An id
identifies a line and grants nothing. A restored row has no edit or
withdraw authority.

A direct line carries its author's own number for it. The pair of author
and number names the line on both sides.

### Threads

Any participant opens a thread with a main-stream line that carries the
thread's word. An opener of a word already open keeps that thread open, and
an opener of a word the room let go opens it again. The room refuses a line
in a thread it does not hold. Every member of the room may post in any open
thread. The room keeps its open threads apart from its kept window, so a
thread outlives its opening line, and bounds them by retiring the one whose
last line is oldest. A direct conversation is one-to-one, so it is itself
the thread and its lines carry no place.

### The agent contract

An agent that owns a thread keeps these rules:

- Every line in its thread is input to the agent. A thread is not a place
  for members to talk to each other.
- A line from a member whose turn is working steers that turn. Any other
  line queues a new turn asked by its sender.
- Stop and an answer to a question belong to the room seats that asked the
  turn or to the exact direct peer. The turn retains those room identities
  even when its oldest steps leave the record. Any member of the thread may
  change a setting. An approval and typing into a command stay with the
  operator.
- A turn names the lines that asked it, and an entry in a person's voice
  names the line that said it. A step belongs to its turn.

A bot built on the Agent Client Protocol keeps the contract by mapping each
input onto the protocol. A line that starts a turn is a prompt. A steer is
a prompt delivered mid-turn. Stop is cancel, a setting change is the config
option set, and an answer is the permission or question response. An agent
that speaks OCapN directly keeps the same contract.

### The session's thread word

The agent's session is a live object of ADR-0078's thread kind, and its
state names the room thread word it answers in. The bot mints the word with
its first agent line in a room conversation and keeps it with the
conversation's harness session, so a restart goes on in the same thread.
Every agent line that answers the main stream opens the thread under that
word, which keeps it open, or opens it again after the room let it go or
restarted without its history. A page posts to the thread the session's
state names. A direct conversation's session names no word, because the
conversation is the thread.

### The standing session

The session's object stands for its conversation and outlives the harness
process. The bot opens it when the session's first process starts, and
every later process reports into the same object. A process the bot closes
on its idle bound parks the session: the object stays, and the next turn's
process resumes the harness session. A `set` act on a parked session starts
the process again with no prompt, so the change reaches the agent, and that
process then waits parked for the next turn. The object closes and is
withdrawn only when the bot forgets the session or stops.

A room member reads standing session links through its current seat. The
private publication key proves continuity of the room's thread word. Each
hosted object gives the standing watch a fresh link. The room watches the
exact share through a private capability. When the share or its hosted
object ends, including after a bot crash, the room removes only that
publication. An already open record can still show **Lost contact** through
its retained share. The room also releases a publication when its seat
ends. A bot still hosting the object republishes the same link through a
replacement seat with a fresh lifetime observation.

A publication survives removal of the line that announced the session.
If the room retires the word or restarts without its thread checkpoint,
it refuses publication until the next main-room answer opens the word
again. The bot sends no opener solely to restore discovery.

A direct conversation reads its standing session through the current
reciprocal inbox. Replacing that route prevents the old inbox from
serving the publication, and the receiving page reads again when it
returns to the selected conversation. It uses the same read budget as
other managed reads.

When a bot upgrades older state that saved only the public word, its next
main-room answer opens a new word with a private publication key. Its
harness session and historical messages stay where they were.

### Acts

An act names its object by the public link of the turn's agent line, which
every member of the conversation already reads, so it names nothing its
sender was not shown. A `stop` or an `answer` names a working turn's
transcript, and a `set` names any link of the conversation's session,
whether a turn works or not. The bot refuses an act that names one of its
private links, such as the operator's reference, as a leak to rotate. The line records the member's request.
The bot logs why it refused any request it could not accept.

An act's body is JSON:

| Verb | Body |
| --- | --- |
| `stop` | None. |
| `set` | `{"id": "...", "value": ...}`: a setting's id and its new value, a choice's id or a toggle's state, as the session shows them. |
| `answer` | `{"entry": 8, "answer": {"choice": 0, "text": ""}}`: the number of the transcript entry that asks, which every member's copy holds while only the operator's shows the question's control, and the place of the choice picked, or `null`, with any text. |

The bot turns an allowed act into a call of the same control the
operator's share holds, so one control has one meaning whoever reaches it.

### Shares

A turn's transcript, the agent's session, and a terminal each have watch
and operate shares. Watch holds no control, and it is the link every agent
line carries, in a room and in a direct conversation alike, at the detail
the operator sets for the bot. The bot marks every control with one word,
`operate`, and only the operator's reference includes it, at full detail.
Steering, Stop, answers, and settings move to lines, so a steer share, a
share handed to one member over a direct conversation, the thread's
`prompt` verb, and a transcript head's control that says more have no
remaining job.

## Consequences

- A page draws a thread with the components it draws the main stream
  with, and draws each ask by its sender.
- Attribution comes from the room's seat, the same authority every line
  already rests on. A fresh seat gets a new identity even if it takes an
  earlier nickname. A page reads the identity from its exact current seat when
  it first draws a live object in that room. The operator can settle a turn
  whose asker left.
- An act is visible to everyone in the thread as a line, so who stopped a
  turn or changed a setting is on the record.
- A room's stored history and the workspace archive gain fields. Room
  histories with durable line numbers remain readable. For earlier room
  history, the changelog gives the upgrade steps.
- Permission per member beyond these rules waits for an operator surface
  that sets what members may do.
- A member's line in a session the room let go is refused until the agent
  next answers in the main stream. The refusal tells the member to mention
  the agent there.

## Alternatives

- **A key per member, registered through the room.** It names a caller
  without a line, but it adds a second identity path beside the seat, and
  its inputs stay invisible to the other members.
- **One share per member.** An object allows few shares, and a room has no
  private one-member delivery for links.
- **Peer identity.** The room never shares members' peer identities, and
  each connection uses a fresh session key.
- **The room tells the bot when it lets a thread go.** It needs a new event,
  and a query after a restart without history, and the bot would then post a
  line nobody asked for to open the thread again. An opener on each answer
  settles the same gap with no new wire form.

## Evidence

The bot's acts are decided in
[`engine/acts.rs`](../../../apps/rooms/rust/product/src/bin/rooms-bot/engine/acts.rs),
the standing session in
[`engine/shown_threads.rs`](../../../apps/rooms/rust/product/src/bin/rooms-bot/engine/shown_threads.rs)
and [`engine/reopen.rs`](../../../apps/rooms/rust/product/src/bin/rooms-bot/engine/reopen.rs),
and the thread word in
[`thread_words.rs`](../../../apps/rooms/rust/product/src/bin/rooms-bot/thread_words.rs).
The bot's process tests hold a stop, an answer, and a setting change posted
as acts, and a session thread the room let go opening again with the bot's
next answer in the room. The page's thread tests hold the session drawn as
the thread.
