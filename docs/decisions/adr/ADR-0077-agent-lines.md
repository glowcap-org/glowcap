---
id: ADR-0077
status: accepted
date: 2026-11-28
tags: ["rooms", "capabilities", "browser", "session"]
decision: "A line can link a live object that Rooms follows as a typed copy of its host's state. A transcript is the general kind, an agent's turn is a transcript, and every control is a reference a share includes."
supersedes: []
superseded_by: []
amends: []
amended_by: [ADR-0079]
---

# ADR-0077 Agent lines

## Context

A coding harness such as Claude Code, Codex, or Pi shows its work as it
happens. In its terminal a person reads the agent's prose and reasoning,
watches each tool use, follows a plan, opens a subagent or a running command,
and answers a question or an approval. The person can also say more, or stop
the work, at any moment.

A Rooms bot runs the same harness and shows almost none of that. The bot
reads the harness's output a line at a time and keeps the text, the harness's
conversation id, and a failure. A tool use counts only as a sign of work.
Readers see a typing notice and then finished lines. Nothing reaches the
harness while it works, and nobody can run the harness's own commands.

The harnesses do not impose this. Each one has a machine interface that
carries structured events out and takes prompts, interruptions, and decisions
in. The limit is that Rooms has no model of work in progress.

Most of what the best agent experience needs is not about agents. The
record of a turn is an ordered list of steps that change in place, some of
which ask a person something and some of which open further work. A build,
a deployment, or a long import has the same shape. What belongs to agents
alone is the harness, its memory of the conversation, and what it means to
say more to it.

## The feature

This is what a person meets.

1. A member addresses a bot. A line from the bot appears at once.
2. Inside that line, under its text, a small live region shows what the
   agent is doing: the step in progress and the few before it.
3. The agent's answer streams into the line's text as it is written.
4. When the agent asks a question, the line shows that it is waiting.
   The asker opens the record to choose or write their answer.
5. Opening the live region shows the whole transcript in a modal, live. A
   subagent or a running command opens from there in a modal of its own,
   and a command's modal is a terminal.
6. The bot's operator sees approvals in the same places and decides them.
   An operator can type into a running command.
7. When the turn ends, the line is an ordinary message holding the answer,
   with a quiet way to open its transcript for as long as that is kept.

The feature holds to the page's existing standards. The log never jumps,
because the live region has a bounded height. A screen reader hears a
change of state and not every word as it streams. On a phone the opened
transcript fills the screen. Escape closes a modal and focus returns to the
line that opened it. Motion stops when the reader asks for less.

## Terms

These words have one meaning each in this record and in the code that
follows from it. [ADR-0078](ADR-0078-agent-threads.md) defines the words
that belong to agents.

| Term | Meaning |
| --- | --- |
| Line link | The sturdyref of an object a line is about, with a kind word. |
| Live object | An object whose state changes and can be followed. |
| Kind | What a live object is. A kind defines its state, its changes, and how it is drawn. |
| Source | The one place a live object's state is written: the session that hosts it. |
| Copy | A follower's read-only state, kept equal to what its share shows of the source. |
| Follow | To hold a copy and receive each change to it. |
| Share | A link to a live object with what its host chose to show: how much detail, and which controls. |
| Control | A reference inside a live object's state that acts on it. Its producer marks it with a control word. |
| Transcript | The general kind for work in progress: an ordered record of entries. |
| Entry | One item of a transcript. It has a label its producer chose and a form that says how to draw it. |
| Terminal | The general kind for one command's byte stream, with a size and an exit status. |
| Line view | A live object drawn inside its line in the log. |
| Opened view | A live object drawn in a modal. |

Three words stay with their existing owners. A card is a modal's frame in
the page. Activity is the session's event journal. A session is a member's
Rooms session, never a harness's.

A turn here is the harness's. An actor's turn in the core, the one
[ADR-0058](ADR-0058-transactional-turn-sends.md) names, is a different
thing, and text that holds both says "agent turn" for this one.

## Decision

A line can link a live object. The session that hosts the object is its
source, and every reader's session follows it as a copy. Rooms provides
that once, typed by kind, and knows nothing about agents.

A turn's record generalizes and becomes the transcript kind. A turn's
thread, its harness, and the meaning of saying more to it do not
generalize, and they stay with the bot.

Every control is a reference. A share includes the controls its host chose,
and a reader draws a control only when its copy holds the reference. No
part of this decides anything by who a member is.

