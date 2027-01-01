---
id: ADR-0078
status: accepted
date: 2026-11-30
tags: ["rooms", "agents", "bot"]
decision: "A Rooms bot runs each conversation's thread through its own ACP adapter, which plugs in each harness, writes each turn as a transcript, and grants that transcript's controls through watch and operate shares."
supersedes: []
superseded_by: []
amends: []
amended_by: [ADR-0079]
---

# ADR-0078 Agent threads

## Context

[ADR-0077](ADR-0077-agent-lines.md) lets a line link a live object that every
reader follows, and makes the transcript the general kind for work in
progress. It knows nothing about agents. A Rooms bot runs a coding harness
for each conversation, and the harness's work, the people who may act on
it, and the harness's own commands need one design on the bot's side.

Each harness has its own machine interface, and a bot that speaks each one
breaks when any of them changes. The Agent Client Protocol carries a turn's
events, the harness's commands and settings, and its permission requests in
one form. Claude Code and Codex publish adapters for it. Pi's community
adapter takes no system prompt, which the bot gives every session.

## Terms

| Term | Meaning |
| --- | --- |
| Harness | The coding agent program a bot runs. |
| Operator | The person who runs a bot and owns the machine it works on. |
| Asker | The member whose line began a turn. |
| Thread | The harness's memory of one Rooms conversation. Turns run in it one at a time. |
| Turn | One run of the harness, from the asker's line until the harness is idle. Its record is a transcript. |
| Agent line | A line that links a turn's transcript. |
| Watch, operate | The two shares a bot makes of a turn's transcript, its thread, and its terminals. |
| Operator's reference | The one link that opens each of a bot's open turns at operate. |
| ACP | The [Agent Client Protocol](https://agentclientprotocol.com): JSON-RPC between a client and an agent it starts as a child process. |
| Adapter | A program that speaks ACP on one side and one harness on the other. |
| Plug | The part of the bot's own adapter that speaks one harness's interface, or another adapter's ACP. |

A session is a member's Rooms session, as ADR-0077 says. What ACP calls a
session is a thread here.

## Decision

The bot speaks ACP to its own adapter, which plugs in each harness, and
keeps one adapter process for each conversation's thread. Each turn is a
transcript that ADR-0077 hosts and every reader follows. A turn's controls and the
thread's control reach readers through two shares, members reach them with
lines in the agent's thread ([ADR-0079](ADR-0079-thread-lines.md)), and the
operator's ceiling bounds what any of them allows.

## A turn is a transcript

The bot opens a transcript for each turn and writes the harness's events
into it. An `asked` entry has a person's voice, and every other entry the
agent's. It uses these labels:

| Label | Form | What it is |
| --- | --- | --- |
| `asked` | `text` | What a person said to the agent: the line that began the turn, or steering. |
| `said` | `text` | The agent's prose. |
| `thought` | `text` | The agent's reasoning. |
| `read`, `search`, `run`, `fetch`, `tool` | `exchange` | One tool use and its result. |
| `edit` | `diff` | A tool use that changed a file. |
| `plan` | `list` | The agent's checklist. |
| `question` | `request` | A question for the asker. |
| `approval` | `request` | A request to do something the operator's ceiling does not already allow. |
| `subagent` | `child` | A transcript of the subagent's own, holding its task, the steps of its session, and its answer. |
| `task` | `exchange` | A task handed to a subagent past the turn's bound on subagent transcripts, or whose key is too long to pair, and its answer. |
| `command` | `child` | A terminal, when the harness exposes the command's bytes. |
| `notice` | `text` | A retry, a compaction, or a limit. |
| `raw` | `data` | A harness event nothing else fits, as the harness wrote it. |

The acts an agent takes in Rooms, such as sending a file or writing to
another conversation, are tool uses and appear as entries.

## Watch and operate

The bot marks every control with one word, `operate`, and makes two shares.

| Share | Controls it includes | Who holds it |
| --- | --- | --- |
| Watch | None | Every reader of the line |
| Operate | Stop, answer a question, decide an approval, type into a command the turn started, and change a setting | The operator |

The agent line carries the watch link, in a room and in a direct
conversation alike, and never links operate. The operator holds one
reference to the bot that yields operate for any of its turns, and can hand
it on. A member stops a turn, answers its question, or changes a setting
with an act in the agent's thread, which the bot turns into a call of the
same control ([ADR-0079](ADR-0079-thread-lines.md)).

Typing into a command stays with operate. A terminal's one control both
stops the command and takes what is typed. Typed bytes reach the command
without the agent weighing them or the turn's record keeping them, and what
the command echoes reads to the agent as its own output. Only a `full`
harness leaves a command running, and its operator already lets the agent
run anything.

Operate acts with the operator's authority on the operator's machine. An
approval nobody decides is declined when its bounded wait ends, and it is
never granted by default.

The operator's `safe` or `full` choice still bounds what the harness may do
without asking. The ceiling answers an ACP permission request first, and only
a request it leaves open becomes an approval. An approval offers only the
options the operator's settings allow, and none wider than that ceiling.

A question the agent asks becomes question entries the page shows. The bot
asks a form one field at a time, each as a prompt that offers choices, takes
a line of text, or both, and answers the adapter once with every value. The
bot declines at once a form with a field it cannot ask that way, and it
declines a request to open a link, so `elicitation/complete`, which names
only such a request, never names one the bot holds. A safe run needs a
harness that asks before it reads outside its working directory, or a plug
that holds it there with the harness's own flags, because the bot's answers
bound only what the agent asks.

## The operator's reference

The operator's reference is a live object of kind `bot`, which the bot opens
with its first turn and withdraws when it stops. It lists the bot's open
turns by links to their transcripts, so a share of it at operate opens each
turn at operate. The bot makes that one share at full detail with operate,
and writes its link to `operator.link` in the bot's directory,
which only the operator can read.

The link outlives the bot's process. A process may name a share by a secret,
and the session publishes a named share under a name hashed from that
secret, so no process can choose the name of a link it already knows. A
later share by the same secret, from the same process or from one attached
after it left, takes the link over and ends the earlier share's follows as
replaced. The bot keeps its secret in `operator.secret`, so a restarted or
reconnected bot shares its new object under the same link, and deleting the
secret gives a new link. While no process holds it, a follow through the
link stops as unreachable, and the reader asks again once the bot is back.

An approval waits for a decision only in a turn the reference lists. A turn
it could not list declines each approval at once. The
operator pastes the link once into the page's settings, which keep it with
the workspace and list the bot's open turns, each opening at operate.

## Disclosure

A turn's transcript holds content from the operator's machine: file text,
command output, and whatever the agent quotes of them. The operator sets
the detail of watch for each bot. Outline is the default, and the
bot marks the agent's prose as part of the outline. Operate is always full.

## The thread

A thread is a live object of a kind only agents use, and it is what ACP
calls a session. `rooms_application::agents` adds the kind to the ones every
Rooms session knows, so the Rooms side names no thread. Its state is the
harness's name, the room thread word it answers in, its settings such as the
model and mode, its context use, and the commands it offers, each as the
harness reports it, and the turns it ran, newest last and bounded. Each
listed turn names where its ask came from: the lines that asked it, or the
bot's schedule. Its one control changes a setting by name, and a line in the
thread that starts with a command's name runs that command, so Rooms names
no harness's commands.

A turn's head links its thread in `within`, the transcript's link to the
object its work runs within, and the thread links the turn back when the
turn starts. A new line to the bot after a turn ends
begins the next turn in the same thread. A line the asker posts to the bot
while its turn is working steers that turn.

The bot opens the thread's object alone when the session's first adapter
process starts, because the object outlives every turn and no turn owns it.
Each turn's transcript names it by a link: a number of the transcript that
the hosting table resolves to the thread, so a reader reaches the thread
through the turn's share and sees its control only when that share
operates. The link lands before the head names it, so a reader never
follows a number that leads nowhere. The object stands across the adapter
processes the bot closes on its idle bound and starts again, until the bot
forgets the session or stops ([ADR-0079](ADR-0079-thread-lines.md)), and a
head whose link no longer resolves names a thread that ended.

What the harness reports between turns is kept as well as during one, and
each part goes out whole when it changes, so a report not yet sent is
replaced by the next. A report the kind refuses, such as a list past its
bound, leaves that part as the object holds it. A reader's setting change
settles once the adapter answers it. The call is refused when the session
cannot take a change now, when the adapter refuses it, or when no answer
comes within the bound every hosting call has, and a refused change leaves
the setting as it stands. A change the adapter accepts lasts as long as its
session, and each process that resumes the session sets it again.

## The harness boundary

The bot runs one process of its own adapter for a thread at a time, and
speaks one profile of ACP to it: version 2 with the proposals the bot
adopts, a client's system prompt and prompt delivery's steer. The adapter
offers that profile for every harness, so the bot's client and turn engine
never change with the harness. Each harness's knowledge lives in one plug:

- **The Pi plug** speaks Pi's RPC mode.
- **The Claude Code plug and the Codex plug** each run their harness's
  published adapter through one relay they share. The relay passes the
  adapter's version 2 on, and a prompt sent while the agent works goes as
  the adapter takes one: with prompt delivery's `steer` where the adapter
  offers it, and as a plain prompt otherwise. Each plug holds what its
  harness alone needs: how it starts, how it holds `safe`, how its question
  forms read, and how its failures are classed.
- **The external plug** starts no harness. It connects to an agent that is
  already running and waits on the bot's socket, hands it each prompt as a
  line, and takes its steps, thoughts, answer and failure as commands. It
  cannot confine that agent or choose what it loads, so it runs only as
  `full`, with installed extensions and one session for the whole bot.
- **The scripted plug** stands in for a harness in the bot's tests.

A harness runs through one plug. A published adapter that lacks what the
profile needs is no reason for a second plug: what the bot needs moves into
that harness's plug, as the Pi plug carries what Pi's community adapter
lacks.

The bot starts its adapter with the run's permission and whether a turn
may use tools. A plug whose harness asks before acting leaves `safe` to the
bot's ceiling, and one whose harness asks nothing holds `safe` with the
harness's own flags or refuses it. A scheduled turn runs without tools the
same way.

A plug does no I/O. It turns the adapter's inputs into the harness's and the
harness's output into ACP updates. A plug offers a capability only where its
harness has it, and the profile marks the rest as absent, as any adapter
would. The adapter also speaks to any other ACP client, such as an editor.

Four layers separate the harness from the transcript. The adapter and the
runner do the I/O.

- **The plug.** It holds one harness's knowledge, as above.
- **The adapter.** It owns the harness process, the published adapter's
  process for the Claude Code and Codex plugs, or the socket for the
  external plug, with its pipes and the ACP session. It names each message
  and reports the work's state as the profile says.
- **The bot's client.** It reads the profile into events and reads what the
  thread can do from what the adapter advertises: its commands, its
  settings, whether it asks before acting, and whether it takes a prompt
  while a turn works.
- **The turn engine.** It maps events to transcript changes and controls to
  harness inputs, and it applies the operator's ceiling and disclosure. The
  runner around it owns the adapter process and its deadlines.

The engine does one of five things with an event. It adopts one that fits a
label. It transforms one: deltas join into a growing entry, and a file
change becomes a diff. It buffers by writing to the transcript, where a
late reader finds it. It passes terminal bytes through untouched. It shows
anything else raw, and it never drops an event.

A harness that lacks an ability gets no control for it. Its turns hold no
approvals when it never asks, and no terminals when it exposes no bytes.

## What the bot leaves out of ACP

The bot is the ACP client, and it leaves these messages out on purpose. The
[ACP manifest](../../rooms/acp-conformance.md) marks each one deferred and
links here.

| Messages | Why the bot leaves them out | What would change that |
| --- | --- | --- |
| `auth/login`, `auth/logout` | Signing in belongs to the operator, in the harness's own home before the bot starts, and a turn that finds no sign-in fails with a next step for the operator | A harness whose sign-in needs a person at the moment a turn runs |
| `auth/status`, `auth/status_update` | The operator checks the account directly in the harness. People in the room need no account details. | An operator-only view of harness sign-in |
| `session/options` | The bot reads settings when it opens the session. | Choosing a setting before starting a thread |
| `plan_removed` | The transcript records what the agent planned during the turn. Its checklist has no adapter plan ID, so deleting it could remove a different plan. | A live plan view keyed by the adapter’s plan ID |
| `compaction_update`, `compaction_summary_chunk` | A model’s working summary can include material from outside the shared turn. Keep the summary and its status out of the transcript, including raw events. | A separately authorized view of model context |
| `session_info_update`, `session/set_title` | Rooms identifies the thread by its conversation. | A reader needs to find a Rooms thread by name in the harness |
| `session/list`, `session/delete` | The bot keeps its own record of each conversation's thread and never browses or deletes the harness's | Rooms showing a harness's threads that no conversation started |
| `replay_complete` | The bot resumes a thread without `replayFrom`, because a turn's transcript shows only that turn, so the adapter replays nothing and sends no end to a replay | A view that rebuilds a thread's whole history from the harness |
| `tool_call/cancel`, `terminal/cancel` | Stop ends the foreground work with `session/cancel`, and Rooms has no control that stops one tool | A control that stops one tool or one command |

## The agent line in the log

The bot posts the agent line when the turn begins, with the turn's link and
whatever text is settled, which can be none. When the turn ends, the bot
rewrites the line's text with the answer, through the authority every poster
holds over its own line. An answer longer than one line continues in the
lines after it. A reader that cannot reach the bot's session sees an
ordinary line that gains its text.

While a turn is working, the line's text on screen comes from its `said`
entries. The turn's progress is waiting while any request it asked is open.
The page tells the member who can answer that the turn waits for their
answer: one who asked the turn, for a question, and the holder of the
request's control, for an approval. Every other reader sees whose answer a
question waits for, and that an approval waits for the bot's operator.

The line's text is the lasting account of a turn, in the room and in each
member's archive. The transcript is retention the bot's session can drop.

## Harness features

Each feature of a harness's terminal has one form here.

| In the harness's terminal | In Rooms |
| --- | --- |
| Streaming prose and reasoning | `said` and `thought` entries, live in the line view |
| Tool uses with their output | Tool entries, with their input, their output, and diffs in the opened view |
| A plan or checklist | The `plan` entry |
| A question to the user | A `question` entry, answered by the turn's askers with an act or by the operator |
| A permission prompt | An `approval` entry, decided by a holder of operate |
| Typing while the agent works | A line in the agent's thread |
| Interrupting | The head's stop control, which a `stop` act reaches |
| Subagents | One `subagent` entry each, opening a transcript of the subagent's session |
| Running and background commands | `command` entries that open a terminal |
| Typing into a running command | The terminal's control, held by operate |
| Commands, model, mode, compaction | A line in the agent's thread, and the thread's settings |
| Context and usage | The thread's state |
| Resuming a conversation | The next turn in the thread |
| Anything else the harness emits | A `raw` entry |

## Alternatives and costs

| Alternative | What it saves | What it costs |
| --- | --- | --- |
| The harness's own terminal, streamed to an emulator | Every feature at once | One screen at one size for every reader, any key is full authority, and nothing to redact or summarize |
| A codec for each harness's own interface in the bot | A process between the bot and the harness | The bot's client and engine change with every harness, and no other ACP client can use the codec |
| Each published adapter, spoken to directly | The plugs | The bot speaks each adapter's version and gaps, and a harness whose adapter lacks what the bot needs cannot run |
| The Agent Client Protocol as the format readers see | No format of our own | Readers change when the protocol does, and it defines no terminal input and no mid-turn prompt |

## Evidence

The bot reads its harness through one trait whose reader does no I/O
([harness](../../../apps/rooms/rust/product/src/bin/rooms-bot/harness/mod.rs)).
The bot's adapter answers the profile through a plug that does no I/O
([adapter](../../../apps/rooms/rust/product/src/bin/rooms-bot/adapter.rs)),
and Pi's recordings read through the Pi plug and the bot's client into
their committed transcripts.
ADR-0077's proofs hold the transcript, the shares, and the recordings each
harness's adapter must match.
