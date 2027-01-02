# Checking the bot adapters

Status: active plan. Delete it once the signed-in recording is checked
and no [ACP manifest](../rooms/acp-conformance.md) row depends on it.

## What this is for

When an adapter changes what it sends, catch the difference before a
reader loses a question, a file change or a progress update.

## Where things stand

The Codex recordings use a local model service. They show how the bot
handles a turn, but cannot tell us what a signed-in run will send.
The [manifest](../rooms/acp-conformance.md) records which updates reach a reader.

## The decision

Keep the [adapter boundary](../decisions/adr/ADR-0078-agent-threads.md).
The bot owns one Agent Client Protocol client. Only an adapter needs to
know how a particular agent delivers a prompt during an active turn.
[Thread lines](../decisions/adr/ADR-0079-thread-lines.md) describe what
participants see and who can act.

## Steps

1. Record a signed-in Codex turn in a disposable project. Exercise a
   progress summary, file change and permission request. Keep the public
   event structure, remove credentials and private content, and replay
   the fixture through the same client as the other recordings.
2. Check the live adapters against their recordings with the
   [agent lines proof](rooms-agent-lines.md). Include steering while a
   turn runs, since published adapters can accept it without advertising
   prompt delivery.

## Parallel work

One owner updates the recordings, their replay tests and the manifest.
The browser reload test can proceed without a signed-in adapter.

## Where the code is

The client lives in `apps/rooms/rust/product/src/bin/rooms-bot/harness/acp/`.
The recordings live in `apps/rooms/rust/product/tests/bot_harness/acp/`.
The [manifest](../rooms/acp-conformance.md) links each update to its tests.
