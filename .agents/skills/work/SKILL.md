---
name: work
description: >-
  Use when starting substantial glowcap work, scoping features, architectural
  moves, naming or module-boundary sweeps, release readiness, multi-file
  refactors, or reviews that should end in action or evidenced inaction. Skip
  for one-line fixes and pure questions where a focused rule already specifies
  the path.
---

# glowcap — Work Skill

Substantial work leaves glowcap closer to [`docs/vision.md`](../../../docs/vision.md)
and easier to continue. Assess, then act or prove inaction. When a defect found
while executing an item blocks it, fix the defect and resume the original item.
The fix does not redefine completion. A red outside the change is still work:
fix it on its own branch off `dev` with a test that fails and then passes.
Being unrelated decides where the fix lands, never whether it happens.

## When not to use

- One-line fixes or pure questions where a focused rule already specifies the
  path.
- Structural smell, layer, or cost hunts: [smell-annihilation](../smell-annihilation/SKILL.md).
- OCapN and Goblins community-review preflight: [community-review](../community-review/SKILL.md).

## 1. Load context

Read only what the task needs. Start with the smallest authoritative slice,
widen when a claim depends on another surface, and prefer generated inventories
or build steps to re-deriving facts by hand.

For a release review, start with the invariants and failure contracts in the
owning decision records. Follow every consumer of the state they govern.
Check that each path uses the shared validator before acting on input.
Record what the evidence establishes and what remains open before widening
to the next layer. A passing check establishes only the behavior it exercises.

