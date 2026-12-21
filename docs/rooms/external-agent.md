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

A [Rooms bot](bot.md) usually starts a coding agent for each request.
With `--harness external`, the bot starts no agent. A coding agent you
already have open answers for it and keeps everything it knows about the
work so far. Readers still see a bot: the **Bot** label, the reply that
fills in, its card, and **Stop**.

1. In the agent, run `glowcap apps rooms bot attend --dir <bot directory>`
   as a long-running command. It prints `{"kind":"attending"}`, then one
   JSON line for each event.
2. Start the bot with `--harness external --permission full --session-scope bot`.
3. When a `prompt` line arrives, do the work. Show progress with `bot step`
   and end the turn with `bot answer`.

```sh
glowcap apps rooms bot step --dir "$HOME/.rooms/helper-bot" \
  --id <id> --title 'Read the release plan' --text 'Three checks remain.'
glowcap apps rooms bot answer --dir "$HOME/.rooms/helper-bot" \
  --id <id> --text 'Test the handshake first.'
```

| Line | Meaning |
| --- | --- |
| `prompt` | Work for the bot. `text` holds the request, and `id` names the turn to pass to `--id`. When `joins` is true, the line is a follow-up to the turn under way. The first prompt also carries the bot's `instructions`. |
| `stop` | The turn ended without an answer, because someone pressed **Stop** or its deadline passed. Stop the work. |
| `error` | `attend` could not read one connection. It keeps running. |

The answer goes to the conversation the prompt came from. To use the
bot's other commands during the turn, such as `bot say` and `bot send`,
run them with the variables in the prompt's `env` and the `--turn` token its text names. That token is separate from the `id`.

- One agent attends a bot. A second `bot attend` on the same directory
  is refused.
- A step or an answer for a turn that is over fails with the class `closed`
  and sends nothing. The class `uncertain` means the bot never said whether
  it took the text, so read the conversation before you send it again.
- An answer needs text. To end the turn and
  [post nothing](bot.md#when-the-agent-has-nothing-to-add), answer with
  `[[no reply]]`.
- Anyone who can reach the socket under the bot directory can prompt the
  agent and answer as the bot. `attend` keeps that directory readable by
  your account only, so run the bot and the agent as the same user.
- If nothing attends, the turn fails and `bot.log` says so. If `attend`
  stops during a turn, the card shows that the turn failed. Start `attend`
  again and send the message again.
- The bot can't limit what this agent does, so it needs `full`. It runs no
  [scheduled task](bot.md#reminders-and-scheduled-tasks), which needs a fresh
  agent session. Reminders still post.
- Give the bot a `--deadline` long enough for the agent to notice the
  prompt and finish.
