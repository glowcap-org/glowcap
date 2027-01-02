# Evidence for the tree entering dev

Status: active plan, waiting for maintainer review before work starts.
Delete when the integrator accepts a tested tree with trusted evidence
and refuses the negative cases below without moving dev.

## What this is for

Integration can replace a branch’s last commit while keeping every file
identical. The test results should follow those files. If a conflict
resolution changes a file, the relevant checks must run again.

## Where things stand

The gate record names the working tree, toolchain, submodules, commands
and outcomes. The [integrator](../maintaining.md) signs the new commit
and can copy a note. That signature does not establish who ran the checks
or whether they covered the tree being signed.

## The decision

Accept hosted CI and explicitly approved local runners. Each identity
can attest only to the checks it is approved to run. Keep that list
outside the tree being reviewed, so a change cannot approve its own
runner.

Verify a signed record against the candidate tree and the required checks
before moving the branch. A note carries the record. Its presence alone
proves nothing.

## Steps

1. Record who may attest to which checks and what invalidates a result in
   a decision record. Include a worked example where only the commit ID
   changes and one where a toolchain pin changes.
2. Bind a successful run to one immutable checkout. Sign the record with
   a test identity in fixtures. Reject a changed tree during the run,
   incomplete gates and mismatched submodules or pins.
3. Verify the exact signed bytes before accepting the record. Exercise
   missing, altered and wrong-tree records. Accept both trusted runner
   kinds under a new commit ID for the same tree. Refuse a local runner
   after removal from the list or for a check outside its approval.
4. Run the integrator against temporary branches. Refuse each bad record
   and a concurrent branch advance without moving either branch. Verify
   the note on success and document how to rerun a rejected check.

## Parallel work

The gate owner maintains the decision, fixtures, shared docs and plan.
After step 1 lands in dev the integrator owner can build the temporary
repository tests in its own project. Step 4 waits for the verifier.

## Where the code is

- `ci/gates.py` runs the checks. `ci/evidence.py` writes the record and
  attaches it under `refs/notes/evidence`.
- The external worktree integrator owns the update of `dev`.
