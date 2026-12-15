# Agent threads in Rooms

Status: active plan.
Delete this plan when its last step lands and its
[roadmap item](../roadmap.md#what-starts-next) closes.

## What this is for

A Rooms bot keeps one thread for each conversation: the harness's memory of
everything said there. A person can reach that thread only by posting a line
and waiting for the answer. They cannot run the agent's own commands, such
as compacting its context or changing its model, and they cannot see what
the agent offers. The bot also speaks three harnesses in three private
dialects, so every harness release can break it.

This plan makes a bot conversation's dialog the thread itself. The dialog
shows the thread's turns, its model and mode, and how full its context is.
It has a composer that sends straight to the agent, with autocomplete for
the slash commands the agent offers. The bot learns all of that from the
harness through one shared protocol, so Rooms names no harness's commands
and keeps no harness's dialect. The plan also puts every harness behind
the bot's own ACP adapter, so a harness runs with everything the bot needs
whether or not its published adapter offers it.

## Where things stand

Every harness runs a turn through the bot's own adapter,
`rooms-bot adapter claude`, `codex`, or `pi`, which speaks the profile the
bot's version 2 client speaks. Any ACP client can run the adapter. The Pi
plug runs Pi's RPC mode. The Claude Code plug and the Codex plug each run
their agent's published ACP adapter through one relay they share, and each
names its program, the mode a session opens in, and the options that
adapter takes.

The relay hands the published adapter the bot's instructions and the Rooms
tools as an MCP server, and passes on its updates, state, and requests, so
a bot in bot session scope keeps one shared process with it. Claude Code
holds a `safe` run with permission rules it takes through the session's
options, and Codex and Pi need `--permission full`. A scheduled check-in of
Claude Code or Pi opens a fresh session through the same adapter, with no
tools, no saved session, and the bot's instructions in place of the
agent's own. Codex runs no check-in, because its adapter cannot replace
Codex's instructions or drop its tools.
The [ACP manifest](../rooms/acp-conformance.md) records each message
the client speaks.

One adapter process holds each conversation's thread across turns. Stop,
and a halt when the bot's access stops working, cancel the turn's work
with `session/cancel` and keep the process. The bot closes the
session with `session/close` when it lets the process go: at shutdown, after
the thread waits idle past a bound, or when too many threads wait. A process
that ended takes no next turn, so the next turn starts one that resumes the
session. Words said while the agent works steer it where the adapter offers
prompt delivery, and otherwise wait for the next prompt of the same turn.

A permission request reaches the bot's ceiling, which allows it for a
`full` bot. A request the ceiling leaves open waits as an approval for the
operator, who reaches every open turn through the bot's operator link. A
question the agent asks waits in the turn's card for whoever asked the
turn, who answers it by an act in the agent's thread.

A turn's card shows one turn and links the agent's session, which lists
the turns it ran, its settings, and its commands. A member says something
to the agent with a line in its thread, from the session's composer. A
setting changes through `session/set_config_option`, so a mode an adapter
offers only through `session/set_mode` does not show.

Pi's subagent tool hands each task to a child session. The client reads the
child as the turn's subagent and does not read the child's own updates.

The [Agent Client Protocol](https://agentclientprotocol.com) (ACP) is an
open protocol between an editor and a coding agent. The agent runs as a
child process and both sides speak JSON-RPC. The editor starts or reloads
what ACP calls a session, sends prompts, and cancels a turn. The agent
streams the turn: its message, its reasoning, each tool call, its plan, and
its context use. It lists its slash commands and its settings, such as the
model, and the editor changes a setting by name. The agent asks before an
action that needs permission, with the options to choose from.

An adapter is a small program that speaks ACP on one side and a harness on
the other. Claude Code and Codex have adapters published by the protocol's
own organization, and both speak version 2. Pi has none of its own, so the
bot's adapter runs Pi through the Pi plug.

## The decision

[ADR-0078](../decisions/adr/ADR-0078-agent-threads.md) records it. The bot
speaks ACP to its own adapter, which plugs in each harness, and keeps one
adapter process for each conversation's thread. The thread becomes a live
object the dialog follows.

The adapter speaks one profile: ACP version 2 with the proposals the bot
adopts. Behind it, a plug speaks one harness. The Pi plug speaks Pi's RPC
mode. The Claude Code plug and the Codex plug each run a published adapter
through one relay they share, which carries what that adapter lacks up to
the profile. Each harness's knowledge lives in its plug. The version 2
client is the bot's one client.

ACP runs only between the bot and its adapter, so rooms, the page, and the wire
never see it. A bot shows only what its plug passes on, and the `safe`
ceiling is the bot's answers to permission requests, held by a plug with
its harness's own flags where the harness asks nothing.

ACP itself has no way yet to add to a turn that is working. An open
proposal, [prompt delivery](https://github.com/agentclientprotocol/agent-client-protocol/pull/1261),
lets a prompt say whether it steers the running turn or waits for the next.
The Claude Code and Codex adapters advertise no prompt delivery, and each
steers a plain prompt sent while its agent works into that work. The bot's
adapter offers prompt delivery's `steer` wherever its harness can take
words while it works: the Pi plug through Pi's own steering, and the Claude
Code and Codex plugs by sending the adapter a plain prompt. Step 1's recordings hold what
each published adapter offers.

What the composer sends is a line in the agent's thread that every member
reads, and a setting change is an act posted there, because a command such
as compacting or a model change touches the agent for everyone in the
conversation ([ADR-0079](../decisions/adr/ADR-0079-thread-lines.md)).

## Steps

1. **Recordings.** Each pinned adapter's answer to `initialize`, which
   needs no sign-in, is recorded, and a test holds that the bot opens a
   session from each with its instructions as the system prompt. Next, one recorded exchange for each adapter covers
   starting and reloading a thread, a prompt, a cancelled prompt, more words
   sent while the agent works, the command list, a setting change, and a
   permission request. Those need the agent signed in.
2. **One way.** Each harness has one name and one plug, and the agents'
   image installs each agent's published adapter, as the bot guide, the
   deployment guide, and the changelog say. What remains is the stand-in
   harness: it still reads its prompt alone and answers once outside any
   thread, so the runner keeps a one-shot path that only the process tests
   build. The stand-in moves into the scripted plug, and the one-shot path
   goes with it.

## Questions for you

None open.

## Where the code is

- The bot's harnesses: `apps/rooms/rust/product/src/bin/rooms-bot/harness/`
  (`mod.rs` for the table of names, `own.rs` for every agent run through
  the bot's adapter, `fake.rs` for the stand-in, `step.rs`).
- The turn runner and its process: `apps/rooms/rust/product/src/bin/rooms-bot/runner.rs`
  and `runner/`, with `runner/thread.rs` holding an adapter process across
  turns, and `runner/once.rs` the stand-in's one-shot run.
- The bot's adapter: `apps/rooms/rust/product/src/bin/rooms-bot/adapter/`
  (`agent.rs` for the profile's session, `io.rs` for the processes,
  `agent/origins.rs` for which prompt each piece of work came from,
  `plug.rs` for what a plug does, `pi.rs` with `pi/records.rs` for the
  Pi plug, `claude.rs` and `codex.rs` for those plugs, and `published.rs`
  with `published/` for the relay they share),
  with its process tests in
  `apps/rooms/rust/product/tests/bot_process/adapter.rs`.
- The ACP client: `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/`
  (`v2.rs`, `run.rs` for what one run asks of its adapter, `rpc.rs`,
  `updates.rs`) and its adapter rows in `acp.rs`.
- The adapters' recorded answers: `apps/rooms/rust/product/tests/bot_harness/acp/`.
- The stand-ins: `apps/rooms/rust/product/src/bin/rooms-bot-fake-harness.rs`
  and the ACP agent `rooms-bot-fake-acp.rs` beside it, with the process
  tests in `apps/rooms/rust/product/tests/bot_process/acp.rs`.
- Live kinds: `apps/rooms/rust/application/src/live/` (`kind.rs`,
  `transcript.rs`, `terminal.rs`).
- The page's live views: `apps/rooms/web/ui/live/`.
- The bot image: `apps/rooms/web/deploy/bot.Dockerfile.example`.
- The design: ADR-0078's
  [thread](../decisions/adr/ADR-0078-agent-threads.md#the-thread) and
  [harness boundary](../decisions/adr/ADR-0078-agent-threads.md#the-harness-boundary).
