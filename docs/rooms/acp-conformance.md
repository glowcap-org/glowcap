---
type: living
description: The Agent Client Protocol messages a Rooms bot speaks to its own adapter, with adoption states and evidence.
sources:
  - resource: /conformance/acp/
  - resource: /apps/rooms/rust/product/src/bin/rooms-bot/adapter/
  - resource: /apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/
  - resource: /tools/check/source_check/docs/acp_conformance.zig
---

# ACP conformance manifest

A Rooms bot reaches every coding harness through its own
[Agent Client Protocol](https://agentclientprotocol.com) (ACP) adapter,
`rooms-bot adapter`, which runs Claude Code's and Codex's published
adapters and speaks Pi's own protocol, as
[ADR-0078](../decisions/adr/ADR-0078-agent-threads.md) decides. This page
records, for every message the pinned protocol defines, whether the bot
speaks it, leaves it out, or has the work ahead of it. The pin is the
copy of the protocol's schemas and proposals under `conformance/acp`, whose
README names the commit each file came from.

Every row's profile is **`next`**: ACP version 2, which the protocol
publishes as a beta, with the proposals listed below that the protocol has
not accepted yet.

- **State** is one of:
  - **adopted**: the bot speaks the message as the pinned text defines it,
    Evidence lists the build steps that exercise it, and Decision is `none`.
  - **deferred**: the bot leaves the message out on purpose. Decision names
    the file that owns the reason and when to reconsider it.
  - **pending**: implementation or proof remains. Decision names the file
    that owns the work.
- **Evidence** is `none` for deferred and pending rows.
- **Text** is the first 12 lowercase hex characters of a SHA-256 over the
  item's schema definitions and every definition they refer to, in name
  order. A method's definitions are the ones whose `x-method` names it. An
  update's text starts from its variant of `SessionUpdate`. A proposal's
  text is its copied file. Text `removed` keeps the row of an item the pin
  no longer has.

`source-check` holds the tables complete against the pin in both
directions and holds every Text to the pinned text. A green check proves
the accounting is complete, not that the bot behaves as a row says.

## Updating the pin

1. Copy the version 2 schema from a newer tagged release of the protocol's
   repository and update its commit in the README.
2. Run `zig build source-check`. Each row whose text moved names itself.
3. Read each named item's change in the pinned schema and its protocol
   page, change the bot or the row's state, and update its Text.

A proposal's file is replaced when its pull request changes, and its row is
reviewed the same way. A proposal the protocol accepts leaves this table
once the pin holds it, and its schema rows take over.

What an adapter does beyond the pinned text has no rows, such as Claude
Code's and Codex's adapters steering a prompt sent while the agent works
though they advertise no prompt delivery. The
[agent threads plan](../planning/rooms-agent-threads.md) owns what the bot
relies on.

## Methods

| Method | Profile | State | Evidence | Decision | Text |
| --- | --- | --- | --- | --- | --- |
| `initialize` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 6f1f9aef5356 |
| `auth/login` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | 4d3a2bf1d0a1 |
| `auth/status_update` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | c1962b419f64 |
| `auth/status` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | 3e90f254de7d |
| `session/new` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 80e9db737ce4 |
| `session/set_title` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | dbd145d7d2e1 |
| `session/options` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | f921cfd73ed8 |
| `session/set_config_option` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/reported/tests.rs` | none | 0af59bec006a |
| `session/prompt` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 53655421b557 |
| `session/cancel` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/thread.rs` | none | 78d14fcfbe2a |
| `session/list` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | 0a2da3c08990 |
| `session/delete` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | e16cfb4ec5c3 |
| `session/resume` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/restore.rs` | none | 84b6344265f4 |
| `session/close` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/thread.rs` | none | f34d10b9da9d |
| `tool_call/cancel` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | 91409f0a1b34 |
| `terminal/cancel` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | e3c086aeefff |
| `auth/logout` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | f4c41f9dc00b |
| `session/request_permission` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/asked/tests.rs`, `apps/rooms/rust/product/tests/bot_process/asking.rs`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/ceiling/tests.rs` | none | 6fcf3548c77f |
| `session/update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 72da83a5783c |
| `elicitation/create` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/asked/tests.rs`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/asked/tests/forms.rs`, `apps/rooms/rust/product/src/bin/rooms-bot/adapter/claude/tests.rs`, `apps/rooms/rust/product/tests/bot_process/asking.rs` | none | f57e3e74cc2b |
| `elicitation/complete` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | 8743d02611cc |
| `$/cancel_request` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/asked/tests.rs`, `apps/rooms/rust/product/tests/bot_process/asking.rs` | none | e23e9ea2d50b |

## Session updates

In version 2, one variant names no `sessionUpdate` value. It holds both an
adapter's own updates and variants a later version adds. It has no row of
its own, and the `session/update` row's text covers it.

A usage report updates the context meter on the thread. The adapter can
send the token count and the window size separately. Omitting either keeps
its previous value. Sending `null` clears that counter and hides the meter
until both numbers are known again. Billing information stays with the
adapter.

A `subagent_update` announces a child session, and its session id is the
only key the bot uses for whose work an update is. Of a child session's own
updates the bot reads its tool calls and terminals, which stand within the
subagent's step, and its state, which says whether it still works as the
parent's mirror does. Its message text, settings, commands, usage, session
info, and cursor never reach the turn, and an update of a session nobody
announced is dropped.

A `session_message` is the message its `messageId` names, among the
messages of every subagent the session announced. A message from the parent
to a subagent whose id the bot does not hold is a new task, and an upsert of
a message the bot holds patches only that message. The bot drops an upsert
with no `messageId`, and one whose task or answer a newer message replaced
in the same turn.
A `session_message_chunk` joins the task until the subagent's step opens,
and the answer while the step is open. The bot drops a chunk whose message
no upsert names, task text after the step opened, and answer text before it.
`apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/subagents.rs`,
`apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/subagents/handing.rs`,
and the recorded Claude Code turn in
`apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/recorded.rs`
prove it.

| Update | Profile | State | Evidence | Decision | Text |
| --- | --- | --- | --- | --- | --- |
| `user_message_chunk` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | e8ac6a3ad2b8 |
| `user_message` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 68c0a2d73978 |
| `agent_message_chunk` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 5bd6ea8b57e5 |
| `agent_message` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | f571e17dd881 |
| `agent_thought_chunk` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 2e71207bd52c |
| `agent_thought` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | c6a2574a3501 |
| `state_update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 10dfd827fc95 |
| `tool_call_content_chunk` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | fa58f779abce |
| `tool_call_update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 937b625b569c |
| `terminal_update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/terminals.rs` | none | cf39f02ef877 |
| `terminal_output_chunk` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/terminals.rs` | none | 4a97e1bdab34 |
| `plan_update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/updates/tests.rs` | none | dc5f6ea2053a |
| `plan_removed` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | 00ac4e831dc5 |
| `available_commands_update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/reported/tests.rs` | none | b15d200417f8 |
| `config_option_update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/reported/tests.rs` | none | a2633fb2d823 |
| `session_info_update` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | d6d697323e1f |
| `usage_update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/reported/tests.rs` | none | 7e9ac3f0acfb |
| `notice` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/updates/tests.rs` | none | c556ba5ac05f |
| `compaction_update` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | 16b9c572d8b5 |
| `compaction_summary_chunk` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | b339b0238c3b |
| `replay_complete` | next | deferred | none | `docs/decisions/adr/ADR-0078-agent-threads.md` | 40e20a2a28b9 |
| `subagent_update` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/subagents.rs`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/recorded.rs` | none | b8a26d60d142 |
| `session_message` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/subagents.rs`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/recorded.rs` | none | 7f532b41213f |
| `session_message_chunk` | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests/subagents/handing.rs` | none | 791d24230c4d |

## Requests and updates in a shared workspace

A Rooms bot in bot session scope sends turns from several conversations to one
ACP session. An external adapter must declare
`_meta["rooms.glowcap.dev:workOrigins"]: true` in its `initialize` result to
use that scope. An adapter without the declaration can run in conversation
session scope.

Attach `_meta["rooms.glowcap.dev:userMessageId"]` to a work update inside the
update, or to an interaction request in its params. Use the ACP `messageId`
of the prompt that originated the work. Keep the original ID when the work
runs late. Answer `session/prompt` with the prompt's `messageId` before you
echo the prompt as a `user_message` of that ID. Rooms matches an origin to a
prompt answered and echoed in the current turn, and reads an echo whose ID
no answer named as the agent's own message.

The first update of an agent message, thought, tool call, or child session
needs this origin. Later updates can use their stable IDs to refer to work
already identified in this turn. Plans and notices need the origin on every
update.

An interaction can also use a child session identified in the current turn.
A root request can name a current active `toolCallId` or provide a permission
subject for an active tool call. A child needs its announcement confirmed
first. Rooms cancels requests it cannot place and declines requests from
work the turn has stopped.

The bot's own adapter, `rooms-bot adapter`, declares work origins for each
harness it runs: Pi through its Pi plug, and Claude Code's and Codex's
published adapters through its Claude Code and Codex plugs. The current
origin is the
`messageId` of the prompt the harness last drew into the work under way,
until that work reports idle. A tool call, an agent message or thought, a
terminal, and a child session keep the origin that was current when the
adapter first saw them, so their later updates and requests name that
prompt even after another prompt joined the work. Anything else takes the
current origin, and work that starts while no prompt is in it, as an
installed Pi extension's can, carries no origin and no turn shows it. The
adapter remembers a bounded number of recent pieces of work, and a late
update of one it forgot takes the current origin.

## Question forms

The bot asks a form-mode `elicitation/create` one field at a time, in the
order of the field names, and answers once with every value. A declined
field declines the form. Each question shows its field's `description`, or
its `title` when it has none, and the form's `message` leads the first.

| Field | The bot asks | Value in the answer |
| --- | --- | --- |
| `string` with `oneOf` or `enum` | Its choices | The chosen value |
| `string` with neither | A written answer | The text |
| `boolean` | Yes or no | `true` or `false` |
| `array` whose `items` list options | Its choices | An array with the chosen value |

The bot declines a form with a field of any other type.

A choice field can name a plain `string` field of the same form in
`_meta["rooms.glowcap.dev:writtenAnswerField"]`. The bot asks the two as one
question that takes a choice, a written answer, or both, and puts the written
answer in the named field. The choice can also name, in
`_meta["rooms.glowcap.dev:writtenOnlyChoice"]`, the value it takes when the
answer is only written. The value does not have to be one of the listed
choices.

Claude Code's adapter pairs each `question_<n>` field with
`question_<n>_custom`, and the bot's own adapter names that pair this way. It
also makes the form read as the questions Claude Code asked. One question is
asked in the `message`, so its field loses the `title`, a short tag for Claude
Code's own screen. Several questions are each asked in a field's
`description`, so the `message` is emptied when it is the adapter's fixed
`Please answer the following questions.`

Codex's adapter asks each question in a choice field whose `title` holds the
question and whose `description` is a short tag for Codex's own screen. It
adds a plain field for a note, marked in `_meta.codex` with the role
`user_note` and the question it belongs to, and an option `None of the
above` that points to the note. The bot's own adapter names the note as the
question's written answer and drops the tag. It takes that option off the
list and names it as the value a written-only answer gives the choice, so
the answer still holds the choice the form requires. It empties the
`message` when it is the adapter's fixed `Codex needs your input to
continue.` `codex-acp-2.15.0.ask-question.jsonl` in
`apps/rooms/rust/product/tests/bot_harness/acp/` records one such question.

## What the bot asks of a published adapter

The bot's own adapter opens each session of Claude Code's and Codex's
published adapters with a `mode` setting in the request's `configOptions`.
It uses the session only when the adapter reports that mode as the
setting's `currentValue`, and otherwise refuses the turn before any prompt,
names both modes, and says what the operator can do. The operator's
`--permission` sets the mode, so a thread does not show or change it: the
bot's adapter leaves the `mode` setting out of every list of settings it
hands on, and refuses a `session/set_config_option` for it without asking
the published adapter.

| Agent | Permission | Mode |
| --- | --- | --- |
| Claude Code | `safe` | `default` |
| Claude Code | `full` | `bypassPermissions` |
| Codex | `full` | `agent-full-access` |

Claude Code's adapter also takes options for Claude Code in
`_meta.claudeCode.options` and hands them to Claude Code's SDK:

- A `safe` run sends `tools` (`Read`, `Write`, `Edit`, and `Bash`),
  `allowedTools` with the rules that hold each tool to the bot's directories
  and commands, `disallowedTools` for the working directory's `.claude`
  settings, `settingSources: ["user"]`, `permissionPrompts: "none"`,
  `allowDangerouslySkipPermissions: false`, and `extraArgs` with `safe-mode`
  and `disable-slash-commands`.
- A `full` run with `--extensions none` sends `settingSources: ["user"]` and
  `extraArgs: {"safe-mode": null}`. A `full` run with `installed` sends no options.
- A scheduled check-in sends `tools: []`, `persistSession: false`,
  `strictMcpConfig: true`, `settings: {"disableAllHooks": true}`,
  `settingSources: ["user"]`, `permissionPrompts: "none"`,
  `allowDangerouslySkipPermissions: false`, and `extraArgs` with
  `safe-mode`, `disable-slash-commands`, `no-chrome`, and `restricted`.

`allowDangerouslySkipPermissions: false` takes `bypassPermissions` out of
the modes Claude Code's adapter offers, so the adapter itself refuses it.
The other modes stay in its list, so the bot's adapter keeps the setting
from the thread too.
`disable-slash-commands` keeps a message that starts with `/` from running
one of Claude Code's own commands, such as `/config`, which changes its
settings and its permission mode without a tool.
Claude Code's adapter also serves commands of its own, `/plugin` and
`/remote-control`, whatever that flag says, and offers an `agent` setting
that selects one of the operator's agent definitions. The bot sends a
message as written only when the session lists a command of that name. So
for a `safe` run and a scheduled check-in, the bot's adapter hands on no
`available_commands_update`, leaves the `agent` setting out of every list of
settings, and refuses a change to it, as it does for `mode`.

A `safe` run's recordings hold what Claude Code itself refuses.
`claude-agent-acp-0.117.1.safe-home.jsonl` and `safe-dotdot.jsonl` in
`apps/rooms/rust/product/tests/bot_harness/acp/` show a write outside the
home and a read through `..` refused. `safe-environment.jsonl` shows every
command refused that names a variable of the adapter's environment, such as
`echo $AWS_SECRET_ACCESS_KEY` and `ls ./$PLANTED_OTHER`. `safe-chained.jsonl`
shows the bot's own command refused when a second command, a pipe, a
redirect, or a substitution is joined to it, and `safe-expanded.jsonl` shows
it refused when it expands such a variable.

Claude Code's adapter ends failed work with error `-32603` and the cause in
`data.errorKind`, which the protocol's error classification proposal does
not read. The bot's adapter writes the proposal's `data.kind` beside it, so
the bot reads a rate limit or a billing hold as a usage limit, an overload,
a server error, or a cause Claude Code does not name as an outage, and an
invalid request, an unknown model, or an access refusal that a new sign-in
does not repair as a request it declines. A failed sign-in keeps the
protocol's own `-32000`. `claude-agent-acp-0.117.1.failed-turns.jsonl`
records three such endings.

Codex's adapter ends work with error `-32003` when the account has no
allowance left, and the bot reads that code as a usage limit. It ends other
failed work with error `-32603` and only a message, so the bot's adapter
writes `data.kind` from the message's recorded wording. The HTTP status
Codex names decides: 429 is a rate limit, 403 a refusal, another 4xx an
invalid request, 503 or 529 an overload, and another 5xx a server error.
Codex's own sentence for its service's internal error is an overload, and a
stream that disconnected is a lost connection. A message with none of these
has no class, and the turn fails as a crash. The adapter ends a 401 as a
failed sign-in itself, with the protocol's `-32000`.

`codex-acp-2.15.0.failed-turns.jsonl` records the endings for a service
that answered 429, 503, 500, 400, 403, and 401, and for one out of reach.
The 400 there carries the service's words alone and has no class.

`codex-acp-2.15.0.steered-turn.jsonl` records a Codex turn that runs a
command and takes a prompt sent while the command runs. Codex and its
adapter ran it against a stand-in for the model service, which scripted the
command and the answer. Codex names the commands it offers in its answer
that opens or resumes a session and in `available_commands_update`, and the
bot reads both. `codex-acp-2.15.0.opened.jsonl` records that answer.

`codex-acp-2.15.0.edit.jsonl` records the adapter and Codex CLI 0.177.4
editing a temporary file. A local stand-in for the model service supplied a
short summary, the patch and the reply. The recording uses `/workspace` for
the temporary directory. The test reads the resulting transcript and checks
that the reader gets one summary, one completed edit with the changed lines,
and the reply, in that order.

A command that runs in a terminal reports its output through
`terminal_update` and `terminal_output_chunk`, not through its tool call.
The bot reads the text a terminal printed, without its color and cursor
sequences, into the tool call whose content names the terminal, as that
call's result.
`codex-acp-2.15.0.terminal-output.jsonl` and
`claude-agent-acp-0.117.1.command-and-read.jsonl` record one from each
adapter. `codex-acp-2.15.0.failed-listing.jsonl` records a command Codex
classes as a read of no file, and the bot names that step by the call's
title.

A tool call's text that is one fenced code block reads as the block's
contents.

Claude Code's adapter names a tool call while the model still writes its
input, with status `pending`, an empty `rawInput`, and a title that names
only the tool. The bot begins the call's step at the call's next update,
which carries the input, so the step names the command or the file. Both
published adapters also write `cursor_update`, which the pin does not
define. It names a point the thread can fork from, and the bot gives it no
step.

A turn gives the bot's instructions as a `systemPrompt` with mode `append`,
after the agent's own. A scheduled check-in gives them with mode `override`,
in place of the agent's own, and opens no MCP server. The bot's own adapter
offers both modes, and it refuses an `override` the published adapter does
not offer in its `initialize` result. Codex's adapter takes only `append`
and has no per-session options, so a Codex bot runs no check-in.

The bot's own adapter reads a published adapter one line at a time, up to a
fixed size. It cannot read a longer `session/update`, so the open session
gets a `notice` with severity `warning` in its place, which says an update
from the agent was too long to read and was skipped. A longer notification
of any other method is lost, and so is one that arrives while no session is
open.

## Proposals

| Proposal | Profile | State | Evidence | Decision | Text |
| --- | --- | --- | --- | --- | --- |
| [`error-classification`](https://github.com/agentclientprotocol/agent-client-protocol/pull/2755) | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/tests.rs`, `apps/rooms/rust/product/src/bin/rooms-bot/adapter/pi/records/tests.rs` | none | 9ff869f20ab6 |
| [`prompt-delivery`](https://github.com/agentclientprotocol/agent-client-protocol/pull/1261) | next | adopted | `zig build rooms-peers-test`, `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/v2/tests.rs` | none | 6b8e92983359 |
