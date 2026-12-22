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
      --harness external --permission full --extensions installed \
      --session-scope bot --deadline 1800 --link -
```

The bot starts no agent here, so `serve` takes one value for each
setting that would shape one. `--extensions installed` says the agent
keeps the tools it already has. `--session-scope bot` says one agent
answers every room and DM, and tells it to keep them apart. `--model` is
refused, because the agent chose its own.

Once you see `ROOMS-BOT-SERVING external`, ask `@helper What should we
test first?` in the room. The example gives the agent 30 minutes to
notice the request and finish. Reminders still post, but
[scheduled tasks](bot.md#reminders-and-scheduled-tasks) need a fresh
agent session.

Before you rely on the bot, set the commands that
[report an agent that stopped](#when-the-agent-stops-without-answering).

## Answer a turn

A turn is one request and the work that answers it. Read the JSON lines
from `attend`. A `prompt` carries the request in `text`, and the first
prompt in a session also carries the bot’s `instructions`.

Save the prompt’s `id` as `turn_id`. A follow-up with `joins: true`
belongs to the same turn and carries a new `id`. Answer with the latest
one, so the bot knows you read the follow-up.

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

Each thought shows as its own entry. Everyone reading the card sees each
step’s title and the first line of each thought, so keep private details
out of both. A very long thought continues in another entry, which shows
a line of its own. Start the bot with
[`--watch-detail full`](bot.md#choosing-the-agent-and-its-permission) to show them the rest
of the text.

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
ends. In Claude Code, that is the `Stop` hook. The command needs no ID,
and it succeeds when there is nothing to fail. It fails each open turn
the agent has begun, which means the agent sent a command with its ID,
along with any follow-up that joined that turn. A turn the agent has
not begun is left alone, because its prompt may not have reached the
agent yet. So have the agent send a thought as soon as it reads a prompt.

Run the hook only in the session that attends. Any other agent session
that runs it fails the turns this one is working on.

```sh
glowcap apps rooms bot fail --dir "$HOME/.rooms/helper-bot" --unbegun
```

Set this form as the command that runs when the agent’s turn fails with
an error. In Claude Code, that is the `StopFailure` hook. An error can
stop the agent while it reads a prompt, before it shows anything, so
`--unbegun` also fails a turn the agent has not begun.

The bot then sends the request once more with the time that is left,
[as for any agent that stopped](bot.md#when-something-goes-wrong).
After a second failure it posts that it could not answer. `--text`
records why in `bot.log`, and the conversation never sees it. With
`--kind sign-in` the log keeps no text, because those words can hold a
credential.

When the agent knows why it failed, `--kind` says so. It takes `sign-in`,
`usage-limit`, `declined`, `outage`, or `crash`, the same
[kinds of failure](bot.md#when-something-goes-wrong) as any other agent.
`status` gives that kind’s next step. Only a crash or an outage is asked
again before the bot posts the failure, so a usage limit is not sent the
same request twice. In Claude Code, the `StopFailure` hook’s input names the
error in its `error` field: map `rate_limit` and `billing_error` to
`usage-limit`, `authentication_failed` to `sign-in`, `server_error` to
`outage`, and `invalid_request` to `declined`. Leave `--kind` out for
any other error, which counts as a crash.

Some stops run no command: an agent you interrupt by hand, or one that
dies while `attend` writes to a file and lives on. That turn waits for
the reply deadline, so keep `--deadline` no longer than a person should
wait.

When the bot gives up on a turn at the deadline, or the bot itself
stops, `attend` writes a `stop` line for that turn, as it does when a
person stops it.

## When a command fails

Each failure names its class.

| Class | What happened | What to do |
| --- | --- | --- |
| `closed` | The turn was stopped, timed out, failed, or already answered, or it began before `attend` or the bot last started. Nothing was sent. | Drop the work for that ID. |
| `invalid` | The command can’t be taken as written. Nothing was sent. | Correct it while the turn is open. |
| `busy` | `attend` had no room for the connection. Nothing was sent. | Run the command again. |
| `not-ready` | Nothing attends this bot directory. Nothing was sent. `bot fail` succeeds instead if an agent attended here before. | Restart `attend`, or correct `--dir`. |
| `uncertain` | No result came back, so the bot may have taken the command. | Send an answer again. It can’t post twice, and `closed` then means the turn is finished. A repeated step or thought may show twice. Run `bot fail` again without `--unbegun`, so that it leaves the bot’s next try alone. A turn the agent had not begun then waits for the deadline. |

Any other class is a failure on this machine, and its message names the cause.

Only one agent can attend a bot at a time. Keep its directory private.
Anyone who can connect to the socket can prompt the agent and answer
as the bot.

An `error` line reports a connection problem while `attend`
keeps running. `attend` exits when nothing reads its output anymore,
and each open turn fails then. Unless it was killed, its last line on
standard error says why. Restart it and ask the sender to repeat any request that failed.
Keep the bot directory’s path short, because the socket inside it must
fit the host’s Unix socket path limit.