A reference issued for a control or child names that binding for its
lifetime. Replacing or removing the binding retires its old references.
A host binds a child before publishing the change that names it. If the
child is absent or has a different kind, the issued reference stays inert.
The reader also binds each action to the accepted display that offered it.

## Design rules

The implementation is held to these, and each one has a proof under
[Evidence and adoption](#evidence-and-adoption).

- **One writer.** A live object's source is the only place its state
  changes. A copy never edits itself. A reader changes an object by calling
  a control and seeing the change come back.
- **Every mutation is a change.** Each change carries the revision it
  produces. Trimming old content is a change like any other, so a copy is
  never different from its source in a way no message explains.
- **No I/O in the model.** The source, the copy, each kind, and the ACP
  codec are deterministic. They take bytes, values, and the time as inputs
  and they open nothing. Processes, sockets, and clocks sit in drivers
  around them.
- **Everything is bounded.** Each state, change, queue, and count has a
  named limit with its reason beside it. Content past a limit is refused or
  trimmed by a change, never dropped in silence.
- **Effects have a commit point.** A change is committed when the source
  accepts it. A control settles once, and a refused call changes nothing.
- **Failure has a boundary.** A follower's failure is that follower's. A
  malformed value retires one copy and leaves its line and its session
  standing. A lost process closes its objects and leaves them readable.
- **Neither side trusts the other.** A reader bounds and validates
  everything a host sends. A host bounds its followers and validates every
  call.

## The seam

| Part | Side | What it knows |
| --- | --- | --- |
| The room | Rooms | A line has links. It never reads a kind word and never calls a link. |
| Source and copy | Rooms | Revisions, snapshots, changes, shares, followers, and bounds, for any kind. |
| The transcript kind | Rooms | Entries, forms, and controls. It knows no label's meaning. |
| The terminal kind | Rooms | Bytes, a size, an exit status, and the emulator that reads them. |
| The page's log and modal stack | Rooms | Where a line view and an opened view sit, and which kind draws them. |
| The thread kind | Agents | A harness's name, model, mode, context use, and commands. |
| The bot | Agents | The harness, the labels it uses, its three shares, and the agent line. |

Dependencies point one way. The agent side depends on live objects, and
nothing on the Rooms side names an agent, a harness, or a thread. A kind is
a module that implements the kind contract, plus the component that draws
it, and adding one changes no existing module.

## What Rooms provides

Nothing in this section mentions an agent.

### Lines carry links

A line can carry a small bounded number of line links. Each one is a kind
word and a sturdyref, held to the bounds and the parse a subject's link is.
The room stores a line's links with the line, repeats them to every reader,
and includes them in the lines it keeps. It never calls one.

A line is its text, its files, and its links, and a line with none of them
is withdrawn. A reader with no code for a kind shows the line without it. A
room states that it carries links in the same statement that says it
carries previews and typing. A room that does not, such as one bridged to
IRC, takes the plain line.

A line may be posted before it has words, with links alone. Its poster's
first words, by an edit or by a refile that gives it a caption or a file,
are announced as said under the same id, and later changes are announced as
edited or refiled. A reader that acts on what a line says acts on the said
announcement once and ignores a line that has said nothing.

This is the whole change to the room.

### Source and copy

A source holds one live object's state and a revision that rises by one
with each change. A copy holds the state one share shows, and the revision
it has reached.

To follow, a session calls a share with an inbox and the depth it wants.
The source answers with a snapshot at its revision and then sends steps. A
step is one or more changes in order and the revision they produce. A copy
applies a step only when it produces a later revision than the copy holds,
and a step that does not apply retires the copy. A snapshot replaces the
copy whole.

A source sends a follower what its share shows of a change, so a change the
share shows none of sends nothing. Followers of equal shares at equal depth
receive the same step.

Each follower has a bounded number of sends in flight. A follower past that
bound gets no more changes. When its sends settle, the source sends it one
fresh snapshot. The source never waits on a follower, and it refuses a new
one past its own bound.

A follower chooses its depth:

- **Brief** is what a line draws: the object's head and the few entries its
  kind picks. A line view follows at this depth, so a room of readers costs
  the source a small bounded send each.
- **Whole** is everything the share shows, in bounded pages. An opened view
  follows at this depth.

A kind implements one contract: its state, its change, how a change
applies, its bounds, its encoding, and how a share projects both. Three
laws hold for every kind, and one generic test checks them:

- **Replay.** A copy that applies a snapshot and every later change equals
  the source's state as its share shows it.
- **Projection.** Projecting a state and then applying a projected change
  gives the same result as applying the change and then projecting.
- **Bounds.** No sequence of accepted changes takes a state past its limits.

### Shares and controls

A source is reached only through shares. A share is a link with two
settings its host chose: a detail level, outline or full, and the control
words it includes. Each kind says what its outline holds. The source
projects its state for each share, so a reader cannot widen what it was
given.

A control is a reference inside the state, marked with a control word. A
share that does not include the word shows the state without the
reference. A control is called with plain values and returns its exact
outcome. The page draws a control when the copy holds its reference and
draws nothing otherwise.

A state can hold a reference to another live object, with its kind word.
The reader's session follows that object through the reference, which
carries the detail and the control words of the share it came through.

### A session hosts for its process

A process attached to a session opens a live object of a kind, sends it
changes, makes shares of it, and closes or withdraws it. The session is the
source. It checks every change against the kind's bounds and refuses one
that does not apply.

A control's calls reach the process as inputs on its attachment, and the
process settles each one. A call to a control whose process has gone is
refused with that cause, and one the process leaves unsettled past
`MAX_CALL_MS` is refused to its caller.

Pausing the process's access refuses its shares until the access resumes.
Revoking it withdraws them. When the process dies, the session closes its
open objects as lost, and their copies keep their last state.

The session keeps a closed object for a bounded time and count and then
withdraws it. Its names last as long as the session's process, so a live
object does not survive its session's restart. The line that linked it
does.

### What a member tells the work

A member who asked the work stops it, answers it, or says more with a line
in the agent's thread, not with a share of their own.
[ADR-0079](ADR-0079-thread-lines.md) decides those lines and the acts they
carry.

### Following, on the reader's side

The reader's session holds every reference and every copy. The page gets
plain values and an opaque handle for each control. A copy's values live
apart from the conversation's lines, and they reach the page at most once a
frame, so a change repaints one line view and not the log.

The session follows the links of the lines its page has on screen, at
brief depth, within a bound. It keeps the head of a closed object and stops
following it. A link that names nothing is remembered as gone.

### A place in the line and a modal

The line view sits inside the line, under its text, in a region of bounded
height. The opened view is a modal on the page's stack, and an object
opened from another stacks over it. The page chooses which kind draws each
by the link's kind word.

## The transcript kind

A transcript is the record of work in progress. It has a head and an
ordered list of entries.

The head holds a title, the producer's name for itself, and a state. An open
transcript is working, waiting on a person, or idle while what it started and
an entry links still runs. A closed one ended done, stopped, failed, or lost.
The head can hold a control that stops the work, which an open transcript
holds and a closed one does not.

An entry has an identity, a label, a voice, a one-line title, a status, and
a body. The status is pending, active, done, failed, or declined. An entry
changes in place: its text grows, its status moves, and its body can be
trimmed.

The voice says whose words the entry holds: the producer's, or a person's,
such as the ask that began the work or a word sent while it ran. A reader
draws a person's words as a message, so they never read as the producer's.
A label is still the producer's word and says nothing about who spoke.

The label is the producer's word for what the entry is. The form says how
to draw the body. A reader draws an entry by its form, so a label it has
never seen still appears, with the producer's title.

| Form | Body |
| --- | --- |
| `text` | Prose that grows. It renders by the rules a message's text does. |
| `diff` | A change to one file. |
| `list` | Items with a state each. |
| `request` | A prompt, its choices, and whether it takes free text. Once settled it holds the answer. Its control settles it once. |
| `child` | Another live object, such as a transcript or a terminal. |
| `data` | Bounded text shown exactly as given. |
| `exchange` | A tool use: the exact text it was given and the exact text it gave back, which grows as the tool answers. |

A child links another object by the number the transcript's share holds for
it. The link shows at every detail and is never rewritten or trimmed, so a
reader can always reach what the producer opened. A page asks for a child
through the whole copy of the object that links it, because only a whole
copy holds every number its share shows. An opened card marks each child's
step by how that child stands, and lists at its foot the children that still
run.

A request's control is how anyone answers it. The first call settles it and
a later call is refused. A request is done with an answer it offers, a
choice or free text, or it is declined. A share without the control's word
shows that the request is waiting, and later what was answered.

**Outline** shows the head and each entry's label, title, status, and
timing. A request's status says whether it is settled. **Full** shows every
body to a follower at whole depth. A producer can mark an entry's body as
part of the outline, and every share then shows it. A brief follower holds
the head, the last entry marked so, and the newest entry, in outline
whatever its share. A line view is then the same small send for every
reader, and the words a producer last said stay in it however many steps
follow them.

A transcript is bounded by entries and by bytes. Past its bytes the source
trims the oldest bodies, settled entries first, and a trimmed entry says
so. Past its count it forgets the oldest entry, settled ones first, and the
transcript counts what it forgot. A request waiting for its answer is never
trimmed or forgotten, and a transcript that holds nothing else to give up
refuses the change.

## The terminal kind

A terminal is one command's output as bytes, kept exactly as the command
wrote them, with a size and an exit status. It is bounded by bytes and
trims the oldest first. Its one control writes input, sets the size, and
stops the command. Its outline is its name, the command, the size, and how it ended.
The bytes go to a follower with full detail at whole depth.

The reader's side interprets the bytes with an emulator in the same
portable Rust the rest of the application is. Color, cursor movement, and
progress bars look as they do in a real terminal.

The emulator reads untrusted bytes, so it accepts a fixed set of sequences
and ignores the rest. It never answers a query, because an answer would be
input the reader did not type. It never writes to the clipboard, the window
title, or anything outside its grid.

A terminal has one size, set by whoever holds its control and has it open.
Other readers see it at that size. A line can link a terminal directly.

## Agents

[ADR-0078](ADR-0078-agent-threads.md) records everything about agents: how a
turn becomes a transcript, the shares a bot makes of it, the thread, and the
harness boundary. Rooms provides the parts above, and only the bot uses them
for agents.

## Failures

| What happens | What a reader sees | What stays true |
| --- | --- | --- |
| The host cannot be reached | The line, and that its transcript cannot be reached | Following starts again when the line is next on screen |
| A follower falls behind | Its copy, then one fresh snapshot | The source and other followers are not slowed |
| A transcript or terminal reaches its bound | Trimmed entries that say so | Every copy matches its source |
| The host sends a value that does not decode or apply | The line alone | That one copy is retired and the failure is counted |
| The bot's process dies | The transcript closed as lost, still readable | Its controls refuse with that cause |
| The bot's access is paused | The last state, and a refusal to follow | Following resumes with the access |
| The access is revoked, or the transcript expires | The line alone | The link names nothing |
| The reader has no code for the kind | The line alone | Nothing is followed |
| The reader does not know a label | The entry, drawn by its form | Nothing is skipped |
| A request is answered twice | The first answer | The second call is refused |
| The harness lacks an ability | No control for it | Nothing is offered that cannot be done |

## Modules

Each module has one job, and only the last column's owners touch the
outside world.

| Module | Where it runs | Its one job | I/O |
| --- | --- | --- | --- |
| Line link | Portable application | A link's value, bounds, and parse | None |
| Source and copy | Portable application | Revisions, snapshots, changes, shares, and followers | None |
| Transcript kind | Portable application | Entries, forms, projection, and bounds | None |
| Terminal kind | Portable application | The byte store and the emulator | None |
| Hosting | Session runtime | Sources for attached processes, and control delivery | CapTP |
| Following | Session runtime, process and browser | References, copies, and their budget | CapTP |
| Line view and opened view | Page | Places, handles, and the modal stack | DOM |
| A component per kind | Page | Drawing one kind's values | DOM |
| Thread kind | Bot | The thread's state and controls | None |
| ACP codec | Bot | The protocol's messages, both ways | None |
| Turn engine | Bot | Events to changes, controls to inputs, and policy | None |
| Harness driver | Bot | The process and the attachment | Process and CapTP |

## Alternatives and costs

| Alternative | What it saves | What it costs |
| --- | --- | --- |
| Turn support written into the room, the session, and the page | The kind contract | Rooms learns the agent's vocabulary, and the next live object repeats all three changes |
| An agent-only transcript with fixed entry kinds | The split between label and form | A reader skips what it does not know, and each new harness feature changes every reader |
| Values passed to the page for its code to interpret | Kinds in the portable application | Merging, bounds, and validation written twice, in a language the proofs do not cover |
| The bot's process as the source | Change checks in the session | A dead bot takes its transcript with it, and every follower's queue lives in a process with no admission budget |
| Controls as methods on one object, gated by a share's level | References inside state | The page must be told which methods it may call, and the answer is a second authority |
| The room relays an object's changes | One connection per reader | The room buffers and fans out a stream it has no use for, reads every object, and decides access by who a member is |
| A live capability in the line | No bearer text in kept lines | The reference dies with the room's process and never reaches a reader who reloads or joins late |
| Commands and progress as line text | No new objects | Every client parses prose, authority is whoever can type, and a bridge shows the commands as chat |

A kind is compiled into the application, so a new one ships with a release
and a reader on an older release sees the line alone.

Readers connect to the hosting session, so its operator learns which peers
follow, and a busy room costs it one brief follower each within its bound.
A link is bearer text wherever a line is kept. Its authority is what its
share shows, and it ends when the object is withdrawn.

A live object lasts no longer than its session's process. A transcript that
outlives a restart would need durable names and storage, and neither is
part of this decision.

A reader who cannot reach the hosting session sees only the line. For a bot
that is the same reach a direct message to it needs.

The bot's schedules, its limits, and the verbs an agent uses to act in Rooms
are outside this record. The [bot guide](../../rooms/bot.md) owns them.

## Evidence and adoption

The design builds on these shipped parts:

- A room keeps and repeats a subject's link without calling it, and a later
  member redeems the link after a restart
  ([proof](../../../apps/rooms/rust/services/src/server/tests/rooms/subject_link.rs)).
- A direct line hands a room or an archive to its peer
  ([direct lines](../../../apps/rooms/rust/application/src/direct.rs)).
- A room states what it carries, and a reader skips a word it does not know
  ([carries](../../../apps/rooms/rust/application/src/room/carries.rs)).
- A poster rewrites its own line through the authority `post` returns
  ([line authority](../../../apps/rooms/lib/posted_line.ts)).
- The session's journal reads in bounded batches and reports a gap to a
  reader that fell behind
  ([activity](../../../apps/rooms/rust/runtime/src/session/managed/activity.rs)).
- The bot reads its harness through one trait whose reader does no I/O
  ([harness](../../../apps/rooms/rust/product/src/bin/rooms-bot/harness/mod.rs)).

[ADR-0007](ADR-0007-sturdyrefs-and-publication.md) owns what a sturdyref
names. [ADR-0016](ADR-0016-capability-forwarding.md) owns forwarding through
a caretaker. [ADR-0034](ADR-0034-browser-peers.md) owns how a browser
reaches a peer it cannot dial. [ADR-0044](ADR-0044-member-owned-archives.md)
uses share the same way, for a link its host narrowed.
[ADR-0045](ADR-0045-managed-rooms-sessions.md) keeps every reference in the
Rust session and out of the page.
[ADR-0059](ADR-0059-rooms-retention-storage.md) separates retention a host
can drop from authority it cannot.

The design is held to these proofs. The first eight use no agent. The
[source and copy tests](../../../apps/rooms/rust/application/src/live/tests.rs)
the
[transcript tests](../../../apps/rooms/rust/application/src/live/transcript/tests.rs),
and the
[terminal tests](../../../apps/rooms/rust/application/src/live/terminal/tests.rs)
hold the first, the emulator's half of the second, and the model's part of
the fourth, sixth, and eleventh.
The [seam check](../../../tools/check/source_check/rooms_live_seam.zig) holds
the eighth.

1. The replay, projection, and bounds laws hold for the transcript kind and
   the terminal kind under generated sequences of changes.
2. Generated bytes over the copy's decoder and the terminal emulator find
   no input that panics or grows past a bound, and the emulator has no way
   to produce an answer.
3. A browser reader and a session reader each follow a transcript through a
   line's link, reload, and resume from a snapshot.
4. A slow follower receives one fresh snapshot and never slows the source
   or another follower.
5. A session hosts a transcript for an attached process through pause,
   resume, revocation, and the process's death, with the outcome the
   failure table gives for each.
6. A copy holds a control only when its share includes the control's word,
   and a request answered twice is refused the second time.
7. A room that carries no links, and a reader with no code for a kind, each
   show the line.
8. A check holds the seam: nothing on the Rooms side names an agent, a
   harness, or a thread.
9. The ACP codec turns recordings of each harness's adapter into
   the expected transcript changes, and one live run per adapter matches
   its recording's shape.
10. One turn carries a prompt, steering, a stop, a question, an approval, a
    subagent, and a terminal with input. Each control reaches it through the
    share that includes its word, and each line through the agent's thread
    ([ADR-0079](ADR-0079-thread-lines.md)).
11. A reader holding watch at outline receives no body outside the outline
    and no control.

Implementation order and status belong to the plan reached from
[the roadmap](../../roadmap.md#what-starts-next).
