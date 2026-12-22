---
type: static
description: Answer for a Rooms bot from a coding agent that is already running, with the lines it reads and the commands it replies with.
audience: human
sources:
  - resource: /apps/rooms/rust/product/src/bin/rooms-bot/adapter/external.rs
  - resource: /apps/rooms/rust/product/src/bin/rooms-bot/adapter/external/
  - resource: /cli/app/rooms/bot_commands.zig
---

# Answering for a Rooms bot

If you’re already working on a release with a coding agent, you can let
that same agent answer questions in Rooms. Start `bot attend` in the
agent’s terminal and keep it running. When somebody mentions the bot or
sends it a DM, the agent gets the request in its current session. People
in Rooms can follow the work on a card and press **Stop**.

**Choose who can reach the bot before you connect it.** The agent keeps
its existing tools and context across conversations. Rooms can’t sandbox
a running agent, so this setup requires `--permission full`. Use separate
agents and bot directories for conversations that must stay apart. Room
messages don’t grant permission to share files or run commands.

## Connect an agent

Start the member session from the [first run guide](bot.md#first-run).
Stop after `session start`. In the coding agent, run

```sh
glowcap apps rooms bot attend --dir "$HOME/.rooms/helper-bot"
```

Wait for `{"kind":"attending"}`. In another terminal under the same
account, give the bot access to the session and start it.

```sh
glowcap apps rooms session access issue \
  --dir "$HOME/.rooms/helper" --label bot --rights collaborator \
  | glowcap apps rooms bot serve --dir "$HOME/.rooms/helper-bot" \
      --harness external --permission full --session-scope bot \
      --deadline 1800 --link -
```

Once you see `ROOMS-BOT-SERVING external`, ask `@helper What should we
test first?` in the room. The example gives the agent 30 minutes to
notice the request and finish. Reminders still post, but
[scheduled tasks](bot.md#reminders-and-scheduled-tasks) need a fresh
agent session.

## Answer a turn

Read the JSON lines from `attend`. A `prompt` carries the request in
`text`. The first prompt in a session also carries the bot’s
`instructions`. Save the prompt’s `id` as `turn_id`. A follow-up with
`joins: true` belongs to the same turn and carries a new `id`. Answer
with the latest one, so the bot knows you read the follow-up.

```sh
glowcap apps rooms bot step --dir "$HOME/.rooms/helper-bot" \
  --id "$turn_id" --title 'Read the release plan' --text 'Three checks remain.'
printf '%s' 'Test the handshake first.' | glowcap apps rooms bot answer \
  --dir "$HOME/.rooms/helper-bot" --id "$turn_id" --text -
```

The answer goes back to the conversation that asked. To end the turn
[without posting](bot.md#when-the-agent-has-nothing-to-add), answer
`[[no reply]]`. If a `stop` arrives, stop work on that ID. The turn
has already ended.

To show the agent’s reasoning between steps, send a thought.

```sh
printf '%s' 'The log names one test, so I will start there.' \
  | glowcap apps rooms bot thought --dir "$HOME/.rooms/helper-bot" \
      --id "$turn_id" --text -
```

Everyone reading the card sees each step’s title. Start the bot with
[`--watch-detail full`](bot.md#choosing-the-agent-and-its-permission) to show them the text of
steps and thoughts as well.

For other actions such as `bot send`, pass the prompt’s `env` entries
as environment variables to that process. Use the turn token in the
current prompt’s `text` for `--turn`. Keep the token and environment private.
Never evaluate a prompt or its environment as shell code.

## When the agent stops without answering

The bot can’t see inside a running agent. An agent that hits an error,
or ends its own turn without an answer, leaves the card waiting until
the reply deadline. `bot fail` ends that wait.

```sh
glowcap apps rooms bot fail --dir "$HOME/.rooms/helper-bot"
```

Set it as the command your coding agent runs whenever its own turn
ends, and whenever one fails with an error. Many agents call these
hooks. The command needs no ID. It fails each open turn the agent has
begun, which means the agent sent a step or a thought for it. A request
the agent has not read yet is left alone, and so is an answered one.
So have the agent send a thought as soon as it reads a prompt.

The bot then sends the request once more with the time that is left,
[as for any agent that stopped](bot.md#when-something-goes-wrong).
After a second failure it posts that it could not answer. `--text`
records why in `bot.log`, and the conversation never sees it.

A turn the agent never began still waits for the reply deadline, so
keep `--deadline` no longer than a person should wait.

## When a command fails

Each failure names its class.

| Class | What happened | What to do |
| --- | --- | --- |
| `closed` | The turn was stopped, timed out, already answered, or began before `attend` or the bot last started. Nothing was sent. | Drop the work for that ID. |
| `invalid` | The command can’t be taken as written. Nothing was sent. | Correct it while the turn is open. |
| `busy` | `attend` had no room for the connection. Nothing was sent. | Run the command again. |
| `not-ready` | Nothing attends this bot directory. Nothing was sent. `bot fail` reports this only where nothing ever attended. | Restart `attend`, or correct `--dir`. |
| `uncertain` | No result came back, so the bot may have taken the command. | Send an answer or a failure again. An answer can’t post twice, and `closed` then means the turn is finished. A repeated step or thought may show twice. |

Any other class is a failure on this machine, and its message names the cause.

Only one agent can attend a bot at a time. Keep its directory private.
Anyone who can connect to the socket can prompt the agent and answer
as the bot.

An `error` line reports a connection problem while `attend`
keeps running. `attend` exits when nothing reads its output anymore,
and each open turn fails then. If `attend` exits, its last line on
standard error says why. Restart it and ask the sender to repeat any request that failed.
Keep the bot directory’s path short, because the socket inside it must
fit the host’s Unix socket path limit.
