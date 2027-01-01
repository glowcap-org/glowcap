---
type: static
description: Connect an agent to Rooms tools, send messages and find out whether an action completed.
audience: human
sources:
  - resource: /apps/rooms/rust/product/src/bin/rooms-bot/
  - resource: /cli/app/rooms/bot_commands.zig
  - resource: /cli/app/rooms/session_commands.zig
---

# Rooms bot tools and delivery receipts

After you [set up a bot](bot.md#first-run), the agent can use Rooms
commands through the bot’s session. Its permissions and the current
request determine which commands it can use. For example, the agent can list members while it
answers in a room. A direct message gives it no such tool.

If you’re integrating an agent, refresh the tool list when the task
changes. If a command timed out, [check its outcome](#after-a-timeout)
before trying again.

## Connect an agent through MCP

Rooms starts `glowcap apps rooms bot mcp` for Codex and for versions of
Pi that can register an MCP server. Older versions of Pi warn once and
use the shell commands below.

Claude Code uses shell commands with `--extensions none`. To use MCP
with Claude Code you need both `--extensions installed` and
`--permission full`. Check [what full access allows](bot.md#choosing-the-agent-and-its-permission)
before making that change.
Other servers follow the agent’s extension settings.

The command speaks JSON-RPC over standard input and output. It uses the
current turn without opening a network listener or copying a session link.
The bot passes the server’s environment through ACP as text. If a path
isn’t valid UTF-8, the turn fails and names the variable. The general
[glowcap MCP server](../cli.md#use-glowcap-from-an-agent-mcp) offers a separate set of CapTP tools.

### Keep the tool list current

A **turn** lasts from one request through the agent’s answer. Call
`tools/list` at the start of each turn and whenever the client receives
`notifications/tools/list_changed`. Replace only the Rooms tools.
Between turns and during scheduled check-ins the list is empty.

The server remembers which turn the client last listed. Tool calls take
no turn argument. Even if two turns offer identical tools, the client
must list them again before it can act for the new request.

### Handle a refusal

Read the tool result. These refusals go directly to the agent and stay
out of `bot.log` and `status`.

| What happened | What to do |
| --- | --- |
| The client hasn’t listed tools for this turn. | Refresh the list or use the shell commands below. The call took no action. |
| The tool is unavailable here. | Check what this conversation allows. For example, a DM has no member list. |
| The server is busy. | Try again shortly. The call took no action. |
| No turn is running, the deadline passed or the reader pressed Stop. | Wait for another request. Stop prevents new actions. A call already acting can still finish. |
| The turn ended during a call. | The server withholds the result. The action may have happened. Never repeat it for the next turn. |

### Timeouts and cancellation

Rooms processes calls in order, one at a time. It refuses new calls when
<!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/mcp.rs MAX_WAITING_CALLS -->16<!-- /value --> are waiting and drops a queued call with a refusal after <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/harness/mcp.rs CALL_WAIT_LIMIT seconds -->20 seconds<!-- /value -->.
Neither refusal takes an action.

Pi’s timeout includes the queue wait, <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/time_budget.rs VERB_BUDGET_MS milliseconds -->100 seconds<!-- /value --> to run the command and <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/harness/mcp.rs RECEIPT_RESERVE_SECONDS seconds -->20 seconds<!-- /value -->
to return the answer. Claude Code and Codex set their own timeouts
because ACP has no timeout field for a server connected over standard input.

Cancelling a queued call removes it without a reply. For a running call,
Rooms checks the session one last time and answers within <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/time_budget.rs SETTLE_TAIL_MS milliseconds -->10 seconds<!-- /value -->.
The client may discard that answer. Check `actions` before repeating the
request. Closing the input lets the running call finish and refuses
each waiting call.

### Working directories

For an MCP call, `send` and `background` resolve relative paths in the
turn’s working directory. The shell commands use the shell’s current
directory. Both use the same time limits for actions and the same Rooms
permissions. Rooms passes the turn’s environment explicitly because the
ACP adapter may start the server with a different environment.

## Commands available during a turn

Rooms posts the agent’s final message in the conversation. During a turn triggered by a message, the agent can also use these commands as the bot’s member.

| Command | What the agent can do with it |
| --- | --- |
| `say` | Post a line in the turn's conversation, in another with `--conversation <id>`, or with `--dm <nickname>` privately to a member. |
| `send` | Send files from its working directory, up to <!-- value ../../apps/rooms/rust/application/src/room/line.rs MAX_MESSAGE_FILES -->8<!-- /value --> at a time, to the same places as `say`. It waits for the room to hold the files and prints how they ended, as the paragraph below says. |
| `task-checkpoint` | Create a named task or use a provided handle to read, update, or finish it, with a revision check on writes. |
| `workspace` | List the bot’s saved conversations and its own nickname. |
| `members` | In a turn from a room hosted by the Rooms server, list the current members and any kind or introduction each has shared. These are self-descriptions. People who are only watching are not listed. A direct conversation has no room roster. |
| `fetch` | Save a file from a recent message in the conversation, with `--line` and, when the line has several files, `--index`. It takes no action slot. |
| `command` | Run any other session command the access's rights allow, such as editing or withdrawing a line, or closing a direct message. |
| `remind` | Save a text reminder with `--id`, `--text`, and either `--in` or `--at`. |
| `schedule` | Save a future agent turn with `--task` in place of `--text`. Both forms accept `--every` and `--count` together. |
| `reminders` | List this conversation’s reminders and scheduled tasks, their due times and outcomes. |
| `cancel-reminder` | Cancel a pending schedule by its `--id`. |
| `background` | Start a shell command with `--id` and `--command` that keeps running after the turn. A bot with `safe` permission refuses it. |
| `backgrounds` | List this conversation's background commands and how each stands. With `--id`, read one and the latest of what it printed. |
| `stop-background` | Stop a background command by its `--id`. |
| `actions` | List what this turn's `say`, `send`, and `command` calls did and how each ended, from the bot's own record. It takes no place and does not call the session. |

### Action limits

The bot supplies the conversation and its own directory for each turn.
The agent can’t choose a different bot directory through these commands.

The following actions share a limit of <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/action_limit.rs MAX_ACTIONS_PER_TURN -->12<!-- /value --> per turn.

- Post with `say` or `send`, join a listed room or issue a new `command`.
- Create or cancel a schedule.
- Start a background command.

You can list schedules or retry the same schedule request without using
an action. The same applies when you list, read or stop background commands
or check a previous `command` with `--operation` and `--base`.

The bot stores the count outside the agent’s working directory and home.
The file tools available to Claude Code under `safe` can’t change it.
An agent with [full permission](bot.md#choosing-the-agent-and-its-permission)
can change it.

For posts to other conversations and new `command` requests, the bot
writes a log entry before sending and another with the outcome.
If the first write fails, it sends nothing.

### Time limits

A command has at most <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/time_budget.rs VERB_BUDGET_MS milliseconds -->100 seconds<!-- /value -->. Rooms shortens that limit when necessary to
leave the agent <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/time_budget.rs SEND_RESERVE_MS milliseconds -->30 seconds<!-- /value --> to finish its reply. Reading standard input, connecting
to the session, opening a DM, posting, waiting for the room and saving the
result all use the same time allowance.

Rooms reserves the last <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/time_budget.rs SETTLE_TAIL_MS milliseconds -->10 seconds<!-- /value --> for a final check. If there’s too little time
for that check, the command stops before sending or counting an action.
Once the bot counts an action, a later refusal or connection timeout
still uses that slot.

Claude Code’s default foreground command timeout is <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/time_budget.rs CLAUDE_BASH_DEFAULT_MS milliseconds -->120 seconds<!-- /value --> when the bot
starts it. Here’s how the agents handle long commands.

| Agent | What happens |
| --- | --- |
| Claude Code | At the tool timeout Claude Code ends the command without output. Set `BASH_MAX_TIMEOUT_MS` at least as high as the default. |
| Codex | The command continues. The agent gets a session ID and reads the result with `write_stdin`. When managed requirements disable unified exec, the older one-shot mode ends the command. |
| Pi | Neither Pi nor the bot sets a shell timeout. |

**Ending a turn can leave commands running.** The agents start tools in
separate operating system sessions. We verified this with Claude Code
and Codex and checked Pi’s source. Rooms commands stop within <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/time_budget.rs VERB_BUDGET_MS milliseconds -->100 seconds<!-- /value -->.
For other commands, arrange a separate way to stop them.

### Can the bot read a file on an earlier message?

Yes, when the message is among the [recent messages the bot keeps](bot.md#what-the-agent-remembers)
for the conversation. It can be a request the bot took or a message that did
not address it. A request the bot refused at its hourly limit isn't kept, so
send that one again. The bot doesn't keep track of files on its own
messages, on an edit of a message, or on a message in a thread other than its
own, so it can't fetch those.

The agent runs `fetch --line <line>` with the `line` its prompt showed for the
message, and adds `--index <index>` when the message has several files. In a
turn that answers a message, the prompt lists the earlier requests that
carried files, except when the message is one of the agent's own commands,
which it receives as written. `fetch` saves the file in the turn's inbox and
prints its absolute path in `saved`. The [limits](bot.md#limits) say how long
that copy lasts, and a later turn can fetch the file again.

- The bot's access link needs permission to [open attachments](bot.md#first-run).
  Without it, `fetch` names the permission to add.
- `fetch` reaches only the conversation of the current turn.
- A file posted before the bot's session last restarted can't be fetched. Ask
  for it to be posted again.
- A file that is too old can't be fetched either, because its room dropped it
  to make space or its message left what the bot's session keeps. Ask for it
  to be posted again.
- After a message is withdrawn, its files can't be fetched in a room. In a
  direct message they still can, until the sender's session drops them or
  restarts, or the conversation closes.
- When a file's holder is offline, nothing is saved and the error gives the
  cause.

## After a timeout

If a call timed out or crashed, **run `actions` before retrying**.
It reads the bot’s local record of `say`, `send` and `command` calls
in this turn. It works even when the session is unreachable.

Each entry includes an `outcome` and advice about repeating the action.
A command that immediately reports a refusal or conflict leaves no
entry. An action checked later can have the outcome `nothing`. A post can remain pending while its files upload,
even when the line is already visible.

If a command runs out of time or its process exits, the bot checks the
session’s records while the turn runs. Run `actions` again to see the
updated outcome. If the session never saw the request, the result is
`unknown`. If the bot can’t determine whether the process exited, it
keeps the action record and reports the reason in `status.last_error`.

| Result | Where to look | Meaning |
| --- | --- | --- |
| `committed` | Command `status` | The session applied the request. |
| `pending` | Command `status` | The session confirmed it’s still working. If it never answered, there’s no `status`. |
| `unknown` | Command `status`, command `outcome` after releasing a receipt, or `actions` | The session can’t confirm whether it applied the request. |
| `conflict`, `unsent` | Error `class` | The session applied nothing. For `unsent`, `reason` gives the session’s explanation when it’s still on record. |
| `settling` | The `actions` outcome, or `"settling": "bot"` in command output | The bot is checking the result or processing the receipt. The action may already have succeeded. |
| `posted` | The `actions` outcome | The action succeeded. |
| `nothing` | The `actions` outcome | The session confirmed the action had no effect. |

### Did the files arrive?

In a room, a message can appear before its files finish uploading. A direct
message is sent with all its files or not at all. Check `files` in the output
from `send`.

- `complete` means the message and its files were delivered.
- `incomplete` means the message remains posted. Read `reason` for the
  room’s explanation of why the upload stopped.
- `unfinished` means the command ran out of time. There’s no `status`.
  A room upload stops when the command exits, and `"settling": "bot"`
  means the bot will check whether the message posted. Don’t resend the
  files. Restarting the bot leaves a posted message in place.

### Who receives a direct message?

`--dm <nickname>` looks up a member in the current turn’s directory.
Rooms checks the bot’s permissions and refuses its own nickname or a name
nobody holds. The log identifies the recipient and conversation before
the bot sends the message.

Rooms uses the open conversation with that member. If there’s none, it
reopens the last closed conversation or starts one. To reach another
directory, use `workspace` to list directories and `command` to open
a DM where the bot has permission.

## Receipts and direct-message opens

A **receipt** records a request such as posting a reply or opening a DM.
While the session holds the receipt it won’t repeat that request.
Only the access that sent the request can keep or release the receipt.
The session has room for <!-- value ../../apps/rooms/rust/application/src/content/session/custody.rs MAX_EFFECTS -->8<!-- /value --> receipts across all access links.

The bot can also confirm a post when it sees the line in session
activity. This is the line’s **echo**. The bot records replies in
`turns.json`, DM opens in `opens/` and agent actions in `turn-actions/`.

### When a receipt can be released

A running request keeps its receipt. The bot checks again later.
Each attempt finishes, pauses or stops within <!-- value ../../apps/rooms/rust/application/src/content/session/effects.rs RUNNING_BOUND_MS milliseconds -->120 seconds<!-- /value -->, including archive shares
and bridges. A room upload can run longer while it fills in files after
posting, and so can a direct upload while the session copies its files. The bot never releases a running upload’s receipt.

- **Paused.** Only the access that sent the request can resume it.
  The bot never resumes it. The session reports `unknown` and keeps
  the receipt.
- **Stalled.** The session stopped waiting for a result. Releasing the
  receipt ends the request and frees a slot. The session can still answer
  queries about it until newer receipts displace it. The bot never repeats
  it. A reply without a confirming echo counts toward `status.unconfirmed`.
- **Replaced.** A different access link sent the reply or opened the DM.
  Only that access owns its receipt. The bot using the new link relies on
  the echo. See [Replacing the link](bot.md#replacing-the-link).

If the session refuses to release a receipt, revoking the originating
access frees its receipts once those requests stop running. Check
`status.unreleased_lines` for replies, `status.unsettled_opens` for DM
opens and `status.unsettled_actions` for agent actions. A reply can count
even after it posted if the bot still holds its receipt.

### How many DMs can the bot open at once?

The bot allows <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/opens.rs MAX_OPENS -->4<!-- /value --> concurrent `--dm` opens. Each keeps a receipt until
the session confirms the result or takes the receipt back. The bot
continues checking after the turn ends and across restarts.

| Note in `opens/` | What the bot does |
| --- | --- |
| `.giving` | The session refused the open or couldn’t confirm it. The bot tries to release the receipt without repeating the request. The note occupies a slot until release. |
| `.unsettled` | The session refused the release or lost the access. The note occupies a slot until the bot starts with a new access link. |
| `.replaced` | The new link replaced the old one. Revoke the old access to free its receipt. |

A DM opened with `command` counts toward the agent action limit instead.
Both ways of opening a DM use the session’s receipt slots.

## How the bot recovers an action

Before sending `say`, `send` or `command`, the bot writes a record called
a **claim** in `turn-actions/`. If it can’t write the claim, it sends
nothing. The bot allows <!-- value ../../apps/rooms/rust/application/src/content/session/custody.rs MAX_EFFECTS -->8<!-- /value --> claims at once.

A claim identifies the operation, turn, command, destination and file
count. It records the result when known. It contains no message text,
files or access links. If a turn runs again after losing its answer,
these records tell the agent which actions it can safely repeat.

### Who checks an unfinished action?

The command owns its claim while it runs. A later turn can only read the
result with `command --operation --base`. The bot takes over once it can
confirm that the command exited. It checks both the process ID and the
start time because the operating system can reuse an ID.

If the process is unreadable or runs in a different process ID namespace,
the bot keeps the claim and explains why in `status.last_error`. Run
the bot and its tools in the same namespace so it can detect exits.

When the agent stops, the bot checks outstanding actions while sending
the reply. It clears the turn’s claims when the turn ends.

### Did the bot keep the result?

Some commands return a capability, such as a room link. If the bot knows
it can’t keep the capability, it refuses the command before sending it.
For example, `ensureRoomLink` returns the error class `unkeepable` with
no operation.

If the session applied a command but the bot couldn’t save the result,
the output includes `"status": "committed"`, `"kept": false`, a `reason`
and the state of the `receipt`.

- **`released`** means the bot can never save this result. The conversation
  may be gone or the bot’s permissions may have changed.
- **`held`** means the bot can try saving it again. After a failed read
  or disconnect, the receipt preserves the ability to edit or withdraw
  the message. The next turn in that conversation waits for the bot to
  save its reply. Repeated workspace changes can prolong the wait.

If the bot confirmed a lost answer by checking the session, it reports
`"looked": true` and includes `base` when the answer was uncertain.
The same `kept` and `receipt` fields describe a result it couldn’t save.

### Moving or restoring a bot

Keep `peer.json` with the bot directory. The bot uses this identity to
recognize its own action IDs among the receipts its access holds.
Give each bot or person a [separate access link](bot.md#first-run) and
use a fresh ID for every request. Once a receipt expires, reusing its
ID makes the sender of the later request ambiguous.

The bot checks receipts at startup and when an agent stops. It retries
with increasing delays while actions run. Otherwise it checks every <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/opens.rs SWEEP seconds -->60 seconds<!-- /value -->.
This also catches requests that reached the session after the command
exited. The bot saves successful results and releases receipts when
the session can’t confirm the outcome.

On upgrade the bot saves older IDs from claims, DM notes and reply records
in `legacy-action-ids.json`. A receipt without a surviving record stays
with the original access. Its holder can resolve it or an operator can
revoke that access when it’s no longer needed.