| If the task touches…                                  | Read first                                                                                                 |
| ----------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| Scope, APIs, naming, structure, release bar           | [`docs/vision.md`](../../../docs/vision.md)                                                                |
| Layer ownership, protocol authority, module placement | [`docs/architecture.md`](../../../docs/architecture.md) + [architecture rule](../../rules/architecture.md) |
| Frames, allocators, wire-path copies                  | [memory rule](../../rules/memory.md)                                                                       |
| Semantic claims, fixtures, conformance                | [tests rule](../../rules/tests.md) + `test/oracle/`                                                        |
| Bend laws or coverage of a deterministic property | [bend-laws](../bend-laws/SKILL.md) |
| Docs, README, agent scaffolding                       | [doc-drift](../../rules/doc-drift.md) + [doc-voice](../../rules/doc-voice.md)                              |
| Dependency or toolchain updates                       | [`docs/dependencies.md`](../../../docs/dependencies.md) + [cli](../../rules/cli.md#devcontainer) + [prerelease](../../rules/prerelease.md) |
| Live CapTP from the shell (argv, REPL, listen, `--json`) | [glowcap-cli skill](../glowcap-cli/SKILL.md)                                                               |
| Live CapTP via Cursor/Claude MCP tools                | [glowcap-mcp skill](../glowcap-mcp/SKILL.md) (live CapTP while editing glowcap)                         |
| Room presence wake loop                               | [rooms-peer skill](../rooms-peer/SKILL.md)                                                                   |
| A settled boundary or vocabulary choice               | matching ADR under `docs/decisions/adr/`                                                                   |
| OCapN current direction (settled or pending)          | updated `conformance/ocapn-spec/upstream/`: draft, recent minutes, and the owning live proposal            |

For Zig symbols (modules, types, renames, reference walks), use Serena first
per the [serena skill](../serena/SKILL.md).

## 2. Assess and execute

Name the changed contract, its owner, affected consumers, and the evidence that
will establish correctness. Check the shape against the vision: protocol
semantics, explicit ownership and costs, a sync no-I/O core, and usable APIs.
An awkward boundary or missing symmetric path is implementation work, not a
reason to preserve the first design. Search for a noun before a design leans
on it: a word the code or a decision record already uses for something else
is a naming defect, and so are two words for one thing.

Fix the cause at its owning seam. Prefer types, shared boundaries, generated
mirrors, and behavior checks to instructions that callers must remember. Keep
code, tests, generated state, and living documentation aligned in the same
change. Apply the [prerelease posture](../../rules/prerelease.md) to alpha
contracts. A load-bearing decision belongs in an ADR.

Three shortcuts leave the defect in place:

- Before adding a check at a consumer, search the roadmap and plans for the
  owning fix. If it fits the session, do that instead.
- Before removing a field, key, or shape another surface consumes, list its
  consumers and state the design that keeps each one whole. A test that
  asserted the old contract is a product question, never a rewrite.
- A scanner alert is a finding about the construct it names. Remove the
  construct, and never offer a dismissal or a path exclusion.

Proceed within scope, preserving unrelated work. Scope blockers to their
effects: another busy worktree blocks shared-history changes, while isolated
edits and checks continue. A non-move needs evidence or a documented boundary.
An unrelated passing gate proves nothing.

### Review the diff cold

After a coherent stretch of work, inspect the result, including code added
earlier in this session, as if someone else wrote it. For a branch of several
commits, read `git diff <base>..HEAD` file by file. Rereading the files just
touched is not this read, and a green gate does not stand in for it. Answer:

- **Cause:** Does the change remove the defect's class at its owner, or only
  suppress the observed instance?
- **Symmetry:** Which other targets, features, transports, directions, and
  callers share the contract? Exercise the affected sibling paths. For a new
  input assertion, cover empty, zero, and largest values at every entry that
  reaches it. A new refusal goes where the whole value enters, with a test
  for the arm the finding did not name.
- **Failures:** Follow each error the change can return through every layer
  to whoever sees it. What does that caller get, and what is their next
  action? What happens when each new step fails, times out, or never starts?
  Read every catch-all `else` on the way.
- **Consumers:** What assumed the replaced ownership, lifetime, format, or refusal
  behavior? Compilation alone cannot prove those assumptions still hold. A
  value that now appears unfinished and is completed later meets every reader
  in between: name each one that acts on it (answers, notifies, records),
  beyond the one that draws it.
- **Truth:** Which docs, examples, generated files, and rules became untrue?
  `zig build doc-impact` lists the docs that name the changed code in their
  `sources`. Reread each one it lists.
- **Coupling:** What fact did the diff repeat, such as a writer in one file
  and its reader in another with no round-trip test, and what unrelated
  concern did it require changing? Collapse duplication at the shared owner;
  `source-check` names two bodies that are one shape written twice
  (`zig_duplicate_bodies`), and a pair below its bar is yours to judge. Which
  helper lost its last production caller? Follow its feeds and cleanup too.
  Distinguish tests of surviving behavior from tests that merely keep a retired
  helper in use. For Zig, use Serena's references across callers outside the
  file: compilation leaves unused public declarations unchecked.
- **Cost:** What does the changed path do for each message, each follower,
  and each session, and what bounds every collection it grows? State the path
  and its cost in the handoff without being asked. A claim that it got faster
  needs the [profiling skill](../profiling/SKILL.md).
- **Authority:** Who can reach each new entry, and by holding what? A size,
  count, name, or wait that a peer or an attached process chooses is bounded
  where it enters, and its refusal commits nothing. A check that reads a name
  or a list where a held reference would do is a finding. So is a permission
  inferred from what is absent, because it allows by default: the owner of a
  value says what it is.
- **Optimum:** How far is the result from the obvious design the
  [release bar](../../rules/project-values.md#release-bar) describes?

Fix findings within scope. Name any untested path or remaining boundary, and
never present an unresolved design question as a green check. A reviewer's
fix direction is a hypothesis: derive it again from the owning rule before
applying it. A comment of your own that names an exception ("except",
"repaired", "never past") is a finding, so align both sides of that boundary
to the stricter one.

### Review until a sweep is empty

The author's pass does not finish substantial work. Give independent
reviewers the diff and the acceptance bar, never the author's conclusion,
on mixed models and personas (designer, newcomer, expert, operator, skeptic).
Fix what a round finds and run another, for at most four rounds. Commit a set
of changes only after a sweep over that set returns nothing, so keep each set
small enough to sweep quickly. Drop a change that cannot reach an empty
sweep, and report it.

## 3. Verify

Use the [execution rule](../../rules/cli.md#gates) to choose focused checks
while iterating and the final gates for the changed boundaries. It owns evidence
reuse, build leases, deadlines, and failure diagnosis. A scaffolding-only edit
uses `source-check`, plus `infrastructure-check` when executable workflow
behavior changes, and skips the product gate.

`zig build test` never compiles wasm32. Add `zig build wasm-host`, which builds the
core and Host for wasm32 without a browser, when a `src/` type or signature
changed.

Invoke builds through the worktree's environment front:

```sh
.agents/skills/work/bin/glowcap-dev zig build source-check
```

`glowcap-dev` and `glowcap-build-lease` link to `.devcontainer/bin/`. During a
long check, continue independent work that leaves its inputs unchanged. A
fix found in those inputs meanwhile waits as a scripted edit, applied when
the check reports, so the run still proves the tree it started on. A
background check that records its status in a file removes that file first,
because one an earlier run left reads as this run's result.
Browser proofs need stable generated assets for the whole run. A host-side
live service needs a PTY so Ctrl-C reaches its children.

Commit or integrate only when the user has authorized it. The
[Git posture](../../rules/cli.md#git-posture) owns the worktree procedure and
`glowcap-integrate`. A direction to continue work authorizes neither.

Once commits are authorized:

- Commit each coherent change when its focused check passes, and open the pull
  request at the first commit. A later red gate is a follow-up commit. Related
  items share the worktree's branch and one pull request, and an item splits
  off only when it must merge on a different schedule.
- A commit message is its subject and at most three lines. Evidence and review
  history go in the pull request body.
- Fetch and rebase onto `origin/dev` at the start of a lane and after every
  merge to `dev`, before a gate runs. Capture a remote head once as an oid and
  rebase or reset to that oid, because the remote-tracking name can move
  between two commands and a reset across unseen commits stages their revert.
  Compare the staged file count with the change's own before committing.
- Read a pull request, branch, release, or alert live in the same turn before
  acting on it or advising on it. A commit pushed since the last read is
  unreviewed work.
- A short prompt about a pull request asks for the whole job. A follow-up
  review preserves an existing authorization to fix that PR unless the user
  narrows it. Carry findings through their fixes, checks, and authorized
  publication instead of handing back recommendations for the same work.
- After a merge to `dev`, follow every run it causes (the `dev` push `check`
  run, `promote`, and `pages` on `main`) before reporting it landed.
- When a claim's truth lives on a remote service, such as branch protection or
  registry trust, read the live state and compare it with the committed claim.

## 4. Hand off

Update `docs/shipped.md` and `docs/boundaries.md` when product behavior or
boundaries change. Fix drift on touched surfaces. An unresolved limitation
needs a living owner, not an unowned deferral marker.

Land what the session learned at its strongest owner
([agent-scaffolding](../../rules/agent-scaffolding.md#landing-a-lesson)).
Report the outcome, relevant verification and its limits, and what the lesson
changed or why nothing qualified.
