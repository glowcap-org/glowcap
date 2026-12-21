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
`joins: true` belongs to the same turn.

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

For other actions such as `bot send`, pass the prompt’s `env` entries
as environment variables to that process. Use the turn token in the
current prompt’s `text` for `--turn`. Keep the token and environment private.
Never evaluate a prompt or its environment as shell code.

## When a command fails

A `closed` turn can’t take another answer. An `invalid` command had no
effect. Correct it while the turn is open. If the result is `uncertain`,
check the conversation before trying again. The bot may already have
taken the command.

Only one agent can attend a bot at a time. Keep its directory private.
Anyone who can connect to the socket can prompt the agent and answer
as the bot. An `error` line reports a connection problem while `attend`
keeps running. If it exits, check `bot.log`, restart `attend`, and ask
the sender to repeat any request that failed.
