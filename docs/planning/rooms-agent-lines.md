# Following live work in Rooms

Status: active plan. Delete it when a browser can resume a transcript
and the command and recording checks below pass. Track adapter coverage
in [agent threads](rooms-agent-threads.md).

## What this is for

A reader can reload the page halfway through a task without losing their
place. An operator can resize a terminal, and an agent that leaves a
command running learns when it ends.

## Where things stand

[Following a bot’s work](../rooms/bot.md#what-a-reader-sees-while-the-bot-works)
covers what readers can do today. A process restart already has a test.
The browser checks cover following and leaving, and separate tests cover
answering a question after reload. None establishes what happens to an
open transcript when the page reloads.

## The decision

Keep the [live object contract](../decisions/adr/ADR-0077-agent-lines.md).
A reader follows one copy per object even when several views display it.
The session hosting the object decides which controls a share grants.
Displaying a terminal gives the reader no right to resize or stop it.

## Steps

1. Reload while following a transcript. Change it while the page is away.
   Require a fresh snapshot, the next update exactly once and no remaining
   subscription after the last view closes. Check what a reader sees if
   the share was withdrawn in the meantime.
2. Resize a running command through its operator control. Check the size
   in the child and the screen a second reader sees. A read-only share
   must leave both unchanged.
3. Finish a command after the agent’s turn ends. Deliver the outcome once
   to the conversation that started it. Exercise a normal exit, a failed
   command and a stop racing with exit.
4. Compare a live turn with each adapter recording. Compare the order and
   kinds of visible events, leaving the model’s wording out of the test.
   Share the recordings with the [thread checks](rooms-agent-threads.md).

## Parallel work

The browser proof can proceed independently of command handling. One
owner handles resize and exit because both change the same command
lifetime. The adapter owner maintains recordings and the protocol manifest.

## Where the code is

- Browser subscriptions live in `apps/rooms/web/ui/session/following.ts`.
  Compare with `apps/rooms/rust/product/tests/session_process/live_following.rs`.
- Terminal state lives in `apps/rooms/rust/application/src/live/terminal/`.
  Bot controls enter through `apps/rooms/rust/product/src/bin/rooms-bot/engine/calls.rs`.
- The recordings live in `apps/rooms/rust/product/tests/bot_harness/`.
