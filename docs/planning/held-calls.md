# Calls still waiting when the caller disconnects

Status: active plan, waiting for maintainer review before work starts.
Delete when both implementations have a repeatable comparison and the
chosen close behavior has a regression test.

## What this is for

A caller hangs up without reading the replies. Which calls did the
recipient actually run? Count the effects at the recipient so the answer
doesn’t depend on a reply making it back.

## Where things stand

Glowcap reports discarded input when the transport closes with complete
frames or accepted events still waiting. Our tests distinguish these from
lost replies. We lack the corresponding observation in Goblins.

## The decision

Compare calls at the same point in delivery. A successful socket write
alone cannot tell us which calls the receiver accepted. Leave the result
open if the two receivers cannot expose comparable observations.

## Steps

1. Give both receivers a counter that records each numbered call in order.
   With a caller that reads replies, require the whole sequence exactly
   once. Read the final count independently of the session under test.
2. Stop reading replies and close with work pending. Record complete input,
   accepted calls where observable, effects and the final close report.
   Require evidence that work was pending. Repeat with a partial final
   frame and check it has no effect.
3. If Goblins runs all accepted calls, record the decision before changing
   retirement. Prove ordered delivery once, bounded work per turn and
   progress without a writable transport. Otherwise keep the discard
   report and pin the observed difference in the interop test.

## Parallel work

Use one owner. Both receivers must use the same call sequence, stop
condition and interpretation of the counters. That owner maintains the
comparison, driver tests, plan and roadmap.

## Where the code is

- `conformance/goblins-peer/racket/captp-interop-wire.rkt` and
  `conformance/goblins-peer/racket/gc-echo-host.rkt` provide the peer setup.
- `test/driver/core_host/transport_close_test.zig` and
  `test/driver/host_runtime_step/unattended_close_test.zig` cover retirement.
