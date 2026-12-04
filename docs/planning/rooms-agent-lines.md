# Agent lines in Rooms

Status: active plan.
Delete this plan when its last step lands and its
[roadmap item](../roadmap.md#what-starts-next) closes.

## What this is for

A coding agent shows its work as it happens: its prose, its reasoning, each
tool it uses, its plan, its subagents, its running commands, and the
questions it asks. A Rooms bot runs the same agent and shows a typing notice
and then finished lines. Nobody can say more to it, stop it, or answer it
while it works.

This plan makes the bot's line in a conversation show all of that as it
happens. The line streams the answer and what the agent is doing now. A
reader opens it into a modal that holds the whole record, and a subagent or
a running command opens from there into a modal of its own. Whoever asked
can say more, stop the work, or answer a question, and the operator decides
an approval.

Rooms gets this without learning what an agent is. What it learns is how a
line can point at something that changes, and how every reader keeps an
up-to-date copy of it. The agent's turn is one use of that. A terminal is
another, and the next kind of live thing needs no change to the room, the
session, or the page's shared parts.

## Where things stand

The bot reads its harness a line at a time and keeps the final text. The
room, the session, and the page have no notion of a line that changes after
it is posted, beyond a poster rewriting its own text.

The part with no I/O exists and is proved: the contract a kind implements,
the source that holds an object's state, the copy a reader holds, the
settings a share carries, the transcript kind, and the terminal kind with
its emulator. A snapshot and a step travel as JSON in bounded pages with
their references beside them, and a copy keeps its bounds against damaged
sends. A host reaches an object of any kind through its encoding, and a
follower holds a copy of any kind the same way. An object whose producer
went away closes as lost. One table holds what a session hosts: the objects
each process opened, the objects opened under them, their shares and
followers, the calls to their controls, and what a pause, a revocation, a
lost process, and the keeping bounds do to each. A source check keeps the
bot's words out of it.

A session hosts with that table. An access that asks to host is answered one
reference. The first process to attach there is the one that hosts under that
access, and it is known by the connection it attached over until that
connection ends. Through the reference it opens an object, changes it, shares
it, withdraws it, and settles the calls to its controls with one typed client.
A pause or a revocation of the access stops the process's requests when it
happens.

A share is a link, and a reader on another host that reaches it follows the
object and calls the controls its share includes. The session reads a
process's access each time a reader arrives and each time the session
changes. A paused access refuses the reader and the calls its process holds,
and one that ended or no longer allows hosting withdraws everything the
process opened and tells its followers. A process whose connection ends has
its objects closed as lost and its unanswered calls refused, and a reader
whose connection ends gives up its place.

One proof runs this between two hosts under the production storage limits,
and a process test runs it over TCP against the session executable.

One share holds a bounded part of the follows a session admits, over however
many connections. Those who hold a share divide its part, and one of them
can take all of it. Two shares followed that far fill one object.

A reader that takes no sends keeps its place until it stops
following or its connection ends. A call keeps its place among its process's
calls until the process answers it, even after the reader that made it has
gone. Requests are applied in the order they were asked, and a reader's follow
or call waits its turn while the session reads its process's access. What a
session hosts lasts as long as its process, and a restart starts with none.

A session follows what its views ask for. A view names a link, the kind its
line gave it, and a depth, and holds the follow while it shows the object.
However many views want one object, the session follows it once, within a
count of follows, and one table holds each copy and why its follow stopped.
A closed object keeps its copy and a link that names nothing is remembered,
so showing either again asks nobody.

A host that cannot be reached or does not answer in time, a paused access,
and a host that sends what its kind refuses each stop one follow and leave
the rest. The first two keep the last copy, and the next view to want the
object asks again for every view that holds it. A host tells a follower it
lets go why, in the line that refuses a follow for the same reason, so a
withdrawn share reads as gone and a host's own limit does not. A proof runs
this between two sessions, beside a follower that stops answering: the
session's follow goes on, and the slow one gets one fresh snapshot.

A view reaches its session through an access that may see the workspace. It
asks to follow and is answered a hold, and it reads the hold again each time
a read is answered. The first read answers at once. Each later one answers
when the object changed or its follow stopped, or says nothing is new after a
few seconds. A hold nobody reads for as long as a request may take is let go,
so a closed tab, a paused access, and a revoked one each stop following.

A link is the whole right to follow its object, so a view names the link
itself and its session asks for nothing more. An access that may see the
workspace can have its session reach any host a link names, within the
session's count of follows.

A session cannot make the actor that holds a follow in the turn that asks for
it, so it keeps one ready for each view it has room for. A proof runs a page's
access through all of this on a clock the proof moves, natively and in a
browser. A process test follows a transcript over TCP, restarts the reader's
session, and reads a fresh snapshot.

A line carries links. A room keeps them, repeats them to every member, and
returns them with the lines it kept, and a direct line carries them the same
way. A session tells its page the links of each line it receives, and an
edit leaves them on the line until it is withdrawn. The lines a room kept
reach a page with theirs. A session's archive keeps a line's links and
returns them with its record, and a session's `say` carries links through its
attached client and keeps them for its own line.

A page's store keeps each line's links as its session or archive said them,
and a page asks its session to follow a link through its browser binding.
The page holds each followed object once, however many views want it, and
tells them of a change at most once a frame. After a stop its session does
not remember, it waits for a person to ask again. It reads a transcript's
state with words and bounds generated from the kind.

A line draws each link whose kind the page knows, from one table of kinds,
and follows it only while the line is on or near the screen. A change
repaints that view alone, and a reader at the end of the log stays there as
it grows. A transcript is one line that names the work or the step it is
on, and while it works its latest outlined text stands as the line's words.
Opening
it follows the whole record in a modal that stacks, with one drawing for each
form. A request and a linked object there cannot be pressed.

The bot turns a harness's output into a transcript with no I/O. An adapter
says what each line of its harness is, and one record, the same for every
harness, gives each step its label, title, body, and status through the
kind's own source. Claude Code's prose, reasoning, tool uses, results,
checklist, and subagent steps are read, as are Pi's tool uses and results
and the commands Codex runs with what they printed. Each recorded session
sits beside the transcript it reads as. Codex's reasoning, file changes, and
other tools are not read, because no recorded session holds them yet.

The bot can post a line that carries links and rewrite it later. Its ledger
keeps the line a turn posted when it began, and the one machine that sends a
reply line also sends that line and the rewrite that lands the answer in it,
with the same safety across a crash. Neither fails its turn: a turn whose line
the session refuses goes on without one, and a rewrite it refuses for good
goes out as an ordinary line.

A turn a person's message began shows its work in its line. Before the agent
first runs, the bot hosts the turn's record through its session and posts an
empty line that links it, with one card the reader opens. A pump sends each
step as the agent takes it, bounded by a deadline so a stalled session never
holds the answer, and the answer then lands in the line through the delivery
machine.

One close ends the record as done, failed, or lost, whatever ended
the turn. A retry adds a note to the same record, and the no-reply mark
becomes a note with the line left empty. A refused or failed host leaves an
ordinary turn.

A restart mid-turn hosts nothing again and still rewrites the
line. A scheduled check-in hosts nothing. The operator sets the
detail of the watch share every reader follows, and the operator's own
reference shows each turn in full.

The bot shows no typing notice, because a turn's card says how its work
stands. It reads no command in a line, so every line is something said to
the agent.

A line its asker posts to the bot while their turn works steers that turn.
A codec says whether its harness reads its prompt alone or reads messages,
and the runner keeps a message reader's input open until it has answered
everything said to it. The line joins the turn in the ledger before the
harness is told, so a retry or a restart asks it again, and the record shows
it as asked. Claude Code and Pi read messages, and Pi's record shows its
reasoning and each tool use with its input and its end.

A line with a file, a line from someone else, and a line to
Codex, which reads its prompt alone, each wait for a turn of their own.
Steering does not move the turn's deadline.

The person who asked can stop a direct turn from its card. A view's hold
calls a control only when its access may interact and it asked for a hold
that calls, so the page draws **Stop** over such a hold and nowhere else.
The session sends the call to the bot and waits a bounded time for its
outcome. The bot ends the agent's processes the way its deadline does, the
turn ends with no answer, and the record closes as stopped. The next message
continues the same conversation with the agent.

An operator chooses whether an agent loads what they installed in it. Pi
loads its extensions, skills, and MCP servers on that choice, and Claude Code
and Codex refuse it. An extension's question is dismissed as it arrives and
kept in the record as a notice, and an extension's tool shows by its name
with its input as data. A task Claude Code hands to a subagent is a
`subagent` step that opens the subagent's own transcript, which holds its
steps and the answer it gave. A task the subagent extension Pi ships hands
on is a `task` step with the task and the answer, because Pi names none of
the subagent's steps.

A `full` agent can leave a command running past its turn. The bot runs it
in its own process group under a pseudo-terminal, hosts its terminal, and
posts a line that links it. The agent lists, reads, and stops the commands
its conversation started, and a reader's stop reaches the same end. A
command still running when the bot stops closes as lost.

The page draws a terminal from a drawing the kind's own screen makes, so it
never reads an escape sequence, and a copy without the output says so.
The operator types into a command from its card. Resizing a command and
waking the agent when one ends are not built.

Every line the bot posts links a share with no control. Whoever asked a
turn stops it or answers its question by an act in the agent's thread, as
[ADR-0079](../decisions/adr/ADR-0079-thread-lines.md) decides, and the
operator acts through the bot's reference.

## The decision

[ADR-0077](../decisions/adr/ADR-0077-agent-lines.md) is the decision. A line
links a live object. The session that hosts it is the only place it changes,
and each reader's session follows it as a copy. A control is a reference
inside the object's state, and a reader holds it only when the share it
follows includes that control.

## Steps

Each step is one commit with its own test. The first three involve no agent.

1. **Following.** A session follows the links of the lines its page shows,
   within a budget, and keeps each copy apart from the conversation's lines.
   A browser session and a process session each follow a transcript, reload,
   and resume from a snapshot. A slow follower gets one fresh snapshot and
   slows nobody.
2. **A member's lines.** What a member tells the work is a line in the
   agent's thread, and a stop, an answer, or a setting change is an act
   there ([ADR-0079](../decisions/adr/ADR-0079-thread-lines.md)).
3. **The page.** The line view draws a transcript inside its line in a
   bounded region, repainting that line alone. The opened view draws it
   whole in a modal that stacks. Each form has one drawing, and a control
   appears only when the copy holds it. The terminal's component follows.
4. **The bot's turn.** The bot opens a transcript for each turn, posts the
   agent line with its link, and rewrites the line with the answer. One
   harness codec turns sessions recorded from the real harness into the
   expected changes, and one live run matches its recording's shape.
5. **Steering and deciding.** Steering is a line, stop and an answer to a
   question are acts or the operator's controls, and an approval is the
   operator's control. The operator's `safe` or `full` choice bounds what
   an approval offers. The thread kind carries the harness's model, mode,
   context use, and commands.
6. **The other harnesses.** A codec each for the remaining harnesses the
   bot runs, each proved against recorded sessions.
7. **Disclosure and the old path.** The operator sets the detail of the
   watch share for each bot. The typing notice and the bot's
   in-band commands go, and the [bot guide](../rooms/bot.md) and the Rooms
   inventory describe what replaced them.

## Parallel work

The steps split into three lanes once step 1 lands.

- **Rooms core.** Steps 1 and 2: the portable kinds, the room, the
  encoding, and the session. It owns the application's live objects, the
  room's line and what it carries, the protocol generator's input, and the
  session's hosting and following.
- **Page.** Step 3, after step 1. It owns the page's components, its store,
  and its text catalog.
- **Bot.** Steps 4 through 7. It owns the bot's harness
  code, its turn engine, and the bot guide.

The protocol generator's output is regenerated after a sync and never merged
by hand. The roadmap item and this plan are edited by whichever lane lands a
step.

## Questions for you

- **Which harness first.** Step 4 needs one. Claude Code is the default
  choice, because its event stream and its input stream are both documented
  and the bot already runs it.
- **The held release.** Steps 4 through 7 replace the bot behavior the
  held 0.1.10 release would publish. Whether that release goes out before
  them is yours to say.

## Where the code is

- The portable core: `apps/rooms/rust/application/src/live.rs` and
  `live/` (`share.rs`, `source.rs`, `copy.rs`, `wire.rs`, `kind.rs`,
  `hosted.rs`, `followed.rs`, `hosting.rs`, `following.rs`, `laws.rs`,
  `transcript/`, `terminal/`), with `word.rs` beside it. The check that holds the seam is
  `tools/check/source_check/rooms_live_seam.zig`.
- A line's links, the tail that carries them, and the post verbs that take
  them: `apps/rooms/rust/application/src/room/links.rs`, `room/tail.rs`, and
  `room/post.rs`.
- What a room carries: `apps/rooms/rust/application/src/room/carries.rs`.
- A line and its records: `apps/rooms/rust/application/src/room/line.rs`
  and `direct/line.rs`.
- The protocol generator's input: `tools/gen/rooms_protocol.zig`.
- The session's attached interface:
  `apps/rooms/rust/services/src/session/attached/`. The verbs a session
  answers and how each is admitted:
  `apps/rooms/rust/runtime/src/session/managed/content/registration.rs` and
  `content.rs`.
- The session's hosting:
  `apps/rooms/rust/runtime/src/session/managed/live.rs` and `live/`, with
  the verb's admission in `content/live.rs`. The access review is
  `live/access.rs`, on the sweep owner in `sweeper.rs`. The messages are in
  `apps/rooms/rust/glowcap/src/live.rs`, a reader's inbox in
  `live/reading.rs` beside it, and the process's client in
  `apps/rooms/rust/glowcap/src/client/workspace/live.rs`. The proofs are
  `apps/rooms/rust/proofs/src/session_executor/live_hosting.rs` and
  `apps/rooms/rust/product/tests/session_process/live.rs`.
- The session's following:
  `apps/rooms/rust/runtime/src/session/managed/following.rs`, with a view's
  hold in `following/asked.rs` and the verb's admission in
  `content/live.rs`. A view's client is `Follow` in
  `apps/rooms/rust/glowcap/src/client/workspace/live.rs`, and a page reaches
  it through `apps/rooms/rust/browser/src/attached/managed/following.rs`.
  The proofs are
  `apps/rooms/rust/proofs/src/session_executor/live_following.rs` and
  `apps/rooms/rust/product/tests/session_process/live_following.rs`. A
  hold that calls controls is proved in
  `apps/rooms/rust/proofs/src/session_executor/live_calling.rs`. The
  refusals a follower turns on are the `LiveObject` rows of
  `apps/rooms/rust/application/src/failure.rs`.
- The bot: `apps/rooms/rust/product/src/bin/rooms-bot/`, with its harness
  trait in `harness/mod.rs`, the steps an adapter names in
  `harness/step.rs`, and a turn's record in `record.rs` and `record/`. The
  line a turn has in flight is `ledger/flight.rs`, and the machine that
  sends it is `engine/deliver.rs`. The turn's feed, its hosting, pump, and
  close, is `engine/feed.rs`, and the stand-in's hosting is
  `rooms/files/hosting.rs`. The calls readers make of a turn's controls are
  answered in `engine/calls.rs`, and `runner.rs` ends a run that was called
  off. The recorded sessions and the transcripts they read as are in
  `apps/rooms/rust/product/tests/bot_harness/`.
- The page's followed objects:
  `apps/rooms/web/ui/session/managed/following.ts`, read through
  `useFollowed` in `apps/rooms/web/ui/hooks.ts`. The transcript's state as
  the page reads it is `apps/rooms/lib/live/transcript.ts`, and its words,
  bounds, and sample states come from
  `apps/rooms/rust/application/examples/browser_metadata/transcript.rs`.
- The page's live lines: `apps/rooms/web/ui/live/`, with the table of kinds
  in `kinds.ts`, the transcript's drawings in `transcript/`, and their words
  in `apps/rooms/lib/text/live.ts` (the line and whom a waiting turn waits
  for), `live_parts.ts` (what the returning page says before that code
  loads), `live_opened.ts` (the view it opens), and
  `session_chips.ts` (the chips beside the send). A control's press and its refusal are
  `control.tsx`, and the transcript's stop is `transcript/Stop.tsx`. A row that changes size tells the stream
  through `apps/rooms/web/ui/panes/log_row.ts`.
- The page's log, modal stack, and text catalog: `apps/rooms/web/ui/` and
  `apps/rooms/lib/text/`.
