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

[Set up a bot](bot.md#first-run) before connecting tools. During a turn,
an agent with full permission can use Rooms tools to act on the bot’s
behalf. The tool list depends on where the conversation takes place.

## Connect an agent through MCP

Rooms starts `glowcap apps rooms bot mcp` for Codex, for versions of Pi
that can register an MCP server, and for Claude Code with
`--extensions installed`. Older versions of Pi print a warning once.
They and Claude Code with `--extensions none` use the shell commands below.
Other servers follow the agent’s [extension settings](bot.md#choosing-the-agent-and-its-permission).

The command speaks JSON-RPC over standard input and output. It uses the
current turn without opening a network listener or copying a session link.
The bot passes the server’s environment through ACP as text. If a path
isn’t valid UTF-8, the turn fails and names the variable. The general
[glowcap MCP server](../cli.md#use-glowcap-from-an-agent-mcp) offers a separate set of CapTP tools.

Clients receive `notifications/tools/list_changed` when the turn changes.
Replace the Rooms list with a fresh `tools/list` result, keeping other servers’ tools.
For example, `members` appears in a room and disappears in a DM.
Between turns and during scheduled check-ins the list is empty.
A turn with the same grants lists the same tools, byte for byte, so a new turn does not change the model’s tool definitions.

A tool takes no turn argument.
The server remembers the turn its client last listed, and a call acts only for that turn, only while the turn is running, and only for a tool the turn offers.
Each refusal names its cause and tells the model what it can do:

- No turn is running, or the turn’s deadline has passed. Retrying helps only after the state changes.
- The client has not listed the tools for the current turn. The call did not act, and the model uses the shell commands below for that turn until the client lists again.
- The turn leaves that tool out, such as `members` in a DM.
- The reader stopped the turn, which acts no further while its agent winds down. A stop that lands while a call runs reads the same way when the call has not yet taken its action, and retrying helps only after the state changes. A call already acting returns its own result, or the refusal in the next item when the turn has ended.
- The turn the call belonged to ended while it ran. The result is withheld and the call may have acted there, so the model does not repeat it for the new turn.
- The server was busy. The call did not act, and the model asks again soon.

The server writes none of these refusals to `bot.log` or `status`. Each reaches the agent as the tool’s result, and `actions` lists what a call did.

Calls run one at a time in the order they arrive.

A call that has waited <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/harness/mcp.rs CALL_WAIT_LIMIT seconds -->20 seconds<!-- /value --> for the server to reach it is refused without acting. So is a call that arrives when <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/mcp.rs MAX_WAITING_CALLS -->16<!-- /value --> calls already wait. The tool timeout Rooms registers with Pi is that wait, the verb’s budget of <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/budget.rs VERB_BUDGET_MS milliseconds -->100 seconds<!-- /value --> and <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/harness/mcp.rs RECEIPT_RESERVE_SECONDS seconds -->20 seconds<!-- /value --> for the answer, so a call that waits the longest and then spends its whole budget still returns inside it. ACP’s stdio registration has no timeout field, so Claude Code and Codex apply their own timeout to the call. After a client reports a timeout the action may have happened, so the model runs `actions` before it retries.

A client that cancels a call that is still waiting gets no reply for it and the call never starts. The running call is never dropped, because it may be past its commit point. Cancelling it ends its wait, so it takes its closing look at the session and answers what it found. The look ends within <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/budget.rs SETTLE_TAIL_MS milliseconds -->10 seconds<!-- /value --> of the cancel. A client that cancelled a call usually discards its answer, and the action may have happened, so the model runs `actions` before it repeats the action.

When the client closes its input, the running call’s result is written and each waiting call is refused without acting.

A relative path in `send`, or the directory of a `background` command, resolves in the turn’s working directory for a tool, because the client chose where the server started. For a shell command it resolves in the command’s own current directory.
An ACP registration repeats the turn’s environment variables, because an adapter need not pass its own environment to the servers it starts.
The server keeps the routing token local and uses the same action budget and live session grants as the command line.

Rooms posts the agent’s final message in the conversation. During a turn triggered by a message, the agent can also use these commands as the bot’s member.

| Command | What the agent can do with it |
| --- | --- |
| `say` | Post a line in the turn's conversation, in another with `--conversation <id>`, or with `--dm <nickname>` privately to a member. |
| `send` | Send files from its working directory, up to <!-- value ../../apps/rooms/rust/application/src/room/line.rs MAX_MESSAGE_FILES -->8<!-- /value --> at a time, to the same places as `say`. It waits for the room to hold the files and prints how they ended, as the paragraph below says. |
| `task-checkpoint` | Create a named task or use a provided handle to read or update it, with a revision check on writes. |
| `workspace` | List the bot’s saved conversations and its own nickname. |
| `members` | In a turn from a room hosted by the Rooms server, list the current members and any kind or introduction each has shared. These are self-descriptions. A direct conversation has no room roster. |
| `command` | Run any other session command the access's rights allow, such as editing or withdrawing a line, or closing a direct message. |
| `remind` | Save a text reminder with `--id`, `--text`, and either `--in` or `--at`. |
| `schedule` | Save a future agent turn with `--task` in place of `--text`. Both forms accept `--every` and `--count` together. |
| `reminders` | List this conversation’s reminders and scheduled tasks, their due times and outcomes. |
| `cancel-reminder` | Cancel a pending schedule by its `--id`. |
| `background` | Start a shell command with `--id` and `--command` that keeps running after the turn. A bot with `safe` permission refuses it. |
| `backgrounds` | List this conversation's background commands and how each stands. With `--id`, read one and the latest of what it printed. |
| `stop-background` | Stop a background command by its `--id`. |
| `actions` | List what this turn's `say`, `send`, and `command` calls did and how each ended, from the bot's own record. It takes no place and does not call the session. |

During a turn, the bot supplies its directory and the turn’s conversation. An agent cannot select a different bot directory for these commands. Posting with `say` or `send`, joining a listed room, issuing a new `command`, creating or cancelling a schedule, and starting a background command share a limit of <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/actions.rs MAX_ACTIONS_PER_TURN -->12<!-- /value --> actions per turn. Listing schedules, retrying the same schedule request, listing, reading, or stopping a background command, and checking an earlier `command` with `--operation` and `--base` use no action.

The bot keeps that count in its own directory, outside the agent's working directory and home, so a `safe` Claude agent's file tools cannot reach it. A `full` agent can change it, as [Choosing the agent and its permission](bot.md#choosing-the-agent-and-its-permission) says. The bot's log records each line posted to another conversation and each new `command` before it is sent and again with its outcome. When the line before cannot be written, the verb refuses and sends nothing.

Every verb runs on one budget, counted from its own start: reading `--text -`, dialing the session, a `--dm` open, sending, waiting for the room, and keeping the line all draw from it. The budget is the smaller of <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/budget.rs VERB_BUDGET_MS milliseconds -->100 seconds<!-- /value --> and what is left of the turn's deadline less <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/budget.rs SEND_RESERVE_MS milliseconds -->30 seconds<!-- /value -->, so the agent reads the answer and still finishes its reply. Every step but the last look stops <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/budget.rs SETTLE_TAIL_MS milliseconds -->10 seconds<!-- /value --> before the budget ends. A verb that finds no room for that tail refuses before it takes a place or sends anything. Once a verb has taken its place, a refusal or an attach that runs out of budget still spends that place, as every refusal after it does.

The budget is below <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/budget.rs CLAUDE_BASH_DEFAULT_MS milliseconds -->120 seconds<!-- /value -->, the default timeout the bot sets for a foreground command in Claude Code. The harnesses differ in what happens to a verb that outlasts its own limit:

| Harness | A command that runs long |
| --- | --- |
| Claude Code | The harness ends the command at its tool timeout, and the verb prints nothing. If you set `BASH_MAX_TIMEOUT_MS`, allow at least the bot's default timeout. |
| Codex | The call returns early with a session id while the command keeps running, and the agent reads the result later with `write_stdin`. Only a legacy one-shot mode, when managed requirements disable unified exec, ends the command. |
| Pi | The bot sets no command timeout and Pi has none. |

Each of the three harnesses runs the agent's tool commands in a session of its own (Claude Code and Codex measured, Pi read from its source and not run). Ending a turn, which ends the harness's own group, therefore ends no command the agent started. A verb ends by its own budget, at most <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/act/budget.rs VERB_BUDGET_MS milliseconds -->100 seconds<!-- /value -->, and any other command the agent started ends by nothing the bot does.

A verb the harness ended at its tool timeout, or one that crashed, printed nothing and may have acted. The agent runs `actions`, which lists this turn's `say`, `send`, and `command` calls and how each stands, from the bot's own record and with no call to the session, so it answers when the session does not.

Each entry's `outcome` is one of the words in the table below, with a sentence that says whether to repeat the action. An action refused before it was sent, and one that committed nothing, has no entry, so `actions` lists only actions that reached or may have reached the session. A verb that ran out of its budget hands its action to the serving bot, which settles it from the session's list while the turn runs, and the list then shows how it ended.

A claim names the verb process that wrote it. When that process is gone and the turn still runs, the serving bot settles the action from the session's list, and the list shows `unknown` when the session never saw it. A verb whose process the bot cannot judge keeps its claim, and `status.last_error` says why. The session reports no finer phase of a post than pending until the post and its files settle, so a verb says only what it knows: the line may or may not be posted.

The verbs and `actions` use these words, each for one fact:

| Word | Where it appears | What it says |
| --- | --- | --- |
| `committed` | a verb's `status` | The session applied the request. |
| `pending` | a verb's `status` | The session answered that it still runs the request. A call that got no answer prints no `status`. |
| `unknown` | a verb's `status`, an `outcome` in a verb's output when it gave the receipt back, and an `outcome` in `actions` | The session cannot say whether the request committed. |
| `conflict`, `unsent` | the `class` of a refused verb | The session applied nothing. |
| `settling` | an `outcome` in `actions`, and `"settling": "bot"` in a verb's output, also when a look found the action committed and the bot holds its receipt | The bot does not know yet how the action ended, or holds its receipt, and is settling it from the session's list. |
| `posted` | an `outcome` in `actions` | The action committed. |
| `nothing` | an `outcome` in `actions` | The session's list showed the action committed nothing. A verb that is refused or finds a conflict prints that as its own answer and leaves no entry. |

When `send` prints, the line is posted and `files` says how the files stand: `"complete"`, or `"incomplete"` with a `reason`, the room's own words, when the room stopped taking them, and the line stays. If the budget ends first, the verb prints no `status`, `"files": "unfinished"`, and `"settling": "bot"`. The session had not reported the post, so the line may or may not be posted. The files stop when the verb exits, because the bot's verb is what lends them, and the agent should not send them again. A restarted bot keeps a posted line.

`--dm` reaches only members of the turn's directory, and only those that the session lets the bot reach, looked up by nickname as Rooms compares nicknames. The session decides which direct conversation with that member the post goes to: the open one, or else it reopens the last closed one or opens a new one. `workspace` lists every directory the workspace holds, and `command` can open a direct message in any of them, as a person holding the same access can. Run `workspace` in a turn to see who it can reach.

The session refuses a nickname nobody holds in the directory now and the bot's own, and the bot shows a refusal before anything is sent. The log names the member and the direct message before each post `--dm` makes.

## Receipts and direct-message opens

A *receipt* is the session's record of one request this access sent, such as a reply line or a `--dm` open. While the session holds a receipt, the request is not repeated, and only the access that sent it can keep it or give it back. The session holds at most <!-- value ../../apps/rooms/rust/application/src/content/session/custody.rs MAX_EFFECTS -->8<!-- /value --> receipts for all its accesses, so the bot keeps or gives back each one it is done with. A line's *echo* is the line coming back in the session's activity, which is how the bot learns that it posted. The bot's own record of a reply line, open, or agent's action is in `turns.json`, `opens/`, or `turn-actions/`.

The session and the bot treat receipts this way:

- A request the session is still running keeps its receipt. The bot asks again later. Each run of a request settles, pauses, or stops within <!-- value ../../apps/rooms/rust/application/src/content/session/effects.rs RUNNING_BOUND_MS milliseconds -->120 seconds<!-- /value -->, archive shares and bridges included. The one longer run is a room upload filling its files after its post, which settles when its fill ends, and no path of the bot gives such a receipt back while it runs. Only the access that sent a paused request can run it again, and the bot never does. So the bot treats a receipt still running after that as one the session will not take back.
- A request whose result the session stopped waiting for is *stalled*. The bot gives its receipt back, and the session ends the stalled request, so its place is free again. The session still answers for that request until newer receipts push it out, and the bot never sends it again. A stalled reply line counts in `status.unconfirmed` when activity cannot show that it posted.
- A receipt the session will not take back stays with the session until the access that sent it is revoked. Revoking that access makes the session give back every receipt of it that no longer runs. A reply line's receipt counts in `status.unreleased_lines` when a look finds it committed, still running, or unknown, because a paused request reads unknown and holds its place. An open's counts in `status.unsettled_opens`, and an agent's action's in `status.unsettled_actions`.
- A line or open is *replaced* when another link sent it. Only the access behind that link holds its receipt, so the serving access settles it by its echo alone, as [Replacing the link](bot.md#replacing-the-link) says.

A `--dm` open keeps its receipt until the open settles. A turn that ends with an open unsettled leaves it to the bot, which asks the session again while serving and across restarts. When the session cannot say whether the open committed, or refuses it, the bot marks the note `.giving`, gives the receipt back, and drops the note once the session takes it. A `.giving` note is never sent again, and it counts toward the limit until it drops.

An open the session would not take back, or one whose access the session no longer holds, stays `.unsettled` and counts toward the limit until the bot serves under a new link, as [Replacing the link](bot.md#replacing-the-link) says. The new link marks it `.replaced`, and revoking the old access then frees its place. The bot keeps at most <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/opens.rs MAX_OPENS -->4<!-- /value --> opens at once and refuses a `--dm` past that. A direct message opened through `command` is an agent's action instead, so the claim bound below holds it and not this one. The session's own bound on receipts holds both.

Each `say`, `send`, and `command` the agent runs writes a claim in `turn-actions/` before it is sent, and a claim that cannot be written sends nothing. A claim names the operation, the turn, what the action was (the verb, the conversation or command it named, and a file count), and, once known, how it ended. It holds no line text, file, or link. A rerun of a turn whose run did not answer is told, from these claims, what each earlier action did and whether to repeat it.

While its turn's agent runs, only that turn's verbs settle the action, so a `command --operation --base` check from a later turn only reads.

The one keeper is the verb while its process runs and the serving loop once it does not, and never both: a process that is gone never runs again, so the loop's settling cannot meet a live verb. The bot tells a gone process from a running one by its number and its start time, which a later process cannot share, and only a definite answer that the process is gone counts. A claim whose process is in another process-number namespace, or whose process cannot be read, stays with its verb and is shown in `status.last_error`. The bot and its verbs share a namespace unless the harness runs tools elsewhere, and then every claim stays held and none is cut.

Once the agent stops, the serving loop settles what its actions and notes left, even while the turn's reply is still going out, so an action never holds back the reply that follows it. An action that settles before its verb returns records how it ended in its claim, and one still running makes the verb print `"settling": "bot"`. A turn's claims go when the turn is no longer running. The bot holds at most <!-- value ../../apps/rooms/rust/application/src/content/session/custody.rs MAX_EFFECTS -->8<!-- /value --> claims at once, as many as the session keeps receipts, and refuses an action past that.

`command` refuses, before sending it, a command whose result carries a capability the bot does not keep, such as `ensureRoomLink`. It prints a failure with class `unkeepable` and no operation. A command that committed but whose result the bot did not keep prints `"status": "committed"`, `"kept": false`, and a `reason`, and `receipt` says whether the bot gave its receipt back (`released`) or the session still holds it (`held`).

The bot gives the receipt back only for a result it can never keep, such as a conversation that is gone or authority that changed.

When keeping fails for a reason that clears with time, such as a lost connection or a failed read, the bot holds the receipt (`held`). The line keeps its edit and withdraw authority, and `"settling": "bot"` marks it for the serving loop to keep once it can. A reply line waits for its keep before the next turn in that conversation. A lost connection or repeated workspace changes can keep it waiting.

An action whose own answer was lost and that a look then found committed prints `"looked": true`, with `base` when the answer was uncertain. When the bot could not keep what the look found, it also prints `"kept": false` and the `receipt` state, as for a `command` result it did not keep.

The session lists receipts held by the access. The bot recognizes the action IDs it minted using the identity saved in its directory. Every client must choose a fresh ID for each new request. If someone reuses one of the bot's IDs after the session forgets the original receipt, the ID alone cannot tell who sent the later request. Give each independent bot or person its own access with `session access issue`, as in [First run](bot.md#first-run).

The bot checks its receipts at each start, when a turn's agent stops, and on its backoff while an action is still running. Otherwise it checks every <!-- value ../../apps/rooms/rust/product/src/bin/rooms-bot/opens.rs SWEEP seconds -->60 seconds<!-- /value -->. It keeps what an action returned when it commits and gives the receipt back when the session cannot say. A request that reaches the session after its verb dies is found the same way.

Keep `peer.json` with the rest of the bot directory when moving or restoring it. On upgrade, the bot saves the older action IDs named in its local claims, direct-message open notes, and reply records in `legacy-action-ids.json`. An older receipt with no surviving ownership record stays with the access. Its holder can settle it, and an operator can revoke the access when it is no longer needed.
