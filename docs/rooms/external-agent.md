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
notice the request and finish, and a card waits that long for an agent
that [stops without answering](#when-the-agent-stops-without-answering). Reminders still post, but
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

People watching the card see each step. To show the agent’s reasoning
between steps, send a thought.

```sh
printf '%s' 'The log names one test, so I will start there.' \
  | glowcap apps rooms bot thought --dir "$HOME/.rooms/helper-bot" \
      --id "$turn_id" --text -
```

## When the agent stops without answering

The bot can’t see inside a running agent. An agent that hits an error,
or ends its own turn without an answer, leaves the card waiting until
the reply deadline. `bot fail` ends that wait.

```sh
glowcap apps rooms bot fail --dir "$HOME/.rooms/helper-bot"
```

It fails the turn that is open, and does nothing when none is. It needs
no ID, so the agent can run it every time it stops. Most coding agents
can run a command when a turn ends or fails, and that is the place for
it. Add `--text` to say why.

The bot then sends the request once more, as it does for any agent that
stopped. A second failure ends the turn, and the bot tells the
conversation it could not answer. Keep `--deadline` short enough that a
person is not left waiting if the agent never runs `bot fail`.

For other actions such as `bot send`, pass the prompt’s `env` entries
as environment variables to that process. Use the turn token in the
current prompt’s `text` for `--turn`. Keep the token and environment private.
Never evaluate a prompt or its environment as shell code.

## When a command fails

Each failure names its class.

| Class | What happened | What to do |
| --- | --- | --- |
| `closed` | The turn was stopped, timed out, already answered, or began before `attend` last started. Nothing was sent. | Drop the work for that ID. |
| `invalid` | The command can’t be taken as written. Nothing was sent. | Correct it while the turn is open. |
| `busy` | `attend` had no room for the connection. Nothing was sent. | Run the command again. |
| `not-ready` | Nothing attends this bot directory. Nothing was sent. | Restart `attend`. |
| `uncertain` | No result came back, so the bot may have taken the command. | Send an answer again. It can’t post twice, and `closed` then means the turn is finished. A repeated step may show twice. |

Any other class is a failure on this machine, and its message names the cause.

Only one agent can attend a bot at a time. Keep its directory private.
Anyone who can connect to the socket can prompt the agent and answer
as the bot.

An `error` line reports a connection problem while `attend`
keeps running. If `attend` exits, its last line on standard error says
why. Restart it and ask the sender to repeat any request that failed.
Keep the bot directory’s path short, because the socket inside it must
fit the host’s Unix socket path limit.
