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

For Claude Code and Codex, the bot starts a harness process for each run
and resumes the conversation's thread by passing the harness its id. Each
has its own driver in the bot: Claude Code through its streaming JSON
output, and Codex through its JSON output. Each driver turns that harness's
output into the steps a turn's card shows, and holds the harness to the
operator's `safe` or `full` choice with that harness's own flags. A run of
Claude Code takes what its asker says while it works, and a run of Codex
reads its prompt alone.

`--harness pi` runs a turn through the bot's own adapter,
`rooms-bot adapter pi`, which speaks the profile the bot's version 2
client speaks and runs Pi's RPC mode through the Pi plug. Any ACP client
can run the adapter. Pi's scheduled turn still runs Pi's JSON mode
without tools.

Beside those drivers, `--harness claude-acp` or `codex-acp` runs a turn
through the bot's own adapter too, `rooms-bot adapter claude` or
`rooms-bot adapter codex`, whose ACP plug relays that harness's published
ACP adapter. The plug hands that adapter the bot's instructions and the
Rooms tools as an MCP server, and passes on its updates, state, and
requests, so a bot in bot session scope keeps one shared process with it.
Such a bot needs `--permission full`, because each of these agents reads
outside its working directory without asking, and the bot's answers bound
only what it asks.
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
to the agent with a line in its thread, from the session's composer.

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
mode, and the ACP plug speaks a published adapter, which Claude Code and
Codex run through, and carries what the adapter lacks up to the profile.
Each harness's knowledge lives in its plug: the Pi driver's in the Pi plug,
and the Claude Code and Codex drivers' in the ACP plug. The version 2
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
words while it works: the Pi plug through Pi's own steering, and the ACP
plug by sending the adapter a plain prompt. Step 1's recordings hold what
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
2. **The ACP client.** Threads across turns, Stop, closing, and a halt
   that cancels the turn's work are done, and the bot's process tests run
   on the stand-in ACP agent, apart from the few that test what only a
   driver does.
3. **Permissions and questions.** The ceiling answers a permission
   request first, and a request it leaves open becomes an approval whose
   control carries the operator's word. A
   question in a form the page shows becomes a question that the turn's
   askers answer by an act, and the operator answers either one through
   the bot's reference.
   An unanswered request is declined when its wait ends, Stop cancels it,
   and `$/cancel_request` withdraws it. The bot shares one reference by a
   secret it keeps, which lists each open turn at operate, and writes its
   link to `operator.link` for the operator to add under Settings, where
   the workspace keeps it as a bot row of its own. A `safe` run
   stays refused for the published adapters until one asks before it reads
   outside its working directory.
4. **The thread kind.** A live object holds the thread's harness, its
   settings, its context use, and its commands, and each turn's head links
   it. The page draws it as the dialog's head and foot. A setting changes
   through `session/set_config_option`, and the ADR defers
   `session/set_mode`, so a mode an adapter offers only that way does not
   show. The object, its link from each head, its reports, a setting change
   that settles with the adapter's answer, and the dialog's head and foot
   are done.
5. **The composer.** The session's own view has a composer. What it sends
   is a line in the agent's thread, which steers its sender's working turn
   or asks for a turn of its own, and a setting such as the model is a menu
   in the session's head that changes it by name with a `set` act. Both are
   done. The composer offers the agent's reported commands as you type `/`.
6. **The bot's adapter and the Pi plug.** The bot runs its own adapter
   as a process per thread, in the profile its version 2 client speaks.
   The Pi plug takes the Pi driver's codec and adds what the profile
   carries: the system prompt, steering, the model and thinking settings,
   the command list, context use, and an extension's dialogs as questions.
   `--harness pi` runs a turn through it, and Pi's scheduled turn keeps
   the driver's run without tools until step 8. A use of the subagent tool
   of Pi's extension hands each task to a child session, which the client
   reads as the turn's subagent and whose own updates it does not read yet.
   All of it is done.
7. **Version 2 only.** Claude Code's and Codex's published adapters speak
   version 2, so the version 1 client, its profile, `claude-acp-next`, and
   `pi-acp` are gone, and the version 2 client is the bot's only client.
   The client steers work under way only by the prompt delivery an adapter
   offers. All of it is done.
8. **What only the drivers do.** `claude-acp` and `codex-acp` run through
   the ACP plug, which relays a published adapter, hands it the client's
   capabilities and MCP servers, and sends words for work under way as a
   plain prompt where that adapter offers no prompt delivery. The bot's
   adapter names the origin of each piece of work for every plug, so either
   harness keeps one shared process in bot session scope, and all of that
   is done. What remains is what only the drivers do: Claude Code's and
   Codex's drivers hold a `safe` run with the agent's own flags, and Claude
   Code's and Pi's drivers run a scheduled turn without tools. Each of
   those moves into the harness's plug through whatever its published
   adapter accepts, and the stand-in harness and the stand-in ACP agent
   move into the scripted plug. Step 9 follows once those land.
9. **One way.** A harness name moves from its driver to its plug once the
   plug does everything the driver does, `safe` and scheduled turns
   included, as step 1's recordings show. Each harness then has one name
   and one plug, so `claude-acp` and `codex-acp` go as names. The agents'
   image installs a published adapter beside its agent for the ACP plug,
   and the bot guide, the deployment guide, and the changelog say how.

## Parallel work

The plan splits into two lanes.

- **Bot.** Steps 1, 2, 3, and 6 to 9. It owns the bot's harness code, its turn
  engine, its process tests, the bot image, and the bot guide.
- **Kinds and page.** Steps 4 and 5. Step 4 starts once step 2 lands in
  `dev`. It owns the application's live kinds, the page's live components,
  and the page's text catalog.

The roadmap item, the shipped inventory, and this plan are edited by
whichever lane lands a step. The browser metadata is regenerated after a
sync and never merged by hand.

## Questions for you

None open.

## Where the code is

- Harness drivers: `apps/rooms/rust/product/src/bin/rooms-bot/harness/`
  (`claude.rs`, `codex.rs`, `pi.rs`, `fake.rs`, `step.rs`).
- The turn runner and its process: `apps/rooms/rust/product/src/bin/rooms-bot/runner.rs`
  and `runner/`, with `runner/thread.rs` holding an adapter process across
  turns.
- The bot's adapter: `apps/rooms/rust/product/src/bin/rooms-bot/adapter/`
  (`agent.rs` for the profile's session, `io.rs` for the processes,
  `agent/origins.rs` for which prompt each piece of work came from,
  `plug.rs` for what a plug does, `pi.rs` with `pi/records.rs` for the
  Pi plug, and `published.rs` with `published/echoes.rs` for the ACP plug),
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
