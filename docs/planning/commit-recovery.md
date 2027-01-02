# Losing a worker during a managed commit

Status: active plan, waiting for maintainer review before work starts.
Delete when the recovery cases below pass on both disk engines and the
[stability guide](../stability.md) states the tested boundary.

## What this is for

A worker can disappear after writing a grant but before telling the owner
what happened. A caller needs to know whether it can retry. Other owners
need to keep answering while that question is open.

## Where things stand

A known write refusal leaves the owner usable. Killing the process tests
reopening the store but stops all its actors. Rust can catch an unwinding
callback panic. That says nothing about losing a storage completion.

## The decision

Guarantee progress for independent owners when a worker can report or
signal its failure. An abort takes down the process. Surviving that in
the same Host would require moving the failing work to another process.

## Steps

1. Record the failure boundary in a decision record. Map a known refusal,
   lost completion and process exit to the allowed caller outcomes. Check
   each against the existing retirement and restart tests.
2. Stop the worker before the write and after durability but before its
   reply. Gate each stop on an explicit signal. Require an ordinary actor
   to answer and another owner to commit while the first remains unresolved.
3. Resolve from storage or refuse use until reopen. Check both revisions,
   the retry receipt and the absence of early publication. Deliver a late
   reply from the old worker and check that it cannot advance the new owner.
4. Exercise a real unwinding callback in the Rust test and a fatal exit
   in a child process. Check the reported error in the first case and the
   restored revision in the second. Document the distinction.

## Parallel work

One owner handles steps 1–3 and the shared docs. The binding owner can
start step 4 after the decision lands in dev. Keep worker controls in the
test harness.

## Questions for you

Is recovery on restart sufficient for a process abort? I recommend it.
Process isolation would change how applications deploy Loam.

## Where the code is

- `test/loam/access/maintenance_test.zig` covers owner retirement.
- `src/loam/access/` owns publication and recovery.
- `bindings/rust/src/loam/content.rs` catches callback unwinds.
