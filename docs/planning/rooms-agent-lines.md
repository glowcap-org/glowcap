# Following live work in Rooms

Status: active plan. Delete it when the command and recording checks
below pass. Track adapter coverage
in [agent threads](rooms-agent-threads.md).

## What this is for

An operator can resize a terminal, and an agent that leaves a
command running learns when it ends.

## Where things stand

[Following a bot’s work](../rooms/bot.md#what-a-reader-sees-while-the-bot-works)
covers what readers can do today. A browser proof now leaves a transcript open,
stops the turn from another reader and checks the stopped copy on return.
The session tests check the first revision after a gap, a single subsequent
change, withdrawn shares and release of the last reader’s place.

## The decision

Keep the [live object contract](../decisions/adr/ADR-0077-agent-lines.md).
A reader follows one copy per object even when several views display it.
The session hosting the object decides which controls a share grants.
Displaying a terminal gives the reader no right to resize or stop it.

## Steps

1. Resize a running command through its operator control. Check the size
   in the child and the screen a second reader sees. A read-only share
   must leave both unchanged.
2. Finish a command after the agent’s turn ends. Deliver the outcome once
   to the conversation that started it. Exercise a normal exit, a failed
   command and a stop racing with exit.
3. Compare a live turn with each adapter recording. Compare the order and
   kinds of visible events, leaving the model’s wording out of the test.
   Share the recordings with the [thread checks](rooms-agent-threads.md).

## Parallel work

One owner handles resize and exit because both change the same command
lifetime. The adapter owner maintains recordings and the protocol manifest.

## Where the code is

- Terminal state lives in `apps/rooms/rust/application/src/live/terminal/`.
  Bot controls enter through `apps/rooms/rust/product/src/bin/rooms-bot/engine/calls.rs`.
- The recordings live in `apps/rooms/rust/product/tests/bot_harness/`.
