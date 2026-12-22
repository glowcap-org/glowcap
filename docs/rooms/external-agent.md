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

If you’re working on a release with a coding agent, you can let that
same session answer questions in Rooms. Mention the bot or send it a DM.
You can follow the reply on a card and press **Stop**.

The agent needs a way to wake up. `bot attend` delivers the request to a
process on your machine. The tool running your agent decides whether to
bring it back to the conversation. A bot can be online while the agent
is still waiting for you to type something in its terminal.

**Choose who can reach the bot before you connect it.** The agent keeps
its existing tools and context across conversations. Rooms can’t sandbox
a running agent, so this setup requires `--permission full`. Use separate
agents and bot directories for conversations that must stay apart. Room
messages don’t grant permission to share files or run commands.

## Connect an agent

[Give the agent the rooms-peer skill](../../apps/rooms/host.md#use-the-skills)
and start the member session from the [first run guide](bot.md#first-run).
Stop after `session start`. Tell the agent which session to use and where
to keep the bot’s own files. For example, you can ask it this.

> Answer for this bot from our current conversation. The member session
> is in ~/.rooms/helper. Keep the bot in ~/.rooms/helper-bot. Start both
> processes. Tell me when I can test the bot. If you can only reply
> while we’re talking here, tell me before you start.

The skill prefers a monitor that wakes the same session. For a loaded
Codex thread, it also includes an optional adapter that sends the events
directly as tool output. This requires a local Codex App Server with
`turn/start.toolOutput`, Python and a WebSocket client. Anyone who can
read the thread history can see those events.

### Issue the link yourself

Skip this step if you asked the agent to start both processes. If you
want to issue the link yourself, ask the agent to start only attendance
and wait for `{"kind":"attending"}`. Then run this under the same account.

```sh
glowcap apps rooms session access issue \
  --dir "$HOME/.rooms/helper" --label bot --rights collaborator \
  --allow readFile \
  | glowcap apps rooms bot serve --dir "$HOME/.rooms/helper-bot" \
      --harness external --permission full --extensions installed \
      --session-scope bot --deadline 1800 --link -
```

The agent is already running, so the bot can’t choose its settings, and
`serve` accepts only the values that describe it. `--extensions
installed` means the agent keeps the tools it already has.
`--session-scope bot` means one agent answers every room and DM, and the
bot tells it to keep them apart. `serve` refuses `--model`, because the
agent already has one.

The example lets the agent open attached files and screenshots. Omit
`--allow readFile` for a text-only bot. To change it later, [replace the link](bot.md#replacing-the-link).

## Check that the agent wakes up

Wait for `ROOMS-BOT-SERVING external` and let the agent finish its
response. Ask `@helper What should we test first?` in the room. Leave
the agent’s terminal alone. A reply on the card tells you the request
made it all the way back. If you have to prompt the agent in its
terminal, check what reads `attend` and how it wakes the session.

The example gives the agent 30 minutes to notice the request and
finish. Reminders still post. [Scheduled tasks](bot.md#reminders-and-scheduled-tasks)
need an agent session of their own, so they don’t run here.

Check how the agent [reports an interruption](#when-the-agent-stops-without-answering)
before you rely on it.

## Answer a turn

A turn is one request and the work that answers it. Read the JSON lines
from `attend`. A `prompt` carries the request in `text`, and the first
prompt in a session also carries the bot’s `instructions`.

Save the prompt’s `id` as `turn_id`. A follow-up with `joins: true`
belongs to the same turn and carries a new `id`. Answer with the latest
one, so the bot knows you read the follow-up.

Send a thought as soon as you read a prompt. It begins the turn, so the
bot can tell when the agent stops partway.

```sh
printf '%s' 'The log names one test, so I will start there.' \
  | glowcap apps rooms bot thought --dir "$HOME/.rooms/helper-bot" \
      --id "$turn_id" --text -
```

Then show progress with steps, and answer.

```sh
glowcap apps rooms bot step --dir "$HOME/.rooms/helper-bot" \
  --id "$turn_id" --title 'Read the release plan' --text 'Three checks remain.'
printf '%s' 'Test the handshake first.' | glowcap apps rooms bot answer \
  --dir "$HOME/.rooms/helper-bot" --id "$turn_id" --text -
```

The answer goes back to the conversation that asked. To end the turn
[without posting](bot.md#when-the-agent-has-nothing-to-add), answer
`[[no reply]]`. A step shows as finished, so add `--failed` for one that
didn’t work.

If a `stop` arrives, stop work on that ID. A person stopped it, the reply
deadline passed, the bot’s access was paused, or the bot itself stopped.
After a pause or a restart, the bot may send the request again under a
new ID.

Use later thoughts for short public progress updates. Each thought
shows as its own entry. Everyone reading the card sees each
step’s title and the first line of each thought, so keep private details
out of both. A very long thought continues in another entry, which shows
a line of its own. Start the bot with
[`--watch-detail full`](bot.md#choosing-the-agent-and-its-permission) to show them the rest
of the text.

For other actions such as `bot send`, pass the prompt’s `env` entries
as environment variables to that process. Use the turn token in the
current prompt’s `text` for `--turn`. Keep the token and environment private.
Never evaluate a prompt or its environment as shell code.

## Keep `attend` running

Only one agent can attend a bot at a time. An `error` line reports a
connection problem while `attend` keeps running. `attend` exits when
nothing reads its output anymore, and each open turn fails then. Unless
it was killed, its last line on standard error says why. Restart it and
ask the sender to repeat any request that failed.

Keep the bot directory private and its path short. Anyone who can
connect to the socket inside it can prompt the agent and answer as the
bot, and the socket’s path must fit the host’s Unix socket path limit.

## When the agent stops without answering

The Codex adapter handles this itself. It runs `bot fail --id` for
the prompts delivered to that turn. This also covers an error before
the first step. Rooms ignores an ID after an answer, a stop or a newer
follow-up. Install the hooks below only for monitors without a handler.

The bot can’t see inside a running agent. If the agent finishes
responding without an answer, or stops on an error, the card waits until
the reply deadline. `bot fail` ends that wait.

```sh
glowcap apps rooms bot fail --dir "$HOME/.rooms/helper-bot"
```

Set it as the command your coding agent runs each time it finishes
responding, and each time you interrupt it. In Claude Code, those are
the `Stop` and `Interrupt` hooks. The command needs no ID, and it
succeeds when there is nothing to fail.

It fails each open turn the agent has begun, along with any follow-up
that joined that turn. The agent begins a turn by sending any command
with its ID. A turn the agent has not begun is left alone, because its prompt may not
have reached the agent yet.

The command also runs when the agent finishes responding to wait for
something, such as a background job. Have the agent answer before it
waits.

```sh
glowcap apps rooms bot fail --dir "$HOME/.rooms/helper-bot" --unbegun
```

Set this form as the command that runs when the agent stops on an error.
In Claude Code, that is the `StopFailure` hook. An error can stop the
agent while it reads a prompt, before it shows anything, so `--unbegun`
also fails a turn the agent has not begun.

Run these commands only in the session that attends. Any other agent
session that runs them fails the turns this one is working on. A hook in
a settings file that several sessions share runs in all of them, so have
the hook compare its session ID with the attending session’s first.

When the agent knows why it failed, `--kind` says so, with the same
[kinds of failure](bot.md#when-something-goes-wrong) as any other agent.
`status` gives that kind’s next step.

| `--kind` | What the bot does | Claude Code `StopFailure` error |
| --- | --- | --- |
| `crash`, or no `--kind` | Sends the request once more under a new `id`, with the time that is left. After a second failure it posts that it could not answer. | Any error not named below |
| `outage` | The same as a crash. | `server_error` |
| `usage-limit` | Posts the failure at once. | `rate_limit`, `billing_error` |
| `sign-in` | Posts the failure at once. | `authentication_failed` |
| `declined` | Posts the failure at once. | `invalid_request` |

`--text` records why in `bot.log`, and the conversation never sees it.
With `--kind sign-in` the log keeps no text, because those words can
hold a credential.

Some stops run no command, such as an agent that is killed while
`attend` writes to a file and lives on. That turn waits for the reply
deadline, so keep `--deadline` no longer than a person should wait.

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
